# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "qsql"
require_relative "../examples/forum"
require_relative "../examples/seed"

# Needs a PostgreSQL: eval "$(bin/pg start)" or set DATABASE_URL.
# Everything happens in a schema called qsql_test. Nothing outside it is touched.
connect = -> { ENV["DATABASE_URL"] ? PG.connect(ENV["DATABASE_URL"]) : PG.connect }
ENV["PGOPTIONS"] = Forum.seed(connect.(), schema: "qsql_test", users: 50, topics: 200, posts_per_topic: 5)
setup = connect.()
setup.exec("SET client_min_messages = warning; DROP TYPE IF EXISTS mood CASCADE; CREATE TYPE mood AS ENUM ('ok', 'sad')")
setup.close
DB = Qsql.connect(connect.())
DB.pg.exec("SET client_min_messages = warning")
DB.pg.exec("SELECT current_schema()").getvalue(0, 0) == "qsql_test" or abort "tests must run in the qsql_test schema"

class QsqlTest < Minitest::Test
  def db = DB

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
