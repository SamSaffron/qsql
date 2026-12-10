# frozen_string_literal: true

require "bundler"
require "digest"
require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class BenchReportTest < Minitest::Test
  LOCK = "GEM\r\n  remote: https://rubygems.org/\r\n  specs:\r\n"
  SECTION = { "title" => "Example", "metadata" => {}, "tables" => [], "samples" => { "case" => [1.23456789] } }.freeze
  SAMPLE = "tmp/bench/section.json"
  SNAPSHOT = "tmp/snapshot"
  RESULT = "bench/RESULTS.md"

  def setup
    @root = Dir.mktmpdir("qsql-bench-test-")
    FileUtils.mkdir_p(path("bench"))
    %w[report.rb run.sh].each { |file| FileUtils.cp(File.join(__dir__, "../bench", file), path("bench")) }
    write("Gemfile", "source 'https://rubygems.org'\n")
    write("Gemfile.lock", LOCK)
    write(".gitignore", "/tmp/\n/Gemfile.lock\n/lib/ignored.rb\n")
    write("lib/fixture.rb", "# tracked input\n")
    write(RESULT, "historical timings\n")
    write(SAMPLE, JSON.generate(SECTION))
    FileUtils.mkdir_p(path(SNAPSHOT))
    git("init", "-q")
    git("add", ".")
    commit
  end

  def teardown
    FileUtils.remove_entry(@root) if @root
  end

  def test_dirty_publish_is_rejected_before_launch
    write("lib/fixture.rb", "# staged change\n")
    git("add", "lib/fixture.rb")
    write("bench/untracked.rb", "# untracked input\n")
    write("lib/ignored.rb", "# ignored input\n")
    _, err, status = command("bash", "bench/run.sh", "publish", env: { "QSQL_BENCH_PORT" => "invalid" })
    refute status.success?
    assert_includes err, "benchmark inputs must be clean and tracked"
    assert_includes err, "M  lib/fixture.rb"
    assert_includes err, "?? bench/untracked.rb"
    assert_includes err, "!! lib/ignored.rb"
    refute_includes err, "Benchmark:"
    assert_equal "historical timings\n", File.read(path(RESULT))
  end

  def test_publish_prerequisites_do_not_apply_to_development_reports
    _, err, status = report("snapshot", SNAPSHOT, env: { "QSQL_BENCH_LIB" => "elsewhere" })
    refute status.success?
    assert_includes err, "QSQL_BENCH_LIB"

    File.unlink(path("Gemfile.lock"))
    _, err, status = report("snapshot", SNAPSHOT)
    refute status.success?
    assert_includes err, "Gemfile.lock is missing or unreadable"

    FileUtils.remove_entry(path(".git"))
    _, err, status = report("snapshot", SNAPSHOT)
    refute status.success?
    assert_includes err, "Git checkout with a committed revision"
    out, err, status = report("run", SAMPLE)
    assert status.success?, err
    assert_includes out, "unavailable (no Git checkout with a commit)"
    assert_equal "historical timings\n", File.read(path(RESULT))
  end

  def test_publish_archives_lock_and_samples_and_can_be_rendered_again
    write(RESULT, "edited previous report\n")
    write("README.md", "not a benchmark input\n")
    git("add", "README.md")
    _, err, status = report("snapshot", SNAPSHOT, env: { "ROUNDS" => "11" })
    assert status.success?, err
    markdown, err, status = report("publish", SNAPSHOT, SAMPLE)
    assert status.success?, err

    results = JSON.parse(File.read(path("tmp/bench/results.json")))
    provenance = results.fetch("provenance")
    assert_equal "`#{git('rev-parse', 'HEAD').strip}`", provenance.fetch("revision")
    assert_equal Digest::SHA256.hexdigest(LOCK), provenance.fetch("gemfile_lock_sha256")
    assert_equal "`ROUNDS=11`", provenance.fetch("benchmark_overrides")
    assert_equal [SECTION], results.fetch("sections")
    artifact = provenance.fetch("publication_artifacts").delete_prefix("`").delete_suffix("`")
    assert_match(%r{\Atmp/bench/publication-}, artifact)
    assert_equal LOCK.b, File.binread(path("#{artifact}/Gemfile.lock"))
    assert_equal markdown, File.read(path(RESULT))
    assert_equal markdown, File.read(path("#{artifact}/RESULTS.md"))
    rendered, err, status = report("render", "#{artifact}/results.json")
    assert status.success?, err
    assert_equal markdown, rendered
  end

  def test_publish_rechecks_source_and_lock_before_writing
    _, err, status = report("snapshot", SNAPSHOT)
    assert status.success?, err

    write("lib/fixture.rb", "# modified during run\n")
    assert_publication_fails("benchmark inputs must be clean and tracked")
    git("restore", "lib/fixture.rb")

    write("Gemfile.lock", LOCK + "\r\n")
    assert_publication_fails("Gemfile.lock changed during the run")
    write("Gemfile.lock", LOCK)

    commit
    assert_publication_fails("revision or source fingerprint changed during the run")
  end

  private

  def assert_publication_fails(message)
    _, err, status = report("publish", SNAPSHOT, SAMPLE)
    refute status.success?
    assert_includes err, message
    assert_equal "historical timings\n", File.read(path(RESULT))
    refute File.exist?(path("tmp/bench/results.json"))
  end

  def path(file) = File.join(@root, file)

  def write(file, data)
    FileUtils.mkdir_p(File.dirname(path(file)))
    File.binwrite(path(file), data)
  end

  def commit
    git("-c", "user.name=Benchmark Test", "-c", "user.email=test@example.com", "commit", "-qm", "Fixture", "--allow-empty")
  end

  def git(*args)
    out, err, status = command("git", "-c", "commit.gpgsign=false", *args)
    assert status.success?, err
    out
  end

  def report(*args, env: {}) = command(RbConfig.ruby, "bench/report.rb", *args, env:)

  def command(*args, env: {})
    defaults = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil, "GIT_CONFIG_GLOBAL" => File::NULL,
      "BUNDLE_IGNORE_CONFIG" => "true", "BUNDLE_FROZEN" => "true", "QSQL_BENCH_LIB" => nil }
    Bundler.with_unbundled_env { Open3.capture3(defaults.merge(env), *args, chdir: @root) }
  end
end
