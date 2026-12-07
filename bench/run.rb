# frozen_string_literal: true

# Uses libpq's PG* environment. Only the qsql_bench schema may be seeded.
# BENCH_QUICK=1 is a correctness smoke run, not a performance result.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "optparse"
require "qsql"
require_relative "report"
require_relative "../examples/seed"
%w[pg qsql mini_sql sequel active_record].each { |runner| require_relative "runners/#{runner}" }

module ForumBench
  RUNNERS = [PgBinaryRunner, QsqlTuplesRunner, PgRunner, QsqlRunner, MiniSqlRunner, SequelRunner,
             ActiveRecordPluckRunner, ActiveRecordRunner].to_h { |runner| [runner::ID, runner] }.freeze
  BASELINE = PgBinaryRunner::ID
  WORKLOADS = {
    "user"   => ["One row by primary key", :user, [1234], 5000, 24],
    "topics" => ["30 topics and their tags", :topic_list, [1, 30], 1000, 8],
    "posts"  => ["1000 posts", :posts, [5000, 1000], 60, 3]
  }.freeze
  VALUE_METHODS = { "user" => :user_values, "topics" => :topic_values, "posts" => :post_values }.freeze

  # A separate reference path, independent of the runner projections and tag
  # grouping. In particular, compare the tags attached to each topic, rather
  # than comparing a bag of tags or a byte count across the page.
  class Reference
    def initialize(pg)
      @pg = pg
      registry = PG::BasicTypeRegistry.new.register_default_types
      registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
      pg.type_map_for_results = PG::BasicTypeMapForResults.new(pg, registry: registry)
    end

    def user_values(id)
      rows = values("SELECT id, username, name, trust_level, created_at FROM users WHERE id = $1", [id])
      raise "reference: expected exactly one user for #{id}" unless rows.size == 1
      rows.first
    end

    def topic_values(viewer, limit)
      rows = values(<<~SQL, [viewer, limit])
        SELECT t.id, t.title, c.name, u.username, t.highest_post_number, tu.last_read_post_number,
               coalesce(tu.last_read_post_number < t.highest_post_number, true),
               ARRAY(SELECT tags.name FROM topic_tags JOIN tags ON tags.id = topic_tags.tag_id WHERE topic_tags.topic_id = t.id)
        FROM topics t
        JOIN categories c ON c.id = t.category_id
        JOIN users u ON u.id = t.user_id
        LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = $1
        WHERE t.visible AND t.deleted_at IS NULL AND (NOT c.restricted OR c.id IN (
          SELECT category_id FROM category_visibilities WHERE user_id = $1))
        ORDER BY t.created_at DESC, t.id DESC LIMIT $2
      SQL
      rows.each { |row| row.last.sort! }
      require_count(rows, limit)
    end

    def post_values(after, limit)
      require_count(values(<<~SQL, [after, limit]), limit)
        SELECT id, topic_id, post_number, user_id, raw, like_count, created_at
        FROM posts WHERE id > $1 ORDER BY id LIMIT $2
      SQL
    end

    private

    def values(sql, params)
      @pg.exec_params(sql, params, &:values)
    end

    def require_count(rows, count)
      raise "reference: expected #{count} rows, got #{rows.size}" unless rows.size == count
      rows
    end
  end

  def self.canonical(row)
    case row
    when Array then row.map { |field| canonical(field) }
    when Time then row.to_r # Exact instant, including fractional seconds; ignore timezone representation.
    else row
    end
  end

  # Secondary guard on the timed consumers themselves. It cannot replace the
  # row-by-row comparison, which detects equal-length strings and swapped tags.
  def self.sink(id, values)
    case id
    when "user"
      user_id, username, name, trust, timestamp = values
      user_id + username.bytesize + (name&.bytesize || 0) + trust + timestamp.to_i
    when "topics"
      values.sum do |topic_id, title, category, author, _, _, unread, tags|
        topic_id + title.bytesize + category.bytesize + author.bytesize + (unread ? 1 : 0) + tags.sum(&:bytesize)
      end
    when "posts"
      values.sum { |post_id, topic_id, number, author_id, raw, likes, timestamp| post_id + topic_id + number + author_id + raw.bytesize + likes + timestamp.to_i }
    end
  end

  def self.validate(id, method, args, runners, reference)
    value_method = VALUE_METHODS.fetch(id)
    expected_values = reference.public_send(value_method, *args)
    expected = canonical(expected_values)
    expected_sink = sink(id, expected_values)
    runners.each do |klass, runner|
      actual = canonical(runner.public_send(value_method, *args))
      unless actual.eql?(expected)
        if id == "user" || !actual.is_a?(Array)
          detail = "expected #{expected.inspect}; got #{actual.inspect}"
        elsif actual.size != expected.size
          detail = "expected #{expected.size} rows; got #{actual.size}"
        else
          index = expected.each_index.find { |i| !expected[i].eql?(actual[i]) }
          detail = "row #{index + 1}: expected #{expected[index].inspect}; got #{actual[index].inspect}"
        end
        abort "Value gate failed: #{klass::ID}, #{id} #{args.inspect}: #{detail}"
      end
      unless runner.public_send(method, *args) == expected_sink
        abort "Timed consumer gate failed: #{klass::ID}, #{id} #{args.inspect}"
      end
    end
  end

  def self.measure(runs, iterations, rounds, warmup, allocations)
    runs.each_value { |work| warmup.times { work.call } }
    samples = runs.transform_keys { |runner| runner::ID }.transform_values { [] }
    rounds.times do |round|
      runs.to_a.rotate(round).each do |runner, work|
        GC.start
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_microsecond)
        iterations.times { work.call }
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_microsecond) - started
        samples.fetch(runner::ID) << { round: round + 1, iterations: iterations, elapsed_us: elapsed, us_per_call: elapsed / iterations }
      end
    end
    runs.to_h do |runner, work|
      GC.start
      before = GC.stat(:total_allocated_objects)
      allocations.times { work.call }
      objects = GC.stat(:total_allocated_objects) - before
      [runner::ID, { case_id: runner::ID, case_name: runner::NAME, warmup_calls: warmup, rounds: samples.fetch(runner::ID),
                     allocations: { iterations: allocations, objects: objects, objects_per_call: objects.fdiv(allocations) } }]
    end
  end

  def self.median(values)
    sorted = values.sort
    (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
  end

  def self.tables(workloads, baseline)
    latency = []
    allocations = []
    workloads.each_value do |workload|
      cases = workload.fetch(:cases)
      times = cases.transform_values { |s| s.fetch(:rounds).map { |round| round.fetch(:us_per_call) } }
      medians = times.transform_values { |values| median(values) }
      counts = cases.transform_values { |s| s.dig(:allocations, :objects_per_call) }
      cases.each_key do |id|
        min, max = times.fetch(id).minmax
        latency << [workload[:title], id, medians[id].round(2), min.round(2), max.round(2), ratio(medians, id, baseline)]
        allocations << [workload[:title], id, counts[id].round(2), ratio(counts, id, baseline)]
      end
    end
    [
      { title: "Warm latency", columns: ["Workload", "Case ID", "Median µs/call", "Min round avg", "Max round avg", "× #{baseline}"],
        note: "Minimum and maximum are round-average spread, not request percentiles. Ratios use unrounded values.", rows: latency },
      { title: "Ruby object allocations", columns: ["Workload", "Case ID", "Objects/call", "× #{baseline}"],
        note: "Measured separately from latency using Ruby's total allocated object counter (not native allocations or bytes).", rows: allocations }
    ]
  end

  def self.ratio(values, id, baseline)
    denominator = values[baseline]
    denominator && denominator.positive? ? (values.fetch(id) / denominator).round(3) : "n/a"
  end

  def self.takeaway(workloads)
    comparisons = [
      ["user", "Primary key", "qsql-rows", "pg-binary"],
      ["posts", "1,000 posts", "qsql-tuples", "pg-text"]
    ].filter_map do |workload, label, candidate, control|
      cases = workloads.fetch(workload).fetch(:cases)
      next unless cases.key?(candidate) && cases.key?(control)
      measured, baseline = [candidate, control].map do |id|
        median(cases.fetch(id).fetch(:rounds).map { |r| r.fetch(:us_per_call) })
      end
      format("%s: `%s` %.2f µs vs `%s` %.2f µs (%.2f×)", label, candidate, measured, control, baseline, measured / baseline)
    end
    "Observed medians: #{comparisons.join('; ')}." unless comparisons.empty?
  end

  def self.options(argv)
    selected, seed, json = nil, false, false
    parser = OptionParser.new do |opts|
      opts.banner = "Usage: bundle exec ruby [--yjit] bench/run.rb [--seed] [--json] [--only ID,ID]"
      opts.on("--seed", "Reseed qsql_bench (also seeded if missing)") { seed = true }
      opts.on("--json", "Emit structured report with unrounded samples") { json = true }
      opts.on("--only IDS", "Exact IDs: #{RUNNERS.keys.join(', ')}; qsql selects both qsql cases") { |ids| selected = ids.split(",", -1) }
    end
    parser.parse!(argv)
    raise OptionParser::InvalidArgument, argv.join(" ") unless argv.empty?
    if selected
      unknown = selected - RUNNERS.keys - ["qsql"]
      raise OptionParser::InvalidArgument, "unknown runner ID(s): #{unknown.map(&:inspect).join(', ')}" if selected.empty? || !unknown.empty?
      selected = selected.flat_map { |id| id == "qsql" ? %w[qsql-tuples qsql-rows] : [id] }
    end
    classes = selected ? RUNNERS.values_at(*RUNNERS.keys.intersection(selected)) : RUNNERS.values
    quick = ENV["BENCH_QUICK"] == "1"
    rounds = Integer(ENV.fetch("ROUNDS", quick ? "2" : "9"), 10)
    raise ArgumentError, "ROUNDS must be positive" unless rounds.positive?
    [classes, seed, json, quick, rounds]
  rescue OptionParser::ParseError, ArgumentError => e
    abort "#{e.message}\n#{parser}"
  end

  def self.run(argv)
    classes, seed, json, quick, rounds = options(argv)
    allocations = quick ? 5 : 100

    # Keep caller settings other than search_path; all connections must see the same fixture.
    ENV["PGOPTIONS"] = [ENV["PGOPTIONS"], "-c search_path=qsql_bench"].compact.join(" ")
    PG.connect do |pg|
      missing = pg.exec("SELECT to_regclass('qsql_bench.posts')") { |result| result.getvalue(0, 0).nil? }
      if seed || missing
        warn "Seeding qsql_bench…"
        Forum.seed(pg, schema: "qsql_bench")
      end
      server = pg.parameter_status("server_version")
      transport = pg.host.start_with?("/", "@") ? "Unix socket" : "TCP"
      reference = Reference.new(pg)
      runners = classes.to_h { |klass| [klass, klass.new] }
      # Validate every measured input before any timing, plus a NULL name and a
      # viewer without staff visibility. The probes never enter the timed loops.
      WORKLOADS.each do |id, (title, method, args)|
        warn "Validating #{title} across selected cases…"
        validate(id, method, args, runners, reference)
        validate(id, method, [1233], runners, reference) if id == "user"
        validate(id, method, [2, 30], runners, reference) if id == "topics"
      end
      workloads = WORKLOADS.to_h do |id, (title, method, args, normal_count, quick_count)|
        iterations = quick ? quick_count : normal_count
        warn "Measuring #{title} (#{rounds} × #{iterations} calls per case)…"
        first, second = args
        runs = runners.transform_values do |runner|
          call = runner.method(method)
          args.size == 1 ? -> { call.call(first) } : -> { call.call(first, second) }
        end
        [id, { title: title, arguments: args, cases: measure(runs, iterations, rounds, iterations / 2, allocations) }]
      end
      versions = %w[pg mini_sql sequel sequel_pg activerecord].filter_map do |name|
        "#{name} #{Gem.loaded_specs[name].version}" if Gem.loaded_specs[name]
      end
      metadata = {
        ruby: RUBY_DESCRIPTION, yjit: !!(defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?),
        postgresql: server, transport: transport, libraries: versions.join(", "),
        qsql: Qsql::VERSION, qsql_diagnostics: Qsql.diagnostics, rounds: rounds, quick: quick, baseline: BASELINE,
        baseline_selected: classes.include?(PgBinaryRunner),
        quality_gates: "Passed: exact ordered values (including timestamp fractions), tag names per topic, expected row counts and timed-consumer sinks."
      }
      cases = { title: "Cases and comparison roles", columns: ["Case ID", "Implementation", "Role"],
                rows: classes.map { |klass| [klass::ID, klass::NAME, klass::ROLE] } }
      title = "Warm forum benchmarks (YJIT #{metadata[:yjit] ? 'on' : 'off'})"
      BenchReport.emit({ title: title, metadata: metadata, tables: [cases, *tables(workloads, BASELINE)],
                         notes: [quick ? "Quick smoke samples; do not use these as performance evidence." : nil,
                                 takeaway(workloads),
                                 "Connections and statements are warm. Validation, setup and GC before each sample are untimed.",
                                 "Only pg-binary and qsql-tuples are matched controls. Application cases keep their normal query and result shapes.",
                                 classes.include?(PgBinaryRunner) ? nil : "Ratios are n/a when the named baseline is not selected."].compact,
                         samples: workloads }, json: json)
    end
  end
end

ForumBench.run(ARGV) if $PROGRAM_NAME == __FILE__
