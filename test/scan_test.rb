# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "tmpdir"
require "qsql/scan"

class ScanTest < Minitest::Test
  def scan(*sources)
    Dir.mktmpdir("scan", Dir.pwd) do |dir|
      files = sources.map.with_index do |source, i|
        path = File.join(dir, "host#{i}.rb")
        File.write(path, source)
        path
      end
      Qsql::Scan.read(files)
    end
  end

  def failure(*sources)
    _, errors = scan(*sources)
    refute_empty errors, sources.inspect
    errors.each do |error|
      assert_instance_of Qsql::Check::Result, error
      assert_equal :fail, error.status
      assert_match %r{\Ascan[^/]+/host\d+\.rb:\d+\z}, error.location
      refute_empty error.message
    end
    errors.first
  end

  def test_names_locations_modes_and_isolation
    before = Qsql.queries
    queries, errors = scan(<<~'RUBY', 'raise "unrelated"; Other.optional(:x, dynamic)')
      raise "never run"
      module ScanAbsent::Reports
        class Host < MissingParent
          include MissingConcern
          module SQL
            extend ::Qsql::Queries
            A = many "SELECT 1"
            B = one('SELECT 2')
            C = column %q[SELECT 3]
            D = tuples("SELECT 4")
            E = value("SELECT 5")
            F = exec "DELETE FROM t"
          end
          def rows(db) = SQL::A.call(db)
        end
      end
    RUBY
    assert_empty errors
    assert_equal %i[many one column tuples value exec], queries.map(&:arity)
    assert_equal ("A".."F").map { |n| "ScanAbsent::Reports::Host::SQL::#{n}" }, queries.map(&:name)
    assert_match %r{/host0.rb:7\z}, queries.first.location
    assert_equal File.expand_path(queries.first.location.delete_suffix(":7")), queries.first.source_path
    refute Object.const_defined?(:ScanAbsent, false)
    assert_equal before, Qsql.queries
  end

  def test_prism_decoding_and_real_variants
    queries, errors = scan(<<~'RUBY')
      module Report::SQL
        extend Qsql::Queries
        Rows = many <<~SQL
          SELECT '\u263a' /*cols*/
          FROM t /*join*/ /*filtered*/
        SQL
        Rows.optional :filtered, "WHERE id = :id"
        Rows.optional :extra, cols: ", n", join: <<~'JOIN'
          JOIN u USING (id)
        JOIN
        Rows.custom_plan
      end
    RUBY
    assert_empty errors
    query = queries.fetch(0)
    assert_equal({ filtered: [:filtered], extra: %i[cols join] }, query.optional_markers)
    assert_equal "Report::SQL::Rows[extra,filtered]", query.variant(:filtered, :extra).label
    assert query.variant(:extra).custom_plan?
    assert_equal "SELECT '☺' , n\nFROM t JOIN u USING (id) WHERE id = :id", query.sql_for(%i[extra filtered])
  end

  def test_rejects_nonliteral_or_unsupported_module_statements
    [
      'Q = many("#{raise}")', 'Q = many(SQL)', 'Q = many("a" + "b")', 'Q = many("x").custom_plan',
      'Q = many("a") {}', 'Q = many("a") if env', 'Q = other.one("x")', 'helper', 'fragment :f, "a"',
      'Rows.index_by(:id)', 'Rows.optional("p", "a")', 'Rows.optional(:p, x: dynamic)', 'Rows.optional(:p, **options)',
      'Rows.optional(:p, x: "a", x: "b")', 'Rows.optional(:p, x: "#{raise}")', 'Rows.custom_plan {}',
      'Rows.custom_plan(1)', 'Other.custom_plan', 'Rows&.custom_plan', 'if flag; Rows.custom_plan; end'
    ].each do |statement|
      err = failure("module SQL\n extend Qsql::Queries\n Rows = many('SELECT 1 /*x*/')\n #{statement}\nend")
      assert_match(/:4\z/, err.location)
    end
  end

  def test_requires_a_direct_unconditional_declaration
    declaration = "module SQL; extend Qsql::Queries; Q = one('x'); end"
    ["if enabled; #{declaration}; end", "configure do; #{declaration}; end", "class Host; #{declaration} if flag; end",
     "module Outer; module A::B; #{declaration}; end; end", "class SQL; extend Qsql::Queries; end",
     "module SQL; extend Qsql::Queries if enabled; end", "module SQL; helper; extend Qsql::Queries; end",
     "module SQL; class << self; include Qsql::Queries; end; end", "module SQL; prepend ::Qsql::Queries; end",
     "module SQL; extend(*[Qsql::Queries]); end", "module SQL; extend Qsql::Queries, Other; end", "SQL.extend(::Qsql::Queries)", "extend Qsql::Queries"].each do |source|
      failure(source)
    end
  end

  def test_visible_shadowing_requires_absolute_extension
    source = "module App; Qsql = Other; module SQL; extend Qsql::Queries; Rows = many('x'); end; end"
    assert_match(/ambiguous/, failure(source).message)
    assert_empty scan(source.sub("extend Qsql", "extend ::Qsql")).last
  end

  def test_reopenings_duplicates_and_external_patches_in_either_order
    declaration = "module App::SQL; extend Qsql::Queries; Rows = one('x'); end"
    ["module App; module SQL; end; end", "::App::SQL::Rows.custom_plan", "module App; SQL::Rows.optional(:p, 'x'); end",
     "module App; self::SQL::Rows.custom_plan; end", "App::SQL.module_eval { Rows.custom_plan }",
     "def (App::SQL::Rows).name = 'other'", "App::SQL::Rows, Other = nil, nil",
     "App::SQL::Rows ||= nil", "App::SQL::Rows = nil", "App::SQL::More = App::SQL.many('x')"].each do |patch|
      failure(declaration, patch)
      failure(patch, declaration)
    end
    _, errors = scan(declaration, declaration)
    assert errors.any? { |e| e.message.include?("duplicate query App::SQL::Rows") }
    assert_match(/duplicate query/, failure("module SQL; extend Qsql::Queries; Q = one('x'); Q = one('y'); end").message)
  end

  def test_syntax_and_definition_errors_are_located
    assert_match(/syntax error/, failure("module Broken").message)
    prefix = "module SQL\n extend Qsql::Queries\n Rows = many('SELECT 1 /*p*/')\n"
    assert_match(/unknown fragment/, failure(prefix + " Rows.optional(:p, '{bad}')\nend").message)
    assert_match(/NUL/, failure(prefix + ' Bad = one("\0"); end').message)
    assert_match(/NUL/, failure(prefix + ' Rows.optional(:p, "\0"); end').message)
    assert_match(/UTF-8/, failure(prefix + ' Rows.optional(:p, "\xff"); end').message)
    err = failure(prefix + " Rows.optional(:p, 'x')\n Rows.optional(:p, 'y')\nend")
    assert_match(/:5\z/, err.location)
    assert_match(/already declared at .*host0.rb:4/, err.message)
  end
end
