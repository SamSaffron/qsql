# frozen_string_literal: true

require "digest"
require "etc"
require "json"
require "open3"
require "securerandom"
require "shellwords"
require "tempfile"
require "time"

module BenchReport
  INPUTS = %w[lib examples bench Gemfile qsql.gemspec Rakefile].freeze
  RESULTS_FILE = "bench/RESULTS.md"
  OUTPUT_DIR = "tmp/bench"
  LOCKFILE = "Gemfile.lock"
  SETTINGS = %w[ROUNDS WARMUP ITERATIONS RTT_MS QSQL_BENCH_ITERATIONS QSQL_BENCH_ROUNDS QSQL_DIAGNOSTICS QSQL_BENCH_PORT].freeze

  def self.emit(report, json: false)
    puts(json ? JSON.pretty_generate(report) : section(report, heading: "#"))
  end

  def self.section(report, heading: "##")
    # Normalize keys for both standalone reports and JSON read back from subprocesses.
    report = JSON.parse(JSON.generate(report), symbolize_names: true)
    lines = ["#{heading} #{report.fetch(:title)}", ""]
    Array(report[:notes]).each { |note| lines.push(note, "") }
    report.fetch(:metadata).each do |key, value|
      lines << "- **#{key.to_s.tr('_', ' ')}:** #{value}"
    end
    lines << "" unless report.fetch(:metadata).empty?
    report.fetch(:tables).each do |table|
      lines.push("#{heading}# #{table.fetch(:title)}", "")
      lines.push(table[:note], "") if table[:note]
      columns = table.fetch(:columns)
      lines << row(columns)
      lines << row(["---", *Array.new(columns.size - 1, "---:")])
      table.fetch(:rows).each do |cells|
        raise ArgumentError, "wrong cell count in #{table.fetch(:title)}: #{cells.inspect}" unless cells.size == columns.size
        lines << row(cells)
      end
      lines << ""
    end
    lines.join("\n")
  end

  def self.row(cells) = "| #{cells.map { |value| value.to_s.gsub('|', '\\|').gsub("\n", ' ') }.join(' | ')} |"

  def self.git(*args)
    out, _, status = Open3.capture3("git", *args)
    out if status.success?
  rescue Errno::ENOENT
    nil
  end

  def self.source_snapshot(publish: false)
    revision = git("rev-parse", "--verify", "HEAD")&.strip if git("rev-parse", "--show-toplevel")&.chomp == Dir.pwd
    scope = ["--", *INPUTS, ":(exclude)#{RESULTS_FILE}"]
    changes = git("status", "--porcelain=v1", "--untracked-files=all", "--ignored=matching", *scope) if revision
    if publish
      abort "Cannot publish benchmarks: run from the root of a Git checkout with a committed revision." unless revision
      abort "Cannot publish benchmarks: could not read the Git status of benchmark inputs." unless changes
      unless changes.empty?
        abort "Cannot publish benchmarks: benchmark inputs must be clean and tracked. Commit changes or remove local files in the benchmark scope:\n#{changes}"
      end
      tracked = git("ls-files", "-v", "-z", *scope)
      abort "Cannot publish benchmarks: could not list tracked benchmark inputs." unless tracked
      if tracked.split("\0").any? { |entry| entry.match?(/\A[Sa-z] /) }
        abort "Cannot publish benchmarks: benchmark inputs must not be marked skip-worktree or assume-unchanged. Use a full checkout."
      end
    end

    digest = Digest::SHA256.new
    Dir.glob(INPUTS.map { |path| "#{path}{,/**/*}" }, File::FNM_DOTMATCH).sort.each do |file|
      next if file == RESULTS_FILE
      # Git tracks a symlink's destination path, not the bytes that the benchmark would read.
      abort "Cannot publish benchmarks: symlink in benchmark inputs: #{file}" if publish && File.symlink?(file)
      next unless File.file?(file)
      digest << file << "\0" << Digest::SHA256.file(file).digest
    end
    { revision:, changes:, source_fingerprint: digest.hexdigest }
  end

  def self.provenance(source = source_snapshot)
    revision = source.fetch(:revision)
    changes = source.fetch(:changes)
    revision_label = revision ? "`#{revision}`" : "unavailable (no Git checkout with a commit)"
    if revision
      revision_label += " (Git status unavailable)" if changes.nil?
      revision_label += " (benchmark inputs have working-tree changes)" if changes && !changes.empty?
    end
    cpu = File.read("/proc/cpuinfo")[/^model name\s*:\s*(.+)$/, 1] if File.readable?("/proc/cpuinfo")
    system = Etc.uname
    affinity = File.read("/proc/self/status")[/^Cpus_allowed_list:\s*(\S+)$/, 1] if File.readable?("/proc/self/status")
    info = { date: Time.now.utc.iso8601, revision: revision_label,
      source_fingerprint: "SHA-256 `#{source.fetch(:source_fingerprint)}`", host: "#{cpu || system[:machine]}, #{system[:sysname]} #{system[:release]}" }
    info[:allowed_cpus] = affinity if affinity
    info
  end

  def self.publication_lock
    require "bundler"
    abort "Cannot publish benchmarks: #{LOCKFILE} is missing or unreadable. Run `bundle install` first." unless File.file?(LOCKFILE) && File.readable?(LOCKFILE)
    if ENV.key?("QSQL_BENCH_LIB")
      abort "Cannot publish benchmarks with QSQL_BENCH_LIB set; unset it to measure the checked-out code."
    end
    unless Bundler.default_gemfile.to_s == File.expand_path("Gemfile") &&
           Bundler.default_lockfile.expand_path.to_s == File.expand_path(LOCKFILE)
      abort "Cannot publish benchmarks: use the checkout's Gemfile and #{LOCKFILE}, not a Bundler override."
    end
    abort "Cannot publish benchmarks: Bundler must run in frozen mode; check `bundle config get frozen`." unless Bundler.frozen_bundle?
    File.binread(LOCKFILE)
  rescue Bundler::GemfileNotFound
    abort "Cannot publish benchmarks: use the checkout's Gemfile and #{LOCKFILE}."
  end

  def self.prepare_publication(directory)
    source = source_snapshot(publish: true)
    lock = publication_lock
    settings = ENV.slice(*SETTINGS).map { |name, value| "#{name}=#{Shellwords.escape(value)}" }
    info = provenance(source).merge(gemfile_lock_sha256: Digest::SHA256.hexdigest(lock),
      benchmark_overrides: settings.empty? ? "none (launcher defaults)" : "`#{settings.join(' ')}`")
    File.binwrite(File.join(directory, LOCKFILE), lock)
    File.write(File.join(directory, "snapshot.json"), JSON.generate(source: source, provenance: info))
  end

  def self.publish(directory, sections)
    snapshot = JSON.parse(File.read(File.join(directory, "snapshot.json")), symbolize_names: true)
    lock = File.binread(File.join(directory, LOCKFILE))
    unless source_snapshot(publish: true) == snapshot.fetch(:source)
      abort "Cannot publish benchmarks: the revision or source fingerprint changed during the run. Rerun from a clean checkout."
    end
    unless publication_lock == lock && Digest::SHA256.hexdigest(lock) == snapshot.fetch(:provenance).fetch(:gemfile_lock_sha256)
      abort "Cannot publish benchmarks: #{LOCKFILE} changed during the run. Rerun with a stable lockfile."
    end

    artifact_dir = "#{OUTPUT_DIR}/publication-#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{SecureRandom.hex(4)}"
    info = snapshot.fetch(:provenance).merge(bundler: Bundler::VERSION, publication_artifacts: "`#{artifact_dir}`")
    report = { "provenance" => info, "sections" => sections }
    markdown = render(report)
    json = JSON.pretty_generate(report) + "\n"

    Dir.mkdir(artifact_dir)
    File.binwrite(File.join(artifact_dir, LOCKFILE), lock)
    File.write(File.join(artifact_dir, "results.json"), json)
    File.write(File.join(artifact_dir, "RESULTS.md"), markdown)
    atomic_write("#{OUTPUT_DIR}/results.json", json)
    atomic_write(RESULTS_FILE, markdown)
    warn "Benchmark publication artifacts: #{artifact_dir}"
    puts markdown
  end

  def self.render(report)
    info = report.fetch("provenance").map { |key, value| "- **#{key.to_s.tr('_', ' ')}:** #{value}" }.join("\n")
    <<~MD + report.fetch("sections").map { |entry| section(entry) }.join("\n")
      # qsql benchmarks

      #{info}

      Run the full suite with `bundle exec rake bench`. It starts a throwaway PostgreSQL
      instance, prints this report, and saves unrounded samples to `tmp/bench/results.json`.
      `bundle exec rake bench:publish` also replaces this file after all checks pass.
      `bundle exec rake bench:smoke` checks the workloads without publishing timings.
      The launcher defaults to production-style bind validation (`QSQL_DIAGNOSTICS=0`;
      set `QSQL_DIAGNOSTICS=1` to measure the development mode outside the Rails worker,
      which always uses the production Railtie settings).

      The warm forum workloads compare both matched controls and common application styles.
      The other sections measure different costs: fresh process/connection lifecycle,
      the Rails integration, result shaping and dispatch, independent reads in a pipeline,
      and writes, model hydration and transaction boundaries.
      Smaller times are better. Bracketed min–max ranges are the spread of **round averages**,
      not request percentiles or confidence intervals. Small gaps may not be resolved by a run.

    MD
  end

  def self.atomic_write(path, data)
    Tempfile.create([".bench-", ".tmp"], File.dirname(path)) do |file|
      file.write(data)
      file.chmod(0o644)
      file.close
      File.rename(file.path, path)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  mode, *paths = ARGV
  if mode == "render" && paths.size == 1
    puts BenchReport.render(JSON.parse(File.read(paths.first)))
  elsif mode == "snapshot" && paths.size == 1
    BenchReport.prepare_publication(paths.first)
  elsif %w[run smoke publish].include?(mode) && paths.size >= (mode == "publish" ? 2 : 1)
    snapshot_dir = paths.shift if mode == "publish"
    sections = paths.map { |path| JSON.parse(File.read(path)) }
    sections.each { |entry| entry.fetch("samples") }
    case mode
    when "smoke"
      sections.each { |entry| BenchReport.section(entry) }
      puts "Benchmark smoke passed: #{sections.map { |entry| entry.fetch('title') }.join('; ')}."
    when "publish"
      BenchReport.publish(snapshot_dir, sections)
    else
      report = { "provenance" => BenchReport.provenance, "sections" => sections }
      markdown = BenchReport.render(report)
      BenchReport.atomic_write("#{BenchReport::OUTPUT_DIR}/results.json", JSON.pretty_generate(report) + "\n")
      puts markdown
    end
  else
    abort "Usage: ruby bench/report.rb render PATH"
  end
end
