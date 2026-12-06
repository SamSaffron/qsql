# frozen_string_literal: true

# Isolate Ruby dispatch from network noise, then measure shaping on real PostgreSQL results.
# DATABASE_URL=postgres:///qsql_dev bundle exec ruby --yjit bench/overhead.rb
require_relative "../lib/qsql"

module OverheadBench
  extend Qsql::Queries
  SQL = "SELECT id, id % 30 AS bucket FROM generate_series(1, :count::int) AS id ORDER BY id"
  All = many(SQL)
  Indexed = many(SQL).index_by(:id)
  Grouped = many(SQL).group_by(:bucket)
  FILTER = "SELECT id FROM generate_series(1, 1) AS id WHERE id = ANY(:ids)"
  Filtered = many(FILTER)
  Skipped = many(FILTER).skip_if_empty(:ids)
  WireQuery = value("SELECT 1 AS n")

  # Previous warmed path with the identical PG result and metadata but no subscriber check.
  # The real Qsql::DB runs against the same stub, whose preallocated result removes IO noise.
  class NoHookDB < Qsql::DB
    def exec(statement, params)
      key = statement.key
      result =
        if @prepare && !statement.custom_plan?
          # Delete and insert again: the Hash keeps insertion order, so the first key is the LRU.
          checked = @prepared.delete(key)
          return first_exec(statement, params, parsed: checked == false) unless checked
          @prepared[key] = true
          begin
            @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
          rescue PG::InvalidSqlStatementName
            @prepared.delete(key)
            raise unless @pg.transaction_status == PG::PQTRANS_IDLE
            return first_exec(statement, params)
          end
        else
          return first_exec(statement, params) unless @checked[key]
          @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
        end
      begin
        result.type_map = statement.result_map
      rescue StandardError
        result.clear
        raise
      end
      result
    end
  end

  class Stub
    def initialize(result) = @result = result
    def exec_prepared(*) = @result
  end

  def self.measure(cases, count, scale:, decimals:)
    rounds = 11
    cases.each_value { |run| 2000.times { run.call } }
    times = cases.transform_values { [] }
    rounds.times do |round|
      cases.to_a.rotate(round).each do |name, run|
        GC.start
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        count.times { run.call }
        times[name] << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * scale / count
      end
    end
    cases.each do |name, run|
      before = GC.stat(:total_allocated_objects)
      1000.times { run.call }
      objects = (GC.stat(:total_allocated_objects) - before) / 1000.0
      sample = times[name]
      cells = [sample.sort[rounds / 2], sample.min, sample.max].map { |v| format("%.#{decimals}f", v) }
      puts "| #{name} | #{cells[0]} [#{cells[1]}–#{cells[2]}] | #{format('%.2f', objects)} |"
    end
  end

  def self.run
    connect = ENV["DATABASE_URL"] ? [ENV["DATABASE_URL"]] : []
    PG.connect(*connect) do |pg|
      db = Qsql.connect(pg)
      Qsql.boot!(db)
      WireQuery.call(db)
      result = pg.exec_prepared(WireQuery.pg_name, [], WireQuery.format, WireQuery.param_map)
      stub = Stub.new(result)
      before, after = NoHookDB.allocate, Qsql::DB.allocate
      [before, after].each do |instance|
        instance.instance_variable_set(:@pg, stub)
        instance.instance_variable_set(:@prepared, { WireQuery.key => true })
        instance.instance_variable_set(:@prepare, true)
      end
      puts "### No-subscriber prepared dispatch, ns/call", "", "| Case | Median [min–max] | Objects |", "|---|---:|---:|"
      measure({ "Pre-hook dispatch" => -> { before.exec(WireQuery, Qsql::Statement::NO_BINDS) },
                "Actual dispatch, no subscribers" => -> { after.exec(WireQuery, Qsql::Statement::NO_BINDS) } }, 2_000_000,
              scale: 1e9, decimals: 1)
      roundtrip = ->(statement) { statement.call(db, ids: []) }
      all = -> { All.call(db, count: 1_000) }
      row_index = -> { all.call.each_with_object({}) { |row, hash| hash[row.id] = row } }
      row_groups = -> { all.call.group_by(&:bucket) }
      raise "different index" unless row_index.call.transform_values(&:to_h) == Indexed.call(db, count: 1_000).transform_values(&:to_h)
      raise "different groups" unless row_groups.call.transform_values { |rows| rows.map(&:to_h) } == Grouped.call(db, count: 1_000).transform_values { |rows| rows.map(&:to_h) }
      raise "different empty result" unless roundtrip.call(Filtered) == roundtrip.call(Skipped)
      puts "", "### Result shaping over the Unix socket, µs/call", "", "| Case | Median [min–max] | Objects |", "|---|---:|---:|"
      measure({ "1,000 rows, Ruby index" => row_index,
                "1,000 rows, qsql index_by" => -> { Indexed.call(db, count: 1_000) },
                "1,000 rows, Ruby group_by" => row_groups,
                "1,000 rows, qsql group_by" => -> { Grouped.call(db, count: 1_000) },
                "Empty array, SQL round trip" => -> { roundtrip.call(Filtered) },
                "Empty array, skip_if_empty" => -> { roundtrip.call(Skipped) } }, 1_000, scale: 1e6, decimals: 2)
    ensure
      result&.clear
    end
  end
end

OverheadBench.run
