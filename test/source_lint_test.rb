# frozen_string_literal: true

require "minitest/autorun"
require "qsql/source_lint"
require "tmpdir"

class SourceLintTest < Minitest::Test
  def lint(source)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "queries.rb")
      File.write(path, source)
      Qsql::SourceLint.check(path)
    end
  end

  def test_reports_the_interpolation_locations_at_query_declarations
    results = lint(<<~'RUBY')
      module LintExample
        self.extend(::Qsql::Queries)
        fragment :columns, "#{column_list}"
        Plain = self.one("SELECT #{value}")
        Listed = many(<<~SQL).custom_plan
          SELECT id
          FROM #{table}
          /*filter*/
        SQL
        Listed.optional(:choose, ("WHERE id = " "#{id}"))
        [1].each do |part|
          Listed.optional(:filter, { filter: "WHERE id = #{part}" })
        end
        Inline = many("SELECT 1 /*where*/").optional(:pick, where: "WHERE id = #{id}", extra: "AND id = :id")
        WithGlobal = exec("SELECT #$id")
      end
    RUBY
    sites = results.map { |result| [result.location.split(":").last.to_i, result.message[/qsql (\w+) SQL/, 1]] }
    assert_equal [[3, "fragment"], [4, "one"], [7, "many"], [10, "optional"], [12, "optional"], [14, "optional"], [15, "exec"]], sites
    assert results.all? { |result| result.status == :fail }
  end

  def test_ignores_static_sql_and_unrelated_ruby_dsls
    assert_empty lint(<<~'RUBY')
      module OtherDSL
        extend Unrelated::Queries
        List = many("SELECT #{param}")
        fragment :extra, "#{param}"
        List.optional(:name, "#{param}")
      end
      class RealQueries
        BeforeExtend = one("#{param}")
        extend Qsql::Queries
        SQL = "SELECT :id::int AS id"
        Bound = one(SQL)
        Static = many("SELECT :id::int AS id /*filter*/")
        Static.optional(:filter, filter: "WHERE :id = :other")
        fragment :escaped, "'\#{literal}'"
        SingleQuoted = value(<<~'SQL')
          SELECT '#{literal}'
        SQL
        Adjacent = value("SELECT " ':id::int')
        Computed = value(sql_from_helper("SELECT #{part}"))
        Other = OtherDSL.many("SELECT #{part}")
        Other.optional(:named, "#{part}")
        Builder.configure do
          fragment :name, "#{part}"
          value("#{part}")
        end
        module Nested
          value("#{part}")
        end
      end
    RUBY
  end
end
