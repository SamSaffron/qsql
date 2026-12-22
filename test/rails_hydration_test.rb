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
      CREATE TABLE #{@schema}.accounts (
        id bigint PRIMARY KEY, type text, ip inet, registration_ip inet NOT NULL, ips inet[],
        settings jsonb NOT NULL, payload json, lock_version integer NOT NULL DEFAULT 0
      );
      CREATE TABLE #{@schema}.messages (
        id bigint PRIMARY KEY, account_id bigint NOT NULL, blocks jsonb, meta json NOT NULL
      );
      INSERT INTO #{@schema}.accounts (id, ip, registration_ip, ips, settings, payload) VALUES
        (1, '192.168.1.5/24', '2001:db8::1/64', '{10.0.0.1,NULL,2001:db8::1/64}',
          '{"b": 1, "a": [1, 2.50, "x", null, true], "at": "2026-01-02T03:04:05Z"}', '"123"'),
        (2, NULL, '::ffff:1.2.3.4', '{}', 'null', 'null'),
        (3, '0.0.0.0/0', '10.1.2.3', NULL, '"{\\"a\\": 1}"', '  {"z" : [], "a" : {"n": -0.0, "big": 12345678901234567890}}  ');
      INSERT INTO #{@schema}.messages VALUES
        (10, 1, '[{"type": "button", "text": "hi"}]', '{"k": "v"}'), (11, 1, NULL, 'null'), (12, 2, 'false', '"2026-01-02"');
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
    @account = @models.const_set(:Account, Class.new(@owner))
    @message = @models.const_set(:Message, Class.new(@owner))
    @account.table_name = "#{@schema}.accounts"
    @message.table_name = "#{@schema}.messages"
    @account.has_many :messages, class_name: @message.name, foreign_key: :account_id
    @message.belongs_to :account, class_name: @account.name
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

  def test_running_hydration_ignores_added_columns_and_check_accepts_its_stars
    parents = declare(:StarParents, :many, "SELECT * FROM #{@schema}.parents ORDER BY id")
    children = declare(:StarChildren, :many, "SELECT * FROM #{@schema}.children WHERE parent_id = ANY(:ids) ORDER BY id")
    parents.has_many(:children, children, foreign_key: :parent_id)
    check = -> { Qsql::Check.run(@db, [parents, children]).map(&:status) }
    assert_equal %i[warn warn], check.call
    hydrated = Qsql::Rails.hydrate(parents.with(:children), @parent).prepare!(@db)
    assert_equal %i[ok ok], check.call

    read = -> { hydrated.call(@db).map { |record| [record.attributes, record.children.map(&:attributes)] } }
    before = read.call
    assert_equal [2, 0], before.map { |_, loaded| loaded.size }
    PG.connect(@pg.conninfo_hash.compact) do |deploy|
      deploy.exec(<<~SQL).clear
        ALTER TABLE #{@schema}.parents ADD COLUMN pinned bool NOT NULL DEFAULT true;
        ALTER TABLE #{@schema}.children ADD COLUMN pinned bool NOT NULL DEFAULT true;
      SQL
    end
    2.times { assert_equal before, read.call }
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
      # Fast path: identical pool object (including db.unprepared view).
      writing_pool = @parent.connection_pool
      @db.policy = policy_class.new(writing_pool)
      assert_equal 1, hydrated.call(@db.unprepared, id: 1).id
      assert_empty @db.prepared
      assert_equal 1, hydrated.call(@db, id: 1).id
      assert_equal [parent.pg_name], @db.prepared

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

      # No active lease is rejected before SQL (including through db.unprepared).
      @db.policy = policy_class.new(nil)
      before = events.size
      error = assert_raises(Qsql::Error) { hydrated.call(@db, id: 1) }
      assert_includes error.message, "no active Rails lease"
      assert_equal before, events.size
      error = assert_raises(Qsql::Error) { hydrated.call(@db.unprepared, id: 1) }
      assert_includes error.message, "no active Rails lease"
      assert_equal before, events.size
    ensure
      @db.policy = nil
      sibling_owner.remove_connection
      other_db_owner.remove_connection
      Qsql.unsubscribe(listener)
    end
  end

  def test_json_jsonb_and_inet_hydrate_like_finders_and_track_in_place_changes
    messages = declare(:Messages, :many, <<~SQL)
      SELECT id AS message_id, account_id, blocks, meta FROM #{@schema}.messages
      WHERE account_id = ANY(:account_ids) ORDER BY id
    SQL
    accounts = declare(:Accounts, :many, <<~SQL)
      SELECT id, type, ip AS address, registration_ip, ips, settings, payload, lock_version
      FROM #{@schema}.accounts ORDER BY id
    SQL
    accounts.has_many(:messages, messages, foreign_key: :account_id)
    hydrated = Qsql::Rails.hydrate(accounts.with(:messages), @account.name, columns: { ip: :address },
                                   associations: { messages: { columns: { id: :message_id } } }).prepare!(@db)
    finders = @account.order(:id).to_a
    finder_messages = @message.order(:id).to_a.group_by(&:account_id)
    @owner.connection_pool.release_connection

    records = without_active_record_sql { hydrated.call(@db) }
    assert_equal 3, records.size
    records.zip(finders) do |record, finder|
      assert_same_attributes finder, record
      refute record.changed?
      assert record.association(:messages).loaded?
      assert_equal (finder_messages[record.id] || []).map { |child| canonical(child.attributes) },
                   record.messages.map { |child| canonical(child.attributes) }
      refute record.messages.any?(&:changed?)
    end

    first, second, third = records
    # A finder gives Rails PostgreSQL's text. Equivalent JSON text keeps string scalars and
    # lets Rails parse its own copy; JSON null keeps a finder's raw "null", SQL NULL stays nil.
    assert_equal "123", first.payload
    assert_equal "{\"a\": 1}", third.settings
    assert_equal({ "n" => -0.0, "big" => 12_345_678_901_234_567_890 }, third.payload["a"])
    assert_equal ["null", "null"], [second.settings_before_type_cast, second.payload_before_type_cast]
    assert_equal ["null", "null"], [finders[1].settings_before_type_cast, finders[1].payload_before_type_cast]
    assert_nil first.messages.last.blocks_before_type_cast
    assert_equal "null", first.messages.last.meta_before_type_cast
    assert_equal [false, "2026-01-02"], [second.messages.first.blocks, second.messages.first.meta]
    assert_equal ["192.168.1.0", 24], [first.ip.to_s, first.ip.prefix]
    assert_equal ["2001:db8::", 64, "::ffff:1.2.3.4", 128], [first.registration_ip.to_s, first.registration_ip.prefix,
                                                              second.registration_ip.to_s, second.registration_ip.prefix]
    # Raw inet text is PostgreSQL's, without the host bits that decoding cleared.
    inet_text = ->(record) { [record.ip_before_type_cast, record.registration_ip_before_type_cast, record.ips_before_type_cast] }
    assert_equal ["192.168.1.0/24", "2001:db8::/64", "{10.0.0.1,NULL,2001:db8::/64}"], inet_text.(first)
    assert_equal ["192.168.1.5/24", "2001:db8::1/64", "{10.0.0.1,NULL,2001:db8::1/64}"], inet_text.(finders[0])
    assert_equal [inet_text.(finders[1]), inet_text.(finders[2])], [inet_text.(second), inet_text.(third)]

    # In-place changes are compared with what Rails parsed from the raw value, as after a finder.
    first_finder = finders.first
    [first, first_finder].each do |record|
      record.settings["a"] << "appended"
      record.payload = "123"
      record.ips << IPAddr.new("10.9.9.9")
      record.ip.prefix = 16
      record.ip = record.ip
    end
    assert_equal first_finder.changed.sort, first.changed.sort
    assert_equal %w[ip ips settings], first.changed.sort
    first.messages.first.blocks.first["text"] = "changed"
    assert_equal %w[blocks], first.messages.first.changed
    sql = []
    listener = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| sql << payload[:sql] }
    begin
      first.save!
      first.messages.first.save!
      assert_equal 1, first.lock_version
      third.settings
      refute third.changed?
      count = sql.size
      third.save!
      assert_equal count, sql.size, "saving an unchanged hydrated record must not run SQL"
    ensure
      ActiveSupport::Notifications.unsubscribe(listener)
    end
    refute first.changed?
    stored = @account.find(1)
    assert_equal [1, 2.5, "x", nil, true, "appended"], stored.settings["a"]
    assert_equal ["192.168.0.0", 16], [stored.ip.to_s, stored.ip.prefix]
    assert_equal ["10.0.0.1", nil, "2001:db8::", "10.9.9.9"], stored.ips.map { |ip| ip&.to_s }
    assert_equal "changed", @message.find(10).blocks.first["text"]
  end

  def test_instantiate_converts_aliased_json_and_inet_columns_without_sharing_row_values
    account = declare(:Account, :one, <<~SQL)
      SELECT id AS account_key, type, ip, registration_ip, ips AS addresses, settings AS prefs, payload, lock_version
      FROM #{@schema}.accounts WHERE id = :id
    SQL
    aliases = { id: :account_key, ips: :addresses, settings: :prefs }
    finder = @account.find(1)
    row = account.call(@db, id: 1)
    record = without_active_record_sql { Qsql::Rails.instantiate(@account, row, columns: aliases) }
    assert_same_attributes finder, record
    refute record.changed?
    [record, finder].each do |model|
      model.settings["b"] = 2
      model.ip.prefix = 8 # not tracked in place by Rails' inet type
      model.ips.first.prefix = 8
    end
    assert_equal 1, row.prefs["b"], "a record must not share mutable JSON with the qsql row"
    assert_equal [24, 32], [row.ip.prefix, row.addresses.first.prefix]
    assert_equal %w[ips settings], record.changed.sort
    assert_equal finder.changed.sort, record.changed.sort

    json_null = Qsql::Rails.instantiate(@account, account.call(@db, id: 2), columns: aliases)
    assert_same_attributes @account.find(2), json_null
    assert_equal "null", json_null.settings_before_type_cast
    refute json_null.changed?
  end

  def test_sql_null_in_a_not_null_json_column_is_rejected_and_json_null_is_not
    callbacks = []
    @account.after_find { callbacks << id }
    # A selected column named like an internal field must not affect the JSON null record.
    select = ->(settings) do
      "SELECT id, type, ip, registration_ip, ips, #{settings} AS settings, payload, lock_version, " \
        "-1 AS qsql_json_nulls FROM #{@schema}.accounts WHERE id = 2"
    end
    sql_null = declare(:SqlNull, :one, select.("NULL::jsonb"))
    json_null = declare(:JsonNull, :one, select.("'null'::jsonb"))
    nullable = declare(:Nullable, :one, select.("settings").sub("payload,", "NULL::json AS payload,"))

    rejected = Qsql::Rails.hydrate(sql_null, @account).prepare!(@db)
    assert_match(/Account#settings: row column "settings" must not be NULL/, assert_raises(ArgumentError) { rejected.call(@db) }.message)
    row = sql_null.call(@db)
    assert_equal(-1, row.qsql_json_nulls)
    assert_match(/must not be NULL/, assert_raises(ArgumentError) { Qsql::Rails.instantiate(@account, row) }.message)
    assert_empty callbacks

    [Qsql::Rails.hydrate(json_null, @account).prepare!(@db).call(@db), Qsql::Rails.instantiate(@account, json_null.call(@db))].each do |record|
      assert_nil record.settings
      assert_equal "null", record.settings_before_type_cast
      assert_equal "null", record.payload_before_type_cast
    end
    [Qsql::Rails.hydrate(nullable, @account).prepare!(@db).call(@db), Qsql::Rails.instantiate(@account, nullable.call(@db))].each do |record|
      assert_nil record.payload
      assert_nil record.payload_before_type_cast
    end
    assert_equal [2, 2, 2, 2], callbacks
  end

  def test_inet_raw_text_is_postgresql_output_for_every_compressed_form
    random = Random.new(20_261_219)
    ips = %w[0.0.0.0/0 255.255.255.255 10.1.2.3/31 :: ::/0 ::1 1:: ::2:3 ::1:0 ::ffff:1.2.3.4 ::1.2.3.4 ::ffff:0.0.0.0
             ::ffff:0:1 ::fffe:1.2.3.4 ::ffff:1:0:0 1:0:0:2:3:0:0:4 1:0:2:0:3:0:4:0 0:1:0:0:0:0:0:0 fe80::/10
             1:2:3:4:5:6:7:8 ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff].map { |text| IPAddr.new(text) }
    2000.times do
      ips << if random.rand < 0.3
        IPAddr.new(random.rand(1 << 32), Socket::AF_INET).mask(random.rand < 0.5 ? 32 : random.rand(33))
      else
        # Many zero words, so runs of each length and position occur.
        words = Array.new(8) { (draw = random.rand) < 0.45 ? 0 : draw < 0.5 ? 0xffff : random.rand(0x10000) }
        IPAddr.new(words.inject(0) { |address, word| address << 16 | word }, Socket::AF_INET6)
              .mask(random.rand < 0.5 ? 128 : random.rand(129))
      end
    end
    # format('%s') is PostgreSQL's output text, which a finder hands to Rails.
    addresses = declare(:Addresses, :many, <<~SQL)
      SELECT t::inet AS ip, format('%s', t::inet) AS text
      FROM unnest(:texts::text[]) WITH ORDINALITY AS u(t, n) ORDER BY n
    SQL
    rows = addresses.call(@db, texts: ips.map { |ip| "#{ip}/#{ip.prefix}" })
    mismatches = rows.zip(ips).filter_map do |row, ip|
      raw = Qsql::Rails.__send__(:inet_raw, row.ip)
      parsed = IPAddr.new(raw)
      [row.text, raw] unless raw == row.text && parsed.eql?(ip) && parsed.prefix == ip.prefix
    end
    assert_equal 2021, rows.size
    assert mismatches.empty?, "#{mismatches.size} [PostgreSQL, qsql] inet texts differ, e.g. #{mismatches.first(3).inspect}"

    arrays = declare(:AddressArrays, :many, <<~SQL)
      SELECT t::inet[] AS ips, format('%s', t::inet[]) AS text
      FROM unnest(:texts::text[]) WITH ORDINALITY AS u(t, n) ORDER BY n
    SQL
    texts = ["{}", "{NULL}", "{10.0.0.1,NULL,::ffff:1.2.3.0/120}", "{{10.0.0.0/8,::},{NULL,fe80::/10}}"]
    assert_equal texts, arrays.call(@db, texts:).map { |row| Qsql::Rails.__send__(:inet_array_raw, row.ips) }
    assert_equal texts, arrays.call(@db, texts:).map(&:text)
  end

  def test_json_and_inet_need_builtin_columns_and_active_record_types
    @pg.exec(<<~SQL).clear
      CREATE DOMAIN #{@schema}.document AS jsonb;
      CREATE TABLE #{@schema}.documents (id bigint PRIMARY KEY, body #{@schema}.document);
      CREATE TABLE #{@schema}.tag_lists (id bigint PRIMARY KEY, tags jsonb[]);
      CREATE TABLE #{@schema}.networks (id bigint PRIMARY KEY, net cidr);
    SQL
    # PostgreSQL describes a domain column by its base type, never Rails' domain OID.
    [[:Document, "documents", /Document#body: row column "body" has PostgreSQL type 3802; expected .*document/],
     [:TagList, "tag_lists", /TagList#tags: hydration does not support jsonb\[\]/],
     [:Network, "networks", /Network#net: hydration does not support cidr/]].each do |name, table, message|
      model = @models.const_set(name, Class.new(@owner))
      model.table_name = "#{@schema}.#{table}"
      query = declare(:"#{name}Row", :one, "SELECT * FROM #{@schema}.#{table}")
      assert_match message, assert_raises(Qsql::DefinitionError) { Qsql::Rails.hydrate(query, model).prepare!(@db) }.message
    end

    full = "SELECT * FROM #{@schema}.accounts WHERE id = 1"
    custom = @models.const_set(:CustomAccount, Class.new(@owner))
    custom.table_name = @account.table_name
    custom.attribute :payload, :string
    query = declare(:Custom, :one, full)
    assert_match(/CustomAccount#payload: hydration supports json only with Active Record's own attribute type/,
                 assert_raises(Qsql::DefinitionError) { Qsql::Rails.hydrate(query, custom).prepare!(@db) }.message)
    assert_match(/own attribute type/, assert_raises(ArgumentError) { Qsql::Rails.instantiate(custom, query.call(@db)) }.message)

    normalized = @models.const_set(:NormalizedAccount, Class.new(@owner))
    normalized.table_name = @account.table_name
    normalized.normalizes :ip, with: ->(ip) { ip }
    assert_match(/NormalizedAccount#ip: hydration supports inet only/, assert_raises(ArgumentError) do
      Qsql::Rails.instantiate(normalized, query.call(@db))
    end.message)

    # Rails chooses the STI class per row, so loaded subclasses are checked as well.
    special = @models.const_set(:SpecialAccount, Class.new(@account))
    special.attribute :ips, :string
    assert_match(/SpecialAccount#ips: hydration supports inet\[\] only/, assert_raises(Qsql::DefinitionError) do
      Qsql::Rails.hydrate(declare(:Sti, :one, full), @account).prepare!(@db)
    end.message)
    special.attribute :ips, :inet, array: true
    # Active Record's json type also reads a jsonb column the same way.
    @account.attribute :settings, :json
    record = Qsql::Rails.hydrate(declare(:Declared, :one, full), @account).prepare!(@db).call(@db)
    assert_equal [1, 2.5, "x", nil, true], record.settings["a"]
  end

  def test_json_values_rails_could_not_read_from_equivalent_text_fail_closed
    parse_json_times, zone = ActiveSupport.parse_json_times, Time.zone
    @pg.exec(<<~SQL).clear
      UPDATE #{@schema}.accounts SET payload = '1e400' WHERE id = 1;
      UPDATE #{@schema}.accounts SET payload = '[1e400]' WHERE id = 2;
      UPDATE #{@schema}.accounts SET payload = '#{'[' * 100}"deep"#{']' * 100}' WHERE id = 3;
    SQL
    query = declare(:Payloads, :many, "SELECT * FROM #{@schema}.accounts WHERE id = ANY(:ids) ORDER BY id")
    hydrated = Qsql::Rails.hydrate(query, @account).prepare!(@db)
    # A top-level number passes through unchanged, as Rails' JSON type returns it.
    assert_equal Float::INFINITY, hydrated.call(@db, ids: [1]).first.payload
    assert_equal Float::INFINITY, @account.find(1).payload
    assert_match(/Account#payload: cannot pass this JSON value to Active Record as JSON text/,
                 assert_raises(ArgumentError) { hydrated.call(@db, ids: [2]) }.message)
    deep = hydrated.call(@db, ids: [3]).first
    assert_same_attributes @account.find(3), deep

    # Rails, not qsql, applies ActiveSupport.parse_json_times to the JSON text.
    @pg.exec("UPDATE #{@schema}.accounts SET payload = (SELECT settings FROM #{@schema}.accounts WHERE id = 1)::json WHERE id = 3").clear
    ActiveSupport.parse_json_times = true
    Time.zone = "UTC"
    record, finder = hydrated.call(@db, ids: [3]).first, @account.find(3)
    assert_kind_of ActiveSupport::TimeWithZone, finder.payload["at"]
    assert_same_attributes finder, record
  ensure
    ActiveSupport.parse_json_times = parse_json_times
    Time.zone = zone
  end

  private

  def declare(name, arity, sql)
    @queries.const_set(name, @queries.public_send(arity, sql))
  end

  # Compare values with their classes, Hash key order and IPAddr prefixes (IPAddr#== ignores the prefix).
  def canonical(value)
    case value
    when IPAddr then [:ip, value.family, value.to_s, value.prefix]
    when Array then value.map { |item| canonical(item) }
    when Hash then value.map { |key, item| [key, canonical(item)] }
    else [value.class, value]
    end
  end

  def assert_same_attributes(expected, actual)
    assert_instance_of expected.class, actual
    assert actual.persisted?
    assert_equal canonical(expected.attributes), canonical(actual.attributes)
  end

  def without_active_record_sql
    sql = []
    listener = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| sql << payload[:sql] }
    pool = @owner.connection_pool
    pool.define_singleton_method(:checkout) { |*| raise "hydration checked out an Active Record connection" }
    yield.tap { assert_empty sql }
  ensure
    pool.singleton_class.remove_method(:checkout) if pool&.singleton_class&.method_defined?(:checkout, false)
    ActiveSupport::Notifications.unsubscribe(listener) if listener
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
