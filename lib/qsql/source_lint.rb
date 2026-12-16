# frozen_string_literal: true

require "prism"
require "set"
require "qsql/check"

module Qsql
  # A deliberately narrow AST check, not a taint analysis. Recognize direct SQL
  # arguments at declarations in classes/modules that extend Qsql::Queries.
  # Do not resolve other files, arbitrary helpers, or dynamic receivers.
  module SourceLint
    def self.check(path, static_sql: false)
      parsed = Prism.parse(File.binread(path), filepath: path)
      return [] unless parsed.success? # Leave syntax diagnostics to the normal file loader.

      visitor = Visitor.new(static_sql:)
      visitor.visit(parsed.value)
      file = path.delete_prefix("#{Dir.pwd}/")
      visitor.findings.sort_by { |location, _, _| location.start_offset }.map do |location, kind, method|
        message = case kind
        when :interpolation
          "Ruby interpolation in qsql #{method} SQL; use named binds (e.g. :id) for values " \
            "or static optional parts selected with .variant(...) for SQL structure"
        when :non_static
          "Non-literal SQL in qsql #{method}; --static-sql rejects constants, variables and helper calls. " \
            "Use named binds (e.g. :id) for values, fragments ({name}) or .variant(...) for structure"
        else
          "Dynamic string construction in qsql #{method} SQL; use named binds (e.g. :id) for values, " \
            "fragments ({name}) for shared SQL, or static optional parts selected with .variant(...) for SQL structure"
        end
        Check::Result.new("source lint", "#{file}:#{location.start_line}", :fail, message)
      end
    rescue SystemCallError, IOError
      [] # The normal file loader reports missing or unreadable inputs.
    end

    class Visitor < Prism::Visitor
      CONSTRUCTORS = %i[many one tuples column value exec].freeze
      RETURNS_QUERY = %i[optional has_many index_by group_by skip_if_empty custom_plan row].freeze
      FORMAT_METHODS = %i[format sprintf].freeze

      attr_reader :findings

      def initialize(static_sql: false)
        @static_sql = static_sql
        @findings = []
        @namespace = []
        @qsql_modules = Set.new
        @queries_by_module = Hash.new { |hash, key| hash[key] = Set.new }
        @qsql_self = false
        @queries = @queries_by_module[@namespace]
      end

      def visit_module_node(node)
        path = declaration_path(node.constant_path)
        previous = [@namespace, @qsql_self, @queries]
        @namespace = path || [Object.new]
        @qsql_self = path ? @qsql_modules.include?(path) : false
        @queries = path ? @queries_by_module[path] : Set.new
        visit_scope_body(node.body, path)
      ensure
        @namespace, @qsql_self, @queries = previous
      end
      alias_method :visit_class_node, :visit_module_node

      def visit_singleton_class_node(node)
        previous = [@qsql_self, @queries]
        @qsql_self, @queries = false, Set.new
        visit_scope_body(node.body, nil)
      ensure
        @qsql_self, @queries = previous
      end

      def visit_def_node(_node); end

      # Blocks can change self (another DSL's instance_eval), but lexical query constants still work.
      def visit_block_node(node)
        previous, @qsql_self = @qsql_self, false
        super
      ensure
        @qsql_self = previous
      end

      def visit_constant_write_node(node)
        super
        return unless @queries

        query?(node.value) ? @queries.add(node.name) : @queries.delete(node.name)
      end

      def visit_constant_path_write_node(node)
        super
        path = declaration_path(node.target)
        return unless path

        owner = path[0...-1]
        name = path.last
        query?(node.value) ? @queries_by_module[owner].add(name) : @queries_by_module[owner].delete(name)
      end

      def visit_call_node(call)
        if call.name == :extend && call.receiver && !(Prism::SelfNode === call.receiver) && qsql_extension_args?(call)
          resolved = resolve_constant_path(call.receiver)
          @qsql_modules.add(resolved) if resolved
        end
        if call.arguments
          if call.name == :optional && query?(call.receiver)
            lint_declaration(call, arity: 2)
          elsif CONSTRUCTORS.include?(call.name) && qsql_receiver?(call)
            lint_declaration(call, arity: 1)
          elsif call.name == :fragment && qsql_receiver?(call)
            lint_declaration(call, arity: 2)
          end
        end
        super
      end

      private

      def visit_scope_body(body, path)
        if Prism::StatementsNode === body
          body.body.each do |statement|
            visit(statement)
            if qsql_self_extension?(statement)
              @qsql_self = true
              @qsql_modules.add(path) if path
            end
          end
        else
          visit(body)
        end
      end

      def qsql_self_extension?(call)
        Prism::CallNode === call && call.name == :extend && implicit_or_self?(call) && qsql_extension_args?(call)
      end

      def qsql_extension_args?(call)
        call.arguments&.arguments&.any? do |arg|
          Prism::ConstantPathNode === arg && arg.slice.match?(/\A(?:::\s*)?Qsql\s*::\s*Queries\z/)
        end
      end

      def implicit_or_self?(call) = call.receiver.nil? || Prism::SelfNode === call.receiver

      def qsql_receiver?(call)
        return @qsql_self if implicit_or_self?(call)

        candidate_paths(unparenthesized(call.receiver)).any? { |path| @qsql_modules.include?(path) }
      end

      def raw_constant_parts(node)
        case node
        when Prism::ConstantReadNode
          [false, [node.name]]
        when Prism::ConstantPathNode
          if node.parent.nil?
            [true, [node.name]]
          else
            abs, parts = raw_constant_parts(node.parent)
            return unless parts
            [abs, parts + [node.name]]
          end
        end
      end

      def declaration_path(node)
        abs, parts = raw_constant_parts(node)
        return unless parts
        abs ? parts : @namespace + parts
      end

      def resolve_constant_path(node)
        candidates = candidate_paths(unparenthesized(node))
        candidates.find { |path| @qsql_modules.include?(path) || @queries_by_module.key?(path) } || candidates.first
      end

      def candidate_paths(node)
        abs, parts = raw_constant_parts(node)
        return [] unless parts
        return [parts] if abs
        @namespace.size.downto(0).map { |depth| @namespace[0, depth] + parts }
      end

      def query?(node)
        case node = unparenthesized(node)
        when Prism::ConstantReadNode
          @queries&.include?(node.name) ||
            candidate_paths(node).any? { |path| registered_query?(path) }
        when Prism::ConstantPathNode
          candidate_paths(node).any? { |path| registered_query?(path) }
        when Prism::CallNode
          (qsql_receiver?(node) && CONSTRUCTORS.include?(node.name)) ||
            (RETURNS_QUERY.include?(node.name) && query?(node.receiver))
        end
      end

      def registered_query?(path)
        owner = path[0...-1]
        @queries_by_module.key?(owner) && @queries_by_module[owner].include?(path.last)
      end

      def unparenthesized(node)
        while Prism::ParenthesesNode === node && Prism::StatementsNode === node.body && node.body.body.size == 1
          node = node.body.body.first
        end
        node
      end

      def lint_declaration(call, arity:)
        args = call.arguments.arguments
        if args.size != arity || (@static_sql && Prism::SplatNode === args.first)
          return flag_non_static(call.arguments.location, call.name)
        end

        sql = unparenthesized(args.last)
        if call.name == :optional && (Prism::HashNode === sql || Prism::KeywordHashNode === sql)
          sql.elements.each do |entry|
            Prism::AssocNode === entry ? lint_string(:optional, entry.value) : flag_non_static(entry.location, :optional)
          end
        else
          lint_string(call.name, sql)
        end
      end

      def flag_non_static(location, method)
        @findings << [location, :non_static, method] if @static_sql
      end

      def lint_string(method, sql)
        node = unparenthesized(sql)
        if (finding = inspect_sql_node(node))
          @findings << [*finding, method]
        elsif @static_sql && !static_string?(node)
          flag_non_static(node.location, method)
        end
      end

      def inspect_sql_node(node)
        if (location = interpolation(node))
          [location, :interpolation]
        elsif Prism::CallNode === node
          args = node.arguments&.arguments
          if FORMAT_METHODS.include?(node.name) && format_receiver?(node.receiver) && args && !args.empty?
            return inspect_sql_node(unparenthesized(args.first)) || ([node.location, :dynamic] if args.size >= 2 || !static_string?(args.first))
          elsif args && args.size == 1 && node.receiver && node.name == :% && string_like?(node.receiver)
            [node.location, :dynamic]
          elsif args && args.size == 1 && node.receiver && node.name == :+
            return if static_string?(node)
            inspect_sql_node(unparenthesized(node.receiver)) ||
              inspect_sql_node(unparenthesized(args.first)) ||
              ([node.location, :dynamic] if string_like?(node.receiver) || string_like?(args.first))
          elsif args && !args.empty? && node.receiver && (node.name == :<< || node.name == :concat) && string_like?(node.receiver)
            [node.location, :dynamic]
          elsif node.receiver
            inspect_sql_node(unparenthesized(node.receiver))
          end
        end
      end

      def format_receiver?(receiver)
        receiver.nil? || Prism::SelfNode === receiver ||
          (Prism::ConstantReadNode === receiver && receiver.name == :Kernel) ||
          (Prism::ConstantPathNode === receiver && receiver.parent.nil? && receiver.name == :Kernel)
      end

      def string_like?(node)
        case node = unparenthesized(node)
        when Prism::StringNode, Prism::InterpolatedStringNode
          true
        when Prism::CallNode
          if node.name == :+ && node.arguments&.arguments&.size == 1
            string_like?(node.receiver) || string_like?(node.arguments.arguments.first)
          elsif node.receiver
            string_like?(node.receiver)
          else
            false
          end
        else
          false
        end
      end

      def static_string?(node)
        case node = unparenthesized(node)
        when Prism::StringNode
          true
        when Prism::InterpolatedStringNode
          !interpolation(node)
        when Prism::CallNode
          node.name == :+ && node.arguments&.arguments&.size == 1 &&
            static_string?(node.receiver) && static_string?(node.arguments.arguments.first)
        else
          false
        end
      end

      # Prism also uses InterpolatedStringNode for adjacent literals; require a real interpolation.
      def interpolation(node)
        case node
        when Prism::EmbeddedStatementsNode, Prism::EmbeddedVariableNode then node.location
        when Prism::InterpolatedStringNode
          node.parts.each do |part|
            location = interpolation(part)
            return location if location
          end
          nil
        end
      end
    end
    private_constant :Visitor
  end
end
