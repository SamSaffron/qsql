# frozen_string_literal: true

require "minitest/autorun"
require "qsql"
require "qsql/pool"
require "timeout"
require_relative "test_helper" if ENV["QSQL_TEST_PGBOUNCER"]

class PoolTest < Minitest::Test
  # No seeded tables; this file can run independently of test_helper.
  def connect = ENV["DATABASE_URL"] ? PG.connect(ENV["DATABASE_URL"]) : PG.connect

  def pool(size: 1, checkout_timeout: 2, **options, &factory)
    @pool = Qsql::Pool.new(size:, checkout_timeout:, **options, &(factory || method(:connect)))
  end

  def teardown = @pool&.disconnect!

  def test_lazy_checkout_reuses_the_db_with_the_requested_settings
    opens = 0
    p = pool(size: 3, prepare: false, max_prepared: 4) { opens += 1; connect }
    assert_equal 0, opens
    first = p.with do |db|
      refute db.prepare?
      assert_equal 4, db.max_prepared
      db
    end
    assert_same first, p.with { |db| db }
    assert_equal 1, opens
    p.disconnect!
    assert first.pg.finished?
    assert_equal 1, opens
    refute_same first, p.with { |db| db }
  end

  def test_transaction_yields_the_db_and_rolls_back_on_nonlocal_exit
    p = pool
    assert_equal 42, p.transaction { |db| db.pg.exec("SELECT 42") { |result| result.getvalue(0, 0).to_i } }
    catch(:abort) do
      p.transaction do |db|
        db.pg.exec("CREATE TEMP TABLE qsql_pool_rollback (id integer)").clear
        throw :abort
      end
    end
    p.with do |db|
      assert_equal PG::PQTRANS_IDLE, db.pg.transaction_status
      assert_nil db.catalog("SELECT to_regclass('qsql_pool_rollback')").dig(0, 0)
    end
  end

  def test_nested_with_reuses_the_held_connection_so_transactions_compose
    p = pool(size: 1, checkout_timeout: 0.2)
    p.transaction do |outer|
      p.with do |inner|
        assert_same outer, inner
        inner.pg.exec("CREATE TEMP TABLE qsql_pool_nested (id integer)").clear
      end
      assert_equal PG::PQTRANS_INTRANS, outer.pg.transaction_status
    end
    other = Thread.new { p.with { |db| db } }.value # the held connection was returned
    assert_kind_of Qsql::DB, other
  end

  def test_checkout_times_out_without_opening_an_extra_connection
    opens = 0
    p = pool(checkout_timeout: 0.03) { opens += 1; connect }
    p.with do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      other = Thread.new { p.with { flunk "pool was full" } } # nested calls on this thread would reuse it
      error = assert_raises(Qsql::Pool::CheckoutTimeout) { other.value }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.02
      assert_match(/size 1/, error.message)
    end
    p.with { assert_equal 1, opens }
  end

  def test_block_errors_propagate_without_retry_and_return_the_connection
    p = pool
    attempts = 0
    first = nil
    error = assert_raises(StopIteration) do
      p.with do |db|
        first = db
        attempts += 1
        raise StopIteration, "from the borrower"
      end
    end
    assert_equal "from the borrower", error.message
    assert_equal 1, attempts
    assert_same first, p.with { |db| db }
  end

  def test_failed_factory_does_not_lose_its_slot
    opens = 0
    p = pool do
      opens += 1
      raise PG::ConnectionBad, "connect failed" if opens == 1
      connect
    end
    assert_raises(PG::ConnectionBad) { p.with { flunk "unexpected checkout" } }
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    assert_equal 2, opens
  end

  def test_broken_connection_is_replaced_with_empty_prepared_state_without_retrying_block
    p = pool
    owner = Module.new
    query = owner.const_set(:Value, Qsql::Query.new(owner, :value, "SELECT 1 AS value", caller_locations.first))
    first = p.with do |db|
      assert_equal 1, query.call(db)
      refute_empty db.prepared
      db
    end

    if first.pooler
      # Simulate an uncoordinated client reset: PgBouncer treats the next unknown Bind as fatal.
      first.pg.exec("DEALLOCATE ALL").clear
    else
      killer = connect
      killer.exec_params("SELECT pg_terminate_backend($1)", [first.pg.backend_pid]).clear
    end
    attempts = 0
    assert_raises(PG::Error) do
      p.with do |db|
        attempts += 1
        query.call(db)
      end
    end
    assert_equal 1, attempts
    assert first.pg.finished?
    p.with do |db|
      refute_same first, db
      assert_empty db.prepared
      assert_equal 1, query.call(db)
    end
  ensure
    killer&.finish
  end

  def test_libpq_reset_of_a_leased_driver_invalidates_cache_on_next_checkout
    p = pool
    owner = Module.new
    query = owner.const_set(:Value, Qsql::Query.new(owner, :value, "SELECT 1 AS value", caller_locations.first))
    original = p.with do |db|
      assert_equal 1, query.call(db)
      refute_empty db.prepared
      db.pg.reset
      db
    end
    p.transaction do |db|
      assert_same original, db
      assert_empty db.prepared
      assert_equal 1, query.call(db)
    end
  end

  def test_concurrent_borrowers_get_distinct_connections_and_a_waiter_reuses_one
    p = pool(size: 2)
    waiting = Queue.new
    borrower = second_pid = nil
    held, release = Queue.new, Queue.new
    p.with do |first|
      holder = Thread.new { p.with { |second| held << second; release.pop } }
      second = held.pop(timeout: 2)
      refute_equal first.pg.backend_pid, second.pg.backend_pid
      borrower = Thread.new do
        waiting << true
        p.with { |db| db.pg.backend_pid }
      end
      assert waiting.pop(timeout: 2)
      Timeout.timeout(2) { Thread.pass until borrower.stop? }
      refute_nil borrower.status
      second_pid = second.pg.backend_pid
      release << true
      holder.join
      assert_equal second_pid, borrower.value
    end
  ensure
    borrower&.kill&.join
  end

  def test_disconnect_retires_active_borrowers_and_wakes_waiters
    p = pool
    waiting = Queue.new
    waiter = nil
    first = p.with do |active|
      waiter = Thread.new do
        waiting << true
        p.with { |db| db }
      end
      assert waiting.pop(timeout: 2)
      Timeout.timeout(2) { Thread.pass until waiter.stop? }
      p.disconnect!
      fresh = waiter.value
      refute_equal active.pg.backend_pid, fresh.pg.backend_pid
      assert_equal [["1"]], active.catalog("SELECT 1")
      assert_same active, p.with { |db| db } # still this block's connection
      @fresh = fresh
      active
    end
    assert first.pg.finished?
    assert_same @fresh, p.with { |db| db }
  ensure
    waiter&.kill&.join
  end

  def test_disconnect_during_creation_does_not_yield_the_retired_connection
    started = Queue.new
    unblock = Queue.new
    opens = 0
    p = pool do
      opens += 1
      pg = connect
      if opens == 1
        started << pg
        unblock.pop
      end
      pg
    end
    borrower = Thread.new { p.with { |db| db } }
    old = started.pop(timeout: 2)
    refute_nil old
    p.disconnect!
    current = p.with { |db| db }
    unblock << true
    assert_same current, borrower.value
    assert old.finished?
    assert_equal 2, opens
  ensure
    unblock << true
    borrower&.join(2) || borrower&.kill&.join
  end

  # Enough of the scheduler API to prove Queue parked the contending fiber, not its thread.
  class Scheduler
    attr_reader :timeout, :ready

    def fiber(&block) = Fiber.new(blocking: false, &block).tap(&:resume)

    def block(_blocker, timeout)
      @timeout = timeout
      Fiber.yield
    end

    def unblock(_blocker, fiber) = @ready = fiber
    def io_wait(*) = raise("unexpected IO wait")
    def kernel_sleep(*) = raise("unexpected thread sleep")
  end

  def test_fiber_waiting_for_checkout_does_not_block_its_owner
    p = pool
    first = p.with { |db| db }
    scheduler = Scheduler.new
    Fiber.set_scheduler(scheduler)
    owner = Fiber.schedule { p.with { Fiber.yield } }
    result = nil
    waiter = Fiber.schedule { p.with { |db| result = db } }
    assert waiter.alive?
    assert_operator scheduler.timeout, :>, 0
    assert_nil result
    owner.resume
    assert_same waiter, scheduler.ready
    waiter.resume
    assert_same first, result
  ensure
    Fiber.set_scheduler(nil)
  end

  def test_child_disconnect_and_gc_leave_parent_idle_and_borrowed_backends_untouched
    skip "fork unavailable" unless Process.respond_to?(:fork)
    p = pool(size: 2)
    p.with do |active|
      idle = p.with { |db| db }
      parent_pids = [active.pg.backend_pid, idle.pg.backend_pid]
      active.pg.exec("BEGIN").clear if active.pooler
      active.pg.exec("CREATE TEMP TABLE qsql_pool_fork (id integer)").clear
      IO.pipe do |reader, writer|
        pid = Process.fork do
          reader.close
          detached = active.pg.finished? && idle.pg.finished?
          p.disconnect!
          child_pid = p.with { |db| db.pg.backend_pid }
          p.disconnect!
          GC.start
          writer.write(Marshal.dump([detached, child_pid]))
          exit! 0
        end
        writer.close
        data = Timeout.timeout(5) { reader.read }
        assert Process.wait2(pid).last.success?
        detached, child_pid = Marshal.load(data)
        assert detached
        refute_includes parent_pids, child_pid
      end
      assert_equal [["0"]], active.catalog("SELECT count(*) FROM qsql_pool_fork")
      if active.pooler
        assert_equal parent_pids.last, p.with { |db| db.catalog("SELECT 1"); db.pg.backend_pid }
        active.pg.exec("ROLLBACK").clear
      else
        assert_equal [[parent_pids.last.to_s]], p.with { |db| db.catalog("SELECT pg_backend_pid()") }
      end
    end
  end

  def test_fork_refuses_to_inherit_a_connection_still_owned_by_the_factory
    skip "fork unavailable" unless Process.respond_to?(:fork)
    connected = Queue.new
    release = Queue.new
    p = pool do
      pg = connect
      connected << true
      release.pop
      pg
    end
    borrower = Thread.new { p.with { |db| db.catalog("SELECT 1") } }
    assert connected.pop(timeout: 2)
    child = nil
    error = assert_raises(Qsql::Error) { child = Process.fork { exit! 0 } }
    assert_match(/cannot fork.*factory/, error.message)
    release << true
    assert_equal [["1"]], borrower.value
  ensure
    release << true if release
    borrower&.join(2) || borrower&.kill&.join
    Process.wait(child) if child
  end

  def test_child_that_never_uses_pool_cannot_close_the_parent_backend_by_gc
    skip "fork unavailable" unless Process.respond_to?(:fork)
    p = pool
    parent = p.with { |db| db }
    backend = parent.pg.backend_pid
    pid = Process.fork do
      p = @pool = nil
      GC.start
      exit! 0
    end
    assert Process.wait2(pid).last.success?
    if parent.pooler
      assert_equal backend, p.with { |db| db.catalog("SELECT 1"); db.pg.backend_pid }
    else
      assert_equal [[backend.to_s]], p.with { |db| db.catalog("SELECT pg_backend_pid()") }
    end
  end

  def test_concurrent_connects_and_disconnects_keep_connection_tracking_consistent
    p = pool(size: 4, checkout_timeout: 2)
    threads = 8.times.map do |i|
      Thread.new do
        5.times do |j|
          p.with { |db| assert_equal [["1"]], db.catalog("SELECT 1") }
          p.disconnect! if (i + j) % 4 == 0
        end
      end
    end
    threads.each(&:join)
    p.disconnect!
    assert_empty p.instance_variable_get(:@connections)
  end
end
