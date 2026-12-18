# frozen_string_literal: true

module Qsql
  # `extend Qsql::Queries` in a module, then assign each query to a constant:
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

    # Static SQL shared between queries. Reference it as {name}; it is inlined when the query is defined.
    def fragment(name, sql)
      location = caller_locations(1, 1).first
      site = qsql_source_location(location)
      frag = Statement.parse_identifier(name, Statement::WORD_IDENTIFIER) or
        raise DefinitionError, "#{site}: fragment name #{name.inspect} must match /\\A\\w+\\z/"
      key = frag.name
      unless String === sql
        raise DefinitionError, "#{site}: fragment {#{key}} SQL must be a String"
      end
      locations = (@q_fragment_locations ||= {})
      if (previous = locations[key])
        raise DefinitionError, "#{site}: fragment {#{key}} already declared at #{previous}; use a different name"
      end
      expanded = expand(sql, location, strip: true)
      locations[key] = site
      @q_fragments[key] = expanded
    end

    private

    def define(arity, sql)
      location = caller_locations(2, 1).first
      unless String === sql
        raise DefinitionError, "#{qsql_source_location(location)}: SQL must be a String"
      end
      query = Query.new(self, arity, expand(sql, location), location)
      Qsql.register(query)
      query
    end

    def expand(sql, location, strip: false)
      SQL.expand(sql, @q_fragments ||= {}, strip:)
    rescue DefinitionError => e
      raise DefinitionError, "#{qsql_source_location(location)}: #{e.message}"
    end

    def qsql_source_location(location)
      "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
    end
  end
end
