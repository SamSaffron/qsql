# frozen_string_literal: true

# Compare separate processes against the same disposable PostgreSQL database:
# BUNDLE_GEMFILE=/path/to/base/Gemfile QSQL_BENCH_LIB=/path/to/base/lib bundle exec ruby --disable-yjit bench/rails_allocations.rb
# bundle exec ruby --disable-yjit bench/rails_allocations.rb
$LOAD_PATH.unshift File.expand_path(ENV.fetch("QSQL_BENCH_LIB", "../lib"), __dir__)
require "active_record"
require "qsql/rails"

module RailsAllocations
  extend Qsql::Queries

  class Item < ActiveRecord::Base
    self.table_name = "allocation_items"
  end

  Row = one("SELECT id, n FROM allocation_items WHERE id = :id")
  Write = exec("UPDATE allocation_items SET n = :n WHERE id = :id")
  BLOCK = ->(_transaction) { :ok }

  def self.run
    Qsql.diagnostics = false
    pg = PG.connect(*[ENV["DATABASE_URL"]].compact)
    schema = "qsql_default_alloc_#{Process.pid}"
    pg.exec("CREATE SCHEMA #{schema}; CREATE TABLE #{schema}.allocation_items (id integer PRIMARY KEY, n integer); " \
            "INSERT INTO #{schema}.allocation_items VALUES (1, 2)").clear
    config = pg.conninfo_hash.slice(:host, :port, :password, :sslmode).merge(
      adapter: "postgresql", database: pg.db, username: pg.user, schema_search_path: schema
    )
    ActiveRecord::Base.establish_connection(config)
    Qsql.source = Qsql::Rails::Source.new
    Qsql::Rails.install_notifications
    Qsql.boot!
    adapter = ActiveRecord::Base.lease_connection
    typed = Qsql.with { |db| Row.call(db, id: 1) }
    raise "wrong fixture" unless typed.n == 2 && Qsql::Rails.instantiate(Item, typed).n == 2

    cases = {
      "Rails transaction, no open qsql block" => -> { adapter.transaction(&BLOCK) },
      "Default Qsql.with only" => -> { Qsql.with { :ok } },
      "Default Qsql.with and Rails transaction" => -> { Qsql.with { adapter.transaction(&BLOCK) } },
      "Default Qsql.with and typed read" => -> { Qsql.with { |db| Row.call(db, id: 1) } },
      "Default Qsql.with and write" => -> { Qsql.with { |db| Write.call(db, n: 2, id: 1) } },
      "Default Qsql.with and read pipeline" => -> { Qsql.with { |db| db.pipeline { |p| p.call(Row, id: 1) }.value } },
      "Checked one-row hydration" => -> { Qsql::Rails.instantiate(Item, typed) }
    }
    # Set up the same source as config.qsql.pools = :direct without booting an app.
    direct = Qsql::Rails::DirectSource.new(prepare: true, max_prepared: Qsql::DB::MAX_PREPARED,
                                          pooler: :auto, allowed_writes: [Write.label])
    # Run the boot-time validation on versions that provide it; older baselines predate it.
    direct.validate_allowed_writes! if direct.respond_to?(:validate_allowed_writes!)
    direct_cases = {
      "Direct Qsql.with only" => -> { Qsql.with { :ok } },
      "Direct Qsql.with and typed read" => cases.fetch("Default Qsql.with and typed read"),
      "Direct Qsql.with and allowed write" => cases.fetch("Default Qsql.with and write"),
      "Direct Qsql.with and read pipeline" => cases.fetch("Default Qsql.with and read pipeline")
    }

    puts "#{RUBY_DESCRIPTION}; Active Record #{ActiveRecord.version}; PostgreSQL #{pg.server_version}"
    measure(cases)
    Qsql.source = direct
    measure(direct_cases)
    direct.with { measure("Direct reentrant Qsql.with only (warm pool lookup)" => -> { Qsql.with { :ok } }) }
    # Guard the feature cases so this script also runs against the pre-sidecar baseline.
    if Qsql.respond_to?(:direct_source)
      sidecar = Qsql.direct_source = Qsql::Rails::DirectSource.new(
        prepare: true, max_prepared: Qsql::DB::MAX_PREPARED, pooler: :auto, allowed_writes: [Write.label], pool_size: 2
      )
      sidecar.validate_allowed_writes!
      grants = [Write.label].freeze
      mutable_grants = [+Write.label]
      Qsql.source = Qsql::Rails::Source.new
      measure(
        "Sidecar with only" => -> { sidecar.with { :ok } },
        "Sidecar with and typed read" => -> { sidecar.with { |db| Row.call(db, id: 1) } },
        "Sidecar with and scoped write (frozen grants)" => -> { sidecar.with(allowed_writes: grants) { |db| Write.call(db, n: 2, id: 1) } }
      )
      sidecar.with do
        measure(
          "Sidecar reentrant with only (warm pool lookup)" => -> { sidecar.with { :ok } },
          "Sidecar reentrant with frozen grants, no SQL" => -> { sidecar.with(allowed_writes: grants) { :ok } },
          "Sidecar reentrant with mutable grants, no SQL" => -> { sidecar.with(allowed_writes: mutable_grants) { :ok } }
        )
      end
    end
  ensure
    ActiveRecord::Base.remove_connection
    pg&.exec("SET client_min_messages TO warning; DROP SCHEMA IF EXISTS #{schema} CASCADE")&.clear
    pg&.close
  end

  def self.measure(cases)
    iterations = 1_000
    cases.each_value { |work| 250.times { work.call } }
    cases.each do |name, work|
      counts = 3.times.map do
        GC.start
        before = GC.stat(:total_allocated_objects)
        iterations.times { work.call }
        (GC.stat(:total_allocated_objects) - before).fdiv(iterations)
      end
      puts "#{name}: #{counts.map { |count| format('%.3f', count) }.join(', ')} objects/call"
    end
  end
end

RailsAllocations.run
