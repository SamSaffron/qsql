# frozen_string_literal: true

# Seed qsql_bench via bench/run.rb first, then: bundle exec ruby [--yjit] bench/lifecycle.rb [--json]
# BENCH_QUICK=1 reduces the rounds and warm-up for a correctness smoke check.
require_relative "forum_measurement"

module LifecycleBenchmark
  BOOT = "Qsql.boot! (forum query set)"
  FIRST = "First topic page on a fresh connection"
  WARM = "Warm topic page (same connection)"

  def self.worker(round)
    samples = {}
    metadata = ForumMeasurement.connect do |pg|
      db = Qsql.connect(pg)
      abort "Expected uncompiled forum queries" if Forum::LatestTopics.compiled?
      samples[BOOT], = ForumMeasurement.measure_one(round) { Qsql.boot!(db) }
      queries = Qsql.queries
      statements = queries.flat_map(&:known_statements)
      abort "Boot did not compile the forum query set" unless statements.all?(&:compiled?)
      ForumMeasurement.metadata(pg).merge("forum_queries" => queries.size, "compiled_statements" => statements.size,
                                          "compiled_load_plans" => statements.sum { |s| s.plans.size })
    end

    snapshot = ForumMeasurement.connect do |pg|
      db = Qsql.connect(pg)
      abort "Expected no prepared statements on the fresh connection" unless db.prepared.empty?
      samples[FIRST], page = ForumMeasurement.measure_one(round) { ForumMeasurement.page(db) }
      expected = ForumMeasurement.snapshot(page)
      abort "Expected both topic and tag statements to be prepared" unless db.prepared.size == 2

      warmup = ForumMeasurement.quick? ? 2 : 60
      iterations = ForumMeasurement.quick? ? 3 : 200
      metadata["warmup_calls"] = warmup
      warmup.times { ForumMeasurement.page(db) }
      samples[WARM] = ForumMeasurement.measure(round, iterations) { ForumMeasurement.page(db) }
      abort "Warm topic page did not match first result" unless ForumMeasurement.snapshot(ForumMeasurement.page(db)) == expected
      expected
    end
    puts JSON.generate(metadata: metadata, samples: samples, snapshot: snapshot)
  end

  def self.run(json:)
    samples = Hash.new { |h, name| h[name] = [] }
    rounds = ForumMeasurement.rounds
    metadata = expected = nil
    1.upto(rounds) do |round|
      warn "Lifecycle: fresh Ruby process #{round}/#{rounds}"
      result = ForumMeasurement.worker({}, __FILE__, "--worker", round.to_s)
      metadata ||= result.fetch("metadata")
      expected ||= result.fetch("snapshot")
      abort "Lifecycle workers disagree" unless result.fetch("metadata") == metadata && result.fetch("snapshot") == expected
      result.fetch("samples").each { |name, sample| samples[name] << sample }
    end
    metadata = metadata.merge("rounds" => rounds,
      "boot scope" => "Forum statement, optional variant, and load-plan compilation; excludes Ruby startup, requires, connection and Qsql wrapping.",
      "first page scope" => "30 topics and their tags after boot, on a second connection; includes statement preparation and shaping, not connection or wrapping.",
      "warm scope" => "Same workload and connection after warm-up, reusing prepared statements. PostgreSQL is not restarted between rounds.")
    ForumMeasurement.report("Qsql lifecycle", metadata, samples, json: json)
  end
end

case ARGV
in ["--worker", round] then LifecycleBenchmark.worker(Integer(round))
in [] | ["--json"] then LifecycleBenchmark.run(json: ARGV.include?("--json"))
else abort "Usage: #{$PROGRAM_NAME} [--json]"
end
