# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require_relative "report"
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require_relative "../examples/forum"

module ForumMeasurement
  SCHEMA = "qsql_bench"
  PAGE_SIZE = 30

  def self.quick? = ENV["BENCH_QUICK"] == "1"

  def self.rounds
    count = Integer(ENV.fetch("ROUNDS", quick? ? "2" : "9"))
    count.positive? ? count : abort("ROUNDS must be positive")
  end

  def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_microsecond)

  def self.measure_one(round)
    GC.start
    start = clock
    result = yield
    elapsed = clock - start
    [sample(round, 1, elapsed), result]
  end

  def self.measure(round, iterations)
    GC.start
    start = clock
    iterations.times { yield }
    elapsed = clock - start
    sample(round, iterations, elapsed)
  end

  def self.sample(round, iterations, elapsed)
    { "round" => round, "iterations" => iterations, "us_per_call" => elapsed / iterations }
  end
  private_class_method :sample

  def self.connect
    PG.connect(*[ENV["DATABASE_URL"]].compact) do |pg|
      pg.exec("SET search_path TO #{SCHEMA}").clear
      check_fixture(pg)
      yield pg
    end
  end

  def self.check_fixture(pg)
    valid = pg.exec("SELECT current_schema(), to_regclass('#{SCHEMA}.topics')") do |result|
      result.getvalue(0, 0) == SCHEMA && !result.getvalue(0, 1).nil?
    end
    valid or abort("Expected the seeded #{SCHEMA} forum schema; run bench/run.rb against this database first")
  end

  def self.page(db) = Forum::TopicList.call(db, viewer: 1, limit: PAGE_SIZE)

  def self.snapshot(page)
    result = page.map do |t|
      [t.id, t.title, t.category, t.author, t.highest_post_number, t.last_read_post_number, t.unread?, t.tags]
    end
    unless result.size == PAGE_SIZE && result.first&.values_at(0, 2, 3, 7) == [10_000, "Staff", "user1", %w[support performance]]
      abort "Unexpected forum page; use the standard bench/run.rb seed"
    end
    result
  end

  def self.metadata(pg)
    { "ruby" => RUBY_DESCRIPTION, "yjit" => (defined?(RubyVM::YJIT) ? RubyVM::YJIT.enabled? : false),
      "qsql" => Qsql::VERSION, "pg" => PG::VERSION, "postgresql" => pg.parameter_status("server_version"),
      "transport" => (pg.host.start_with?("/", "@") ? "Unix socket" : "TCP"), "schema" => SCHEMA,
      "diagnostics" => Qsql.diagnostics, "quick" => quick? }
  end

  def self.worker(env, script, *args)
    jit = defined?(RubyVM::YJIT) ? [RubyVM::YJIT.enabled? ? "--yjit" : "--disable-yjit"] : []
    stdout, status = Open3.capture2(env, RbConfig.ruby, *jit, script, *args)
    abort "#{File.basename(script)} worker failed (#{status})" unless status.success?
    JSON.parse(stdout)
  end

  def self.report(title, metadata, samples, json:)
    rows = samples.map do |name, rounds|
      times = rounds.map { |sample| sample.fetch("us_per_call") }.sort
      middle = times.size / 2
      median = times.size.odd? ? times[middle] : (times[middle - 1] + times[middle]) / 2
      [name, *[median, times.first, times.last].map { |value| value.round(2) }]
    end
    table = { "title" => "Time per operation (µs)", "columns" => ["Case", "Median", "Min", "Max"], "rows" => rows }
    BenchReport.emit({ title: title, metadata: metadata, tables: [table], samples: samples }, json: json)
  end
end
