# frozen_string_literal: true

module Qsql
  Event = Struct.new(:label, :sql, :prepared, :rows, :duration, :connection, :error, keyword_init: true)

  class << self
    attr_reader :subscribers

    # Notifications run synchronously. A subscription returns its unsubscribe handle.
    def subscribe(&listener)
      raise ArgumentError, "pass a block to Qsql.subscribe" unless listener
      LOCK.synchronize { @subscribers = [*@subscribers, listener].freeze }
      listener
    end

    def unsubscribe(listener)
      LOCK.synchronize do
        remaining = @subscribers&.reject { |callback| callback.equal?(listener) }
        @subscribers = remaining.freeze if remaining && !remaining.empty?
        @subscribers = nil if remaining&.empty?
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

    def self.event(statement, prepared, pg, started, result, error = nil)
      duration = now - started
      rows = result && (result.nfields.zero? ? result.cmd_tuples : result.ntuples)
      Event.new(label: statement.label, sql: statement.sql, prepared: !!prepared, rows:,
                duration:, connection: pg, error:).freeze
    end
  end
end
