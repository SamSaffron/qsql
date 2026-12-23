# frozen_string_literal: true

require "date"

module Qsql
  class TransactionRolledBack < Error; end

  # One per PG::Connection, and like the connection it belongs to one thread at a time.
  class DB
    STRINGS = PG::TypeMapAllStrings.new

    # Like Rails' statement_limit.
    MAX_PREPARED = 1000

    Pooler = Data.define(:version, :pool_mode, :max_prepared_statements)
    RESET_COMMANDS = { discard_all: "DISCARD ALL", deallocate_all: "DEALLOCATE ALL" }.freeze

    # Raw pg access (`db.pg`) bypasses qsql's write policy, prepared-statement tracking, and
    # session checks; enforce database permissions with PostgreSQL roles and grants. Volatile
    # functions called inside read queries (such as set_config, nextval, or advisory locks) are
    # likewise outside SQL write classification.
    attr_reader :pg, :result_types, :max_prepared, :pooler_setting

    # True when sql is valid UTF-8/US-ASCII without NUL bytes, has no unterminated tokens,
    # and contains no top-level semicolon other than optional trailing semicolons.
    def self.single_statement?(sql)
      seen_semi = false
      SQL.each_token(sql) do |kind, start, stop|
        return false if kind == :unterminated
        next if kind == :space || kind == :line || kind == :block

        if kind == :punct && stop - start == 1 && sql.getbyte(start) == 59 # ';'
          seen_semi = true
        elsif seen_semi
          return false
        end
      end
      true
    rescue DefinitionError
      false
    end

    # prepare: false never creates named prepared statements: every call is parsed and planned again.
    # max_prepared: cap the named statements with protocol Close; otherwise keep names until reset.
    def initialize(pg, prepare: true, max_prepared: MAX_PREPARED, pooler: :auto)
      Integer === max_prepared && max_prepared.positive? or raise ArgumentError, "max_prepared must be a positive Integer, got #{max_prepared.inspect}"
      @pg = pg
      @prepare = @named_enabled = prepare
      @max_prepared = max_prepared
      @pooler_setting = pooler
      %i[auto direct pgbouncer].include?(pooler) or raise ArgumentError, "pooler must be :auto, :direct or :pgbouncer"
      @state = {} # connection-wide policy, frontend identity, types and pipeline ownership, shared by both views
      detect_session
      @state[:types] = Types.for(pg)
      @result_types = ResultTypes.for(pg)
      # Each value says where the statement's columns are: true if exactly as compiled, a Layout if a
      # migration has added some, false before the first check.
      @checked = {}  # unnamed statements
      @prepared = {} # named statements on the server, least recently used first
      @unnamed = {}  # statements whose stale name this session can't prepare again
    end

    def types
      if @state[:types_stale] && @pg.pipeline_status == PG::PQ_PIPELINE_OFF && @pg.transaction_status != PG::PQTRANS_INERROR
        @state[:types] = Types.for(@pg)
        @state[:types_stale] = false
      end
      @state[:types]
    end

    def refresh_types!
      return @state[:types] unless @pg.pipeline_status == PG::PQ_PIPELINE_OFF && @pg.transaction_status != PG::PQTRANS_INERROR
      @state[:types] = Types.refresh(@pg)
      @state[:types_stale] = false
      @state[:types]
    end

    def pipeline? = !!(@state[:pipeline] || (!@pg.finished? && @pg.pipeline_status != PG::PQ_PIPELINE_OFF))

    def prepare? = @prepare

    # A view of the same connection, not a checkout or a second cache.
    def unprepared
      return self unless @prepare
      @unprepared ||= dup.tap { |db| db.instance_variable_set(:@prepare, false) }
    end

    def pooler = @state[:pooler]
    def tracked_prepares?
      info = pooler
      info && info.pool_mode != "session"
    end

    # Reset SQL must run by itself, not in a pipeline or a multi-command string.
    def reset_session!(command = :discard_all)
      sql = RESET_COMMANDS.fetch(command) { raise ArgumentError, "use :discard_all or :deallocate_all" }
      !@state[:pipeline] && @pg.transaction_status == PG::PQTRANS_IDLE && @pg.pipeline_status == PG::PQ_PIPELINE_OFF or
        raise Error, "reset the session outside a transaction or pipeline"
      begin
        @pg.exec(sql).clear
        session_reset!
      rescue Exception
        retire!
        raise
      end
    end

    # Notification for a connection owner: call only AFTER a successful DISCARD ALL,
    # DEALLOCATE ALL or driver reset on this exact frontend. It does not run any SQL.
    def session_reset!
      @prepared.clear
      @checked.clear
      @unnamed.clear
      @result_types.reset
      Types.invalidate(@pg) unless @pg.finished?
      @state[:types_stale] = true
      detect_session
      nil
    rescue StandardError
      retire!
      raise
    end

    # libpq's startup PID/cancel key identifies the frontend, not a PgBouncer backend.
    # Sources check it on lease, never on each query. Also verifies standard_conforming_strings
    # from libpq's cached parameter status (no network round trip); the Rails source does that part
    # once per checkout.
    def sync_session!
      if @state[:frontend_pid] != @pg.backend_pid
        session_reset!
      else
        check_standard_conforming_strings!
      end
    end

    # Internal: Qsql::Pool verifies standard_conforming_strings in its checkin snapshot, and the Rails
    # source on the first lease of a checkout. After that, only detect a replaced frontend.
    def sync_pooled_session!
      session_reset! if @state[:frontend_pid] != @pg.backend_pid
    end

    # Verifies libpq's cached standard_conforming_strings status (no network round trip).
    def check_standard_conforming_strings!
      value = @pg.parameter_status("standard_conforming_strings")
      return if value == "on"
      raise Error, "qsql requires standard_conforming_strings = on (got #{value.inspect}); enable standard_conforming_strings on the PostgreSQL session"
    end

    def retire!
      @pg.finish unless @pg.finished?
    ensure
      @prepared.clear
      @checked.clear
    end

    # Close first: a frontend name can outlive a failed/skipped PostgreSQL Parse.
    def close_prepared(key)
      @pg.close_prepared(key.to_s).clear
      @prepared.delete(key)
    end

    # Optional source policy: check_transaction!, check_write_allowed! (no side effects),
    # check_write! (also invalidates caches if needed), translate_pg_error, and optionally
    # scoped_writes? (recheck every write before sending a pipeline, not just the first).
    def policy = @state[:policy]

    def policy=(policy)
      @state[:policy] = policy
    end

    def check_write!(statement) = @state[:policy]&.check_write!(statement)

    def translate_pg_error(error, statement = nil, params = nil)
      @state[:policy]&.translate_pg_error(error, statement, params) || error
    end

    # Back under max_prepared after a pipeline that could not close statements while sending.
    def enforce_max_prepared = trim_prepared

    # Names of the statements prepared on this connection, least recently used first.
    def prepared = @prepared.keys.map(&:to_s)

    # Does this view of the connection run the statement by name?
    def named?(statement) = @prepare && !statement.custom_plan? && !@unnamed.key?(statement.key)

    # Run a compiled statement. The caller owns the result (or view of its compiled columns) and must clear it.
    def exec(statement, params, subscribers = Qsql.subscribers)
      raise compile_required_error(statement) unless Statement === statement && statement.compiled?
      check_write!(statement) if statement.write?
      if subscribers && Instrumentation.listening?(subscribers)
        return instrumented_exec(statement, params, subscribers)
      end
      exec_statement(statement, params)
    end

    def fatal_connection_error?(error)
      error.is_a?(PG::ConnectionBad) || error.is_a?(PG::ProtocolViolation) || @pg.finished? || @pg.status == PG::CONNECTION_BAD ||
        %w[FATAL PANIC].include?(error.result&.error_field(PG::Result::PG_DIAG_SEVERITY_NONLOCALIZED))
    end

    # Don't forget a pooler alias just because the physical server reported 26000.
    def forget_missing(key, error)
      if !tracked_prepares? && error.result&.error_field(PG::Result::PG_DIAG_SOURCE_FUNCTION) == "FetchPreparedStatement" &&
          !error.result.error_field(PG::Result::PG_DIAG_CONTEXT)
        @prepared.delete(key)
      end
    end

    # A migration changed the result columns of a statement this session had prepared ("cached plan
    # must not change result type"). PostgreSQL notices when it binds, before running anything. Only SQL
    # that itself runs EXECUTE can raise this later.
    def self.stale_plan?(error)
      PG::FeatureNotSupported === error &&
        error.result&.error_field(PG::Result::PG_DIAG_SOURCE_FUNCTION) == "RevalidateCachedQuery"
    end

    # Make the next use of a stale statement parse it again. False if the connection is gone.
    # Without protocol Close the name stays taken, and PgBouncer maps the same SQL back to the same
    # stale backend statement, so then run it unnamed until this session is reset or replaced.
    def drop_stale(statement)
      key = statement.key
      closes = @pg.respond_to?(:close_prepared)
      closes ? close_prepared(key) : @prepared.delete(key)
      @unnamed[key] = true if tracked_prepares? || !closes
      true
    rescue PG::Error
      retire!
      false
    end

    private def exec_statement(statement, params, retried = false)
      key = statement.key
      named = @prepare && !statement.custom_plan?
      # Delete and insert again: the Hash keeps insertion order, so the first key is the LRU.
      known = @prepared.delete(key) if named
      if known
        @prepared[key] = known
        begin
          result = @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
        rescue PG::InvalidSqlStatementName => error
          forget_missing(key, error)
          raise if tracked_prepares? || statement.write? || @pg.transaction_status != PG::PQTRANS_IDLE
          # Only retry an idle direct read if the Bind really could not find its statement.
          # SQL (including functions) can itself raise 26000; never replay that execution.
          raise unless missing_prepared?(statement, known)
          return first_exec(statement, params, named)
        end
      else
        @prepared[key] = false if known == false
        named &&= !@unnamed.key?(key)
        return first_exec(statement, params, named) if named || !(known = @checked[key])
        result = @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
      end
      return typed(statement, result, known, named) unless known == true
      begin
        result.type_map = statement.result_map
        result
      rescue ArgumentError # pg: another number of columns
        relocate(statement, result, named)
      end
    rescue PG::Error => error
      stale = named && DB.stale_plan?(error) && drop_stale(statement)
      # Nothing ran, not even a write, so run it now. An open transaction is already lost.
      if stale && !retried && !statement.commits_itself? && @pg.transaction_status == PG::PQTRANS_IDLE
        retried = true
        retry
      end
      retire! if fatal_connection_error?(error)
      translated = translate_pg_error(error, statement, params)
      raise if translated.equal?(error)
      raise translated, cause: error
    end

    private def missing_prepared?(statement, known)
      return false if @prepared.key?(statement.key)
      @pg.describe_prepared(statement.pg_name).clear
      @prepared[statement.key] = known
      false
    rescue PG::InvalidSqlStatementName
      true
    end

    private def instrumented_exec(statement, params, subscribers)
      # Keep timing, allocation and callbacks off the no-subscriber path.
      started = Instrumentation.now
      result = exec_statement(statement, params)
      Instrumentation.publish(subscribers, statement, named?(statement), @pg, started, result)
      result
    rescue StandardError => error
      if result
        result.clear # subscriber raised; the caller never received the result
      else
        Instrumentation.publish(subscribers, statement, named?(statement), @pg, started, nil, error)
      end
      raise
    end

    # Collect independent calls first, then send them with one Sync.
    def pipeline
      (@state[:pipeline] || @pg.pipeline_status != PG::PQ_PIPELINE_OFF) and raise Error, "pipelines do not nest"
      @state[:pipeline] = true
      batch = Pipeline.new(self, @prepared, @checked)
      value = yield batch
      batch.run
      value
    ensure
      if batch
        @state.delete(:pipeline)
        batch.discard
      end
    end

    # Internal: the columns of a result, with type identities that can be compared across databases.
    def signature(result) = Array.new(result.nfields) { |i| [result.fname(i), @result_types.identity(result.ftype(i))] }

    # Exactly the compiled columns, for audits. Calls accept what `layout` does.
    def check_signature!(statement, result)
      found = signature(result)
      found == statement.result_signature or raise_mismatch(statement, found)
    end

    # Internal: set a result's decoders. => the result, or a view of its compiled columns
    # Changed columns cost nothing until they raise. PostgreSQL refuses to bind a name that is stale.
    # It has nothing to refuse for unnamed SQL, or for a name that a pooler prepares on another
    # backend, but then pg raises here if there are more or fewer columns.
    def typed(statement, result, known, named)
      if known == true
        result.type_map = statement.result_map
        return result
      end
      return known.read(result) if known && known.for?(statement)
      relocate(statement, result, named)
    rescue ArgumentError
      relocate(statement, result, named)
    end

    # Internal: Parse and Describe a statement without running it, and check its columns.
    def check_columns(statement, named)
      key = statement.key
      described =
        if !named
          describe(statement.sql)
        elsif @prepared.key?(key)
          @pg.describe_prepared(statement.pg_name)
        else
          make_room
          prepare(statement)
        end
      @prepared[key] = false if named # Parse succeeded, whatever the columns are.
      (named ? @prepared : @checked)[key] = layout(statement, described)
    rescue PG::InvalidSqlStatementName => error
      forget_missing(key, error) if named
      raise
    ensure
      described&.clear
    end

    # Commits when the block runs to its end. An exception, throw, break or return rolls back.
    def transaction
      policy&.check_transaction!
      if pipeline?
        raise Error, "cannot start a transaction inside db.pipeline; wrap db.pipeline inside db.transaction instead"
      end
      @pg.transaction_status == PG::PQTRANS_IDLE or
        raise Error, "already in a transaction; they do not nest. If ActiveRecord owns the transaction, just call your queries inside it"
      @pg.exec("BEGIN").clear
      begin
        value = yield self
        # PostgreSQL accepts COMMIT on a failed transaction but replies with ROLLBACK.
        committed = @pg.exec("COMMIT") { |result| result.cmd_status == "COMMIT" }
        unless committed
          raise TransactionRolledBack, "PostgreSQL rolled back the transaction; rescue database errors outside db.transaction"
        end
        value
      ensure
        unless committed || @pg.finished? || @pg.status == PG::CONNECTION_BAD || @pg.transaction_status == PG::PQTRANS_IDLE
          active_error = $!
          begin
            @pg.exec("ROLLBACK").clear
          rescue Exception
            retire!
            raise unless active_error
          end
        end
      end
    rescue PG::Error => error
      retire! if fatal_connection_error?(error)
      translated = translate_pg_error(error)
      raise if translated.equal?(error)
      raise translated, cause: error
    end

    # Internal: parse and describe in one round trip, so both reach the same backend behind a pooler.
    # Nothing stays prepared unless it is named. The caller clears the result.
    def describe(sql, name = "")
      check_standard_conforming_strings!
      results = []
      result = described = nil
      begin
        @pg.enter_pipeline_mode
        @pg.send_prepare(name, sql)
        @pg.send_describe_prepared(name)
        @pg.pipeline_sync
        loop do
          unless (result = @pg.get_result)
            raise PG::ConnectionBad, @pg.error_message if @pg.status == PG::CONNECTION_BAD
            next
          end
          break result.clear if result.result_status == PG::PGRES_PIPELINE_SYNC
          results << result
          result = nil
        end
        @pg.exit_pipeline_mode
        failed = results.find { |item| item.result_status == PG::PGRES_FATAL_ERROR }
        described = results.pop unless failed
        results.each { |item| item.clear unless item.equal?(failed) }
        failed&.check # raises, and the error keeps its result for the checker to read
        described
      rescue PG::Error => error
        if fatal_connection_error?(error) || @pg.pipeline_status != PG::PQ_PIPELINE_OFF
          results.each { |item| item.clear unless item.equal?(error.result) || item.cleared? }
          result.clear if result && !result.equal?(error.result) && !result.cleared?
          retire!
        end
        raise
      rescue Exception
        results.each { |item| item.clear unless item.cleared? }
        result.clear if result && !result.cleared?
        described.clear if described && !described.cleared?
        retire! if @pg.pipeline_status != PG::PQ_PIPELINE_OFF || @pg.status == PG::CONNECTION_BAD
        raise
      end
    end

    # Internal: catalog/planner query where every value comes back as a String, whatever type map
    # the application put on the connection. Uses the extended protocol (PostgreSQL enforces a single
    # command) except for EXPLAIN (GENERIC_PLAN) with $n placeholders, which requires the simple
    # protocol and is rejected unless the SQL is a single valid statement.
    def catalog(sql, params = [])
      result =
        if params.empty? && explain_generic_plan?(sql)
          check_standard_conforming_strings!
          raise Error, "DB#catalog does not allow multi-statement SQL" unless DB.single_statement?(sql)
          SQL.positional_param?(sql) ? @pg.exec(sql) : @pg.exec_params(sql, params)
        else
          @pg.exec_params(sql, params)
        end
      session_reset! if result.cmd_status == "DISCARD ALL" || result.cmd_status == "DEALLOCATE ALL"
      result.type_map = STRINGS
      result.values
    ensure
      result&.clear
    end

    private

    def compile_required_error(statement)
      name = if Statement === statement && statement.query && statement.parts
        begin
          statement.label
        rescue DefinitionError
          statement.inspect
        end
      else
        statement.inspect
      end
      Error.new("#{name}: compile the statement before calling db.exec")
    end

    def explain_generic_plan?(sql) = String === sql && sql.start_with?(Schema::EXPLAIN_PREFIX)

    def detect_session
      check_standard_conforming_strings!
      @state[:frontend_pid] = @pg.backend_pid
      version = @pg.parameter_status("pgbouncer.version") unless @pooler_setting == :direct
      @state[:pooler] = if version || @pooler_setting == :pgbouncer
        limit = @pg.parameter_status("pgbouncer.max_prepared_statements")
        Pooler.new(version&.freeze, @pg.parameter_status("pgbouncer.pool_mode")&.freeze, limit&.to_i)
      end
      if @named_enabled && tracked_prepares?
        if pooler.pool_mode == "statement"
          raise Error, "PgBouncer statement pooling is not supported for named prepares; use pool_mode=transaction or prepare: false"
        end
        if pooler.max_prepared_statements == 0
          raise Error, "PgBouncer named prepares are disabled; set max_prepared_statements > 0 or use prepare: false"
        end
        unless @pg.respond_to?(:close_prepared)
          raise Error, "PgBouncer named prepares need pg with protocol close_prepared (libpq 17+); upgrade pg or use prepare: false"
        end
      end
    end

    # The first call on this connection, or the first after an eviction or a reload. Check that this
    # database returns the statement's columns before running it: a write would commit and then raise.
    # By name that is free, since Describe travels with the Parse. Unnamed reads check their result.
    def first_exec(statement, params, named)
      check_standard_conforming_strings!
      known = check_columns(statement, named) if named || (statement.write? && !statement.signature.empty?)
      result =
        if named
          @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
        else
          @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
        end
      typed(statement, result, known, named)
    rescue PG::InvalidSqlStatementName => error
      forget_missing(statement.key, error) if named
      raise
    end

    # Find the compiled columns in a result (or Describe). Columns that a migration added are ignored
    # and compatible types read as the same Ruby values. A name that is now ambiguous is refused.
    # => what to keep for this connection: see initialize
    def layout(statement, result)
      names = Array.new(result.nfields) { |i| result.fname(i) }
      positions = statement.result_signature.each_with_index.map do |(name, type), i|
        position = names.index(name)
        unless position && names.rindex(name) == position && reads_as?(statement.columns[i].type, type, result.ftype(position))
          raise_mismatch(statement, signature(result))
        end
        position
      end
      raise_mismatch(statement, signature(result)) if positions.empty? && !names.empty?
      positions == Array.new(names.size) { |i| i } || Layout.new(statement, positions, names.size)
    end

    # Look for the compiled columns in a result again, before a decoder reads it.
    def relocate(statement, result, named)
      known = (named ? @prepared : @checked)[statement.key] = layout(statement, result)
      return known.read(result) unless known == true
      result.type_map = statement.result_map
      result
    rescue StandardError
      result.clear
      raise
    end

    def reads_as?(compiled, type, oid)
      actual = @result_types.identity(oid)
      actual == type || (Integer === actual && Integer === type && Types.same_values?(compiled, types.name(oid)))
    end

    def raise_mismatch(statement, found)
      raise SchemaMismatch, "#{statement.label} returns #{describe_columns(found)} on database #{@pg.db}, " \
                            "but was compiled for #{describe_columns(statement.result_signature)}. " \
                            "After a migration, restart this process. Otherwise every database must return the same columns; " \
                            "cast database-local types to a common SQL type across endpoints.", cause: nil
    end

    # Only protocol Close updates both PostgreSQL and PgBouncer namespaces. With an older pg
    # on direct PostgreSQL the limit is soft; never substitute SQL DEALLOCATE name.
    def make_room = trim_prepared(@max_prepared - 1)

    # Close least recently used statements until at most keep remain (only while that is safe).
    def trim_prepared(keep = @max_prepared)
      return if @prepared.size <= keep || !@pg.respond_to?(:close_prepared)
      close_prepared(@prepared.each_key.first) while @prepared.size > keep
    end

    def describe_columns(columns) = "(#{columns.map { |name, oid| "#{name} #{Integer === oid ? types.name(oid) : oid}" }.join(', ')})"

    # => the Describe result, which the caller clears
    def prepare(statement)
      describe(statement.sql, statement.pg_name)
    rescue PG::Error => error
      if tracked_prepares? && !fatal_connection_error?(error)
        # PgBouncer registered the alias before PostgreSQL tried to parse the SQL.
        begin
          close_prepared(statement.key)
        rescue PG::Error
          retire!
        end
      elsif !tracked_prepares? && error.is_a?(PG::DuplicatePstatement) &&
          @pg.transaction_status == PG::PQTRANS_IDLE && @pg.respond_to?(:close_prepared)
        # Never adopt an existing prepared statement by text comparison (it may have been
        # parsed under a different search_path); close it and Parse fresh.
        close_prepared(statement.key)
        return describe(statement.sql, statement.pg_name)
      end
      raise
    end

  end

  # PostgreSQL assigns user OIDs independently in each database. Resolve them on the
  # actual frontend, not from Types' process-wide cache. Only bootstrap types with
  # pinned OIDs (below FirstGenbkiObjectId) can be compared by number alone.
  class ResultTypes
    FIRST_GENERATED_OID = 10_000
    Identity = Data.define(:schema, :name, :kind, :labels, :scope) do
      def to_s
        detail = if scope
          (host, port, db), oid = scope
          "database-local OID #{oid} on #{host}:#{port}/#{db}"
        else
          labels
        end
        "#{schema}.#{name} (#{kind} #{detail})"
      end

      # Enums send their label in both formats. pg's string decoders are safe
      # even if the enum name matched a registered type such as text. Other
      # user types have no such binary representation guarantee.
      def safe_decoder?(format, coder)
        if format.zero?
          return true if coder.nil? || coder.instance_of?(PG::TextDecoder::String)
          return kind == "enum[]" && coder.instance_of?(PG::TextDecoder::Array) && coder.elements_type.instance_of?(PG::TextDecoder::String)
        end
        kind == "e" && coder.instance_of?(PG::BinaryDecoder::String)
      end
    end

    # Hydration may need only catalog identities, before anyone chooses the
    # connection's prepare/pooler options. Share the resolver, not a DB wrapper.
    def self.for(pg)
      pg.instance_variable_get(:@qsql_result_types) || pg.instance_variable_set(:@qsql_result_types, new(pg))
    end

    def initialize(pg) = @pg = pg
    def reset = @by_oid = nil

    def identity(oid)
      return oid if oid < FIRST_GENERATED_OID
      known = @by_oid && @by_oid[oid]
      return known if known
      # A migration may have added a type since the snapshot. Never issue SQL during drain.
      refresh if @pg.pipeline_status == PG::PQ_PIPELINE_OFF
      (@by_oid && @by_oid[oid]) || raise(SchemaMismatch, "unknown PostgreSQL result type OID #{oid} on #{@pg.db}; reset the session after migrations")
    end

    def snapshot = @by_oid # frozen once loaded; never queries the database
    def prime = @by_oid || refresh

    private

    def refresh
      sql = <<~SQL
        SELECT t.oid, n.nspname, t.typname, t.typtype, elem.typname,
               ARRAY(SELECT enumlabel FROM pg_catalog.pg_enum
                     WHERE enumtypid = COALESCE(elem.oid, t.oid) ORDER BY enumsortorder)::text
        FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        LEFT JOIN pg_catalog.pg_type elem ON elem.typarray = t.oid AND elem.typtype = 'e'
        WHERE t.oid >= #{FIRST_GENERATED_OID}
      SQL
      database = [@pg.host, @pg.port, @pg.db].map(&:freeze).freeze
      @by_oid = @pg.exec(sql) do |result|
        result.type_map = DB::STRINGS
        result.values.to_h do |oid, schema, name, kind, element, labels|
          # For an enum array, identify the element (internal array names can acquire extra underscores).
          # For other catalog types a qualified name alone doesn't prove compatible definitions.
          scope = [database, oid.to_i].freeze unless kind == "e" || element
          [oid.to_i, Identity.new(-schema, -(element || name), element ? "enum[]" : -kind, -labels, scope)]
        end.freeze
      end
    end
  end

  # Type information for one database, read from the catalog once per process.
  class Types
    @cache = {}.freeze

    def self.cache_key(pg)
      [pg.host, pg.port, pg.db].map { |v| String === v ? -v : v }.freeze
    end
    private_class_method :cache_key

    def self.for(pg)
      key = [pg.host, pg.port, pg.db]
      @cache[key] || begin
        candidate = new(pg)
        LOCK.synchronize do
          @cache[key] || (@cache = @cache.merge(cache_key(pg) => candidate).freeze)[key]
        end
      end
    end

    def self.refresh(pg)
      candidate = new(pg)
      LOCK.synchronize do
        @cache = @cache.merge(cache_key(pg) => candidate).freeze
      end
      candidate
    end

    def self.invalidate(pg)
      key = [pg.host, pg.port, pg.db]
      LOCK.synchronize do
        return unless @cache.key?(key)
        copy = @cache.dup
        copy.delete(key)
        @cache = copy.freeze
      end
    end

    # Types whose binary decoder gives exactly the value the text decoder gives, only faster.
    BINARY = %w[bool int2 int4 int8 oid float4 float8 text varchar bpchar name bytea timestamp date].freeze
    ANY_ARRAY = PG::TextEncoder::Array.new.freeze

    # Integer widths and text/varchar decode to the same Ruby values, also as array elements.
    FAMILIES = [%w[int2 int4 int8].freeze, %w[text varchar].freeze].freeze
    private_constant :FAMILIES

    # Can code compiled for one of these built-in types read the other? Takes type names.
    def self.same_values?(left, right)
      return true if left == right
      if left.end_with?("[]") && right.end_with?("[]")
        left, right = left.delete_suffix("[]"), right.delete_suffix("[]")
      end
      FAMILIES.any? { |family| family.include?(left) && family.include?(right) }
    end

    # pg's TimestampUtc calls Time#utc, which mutates an offset Time and fails if frozen.
    # Plain Ruby DateTime has no #utc and would lose its offset. Text timestamp encoders
    # also format 9-digit nanoseconds, which PostgreSQL rounds (turning Active Support's
    # end_of_day .999999999 into midnight tomorrow), whereas Active Record and binary PG
    # truncate to microseconds. Floor sub-microseconds before encoding.
    class TimestampEncoder < PG::TextEncoder::TimestampUtc
      def encode(value)
        case value
        when Time
          value = value.getutc unless value.instance_of?(Time) && value.utc?
          value = value.floor(6) unless (value.nsec % 1000).zero?
        when DateTime
          value = value.to_time.getutc
          value = value.floor(6) unless (value.nsec % 1000).zero?
        end
        super(value)
      end
    end

    class TimestamptzEncoder < PG::TextEncoder::TimestampWithTimeZone
      def encode(value)
        case value
        when Time
          value = value.to_time unless value.instance_of?(Time)
          value = value.floor(6) unless (value.nsec % 1000).zero?
        when DateTime
          value = value.to_time
          value = value.floor(6) unless (value.nsec % 1000).zero?
        end
        super(value)
      end
    end

    # Some pg versions reject PostgreSQL's dotted IPv4 suffix on IPv6 addresses.
    # Keep the native decoder for ordinary addresses, even on those versions.
    class InetDecoder < PG::SimpleDecoder
      NATIVE = PG::TextDecoder::Inet.new.freeze

      def decode(text, *)
        NATIVE.decode(text)
      rescue TypeError
        IPAddr.new(text)
      end
    end

    # pg < 1.7 passes the removed quirks_mode option to json 3.
    class JsonEncoder < PG::SimpleEncoder
      def encode(value) = JSON.generate(value)
    end

    class JsonDecoder < PG::SimpleDecoder
      def decode(text, *) = JSON.parse(text)
    end

    attr_reader :results

    def initialize(pg)
      registry = PG::BasicTypeRegistry.new.register_default_types
      # Like mini_sql: a timestamp without time zone holds UTC.
      registry.register_type(0, "timestamp", TimestampEncoder, PG::TextDecoder::TimestampUtc)
      registry.register_type(1, "timestamp", PG::BinaryEncoder::TimestampUtc, PG::BinaryDecoder::TimestampUtc)
      registry.register_type(0, "timestamptz", TimestamptzEncoder, nil)
      # Probe once when building qsql's own maps, never change the application's.
      begin
        InetDecoder::NATIVE.decode("::ffff:192.0.2.1")
      rescue TypeError
        registry.register_type(0, "inet", nil, InetDecoder)
        registry.alias_type(0, "cidr", "inet")
      end
      begin
        PG::TextDecoder::JSON.new.decode("null")
      rescue ArgumentError
        registry.register_type(0, "json", JsonEncoder, JsonDecoder)
        registry.alias_type(0, "jsonb", "json")
      end
      maps = PG::BasicTypeRegistry::CoderMapsBundle.new(pg, registry: registry)
      @encoders = maps.map_for(0, :encoder)
      @binary = maps.map_for(1, :decoder)
      @results = PG::BasicTypeMapForResults.new(maps)
      @names = maps.typenames_by_oid
      @not_null = {}.freeze
    end

    def known?(oid) = oid == 0 || @names.key?(oid)

    # nil when pg has no encoder for the type; the value is then sent as text with to_s.
    # Arrays of such types (enums, uuids) still need array syntax.
    def encoder(oid)
      @encoders.coder_by_oid(oid) || (ANY_ARRAY if @names[oid]&.start_with?("_"))
    end

    # Result decoders for these columns: binary when every column has a safe one, else text.
    # => [format, type map]
    def decoders(described)
      binary = described.nfields.times.map { |i| @binary.coder_by_oid(described.ftype(i)) if BINARY.include?(@names[described.ftype(i)]) }
      return [1, PG::TypeMapByColumn.new(binary)] if binary.any? && binary.all?
      [0, @results.build_column_map(described)]
    end

    # int4[] rather than PostgreSQL's internal _int4.
    def name(oid)
      name = @names.fetch(oid) { return "oid #{oid}" }
      name.start_with?("_") ? "#{name.delete_prefix('_')}[]" : name
    end

    # Is this table column declared NOT NULL? False for expressions (table 0).
    def not_null?(db, table, column)
      return false if table.zero?
      columns = @not_null[table] || begin
        candidate = db.catalog(
          "SELECT attnum::text, attnotnull::text FROM pg_attribute WHERE attrelid = $1 AND attnum > 0", [table]
        ).to_h { |attnum, not_null| [attnum.to_i, not_null == "true"] }.freeze
        LOCK.synchronize do
          @not_null[table] || (@not_null = @not_null.merge(table => candidate).freeze)[table]
        end
      end
      columns.fetch(column, false)
    end
  end
end
