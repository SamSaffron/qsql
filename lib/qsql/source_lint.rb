# frozen_string_literal: true

require "set"
require "qsql/check"
require "qsql/constant_path"

module Qsql
  # A deliberately narrow AST check, not a taint analysis. Recognize direct SQL
  # arguments at declarations in classes/modules that extend Qsql::Queries
  # (including across files checked together via check_files).
  # Do not follow require, resolve arbitrary helpers, track local variables,
  # or resolve dynamic receivers.
  module SourceLint
    CONSTRUCTORS = %i[many one tuples column value exec].freeze
    RETURNS_QUERY = %i[optional has_many index_by group_by skip_if_empty custom_plan row].freeze
    SUBST_METHODS = %i[gsub sub gsub! sub!].freeze
    SAFE_UNARY = %i[freeze strip squish +@ -@].freeze
    MESSAGES = {
      interpolation: "Ruby interpolation in qsql %s SQL; use named binds (e.g. :id) for values " \
                     "or static optional parts selected with .variant(...) for SQL structure",
      non_static: "Non-literal SQL in qsql %s; --static-sql rejects constants, variables and helper calls. " \
                  "Use named binds (e.g. :id) for values, fragments ({name}) or .variant(...) for structure",
      dynamic: "Dynamic string construction in qsql %s SQL; use named binds (e.g. :id) for values, " \
               "fragments ({name}) for shared SQL, or static optional parts selected with .variant(...) for SQL structure",
      subquery: "Non-literal import in qsql %s; --static-sql accepts only a literal name, a query constant or " \
                "Query.variant(:part, ...) with literal symbols, and binds: { from: :to } with literal symbols"
    }.freeze
    private_constant :CONSTRUCTORS, :RETURNS_QUERY, :SUBST_METHODS, :SAFE_UNARY, :MESSAGES

    module Helpers
      def unwrap(node)
        node = node.body.body.last while Prism::ParenthesesNode === node && Prism::StatementsNode === node.body && !node.body.body.empty?
        node
      end

      def implicit_or_self?(call) = call.receiver.nil? || Prism::SelfNode === unwrap(call.receiver)

      def raw_const(node, ns = nil) = ConstantPath.read(node, ns)

      def declaration_path(node, ns)
        abs, parts = raw_const(node, ns)
        abs ? parts : (ns + parts if ns.all?(Symbol)) if parts
      end

      def candidate_paths(node, ns)
        abs, parts = raw_const(node, ns)
        return [] unless parts

        abs ? [parts] : (ns.all?(Symbol) ? ns.size.downto(0).map { |d| ns[0, d] + parts } : [parts])
      end

      def qsql_args?(call, ns) = call.arguments&.arguments&.any? { |a| candidate_paths(unwrap(a), ns).include?(%i[Qsql Queries]) }
      def self_ext?(n, ns) = Prism::CallNode === n && n.name == :extend && implicit_or_self?(n) && qsql_args?(n, ns)
      def self_inc?(n, ns) = Prism::CallNode === n && (n.name == :include || n.name == :prepend) && implicit_or_self?(n) && qsql_args?(n, ns)
    end
    extend Helpers
    private_constant :Helpers

    class << self
      def check(path, static_sql: false) = check_files([path], static_sql:)

      def check_files(paths, static_sql: false)
        slots, asts = parse_files(paths)
        return slots.map(&:last) if asts.empty?

        st = prescan_all(asts)
        slots.flat_map do |slot|
          next [slot[1]] if slot[0] == :error

          visitor = Visitor.new(st, slot[3], static_sql:)
          visitor.visit(slot[2])
          visitor.findings.sort_by { |loc, _, _| loc.start_offset }.map do |loc, kind, method|
            Check::Result.new("source lint", "#{slot[1]}:#{loc.start_line}", :fail, MESSAGES.fetch(kind) % method)
          end
        end
      end

      private

      def parse_files(paths)
        prefix, seen, slots, asts = "#{Dir.pwd}/", Set.new, [], []
        Array(paths).each do |path|
          key = begin; File.realpath(path); rescue SystemCallError; File.expand_path(path); end
          next unless seen.add?(key)

          display = path.delete_prefix(prefix)
          if File.exist?(path) && !File.file?(path)
            slots << [:error, Check::Result.new("source lint", display, :fail, "non-regular file cannot be linted; pass a .rb file or directory")]
          elsif (parsed = Prism.parse(File.binread(path), filepath: path)).success?
            slots << [:ast, display, parsed.value, asts.size]
            asts << parsed.value
          else
            err = parsed.errors.first
            loc = err&.location ? "#{display}:#{err.location.start_line}" : display
            slots << [:error, Check::Result.new("source lint", loc, :fail, "Ruby syntax error: #{err&.message || 'could not parse'}")]
          end
        rescue SystemCallError, IOError => e
          slots << [:error, Check::Result.new("source lint", display, :fail, "#{e.class}: #{e.message.lines.first.to_s.strip}")]
        end
        [slots, asts]
      end

      # Single light pre-pass: collect Qsql::Queries extensions/inclusions, per-module
      # extend self / module_function flags, and candidate query constants across files.
      def prescan_all(asts)
        st = { defined: Set.new, ext: Hash.new { |h, k| h[k] = Set.new }, inc: Set.new, self_mod: Set.new, deferred: [], candidates: [] }
        asts.each_with_index { |ast, idx| prescan(ast, [], :top, nil, idx, st) }
        st[:deferred].each do |ns, recv, idx|
          cands = candidate_paths(recv, ns)
          target = cands.find { |p| st[:defined].include?(p) || st[:ext].key?(p) } || cands.first
          st[:ext][target].add(idx) if target
        end
        st[:all_qsql] = st[:ext].keys.to_set
        st[:queries] = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = Set.new } }
        st[:candidates].each do |idx, owner, name, recv, ns|
          hit = recv == :self ? st[:all_qsql].include?(ns) : candidate_paths(recv, ns).any? { |p| st[:all_qsql].include?(p) }
          st[:queries][owner][name].add(idx) if hit
        end
        st[:all_queries] = st[:queries].transform_values { |names| names.keys.to_set }
        st
      end

      def prescan(node, ns, kind, sc, idx, st)
        case node
        when Prism::ModuleNode, Prism::ClassNode
          path = declaration_path(node.constant_path, ns)
          st[:defined].add(path) if path
          prescan(node.body, path || [Object.new], Prism::ModuleNode === node ? :module : :class, nil, idx, st) if node.body
        when Prism::SingletonClassNode
          expr = unwrap(node.expression)
          target = Prism::SelfNode === expr ? (:self if (kind == :module || kind == :class) && ns.all?(Symbol)) : expr
          prescan(node.body, ns, :sclass, target, idx, st) if node.body
        when Prism::DefNode then nil
        when Prism::BlockNode then node.compact_child_nodes.each { |c| prescan(c, ns, :block, nil, idx, st) }
        when Prism::CallNode
          prescan_call(node, ns, kind, sc, idx, st)
          node.compact_child_nodes.each { |c| prescan(c, ns, kind, sc, idx, st) }
        when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode
          path = Prism::ConstantWriteNode === node ? (ns + [node.name] if ns.all?(Symbol)) : declaration_path(node.target, ns)
          if path && (recv = constructor_receiver(node.value))
            st[:candidates] << [idx, path[0...-1], path.last, recv, ns] if recv != :self || ((kind == :module || kind == :class) && ns.all?(Symbol))
          end
          prescan(node.value, ns, kind, sc, idx, st)
        else
          node.compact_child_nodes.each { |c| prescan(c, ns, kind, sc, idx, st) }
        end
      end

      def prescan_call(call, ns, kind, sc, idx, st)
        mod = (kind == :module || kind == :class) && ns.all?(Symbol)
        if self_ext?(call, ns) && mod then st[:ext][ns].add(idx)
        elsif call.name == :extend && !implicit_or_self?(call) && qsql_args?(call, ns)
          st[:deferred] << [ns.dup, unwrap(call.receiver), idx]
        elsif self_inc?(call, ns)
          if kind == :sclass then sc == :self ? st[:ext][ns].add(idx) : (st[:deferred] << [ns.dup, sc, idx] if sc)
          elsif mod then st[:inc].add(ns)
          end
        elsif kind == :module && ns.all?(Symbol) && implicit_or_self?(call) &&
              (call.name == :module_function || (call.name == :extend && call.arguments&.arguments&.any? { |a| Prism::SelfNode === unwrap(a) }))
          st[:self_mod].add(ns)
        end
      end

      def constructor_receiver(node)
        node = unwrap(node)
        return unless Prism::CallNode === node
        return constructor_receiver(node.receiver) if RETURNS_QUERY.include?(node.name) && node.receiver

        implicit_or_self?(node) ? :self : unwrap(node.receiver) if CONSTRUCTORS.include?(node.name)
      end
    end

    class Visitor < Prism::Visitor
      include Helpers
      Scope = Struct.new(:ns, :kind, :qsql_self, :queries, :sclass_target, :in_def)

      attr_reader :findings

      def initialize(st, idx, static_sql: false)
        @static_sql, @findings, @all_qsql, @all_queries, @defined = static_sql, [], st[:all_qsql], st[:all_queries], st[:defined]
        @inc_modules, @self_mod = st[:inc], st[:self_mod]
        @qsql_modules = st[:ext].each_with_object(Set.new) { |(m, idxs), s| s.add(m) if idxs.any? { |i| i != idx } }
        @queries_by_module = Hash.new { |h, k| h[k] = Set.new }
        st[:queries].each { |o, ns| ns.each { |n, idxs| @queries_by_module[o].add(n) if idxs.any? { |i| i != idx } } }
        @scopes = [Scope.new([], :top, false, @queries_by_module[[]], nil, false)]
      end

      def visit_module_node(node)
        visit(node.superclass) if Prism::ClassNode === node
        path = declaration_path(node.constant_path, scope.ns)
        kind = Prism::ModuleNode === node ? :module : :class
        with_scope(Scope.new(path || [Object.new], kind, path ? @qsql_modules.include?(path) : false,
          path ? @queries_by_module[path] : Set.new, nil, scope.in_def)) { visit_scope_body(node.body, path) }
      end
      alias_method :visit_class_node, :visit_module_node

      def visit_singleton_class_node(node)
        visit(node.expression)
        expr, mod = unwrap(node.expression), (scope.kind == :module || scope.kind == :class)
        target = Prism::SelfNode === expr ? (scope.ns if mod && scope.ns.all?(Symbol)) : resolve_const(expr)
        with_scope(Scope.new(scope.ns, :sclass, false, Set.new, target, scope.in_def)) { visit_scope_body(node.body, nil, sclass_target: target) }
        scope.qsql_self = true if Prism::SelfNode === expr && mod && target && @qsql_modules.include?(target)
      end

      def visit_def_node(node)
        visit(node.receiver)
        mod = scope.kind == :module || scope.kind == :class
        def_qsql = if node.receiver.nil?
          if scope.kind == :sclass then scope.sclass_target && qsql_mod?(scope.sclass_target)
          elsif mod then @inc_modules.include?(scope.ns) || (scope.kind == :module && @self_mod.include?(scope.ns) && qsql_mod?(scope.ns))
          end
        elsif Prism::SelfNode === unwrap(node.receiver) then scope.qsql_self || (mod && @all_qsql.include?(scope.ns))
        else candidate_paths(unwrap(node.receiver), scope.ns).any? { |p| qsql_mod?(p) }
        end
        with_scope(Scope.new(scope.ns, :def, !!def_qsql, scope.queries, nil, true)) { visit(node.parameters); visit(node.body) }
      end

      def visit_block_node(node) = with_scope(Scope.new(scope.ns, :block, false, scope.queries, nil, scope.in_def)) { super }

      def visit_constant_write_node(node)
        super
        query?(node.value) ? scope.queries.add(node.name) : scope.queries.delete(node.name) if scope.queries
      end

      def visit_constant_path_write_node(node)
        super
        return unless (path = declaration_path(node.target, scope.ns))

        query?(node.value) ? @queries_by_module[path[0...-1]].add(path.last) : @queries_by_module[path[0...-1]].delete(path.last)
      end

      def visit_call_node(call)
        if call.name == :extend && !implicit_or_self?(call) && qsql_args?(call, scope.ns)
          (resolved = resolve_const(call.receiver)) && @qsql_modules.add(resolved)
        end
        if call.arguments
          if call.name == :optional && query?(call.receiver) then lint_declaration(call, arity: 2)
          elsif CONSTRUCTORS.include?(call.name) && qsql_receiver?(call) then lint_declaration(call, arity: 1)
          elsif call.name == :fragment && qsql_receiver?(call) then lint_declaration(call, arity: 2)
          elsif call.name == :subquery && qsql_receiver?(call) then lint_subquery(call)
          end
        end
        super
      end

      private

      def scope = @scopes.last
      def qsql_mod?(path) = @qsql_modules.include?(path) || @all_qsql.include?(path)

      def with_scope(new_scope)
        @scopes.push(new_scope)
        yield
      ensure
        @scopes.pop
      end

      def visit_scope_body(body, path, sclass_target: nil)
        return visit(body) unless Prism::StatementsNode === body

        body.body.each do |stmt|
          visit(stmt)
          if self_ext?(stmt, scope.ns)
            scope.qsql_self = true
            @qsql_modules.add(path) if path
          elsif sclass_target && self_inc?(stmt, scope.ns)
            @qsql_modules.add(sclass_target)
          end
        end
      end

      def resolve_const(node)
        cands = candidate_paths(unwrap(node), scope.ns)
        cands.find { |p| @qsql_modules.include?(p) || @defined.include?(p) || @queries_by_module.key?(p) } || cands.first
      end

      def qsql_receiver?(call)
        return scope.qsql_self if implicit_or_self?(call)

        candidate_paths(unwrap(call.receiver), scope.ns).any? { |p| @qsql_modules.include?(p) || (scope.in_def && @all_qsql.include?(p)) }
      end

      def query?(node)
        case node = unwrap(node)
        when Prism::ConstantReadNode
          scope.queries&.include?(node.name) || candidate_paths(node, scope.ns).any? { |p| registered_query?(p) }
        when Prism::ConstantPathNode then candidate_paths(node, scope.ns).any? { |p| registered_query?(p) }
        when Prism::CallNode
          (qsql_receiver?(node) && CONSTRUCTORS.include?(node.name)) || (RETURNS_QUERY.include?(node.name) && query?(node.receiver))
        end
      end

      def registered_query?(path)
        owner, name = path[0...-1], path.last
        (@queries_by_module.key?(owner) && @queries_by_module[owner].include?(name)) ||
          (scope.in_def && @all_queries.key?(owner) && @all_queries[owner].include?(name))
      end

      def lint_declaration(call, arity:)
        args = call.arguments.arguments
        if args.any?(Prism::SplatNode)
          found = args.each_with_index.count { |a, i| (Prism::SplatNode === a || i >= arity - 1) && (f = classify(a).first) && (@findings << [*f, call.name]) }
          return flag_non_static(call.arguments.location, call.name) if found.zero?
          return
        end
        return flag_non_static(call.arguments.location, call.name) if args.size != arity

        sql = unwrap(args.last)
        if call.name == :optional && (Prism::HashNode === sql || Prism::KeywordHashNode === sql)
          sql.elements.each do |e|
            if Prism::AssocNode === e then lint_sql(:optional, e.value)
            elsif Prism::AssocSplatNode === e
              (f = e.value && classify(e.value).first) ? (@findings << [*f, :optional]) : flag_non_static(e.location, :optional)
            end
          end
        else
          lint_sql(call.name, sql)
        end
      end

      def flag_non_static(loc, method) = (@findings << [loc, :non_static, method] if @static_sql)

      # An import names a declared query rather than SQL. Report Ruby string
      # building in any argument; --static-sql also requires the literal form.
      def lint_subquery(call)
        args = call.arguments.arguments
        found = false
        args.each do |arg|
          next unless (finding = classify(arg).first)

          @findings << [*finding, :subquery]
          found = true
        end
        return if found || !@static_sql

        name, source, binds, *rest = args
        bad = if !source || !rest.empty? || (binds && !(Prism::KeywordHashNode === binds)) then call.arguments
              elsif !(Prism::SymbolNode === name || Prism::StringNode === name) then name
              elsif !static_source?(source) then source
              elsif binds && !static_renames?(binds) then binds
              end
        @findings << [bad.location, :subquery, :subquery] if bad
      end

      def static_source?(node)
        node = unwrap(node)
        if Prism::CallNode === node && node.name == :variant && !node.block && (node.arguments&.arguments || []).all?(Prism::SymbolNode)
          node = unwrap(node.receiver)
        end
        (Prism::ConstantReadNode === node || Prism::ConstantPathNode === node) && !raw_const(node, scope.ns).nil?
      end

      def static_renames?(node)
        binds = node.elements.first if node.elements.size == 1
        Prism::AssocNode === binds && Prism::SymbolNode === binds.key && binds.key.unescaped == "binds" && Prism::HashNode === binds.value &&
          binds.value.elements.all? { |pair| Prism::AssocNode === pair && Prism::SymbolNode === pair.key && Prism::SymbolNode === pair.value }
      end

      def lint_sql(method, sql)
        node = unwrap(sql)
        if (f = classify(node).first) then @findings << [*f, method]
        elsif @static_sql && !static_string?(node) then flag_non_static(node.location, method)
        end
      end

      # Single recursive classifier returning [finding_or_nil, literal_safe_bool].
      def classify(node)
        return [nil, false] unless node

        case node = unwrap(node)
        when Prism::StringNode then [nil, true]
        when Prism::InterpolatedStringNode, Prism::InterpolatedRegularExpressionNode, Prism::InterpolatedSymbolNode
          (loc = interpolation(node)) ? [[loc, :interpolation], false] : [nil, Prism::InterpolatedStringNode === node]
        when Prism::ConstantReadNode, Prism::ConstantPathNode then [nil, !raw_const(node, scope.ns).nil?]
        when Prism::ArrayNode then classify_all(node.elements)
        when Prism::SplatNode then node.expression ? classify(node.expression) : [nil, false]
        when Prism::AssocSplatNode then node.value ? classify(node.value) : [nil, false]
        when Prism::HashNode, Prism::KeywordHashNode
          classify_all(node.elements.flat_map { |e| Prism::AssocNode === e ? [Prism::SymbolNode === e.key ? nil : e.key, e.value].compact : [e.value] })
        when Prism::CallNode then classify_call(node)
        else (branches = branch_values(node)) ? classify_all(branches) : [nil, false]
        end
      end

      def classify_call(node)
        args = node.arguments&.arguments
        if (ops = builder_operands(node))
          f, safe = classify_all(ops)
          return [f, false] if f&.[](1) == :interpolation

          node.block.nil? && safe ? [nil, true] : [f || [node.location, :dynamic], false]
        elsif SUBST_METHODS.include?(node.name) && node.receiver
          rf, rs = classify(node.receiver)
          af = (args || []).map { |a| classify(a) }
          bf = Prism::BlockNode === node.block ? classify(last_stmt(node.block.body)).first : nil
          f = [rf, *af.map(&:first), bf].reduce(nil) { |a, b| pick(a, b) }
          return [f, false] if f&.[](1) == :interpolation

          safe = node.block.nil? && args&.size == 2 && rs && (Prism::RegularExpressionNode === unwrap(args[0]) || af[0][1]) && af[1][1]
          safe ? [nil, true] : [f || [node.location, :dynamic], false]
        elsif SAFE_UNARY.include?(node.name) && node.receiver && node.arguments.nil? && node.block.nil? then classify(node.receiver)
        elsif string_ctor?(node)
          pos = (args || []).reject { |a| Prism::KeywordHashNode === a }
          f, safe = classify_all(pos)
          [f, node.block.nil? && pos.size <= 1 && safe]
        elsif node.receiver then [classify(node.receiver).first, false]
        else [nil, false]
        end
      end

      def classify_all(nodes) = nodes.reduce([nil, true]) { |(f, s), n| nf, ns = classify(n); [pick(f, nf), s && ns] }
      def pick(a, b) = (a&.[](1) == :interpolation ? a : (b&.[](1) == :interpolation ? b : a || b))

      def builder_operands(node)
        args = node.arguments&.arguments
        case node.name
        when :format, :sprintf then args if format_receiver?(node.receiver) && args && !args.empty?
        when :%, :+ then [node.receiver, args.first] if node.receiver && args&.size == 1
        when :<<, :concat, :prepend then [node.receiver, *args] if node.receiver && args && !args.empty?
        when :join then (args ? [node.receiver, args.first] : [node.receiver]) if node.receiver && (args.nil? || args.size <= 1)
        when :* then [node.receiver, args.first] if node.receiver && args&.size == 1 && Prism::ArrayNode === unwrap(node.receiver)
        end
      end

      # Ruby 3.3's bundled Prism used `consequent` for both kinds of branch.
      def next_branch(node)
        return node.subsequent if node.respond_to?(:subsequent)
        node.respond_to?(:else_clause) ? node.else_clause : node.consequent
      end

      def branch_values(node)
        case node
        when Prism::IfNode
          sub = next_branch(node)
          [last_stmt(node.statements), *(Prism::IfNode === sub ? branch_values(sub) : [last_stmt(sub&.statements)])]
        when Prism::UnlessNode then [last_stmt(node.statements), last_stmt(next_branch(node)&.statements)]
        when Prism::CaseNode then node.conditions.map { |c| last_stmt(c.statements) } << last_stmt(next_branch(node)&.statements)
        when Prism::CaseMatchNode
          vals = node.conditions.map { |c| last_stmt(c.statements) }
          (other = next_branch(node)) ? vals << last_stmt(other.statements) : vals
        when Prism::AndNode, Prism::OrNode then [node.left, node.right]
        when Prism::BeginNode
          vals, r = [last_stmt((node.else_clause || node).statements)], node.rescue_clause
          (vals << last_stmt(r.statements); r = next_branch(r)) while r
          vals
        when Prism::RescueModifierNode then [node.expression, node.rescue_expression]
        end
      end

      def last_stmt(stmts) = (stmts.body.last if Prism::StatementsNode === stmts && !stmts.body.empty?)
      def format_receiver?(r) = (r = unwrap(r); r.nil? || Prism::SelfNode === r || (raw_const(r)&.[](1) == [:Kernel] && !(Prism::ConstantPathNode === r && r.parent)))
      def string_ctor?(n) = ((n.name == :new && n.receiver && raw_const(unwrap(n.receiver))&.[](1) == [:String]) || (n.name == :String && format_receiver?(n.receiver)))

      def static_string?(node)
        case node = unwrap(node)
        when Prism::StringNode then true
        when Prism::InterpolatedStringNode then !interpolation(node)
        when Prism::CallNode then node.name == :+ && node.arguments&.arguments&.size == 1 && static_string?(node.receiver) && static_string?(node.arguments.arguments.first)
        else false
        end
      end

      # Prism also uses InterpolatedStringNode for adjacent literals; require a real interpolation.
      def interpolation(node)
        case node
        when Prism::EmbeddedStatementsNode, Prism::EmbeddedVariableNode then node.location
        when Prism::InterpolatedStringNode, Prism::InterpolatedRegularExpressionNode, Prism::InterpolatedSymbolNode
          node.parts.each { |part| (loc = interpolation(part)) && (return loc) }
          nil
        end
      end
    end
    private_constant :Visitor
  end
end
