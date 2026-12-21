# frozen_string_literal: true

require "json"
require "qsql/constant_path"
require "set"

module Qsql
  # Offline Prism static Ruby caller search for a named query or variant.
  # Parses files only; never loads, requires, or executes scanned code.
  module Callers
    NON_CALL = Set[
      :optional, :has_many, :row, :custom_plan, :index_by, :group_by, :skip_if_empty,
      :compile!, :prepare!, :prepared?, :compiled?, :label, :name, :sql, :params,
      :columns, :arity, :write?, :write_reason, :keyed, :empty_bind, :associations,
      :plans, :known_statements, :row_class, :row_source, :location, :source_path, :combinations
    ].freeze
    SENDS = Set[:send, :public_send, :__send__].freeze
    private_constant :NON_CALL, :SENDS

    def self.run(name, paths, facade: nil, json: false, out: $stdout)
      report = search(name, paths, facade:)
      out.puts json ? JSON.pretty_generate(report) : text(report)
      report[:errors].empty? ? 0 : 1
    end

    def self.parse_target(name)
      base, raw = name.to_s.match(/\A(?:::)?([A-Z]\w*(?:::[A-Z]\w*)*)(?:\[([^\[\]]*)\])?\z/)&.captures
      raise DefinitionError, "invalid query name #{name.inspect}; use Namespace::Query or Namespace::Query[part,...]" unless base
      return [base, base.split("::").map(&:to_sym).freeze, nil] unless raw

      parts = raw.split(",", -1).map(&:strip)
      raise DefinitionError, "invalid variant parts in #{name.inspect}; use Namespace::Query[part,...]" if parts.empty? || parts.any? { |p| !p.match?(/\A\w+\z/) }
      [base, base.split("::").map(&:to_sym).freeze, parts.uniq.sort.freeze]
    end

    def self.search(name, paths, facade: nil)
      if facade
        raise DefinitionError, "invalid facade constant #{facade.inspect}" unless facade.match?(/\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/)
        facade = facade.delete_prefix("::").split("::").map(&:to_sym)
      end
      query, const_parts, variant = parse_target(name)
      errors, seen, matches, scanned, prefix = [], Set.new, [], 0, "#{Dir.pwd}/"
      Array(paths).each do |raw|
        (File.directory?(raw) ? Dir[File.join(raw, "**/*.rb")].sort : [raw]).each do |file|
          display = File.expand_path(file).delete_prefix(prefix)
          next errors << { file: raw.delete_prefix(prefix), message: "No such file or directory" } unless File.file?(file)
          next unless seen.add?(File.realpath(file))

          source = File.binread(file)
          parsed = Prism.parse(source, filepath: file)
          unless parsed.success?
            err = parsed.errors.first
            next errors << { file: display, message: "syntax error#{":#{err.location.start_line}" if err&.location}: #{err&.message || 'could not parse'}" }
          end
          scanned += 1
          utf8 = source.dup.force_encoding(Encoding::UTF_8)
          utf8 = utf8.encode(Encoding::UTF_8, Encoding::BINARY, invalid: :replace, undef: :replace) unless utf8.valid_encoding?
          visitor = Visitor.new(const_parts, variant, display, utf8.lines, facade)
          visitor.visit(parsed.value)
          matches.concat(visitor.matches)
        rescue SystemCallError, IOError => e
          errors << { file: display || file.delete_prefix(prefix), message: e.message }
        end
      end
      # Helpers can precede the build or live in another scanned file.
      if variant && matches.none? { |m| m[:kind] == "build" }
        matches.reject! { |m| m[:kind] == "use" }
      end
      callers = matches.uniq { |m| m.values_at(:file, :line, :column, :kind, :certainty, :variant, :reason) }.sort_by { |m| [m[:file], m[:line], m[:column]] }
      certain = callers.count { |m| m[:certainty] == "certain" }
      {
        target: variant ? "#{query}[#{variant.join(',')}]" : query, query:, variant:, files_scanned: scanned,
        summary: { certain:, uncertain: callers.size - certain, files_scanned: scanned, errors: errors.size },
        callers:, errors:
      }
    end

    def self.text(report)
      lines = report[:callers].map do |m|
        tag = m[:variant]&.any? ? "[#{m[:variant].join(',')}] " : ""
        note = m[:reason] ? "  # #{m[:reason]}" : ""
        "#{m[:certainty].ljust(9)} #{m[:kind].ljust(9)} #{m[:location]}  #{tag}#{m[:source]}#{note}".rstrip
      end
      report[:errors].each { |e| lines << "error     #{e[:file]}: #{e[:message]}" }
      s = report[:summary]
      summary = +"#{s[:certain]} certain, #{s[:uncertain]} uncertain (#{s[:files_scanned]} #{s[:files_scanned] == 1 ? 'file' : 'files'} scanned)"
      summary << "; #{s[:errors]} #{s[:errors] == 1 ? 'error' : 'errors'}" if s[:errors].positive?
      (lines << summary).join("\n")
    end

    class Visitor < Prism::Visitor
      attr_reader :matches

      def initialize(const_parts, target_variant, file, lines, facade)
        @facade = facade
        @const_parts, @target_variant, @file, @lines = const_parts, target_variant, file, lines
        @namespace, @leaf, @matches, @nesting, @pipeline_vars = const_parts[0...-1], const_parts.last, [], [], []
      end

      def visit_module_node(node) = push_scope(declaration_path(node.constant_path)) { super }
      alias_method :visit_class_node, :visit_module_node
      def visit_singleton_class_node(node) = (visit(node.expression); push_scope(nil) { visit(node.body) })
      def visit_def_node(node) = with_pipeline_vars([]) { super }

      # Prism's local read depth counts intervening blocks, including blocks
      # that shadow a pipeline parameter with a different binding of the same name.
      def visit_block_node(node) = with_pipeline_vars(@pipeline_vars + [nil]) { super }
      def visit_lambda_node(node) = with_pipeline_vars(@pipeline_vars + [nil]) { super }

      # Only suggest a local invocation across adjacent statements in one body.
      # Don't follow aliases, helpers, assignments in branches or captured locals.
      def visit_statements_node(node)
        return super unless @facade
        local = nil
        node.body.each do |stmt|
          expr = Prism::LocalVariableWriteNode === stmt ? stmt.value : stmt
          if local && Prism::CallNode === expr && expr.name == :call && facade_receiver?(expr.receiver) &&
             local_read?(unwrap(expr.arguments&.arguments&.first), local)
            record(expr, { certainty: "uncertain", reason: "possible local invocation; final variant unknown" }, "call")
          end
          visit(stmt)
          next if local && local_use?(stmt, local)
          local = Prism::LocalVariableWriteNode === stmt && matching_build?(invocation_base(expr)) ? stmt.name : nil
        end
      end

      def visit_constant_read_node(node) = record_ref(node, match_expr(node))
      def visit_constant_path_node(node)
        return if record_ref(node, match_expr(node))
        p = unwrap(node.parent)
        visit(node.parent) if p && !(Prism::ConstantReadNode === p || Prism::ConstantPathNode === p || Prism::SelfNode === p)
      end

      def visit_call_node(call)
        if call.name == :pipeline && Prism::BlockNode === call.block
          visit(call.receiver) if call.receiver
          visit(call.arguments) if call.arguments
          param = pipeline_param(call.block.parameters) if pipeline_source?(call.receiver)
          return with_pipeline_vars(@pipeline_vars + [param]) { visit(call.block.body) }
        end
        args = call.arguments&.arguments || []
        if call.name == :subquery && (call.receiver.nil? || Prism::SelfNode === call.receiver) &&
           args.size >= 2 && (hit = match_expr(args[1]))
          record(call, hit, "subquery")
          return visit_rest(args[1], [args.first, *args.drop(2)], call.block)
        elsif call.name == :build && build_base?(call.receiver)
          reason = "variant selection and execution unknown at .build" if @target_variant
          record(call, { certainty: reason ? "uncertain" : "certain", reason: }, "build")
          return visit_rest(call.receiver, args, call.block)
        elsif call.name == :use && @target_variant && (reason = use_reason(call.receiver))
          part = unwrap(args.first)
          if Prism::SymbolNode === part && @target_variant.include?(part.unescaped)
            record(call, { certainty: "uncertain", variant: [part.unescaped], reason: }, "use")
          end
        elsif call.name == :call && call.receiver
          if (hit = match_expr(call.receiver))
            return record(call, hit, hit[:dynamic] ? "dynamic" : "call") && visit_rest(call.receiver, args, call.block)
          elsif (hit = args.first && match_expr(args.first))
            if facade_receiver?(call.receiver)
              # Point at the query even when the first line just says `DB.call(`.
              record(args.first, hit, "call")
            elsif pipeline_receiver?(call.receiver)
              record(call, hit, "pipeline")
            else
              record(call, hit.merge(certainty: "uncertain", reason: hit[:reason] || "passed to .call on unknown receiver (possible pipeline)"), "pipeline")
              visit(call.receiver)
            end
            return visit_rest(args.first, args[1..], call.block)
          elsif facade_receiver?(call.receiver) && matching_build?(invocation_base(args.first))
            reason = "final variant unknown at invocation" if @target_variant
            record(call, { certainty: reason ? "uncertain" : "certain", reason: }, "call")
          end
        elsif SENDS.include?(call.name) && call.receiver && (hit = match_expr(call.receiver))
          meth = args.first && static_name(args.first)
          if meth == "call"
            record(call, hit, hit[:dynamic] ? "dynamic" : "call")
          elsif !(meth && NON_CALL.include?(meth.to_sym))
            record(call, hit.merge(certainty: "uncertain", reason: hit[:reason] || "dynamic dispatch via #{call.name}"), "dynamic")
          end
          return visit_rest(call.receiver, args, call.block)
        elsif NON_CALL.include?(call.name) && call.receiver && match_expr(call.receiver)
          return visit_rest(call.receiver, args, call.block)
        elsif (call.name == :const_get || call.name == :variant || call.name == :with) && (hit = match_expr(call))
          return record_ref(call, hit) && visit_rest(call, [], call.block)
        end
        super
      end

      private

      def push_scope(path)
        @nesting.push(path || [Object.new])
        yield
      ensure
        @nesting.pop
      end

      def with_pipeline_vars(vars)
        saved, @pipeline_vars = @pipeline_vars, vars
        yield
      ensure
        @pipeline_vars = saved
      end

      # With an explicit facade, don't assume another constant or a computed
      # receiver is the facade. Keep ordinary connection.pipeline blocks.
      def pipeline_source?(receiver)
        return true unless @facade
        node = unwrap(receiver)
        node = unwrap(node.receiver) while unprepared_call?(node)
        facade_receiver?(node) || Prism::LocalVariableReadNode === node || Prism::InstanceVariableReadNode === node ||
          (Prism::CallNode === node && node.variable_call?)
      end

      def pipeline_param(params)
        case params
        when Prism::BlockParametersNode then (f = params.parameters&.requireds&.first; f.name if Prism::RequiredParameterNode === f)
        when Prism::NumberedParametersNode then :_1
        else :it if defined?(Prism::ItParametersNode) && Prism::ItParametersNode === params
        end
      end

      def pipeline_receiver?(node)
        n = unwrap(node)
        n = unwrap(n.receiver) while unprepared_call?(n)
        (Prism::LocalVariableReadNode === n && @pipeline_vars[-1 - n.depth] == n.name) ||
          (defined?(Prism::ItLocalVariableReadNode) && Prism::ItLocalVariableReadNode === n && @pipeline_vars.last == :it)
      end

      def unprepared_call?(node)
        Prism::CallNode === node && node.name == :unprepared && node.receiver &&
          node.call_operator_loc&.slice == "." && !node.arguments && !node.block
      end

      def facade_receiver?(receiver)
        return unless @facade
        abs, parts = raw_const(unwrap(receiver))
        parts && const_matches?(abs, parts, target: @facade)
      end

      def local_read?(node, name) = Prism::LocalVariableReadNode === node && node.name == name

      def local_use?(stmt, name)
        if (Prism::IfNode === stmt || Prism::UnlessNode === stmt) && !stmt.end_keyword_loc
          stmt = stmt.statements.body.first
        end
        Prism::CallNode === stmt && stmt.name == :use && local_read?(stmt.receiver, name)
      end

      def invocation_base(node)
        node = unwrap(node)
        node = unwrap(node.receiver) while Prism::CallNode === node && node.name == :use
        node
      end

      def matching_build?(node)
        Prism::CallNode === node && node.name == :build && build_base?(node.receiver)
      end

      def build_base?(receiver)
        node = unwrap(receiver)
        return if Prism::CallNode === node && node.name != :const_get
        hit = extract_expr(node)
        hit && !hit[:dynamic]
      end

      def use_reason(receiver)
        node = invocation_base(receiver)
        if matching_build?(node)
          "matching part; final variant and execution unknown"
        elsif Prism::LocalVariableReadNode === node || Prism::InstanceVariableReadNode === node ||
              (Prism::CallNode === node && node.variable_call?)
          "matching part; .use receiver unknown"
        end
      end

      def match_expr(node)
        raw = extract_expr(unwrap(node))
        return unless raw
        return raw.merge(certainty: "uncertain") if raw[:reason]
        if @target_variant.nil?
          raw[:dynamic_variant] ? raw.merge(certainty: "uncertain", reason: "dynamic variant arguments") : raw.merge(certainty: "certain")
        elsif raw[:dynamic_variant]
          (raw[:variant] - @target_variant).empty? ? raw.merge(certainty: "uncertain", reason: "dynamic variant arguments") : nil
        elsif raw[:variant] == @target_variant
          raw.merge(certainty: "certain")
        end
      end

      def extract_expr(node)
        case node
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          if (abs, parts = raw_const(node)) && parts
            { variant: [], dynamic_variant: false } if const_matches?(abs, parts)
          elsif Prism::ConstantPathNode === node && node.parent && ConstantPath.leaf(node) == @leaf
            { variant: [], dynamic_variant: false, dynamic: true, reason: "dynamic namespace receiver for ::#{@leaf}" }
          end
        when Prism::CallNode
          if (node.name == :variant || node.name == :with) && node.receiver && (inner = extract_expr(unwrap(node.receiver)))
            return inner if node.name == :with
            static, dyn = [], false
            (node.arguments&.arguments || []).each { |a| Prism::SymbolNode === unwrap(a) ? (static << unwrap(a).unescaped) : (dyn = true) }
            inner.merge(variant: (inner[:variant] + static).uniq.sort, dynamic_variant: inner[:dynamic_variant] || dyn)
          elsif node.name == :const_get && (arg = node.arguments&.arguments&.first)
            ns = const_get_ns(node.receiver)
            if ns && (lit = static_name(arg))
              parts = lit.delete_prefix("::").split("::", -1).map(&:to_sym)
              { variant: [], dynamic_variant: false } if (lit.start_with?("::") ? parts : ns + parts) == @const_parts
            elsif ns == @namespace && !@namespace.empty?
              { variant: [], dynamic_variant: false, dynamic: true, reason: "dynamic constant lookup on #{@namespace.join('::')} via const_get" }
            end
          end
        end
      end

      def const_get_ns(recv)
        return (@nesting.last&.all?(Symbol) ? @nesting.last : []) if recv.nil? || Prism::SelfNode === recv
        abs, parts = raw_const(unwrap(recv))
        return unless parts
        parts == [:Object] || parts == [:Kernel] ? [] : (const_matches?(abs, parts, target: @namespace) ? @namespace : nil)
      end

      def const_matches?(abs, parts, target: @const_parts)
        return parts == target if abs
        @nesting.reverse_each { |scope| return true if scope.all?(Symbol) && scope + parts == target }
        parts == target
      end

      def raw_const(node) = ConstantPath.read(node, @nesting.last)

      def declaration_path(node)
        absolute, parts = raw_const(node)
        return unless parts
        return parts if absolute || @nesting.empty?
        @nesting.last + parts if @nesting.last.all?(Symbol)
      end

      def static_name(node)
        node = unwrap(node)
        case node
        when Prism::SymbolNode, Prism::StringNode then node.unescaped
        when Prism::InterpolatedStringNode
          node.parts.map(&:unescaped).join if node.parts.all?(Prism::StringNode)
        end
      end

      def unwrap(node)
        while Prism::ParenthesesNode === node && Prism::StatementsNode === node.body && node.body.body.size == 1
          node = node.body.body.first
        end
        node
      end

      def record_ref(node, hit)
        return false unless hit
        reason = hit[:reason] || "referenced without direct .call"
        record(node, hit.merge(certainty: "uncertain", reason:), hit[:dynamic] ? "dynamic" : "reference")
      end

      def record(node, hit, kind)
        loc = kind == "use" ? node.message_loc : node.location
        @matches << {
          file: @file, line: loc.start_line, column: loc.start_column + 1, location: "#{@file}:#{loc.start_line}",
          certainty: hit[:certainty], kind:, variant: hit[:variant]&.any? ? hit[:variant] : nil,
          reason: hit[:reason], source: (@lines[loc.start_line - 1] || "").strip
        }.compact
        true
      end

      def visit_rest(expr, extra_args, block)
        node = unwrap(expr)
        while Prism::CallNode === node && (node.name == :variant || node.name == :with || node.name == :const_get)
          visit(node.arguments) if node.arguments
          node = node.name == :const_get ? nil : unwrap(node.receiver)
        end
        extra_args.each { |arg| visit(arg) }
        visit(block) if block
      end
    end
    private_constant :Visitor
  end
end
