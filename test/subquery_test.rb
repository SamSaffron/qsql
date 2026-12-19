# frozen_string_literal: true

require_relative "test_helper"
require "qsql/show"

class SubqueryTest < QsqlTest
  def visible_topics
    queries do
      const_set(:Visible, column(<<~SQL))
        SELECT t.id FROM topics t JOIN categories c ON c.id = t.category_id
        WHERE t.visible AND t.deleted_at IS NULL
          AND (NOT c.restricted OR EXISTS (
            SELECT 1 FROM category_visibilities cv
            WHERE cv.category_id = c.id AND cv.user_id = :viewer
          )) /*selected*/
      SQL
      self::Visible.optional :selected, "AND t.id = ANY(:ids)"
    end::Visible
  end

  def test_intersect_owner_and_viewer_in_one_query_and_reuse_it_in_a_write
    scope = visible_topics
    feed = queries do
      subquery :owner, scope.variant(:selected), binds: { viewer: :owner_id }
      subquery :viewer, scope
      const_set(:Shared, column(<<~SQL))
        SELECT id FROM topics WHERE id IN ({owner}) AND id IN ({viewer}) ORDER BY id
      SQL
    end::Shared
    consumer = queries do
      subquery :feed, feed, binds: { viewer: :reader }
      const_set(:Mark, column(<<~SQL))
        UPDATE topics SET title = :title WHERE id IN ({feed}) RETURNING id
      SQL
    end::Mark
    ids = [1, 5, 31, 43] # general, staff, invisible, deleted
    events = []
    listener = Qsql.subscribe { |event| events << event.label }
    assert_equal [1, 5], feed.call(db, ids:, owner_id: 1, viewer: 1)
    assert_equal [1], feed.call(db, ids:, owner_id: 2, viewer: 1)
    assert_equal [1], feed.call(db, ids:, owner_id: 1, viewer: 2)
    assert_empty feed.call(db, ids: [], owner_id: 1, viewer: 1)
    assert_equal [feed.name] * 4, events
    events.clear
    assert_equal [:owner_id, :ids, :viewer], feed.params.map(&:name)
    check = Qsql::Check.run(db, [consumer], strict: true).fetch(0)
    assert_equal :ok, check.status, check.message
    assert_equal "UPDATE", check.writes
    assert_empty events
    original = db.catalog("SELECT title FROM topics WHERE id IN (1, 5) ORDER BY id")
    catch(:rollback) do
      db.transaction do
        assert_equal [1], consumer.call(db, title: "new", reader: 2, ids:, owner_id: 1)
        assert_equal [["new"], original.last], db.catalog("SELECT title FROM topics WHERE id IN (1, 5) ORDER BY id")
        throw :rollback
      end
    end
    assert_equal original, db.catalog("SELECT title FROM topics WHERE id IN (1, 5) ORDER BY id")
    assert_equal [consumer.name], events
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def test_shared_binds_and_one_fixed_variant_in_an_optional_fragment
    scope = visible_topics
    source = scope.variant(:selected)
    report = queries do
      subquery :visible, source
      fragment :membership, "id IN ({visible})"
      const_set(:Report, column("SELECT id FROM topics WHERE user_id = :viewer /*mine*/ ORDER BY id"))
      self::Report.optional :mine, "AND {membership} AND id IN ({visible})"
    end::Report
    query = report.build(viewer: 2).use(:mine, ids: [1, 51])
    statement, binds = query.resolve
    assert_empty report.subqueries_for([])
    assert_equal [source], report.subqueries_for([:mine]).map(&:statement)
    refute statement.compiled?
    refute source.compiled?
    handle = db.pipeline { |p| p.call(statement, **binds) }
    assert_equal [1, 51], handle.value
    assert_equal [:viewer, :ids], statement.params.map(&:name)
    assert_equal 3, statement.sql.scan('$1').size
    assert_equal 2, statement.sql.scan('$2').size
    assert_raises(ArgumentError) { report.build(viewer: 2, ids: []) }
    assert_raises(ArgumentError) { report.build(viewer: 2).use(:mine).resolve }
    assert_raises(ArgumentError) { report.build(viewer: 2).use(:mine, viewer: 1) }
    assert_equal [:ok, :ok], Qsql::Check.run(db, [report], strict: true).map(&:status)
  end

  def test_token_aware_simultaneous_renames_and_marker_isolation
    q = queries do
      const_set(:Ids, column(<<~'SQL'))
        SELECT :left_id::int AS id /*filter*/
        WHERE :right_id::int <> :left_id AND ':left_id; /*filter*/' = $$:left_id; /*filter*/$$
          AND 'é' = 'é' /* nested /* :left_id */ */ -- :right_id
      SQL
      subquery :ids, self::Ids, binds: { left_id: :right_id, right_id: :left_id }
      const_set(:Parent, column("SELECT id FROM {ids} s /*filter*/"))
      self::Parent.optional :filter, "WHERE id > :min"
    end
    parent = q::Parent.variant(:filter)
    assert_equal [2], parent.call(db, right_id: 2, left_id: 1, min: 1)
    assert_equal 1, parent.sql.scan("WHERE id >").size
    assert_includes parent.sql, "SELECT $1::int AS id /* filter */"
    assert_includes parent.sql, "WHERE $2::int <> $1"
    assert_includes parent.sql, "-- :right_id\n) s"
    assert_includes parent.sql, "/* nested /* :left_id */ */"
    assert_equal [2], q::Ids.call(db, left_id: 2, right_id: 1)
    assert_match(/already used as a subquery/, assert_raises(Qsql::DefinitionError) { q::Ids.optional(:filter, "LIMIT 1") }.message)
  end

  def test_show_reports_the_fixed_variant_and_renames_offline_and_online
    scope = visible_topics
    query = queries do
      subquery :scope, scope.variant(:selected), binds: { viewer: :owner }
      const_set(:Count, value("SELECT COUNT(*) AS n FROM ({scope}) s"))
    end::Count
    [nil, db].each do |connection|
      data = Qsql::Show.payload(connection, query.name, query)
      assert_equal "ok", data[:status], data.inspect
      assert_equal [{ name: "scope", statement: "#{scope.name}[selected]", location: scope.location,
                      binds: { viewer: :owner, ids: :ids } }], data[:subqueries]
      refute_match(/\{scope\}/, data[:sql])
      assert_equal !!connection, query.compiled?
    end
  end

  def test_fails_if_parent_would_change_the_inferred_type_of_a_shared_bind
    q = queries do
      const_set(:Source, column("SELECT :arg::int AS id"))
      subquery :ids, self::Source, binds: { arg: :user_id }
      const_set(:Parent, value("SELECT :user_id::text AS label WHERE EXISTS ({ids})"))
    end
    result = Qsql::Check.run(db, [q::Parent], strict: true).first
    assert_equal :fail, result.status
    assert_match(/subquery \{ids\} .*Source expects :arg \(int4\).*:user_id is text/, result.message)
    refute q::Parent.compiled?
  end

  def test_check_attributes_a_broken_import_to_its_own_sql
    source = queries { const_set(:Bad, column("SELECT missing_column FROM topics")) }::Bad
    query = queries do
      subquery :ids, source
      const_set(:Parent, value("SELECT COUNT(*) AS n FROM ({ids}) s"))
    end::Parent
    result = Qsql::Check.run(db, [query], strict: true).first
    assert_equal :fail, result.status
    assert_equal "42703", result.sqlstate
    assert_equal query.name, result.name
    assert_includes result.message, source.name
    assert_includes result.message, "SELECT missing_column"
    assert_equal source.sql, result.sql
  end

  def test_bounds_repeated_and_deep_expansion
    before = Qsql.queries
    mod = queries { const_set(:Source, value("SELECT 1 AS id")) }
    statement = mod::Source
    Qsql::Subquery::MAX_DEPTH.times do |i|
      mod.subquery("s#{i}", statement)
      statement = mod.const_set("S#{i}", mod.value("SELECT id FROM ({s#{i}}) s"))
    end
    assert_raises(Qsql::DefinitionError) { mod.subquery(:deep, statement) }
    large = mod.const_set(:Large, mod.value("SELECT '#{'x' * 4096}' AS x"))
    mod.subquery(:large, large)
    error = assert_raises(Qsql::DefinitionError) { mod.many(("({large}) UNION ALL " * 256) + "({large})") }
    assert_match(/exceed/, error.message)
    padding = " /*#{'x' * Qsql::Subquery::MAX_BYTES}*/"
    assert_raises(Qsql::DefinitionError) { mod.many("SELECT * FROM ({large}) s#{padding}") }
    optional = mod.const_set(:Optional, mod.value("SELECT 1 AS n WHERE TRUE /*scope*/#{padding}"))
    optional.optional(:scope, "AND EXISTS ({large})")
    assert_includes optional.sql_for([]), "WHERE TRUE"
    assert_raises(Qsql::DefinitionError) { optional.sql_for([:scope]) }
  ensure
    Qsql.replace_queries(before)
  end

  def test_import_is_one_set_operand_even_when_the_source_is_a_union
    q = queries do
      const_set(:Permitted, column("SELECT 1 AS id UNION SELECT 2 AS id"))
      subquery :permitted, self::Permitted
      const_set(:Selected, column("SELECT 1 AS id INTERSECT {permitted} ORDER BY id"))
      const_set(:Membership, column("SELECT id FROM categories WHERE id IN {permitted} ORDER BY id"))
      const_set(:WithParens, column("SELECT id FROM categories WHERE id IN ({permitted}) ORDER BY id"))
    end
    assert_equal [1], q::Selected.call(db)
    assert_equal [1, 2], q::Membership.call(db)
    assert_equal [1, 2], q::WithParens.call(db)
  end

  def test_check_warns_when_a_consumer_cte_can_change_a_permission_query
    q = queries do
      const_set(:Grants, column("SELECT category_id FROM category_visibilities WHERE user_id = :viewer"))
      subquery :grants, self::Grants
      const_set(:Shadowed, column(<<~SQL))
        WITH other AS (SELECT 1 AS id), category_visibilities(category_id, user_id) AS MATERIALIZED (SELECT 2, :viewer::int)
        SELECT id FROM categories WHERE id IN ({grants})
      SQL
      const_set(:Comment, column("SELECT id FROM categories WHERE id IN ({grants}) /* WITH category_visibilities AS ( */"))
      const_set(:Local, column("WITH ids AS (SELECT id FROM topics) SELECT id FROM ids"))
      subquery :topics, self::Local
      const_set(:Nested, column("SELECT id FROM topics WHERE id IN ({topics})"))
    end
    result, comment, nested = Qsql::Check.run(db, [q::Shadowed, q::Comment, q::Nested], strict: true)
    assert_equal :warn, result.status
    assert_includes result.message, "CTE may shadow category_visibilities in subquery {grants}"
    assert_equal :ok, comment.status
    assert_equal :ok, nested.status
  end

  def test_a_schema_qualified_permission_scope_cannot_be_shadowed_by_a_consumer_cte
    query = queries do
      const_set(:Grants, column("SELECT category_id FROM qsql_test.category_visibilities WHERE user_id = :viewer"))
      subquery :grants, self::Grants
      const_set(:Visible, column(<<~SQL))
        WITH category_visibilities AS (SELECT 2 AS category_id, :viewer::int AS user_id)
        SELECT id FROM categories WHERE id IN ({grants})
      SQL
    end::Visible
    assert_equal :ok, Qsql::Check.run(db, [query], strict: true).first.status
    assert_equal [2], query.call(db, viewer: 1)
    assert_empty query.call(db, viewer: 2)
  end

  def test_rejects_non_queries_unnamed_queries_and_any_write_before_execution
    source = visible_topics
    ["SELECT 1", Object.new, source.build, source.with, nil].each do |input|
      assert_raises(Qsql::DefinitionError) { queries { subquery :ids, input } }
    end
    assert_raises(Qsql::DefinitionError) { queries { subquery :ids, column("SELECT 1 AS id") } }
    ["DELETE FROM topics RETURNING id", "WITH x AS (DELETE FROM topics RETURNING id) SELECT id FROM x",
     "SELECT id FROM topics FOR KEY SHARE", "SELECT id FROM topics;", "SELECT 1; SELECT 2",
     "SELECT $1::int AS id", "SHOW work_mem", "SELECT 'unterminated"].each do |text|
      error = assert_raises(Qsql::DefinitionError, text) do
        queries { subquery :ids, const_set(:Source, column(text)) }
      end
      assert_match(/subquery \{ids\}/, error.message)
    end
    queries do
      const_set(:Rows, many("SELECT id FROM topics /*lock*/"))
      self::Rows.optional(:lock, "FOR UPDATE")
      subquery :unlocked, self::Rows
    end.tap do |mod|
      assert_raises(Qsql::DefinitionError) { mod.subquery(:locked, mod::Rows.variant(:lock)) }
    end
  end

  def test_rejects_unsafe_or_conflicting_names_and_never_registers_a_failed_import
    scope = visible_topics.variant(:selected)
    mod = queries { }
    [nil, [], { nope: :viewer }, { viewer: :class }, { viewer: :ids }, { ids: "id) OR TRUE" },
     { viewer: "a", "viewer" => "b" }, { ids: "\xFF".b.to_sym }].each do |bad|
      assert_raises(Qsql::DefinitionError) { mod.subquery(:ids, scope, binds: bad) }
    end
    assert_raises(Qsql::DefinitionError) { mod.subquery(:"bad-name", scope) }
    mod.subquery(:ids, scope)
    assert_raises(Qsql::DefinitionError) { mod.fragment(:ids, "other") }
    mod.fragment(:other, "TRUE")
    assert_raises(Qsql::DefinitionError) { mod.subquery(:other, scope) }
  end
end
