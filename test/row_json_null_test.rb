# frozen_string_literal: true

require_relative "test_helper"

# pg decodes JSON null and SQL NULL to nil. Rows keep reading nil; generated loaders
# record a json/jsonb JSON null privately so Rails hydration can pass it on.
class RowJsonNullTest < QsqlTest
  VALUES = <<~SQL
    SELECT * FROM (VALUES
      (1, 'null'::jsonb, NULL::json, 'a'),
      (2, NULL::jsonb, 'null'::json, 'a'),
      (3, '"null"'::jsonb, '{"k": null}'::json, 'b')
    ) AS t(id, jb, j, grp)
  SQL

  def test_every_loader_records_json_null_without_changing_values
    q = queries do
      const_set(:Many, many("#{VALUES} ORDER BY id"))
      const_set(:Indexed, many("#{VALUES} ORDER BY id").index_by(:id))
      const_set(:Grouped, many("#{VALUES} ORDER BY id").group_by(:grp))
      const_set(:One, one("#{VALUES} WHERE id = :id"))
      const_set(:Children, many("#{VALUES} WHERE id = ANY(:child_ids) ORDER BY id"))
      const_set(:Parents, many("SELECT 'null'::jsonb AS doc, id FROM unnest(:ids::int[]) AS id ORDER BY id"))
      self::Parents.has_many :children, self::Children, foreign_key: :id
    end
    expected = [[1, [true, false]], [2, [false, true]], [3, [false, false]]]
    values = [[1, nil, nil], [2, nil, nil], [3, "null", { "k" => nil }]]
    check = ->(rows) do
      assert_equal expected, rows.map { |row| [row.id, json_nulls(row, :jb, :j)] }
      assert_equal values, rows.map { |row| [row.id, row.jb, row.j] }
      assert_equal values, rows.map { |row| row.to_h.values_at(:id, :jb, :j) }
    end

    check.(q::Many.call(db))
    check.(q::Indexed.call(db).values)
    check.(q::Grouped.call(db).values.flatten)
    check.([1, 2, 3].map { |id| q::One.call(db, id:) })
    check.(db.pipeline { |p| p.call(q::Many) }.value)
    parents = q::Parents.with(:children).call(db, ids: [1, 2, 3])
    check.(parents.flat_map(&:children))
    assert_equal [[true]] * 3, parents.map { |row| json_nulls(row, :doc) }
  end

  def test_json_null_record_cannot_share_an_ivar_with_a_column_or_association
    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS id"))
      # Every mask bit is set in -1; a JSON null mark would change 0.
      const_set(:Lookalike, many(<<~SQL))
        SELECT n AS qsql_json_nulls, NULL::jsonb AS sql_null, 'null'::json AS json_null, 'x'::text AS qsqljsonnulls
        FROM (VALUES (-1), (0)) AS t(n) ORDER BY n
      SQL
      const_set(:Associated, one("SELECT 1 AS id, NULL::jsonb AS doc").has_many(:qsql_json_nulls, self::Child, foreign_key: :id))
    end
    rows = q::Lookalike.call(db)
    assert_equal [-1, 0], rows.map(&:qsql_json_nulls)
    assert_equal [[false, true]] * 2, rows.map { |row| json_nulls(row, :sql_null, :json_null) }
    assert_equal({ qsql_json_nulls: 0, sql_null: nil, json_null: nil, qsqljsonnulls: "x" }, rows.last.to_h)
    # Row column names are lowercase identifiers, so none can name the internal mask.
    error = assert_raises(Qsql::DefinitionError) do
      queries { const_set(:Capital, one('SELECT 1 AS "QsqlJsonNulls"')) }::Capital.call(db)
    end
    assert_includes error.message, "QsqlJsonNulls"

    associated = q::Associated.with(:qsql_json_nulls).call(db)
    assert_equal [1], associated.qsql_json_nulls.map(&:id)
    assert_equal [false], json_nulls(associated, :doc)
  end

  def test_rows_keep_their_diagnostics_and_only_json_columns_change_the_loader
    q = queries do
      const_set(:Plain, many("SELECT 1 AS id, 'x'::text AS label"))
      const_set(:Json, many("SELECT 1 AS id, 'null'::jsonb AS doc, 'x'::text AS label"))
    end
    plain = q::Plain.call(db).first
    assert_equal %i[@id @label], plain.instance_variables
    refute_match(/getisnull|qsql_json_null/, q::Plain.row_source)
    row = q::Json.call(db).first
    source = q::Json.row_source
    assert_includes source, "row.__send__(:qsql_json_null!, 1) if j1.nil? && !result.getisnull(i, 1)"
    assert_equal 2, source.scan("getisnull").size # load and load_one, column 1 only

    assert_raises(NoMethodError) { row.qsql_json_null?(1) }
    assert_raises(NoMethodError) { row.qsql_json_null!(0) }
    error = assert_raises(NoMethodError) { row.qsql_json_nulls }
    assert_includes error.message, "has no column 'qsql_json_nulls'. Columns: id, doc, label"
    assert_raises(NoMethodError) { row[:doc] }
  end

  private

  def json_nulls(row, *names)
    keys = row.class.column_types.keys
    names.map { |name| row.__send__(:qsql_json_null?, keys.index(name.to_s)) }
  end
end
