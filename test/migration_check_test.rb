# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "tmpdir"

class MigrationCheckTest < QsqlTest
  def inspect_file(source, *options, status: 0)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "legacy.rb")
      File.write(path, source)
      out = StringIO.new
      assert_equal status, Qsql::CLI.run(["migrate", "check", "--json", *options, path], out:), out.string
      JSON.parse(out.string)
    end
  end

  def test_plans_candidates_without_loading_ruby_registering_queries_or_executing_writes
    before = Qsql.queries
    report = inspect_file(<<~'RUBY')
      raise 'never load application files'
      DB.query_single('SELECT id FROM topics WHERE id IN (:ids)', ids: [1, 2])
      DB.exec('DELETE FROM topics WHERE id = 1000000')
      DB.exec('INSERT INTO tags (id, name) VALUES (-9001, :name)', name: 'side effect')
      DB.query_array('SELECT :n::int AS n, :label::text AS label')
      DB.query_hash('SELECT id, title FROM topics WHERE id = :id')
      DB.query('SELECT 42 AS answer')
      DB.query(dynamic_sql)
      DB.exec('CREATE TEMP TABLE tmp (id int)')
      DB.build('SELECT * FROM topics')
    RUBY
    assert_equal before, Qsql.queries
    assert_empty db.catalog("SELECT id FROM tags WHERE id = -9001")
    assert_empty report.fetch("errors")
    assert_equal 6, report.fetch("checks").size
    assert_equal %w[column exec exec tuples many many], report["checks"].map { |row| row.fetch("arity") }
    assert_equal %w[ok], report["checks"].map { |row| row.fetch("status") }.uniq
    first = report["checks"].first
    assert_match(/legacy\.rb:2$/, first.fetch("location"))
    assert_equal [{ "name" => "ids", "type" => "int4" }], first.fetch("params")
    assert_equal %w[in_list_bind], first.fetch("warnings").map { |w| w.fetch("code") }
    refute first.key?("sql")
    assert_equal "INSERT", report["checks"][2].fetch("writes")
    assert_equal 2, report.fetch("skipped").size
  end

  def test_array_constructor_can_plan_as_a_scalar_despite_a_list_argument
    report = inspect_file(<<~'RUBY')
      DB.query_single('SELECT unnest(ARRAY[:ids]::bigint[])', ids: [1, 2])
    RUBY
    check = report.fetch("checks").first
    assert_equal "ok", check.fetch("status")
    assert_equal [{ "name" => "ids", "type" => "int8" }], check.fetch("params")
    assert_equal %w[array_constructor_bind], check.fetch("warnings").map { |w| w.fetch("code") }
  end

  def test_quoted_minisql_parameter_can_plan_as_constant_text
    report = inspect_file(<<~'RUBY')
      DB.query_single("SELECT ':days days' AS label", days: 3)
    RUBY
    check = report.fetch("checks").first
    assert_equal "ok", check.fetch("status")
    assert_empty check.fetch("params")
    assert_equal %w[quoted_bind], check.fetch("warnings").map { |w| w.fetch("code") }
  end

  def test_reports_arity_type_and_syntax_failures_without_stopping_at_the_first_error
    report = inspect_file(<<~'RUBY', status: 1)
      DB.query_single('SELECT id, title FROM topics')
      DB.exec('UPDATE topics SET title = :title RETURNING id')
      DB.query('SELECT missing_column FROM topics')
      DB.query('SELECT id FROM topics WHERE id = $1')
      DB.query('SELECT id FROM topics')
    RUBY
    assert_equal %w[fail fail fail fail ok], report.fetch("checks").map { |row| row.fetch("status") }
    assert_includes report["checks"][0]["message"], "one column"
    assert_includes report["checks"][1]["message"], "RETURNING"
    assert_equal "42703", report["checks"][2]["sqlstate"]
    assert_includes report["checks"][3]["message"], "named binds"
  end

  def test_checks_literal_calls_inside_parameterized_blocks_loops_and_defaults
    report = inspect_file(<<~'RUBY')
      def run(ids, limit = DB.query_single('SELECT count(*) FROM topics').first)
        sql = 'SELECT id FROM topics'
        ids.each do |id|
          DB.prepared.query('SELECT id FROM topics WHERE id = :id', id: id)
          sql = 'SELECT id FROM users'
        end
        for id in ids
          DB.query_single('SELECT id FROM topics WHERE id = :id', id: id)
        end
        DB.query(sql)
      end
    RUBY
    assert_equal [1, 4, 8], report.fetch("checks").map { |row| row.fetch("line") }
    assert_equal "DB.prepared.query", report["checks"][1].fetch("call")
    assert_equal [10], report.fetch("skipped").map { |row| row.fetch("line") }
  end

  def test_skips_shadowed_block_parameters_and_keeps_the_outer_literal
    report = inspect_file(<<~'RUBY')
      def batch(queries)
        sql = 'SELECT :id::int AS id'
        queries.each { |sql| DB.query(sql) }
        DB.query(sql)
      rescue PG::Error
        retry
      end
    RUBY
    assert_equal [3], report.fetch("skipped").map { |row| row.fetch("line") }
    assert_equal [4], report.fetch("checks").map { |row| row.fetch("line") }
    warnings = report["checks"].first.fetch("warnings")
    assert_equal %w[missing_binds pg_rescue], warnings.map { |w| w.fetch("code") }
    assert_includes warnings.last["message"], "retries with retry"
    refute_includes warnings.last["message"], "rescue ActiveRecord::StatementInvalid"
  end

  def test_connection_errors_and_invalid_options
    report = inspect_file("DB.query('SELECT id FROM topics')", "--database", "invalid_connection_option=secret", status: 1)
    assert_empty report.fetch("checks")
    assert_includes report.fetch("errors").first.fetch("message"), "could not connect"
    refute_includes report.inspect, "secret"
    out = StringIO.new
    assert_equal 2, Qsql::CLI.run(%w[migrate check --scan missing.rb], out:)
    assert_includes out.string, "--scan"
  end

  def test_text_shows_named_and_typed_binds_warnings_and_skips
    Dir.mktmpdir do |dir|
      path = File.join(dir, "counts.rb")
      File.write(path, <<~'RUBY')
        module Batch
          IDS = 'SELECT id FROM topics WHERE id IN (:ids)'
          def run(ids)
            DB.query_single(IDS, ids:)
            DB.exec(sql_from_elsewhere)
          end
        end
      RUBY
      out = StringIO.new
      assert_equal 0, Qsql::CLI.run(["migrate", "check", path], out:), out.string
      assert_includes out.string, "counts.rb:4  DB.query_single -> column(:ids int4)"
      assert_includes out.string, "in_list_bind"
      assert_includes out.string, "1 checked, 0 failed, 1 skipped"
    end
  end

  def test_unknown_shapes_multiple_statements_and_parse_errors_do_not_connect
    offline = ["--database", "invalid_connection_option=1"]
    report = inspect_file(<<~'RUBY', *offline, status: 1)
      DB.exec('SET search_path = public')
      DB.query('SELECT 1; DELETE FROM topics')
      DB.query("SELECT #{danger}")
    RUBY
    assert_empty report.fetch("checks")
    assert_equal 3, report.fetch("skipped").size
    refute_empty report.fetch("errors")
    broken = inspect_file("DB.query('SELECT 1')\ninvalid (", *offline, status: 1)
    assert_empty broken.fetch("checks")
    refute_empty broken.fetch("errors")
  end
end
