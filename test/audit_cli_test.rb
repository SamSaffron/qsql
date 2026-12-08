# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "open3"
require "tmpdir"

class AuditCliTest < QsqlTest
  # A fresh CLI process only sees definitions in its input files.
  def cli(*args, **env)
    defaults = { "QSQL_CHECK_STRICT" => nil, "QSQL_MAX_VARIANTS" => nil }
    stdout, stderr, status = Open3.capture3(defaults.merge(env), RbConfig.ruby, "-Ilib", "exe/qsql", *args)
    assert_empty stderr
    [status.exitstatus, stdout]
  end

  def test_empty_input_and_load_errors_are_not_clean_checks
    Dir.mktmpdir do |dir|
      [[], ["--strict"]].each do |flags|
        code, out = cli("check", "--json", *flags, dir)
        assert_equal flags.empty? ? 0 : 1, code
        assert_equal [flags.empty? ? "warn" : "fail", "empty"], JSON.parse(out).fetch(0).values_at("status", "coverage")
      end
      missing = File.join(dir, "missing.rb")
      code, out = cli("show", "Forum::UserById", "examples/forum.rb", missing)
      assert_equal 1, code
      assert_includes out, missing
      assert_includes out, "LoadError"
    end
  end

  def test_capped_checks_and_direct_show
    Dir.mktmpdir do |dir|
      path = File.join(dir, "catalog.rb")
      File.write(path, <<~'QUERIES')
        module Catalog
          extend Qsql::Queries
          parts = (1..13).map { |i| "p#{i}" }
          Filter = value("SELECT 1 AS id WHERE true " + parts.map { |p| "/*#{p}*/" }.join(" "))
          parts.each { |p| Filter.optional(p.to_sym, "AND :#{p}::int > 0") }
        end
      QUERIES
      code, out = cli("check", "--json", path)
      assert_equal 0, code
      rows = JSON.parse(out)
      assert_equal ["warn", "incomplete"], rows.last.values_at("status", "coverage")
      assert_equal 14, rows.count { |r| r["status"] == "ok" }
      code, out = cli("check", "--json", path, "QSQL_CHECK_STRICT" => "1", "QSQL_MAX_VARIANTS" => "8")
      assert_equal 1, code
      assert_match(/more than 8 combinations/, JSON.parse(out).last.fetch("message"))
      File.open(path, "a") do |file|
        file.puts 'def (Catalog::Filter).combinations(*) = raise("show enumerated variants")'
      end
      code, out = cli("show", "Catalog::Filter[p3,p1]", path)
      assert_equal 0, code, out
      assert_includes out, "Catalog::Filter[p1,p3]"
      assert_includes out, "AND $2::int > 0"
      code, out = cli("show", "Catalog::Filter[other]", path)
      assert_equal 1, code
      assert_includes out, "unknown optional part :other; declared:"
    end
  end

  def test_strict_mode_preserves_seq_scan_warnings
    code, out = cli("check", "--json", "--strict", "--seq-scan-rows", "1", "examples/forum.rb")
    assert_equal 0, code, out
    assert JSON.parse(out).any? { |row| row["status"] == "warn" && !row.key?("coverage") }
  end

  def test_invalid_cap_has_actionable_error
    code, out = cli("check", "examples/forum.rb", "QSQL_MAX_VARIANTS" => "zero")
    assert_equal 2, code
    assert_includes out, "QSQL_MAX_VARIANTS"
  end

  def test_show_plan_displays_actual_variant_and_child
    code, out = cli("show", "Forum::TopicListInCategory", "examples/forum.rb")
    assert_equal 0, code, out
    assert_includes out, "parent: Forum::LatestTopics[in_category]"
    assert_includes out, "association tags: Forum::TagNames"
    assert_includes out, "AND t.category_id = $2"
    assert_includes out, "WHERE tt.topic_id = ANY($1)"
    assert_includes out, "(topic_ids int4[]) ->"
    assert_equal 2, out.scan("Class.new(Qsql::Row)").size
  end

  def test_show_lists_only_the_children_in_the_requested_plan
    Dir.mktmpdir do |dir|
      file = File.join(dir, "family.rb")
      File.write(file, <<~RUBY)
        module Family
          extend Qsql::Queries
          Parents = many("SELECT 1 AS id")
          Children = many("SELECT unnest(:ids::int[]) AS parent_id /*ordered*/")
          Children.optional(:ordered, "ORDER BY parent_id")
          Omitted = many("SELECT missing_column")
          Parents.has_many :children, Children, foreign_key: :parent_id
          Parents.has_many :ordered, Children.variant(:ordered), foreign_key: :parent_id
          Parents.has_many :unloaded, Omitted, foreign_key: :parent_id
          Listed = Parents.with(:children, :ordered)
        end
      RUBY
      code, out = cli("show", "Family::Listed", file)
      assert_equal 0, code, out
      assert_includes out, "association children: Family::Children"
      assert_includes out, "association ordered: Family::Children[ordered]"
      assert_includes out, "ORDER BY parent_id"
      refute_includes out, "Family::Omitted"
    end
  end

  def test_named_variant_and_plan_aliases_in_another_namespace
    Dir.mktmpdir do |dir|
      file = File.join(dir, "aliases.rb")
      File.write(file, <<~RUBY)
        module Reports
          ByAuthor = Forum::LatestTopics.variant(:by_author)
          Tagged = ByAuthor.with(:tags)
        end
      RUBY
      code, out = cli("show", "Reports::ByAuthor", "examples/forum.rb", file)
      assert_equal 0, code, out
      assert_includes out, "Forum::LatestTopics[by_author]"
      assert_includes out, "AND t.user_id = $2"
      code, out = cli("show", "Reports::Tagged", "examples/forum.rb", file)
      assert_equal 0, code, out
      assert_includes out, "parent: Forum::LatestTopics[by_author]"
      assert_includes out, "association tags: Forum::TagNames"
    end
  end

  def test_show_never_triggers_autoload_of_requested_name
    Forum.autoload(:AuditDeferred, "not_loaded_for_audit_cli_test")
    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "Forum::AuditDeferred", out)
    assert_includes out.string, "no query or plan named Forum::AuditDeferred"
    assert Forum.autoload?(:AuditDeferred)
  ensure
    Forum.send(:remove_const, :AuditDeferred)
  end

  def test_parse_failure_includes_final_sql
    q = queries { const_set(:Broken, value("SELECT missing_column WHERE :id::int > 0")) }
    result = JSON.parse(Qsql::Check.json(Qsql::Check.run(db, [q::Broken]))).first
    assert_equal "fail", result.fetch("status")
    assert_includes result.fetch("sql"), "WHERE $1::int > 0"
  end
end
