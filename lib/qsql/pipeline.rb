# frozen_string_literal: true

module Qsql
  class PipelineError < Error; end
  class PipelineSkipped < PipelineError; end

  # Collect Ruby calls independently of the wire protocol, so an exception in the block never
  # leaves half a pipeline sent. Only execution uses the pipeline; cold query compilation may
  # Describe beforehand to find the bind and result types.
  class Pipeline
    class Result
      attr_reader :error

      def initialize(statement)
        @statement = statement
      end

      def value
        unless @settled
          raise Error, "#{@statement.label}: pipeline result read inside the pipeline block; call .value after db.pipeline { ... } returns"
        end
        raise @error, cause: @cause if @error
        @value
      end

      def resolve(value)
        @settled, @value = true, value
      end

      def reject(error, cause = nil)
        @settled, @error, @cause = true, error, cause
      end

      # The batch that settled this was rolled back and is being sent again.
      def reopen
        @settled = @error = @cause = nil
      end

      def settled? = @settled
    end

    # A view of the same pipeline that queues individual calls as unnamed statements.
    # Delegates into the root pipeline so collection state and write-policy checks stay unified.
    class Unprepared
      def initialize(pipeline) = @pipeline = pipeline
      def call(statement, **binds) = @pipeline.__send__(:call_statement, statement, binds, false)
      def unprepared = self
    end

    Entry = Struct.new(:statement, :params, :future, :prepared, :started, :result, :event, :consume)
    private_constant :Unprepared, :Entry

    def initialize(db, prepared, checked)
      @db, @pg, @prepared, @checked = db, db.pg, prepared, checked
      @entries = []
      @collecting = true
    end

    def call(statement, **binds) = call_statement(statement, binds, true)

    def unprepared
      return self unless @db.prepare?
      @unprepared ||= Unprepared.new(self)
    end

    def run
      @collecting = false
      if @entries.none?(&:params)
        @entries.each { |entry| entry.future.resolve(entry.statement.empty_result) }
        return
      end
      # Recheck the lease and clear any Rails reads cached during collection, once per write batch.
      if @first_write
        policy = @db.policy
        if (policy.respond_to?(:scoped_writes?) && policy.scoped_writes?) || !policy.equal?(@enqueue_policy)
          # Nested sidecar leases or a policy change during collection can change permitted labels.
          @entries.each { |entry| @db.check_write!(entry.statement) if entry.params && entry.statement.write? }
        else
          @db.check_write!(@first_write)
        end
      end
      # Cold statements prepared or executed for the first time in this batch need the same session check as DB#first_exec.
      @db.check_standard_conforming_strings! if @entries.any? { |entry| cold?(entry) }
      # Take one listener snapshot before sending, not a fanout lookup per entry.
      subscribers = Qsql.subscribers
      @subscribers = subscribers && Instrumentation.listening?(subscribers) ? subscribers : nil
      @tracked_prepares = @db.tracked_prepares?
      batches = []
      while columns_checked?
        commands = exchange
        batches << commands if commands
        break unless send_again?
      end
      @entries.each { |item| finish(item) }
      if @subscribers
        @entries.each do |item|
          @subscribers.each { |call| call.call(item.event) } if item.event
        end
      end
      if (listeners = Qsql.pipeline_subscribers)
        batches.each { |commands| publish_sync(commands, listeners) }
      end
      failure = @entries.find { |item| item.future.error && !item.future.error.is_a?(PipelineSkipped) }
      failure&.future&.value
      if @sync_error
        translated = @db.translate_pg_error(@sync_error)
        raise translated, cause: @sync_error unless translated.equal?(@sync_error)
        raise PipelineError, "pipeline commit failed (#{@entries.filter_map { |item| item.statement.label if item.params }.uniq.join(', ')}): #{@sync_error.message.strip}",
              cause: @sync_error
      end
    ensure
      @entries.each { |item| item.result&.clear } # even if a subscriber raises
    end

    def discard
      @collecting = false
      @entries.each { |item| skip(item, "pipeline did not run to completion") unless item.future.settled? }
    end

    private

    def cold?(entry) = entry.params && !(entry.prepared ? @prepared : @checked)[entry.statement.key]

    # Outside a transaction a batch commits at Sync. If it writes, check the columns that this
    # connection hasn't seen while nothing has run, not after the commit.
    def columns_checked?
      return true unless @first_write && @pg.transaction_status == PG::PQTRANS_IDLE
      @entries.each do |entry|
        next unless cold?(entry)
        entry.started = Instrumentation.now if @subscribers
        begin
          @db.check_columns(entry.statement, entry.prepared)
        rescue StandardError => error
          # Even a new connection can meet a stale plan: poolers share theirs between clients.
          retry if entry.prepared && DB.stale_plan?(error) && drop_stale(entry.statement)
          reject(entry, error)
          return false
        end
      end
      true
    end

    # PostgreSQL refused to bind a statement whose columns a migration had changed, skipped the rest
    # of the batch and rolled back its start. The statement will be parsed again. So can the batch be
    # sent again: not if the caller's transaction is lost, or if a write had already run.
    def send_again?
      stale, @stale = @stale, nil
      return false unless stale && !@pg.finished? && drop_stale(stale.statement)
      return false if @resent&.key?(stale.statement.key) || stale.statement.commits_itself? || @pg.transaction_status != PG::PQTRANS_IDLE
      @entries.each do |entry|
        break if entry.equal?(stale)
        return false if entry.params && (entry.statement.write? || !entry.result)
      end
      (@resent ||= {})[stale.statement.key] = true
      @entries.each do |entry|
        entry.result&.clear
        entry.result = entry.event = nil
        entry.future.reopen
      end
      true
    end

    def drop_stale(statement)
      return false unless @db.drop_stale(statement)
      @entries.each { |entry| entry.prepared &&= @db.named?(entry.statement) }
      true
    end

    # Send every entry, then read the results up to Sync. => the commands sent, if Sync arrived
    def exchange
      commands = []
      sending = nil
      @new_parses = @uncertain = @duplicates = nil
      @pg.enter_pipeline_mode
      begin
        begin
          @entries.each do |entry|
            next unless entry.params
            sending = entry
            entry.started = Instrumentation.now if @subscribers
            send_entry(entry, commands)
          end
        rescue StandardError => error
          send_error = error
        ensure
          drain(commands)
          synced = true
        end
        @pg.exit_pipeline_mode
        reconcile_prepared(send_error)
      rescue PG::Error => error
        # A transport failure can prevent Sync from arriving. Do not reuse a partially
        # drained connection or replay any of its writes.
        @db.retire!
        unless @entries.any? { |item| item.future.error && !item.future.error.is_a?(PipelineSkipped) } || @sync_error
          unresolved = @entries.find { |item| item.params && !item.result && !item.future.settled? }
          if unresolved
            reject(unresolved, send_error || error)
          else
            translated = @db.translate_pg_error(error)
            raise if translated.equal?(error)
            raise translated, cause: error
          end
        end
      rescue Exception
        @db.retire!
        raise
      end
      reject(sending, send_error) if send_error && !sending.future.settled?
      commands if synced
    end

    def check_collecting!
      @collecting or raise Error, "add statements inside the pipeline block"
    end

    def call_statement(statement, binds, prepare)
      check_collecting!
      Statement === statement or raise ArgumentError, "pipeline takes statements, not association load plans; run .with(...) separately"
      begin
        statement.compile!(@db)
      rescue PG::Error => error
        raise PipelineError, "#{statement.label}: #{error.message.strip}"
      end
      enqueue(statement, statement.pipeline_params(**binds), prepare:)
    end

    # A compiled association can supply its own consumer to stitch a typed result before it is cleared.
    def enqueue(statement, params, prepare: true, &consume)
      check_collecting!
      Statement === statement && statement.compiled? or
        raise ArgumentError, "pipeline enqueue requires a compiled Qsql::Statement"
      if params && statement.write?
        policy = @db.policy
        # Honor the caller's role now; invalidate its query cache only if the batch actually runs.
        policy&.check_write_allowed!(statement)
        if @first_write
          @enqueue_policy = nil unless policy.equal?(@enqueue_policy)
        else
          @first_write = statement
          @enqueue_policy = policy
        end
      end
      # A cold, shard-local result needs type metadata before entering libpq pipeline mode.
      @db.result_types.prime if params && statement.local_result_types?
      future = Result.new(statement)
      entry = Entry.new(statement, params, future, params && prepare && @db.named?(statement))
      entry.consume = consume if consume
      @entries << entry
      future
    end

    def publish_sync(commands, listeners)
      statement_count = commands.count { |kind,| kind == :execute }
      event = PipelineEvent.new(statement_count:, sync_count: 1, connection: @pg).freeze
      listeners.each { |listener| listener.call(event) }
    end

    def send_entry(entry, commands)
      statement = entry.statement
      key = statement.key
      if entry.prepared
        # The real LRU changes only on acknowledgment; remember just the names this batch introduces.
        unless @prepared.key?(key) || @new_parses&.key?(key)
          @sending_parse = key if @tracked_prepares
          @pg.send_prepare(statement.pg_name, statement.sql)
          @sending_parse = nil
          commands << [:parse, entry, key]
          (@new_parses ||= {})[key] = true
        end
        @pg.send_query_prepared(statement.pg_name, entry.params, statement.format, DB::STRINGS)
      else
        @pg.send_query_params(statement.sql, entry.params, statement.format, DB::STRINGS)
      end
      commands << [:execute, entry, key]
    end

    # PG returns nil between commands. Read all command results up to Sync even after a failure.
    def drain(commands)
      @pg.pipeline_sync
      index = 0
      previous_error = nil
      loop do
        result = @pg.get_result
        unless result
          raise PG::ConnectionBad, @pg.error_message if @pg.status == PG::CONNECTION_BAD
          next
        end
        begin
          status = result.result_status
          if status == PG::PGRES_PIPELINE_SYNC
            raise Error, "pipeline Sync arrived before all command results" unless index == commands.size
            break
          end
          command = commands[index]
          if !command && status == PG::PGRES_FATAL_ERROR
            # Deferred constraints can fail on Sync, after every Execute succeeded.
            @sync_error = result_error(result)
            result = nil
            raise @sync_error if @db.fatal_connection_error?(@sync_error)
            next
          end
          kind, entry, key = command || raise(Error, "unexpected pipeline result #{PG::Result.res_status(status)}")
          index += 1
          case status
          when PG::PGRES_PIPELINE_ABORTED
            record_uncertain(key) if kind == :parse
            skip(entry, "skipped after #{previous_error}") unless entry.future.settled?
          when PG::PGRES_FATAL_ERROR, PG::PGRES_BAD_RESPONSE
            error = result_error(result)
            result = nil # the PG exception owns its diagnostic result
            if kind == :parse
              record_uncertain(key)
              (@duplicates ||= []) << key if !@tracked_prepares && error.is_a?(PG::DuplicatePstatement)
            elsif entry.prepared && error.is_a?(PG::InvalidSqlStatementName)
              @db.forget_missing(key, error)
            elsif entry.prepared && DB.stale_plan?(error)
              @stale = entry
            end
            fatal = @db.fatal_connection_error?(error)
            @db.retire! if fatal
            reject(entry, error)
            raise error if fatal
            previous_error ||= entry.statement.label
          when PG::PGRES_COMMAND_OK, PG::PGRES_TUPLES_OK
            if kind == :parse
              @prepared[key] = false
            else
              accept(entry, result, key)
              result = nil if entry.result # clear after decoding, which happens outside pipeline mode
            end
          else
            # COPY cannot be consumed in pipeline mode. Do not leave a poisoned connection leased.
            @pg.finish
            raise PipelineError, "#{entry.statement.label}: unsupported pipeline result #{PG::Result.res_status(status)}"
          end
        ensure
          result&.clear
        end
      end
    end

    def record_uncertain(key)
      (@uncertain ||= []) << key if @tracked_prepares
    end

    def reconcile_prepared(send_error)
      record_uncertain(@sending_parse) if @sending_parse
      @uncertain&.each { |key| @db.close_prepared(key) }
      if @duplicates && !@pg.finished? && @pg.transaction_status == PG::PQTRANS_IDLE && @pg.respond_to?(:close_prepared)
        @duplicates.each { |key| @db.close_prepared(key) }
      end
      @db.enforce_max_prepared
    rescue PG::Error
      # An unacknowledged Close cannot justify forgetting a name. If we can't reconcile,
      # throw away the frontend but never replace the batch's original cause.
      @db.retire!
      raise unless send_error || @sync_error || @entries.any? { |item| item.future.error }
    end

    def result_error(result)
      result.check
    rescue PG::Error => error
      error
    end

    def accept(entry, result, key)
      if entry.prepared
        known = @prepared.delete(key) # now the most recently used
        @prepared[key] = known
      else
        known = @checked[key]
      end
      typed = @db.typed(entry.statement, result, known, entry.prepared)
      entry.event = Instrumentation.event(entry.statement, entry.prepared, @pg, entry.started, result) if @subscribers
      entry.result = typed
    rescue StandardError => error
      reject(entry, error)
    end

    def reject(entry, error)
      failure = @db.translate_pg_error(error, entry.statement, entry.params) if error.is_a?(PG::Error)
      if !failure || failure.equal?(error)
        message = error.message.strip
        label = entry.statement.label
        failure = PipelineError.new(message.start_with?("#{label}:", "#{label}.") ? message : "#{label}: #{message}")
      end
      entry.future.reject(failure, error)
      # A later Ruby shaping error rejects the handle, not the already completed SQL execution.
      entry.event ||= Instrumentation.event(entry.statement, entry.prepared, @pg, entry.started, nil, failure, error) if @subscribers && entry.started
    end

    def skip(entry, reason)
      entry.future.reject(PipelineSkipped.new("#{entry.statement.label}: #{reason}"))
    end

    def finish(entry)
      if !entry.params
        entry.future.resolve(entry.statement.empty_result)
      elsif entry.result
        begin
          value = entry.consume ? entry.consume.call(entry.result) : entry.statement.load_result(entry.result)
          entry.future.resolve(value)
        rescue StandardError => error
          reject(entry, error)
        end
      elsif !entry.future.settled?
        skip(entry, "not sent")
      end
    end
  end
end
