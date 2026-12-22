# frozen_string_literal: true

require "digest"
require "json"

module Qsql
  Column = Struct.new(:name, :type, :nullable)
  Param  = Struct.new(:name, :type)

  # One concrete SQL text: a query with a fixed set of optional parts switched on.
  class Statement
    NO_BINDS = [].freeze
    IDENTIFIER = /\A[a-z_][a-z0-9_]*\z/
    BIND_IDENTIFIER = /\A[a-z_]\w*\z/
    WORD_IDENTIFIER = /\A\w+\z/
    MAX_LOOKUP_ALIASES = 64
    private_constant :MAX_LOOKUP_ALIASES

    # Accept only exact Symbol or exact String (never String subclasses or arbitrary objects),
    # returning a canonical frozen Symbol or nil.
    def self.parse_identifier(value, pattern = IDENTIFIER)
      sym =
        if value.instance_of?(Symbol)
          value
        elsif value.instance_of?(String)
          return nil unless value.encoding.ascii_compatible? && value.ascii_only?
          value.to_sym
        else
          return nil
        end
      name = sym.name
      sym if name.encoding.ascii_compatible? && name.ascii_only? && name.match?(pattern)
    end

    # Strip control characters and any /* or */ pairs (including ones formed by stripping inner
    # characters or pairs) in O(N) time so a label cannot break out of `/* ... */`.
    def self.sanitize_sql_comment(label)
      str = label.to_s
      if (str.encoding == Encoding::UTF_8 || str.encoding == Encoding::US_ASCII) && str.valid_encoding?
        str = str.dup
      else
        str = str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
      end
      str.gsub!(/[\x00-\x1f\x7f\u0080-\u009f]/, "")
      return str unless str.include?("/*") || str.include?("*/")
      out = +""
      str.each_char do |ch|
        if (ch == "*" && out.end_with?("/")) || (ch == "/" && out.end_with?("*"))
          out.chop!
        else
          out << ch
        end
      end
      out
    end

    def self.integer_encoder?(encoder)
      encoder.is_a?(PG::TextEncoder::Integer) ||
        encoder.is_a?(PG::BinaryEncoder::Int2) ||
        encoder.is_a?(PG::BinaryEncoder::Int4) ||
        encoder.is_a?(PG::BinaryEncoder::Int8)
    end

    def self.array_encoder?(encoder)
      encoder.is_a?(PG::TextEncoder::Array) || encoder.is_a?(PG::BinaryEncoder::Array)
    end

    def self.integer_array_encoder?(encoder)
      array_encoder?(encoder) && integer_encoder?(encoder.elements_type)
    end

    def self.wire_encode_expr(expr, coder, coders_ref, index)
      if coder.nil? || coder.is_a?(PG::TextEncoder::String)
        "Qsql.wire_string(#{expr})"
      elsif integer_encoder?(coder)
        "(#{expr}.nil? ? nil : #{expr}.to_s.force_encoding(Encoding::UTF_8).freeze)"
      elsif coder.method(:encode).arity == 1
        "Qsql.wire_encode_simple(#{coders_ref}[#{index}], #{expr})"
      else
        "Qsql.wire_encode_utf8(#{coders_ref}[#{index}], #{expr})"
      end
    end

    # pg's integer encoder is lossy for strings, so integer binds are checked in Ruby first.
    # Attach the query only on failure; the warm path still runs just the coercions.
    def self.coercions(params, locals = nil, encoders:, statement: "self")
      lines = params.each_with_index.filter_map do |param, i|
        local = locals ? locals.fetch(param.name) : param.name
        encoder = encoders[i]
        if integer_encoder?(encoder)
          "#{local} = Qsql.int(:#{param.name}, #{local}) unless Integer === #{local}"
        elsif integer_array_encoder?(encoder)
          "#{local} = Qsql.ints(:#{param.name}, #{local})"
        end
      end
      return lines if lines.empty?

      ["begin", *lines.map { |line| "  #{line}" }, "rescue Qsql::InvalidBind => error",
        "  #{statement}.raise_invalid_bind(error)", "end"]
    end

    attr_reader :query, :parts, :sql, :pg_name, :key, :params, :columns, :signature, :result_signature, :param_signature,
                :param_map, :result_map, :format, :row_class

    def initialize(query, parts)
      @query = query
      @parts = parts.freeze
      @plans = {}.freeze
      @plan_lookup = {}.freeze
    end

    def label = @label ||= (@parts.empty? ? @query.name : "#{@query.name}[#{@parts.join(',')}]".freeze)
    def compiled? = !@params.nil?
    def custom_plan?
      return @custom_plan unless @custom_plan.nil?
      result = @query.custom_plan_for?(@parts)
      @custom_plan = result if @query.sealed?
      result
    end
    def local_result_types? = @local_result_types

    # Does this statement modify rows or take row locks? See SQL.write_reason. Known once compiled.
    def write? = !@write_reason.nil?
    attr_reader :write_reason

    # Procedures and DO blocks can commit part of their work and then fail. Never run one again.
    def commits_itself? = @write_reason == "CALL" || @write_reason == "DO"
    def empty_result = @query.keyed ? {} : []
    def plans = @plans.values

    # Rails registers opt-in plans here so metadata has the lifetime of the query,
    # not of the process (Zeitwerk may unload and replace the query).
    attr_reader :hydrations

    def register_hydration(hydration)
      LOCK.synchronize { @hydrations = [*@hydrations, hydration].freeze }
      @query.hydrated!
    end

    # Until compiled, the first call compiles and then re-dispatches to the generated method.
    def call(db, **binds)
      compile!(db)
      call(db, **binds)
    end

    # A load plan: this statement plus associations. Build it once and keep it in a constant.
    def with(*names)
      @plan_lookup[names] || LOCK.synchronize do
        @plan_lookup[names] || begin
          names.each { |assoc_name| @query.association(assoc_name) }
          canonical = names.uniq.sort.freeze
          plan = @plans[canonical] || begin
            created = Plan.new(self, canonical.map { |assoc_name| @query.association(assoc_name) })
            @plans = @plans.merge(canonical => created).freeze
            created
          end
          additions = {}
          additions[canonical] = plan unless @plan_lookup.key?(canonical)
          if names != canonical && names.size == canonical.size &&
             (@plan_lookup.size + additions.size - @plans.size) < MAX_LOOKUP_ALIASES
            additions[names.freeze] = plan
          end
          @plan_lookup = @plan_lookup.merge(additions).freeze unless additions.empty?
          plan
        end
      end
    end

    def compile!(db)
      return self if compiled?
      sql, names, write_reason, pg_name = LOCK.synchronize do
        return self if compiled?
        @query.seal!
        @compile_input ||= begin
          body, binds = SQL.number_binds(@query.sql_for(@parts))
          fail!("reset SQL cannot be a query; call db.reset_session!(:discard_all) or db.reset_session!(:deallocate_all) outside a transaction") if SQL.session_reset?(body)
          # The name leads the text, so it shows up in pg_stat_statements and the slow query log.
          @sql = "/* #{Statement.sanitize_sql_comment(label)} */ #{body}".freeze
          [@sql, binds, SQL.write_reason(body), "q_#{Digest::SHA256.hexdigest(@sql)[0, 40]}".freeze]
        end
      end

      # A frontend waiting for a backend must not block compilation on a frontend that
      # already holds one. Cold callers may race on I/O; only one installs the compiled code.
      # Describe imported reads independently but execute only the outer statement.
      imports = @query.subqueries_for(@parts)
      imports.each { |ref| ref.statement.compile!(db) }
      described = db.describe(sql)
      unless described.nparams == names.length
        fail!("PostgreSQL described #{described.nparams} parameters, expected #{names.length} for binds #{names.inspect}")
      end
      signature = described.nfields.times.map { |i| [described.fname(i), described.ftype(i)] }
      param_oids = names.each_index.map { |i| described.paramtype(i) }
      types = db.types
      if param_oids.any? { |oid| !types.known?(oid) } || signature.any? { |_, oid| !types.known?(oid) }
        types = db.refresh_types!
      end
      param_map = PG::TypeMapByColumn.new(param_oids.map { |oid| types.encoder(oid) })
      format, result_map = types.decoders(described)
      coders = nil
      result_signature = signature.each_with_index.map do |(name, oid), i|
        type = db.result_types.identity(oid)
        # pg matches coders by *unqualified* typname, then installs them by column.
        # Never apply (for example) an integer decoder to an enum named int4.
        if !type.is_a?(Integer) && !type.safe_decoder?(format, (coders ||= result_map.coders)[i])
          fail!("unsafe pg result decoder for #{type}; cast the column explicitly in SQL")
        end
        [name.freeze, type].freeze
      end.freeze
      if (loaded = @query.statement_before_migration(db, result_signature))
        # Keep the columns that the row class and the loaded code were built for.
        signature, format, result_map = loaded.signature, loaded.format, loaded.result_map
        columns, result_signature = loaded.columns, loaded.result_signature
      else
        columns = Schema.columns(db, self, described, sql)
      end
      params = names.each_with_index.map { |name, i| Param.new(name, types.name(param_oids[i])) }
      param_signature = param_oids.map { |oid| db.result_types.identity(oid) }.freeze
      imports.each { |ref| ref.check_binds!(self, params, param_signature) }
      LOCK.synchronize do
        next if compiled?
        @write_reason, @pg_name, @key = write_reason, pg_name, pg_name.to_sym
        @signature, @param_map, @format, @result_map, @columns = signature, param_map, format, result_map, columns
        @param_coders = param_map.coders.freeze
        @result_signature = result_signature
        @local_result_types = result_signature.any? { |_, type| !type.is_a?(Integer) }
        check_arity
        @row_class = @query.row_class_for(self)
        define_call(params)
        @compile_input = nil
        @custom_plan = @query.custom_plan_for?(@parts)
        @param_signature = param_signature
        @params = params
      end
      # Borrow this caller's Describe result even if a different caller installed the metadata.
      # It stays live during the block; compile! still owns clearing it.
      yield described if block_given?
      self
    rescue PG::Error => error
      db.retire! if db.fatal_connection_error?(error)
      translated = db.translate_pg_error(error, self)
      raise if translated.equal?(error)
      raise translated, cause: error
    rescue DefinitionError => e
      raise if e.message.start_with?(label)
      raise DefinitionError, "#{label} (#{@query.location}): #{e.message}"
    ensure
      described&.clear
    end

    def fail!(message)
      raise DefinitionError, "#{label} (#{@query.location}): #{message}"
    end

    def raise_invalid_bind(error)
      raise ArgumentError, "#{label} (#{@query.location}): #{error.message}", cause: error
    end

    # Argument decoding happens before Ruby enters the generated method. The forwarding
    # wrapper catches that error without collecting keywords on successful calls.
    def raise_bind_error(error, implementation, expected, positional_count, *args, **binds)
      frame = error.backtrace_locations&.first
      raise error unless args.size == positional_count && frame &&
        [frame.path, frame.lineno] == implementation.source_location

      missing = expected - binds.keys
      unknown = binds.keys - expected
      problems = []
      problems << "missing #{missing.size == 1 ? 'bind' : 'binds'} #{missing.map(&:inspect).join(', ')}" unless missing.empty?
      problems << "unknown #{unknown.size == 1 ? 'bind' : 'binds'} #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?
      raise error if problems.empty?

      query_label = @parts.empty? ? label : "#{@query.name}[#{@parts.join(', ')}]"
      raise ArgumentError, "#{query_label} #{problems.join('; ')} (expects: #{expected.empty? ? 'none' : expected.join(', ')})", cause: error
    end

    private

    def check_arity
      count = @columns.size
      case @query.arity
      when :column, :value then count == 1 or fail!("a #{@query.arity} query returns one column; this selects #{count}")
      when :exec then count.zero? or fail!("an exec query returns the number of rows affected; to read RETURNING use value, one or many")
      else count.positive? or fail!("a #{@query.arity} query must return columns; use exec for a write that returns nothing")
      end
    end

    # With Qsql.diagnostics, the public entry point forwards to the implementation so a missing or
    # unknown bind can be reported with the query name and its expected binds. That forwarding costs
    # ~30ns per call under YJIT, so without diagnostics (production) the entry point is an alias of
    # the implementation and Ruby's own ArgumentError is raised.
    def self.entry(public_name, implementation, names, positional, raiser)
      return "alias_method :#{public_name}, :#{implementation}" unless Qsql.diagnostics
      <<~RUBY
        def #{public_name}(...)
          #{implementation}(...)
        rescue ArgumentError => error
          #{raiser}(error, method(:#{implementation}), #{names.inspect}, #{positional}, ...)
        end
        private :#{implementation}
      RUBY
    end

    # Keep explicit keywords on the generated implementations to avoid allocating a bind Hash.
    def define_call(params)
      names = params.map(&:name)
      binds = names.empty? ? 'NO_BINDS' : "[#{names.join(', ')}]"
      skip = @query.empty_bind
      if skip && !params.any? { |param| param.name == skip && param.type.end_with?("[]") }
        fail!("skip_if_empty needs an array bind; :#{skip} is not an array bind in this statement")
      end
      encoders = @param_coders
      coercions = Statement.coercions(params, encoders: encoders).join("\n          ")
      wire_binds = if names.empty?
        "NO_BINDS"
      else
        "[#{names.each_with_index.map { |name, i| Statement.wire_encode_expr(name, encoders[i], '@param_coders', i) }.join(', ')}]"
      end
      body =
        case @query.arity
        when :many   then @query.keyed ? "@row_class.load_keyed(result)" : "@row_class.load(result)"
        when :one    then "@row_class.load_one(result)"
        when :tuples then "result.values"
        when :column then "result.column_values(0)"
        when :value  then "result.ntuples.zero? ? nil : result.getvalue(0, 0)"
        when :exec   then "result.cmd_tuples"
        end
      singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def execute_call(db#{names.map { |name| ", #{name}:" }.join})
          #{coercions}
          #{"return #{@query.keyed ? '{}' : '[]'} if Array === #{skip} && #{skip}.empty?" if skip}
          result = db.exec(self, #{binds})
          #{body}
        ensure
          result&.clear
        end

        def encode_pipeline_params(#{names.map { |name| "#{name}:" }.join(', ')})
          #{coercions}
          #{"return nil if Array === #{skip} && #{skip}.empty?" if skip}
          #{wire_binds}
        end

        def load_result(result)
          #{body}
        end

        #{Statement.entry(:call, :execute_call, names, 1, "raise_bind_error")}
        #{Statement.entry(:pipeline_params, :encode_pipeline_params, names, 0, "raise_bind_error")}
      RUBY
    end
  end

  # A named query. It is itself the statement with no optional parts.
  class Query < Statement
    attr_reader :arity, :location, :source_path, :associations, :keyed, :empty_bind

    def row_source
      @row_source ||= (@shape_statement && %i[many one].include?(@arity) ? Row.source(self, @shape_statement.columns) : nil)
    end

    def initialize(owner, arity, sql, location, imports = [])
      super(self, [])
      @owner = owner
      @arity = arity
      @template = sql.strip
      @imports = imports.uniq.freeze
      @source_path = File.expand_path(location.absolute_path || location.path).freeze
      @location = "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
      @optionals = {}
      @associations = {}
      @variants = { [].freeze => self }.freeze
      @lookup = { [].freeze => self }.freeze # variant(*names) as called, in any order, to its statement
      @row_blocks = []
    end

    # Queries are named by the constant they are assigned to.
    def name
      @name ||= begin
        const = @owner.constants(false).find { |c| !@owner.autoload?(c, false) && @owner.const_get(c, false).equal?(self) }
        const or raise DefinitionError, "the query at #{@location} must be assigned to a constant"
        "#{@owner.name}::#{const}".freeze
      end
    end

    # One part can replace several markers, e.g. a JOIN and its WHERE predicate.
    def optional(name, sql)
      declare_optional(name, sql, caller_locations(1, 1).first)
    end

    private def declare_optional(name, sql, location)
      definable!
      site = "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
      part = Statement.parse_identifier(name, WORD_IDENTIFIER) or
        raise DefinitionError, "#{site}: optional part name #{name.inspect} must match /\\A\\w+\\z/"
      locations = (@optional_locations ||= {})
      if (previous = locations[part])
        raise DefinitionError, "#{site}: optional part #{part.inspect} already declared at #{previous}; use a different name"
      end
      patches = case sql
                when Hash
                  raise DefinitionError, "#{site}: optional part #{part.inspect} must replace at least one marker" if sql.empty?
                  sql
                when String
                  { part => sql }
                else
                  raise DefinitionError, "#{site}: optional part #{part.inspect} SQL must be a String or Hash"
                end
      imports = []
      @optionals[part] = patches.to_h do |marker, text|
        marker_sym = Statement.parse_identifier(marker, WORD_IDENTIFIER) or
          raise DefinitionError, "#{site}: marker name #{marker.inspect} must match /\\A\\w+\\z/"
        unless String === text
          raise DefinitionError, "#{site}: optional part #{part.inspect} SQL for /*#{marker_sym}*/ must be a String"
        end
        SQL.marker?(@template, marker_sym) or raise DefinitionError, missing_marker_message(marker_sym)
        [marker_sym, @owner.send(:expand, text, location, strip: true, imports:)]
      end
      (@optional_imports ||= {})[part] = imports.uniq.freeze unless imports.empty?
      locations[part] = site
      @invocation_inputs = nil
      self
    end

    # Collect optional parts together with their binds, without taking a connection.
    def build(**binds)
      inputs = @invocation_inputs || LOCK.synchronize do
        @invocation_inputs ||= Invocation::Inputs.new(@template, @optionals)
      end
      Invocation.new(self, inputs, binds)
    end

    # The statement with these optional parts switched on. Pick parts per request; the statement
    # compiles on its first call and is prepared per connection when used, so only the combinations
    # a process actually runs cost anything. The lookup is one Hash read after the first call.
    def variant(*names)
      @lookup[names] || LOCK.synchronize do
        @lookup[names] || begin
          names.each do |part|
            unless part.instance_of?(Symbol) && @optionals.key?(part)
              raise DefinitionError, "#{name}: unknown optional part #{part.inspect}; declared: #{@optionals.keys.inspect}"
            end
          end
          parts = names.uniq.sort.freeze
          statement = @variants[parts] || begin
            replacements_for(parts) # reject competing parts before registering the statement
            created = Statement.new(self, parts)
            @variants = @variants.merge(parts => created).freeze
            created
          end
          additions = {}
          additions[parts] = statement unless @lookup.key?(parts)
          if names != parts && names.size == parts.size && (@lookup.size + additions.size - @variants.size) < MAX_LOOKUP_ALIASES
            additions[names.freeze] = statement
          end
          @lookup = @lookup.merge(additions).freeze unless additions.empty?
          statement
        end
      end
    end

    # A snapshot of part names and the markers they replace, without registering variants.
    def optional_markers = @optionals.transform_values(&:keys)

    # Every combination of optional parts that can be switched on together (parts that replace the
    # same marker are alternatives), or nil when there are more than limit.
    def combinations(limit)
      markers = optional_markers
      @optionals.each_key.reduce([[]]) do |combos, part|
        more = combos.filter_map { |combo| combo + [part] if combo.none? { |other| markers[other].intersect?(markers[part]) } }
        return nil if combos.size + more.size > limit
        combos + more
      end
    end

    # Load children with one extra statement: WHERE foreign_key = ANY(:bind).
    # The child may take more binds; they are passed on from the parent's binds of the same name.
    def has_many(name, child, foreign_key:, key: :id, bind: nil, pluck: nil)
      definable!
      location = caller_locations(1, 1).first
      site = "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
      association = Association.new(self, name, child, key, foreign_key, bind, pluck, site:)
      locations = (@association_locations ||= {})
      if (previous = locations[association.name])
        raise DefinitionError, "#{site}: association #{association.name.inspect} already declared at #{previous}; use a different name"
      end
      locations[association.name] = site
      @associations[association.name] = association
      self
    end

    # Build the hash directly from the result, without a temporary array of rows.
    def index_by(column) = key_rows(:index, column)
    def group_by(column) = key_rows(:group, column)

    # This is a declaration about the SQL: an empty bind guarantees no matching rows.
    def skip_if_empty(bind)
      definable!
      if @empty_bind
        raise DefinitionError, "#{@location}: already skipping on empty :#{@empty_bind}; declare only one skip_if_empty"
      end
      @arity == :many or fail!("skip_if_empty is for many queries")
      bind_sym = Statement.parse_identifier(bind, BIND_IDENTIFIER) or
        raise DefinitionError, "#{@location}: #{bind.inspect} cannot be a skip_if_empty bind name"
      @empty_bind = bind_sym
      self
    end

    # Plan every call with its real values instead of reusing one prepared plan. Use it when the
    # best plan depends on the values: skewed data, or a LIMIT that swings from 1 to 10,000.
    # Pass declared optional part names to apply custom planning only to variants that include any
    # of those parts, leaving the base query and other variants prepared. It costs a parse and a
    # plan per call.
    def custom_plan(*parts)
      declare_custom_plan(parts, caller_locations(1, 1).first)
    end

    private def declare_custom_plan(parts, location)
      definable!
      if parts.empty?
        @custom_plan_all = true
        return self
      end
      site = "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
      validated = parts.map do |raw|
        part = Statement.parse_identifier(raw, WORD_IDENTIFIER)
        unless part && @optionals.key?(part)
          raise DefinitionError, "#{site}: unknown optional part #{raw.inspect}; declared: #{@optionals.keys.inspect}"
        end
        part
      end
      targets = (@custom_plan_parts ||= {})
      validated.each { |part| targets[part] = true }
      self
    end

    def custom_plan_for?(parts)
      return true if @custom_plan_all
      return false unless @custom_plan_parts && !parts.empty?
      parts.any? { |part| @custom_plan_parts.key?(part) }
    end

    def custom_plan? = !!@custom_plan_all

    # Add plain Ruby methods to the generated row class.
    def row(&block)
      definable!
      @row_blocks << block
      self
    end

    # Rows that become Active Record records need every column their model has, so `*` suits them.
    def hydrated! = @hydrated = true
    def hydrated? = !!@hydrated

    def association(name)
      (name.instance_of?(Symbol) && @associations[name]) ||
        raise(DefinitionError, "#{self.name}: no association #{name.inspect}; declared: #{@associations.keys.inspect}")
    end

    # The statements boot! compiles: the query, each optional part on its own, and every variant the
    # code has named so far. Any other combination compiles on first use.
    def known_statements
      @optionals.each_key { |part| variant(part) }
      @variants.values
    end

    def sql_for(parts)
      SQL.switch(@template, @optionals.values.flat_map(&:keys), replacements_for(parts), expansion_limit(parts))
    end

    private def expansion_limit(parts)
      Subquery::MAX_BYTES unless subqueries_for(parts).empty?
    end

    def subqueries_for(parts)
      return @imports unless @optional_imports && !parts.empty?
      (@imports + parts.filter_map { |part| @optional_imports[part] }.flatten(1)).uniq.freeze
    end

    # A variant first used after a migration returns newer columns than the statements compiled before
    # it. That is the schema's doing, not the optional part's, if the first of those now returns the
    # same ones. => that statement, or nil
    def statement_before_migration(db, result_signature)
      first = @shape_statement
      return if first.nil? || first.result_signature == result_signature
      described = db.describe(first.sql)
      first if db.signature(described) == result_signature
    ensure
      described&.clear
    end

    # All variants share one row class and one result shape.
    def row_class_for(statement)
      shape = statement.columns.each_with_index.map { |c, i| [c.name, statement.result_signature[i][1]] }
      if @shape
        shape == @shape or statement.fail!(projection_mismatch_message(statement))
      end
      if %i[many one].include?(@arity)
        overlap = @associations.keys.map(&:to_s) & shape.map(&:first)
        overlap.empty? or statement.fail!("association :#{overlap.first} has the same name as a column")
        if @keyed && !shape.any? { |name, _| name == @keyed.last }
          statement.fail!("does not select #{@keyed.last}; select it or change the key column")
        end
      end
      unless @shape
        @shape = shape
        @shape_statement = statement
      end
      return unless %i[many one].include?(@arity)
      @row_class ||= Row.build(self, statement.columns, @row_blocks, @shape, statement.signature.map(&:last))
    end

    def seal!(reason = :compiled) = @sealed ||= reason
    def sealed? = !@sealed.nil?

    private

    def missing_marker_message(marker)
      available = SQL.markers(@template)
      if available.empty?
        "#{@location}: no /*#{marker}*/ marker in the SQL (available markers: none)"
      else
        suggestion = if defined?(DidYouMean::SpellChecker)
          DidYouMean::SpellChecker.new(dictionary: available).correct(marker.to_s).first
        end
        listed = available.map { |m| "/*#{m}*/" }.join(", ")
        hint = suggestion ? "; did you mean /*#{suggestion}*/?" : ""
        "#{@location}: no /*#{marker}*/ marker in the SQL#{hint} (available markers: #{listed})"
      end
    end

    def projection_mismatch_message(statement)
      expected = column_descriptors(@shape_statement)
      actual = column_descriptors(statement)
      expected_by_name = expected.to_h { |col_name, id, type| [col_name, [id, type]] }
      actual_by_name = actual.to_h { |col_name, id, type| [col_name, [id, type]] }

      diff = []
      missing = expected.filter_map { |col_name, _, type| "#{col_name} #{type}" unless actual_by_name.key?(col_name) }
      added = actual.filter_map { |col_name, _, type| "#{col_name} #{type}" unless expected_by_name.key?(col_name) }
      changed = expected.filter_map do |col_name, exp_id, exp_type|
        next unless (act = actual_by_name[col_name])
        act_id, act_type = act
        "#{col_name} #{exp_type} -> #{act_type}" if exp_id != act_id
      end
      common_expected = expected.filter_map { |col_name, _, _| col_name if actual_by_name.key?(col_name) }
      common_actual = actual.filter_map { |col_name, _, _| col_name if expected_by_name.key?(col_name) }

      diff << "missing: #{missing.join(', ')}" unless missing.empty?
      diff << "added: #{added.join(', ')}" unless added.empty?
      diff << "type changed: #{changed.join(', ')}" unless changed.empty?
      diff << "reordered" if common_expected != common_actual

      expected_list = expected.map { |col_name, _, type| "#{col_name} #{type}" }.join(", ")
      actual_list = actual.map { |col_name, _, type| "#{col_name} #{type}" }.join(", ")
      "returns different columns than #{@shape_statement.label}; optional parts must not change the SELECT list " \
        "(#{diff.join('; ')}; expected: #{expected_list}; got: #{actual_list})"
    end

    def column_descriptors(statement)
      statement.columns.each_with_index.map do |col, i|
        identity = statement.result_signature[i][1]
        [col.name, identity, Integer === identity ? col.type : identity.to_s]
      end
    end

    def key_rows(mode, column)
      definable!
      if @keyed
        previous_mode, previous_column = @keyed
        raise DefinitionError, "#{@location}: already keyed by #{previous_mode}_by(:#{previous_column}); declare only one of index_by and group_by"
      end
      @arity == :many or fail!("index_by and group_by are for many queries")
      col = Statement.parse_identifier(column) or
        raise DefinitionError, "#{@location}: #{column.inspect} cannot be a #{mode}_by column name"
      @keyed_column = col
      @keyed = [mode, col.name].freeze
      self
    end

    def replacements_for(parts)
      owners = {}
      parts.each_with_object({}) do |part, replacements|
        @optionals.fetch(part).each do |marker, sql|
          if (other = owners[marker])
            raise DefinitionError, "#{name}: optional parts :#{other} and :#{part} both replace /*#{marker}*/, " \
              "so they are alternatives and can't be selected together (selected: #{parts.map(&:inspect).join(', ')}). " \
              "Select only one, or give one of them its own marker."
          end
          owners[marker] = part
          replacements[marker] = sql
        end
      end
    end

    def definable!
      if @sealed == :subquery
        raise DefinitionError, "#{name} is already used as a subquery; finish its declaration before importing it"
      end
      raise DefinitionError, "#{name} is already compiled; declare everything before Qsql.boot!" if @sealed
    end
  end

  # A statement plus the associations to load with it.
  class Plan
    attr_reader :statement, :associations

    def initialize(statement, associations)
      @statement = statement
      @associations = associations.freeze
    end

    def call(db, **binds)
      compile!(db)
      call(db, **binds)
    end

    def compile!(db)
      return self if @compiled
      @statement.compile!(db)
      %i[many one].include?(@statement.query.arity) or @statement.fail!("associations need a many or one query")
      @statement.fail!("association load plans need an unkeyed query; remove index_by or group_by") if @statement.query.keyed
      @associations.each { |association| association.compile_child!(db) }
      LOCK.synchronize do
        next if @compiled
        names = @statement.params.map(&:name)
        # Only db and result are reserved bind names. Keep all other generated locals
        # distinct from this statement's public keyword parameters.
        fresh = lambda do |local|
          local = "_#{local}" while names.include?(local.to_sym)
          local
        end
        rows = fresh.call("rows")
        batch = @associations.size > 1 ? fresh.call("pipeline") : nil
        loads = @associations.each_with_index.map do |association, i|
          association.compile!(@statement)
          "@associations[#{i}].load(db, #{rows}, #{batch || 'nil'}#{association.forwarded.map { |name| ", #{name}" }.join})"
        end.join("\n")
        many = @statement.query.arity == :many
        singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          def execute_call(db#{names.map { |n| ", #{n}:" }.join})
            result = @statement.call(db#{names.map { |n| ", #{n}: #{n}" }.join})
            return result if #{many ? 'result.empty?' : 'result.nil?'}
            #{rows} = #{many ? 'result' : '[result]'}
            #{batch ? "db.pipeline do |#{batch}|\n#{loads}\nend" : loads}
            result
          end

          #{Statement.entry(:call, :execute_call, names, 1, "@statement.raise_bind_error")}
        RUBY
        @compiled = true
      end
      self
    end
  end

  module Schema
    EXPLAIN_PREFIX = "EXPLAIN (GENERIC_PLAN, VERBOSE, FORMAT JSON) "
    OUTER_JOIN = /\b(?:left|right|full)\s+(?:outer\s+)?join\b/
    GROUPING_SETS = /\b(?:(?:rollup|cube)\s*\(|grouping\s+sets\b)/
    EVERY_TABLE = Object.new.tap { |all| def all.include?(_) = true }

    # Result columns with types from Describe and nullability from the catalog.
    # A column is only called not null when it can be shown: a NOT NULL table column that no outer
    # join or grouping set can null. Force it either way with an alias: AS "name?" or AS "name!".
    def self.columns(db, statement, described, sql)
      nulled = nil
      seen = {}
      code = SQL.code(sql).downcase(:ascii)
      grouping_sets = code.match?(GROUPING_SETS)
      outer_join = !grouping_sets && code.match?(OUTER_JOIN)
      (0...described.nfields).map do |i|
        raw = described.fname(i)
        name = raw.delete_suffix("?").delete_suffix("!")
        name.match?(/\A[a-z_][a-z0-9_]*\z/) or statement.fail!("column #{i + 1} is named #{raw.inspect}; give it a name with AS")
        statement.fail!("column #{name} is selected twice; alias one of them") if seen[name]
        seen[name] = true
        Row.taken?(name) and statement.fail!("column #{name} collides with a Ruby method; alias it")
        table = described.ftable(i)
        nullable =
          if raw.end_with?("?") then true
          elsif raw.end_with?("!") then false
          elsif !db.types.not_null?(db, table, described.ftablecol(i)) then true
          elsif grouping_sets then true
          elsif !outer_join then false
          else (nulled ||= outer_joined_tables(db, sql)).include?(table)
          end
        Column.new(name, db.types.name(described.ftype(i)), nullable)
      end
    end

    # Table oids that sit on the nullable side of an outer join in the generic plan, with the
    # partitioned tables their partitions belong to. Every table when the plan cannot say
    # (PostgreSQL before 16, or a nullable side the planner replaced), which errs towards nullable.
    def self.outer_joined_tables(db, sql)
      return EVERY_TABLE if db.pg.server_version < 160_000
      begin
        plan = JSON.parse(db.catalog("#{EXPLAIN_PREFIX}#{sql}")[0][0])[0]["Plan"]
      rescue PG::Error => error
        error.instance_variable_set(:@qsql_sql_offset, EXPLAIN_PREFIX.length) unless error.frozen?
        raise
      end
      tables = []
      walk = lambda do |node, nulled|
        tables << [node["Schema"], node["Relation Name"]] if nulled && node["Relation Name"]
        throw :unknown if nulled && node["Node Type"] == "Result"
        (node["Plans"] || []).each do |child|
          side = child["Parent Relationship"]
          walk.(child, nulled || case node["Join Type"]
                                 when "Left" then side == "Inner"
                                 when "Right" then side == "Outer"
                                 when "Full" then true
                                 end)
        end
      end
      catch(:unknown) { walk.(plan, false) || true } or return EVERY_TABLE
      return [] if tables.empty?
      text_array = PG::TextEncoder::Array.new
      db.catalog(<<~SQL, tables.uniq.transpose.map { |list| text_array.encode(list) }).map { |oid,| oid.to_i }
        WITH RECURSIVE nulled AS (
          SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE (n.nspname, c.relname) IN (SELECT * FROM unnest($1::text[], $2::text[]))
          UNION
          SELECT i.inhparent FROM pg_inherits i JOIN nulled ON nulled.oid = i.inhrelid
        )
        SELECT oid::text FROM nulled
      SQL
    end
  end
end
