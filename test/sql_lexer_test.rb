# frozen_string_literal: true

require "json"
require_relative "test_helper"

class SqlLexerTest < QsqlTest
  def explain_top_node(sql)
    plan = JSON.parse(db.pg.exec("EXPLAIN (FORMAT JSON) #{sql}").getvalue(0, 0))
    plan[0]["Plan"]["Node Type"]
  end

  def test_dollar_inside_unquoted_identifiers_2a
    # §2a: `$` inside unquoted identifiers must not start a dollar-quoted string.
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id FROM t$q$ FOR UPDATE OF t$q$")
    assert_equal "SELECT INTO", Qsql::SQL.write_reason("SELECT id, a$q$ INTO x$q$ FROM t")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT a$$x$$ FROM t FOR UPDATE")
    assert_nil Qsql::SQL.write_reason("WITH t$q$ AS (SELECT 1) SELECT * FROM t$q$")
    assert_equal "DELETE", Qsql::SQL.write_reason("WITH t$q$ AS (DELETE FROM t RETURNING id) SELECT * FROM t$q$")

    code = Qsql::SQL.code("SELECT t.id FROM t$q$ t LEFT JOIN u$q$ u ON u.id = t.id")
    assert_match Qsql::Schema::OUTER_JOIN, code.downcase(:ascii)

    # `$1` inside an identifier is part of the identifier, not a positional parameter.
    sql, names = Qsql::SQL.number_binds("SELECT a$1, t$q$ FROM t$q$ WHERE id = :id AND other = u$q$")
    assert_equal [:id], names
    assert_equal "SELECT a$1, t$q$ FROM t$q$ WHERE id = $1 AND other = u$q$", sql

    # Markers and fragments between `$`-identifiers are recognized.
    marked = "SELECT id FROM t$q$ /*filter*/ u$q$ {tail}"
    assert Qsql::SQL.marker?(marked, :filter)
    assert_equal %w[filter], Qsql::SQL.markers(marked)
    assert_equal "SELECT id FROM t$q$ WHERE true u$q$ {tail}",
                 Qsql::SQL.switch(marked, [:filter], filter: "WHERE true")
    assert_equal "SELECT id FROM t$q$ /*filter*/ u$q$ LIMIT 1",
                 Qsql::SQL.expand(marked, { "tail" => "LIMIT 1" })

    # Verify against live PostgreSQL 18.
    db.pg.exec("BEGIN").clear
    begin
      db.pg.exec("CREATE TABLE t$q$ (id int NOT NULL, a$q$ int)").clear
      db.pg.exec("CREATE TABLE u$q$ (id int NOT NULL)").clear
      assert_equal "LockRows", explain_top_node("SELECT id FROM t$q$ FOR UPDATE OF t$q$")

      q = queries do
        const_set(:Lock, one("SELECT id FROM t$q$ FOR UPDATE OF t$q$"))
        const_set(:Joined, many("SELECT t.id, u.id AS uid FROM t$q$ t LEFT JOIN u$q$ u ON u.id = t.id"))
        const_set(:DollarNum, value("SELECT a$1 AS n FROM (SELECT 1 AS a$1) sub WHERE :x::int = 1"))
      end
      lock_stmt = q::Lock.compile!(db)
      assert lock_stmt.write?
      assert_equal "UPDATE", lock_stmt.write_reason

      joined_stmt = q::Joined.compile!(db)
      assert_equal [false, true], joined_stmt.columns.map(&:nullable)

      assert_equal 1, q::DollarNum.call(db, x: 1)

      db.pg.exec("SELECT id, a$q$ INTO TEMP x$q$ FROM t$q$").clear
    ensure
      db.pg.exec("ROLLBACK").clear
    end
  end

  def test_non_ascii_dollar_tags_2b
    # §2b: PostgreSQL allows non-ASCII bytes (0x80..0xFF) in dollar-quote tags (no `$`).
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT $é$ -- $é$ FROM t FOR UPDATE")
    assert_nil Qsql::SQL.write_reason("SELECT $é$ FOR UPDATE $é$ FROM t")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT $日本語1$ -- $日本語1$ FROM t FOR UPDATE")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT $😀$ -- $😀$ FROM t FOR UPDATE")

    sql, names = Qsql::SQL.number_binds("SELECT $é$ :x $é$, :y FROM t")
    assert_equal [:y], names
    assert_equal "SELECT $é$ :x $é$, $1 FROM t", sql

    assert_equal ["SELECT $é$ :x $é$ FROM t", []], Qsql::SQL.number_binds("SELECT $é$ :x $é$ FROM t")

    assert_equal [], Qsql::SQL.markers("SELECT $é$ /*m*/ $é$ FROM t")
    refute Qsql::SQL.marker?("SELECT $é$ /*m*/ $é$ FROM t", :m)
    assert_equal "SELECT $é$ /*m*/ $é$ FROM t WHERE true",
                 Qsql::SQL.switch("SELECT $é$ /*m*/ $é$ FROM t /*m*/", [:m], m: "WHERE true")
    assert_equal "SELECT $é$ {f} $é$ FROM t LIMIT 1",
                 Qsql::SQL.expand("SELECT $é$ {f} $é$ FROM t {f}", { "f" => "LIMIT 1" })

    refute_match Qsql::Schema::OUTER_JOIN, Qsql::SQL.code("SELECT $é$ LEFT JOIN $é$ FROM t").downcase(:ascii)
    assert_match Qsql::Schema::OUTER_JOIN, Qsql::SQL.code("SELECT $é$ -- $é$ FROM t LEFT JOIN u ON u.id = t.id").downcase(:ascii)

    # `$` is not allowed inside a dollar tag: `$a$b$hello$a$b$` is `$a$...$a$` with alias `b$`.
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT $a$b$hello$a$b$ FROM t FOR UPDATE")
    # Digit cannot start a dollar tag: `$1$...` starts with positional `$1`.
    assert_raises(Qsql::DefinitionError) { Qsql::SQL.number_binds("SELECT $1$hello$1$") }

    # Verify against live PostgreSQL 18.
    assert_equal "LockRows", explain_top_node("SELECT $é$ -- $é$ FROM topics FOR UPDATE")
    q = queries do
      const_set(:Tagged, value("SELECT $é$ :x -- /*m*/ $é$ AS v WHERE :n::int = 1"))
      const_set(:Locked, many("SELECT $é$ -- $é$ AS s, id FROM topics WHERE id = 1 FOR UPDATE"))
    end
    assert_equal " :x -- /*m*/ ", q::Tagged.call(db, n: 1)
    assert_equal "UPDATE", q::Locked.compile!(db).write_reason
  end

  def test_cr_terminates_line_comments_2c
    # §2c: PostgreSQL line comments end at `\r` as well as `\n` (non_newline = [^\n\r]).
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id FROM t --c\r FOR UPDATE")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id FROM t --c\r\n FOR UPDATE")
    assert_equal "DISCARD", Qsql::SQL.write_reason("-- comment\rDISCARD ALL")
    assert Qsql::SQL.session_reset?("-- comment\rDISCARD ALL")
    assert Qsql::SQL.session_reset?("-- comment\rDEALLOCATE ALL")
    assert Qsql::SQL.session_reset?("-- comment\rDEALLOCATE saved")

    sql, names = Qsql::SQL.number_binds("SELECT 1 -- :ignored\r+ :real")
    assert_equal [:real], names
    assert_equal "SELECT 1 -- :ignored\r+ $1", sql

    marked = "SELECT 1 -- /*fake*/\r/*real*/"
    assert_equal %w[real], Qsql::SQL.markers(marked)
    refute Qsql::SQL.marker?(marked, :fake)
    assert Qsql::SQL.marker?(marked, :real)
    assert_equal "SELECT 1 -- /*fake*/\r+ 2",
                 Qsql::SQL.switch(marked, %i[fake real], fake: "BAD", real: "+ 2")
    assert_equal "SELECT 1 -- {fake}\r+ 2",
                 Qsql::SQL.expand("SELECT 1 -- {fake}\r{real}", { "real" => "+ 2" })
    assert_match Qsql::Schema::OUTER_JOIN, Qsql::SQL.code("SELECT id FROM t -- c\r LEFT JOIN u ON u.id = t.id").downcase(:ascii)
    assert Qsql::Check.plannable?("-- comment\rSELECT 1")

    # Verify against live PostgreSQL 18.
    assert_equal "LockRows", explain_top_node("SELECT id FROM topics --c\r FOR UPDATE")
    q = queries do
      const_set(:Added, value("SELECT 1 -- comment\r+ :n::int AS total"))
      const_set(:Locked, many("SELECT id FROM topics --c\r FOR UPDATE"))
      const_set(:Reset, exec("-- comment\rDISCARD ALL"))
    end
    assert_equal 3, q::Added.call(db, n: 2)
    assert_equal "UPDATE", q::Locked.compile!(db).write_reason
    assert_match(/db\.reset_session!/, assert_raises(Qsql::DefinitionError) { q::Reset.compile!(db) }.message)
  end

  def test_e_string_token_start_and_continuation_2e
    # §2e: `foo$E'a\'` is identifier `foo$E` + standard string `'a\'`, not an E-string.
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT foo$E'a\\', id FROM t FOR UPDATE -- '")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT caféE'a\\', id FROM t FOR UPDATE -- '")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT 0xE'a\\', id FROM t FOR UPDATE -- '")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT 1E'a\\', id FROM t FOR UPDATE -- '")

    sql, names = Qsql::SQL.number_binds("SELECT foo$E'a\\', :x FROM t -- '")
    assert_equal [:x], names
    assert_equal "SELECT foo$E'a\\', $1 FROM t -- '", sql

    # True E-strings at token start still handle backslash escapes.
    assert_nil Qsql::SQL.write_reason("SELECT E'it\\'s FOR UPDATE'")
    assert_nil Qsql::SQL.write_reason("SELECT (E'a\\' FOR UPDATE')")
    assert_nil Qsql::SQL.write_reason("SELECT \"x\"E'a\\' FOR UPDATE'")
    sql, names = Qsql::SQL.number_binds("SELECT E'it\\'s :nope', :yes")
    assert_equal [:yes], names
    assert_equal "SELECT E'it\\'s :nope', $1", sql

    # PostgreSQL quotecontinue on E'...' keeps escape-string mode across newlines and `--` comments.
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT E'a'\n'b\\'', id FROM t FOR UPDATE -- '")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT E'a' -- c\r'b\\'', id FROM t FOR UPDATE -- '")
    assert_nil Qsql::SQL.write_reason("SELECT E'a' -- c1\n -- c2\r\n 'b\\' FOR UPDATE'")
    sql, names = Qsql::SQL.number_binds("SELECT E'a'\n'b\\' :nope', :yes")
    assert_equal [:yes], names
    assert_equal "SELECT E'a'\n'b\\' :nope', $1", sql

    # U&, B, X, N prefixed literals and U& quoted identifiers.
    assert_nil Qsql::SQL.write_reason("WITH U&\"cte\" AS (SELECT 1) SELECT * FROM U&\"cte\"")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT U&'a\\' UESCAPE '!', id FROM t FOR UPDATE -- '")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT N'a\\', id FROM t FOR UPDATE -- '")

    # Verify against live PostgreSQL 18.
    db.pg.exec("BEGIN").clear
    begin
      db.pg.exec("CREATE DOMAIN pg_temp.foo$e AS text").clear
      db.pg.exec("SET LOCAL search_path = pg_temp, qsql_test").clear
      assert_equal "LockRows", explain_top_node("SELECT foo$E'a\\', id FROM topics FOR UPDATE -- '")
      assert_equal "LockRows", explain_top_node("SELECT E'a'\n'b\\'', id FROM topics FOR UPDATE -- '")
      assert_equal "LockRows", explain_top_node("SELECT E'a' -- c\r'b\\'', id FROM topics FOR UPDATE -- '")
    ensure
      db.pg.exec("ROLLBACK").clear
    end
  end

  def test_bind_lookbehind_and_sharp_edges_2e_2f
    # §2e: bind lookbehind treats non-ASCII and `$` as identifier characters.
    assert_equal ["SELECT arr[fooé:hi] FROM t", []], Qsql::SQL.number_binds("SELECT arr[fooé:hi] FROM t")
    assert_equal ["SELECT arr[foo$:hi] FROM t", []], Qsql::SQL.number_binds("SELECT arr[foo$:hi] FROM t")
    assert_equal ["SELECT arr[1:hi] FROM t", []], Qsql::SQL.number_binds("SELECT arr[1:hi] FROM t")
    assert_equal ["SELECT arr[foo:hi] FROM t", []], Qsql::SQL.number_binds("SELECT arr[foo:hi] FROM t")

    # §2f: arr[:hi] stays a bind (bind subscripts are legitimate); SELECT:foo stays fail-closed.
    assert_equal ["SELECT arr[$1] FROM t", [:hi]], Qsql::SQL.number_binds("SELECT arr[:hi] FROM t")
    assert_equal ["SELECT:foo", []], Qsql::SQL.number_binds("SELECT:foo")

    # Partial non-ASCII / `$` bind suffixes are not rewritten into `$1é` / `$1$`.
    assert_equal ["SELECT :aé, :a$", []], Qsql::SQL.number_binds("SELECT :aé, :a$")

    # Casts and named-argument `:=` still work.
    assert_equal ["SELECT a:::b, a::int, fn(arg := $1), fn(arg:=$1)", [:val]],
                 Qsql::SQL.number_binds("SELECT a:::b, a::int, fn(arg := :val), fn(arg:=:val)")

    # Verify against live PostgreSQL 18.
    db.pg.exec("BEGIN").clear
    begin
      db.pg.exec("CREATE TEMP TABLE slice_t (arr int[], fooé int, foo$ int, hi int)").clear
      db.pg.exec("INSERT INTO slice_t VALUES (ARRAY[10, 20, 30], 1, 1, 2)").clear
      q = queries do
        const_set(:Slices, one("SELECT arr[fooé:hi] AS a, arr[foo$:hi] AS b FROM slice_t"))
        const_set(:Subscript, value("SELECT (ARRAY[10, 20, 30])[:hi::int]"))
        const_set(:BadColon, value("SELECT:foo"))
      end
      row = q::Slices.call(db)
      assert_equal [[10, 20], [10, 20]], [row.a, row.b]
      assert_equal 20, q::Subscript.call(db, hi: 2)
      assert_raises(PG::SyntaxError) { q::BadColon.compile!(db) }
    ensure
      db.pg.exec("ROLLBACK").clear
    end
  end

  def test_non_alpha_unicode_identifiers_in_write_reason
    # PostgreSQL treats all bytes 0x80..0xFF as identifier characters, not just Unicode letters.
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id FROM pg_temp.© FOR UPDATE")
    assert_equal "SELECT INTO", Qsql::SQL.write_reason("SELECT t1.© INTO TEMP copy_t1 FROM t1")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id FROM s.😀 FOR UPDATE")
    assert_nil Qsql::SQL.write_reason("WITH © AS (SELECT 1) SELECT * FROM ©")

    # Non-ASCII characters do not case-fold to ASCII keywords (e.g. U+212A Kelvin sign != 'K').
    assert_equal "KEY", Qsql::SQL.write_reason("KEY")

    db.pg.exec("BEGIN").clear
    begin
      db.pg.exec("CREATE TEMP TABLE © (id int)").clear
      assert_equal "LockRows", explain_top_node("SELECT id FROM pg_temp.© FOR UPDATE")
    ensure
      db.pg.exec("ROLLBACK").clear
    end
  end

  def test_session_reset_broadening_2c_11g
    # Every DEALLOCATE form (named or ALL) and DISCARD ALL, with any comments or line endings.
    resets = [
      "DISCARD ALL",
      "discard all;",
      "/* c */ DISCARD /* c */ ALL",
      "-- comment\rDISCARD ALL",
      "-- comment\r\nDISCARD ALL",
      "-- comment\nDISCARD ALL",
      "DISCARD\fALL",
      "DISCARD\vALL",
      "DEALLOCATE ALL",
      "DEALLOCATE PREPARE ALL",
      "/* reset */ DEALLOCATE PREPARE ALL;",
      "-- comment\rDEALLOCATE ALL",
      "DEALLOCATE foo",
      "DEALLOCATE PREPARE foo",
      "DEALLOCATE \"q_1234\"",
      "DEALLOCATE PREPARE \"q_1234\"",
      "DEALLOCATE U&\"stmt\"",
      "DEALLOCATE foo$1",
      "DEALLOCATE café",
      "-- comment\rDEALLOCATE foo",
      "/* c */ DEALLOCATE /* c */ PREPARE /* c */ \"q_1\" ; ",
      " ; ; DEALLOCATE foo ; ",
      "SELECT 1; DEALLOCATE foo",
      "SELECT 1; DISCARD ALL",
      "DEALLOCATE\fALL"
    ]
    resets.each do |sql|
      assert Qsql::SQL.session_reset?(sql), "expected session_reset? true for #{sql.inspect}"
    end

    non_resets = [
      "SELECT 'DEALLOCATE ALL'",
      "SELECT 'DISCARD ALL'",
      "SELECT $é$ ; DEALLOCATE ALL $é$",
      "SELECT 1 AS \"; DISCARD ALL\"",
      "SELECT deallocate FROM t",
      "SELECT discard FROM t",
      "/* DEALLOCATE ALL */ SELECT 1",
      "SELECT 1 -- DEALLOCATE ALL",
      "DISCARD TEMP",
      "DISCARD PLANS",
      "RESET ALL"
    ]
    non_resets.each do |sql|
      refute Qsql::SQL.session_reset?(sql), "expected session_reset? false for #{sql.inspect}"
    end

    # DISCARD TEMP / DISCARD PLANS / RESET ALL remain guarded by write classification.
    assert_equal "DISCARD", Qsql::SQL.write_reason("DISCARD TEMP")
    assert_equal "DISCARD", Qsql::SQL.write_reason("DISCARD PLANS")
    assert_equal "RESET", Qsql::SQL.write_reason("RESET ALL")
    assert_equal "DEALLOCATE", Qsql::SQL.write_reason("DEALLOCATE foo")

    # Named DEALLOCATE cannot be compiled as a query.
    q = queries { const_set(:DropOne, exec("DEALLOCATE some_stmt")) }
    assert_match(/db\.reset_session!/, assert_raises(Qsql::DefinitionError) { q::DropOne.compile!(db) }.message)
  end

  def test_switch_crlf_and_trailing_line_comment_2f_11g
    # §2f: CRLF-aware and CR-aware line cleanup when an off marker is alone on its line.
    assert_equal "SELECT id\r\nFROM t\r\n",
                 Qsql::SQL.switch("SELECT id\r\n  /*a*/\r\nFROM t\r\n", [:a], {})
    assert_equal "SELECT id\rFROM t\r",
                 Qsql::SQL.switch("SELECT id\r  /*a*/\rFROM t\r", [:a], {})
    assert_equal "SELECT id\nFROM t\n",
                 Qsql::SQL.switch("SELECT id\n  /*a*/\nFROM t\n", [:a], {})
    assert_equal "SELECT id\r\n",
                 Qsql::SQL.switch("  /*a*/\r\nSELECT id\r\n", [:a], {})
    assert_equal "SELECT id\r\nFROM t\r\n",
                 Qsql::SQL.switch("SELECT id\r\n  /*a*/\r\n  /*b*/\r\nFROM t\r\n", %i[a b], {})
    assert_equal "SELECT id\r\n  WHERE true\r\nFROM t\r\n",
                 Qsql::SQL.switch("SELECT id\r\n  /*a*/\r\n  /*b*/\r\nFROM t\r\n", %i[a b], a: "WHERE true")
    assert_equal "SELECT id FROM t WHERE true \r\nORDER BY id\r\n",
                 Qsql::SQL.switch("SELECT id FROM t WHERE true /*a*/\r\nORDER BY id\r\n", [:a], {})

    # §11g: optional replacement ending inside a `--` line comment must not swallow following SQL.
    switched = Qsql::SQL.switch("SELECT id FROM t WHERE true /*f*/ FOR UPDATE", [:f], f: "AND active -- only active")
    assert_equal "SELECT id FROM t WHERE true AND active -- only active\n FOR UPDATE", switched
    assert_equal "UPDATE", Qsql::SQL.write_reason(switched)

    adjacent = Qsql::SQL.switch("SELECT 1 /*a*//*b*/", %i[a b], a: "-- comment", b: "+ 2")
    assert_equal "SELECT 1 -- comment\n+ 2", adjacent

    # Replacements that do NOT end inside a `--` line comment get no extra newline.
    assert_equal "SELECT id FROM t WHERE true AND name <> '--' FOR UPDATE",
                 Qsql::SQL.switch("SELECT id FROM t WHERE true /*f*/ FOR UPDATE", [:f], f: "AND name <> '--'")
    assert_equal "SELECT id FROM t WHERE true -- c\nAND active FOR UPDATE",
                 Qsql::SQL.switch("SELECT id FROM t WHERE true /*f*/ FOR UPDATE", [:f], f: "-- c\nAND active")
    assert_equal "SELECT id FROM t WHERE true AND active -- c\n FOR UPDATE",
                 Qsql::SQL.switch("SELECT id FROM t WHERE true /*f*/ FOR UPDATE", [:f], f: "AND active -- c\n")
    assert_equal "SELECT id FROM t WHERE true AND active -- c\r FOR UPDATE",
                 Qsql::SQL.switch("SELECT id FROM t WHERE true /*f*/ FOR UPDATE", [:f], f: "AND active -- c\r")

    # Fragments ending inside a `--` line comment also terminate cleanly.
    expanded = Qsql::SQL.expand("SELECT {cols} FROM t FOR UPDATE", { "cols" => "id -- pk" })
    assert_equal "SELECT id -- pk\n FROM t FOR UPDATE", expanded
    assert_equal "UPDATE", Qsql::SQL.write_reason(expanded)

    # End-to-end with Query#optional (which calls text.strip, removing any trailing newline from heredocs).
    q = queries do
      const_set(:Locked, many("SELECT id FROM topics WHERE id = :id /*filter*/ FOR UPDATE")
        .optional(:filter, "AND visible -- only visible\n"))
    end
    stmt = q::Locked.variant(:filter).compile!(db)
    assert stmt.write?
    assert_equal "UPDATE", stmt.write_reason
    assert_equal "LockRows", explain_top_node(stmt.sql.sub("$1", "1"))
  end

  def test_invalid_and_non_utf8_encodings_fail_closed
    bad_inputs = [
      "SELECT '\xFF'".dup.force_encoding(Encoding::UTF_8),
      "SELECT \xC3".dup.force_encoding(Encoding::UTF_8),
      "SELECT \xE9".b,
      "SELECT 'café'".encode(Encoding::ISO_8859_1),
      "SELECT 1".encode(Encoding::UTF_16LE),
      "SELECT \x80".dup.force_encoding(Encoding::US_ASCII),
      "SELECT 1\0; DROP TABLE users",
      "\0AND false\0",
      nil,
      123
    ]

    owner = queries { const_set(:Read, value("SELECT 1 AS n /*part*/")) }
    bad_inputs.each do |sql|
      label = sql.is_a?(String) ? sql.encoding.to_s : sql.class.to_s
      assert_raises(Qsql::DefinitionError, "fragment on #{label}") { owner.fragment(:f, sql) }
      assert_raises(Qsql::DefinitionError, "optional on #{label}") { owner::Read.optional(:part, sql) }
      assert_raises(Qsql::DefinitionError, "expand on #{label}") { Qsql::SQL.expand(sql, {}) }
      assert_raises(Qsql::DefinitionError, "marker? on #{label}") { Qsql::SQL.marker?(sql, :m) }
      assert_raises(Qsql::DefinitionError, "markers on #{label}") { Qsql::SQL.markers(sql) }
      assert_raises(Qsql::DefinitionError, "switch on #{label}") { Qsql::SQL.switch(sql, [], {}) }
      assert_raises(Qsql::DefinitionError, "code on #{label}") { Qsql::SQL.code(sql) }
      assert_raises(Qsql::DefinitionError, "write_reason on #{label}") { Qsql::SQL.write_reason(sql) }
      assert_raises(Qsql::DefinitionError, "session_reset? on #{label}") { Qsql::SQL.session_reset?(sql) }
      assert_raises(Qsql::DefinitionError, "number_binds on #{label}") { Qsql::SQL.number_binds(sql) }
      assert_raises(Qsql::DefinitionError, "each_token on #{label}") { Qsql::SQL.each_token(sql) {} }
      assert_raises(Qsql::DefinitionError, "positional_param? on #{label}") { Qsql::SQL.positional_param?(sql) }
    end

    # ASCII-only SQL in another ASCII-compatible encoding (e.g. String.new) lexes the same.
    assert_equal ["SELECT $1", [:x]], Qsql::SQL.number_binds("SELECT :x".b)

    # Bad encoding inside fragment or optional replacement also fails closed.
    bad = "SELECT \xFF".dup.force_encoding(Encoding::UTF_8)
    assert_raises(Qsql::DefinitionError) { Qsql::SQL.expand("SELECT {f}", { "f" => bad }) }
    assert_raises(Qsql::DefinitionError) { Qsql::SQL.switch("SELECT /*m*/ 1", [:m], m: bad) }

    # Valid US-ASCII SQL is accepted by all methods.
    ascii = "SELECT id FROM topics WHERE id = :id /*m*/".encode(Encoding::US_ASCII)
    assert_equal ascii, Qsql::SQL.expand(ascii, {})
    assert Qsql::SQL.marker?(ascii, :m)
    assert_equal %w[m], Qsql::SQL.markers(ascii)
    assert_equal "SELECT id FROM topics WHERE id = :id ", Qsql::SQL.switch(ascii, [:m], {})
    assert_includes Qsql::SQL.code(ascii), "SELECT"
    assert_nil Qsql::SQL.write_reason(ascii)
    refute Qsql::SQL.session_reset?(ascii)
    assert_equal ["SELECT id FROM topics WHERE id = $1 /*m*/", [:id]], Qsql::SQL.number_binds(ascii)
  end

  def test_unterminated_tokens_fail_closed
    [
      "SELECT 'unterminated",
      "SELECT E'a\\'",
      "SELECT \"unterminated",
      "SELECT /* unterminated",
      "SELECT /* outer /* inner */",
      "SELECT $tag$ unterminated",
      "SELECT $é$ unterminated",
      "SELECT U&'unterminated",
      "SELECT U&\"unterminated"
    ].each do |sql|
      assert_equal "UNTERMINATED", Qsql::SQL.write_reason(sql), "expected fail-closed write_reason for #{sql.inspect}"
    end

    assert_includes Qsql::SQL.code("SELECT 'unterminated; DROP TABLE users"), ";"
  end

  def test_large_and_adversarial_sql_lexes_quickly
    inputs = [
      "SELECT id, title FROM t$q$ WHERE id = :id AND s = 'ok' AND d = $é$hi$é$ -- c\n" * 1400,
      "SELECT E'" + ("a\\n" * 33_000) + "'",
      "SELECT '" + ("abc''" * 20_000) + "'",
      "SELECT $tag$" + ("abcde" * 20_000) + "$tag$",
      "SELECT /*" + ("a*b/c" * 20_000) + "*/ 1",
      "SELECT E'a'" + ("\n  -- c\n" * 12_000) + " FROM t",
      ("/* " * 10_000) + "x",
      (1..10_000).map { |i| "$t#{i}$ " }.join
    ]

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    inputs.each do |sql|
      Qsql::SQL.number_binds(sql)
      Qsql::SQL.write_reason(sql)
      Qsql::SQL.session_reset?(sql)
      Qsql::SQL.code(sql)
      Qsql::SQL.markers(sql)
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_operator elapsed, :<, 2.0, "100KB / adversarial SQL lexing took #{elapsed.round(3)}s"
  end

  def test_write_reason_preserves_operators_and_brackets_around_substring_overlay
    # F1-1: operators and brackets between substring/overlay and `(` must not suppress FOR UPDATE/SHARE.
    locking_queries = [
      "SELECT substring + (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS substring) s",
      "SELECT overlay + (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS overlay) s",
      "SELECT substring = (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS substring) s",
      "SELECT overlay = (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS overlay) s",
      "SELECT substring[1] + (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT ARRAY[1] AS substring) s",
      "SELECT substring[(SELECT id FROM topics FOR UPDATE LIMIT 1)] FROM (SELECT ARRAY[1] AS substring) s",
      "SELECT overlay[(SELECT id FROM topics FOR UPDATE LIMIT 1)] FROM (SELECT ARRAY[1] AS overlay) s",
      "SELECT substring((SELECT 'abc' FROM topics FOR UPDATE LIMIT 1) FROM 1 FOR 1)",
      "SELECT overlay((SELECT 'abc' FROM topics FOR UPDATE LIMIT 1) PLACING 'x' FROM 1 FOR 1)",
      "SELECT substring(SELECT id FROM topics FOR UPDATE)",
      "SELECT substring(VALUES (1) FOR UPDATE)",
      "SELECT substring(TABLE topics FOR UPDATE)",
      "SELECT t.substring(name FROM 1 FOR update) FROM items t"
    ]
    locking_queries.each do |sql|
      assert_equal "UPDATE", Qsql::SQL.write_reason(sql), "expected UPDATE for #{sql.inspect}"
    end

    assert_equal "DELETE", Qsql::SQL.write_reason("SELECT substring(WITH x AS (DELETE FROM topics RETURNING 1) SELECT 1)")

    # Legitimate substring/overlay FOR length expressions stay reads, while subqueries inside stay writes.
    assert_nil Qsql::SQL.write_reason("SELECT id, substring(name FROM 1 FOR share) FROM items")
    assert_nil Qsql::SQL.write_reason("SELECT id, overlay(name PLACING 'x' FROM 1 FOR update) FROM items")
    assert_equal "FOR SHARE", Qsql::SQL.write_reason("SELECT id, substring(name FROM 1 FOR (SELECT n FROM topics FOR SHARE)) FROM items")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT id, substring(name FROM (SELECT 1 FROM topics FOR UPDATE) FOR share) FROM items")

    # Verify against live PostgreSQL 18 that PostgreSQL takes row locks (LockRows).
    [
      "SELECT substring + (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS substring) s",
      "SELECT overlay = (SELECT id FROM topics FOR UPDATE LIMIT 1) FROM (SELECT 1 AS overlay) s",
      "SELECT substring[(SELECT id FROM topics FOR UPDATE LIMIT 1)] FROM (SELECT ARRAY[10, 20] AS substring) s",
      "SELECT substring((SELECT title FROM topics FOR UPDATE LIMIT 1) FROM 1 FOR 1)"
    ].each do |sql|
      plan_json = db.pg.exec("EXPLAIN (FORMAT JSON) #{sql}").getvalue(0, 0)
      assert_includes plan_json, '"Node Type": "LockRows"', "expected LockRows in PG plan for #{sql}"
    end
  end

  def test_explain_options_quoted_and_unknown_fail_closed
    # F1-2: quoted/unicode-escaped ANALYZE options execute in PostgreSQL and must fail closed.
    fail_closed = [
      'EXPLAIN ("analyze") SELECT 1',
      'EXPLAIN (U&"analyze") SELECT 1',
      'EXPLAIN (U&"\0061nalyze") SELECT 1',
      'EXPLAIN ("analyze" true) SELECT 1',
      'EXPLAIN ("analyse") SELECT 1',
      'EXPLAIN (costs true, "analyze") SELECT 1',
      'EXPLAIN ("verbose") SELECT 1',
      'EXPLAIN (U&"verbose") SELECT 1',
      "EXPLAIN (unknown_option) SELECT 1",
      "EXPLAIN (unknown_option true) SELECT 1",
      "EXPLAIN () SELECT 1",
      "EXPLAIN (costs,) SELECT 1",
      "EXPLAIN (, costs) SELECT 1",
      "EXPLAIN (costs true false) SELECT 1",
      "EXPLAIN (costs (true)) SELECT 1",
      "EXPLAIN (format B'0''1') SELECT 1",
      "EXPLAIN (format json)"
    ]
    fail_closed.each do |sql|
      assert_equal "EXPLAIN", Qsql::SQL.write_reason(sql), "expected EXPLAIN fail-closed for #{sql.inspect}"
    end

    # Unquoted analyze/analyse still report EXPLAIN ANALYZE (or inner write reason).
    assert_equal "EXPLAIN ANALYZE", Qsql::SQL.write_reason("EXPLAIN (analyze) SELECT 1")
    assert_equal "EXPLAIN ANALYZE", Qsql::SQL.write_reason("EXPLAIN (analyse) SELECT 1")
    assert_equal "EXPLAIN ANALYZE", Qsql::SQL.write_reason("EXPLAIN (analyze false) SELECT 1")
    assert_equal "EXPLAIN ANALYZE", Qsql::SQL.write_reason("EXPLAIN (costs true, analyze) SELECT 1")
    assert_equal "UPDATE", Qsql::SQL.write_reason("EXPLAIN (analyze) UPDATE topics SET title = title")
    assert_equal "UPDATE", Qsql::SQL.write_reason("EXPLAIN (format json) SELECT id FROM topics FOR UPDATE")

    # Known unquoted non-executing options with valid values classify as reads.
    safe_explains = [
      "EXPLAIN (verbose, costs false, settings on, generic_plan, buffers off, wal off, timing off, summary on, memory on, format json, serialize none) SELECT 1",
      "EXPLAIN (format 'json', costs 'off') SELECT 1",
      'EXPLAIN (format "json", costs +1) SELECT 1',
      "EXPLAIN (costs 0) SELECT 1",
      "EXPLAIN VERBOSE SELECT 1",
      "EXPLAIN SELECT analyze FROM topics"
    ]
    safe_explains.each do |sql|
      assert_nil Qsql::SQL.write_reason(sql), "expected read (nil) for #{sql.inspect}"
    end

    # Verify against live PostgreSQL 18 that quoted / U& analyze options actually execute the query.
    [
      'EXPLAIN ("analyze") SELECT 1',
      'EXPLAIN (U&"analyze") SELECT 1',
      'EXPLAIN (U&"\0061nalyze") SELECT 1',
      'EXPLAIN ("analyze" true) SELECT 1'
    ].each do |sql|
      lines = db.pg.exec(sql).column_values(0).join("\n")
      assert_includes lines, "Execution Time:", "expected PG to execute #{sql}"
    end
  end

  def test_unterminated_quotes_after_ident_or_digit_and_e_continuation
    # F1-3: plain `'`/`"` right after an identifier or digit, and unterminated E-string continuations.
    cases = [
      "SELECT foo'x :a /*m*/ {f}",
      "SELECT 1\"x :a /*m*/ {f}",
      "SELECT fooE'x :a /*m*/ {f}",
      "SELECT 1E'x :a /*m*/ {f}",
      "SELECT foo\"x :a /*m*/ {f}",
      "SELECT 1'x :a /*m*/ {f}",
      "SELECT E'a'\n'b\\' :a /*m*/ {f} FROM topics",
      "SELECT E'a' -- c\r'b\\' :a /*m*/ {f} FROM topics",
      "SELECT E'a' /* c */\n'b\\'' :a /*m*/ {f} FROM topics",
      "SELECT B'01'\n'10 :a /*m*/ {f}",
      "SELECT X'aa'\n'bb :a /*m*/ {f}",
      "SELECT U&'a'\n'b :a /*m*/ {f}"
    ]
    cases.each do |sql|
      assert_equal "UNTERMINATED", Qsql::SQL.write_reason(sql), "write_reason for #{sql.inspect}"
      assert_equal [sql, []], Qsql::SQL.number_binds(sql), "number_binds must not rewrite #{sql.inspect}"
      assert_equal [], Qsql::SQL.markers(sql), "markers for #{sql.inspect}"
      refute Qsql::SQL.marker?(sql, :m), "marker? for #{sql.inspect}"
      assert_equal sql, Qsql::SQL.switch(sql, [:m], m: "X"), "switch must not rewrite #{sql.inspect}"
      assert_equal sql, Qsql::SQL.expand(sql, { "f" => "X" }), "expand must not rewrite #{sql.inspect}"
      refute Qsql::Check.plannable?(sql), "plannable? must be false for #{sql.inspect}"
      refute Qsql::SQL.positional_param?(sql.sub(":a", "$1")), "positional_param? for #{sql.inspect}"
    end

    # Semicolons inside unterminated tails remain visible to SQL.code / DB.single_statement?.
    [
      "SELECT foo'x; DROP TABLE users",
      "SELECT 1\"x; DROP TABLE users",
      "SELECT fooE'x; DROP TABLE users",
      "SELECT E'a'\n'b\\'; DROP TABLE users"
    ].each do |sql|
      assert_includes Qsql::SQL.code(sql), ";"
      refute Qsql::DB.single_statement?(sql)
    end

    # Verify PG treats E-string continuation with escaped quote as unterminated.
    assert_raises(PG::SyntaxError) { db.pg.exec("SELECT E'a'\n'b\\' FROM topics") }
  end

  def test_deep_parens_and_nested_block_comments_linear_no_stack_overflow
    # F1-4: n = 20_000 nested parens and nested block comments run in linear time without SystemStackError.
    n = 20_000
    deep_read = ("(" * n) + "SELECT 1" + (")" * n)
    deep_write = ("(" * n) + "SELECT id FROM topics FOR UPDATE" + (")" * n)
    deep_delete = ("(" * n) + "DELETE FROM topics" + (")" * n)
    deep_unbalanced = ("(" * n) + "SELECT 1"
    deep_block_ok = ("/* " * n) + "x" + (" */" * n) + " SELECT 1"
    deep_block_unclosed = ("/* " * n) + "x" + (" */" * (n - 1)) + " SELECT 1"

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil Qsql::SQL.write_reason(deep_read)
    assert Qsql::Check.plannable?(deep_read)
    assert_equal "UPDATE", Qsql::SQL.write_reason(deep_write)
    assert_equal "DELETE", Qsql::SQL.write_reason(deep_delete)
    assert_equal "(", Qsql::SQL.write_reason(deep_unbalanced)
    assert_nil Qsql::SQL.write_reason(deep_block_ok)
    assert Qsql::Check.plannable?(deep_block_ok)
    assert_equal [], Qsql::SQL.markers(deep_block_ok)
    assert_equal "UNTERMINATED", Qsql::SQL.write_reason(deep_block_unclosed)
    refute Qsql::Check.plannable?(deep_block_unclosed)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_operator elapsed, :<, 2.0, "n=#{n} deep parens/comments took #{elapsed.round(3)}s"
  end

  def test_bit_and_hex_strings_have_no_doubled_quote_escape
    # F1-5: B'...' and X'...' have no '' escape in PostgreSQL scan.l, only quotecontinue.
    tokens_b = Qsql::SQL.each_token("SELECT B'0''1'").map { |k, s, e| [k, "SELECT B'0''1'".byteslice(s, e - s)] }
    assert_equal [[:word, "SELECT"], [:space, " "], [:string, "B'0'"], [:string, "'1'"]], tokens_b

    tokens_x = Qsql::SQL.each_token("SELECT X'a''b'").map { |k, s, e| [k, "SELECT X'a''b'".byteslice(s, e - s)] }
    assert_equal [[:word, "SELECT"], [:space, " "], [:string, "X'a'"], [:string, "'b'"]], tokens_x

    assert_equal "UNTERMINATED", Qsql::SQL.write_reason("SELECT B'0'' FROM topics")
    assert_equal "UNTERMINATED", Qsql::SQL.write_reason("SELECT X'a'' FROM topics")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT B'0''' , id FROM topics FOR UPDATE")
    assert_equal "UPDATE", Qsql::SQL.write_reason("SELECT X'a''' , id FROM topics FOR UPDATE")

    # Continuations across newline/comment stay in bit/hex string mode.
    cont_b = "SELECT B'01' -- c\n'10'"
    assert_equal [[:word, "SELECT"], [:space, " "], [:string, "B'01' -- c\n'10'"]],
                 Qsql::SQL.each_token(cont_b).map { |k, s, e| [k, cont_b.byteslice(s, e - s)] }
    cont_x = "SELECT X'aa'\n'bb'"
    assert_equal [[:word, "SELECT"], [:space, " "], [:string, "X'aa'\n'bb'"]],
                 Qsql::SQL.each_token(cont_x).map { |k, s, e| [k, cont_x.byteslice(s, e - s)] }

    # Verify against live PostgreSQL 18.
    assert_raises(PG::SyntaxError) { db.pg.exec("SELECT B'0''1'") }
    assert_raises(PG::SyntaxError) { db.pg.exec("SELECT X'a''b'") }
    assert_equal "0110", db.pg.exec(cont_b).getvalue(0, 0)
    assert_equal "1010101010111011", db.pg.exec(cont_x).getvalue(0, 0)
  end

  def test_check_plannable_uses_ascii_case_folding_and_token_stream
    # F1-6: Unicode case-folding like U+017F (ſ) must not match SELECT; identifier continuations must not match.
    refute Qsql::Check.plannable?("ſELECT 1")
    refute Qsql::Check.plannable?("SELECTé 1")
    refute Qsql::Check.plannable?("SELECT$ 1")
    refute Qsql::Check.plannable?(nil)
    refute Qsql::Check.plannable?(123)
    refute Qsql::Check.plannable?("EXPLAIN SELECT 1")
    refute Qsql::Check.plannable?("SELECT 'unterminated")

    assert Qsql::Check.plannable?("select 1")
    assert Qsql::Check.plannable?("VALUES (1)")
    assert Qsql::Check.plannable?("TABLE topics")
    assert Qsql::Check.plannable?("WITH x AS (SELECT 1) SELECT * FROM x")
    assert Qsql::Check.plannable?("INSERT INTO topics (title) VALUES ('x')")
    assert Qsql::Check.plannable?("UPDATE topics SET title = title")
    assert Qsql::Check.plannable?("DELETE FROM topics WHERE false")
    assert Qsql::Check.plannable?("MERGE INTO topics t USING topics s ON false WHEN MATCHED THEN DELETE")

    assert_raises(PG::SyntaxError) { db.pg.exec("ſELECT 1") }
  end

  def test_with_cte_literally_named_recursive
    # F1-7: CTE literally named `recursive` is a read unless its body or main query writes.
    assert_nil Qsql::SQL.write_reason("WITH recursive AS (SELECT 1 AS x) SELECT x FROM recursive")
    assert_nil Qsql::SQL.write_reason("WITH recursive(x) AS (SELECT 1) SELECT x FROM recursive")
    assert_nil Qsql::SQL.write_reason("WITH recursive recursive AS (SELECT 1 AS x) SELECT x FROM recursive")
    assert_nil Qsql::SQL.write_reason("WITH recursive AS NOT MATERIALIZED (SELECT 1 AS x) SELECT x FROM recursive")
    assert_nil Qsql::SQL.write_reason('WITH RECURSIVE "as" AS (SELECT 1) SELECT * FROM "as"')

    assert_equal "DELETE", Qsql::SQL.write_reason("WITH recursive AS (DELETE FROM topics RETURNING id) SELECT id FROM recursive")
    assert_equal "DELETE", Qsql::SQL.write_reason("WITH recursive(id) AS (DELETE FROM topics RETURNING id) SELECT id FROM recursive")
    assert_equal "UPDATE", Qsql::SQL.write_reason("WITH recursive AS (SELECT 1 AS x) SELECT x FROM recursive FOR UPDATE")
    assert_equal "DELETE", Qsql::SQL.write_reason("WITH recursive recursive AS (DELETE FROM topics RETURNING id) SELECT id FROM recursive")

    # Verify against live PostgreSQL 18.
    assert_equal "1", db.pg.exec("WITH recursive AS (SELECT 1 AS x) SELECT x FROM recursive").getvalue(0, 0)
    assert_equal "1", db.pg.exec("WITH recursive(x) AS (SELECT 1) SELECT x FROM recursive").getvalue(0, 0)
  end

  def test_parenthesized_slice_lower_bound_bind_tradeoff
    # F1-8: Documented trade-off — `)` does not block `:bind`, so `arr[(1):hi]` treats `:hi` as a
    # bind (`arr[(1)$1]`). That fails closed at PostgreSQL with a syntax error rather than silently
    # executing unintended SQL.
    sql, names = Qsql::SQL.number_binds("SELECT (ARRAY[10, 20, 30])[(1):hi]")
    assert_equal ["SELECT (ARRAY[10, 20, 30])[(1)$1]", [:hi]], [sql, names]
    assert_raises(PG::SyntaxError) { db.pg.exec_params(sql, [2]) }
  end

  def test_markers_and_switch_are_linear_with_many_distinct_markers
    assert_equal %w[b a c], Qsql::SQL.markers("SELECT /*b*/ /*a*/ /*b*/ /*c*/ /*a*/ 1")
    assert_equal "SELECT 1 + 1", Qsql::SQL.switch("SELECT 1 /*m1*/", Set[:m1], m1: "+ 1")

    n = 20_000
    expected = (1..n).map { |i| "m#{i}" }
    marker_syms = expected.map(&:to_sym)
    sql = "SELECT 1 " + expected.map { |m| "/*#{m}*/" }.join(" ") + " /*m1*/"

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    found = Qsql::SQL.markers(sql)
    markers_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    switched = Qsql::SQL.switch(sql, marker_syms, { m1: "+ 1", :"m#{n}" => "+ 2" })
    switch_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t1

    assert_equal expected, found
    assert_equal "SELECT 1 + 1" + (" " * (n - 1)) + "+ 2 + 1", switched
    assert_operator markers_elapsed, :<, 0.5, "SQL.markers on #{n} distinct markers took #{markers_elapsed.round(3)}s"
    assert_operator switch_elapsed, :<, 0.5, "SQL.switch on #{n} distinct markers took #{switch_elapsed.round(3)}s"
  end

  def test_single_statement_rejects_unterminated_and_multi_statement_sql
    [
      "SELECT 'unterminated",
      "SELECT 'unterminated;",
      "SELECT E'a\\'",
      "SELECT \"unterminated",
      "SELECT /* unterminated",
      "SELECT /* outer /* inner */",
      "SELECT $tag$ unterminated",
      "SELECT $é$ unterminated",
      "SELECT U&'unterminated",
      "SELECT U&\"unterminated",
      "SELECT B'0''",
      "SELECT X'a''",
      "SELECT 1; /* unterminated",
      "SELECT 1; SELECT 2",
      "; SELECT 1",
      "/* c */ ; SELECT 1",
      "SELECT 1; -- c\nSELECT 2",
      nil,
      123,
      "SELECT 1\0",
      "SELECT \xFF".dup.force_encoding("UTF-8"),
      "SELECT \xE9".b
    ].each do |sql|
      refute Qsql::DB.single_statement?(sql), "expected DB.single_statement? to be false for #{sql.inspect}"
    end

    [
      "SELECT 1",
      "SELECT 1;",
      "SELECT 1;;  ",
      "-- c\nSELECT 1",
      "/* c */ SELECT 1 /* c2 */ ; -- end",
      "SELECT ';'",
      "SELECT $$;$$, $é$;$é$, \";\", /* ; */ 1 -- ;",
      "SELECT 1;".encode("ISO-8859-1")
    ].each do |sql|
      assert Qsql::DB.single_statement?(sql), "expected DB.single_statement? to be true for #{sql.inspect}"
    end
  end

  def test_result_star_reads_only_the_statements_own_result_list
    [
      "SELECT * FROM t", "SELECT id, t . * , 1 AS x FROM t", "SELECT (t).* FROM t", "SELECT DISTINCT * FROM t",
      "SELECT DISTINCT ON (a, b) * FROM t", "SELECT DISTINCT ON (a) *, 1 AS n FROM t", "SELECT DISTINCT ON (a) *",
      "WITH x AS (SELECT id FROM t) SELECT * FROM x", "(SELECT * FROM a) UNION ALL (SELECT * FROM b)",
      "SELECT id FROM a UNION ALL SELECT * FROM b", "TABLE t", "INSERT INTO a (id) VALUES (:id) RETURNING *",
      "UPDATE a SET n = n * 2 RETURNING a.*", "DELETE FROM a USING b WHERE a.id = b.id RETURNING b.id, a.*"
    ].each { |sql| assert Qsql::SQL.result_star?(sql), sql }
    [
      "SELECT count(*) FROM t", "SELECT to_jsonb(t.*) AS j FROM t", "SELECT a * b AS c, 2 * a AS d, 1.*2 AS e, :n * 2 AS f FROM t",
      "SELECT (a) * b AS c, id FROM t", "SELECT id FROM (SELECT * FROM t) x", "WITH x AS (SELECT * FROM t) SELECT id FROM x",
      "WITH x AS (TABLE t) SELECT id FROM x", "SELECT 1 AS table", "SELECT id, '*' AS s, \"*\" FROM t /* t.* */ -- *",
      "((SELECT id FROM a))", "INSERT INTO a SELECT * FROM b RETURNING id", "UPDATE a SET n = n * 2 RETURNING n",
      "WITH d AS (DELETE FROM a RETURNING *) SELECT id FROM d"
    ].each { |sql| refute Qsql::SQL.result_star?(sql), sql }
  end
end
