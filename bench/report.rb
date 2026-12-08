# frozen_string_literal: true

require "digest"
require "etc"
require "json"
require "open3"
require "tempfile"
require "time"

module BenchReport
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

  def self.provenance
    files = Dir["lib/**/*.rb", "examples/**/*.{rb,sql}", "bench/**/*.{rb,sh}", "Gemfile", "qsql.gemspec"].sort
    digest = Digest::SHA256.new
    files.each { |file| digest << file << "\0" << Digest::SHA256.file(file).digest }
    revision = Open3.capture2("git", "rev-parse", "HEAD").first.strip
    changes = Open3.capture2("git", "status", "--porcelain", "--", "lib", "examples", "bench", "Gemfile", "qsql.gemspec", ":(exclude)bench/RESULTS*.md").first
    cpu = File.read("/proc/cpuinfo")[/^model name\s*:\s*(.+)$/, 1] if File.readable?("/proc/cpuinfo")
    system = Etc.uname
    affinity = File.read("/proc/self/status")[/^Cpus_allowed_list:\s*(\S+)$/, 1] if File.readable?("/proc/self/status")
    info = { date: Time.now.utc.iso8601, revision: "`#{revision}`#{' (benchmark inputs have working-tree changes)' unless changes.empty?}",
      source_fingerprint: "SHA-256 `#{digest.hexdigest}`", host: "#{cpu || system[:machine]}, #{system[:sysname]} #{system[:release]}" }
    info[:allowed_cpus] = affinity if affinity
    info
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
  elsif %w[run smoke publish].include?(mode) && !paths.empty?
    sections = paths.map { |path| JSON.parse(File.read(path)) }
    sections.each { |entry| entry.fetch("samples") }
    report = { "provenance" => BenchReport.provenance, "sections" => sections }
    markdown = BenchReport.render(report)
    if mode == "smoke"
      puts "Benchmark smoke passed: #{sections.map { |entry| entry.fetch('title') }.join('; ')}."
    else
      BenchReport.atomic_write("tmp/bench/results.json", JSON.pretty_generate(report) + "\n")
      BenchReport.atomic_write("bench/RESULTS.md", markdown) if mode == "publish"
      puts markdown
    end
  else
    abort "Usage: ruby bench/report.rb render PATH"
  end
end
