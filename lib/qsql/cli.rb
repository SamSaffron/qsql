# frozen_string_literal: true

require "optparse"
require "qsql"

module Q
  # qsql check PATH...   verify every query against the database
  # qsql show NAME PATH...   print one query: SQL, signature, generated row class
  module CLI
    USAGE = <<~TEXT
      usage: qsql check [options] PATH...
             qsql show NAME [options] PATH...

      PATH is a Ruby file or a directory of query files. They are loaded on their own, without your app.
      The database comes from --database, DATABASE_URL, or the usual PG* variables.
    TEXT

    def self.run(argv, out: $stdout)
      options = { seq_scan_rows: 10_000 }
      parser = OptionParser.new do |o|
        o.banner = USAGE
        o.on("--database URL") { |url| options[:database] = url }
        o.on("--json", "machine readable output") { options[:json] = true }
        o.on("--seq-scan-rows N", Integer, "warn on sequential scans of tables this big (default 10000)") { |n| options[:seq_scan_rows] = n }
      end
      command, *rest = parser.parse(argv)
      name = rest.shift if command == "show"
      return out.puts(parser.help) || 2 if !%w[check show].include?(command) || rest.empty? || (command == "show" && !name)

      rest.flat_map { |path| File.directory?(path) ? Dir[File.join(path, "**/*.rb")].sort : [path] }
          .each { |file| require File.expand_path(file) }
      url = options[:database] || ENV["DATABASE_URL"]
      db = Q.connect(url ? PG.connect(url) : PG.connect)
      command == "check" ? check(db, options, out) : show(db, name, out)
    end

    def self.check(db, options, out)
      results = Check.run(db, seq_scan_rows: options[:seq_scan_rows])
      out.puts options[:json] ? Check.json(results) : Check.text(results)
      counts = results.group_by(&:status).transform_values(&:size)
      out.puts "#{results.size} statements: #{counts.map { |status, n| "#{n} #{status}" }.join(', ')}" unless options[:json]
      counts[:fail] ? 1 : 0
    end

    def self.show(db, name, out)
      query = Q.queries.find { |q| q.name == name } or return out.puts("no query named #{name}; known: #{Q.queries.map(&:name).join(', ')}") || 1
      results = Check.run(db, [query])
      out.puts Check.text(results), "", "-- #{query.location}", query.sql || query.sql_for([]), ""
      out.puts query.row_source if query.row_source
      results.any? { |r| r.status == :fail } ? 1 : 0
    end
  end
end
