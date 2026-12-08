# frozen_string_literal: true

module Qsql
  module Rails
    HYDRATABLE_TYPES = %i[boolean date datetime decimal enum float integer string text timestamp timestamptz uuid].freeze
    HYDRATABLE_ARRAY_TYPES = %i[boolean integer string text].freeze
    private_constant :HYDRATABLE_TYPES, :HYDRATABLE_ARRAY_TYPES

    # The model's real columns, not Active Record attribute aliases or associations.
    # Keep the projection checked and complete before instantiate runs any find callbacks.
    def self.instantiate(model, row, columns: nil)
      shape = row.class.column_types if row.is_a?(Row)
      raise ArgumentError, "expected a qsql row from a one or many query" unless shape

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
      values = row.to_h
      attributes = {}
      # The model memoizes its projection (including ignored columns), but its
      # OIDs may be from another shard. Use the current pool's cached column metadata.
      local_schema = model.schema_cache.columns_hash(model.table_name)
      local_types = nil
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
        unless types.include?(column.type)
          raise ArgumentError, "#{model.name}##{name}: hydration does not support #{column.sql_type_metadata.sql_type}"
        end
        value = values.fetch(source.to_sym)
        if value.nil? && (!column.null || name == locking_key || primary_keys.include?(name))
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
  end
end
