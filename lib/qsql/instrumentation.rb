# frozen_string_literal: true

module Qsql
  # Instrumentation events are delivered to trusted subscribers only: they expose the raw
  # PG::Connection (:connection) and full SQL text (:sql). Raw PG::Connection access bypasses
  # qsql write policies and prepared-statement tracking.
  Event = Struct.new(:label, :sql, :prepared, :rows, :duration, :connection, :error, keyword_init: true)
  # Log-facing metadata only: never retain an exception, its message, result or cause.
  ErrorSummary = Data.define(:class_name, :sqlstate)
  # Trusted subscribers only: exposes the raw PG::Connection (:connection).
  PipelineEvent = Struct.new(:statement_count, :sync_count, :connection, keyword_init: true)

  class << self
    attr_reader :subscribers, :pipeline_subscribers

    # Notifications run synchronously on the calling thread and pass the raw PG::Connection
    # (and SQL text for :statement events) to listeners; treat subscribers as trusted code.
    # A subscription returns its unsubscribe handle.
    def subscribe(event = :statement, &listener)
      raise ArgumentError, "pass a block to Qsql.subscribe" unless listener
      slot = case event
             when :statement then :@subscribers
             when :pipeline then :@pipeline_subscribers
             else raise ArgumentError, "unknown qsql event #{event.inspect}"
             end
      LOCK.synchronize do
        listeners = [*instance_variable_get(slot), listener]
        instance_variable_set(slot, subscriber_snapshot(slot, listeners))
      end
      listener
    end

    def unsubscribe(listener)
      LOCK.synchronize do
        [:@subscribers, :@pipeline_subscribers].each do |slot|
          remaining = instance_variable_get(slot)&.reject { |callback| callback.equal?(listener) }
          instance_variable_set(slot, subscriber_snapshot(slot, remaining)) if remaining
        end
      end
      nil
    end

    private def subscriber_snapshot(slot, listeners)
      return if listeners.empty?
      if slot == :@subscribers && listeners.all?(Instrumentation::StatementBridge)
        listeners = Instrumentation::BridgeSubscribers.new(listeners)
      end
      listeners.freeze
    end
  end

  module Instrumentation
    # A Rails bridge is still an ordinary subscription handle. Only a snapshot made up of
    # bridges can be gated: any direct subscriber needs the event regardless of Rails.
    class StatementBridge < Proc
      def initialize(listening, &)
        @listening = listening
      end

      def listening? = @listening.call
    end

    class BridgeSubscribers < Array; end

    def self.listening?(subscribers)
      # All installed bridges use the same notification name and notifier in this context.
      !(BridgeSubscribers === subscribers) || subscribers.first.listening?
    end

    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def self.publish(subscribers, statement, prepared, pg, started, result, error = nil)
      event = event(statement, prepared, pg, started, result, error)
      subscribers.each { |listener| listener.call(event) }
    end

    def self.event(statement, prepared, pg, started, result, error = nil, original_error = nil)
      duration = now - started
      rows = result && (result.nfields.zero? ? result.cmd_tuples : result.ntuples)
      if error
        source = original_error || error
        source = source.cause unless PG::Error === source
        diagnostic = source.result if PG::Error === source
        state = diagnostic.error_field(PG::Result::PG_DIAG_SQLSTATE) if diagnostic && !diagnostic.cleared?
        error = ErrorSummary.new(error.class.name, state&.freeze)
      end
      Event.new(label: statement.label, sql: statement.sql, prepared: !!prepared, rows:,
                duration:, connection: pg, error:).freeze
    end
  end
end
