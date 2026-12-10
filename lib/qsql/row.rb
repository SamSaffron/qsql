# frozen_string_literal: true

module Qsql
  # Base of every generated row class. Rows are plain objects: one ivar and one reader per column.
  class Row
    # These indexes are per generated class, never per decoded row. OIDs describe
    # the compilation database; only column_types can be compared across shards.
    def self.column_types = (@column_types ||= @shape.to_h.freeze if @shape)
    def self.column_oids = (@column_oids ||= column_types.keys.zip(@oids).to_h.freeze if @shape)

    # A column or association with one of these names would overwrite a method rows need.
    def self.taken?(name) = method_defined?(name) || %w[initialize to_h deconstruct_keys method_missing respond_to_missing?].include?(name.to_s)

    # The source of a row class. Generated once per query; `qsql show` prints it.
    # Column names only ever appear as symbols and ivars, never as local variables.
    def self.source(query, columns)
      names = columns.map(&:name)
      width = names.map(&:length).max
      types = columns.map { |c| "  # #{c.name.ljust(width)}  #{c.type}#{', nullable' if c.nullable}" }
      locals = names.each_index.map { |i| "c#{i}" }
      values = ->(row) { names.each_index.map { |i| "result.getvalue(#{row}, #{i})" }.join(", ") }
      associations = query.associations.keys.flat_map do |name|
        ["  attr_writer :#{name}",
         "  def #{name} = @#{name} || ::Kernel.raise(Qsql::NotLoaded, \"#{query.name}##{name} is not loaded; call it through .with(:#{name})\")"]
      end
      <<~RUBY
        # Generated from #{query.name} (#{query.location}).
        Class.new(Qsql::Row) do
        #{types.join("\n")}
          def self.column_names = #{names.join(', ').inspect}
          def self.query_location = #{query.location.inspect}

          attr_reader #{names.map { |n| ":#{n}" }.join(', ')}

          def initialize(#{locals.join(', ')})
            #{names.each_index.map { |i| "@#{names[i]} = c#{i}" }.join('; ')}
          end

          def self.load(result)
            count = result.ntuples
            rows = Array.new(count)
            i = 0
            while i < count
              rows[i] = new(#{values.('i')})
              i += 1
            end
            rows
          end

          def self.load_one(result)
            new(#{values.('0')}) unless result.ntuples.zero?
          end

        #{keyed_loader(query, values)}
        #{[*associations, "  def to_h = { #{names.map { |n| "#{n}: @#{n}" }.join(', ')} }"].join("\n")}
          def deconstruct_keys(_) = to_h
        end
      RUBY
    end

    def self.keyed_loader(query, values)
      return unless query.keyed
      mode, column = query.keyed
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
            row = new(#{values.('i')})
            #{put}
            i += 1
          end
          #{check}
          rows
        end
      RUBY
    end

    def self.build(query, source, blocks, shape, oids)
      row_class = eval(source, TOPLEVEL_BINDING, "(row #{query.name})", 1) # rubocop:disable Security/Eval
      row_class.instance_variable_set(:@shape, shape)
      row_class.instance_variable_set(:@oids, oids)
      row_class.set_temporary_name("row(#{query.name})")
      blocks.each { |block| row_class.class_eval(&block) }
      row_class
    end

    private

    def method_missing(name, *args, &block)
      type = self.class
      return super unless type.respond_to?(:column_names)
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
