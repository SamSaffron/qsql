# frozen_string_literal: true

module Q
  # `extend Q::Queries` in a module, then assign each query to a constant:
  #
  #   Latest = many <<~SQL
  #     SELECT id, title FROM topics ORDER BY id DESC LIMIT :limit
  #   SQL
  module Queries
    # Rows as generated objects.
    def many(sql) = define(:many, sql)

    # The first row or nil.
    def one(sql) = define(:one, sql)

    # Rows as plain Arrays, with no row objects. The floor, for bulk reads.
    def tuples(sql) = define(:tuples, sql)

    # The first column of every row, as an Array.
    def column(sql) = define(:column, sql)

    # The first column of the first row, or nil.
    def value(sql) = define(:value, sql)

    # The number of rows a write affected.
    def exec(sql) = define(:exec, sql)

    # Static SQL shared between queries. Reference it as {name}; it is inlined at definition.
    def fragment(name, sql)
      (@q_fragments ||= {})[name.to_s] = sql.strip
    end

    private

    def define(arity, sql)
      location = caller_locations(2, 1).first
      sql = sql.gsub(/\{(\w+)\}/) { (@q_fragments ||= {}).fetch($1) { $& } }
      query = Query.new(self, arity, sql, location)
      LOCK.synchronize { Q.queries << query }
      query
    end
  end
end
