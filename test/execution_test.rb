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
      assert_operator event.duration, :>=, 0
      assert_nil event.error
    end
    Qsql.unsubscribe(handle)
    Forum::UserById.call(db, id: 1)
    assert_equal 3, events.size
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
