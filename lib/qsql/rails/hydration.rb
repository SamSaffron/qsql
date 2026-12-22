# frozen_string_literal: true

require "json"

module Qsql
  module Rails
    HYDRATABLE_TYPES = %i[boolean date datetime decimal enum float inet integer json jsonb string text timestamp timestamptz uuid].freeze
    HYDRATABLE_ARRAY_TYPES = %i[boolean inet integer string text].freeze
    # Builtin [scalar, array] OIDs of types that Active Record receives as raw text, as
    # from a finder: decoded JSON is re-encoded and IPAddr values are written as
    # PostgreSQL's inet text, so each record parses values it owns (in-place dirty
    # tracking compares them with the raw text). Only these exact types are converted.
    CONVERTED_OIDS = { json: [114, nil], jsonb: [3802, nil], inet: [869, 1041] }.freeze
    # The value was already parsed; JSON.generate's default depth limit can be stricter.
    JSON_OPTIONS = { max_nesting: false }.freeze
    private_constant :HYDRATABLE_TYPES, :HYDRATABLE_ARRAY_TYPES, :CONVERTED_OIDS, :JSON_OPTIONS

    # The model's real columns, not Active Record attribute aliases or associations.
    # Keep the projection checked and complete before instantiate runs any find callbacks.
    # Note: Qsql::Row carries column types, not database/pool/role/shard provenance; callers
    # are responsible for passing only rows read from the model's current pool, role, and shard.
    def self.instantiate(model, row, columns: nil)
      shape = row.class.column_types if row.is_a?(Row)
      raise ArgumentError, "expected a qsql row from a one or many query" unless shape

      attributes = {}
      each_hydration_column(model, shape, columns) do |name, source, required, column, conversion|
        value = row.instance_variable_get(:"@#{source}")
        if conversion
          value = if !value.nil?
            case conversion
            when :json then json_raw(value, "#{model.name}##{name}")
            when :inet then inet_raw(value)
            else inet_array_raw(value)
            end
          elsif conversion == :json && row.__send__(:qsql_json_null?, shape.keys.index(source))
            "null"
          end
        end
        if required && value.nil?
          raise ArgumentError, "#{model.name}##{name}: row column #{source.inspect} must not be NULL"
        end
        # qsql reads a zone-less timestamp as UTC. Rails configured for :local must
        # interpret the same wall-clock fields in the local zone, not shift the instant.
        if value.is_a?(Time) && ActiveRecord.default_timezone == :local && column.sql_type.end_with?("without time zone")
          value = value.strftime("%Y-%m-%d %H:%M:%S.%6N")
        end
        attributes[name] = value
      end
      model.instantiate(attributes)
    end

    def self.each_hydration_column(model, shape, columns)
      schema = model.columns_hash
      primary_keys = Array(model.primary_key)
      if primary_keys.empty? || !primary_keys.all? { |key| schema.key?(key) }
        raise ArgumentError, "#{model.name}: hydration requires a primary key in the model schema"
      end
      locking_key = model.locking_column if model.locking_enabled?
      aliases = columns&.stringify_keys
      if aliases
        unknown = aliases.keys - schema.keys
        raise ArgumentError, "#{model.name}: unknown model columns #{unknown.join(', ')}" unless unknown.empty?
        sources = schema.each_key.map { |name| aliases.fetch(name, name).to_s }
        raise ArgumentError, "#{model.name}: each model column needs a distinct row column" if sources.size != sources.uniq.size
      end
      # The model memoizes its projection (including ignored columns), but its
      # OIDs may be from another shard. Use the current pool's cached column metadata.
      local_schema = model.schema_cache.columns_hash(model.table_name)
      local_types = nil
      converted = nil
      schema.each_key do |name|
        source = aliases&.fetch(name, name)&.to_s || name
        type = shape[source]
        raise ArgumentError, "#{model.name}: row is missing column #{source.inspect} for #{name.inspect}" unless type
        column = local_schema.fetch(name) { raise ArgumentError, "#{model.name}: current database is missing column #{name.inspect}" }
        expected = column.oid
        if expected >= ResultTypes::FIRST_GENERATED_OID
          local_types = hydration_types(model, expected) unless local_types&.key?(expected)
          expected = local_types.fetch(expected)
        end
        unless type == expected
          raise ArgumentError, "#{model.name}##{name}: row column #{source.inspect} has PostgreSQL type #{type}; expected #{column.sql_type} (OID #{column.oid})"
        end
        types = column.array? ? HYDRATABLE_ARRAY_TYPES : HYDRATABLE_TYPES
        oids = CONVERTED_OIDS[column.type]
        if !types.include?(column.type) || (oids && column.oid != oids[column.array? ? 1 : 0])
          raise ArgumentError, "#{model.name}##{name}: hydration does not support #{column.sql_type_metadata.sql_type}"
        end
        conversion = nil
        if oids
          check_attribute_type!(model, name, column)
          (converted ||= []) << [name, column]
          conversion = column.array? ? :inet_array : (column.type == :inet ? :inet : :json)
        end
        required = !column.null || name == locking_key || primary_keys.include?(name)
        yield name, source, required, column, conversion
      end
      # Rails picks an STI class per row; each must read these raw values the same way.
      if converted && schema.key?(model.inheritance_column)
        model.descendants.each do |subclass|
          next if subclass.abstract_class? || subclass.table_name != model.table_name
          converted.each { |name, column| check_attribute_type!(subclass, name, column) }
        end
      end
    end
    private_class_method :each_hydration_column

    # Converted values are only equivalent for Active Record's own column types, not
    # for a custom, serialized, encrypted or normalized attribute over the column.
    def self.check_attribute_type!(model, name, column)
      type = model.attribute_types[name]
      oid = ActiveRecord::ConnectionAdapters::PostgreSQL::OID
      stock = if column.type == :inet
        if column.array?
          type.instance_of?(oid::Array) && type.subtype.instance_of?(oid::Inet) && type.delimiter == ","
        else
          type.instance_of?(oid::Inet)
        end
      else
        type.instance_of?(ActiveRecord::Type::Json) || type.instance_of?(oid::Jsonb)
      end
      return if stock

      raise ArgumentError, "#{model.name}##{name}: hydration supports #{column.sql_type_metadata.sql_type} only with " \
                           "Active Record's own attribute type, not #{type.class}; use a finder for this model"
    end
    private_class_method :check_attribute_type!

    # Active Record's json types parse a String as JSON text and return anything else
    # unchanged. Give each record text to parse for containers (a separate copy that
    # in-place dirty tracking can compare) and for string scalars (which Rails would
    # otherwise parse again). Numbers and booleans are immutable and pass through.
    # Strict generation fails closed on a non-finite float nested in a json value.
    def self.json_raw(value, label)
      case value
      when ::Hash, ::Array, ::String then ::JSON.generate(value, JSON_OPTIONS)
      else value
      end
    rescue ::JSON::GeneratorError => error
      raise ArgumentError, "#{label}: cannot pass this JSON value to Active Record as JSON text (#{error.message})"
    end
    private_class_method :json_raw

    # PostgreSQL's inet output (inet_net_ntop), the raw text a finder hands Rails. pg's
    # decoder (like IPAddr.new) has already cleared host bits beyond the prefix. IPv6
    # compresses the first longest run of two or more zero words and writes ::a.b.c.d
    # and ::ffff:a.b.c.d as embedded IPv4; IPAddr#to_s is the same, but several times slower.
    def self.inet_raw(value)
      prefix = value.prefix
      address = value.to_i
      if value.ipv4?
        text = "#{address >> 24}.#{address >> 16 & 255}.#{address >> 8 & 255}.#{address & 255}"
        return prefix == 32 ? text : "#{text}/#{prefix}"
      end

      high = address >> 64
      low = address & 0xffff_ffff_ffff_ffff
      words = [high >> 48, high >> 32 & 0xffff, high >> 16 & 0xffff, high & 0xffff,
               low >> 48, low >> 32 & 0xffff, low >> 16 & 0xffff, low & 0xffff]
      zeros = -1 # first word of the first longest run of zero words, if 2+ long
      size = 1
      run = 0
      i = 0
      while i < 8
        run = words[i] == 0 ? run + 1 : 0
        if run > size
          size = run
          zeros = i - run + 1
        end
        i += 1
      end
      text = if zeros == 0 && (size == 6 || (size == 5 && words[5] == 0xffff))
        "::#{'ffff:' if size == 5}#{low >> 24 & 255}.#{low >> 16 & 255}.#{low >> 8 & 255}.#{low & 255}"
      elsif zeros < 0
        words.map { |word| word.to_s(16) }.join(":")
      else
        "#{words[0, zeros].map { |word| word.to_s(16) }.join(':')}::#{words[zeros + size, 8].map { |word| word.to_s(16) }.join(':')}"
      end
      prefix == 128 ? text : "#{text}/#{prefix}"
    end
    private_class_method :inet_raw

    # PostgreSQL's array output for inet[] (nested for more dimensions). inet text
    # never needs quotes.
    def self.inet_array_raw(values)
      "{#{values.map { |value| value.nil? ? 'NULL' : (::Array === value ? inet_array_raw(value) : inet_raw(value)) }.join(',')}}"
    end
    private_class_method :inet_array_raw

    def self.hydration_types(model, oid)
      model.with_connection(prevent_permanent_checkout: true) do |adapter|
        # Inspect only libpq/Ruby state. allow_retry skips Rails' preflight verify!
        # for an unverified frontend. Never issue SQL or mark it verified here.
        snapshot = adapter.send(:with_raw_connection, allow_retry: true, materialize_transactions: false) do |pg|
          frontend = adapter.transaction_manager.instance_variable_get(:@qsql_hydration_frontend)
          ResultTypes.for(pg).snapshot if frontend && frontend.first.equal?(pg) && frontend.last == pg.backend_pid
        end
        next snapshot if snapshot&.key?(oid)

        # A catalog read must see this transaction. Use Rails' normal non-retrying
        # access and check the frontend again: verification can replace it.
        adapter.send(:with_raw_connection) do |pg|
          types = ResultTypes.for(pg)
          manager = adapter.transaction_manager
          frontend = manager.instance_variable_get(:@qsql_hydration_frontend)
          pid = pg.backend_pid
          # Rails replaces the manager on reset!, even if the PG object and PID survive.
          unless frontend && frontend.first.equal?(pg) && frontend.last == pid
            types.reset
            manager.instance_variable_set(:@qsql_hydration_frontend, [pg, pid])
          end
          types.identity(oid) # refresh on a newly migrated type, or fail closed
          types.snapshot
        end
      end
    end
    private_class_method :hydration_types

    # Retain the ordinary query/plan as a typed-row API. Names can be strings so
    # the PostgreSQL-only checker can load declarations without loading Rails models.
    def self.hydrate(source, model, columns: nil, associations: {})
      Hydration.new(source, model, columns, associations)
    end

    # Project already-read rows without changing the keyed query's read path.
    def self.project(statement, model, columns: nil)
      RowProjection.new(statement, model, columns)
    end

    # Call after Qsql.boot!, on boot and after Rails reloads. This is separate
    # from SQL compilation: checkers and standalone row callers need no models.
    def self.prepare_hydrations!
      Qsql.queries.each do |query|
        query.known_statements.each do |statement|
          statement.hydrations&.each(&:prepare!)
        end
      end
    end

    class Projection
      attr_reader :model, :sources

      def self.prepare(statement, model_reference, columns)
        model = model_reference.is_a?(String) ? Object.const_get(model_reference) : model_reference
        unless model.is_a?(Class) && model < ActiveRecord::Base && !model.abstract_class?
          statement.fail!("hydration requires a concrete Active Record model")
        end
        pool = model.connection_pool
        [new(model, statement.row_class.column_types, columns), pool]
      end

      def initialize(model, shape, aliases)
        @model = model
        @sources = {}
        fields = []
        Qsql::Rails.__send__(:each_hydration_column, model, shape, aliases) do |name, source, required, column, conversion|
          local_timestamp = column.sql_type.end_with?("without time zone")
          @sources[name] = source
          # Use the actual decoded slot, not a row reader that user methods may
          # override. Only literal names from the checked shape enter this code.
          value = "row.instance_variable_get(#{:"@#{source}".inspect})"
          if conversion
            message = "#{model.name}##{name}: row column #{source.inspect} must not be NULL"
            sql_null = required ? "raise(ArgumentError, #{message.inspect})" : "nil"
            # SQL NULL and JSON null both decode to nil; the row knows which it was.
            sql_null = "(row.__send__(:qsql_json_null?, #{shape.keys.index(source)}) ? 'null'.freeze : #{sql_null})" if conversion == :json
            raw = case conversion
            when :json then "Qsql::Rails.__send__(:json_raw, value, #{"#{model.name}##{name}".inspect})"
            when :inet then "Qsql::Rails.__send__(:inet_raw, value)"
            else "Qsql::Rails.__send__(:inet_array_raw, value)"
            end
            value = "((value = #{value}).nil? ? #{sql_null} : #{raw})"
          elsif local_timestamp || required
            value = "(value = #{value})"
            if required
              message = "#{model.name}##{name}: row column #{source.inspect} must not be NULL"
              value = "(#{value}.nil? ? raise(ArgumentError, #{message.inspect}) : value)"
            end
            if local_timestamp
              value = "(value = #{value}; Time === value && ActiveRecord.default_timezone == :local ? value.strftime('%Y-%m-%d %H:%M:%S.%6N') : value)"
            end
          end
          fields << "#{name.inspect} => #{value}"
        end
        # Rails builds default attributes through with_connection even when
        # the schema cache already knows every column. Warm loaded STI classes
        # as well as the declared model (Rails still selects the class per row).
        model.define_attribute_methods
        model.attributes_builder
        if @sources.key?(model.inheritance_column)
          model.descendants.each do |subclass|
            if !subclass.abstract_class? && subclass.table_name == model.table_name && subclass.connection_pool.equal?(model.connection_pool)
              subclass.define_attribute_methods
              subclass.attributes_builder
            end
          end
        end
        @sources.freeze
        singleton_class.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          def instantiate(row)
            @model.instantiate({#{fields.join(",\n")}})
          end
        RUBY
      end
    end
    private_constant :Projection

    class RowProjection
      def initialize(statement, model, columns)
        unless Statement === statement && statement.query.keyed&.first == :index
          raise ArgumentError, "row projection requires a qsql .index_by query"
        end
        @statement, @model_reference = statement, model
        @columns = columns&.dup&.freeze
        @statement.register_hydration(self)
      end

      # CLI audit metadata only: do not resolve the model name or prepare a projection.
      def qsql_hydration_details
        model_name = Class === @model_reference ? @model_reference.name : @model_reference
        { kind: :projection, source: @statement, model_name:, columns: @columns, associations: {}.freeze }
      end

      def prepare!(db = nil)
        @statement.compile!(db) if db
        @statement.fail!("compile the query or pass a qsql database to prepare!(db)") unless @statement.compiled?
        projection, pool = Projection.prepare(@statement, @model_reference, @columns)
        model = projection.model
        LOCK.synchronize do
          previous_model, by_pool = @prepared
          by_pool = {} unless previous_model.equal?(model)
          @prepared = [model, by_pool.merge(pool => projection).freeze].freeze
        end
        self
      rescue ArgumentError => error
        @statement.fail!(error.message)
      end

      def prepared?
        model, by_pool = @prepared
        by_pool ? by_pool.key?(model.connection_pool) : false
      rescue ActiveRecord::ConnectionNotEstablished
        false
      end

      # Converts already-read keyed rows in place using metadata prepared for the model's
      # current pool. Individual rows do not carry pool/role/shard provenance, so callers
      # must ensure rows were read from the same pool, role, and shard as the model.
      def transform_values!(rows)
        raise ArgumentError, "expected a keyed qsql result" unless Hash === rows
        return rows if rows.empty?

        model, by_pool = @prepared || @statement.fail!("row projection metadata is not prepared; call prepare!(db) at boot")
        projection = by_pool[model.connection_pool] || @statement.fail!("row projection metadata is not prepared for the current Active Record pool; prepare it under this role and shard at boot")
        row_class = @statement.row_class
        rows.transform_values! do |row|
          unless row_class === row
            raise ArgumentError, "expected a qsql row from #{@statement.query.name}"
          end
          projection.instantiate(row)
        end
      end
    end
    private_constant :RowProjection

    class Hydration
      Edge = Struct.new(:source, :reflection, :projection) do
        def target = reflection.name
      end
      private_constant :Edge

      def initialize(source, model, columns, associations)
        case source
        when Statement
          @statement = source
          @associations = []
        when Plan
          @statement = source.statement
          @associations = source.associations
        else
          raise ArgumentError, "hydration requires a qsql statement or association load plan"
        end
        @source, @model_reference = source, model
        @columns = columns&.dup&.freeze
        @mapping = associations.to_h do |name, mapping|
          target, aliases = if mapping.is_a?(Hash)
            unknown = mapping.keys - %i[as columns]
            @statement.fail!("unknown hydration association option #{unknown.first.inspect}") unless unknown.empty?
            [mapping.fetch(:as, name), mapping[:columns]]
          else
            [mapping, nil]
          end
          [name.to_sym, [target.to_sym, aliases&.dup&.freeze].freeze]
        end.freeze
        unknown = @mapping.keys - @associations.map { |edge| edge.name.to_sym }
        @statement.fail!("hydration maps unloaded association #{unknown.first.inspect}; include it in .with") unless unknown.empty?
        @statement.register_hydration(self)
        @associations.each { |edge| edge.child.query.hydrated! }
      end

      # CLI audit metadata only: do not resolve the model name or prepare a projection.
      def qsql_hydration_details
        model_name = Class === @model_reference ? @model_reference.name : @model_reference
        { source: @source, model_name:, columns: @columns, associations: @mapping }
      end

      # An explicit preparation hook also supports applications that skip Rails
      # boot compilation. Metadata I/O must finish before callers use the plan.
      def prepare!(db = nil)
        @source.compile!(db) if db
        query = @statement.query
        unless %i[many one].include?(query.arity) && !query.keyed
          @statement.fail!("hydration requires an unkeyed one or many query")
        end
        unless @statement.compiled? && @associations.all? { |edge| edge.child.compiled? }
          @statement.fail!("compile the query or pass a qsql database to hydration.prepare!(db)")
        end
        parent, pool = Projection.prepare(@statement, @model_reference, @columns)
        model = parent.model
        edges = @associations.map { |association| prepare_edge(parent, association, pool) }
        unless edges.map(&:target).uniq.size == edges.size
          @statement.fail!("hydration needs a distinct Active Record association for each loaded edge")
        end
        prepared = [parent, edges.freeze].freeze
        LOCK.synchronize do
          previous_model, by_pool = @prepared
          # A reload can resolve a different class from the same name.
          by_pool = {} unless previous_model.equal?(model)
          @prepared = [model, by_pool.merge(pool => prepared).freeze].freeze
        end
        self
      rescue ArgumentError => error
        @statement.fail!(error.message)
      end

      def prepared?
        model, by_pool = @prepared
        return false unless by_pool
        pool = model.connection_pool
        prepared = by_pool[pool]
        return false unless prepared
        _, edges = prepared
        edges.all? { |edge| edge.projection.model.connection_pool.equal?(pool) }
      rescue ActiveRecord::ConnectionNotEstablished
        false
      end

      # Verifies that a Rails-leased db belongs to the model's current Active Record pool
      # before running SQL. Standalone Qsql::DB handles carry no pool provenance, so callers
      # passing a standalone db are responsible for matching the model's role and shard.
      def call(db, ...)
        model, by_pool = @prepared || @statement.fail!("hydration metadata is not prepared; call Qsql::Rails.prepare_hydrations! at boot or prepare!(db) explicitly")
        pool = model.connection_pool
        parent, edges = by_pool[pool] || @statement.fail!("hydration metadata is not prepared for the current Active Record pool; prepare it under this role and shard at boot")
        if edges.any? { |edge| !edge.projection.model.connection_pool.equal?(pool) }
          @statement.fail!("hydration requires parent and child on the same prepared Active Record pool")
        end
        if DB === db && (policy = db.policy) && policy.respond_to?(:rails_pool)
          db_pool = policy.rails_pool
          unless same_pool?(db_pool, pool)
            detail = db_pool ? "belongs to a different Active Record pool than #{model.name}" : "has no active Rails lease"
            raise Error, "#{@statement.label}: hydration database #{detail}; pass a db leased for #{model.name}'s current role and shard"
          end
        end
        rows = @source.call(db, ...)
        if @statement.query.arity == :many
          rows.map! { |row| hydrate_row(row, parent, edges) }
        elsif rows
          hydrate_row(rows, parent, edges)
        end
      end

      private

      def same_pool?(db_pool, pool)
        return true if db_pool.equal?(pool)
        return false unless db_pool

        db_pool.role == pool.role &&
          db_pool.shard == pool.shard &&
          same_db_config?(db_pool.db_config, pool.db_config)
      end

      def same_db_config?(a, b)
        return true if a == b
        return false unless a.respond_to?(:configuration_hash) && b.respond_to?(:configuration_hash)

        a.env_name == b.env_name && a.name == b.name && a.configuration_hash == b.configuration_hash
      end

      def prepare_edge(parent, association, pool)
        name = association.name.to_sym
        @statement.fail!("hydration cannot load plucked association :#{name}; select complete child rows") if association.pluck
        target, aliases = @mapping.fetch(name) { [name, nil] }
        reflection = parent.model.reflect_on_association(target)
        unless reflection && %i[has_many has_one belongs_to].include?(reflection.macro) &&
            !reflection.options[:through] && !reflection.options[:polymorphic] && !reflection.options[:as]
          @statement.fail!("#{parent.model.name}##{target}: hydration requires a direct, non-polymorphic association")
        end
        if reflection.macro == :belongs_to
          parent_key, child_key = reflection.foreign_key, reflection.association_primary_key
        else
          parent_key, child_key = reflection.active_record_primary_key, reflection.foreign_key
        end
        child_model = reflection.klass
        unless child_model.connection_pool.equal?(pool)
          @statement.fail!("#{parent.model.name}##{target}: hydration requires parent and child on the same Active Record pool")
        end
        child = Projection.new(child_model, association.child.row_class.column_types, aliases)
        unless parent.sources[parent_key] == association.key.to_s && child.sources[child_key] == association.foreign_key.to_s
          @statement.fail!("#{parent.model.name}##{target}: qsql association :#{name} must join the projected Active Record keys #{parent_key.inspect} and #{child_key.inspect}")
        end
        Edge.new(name, reflection, child).freeze
      end

      def hydrate_row(row, projection, edges)
        record = projection.instantiate(row)
        edges.each do |edge|
          association = record.association(edge.target)
          unless association.reflection.equal?(edge.reflection)
            raise Error, "#{@statement.label}: #{record.class.name} overrides the prepared association :#{edge.target}"
          end
          children = row.public_send(edge.source)
          target = if edge.reflection.collection?
            children.map { |child| edge.projection.instantiate(child) }
          elsif children.size > 1
            raise Error, "#{@statement.label}: qsql association :#{edge.source} returned multiple rows for #{projection.model.name}##{edge.target}"
          elsif !children.empty?
            edge.projection.instantiate(children.first)
          end
          association.target = target
        end
        record
      end
    end
    private_constant :Hydration
  end
end
