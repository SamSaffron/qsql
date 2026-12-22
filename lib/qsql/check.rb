# frozen_string_literal: true

require "json"

module Qsql
  # Static verification: parse and describe statements, and plan optimizable SQL without executing it.
  # Runs against a development/staging database and only passes already-described single plannable
  # statements to EXPLAIN (GENERIC_PLAN).
  module Check
    Result = Struct.new(:name, :location, :status, :message, :sqlstate, :arity, :plan, :params, :columns, :cost, :sql, :keyed, :skip_if_empty, :writes, :coverage, :planned) do
      def to_h = super.merge(params: params&.map(&:to_h), columns: columns&.map(&:to_h)).compact
    end

    # seq_scan_rows: warn when a statement scans a table at least this big (from table statistics).
    # max_variants: check every combination of a query's optional parts, up to this many. Variants
    # compile on first use in the app, so this is where a broken combination is found before then.
    def self.run(db, queries = Qsql.queries, seq_scan_rows: 10_000, max_variants: 4096, strict: false)
      if queries.empty?
        return [coverage_gap(:empty, "coverage", nil, "no queries found; check the query paths", strict)]
      end

      queries.flat_map do |query|
        combos = query.combinations(max_variants)
        statements = combos ? combos.map { |parts| query.variant(*parts) } : query.known_statements
        results = statements.map { |statement| check(db, statement, seq_scan_rows) }
        next results if combos
        results << coverage_gap(:incomplete, query.name, query.location,
                                "incomplete coverage: more than #{max_variants} combinations of optional parts; checked the #{statements.size} named so far. " \
                                "Raise --max-variants N or QSQL_MAX_VARIANTS for exhaustive coverage", strict)
      rescue DefinitionError => e
        [Result.new(query.location, query.location, :fail, e.message)]
      end
    end

    def self.coverage_gap(kind, name, location, message, strict)
      result = Result.new(name, location, strict ? :fail : :warn, message)
      result.coverage = kind
      result
    end

    def self.check(db, statement, seq_scan_rows, dependencies: true)
      query = statement.query
      result = Result.new("(unnamed)", query.location, :ok, nil, nil, query.arity, statement.custom_plan? ? "custom" : "prepared")
      result.name = statement.label
      explain_offset = 0
      checking = statement
      verify_signature!(db, statement) { |source| checking = source }
      result.keyed, result.skip_if_empty = query.keyed, query.empty_bind
      result.params, result.columns, result.sql = statement.params, statement.columns, statement.sql
      result.writes = statement.write_reason
      # Associations and load plans are checked with the statement they hang off.
      if dependencies
        query.associations.each_value do |association|
          verify_signature!(db, association.child) { |source| checking = source }
          checking = statement
          LOCK.synchronize { association.compile!(statement) }
        end
        statement.plans.each { |plan| plan.compile!(db) }
      end
      raise DefinitionError, "multi-statement SQL is not supported" unless DB.single_statement?(statement.sql)
      unless plannable?(statement.sql)
        result.planned = false
        result.message = "described, not planned (utility statement)"
        return result
      end
      explain_offset = Schema::EXPLAIN_PREFIX.length
      plan = JSON.parse(db.catalog("#{Schema::EXPLAIN_PREFIX}#{statement.sql}")[0][0])[0]["Plan"]
      explain_offset = 0
      result.planned = true
      result.cost = plan["Total Cost"]
      warnings = [shadow_warning(statement), star_warning(db, statement)].compact
      result.status, result.message = :warn, warnings.join("; ") unless warnings.empty?
      # A custom_plan query is planned with real values on each call, so its generic plan says little.
      return result if statement.custom_plan?
      scans = seq_scans(plan).uniq.map { |table| [table.last, table_rows(db, table)] }.select { |_, rows| rows >= seq_scan_rows }
      unless scans.empty?
        result.status = :warn
        message = "seq scan on #{scans.map { |table, rows| "#{table} (~#{rows} rows)" }.join(', ')}"
        result.message = [result.message, message].compact.join("; ")
      end
      result
    rescue PG::Error => e
      offset = explain_offset.nonzero? || e.instance_variable_get(:@qsql_sql_offset).to_i
      result.status, result.message = :fail, explain(checking.sql, e, offset:)
      result.message = "#{checking.label} (#{checking.query.location}): #{result.message}" unless checking.equal?(statement)
      result.sql = checking.sql
      result.sqlstate = e.result&.error_field(PG::Result::PG_DIAG_SQLSTATE)
      result
    rescue SchemaMismatch => e
      result.status, result.message, result.sql = :fail, e.message, statement.sql
      result
    rescue DefinitionError => e
      result.status, result.message = :fail, e.message.sub(/\A.*?\): /, "")
      result
    end

    # Verify the process-wide compiled signatures on the audit connection. A cold compile
    # can lend us its Describe result even if another thread installed the signatures.
    def self.verify_signature!(db, statement, seen = {}, &checking)
      return if seen[statement]
      seen[statement] = true
      statement.query.subqueries_for(statement.parts).each do |ref|
        verify_signature!(db, ref.statement, seen, &checking)
      end
      checking&.call(statement)
      statement.compile!(db) do |fresh|
        return verify_described_signature!(db, statement, fresh)
      end
      described = db.describe(statement.sql)
      verify_described_signature!(db, statement, described)
    ensure
      described&.clear
    end

    def self.verify_described_signature!(db, statement, described)
      db.check_signature!(statement, described)
      found = described.nparams.times.map { |i| db.result_types.identity(described.paramtype(i)) }
      return if found == statement.param_signature

      expected = statement.param_signature.each_with_index.map do |type, i|
        param = statement.params[i]
        ":#{param.name} #{Integer === type ? param.type : type}"
      end
      actual = found.each_with_index.map do |type, i|
        param = statement.params[i]
        name = param ? ":#{param.name}" : "$#{i + 1}"
        "#{name} #{Integer === type ? db.types.name(type) : type}"
      end
      raise SchemaMismatch, "#{statement.label} bind signature mismatch: expected (#{expected.join(', ')}), got (#{actual.join(', ')})"
    end
    private_class_method :verify_described_signature!

    PLANNABLE_HEADS = %w[select values table with insert update delete merge].to_set.freeze
    private_constant :PLANNABLE_HEADS

    # Only prefix single optimizable statements with EXPLAIN. Utility commands and
    # multi-statement SQL must never be passed to EXPLAIN or executed to discover their effect.
    def self.plannable?(sql)
      head = nil
      seen_semi = false
      SQL.each_token(sql) do |kind, start, stop|
        return false if kind == :unterminated
        next if kind == :space || kind == :line || kind == :block

        if kind == :punct && stop - start == 1 && sql.getbyte(start) == 59 # ';'
          return false unless head
          seen_semi = true
          next
        end
        return false if seen_semi
        next if head

        next if kind == :punct && stop - start == 1 && sql.getbyte(start) == 40 # '('
        return false unless kind == :word
        word = sql.byteslice(start, stop - start).downcase(:ascii)
        return false unless PLANNABLE_HEADS.include?(word)
        head = word
      end
      !head.nil?
    rescue DefinitionError
      false
    end

    # A WITH in the consumer can silently change what a permission query reads.
    # Look for simple unquoted names, not general SQL scope resolution. Exclude
    # references to a source's own CTEs, which are also in the expanded text.
    CTE_NAME = /(?:\bwith\s+(?:recursive\s+)?|,\s*)([a-z_][\w$]*)\s*(?:\([^()]*\)\s*)?as\s*(?:(?:not\s+)?materialized\s*)?\(/
    RELATION = /\b(?:from|join|table)\s+([a-z_][\w$]*+)(?!\s*[.(])/
    private_constant :CTE_NAME, :RELATION

    def self.shadow_warning(statement)
      imports = statement.query.subqueries_for(statement.parts)
      return if imports.empty?
      code = SQL.code(statement.sql).downcase(:ascii)
      return unless code.match?(/\bwith\b/)
      ctes = code.scan(CTE_NAME).flatten
      return if ctes.empty?
      warnings = imports.filter_map do |ref|
        source = SQL.code(ref.sql).downcase(:ascii)
        names = (source.scan(RELATION).flatten & ctes) - source.scan(CTE_NAME).flatten
        next if names.empty?
        "CTE may shadow #{names.join(', ')} in subquery {#{ref.name}}; rename the CTE or schema-qualify the table"
      end
      warnings.join("; ") unless warnings.empty?
    end
    private_class_method :shadow_warning

    # Tables (not PostgreSQL's own) whose columns are all in a result.
    WHOLE_TABLES = <<~SQL
      SELECT a.attrelid::pg_catalog.regclass::text
      FROM pg_catalog.pg_attribute a
      LEFT JOIN unnest($1::oid[], $2::int[]) AS used(relid, attnum) ON used.relid = a.attrelid AND used.attnum = a.attnum
      WHERE a.attrelid = ANY($1::oid[]) AND a.attrelid >= 16384 AND a.attnum > 0 AND NOT a.attisdropped
      GROUP BY a.attrelid HAVING bool_and(used.relid IS NOT NULL)
      ORDER BY 1
    SQL
    private_constant :WHOLE_TABLES

    # A star over a table lets a migration change this result under processes that already compiled it.
    # One over a CTE or function with its own column list doesn't, so ask where the columns come from.
    def self.star_warning(db, statement)
      return if statement.columns.empty? || statement.query.hydrated? || !SQL.result_star?(statement.sql)
      described = db.describe(statement.sql)
      sources = Array.new(described.nfields) { |i| [described.ftable(i), described.ftablecol(i)] }
      encoder = PG::TextEncoder::Array.new
      tables = db.catalog(WHOLE_TABLES, sources.transpose.map { |list| encoder.encode(list) }).flatten
      return if tables.empty?
      "* returns every column of #{tables.join(', ')}, so a migration can change it under running processes; " \
        "list the columns unless Active Record needs complete rows"
    ensure
      described&.clear
    end
    private_class_method :star_warning

    def self.seq_scans(node)
      here = node["Node Type"] == "Seq Scan" ? [[node["Schema"], node["Relation Name"]]] : []
      here + (node["Plans"] || []).flat_map { |child| seq_scans(child) }
    end

    def self.table_rows(db, table)
      db.catalog(<<~SQL, table).dig(0, 0).to_i
        SELECT c.reltuples::bigint FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = $2
      SQL
    end

    # PostgreSQL's message, its hint, and the SQL line it points at.
    def self.explain(sql, error, offset: 0)
      result = error.result
      return error.message.lines.first.to_s.strip if !result || (result.respond_to?(:cleared?) && result.cleared?)
      message = result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY) || error.message.lines.first.to_s.strip
      hint = result.error_field(PG::Result::PG_DIAG_MESSAGE_HINT)
      position = result.error_field(PG::Result::PG_DIAG_STATEMENT_POSITION)
      if sql && position
        pos = position.to_i - offset
        if pos.positive?
          line = sql[0, pos - 1].count("\n")
          source_line = sql.lines[line]
        end
      end
      text = +message
      text << ". #{hint}" if hint
      text << "\n       #{source_line.sub(%r{\A/\* .*? \*/ }, '').strip}" if source_line
      text
    end

    def self.text(results)
      results.map do |r|
        signature = "(#{r.params.map { |p| "#{p.name} #{p.type}" }.join(', ')}) -> #{returns(r)}" if r.params
        ["#{r.status.to_s.ljust(4)} #{r.name}  #{signature}".rstrip, ("     #{[r.location, r.message].compact.join(': ')}" if r.message)].compact.join("\n")
      end.join("\n")
    end

    # What the call returns. A ? marks a value that can be nil.
    def self.returns(result)
      columns = result.columns.map { |c| "#{c.name} #{c.type}#{'?' if c.nullable}" }
      if result.keyed
        mode, name = result.keyed
        key = columns[result.columns.index { |column| column.name == name }]
        row = "{#{columns.join(', ')}}"
        return "#{key} => #{mode == :group ? "[#{row}]" : row} (Hash)"
      end
      case result.arity
      when :many   then "[{#{columns.join(', ')}}]"
      when :one    then "{#{columns.join(', ')}} or nil"
      when :tuples then "[[#{columns.join(', ')}]]"
      when :column then "[#{columns.first}]"
      when :value  then "#{columns.first.delete_suffix('?')} or nil"
      when :exec   then "rows affected"
      end
    end

    def self.json(results) = JSON.pretty_generate(results.map(&:to_h))
  end
end
