# frozen_string_literal: true

module Qsql
  # Owns the connections returned by the factory. Use a DB only inside its checkout block.
  class Pool
    class CheckoutTimeout < Error; end

    Generation = Data.define(:slots, :idle)
    Entry = Data.define(:db, :snapshot)
    # Detach even if the child never checks out a connection: pg's GC calls PQfinish, too.
    module ForkHook
      LOCK = Mutex.new
      @pools = ObjectSpace::WeakMap.new
      @opening = {}

      def self.register(pool)
        LOCK.synchronize do
          unless @installed
            Process.singleton_class.prepend(self)
            @installed = true
          end
          @pools[pool] = true
        end
      end

      def self.open_connection
        ticket = Object.new
        LOCK.synchronize { @opening[ticket] = true }
        yield
      ensure
        LOCK.synchronize { @opening.delete(ticket) }
      end

      def self.fork
        sink = nil
        pid, pools = LOCK.synchronize do
          # The factory may have opened a socket we can't yet detach. Don't wait: that
          # factory could be suspended on this very thread's fiber scheduler.
          unless @opening.empty?
            raise Error, "cannot fork while a Qsql::Pool connection factory or wrapper is running; retry after checkout"
          end
          pools = @pools.keys # Keep the inherited pools alive through child cleanup.
          # Open before forking, so e.g. a descriptor limit fails in the parent, not mid-detach.
          sink = File.open(File::NULL, "r+") unless pools.empty?
          [yield, pools]
        end
        pools.each { |pool| pool.send(:after_fork, sink) } if pid == 0
        pid
      ensure
        sink&.close
      end

      def _fork = ForkHook.fork { super }
    end

    # Reported by libpq with no round trip. Any drift across a lease retires the connection
    # instead of leaking session state (e.g. from SELECT set_config(...)) to the next borrower.
    SESSION_PARAMS = %w[
      standard_conforming_strings
      search_path
      session_authorization
      is_superuser
      default_transaction_read_only
      client_encoding
      TimeZone
      DateStyle
      IntervalStyle
    ].freeze
    private_constant :Generation, :Entry, :ForkHook, :SESSION_PARAMS

    # checkout_timeout is in seconds and limits waiting for a slot, not connecting or running SQL.
    # The factory must return a fresh PG::Connection owned exclusively by the pool, and clean
    # up any socket it opened if it raises. Forking while any pool connection is opening raises Error.
    def initialize(size:, checkout_timeout:, prepare: true, max_prepared: DB::MAX_PREPARED, pooler: :auto, &factory)
      Integer === size && size.positive? or raise ArgumentError, "size must be a positive Integer"
      timeout = Float(checkout_timeout, exception: false)
      timeout && timeout.finite? && timeout >= 0 or raise ArgumentError, "checkout_timeout must be finite and nonnegative"
      Integer === max_prepared && max_prepared.positive? or raise ArgumentError, "max_prepared must be a positive Integer"
      factory or raise ArgumentError, "give Qsql::Pool a block that opens a PG::Connection"

      @size, @checkout_timeout = size, timeout
      @factory = factory
      @options = { prepare:, max_prepared:, pooler: }.freeze
      @connections = {} # Includes checked-out, connecting (wrapping), and retiring connections.
      @lock = Mutex.new
      @generation = new_generation
      @held_key = :"qsql_pool_#{object_id}" # Thread#[] is fiber-local
      ForkHook.register(self) if Process.respond_to?(:_fork)
    end

    # Nested calls on the same thread or fiber get the connection already checked out, as with
    # a Rails lease, so a transaction opened outside also covers the queries inside.
    def with
      if (held = Thread.current[@held_key])
        raise PG::ConnectionBad, "qsql connection was lost; leave the pool lease before retrying" if held.pg.finished?
        return yield held
      end
      checkout { |db| hold(db) { yield db } }
    end

    private def checkout
      pid = Process.pid
      deadline = now + @checkout_timeout
      while true
        generation = @generation
        slot = entry = nil
        begin
          slot = generation.slots.pop(timeout: [deadline - now, 0].max)
          if slot
            entry = @lock.synchronize { generation.idle.pop if generation.equal?(@generation) }
            if generation.equal?(@generation)
              if entry
                # Session drift (including standard_conforming_strings) is checked at checkin.
                bad = nil
                begin
                  if usable?(entry.db.pg)
                    entry.db.sync_pooled_session!
                  else
                    bad = entry
                    entry = nil
                  end
                rescue Exception
                  bad = entry
                  entry = nil
                  raise
                ensure
                  retire_db(bad.db) if bad
                end
              end
              entry ||= connect
              return yield entry.db if generation.equal?(@generation) # A connect in progress may have been retired.
            end
          end
        ensure
          checkin(generation, entry) if slot && pid == Process.pid
        end
        break if generation.equal?(@generation) || now >= deadline
      end
      raise CheckoutTimeout, "waited #{@checkout_timeout}s for a connection from a pool of size #{@size}"
    end

    def transaction
      with { |db| db.transaction { yield db } }
    end

    # Close idle connections now. Current borrowers finish normally and close on return;
    # new checkouts use a fresh generation (so live connections can temporarily exceed size).
    def disconnect!
      retire_generation!
    end

    private

    # Permanently retire a discarded pool so any in-flight checkout closes on return
    # instead of leaving idle connections in an unreachable pool.
    def retire!
      retire_generation!(permanent: true)
    end

    def retire_generation!(permanent: false)
      replacement = new_generation
      retired = @lock.synchronize do
        @retired = true if permanent
        generation, @generation = @generation, replacement
        generation
      end
      retired.slots.close
      while (entry = retired.idle.pop)
        retire_db(entry.db)
      end
      nil
    end

    def hold(db)
      Thread.current[@held_key] = db
      yield
    ensure
      Thread.current[@held_key] = nil
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Separate permits from idle connections: reuse a connection before spending a permit on one.
    def new_generation
      slots = Queue.new
      @size.times { slots << true }
      Generation.new(slots, [])
    end

    def connect
      pg = entry = nil
      ForkHook.open_connection do
        begin
          raw = @factory.call
          PG::Connection === raw or raise ArgumentError, "the pool's factory must return a PG::Connection"
          pg = raw
          @lock.synchronize { @connections[pg] = true }
          usable?(pg) or raise PG::ConnectionBad, "the pool's factory returned a connection that isn't ready"
          db = Qsql.connect(pg, **@options)
          entry = Entry.new(db, session_snapshot(pg))
        ensure
          close(pg) if pg && !entry
        end
      end
    end

    # No network ping. A failure that libpq hasn't detected surfaces to the caller once;
    # we never replay the block. Don't hand unfinished transactions or protocol work to another user.
    def usable?(pg)
      !pg.finished? && pg.status == PG::CONNECTION_OK && pg.transaction_status == PG::PQTRANS_IDLE &&
        pg.pipeline_status == PG::PQ_PIPELINE_OFF
    end

    def session_snapshot(pg)
      SESSION_PARAMS.map { |name| pg.parameter_status(name)&.freeze }.freeze
    end

    def session_intact?(pg, snapshot)
      return false unless snapshot
      params = SESSION_PARAMS
      len = params.length
      i = 0
      while i < len
        return false unless pg.parameter_status(params[i]) == snapshot[i]
        i += 1
      end
      true
    end

    def checkin(generation, entry)
      keep_idle = false
      release_slot = nil
      retire_target = nil
      begin
        if entry
          if usable?(entry.db.pg) && session_intact?(entry.db.pg, entry.snapshot)
            release_slot = @lock.synchronize do
              next false unless generation.equal?(@generation)
              if !@retired
                generation.idle << entry
                keep_idle = true
              end
              true
            end
            retire_target = entry.db unless keep_idle
          else
            retire_target = entry.db
          end
        end
      rescue Exception
        retire_target = entry.db if entry && !keep_idle
        raise
      ensure
        begin
          retire_db(retire_target) if retire_target
        ensure
          if release_slot.nil? ? @lock.synchronize { generation.equal?(@generation) } : release_slot
            begin
              generation.slots << true
            rescue ClosedQueueError
              # The retiring generation already owns and will close everything in its idle list.
            end
          end
        end
      end
    end

    def retire_db(db)
      db.retire!
    ensure
      close(db.pg)
    end

    def close(pg)
      pg.finish unless pg.finished?
    ensure
      @lock.synchronize { @connections.delete(pg) }
    end

    def after_fork(sink)
      @connections.each_key do |pg|
        next if pg.finished?
        begin
          # Like Rails' PostgreSQL adapter: dup2 over the child's fd, not shutdown/close
          # through libpq. Use an unbuffered alias so reopen cannot flush to the old fd.
          fd = pg.socket_io.fileno
          IO.for_fd(fd, autoclose: false).reopen(sink).close
        rescue PG::ConnectionBad
          # libpq has already dropped the fd; there is nothing left to detach.
        end
        pg.finish # PQfinish can now only see the inert descriptor (or none).
      end
      @connections.clear
      Thread.current[@held_key] = nil
      # Don't put anything on queues or take locks inherited from threads that no longer exist.
      @lock = Mutex.new
      @generation = new_generation
    end
  end
end
