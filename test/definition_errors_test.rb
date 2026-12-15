# frozen_string_literal: true

require_relative "test_helper"

class DefinitionErrorsTest < QsqlTest
  def test_missing_marker_suggests_nearest_and_lists_available_markers
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    line = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        line = __LINE__ + 1
        const_set(:Topics, many("SELECT id FROM topics WHERE true /*in_category*/ /*by_author*/ /*in_category*/"))
        self::Topics.optional(:in_categry, "AND category_id = :category_id")
      end
    end
    assert_equal(
      "#{path}:#{line}: no /*in_categry*/ marker in the SQL; did you mean /*in_category*/? " \
      "(available markers: /*in_category*/, /*by_author*/)",
      error.message
    )

    q = queries do
      line = __LINE__ + 1
      const_set(:Multi, column("SELECT t.id FROM topics t /*join_author*/ WHERE true /*author_filter*/"))
    end
    hash_error = assert_raises(Qsql::DefinitionError) do
      q::Multi.optional(:own, join_author: "JOIN users u ON u.id = t.user_id", author_filtr: "AND u.id = :viewer")
    end
    assert_equal(
      "#{path}:#{line}: no /*author_filtr*/ marker in the SQL; did you mean /*author_filter*/? " \
      "(available markers: /*join_author*/, /*author_filter*/)",
      hash_error.message
    )
    # Failed registration must not register the optional part.
    assert_raises(Qsql::DefinitionError) { q::Multi.variant(:own) }
  end

  def test_missing_marker_omits_suggestion_when_unrelated
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    line = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        line = __LINE__ + 1
        const_set(:Topics, many("SELECT id FROM topics WHERE true /*in_category*/ /*by_author*/"))
        self::Topics.optional(:zzz_unrelated, "AND true")
      end
    end
    assert_equal(
      "#{path}:#{line}: no /*zzz_unrelated*/ marker in the SQL (available markers: /*in_category*/, /*by_author*/)",
      error.message
    )
  end

  def test_missing_marker_reports_none_when_no_markers_exist
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    line = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        line = __LINE__ + 1
        const_set(:Plain, many("SELECT 1 AS a").optional(:x, "AND true"))
      end
    end
    assert_equal("#{path}:#{line}: no /*x*/ marker in the SQL (available markers: none)", error.message)
  end

  def test_missing_marker_respects_sql_lexer
    sql = <<~SQL
      SELECT '/*in_str*/' AS a,
             E'/*in_estr*/' AS b,
             $$/*in_dollar*/$$ AS c,
             $tag$/*in_tagged*/$tag$ AS d,
             1 AS "/*in_ident*/"
      -- /*in_line*/
      /* outer /*in_nested*/ */
      /* spaced */
      FROM topics
      WHERE true /*real_filter*/
    SQL
    assert_equal %w[real_filter], Qsql::SQL.markers(sql)

    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    line = nil
    q = queries do
      line = __LINE__ + 1
      const_set(:Lexed, many(sql))
    end

    fake_error = assert_raises(Qsql::DefinitionError) { q::Lexed.optional(:in_str, "AND true") }
    assert_equal(
      "#{path}:#{line}: no /*in_str*/ marker in the SQL (available markers: /*real_filter*/)",
      fake_error.message
    )

    typo_error = assert_raises(Qsql::DefinitionError) { q::Lexed.optional(:real_filtr, "AND true") }
    assert_equal(
      "#{path}:#{line}: no /*real_filtr*/ marker in the SQL; did you mean /*real_filter*/? " \
      "(available markers: /*real_filter*/)",
      typo_error.message
    )

    only_fakes = <<~SQL
      SELECT '/*in_str*/' AS a, $$/*in_dollar*/$$ AS b
      -- /*in_line*/
      /* outer /*in_nested*/ */
      /* spaced */
    SQL
    assert_equal [], Qsql::SQL.markers(only_fakes)
    none_error = assert_raises(Qsql::DefinitionError) do
      queries { const_set(:FakesOnly, many(only_fakes).optional(:in_str, "AND true")) }
    end
    assert_match(%r{no /\*in_str\*/ marker in the SQL \(available markers: none\)\z}, none_error.message)
  end

  def test_missing_marker_finds_markers_expanded_from_fragments
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    line = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        fragment :scope, "WHERE true /*frag_filter*/"
        line = __LINE__ + 1
        const_set(:Scoped, many("SELECT id FROM topics {scope}").optional(:frag_filtr, "AND id > 0"))
      end
    end
    assert_equal(
      "#{path}:#{line}: no /*frag_filtr*/ marker in the SQL; did you mean /*frag_filter*/? " \
      "(available markers: /*frag_filter*/)",
      error.message
    )
  end

  def test_variant_adding_column_reports_exact_diff
    q = queries do
      const_set(:Topics, many("SELECT id, title/*extra*/ FROM topics").optional(:extra, ", visible"))
    end
    q::Topics.compile!(db)
    error = assert_raises(Qsql::DefinitionError) { q::Topics.variant(:extra).compile!(db) }
    assert_equal(
      "#{q::Topics.variant(:extra).label} (#{q::Topics.location}): " \
      "returns different columns than #{q::Topics.name}; optional parts must not change the SELECT list " \
      "(added: visible bool; expected: id int4, title text; got: id int4, title text, visible bool)",
      error.message
    )
  end

  def test_variant_compiled_first_reports_missing_column_against_variant_label
    q = queries do
      const_set(:Topics, many("SELECT id, title/*extra*/ FROM topics").optional(:extra, ", visible"))
    end
    variant = q::Topics.variant(:extra)
    variant.compile!(db)
    error = assert_raises(Qsql::DefinitionError) { q::Topics.compile!(db) }
    assert_equal(
      "#{q::Topics.label} (#{q::Topics.location}): " \
      "returns different columns than #{variant.label}; optional parts must not change the SELECT list " \
      "(missing: visible bool; expected: id int4, title text, visible bool; got: id int4, title text)",
      error.message
    )
  end

  def test_variant_changing_column_type_reports_exact_diff_including_user_types
    q = queries do
      const_set(:Builtins, many("SELECT id/*cast*/ AS id, title FROM topics").optional(:big, cast: "::bigint"))
      const_set(:Enums, many("SELECT id, /*mood*/ AS mood FROM topics")
        .optional(:enum_val, mood: "'ok'::mood")
        .optional(:text_val, mood: "'ok'::text"))
    end
    q::Builtins.compile!(db)
    error = assert_raises(Qsql::DefinitionError) { q::Builtins.variant(:big).compile!(db) }
    assert_equal(
      "#{q::Builtins.variant(:big).label} (#{q::Builtins.location}): " \
      "returns different columns than #{q::Builtins.name}; optional parts must not change the SELECT list " \
      "(type changed: id int4 -> int8; expected: id int4, title text; got: id int8, title text)",
      error.message
    )

    enum_variant = q::Enums.variant(:enum_val).compile!(db)
    text_variant = q::Enums.variant(:text_val)
    enum_error = assert_raises(Qsql::DefinitionError) { text_variant.compile!(db) }
    assert_equal(
      "#{text_variant.label} (#{q::Enums.location}): " \
      "returns different columns than #{enum_variant.label}; optional parts must not change the SELECT list " \
      "(type changed: mood qsql_test.mood (e {ok,sad}) -> text; " \
      "expected: id int4, mood qsql_test.mood (e {ok,sad}); got: id int4, mood text)",
      enum_error.message
    )
  end

  def test_variant_reordering_columns_reports_reordered_diff
    q = queries do
      const_set(:Topics, many("SELECT /*cols*/ FROM topics")
        .optional(:normal, cols: "id, title")
        .optional(:swapped, cols: "title, id"))
    end
    normal = q::Topics.variant(:normal).compile!(db)
    swapped = q::Topics.variant(:swapped)
    error = assert_raises(Qsql::DefinitionError) { swapped.compile!(db) }
    assert_equal(
      "#{swapped.label} (#{q::Topics.location}): " \
      "returns different columns than #{normal.label}; optional parts must not change the SELECT list " \
      "(reordered; expected: id int4, title text; got: title text, id int4)",
      error.message
    )
  end

  def test_variant_combined_projection_changes_report_all_differences
    q = queries do
      const_set(:Topics, many("SELECT /*cols*/ FROM topics")
        .optional(:base_cols, cols: "id, title, visible")
        .optional(:mixed, cols: "title, id::bigint AS id, user_id"))
    end
    base_cols = q::Topics.variant(:base_cols).compile!(db)
    mixed = q::Topics.variant(:mixed)
    error = assert_raises(Qsql::DefinitionError) { mixed.compile!(db) }
    assert_equal(
      "#{mixed.label} (#{q::Topics.location}): " \
      "returns different columns than #{base_cols.label}; optional parts must not change the SELECT list " \
      "(missing: visible bool; added: user_id int4; type changed: id int4 -> int8; reordered; " \
      "expected: id int4, title text, visible bool; got: title text, id int8, user_id int4)",
      error.message
    )
  end

  def test_projection_diff_applies_to_non_row_arities_and_qsql_check
    q = queries do
      const_set(:Tuples, tuples("SELECT id/*extra*/ FROM topics").optional(:extra, ", title"))
      const_set(:Scalar, value("SELECT id/*cast*/ AS id FROM topics LIMIT 1").optional(:big, cast: "::bigint"))
      const_set(:Renamed, value("SELECT /*col*/ FROM topics LIMIT 1")
        .optional(:id_col, col: "id")
        .optional(:title_col, col: "title"))
    end

    q::Tuples.compile!(db)
    tuples_error = assert_raises(Qsql::DefinitionError) { q::Tuples.variant(:extra).compile!(db) }
    assert_includes tuples_error.message, "(added: title text; expected: id int4; got: id int4, title text)"

    q::Scalar.compile!(db)
    scalar_error = assert_raises(Qsql::DefinitionError) { q::Scalar.variant(:big).compile!(db) }
    assert_includes scalar_error.message, "(type changed: id int4 -> int8; expected: id int4; got: id int8)"

    q::Renamed.variant(:id_col).compile!(db)
    renamed_error = assert_raises(Qsql::DefinitionError) { q::Renamed.variant(:title_col).compile!(db) }
    assert_includes renamed_error.message, "(missing: id int4; added: title text; expected: id int4; got: title text)"

    results = Qsql::Check.run(db, [q::Tuples])
    assert_equal %i[ok fail], results.map(&:status)
    assert_equal(
      "returns different columns than #{q::Tuples.name}; optional parts must not change the SELECT list " \
      "(added: title text; expected: id int4; got: id int4, title text)",
      results.last.message
    )
  end

  def test_matching_variant_projection_still_shares_row_class
    q = queries do
      const_set(:Topics, many("SELECT id, title FROM topics WHERE true /*filtered*/ ORDER BY id LIMIT 2")
        .optional(:filtered, "AND id > 0"))
    end
    base_rows = q::Topics.call(db)
    variant_rows = q::Topics.variant(:filtered).call(db)
    assert_same q::Topics.row_class, q::Topics.variant(:filtered).row_class
    assert_equal base_rows.map(&:to_h), variant_rows.map(&:to_h)
  end
end
