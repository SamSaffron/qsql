# frozen_string_literal: true

require_relative "test_helper"
require "qsql/cli"
require "open3"
require "tmpdir"

class AuditCliTest < QsqlTest
  HYDRATION_QUERIES = "test/fixtures/audit_hydration_queries.rb"

  # A fresh CLI process only sees definitions in its input files.
  def cli(*args, **env)
    defaults = { "QSQL_CHECK_STRICT" => nil, "QSQL_MAX_VARIANTS" => nil, "QSQL_CHECK_LINT" => nil, "QSQL_CHECK_STATIC_SQL" => nil }
    stdout, stderr, status = Open3.capture3(defaults.merge(env), RbConfig.ruby, "-Ilib", "exe/qsql", *args)
    assert_empty stderr
    [status.exitstatus, stdout]
  end

  def in_process(*args)
    out = StringIO.new
    [Qsql::CLI.run(args, out: out), out.string]
  end

  def test_checks_use_declaration_paths_not_the_registry_or_current_directory
    before = Qsql.queries
    Dir.mktmpdir do |root|
      Dir.mkdir(File.join(root, "a"))
      Dir.mkdir(File.join(root, "b"))
      Dir.chdir(File.join(root, "a")) do
        File.write("queries.rb", "module AuditA; extend Qsql::Queries; A = many('SELECT unnest(:ids::int[]) AS id'); end")
        require File.expand_path("queries.rb")
      end
      Dir.chdir(File.join(root, "b")) do
        File.write("queries.rb", "require_relative '../a/queries'")
        File.write("family.rb", <<~RUBY)
          require_relative '../a/queries'
          module AuditB
            extend Qsql::Queries
            B = many('SELECT 2 AS id')
            B.has_many :children, AuditA::A, foreign_key: :id
            List = B.with(:children)
          end
        RUBY
        code, out = in_process("check", "--strict", "--json", "queries.rb")
        assert_equal 1, code
        assert_equal ["empty"], JSON.parse(out).map { |r| r["coverage"] }
        2.times do
          code, out = in_process("check", "--strict", "--json", "family.rb", "../a/queries.rb")
          assert_equal 0, code, out
          assert_equal %w[AuditA::A AuditB::B], JSON.parse(out).map { |r| r["name"] }.sort
        end
        File.write("aliases.rb", "module AuditA; Outside = AuditB::List; end")
        require File.expand_path("aliases.rb")
        code, out = in_process("show", "AuditA::Outside", "family.rb")
        assert_equal 1, code
        assert_includes out, "no query, plan or hydration named AuditA::Outside"
        code, out = in_process("show", "AuditA::A", "family.rb")
        assert_equal 1, code
        assert_includes out, "no query, plan or hydration named AuditA::A"
        code, out = in_process("show", "::AuditB::List", "family.rb")
        assert_equal 0, code, out
        assert_includes out, "association children: AuditA::A"
      end
    end
  ensure
    Qsql.replace_queries(before)
    %i[AuditA AuditB].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
  end

  def test_rails_standalone_strict_empty_despite_preloaded_queries
    script = <<~RUBY
      require_relative "test/fixtures/rails_app/config/application"
      require_relative "examples/forum"
      require "qsql/rails/standalone_check"
      Rails.application.config.qsql.query_globs = []
      exit Qsql::Rails::StandaloneCheck.run(Rails.application, json: true)
    RUBY
    env = { "QSQL_CHECK_STRICT" => "1", "RAILS_ENV" => "development", "QSQL_RAILS_TEST_SCHEMA" => "qsql_test" }
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-Ilib", "-e", script)
    assert_empty err
    assert_equal 1, status.exitstatus
    assert_equal [["fail", "empty"]], JSON.parse(out).map { |r| r.values_at("status", "coverage") }
  end

  def test_empty_input_and_load_errors_are_not_clean_checks
    Dir.mktmpdir do |dir|
      [[], ["--strict"]].each do |flags|
        code, out = cli("check", "--json", *flags, dir)
        assert_equal flags.empty? ? 0 : 1, code
        assert_equal [flags.empty? ? "warn" : "fail", "empty"], JSON.parse(out).fetch(0).values_at("status", "coverage")
      end
      missing = File.join(dir, "missing.rb")
      code, out = in_process("check", "--strict", "--json", missing)
      assert_equal 1, code
      assert_equal [missing], JSON.parse(out).map { |r| r["name"] }
      code, out = cli("show", "Forum::UserById", "examples/forum.rb", missing)
      assert_equal 1, code
      assert_includes out, missing
      assert_includes out, "LoadError"
    end
  end

  def test_capped_checks_and_direct_show
    Dir.mktmpdir do |dir|
      path = File.join(dir, "catalog.rb")
      File.write(path, <<~'QUERIES')
        module Catalog
          extend Qsql::Queries
          parts = (1..13).map { |i| "p#{i}" }
          Filter = value("SELECT 1 AS id WHERE true " + parts.map { |p| "/*#{p}*/" }.join(" "))
          parts.each { |p| Filter.optional(p.to_sym, "AND :#{p}::int > 0") }
        end
      QUERIES
      code, out = cli("check", "--json", path)
      assert_equal 0, code
      rows = JSON.parse(out)
      assert_equal ["warn", "incomplete"], rows.last.values_at("status", "coverage")
      assert_equal 14, rows.count { |r| r["status"] == "ok" }
      code, out = cli("check", "--json", path, "QSQL_CHECK_STRICT" => "1", "QSQL_MAX_VARIANTS" => "8")
      assert_equal 1, code
      assert_match(/more than 8 combinations/, JSON.parse(out).last.fetch("message"))
      File.open(path, "a") do |file|
        file.puts 'def (Catalog::Filter).combinations(*) = raise("show enumerated variants")'
      end
      code, out = cli("show", "Catalog::Filter[p3,p1]", path)
      assert_equal 0, code, out
      assert_includes out, "Catalog::Filter[p1,p3]"
      assert_includes out, "AND $2::int > 0"
      code, out = cli("show", "Catalog::Filter[other]", path)
      assert_equal 1, code
      assert_includes out, "unknown optional part :other; declared:"
    end
  end

  def test_list_is_offline_and_scoped_to_declarations_without_building_variants
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "other.rb"), "module Other; extend Qsql::Queries; Hidden = value('SELECT 1'); end")
      file = File.join(dir, "catalog.rb")
      File.write(file, <<~'RUBY')
        require_relative 'other'
        def PG.connect(*) = raise('unexpected connection')
        module Catalog
          extend Qsql::Queries
          fragment :fields, ':id::int AS id'
          Search = many("SELECT {fields}, ':literal' WHERE :id > 0 /*filter*/ /*sort*/").index_by(:id)
          Search.optional :recent, filter: 'AND created_at > :since', sort: 'ORDER BY created_at'
          Search.optional :oldest, sort: 'ORDER BY id'
          def Search.combinations(*) = raise('enumerated variants')
          def Search.variant(*) = raise('registered variant')
          Count = value('SELECT count(*) FROM items')
        end
      RUBY
      code, out = cli("list", file, file)
      assert_equal 0, code, out
      assert_equal <<~TEXT, out
        Catalog::Search(id) -> many.index_by(:id)  parts: recent, oldest  #{file}:6
        Catalog::Count() -> value  #{file}:11
      TEXT
      code, out = cli("list", "--json", file)
      assert_equal 0, code, out
      data = JSON.parse(out)
      assert_empty data.fetch("errors")
      assert_equal %w[Catalog::Search Catalog::Count], data.fetch("queries").map { |q| q.fetch("name") }
      assert_equal({ "name" => "Catalog::Search", "location" => "#{file}:6", "arity" => "many", "binds" => ["id"], "keyed" => %w[index id],
                     "parts" => { "recent" => %w[filter sort], "oldest" => ["sort"] } }, data["queries"].first)
    end
  end

  def test_list_reports_load_and_bind_errors_alongside_usable_queries
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "partial.rb"), <<~'RUBY')
        module Partial
          extend Qsql::Queries
          Bad = value('SELECT $1')
          Good = value('SELECT 2')
        end
      RUBY
      File.write(File.join(dir, "broken.rb"), "raise 'file did not load'")
      code, out = cli("list", "--json", dir)
      assert_equal 1, code, out
      data = JSON.parse(out)
      assert_equal ["Partial::Good"], data.fetch("queries").map { |q| q.fetch("name") }
      assert_equal ["RuntimeError: file did not load", "found $1; use :named binds only"], data.fetch("errors").map { |e| e.fetch("message") }
    end
  end

  def test_list_rejects_check_and_show_options_before_loading_files
    %w[--strict --lint --static-sql --sql-only].each do |flag|
      code, out = in_process("list", flag, "missing.rb")
      assert_equal 2, code
      assert_includes out, "#{flag} is not supported by list"
    end
  end

  def test_show_sql_only_expands_the_exact_variant_before_any_connection
    Dir.mktmpdir do |dir|
      file = File.join(dir, "offline.rb")
      File.write(file, <<~'RUBY')
        def PG.connect(*) = raise("PG.connect was called for --sql-only")
        module OfflineReport
          extend Qsql::Queries
          fragment :fields, "id, :value::int AS value"
          List = many <<~'SQL'
            SELECT {fields}, ':quoted' AS literal, $$:tagged$$ AS tagged
            FROM a_table_that_does_not_exist
            WHERE id = :id OR id = :id
            /*filtered*/
          SQL
          List.optional :filtered, "AND id = :filter"
          Broken = value("SELECT $1")
        end
      RUBY
      code, out = cli("show", "OfflineReport::List[filtered]", "--sql-only", file)
      assert_equal 0, code, out
      assert_equal <<~TEXT, out
        OfflineReport::List[filtered]
        -- #{file}:5
        /* OfflineReport::List[filtered] */ SELECT id, $1::int AS value, ':quoted' AS literal, $$:tagged$$ AS tagged
        FROM a_table_that_does_not_exist
        WHERE id = $2 OR id = $2
        AND id = $3
        binds: :value -> $1, :id -> $2, :filter -> $3

      TEXT

      code, out = cli("show", "--sql-only", "OfflineReport::List", file)
      assert_equal 0, code, out
      assert_includes out, "binds: :value -> $1, :id -> $2\n"
      refute_includes out, "filtered"
      refute_includes out, "$3"

      code, out = cli("show", "OfflineReport::List[unknown]", "--sql-only", file)
      assert_equal 1, code
      assert_includes out, "unknown optional part :unknown"
      code, out = cli("show", "OfflineReport::Broken", "--sql-only", file)
      assert_equal 1, code
      assert_includes out, "OfflineReport::Broken (#{file}:12): found $1; use :named binds only"
    end
  end

  def test_sql_only_is_only_for_show
    code, out = cli("check", "--sql-only", "examples/forum.rb")
    assert_equal 2, code
    assert_includes out, "--sql-only is only for show"
  end

  def test_source_lint_is_opt_in_and_reports_structured_errors_before_loading_or_connecting
    Dir.mktmpdir do |dir|
      path = File.join(dir, "lint_queries.rb")
      File.write(path, <<~'RUBY')
        raise "loaded the opt-in linter" if defined?(Prism) || defined?(Qsql::SourceLint)
        module LintQueries
          extend Qsql::Queries
          Count = value("SELECT #{1} AS n")
        end
      RUBY
      code, out = cli("check", "--json", path)
      assert_equal 0, code, out
      assert_equal [["LintQueries::Count", "ok"]], JSON.parse(out).map { |row| row.values_at("name", "status") }

      unavailable = { "DATABASE_URL" => "host=#{dir}/missing-socket" }
      code, out = cli("check", "--json", "--lint", dir, **unavailable)
      assert_equal 1, code
      results = JSON.parse(out)
      assert_equal 1, results.size
      result = results.first
      assert_equal ["source lint", "fail", "#{path}:4"], result.values_at("name", "status", "location")
      assert_includes result.fetch("message"), "Ruby interpolation in qsql value SQL"
      assert_includes result.fetch("message"), "named binds"
      assert_includes result.fetch("message"), ".variant(...)"
      refute_includes result, "sql"

      code, out = cli("check", path, **unavailable, "QSQL_CHECK_LINT" => "1")
      assert_equal 1, code
      assert_includes out, "#{path}:4: Ruby interpolation"

      code, out = cli("check", path.delete_suffix(".rb"), **unavailable, "QSQL_CHECK_LINT" => "1")
      assert_equal 1, code
      assert_includes out, "non-.rb path"

      code, out = cli("show", "LintQueries::Count", "--sql-only", path, **unavailable, "QSQL_CHECK_LINT" => "1")
      assert_equal 0, code, out
      assert_includes out, "/* LintQueries::Count */ SELECT 1 AS n"
    end
  end

  def test_static_sql_rejects_indirect_sql_before_loading_or_connecting
    Dir.mktmpdir do |dir|
      path = File.join(dir, "static_queries.rb")
      File.write(path, <<~'RUBY')
        raise "loaded before linting" if ENV["FORBID_LOAD"]
        module StaticCliQueries
          extend Qsql::Queries
          SQL = "SELECT 1 AS n"
          Count = value(SQL)
        end
      RUBY
      code, out = cli("check", "--lint", path)
      assert_equal 0, code, out

      unavailable = { "DATABASE_URL" => "host=#{dir}/missing-socket", "FORBID_LOAD" => "1" }
      code, out = cli("check", "--static-sql", "--json", path, **unavailable)
      assert_equal 1, code
      result = JSON.parse(out).fetch(0)
      assert_equal ["source lint", "fail", "#{path}:5"], result.values_at("name", "status", "location")
      assert_includes result.fetch("message"), "Non-literal SQL in qsql value"
      refute_includes result, "sql"

      code, out = cli("check", "--lint", path, **unavailable, "QSQL_CHECK_STATIC_SQL" => "1")
      assert_equal 1, code
      assert_includes out, "#{path}:5: Non-literal SQL in qsql value"
    end
  end

  def test_lint_rejects_non_rb_paths_without_requiring_or_loading_them
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "loaded.txt")
      unavailable = { "DATABASE_URL" => "host=#{dir}/missing-socket" }

      # Explicit non-.rb file with Ruby code / side effect.
      txt = File.join(dir, "queries.txt")
      File.write(txt, "File.write(#{marker.inspect}, 'txt')\n")
      code, out = cli("check", "--lint", "--json", txt, **unavailable)
      assert_equal 1, code
      result = JSON.parse(out).fetch(0)
      assert_equal ["source lint", "fail"], result.values_at("name", "status")
      assert_includes result.fetch("message"), "non-.rb path"
      refute File.exist?(marker)

      # Real native extension (both direct .so/.bundle path and extensionless path that require would resolve to it).
      dlext = RbConfig::CONFIG["DLEXT"]
      real_so = Dir[File.join(RbConfig::CONFIG["rubyarchdir"], "*.#{dlext}")].first
      if real_so
        ext_so = File.join(dir, "native_ext.#{dlext}")
        File.symlink(real_so, ext_so)
        [ext_so, ext_so.delete_suffix(".#{dlext}")].each do |target|
          code, out = cli("check", "--lint", "--json", target, **unavailable)
          assert_equal 1, code
          assert_equal "source lint", JSON.parse(out).fetch(0).fetch("name")
          assert_includes out, "non-.rb path"

          code, out = cli("check", "--json", target, **unavailable)
          assert_equal 1, code
          assert_includes out, "refusing to load non-.rb path"
        end
      end

      # Non-regular .rb file (FIFO): rejected immediately without hanging require.
      if File.respond_to?(:mkfifo)
        fifo = File.join(dir, "pipe.rb")
        File.mkfifo(fifo)
        code, out = cli("check", "--lint", "--json", fifo, **unavailable)
        assert_equal 1, code
        assert_includes out, "non-regular file"
      end

      # Subdirectory named *.rb inside a scanned directory is skipped while .rb files inside it are still linted.
      scan_dir = File.join(dir, "scan_dir")
      nested_dir = File.join(scan_dir, "subdir.rb")
      Dir.mkdir(scan_dir)
      Dir.mkdir(nested_dir)
      File.write(File.join(nested_dir, "inner.rb"), <<~'RUBY')
        raise "inner loaded before lint"
        module NestedDirQueries
          extend Qsql::Queries
          Bad = value(["SELECT ", x].join)
        end
      RUBY
      code, out = cli("check", "--lint", "--json", File.join(dir, "scan_dir"), **unavailable)
      assert_equal 1, code
      assert_equal [File.join(nested_dir, "inner.rb") + ":4"], JSON.parse(out).map { |r| r.fetch("location") }

      # Existing extensionless file shadowing a .rb file: must never silently skip lint and require the .rb file.
      shadow = File.join(dir, "shadowed")
      shadow_rb = "#{shadow}.rb"
      File.write(shadow, "not ruby\n")
      File.write(shadow_rb, <<~RUBY)
        File.write(#{marker.inspect}, "shadow_rb")
        module ShadowedQueries
          extend Qsql::Queries
          Bad = value("SELECT \#{1}")
        end
      RUBY
      code, out = cli("check", "--lint", "--json", shadow, **unavailable)
      assert_equal 1, code
      assert_equal "source lint", JSON.parse(out).fetch(0).fetch("name")
      assert_includes out, "non-.rb path"
      refute File.exist?(marker)

      # Mixed clean .rb + non-.rb path: lint failure prevents loading the clean .rb file too.
      clean_rb = File.join(dir, "clean.rb")
      File.write(clean_rb, <<~RUBY)
        File.write(#{marker.inspect}, "clean_rb")
        module CleanCliQueries
          extend Qsql::Queries
          Ok = value("SELECT 1 AS n")
        end
      RUBY
      code, out = cli("check", "--static-sql", clean_rb, txt, **unavailable)
      assert_equal 1, code
      assert_includes out, "non-.rb path"
      refute File.exist?(marker)

      # Missing foo.rb must report a lint failure under --lint, a LoadError without --lint, and never load foo.rb.rb.
      double_rb = File.join(dir, "double.rb.rb")
      File.write(double_rb, "File.write(#{marker.inspect}, 'double_rb')\n")
      code, out = cli("check", "--lint", File.join(dir, "double.rb"), **unavailable)
      assert_equal 1, code
      assert_includes out, "source lint"
      assert_includes out, "Errno::ENOENT"
      refute File.exist?(marker)

      code, out = cli("check", File.join(dir, "double.rb"), **unavailable)
      assert_equal 1, code
      assert_includes out, "LoadError"
      refute File.exist?(marker)
    end
  end

  def test_check_does_not_require_any_file_when_any_input_fails_lint_or_parse
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "loaded.txt")
      unavailable = { "DATABASE_URL" => "host=#{dir}/missing-socket" }

      clean_rb = File.join(dir, "a_clean.rb")
      File.write(clean_rb, <<~RUBY)
        File.write(#{marker.inspect}, "clean_rb")
        module PrecheckClean
          extend Qsql::Queries
          Ok = value("SELECT 1 AS n")
        end
      RUBY

      broken_rb = File.join(dir, "b_syntax.rb")
      File.write(broken_rb, "module Broken\n  def oops(\nend\n")
      missing_rb = File.join(dir, "c_missing.rb")
      txt = File.join(dir, "d_other.txt")
      File.write(txt, "not ruby\n")

      # Explicit extensionless path must never implicitly append .rb (with or without --lint).
      [
        [["check", "--lint", "--json", clean_rb.delete_suffix(".rb")], "non-.rb path"],
        [["check", "--json", clean_rb.delete_suffix(".rb")], "refusing to load non-.rb path"],
        # Lint mode reports syntax errors and missing .rb inputs before loading any file.
        [["check", "--lint", "--json", clean_rb, broken_rb], "Ruby syntax error"],
        [["check", "--lint", "--json", clean_rb, missing_rb], "Errno::ENOENT"],
        # Non-lint mode parse-checks and validates all inputs before requiring the first file.
        [["check", "--json", clean_rb, broken_rb], "SyntaxError"],
        [["check", "--json", clean_rb, missing_rb], "LoadError"],
        [["check", "--json", clean_rb, txt], "refusing to load non-.rb path"]
      ].each do |argv, expected|
        code, out = cli(*argv, **unavailable)
        assert_equal 1, code, out
        assert_includes out, expected
        refute File.exist?(marker), "#{argv.join(' ')} required clean.rb before failing"
      end

      if Process.euid != 0
        unreadable_rb = File.join(dir, "e_unreadable.rb")
        File.write(unreadable_rb, "module Secret; end\n")
        File.chmod(0o000, unreadable_rb)
        begin
          [["check", "--lint", "--json", clean_rb, unreadable_rb], ["check", "--json", clean_rb, unreadable_rb]].each do |argv|
            code, out = cli(*argv, **unavailable)
            assert_equal 1, code, out
            assert_includes out, "Errno::EACCES"
            refute File.exist?(marker), "#{argv.join(' ')} required clean.rb before failing"
          end
        ensure
          File.chmod(0o600, unreadable_rb)
        end
      end
    end
  end

  def test_cli_lint_tracks_extend_across_files_before_loading
    Dir.mktmpdir do |dir|
      unavailable = { "DATABASE_URL" => "host=#{dir}/missing-socket" }
      base = File.join(dir, "a_base.rb")
      extra = File.join(dir, "b_extra.rb")
      File.write(base, <<~'RUBY')
        raise "base loaded before lint"
        module CrossCliQueries
          extend Qsql::Queries
          Base = many("SELECT 1 /*f*/")
        end
      RUBY
      File.write(extra, <<~'RUBY')
        raise "extra loaded before lint"
        module CrossCliQueries
          Bad = many(["SELECT ", col].join)
          def self.build(col)
            one("SELECT #{col}")
          end
        end
      RUBY

      [[dir], [extra, base]].each do |args|
        code, out = cli("check", "--lint", "--json", *args, **unavailable)
        assert_equal 1, code
        rows = JSON.parse(out)
        assert_equal [[extra + ":3", "source lint"], [extra + ":5", "source lint"]],
                     rows.map { |r| r.values_at("location", "name") }
      end
    end
  end

  def test_rails_check_task_lints_discovered_query_files_before_connecting
    Dir.mktmpdir do |dir|
      file = File.join(dir, "lint_queries.rb")
      File.write(file, <<~'RUBY')
        raise "qsql:check evaluated the file before linting"
        module RailsLintQueries
          extend Qsql::Queries
          Count = value("SELECT #{1}")
          Other = value(sql_from_helper)
        end
      RUBY
      script = <<~RUBY
        require_relative "test/fixtures/rails_app/config/application"
        Rails.application.config.qsql.query_globs = [ARGV.fetch(0)]
        Rails.application.load_tasks
        Rake::Task["qsql:check:json"].invoke
      RUBY
      env = { "QSQL_CHECK_LINT" => nil, "QSQL_CHECK_STATIC_SQL" => nil, "RAILS_ENV" => "development",
        "QSQL_RAILS_TEST_FORBID_BOOT" => "1", "QSQL_RAILS_TEST_SCHEMA" => "qsql_test", "QSQL_RAILS_TEST_INVALID_SSLMODE" => "invalid" }
      { "QSQL_CHECK_LINT" => [4], "QSQL_CHECK_STATIC_SQL" => [4, 5] }.each do |flag, lines|
        out, err, status = Open3.capture3(env.merge(flag => "1"), RbConfig.ruby, "-Ilib", "-e", script, file)
        assert_empty err
        assert_equal 1, status.exitstatus
        expected = lines.map { |n| ["source lint", "fail", "#{file}:#{n}"] }
        assert_equal expected, JSON.parse(out).map { |row| row.values_at("name", "status", "location") }
      end
    end
  end

  def test_strict_mode_preserves_seq_scan_warnings
    code, out = cli("check", "--json", "--strict", "--lint", "--static-sql", "--seq-scan-rows", "1", "examples/forum.rb")
    assert_equal 0, code, out
    assert JSON.parse(out).any? { |row| row["status"] == "warn" && !row.key?("coverage") }
  end

  def test_invalid_cap_has_actionable_error
    code, out = cli("check", "examples/forum.rb", "QSQL_MAX_VARIANTS" => "zero")
    assert_equal 2, code
    assert_includes out, "QSQL_MAX_VARIANTS"
  end

  def test_show_plan_displays_actual_variant_and_child
    code, out = cli("show", "Forum::TopicListInCategory", "examples/forum.rb")
    assert_equal 0, code, out
    assert_includes out, "parent: Forum::LatestTopics[in_category]"
    assert_includes out, "association tags: Forum::TagNames"
    assert_includes out, "key=:id foreign_key=:topic_id bind=:topic_ids pluck=:name forwarded=[]"
    assert_includes out, "mode=many plan=prepared"
    assert_includes out, "AND t.category_id = $2"
    assert_includes out, "WHERE tt.topic_id = ANY($1)"
    assert_includes out, "(topic_ids int4[]) ->"
    assert_equal 2, out.scan("Class.new(Qsql::Row)").size
  end

  def test_show_lists_only_the_children_in_the_requested_plan
    Dir.mktmpdir do |dir|
      file = File.join(dir, "family.rb")
      File.write(file, <<~RUBY)
        module Family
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
      code, out = cli("show", "Family::Listed", file)
      assert_equal 0, code, out
      assert_includes out, "association children: Family::Children"
      assert_includes out, "association ordered: Family::Children[ordered]"
      assert_includes out, "OFFSET 0"
      assert_includes out, "bind=:ids pluck=nil forwarded=[:limit]"
      assert_includes out, "skip_if_empty=:ids"
      refute_includes out, "Family::Omitted"

      code, out = cli("show", "--sql-only", "Family::Listed", file, "DATABASE_URL" => "host=#{dir}/missing-socket")
      assert_equal 0, code, out
      assert_includes out, "parent: Family::Parents"
      assert_includes out, "association children: Family::Children"
      assert_includes out, "association ordered: Family::Children[ordered]"
      assert_includes out, "/* Family::Children[ordered] */ SELECT unnest($1::int[]) AS parent_id LIMIT $2 OFFSET 0"
      assert_includes out, "binds: :ids -> $1, :limit -> $2"
      assert_includes out, "children: key=:id foreign_key=:parent_id bind=(inferred at typecheck)"
      assert_includes out, "ordered: key=:id foreign_key=:parent_id bind=:ids"
      assert_includes out, "forwarded=(determined at typecheck)"
      refute_includes out, "forwarded=[:limit]"
      refute_includes out, "Family::Omitted"
    end
  end

  def test_show_hydration_of_a_plan_displays_sql_and_mappings_without_loading_the_model
    code, out = cli("show", "AuditHydrationQueries::WithPosts", HYDRATION_QUERIES)
    assert_equal 0, code, out
    assert_equal [
      "hydration AuditHydrationQueries::WithPosts model=AuditHydrationQueries::Topic",
      "columns (model -> row): #{{ id: :topic_key }.inspect}",
      "association mapping selected_posts -> posts columns=#{{ id: :post_id, topic_id: :fk }.inspect}",
      "association mapping featured_posts -> featured",
      "",
      "plan AuditHydrationQueries::WithPosts"
    ], out.lines.first(6).map(&:chomp)
    assert_includes out, "parent: AuditHydrationQueries::Topics[limited]"
    assert_includes out, "LIMIT 1"
    assert_includes out, "association selected_posts: AuditHydrationQueries::Posts"
    assert_includes out, 'WHERE 1 = ANY($1)'
    assert_includes out, "selected_posts: key=:topic_key foreign_key=:fk bind=:topic_ids"

    code, sql_only = cli("show", "AuditHydrationQueries::WithPosts", "--sql-only", HYDRATION_QUERIES,
      "DATABASE_URL" => "host=/no-qsql-audit-socket")
    assert_equal 0, code, sql_only
    assert_equal out.lines.first(6), sql_only.lines.first(6)
    assert_includes sql_only, "/* AuditHydrationQueries::Topics[limited] */ SELECT 1 AS topic_key WHERE 1 = ANY($1) LIMIT 1"
    assert_includes sql_only, "/* AuditHydrationQueries::Posts */ SELECT 1 AS post_id, 1 AS fk WHERE 1 = ANY($1)"
    assert_includes sql_only, "binds: :topic_ids -> $1"
    refute_includes sql_only, "Class.new(Qsql::Row)"
  end

  def test_show_hydration_of_a_plain_statement
    code, out = cli("show", "AuditHydrationQueries::OneTopic", HYDRATION_QUERIES)
    assert_equal 0, code, out
    assert_equal "hydration AuditHydrationQueries::OneTopic model=::AuditHydrationQueries::Topic", out.lines.first.chomp
    assert_includes out, 'SELECT $1::int AS id'
    assert_includes out, "mode=one plan=prepared"
    refute_includes out, "association "
  end

  def test_check_hydration_queries_without_loading_models
    code, out = cli("check", "--json", "--strict", HYDRATION_QUERIES)
    assert_equal 0, code, out
    rows = JSON.parse(out)
    assert_equal %w[ById Posts Topics Topics[limited]], rows.map { |row| row.fetch("name").delete_prefix("AuditHydrationQueries::") }.sort
    assert_equal ["ok"], rows.map { |row| row.fetch("status") }.uniq
  end

  def test_show_rejects_variant_syntax_on_hydration
    code, out = cli("show", "AuditHydrationQueries::WithPosts[limited]", HYDRATION_QUERIES)
    assert_equal 1, code
    assert_includes out, "AuditHydrationQueries::WithPosts is a qsql hydration and does not support [part,...]; show AuditHydrationQueries::WithPosts without brackets"
  end

  def test_show_distinguishes_non_query_constants_from_missing_names
    { Foo: "Integer", Disabled: "FalseClass", Bare: "BasicObject" }.each do |constant, klass|
      code, out = cli("show", "AuditHydrationQueries::#{constant}", HYDRATION_QUERIES)
      assert_equal 1, code
      assert_includes out, "AuditHydrationQueries::#{constant} is a #{klass}, not a qsql query, plan or hydration"
    end
  end

  def test_show_hydration_checks_constant_scope_and_source_registration
    Dir.mktmpdir do |dir|
      file = File.join(dir, "hydration_aliases.rb")
      File.write(file, <<~RUBY)
        require #{File.expand_path(HYDRATION_QUERIES).inspect}
        module HydrationReport
          WithPosts = AuditHydrationQueries::WithPosts
          plan = Qsql::Plan.new(AuditHydrationQueries::Topics, [])
          Detached = Qsql::Rails.hydrate(plan, "AuditHydrationQueries::Topic")
        end
      RUBY
      code, out = cli("show", "AuditHydrationQueries::WithPosts", file)
      assert_equal 1, code
      assert_includes out, "no query, plan or hydration named AuditHydrationQueries::WithPosts"
      code, out = cli("show", "HydrationReport::WithPosts", file)
      assert_equal 0, code, out
      assert_includes out, "hydration HydrationReport::WithPosts model=AuditHydrationQueries::Topic"
      assert_includes out, "parent: AuditHydrationQueries::Topics[limited]"
      code, out = cli("show", "HydrationReport::Detached", file)
      assert_equal 1, code
      assert_includes out, "HydrationReport::Detached wraps an unregistered qsql query or plan"
    end
  end

  def test_named_variant_and_plan_aliases_in_another_namespace
    Dir.mktmpdir do |dir|
      file = File.join(dir, "aliases.rb")
      File.write(file, <<~RUBY)
        require #{File.expand_path("../examples/forum", __dir__).inspect}
        module Reports
          ByAuthor = Forum::LatestTopics.variant(:by_author)
          Tagged = ByAuthor.with(:tags)
        end
      RUBY
      code, out = cli("show", "Reports::ByAuthor", file)
      assert_equal 0, code, out
      assert_includes out, "Forum::LatestTopics[by_author]"
      assert_includes out, "AND t.user_id = $2"
      code, out = cli("show", "Reports::Tagged", file)
      assert_equal 0, code, out
      assert_includes out, "parent: Forum::LatestTopics[by_author]"
      assert_includes out, "association tags: Forum::TagNames"
    end
  end

  def test_show_never_triggers_autoload_of_requested_name
    Forum.autoload(:AuditDeferred, "not_loaded_for_audit_cli_test")
    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "Forum::AuditDeferred", out)
    assert_includes out.string, "no query, plan or hydration named Forum::AuditDeferred"
    assert Forum.autoload?(:AuditDeferred)
  ensure
    Forum.send(:remove_const, :AuditDeferred)
  end

  def test_has_many_needs_unkeyed_row_parents_even_without_a_plan
    q = queries do
      const_set(:Child, many("SELECT unnest(:ids::int[]) AS id"))
      const_set(:Scalar, value("SELECT 1 AS id")).has_many(:children, self::Child, foreign_key: :id)
      const_set(:Keyed, many("SELECT 1 AS id").group_by(:id)).has_many(:children, self::Child, foreign_key: :id)
    end
    scalar, keyed = Qsql::Check.run(db, [q::Scalar, q::Keyed])
    assert_equal [:fail, :fail], [scalar.status, keyed.status]
    assert_includes scalar.message, "many or one"
    assert_includes keyed.message, "unkeyed"
  end

  def test_unnamed_definition_has_a_structured_diagnostic
    unnamed = nil
    queries { unnamed = value("SELECT 1") }
    row, = JSON.parse(Qsql::Check.json(Qsql::Check.run(db, [unnamed])))
    assert_equal "fail", row.fetch("status")
    assert_match(/audit_cli_test.rb:\d+/, row.fetch("location"))
    assert_includes row.fetch("message"), "must be assigned to a constant"
  end

  def test_utilities_are_described_but_never_executed_and_sql_errors_still_fail
    q = queries do
      const_set(:Setting, value("-- comment\nSHOW work_mem /*detail*/").optional(:detail, "/*detail enabled*/"))
      const_set(:Change, exec("SET work_mem = '777kB'"))
      const_set(:BadSetting, value("SHOW unknown_audit_setting"))
      const_set(:BadPlan, value("SELECT 1 / 0 AS n"))
    end
    old = db.catalog("SHOW work_mem")
    results = Qsql::Check.run(db, [q::Setting, q::Change, q::BadSetting, q::BadPlan], strict: true)
    assert_equal [:ok, :ok, :ok, :fail, :fail], results.map(&:status), Qsql::Check.text(results)
    assert_equal old, db.catalog("SHOW work_mem")
    assert_equal [false, false, false], results.first(3).map(&:planned)
    assert_includes Qsql::Check.text(results), "described, not planned"
    assert_equal %w[42704 22012], results.last(2).map(&:sqlstate)
    gap = Qsql::Check.run(db, [q::Setting], strict: true, max_variants: 1).last
    assert_equal [:incomplete, :fail], [gap.coverage, gap.status]
  end

  def test_cached_roots_utilities_and_plan_children_must_match_the_audit_search_path
    q = queries do
      const_set(:Rows, many("SELECT id FROM audit_rows"))
      const_set(:Fetch, many("FETCH NEXT FROM audit_cursor"))
      const_set(:Children, many("SELECT id, unnest(:ids::int[]) AS parent_id FROM audit_rows"))
      const_set(:Parents, many("SELECT 1 AS id")).has_many(:children, self::Children, foreign_key: :parent_id)
      const_set(:Listed, self::Parents.with(:children))
    end
    db.pg.exec("BEGIN").clear
    db.pg.exec(<<~SQL).clear
      CREATE SCHEMA audit_first;
      CREATE SCHEMA audit_second;
      CREATE TABLE audit_first.audit_rows (id integer);
      CREATE TABLE audit_second.audit_rows (id text);
      SET LOCAL search_path = audit_first;
      DECLARE audit_cursor CURSOR FOR SELECT id FROM audit_rows;
    SQL
    roots = [q::Rows, q::Fetch, q::Parents]
    initial = Qsql::Check.run(db, roots, strict: true)
    assert_equal [:ok] * 3, initial.map(&:status), Qsql::Check.text(initial)

    db.pg.exec(<<~SQL).clear
      CLOSE audit_cursor;
      SET LOCAL search_path = audit_second;
      DECLARE audit_cursor CURSOR FOR SELECT id FROM audit_rows;
    SQL
    rows = JSON.parse(Qsql::Check.json(Qsql::Check.run(db, roots, strict: true)))
    assert_equal ["fail"] * 3, rows.map { |r| r.fetch("status") }
    rows.each do |r|
      assert_match(/returns \(id text.*but was compiled for \(id int4/, r.fetch("message"))
    end
    assert_includes rows.last.fetch("message"), q::Children.label
    out = StringIO.new
    assert_equal 1, Qsql::CLI.show(db, "Listed", out, q::Listed)
    assert_includes out.string, "#{q::Children.label} returns (id text"
  ensure
    db.pg.exec("ROLLBACK").clear
  end

  def test_parse_failure_includes_final_sql
    q = queries { const_set(:Broken, value("SELECT missing_column WHERE :id::int > 0")) }
    result = JSON.parse(Qsql::Check.json(Qsql::Check.run(db, [q::Broken]))).first
    assert_equal "fail", result.fetch("status")
    assert_includes result.fetch("sql"), "WHERE $1::int > 0"
  end

  def test_show_inspects_row_projection_with_and_without_database
    Dir.mktmpdir do |dir|
      file = File.join(dir, "projection_queries.rb")
      File.write(file, <<~RUBY)
        require "qsql"
        module ProjectionAudit
          extend Qsql::Queries
          autoload :Item, #{File.expand_path("test/fixtures/model_must_not_load").inspect}
          Related = many("SELECT :id::int AS item_key").index_by(:item_key)
          Records = Qsql::Rails.project(Related, "ProjectionAudit::Item", columns: { id: :item_key })
        end
      RUBY

      code, out = cli("show", "ProjectionAudit::Records", file)
      assert_equal 0, code, out
      assert_equal [
        "projection ProjectionAudit::Records model=ProjectionAudit::Item",
        "columns (model -> row): #{{ id: :item_key }.inspect}",
        ""
      ], out.lines.first(3).map(&:chomp)
      assert_includes out, "SELECT $1::int AS item_key"
      assert_includes out, "Class.new(Qsql::Row)"

      code, sql_only = cli("show", "ProjectionAudit::Records", "--sql-only", file,
        "DATABASE_URL" => "host=/no-qsql-audit-socket")
      assert_equal 0, code, sql_only
      assert_equal out.lines.first(3), sql_only.lines.first(3)
      assert_includes sql_only, "/* ProjectionAudit::Related */ SELECT $1::int AS item_key"
      assert_includes sql_only, "binds: :id -> $1"
      refute_includes sql_only, "Class.new(Qsql::Row)"

      code, bad = cli("show", "ProjectionAudit::Records[x]", "--sql-only", file,
        "DATABASE_URL" => "host=/no-qsql-audit-socket")
      assert_equal 1, code
      assert_includes bad, "ProjectionAudit::Records is a qsql projection and does not support [part,...]"
    end
  end

  def test_check_explain_handles_explain_offset_nil_primary_and_eof_position
    fake_res = Struct.new(:fields) { def error_field(k) = fields[k] }
    fake_err = Struct.new(:result, :message)
    sql = "/* Q */ SELECT 1\nFROM users\nWHERE id = 1\n"

    # EXPLAIN prefix offset points to line 0 (SELECT 1), not a shifted line
    pos = Qsql::Schema::EXPLAIN_PREFIX.length + "/* Q */ SELECT ".length + 1
    err = fake_err.new(
      fake_res.new({ PG::Result::PG_DIAG_MESSAGE_PRIMARY => "bad expr", PG::Result::PG_DIAG_STATEMENT_POSITION => pos.to_s }),
      "bad expr"
    )
    explained = Qsql::Check.explain(sql, err, offset: Qsql::Schema::EXPLAIN_PREFIX.length)
    assert_equal "bad expr\n       SELECT 1", explained

    # Position past trailing newline (EOF) must not raise NoMethodError
    eof_err = fake_err.new(
      fake_res.new({ PG::Result::PG_DIAG_MESSAGE_PRIMARY => "syntax error at end", PG::Result::PG_DIAG_STATEMENT_POSITION => (sql.length + 1).to_s }),
      "syntax error at end"
    )
    assert_equal "syntax error at end", Qsql::Check.explain(sql, eof_err)

    # Nil PG_DIAG_MESSAGE_PRIMARY falls back to error.message
    nil_primary = fake_err.new(fake_res.new({}), "fallback primary\ndetail line")
    assert_equal "fallback primary", Qsql::Check.explain(sql, nil_primary)

    # Exercise both Check's EXPLAIN offset and Schema.outer_joined_tables's @qsql_sql_offset end-to-end
    q = queries do
      const_set(:PlainPlan, value("SELECT id\nFROM users\nWHERE id = 1\n"))
      const_set(:OuterPlan, many("SELECT u.id,\n  t.title\nFROM users u\nLEFT JOIN topics t ON t.user_id = u.id\n"))
    end
    orig_catalog = db.method(:catalog)
    raise_explain_error = lambda do |target_fragment|
      db.define_singleton_method(:catalog) do |query_sql, *args|
        if query_sql.start_with?(Qsql::Schema::EXPLAIN_PREFIX)
          pos = query_sql.index(target_fragment) + 1
          res = fake_res.new({
            PG::Result::PG_DIAG_MESSAGE_PRIMARY => "planner error",
            PG::Result::PG_DIAG_STATEMENT_POSITION => pos.to_s,
            PG::Result::PG_DIAG_SQLSTATE => "42000"
          })
          err = PG::Error.new("planner error")
          err.define_singleton_method(:result) { res }
          raise err
        end
        orig_catalog.call(query_sql, *args)
      end
    end
    begin
      raise_explain_error.call("SELECT id")
      plain = Qsql::Check.run(db, [q::PlainPlan]).first
      assert_equal :fail, plain.status
      assert_equal "planner error\n       SELECT id", plain.message

      raise_explain_error.call("t.title")
      outer = Qsql::Check.run(db, [q::OuterPlan]).first
      assert_equal :fail, outer.status
      assert_equal "planner error\n       t.title", outer.message
    ensure
      db.singleton_class.send(:remove_method, :catalog) if db.singleton_class.method_defined?(:catalog, false)
    end
  end
end
