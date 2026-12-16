# frozen_string_literal: true

require_relative "test_helper"

class ExecutionTest < QsqlTest
  def test_a_configured_source_yields_a_db_and_boot_can_use_it
    previous = Qsql.source
    source = Object.new
    source.define_singleton_method(:with) { |&block| block.call(DB) }
    Qsql.source = source
    assert_same db, Qsql.with { |leased| leased }
    assert_same Qsql, Qsql.boot!
    Qsql.source = nil
    assert_match(/set Qsql.source/, assert_raises(Qsql::Error) { Qsql.with { flunk } }.message)
  ensure
    Qsql.source = previous
  end

  def test_unnamed_view_reuses_the_connection_and_does_not_touch_the_prepared_lru
    pg = PG.connect(db.pg.conninfo_hash.compact)
    root = Qsql.connect(pg, max_prepared: 1)
    plain = root.unprepared
    assert_same plain, root.unprepared
    assert_same plain, plain.unprepared
    assert_same pg, plain.pg
    assert_same root.types, plain.types
    assert root.prepare?
    refute plain.prepare?
    assert_equal "user1", Forum::UserById.call(root, id: 1).username
    before = root.prepared
    assert_equal [4, 54, 104, 154], Forum::TopicIdsByAuthor.call(plain, user_id: 5)
    assert_equal before, plain.prepared
    assert_equal before, pg.exec("SELECT name FROM pg_prepared_statements").column_values(0) unless pooled?
    plain.transaction do |leased|
      assert_same plain, leased
      assert_equal 1, Forum::RenameUser.call(plain, id: 1, name: "On the same connection")
      assert_equal "On the same connection", Forum::UserById.call(root, id: 1).name
      raise "roll back"
    end
  rescue RuntimeError => error
    raise unless error.message == "roll back"
    assert_equal "User Number 1", Forum::UserById.call(root, id: 1).name
  ensure
    pg&.close
  end

  def test_bind_values_never_change_the_sql_postgresql_receives
    q = queries do
      fragment :copy, ":term::text AS repeated"
      const_set(:Echo, tuples(<<~SQL))
        SELECT current_query() AS source, :term::text AS term, {copy}, :pattern::text AS pattern
      SQL
    end
    echo = q::Echo.compile!(db)
    assert_equal %i[term pattern], echo.params.map(&:name)
    assert_includes echo.sql, "$1::text AS term, $1::text AS repeated, $2::text AS pattern"

    terms = ["plain", "why?", "really??", "O'Brien", "a\\b", "x\ny", ":term", "$1", "{copy}", "/*filter*/", "50%_off"]
    binds = terms.map { |term| { term:, pattern: "%#{term}%" } }
    # current_query() reports the server's SQL, not just the template cached in Ruby.
    expected = terms.map { |term| [[echo.sql, term, term, "%#{term}%"]] }
    # Both views share the prepared cache. Exercise unnamed execution first.
    [[db.unprepared, false], [db, true]].each do |connection, named|
      assert_equal expected, binds.map { |args| echo.call(connection, **args) }
      assert_equal named, db.prepared.include?(echo.pg_name)
      batch = connection.pipeline { |p| binds.map { |args| p.call(echo, **args) } }
      assert_equal expected, batch.map(&:value)
      assert_equal named, db.prepared.include?(echo.pg_name)
    end
  end

  def test_locked_cte_can_batch_update_and_feed_typed_returning_into_another_write
    db.pg.exec(<<~SQL).clear
      CREATE TABLE write_jobs (id bigint PRIMARY KEY, attempts integer NOT NULL);
      CREATE TABLE write_audit (job_id bigint, attempts integer);
      INSERT INTO write_jobs VALUES (4294967297, 0), (4294967298, 2), (4294967299, 0);
    SQL
    q = queries do
      const_set(:Claim, many(<<~SQL))
        WITH input AS (
          SELECT * FROM unnest(:ids::bigint[], :deltas::integer[]) AS batch(id, delta)
        ), locked AS (
          SELECT j.id, input.delta FROM write_jobs j JOIN input USING (id)
          ORDER BY j.id FOR UPDATE OF j SKIP LOCKED
        ), changed AS (
          UPDATE write_jobs j SET attempts = j.attempts + locked.delta
          FROM locked WHERE j.id = locked.id RETURNING j.id, j.attempts
        ), logged AS (
          INSERT INTO write_audit SELECT id, attempts FROM changed RETURNING job_id, attempts
        )
        SELECT job_id, attempts FROM logged ORDER BY job_id
      SQL
    end
    q::Claim.compile!(db)
    assert q::Claim.write?
    PG.connect(db.pg.conninfo_hash.compact) do |locker|
      locker.exec("BEGIN; SELECT id FROM write_jobs WHERE id = 4294967299 FOR UPDATE").clear
      rows = q::Claim.call(db, ids: [4294967297, 4294967298, "4294967299"], deltas: [1, "2", 3])
      assert_equal [[4294967297, 1], [4294967298, 4]], rows.map { |r| [r.job_id, r.attempts] }
      assert_equal [["1"], ["4"]], db.catalog("SELECT attempts FROM write_audit ORDER BY job_id")
      locker.exec("ROLLBACK").clear
    end
    assert_equal [["1"], ["4"], ["0"]], db.catalog("SELECT attempts FROM write_jobs ORDER BY id")
  ensure
    db.pg.exec("DROP TABLE IF EXISTS write_audit, write_jobs").clear
  end

  def test_merge_returning_with_typed_batch_input
    skip "MERGE RETURNING requires PostgreSQL 17+" if db.pg.server_version < 170_000
    db.pg.exec(<<~SQL).clear
      CREATE TABLE write_merge (id bigint PRIMARY KEY, count integer NOT NULL);
      INSERT INTO write_merge VALUES (4294967297, 2);
    SQL
    q = queries do
      const_set(:MergeBatch, many(<<~SQL))
        MERGE INTO write_merge AS target
        USING unnest(:ids::bigint[], :deltas::integer[]) AS source(id, delta)
        ON target.id = source.id
        WHEN MATCHED THEN UPDATE SET count = target.count + source.delta
        WHEN NOT MATCHED THEN INSERT (id, count) VALUES (source.id, source.delta)
        RETURNING merge_action() AS action, target.id, target.count
      SQL
    end
    q::MergeBatch.compile!(db)
    assert_equal "MERGE", q::MergeBatch.write_reason
    rows = q::MergeBatch.call(db, ids: [4294967297, 4294967298], deltas: [5, 9])
    assert_equal [[4294967297, "UPDATE", 7], [4294967298, "INSERT", 9]], rows.map { |r| [r.id, r.action, r.count] }.sort
  ensure
    db.pg.exec("DROP TABLE IF EXISTS write_merge").clear if q
  end

  def test_notifications_include_unnamed_calls_associations_and_rows_affected
    events = []
    handle = Qsql.subscribe { |event| events << event }
    Forum::TopicList.call(db.unprepared, viewer: 1, limit: 3)
    Forum::RenameUser.call(db, id: -1, name: "No one")
    assert_equal %w[Forum::LatestTopics Forum::TagNames Forum::RenameUser], events.map(&:label)
    assert_equal [false, false, true], events.map(&:prepared)
    assert_equal [3, 5, 0], events.map(&:rows)
    events.each do |event|
      assert_same db.pg, event.connection
      assert_includes event.sql, "/* #{event.label} */"
      assert_predicate event.sql, :frozen? # a subscriber cannot change SQL on the compiled statement
      assert_predicate event.label, :frozen?
      assert_operator event.duration, :>=, 0
      assert_nil event.error
    end
    Qsql.unsubscribe(handle)
    Forum::UserById.call(db, id: 1)
    assert_equal 3, events.size
  ensure
    Qsql.unsubscribe(handle) if handle
  end

  def test_warm_variant_notifications_share_an_immutable_label
    events = []
    handle = Qsql.subscribe { |event| events << event }
    variant = Forum::LatestTopics.variant(:by_author)
    variant.call(db, viewer: 1, author_id: 1, limit: 1)
    db.pipeline { |p| p.call(variant, viewer: 1, author_id: 1, limit: 1) }
    assert_equal %w[Forum::LatestTopics[by_author] Forum::LatestTopics[by_author]], events.map(&:label)
    events.each { |event| assert_same variant.label, event.label }
    assert_predicate variant.label, :frozen?
  ensure
    Qsql.unsubscribe(handle) if handle
  end

  def test_failed_statement_notifications_keep_server_details_only_on_the_raised_error
    q = queries { const_set(:Insert, exec("INSERT INTO users (id, username) VALUES (-1, :username)")) }
    marker = "sample-private-username"
    events = []
    handle = Qsql.subscribe { |event| events << event }
    [false, true].each do |pipeline|
      if pipeline
        failure = assert_raises(Qsql::PipelineError) { db.pipeline { |p| p.call(q::Insert, username: marker) } }
        original = failure.cause
      else
        original = failure = assert_raises(PG::NotNullViolation) { q::Insert.call(db, username: marker) }
      end
      assert_instance_of PG::NotNullViolation, original
      detail = original.result.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL)
      assert_includes detail, marker
      assert_includes failure.message, marker
      event = events.fetch(0)
      assert_equal 1, events.size
      events.clear
      assert_equal q::Insert.label, event.label
      assert_equal q::Insert.sql, event.sql
      assert_nil event.rows
      assert_equal Qsql::ErrorSummary.new(failure.class.name, "23502"), event.error
      assert_predicate event.error, :frozen?
      assert_predicate event.error.sqlstate, :frozen?
      refute_includes event.inspect, marker
      refute_includes event.inspect, "Failing row"
    end
  ensure
    Qsql.unsubscribe(handle) if handle
  end
end
