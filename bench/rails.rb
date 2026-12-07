# frozen_string_literal: true

# Seed qsql_bench via bench/run.rb first, then: bundle exec ruby [--yjit] bench/rails.rb [--json]
# BENCH_QUICK=1 reduces the rounds and warm-up for a correctness smoke check.
require_relative "forum_measurement"
require "fileutils"
require "tmpdir"

module RailsBenchmark
  DIRECT = "Direct held Qsql DB, notifications disabled"
  DISABLED = "Qsql.with, notifications disabled"
  BRIDGE = "Qsql.with, default bridge without a listener"
  LISTENER = "Qsql.with, default bridge with one listener"
  CHECKOUT = "Qsql.with, default bridge, checkout + release"
  EVENT_NAME = "sql.qsql"

  def self.worker(mode)
    require "rails"
    require "active_record/railtie"
    require "qsql/rails"

    Dir.mktmpdir("qsql-bench-rails-") do |root|
      FileUtils.mkdir_p(File.join(root, "config"))
      database = { adapter: "postgresql", schema_search_path: ForumMeasurement::SCHEMA,
                   host: ENV["PGHOST"], port: ENV["PGPORT"], database: ENV["PGDATABASE"], username: ENV["PGUSER"] }.compact
      # Rails also merges DATABASE_URL into this configuration when present.
      File.write(File.join(root, "config", "database.yml"), JSON.generate(production: database))
      app = Class.new(Rails::Application)
      app.config.root = root
      app.config.load_defaults 8.1
      app.config.eager_load = false
      app.config.yjit = false # Keep the worker's Ruby CLI setting; Rails normally enables YJIT in production.
      app.config.secret_key_base = "qsql-benchmark-only"
      app.config.qsql.notifications = false if mode == "disabled"
      app.initialize!

      pool = ActiveRecord::Base.connection_pool
      begin
        abort "Expected production Railtie defaults and compiled forum queries" unless Rails.env.production? &&
          Qsql.source.is_a?(Qsql::Rails::Source) && !Qsql.diagnostics && Forum::LatestTopics.compiled?
        abort "Expected Railtie boot to return its checkout" if pool.active_connection?
        bridge = mode == "default"
        abort "Unexpected Qsql notification bridge" unless Qsql.subscribers.to_a.size == (bridge ? 1 : 0)
        abort "Unexpected preinstalled Rails listener" if ActiveSupport::Notifications.notifier.listening?(EVENT_NAME)

        held = Qsql.with { |db| db }
        adapter = pool.active_connection?
        abort "Qsql.with did not lease the Active Record connection" unless adapter && held.pg.equal?(adapter.raw_connection)
        ForumMeasurement.check_fixture(held.pg)
        metadata = ForumMeasurement.metadata(held.pg).merge("rails" => Rails.version, "rails_env" => Rails.env.to_s)
        run_cases(pool, adapter, held, bridge, metadata)
      ensure
        pool.release_connection
        pool.disconnect!
      end
    end
  end

  def self.run_cases(pool, adapter, held, bridge, metadata)
    names = bridge ? [BRIDGE, LISTENER, CHECKOUT] : [DIRECT, DISABLED]
    warmup = ForumMeasurement.quick? ? 2 : 60
    iterations = ForumMeasurement.quick? ? 3 : 200
    metadata["warmup_calls_per_case"] = warmup
    samples = names.to_h { |name| [name, []] }
    with_page = -> { Qsql.with { |db| ForumMeasurement.page(db) } }
    direct_page = -> { ForumMeasurement.page(held) }
    events = nil
    listener = ->(event) { events << event if events }
    snapshot = nil

    checkout_page = lambda do
      Qsql.with { |db| ForumMeasurement.page(db) }
    ensure
      pool.release_connection
    end
    work_for = { DIRECT => direct_page, DISABLED => with_page, BRIDGE => with_page, LISTENER => with_page, CHECKOUT => checkout_page }

    names.each do |name|
      with_case(name, pool, adapter, held, listener) do
        work = work_for.fetch(name)
        listening = name == LISTENER
        abort "Unexpected Rails listener state" unless ActiveSupport::Notifications.notifier.listening?(EVENT_NAME) == listening
        events = [] if listening
        answer = ForumMeasurement.snapshot(work.call)
        verify_events(events, answer, held) if listening
        events = nil # Keep the subscription installed but don't retain events while warming or timing.
        snapshot ||= answer
        abort "Rails benchmark cases disagree on the forum page" unless snapshot == answer
        abort "Expected both topic and tag statements to be prepared" unless held.prepared.size == 2
        warmup.times { work.call }
      end
    end
    rounds = ForumMeasurement.rounds
    1.upto(rounds) do |round|
      warn "Rails (#{bridge ? 'default bridge' : 'notifications disabled'}): round #{round}/#{rounds}"
      names.rotate(round - 1).each do |name|
        with_case(name, pool, adapter, held, listener) do
          samples[name] << ForumMeasurement.measure(round, iterations, &work_for.fetch(name))
        end
      end
    end
    puts JSON.generate(metadata: metadata, samples: samples, snapshot: snapshot)
  end

  def self.with_case(name, pool, adapter, held, listener, &work)
    abort "Expected the original Active Record lease before each case" unless pool.active_connection?.equal?(adapter)
    case name
    when CHECKOUT
      pool.release_connection
      abort "Expected no leased adapter before the checkout case" if pool.active_connection?
      work.call
      abort "Checkout case did not release the adapter" if pool.active_connection?
      Qsql.with { |db| abort "Checkout case did not reuse the cached Qsql DB" unless db.equal?(held) }
    when LISTENER
      ActiveSupport::Notifications.subscribed(listener, EVENT_NAME, &work)
    else
      work.call
    end
    abort "Expected the original lease and Qsql DB after each case" unless pool.active_connection?.equal?(adapter) &&
      held.pg.equal?(adapter.raw_connection)
  end

  def self.verify_events(events, page, held)
    expected = [["Forum::LatestTopics", page.size], ["Forum::TagNames", page.sum { |topic| topic.last.size }]]
    actual = events.map do |event|
      payload = event.payload
      abort "Invalid Rails bridge event" unless event.name == EVENT_NAME && payload[:connection].equal?(held.pg) &&
        payload[:prepared] && payload[:error].nil?
      payload.values_at(:label, :rows)
    end
    abort "Expected Rails events #{expected.inspect}, got #{actual.inspect}" unless actual == expected
  end

  def self.run(json:)
    rounds = ForumMeasurement.rounds
    results = %w[disabled default].map do |mode|
      warn "Rails: starting production worker (notifications #{mode})"
      ForumMeasurement.worker({ "RAILS_ENV" => "production", "QSQL_SKIP_BOOT" => nil }, __FILE__, "--worker", mode)
    end
    disabled, default = results
    metadata = default.fetch("metadata")
    abort "Rails workers disagree" unless disabled.fetch("metadata") == metadata && disabled.fetch("snapshot") == default.fetch("snapshot")
    metadata = metadata.merge("rounds" => rounds,
      "scope" => "30 topics and their tags, with prepared statements on one cached Active Record adapter per worker. Only checkout + release includes those pool operations on every call; no case includes HTTP, Rails boot, warm-up or validation.",
      "isolation" => "Separate production Rails workers for notifications disabled and the default bridge. The listener is installed only for its case; its callback does not retain events during timing.",
      "diagnostics scope" => "QSQL_DIAGNOSTICS=1 affects standalone workloads such as lifecycle; the default production Railtie sets diagnostics off regardless.")
    samples = disabled.fetch("samples").merge(default.fetch("samples"))
    ForumMeasurement.report("Qsql on Rails", metadata, samples, json: json)
  end
end

case ARGV
in ["--worker", "default" | "disabled" => mode] then RailsBenchmark.worker(mode)
in [] | ["--json"] then RailsBenchmark.run(json: ARGV.include?("--json"))
else abort "Usage: #{$PROGRAM_NAME} [--json]"
end
