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

  def test_retires_connection_when_session_parameters_drift_during_lease
    p = pool(size: 1, checkout_timeout: 0.5)
    original_search_path = p.with { |db| db.pg.parameter_status("search_path") }

    # search_path drift via set_config (PG 18+ reports search_path via parameter_status)
    if original_search_path
      drifted_path = original_search_path == "pg_catalog" ? "public" : "pg_catalog"
      first = p.with do |db|
        db.pg.exec_params("SELECT set_config('search_path', $1, false)", [drifted_path]).clear
        assert_equal drifted_path, db.pg.parameter_status("search_path")
        db
      end
      assert first.pg.finished?, "connection with drifted search_path must retire on checkin"
      p.with do |second|
        refute_same first, second
        assert_equal original_search_path, second.pg.parameter_status("search_path")
      end
    end

    # standard_conforming_strings drift via set_config
    scs_drifted = p.with do |db|
      db.pg.exec("SELECT set_config('standard_conforming_strings', 'off', false)").clear
      db
    end
    assert scs_drifted.pg.finished?, "connection with standard_conforming_strings=off must retire on checkin"
    p.with do |fresh|
      refute_same scs_drifted, fresh
      assert_equal "on", fresh.pg.parameter_status("standard_conforming_strings")
    end

    # default_transaction_read_only drift
    ro_drifted = p.with do |db|
      db.pg.exec("SELECT set_config('default_transaction_read_only', 'on', false)").clear
      db
    end
    assert ro_drifted.pg.finished?, "connection with drifted default_transaction_read_only must retire on checkin"
    p.with do |fresh|
      refute_same ro_drifted, fresh
      assert_equal "off", fresh.pg.parameter_status("default_transaction_read_only")
    end

    # client_encoding drift
    original_encoding = p.with { |db| db.pg.parameter_status("client_encoding") }
    alt_encoding = original_encoding == "LATIN1" ? "UTF8" : "LATIN1"
    enc_drifted = p.with do |db|
      db.pg.exec("SET client_encoding = '#{alt_encoding}'").clear
      db
    end
    assert enc_drifted.pg.finished?, "connection with drifted client_encoding must retire on checkin"
    p.with do |fresh|
      refute_same enc_drifted, fresh
      assert_equal original_encoding, fresh.pg.parameter_status("client_encoding")
    end

    # TimeZone drift
    original_tz = p.with { |db| db.pg.parameter_status("TimeZone") }
    alt_tz = original_tz == "UTC" ? "America/New_York" : "UTC"
    tz_drifted = p.with do |db|
      db.pg.exec("SET TimeZone = '#{alt_tz}'").clear
      db
    end
    assert tz_drifted.pg.finished?, "connection with drifted TimeZone must retire on checkin"
    p.with do |fresh|
      refute_same tz_drifted, fresh
      assert_equal original_tz, fresh.pg.parameter_status("TimeZone")
    end

    # DateStyle drift (changes how text date binds parse)
    original_ds = p.with { |db| db.pg.parameter_status("DateStyle") }
    alt_ds = original_ds.include?("DMY") ? "ISO, MDY" : "ISO, DMY"
    ds_drifted = p.with do |db|
      db.pg.exec("SET DateStyle = '#{alt_ds}'").clear
      db
    end
    assert ds_drifted.pg.finished?, "connection with drifted DateStyle must retire on checkin"
    p.with do |fresh|
      refute_same ds_drifted, fresh
      assert_equal original_ds, fresh.pg.parameter_status("DateStyle")
    end

    # IntervalStyle drift
    original_is = p.with { |db| db.pg.parameter_status("IntervalStyle") }
    alt_is = original_is == "iso_8601" ? "sql_standard" : "iso_8601"
    is_drifted = p.with do |db|
      db.pg.exec("SET IntervalStyle = '#{alt_is}'").clear
      db
    end
    assert is_drifted.pg.finished?, "connection with drifted IntervalStyle must retire on checkin"
    p.with do |fresh|
      refute_same is_drifted, fresh
      assert_equal original_is, fresh.pg.parameter_status("IntervalStyle")
    end

    # session_authorization / is_superuser drift (direct superuser sessions only)
    can_test_roles = p.with { |db| !db.pooler && db.pg.parameter_status("is_superuser") == "on" }
    if can_test_roles
      role = "qsql_pool_drift_#{Process.pid}_#{object_id}"
      admin = connect
      begin
        admin.exec("CREATE ROLE #{role} NOSUPERUSER").clear
        role_drifted = p.with do |db|
          db.pg.exec("SET ROLE #{role}").clear
          assert_equal "off", db.pg.parameter_status("is_superuser")
          db
        end
        assert role_drifted.pg.finished?, "connection with drifted is_superuser must retire on checkin"
        p.with do |fresh|
          refute_same role_drifted, fresh
          assert_equal "on", fresh.pg.parameter_status("is_superuser")
        end

        auth_drifted = p.with do |db|
          db.pg.exec("SET SESSION AUTHORIZATION #{role}").clear
          assert_equal role, db.pg.parameter_status("session_authorization")
          db
        end
        assert auth_drifted.pg.finished?, "connection with drifted session_authorization must retire on checkin"
        p.with do |fresh|
          refute_same auth_drifted, fresh
          refute_equal role, fresh.pg.parameter_status("session_authorization")
        end
      ensure
        p.disconnect!
        admin&.exec("DROP ROLE IF EXISTS #{role}")&.clear
        admin&.finish
      end
    end
  end

  def test_set_local_inside_transaction_does_not_retire_connection
    p = pool(size: 1, checkout_timeout: 0.5)
    first = p.transaction do |db|
      db.pg.exec("SELECT set_config('search_path', 'pg_catalog', true)").clear
      db.pg.exec("SELECT set_config('TimeZone', 'Pacific/Auckland', true)").clear
      db.pg.exec("SELECT set_config('DateStyle', 'SQL, DMY', true)").clear
      db.pg.exec("SELECT set_config('IntervalStyle', 'sql_standard', true)").clear
      db
    end
    refute first.pg.finished?
    assert_same first, p.with { |db| db }
  end

  def test_warm_pool_checkout_skips_parameter_status_already_checked_at_checkin
    p = pool(size: 1, checkout_timeout: 0.5)
    first = p.with { |db| db }

    status_calls = []
    orig_status = first.pg.method(:parameter_status)
    first.pg.define_singleton_method(:parameter_status) do |name|
      status_calls << name
      orig_status.call(name)
    end

    at_yield = nil
    p.with do |db|
      assert_same first, db
      at_yield = status_calls.dup
    end
    assert_empty at_yield, "warm pool checkout must not re-query parameter_status before yielding"
    assert_equal %w[
      standard_conforming_strings search_path session_authorization is_superuser
      default_transaction_read_only client_encoding TimeZone DateStyle IntervalStyle
    ], status_calls
  end

  def test_sync_session_error_on_checkout_retires_connection_without_leaking_slot
    p = pool(size: 1, checkout_timeout: 0.2)
    first = p.with { |db| db }
    first.define_singleton_method(:sync_pooled_session!) { raise Qsql::Error, "simulated session failure" }

    error = assert_raises(Qsql::Error) { p.with { flunk "must not yield after sync_pooled_session! fails" } }
    assert_equal "simulated session failure", error.message
    assert first.pg.finished?, "connection must be retired when sync_pooled_session! raises"
    assert_empty p.instance_variable_get(:@connections)

    p.with do |second|
      refute_same first, second
      assert_equal [["1"]], second.catalog("SELECT 1")
    end
  end

  def test_slot_is_released_when_usable_session_intact_or_retire_db_raises
    # 1. usable? raises at checkin -> retires connection and releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    leaked = nil
    error = assert_raises(RuntimeError) do
      p.with do |db|
        leaked = db
        db.pg.define_singleton_method(:status) { raise "usable boom at checkin" }
      end
    end
    assert_equal "usable boom at checkin", error.message
    assert leaked.pg.finished?
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    p.disconnect!

    # 2. session_intact? raises at checkin -> retires connection and releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    leaked = nil
    error = assert_raises(RuntimeError) do
      p.with do |db|
        leaked = db
        db.pg.define_singleton_method(:parameter_status) { |_name| raise "snapshot boom at checkin" }
      end
    end
    assert_equal "snapshot boom at checkin", error.message
    assert leaked.pg.finished?
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    p.disconnect!

    # 3. retire_db raises at checkin (e.g. after session drift) -> still releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    leaked = nil
    error = assert_raises(RuntimeError) do
      p.with do |db|
        leaked = db
        alt_is = db.pg.parameter_status("IntervalStyle") == "iso_8601" ? "sql_standard" : "iso_8601"
        db.pg.exec("SET IntervalStyle = '#{alt_is}'").clear
        db.define_singleton_method(:retire!) { raise "retire boom at checkin" }
      end
    end
    assert_equal "retire boom at checkin", error.message
    assert leaked.pg.finished?, "retire_db ensure must still close pg"
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    p.disconnect!

    # 4. usable? raises at checkout -> retires connection and releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    first = p.with { |db| db }
    first.pg.define_singleton_method(:status) { raise "usable boom at checkout" }
    error = assert_raises(RuntimeError) { p.with { flunk "must not yield" } }
    assert_equal "usable boom at checkout", error.message
    assert first.pg.finished?
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    p.disconnect!

    # 5. retire_db raises at checkout when !usable? -> still releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    first = p.with { |db| db }
    first.pg.finish
    first.define_singleton_method(:retire!) { raise "retire boom on unusable checkout" }
    error = assert_raises(RuntimeError) { p.with { flunk "must not yield" } }
    assert_equal "retire boom on unusable checkout", error.message
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    p.disconnect!

    # 6. retire_db raises at checkout when sync_pooled_session! raises -> still releases slot.
    p = pool(size: 1, checkout_timeout: 0.2)
    first = p.with { |db| db }
    first.define_singleton_method(:sync_pooled_session!) { raise Qsql::Error, "sync boom" }
    first.define_singleton_method(:retire!) { raise "retire boom on sync checkout" }
    error = assert_raises(RuntimeError) { p.with { flunk "must not yield" } }
    assert_equal "retire boom on sync checkout", error.message
    assert first.pg.finished?
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
  end

  def test_factory_connection_with_standard_conforming_strings_off_retires_without_leaking_slot
    opens = 0
    bad_pg = nil
    p = pool(size: 1, checkout_timeout: 0.2) do
      opens += 1
      pg = connect
      if opens == 1
        pg.exec("SET standard_conforming_strings = off").clear
        bad_pg = pg
      end
      pg
    end

    assert_raises(Qsql::Error) { p.with { flunk "must refuse standard_conforming_strings=off" } }
    assert bad_pg.finished?, "rejected connection must be closed"
    assert_empty p.instance_variable_get(:@connections)
    assert_equal [["1"]], p.with { |db| db.catalog("SELECT 1") }
    assert_equal 2, opens
  end
end
