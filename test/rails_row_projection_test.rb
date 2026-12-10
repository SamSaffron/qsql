# frozen_string_literal: true

require "minitest/autorun"
require "active_record"
require "qsql"
require "qsql/rails/hydration"

class QsqlRailsRowProjectionTest < Minitest::Test
  def setup
    @original_queries = Qsql.queries.dup
    @schema = "qsql_row_projection_#{Process.pid}_#{object_id}"
    @pg = PG.connect(*[ENV["DATABASE_URL"]].compact)
    @pg.exec(<<~SQL).clear
      CREATE SCHEMA #{@schema};
      CREATE TABLE #{@schema}.items (id bigint PRIMARY KEY, label text NOT NULL, lock_version integer NOT NULL);
      INSERT INTO #{@schema}.items VALUES (1, 'first', 0), (2, 'second', 3);
    SQL
    @db = Qsql.connect(@pg)
    @models = self.class.const_set(:Models, Module.new)
    @owner = @models.const_set(:Base, Class.new(ActiveRecord::Base))
    @owner.abstract_class = true
    @options = @pg.conninfo_hash.slice(:host, :port, :password, :sslmode).merge(
      adapter: "postgresql", database: @pg.db, username: @pg.user,
      prepared_statements: !(defined?(TestPgBouncer) && TestPgBouncer.url)
    )
    @owner.establish_connection(@options)
    @item = @models.const_set(:Item, Class.new(@owner))
    @item.table_name = "#{@schema}.items"
    @queries = self.class.const_set(:Queries, Module.new { extend Qsql::Queries })
  end

  def teardown
    Qsql.queries.replace(@original_queries)
    if @reading_pool
      @owner.connection_handler.remove_connection_pool(@owner.connection_specification_name, role: :reading, shard: :default)
    end
    @owner&.remove_connection
    self.class.send(:remove_const, :Models) if @models
    self.class.send(:remove_const, :Queries) if @queries
    if @pg
      @pg.exec("SET client_min_messages TO warning; DROP SCHEMA IF EXISTS #{@schema} CASCADE").clear
      @pg.close
    end
  end

  def test_projects_already_read_keyed_rows_without_rechecking_metadata_or_running_sql
    query = @queries.const_set(:Related, @queries.many(<<~SQL).index_by(:item_id).skip_if_empty(:ids))
      SELECT id AS item_id, label, lock_version, 42 AS extra FROM #{@schema}.items
      WHERE id = ANY(:ids) ORDER BY id
    SQL
    query.row { def to_h = raise("projection converted a row to a hash") }
    projection = Qsql::Rails.project(query, @item.name, columns: { id: :item_id })
    refute projection.prepared?
    empty = {}
    assert_same empty, projection.transform_values!(empty)
    assert_match(/metadata is not prepared/, assert_raises(Qsql::DefinitionError) do
      projection.transform_values!(1 => nil)
    end.message)
    boot_queries
    assert projection.prepared?

    finds = []
    @item.after_find { finds << id }
    events = []
    listener = Qsql.subscribe { |event| events << event.label }
    rows = query.call(@db, ids: [1, 2])
    assert_equal [query.label], events
    assert_kind_of Qsql::Row, rows.fetch(1)
    pool = @item.connection_pool
    refute pool.active_connection?
    guards = [[pool, :checkout], [@item, :schema_cache], [@item, :columns_hash], [query.row_class, :column_types]]
    guards.each do |object, method|
      object.define_singleton_method(method) { |*| raise "prepared projection called #{method}" }
    end
    orig_pool = @item.method(:connection_pool)
    pool_lookups = 0
    @item.define_singleton_method(:connection_pool) do
      pool_lookups += 1
      orig_pool.call
    end
    begin
      2.times do
        batch = rows.dup
        before = pool_lookups
        result = projection.transform_values!(batch)
        assert_same batch, result
        assert_equal before + 1, pool_lookups
        assert_equal [1, 2], result.keys
        assert_equal [[1, "first", 0], [2, "second", 3]], result.values.map { |record| [record.id, record.label, record.lock_version] }
        assert result.values.all? { |record| record.instance_of?(@item) && record.persisted? && !record.changed? }
      end
      assert_equal [1, 2, 1, 2], finds
      assert_equal [query.label], events
    ensure
      guards.each { |object, method| object.singleton_class.remove_method(method) }
      @item.singleton_class.remove_method(:connection_pool)
    end
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def test_rejects_non_indexed_sources_before_registration
    unkeyed = @queries.const_set(:Unkeyed, @queries.many("SELECT 1 AS id"))
    grouped = @queries.const_set(:Grouped, @queries.many("SELECT 1 AS id").group_by(:id))
    [nil, unkeyed, grouped, unkeyed.with].each do |source|
      assert_match(/requires a qsql \.index_by query/, assert_raises(ArgumentError) do
        Qsql::Rails.project(source, @item)
      end.message)
    end
    assert_nil unkeyed.hydrations
    assert_nil grouped.hydrations
  end

  def test_rejects_a_typed_row_from_a_different_query_even_if_the_columns_match
    query = @queries.const_set(:Related, @queries.many(<<~SQL).index_by(:id).optional(:limited, limit: "LIMIT 1"))
      SELECT id, label, lock_version FROM #{@schema}.items ORDER BY id /*limit*/
    SQL
    projection = Qsql::Rails.project(query, @item).prepare!(@db)
    rows = query.variant(:limited).call(@db)
    assert_equal 1, projection.transform_values!(rows).fetch(1).id
    other = declare(:Other).call(@db)
    assert_equal query.row_class.column_types, other.fetch(1).class.column_types
    assert_match(/expected a qsql row from .*::Related/, assert_raises(ArgumentError) { projection.transform_values!(other) }.message)
    assert_raises(ArgumentError) { projection.transform_values!(1 => { id: 1 }) }
    assert_raises(ArgumentError) { projection.transform_values!(1 => nil) }
    assert_raises(ArgumentError) { projection.transform_values!(nil) }
  end

  def test_checks_model_columns_aliases_and_types_at_prepare_and_required_values_at_call
    missing = declare(:Missing, "id, label")
    wrong_type = declare(:WrongType, "id::text AS id, label, lock_version")
    full = declare(:Full)
    [
      [missing, nil, /missing column "lock_version"/],
      [wrong_type, nil, /expected bigint/],
      [full, { unknown: :id }, /unknown model columns unknown/],
      [full, { id: :label }, /needs a distinct row column/]
    ].each do |query, columns, message|
      projection = Qsql::Rails.project(query, @item, columns:)
      assert_match message, assert_raises(Qsql::DefinitionError) { projection.prepare!(@db) }.message
      refute projection.prepared?
    end

    query = declare(:NullVersion, "id, label, NULL::integer AS lock_version")
    projection = Qsql::Rails.project(query, @item).prepare!(@db)
    @item.after_find { raise "find callback ran before checking required values" }
    assert_match(/lock_version.*must not be NULL/, assert_raises(ArgumentError) do
      projection.transform_values!(query.call(@db))
    end.message)
  end

  def test_an_error_leaves_earlier_values_converted_in_place
    query = declare(:BadSecondRow, 'id, label, CASE WHEN id = 2 THEN NULL::integer ELSE lock_version END AS lock_version')
    projection = Qsql::Rails.project(query, @item).prepare!(@db)
    rows = query.call(@db)
    second = rows.fetch(2)
    finds = []
    @item.after_find { finds << id }

    assert_match(/lock_version.*must not be NULL/, assert_raises(ArgumentError) { projection.transform_values!(rows) }.message)
    assert_instance_of @item, rows.fetch(1)
    assert_same second, rows.fetch(2)
    assert_equal [1], finds
  end

  def test_readiness_is_pool_specific_and_preparing_another_role_keeps_the_original
    query = declare(:Related)
    projection = Qsql::Rails.project(query, @item).prepare!(@db)
    rows = query.call(@db)
    @reading_pool = @owner.connects_to(database: { reading: @options }).fetch(0)
    @owner.connected_to(role: :reading) do
      assert_same @reading_pool, @item.connection_pool
      refute projection.prepared?
      assert_match(/not prepared for the current Active Record pool/, assert_raises(Qsql::DefinitionError) do
        projection.transform_values!(rows.dup)
      end.message)
      refute @reading_pool.connected?
      assert_same projection, projection.prepare!
      assert projection.prepared?
      refute @reading_pool.active_connection?
      assert_equal 1, projection.transform_values!(rows.dup).fetch(1).id
    end
    assert projection.prepared?
    assert_equal 1, projection.transform_values!(rows.dup).fetch(1).id
  end

  private

  def declare(name, select = "id, label, lock_version")
    @queries.const_set(name, @queries.many("SELECT #{select} FROM #{@schema}.items ORDER BY id").index_by(:id))
  end

  def boot_queries
    existing = Qsql.queries.dup
    Qsql.queries.replace(existing - @original_queries)
    Qsql.boot!(@db)
    Qsql::Rails.prepare_hydrations!
  ensure
    Qsql.queries.replace(existing)
  end
end
