# frozen_string_literal: true

module Q
  # Base of every generated row class. Rows are plain objects: one ivar and one reader per column.
  class Row
    # The source of a row class. Generated once per query; `qsql show` prints it.
    def self.source(query, columns)
      names = columns.map(&:name)
      width = names.map(&:length).max
      types = columns.map { |c| "  # #{c.name.ljust(width)}  #{c.type}#{', nullable' if c.nullable}" }
      associations = query.associations.keys.flat_map do |name|
        ["  attr_writer :#{name}",
         "  def #{name} = @#{name} || raise(Q::NotLoaded, \"#{query.name}##{name} is not loaded; call it through .with(:#{name})\")"]
      end
      <<~RUBY
        # Generated from #{query.name} (#{query.location}).
        Class.new(Q::Row) do
        #{types.join("\n")}
          attr_reader #{names.map { |n| ":#{n}" }.join(', ')}

          def initialize(#{names.join(', ')})
            #{names.map { |n| "@#{n} = #{n}" }.join('; ')}
          end

          def self.load(result)
            count = result.ntuples
            rows = Array.new(count)
            i = 0
            while i < count
              rows[i] = new(#{names.each_index.map { |i| "result.getvalue(i, #{i})" }.join(', ')})
              i += 1
            end
            rows
          end

        #{associations.join("\n")}
          def to_h = { #{names.map { |n| "#{n}: @#{n}" }.join(', ')} }
          def deconstruct_keys(_) = to_h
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
