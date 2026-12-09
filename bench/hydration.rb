# frozen_string_literal: true

# bundle exec ruby --yjit bench/hydration.rb [--json]
# Uses DATABASE_URL or the usual libpq PG* variables.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "active_record"
require "qsql"
require "qsql/rails/hydration"
require_relative "report"

module HydrationBench
  extend Qsql::Queries

  PARENTS = 24
  CHILDREN = 4

  class Parent < ActiveRecord::Base
    self.table_name = "parents"
    has_many :children, class_name: "HydrationBench::Child", foreign_key: :parent_id
  end

  class Child < ActiveRecord::Base
    self.table_name = "children"
  end

  Children = many(<<~SQL)
    SELECT id, parent_id, label FROM children WHERE parent_id = ANY(:parent_ids) ORDER BY id
  SQL
  Parents = many(<<~SQL).has_many(:children, Children, foreign_key: :parent_id)
    SELECT id, label, lock_version FROM parents WHERE id <= :limit ORDER BY id
  SQL
  Typed = Parents.with(:children)
  Hydrated = Qsql::Rails.hydrate(Typed, Parent)

  def self.run(json:)
    Qsql.diagnostics = false
    quick = ENV["BENCH_QUICK"] == "1"
    iterations = quick ? 3 : Integer(ENV.fetch("QSQL_BENCH_ITERATIONS", 500))
    rounds = quick ? 1 : Integer(ENV.fetch("QSQL_BENCH_ROUNDS", 7))
    abort "iterations and rounds must be positive" unless iterations.positive? && rounds.positive?
    schema = "qsql_hydration_bench_#{Process.pid}"
    PG.connect(*[ENV["DATABASE_URL"]].compact) do |pg|
      pg.exec("CREATE SCHEMA #{schema}").clear
      begin
        pg.exec(<<~SQL).clear
          SET search_path TO #{schema};
          CREATE TABLE parents (id bigint PRIMARY KEY, label text NOT NULL, lock_version integer NOT NULL DEFAULT 0);
          CREATE TABLE children (id bigint PRIMARY KEY, parent_id bigint NOT NULL, label text NOT NULL);
          INSERT INTO parents (id, label) SELECT n, 'parent ' || n FROM generate_series(1, #{PARENTS}) AS n;
          INSERT INTO children SELECT (p.id - 1) * #{CHILDREN} + n, p.id, 'child ' || n
          FROM parents p CROSS JOIN generate_series(1, #{CHILDREN}) AS n;
        SQL
        options = pg.conninfo_hash.slice(:host, :port, :password, :sslmode).merge(
          adapter: "postgresql", database: pg.db, username: pg.user, schema_search_path: schema
        )
        ActiveRecord::Base.establish_connection(options)
        measure(Qsql.connect(pg), iterations, rounds, json:)
      ensure
        ActiveRecord::Base.remove_connection
        pg.exec("SET client_min_messages TO warning; DROP SCHEMA #{schema} CASCADE").clear
      end
    end
  end

  def self.measure(db, iterations, rounds, json:)
    Qsql.boot!(db)
    Qsql::Rails.prepare_hydrations!
    arms = {
      hand_wired: lambda do
        Typed.call(db, limit: PARENTS).map! do |row|
          parent = Parent.instantiate("id" => row.id, "label" => row.label, "lock_version" => row.lock_version)
          parent.association(:children).target = row.children.map do |child|
            Child.instantiate("id" => child.id, "parent_id" => child.parent_id, "label" => child.label)
          end
          parent
        end
      end,
      stringify_keys: lambda do
        Typed.call(db, limit: PARENTS).map! do |row|
          parent = Parent.instantiate(row.to_h.stringify_keys)
          parent.association(:children).target = row.children.map { |child| Child.instantiate(child.to_h.stringify_keys) }
          parent
        end
      end,
      checked_per_row: lambda do
        Typed.call(db, limit: PARENTS).map! do |row|
          parent = Qsql::Rails.instantiate(Parent, row)
          parent.association(:children).target = row.children.map { |child| Qsql::Rails.instantiate(Child, child) }
          parent
        end
      end,
      declarative: -> { Hydrated.call(db, limit: PARENTS) }
    }
    stock = snapshot(Parent.order(:id).preload(:children).to_a)
    listener = nil
    arms.each do |name, work|
      labels = []
      listener = Qsql.subscribe { |event| labels << event.label }
      abort "wrong #{name} result" unless snapshot(work.call) == stock
      abort "wrong #{name} statement count" unless labels == [Parents.label, Children.label]
      Qsql.unsubscribe(listener)
      listener = nil
      [iterations, 200].min.times { work.call }
    end

    samples = arms.transform_values { [] }
    rounds.times do |round|
      arms.to_a.rotate(round).each do |name, work|
        GC.start
        before = GC.stat(:total_allocated_objects)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        iterations.times { work.call }
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        allocated = GC.stat(:total_allocated_objects) - before
        samples.fetch(name) << { us: elapsed * 1e6 / iterations, objects: allocated.to_f / iterations }
      end
    end
    rows = samples.map do |name, values|
      times = values.map { |sample| sample.fetch(:us) }.sort
      objects = values.map { |sample| sample.fetch(:objects) }.sort
      [name.to_s.tr("_", " "), format("%.2f [%.2f–%.2f]", median(times), times.first, times.last), format("%.2f", median(objects))]
    end
    BenchReport.emit({ title: "Declarative Rails hydration", metadata: {
      ruby: RUBY_DESCRIPTION, rails: ActiveRecord.version.to_s, postgres: db.pg.server_version,
      parents: PARENTS, children_per_parent: CHILDREN, iterations:, rounds:
    }, tables: [{ title: "Same two prepared queries and 120 persisted Rails records", rows:,
      columns: ["Case", "µs/call, median [min–max]", "Objects/call, median"],
      note: "Hand-wired builds literal attribute hashes. Stringify keys uses row.to_h.stringify_keys. Checked-per-row calls Qsql::Rails.instantiate on each typed row. Declarative uses metadata prepared before timing. All cases return the same attributes and loaded targets." }], samples: }, json:)
  ensure
    Qsql.unsubscribe(listener) if listener
  end

  def self.snapshot(records)
    records.map do |record|
      abort "association not loaded" unless record.persisted? && record.association(:children).loaded?
      [record.attributes, record.children.sort_by(&:id).map { |child| [child.persisted?, child.attributes] }]
    end
  end

  def self.median(sorted)
    (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
  end
end

abort "Usage: ruby bench/hydration.rb [--json]" unless ARGV.empty? || ARGV == ["--json"]
HydrationBench.run(json: ARGV == ["--json"])
