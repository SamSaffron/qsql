# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "pg"
require "tmpdir"
require_relative "test_helper" if ENV["QSQL_TEST_PGBOUNCER"]

class QsqlRailsTest < Minitest::Test
  FIXTURE = File.expand_path("fixtures/rails_app", __dir__)
  LIB = File.expand_path("../lib", __dir__)
  FORBID_BOOT = { "QSQL_RAILS_TEST_FORBID_BOOT" => "1" }.freeze

  def setup
    @schema = "qsql_rails_#{Process.pid}_#{object_id}"
    @pg = ENV["DATABASE_URL"] ? PG.connect(ENV.fetch("DATABASE_URL")) : PG.connect
    [@schema, "#{@schema}_alt"].zip(%w[primary alternate]).each do |schema, label|
      @pg.exec("CREATE SCHEMA #{schema}; CREATE TABLE #{schema}.widgets (id serial PRIMARY KEY, label text NOT NULL)").clear
      @pg.exec_params("INSERT INTO #{schema}.widgets (label) VALUES ($1)", [label]).clear
    end
    @root = Dir.mktmpdir("qsql-rails-app-")
    FileUtils.cp_r("#{FIXTURE}/.", @root)
    @env = { "RAILS_ENV" => "development", "QSQL_RAILS_TEST_SCHEMA" => @schema,
             "QSQL_RAILS_TEST_DB_URL" => ENV["DATABASE_URL"], "DATABASE_URL" => nil,
             "QSQL_RAILS_DISABLE_PREPARES" => ("1" if defined?(TestPgBouncer) && TestPgBouncer.url),
             "QSQL_SKIP_BOOT" => nil, "QSQL_RAILS_TEST_SKIP_BOOT" => nil }
  end

  def teardown
    if @pg
      @pg.exec("SET client_min_messages = warning; DROP SCHEMA IF EXISTS #{@schema}, #{@schema}_alt CASCADE").clear
      @pg.close
    end
    FileUtils.remove_entry(@root) if @root
  end

  def boot(script, env = {})
    assertions = <<~RUBY
      require "minitest"
      require "minitest/assertions"
      extend Minitest::Assertions
      singleton_class.attr_accessor :assertions
      self.assertions = 0
      require_relative "config/environment"
    RUBY
    stdout, stderr, status = child("-e", assertions + script, env:)
    assert status.success?, "Rails subprocess failed (#{status.exitstatus}):\n#{stdout}\n#{stderr}"
  end

  def child(*argv, env: {})
    Open3.capture3(@env.merge(env), RbConfig.ruby, "-I", LIB, *argv, chdir: @root)
  end

  def test_boot_wraps_the_current_lease_and_shares_rails_transactions_and_sessions
    boot <<~RUBY
      base = ActiveRecord::Base
      assert_nil Qsql.direct_source
      assert ItemQueries::First.compiled?
      assert ExtraQueries::Slow.compiled?
      refute base.connection_pool.active_connection?, "compiling at boot must not leave a permanent checkout"

      base.transaction do
        adapter = base.lease_connection
        refute adapter.current_transaction.materialized?
        Qsql.with do |db|
          assert adapter.current_transaction.materialized?
          assert adapter.current_transaction.dirty?
          assert_equal PG::PQTRANS_INTRANS, db.pg.transaction_status
          assert_same adapter.raw_connection, db.pg
          assert_same db, Qsql.with { |again| again }
          adapter.execute("SET LOCAL qsql.test_tag = 'from_rails'")
          assert_equal "from_rails", ItemQueries::Tag.call(db)
          assert_equal 1, ItemQueries::Insert.call(db, label: "from_qsql")
          assert_equal 2, adapter.select_value("SELECT COUNT(*) FROM widgets")
        end
        raise ActiveRecord::Rollback
      end
      assert_equal 1, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
    RUBY
  end

  def test_with_gives_the_connection_back_when_the_block_ends
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1" # one Active Record connection, 0.05s checkout timeout
      base = ActiveRecord::Base
      pool = base.connection_pool
      assert_equal 1, pool.db_config.max_connections
      first = Qsql.with { |db| [db, ItemQueries::First.call(db)] }
      assert_equal "primary", first.last
      refute pool.active_connection?, "Qsql.with must not hold the connection for the rest of the request"

      # So another thread can use it while this one gets on with something else. One at a time: they
      # would otherwise race each other against the short checkout timeout.
      2.times { assert_equal "primary", Thread.new { Qsql.with { |db| ItemQueries::First.call(db) } }.value }
      assert_same first.first, Qsql.with { |db| db }, "the pooled connection keeps its qsql handle"

      # However the block ends, even if it leaves a dead connection behind.
      [
        -> { assert_raises(RuntimeError) { Qsql.with { raise "boom" } } },
        -> { assert_raises(ActiveRecord::NotNullViolation) { Qsql.with { |db| ItemQueries::Insert.call(db, label: nil) } } },
        -> { catch(:done) { Qsql.with { throw :done } } },
        -> { Qsql.with { |db| db.retire! } }
      ].each do |leave|
        leave.call
        refute pool.active_connection?
        assert_equal "primary", Thread.new { Qsql.with { |db| ItemQueries::First.call(db) } }.value
      end
    RUBY
  end

  def test_with_leaves_a_connection_that_something_else_holds
    boot <<~RUBY
      base = ActiveRecord::Base
      pool = base.connection_pool
      raw = -> { Qsql.with { |db| db.pg } }

      # A transaction or with_connection around the block.
      base.transaction do
        assert_same raw.call, raw.call
        Qsql.with { |db| ItemQueries::Insert.call(db, label: "undone") }
        assert_equal 2, base.with_connection { |adapter| adapter.select_value("SELECT count(*) FROM widgets") }
        raise ActiveRecord::Rollback
      end
      refute pool.active_connection?, "the transaction's connection must go back when the transaction ends"
      assert_equal "1", Qsql.with { |db| db.catalog("SELECT count(*) FROM widgets").dig(0, 0) }
      base.with_connection { |adapter| 2.times { assert_same adapter.raw_connection, raw.call } }
      refute pool.active_connection?
      Qsql.with { |outer| assert_same outer, Qsql.with { |inner| inner } }
      refute pool.active_connection?

      # An explicit lease, made before the block or inside it.
      adapter = base.lease_connection
      assert_same adapter.raw_connection, raw.call
      assert_same adapter, pool.active_connection?
      pool.release_connection
      inside = Qsql.with { base.lease_connection }
      assert_same inside, pool.active_connection?, "code that asked for a permanent lease must keep it"
    RUBY
  end

  def test_direct_pools_route_on_the_current_rails_role_without_checking_out_active_record
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary, reading: :alternate }
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      assert ItemQueries::First.compiled?
      assert_empty ApplicationRecord.connection_pool.connections, "qsql boot must compile without Active Record"
      sql = []
      listener = ->(event) { sql << event.payload[:sql] }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        Qsql.with do |writer|
          assert_equal "primary", ItemQueries::First.call(writer)
          assert_same writer, Qsql.source.with(connection_owner: ApplicationRecord) { |db| db }
          ApplicationRecord.connected_to(role: :reading) do
            Qsql.with do |reader|
              refute_same writer, reader
              assert_equal "alternate", ItemQueries::First.call(reader)
              assert_same reader, Qsql.source.with { |db| db }
              assert_empty ApplicationRecord.connection_pool.connections
            end
          end
          assert_same writer, Qsql.with { |db| db }
        end
      end
      assert_empty sql
      assert_empty ApplicationRecord.connection_pool.connections
      assert_raises(Qsql::Error) { Qsql.source.transaction { flunk "opened a Rails transaction" } }
    RUBY
  end

  def test_explicit_sidecar_is_independent_of_the_rails_lease_but_clamps_to_its_size
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "2"
      sidecar = Qsql.direct_source
      base = ActiveRecord::Base
      assert_instance_of Qsql::Rails::Source, Qsql.source
      assert_equal 1, base.connection_pool.db_config.max_connections
      error = assert_raises(Qsql::Error) { sidecar.transaction { flunk "joined a Rails transaction" } }
      assert_includes error.message, "db.transaction inside Qsql.direct_source.with"
      assert_raises(ArgumentError) do
        sidecar.with(allowed_writes: [ItemQueries::Insert.label]) { flunk "used an empty allowlist" }
      end

      base.transaction do
        Qsql.with do |rails_db|
          assert_same base.lease_connection.raw_connection, rails_db.pg
          assert_equal 1, ItemQueries::Insert.call(rails_db, label: "rails uncommitted")
          sidecar.with do |db|
            refute_same rails_db.pg, db.pg
            assert_equal "1", db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
            assert_same db, sidecar.with { |nested| nested }
            error = Thread.new do
              assert_raises(Qsql::Pool::CheckoutTimeout) { sidecar.with { flunk "exceeded Rails limit of 1" } }
            end.value
            assert_includes error.message, "0.05s"
            assert_includes error.message, "size 1"
          end
          assert_equal "2", rails_db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
        end
        raise ActiveRecord::Rollback
      end
      sidecar.with { |db| assert_equal "1", db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0) }
    RUBY
  end

  def test_sidecar_cap_applies_to_larger_and_unlimited_rails_pools
    %w[5 null -1].each do |rails_max|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1", "QSQL_RAILS_TEST_MAX_CONNECTIONS" => rails_max
        sidecar = Qsql.direct_source
        rails_max = ActiveRecord::Base.connection_pool.db_config.max_connections
        if ENV.fetch("QSQL_RAILS_TEST_MAX_CONNECTIONS") == "5"
          assert_equal 5, rails_max
        else
          assert_nil rails_max
        end
        sidecar.with do |db|
          assert_equal "primary", ItemQueries::First.call(db)
          error = Thread.new do
            assert_raises(Qsql::Pool::CheckoutTimeout) { sidecar.with { flunk "exceeded sidecar cap of 1" } }
          end.value
          assert_includes error.message, "size 1"
        end
      RUBY
    end
  end

  def test_sidecar_refuses_a_disabled_rails_pool_without_connecting
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "2", "QSQL_RAILS_TEST_MAX_CONNECTIONS" => "0", "QSQL_SKIP_BOOT" => "1"
      PG.define_singleton_method(:connect) { raise "unexpected PostgreSQL connection" }
      error = assert_raises(ArgumentError) { Qsql.direct_source.with { flunk "used a disabled Rails pool" } }
      assert_includes error.message, "with max_connections: 0"
      refute ActiveRecord::Base.connection_pool.connected?
    RUBY
  end

  def test_sidecar_scope_is_lexical_even_on_a_reentrant_lease
    env = { "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1",
            "QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::Insert;ItemQueries::Rename" }
    boot <<~RUBY, env
      sidecar = Qsql.direct_source
      insert = ItemQueries::Insert
      rename = ItemQueries::Rename
      insert_grants = [insert.label].freeze
      rename_grants = [rename.label].freeze
      mutable_label_grants = [+insert.label].freeze
      held = sidecar.with do |reader|
        assert_equal "primary", ItemQueries::First.call(reader)
        error = assert_raises(ActiveRecord::ReadOnlyError) { insert.call(reader, label: "not granted") }
        assert_includes error.message, "is not permitted by this sidecar lease"
        assert_raises(ArgumentError) do
          sidecar.with(allowed_writes: [ItemQueries::First.label].freeze) { flunk "granted an unlisted label" }
        end
        malicious = Class.new(String) { def ==(_other) = true }.new(insert.label)
        assert_raises(ArgumentError) do
          sidecar.with(allowed_writes: [malicious]) { flunk "granted a string subclass" }
        end
        sidecar.with(allowed_writes: insert_grants) do |writer|
          assert_same reader, writer
          sidecar.with(allowed_writes: mutable_label_grants) do |nested|
            mutable_label_grants.first.replace(rename.label)
            assert_raises(ActiveRecord::ReadOnlyError) { rename.call(nested, label: "not my label") }
            assert_equal 1, insert.call(nested, label: "frozen array snapshot")
          end
          mutable_grants = [insert.label]
          sidecar.with(allowed_writes: mutable_grants) do |nested|
            mutable_grants.replace(rename_grants)
            assert_raises(ActiveRecord::ReadOnlyError) { rename.call(nested, label: "not my label either") }
            assert_equal 1, insert.call(nested, label: "mutable array snapshot")
          end
          sidecar.with do |nested_reader|
            assert_same writer, nested_reader
            assert_raises(ActiveRecord::ReadOnlyError) { insert.call(nested_reader, label: "no inherited grant") }
          end
          halt = Class.new(StandardError)
          assert_raises(halt) do
            sidecar.with(allowed_writes: rename_grants) do |other_writer|
              assert_same writer, other_writer
              assert_raises(ActiveRecord::ReadOnlyError) { insert.call(other_writer, label: "no union") }
              other_writer.transaction do
                assert_equal 1, rename.call(other_writer, label: "rolled back")
                raise halt
              end
            end
          end
          assert_equal "primary", ItemQueries::First.call(writer)
          assert_raises(ActiveRecord::ReadOnlyError) { rename.call(writer, label: "scope restored after error") }
          assert_equal 1, insert.call(writer, label: "scope restored")
        end
        assert_raises(ActiveRecord::ReadOnlyError) { insert.call(reader, label: "no bleed into reader") }
        assert_equal :done, catch(:done) {
          sidecar.with(allowed_writes: insert_grants) { throw :done, :done }
        }
        assert_raises(ActiveRecord::ReadOnlyError) { insert.call(reader, label: "no bleed after throw") }
        reader
      end
      error = assert_raises(ActiveRecord::ReadOnlyError) { insert.call(held, label: "no lease") }
      assert_includes error.message, "has no active direct lease; call it inside Qsql.direct_source.with"
      sidecar.with do |reader|
        assert_same held, reader
        assert_raises(ActiveRecord::ReadOnlyError) { insert.call(reader, label: "no bleed into next lease") }
        assert_equal "4", reader.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
      end
    RUBY
  end

  def test_sidecar_rechecks_every_pipelined_write_before_any_are_sent
    env = { "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1",
            "QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::Insert;ItemQueries::Rename" }
    boot <<~RUBY, env
      sidecar = Qsql.direct_source
      insert = ItemQueries::Insert
      rename = ItemQueries::Rename
      sidecar.with do |reader|
        assert_raises(ActiveRecord::ReadOnlyError) do
          reader.pipeline { |p| p.call(insert, label: "rejected at enqueue") }
        end
      end
      sidecar.with(allowed_writes: [insert.label]) do |db|
        first = last = nil
        error = assert_raises(ActiveRecord::ReadOnlyError) do
          db.unprepared.pipeline do |p|
            first = p.call(insert, label: "also not sent")
            sidecar.with(allowed_writes: [rename.label]) do
              last = p.call(rename, label: "rejected before send")
            end
          end
        end
        assert_includes error.message, "ItemQueries::Rename:"
        assert_raises(Qsql::PipelineSkipped) { first.value }
        assert_raises(Qsql::PipelineSkipped) { last.value }
        assert_equal "primary", ItemQueries::First.call(db)
        assert_equal "1", db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
      end
      sidecar.with(allowed_writes: [insert.label, rename.label]) do |db|
        result = db.pipeline { |p| [p.call(insert, label: "sent"), p.call(rename, label: "renamed")] }
        assert_equal [1, 1], result.map(&:value)
        assert_equal "renamed", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_sidecar_follows_the_current_owner_and_rails_write_guards
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary, reading: :alternate }
      end
    RUBY
    env = { "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1" }
    boot <<~RUBY, env
      sidecar = Qsql.direct_source
      owner = ApplicationRecord
      insert = ItemQueries::Insert
      owner.connected_to(role: :reading) do
        sidecar.with(connection_owner: owner, allowed_writes: [insert.label]) do |reader|
          assert_equal "alternate", ItemQueries::First.call(reader)
          error = assert_raises(ActiveRecord::ReadOnlyError) { insert.call(reader, label: "wrong role") }
          assert_includes error.message, "selected pool's role is :reading"
          assert_empty owner.connection_pool.connections
        end
      end
      sidecar.with(allowed_writes: [insert.label]) do |writer|
        owner.while_preventing_writes do
          error = assert_raises(ActiveRecord::ReadOnlyError) { insert.call(writer, label: "guarded") }
          assert_includes error.message, "connection owner's Rails write guard is active"
        end
      end
    RUBY
  end

  def test_global_direct_and_explicit_sidecar_keep_separate_pools_and_policies
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
      sidecar = Qsql.direct_source
      refute_same Qsql.source, sidecar
      assert_empty ActiveRecord::Base.connection_pool.connections
      Qsql.with do |global|
        assert_equal 1, ItemQueries::Insert.call(global, label: "global")
        sidecar.with do |reader|
          refute_same global, reader
          assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(reader, label: "read-only") }
        end
      end
      assert_empty ActiveRecord::Base.connection_pool.connections
    RUBY
  end

  def test_sidecar_validates_capacity_and_allowlist_even_with_skip_boot
    env = { "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "0", "QSQL_SKIP_BOOT" => "1" }
    _, stderr, status = child("-e", 'require_relative "config/environment"', env:)
    refute status.success?
    assert_includes stderr, "config.qsql.direct_pool_size must be a positive Integer or nil"

    env["QSQL_RAILS_TEST_DIRECT_POOL_SIZE"] = "1"
    _, stderr, status = child("-e", <<~RUBY, env: env.merge("QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::First"))
      require "pg"
      PG.define_singleton_method(:connect) { raise "unexpected PostgreSQL connection" }
      require_relative "config/environment"
    RUBY
    refute status.success?
    refute_includes stderr, "unexpected PostgreSQL connection"
    assert_includes stderr, '"ItemQueries::First": not a write query'

    boot <<~RUBY, env.merge("QSQL_RAILS_TEST_ALLOW_WRITE" => "1")
      refute ActiveRecord::Base.connection_pool.connected?
      refute ItemQueries::Insert.compiled?
      sidecar = Qsql.direct_source
      sidecar.with(allowed_writes: [ItemQueries::Insert.label]) do |db|
        assert_equal 1, ItemQueries::Insert.call(db, label: "compiled on use")
      end
      PG.define_singleton_method(:connect) { raise "unexpected PostgreSQL connection" }
      File.write("app/queries/item_queries.rb", <<~QUERY)
        module ItemQueries
          extend Qsql::Queries
          Insert = value("SELECT 1 AS n")
        end
      QUERY
      error = assert_raises(Qsql::DefinitionError) { Rails.application.reloader.reload! }
      assert_includes error.message, '"ItemQueries::Insert": not a write query'
      refute ItemQueries::Insert.compiled?
      assert_raises(Qsql::Error) do
        sidecar.with(allowed_writes: [ItemQueries::Insert.label]) { flunk "granted an invalidated label" }
      end
    RUBY
  end

  def test_global_direct_refuses_writes_after_failed_reload_validation
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1", "QSQL_SKIP_BOOT" => "1"
      Qsql.with { |db| assert_equal 1, ItemQueries::Insert.call(db, label: "valid write") }
      File.write("app/queries/item_queries.rb", <<~QUERY)
        module ItemQueries
          extend Qsql::Queries
          Insert = value("SELECT 1 AS n")
        end
      QUERY
      error = assert_raises(Qsql::DefinitionError) { Rails.application.reloader.reload! }
      assert_includes error.message, '"ItemQueries::Insert": not a write query'
      refute Qsql.source.writes_validated?
      # Restore Insert as a write without re-running validation; global direct must still refuse writes.
      File.write("app/queries/item_queries.rb", <<~QUERY)
        module ItemQueries
          extend Qsql::Queries
          Insert = exec("INSERT INTO widgets (label) VALUES (:label)")
        end
      QUERY
      load "app/queries/item_queries.rb"
      Qsql.with do |db|
        err = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: "unvalidated write") }
        assert_includes err.message, "passes boot or reload validation"
      end
    RUBY
  end

  def test_direct_pool_exhaustion_uses_rails_capacity_and_timeout
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      Qsql.with do
        error = Thread.new do
          assert_raises(Qsql::Pool::CheckoutTimeout) { Qsql.with { flunk "exceeded capacity" } }
        end.value
        assert_includes error.message, "0.05s"
        assert_includes error.message, "size 1"
      end
      Qsql.with { |db| assert_equal "primary", ItemQueries::First.call(db) }
      assert_empty ActiveRecord::Base.connection_pool.connections
    RUBY
  end

  def test_direct_pool_child_does_not_reuse_or_close_the_parent_frontend
    skip "fork is not supported" unless Process.respond_to?(:fork)

    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      Qsql.with do |parent|
        pid = fork do
          assert parent.pg.finished?, "inherited frontend was not detached"
          Qsql.with do |child|
            refute_same parent, child
            assert_equal "primary", ItemQueries::First.call(child)
          end
          assert_empty ActiveRecord::Base.connection_pool.connections
        end
        Process.waitpid(pid)
        assert $?.success?, "child failed: #{$?}"
        refute parent.pg.finished?
        assert_equal "primary", ItemQueries::First.call(parent)
      end
    RUBY
  end

  def test_direct_writes_require_an_exact_name_and_current_writing_role
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary, reading: :alternate }
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
      base = ApplicationRecord
      Qsql.with do |writer|
        assert_equal 1, ItemQueries::Insert.call(writer, label: "allowed")
        error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Rename.call(writer, label: "not allowlisted") }
        assert_equal 'ItemQueries::Rename: write query (UPDATE) is not in config.qsql.allowed_writes; add "ItemQueries::Rename" to allow it on direct pools', error.message
        base.while_preventing_writes do
          error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(writer, label: "guarded") }
          assert_includes error.message, "connection owner's Rails write guard is active"
          assert_includes error.message, "move the write outside while_preventing_writes"
          # Exercise the pool descriptor's check independently of the model's check.
          base.define_singleton_method(:current_preventing_writes) { false }
          begin
            error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(writer, label: "pool guarded") }
            assert_includes error.message, "selected pool's Rails write guard is active"
          ensure
            base.singleton_class.remove_method(:current_preventing_writes)
          end
        end
        base.connected_to(role: :reading) do
          error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(writer, label: "held writer") }
          assert_includes error.message, "connection owner's current role is :reading, but the lease is for :writing"
          Qsql.with do |reader|
            error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(reader, label: "reader") }
            assert_includes error.message, "selected pool's role is :reading; acquire a lease in ActiveRecord.writing_role (:writing)"
            error = assert_raises(ActiveRecord::ReadOnlyError) do
              reader.pipeline { |p| p.call(ItemQueries::Insert, label: "reader pipeline") }
            end
            assert_includes error.message, "selected pool's role is :reading"
            assert_equal "alternate", ItemQueries::First.call(reader)
            assert_empty base.connection_pool.connections
          end
        end
        base.while_preventing_writes do
          assert_raises(ActiveRecord::ReadOnlyError) do
            writer.pipeline do |p|
              # Allowed at enqueue, but the outer write guard is restored before Sync.
              base.connected_to(role: :writing) { p.call(ItemQueries::Insert, label: "changed guard") }
            end
          end
        end
        future = writer.pipeline { |p| p.call(ItemQueries::Insert, label: "allowed pipeline") }
        assert_equal 1, future.value
        assert_equal "3", writer.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
      end
      assert_empty base.connection_pool.connections
    RUBY
  end

  def test_direct_write_rejections_explain_shard_replica_and_lease_mismatches
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to shards: { default: { writing: :primary }, alternate: { writing: :alternate } }
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
      held = Qsql.with do |writer|
        ApplicationRecord.connected_to(shard: :alternate) do
          error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(writer, label: "wrong shard") }
          assert_includes error.message, "current shard is :alternate, but the lease is for :default; acquire a new lease inside the shard switch"
          Qsql.with do |replica|
            error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(replica, label: "replica") }
            assert_includes error.message, "is configured with replica: true; use the primary database's writing pool"
          end
        end
        writer
      end
      error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(held, label: "no lease") }
      assert_includes error.message, "has no active direct lease; call it inside Qsql.with"
    RUBY
  end

  def test_direct_uses_the_reloaded_application_record
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary }
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      old = ApplicationRecord
      assert_same old, ActiveRecord.application_record_class
      assert_equal "primary", Qsql.with { |db| ItemQueries::First.call(db) }
      File.write("app/models/application_record.rb", <<~MODEL)
        class ApplicationRecord < ActiveRecord::Base
          primary_abstract_class
          connects_to database: { writing: :alternate }
        end
      MODEL
      Rails.application.reloader.reload!
      assert_equal "alternate", Qsql.with { |db| ItemQueries::First.call(db) }
      refute_same old, ApplicationRecord
      assert_same ApplicationRecord, ActiveRecord.application_record_class
    RUBY
  end

  def test_direct_resolves_a_reloaded_custom_primary_before_falling_back
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        self.abstract_class = true
      end
    RUBY
    File.write(File.join(@root, "app/models/primary_record.rb"), <<~RUBY)
      class PrimaryRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary }
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_SKIP_BOOT" => "1"
      old = PrimaryRecord
      assert_equal "primary", Qsql.with { |db| ItemQueries::First.call(db) }
      File.write("app/models/primary_record.rb", <<~MODEL)
        class PrimaryRecord < ActiveRecord::Base
          primary_abstract_class
          connects_to database: { writing: :alternate }
        end
      MODEL
      Rails.application.reloader.reload!
      assert_same old, ActiveRecord.application_record_class, "qsql must not change Rails' registration"
      assert_equal "alternate", Qsql.with { |db| ItemQueries::First.call(db) }
      refute_same old, PrimaryRecord
      assert_same PrimaryRecord, ActiveRecord.application_record_class
    RUBY
  end

  def test_direct_validates_all_allowlist_entries_at_boot
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.puts 'ItemQueries.value("SELECT 1")' # Unnamed queries are not possible allowlist entries.
      file.puts 'ItemQueries::ReadBind = ItemQueries.value("SELECT :update::int AS n")'
    end
    env = { "QSQL_RAILS_TEST_DIRECT" => "1",
            "QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::Insertt;ItemQueries::First;ItemQueries::ReadBind;ItemQueries::Insert[bogus];ItemQueries::Insert[]" }
    _, stderr, status = child("-e", 'require_relative "config/environment"', env:)
    refute status.success?
    assert_includes stderr, "Invalid config.qsql.allowed_writes"
    assert_includes stderr, '"ItemQueries::Insertt": unknown query label; did you mean "ItemQueries::Insert"?'
    assert_includes stderr, '"ItemQueries::First": not a write query'
    assert_includes stderr, '"ItemQueries::ReadBind": not a write query'
    assert_includes stderr, '"ItemQueries::Insert[bogus]": bad variant; ItemQueries::Insert: unknown optional part :bogus'
    assert_includes stderr, '"ItemQueries::Insert[]": bad variant syntax'
  end

  def test_direct_allowlists_exact_multi_part_write_variant
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Lock = value("SELECT id FROM widgets WHERE id > 0 /*filter*/ /*lock*/")
            .optional(:filter, "AND label = :label").optional(:lock, "FOR UPDATE")
        end
      RUBY
    end
    env = { "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::Lock[filter,lock]" }
    boot <<~RUBY, env
      lock = ItemQueries::Lock.variant(:filter, :lock)
      assert lock.compiled?
      assert lock.write?
      Qsql.with do |db|
        assert_equal 1, lock.call(db, label: "primary")
        built = ItemQueries::Lock.build.use(:lock).use(:filter, label: "primary")
        assert_same lock, built.resolve.first
        assert_equal 1, built.call(db)
        denied = ItemQueries::Lock.build.use(:lock)
        assert_raises(ActiveRecord::ReadOnlyError) { denied.call(db) }
        statement, binds = denied.resolve
        assert_raises(ActiveRecord::ReadOnlyError) { db.pipeline { |p| p.call(statement, **binds) } }
        error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Lock.variant(:lock).call(db) }
        assert_includes error.message, 'add "ItemQueries::Lock[lock]"'
      end
    RUBY
    env["QSQL_RAILS_TEST_ALLOWED_WRITES"] = "ItemQueries::Lock[lock,filter]"
    _, stderr, status = child("-e", 'require_relative "config/environment"', env:)
    refute status.success?
    assert_includes stderr, '"ItemQueries::Lock[lock,filter]": use the exact variant label "ItemQueries::Lock[filter,lock]"'
  end

  def test_direct_validates_allowlist_without_a_connection_when_boot_compilation_is_skipped
    env = { "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_SKIP_BOOT" => "1" }
    _, stderr, status = child("-e", <<~RUBY, env: env.merge("QSQL_RAILS_TEST_ALLOWED_WRITES" => "ItemQueries::First"))
      require "pg"
      PG.define_singleton_method(:connect) { raise "unexpected PostgreSQL connection" }
      require_relative "config/environment"
    RUBY
    refute status.success?
    refute_includes stderr, "unexpected PostgreSQL connection"
    assert_includes stderr, '"ItemQueries::First": not a write query'

    boot <<~RUBY, env.merge("QSQL_RAILS_TEST_ALLOW_WRITE" => "1")
      refute ItemQueries::First.compiled?
      refute ItemQueries::Insert.compiled?
      Qsql.with { |db| assert_equal 1, ItemQueries::Insert.call(db, label: "compiled on use") }
      assert ItemQueries::Insert.compiled?
      refute ItemQueries::First.compiled?
      PG.define_singleton_method(:connect) { raise "unexpected PostgreSQL connection" }
      Qsql.source.define_singleton_method(:with) { raise "unexpected direct lease" }
      File.write("app/queries/item_queries.rb", <<~QUERY)
        module ItemQueries
          extend Qsql::Queries
          Insert = value("SELECT 1 AS n")
        end
      QUERY
      error = assert_raises(Qsql::DefinitionError) { Rails.application.reloader.reload! }
      assert_includes error.message, '"ItemQueries::Insert": not a write query'
      refute ItemQueries::Insert.compiled?
    RUBY
  end

  def test_direct_writes_are_denied_without_allowlist
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      Qsql.with do |db|
        assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: "blocked") }
        assert_raises(ActiveRecord::ReadOnlyError) do
          db.pipeline { |p| p.call(ItemQueries::Insert, label: "also blocked") }
        end
        assert_equal "1", db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
      end
    RUBY
  end

  def test_rails_translates_postgres_errors_in_both_sources
    @pg.exec("CREATE UNIQUE INDEX unique_label_index ON #{@schema}.widgets (label); " \
             "ALTER TABLE #{@schema}.widgets ADD CONSTRAINT widgets_label_check CHECK (label <> 'invalid')").clear
    ["1", "0"].each do |direct|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => direct, "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
        module ColdErrors
          extend Qsql::Queries
          Missing = many("SELECT * FROM qsql_missing_relation")
        end
        pool = ActiveRecord::Base.connection_pool
        translators = []
        if #{direct} == 1
          pool.define_singleton_method(:new_connection) do
            super().tap { |adapter| translators << adapter }
          end
        end
        Qsql.with do |db|
          error = assert_raises(ActiveRecord::StatementInvalid) { ColdErrors::Missing.call(db) }
          assert_match(/\\AColdErrors::Missing: PG::UndefinedTable:/, error.message)
          assert_instance_of PG::UndefinedTable, error.cause
          assert_equal ColdErrors::Missing.sql, error.sql
          assert_nil error.binds
          assert_same pool, error.connection_pool
          [nil, ""].each do |label|
            unnamed = Struct.new(:label, :sql).new(label, ColdErrors::Missing.sql)
            translated = db.translate_pg_error(error.cause, unnamed)
            assert_instance_of ActiveRecord::StatementInvalid, translated
            assert_match(/\\APG::UndefinedTable:/, translated.message)
            assert_equal unnamed.sql, translated.sql
          end
          [false, true].each do |pipeline|
            error = assert_raises(ActiveRecord::RecordNotUnique) do
              if pipeline
                db.pipeline { |p| p.call(ItemQueries::Insert, label: "primary") }
              else
                ItemQueries::Insert.call(db, label: "primary")
              end
            end
            assert_match(/\\AItemQueries::Insert: PG::UniqueViolation: ERROR:/, error.message)
            assert_instance_of PG::UniqueViolation, error.cause
            assert_equal ItemQueries::Insert.sql, error.sql
            assert_equal ["primary"], error.binds
            assert_same pool, error.connection_pool
          end
          error = assert_raises(ActiveRecord::NotNullViolation) { ItemQueries::Insert.call(db, label: nil) }
          assert_instance_of PG::NotNullViolation, error.cause
          error = assert_raises(ActiveRecord::CheckViolation) do
            db.pipeline { |p| p.call(ItemQueries::Insert, label: "invalid") }
          end
          assert_instance_of PG::CheckViolation, error.cause
          assert_equal ItemQueries::Insert.sql, error.sql
          assert_equal "primary", ItemQueries::First.call(db)
        end
        if #{direct} == 1
          Qsql.with do |db|
            assert_raises(ActiveRecord::RecordNotUnique) { ItemQueries::Insert.call(db, label: "primary") }
          end
          assert_empty pool.connections
          assert_equal 1, translators.size
          translator = translators.fetch(0)
          refute translator.connected?, "translation must not open a Rails socket"
          assert_nil translator.pool, "the cached translator must not keep its pool alive"
          refute pool.instance_variable_defined?(:@qsql_error_translator)
        end
      RUBY
    end
  end

  def test_a_migration_under_a_running_process_is_survived_in_both_sources
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/widget.rb"), <<~RUBY)
      class Widget < ActiveRecord::Base; end
    RUBY
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Star = many("SELECT * FROM widgets ORDER BY id")
          Records = Qsql::Rails.hydrate(Star, "Widget")
        end
      RUBY
    end
    ["1", "0"].each do |direct|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => direct
        migrate = lambda do |column|
          PG.connect(*[ENV["QSQL_RAILS_TEST_DB_URL"]].compact) do |pg|
            pg.exec("ALTER TABLE #{@schema}.widgets ADD COLUMN \#{column}_#{direct} int").clear
          end
        end
        columns = Widget.column_names
        Qsql.with do |db|
          read = -> { ItemQueries::Records.call(db).map { |record| record.attributes.keys } }
          transaction = ->(&block) { #{direct} == 1 ? db.transaction(&block) : ActiveRecord::Base.transaction(&block) }
          assert_equal [columns], read.call
          migrate.call("a")
          assert_equal [columns], read.call

          [read, -> { db.pipeline { |p| p.call(ItemQueries::Star) }.value.map { |row| row.to_h.keys.map(&:to_s) } }].each_with_index do |call, i|
            assert_equal [columns], call.call
            migrate.call("b\#{i}")
            if db.prepare?
              # The class that Active Record raises for its own queries, so existing retries work.
              error = assert_raises(ActiveRecord::PreparedStatementCacheExpired) { transaction.call { call.call } }
              assert_match(/\\AItemQueries::Star: ERROR: +cached plan must not change result type/, error.message)
              assert_equal ItemQueries::Star.sql, error.sql
              assert_instance_of PG::FeatureNotSupported, error.cause
            end
            assert_equal [columns], transaction.call { call.call }
          end
        end
      RUBY
    end
  end

  def test_a_stale_direct_lease_does_not_mask_postgres_errors
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      module ErrorQueries
        extend Qsql::Queries
        Quotient = value("SELECT 1 / :divisor::int AS n")
      end
      stale = Qsql.with do |db|
        assert_equal 1, ErrorQueries::Quotient.call(db, divisor: 1)
        db
      end
      assert_raises(PG::DivisionByZero) { ErrorQueries::Quotient.call(stale, divisor: 0) }
    RUBY
  end

  def test_fatal_execution_retires_the_connection_even_if_translation_fails
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      retired = Qsql.with do |db|
        assert_equal "primary", ItemQueries::First.call(db)
        method = db.prepare? ? :exec_prepared : :exec_params
        db.pg.define_singleton_method(method) { |*| raise PG::ConnectionBad, "broken frontend" }
        db.policy.define_singleton_method(:translate_pg_error) { |*| raise "translation failed" }
        error = assert_raises(RuntimeError) { ItemQueries::First.call(db) }
        assert_equal "translation failed", error.message
        assert_instance_of PG::ConnectionBad, error.cause
        assert db.pg.finished?
        db
      end
      Qsql.with do |db|
        refute_same retired, db
        assert_equal "primary", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_rails_prepare_errors_name_the_statement_in_both_sources
    ["1", "0"].each do |direct|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => direct
        module ColdErrors
          extend Qsql::Queries
          Missing = value("SELECT id FROM qsql_prepare_probe WHERE id = :id")
        end
        Qsql.with do |db|
          db.catalog("CREATE TEMP TABLE qsql_prepare_probe (id integer)")
          query = ColdErrors::Missing.compile!(db)
          refute_includes db.prepared, query.pg_name
          db.catalog("DROP TABLE qsql_prepare_probe")
          [false, true].each do |pipeline|
            error = assert_raises(ActiveRecord::StatementInvalid) do
              if pipeline
                db.pipeline { |p| p.call(query, id: 1) }
              else
                query.call(db, id: 1)
              end
            end
            assert_match(/\\AColdErrors::Missing: PG::UndefinedTable:/, error.message)
            assert_instance_of PG::UndefinedTable, error.cause
            assert_equal query.sql, error.sql
            assert_equal(pipeline ? ["1"] : [1], error.binds)
            assert_same ActiveRecord::Base.connection_pool, error.connection_pool
          end
        end
      RUBY
    end
  end

  def test_rails_server_read_only_errors_name_the_query_in_both_sources
    ["1", "0"].each do |direct|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => direct, "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
        [false, true].each do |pipeline|
          error = assert_raises(ActiveRecord::ReadOnlyError) do
            transaction = ->(db) do
              db.catalog("SET TRANSACTION READ ONLY")
              if pipeline
                db.pipeline { |p| p.call(ItemQueries::Insert, label: "blocked by postgres") }
              else
                ItemQueries::Insert.call(db, label: "blocked by postgres")
              end
            end
            if #{direct} == 1
              Qsql.with { |db| db.transaction(&transaction) }
            else
              Qsql.source.transaction { |db| transaction.call(db) }
            end
          end
          assert_match(/\\AItemQueries::Insert: ERROR:.*read-only transaction/, error.message)
          assert_instance_of PG::ReadOnlySqlTransaction, error.cause
        end
      RUBY
    end
  end

  def test_rails_pipeline_exit_errors_are_translated_without_a_statement_label
    ["1", "0"].each do |direct|
      boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => direct
        Qsql.with do |db|
          pg_error = PG::Error.new("pipeline exit failed")
          db.pg.define_singleton_method(:exit_pipeline_mode) { super(); raise pg_error }
          error = assert_raises(ActiveRecord::StatementInvalid) do
            db.pipeline { |p| p.call(ItemQueries::First) }
          end
          assert_equal "PG::Error: pipeline exit failed", error.message
          assert_same pg_error, error.cause
          assert_nil error.sql
          assert db.pg.finished?
        end
      RUBY
    end
  end

  def test_direct_commit_error_is_translated_without_a_statement_label
    @pg.exec("ALTER TABLE #{@schema}.widgets ADD CONSTRAINT unique_label UNIQUE (label) DEFERRABLE INITIALLY DEFERRED").clear
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_ALLOW_WRITE" => "1"
      Qsql.with do |db|
        error = assert_raises(ActiveRecord::RecordNotUnique) do
          db.transaction { assert_equal 1, ItemQueries::Insert.call(db, label: "primary") }
        end
        assert_match(/\\APG::UniqueViolation:/, error.message)
        assert_instance_of PG::UniqueViolation, error.cause
        assert_nil error.sql
      end
    RUBY
  end

  def test_rails_source_setup_checks_private_error_translation_signature
    _, stderr, status = child("-e", <<~RUBY, env: { "QSQL_SKIP_BOOT" => "1" })
      require "active_record"
      adapter = ActiveRecord::ConnectionAdapters.resolve("postgresql")
      adapter.class_eval do
        private def translate_exception_class(error, sql, binds, required:)
          raise "unexpected call"
        end
      end
      require_relative "config/environment"
    RUBY
    refute status.success?
    assert_match(/qsql \S+ is incompatible with Active Record \S+:/, stderr)
    assert_includes stderr, "PostgreSQLAdapter#translate_exception_class must accept three positional arguments"
  end

  def test_rails_warms_declared_hydration_at_boot_and_with_reloading_enabled
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/widget.rb"), <<~RUBY)
      class Widget < ActiveRecord::Base; end
    RUBY
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Widgets = many("SELECT id, label FROM widgets ORDER BY id")
          Models = Qsql::Rails.hydrate(Widgets, "Widget")
        end
      RUBY
    end
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      pool = Widget.connection_pool
      refute pool.active_connection?
      check = -> do
        pool.define_singleton_method(:checkout) { |*| raise "hydration checked out a Rails connection" }
        Qsql.with do |db|
          record = ItemQueries::Models.call(db).first
          assert_instance_of Widget, record
          assert record.persisted?
          assert_equal "primary", record.label
        end
      ensure
        pool.singleton_class.remove_method(:checkout)
      end
      check.call
      first = ItemQueries::Models
      Rails.application.reloader.reload!
      refute_same first, ItemQueries::Models
      check.call
    RUBY
  end

  def test_preloads_model_metadata_without_queries_and_again_after_reload
    @pg.exec(<<~SQL).clear
      CREATE TABLE #{@schema}.documents (document_key integer PRIMARY KEY, payload jsonb, omitted text);
      CREATE TABLE #{@schema}_alt.documents (remote_key integer PRIMARY KEY, payload jsonb, omitted text);
    SQL
    File.delete(File.join(@root, "app/queries/item_queries.rb"), File.join(@root, "extra_queries/extra_queries.rb"))
    FileUtils.mkdir_p(File.join(@root, "app/models/external"))
    File.write(File.join(@root, "app/models/document.rb"), <<~RUBY)
      class Document < ActiveRecord::Base; end
    RUBY
    File.write(File.join(@root, "app/models/external_record.rb"), <<~RUBY)
      class ExternalRecord < ActiveRecord::Base
        self.abstract_class = true
        connects_to database: { writing: :alternate, reading: :primary }
      end
    RUBY
    File.write(File.join(@root, "app/models/external/document.rb"), <<~RUBY)
      class External::Document < ExternalRecord
        self.table_name = "documents"

        def self.load_schema!
          raise "no scoped checkout for external metadata" unless connection_pool.active_connection?
          super
        end
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_RAILS_TEST_PRELOAD_MODEL_METADATA" => "Document;External::Document"
      assert_empty Qsql.queries
      check = ->(model, key) do
        pool = model.connection_pool
        pool.define_singleton_method(:checkout) { |*| raise "serializer checked out a Rails connection" }
        refute pool.active_connection?, "metadata boot must not keep a lease"
        assert_equal key, model.primary_key
        assert_equal :jsonb, model.attribute_types.fetch("payload").type
        record = model.instantiate(key => 7, "payload" => '{"nested":[1]}')
        assert_equal 7, record.id
        assert_equal({ "nested" => [1] }, record.payload)
        refute record.has_attribute?("omitted")
      ensure
        pool.singleton_class.remove_method(:checkout)
      end
      check.call(Document, "document_key")
      check.call(External::Document, "remote_key")
      ExternalRecord.connected_to(role: :reading) do
        assert_empty ExternalRecord.connection_pool.connections, "boot must not warm inactive pools"
      end

      old = External::Document
      Rails.application.reloader.reload!
      refute_same old, External::Document
      check.call(Document, "document_key")
      check.call(External::Document, "remote_key")
    RUBY
  end

  def test_preload_model_metadata_requires_concrete_active_record_model_names
    _stdout, stderr, status = child("-e", 'require_relative "config/environment"',
      env: { "QSQL_RAILS_TEST_PRELOAD_MODEL_METADATA" => "String" })
    refute status.success?
    assert_includes stderr, "config.qsql.preload_model_metadata: String must name a concrete Active Record model"
  end

  def test_qsql_holds_the_rails_lock_for_the_pinned_connection_block
    boot <<~RUBY
      require "timeout"
      base = ActiveRecord::Base
      pool = base.connection_pool
      pool.pin_connection!(true)
      begin
        adapter = base.lease_connection
        worker = nil
        begin
          Qsql.with do |db|
            # The contender can only stop by waiting for the lock or by exiting.
            # It does no database I/O that could also put it to sleep.
            worker = Thread.new { adapter.lock.synchronize { :acquired } }
            Timeout.timeout(5) { Thread.pass until worker.stop? }
            assert_equal "sleep", worker.status, "Rails' lock must still be held inside Qsql.with"
            assert_equal "primary", ItemQueries::First.call(db)
          end
        ensure
          assert worker.join(5), "Qsql.with did not release Rails' lock" if worker
        end
        assert_equal :acquired, worker.value
      ensure
        pool.unpin_connection!
      end
    RUBY
  end

  def test_hydration_rejects_a_db_that_another_thread_is_using
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/widget.rb"), "class Widget < ActiveRecord::Base; end\n")
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Widgets = many("SELECT id, label FROM widgets ORDER BY id")
          Models = Qsql::Rails.hydrate(Widgets, "Widget")
        end
      RUBY
    end
    boot <<~RUBY
      Qsql.with do |theirs|
        Thread.new do
          Qsql.with do |mine|
            refute_same theirs, mine
            assert_equal 1, ItemQueries::Models.call(mine).size
            assert_match(/no active Rails lease/, assert_raises(Qsql::Error) { ItemQueries::Models.call(theirs) }.message)
          end
        end.join
        assert_equal 1, ItemQueries::Models.call(theirs).size
      end
    RUBY
  end

  def test_other_threads_share_and_hydrate_from_a_pinned_connection
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/widget.rb"), "class Widget < ActiveRecord::Base; end\n")
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Widgets = many("SELECT id, label FROM widgets ORDER BY id")
          Models = Qsql::Rails.hydrate(Widgets, "Widget")
        end
      RUBY
    end
    boot <<~RUBY
      pool = ActiveRecord::Base.connection_pool
      pool.pin_connection!(true) # as transactional system tests do
      begin
        adapter = ActiveRecord::Base.lease_connection
        adapter.execute("INSERT INTO widgets (label) VALUES ('uncommitted')")
        seen = Thread.new { 2.times.map { Qsql.with { |db| ItemQueries::Models.call(db).map(&:label) } } }.value
        assert_equal [%w[primary uncommitted]] * 2, seen

        # This thread holds the same connection, but only the other one is in a Qsql.with block.
        entered, leave = Queue.new, Queue.new
        worker = Thread.new { Qsql.with { |db| entered << db; leave.pop } }
        begin
          theirs = entered.pop
          assert_match(/no active Rails lease/, assert_raises(Qsql::Error) { ItemQueries::Models.call(theirs) }.message)
        ensure
          leave << true
          worker.join
        end
        assert_same adapter, ActiveRecord::Base.lease_connection
        assert_equal 2, adapter.select_value("SELECT count(*) FROM widgets")
      ensure
        pool.unpin_connection!
      end
    RUBY
  end

  def test_qsql_write_shares_the_transaction_without_running_model_callbacks
    boot <<~RUBY
      committed = []
      class Widget < ActiveRecord::Base
        validates :label, exclusion: { in: ["sql_only"] }
      end
      Widget.after_commit { committed << label }

      Widget.transaction do
        assert_raises(ActiveRecord::RecordInvalid) { Widget.create!(label: "sql_only") }
        Widget.create!(label: "model_write")
        Qsql.with { |db| assert_equal 1, ItemQueries::Insert.call(db, label: "sql_only") }
        assert Widget.exists?(label: "sql_only"), "the qsql write is visible to Rails before commit"
        assert_empty committed
      end
      assert Widget.exists?(label: "sql_only")
      assert_equal ["model_write"], committed
    RUBY
  end

  def test_source_transaction_uses_the_selected_owner_and_releases_its_checkout
    boot <<~RUBY
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to shards: { default: { writing: :primary }, other: { writing: :alternate } }
      end

      events = []
      ApplicationRecord.connected_to(role: :writing, shard: :other) do
        refute ApplicationRecord.connection_pool.active_connection?
        result = Qsql.source.transaction(connection_owner: ApplicationRecord) do |db, transaction|
          adapter = ApplicationRecord.lease_connection
          assert_same transaction, ApplicationRecord.current_transaction
          assert_same adapter.raw_connection, db.pg
          assert_equal PG::PQTRANS_INTRANS, db.pg.transaction_status
          assert_equal adapter.select_value("SELECT pg_backend_pid()"), db.catalog("SELECT pg_backend_pid()").dig(0, 0).to_i
          assert_equal "alternate", ItemQueries::First.call(db)
          ItemQueries::Insert.call(db, label: "alternate write")
          assert_equal 2, adapter.select_value("SELECT COUNT(*) FROM widgets")
          transaction.after_commit { events << :commit }
          transaction.after_rollback { events << :rollback }
          assert_empty events
          :result
        end
        assert_equal :result, result
        refute ApplicationRecord.connection_pool.active_connection?
        assert_equal [:commit], events
      end
      assert_equal 1, ActiveRecord::Base.with_connection { |c| c.select_value("SELECT COUNT(*) FROM widgets") }
    RUBY
  end

  def test_source_transaction_joins_and_promotes_or_rolls_back_savepoint_callbacks
    boot <<~RUBY
      base = ActiveRecord::Base
      events = []
      base.transaction do |outer|
        Qsql.source.transaction do |db, joined|
          assert_same outer, joined
          ItemQueries::Insert.call(db, label: "joined")
          joined.after_rollback { events << :joined_rollback }
        end
        Qsql.source.transaction(requires_new: true) do |db, inner|
          refute_same outer, inner
          ItemQueries::Insert.call(db, label: "rolled back at savepoint")
          inner.after_commit { events << :unexpected_commit }
          inner.after_rollback { events << :savepoint_rollback }
          raise ActiveRecord::Rollback
        end
        assert_equal [:savepoint_rollback], events
        assert_equal 2, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
        Qsql.source.transaction(requires_new: true) do |db, inner|
          ItemQueries::Insert.call(db, label: "released savepoint")
          inner.after_commit { events << :unexpected_commit }
          inner.after_rollback { events << :promoted_rollback }
        end
        assert_equal [:savepoint_rollback], events
        raise ActiveRecord::Rollback
      end
      assert_equal [:savepoint_rollback, :joined_rollback, :promoted_rollback], events
      assert_equal 1, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")

      base.transaction do
        Qsql.source.transaction(requires_new: true) do |db, inner|
          ItemQueries::Insert.call(db, label: "committed savepoint")
          inner.after_commit { events << :promoted_commit }
        end
        refute_includes events, :promoted_commit
      end
      assert_equal :promoted_commit, events.last
      assert_equal 2, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
    RUBY
  end

  def test_rails_owns_even_an_idle_qsql_transaction
    boot <<~RUBY
      check = ->(db) do
        status = db.pg.transaction_status
        error = assert_raises(Qsql::Error) { db.transaction { flunk "raw transaction ran" } }
        assert_includes error.message, "Qsql.source.transaction"
        assert_includes error.message, "connection_owner:"
        assert_equal status, db.pg.transaction_status
      end
      Qsql.with { |db| check.call(db) }
      Qsql.source.transaction { |db, _| check.call(db) }
    RUBY
  end

  def test_rescued_pg_error_rolls_back_instead_of_running_commit_callbacks
    boot <<~RUBY
      events = []
      fail_scope = ->(db, tx) do
        tx.after_commit { events << :wrong }
        tx.after_rollback { events << :rollback }
        ItemQueries::Insert.call(db, label: "rolled back")
        assert_raises(PG::DivisionByZero) { db.catalog("SELECT 1 / 0") }
        :not_success
      end
      assert_raises(Qsql::TransactionRolledBack) { Qsql.source.transaction(&fail_scope) }
      base = ActiveRecord::Base
      base.transaction do
        adapter = base.lease_connection
        assert_equal 1, adapter.select_value("SELECT count(*) FROM widgets") # force a savepoint
        assert_raises(Qsql::TransactionRolledBack) { Qsql.source.transaction(requires_new: true, &fail_scope) }
        assert_equal 1, adapter.select_value("SELECT count(*) FROM widgets")
      end
      assert_raises(Qsql::TransactionRolledBack) do
        base.transaction do
          # A join can't repair its parent if the application rescues here.
          assert_raises(Qsql::TransactionRolledBack) { Qsql.source.transaction(&fail_scope) }
        end
      end
      assert_equal [:rollback] * 3, events
      assert_equal 1, base.lease_connection.select_value("SELECT count(*) FROM widgets")

      assert_equal :nonlocal, catch(:done) {
        Qsql.source.transaction do |db, tx|
          tx.after_commit { events << :commit }
          throw :done, :nonlocal
        end
      }
      assert_equal :commit, events.last
      original = RuntimeError.new("block error after PG error")
      raised = assert_raises(RuntimeError) do
        Qsql.source.transaction do |db, _|
          assert_raises(PG::DivisionByZero) { db.catalog("SELECT 1 / 0") }
          raise original
        end
      end
      assert_same original, raised
    RUBY
  end

  def test_plain_rails_commit_rejects_aborted_transactions_in_both_lease_orders
    boot <<~RUBY
      base = ActiveRecord::Base
      adapter = base.lease_connection
      events = []
      fail_scope = ->(db, tx) do
        tx.after_commit { events << :wrong }
        tx.after_rollback { events << :rollback }
        ItemQueries::Insert.call(db, label: "rolled back")
        assert_raises(PG::DivisionByZero) { db.catalog("SELECT 1 / 0") }
        :not_success
      end
      assert_raises(Qsql::TransactionRolledBack) do
        base.transaction { |tx| Qsql.with { |db| fail_scope.call(db, tx) } }
      end
      assert_equal [:rollback], events
      assert_equal 1, adapter.select_value("SELECT count(*) FROM widgets")
      assert_raises(Qsql::TransactionRolledBack) do
        Qsql.with { |db| base.transaction { |tx| fail_scope.call(db, tx) } }
      end
      assert_equal [:rollback, :rollback], events
      assert_equal 1, adapter.select_value("SELECT count(*) FROM widgets")

      # A materialized, pure Rails transaction on the same adapter is not enlisted.
      def adapter.qsql_check_transaction_status! = raise("qsql guard escaped its transaction")
      result = base.transaction do |tx|
        tx.after_commit { events << :pure_commit }
        adapter.select_value("SELECT label FROM widgets")
      end
      assert_equal "primary", result
      assert_equal :pure_commit, events.last
    RUBY
  end

  def test_only_transactions_that_qsql_took_part_in_are_checked_at_commit
    boot <<~RUBY
      base = ActiveRecord::Base
      forgetting = %i[reset! disconnect! reconnect!]
      labels = -> { Qsql.with { |db| db.catalog("SELECT label FROM widgets").flatten } }
      insert = ->(label) { Qsql.with { |db| ItemQueries::Insert.call(db, label:) } }
      # Rails commits after a rescued database error, although PostgreSQL then rolls back.
      rescued_error = lambda do |*|
        base.with_connection { |adapter| adapter.execute("SELECT 1 / 0") }
      rescue ActiveRecord::StatementInvalid
        :rescued
      end
      assert_equal :rescued, base.transaction(&rescued_error)

      # Rails forgot the transaction that qsql was in.
      forgetting.product([nil, :repeatable_read]).each do |forget, isolation|
        base.with_connection do |adapter|
          adapter.begin_transaction(joinable: false)
          insert.call("forgotten")
          adapter.public_send(forget)
        end
        assert_equal :rescued, base.transaction(isolation:, &rescued_error), "\#{forget}, isolation: \#{isolation.inspect}"
      end
      assert_equal ["primary"], labels.call

      # Committed early, as strong_migrations does, so nothing is lost.
      commit_early = -> { base.with_connection(&:commit_db_transaction) }
      base.transaction { insert.call("before an early commit"); commit_early.call }
      base.transaction { commit_early.call; insert.call("after an early commit") }
      assert_equal ["primary", "before an early commit", "after an early commit"], labels.call
    RUBY
  end

  def test_lost_transactions_that_qsql_took_part_in_never_look_committed
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write "ItemQueries::Terminate = ItemQueries.value(\"SELECT pg_terminate_backend(pg_backend_pid()) AS stopped\")\n"
    end
    boot <<~RUBY
      base = ActiveRecord::Base
      labels = -> { Qsql.with { |db| db.catalog("SELECT label FROM widgets").flatten } }
      insert = ->(label) { Qsql.with { |db| ItemQueries::Insert.call(db, label:) } }
      before_commit = ->(&callback) { base.with_connection { |adapter| adapter.current_transaction.before_commit(&callback) } }
      committed = []
      lost = lambda do |message, &work|
        assert_raises(Qsql::TransactionRolledBack, message) do
          base.transaction do |tx|
            tx.after_commit { committed << message }
            before_commit.call { insert.call("before commit") } # as belongs_to touch: true writes
            work.call
          end
        end
        assert_equal ["primary"], labels.call, message
      end

      %i[reset! disconnect! reconnect!].each do |forget|
        lost.("\#{forget}") { insert.call("lost"); base.with_connection(&forget) }
        # Another transaction on the same connection must not hide it.
        lost.("\#{forget}, then another transaction") do
          insert.call("lost")
          base.with_connection(&forget)
          base.transaction { base.with_connection { |adapter| adapter.execute("SELECT 1") } }
        end
      end
      # Transactions around the one that used qsql count too, however that one ended.
      in_outer = ->(sql) { base.with_connection { |adapter| adapter.execute(sql) } }
      failure = -> { assert_raises(ActiveRecord::StatementInvalid) { in_outer.call("SELECT 1 / 0") } }
      [nil, ActiveRecord::Rollback].each do |ending|
        lost.("after a nested \#{ending || "commit"}") do
          base.transaction(requires_new: true) { insert.call("lost"); raise ending if ending }
          failure.call
        end
      end
      # before_commit callbacks can lose the work, too.
      [failure, -> { base.with_connection(&:reset!) }].each_with_index do |lose, i|
        lost.("before_commit loss \#{i}") { insert.call("lost"); before_commit.call(&lose) }
      end
      lost.("early commit of a failed transaction") do
        insert.call("lost")
        failure.call
        base.with_connection { |adapter| adapter.commit_db_transaction; adapter.begin_db_transaction }
      end
      nested_losses = %i[reset! disconnect! reconnect!].map { |forget| -> { base.with_connection(&forget) } }
      nested_losses << -> { Qsql.with { |db| ItemQueries::Terminate.call(db) } }
      nested_losses.each_with_index do |lose, i|
        lost.("nested loss \#{i}, rescued outside") do
          in_outer.call("INSERT INTO widgets (label) VALUES ('Rails only')")
          assert_raises(StandardError) { base.transaction(requires_new: true) { insert.call("lost"); lose.call } }
        end
      end

      # A transaction opened after a reset in the same block has to begin before qsql writes in it.
      Qsql.with do |db|
        base.with_connection(&:reset!)
        base.transaction { ItemQueries::Insert.call(db, label: "undone"); raise ActiveRecord::Rollback }
        lost.("opened after a reset") do
          base.with_connection { |adapter| adapter.execute("SELECT 1") }
          assert_raises(ActiveRecord::NotNullViolation) { ItemQueries::Insert.call(db, label: nil) }
        end
      end
      assert_equal ["primary"], labels.call
      assert_empty committed
    RUBY
  end

  def test_rails_transaction_options_are_forwarded_with_and_without_a_qsql_lease
    boot <<~RUBY
      base = ActiveRecord::Base
      adapter = base.lease_connection
      Qsql.with { |db| assert_same adapter.raw_connection, db.pg }

      run = -> do
        base.transaction(isolation: :serializable, joinable: false) do
          refute adapter.current_transaction.joinable?
          assert_equal "serializable", adapter.select_value("SHOW transaction_isolation")
          :committed
        end
      end

      assert_equal :committed, run.call
      Qsql.with { assert_equal :committed, run.call }
    RUBY
  end

  def test_plain_rails_requires_new_with_qsql_rolls_back_only_the_failed_scope
    boot <<~RUBY
      base = ActiveRecord::Base
      events = []
      fail_scope = ->(db, inner) do
        inner.after_commit { events << :wrong }
        inner.after_rollback { events << :inner_rollback }
        ItemQueries::Insert.call(db, label: "lost")
        assert_raises(PG::DivisionByZero) { db.catalog("SELECT 1 / 0") }
      end
      base.transaction do |outer|
        outer.after_commit { events << :outer_commit }
        # The untouched parent allows Rails to restart rather than use a savepoint.
        assert_raises(Qsql::TransactionRolledBack) do
          base.transaction(requires_new: true) { |inner| Qsql.with { |db| fail_scope.call(db, inner) } }
        end
        assert_equal [:inner_rollback], events
        assert_equal 1, base.lease_connection.select_value("SELECT count(*) FROM widgets")
      end
      Qsql.with do |db|
        base.transaction do |outer|
          outer.after_commit { events << :outer_commit }
          ItemQueries::Insert.call(db, label: "keep")
          assert_raises(Qsql::TransactionRolledBack) do
            base.transaction(requires_new: true) { |inner| fail_scope.call(db, inner) }
          end
          assert_equal [:inner_rollback, :outer_commit, :inner_rollback], events
        end
      end
      assert_equal [:inner_rollback, :outer_commit] * 2, events
      assert_equal %w[primary keep], base.lease_connection.select_values("SELECT label FROM widgets ORDER BY id")
    RUBY
  end

  def test_rails_savepoint_rollback_preserves_an_earlier_qsql_pipeline_write
    boot <<~RUBY
      base = ActiveRecord::Base
      events = []
      Qsql.with do |db|
        base.transaction do |outer|
          # No Rails query has marked the parent dirty. The pipeline's write
          # would be lost if Rails restarted the parent on nested rollback.
          db.pipeline { |batch| batch.call(ItemQueries::Insert, label: "from pipeline") }
          outer.after_commit { events << :outer_commit }
          base.transaction(requires_new: true) do |inner|
            inner.after_rollback { events << :inner_rollback }
            ItemQueries::Insert.call(db, label: "lost")
            raise ActiveRecord::Rollback
          end
        end
      end
      assert_equal [:inner_rollback, :outer_commit], events
      assert_equal ["primary", "from pipeline"], base.lease_connection.select_values("SELECT label FROM widgets ORDER BY id")
    RUBY
  end

  def test_retired_frontend_rollback_invalidates_the_active_record_query_cache
    boot <<~RUBY
      class Widget < ActiveRecord::Base; end
      original = RuntimeError.new("original failure")
      ActiveRecord::Base.cache do
        error = assert_raises(RuntimeError) do
          ActiveRecord::Base.transaction do
            Qsql.with do |db|
              ItemQueries::Insert.call(db, label: "not committed")
              assert_equal 2, Widget.count # cache the uncommitted result
              db.retire!
              raise original
            end
          end
        end
        assert_same original, error
        assert_equal 1, Widget.count # same SQL and cache scope after rollback
      end
    RUBY
  end

  def test_retired_frontend_preserves_original_failure_and_returns_a_usable_rails_lease
    boot <<~RUBY
      base = ActiveRecord::Base
      [false, true].each do |use_savepoint|
        original = RuntimeError.new("original failure")
        commits = []
        error = assert_raises(RuntimeError) do
          base.transaction do
            base.lease_connection.select_value("SELECT 1") if use_savepoint
            begin
              Qsql.source.transaction(requires_new: true) do |db, tx|
                tx.after_commit { commits << :wrong }
                ItemQueries::Insert.call(db, label: "lost write")
                db.retire!
                raise original
              end
            rescue RuntimeError
              assert_raises(PG::ConnectionBad) { Qsql.with { flunk "reconnected in transaction" } }
              raise
            end
          end
        end
        assert_same original, error
        assert_empty commits
        base.with_connection do |adapter|
          assert_equal 1, adapter.select_value("SELECT count(*) FROM widgets")
        end
      end
    RUBY
  end

  def test_scoped_raw_access_preserves_lazy_transactions_and_intentional_raw_access
    boot <<~RUBY
      base = ActiveRecord::Base
      adapter = base.lease_connection
      manager = adapter.transaction_manager
      assert manager.lazy_transactions_enabled?
      assert_raises(RuntimeError) do
        Qsql.with do |db|
          Qsql.with { |nested| assert_same db, nested }
          base.transaction do
            assert_equal PG::PQTRANS_INTRANS, db.pg.transaction_status
            ItemQueries::Insert.call(db, label: "rollback")
            raise ActiveRecord::Rollback
          end
          raise "leave qsql"
        end
      end
      assert manager.lazy_transactions_enabled?
      sql = []
      ActiveSupport::Notifications.subscribed(->(event) { sql << event.payload[:sql] }, "sql.active_record") do
        base.transaction { refute adapter.current_transaction.materialized? }
      end
      assert_empty sql
      Qsql.with { Qsql.with { adapter.raw_connection } }
      refute manager.lazy_transactions_enabled?, "user raw access during qsql must stick"
      Qsql.with { |db| assert_equal "primary", ItemQueries::First.call(db) }
      refute manager.lazy_transactions_enabled?, "qsql must not undo a preexisting disable"
    RUBY
  end

  def test_source_transaction_propagates_qsql_failure_without_replay
    boot <<~RUBY
      module FailureQueries
        extend Qsql::Queries
        Fail = value("SELECT 9 / :n::int AS n")
      end
      attempts = 0
      events = []
      base = ActiveRecord::Base
      base.transaction do
        base.lease_connection.execute("SELECT 1") # force a real savepoint, not Rails' restart optimization
        error = assert_raises(ActiveRecord::StatementInvalid) do
          Qsql.source.transaction(requires_new: true) do |db, transaction|
            attempts += 1
            transaction.after_commit { events << :unexpected_commit }
            transaction.after_rollback { events << :rollback }
            db.pipeline do |batch|
              batch.call(ItemQueries::Insert, label: "rolled back")
              batch.call(FailureQueries::Fail, n: 0)
            end
          end
        end
        assert_instance_of PG::DivisionByZero, error.cause
        assert_equal [:rollback], events
        assert_equal 1, attempts
        assert_equal 1, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
        Qsql.with { |db| ItemQueries::Insert.call(db, label: "still usable") }
      end
      assert_equal 2, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
    RUBY
  end

  def test_checked_hydration_preserves_types_sti_and_the_normal_model_lifecycle
    boot <<~RUBY
      base = ActiveRecord::Base
      base.lease_connection.execute(<<~SQL)
        CREATE TYPE hydration_mood AS ENUM ('ok', 'sad');
        CREATE TABLE markers (
          marker_id bigint PRIMARY KEY, type text, version integer NOT NULL DEFAULT 0,
          phase integer NOT NULL, mood hydration_mood NOT NULL, note text, visible boolean NOT NULL,
          updated_at timestamp(6) NOT NULL, created_at timestamptz(6) NOT NULL
        );
        INSERT INTO markers VALUES (4294967297, 'SpecialMarker', 0, 1, 'ok', NULL, false,
          '2026-01-02 03:04:05.123456', '2026-01-02 05:04:05.654321+02');
      SQL
      class Marker < ActiveRecord::Base
        self.primary_key = "marker_id"
        self.locking_column = "version"
        enum :phase, { inactive: 0, active: 1 }
        validates :note, exclusion: { in: ["invalid"] }
      end
      class SpecialMarker < Marker
        self.locking_column = "version"
      end
      module MarkerQueries
        extend Qsql::Queries
        Find = one("SELECT marker_id AS mid, type, version, phase, mood, note, visible, updated_at, created_at, 1 AS extra FROM markers")
      end
      events = []
      Marker.after_find { events << :find }
      Marker.after_update { events << :update }
      Marker.after_destroy { events << :destroy }
      stock = Marker.find(4294967297)
      row = Qsql.with { |db| MarkerQueries::Find.call(db) }
      marker = Qsql::Rails.instantiate(Marker, row, columns: { marker_id: :mid })
      assert_instance_of SpecialMarker, marker
      assert marker.persisted?
      refute marker.changed?
      assert_equal stock.attributes, marker.attributes
      assert_equal 4294967297, marker.id
      assert_equal "active", marker.phase
      assert_equal "ok", marker.mood
      assert_nil marker.note
      assert_equal false, marker.visible
      assert_equal 123456, marker.updated_at.usec
      assert_equal 654321, marker.created_at.usec
      assert_equal [:find, :find], events
      assert_raises(ActiveRecord::RecordInvalid) { marker.update!(note: "invalid") }
      stock.update!(note: "first update")
      assert_raises(ActiveRecord::StaleObjectError) { marker.update!(note: "stale update") }
      fresh = Qsql.with { |db| MarkerQueries::Find.call(db) }
      marker = Qsql::Rails.instantiate(Marker, fresh, columns: { marker_id: :mid })
      marker.update!(note: "checked update")
      assert_equal 2, marker.version
      marker.destroy!
      assert_equal [:find, :find, :update, :find, :update, :destroy], events
      refute Marker.exists?(4294967297)
    RUBY
  end

  def test_checked_hydration_rejects_incomplete_or_incompatible_rows_before_callbacks
    boot <<~RUBY
      class Widget < ActiveRecord::Base
        after_find { raise "must not instantiate invalid projection" }
      end
      ActiveRecord::Base.lease_connection.execute(<<~SQL)
        ALTER TABLE widgets ADD COLUMN lock_version integer NOT NULL DEFAULT 0;
      SQL
      module ProjectionQueries
        extend Qsql::Queries
        MissingId = one("SELECT label, lock_version FROM widgets")
        MissingLock = one("SELECT id, label FROM widgets")
        TextId = one("SELECT id::text, label, lock_version FROM widgets")
        NullId = one("SELECT NULL::integer AS id, label, lock_version FROM widgets")
        Full = one("SELECT * FROM widgets")
      end
      Qsql.with do |db|
        { MissingId: /missing column "id"/, MissingLock: /missing column "lock_version"/,
          TextId: /expected integer [(]OID/, NullId: /must not be NULL/ }.each do |query, message|
          row = ProjectionQueries.const_get(query).call(db)
          assert_match message, assert_raises(ArgumentError) { Qsql::Rails.instantiate(Widget, row) }.message
        end
        row = ProjectionQueries::Full.call(db)
        assert_match(/unknown model columns/, assert_raises(ArgumentError) do
          Qsql::Rails.instantiate(Widget, row, columns: { typo: :id })
        end.message)
        assert_match(/missing column "typo"/, assert_raises(ArgumentError) do
          Qsql::Rails.instantiate(Widget, row, columns: { id: :typo })
        end.message)
        assert_match(/distinct row column/, assert_raises(ArgumentError) do
          Qsql::Rails.instantiate(Widget, row, columns: { id: :lock_version })
        end.message)
      end
      assert_raises(ArgumentError) { Qsql::Rails.instantiate(Widget, { id: 1 }) }
    RUBY
  end

  def test_checked_hydration_composite_key_local_timestamp_and_unsupported_database_types
    boot <<~RUBY
      ENV["TZ"] = "America/New_York"
      ActiveRecord.default_timezone = :local
      ActiveRecord::Base.lease_connection.execute(<<~SQL)
        CREATE TABLE members (team_id bigint, person_id uuid, seen_at timestamp, languages text[], PRIMARY KEY (team_id, person_id));
        INSERT INTO members VALUES (42, '00000000-0000-0000-0000-000000000042', '2026-03-01 08:30:00.000001', ARRAY['en', NULL]);
        CREATE TABLE payloads (id bigint PRIMARY KEY, document jsonb);
        INSERT INTO payloads VALUES (42, 'null'::jsonb);
        CREATE TABLE subnets (id bigint PRIMARY KEY, range cidr);
        INSERT INTO subnets VALUES (42, '10.0.0.0/8');
      SQL
      class Member < ActiveRecord::Base; end
      class Payload < ActiveRecord::Base; end
      class Subnet < ActiveRecord::Base; end
      module HydrationQueries
        extend Qsql::Queries
        MemberRow = one("SELECT * FROM members")
        PayloadRow = one("SELECT * FROM payloads")
        SubnetRow = one("SELECT * FROM subnets")
      end
      member, payload, subnet = Qsql.with do |db|
        [HydrationQueries::MemberRow.call(db), HydrationQueries::PayloadRow.call(db), HydrationQueries::SubnetRow.call(db)]
      end
      record = Qsql::Rails.instantiate(Member, member)
      assert_equal [42, "00000000-0000-0000-0000-000000000042"], record.id
      assert_equal Member.first.attributes, record.attributes
      assert_equal Time.local(2026, 3, 1, 8, 30, 0, 1), record.seen_at
      assert_equal ["en", nil], record.languages
      record.languages << "fr"
      assert record.languages_changed?
      record.save!
      assert_equal ["en", nil, "fr"], record.reload.languages
      document = Qsql::Rails.instantiate(Payload, payload)
      assert_equal Payload.first.attributes, document.attributes
      assert_equal ["null", "null"], [document.document_before_type_cast, Payload.first.document_before_type_cast]
      assert_match(/does not support cidr/, assert_raises(ArgumentError) { Qsql::Rails.instantiate(Subnet, subnet) }.message)
    RUBY
  end

  def test_discourse_shaped_json_jsonb_and_inet_models_hydrate_at_boot_like_finders
    @pg.exec(<<~SQL).clear
      SET search_path = #{@schema};
      CREATE TABLE users (
        id serial PRIMARY KEY, username text NOT NULL, ip_address inet, registration_ip_address inet,
        created_at timestamp(6) NOT NULL DEFAULT now(), updated_at timestamp(6) NOT NULL DEFAULT now()
      );
      CREATE TABLE reviewables (
        id bigserial PRIMARY KEY, type text NOT NULL, status integer NOT NULL DEFAULT 0, payload json,
        created_by_id integer NOT NULL, version integer NOT NULL DEFAULT 0,
        created_at timestamp(6) NOT NULL DEFAULT now(), updated_at timestamp(6) NOT NULL DEFAULT now()
      );
      CREATE TABLE chat_messages (
        id bigserial PRIMARY KEY, user_id integer NOT NULL, message text, blocks jsonb,
        created_at timestamp(6) NOT NULL DEFAULT now(), updated_at timestamp(6) NOT NULL DEFAULT now()
      );
      INSERT INTO users (username, ip_address, registration_ip_address) VALUES
        ('sam', '192.168.1.5/24', '2001:db8::1'), ('bot', NULL, '::ffff:10.0.0.1/120');
      INSERT INTO reviewables (type, payload, created_by_id) VALUES
        ('ReviewableUser', '{"username": "sam", "scrubbed_by": null, "flags": [true, 1.50]}', 1),
        ('ReviewableQueuedPost', '"raw text"', 2), ('ReviewableQueuedPost', 'null', 2), ('ReviewableUser', NULL, 1);
      INSERT INTO chat_messages (user_id, message, blocks) VALUES
        (1, 'hi', '[{"type": "actions", "elements": [{"type": "button", "text": "ok"}]}]'),
        (1, 'plain', NULL), (2, 'json null', 'null');
      RESET search_path;
    SQL
    # Loaded before qsql prepares hydration at boot, as eager loading would.
    File.write(File.join(@root, "config/initializers/discourse_models.rb"), <<~RUBY)
      class User < ActiveRecord::Base
        has_many :chat_messages, class_name: "ChatMessage"
      end
      class ChatMessage < ActiveRecord::Base
        belongs_to :user
      end
      class Reviewable < ActiveRecord::Base
        enum :status, { pending: 0, approved: 1 }
        belongs_to :created_by, class_name: "User"
      end
      class ReviewableUser < Reviewable; end
      class ReviewableQueuedPost < Reviewable; end
    RUBY
    File.write(File.join(@root, "app/queries/discourse_queries.rb"), <<~RUBY)
      module DiscourseQueries
        extend Qsql::Queries

        Messages = many("SELECT * FROM chat_messages WHERE user_id = ANY(:user_ids) ORDER BY id")
        Users = many("SELECT id AS user_id, username, ip_address, registration_ip_address, created_at, updated_at " \\
                     "FROM users WHERE id = ANY(:ids) ORDER BY id")
        Users.has_many(:chat_messages, Messages, key: :user_id, foreign_key: :user_id)
        UserRecords = Qsql::Rails.hydrate(Users.with(:chat_messages), "User", columns: { id: :user_id })
        Reviewables = many("SELECT * FROM reviewables ORDER BY id")
        ReviewableRecords = Qsql::Rails.hydrate(Reviewables, "Reviewable")
        Pending = many("SELECT * FROM reviewables WHERE status = 0").index_by(:id)
        PendingRecords = Qsql::Rails.project(Pending, "Reviewable")
        OneMessage = one("SELECT * FROM chat_messages WHERE id = :id")
      end
    RUBY
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      canonical = ->(value) do
        case value
        when IPAddr then [:ip, value.family, value.to_s, value.prefix]
        when Array then value.map { |item| canonical.(item) }
        when Hash then value.map { |key, item| [key, canonical.(item)] }
        else [value.class, value]
        end
      end
      assert DiscourseQueries::UserRecords.prepared?
      assert DiscourseQueries::ReviewableRecords.prepared?
      assert DiscourseQueries::PendingRecords.prepared?
      pool = User.connection_pool
      refute pool.active_connection?
      sql = []
      users, reviewables, pending, message = ActiveSupport::Notifications.subscribed(->(*, payload) { sql << payload[:sql] }, "sql.active_record") do
        pool.define_singleton_method(:checkout) { |*| raise "hydration checked out a Rails connection" }
        Qsql.with do |db|
          [DiscourseQueries::UserRecords.call(db, ids: [1, 2]), DiscourseQueries::ReviewableRecords.call(db),
           DiscourseQueries::PendingRecords.transform_values!(DiscourseQueries::Pending.call(db)),
           Qsql::Rails.instantiate(ChatMessage, DiscourseQueries::OneMessage.call(db, id: 3))]
        end
      ensure
        pool.singleton_class.remove_method(:checkout)
      end
      assert_empty sql

      assert_equal canonical.(User.order(:id).map(&:attributes)), canonical.(users.map(&:attributes))
      assert_equal canonical.(ChatMessage.where(user_id: 1).order(:id).map(&:attributes)), canonical.(users.first.chat_messages.map(&:attributes))
      assert_equal canonical.(Reviewable.order(:id).map(&:attributes)), canonical.(reviewables.map(&:attributes))
      assert_equal %w[ReviewableUser ReviewableQueuedPost ReviewableQueuedPost ReviewableUser], reviewables.map { |record| record.class.name }
      assert_equal canonical.(Reviewable.order(:id).to_h { |record| [record.id, record.attributes] }), canonical.(pending.transform_values(&:attributes))
      assert_equal canonical.(ChatMessage.find(3).attributes), canonical.(message.attributes)
      assert_equal ["192.168.1.0", 24, "::ffff:10.0.0.0", 120], [users[0].ip_address.to_s, users[0].ip_address.prefix,
                                                                  users[1].registration_ip_address.to_s, users[1].registration_ip_address.prefix]
      assert_equal ["raw text", "null", nil], [reviewables[1].payload, reviewables[2].payload_before_type_cast, reviewables[3].payload_before_type_cast]
      assert_equal "null", message.blocks_before_type_cast
      refute (users + reviewables + pending.values + users.first.chat_messages).any?(&:changed?)

      reviewables.first.payload["scrubbed_by"] = "admin"
      users.first.chat_messages.first.blocks.first["elements"] << { "type" => "button", "text" => "more" }
      users.first.registration_ip_address = "2001:db8::/32"
      assert_equal %w[payload], reviewables.first.changed
      assert_equal %w[blocks], users.first.chat_messages.first.changed
      assert_equal %w[registration_ip_address], users.first.changed
      [reviewables.first, users.first.chat_messages.first, users.first].each(&:save!)
      assert_equal "admin", Reviewable.find(1).payload["scrubbed_by"]
      assert_equal 2, ChatMessage.find(1).blocks.first["elements"].size
      assert_equal ["2001:db8::", 32], User.find(1).registration_ip_address.then { |ip| [ip.to_s, ip.prefix] }
    RUBY
  end

  def test_reconnecting_the_same_pg_object_clears_old_statement_names_before_a_transaction
    boot <<~RUBY
      base = ActiveRecord::Base
      adapter = base.lease_connection
      previous_db = Qsql.with do |db|
        assert_equal "primary", ItemQueries::First.call(db)
        assert_includes db.prepared, ItemQueries::First.pg_name if db.prepare?
        db
      end
      previous_pid = previous_db.pg.backend_pid
      adapter.reconnect!
      assert_same previous_db.pg, adapter.raw_connection
      refute_equal previous_pid, previous_db.pg.backend_pid

      base.transaction do
        Qsql.with do |db|
          assert_same previous_db, db
          assert_empty db.prepared
          assert_equal "primary", ItemQueries::First.call(db)
        end
      end
    RUBY
  end

  def test_reset_clears_qsql_on_same_frontend_even_with_rails_prepares_off
    boot <<~RUBY, "QSQL_RAILS_DISABLE_PREPARES" => "1"
      adapter = ActiveRecord::Base.lease_connection
      refute adapter.prepared_statements?
      # Qsql::Rails::Source respects Rails' prepared_statements: false by default.
      Qsql.with do |db|
        refute db.prepare?
        assert_equal "primary", ItemQueries::First.call(db)
        assert_empty db.prepared
      end
      # LifecycleHook#reset! also clears a connection explicitly wrapped with prepare: true.
      adapter.raw_connection.instance_variable_set(:@q_db, nil)
      db = Qsql.connect(adapter.raw_connection, prepare: true)
      assert_equal "primary", ItemQueries::First.call(db)
      refute_empty db.prepared
      pid = db.pg.backend_pid
      adapter.reset!
      assert_same db.pg, adapter.raw_connection
      assert_equal pid, db.pg.backend_pid
      assert_empty db.prepared
      assert_equal "primary", ItemQueries::First.call(db)
    RUBY
  end

  def test_rails_source_respects_unprepared_statement_and_timestamp_end_of_day_parity
    boot <<~RUBY
      adapter = ActiveRecord::Base.lease_connection
      if adapter.prepared_statements?
        Qsql.with do |db|
          assert db.prepare?
          assert_equal "primary", ItemQueries::First.call(db)
          assert_includes db.prepared, ItemQueries::First.pg_name
        end
        adapter.unprepared_statement do
          Qsql.with do |db|
            refute db.prepare?
            assert_equal "primary", ItemQueries::First.call(db)
          end
        end
        Qsql.with do |db|
          assert db.prepare?
          assert_equal "primary", ItemQueries::First.call(db)
        end
      end

      # Sub-microsecond Active Support end_of_day matches Active Record truncation without .floor(6).
      module StampParity
        extend Qsql::Queries
        Check = one("SELECT :ts::timestamp AS ts, :tstz::timestamptz AS tstz")
      end
      ["UTC", "America/New_York"].each do |zone_name|
        eod = Time.find_zone(zone_name).local(2026, 3, 4).end_of_day.freeze
        expected = eod.getutc.floor(6)
        Qsql.with do |db|
          row = StampParity::Check.call(db, ts: eod, tstz: eod)
          assert_equal expected, row.ts
          assert_equal expected, row.tstz.getutc
        end
      end
    RUBY
  end

  def test_rails_preserves_the_batch_error_if_a_retired_frontend_ends_the_transaction
    skip "requires tracked PgBouncer aliases" unless defined?(TestPgBouncer) && TestPgBouncer.url
    boot <<~RUBY
      module FailureQueries
        extend Qsql::Queries
        Divide = value("SELECT 9 / :n::int AS n")
        Later = value("SELECT 2 AS n")
      end
      old_pid = nil
      error = assert_raises(ActiveRecord::StatementInvalid) do
        ActiveRecord::Base.transaction do
          Qsql.with do |db|
            old_pid = db.pg.backend_pid
            ItemQueries::Insert.call(db, label: "not committed")
            db.pg.define_singleton_method(:close_prepared) { |*| raise PG::Error, "test Close failure" }
            db.pipeline { |p| p.call(FailureQueries::Divide, n: 0); p.call(FailureQueries::Later) }
          end
        end
      end
      assert_instance_of PG::DivisionByZero, error.cause
      Qsql.with do |db|
        refute_equal old_pid, db.pg.backend_pid
        assert_empty db.prepared
        assert_equal [["1"]], db.catalog("SELECT count(*) FROM widgets")
        assert_equal "primary", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_switching_rails_shards_uses_the_selected_connection
    boot <<~RUBY
      base = ActiveRecord::Base
      base.connects_to(shards: { default: { writing: :primary }, other: { writing: :alternate } })
      original = Qsql.with do |db|
        assert_equal "primary", ItemQueries::First.call(db)
        db
      end
      base.connected_to(role: :writing, shard: :other) do
        Qsql.with do |db|
          assert_same base.lease_connection.raw_connection, db.pg
          refute_same original, db
          assert_equal "alternate", ItemQueries::First.call(db)
        end
      end
      assert_same original, Qsql.with { |db| db }
    RUBY
  end

  def test_explicit_rails_connection_owner_follows_application_record_role
    boot <<~RUBY
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
        connects_to database: { writing: :primary, reading: :alternate }
      end

      ApplicationRecord.connected_to(role: :reading, prevent_writes: true) do
        adapter = ApplicationRecord.lease_connection
        assert_equal :reading, adapter.pool.role
        assert_equal "primary", Qsql.with { |db| ItemQueries::First.call(db) }
        Qsql.source.with(connection_owner: ApplicationRecord) do |db|
          assert_same adapter.raw_connection, db.pg
          assert_equal "alternate", ItemQueries::First.call(db)
          assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: "blocked") }
          refute_includes db.prepared, ItemQueries::Insert.pg_name
        end
      end

      Qsql.source.with(connection_owner: ApplicationRecord) do |db|
        assert_same ApplicationRecord.lease_connection.raw_connection, db.pg
        assert_equal "primary", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_read_only_rails_source_rejects_writable_cte_locks_and_merge
    boot <<~RUBY
      module GuardedWrites
        extend Qsql::Queries
        Cte = many("WITH inserted AS (INSERT INTO widgets (label) VALUES (:label) RETURNING id, label) SELECT * FROM inserted")
        Lock = one("WITH locked AS (SELECT id FROM widgets FOR UPDATE SKIP LOCKED) SELECT * FROM locked")
        Merge = exec("MERGE INTO widgets w USING (SELECT :label::text AS label) s ON w.label = s.label WHEN NOT MATCHED THEN INSERT (label) VALUES (s.label)")
      end
      ActiveRecord::Base.while_preventing_writes do
        Qsql.source.transaction do |db, _transaction|
          queries = [[GuardedWrites::Cte, { label: "cte" }], [GuardedWrites::Lock, {}]]
          queries << [GuardedWrites::Merge, { label: "merge" }] if db.pg.server_version >= 150_000
          queries.each do |query, binds|
            assert_raises(ActiveRecord::ReadOnlyError) { query.call(db, **binds) }
            refute_includes db.prepared, query.pg_name
          end
        end
      end
    RUBY
  end

  def test_rails_read_only_is_checked_before_send_and_server_error_is_translated
    boot <<~RUBY
      base = ActiveRecord::Base
      base.while_preventing_writes do
        Qsql.with do |db|
          assert_equal "primary", ItemQueries::First.call(db)
          error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: "blocked") }
          assert_match "ItemQueries::Insert", error.message
          error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Rename.call(db, label: "blocked") }
          assert_match "ItemQueries::Rename: write query (UPDATE)", error.message
          assert_raises(ActiveRecord::ReadOnlyError) do
            db.pipeline { |pipeline| pipeline.call(ItemQueries::Rename, label: "blocked in pipeline") }
          end
          assert_raises(ActiveRecord::ReadOnlyError) do
            db.unprepared.pipeline { |pipeline| pipeline.call(ItemQueries::Insert, label: "blocked in pipeline") }
          end
          refute_includes db.prepared, ItemQueries::Insert.pg_name
          assert_equal 1, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
        end
      end

      base.transaction do
        base.lease_connection.execute("SET TRANSACTION READ ONLY")
        assert !base.lease_connection.preventing_writes?
        events = []
        ActiveSupport::Notifications.subscribed(->(event) { events << event }, "sql.qsql") do
          Qsql.with do |db|
            error = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: "blocked by postgres") }
            assert_instance_of PG::ReadOnlySqlTransaction, error.cause
            assert_equal Qsql::ErrorSummary.new("ActiveRecord::ReadOnlyError", "25006"), events.fetch(0).payload.fetch(:error)
          end
        end
        assert_equal 1, events.size
        raise ActiveRecord::Rollback
      end
      base.transaction do
        base.lease_connection.execute("SET TRANSACTION READ ONLY")
        Qsql.with do |db|
          error = assert_raises(ActiveRecord::ReadOnlyError) do
            db.pipeline { |pipeline| pipeline.call(ItemQueries::Insert, label: "pipeline blocked by postgres") }
          end
          assert_instance_of PG::ReadOnlySqlTransaction, error.cause
        end
        raise ActiveRecord::Rollback
      end
      assert_equal 1, base.lease_connection.select_value("SELECT COUNT(*) FROM widgets")
    RUBY
  end

  def test_pipeline_invalidates_rails_cache_at_send_and_skips_genuine_no_ops
    boot <<~RUBY
      base = ActiveRecord::Base
      class Widget < ActiveRecord::Base; end
      module BulkWrites
        extend Qsql::Queries
        Touch = many("UPDATE widgets SET label = label WHERE id = ANY(:ids::int[]) RETURNING id").skip_if_empty(:ids)
      end
      base.cache do
        Qsql.with do |db|
          assert_equal "primary", Widget.find(1).label
          write = db.pipeline do |p|
            future = p.call(ItemQueries::Rename, label: "updated")
            assert_equal "primary", Widget.find(1).label
            future
          end
          assert_equal 1, write.value
          assert_equal "updated", Widget.find(1).label

          base.while_preventing_writes do
            assert_empty BulkWrites::Touch.call(db, ids: [])
            assert_empty db.pipeline { |p| p.call(BulkWrites::Touch, ids: []) }.value
            assert_raises(ActiveRecord::ReadOnlyError) do
              db.pipeline { |p| p.call(BulkWrites::Touch, ids: [1]) }
            end
          end
        end
      end
    RUBY
  end

  def test_qsql_exec_invalidates_active_record_query_cache
    boot <<~RUBY
      base = ActiveRecord::Base
      adapter = base.lease_connection
      base.cache do
        assert_equal 1, adapter.select_value("SELECT COUNT(*) FROM widgets")
        Qsql.with { |db| ItemQueries::Insert.call(db, label: "invalidates cache") }
        assert_equal 2, adapter.select_value("SELECT COUNT(*) FROM widgets")
      end
    RUBY
  end

  def test_query_definitions_are_reloaded_and_recompiled
    boot <<~RUBY
      old = ItemQueries::First
      File.write("app/queries/item_queries.rb", <<~QUERY)
        module ItemQueries
          extend Qsql::Queries
          First = value("SELECT 'reloaded'::text AS label")
        end
      QUERY
      Rails.application.reloader.reload!
      refute_same old, ItemQueries::First
      assert ItemQueries::First.compiled?
      assert_equal [ItemQueries::First], Qsql.queries.select { |query| query.name.start_with?("ItemQueries::") }
      assert_equal "reloaded", Qsql.with { |db| ItemQueries::First.call(db) }
    RUBY
  end

  def test_skip_boot_by_config_or_environment_does_not_checkout
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/never_load.rb"), 'raise "skip_boot loaded a declared model"')
    [%w[QSQL_RAILS_TEST_SKIP_BOOT 1], %w[QSQL_SKIP_BOOT 1]].each do |key, value|
      boot <<~RUBY, key => value, "QSQL_RAILS_TEST_PRELOAD_MODEL_METADATA" => "NeverLoad"
        check = -> do
          refute ItemQueries::First.compiled?
          refute ExtraQueries::Slow.compiled?
          refute ActiveRecord::Base.connection_pool.connected?
        end
        check.call
        Rails.application.reloader.reload!
        check.call
      RUBY
    end
  end

  def test_notification_bridge_skips_timing_and_events_without_a_listener_for_the_current_name
    boot <<~RUBY
      notifications = ActiveSupport::Notifications
      assert_equal 1, Qsql.subscribers.size # the default bridge is installed
      refute notifications.notifier.listening?("sql.qsql")
      direct = Qsql.subscribe { flunk "called an unsubscribed listener" }
      Qsql.unsubscribe(direct)
      batches = []
      Qsql.subscribe(:pipeline) { |event| batches << [event.statement_count, event.sync_count] }

      checks = []
      notifier = notifications.notifier
      listening = notifier.method(:listening?)
      notifier.define_singleton_method(:listening?) do |name|
        checks << name if name == "sql.qsql" || name == "sql.qsql.shadow"
        listening.call(name)
      end
      Qsql::Instrumentation.define_singleton_method(:now) { raise Minitest::Assertion, "timed an unobserved statement" }
      Qsql::Event.define_singleton_method(:new) { raise Minitest::Assertion, "built an unobserved statement event" }

      query = ItemQueries::First
      read = ->(db) do
        assert_equal "primary", query.call(db)
        futures = db.pipeline { |p| [p.call(query), p.call(query)] }
        assert_equal %w[primary primary], futures.map(&:value)
      end
      Qsql.with do |db|
        read.call(db)
        notifications.subscribed(->(*) { flunk "published to the wrong name" }, "sql.qsql") do
          Qsql::Rails.with_notification_name("sql.qsql.shadow") { read.call(db) }
        end
      end

      assert_equal %w[sql.qsql sql.qsql sql.qsql.shadow sql.qsql.shadow], checks # once per call or batch
      assert_equal [[2, 1], [2, 1]], batches
    RUBY
  end

  def test_direct_and_rails_statement_subscribers_keep_registration_order_and_unsubscribe_independently
    boot <<~RUBY
      Qsql.unsubscribe(Qsql.subscribers.fetch(0))
      calls = []
      first = Qsql.subscribe { calls << :first }
      bridge = Qsql::Rails.install_notifications
      Qsql.subscribe { calls << :last }
      rails = ->(_event) { calls << :rails }
      query = ItemQueries::First
      read = ->(db) do
        assert_equal "primary", query.call(db)
        assert_equal "primary", db.pipeline { |p| p.call(query) }.value
      end

      Qsql.with do |db|
        read.call(db)
        assert_equal %i[first last first last], calls
        calls.clear
        ActiveSupport::Notifications.subscribed(rails, "sql.qsql") do
          read.call(db)
          assert_equal %i[first rails last first rails last], calls
          calls.clear
          Qsql.unsubscribe(first)
          Qsql.unsubscribe(bridge)
          read.call(db)
          assert_equal %i[last last], calls
        end
      end
    RUBY
  end

  def test_auxiliary_reads_can_publish_on_a_separate_notification_channel
    boot <<~RUBY
      events = []
      notifications = ActiveSupport::Notifications
      refute notifications.notifier.listening?("sql.qsql")
      notifications.subscribed(->(event) { events << event.name }, "sql.qsql.shadow") do
        Qsql.with do |db|
          Qsql::Rails.with_notification_name("sql.qsql.shadow") do
            assert_equal "primary", ItemQueries::First.call(db)
            assert_equal "primary", db.pipeline { |p| p.call(ItemQueries::First) }.value
          end
          ItemQueries::First.call(db)
        end
      end
      assert_equal ["sql.qsql.shadow", "sql.qsql.shadow"], events
    RUBY
  end

  def test_notification_bridge_does_not_publish_server_details_or_translated_causes
    @pg.exec(<<~SQL).clear
      CREATE FUNCTION #{@schema}.reject_widget() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'sample server message' USING ERRCODE = '25006', DETAIL = NEW.label;
      END $$;
      CREATE TRIGGER reject_widget BEFORE INSERT ON #{@schema}.widgets
        FOR EACH ROW EXECUTE FUNCTION #{@schema}.reject_widget();
    SQL
    boot <<~RUBY
      events = []
      marker = "sample-private-widget"
      ActiveSupport::Notifications.subscribed(->(event) { events << event }, "sql.qsql") do
        Qsql.with do |db|
          direct = assert_raises(ActiveRecord::ReadOnlyError) { ItemQueries::Insert.call(db, label: marker) }
          pipelined = assert_raises(ActiveRecord::ReadOnlyError) do
            db.pipeline { |p| p.call(ItemQueries::Insert, label: marker) }
          end
          [direct, pipelined].each do |error|
            assert_instance_of PG::ReadOnlySqlTransaction, error.cause
            assert_equal marker, error.cause.result.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL)
            assert_includes error.message, marker
          end
        end
      end
      assert_equal 2, events.size
      events.each do |event|
        payload = event.payload
        assert_equal Qsql::ErrorSummary.new("ActiveRecord::ReadOnlyError", "25006"), payload.fetch(:error)
        refute_includes payload.inspect, marker
        refute_includes payload.inspect, "sample server message"
      end
    RUBY
  end

  def test_notification_bridge_preserves_payload_and_elapsed_time
    boot <<~RUBY
      notifications = ActiveSupport::Notifications
      events = []
      monotonic = []
      timed = notifications.monotonic_subscribe("sql.qsql") do |name, start, finish, id, payload|
        monotonic << [name, start, finish, id, payload]
      end
      notifications.subscribed(->(event) { events << event }, "sql.qsql") do
        Qsql.with do |db|
          assert_equal 42, ExtraQueries::Slow.call(db)
          assert_equal 42, db.pipeline { |p| p.call(ExtraQueries::Slow) }.value
          assert_equal 2, events.size
          assert_equal 2, monotonic.size
          events.zip(monotonic).each do |event, (_, start, finish)|
            assert_equal "sql.qsql", event.name
            assert_equal "ExtraQueries::Slow", event.payload.fetch(:label)
            assert_equal "ExtraQueries::Slow", event.payload.fetch(:name)
            assert_equal ExtraQueries::Slow.sql, event.payload.fetch(:sql)
            assert_equal true, event.payload.fetch(:prepared)
            assert_equal 1, event.payload.fetch(:rows)
            assert_same db.pg, event.payload.fetch(:connection)
            assert_operator event.duration, :>=, 15
            assert_in_delta event.payload.fetch(:duration) * 1000, event.duration, 0.01
            assert_in_delta event.duration, (finish - start) * 1000, 0.01
          end
        end
      end
      notifications.unsubscribe(timed)
    RUBY
  end

  def rake(task, env: FORBID_BOOT)
    child(Gem.bin_path("rake", "rake"), task, env:)
  end

  def test_rake_tasks_discover_queries_and_check_rails_search_path_without_boot
    stdout, stderr, status = rake("qsql:check")
    assert status.success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, "ok   ItemQueries::First"
    assert_includes stdout, "ok   ExtraQueries::Slow"
    assert_includes stdout, "5 statements: 5 ok"

    overrides = FORBID_BOOT.merge("DATABASE_URL" => @env.fetch("QSQL_RAILS_TEST_DB_URL") || "postgres:///#{@pg.db}",
                                 "QSQL_RAILS_TEST_DB_URL" => nil, "QSQL_RAILS_TEST_DB_NAME" => "qsql_unused_database")
    stdout, stderr, status = rake("qsql:check:json", env: overrides)
    assert status.success?, "#{stdout}\n#{stderr}"
    results = JSON.parse(stdout)
    assert_equal %w[ItemQueries::First ItemQueries::Insert ItemQueries::Rename ItemQueries::Tag ExtraQueries::Slow].sort,
                 results.map { |entry| entry.fetch("name") }.sort
    assert results.all? { |entry| entry.fetch("status") == "ok" }
    assert_equal({ "ItemQueries::Insert" => "INSERT", "ItemQueries::Rename" => "UPDATE" },
                 results.filter_map { |entry| [entry["name"], entry["writes"]] if entry["writes"] }.to_h)
  end

  def test_rake_check_accepts_model_metadata_and_hydration_declarations_without_loading_models
    File.write(File.join(@root, "extra_queries/hydration_queries.rb"), <<~RUBY)
      require "qsql"
      module HydrationQueries
        extend Qsql::Queries
        Row = one("SELECT id, label FROM widgets LIMIT 1")
        WidgetRecord = Qsql::Rails.hydrate(Row, "ModelThatMustNotBeLoaded")
      end
    RUBY
    stdout, stderr, status = rake("qsql:check:json", env: FORBID_BOOT.merge(
      "QSQL_RAILS_TEST_PRELOAD_MODEL_METADATA" => "MetadataModelThatMustNotBeLoaded"))
    assert status.success?, "#{stdout}\n#{stderr}"
    result = JSON.parse(stdout).find { |entry| entry["name"] == "HydrationQueries::Row" }
    assert_equal "ok", result.fetch("status")
  end

  def test_rake_strict_mode_uses_the_configured_variant_limit_without_boot
    File.write(File.join(@root, "extra_queries/filtered_queries.rb"), <<~RUBY)
      module FilteredQueries
        extend Qsql::Queries
        List = value("SELECT 1 AS n /*small*/").optional(:small, "LIMIT 1")
      end
    RUBY
    env = FORBID_BOOT.merge("QSQL_CHECK_STRICT" => "1", "QSQL_MAX_VARIANTS" => "1")
    stdout, stderr, status = rake("qsql:check:json", env:)
    assert_equal 1, status.exitstatus, stderr
    gap = JSON.parse(stdout).find { |entry| entry["coverage"] == "incomplete" }
    assert_equal ["FilteredQueries::List", "fail"], gap.values_at("name", "status")
    stdout, stderr, status = rake("qsql:check:json", env: env.merge("QSQL_MAX_VARIANTS" => "2"))
    assert status.success?, "#{stdout}\n#{stderr}"
    refute JSON.parse(stdout).any? { |entry| entry["coverage"] }
  end

  def test_rake_check_fails_on_bad_queries_and_redacts_db_config_errors
    file = File.join(@root, "extra_queries/broken_queries.rb")
    File.write(file, "module BrokenQueries; extend Qsql::Queries; Broken = value('SELECT missing FROM widgets'); end\n")
    stdout, stderr, status = rake("qsql:check:json")
    assert_equal 1, status.exitstatus, stderr
    failure = JSON.parse(stdout).find { |entry| entry.fetch("name") == "BrokenQueries::Broken" }
    assert_equal "fail", failure.fetch("status")
    assert_equal "42703", failure.fetch("sqlstate")

    secret = "sentinel-secret-from-database-config"
    stdout, stderr, status = rake("qsql:check", env: FORBID_BOOT.merge("QSQL_RAILS_TEST_INVALID_SSLMODE" => secret))
    assert_equal 1, status.exitstatus
    assert_includes stderr, "could not connect using the Rails database configuration"
    refute_includes stdout + stderr, secret
  end

  def test_rake_check_supports_config_scan_globs_without_loading_models
    models_dir = File.join(@root, "app/models")
    FileUtils.mkdir_p(models_dir)
    File.write(File.join(models_dir, "plain_model.rb"), "raise 'must not load plain model'\nclass PlainModel; end\n")
    File.write(File.join(models_dir, "post_timing.rb"), <<~'RUBY')
      raise "must not load PostTiming"
      class PostTiming
        module SQL
          extend ::Qsql::Queries
          fragment :widget_table, "widgets"
        end

        def self.first_label(db) = SQL::FirstLabel.call(db)

        module SQL
          FirstLabel = value("SELECT label FROM {widget_table} ORDER BY id LIMIT 1")
        end

        module SQL
          CountWidgets = value("SELECT count(*) FROM {widget_table}").custom_plan
        end
      end
    RUBY

    # Checks both standalone query_globs and scanned models together under --strict and --static-sql.
    env = FORBID_BOOT.merge(
      "QSQL_RAILS_TEST_SCAN_GLOBS" => "app/models/**/*.rb",
      "QSQL_CHECK_STRICT" => "1",
      "QSQL_CHECK_STATIC_SQL" => "1"
    )
    stdout, stderr, status = rake("qsql:check:json", env:)
    assert status.success?, "#{stdout}\n#{stderr}"
    names = JSON.parse(stdout).to_h { |entry| [entry.fetch("name"), entry.fetch("plan")] }
    assert_equal "prepared", names["ItemQueries::First"]
    assert_equal "prepared", names["PostTiming::SQL::FirstLabel"]
    assert_equal "custom", names["PostTiming::SQL::CountWidgets"]

    # Works when query_globs is empty and only scan_globs defines queries.
    stdout, stderr, status = rake("qsql:check:json", env: env.merge("QSQL_RAILS_TEST_QUERY_GLOBS" => ""))
    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal %w[PostTiming::SQL::CountWidgets PostTiming::SQL::FirstLabel],
                 JSON.parse(stdout).map { |entry| entry.fetch("name") }.sort

    # Overlap between query_globs and scan_globs fails fast before connecting.
    overlap_env = FORBID_BOOT.merge(
      "QSQL_RAILS_TEST_SCAN_GLOBS" => "app/queries/**/*.rb",
      "QSQL_RAILS_TEST_INVALID_SSLMODE" => "boom"
    )
    stdout, stderr, status = rake("qsql:check:json", env: overlap_env)
    assert_equal 1, status.exitstatus, stderr
    assert_includes JSON.parse(stdout).first.fetch("message"), "matches both"

    # Booting Rails must not load scan_globs files (post_timing.rb raises if loaded).
    boot <<~RUBY, "QSQL_RAILS_TEST_SCAN_GLOBS" => "app/models/**/*.rb"
      assert Object.autoload?(:PostTiming), "PostTiming must remain an unloaded Zeitwerk autoload"
      refute Qsql.queries.any? { |q| q.name.start_with?("PostTiming::") }
      assert_equal "primary", ItemQueries::First.call(Qsql.with { |db| db })
    RUBY

    # Duplicate query name across query_globs and scan_globs fails.
    File.write(File.join(models_dir, "dup_item.rb"), <<~'RUBY')
      raise "must not load dup"
      module ItemQueries
        extend ::Qsql::Queries
        First = value("SELECT label FROM widgets LIMIT 1")
      end
    RUBY
    stdout, stderr, status = rake("qsql:check:json", env:)
    assert_equal 1, status.exitstatus, stderr
    assert JSON.parse(stdout).any? { |entry| entry["status"] == "fail" && entry["message"]&.include?("duplicate query ItemQueries::First") }
  end

  def test_direct_source_batches_session_settings_and_disconnects
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_SKIP_BOOT" => "1"
      adapter_class = ActiveRecord::Base.connection_pool.db_config.adapter_class
      setup_exec_params = 0
      setup_resets = []
      orig_new_client = adapter_class.method(:new_client)
      adapter_class.define_singleton_method(:new_client) do |params|
        pg = orig_new_client.call(params)
        orig_exec_params = pg.method(:exec_params)
        pg.define_singleton_method(:exec_params) do |sql, *rest, &blk|
          setup_exec_params += 1 if sql.include?("set_config")
          orig_exec_params.call(sql, *rest, &blk)
        end
        orig_exec = pg.method(:exec)
        pg.define_singleton_method(:exec) do |sql, *rest, &blk|
          setup_resets << sql if sql.start_with?("RESET ")
          orig_exec.call(sql, *rest, &blk)
        end
        pg
      end

      orig_hash = ActiveRecord::Base.connection_pool.db_config.configuration_hash
      ActiveRecord::Base.establish_connection(orig_hash.merge(variables: { "qsql.test_tag" => "batched", "work_mem" => :default }))

      first_pg = nil
      Qsql.with do |db|
        first_pg = db.pg
        assert_equal "batched", ItemQueries::Tag.call(db)
        assert_equal "primary", ItemQueries::First.call(db)
      end
      assert_equal 1, setup_exec_params, "expected all set_config settings in one round trip"
      assert_equal ['RESET "work_mem"'], setup_resets

      # Grab the underlying pool before disconnect! to verify concurrent callers close on return.
      old_pool = Qsql.source.instance_variable_get(:@pools).values.first.values.first.values.first
      Qsql.source.disconnect!
      assert first_pg.finished?

      late_pg = nil
      old_pool.with { |db| late_pg = db.pg }
      assert late_pg.finished?, "retired pool must close connections on return instead of leaving them idle"

      Qsql.with do |db|
        refute_same first_pg, db.pg
        assert_equal "primary", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_rails_source_transaction_cannot_start_inside_pipeline
    boot <<~RUBY
      Qsql.with do |db|
        error = assert_raises(Qsql::Error) do
          db.pipeline do |p|
            Qsql.source.transaction do
              p.call(ItemQueries::Insert, label: "outside tx")
            end
          end
        end
        assert_includes error.message, "inside db.pipeline"
        assert_equal "1", db.catalog("SELECT COUNT(*) FROM widgets").dig(0, 0)
      end
    RUBY
  end

  def test_rails_source_rejects_non_postgresql_adapters
    boot <<~RUBY
      fake_adapter_class = Class.new do
        def adapter_name = "SQLite"
        def lock = @lock ||= Mutex.new
      end
      fake_adapter = fake_adapter_class.new
      fake_owner = Class.new do
        define_singleton_method(:with_connection) { |**, &blk| blk.call(fake_adapter) }
      end

      error = assert_raises(ArgumentError) { Qsql.source.with(connection_owner: fake_owner) { flunk } }
      assert_includes error.message, "PostgreSQL"
      assert_includes error.message, "SQLite"

      error = assert_raises(ArgumentError) { Qsql.source.transaction(connection_owner: fake_owner) { flunk } }
      assert_includes error.message, "PostgreSQL"
      refute fake_adapter_class.ancestors.any? { |mod| mod.name&.include?("LifecycleHook") }
    RUBY
  end

  def test_direct_source_rejects_weakened_standard_conforming_strings_and_enforces_on
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_SKIP_BOOT" => "1"
      base_hash = ActiveRecord::Base.connection_pool.db_config.configuration_hash
      adapter_class = ActiveRecord::Base.connection_pool.db_config.adapter_class
      orig_new_client = adapter_class.method(:new_client)

      bad_configs = [
        { variables: { "standard_conforming_strings" => "off" } },
        { variables: { standard_conforming_strings: "OFF" } },
        { variables: { standard_conforming_strings: false } },
        { variables: { standard_conforming_strings: "false" } },
        { variables: { standard_conforming_strings: "0" } },
        { variables: { standard_conforming_strings: 0 } },
        { variables: { standard_conforming_strings: "no" } },
        { variables: { standard_conforming_strings: :default } },
        { variables: { standard_conforming_strings: ":default" } },
        { variables: { standard_conforming_strings: "" } },
        { variables: { "STANDARD_CONFORMING_STRINGS" => "off" } },
        { variables: { " standard_conforming_strings " => "off" } },
        { variables: { "standard_conforming_strings" => "off", "STANDARD_CONFORMING_STRINGS" => "on" } },
      ]

      adapter_class.define_singleton_method(:new_client) { |*| raise "must reject before connecting" }
      begin
        bad_configs.each_with_index do |extra, i|
          owner = Object.const_set(:"BadScsOwner\#{i}", Class.new(ActiveRecord::Base))
          owner.abstract_class = true
          owner.establish_connection(base_hash.merge(extra))
          error = assert_raises(ArgumentError, "expected ArgumentError for \#{extra.inspect}") do
            Qsql.source.with(connection_owner: owner) { flunk "must not connect" }
          end
          assert_includes error.message, "standard_conforming_strings"
        end
      ensure
        adapter_class.define_singleton_method(:new_client, orig_new_client)
      end

      [
        { variables: { standard_conforming_strings: "on" } },
        { variables: { " standard_conforming_strings " => "on" } },
        { variables: { standard_conforming_strings: true } },
        { variables: { standard_conforming_strings: nil } },
        { options: "-c standard_conforming_strings=off" },
        { options: "-c standard_conforming_strings=off", variables: { standard_conforming_strings: nil } },
      ].each_with_index do |extra, i|
        owner = Object.const_set(:"GoodScsOwner\#{i}", Class.new(ActiveRecord::Base))
        owner.abstract_class = true
        owner.establish_connection(base_hash.merge(extra))
        Qsql.source.with(connection_owner: owner) do |db|
          assert_equal "on", db.pg.parameter_status("standard_conforming_strings")
          assert_equal "primary", ItemQueries::First.call(db)
        end
      end

      # Empty/blank variable key fails validation before connecting.
      blank_owner = Object.const_set(:BlankVarOwner, Class.new(ActiveRecord::Base))
      blank_owner.abstract_class = true
      blank_owner.establish_connection(base_hash.merge(variables: { "   " => "on" }))
      assert_raises(ArgumentError) { Qsql.source.with(connection_owner: blank_owner) { flunk } }

      # Verify connect fails closed and closes pg if server still reports non-on SCS.
      created_pg = nil
      adapter_class.define_singleton_method(:new_client) do |params|
        pg = orig_new_client.call(params)
        created_pg = pg
        orig_status = pg.method(:parameter_status)
        pg.define_singleton_method(:parameter_status) do |name|
          name == "standard_conforming_strings" ? "off" : orig_status.call(name)
        end
        pg
      end
      begin
        owner = Object.const_set(:FailClosedScsOwner, Class.new(ActiveRecord::Base))
        owner.abstract_class = true
        owner.establish_connection(base_hash)
        error = assert_raises(Qsql::Error) { Qsql.source.with(connection_owner: owner) { flunk } }
        assert_includes error.message, "standard_conforming_strings=on"
        assert created_pg.finished?, "failed connect must close pg"
      ensure
        adapter_class.define_singleton_method(:new_client, orig_new_client)
        Qsql.source.disconnect!
      end
    RUBY
  end

  def test_direct_source_search_path_quoting_and_variable_precedence
    comma_schema = "#{@schema},comma"
    quote_schema = "#{@schema}\"quote"
    mixed_schema = "#{@schema}_Mixed"
    extra_schemas = [comma_schema, quote_schema, mixed_schema]
    @pg.exec(<<~SQL).clear
      CREATE SCHEMA #{@pg.escape_identifier(comma_schema)};
      CREATE SCHEMA #{@pg.escape_identifier(quote_schema)};
      CREATE SCHEMA #{@pg.escape_identifier(mixed_schema)};
      CREATE TABLE #{@pg.escape_identifier(comma_schema)}.comma_items (label text NOT NULL);
      INSERT INTO #{@pg.escape_identifier(comma_schema)}.comma_items VALUES ('from_comma');
      CREATE TABLE #{@pg.escape_identifier(quote_schema)}.quote_items (label text NOT NULL);
      INSERT INTO #{@pg.escape_identifier(quote_schema)}.quote_items VALUES ('from_quote');
      CREATE TABLE #{@pg.escape_identifier(mixed_schema)}.mixed_items (label text NOT NULL);
      INSERT INTO #{@pg.escape_identifier(mixed_schema)}.mixed_items VALUES ('from_mixed');
    SQL

    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_SKIP_BOOT" => "1"
      base_hash = ActiveRecord::Base.connection_pool.db_config.configuration_hash
      primary_schema = #{@schema.inspect}
      alt_schema = #{"#{@schema}_alt".inspect}
      comma_schema = #{comma_schema.inspect}
      quote_schema = #{quote_schema.inspect}
      mixed_schema = #{mixed_schema.inspect}

      # variables["search_path"] (including padded/upper-case keys) cannot override configured schema_search_path.
      [
        { schema_search_path: primary_schema, variables: { "search_path" => alt_schema } },
        { schema_search_path: primary_schema, variables: { "SEARCH_PATH" => alt_schema } },
        { schema_search_path: primary_schema, variables: { " search_path " => alt_schema } },
        { schema_search_path: primary_schema, variables: { search_path: :default } },
        { schema_search_path: primary_schema, variables: { search_path: ":default" } },
      ].each_with_index do |extra, i|
        owner = Object.const_set(:"PrecedenceOwner\#{i}", Class.new(ActiveRecord::Base))
        owner.abstract_class = true
        owner.establish_connection(base_hash.merge(extra))
        Qsql.source.with(connection_owner: owner) do |db|
          assert_equal "primary", ItemQueries::First.call(db)
          if (reported = db.pg.parameter_status("search_path"))
            assert_equal primary_schema, reported
          end
        end
      end

      # Without explicit schema_search_path, variables["search_path"] (including padded keys and Array) applies.
      [
        { variables: { search_path: [alt_schema, "public"] } },
        { variables: { " search_path " => [alt_schema, "public"], " work_mem " => :default } },
      ].each_with_index do |extra, i|
        var_owner = Object.const_set(:"VarSearchPathOwner\#{i}", Class.new(ActiveRecord::Base))
        var_owner.abstract_class = true
        var_owner.establish_connection(base_hash.except(:schema_search_path, :schema_order).merge(extra))
        Qsql.source.with(connection_owner: var_owner) do |db|
          assert_equal "alternate", ItemQueries::First.call(db)
        end
      end

      # Array schema_search_path quotes each identifier properly and preserves "$user"/public semantics.
      arr_owner = Object.const_set(:ArraySearchPathOwner, Class.new(ActiveRecord::Base))
      arr_owner.abstract_class = true
      arr_owner.establish_connection(base_hash.merge(
        schema_search_path: ["$user", comma_schema, quote_schema, mixed_schema, "public"]
      ))
      Qsql.source.with(connection_owner: arr_owner) do |db|
        assert_equal [["from_comma"]], db.catalog("SELECT label FROM comma_items")
        assert_equal [["from_quote"]], db.catalog("SELECT label FROM quote_items")
        assert_equal [["from_mixed"]], db.catalog("SELECT label FROM mixed_items")
        show_path = db.catalog("SHOW search_path").dig(0, 0)
        assert show_path.start_with?('"$user", ')
        assert show_path.end_with?(', "public"')
      end

      # Comma-separated string schema_search_path matches Rails PostgreSQLAdapter semantics.
      csv_path = "\\"$user\\", \#{primary_schema}, public"
      csv_owner = Object.const_set(:CsvSearchPathOwner, Class.new(ActiveRecord::Base))
      csv_owner.abstract_class = true
      csv_owner.establish_connection(base_hash.merge(schema_search_path: csv_path))
      Qsql.source.with(connection_owner: csv_owner) do |db|
        assert_equal "primary", ItemQueries::First.call(db)
        if (reported = db.pg.parameter_status("search_path"))
          assert_equal csv_path, reported
        end
      end

      # Empty array and empty string produce an empty search_path.
      [[], ""].each_with_index do |empty_path, i|
        empty_owner = Object.const_set(:"EmptyPathOwner\#{i}", Class.new(ActiveRecord::Base))
        empty_owner.abstract_class = true
        empty_owner.establish_connection(base_hash.merge(schema_search_path: empty_path))
        Qsql.source.with(connection_owner: empty_owner) do |db|
          assert_equal [["{}"]], db.catalog("SELECT current_schemas(false)")
        end
      end

      # Invalid schema_search_path shapes fail fast before connecting.
      [123, false, [""], [nil], [42]].each_with_index do |bad, i|
        bad_owner = Object.const_set(:"BadPathOwner\#{i}", Class.new(ActiveRecord::Base))
        bad_owner.abstract_class = true
        bad_owner.establish_connection(base_hash.merge(schema_search_path: bad))
        assert_raises(ArgumentError) { Qsql.source.with(connection_owner: bad_owner) { flunk } }
      end

      # SQL injection attempt in string search_path is rejected by set_config without executing SQL.
      inj_owner = Object.const_set(:InjPathOwner, Class.new(ActiveRecord::Base))
      inj_owner.abstract_class = true
      inj_owner.establish_connection(base_hash.merge(
        schema_search_path: "\#{primary_schema}; CREATE TABLE \#{primary_schema}.pwned (id int)"
      ))
      assert_raises(PG::InvalidParameterValue) { Qsql.source.with(connection_owner: inj_owner) { flunk } }
      Qsql.source.with do |db|
        assert_nil db.catalog("SELECT to_regclass('\#{primary_schema}.pwned')").dig(0, 0)
      end
      Qsql.source.disconnect!
    RUBY
  ensure
    if @pg
      drop = extra_schemas.map { |name| "DROP SCHEMA IF EXISTS #{@pg.escape_identifier(name)} CASCADE" }.join("; ")
      @pg.exec("SET client_min_messages TO warning; #{drop}").clear
    end
  end

  def test_direct_source_pool_retires_connection_on_session_drift
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          SetConfig = value("SELECT set_config(:key, :val, false)")
        end
      RUBY
    end
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1"
      alt_schema = #{"#{@schema}_alt".inspect}

      first_pg = nil
      reported_search_path = nil
      Qsql.with do |db|
        first_pg = db.pg
        assert_equal "primary", ItemQueries::First.call(db)
        if (reported_search_path = db.pg.parameter_status("search_path"))
          assert_equal alt_schema, ItemQueries::SetConfig.call(db, key: "search_path", val: alt_schema)
        end
      end
      if reported_search_path
        assert first_pg.finished?, "direct pool must retire connection after search_path drift"
        Qsql.with do |db|
          refute_same first_pg, db.pg
          assert_equal "primary", ItemQueries::First.call(db)
        end
      end

      scs_pg = nil
      Qsql.with do |db|
        scs_pg = db.pg
        assert_equal "off", ItemQueries::SetConfig.call(db, key: "standard_conforming_strings", val: "off")
      end
      assert scs_pg.finished?, "direct pool must retire connection after standard_conforming_strings drift"
      Qsql.with do |db|
        refute_same scs_pg, db.pg
        assert_equal "on", db.pg.parameter_status("standard_conforming_strings")
        assert_equal "primary", ItemQueries::First.call(db)
      end
    RUBY
  end

  def test_direct_source_verifies_effective_search_path_without_parameter_status_and_handles_pgbouncer
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT" => "1", "QSQL_SKIP_BOOT" => "1"
      base_hash = ActiveRecord::Base.connection_pool.db_config.configuration_hash
      primary_schema = #{@schema.inspect}
      adapter_class = ActiveRecord::Base.connection_pool.db_config.adapter_class
      orig_new_client = adapter_class.method(:new_client)

      # 1. On PG < 18 (parameter_status("search_path") == nil), DirectSource still verifies
      #    search_path from the set_config round trip and fails closed on mismatch.
      created_pg = nil
      spoof_mismatch = false
      adapter_class.define_singleton_method(:new_client) do |params|
        pg = orig_new_client.call(params)
        created_pg = pg
        orig_status = pg.method(:parameter_status)
        pg.define_singleton_method(:parameter_status) do |name|
          # Simulate direct PostgreSQL here, even if the suite itself runs via PgBouncer.
          return nil if %w[search_path pgbouncer.version pgbouncer.pool_mode].include?(name)
          orig_status.call(name)
        end
        if spoof_mismatch
          orig_exec_params = pg.method(:exec_params)
          pg.define_singleton_method(:exec_params) do |sql, *rest, &blk|
            res = orig_exec_params.call(sql, *rest, &blk)
            if sql.include?("set_config")
              res.define_singleton_method(:values) { [["standard_conforming_strings", "on"], ["search_path", "wrong_schema"]] }
            end
            res
          end
        end
        pg
      end
      begin
        ok_owner = Object.const_set(:PrePg18OkOwner, Class.new(ActiveRecord::Base))
        ok_owner.abstract_class = true
        ok_owner.establish_connection(base_hash.merge(schema_search_path: primary_schema))
        Qsql.source.with(connection_owner: ok_owner) do |db|
          assert_equal "primary", ItemQueries::First.call(db)
        end

        spoof_mismatch = true
        bad_owner = Object.const_set(:PrePg18BadOwner, Class.new(ActiveRecord::Base))
        bad_owner.abstract_class = true
        bad_owner.establish_connection(base_hash.merge(schema_search_path: primary_schema))
        error = assert_raises(Qsql::Error) { Qsql.source.with(connection_owner: bad_owner) { flunk } }
        assert_includes error.message, "does not match configured"
        assert created_pg.finished?, "mismatched set_config search_path must close pg"
      ensure
        adapter_class.define_singleton_method(:new_client, orig_new_client)
        Qsql.source.disconnect!
      end

      # 2. PgBouncer transaction/statement pooling checks for configured search_path.
      stub_pooler = lambda do |mode:, report_search_path:|
        created_pg = nil
        adapter_class.define_singleton_method(:new_client) do |params|
          pg = orig_new_client.call(params)
          created_pg = pg
          orig_status = pg.method(:parameter_status)
          pg.define_singleton_method(:parameter_status) do |name|
            case name
            when "pgbouncer.version" then "1.26.1"
            when "pgbouncer.pool_mode" then mode
            when "search_path" then report_search_path ? (orig_status.call(name) || primary_schema) : nil
            else orig_status.call(name)
            end
          end
          pg
        end
      end

      begin
        # Transaction mode without libpq search_path reporting (PG < 18) fails closed.
        stub_pooler.call(mode: "transaction", report_search_path: false)
        tx_pre18 = Object.const_set(:PgBouncerTxPre18Owner, Class.new(ActiveRecord::Base))
        tx_pre18.abstract_class = true
        tx_pre18.establish_connection(base_hash.merge(schema_search_path: primary_schema))
        error = assert_raises(Qsql::Error) { Qsql.source.with(connection_owner: tx_pre18) { flunk } }
        assert_includes error.message, "track_extra_parameters"
        assert created_pg.finished?, "failed PgBouncer search_path check must close pg"

        # Statement mode with configured search_path always fails closed.
        stub_pooler.call(mode: "statement", report_search_path: true)
        stmt_owner = Object.const_set(:PgBouncerStmtOwner, Class.new(ActiveRecord::Base))
        stmt_owner.abstract_class = true
        stmt_owner.establish_connection(base_hash.merge(schema_search_path: primary_schema, prepared_statements: false))
        error = assert_raises(Qsql::Error) { Qsql.source.with(connection_owner: stmt_owner) { flunk } }
        assert_includes error.message, "statement"
        assert created_pg.finished?

        # Session mode works even when libpq does not report search_path.
        stub_pooler.call(mode: "session", report_search_path: false)
        sess_owner = Object.const_set(:PgBouncerSessionOwner, Class.new(ActiveRecord::Base))
        sess_owner.abstract_class = true
        sess_owner.establish_connection(base_hash.merge(schema_search_path: primary_schema))
        Qsql.source.with(connection_owner: sess_owner) do |db|
          assert_equal "primary", ItemQueries::First.call(db)
        end

        # Transaction mode with PG 18 search_path reporting succeeds (operator sets track_extra_parameters).
        stub_pooler.call(mode: "transaction", report_search_path: true)
        tx_pg18 = Object.const_set(:PgBouncerTxPg18Owner, Class.new(ActiveRecord::Base))
        tx_pg18.abstract_class = true
        tx_pg18.establish_connection(base_hash.merge(schema_search_path: primary_schema))
        Qsql.source.with(connection_owner: tx_pg18) do |db|
          assert_equal "primary", ItemQueries::First.call(db)
        end
      ensure
        adapter_class.define_singleton_method(:new_client, orig_new_client)
        Qsql.source.disconnect!
      end
    RUBY
  end

  def test_rails_source_retires_poisoned_connection_outside_transaction_and_preserves_inside_transaction
    boot <<~RUBY
      # 1. Poisoning an already-wrapped Rails connection outside a transaction:
      #    sync_session! raises, retires raw, Active Record disconnects and replaces it.
      poisoned_pg = nil
      Qsql.with do |db|
        poisoned_pg = db.pg
        assert_equal "primary", ItemQueries::First.call(db)
        db.pg.exec("SET standard_conforming_strings = off").clear
      end
      error = assert_raises(Qsql::Error) { Qsql.with { flunk "must refuse standard_conforming_strings=off" } }
      assert_includes error.message, "standard_conforming_strings"
      assert poisoned_pg.finished?, "poisoned raw connection must be finished when no Rails transaction is open"
      Qsql.with do |fresh|
        refute_same poisoned_pg, fresh.pg
        assert_equal "on", fresh.pg.parameter_status("standard_conforming_strings")
        assert_equal "primary", ItemQueries::First.call(fresh)
      end

      # 2. Poisoning a fresh Rails connection BEFORE Qsql.connect wraps it also retires and recovers.
      ActiveRecord::Base.connection.disconnect!
      ActiveRecord::Base.connection.execute("SET standard_conforming_strings = off")
      unwrapped_pg = ActiveRecord::Base.connection.raw_connection
      error = assert_raises(Qsql::Error) { Qsql.with { flunk "must refuse unwrapped poisoned connection" } }
      assert_includes error.message, "standard_conforming_strings"
      assert unwrapped_pg.finished?, "unwrapped poisoned raw connection must be finished outside transaction"
      Qsql.with do |fresh|
        refute_same unwrapped_pg, fresh.pg
        assert_equal "on", fresh.pg.parameter_status("standard_conforming_strings")
        assert_equal "primary", ItemQueries::First.call(fresh)
      end

      # 3. Inside an open Rails transaction, sync_session! failure must NOT kill the connection;
      #    rolling back SET LOCAL leaves the same connection healthy.
      tx_pg = Qsql.with { |db| db.pg }
      ActiveRecord::Base.release_connection # so the transaction checks it out again
      error = assert_raises(Qsql::Error) do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.execute("SET LOCAL standard_conforming_strings = off")
          Qsql.with { flunk "must refuse standard_conforming_strings=off in transaction" }
        end
      end
      assert_includes error.message, "standard_conforming_strings"
      refute tx_pg.finished?, "must not kill raw connection while a Rails transaction is open"
      Qsql.with do |after_tx|
        assert_same tx_pg, after_tx.pg
        assert_equal "on", after_tx.pg.parameter_status("standard_conforming_strings")
        assert_equal "primary", ItemQueries::First.call(after_tx)
      end

      # 4. Checked once each time the connection leaves Active Record's pool, not in every block.
      ActiveRecord::Base.connection.execute("SET standard_conforming_strings = off")
      Qsql.with { |held| assert_same tx_pg, held.pg }
      ActiveRecord::Base.release_connection
      error = assert_raises(Qsql::Error) { Qsql.with { flunk "must refuse a setting left by an earlier checkout" } }
      assert_includes error.message, "standard_conforming_strings"
      assert tx_pg.finished?
    RUBY
  end

  def test_rails_source_option_mismatch_preserves_healthy_connection_and_enclosing_lease
    boot <<~RUBY
      healthy_db = healthy_pg = prepared = nil
      Qsql.with do |db|
        healthy_db = db
        healthy_pg = db.pg
        assert_equal "primary", ItemQueries::First.call(db)
        prepared = db.prepared
      end

      mismatched = Qsql::Rails::Source.new(prepare: !healthy_db.prepare?)

      # 1. Option mismatch outside a transaction must not disconnect or retire the healthy connection.
      error = assert_raises(ArgumentError) { mismatched.with { flunk "must reject mismatched options" } }
      assert_includes error.message, "already wrapped"
      refute healthy_pg.finished?, "option mismatch must not finish a healthy connection"
      assert_same healthy_pg, ActiveRecord::Base.lease_connection.raw_connection
      Qsql.with do |again|
        assert_same healthy_db, again
        assert_same healthy_pg, again.pg
        assert_equal prepared, again.prepared
        assert_equal "primary", ItemQueries::First.call(again)
      end

      # 2. Option mismatch inside an enclosing Qsql.with block must not break the enclosing lease.
      Qsql.with do |outer_db|
        assert_same healthy_db, outer_db
        error = assert_raises(ArgumentError) { mismatched.with { flunk "must reject nested mismatched options" } }
        assert_includes error.message, "already wrapped"
        refute outer_db.pg.finished?, "nested option mismatch must not kill the enclosing connection"
        assert_same healthy_pg, ActiveRecord::Base.lease_connection.raw_connection
        assert_equal prepared, outer_db.prepared
        assert_equal "primary", ItemQueries::First.call(outer_db)
      end
    RUBY
  end

  def test_hydration_rejects_db_from_wrong_rails_pool_for_rails_and_direct_sources
    FileUtils.mkdir_p(File.join(@root, "app/models"))
    File.write(File.join(@root, "app/models/application_record.rb"), <<~RUBY)
      class ApplicationRecord < ActiveRecord::Base
        self.abstract_class = true
        connects_to database: { writing: :primary, reading: :alternate }
      end
    RUBY
    File.write(File.join(@root, "app/models/secondary_record.rb"), <<~RUBY)
      class SecondaryRecord < ActiveRecord::Base
        self.abstract_class = true
        connects_to database: { writing: :primary, reading: :alternate }
      end
    RUBY
    File.write(File.join(@root, "app/models/widget.rb"), <<~RUBY)
      class Widget < ApplicationRecord; end
    RUBY
    File.write(File.join(@root, "app/models/secondary_widget.rb"), <<~RUBY)
      class SecondaryWidget < SecondaryRecord
        self.table_name = "widgets"
      end
    RUBY
    File.open(File.join(@root, "app/queries/item_queries.rb"), "a") do |file|
      file.write <<~RUBY
        module ItemQueries
          Widgets = many("SELECT id, label FROM widgets ORDER BY id")
          Models = Qsql::Rails.hydrate(Widgets, "Widget")
          SecondaryModels = Qsql::Rails.hydrate(Widgets, "SecondaryWidget")
        end
      RUBY
    end
    boot <<~RUBY, "QSQL_RAILS_TEST_DIRECT_POOL_SIZE" => "1"
      ApplicationRecord.connected_to(role: :reading) { ItemQueries::Models.prepare! }
      SecondaryRecord.connected_to(role: :reading) { ItemQueries::SecondaryModels.prepare! }
      refute_same ActiveRecord::Base.connection_pool, SecondaryRecord.connection_pool

      events = []
      listener = Qsql.subscribe { |event| events << event.label }
      begin
        # Distinct pool objects for the same (db_config, role, shard) are accepted:
        # 1. Qsql.with (leases ActiveRecord::Base) hydrating SecondaryWidget (distinct pool for :primary/:writing/:default).
        Qsql.with do |base_db|
          assert_equal ["primary"], ItemQueries::SecondaryModels.call(base_db).map(&:label)
          # Cross-role is still rejected even when base_db matches writing tuple.
          SecondaryRecord.connected_to(role: :reading) do
            before = events.size
            error = assert_raises(Qsql::Error) { ItemQueries::SecondaryModels.call(base_db) }
            assert_includes error.message, "different Active Record pool"
            assert_equal before, events.size
          end
        end

        # 2. Nested direct leases overwriting DirectPolicy@rails_pool with a sibling owner on the same (db_config, role, shard).
        Qsql.direct_source.with(connection_owner: SecondaryRecord) do |outer_db|
          Qsql.direct_source.with(connection_owner: ActiveRecord::Base) do |inner_db|
            assert_same outer_db, inner_db
            assert_equal ["primary"], ItemQueries::SecondaryModels.call(inner_db).map(&:label)
          end
        end

        [Qsql.source, Qsql.direct_source].each do |source|
          source.with(connection_owner: ApplicationRecord) do |writing_db|
            assert_equal ["primary"], ItemQueries::Models.call(writing_db).map(&:label)
            ApplicationRecord.connected_to(role: :reading) do
              before = events.size
              error = assert_raises(Qsql::Error) { ItemQueries::Models.call(writing_db) }
              assert_includes error.message, "different Active Record pool"
              assert_equal before, events.size, "provenance guard must fail before executing SQL"

              source.with(connection_owner: ApplicationRecord) do |reading_db|
                assert_equal ["alternate"], ItemQueries::Models.call(reading_db).map(&:label)
              end
            end
          end
        end

        rejected = lambda do |db|
          before = events.size
          error = assert_raises(Qsql::Error) { ItemQueries::Models.call(db) }
          assert_includes error.message, "no active Rails lease"
          assert_equal before, events.size
        end
        [Qsql.source, Qsql.direct_source].each do |source|
          leaked = source.with(connection_owner: ApplicationRecord) { |db| db }
          rejected.call(leaked)
          # Holding the same connection again doesn't bring the block's transaction or lock back.
          ApplicationRecord.transaction { rejected.call(leaked) }
        end
      ensure
        Qsql.unsubscribe(listener)
        Qsql.direct_source.disconnect!
      end
    RUBY
  end
end
