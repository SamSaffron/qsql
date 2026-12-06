# frozen_string_literal: true

module Qsql
  # Base of every generated row class. Rows are plain objects: one ivar and one reader per column.
  class Row
    # A column or association with one of these names would overwrite a method rows need.
    def self.taken?(name) = method_defined?(name) || %w[initialize to_h deconstruct_keys].include?(name.to_s)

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
         "  def #{name} = @#{name} || raise(Qsql::NotLoaded, \"#{query.name}##{name} is not loaded; call it through .with(:#{name})\")"]
      end
      <<~RUBY
        # Generated from #{query.name} (#{query.location}).
        Class.new(Qsql::Row) do
        #{types.join("\n")}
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
          rows
        end
      RUBY
    end

    def self.build(query, source, blocks)
      row_class = eval(source, TOPLEVEL_BINDING, "(row #{query.name})", 1) # rubocop:disable Security/Eval
      row_class.set_temporary_name("row(#{query.name})")
      blocks.each { |block| row_class.class_eval(&block) }
      row_class
    end
  end
end
