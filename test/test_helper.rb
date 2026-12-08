# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "qsql"
require_relative "../examples/forum"
require_relative "../examples/seed"

# Needs a PostgreSQL: eval "$(bin/pg start)" or set DATABASE_URL.
# Seed qsql_test. Rails and result-identity tests also use disposable schemas/databases.
require_relative "pgbouncer_helper"
connect = -> { ENV["DATABASE_URL"] ? PG.connect(ENV["DATABASE_URL"]) : PG.connect }
seeding = connect.()
ENV["PGOPTIONS"] = Forum.seed(seeding, schema: "qsql_test", users: 50, topics: 200, posts_per_topic: 5)
seeding.exec("SET client_min_messages = warning; DROP TYPE IF EXISTS mood CASCADE; CREATE TYPE mood AS ENUM ('ok', 'sad')").clear
if ENV["QSQL_TEST_PGBOUNCER"] && (url = TestPgBouncer.start(seeding))
  ENV["DATABASE_URL"] = url
  ENV["PGSSLMODE"] = "disable"
end
seeding.close
DB = Qsql.connect(connect.())
DB.pg.exec("SET client_min_messages = warning").clear
DB.pg.exec("SELECT current_schema()") { |result| result.getvalue(0, 0) == "qsql_test" } or abort "tests must run in the qsql_test schema"

class QsqlTest < Minitest::Test
  def db = DB
  def pooled? = !!TestPgBouncer.url

  # Define throwaway queries without leaving them in the global registry.
  def queries(&block)
    before = Qsql.queries.dup
    mod = Module.new { extend Qsql::Queries }
    Object.const_set("T#{mod.object_id}", mod)
    mod.module_eval(&block)
    mod
  ensure
    Qsql.queries.replace(before)
  end
end
