# Checking and operations

## Check and show

```sh
qsql list --json examples/forum.rb
qsql show --sql-only 'Forum::LatestTopics[in_category]' examples/forum.rb
qsql show Forum::TopicList examples/forum.rb
qsql check --strict --json --static-sql examples/forum.rb
```

- **`list`** shows base queries, binds, return modes, parts and locations offline without enumerating variants. `--json` returns `queries` and `errors`; `parts` maps names to markers. Parts sharing a marker conflict. Load or bind errors preserve usable entries but exit 1.
- **`show --sql-only`** expands variants and plan children offline, including binds. Hydrations show models and mappings without loading models. Normal `show` adds database signatures. Both support `--json` for metadata and errors.
- **`check`** connects to PostgreSQL to describe statements, validate shapes and associations, and plan single plannable statements with `EXPLAIN (GENERIC_PLAN)`. Run it against a development or staging database. Utilities like `SHOW` aren't planned. It warns about sequential scans of big tables, and about a `*` that [lets a migration change the result](#migrations-while-processes-run). JSON includes labels, locations, SQL, binds, columns, nullability, write classification and errors where available.
- **`--strict`** fails on empty input or incomplete coverage, not on warnings. `--max-variants` caps compatible combinations (default 4,096 per query). Exact `show` lookups ignore this cap.
- **`--lint`** flags direct Ruby interpolation and dynamic string builders whose parts aren't literals in declared SQL. **`--static-sql`** includes `--lint` and requires literals (strings, heredocs, or literal concatenation); constants, helpers, and even `.freeze` or `.squish` fail. Use `fragment` for shared SQL, `.variant` for structure, and binds for values.

Both checks use Prism (bundled with Ruby 3.3+) before loading files or connecting, so a failing lint run (including syntax or missing-file errors) never loads any files. They inspect top-level declarations and method bodies (`def self.x`, `class << self`, `module_function`), and track `extend Qsql::Queries` and declared queries across files linted together (without following `require`). Indirect DSLs, arbitrary helpers, local variables, and dynamic receivers can still go unchecked; neither is taint analysis.

Only requested files supply audit roots; include dependencies to check them independently. By default `check`, `show`, `list`, and `affected` load **trusted `.rb` files** (or directories), not sandboxed code. Explicit paths are taken literally (no implicit `.rb`), non-`.rb` or non-regular explicit paths are refused, and missing files or syntax errors fail before any file loads. Pass any namespace setup file first. Offline output doesn't validate SQL; schema checks don't prove authorization. Test permitted and excluded viewers. [Forum example](https://github.com/SamSaffron/qsql/blob/main/examples/forum.rb) · [Test](https://github.com/SamSaffron/qsql/blob/main/test/qsql_test.rb).

### Scan without loading application code

A query can live just above the method that uses it. For example, in `lib/statistics.rb`:

```ruby
class Statistics
  module SQL
    extend ::Qsql::Queries

    Visitors = value <<~SQL
      SELECT count(DISTINCT user_id) AS visitors
      FROM user_visits
      WHERE visited_at >= :since /*before*/
    SQL
    Visitors.optional :before, "AND visited_at < :until_date"
  end

  def self.visitors(db, since:, until_date: nil)
    q = SQL::Visitors.build(since:)
    q.use(:before, until_date:) if until_date
    q.call(db)
  end
end
```

```sh
qsql list --scan lib/statistics.rb
qsql show --scan --sql-only 'Statistics::SQL::Visitors[before]' lib/statistics.rb
qsql check --scan --strict lib/statistics.rb
qsql affected --scan --table user_visits lib/statistics.rb
```

`--scan` applies to **every** input path. Prism reads the Ruby without running it, following `require`, looking up application constants or registering queries. `list` and `show --sql-only` work offline. Typed `show`, `check` and `affected` still use PostgreSQL. Use a development or staging database and review the SQL you submit.

- Start a named module with `extend ::Qsql::Queries` (`Qsql::Queries` also works when unambiguous). Nest it directly in named classes or modules, not inside a condition or block. `SQL` is just a name. A top-level `module Reports::TopUploads` is fine; avoid relative qualified declarations inside another namespace. You may reopen the same query module unconditionally inside the **same enclosing class/module and file** (for example, placing a `module SQL` block next to each method); repeating `extend ::Qsql::Queries` at the top of a reopened block is optional.
- Assign constants directly with `many`, `one`, `tuples`, `column`, `value` or `exec`. Use literal strings or heredocs without interpolation. Declare shared SQL before using it, e.g. `fragment :live, 'deleted_at IS NULL'`. Scanned SQL is limited to 1 MiB per expansion, including optional replacements.
- `many` accepts `.index_by(:id)` or `.group_by(:topic_id)` and `.skip_if_empty(:ids)` with literal symbols, and any query constructor or preceding query accepts `.custom_plan` (separately or chained, e.g. `Posts = many(<<~SQL).custom_plan` or `Replies.group_by(:topic_id).skip_if_empty(:ids)`). `check` verifies the array type, not whether skipping is safe. Separate `Visitors.optional :part, ...` calls accept literal symbols and either literal SQL or a hash of symbol markers to literal SQL; `Visitors.custom_plan :part_a, :part_b` accepts literal symbol names of declared parts. Use trusted query files for other chains, associations and other Ruby in the declaration module.
- A separate `.row` block on `many` or `one` can contain plain instance method definitions. Scan reads the SQL without installing or running the methods. It rejects block parameters, singleton methods and other statements in the block. Test the actual rows and any serializers in the application.
- For [named subqueries](queries.md#reuse-a-named-read-as-a-subquery), use an earlier query from this module or an absolute path from the scanned files, e.g. `subquery :visible, ::Feed::Topics.variant(:selected), binds: { viewer: :reader }`. Use literal symbols for the name, variant parts and bind mapping. Pass the source and consumer files together. Scan resolves other modules independent of file order, without looking up host constants. Cyclic imports are unsupported.
- Duplicate files, duplicate names, cross-file or conditional/mismatched-scope reopenings, detected external patches and unsupported declarations fail the scan. No partial set is checked. `--strict` checks overall coverage, not whether each file contains a query. Scanning can't follow aliases, indirect calls or runtime changes. Compare with the application's real declarations in tests.

This is a CLI option, not a Rails loader. The application still needs to load the owner normally. In Rails, configure `config.qsql.scan_globs` to include scanned application files in `rake qsql:check` without adding them to boot or reload.

### Find Ruby callers

`qsql callers 'Statistics::SQL::Visitors[before]' app lib` parses Ruby without loading it. For the base name a `build` match identifies the construction site, not execution. For a variant it is uncertain. Matching literal `.use(:before)` sites are also uncertain when a matching build is present; the search doesn't trace invocation objects through helpers.

If your application executes queries through a constant such as `DB`, name it explicitly:

```sh
qsql callers Statistics::SQL::Visitors --facade DB --json app lib
```

- `DB.call(Statistics::SQL::Visitors, **binds)` counts as a `call`. Without `--facade`, passing a query to an unknown `.call` is only a possible pipeline. Namespaced facades such as `App::DB` work too. Constant matching is lexical, not runtime lookup.
- `DB.pipeline { |p| [p.call(Statistics::SQL::Visitors, **binds)] }` counts as a `pipeline`, as do normal `db.pipeline`, `db.unprepared.pipeline`, and `p.unprepared.call(...)` blocks. With `--facade`, blocks on other constants or computed receivers such as `lookup(name)` are uncertain.
- `DB.call(Query.build(...))` shows both construction and a call, but the final variant is uncertain. For `q = Query.build(...)` followed by `DB.call(q)`, the call is only a possible match. Keep them in the same statement list with only `q.use(...)` statements (including `if`/`unless` modifiers) between them for this heuristic to apply. Aliases, helper returns and dynamic selections may be missed; inspect the source.

### Table impact

`qsql affected --table public.topics app/queries` loads trusted `.rb` files and lists matching variants and locations. PostgreSQL resolves names and expands views; each single plannable variant is analyzed in a separate transaction with an unnamed `Describe` to inspect parse/rewrite locks without executing it. Use a development or staging database. Optimized-away references count; triggers, dynamic SQL and runtime partition routing aren't covered. `--json` includes matches and errors. Unsupported utilities, multi-statement SQL, errors and incomplete coverage (`--max-variants`) exit 1.

### Rails checks

CLI connection: `--database`, `DATABASE_URL`, then `PG*`. In Rails:

```sh
RAILS_ENV=production QSQL_CHECK_STRICT=1 QSQL_CHECK_STATIC_SQL=1 bundle exec rake qsql:check:json
```

The task loads `config/application.rb` and standalone `config.qsql.query_globs` files, and scans `config.qsql.scan_globs` files offline without loading `config/environment.rb`, initializers or models. Configure the primary database (including URL overrides and search path) before boot. Rails and CLI honor `QSQL_CHECK_STRICT=1`, `QSQL_CHECK_LINT=1`, `QSQL_CHECK_STATIC_SQL=1` and `QSQL_MAX_VARIANTS`.

`?` marks nullable types. Infer non-null from `NOT NULL` absent null-introducing joins or grouping. Override deliberately with `AS "name?"` or `AS "name!"`.

## Instrumentation

```ruby
listener = Qsql.subscribe do |event|
  warn "#{event.label}: #{event.rows} rows in #{event.duration}s"
end
# Later: Qsql.unsubscribe(listener)
```

Statement events carry `label`, `sql`, `prepared`, `rows`, `duration` (seconds), and the raw PostgreSQL `connection`. Errors include `Qsql::ErrorSummary` (`class_name`, `sqlstate`), **not** the exception or server message. Events include SQL literals, not binds. Bind request values; redact exceptions and causes before logging. Ruby shaping errors (e.g. duplicate `index_by` keys) raise without changing successful SQL events. Subscribers run synchronously and receive the raw `PG::Connection` and SQL text; treat them as trusted code ([sessions and runtime boundaries](#sessions-and-runtime-boundaries)).

`Qsql.subscribe(:pipeline) { |event| ... }` reports `statement_count`, `sync_count`, and `connection`. It counts commands sent, including those PostgreSQL skipped after an error, and the acknowledged execution Sync. It excludes unsent calls, prepares, compilation Describe, post-Sync cache maintenance, standalone queries, and batches without an acknowledged Sync. A batch [sent again after a migration](#migrations-while-processes-run) reports another event. This measures warm batch boundaries, not every network exchange.

### Rails logging and profiling

The Railtie forwards **statements**, not trips, via `ActiveSupport::Notifications` (`sql.qsql`). Subscribers receive `:connection` and `:sql` in the payload and are trusted code. Rename auxiliary events with `Qsql::Rails.with_notification_name("sql.qsql.shadow") { ... }` or disable forwarding with `config.qsql.notifications = false`. Without subscribers, timing and event allocation are skipped.

```ruby
ActiveSupport::Notifications.subscribe("sql.qsql") do |event|
  payload = event.payload
  Rails.logger.debug { "#{payload[:label]} (#{event.duration.round(2)}ms) #{payload[:sql]}" }
end
```

If rack-mini-profiler already patches `pg`, don't also forward `sql.qsql` to it or statements may appear twice.

## Sessions and runtime boundaries

qsql requires `standard_conforming_strings = on` and raises `Qsql::Error` if it is off on connect, lease sync, cold describe/prepare, or first execution. On the default Rails source, lease sync checks it in the first block after the connection leaves Active Record's pool. If something turns it off while the connection stays held, later blocks can miss that until the next checkout. A failed session check outside an Active Record transaction retires the raw connection so Active Record replaces it. `Qsql::Pool` snapshots 9 libpq-reported session parameters on connect (`standard_conforming_strings`, `search_path` on PostgreSQL 18+, `session_authorization`, `is_superuser`, `default_transaction_read_only`, `client_encoding`, `TimeZone`, `DateStyle`, and `IntervalStyle`) and retires (closes) the connection at checkin if any changed during the lease. `SET LOCAL` inside a transaction is unaffected. Non-reported settings (`work_mem`, `statement_timeout`, non-superuser `SET ROLE`, temp tables, advisory locks) are not detected — enforce boundaries with PostgreSQL roles and grants.

Write policy (Rails read-only guards and direct `allowed_writes`) is enforced inside `DB#exec` for every compiled statement (uncompiled statements raise `Qsql::Error`) and at pipeline enqueue (covering association children) and send. Raw `db.pg`, volatile functions in read queries (`SELECT set_config(...)`, `nextval`, advisory locks), and instrumentation subscribers are outside this boundary; use PostgreSQL roles and grants for access control.

Prepared statement names are `q_` followed by 40 hex characters of SHA-256. `DISCARD ALL` and any `DEALLOCATE` (named or `ALL`) cannot be declared as queries; use `db.reset_session!`. On a direct idle PostgreSQL connection with protocol Close support (`close_prepared`), `PG::DuplicatePstatement` closes the existing statement and prepares it fresh rather than adopting it; in a pipeline, colliding names are closed after the batch finishes.

## Migrations while processes run

A process keeps returning the columns that it compiled, so it can serve requests during a migration and until it restarts:

| The migration | A running process |
|---|---|
| Adds a column to a `SELECT t.*` or `RETURNING *` | Ignores it |
| Changes an integer's width, or `varchar` to or from `text` | Reads the same Ruby values |
| Drops, renames or otherwise retypes a result column | Raises `Qsql::SchemaMismatch`, or PostgreSQL's own error if the SQL names the column |
| Adds a value to an enum in the result | Raises `Qsql::SchemaMismatch` on new connections |

The same rules apply to other endpoints, such as shards and replicas. A result that has two columns of one name after the migration is also refused.

PostgreSQL won't run a prepared statement whose result columns have changed (`cached plan must not change result type`). Outside a transaction, qsql prepares it again and then runs it. It can't recover for you in these cases, each at most once per statement and connection:

- **In a transaction**, which PostgreSQL has already aborted. Retry the whole transaction. Rails sources raise `ActiveRecord::PreparedStatementCacheExpired`, as Active Record does.
- **In a pipeline where a write had already run.** PostgreSQL rolled the batch back, and qsql never sends a write twice. If only reads had run, qsql sends the batch again, so those reads run twice.
- **For `CALL` and `DO`**, which can commit part of their work before they fail.

A write's columns are checked before it first runs on a connection, so an incompatible `RETURNING` isn't committed and then rejected.

**Don't change a result column to an incompatible type in place**, such as `int` to `text`. Add a new column instead, or restart the processes. Unnamed statements (`custom_plan`, `prepare: false`) have no stale plan for PostgreSQL to refuse, and a transaction pooler can hide one. For those, qsql checks the columns on first use of a connection and whenever their number changes, not on every call. A connection that is already open can misread a column whose type changed, or one that replaced another under a `*`, and a write has already run by the time a changed number of columns raises.

**List the columns.** Adding one then can't change the result at all, even in a transaction. Keep `*` for [rows that become Active Record records](rails.md#hydrate-a-query-and-its-associations).

## Behind PgBouncer

Use PgBouncer **1.26.1+** for named prepares in transaction mode:

```ini
pool_mode = transaction
max_prepared_statements = 200
server_reset_query_always = 0
```

Named prepares in that mode require `pg` with `close_prepared` (libpq 17+). Use `prepare: false` otherwise. With the default Rails-leased source, keep Rails `prepared_statements: false` in `database.yml` and `config.qsql.prepare = true` for qsql's named prepares. Direct sources honor their database config's `prepared_statements: false` and use unnamed execution in that case.

`db.pooler` reports the startup version, mode, and server cache limit when available. If a supported transaction pool hides those parameters, set `pooler: :pgbouncer` (Rails: `config.qsql.pooler = :pgbouncer`). On direct PostgreSQL with an older driver, `max_prepared` is only a soft limit; reconnect or reset the session to reclaim names.

Use `db.reset_session!(:discard_all)` or `db.reset_session!(:deallocate_all)` outside transactions and pipelines. If you reset via the raw driver, call `db.session_reset!` immediately after a successful reset on the same connection. Rails adapter `reset!` is handled automatically. A lost frontend needs a fresh lease; failed batches aren't replayed. A backend `26000` can indicate a stale physical cache; investigate and recycle PgBouncer's backends (`RECONNECT`) instead of retrying the write.

Watch `SHOW STATS` for `total_client_parse_count`, `total_server_parse_count`, and `total_bind_count`. Server Parses should be low relative to Binds once warm. `db.prepared` lists frontend names; `pg_prepared_statements` shows the physical backend. Don't depend on session temp tables, locks, or arbitrary `SET` state between transactions. Use a fixed `search_path` per pool.

PgBouncer shares one backend statement between clients that send the same SQL, so after a [migration that changes result columns](#migrations-while-processes-run) even a new process can meet a stale plan. qsql then runs that statement unnamed for the rest of that connection. Run `RECONNECT` after such a migration to recycle the backends.
