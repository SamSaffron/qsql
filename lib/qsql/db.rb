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
      @types = Types.for(pg)
      @checked = {}  # unnamed statements whose result columns this connection has checked
      @prepared = {} # named statements on the server, least recently used first
    end

    def prepare? = @prepare

    # Names of the statements prepared on this connection, least recently used first.
    def prepared = @prepared.keys.map(&:to_s)

    # Run a compiled statement. The caller owns the result and must clear it.
    def exec(statement, params)
      key = statement.key
      result =
        if @prepare && !statement.custom_plan?
          # Delete and insert again: the Hash keeps insertion order, so the first key is the LRU.
          return first_exec(statement, params) unless @prepared.delete(key)
          @prepared[key] = true
          begin
            @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
          rescue PG::InvalidSqlStatementName
            exec_lost(statement, params)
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
    end

    # Commits when the block runs to its end. An exception, throw, break or return rolls back.
    def transaction
      @pg.transaction_status == PG::PQTRANS_IDLE or
        raise Error, "already in a transaction; they do not nest. If ActiveRecord owns the transaction, just call your queries inside it"
      @pg.exec("BEGIN").clear
      begin
        value = yield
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
          result = @pg.get_result or next
          break result.clear if result.result_status == PG::PGRES_PIPELINE_SYNC
          results << result
        end
      ensure
        @pg.exit_pipeline_mode
      end
      failed = results.find { |result| result.result_status == PG::PGRES_FATAL_ERROR }
      described = results.pop unless failed
      results.each { |result| result.clear unless result.equal?(failed) }
      failed&.check # raises, and the error keeps its result for the checker to read
      described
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
    def first_exec(statement, params)
      named = @prepare && !statement.custom_plan?
      if named
        make_room
        prepare(statement)
      end
      result =
        if named
          @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
        else
          @pg.exec_params(statement.sql, params, statement.format, statement.param_map)
        end
      found = result.nfields.times.map { |i| [result.fname(i), result.ftype(i)] }
      unless found == statement.signature
        result.clear
        raise SchemaMismatch, "#{statement.label} returns #{describe_columns(found)} on database #{@pg.db}, " \
                              "but was compiled for #{describe_columns(statement.signature)}. Every database must have the same schema."
      end
      result.type_map = statement.result_map
      (named ? @prepared : @checked)[statement.key] = true
      result
    end

    # Close least recently used statements until a new one fits. libpq 17's protocol-level Close is
    # not an error for a statement the server already lost, works inside a transaction, and is what
    # pgbouncer 1.21+ tracks. SQL DEALLOCATE is none of those, so without Close a connection inside a
    # transaction goes over the limit until it is idle again.
    def make_room
      while @prepared.size >= @max_prepared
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

    # The backend lost a statement we prepared (a reset, DEALLOCATE or a pooler). Outside a transaction
    # nothing ran, so prepare it again. Inside one the transaction is already aborted.
    def exec_lost(statement, params)
      raise unless @pg.transaction_status == PG::PQTRANS_IDLE
      prepare(statement)
      @pg.exec_prepared(statement.pg_name, params, statement.format, statement.param_map)
    end
  end

  # Type information for one database, read from the catalog once per process.
  class Types
    @cache = {}

    def self.for(pg)
      LOCK.synchronize { @cache[[pg.host, pg.port, pg.db]] ||= new(pg) }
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
      columns = LOCK.synchronize do
        @not_null[table] ||= db.catalog(
          "SELECT attnum::text, attnotnull::text FROM pg_attribute WHERE attrelid = $1 AND attnum > 0", [table]
        ).to_h { |attnum, not_null| [attnum.to_i, not_null == "true"] }
      end
      columns.fetch(column, false)
    end
  end
end
