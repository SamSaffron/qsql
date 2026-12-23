# frozen_string_literal: true

require "qsql"
require "rails"
require "active_support/notifications"
require_relative "rails/hydration"

module Qsql
  module Rails
    autoload :DirectSource, "qsql/rails/direct_source"
    BOOLEAN_TYPE = ActiveModel::Type::Boolean.new.freeze
    private_constant :BOOLEAN_TYPE

    def self.prepared_statements_configured?(options)
      return false if ActiveRecord.respond_to?(:disable_prepared_statements) && ActiveRecord.disable_prepared_statements
      return false unless options
      BOOLEAN_TYPE.cast(options[:prepared_statements]) != false
    end
    # Rails commits without asking whether PostgreSQL still has a transaction to commit, though a rescued
    # error or a reset can have lost the work. Refuse that for a transaction qsql took part in. Mark
    # Rails' transaction object, not the connection: Rails can forget a transaction without ending it.
    module CheckedCommit
      def self.install
        connection_adapters = ActiveRecord::ConnectionAdapters
        [connection_adapters::RealTransaction, connection_adapters::SavepointTransaction,
          connection_adapters::RestartParentTransaction].each { |type| type.prepend(self) unless type < self }
      end

      attr_accessor :qsql_enlisted

      # before_commit callbacks can write (belongs_to touch: true does). Without a transaction, that commits.
      def before_commit_records
        connection.qsql_check_transaction_status! if qsql_enlisted
        super
      end

      # Those callbacks can lose the work, too. Rails can commit a nested transaction without SQL
      # (RestartParentTransaction), so check at the logical commit, before Rails moves callbacks.
      def commit
        connection.qsql_check_transaction_status! if qsql_enlisted
        super
      end
    end
    private_constant :CheckedCommit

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

      # Rails calls this as the connection leaves its pool.
      def clean!
        @qsql_session_checked = false
        super
      end

      # Check the session's settings once per checkout, not in every block. Apps that keep a connection
      # for a whole request, and wrap each call in a block, would pay for it on every query.
      def qsql_sync_session!(db)
        return db.sync_pooled_session! if @qsql_session_checked
        db.sync_session!
        @qsql_session_checked = true
      end

      # raw_connection must keep transactions eager while a caller can issue SQL
      # directly (including Rails transactions opened *inside* the qsql block).
      # Only undo our own disable, not a subsequent intentional raw checkout.
      def disable_lazy_transactions!
        @qsql_restore_lazy = false
        super
      end

      def qsql_with_raw_connection
        enclosing_owner = @qsql_lease_owner
        if @raw_connection&.finished?
          raise PG::ConnectionBad, "qsql connection was lost; leave the Rails transaction before retrying" if transaction_open?
          reconnect!
        end

        restore = transaction_manager.lazy_transactions_enabled?
        outer = @qsql_restore_lazy
        raw = raw_connection
        @qsql_restore_lazy = restore || outer
        @qsql_lease_owner = ActiveSupport::IsolatedExecutionState.context
        # Idle although Rails has a transaction open: it was ended early, so there is none to take part in.
        qsql_enlist_transactions unless raw.transaction_status == PG::PQTRANS_IDLE
        yield raw
      ensure
        @qsql_lease_owner = enclosing_owner
        if restore && @qsql_restore_lazy
          @qsql_restore_lazy = false
          enable_lazy_transactions!
        end
        disconnect! if @raw_connection&.finished? && !transaction_open?
      end

      # MRI 3.4+ can forward this call without materializing its arguments.
      # Keep keyword forwarding on older/other VMs (MRI 3.3 allocates more
      # with anonymous forwarding).
      if RUBY_ENGINE == "ruby" && RUBY_VERSION >= "3.4"
        def within_new_transaction(...)
          return super(...) unless qsql_lease_open?

          super do |transaction|
            qsql_enlist_new_transaction
            yield transaction
          end
        end
      else
        def within_new_transaction(**options)
          return super unless qsql_lease_open?

          super(**options) do |transaction|
            qsql_enlist_new_transaction
            yield transaction
          end
        end
      end

      def qsql_in_pipeline?
        db = @raw_connection&.instance_variable_get(:@q_db)
        !!db&.pipeline?
      end

      def qsql_transaction
        yield
      rescue Exception => error
        raise
      ensure
        qsql_check_transaction_status! unless error
      end

      # Rails takes a transaction off its stack before committing it. Any still there are being committed
      # early, as strong_migrations does. Check them now; at Rails' own commit they would look lost.
      def commit_db_transaction
        early = qsql_open_transactions
        qsql_check_transaction_status! if early.any?(&:qsql_enlisted)
        super
        early.each { |transaction| transaction.qsql_enlisted = false }
      end

      # Keep the dead-frontend branches below Rails' QueryCache wrappers,
      # which invalidate cached reads before delegating to these exec_* methods.
      def exec_rollback_db_transaction
        # libpq already rolled back. Forget the dead frontend so ordinary
        # Active Record work on the returned lease also gets a fresh one.
        @raw_connection&.finished? ? disconnect! : super
      end

      # A requires_new inside an untouched transaction may restart its parent
      # instead of rolling back a savepoint. Neither is possible (or needed)
      # on a finished frontend. Leave the outer transaction on the dead lease.
      def exec_restart_db_transaction
        super unless @raw_connection&.finished?
      end

      def exec_rollback_to_savepoint(...)
        super unless @raw_connection&.finished?
      end

      def qsql_check_transaction_status!
        unless @raw_connection && !@raw_connection.finished? && @raw_connection.transaction_status == PG::PQTRANS_INTRANS
          raise TransactionRolledBack, "PostgreSQL transaction is no longer active; rescue database errors outside the failed Rails transaction"
        end
      end

      # Is this thread in a Qsql.with block with this connection? Threads can share a pinned one.
      def qsql_lease_open? = @qsql_lease_owner&.equal?(ActiveSupport::IsolatedExecutionState.context)

      private

      def qsql_enlist_new_transaction
        # Rails cannot see raw reads/writes made on the already-yielded db. BEGIN now: a reset in the
        # block makes Rails lazy again. Never restart this parent in place of a savepoint and lose its writes.
        materialize_transactions
        dirty_current_transaction
        qsql_enlist_transactions
      end

      # Losing the connection in a nested transaction loses the ones around it, too.
      def qsql_enlist_transactions
        qsql_open_transactions.each { |transaction| transaction.qsql_enlisted = true }
      end

      def qsql_open_transactions = transaction_manager.instance_variable_get(:@stack)
    end
    private_constant :LifecycleHook

    class Source
      def initialize(prepare: true, max_prepared: DB::MAX_PREPARED, pooler: :auto)
        Rails.check_pg_error_translation!
        @pg_adapter = ActiveRecord::ConnectionAdapters.resolve("postgresql")
        LOCK.synchronize do
          CheckedCommit.install
          @pg_adapter.prepend(LifecycleHook) unless @pg_adapter < LifecycleHook
        end
        @prepare, @max_prepared, @pooler = prepare, max_prepared, pooler
      end

      # Let Rails manage transaction nesting and callback promotion. The existing
      # source will materialize that transaction on the same owner's lease.
      def transaction(connection_owner: ActiveRecord::Base, requires_new: false, isolation: nil)
        connection_owner.with_connection(prevent_permanent_checkout: true) do |adapter|
          check_adapter!(adapter)
          if adapter.qsql_in_pipeline?
            raise Error, "cannot start a transaction inside db.pipeline; wrap db.pipeline inside Qsql.source.transaction instead"
          end
          connection_owner.transaction(requires_new:, isolation:) do |transaction|
            with(connection_owner:) { |db| adapter.qsql_transaction { yield db, transaction } }
          end
        end
      end

      # Like Active Record's own queries, give the connection back when the block ends, unless a
      # transaction or a lease around it (or made inside it) still holds it.
      def with(connection_owner: ActiveRecord::Base)
        connection_owner.with_connection do |adapter|
          check_adapter!(adapter)
          # raw_connection releases the adapter lock before returning the PG connection.
          # Keep Rails and qsql from interleaving on a shared (e.g. fixture-pinned) lease.
          adapter.lock.synchronize do
            adapter.qsql_with_raw_connection do |raw|
              db = nil
              unprepared = @prepare && !adapter.prepared_statements?
              prepare = @prepare && (!unprepared || Rails.prepared_statements_configured?(adapter.pool&.db_config&.configuration_hash))
              begin
                # Not **options: every block pays for this call, and unpacking a hash is most of its cost.
                db = Qsql.connect(raw, prepare:, max_prepared: @max_prepared, pooler: @pooler)
                adapter.qsql_sync_session!(db)
              rescue Exception => error
                # Retire a poisoned raw connection when no Rails transaction is open so
                # qsql_with_raw_connection disconnects and replaces it instead of reusing it.
                # Leave a healthy connection intact if Qsql.connect rejected mismatched/invalid options.
                if (db || !error.is_a?(ArgumentError)) && !adapter.transaction_open?
                  db ? db.retire! : (raw.finish unless raw.finished?)
                end
                raise
              end
              db.policy ||= Policy.new(adapter)
              yield(unprepared ? db.unprepared : db)
            end
          end
        end
      end

      private

      def check_adapter!(adapter)
        return if adapter.is_a?(@pg_adapter)
        raise ArgumentError, "qsql requires a PostgreSQL Active Record connection (got #{adapter.adapter_name})"
      end
    end

    class Policy
      def initialize(adapter) = @adapter = adapter

      # nil unless this thread is in a Qsql.with block with this connection. Afterwards another thread
      # can be using it, and the block's transaction and lock are gone even if this one gets it back.
      def rails_pool
        pool = @adapter.pool
        pool if @adapter.qsql_lease_open? && pool.active_connection?.equal?(@adapter)
      end

      def check_transaction!
        raise Error, "Active Record owns this lease; use Qsql.source.transaction (pass connection_owner: for a role/shard on another model)"
      end

      def check_write_allowed!(statement)
        if @adapter.preventing_writes?
          raise ActiveRecord::ReadOnlyError, "#{statement.label}: write query (#{statement.write_reason}) attempted while in readonly mode"
        end
      end

      def check_write!(statement)
        check_write_allowed!(statement)
        if @adapter.pool.dirties_query_cache
          ActiveRecord::Base.clear_query_caches_for_current_thread
        end
      end

      def translate_pg_error(error, statement = nil, params = nil)
        Rails.translate_pg_error(@adapter, error, statement, params)
      end
    end

    # Use Rails' private PostgreSQL SQLSTATE mapping rather than maintaining our own.
    def self.check_pg_error_translation!
      adapter = ActiveRecord::ConnectionAdapters.resolve("postgresql")
      name = :translate_exception_class
      if adapter.method_defined?(name) || adapter.private_method_defined?(name)
        args = adapter.instance_method(name).parameters.map(&:first)
        required = args.count(:req)
        return if required <= 3 && (args.include?(:rest) || required + args.count(:opt) >= 3) && !args.include?(:keyreq)
      end
      raise Error, "qsql #{Qsql::VERSION} is incompatible with Active Record #{ActiveRecord.version}: " \
                   "#{adapter}##{name} must accept three positional arguments to translate PostgreSQL errors. " \
                   "Use compatible versions of qsql and Rails."
    end

    def self.translate_pg_error(adapter, error, statement = nil, params = nil)
      translated = if error.is_a?(PG::ReadOnlySqlTransaction)
        ActiveRecord::ReadOnlyError.new(error.message)
      elsif DB.stale_plan?(error)
        # What Active Record raises when it can't prepare and retry either, e.g. in a transaction.
        ActiveRecord::PreparedStatementCacheExpired.new(error.message, sql: statement&.sql, binds: params, connection_pool: adapter.pool)
      else
        adapter.send(:translate_exception_class, error, statement&.sql, params)
      end
      return translated if translated.equal?(error)
      label = statement&.label
      return translated if !label || label.empty?

      prefix = "#{label}: "
      # Exception#exception copies the original exception, including Rails' SQL, binds and pool.
      message = translated.message
      message.start_with?(prefix) ? translated : translated.exception(prefix + message)
    end

    def self.query_files(app) = glob_files(app, app.config.qsql.query_globs)
    def self.scan_files(app) = glob_files(app, app.config.qsql.scan_globs)

    def self.glob_files(app, globs)
      root = app.root.to_s
      Dir.glob(Array(globs), base: root)
        .map { |file| File.expand_path(file, root) }.uniq.sort.select { |file| File.file?(file) }
    end
    private_class_method :glob_files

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
        tracked[query] = true if paths[query.source_path]
      end
    end

    def self.prepare_app(app)
      settings = app.config.qsql
      direct = settings.pools == :direct
      Qsql.direct_source&.validate_allowed_writes!
      Qsql.source.validate_allowed_writes! if direct
      return if settings.skip_boot || ENV["QSQL_SKIP_BOOT"] == "1"

      unless Qsql.queries.empty?
        if direct
          Qsql.boot!
          prepare_hydrations!
        else
          ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
            Qsql.boot!
            prepare_hydrations!
          end
        end
      end
      preload_model_metadata(settings.preload_model_metadata)
    end

    def self.preload_model_metadata(names)
      unless names.is_a?(Array) && names.all? { |name| name.is_a?(String) && !name.empty? }
        raise ArgumentError, "config.qsql.preload_model_metadata must be an array of model name strings"
      end

      models = names.uniq.map do |name|
        model = Object.const_get(name)
        unless model.is_a?(Class) && model < ActiveRecord::Base && !model.abstract_class?
          raise ArgumentError, "config.qsql.preload_model_metadata: #{name} must name a concrete Active Record model"
        end
        model
      end
      models.group_by(&:connection_pool).each do |pool, models_in_pool|
        pool.with_connection(prevent_permanent_checkout: true) do
          models_in_pool.each do |model|
            model.load_schema
            model.primary_key
          end
        end
      end
    end
    private_class_method :preload_model_metadata

    # Attribute auxiliary reads to a separate channel without changing other requests.
    def self.with_notification_name(name)
      previous = Thread.current[:qsql_notification_name]
      Thread.current[:qsql_notification_name] = name
      yield
    ensure
      Thread.current[:qsql_notification_name] = previous
    end

    # Publishes sql.qsql events to ActiveSupport::Notifications. Subscribers are trusted
    # code: event payloads include the raw PG::Connection (:connection) and SQL text (:sql).
    def self.install_notifications
      notifications = ActiveSupport::Notifications
      listening = -> { notifications.notifier.listening?(notification_name) }
      bridge = Instrumentation::StatementBridge.new(listening) do |event|
        name = notification_name
        # A direct subscriber earlier in the list may have changed Rails subscriptions.
        next unless notifications.notifier.listening?(name)

        payload = { label: event.label, name: event.label, sql: event.sql, prepared: event.prepared,
                    rows: event.rows, duration: event.duration, connection: event.connection }
        payload[:error] = event.error if event.error
        finish = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        notification = notifications::Event.new(name, finish - event.duration, finish,
                                                notifications.instrumenter.id, payload)
        notifications.publish_event(notification)
      end
      Qsql.subscribe(&bridge)
    end

    def self.notification_name = Thread.current[:qsql_notification_name] || "sql.qsql"
    private_class_method :notification_name

    class Railtie < ::Rails::Railtie
      config.qsql = ActiveSupport::OrderedOptions.new
      config.qsql.query_globs = ["app/queries/**/*.rb"]
      config.qsql.scan_globs = [].freeze
      config.qsql.skip_boot = false
      config.qsql.preload_model_metadata = [].freeze
      config.qsql.prepare = true
      config.qsql.pooler = :auto
      config.qsql.max_prepared = DB::MAX_PREPARED
      config.qsql.pools = :rails
      config.qsql.direct_pool_size = nil
      config.qsql.allowed_writes = [].freeze
      config.qsql.notifications = true
      config.qsql.diagnostics = !::Rails.env.production?

      initializer "qsql.source" do |app|
        settings = app.config.qsql
        Qsql.diagnostics = settings.diagnostics
        options = { prepare: settings.prepare, max_prepared: settings.max_prepared, pooler: settings.pooler }
        Qsql.source = case settings.pools
        when :rails then Source.new(**options)
        when :direct then DirectSource.new(**options, allowed_writes: settings.allowed_writes)
        else raise ArgumentError, "config.qsql.pools must be :rails or :direct"
        end
        size = settings.direct_pool_size
        Qsql.direct_source = if !size.nil?
          DirectSource.new(**options, allowed_writes: settings.allowed_writes, pool_size: size)
        end
        Qsql::Rails.install_notifications if settings.notifications
      end

      config.after_initialize do |app|
        managed = Qsql::Rails.load_queries(app)
        Qsql::Rails.prepare_app(app)
        if app.config.reloading_enabled?
          direct = Qsql.source if app.config.qsql.pools == :direct
          sidecar = Qsql.direct_source
          if direct || sidecar
            app.autoloaders.main.on_unload do |path, value, _file|
              direct&.primary_owner_unloaded(path, value)
              sidecar&.primary_owner_unloaded(path, value)
            end
          end
          # Drop definitions Zeitwerk will unload, including queries deleted by an edit.
          app.reloader.before_class_unload do
            Qsql.unregister { |query| managed.key?(query) }
          end
          app.reloader.to_prepare do
            managed = Qsql::Rails.load_queries(app)
            Qsql::Rails.prepare_app(app)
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
