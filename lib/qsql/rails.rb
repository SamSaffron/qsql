# frozen_string_literal: true

require "qsql"
require "rails"
require "active_support/notifications"

module Qsql
  module Rails
    class Source
      def initialize(prepare: true, max_prepared: DB::MAX_PREPARED)
        @options = { prepare:, max_prepared: }.freeze
      end

      def with
        adapter = ActiveRecord::Base.lease_connection
        # This is Rails' public accessor: it materializes lazy transactions and marks the
        # connection dirty, so Rails cannot retry by silently replacing the session.
        raw = adapter.raw_connection
        db = Qsql.connect(raw, **@options)
        pid = raw.backend_pid
        previous_pid = raw.instance_variable_get(:@qsql_rails_backend_pid)
        if pid != previous_pid
          # Rails can reconnect by calling PG#reset on the same Ruby object. A new
          # backend has none of the old session's prepared statements.
          if previous_pid
            db.clear_statement_cache!
          else
            db.policy = Policy.new(adapter)
          end
          raw.instance_variable_set(:@qsql_rails_backend_pid, pid)
        end
        yield db
      end
    end

    class Policy
      def initialize(adapter) = @adapter = adapter

      def check_write!(statement)
        if @adapter.preventing_writes?
          raise ActiveRecord::ReadOnlyError, "#{statement.label}: write query (#{statement.write_reason}) attempted while in readonly mode"
        end
        if @adapter.pool.dirties_query_cache
          ActiveRecord::Base.clear_query_caches_for_current_thread
        end
      end

      def translate_error(error)
        return error unless error.is_a?(PG::ReadOnlySqlTransaction)
        ActiveRecord::ReadOnlyError.new(error.message)
      end
    end

    def self.query_files(app)
      root = app.root.to_s
      Dir.glob(Array(app.config.qsql.query_globs), base: root)
        .map { |file| File.expand_path(file, root) }.uniq.sort.select { |file| File.file?(file) }
    end

    def self.load_queries(app)
      loader = app.autoloaders.main
      reloadable = query_files(app).select do |file|
        if loader.cpath_expected_at(file)
          loader.load_file(file)
          true
        else
          require file
          false
        end
      end
      paths = reloadable.to_h { |file| [file, true] }
      Qsql.queries.each_with_object({}.compare_by_identity) do |query, tracked|
        tracked[query] = true if paths[File.expand_path(query.location.sub(/:\d+\z/, ""))]
      end
    end

    def self.compile_queries(app)
      return if app.config.qsql.skip_boot || ENV["QSQL_SKIP_BOOT"] == "1" || Qsql.queries.empty?

      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) { Qsql.boot! }
    end

    def self.install_notifications
      notifications = ActiveSupport::Notifications
      Qsql.subscribe do |event|
        next unless notifications.notifier.listening?("sql.qsql")

        payload = { label: event.label, name: event.label, sql: event.sql, prepared: event.prepared,
                    rows: event.rows, duration: event.duration, connection: event.connection }
        payload[:error] = event.error if event.error
        finish = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        notification = notifications::Event.new("sql.qsql", finish - event.duration, finish,
                                                notifications.instrumenter.id, payload)
        notifications.publish_event(notification)
      end
    end

    class Railtie < ::Rails::Railtie
      config.qsql = ActiveSupport::OrderedOptions.new
      config.qsql.query_globs = ["app/queries/**/*.rb"]
      config.qsql.skip_boot = false
      config.qsql.prepare = true
      config.qsql.max_prepared = DB::MAX_PREPARED
      config.qsql.notifications = true

      initializer "qsql.source" do |app|
        settings = app.config.qsql
        Qsql.source = Source.new(prepare: settings.prepare, max_prepared: settings.max_prepared)
        Qsql::Rails.install_notifications if settings.notifications
      end

      config.after_initialize do |app|
        managed = Qsql::Rails.load_queries(app)
        Qsql::Rails.compile_queries(app)
        if app.config.reloading_enabled?
          # Drop definitions Zeitwerk will unload, including queries deleted by an edit.
          app.reloader.before_class_unload do
            Qsql::LOCK.synchronize { Qsql.queries.delete_if { |query| managed.key?(query) } }
          end
          app.reloader.to_prepare do
            managed = Qsql::Rails.load_queries(app)
            Qsql::Rails.compile_queries(app)
          end
        end
      end

      rake_tasks do |app|
        namespace :qsql do
          desc "Check qsql queries against the Rails database without initializing the app"
          task :check do
            require_relative "rails/standalone_check"
            status = Qsql::Rails::StandaloneCheck.run(app)
            exit(status) unless status.zero?
          end

          namespace :check do
            desc "Check qsql queries and print JSON without initializing the app"
            task :json do
              require_relative "rails/standalone_check"
              status = Qsql::Rails::StandaloneCheck.run(app, json: true)
              exit(status) unless status.zero?
            end
          end
        end
      end
    end
  end
end
