# frozen_string_literal: true

require "prism"
require "set"
require "qsql/check"

module Qsql
  # A deliberately narrow AST check, not a taint analysis. Recognize direct SQL
  # arguments at declarations in a class/module body that extends Qsql::Queries.
  # Do not resolve other files, helpers, computed strings or dynamic receivers.
  module SourceLint
    def self.check(path)
      parsed = Prism.parse(File.binread(path), filepath: path)
      return [] unless parsed.success? # Leave syntax diagnostics to the normal file loader.

      visitor = Visitor.new
      visitor.visit(parsed.value)
      file = path.delete_prefix("#{Dir.pwd}/")
      visitor.findings.sort_by { |location, _| location.start_offset }.map do |location, method|
        message = "Ruby interpolation in qsql #{method} SQL; use named binds (e.g. :id) for values " \
          "or static optional parts selected with .variant(...) for SQL structure"
        Check::Result.new("source lint", "#{file}:#{location.start_line}", :fail, message)
      end
    rescue SystemCallError, IOError
      [] # The normal file loader reports missing or unreadable inputs.
    end

    class Visitor < Prism::Visitor
      CONSTRUCTORS = %i[many one tuples column value exec].freeze
      RETURNS_QUERY = %i[optional has_many index_by group_by skip_if_empty custom_plan row].freeze

      attr_reader :findings

      def initialize
        @findings = []
      end

      def visit_module_node(node)
        previous = [@qsql_self, @queries]
        @qsql_self, @queries = false, Set.new
        if Prism::StatementsNode === node.body
          node.body.body.each do |statement|
            visit(statement)
            @qsql_self ||= qsql_extension?(statement)
          end
        else
          visit(node.body)
        end
      ensure
        @qsql_self, @queries = previous
      end
      alias_method :visit_class_node, :visit_module_node
      alias_method :visit_singleton_class_node, :visit_module_node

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

      def visit_call_node(call)
        if (arguments = call.arguments&.arguments)
          if call.name == :optional && arguments.size == 2 && query?(call.receiver)
            sql = unparenthesized(arguments.last)
            if Prism::HashNode === sql || Prism::KeywordHashNode === sql
              sql.elements.each { |entry| lint_string(:optional, entry.value) if Prism::AssocNode === entry }
            else
              lint_string(:optional, sql)
            end
          elsif @qsql_self && implicit_or_self?(call)
            if CONSTRUCTORS.include?(call.name) && arguments.size == 1
              lint_string(call.name, arguments.first)
            elsif call.name == :fragment && arguments.size == 2
              lint_string(call.name, arguments.last)
            end
          end
        end
        super
      end

      private

      def qsql_extension?(call)
        Prism::CallNode === call && call.name == :extend && implicit_or_self?(call) &&
          call.arguments&.arguments&.any? do |arg|
            Prism::ConstantPathNode === arg && arg.slice.match?(/\A(?:::\s*)?Qsql\s*::\s*Queries\z/)
          end
      end

      def implicit_or_self?(call) = call.receiver.nil? || Prism::SelfNode === call.receiver

      def query?(node)
        case node = unparenthesized(node)
        when Prism::ConstantReadNode then @queries&.include?(node.name)
        when Prism::CallNode
          (@qsql_self && implicit_or_self?(node) && CONSTRUCTORS.include?(node.name)) ||
            (RETURNS_QUERY.include?(node.name) && query?(node.receiver))
        end
      end

      def unparenthesized(node)
        while Prism::ParenthesesNode === node && Prism::StatementsNode === node.body && node.body.body.size == 1
          node = node.body.body.first
        end
        node
      end

      def lint_string(method, sql)
        location = interpolation(unparenthesized(sql))
        @findings << [location, method] if location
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
