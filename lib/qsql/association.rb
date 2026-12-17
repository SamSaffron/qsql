# frozen_string_literal: true

module Qsql
  # has_many: one extra fixed-shape statement, stitched to its parents by generated code.
  class Association
    # Integer widths and text/varchar work without changing the values stitched in Ruby.
    TYPE_FAMILIES = [Statement::INTEGERS, %w[text varchar].freeze].freeze
    private_constant :TYPE_FAMILIES

    # Child binds, other than the array of keys, that are passed on from the parent's binds.
    attr_reader :forwarded, :child, :name, :key, :foreign_key, :bind, :pluck

    def initialize(parent, name, child, key, foreign_key, bind, pluck, site: parent.location)
      @parent = parent
      @name = Statement.parse_identifier(name)
      unless @name && !Row.taken?(@name)
        raise DefinitionError, "#{@parent.location}: #{name.inspect} cannot be an association name"
      end
      unless Statement === child
        raise DefinitionError, "#{site}: association #{@name.inspect} child must be a qsql query or variant, got #{child.class}"
      end
      @child = child
      @key = validate_option!(:key, key, site)
      @foreign_key = validate_option!(:foreign_key, foreign_key, site)
      @bind = bind.nil? ? nil : validate_option!(:bind, bind, site, Statement::BIND_IDENTIFIER)
      @pluck = pluck.nil? ? nil : validate_option!(:pluck, pluck, site)
    end

    def compile_child!(db) = @child.compile!(db)

    # parent is the statement being loaded: the query itself or one of its variants.
    def compile!(parent)
      fail!("associations need a many or one query") unless %i[many one].include?(@parent.arity)
      fail!("association load plans need an unkeyed query; remove index_by or group_by") if @parent.keyed
      fail!("#{@child.label} is classified as a write (#{@child.write_reason}); use a read-only many query as the child") if @child.write?
      @child.query.arity == :many or fail!("#{@child.label} must be a many query")
      key_index = parent.columns.index { |c| c.name == @key.name } or fail!("#{@parent.name} does not select #{@key}")
      arrays = @child.params.select { |param| param.type.end_with?("[]") }
      @bind ||= arrays.first.name if arrays.size == 1
      if @child.query.empty_bind && @child.query.empty_bind != @bind
        fail!("#{@child.label} skips a bind other than the parent keys; use skip_if_empty(:#{@bind}) or remove it")
      end
      key_bind = arrays.find { |param| param.name == @bind } or fail!("#{@child.label} needs one array bind for the parent keys, as in = ANY(:ids); name it with bind: if there are several")
      foreign_key_index = column(@foreign_key)
      validate_key_types!(parent, key_index, foreign_key_index, key_bind)

      forwarded = forwarded_params(parent)
      # Validation above is per parent variant. Only the loader is shared across variants.
      return self if @forwarded
      child_coders = @child.param_map.coders.freeze
      @child_coders = child_coders
      forwarded_encoders = forwarded.map { |param| child_coders[@child.params.index(param)] }
      locals = forwarded.each_with_index.to_h { |param, i| [param.name, "bind#{i}"] }
      values = @child.params.map { |param| param.name == @bind ? "buckets.keys" : locals.fetch(param.name) }
      pipeline_values = @child.params.each_with_index.map do |param, i|
        expr = param.name == @bind ? "buckets.keys" : locals.fetch(param.name)
        Statement.wire_encode_expr(expr, child_coders[i], "@child_coders", i)
      end
      singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def load(db, rows, pipeline#{locals.values.map { |local| ", #{local}" }.join})
          #{Statement.coercions(forwarded, locals, statement: "@child", encoders: forwarded_encoders).join("\n          ")}
          buckets = {}
          rows.each do |row|
            key = row.#{@key}
            row.#{@name} = key.nil? ? [] : (buckets[key] ||= [])
          end
          return if buckets.empty?
          if pipeline
            pipeline.__send__(:enqueue, @child, [#{pipeline_values.join(', ')}]) { |typed| stitch_result(typed, buckets) }
          else
            result = db.exec(@child, [#{values.join(', ')}])
            stitch_result(result, buckets)
          end
        ensure
          result&.clear
        end

        private def stitch_result(result, buckets)
          #{stitch(foreign_key_index)}
          buckets
        end
      RUBY
      @forwarded = locals.keys.freeze
      self
    end

    private

    def validate_key_types!(parent, key_index, foreign_key_index, key_bind)
      key_type = parent.columns[key_index].type
      foreign_key_type = @child.columns[foreign_key_index].type
      key_identity = parent.result_signature[key_index].last
      foreign_key_identity = @child.result_signature[foreign_key_index].last
      unless compatible_types?(key_type, key_identity, foreign_key_type, foreign_key_identity)
        fail!("parent key #{parent.label}.#{@key} (#{type_label(key_type, key_identity)}) is incompatible with " \
              "child foreign key #{@child.label}.#{@foreign_key} (#{type_label(foreign_key_type, foreign_key_identity)})")
      end

      array_identity = @child.param_signature[@child.params.index(key_bind)]
      element_type = key_bind.type.delete_suffix("[]")
      if Integer === key_identity
        return if Integer === array_identity && compatible_type_names?(key_type, element_type)
      elsif !(Integer === array_identity)
        # Describe gives the array's identity, not its element's. Check the element name and schema.
        return if key_type == element_type && key_identity.schema == array_identity.schema
      end
      fail!("parent key #{parent.label}.#{@key} (#{type_label(key_type, key_identity)}) is incompatible with " \
            "#{@child.label} key bind :#{key_bind.name} (#{type_label(key_bind.type, array_identity)})")
    end

    def forwarded_params(parent)
      parent_indices = parent.params.each_with_index.to_h { |param, i| [param.name, i] }
      @child.params.each_with_index.filter_map do |param, i|
        next if param.name == @bind
        parent_index = parent_indices[param.name] or fail!("#{@child.label} takes :#{param.name}, which #{@parent.name} does not; a child can only share its parent's binds")
        parent_type, parent_identity = parent.params[parent_index].type, parent.param_signature[parent_index]
        child_identity = @child.param_signature[i]
        unless compatible_types?(parent_type, parent_identity, param.type, child_identity)
          fail!("forwarded bind :#{param.name} is #{type_label(parent_type, parent_identity)} in #{parent.label} " \
                "but #{type_label(param.type, child_identity)} in #{@child.label}; use compatible SQL types")
        end
        param
      end
    end

    # Names alone don't identify user-defined types, including types shadowing built-ins.
    def compatible_types?(left, left_identity, right, right_identity)
      left_identity == right_identity ||
        (Integer === left_identity && Integer === right_identity && compatible_type_names?(left, right))
    end

    def type_label(name, identity) = Integer === identity ? name : identity

    def compatible_type_names?(left, right)
      return true if left == right
      if left.end_with?("[]") && right.end_with?("[]")
        left, right = left.delete_suffix("[]"), right.delete_suffix("[]")
      end
      TYPE_FAMILIES.any? { |family| family.include?(left) && family.include?(right) }
    end

    def column(name)
      @child.columns.index { |c| c.name == name.to_s } or fail!("#{@child.label} does not select #{name}")
    end

    # Plucked values never become row objects: two column arrays and one loop.
    def stitch(foreign_key_index)
      if @pluck
        <<~RUBY
          keys = result.column_values(#{foreign_key_index})
          values = result.column_values(#{column(@pluck)})
          i = 0
          count = keys.size
          while i < count
            (buckets[keys[i]] || stray(keys[i])) << values[i]
            i += 1
          end
        RUBY
      else
        "@child.row_class.load(result).each { |child| (buckets[child.#{@foreign_key}] || stray(child.#{@foreign_key})) << child }"
      end
    end

    def stray(key)
      raise Error, "#{@parent.name}.has_many :#{@name}: #{@child.label} returned #{@foreign_key} #{key.inspect}, which no parent row has as its #{@key}"
    end

    def validate_option!(option, value, site, pattern = Statement::IDENTIFIER)
      Statement.parse_identifier(value, pattern) or
        raise DefinitionError, "#{site}: association #{@name.inspect} #{option} #{value.inspect} must match #{pattern.inspect}"
    end

    def fail!(message)
      raise DefinitionError, "#{@parent.name}.has_many :#{@name} (#{@parent.location}): #{message}"
    end
  end
end
