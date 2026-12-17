# frozen_string_literal: true

require "minitest/autorun"
require "active_record"
require "qsql"
require "qsql/rails/hydration"

class QsqlRailsHydrationTest < Minitest::Test
  def setup
    @original_queries = Qsql.queries
    @schema = "qsql_hydration_#{Process.pid}_#{object_id}"
    @pg = PG.connect(*[ENV["DATABASE_URL"]].compact)
    @pg.exec(<<~SQL).clear
      CREATE SCHEMA #{@schema};
      CREATE TYPE #{@schema}.mood AS ENUM ('ok', 'sad');
      CREATE TABLE #{@schema}.parents (
        id bigint PRIMARY KEY, type text, label text NOT NULL,
        mood #{@schema}.mood NOT NULL, lock_version integer NOT NULL DEFAULT 0
      );
      CREATE TABLE #{@schema}.children (
        id bigint PRIMARY KEY, parent_id bigint, label text NOT NULL
      );
      INSERT INTO #{@schema}.parents (id, type, label, mood) VALUES
        (1, 'QsqlRailsHydrationTest::Models::SpecialParent', 'with children', 'ok'),
        (2, NULL, 'without children', 'sad');
      INSERT INTO #{@schema}.children VALUES (10, 1, 'a'), (11, 1, 'b'), (12, NULL, 'orphan');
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
    @parent = @models.const_set(:Parent, Class.new(@owner))
    @child = @models.const_set(:Child, Class.new(@owner))
    @models.const_set(:SpecialParent, Class.new(@parent))
    @parent.table_name = "#{@schema}.parents"
    @child.table_name = "#{@schema}.children"
    @parent.has_many :children, class_name: @child.name, foreign_key: :parent_id
    @parent.has_one :favorite, class_name: @child.name, foreign_key: :parent_id
    @child.belongs_to :parent, class_name: @parent.name, optional: true
    @queries = self.class.const_set(:Queries, Module.new { extend Qsql::Queries })
  end

  def teardown
    Qsql.replace_queries(@original_queries)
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

  def test_prepared_hydration_preserves_typed_rows_and_loads_associations_without_a_rails_checkout
    children = declare(:Children, :many, <<~SQL)
      SELECT id AS child_key, parent_id AS fk, label FROM #{@schema}.children
      WHERE parent_id = ANY(:parent_ids) AND label <> :excluded ORDER BY id
    SQL
    favorites = declare(:Favorites, :many, <<~SQL)
      SELECT DISTINCT ON (parent_id) id, parent_id, label FROM #{@schema}.children
      WHERE parent_id = ANY(:parent_ids) ORDER BY parent_id, id
    SQL
    # The select/variant shape is fixed; the child's extra bind comes from the parent.
    parents = declare(:FilteredParents, :many, <<~SQL).optional(:limited, predicate: "WHERE id <= :max")
      SELECT id AS parent_key, type, label, mood, lock_version
      FROM (SELECT * FROM #{@schema}.parents WHERE label <> :excluded) parents
      /*predicate*/ ORDER BY id
    SQL
    parents.has_many(:selected_children, children, key: :parent_key, foreign_key: :fk)
           .has_many(:favorite, favorites, key: :parent_key, foreign_key: :parent_id)
    typed = parents.variant(:limited).with(:selected_children, :favorite)
    hydrated = Qsql::Rails.hydrate(typed, @parent.name, columns: { id: :parent_key }, associations: {
      selected_children: { as: :children, columns: { id: :child_key, parent_id: :fk } }
    })

    assert_match(/metadata is not prepared/, assert_raises(Qsql::DefinitionError) { hydrated.call(@db, max: 2, excluded: "b") }.message)
    # Avoid compiling the unrelated test fixtures that other files register.
    boot_queries
    pool = @owner.connection_pool
    refute pool.active_connection?
    pool.define_singleton_method(:checkout) { |*| raise "first hydration checked out an AR connection" }
    begin
      events = []
      listener = Qsql.subscribe { |event| events << event.label }
      rows = hydrated.call(@db, max: 2, excluded: "b")
      assert_equal [parents.variant(:limited).label, children.label, favorites.label].sort, events.sort
      first, second = rows
      assert_instance_of @models::SpecialParent, first
      assert first.persisted?
      refute first.changed?
      assert_equal [1, "ok", 0], [first.id, first.mood, first.lock_version]
      assert first.association(:children).loaded?
      assert_equal [[10, 1, "a"]], first.children.map { |child| [child.id, child.parent_id, child.label] }
      assert first.association(:favorite).loaded?
      assert_equal 10, first.favorite.id
      assert second.association(:children).loaded?
      assert_empty second.children
      assert second.association(:favorite).loaded?
      assert_nil second.favorite
      assert_empty hydrated.call(@db, max: 0, excluded: "b")

      row = typed.call(@db, max: 1, excluded: "b").first
      assert_kind_of Qsql::Row, row
      assert_kind_of Qsql::Row, row.selected_children.first
      assert_equal 10, row.selected_children.first.child_key
      assert_raises(Qsql::NotLoaded) { parents.call(@db, excluded: "b").first.selected_children }
    ensure
      Qsql.unsubscribe(listener) if listener
      pool.singleton_class.remove_method(:checkout)
    end
    assert first.update!(label: "written with AR")
    refute first.changed?
    assert_equal 1, first.lock_version
    assert_equal "written with AR", @parent.find(1).label
  end

  def test_explicit_reading_role_preparation_does_not_replace_the_writing_projection
    query = declare(:Parent, :one, "SELECT * FROM #{@schema}.parents WHERE id = :id")
    hydrated = Qsql::Rails.hydrate(query, @parent).prepare!(@db)
    assert_equal "sad", hydrated.call(@db, id: 2).mood

    @reading_pool = @owner.connects_to(database: { reading: @options }).fetch(0)
    @owner.connected_to(role: :reading) do
      assert_same @reading_pool, @parent.connection_pool
      assert_match(/not prepared for the current Active Record pool/, assert_raises(Qsql::DefinitionError) do
        hydrated.call(@db, id: 2)
      end.message)
      hydrated.prepare!
      refute @reading_pool.active_connection?
      @reading_pool.define_singleton_method(:checkout) { |*| raise "hydration checked out an AR reading connection" }
      begin
        assert_equal "ok", hydrated.call(@db, id: 1).mood
      ensure
        @reading_pool.singleton_class.remove_method(:checkout)
      end
    end

    assert_equal "sad", hydrated.call(@db, id: 2).mood
  end

  def test_one_nullable_belongs_to_and_wrong_single_cardinality
    children = declare(:Child, :one, "SELECT id, parent_id, label FROM #{@schema}.children WHERE id = :id")
    parents = declare(:LookupParents, :many, "SELECT * FROM #{@schema}.parents WHERE id = ANY(:ids)")
    children.has_many(:owners, parents, key: :parent_id, foreign_key: :id)
    hydrated = Qsql::Rails.hydrate(children.with(:owners), @child, associations: { owners: :parent }).prepare!(@db)
    assert_nil hydrated.call(@db, id: 999)
    orphan = hydrated.call(@db, id: 12)
    assert orphan.association(:parent).loaded?
    assert_nil orphan.parent
    assert_equal 1, hydrated.call(@db, id: 10).parent.id

    parent = declare(:Parent, :one, "SELECT * FROM #{@schema}.parents WHERE id = :id")
    many = declare(:LookupChildren, :many, "SELECT * FROM #{@schema}.children WHERE parent_id = ANY(:ids)")
    parent.has_many(:favorite, many, foreign_key: :parent_id)
    favorite = Qsql::Rails.hydrate(parent.with(:favorite), @parent).prepare!(@db)
    assert_match(/returned multiple rows/, assert_raises(Qsql::Error) { favorite.call(@db, id: 1) }.message)
  end

  def test_rejects_bad_projections_nulls_plucks_and_mismatched_association_keys
    callbacks = []
    @parent.after_find { callbacks << id }
    missing = declare(:Missing, :one, "SELECT id FROM #{@schema}.parents")
    assert_match(/missing column/, assert_raises(Qsql::DefinitionError) do
      Qsql::Rails.hydrate(missing, @parent).prepare!(@db)
    end.message)
    wrong_type = declare(:WrongType, :one, "SELECT id::text AS id, type, label, mood, lock_version FROM #{@schema}.parents")
    assert_match(/expected bigint/, assert_raises(Qsql::DefinitionError) do
      Qsql::Rails.hydrate(wrong_type, @parent).prepare!(@db)
    end.message)
    null_version = declare(:NullVersion, :one, "SELECT id, type, label, mood, NULL::integer AS lock_version FROM #{@schema}.parents WHERE id = 2")
    invalid = Qsql::Rails.hydrate(null_version, @parent).prepare!(@db)
    assert_match(/lock_version.*must not be NULL/, assert_raises(ArgumentError) { invalid.call(@db) }.message)
    assert_empty callbacks

    parents = declare(:BadEdges, :many, "SELECT * FROM #{@schema}.parents")
    children = declare(:BadChildren, :many, "SELECT * FROM #{@schema}.children WHERE id = ANY(:ids)")
    parents.has_many(:labels, children, foreign_key: :id, pluck: :label)
           .has_many(:children, children, foreign_key: :id)
    assert_match(/plucked association/, assert_raises(Qsql::DefinitionError) do
      Qsql::Rails.hydrate(parents.with(:labels), @parent, associations: { labels: :children }).prepare!(@db)
    end.message)
    assert_match(/must join the projected Active Record keys/, assert_raises(Qsql::DefinitionError) do
      Qsql::Rails.hydrate(parents.with(:children), @parent).prepare!(@db)
    end.message)
  end

  def test_instantiate_reads_decoded_ivars_even_when_row_overrides_to_h_and_hydration_tracks_prepared_state
    parent = declare(:CustomToH, :one, "SELECT * FROM #{@schema}.parents WHERE id = :id").row do
      def to_h = raise("to_h must not be called by instantiate")
    end
    row = parent.call(@db, id: 1)
    record = Qsql::Rails.instantiate(@parent, row)
    assert_equal 1, record.id
    assert_equal "with children", record.label

    hydrated = Qsql::Rails.hydrate(parent, @parent)
    refute hydrated.prepared?
    hydrated.prepare!(@db)
    assert hydrated.prepared?
    @reading_pool = @owner.connects_to(database: { reading: @options }).fetch(0)
    @owner.connected_to(role: :reading) do
      refute hydrated.prepared?
      hydrated.prepare!(@db)
      assert hydrated.prepared?
    end
    assert hydrated.prepared?
  end

  def test_hydration_checks_rails_pool_provenance_when_db_policy_exposes_rails_pool
    parent = declare(:ProvenanceParent, :one, "SELECT * FROM #{@schema}.parents WHERE id = :id")
    hydrated = Qsql::Rails.hydrate(parent, @parent).prepare!(@db)
    @reading_pool = @owner.connects_to(database: { reading: @options }).fetch(0)
    @owner.connected_to(role: :reading) { hydrated.prepare! }

    policy_class = Struct.new(:rails_pool)
    pool_stub = Struct.new(:db_config, :role, :shard)
    events = []
    listener = Qsql.subscribe { |event| events << event.label }

    sibling_owner = @models.const_set(:SiblingBase, Class.new(ActiveRecord::Base))
    sibling_owner.abstract_class = true
    sibling_owner.establish_connection(@options)

    other_db_owner = @models.const_set(:OtherDbBase, Class.new(ActiveRecord::Base))
    other_db_owner.abstract_class = true
    other_db_owner.establish_connection(@options.merge(schema_search_path: @schema))

    begin
      # Fast path: identical pool object.
      writing_pool = @parent.connection_pool
      @db.policy = policy_class.new(writing_pool)
      assert_equal 1, hydrated.call(@db, id: 1).id

      # Distinct pool object with identical db_config, role and shard is accepted.
      refute_same writing_pool, sibling_owner.connection_pool
      @db.policy = policy_class.new(sibling_owner.connection_pool)
      assert_equal 1, hydrated.call(@db, id: 1).id

      same_tuple_pool = pool_stub.new(writing_pool.db_config, writing_pool.role, writing_pool.shard)
      @db.policy = policy_class.new(same_tuple_pool)
      assert_equal 1, hydrated.call(@db, id: 1).id

      # Different role is rejected before SQL.
      @owner.connected_to(role: :reading) do
        @db.policy = policy_class.new(writing_pool)
        before = events.size
        error = assert_raises(Qsql::Error) { hydrated.call(@db, id: 1) }
        assert_includes error.message, "different Active Record pool"
        assert_equal before, events.size, "provenance guard must fail before executing SQL"

        @db.policy = policy_class.new(@reading_pool)
        assert_equal 1, hydrated.call(@db, id: 1).id
      end

      # Different shard (even with identical db_config and role) is rejected before SQL.
      other_shard_pool = pool_stub.new(@parent.connection_pool.db_config, @parent.connection_pool.role, :shard_two)
      @db.policy = policy_class.new(other_shard_pool)
      before = events.size
      error = assert_raises(Qsql::Error) { hydrated.call(@db, id: 1) }
      assert_includes error.message, "different Active Record pool"
      assert_equal before, events.size

      # Different db_config (even with identical role and shard) is rejected before SQL.
      @db.policy = policy_class.new(other_db_owner.connection_pool)
      before = events.size
      error = assert_raises(Qsql::Error) { hydrated.call(@db, id: 1) }
      assert_includes error.message, "different Active Record pool"
      assert_equal before, events.size

      # No active lease is rejected before SQL.
      @db.policy = policy_class.new(nil)
      before = events.size
      error = assert_raises(Qsql::Error) { hydrated.call(@db, id: 1) }
      assert_includes error.message, "no active Rails lease"
      assert_equal before, events.size
    ensure
      @db.policy = nil
      sibling_owner.remove_connection
      other_db_owner.remove_connection
      Qsql.unsubscribe(listener)
    end
  end

  private

  def declare(name, arity, sql)
    @queries.const_set(name, @queries.public_send(arity, sql))
  end

  def boot_queries
    existing = Qsql.queries
    Qsql.replace_queries(existing - @original_queries)
    Qsql.boot!(@db)
    Qsql::Rails.prepare_hydrations!
  ensure
    Qsql.replace_queries(existing)
  end
end
