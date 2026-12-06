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
require "digest"
require "json"
require "rbconfig"
require "socket"
require_relative "../lib/qsql"

module PipelineBench
  SIZES = [8, 30].freeze
  TOPICS = 8_192
  BATCH_SIZE = 30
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
  def self.select_one_ms(pg)
    10.times { pg.exec_params("SELECT 1", []).clear }
    median(Array.new(80) do
      started = clock
      pg.exec_params("SELECT 1", []).clear
      clock - started
    end)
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
      check(transport, n, cases)
      work = ->(run, count) { count.times { |i| run.call(ID_BATCHES[i % ID_BATCHES.size]) } }
      cases.each_value { |run| work.call(run, warmup) }
      timings = cases.transform_values { [] }
      rounds.times do |round|
        cases.to_a.rotate(round).each do |name, run|
          GC.start
          started = clock
          work.call(run, iterations)
          timings.fetch(name) << (clock - started) / iterations
        end
      end
      cells = timings.values.map { |times| format("%.3f [%.3f–%.3f]", median(times), times.min, times.max) }
      "| #{transport} | #{n} | #{cells.join(' | ')} |"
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

  def self.run
    warmup = positive_env("WARMUP", 40)
    iterations = positive_env("ITERATIONS", 40)
    rounds = positive_env("ROUNDS", 7)
    rtt_ms = Float(ENV.fetch("RTT_MS", "0.3"), exception: false)
    abort "RTT_MS must be finite and non-negative" unless rtt_ms&.finite? && rtt_ms >= 0

    options = unix_options
    PG.connect(options) do |unix|
      abort "Expected a Unix socket connection" unless unix.host.start_with?("/")
      db = Qsql.connect(unix)
      abort "This benchmark requires Qsql's db.unprepared and db.pipeline APIs" unless db.respond_to?(:unprepared) && db.respond_to?(:pipeline)

      upstream_port = unix.port
      options = options.merge(user: unix.user, dbname: unix.db)
      direct_ms = tcp_connect(options, upstream_port) { |pg| select_one_ms(pg) }
      with_proxy(upstream_port, rtt_ms) do |proxy_port|
        tcp_connect(options, proxy_port) do |tcp|
          proxied_ms = select_one_ms(tcp)
          seed(unix)
          seed(tcp)
          Qsql.boot!(db)
          rows = measure(db, "Unix", warmup, iterations, rounds) +
            measure(Qsql.connect(tcp), "TCP + proxy", warmup, iterations, rounds)

          yjit = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
          version = unix.exec("SHOW server_version") { |result| result.getvalue(0, 0) }
          puts "Ruby #{RUBY_VERSION}, YJIT #{yjit ? 'on' : 'off'}, pg #{PG::VERSION}, libpq #{PG.library_version}, PostgreSQL #{version}.", ""
          puts "TCP: both legs on loopback; injected RTT #{rtt_ms} ms (#{rtt_ms / 2} ms each way)."
          puts format("Observed median SELECT 1: direct TCP %.3f ms; proxied TCP %.3f ms (difference %+.3f ms, including proxy/scheduling overhead).",
            direct_ms, proxied_ms, proxied_ms - direct_ms)
          puts "#{BATCH_SIZE} indexed topic IDs per read, #{TOPICS} topics across #{STATEMENTS.size} attribute sets in a temp table; decoded result checksums match.",
            "#{warmup} warm-up batches per case; median [min–max] of #{rounds} rounds of #{iterations} batches, ms per batch (N statements).", "",
            "| Transport | N | Prepared sequential | Prepared pipeline | Unnamed sequential | Unnamed pipeline |",
            "|---|---:|---:|---:|---:|---:|", *rows
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  usage = "Usage: [DATABASE_URL=postgres:///qsql_dev] [RTT_MS=0.3] [WARMUP=40] [ITERATIONS=40] [ROUNDS=7] ruby bench/pipeline.rb"
  if ARGV == ["--help"]
    puts usage
    exit
  end
  abort usage unless ARGV.empty?
  PipelineBench.run
end
