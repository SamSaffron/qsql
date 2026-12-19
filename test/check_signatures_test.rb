# frozen_string_literal: true

require_relative "test_helper"

class CheckSignaturesTest < QsqlTest
  def setup
    @connections = []
    @databases = []
  end

  def teardown
    @connections.each { |pg| pg.finish unless pg.finished? }
    @databases.reverse_each { |name| db.pg.exec("DROP DATABASE #{name}").clear }
  end

  def test_cold_check_describes_and_clears_once
    target = connect
    clears = track_describes(target)
    query = queries { const_set(:ById, value("SELECT :id::int AS id")) }::ById

    row = check_json(target, query)
    assert_equal ["ok", [{ "name" => "id", "type" => "int4" }]], row.values_at("status", "params")
    assert_equal [1], clears.values
  end

  def test_cached_check_verifies_ordered_binds_on_the_target_connection
    source = items("id int, token uuid")
    target = items("id uuid, token int")
    clears = track_describes(target)
    query = queries do
      const_set(:Count, value("SELECT count(*) FROM check_items WHERE token = :token AND id = :id"))
    end::Count
    query.compile!(source)

    row = check_json(target, query)
    assert_equal ["fail", query.label, query.sql], row.values_at("status", "name", "sql")
    assert_includes row.fetch("message"), "#{query.label} bind signature mismatch"
    assert_includes row.fetch("message"), "expected (:token uuid, :id int4), got (:token int4, :id uuid)"
    refute row.key?("sqlstate")
    assert_equal [1], clears.values
  end

  def test_imported_shape_drift_is_checked_even_if_an_outer_count_hides_it
    source = items("id int")
    target = items("id bigint")
    query = queries do
      const_set(:Items, column("SELECT id FROM check_items"))
      subquery :items, self::Items
      const_set(:Count, value("SELECT COUNT(*) FROM ({items}) s"))
    end::Count
    assert_equal 0, query.call(source)
    row = check_json(target, query)
    assert_equal "fail", row["status"]
    assert_includes row["message"], "::Items returns"
  end

  def test_cold_check_verifies_its_own_describe_against_the_winning_compile
    source = items("id int")
    target = items("id uuid")
    query = queries { const_set(:Count, value("SELECT count(*) FROM check_items WHERE id = :id")) }::Count
    # Simulate the other compile winning after the audit obtained its own Describe.
    clears = track_describes(target) { query.compile!(source) }

    row = check_json(target, query)
    assert_equal "fail", row.fetch("status")
    assert_includes row.fetch("message"), "expected (:id int4), got (:id uuid)"
    assert_equal [1], clears.values
  end

  def test_bind_identities_allow_portable_enums_but_not_equal_database_local_oids
    skip "needs direct database connections" if pooled?
    options = db.pg.conninfo_hash.slice(:host, :port, :user, :password, :sslmode).merge(options: "-c search_path=public")
    source_name = create_database("source")
    PG.connect(**options, dbname: source_name) do |pg|
      pg.exec(<<~SQL).clear
        CREATE TYPE check_mood AS ENUM ('ok', 'sad');
        CREATE DOMAIN check_id AS int CONSTRAINT positive CHECK (VALUE > 0);
      SQL
    end
    target_name = create_database("target", template: source_name)
    source, target = [source_name, target_name].map { |name| connect(options.merge(dbname: name)) }
    target.pg.exec(<<~SQL).clear
      DROP TYPE check_mood;
      CREATE TYPE check_mood AS ENUM ('ok', 'sad');
      ALTER DOMAIN check_id DROP CONSTRAINT positive;
      ALTER DOMAIN check_id ADD CHECK (VALUE < 0);
    SQL
    assert_equal source.catalog("SELECT 'check_id'::regtype::oid"), target.catalog("SELECT 'check_id'::regtype::oid")
    refute_equal source.catalog("SELECT 'check_mood'::regtype::oid"), target.catalog("SELECT 'check_mood'::regtype::oid")

    q = queries do
      const_set(:Domain, value("SELECT 1 AS n WHERE :id::check_id IS NOT NULL"))
      const_set(:Enum, value("SELECT 1 AS n WHERE :mood::check_mood IS NOT NULL"))
    end
    q::Domain.compile!(source)
    q::Enum.compile!(source)

    row = check_json(target, q::Domain)
    assert_equal "fail", row.fetch("status")
    assert_match(/expected \(:id public\.check_id .*database-local OID .*got \(:id public\.check_id .*database-local OID/, row.fetch("message"))
    row = check_json(target, q::Enum)
    assert_equal ["ok", [{ "name" => "mood", "type" => "check_mood" }]], row.values_at("status", "params")
  end

  private

  def check_json(connection, query)
    JSON.parse(Qsql::Check.json(Qsql::Check.run(connection, [query], strict: true))).fetch(0)
  end

  def connect(options = db.pg.conninfo_hash.compact)
    pg = PG.connect(options)
    @connections << pg
    Qsql.connect(pg)
  end

  def items(columns)
    connect.tap do |connection|
      connection.catalog("BEGIN") if pooled? # Pin the backend holding the temp table.
      connection.catalog("CREATE TEMP TABLE check_items (#{columns})")
    end
  end

  def track_describes(connection, &after_describe)
    clears = {}
    connection.define_singleton_method(:describe) do |sql|
      super(sql).tap do |described|
        clears[described] = 0
        described.define_singleton_method(:clear) do
          clears[self] += 1
          super()
        end
        after_describe&.call
      end
    end
    clears
  end

  def create_database(suffix, template: "template0")
    name = "qsql_check_#{suffix}_#{Process.pid}_#{object_id}"
    db.pg.exec("CREATE DATABASE #{name} TEMPLATE #{template}").clear
    @databases << name
    name
  rescue PG::InsufficientPrivilege
    skip "cross-database regression needs CREATEDB"
  end
end
