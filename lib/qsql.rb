# frozen_string_literal: true

require "pg"
require "monitor"

# Q: named SQL statements, compiled once against the live schema.
# Per call it encodes binds, runs a prepared statement and builds rows. Nothing else.
module Q
  class Error < StandardError; end
  # A query definition is wrong. Raised at load, boot or check time, never per request.
  class DefinitionError < Error; end
  # An association was read without being loaded.
  class NotLoaded < Error; end

  LOCK = Monitor.new
  @queries = []

  class << self
    # Every query defined so far, in definition order.
    attr_reader :queries

    # Wrap a PG::Connection. Returns the same Q::DB for the same connection.
    def connect(pg, prepare: true)
      pg.instance_variable_get(:@q_db) || pg.instance_variable_set(:@q_db, DB.new(pg, prepare: prepare))
    end

    # pg's integer encoder turns "12abc" into 12 and "abc" into 0. Integer binds go through here
    # instead: an Integer, nil or a string of digits is accepted and anything else raises.
    def int(name, value)
      case value
      when Integer, nil then value
      when /\A-?\d+\z/ then value.to_i
      else raise ArgumentError, "bind :#{name} expects an integer, got #{value.inspect}"
      end
    end

    def ints(name, values)
      return values if values.nil? || values.all?(Integer)
      values.map { |value| int(name, value) }
    end

    # Compile every statement. Call once at boot so no request pays for it.
    def boot!(db)
      @queries.each do |query|
        query.all_statements.each do |statement|
          statement.compile!(db)
          statement.plans.each { |plan| plan.compile!(db) }
        end
      end
      self
    end
  end
end

require_relative "qsql/version"
require_relative "qsql/db"
require_relative "qsql/sql"
require_relative "qsql/statement"
require_relative "qsql/row"
require_relative "qsql/association"
require_relative "qsql/queries"
require_relative "qsql/check"
