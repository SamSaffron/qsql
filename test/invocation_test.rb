# frozen_string_literal: true

require_relative "test_helper"

class InvocationTest < QsqlTest
  def test_all_forum_selections_use_the_existing_statements_binds_and_access_checks
    query = Forum::LatestTopics
    [false, true].product([false, true]).each do |category, author|
      args = { viewer: 1, limit: 200 }
      invocation = query.build(**args)
      invocation.use(:in_category, category_id: 2) if category
      invocation.use(:by_author, author_id: 6) if author
      parts = []
      if author
        parts << :by_author
        args[:author_id] = 6
      end
      if category
        parts << :in_category
        args[:category_id] = 2
      end
      expected = query.variant(*parts)
      statement, binds = invocation.resolve
      assert_same expected, statement
      assert_equal args, binds
      assert_equal expected.call(db, **args).map(&:to_h), invocation.call(db).map(&:to_h)
      assert_equal [:viewer, *(category ? [:category_id] : []), *(author ? [:author_id] : []), :limit], statement.params.map(&:name)
    end

    statement, binds = query.build(viewer: 2, limit: 10).use(:in_category, category_id: 2).resolve
    assert_empty statement.with(:tags).call(db, **binds)
    refute_respond_to statement, :build
    refute_respond_to statement.with(:tags), :build
  end

  def test_resolve_is_offline_canonical_and_seals_only_this_invocation
    query = queries do
      const_set(:Ids, column("SELECT id FROM users WHERE true /*older*/ /*smaller*/ ORDER BY id"))
      self::Ids.optional(:older, "AND id > :min").optional(:smaller, "AND id < :max")
    end::Ids
    inv = query.build
    assert_same inv, inv.use(:smaller, max: 4).use(:older, min: 1).use(:smaller, max: 4)
    pair = inv.resolve
    assert_same pair, inv.resolve
    assert_predicate pair, :frozen?
    assert_predicate pair.last, :frozen?
    refute_predicate pair.first, :compiled?
    assert_equal [:older, :smaller], pair.first.parts
    refute query.instance_variable_get(:@lookup).key?([:smaller, :older])
    assert_raises(Qsql::Error) { inv.use(:older) }
    2.times { assert_equal [2, 3], inv.call(db) }
    assert_raises(ArgumentError) { inv.call(db, min: 2) }
    assert_equal [1], query.build.use(:smaller, max: 2).call(db)
    assert_same query, query.build.resolve.first
  end

  def test_rejects_bad_sources_and_alternatives_without_partially_applying_a_use
    query = queries do
      fragment :visible, "u.id = :viewer"
      const_set(:Topics, column("SELECT t.id FROM topics t /*join*/ WHERE t.id < :limit /*filter*/ /*live*/"))
      self::Topics.optional(:mine, join: "JOIN users u ON u.id = t.user_id", filter: "AND {visible}")
      self::Topics.optional(:other, filter: "AND t.user_id <> :viewer", live: "AND t.id > :min")
      self::Topics.optional(:live, "AND t.visible")
    end::Topics
    assert_raises(ArgumentError) { query.build(viewer: 1) }
    assert_raises(ArgumentError) { query.build(**{ "limit" => 4 }) }
    inv = query.build(limit: 5)
    [:bogus, "mine", nil].each { |bad| assert_raises(Qsql::DefinitionError) { inv.use(bad) } }
    assert_raises(ArgumentError) { inv.use(:other, min: 4, limit: 5) }
    inv.use(:mine, viewer: 2)
    error = assert_raises(Qsql::DefinitionError) { inv.use(:other, min: 3, viewer: 2) }
    assert_includes error.message, "/*filter*/"
    assert_same inv, inv.use(:live)
    assert_equal({ limit: 5, viewer: 2 }, inv.resolve.last)
    assert_same query.variant(:mine, :live), inv.resolve.first
    assert_equal [1], inv.call(db)
  end

  def test_sharing_is_by_identity_not_value_and_failures_do_not_leak_values
    query = queries do
      const_set(:Shared, value("SELECT :base::text /*a*/ /*b*/ AS joined"))
      self::Shared.optional(:a, "|| :shared::text || :base::text")
      self::Shared.optional(:b, "|| :extra::text || :shared::text")
    end::Shared
    shared = +"sensitive"
    inv = query.build(base: nil).use(:a, shared:, base: nil)
    error = assert_raises(ArgumentError) { inv.use(:b, extra: "bad", shared: shared.dup) }
    %w[:a :b :shared].each { |name| assert_includes error.message, name }
    refute_includes error.message, shared
    assert_raises(ArgumentError) { inv.use(:a, base: "no") }
    assert_same shared, inv.use(:b, extra: "ok", shared:).resolve.last.fetch(:shared)
    refute_predicate shared, :frozen?
    assert_equal "ok", inv.resolve.last[:extra]
    assert_nil inv.resolve.last[:base]

    # Neither the first use nor the first helper must supply every shared key.
    other = query.build.use(:a).use(:b, shared:, extra: "!")
    error = assert_raises(ArgumentError) { other.resolve }
    assert_includes error.message, "missing bind :base"
    assert_equal "x#{shared}x!#{shared}", other.use(:a, base: "x").call(db)
  end

  def test_lexer_and_whole_bind_boundaries
    query = queries do
      const_set(:Read, value("SELECT :id::int /*part*/ AS n"))
      self::Read.optional(:part, "+ :delta::int /* :ignored */ -- :hidden")
      const_set(:Split, value("SELECT :id/*suffix*/::int AS n"))
      self::Split.optional(:suffix, "_suffix")
    end
    assert_raises(ArgumentError) { query::Read.build(id: 1).use(:part, ignored: 2) }
    assert_equal 3, query::Read.build(id: 1).use(:part, delta: 2).call(db)
    error = assert_raises(Qsql::DefinitionError) { query::Split.build(id: 1).use(:suffix).resolve }
    assert_includes error.message, ".variant"
    assert_equal 4, query::Split.variant(:suffix).call(db, id_suffix: 4)
  end

  def test_pipeline_snapshots_at_enqueue_not_resolution
    query = queries { const_set(:Echo, value("SELECT :word::text")) }::Echo
    word = +"before"
    inv = query.build(word:)
    statement, binds = inv.resolve
    word.replace("enqueued")
    future = db.pipeline do |p|
      result = p.call(statement, **binds)
      word.replace("after")
      result
    end
    assert_equal "enqueued", future.value
    assert_equal "after", inv.call(db)
  end

  def test_builder_preserves_keyword_ownership_and_the_generated_execution_path
    query = queries do
      const_set(:Users, many("SELECT id FROM users WHERE id = ANY(:ids) /*min*/ ORDER BY id")
        .optional(:min, "AND id > :min").index_by(:id).skip_if_empty(:ids))
    end::Users
    args = { ids: [1, 2, 3] }.freeze
    invocation = query.build(**args).use(:min, min: 1)
    statement, binds = invocation.resolve
    assert_equal [:ids], args.keys
    assert_same args[:ids], binds[:ids]
    events = []
    listener = Qsql.subscribe { |event| events << event }
    2.times { assert_equal [2, 3], invocation.call(db).keys }
    assert_equal [statement.label] * 2, events.map(&:label)
    assert_equal [statement.sql] * 2, events.map(&:sql)
    assert_equal({}, query.build(ids: []).use(:min, min: 1).call(db))
    error = assert_raises(ArgumentError) { query.build(**args).use(:min, min: "bad input").call(db) }
    assert_instance_of Qsql::InvalidBind, error.cause
    refute_includes error.message, "bad input"
    assert_equal 2, events.size
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def test_independent_concurrent_builders_share_only_the_canonical_statement
    query = queries { const_set(:N, value("SELECT :n::int /*inc*/").optional(:inc, "+ :i::int")) }::N
    results = 8.times.map { |n| Thread.new { query.build(n:).use(:inc, i: n + 1).resolve } }.map(&:value)
    results.each_with_index do |(statement, binds), n|
      assert_same query.variant(:inc), statement
      assert_equal({ n:, i: n + 1 }, binds)
    end
  end

  def test_call_before_resolve_seals_and_memoizes_frozen_pair
    query = queries do
      const_set(:Ids, column("SELECT id FROM users WHERE true /*older*/ /*smaller*/ ORDER BY id"))
      self::Ids.optional(:older, "AND id > :min").optional(:smaller, "AND id < :max")
    end::Ids
    inv = query.build.use(:smaller, max: 4).use(:older, min: 1)
    assert_equal [2, 3], inv.call(db)
    assert_raises(Qsql::Error) { inv.use(:older) }
    pair = inv.resolve
    assert_same pair, inv.resolve
    assert_predicate pair, :frozen?
    assert_predicate pair.last, :frozen?
    assert_same query.variant(:older, :smaller), pair.first
    assert_equal [2, 3], inv.call(db)
  end

  def test_repeated_exclusive_bind_cannot_replace_a_falsey_value
    query = queries do
      const_set(:Flag, value("SELECT true /*flag*/"))
      self::Flag.optional(:flag, "AND :enabled::boolean")
    end::Flag
    [false, nil].each do |value|
      inv = query.build.use(:flag, enabled: value)
      error = assert_raises(ArgumentError) { inv.use(:flag, enabled: true) }
      assert_includes error.message, ":enabled"
      assert_includes error.message, ":flag"
      refute_includes error.message, "base query"
      assert_equal({ enabled: value }, inv.use(:flag, enabled: value).resolve.last)
    end
  end

  def test_rejects_spoofed_keys_on_both_single_and_multiple_bind_parts
    query = queries do
      const_set(:Ids, column("SELECT id FROM users WHERE id < :limit /*older*/ /*pair*/ ORDER BY id"))
      self::Ids.optional(:older, "AND id > :min")
      self::Ids.optional(:pair, "AND id BETWEEN :lo AND :hi")
    end::Ids
    spoof = Class.new do
      def initialize(sym) = @sym = sym
      def hash = @sym.hash
      def eql?(other) = other == @sym
    end
    assert_raises(ArgumentError) { query.build(**{ spoof.new(:limit) => 5 }) }
    assert_raises(Qsql::DefinitionError) { query.build(limit: 5).use(spoof.new(:older), min: 1) }
    assert_raises(ArgumentError) { query.build(limit: 5).use(:older, **{ spoof.new(:min) => 1 }) }
    assert_raises(ArgumentError) { query.build(limit: 5).use(:pair, lo: 1, **{ spoof.new(:hi) => 4 }) }
  end

  def test_selections_and_conflicts_beyond_one_machine_word
    query = queries do
      markers = (1..70).map { |i| "/*p#{i}*/" }.join(" ")
      const_set(:Many, value("SELECT 0 #{markers} AS total"))
      (1..70).each { |i| self::Many.optional(:"p#{i}", "+ :b#{i}::int") }
      self::Many.optional(:alternative, p70: "- 1")
    end::Many
    inv = query.build.use(:p70, b70: 3).use(:p1, b1: 10)
    error = assert_raises(Qsql::DefinitionError) { inv.use(:alternative) }
    assert_includes error.message, "/*p70*/"
    assert_same query.variant(:p1, :p70), inv.resolve.first
    assert_equal 13, inv.call(db)
    assert_equal 10, query.build.use(:p1, b1: 10).call(db)
  end
end
