# frozen_string_literal: true

# Isolate Ruby dispatch from network noise, then measure shaping on real PostgreSQL results.
require_relative "../lib/qsql"
require_relative "report"

module OverheadBench
  extend Qsql::Queries
  SQL = "SELECT id, id % 30 AS bucket FROM generate_series(1, :count::int) AS id ORDER BY id"
  All = many(SQL)
  Indexed = many(SQL).index_by(:id)
  Grouped = many(SQL).group_by(:bucket)
  FILTER = "SELECT id FROM generate_series(1, 1) AS id WHERE id = ANY(:ids)"
  Filtered = many(FILTER)
  Skipped = many(FILTER).skip_if_empty(:ids)
  Page = many("SELECT id FROM generate_series(1, 10) AS id WHERE id = ANY(:ids) /*min*/ /*max*/ ORDER BY id LIMIT :limit")
    .optional(:min, "AND id >= :min").optional(:max, "AND id < :max").skip_if_empty(:ids)
  WireQuery = value("SELECT 1 AS n")

  class Stub
    def initialize(result) = @result = result
    def exec_prepared(*) = @result
  end

  def self.measure(title, cases, count:, scale:, unit:, note:)
    quick = ENV["BENCH_QUICK"] == "1"
    rounds = quick ? 1 : 11
    count = 8 if quick
    warmup = [count, 2_000].min
    allocations = [count, 1_000].min
    cases.each_value { |run| warmup.times { run.call } }
    times = cases.transform_values { [] }
    rounds.times do |round|
      cases.to_a.rotate(round).each do |name, run|
        GC.start
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        count.times { run.call }
        times[name] << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * scale / count
      end
    end
    objects = cases.transform_values do |run|
      before = GC.stat(:total_allocated_objects)
      allocations.times { run.call }
      (GC.stat(:total_allocated_objects) - before).fdiv(allocations)
    end
    rows = times.map do |name, sample|
      [name, format("%.2f [%.2f–%.2f]", sample.sort[rounds / 2], sample.min, sample.max), format("%.2f", objects.fetch(name))]
    end
    table = { title:, note: "#{note} #{rounds} rounds of #{count} calls per case.",
      columns: ["Case", "#{unit}/call, median [min–max]", "Objects/call"], rows: }
    [table, { unit:, rounds: times, calls_per_round: count, objects_per_call: objects }]
  end

  def self.run
    connect = ENV["DATABASE_URL"] ? [ENV["DATABASE_URL"]] : []
    PG.connect(*connect) do |pg|
      db = Qsql.connect(pg)
      Qsql.boot!(db)
      raise "wrong wire result" unless WireQuery.call(db) == 1
      result = pg.exec_prepared(WireQuery.pg_name, [], WireQuery.format, WireQuery.param_map)
      stub = Stub.new(result)
      dispatch = Qsql::DB.allocate
      dispatch.instance_variable_set(:@pg, stub)
      dispatch.instance_variable_set(:@prepared, { WireQuery.key => true })
      dispatch.instance_variable_set(:@unnamed, {})
      dispatch.instance_variable_set(:@prepare, true)
      send_query = ->(subscribers) { dispatch.exec(WireQuery, Qsql::Statement::NO_BINDS, subscribers) }
      checked = nil
      send_query.call([->(event) { checked = event }])
      raise "wrong dispatch event" unless checked&.rows == 1 && checked.prepared && checked.label == WireQuery.label
      dispatch_table, dispatch_samples = measure("Prepared dispatch with stubbed transport", {
        "No subscribers" => -> { send_query.call(nil) },
        "One no-op subscriber" => -> { send_query.call(SUBSCRIBERS) }
      }, count: 500_000, scale: 1e9, unit: "ns",
        note: "Both cases reuse the same PG result; no wire I/O, bind encoding, row materialization, or subscriber lookup is timed.")

      ids = [1, 2, 3, 4]
      selections = {
        "Explicit variant" => -> { Page.variant(:max, :min).call(db, ids:, limit: 5, min: 2, max: 4) },
        "Build and use two parts" => -> { Page.build(ids:, limit: 5).use(:min, min: 2).use(:max, max: 4).call(db) }
      }
      raise "wrong selected rows" unless selections.values.all? { |run| run.call.map(&:id) == [2, 3] }
      ids = [].freeze
      raise "did not skip empty selection" unless selections.values.all? { |run| run.call == [] }
      selection_table, selection_samples = measure("Warm optional part selection", selections,
        count: 100_000, scale: 1e9, unit: "ns",
        note: "Same two-part statement and four binds. Verified with rows first; skip_if_empty avoids database I/O during timing.")

      roundtrip = ->(statement) { statement.call(db, ids: []) }
      all = -> { All.call(db, count: 1_000) }
      row_index = -> { all.call.each_with_object({}) { |row, hash| hash[row.id] = row } }
      row_groups = -> { all.call.group_by(&:bucket) }
      index = -> { Indexed.call(db, count: 1_000) }
      groups = -> { Grouped.call(db, count: 1_000) }
      raise "different index" unless row_index.call.transform_values(&:to_h) == index.call.transform_values(&:to_h)
      raise "different groups" unless row_groups.call.transform_values { |rows| rows.map(&:to_h) } == groups.call.transform_values { |rows| rows.map(&:to_h) }
      raise "wrong empty result" unless [Filtered, Skipped].all? { |statement| roundtrip.call(statement) == [] }
      shape_table, shape_samples = measure("Result shaping and empty binds", {
        "1,000 rows, index in Ruby" => row_index,
        "1,000 rows, qsql index_by" => index,
        "1,000 rows, group in Ruby" => row_groups,
        "1,000 rows, qsql group_by" => groups,
        "Empty array, SQL round trip" => -> { roundtrip.call(Filtered) },
        "Empty array, skip_if_empty" => -> { roundtrip.call(Skipped) }
      }, count: 1_000, scale: 1e6, unit: "µs",
        note: "Real SQL over PostgreSQL. The keyed readers build the Hash without an intermediate row array; the empty-array shortcut sends no SQL.")

      { title: "Dispatch and result shaping", metadata: { qsql_diagnostics: Qsql.diagnostics },
        tables: [dispatch_table, selection_table, shape_table],
        samples: { dispatch: dispatch_samples, selection: selection_samples, shaping: shape_samples } }
    ensure
      result&.clear
    end
  end

  SUBSCRIBERS = [->(_event) {}].freeze
end

abort "Usage: ruby bench/overhead.rb [--json]" unless ARGV.empty? || ARGV == ["--json"]
BenchReport.emit(OverheadBench.run, json: ARGV.include?("--json"))
