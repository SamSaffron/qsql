# frozen_string_literal: true

require "pg"
require "monitor"

# Named SQL statements, compiled once against the live schema.
# Per call it encodes binds, runs a prepared statement and builds rows. Nothing else.
module Qsql
  class Error < StandardError; end
  # A query definition is wrong. Raised at load, boot or check time, never per request.
  class DefinitionError < Error; end
  # An association was read without being loaded.
  class NotLoaded < Error; end
  # A database returned different columns than the statement was compiled for.
  class SchemaMismatch < Error; end
  # Integer coercion raises this before a generated query call adds its label and location.
  class InvalidBind < ArgumentError; end

  LOCK = Monitor.new
  @queries = []

  class << self
    attr_accessor :source, :direct_source

    # Friendlier errors for callers (named missing/unknown binds) at a small per-call cost.
    # On by default except in production; set before queries compile (Rails: config.qsql.diagnostics).
    attr_writer :diagnostics
    def diagnostics
      return @diagnostics unless @diagnostics.nil?
      @diagnostics = ENV.fetch("QSQL_DIAGNOSTICS") { (ENV["RAILS_ENV"] || ENV["RACK_ENV"]) == "production" ? "0" : "1" } != "0"
    end

    # The source owns the connection for the block (e.g. a Pool or a Rails lease).
    def with(&block)
      source = @source or raise Error, "no connection source; set Qsql.source or use Qsql.connect(pg)"
      source.with(&block)
    end

    # Every query defined so far, in definition order. When a file is loaded again (code reloading),
    # the new definition of a name replaces the old one.
    def queries
      LOCK.synchronize do
        named = @queries.select { |query| query.name rescue false }
        @queries = @queries - named + named.reverse.uniq(&:name).reverse
        @queries.dup.freeze
      end
    end

    def register(query) = LOCK.synchronize { @queries << query }

    def unregister(&block)
      LOCK.synchronize { @queries.delete_if(&block) }
    end

    def replace_queries(list)
      LOCK.synchronize { @queries = list.dup }
    end

    # Wrap a PG::Connection. Returns the same Qsql::DB for the same connection.
    def connect(pg, prepare: true, max_prepared: DB::MAX_PREPARED, pooler: :auto)
      db = pg.instance_variable_get(:@q_db)
      unless db
        candidate = DB.new(pg, prepare:, max_prepared:, pooler:)
        db = LOCK.synchronize { pg.instance_variable_get(:@q_db) || pg.instance_variable_set(:@q_db, candidate) }
      end
      db.prepare? == prepare && db.max_prepared == max_prepared && db.pooler_setting == pooler or
        raise ArgumentError, "this connection is already wrapped with prepare: #{db.prepare?}, max_prepared: #{db.max_prepared}, pooler: #{db.pooler_setting.inspect}"
      db
    end

    # pg's integer encoder turns "12abc" into 12 and "abc" into 0. Integer binds go through here
    # instead: an Integer, nil or a string of digits is accepted and anything else raises.
    def int(name, value)
      return value if Integer === value || value.nil?
      if String === value
        str = value.instance_of?(String) ? value : String.new(value)
        return str.to_i if str.encoding.ascii_compatible? && str.ascii_only? && str.match?(/\A-?\d+\z/)
      end
      raise InvalidBind, "bind :#{name} expects an integer, got #{value.class}"
    end

    # Integer array binds are 1-D only; nested arrays (e.g. [[1, 2]]) raise InvalidBind because
    # elements are validated as scalar integers.
    def ints(name, values)
      return values if values.nil?
      if values.instance_of?(Array)
        return values if values.all?(Integer)
        return values.map { |value| int(name, value) }
      end
      Array === values or raise InvalidBind, "bind :#{name} expects an array of integers, got #{values.class}"
      copy = Array.new(values)
      copy.all?(Integer) ? copy : copy.map { |value| int(name, value) }
    end

    # Pipeline path: encode bind values into frozen plain wire Strings (or nil) at enqueue time so
    # mutating caller objects (Strings, Hashes, nested Arrays, custom objects) before send cannot
    # change what is transmitted.
    def wire_string(value)
      return nil if value.nil?
      raw = String === value ? value : value.to_s
      if raw.instance_of?(String)
        return raw if raw.frozen?
        copy = raw.dup
      else
        copy = String.new(raw)
      end
      copy.force_encoding(Encoding::UTF_8) if copy.encoding == Encoding::US_ASCII
      copy.freeze
    end

    def wire_encode_utf8(coder, value)
      return nil if value.nil?
      encoded = coder.encode(value, Encoding::UTF_8)
      return nil if encoded.nil?
      if encoded.instance_of?(String)
        return encoded if encoded.frozen?
        copy = encoded.equal?(value) ? encoded.dup : encoded
      else
        copy = String.new(encoded)
      end
      copy.force_encoding(Encoding::UTF_8) if copy.encoding == Encoding::US_ASCII
      copy.freeze
    end

    def wire_encode_simple(coder, value)
      return nil if value.nil?
      encoded = coder.encode(value)
      return nil if encoded.nil?
      converted = false
      unless String === encoded
        encoded = String.try_convert(encoded) or
          raise TypeError, "no implicit conversion of #{encoded.class} into String"
        converted = true
      end
      if encoded.instance_of?(String)
        return encoded if encoded.frozen?
        copy = (converted || encoded.equal?(value)) ? encoded.dup : encoded
      else
        copy = String.new(encoded)
      end
      copy.force_encoding(Encoding::UTF_8) if copy.encoding == Encoding::US_ASCII
      copy.freeze
    end

    # Compile every query and every variant named so far. Call once at boot. Other variants compile
    # on their first call, once per process; nothing is prepared on the server until it is used.
    def boot!(db = nil)
      return with { |leased| boot!(leased) } unless db
      queries.each do |query|
        query.known_statements.each do |statement|
          statement.compile!(db)
          statement.plans.each { |plan| plan.compile!(db) }
        end
      end
      self
    end
  end
end

require_relative "qsql/version"
require_relative "qsql/instrumentation"
require_relative "qsql/db"
require_relative "qsql/layout"
require_relative "qsql/pipeline"
require_relative "qsql/pool"
require_relative "qsql/sql"
require_relative "qsql/statement"
require_relative "qsql/invocation"
require_relative "qsql/row"
require_relative "qsql/association"
require_relative "qsql/subquery"
require_relative "qsql/queries"
require_relative "qsql/check"
