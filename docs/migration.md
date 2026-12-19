# Migrating from MiniSql

Port one call at a time:

1. **Inventory** every `DB` call with `qsql migrate inspect`. It parses Ruby offline and flags what a mechanical port would get wrong.
2. **Check** static candidates against a development database with `qsql migrate check`.
3. **Port and verify** each call by hand, comparing results and effects with the MiniSql version.

Neither command rewrites code, and neither proves the port behaves the same.

## Inventory `DB` calls

```sh
qsql migrate inspect app lib plugins
qsql migrate inspect --json app lib > tmp/minisql.json
```

Prism parses each file. Nothing is loaded, required or evaluated, and nothing connects to a database, even when the Ruby is hostile. A directory contributes its `**/*.rb` and `**/*.rake` files. A file named explicitly is parsed whatever its extension. A file reached twice is read once. Missing paths, non-regular files (FIFOs, devices), unreadable files and Ruby syntax errors are reported as errors; the remaining files are still inventoried. The exit status is 0, or 1 when there are errors (2 for usage errors).

It lists calls on `DB` or `::DB`, including `DB.prepared`: `query`, `query_single`, `query_array`, `query_hash`, `query_each`, `query_each_hash`, `query_decorator`, `exec`, `build`, `sql_fragment`, `to_sql`, `escape_string`, `param_encoder`, `after_commit`, `transaction_open?`, `raw_connection` and `type_map`. Calls on other receivers (`db.query`, `conn = DB`, `Other::DB`) aren't listed.

```text
app/models/given_daily_like.rb:3  DB.query_single  GivenDailyLike.find_for  sql: literal SELECT binds: user_ids, date  -> column
  in_list_bind: IN (:user_ids) relies on MiniSql rendering an Array as a list; a qsql bind is one typed value, so write = ANY(:user_ids)
...
app/models/topic_user.rb:21  DB.exec  TopicUser.update_last_read  sql: literal INSERT_SQL (line 10) INSERT binds: user_id, topic_id, post_number  -> exec
  extra_binds: args passes :now, :tracking that the SQL doesn't use; a qsql call takes exactly the statement's binds
  pg_rescue: rescue PG::UniqueViolation (line 22) may stop matching with qsql's Rails sources: they raise ActiveRecord::RecordNotUnique with the PG error as cause, so rescue ActiveRecord::RecordNotUnique; this rescue retries by calling update_last_read again
  shared_args: args is also passed to DB.query (line 17); build each call's keywords separately (e.g. args.slice(...))
4 DB calls in 2 of 2 files (4 literal); 7 warnings (extra_binds 2, in_list_bind 2, pg_rescue 1, shared_args 2); 0 hints; 0 errors
```

Each line shows the location, the call, where it is (`Class#method`, `Class.method`, a class body or `main`), how the SQL was found, and the nearest qsql mode after `->`. A warning shows its own line when that differs from the call's.

### Where the SQL comes from

| `sql.kind` | Meaning | Static SQL |
|---|---|---|
| `literal` | A string or heredoc, or a constant or local in the same file that resolves to one. `.freeze`, `.squish`, `.strip` and `+` of literals are applied; `#{CONSTANT}` or `#{local}` is inlined when it resolves to a literal. | Yes, when it is valid UTF-8 without NUL bytes |
| `interpolated` | Contains `#{...}` that doesn't resolve to a literal; the code is listed in `interpolations`. | No |
| `dynamic` | Built at runtime: `+` with a non-literal, `%`, `format`, `*`, `<<`, `gsub`, `join`, a condition, or a local that is edited, or assigned in a branch, loop or block. | No |
| `indirect` | Comes from a method, parameter, instance variable, `.to_sql`, a constant in another file, or exceeded the inspection limits. `reason` says which. | No |
| `none` | The method takes no SQL (`after_commit`, `transaction_open?`, `type_map`, `escape_string`, ...). | No |

Binds, the statement keyword and result columns come from qsql's own SQL lexer, so comments and quoted text don't count. For partly known SQL only the literal parts are read (`binds_complete: false`).

The `qsql` suggestion follows the result, not the method name: `query`, `query_hash` and the streaming methods → `many` (`one` with `.first` or `[0]`), `query_single` → `column` (`value` with `.first`; `tuples` or `one` when it selects several columns), `query_array` → `tuples`, `exec` → `exec`, `after_commit` → `transaction.after_commit`. A builder follows its terminal call (`builder.query_single`). Fragments and the other integration methods have no suggestion.

### Warnings

| Code | Found | Port |
|---|---|---|
| `in_list_bind` | `IN (:ids)` or `NOT IN (:ids)`. MiniSql renders an Array as a list. | A qsql bind is one typed value: write `= ANY(:ids)` or `<> ALL(:ids)`. For an empty array MiniSql renders `NOT IN (NULL)`, which matches no rows; `<> ALL('{}')` matches every row. |
| `array_constructor_bind` | `ARRAY[:ids]` can plan successfully with a **scalar** bind. | If MiniSql expands an Array here, use `unnest(:ids::bigint[])` instead of `unnest(ARRAY[:ids]::bigint[])`. Check empty inputs: `unnest(ARRAY[NULL])` produces one null row, but unnesting a bound `[]` produces none. Keep the constructor for a single scalar. |
| `positional_binds` | `?` placeholders filled from positional arguments, or `$1`. | Name each value (`:id`) and pass keywords. |
| `quoted_bind` | A supplied key also appears inside quoted SQL, e.g. `':days days'::interval`. MiniSql can substitute it there. qsql never does, even when PostgreSQL accepts the unchanged text. | Bind outside the quotes: `:days::int * INTERVAL '1 day'`. Check repeated uses of the same key inside and outside quotes. |
| `extra_binds` | A keyword hash passes keys the SQL doesn't use. | A qsql call takes exactly the statement's binds. |
| `missing_binds` | A fully known hash lacks a bind the SQL uses. | qsql requires every bind; check how the MiniSql call works today. |
| `shared_args` | One local hash is passed to several calls. | Build each call's keywords, e.g. `args.slice(...)`. |
| `pg_rescue` | The call is inside `rescue PG::...` in the same method; a `retry` or recursive call is noted. | Rails sources raise the Active Record exception (`PG::UniqueViolation` → `ActiveRecord::RecordNotUnique`) with the PG error as `cause` ([Rails integration](rails.md)). |
| `result_contract` | `query_single` flattening several columns, `exec` on SQL that returns rows, `INSERT`/`UPDATE`/`DELETE` without `RETURNING` read as rows, `query_hash` String keys, streaming `query_each`. | Pick the mode for the result and update consumers: qsql rows have readers and `to_h` with Symbol keys. |
| `dynamic_sql` | Interpolated or runtime-built SQL, including builder parts. | Declare static SQL: binds for values, [optional parts](queries.md#optional-parts-and-shared-sql) or fragments for structure. |
| `builder` | `DB.build`; the JSON lists its `/*sections*/`, parts (conditional or not) and terminal. | Declare each section as a qsql part and select it with `Query.build(...).use(...)`. MiniSql wraps each `where` in parentheses and joins them with `AND`; qsql inserts a part verbatim. |
| `builder_escape` | A local builder is used outside its call chain, e.g. `apply_common_filters(builder, guardian)` or a plugin hook. The inspector can't follow it there. | Check each reported use for permission filters, joins and binds. Port closed sets of filters to declared parts. Keep a genuinely open-ended extension point on MiniSql until its callers can use a static contract. |
| `rendered_sql` | `sql_fragment`, `to_sql`, `escape_string`, `param_encoder` render values into SQL text. | qsql never renders binds; move the SQL into a declaration with binds or a part. |
| `multiple_statements` | Several statements in one string. | qsql prepares one statement per query; split them, in a transaction if needed. |
| `temp_table` | `CREATE TEMP TABLE` or `SELECT ... INTO TEMP`. | Session state on a pooled connection, and qsql can't check statements that use it; prefer a CTE or `unnest(:arrays)`. |
| `squish_comment` | `.squish` joins lines, so a `--` comment now hides the SQL after it. | Drop the comment or the `.squish`; qsql declarations keep line breaks. |

Two **hints** point at SQL built outside `DB`: `to_sql` on a relation, and `Arel.sql(...)` with a non-literal argument. They aren't counted as calls. `to_sql` inside `expect(...)`, `assert*` and `refute*` arguments is ignored.

### JSON

`--json` prints `summary`, `calls`, `hints` and `errors`. Calls are sorted by file, line and column, so two runs on the same tree produce the same bytes and diff cleanly.

- `summary` counts `files_scanned`, `files_with_calls`, `calls`, `methods`, `sql` (every kind), `warnings` (by code), `hints` (by code) and `errors`.
- Each call has `file`, `line`, `column`, `location`, `call`, `method`, `prepared` (only when true), `enclosing`, `source` (the Ruby line), `returns` (what MiniSql returns), `qsql` and `warnings` (`code`, `line`, `message`).
- `sql`: `kind`, `via` (`inline`, `constant` or `local`), `name`, `defined_at`, `statement` (the main keyword, after any `WITH`), `statements`, `binds`, `binds_complete`, `columns` (from the select list or `RETURNING`; 0 for a write without `RETURNING`; absent for `*`), `interpolations` and `reason`.
- `args`: `style` (`none`, `named`, `positional` or `unknown`), `via` (`inline`, `local`, `parameter`, `splat` or `expression`), `name` (the local or parameter), `keys` and `keys_complete`. Keys follow `[]=`, `store` and `merge!` on a local hash before the call.
- `builder`: `markers`, `parts` (`method`, `line`, `conditional`, `sql`, `binds`), `terminals` and `escapes` (the builder is passed elsewhere, so parts added there aren't seen).
- `errors`: `file`, `line` (syntax errors) and `message`.

The report has no field containing the resolved SQL. Treat it as source code, not a redacted log: `source` can include inline SQL, and snippets and diagnostics can contain literals.

### Ruby API

```ruby
require "qsql/migrate"

report = Qsql::Migrate.inventory(["app", "lib"])
report.errors # => [{ file:, line:, message: }]
report.calls.each do |call|
  call.location   # => "app/models/topic_user.rb:21"
  call.label      # => "DB.exec"
  call.db_method  # => :exec
  call.sql        # => the "sql" Hash from the JSON (Symbol keys), or nil
  call.qsql       # => "exec"
  call.warnings   # => [{ code:, line:, message: }]
  call.static_sql # => the inferred SQL template before MiniSql renders the binds, or nil
end
report.to_h       # => what --json prints
```

`static_sql` is a frozen, valid UTF-8 String for a resolved, lexable literal, after `.squish`/`.strip`. It still contains MiniSql's `:name` or `?` placeholders. For `build` it is the template with `/*section*/` markers; for `sql_fragment` it is only a fragment. Neither of these is a candidate for `migrate check`.

### Limits

- **Constants** resolve only within the same file, by lexical scope. Inheritance, `require` and other files aren't followed. A constant assigned twice is `indirect`.
- **Locals** resolve within the enclosing method or class body in straight-line order. An edit (`<<`, `gsub!`, ...) or an assignment inside a branch, loop, block or rescue makes the value `dynamic`. Method and block arguments are `indirect`.
- **Builders** are tracked through a local holding `DB.build(...)` or a chain on it. Parts added by another method aren't seen (`escapes: true`).
- **Rescues** are matched lexically: `begin`/`rescue` or a method-level `rescue` around the call. Rescues in callers aren't seen.
- **Not detected:** code that writes to MiniSql row attributes, String values bound to `json`/`jsonb` columns, and type changes from MiniSql's inline rendering (dates, times, numerics).
- **Encoding:** SQL must be valid UTF-8 without NUL bytes. Magic-comment encodings aren't transcoded. Any other SQL keeps its kind and gets a `reason`, but has no `static_sql`. Newer Prism versions report raw invalid bytes in a UTF-8 file as a syntax error.
- **Bounded work:** resolving constants, locals and hash splats is capped in depth and in total work per file. Past a cap, the SQL is `indirect` (`resolution is too deep` or `too much SQL to expand in this file`), or `interpolated` where an inner value is cut off. Ruby nested too deeply to walk is reported as an error.
- **Discovery** only reads `.rb` and `.rake` in directories. Pass other Ruby files (`Rakefile`, `.ru`) explicitly; ERB templates aren't Ruby.
- Warnings are heuristics. A clean report doesn't mean a port is safe.

## Check static candidates

```sh
qsql migrate check app/models/topic_user.rb
qsql migrate check --json --database postgres:///app_development app/models
```

`migrate check` runs the same inventory, then checks each `query*` or `exec` call whose `static_sql` is one plannable statement (`SELECT`, `VALUES`, `TABLE`, `WITH`, `INSERT`, `UPDATE`, `DELETE` or `MERGE`). It declares the **mechanical** port (`query` → `many`, `query_single` → `column`, `query_array` → `tuples`, `query_hash` and streaming → `many`, `exec` → `exec`) and runs `qsql check` on it: describe, shape checks and `EXPLAIN (GENERIC_PLAN)`. The Ruby isn't loaded and the statements aren't executed, but PostgreSQL can take locks and evaluate functions during planning. Use **trusted files and a development or staging database** (`--database`, `DATABASE_URL` or `PG*` variables), not production. `--seq-scan-rows N` sets the sequential scan warning threshold (default 10,000).

For example, given `app/models/batch.rb`:

```ruby
module Batch
  IDS = 'SELECT id FROM topics WHERE id IN (:ids)'
  def run(ids)
    DB.query_single(IDS, ids:)
    DB.exec(sql_from_elsewhere)
  end
end
```

```text
ok app/models/batch.rb:4  DB.query_single -> column(:ids int4)
  in_list_bind: IN (:ids) relies on MiniSql rendering an Array as a list; a qsql bind is one typed value, so write = ANY(:ids)
skip app/models/batch.rb:5  DB.exec: returned by sql_from_elsewhere
1 checked, 0 failed, 1 skipped, 1 warnings, 0 errors
```

A check fails when PostgreSQL rejects the SQL or the mode doesn't fit the result: a multi-column `query_single`, `exec` with `RETURNING`, or `$1` placeholders. Each check keeps the inventory warnings. Other `query*` and `exec` calls are listed under `skipped` with a reason; builders, fragments and integration methods aren't checked.

`--json` returns `summary`, `checks`, `skipped` and `errors`. Inspect each check's `status`, `warnings`, inferred `params` and `columns`, and any `message` or `sqlstate`. A file or parse error prevents **all** database checks. Exit status is 0 if at least one candidate was checked and none failed (warnings and skips are non-fatal), 1 on a failed check, error or no candidates, and 2 for usage errors.

**A passing check isn't parity.** In the example `IN (:ids)` planned with `ids` as a single `int4`, although callers pass an Array.

## Port and verify

- **Start** with `literal` calls that have few warnings. Leave builders composed across methods, plugin-modified SQL, temporary tables and other session state on MiniSql until they are redesigned.
- **Declare** the query with the suggested mode and named binds, and call it with exactly those binds:

  ```ruby
  module LikeQueries
    extend Qsql::Queries

    LikedOn = column <<~SQL
      SELECT user_id FROM given_daily_likes
      WHERE user_id = ANY(:user_ids) AND given_date = :date
    SQL
  end

  Qsql.with { |db| LikeQueries::LikedOn.call(db, user_ids:, date:) }
  ```

- **Update consumers** of the result: `query_hash` String keys, `query_single` flattening, and code that assigns to MiniSql row attributes. On Rails sources, rescue the Active Record exception instead of `PG::...` and check any retry.
- **Exercise populated serializers.** MiniSql rows implement `read_attribute_for_serialization`; plain qsql rows don't. If a serializer expects this hook, add it to just the query that feeds it. An empty collection won't exercise it. A [static scan](operations.md) checks the SQL, not the Ruby methods.

  ```ruby
  Scores.row do
    def read_attribute_for_serialization(attribute)
      public_send(attribute)
    end
  end
  ```

- **Compare results and effects, not SQL text.** MiniSql in Discourse renders values into the SQL; qsql sends typed binds. Run each implementation from the same initial state on disposable fixtures. Compare ordered values and Ruby types, affected counts, persisted state, and rollback. Cover `nil`, empty arrays, date and time boundaries and `json`/`jsonb` values. Don't run both versions of a write against live data.
- **Check behavior the planner can't see.** For [permission scopes](queries.md#reuse-a-named-read-as-a-subquery), vary owner and viewer independently, including denied users and empty grants. For a retry, use two connections to reproduce the conflicting write and check the exception class, retry count and commit callbacks. For a feed, compare cursors, page boundaries and query counts, not just the first page.
- **Audit** the new declarations with `qsql check --strict` ([checking](operations.md#check-and-show)).
