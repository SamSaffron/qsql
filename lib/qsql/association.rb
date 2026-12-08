# frozen_string_literal: true

module Qsql
  # has_many: one extra fixed-shape statement, stitched to its parents by generated code.
  class Association
    # Child binds, other than the array of keys, that are passed on from the parent's binds.
    attr_reader :forwarded, :child, :name, :key, :foreign_key, :bind, :pluck

    def initialize(parent, name, child, key, foreign_key, bind, pluck)
      @parent, @name, @child, @key, @foreign_key, @bind, @pluck = parent, name, child, key, foreign_key, bind, pluck
    end

    def compile_child!(db) = @child.compile!(db)

    # parent is the statement being loaded: the query itself or one of its variants.
    def compile!(parent)
      fail!("associations need a many or one query") unless %i[many one].include?(@parent.arity)
      fail!("association load plans need an unkeyed query; remove index_by or group_by") if @parent.keyed
      fail!("#{@child.label} is classified as a write (#{@child.write_reason}); use a read-only many query as the child") if @child.write?
      @child.query.arity == :many or fail!("#{@child.label} must be a many query")
      parent.columns.any? { |c| c.name == @key.to_s } or fail!("#{@parent.name} does not select #{@key}")
      arrays = @child.params.select { |param| param.type.end_with?("[]") }.map(&:name)
      @bind ||= arrays.first if arrays.size == 1
      if @child.query.empty_bind && @child.query.empty_bind != @bind
        fail!("#{@child.label} skips a bind other than the parent keys; use skip_if_empty(:#{@bind}) or remove it")
      end
      arrays.include?(@bind) or fail!("#{@child.label} needs one array bind for the parent keys, as in = ANY(:ids); name it with bind: if there are several")
      forwarded = @child.params.reject { |param| param.name == @bind }
      missing = forwarded.map(&:name) - parent.params.map(&:name)
      missing.empty? or fail!("#{@child.label} takes :#{missing.first}, which #{@parent.name} does not; a child can only share its parent's binds")
      # Validation above is per parent variant. Only the loader is shared across variants.
      return self if @forwarded
      locals = forwarded.each_with_index.to_h { |param, i| [param.name, "bind#{i}"] }
      values = @child.params.map { |param| param.name == @bind ? "buckets.keys" : locals.fetch(param.name) }
      singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def load(db, rows, pipeline#{locals.values.map { |local| ", #{local}" }.join})
          #{Statement.coercions(forwarded, locals).join("\n          ")}
          buckets = {}
          rows.each do |row|
            key = row.#{@key}
            row.#{@name} = key.nil? ? [] : (buckets[key] ||= [])
          end
          return if buckets.empty?
          params = [#{values.join(', ')}]
          if pipeline
            pipeline.__send__(:enqueue, @child, params) { |typed| stitch_result(typed, buckets) }
          else
            result = db.exec(@child, params)
            stitch_result(result, buckets)
          end
        ensure
          result&.clear
        end

        private def stitch_result(result, buckets)
          #{stitch}
          buckets
        end
      RUBY
      @forwarded = locals.keys.freeze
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
            (buckets[keys[i]] || stray(keys[i])) << values[i]
            i += 1
          end
        RUBY
      else
        column(@foreign_key)
        "@child.row_class.load(result).each { |child| (buckets[child.#{@foreign_key}] || stray(child.#{@foreign_key})) << child }"
      end
    end

    def stray(key)
      raise Error, "#{@parent.name}.has_many :#{@name}: #{@child.label} returned #{@foreign_key} #{key.inspect}, which no parent row has as its #{@key}"
    end

    def fail!(message)
      raise DefinitionError, "#{@parent.name}.has_many :#{@name} (#{@parent.location}): #{message}"
    end
  end
end
