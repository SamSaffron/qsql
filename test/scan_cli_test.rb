# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "tmpdir"

class ScanCliTest < QsqlTest
  def json(code, *args)
    out = StringIO.new
    assert_equal code, Qsql::CLI.run([*args, "--json"], out:), out.string
    JSON.parse(out.string)
  end

  def test_all_paths_are_parse_only_and_scoped_even_with_live_queries_of_the_same_name
    before = Qsql.queries
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), <<~'RUBY')
        raise 'do not load a'
        module Forum
          extend ::Qsql::Queries
          LatestTopics = value('SELECT :needle::int AS n')
        end
      RUBY
      File.write(File.join(dir, "b.rb"), <<~'RUBY')
        raise 'do not load b'
        class MissingScanHost < MissingBase
          module SQL
            extend ::Qsql::Queries
            Rows = many('SELECT id FROM topics /*filter*/')
            Rows.optional(:mine, filter: 'WHERE user_id = :id')
          end
        end
      RUBY
      paths = Dir[File.join(dir, "*.rb")].sort
      list = json(0, "list", "--scan", *paths)
      assert_equal %w[Forum::LatestTopics MissingScanHost::SQL::Rows], list.fetch("queries").map { |q| q["name"] }
      assert_equal ["needle"], list["queries"][0]["binds"]
      assert_equal({ "mine" => ["filter"] }, list["queries"][1]["parts"])
      assert_equal list, json(0, "list", "--scan", dir)
      show = json(0, "show", "::Forum::LatestTopics", "--scan", "--sql-only", *paths)
      assert_equal "/* Forum::LatestTopics */ SELECT $1::int AS n", show["sql"]
      missing = json(1, "show", "--scan", "--sql-only", "Forum::LatestTopics", paths.last)
      assert_includes missing.dig("error", "message"), "no scanned query"
      shown = json(0, "show", "--scan", "MissingScanHost::SQL::Rows[mine]", dir)
      assert_equal "int4", shown["params"].first["type"]
      assert_equal ["id"], shown["columns"].map { |c| c["name"] }
      results = json(0, "check", "--scan", "--strict", "--static-sql", *paths)
      assert_equal %w[Forum::LatestTopics MissingScanHost::SQL::Rows MissingScanHost::SQL::Rows[mine]], results.map { |q| q["name"] }
      impact = json(0, "affected", "--scan", "--table", "topics", dir)
      assert_equal results.drop(1).map { |r| r.slice("name", "location") }, impact.fetch("matches")
      assert_empty impact["errors"]
      refute Object.const_defined?(:MissingScanHost, false)
      assert_equal before, Qsql.queries
      assert_empty paths & $LOADED_FEATURES
    end
  end

  def test_all_variants_match_runtime_declarations_byte_for_byte
    before = Qsql.queries
    Dir.mktmpdir do |dir|
      path = File.join(dir, "report.rb")
      source = <<~'RUBY'
        module ScanParity
          module SQL
            extend ::Qsql::Queries
            Read = many <<~SQL
              SELECT t.id, 'caf\u00e9 ☕' AS label
              FROM topics t /*join*/
              WHERE t.id > :min /*filter*/ /*author*/
              ORDER BY t.id LIMIT :limit
            SQL
            Read.optional :user, join: 'JOIN users u ON u.id = t.user_id', filter: 'AND u.id = :id'
            Read.optional :author, "AND t.user_id = :id"
            Read.custom_plan
          end
        end
      RUBY
      File.binwrite(path, source.sub("FROM topics", "\tFROM topics").gsub("\n", "\r\n"))
      scanned = json(0, "check", "--scan", "--strict", path)
      assert_equal 4, scanned.size
      assert_equal scanned, json(0, "check", "--strict", path)
      assert_equal json(0, "list", path), json(0, "list", "--scan", path)
      scanned.each do |r|
        args = ["show", "--sql-only", r["name"], path]
        assert_equal json(0, *args), json(0, "--scan", *args)
      end
    end
  ensure
    Qsql.replace_queries(before)
    Object.send(:remove_const, :ScanParity) if Object.const_defined?(:ScanParity, false)
  end

  def test_scan_errors_discard_all_declarations_before_connecting
    Dir.mktmpdir do |dir|
      good = File.join(dir, "a.rb")
      bad = File.join(dir, "b.rb")
      File.write(good, "raise; module Safe; extend Qsql::Queries; Q = value('SELECT 1 AS n'); end")
      File.write(bad, 'raise; module Bad; extend Qsql::Queries; Q = value("#{run_me}"); end')
      args = ["--scan", "--database", "invalid_connection_option=1", dir]
      result = json(1, "check", *args)
      assert_match(/b\.rb:1$/, result.first["location"])
      assert_includes result.first["message"], "literal SQL"
      assert_equal result, json(1, "show", "Safe::Q", *args).dig("error", "errors")
      assert_equal result, json(1, "affected", "--table", "topics", *args).fetch("errors")
      assert_empty json(1, "list", "--scan", dir)["queries"]
      File.write(bad, File.read(good))
      assert json(1, "check", *args).any? { |r| r["message"].include?("duplicate query Safe::Q") }
      File.write(bad, "class Broken")
      assert_includes json(1, "check", *args).first["message"], "syntax error"
    end
  end

  def test_scan_paths_and_coverage
    Dir.mktmpdir do |dir|
      file = File.join(dir, "host.rb")
      File.write(file, "raise 'not a query'")
      assert_equal "empty", json(1, "check", "--scan", "--strict", dir).first["coverage"]
      link = File.join(dir, "alias.rb")
      File.symlink(file, link)
      [[file, file], [dir], [file, link], [dir, file]].each do |paths|
        assert_includes json(1, "list", "--scan", *paths)["errors"].first["message"], "duplicate scan input"
      end
      ["missing.rb", "host.txt"].each do |name|
        refute_empty json(1, "list", "--scan", File.join(dir, name))["errors"]
      end
    end
  end
end
