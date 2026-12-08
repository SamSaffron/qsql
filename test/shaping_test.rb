# frozen_string_literal: true

require_relative "test_helper"

class ShapingTest < QsqlTest
  def test_indexes_by_a_unique_selected_column
    q = queries do
      const_set(:Posts, many("SELECT topic_id, post_number FROM posts WHERE topic_id < 3 AND post_number = 5 ORDER BY id").index_by(:topic_id))
    end
    rows = q::Posts.call(db)
    assert_equal({ 1 => 5, 2 => 5 }, rows.transform_values(&:post_number))
    assert_equal [1, 2], rows.values.map(&:topic_id)
    assert_match(/topic_id int4 => \{topic_id int4, post_number int4\} \(Hash\)/, Qsql::Check.text(Qsql::Check.run(db, [q::Posts])))
  end

  def test_rejects_duplicate_index_keys_directly_and_in_pipelines
    q = queries do
      const_set(:Posts, many("SELECT topic_id, post_number FROM posts WHERE topic_id < 3 AND post_number <= 5 ORDER BY id").index_by(:topic_id))
    end
    events = []
    listener = Qsql.subscribe { |event| events << event }
    message = "#{q}::Posts.index_by(:topic_id): 10 rows but 2 distinct keys; use group_by(:topic_id) to keep every row"
    assert_equal message, assert_raises(Qsql::Error) { q::Posts.call(db) }.message
    error = assert_raises(Qsql::PipelineError) { db.pipeline { |p| p.call(q::Posts) } }
    assert_equal message, error.message
    assert_instance_of Qsql::Error, error.cause
    assert_equal [[10, nil], [10, nil]], events.map { |event| [event.rows, event.error] }
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def test_rejects_rekeying_a_query
    q = queries do
      const_set(:Indexed, many("SELECT id FROM users").index_by(:id))
      const_set(:Grouped, many("SELECT id FROM users").group_by(:id))
    end
    assert_match(/already keyed by index_by\(:id\)/, assert_raises(Qsql::DefinitionError) { q::Indexed.index_by(:id) }.message)
    assert_match(/already keyed by group_by\(:id\)/, assert_raises(Qsql::DefinitionError) { q::Grouped.index_by(:id) }.message)
  end

  def test_grouping_handles_null_and_variants_in_pipelines
    q = queries do
      const_set(:Posts, many(<<~SQL).group_by(:topic_id))
        SELECT NULLIF(topic_id, 2) AS "topic_id?", post_number FROM posts
        WHERE topic_id < 3 AND post_number <= 5 /*short*/ ORDER BY id
      SQL
      self::Posts.optional(:short, "AND post_number <= 2")
    end
    full, short = db.pipeline { |p| [p.call(q::Posts), p.call(q::Posts.variant(:short))] }.map(&:value)
    assert_equal({ 1 => [1, 2, 3, 4, 5], nil => [1, 2, 3, 4, 5] }, full.transform_values { |rows| rows.map(&:post_number) })
    assert_equal({ 1 => [1, 2], nil => [1, 2] }, short.transform_values { |rows| rows.map(&:post_number) })
  end

  def test_empty_lists_do_not_execute_sequentially_or_in_a_pipeline
    q = queries do
      const_set(:Users, many("SELECT id FROM users WHERE id = ANY(:ids) ORDER BY id").skip_if_empty(:ids))
      const_set(:Keyed, many("SELECT id FROM users WHERE id = ANY(:ids)").index_by(:id).skip_if_empty(:ids))
    end
    Qsql.boot!(db)
    events = []
    listener = Qsql.subscribe { |event| events << event }
    assert_equal [], q::Users.call(db, ids: [])
    assert_equal({}, q::Keyed.call(db, ids: []))
    assert_equal [[], {}], db.pipeline { |p| [p.call(q::Users, ids: []), p.call(q::Keyed, ids: [])] }.map(&:value)
    assert_empty events
    assert_equal [1, 2], q::Users.call(db, ids: [2, 1]).map(&:id)
    assert_equal [], q::Users.call(db, ids: nil) # SQL NULL is not an empty array
    empty, full = db.pipeline { |p| [p.call(q::Keyed, ids: []), p.call(q::Users, ids: [3])] }.map(&:value)
    assert_equal({}, empty)
    assert_equal [3], full.map(&:id)
    assert_equal [2, 0, 1], events.map(&:rows)
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def test_bad_result_keys_and_skipped_binds_are_reported_by_check
    q = queries do
      const_set(:BadKey, many("SELECT id FROM users").index_by(:wrong))
      const_set(:BadBind, many("SELECT id FROM users WHERE id = :ids").skip_if_empty(:ids))
    end
    result = Qsql::Check.run(db, [q::BadKey, q::BadBind])
    assert_equal [:fail, :fail], result.map(&:status)
    assert_match(/does not select wrong/, result[0].message)
    assert_match(/:ids is not an array bind/, result[1].message)
  end
end
