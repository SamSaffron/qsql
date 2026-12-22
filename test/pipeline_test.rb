# frozen_string_literal: true

require_relative "test_helper"

class PipelineTest < QsqlTest
  def setup
    @pg = PG.connect(db.pg.conninfo_hash.compact)
    @batch_db = Qsql.connect(@pg, max_prepared: 2)
  end

  def teardown
    @pg.close if @pg && !@pg.finished?
  end

  def prepared_names
    pooled? ? @batch_db.prepared.sort : @pg.exec("SELECT name FROM pg_prepared_statements ORDER BY name").column_values(0)
  end

  def test_first_execution_prepares_checks_and_runs_with_one_sync
    query = Forum::UserById.compile!(db)
    syncs = 0
    @pg.define_singleton_method(:pipeline_sync) { syncs += 1; super() }
    first, second = @batch_db.pipeline do |p|
      first = p.call(query, id: "1")
      assert_equal "Forum::UserById: pipeline result read inside the pipeline block; call .value after db.pipeline { ... } returns",
                   assert_raises(Qsql::Error) { first.value }.message
      [first, p.call(query, id: 2)]
    end
    assert_equal 1, syncs
    assert_equal %w[user1 user2], [first.value.username, second.value.username]
    assert_equal [query.pg_name], prepared_names
    assert_equal [query.pg_name], @batch_db.prepared
  end

  def test_unnamed_batches_do_not_copy_the_named_statement_cache
    Forum::UserById.call(@batch_db, id: 1)
    cache = @batch_db.instance_variable_get(:@prepared)
    cache.define_singleton_method(:dup) { raise "a batch must not copy the connection's prepared cache" }
    names = @batch_db.prepared
    handle = @batch_db.unprepared.pipeline { |p| p.call(Forum::UserById, id: 2) }
    assert_equal "user2", handle.value.username
    assert_equal names, @batch_db.prepared
  end

  def test_unnamed_custom_and_first_compile_work_inside_a_transaction
    q = queries do
      const_set(:Cold, column("SELECT id FROM users WHERE id = ANY(:ids) ORDER BY id /*small*/"))
      self::Cold.optional(:small, "LIMIT :limit")
    end
    @batch_db.transaction do
      a, b = @batch_db.unprepared.pipeline do |p|
        [p.call(q::Cold.variant(:small), ids: %w[5 2 7], limit: 2), p.call(Forum::UserById, id: -1)]
      end
      assert_equal [2, 5], a.value
      assert_nil b.value
      assert_empty prepared_names
      assert_equal PG::PQTRANS_INTRANS, @pg.transaction_status
      rows = @batch_db.pipeline { |p| p.call(Forum::TopicPosts, topic_id: 2, viewer: 2, limit: 2) }.value
      assert_equal [1, 2], rows.map(&:post_number)
      assert_empty prepared_names
    end
  end

  def test_pipeline_subscriber_counts_execution_syncs_not_statements_or_describes
    q = queries do
      const_set(:Skip, many("SELECT id FROM users WHERE id = ANY(:ids)").skip_if_empty(:ids))
    end
    Forum::UserById.compile!(db)
    syncs = 0
    @pg.define_singleton_method(:pipeline_sync) { syncs += 1; super() }
    events = []
    subscription = Qsql.subscribe(:pipeline) do |event|
      assert_equal PG::PQ_PIPELINE_OFF, @pg.pipeline_status
      events << event
    end
    first, second, skipped = @batch_db.pipeline do |p|
      [p.call(Forum::UserById, id: 1), p.call(Forum::UserById, id: 2), p.call(q::Skip, ids: [])]
    end
    assert_equal %w[user1 user2], [first.value.username, second.value.username]
    assert_empty skipped.value
    assert_equal 2, syncs # one cold Describe for Skip, one batch containing Prepare + two Executes
    assert_equal 1, events.size
    event = events.first
    assert_equal [2, 1], [event.statement_count, event.sync_count]
    assert_same @pg, event.connection

    @batch_db.pipeline { |p| p.call(q::Skip, ids: []) }
    @batch_db.pipeline {}
    Forum::UserById.call(@batch_db, id: 1)
    assert_equal 1, events.size

    Qsql.unsubscribe(subscription)
    @batch_db.pipeline { |p| p.call(Forum::UserById, id: 1) }
    assert_equal 1, events.size
  ensure
    Qsql.unsubscribe(subscription) if subscription
  end

  def test_sql_error_names_the_statement_and_reports_skipped_calls
    events = []
    subscription = Qsql.subscribe(:pipeline) { |event| events << event }
    q = queries do
      const_set(:Divide, value("SELECT 6 / :divisor::int AS quotient"))
      const_set(:Other, value("SELECT 7 AS n"))
    end
    futures = []
    failure = assert_raises(Qsql::PipelineError) do
      @batch_db.pipeline do |p|
        futures << p.call(q::Divide, divisor: 2)
        futures << p.call(q::Divide, divisor: 0)
        futures << p.call(q::Other)
      end
    end
    assert_match(/#{q::Divide.label}: .*division by zero/, failure.message)
    assert_instance_of PG::DivisionByZero, failure.cause
    assert_equal 3, futures[0].value
    assert_same failure, assert_raises(Qsql::PipelineError) { futures[1].value }
    assert_match(/#{q::Other.label}: skipped after #{q::Divide.label}/, assert_raises(Qsql::PipelineSkipped) { futures[2].value }.message)
    assert_equal [q::Divide.pg_name], prepared_names
    assert_equal 7, q::Other.call(@batch_db)
    assert_equal [[3, 1]], events.map { |event| [event.statement_count, event.sync_count] }
  ensure
    Qsql.unsubscribe(subscription) if subscription
  end

  def test_write_counts_and_an_error_leaves_an_explicit_transaction_aborted
    create_fixture(:pipeline_writes, "id int NOT NULL")
    q = queries { const_set(:Write, exec("INSERT INTO pipeline_writes (id) VALUES (:id)")) }
    @pg.exec("BEGIN").clear
    good = nil
    error = assert_raises(Qsql::PipelineError) do
      @batch_db.pipeline do |p|
        good = p.call(q::Write, id: 1)
        p.call(q::Write, id: nil)
      end
    end
    assert_instance_of PG::NotNullViolation, error.cause
    assert_equal 1, good.value
    assert_equal PG::PQTRANS_INERROR, @pg.transaction_status
    @pg.exec("ROLLBACK").clear
    assert_equal "0", @pg.exec("SELECT count(*) FROM pipeline_writes").getvalue(0, 0)
    assert_equal 1, q::Write.call(@batch_db, id: 1)
  ensure
    drop_fixture(:pipeline_writes)
  end

  def test_batched_typed_upserts_with_generated_ids_and_row_locks
    @pg.exec(<<~SQL).clear
      CREATE SEQUENCE qsql_write_ids;
      CREATE FUNCTION qsql_write_id() RETURNS bigint LANGUAGE SQL VOLATILE
        RETURN 4294967296 + nextval('qsql_write_ids');
      CREATE TABLE qsql_write_rows (id bigint PRIMARY KEY DEFAULT qsql_write_id(), token text UNIQUE, counter integer NOT NULL);
    SQL
    q = queries do
      const_set(:Add, many(<<~SQL))
        INSERT INTO qsql_write_rows (token, counter)
        SELECT token, delta FROM unnest(:tokens::text[], :deltas::integer[]) AS input(token, delta)
        ON CONFLICT (token) DO UPDATE SET counter = qsql_write_rows.counter + EXCLUDED.counter
        RETURNING id, token, counter
      SQL
      const_set(:Lock, one("SELECT id, counter FROM qsql_write_rows WHERE token = :token FOR UPDATE"))
    end

    records = @batch_db.transaction do
      batches = @batch_db.pipeline do |batch|
        [batch.call(q::Add, tokens: %w[a b], deltas: [1, "2"]),
         batch.call(q::Add, tokens: ["c"], deltas: [3])]
      end
      batches.flat_map(&:value)
    end
    assert_equal({ "a" => 1, "b" => 2, "c" => 3 }, records.to_h { |row| [row.token, row.counter] })
    assert_equal 3, records.map(&:id).uniq.size
    assert records.all? { |row| row.id > 2**32 }
    assert_raises(ArgumentError) { q::Add.call(@batch_db, tokens: ["a"], deltas: ["9x"]) }

    original = records.find { |row| row.token == "a" }
    @batch_db.transaction do
      locked = q::Lock.call(@batch_db, token: "a")
      assert_equal [original.id, 1], [locked.id, locked.counter]
      assert_raises(PG::LockNotAvailable) do
        db.catalog("SELECT id FROM qsql_write_rows WHERE token = 'a' FOR UPDATE NOWAIT")
      end
      updated = q::Add.call(@batch_db, tokens: ["a"], deltas: [4]).fetch(0)
      assert_equal [original.id, 5], [updated.id, updated.counter]
    end
    assert_equal [["5"]], db.catalog("SELECT counter FROM qsql_write_rows WHERE token = 'a'")
  ensure
    @pg&.exec("DROP TABLE IF EXISTS qsql_write_rows; DROP FUNCTION IF EXISTS qsql_write_id(); DROP SEQUENCE IF EXISTS qsql_write_ids").clear
  end

  def test_eviction_and_repreparation_occur_in_order_inside_a_pipeline_and_transaction
    a, b, c = Forum::UserById, Forum::TopicIdsByAuthor, Forum::TagNames
    a.call(@batch_db, id: 1)
    b.call(@batch_db, user_id: 5)
    @batch_db.transaction do
      values = @batch_db.pipeline do |p|
        [p.call(a, id: 1), p.call(c, topic_ids: [1]), p.call(b, user_id: 5), p.call(a, id: 2)]
      end.map(&:value)
      assert_equal ["user1", "support", [4, 54, 104, 154], "user2"], [values[0].username, values[1].first.name, values[2], values[3].username]
      assert_equal [b.pg_name, a.pg_name], @batch_db.prepared
      assert_equal @batch_db.prepared.sort, prepared_names
      assert_equal PG::PQTRANS_INTRANS, @pg.transaction_status
    end
  end

  def test_a_parse_skipped_after_an_error_does_not_change_the_cache
    q = queries { const_set(:Divide, value("SELECT 6 / :divisor::int AS quotient")) }
    q::Divide.call(@batch_db, divisor: 2)
    Forum::UserById.call(@batch_db, id: 1)
    names = @batch_db.prepared
    assert_raises(Qsql::PipelineError) do
      @batch_db.pipeline do |p|
        p.call(q::Divide, divisor: 0)
        p.call(Forum::TagNames, topic_ids: [1])
      end
    end
    assert_equal names, @batch_db.prepared
    assert_equal names.sort, prepared_names
    assert_equal "support", Forum::TagNames.call(@batch_db, topic_ids: [1]).first.name
  end

  def test_the_cap_is_restored_right_after_the_batch
    Forum::UserById.call(@batch_db, id: 1)
    Forum::TagNames.call(@batch_db, topic_ids: [1])
    @pg.exec("DEALLOCATE #{@pg.quote_ident(Forum::UserById.pg_name)}").clear unless pooled? # stale name: Close is not an error
    @batch_db.transaction do
      result = @batch_db.pipeline { |p| p.call(Forum::TopicIdsByAuthor, user_id: 5) }
      assert_equal [4, 54, 104, 154], result.value
      assert_equal PG::PQTRANS_INTRANS, @pg.transaction_status
    end
    assert_equal [Forum::TagNames.pg_name, Forum::TopicIdsByAuthor.pg_name], @batch_db.prepared
    assert_equal @batch_db.prepared.sort, prepared_names
  end

  def test_stale_server_names_are_forgotten_without_replaying_the_batch
    skip "requires direct PostgreSQL's missing Bind error (see PgBouncerTest)" if pooled?
    Forum::UserById.call(@batch_db, id: 1)
    @pg.exec("DEALLOCATE ALL").clear
    error = assert_raises(Qsql::PipelineError) { @batch_db.pipeline { |p| p.call(Forum::UserById, id: 1) } }
    assert_instance_of PG::InvalidSqlStatementName, error.cause
    assert_empty @batch_db.prepared
    assert_equal "user2", Forum::UserById.call(@batch_db, id: 2).username
  end

  def test_a_lost_name_is_forgotten_when_a_write_batch_checks_its_columns
    skip "requires direct PostgreSQL's missing Bind error (see PgBouncerTest)" if pooled?
    q = queries do
      const_set(:Divide, value("SELECT 6 / :divisor::int AS quotient"))
      const_set(:Rename, exec("UPDATE users SET username = username WHERE id = :id"))
    end
    assert_raises(Qsql::PipelineError) { @batch_db.pipeline { |p| p.call(q::Divide, divisor: 0) } }
    assert_equal [q::Divide.pg_name], @batch_db.prepared # parsed, but its columns were never seen
    @pg.exec("DEALLOCATE ALL").clear
    batch = -> { @batch_db.pipeline { |p| [p.call(q::Rename, id: 1), p.call(q::Divide, divisor: 2)] }.map(&:value) }
    assert_instance_of PG::InvalidSqlStatementName, assert_raises(Qsql::PipelineError, &batch).cause
    assert_equal [1, 3], batch.call
  end

  def test_first_result_signature_mismatch_is_rejected_in_both_modes
    q = queries do
      const_set(:Fine, value("SELECT 5 AS n"))
      const_set(:MismatchedLookup, one(Forum::UserById.sql_for([])))
    end
    query = (pooled? ? q::MismatchedLookup : Forum::UserById).compile!(db)
    @pg.exec("BEGIN").clear if pooled?
    @pg.exec("CREATE TEMP TABLE users (id text, username text, name text, trust_level integer, created_at timestamp)").clear
    [@batch_db, @batch_db.unprepared].each do |view|
      fine = nil
      error = assert_raises(Qsql::PipelineError) do
        view.pipeline do |p|
          p.call(query, id: 1)
          fine = p.call(q::Fine)
        end
      end
      assert_instance_of Qsql::SchemaMismatch, error.cause
      assert_match(/returns \(id text,.*compiled for \(id int4/, error.message)
      assert_equal 5, fine.value # the server did not skip it for a client-side signature error
    end
  ensure
    @pg.exec("ROLLBACK").clear if pooled? && !@pg.finished?
  end

  def test_nested_and_abandoned_pipelines_do_not_execute_the_collecting_blocks_calls
    future = nil
    assert_match(/do not nest/, assert_raises(Qsql::Error) do
      @batch_db.pipeline do |p|
        future = p.call(Forum::UserById, id: 1)
        @batch_db.unprepared.pipeline { flunk }
      end
    end.message)
    assert_raises(Qsql::PipelineSkipped) { future.value }
    assert_empty prepared_names
    assert_raises(ArgumentError) { @batch_db.pipeline { |p| p.call(Forum::TopicList) } }
    assert_raises(ArgumentError) { @batch_db.pipeline { |p| p.call(Forum::UserById, id: "x") } }
    assert_raises(ArgumentError) { @batch_db.pipeline { |p| p.call(Forum::UserById) } }
    assert_equal :empty, @batch_db.pipeline { :empty }
    assert_equal "user1", @batch_db.pipeline { |p| p.call(Forum::UserById, id: 1) }.value.username
  end

  def test_a_deferred_constraint_names_the_batch_and_does_not_poison_the_connection
    create_fixture(:pipeline_deferred, "id int UNIQUE DEFERRABLE INITIALLY DEFERRED")
    @pg.exec("INSERT INTO pipeline_deferred VALUES (1)").clear
    q = queries do
      const_set(:Insert, exec("INSERT INTO pipeline_deferred VALUES (:id)"))
      const_set(:Count, value("SELECT count(*) AS n FROM pipeline_deferred"))
    end
    inserted = count = nil
    error = assert_raises(Qsql::PipelineError) do
      @batch_db.pipeline do |p|
        inserted = p.call(q::Insert, id: 1)
        count = p.call(q::Count)
      end
    end
    assert_match(/pipeline commit failed .*#{q::Insert.label}/, error.message)
    assert_instance_of PG::UniqueViolation, error.cause
    assert_equal 1, inserted.value
    assert_equal 2, count.value
    assert_equal 1, q::Count.call(@batch_db)
    assert_equal PG::PQTRANS_IDLE, @pg.transaction_status
  ensure
    drop_fixture(:pipeline_deferred)
  end

  def test_a_connection_lost_in_the_batch_is_not_reused_or_replayed
    events = []
    subscription = Qsql.subscribe(:pipeline) { |event| events << event }
    q = queries do
      const_set(:Terminated, value("SELECT pg_terminate_backend(pg_backend_pid()) AS stopped"))
      const_set(:Later, value("SELECT 1 AS n"))
    end
    terminated = later = nil
    error = assert_raises(Qsql::PipelineError) do
      @batch_db.pipeline do |p|
        terminated = p.call(q::Terminated)
        later = p.call(q::Later)
      end
    end
    assert_match(/#{q::Terminated.label}/, error.message)
    assert_kind_of PG::Error, error.cause
    assert_same error, assert_raises(Qsql::PipelineError) { terminated.value }
    assert_kind_of Qsql::PipelineError, later.error
    assert @pg.finished?
    assert_empty @batch_db.prepared
    assert_empty events # Sync was not acknowledged
  ensure
    Qsql.unsubscribe(subscription) if subscription
  end

  def test_instrumentation_runs_after_libpq_exits_pipeline_mode
    events = []
    callback = Qsql.subscribe do |event|
      assert_equal PG::PQ_PIPELINE_OFF, @pg.pipeline_status
      events << event
    end
    futures = @batch_db.pipeline do |p|
      [p.call(Forum::UserById, id: 1), p.call(Forum::TopicPosts, topic_id: 2, viewer: 2, limit: 2)]
    end
    assert_equal ["user1", 2], [futures[0].value.username, futures[1].value.size]
    assert_equal %w[Forum::UserById Forum::TopicPosts], events.map(&:label)
    assert_equal [true, false], events.map(&:prepared)
    assert_equal [1, 2], events.map(&:rows)
  ensure
    Qsql.unsubscribe(callback) if callback
  end

  def test_calling_a_finished_pipeline_rejects_before_compiling_or_encoding
    q = queries do
      const_set(:Uncompiled, value("SELECT id FROM users WHERE id = :id"))
      const_set(:Compiled, value("SELECT 1 AS n"))
    end
    q::Compiled.compile!(@batch_db)
    refute q::Uncompiled.compiled?

    captured = nil
    @batch_db.pipeline { |p| captured = p }

    abandoned = nil
    assert_raises(RuntimeError) do
      @batch_db.pipeline do |p|
        abandoned = p
        raise "abort"
      end
    end

    describes = 0
    @batch_db.define_singleton_method(:describe) { |sql| describes += 1; super(sql) }

    [captured, abandoned].each do |pipeline|
      error = assert_raises(Qsql::Error) { pipeline.call(q::Uncompiled, id: 1) }
      assert_equal "add statements inside the pipeline block", error.message
      refute q::Uncompiled.compiled?, "calling a finished pipeline must not compile the statement"
      assert_equal 0, describes

      unprepared_error = assert_raises(Qsql::Error) { pipeline.unprepared.call(q::Uncompiled, id: 1) }
      assert_equal "add statements inside the pipeline block", unprepared_error.message
      refute q::Uncompiled.compiled?

      bad_bind_error = assert_raises(Qsql::Error) { pipeline.call(q::Compiled, unexpected: 1) }
      assert_equal "add statements inside the pipeline block", bad_bind_error.message

      enqueue_error = assert_raises(Qsql::Error) { pipeline.__send__(:enqueue, q::Compiled, []) }
      assert_equal "add statements inside the pipeline block", enqueue_error.message
    end
  end

  def test_pipeline_unprepared_mixes_prepared_and_unnamed_calls_in_one_batch
    q = queries do
      const_set(:ByIds, many("SELECT id FROM users WHERE id = ANY(:ids) ORDER BY id").skip_if_empty(:ids))
      const_set(:WithPart, column("SELECT id FROM topics WHERE visible /*in_category*/ ORDER BY id LIMIT :limit"))
      self::WithPart.optional(:in_category, "AND category_id = :category_id")
      self::WithPart.custom_plan(:in_category)
    end
    events = []
    sub = Qsql.subscribe { |event| events << [event.label, event.prepared] }

    # Unprepared before prepared for the exact same statement, plus empty skip and per-part custom_plan.
    u1 = u2 = u3 = skipped = base_t = cat_t = nil
    @batch_db.pipeline do |p|
      assert_same p.unprepared, p.unprepared.unprepared
      u1 = p.unprepared.call(Forum::UserById, id: 1)
      u2 = p.call(Forum::UserById, id: 2)
      u3 = p.unprepared.call(Forum::UserById, id: 3)
      skipped = p.unprepared.call(q::ByIds, ids: [])
      base_t = p.call(q::WithPart, limit: 1)
      cat_t = p.call(q::WithPart.variant(:in_category), category_id: 1, limit: 1)
    end
    assert_equal %w[user1 user2 user3], [u1.value.username, u2.value.username, u3.value.username]
    assert_empty skipped.value
    assert_equal 1, base_t.value.size
    refute_nil cat_t.value
    assert_equal [
      [Forum::UserById.label, false],
      [Forum::UserById.label, true],
      [Forum::UserById.label, false],
      [q::WithPart.label, true],
      [q::WithPart.variant(:in_category).label, false]
    ], events
    assert_equal [Forum::UserById.pg_name, q::WithPart.pg_name].sort, prepared_names.sort

    # On an unprepared DB, p.unprepared returns p itself and prepares nothing.
    @batch_db.reset_session!(:deallocate_all)
    handle = @batch_db.unprepared.pipeline do |p|
      assert_same p, p.unprepared
      p.unprepared.call(Forum::UserById, id: 1)
    end
    assert_equal "user1", handle.value.username
    assert_empty prepared_names
  ensure
    Qsql.unsubscribe(sub) if sub
  end

  def test_pipeline_unprepared_enforces_write_policy_at_enqueue_and_send
    q = queries { const_set(:Touch, exec("UPDATE users SET username = username WHERE id = :id")) }
    q::Touch.compile!(@batch_db)
    allowed_checks = []
    send_checks = []
    policy = Object.new
    policy.define_singleton_method(:check_write_allowed!) { |stmt| allowed_checks << stmt.label }
    policy.define_singleton_method(:check_write!) { |stmt| send_checks << stmt.label }
    policy.define_singleton_method(:translate_pg_error) { |err, *| err }
    @batch_db.policy = policy

    count = @batch_db.pipeline { |p| p.unprepared.call(q::Touch, id: -1) }.value
    assert_equal 0, count
    assert_equal [q::Touch.label], allowed_checks
    assert_equal [q::Touch.label], send_checks
    assert_empty prepared_names
  ensure
    @batch_db.policy = nil
  end

  private

  # These tests need objects that outlive a Sync/transaction boundary.
  def create_fixture(name, columns)
    @pg.exec("CREATE #{'TEMP ' unless pooled?}TABLE #{name} (#{columns})").clear
  end

  def drop_fixture(name)
    return unless pooled? && !@pg.finished?
    @pg.exec("ROLLBACK").clear unless @pg.transaction_status == PG::PQTRANS_IDLE
    @pg.exec("DROP TABLE IF EXISTS #{name}").clear
  end
end
