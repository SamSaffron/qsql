# frozen_string_literal: true

require "minitest/autorun"
require "qsql/source_lint"
require "tmpdir"

class SourceLintTest < Minitest::Test
  def lint(source, static_sql: false)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "queries.rb")
      File.write(path, source)
      Qsql::SourceLint.check(path, static_sql:)
    end
  end

  def lint_files(files, static_sql: false)
    Dir.mktmpdir do |dir|
      paths = files.map do |name, source|
        path = File.join(dir, name)
        File.write(path, source)
        path
      end
      Qsql::SourceLint.check_files(paths, static_sql:)
    end
  end

  def finding_tuples(results)
    results.map do |result|
      [
        result.location.split(":").last.to_i,
        result.message[/\A([^;]+) in qsql (\w+)/, 1],
        result.message[/in qsql (\w+)/, 1]
      ]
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
        StaticConcat = many("SELECT 1 " + "AS id")
        ConstConcat = many(SQL + SQL)
        StaticSquish = many(<<~SQL.squish)
          SELECT :id::int AS id
        SQL
        StaticFormat = many(format("SELECT 1"))
      end
    RUBY
  end

  def test_reports_dynamic_string_construction_explicit_receivers_and_reopened_modules
    results = lint(<<~'RUBY')
      module DynamicQueries
        extend Qsql::Queries
        A = many("SELECT * FROM users WHERE id = " + uid)
        B = many("SELECT * FROM users WHERE id = %s" % uid)
        C = many(format("SELECT * FROM %s", tbl))
        D = many(Kernel.sprintf("SELECT * FROM %s", tbl))
        E = many("SELECT * FROM " << tbl)
        F = many("SELECT * FROM ".concat(tbl))
        G = DynamicQueries.many("SELECT * FROM #{tbl}")
        H = many("SELECT #{x} " + "AS id")
        Base = many("SELECT 1 /*f*/")
        (1..2).each do |n|
          DynamicQueries.const_set("N#{n}", DynamicQueries.one("SELECT #{n}"))
        end
        Squished = many(<<~SQL.squish)
          SELECT * FROM users WHERE id = #{uid}
        SQL
        Frozen = one("SELECT #{uid}".freeze)
        Chained = many(("SELECT * FROM " + tbl).strip)
      end
      DynamicQueries::Base.optional(:f, "WHERE id = #{uid}")
      module DynamicQueries
        Reopened = many("SELECT * FROM #{tbl}")
      end
      module ExternalExtend; end
      ExternalExtend.extend(Qsql::Queries)
      ExternalExtend.value("SELECT #{x}")
    RUBY
    sites = results.map do |result|
      [result.location.split(":").last.to_i, result.message[/\A([^;]+) in qsql (\w+) SQL/, 1], result.message[/qsql (\w+) SQL/, 1]]
    end
    assert_equal [
      [3, "Dynamic string construction", "many"],
      [4, "Dynamic string construction", "many"],
      [5, "Dynamic string construction", "many"],
      [6, "Dynamic string construction", "many"],
      [7, "Dynamic string construction", "many"],
      [8, "Dynamic string construction", "many"],
      [9, "Ruby interpolation", "many"],
      [10, "Ruby interpolation", "many"],
      [13, "Ruby interpolation", "one"],
      [16, "Ruby interpolation", "many"],
      [18, "Ruby interpolation", "one"],
      [19, "Dynamic string construction", "many"],
      [21, "Ruby interpolation", "optional"],
      [23, "Ruby interpolation", "many"],
      [27, "Ruby interpolation", "value"]
    ], sites
    assert results.all? { |result| result.status == :fail }
  end

  def test_static_sql_accepts_literal_parts_and_ignores_unrelated_dsls
    assert_empty lint(<<~'RUBY', static_sql: true)
      module OtherDSL
        extend Unrelated::Queries
        List = many(SQL)
      end
      module StaticQueries
        extend Qsql::Queries
        fragment :cols, "id, " + "title"
        List = many(<<~SQL)
          SELECT {cols} FROM items WHERE active /*filter*/ /*sort*/
        SQL
        List.optional(:single, filter: "AND " 'visible')
        List.optional(:multi, filter: "AND id = :id", sort: "ORDER BY id")
      end
    RUBY
  end

  def test_static_sql_rejects_indirect_arguments_only_at_recognized_declarations
    source = <<~'RUBY'
      module Queries
        extend Qsql::Queries
        SQL = "SELECT 1"
        text = "SELECT 2"
        A = one(SQL)
        B = many(text)
        C = value(build_sql)
        D = many(*args)
        fragment :f, helper(:private_term)
        fragment(*args)
        Base = many("SELECT 1 /*a*/ /*b*/")
        Base.optional(:h, patches)
        Base.optional(:kw, a: "ORDER BY id", b: text)
        Base.optional(:splat, **patches)
        Base.optional(*args)
        Frozen = value("SELECT 3".freeze)
      end
    RUBY
    assert_empty lint(source)
    results = lint(source, static_sql: true)
    assert_equal [5, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16], results.map { |r| r.location.split(":").last.to_i }
    assert results.all? { |r| r.status == :fail && r.sql.nil? && !r.message.include?("private_term") }
    assert_includes results.first.message, "--static-sql rejects constants"
    assert_includes results.first.message, "named binds"
    assert_includes results.first.message, "fragments"
    assert_includes results.first.message, ".variant(...)"
  end

  def test_lints_method_bodies_without_false_positives_on_unrelated_instance_methods
    results = lint(<<~'RUBY')
      module MethodQueries
        def self.before_extend(col)
          many("SELECT #{col}")
        end

        extend Qsql::Queries

        def self.after_extend(col)
          one(["SELECT ", col].join)
          Base.optional(:f, "AND #{col} = 1")
        end

        class << self
          def singleton_builder(col)
            value("SELECT #{col}")
          end
        end

        Base = many("SELECT 1 /*f*/")
        Base.row do
          def unread?
            value("row helper #{id}")
          end
        end
      end

      def MethodQueries.external_singleton(col)
        exec("DELETE FROM #{col}")
      end

      class << MethodQueries
        def external_sclass(col)
          column("SELECT #{col}")
        end
      end

      module SingletonInclude
        class << self
          include Qsql::Queries
          def build(col)
            tuples("SELECT #{col}")
          end
        end
        After = one("SELECT #{col}")
      end

      module ModuleFunctionQueries
        extend Qsql::Queries
        module_function
        def via_mode(col)
          many("SELECT #{col}")
        end
        private
        def also_flagged_by_module_flag(col)
          value("flagged #{col}")
        end
        def named_mf(col)
          one("SELECT #{col}")
        end
        module_function :named_mf
        module_function def inline_mf(col)
          value("SELECT #{col}")
        end
      end

      module PlainModuleInstanceMethods
        extend Qsql::Queries
        def unrelated_helper(col)
          value("unrelated #{col}")
        end
      end

      module ExtendSelfQueries
        extend Qsql::Queries
        extend self
        def build(col)
          fragment :cols, "#{col}"
        end
      end

      module IncludedQueries
        include Qsql::Queries
        def build(col)
          many("SELECT #{col}")
        end
      end

      class Repo
        extend Qsql::Queries
        def instance_only(cmd)
          exec("sh -c #{cmd}")
          value("label #{cmd}")
          MethodQueries.one("SELECT #{cmd}")
          MethodQueries::Base.optional(:f, "AND #{cmd}")
        end
        def self.seed(pg, schema)
          pg.exec("CREATE SCHEMA #{schema}")
        end
      end

      module OtherDSL
        extend Unrelated::Queries
        def self.build(col)
          many("SELECT #{col}")
        end
      end

      def top_level_helper(col)
        MethodQueries.many("SELECT #{col}")
      end
    RUBY

    assert_equal [
      [3, "Ruby interpolation", "many"],
      [9, "Dynamic string construction", "one"],
      [10, "Ruby interpolation", "optional"],
      [15, "Ruby interpolation", "value"],
      [28, "Ruby interpolation", "exec"],
      [33, "Ruby interpolation", "column"],
      [41, "Ruby interpolation", "tuples"],
      [44, "Ruby interpolation", "one"],
      [51, "Ruby interpolation", "many"],
      [55, "Ruby interpolation", "value"],
      [58, "Ruby interpolation", "one"],
      [62, "Ruby interpolation", "value"],
      [77, "Ruby interpolation", "fragment"],
      [84, "Ruby interpolation", "many"],
      [93, "Ruby interpolation", "one"],
      [94, "Ruby interpolation", "optional"],
      [109, "Ruby interpolation", "many"]
    ], finding_tuples(results)

    static_results = lint(<<~'RUBY', static_sql: true)
      module StaticMethod
        extend Qsql::Queries
        def self.build(sql)
          many(sql)
        end
      end
    RUBY
    assert_equal [[4, "Non-literal SQL", "many"]], finding_tuples(static_results)
  end

  def test_reports_join_format_percent_concat_mutation_substitution_and_branches
    results = lint(<<~'RUBY')
      module Builders
        extend Qsql::Queries
        TEMPLATE = "SELECT * FROM %s"
        Base = many("SELECT 1 /*f*/")

        A = many(["SELECT ", col].join)
        B = many(["SELECT ", col].join(" "))
        C = many(["SELECT ", "#{col}"].join)
        D = many(["SELECT", "1"].join(sep))
        E = many([*clauses].join(" "))
        F = many(clauses.join(" "))
        G = many(clauses.join)
        H = many(["SELECT 1", (cond ? "WHERE x = 1" : nil)].compact.join(" "))
        I = many(["SELECT", col] * " ")
        J = many(%W[SELECT #{col}].join(" "))
        K = many(TEMPLATE % col)
        L = many(sql % { id: col })
        M = many(format(sql))
        N = many(format(TEMPLATE, col))
        O = many(format(*args))
        P = many(format("SELECT * FROM %{t}", t: col))
        Q = many(TEMPLATE + col)
        R = many(base + extra)
        S = many(format("SELECT 1") + col)
        T = many(sql << extra)
        U = many(sql.concat(extra))
        V = many(sql.prepend(cte))
        W = many("SELECT 1".prepend(cte))
        X = many("SELECT * FROM __T__".gsub("__T__", tbl))
        Y = many("SELECT ?".sub("?", tbl))
        Z = many("SELECT __T__".gsub(/__T__/) { tbl })
        AA = many(cond ? "SELECT #{col}" : "SELECT 1")
        AB = many(case mode; when :a then ["SELECT", col].join(" "); else "SELECT 1"; end)
        AC = many(String.new("SELECT #{col}"))
        AD = many(String(["SELECT ", col].join))
        AE = many(*["SELECT #{col}"])
        fragment :cols, ["id", col].join(", ")
        Base.optional(:f, ["AND ", col].join)
        Base.optional(:g, filter: TEMPLATE % col)
        Base.optional(:h, **{ filter: "AND #{col}" })
      end
    RUBY

    assert_equal [
      [6, "Dynamic string construction", "many"],
      [7, "Dynamic string construction", "many"],
      [8, "Ruby interpolation", "many"],
      [9, "Dynamic string construction", "many"],
      [10, "Dynamic string construction", "many"],
      [11, "Dynamic string construction", "many"],
      [12, "Dynamic string construction", "many"],
      [13, "Dynamic string construction", "many"],
      [14, "Dynamic string construction", "many"],
      [15, "Ruby interpolation", "many"],
      [16, "Dynamic string construction", "many"],
      [17, "Dynamic string construction", "many"],
      [18, "Dynamic string construction", "many"],
      [19, "Dynamic string construction", "many"],
      [20, "Dynamic string construction", "many"],
      [21, "Dynamic string construction", "many"],
      [22, "Dynamic string construction", "many"],
      [23, "Dynamic string construction", "many"],
      [24, "Dynamic string construction", "many"],
      [25, "Dynamic string construction", "many"],
      [26, "Dynamic string construction", "many"],
      [27, "Dynamic string construction", "many"],
      [28, "Dynamic string construction", "many"],
      [29, "Dynamic string construction", "many"],
      [30, "Dynamic string construction", "many"],
      [31, "Dynamic string construction", "many"],
      [32, "Ruby interpolation", "many"],
      [33, "Dynamic string construction", "many"],
      [34, "Ruby interpolation", "many"],
      [35, "Dynamic string construction", "many"],
      [36, "Ruby interpolation", "many"],
      [37, "Dynamic string construction", "fragment"],
      [38, "Dynamic string construction", "optional"],
      [39, "Dynamic string construction", "optional"],
      [40, "Ruby interpolation", "optional"]
    ], finding_tuples(results)
  end

  def test_literal_only_joins_and_whitespace_cleanup_do_not_false_positive_under_plain_lint
    source = <<~'RUBY'
      module LiteralOnly
        extend Qsql::Queries
        BASE_SQL = "SELECT id FROM topics"
        A = many(["SELECT 1", "AS id"].join(" "))
        B = many(["SELECT 1", "AS id"].join)
        C = many(%w[SELECT 1].join(" "))
        D = many(["SELECT 1", "AS id"] * " ")
        E = many(<<~SQL.gsub(/\s+/, " "))
          SELECT :id::int AS id
        SQL
        F = many(cond ? "SELECT 1" : "SELECT 2")
        G = many(BASE_SQL + " WHERE active")
        H = many(<<~SQL.squish + " ORDER BY id")
          SELECT id FROM topics
        SQL
        I = many([BASE_SQL, <<~SQL.squish, (cond ? "ORDER BY id" : "ORDER BY name")].join(" "))
          WHERE active
        SQL
        J = many("SELECT 1 " << "AS id")
        K = many(+"SELECT 1 " << "AS id")
        L = many("SELECT 1 ".concat("AS id"))
        M = many((cond ? "SELECT 1" : "SELECT 2") + " ORDER BY id")
        N = many((case mode; in :a then "SELECT 1"; in :b then "SELECT 2"; end) + " ORDER BY id")
        O = many((begin; "SELECT 1"; rescue; "SELECT 2"; end) + " ORDER BY id")
        P = many(format(BASE_SQL))
        Q = many(format("SELECT %s", "1"))
        R = many("SELECT %s" % "1")
        S = many("SELECT %{a}" % { a: "1" })
        T = many(<<~SQL.gsub(/\s+/, " ") + " ORDER BY id")
          SELECT id FROM topics
        SQL
        U = many(String.new("SELECT 1", capacity: 32) << " AS id")
      end
    RUBY
    assert_empty lint(source)
    assert_equal [4, 5, 6, 7, 8, 11, 12, 13, 16, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 32],
                 lint(source, static_sql: true).map { |r| r.location.split(":").last.to_i }
  end

  def test_reports_logical_branches_begin_rescue_splats_case_in_and_string_new_kwargs
    results = lint(<<~'RUBY')
      module EdgeCases
        extend Qsql::Queries
        Base = many("SELECT 1 /*f*/")
        A = many(override || "SELECT #{col}")
        B = many(flag && "SELECT #{col}")
        C = many((override || "SELECT 1") + " ORDER BY id")
        fragment(*[:cols, "SELECT #{col}"])
        fragment(*[:cols, ["id", col].join(", ")])
        Base.optional(*[:f, "AND #{col}"])
        Base.optional(*[:f, { f: "AND #{col}" }])
        D = many(begin; "SELECT 1"; rescue; "SELECT #{col}"; end)
        E = many(begin; "SELECT 1"; rescue Foo; "SELECT 2"; rescue Bar; ["SELECT ", col].join; end)
        F = many(begin; check!; rescue; "SELECT 1"; else "SELECT #{col}"; end)
        G = many(("SELECT 1" rescue "SELECT #{col}"))
        H = many((begin; "SELECT 1"; rescue; end) + " ORDER BY id")
        I = many(String.new("SELECT #{x}", capacity: 1))
        J = many(::String.new("SELECT " + x, capacity: 1))
        K = many(unless cond; "SELECT #{col}"; else "SELECT 1"; end)
        L = many((unless cond; "SELECT 1"; end) + " ORDER BY id")
        M = many(case mode; in :a then "SELECT #{col}"; in :b then "SELECT 1"; end)
        N = many("SELECT 1".gsub(/#{pat}/, "2"))
        O = many("SELECT 1".gsub(/1/) { "#{x}" })
      end
    RUBY
    assert_equal [
      [4, "Ruby interpolation", "many"],
      [5, "Ruby interpolation", "many"],
      [6, "Dynamic string construction", "many"],
      [7, "Ruby interpolation", "fragment"],
      [8, "Dynamic string construction", "fragment"],
      [9, "Ruby interpolation", "optional"],
      [10, "Ruby interpolation", "optional"],
      [11, "Ruby interpolation", "many"],
      [12, "Dynamic string construction", "many"],
      [13, "Ruby interpolation", "many"],
      [14, "Ruby interpolation", "many"],
      [15, "Dynamic string construction", "many"],
      [16, "Ruby interpolation", "many"],
      [17, "Dynamic string construction", "many"],
      [18, "Ruby interpolation", "many"],
      [19, "Dynamic string construction", "many"],
      [20, "Ruby interpolation", "many"],
      [21, "Ruby interpolation", "many"],
      [22, "Ruby interpolation", "many"]
    ], finding_tuples(results)
  end

  def test_reports_syntax_errors_and_missing_or_unreadable_inputs_as_failures
    Dir.mktmpdir do |dir|
      syntax_err = File.join(dir, "broken.rb")
      File.write(syntax_err, "module Broken\n  def oops\n    )\n  end\nend\n")
      missing = File.join(dir, "missing.rb")
      bad_sql = File.join(dir, "bad.rb")
      File.write(bad_sql, "module Bad; extend Qsql::Queries; Q = one(\"SELECT \#{x}\"); end\n")

      results = Qsql::SourceLint.check_files([syntax_err, missing, bad_sql])
      assert_equal 3, results.size
      assert results.all? { |r| r.status == :fail && r.name == "source lint" }
      assert_includes results[0].message, "Ruby syntax error"
      assert_equal "#{syntax_err}:3", results[0].location
      assert_includes results[1].message, "Errno::ENOENT"
      assert_equal missing, results[1].location
      assert_includes results[2].message, "Ruby interpolation"
      assert_equal "#{bad_sql}:1", results[2].location

      if Process.euid != 0
        unreadable = File.join(dir, "unreadable.rb")
        File.write(unreadable, "module Secret; end\n")
        File.chmod(0o000, unreadable)
        begin
          res = Qsql::SourceLint.check(unreadable)
          assert_equal 1, res.size
          assert_equal :fail, res.first.status
          assert_includes res.first.message, "Errno::EACCES"
        ensure
          File.chmod(0o600, unreadable)
        end
      end

      if File.respond_to?(:mkfifo)
        fifo = File.join(dir, "pipe.rb")
        File.mkfifo(fifo)
        res = Qsql::SourceLint.check(fifo)
        assert_equal 1, res.size
        assert_equal :fail, res.first.status
        assert_includes res.first.message, "non-regular file"
      end
    end
  end

  def test_tracks_extend_and_query_constants_across_files_checked_together
    base = <<~'RUBY'
      module Cross
        extend Qsql::Queries
        Base = many("SELECT 1 /*f*/")
      end
      module External; end
      External.extend(Qsql::Queries)
    RUBY
    reopen = <<~'RUBY'
      module Cross
        Extra = many("SELECT #{col}")
        Joined = value(["SELECT ", col].join)
        Base.optional(:f, "AND #{col}")
        def self.make(col)
          one("SELECT #{col}")
        end
      end
    RUBY
    caller_file = <<~'RUBY'
      Cross.exec("DELETE FROM #{tbl}")
      Cross::Base.optional(:f, format("AND %s = 1", col))
      External.value(["SELECT ", col].join)
      def cross_helper(col)
        Cross.many(["SELECT ", col].join)
      end
    RUBY

    expected_reopen = [
      [2, "Ruby interpolation", "many"],
      [3, "Dynamic string construction", "value"],
      [4, "Ruby interpolation", "optional"],
      [6, "Ruby interpolation", "one"]
    ]
    expected_caller = [
      [1, "Ruby interpolation", "exec"],
      [2, "Dynamic string construction", "optional"],
      [3, "Dynamic string construction", "value"],
      [5, "Dynamic string construction", "many"]
    ]

    forward = lint_files({ "base.rb" => base, "reopen.rb" => reopen, "caller.rb" => caller_file })
    assert_equal expected_reopen + expected_caller, finding_tuples(forward)

    # Order-independent across files checked together.
    reverse = lint_files({ "caller.rb" => caller_file, "reopen.rb" => reopen, "base.rb" => base })
    assert_equal expected_caller + expected_reopen, finding_tuples(reverse)

    # Passing the same file twice does not violate same-file pre-extend ordering.
    Dir.mktmpdir do |dir|
      path = File.join(dir, "pre_extend.rb")
      File.write(path, <<~'RUBY')
        class PreExtend
          Before = one("#{param}")
          extend Qsql::Queries
          After = one("SELECT 1")
        end
      RUBY
      assert_empty Qsql::SourceLint.check_files([path, path])
    end
  end

  def test_subquery_registrations_accept_static_imports_and_report_dynamic_ones
    assert_empty lint(<<~'RUBY', static_sql: true)
      module Imports
        extend Qsql::Queries
        Visible = column("SELECT id FROM tags WHERE viewer = :viewer /*extra*/")
        Visible.optional :extra, "AND extra = :val"
        subquery :visible_ids, Visible
        subquery :second, Visible.variant(:extra), binds: { viewer: :owner }
        subquery(:unread, ::Feed::Unread.variant, binds: {})
        subquery "third", (self::Visible)
        Search = many("SELECT id FROM tags WHERE id IN ({visible_ids}) AND id IN ({second})")
      end
      module Unrelated
        extend Other::Queries
        subquery :x, helper
      end
      subquery :y, helper
    RUBY

    source = <<~'RUBY'
      module Imports
        extend Qsql::Queries
        Visible = column("SELECT 1 AS id /*extra*/")
        subquery :a, source_for(:a)
        subquery :b, Visible.variant(*parts)
        subquery :c, Visible.variant(part)
        subquery :d, Visible, binds: renames
        subquery :e, Visible, binds: { viewer: owner }
        subquery name, Visible
        subquery(*args)
        subquery :f, Visible, **opts
        subquery :g, Visible.send(:variant, :extra)
        subquery :h, "SELECT 1"
        subquery :i, Visible, binds: { "viewer" => :owner }
        subquery :j, foo::Visible
        subquery :k, Visible.variant(:extra).with(:tags)
        subquery :l, Visible, :extra
        def self.late(query) = subquery(:m, query)
      end
      Imports.subquery :n, helper
    RUBY
    assert_empty lint(source)
    results = lint(source, static_sql: true)
    assert_equal [*4..18, 20].map { |line| [line, "Non-literal import", "subquery"] }, finding_tuples(results)
    assert_includes results.first.message, "--static-sql accepts only a literal name, a query constant"

    results = lint(<<~'RUBY', static_sql: true)
      module Imports
        extend Qsql::Queries
        subquery :a, "SELECT #{x}"
        subquery :b, "SELECT " + x
        subquery :"c_#{x}", Visible
        subquery :d, Visible, binds: { viewer: :"o_#{x}" }
      end
    RUBY
    assert_equal [[3, "Ruby interpolation", "subquery"], [4, "Dynamic string construction", "subquery"],
                  [5, "Ruby interpolation", "subquery"], [6, "Ruby interpolation", "subquery"]], finding_tuples(results)
  end

  def test_repo_examples_fixtures_and_lib_lint_cleanly
    files = Dir["examples/**/*.rb", "test/fixtures/**/*.rb", "lib/**/*.rb"].select { |f| File.file?(f) }.sort
    refute_empty files
    assert_empty Qsql::SourceLint.check_files(files, static_sql: false)
    assert_empty Qsql::SourceLint.check_files(files, static_sql: true)
  end
end
