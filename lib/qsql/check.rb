# frozen_string_literal: true

require "json"

module Q
  # Static verification: prepare, describe and plan every statement. No binds, no rows touched.
  module Check
    Result = Struct.new(:name, :location, :status, :message, :arity, :params, :columns, :cost, :plan, :sql) do
      def to_h
        super.merge(params: params&.map(&:to_h), columns: columns&.map(&:to_h)).compact
      end
    end

    # seq_scan_rows: warn when a statement scans a table at least this big (from table statistics).
    def self.run(db, queries = Q.queries, seq_scan_rows: 10_000)
      queries.flat_map do |query|
        statements(query).map { |statement| check(db, statement, seq_scan_rows) }
      end
    end

    def self.statements(query)
      query.all_statements
    rescue DefinitionError => e
      [query].tap { |list| list.first.define_singleton_method(:compile!) { |_db| raise e } }
    end

    def self.check(db, statement, seq_scan_rows)
      result = Result.new(nil, statement.query.location, :ok, nil, statement.query.arity)
      result.name = statement.label
      statement.compile!(db)
      statement.plans.each { |plan| plan.compile!(db) }
      result.params, result.columns, result.sql = statement.params, statement.columns, statement.sql
      result.plan = statement.custom_plan? ? "custom" : "prepared"
      plan = JSON.parse(db.pg.exec("EXPLAIN (GENERIC_PLAN, FORMAT JSON) #{statement.sql}").getvalue(0, 0))[0]["Plan"]
      result.cost = plan["Total Cost"]
      scans = seq_scans(plan).uniq.map { |table| [table, table_rows(db, table)] }.select { |_, rows| rows >= seq_scan_rows }
      unless scans.empty?
        result.status = :warn
        result.message = "seq scan on #{scans.map { |table, rows| "#{table} (~#{rows} rows)" }.join(', ')}"
      end
      result
    rescue PG::Error => e
      result.status, result.message = :fail, explain(statement.sql, e)
      result
    rescue DefinitionError => e
      result.status, result.message = :fail, e.message.sub(/\A.*?\): /, "")
      result
    end

    def self.seq_scans(node)
      here = node["Node Type"] == "Seq Scan" ? [node["Relation Name"]] : []
      here + (node["Plans"] || []).flat_map { |child| seq_scans(child) }
    end

    def self.table_rows(db, table)
      db.pg.exec_params("SELECT reltuples::bigint FROM pg_class WHERE oid = $1::regclass", [table]).getvalue(0, 0).to_i
    end

    # PostgreSQL's message, its hint, and the SQL line it points at.
    def self.explain(sql, error)
      result = error.result or return error.message.lines.first.strip
      message = result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY)
      hint = result.error_field(PG::Result::PG_DIAG_MESSAGE_HINT)
      position = result.error_field(PG::Result::PG_DIAG_STATEMENT_POSITION)
      line = sql[0, position.to_i].count("\n") if sql && position
      text = +message
      text << ". #{hint}" if hint
      text << "\n       #{sql.lines[line].sub(%r{\A/\* .*? \*/ }, '').strip}" if line
      text
    end

    def self.text(results)
      results.map do |r|
        signature = "(#{r.params.map { |p| "#{p.name} #{p.type}" }.join(', ')}) -> #{returns(r)}" if r.params
        ["#{r.status.to_s.ljust(4)} #{r.name}  #{signature}".rstrip, ("     #{r.location}: #{r.message}" if r.message)].compact.join("\n")
      end.join("\n")
    end

    def self.returns(result)
      columns = result.columns.map { |c| "#{c.name} #{c.type}#{'?' if c.nullable}" }
      case result.arity
      when :many   then "[{#{columns.join(', ')}}]"
      when :one    then "{#{columns.join(', ')}} or nil"
      when :tuples then "[[#{columns.join(', ')}]]"
      when :column then "[#{columns.first}]"
      when :value  then columns.first.to_s
      when :exec   then "rows affected"
      end
    end

    def self.json(results) = JSON.pretty_generate(results.map(&:to_h))
  end
end
