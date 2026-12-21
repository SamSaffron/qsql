# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "open3"
require "tmpdir"

class ShowJsonTest < QsqlTest
  HYDRATION_QUERIES = "test/fixtures/audit_hydration_queries.rb"

  def cli(*args, **env)
    defaults = { "QSQL_CHECK_STRICT" => nil, "QSQL_MAX_VARIANTS" => nil, "QSQL_CHECK_LINT" => nil, "QSQL_CHECK_STATIC_SQL" => nil }
    stdout, stderr, status = Open3.capture3(defaults.merge(env), RbConfig.ruby, "-Ilib", "exe/qsql", *args)
    assert_empty stderr
    [status.exitstatus, stdout]
  end

  def show_json(*args, **env)
    code, out = cli("show", "--json", *args, **env)
    [code, JSON.parse(out)]
  end

  def test_live_statement_variant_custom_plan_and_writes
    code, data = show_json("Forum::LatestTopics[in_category]", "examples/forum.rb")
    assert_equal 0, code
    assert_equal %w[statement Forum::LatestTopics[in_category] ok Forum::LatestTopics many prepared],
      data.values_at("kind", "name", "status", "query", "arity", "plan")
    assert_equal false, data["sql_only"]
    assert_equal ["in_category"], data["parts"]
    assert_equal true, data["planned"]
    assert_kind_of Numeric, data["cost"]
    assert_equal [
      { "name" => "viewer", "type" => "int4" },
      { "name" => "category_id", "type" => "int4" },
      { "name" => "limit", "type" => "int8" }
    ], data["params"]
    assert_equal [
      { "name" => "viewer", "position" => 1 },
      { "name" => "category_id", "position" => 2 },
      { "name" => "limit", "position" => 3 }
    ], data["binds"]
    assert_equal %w[id title category author highest_post_number last_read_post_number],
      data["columns"].map { |c| c["name"] }
    assert_equal false, data["columns"].first["nullable"]
    assert_equal true, data["columns"].last["nullable"]
    assert_includes data["sql"], "AND t.category_id = $2"
    assert_includes data["row_source"], "Class.new(Qsql::Row)"
    refute data.key?("error")

    code, custom = show_json("Forum::TopicPosts", "examples/forum.rb")
    assert_equal 0, code
    assert_equal "custom", custom["plan"]
    assert_equal [], custom["parts"]

    code, write_val = show_json("Forum::MarkRead", "examples/forum.rb")
    assert_equal 0, code
    assert_equal %w[value INSERT], write_val.values_at("arity", "writes")
    refute write_val.key?("row_source")

    code, exec_stmt = show_json("Forum::RenameUser", "examples/forum.rb")
    assert_equal 0, code
    assert_equal %w[exec UPDATE], exec_stmt.values_at("arity", "writes")
    assert_equal [], exec_stmt["columns"]
  end

  def test_sql_only_statement_without_database_connection
    Dir.mktmpdir do |dir|
      file = File.join(dir, "offline.rb")
      File.write(file, <<~'RUBY')
        def PG.connect(*) = raise("PG.connect was called for --sql-only")
        module OfflineJson
          extend Qsql::Queries
          Items = many("SELECT id FROM missing_table WHERE id = ANY(:ids) /*extra*/ /*skewed*/").skip_if_empty(:ids).index_by(:id)
          Items.optional :extra, "AND org_id = :org_id"
          Items.optional :skewed, "AND tag = :tag"
          Items.custom_plan :skewed
          DeleteItem = exec("DELETE FROM missing_table WHERE id = :id")
          Broken = value("SELECT $1")
        end
      RUBY

      code, data = show_json("--sql-only", "OfflineJson::Items[extra]", file, "DATABASE_URL" => "host=/missing-socket")
      assert_equal 0, code
      assert_equal %w[statement OfflineJson::Items[extra] ok OfflineJson::Items many prepared],
        data.values_at("kind", "name", "status", "query", "arity", "plan")
      assert_equal true, data["sql_only"]
      assert_equal ["extra"], data["parts"]
      assert_equal %w[index id], data["keyed"]
      assert_equal "ids", data["skip_if_empty"]
      assert_equal [
        { "name" => "ids", "position" => 1 },
        { "name" => "org_id", "position" => 2 }
      ], data["binds"]
      assert_equal "/* OfflineJson::Items[extra] */ SELECT id FROM missing_table WHERE id = ANY($1) AND org_id = $2 ", data["sql"]
      %w[params columns cost planned row_source error].each { |k| refute data.key?(k), "unexpected key #{k}" }

      code, skewed = show_json("--sql-only", "OfflineJson::Items[extra,skewed]", file, "DATABASE_URL" => "host=/missing-socket")
      assert_equal 0, code
      assert_equal "custom", skewed["plan"]

      code, del = show_json("--sql-only", "OfflineJson::DeleteItem", file)
      assert_equal 0, code
      assert_equal "DELETE", del["writes"]

      code, broken = show_json("--sql-only", "OfflineJson::Broken", file)
      assert_equal 1, code
      assert_equal %w[statement OfflineJson::Broken fail], broken.values_at("kind", "name", "status")
      assert_equal true, broken["sql_only"]
      assert_equal "definition_error", broken.dig("error", "code")
      assert_includes broken.dig("error", "message"), "found $1; use :named binds only"
    end
  end

  def test_plan_live_and_sql_only_with_forwarded_binds_and_pluck
    code, live = show_json("Forum::TopicListInCategory", "examples/forum.rb")
    assert_equal 0, code
    assert_equal %w[plan Forum::TopicListInCategory ok], live.values_at("kind", "name", "status")
    assert_equal false, live["sql_only"]
    assert_equal "Forum::LatestTopics[in_category]", live.dig("parent", "name")
    assert_equal 1, live["associations"].size
    tags = live["associations"].first
    assert_equal %w[tags id topic_id topic_ids name], tags.values_at("name", "key", "foreign_key", "bind", "pluck")
    assert_equal [], tags["forwarded"]
    assert_equal "Forum::TagNames", tags.dig("child", "name")
    assert_includes tags.dig("child", "row_source"), "Class.new(Qsql::Row)"

    Dir.mktmpdir do |dir|
      file = File.join(dir, "family.rb")
      File.write(file, <<~RUBY)
        module PlanJson
          extend Qsql::Queries
          Parents = many("SELECT :limit::int AS id")
          Children = many("SELECT unnest(:ids::int[]) AS parent_id LIMIT :limit /*ordered*/").skip_if_empty(:ids)
          Children.optional(:ordered, "OFFSET 0")
          Omitted = many("SELECT missing_column")
          Parents.has_many :children, Children, foreign_key: :parent_id
          Parents.has_many :ordered, Children.variant(:ordered), foreign_key: :parent_id, bind: :ids
          Parents.has_many :unloaded, Omitted, foreign_key: :parent_id
          Listed = Parents.with(:children, :ordered)
        end
      RUBY

      code, plan = show_json("PlanJson::Listed", file)
      assert_equal 0, code
      assert_equal %w[children ordered], plan["associations"].map { |a| a["name"] }
      assert_equal %w[ids ids], plan["associations"].map { |a| a["bind"] }
      assert_equal [["limit"], ["limit"]], plan["associations"].map { |a| a["forwarded"] }
      assert_equal "ids", plan["associations"].first.dig("child", "skip_if_empty")

      code, offline = show_json("--sql-only", "PlanJson::Listed", file, "DATABASE_URL" => "host=/missing-socket")
      assert_equal 0, code
      assert_equal true, offline["sql_only"]
      assert_equal [nil, "ids"], offline["associations"].map { |a| a["bind"] }
      assert_equal [nil, nil], offline["associations"].map { |a| a["forwarded"] }
      refute offline["parent"].key?("params")
      refute offline["associations"].first["child"].key?("columns")
    end
  end

  def test_hydration_and_projection_live_and_sql_only_without_loading_models
    code, hyd = show_json("AuditHydrationQueries::WithPosts", HYDRATION_QUERIES)
    assert_equal 0, code
    assert_equal %w[hydration AuditHydrationQueries::WithPosts ok AuditHydrationQueries::Topic],
      hyd.values_at("kind", "name", "status", "model")
    assert_equal false, hyd["sql_only"]
    assert_equal({ "id" => "topic_key" }, hyd["columns"])
    assert_equal [
      { "qsql" => "selected_posts", "rails" => "posts", "columns" => { "id" => "post_id", "topic_id" => "fk" } },
      { "qsql" => "featured_posts", "rails" => "featured", "columns" => {} }
    ], hyd["association_mappings"]
    assert_equal "plan", hyd.dig("source", "kind")
    assert_equal "AuditHydrationQueries::Topics[limited]", hyd.dig("source", "parent", "name")
    assert_equal %w[topic_ids topic_ids], hyd.dig("source", "associations").map { |a| a["bind"] }

    code, hyd_off = show_json("--sql-only", "AuditHydrationQueries::WithPosts", HYDRATION_QUERIES,
      "DATABASE_URL" => "host=/missing-socket")
    assert_equal 0, code
    assert_equal true, hyd_off["sql_only"]
    assert_equal hyd["association_mappings"], hyd_off["association_mappings"]
    assert_equal [nil, nil], hyd_off.dig("source", "associations").map { |a| a["forwarded"] }

    code, one_hyd = show_json("AuditHydrationQueries::OneTopic", HYDRATION_QUERIES)
    assert_equal 0, code
    assert_equal %w[hydration AuditHydrationQueries::OneTopic ok ::AuditHydrationQueries::Topic],
      one_hyd.values_at("kind", "name", "status", "model")
    assert_equal({}, one_hyd["columns"])
    assert_equal [], one_hyd["association_mappings"]
    assert_equal "statement", one_hyd.dig("source", "kind")
    assert_equal "AuditHydrationQueries::ById", one_hyd.dig("source", "name")

    Dir.mktmpdir do |dir|
      file = File.join(dir, "projection.rb")
      File.write(file, <<~RUBY)
        require "qsql"
        module ProjectionJson
          extend Qsql::Queries
          autoload :Item, #{File.expand_path("test/fixtures/model_must_not_load").inspect}
          Related = many("SELECT :id::int AS item_key").index_by(:item_key)
          Records = Qsql::Rails.project(Related, "ProjectionJson::Item", columns: { id: :item_key })
        end
      RUBY

      code, proj = show_json("ProjectionJson::Records", file)
      assert_equal 0, code
      assert_equal %w[projection ProjectionJson::Records ok ProjectionJson::Item],
        proj.values_at("kind", "name", "status", "model")
      assert_equal({ "id" => "item_key" }, proj["columns"])
      refute proj.key?("association_mappings")
      assert_equal "statement", proj.dig("source", "kind")
      assert_equal %w[index item_key], proj.dig("source", "keyed")

      code, proj_off = show_json("--sql-only", "ProjectionJson::Records", file, "DATABASE_URL" => "host=/missing-socket")
      assert_equal 0, code
      assert_equal true, proj_off["sql_only"]
      assert_equal "ProjectionJson::Item", proj_off["model"]
      assert_equal [{ "name" => "id", "position" => 1 }], proj_off.dig("source", "binds")
    end
  end

  def test_utility_statement_and_live_failure_payloads
    q = queries do
      const_set(:Setting, value("SHOW work_mem"))
      const_set(:Broken, value("SELECT missing_column WHERE :id::int > 0"))
      const_set(:GoodParent, many("SELECT 1 AS id"))
      const_set(:BadChild, many("SELECT missing_col FROM missing_tbl WHERE 1 = ANY(:ids)"))
      self::GoodParent.has_many :bad_children, self::BadChild, foreign_key: :id
      const_set(:BrokenChildPlan, self::GoodParent.with(:bad_children))

      const_set(:WriteChild, many("DELETE FROM users WHERE id = ANY(:ids) RETURNING id"))
      self::GoodParent.has_many :write_children, self::WriteChild, foreign_key: :id
      const_set(:BadContractPlan, self::GoodParent.with(:write_children))
      const_set(:BadHydration, Qsql::Rails.hydrate(self::BadContractPlan, "MissingModel"))
    end

    out = StringIO.new
    assert_equal 0, Qsql::CLI.show(db, "Setting", out, q::Setting, json: true)
    setting = JSON.parse(out.string)
    assert_equal ["ok", false], setting.values_at("status", "planned")
    assert_includes setting["message"], "described, not planned"
    refute setting.key?("error")

    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "Broken", out, q::Broken, json: true)
    broken = JSON.parse(out.string)
    assert_equal %w[statement fail 42703], broken.values_at("kind", "status", "sqlstate")
    assert_equal %w[check_failed 42703], broken["error"].values_at("code", "sqlstate")
    assert_includes broken["sql"], "WHERE $1::int > 0"

    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "BrokenChildPlan", out, q::BrokenChildPlan, json: true)
    child_fail = JSON.parse(out.string)
    assert_equal %w[plan fail], child_fail.values_at("kind", "status")
    assert_equal "ok", child_fail.dig("parent", "status")
    assert_equal "fail", child_fail.dig("associations", 0, "child", "status")
    assert_nil child_fail.dig("associations", 0, "forwarded")
    assert_equal "check_failed", child_fail.dig("error", "code")

    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "BadHydration", out, q::BadHydration, json: true)
    contract = JSON.parse(out.string)
    assert_equal %w[hydration fail], contract.values_at("kind", "status")
    assert_equal "plan", contract.dig("source", "kind")
    assert_equal "fail", contract.dig("source", "status")
    assert_equal "ok", contract.dig("source", "parent", "status")
    assert_equal "ok", contract.dig("source", "associations", 0, "child", "status")
    assert_equal "definition_error", contract.dig("error", "code")
    assert_includes contract.dig("error", "message"), "classified as a write"
  end

  def test_stable_json_errors_for_load_resolution_and_connection_failures
    Dir.mktmpdir do |dir|
      missing = File.join(dir, "missing.rb")
      code, load_err = show_json("Forum::UserById", missing)
      assert_equal 1, code
      assert_equal %w[error fail load_error], [load_err["kind"], load_err["status"], load_err.dig("error", "code")]
      assert_equal [missing], load_err.dig("error", "errors").map { |e| e["location"] }

      code, not_found = show_json("Forum::Nope", "examples/forum.rb")
      assert_equal 1, code
      assert_equal %w[error Forum::Nope fail definition_error],
        [not_found["kind"], not_found["name"], not_found["status"], not_found.dig("error", "code")]
      assert_includes not_found.dig("error", "message"), "no query, plan or hydration named Forum::Nope"

      code, bad_part = show_json("Forum::LatestTopics[bogus]", "--sql-only", "examples/forum.rb")
      assert_equal 1, code
      assert_equal true, bad_part["sql_only"]
      assert_equal "definition_error", bad_part.dig("error", "code")
      assert_includes bad_part.dig("error", "message"), "unknown optional part :bogus"

      code, bad_const = show_json("AuditHydrationQueries::Foo", "--sql-only", HYDRATION_QUERIES)
      assert_equal 1, code
      assert_equal "definition_error", bad_const.dig("error", "code")
      assert_includes bad_const.dig("error", "message"), "is a Integer, not a qsql query"

      secret = "postgres://user:supersecret@127.0.0.1:1/nope"
      code, conn_err = show_json("Forum::UserById", "examples/forum.rb", "DATABASE_URL" => secret)
      assert_equal 1, code
      assert_equal %w[error fail connection_error], [conn_err["kind"], conn_err["status"], conn_err.dig("error", "code")]
      refute_includes conn_err.dig("error", "message"), "supersecret"
    end
  end

  def test_text_mode_and_cli_usage_errors_are_preserved
    code, text_out = cli("show", "--sql-only", "Forum::LatestTopics[in_category]", "examples/forum.rb")
    assert_equal 0, code
    assert_includes text_out, "Forum::LatestTopics[in_category]\n"
    assert_includes text_out, "binds: :viewer -> $1, :category_id -> $2, :limit -> $3"

    %w[--strict --static-sql].each do |flag|
      code, err_out = cli("show", "--json", flag, "Forum::UserById", "examples/forum.rb")
      assert_equal 2, code
      assert_includes err_out, "#{flag} is not supported by show"
    end

    code, missing_path = cli("show", "--json", "Forum::UserById")
    assert_equal 2, code
    assert_includes missing_path, "usage: qsql"
  end
end
