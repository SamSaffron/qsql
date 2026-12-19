# frozen_string_literal: true

require "qsql/migrate"

module Qsql
  # Try the mechanical port, not the inspector's more speculative suggestions
  # (e.g. DB.query_single must still expose a multi-column contract mismatch).
  module MigrationCheck
    class Candidate < Query
      Site = Data.define(:path, :lineno) { alias absolute_path path }
      attr_reader :name

      def initialize(call, arity)
        @name = call.label.freeze
        super(nil, arity, SQL.expand(call.static_sql, {}), Site.new(call.file, call.line))
      end
    end
    private_constant :Candidate

    def self.run(paths, out:, seq_scan_rows:, json: false, database: nil)
      report = Migrate.inventory(paths)
      errors = report.errors.dup
      skipped, candidates, checks = [], [], []
      report.calls.each do |call|
        next unless call.sql && (arity = Migrate::METHODS.fetch(call.db_method).last)
        if call.static_sql && Check.plannable?(call.static_sql)
          candidates << [call, arity.to_sym]
        else
          reason = call.static_sql ? "not a single plannable statement" : call.sql[:reason] || "#{call.sql_kind} SQL"
          skipped << site(call).merge(reason:)
        end
      end
      if errors.empty? && candidates.empty?
        errors << { message: "no static, plannable DB calls found" }
      elsif errors.empty?
        url = database || ENV["DATABASE_URL"]
        begin
          pg = url ? PG.connect(url) : PG.connect
          db = Qsql.connect(pg)
        rescue PG::Error
          errors << { message: "could not connect to PostgreSQL; check --database, DATABASE_URL and PG* variables" }
        rescue Qsql::Error => e
          errors << { message: e.message }
        else
          candidates.each { |call, arity| checks << check(db, call, arity, seq_scan_rows) }
        ensure
          pg&.close
        end
      end
      summary = {
        checked: checks.size, failed: checks.count { |r| r[:status] == :fail }, skipped: skipped.size,
        warnings: checks.sum { |r| r[:warnings].size + (r[:status] == :warn ? 1 : 0) }, errors: errors.size
      }
      result = { summary:, checks:, skipped:, errors: }
      out.puts json ? JSON.pretty_generate(result) : text(result)
      errors.empty? && summary[:failed].zero? ? 0 : 1
    end

    def self.site(call)
      { file: call.file, line: call.line, column: call.column, location: call.location, call: call.label, enclosing: call.enclosing }
    end
    private_class_method :site

    def self.check(db, call, arity, seq_scan_rows)
      info = site(call).merge(arity:, warnings: call.to_h[:warnings])
      result = Check.check(db, Candidate.new(call, arity), seq_scan_rows)
      info.merge(result.to_h.except(:sql, :name))
    rescue DefinitionError => e
      info.merge(status: :fail, message: e.message)
    end
    private_class_method :check

    def self.text(result)
      lines = []
      result[:checks].each do |r|
        params = r[:params]&.map { |p| ":#{p[:name]} #{p[:type]}" }&.join(", ")
        signature = "(#{params})" if params
        lines << "#{r[:status]} #{r[:location]}  #{r[:call]} -> #{r[:arity]}#{signature}"
        lines << "  #{r[:message]}" if r[:message]
        r[:warnings].each { |w| lines << "  #{w[:code]}: #{w[:message]}" }
      end
      result[:skipped].each { |s| lines << "skip #{s[:location]}  #{s[:call]}: #{s[:reason]}" }
      result[:errors].each { |e| lines << "error: #{[e[:file], e[:line], e[:message]].compact.join(': ')}" }
      lines << result[:summary].map { |name, n| "#{n} #{name}" }.join(", ")
      lines.join("\n").gsub(/[\u0000-\u0008\u000B-\u001F\u007F]/) { |c| format("\\x%02X", c.ord) }
    end
    private_class_method :text
  end
end
