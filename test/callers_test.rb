# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "json"
require "minitest/autorun"
require "open3"
require "qsql/cli"
require "stringio"
require "tmpdir"

class CallersTest < Minitest::Test
  def run_cli(*args)
    out = StringIO.new
    [Qsql::CLI.run(args, out: out), out.string]
  end

  def with_files(files)
    Dir.mktmpdir do |dir|
      files.each do |rel, content|
        path = File.join(dir, rel)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
      end
      yield dir
    end
  end

  def test_direct_calls_namespaces_variants_and_non_calls
    with_files("queries.rb" => <<~'RUBY', "app.rb" => <<~'RUBY') do |dir|
      module Forum
        extend Qsql::Queries
        LatestTopics = many("SELECT 1 /*in_category*/ /*by_author*/")
        LatestTopics.optional :in_category, "AND 1 = 1"
        LatestTopics.optional :by_author, "AND 2 = 2"
        LatestTopics.row { def unread? = false }
        LatestTopics.has_many :tags, TagNames, foreign_key: :id
        TopicList = LatestTopics.with(:tags)
      end
    RUBY
      # Forum::LatestTopics.call(db) in comment
      TEXT = "Forum::LatestTopics.call(db)"
      module Forum
        def self.quick(db) = self::LatestTopics.(db, viewer: 1, limit: 5)
        class Feed
          def load(db, parts)
            LatestTopics.call(db, viewer: 1, limit: 10)
            ::Forum::LatestTopics.variant(:in_category).call(db, viewer: 1, category_id: 2, limit: 5)
            LatestTopics.variant(:by_author, :in_category).with(:tags).call(db, viewer: 1)
            LatestTopics.variant(*parts).call(db, viewer: 1)
            LatestTopics.compile!(db)
          end
        end
      end
      class Forum::Compact
        def nope(db)
          LatestTopics.call(db) # Ruby lexical nesting does not include Forum here
        end
      end
    RUBY
      code, out = run_cli("callers", "--json", "Forum::LatestTopics", dir)
      assert_equal 0, code, out
      data = JSON.parse(out)
      assert_equal "Forum::LatestTopics", data["target"]
      assert_equal 2, data["files_scanned"]
      rows = data["callers"].map { |c| [File.basename(c["file"]), c["line"], c["certainty"], c["kind"], c["variant"], c["reason"]] }
      assert_equal [
        ["app.rb", 4, "certain", "call", nil, nil],
        ["app.rb", 7, "certain", "call", nil, nil],
        ["app.rb", 8, "certain", "call", ["in_category"], nil],
        ["app.rb", 9, "certain", "call", %w[by_author in_category], nil],
        ["app.rb", 10, "uncertain", "call", nil, "dynamic variant arguments"],
        ["queries.rb", 8, "uncertain", "reference", nil, "referenced without direct .call"]
      ], rows

      code, out = run_cli("callers", "--json", "Forum::LatestTopics[in_category]", dir)
      assert_equal 0, code, out
      variant_rows = JSON.parse(out)["callers"].map { |c| [File.basename(c["file"]), c["line"], c["certainty"], c["variant"], c["reason"]] }
      assert_equal [
        ["app.rb", 8, "certain", ["in_category"], nil],
        ["app.rb", 10, "uncertain", nil, "dynamic variant arguments"]
      ], variant_rows

      code, out = run_cli("callers", "--json", "Forum::LatestTopics[by_author, in_category]", dir)
      assert_equal 0, code, out
      both = JSON.parse(out)
      assert_equal "Forum::LatestTopics[by_author,in_category]", both["target"]
      assert_equal [9, 10], both["callers"].map { |c| c["line"] }
    end
  end

  def test_static_subquery_imports_are_distinct_from_calls
    with_files("report.rb" => <<~'RUBY') do |dir|
      module Report
        extend ::Qsql::Queries
        subquery :visible, ::Feed::Visible
        subquery :recent, ::Feed::Visible.variant(:recent), binds: { viewer: :owner }
        Related = many "SELECT id FROM topics WHERE id IN ({visible})"
      end
    RUBY
      code, out = run_cli("callers", "--json", "Feed::Visible", dir)
      assert_equal 0, code, out
      assert_equal [[3, "subquery", nil], [4, "subquery", ["recent"]]],
                   JSON.parse(out)["callers"].map { |c| c.values_at("line", "kind", "variant") }
      code, out = run_cli("callers", "--json", "Feed::Visible[recent]", dir)
      assert_equal 0, code, out
      assert_equal [4], JSON.parse(out)["callers"].map { |c| c["line"] }
    end
  end

  def test_build_is_a_base_reference_not_an_execution
    with_files("app.rb" => <<~'RUBY') do |dir|
      module Forum
        q = LatestTopics.build(viewer: LatestTopics.call(db))
        q.use(:in_category, category_id: LatestTopics.variant(:in_category).call(db))
        q.resolve
        q.call(db)
        LatestTopics.build.call(db)
      end
    RUBY
      code, out = run_cli("callers", "--json", "Forum::LatestTopics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal [[2, "build"], [2, "call"], [3, "call"], [6, "build"]], rows.map { |c| c.values_at("line", "kind") }
      assert rows.all? { |c| c["certainty"] == "certain" }

      code, out = run_cli("callers", "--json", "Forum::LatestTopics[in_category]", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal [
        [2, "build", "uncertain", nil],
        [3, "use", "uncertain", ["in_category"]],
        [3, "call", "certain", ["in_category"]],
        [6, "build", "uncertain", nil]
      ], rows.map { |c| c.values_at("line", "kind", "certainty", "variant") }
      assert_includes rows.first["reason"], "selection"
    end
  end

  def test_helper_use_requires_matching_build_in_scanned_inputs
    with_files("helper.rb" => <<~'RUBY', "service.rb" => "Forum::LatestTopics.build\n") do |dir|
      def filter(q, part)
        q.use(:in_category)
        q.use(:other)
        q.use(part)
        q.use("in_category")
        use(:in_category)
        Other.build.use(:in_category)
        Forum::LatestTopics.variant(:in_category, :by_author).call(db)
      end
    RUBY
      target = "Forum::LatestTopics[in_category,by_author]"
      code, out = run_cli("callers", "--json", target, File.join(dir, "helper.rb"))
      assert_equal 0, code, out
      assert_equal ["call"], JSON.parse(out)["callers"].map { |c| c["kind"] }

      code, out = run_cli("callers", "--json", target, dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal [[2, "use"], [8, "call"], [1, "build"]], rows.map { |c| c.values_at("line", "kind") }
      assert_equal "uncertain", rows.first["certainty"]
      assert_includes rows.first["reason"], "receiver unknown"
    end
  end

  def test_chained_use_distinguishes_a_named_build_from_helper_receivers
    with_files("chain.rb" => <<~'RUBY') do |dir|
      Forum::LatestTopics.build.use(:other)
        .use(:by_author).call(db)
      Other.build.use(:by_author)
      def filter(q) = q.use(:other).use(:by_author)
    RUBY
      code, out = run_cli("callers", "--json", "Forum::LatestTopics[by_author]", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal %w[build use use], rows.map { |c| c["kind"] }.sort
      assert rows.all? { |c| c["certainty"] == "uncertain" }
      uses = rows.select { |c| c["kind"] == "use" }
      assert_equal [2, 4], uses.map { |c| c["line"] }
      assert_includes uses.first["reason"], "final variant"
      assert_includes uses.last["reason"], "receiver unknown"
    end
  end

  def test_pipelines_and_dynamic_or_uncertain_calls
    with_files("svc.rb" => <<~'RUBY') do |dir|
      def batch(db, helper_pipe, mod, name, meth, extra)
        db.pipeline do |p|
          p.call(Forum::LatestTopics, viewer: 1, limit: 5)
          p.call(Forum::LatestTopics.variant(:in_category), viewer: 1, category_id: 2, limit: 5)
          p.call(Forum::LatestTopics.variant(:by_author, *extra), viewer: 1)
        end
        db.pipeline { _1.call(Forum::LatestTopics, viewer: 1, limit: 1) }
        helper_pipe.call(Forum::LatestTopics, viewer: 1)
        Forum::LatestTopics.public_send(:call, db, viewer: 1)
        Forum::LatestTopics.public_send(meth, db)
        Forum.const_get(:LatestTopics).call(db, viewer: 1)
        Forum.const_get(name).call(db, viewer: 1)
        mod::LatestTopics.call(db, viewer: 1)
        run_helper(Forum::LatestTopics, db)
      end
    RUBY
      code, out = run_cli("callers", "--json", "Forum::LatestTopics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"].map { |c| [c["line"], c["certainty"], c["kind"], c["variant"], c["reason"]] }
      assert_equal [
        [3, "certain", "pipeline", nil, nil],
        [4, "certain", "pipeline", ["in_category"], nil],
        [5, "uncertain", "pipeline", ["by_author"], "dynamic variant arguments"],
        [7, "certain", "pipeline", nil, nil],
        [8, "uncertain", "pipeline", nil, "passed to .call on unknown receiver (possible pipeline)"],
        [9, "certain", "call", nil, nil],
        [10, "uncertain", "dynamic", nil, "dynamic dispatch via public_send"],
        [11, "certain", "call", nil, nil],
        [12, "uncertain", "dynamic", nil, "dynamic constant lookup on Forum via const_get"],
        [13, "uncertain", "dynamic", nil, "dynamic namespace receiver for ::LatestTopics"],
        [14, "uncertain", "reference", nil, "referenced without direct .call"]
      ], rows

      # Incompatible static part in dynamic variant (:by_author, *extra) is excluded for [in_category].
      code, out = run_cli("callers", "--json", "Forum::LatestTopics[in_category]", dir)
      assert_equal 0, code, out
      lines = JSON.parse(out)["callers"].map { |c| c["line"] }
      assert_includes lines, 4
      refute_includes lines, 5
    end
  end

  def test_facade_is_opt_in_and_matches_static_paths_and_variants_only
    with_files("app.rb" => <<~'RUBY') do |dir|
      module App
        DB.call(Forum::Topics, **binds)
        ::App::DB.call(Forum::Topics.variant(:mine), owner: DB.call(Forum::Topics))
        App::DB.call(Forum::Topics.variant(*parts))
        ::DB.call(Forum::Topics)
        Other::DB.call(Forum::Topics)
        source::DB.call(Forum::Topics)
        App.const_get(name).call(Forum::Topics)
        DB.call(choose ? Forum::Topics : Other)
      end
    RUBY
      code, out = run_cli("callers", "--json", "Forum::Topics", dir)
      assert_equal 0, code, out
      assert_equal 0, JSON.parse(out).dig("summary", "certain")

      args = ["callers", "--json", "--facade", "::App::DB"]
      code, out = run_cli(*args, "Forum::Topics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal [
        [2, "certain", "call"], [3, "certain", "call"], [3, "certain", "call"],
        [4, "uncertain", "call"], [5, "uncertain", "pipeline"], [6, "uncertain", "pipeline"],
        [7, "uncertain", "pipeline"], [8, "uncertain", "pipeline"], [9, "uncertain", "reference"]
      ], rows.map { |c| c.values_at("line", "certainty", "kind") }
      code, out = run_cli(*args, "Forum::Topics[mine]", dir)
      assert_equal 0, code, out
      assert_equal [[3, ["mine"], nil], [4, nil, "dynamic variant arguments"]],
                   JSON.parse(out)["callers"].map { |c| c.values_at("line", "variant", "reason") }
    end
  end

  def test_multiline_facade_hits_point_to_the_query_not_a_bare_receiver
    with_files("app.rb" => <<~'RUBY') do |dir|
      DB
        .call(Forum::Topics, viewer:)
        .count(&:visible?)
      DB.call(
        Forum::Topics,
        viewer:,
      )
    RUBY
      code, out = run_cli("callers", "--facade", "DB", "--json", "Forum::Topics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal [[2, ".call(Forum::Topics, viewer:)"], [5, "Forum::Topics,"]],
                   rows.map { |c| c.values_at("line", "source") }
    end
  end

  def test_facade_pipeline_tracks_block_bindings_not_just_parameter_names
    with_files("app.rb" => <<~'RUBY') do |dir|
      def batch(db)
        DB.pipeline { |p| [p.call(Topics, **binds), p.call(Topics.variant(:mine))] }
        ::DB.pipeline do |p|
          items.each { p.call(Topics) }
          items.each { |p| p.call(Topics) }
          ->(p) { p.call(Topics) }
        end
        db.pipeline { _1.call(Topics) }
        Other.pipeline { |p| p.call(Topics) }
        lookup(name).pipeline { |p| p.call(Topics) }
        p.call(Topics)
      end
    RUBY
      code, out = run_cli("callers", "--facade", "DB", "--json", "Topics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert rows.all? { |c| c["kind"] == "pipeline" }
      assert_equal [2, 2, 4, 8], rows.select { |c| c["certainty"] == "certain" }.map { |c| c["line"] }
      assert_equal [5, 6, 9, 10, 11], rows.select { |c| c["certainty"] == "uncertain" }.map { |c| c["line"] }
    end
  end

  def test_unprepared_pipeline_views_and_custom_plan_declarations_in_callers
    with_files("queries.rb" => <<~'RUBY', "svc.rb" => <<~'RUBY') do |dir|
      module Forum
        extend Qsql::Queries
        Topics = many("SELECT 1 /*mine*/")
        Topics.optional :mine, "AND true"
        Topics.custom_plan :mine
      end
    RUBY
      def batch(db)
        db.pipeline do |p|
          p.unprepared.call(Forum::Topics)
          items.each { |p| p.unprepared.call(Forum::Topics) }
        end
        db.unprepared.pipeline { _1.unprepared.call(Forum::Topics.variant(:mine)) }
        DB.unprepared.pipeline { |p| p.unprepared.call(Forum::Topics) }
        Other.unprepared.pipeline { |p| p.unprepared.call(Forum::Topics) }
      end
    RUBY
      code, out = run_cli("callers", "--facade", "DB", "--json", "Forum::Topics", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"].map { |c| [File.basename(c["file"]), c["line"], c["certainty"], c["kind"], c["variant"]] }
      assert_equal [
        ["svc.rb", 3, "certain", "pipeline", nil],
        ["svc.rb", 4, "uncertain", "pipeline", nil],
        ["svc.rb", 6, "certain", "pipeline", ["mine"]],
        ["svc.rb", 7, "certain", "pipeline", nil],
        ["svc.rb", 8, "uncertain", "pipeline", nil]
      ], rows
    end
  end

  def test_facade_invocations_distinguish_execution_from_construction
    with_files("app.rb" => <<~'RUBY') do |dir|
      q = Topics.build(owner:)
      q.use(:mine) if mine?
      result = DB.call(q)
      DB.call(Topics.build.use(:mine))
      q = Topics.build
      q = Other.build
      DB.call(q)
      DB.call(unrelated)
      DB.call(Other.build)
    RUBY
      args = ["callers", "--facade", "DB", "--json"]
      code, out = run_cli(*args, "Topics", dir)
      assert_equal 0, code, out
      assert_equal [
        [1, "build", "certain"], [3, "call", "uncertain"], [4, "call", "certain"],
        [4, "build", "certain"], [5, "build", "certain"]
      ], JSON.parse(out)["callers"].map { |c| c.values_at("line", "kind", "certainty") }
      code, out = run_cli(*args, "Topics[mine]", dir)
      assert_equal 0, code, out
      rows = JSON.parse(out)["callers"]
      assert_equal %w[build use call call build use build], rows.map { |c| c["kind"] }
      assert rows.all? { |c| c["certainty"] == "uncertain" }
    end
  end

  def test_facade_requires_a_constant_and_is_only_for_callers
    code, out = run_cli("callers", "--facade", "DB.call", "Topics", "examples/forum.rb")
    assert_equal 1, code
    assert_includes out, "invalid facade constant"
    code, out = run_cli("check", "--facade", "DB", "examples/forum.rb")
    assert_equal 2, code
    assert_includes out, "--facade is only for callers"
  end

  def test_offline_never_loads_scanned_files_and_formats_text
    with_files("danger.rb" => <<~'RUBY') do |dir|
      File.write(File.join(__dir__, "executed"), "boom")
      raise "scanned file must never be loaded"
      Forum::UserById.call(db, id: 7)
    RUBY
      env = { "DATABASE_URL" => "postgres://invalid.invalid:1/nope", "PGHOST" => "/nonexistent" }
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-Ilib", "exe/qsql", "callers", "Forum::UserById", dir)
      assert_empty stderr
      assert_equal 0, status.exitstatus, stdout
      refute File.exist?(File.join(dir, "executed"))
      assert_includes stdout, "certain   call"
      assert_includes stdout, "danger.rb:3"
      assert_includes stdout, "1 certain, 0 uncertain (1 file scanned)"
    end
  end

  def test_errors_and_cli_validation
    with_files("broken.rb" => "def oops(\n") do |dir|
      missing = File.join(dir, "missing.rb")
      code, out = run_cli("callers", "Forum::UserById", dir, missing)
      assert_equal 1, code
      assert_includes out, "syntax error"
      assert_includes out, "No such file or directory"
      assert_includes out, "2 errors"

      code, out = run_cli("callers", "--json", "Forum::UserById", dir)
      assert_equal 1, code
      assert_equal 1, JSON.parse(out)["errors"].size
    end

    code, out = run_cli("callers", "not_a_const", "examples/forum.rb")
    assert_equal 1, code
    assert_includes out, "invalid query name"

    code, out = run_cli("callers", "Forum::UserById[]", "examples/forum.rb")
    assert_equal 1, code
    assert_includes out, "invalid variant parts"

    code, out = run_cli("callers", "--strict", "Forum::UserById", "examples/forum.rb")
    assert_equal 2, code
    assert_includes out, "--strict is not supported for callers"

    code, out = run_cli("callers", "Forum::UserById")
    assert_equal 2, code
    assert_includes out, "qsql callers NAME"
  end
end
