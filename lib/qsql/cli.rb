# frozen_string_literal: true

require "optparse"
require "qsql"

module Qsql
  module CLI
    USAGE = <<~TEXT
      usage: qsql check [options] PATH...        verify every query against the database
             qsql show NAME [options] PATH...    print one query: signature, SQL, generated row class

      PATH is a Ruby file or a directory of query files. They are loaded on their own, without your app.
      The database comes from --database, DATABASE_URL, or the usual PG* variables.
    TEXT

    CHECK_DEFAULTS = { seq_scan_rows: 10_000, max_variants: 4096 }.freeze

    def self.run(argv, out: $stdout)
      options = CHECK_DEFAULTS.dup
      parser = OptionParser.new do |o|
        o.banner = USAGE
        o.on("--database URL") { |url| options[:database] = url }
        o.on("--json", "machine readable output") { options[:json] = true }
        o.on("--seq-scan-rows N", Integer, "warn on sequential scans of tables this big (default 10000)") { |n| options[:seq_scan_rows] = n }
        o.on("--max-variants N", Integer, "check every combination of optional parts up to this many per query (default 4096)") { |n| options[:max_variants] = n }
      end
      command, *paths = parser.parse(argv)
      name = paths.shift if command == "show"
      return out.puts(parser.help) || 2 if !%w[check show].include?(command) || paths.empty? || (command == "show" && !name)

      broken = load_files(paths)
      url = options[:database] || ENV["DATABASE_URL"]
      db = Qsql.connect(url ? PG.connect(url) : PG.connect)
      command == "check" ? check(db, broken, options, out) : show(db, name, out)
    end

    # A file that does not load is reported like a query that does not compile.
    def self.load_files(paths)
      files = paths.flat_map { |path| File.directory?(path) ? Dir[File.join(path, "**/*.rb")].sort : [path] }
      files.filter_map do |file|
        require File.expand_path(file)
        nil
      rescue ScriptError, StandardError => e
        Check::Result.new(file, file, :fail, "#{e.class}: #{e.message.lines.first.strip}")
      end
    end

    def self.check(db, broken, options, out)
      results = broken + Check.run(db, seq_scan_rows: options[:seq_scan_rows], max_variants: options[:max_variants])
      out.puts options[:json] ? Check.json(results) : Check.text(results)
      counts = results.group_by(&:status).transform_values(&:size)
      out.puts "#{results.size} statements: #{counts.map { |status, n| "#{n} #{status}" }.join(', ')}" unless options[:json]
      counts[:fail] ? 1 : 0
    end

    # NAME is a query (Forum::Topics) or one of its variants (Forum::Topics[in_category]).
    def self.show(db, name, out)
      statements = Qsql.queries.flat_map { |q| q.combinations(4096)&.map { |parts| q.variant(*parts) } || q.known_statements }
      statement = statements.find { |s| s.label == name } or
        return out.puts("no query named #{name}; known: #{statements.map(&:label).join(', ')}") || 1
      result = Check.check(db, statement, Float::INFINITY)
      out.puts Check.text([result]), "", "-- #{statement.query.location}", statement.sql || statement.query.sql_for(statement.parts), ""
      out.puts statement.query.row_source if statement.query.row_source
      result.status == :fail ? 1 : 0
    end
  end
end
