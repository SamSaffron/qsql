# frozen_string_literal: true

# PostgreSQL must accept both Unix and 127.0.0.1 TCP connections on the same
# port/database. Use a Unix DATABASE_URL (or ordinary PG* defaults) for the
# database/user. Only connection-local temp tables are created.
#
#   DATABASE_URL=postgres:///qsql_dev RTT_MS=0.3 \
#     "$(ruby -e 'print Gem.user_dir')/bin/bundle" exec ruby --yjit bench/pipeline.rb
#
# Set PGHOST to the Unix socket directory if libpq's default differs.
# RTT_MS, WARMUP, ITERATIONS, and ROUNDS override the defaults below.
# BENCH_QUICK=1 reduces repetitions for a correctness smoke test; --json emits
# the machine-readable report instead of Markdown. Progress goes to stderr.
require "digest"
require "json"
require "rbconfig"
require "socket"
require_relative "../lib/qsql"

module PipelineBench
  SIZES = [1, 2, 4, 8, 30].freeze
  TOPICS = 8_192
  BATCH_SIZE = 30
  TEMP_BUFFERS = "64MB"
  LOOPBACK = "127.0.0.1"

  module Reads
    extend Qsql::Queries
  end

  # Distinct statements model independent sets of attributes for a page of topics.
  STATEMENTS = (1..SIZES.max).map do |kind|
    Reads.const_set("Items#{kind}", Reads.many(<<~SQL))
      SELECT topic_id, score, label FROM pg_temp.pipeline_items
      WHERE kind = #{kind} AND topic_id = ANY(:ids)
      ORDER BY topic_id
    SQL
  end.freeze

  random = Random.new(421)
  topic_ids = (1..TOPICS).to_a
  ID_BATCHES = Array.new(8) { topic_ids.sample(BATCH_SIZE, random:).sort.freeze }.freeze

  def self.seed(pg)
    pg.exec("SET temp_buffers = '#{TEMP_BUFFERS}'").clear
    pg.exec(<<~SQL).clear
      CREATE TEMP TABLE pipeline_items (
        kind integer NOT NULL,
        topic_id integer NOT NULL,
        score integer NOT NULL,
        label text NOT NULL,
        PRIMARY KEY (kind, topic_id)
      );
      INSERT INTO pg_temp.pipeline_items
      SELECT kind, topic_id, (topic_id * 13 + kind) % 100,
             lpad('item-' || topic_id || '-' || kind, 32, '.')
      FROM generate_series(1, #{SIZES.max}) AS kind
      CROSS JOIN generate_series(1, #{TOPICS}) AS topic_id;
      ANALYZE pg_temp.pipeline_items;
    SQL
  end

  def self.working_set(pg)
    buffers, buffer_bytes, relation_bytes = pg.exec(<<~SQL) { |result| result.values.first }
      SELECT current_setting('temp_buffers'),
             pg_size_bytes(current_setting('temp_buffers')),
             pg_total_relation_size('pg_temp.pipeline_items')
    SQL
    buffer_bytes, relation_bytes = Integer(buffer_bytes), Integer(relation_bytes)
    abort "Temp table and indexes (#{relation_bytes} bytes) exceed temp_buffers (#{buffers})" if relation_bytes > buffer_bytes
    { temp_buffers: buffers, temp_buffers_bytes: buffer_bytes, temp_relation_bytes: relation_bytes }
  end

  def self.sequential(db, stmts, ids)
    stmts.map { |s| s.call(db, ids: ids) }
  end

  def self.pipelined(db, stmts, ids)
    futures = nil
    db.pipeline { |p| futures = stmts.map { |s| p.call(s, ids: ids) } }
    futures.map(&:value)
  end

  def self.checksum(rows)
    Digest::SHA256.hexdigest(JSON.generate(rows))
  end

  def self.check(transport, n, cases)
    ID_BATCHES.each do |ids|
      expected = checksum((1..n).map do |kind|
        ids.map { |id| [id, (id * 13 + kind) % 100, "item-#{id}-#{kind}".rjust(32, ".")] }
      end)
      cases.each do |name, run|
        actual = checksum(run.call(ids).map { |rows| rows.map { |r| [r.topic_id, r.score, r.label] } })
        abort "Checksum mismatch: #{transport}, N=#{n}, #{name}: got #{actual}, expected #{expected}" unless actual == expected
      end
    end
  end

  def self.clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
  end

  def self.median(values)
    sorted = values.sort
    (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
  end

  # A separate calibration, not a direct measurement of network RTT: these
  # timings include query execution, Ruby/libpq, and (where used) proxy overhead.
  def self.select_one_samples(pg, quick)
    (quick ? 1 : 10).times { pg.exec_params("SELECT 1", []).clear }
    Array.new(quick ? 3 : 80) do
      started = clock
      pg.exec_params("SELECT 1", []).clear
      clock - started
    end
  end

  def self.measure(db, transport, warmup, iterations, rounds)
    unnamed = db.unprepared
    SIZES.map do |n|
      stmts = STATEMENTS.first(n)
      cases = {
        "prepared seq" => ->(ids) { sequential(db, stmts, ids) },
        "prepared pipe" => ->(ids) { pipelined(db, stmts, ids) },
        "unnamed seq" => ->(ids) { sequential(unnamed, stmts, ids) },
        "unnamed pipe" => ->(ids) { pipelined(unnamed, stmts, ids) },
      }
      warn "#{transport}: #{n} statement(s) per batch"
      check(transport, n, cases)
      work = ->(run, count) { count.times { |i| run.call(ID_BATCHES[i % ID_BATCHES.size]) } }
      cases.each_value { |run| work.call(run, warmup) }
      samples = Array.new(rounds) do |round|
        timings = cases.to_a.rotate(round).to_h do |name, run|
          GC.start
          started = clock
          work.call(run, iterations)
          [name, (clock - started) / iterations]
        end
        { round: round + 1, cases: timings }
      end
      { transport:, statements: n, rounds: samples }
    end
  end

  def self.positive_env(name, default)
    value = Integer(ENV.fetch(name, default.to_s), 10, exception: false)
    abort "#{name} must be a positive integer" unless value&.positive?
    value
  end

  def self.unix_options
    url = ENV["DATABASE_URL"]
    options = if url && !url.empty?
      PG::Connection.conninfo_parse(url).filter_map { |opt| [opt[:keyword].to_sym, opt[:val]] if opt[:val] }.to_h
    else
      {}
    end
    host = options[:host] || ENV.fetch("PGHOST", "")
    abort "Use a Unix socket in DATABASE_URL or PGHOST" unless host.empty? || (host.start_with?("/") && !host.include?(","))
    options.merge(host:, hostaddr: "", connect_timeout: 3)
  end

  def self.tcp_connect(options, port)
    PG.connect(options.merge(host: LOOPBACK, hostaddr: LOOPBACK, port:, sslmode: "disable", gssencmode: "disable")) do |pg|
      pg.socket_io.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      yield pg
    end
  end

  def self.with_proxy(upstream_port, rtt_ms)
    script = File.join(__dir__, "tcp_delay_proxy.rb")
    IO.popen([RbConfig.ruby, script, upstream_port.to_s, rtt_ms.to_s], "r") do |proxy|
      port = Integer(proxy.gets, exception: false)
      abort "TCP delay proxy did not report a listening port" unless port&.between?(1, 65_535)
      yield port
    ensure
      begin
        Process.kill("TERM", proxy.pid)
      rescue Errno::ESRCH
        # The proxy already exited.
      end
    end
  end

  def self.measure_transport(pg, transport, injected_rtt_ms, quick:, warmup:, iterations:, rounds:)
    warn "#{transport}: calibrating SELECT 1 and seeding the temp table"
    select_one = select_one_samples(pg, quick)
    seed(pg)
    space = working_set(pg)
    db = Qsql.connect(pg)
    abort "This benchmark requires Qsql's db.unprepared and db.pipeline APIs" unless db.respond_to?(:unprepared) && db.respond_to?(:pipeline)
    Qsql.boot!(db)
    {
      transport:, injected_rtt_ms:, select_one:, space:,
      batches: measure(db, transport, warmup, iterations, rounds),
    }
  end

  def self.timing_row(batch, mode)
    seq, pipe = %w[seq pipe].map do |style|
      batch.fetch(:rounds).map { |round| round.fetch(:cases).fetch("#{mode} #{style}") }
    end
    summaries = [seq, pipe].map { |times| format("%.3f [%.3f–%.3f]", median(times), times.min, times.max) }
    [batch.fetch(:transport), batch.fetch(:statements), *summaries, format("%.2f×", median(seq) / median(pipe))]
  end

  def self.report(results, metadata)
    calibration = results.to_h { |result| [result.fetch(:transport), result.fetch(:select_one)] }
    batches = results.flat_map { |result| result.fetch(:batches) }
    example = batches.find { |batch| batch.values_at(:transport, :statements) == ["TCP + delay relay", 8] }
    _, _, sequential, pipeline, speedup = timing_row(example, "prepared")
    tables = [
      {
        title: "Transport calibration",
        note: "Observed SELECT 1 includes query execution, Ruby/libpq, and relay/scheduling overhead; it is not network RTT. Both TCP paths use loopback; the relay injects half the configured RTT each way.",
        columns: ["Transport", "Injected RTT (ms)", "Observed median SELECT 1 (ms)"],
        rows: results.map do |result|
          [result.fetch(:transport), result.fetch(:injected_rtt_ms), format("%.3f", median(result.fetch(:select_one)))]
        end,
      },
      {
        title: "Session-local working set",
        columns: ["Transport", "temp_buffers", "temp_buffers (bytes)", "Temp table and indexes (bytes)"],
        rows: results.map do |result|
          space = result.fetch(:space)
          [result.fetch(:transport), *space.values_at(:temp_buffers, :temp_buffers_bytes, :temp_relation_bytes)]
        end,
      },
    ]
    %w[prepared unnamed].each do |mode|
      tables << {
        title: "#{mode.capitalize} reads (ms per batch)",
        note: "Median [min–max] of round averages. Speedup is sequential median / pipeline median. Canonical decoded-result checksums match for every case.",
        columns: ["Transport", "Statements", "Sequential", "Pipeline", "Speedup"],
        rows: batches.map { |batch| timing_row(batch, mode) },
      }
    end
    {
      title: "Qsql pipeline benchmark", metadata:, tables:,
      notes: ["Eight prepared statements over the delay relay: **#{sequential.split.first} → #{pipeline.split.first} ms/batch (#{speedup})** with #{results.last.fetch(:injected_rtt_ms)} ms of injected RTT."],
      samples: { select_one_ms: calibration, batch_ms: batches },
    }
  end

  def self.run
    quick = ENV["BENCH_QUICK"] == "1"
    warmup = positive_env("WARMUP", quick ? 1 : 40)
    iterations = positive_env("ITERATIONS", quick ? 2 : 40)
    rounds = positive_env("ROUNDS", quick ? 2 : 7)
    counts = { quick:, warmup:, iterations:, rounds: }
    rtt_ms = Float(ENV.fetch("RTT_MS", "0.3"), exception: false)
    abort "RTT_MS must be finite and non-negative" unless rtt_ms&.finite? && rtt_ms >= 0

    options = unix_options
    PG.connect(options) do |unix|
      abort "Expected a Unix socket connection" unless unix.host.start_with?("/")
      upstream_port = unix.port
      options = options.merge(user: unix.user, dbname: unix.db)
      results = [measure_transport(unix, "Unix", 0, **counts)]
      results << tcp_connect(options, upstream_port) { |pg| measure_transport(pg, "Direct TCP", 0, **counts) }
      with_proxy(upstream_port, rtt_ms) do |proxy_port|
        results << tcp_connect(options, proxy_port) { |pg| measure_transport(pg, "TCP + delay relay", rtt_ms, **counts) }
      end

      version = unix.exec("SHOW server_version") { |result| result.getvalue(0, 0) }
      report(results, {
        ruby: RUBY_VERSION,
        yjit: !!(defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?),
        pg: PG::VERSION,
        libpq: PG.library_version,
        postgresql: version,
        qsql_diagnostics: Qsql.diagnostics,
        topic_ids_per_statement: BATCH_SIZE,
        topics: TOPICS,
        attribute_sets: STATEMENTS.size,
        quick:,
        warmup_batches_per_case: warmup,
        batches_per_round: iterations,
        rounds:,
      })
    end
  end
end

if $PROGRAM_NAME == __FILE__
  usage = "Usage: [DATABASE_URL=postgres:///qsql_dev] [RTT_MS=0.3] [WARMUP=40] [ITERATIONS=40] [ROUNDS=7] [BENCH_QUICK=1] ruby bench/pipeline.rb [--json]"
  if ARGV == ["--help"]
    puts usage
    exit
  end
  abort usage unless ARGV.empty? || ARGV == ["--json"]
  require_relative "report"
  BenchReport.emit(PipelineBench.run, json: ARGV == ["--json"])
end
