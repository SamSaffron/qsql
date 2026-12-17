# frozen_string_literal: true

require_relative "test_helper"
require "qsql/affected"
require "qsql/cli"
require "stringio"
require "tmpdir"

class SecurityExecutionTest < QsqlTest
  class RecordingPolicy
    attr_reader :allowed_checks, :write_checks
    attr_accessor :allow_at_enqueue, :allow_at_exec, :scoped

    def initialize(allow_at_enqueue: true, allow_at_exec: true, scoped: false)
      @allow_at_enqueue = allow_at_enqueue
      @allow_at_exec = allow_at_exec
      @scoped = scoped
      @allowed_checks = []
      @write_checks = []
    end

    def scoped_writes? = @scoped

    def check_write_allowed!(statement)
      @allowed_checks << statement.label
      raise Qsql::Error, "blocked at enqueue: #{statement.label}" unless @allow_at_enqueue
    end

    def check_write!(statement)
      @write_checks << statement.label
      raise Qsql::Error, "blocked at exec: #{statement.label}" unless @allow_at_exec
    end

    def translate_pg_error(error, _statement = nil, _params = nil) = error
  end

  def setup
    @connections = []
  end

  def teardown
    @connections.each { |pg| pg.finish unless pg.finished? }
  end

  def fresh_db(**options)
    pg = PG.connect(db.pg.conninfo_hash.compact)
    @connections << pg
    Qsql.connect(pg, **options)
  end

  # --- §3: execution-boundary write policy in DB#exec ---

  def test_db_exec_enforces_write_policy_directly_and_only_once_when_instrumented
    conn = fresh_db
    q = queries do
      const_set(:Read, value("SELECT id FROM users WHERE id = :id"))
      const_set(:Write, exec("UPDATE users SET username = username WHERE id = :id"))
      const_set(:UncompiledWrite, exec("UPDATE users SET username = username WHERE id = :id"))
    end
    q::Read.compile!(conn)
    q::Write.compile!(conn)

    events = []
    handle = Qsql.subscribe { |event| events << event }

    # Denied write fails before execution and before instrumentation.
    denied = RecordingPolicy.new(allow_at_exec: false)
    conn.policy = denied
    error = assert_raises(Qsql::Error) { conn.exec(q::Write, [1]) }
    assert_includes error.message, "blocked at exec"
    assert_equal [q::Write.label], denied.write_checks
    assert_empty events

    # Denied write on unprepared view shares @state[:policy] and is also blocked.
    error = assert_raises(Qsql::Error) { conn.unprepared.exec(q::Write, [1]) }
    assert_includes error.message, "blocked at exec"
    assert_equal [q::Write.label, q::Write.label], denied.write_checks
    assert_empty events

    # Allowed write with instrumentation checks write policy strictly ONCE (not twice via instrumented_exec).
    allowed = RecordingPolicy.new(allow_at_exec: true)
    conn.policy = allowed
    res = conn.exec(q::Write, [1])
    assert_equal 1, res.cmd_tuples
    res.clear
    assert_equal [q::Write.label], allowed.write_checks
    assert_equal [q::Write.label], events.map(&:label)

    # Explicit nil subscribers still enforces write policy.
    events.clear
    res = conn.exec(q::Write, [1], nil)
    assert_equal 1, res.cmd_tuples
    res.clear
    assert_equal [q::Write.label, q::Write.label], allowed.write_checks
    assert_empty events

    # Reads never invoke check_write!.
    res = conn.exec(q::Read, [1])
    assert_equal 1, res.ntuples
    res.clear
    assert_equal [q::Write.label, q::Write.label], allowed.write_checks

    # Statement#call enforces write policy strictly once via DB#exec (even when instrumented).
    allowed.write_checks.clear
    events.clear
    assert_equal 1, q::Write.call(conn, id: 1)
    assert_equal [q::Write.label], allowed.write_checks
    assert_equal [q::Write.label], events.map(&:label)

    # Denied Statement#call fails before execution and instrumentation.
    events.clear
    conn.policy = denied
    assert_raises(Qsql::Error) { q::Write.call(conn, id: 1) }
    assert_empty events

    # Uncompiled statements and non-Statements raise Qsql::Error without running policy or publishing events.
    uncompiled_read = q.const_set(:UncompiledRead, q.value("SELECT id FROM users WHERE id = :id"))
    anonymous_uncompiled = q.value("SELECT 1 AS n")
    Qsql.unregister { |query| query.equal?(anonymous_uncompiled) } # keep unnamed queries out of later Check.run tests
    spoof = Struct.new(:write?, :key, :custom_plan?, :pg_name, :sql, :format, :param_map, :result_map)
                  .new(false, q::Read.key, false, q::Read.pg_name, q::Read.sql, q::Read.format, q::Read.param_map, q::Read.result_map)
    events.clear
    denied.write_checks.clear
    [q::UncompiledWrite, uncompiled_read, anonymous_uncompiled, "SELECT 1", nil, Object.new, spoof].each do |bad|
      assert_raises(Qsql::Error, "expected Qsql::Error for #{bad.inspect}") { conn.exec(bad, [1]) }
      assert_raises(Qsql::Error, "expected Qsql::Error for unprepared #{bad.inspect}") { conn.unprepared.exec(bad, [1]) }
      assert_raises(Qsql::Error, "expected Qsql::Error (uninstrumented) for #{bad.inspect}") { conn.exec(bad, [1], nil) }
    end
    assert_empty events, "uncompiled/non-Statement DB#exec failures must not publish instrumentation events"
    assert_empty denied.write_checks, "uncompiled/non-Statement DB#exec must fail before write policy"
  ensure
    Qsql.unsubscribe(handle) if handle
  end

  # --- §3: execution-boundary write policy in Pipeline#enqueue / Pipeline#run ---

  def test_pipeline_enqueue_enforces_write_policy_directly_and_rechecks_on_send
    conn = fresh_db
    q = queries do
      const_set(:Read, value("SELECT id FROM users WHERE id = :id"))
      const_set(:WriteA, exec("UPDATE users SET username = username WHERE id = :id"))
      const_set(:WriteB, exec("UPDATE users SET name = name WHERE id = :id"))
      const_set(:SkipWrite, many("UPDATE users SET name = name WHERE id = ANY(:ids) RETURNING id").skip_if_empty(:ids))
      const_set(:Uncompiled, exec("UPDATE users SET name = name WHERE id = :id"))
    end
    [q::Read, q::WriteA, q::WriteB, q::SkipWrite].each { |s| s.compile!(conn) }

    # Direct enqueue (as Association#load uses) enforces check_write_allowed! immediately.
    denied_enqueue = RecordingPolicy.new(allow_at_enqueue: false, allow_at_exec: true)
    conn.policy = denied_enqueue
    error = assert_raises(Qsql::Error) do
      conn.pipeline { |p| p.__send__(:enqueue, q::WriteA, [1]) }
    end
    assert_includes error.message, "blocked at enqueue"
    assert_equal [q::WriteA.label], denied_enqueue.allowed_checks
    assert_empty denied_enqueue.write_checks

    # Enqueue allowed, send denied: raises at run before sending anything.
    denied_send = RecordingPolicy.new(allow_at_enqueue: true, allow_at_exec: false)
    conn.policy = denied_send
    error = assert_raises(Qsql::Error) do
      conn.pipeline { |p| p.__send__(:enqueue, q::WriteA, [1]) }
    end
    assert_includes error.message, "blocked at exec"
    assert_equal [q::WriteA.label], denied_send.allowed_checks
    assert_equal [q::WriteA.label], denied_send.write_checks

    # Non-scoped policy with multiple writes checks each at enqueue and check_write! once at send.
    non_scoped = RecordingPolicy.new(scoped: false)
    conn.policy = non_scoped
    fa = fb = nil
    conn.pipeline do |p|
      fa = p.__send__(:enqueue, q::WriteA, [1])
      fb = p.__send__(:enqueue, q::WriteB, [1])
      p.__send__(:enqueue, q::Read, [1])
    end
    assert_equal [1, 1], [fa.value, fb.value]
    assert_equal [q::WriteA.label, q::WriteB.label], non_scoped.allowed_checks
    assert_equal [q::WriteA.label], non_scoped.write_checks

    # Scoped policy rechecks every write entry at send.
    scoped = RecordingPolicy.new(scoped: true)
    conn.policy = scoped
    conn.pipeline do |p|
      p.__send__(:enqueue, q::WriteA, [1])
      p.__send__(:enqueue, q::WriteB, [1])
    end
    assert_equal [q::WriteA.label, q::WriteB.label], scoped.allowed_checks
    assert_equal [q::WriteA.label, q::WriteB.label], scoped.write_checks

    # Policy attached mid-block (was nil at enqueue) is still enforced for all writes at send.
    late_policy = RecordingPolicy.new(allow_at_exec: false)
    conn.policy = nil
    error = assert_raises(Qsql::Error) do
      conn.pipeline do |p|
        p.__send__(:enqueue, q::WriteA, [1])
        p.__send__(:enqueue, q::WriteB, [1])
        conn.policy = late_policy
      end
    end
    assert_includes error.message, "blocked at exec"
    assert_equal [q::WriteA.label], late_policy.write_checks

    # Skipped write (params = nil) does not trigger write policy.
    skip_policy = RecordingPolicy.new(allow_at_enqueue: false, allow_at_exec: false)
    conn.policy = skip_policy
    res = conn.pipeline { |p| p.call(q::SkipWrite, ids: []) }
    assert_equal [], res.value
    assert_empty skip_policy.allowed_checks
    assert_empty skip_policy.write_checks

    # Uncompiled statement cannot be enqueued directly.
    assert_raises(ArgumentError) do
      conn.pipeline { |p| p.__send__(:enqueue, q::Uncompiled, [1]) }
    end

    # Enqueue after pipeline finishes raises Error.
    captured = nil
    conn.pipeline { |p| captured = p }
    assert_raises(Qsql::Error) { captured.__send__(:enqueue, q::Read, [1]) }
  end

  # --- §8: DB#catalog simple-protocol hardening & Check / Affected ---

  def test_catalog_uses_extended_protocol_and_rejects_multi_statement_sql
    conn = fresh_db

    # Plain multi-statement SQL goes over extended protocol and is rejected by PostgreSQL.
    assert_raises(PG::SyntaxError) do
      conn.catalog("SELECT 1; CREATE TEMP TABLE qsql_cat_multi_1 (id int)")
    end
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_multi_1')").dig(0, 0)

    # Parameterized multi-statement SQL is also rejected.
    assert_raises(PG::SyntaxError) do
      conn.catalog("SELECT $1::int; CREATE TEMP TABLE qsql_cat_multi_2 (id int)", [1])
    end
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_multi_2')").dig(0, 0)

    # EXPLAIN (GENERIC_PLAN) with multi-statement SQL is rejected BEFORE touching pg.exec.
    simple_calls = 0
    orig_exec = conn.pg.method(:exec)
    conn.pg.define_singleton_method(:exec) do |*args, &blk|
      simple_calls += 1
      orig_exec.call(*args, &blk)
    end

    [
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int; CREATE TEMP TABLE qsql_cat_ex1 (id int)",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT 1; CREATE TEMP TABLE qsql_cat_ex2 (id int)",
      "#{Qsql::Schema::EXPLAIN_PREFIX}; SELECT $1::int",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int -- c\r; CREATE TEMP TABLE qsql_cat_ex3 (id int)",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT a$q$ FROM users WHERE id = $1; CREATE TEMP TABLE qsql_cat_ex4 (id int); SELECT a$q$",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int\0; SELECT 2",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int \xFF".dup.force_encoding("UTF-8"),
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int \xE9".b
    ].each do |bad_sql|
      assert_raises(Qsql::Error, "expected rejection for #{bad_sql.inspect}") { conn.catalog(bad_sql) }
    end
    assert_equal 0, simple_calls, "rejected EXPLAIN queries must never reach pg.exec"
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_ex1')").dig(0, 0)
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_ex2')").dig(0, 0)
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_ex3')").dig(0, 0)
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_cat_ex4')").dig(0, 0)

    # EXPLAIN without $n (including $1 inside string/comment) uses extended protocol, not simple protocol.
    [
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT 1 AS n",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT '$1' AS s /* $2 */ -- $3"
    ].each do |ext_sql|
      json = conn.catalog(ext_sql).dig(0, 0)
      assert_kind_of Hash, JSON.parse(json)[0]["Plan"]
    end
    assert_equal 0, simple_calls

    # DB.single_statement? relies on SQL.code/validate_sql! and SQL::TOKEN shim is removed.
    refute Qsql::SQL.const_defined?(:TOKEN)
    refute Qsql::SQL.const_defined?(:E_CONTINUATION)
    assert Qsql::DB.single_statement?("SELECT 1")
    assert Qsql::DB.single_statement?("SELECT 1;".encode("ISO-8859-1"))
    refute Qsql::DB.single_statement?(nil)
    refute Qsql::DB.single_statement?(123)
    refute Qsql::DB.single_statement?("SELECT 1\0")
    refute Qsql::DB.single_statement?("SELECT \xFF".dup.force_encoding("UTF-8"))
    refute Qsql::DB.single_statement?("SELECT \xE9".b)
    refute Qsql::DB.single_statement?("SELECT 1; SELECT 2")
    refute Qsql::DB.single_statement?("; SELECT 1")

    # EXPLAIN with $n legitimately uses simple protocol, including trailing ';' and ';' in strings/comments.
    [
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT id FROM users WHERE id = $1",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT id FROM users WHERE id = $1;",
      "#{Qsql::Schema::EXPLAIN_PREFIX}SELECT ';', $$ ; $$, $é$;$é$ FROM users WHERE id = $1 /* ; */ -- ;"
    ].each do |ok_sql|
      plan = JSON.parse(conn.catalog(ok_sql).dig(0, 0))[0]["Plan"]
      assert_kind_of Hash, plan
    end
    assert_equal 3, simple_calls
  end

  def test_check_and_affected_reject_multi_statement_and_leading_semicolon_sql
    assert Qsql::Check.plannable?("SELECT 1")
    assert Qsql::Check.plannable?("SELECT 1;")
    assert Qsql::Check.plannable?("/* Q */ SELECT 'a;b' AS s;")
    assert Qsql::Check.plannable?("(SELECT 1)")
    refute Qsql::Check.plannable?("SELECT 1; DROP TABLE users")
    refute Qsql::Check.plannable?("; SELECT 1")
    refute Qsql::Check.plannable?("/* Q */ ; SELECT 1")
    refute Qsql::Check.plannable?("SHOW work_mem")
    refute Qsql::Check.plannable?("SELECT 1\0; DROP TABLE users")
    refute Qsql::Check.plannable?("SELECT \xFF".dup.force_encoding("UTF-8"))

    conn = fresh_db
    q = queries do
      const_set(:Multi, value("SELECT 1 AS n; CREATE TEMP TABLE qsql_chk_pwn (id int)"))
      const_set(:LeadingSemi, value("; SELECT 1 AS n"))
    end
    results = Qsql::Check.run(conn, [q::Multi, q::LeadingSemi], strict: true)
    assert_equal [:fail, :fail], results.map(&:status)
    assert_nil conn.catalog("SELECT to_regclass('pg_temp.qsql_chk_pwn')").dig(0, 0)

    # Affected also refuses multi-statement and leading-semicolon SQL without executing them.
    before = Qsql.queries
    begin
      Dir.mktmpdir do |dir|
        file = File.join(dir, "queries.rb")
        File.write(file, <<~RUBY)
          module SecAffected
            extend Qsql::Queries
            Multi = value("SELECT id FROM topics; CREATE TEMP TABLE qsql_aff_pwn (id int)")
            LeadingSemi = value("; SELECT id FROM topics")
          end
        RUBY
        out = StringIO.new
        code = Qsql::CLI.run(["affected", "--table", "topics", "--json", file], out:)
        assert_equal 1, code
        data = JSON.parse(out.string)
        assert_empty data.fetch("matches")
        assert_equal 2, data.fetch("errors").size
        assert_nil db.catalog("SELECT to_regclass('pg_temp.qsql_aff_pwn')").dig(0, 0)
      end
    ensure
      Qsql.replace_queries(before)
      Object.send(:remove_const, :SecAffected) if Object.const_defined?(:SecAffected, false)
    end
  end

  # --- §9: DuplicatePstatement close + fresh re-prepare ---

  def test_duplicate_pstatement_closes_and_reprepares_fresh_on_direct_idle_session
    skip "direct session DuplicatePstatement recovery only applies without tracked pooler" if pooled?
    conn = fresh_db
    refute conn.respond_to?(:adopt_duplicate_prepared)
    refute conn.respond_to?(:matching_prepared?, true)

    q = queries { const_set(:One, value("SELECT 42 AS n")) }::One
    q.compile!(conn)

    # 1. Recovery when qsql lost track of a statement it prepared itself.
    conn.pg.prepare(q.pg_name, q.sql).clear
    assert_equal 42, q.call(conn)
    assert_includes conn.prepared, q.pg_name

    # 2. Pre-existing protocol-prepared statement with DIFFERENT SQL is closed and re-prepared fresh.
    conn_diff = fresh_db
    conn_diff.pg.prepare(q.pg_name, "SELECT 999 AS n").clear
    assert_equal 42, q.call(conn_diff)
    assert_includes conn_diff.prepared, q.pg_name

    # 3. Pre-existing SQL PREPARE under the same name is closed and re-prepared fresh.
    conn_sql = fresh_db
    conn_sql.pg.exec("PREPARE #{conn_sql.pg.quote_ident(q.pg_name)} AS SELECT 999 AS n").clear
    assert_equal 42, q.call(conn_sql)
    assert_includes conn_sql.prepared, q.pg_name

    # 4. Spoofed pg_prepared_statements in pg_temp is ignored; stale statement is closed and re-prepared.
    conn_spoof = fresh_db
    conn_spoof.pg.prepare(q.pg_name, "SELECT 999 AS n").clear
    conn_spoof.pg.exec("CREATE TEMP TABLE pg_prepared_statements (name text, statement text, from_sql boolean)").clear
    conn_spoof.pg.exec_params("INSERT INTO pg_temp.pg_prepared_statements VALUES ($1, $2, false)", [q.pg_name, q.sql]).clear
    assert_equal 42, q.call(conn_spoof)
    assert_includes conn_spoof.prepared, q.pg_name

    # 5. Statement prepared under another search_path with identical SQL text is closed and re-prepared under current search_path.
    s1 = "qsql_dup_sp1_#{Process.pid}_#{object_id}"
    s2 = "qsql_dup_sp2_#{Process.pid}_#{object_id}"
    conn_sp = fresh_db
    begin
      conn_sp.pg.exec(<<~SQL).clear
        CREATE SCHEMA #{s1};
        CREATE SCHEMA #{s2};
        CREATE TABLE #{s1}.dup_sp_t (label text NOT NULL);
        CREATE TABLE #{s2}.dup_sp_t (label text NOT NULL);
        INSERT INTO #{s1}.dup_sp_t VALUES ('from_s1');
        INSERT INTO #{s2}.dup_sp_t VALUES ('from_s2');
      SQL
      conn_sp.pg.exec("SET search_path = #{s1}").clear
      sp_q = queries { const_set(:ReadSp, value("SELECT label FROM dup_sp_t LIMIT 1")) }::ReadSp
      sp_q.compile!(conn_sp)
      conn_sp.pg.prepare(sp_q.pg_name, sp_q.sql).clear
      conn_sp.pg.exec("SET search_path = #{s2}").clear
      assert_equal "from_s2", sp_q.call(conn_sp)
      assert_includes conn_sp.prepared, sp_q.pg_name
    ensure
      conn_sp.pg.exec("SET client_min_messages = warning; DROP SCHEMA IF EXISTS #{s1}, #{s2} CASCADE").clear unless conn_sp.pg.finished?
    end
  end

  def test_duplicate_pstatement_pipeline_closes_names_and_transaction_raises
    skip "direct session DuplicatePstatement recovery only applies without tracked pooler" if pooled?
    q = queries { const_set(:One, value("SELECT 42 AS n")) }::One
    q.compile!(db)

    # 1. Pipeline with matching lost-track statement: batch fails with DuplicatePstatement,
    # reconcile closes the name (does not adopt), and the next call re-prepares cleanly.
    conn_same = fresh_db
    conn_same.pg.prepare(q.pg_name, q.sql).clear
    error = assert_raises(Qsql::PipelineError) { conn_same.pipeline { |p| p.call(q) } }
    assert_instance_of PG::DuplicatePstatement, error.cause
    refute_includes conn_same.prepared, q.pg_name
    assert_empty conn_same.catalog("SELECT name FROM pg_catalog.pg_prepared_statements WHERE name = $1", [q.pg_name])
    assert_equal 42, conn_same.pipeline { |p| p.call(q) }.value
    assert_includes conn_same.prepared, q.pg_name

    # 2. Pipeline with mismatched SQL under the same name: batch fails without executing stale SQL,
    # reconcile closes the duplicate name, and the next call parses q.sql fresh.
    conn_diff = fresh_db
    conn_diff.pg.prepare(q.pg_name, "SELECT 999 AS n").clear
    error = assert_raises(Qsql::PipelineError) { conn_diff.pipeline { |p| p.call(q) } }
    assert_instance_of PG::DuplicatePstatement, error.cause
    refute_includes conn_diff.prepared, q.pg_name
    assert_empty conn_diff.catalog("SELECT name FROM pg_catalog.pg_prepared_statements WHERE name = $1", [q.pg_name])
    assert_equal 42, conn_diff.pipeline { |p| p.call(q) }.value

    # 3. Inside a transaction, DuplicatePstatement raises without closing inside the aborted tx.
    conn_tx = fresh_db
    conn_tx.pg.prepare(q.pg_name, q.sql).clear
    assert_raises(PG::DuplicatePstatement) do
      conn_tx.transaction { q.call(conn_tx) }
    end
    refute_includes conn_tx.prepared, q.pg_name
    error_tx = assert_raises(Qsql::PipelineError) do
      conn_tx.transaction { conn_tx.pipeline { |p| p.call(q) } }
    end
    assert_instance_of PG::DuplicatePstatement, error_tx.cause
    refute_includes conn_tx.prepared, q.pg_name

    # 4. Without close_prepared support, DuplicatePstatement still fails closed cleanly.
    conn_old = fresh_db
    conn_old.pg.prepare(q.pg_name, q.sql).clear
    orig_respond_to = conn_old.pg.method(:respond_to?)
    conn_old.pg.define_singleton_method(:respond_to?) { |name, *rest| name != :close_prepared && orig_respond_to.call(name, *rest) }
    assert_raises(PG::DuplicatePstatement) { q.call(conn_old) }
    error_old = assert_raises(Qsql::PipelineError) { conn_old.pipeline { |p| p.call(q) } }
    assert_instance_of PG::DuplicatePstatement, error_old.cause
  end

  # --- §2d / §7: standard_conforming_strings runtime check ---

  def test_db_refuses_standard_conforming_strings_off_on_connect_sync_and_explain
    skip "requires direct session GUC control" if pooled?
    pg = PG.connect(db.pg.conninfo_hash.compact)
    @connections << pg

    # Refused at DB construction / Qsql.connect when standard_conforming_strings is off.
    pg.exec("SET standard_conforming_strings = off").clear
    error = assert_raises(Qsql::Error) { Qsql::DB.new(pg) }
    assert_includes error.message, "standard_conforming_strings"
    assert_raises(Qsql::Error) { Qsql.connect(pg) }
    assert_nil pg.instance_variable_get(:@q_db)

    # Succeeds once standard_conforming_strings is on.
    pg.exec("SET standard_conforming_strings = on").clear
    conn = Qsql.connect(pg)

    # sync_session! succeeds with zero SQL round trips when on.
    sql_calls = 0
    orig_exec = pg.method(:exec)
    orig_exec_params = pg.method(:exec_params)
    pg.define_singleton_method(:exec) { |*a, &b| sql_calls += 1; orig_exec.call(*a, &b) }
    pg.define_singleton_method(:exec_params) { |*a, &b| sql_calls += 1; orig_exec_params.call(*a, &b) }
    conn.sync_session!
    assert_equal 0, sql_calls

    # Turning it off via set_config causes sync_session! to fail closed with zero SQL round trips.
    orig_exec.call("SELECT set_config('standard_conforming_strings', 'off', false)").clear
    error = assert_raises(Qsql::Error) { conn.sync_session! }
    assert_includes error.message, "standard_conforming_strings"
    assert_equal 0, sql_calls

    # EXPLAIN (GENERIC_PLAN) in DB#catalog also refuses when standard_conforming_strings is off.
    error = assert_raises(Qsql::Error) { conn.catalog("#{Qsql::Schema::EXPLAIN_PREFIX}SELECT $1::int") }
    assert_includes error.message, "standard_conforming_strings"
    assert_equal 0, sql_calls

    # Cold DB#describe, DB#prepare and DB#first_exec (named & unnamed) refuse when standard_conforming_strings is off.
    pg_calls = 0
    %i[enter_pipeline_mode prepare exec_prepared].each do |m|
      orig = pg.method(m)
      pg.define_singleton_method(m) { |*a, &b| pg_calls += 1; orig.call(*a, &b) }
    end
    precompiled = queries { const_set(:ColdCheck, value("SELECT id FROM users WHERE id = :id")) }::ColdCheck
    precompiled.compile!(db)

    error = assert_raises(Qsql::Error) { conn.describe("SELECT 1") }
    assert_includes error.message, "standard_conforming_strings"
    error = assert_raises(Qsql::Error) { precompiled.call(conn, id: 1) }
    assert_includes error.message, "standard_conforming_strings"
    error = assert_raises(Qsql::Error) { precompiled.call(conn.unprepared, id: 1) }
    assert_includes error.message, "standard_conforming_strings"
    error = assert_raises(Qsql::Error) { conn.__send__(:prepare, precompiled) }
    assert_includes error.message, "standard_conforming_strings"
    assert_equal 0, pg_calls
    assert_equal 0, sql_calls

    # Fail closed if parameter_status reports nil (unknown).
    orig_exec.call("SET standard_conforming_strings = on").clear
    pg.define_singleton_method(:parameter_status) { |name| name == "standard_conforming_strings" ? nil : super(name) }
    assert_raises(Qsql::Error) { conn.sync_session! }
    assert_raises(Qsql::Error) { Qsql::DB.new(pg) }
  end

  def test_warm_exec_does_not_check_parameter_status_per_call
    conn = fresh_db
    q = queries { const_set(:Read, value("SELECT id FROM users WHERE id = :id")) }::Read
    assert_equal 1, q.call(conn, id: 1)

    status_checks = 0
    orig_status = conn.pg.method(:parameter_status)
    conn.pg.define_singleton_method(:parameter_status) do |name|
      status_checks += 1
      orig_status.call(name)
    end
    assert_equal 1, q.call(conn, id: 1)
    assert_equal 1, conn.pipeline { |p| p.call(q, id: 1) }.value
    assert_equal 0, status_checks, "warm exec and pipeline paths must not query parameter_status per call"
  end

  def test_cold_pipeline_refuses_standard_conforming_strings_off_before_sending
    skip "requires direct session GUC control" if pooled?
    conn = fresh_db
    q = queries do
      const_set(:Cold, value("SELECT id FROM users WHERE id = :id"))
      const_set(:ColdTwo, value("SELECT id + 0 AS id FROM users WHERE id = :id"))
      const_set(:Warm, value("SELECT id + 1 AS id FROM users WHERE id = :id"))
    end
    q::Cold.compile!(conn)
    q::ColdTwo.compile!(conn)
    assert_equal 2, q::Warm.call(conn, id: 1)

    conn.pg.exec("SELECT set_config('standard_conforming_strings','off',false)").clear

    wire_calls = 0
    %i[enter_pipeline_mode send_prepare send_query_prepared send_query_params pipeline_sync].each do |m|
      orig = conn.pg.method(m)
      conn.pg.define_singleton_method(m) { |*a, &b| wire_calls += 1; orig.call(*a, &b) }
    end

    # Cold prepared statement is rejected before entering pipeline mode.
    error = assert_raises(Qsql::Error) { conn.pipeline { |p| p.call(q::Cold, id: 1) } }
    assert_includes error.message, "standard_conforming_strings"

    # Cold unprepared statement is also rejected before entering pipeline mode.
    error = assert_raises(Qsql::Error) { conn.unprepared.pipeline { |p| p.call(q::Cold, id: 1) } }
    assert_includes error.message, "standard_conforming_strings"

    # Mixed batch containing a warm entry and a cold entry is rejected before sending anything.
    error = assert_raises(Qsql::Error) do
      conn.pipeline do |p|
        p.call(q::Warm, id: 1)
        p.call(q::Cold, id: 1)
      end
    end
    assert_includes error.message, "standard_conforming_strings"

    assert_equal 0, wire_calls, "cold pipeline failure must not enter pipeline mode or send commands"
    assert_equal PG::PQ_PIPELINE_OFF, conn.pg.pipeline_status
    refute conn.pipeline?

    # Re-enabling standard_conforming_strings checks parameter_status at most once per cold batch.
    conn.pg.exec("SELECT set_config('standard_conforming_strings','on',false)").clear
    status_checks = 0
    orig_status = conn.pg.method(:parameter_status)
    conn.pg.define_singleton_method(:parameter_status) do |name|
      status_checks += 1
      orig_status.call(name)
    end
    results = conn.pipeline do |p|
      [p.call(q::Cold, id: 1), p.call(q::ColdTwo, id: 2)]
    end.map(&:value)
    assert_equal [1, 2], results
    assert_equal 1, status_checks, "a batch with multiple cold statements must check parameter_status once"
  end

  def test_warm_pipeline_makes_zero_parameter_status_calls
    conn = fresh_db
    q = queries do
      const_set(:Prepared, value("SELECT id FROM users WHERE id = :id"))
      const_set(:Unprepared, value("SELECT id + 10 AS id FROM users WHERE id = :id"))
    end
    assert_equal 1, conn.pipeline { |p| p.call(q::Prepared, id: 1) }.value
    assert_equal 11, conn.unprepared.pipeline { |p| p.call(q::Unprepared, id: 1) }.value

    status_checks = 0
    orig_status = conn.pg.method(:parameter_status)
    conn.pg.define_singleton_method(:parameter_status) do |name|
      status_checks += 1
      orig_status.call(name)
    end

    prepared_vals = conn.pipeline { |p| [p.call(q::Prepared, id: 1), p.call(q::Prepared, id: 2)] }.map(&:value)
    unprepared_vals = conn.unprepared.pipeline { |p| [p.call(q::Unprepared, id: 1), p.call(q::Unprepared, id: 2)] }.map(&:value)
    assert_equal [1, 2], prepared_vals
    assert_equal [11, 12], unprepared_vals
    assert_equal 0, status_checks, "warm prepared and unprepared pipelines must make zero parameter_status calls"
  end
end
