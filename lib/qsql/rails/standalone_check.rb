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
        files = Qsql::Rails.query_files(app)
        scanned_files = Qsql::Rails.scan_files(app)
        overlap = overlapping_files(files, scanned_files)
        unless overlap.empty?
          errors = overlap.map do |path|
            Check::Result.new("qsql:check", path.delete_prefix("#{Dir.pwd}/"), :fail,
                              "file matches both config.qsql.query_globs and config.qsql.scan_globs; list it in only one")
          end
          out.puts json ? Check.json(errors) : Check.text(errors)
          return 1
        end
        if options[:lint] && !files.empty?
          return 1 if CLI.lint_failed?(files, json:, out:, static_sql: options[:static_sql])
        end
        scanned = scanned_files.empty? ? nil : CLI.scan_files(scanned_files)
        return CLI.check(nil, scanned, options, out) if files.empty? && scanned&.all_failed?

        db = connect(app, err) or return 1
        loaded = files.empty? ? CLI::Inputs.new(Set.new, []) : CLI.load_files(files)
        inputs = combine_inputs(loaded, scanned)
        CLI.check(db, inputs, options, out)
      rescue OptionParser::ParseError => e
        err.puts "qsql: #{e.message}"
        2
      ensure
        Connection.remove_connection
      end

      def self.overlapping_files(files, scanned_files)
        return [] if files.empty? || scanned_files.empty?
        loaded_real = files.to_set { |file| File.realpath(file) }
        scanned_files.select { |file| loaded_real.include?(File.realpath(file)) }
      end
      private_class_method :overlapping_files

      def self.combine_inputs(loaded, scanned)
        return loaded unless scanned
        return scanned if loaded.files.empty? && loaded.errors.empty?

        errors = loaded.errors + scanned.errors
        loaded_by_name = {}
        loaded.queries.each do |query|
          name = (query.name rescue nil)
          loaded_by_name[name] = query if name
        end
        scanned_queries = scanned.queries.reject do |query|
          if (previous = loaded_by_name[query.name])
            errors << Check::Result.new("scan", query.location, :fail,
                                        "duplicate query #{query.name} (previously declared at #{previous.location})")
            true
          end
        end
        error_kind =
          if !loaded.errors.empty? && (!scanned.errors.empty? || errors.size > loaded.errors.size)
            "load/scan"
          elsif !scanned.errors.empty? || errors.size > loaded.errors.size
            "scan"
          else
            "load"
          end
        CLI::Inputs.new(loaded.files, errors, scanned: loaded.queries + scanned_queries, error_kind:)
      end
      private_class_method :combine_inputs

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
