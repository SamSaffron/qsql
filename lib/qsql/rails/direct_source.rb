# frozen_string_literal: true

module Qsql
  module Rails
    # Resolve the Rails pool descriptor for the current role/shard, but never
    # borrow its adapter. The descriptor already has the resolved database.yml
    # and URL settings, including the configuration of a hidden replica.
    class DirectSource
      LIBPQ_OPTIONS = (PG::Connection.conndefaults_hash.keys + [:requiressl]).freeze
      private_constant :LIBPQ_OPTIONS

      def initialize(prepare:, max_prepared:, pooler:)
        @options = { prepare:, max_prepared:, pooler: }.freeze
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
          db.policy ||= READ_ONLY
          yield db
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
        Pool.new(size:, checkout_timeout: config.checkout_timeout, **@options, prepare:) { connect(params, options) }
      end

      def connect(params, options)
        pg = PG.connect(**params)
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

    class ReadOnlyPolicy
      def check_write!(statement)
        raise ActiveRecord::ReadOnlyError, "#{statement.label}: qsql direct pools are read-only by default"
      end

      def translate_error(error)
        return error unless error.is_a?(PG::ReadOnlySqlTransaction)
        ActiveRecord::ReadOnlyError.new(error.message)
      end
    end
    READ_ONLY = ReadOnlyPolicy.new.freeze
    private_constant :ReadOnlyPolicy, :READ_ONLY
  end
end
