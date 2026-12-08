# frozen_string_literal: true

require "optparse"
require "qsql"

module Qsql
  module CLI
    USAGE = <<~TEXT
      usage: qsql check [options] PATH...        verify every query against the database
             qsql show NAME [options] PATH...    inspect a query, Query[part,...], or named load plan

      PATH is a Ruby file or a directory of query files. They are loaded on their own, without your app.
      The database comes from --database, DATABASE_URL, or the usual PG* variables.
    TEXT

    CHECK_DEFAULTS = { seq_scan_rows: 10_000, max_variants: 4096 }.freeze

    def self.run(argv, out: $stdout)
      options = {}
      parser = OptionParser.new do |o|
        o.banner = USAGE
        o.on("--database URL") { |url| options[:database] = url }
        o.on("--json", "machine readable output") { options[:json] = true }
        o.on("--strict", "fail if no queries or not all variants checked (QSQL_CHECK_STRICT=1)") { options[:strict] = true }
        o.on("--seq-scan-rows N", Integer, "warn on sequential scans of tables this big (default 10000)") { |n| options[:seq_scan_rows] = n }
        o.on("--max-variants N", Integer, "check every combination of optional parts up to this many per query (QSQL_MAX_VARIANTS, default 4096)") { |n| options[:max_variants] = n }
      end
      command, *paths = parser.parse(argv)
      name = paths.shift if command == "show"
      return out.puts(parser.help) || 2 if !%w[check show].include?(command) || paths.empty? || (command == "show" && !name)

      if command == "check"
        options = check_options(options)
      elsif (invalid = options.keys - [:database]).any?
        raise OptionParser::InvalidOption, "--#{invalid.first.to_s.tr("_", "-")} is only for check"
      end

      broken = load_files(paths)
      if command == "show" && !broken.empty?
        out.puts Check.text(broken)
        return 1
      end
      return check(nil, broken, options, out) if command == "check" && Qsql.queries.empty?
      target = resolve(name) if command == "show"
      url = options[:database] || ENV["DATABASE_URL"]
      pg = url ? PG.connect(url) : PG.connect
      db = Qsql.connect(pg)
      command == "check" ? check(db, broken, options, out) : show(db, name, out, target)
    rescue OptionParser::ParseError => e
      out.puts "qsql: #{e.message}"
      2
    rescue DefinitionError => e
      out.puts "qsql: #{e.message}"
      1
    rescue PG::ConnectionBad
      out.puts "qsql: could not connect to PostgreSQL; check --database, DATABASE_URL and PG* variables"
      1
    ensure
      pg&.close
    end

    def self.check_options(options = {})
      max = options.fetch(:max_variants) { ENV.fetch("QSQL_MAX_VARIANTS", CHECK_DEFAULTS[:max_variants]) }
      unless /\A[0-9]+\z/.match?(max.to_s) && max.to_i.positive?
        raise OptionParser::InvalidArgument, "--max-variants / QSQL_MAX_VARIANTS must be a positive integer"
      end
      CHECK_DEFAULTS.merge(strict: ENV["QSQL_CHECK_STRICT"] == "1", **options, max_variants: max.to_i)
    end

    # A file that does not load is reported like a query that does not compile.
    def self.load_files(paths)
      files = paths.flat_map { |path| File.directory?(path) ? Dir[File.join(path, "**/*.rb")].sort : [path] }
      files.filter_map do |file|
        require File.expand_path(file)
        nil
      rescue ScriptError, StandardError => e
        Check::Result.new(file, file, :fail, "#{e.class}: #{e.message.lines.first.to_s.strip}")
      end
    end

    def self.check(db, broken, options, out)
      results = broken + Check.run(db, seq_scan_rows: options[:seq_scan_rows], max_variants: options[:max_variants], strict: options[:strict])
      out.puts options[:json] ? Check.json(results) : Check.text(results)
      counts = results.group_by(&:status).transform_values(&:size)
      out.puts "#{results.count { |r| !r.coverage }} statements: #{counts.map { |status, n| "#{n} #{status}" }.join(', ')}" unless options[:json]
      counts[:fail] ? 1 : 0
    end

    def self.resolve(name)
      queries = Qsql.queries
      base, parts = name.match(/\A([^\[\]]+)(?:\[([^\[\]]+)\])?\z/)&.captures
      target = loaded_constant(base) if base
      if Statement === target && queries.include?(target.query)
        return target unless parts
        return target.variant(*parts.split(",", -1).map { |part| part.strip.to_sym }) if Query === target
      elsif Plan === target && !parts && queries.include?(target.statement.query) && target.statement.plans.include?(target)
        return target
      end
      raise DefinitionError, "no query or plan named #{name}; check the namespace and query paths (use Namespace::Query[part,...] for variants)"
    end

    # An alias can live outside the query's namespace. Resolve only exact,
    # already-loaded constants: no inherited lookup, autoload or const_missing.
    def self.loaded_constant(name)
      name.split("::", -1).reduce(Object) do |owner, key|
        return unless Module === owner && Module.instance_method(:const_defined?).bind_call(owner, key, false)
        return if Module.instance_method(:autoload?).bind_call(owner, key, false)
        Module.instance_method(:const_get).bind_call(owner, key, false)
      end
    rescue NameError # Not a Ruby constant name.
      nil
    end

    def self.show(db, name, out, target = nil)
      target ||= resolve(name)
      return show_statement(db, target, out) if Statement === target

      out.puts "plan #{name}", "parent: #{target.statement.label}"
      status = show_statement(db, target.statement, out)
      target.associations.each do |association|
        out.puts "association #{association.name}: #{association.child.label}"
        status |= show_statement(db, association.child, out)
      end
      target.compile!(db) if status.zero?
      status
    rescue DefinitionError => e
      out.puts "qsql: #{e.message}"
      1
    end

    def self.show_statement(db, statement, out)
      result = Check.check(db, statement, Float::INFINITY, dependencies: false)
      out.puts Check.text([result]), "", "-- #{statement.query.location}", statement.sql, ""
      out.puts statement.query.row_source if statement.query.row_source
      result.status == :fail ? 1 : 0
    end
  end
end
