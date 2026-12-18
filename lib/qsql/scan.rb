# frozen_string_literal: true

require "qsql"
require "qsql/constant_path"

module Qsql
  # Read a closed declaration language inside otherwise arbitrary Ruby. Never
  # resolve host constants, invoke the registering constructors, or load files.
  class Scan
    MODES = %i[many one tuples column value exec].freeze
    PATCHES = (MODES + %i[fragment optional custom_plan index_by group_by skip_if_empty row has_many
                          class_eval module_eval class_exec module_exec const_set remove_const]).freeze
    Location = Struct.new(:path, :lineno) do
      alias absolute_path path
      def to_s = "#{path.delete_prefix("#{Dir.pwd}/")}:#{lineno}"
    end
    # The label comes from syntax, not a constant on the anonymous owner.
    class ScannedQuery < Query
      attr_reader :name

      def initialize(name, ...)
        super(...)
        @name = name
      end

      public :declare_optional
    end
    private_constant :MODES, :PATCHES, :Location, :ScannedQuery

    def self.read(files) = new.read(files)

    def read(files)
      @queries, @errors, @seen = {}, [], Set.new
      @modules, @openings = {}, {}
      @patches, @relative_extensions = [], []
      files.each { |path| parse(path) }
      @relative_extensions.each do |names, site|
        shadow = names.find { |name| @openings.key?(name) }
        error(site, "ambiguous Qsql::Queries (#{shadow} is defined); use ::Qsql::Queries") if shadow
      end
      # Check after discovery: the patch or reopening may precede the declaration.
      @patches.each do |names, site|
        target = names.find { |name| @queries.key?(name) || @modules.key?(name) }
        error(site, "unsupported patch to #{target} outside its declaration module") if target
      end
      [@errors.empty? ? @queries.values : [], @errors]
    end

    private

    def parse(file)
      site = Location.new(file, 1)
      @path = File.realpath(file)
      unless file.end_with?(".rb") && @path.end_with?(".rb") && File.file?(@path)
        return error(site, "expected a regular .rb file")
      end
      return error(site, "duplicate scan input: #{@path}") unless @seen.add?(@path)

      # Ruby normalizes physical CRLF before decoding strings. Older Prism
      # releases keep the CR in heredocs; leave explicit \r\n escapes alone.
      source = File.binread(@path)
      source.gsub!("\r\n", "\n")
      parsed = Prism.parse(source, filepath: @path)
      unless parsed.success?
        err = parsed.errors.first
        return error(location(err), "Ruby syntax error: #{err.message}")
      end
      walk(parsed.value.statements, [], true)
    rescue SystemCallError, IOError => e
      error(site, "#{e.class}: #{e.message.lines.first.to_s.strip}")
    end

    def location(node) = Location.new(@path, node.location.start_line)
    def error(site, message) = @errors << Check::Result.new("scan", site.to_s, :fail, message)

    def constant(node, current = nil)
      case node
      when Prism::SelfNode then "::#{current}" if current
      when Prism::ParenthesesNode
        body = node.body
        body = body.body.first if Prism::StatementsNode === body && body.body.size == 1
        constant(body, current)
      when Prism::ConstantReadNode then node.name.to_s
      when Prism::ConstantPathNode, Prism::ConstantPathTargetNode
        leaf = ConstantPath.leaf(node)
        return "::#{leaf}" unless node.parent
        parent = constant(node.parent, current)
        "#{parent}::#{leaf}" if parent
      end
    end

    def candidates(name, nesting)
      return [name.delete_prefix("::")] if name.start_with?("::")
      nesting.map { |prefix| "#{prefix}::#{name}" } << name
    end

    def extension?(node)
      Prism::CallNode === node && %i[extend include prepend].include?(node.name) && node.arguments && mentions_queries?(node.arguments)
    end

    def mentions_queries?(node)
      %w[Qsql::Queries ::Qsql::Queries].include?(constant(node)) || node.compact_child_nodes.any? { |child| mentions_queries?(child) }
    end

    # Only statement lists in named scopes preserve unconditionality. Still
    # descend into everything else to diagnose hidden extensions and patches.
    def walk(node, nesting, direct)
      case node
      when Prism::StatementsNode
        node.body.each { |child| walk(child, nesting, direct) }
        return
      when Prism::ClassNode, Prism::ModuleNode
        return scope(node, nesting, direct)
      when Prism::SingletonClassNode, Prism::DefNode
        receiver = Prism::DefNode === node ? node.receiver : node.expression
        target = constant(receiver, nesting.first)
        @patches << [candidates(target, nesting), location(node)] if target
      when Prism::CallNode
        if extension?(node)
          error(location(node), "expected direct, unconditional extend Qsql::Queries in a named module")
        elsif PATCHES.include?(node.name) && (target = constant(node.receiver, nesting.first))
          @patches << [candidates(target, nesting), location(node)]
        end
      when Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathTargetNode,
           Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode
        path = Prism::ConstantPathTargetNode === node ? node : node.target
        if (target = constant(path, nesting.first))
          names = candidates(target, nesting)
          @openings[names.first] ||= location(node) if ConstantPath.leaf(path) == :Qsql
          @patches << [names + names.map { |n| n.rpartition("::").first }, location(node)]
        end
      when Prism::ConstantWriteNode, Prism::ConstantTargetNode, Prism::ConstantOrWriteNode,
           Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode
        name = [nesting.first, node.name].compact.join("::")
        @openings[name] ||= location(node) if node.name == :Qsql
        @patches << [[name], location(node)]
      end
      node.compact_child_nodes.each { |child| walk(child, nesting, false) }
    end

    def scope(node, nesting, direct)
      walk(node.superclass, nesting, false) if Prism::ClassNode === node && node.superclass
      path = constant(node.constant_path, nesting.first)
      names = path ? candidates(path, nesting) : []
      direct &&= constant(node.constant_path) && (nesting.empty? || !path.include?("::") || path.start_with?("::"))
      name = names.first
      body = node.body
      statements = body.body if Prism::StatementsNode === body
      declaration = statements&.find { |stmt| extension?(stmt) }
      if declaration && !(direct && Prism::ModuleNode === node)
        return error(location(declaration), "extend Qsql::Queries requires an unconditional, unambiguously named module")
      end
      if name
        site = location(node)
        if (previous = @openings[name]) && (declaration || @modules.key?(name))
          error(site, "reopened query module #{name} (previously opened at #{previous})")
        end
        @openings[name] ||= site
        @patches << [names.drop(1), site] if path.include?("::") && names.size > 1
        nesting = [name, *nesting]
      end
      if declaration
        if constant(declaration.arguments.arguments.first) == "Qsql::Queries"
          @relative_extensions << [nesting.map { |prefix| "#{prefix}::Qsql" }, location(declaration)]
        end
        @modules[name] = site
        return extract(name, statements, declaration)
      end
      walk(body, nesting, direct) if body
    end

    def extract(name, statements, declaration)
      args = declaration.arguments.arguments
      unless statements.first.equal?(declaration) && declaration.name == :extend && !declaration.receiver && !declaration.block &&
             args.size == 1 && %w[Qsql::Queries ::Qsql::Queries].include?(constant(args.first))
        return error(location(declaration), "start #{name} with only extend Qsql::Queries")
      end
      owner = Module.new.extend(Queries)
      local = {}
      statements.drop(1).each do |stmt|
        site = location(stmt)
        if Prism::ConstantWriteNode === stmt
          call = stmt.value
          unless Prism::CallNode === call && MODES.include?(call.name) && !call.receiver &&
                 !call.block && call.arguments&.arguments&.size == 1
            raise DefinitionError, "expected a direct query constructor with one literal SQL argument"
          end
          label = "#{name}::#{stmt.name}".freeze
          if (previous = @queries[label])
            raise DefinitionError, "duplicate query #{label} (previously declared at #{previous.location})"
          end
          site = location(call)
          sql = owner.send(:expand, literal(call.arguments.arguments.first), site)
          local[stmt.name] = @queries[label] = ScannedQuery.new(label, owner, call.name, sql, site)
        elsif Prism::CallNode === stmt && Prism::ConstantReadNode === stmt.receiver && (query = local[stmt.receiver.name]) &&
              !stmt.block && stmt.call_operator_loc&.slice == "."
          args = stmt.arguments&.arguments || []
          if stmt.name == :custom_plan && args.empty?
            query.custom_plan
          elsif stmt.name == :optional && args.size == 2 && Prism::SymbolNode === args.first
            query.declare_optional(args.first.unescaped.to_sym, replacement(args.last), site)
          else
            raise DefinitionError, "expected .custom_plan or .optional(:part, literal SQL or marker hash)"
          end
        else
          raise DefinitionError, "unsupported statement in #{name}; expected a query assignment or direct .optional/.custom_plan on a preceding query"
        end
      rescue DefinitionError => e
        error(site, e.message)
      end
    end

    def replacement(node)
      return literal(node) unless Prism::HashNode === node || Prism::KeywordHashNode === node

      node.elements.each_with_object({}) do |entry, hash|
        unless Prism::AssocNode === entry && Prism::SymbolNode === entry.key
          raise DefinitionError, "expected literal symbol marker keys"
        end
        key = entry.key.unescaped.to_sym
        raise DefinitionError, "duplicate marker #{key.inspect}" if hash.key?(key)
        hash[key] = literal(entry.value)
      end
    end

    # Prism also splits squiggly heredocs into per-line string nodes.
    def literal(node)
      case node
      when Prism::StringNode then node.unescaped
      when Prism::InterpolatedStringNode then node.parts.map { |part| literal(part) }.join
      else raise DefinitionError, "expected literal SQL string or heredoc without interpolation"
      end
    end
  end
end
