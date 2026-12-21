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

  def test_allows_same_file_same_scope_unconditional_module_reopening
    queries, errors = scan(<<~'RUBY')
      raise "never load model"
      class PostTiming
        module SQL
          extend ::Qsql::Queries
          fragment :live, "deleted_at IS NULL"
        end

        def first_read(db) = SQL::First.call(db)

        module SQL
          First = many("SELECT id FROM posts WHERE {live} /*mine*/")
          First.optional :mine, "AND user_id = :uid"
        end

        def second_read(db) = SQL::Second.call(db)

        module SQL
          extend ::Qsql::Queries
          Second = one("SELECT id FROM posts WHERE {live} AND id = :id").custom_plan
          First.custom_plan :mine
          Second.row do
            def present? = true
          end
        end
      end
    RUBY
    assert_empty errors
    first, second = queries
    assert_equal %w[PostTiming::SQL::First PostTiming::SQL::Second], queries.map(&:name)
    assert_equal "SELECT id FROM posts WHERE deleted_at IS NULL AND user_id = :uid", first.sql_for([:mine])
    refute first.custom_plan?
    assert first.variant(:mine).custom_plan?
    assert second.custom_plan?
  end

  def test_still_rejects_cross_file_conditional_or_mismatched_scope_reopenings
    # Cross-file reopening of the same module still fails.
    failure(
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; end",
      "class PostTiming; module SQL; B = one('SELECT 2'); end; end"
    )
    # Same-file reopening in a separate class block, conditional, different nesting, or after non-query opening fails.
    [
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; end\nclass PostTiming; module SQL; B = one('SELECT 2'); end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; if flag; module SQL; B = one('SELECT 2'); end; end; end",
      "module App::SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end\nmodule App; module SQL; B = one('SELECT 2'); end; end",
      "class PostTiming; module SQL; helper; end; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; module SQL; A = one('SELECT 2'); end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; module SQL; include ::Qsql::Queries; B = one('SELECT 2'); end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; module SQL; B = one('SELECT 2'); extend ::Qsql::Queries; end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; module SQL; helper; end; end",
      "class PostTiming; module SQL; extend ::Qsql::Queries; A = one('SELECT 1'); end; module SQL; B = one('SELECT 2'); B.row { def x; A.custom_plan; end }; end; end"
    ].each do |source|
      failure(source)
    end
  end

  def test_literal_fragments_and_keyed_reads_without_running_host_code
    before = Qsql.queries
    queries, errors = scan(<<~'RUBY')
      raise "don't load this file"
      module ScanKeys
        extend ::Qsql::Queries
        fragment :live, "t.deleted_at IS NULL"
        fragment :filter, <<~SQL
          {live} AND t.author = :author
        SQL
        Rows = many(<<~SQL).group_by(:topic_id)
          SELECT topic_id, id FROM t WHERE {live} /*mine*/
        SQL
        Rows.optional :mine, 'AND ({filter})'
        Lookup = many('SELECT id FROM t WHERE {filter}')
        Lookup.index_by(:id)
      end
    RUBY
    assert_empty errors
    rows, lookup = queries
    assert_equal [:group, "topic_id"], rows.keyed
    assert_equal [:index, "id"], lookup.keyed
    assert_equal "SELECT topic_id, id FROM t WHERE t.deleted_at IS NULL AND (t.deleted_at IS NULL AND t.author = :author)",
                 rows.sql_for([:mine])
    assert_equal "SELECT id FROM t WHERE t.deleted_at IS NULL AND t.author = :author", lookup.sql_for([])
    assert_equal before, Qsql.queries
    refute Object.const_defined?(:ScanKeys, false)
  end

  def test_skip_if_empty_on_a_constructor_or_an_earlier_many_query
    queries, errors = scan(<<~'RUBY')
      raise 'never load'
      module ThreadQueries
        extend Qsql::Queries
        Ranges = many('SELECT thread_id FROM messages WHERE thread_id = ANY(:ids)')
        Ranges.index_by(:thread_id).skip_if_empty(:ids)
        Replies = many(<<~SQL).skip_if_empty(:ids).group_by(:thread_id)
          SELECT thread_id, id FROM messages WHERE thread_id = ANY(:ids)
        SQL
        Messages = many('SELECT id FROM messages WHERE id = ANY(:message_ids)')
        Messages.skip_if_empty :message_ids
        Plain = many('SELECT 1')
      end
    RUBY
    assert_empty errors
    assert_equal [:ids, :ids, :message_ids, nil], queries.map(&:empty_bind)
    assert_equal [[:index, "thread_id"], [:group, "thread_id"], nil, nil], queries.map(&:keyed)
  end

  def test_rejects_dynamic_or_invalid_skip_if_empty_chains
    [
      'Rows.skip_if_empty(bind)', 'Rows.skip_if_empty("ids")', 'Rows.skip_if_empty(:ids, :more)',
      'Rows.skip_if_empty(:ids) {}', 'Rows&.skip_if_empty(:ids)', 'Rows.skip_if_empty(:ids).group_by(key)',
      'Rows.group_by(:id).skip_if_empty(:"#{raise}")', 'Rows.skip_if_empty(:ids).skip_if_empty(:other)',
      'Other.skip_if_empty(:ids)', 'Copy = Rows.skip_if_empty(:ids)',
      'Q = one("x").skip_if_empty(:ids)', 'Q = many("x").index_by(:id)&.skip_if_empty(:ids)',
      'Q = many("x").skip_if_empty(:ids).then { raise }'
    ].each do |statement|
      failure("module SQL; extend Qsql::Queries; Rows = many('SELECT 1'); #{statement}; end")
    end
  end

  def test_scans_chained_and_per_part_custom_plan
    queries, errors = scan(<<~'RUBY')
      module PlanQueries
        extend ::Qsql::Queries
        Chained = many('SELECT id FROM topics WHERE id = ANY(:ids)').index_by(:id).custom_plan
        Single = one('SELECT 1').custom_plan
        Combined = many('SELECT id FROM topics WHERE id = ANY(:ids)')
        Combined.custom_plan.skip_if_empty(:ids)
        Partial = many('SELECT id FROM topics WHERE true /*a*/ /*b*/ /*c*/')
        Partial.optional :a, 'AND category_id = :cat'
        Partial.optional :b, 'AND user_id = :uid'
        Partial.optional :c, 'AND pinned'
        Partial.custom_plan :a, :c
      end
    RUBY
    assert_empty errors
    chained, single, combined, partial = queries
    assert chained.custom_plan?
    assert_equal [:index, "id"], chained.keyed
    assert single.custom_plan?
    assert combined.custom_plan?
    assert_equal :ids, combined.empty_bind

    refute partial.custom_plan?
    assert partial.variant(:a).custom_plan?
    refute partial.variant(:b).custom_plan?
    assert partial.variant(:c).custom_plan?
    assert partial.variant(:a, :b).custom_plan?
  end

  def test_rejects_invalid_custom_plan_declarations_in_scan
    prefix = "module SQL\n extend Qsql::Queries\n Rows = many('SELECT 1 /*x*/')\n Rows.optional :x, 'AND true'\n"
    [
      'Rows.custom_plan(1)', 'Rows.custom_plan("x")', 'Rows.custom_plan(part)',
      'Rows.custom_plan(:missing)', 'Rows.custom_plan(:x, :missing)', 'Rows.custom_plan(:x, *parts)',
      'Rows.custom_plan(x: true)', 'Rows.custom_plan(:"#{raise}")', 'Rows.custom_plan {}',
      'Rows&.custom_plan', 'Other.custom_plan', 'Copy = Rows.custom_plan',
      'Q = many("SELECT 1").custom_plan(:missing)', 'Q = many("SELECT 1").custom_plan(1)',
      'Q = many("SELECT 1").custom_plan {}', 'Q = many("SELECT 1")&.custom_plan',
      'Q = one("SELECT 1").custom_plan.skip_if_empty(:ids)'
    ].each do |statement|
      err = failure("#{prefix} #{statement}\nend")
      assert_match(/:5\z/, err.location, statement)
      refute err.message.start_with?("#{err.location}: "), err.message
    end
  end

  def test_scans_instance_methods_on_rows_without_installing_or_running_them
    queries, errors = scan(<<~'RUBY')
      module ReviewQueries
        extend Qsql::Queries
        Scores = many('SELECT 1 AS score /*filter*/')
        Scores.row do
          def read_attribute_for_serialization(attribute)
            public_send(attribute)
          end
          def description = raise("not called")
        end
        Scores.optional :filter, 'WHERE :include'
        Total = one('SELECT 1 AS total')
        Total.row { def empty? = total.zero? }
      end
    RUBY
    assert_empty errors
    assert_equal %w[ReviewQueries::Scores ReviewQueries::Total], queries.map(&:name)
    assert_equal "SELECT 1 AS score WHERE :include", queries.first.sql_for([:filter])
    refute Object.const_defined?(:ReviewQueries, false)
    assert_empty queries.first.instance_variable_get(:@row_blocks)
  end

  def test_row_decorators_do_not_hide_dynamic_configuration_or_query_patches
    prefix = "module SQL\n extend Qsql::Queries\n Rows = many('SELECT 1 AS id')\n"
    [
      'Rows.row', 'Rows.row(&dynamic)', 'Rows.row(:foo) { def active? = true }',
      'Rows.row { |row| def active? = true }', 'Rows.row { def self.load(result) = nil }',
      'Rows.row { def active? = true; Rows.custom_plan }', 'Rows.row { include Extra }',
      'Rows.row { def active? = true if enabled }', 'Rows.row { def active? = true; raise }',
      'Rows.row { def active? = true; alias enabled? active? }', 'Rows.row do; def x = 1; rescue; nil; end',
      'Rows.row { def hidden; Rows.custom_plan; end }', 'Other.row { def active? = true }',
      "Ids = column('SELECT 1'); Ids.row { def active? = true }"
    ].each { |statement| failure(prefix + " #{statement}\nend") }
  end

  def test_rejects_invalid_fragments_and_keying_without_repeating_the_location
    prefix = "module SQL\n extend Qsql::Queries\n fragment :live, 'TRUE'\n Rows = many('SELECT 1 AS id')\n"
    [
      'fragment :live, "FALSE"', 'fragment :f, "{later}"', 'fragment :f, "#{raise}"', 'fragment(:f, "x") {}',
      'fragment :f, "x", :extra', 'fragment "f", "x"', 'fragment :f, "x" if flag', 'fragment :f, "\\0"',
      'fragment :f, "\\xff"', 'self.fragment :f, "x"', 'subquery :live, Rows', 'fragment :"bad-name", "x"',
      'Rows.index_by(column)', 'Rows.group_by(:id) {}', 'Rows.index_by(:id, :other)', 'Rows.group_by(:"bad-name")',
      'Q = many("x").group_by(:id).index_by(:id)', 'Q = many("x").group_by(:id) {}', 'Q = many("x")&.index_by(:id)',
      'Q = many("x").group_by(*cols)', 'Q = one("x").index_by(:id)', 'Q = other.many("x").group_by(:id)'
    ].each do |statement|
      err = failure("#{prefix} #{statement}\nend")
      assert_match(/:5\z/, err.location, statement)
      refute err.message.start_with?("#{err.location}: "), err.message
    end
    error = failure("#{prefix} fragment :f, '{absent}'\nend")
    assert_match(/\Aunknown fragment \{absent\}/, error.message)
  end

  def test_scan_bounds_repeated_fragment_expansion
    source = +"module SQL\n extend Qsql::Queries\n fragment :f0, 'x'\n"
    6.times { |i| source << " fragment :f#{i + 1}, '#{"{f#{i}}" * 8}'\n" }
    assert_match(/exceed/, failure(source + " fragment :too_big, '#{'{f6}' * 8}'\nend").message)

    queries, errors = scan(source + " Rows = many('SELECT 1 #{'/*more*/' * 5}')\n Rows.optional :more, '{f6}'\nend")
    assert_empty errors
    assert_equal "SELECT 1 ", queries.first.sql_for([])
    error = assert_raises(Qsql::DefinitionError) { queries.first.sql_for([:more]) }
    assert_match(/expanded optional parts exceed/, error.message)
  end

  def test_rejects_nonliteral_or_unsupported_module_statements
    [
      'Q = many("#{raise}")', 'Q = many(SQL)', 'Q = many("a" + "b")', 'Q = many("x").optional(:a, "y")',
      'Q = many("a") {}', 'Q = many("a") if env', 'Q = other.one("x")', 'helper', 'fragment :f, dynamic',
      'Rows.index_by("id")', 'Rows.optional("p", "a")', 'Rows.optional(:p, x: dynamic)', 'Rows.optional(:p, **options)',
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

  def test_subqueries_import_earlier_local_or_absolute_scanned_queries_in_any_file_order
    before = Qsql.queries
    reader = <<~'RUBY'
      raise "never run"
      module App
        module SQL
          extend ::Qsql::Queries
          Visible = column('SELECT id FROM tags WHERE viewer = :viewer /*extra*/')
          Visible.optional :extra, 'AND extra = :val'
          subquery :visible_ids, Visible
          subquery :second, Visible.variant(:extra), binds: { viewer: :owner }
          subquery :again, ::App::SQL::Visible
          subquery(:unread, ::Feed::Host::SQL::Unread.variant(:mine), binds: { user_id: :owner })
          Search = many('SELECT id FROM tags WHERE id IN ({visible_ids}) AND id IN {second} /*more*/')
          Search.optional :more, 'AND id IN ({again}) AND id IN {unread}'
        end
      end
    RUBY
    feed = <<~'RUBY'
      module Feed
        class Host < MissingParent
          module SQL
            extend ::Qsql::Queries
            Unread = column('SELECT topic_id FROM unread /*mine*/')
            Unread.optional :mine, 'WHERE user_id = :user_id'
          end
        end
      end
    RUBY
    [[reader, feed], [feed, reader]].each do |sources|
      queries, errors = scan(*sources)
      assert_empty errors
      local = %w[App::SQL::Visible App::SQL::Search]
      assert_equal sources.first.equal?(reader) ? [*local, "Feed::Host::SQL::Unread"] : ["Feed::Host::SQL::Unread", *local], queries.map(&:name)
      search = queries.find { |query| query.name == "App::SQL::Search" }
      imports = search.subqueries_for([:more]).map { |ref| [ref.name, ref.statement.label, ref.binds] }
      assert_equal [["visible_ids", "App::SQL::Visible", { viewer: :viewer }], ["second", "App::SQL::Visible[extra]", { viewer: :owner, val: :val }],
                    ["again", "App::SQL::Visible", { viewer: :viewer }], ["unread", "Feed::Host::SQL::Unread[mine]", { user_id: :owner }]], imports
      assert_equal imports.first(2), search.subqueries_for([]).map { |ref| [ref.name, ref.statement.label, ref.binds] }
      assert_includes search.sql_for([]), "AND id IN (SELECT id FROM tags WHERE viewer = :owner AND extra = :val)"
      assert_includes search.sql_for([:more]), "AND id IN (SELECT topic_id FROM unread WHERE user_id = :owner)"
    end
    refute Object.const_defined?(:App, false)
    refute Object.const_defined?(:Feed, false)
    assert_equal before, Qsql.queries
  end

  def test_subqueries_reject_dynamic_ambiguous_unknown_or_unsafe_imports
    prefix = "module SQL\n extend Qsql::Queries\n Rows = many('SELECT :id::int AS id /*p*/'); Rows.optional(:p, 'AND TRUE'); Writes = exec('DELETE FROM t')\n"
    [
      'subquery name, Rows', 'subquery "rows", Rows', 'subquery :"r#{x}", Rows', 'subquery :r', 'subquery(*args)', 'subquery :r, *sources',
      'subquery :r, Rows, :p', 'subquery :r, Rows, &blk', 'subquery(:r, Rows) {}', 'self.subquery :r, Rows', 'SQL.subquery :r, Rows',
      'subquery :r, Rows if flag', 'subquery :r, rows', 'subquery :r, helper(Rows)', 'subquery :r, (flag ? Rows : Rows)',
      # Only .variant itself, with literal declared parts.
      'subquery :r, Rows.variant(*parts)', 'subquery :r, Rows.variant(part)', 'subquery :r, Rows.variant("p")', 'subquery :r, Rows.variant(:"#{x}")',
      'subquery :r, Rows.variant(:p).variant(:p)', 'subquery :r, Rows&.variant(:p)', 'subquery :r, Rows::variant(:p)', 'subquery :r, Rows.variant(:p) {}',
      'subquery :r, Rows.variant(:p, &blk)', 'subquery :r, Rows.send(:variant, :p)', 'subquery :r, Rows.public_send(:variant, :p)',
      'subquery :r, Rows.with', 'subquery :r, Rows.build', 'subquery :r, variant(:p)', 'subquery :r, Rows.variant(:system)', 'subquery :r, Rows.variant(:p, :q)',
      # Only an earlier query in this module or an absolute query declared by a scanned module.
      'subquery :r, Later', 'subquery :r, ::SQL::Later', 'subquery :r, self::Later', 'subquery :r, Missing', 'subquery :r, SQL::Rows',
      'subquery :r, ::Rows', 'subquery :r, ::Missing::Rows', 'subquery :r, ::SQL::Rows::Inner', 'subquery :r, rows::Rows', 'subquery :r, Writes',
      # Literal, unique and valid bind renames and names.
      'subquery :r, Rows, binds: opts', 'subquery(:r, Rows, binds:)', 'subquery :r, Rows, binds: { id: owner }', 'subquery :r, Rows, binds: { "id" => :owner }',
      'subquery :r, Rows, binds: { id: "owner" }', 'subquery :r, Rows, binds: { id: :a, id: :b }', 'subquery :r, Rows, binds: { **more }',
      'subquery :r, Rows, **opts', 'subquery :r, Rows, other: {}', 'subquery :r, Rows, { binds: {} }', 'subquery :r, Rows, binds: {}, other: 1',
      'subquery :r, Rows, binds: { missing: :owner }', 'subquery :r, Rows, binds: { id: :"x) OR (TRUE" }', 'subquery :r, Rows, binds: { id: :class }',
      'subquery :"x*/", Rows', 'subquery :r, Rows; subquery :r, Rows'
    ].each do |statement|
      assert_match(/:4\z/, failure("#{prefix} #{statement}\n Later = one('SELECT 1')\nend").location, statement)
    end
    assert_empty scan("#{prefix} subquery :r, Rows, binds: {}\n subquery :s, self::Rows.variant\nend").last
    %w[optional(:late,'x') custom_plan].each do |call|
      err = failure("#{prefix} subquery :r, Rows\n Rows.#{call}\nend")
      assert_match(/:5\z/, err.location)
      assert_match(/already used as a subquery/, err.message)
    end
  end

  def chain(size)
    Array.new(size) do |i|
      import = " subquery :n, ::Chain#{i + 1}::Q\n" if i + 1 < size
      "module Chain#{i}\n extend ::Qsql::Queries\n Q = column('SELECT 1 AS id')\n#{import}end"
    end
  end

  def test_subquery_cycles_long_chains_patches_and_reopened_targets_fail_closed
    mod = ->(name, import) { "module #{name}\n extend ::Qsql::Queries\n Q = column('SELECT 1 AS id')\n subquery :i, #{import}\nend" }
    a, b, c = mod.("A", "::B::Q"), mod.("B", "::C::Q"), mod.("C", "::A::Q")
    assert_match(/cyclic subquery imports: A -> B -> C -> A\z/, failure(a, b, c).message)
    assert_match(/cyclic subquery imports: C -> A -> B -> C\z/, failure(c, b, a).message)
    assert_match(/cyclic subquery imports: A -> B -> A\z/, failure(a, mod.("B", "::A::Q")).message)
    assert_empty scan(a, b, c).first
    assert_empty scan(mod.("A", "::A::Q")).last

    # The limit is on the chain, so input order cannot change the outcome or overflow the stack.
    assert_empty scan(*chain(64)).last
    assert_empty scan(*chain(64).reverse).last
    [chain(65), chain(65).reverse, chain(300)].each do |sources|
      assert_match(/chain through more than 64 modules/, failure(*sources).message)
    end

    feed = "module Feed\n extend ::Qsql::Queries\n Unread = column('SELECT 1 AS id')\nend"
    reader = "module Reader\n extend ::Qsql::Queries\n subquery :unread, ::Feed::Unread\n Rows = column('SELECT id FROM ({unread}) s')\nend"
    assert_empty scan(reader, feed).last
    ["Feed::Unread.optional(:x, 'AND FALSE')", "Feed::Unread.custom_plan", "module Feed; end", "::Feed.subquery(:copy, ::Feed::Unread)",
     "module Other; Feed.subquery :copy, Reader::Rows; end", "Feed::Unread = nil", feed,
     "module Plain; Unread = 1; end; module Feed2; extend ::Qsql::Queries; subquery :p, ::Plain::Unread; end"].each do |extra|
      failure(feed, reader, extra)
      failure(extra, reader, feed)
    end
  end
end
