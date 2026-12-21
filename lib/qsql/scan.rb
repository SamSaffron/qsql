# frozen_string_literal: true

require "qsql"
require "qsql/constant_path"

module Qsql
  # Read a closed declaration language inside otherwise arbitrary Ruby. Never
  # resolve host constants, invoke the registering constructors, or load files.
  class Scan
    MODES = %i[many one tuples column value exec].freeze
    ROW_MODIFIERS = %i[index_by group_by skip_if_empty].freeze
    CHAIN_MODIFIERS = (ROW_MODIFIERS + %i[custom_plan]).freeze
    PATCHES = (MODES + CHAIN_MODIFIERS + %i[fragment subquery optional row has_many
                                            class_eval module_eval class_exec module_exec const_set remove_const]).freeze
    Location = Struct.new(:path, :lineno) do
      alias absolute_path path
      def to_s = "#{path.delete_prefix("#{Dir.pwd}/")}:#{lineno}"
    end
    # Extracted on first import, so references don't depend on input order.
    # Depth counts the modules on its longest import chain.
    Declaration = Struct.new(:name, :blocks, :path, :owner_node, :queries, :depth)
    MAX_IMPORT_DEPTH = 64
    # Even literal fragments can double at each declaration. Apply the import
    # size bound to all scanned SQL, including optional replacements.
    class ScannedOwner
      include Queries

      private def expand(sql, location, **options) = super(sql, location, **options, bounded: true)
    end

    # The label comes from syntax, not a constant on the anonymous owner.
    class ScannedQuery < Query
      attr_reader :name

      def initialize(name, ...)
        super(...)
        @name = name
      end

      private def expansion_limit(parts) = Subquery::MAX_BYTES
      public :declare_optional, :declare_custom_plan
    end
    private_constant :MODES, :ROW_MODIFIERS, :CHAIN_MODIFIERS, :PATCHES, :Location, :Declaration, :MAX_IMPORT_DEPTH, :ScannedOwner, :ScannedQuery

    def self.read(files) = new.read(files)

    def read(files)
      @queries, @errors, @seen = {}, [], Set.new
      @modules, @openings, @declarations, @active = {}, {}, [], []
      @patches, @relative_extensions = [], []
      files.each { |path| parse(path) }
      @declarations.each { |declaration| declare(declaration) }
      @relative_extensions.each do |names, site|
        shadow = names.find { |name| @openings.key?(name) }
        error(site, "ambiguous Qsql::Queries (#{shadow} is defined); use ::Qsql::Queries") if shadow
      end
      # Check after discovery: the patch or reopening may precede the declaration.
      @patches.each do |names, site|
        target = names.find { |name| @queries.key?(name) || @modules.key?(name) }
        error(site, "unsupported patch to #{target} outside its declaration module") if target
      end
      [@errors.empty? ? @declarations.flat_map { |declaration| declaration.queries.values } : [], @errors]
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
    def walk(node, nesting, direct, owner_node = nil)
      case node
      when Prism::StatementsNode
        node.body.each { |child| walk(child, nesting, direct, owner_node) }
        return
      when Prism::ClassNode, Prism::ModuleNode
        return scope(node, nesting, direct, owner_node)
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

    def scope(node, nesting, direct, owner_node)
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
      existing = @modules[name] if name
      reopen = existing && direct && Prism::ModuleNode === node &&
               existing.path == @path && existing.owner_node.equal?(owner_node)
      if name
        site = location(node)
        if !reopen && (previous = @openings[name]) && (declaration || existing)
          error(site, "reopened query module #{name} (previously opened at #{previous})")
        end
        @openings[name] ||= site
        @patches << [names.drop(1), site] if path.include?("::") && names.size > 1
        nesting = [name, *nesting]
      end
      if declaration || reopen
        if declaration && constant(declaration.arguments.arguments.first) == "Qsql::Queries"
          @relative_extensions << [nesting.map { |prefix| "#{prefix}::Qsql" }, location(declaration)]
        end
        # Row methods are not part of the SQL. Still look for hidden declarations
        # and patches in their bodies, using the original lexical nesting.
        statements&.each do |stmt|
          walk(stmt.block, nesting, false) if Prism::CallNode === stmt && stmt.name == :row && stmt.block
        end
        if reopen
          existing.blocks << [statements || [], declaration]
        else
          @declarations << Declaration.new(name, [[statements, declaration]], @path, owner_node)
          @modules[name] ||= @declarations.last
        end
        return
      end
      walk(body, nesting, direct, node) if body
    end

    def declare(declaration)
      return if declaration.queries

      @active << declaration
      path, @path, declaration.depth = @path, declaration.path, 1
      owner = ScannedOwner.new
      local = declaration.queries = {}
      declaration.blocks.each do |statements, extension|
        extract(declaration.name, statements, extension, owner, local)
      end
      @path = path
      @active.pop
    end

    def extract(name, statements, declaration, owner, local)
      if declaration
        args = declaration.arguments.arguments
        unless statements.first.equal?(declaration) && declaration.name == :extend && !declaration.receiver && !declaration.block &&
               args.size == 1 && %w[Qsql::Queries ::Qsql::Queries].include?(constant(args.first))
          return error(location(declaration), "start #{name} with only extend Qsql::Queries")
        end
        statements = statements.drop(1)
      end
      statements.each do |stmt|
        site = location(stmt)
        if Prism::ConstantWriteNode === stmt
          call, modifiers = query_modifiers(stmt.value)
          unless Prism::CallNode === call && MODES.include?(call.name) && !call.receiver &&
                 !call.block && call.arguments&.arguments&.size == 1
            raise DefinitionError, "expected a direct query constructor with one literal SQL argument"
          end
          label = "#{name}::#{stmt.name}".freeze
          if (previous = @queries[label])
            raise DefinitionError, "duplicate query #{label} (previously declared at #{previous.location})"
          end
          site, imports = location(call), []
          sql = owner.send(:expand, literal(call.arguments.arguments.first), site, imports:)
          query = ScannedQuery.new(label, owner, call.name, sql, site, imports)
          apply_modifiers(query, modifiers, site)
          local[stmt.name] = @queries[label] = query
        elsif Prism::CallNode === stmt && stmt.name == :fragment && !stmt.receiver
          args = stmt.arguments&.arguments
          unless !stmt.block && args&.size == 2 && Prism::SymbolNode === args.first
            raise DefinitionError, "expected fragment :name, literal SQL"
          end
          owner.send(:declare_fragment, args.first.unescaped.to_sym, literal(args.last), site)
        elsif Prism::CallNode === stmt && stmt.name == :subquery && !stmt.receiver
          owner.send(:declare_subquery, *subquery(stmt), site)
        elsif Prism::CallNode === stmt && CHAIN_MODIFIERS.include?(stmt.name)
          receiver, modifiers = query_modifiers(stmt)
          unless Prism::ConstantReadNode === receiver && (query = local[receiver.name])
            raise DefinitionError, "expected a query modifier on a preceding query in #{name}"
          end
          apply_modifiers(query, modifiers, site)
        elsif Prism::CallNode === stmt && Prism::ConstantReadNode === stmt.receiver && (query = local[stmt.receiver.name]) &&
              stmt.call_operator_loc&.slice == "."
          args = stmt.arguments&.arguments || []
          if stmt.name == :row
            block = stmt.block
            unless %i[many one].include?(query.arity) && args.empty? && Prism::BlockNode === block && !block.parameters &&
                   Prism::StatementsNode === block.body && block.body.body.all? { |node| Prism::DefNode === node && !node.receiver }
              raise DefinitionError, "expected a .row block containing only instance method definitions on a many or one query"
            end
          elsif stmt.block
            raise DefinitionError, "unexpected block on .#{stmt.name}"
          elsif stmt.name == :optional && args.size == 2 && Prism::SymbolNode === args.first
            query.declare_optional(args.first.unescaped.to_sym, replacement(args.last), site)
          else
            raise DefinitionError, "expected a query modifier, .row or .optional(:part, literal SQL or marker hash)"
          end
        else
          raise DefinitionError, "unsupported statement in #{name}; expected a query assignment, fragment, subquery " \
                                 "or direct .optional/.custom_plan/.index_by/.group_by/.skip_if_empty/.row on a preceding query"
        end
      rescue DefinitionError => e
        error(site, e.message.delete_prefix("#{site}: "))
      end
    end

    # Peel off only the literal, chainable modifiers. The caller still checks
    # the root is a direct constructor or an earlier local query constant.
    def query_modifiers(node)
      modifiers = []
      while Prism::CallNode === node && CHAIN_MODIFIERS.include?(node.name)
        args = node.arguments&.arguments || []
        raise DefinitionError, "expected direct .#{node.name}" unless node.call_operator_loc&.slice == "."
        raise DefinitionError, "unexpected block on .#{node.name}" if node.block
        if node.name == :custom_plan
          unless args.all?(Prism::SymbolNode)
            raise DefinitionError, "expected .custom_plan with no arguments or literal symbol part names"
          end
        else
          unless args.size == 1 && Prism::SymbolNode === args.first
            raise DefinitionError, "expected .#{node.name} with one literal symbol"
          end
        end
        modifiers << node
        node = node.receiver
      end
      [node, modifiers]
    end

    def apply_modifiers(query, modifiers, site)
      modifiers.reverse_each do |call|
        args = call.arguments&.arguments || []
        case call.name
        when :index_by then query.index_by(args.first.unescaped.to_sym)
        when :group_by then query.group_by(args.first.unescaped.to_sym)
        when :skip_if_empty then query.skip_if_empty(args.first.unescaped.to_sym)
        when :custom_plan then query.declare_custom_plan(args.map { |arg| arg.unescaped.to_sym }, site)
        end
      end
    end

    # subquery :name, Query or Query.variant(:part, ...), binds: { from: :to }
    def subquery(call)
      name, source, keywords, *rest = call.arguments&.arguments
      unless Prism::SymbolNode === name && source && rest.empty? && !call.block &&
             (!keywords || Prism::KeywordHashNode === keywords)
        raise DefinitionError, "expected subquery :name, Query or Query.variant(:part, ...) and optional binds: { from: :to }"
      end
      parts = []
      if Prism::CallNode === source && source.name == :variant && source.call_operator_loc&.slice == "." && !source.block
        parts = source.arguments&.arguments || []
        raise DefinitionError, "expected literal symbol parts in .variant" unless parts.all?(Prism::SymbolNode)
        source = source.receiver
      end
      [name.unescaped.to_sym, import(source).variant(*parts.map { |part| part.unescaped.to_sym }), keywords ? renames(keywords) : {}]
    end

    # An earlier query in this module, or ::Module::Query declared by another scanned module.
    # Bound the chain itself, not just the recursion, so input order can't change the result.
    def import(node)
      current = @active.last
      ref = constant(node, current.name)
      owner, _, leaf = ref&.delete_prefix("::")&.rpartition("::")
      target = ref&.start_with?("::") ? (owner == current.name ? current : @modules[owner]) : (current if owner == "")
      unless target.nil? || target.equal?(current)
        if @active.include?(target)
          cycle = [*@active.drop_while { |active| !active.equal?(target) }, target].map(&:name)
          raise DefinitionError, "cyclic subquery imports: #{cycle.join(' -> ')}"
        end
        declare(target) if @active.size < MAX_IMPORT_DEPTH
        unless target.queries && target.depth < MAX_IMPORT_DEPTH
          raise DefinitionError, "subquery imports chain through more than #{MAX_IMPORT_DEPTH} modules"
        end
        current.depth = [current.depth, target.depth + 1].max
      end
      target&.queries&.[](leaf.to_sym) or
        raise DefinitionError, "expected an earlier query in #{current.name} or an absolute ::Module::Query " \
                               "from the scanned files#{", not #{ref}" if ref}"
    end

    def renames(node)
      binds = node.elements.first if node.elements.size == 1
      unless Prism::AssocNode === binds && Prism::SymbolNode === binds.key && binds.key.unescaped == "binds" && Prism::HashNode === binds.value
        raise DefinitionError, "expected binds: { from: :to } with literal symbols"
      end
      binds.value.elements.each_with_object({}) do |pair, hash|
        unless Prism::AssocNode === pair && [pair.key, pair.value].all?(Prism::SymbolNode) && !hash.key?(from = pair.key.unescaped.to_sym)
          raise DefinitionError, "expected binds: { from: :to } with unique literal symbols"
        end
        hash[from] = pair.value.unescaped.to_sym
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
