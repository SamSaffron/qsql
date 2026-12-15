# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "tmpdir"

class AffectedTest < QsqlTest
  def affected(source, *args, table: "topics")
    before = Qsql.queries
    Dir.mktmpdir do |dir|
      file = File.join(dir, "queries.rb")
      File.write(file, "module Impact\n  extend Qsql::Queries\n#{source}\nend\n")
      out = StringIO.new
      code = Qsql::CLI.run(["affected", "--table", table, *args, file], out:)
      [code, out.string]
    end
  ensure
    Qsql.replace_queries(before)
    Object.send(:remove_const, :Impact) if Object.const_defined?(:Impact, false)
  end

  def test_resolves_real_relations_before_optimization_and_does_not_execute_writes
    db.catalog('CREATE VIEW impact_view AS SELECT id FROM topics')
    code, out = affected(<<~'RUBY', "--json", table: "qsql_test.topics")
      Hidden = many('SELECT * FROM impact_view WHERE false')
      Decoy = value("SELECT 'topics' AS topics /* FROM topics */")
      DropRows = exec('DELETE FROM topics WHERE id < 0')
      Filter = many('SELECT u.id FROM users u /*join*/')
      Filter.optional(:join, 'JOIN topics t ON t.user_id = u.id AND t.id > :id')
      Shadow = value('WITH topics AS (SELECT 42 AS id) SELECT id FROM topics')
    RUBY
    assert_equal 0, code, out
    data = JSON.parse(out)
    assert_empty data.fetch("errors")
    assert_equal %w[Impact::Hidden Impact::DropRows Impact::Filter[join]], data.fetch("matches").map { |m| m.fetch("name") }
    assert_match(/queries.rb:3$/, data["matches"].first.fetch("location"))
    assert_includes data.fetch("scope"), "runtime"
  ensure
    db.catalog("DROP VIEW IF EXISTS impact_view")
  end

  def test_isolates_failed_statements_and_flags_incomplete_coverage
    code, out = affected(<<~'RUBY', "--max-variants", "1")
      Broken = value('SELECT missing_column FROM topics')
      Utility = exec('SHOW search_path')
      Later = many('SELECT id FROM topics /*filter*/')
      Later.optional(:filter, 'WHERE id = :id')
    RUBY
    assert_equal 1, code
    assert_includes out, "Impact::Broken"
    assert_includes out, "missing_column"
    assert_includes out, "utility statement not analyzed"
    assert_includes out, "incomplete coverage"
    assert_includes out, "Impact::Later[filter]"
  end

  def test_distinguishes_no_matches_from_missing_relation
    code, out = affected("One = value('SELECT 1 AS n')")
    assert_equal 0, code, out
    assert_includes out, "0 matches"
    code, out = affected("One = value('SELECT 1 AS n')", "--json", table: "unknown_table_xyz")
    assert_equal 1, code
    assert_includes JSON.parse(out).fetch("errors").first.fetch("message"), "search_path"
  end

  def test_accepts_quoted_names_and_reports_invalid_input_as_data
    db.catalog('CREATE TABLE "Mixed.Name" (id integer)')
    code, out = affected(%q{Rows = exec('INSERT INTO "Mixed.Name" VALUES (42)')}, table: '"Mixed.Name"')
    assert_equal 0, code, out
    assert_includes out, "Impact::Rows"
    assert_empty db.catalog('SELECT * FROM "Mixed.Name"')
    code, out = affected("One = value('SELECT 1 AS n')", "--json", table: '"unclosed')
    assert_equal 1, code
    refute_empty JSON.parse(out).fetch("errors")
  ensure
    db.catalog('DROP TABLE IF EXISTS "Mixed.Name"')
  end

  def test_requires_a_table_and_rejects_unrelated_options
    [["affected"], ["check", "--table", "topics"], ["affected", "--table", "topics", "--sql-only"]].each do |args|
      out = StringIO.new
      assert_equal 2, Qsql::CLI.run([*args, "missing.rb"], out:), out.string
    end
  end
end
