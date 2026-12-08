# frozen_string_literal: true

# DATABASE_URL=postgres:///qsql_dev bundle exec ruby --yjit bench/writes.rb
# From the baseline worktree, run the same script by relative path with QSQL_BENCH_LIB=lib.
$LOAD_PATH.unshift File.expand_path(ENV.fetch("QSQL_BENCH_LIB", "../lib"), ENV.key?("QSQL_BENCH_LIB") ? Dir.pwd : __dir__)
require "active_record"
require "qsql/rails"

module WriteBench
  extend Qsql::Queries

  Read = one("SELECT * FROM markers WHERE id = :id")
  Write = one("UPDATE markers SET last_read_id = last_read_id + 1 WHERE id = :id RETURNING *")

  class Marker < ActiveRecord::Base
    self.table_name = "markers"
    enum :timeline, { home: 0, notifications: 1 }
  end

  def self.run(url)
    schema = "qsql_write_bench_#{Process.pid}"
    PG.connect(url) do |pg|
      pg.exec("CREATE SCHEMA #{schema}").clear
      begin
        pg.exec(<<~SQL).clear
          SET search_path TO #{schema};
          CREATE TABLE markers (
            id bigint PRIMARY KEY, user_id bigint NOT NULL, timeline integer NOT NULL,
            last_read_id bigint NOT NULL, lock_version integer NOT NULL, updated_at timestamp NOT NULL
          );
          INSERT INTO markers VALUES (1, 2, 0, 0, 0, CURRENT_TIMESTAMP);
        SQL
        ActiveRecord::Base.establish_connection(url)
        run_cases(pg, schema)
      ensure
        ActiveRecord::Base.connection_pool.disconnect! if ActiveRecord::Base.connected?
        pg.exec("DROP SCHEMA #{schema} CASCADE").clear
      end
    end
  end

  def self.run_cases(pg, schema)
    base = ActiveRecord::Base
    base.with_connection { |adapter| adapter.schema_search_path = schema }
    Qsql.diagnostics = false
    Qsql.source = Qsql::Rails::Source.new
    db = Qsql.connect(pg)
    row = Read.call(db, id: 1)
    stock = Marker.find(1)
    callback = -> {}
    arms = {
      direct_read: -> { Read.call(db, id: 1) },
      direct_write: -> { Write.call(db, id: 1) },
      rails_with: -> { Qsql.with { |db| Read.call(db, id: 1) } },
      manual_hydration: -> { Marker.instantiate(row.to_h.stringify_keys) },
      raw_transaction: -> { db.transaction { Read.call(db, id: 1) } },
      manual_rails_transaction: lambda do
        base.with_connection(prevent_permanent_checkout: true) do
          base.transaction do |transaction|
            Qsql.source.with(connection_owner: base) do |db|
              result = Read.call(db, id: 1)
              transaction.after_rollback(&callback)
              result
            end
          end
        end
      end,
    }
    if Qsql::Rails.respond_to?(:instantiate)
      arms[:checked_hydration] = -> { Qsql::Rails.instantiate(Marker, row) }
      abort "checked hydration disagrees with Rails" if arms.fetch(:checked_hydration).call.attributes != stock.attributes
    end
    if Qsql.source.respond_to?(:transaction)
      arms[:rails_source_transaction] = lambda do
        Qsql.source.transaction(connection_owner: base) do |db, transaction|
          result = Read.call(db, id: 1)
          transaction.after_rollback(&callback)
          result
        end
      end
    end
    iterations = Integer(ENV.fetch("QSQL_BENCH_ITERATIONS", "4000"))
    rounds = Integer(ENV.fetch("QSQL_BENCH_ROUNDS", "12"))
    base.release_connection
    results = arms.to_h do |name, work|
      1000.times { work.call }
      [name, []]
    end
    rounds.times do |round|
      arms.to_a.rotate(round).each do |name, work|
        GC.start
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        before = GC.stat(:total_allocated_objects)
        iterations.times { work.call }
        allocated = GC.stat(:total_allocated_objects) - before
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        results.fetch(name) << { us: elapsed * 1e6 / iterations, objects: allocated.to_f / iterations }
      end
    end
    puts JSON.generate(ruby: RUBY_DESCRIPTION, rails: ActiveRecord.version.to_s, postgres: pg.server_version,
                       qsql: $LOADED_FEATURES.grep(%r{/qsql/rails\.rb\z}).fetch(0), iterations:, rounds:, results:)
  end
end

WriteBench.run(ENV.fetch("DATABASE_URL"))
