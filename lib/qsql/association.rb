# frozen_string_literal: true

module Q
  # has_many: one extra fixed-shape statement, stitched to its parents by generated code.
  class Association
    def initialize(parent, name, child, key, foreign_key, bind, pluck)
      @parent, @name, @child, @key, @foreign_key, @bind, @pluck = parent, name, child, key, foreign_key, bind, pluck
    end

    def compile!(db)
      return self if @compiled
      @child.compile!(db)
      @child.query.arity == :many or fail!("#{@child.label} must be a many query")
      @parent.columns.any? { |c| c.name == @key.to_s } or fail!("#{@parent.name} does not select #{@key}")
      params = @child.params.map(&:name)
      @bind ||= params.first if params.size == 1
      params == [@bind] or fail!("#{@child.label} must take exactly one bind, the array of parent keys (it takes #{params.inspect})")
      @child.params.first.type.end_with?("[]") or fail!(":#{@bind} in #{@child.label} must be an array; write = ANY(:#{@bind})")
      instance_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def load(db, rows)
          return if rows.empty?
          buckets = {}
          rows.each { |row| row.#{@name} = (buckets[row.#{@key}] ||= []) }
          result = db.exec(@child, [buckets.keys])
          #{stitch}
        ensure
          result&.clear
        end
      RUBY
      @compiled = true
      self
    end

    private

    def column(name)
      @child.columns.index { |c| c.name == name.to_s } or fail!("#{@child.label} does not select #{name}")
    end

    # Plucked values never become row objects: two column arrays and one loop.
    def stitch
      if @pluck
        <<~RUBY
          keys = result.column_values(#{column(@foreign_key)})
          values = result.column_values(#{column(@pluck)})
          i = 0
          count = keys.size
          while i < count
            buckets[keys[i]] << values[i]
            i += 1
          end
        RUBY
      else
        column(@foreign_key)
        "@child.row_class.load(result).each { |child| buckets[child.#{@foreign_key}] << child }"
      end
    end

    def fail!(message)
      raise DefinitionError, "#{@parent.name}.has_many :#{@name} (#{@parent.location}): #{message}"
    end
  end
end
