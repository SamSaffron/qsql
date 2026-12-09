# frozen_string_literal: true

module Qsql
  module Rails
    # Resolve the Rails pool descriptor for the current role/shard, but never
    # borrow its adapter. The descriptor already has the resolved database.yml
    # and URL settings, including the configuration of a hidden replica.
    class DirectSource
      LIBPQ_OPTIONS = (PG::Connection.conndefaults_hash.keys + [:requiressl]).freeze
      private_constant :LIBPQ_OPTIONS

      def initialize(prepare:, max_prepared:, pooler:, allowed_writes:)
        @options = { prepare:, max_prepared:, pooler: }.freeze
        @allowed_writes = allowed_writes.map { |label| -String(label) }.to_set.freeze
        @pools = {}
        @lock = Mutex.new
      end

      def with(connection_owner: nil)
        owner = connection_owner || ActiveRecord.application_record_class || "ApplicationRecord".safe_constantize || ActiveRecord::Base
        rails_pool = owner.connection_pool
        pool = @lock.synchronize do
          key = [rails_pool.db_config, rails_pool.role, rails_pool.shard]
          @pools[key] ||= build_pool(rails_pool.db_config)
        end
        pool.with do |db|
          policy = (db.policy ||= DirectPolicy.new(@allowed_writes))
          policy.with_owner(owner, rails_pool) { yield db }
        end
      end

      def transaction(**)
        raise Error, "direct qsql pools cannot join Rails transactions; use db.transaction inside Qsql.with"
      end

      private

      def build_pool(config)
        raise ArgumentError, "qsql direct pools require a PostgreSQL database (#{config.name})" unless config.adapter == "postgresql"

        options = config.configuration_hash
        params = options.slice(*LIBPQ_OPTIONS).compact
        params[:dbname] = options[:database] if options[:database]
        params[:user] = options[:username] if options[:username]
        prepare = @options[:prepare] && ActiveModel::Type::Boolean.new.cast(options[:prepared_statements]) != false
        size = config.respond_to?(:max_connections) ? config.max_connections : config.pool
        Pool.new(size:, checkout_timeout: config.checkout_timeout, **@options, prepare:) { connect(config, params, options) }
      end

      def connect(config, params, options)
        pg = config.adapter_class.new_client(params)
        pg.set_client_encoding(options[:encoding]) if options[:encoding]
        # Apply explicit Rails session settings. Do not set a server-side
        # read-only default here: PgBouncer may share the backend with writers.
        settings = {
          "client_min_messages" => options[:min_messages] || "warning",
          "standard_conforming_strings" => "on",
          "intervalstyle" => "iso_8601",
          "timezone" => ("UTC" if ActiveRecord.default_timezone == :utc),
          "search_path" => options[:schema_search_path] || options[:schema_order],
        }.merge((options[:variables] || {}).stringify_keys.transform_keys(&:downcase))
        settings.each do |key, value|
          if value == :default || value == ":default"
            pg.exec("RESET #{pg.escape_identifier(key)}").clear
          elsif !value.nil?
            pg.exec_params("SELECT set_config($1, $2, false)", [key, value.to_s]).clear
          end
        end
        pg
      rescue Exception
        pg&.finish
        raise
      end
    end

    class DirectPolicy
      def initialize(allowed_writes) = @allowed_writes = allowed_writes

      def with_owner(owner, rails_pool)
        previous_owner, previous_pool = @owner, @rails_pool
        @owner, @rails_pool = owner, rails_pool
        yield
      ensure
        @owner, @rails_pool = previous_owner, previous_pool
      end

      def check_write_allowed!(statement)
        if @allowed_writes.include?(statement.label) && @owner && !@rails_pool.db_config.replica? &&
            @rails_pool.role == ActiveRecord.writing_role && @owner.current_role == ActiveRecord.writing_role &&
            @owner.current_shard == @rails_pool.shard && !@owner.current_preventing_writes &&
            !@rails_pool.connection_descriptor.current_preventing_writes
          return
        end
        raise ActiveRecord::ReadOnlyError, "#{statement.label}: write query (#{statement.write_reason}) is not allowed on this direct qsql lease"
      end
      alias_method :check_write!, :check_write_allowed!

      def translate_error(error) = error

      def translate_pg_error(error, statement = nil, params = nil)
        return Rails.translate_pg_error(nil, error) if error.is_a?(PG::ReadOnlySqlTransaction)

        # Rails' translator needs a config and pool descriptor, not a connection.
        # Instantiate an unconnected adapter lazily rather than copying the SQLSTATE table.
        Rails.translate_pg_error(@rails_pool.new_connection, error, statement, params)
      end
    end
    private_constant :DirectPolicy
  end
end
