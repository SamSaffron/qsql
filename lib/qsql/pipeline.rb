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

      def value
        raise Error, "pipeline results are available after the block" unless @settled
        raise @error, cause: @cause if @error
        @value
      end

      def resolve(value)
        @settled, @value = true, value
      end

      def reject(error, cause = nil)
        @settled, @error, @cause = true, error, cause
      end

      def settled? = @settled
    end

    Entry = Struct.new(:statement, :params, :future, :prepared, :started, :result, :event)
    private_constant :Entry

    def initialize(db, prepared, checked)
      @db, @pg, @prepared, @checked = db, db.pg, prepared, checked
      @entries = []
      @collecting = true
    end

    def call(statement, **binds)
      @collecting or raise Error, "add statements inside the pipeline block"
      Statement === statement or raise ArgumentError, "pipeline takes statements, not association load plans; run .with(...) separately"
      @db.check_write!(statement) if statement.query.arity == :exec
      begin
        statement.compile!(@db)
      rescue PG::Error => error
        raise PipelineError, "#{statement.label}: #{error.message.strip}"
      end
      future = Result.new
      params = statement.pipeline_params(**binds)
      if params
        @entries << Entry.new(statement, params, future, @db.prepare? && !statement.custom_plan?)
      else
        @entries << Entry.new(statement, nil, future)
      end
      future
    end

    def run
      @collecting = false
      if @entries.none?(&:params)
        @entries.each { |entry| entry.future.resolve(entry.statement.empty_result) }
        return
      end
      @subscribers = Qsql.subscribers
      pending = @prepared.dup # speculative LRU; the real cache changes only on acknowledged results
      commands = []
      @protocol_close = @pg.respond_to?(:send_close_prepared)
      sending = nil
      @pg.enter_pipeline_mode
      begin
        begin
          @entries.each do |entry|
            next unless entry.params
            sending = entry
            entry.started = Instrumentation.now if @subscribers
            send_entry(entry, pending, commands)
          end
        rescue StandardError => error
          send_error = error
        ensure
          drain(commands)
        end
      rescue PG::Error => error
        # A transport failure can prevent Sync from arriving. Do not reuse a partially
        # drained connection or replay any of its writes.
        @db.clear_statement_cache!
        @pg.finish unless @pg.finished?
        unresolved = @entries.find { |item| item.params && !item.result && !item.future.settled? }
        reject(unresolved, error) if unresolved
        raise unless @entries.any? { |item| item.future.error }
      ensure
        @pg.exit_pipeline_mode unless @pg.finished? || @pg.status == PG::CONNECTION_BAD
      end
      reject(sending, send_error) if send_error && !sending.future.settled?
      @entries.each { |item| finish(item) }
      if @subscribers
        @entries.each do |item|
          @subscribers.each { |call| call.call(item.event) } if item.event
        end
      end
      failure = @entries.find { |item| item.future.error && !item.future.error.is_a?(PipelineSkipped) }
      failure&.future&.value
      if @sync_error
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

    def send_entry(entry, pending, commands)
      statement = entry.statement
      key = statement.key
      if entry.prepared && !pending.key?(key)
        while pending.size >= @db.max_prepared
          oldest = pending.shift[0]
          send_close(oldest.to_s)
          commands << [:close, entry, oldest]
        end
        @pg.send_prepare(statement.pg_name, statement.sql)
        commands << [:parse, entry, key]
      end
      if entry.prepared
        pending.delete(key)
        pending[key] = true
        @pg.send_query_prepared(statement.pg_name, entry.params, statement.format, statement.param_map)
      else
        @pg.send_query_params(statement.sql, entry.params, statement.format, statement.param_map)
      end
      commands << [:execute, entry, key]
    end

    def send_close(name)
      return @pg.send_close_prepared(name) if @protocol_close
      # pg 1.6 exposes async Close internally but doesn't bind the send method. On a direct
      # connection this extended-protocol command is equivalent. Guard against a stale name
      # so Close can't abort the batch. PgBouncer remaps names: use db.unprepared there.
      @pg.send_query_params(<<~SQL, Statement::NO_BINDS)
        DO $qsql$ BEGIN
          IF EXISTS (SELECT FROM pg_catalog.pg_prepared_statements WHERE name = #{@pg.escape_literal(name)}) THEN
            DEALLOCATE #{@pg.quote_ident(name)};
          END IF;
        END; $qsql$
      SQL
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
          break if status == PG::PGRES_PIPELINE_SYNC
          command = commands[index]
          if !command && status == PG::PGRES_FATAL_ERROR
            # Deferred constraints can fail on Sync, after every Execute succeeded.
            @sync_error = result_error(result)
            result = nil
            next
          end
          kind, entry, key = command || raise(Error, "unexpected pipeline result #{PG::Result.res_status(status)}")
          index += 1
          case status
          when PG::PGRES_PIPELINE_ABORTED
            skip(entry, "skipped after #{previous_error}") unless entry.future.settled?
          when PG::PGRES_FATAL_ERROR, PG::PGRES_BAD_RESPONSE
            @prepared.delete(key) if entry.prepared && kind == :execute && result.error_field(PG::Result::PG_DIAG_SQLSTATE) == "26000"
            @prepared[key] = false if kind == :parse && result.error_field(PG::Result::PG_DIAG_SQLSTATE) == "42P05"
            error = result_error(result)
            result = nil # the PG exception owns its diagnostic result
            reject(entry, error)
            previous_error ||= entry.statement.label
          when PG::PGRES_COMMAND_OK, PG::PGRES_TUPLES_OK
            if kind == :close
              @prepared.delete(key)
            elsif kind == :parse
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

    def result_error(result)
      result.check
    rescue PG::Error => error
      error
    end

    def accept(entry, result, key)
      cache = entry.prepared ? @prepared : @checked
      @db.check_signature!(entry.statement, result) unless cache[key]
      cache.delete(key) if entry.prepared
      cache[key] = true
      entry.event = Instrumentation.event(entry.statement, entry.prepared, @pg, entry.started, result) if @subscribers
      entry.result = result
    rescue StandardError => error
      reject(entry, error)
    end

    def reject(entry, error)
      translated = @db.translate_error(error)
      # A source can substitute a public error class (Rails uses ActiveRecord::ReadOnlyError).
      type = translated.equal?(error) ? PipelineError : translated.class
      failure = type.new("#{entry.statement.label}: #{translated.message.strip}")
      entry.future.reject(failure, error)
      entry.event = Instrumentation.event(entry.statement, entry.prepared, @pg, entry.started, nil, failure) if @subscribers && entry.started
    end

    def skip(entry, reason)
      entry.future.reject(PipelineSkipped.new("#{entry.statement.label}: #{reason}"))
    end

    def finish(entry)
      if !entry.params
        entry.future.resolve(entry.statement.empty_result)
      elsif entry.result
        begin
          entry.result.type_map = entry.statement.result_map
          entry.future.resolve(entry.statement.load_result(entry.result))
        rescue StandardError => error
          reject(entry, error)
        end
      elsif !entry.future.settled?
        skip(entry, "not sent")
      end
    end
  end
end
