# frozen_string_literal: true

# Usage: eval "$(bin/pg start)" && bundle exec ruby [--yjit] bench/run.rb [--seed] [--only qsql,pg]
# Every runner answers the same three questions and reads every field once. The answers must match.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pg"
require "qsql"
require_relative "../examples/seed"
%w[pg qsql mini_sql sequel active_record].each { |runner| require_relative "runners/#{runner}" }

# Everything happens in a schema called qsql_bench. Nothing outside it is touched.
ENV["PGOPTIONS"] = "-c search_path=qsql_bench"
if ARGV.delete("--seed") || PG.connect.exec("SELECT to_regclass('qsql_bench.posts')").getvalue(0, 0).nil?
  seeding = PG.connect
  Forum.seed(seeding, schema: "qsql_bench")
  seeding.close
end

only = ARGV[ARGV.index("--only") + 1].split(",") if ARGV.include?("--only")
runners = [PgRunner, QsqlTuplesRunner, QsqlRunner, MiniSqlRunner, SequelRunner, ActiveRecordPluckRunner, ActiveRecordRunner]
runners.select! { |r| only.any? { |name| r::NAME.downcase.include?(name) } } if only
runners.map!(&:new)

WORKLOADS = {
  "one row by primary key"          => [5000, ->(r) { r.user(1234) }],
  "30 topics and their tags"        => [1000, ->(r) { r.topic_list(1, 30) }],
  "1000 posts"                      => [60,   ->(r) { r.posts(5000, 1000) }]
}.freeze
ROUNDS = Integer(ENV.fetch("ROUNDS", "9"))

clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_microsecond) }
median = ->(values) { values.sort[values.size / 2] }
results = WORKLOADS.to_h do |title, (iterations, work)|
  answers = runners.to_h { |r| [r.class::NAME, work.(r)] }
  abort "answers differ for #{title}: #{answers}" unless answers.values.uniq.size == 1
  runners.each { |r| (iterations / 2).times { work.(r) } }
  times = Hash.new { |h, k| h[k] = [] }
  ROUNDS.times do |round|
    runners.rotate(round).each do |r|
      GC.start
      started = clock.()
      iterations.times { work.(r) }
      times[r] << (clock.() - started) / iterations
    end
  end
  [title, runners.to_h do |r|
    before = GC.stat(:total_allocated_objects)
    100.times { work.(r) }
    [r.class::NAME, [median.(times[r]), times[r].min, times[r].max, (GC.stat(:total_allocated_objects) - before) / 100]]
  end]
end

yjit = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
server = PG.connect.exec("SHOW server_version").getvalue(0, 0)
versions = { "pg" => PG::VERSION, "mini_sql" => MiniSql::VERSION, "sequel" => Sequel.version, "activerecord" => ActiveRecord.version.to_s }
versions["sequel_pg"] = Gem.loaded_specs["sequel_pg"].version.to_s if Gem.loaded_specs["sequel_pg"]
puts "### Ruby #{RUBY_VERSION}, YJIT #{yjit ? 'on' : 'off'}", ""
puts "PostgreSQL #{server} over a Unix socket. #{versions.map { |name, v| "#{name} #{v}" }.join(', ')}.",
     "Median of #{ROUNDS} rounds, lowest to highest round in square brackets, microseconds per call. Objects allocated per call in round brackets.", ""
puts "| | #{results.keys.join(' | ')} |", "|---|#{'---:|' * results.size}"
runners.each do |r|
  name = r.class::NAME
  cells = results.values.map { |by_runner| format("%.0f [%.0f–%.0f] (%d)", *by_runner.fetch(name)) }
  puts "| #{name} | #{cells.join(' | ')} |"
end
