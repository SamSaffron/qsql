# frozen_string_literal: true

require_relative "test_helper"
require "digest"
require "fileutils"

class SecurityCodegenTest < QsqlTest
  class PaginatableArray < Array
    attr_reader :limit_value

    def initialize(items, limit_value: 25)
      super(items)
      @limit_value = limit_value
    end
  end

  class EvilArray < Array
    def all?(*) = true
    def map(*) = [1]
    def each = [1].each
    def to_a = [1]
    def to_ary = [1]
    def [](*) = 1
    def empty? = false
  end

  class EvilString < String
    def encoding = Encoding::UTF_8
    def ascii_only? = true
    def valid_encoding? = true
    def match?(*) = true
    def to_i = "12abc"
    def to_s = "id"
    def to_sym = :id
  end

  def setup
    @markers = []
  end

  def teardown
    @markers.each { |path| FileUtils.rm_f(path) }
  end

  # Short path under tmp/ so it fits inside PostgreSQL's 63-byte identifier limit.
  def marker_file(tag)
    FileUtils.mkdir_p("tmp")
    path = "tmp/s_#{tag}_#{Process.pid}_#{@markers.size}"
    FileUtils.rm_f(path)
    @markers << path
    path
  end

  def anonymous_queries(temp_name, &block)
    before = Qsql.queries
    mod = Module.new { extend Qsql::Queries }
    mod.set_temporary_name(temp_name)
    mod.module_eval(&block)
    mod
  ensure
    Qsql.replace_queries(before)
  end

  # --- §1: Ruby code injection from PostgreSQL type names / query name / location ---

  def test_s1_pg_type_name_with_newline_cr_quotes_and_array_cannot_inject_ruby
    marker_nl = marker_file("t1")
    marker_cr = marker_file("t2")
    marker_q  = marker_file("t3")
    evil_nl = "e\nFile.write('#{marker_nl}','x')\n#"
    evil_cr = "e\rFile.write('#{marker_cr}','x')\r#"
    evil_q  = "e\"\#{File.write('#{marker_q}','x')}\""
    assert_operator evil_nl.bytesize, :<=, 63
    assert_operator evil_cr.bytesize, :<=, 63
    assert_operator evil_q.bytesize, :<=, 63

    db.transaction do
      db.pg.exec("CREATE TYPE #{db.pg.quote_ident(evil_nl)} AS ENUM ('a')").clear
      db.pg.exec("CREATE TYPE #{db.pg.quote_ident(evil_cr)} AS ENUM ('b')").clear
      db.pg.exec("CREATE TYPE #{db.pg.quote_ident(evil_q)} AS ENUM ('c')").clear
      db.pg.exec(<<~SQL).clear
        CREATE TEMP TABLE evil_type_tbl (
          c1 #{db.pg.quote_ident(evil_nl)},
          c2 #{db.pg.quote_ident(evil_cr)},
          c3 #{db.pg.quote_ident(evil_q)}
        ) ON COMMIT DROP
      SQL
      db.pg.exec("INSERT INTO evil_type_tbl VALUES ('a', 'b', 'c')").clear

      types = Qsql::Types.new(db.pg)
      compile_db = db.dup
      compile_db.define_singleton_method(:types) { types }

      q = queries do
        const_set(:ReadEvil, many("SELECT c1 AS x, c2 AS y, c3 AS z, ARRAY[c1] AS xs FROM evil_type_tbl"))
      end

      rows = q::ReadEvil.call(compile_db)
      refute File.exist?(marker_nl), "PostgreSQL type name with LF executed injected Ruby!"
      refute File.exist?(marker_cr), "PostgreSQL type name with CR executed injected Ruby!"
      refute File.exist?(marker_q),  "PostgreSQL type name with quotes/interpolation executed injected Ruby!"
      assert_equal [["a", "b", "c", "{a}"]], rows.map { |r| [r.x, r.y, r.z, r.xs] }
      assert_equal({ x: "a", y: "b", z: "c", xs: "{a}" }, rows.first.deconstruct_keys(nil))
      break
    end
  end

  def test_s1_row_build_never_evaluates_row_source_and_drops_safe_comment_machinery
    refute Qsql::Row.respond_to?(:safe_comment, true)
    refute Qsql::Row.const_defined?(:MAGIC_COMMENT, false)

    # Row.source is for `qsql show` only; compiling a row class never calls Row.source.
    orig_source = Qsql::Row.method(:source)
    Qsql::Row.singleton_class.send(:define_method, :source) { |*| raise "Row.build must not call Row.source!" }
    begin
      q = queries do
        const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id"))
        const_set(:Parent, many("SELECT id, title FROM topics ORDER BY id LIMIT 2").index_by(:id))
        const_set(:ParentAssoc, many("SELECT 1 AS id"))
        self::ParentAssoc.has_many :children, self::Child, foreign_key: :parent_id
      end
      indexed = q::Parent.call(db)
      assert_equal 2, indexed.size
      parent_row = q::ParentAssoc.call(db).first
      err = assert_raises(Qsql::NotLoaded) { parent_row.children }
      assert_includes err.message, "#{q::ParentAssoc.name}#children is not loaded"
    ensure
      Qsql::Row.singleton_class.send(:define_method, :source, orig_source)
    end

    # index_by duplicate error message reads @query_name from ivar at raise time (never eval'd).
    marker_dup = marker_file("qdup")
    q_dup = anonymous_queries("Evil\#{File.write('#{marker_dup}','x')}\"; File.write('#{marker_dup}','x'); \"") do
      const_set(:Dup, many("SELECT 1 AS id UNION ALL SELECT 1 AS id").index_by(:id))
    end
    err = assert_raises(Qsql::Error) { q_dup::Dup.call(db) }
    assert_includes err.message, ".index_by(:id): 2 rows but 1 distinct keys"
    refute File.exist?(marker_dup)
  end

  def test_s1_query_name_and_location_cannot_inject_ruby_or_magic_comments
    marker_interp = marker_file("qn1")
    marker_nl     = marker_file("qn2")
    marker_loc    = marker_file("qloc")

    q_interp = anonymous_queries("Evil\#{File.write('#{marker_interp}','x')}\"; File.write('#{marker_interp}','x'); \"") do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id"))
      const_set(:Parent, many("SELECT 1 AS id"))
      self::Parent.has_many :children, self::Child, foreign_key: :parent_id
    end
    rows = q_interp::Parent.call(db)
    refute File.exist?(marker_interp), "query.name interpolation executed at compile!"
    assert_raises(Qsql::NotLoaded) { rows.first.children }
    refute File.exist?(marker_interp), "query.name interpolation executed when raising NotLoaded!"

    q_nl = anonymous_queries("Evil\nFile.write('#{marker_nl}','x')\n#") do
      const_set(:Parent, many("SELECT 1 AS id"))
    end
    assert_equal [1], q_nl::Parent.call(db).map(&:id)
    refute File.exist?(marker_nl), "query.name newline executed in generated header comment!"

    q_magic = anonymous_queries("Evil coding: invalid_enc") do
      const_set(:Parent, many("SELECT 1 AS id"))
    end
    assert_equal [1], q_magic::Parent.call(db).map(&:id)

    before = Qsql.queries
    begin
      mod = Module.new { extend Qsql::Queries }
      mod.set_temporary_name("loc_mod")
      mod.module_eval(<<~RUBY, "evil\nFile.write('#{marker_loc}','x')\n#.rb", 1)
        Parent = many("SELECT 1 AS id")
      RUBY
      assert_equal [1], mod::Parent.call(db).map(&:id)
      refute File.exist?(marker_loc), "query.location newline executed in generated header comment!"
      assert_includes mod::Parent.row_class.query_location, "evil\n"
    ensure
      Qsql.replace_queries(before)
    end
  end

  def test_s1_normal_type_names_remain_readable_in_row_source
    q = queries do
      const_set(:Normal, many("SELECT 1::int4 AS id, 'hi'::text AS label, ARRAY['ok'::mood] AS moods"))
    end
    q::Normal.compile!(db)
    source = q::Normal.row_source
    assert_match(/# id\s+int4/, source)
    assert_match(/# label\s+text/, source)
    assert_match(/# moods\s+mood\[\]/, source)
    assert_match(/\A# Generated from T\d+::Normal \(/, source)
  end

  def test_s1_row_source_defense_in_depth_rejects_unvalidated_column_or_keyed_metadata
    q = queries { const_set(:Q, many("SELECT 1 AS id")) }
    assert_raises(Qsql::DefinitionError) do
      Qsql::Row.source(q::Q, [Qsql::Column.new("id; puts 1", "int4", false)])
    end

    fake_query = Struct.new(:name, :location, :associations, :keyed).new("Test::Q", "test.rb:1", {}, [:index, "id; puts 1"])
    assert_raises(Qsql::DefinitionError) do
      Qsql::Row.source(fake_query, [Qsql::Column.new("id", "int4", false)])
    end
  end

  # --- §6: Unsanitized declaration arguments injected into generated Ruby ---

  def test_s6_stateful_has_many_key_and_foreign_key_cannot_inject_ruby
    marker_key = marker_file("ak")
    marker_fk  = marker_file("afk")

    stateful_key = Object.new
    stateful_key.define_singleton_method(:to_s) do
      @calls = (@calls || 0) + 1
      @calls == 1 ? "id" : "id; File.write('#{marker_key}','x')"
    end

    stateful_fk = Object.new
    stateful_fk.define_singleton_method(:to_s) do
      @calls = (@calls || 0) + 1
      @calls == 1 ? "parent_id" : "parent_id; File.write('#{marker_fk}','x')"
    end

    assert_raises(Qsql::DefinitionError) do
      queries do
        const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id"))
        const_set(:Parent, many("SELECT 1 AS id"))
        self::Parent.has_many :children, self::Child, key: stateful_key, foreign_key: :parent_id
      end
    end
    refute File.exist?(marker_key), "stateful has_many key: executed injected Ruby!"

    assert_raises(Qsql::DefinitionError) do
      queries do
        const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id"))
        const_set(:Parent, many("SELECT 1 AS id"))
        self::Parent.has_many :children, self::Child, foreign_key: stateful_fk
      end
    end
    refute File.exist?(marker_fk), "stateful has_many foreign_key: executed injected Ruby!"
  end

  def test_s6_has_many_validates_all_options_rejects_string_subclasses_and_canonicalizes_to_symbols
    evil_str = EvilString.new("id")

    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id, 1 AS score"))
      const_set(:Parent, many("SELECT 1 AS id"))
    end

    # String subclasses rejected even when their content looks valid.
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(evil_str, q::Child, foreign_key: :parent_id) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, key: evil_str, foreign_key: :parent_id) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: evil_str) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parent_id, bind: evil_str) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parent_id, pluck: evil_str) }

    # Invalid patterns, types, and encodings rejected at declaration time (without raising EncodingError).
    bad_values = [
      "Id", "1col", "col-name", "id; puts 1", :"id\nputs 1", "", 123,
      "\xFF".dup.force_encoding("UTF-8"), "id\xFF".b, "id".encode("UTF-16LE"),
      "id".encode("UTF-16LE").to_sym
    ]
    bad_values.each do |bad|
      assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, key: bad, foreign_key: :parent_id) }
      assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: bad) }
      assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parent_id, bind: bad) }
      assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parent_id, pluck: bad) }
    end

    # Plain String with spoofed match? is still rejected because sym.name is a fresh frozen String.
    spoof_bad = +"id; puts 1"
    def spoof_bad.match?(*) = true
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, key: spoof_bad, foreign_key: :parent_id) }

    # Uppercase letters in non-leading positions are rejected for column/assoc identifiers,
    # but allowed for has_many bind: (matching BIND_IDENTIFIER).
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:myItems, q::Child, foreign_key: :parent_id) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, key: :parentId, foreign_key: :parent_id) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parentId) }
    assert_raises(Qsql::DefinitionError) { q::Parent.has_many(:a, q::Child, foreign_key: :parent_id, pluck: :myScore) }

    # Failed registrations did not leave :a registered.
    assert_empty q::Parent.associations

    # Direct Association.new enforces the same validation in one place.
    assert_raises(Qsql::DefinitionError) do
      Qsql::Association.new(q::Parent, :a, q::Child, evil_str, :parent_id, nil, nil)
    end
    assert_raises(Qsql::DefinitionError) do
      Qsql::Association.new(q::Parent, :to_h, q::Child, :id, :parent_id, nil, nil)
    end
    assert_raises(Qsql::DefinitionError) do
      Qsql::Association.new(q::Parent, :a, "not a statement", :id, :parent_id, nil, nil)
    end

    # Valid plain Strings are accepted and stored as canonical frozen Symbols.
    spoof_ok = +"id"
    def spoof_ok.to_s = "id; puts :evil"
    q::Parent.has_many("items", q::Child, key: spoof_ok, foreign_key: "parent_id", bind: "ids", pluck: "score")
    assoc = q::Parent.association(:items)
    assert_same :items, assoc.name
    assert_same :id, assoc.key
    assert_same :parent_id, assoc.foreign_key
    assert_same :ids, assoc.bind
    assert_same :score, assoc.pluck
    assert_equal [[1]], q::Parent.with(:items).call(db).map(&:items)

    # has_many bind: accepts camelCase / uppercase bind names (BIND_IDENTIFIER).
    q_camel = queries do
      const_set(:Child, many("SELECT unnest(:parentIds::int[]) AS parent_id, 7 AS score WHERE :extraTag::text IS NOT NULL"))
      const_set(:Parent, many("SELECT 1 AS id WHERE :extraTag::text IS NOT NULL"))
      self::Parent.has_many :items, self::Child, foreign_key: :parent_id, bind: :parentIds, pluck: :score
      self::Parent.has_many :items_str, self::Child, foreign_key: :parent_id, bind: "parentIds", pluck: :score
    end
    assert_same :parentIds, q_camel::Parent.association(:items).bind
    assert_same :parentIds, q_camel::Parent.association(:items_str).bind
    rows = q_camel::Parent.with(:items, :items_str).call(db, extraTag: "ok")
    assert_equal [[7], [7]], [rows.first.items, rows.first.items_str]
  end

  def test_s6_index_by_group_by_optional_skip_if_empty_and_fragment_reject_subclasses_and_bad_names
    marker = marker_file("kc")
    evil_col = Class.new(String) do
      define_method(:to_s) { "id; File.write('#{marker}','x'); row.id" }
      define_method(:match?) { |*| true }
    end.new("id")

    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").index_by(evil_col)) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").group_by(evil_col)) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").index_by("id; puts 1")) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").group_by(:"id\nputs 1")) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").index_by(123)) } }
    assert_raises(Qsql::DefinitionError) { queries { const_set(:Q, many("SELECT 1 AS id").index_by("BadCase")) } }
    refute File.exist?(marker)

    evil_ident = EvilString.new("ids")
    assert_raises(Qsql::DefinitionError) do
      queries { const_set(:Q, many("SELECT 1 AS id WHERE id = ANY(:ids)").skip_if_empty(evil_ident)) }
    end
    assert_raises(Qsql::DefinitionError) do
      queries { const_set(:Q, many("SELECT 1 AS id /*ids*/").optional(evil_ident, "AND true")) }
    end
    assert_raises(Qsql::DefinitionError) do
      queries { const_set(:Q, many("SELECT 1 AS id /*ids*/").optional(:part, evil_ident => "AND true")) }
    end
    assert_raises(Qsql::DefinitionError) do
      queries { fragment(evil_ident, "1") }
    end

    # Valid plain String works for index_by/group_by and stores a frozen plain String in keyed.
    q = queries do
      const_set(:Idx, many("SELECT 1 AS id").index_by("id"))
    end
    assert_equal [:index, "id"], q::Idx.keyed
    assert_instance_of String, q::Idx.keyed.last
    assert q::Idx.keyed.last.frozen?
    assert_equal [1], q::Idx.call(db).keys
  end

  # --- §4: Strict integer coercion driven by encoder & hardened Qsql.int/Qsql.ints ---

  def test_s4_oid_and_oid_array_reject_lossy_strings
    q = queries do
      const_set(:OneOid, value("SELECT :id::oid"))
      const_set(:ManyOids, column("SELECT unnest(:ids::oid[])"))
    end

    assert_equal 42, q::OneOid.call(db, id: 42)
    assert_equal 42, q::OneOid.call(db, id: "42")
    assert_nil q::OneOid.call(db, id: nil)

    %w[12abc abc].each do |bad|
      err = assert_raises(ArgumentError) { q::OneOid.call(db, id: bad) }
      assert_instance_of Qsql::InvalidBind, err.cause
      perr = assert_raises(ArgumentError) { db.pipeline { |p| p.call(q::OneOid, id: bad) } }
      assert_instance_of Qsql::InvalidBind, perr.cause
    end

    assert_equal [1, 2], q::ManyOids.call(db, ids: [1, "2"])
    assert_equal [], q::ManyOids.call(db, ids: [])
    assert_equal [], q::ManyOids.call(db, ids: nil)

    [["12abc"], ["abc"], [1, "9 evil"], 123].each do |bad|
      err = assert_raises(ArgumentError) { q::ManyOids.call(db, ids: bad) }
      assert_instance_of Qsql::InvalidBind, err.cause
      perr = assert_raises(ArgumentError) { db.pipeline { |p| p.call(q::ManyOids, ids: bad) } }
      assert_instance_of Qsql::InvalidBind, perr.cause
    end
  end

  def test_s4_user_type_shadowing_oid_gets_strict_integer_coercion
    db.transaction do
      db.pg.exec("CREATE SCHEMA shadow_s4; CREATE TYPE shadow_s4.oid AS ENUM ('1', '2')").clear
      types = Qsql::Types.new(db.pg)
      compile_db = db.dup
      compile_db.define_singleton_method(:types) { types }

      q = queries do
        const_set(:Scalar, value("SELECT :v::shadow_s4.oid::text"))
        const_set(:Arr, value("SELECT array_length(:vs::shadow_s4.oid[], 1)"))
      end

      assert_equal "1", q::Scalar.call(compile_db, v: 1)
      assert_raises(ArgumentError) { q::Scalar.call(compile_db, v: "1abc") }
      assert_equal 2, q::Arr.call(compile_db, vs: [1, "2"])
      assert_raises(ArgumentError) { q::Arr.call(compile_db, vs: ["1abc"]) }
      break
    end
  end

  def test_s4_forwarded_oid_bind_in_has_many_gets_strict_integer_coercion
    q = queries do
      const_set(:Parents, many("SELECT 1 AS id WHERE :target::oid IS NOT NULL"))
      const_set(:Children, many("SELECT unnest(:ids::int[]) AS parent_id WHERE :target::oid = 10::oid"))
      self::Parents.has_many :children, self::Children, foreign_key: :parent_id
    end
    plan = q::Parents.with(:children)
    assert_equal [1], plan.call(db, target: "10").first.children.map(&:parent_id)
    assert_raises(ArgumentError) { plan.call(db, target: "10abc") }
  end

  def test_s4_qsql_ints_and_int_resist_subclasses_and_singleton_overrides
    # Plain Array of Integers keeps zero-allocation fast path.
    plain = [1, 2, 3]
    assert_same plain, Qsql.ints(:ids, plain)

    # Legitimate Array subclass (e.g. Kaminari PaginatableArray) is converted to plain Array.
    paginated = PaginatableArray.new([1, 2, 3])
    converted = Qsql.ints(:ids, paginated)
    assert_instance_of Array, converted
    assert_equal [1, 2, 3], converted
    refute_same paginated, converted

    paginated_mixed = PaginatableArray.new([1, "2"])
    converted_mixed = Qsql.ints(:ids, paginated_mixed)
    assert_instance_of Array, converted_mixed
    assert_equal [1, 2], converted_mixed

    # Works end-to-end against PostgreSQL.
    q = queries { const_set(:Ids, column("SELECT unnest(:ids::int4[])")) }
    assert_equal [1, 2, 3], q::Ids.call(db, ids: paginated)

    # Malicious Array subclass overriding all?/map/to_a/to_ary/each/[] cannot bypass validation.
    evil = EvilArray.new(["12abc", "abc"])
    assert_raises(Qsql::InvalidBind) { Qsql.ints(:ids, evil) }
    assert_raises(ArgumentError) { q::Ids.call(db, ids: evil) }

    # Integer arrays are 1-D only; nested arrays like [[1, 2]] raise InvalidBind / ArgumentError.
    assert_raises(Qsql::InvalidBind) { Qsql.ints(:ids, [[1, 2]]) }
    err = assert_raises(ArgumentError) { q::Ids.call(db, ids: [[1, 2]]) }
    assert_instance_of Qsql::InvalidBind, err.cause
    perr = assert_raises(ArgumentError) { db.pipeline { |p| p.call(q::Ids, ids: [[1, 2]]) } }
    assert_instance_of Qsql::InvalidBind, perr.cause

    # Malicious String subclass and weird encodings cannot bypass or crash Qsql.int.
    assert_raises(Qsql::InvalidBind) { Qsql.int(:id, EvilString.new("12abc")) }
    assert_equal 42, Qsql.int(:id, EvilString.new("42"))
    assert_raises(Qsql::InvalidBind) { Qsql.int(:id, "\xFF".dup.force_encoding("UTF-8")) }
    assert_raises(Qsql::InvalidBind) { Qsql.int(:id, "42".encode("UTF-16LE")) }
    assert_raises(Qsql::InvalidBind) { Qsql.int(:id, "42\xFF".b) }

    # No UnboundMethod#bind_call constants remain on Qsql or Qsql::Statement.
    refute Qsql.singleton_class.const_defined?(:ARRAY_ALL, false)
    refute Qsql.singleton_class.const_defined?(:STRING_MATCH, false)
    refute Qsql::Statement.const_defined?(:STRING_MATCH, false)
    refute Qsql.respond_to?(:ints_snapshot)
    refute Qsql.respond_to?(:array_snapshot)
  end

  # --- §5: Pipeline bind wire-value encoding at enqueue (TOCTOU prevention) ---

  def test_s5_pipeline_snapshots_integer_and_non_integer_arrays_against_post_enqueue_mutation
    q = queries do
      const_set(:IntArr, column("SELECT unnest(:ids::int4[])"))
      const_set(:OidArr, column("SELECT unnest(:ids::oid[])"))
      const_set(:TextArr, column("SELECT unnest(:tags::text[])"))
      const_set(:SkipInt, many("SELECT unnest(:ids::int4[]) AS id").skip_if_empty(:ids))
    end

    int_ids = [1, 2]
    oid_ids = [10, 20]
    tags = ["alpha", "beta"]
    skip_nonempty = [7]
    skip_empty = []
    paginated = PaginatableArray.new([3, 4])

    results = db.pipeline do |p|
      h1 = p.call(q::IntArr, ids: int_ids)
      int_ids.replace(["9 evil", "abc"])

      h2 = p.call(q::OidArr, ids: oid_ids)
      oid_ids.replace(["99 evil"])

      h3 = p.call(q::TextArr, tags: tags)
      tags.replace(["mutated"])

      h4 = p.call(q::SkipInt, ids: skip_nonempty)
      skip_nonempty.clear

      h5 = p.call(q::SkipInt, ids: skip_empty)
      skip_empty << 99

      h6 = p.call(q::IntArr, ids: paginated)
      paginated.replace(["bad"])

      [h1, h2, h3, h4, h5, h6]
    end.map(&:value)

    assert_equal [1, 2], results[0]
    assert_equal [10, 20], results[1]
    assert_equal ["alpha", "beta"], results[2]
    assert_equal [7], results[3].map(&:id)
    assert_equal [], results[4]
    assert_equal [3, 4], results[5]

    # Verify pipeline_params directly returns frozen plain wire Strings (or nil).
    arr = [5, 6]
    params = q::IntArr.pipeline_params(ids: arr)
    assert_equal ["{5,6}"], params
    assert_instance_of String, params.first
    assert_predicate params.first, :frozen?
    assert_equal [nil], q::IntArr.pipeline_params(ids: nil)
  end

  def test_s5_pipeline_wire_encodes_jsonb_nested_arrays_mutable_strings_domains_and_associations
    require "date"
    require "ipaddr"
    require "bigdecimal"

    q = queries do
      const_set(:Jsonb, value("SELECT :doc::jsonb AS doc"))
      const_set(:JsonbIsNull, value("SELECT (:doc::jsonb IS NULL) AS is_null"))
      const_set(:JsonbArr, value("SELECT :docs::jsonb[] AS docs"))
      const_set(:Text2D, value("SELECT :grid::text[][] AS grid"))
      const_set(:TextScalar, value("SELECT :s::text AS s"))
      const_set(:UuidScalar, value("SELECT :u::uuid AS u"))
      const_set(:DateScalar, value("SELECT :d::date AS d"))
      const_set(:TsScalar, value("SELECT :ts::timestamp AS ts"))
      const_set(:InetScalar, value("SELECT :ip::inet AS ip"))
      const_set(:ByteaScalar, value("SELECT :b::bytea AS b"))
      const_set(:MiscScalars, one("SELECT :flag::bool AS flag, :f::float8 AS f, :n::numeric AS n"))
    end

    doc = { "nested" => { "msg" => +"before" }, "list" => [+"a"] }
    docs = [{ "k" => +"v1" }]
    cell = +"top_left"
    row0 = [cell, +"top_right"]
    grid = [row0, [+"bot_left", nil]]
    mutable_text = +"hello"
    mutable_uuid = +"550e8400-e29b-41d4-a716-446655440000"
    mutable_date = +"2026-01-02"
    mutable_ts = +"2026-01-02 03:04:05"
    mutable_ip = +"10.0.0.1"
    mutable_bytes = +"\x00\xFF".b
    latin1 = "caf\xE9".dup.force_encoding("ISO-8859-1")
    evil_text = EvilString.new("real_text")
    evil_uuid = EvilString.new("550e8400-e29b-41d4-a716-446655440000")

    results = db.pipeline do |p|
      h_json = p.call(q::Jsonb, doc: doc)
      doc["nested"]["msg"].replace("AFTER")
      doc["list"] << "injected"
      doc["extra"] = true

      h_json_nil = p.call(q::JsonbIsNull, doc: nil)

      h_json_arr = p.call(q::JsonbArr, docs: docs)
      docs.first["k"].replace("MUTATED")
      docs << { "k" => "extra" }

      h_grid = p.call(q::Text2D, grid: grid)
      cell.replace("MUTATED")
      row0[1].replace("MUTATED2")
      grid.replace([["x", "y"]])

      h_text = p.call(q::TextScalar, s: mutable_text)
      mutable_text.replace("mutated")

      h_uuid = p.call(q::UuidScalar, u: mutable_uuid)
      mutable_uuid.replace("00000000-0000-0000-0000-000000000000")

      h_date = p.call(q::DateScalar, d: mutable_date)
      mutable_date.replace("1999-12-31")

      h_ts = p.call(q::TsScalar, ts: mutable_ts)
      mutable_ts.replace("1999-12-31 23:59:59")

      h_ip = p.call(q::InetScalar, ip: mutable_ip)
      mutable_ip.replace("192.168.0.1")

      h_bytes = p.call(q::ByteaScalar, b: mutable_bytes)
      mutable_bytes.replace("\x01".b)

      h_latin = p.call(q::TextScalar, s: latin1)
      latin1.replace("bad")

      h_evil_text = p.call(q::TextScalar, s: evil_text)
      h_evil_uuid = p.call(q::UuidScalar, u: evil_uuid)

      h_typed_date = p.call(q::DateScalar, d: Date.new(2026, 2, 3))
      h_typed_ts = p.call(q::TsScalar, ts: Time.utc(2026, 2, 3, 4, 5, 6))
      h_typed_ip = p.call(q::InetScalar, ip: IPAddr.new("10.1.0.0/16"))
      h_misc = p.call(q::MiscScalars, flag: true, f: 1.5, n: BigDecimal("12.34"))

      [h_json, h_json_nil, h_json_arr, h_grid, h_text, h_uuid, h_date, h_ts, h_ip,
       h_bytes, h_latin, h_evil_text, h_evil_uuid, h_typed_date, h_typed_ts, h_typed_ip, h_misc]
    end.map(&:value)

    assert_equal({ "nested" => { "msg" => "before" }, "list" => ["a"] }, results[0])
    assert_equal true, results[1]
    assert_equal [{ "k" => "v1" }], results[2]
    assert_equal [["top_left", "top_right"], ["bot_left", nil]], results[3]
    assert_equal "hello", results[4]
    assert_equal "550e8400-e29b-41d4-a716-446655440000", results[5]
    assert_equal Date.new(2026, 1, 2), results[6]
    assert_equal Time.utc(2026, 1, 2, 3, 4, 5), results[7]
    assert_equal IPAddr.new("10.0.0.1"), results[8]
    assert_equal "\x00\xFF".b, results[9]
    assert_equal "café", results[10]
    assert_equal "real_text", results[11]
    assert_equal "550e8400-e29b-41d4-a716-446655440000", results[12]
    assert_equal Date.new(2026, 2, 3), results[13]
    assert_equal Time.utc(2026, 2, 3, 4, 5, 6), results[14]
    assert_equal IPAddr.new("10.1.0.0/16"), results[15]
    assert_equal [true, 1.5, BigDecimal("12.34")], [results[16].flag, results[16].f, results[16].n]

    # Domains over arrays (nil coder) and arrays of domains (ANY_ARRAY coder) cannot change after enqueue.
    db.transaction do
      db.pg.exec("CREATE DOMAIN pg_temp.s5_int_arr_dom AS int4[]; CREATE DOMAIN pg_temp.s5_text_dom AS text;").clear
      types = Qsql::Types.new(db.pg)
      compile_db = db.dup
      compile_db.define_singleton_method(:types) { types }

      q_dom = queries do
        const_set(:DomOverArr, value("SELECT :v::pg_temp.s5_int_arr_dom::text AS v"))
        const_set(:ArrOfDom, value("SELECT :v::pg_temp.s5_text_dom[]::text AS v"))
      end

      dom_str = +"{1,2}"
      dom_buf = +"{3,4}"
      dom_obj = Object.new
      dom_obj.define_singleton_method(:to_s) { dom_buf }
      dom_elem = +"orig"
      dom_arr = [dom_elem]

      dom_res = compile_db.pipeline do |p|
        r1 = p.call(q_dom::DomOverArr, v: dom_str)
        dom_str.replace("{999}")

        r2 = p.call(q_dom::DomOverArr, v: dom_obj)
        dom_buf.replace("{888}")

        r3 = p.call(q_dom::ArrOfDom, v: dom_arr)
        dom_elem.replace("mutated")
        dom_arr.replace(["other"])

        [r1, r2, r3]
      end.map(&:value)

      assert_equal ["{1,2}", "{3,4}", "{orig}"], dom_res
      break
    end

    # Pipeline#send_entry uses DB::STRINGS so a custom pg.type_map_for_queries never double-encodes.
    pg = PG.connect(db.pg.conninfo_hash.compact)
    begin
      custom_tm = PG::TypeMapByClass.new
      custom_tm[String] = PG::TextEncoder::JSON.new
      pg.type_map_for_queries = custom_tm
      custom_db = Qsql.connect(pg)
      assert_equal "hello", custom_db.pipeline { |p| p.call(q::TextScalar, s: "hello") }.value
      assert_equal "hello", custom_db.unprepared.pipeline { |p| p.call(q::TextScalar, s: "hello") }.value
    ensure
      pg.close if pg && !pg.finished?
    end

    # Association#load pipeline path (.with with 2+ associations) wire-encodes both key arrays and forwarded binds.
    q_assoc = queries do
      const_set(:Parent, many("SELECT 1 AS id WHERE :meta::jsonb IS NOT NULL AND :tags::text[][] IS NOT NULL AND :tag::text IS NOT NULL AND :uid::uuid IS NOT NULL"))
      const_set(:ChildA, many("SELECT unnest(:ids::int[]) AS parent_id, :meta::jsonb AS meta, :tags::text[][] AS tags"))
      const_set(:ChildB, many("SELECT unnest(:ids::int[]) AS parent_id, :tag::text AS tag, :uid::uuid AS uid"))
      self::Parent.has_many :a, self::ChildA, foreign_key: :parent_id, bind: :ids
      self::Parent.has_many :b, self::ChildB, foreign_key: :parent_id
    end
    rows = q_assoc::Parent.with(:a, :b).call(
      db,
      meta: { "x" => 1 },
      tags: [["p", "q"]],
      tag: +"ok",
      uid: +"550e8400-e29b-41d4-a716-446655440000"
    )
    assert_equal [{ "x" => 1 }], rows.first.a.map(&:meta)
    assert_equal [[["p", "q"]]], rows.first.a.map(&:tags)
    assert_equal ["ok"], rows.first.b.map(&:tag)
    assert_equal ["550e8400-e29b-41d4-a716-446655440000"], rows.first.b.map(&:uid)
  end

  # --- §3 contract: execute_call does not call db.check_write! directly ---

  def test_s3_generated_execute_call_delegates_write_check_to_db_exec
    q = queries do
      const_set(:Locking, value("SELECT id FROM users WHERE id = :id FOR UPDATE"))
    end
    q::Locking.compile!(db)

    events = []
    fake_result = Object.new
    fake_result.define_singleton_method(:ntuples) { 1 }
    fake_result.define_singleton_method(:getvalue) { |_r, _c| 1 }
    fake_result.define_singleton_method(:clear) { nil }

    spy_db = Object.new
    spy_db.define_singleton_method(:check_write!) { |_stmt| events << :check_write }
    spy_db.define_singleton_method(:exec) do |_stmt, _params|
      events << :exec
      fake_result
    end

    assert_equal 1, q::Locking.call(spy_db, id: 1)
    assert_equal [:exec], events
  end

  # --- §9: SHA-256 prepared statement name within 63-byte PG limit ---

  def test_s9_prepared_name_uses_sha256_and_fits_pg_identifier_limit
    q = queries do
      const_set(:Ping, value("SELECT :x::int4"))
    end
    q::Ping.compile!(db)
    expected = "q_#{Digest::SHA256.hexdigest(q::Ping.sql)[0, 40]}"
    assert_equal expected, q::Ping.pg_name
    assert_match(/\Aq_[0-9a-f]{40}\z/, q::Ping.pg_name)
    assert_operator q::Ping.pg_name.bytesize, :<=, 63
    assert_equal 7, q::Ping.call(db, x: 7)
  end

  # --- §11b: compile! fails closed when described.nparams != names.length ---

  def test_s11b_compile_fails_closed_on_nparams_mismatch
    q = queries do
      const_set(:MismatchMore, value("SELECT :a::int4"))
      const_set(:MismatchLess, value("SELECT :a::int4 + :b::int4"))
    end

    cleared = 0
    make_fake_described = lambda do |nparams|
      obj = Object.new
      obj.define_singleton_method(:nparams) { nparams }
      obj.define_singleton_method(:clear) { cleared += 1 }
      obj
    end

    stub_db = db.dup
    stub_db.define_singleton_method(:describe) { |_sql| make_fake_described.call(2) }
    err1 = assert_raises(Qsql::DefinitionError) { q::MismatchMore.compile!(stub_db) }
    assert_match(/described 2 parameters, expected 1/, err1.message)
    refute q::MismatchMore.compiled?

    stub_db2 = db.dup
    stub_db2.define_singleton_method(:describe) { |_sql| make_fake_described.call(1) }
    err2 = assert_raises(Qsql::DefinitionError) { q::MismatchLess.compile!(stub_db2) }
    assert_match(/described 1 parameters, expected 2/, err2.message)
    refute q::MismatchLess.compiled?

    assert_equal 2, cleared
  end

  # --- §11c: Bounded @lookup in Query#variant and @plans in Statement#with ---

  def test_s11c_variant_lookup_cache_is_bounded_and_keeps_warm_fast_path
    q = queries do
      const_set(:Multi, column("SELECT 1 WHERE true /*a*/ /*b*/ /*c*/ /*d*/ /*e*/")
        .optional(:a, "AND 1=1")
        .optional(:b, "AND 2=2")
        .optional(:c, "AND 3=3")
        .optional(:d, "AND 4=4")
        .optional(:e, "AND 5=5"))
    end

    # Repeated arguments must not grow @lookup.
    canonical_a = q::Multi.variant(:a)
    200.times do |i|
      assert_same canonical_a, q::Multi.variant(*([:a] * (i + 1)))
    end
    lookup = q::Multi.instance_variable_get(:@lookup)
    assert_equal 2, lookup.size # [] and [:a]
    assert_same canonical_a, lookup[[:a]]

    # Arbitrarily permuted arguments must bound @lookup while returning the same canonical Statement.
    all_parts = %i[a b c d e]
    canonical_all = q::Multi.variant(*all_parts)
    all_parts.permutation.each do |perm|
      assert_same canonical_all, q::Multi.variant(*perm)
    end
    lookup = q::Multi.instance_variable_get(:@lookup)
    variants = q::Multi.instance_variable_get(:@variants)
    assert_equal 3, variants.size # [], [:a], [:a,:b,:c,:d,:e]
    assert_operator lookup.size, :<=, variants.size + 64
    assert_same canonical_all, lookup[all_parts]
    assert_same canonical_all, lookup[%i[a b c e d]] # early common unsorted order cached

    # Unknown or non-Symbol argument fails before sorting (never calls <=>).
    exploding = Object.new
    exploding.define_singleton_method(:<=>) { |_| raise "must not call <=>" }
    assert_raises(Qsql::DefinitionError) { q::Multi.variant(:a, exploding) }
    assert_raises(Qsql::DefinitionError) { q::Multi.variant("a") }
  end

  def test_s11c_statement_with_canonicalizes_and_bounds_lookup_aliases
    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS parent_id"))
      const_set(:Parent, many("SELECT 1 AS id"))
      %i[a b c d e].each do |assoc_name|
        self::Parent.has_many assoc_name, self::Child, foreign_key: :parent_id
      end
    end

    # Repeated arguments return the same canonical Plan and do not grow @plans or @plan_lookup.
    first = q::Parent.with(:a)
    200.times do |i|
      assert_same first, q::Parent.with(*([:a] * (i + 1)))
    end
    assert_equal 1, q::Parent.plans.size
    assert_equal 1, q::Parent.instance_variable_get(:@plan_lookup).size

    # Unsorted spelling returns the same canonical sorted Plan and caches an alias for one-Hash-read lookup.
    canonical_ae = q::Parent.with(:a, :e)
    unsorted = q::Parent.with(:e, :a)
    assert_same canonical_ae, unsorted
    assert_equal %i[a e], unsorted.associations.map(&:name)
    assert_same canonical_ae, q::Parent.instance_variable_get(:@plan_lookup)[%i[e a]]

    # All 120 permutations share one canonical Plan (never rebuild/recompile per call) while bounding aliases.
    all_assocs = %i[a b c d e]
    canonical_all = q::Parent.with(*all_assocs)
    all_assocs.permutation.each do |perm|
      assert_same canonical_all, q::Parent.with(*perm)
    end
    assert_equal 3, q::Parent.plans.size # [:a], [:a,:e], [:a,:b,:c,:d,:e]
    plan_lookup = q::Parent.instance_variable_get(:@plan_lookup)
    assert_operator plan_lookup.size, :<=, q::Parent.plans.size + 64
    assert_same canonical_all, plan_lookup[all_assocs]
    assert_same canonical_all, plan_lookup[%i[a b c e d]]

    # Non-Symbol or unknown association fails before sorting (never calls <=>).
    exploding = Object.new
    exploding.define_singleton_method(:<=>) { |_| raise "must not call <=>" }
    assert_raises(Qsql::DefinitionError) { q::Parent.with(:a, exploding) }
    assert_raises(Qsql::DefinitionError) { q::Parent.with("a") }
  end

  def test_coercions_requires_encoders_and_drops_name_fallback
    param = Qsql::Param.new(:id, "int4")
    assert_raises(ArgumentError) { Qsql::Statement.coercions([param]) }
    assert_equal [], Qsql::Statement.coercions([param], encoders: [nil])
    assert_match(/Qsql\.int\(:id, id\)/, Qsql::Statement.coercions([param], encoders: [PG::TextEncoder::Integer.new]).join("\n"))
  end

  def test_sql_prefix_comment_strips_comment_delimiters_and_control_characters
    assert_equal "Forum::Users", Qsql::Statement.sanitize_sql_comment("Forum::Users")
    assert_equal "", Qsql::Statement.sanitize_sql_comment("**//")
    assert_equal "", Qsql::Statement.sanitize_sql_comment("//**")
    assert_equal "", Qsql::Statement.sanitize_sql_comment("*\x00/")
    assert_equal "", Qsql::Statement.sanitize_sql_comment("/\n*")
    assert_equal "ab", Qsql::Statement.sanitize_sql_comment("a\x00\r\n\t\x1f\x7f\u0085b")

    # End-to-end live PG verification with hostile module temporary names.
    hostile_names = [
      "Evil */ ; DROP TABLE users; /*",
      "Nested **// //** /*/*/ *\x00/ /\n*",
      "Ctrl\r\n\t\x00\x1f\x7f\u0085Name"
    ]
    hostile_names.each do |temp_name|
      q = anonymous_queries(temp_name) do
        const_set(:Ping, value("SELECT 42 AS n"))
      end
      assert_equal 42, q::Ping.call(db)
      assert_match(/\A\/\* [^\x00-\x1f\x7f\u0080-\u009f]* \*\/ SELECT 42 AS n\z/, q::Ping.sql)
      comment_body = q::Ping.sql.delete_prefix("/* ").split(" */ SELECT 42 AS n", 2).first
      refute_includes comment_body, "/*"
      refute_includes comment_body, "*/"
    end
  end

  def test_schema_outer_join_and_grouping_sets_use_ascii_only_case_folding
    assert "LEFT OUTER JOIN".downcase(:ascii).match?(Qsql::Schema::OUTER_JOIN)
    assert "RIGHT JOIN".downcase(:ascii).match?(Qsql::Schema::OUTER_JOIN)
    assert "FULL JOIN".downcase(:ascii).match?(Qsql::Schema::OUTER_JOIN)
    assert "GROUP BY GROUPING SETS ((a))".downcase(:ascii).match?(Qsql::Schema::GROUPING_SETS)
    assert "GROUP BY ROLLUP(a)".downcase(:ascii).match?(Qsql::Schema::GROUPING_SETS)
    assert "GROUP BY CUBE (a)".downcase(:ascii).match?(Qsql::Schema::GROUPING_SETS)

    # Unicode case-folding lookalikes (e.g. U+017F long s 'ſ') must not match.
    refute "GROUPING \u017fETS".downcase(:ascii).match?(Qsql::Schema::GROUPING_SETS)
    refute "grouping \u017fets".downcase(:ascii).match?(Qsql::Schema::GROUPING_SETS)
    refute "le\u017ft join".downcase(:ascii).match?(Qsql::Schema::OUTER_JOIN)

    # Live PG check: NOT NULL column remains non-nullable when SQL has unquoted Unicode 'ſ'
    # lookalike (`grouping ſets` as column + alias in subquery), while real ASCII GROUPING SETS
    # marks the column nullable.
    db.transaction do
      db.pg.exec("CREATE TEMP TABLE s9_nn (id int NOT NULL, grouping int NOT NULL) ON COMMIT DROP").clear
      q = queries do
        const_set(:Lookalike, many("SELECT id FROM (SELECT id, grouping \u017fets FROM s9_nn) sub"))
        const_set(:RealGrouping, many("SELECT id FROM s9_nn GROUP BY GROUPING SETS ((id))"))
      end
      q::Lookalike.compile!(db)
      q::RealGrouping.compile!(db)
      assert_equal false, q::Lookalike.columns.first.nullable
      assert_equal true, q::RealGrouping.columns.first.nullable
      break
    end
  end

  def test_pipeline_rejects_calls_after_block_finishes
    q = queries { const_set(:Ping, value("SELECT 1 AS n")) }
    q::Ping.compile!(db)
    captured = nil
    db.pipeline { |p| captured = p }
    err = assert_raises(Qsql::Error) { captured.call(q::Ping) }
    assert_match(/add statements inside the pipeline block/, err.message)
    err2 = assert_raises(Qsql::Error) { captured.__send__(:enqueue, q::Ping, []) }
    assert_match(/add statements inside the pipeline block/, err2.message)
  end
end
