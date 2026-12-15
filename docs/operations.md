# Checking and operations

## Check and show

```sh
qsql show --sql-only 'Forum::LatestTopics[in_category]' examples/forum.rb
qsql show Forum::TopicList examples/forum.rb
qsql check --strict --json --lint examples/forum.rb
```

- **`show`** inspects an exact query, variant, load plan (parent and children), hydration, or projection (model, column, and association mappings) without loading Rails models. **`--sql-only`** expands SQL and binds without PostgreSQL or schema inference; normal `show` adds database signatures. **`--json`** works live or with `--sql-only`, returning structured metadata and errors.
- **`check`** uses PostgreSQL 16+ to parse and describe declarations, validate their shapes and association contracts, and plan optimizable SQL with `EXPLAIN (GENERIC_PLAN)`. It doesn't execute the statements. Utilities such as `SHOW` are described but not planned. JSON contains the query label, location, SQL, binds, columns, nullability, write classification, and errors where available.
- **`--strict`** fails on empty input or incomplete variant coverage. Compatible variants are checked up to `--max-variants` (default 4,096 per query); increase it if needed. A sequential scan remains a performance warning, not a failure. `show` resolves an exact variant independently of this cap.
- **`--lint`** flags strings interpolated directly in recognized query, optional-part, and fragment declarations, before requiring those files or connecting. Use binds for requests and declared fragments or parts for static structure. Requires Prism (bundled with standard Ruby 3.3+). It isn't a proof of source provenance or general Ruby data-flow analysis.

Only declarations in the requested paths are audit roots. Required files can supply association children, but include their paths to check their independent queries and variants. Both commands load **trusted Ruby files**; the checker is not a sandbox. `--sql-only` does not validate SQL against a schema. A successful schema check does not prove authorization: exercise the real path with both a permitted and an excluded viewer. [Forum example](https://github.com/SamSaffron/qsql/blob/main/examples/forum.rb) · [Test](https://github.com/SamSaffron/qsql/blob/main/test/qsql_test.rb).

The database comes from `--database`, `DATABASE_URL`, or the usual `PG*` variables. In Rails use:

```sh
RAILS_ENV=production QSQL_CHECK_STRICT=1 QSQL_CHECK_LINT=1 bundle exec rake qsql:check:json
```

The Rails task loads `config/application.rb` and the query files, **not** `config/environment.rb`, initializers, or models. It uses the environment's primary database configuration (including URL override and search path). Put settings it needs where it can read them before app boot. `QSQL_CHECK_STRICT=1`, `QSQL_CHECK_LINT=1`, and `QSQL_MAX_VARIANTS` work with the CLI and Rails tasks.

A `?` after a type means it can be `nil`. The checker looks for a `NOT NULL` column that can't be made null by a join or grouping; use an alias such as `AS "name?"` or `AS "name!"` to override nullability deliberately.

## Instrumentation

```ruby
listener = Qsql.subscribe do |event|
  warn "#{event.label}: #{event.rows} rows in #{event.duration}s"
end
# Later: Qsql.unsubscribe(listener)
```

Statement events carry `label`, `sql`, `prepared`, `rows`, `duration` (seconds), and the raw PostgreSQL `connection`. On error they carry a `Qsql::ErrorSummary` (`class_name`, `sqlstate`), **not** the exception or server message. Bound values aren't included, but SQL literals are: keep request values in binds. Don't log the caller's raw exception or cause unredacted. A Ruby shaping error (e.g. duplicate `index_by` key) still raises to the caller; successful SQL doesn't become a failed statement event.

`Qsql.subscribe(:pipeline) { |event| ... }` reports `statement_count`, `sync_count`, and `connection`. It counts commands sent, including those PostgreSQL skipped after an error, and the acknowledged execution Sync. It excludes unsent calls, prepares, compilation Describe, post-Sync cache maintenance, standalone queries, and batches without an acknowledged Sync. This measures warm batch boundaries, not every network exchange.

### Rails logging and profiling

The Railtie forwards statement events as `sql.qsql` via `ActiveSupport::Notifications`. Use `Qsql::Rails.with_notification_name("sql.qsql.shadow") { ... }` for auxiliary work or `config.qsql.notifications = false` to turn off the bridge. Without an interested subscriber, statement timing and event allocation are skipped. The bridge still reports **statements**, not network trips.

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
