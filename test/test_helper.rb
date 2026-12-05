# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "qsql"
require_relative "../examples/forum"
require_relative "../examples/seed"

# Tests need a PostgreSQL they may wipe: eval "$(bin/pg start)" or set DATABASE_URL.
PG_CONNECTION = ENV["DATABASE_URL"] ? PG.connect(ENV["DATABASE_URL"]) : PG.connect
PG_CONNECTION.exec("SET client_min_messages = warning")
Forum.seed(PG_CONNECTION, users: 50, topics: 200, posts_per_topic: 5)
DB = Q.connect(PG_CONNECTION)

class QTest < Minitest::Test
  def db = DB

  # Define throwaway queries without leaving them in the global registry.
  def queries(&block)
    before = Q.queries.dup
    mod = Module.new { extend Q::Queries }
    Object.const_set("T#{mod.object_id}", mod)
    mod.module_eval(&block)
    mod
  ensure
    Q.queries.replace(before)
  end
end
