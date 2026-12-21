# frozen_string_literal: true

require "optparse"
require "qsql"
require "qsql/rails/hydration"
require "qsql/show"

module Qsql
  module CLI
    USAGE = <<~TEXT
      usage: qsql check [options] PATH...        verify every query against the database
             qsql list [--scan] [--json] PATH... list query declarations without a database
             qsql show NAME [options] PATH...    inspect a query, Query[part,...], load plan or hydration
             qsql affected --table NAME [options] PATH...  find statements referencing a table
             qsql callers NAME [options] PATH... find static Ruby callers of a query or variant (no load)
             qsql migrate inspect [--json] PATH... inventory MiniSql DB calls to port (no load)
             qsql migrate check [options] PATH...  plan static DB calls against PostgreSQL (no load)

      PATH is a Ruby file or directory. callers and migrate parse Ruby without loading it.
      Other commands load trusted declarations by default; --scan reads literal query modules
      without running the host Ruby.
      Only declarations in PATH are audit roots. Required files may supply association children;
      pass those files too to check their independent queries and variants.
      The database comes from --database, DATABASE_URL, or the usual PG* variables.
    TEXT

    CHECK_DEFAULTS = { seq_scan_rows: 10_000, max_variants: 4096 }.freeze

    class Inputs
      attr_reader :queries, :errors, :files, :error_kind

      def initialize(files, errors, scanned: nil, error_kind: nil)
        @files, @errors = files, errors
        @scanned = !scanned.nil?
        @error_kind = error_kind || (@scanned ? "scan" : "load")
        @queries = scanned || (files.empty? ? [] : Qsql.queries.select { |query| include_file?(query.source_path) })
      end

      def scanned? = @scanned
      def all_failed? = @files.empty? && @queries.empty? && !errors.empty?

      def include_file?(path)
        path && (@files.include?(path) || (File.file?(path) && @files.include?(File.realpath(path))))
      end
    end

    def self.run(argv, out: $stdout)
      options = {}
      parser = OptionParser.new do |o|
        o.banner = USAGE
        o.on("--table NAME", "table or view for affected (optionally schema-qualified)") { |name| options[:table] = name }
        o.on("--facade CONSTANT", "callers: recognize CONSTANT.call(Query, ...) as execution") { |name| options[:facade] = name }
        o.on("--database URL") { |url| options[:database] = url }
        o.on("--scan", "parse literal query declarations in all paths instead of loading Ruby") { options[:scan] = true }
        o.on("--sql-only", "show SQL and bind positions without connecting or typechecking") { options[:sql_only] = true }
        o.on("--json", "machine readable output") { options[:json] = true }
        o.on("--strict", "fail if no queries or not all variants checked (QSQL_CHECK_STRICT=1)") { options[:strict] = true }
        o.on("--lint", "reject interpolation and dynamic string construction in declared SQL (QSQL_CHECK_LINT=1; no taint analysis)") { options[:lint] = true }
        o.on("--static-sql", "require literal SQL in recognized declarations; implies --lint (QSQL_CHECK_STATIC_SQL=1)") { options[:static_sql] = true }
        o.on("--seq-scan-rows N", Integer, "warn on sequential scans of tables this big (default 10000)") { |n| options[:seq_scan_rows] = n }
        o.on("--max-variants N", Integer, "check every combination of optional parts up to this many per query (QSQL_MAX_VARIANTS, default 4096)") { |n| options[:max_variants] = n }
      end
      command, *paths = parser.parse(argv)
      if options.key?(:facade) && command != "callers"
        raise OptionParser::InvalidOption, "--facade is only for callers"
      end
      return migrate(paths, options, parser, out) if command == "migrate"
      name = paths.shift if %w[show callers].include?(command)
      return out.puts(parser.help) || 2 if !%w[check list show affected callers].include?(command) || paths.empty? || (command == "show" && !name)

      scan = options.delete(:scan) unless command == "callers"
      if command == "affected"
        raise OptionParser::MissingArgument, "--table" if options[:table].to_s.empty?
        if (invalid = (options.keys - %i[database table json max_variants]).first)
          raise OptionParser::InvalidOption, "--#{invalid.to_s.tr("_", "-")} is not supported by affected"
        end
        options[:max_variants] = check_options(options)[:max_variants]
      elsif options.key?(:table)
        raise OptionParser::InvalidOption, "--table is only for affected"
      elsif command == "callers"
        if (invalid = options.keys - %i[json facade]).any?
          raise OptionParser::InvalidOption, "--#{invalid.first.to_s.tr("_", "-")} is not supported for callers"
        end
        require "qsql/callers"
        return Callers.run(name, paths, out:, **options)
      elsif command == "check"
        raise OptionParser::InvalidOption, "--sql-only is only for show" if options[:sql_only]
        options = check_options(options)
        return 1 if options[:lint] && lint_failed?(paths, json: options[:json], out:, static_sql: options[:static_sql])
      else
        allowed = command == "list" ? [:json] : [:database, :sql_only, :json]
        if (invalid = (options.keys - allowed).first)
          raise OptionParser::InvalidOption, "--#{invalid.to_s.tr("_", "-")} is not supported by #{command}"
        end
      end

      inputs = scan ? scan_files(paths) : load_files(paths)
      return list(inputs, out, json: options[:json]) if command == "list"
      if command == "show" && !inputs.errors.empty?
        if options[:json]
          message = inputs.errors.map { |e| "#{e.location}: #{e.message}" }.join("; ")
          out.puts Show.json(Show.error_payload(:load_error, message, name:, sql_only: options[:sql_only], errors: inputs.errors.map(&:to_h)))
        else
          out.puts Check.text(inputs.errors)
        end
        return 1
      end
      return check(nil, inputs, options, out) if command == "check" && inputs.queries.empty?
      target = resolve(name, inputs) if command == "show"
      return show(nil, name, out, target, json: options[:json]) if options[:sql_only]

      unless scan && inputs.all_failed?
        url = options[:database] || ENV["DATABASE_URL"]
        pg = url ? PG.connect(url) : PG.connect
        db = Qsql.connect(pg)
      end
      if command == "affected"
        require "qsql/affected"
        return Affected.run(db, inputs, table: options[:table], max_variants: options[:max_variants], json: options[:json], out:)
      end
      command == "check" ? check(db, inputs, options, out) : show(db, name, out, target, json: options[:json])
    rescue OptionParser::ParseError => e
      out.puts "qsql: #{e.message}"
      2
    rescue DefinitionError => e
      if command == "show" && options[:json]
        out.puts Show.json(Show.error_payload(:definition_error, e.message, name:, sql_only: options[:sql_only]))
      else
        out.puts "qsql: #{e.message}"
      end
      1
    rescue PG::ConnectionBad
      message = "could not connect to PostgreSQL; check --database, DATABASE_URL and PG* variables"
      if command == "show" && options[:json]
        out.puts Show.json(Show.error_payload(:connection_error, message, name:, sql_only: options[:sql_only]))
      else
        out.puts "qsql: #{message}"
      end
      1
    ensure
      pg&.close
    end

    def self.migrate(args, options, parser, out)
      subcommand, *paths = args
      return out.puts(parser.help) || 2 unless %w[inspect check].include?(subcommand) && !paths.empty?
      allowed = subcommand == "inspect" ? [:json] : %i[json database seq_scan_rows]
      if (invalid = (options.keys - allowed).first)
        raise OptionParser::InvalidOption, "--#{invalid.to_s.tr('_', '-')} is not supported by migrate #{subcommand}"
      end
      if subcommand == "inspect"
        require "qsql/migrate"
        Migrate.run(paths, out:, **options)
      else
        require "qsql/migration_check"
        MigrationCheck.run(paths, out:, seq_scan_rows: CHECK_DEFAULTS[:seq_scan_rows], **options)
      end
    end
    private_class_method :migrate

    def self.check_options(options = {})
      max = options.fetch(:max_variants) { ENV.fetch("QSQL_MAX_VARIANTS", CHECK_DEFAULTS[:max_variants]) }
      unless /\A[0-9]+\z/.match?(max.to_s) && max.to_i.positive?
        raise OptionParser::InvalidArgument, "--max-variants / QSQL_MAX_VARIANTS must be a positive integer"
      end
      merged = CHECK_DEFAULTS.merge(
        strict: ENV["QSQL_CHECK_STRICT"] == "1",
        lint: ENV["QSQL_CHECK_LINT"] == "1",
        static_sql: ENV["QSQL_CHECK_STATIC_SQL"] == "1",
        **options,
        max_variants: max.to_i
      )
      merged[:lint] ||= merged[:static_sql]
      merged
    end

    # Reject source issues before evaluating the Ruby files or connecting.
    def self.lint_failed?(paths, json:, out:, static_sql: false)
      require "qsql/source_lint"
      prefix = "#{Dir.pwd}/"
      lintable = []
      results = []
      input_files(paths).map { |file| File.expand_path(file) }.uniq.each do |path|
        if !path.end_with?(".rb")
          results << Check::Result.new(
            "source lint",
            path.delete_prefix(prefix),
            :fail,
            "non-.rb path cannot be linted; pass a .rb file or directory"
          )
        elsif File.exist?(path) && !File.file?(path)
          results << Check::Result.new(
            "source lint",
            path.delete_prefix(prefix),
            :fail,
            "non-regular file cannot be linted; pass a .rb file or directory"
          )
        else
          lintable << path
        end
      end
      results.concat(SourceLint.check_files(lintable, static_sql:)) unless lintable.empty?
      return false if results.empty?

      out.puts json ? Check.json(results) : Check.text(results)
      true
    end

    def self.input_files(paths)
      paths.flat_map do |path|
        File.directory?(path) ? Dir[File.join(path, "**/*.rb")].select { |file| File.file?(file) }.sort : [path]
      end
    end
    private_class_method :input_files

    # Keep the parse-only path separate: no require of inputs, registry or
    # fallback to constants in a process embedding the CLI.
    def self.scan_files(paths)
      require "qsql/scan"
      queries, errors = Scan.read(input_files(paths))
      Inputs.new(Set.new, errors, scanned: queries)
    end

    # A file that does not load is reported like a query that does not compile.
    # Validate and parse-check all inputs before requiring the first file.
    def self.load_files(paths)
      checked = []
      broken = []
      input_files(paths).uniq { |file| File.expand_path(file) }.each do |file|
        path = File.expand_path(file)
        if !path.end_with?(".rb")
          broken << Check::Result.new(file, file, :fail, "refusing to load non-.rb path; pass a .rb file or directory")
        elsif File.exist?(path) && !File.file?(path)
          broken << Check::Result.new(file, file, :fail, "refusing to load non-regular file; pass a .rb file or directory")
        elsif !File.exist?(path)
          broken << Check::Result.new(file, file, :fail, "LoadError: cannot load such file -- #{path}")
        else
          parse_check(path)
          checked << [file, path]
        end
      rescue ScriptError, StandardError => e
        broken << Check::Result.new(file, file, :fail, "#{e.class}: #{e.message.lines.first.to_s.strip}")
      end
      return Inputs.new(Set.new, broken) unless broken.empty?

      loaded = Set.new
      checked.each do |file, path|
        require path
        loaded << File.realpath(path)
      rescue ScriptError, StandardError => e
        broken << Check::Result.new(file, file, :fail, "#{e.class}: #{e.message.lines.first.to_s.strip}")
      end
      Inputs.new(loaded, broken)
    end

    def self.parse_check(path)
      if defined?(RubyVM::InstructionSequence)
        RubyVM::InstructionSequence.compile_file(path)
      else
        require "prism"
        parsed = Prism.parse(File.binread(path), filepath: path)
        return if parsed.success?

        err = parsed.errors.first
        raise SyntaxError, "#{path}#{":#{err.location.start_line}" if err&.location}: #{err&.message || 'syntax error'}"
      end
    end
    private_class_method :parse_check

    def self.list(inputs, out, json:)
      errors = inputs.errors.dup
      entries = inputs.queries.filter_map do |query|
        name = query.name
        _, binds = SQL.number_binds(query.sql_for([]))
        { name:, location: query.location, arity: query.arity, binds:, parts: query.optional_markers, keyed: query.keyed }.compact
      rescue DefinitionError => e
        errors << Check::Result.new(name || "(unnamed)", query.location, :fail, e.message)
        nil
      end
      if json
        out.puts JSON.pretty_generate(queries: entries, errors: errors.map(&:to_h))
      else
        entries.each do |entry|
          parts = entry[:parts].keys
          mode, key = entry[:keyed]
          shape = mode ? "#{entry[:arity]}.#{mode}_by(:#{key})" : entry[:arity]
          signature = "#{entry[:name]}(#{entry[:binds].join(', ')}) -> #{shape}"
          signature << "  parts: #{parts.join(', ')}" unless parts.empty?
          out.puts "#{signature}  #{entry[:location]}"
        end
        out.puts Check.text(errors) unless errors.empty?
      end
      errors.empty? ? 0 : 1
    end

    def self.check(db, inputs, options, out)
      broken = inputs.errors
      checked = inputs.all_failed? ? [] : Check.run(db, inputs.queries, **options.slice(:seq_scan_rows, :max_variants, :strict))
      results = broken + checked
      out.puts options[:json] ? Check.json(results) : Check.text(results)
      unless options[:json]
        statements, gaps = checked.partition { |result| !result.coverage }
        counts = statements.map(&:status).tally.map { |status, n| "#{n} #{status}" }
        summary = ["#{statements.size} statements", counts.join(", ")].reject(&:empty?).join(": ")
        summary << "; #{broken.size} #{inputs.error_kind} errors" unless broken.empty?
        summary << "; #{gaps.size} coverage gaps" unless gaps.empty?
        out.puts summary
      end
      results.any? { |r| r.status == :fail } ? 1 : 0
    end

    def self.resolve(name, inputs = nil)
      base, parts = name.match(/\A([^\[\]]+)(?:\[([^\[\]]+)\])?\z/)&.captures
      if inputs&.scanned?
        target = inputs.queries.find { |query| query.name == base.delete_prefix("::") } if base
        raise DefinitionError, "no scanned query named #{name}; check the namespace and query paths" unless target
        return parts ? target.variant(*parts.split(",", -1).map { |part| part.strip.to_sym }) : target
      end
      found = loaded_constant(base) if base
      if found && (!inputs || in_scope?(found.first, base, inputs))
        target = found.first
        case target
        when Statement, Plan
          if registered_source?(target)
            return target unless parts
            return target.variant(*parts.split(",", -1).map { |part| part.strip.to_sym }) if Query === target
          end
        else
          unless hydration?(target)
            klass = Kernel === target ? Kernel.instance_method(:class).bind_call(target) : "BasicObject"
            raise DefinitionError, "#{base} is a #{klass}, not a qsql query, plan or hydration"
          end
          if parts
            kind = target.qsql_hydration_details[:kind] == :projection ? "projection" : "hydration"
            raise DefinitionError, "#{base} is a qsql #{kind} and does not support [part,...]; show #{base} without brackets"
          end
          unless registered_source?(target.qsql_hydration_details.fetch(:source))
            raise DefinitionError, "#{base} wraps an unregistered qsql query or plan; use a declared query or a plan built with .with(...)"
          end
          return target
        end
      end
      raise DefinitionError, "no query, plan or hydration named #{name}; check the namespace and query paths (use Namespace::Query[part,...] for variants)"
    end

    def self.in_scope?(target, name, inputs)
      # A named alias, plan or hydration in an input file can use a required query.
      # In the other direction, an unrelated host alias does not become an input.
      if Query === target && target.name == name.delete_prefix("::")
        inputs.queries.include?(target)
      else
        inputs.include_file?(Object.const_source_location(name, false)&.first)
      end
    end
    private_class_method :in_scope?

    def self.registered_source?(source)
      case source
      when Statement then Qsql.queries.include?(source.query)
      when Plan then Qsql.queries.include?(source.statement.query) && source.statement.plans.include?(source)
      end
    end
    private_class_method :registered_source?

    def self.hydration?(target) = Show.hydration?(target)
    private_class_method :hydration?

    # An alias can live outside the query's namespace. Resolve only exact,
    # already-loaded constants: no inherited lookup, autoload or const_missing.
    def self.loaded_constant(name)
      target = name.delete_prefix("::").split("::", -1).reduce(Object) do |owner, key|
        return unless Module === owner && Module.instance_method(:const_defined?).bind_call(owner, key, false)
        return if Module.instance_method(:autoload?).bind_call(owner, key, false)
        Module.instance_method(:const_get).bind_call(owner, key, false)
      end
      [target] # Distinguish a nil or false constant from a missing one.
    rescue NameError # Not a Ruby constant name.
      nil
    end

    def self.show(db, name, out, target = nil, json: false)
      target ||= resolve(name)
      if json
        payload = Show.payload(db, name, target)
        out.puts Show.json(payload)
        return payload[:status] == "fail" ? 1 : 0
      end
      return show_statement(db, target, out) if Statement === target
      return show_hydration(db, name, out, target.qsql_hydration_details) if hydration?(target)

      out.puts "plan #{name}", "parent: #{target.statement.label}"
      status = show_statement(db, target.statement, out)
      target.associations.each do |association|
        out.puts "association #{association.name}: #{association.child.label}"
        status |= show_statement(db, association.child, out)
      end
      if status.zero?
        target.compile!(db) if db
        target.associations.each do |a|
          bind = db || a.bind ? a.bind.inspect : "(inferred at typecheck)"
          forwarded = db ? a.forwarded.inspect : "(determined at typecheck)"
          out.puts "#{a.name}: key=#{a.key.inspect} foreign_key=#{a.foreign_key.inspect} bind=#{bind} pluck=#{a.pluck.inspect} forwarded=#{forwarded}"
        end
      end
      status
    rescue DefinitionError => e
      if json
        out.puts Show.json(Show.error_payload(:definition_error, e.message, name:, sql_only: db.nil?))
      else
        out.puts "qsql: #{e.message}"
      end
      1
    end

    def self.show_hydration(db, name, out, details)
      kind = details[:kind] == :projection ? "projection" : "hydration"
      out.puts "#{kind} #{name} model=#{details.fetch(:model_name)}"
      columns = details.fetch(:columns)
      out.puts "columns (model -> row): #{columns.inspect}" if columns && !columns.empty?
      details.fetch(:associations).each do |qsql_name, (rails_name, aliases)|
        line = "association mapping #{qsql_name} -> #{rails_name}"
        line << " columns=#{aliases.inspect}" if aliases && !aliases.empty?
        out.puts line
      end
      out.puts
      show(db, name, out, details.fetch(:source))
    end
    private_class_method :show_hydration

    def self.show_statement(db, statement, out)
      return show_sql_statement(statement, out) unless db

      result = Check.check(db, statement, Float::INFINITY, dependencies: false)
      out.puts Check.text([result]), "", "-- #{statement.query.location}", statement.sql, ""
      if result.params
        details = ["mode=#{result.arity}", "plan=#{result.plan}"]
        details << "skip_if_empty=#{result.skip_if_empty.inspect}" if result.skip_if_empty
        details << "writes=#{result.writes}" if result.writes
        out.puts details.join(" ")
      end
      out.puts statement.query.row_source if result.status != :fail && statement.query.row_source
      result.status == :fail ? 1 : 0
    end

    def self.show_sql_statement(statement, out)
      expanded = Show.sql_only_statement(statement)
      if (error = expanded[:error])
        label = expanded[:label]
        out.puts "qsql: #{label ? "#{label} (#{statement.query.location}): " : ""}#{error.message}"
        return 1
      end
      binds = expanded[:names].each_with_index.map { |name, i| "#{name.inspect} -> $#{i + 1}" }
      out.puts expanded[:label], "-- #{statement.query.location}", expanded[:sql],
        "binds: #{binds.empty? ? 'none' : binds.join(', ')}", ""
      0
    end
    private_class_method :show_sql_statement
  end
end
