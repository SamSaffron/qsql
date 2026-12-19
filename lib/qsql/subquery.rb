# frozen_string_literal: true

module Qsql
  # A declaration-time import of one particular read. Keep the original
  # statement for provenance and for checking the standalone bind contract.
  class Subquery
    MAX_BYTES = 1 << 20
    MAX_DEPTH = 32
    attr_reader :name, :statement, :binds, :sql, :depth

    def initialize(name, statement, renames)
      unless Statement === statement && statement.query.arity != :exec
        raise DefinitionError, "expected a qsql read query or variant"
      end
      @name, @statement = name, statement
      label = statement.label # require a named standalone query, even for offline consumers
      @depth = 1 + (statement.query.subqueries_for(statement.parts).map(&:depth).max || 0)
      raise DefinitionError, "subqueries nest more than #{MAX_DEPTH} levels" if @depth > MAX_DEPTH
      source = statement.query.sql_for(statement.parts)
      raise DefinitionError, "subquery exceeds #{MAX_BYTES} bytes" if source.bytesize > MAX_BYTES
      numbered, names = SQL.number_binds(source)
      if (reason = SQL.write_reason(numbered)) || !Check.plannable?(numbered)
        raise DefinitionError, "#{label} must be a single non-locking read (#{reason || 'not plannable'})"
      end
      @binds = bind_map(names, renames).freeze
      @sql = SQL.subquery(source, @binds).freeze
      # A consumer has now captured this exact SQL. No later definition may
      # change what the source means, or create a circular dependency.
      statement.query.seal!(:subquery)
      freeze
    end

    # PostgreSQL can infer a different type for a shared bind based on which
    # expression came first. Don't silently change an imported query's inputs.
    def check_binds!(parent, params, signature)
      @statement.params.each_with_index do |param, i|
        name = @binds.fetch(param.name)
        index = params.index { |p| p.name == name }
        unless index && signature[index] == @statement.param_signature[i]
          actual = index ? params[index].type : "missing"
          parent.fail!("subquery {#{@name}} #{@statement.label} expects :#{param.name} (#{param.type}), " \
                       "but :#{name} is #{actual} here; use matching types or rename the bind")
        end
      end
    end

    private

    def bind_map(names, renames)
      raise DefinitionError, "binds: must be a Hash of source to destination names" unless Hash === renames
      mapping = {}
      renames.each do |from, to|
        source = Statement.parse_identifier(from, Statement::BIND_IDENTIFIER)
        target = Statement.parse_identifier(to, Statement::BIND_IDENTIFIER)
        unless names.include?(source)
          raise DefinitionError, "#{@statement.label} has no bind #{from.inspect}; declared: #{names.inspect}"
        end
        if !target || SQL::RESERVED.include?(target.name)
          raise DefinitionError, "invalid bind name #{to.inspect} for #{source.inspect}"
        end
        raise DefinitionError, "duplicate rename of #{source.inspect}" if mapping.key?(source)
        mapping[source] = target
      end
      names.each { |name| mapping[name] ||= name }
      if mapping.values.uniq.size != names.size
        raise DefinitionError, "bind renames must not merge distinct binds of #{@statement.label}"
      end
      mapping
    end
  end
end
