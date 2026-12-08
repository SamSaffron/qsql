# frozen_string_literal: true

module Qsql
  Event = Struct.new(:label, :sql, :prepared, :rows, :duration, :connection, :error, keyword_init: true)
  # Log-facing metadata only: never retain an exception, its message, result or cause.
  ErrorSummary = Data.define(:class_name, :sqlstate)
  PipelineEvent = Struct.new(:statement_count, :sync_count, :connection, keyword_init: true)

  class << self
    attr_reader :subscribers, :pipeline_subscribers

    # Notifications run synchronously. A subscription returns its unsubscribe handle.
    def subscribe(event = :statement, &listener)
      raise ArgumentError, "pass a block to Qsql.subscribe" unless listener
      slot = case event
             when :statement then :@subscribers
             when :pipeline then :@pipeline_subscribers
             else raise ArgumentError, "unknown qsql event #{event.inspect}"
             end
      LOCK.synchronize { instance_variable_set(slot, [*instance_variable_get(slot), listener].freeze) }
      listener
    end

    def unsubscribe(listener)
      LOCK.synchronize do
        [:@subscribers, :@pipeline_subscribers].each do |slot|
          remaining = instance_variable_get(slot)&.reject { |callback| callback.equal?(listener) }
          instance_variable_set(slot, remaining.empty? ? nil : remaining.freeze) if remaining
        end
      end
      nil
    end
  end

  module Instrumentation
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
