# frozen_string_literal: true

require "qsql/cli"
require "active_record"

module Qsql
  module Rails
    module StandaloneCheck
      # Use Active Record only to resolve the connection and apply Rails' PostgreSQL settings
      # (including schema_search_path and variables). Do not load the app or change its pool.
      class Connection < ActiveRecord::Base
        self.abstract_class = true
      end

      def self.run(app, json: false, out: $stdout, err: $stderr)
        options = CLI.check_options(json:)
        if options[:lint]
          files = Qsql::Rails.query_files(app)
          return 1 if CLI.lint_failed?(files, json:, out:, static_sql: options[:static_sql])
        end
        db = connect(app, err) or return 1
        inputs = CLI.load_files(files || Qsql::Rails.query_files(app))
        CLI.check(db, inputs, options, out)
      rescue OptionParser::ParseError => e
        err.puts "qsql: #{e.message}"
        2
      ensure
        Connection.remove_connection
      end

      def self.connect(app, err)
        env = ::Rails.env.to_s
        configs = ActiveRecord::DatabaseConfigurations.new(app.config.database_configuration)
        config = configs.find_db_config(env)
        unless config&.adapter == "postgresql"
          err.puts "qsql: configure a PostgreSQL database for Rails environment #{env}"
          return
        end

        options = config.configuration_hash
        # Some apps (including Discourse) expose the Unix socket separately from the host.
        # libpq takes a Unix socket directory as host; do not override an explicit host/URL.
        config = options.merge(host: options[:socket]) if options[:host].blank? && options[:socket].present?
        pool = Connection.establish_connection(config)
        Qsql.connect(pool.lease_connection.raw_connection)
      rescue StandardError => e
        # Config parsing/connection errors can include URLs or credentials. Never echo them.
        err.puts "qsql: could not connect using the Rails database configuration (#{e.class}); check config/database.yml and DATABASE_URL"
        nil
      end
      private_class_method :connect
    end
  end
end
