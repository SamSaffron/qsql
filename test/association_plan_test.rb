# frozen_string_literal: true

require_relative "test_helper"

class AssociationPlanTest < QsqlTest
  def test_cold_query_name_skips_unrelated_autoloads
    query = nil
    owner = queries do
      autoload :Unrelated, "qsql_test_unrelated_autoload"
      query = many("SELECT 1 AS id")
    end
    # An unassigned query forces the lookup to visit every constant, in any order.
    assert_raises(Qsql::DefinitionError) { query.name }
    owner.const_set(:Parents, query)
    assert_equal "#{owner.name}::Parents", query.name
    assert_equal "qsql_test_unrelated_autoload", owner.autoload?(:Unrelated, false)
  end

  def test_siblings_share_one_batch_and_preserve_typed_ordered_results
    q = queries do
      const_set(:Parents, many(<<~SQL))
        SELECT id FROM (VALUES (1, 2), (2, 1), (3, NULL), (4, 2)) p(pos, id)
        WHERE :key::int + :rows::int + :found::int + :pipeline::int > 0 ORDER BY pos
      SQL
      const_set(:Scores, many(<<~SQL).custom_plan)
        SELECT parent_id, n + :key::int + :rows::int + :found::int + :pipeline::int AS score
        FROM unnest(:ids::int[]) AS parent_id CROSS JOIN generate_series(1, 2) AS n
        ORDER BY n DESC
      SQL
      const_set(:Items, many(<<~SQL).index_by(:parent_id))
        SELECT parent_id, n AS score FROM unnest(:ids::int[]) AS parent_id
        CROSS JOIN generate_series(1, 2) AS n ORDER BY n
      SQL
      self::Parents.has_many :scores, self::Scores, foreign_key: :parent_id, pluck: :score
      self::Parents.has_many :items, self::Items, foreign_key: :parent_id
    end
    plan = q::Parents.with(:scores, :items)
    assert_same q::Parents, plan.statement
    assert_equal [:scores, :items], plan.associations.map(&:name)
    assert_same q::Scores, plan.associations.first.child
    binds = { key: '2', rows: '3', found: '4', pipeline: '5' }
    batches = []
    labels = []
    sync = Qsql.subscribe(:pipeline) { |e| batches << [e.statement_count, e.sync_count] }
    sql = Qsql.subscribe { |e| labels << e.label }
    parents = plan.call(db, **binds)
    assert_equal [q::Parents.name, q::Scores.name, q::Items.name], labels
    assert_equal [[2, 1]], batches
    assert_equal [2, 1, nil, 2], parents.map(&:id)
    expected = [[16, 15], [16, 15], [], [16, 15]]
    assert_equal expected, parents.map(&:scores)
    assert_equal [[1, 2], [1, 2], [], [1, 2]], parents.map { |p| p.items.map(&:score) }
    assert_same parents.first.items, parents.last.items

    batches.clear
    assert_equal expected, q::Parents.with(:scores).call(db, **binds).map(&:scores)
    assert_empty batches
    labels.clear
    assert_empty plan.call(db, **binds.merge(key: -100))
    assert_equal [q::Parents.name], labels
    assert_empty batches
  ensure
    Qsql.unsubscribe(sql) if sql
    Qsql.unsubscribe(sync) if sync
  end

  def test_write_classified_child_rejected_at_compile_and_check_without_execution
    q = queries do
      const_set(:Parents, many("SELECT 1 AS id"))
      const_set(:Locked, many("SELECT id FROM topics WHERE id = ANY(:ids) FOR SHARE"))
      self::Parents.has_many :locked, self::Locked, foreign_key: :id
    end
    error = assert_raises(Qsql::DefinitionError) { q::Parents.with(:locked).compile!(db) }
    assert_match(/Locked.*write \(FOR SHARE\).*read-only many/, error.message)
    result = Qsql::Check.run(db, [q::Parents]).first
    assert_equal :fail, result.status
    assert_match(/Locked.*read-only many/, result.message)
  end

  def test_mismatched_foreign_key_type_fails_plan_compilation
    q = queries do
      const_set(:Parents, one('SELECT 1 AS "parent_key!"'))
      const_set(:Items, many("SELECT unnest(:ids::int[])::text AS parent_id"))
      self::Parents.has_many :items, self::Items, key: :parent_key, foreign_key: :parent_id
    end
    error = assert_raises(Qsql::DefinitionError) { q::Parents.with(:items).compile!(db) }
    assert_match(/Parents\.parent_key \(int4\).*Items\.parent_id \(text\)/, error.message)
  end

  def test_mismatched_key_array_element_type_fails_plan_compilation
    q = queries do
      const_set(:Parents, one("SELECT 1 AS id"))
      const_set(:Items, many("SELECT unnest(:ids::text[])::int AS parent_id"))
      self::Parents.has_many :items, self::Items, foreign_key: :parent_id, pluck: :parent_id
    end
    message = /Parents\.id \(int4\).*Items key bind :ids \(text\[\]\)/
    result = Qsql::Check.run(db, [q::Parents], strict: true).first
    assert_equal :fail, result.status
    assert_match message, result.message

    error = assert_raises(Qsql::DefinitionError) { q::Parents.with(:items).compile!(db) }
    assert_match message, error.message
  end

  def test_compatible_integer_widths_for_keys_and_forwarded_binds
    q = queries do
      const_set(:Parents, one("SELECT 1::smallint AS id WHERE :limit::int > 0"))
      const_set(:Items, many("SELECT unnest(:ids::int[])::bigint AS parent_id LIMIT :limit"))
      self::Parents.has_many :items, self::Items, foreign_key: :parent_id
    end
    assert_equal [1], q::Parents.with(:items).call(db, limit: '1').items.map(&:parent_id)
  end

  def test_compatible_string_types_for_keys_and_forwarded_arrays
    q = queries do
      const_set(:Parents, one("SELECT 'a'::varchar AS code WHERE :excluded::varchar[] IS NOT NULL"))
      const_set(:Items, many("SELECT code FROM unnest(:codes::text[]) AS code WHERE code <> ALL(:excluded::text[])"))
      self::Parents.has_many :items, self::Items, key: :code, foreign_key: :code, bind: :codes, pluck: :code
    end
    assert_equal ['a'], q::Parents.with(:items).call(db, excluded: ['b']).items
  end

  def test_forwarded_bind_type_is_checked_for_each_parent_variant
    q = queries do
      const_set(:Parents, one("SELECT 1 AS id WHERE :minimum IS DISTINCT FROM 0 /*as_text*/").optional(:as_text, "::text"))
      const_set(:Items, many("SELECT parent_id FROM unnest(:ids::int[]) AS parent_id WHERE parent_id >= :minimum"))
      self::Parents.has_many :items, self::Items, foreign_key: :parent_id
    end
    assert_equal [1], q::Parents.with(:items).call(db, minimum: 1).items.map(&:parent_id)

    variant = q::Parents.variant(:as_text)
    message = /forwarded bind :minimum is text in .*Parents\[as_text\] but int4 in .*Items/
    results = Qsql::Check.run(db, [q::Parents], strict: true)
    assert_equal [:ok, :fail], results.map(&:status), Qsql::Check.text(results)
    assert_equal variant.label, results.last.name
    assert_match message, results.last.message

    error = assert_raises(Qsql::DefinitionError) { variant.with(:items).compile!(db) }
    assert_match message, error.message
  end

  def test_same_named_custom_forwarded_types_from_different_schemas_are_incompatible
    db.transaction do
      db.pg.exec("CREATE SCHEMA association_types; CREATE TYPE association_types.mood AS ENUM ('bad')").clear
      # Read both typenames from the catalog, not the process-wide cache from before CREATE TYPE.
      types = Qsql::Types.new(db.pg)
      compile_db = db.dup
      compile_db.define_singleton_method(:types) { types }
      q = queries do
        const_set(:Parents, one("SELECT 1 AS id WHERE :scope::qsql_test.mood IS NOT NULL"))
        const_set(:Items, many("SELECT unnest(:ids::int[]) AS parent_id WHERE :scope::association_types.mood IS NOT NULL"))
        self::Parents.has_many :items, self::Items, foreign_key: :parent_id
      end
      error = assert_raises(Qsql::DefinitionError) { q::Parents.with(:items).compile!(compile_db) }
      assert_equal %w[mood mood], [q::Parents.params.first.type, q::Items.params.last.type]
      assert_match(/forwarded bind :scope.*qsql_test\.mood.*Parents.*association_types\.mood.*Items/, error.message)
      break # Roll back the temporary schema.
    end
  end

  def test_forwarded_bind_checked_even_after_a_compatible_variant_compiles
    q = queries do
      const_set(:Parents, one("SELECT 1 AS id /*filter*/").optional(:filter, "WHERE :minimum::int < 2"))
      const_set(:Items, many("SELECT id FROM topics WHERE id = ANY(:ids) AND id > :minimum"))
      self::Parents.has_many :items, self::Items, foreign_key: :id
    end
    q::Parents.variant(:filter).with(:items).compile!(db)
    error = assert_raises(Qsql::DefinitionError) { q::Parents.with(:items).compile!(db) }
    assert_match(/Items takes :minimum/, error.message)
  end

  def test_stray_key_in_a_sibling_reports_the_association_and_connection_remains_usable
    q = queries do
      const_set(:Parents, one("SELECT 1 AS id"))
      const_set(:Items, many("SELECT unnest(:ids::int[]) AS id"))
      const_set(:Extra, many("SELECT unnest(:ids::int[]) + 1 AS id"))
      self::Parents.has_many :items, self::Items, foreign_key: :id
      self::Parents.has_many :extra, self::Extra, foreign_key: :id, pluck: :id
    end
    error = assert_raises(Qsql::Error) { q::Parents.with(:items, :extra).call(db) }
    assert_match(/has_many :extra: .*Extra returned id 2, which no parent row has/, error.message)
    assert_equal 1, q::Parents.call(db).id
  end
end
