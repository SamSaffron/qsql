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
      declare_fragment(name, sql, caller_locations(1, 1).first)
    end

    # Reuse a named read as {name}. Unmapped binds share their names with
    # the consumer. Pass binds: { viewer_id: :owner_id } to separate them.
    def subquery(name, statement, binds: {})
      declare_subquery(name, statement, binds, caller_locations(1, 1).first)
    end

    private

    def declare_fragment(name, sql, location)
      register_fragment(name, location) do |key, imports|
        unless String === sql
          raise DefinitionError, "#{qsql_source_location(location)}: fragment {#{key}} SQL must be a String"
        end
        expand(sql, location, strip: true, imports:)
      end
    end

    def declare_subquery(name, statement, binds, location)
      register_fragment(name, location) do |key, imports|
        reference = Subquery.new(key, statement, binds)
        imports << reference
        reference.sql
      rescue DefinitionError => e
        raise DefinitionError, "#{qsql_source_location(location)}: subquery {#{key}}: #{e.message}"
      end
    end

    def register_fragment(name, location)
      site = qsql_source_location(location)
      frag = Statement.parse_identifier(name, Statement::WORD_IDENTIFIER) or
        raise DefinitionError, "#{site}: fragment name #{name.inspect} must match /\\A\\w+\\z/"
      key = frag.name
      locations = (@q_fragment_locations ||= {})
      if (previous = locations[key])
        raise DefinitionError, "#{site}: fragment {#{key}} already declared at #{previous}; use a different name"
      end
      imports = []
      expanded = yield key, imports
      locations[key] = site
      (@q_imports ||= {})[key] = imports.uniq.freeze unless imports.empty?
      (@q_fragments ||= {})[key] = expanded
    end

    def define(arity, sql)
      location = caller_locations(2, 1).first
      unless String === sql
        raise DefinitionError, "#{qsql_source_location(location)}: SQL must be a String"
      end
      imports = []
      expanded = expand(sql, location, imports:)
      query = Query.new(self, arity, expanded, location, imports)
      Qsql.register(query)
      query
    end

    def expand(sql, location, strip: false, imports: [], bounded: false)
      expanded = SQL.expand(sql, @q_fragments ||= {}, strip:) do |name, size|
        imports.concat(@q_imports[name]) if @q_imports&.key?(name)
        # A short file can double the previous query at each declaration.
        check_expansion_size!(size) if bounded || !imports.empty?
      end
      check_expansion_size!(expanded.bytesize) if bounded || !imports.empty?
      expanded
    rescue DefinitionError => e
      raise DefinitionError, "#{qsql_source_location(location)}: #{e.message}"
    end

    def check_expansion_size!(size)
      raise DefinitionError, "expanded SQL exceeds #{Subquery::MAX_BYTES} bytes" if size > Subquery::MAX_BYTES
    end

    def qsql_source_location(location)
      "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
    end
  end
end
