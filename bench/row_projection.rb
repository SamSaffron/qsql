# frozen_string_literal: true

# bundle exec ruby --yjit bench/row_projection.rb [--json]
# Uses DATABASE_URL or the usual libpq PG* variables.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "active_record"
require "qsql"
require "qsql/rails/hydration"
require_relative "report"

module RowProjectionBench
  extend Qsql::Queries

  SIZE = 32

  class Item < ActiveRecord::Base
    self.table_name = "items"
  end

  Related = many(<<~SQL).index_by(:id)
    SELECT id, author_id, reply_to_id, created_at, updated_at, body, visible, attached_ids, lock_version
    FROM items ORDER BY id
  SQL
  Records = Qsql::Rails.project(Related, "RowProjectionBench::Item")

  def self.run(json:)
    quick = ENV["BENCH_QUICK"] == "1"
    iterations = quick ? 3 : Integer(ENV.fetch("QSQL_BENCH_ITERATIONS", 1000))
    rounds = quick ? 1 : Integer(ENV.fetch("QSQL_BENCH_ROUNDS", 7))
    abort "iterations and rounds must be positive" unless iterations.positive? && rounds.positive?
    schema = "qsql_projection_bench_#{Process.pid}"
    PG.connect(*[ENV["DATABASE_URL"]].compact) do |pg|
      pg.exec("CREATE SCHEMA #{schema}").clear
      begin
        pg.exec(<<~SQL).clear
          SET search_path TO #{schema};
          CREATE TABLE items (
            id bigint PRIMARY KEY, author_id bigint NOT NULL, reply_to_id bigint,
            created_at timestamp NOT NULL, updated_at timestamp NOT NULL,
            body text NOT NULL, visible boolean NOT NULL,
            attached_ids bigint[], lock_version integer NOT NULL DEFAULT 0
          );
          INSERT INTO items
          SELECT n, 123, NULLIF(n - 1, 0), now(), now(), 'item ' || n,
                 n % 2 = 0, ARRAY[n, n + 1]::bigint[], 0
          FROM generate_series(1, #{SIZE}) AS n;
        SQL
        options = pg.conninfo_hash.slice(:host, :port, :password, :sslmode).merge(
          adapter: "postgresql", database: pg.db, username: pg.user, schema_search_path: schema
        )
        ActiveRecord::Base.establish_connection(options)
        measure(Qsql.connect(pg), iterations, rounds, json:)
      ensure
        ActiveRecord::Base.remove_connection
        pg.exec("SET client_min_messages TO warning; DROP SCHEMA #{schema} CASCADE").clear
      end
    end
  end

  def self.measure(db, iterations, rounds, json:)
    Records.prepare!(db)
    rows = Related.call(db)
    abort "expected #{SIZE} typed rows" unless rows.size == SIZE
    arms = {
      stringify_keys: -> { rows.dup.transform_values! { |row| Item.instantiate(row.to_h.stringify_keys) } },
      prepared: -> { Records.transform_values!(rows.dup) }
    }
    expected = snapshot(Item.order(:id).index_by(&:id))
    arms.each do |name, work|
      abort "wrong #{name} result" unless snapshot(work.call) == expected
      [iterations, 200].min.times { work.call }
    end

    samples = arms.transform_values { [] }
    rounds.times do |round|
      arms.to_a.rotate(round).each do |name, work|
        GC.start
        before = GC.stat(:total_allocated_objects)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        iterations.times { work.call }
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        allocated = GC.stat(:total_allocated_objects) - before
        samples.fetch(name) << { us: elapsed * 1e6 / iterations, objects: allocated.to_f / iterations }
      end
    end
    results = samples.map do |name, values|
      objects = median(values.map { |sample| sample.fetch(:objects) })
      [name.to_s.tr("_", " "), format("%.2f", median(values.map { |sample| sample.fetch(:us) })),
       format("%.2f", objects), format("%.2f", objects / SIZE)]
    end
    BenchReport.emit({ title: "Prepared Rails projection of keyed rows", metadata: {
      ruby: RUBY_DESCRIPTION, rails: ActiveRecord.version.to_s, postgres: db.pg.server_version,
      rows_per_pass: SIZE, iterations:, rounds:
    }, tables: [{ title: "Transform the same previously-read hash", rows: results,
      columns: ["Case", "µs/pass, median", "Objects/pass, median", "Objects/row, median"],
      note: "Both modes duplicate the keyed hash and transform its values in place. Query execution and preparation are outside the measured loop." }], samples: }, json:)
  end

  def self.snapshot(records)
    records.transform_values { |record| [record.persisted?, record.attributes] }
  end

  def self.median(values)
    sorted = values.sort
    (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
  end
end

abort "Usage: ruby bench/row_projection.rb [--json]" unless ARGV.empty? || ARGV == ["--json"]
RowProjectionBench.run(json: ARGV == ["--json"])
