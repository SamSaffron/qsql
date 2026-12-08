# frozen_string_literal: true

# DATABASE_URL=postgres:///qsql_dev bundle exec ruby --yjit bench/writes.rb
# With --json, emit a suite report section and use PG* defaults if no URL is supplied.
# From the baseline worktree, run the same script by relative path with QSQL_BENCH_LIB=lib.
$LOAD_PATH.unshift File.expand_path(ENV.fetch("QSQL_BENCH_LIB", "../lib"), ENV.key?("QSQL_BENCH_LIB") ? Dir.pwd : __dir__)
require_relative "report"
require "active_record"
require "qsql/rails"

module WriteBench
  extend Qsql::Queries

  Read = one("SELECT * FROM markers WHERE id = :id")
  Write = one("UPDATE markers SET last_read_id = last_read_id + 1 WHERE id = :id RETURNING *")
  ReadNative = one("SELECT * FROM native_markers WHERE id = :id")

  class Marker < ActiveRecord::Base
    self.table_name = "markers"
    enum :timeline, { home: 0, notifications: 1 }
  end

  class NativeMarker < Marker
    self.table_name = "native_markers"
    self.primary_key = "id" # the view has the same rows as markers
  end

  def self.run(url, suite:)
    config = url || { adapter: "postgresql", database: ENV.fetch("PGDATABASE") }
    schema = "qsql_write_bench_#{Process.pid}"
    PG.connect(*[url].compact) do |pg|
      pg.exec("CREATE SCHEMA #{schema}").clear
      begin
        pg.exec(<<~SQL).clear
          SET search_path TO #{schema};
          CREATE TABLE markers (
            id bigint PRIMARY KEY, user_id bigint NOT NULL, timeline integer NOT NULL,
            last_read_id bigint NOT NULL, lock_version integer NOT NULL, updated_at timestamp NOT NULL
          );
          INSERT INTO markers VALUES (1, 2, 0, 0, 0, CURRENT_TIMESTAMP);
          CREATE TYPE marker_state AS ENUM ('unread', 'read');
          CREATE VIEW native_markers AS SELECT markers.*, 'unread'::marker_state AS state FROM markers;
        SQL
        ActiveRecord::Base.establish_connection(config)
        run_cases(pg, schema, suite:)
      ensure
        ActiveRecord::Base.connection_pool.disconnect! if ActiveRecord::Base.connected?
        pg.exec("DROP SCHEMA #{schema} CASCADE").clear
      end
    end
  end

  def self.run_cases(pg, schema, suite:)
    base = ActiveRecord::Base
    base.with_connection { |adapter| adapter.schema_search_path = schema }
    Qsql.diagnostics = false unless suite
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
      native = ReadNative.call(db, id: 1)
      native_stock = NativeMarker.find(1)
      arms[:manual_native_enum_hydration] = -> { NativeMarker.instantiate(native.to_h.stringify_keys) }
      arms[:checked_native_enum_hydration] = -> { Qsql::Rails.instantiate(NativeMarker, native) }
      %i[manual_native_enum_hydration checked_native_enum_hydration].each do |name|
        abort "wrong #{name} result" unless arms.fetch(name).call.attributes == native_stock.attributes && native_stock.state == "unread"
      end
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
    if suite && !(arms.key?(:checked_hydration) && arms.key?(:rails_source_transaction))
      abort "write suite requires checked hydration and Rails source transactions"
    end
    # Validate actual returned rows and the stored increment outside timing.
    updated = arms.fetch(:direct_write).call
    abort "wrong write" unless updated.id == row.id && updated.last_read_id == row.last_read_id + 1
    %i[direct_read rails_with raw_transaction manual_rails_transaction rails_source_transaction].each do |name|
      abort "wrong #{name} result" if arms.key?(name) && arms.fetch(name).call.to_h != updated.to_h
    end
    abort "wrong manual hydration" unless arms.fetch(:manual_hydration).call.attributes == stock.attributes

    noop = -> { base.transaction { :noop } }
    probes = { noop_ar_transaction: noop, with_then_noop_ar_transaction: -> { Qsql.with {}; noop.call } }
    arms.merge!(probes)
    boundaries = probes.to_h do |name, work|
      base.release_connection # check-in restores Rails' lazy transaction state
      base.lease_connection
      sql = []
      listener = ->(event) { sql << event.payload[:sql] if event.payload[:name] == "TRANSACTION" }
      result = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { work.call }
      abort "no-op transaction did not run" unless result == :noop
      abort "#{name} unexpectedly sent transaction SQL: #{sql.join(', ')}" if suite && !sql.empty?
      [name, sql]
    end

    quick = ENV["BENCH_QUICK"] == "1"
    iterations = quick ? 4 : Integer(ENV.fetch("QSQL_BENCH_ITERATIONS", suite ? 500 : 4000))
    rounds = quick ? 1 : Integer(ENV.fetch("QSQL_BENCH_ROUNDS", suite ? 7 : 12))
    abort "iterations and rounds must be positive" unless iterations.positive? && rounds.positive?
    results = arms.to_h do |name, work|
      base.release_connection
      [iterations, 1000].min.times { work.call }
      [name, []]
    end
    rounds.times do |round|
      arms.to_a.rotate(round).each do |name, work|
        base.release_connection
        base.lease_connection if probes.key?(name)
        GC.start
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        before = GC.stat(:total_allocated_objects)
        iterations.times { work.call }
        allocated = GC.stat(:total_allocated_objects) - before
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        results.fetch(name) << { us: elapsed * 1e6 / iterations, objects: allocated.to_f / iterations }
      end
    end
    unless suite
      return puts JSON.generate(ruby: RUBY_DESCRIPTION, rails: ActiveRecord.version.to_s, postgres: pg.server_version,
        qsql: $LOADED_FEATURES.grep(%r{/qsql/rails\.rb\z}).fetch(0), iterations:, rounds:, results:, boundaries:)
    end

    rows = results.map do |name, samples|
      times, objects = %i[us objects].map { |key| samples.map { |s| s.fetch(key) }.sort }
      [name.to_s.tr("_", " "), format("%.2f [%.2f–%.2f]", median(times), times.first, times.last), format("%.2f", median(objects))]
    end
    trace = boundaries.map { |name, sql| "#{name.to_s.tr('_', ' ')}: #{sql.empty? ? 'none' : sql.join(', ')}" }.join("; ")
    BenchReport.emit({ title: "Writes, hydration and transactions", metadata: { rails: ActiveRecord.version.to_s, diagnostics: Qsql.diagnostics, iterations:, rounds:,
      "Transaction SQL on one untimed call" => trace },
      tables: [{ title: "Warm operations on a single marker", columns: ["Case", "µs/call, median [min–max]", "Objects/call, median"], rows:,
        note: "Direct write increments and returns the row; hydration reuses a previously read row. Native enum cases add a PostgreSQL enum to the same projection. Transaction reads use the same query. The two no-op cases use a held Rails lease; the Qsql.with block executes no query." }],
      samples: results }, json: true)
  end

  def self.median(sorted)
    (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
  end
end

abort "Usage: ruby bench/writes.rb [--json]" unless ARGV.empty? || ARGV == ["--json"]
suite = ARGV == ["--json"]
WriteBench.run(suite ? ENV["DATABASE_URL"] : ENV.fetch("DATABASE_URL"), suite:)
