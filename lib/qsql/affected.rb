# frozen_string_literal: true

module Qsql
  # Parse and rewrite acquire relation locks even when the optimizer would
  # remove the scan. Runs against a development/staging database using an unnamed
  # Describe (extended protocol), which never executes the user's statement.
  module Affected
    SCOPE = "Parse/rewrite locks only; excludes runtime dependencies such as triggers and dynamic SQL."

    # Resolve once, outside the probe transactions. Neither the table name nor
    # any user-provided identifier is interpolated into SQL.
    RESOLVE = <<~SQL
      SELECT c.oid, c.oid::pg_catalog.regclass::text
      FROM pg_catalog.pg_class c
      WHERE c.oid = pg_catalog.to_regclass($1) AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
        AND c.relnamespace <> 'pg_catalog'::pg_catalog.regnamespace
    SQL
    LOCKED = <<~SQL
      SELECT 1 FROM pg_catalog.pg_locks
      WHERE pid = pg_catalog.pg_backend_pid() AND locktype = 'relation'
        AND relation = $1::oid AND granted LIMIT 1
    SQL

    def self.run(db, inputs, table:, max_variants:, json:, out:)
      errors = inputs.errors.dup
      matches = []
      oid, relation = db ? resolve(db, table, errors) : [nil, table]
      if oid
        if inputs.queries.empty? && errors.empty?
          errors << Check::Result.new("coverage", nil, :fail, "no queries found; check the query paths")
        end
        inputs.queries.each do |query|
          statements(query, max_variants, errors).each do |statement|
            name = statement.label
            matches << { name:, location: query.location } if references?(db, statement, oid)
          rescue PG::ServerError, DefinitionError => e
            errors << Check::Result.new(name || "(unnamed)", query.location, :fail, e.message.lines.first.strip)
          end
        rescue DefinitionError => e
          errors << Check::Result.new("(unnamed)", query.location, :fail, e.message)
        end
      end

      if json
        out.puts JSON.pretty_generate(table: relation, scope: SCOPE, matches:, errors: errors.map(&:to_h))
      else
        out.puts "#{relation}: #{matches.size} matches. #{SCOPE}"
        matches.each { |match| out.puts "#{match[:name]}  #{match[:location]}" }
        out.puts Check.text(errors) unless errors.empty?
      end
      errors.empty? ? 0 : 1
    end

    def self.resolve(db, table, errors)
      db.catalog(RESOLVE, [table]).first || raise(DefinitionError, "expected a non-catalog table or view; check the schema and search_path")
    rescue PG::ServerError, DefinitionError => e
      errors << Check::Result.new(table, nil, :fail, e.message.lines.first.strip)
      [nil, table]
    end
    private_class_method :resolve

    def self.statements(query, limit, errors)
      parts = query.combinations(limit)
      return parts.map { |selection| query.variant(*selection) } if parts

      errors << Check::Result.new(query.name, query.location, :fail, "incomplete coverage; raise --max-variants above #{limit}")
      query.known_statements
    end
    private_class_method :statements

    def self.references?(db, statement, oid)
      sql, = SQL.number_binds(statement.query.sql_for(statement.parts))
      raise DefinitionError, "multi-statement SQL not analyzed" unless DB.single_statement?(sql)
      raise DefinitionError, "utility statement not analyzed" unless Check.plannable?(sql)

      # A new transaction per variant prevents earlier locks contaminating a
      # later result. Never rely on backend affinity between transactions.
      db.transaction do
        db.describe(sql).clear
        !db.catalog(LOCKED, [oid]).empty?
      end
    end
    private_class_method :references?
  end
end
