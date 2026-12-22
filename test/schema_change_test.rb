# frozen_string_literal: true

require_relative "test_helper"

# Migrations run while processes that compiled against the old schema keep serving requests.
class SchemaChangeTest < QsqlTest
  MODES = {
    named: ->(db, query, **binds) { query.call(db, **binds) },
    unnamed: ->(db, query, **binds) { query.call(db.unprepared, **binds) },
    pipeline: ->(db, query, **binds) { db.pipeline { |p| p.call(query, **binds) }.value },
    unnamed_pipeline: ->(db, query, **binds) { db.pipeline { |p| p.unprepared.call(query, **binds) }.value }
  }.freeze
  SHOUT = "SELECT i.*, upper(i.title) AS shout FROM drift_items i ORDER BY i.id"
  INSERT = "INSERT INTO drift_items (id, title) VALUES (:id, :title) RETURNING *"

  def setup
    @connections = []
    migrate <<~SQL
      SET client_min_messages = warning;
      DROP TABLE IF EXISTS drift_items, drift_notes, drift_names;
      CREATE TABLE drift_items (id int PRIMARY KEY, title varchar(20) NOT NULL, meta jsonb);
      CREATE TABLE drift_notes (id int PRIMARY KEY, item_id int NOT NULL, body text NOT NULL);
      CREATE TABLE drift_names (name text NOT NULL);
      INSERT INTO drift_items VALUES (1, 'one', 'null'), (2, 'two', NULL);
      INSERT INTO drift_notes VALUES (10, 1, 'a'), (11, 1, 'b');
      INSERT INTO drift_names VALUES ('ann'), ('bob');
    SQL
  end

  def teardown
    @connections.each { |connection| connection.pg.finish unless connection.pg.finished? }
    migrate "DROP TABLE IF EXISTS drift_items, drift_notes, drift_names"
  end

  def test_every_result_shape_ignores_added_columns
    q = queries do
      const_set(:Rows, many(SHOUT))
      const_set(:First, one(SHOUT))
      const_set(:ById, many(SHOUT).index_by(:id))
      const_set(:ByShout, many(SHOUT).group_by(:shout))
      const_set(:Tuples, tuples(SHOUT))
      const_set(:Custom, many(SHOUT).custom_plan)
      const_set(:Names, column("SELECT * FROM drift_names ORDER BY name"))
      const_set(:Name, value("SELECT * FROM drift_names ORDER BY name"))
      const_set(:Rename, exec("UPDATE drift_names SET name = name"))
    end
    plain = lambda do |value|
      case value
      when Qsql::Row then [value.to_h, value.__send__(:qsql_json_null?, 2)]
      when Hash then value.transform_values(&plain)
      when Array then value.map(&plain)
      else value
      end
    end
    read = lambda do |connection|
      MODES.transform_values do |call|
        q.constants.sort.to_h { |name| [name, plain.call(call.call(connection, q.const_get(name)))] }
      end
    end

    warm = connection
    before = read.call(warm)
    one = { id: 1, title: "one", meta: nil, shout: "ONE" }
    assert_equal [one, true], before[:named][:First]
    assert_equal ["ann", %w[ann bob], 2], before[:named].values_at(:Name, :Names, :Rename)

    # The new columns land before :shout, so every later position moves.
    migrate <<~SQL
      ALTER TABLE drift_items ADD COLUMN pinned bool NOT NULL DEFAULT true, ADD COLUMN tags jsonb DEFAULT '[]';
      ALTER TABLE drift_names ADD COLUMN created_at timestamptz DEFAULT now();
    SQL
    [warm, warm, connection, connection(prepare: false)].each do |running|
      assert_equal before, read.call(running)
    end
    assert_equal %w[id title meta shout], q::Rows.columns.map(&:name)
  end

  def test_load_plans_ignore_added_columns_in_parents_and_children
    q = queries do
      const_set(:Items, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Notes, many("SELECT * FROM drift_notes WHERE item_id = ANY(:ids) ORDER BY id"))
      self::Items.has_many(:notes, self::Notes, foreign_key: :item_id)
      self::Items.has_many(:bodies, self::Notes, foreign_key: :item_id, pluck: :body)
    end
    read = lambda do |connection|
      [q::Items.with(:notes, :bodies).call(connection).map { |row| [row.id, row.notes.map(&:to_h), row.bodies] },
       q::Items.with(:bodies).call(connection.unprepared).map(&:bodies)]
    end
    warm = connection
    before = read.call(warm)
    assert_equal [%w[a b], []], before.last
    migrate "ALTER TABLE drift_items ADD COLUMN a int; ALTER TABLE drift_notes ADD COLUMN b int, ADD COLUMN c int"
    [warm, connection].each { |running| assert_equal before, read.call(running) }
  end

  def test_wider_integers_and_text_still_read_as_the_same_ruby_values
    q = queries do
      const_set(:Listed, many("SELECT id, title, ARRAY[id] AS ids FROM drift_items WHERE id >= :from ORDER BY id"))
      const_set(:Star, many("SELECT * FROM drift_items WHERE id >= :from ORDER BY id"))
    end
    read = ->(running, from) { MODES.values.flat_map { |call| [q::Listed, q::Star].map { |query| call.call(running, query, from:).map(&:to_h) } } }
    warm = connection
    before = read.call(warm, 1)
    migrate "ALTER TABLE drift_items ALTER COLUMN id TYPE bigint, ALTER COLUMN title TYPE text"
    [warm, connection].each { |running| assert_equal before, read.call(running, 1) }

    migrate "INSERT INTO drift_items VALUES (#{2**40}, 'a title that varchar(20) would have refused')"
    fresh = connection
    assert_equal [2**40, "a title that varchar(20) would have refused", [2**40]], q::Listed.call(fresh, from: 2).last.to_h.values
    assert_equal 2**40, fresh.unprepared.pipeline { |p| p.call(q::Star, from: 2) }.value.last.id
  end

  def test_a_stale_write_runs_exactly_once
    q = queries do
      const_set(:Insert, one(INSERT))
      const_set(:Bump, many("UPDATE drift_items SET id = id + 100 WHERE id = :id RETURNING *"))
    end
    warm = connection
    MODES.each_value.with_index { |call, i| call.call(warm, q::Insert, id: 10 + i, title: "before") }
    q::Bump.call(warm, id: 10)
    migrate "ALTER TABLE drift_items ADD COLUMN pinned bool NOT NULL DEFAULT true"
    [warm, connection].each_with_index do |running, c|
      MODES.each_value.with_index do |call, i|
        id = 20 + 10 * c + i
        assert_equal({ id:, title: "after", meta: nil }, call.call(running, q::Insert, id:, title: "after").to_h)
      end
    end
    assert_equal [120], q::Bump.call(warm, id: 20).map(&:id)
    assert_equal 1, count("id = 120")
    assert_equal 8, count("title = 'after'")
  end

  def test_an_open_transaction_fails_at_most_once_for_each_stale_statement
    q = queries do
      const_set(:Star, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Insert, one(INSERT))
    end
    [:named, :pipeline].each do |mode|
      call = MODES.fetch(mode)
      warm = connection
      call.call(warm, q::Star)
      migrate "ALTER TABLE drift_items ADD COLUMN #{mode}_extra int"
      failures = 0
      begin
        rows = warm.transaction { [q::Insert.call(warm, id: 50, title: "in"), call.call(warm, q::Star)].last }
      rescue PG::FeatureNotSupported, Qsql::PipelineError => error
        assert_match(/cached plan must not change result type/, error.message)
        assert_equal PG::PQTRANS_IDLE, warm.pg.transaction_status
        assert_equal 0, count("id = 50"), "the failed transaction must roll back"
        (failures += 1) <= 2 ? retry : raise
      end
      assert_equal [1, 2, 50], rows.map(&:id)
      # Insert was new to this connection, though a pooler's backend can have a stale one from another client.
      assert_equal 1, failures unless pooled?
      migrate "DELETE FROM drift_items WHERE id = 50"
    end
  end

  def test_columns_are_checked_before_a_write_runs
    q = queries do
      const_set(:Insert, one(INSERT))
      const_set(:Star, many("SELECT * FROM drift_items"))
      const_set(:Quiet, exec("INSERT INTO drift_items (id, meta) VALUES (:id, NULL)"))
    end
    [q::Insert, q::Star, q::Quiet].each { |query| query.compile!(db) }
    stale = connection
    q::Insert.call(stale, id: 3, title: "before")
    migrate <<~SQL
      DELETE FROM drift_items;
      ALTER TABLE drift_items ALTER COLUMN title DROP NOT NULL, ALTER COLUMN meta TYPE text;
    SQL
    MODES.each do |mode, call|
      [connection, *(stale if mode == :named && !pooled?)].each do |running|
        2.times do
          error = assert_raises(Qsql::SchemaMismatch, Qsql::PipelineError) { call.call(running, q::Insert, id: 60, title: "lost") }
          assert_kind_of Qsql::SchemaMismatch, error.cause || error
          assert_match(/#{q::Insert.label} returns \(.*meta text\).*but was compiled for \(.*meta jsonb\)/, error.message)
        end
        assert_equal 0, count("true"), "#{mode}: the write must not run and then raise"
        assert_equal PG::PQTRANS_IDLE, running.pg.transaction_status
      end
    end

    # A batch commits as a whole, so its reads are checked before its writes run, too.
    [connection, connection.unprepared].each do |running|
      2.times do
        written = read = nil
        error = assert_raises(Qsql::PipelineError) do
          running.pipeline do |p|
            written = p.call(q::Quiet, id: 61)
            read = p.call(q::Star)
          end
        end
        assert_kind_of Qsql::SchemaMismatch, error.cause
        assert_same error, assert_raises(Qsql::PipelineError) { read.value }
        assert_raises(Qsql::PipelineSkipped) { written.value }
        assert_equal 0, count("true")
      end
    end
  end

  def test_missing_renamed_retyped_and_ambiguous_columns_are_refused
    q = queries do
      const_set(:Star, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Joined, many("SELECT i.*, n.body FROM drift_items i JOIN drift_notes n ON n.item_id = i.id"))
      const_set(:Names, many("SELECT * FROM drift_names"))
      const_set(:Listed, many("SELECT id FROM drift_items"))
    end
    warm = connection
    MODES.each_value { |call| q.constants.each { |name| call.call(warm, q.const_get(name)) } }
    refused = lambda do |query, message, known: MODES.keys|
      [*known.map { |mode| [warm, mode] }, *MODES.keys.map { |mode| [connection, mode] }].each do |running, mode|
        error = assert_raises(Qsql::SchemaMismatch, Qsql::PipelineError) { MODES.fetch(mode).call(running, query) }
        assert_kind_of Qsql::SchemaMismatch, error.cause || error
        assert_match message, error.message
      end
    end

    # Another number of columns raises on every connection, however the statement is run.
    migrate "ALTER TABLE drift_items ADD COLUMN body text DEFAULT 'not the note'"
    refused.call(q::Joined, /body text, body text/)
    migrate "ALTER TABLE drift_items DROP COLUMN body, DROP COLUMN meta"
    refused.call(q::Star, /returns \(id int4, title varchar\)/)

    # With the same number, it takes a first use or PostgreSQL's stale plan to notice.
    planned = pooled? ? [] : %i[named pipeline]
    migrate "ALTER TABLE drift_names ADD COLUMN nick text DEFAULT 'nick', DROP COLUMN name"
    refused.call(q::Names, /returns \(nick text\)/, known: planned)
    migrate "ALTER TABLE drift_items ALTER COLUMN id TYPE text"
    refused.call(q::Listed, /returns \(id text\)/, known: planned)

    # Undoing the migration is enough to recover.
    migrate "ALTER TABLE drift_items ALTER COLUMN id TYPE int USING id::int"
    [warm, connection].each { |running| MODES.each_value { |call| assert_equal [1, 2], call.call(running, q::Listed).map(&:id).sort } }
  end

  def test_a_reloaded_query_reads_the_new_columns_from_the_same_connection
    before = Qsql.queries
    reload = lambda do
      Object.send(:remove_const, :DriftReload) if Object.const_defined?(:DriftReload)
      mod = Object.const_set(:DriftReload, Module.new { extend Qsql::Queries })
      mod.module_eval { const_set(:Star, many("SELECT * FROM drift_items ORDER BY id")) }
      mod::Star
    end
    running = connection
    old = reload.call
    MODES.each_value { |call| assert_equal %i[id title meta], call.call(running, old).first.to_h.keys }
    migrate "ALTER TABLE drift_items ADD COLUMN pinned bool NOT NULL DEFAULT true"
    MODES.each_value { |call| assert_equal %i[id title meta], call.call(running, old).first.to_h.keys }
    fresh = reload.call
    assert_equal old.pg_name, fresh.compile!(running).pg_name
    2.times do
      MODES.each_value { |call| assert_equal %i[id title meta pinned], call.call(running, fresh).first.to_h.keys }
    end
  ensure
    Object.send(:remove_const, :DriftReload) if Object.const_defined?(:DriftReload)
    Qsql.replace_queries(before)
  end

  def test_variants_first_used_after_a_migration_keep_the_shared_columns
    q = queries do
      const_set(:Items, many("SELECT i.*/*extra*/ FROM drift_items i WHERE true /*from*/ /*to*/ ORDER BY id"))
      self::Items.optional(:from, "AND id >= :from").optional(:to, "AND id <= :to").optional(:extra, ", 1 AS more")
    end
    running = connection
    q::Items.call(running)
    migrate "ALTER TABLE drift_items ADD COLUMN pinned bool NOT NULL DEFAULT true"
    both = q::Items.variant(:from, :to)
    MODES.each_value { |call| assert_equal [{ id: 2, title: "two", meta: nil }], call.call(running, both, from: 2, to: 9).map(&:to_h) }
    assert_same q::Items.row_class, both.row_class

    # The schema moved, but this part still changes the SELECT list.
    error = assert_raises(Qsql::DefinitionError) { q::Items.variant(:extra).call(running) }
    assert_match(/optional parts must not change the SELECT list \(added: pinned bool, more int4;/, error.message)
    # An audit compares against the schema, not against what this process can still read.
    assert_equal [:fail], Qsql::Check.run(running, [q::Items]).map(&:status).uniq
  end

  def test_batches_with_several_stale_statements_are_sent_again
    q = queries do
      const_set(:Items, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Notes, many("SELECT * FROM drift_notes ORDER BY id"))
      const_set(:Names, many("SELECT * FROM drift_names ORDER BY name"))
      const_set(:Insert, one(INSERT))
    end
    syncs, events = [], []
    warm = connection
    run = lambda do
      warm.pipeline { |p| [p.call(q::Names), p.call(q::Items), p.call(q::Notes), p.call(q::Items)] }.map { |handle| handle.value.map(&:to_h) }
    end
    before = run.call
    migrate "ALTER TABLE drift_items ADD COLUMN a int; ALTER TABLE drift_notes ADD COLUMN b int"
    subscriptions = [Qsql.subscribe(:pipeline) { |event| syncs << event.statement_count }, Qsql.subscribe { |event| events << [event.label, event.rows, event.error] }]
    begin
      assert_equal before, run.call
    ensure
      subscriptions.each { |subscription| Qsql.unsubscribe(subscription) }
    end
    assert_equal [[q::Names, 2], [q::Items, 2], [q::Notes, 2], [q::Items, 2]].map { |query, rows| [query.label, rows, nil] }, events
    assert_equal [4, 4, 4], syncs unless pooled? # one per stale statement, then the batch that ran
    assert_equal before, run.call

    # A write after the stale statement never ran, so it can be sent again.
    migrate "ALTER TABLE drift_items ADD COLUMN c int"
    rows, inserted = warm.pipeline { |p| [p.call(q::Items), p.call(q::Insert, id: 70, title: "once")] }.map(&:value)
    assert_equal [2, 70], [rows.size, inserted.id]
    assert_equal 1, count("id = 70")
  end

  def test_a_batch_whose_write_already_ran_is_rolled_back_and_not_sent_again
    skip "a pooled backend may not have the stale plan" if pooled?
    q = queries do
      const_set(:Star, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Insert, exec("INSERT INTO drift_names VALUES (:name)"))
    end
    warm = connection
    batch = ->(name) { warm.pipeline { |p| [p.call(q::Insert, name:), p.call(q::Star)] }.map(&:value) }
    batch.call("before")
    migrate "ALTER TABLE drift_items ADD COLUMN a int"
    error = assert_raises(Qsql::PipelineError) { batch.call("after") }
    assert_match(/#{q::Star.label}: .*cached plan must not change result type/, error.message)
    assert_equal [["0"]], db.catalog("SELECT count(*) FROM drift_names WHERE name = 'after'")
    assert_equal 2, batch.call("after").last.size
    assert_equal [["1"]], db.catalog("SELECT count(*) FROM drift_names WHERE name = 'after'")
  end

  def test_a_procedure_that_already_committed_is_not_run_again
    skip "needs session state" if pooled?
    migrate <<~SQL
      CREATE PROCEDURE drift_procedure() LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO drift_names VALUES ('committed');
        COMMIT;
        EXECUTE 'EXECUTE drift_inner';
      END $$
    SQL
    q = queries { const_set(:Run, exec("CALL drift_procedure()")) }
    [:named, :pipeline].each_with_index do |mode, i|
      running = connection
      running.pg.exec("PREPARE drift_inner AS SELECT * FROM drift_items").clear
      migrate "ALTER TABLE drift_items ADD COLUMN extra#{i} int"
      error = assert_raises(PG::FeatureNotSupported, Qsql::PipelineError) { MODES.fetch(mode).call(running, q::Run) }
      assert_match(/cached plan must not change result type/, error.message)
      assert_equal [[(i + 1).to_s]], db.catalog("SELECT count(*) FROM drift_names WHERE name = 'committed'")
    end
  ensure
    migrate "DROP PROCEDURE IF EXISTS drift_procedure()"
  end

  def test_recovery_without_protocol_close_runs_the_statement_unnamed
    skip "tracked PgBouncer requires protocol Close" if pooled?
    q = queries do
      const_set(:Star, many("SELECT * FROM drift_items ORDER BY id"))
      const_set(:Notes, many("SELECT * FROM drift_notes ORDER BY id"))
    end
    old = connection
    old.pg.define_singleton_method(:respond_to?) { |name, *rest| name != :close_prepared && super(name, *rest) }
    [q::Star, q::Notes].each { |query| query.call(old) }
    migrate "ALTER TABLE drift_items ADD COLUMN a int; ALTER TABLE drift_notes ADD COLUMN b int"
    events = []
    subscription = Qsql.subscribe { |event| events << event.prepared }
    begin
      2.times { assert_equal 2, q::Star.call(old).size }
      2.times { assert_equal [2, 2], old.pipeline { |p| [p.call(q::Notes), p.call(q::Star)] }.map { |handle| handle.value.size } }
    ensure
      Qsql.unsubscribe(subscription)
    end
    assert_equal [false], events.uniq
    assert_empty old.prepared
    assert_equal 2, old.pg.exec("SELECT 1 FROM pg_prepared_statements").ntuples

    # A reset frees the names, on either view of the connection.
    old.unprepared.reset_session!
    q::Star.call(old)
    assert_equal [q::Star.pg_name], old.prepared
  end

  def test_recovery_does_not_depend_on_how_the_server_reports_parameters
    skip "needs a session setting" if pooled?
    q = queries { const_set(:ById, one("SELECT * FROM drift_items WHERE id = :id")) }
    warm = connection
    begin
      warm.pg.exec("SET log_parameter_max_length_on_error = -1").clear # adds a CONTEXT to every Bind error
    rescue PG::InsufficientPrivilege
      skip "needs a superuser"
    end
    q::ById.call(warm, id: 1)
    migrate "ALTER TABLE drift_items ADD COLUMN a int"
    assert_equal "one", q::ById.call(warm, id: 1).title
  end

  def test_check_warns_when_a_migration_could_change_the_columns
    q = queries do
      const_set(:Star, many("SELECT i.* FROM drift_items i").custom_plan)
      const_set(:Joined, tuples("SELECT * FROM drift_items, drift_names"))
      const_set(:Nested, many("WITH x AS (SELECT * FROM drift_items) SELECT * FROM x"))
      const_set(:Insert, one(INSERT))
      # The statement itself fixes these columns.
      const_set(:Listed, many("SELECT id, title, meta, id * 2 AS double FROM drift_items"))
      const_set(:Partial, many("WITH x AS (SELECT id, title FROM drift_items) SELECT * FROM x"))
      const_set(:Series, many("SELECT * FROM generate_series(1, 2) AS s(n)"))
      const_set(:Counted, value("SELECT count(*) AS n FROM drift_items"))
      const_set(:Copy, exec("INSERT INTO drift_names SELECT * FROM drift_names"))
      const_set(:System, many("SELECT * FROM pg_catalog.pg_enum"))
    end
    names = q.constants
    results = Qsql::Check.run(db, names.map { |name| q.const_get(name) }, strict: true)
    warned = names.zip(results).filter_map { |name, result| [name, result.message[/every column of ([^:]*?), so/, 1]] if result.status == :warn }
    assert_equal({ Star: "drift_items", Joined: "drift_items, drift_names", Nested: "drift_items", Insert: "drift_items" }, warned.to_h)
    assert_equal %i[ok warn], results.map(&:status).uniq.sort
  end

  private

  def connection(**options)
    Qsql.connect(PG.connect(db.pg.conninfo_hash.compact), **options).tap { |connection| @connections << connection }
  end

  # Another session, as in a deploy.
  def migrate(sql) = db.pg.exec(sql).clear
  def count(predicate) = db.catalog("SELECT count(*) FROM drift_items WHERE #{predicate}").dig(0, 0).to_i
end
