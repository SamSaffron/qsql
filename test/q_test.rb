# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "stringio"

class ReadingTest < QTest
  def test_one_returns_a_row_or_nil
    user = Forum::UserById.call(db, id: 2)
    assert_equal [2, "user2", "User Number 2", 2], [user.id, user.username, user.name, user.trust_level]
    assert_nil Forum::UserById.call(db, id: -1)
  end

  def test_many_returns_rows_in_order
    posts = Forum::TopicPosts.call(db, topic_id: 2, limit: 3)
    assert_equal [1, 2, 3], posts.map(&:post_number)
    assert_kind_of Q::Row, posts.first
  end

  def test_column_and_value
    assert_equal [4, 54, 104, 154], Forum::TopicIdsByAuthor.call(db, user_id: 5)
    q = queries do
      const_set(:Count, value("SELECT count(*) FROM users WHERE id > :id"))
      const_set(:Pairs, tuples("SELECT id, username FROM users WHERE id < :id ORDER BY id"))
    end
    assert_equal 40, q::Count.call(db, id: 10)
    assert_equal [[1, "user1"], [2, "user2"]], q::Pairs.call(db, id: 3)
  end

  def test_timestamps_without_a_zone_are_utc
    assert_equal Time.utc(2026, 1, 1, 0, 2), Forum::UserById.call(db, id: 2).created_at
  end

  def test_rows_convert_to_hashes_and_pattern_match
    user = Forum::UserById.call(db, id: 3)
    assert_equal({ id: 3, username: "user3", name: nil, trust_level: 3, created_at: Time.utc(2026, 1, 1, 0, 3) }, user.to_h)
    assert((user in { username: "user3", name: nil }))
  end

  def test_row_blocks_add_methods
    topics = Forum::LatestTopics.call(db, viewer: 1, limit: 5)
    assert_includes [true, false], topics.first.unread?
  end

  def test_binds_are_checked_by_name
    assert_match(/missing keyword: :id/, assert_raises(ArgumentError) { Forum::UserById.call(db) }.message)
    assert_match(/unknown keyword: :uid/, assert_raises(ArgumentError) { Forum::UserById.call(db, id: 1, uid: 2) }.message)
  end

  def test_binds_are_never_interpolated
    error = assert_raises(ArgumentError) { Forum::UserById.call(db, id: "1; DROP TABLE users") }
    assert_equal 'bind :id expects an integer, got "1; DROP TABLE users"', error.message
    assert_raises(ArgumentError) { Forum::UserById.call(db, id: 1.5) }
    assert_raises(ArgumentError) { Forum::TagNames.call(db, topic_ids: [1, "x"]) }
    assert_equal "user7", Forum::UserById.call(db, id: "7").username
    assert_equal 2, Forum::TagNames.call(db, topic_ids: %w[2]).size
    assert_nil Forum::UserById.call(db, id: nil)
  end

  def test_bind_parser_leaves_strings_casts_and_comments_alone
    sql, names = Q::SQL.number_binds(<<~SQL)
      SELECT ':a', ":b", x::int, $$ :c $$, to_char(t, 'HH24:MI') -- :d
      /* :e */ FROM t WHERE a = :a AND b = :b_2 AND c = :a
    SQL
    assert_equal %i[a b_2], names
    assert_includes sql, "WHERE a = $1 AND b = $2 AND c = $1"
    assert_includes sql, "':a', \":b\", x::int, $$ :c $$, to_char(t, 'HH24:MI') -- :d\n/* :e */"
  end
end

class WritingTest < QTest
  def test_exec_returns_rows_affected_and_value_returns_returning
    db.transaction do
      assert_equal 1, Forum::RenameUser.call(db, id: 1, name: "Renamed")
      assert_equal 0, Forum::RenameUser.call(db, id: -1, name: "Nobody")
      assert_equal "Renamed", Forum::UserById.call(db, id: 1).name
      assert_equal 4, Forum::MarkRead.call(db, topic_id: 1, viewer: 9, post_number: 4)
      assert_equal 4, Forum::MarkRead.call(db, topic_id: 1, viewer: 9, post_number: 2)
      raise "roll back"
    end
  rescue RuntimeError
    assert_equal "User Number 1", Forum::UserById.call(db, id: 1).name
  end
end

class ShapeTest < QTest
  def test_fragments_are_inlined
    assert_includes Forum::LatestTopics.sql, "FROM category_visibilities cv"
    refute_includes Forum::LatestTopics.sql, "{visible_to_viewer}"
  end

  def test_variants_switch_optional_parts_on
    all = Forum::LatestTopics.call(db, viewer: 1, limit: 200)
    staff = Forum::LatestTopics.variant(:in_category).call(db, viewer: 1, limit: 200, category_id: 2)
    assert_equal all.select { |t| t.category == "Staff" }.map(&:id), staff.map(&:id)
    both = Forum::LatestTopics.variant(:by_author, :in_category).call(db, viewer: 1, limit: 200, category_id: 2, author_id: 6)
    assert_equal all.select { |t| t.category == "Staff" && t.author == "user6" }.map(&:id), both.map(&:id)
    assert_same Forum::LatestTopics.variant(:in_category, :by_author), Forum::LatestTopics.variant(:by_author, :in_category)
  end

  def test_variants_must_be_declared
    error = assert_raises(Q::DefinitionError) { Forum::LatestTopics.variant(:nope) }
    assert_match(/unknown optional part :nope; declared: \[:in_category, :by_author\]/, error.message)
    error = assert_raises(Q::DefinitionError) { queries { const_set(:A, many("SELECT 1 AS a").optional(:x, "AND true")) } }
    assert_match(%r{no /\*x\*/ marker}, error.message)
  end

  def test_has_many_plucks_values
    topics = Forum::TopicList.call(db, viewer: 1, limit: 200)
    expected = db.pg.exec("SELECT tt.topic_id, array_agg(tags.name ORDER BY tt.tag_id) FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id GROUP BY 1")
                 .to_h { |row| [row["topic_id"].to_i, row["array_agg"].delete("{}").split(",")] }
    topics.each { |topic| assert_equal expected.fetch(topic.id, []), topic.tags }
  end

  def test_has_many_builds_child_rows_and_handles_repeated_parents
    q = queries do
      const_set(:Topics, many("SELECT id, title FROM topics WHERE id = ANY(:ids) UNION ALL SELECT id, title FROM topics WHERE id = 1 ORDER BY id"))
      const_set(:Posts, many("SELECT topic_id, post_number FROM posts WHERE topic_id = ANY(:topic_ids) ORDER BY post_number LIMIT 4"))
      self::Topics.has_many :posts, self::Posts, foreign_key: :topic_id
      const_set(:One, one("SELECT id FROM topics WHERE id = :id").has_many(:posts, self::Posts, foreign_key: :topic_id))
    end
    topics = q::Topics.with(:posts).call(db, ids: [1])
    assert_equal [[1, [1, 2, 3, 4]], [1, [1, 2, 3, 4]]], topics.map { |t| [t.id, t.posts.map(&:post_number)] }
    assert_equal 4, q::One.with(:posts).call(db, id: 1).posts.size
    assert_nil q::One.with(:posts).call(db, id: -1)
  end

  def test_unloaded_associations_raise_instead_of_querying
    error = assert_raises(Q::NotLoaded) { Forum::LatestTopics.call(db, viewer: 1, limit: 1).first.tags }
    assert_equal "Forum::LatestTopics#tags is not loaded; call it through .with(:tags)", error.message
  end

  def test_association_mistakes_fail_at_compile
    q = queries do
      const_set(:Topics, many("SELECT id FROM topics LIMIT 1"))
      const_set(:Bad, many("SELECT topic_id FROM posts WHERE topic_id = :topic_id"))
      self::Topics.has_many :posts, self::Bad, foreign_key: :topic_id
    end
    error = assert_raises(Q::DefinitionError) { q::Topics.with(:posts).call(db) }
    assert_match(/:topic_id in T\d+::Bad must be an array; write = ANY\(:topic_id\)/, error.message)
  end
end

class SchemaTest < QTest
  def columns(sql) = queries { const_set(:A, many(sql)) }::A.compile!(db).columns.to_h { |c| [c.name, [c.type, c.nullable]] }

  def test_types_and_nullability_come_from_the_catalog
    assert_equal({ "id" => ["int4", false], "name" => ["text", true], "created_at" => ["timestamp", false], "n" => ["int4", true] },
                 columns("SELECT id, name, created_at, trust_level + 1 AS n FROM users"))
  end

  def test_outer_joins_make_columns_nullable
    found = columns(<<~SQL)
      SELECT t.id, tu.last_read_post_number, u.username
      FROM topics t JOIN users u ON u.id = t.user_id LEFT JOIN topic_users tu ON tu.topic_id = t.id
    SQL
    assert_equal [false, true, false], found.values.map(&:last)
    found = columns("SELECT t.id, u.username FROM topics t RIGHT JOIN users u ON u.id = t.user_id")
    assert_equal [true, false], found.values.map(&:last)
    assert_equal [true, true], columns("SELECT t.id, u.username FROM topics t FULL JOIN users u ON u.id = t.user_id").values.map(&:last)
  end

  def test_aliases_override_nullability
    found = columns('SELECT count(*) AS "total!", id AS "maybe?" FROM users GROUP BY id')
    assert_equal({ "total" => ["int8", false], "maybe" => ["int4", true] }, found)
  end

  def test_columns_need_usable_unique_names
    assert_match(/column 1 is named "\?column\?"; give it a name with AS/, assert_raises(Q::DefinitionError) { columns("SELECT 1") }.message)
    assert_match(/column id is selected twice/, assert_raises(Q::DefinitionError) { columns("SELECT t.id, u.id FROM topics t, users u") }.message)
    assert_match(/column hash collides with a Ruby method/, assert_raises(Q::DefinitionError) { columns("SELECT 1 AS hash") }.message)
  end

  def test_binds_cannot_be_ruby_keywords
    error = assert_raises(Q::DefinitionError) { columns("SELECT id FROM users WHERE id < :end") }
    assert_match(/bind :end is a reserved word in Ruby; rename it/, error.message)
  end

  def test_queries_are_sealed_once_compiled
    assert_match(/already compiled/, assert_raises(Q::DefinitionError) { Forum::UserById.compile!(db).custom_plan }.message)
  end
end

class ConnectionTest < QTest
  def prepared = db.pg.exec("SELECT statement FROM pg_prepared_statements").column_values(0)

  def test_statements_are_prepared_once_and_named_in_the_sql
    db.pg.exec("DEALLOCATE ALL")
    Forum::UserById.call(db, id: 1)
    Forum::UserById.call(db, id: 2)
    assert_equal ["/* Forum::UserById */ SELECT id, username, name, trust_level, created_at\nFROM users\nWHERE id = $1"], prepared
  end

  def test_a_lost_prepared_statement_is_prepared_again
    Forum::UserById.call(db, id: 1)
    db.pg.exec("DEALLOCATE ALL")
    assert_equal "user1", Forum::UserById.call(db, id: 1).username
  end

  def test_custom_plan_queries_are_not_prepared
    db.pg.exec("DEALLOCATE ALL")
    assert_equal 5, Forum::TopicPosts.call(db, topic_id: 2, limit: 10).size
    assert_empty prepared
  end

  def test_prepare_false_never_prepares
    plain = Q::DB.new(PG.connect(db.pg.conninfo_hash.compact), prepare: false)
    assert_equal "user1", Forum::UserById.call(plain, id: 1).username
    assert_equal ["ruby"], Forum::TopicList.call(plain, viewer: 1, limit: 200).find { |t| t.id == 3 }.tags
    assert_empty plain.pg.exec("SELECT 1 FROM pg_prepared_statements").to_a
  ensure
    plain&.pg&.close
  end

  def test_connect_returns_one_db_per_connection
    assert_same db, Q.connect(db.pg)
  end
end

class CheckTest < QTest
  def test_every_example_statement_passes
    results = Q::Check.run(db, seq_scan_rows: 1_000_000)
    assert_equal [:ok], results.map(&:status).uniq, Q::Check.text(results)
    assert_equal 11, results.size
    assert_equal "ok   Forum::UserById  (id int4) -> {id int4, username text, name text?, trust_level int4, created_at timestamp} or nil",
                 Q::Check.text(results).lines.first.chomp
  end

  def test_failures_carry_the_postgres_hint_and_the_sql_line
    q = queries do
      const_set(:Typo, many(<<~SQL))
        SELECT t.id,
               t.titel
        FROM topics t
      SQL
    end
    result = Q::Check.run(db, [q::Typo]).first
    assert_equal :fail, result.status
    assert_equal "column t.titel does not exist. Perhaps you meant to reference the column \"t.title\".\n       t.titel", result.message
    assert_match(%r{\Atest/q_test.rb:\d+\z}, result.location)
  end

  def test_sequential_scans_of_big_tables_warn
    q = queries { const_set(:Scan, many("SELECT id FROM posts WHERE raw = :raw")) }
    result = Q::Check.run(db, [q::Scan], seq_scan_rows: 500).first
    assert_equal [:warn, "seq scan on posts (~2000 rows)"], [result.status, result.message]
    assert_equal :ok, Q::Check.run(db, [q::Scan], seq_scan_rows: 5000).first.status
  end

  def test_json_describes_every_statement
    entry = JSON.parse(Q::Check.json(Q::Check.run(db, [Forum::MarkRead]))).first
    assert_equal ["Forum::MarkRead", "ok", "value", "prepared"], entry.values_at("name", "status", "arity", "plan")
    assert_equal [{ "name" => "topic_id", "type" => "int4" }, { "name" => "viewer", "type" => "int4" }, { "name" => "post_number", "type" => "int4" }], entry["params"]
    assert_equal [{ "name" => "last_read_post_number", "type" => "int4", "nullable" => false }], entry["columns"]
  end

  def test_cli_checks_and_shows
    out = StringIO.new
    assert_equal 0, Q::CLI.run(%w[check --seq-scan-rows 1000000 examples/forum.rb], out: out)
    assert_match(/11 statements: 11 ok\z/, out.string.strip)
    out = StringIO.new
    assert_equal 0, Q::CLI.run(%w[show Forum::UserById examples/forum.rb], out: out)
    assert_includes out.string, "Class.new(Q::Row) do"
    assert_includes out.string, "WHERE id = $1"
    assert_equal 1, Q::CLI.run(%w[show Nope examples/forum.rb], out: StringIO.new)
    assert_equal 2, Q::CLI.run(%w[check], out: StringIO.new)
  end
end
