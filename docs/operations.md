# Checking and operations

## Check and show

```sh
qsql list --json examples/forum.rb
qsql show --sql-only 'Forum::LatestTopics[in_category]' examples/forum.rb
qsql show Forum::TopicList examples/forum.rb
qsql check --strict --json --lint examples/forum.rb
```

- **`list`** prints one line per base query: name, base binds, return mode, optional parts and location. No database or variant enumeration. `--json` returns `queries` and `errors`; each query’s `parts` maps names to markers. Parts sharing a marker conflict. Load or bind errors retain usable entries but exit 1.
- **`show --sql-only`** expands exact variants and plan children offline, including binds. Hydrations show model and mappings without loading models. Normal `show` adds database signatures. `--json` returns structured metadata and errors in either mode.
- **`check`** uses PostgreSQL 16+ to describe statements, validate shapes and associations, and run `EXPLAIN (GENERIC_PLAN)` where applicable. Utilities like `SHOW` aren't planned. JSON includes labels, locations, SQL, binds, columns, nullability, write classification and errors where available.
- **`--strict`** fails on empty input or incomplete variant coverage. Compatible variants are checked up to `--max-variants` (default 4,096 per query); increase it if needed. A sequential scan remains a performance warning, not a failure. `show` resolves an exact variant independently of this cap.
- **`--lint`** flags strings interpolated directly in recognized query, optional-part, and fragment declarations, before requiring those files or connecting. Use binds for requests and declared fragments or parts for static structure. Requires Prism (bundled with standard Ruby 3.3+). It isn't a proof of source provenance or general Ruby data-flow analysis.

Only requested files supply audit roots; include dependencies to check them independently. Commands load **trusted Ruby files**, not sandboxed code. Pass any namespace setup file first. Offline output doesn't validate SQL; schema checks don't prove authorization. Test permitted and excluded viewers. [Forum example](https://github.com/SamSaffron/qsql/blob/main/examples/forum.rb) · [Test](https://github.com/SamSaffron/qsql/blob/main/test/qsql_test.rb).

### Table impact

`qsql affected --table public.topics app/queries` loads trusted Ruby and lists matching variants and locations. PostgreSQL resolves names and expands views; each variant gets a separate transaction to inspect parse/rewrite locks without executing it. Use a development database. Optimized-away references count; triggers, dynamic SQL and runtime partition routing aren't covered. `--json` includes matches and errors. Unsupported utilities, errors and incomplete coverage (`--max-variants`) exit 1.

### Rails checks

CLI connection: `--database`, `DATABASE_URL`, then `PG*`. In Rails:

```sh
RAILS_ENV=production QSQL_CHECK_STRICT=1 QSQL_CHECK_LINT=1 bundle exec rake qsql:check:json
```

The task loads `config/application.rb` and queries, not `config/environment.rb`, initializers or models. Configure the primary database (including URL overrides and search path) before boot. Rails and CLI checks honor `QSQL_CHECK_STRICT=1`, `QSQL_CHECK_LINT=1` and `QSQL_MAX_VARIANTS`.

`?` marks nullable types. Infer non-null from `NOT NULL` absent null-introducing joins or grouping. Override deliberately with `AS "name?"` or `AS "name!"`.

## Instrumentation

```ruby
listener = Qsql.subscribe do |event|
  warn "#{event.label}: #{event.rows} rows in #{event.duration}s"
end
# Later: Qsql.unsubscribe(listener)
```

Statement events carry `label`, `sql`, `prepared`, `rows`, `duration` (seconds), and the raw PostgreSQL `connection`. Errors include `Qsql::ErrorSummary` (`class_name`, `sqlstate`), **not** the exception or server message. Events include SQL literals, not binds. Bind request values; redact exceptions and causes before logging. Ruby shaping errors (e.g. duplicate `index_by` keys) raise without changing successful SQL events.

`Qsql.subscribe(:pipeline) { |event| ... }` reports `statement_count`, `sync_count`, and `connection`. It counts commands sent, including those PostgreSQL skipped after an error, and the acknowledged execution Sync. It excludes unsent calls, prepares, compilation Describe, post-Sync cache maintenance, standalone queries, and batches without an acknowledged Sync. This measures warm batch boundaries, not every network exchange.

### Rails logging and profiling

The Railtie forwards **statements**, not trips, via `ActiveSupport::Notifications` (`sql.qsql`). Rename auxiliary events with `Qsql::Rails.with_notification_name("sql.qsql.shadow") { ... }` or disable forwarding with `config.qsql.notifications = false`. Without subscribers, timing and event allocation are skipped.

```ruby
ActiveSupport::Notifications.subscribe("sql.qsql") do |event|
  payload = event.payload
  Rails.logger.debug { "#{payload[:label]} (#{event.duration.round(2)}ms) #{payload[:sql]}" }
end
```

If rack-mini-profiler already patches `pg`, don't also forward `sql.qsql` to it or statements may appear twice.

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

Watch `SHOW STATS` for `total_client_parse_count`, `total_server_parse_count`, and `total_bind_count`. Server Parses should be low relative to Binds once warm. `db.prepared` lists frontend names; `pg_prepared_statements` shows the physical backend. Don't depend on session temp tables, locks, or arbitrary `SET` state between transactions. Use a fixed `search_path` per pool and restart qsql and recycle backends after signature-changing DDL.
