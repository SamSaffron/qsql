# frozen_string_literal: true

require "json"

module Qsql
  # Inspect one resolved query, variant, load plan, hydration or row projection
  # either against PostgreSQL or offline (--sql-only).
  module Show
    def self.hydration?(target)
      Kernel === target && Kernel.instance_method(:respond_to?).bind_call(target, :qsql_hydration_details)
    end

    def self.json(payload) = JSON.pretty_generate(payload)

    def self.error_payload(code, message, name: nil, sql_only: false, sqlstate: nil, errors: nil)
      error = { code: code.to_s, message:, sqlstate:, errors: }.compact
      { kind: "error", name:, status: "fail", sql_only: !!sql_only, error: }.compact
    end

    def self.payload(db, name, target)
      node, error = inspect_target(db, name, target)
      result = {}
      node.each do |key, value|
        result[key] = value
        result[:sql_only] = db.nil? if key == :status
      end
      result[:error] = error if error
      result
    end

    # Offline SQL and bind expansion shared by text and JSON --sql-only output.
    def self.sql_only_statement(statement)
      label = statement.label
      body, names = SQL.number_binds(statement.query.sql_for(statement.parts))
      {
        label:,
        body:,
        sql: "/* #{label} */ #{body}",
        names:,
        writes: SQL.write_reason(body)
      }
    rescue DefinitionError => e
      { label:, error: e }
    end

    def self.inspect_target(db, name, target)
      case target
      when Statement then inspect_statement(db, target)
      when Plan then inspect_plan(db, name, target)
      else
        raise DefinitionError, "#{name} is not a qsql query, plan or hydration" unless hydration?(target)
        inspect_hydration(db, name, target.qsql_hydration_details)
      end
    end
    private_class_method :inspect_target

    def self.inspect_statement(db, statement)
      return inspect_sql_only_statement(statement) unless db

      result = Check.check(db, statement, Float::INFINITY, dependencies: false)
      base = result.to_h
      node = {
        kind: "statement",
        name: base[:name],
        status: base[:status].to_s,
        query: query_name(statement),
        parts: statement.parts.map(&:to_s),
        location: base[:location],
        arity: base[:arity]&.to_s,
        plan: base[:plan],
        params: base[:params]&.map { |p| { name: p[:name].to_s, type: p[:type] } },
        binds: result.params&.each_with_index&.map { |p, i| { name: p.name.to_s, position: i + 1 } },
        columns: base[:columns],
        keyed: base[:keyed]&.map(&:to_s),
        skip_if_empty: base[:skip_if_empty]&.to_s,
        writes: base[:writes],
        cost: base[:cost],
        planned: base[:planned],
        message: base[:message],
        sqlstate: base[:sqlstate],
        sql: base[:sql],
        row_source: (statement.query.row_source if result.status != :fail && statement.query.row_source)
      }.compact
      error = { code: "check_failed", message: result.message, sqlstate: result.sqlstate }.compact if result.status == :fail
      [node, error]
    end
    private_class_method :inspect_statement

    def self.inspect_sql_only_statement(statement)
      expanded = sql_only_statement(statement)
      query = statement.query
      err = expanded[:error]
      node = {
        kind: "statement",
        name: expanded[:label] || "(unnamed)",
        status: err ? "fail" : "ok",
        query: query_name(statement),
        parts: statement.parts.map(&:to_s),
        location: query.location,
        arity: query.arity.to_s,
        plan: statement.custom_plan? ? "custom" : "prepared",
        binds: expanded[:names]&.each_with_index&.map { |n, i| { name: n.to_s, position: i + 1 } },
        keyed: query.keyed&.map(&:to_s),
        skip_if_empty: query.empty_bind&.to_s,
        writes: expanded[:writes],
        message: err&.message,
        sql: expanded[:sql]
      }.compact
      error = { code: "definition_error", message: err.message } if err
      [node, error]
    end
    private_class_method :inspect_sql_only_statement

    def self.inspect_plan(db, name, plan)
      parent, parent_error = inspect_statement(db, plan.statement)
      children = plan.associations.map { |association| inspect_statement(db, association.child) }
      first_error = parent_error || children.find { |_, err| err }&.last
      compile_error = nil
      if !first_error && db
        begin
          plan.compile!(db)
        rescue DefinitionError => e
          compile_error = e
        end
      end
      compiled = !!(db && !first_error && !compile_error)
      associations = plan.associations.zip(children).map do |a, (child, _)|
        {
          name: a.name.to_s,
          key: a.key.to_s,
          foreign_key: a.foreign_key.to_s,
          bind: a.bind&.to_s,
          pluck: a.pluck&.to_s,
          forwarded: compiled ? a.forwarded.map(&:to_s) : nil,
          child:
        }
      end
      error = compile_error ? { code: "definition_error", message: compile_error.message } : first_error
      node = {
        kind: "plan",
        name:,
        status: error ? "fail" : "ok",
        parent:,
        associations:
      }
      node[:message] = compile_error.message if compile_error
      [node, error]
    end
    private_class_method :inspect_plan

    def self.inspect_hydration(db, name, details)
      kind = details[:kind] == :projection ? "projection" : "hydration"
      source, error = inspect_target(db, name, details.fetch(:source))
      node = {
        kind:,
        name:,
        status: source[:status],
        model: details.fetch(:model_name),
        columns: stringify_columns(details.fetch(:columns))
      }
      if kind == "hydration"
        node[:association_mappings] = details.fetch(:associations).map do |qsql_name, (rails_name, aliases)|
          {
            qsql: qsql_name.to_s,
            rails: rails_name.to_s,
            columns: stringify_columns(aliases)
          }
        end
      end
      node[:source] = source
      [node, error]
    end
    private_class_method :inspect_hydration

    def self.query_name(statement)
      statement.query.name
    rescue DefinitionError
      nil
    end
    private_class_method :query_name

    def self.stringify_columns(columns)
      return {} unless columns && !columns.empty?
      columns.to_h { |key, value| [key.to_s, value.to_s] }
    end
    private_class_method :stringify_columns
  end
end
