# frozen_string_literal: true

module Qsql
  # Base of every generated row class. Rows are plain objects: one ivar and one reader per column.
  class Row
    # json and jsonb. pg decodes both JSON null and SQL NULL to nil.
    JSON_OIDS = [114, 3802].freeze
    JSON_TYPES = %w[json jsonb].freeze
    private_constant :JSON_OIDS, :JSON_TYPES

    # These indexes are per generated class, never per decoded row. OIDs describe
    # the compilation database; only column_types can be compared across shards.
    def self.column_names = @column_names
    def self.query_location = @query_location
    def self.column_types = (@column_types ||= @shape.to_h.freeze if @shape)
    def self.column_oids = (@column_oids ||= column_types.keys.zip(@oids).to_h.freeze if @shape)

    # A column or association with one of these names would overwrite a method rows need.
    def self.taken?(name) = method_defined?(name) || %w[initialize to_h deconstruct_keys method_missing respond_to_missing?].include?(name.to_s)

    def self.raise_not_loaded(name)
      ::Kernel.raise Qsql::NotLoaded, "#{@query_name}##{name} is not loaded; call it through .with(:#{name})"
    end

    def self.raise_duplicate_key(column, count, distinct)
      ::Kernel.raise Qsql::Error, "#{@query_name}.index_by(:#{column}): #{count} rows but #{distinct} distinct keys; use group_by(:#{column}) to keep every row"
    end

    def self.validate_shape(query, columns)
      names = columns.map do |c|
        Statement.parse_identifier(c.name)&.name or
          raise DefinitionError, "#{query.name}: invalid column name #{c.name.inspect}"
      end
      assoc_names = query.associations.keys.map do |raw_name|
        Statement.parse_identifier(raw_name)&.name or
          raise DefinitionError, "#{query.name}: invalid association name #{raw_name.inspect}"
      end
      keyed_mode = keyed_column = nil
      if query.keyed
        keyed_mode, raw_column = query.keyed
        unless %i[index group].include?(keyed_mode)
          raise DefinitionError, "#{query.name}: invalid keyed mode #{keyed_mode.inspect}"
        end
        keyed_column = Statement.parse_identifier(raw_column)&.name or
          raise DefinitionError, "#{query.name}: invalid keyed column #{raw_column.inspect}"
      end
      [names, assoc_names, keyed_mode, keyed_column]
    end
    private_class_method :validate_shape

    # Ruby that decodes tuple +t+ into a new row assigned to +target+ (row or rows[i]).
    # pg decodes JSON null and SQL NULL to nil. Only for a nil json/jsonb value, ask
    # libpq which it was and record a JSON null on the row by column index. Readers
    # are unchanged; classes without json columns get the plain constructor call.
    def self.new_row(count, json, t, target, indent = "")
      args = Array.new(count) { |i| json.include?(i) ? "(j#{i} = result.getvalue(#{t}, #{i}))" : "result.getvalue(#{t}, #{i})" }
      return "#{target} = new(#{args.join(', ')})" if json.empty?

      marks = json.map { |i| "row.__send__(:qsql_json_null!, #{i}) if j#{i}.nil? && !result.getisnull(#{t}, #{i})" }
      ["row = new(#{args.join(', ')})", *marks, *("#{target} = row" unless target == "row")].join("\n#{indent}")
    end
    private_class_method :new_row

    def self.load_one_source(count, json, indent = "")
      return "new(#{Array.new(count) { |i| "result.getvalue(0, #{i})" }.join(', ')}) unless result.ntuples.zero?" if json.empty?

      ["return if result.ntuples.zero?", new_row(count, json, "0", "row", indent), "row"].join("\n#{indent}")
    end
    private_class_method :load_one_source

    # Human-readable representation of a row class for `qsql show` only (never evaluated).
    def self.source(query, columns)
      names, assoc_names, keyed_mode, keyed_column = validate_shape(query, columns)
      width = names.map(&:length).max || 0
      types = columns.each_with_index.map do |c, i|
        "  # #{names[i].ljust(width)}  #{c.type}#{', nullable' if c.nullable}"
      end
      locals = names.each_index.map { |i| "c#{i}" }
      json = columns.each_index.select { |i| JSON_TYPES.include?(columns[i].type) }
      associations = assoc_names.flat_map do |name|
        message = "#{query.name}##{name} is not loaded; call it through .with(:#{name})"
        ["  attr_writer :#{name}",
         "  def #{name} = @#{name} || ::Kernel.raise(Qsql::NotLoaded, #{message.inspect})"]
      end
      <<~RUBY
        # Generated from #{query.name} (#{query.location}).
        Class.new(Qsql::Row) do
        #{types.join("\n")}
          def self.column_names = #{names.join(', ').inspect}
          def self.query_location = #{query.location.to_s.inspect}

          attr_reader #{names.map { |n| ":#{n}" }.join(', ')}

          def initialize(#{locals.join(', ')})
            #{names.each_index.map { |i| "@#{names[i]} = c#{i}" }.join('; ')}
          end

          def self.load(result)
            count = result.ntuples
            rows = Array.new(count)
            i = 0
            while i < count
              #{new_row(names.size, json, 'i', 'rows[i]', '      ')}
              i += 1
            end
            rows
          end

          def self.load_one(result)
            #{load_one_source(names.size, json, '    ')}
          end

        #{keyed_source(query, keyed_mode, keyed_column, names.size, json)}
        #{[*associations, "  def to_h = { #{names.map { |n| "#{n}: @#{n}" }.join(', ')} }"].join("\n")}
          def deconstruct_keys(_) = to_h
        end
      RUBY
    end

    def self.keyed_source(query, mode, column, size, json)
      return unless mode
      key = "row.#{column}"
      put = mode == :index ? "rows[#{key}] = row" : "(rows[#{key}] ||= []) << row"
      check = if mode == :index
        prefix = "#{query.name}.index_by(:#{column}): "
        hint = "distinct keys; use group_by(:#{column}) to keep every row"
        "::Kernel.raise Qsql::Error, #{prefix.inspect} + \"\#{count} rows but \#{rows.size} #{hint}\" if rows.size != count"
      end
      <<~RUBY.lines.map { |line| "  #{line}" }.join
        def self.load_keyed(result)
          rows = {}
          count = result.ntuples
          i = 0
          while i < count
            #{new_row(size, json, 'i', 'row', '    ')}
            #{put}
            i += 1
          end
          #{check}
          rows
        end
      RUBY
    end
    private_class_method :keyed_source

    # Build a row class from validated ASCII identifiers and integer column indexes only.
    # Type names, query names and file paths are stored in ivars and never evaluated as Ruby.
    def self.build(query, columns, blocks, shape, oids)
      names, assoc_names, keyed_mode, keyed_column = validate_shape(query, columns)
      row_class = Class.new(Qsql::Row)
      row_class.instance_variable_set(:@shape, shape)
      row_class.instance_variable_set(:@oids, oids)
      row_class.instance_variable_set(:@column_names, names.join(", ").freeze)
      row_class.instance_variable_set(:@query_name, query.name.to_s.freeze)
      row_class.instance_variable_set(:@query_location, query.location.to_s.freeze)
      row_class.attr_reader(*names.map(&:to_sym))
      row_class.attr_writer(*assoc_names.map(&:to_sym)) unless assoc_names.empty?

      locals = names.each_index.map { |i| "c#{i}" }
      json = oids.each_index.select { |i| JSON_OIDS.include?(oids[i]) }
      keyed_method = if keyed_mode
        put = keyed_mode == :index ? "rows[row.#{keyed_column}] = row" : "(rows[row.#{keyed_column}] ||= []) << row"
        check = keyed_mode == :index ? "raise_duplicate_key(:#{keyed_column}, count, rows.size) if rows.size != count" : ""
        <<~RUBY
          def self.load_keyed(result)
            rows = {}
            count = result.ntuples
            i = 0
            while i < count
              #{new_row(names.size, json, 'i', 'row')}
              #{put}
              i += 1
            end
            #{check}
            rows
          end
        RUBY
      end
      assoc_readers = assoc_names.map do |name|
        "def #{name} = @#{name} || self.class.raise_not_loaded(:#{name})"
      end

      row_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def initialize(#{locals.join(', ')})
          #{names.each_index.map { |i| "@#{names[i]} = c#{i}" }.join('; ')}
        end

        def self.load(result)
          count = result.ntuples
          rows = Array.new(count)
          i = 0
          while i < count
            #{new_row(names.size, json, 'i', 'rows[i]')}
            i += 1
          end
          rows
        end

        def self.load_one(result)
          #{load_one_source(names.size, json)}
        end

        #{keyed_method}
        #{assoc_readers.join("\n")}
        def to_h = { #{names.map { |n| "#{n}: @#{n}" }.join(', ')} }
      RUBY
      row_class.set_temporary_name("row(#{query.name})")
      blocks.each { |block| row_class.class_eval(&block) }
      row_class
    end

    def deconstruct_keys(_) = to_h

    private

    # Generated loaders call this only for a json/jsonb value that is JSON null, not SQL NULL.
    # Column and association ivars are lowercase identifiers; the capital letter keeps
    # this bitmask (by column index) from ever sharing an ivar with a selected column.
    def qsql_json_null!(index)
      @QsqlJsonNulls = (@QsqlJsonNulls || 0) | (1 << index)
    end

    # Qsql::Rails passes JSON null to Active Record as "null", as a finder would.
    def qsql_json_null?(index) = @QsqlJsonNulls ? @QsqlJsonNulls[index] == 1 : false

    def method_missing(name, *args, &block)
      type = self.class
      return super unless type.column_names
      if type.private_method_defined?(name) || type.protected_method_defined?(name)
        return super unless Object.ancestors.include?(type.instance_method(name).owner)
      end

      message = if name == :[]
        "#{type} is one row, not a keyed hash. Read columns with methods; index_by/group_by return hashes of rows."
      else
        "#{type} has no column '#{name}'. Columns: #{type.column_names}. Add it to the SELECT at #{type.query_location}"
      end
      ::Kernel.raise ::NoMethodError.new(message, name, args, receiver: self)
    end

    def respond_to_missing?(name, include_private = false) = super
  end
end
