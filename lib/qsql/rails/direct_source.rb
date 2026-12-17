# frozen_string_literal: true

module Qsql
  module Rails
    # Resolve the Rails pool descriptor for the current role/shard, but never
    # borrow its adapter. The descriptor already has the resolved database.yml
    # and URL settings, including the configuration of a hidden replica.
    class DirectSource
      LIBPQ_OPTIONS = (PG::Connection.conndefaults_hash.keys + [:requiressl]).freeze
      NO_WRITES = [].freeze
      private_constant :LIBPQ_OPTIONS, :NO_WRITES

      def initialize(prepare:, max_prepared:, pooler:, allowed_writes:, pool_size: nil)
        if !pool_size.nil? && !(Integer === pool_size && pool_size.positive?)
          raise ArgumentError, "config.qsql.direct_pool_size must be a positive Integer or nil"
        end
        Rails.check_pg_error_translation!
        @pool_size = pool_size
        @options = { prepare:, max_prepared:, pooler: }.freeze
        @allowed_writes = allowed_writes.map { |label| -String(label) }.to_set.freeze
        @writes_validated = false
        @pools = {}.freeze
        @translators = ObjectSpace::WeakKeyMap.new
        @lock = Mutex.new
      end

      def writes_validated? = @writes_validated

      def disconnect!
        pools = @lock.synchronize do
          old = @pools
          @pools = {}.freeze
          old
        end
        pools.each_value do |roles|
          roles.each_value do |shards|
            shards.each_value { |pool| pool.send(:retire!) }
          end
        end
        nil
      end

      def with(connection_owner: nil, allowed_writes: nil)
        if @pool_size
          scope = write_scope(allowed_writes)
        elsif !allowed_writes.nil?
          raise ArgumentError, "allowed_writes: is only supported by Qsql.direct_source"
        end
        owner = connection_owner || default_owner
        rails_pool = owner.connection_pool
        config, role, shard = rails_pool.db_config, rails_pool.role, rails_pool.shard
        pool = @pools.dig(config, role, shard) || pool_for(config, role, shard)
        pool.with do |db|
          policy = (db.policy ||= DirectPolicy.new(self, @allowed_writes, scoped: !@pool_size.nil?))
          policy.with_owner(owner, rails_pool, scope) { yield db }
        end
      end

      # Zeitwerk unloads the constant, but Rails can still refer to the old class.
      def primary_owner_unloaded(path, owner)
        @unloaded_owner = [owner.object_id, path] if ActiveRecord.application_record_class.equal?(owner)
      end

      def validate_allowed_writes!
        if @allowed_writes.empty?
          @writes_validated = true
          return
        end

        queries = Qsql::LOCK.synchronize do
          Qsql.queries.each_with_object({}) do |query, named|
            name = query.name
            named[name] = query if name
          rescue DefinitionError # The query is not assigned to a constant.
            next
          end
        end
        bad = @allowed_writes.filter_map do |label|
          problem = allowed_write_problem(label, queries)
          "  #{label.inspect}: #{problem}" if problem
        end
        @writes_validated = bad.empty?
        unless @writes_validated
          raise DefinitionError, "Invalid config.qsql.allowed_writes; list exact labels of write queries or variants:\n#{bad.join("\n")}"
        end
        nil
      end

      def translate_pg_error(pool, error, statement, params)
        return Rails.translate_pg_error(nil, error, statement, params) if error.is_a?(PG::ReadOnlySqlTransaction)

        @lock.synchronize do
          # Rails builds an unconnected adapter. Detach the pool after translating
          # so a cached adapter does not keep its own weak key alive.
          adapter = (@translators[pool] ||= pool.new_connection)
          adapter.pool = pool
          Rails.translate_pg_error(adapter, error, statement, params)
        ensure
          adapter.pool = nil if adapter
        end
      end

      def transaction(**)
        lease = @pool_size ? "Qsql.direct_source.with" : "Qsql.with"
        raise Error, "direct qsql pools cannot join Rails transactions; use db.transaction inside #{lease}"
      end

      private

      def write_scope(labels)
        return NO_WRITES if labels.nil? || (Array === labels && labels.empty?)
        Array === labels or raise ArgumentError, "allowed_writes: must be an Array of exact query labels"
        @writes_validated or raise Error, "config.qsql.allowed_writes must pass boot or reload validation before granting sidecar writes"

        if labels.instance_of?(Array) && labels.frozen?
          reusable = labels.all? do |label|
            label.instance_of?(String) && label.frozen? && validate_write_label!(label)
          end
          return labels if reusable
        end

        # Snapshot the caller's labels: later mutation cannot widen a live lease.
        labels.map do |label|
          -validate_write_label!(label)
        end.freeze
      end

      def validate_write_label!(label)
        unless label.instance_of?(String) && @allowed_writes.include?(label)
          raise ArgumentError, "allowed_writes: #{label.inspect} is not in config.qsql.allowed_writes; use an exact validated write label"
        end
        label
      end

      def default_owner
        unloaded = @unloaded_owner
        owner = ActiveRecord.application_record_class
        if unloaded
          if owner&.object_id == unloaded.first
            path = unloaded.last
            owner = Object.const_defined?(path, false) ? Object.const_get(path, false) : nil
            owner = nil if owner&.object_id == unloaded.first
          end
          @unloaded_owner = nil unless ActiveRecord.application_record_class&.object_id == unloaded.first
        end
        owner || (defined?(::ApplicationRecord) && ::ApplicationRecord) || ActiveRecord::Base
      end

      # Publish frozen snapshots so a warm lookup needs neither a lock nor a tuple key.
      def pool_for(config, role, shard)
        @lock.synchronize do
          roles = @pools[config] || {}
          shards = roles[role] || {}
          shards[shard] || build_pool(config).tap do |pool|
            @pools = @pools.merge(config => roles.merge(role => shards.merge(shard => pool).freeze).freeze).freeze
          end
        end
      end

      def allowed_write_problem(label, queries)
        base, parts = label.match(/\A([^\[\]]+)(?:\[([^\[\]]+)\])?\z/)&.captures
        return "bad variant syntax; use Namespace::Query[part,...]" unless base
        query = queries[base]
        unless query
          if defined?(DidYouMean::SpellChecker)
            suggestion = DidYouMean::SpellChecker.new(dictionary: queries.keys).correct(base).first
          end
          return "unknown query label; did you mean #{suggestion.inspect}?" if suggestion
          return "unknown query label; check the query's namespace and that its file is loaded"
        end
        statement = query
        if parts
          begin
            statement = query.variant(*parts.split(",", -1).map { |part| part.strip.to_sym })
          rescue DefinitionError => error
            return "bad variant; #{error.message}"
          end
          return "use the exact variant label #{statement.label.inspect}" unless label == statement.label
        end
        # Match the compiler: named binds must not be mistaken for SQL keywords.
        body, = SQL.number_binds(query.sql_for(statement.parts))
        "not a write query; remove it from the allowlist" unless SQL.write_reason(body)
      rescue DefinitionError => error
        error.message
      end

      def build_pool(config)
        raise ArgumentError, "qsql direct pools require a PostgreSQL database (#{config.name})" unless config.adapter == "postgresql"

        options = config.configuration_hash
        validate_session_options!(options)
        params = options.slice(*LIBPQ_OPTIONS).compact
        params[:dbname] = options[:database] if options[:database]
        params[:user] = options[:username] if options[:username]
        prepare = @options[:prepare] && ActiveModel::Type::Boolean.new.cast(options[:prepared_statements]) != false
        size = config.respond_to?(:max_connections) ? config.max_connections : config.pool
        if @pool_size
          raise ArgumentError, "qsql direct sidecar cannot use Rails pool #{config.name.inspect} with max_connections: 0" if size == 0
          size = size&.positive? ? [size, @pool_size].min : @pool_size
        end
        Pool.new(size:, checkout_timeout: config.checkout_timeout, **@options, prepare:) { connect(config, params, options) }
      end

      def normalize_variable_key(key)
        key.to_s.strip.downcase
      end

      def validate_session_options!(options)
        if (variables = options[:variables])
          Hash === variables or raise ArgumentError, "database variables must be a Hash"
          variables.each do |key, value|
            name = normalize_variable_key(key)
            raise ArgumentError, "database variable name must not be empty (got #{key.inspect})" if name.empty?
            if name == "standard_conforming_strings" && !valid_standard_conforming_strings?(value)
              raise ArgumentError, "qsql requires standard_conforming_strings=on; variables cannot set #{key.inspect} to #{value.inspect}"
            end
            if name == "search_path" && !value.nil? && value != :default && value != ":default"
              validate_search_path!(value)
            end
          end
        end
        explicit_search_path = explicit_search_path_option(options)
        if !explicit_search_path.nil? && explicit_search_path != :default && explicit_search_path != ":default"
          validate_search_path!(explicit_search_path)
        end
      end

      def explicit_search_path_option(options)
        return options[:schema_search_path] if options.key?(:schema_search_path) && !options[:schema_search_path].nil?

        options[:schema_order]
      end

      def valid_standard_conforming_strings?(value)
        return true if value.nil? || value == true
        return false unless String === value || Symbol === value

        normalized = value.to_s.strip.downcase
        normalized == "on" || normalized == "true"
      end

      def validate_search_path!(value)
        case value
        when Array
          value.each do |schema|
            unless (String === schema || Symbol === schema) && !schema.empty?
              raise ArgumentError, "schema_search_path array elements must be non-empty Strings or Symbols (got #{schema.inspect})"
            end
          end
        when Symbol
          raise ArgumentError, "schema_search_path must not be empty" if value.empty?
        when String
          nil
        else
          raise ArgumentError, "schema_search_path must be a String, Symbol, or Array of schema names (got #{value.class})"
        end
      end

      def format_search_path(pg, value)
        case value
        when Array
          value.map { |schema| pg.escape_identifier(schema.to_s) }.join(", ")
        when Symbol
          pg.escape_identifier(value.to_s)
        when String
          value.instance_of?(String) ? value : String.new(value)
        else
          raise ArgumentError, "schema_search_path must be a String, Symbol, or Array of schema names (got #{value.class})"
        end
      end

      # Verify session parameters from both libpq's ParameterStatus and the set_config round trip
      # so search_path is checked on every PostgreSQL version (including PG < 18 where libpq does
      # not report search_path).
      #
      # Behind PgBouncer transaction pooling, session-level set_config('search_path', ..., false)
      # is only preserved across backend assignments when PostgreSQL reports search_path (PG 18+)
      # AND PgBouncer is configured with `track_extra_parameters = search_path`. PgBouncer does
      # not expose `track_extra_parameters` in ParameterStatus, so we fail closed whenever a
      # non-session pooler cannot track search_path (statement mode, or PG < 18 where libpq does
      # not report search_path) and require operators using transaction pooling with schema_search_path
      # to enable `track_extra_parameters = search_path` (or configure search_path on the role/database).
      def verify_session!(pg, expected_search_path, applied)
        scs = pg.parameter_status("standard_conforming_strings")
        applied_scs = applied["standard_conforming_strings"]
        unless scs == "on" && applied_scs == "on"
          actual = scs == "on" ? applied_scs : scs
          raise Error, "qsql requires PostgreSQL standard_conforming_strings=on (got #{actual.inspect})"
        end
        return if expected_search_path.nil?

        effective = applied["search_path"]
        unless effective == expected_search_path
          raise Error, "PostgreSQL search_path #{effective.inspect} does not match configured #{expected_search_path.inspect}"
        end
        reported = pg.parameter_status("search_path")
        if reported && reported != expected_search_path
          raise Error, "PostgreSQL search_path #{reported.inspect} does not match configured #{expected_search_path.inspect}"
        end
        if non_session_pooler?(pg)
          pool_mode = pg.parameter_status("pgbouncer.pool_mode")
          if pool_mode == "statement" || reported.nil?
            raise Error, "configuring search_path over PgBouncer #{pool_mode || "transaction"} pooling requires PostgreSQL 18+ " \
                         "(ParameterStatus reporting for search_path) and PgBouncer track_extra_parameters = search_path " \
                         "(or configuring search_path on the PostgreSQL role/database)"
          end
        end
      end

      def non_session_pooler?(pg)
        return false if @options[:pooler] == :direct
        return false unless @options[:pooler] == :pgbouncer || pg.parameter_status("pgbouncer.version")

        pg.parameter_status("pgbouncer.pool_mode") != "session"
      end

      def connect(config, params, options)
        validate_session_options!(options)
        pg = config.adapter_class.new_client(params)
        pg.set_client_encoding(options[:encoding]) if options[:encoding]
        # Apply explicit Rails session settings. Do not set a server-side
        # read-only default here: PgBouncer may share the backend with writers.
        # Apply caller variables before security-relevant settings so variables
        # cannot weaken standard_conforming_strings or override schema_search_path.
        settings = {
          "client_min_messages" => options[:min_messages] || "warning",
          "intervalstyle" => "iso_8601",
          "timezone" => ("UTC" if ActiveRecord.default_timezone == :utc),
        }
        if (variables = options[:variables])
          variables.each do |key, value|
            settings[normalize_variable_key(key)] = value
          end
        end
        settings["standard_conforming_strings"] = "on"
        explicit_search_path = explicit_search_path_option(options)
        settings["search_path"] = explicit_search_path unless explicit_search_path.nil?
        expected_search_path = nil
        if (search_path = settings["search_path"]) && search_path != :default && search_path != ":default"
          expected_search_path = format_search_path(pg, search_path)
          settings["search_path"] = expected_search_path
        end
        resets = []
        keys = []
        values = []
        settings.each do |key, value|
          if value == :default || value == ":default"
            resets << "RESET #{pg.escape_identifier(key)}"
          elsif !value.nil?
            keys << key
            values << value.to_s
          end
        end
        pg.exec(resets.join("; ")).clear unless resets.empty?
        applied = {}
        unless keys.empty?
          result = pg.exec_params(
            "SELECT k, set_config(k, v, false) FROM unnest($1::text[], $2::text[]) AS s(k, v)",
            [Types::ANY_ARRAY.encode(keys), Types::ANY_ARRAY.encode(values)]
          )
          begin
            result.type_map = DB::STRINGS
            applied = result.values.to_h
          ensure
            result.clear
          end
        end
        verify_session!(pg, expected_search_path, applied)
        pg
      rescue Exception
        pg&.finish
        raise
      end
    end

    # allowed_writes classifies SQL syntax only: volatile functions such as SELECT set_config(...)
    # can still mutate session state or perform side effects. Enforce authorization with PostgreSQL
    # roles/grants; Qsql::Pool retires connections whose reported session parameters drift.
    class DirectPolicy
      attr_reader :rails_pool

      def initialize(source, allowed_writes, scoped:)
        @source, @allowed_writes, @scoped = source, allowed_writes, scoped
      end

      def check_transaction! = nil # Direct leases own their transactions.
      def scoped_writes? = @scoped

      def with_owner(owner, rails_pool, scope)
        previous_owner, previous_pool, previous_scope = @owner, @rails_pool, @scope
        @owner, @rails_pool, @scope = owner, rails_pool, scope
        yield
      ensure
        @owner, @rails_pool, @scope = previous_owner, previous_pool, previous_scope
      end

      def check_write_allowed!(statement)
        label = statement.label
        writing = ActiveRecord.writing_role
        if !@allowed_writes.include?(label)
          problem = "is not in config.qsql.allowed_writes; add #{label.inspect} to allow it on direct pools"
        elsif !@source.writes_validated?
          problem = "cannot run before config.qsql.allowed_writes passes boot or reload validation"
        elsif !@owner
          lease = @scoped ? "Qsql.direct_source.with" : "Qsql.with"
          problem = "has no active direct lease; call it inside #{lease}"
        elsif @scoped && !@scope.include?(label)
          problem = "is not permitted by this sidecar lease; pass allowed_writes: [#{label.inspect}] to Qsql.direct_source.with"
        elsif (role = @rails_pool.role) != writing
          problem = "selected pool's role is #{role.inspect}; acquire a lease in ActiveRecord.writing_role (#{writing.inspect})"
        elsif @rails_pool.db_config.replica?
          problem = "selected pool (#{@rails_pool.db_config.name.inspect}) is configured with replica: true; use the primary database's writing pool"
        elsif (role = @owner.current_role) != writing
          problem = "connection owner's current role is #{role.inspect}, but the lease is for #{writing.inspect}; use it only inside the writing role"
        elsif (shard = @owner.current_shard) != @rails_pool.shard
          problem = "connection owner's current shard is #{shard.inspect}, but the lease is for #{@rails_pool.shard.inspect}; acquire a new lease inside the shard switch"
        elsif @owner.current_preventing_writes
          problem = "connection owner's Rails write guard is active; move the write outside while_preventing_writes or prevent_writes: true"
        elsif @rails_pool.connection_descriptor.current_preventing_writes
          problem = "selected pool's Rails write guard is active; move the write outside while_preventing_writes or prevent_writes: true"
        else
          return
        end
        raise ActiveRecord::ReadOnlyError, "#{label}: write query (#{statement.write_reason}) #{problem}"
      end

      def check_write!(statement) = check_write_allowed!(statement)

      def translate_pg_error(error, statement = nil, params = nil)
        return error unless @rails_pool

        @source.translate_pg_error(@rails_pool, error, statement, params)
      end
    end
    private_constant :DirectPolicy
  end
end
