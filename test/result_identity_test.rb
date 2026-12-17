# frozen_string_literal: true

require_relative "test_helper"

class ResultIdentityTest < QsqlTest
  def setup
    skip "needs direct database connections" if pooled?
    @admin = db.pg
    @options = @admin.conninfo_hash.slice(:host, :port, :user, :password, :sslmode).merge(options: "-c search_path=public")
    @names = []
    @connections = []
    @left_name = create_db("left")
    PG.connect(**@options, dbname: @left_name) do |pg|
      pg.exec("CREATE SCHEMA shadow; CREATE TYPE shadow.int4 AS ENUM ('wrong'); CREATE TYPE shadow.text AS ENUM ('right')").clear
      pg.exec("CREATE TYPE mood AS ENUM ('ok', 'sad'); CREATE TABLE items (id int PRIMARY KEY, mood mood); INSERT INTO items VALUES (1, 'ok')").clear
    end
    # A template clone deliberately preserves OIDs, even across subsequent ALTER TYPE.
    @right_name = create_db("right", template: @left_name)
    @left, @right = [@left_name, @right_name].map { |name| connection(name) }
  end

  def teardown
    @connections&.each { |db| db.pg.finish unless db.pg.finished? }
    @names&.reverse_each { |name| @admin.exec("DROP DATABASE #{name}").clear }
  end

  def test_portable_enums_on_separately_migrated_databases
    recreate_enum
    refute_equal oid(@left), oid(@right)
    q = queries do
      sql = 'SELECT id, mood, ARRAY[mood] AS moods FROM items /*where*/'
      const_set(:Named, one(sql).optional(:filtered, where: 'WHERE id = 1'))
      const_set(:Custom, one(sql).custom_plan)
    end
    expected = {id: 1, mood: "ok", moods: "{ok}"} # pg has no registered decoder for mood[]
    [q::Named, q::Custom].each do |statement|
      assert_equal expected, statement.call(@left).to_h
      shard = connection(@right_name) # pipeline is the first use on this frontend
      assert_equal expected, shard.pipeline { |p| p.call(statement) }.value.to_h
      shard.result_types.define_singleton_method(:refresh) { raise 'warm call reloaded the type catalog' }
      assert_equal expected, statement.call(shard).to_h
      assert_equal expected, shard.pipeline { |p| p.call(statement) }.value.to_h
      shard.result_types.singleton_class.remove_method(:refresh)
      shard.reset_session!
      assert_equal expected, statement.call(shard.unprepared).to_h
    end
    assert_same q::Named.row_class, q::Named.variant(:filtered).call(@right).class
  end

  def test_same_numeric_oid_does_not_bypass_schema_name_or_enum_validation
    q = queries { const_set(:Read, one('SELECT mood FROM items')) }::Read
    assert_equal oid(@left), oid(@right)
    assert_equal 'ok', q.call(@left).mood
    @right.pg.exec('CREATE SCHEMA wrong; ALTER TYPE mood SET SCHEMA wrong').clear
    error = assert_raises(Qsql::PipelineError) { @right.pipeline { |p| p.call(q) } }
    assert_kind_of Qsql::SchemaMismatch, error.cause
    assert_match(/wrong\.mood.*public\.mood/, error.message)
    @right.pg.exec('ALTER TYPE wrong.mood SET SCHEMA public; ALTER TYPE mood RENAME TO other').clear
    @right.reset_session!
    assert_match(/public\.other/, assert_raises(Qsql::SchemaMismatch) { q.call(@right) }.message)
    @right.pg.exec("ALTER TYPE other RENAME TO mood; ALTER TYPE mood ADD VALUE 'fine'").clear
    @right.reset_session!
    assert_raises(Qsql::SchemaMismatch) { q.call(@right) }
  end

  def test_database_local_types_name_both_endpoints_and_offer_a_portable_cast
    q = queries do
      const_set(:Local, value('SELECT i AS item FROM items i')) # table's composite type
      const_set(:Text, value('SELECT i::text AS item FROM items i'))
    end
    assert_equal '(1,ok)', q::Local.call(@left)
    error = assert_raises(Qsql::SchemaMismatch) { q::Local.call(@right) }
    [@left.pg, @right.pg].each { |pg| assert_includes error.message, "#{pg.host}:#{pg.port}/#{pg.db}" }
    assert_includes error.message, 'cast database-local types to a common SQL type'
    assert_equal q::Text.call(@left), q::Text.call(@right)
  end

  def test_unexpected_local_type_in_builtin_only_pipeline_fails_without_catalog_sql
    @left.pg.exec('CREATE TABLE different (n int); INSERT INTO different VALUES (1)').clear
    @right.pg.exec("CREATE TABLE different (n mood); INSERT INTO different VALUES ('ok')").clear
    q = queries { const_set(:Read, value('SELECT n FROM different')) }::Read
    assert_equal 1, q.call(@left)
    @right.result_types.define_singleton_method(:refresh) { raise 'builtin pipeline attempted catalog SQL' }
    error = assert_raises(Qsql::PipelineError) { @right.pipeline { |p| p.call(q) } }
    assert_kind_of Qsql::SchemaMismatch, error.cause
    assert_match(/unknown PostgreSQL result type OID/, error.message)
  end

  def test_shadowed_registered_type_does_not_decode_an_enum_as_an_integer
    q = queries do
      const_set(:Unsafe, value("SELECT 'wrong'::shadow.int4 AS n"))
      const_set(:Safe, value("SELECT 'right'::shadow.text AS s"))
      const_set(:Strings, value("SELECT ARRAY['right'::shadow.text] AS s"))
    end
    assert_match(/unsafe pg result decoder for shadow.int4/, assert_raises(Qsql::DefinitionError) { q::Unsafe.call(@left) }.message)
    assert_equal 'right', q::Safe.call(@left)
    assert_equal 'right', q::Safe.call(@right)
    assert_equal ['right'], q::Strings.call(@left)
    assert_equal ['right'], q::Strings.call(@right)
  end

  def test_warm_enum_hydration_leaves_lazy_transaction_clean_and_sends_no_sql
    require "active_record"
    require "qsql/rails/hydration"
    require "tempfile"
    model = self.class.const_set(:WarmItem, Class.new(ActiveRecord::Base))
    model.establish_connection(@options.slice(:host, :port, :password).merge(
      adapter: 'postgresql', username: @options[:user], database: @left_name, schema_search_path: 'public'
    ))
    model.table_name = 'items'
    row = queries { const_set(:Read, one('SELECT id, mood FROM items')) }::Read.call(@left)
    model.with_connection do |adapter|
      assert_equal 'ok', Qsql::Rails.instantiate(model, row).mood
      pg = adapter.send(:with_raw_connection) { |raw| raw }
      # libpq tracing includes qsql catalog reads as well as Rails BEGIN/COMMIT.
      warm = trace_pg(pg) do
        model.transaction do
          3.times { assert_equal 'ok', Qsql::Rails.instantiate(model, row).mood }
          refute adapter.current_transaction.materialized?
          refute adapter.current_transaction.dirty?
          assert adapter.current_transaction.restartable?
        end
      end
      assert_empty warm

      # A qsql reset can drop the snapshot without replacing Rails' transaction
      # manager. The cold lookup must now happen *inside* a real transaction.
      Qsql.connect(pg).reset_session!
      cold = trace_pg(pg) do
        model.transaction do
          assert_equal 'ok', Qsql::Rails.instantiate(model, row).mood
          assert adapter.current_transaction.materialized?
        end
      end
      assert_match(/BEGIN.*pg_catalog\.pg_enum.*COMMIT/m, cold)
    end
  ensure
    if model
      model.remove_connection
      self.class.send(:remove_const, :WarmItem)
    end
  end

  def test_shard_hydration_without_a_rails_source_uses_one_model_lease_and_preserves_lazy_transactions
    require "active_record"
    require "qsql/rails/hydration"
    recreate_enum
    [@left, @right].each { |db| db.catalog("ALTER TABLE items ADD COLUMN previous mood DEFAULT 'sad'") }
    owner = self.class.const_set(:Owner, Class.new(ActiveRecord::Base))
    owner.abstract_class = true
    config = @options.slice(:host, :port, :password).merge(adapter: 'postgresql', username: @options[:user], schema_search_path: 'public')
    owner.connects_to shards: { left: { writing: config.merge(database: @left_name) }, right: { writing: config.merge(database: @right_name) } }
    model = self.class.const_set(:Item, Class.new(owner))
    model.table_name = 'items'
    previous = Qsql.source
    Qsql.source = nil
    q = queries { const_set(:Read, one('SELECT id, mood, previous FROM items')) }::Read
    row = q.call(@left)
    owner.connected_to(shard: :left) { assert_equal oid(@left), model.columns_hash.fetch('mood').oid }
    owner.connected_to(shard: :right) do
      assert_equal oid(@right), model.schema_cache.columns_hash('items').fetch('mood').oid
      checkouts = 0
      model.singleton_class.prepend(Module.new do
        define_method(:with_connection) do |**kwargs, &block| # count model leases, not pool-internal schema reads
          checkouts += 1
          super(**kwargs, &block)
        end
      end)
      hydrated = Qsql::Rails.instantiate(model, row)
      assert_equal %w[ok sad], [hydrated.mood, hydrated.previous]
      assert_equal 1, checkouts
      refute model.connection_pool.active_connection?

      model.with_connection do |adapter|
        assert adapter.transaction_manager.lazy_transactions_enabled?
        adapter.send(:with_raw_connection) do |pg|
          refute pg.instance_variable_get(:@q_db), 'hydration must not choose prepare options'
          configured = Qsql.connect(pg, prepare: false, max_prepared: 3)
          assert_same Qsql::ResultTypes.for(pg), configured.result_types
        end
      end
      Qsql.source = Qsql::Pool.new(size: 1, checkout_timeout: 1) { flunk 'hydration checked out a standalone connection' }
      assert_equal 'ok', Qsql::Rails.instantiate(model, row).mood
      @right.pg.exec('CREATE SCHEMA wrong; ALTER TYPE mood SET SCHEMA wrong').clear
      model.with_connection(&:reset!)
      assert_raises(ArgumentError) { Qsql::Rails.instantiate(model, row) }
    end
  ensure
    Qsql.source = previous if owner
    if owner
      %i[left right].each { |shard| owner.connected_to(shard:) { owner.connection_pool.disconnect! } }
      self.class.send(:remove_const, :Item) if model
      self.class.send(:remove_const, :Owner)
    end
  end

  private

  def trace_pg(pg)
    Tempfile.create('qsql-wire') do |file|
      pg.trace(file)
      begin
        yield
      ensure
        pg.untrace
      end
      file.rewind
      file.read
    end
  end

  def create_db(suffix, template: 'template0')
    name = "qsql_identity_#{suffix}_#{Process.pid}_#{object_id}"
    @admin.exec("CREATE DATABASE #{name} TEMPLATE #{template}").clear
    @names << name
    name
  rescue PG::InsufficientPrivilege
    skip 'cross-database regression needs CREATEDB'
  end

  def connection(name)
    Qsql.connect(PG.connect(**@options, dbname: name)).tap { |db| @connections << db }
  end

  def oid(db) = db.catalog("SELECT 'mood'::regtype::oid").first.first.to_i

  def recreate_enum
    @right.pg.exec(<<~SQL).clear
      DROP TABLE items; DROP TYPE mood; CREATE TYPE mood AS ENUM ('ok', 'sad');
      CREATE TABLE items (id int PRIMARY KEY, mood mood); INSERT INTO items VALUES (1, 'ok')
    SQL
  end
end
