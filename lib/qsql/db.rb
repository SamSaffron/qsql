# frozen_string_literal: true

module Qsql
  # One per PG::Connection, and like the connection it belongs to one thread at a time.
  class DB
    STRINGS = PG::TypeMapAllStrings.new

    # Like Rails' statement_limit.
    MAX_PREPARED = 1000

    attr_reader :pg, :types, :max_prepared

    # prepare: false never creates named prepared statements: every call is parsed and planned again.
    # max_prepared: at most this many named statements stay prepared on the connection. The least
    # recently used one is closed to make room for a new one.
    def initialize(pg, prepare: true, max_prepared: MAX_PREPARED)
      Integer === max_prepared && max_prepared.positive? or raise ArgumentError, "max_prepared must be a positive Integer, got #{max_prepared.inspect}"
      @pg = pg
      @prepare = prepare
      @max_prepared = max_prepared
      @state = {} # connection-wide policy and pipeline ownership, shared by both views
      @types = Types.for(pg)
      @checked = {}  # unnamed statements whose result columns this connection has checked
      @prepared = {} # named statements on the server, least recently used first
    end

    def prepare? = @prepare

    # A view of the same connection, not a checkout or a second cache.
    def unprepared
      return self unless @prepare
      @unprepared ||= dup.tap { |db| db.instance_variable_set(:@prepare, false) }
    end

    # A connection source that resets an existing PG::Connection can drop its server-side state.
    def clear_statement_cache!
      @prepared.clear
      @checked.clear
    end

    # Source-specific rules. Only writes and server read-only errors consult these.
    def policy=(policy)
      @state[:policy] = policy
    end

    def check_write!(statement) = @state[:policy]&.check_write!(statement)
    def translate_error(error) = @state[:policy]&.translate_error(error) || error

    # Back under max_prepared after a pipeline that could not close statements while sending.
    def enforce_max_prepared = trim_prepared

    # Names of the statements prepared on this connection, least recently used first.
    def prepared = @prepared.keys.map(&:to_s)

    # Run a compiled statement. The caller owns the result and must clear it.
    def exec(statement, params, subscribers = Qsql.subscribers)
      return instrumented_exec(statement, params, subscribers) if subscribers
      key = statement.key
      result =
        if @prepare && !statement.custom_plan?
          # Delete and insert again: the Hash keeps insertion order, so the first key is the LRU.
          checked = @prepared.delete(key)
          return first_exec(statement, params, parsed: checked == false) unless checked
          @prepared[key] = true
          begin
            @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
          rescue PG::InvalidSqlStatementName
            @prepared.delete(key)
            raise unless @pg.transaction_status == PG::PQTRANS_IDLE
            return first_exec(statement, params)
          end
        else
          return first_exec(statement, params) unless @checked[key]
          @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
        end
      begin
        result.type_map = statement.result_map
      rescue StandardError
        result.clear
        raise
      end
      result
    rescue PG::ReadOnlySqlTransaction => error
      translated = translate_error(error)
      raise if translated.equal?(error)
      raise translated
    end

    private def instrumented_exec(statement, params, subscribers)
      # Keep timing, allocation and callbacks off the no-subscriber path.
      started = Instrumentation.now
      result = exec(statement, params, nil)
      Instrumentation.publish(subscribers, statement, @prepare && !statement.custom_plan?, @pg, started, result)
      result
    rescue StandardError => error
      if result
        result.clear # subscriber raised; the caller never received the result
      else
        Instrumentation.publish(subscribers, statement, @prepare && !statement.custom_plan?, @pg, started, nil, error)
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

    # Both protocol paths check metadata before letting a decoder read the result.
    def check_signature!(statement, result)
      found = result.nfields.times.map { |i| [result.fname(i), result.ftype(i)] }
      return if found == statement.signature
      raise SchemaMismatch, "#{statement.label} returns #{describe_columns(found)} on database #{@pg.db}, " \
                            "but was compiled for #{describe_columns(statement.signature)}. Every database must have the same schema."
    end

    # Commits when the block runs to its end. An exception, throw, break or return rolls back.
    def transaction
      @pg.transaction_status == PG::PQTRANS_IDLE or
        raise Error, "already in a transaction; they do not nest. If ActiveRecord owns the transaction, just call your queries inside it"
      @pg.exec("BEGIN").clear
      begin
        value = yield self
        @pg.exec("COMMIT").clear
        committed = true
        value
      ensure
        @pg.exec("ROLLBACK").clear unless committed || @pg.transaction_status == PG::PQTRANS_IDLE
      end
    end

    # Parse and describe in one round trip, so both reach the same backend behind a pooler.
    # Uses the unnamed statement: nothing stays prepared. The caller clears the result.
    def describe(sql)
      results = []
      @pg.enter_pipeline_mode
      begin
        @pg.send_prepare("", sql)
        @pg.send_describe_prepared("")
        @pg.pipeline_sync
        loop do
          unless (result = @pg.get_result)
            raise PG::ConnectionBad, @pg.error_message if @pg.status == PG::CONNECTION_BAD
            next
          end
          break result.clear if result.result_status == PG::PGRES_PIPELINE_SYNC
          results << result
        end
      ensure
        @pg.exit_pipeline_mode if @pg.status != PG::CONNECTION_BAD
      end
      failed = results.find { |result| result.result_status == PG::PGRES_FATAL_ERROR }
      described = results.pop unless failed
      results.each { |result| result.clear unless result.equal?(failed) }
      failed&.check # raises, and the error keeps its result for the checker to read
      described
    rescue PG::ConnectionBad
      results.each(&:clear)
      raise
    end

    # A catalog query for internal use: every value comes back as a String, whatever type map the
    # application put on the connection.
    def catalog(sql, params = [])
      # Without params this is the simple protocol, which EXPLAIN (GENERIC_PLAN) needs for its $1.
      result = params.empty? ? @pg.exec(sql) : @pg.exec_params(sql, params)
      result.type_map = STRINGS
      result.values
    ensure
      result&.clear
    end

    private

    # The first call on this connection prepares the statement and checks that this database returns
    # the columns the statement was compiled for. So does the first call after it was evicted.
    def first_exec(statement, params, parsed: false)
      named = @prepare && !statement.custom_plan?
      if named
        unless parsed
          make_room
          prepare(statement)
        end
        @prepared[statement.key] = false # Parse succeeded, even if the execution fails.
      end
      result =
        if named
          @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
        else
          @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
        end
      check_signature!(statement, result)
      result.type_map = statement.result_map
      (named ? @prepared : @checked)[statement.key] = true
      result
    rescue PG::InvalidSqlStatementName
      @prepared.delete(statement.key) if named
      raise
    rescue StandardError
      result&.clear
      raise
    end

    # Close least recently used statements until a new one fits. libpq 17's protocol-level Close is
    # not an error for a statement the server already lost, works inside a transaction, and is what
    # pgbouncer 1.21+ tracks. SQL DEALLOCATE is none of those, so without Close a connection inside a
    # transaction goes over the limit until it is idle again.
    def make_room = trim_prepared(@max_prepared - 1)

    # Close least recently used statements until at most keep remain (only while that is safe).
    def trim_prepared(keep = @max_prepared)
      while @prepared.size > keep
        if @pg.respond_to?(:close_prepared)
          @pg.close_prepared(@prepared.shift[0].to_s).clear
        elsif @pg.transaction_status == PG::PQTRANS_IDLE
          name = @prepared.shift[0].to_s
          begin
            @pg.exec("DEALLOCATE #{@pg.quote_ident(name)}").clear
          rescue PG::InvalidSqlStatementName
            # Already gone (a reset or a pooler); nothing to free.
          end
        else
          break
        end
      end
    end

    def describe_columns(columns) = "(#{columns.map { |name, oid| "#{name} #{@types.name(oid)}" }.join(', ')})"

    def prepare(statement)
      @pg.prepare(statement.pg_name, statement.sql).clear
    rescue PG::DuplicatePstatement
      # It is already there: the name is a digest of the SQL. Inside a transaction the error
      # aborted it, so let the caller see that.
      raise unless @pg.transaction_status == PG::PQTRANS_IDLE
    end

  end

  # Type information for one database, read from the catalog once per process.
  class Types
    @cache = {}

    def self.for(pg)
      key = [pg.host, pg.port, pg.db]
      @cache[key] || begin
        candidate = new(pg)
        LOCK.synchronize { @cache[key] ||= candidate }
      end
    end

    # Types whose binary decoder gives exactly the value the text decoder gives, only faster.
    BINARY = %w[bool int2 int4 int8 oid float4 float8 text varchar bpchar name bytea timestamp date].freeze
    ANY_ARRAY = PG::TextEncoder::Array.new.freeze

    attr_reader :results

    def initialize(pg)
      registry = PG::BasicTypeRegistry.new.register_default_types
      # Like mini_sql: a timestamp without time zone holds UTC.
      registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
      registry.register_type(1, "timestamp", PG::BinaryEncoder::TimestampUtc, PG::BinaryDecoder::TimestampUtc)
      maps = PG::BasicTypeRegistry::CoderMapsBundle.new(pg, registry: registry)
      @encoders = maps.map_for(0, :encoder)
      @binary = maps.map_for(1, :decoder)
      @results = PG::BasicTypeMapForResults.new(maps)
      @names = maps.typenames_by_oid
      @not_null = {}
    end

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
        ).to_h { |attnum, not_null| [attnum.to_i, not_null == "true"] }
        LOCK.synchronize { @not_null[table] ||= candidate }
      end
      columns.fetch(column, false)
    end
  end
end
