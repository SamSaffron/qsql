# frozen_string_literal: true

module Qsql
  # A single call under construction. The selected Statement still owns compilation
  # and execution. Only declaration metadata, never bind values, is shared.
  class Invocation
    Part = Data.define(:bit, :conflicts, :markers, :keys, :exclusive_key)
    Selection = Data.define(:statement, :names)
    private_constant :Part, :Selection

    class Inputs
      attr_reader :base, :parts, :shared

      def initialize(template, optionals)
        @base = SQL.number_binds(template).last.freeze
        names = optionals.transform_values do |patches|
          patches.values.flat_map { |sql| SQL.number_binds(sql).last }.uniq.freeze
        end
        # Only binds declared by multiple sources need provenance on each call.
        @shared = (@base + names.values.flatten(1)).tally.select { |_, count| count > 1 }.freeze

        # One bit per declared part: repeats are idempotent and order doesn't
        # affect the cache key. A marker can have several competing owners.
        owners = Hash.new(0)
        optionals.each_value.with_index do |patches, i|
          patches.each_key { |marker| owners[marker] |= 1 << i }
        end
        @parts = optionals.each_with_index.to_h do |(part, patches), i|
          bit = 1 << i
          markers = patches.keys.freeze
          conflicts = markers.reduce(0) { |mask, marker| mask | owners[marker] } & ~bit
          keys = names.fetch(part)
          exclusive_key = keys.size == 1 && !@shared.key?(keys.first) ? keys.first : nil
          [part, Part.new(bit, conflicts, markers, keys, exclusive_key)]
        end.freeze
        @selections = {}.freeze
      end

      # Cache only combinations actually used. A warm call needs no part array or sort.
      def resolve(query, mask)
        @selections[mask] || LOCK.synchronize do
          @selections[mask] || begin
            parts = @parts.filter_map { |part, info| part if mask.anybits?(info.bit) }.sort
            statement = query.variant(*parts)
            # A marker can join tokens (e.g. :id/*suffix*/). Check the actual
            # bind set even when resolving without a connection.
            names = statement.params&.map(&:name) || SQL.number_binds(query.sql_for(parts)).last
            declared = parts.reduce(@base) { |keys, part| keys | @parts.fetch(part).keys }
            unless names.sort == declared.sort
              statement.fail!("optional markers must not split bind tokens in .build; use .variant instead")
            end
            entry = Selection.new(statement, names.freeze)
            @selections = @selections.merge(mask => entry).freeze
            entry
          end
        end
      end
    end

    def initialize(query, inputs, binds)
      @query, @inputs, @binds = query, inputs, binds
      check_keys!(binds, inputs.base, "base query") unless binds.empty?
      @mask = 0
    end

    def use(part, **binds)
      raise Error, "#{@query.name}: invocation already resolved; build a new one" if @statement
      unless part.instance_of?(Symbol) && (info = @inputs.parts[part])
        raise DefinitionError, "#{@query.name}: unknown optional part #{part.inspect}; declared: #{@inputs.parts.keys.inspect}"
      end
      if @mask.anybits?(info.conflicts)
        conflicts = @mask & info.conflicts
        selected, other = @inputs.parts.find { |_, p| conflicts.anybits?(p.bit) }
        marker = (other.markers & info.markers).first
        raise DefinitionError, "#{@query.name}: optional parts :#{selected} and :#{part} both replace /*#{marker}*/; select only one"
      end

      unless binds.empty?
        # A single bind unique to this part can't conflict on first use.
        if (key = info.exclusive_key) && binds.size == 1 && binds.key?(key) && @mask.nobits?(info.bit)
          @binds[key] = binds[key]
        else
          merge_binds!(part, info, binds)
        end
      end
      @mask |= info.bit
      self
    end

    def resolve
      @resolved ||= [@statement || seal!, @binds].freeze
    end

    def call(db)
      (@statement || seal!).call(db, **@binds)
    end

    private

    def merge_binds!(part, info, binds)
      # Validate the entire addition before changing the selection or binds.
      check_keys!(binds, info.keys, part)
      binds.each do |key, value|
        next unless @binds.key?(key) && !@binds[key].equal?(value)
        source = @inputs.shared.key?(key) ? @sources&.[](key) : part
        raise ArgumentError, "#{@query.name}: conflicting bind :#{key} from #{source ? source.inspect : 'base query'} and #{part.inspect}"
      end
      binds.each do |key, value|
        next if @binds.key?(key)
        (@sources ||= {})[key] = part if @inputs.shared.key?(key)
        @binds[key] = value
      end
    end

    def seal!
      entry = @inputs.resolve(@query, @mask)
      unless @binds.size == entry.names.size
        missing = entry.names - @binds.keys
        raise ArgumentError, "#{entry.statement.label} missing #{missing.size == 1 ? 'bind' : 'binds'} #{missing.map(&:inspect).join(', ')}"
      end
      @binds.freeze
      @statement = entry.statement
    end

    def check_keys!(binds, allowed, source)
      binds.each_key do |key|
        next if key.instance_of?(Symbol) && allowed.include?(key)
        raise ArgumentError, "#{@query.name}: unknown bind #{key.inspect} for #{source.is_a?(Symbol) ? source.inspect : source}"
      end
    end
  end
end
