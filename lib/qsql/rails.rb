# frozen_string_literal: true

require "qsql"
require "rails"
require "active_support/notifications"
require_relative "rails/hydration"

module Qsql
  module Rails
    # Rails 8.1 sends DISCARD ALL itself in PostgreSQLAdapter#reset!, even with its
    # prepared_statements disabled. clear_cache! alone does not reset the frontend.
    module LifecycleHook
      def reset!
        raw = @raw_connection
        db = raw&.instance_variable_get(:@q_db)
        value = super
        db.session_reset! if db && raw.equal?(@raw_connection)
        value
      rescue Exception
        db&.retire!
        raise
      end

      def rollback_db_transaction
        # A finished libpq connection has already rolled back. Rails' retry check
        # otherwise asks the closed object for transaction_status and masks the root error.
        super unless @raw_connection&.finished?
      end
    end
    private_constant :LifecycleHook

    class Source
      def initialize(prepare: true, max_prepared: DB::MAX_PREPARED, pooler: :auto)
        @options = { prepare:, max_prepared:, pooler: }.freeze
      end

      # Let Rails manage transaction nesting and callback promotion. The existing
      # source will materialize that transaction on the same owner's lease.
      def transaction(connection_owner: ActiveRecord::Base, requires_new: false, isolation: nil)
        connection_owner.with_connection(prevent_permanent_checkout: true) do
          connection_owner.transaction(requires_new:, isolation:) do |transaction|
            with(connection_owner:) { |db| yield db, transaction }
          end
        end
      end

      def with(connection_owner: ActiveRecord::Base)
        adapter = connection_owner.lease_connection
        # raw_connection releases the adapter lock before returning the PG connection.
        # Keep Rails and qsql from interleaving on a shared (e.g. fixture-pinned) lease.
        adapter.lock.synchronize do
          # A fatal qsql operation can finish the raw connection outside Rails' execution path.
          # Replace it only on future work, and never restore a transaction on a different session.
          if adapter.instance_variable_get(:@raw_connection)&.finished?
            raise PG::ConnectionBad, "qsql connection was lost; leave the Rails transaction before retrying" if adapter.transaction_open?
            adapter.reconnect!
          end
          # Materializes lazy transactions and marks the connection dirty; Rails must not retry
          # by silently replacing the session after qsql has run anything on it.
          raw = adapter.raw_connection
          db = Qsql.connect(raw, **@options)
          db.sync_session!
          # Once per adapter class, not per connection: singleton classes would make every
          # pooled adapter its own class and defeat method caches on Active Record's hot path.
          adapter.class.prepend(LifecycleHook) unless adapter.is_a?(LifecycleHook)
          db.policy ||= Policy.new(adapter)
          yield db
        end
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

    # Attribute auxiliary reads to a separate channel without changing other requests.
    def self.with_notification_name(name)
      previous = Thread.current[:qsql_notification_name]
      Thread.current[:qsql_notification_name] = name
      yield
    ensure
      Thread.current[:qsql_notification_name] = previous
    end

    def self.install_notifications
      notifications = ActiveSupport::Notifications
      Qsql.subscribe do |event|
        name = Thread.current[:qsql_notification_name] || "sql.qsql"
        next unless notifications.notifier.listening?(name)

        payload = { label: event.label, name: event.label, sql: event.sql, prepared: event.prepared,
                    rows: event.rows, duration: event.duration, connection: event.connection }
        payload[:error] = event.error if event.error
        finish = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        notification = notifications::Event.new(name, finish - event.duration, finish,
                                                notifications.instrumenter.id, payload)
        notifications.publish_event(notification)
      end
    end

    class Railtie < ::Rails::Railtie
      config.qsql = ActiveSupport::OrderedOptions.new
      config.qsql.query_globs = ["app/queries/**/*.rb"]
      config.qsql.skip_boot = false
      config.qsql.prepare = true
      config.qsql.pooler = :auto
      config.qsql.max_prepared = DB::MAX_PREPARED
      config.qsql.notifications = true
      config.qsql.diagnostics = !::Rails.env.production?

      initializer "qsql.source" do |app|
        settings = app.config.qsql
        Qsql.diagnostics = settings.diagnostics
        Qsql.source = Source.new(prepare: settings.prepare, max_prepared: settings.max_prepared, pooler: settings.pooler)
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
