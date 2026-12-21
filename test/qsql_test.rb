# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "stringio"
require "bigdecimal"
require "date"

class ReadingTest < QsqlTest
  def test_one_returns_a_row_or_nil
    user = Forum::UserById.call(db, id: 2)
    assert_equal [2, "user2", "User Number 2", 2], [user.id, user.username, user.name, user.trust_level]
    assert_nil Forum::UserById.call(db, id: -1)
  end

  def test_many_returns_rows_in_order
    posts = Forum::TopicPosts.call(db, topic_id: 2, viewer: 2, limit: 3)
    assert_equal [1, 2, 3], posts.map(&:post_number)
    assert_kind_of Qsql::Row, posts.first
  end

  def test_topic_posts_checks_the_viewers_access_to_the_same_topic_id
    assert_equal [1, 2, 3], Forum::TopicPosts.call(db, topic_id: 5, viewer: 1, limit: 3).map(&:post_number)
    assert_empty Forum::TopicPosts.call(db, topic_id: 5, viewer: 2, limit: 3)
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

  def test_typed_unnest_binds_preserve_pairs_and_null_keys
    q = queries do
      const_set(:ByKeys, tuples(<<~SQL))
        SELECT e.shortcode, e.domain
        FROM (VALUES ('party', NULL), ('party', 'example.org'), ('wave', NULL), ('wave', 'example.org')) e(shortcode, domain)
        WHERE EXISTS (
          SELECT 1 FROM unnest(:shortcodes::text[], :domains::text[]) AS wanted(shortcode, domain)
          WHERE wanted.shortcode = e.shortcode AND wanted.domain IS NOT DISTINCT FROM e.domain
        )
        ORDER BY e.shortcode
      SQL
    end
    pairs = [["party", nil], ["wave", "example.org"], ["party", nil]]
    shortcodes, domains = pairs.transpose
    assert_equal pairs.uniq, q::ByKeys.call(db, shortcodes:, domains:)
    assert_empty q::ByKeys.call(db, shortcodes: [], domains: [])
  end

  def test_timestamps_without_a_zone_are_utc
    assert_equal Time.utc(2026, 1, 1, 0, 2), Forum::UserById.call(db, id: 2).created_at
  end

  def test_timestamp_binds_use_utc_without_changing_the_callers_time
    q = queries { const_set(:Stamp, value("SELECT :stamp::timestamp")) }
    stamp = Time.new(2026, 3, 4, 1, 2, 3.123456r, "+05:30")
    expected = Time.utc(2026, 3, 3, 19, 32, 3, 123456)
    assert_equal expected, q::Stamp.call(db, stamp:)
    assert_equal 19_800, stamp.utc_offset
    assert_equal expected, q::Stamp.call(db, stamp: stamp.freeze)
    assert_equal expected, q::Stamp.call(db, stamp: stamp.to_datetime)
  end

  def test_timestamp_and_timestamptz_truncate_sub_microseconds
    q = queries do
      const_set(:Ts, value("SELECT :at::timestamp"))
      const_set(:Tstz, value("SELECT :at::timestamptz"))
      const_set(:TsArr, value("SELECT :ats::timestamp[]"))
      const_set(:TstzArr, value("SELECT :ats::timestamptz[]"))
    end
    end_of_day = Time.utc(2026, 3, 4, 23, 59, 59, 999_999.999r).freeze
    offset_eod = Time.new(2026, 3, 4, 23, 59, 59.999999999r, "+05:30").freeze
    linux_now  = Time.utc(2026, 3, 4, 12, 0, 0, 123_456.789r).freeze
    pre_epoch  = Time.utc(1969, 12, 31, 23, 59, 59, 999_999.999r).freeze

    expected_eod    = Time.utc(2026, 3, 4, 23, 59, 59, 999_999)
    expected_offset = Time.utc(2026, 3, 4, 18, 29, 59, 999_999)
    expected_now    = Time.utc(2026, 3, 4, 12, 0, 0, 123_456)
    expected_pre    = Time.utc(1969, 12, 31, 23, 59, 59, 999_999)

    [q::Ts, q::Tstz].each do |stmt|
      assert_equal expected_eod, stmt.call(db, at: end_of_day).getutc
      assert_equal expected_offset, stmt.call(db, at: offset_eod).getutc
      assert_equal expected_offset, stmt.call(db, at: offset_eod.to_datetime).getutc
      assert_equal expected_now, stmt.call(db, at: linux_now).getutc
      assert_equal expected_pre, stmt.call(db, at: pre_epoch).getutc
    end

    ts_arr, tstz_arr = db.pipeline do |p|
      [
        p.call(q::TsArr, ats: [end_of_day, offset_eod.to_datetime, nil, pre_epoch]),
        p.call(q::TstzArr, ats: [end_of_day, offset_eod, linux_now, nil])
      ]
    end
    assert_equal [expected_eod, expected_offset, nil, expected_pre], ts_arr.value
    assert_equal [expected_eod, expected_offset, expected_now, nil], tstz_arr.value.map { |t| t&.getutc }
  end

  def test_pipeline_timestamp_array_keeps_frozen_times_and_nulls
    q = queries { const_set(:Stamps, value("SELECT :stamps::timestamp[]")) }
    stamp = Time.new(2026, 3, 4, 23, 0, 0, "-04:00").freeze
    handle = db.pipeline { |p| p.call(q::Stamps, stamps: [stamp, nil, stamp.to_datetime]) }
    expected = Time.utc(2026, 3, 5, 3)
    assert_equal [expected, nil, expected], handle.value
  end

  def test_inet_decodes_embedded_ipv4_in_scalars_and_arrays
    q = queries do
      const_set(:Addresses, one(<<~SQL))
        SELECT '::ffff:192.0.2.1'::inet AS addr, '::ffff:192.0.2.0/120'::cidr AS network,
               ARRAY['::192.0.2.1/120', NULL, '192.0.2.3/24', '2001:db8::1']::inet[] AS addresses
      SQL
    end
    row = q::Addresses.call(db)
    assert_equal IPAddr.new("::ffff:192.0.2.1"), row.addr
    assert_equal IPAddr.new("::ffff:192.0.2.0/120"), row.network
    assert_equal 120, row.network.prefix
    assert_equal [IPAddr.new("::192.0.2.0/120"), nil, IPAddr.new("192.0.2.0/24"), IPAddr.new("2001:db8::1")], row.addresses
    assert_equal [120, nil, 24, 128], row.addresses.map { |ip| ip&.prefix }
  end

  def test_json_and_jsonb_binds_round_trip_scalars_and_objects
    q = queries { const_set(:Json, one("SELECT :a::json AS a, :b::jsonb AS b")) }
    binds = { a: "scalar", b: { "items" => [nil, false, 2] } }
    assert_equal binds, q::Json.call(db, **binds).to_h
    handle = db.pipeline { |p| p.call(q::Json, **binds) }
    assert_equal binds, handle.value.to_h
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

  def test_missing_columns_explain_the_row_shape_and_query_location
    row = Forum::UserById.call(db, id: 1)
    assert row.respond_to?(:username)
    refute row.respond_to?(:excerpt)
    error = assert_raises(NoMethodError) { row.excerpt }
    assert_equal :excerpt, error.name
    assert_same row, error.receiver
    assert_equal "row(Forum::UserById) has no column 'excerpt'. Columns: id, username, name, trust_level, created_at. Add it to the SELECT at #{Forum::UserById.location}", error.message
    refute row.respond_to?(:[])
    assert_match(/one row, not a keyed hash.*index_by\/group_by/, assert_raises(NoMethodError) { row[1] }.message)
  end

  def test_binds_are_checked_by_name
    missing = assert_raises(ArgumentError) { Forum::UserById.call(db) }
    assert_equal "Forum::UserById missing bind :id (expects: id)", missing.message
    assert_equal "missing keyword: :id", missing.cause.message
    unknown = assert_raises(ArgumentError) { Forum::UserById.call(db, id: 1, uid: 2) }
    assert_equal "Forum::UserById unknown bind :uid (expects: id)", unknown.message
    assert_equal "unknown keyword: :uid", unknown.cause.message
  end

  def test_without_diagnostics_call_is_the_implementation
    previous = Qsql.diagnostics
    Qsql.diagnostics = false
    q = queries { const_set(:ById, one("SELECT id FROM users WHERE id = :id")) }
    q::ById.call(db, id: 1)
    assert_equal :execute_call, q::ById.method(:call).original_name
    assert_equal "missing keyword: :id", assert_raises(ArgumentError) { q::ById.call(db) }.message
    assert_equal :encode_pipeline_params, q::ById.method(:pipeline_params).original_name
  ensure
    Qsql.diagnostics = previous
  end

  def test_bind_errors_name_the_selected_variant_and_its_binds
    q = queries do
      const_set(:Topics, many("SELECT id FROM topics WHERE user_id = :viewer /*older*/ /*small*/"))
      self::Topics.optional(:older, "AND id < :before").optional(:small, "LIMIT :per_page")
    end
    statement = q::Topics.variant(:small, :older)
    message = "#{q}::Topics[older, small] missing bind :before; unknown bind :offset (expects: viewer, before, per_page)"
    [-> { statement.call(db, viewer: 1, per_page: 5, offset: 0) },
     -> { db.pipeline { |p| p.call(statement, viewer: 1, per_page: 5, offset: 0) } }].each do |call|
      error = assert_raises(ArgumentError, &call)
      assert_equal message, error.message
      assert_instance_of ArgumentError, error.cause
    end
  end

  def test_binds_are_never_interpolated
    error = assert_raises(ArgumentError) { Forum::UserById.call(db, id: "sample-private-id") }
    assert_equal "Forum::UserById (#{Forum::UserById.location}): bind :id expects an integer, got String", error.message
    refute_includes error.cause.message, "sample-private-id"
    assert_raises(ArgumentError) { Forum::UserById.call(db, id: 1.5) }
    assert_raises(ArgumentError) { Forum::UserById.call(db, id: :"1") }
    member = assert_raises(ArgumentError) { Forum::TagNames.call(db, topic_ids: [1, "sample-private-id"]) }
    prefix = "Forum::TagNames (#{Forum::TagNames.location}): "
    assert_equal "#{prefix}bind :topic_ids expects an integer, got String", member.message
    assert_equal "#{prefix}bind :topic_ids expects an array of integers, got Integer", assert_raises(ArgumentError) { Forum::TagNames.call(db, topic_ids: 5) }.message
    assert_equal "user7", Forum::UserById.call(db, id: "7").username
    assert_equal 2, Forum::TagNames.call(db, topic_ids: %w[2]).size
    assert_nil Forum::UserById.call(db, id: nil)
  end

  def test_typed_bind_errors_include_the_variant_location_without_diagnostics
    previous = Qsql.diagnostics
    Qsql.diagnostics = false
    q = queries do
      const_set(:Lookup, value("SELECT :id::int /*upper*/ /*lower*/ AS n"))
      self::Lookup.optional(:upper, "+ :high::int").optional(:lower, "- :low::int")
    end
    statement = q::Lookup.variant(:upper, :lower)
    binds = { id: 1, high: 2, low: "private" }
    message = "#{q}::Lookup[lower,upper] (#{q::Lookup.location}): bind :low expects an integer, got String"
    assert_equal message, assert_raises(ArgumentError) { statement.call(db, **binds) }.message
    assert_equal message, assert_raises(ArgumentError) { db.pipeline { |p| p.call(statement, **binds) } }.message
    assert_equal 2, statement.call(db, **binds.merge(low: 1))
  ensure
    Qsql.diagnostics = previous
  end

  def test_bind_parser_leaves_strings_casts_and_comments_alone
    sql, names = Qsql::SQL.number_binds(<<~'SQL')
      SELECT ':a', ":b", x::int, $$ :c $$, $fn$ :c $fn$, to_char(t, 'HH24:MI'), E'it\'s :f', 'back\' -- :d
      /* :e /* nested :g */ :h */ FROM t WHERE a = :a AND b = :b_2 AND c = :a
    SQL
    assert_equal %i[a b_2], names
    assert_includes sql, "WHERE a = $1 AND b = $2 AND c = $1"
    assert_includes sql, %q{':a', ":b", x::int, $$ :c $$, $fn$ :c $fn$, to_char(t, 'HH24:MI'), E'it\'s :f', 'back\' -- :d}
    assert_includes sql, "/* :e /* nested :g */ :h */"
  end

  def test_positional_binds_are_rejected
    error = assert_raises(Qsql::DefinitionError) { queries { const_set(:A, value("SELECT id FROM users WHERE id = $1 AND id < :max")) }::A.compile!(db) }
    assert_match(/found \$1; use :named binds only/, error.message)
  end

  def test_values_keep_their_types
    q = queries do
      const_set(:Types, one(<<~SQL))
        SELECT :n::numeric AS n, :j::jsonb AS j, :u::uuid AS u, :m::mood AS m, :moods::mood[] AS moods, :texts::text[] AS texts,
               :ints::int8[] AS ints, :at::timestamptz AS at, :naive::timestamp AS naive, :day::date AS day, :f::float8 AS f, :b::bool AS b
      SQL
    end
    at = Time.utc(2026, 3, 4, 5, 6, 7, 891_234)
    row = q::Types.call(db, n: BigDecimal("12.340"), j: { "a" => [1, nil] }, u: "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", m: "sad", moods: %w[ok sad],
                            texts: ["a", "b c", nil, 'q"uote'], ints: [], at: at, naive: at, day: Date.new(2026, 3, 4), f: 0.1, b: false)
    assert_equal [BigDecimal("12.34"), { "a" => [1, nil] }, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", "sad"], [row.n, row.j, row.u, row.m]
    assert_equal ["{ok,sad}", ["a", "b c", nil, 'q"uote'], []], [row.moods, row.texts, row.ints]
    assert_equal [at, at, 0, Date.new(2026, 3, 4), 0.1, false], [row.at, row.naive, row.naive.utc_offset, row.day, row.f, row.b]
  end

  def test_binary_and_text_results_decode_to_the_same_values
    q = queries do
      const_set(:Binary, one("SELECT id, username, name, trust_level, created_at, created_at::date AS day, id > 1 AS later FROM users WHERE id = :id"))
      const_set(:Text, one("SELECT id, username, name, trust_level, created_at, created_at::date AS day, id > 1 AS later, 1.5::numeric AS forces_text FROM users WHERE id = :id"))
    end
    binary, text = q::Binary.call(db, id: 3), q::Text.call(db, id: 3)
    assert_equal [1, 0], [q::Binary.format, q::Text.format]
    assert_equal text.to_h.except(:forces_text), binary.to_h
    assert_equal [Encoding::UTF_8, 0], [binary.username.encoding, binary.created_at.utc_offset]
  end

  def test_an_application_type_map_on_the_connection_changes_nothing
    typed = PG.connect(db.pg.conninfo_hash.compact)
    typed.type_map_for_results = PG::BasicTypeMapForResults.new(typed)
    other = Qsql::DB.new(typed)
    q = queries { const_set(:Joined, many("SELECT t.id, tu.last_read_post_number FROM topics t LEFT JOIN topic_users tu ON tu.topic_id = t.id LIMIT 1")) }
    assert_equal [false, true], q::Joined.compile!(other).columns.map(&:nullable)
    assert_equal :ok, Qsql::Check.run(other, [q::Joined]).first.status
  ensure
    typed&.close
  end
end

class WritingTest < QsqlTest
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

  def test_transactions_commit_only_when_the_block_finishes
    rename = ->(name) { Forum::RenameUser.call(db, id: 2, name: name) }
    assert_equal 1, db.transaction { rename.("Committed") }
    assert_equal "Committed", Forum::UserById.call(db, id: 2).name
    catch(:out) { db.transaction { rename.("Thrown"); throw :out } }
    assert_equal ["Committed", PG::PQTRANS_IDLE], [Forum::UserById.call(db, id: 2).name, db.pg.transaction_status]
    rename.("User Number 2")
  end

  def test_transactions_do_not_nest_or_take_over_an_open_one
    # Another connection test may have discarded the server cache. Warm before BEGIN, where
    # a lost statement can be prepared again without aborting a transaction.
    Forum::RenameUser.call(db, id: -1, name: "Nobody")
    db.pg.exec("BEGIN")
    Forum::RenameUser.call(db, id: 2, name: "Outer")
    error = assert_raises(Qsql::Error) { db.transaction { flunk } }
    assert_match(/already in a transaction/, error.message)
    assert_equal PG::PQTRANS_INTRANS, db.pg.transaction_status
    db.pg.exec("ROLLBACK")
    assert_equal "User Number 2", Forum::UserById.call(db, id: 2).name
  ensure
    db.pg.exec("ROLLBACK") unless db.pg.transaction_status == PG::PQTRANS_IDLE
  end

  def test_writes_declare_what_they_return
    assert_match(/an exec query returns the number of rows affected; to read RETURNING use value, one or many/,
                 assert_raises(Qsql::DefinitionError) { queries { const_set(:A, exec("UPDATE users SET name = name WHERE id = :id RETURNING id")) }::A.compile!(db) }.message)
    assert_match(/a value query returns one column; this selects 2/,
                 assert_raises(Qsql::DefinitionError) { queries { const_set(:A, value("SELECT id, name FROM users")) }::A.compile!(db) }.message)
    assert_match(/a many query must return columns; use exec/,
                 assert_raises(Qsql::DefinitionError) { queries { const_set(:A, many("UPDATE users SET name = name WHERE id = :id")) }::A.compile!(db) }.message)
  end
end

class ShapeTest < QsqlTest
  def test_fragments_are_inlined
    assert_includes Forum::LatestTopics.compile!(db).sql, "FROM category_visibilities cv"
    refute_includes Forum::LatestTopics.sql, "{visible_to_viewer}"
  end

  def test_fragments_and_markers_inside_literals_are_left_alone
    q = queries do
      fragment :live, "true"
      const_set(:A, value("SELECT '{live} /*on*/' || ' -- {live}' AS v WHERE {live} /*on*/").optional(:on, "AND 1 = :one"))
    end
    assert_equal "{live} /*on*/ -- {live}", q::A.call(db)
    assert_equal "{live} /*on*/ -- {live}", q::A.variant(:on).call(db, one: 1)
    assert_nil q::A.variant(:on).call(db, one: 2)
    error = assert_raises(Qsql::DefinitionError) { queries { const_set(:B, value("SELECT 1 AS a WHERE {nope}")) } }
    assert_match(%r{\Atest/qsql_test.rb:\d+: unknown fragment \{nope\}; declared: \[\]\z}, error.message)
  end

  def test_duplicate_fragment_names_report_both_declarations
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    first = second = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        first = __LINE__ + 1
        fragment :live, "true"
        second = __LINE__ + 1
        fragment "live", "false"
      end
    end
    assert_equal "#{path}:#{second}: fragment {live} already declared at #{path}:#{first}; use a different name", error.message
  end

  def test_duplicate_optional_parts_report_both_declarations
    path = __FILE__.delete_prefix("#{Dir.pwd}/")
    first = second = nil
    error = assert_raises(Qsql::DefinitionError) do
      queries do
        const_set(:A, value("SELECT 1 WHERE true /*filter*/"))
        first = __LINE__ + 1
        self::A.optional(:filter, "AND 1 = 1")
        second = __LINE__ + 1
        self::A.optional("filter", "AND 1 = 2")
      end
    end
    assert_equal "#{path}:#{second}: optional part :filter already declared at #{path}:#{first}; use a different name", error.message
  end

  def test_variants_switch_optional_parts_on
    all = Forum::LatestTopics.call(db, viewer: 1, limit: 200)
    staff = Forum::LatestTopics.variant(:in_category).call(db, viewer: 1, limit: 200, category_id: 2)
    assert_equal all.select { |t| t.category == "Staff" }.map(&:id), staff.map(&:id)
    both = Forum::LatestTopics.variant(:by_author, :in_category).call(db, viewer: 1, limit: 200, category_id: 2, author_id: 6)
    assert_equal all.select { |t| t.category == "Staff" && t.author == "user6" }.map(&:id), both.map(&:id)
    assert_same Forum::LatestTopics.variant(:in_category, :by_author), Forum::LatestTopics.variant(:by_author, :by_author, :in_category)
  end

  def test_topic_list_in_category_respects_viewer_access
    allowed = Forum::TopicListInCategory.call(db, viewer: 1, category_id: 2, limit: 30)
    refute_empty allowed
    assert allowed.all? { |topic| topic.category == "Staff" }
    assert_empty Forum::TopicListInCategory.call(db, viewer: 2, category_id: 2, limit: 30)
  end

  def test_optional_part_can_replace_multiple_markers_and_use_fragments
    q = queries do
      fragment :matches, "u.id = :viewer"
      const_set(:Topics, column(<<~SQL))
        SELECT t.id FROM topics t
        /*join_author*/
        WHERE t.id < 5 /*author_filter*/ ORDER BY t.id
      SQL
      self::Topics.optional(:own, join_author: "JOIN users u ON u.id = t.user_id", author_filter: "AND {matches}")
      self::Topics.optional(:other, author_filter: "AND t.user_id <> :viewer")
    end
    assert_equal [1, 2, 3, 4], q::Topics.call(db)
    assert_equal [1], q::Topics.variant(:own).call(db, viewer: 2)
    assert_equal [2, 3, 4], q::Topics.variant(:other).call(db, viewer: 2)
    error = assert_raises(Qsql::DefinitionError) { q::Topics.variant(:own, :other) }
    assert_match(%r{optional parts :other and :own both replace /\*author_filter\*/, so they are alternatives}, error.message)
    refute_includes q::Topics.sql, "/*join_author*/"
  end

  def test_a_variant_load_plan_works_before_the_base_query_is_compiled
    q = queries do
      const_set(:Topics, many("SELECT id FROM topics WHERE id < 4 /*two*/ ORDER BY id").optional(:two, "AND id = 2"))
      const_set(:Tags, many("SELECT tt.topic_id, tags.name FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id WHERE tt.topic_id = ANY(:ids) AND tags.name <> :hidden"))
      const_set(:Plain, many("SELECT 1 AS id, :hidden::text AS hidden"))
      self::Topics.has_many :tags, self::Tags, foreign_key: :topic_id, pluck: :name
      self::Plain.has_many :tags, self::Tags, foreign_key: :topic_id, pluck: :name
    end
    error = assert_raises(Qsql::DefinitionError) { q::Topics.variant(:two).with(:tags).call(db) }
    assert_match(/Tags takes :hidden, which T\d+::Topics does not; a child can only share its parent's binds/, error.message)
    assert_equal [%w[support]], q::Plain.with(:tags).call(db, hidden: "ruby").map(&:tags)
  end

  def test_children_nobody_asked_for_are_an_error_and_null_keys_are_skipped
    q = queries do
      const_set(:Parents, many("SELECT NULLIF(id, 2) AS id FROM topics WHERE id < 4 ORDER BY topics.id"))
      const_set(:Stray, many("SELECT topic_id, tag_id FROM topic_tags WHERE topic_id = ANY(:ids) OR topic_id = 9"))
      const_set(:Fine, many("SELECT topic_id, tag_id FROM topic_tags WHERE topic_id = ANY(:ids)"))
      self::Parents.has_many :stray, self::Stray, foreign_key: :topic_id
      self::Parents.has_many :fine, self::Fine, foreign_key: :topic_id, pluck: :tag_id
    end
    assert_equal [[1, [2]], [nil, []], [3, [1]]], q::Parents.with(:fine).call(db).map { |p| [p.id, p.fine] }
    error = assert_raises(Qsql::Error) { q::Parents.with(:stray).call(db) }
    assert_match(/has_many :stray: T\d+::Stray returned topic_id 9, which no parent row has as its id/, error.message)
  end

  def test_variants_compile_on_first_call_in_any_part_order
    q = queries do
      const_set(:Topics, column("SELECT id FROM topics WHERE id < 10 /*odd*/ /*small*/ ORDER BY id"))
      self::Topics.optional(:odd, "AND id % 2 = 1").optional(:small, "AND id < :max")
    end
    statement = q::Topics.variant(:small, :odd)
    refute statement.compiled?
    assert_equal [1, 3], statement.call(db, max: 5)
    assert_same statement, q::Topics.variant(:odd, :small)
    assert_same statement, q::Topics.variant(:small, :odd)
  end

  def test_combinations_respect_alternatives_and_the_limit
    q = queries do
      const_set(:Topics, column("SELECT id FROM topics WHERE true /*a*/ /*b*/ /*c*/"))
      self::Topics.optional(:a1, a: "AND id > 1").optional(:a2, a: "AND id > 2").optional(:b, "AND id > 3")
      self::Topics.optional(:ac, a: "AND id > 4", c: "AND id > 5")
    end
    combos = q::Topics.combinations(100)
    assert_equal [[], [:a1], [:a2], [:b], [:a1, :b], [:a2, :b], [:ac], [:b, :ac]], combos
    assert_nil q::Topics.combinations(7)
  end

  def test_writes_are_classified_from_the_sql_not_the_declaration
    w = ->(sql) { Qsql::SQL.write_reason(sql) }
    assert_nil w.("SELECT id FROM topics WHERE title = 'update me' -- delete\n")
    assert_nil w.("/* update */ WITH x AS (SELECT 1) SELECT * FROM x")
    assert_nil w.(%(SELECT "delete" FROM t))
    assert_nil w.("SELECT updated_at, inserted FROM t")
    assert_nil w.("SELECT key, share FROM positions")
    assert_nil w.("SELECT id, update, delete, insert, merge FROM permissions")
    assert_nil w.("SELECT id, substring(name FROM 1 FOR share) FROM items")
    assert_nil w.("SELECT id, overlay(name PLACING 'x' FROM 1 FOR update) FROM items")
    assert_nil w.("SELECT id FROM items WHERE x = :update")
    assert_nil w.("EXPLAIN SELECT analyze FROM t")
    assert_nil w.("WITH update AS (SELECT 1) SELECT * FROM update")
    assert_nil w.("WITH données AS (SELECT 1) SELECT * FROM données")
    assert_nil w.("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SEARCH DEPTH FIRST BY n SET seq CYCLE n SET is_cycle TO 'Y' DEFAULT 'N' USING path SELECT * FROM t")
    assert_nil w.("DECLARE c CURSOR FOR SELECT id FROM t")
    assert_nil w.("DECLARE c SCROLL BINARY INSENSITIVE CURSOR WITHOUT HOLD FOR SELECT id FROM t")
    assert_nil w.("DECLARE c INSENSITIVE NO SCROLL CURSOR WITHOUT HOLD FOR SELECT id FROM t")
    assert_equal "FOR SHARE", w.("SELECT id FROM topics FOR SHARE")
    assert_equal "FOR SHARE", w.("SELECT id FROM topics FOR KEY SHARE")
    assert_equal "FOR SHARE", w.("SELECT id, substring(name FROM 1 FOR (SELECT n FROM t FOR SHARE)) FROM items")
    assert_equal "FOR SHARE", w.("(SELECT 1) UNION (SELECT 2) FOR SHARE")
    assert_equal "SELECT INTO", w.("SELECT id INTO TEMP topic_copy FROM topics")
    assert_equal "SELECT INTO", w.("SELECT t.* INTO TEMP copy FROM t")
    assert_equal "SELECT INTO", w.("SELECT (t).* INTO x FROM t")
    assert_equal "EXECUTE", w.("EXECUTE saved_statement")
    assert_equal "UPDATE", w.("UPDATE users SET name = $1 RETURNING id")
    assert_equal "INSERT", w.("  INSERT INTO t VALUES (1)")
    assert_equal "DELETE", w.("WITH gone AS (DELETE FROM t RETURNING id) SELECT count(*) FROM gone")
    assert_equal "UPDATE", w.("WITH x AS (SELECT 1) UPDATE t SET a = 1 FROM x")
    assert_equal "UPDATE", w.("SELECT id FROM topics FOR UPDATE SKIP LOCKED")
    assert_equal "UPDATE", w.("SELECT id FROM topics FOR NO KEY UPDATE")
    assert_equal "UPDATE", w.("SELECT * FROM t WHERE id = 1. FOR UPDATE")
    assert_equal "UPDATE", w.("SELECT * FROM t WHERE id = .5 FOR UPDATE")
    assert_equal "UPDATE", w.("DECLARE c CURSOR FOR SELECT * FROM t FOR UPDATE")
    assert_equal "DECLARE", w.("DECLARE c CURSOR WITH HOLD FOR SELECT * FROM t")
    assert_equal "TRUNCATE", w.("TRUNCATE t")
    assert_equal "UPDATE", w.("EXPLAIN ANALYZE UPDATE t SET a = 1")
    assert_equal "EXPLAIN ANALYZE", w.("EXPLAIN (ANALYZE) SELECT volatile_fn()")
    assert_equal "EXPLAIN ANALYZE", w.("EXPLAIN (ANALYSE) SELECT volatile_fn()")
    assert_equal "EXPLAIN ANALYZE", w.("EXPLAIN ANALYZE SELECT 1")
    assert_equal "EXPLAIN ANALYZE", w.("EXPLAIN ANALYSE SELECT 1")
    assert_equal "PREPARE", w.("PREPARE p AS DROP TABLE users")
    assert_equal "SET", w.("SET ROLE postgres")
    assert_equal "SET", w.("SET default_transaction_read_only = off")
    assert_equal "RESET", w.("RESET ROLE")
    assert_equal "DISCARD", w.("DISCARD ALL")
    assert_equal "LISTEN", w.("LISTEN events")
    assert_equal "UNLISTEN", w.("UNLISTEN *")
    assert_equal "DROP", w.("SELECT 1; DROP TABLE users")
    q = queries { const_set(:Rename, one("UPDATE users SET name = name WHERE id = :id RETURNING id")) }
    assert q::Rename.compile!(db).write?
    refute Forum::UserById.compile!(db).write?
  end

  def test_variants_must_be_declared
    error = assert_raises(Qsql::DefinitionError) { Forum::LatestTopics.variant(:nope) }
    assert_match(/unknown optional part :nope; declared: \[:in_category, :by_author\]/, error.message)
    error = assert_raises(Qsql::DefinitionError) { queries { const_set(:A, many("SELECT 1 AS a").optional(:x, "AND true")) } }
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
    error = assert_raises(Qsql::NotLoaded) { Forum::LatestTopics.call(db, viewer: 1, limit: 1).first.tags }
    assert_equal "Forum::LatestTopics#tags is not loaded; call it through .with(:tags)", error.message
  end

  def test_association_mistakes_fail_at_compile
    q = queries do
      const_set(:Topics, many("SELECT id FROM topics LIMIT 1"))
      const_set(:Bad, many("SELECT topic_id FROM posts WHERE topic_id = :topic_id"))
      self::Topics.has_many :posts, self::Bad, foreign_key: :topic_id
    end
    error = assert_raises(Qsql::DefinitionError) { q::Topics.with(:posts).call(db) }
    assert_match(/Bad needs one array bind for the parent keys, as in = ANY\(:ids\)/, error.message)
    error = assert_raises(Qsql::DefinitionError) { queries { const_set(:A, many("SELECT 1 AS id")).has_many(:to_h, q::Bad, foreign_key: :topic_id) } }
    assert_match(/:to_h cannot be an association name/, error.message)
  end
end

class SchemaTest < QsqlTest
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
    assert_match(/column 1 is named "\?column\?"; give it a name with AS/, assert_raises(Qsql::DefinitionError) { columns("SELECT 1") }.message)
    assert_match(/column id is selected twice/, assert_raises(Qsql::DefinitionError) { columns("SELECT t.id, u.id FROM topics t, users u") }.message)
    assert_match(/column hash collides with a Ruby method/, assert_raises(Qsql::DefinitionError) { columns("SELECT 1 AS hash") }.message)
    assert_match(/column to_h collides with a Ruby method/, assert_raises(Qsql::DefinitionError) { columns("SELECT 1 AS to_h") }.message)
  end

  def test_columns_may_be_ruby_keywords
    row = queries { const_set(:A, one('SELECT 1 AS "end", 2 AS "class_name", 3 AS "in"')) }::A.call(db)
    assert_equal [1, 3, { end: 1, class_name: 2, in: 3 }], [row.end, row.in, row.to_h]
  end

  def test_grouping_sets_and_partitions_keep_columns_nullable
    assert_equal [true, true], columns("SELECT trust_level, count(*) AS n FROM users GROUP BY ROLLUP (trust_level)").values.map(&:last)
    db.pg.exec("DROP TABLE IF EXISTS events; CREATE TABLE events (id integer NOT NULL, user_id integer NOT NULL) PARTITION BY RANGE (id);
                CREATE TABLE events_1 PARTITION OF events FOR VALUES FROM (0) TO (100)")
    assert_equal [false, true], columns("SELECT u.id, e.user_id FROM users u LEFT JOIN events e ON e.user_id = u.id").values.map(&:last)
  end

  def test_nullability_ignores_comments_literals_labels_and_left_function
    before = Qsql.queries
    mod = Object.const_set(:Cube, Module.new { extend Qsql::Queries })
    mod.module_eval do
      const_set(:ById, one("SELECT id, username, left(username, 4) AS preview, 'rollup' AS kind -- cube\nFROM users WHERE id = :id"))
    end
    explains = 0
    catalog = db.method(:catalog)
    db.define_singleton_method(:catalog) do |sql, *args|
      explains += 1 if sql.start_with?("EXPLAIN")
      catalog.call(sql, *args)
    end
    mod::ById.compile!(db)
    assert_equal 0, explains
    nullability = mod::ById.columns.to_h { |col| [col.name, col.nullable] }
    assert_equal({ "id" => false, "username" => false, "preview" => true, "kind" => true }, nullability)
  ensure
    db.singleton_class.send(:remove_method, :catalog) if db.singleton_class.method_defined?(:catalog, false)
    Object.send(:remove_const, :Cube) if Object.const_defined?(:Cube, false)
    Qsql.replace_queries(before) if before
  end

  def test_row_private_kernel_methods_and_raise_column_preserve_errors
    helper = Module.new do
      private def included_secret = :hidden
    end
    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS id"))
      const_set(:WithRaise, one("SELECT 1 AS id, 2 AS raise").has_many(:tags, self::Child, foreign_key: :id).row do
        include helper
        private def row_secret = :secret
        protected def row_protected = :prot
      end)
    end
    row = q::WithRaise.call(db)
    assert_equal 2, row.raise
    assert_raises(Qsql::NotLoaded) { row.tags }
    %i[missing format select open].each do |name|
      error = assert_raises(NoMethodError) { row.public_send(name) }
      assert_includes error.message, "has no column '#{name}'"
      assert_includes error.message, "Add it to the SELECT at"
    end
    assert_match(/private method 'row_secret'/, assert_raises(NoMethodError) { row.row_secret }.message)
    assert_match(/private method 'included_secret'/, assert_raises(NoMethodError) { row.included_secret }.message)
    assert_match(/protected method 'row_protected'/, assert_raises(NoMethodError) { row.row_protected }.message)
  end

  def test_definition_validations_reject_bad_names_duplicates_and_children
    assert_raises(Qsql::DefinitionError) { queries { fragment :"bad-name", "1 = 1" } }
    assert_raises(Qsql::DefinitionError) { queries { fragment :good, 123 } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Bad, many(123)) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id /*m*/")).optional(:"a,b", m: "AND true") } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id /*m*/")).optional(:"*/; DROP TABLE users; --", m: "AND true") } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id /*m*/")).optional(:empty, {}) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id /*m*/")).optional(:bad_val, 123) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id /*m*/")).optional(:bad_marker, "m*/" => "AND true") } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id")).has_many(:tags, "not a statement", foreign_key: :id) } }

    error = assert_raises(Qsql::DefinitionError) do
      queries do
        const_set(:Child, many("SELECT unnest(:ids::int[]) AS id"))
        const_set(:Q, many("SELECT 1 AS id")).has_many(:tags, self::Child, foreign_key: :id).has_many(:tags, self::Child, foreign_key: :id)
      end
    end
    assert_includes error.message, "association :tags already declared at"

    error = assert_raises(Qsql::DefinitionError) do
      queries { const_set(:Q, many("SELECT 1 AS id WHERE 1 = ANY(:a) AND 1 = ANY(:b)")).skip_if_empty(:a).skip_if_empty(:b) }
    end
    assert_includes error.message, "already skipping on empty :a"

    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS id"))
      const_set(:Q, many("SELECT 1 AS id")).has_many("tags", self::Child, foreign_key: :id)
    end
    assert_equal [1], q::Q.with(:tags).call(db).first.tags.map(&:id)
  end

  def test_queries_returns_frozen_snapshot
    assert_predicate Qsql.queries, :frozen?
  end

  def test_binds_cannot_be_ruby_keywords
    error = assert_raises(Qsql::DefinitionError) { columns("SELECT id FROM users WHERE id < :end") }
    assert_match(/bind :end is a reserved word in Ruby; rename it/, error.message)
    error = assert_raises(Qsql::DefinitionError) { columns("SELECT :_1::int AS id") }
    assert_includes error.message, "bind :_1 is a reserved word"
  end

  def test_queries_are_sealed_once_compiled
    assert_match(/already compiled/, assert_raises(Qsql::DefinitionError) { Forum::UserById.compile!(db).custom_plan }.message)
  end
end

class ConnectionTest < QsqlTest
  def prepared
    pooled? ? db.prepared : db.pg.exec("SELECT statement FROM pg_prepared_statements").column_values(0)
  end

  # These tests drop statements behind qsql's back on the shared connection. Inside a later test's
  # transaction a stale one is (correctly) not re-prepared, so leave both sides empty and in step.
  def teardown
    db.pg.exec("ROLLBACK") unless db.pg.transaction_status == PG::PQTRANS_IDLE
    db.reset_session!(:deallocate_all)
  end

  def test_statements_are_prepared_once_and_named_in_the_sql
    db.reset_session!(:deallocate_all)
    Forum::UserById.call(db, id: 1)
    Forum::UserById.call(db, id: 2)
    return assert_equal [Forum::UserById.pg_name], prepared if pooled?
    assert_equal ["/* Forum::UserById */ SELECT id, username, name, trust_level, created_at\nFROM users\nWHERE id = $1"], prepared
  end

  def test_a_lost_prepared_statement_is_prepared_again
    Forum::UserById.call(db, id: 1)
    db.pg.exec("DEALLOCATE ALL").clear
    db.session_reset! if pooled? # an explicit reset clears the frontend namespace too
    assert_equal "user1", Forum::UserById.call(db, id: 1).username
  end

  def test_session_reset_sql_cannot_be_declared_as_a_query
    q = queries { const_set(:Reset, exec("/* reset */ DEALLOCATE PREPARE ALL;")) }
    assert_match(/db.reset_session!/, assert_raises(Qsql::DefinitionError) { q::Reset.call(db) }.message)
  end

  def test_a_lost_direct_write_is_not_replayed
    skip "requires direct PostgreSQL's missing Bind error (see PgBouncerTest)" if pooled?
    q = queries { const_set(:Write, exec("UPDATE users SET username = username WHERE id = :id")) }
    assert_equal 1, q::Write.call(db, id: 1)
    db.pg.exec("DEALLOCATE ALL").clear
    assert_raises(PG::InvalidSqlStatementName) { q::Write.call(db, id: 1) }
    assert_equal 1, q::Write.call(db, id: 1)
  end

  def test_custom_plan_queries_are_not_prepared
    db.reset_session!(:deallocate_all)
    assert_equal 5, Forum::TopicPosts.call(db, topic_id: 2, viewer: 2, limit: 10).size
    assert_empty prepared
  end

  def test_custom_plan_parts_only_leave_matching_variants_unprepared
    db.reset_session!(:deallocate_all)
    q = queries do
      const_set(:Topics, column("SELECT id FROM topics WHERE visible /*in_category*/ /*by_author*/ ORDER BY id LIMIT :limit"))
      self::Topics.optional(:in_category, "AND category_id = :category_id")
      self::Topics.optional(:by_author, "AND user_id = :author_id")
    end
    pre_variant = q::Topics.variant(:in_category)
    refute pre_variant.custom_plan?

    # Validation is atomic: a failing call must not partially apply valid parts.
    assert_raises(Qsql::DefinitionError) { q::Topics.custom_plan(:in_category, :missing) }
    refute pre_variant.custom_plan?
    assert_raises(Qsql::DefinitionError) { q::Topics.custom_plan(1) }

    q::Topics.custom_plan(:in_category)
    refute q::Topics.custom_plan?
    refute q::Topics.variant(:by_author).custom_plan?
    assert pre_variant.custom_plan?, "variant created before custom_plan(:part) must pick up the flag"
    assert q::Topics.variant(:by_author, :in_category).custom_plan?

    events = []
    sub = Qsql.subscribe { |event| events << [event.label, event.prepared] }
    begin
      q::Topics.call(db, limit: 2)
      q::Topics.variant(:by_author).call(db, author_id: 1, limit: 2)
      pre_variant.call(db, category_id: 1, limit: 2)
      q::Topics.build(limit: 2).use(:by_author, author_id: 1).use(:in_category, category_id: 1).call(db)
      q::Topics.build(limit: 2).use(:by_author, author_id: 1).call(db)
    ensure
      Qsql.unsubscribe(sub)
    end

    assert_equal [
      [q::Topics.label, true],
      [q::Topics.variant(:by_author).label, true],
      [pre_variant.label, false],
      [q::Topics.variant(:by_author, :in_category).label, false],
      [q::Topics.variant(:by_author).label, true]
    ], events
    assert_equal [q::Topics.pg_name, q::Topics.variant(:by_author).pg_name].sort, db.prepared.sort
    assert_equal [q::Topics.sql, q::Topics.variant(:by_author).sql].sort, prepared.sort unless pooled?
    assert_match(/already compiled/, assert_raises(Qsql::DefinitionError) { q::Topics.custom_plan(:by_author) }.message)
  end

  def test_custom_plan_parts_accumulate_and_widen_to_whole_query
    q = queries do
      const_set(:Q, column("SELECT id FROM topics WHERE true /*a*/ /*b*/ /*c*/"))
      self::Q.optional(:a, "AND id > 0").optional(:b, "AND id > 0").optional(:c, "AND id > 0")
      self::Q.custom_plan(:a).custom_plan("b")
    end
    refute q::Q.custom_plan?
    assert q::Q.variant(:a).custom_plan?
    assert q::Q.variant(:b).custom_plan?
    refute q::Q.variant(:c).custom_plan?
    assert q::Q.variant(:a, :c).custom_plan?

    q::Q.custom_plan
    assert q::Q.custom_plan?
    assert q::Q.variant(:c).custom_plan?
  end

  def test_prepare_false_never_prepares
    plain = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact), prepare: false)
    assert_equal "user1", Forum::UserById.call(plain, id: 1).username
    assert_equal ["ruby"], Forum::TopicList.call(plain, viewer: 1, limit: 200).find { |t| t.id == 3 }.tags
    assert_empty plain.prepared
    assert_empty plain.pg.exec("SELECT 1 FROM pg_prepared_statements").to_a unless pooled?
  ensure
    plain&.pg&.close
  end

  def test_connect_returns_one_db_per_connection
    assert_same db, Qsql.connect(db.pg)
    assert_raises(ArgumentError) { Qsql.connect(db.pg, prepare: false) }
  end

  def test_prepared_statements_are_capped_least_recently_used_first
    small = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact), max_prepared: 2)
    names = ->(*queries) { queries.map { |q| q.compile!(db).pg_name } }
    on_server = -> { small.pg.exec("SELECT name FROM pg_prepared_statements ORDER BY name").column_values(0).sort }
    Forum::UserById.call(small, id: 1)
    Forum::TopicIdsByAuthor.call(small, user_id: 5)
    Forum::UserById.call(small, id: 2)                       # now the most recently used
    Forum::TagNames.call(small, topic_ids: [1])              # evicts TopicIdsByAuthor
    assert_equal names.(Forum::UserById, Forum::TagNames), small.prepared
    assert_equal small.prepared.sort, on_server.() unless pooled?
    assert_equal [4, 54, 104, 154], Forum::TopicIdsByAuthor.call(small, user_id: 5) # prepared again
    assert_equal names.(Forum::TagNames, Forum::TopicIdsByAuthor), small.prepared
    assert_equal small.prepared.sort, on_server.() unless pooled?
  ensure
    small&.pg&.close
  end

  def test_eviction_inside_a_transaction_leaves_it_usable
    small = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact), max_prepared: 1)
    Forum::UserById.call(small, id: 1)
    small.pg.exec("DEALLOCATE ALL").clear unless pooled? # direct Close tolerates an already-missing name
    small.transaction do
      assert_equal [4, 54, 104, 154], Forum::TopicIdsByAuthor.call(small, user_id: 5)
      assert_equal "user1", Forum::UserById.call(small, id: 1).username
      assert_equal PG::PQTRANS_INTRANS, small.pg.transaction_status
    end
    assert_equal 1, small.prepared.size
  ensure
    small&.pg&.close
  end

  def test_without_protocol_close_direct_connections_keep_their_names
    skip "tracked PgBouncer requires protocol Close (covered by PgBouncerTest)" if pooled?
    small = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact), max_prepared: 1)
    small.pg.define_singleton_method(:respond_to?) { |name, *rest| name != :close_prepared && super(name, *rest) }
    on_server = -> { small.pg.exec("SELECT count(*) FROM pg_prepared_statements").getvalue(0, 0).to_i }
    Forum::UserById.call(small, id: 1)
    small.transaction do
      Forum::TopicIdsByAuthor.call(small, user_id: 5)
      assert_equal 2, on_server.() # over the limit rather than risk the transaction
    end
    Forum::TagNames.call(small, topic_ids: [1])
    assert_equal [3, 3], [small.prepared.size, on_server.()]
  ensure
    small&.pg&.close
  end

  def test_max_prepared_must_be_positive
    assert_raises(ArgumentError) { Qsql::DB.new(db.pg, max_prepared: 0) }
    assert_raises(ArgumentError) { Qsql.connect(db.pg, max_prepared: 5) }
  end

  def test_a_lost_statement_inside_a_transaction_is_not_retried
    skip "requires direct PostgreSQL's missing Bind error (see PgBouncerTest)" if pooled?
    Forum::UserById.call(db, id: 1)
    db.pg.exec("DEALLOCATE ALL; BEGIN")
    assert_raises(PG::InvalidSqlStatementName) { Forum::UserById.call(db, id: 1) }
  ensure
    db.pg.exec("ROLLBACK") unless pooled?
  end

  def test_a_database_with_a_different_schema_is_refused
    query = pooled? ? queries { const_set(:MismatchedLookup, one(Forum::UserById.sql_for([]))) }::MismatchedLookup : Forum::UserById
    query.compile!(db)
    other = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact))
    other.pg.exec("BEGIN").clear if pooled? # pin the backend holding the temporary table
    other.pg.exec("CREATE TEMP TABLE users (id bigint, username text, name text, trust_level integer, created_at timestamp)").clear
    error = assert_raises(Qsql::SchemaMismatch) { query.call(other, id: 1) }
    assert_match(/#{query.label} returns \(id int8, username text, .*but was compiled for \(id int4, username text/, error.message)
    assert_equal "user1", Forum::UserById.call(db, id: 1).username
  ensure
    other&.pg&.close
  end

  def test_describe_reports_errors_and_leaves_the_connection_usable
    assert_raises(PG::UndefinedColumn) { db.describe("SELECT nope FROM users") }
    described = db.describe("SELECT id FROM users WHERE id = $1")
    assert_equal [1, 1, PG::PQTRANS_IDLE], [described.nfields, described.nparams, db.pg.transaction_status]
  ensure
    described&.clear
  end

  def test_describe_retires_connection_and_clears_results_on_non_pg_exception
    fresh = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact))
    interrupt = Class.new(Exception)
    results_seen = []
    get_result = fresh.pg.method(:get_result)
    fresh.pg.define_singleton_method(:get_result) do
      raise interrupt, "interrupted mid-describe" if results_seen.size == 1
      res = get_result.call
      results_seen << res if res
      res
    end
    assert_raises(interrupt) { fresh.describe("SELECT 1 AS id") }
    assert fresh.pg.finished?
    assert_equal 1, results_seen.size
    assert results_seen.all?(&:cleared?)
  ensure
    fresh&.pg&.finish unless fresh&.pg&.finished?
  end

  def test_types_refresh_for_newly_created_enum_arrays_and_invalidate_without_sql_on_reset
    enum_name = "qsql_fresh_enum_#{Process.pid}_#{object_id}"
    conn = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact))
    conn.pg.exec("CREATE TYPE #{enum_name} AS ENUM ('alpha', 'beta')").clear
    q = queries do
      const_set(:ByEnum, many("SELECT unnest(:vals::#{enum_name}[]) AS val").skip_if_empty(:vals))
    end
    assert_equal %w[alpha beta], q::ByEnum.call(conn, vals: %w[alpha beta]).map(&:val)
    assert_equal [], q::ByEnum.call(conn, vals: [])

    exec_calls = 0
    orig_exec = conn.pg.method(:exec)
    conn.pg.define_singleton_method(:exec) do |*args, &blk|
      exec_calls += 1
      orig_exec.call(*args, &blk)
    end
    conn.session_reset!
    assert_equal 0, exec_calls, "session_reset! must not issue SQL"
  ensure
    conn&.pg&.finish unless conn&.pg&.finished?
    db.pg.exec("DROP TYPE IF EXISTS #{enum_name} CASCADE").clear
  end

  def test_reloaded_queries_replace_the_old_definition_and_reuse_the_prepared_statement
    before = Qsql.queries
    reload = lambda do
      Object.send(:remove_const, :Reloadable) if Object.const_defined?(:Reloadable)
      Object.const_set(:Reloadable, Module.new { extend Qsql::Queries }).module_eval { const_set(:Tags, value("SELECT count(*) FROM tags")) }
    end
    reload.()
    db.transaction { assert_equal 3, Reloadable::Tags.call(db) }
    reload.()
    assert_equal 1, Qsql.queries.count { |query| query.name == "Reloadable::Tags" }
    db.transaction { assert_equal 3, Reloadable::Tags.call(db) }
  ensure
    Object.send(:remove_const, :Reloadable)
    Qsql.replace_queries(before)
  end
end

class CheckTest < QsqlTest
  def test_every_example_statement_passes
    results = Qsql::Check.run(db, seq_scan_rows: 1_000_000)
    assert_equal [:ok], results.map(&:status).uniq, Qsql::Check.text(results)
    assert_operator results.size, :>=, 10
    assert_includes results.map(&:name), "Forum::LatestTopics[by_author]"
    assert_equal "ok   Forum::UserById  (id int4) -> {id int4, username text, name text?, trust_level int4, created_at timestamp} or nil",
                 Qsql::Check.text(results).lines.first.chomp
  end

  def test_failures_carry_the_postgres_hint_and_the_sql_line
    q = queries do
      const_set(:Typo, many(<<~SQL))
        SELECT t.id,
               t.titel
        FROM topics t
      SQL
    end
    result = Qsql::Check.run(db, [q::Typo]).first
    assert_equal :fail, result.status
    assert_equal "column t.titel does not exist. Perhaps you meant to reference the column \"t.title\".\n       t.titel", result.message
    assert_equal "42703", result.sqlstate
    assert_match(%r{\Atest/qsql_test.rb:\d+\z}, result.location)
  end

  def test_associations_are_checked_even_when_no_load_plan_uses_them
    q = queries do
      const_set(:Topics, many("SELECT id FROM topics LIMIT 1"))
      const_set(:Tags, many("SELECT tag_id FROM topic_tags WHERE topic_id = ANY(:ids)"))
      self::Topics.has_many :tags, self::Tags, foreign_key: :topic_id
    end
    result = Qsql::Check.run(db, [q::Topics]).first
    assert_equal [:fail, "#{q::Tags.name} does not select topic_id"], [result.status, result.message]
  end

  def test_sequential_scans_of_big_tables_warn
    q = queries { const_set(:Scan, many("SELECT id FROM posts WHERE raw = :raw")) }
    result = Qsql::Check.run(db, [q::Scan], seq_scan_rows: 500).first
    assert_equal [:warn, "seq scan on posts (~2000 rows)"], [result.status, result.message]
    assert_equal :ok, Qsql::Check.run(db, [q::Scan], seq_scan_rows: 5000).first.status
    q = queries { const_set(:Scan, many("SELECT id FROM posts WHERE raw = :raw").custom_plan) }
    assert_equal :ok, Qsql::Check.run(db, [q::Scan], seq_scan_rows: 500).first.status

    part_q = queries do
      const_set(:Partial, many("SELECT id FROM posts WHERE raw = :raw /*skewed*/ /*plain*/"))
      self::Partial.optional(:skewed, "AND topic_id = :topic_id")
      self::Partial.optional(:plain, "AND user_id = :user_id")
      self::Partial.custom_plan(:skewed)
    end
    by_name = Qsql::Check.run(db, [part_q::Partial], seq_scan_rows: 500).to_h { |r| [r.name, [r.status, r.plan]] }
    assert_equal [:warn, "prepared"], by_name[part_q::Partial.label]
    assert_equal [:warn, "prepared"], by_name[part_q::Partial.variant(:plain).label]
    assert_equal [:ok, "custom"], by_name[part_q::Partial.variant(:skewed).label]
    assert_equal [:ok, "custom"], by_name[part_q::Partial.variant(:plain, :skewed).label]
  end

  def test_every_combination_of_optional_parts_is_checked
    q = queries do
      const_set(:Topics, column("SELECT id FROM topics WHERE true /*a*/ /*b*/"))
      self::Topics.optional(:a, "AND id > 1").optional(:b, "AND nope > 2")
    end
    results = Qsql::Check.run(db, [q::Topics])
    assert_equal [:ok, :ok, :fail, :fail], results.map(&:status)
    assert_match(/Topics\[a,b\]/, results.last.name)
    capped = Qsql::Check.run(db, [q::Topics], max_variants: 3)
    assert_equal :warn, capped.last.status
    assert_match(/more than 3 combinations/, capped.last.message)
  end

  def test_json_describes_every_statement
    entry = JSON.parse(Qsql::Check.json(Qsql::Check.run(db, [Forum::MarkRead]))).first
    assert_equal ["Forum::MarkRead", "ok", "value", "prepared"], entry.values_at("name", "status", "arity", "plan")
    assert_equal [{ "name" => "topic_id", "type" => "int4" }, { "name" => "viewer", "type" => "int4" }, { "name" => "post_number", "type" => "int4" }], entry["params"]
    assert_equal [{ "name" => "last_read_post_number", "type" => "int4", "nullable" => false }], entry["columns"]
  end

  def test_cli_checks_and_shows
    out = StringIO.new
    assert_equal 0, Qsql::CLI.run(%w[check --strict --seq-scan-rows 1000000 examples/forum.rb], out: out), out.string
    assert_includes out.string, "Forum::LatestTopics[by_author,in_category]"
    assert_match(/\d+ statements: \d+ ok\z/, out.string.strip)
    out = StringIO.new
    assert_equal 0, Qsql::CLI.run(%w[show Forum::UserById examples/forum.rb], out: out)
    assert_includes out.string, "Class.new(Qsql::Row) do"
    assert_includes out.string, "WHERE id = $1"
    out = StringIO.new
    assert_equal 0, Qsql::CLI.run(%w[show Forum::LatestTopics[in_category] examples/forum.rb], out: out)
    assert_includes out.string, "AND t.category_id = $2"
    out = StringIO.new
    assert_equal 1, Qsql::CLI.run(%w[check test/qsql_test.rb/missing.rb], out: out)
    assert_match(%r{\Afail test/qsql_test.rb/missing.rb\n     test/qsql_test.rb/missing.rb: LoadError: cannot load such file}, out.string)
    assert_equal 1, Qsql::CLI.run(%w[show Nope examples/forum.rb], out: StringIO.new)
    assert_equal 2, Qsql::CLI.run(%w[check], out: StringIO.new)
  end
end
