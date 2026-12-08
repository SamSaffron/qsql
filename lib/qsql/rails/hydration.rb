# frozen_string_literal: true

module Qsql
  module Rails
    HYDRATABLE_TYPES = %i[boolean date datetime decimal enum float integer string text timestamp timestamptz uuid].freeze
    HYDRATABLE_ARRAY_TYPES = %i[boolean integer string text].freeze
    private_constant :HYDRATABLE_TYPES, :HYDRATABLE_ARRAY_TYPES

    # The model's real columns, not Active Record attribute aliases or associations.
    # Keep the projection checked and complete before instantiate runs any find callbacks.
    def self.instantiate(model, row, columns: nil)
      oids = row.class.column_oids if row.is_a?(Row)
      raise ArgumentError, "expected a qsql row from a one or many query" unless oids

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
      schema.each_pair do |name, column|
        source = aliases&.fetch(name, name)&.to_s || name
        oid = oids[source]
        raise ArgumentError, "#{model.name}: row is missing column #{source.inspect} for #{name.inspect}" unless oid
        unless oid == column.oid
          raise ArgumentError, "#{model.name}##{name}: row column #{source.inspect} has PostgreSQL type OID #{oid}; expected #{column.sql_type} (OID #{column.oid})"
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
  end
end
