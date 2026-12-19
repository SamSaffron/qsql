# frozen_string_literal: true

require "json"
require "set"
require "qsql"
require "qsql/constant_path"

module Qsql
  # `qsql migrate inspect`: a parse-only inventory of MiniSql `DB` calls for planning a port to
  # qsql. Prism reads each file; nothing is loaded, required or evaluated, and no database is
  # contacted. Constants resolve only within the same file and locals only within the
  # enclosing method body, so every warning is a static heuristic, not data flow.
  module Migrate
    # MiniSql method => [what it returns, nearest qsql constructor]
    METHODS = {
      query: ["Array of row objects (readers and writers)", "many"],
      query_single: ["flat Array of every selected value", "column"],
      query_array: ["Array of value Arrays", "tuples"],
      query_hash: ["Array of String-keyed Hashes", "many"],
      query_each: ["yields each row while streaming", "many"],
      query_each_hash: ["yields each String-keyed Hash while streaming", "many"],
      query_decorator: ["Array of decorated row objects", "many"],
      exec: ["number of rows affected", "exec"],
      build: ["MiniSql::Builder (SQL assembled at runtime)", nil],
      sql_fragment: ["SQL String with values rendered in", nil],
      to_sql: ["SQL String with values rendered in", nil],
      escape_string: ["quoted String for SQL text", nil],
      param_encoder: ["encoder that renders values into SQL text", nil],
      after_commit: ["runs the block after the current transaction commits", "transaction.after_commit"],
      transaction_open?: ["whether a transaction is open", nil],
      raw_connection: ["the raw PG::Connection", nil],
      type_map: ["the PG type map MiniSql decodes results with", nil]
    }.freeze
    QUERY_METHODS = %i[query query_single query_array query_hash query_each query_each_hash query_decorator exec].to_set.freeze
    SQL_METHODS = (QUERY_METHODS | %i[build sql_fragment to_sql]).freeze
    RENDERING = %i[sql_fragment to_sql escape_string param_encoder].to_set.freeze
    BUILDER_TERMINALS = %i[query query_single query_array query_hash query_decorator exec to_sql count].to_set.freeze
    BUILDER_VALUES = %i[limit offset prepared].to_set.freeze
    TEXT_METHODS = %i[freeze dup +@ -@ to_s html_safe squish strip lstrip rstrip chomp].to_set.freeze
    STRING_BUILDERS = %i[% * format sprintf << concat join gsub sub tr].to_set.freeze
    TEXT_EDITS = %i[<< concat prepend insert replace gsub! sub! squish! strip! tr! chomp! delete! slice!].to_set.freeze
    KEY_REMOVALS = %i[delete except! slice! reject! select! filter! keep_if delete_if compact! clear replace transform_keys!].to_set.freeze
    SQL_KINDS = %w[literal interpolated dynamic indirect none].freeze
    HINT_CODES = %w[arel_sql to_sql].freeze
    # What Active Record's PostgreSQL adapter raises instead; the PG error becomes `cause`.
    RAILS_ERRORS = {
      "PG::UniqueViolation" => "ActiveRecord::RecordNotUnique",
      "PG::ForeignKeyViolation" => "ActiveRecord::InvalidForeignKey",
      "PG::NotNullViolation" => "ActiveRecord::NotNullViolation",
      "PG::CheckViolation" => "ActiveRecord::CheckViolation",
      "PG::ExclusionViolation" => "ActiveRecord::ExclusionViolation",
      "PG::StringDataRightTruncation" => "ActiveRecord::ValueTooLong",
      "PG::NumericValueOutOfRange" => "ActiveRecord::RangeError",
      "PG::TRSerializationFailure" => "ActiveRecord::SerializationFailure",
      "PG::TRDeadlockDetected" => "ActiveRecord::Deadlocked",
      "PG::LockNotAvailable" => "ActiveRecord::LockWaitTimeout",
      "PG::QueryCanceled" => "ActiveRecord::QueryCanceled",
      "PG::ReadOnlySqlTransaction" => "ActiveRecord::ReadOnlyError",
      "PG::DuplicateDatabase" => "ActiveRecord::DatabaseAlreadyExists"
    }.freeze
    # Per-file bounds so a small hostile file can't cause exponential expansion.
    MAX_DEPTH = 8
    MAX_STEPS = 200_000
    MAX_BYTES = 8 << 20
    MAX_LISTED = 20
    # Stands in for interpolated Ruby so the literal parts around it still lex.
    PLACEHOLDER = "__qsql_ruby__"
    private_constant :QUERY_METHODS, :SQL_METHODS, :RENDERING, :BUILDER_TERMINALS, :BUILDER_VALUES, :TEXT_METHODS,
                     :STRING_BUILDERS, :TEXT_EDITS, :KEY_REMOVALS, :MAX_DEPTH, :MAX_STEPS, :MAX_BYTES, :MAX_LISTED,
                     :PLACEHOLDER

    # One `DB` call. `static_sql` is the exact SQL MiniSql would receive (valid UTF-8, after
    # `.squish`/`.strip`) when it is known without running Ruby: an inline literal or a literal
    # constant or local resolved in the same file. Otherwise nil. For `build` it is the template
    # with MiniSql's `/*section*/` markers; for `sql_fragment` and `to_sql` it is not a whole
    # statement. It is never part of `to_h`.
    class Call
      attr_reader :file, :line, :column, :db_method, :receiver, :enclosing, :source, :returns, :warnings
      attr_accessor :prepared, :sql, :args, :builder, :qsql, :static_sql

      def initialize(file:, line:, column:, db_method:, receiver:, enclosing:, source:)
        @file, @line, @column, @db_method, @receiver = file, line, column, db_method, receiver
        @enclosing, @source = enclosing, source
        @returns, @qsql = METHODS.fetch(db_method)
        @warnings = []
      end

      def location = "#{file}:#{line}"
      def label = "#{receiver}#{'.prepared' if prepared}.#{db_method}"
      def sql_kind = sql ? sql[:kind] : "none"

      def warn(code, message, line = @line)
        entry = { code:, line:, message: }
        @warnings << entry unless @warnings.include?(entry)
      end

      def to_h
        h = { file:, line:, column:, location:, call: label, method: db_method.to_s }
        h[:prepared] = true if prepared
        h.merge!(enclosing:, source:)
        h[:sql] = sql if sql
        h[:args] = args if args
        h[:builder] = builder if builder
        h.merge(returns:, qsql:, warnings: warnings.sort_by { |w| [w[:line], w[:code], w[:message]] })
      end
    end

    class Report
      attr_reader :calls, :hints, :errors, :files_scanned

      def initialize(calls:, hints:, errors:, files_scanned:)
        @calls, @hints, @errors, @files_scanned = calls, hints, errors, files_scanned
      end

      def summary
        {
          files_scanned:,
          files_with_calls: calls.map(&:file).uniq.size,
          calls: calls.size,
          methods: calls.map { |c| c.db_method.to_s }.tally.sort.to_h,
          sql: SQL_KINDS.to_h { |kind| [kind, calls.count { |c| c.sql_kind == kind }] },
          warnings: calls.flat_map { |c| c.warnings.map { |w| w[:code] } }.tally.sort.to_h,
          hints: HINT_CODES.to_h { |code| [code, hints.count { |h| h[:code] == code }] },
          errors: errors.size
        }
      end

      def to_h = { summary:, calls: calls.map(&:to_h), hints:, errors: }
    end

    def self.run(paths, json: false, out: $stdout)
      report = inventory(paths)
      out.puts json ? JSON.pretty_generate(report.to_h) : text(report)
      report.errors.empty? ? 0 : 1
    end

    # Parse-only. Directories contribute **/*.rb and **/*.rake; an explicit file is parsed
    # whatever its extension. Bad paths and unparsable files become report errors.
    def self.inventory(paths)
      prefix = "#{Dir.pwd}/"
      calls, hints, errors, seen, scanned = [], [], [], Set.new, 0
      Array(paths).each do |raw|
        input_files(raw, errors, prefix).each do |file|
          display = clean(File.expand_path(file).delete_prefix(prefix))
          next unless seen.add?(File.realpath(file))

          parsed = Prism.parse(File.binread(file), filepath: file)
          unless parsed.success?
            err = parsed.errors.first
            errors << { file: display, line: err&.location&.start_line,
                        message: "Ruby syntax error: #{clean(err&.message || 'could not parse')}" }.compact
            next
          end
          scanned += 1
          inspector = FileInspector.new(display, parsed.source.source, parsed.value).run
          calls.concat(inspector.calls)
          hints.concat(inspector.hints)
        rescue SystemCallError, IOError => e
          errors << { file: display, message: clean(e.message) }
        rescue SystemStackError
          errors << { file: display, message: "too deeply nested to inspect" }
        end
      end
      Report.new(
        calls: calls.sort_by { |c| [c.file, c.line, c.column, c.db_method] },
        hints: hints.sort_by { |h| [h[:file], h[:line], h[:column], h[:code]] },
        errors:, files_scanned: scanned
      )
    end

    def self.input_files(raw, errors, prefix)
      return [raw] if File.file?(raw)
      unless File.directory?(raw)
        errors << { file: clean(raw.delete_prefix(prefix)), message: File.exist?(raw) ? "not a regular file" : "No such file or directory" }
        return []
      end
      Dir.glob("**/*.{rb,rake}", base: raw).sort.filter_map do |rel|
        path = File.join(raw, rel)
        next path if File.file?(path)
        errors << { file: clean(path.delete_prefix(prefix)), message: "not a regular file" } unless File.directory?(path)
        nil
      end
    end
    private_class_method :input_files

    def self.text(report)
      lines = []
      report.calls.each do |call|
        line = +"#{call.location}  #{call.label}  #{call.enclosing}"
        if (sql = call.sql)
          desc = +sql[:kind]
          desc << " #{sql[:name]}" if sql[:name]
          desc << " (#{sql[:defined_at].delete_prefix("#{call.file}:").then { |at| at.include?(':') ? at : "line #{at}" }})" if sql[:defined_at]
          desc << " #{sql[:statement]}" if sql[:statement]
          desc << " binds: #{sql[:binds].join(', ')}" if sql[:binds]&.any?
          line << "  sql: #{desc}"
        end
        line << "  -> #{call.qsql}" if call.qsql
        lines << line
        call.to_h[:warnings].each do |w|
          lines << "  #{w[:code]}#{" (line #{w[:line]})" unless w[:line] == call.line}: #{w[:message]}"
        end
      end
      report.hints.each { |h| lines << "hint #{h[:code]}  #{h[:location]}  #{h[:enclosing]}  #{h[:message]}" }
      report.errors.each { |e| lines << "error #{e[:file]}#{":#{e[:line]}" if e[:line]}: #{e[:message]}" }
      s = report.summary
      kinds = s[:sql].reject { |_, n| n.zero? }.map { |kind, n| "#{n} #{kind}" }
      summary = +"#{s[:calls]} DB #{s[:calls] == 1 ? 'call' : 'calls'} in #{s[:files_with_calls]} of " \
                 "#{s[:files_scanned]} #{s[:files_scanned] == 1 ? 'file' : 'files'}"
      summary << " (#{kinds.join(', ')})" unless kinds.empty?
      summary << "; #{s[:warnings].values.sum} warnings"
      summary << " (#{s[:warnings].map { |code, n| "#{code} #{n}" }.join(', ')})" unless s[:warnings].empty?
      summary << "; #{report.hints.size} hints; #{s[:errors]} errors"
      lines << summary
      lines.map { |l| l.gsub(/[\u0000-\u0008\u000B-\u001F\u007F]/) { |c| format("\\x%02X", c.ord) } }.join("\n")
    end

    def self.clean(text)
      text = text.to_s.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub("�")
    end

    def self.short(text, max = 80)
      flat = clean(text).gsub(/\s+/, " ").strip
      flat.length > max ? "#{flat[0, max - 3]}..." : flat
    end

    # Lexical facts from qsql's own SQL lexer; never raises on bad text.
    Scan = Struct.new(:binds, :quoted_names, :list_binds, :questions, :dollars, :statements, :statement, :returns_rows,
                      :columns, :temp_table, :markers, :error, keyword_init: true)
    MAIN_WORDS = %w[select insert update delete merge values table].to_set.freeze
    ROW_WORDS = %w[select values table show explain fetch].to_set.freeze
    SELECT_STOPS = %w[from into where group having window order limit offset fetch for union intersect except].to_set.freeze
    private_constant :Scan, :MAIN_WORDS, :ROW_WORDS, :SELECT_STOPS

    def self.scan_sql(text)
      tokens, markers, quoted_names = [], [], Set.new
      SQL.each_token(text) do |kind, from, to|
        raw = text.byteslice(from, to - from)
        # MiniSql substitutes supplied keys even in quoted text. These are never qsql binds.
        if kind == :string || kind == :dollar || kind == :identifier
          raw.scan(/(?<!:):([a-zA-Z_]\w*)/) { |name| quoted_names << name.first }
        end
        markers << raw[2..-3] if kind == :block && raw.match?(%r{\A/\*[A-Za-z0-9_]+\*/\z})
        tokens << [kind, kind == :word ? raw.downcase(:ascii) : raw] unless kind == :space || kind == :line || kind == :block
      end
      statements = tokens.slice_when { |(k, t), _| k == :punct && t == ";" }
                         .map { |s| s.reject { |k, t| k == :punct && t == ";" } }.reject(&:empty?)
      first = statements.first || []
      main = main_word(first)
      Scan.new(
        binds: tokens.filter_map { |k, t| t[1..] if k == :bind && !t.include?(PLACEHOLDER) }.uniq,
        quoted_names: quoted_names.to_a,
        list_binds: list_binds(tokens),
        questions: tokens.count { |k, t| k == :op && t == "?" },
        dollars: tokens.count { |k, _| k == :positional },
        statements: statements.size,
        statement: main&.upcase,
        returns_rows: main && (ROW_WORDS.include?(main) || depth0?(first, "returning")),
        columns: main && columns(first, main),
        temp_table: statements.any? { |s| temp_table?(s) },
        markers: markers.uniq
      )
    rescue DefinitionError => e
      Scan.new(binds: [], list_binds: [], questions: 0, dollars: 0, statements: 0, markers: [], error: e.message)
    end

    def self.main_word(tokens)
      kind, first = tokens.first
      word = if kind == :punct && first == "(" then tokens.find { |k, _| k == :word }&.last
      elsif kind == :word && first == "with"
        depth = 0
        tokens.find do |k, t|
          depth += 1 if k == :punct && t == "("
          depth -= 1 if k == :punct && t == ")"
          depth.zero? && k == :word && MAIN_WORDS.include?(t)
        end&.last || first
      elsif kind == :word then first
      end
      word unless word&.include?(PLACEHOLDER)
    end

    def self.depth0?(tokens, word)
      depth = 0
      tokens.any? do |k, t|
        depth += 1 if k == :punct && t == "("
        depth -= 1 if k == :punct && t == ")"
        depth.zero? && k == :word && t == word
      end
    end

    # Result columns of the SELECT list or RETURNING, or nil for `*` and interpolated lists.
    def self.columns(tokens, main)
      opener = main == "select" ? "select" : "returning"
      depth = 0
      start = tokens.index do |k, t|
        depth += 1 if k == :punct && t == "("
        depth -= 1 if k == :punct && t == ")"
        depth.zero? && k == :word && t == opener
      end
      return (ROW_WORDS.include?(main) ? nil : 0) unless start

      i = start + 1
      if tokens[i] == [:word, "distinct"] || tokens[i] == [:word, "all"]
        i += 1
        if tokens[i - 1] == [:word, "distinct"] && tokens[i] == [:word, "on"] && tokens[i + 1] == [:punct, "("]
          i += 1
          depth = 0
          loop do
            depth += 1 if tokens[i] == [:punct, "("]
            depth -= 1 if tokens[i] == [:punct, ")"]
            i += 1
            break if depth.zero? || i >= tokens.size
          end
        end
      end
      count, depth, items = 0, 0, false
      while i < tokens.size
        k, t = tokens[i]
        return nil if t.include?(PLACEHOLDER)
        if k == :punct && (t == "(" || t == "[") then depth += 1
        elsif k == :punct && (t == ")" || t == "]")
          depth -= 1
          break if depth.negative?
        elsif depth.zero?
          break if opener == "select" && k == :word && SELECT_STOPS.include?(t)
          if k == :punct && t == ","
            count += 1
            i += 1
            next
          end
          prev_kind, prev = tokens[i - 1]
          return nil if k == :op && t == "*" && (prev_kind == :punct || %w[select distinct all returning].include?(prev))
        end
        items = true
        i += 1
      end
      items ? count + 1 : 0
    end

    def self.list_binds(tokens)
      tokens.each_index.filter_map do |i|
        next unless tokens[i].first == :bind && !tokens[i].last.include?(PLACEHOLDER) && i >= 2
        if tokens[i - 2] == [:word, "in"] && tokens[i - 1] == [:punct, "("] && tokens[i + 1] == [:punct, ")"]
          [tokens[i].last[1..], i >= 3 && tokens[i - 3] == [:word, "not"] ? :not_in : :in]
        elsif tokens[i - 2] == [:word, "array"] && tokens[i - 1] == [:punct, "["] && tokens[i + 1] == [:punct, "]"]
          [tokens[i].last[1..], :array]
        end
      end.uniq
    end

    def self.temp_table?(tokens)
      words = tokens.map(&:last)
      words.each_index.any? do |i|
        a, b, c = words[i, 3]
        (a == "create" && (%w[temp temporary].include?(b) || (%w[global local].include?(b) && %w[temp temporary].include?(c)))) ||
          (a == "into" && %w[temp temporary].include?(b))
      end
    end
    private_class_method :scan_sql, :main_word, :depth0?, :columns, :list_binds, :temp_table?

    # Walks one parsed file. Frames hold locals per method (or class body); `@ctx` is the chain
    # of conditional or repeated regions, used to decide which assignment reaches a read.
    class FileInspector
      Sql = Struct.new(:kind, :text, :complete, :via, :name, :defined_at, :reason, :interpolations, :notes, keyword_init: true)
      Frame = Struct.new(:label, :method_name, :params, :writes, :edits, :builders, :arg_uses)
      Write = Struct.new(:value, :offset, :line, :ctx, :how)
      Edit = Struct.new(:kind, :key, :offset, :line, :what)
      Const = Struct.new(:value, :nesting, :line)
      Env = Struct.new(:nesting, :frame, :offset, :ctx)
      Builder = Struct.new(:call, :ctx, :parts, :terminals, :escape_lines, :scan, :sql)
      Scope = Struct.new(:key, :display, :singleton)
      BUDGET = "too much SQL to expand in this file"

      attr_reader :calls, :hints

      def initialize(file, source, program)
        @file, @program = file, program
        @lines = Migrate.clean(source).lines
        @calls, @hints, @builders = [], [], []
        @constants, @resolving = {}, Set.new
        @nesting, @ctx, @rescues = [], [], []
        @frames = [new_frame("main")]
        @parents, @builder_of = {}.compare_by_identity, {}.compare_by_identity
        @asserting = @class_methods = @steps = @bytes = 0
      end

      def run
        collect_constants(@program, [])
        walk(@program)
        finish_frame(@frames.last)
        @builders.each { |b| finish_builder(b) }
        self
      end

      private

      def frame = @frames.last
      def new_frame(label, method_name = nil, params = Set.new) = Frame.new(label, method_name, params, {}, {}, {}, {})
      def keys = @nesting.map(&:key)
      def env_at(node) = Env.new(keys, frame, node.location.start_offset, @ctx.dup)
      def short(text, max = 80) = Migrate.short(text, max)
      def prefix?(outer, inner) = outer.size <= inner.size && outer.each_with_index.all? { |t, i| inner[i].equal?(t) }

      def spend(steps, bytes = 0)
        @steps += steps
        @bytes += bytes
        @steps <= MAX_STEPS && @bytes <= MAX_BYTES
      end

      def unwrap(node)
        while Prism::ParenthesesNode === node && Prism::StatementsNode === node.body && node.body.body.size == 1
          node = node.body.body.first
        end
        node
      end

      # Ruby 3.3's bundled Prism names the next branch `consequent`.
      def next_branch(node)
        return node.subsequent if node.respond_to?(:subsequent)
        node.respond_to?(:else_clause) ? node.else_clause : node.consequent
      end

      def branch(token)
        @ctx.push(token)
        yield
      ensure
        @ctx.pop
      end

      # -- constants (same file, lexical scope only) --

      def scope_key(path, outer)
        absolute, parts = ConstantPath.read(path)
        return "(dynamic #{path.object_id})" unless parts
        absolute || outer.empty? ? parts.join("::") : "#{outer.last}::#{parts.join('::')}"
      end

      def singleton_key(expression, outer)
        Prism::SelfNode === unwrap(expression) ? "#{outer.last}::(singleton)" : "(sclass #{expression.object_id})"
      end

      def collect_constants(node, outer)
        case node
        when nil, Prism::DefNode then return
        when Prism::ModuleNode, Prism::ClassNode then return collect_constants(node.body, outer + [scope_key(node.constant_path, outer)])
        when Prism::SingletonClassNode then return collect_constants(node.body, outer + [singleton_key(node.expression, outer)])
        when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode
          define_constant([outer.last, node.name].compact.join("::"), node, outer)
        when Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode
          absolute, parts = ConstantPath.read(node.target)
          define_constant(absolute || outer.empty? ? parts.join("::") : "#{outer.last}::#{parts.join('::')}", node, outer) if parts
        end
        node.compact_child_nodes.each { |child| collect_constants(child, outer) }
      end

      def define_constant(key, node, outer)
        @constants[key] = @constants.key?(key) ? :ambiguous : Const.new(node.value, outer, node.location.start_line)
      end

      def lookup_constant(node, outer)
        namespace = outer.reverse.find { |k| !k.include?("(") }&.split("::")&.map(&:to_sym)
        absolute, parts = ConstantPath.read(node, namespace)
        return unless parts
        name = parts.join("::")
        (absolute ? [name] : outer.reverse.map { |k| "#{k}::#{name}" } << name).each do |key|
          return [key, @constants[key]] if @constants.key?(key)
        end
        nil
      end

      # -- SQL values --

      def literal(text) = Sql.new(kind: "literal", text:, complete: true, interpolations: [], notes: [])
      def indirect(reason) = Sql.new(kind: "indirect", complete: false, reason:, interpolations: [], notes: [])
      def dynamic(reason, text = nil) = Sql.new(kind: "dynamic", text:, complete: false, reason:, interpolations: [], notes: [])
      def raw(text) = text.dup.force_encoding(Encoding::UTF_8)
      def const_or_local?(node) = [Prism::ConstantReadNode, Prism::ConstantPathNode, Prism::LocalVariableReadNode].any? { |k| k === node }

      def sql_value(node, env, depth = 0)
        node = unwrap(node)
        return indirect(BUDGET) unless spend(1)
        return indirect("resolution is too deep") if depth > MAX_DEPTH
        case node
        when nil then indirect("no SQL argument")
        when Prism::StringNode then literal(raw(node.unescaped)).tap { |s| spend(0, s.text.bytesize) }
        when Prism::InterpolatedStringNode then interpolated(node, env, depth)
        when Prism::ConstantReadNode, Prism::ConstantPathNode then constant_sql(node, env, depth)
        when Prism::LocalVariableReadNode then local_sql(node, env, depth)
        when Prism::CallNode then call_sql(node, env, depth)
        when Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::AndNode, Prism::OrNode then dynamic("chosen by a condition")
        when Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode
          indirect("read from #{node.name}")
        else indirect("#{short(node.slice, 40)} is not a string literal")
        end
      end

      def interpolated(node, env, depth)
        text, interpolations = +"", []
        return indirect(BUDGET) unless collect_parts(node, env, depth, text, interpolations)
        interpolations = interpolations.uniq.first(MAX_LISTED)
        Sql.new(kind: interpolations.empty? ? "literal" : "interpolated", text:, complete: interpolations.empty?,
                interpolations:, notes: [])
      end

      # Inlines constants and locals that resolve to literals; false once over budget.
      def collect_parts(node, env, depth, text, interpolations)
        node.parts.all? do |part|
          piece = case part
          when Prism::StringNode then raw(part.unescaped)
          when Prism::InterpolatedStringNode then next collect_parts(part, env, depth, text, interpolations)
          when Prism::EmbeddedStatementsNode
            inner = unwrap(part.statements.body.first) if part.statements&.body&.size == 1
            value = sql_value(inner, env, depth + 1) if const_or_local?(inner)
            value.text if value&.kind == "literal"
          end
          unless piece
            interpolations << { line: part.location.start_line, code: short(part.slice) }
            piece = PLACEHOLDER
          end
          text << piece if spend(0, piece.bytesize)
        end
      end

      def constant_sql(node, env, depth)
        name = short(node.slice, 60)
        key, entry = lookup_constant(node, env.nesting)
        sql = if !entry then indirect("constant #{name} is not assigned in this file")
        elsif entry == :ambiguous then indirect("constant #{name} is assigned more than once in this file")
        elsif @resolving.include?(key) then indirect("constant #{name} refers to itself")
        else
          begin
            @resolving << key
            sql_value(entry.value, Env.new(entry.nesting, nil, 0, []), depth + 1).tap { |s| s.defined_at ||= "#{@file}:#{entry.line}" }
          ensure
            @resolving.delete(key)
          end
        end
        sql.via ||= "constant"
        sql.name ||= name
        sql
      end

      def local_sql(node, env, depth)
        name = node.name.to_s
        write, reason = reaching_write(env.frame, node.name, env.offset, env.ctx)
        sql = if write
          edit = env.frame.edits.fetch(node.name, []).find { |e| e.offset > write.offset && e.offset < env.offset }
          if edit then dynamic("#{name} is changed with #{edit.what} (line #{edit.line})")
          elsif write.value.nil? then indirect("#{name} comes from #{write.how}")
          else
            sql_value(write.value, Env.new(env.nesting, env.frame, write.offset, write.ctx), depth + 1)
              .tap { |s| s.defined_at ||= "#{@file}:#{write.line}" }
          end
        elsif reason then dynamic(reason)
        elsif env.frame&.params&.include?(node.name) then indirect("parameter #{name}")
        else indirect("local #{name} is not assigned before this call")
        end
        sql.via ||= "local"
        sql.name ||= name
        sql
      end

      def call_sql(node, env, depth)
        args = node.arguments&.arguments || []
        if TEXT_METHODS.include?(node.name) && node.receiver && args.empty? && node.block.nil?
          transform(sql_value(node.receiver, env, depth + 1), node.name)
        elsif node.name == :+ && node.receiver && args.size == 1
          left, right = sql_value(node.receiver, env, depth + 1), sql_value(args.first, env, depth + 1)
          size = left.text.to_s.bytesize + right.text.to_s.bytesize
          return indirect(BUDGET) unless spend(0, size)
          return literal(left.text + right.text) if left.kind == "literal" && right.kind == "literal"
          text = "#{left.text || PLACEHOLDER}#{right.text || PLACEHOLDER}" if left.text || right.text
          dynamic("concatenated with +", text).tap { |s| s.interpolations = (left.interpolations + right.interpolations).uniq.first(MAX_LISTED) }
        elsif STRING_BUILDERS.include?(node.name) then dynamic("built with #{node.name}")
        elsif node.name == :to_sql then indirect("rendered with .to_sql")
        else indirect("returned by #{node.receiver ? short(node.slice, 40) : node.name}")
        end
      end

      # Apply what Ruby would do to the text, so static SQL matches what MiniSql receives.
      def transform(sql, method)
        text = sql.text
        return sql unless text && %i[squish strip lstrip rstrip chomp].include?(method) && text.valid_encoding?
        return indirect(BUDGET) unless spend(0, text.bytesize * 2)
        if method == :squish && squish_hides_sql?(text)
          sql.notes << ["squish_comment", ".squish joins the lines, so a -- comment now hides the SQL after it; " \
                                          "drop the comment or the .squish (qsql declarations keep line breaks)"]
        end
        sql.text = method == :squish ? text.gsub(/[[:space:]]+/, " ").strip : text.public_send(method)
        sql
      end

      def squish_hides_sql?(text)
        comment = false
        SQL.each_token(text) do |kind, _, _|
          next if kind == :space || kind == :block
          return true if comment && kind != :line
          comment ||= kind == :line
        end
        false
      rescue DefinitionError
        false
      end

      # The last assignment that reaches `offset` in straight-line code, or why there is none.
      def reaching_write(frame, name, offset, ctx)
        return [nil, nil] unless frame
        writes = frame.writes.fetch(name, []).select { |w| w.offset < offset }
        i = writes.rindex { |w| prefix?(w.ctx, ctx) }
        return [nil, writes.empty? ? nil : "#{name} is assigned conditionally (line #{writes.last.line})"] unless i
        return [nil, "#{name} is reassigned conditionally (line #{writes[i + 1].line})"] if writes[i + 1]
        [writes[i], nil]
      end

      # -- bind arguments --

      def call_args(params, env, scan)
        return { style: "none", keys: [], complete: true, certain: true } if params.empty?
        return { style: "positional", via: "inline" } if params.size > 1
        arg = unwrap(params.first)
        args = case arg
        when Prism::KeywordHashNode, Prism::HashNode then hash_args(arg.elements, env, 0).merge(via: "inline")
        when Prism::LocalVariableReadNode then local_args(arg.name, env, 0)
        when Prism::SplatNode then { style: "unknown", via: "splat" }
        when Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::InterpolatedStringNode, Prism::SymbolNode,
             Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::ArrayNode, Prism::RangeNode
          { style: "positional", via: "inline" }
        else { style: "unknown", via: "expression" }
        end
        # MiniSql decides at runtime; let the placeholders break the tie for an unknown value.
        if args[:style] == "unknown" && scan && !scan.error
          args[:style] = "positional" if scan.questions.positive? && scan.binds.empty?
          args[:style] = "named" if scan.binds.any? && scan.questions.zero?
        end
        args
      end

      def hash_args(elements, env, depth)
        keys, complete, certain, group, name = [], true, true, nil, nil
        elements.each do |element|
          value = unwrap(element.value) if Prism::AssocSplatNode === element
          if Prism::AssocNode === element && (Prism::SymbolNode === element.key || Prism::StringNode === element.key)
            keys << Migrate.clean(element.key.unescaped)
          elsif Prism::LocalVariableReadNode === value
            local = local_args(value.name, env, depth + 1)
            keys.concat(local[:keys] || [])
            complete &&= local[:complete] == true
            certain &&= local[:certain] == true
            group, name = local[:group], local[:name]
          else
            complete = false
          end
        end
        { style: "named", name:, keys: keys.uniq.first(MAX_LISTED * 10), complete:, certain:, group: }.compact
      end

      def local_args(name, env, depth)
        write, = reaching_write(env.frame, name, env.offset, env.ctx)
        value = unwrap(write&.value)
        unless Prism::HashNode === value && depth <= MAX_DEPTH && spend(1)
          via = env.frame&.params&.include?(name) && !write ? "parameter" : "local"
          positional = value && !(Prism::CallNode === value || Prism::HashNode === value)
          return { style: positional ? "positional" : "unknown", via:, name: name.to_s }
        end
        args = hash_args(value.elements, Env.new(env.nesting, env.frame, write.offset, write.ctx), depth)
        env.frame.edits.fetch(name, []).each do |edit|
          next unless edit.offset > write.offset && edit.offset < env.offset
          case edit.kind
          when :key then args[:keys] |= [edit.key]
          when :keys then args[:complete] = false
          else args[:certain] = false
          end
        end
        args.merge(via: "local", name: name.to_s, group: [name, write])
      end

      # -- walking --

      def walk(node)
        case node
        when nil then nil
        when Prism::ModuleNode, Prism::ClassNode
          walk(node.superclass) if Prism::ClassNode === node
          key = scope_key(node.constant_path, keys)
          in_scope(Scope.new(key, key.start_with?("(") ? "?" : key.gsub("::(singleton)", ""), false)) { walk(node.body) }
        when Prism::SingletonClassNode
          walk(node.expression)
          display = Prism::SelfNode === unwrap(node.expression) ? @nesting.last&.display.to_s : short(node.expression.slice, 40)
          in_scope(Scope.new(singleton_key(node.expression, keys), display, true)) { walk(node.body) }
        when Prism::DefNode then walk_def(node)
        when Prism::CallNode then walk_call(node)
        when Prism::LocalVariableWriteNode
          walk(node.value)
          add_write(node.name, node.value, node, "an assignment")
          (builder = builder_from(node.value)) ? frame.builders[node.name] = builder : frame.builders.delete(node.name)
        when Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
          walk(node.value)
          operator = node.respond_to?(:binary_operator) ? "#{node.binary_operator}=" : node.operator_loc.slice
          add_edit(node.name, :text, nil, node, operator)
        when Prism::LocalVariableTargetNode then add_write(node.name, nil, node, "a multiple assignment or rescue")
        when Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode
          index_edit(node.receiver, node.arguments&.arguments, node)
          node.compact_child_nodes.each { |child| walk(child) }
        when Prism::BeginNode then walk_begin(node)
        when Prism::IfNode, Prism::UnlessNode
          walk(node.predicate)
          branch(node.statements || node) { walk(node.statements) }
          (other = next_branch(node)) && branch(other) { walk(other) }
        when Prism::CaseNode, Prism::CaseMatchNode
          walk(node.predicate)
          node.conditions.each { |condition| branch(condition) { walk(condition) } }
          (other = next_branch(node)) && branch(other) { walk(other) }
        when Prism::WhileNode, Prism::UntilNode
          walk(node.predicate)
          branch(node) { walk(node.statements) }
        when Prism::ForNode
          walk(node.collection)
          branch(node) do
            walk(node.index)
            walk(node.statements)
          end
        when Prism::BlockNode, Prism::LambdaNode then walk_block(node)
        when Prism::AndNode, Prism::OrNode
          walk(node.left)
          branch(node) { walk(node.right) }
        when Prism::RescueModifierNode
          walk(node.expression)
          branch(node) { walk(node.rescue_expression) }
        when Prism::LocalVariableReadNode
          builder, parent = frame.builders[node.name], @parents[node]
          if builder && !(parent && unwrap(parent.receiver).equal?(node)) && builder.escape_lines.size < MAX_LISTED
            builder.escape_lines << node.location.start_line
          end
        else node.compact_child_nodes.each { |child| walk(child) }
        end
      end

      # A block may assign outer locals, but its own locals (including parameters)
      # shadow them. Never plan an outer literal for DB.query(sql) in each { |sql| ... }.
      def walk_block(node)
        params = frame.params
        frame.params = params | parameter_names(node.parameters)
        hidden = [frame.writes, frame.edits, frame.builders].map do |map|
          [map, node.locals.to_h { |name| [name, map.delete(name)] }]
        end
        branch(node) do
          walk(node.parameters)
          walk(node.body)
        end
        hidden.each do |map, saved|
          saved.each { |name, value| value ? map[name] = value : map.delete(name) }
        end
        frame.params = params
      end

      def in_scope(scope)
        @nesting.push(scope)
        @frames.push(body = new_frame(scope.display))
        saved, @ctx = @ctx, []
        yield
        finish_frame(body)
      ensure
        @ctx = saved
        @frames.pop
        @nesting.pop
      end

      def walk_def(node)
        owner = @nesting.last
        path = owner ? owner.display : ""
        label = if node.receiver && !(Prism::SelfNode === unwrap(node.receiver)) then "#{short(node.receiver.slice, 40)}.#{node.name}"
        elsif node.receiver || owner&.singleton || @class_methods.positive? then "#{path.empty? ? 'self' : path}.#{node.name}"
        else path.empty? ? node.name.to_s : "#{path}##{node.name}"
        end
        saved = [@ctx, @rescues, @asserting]
        @ctx, @rescues, @asserting = [], [], 0
        @frames.push(method = new_frame(label, node.name, parameter_names(node.parameters).to_set))
        branch(node) { walk(node.parameters) } # defaults run only when an argument is omitted
        walk(node.body)
        finish_frame(method)
      ensure
        @frames.pop if method
        @ctx, @rescues, @asserting = saved if saved
      end

      def parameter_names(params)
        params = params.parameters if Prism::BlockParametersNode === params
        return [] unless Prism::ParametersNode === params
        [*params.requireds, *params.optionals, params.rest, *params.posts, *params.keywords, params.keyword_rest, params.block]
          .filter_map { |p| p.name if p.respond_to?(:name) && p.name }
      end

      def walk_begin(node)
        rescues = pg_rescues(node.rescue_clause)
        @rescues.push(rescues) if rescues
        walk(node.statements)
        @rescues.pop if rescues
        (clause = node.rescue_clause) && branch(clause) { walk(clause) }
        (other = node.else_clause) && branch(other) { walk(other) }
        walk(node.ensure_clause)
      end

      def pg_rescues(clause)
        found = []
        while clause
          classes = clause.exceptions.filter_map do |exception|
            _, parts = ConstantPath.read(unwrap(exception))
            parts.join("::") if parts && parts.size > 1 && parts.first == :PG
          end
          retries = retries(clause.statements) unless classes.empty?
          classes.each { |klass| found << [klass, clause.location.start_line, retries] }
          clause = next_branch(clause)
        end
        found.empty? ? nil : found
      end

      def retries(node)
        case node
        when nil, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode then nil
        when Prism::RetryNode then "retries with retry"
        else
          if Prism::CallNode === node && node.name == frame.method_name && (node.receiver.nil? || Prism::SelfNode === node.receiver)
            return "retries by calling #{node.name} again"
          end
          node.compact_child_nodes.each { |child| (found = retries(child)) && (return found) }
          nil
        end
      end

      def walk_call(call)
        receiver = unwrap(call.receiver)
        @parents[receiver] = call if receiver
        args = call.arguments&.arguments || []
        if (db = db_receiver(receiver)) && METHODS.key?(call.name)
          record_call(call, *db)
        elsif Prism::LocalVariableReadNode === receiver && (builder = frame.builders[receiver.name])
          builder_chain(builder, call)
        elsif call.name == :to_sql && receiver && args.empty? && call.block.nil? && @asserting.zero?
          # A chained DB.build(...).where(...).to_sql is known only after visiting its receiver.
          check_to_sql = true
        elsif call.name == :sql && arel?(receiver) && args.size == 1
          sql = sql_value(args.first, env_at(call))
          unless sql.kind == "literal"
            detail = sql.interpolations.any? ? "interpolates #{sql.interpolations.map { |i| i[:code] }.join(', ')}" : sql.reason
            hint("arel_sql", call, "composes #{sql.kind} SQL into an Active Record relation (#{detail})")
          end
        end
        call_edits(call, receiver, args)

        asserting = call.receiver.nil? && (call.name == :expect || call.name.start_with?("assert", "refute"))
        class_methods = call.name == :class_methods && call.receiver.nil? && call.block
        @asserting += 1 if asserting
        @class_methods += 1 if class_methods
        walk(call.receiver)
        if check_to_sql && !builder_from(receiver)
          hint("to_sql", call, "renders an Active Record relation (or builder) to SQL text; qsql can't take rendered SQL, " \
                               "so write the relation's SQL into a declaration with binds")
        end
        walk(call.arguments)
        walk(call.block)
      ensure
        @asserting -= 1 if asserting
        @class_methods -= 1 if class_methods
      end

      def call_edits(call, receiver, args)
        return unless Prism::LocalVariableReadNode === receiver
        name = receiver.name
        if call.name == :[]= || call.name == :store
          index_edit(receiver, args, call)
        elsif call.name == :merge! || call.name == :update
          hash = unwrap(args.first)
          if args.size == 1 && (Prism::HashNode === hash || Prism::KeywordHashNode === hash) &&
             hash.elements.all? { |e| Prism::AssocNode === e && Prism::SymbolNode === e.key }
            hash.elements.each { |e| add_edit(name, :key, Migrate.clean(e.key.unescaped), call, call.name) }
          else
            add_edit(name, :keys, nil, call, call.name)
          end
        elsif TEXT_EDITS.include?(call.name) then add_edit(name, :text, nil, call, call.name)
        elsif KEY_REMOVALS.include?(call.name) then add_edit(name, :remove, nil, call, call.name)
        end
      end

      def index_edit(receiver, args, node)
        receiver = unwrap(receiver)
        return unless Prism::LocalVariableReadNode === receiver
        key = unwrap(args&.first)
        if Prism::SymbolNode === key || Prism::StringNode === key
          add_edit(receiver.name, :key, Migrate.clean(key.unescaped), node, "[]=")
        else
          add_edit(receiver.name, :keys, nil, node, "[]=")
        end
      end

      def add_write(name, value, node, how)
        (frame.writes[name] ||= []) << Write.new(value, node.location.start_offset, node.location.start_line, @ctx.dup, how)
      end

      def add_edit(name, kind, key, node, what)
        (frame.edits[name] ||= []) << Edit.new(kind, key, node.location.start_offset, node.location.start_line, what)
      end

      def db_receiver(node)
        case node
        when Prism::ConstantReadNode then ["DB", false] if node.name == :DB
        when Prism::ConstantPathNode then ["::DB", false] if node.parent.nil? && ConstantPath.leaf(node) == :DB
        when Prism::CallNode
          if node.name == :prepared && node.block.nil? && (inner = db_receiver(unwrap(node.receiver)))
            [inner.first, true]
          end
        end
      end

      def arel?(node)
        (Prism::ConstantReadNode === node && node.name == :Arel) ||
          (Prism::ConstantPathNode === node && node.parent.nil? && ConstantPath.leaf(node) == :Arel)
      end

      def builder_from(node)
        node = unwrap(node)
        while Prism::CallNode === node
          return @builder_of[node] if @builder_of.key?(node)
          return if BUILDER_TERMINALS.include?(node.name)
          node = unwrap(node.receiver)
        end
        frame.builders[node.name] if Prism::LocalVariableReadNode === node
      end

      def hint(code, call, message)
        loc = call.location
        @hints << { code:, file: @file, line: loc.start_line, column: loc.start_column + 1, location: "#{@file}:#{loc.start_line}",
                    enclosing: frame.label, source: source_line(loc.start_line), message: }
      end

      def source_line(line) = short(@lines[line - 1].to_s, 160)

      # -- DB calls --

      def record_call(call, receiver, prepared)
        loc = call.location
        rec = Call.new(file: @file, line: loc.start_line, column: loc.start_column + 1, db_method: call.name,
                       receiver:, enclosing: frame.label, source: source_line(loc.start_line))
        rec.prepared = prepared
        @calls << rec
        @rescues.flatten(1).uniq.each { |klass, line, retries| pg_rescue(rec, klass, line, retries) }
        rec.warn("rendered_sql", rendering_message(call.name)) if RENDERING.include?(call.name)
        return unless SQL_METHODS.include?(call.name)

        env = env_at(call)
        args = call.arguments&.arguments || []
        index = call.name == :query_decorator ? 1 : 0
        sql = sql_value(args[index], env)
        sql.via ||= "inline"
        scan = scan(sql)
        rec.sql = sql_hash(sql, scan)
        rec.static_sql = sql.text.dup.freeze if sql.kind == "literal" && scan && !scan.error
        sql.notes.each { |code, message| rec.warn(code, message) }
        dynamic_warning(rec, sql)
        statement_warnings(rec, scan, rec.line) if scan
        if call.name == :build
          builder = Builder.new(rec, @ctx.dup, [], [], Set.new, scan, sql)
          @builder_of[call] = builder
          @builders << builder
          builder_chain(builder, @parents[call]) if @parents[call]
          return
        end

        info = call_args(args.drop(index + 1), env, scan)
        group = info.delete(:group)
        rec.args = info.slice(:style, :via, :name, :keys)
        rec.args[:keys_complete] = info[:complete] && info[:certain] if info.key?(:complete)
        rec.args.compact!
        bind_warnings(rec, sql, scan, info, call.name) if scan && !scan.error
        if group && !RENDERING.include?(call.name)
          name, write = group
          (frame.arg_uses[[name, write.object_id]] ||= []) << [rec, name.to_s]
        end
        parent = @parents[call]
        rec.qsql = suggestion(call.name, scan, parent)
        contract_warnings(rec, call.name, scan, first?(parent)) if QUERY_METHODS.include?(call.name)
      end

      def scan(sql)
        Migrate.send(:scan_sql, sql.text) if sql.text && spend(0, sql.text.bytesize)
      end

      def sql_hash(sql, scan)
        h = { kind: sql.kind, via: sql.via, name: sql.name, defined_at: sql.defined_at }
        if scan && !scan.error
          h.merge!(statement: scan.statement, statements: scan.statements, binds: scan.binds, binds_complete: sql.complete)
          h[:columns] = scan.columns if sql.complete && scan.statements == 1
        end
        h[:interpolations] = sql.interpolations unless sql.interpolations.empty?
        h[:reason] = sql.reason || (scan&.error && "SQL text can't be lexed: #{scan.error}") || (BUDGET if sql.text && !scan)
        h.compact
      end

      def first?(parent)
        return false unless parent
        (parent.name == :first && parent.arguments.nil?) ||
          (parent.name == :[] && parent.arguments&.arguments&.size == 1 && unwrap(parent.arguments.arguments.first).slice == "0")
      end

      def suggestion(method, scan, parent)
        first = first?(parent)
        case method
        when :query, :query_hash, :query_each, :query_each_hash, :query_decorator then first ? "one" : "many"
        when :query_single then scan&.columns.to_i > 1 ? (first ? "one" : "tuples") : (first ? "value" : "column")
        else METHODS.fetch(method).last
        end
      end

      def rendering_message(method)
        case method
        when :escape_string then "quotes a value into SQL text; qsql sends values as binds, so pass it as :name instead"
        when :param_encoder then "renders values into SQL text; qsql sends values as binds, so declare the SQL with :names instead"
        else "DB.#{method} renders values into SQL text for composition; qsql never renders binds, so move this SQL into " \
             "a declaration with :binds (or an optional part)"
        end
      end

      def pg_rescue(rec, klass, line, retries)
        message = +"rescue #{klass} (line #{line}) may stop matching with qsql's Rails sources: "
        if (rails = RAILS_ERRORS[klass])
          message << "they raise #{rails} with the PG error as cause, so rescue #{rails}"
        else
          message << "verify the translated Active Record exception and its cause before changing the rescue"
        end
        message << "; this rescue #{retries}" if retries
        rec.warn("pg_rescue", message)
      end

      def dynamic_warning(rec, sql, line = rec.line, what = "SQL")
        detail = case sql.kind
        when "interpolated" then "interpolates #{sql.interpolations.map { |i| i[:code] }.join(', ')}"
        when "dynamic" then "is dynamic: #{sql.reason}"
        end
        rec.warn("dynamic_sql", "#{what} #{detail}; declare static SQL with :binds for values and optional parts or " \
                                "fragments for structure", line) if detail
      end

      def statement_warnings(rec, scan, line, what = nil)
        return if scan.error
        prefix = what ? "#{what}: " : ""
        scan.list_binds.each do |name, kind|
          case kind
          when :array
            rec.warn("array_constructor_bind", "#{prefix}ARRAY[:#{name}] takes one element in qsql; if MiniSql expands a " \
                     "list here, bind :#{name} directly with the array cast. Check empty arrays: ARRAY[NULL] has one " \
                     "element, but a bound [] has none", line)
          when :not_in
            rec.warn("in_list_bind", "#{prefix}NOT IN (:#{name}) relies on MiniSql rendering an Array as a list; write " \
                     "<> ALL(:#{name}) and check empty arrays: MiniSql renders NOT IN (NULL), which matches no rows, " \
                     "but <> ALL('{}') matches every row", line)
          when :in
            rec.warn("in_list_bind", "#{prefix}IN (:#{name}) relies on MiniSql rendering an Array as a list; a qsql bind " \
                     "is one typed value, so write = ANY(:#{name})", line)
          end
        end
        rec.warn("positional_binds", "#{prefix}$n parameters aren't supported; qsql takes named binds (:name) only", line) if scan.dollars.positive?
        if scan.statements > 1
          rec.warn("multiple_statements", "#{prefix}#{scan.statements} statements in one string; qsql prepares one statement " \
                                          "per query, so split them (in a transaction if they must commit together)", line)
        end
        if scan.temp_table
          rec.warn("temp_table", "#{prefix}creates a temporary table: session state on a pooled connection, and qsql can't " \
                                 "describe or check statements that use it before it exists; prefer a CTE or unnest(:arrays)", line)
        end
      end

      def bind_warnings(rec, sql, scan, info, method)
        if info[:style] == "positional"
          count = scan.questions
          rec.warn("positional_binds", "#{count.zero? ? 'positional' : "#{count} positional ?"} bind#{'s' unless count == 1} " \
                                       "filled from positional arguments; qsql only takes named binds, so name each value " \
                                       "(:id) and pass keywords")
        end
        keys = info[:keys] || []
        quoted = keys & scan.quoted_names
        if quoted.any?
          rec.warn("quoted_bind", "MiniSql can substitute #{quoted.map { |k| ":#{k}" }.join(', ')} inside quoted SQL; " \
                                  "qsql leaves quoted text unchanged. Move values outside quotes, e.g. :days::int * INTERVAL '1 day'")
        end
        return if RENDERING.include?(method) || !%w[named none].include?(info[:style])
        source = info[:name] || "the call"
        if sql.complete && info[:certain] != false && (extra = keys - scan.binds - quoted).any?
          rec.warn("extra_binds", "#{source} passes #{extra.map { |k| ":#{k}" }.join(', ')} that the SQL doesn't use; " \
                                  "a qsql call takes exactly the statement's binds")
        end
        if info[:complete] && info[:certain] && (missing = scan.binds - info[:keys]).any?
          rec.warn("missing_binds", "SQL uses #{missing.map { |k| ":#{k}" }.join(', ')} but #{source} doesn't pass " \
                                    "#{missing.size == 1 ? 'it' : 'them'}")
        end
      end

      def contract_warnings(rec, method, scan, first)
        if method == :query_each || method == :query_each_hash
          rec.warn("result_contract", "#{method} streams rows; qsql loads the whole result, so page through large results by key")
        end
        if method == :query_hash || method == :query_each_hash
          rec.warn("result_contract", "#{method} yields String-keyed Hashes; qsql rows have readers (row.col) and to_h with " \
                                      "Symbol keys, so update consumers that index row[\"col\"]")
        end
        return unless scan && !scan.error && scan.statements == 1 && scan.statement
        if method == :query_single && scan.columns.to_i > 1
          rec.warn("result_contract", "query_single flattens #{scan.columns} selected columns into one Array" \
                                      "#{' (.first takes the first)' if first}; qsql column and value need exactly one " \
                                      "column, so read one/many (or tuples) and unpack explicitly")
        elsif method == :exec && scan.returns_rows
          returning = !ROW_WORDS.include?(scan.statement.downcase)
          rec.warn("result_contract", "DB.exec returns the affected row count but this " \
                                      "#{returning ? "#{scan.statement} ... RETURNING" : scan.statement} returns rows; a qsql " \
                                      "exec must return no columns, so declare value/one/many " \
                                      "#{returning ? 'or drop RETURNING' : '(e.g. SELECT EXISTS(...) as a value)'}")
        elsif method != :exec && scan.returns_rows == false && %w[INSERT UPDATE DELETE MERGE].include?(scan.statement)
          rec.warn("result_contract", "#{scan.statement} without RETURNING returns no columns; qsql #{rec.qsql} needs " \
                                      "columns, so declare exec (rows affected) or add RETURNING")
        end
      end

      # -- MiniSql builders --

      def builder_chain(builder, call)
        while call
          if BUILDER_TERMINALS.include?(call.name)
            builder.terminals << [call.name, call.location.start_line, @parents[call]]
            return
          end
          builder.parts << [call, !prefix?(@ctx, builder.ctx), env_at(call)]
          call = @parents[call]
        end
      end

      def finish_builder(builder)
        rec = builder.call
        parts = builder.parts.map do |call, conditional, env|
          args = call.arguments&.arguments || []
          part = { method: call.name.to_s, line: call.location.start_line, conditional: }
          hash = unwrap(args.first)
          if call.name == :sql_literal && (Prism::HashNode === hash || Prism::KeywordHashNode === hash)
            assocs = hash.elements.grep(Prism::AssocNode)
            part[:markers] = assocs.filter_map { |e| Migrate.clean(e.key.unescaped) if Prism::SymbolNode === e.key }
            assocs.each { |e| builder_sql(rec, part, e.value, env, [], "sql_literal") }
          elsif !BUILDER_VALUES.include?(call.name) && call.name != :sql_literal && args.any?
            builder_sql(rec, part, args.first, env, args.drop(1), call.name)
          end
          part
        end
        markers = builder.scan&.markers || []
        rec.builder = { markers:, parts:, terminals: builder.terminals.map { |name, line, _| { method: name.to_s, line: } },
                        escapes: !builder.escape_lines.empty? }
        builder.escape_lines.each do |line|
          rec.warn("builder_escape", "builder used outside its call chain; check helpers and plugin hooks for filters, " \
                                     "joins and binds the inspector can't see", line)
        end
        sections = markers.empty? ? "" : " (#{markers.map { |m| "/*#{m}*/" }.join(', ')})"
        rec.warn("builder", "MiniSql builder assembles SQL at runtime#{sections}; declare each optional section as a qsql " \
                            "part (Query.optional) and pick them with Query.build(...).use(...); MiniSql wraps each where " \
                            "in parentheses and ANDs them, qsql inserts a part verbatim")
        return unless builder.terminals.size == 1
        name, _, parent = builder.terminals.first
        return unless QUERY_METHODS.include?(name)
        scan = builder.scan if builder.sql.complete
        rec.qsql = suggestion(name, scan, parent)
        contract_warnings(rec, name, scan, first?(parent))
      end

      def builder_sql(rec, part, node, env, rest, method)
        sql = sql_value(node, env)
        part[:sql] = sql.kind
        dynamic_warning(rec, sql, part[:line], "#{method} part")
        return unless (scan = scan(sql)) && !scan.error
        part[:binds] = scan.binds
        statement_warnings(rec, scan, part[:line], "#{method} part")
        if rest.any? && !(Prism::KeywordHashNode === unwrap(rest.first) || Prism::HashNode === unwrap(rest.first))
          rec.warn("positional_binds", "#{method} part fills #{scan.questions} positional ? bind(s); qsql only takes named " \
                                       "binds, so name each value (:id)", part[:line])
        end
      end

      def finish_frame(done)
        done.arg_uses.each_value do |uses|
          next if uses.size < 2
          uses.each do |rec, name|
            others = uses.reject { |other, _| other.equal?(rec) }.map { |other, _| "#{other.label} (line #{other.line})" }.uniq
            rec.warn("shared_args", "#{name} is also passed to #{others.join(', ')}; build each call's keywords " \
                                    "separately (e.g. #{name}.slice(...))")
          end
        end
      end
    end
    private_constant :FileInspector
  end
end
