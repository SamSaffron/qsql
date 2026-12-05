# frozen_string_literal: true

module Q
  # One per PG::Connection. Knows which statements that backend has prepared.
  class DB
    attr_reader :pg, :types

    # prepare: false never creates named prepared statements. Every call is parsed and planned
    # again, which is what a transaction-pooling pgbouncer older than 1.21 needs.
    def initialize(pg, prepare: true)
      @pg = pg
      @prepare = prepare
      @types = Types.for(pg)
      @prepared = {}.compare_by_identity
    end

    # Run a compiled statement. The caller owns the result and must clear it.
    def exec(statement, params)
      result =
        if @prepare && !statement.custom_plan?
          @prepared[statement] ||= prepare(statement)
          @pg.exec_prepared(statement.pg_name, params, 0, statement.param_map)
        else
          @pg.exec_params(statement.sql, params, 0, statement.param_map)
        end
      result.type_map = statement.result_map
      result
    rescue PG::InvalidSqlStatementName
      # The connection was reset underneath us. Nothing ran, so preparing again is safe.
      raise if @retrying
      @prepared.clear
      begin
        @retrying = true
        exec(statement, params)
      ensure
        @retrying = false
      end
    end

    def transaction
      @pg.exec("BEGIN")
      value = yield
      @pg.exec("COMMIT")
      value
    rescue Exception
      @pg.exec("ROLLBACK")
      raise
    end

    private

    def prepare(statement)
      @pg.prepare(statement.pg_name, statement.sql)
      true
    end
  end

  # Type information for one database, read from the catalog once per process.
  class Types
    @cache = {}

    def self.for(pg)
      LOCK.synchronize { @cache[[pg.host, pg.port, pg.db]] ||= new(pg) }
    end

    attr_reader :results

    def initialize(pg)
      registry = PG::BasicTypeRegistry.new.register_default_types
      # Like mini_sql: a timestamp without time zone holds UTC.
      registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
      maps = PG::BasicTypeRegistry::CoderMapsBundle.new(pg, registry: registry)
      @encoders = maps.map_for(0, :encoder)
      @results = PG::BasicTypeMapForResults.new(maps)
      @names = maps.typenames_by_oid
      @not_null = {}
    end

    # nil when pg has no encoder for the type; the value is then sent with to_s.
    def encoder(oid) = @encoders.coder_by_oid(oid)

    # int4[] rather than PostgreSQL's internal _int4.
    def name(oid)
      name = @names.fetch(oid) { return "oid #{oid}" }
      name.start_with?("_") ? "#{name.delete_prefix('_')}[]" : name
    end

    # Is this table column declared NOT NULL? False for expressions (table 0).
    def not_null?(pg, table, column)
      return false if table.zero?
      columns = LOCK.synchronize do
        @not_null[table] ||= pg.exec_params(
          "SELECT attnum, attnotnull FROM pg_attribute WHERE attrelid = $1 AND attnum > 0", [table]
        ).to_h { |row| [row["attnum"].to_i, row["attnotnull"] == "t"] }
      end
      columns.fetch(column, false)
    end
  end
end
