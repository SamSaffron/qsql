# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "qsql/cli"
require "qsql/migrate"
require "stringio"
require "timeout"
require "tmpdir"

# `qsql migrate inspect` parses Ruby without loading it, so none of this needs PostgreSQL.
class MigrateTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def with_files(files)
    Dir.mktmpdir("qsql-migrate") do |dir|
      files.each do |rel, content|
        path = File.join(dir, rel)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, content)
      end
      yield dir
    end
  end

  def inventory(source) = with_files("legacy.rb" => source) { |dir| Qsql::Migrate.inventory([dir]) }

  def run_cli(*args)
    out = StringIO.new
    [Qsql::CLI.run(args, out:), out.string]
  end

  # The one call whose Ruby source line includes `text`.
  def find_call(report, text)
    found = report.calls.select { |c| c.source.include?(text) }
    assert_equal 1, found.size, "expected one call on a line with #{text.inspect}, got #{found.map(&:location)}"
    found.first
  end

  def codes(call) = call.warnings.map { |w| w[:code] }.sort

  def warning_text(call, code)
    warning = call.warnings.find { |w| w[:code] == code }
    assert warning, "expected #{code} on #{call.location}, got #{call.warnings.inspect}"
    warning[:message]
  end

  def line_of(source, text) = source.lines.index { |line| line.include?(text) } + 1

  def test_constants_shared_args_extra_binds_and_pg_rescue_retry
    report = inventory(<<~'RUBY')
      class TopicUser
        class << self
          UPDATE_SQL = <<~SQL
            UPDATE topic_users
            SET last_read_post_number = GREATEST(:post_number, last_read_post_number)
            WHERE topic_id = :topic_id AND user_id = :user_id
            RETURNING notification_level
          SQL

          INSERT_SQL = <<~SQL
            INSERT INTO topic_users (user_id, topic_id, last_read_post_number)
            VALUES (:user_id, :topic_id, :post_number)
          SQL

          def update_last_read(user, topic_id, post_number)
            args = { user_id: user.id, topic_id:, post_number:, now: Time.zone.now }
            rows = DB.query(UPDATE_SQL, args)
            if rows.empty?
              args[:tracking] = 1
              begin
                DB.exec(INSERT_SQL, args)
              rescue PG::UniqueViolation
                update_last_read(user, topic_id, post_number)
              end
            end
          end
        end
      end
    RUBY
    assert_empty report.errors
    query, exec = report.calls
    assert_equal ["DB.query", 17, "TopicUser.update_last_read", "many"], [query.label, query.line, query.enclosing, query.qsql]
    assert_equal ["literal", "constant", "UPDATE_SQL", %w[post_number topic_id user_id], 1],
                 query.sql.values_at(:kind, :via, :name, :binds, :columns)
    assert_match(/legacy\.rb:3\z/, query.sql[:defined_at])
    assert_equal({ style: "named", via: "local", name: "args", keys: %w[user_id topic_id post_number now], keys_complete: true },
                 query.args)
    assert_equal %w[extra_binds shared_args], codes(query)
    assert_includes warning_text(query, "extra_binds"), "args passes :now that the SQL doesn't use"
    assert_includes warning_text(query, "shared_args"), "DB.exec (line 21)"

    assert_equal ["DB.exec", 21, "exec", "INSERT_SQL"], [exec.label, exec.line, exec.qsql, exec.sql[:name]]
    assert_equal %w[extra_binds pg_rescue shared_args], codes(exec)
    assert_includes warning_text(exec, "extra_binds"), "args passes :now, :tracking"
    rescued = warning_text(exec, "pg_rescue")
    assert_includes rescued, "rescue PG::UniqueViolation (line 22)"
    assert_includes rescued, "rescue ActiveRecord::RecordNotUnique"
    assert_includes rescued, "retries by calling update_last_read again"
    assert_equal "INSERT INTO topic_users (user_id, topic_id, last_read_post_number)\nVALUES (:user_id, :topic_id, :post_number)\n",
                 exec.static_sql
    assert_predicate exec.static_sql, :frozen?
  end

  def test_in_list_binds_point_at_any_and_all
    report = inventory(<<~'RUBY')
      class GivenDailyLike
        def self.find_for(user_ids, date)
          DB.query_single(<<~SQL, user_ids:, date:)
            SELECT user_id FROM given_daily_likes WHERE user_id IN (:user_ids) AND given_date = :date
          SQL
        end

        def self.others(ids) = DB.query("SELECT id FROM users WHERE id NOT IN (:ids)", ids:)
      end
    RUBY
    find_for, others = report.calls
    assert_equal ["GivenDailyLike.find_for", "column", %w[user_ids date]], [find_for.enclosing, find_for.qsql, find_for.args[:keys]]
    assert_equal %w[in_list_bind], codes(find_for)
    assert_includes warning_text(find_for, "in_list_bind"), "IN (:user_ids) relies on MiniSql rendering an Array as a list"
    assert_includes warning_text(find_for, "in_list_bind"), "write = ANY(:user_ids)"
    assert_equal ["GivenDailyLike.others", %w[in_list_bind]], [others.enclosing, codes(others)]
    assert_includes warning_text(others, "in_list_bind"), "write <> ALL(:ids)"
    assert_includes warning_text(others, "in_list_bind"), "NOT IN (NULL)"
  end

  def test_array_constructors_distinguish_list_expansion_from_multiple_elements_and_subscripts
    report = inventory(<<~'RUBY')
      DB.query("SELECT * FROM unnest(ARRAY[:ids]::bigint[], array[ /* zip */ :names ]::text[]) AS x(id, name)", ids:, names:)
      DB.query_single("SELECT ARRAY[:a, :b]::int[]", a:, b:).first
      DB.query_single("SELECT ARRAY[[1, 2], [3, 4]], tags[:i] FROM items", i:)
      DB.query("SELECT 'ARRAY[:ignored]' AS note, $$ARRAY[:skipped]$$ AS sample /* ARRAY[:more] */")
    RUBY
    zipped, pair, nested, quoted = report.calls
    assert_equal %w[array_constructor_bind array_constructor_bind], codes(zipped)
    assert_includes zipped.warnings.first[:message], "ARRAY[:ids]"
    assert_includes zipped.warnings.last[:message], "bind :names directly"
    assert_includes zipped.warnings.last[:message], "ARRAY[NULL]"
    assert_equal ["value", 1, []], [pair.qsql, pair.sql[:columns], codes(pair)]
    assert_equal ["tuples", 2, %w[result_contract]], [nested.qsql, nested.sql[:columns], codes(nested)]
    assert_empty quoted.warnings
  end

  def test_array_constructor_warnings_follow_builder_parts_and_deduplicate_repeated_binds
    source = <<~'RUBY'
      builder = DB.build("SELECT id FROM tags /*order_by*/")
      builder.order_by("array_position(ARRAY[:ids]::int[], id), cardinality(ARRAY[:ids]::int[])")
      builder.query(ids:)
    RUBY
    call = inventory(source).calls.first
    assert_equal %w[array_constructor_bind builder], codes(call)
    assert_includes warning_text(call, "array_constructor_bind"), "order_by part: ARRAY[:ids]"
    assert_equal 2, call.warnings.find { |w| w[:code] == "array_constructor_bind" }[:line]
  end

  def test_quoted_minisql_parameters_are_not_unused_arguments_or_qsql_binds
    report = inventory(<<~'RUBY')
      params = { gap: 4, fallback: 5, threshold: 3, spare: 0 }
      DB.query_single(<<~SQL, params)
        SELECT user_id FROM ignored_users
        WHERE COALESCE(summarized_at, NOW() + ':fallback days'::interval) - ':gap days'::interval > NOW()
        GROUP BY user_id HAVING COUNT(*) >= :threshold
      SQL
      DB.query("SELECT :id::int AS id, $$:id$$ AS label, ':other' AS other", id: 1)
      DB.query("SELECT 'x::text' AS note, ':literal' AS value /* :comment */", text: 1, comment: 2)
    RUBY
    job, repeated, literal = report.calls
    assert_equal %w[threshold], job.sql[:binds]
    assert_equal %w[extra_binds quoted_bind], codes(job)
    assert_includes warning_text(job, "quoted_bind"), ":gap, :fallback"
    assert_includes warning_text(job, "extra_binds"), ":spare that the SQL doesn't use"
    assert_equal %w[quoted_bind], codes(repeated)
    assert_equal %w[extra_binds], codes(literal)
  end

  def test_result_contracts_and_suggested_constructors
    report = inventory(<<~'RUBY')
      def contracts(id)
        DB.query_single("SELECT id, title FROM topics WHERE id = :id", id:)
        DB.query_single("SELECT id, title FROM topics LIMIT 1").first
        DB.query_single("SELECT count(*) FROM topics").first
        DB.query_hash("SELECT id FROM topics")
        DB.query_each("SELECT id FROM topics ORDER BY id") { |row| row }
        DB.exec("UPDATE topics SET title = :title RETURNING id", title: "x")
        DB.exec("SELECT pg_advisory_lock(1)")
        DB.query("DELETE FROM topics WHERE id = :id", id:)
        DB.query("SELECT * FROM topics")
        DB.query_array("SELECT id, title FROM topics")
        DB.query_decorator(TopicDecorator, "SELECT id FROM users")
      end
    RUBY
    assert_equal({
      "SELECT id, title FROM topics WHERE id = :id" => ["tuples", %w[result_contract]],
      "SELECT id, title FROM topics LIMIT 1" => ["one", %w[result_contract]],
      "SELECT count(*) FROM topics" => ["value", []],
      "SELECT id FROM topics" => ["many", %w[result_contract]],
      "SELECT id FROM topics ORDER BY id" => ["many", %w[result_contract]],
      "UPDATE topics SET title = :title RETURNING id" => ["exec", %w[result_contract]],
      "SELECT pg_advisory_lock(1)" => ["exec", %w[result_contract]],
      "DELETE FROM topics WHERE id = :id" => ["many", %w[result_contract]],
      "SELECT * FROM topics" => ["many", []],
      "SELECT id, title FROM topics" => ["tuples", []],
      "SELECT id FROM users" => ["many", []]
    }, report.calls.to_h { |c| [c.static_sql, [c.qsql, codes(c)]] })
    assert_includes warning_text(find_call(report, "LIMIT 1"), "result_contract"),
                    "query_single flattens 2 selected columns into one Array (.first takes the first)"
    assert_includes warning_text(find_call(report, "DB.query_hash"), "result_contract"), "String-keyed Hashes"
    assert_includes warning_text(find_call(report, "DB.query_each"), "result_contract"), "streams rows"
    assert_includes warning_text(find_call(report, "RETURNING id"), "result_contract"), "this UPDATE ... RETURNING returns rows"
    assert_includes warning_text(find_call(report, "pg_advisory_lock"), "result_contract"), "this SELECT returns rows"
    assert_includes warning_text(find_call(report, "DELETE"), "result_contract"), "DELETE without RETURNING returns no columns; qsql many"
  end

  def test_positional_and_missing_binds_multiple_statements_and_temp_tables
    report = inventory(<<~'RUBY')
      def binds(id, opts)
        DB.query("SELECT * FROM users WHERE id = ? AND name = ?", 1, "x")
        DB.query_single("SELECT id FROM users WHERE id = ?", id)
        DB.exec("UPDATE users SET name = $1 WHERE id = $2")
        DB.query("SELECT :a, :b", a: 1)
        DB.query("SELECT :a, :b", **opts)
        DB.exec("CREATE TEMP TABLE ids (id int); INSERT INTO ids SELECT id FROM users")
      end
    RUBY
    two = find_call(report, "name = ?")
    assert_equal({ style: "positional", via: "inline" }, two.args)
    assert_includes warning_text(two, "positional_binds"), "2 positional ? binds filled from positional arguments"
    one = find_call(report, "id = ?\", id)")
    assert_equal({ style: "positional", via: "parameter", name: "id" }, one.args)
    assert_equal %w[positional_binds], codes(one)
    assert_includes warning_text(find_call(report, "$1"), "positional_binds"), "$n parameters aren't supported"
    assert_includes warning_text(find_call(report, "a: 1"), "missing_binds"), "SQL uses :b but the call doesn't pass it"
    splat = find_call(report, "**opts")
    assert_equal [false, []], [splat.args[:keys_complete], codes(splat)]
    statements = find_call(report, "CREATE TEMP")
    assert_equal %w[multiple_statements temp_table], codes(statements)
    assert_includes warning_text(statements, "multiple_statements"), "2 statements in one string"
  end

  def test_builder_sections_parts_and_terminal
    source = <<~'RUBY'
      class Search
        def search(term, category_id, sort)
          builder = DB.build(<<~SQL)
            SELECT t.id FROM topics t
            /*where*/
            /*order_by*/
            /*limit*/
          SQL
          builder.where("t.title ILIKE :term", term: "%#{term}%")
          builder.where("t.category_id IN (:category_ids)", category_ids: [category_id]) if category_id
          builder.where("t.user_id = ?", 1)
          builder.order_by("t.#{sort} DESC")
          builder.limit(10)
          builder.query_single
        end

        def escaped
          builder = DB.build("SELECT id FROM topics /*where*/")
          apply_filters(builder)
          builder.query
        end
      end
    RUBY
    search, escaped = inventory(source).calls
    assert_equal ["DB.build", "Search#search", "column"], [search.label, search.enclosing, search.qsql]
    assert_equal "SELECT t.id FROM topics t\n/*where*/\n/*order_by*/\n/*limit*/\n", search.static_sql
    builder = search.builder
    assert_equal %w[where order_by limit], builder[:markers]
    assert_equal [["where", false, "literal"], ["where", true, "literal"], ["where", false, "literal"],
                  ["order_by", false, "interpolated"], ["limit", false, nil]],
                 builder[:parts].map { |part| part.values_at(:method, :conditional, :sql) }
    assert_equal [{ method: "query_single", line: line_of(source, "builder.query_single") }], builder[:terminals]
    refute builder[:escapes]
    assert_equal %w[builder dynamic_sql in_list_bind positional_binds], codes(search)
    assert_includes warning_text(search, "builder"), "(/*where*/, /*order_by*/, /*limit*/)"
    in_list = search.warnings.find { |w| w[:code] == "in_list_bind" }
    assert_equal line_of(source, "IN (:category_ids)"), in_list[:line]
    assert_includes in_list[:message], "where part: IN (:category_ids)"
    assert_includes warning_text(search, "dynamic_sql"), "order_by part interpolates \#{sort}"
    assert_equal [true, "many"], [escaped.builder[:escapes], escaped.qsql]
    assert_equal %w[builder builder_escape], codes(escaped)
  end

  def test_builder_escape_points_to_permission_helpers_and_plugin_hooks
    source = <<~'RUBY'
      builder = DB.build("SELECT id FROM actions /*where*/")
      apply_common_filters(builder, guardian)
      builder.where("user_id = :user", user: id)
      Plugins.apply_modifier(:stream, builder)
      builder.query
      builder = DB.build("SELECT id FROM actions")
      actions.each { |builder| log(builder) }
      builder.query
    RUBY
    with_files("actions.rb" => source) do |dir|
      stream, local = Qsql::Migrate.inventory([dir]).calls
      assert_equal [2, 4], stream.warnings.filter_map { |w| w[:line] if w[:code] == "builder_escape" }
      assert_equal %w[builder], codes(local)
      refute local.builder[:escapes]
      status, output = run_cli("migrate", "inspect", dir)
      assert_equal 0, status
      assert_includes output, "builder_escape (line 2):"
      assert_includes output, "builder_escape (line 4):"
    end
  end

  def test_inline_builder_is_not_a_relation_and_mutated_strings_are_not_static
    report = inventory(<<~'RUBY')
      DB.build('SELECT id FROM topics /*where*/').where('visible').to_sql
      sql = 'SELECT id FROM topics'
      sql['topics'] = table_name
      DB.query(sql)
      short = 'SELECT 1'
      short.clear
      DB.exec(short)
    RUBY
    assert_empty report.hints
    assert_equal [{ method: "to_sql", line: 1 }], report.calls.first.builder[:terminals]
    report.calls.drop(1).each do |call|
      assert_equal "dynamic", call.sql_kind
      assert_nil call.static_sql
      assert_includes warning_text(call, "dynamic_sql"), "SQL is dynamic:"
    end
  end

  def test_locals_blocks_loops_and_default_arguments
    report = inventory(<<~'RUBY')
      module Flow
        def self.block(ids)
          sql = "SELECT 1"
          ids.each { sql = "DELETE FROM users" }
          DB.exec(sql)
        end

        def self.block_with_params(ids)
          sql = "SELECT 2"
          ids.each { |id| sql = "DELETE FROM users WHERE id = #{id}" }
          DB.exec(sql)
          ids.each { |id| DB.exec("DELETE FROM users WHERE id = :id", id:) }
          ids.each { |text| DB.exec(text) }
        end

        def self.loops(ids)
          sql = "SELECT 3"
          later = ->(id) { DB.query_single("SELECT 4") }
          for id in ids
            DB.exec("SELECT pg_sleep(0)")
            sql = "DELETE FROM topics"
          end
          DB.exec(sql)
        end

        def self.defaults(ids = DB.query_single("SELECT id FROM topics"), limit: DB.query_single("SELECT 10").first)
          ids
        end

        def self.locals(flag, params)
          plain = "SELECT 5"
          DB.query(plain)
          edited = +"SELECT 6"
          edited << " WHERE true"
          DB.query(edited)
          chosen = flag ? "SELECT 7" : "SELECT 8"
          DB.query(chosen)
          maybe = "SELECT 9" if flag
          DB.query(maybe)
          table = "topics"
          DB.query("SELECT id FROM #{table}")
          DB.query("SELECT id FROM topics ORDER BY #{params[:order]}")
          DB.query("SELECT 1 UNION ALL " * 3)
          DB.query("SELECT 1" + " AS one")
          DB.query("SELECT " + params[:cols])
          DB.query(params[:sql])
        end
      end
    RUBY
    assert_equal [
      [5, "Flow.block", "dynamic", "sql is reassigned conditionally (line 4)"],
      [11, "Flow.block_with_params", "dynamic", "sql is reassigned conditionally (line 10)"],
      [12, "Flow.block_with_params", "literal", "DELETE FROM users WHERE id = :id"],
      [13, "Flow.block_with_params", "indirect", "parameter text"],
      [18, "Flow.loops", "literal", "SELECT 4"],
      [20, "Flow.loops", "literal", "SELECT pg_sleep(0)"],
      [23, "Flow.loops", "dynamic", "sql is reassigned conditionally (line 21)"],
      [26, "Flow.defaults", "literal", "SELECT id FROM topics"],
      [26, "Flow.defaults", "literal", "SELECT 10"],
      [32, "Flow.locals", "literal", "SELECT 5"],
      [35, "Flow.locals", "dynamic", "edited is changed with << (line 34)"],
      [37, "Flow.locals", "dynamic", "chosen by a condition"],
      [39, "Flow.locals", "dynamic", "maybe is assigned conditionally (line 38)"],
      [41, "Flow.locals", "literal", "SELECT id FROM topics"],
      [42, "Flow.locals", "interpolated", nil],
      [43, "Flow.locals", "dynamic", "built with *"],
      [44, "Flow.locals", "literal", "SELECT 1 AS one"],
      [45, "Flow.locals", "dynamic", "concatenated with +"],
      [46, "Flow.locals", "indirect", "returned by params[:sql]"]
    ], report.calls.map { |c| [c.line, c.enclosing, c.sql_kind, c.static_sql || c.sql[:reason]] }
    assert_equal [{ line: 42, code: "\#{params[:order]}" }], find_call(report, "params[:order]").sql[:interpolations]
    assert_equal "value", report.calls[8].qsql
  end

  def test_static_sql_follows_squish_and_strip_and_stays_out_of_output
    files = { "legacy.rb" => <<~'RUBY' }
      COMMENTED = <<~SQL.squish
        SELECT id -- the id
        FROM topics
        WHERE id = :id
      SQL
      PLAIN = <<~SQL.squish
        SELECT id, 'private_marker_7f3a' AS tag
        FROM topics
      SQL

      def static(id)
        DB.query_single(COMMENTED, id:)
        DB.query(PLAIN)
        DB.query_single("  SELECT 1  \n".strip)
        DB.query("SELECT #{id}")
      end
    RUBY
    with_files(files) do |dir|
      report = Qsql::Migrate.inventory([dir])
      commented, plain, stripped, interpolated = report.calls
      assert_equal "SELECT id -- the id FROM topics WHERE id = :id", commented.static_sql
      assert_equal %w[extra_binds squish_comment], codes(commented)
      assert_includes warning_text(commented, "squish_comment"), "a -- comment now hides the SQL after it"
      assert_equal ["SELECT id, 'private_marker_7f3a' AS tag FROM topics", []], [plain.static_sql, codes(plain)]
      assert_equal "SELECT 1", stripped.static_sql
      assert_nil interpolated.static_sql
      assert report.calls.filter_map(&:static_sql).all? { |sql| sql.frozen? && sql.encoding == Encoding::UTF_8 && sql.valid_encoding? }
      refute report.calls.any? { |c| c.to_h.key?(:static_sql) }
      [%w[--json], []].each do |options|
        code, out = run_cli("migrate", "inspect", *options, dir)
        assert_equal 0, code, out
        refute_includes out, "private_marker_7f3a"
        refute_includes out, "static_sql"
      end
    end
  end

  def test_receivers_integration_methods_and_relation_hints
    report = inventory(<<~'RUBY')
      def integration(name, coder, relation, id)
        ::DB.query("SELECT 1")
        DB.prepared.query("SELECT id FROM topics WHERE id = :id", id: 1)
        DB.after_commit { notify }
        DB.transaction_open?
        DB.type_map.add_coder(coder)
        DB.sql_fragment("DELETE FROM topics WHERE id = :id", id: 1)
        DB.escape_string(name)
        DB.raw_connection
        Other::DB.query("SELECT 1")
        db.query("SELECT 1")
        Topic.where(id: 1).to_sql
        Topic.where(Arel.sql("id = #{id}"))
        Topic.order(Arel.sql("id DESC"))
        expect(relation.to_sql).to eq("x")
        assert_equal "x", relation.to_sql
      end
    RUBY
    assert_equal ["::DB.query", "DB.prepared.query", "DB.after_commit", "DB.transaction_open?", "DB.type_map",
                  "DB.sql_fragment", "DB.escape_string", "DB.raw_connection"], report.calls.map(&:label)
    assert_equal [[false, "many"], [true, "many"]], report.calls.first(2).map { |c| [c.prepared == true, c.qsql] }
    assert_equal "transaction.after_commit", find_call(report, "after_commit").qsql
    assert_equal [nil, "none"], [find_call(report, "type_map").qsql, find_call(report, "type_map").sql_kind]
    fragment = find_call(report, "sql_fragment")
    assert_equal [nil, "literal", %w[rendered_sql]], [fragment.qsql, fragment.sql_kind, codes(fragment)]
    assert_equal %w[rendered_sql], codes(find_call(report, "escape_string"))
    assert_equal [["to_sql", 12], ["arel_sql", 13]], report.hints.map { |h| h.values_at(:code, :line) }
    assert_includes report.hints.last[:message], "interpolates \#{id}"
    assert_equal({ "arel_sql" => 1, "to_sql" => 1 }, report.summary[:hints])
  end

  def test_invalid_encodings_and_nul_bytes_never_become_static_sql
    files = {
      "escapes.rb" => "DB.query(\"SELECT '\\xff'\")\nDB.query(\"SELECT 1\\0\")\nDB.exec(\"SELECT 2\") # caf\xFF\n".b,
      "latin1.rb" => "# encoding: iso-8859-1\nDB.query(\"SELECT 'caf\xE9'\")\n".b,
      "raw.rb" => "DB.query(\"SELECT '\xFF'\")\n".b
    }
    with_files(files) do |dir|
      report = Qsql::Migrate.inventory([dir])
      # Newer Prism rejects a raw invalid byte in a UTF-8 literal; Prism 0.19 (Ruby 3.3) parses it.
      raw_error = report.errors.find { |e| e[:file].end_with?("raw.rb") }
      raw_call = report.calls.find { |c| c.file.end_with?("raw.rb") }
      assert raw_error || raw_call
      assert_match(/\ARuby syntax error: /, raw_error[:message]) if raw_error
      unlexable = report.calls.select { |c| c.sql[:reason].to_s.start_with?("SQL text can't be lexed") }
      expected = [["escapes.rb", 1], ["escapes.rb", 2], ["latin1.rb", 2]]
      expected << ["raw.rb", 1] if raw_call
      assert_equal expected, unlexable.map { |c| [File.basename(c.file), c.line] }
      assert unlexable.all? { |c| c.static_sql.nil? && c.sql_kind == "literal" }
      assert_equal "SELECT 2", find_call(report, "SELECT 2").static_sql
      [%w[--json], []].each do |options|
        code, out = run_cli("migrate", "inspect", *options, dir)
        assert_equal raw_error ? 1 : 0, code, out
        assert_predicate out, :valid_encoding?
        JSON.parse(out) if options.any?
      end
    end
  end

  def test_directories_dedupe_and_deterministic_json
    with_files(
      "b.rb" => "DB.exec('SELECT 1')\n",
      "a.rb" => "def a = DB.query('SELECT 2')\n",
      "lib/tasks/cleanup.rake" => "task(:cleanup) { DB.exec('DELETE FROM sessions') }\n",
      "notes.txt" => "DB.exec('SELECT 3')\n",
      "skip.txt" => "DB.exec('SELECT 4')\n",
      "dir.rb/inner.txt" => "not Ruby\n"
    ) do |dir|
      args = ["migrate", "inspect", "--json", dir, File.join(dir, "a.rb"), File.join(dir, "notes.txt")]
      code, out = run_cli(*args)
      assert_equal 0, code, out
      assert_equal out, run_cli(*args).last
      data = JSON.parse(out)
      assert_equal %w[summary calls hints errors], data.keys
      assert_equal [["a.rb", 1, "a"], ["b.rb", 1, "main"], ["lib/tasks/cleanup.rake", 1, "main"], ["notes.txt", 1, "main"]],
                   data["calls"].map { |c| [c["file"].delete_prefix("#{dir}/"), c["line"], c["enclosing"]] }
      assert_equal({ "files_scanned" => 4, "files_with_calls" => 4, "calls" => 4, "methods" => { "exec" => 3, "query" => 1 },
                     "sql" => { "literal" => 4, "interpolated" => 0, "dynamic" => 0, "indirect" => 0, "none" => 0 },
                     "warnings" => { "result_contract" => 2 }, "hints" => { "arel_sql" => 0, "to_sql" => 0 }, "errors" => 0 },
                   data["summary"])
    end
  end

  def test_errors_for_missing_paths_syntax_errors_and_special_files
    with_files("ok.rb" => "DB.exec('DELETE FROM sessions')\n", "broken.rb" => "DB.exec('SELECT 1')\ndef oops(\n") do |dir|
      missing = File.join(dir, "missing.rb")
      fifo = File.join(dir, "pipe.rb")
      File.mkfifo(fifo) if File.respond_to?(:mkfifo)
      report = Qsql::Migrate.inventory([dir, missing])
      assert_equal [File.join(dir, "ok.rb")], report.calls.map(&:file)
      assert_equal 1, report.files_scanned
      broken = report.errors.find { |e| e[:file] == File.join(dir, "broken.rb") }
      assert_match(/\ARuby syntax error: /, broken[:message])
      assert_kind_of Integer, broken[:line]
      assert_includes report.errors, { file: missing, message: "No such file or directory" }
      assert_includes report.errors, { file: fifo, message: "not a regular file" } if File.exist?(fifo)

      code, out = run_cli("migrate", "inspect", dir, missing)
      assert_equal 1, code
      assert_includes out, "error #{missing}: No such file or directory"
      assert_match(/; #{report.errors.size} errors\z/, out.chomp)
    end
  end

  def test_cli_text_json_and_usage
    with_files("legacy.rb" => <<~'RUBY') do |dir|
      class Batch
        IDS = "SELECT id FROM topics WHERE id IN (:ids)"
        def run(ids) = DB.query_single(IDS, ids:)
      end
    RUBY
      path = File.join(dir, "legacy.rb")
      code, out = run_cli("migrate", "inspect", path)
      assert_equal 0, code, out
      lines = out.lines(chomp: true)
      assert_equal "#{path}:3  DB.query_single  Batch#run  sql: literal IDS (line 2) SELECT binds: ids  -> column", lines[0]
      assert_match(/\A  in_list_bind: IN \(:ids\) /, lines[1])
      assert_match(/\A1 DB call in 1 of 1 file \(1 literal\); 1 warnings? \(in_list_bind 1\); 0 hints; 0 errors\z/, lines.last)

      code, out = run_cli("migrate", "inspect", "--json", path)
      assert_equal 0, code, out
      call = JSON.parse(out)["calls"].first
      assert_equal %w[file line column location call method enclosing source sql args returns qsql warnings], call.keys
      assert_equal ["DB.query_single", "IDS", "column", ["in_list_bind"]],
                   [call["call"], call["sql"]["name"], call["qsql"], call["warnings"].map { |w| w["code"] }]

      assert_equal 2, run_cli("migrate").first
      assert_equal 2, run_cli("migrate", "inspect").first
      code, out = run_cli("migrate", "inspect", "--scan", path)
      assert_equal 2, code
      assert_includes out, "--scan"
    end
  end

  def test_never_loads_or_connects
    with_files("danger.rb" => <<~'RUBY') do |dir|
      BEGIN { File.write(File.join(__dir__, "executed"), "BEGIN") }
      File.write(File.join(__dir__, "executed"), "top level")
      `touch #{File.join(__dir__, "executed")}`
      require_relative "missing_dependency"
      raise "inspected files must never be loaded"
      DB.exec("DELETE FROM users")
    RUBY
      env = { "DATABASE_URL" => "postgres://invalid.invalid:1/nope", "PGHOST" => "/nonexistent" }
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-Ilib", "exe/qsql", "migrate", "inspect", "--json", dir,
                                              chdir: ROOT)
      assert_empty stderr
      assert_equal 0, status.exitstatus, stdout
      refute File.exist?(File.join(dir, "executed"))
      assert_equal ["DB.exec"], JSON.parse(stdout)["calls"].map { |c| c["call"] }
    end
  end

  # Doubling constants, locals and hash splats would take exponential time without the per-file bounds.
  def test_exponential_sources_stay_bounded
    levels = 30
    source = +"A0 = \"SELECT '#{'x' * 1000}'\"\nP0 = 'SELECT 1'\n"
    levels.times do |i|
      source << "A#{i + 1} = \"\#{A#{i}}\#{A#{i}}\#{A#{i}}\"\nP#{i + 1} = P#{i} + P#{i}\n"
    end
    source << "def run\n  l0 = 'SELECT 1'\n  h0 = { a: 1 }\n"
    levels.times { |i| source << "  l#{i + 1} = \"\#{l#{i}}\#{l#{i}}\"\n  h#{i + 1} = { **h#{i}, **h#{i}, k#{i}: 1 }\n" }
    200.times { source << "  DB.query(A#{levels})\n  DB.query(P#{levels})\n  DB.query(l#{levels}, **h#{levels})\n" }
    source << "end\n"

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    report = Timeout.timeout(60) { inventory(source) }
    json = JSON.generate(report.to_h)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 20
    assert_equal [600, 0], [report.calls.size, report.errors.size]
    assert_operator json.bytesize, :<, 10 << 20
    assert report.calls.all? { |c| c.static_sql.nil? || c.static_sql.bytesize <= 8 << 20 }
  end
end
