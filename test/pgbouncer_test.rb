# frozen_string_literal: true

require_relative "test_helper"
require "timeout"

class PgBouncerTest < QsqlTest
  def setup
    skip "set QSQL_TEST_PGBOUNCER=1 to run the PgBouncer integration tests" unless pooled?
    @clients = []
  end

  def teardown
    @clients&.each { |pg| pg.finish unless pg.finished? }
  end

  def client(**options)
    pg = TestPgBouncer.connect
    @clients << pg
    Qsql.connect(pg, **options)
  end

  def scalar(sql)
    queries { const_set(:Scalar, value(sql)) }::Scalar
  end

  def test_detects_startup_parameters_and_supports_explicit_override
    info = db.pooler
    assert_equal TestPgBouncer::VERSION, info.version
    assert_equal "transaction", info.pool_mode
    assert_equal TestPgBouncer::SERVER_CACHE, info.max_prepared_statements
    pg = TestPgBouncer.connect
    @clients << pg
    pg.define_singleton_method(:parameter_status) { |name| super(name) unless name.start_with?("pgbouncer.") }
    forced = Qsql.connect(pg, pooler: :pgbouncer)
    assert forced.tracked_prepares?
    assert_nil forced.pooler.version
    assert_equal 1, scalar("SELECT 1 AS n").call(forced)
    assert_raises(ArgumentError) { Qsql.connect(pg, pooler: :direct) }
  end

  def test_session_resets_clear_only_the_issuing_frontend_even_from_unnamed_view
    a, b = client, client
    q = scalar("SELECT :n::int AS n")
    a_pid = a.pg.backend_pid
    assert_equal 1, q.call(b, n: 1)
    [:deallocate_all, :discard_all].each do |reset|
      assert_equal 2, q.call(a, n: 2)
      assert_equal [q.pg_name], a.prepared
      a.unprepared.reset_session!(reset)
      assert_empty a.prepared
      assert_equal a_pid, a.pg.backend_pid
      assert_equal [q.pg_name], b.prepared
      assert_equal 3, q.call(b, n: 3)
      assert_equal 4, q.call(a, n: 4)
    end
  end

  def test_older_driver_has_actionable_error_before_any_named_execution
    pg = TestPgBouncer.connect
    @clients << pg
    pg.define_singleton_method(:respond_to?) { |name, *args| name != :close_prepared && super(name, *args) }
    assert_match(/upgrade pg or use prepare: false/, assert_raises(Qsql::Error) { Qsql.connect(pg) }.message)
    assert_equal 1, scalar("SELECT 1 AS n").call(Qsql.connect(pg, prepare: false))
  end

  def test_eviction_forgets_only_acknowledged_close
    connection = client(max_prepared: 1)
    a, b = [1, 2].map { |n| scalar("SELECT #{n} AS n") }
    assert_equal 1, a.call(connection)
    connection.pg.define_singleton_method(:close_prepared) do |*args|
      raise PG::Error, "test Close failure" unless @allow_close
      super(*args)
    end
    assert_raises(PG::Error) { b.call(connection) }
    assert_equal [a.pg_name], connection.prepared
    assert_equal 1, a.call(connection)
    connection.pg.instance_variable_set(:@allow_close, true)
    assert_equal 2, b.call(connection)
    assert_equal [b.pg_name], connection.prepared
    assert_equal 1, a.call(connection) # client alias was really closed, not just forgotten
  end

  def test_a_failed_reset_retires_the_frontend
    connection = client
    q = scalar("SELECT 1 AS n")
    assert_equal 1, q.call(connection)
    connection.pg.define_singleton_method(:exec) do |sql, *args|
      raise PG::Error, "test reset failure" if sql == "DISCARD ALL"
      super(sql, *args)
    end
    assert_equal "test reset failure", assert_raises(PG::Error) { connection.reset_session! }.message
    assert connection.pg.finished?
    assert_empty connection.prepared
  end

  def test_first_use_parse_failure_and_skipped_parse_leave_the_frontend_usable
    connection = client
    broken = scalar("SELECT n FROM pg_temp.qsql_parse_fixture")
    later = scalar("SELECT 7 AS n")
    connection.transaction do |tx|
      tx.pg.exec("CREATE TEMP TABLE qsql_parse_fixture (n int) ON COMMIT DROP").clear
      broken.compile!(tx)
    end
    futures = []
    connection.pg.exec("BEGIN").clear
    error = assert_raises(Qsql::PipelineError) do
      connection.pipeline do |p|
        futures << p.call(broken)
        futures << p.call(later)
      end
    end
    assert_instance_of PG::UndefinedTable, error.cause
    assert_same error, assert_raises(Qsql::PipelineError) { futures[0].value }
    assert_raises(Qsql::PipelineSkipped) { futures[1].value }
    assert_equal PG::PQTRANS_INERROR, connection.pg.transaction_status
    assert_empty connection.prepared
    connection.pg.exec("ROLLBACK").clear
    assert_equal 7, later.call(connection)
    connection.transaction do |tx|
      tx.pg.exec("CREATE TEMP TABLE qsql_parse_fixture (n int) ON COMMIT DROP; INSERT INTO qsql_parse_fixture VALUES (42)").clear
      assert_equal 42, broken.call(tx)
    end
  end

  def test_reconciliation_failure_retires_connection_without_masking_batch_error
    connection = client
    divide, later = [scalar("SELECT 8 / :n::int AS n"), scalar("SELECT 7 AS n")]
    connection.pg.define_singleton_method(:close_prepared) { |*| raise PG::Error, "test Close failure" }
    skipped = nil
    error = assert_raises(Qsql::PipelineError) do
      connection.transaction do |tx|
        tx.pipeline do |p|
          p.call(divide, n: 0)
          skipped = p.call(later)
        end
      end
    end
    assert_instance_of PG::DivisionByZero, error.cause
    assert_raises(Qsql::PipelineSkipped) { skipped.value }
    assert connection.pg.finished?
    assert_empty connection.prepared
  end

  def test_uncertain_sync_failure_retires_the_frontend_and_does_not_resend
    connection = client
    q = scalar("SELECT 7 AS n").compile!(connection)
    syncs = 0
    connection.pg.define_singleton_method(:pipeline_sync) do
      syncs += 1
      super()
      raise PG::ConnectionBad, "test loss after sending Sync"
    end
    future = nil
    error = assert_raises(Qsql::PipelineError) { connection.pipeline { |p| future = p.call(q) } }
    assert_instance_of PG::ConnectionBad, error.cause
    assert_same error, assert_raises(Qsql::PipelineError) { future.value }
    assert_equal 1, syncs
    assert connection.pg.finished?
    assert_empty connection.prepared
  end

  def test_physical_26000_does_not_forget_frontend_alias_or_replay
    connection, blocker = client, client
    # Keep one backend occupied so the errored Bind hits the other one, even at idle.
    blocker.pg.exec("BEGIN").clear
    query = scalar("SELECT 55 AS n")
    [:exec, :pipeline].each do |mode|
      connection.pg.exec("BEGIN").clear
      assert_equal 55, query.call(connection)
      name = connection.catalog("SELECT name FROM pg_prepared_statements WHERE statement = $1", [query.sql]).dig(0, 0)
      assert_match(/\APGBOUNCER_/, name)
      connection.pg.exec("DEALLOCATE #{connection.pg.quote_ident(name)}").clear
      connection.pg.exec("COMMIT").clear
      if mode == :exec
        assert_raises(PG::InvalidSqlStatementName) { query.call(connection) }
      else
        error = assert_raises(Qsql::PipelineError) { connection.pipeline { |p| p.call(query) } }
        assert_instance_of PG::InvalidSqlStatementName, error.cause
      end
      assert_equal [query.pg_name], connection.prepared
      assert_equal PG::PQTRANS_IDLE, connection.pg.transaction_status
      TestPgBouncer.admin { |admin| admin.exec("RECONNECT qsql_test").clear }
      assert_equal 55, query.call(connection) # same alias survives physical backend recycling
    end
  ensure
    blocker&.pg&.exec("ROLLBACK")&.clear
  end

  def test_backends_are_shared_and_both_lrus_survive_churn
    statements = 8.times.map do |i|
      queries { const_set(:Lookup, tuples("SELECT pg_backend_pid() AS pid, :token::int + #{i} AS n")) }::Lookup.compile!(db)
    end
    clients = Array.new(8) { client(max_prepared: 6) }
    ready, start = Queue.new, Queue.new
    workers = clients.each_with_index.map do |connection, id|
      Thread.new do
        ready << true
        start.pop
        pids = Hash.new(0)
        30.times do |round|
          token = id * 1000 + round
          indexes = 4.times.map { |i| (id + round + i * 3) % statements.size }
          connection.transaction do |tx|
            futures = tx.pipeline { |p| indexes.map { |i| p.call(statements[i], token:) } }
            rows = futures.map { |future| future.value.fetch(0) }
            pid = rows.first.first
            raise "wrong results or backend changed mid-pipeline" unless rows == indexes.map { |i| [pid, token + i] }
            raise "backend changed mid-transaction" unless tx.catalog("SELECT pg_backend_pid()") == [[pid.to_s]]
            physical_names = tx.catalog("SELECT name FROM pg_prepared_statements WHERE NOT from_sql").flatten
            unless physical_names.size == TestPgBouncer::SERVER_CACHE && physical_names.all? { |name| name.start_with?("PGBOUNCER_") }
              raise "unexpected physical LRU: #{physical_names.inspect}"
            end
            raise "client LRU overflow" if tx.prepared.size > tx.max_prepared
            pids[pid] += rows.size
          end
        end
        pids
      end
    end
    clients.size.times { ready.pop }
    clients.size.times { start << true }
    observations = workers.map(&:value)
    assert_equal 8 * 30 * 4, observations.sum { |pids| pids.values.sum }
    assert_equal TestPgBouncer::POOL_SIZE, observations.flat_map(&:keys).uniq.size
    assert_operator observations.count { |pids| pids.size > 1 }, :>, 0
  ensure
    workers&.each { |worker| worker.join(6) || worker.kill.join }
  end

  def test_pinned_frontend_can_compile_even_when_same_cold_statement_waits_for_a_backend
    a, b, waiting = Array.new(3) { client }
    a.pg.exec("BEGIN").clear
    b.pg.exec("BEGIN").clear
    refute_equal a.catalog("SELECT pg_backend_pid()"), b.catalog("SELECT pg_backend_pid()")
    installs = 0
    q = queries do
      const_set(:Cold, one("SELECT id FROM users WHERE id = :id").row { installs += 1 })
      const_set(:Other, value("SELECT 32 AS n"))
    end
    waiter = Thread.new { q::Cold.call(waiting, id: 1).id }
    TestPgBouncer.admin do |admin|
      Timeout.timeout(2) do
        loop do
          row = admin.exec("SHOW POOLS") { |result| result.find { |r| r["database"] == "qsql_test" } }
          break if row && row.fetch("cl_waiting").to_i == 1
          sleep 0.005
        end
      end
    end
    pinned = Thread.new { [q::Other.call(a), q::Cold.call(a, id: 2).id] }
    assert pinned.join(2), "cold compilation waited for a frontend that was itself waiting for a backend"
    assert_equal [32, 2], pinned.value
    b.pg.exec("ROLLBACK").clear
    assert_equal 1, waiter.value
    assert_equal 1, installs
  ensure
    b.pg.exec("ROLLBACK").clear if b && b.pg.transaction_status != PG::PQTRANS_IDLE
    [waiter, pinned].compact.each { |worker| worker.join(6) || worker.kill.join }
  end
end
