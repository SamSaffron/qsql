# Changelog

## Unreleased

### Migrations while processes run

- Keep returning the compiled columns while a migration changes the schema. Running processes ignore columns added to a `SELECT t.*` or `RETURNING *`, and read integer width and `varchar`/`text` changes as the same Ruby values. Before, warm connections failed on every call with `cached plan must not change result type` (or `ArgumentError` for unnamed statements), new connections raised `SchemaMismatch`, and optional parts first used after the migration raised `DefinitionError`. [What a running process survives](docs/operations.md#migrations-while-processes-run)
- Prepare a stale statement again and run it, unless a transaction was open. A pipeline is sent again if no write had run. Otherwise the call raises once per statement and connection; Rails sources raise `ActiveRecord::PreparedStatementCacheExpired`, as Active Record does.
- Check a write's columns before it first runs on a connection. An incompatible `RETURNING` could commit and then raise. This costs a round trip on first use for an unnamed write that returns columns, and for each statement in a pipeline that writes outside a transaction.
- `qsql check` warns about a `*` that makes a result depend on a table's columns, except in queries hydrated or projected as Active Record records.
- **Behavior change:** a database that returns extra columns, other integer widths, or `text` for `varchar` is no longer refused with `SchemaMismatch`. `qsql check` still compares columns exactly.

### Rails connections

- **Behavior change:** on the default Rails source, `Qsql.with` gives the connection back when the block ends, as Active Record's own queries do. It used to hold it for the rest of the request, so a pool smaller than the number of threads could run out. A surrounding transaction, `with_connection` or `lease_connection` still keeps the connection. Without one, two blocks can get different connections: don't use `db` after its block, and keep temporary tables, advisory locks and `SET` in one block or transaction. [Choose a connection source](docs/rails.md#choose-a-connection-source)
- **Behavior change:** `Qsql.with` on the default Rails source checks `standard_conforming_strings` once each time the connection leaves Active Record's pool, not in every block. If something turns it off while the connection stays held, later blocks can miss that until the next checkout. A block on a held connection now takes about a fifth less work, which helps wrappers that open one for every query. [Sessions](docs/operations.md#sessions-and-runtime-boundaries)
- Track which Rails transactions used qsql, not which connections. After `reset!`, `disconnect!` or `reconnect!` in a transaction, a later one that never used qsql could raise `Qsql::TransactionRolledBack`, or another one in between could hide that the work was lost and let commit callbacks run.
- Begin a transaction right away if it is opened inside a `Qsql.with` block after a reset. qsql's writes in it could survive a rollback.
- Don't run `before_commit` callbacks, or Rails' `touch: true` updates, for a transaction that used qsql and has already lost its work. After a reset, their writes were committed on their own.
- Accept qsql calls after a transaction is committed early with `commit_db_transaction`, as strong_migrations does. They raised `Qsql::TransactionRolledBack` at the end although nothing was lost.
- Reject a `db` whose `Qsql.with` block has ended in hydrated queries on the default Rails source, as documented and as direct pools already did.

## 0.6.0

Per-part custom query planning, mixed unprepared pipeline calls, Rails `prepared_statements` parity, first-class `--scan` support in `rake qsql:check`, same-file query module reopening, and microsecond timestamp parity with Active Record.

### Query planning and pipelines

- Support per-part `Query.custom_plan(:part, ...)` so variants activating volatile optional parts execute via unnamed `exec_params` (custom plan with real bind values) while the base query and other variants stay prepared. `qsql check` and `qsql show` report per-variant `plan=custom` and skip generic-plan sequential scan warnings only for custom-planned variants. [Plans and schemas](docs/queries.md#plans-and-schemas)
- Add `Pipeline#unprepared` (`p.unprepared.call(Query, **binds)`) to run individual calls unnamed inside a prepared `db.pipeline` while preserving pipeline collection and write-policy checks. `qsql callers` recognizes `p.unprepared.call(...)` and `db.unprepared.pipeline`.

### Inline query scanning and Rails checks

- Add `config.qsql.scan_globs` so `rake qsql:check` and `rake qsql:check:json` audit inline model and service query modules via `--scan` alongside standalone `query_globs`, without loading those files at boot, reload, or check time. Overlap between `query_globs` and `scan_globs` fails fast before connecting. [Boot and query discovery](docs/rails.md#boot-and-query-discovery)
- Allow `--scan` to reopen a query module unconditionally within the same enclosing class/module and file (for example, placing `module SQL` blocks next to each method, with optional repeated `extend ::Qsql::Queries`), while continuing to reject cross-file, conditional, and mismatched-scope reopenings. `--scan` also accepts `Query.custom_plan(:part, ...)` and chaining `.custom_plan` directly on query constructors (`many(<<~SQL).custom_plan`). [Supported declarations](docs/operations.md#scan-without-loading-application-code)

### Rails and PostgreSQL parity

- Respect Rails' `prepared_statements: false` database configuration and `ActiveRecord.disable_prepared_statements` in `Qsql::Rails::Source` (matching `DirectSource`), and yield `db.unprepared` inside Active Record `unprepared_statement` blocks without reconfiguring the wrapped connection.
- Truncate sub-microseconds (`floor(6)`) on `timestamp` and `timestamptz` binds (including arrays and pipelines), matching Active Record, MiniSql, and PostgreSQL's binary encoder so nanosecond `Time` values such as `Time.now` or Active Support `end_of_day` don't round up.

## 0.5.0

Build query calls across helpers, reuse named reads as subqueries, and audit inline declarations and MiniSql migrations without loading application Ruby.

### Query composition

- Start with `Query.build(**binds)`, add declared optional parts and their binds with `.use(:part, **binds)`, and execute with `.call(db)`. For pipelines and association plans, `.resolve` returns the canonical statement and frozen bind hash without database I/O. [Building a call](docs/queries.md#build-a-call-across-helpers)
- Import a named, non-locking read or fixed variant with `subquery :visible, ::Access::Topics, binds: { viewer: :owner }` and inline it with `IN {visible}`. qsql checks imported bind types against the standalone query. `check` warns about simple cases where a consumer CTE may shadow an imported table, and `show --json` and `callers` report imports. Finish declaring a source query before importing it. [Named subqueries](docs/queries.md#reuse-a-named-read-as-a-subquery)

### CLI and migration tooling

- Add `--scan` to `qsql list`, `show`, `check` and `affected` to parse literal query declarations in application files without executing the Ruby. Scan supports literal fragments and subquery imports, `.index_by` and `.group_by`, and `.skip_if_empty` on `many` with the same array-bind check as loaded queries. Method-only `.row` blocks on `many` and `one` are accepted without installing or running the methods. This option does not change Rails query loading. [Supported declarations](docs/operations.md#scan-without-loading-application-code)
- Add `qsql migrate inspect` to inventory MiniSql calls offline and `qsql migrate check` to plan static candidates against PostgreSQL without executing the statements. Diagnostics flag list expansion in `IN (:ids)` and `ARRAY[:ids]`, supplied parameters inside quoted SQL (`quoted_bind`), and builders passed outside their call chain (`builder_escape`). Commas inside array constructors no longer inflate the inferred column count. Neither command rewrites files or proves migration parity. [MiniSql migration guide](docs/migration.md)
- `qsql callers` reports `.build` sites and possible `.use` sites for variant searches. Pass `--facade DB` to recognize an application's `DB.call(Query, ...)` and `DB.pipeline` without loading it. Calls through shadowed pipeline block parameters are no longer reported as certain. [Finding Ruby callers](docs/operations.md#find-ruby-callers)
- `qsql check --static-sql` also checks that subquery declarations use a query constant or a literal variant selection and literal bind mappings.

### Rails support and fixes

- Support built-in `json`, `jsonb`, `inet` and `inet[]` columns in Active Record hydration and keyed-row projection. Rails retains the distinction between JSON `null` and SQL `NULL` without changing ordinary qsql row readers. Custom attribute types on these columns still require a finder. [Rails column support](docs/rails.md#json-jsonb-and-inet-columns)
- Encode `timestamp` and `timestamp[]` binds in UTC without mutating `Time` values or losing a `DateTime`'s offset and fractional seconds. Frozen times work in direct calls and pipelines.
- Decode IPv6 addresses with dotted IPv4 suffixes on affected `pg` versions and support `json` 3 with older `pg` JSON codecs without changing the application's type maps.
- Reject invalid encodings and NUL bytes in fragment and optional SQL before trimming whitespace.

## 0.4.0

Security hardening. Several changes reject input or configurations that 0.3.0 accepted.

- Add `qsql check --static-sql` (`QSQL_CHECK_STATIC_SQL=1`) to require literal SQL at recognized query, fragment and optional-part declarations.
- Require PostgreSQL 16+ (previously only `qsql check` did). qsql's write classification assumes PostgreSQL 16's numeric-literal lexing; on 14/15, SQL like `LIMIT 1FOR UPDATE` takes row locks that qsql classifies as reads.
- Build row classes without evaluating generated source, so PostgreSQL type names, query names and file paths never reach Ruby evaluation.
- Require `standard_conforming_strings = on` on connections, leases, and cold statement preparation, and retire `Qsql::Pool` connections at checkin when any of 9 libpq-reported session parameters (`standard_conforming_strings`, `search_path`, `session_authorization`, `is_superuser`, `default_transaction_read_only`, `client_encoding`, `TimeZone`, `DateStyle`, `IntervalStyle`) changed during a lease. On the default Rails source, a failed session check outside an Active Record transaction retires the raw connection so Active Record replaces it.
- Harden direct Rails pool session setup: quote array `schema_search_path` entries per schema, prevent `variables:` from overriding `search_path` or disabling `standard_conforming_strings`, verify the effective `search_path` on connect, and fail closed when configuring `search_path` over statement pooling or PgBouncer on PostgreSQL < 18.
- Align the SQL lexer with PostgreSQL's `scan.l`, reject invalid UTF-8 and NUL bytes in declared SQL with `Qsql::DefinitionError`, classify unterminated literals and comments as writes, reject `DISCARD ALL` and `DEALLOCATE` as declared queries (use `db.reset_session!`), and sanitize query labels in leading `/* label */` comments.
- Use `q_` plus 40 hex characters of SHA-256 for prepared statement names, close and reprepare colliding statements on direct idle sessions (and close duplicates after pipeline batches), and fail compilation when PostgreSQL describes a different parameter count than qsql's binds. Enforce write policies inside `DB#exec` (rejecting uncompiled statements) as well as at pipeline enqueue and send.
- Extend strict integer bind validation to `oid`, `oid[]`, and any integer-encoded PostgreSQL type, and encode pipeline binds to frozen wire values at enqueue so later mutations cannot change what is sent.
- Validate `index_by`, `group_by`, `has_many`, `skip_if_empty`, `fragment`, and `optional` names at declaration time, require declared `Symbol` names in `variant(...)` and `.with(...)`, and bound their lookup caches. Check in `Qsql::Rails.hydrate(...).call(db, ...)` that a Rails-leased or direct-leased `db` matches the model's current `db_config`, role, and shard.
- Expand `qsql check --lint` to inspect method bodies, track `extend Qsql::Queries` across files linted together, flag additional non-literal string builders (`join`, `prepend`, `gsub`/`sub`, `Array#*`) while allowing literal-only builders under `--lint`, and report syntax or missing-file errors without loading files. Take explicit CLI paths literally (no implicit `.rb`), refuse explicit non-`.rb` or non-regular paths in `qsql check`, `show`, `list`, and `affected`, syntax-check every input before loading any file, and reject multi-statement SQL in `qsql check` and `qsql affected`.

## 0.3.0

- Add `qsql list` for offline discovery of query signatures and optional parts, and `qsql show --json` for structured query, variant, load-plan, and Rails hydration metadata.
- Add `qsql callers NAME PATH...` to find static Ruby call sites and report uncertain references without loading the files. Add `qsql affected --table SCHEMA.TABLE PATH...` to find query variants that reference a table using PostgreSQL parse and rewrite locks without executing the queries.
- Suggest nearby optional marker names and explain how a variant's selected columns differ from the base query.
- Add opt-in Rails direct sidecar pools via `config.qsql.direct_pool_size` and `Qsql.direct_source.with`. The default source still leases Active Record connections; sidecar writes require explicit per-lease grants drawn from the configured allowlist.
- Add `Qsql::Rails.project` to convert already-read keyed qsql rows into persisted Active Record records in place, without fetching rows or loading associations. Add `config.qsql.preload_model_metadata` to warm schema metadata for selected models at boot and reload.

- Tighten SQL write classification (`SQL.write_reason`) to treat `PREPARE`, `SET`, `RESET`, `DISCARD`, `LISTEN`, `UNLISTEN`, `EXPLAIN ANALYZE`, holdable `DECLARE ... WITH HOLD`, and transaction-control commands as writes while eliminating false positives on unreserved identifiers (`update`, `delete`, `insert`, `merge`), `:bind` names, and `substring(... FOR ...)` / `overlay(... FOR ...)`.
- Guard `db.transaction` and `Qsql.source.transaction` against starting inside `db.pipeline`; harden `db.transaction` rollback/fatal cleanup and `db.describe` exception cleanup.
- Enforce `config.qsql.allowed_writes` boot/reload validation on global `:direct` sources as well as sidecars, add `DirectSource#disconnect!`, batch direct-pool session setup into one round trip, and reject non-PostgreSQL Active Record adapters in `Qsql::Rails::Source`.
- Return a frozen snapshot from `Qsql.queries` (with `Qsql.unregister` and `Qsql.replace_queries` for registry management), synchronize `Qsql::Pool` connection tracking, refresh `Qsql::Types` for newly added database types, and publish frozen lock-free lookup caches.
- Support `Qsql::Rails.project` constants in `qsql show` / `qsql show --sql-only`, read decoded ivars directly in `Qsql::Rails.instantiate`, and add `prepared?` to hydration plans.
- Preserve `Qsql::NotLoaded` and missing-column diagnostics on rows with a `raise` column or unselected private `Kernel` method names (`format`, `select`, `open`); validate `fragment`, `optional`, `has_many`, and `skip_if_empty` definitions eagerly; exclude comments, strings, labels, and `left()`/`right()` from nullability scans; fix `EXPLAIN` position offsets in `Check.explain`; and expand `qsql check --lint` for `+`, `%`, `format`/`sprintf`, `<<`/`.concat`, chained string calls, explicit query-module receivers, and reopened modules.
- Add `qsql show --sql-only` for exact SQL and bind names without a database, and opt-in `qsql check --lint` (`QSQL_CHECK_LINT=1` in Rails) for directly interpolated SQL declarations.
- Audits check bind types as well as result types on the target connection and reuse the initial Describe for cold queries. Association plans reject incompatible key and forwarded bind types at compile time.
- Duplicate fragment and optional-part names report both definition sites. Integer bind errors name the query variant and definition without logging supplied values.
- The Rails notification bridge skips statement timing and event allocation when there are no interested subscribers.
- Publish benchmarks from committed inputs with reproducibility artifacts. The [README](README.md) now links to task-specific [guides](README.md#guides).

- In Rails, `Qsql.source.transaction` shares Active Record's transaction and callbacks. `Qsql::Rails.instantiate(Model, row)` checks a complete qsql row against the model's columns before handing it to Active Record.
- Rails-managed handles reject standalone `db.transaction`. Rails transactions that use qsql detect aborted commits before `after_commit` and preserve earlier writes when an inner savepoint rolls back. A qsql lease no longer forces subsequent Rails transactions to issue `BEGIN`/`COMMIT`.
- `config.qsql.pools = :direct` opens separate PostgreSQL pools for Rails roles and shards. `config.qsql.allowed_writes` takes exact write labels, checked from the SQL at boot and reload without a database connection, even with `skip_boot`. Validation rejects reads, bad variants and unknown labels, with typo suggestions where available. Write rejections name the failed check and fix.
- **Rails error API change:** in Rails (both sources), PostgreSQL errors from named queries raise Active Record exceptions (e.g. `ActiveRecord::RecordNotUnique`) with a `Label: ` message prefix and the original PG exception as `cause`. Rescue the Active Record class instead of `PG::UniqueViolation` or `Qsql::PipelineError`, or inspect `cause`.
- Rails source setup fails fast if `translate_exception_class` is missing or incompatible, naming the method and the qsql and Active Record versions.
- `Qsql::Rails.hydrate` wraps a typed query or load plan to return persisted records and attach any loaded associations. The Railtie warms metadata at boot and reload; use `prepare!` for other roles or shards or when boot warmup is skipped.
- Reduced warm direct-pool allocations. `bench/rails_allocations.rb` now covers both Rails sources.
- Pipelined writes invalidate the Rails query cache at send time, not while collecting calls. Direct and batched calls agree on empty-array skips and on SQL telemetry when Ruby result shaping fails.
- `has_many` rejects write-classified child queries. Forwarded binds keep their values regardless of name. Plans with multiple children now batch sibling reads after the parent returns.
- `db.transaction` raises `Qsql::TransactionRolledBack` if PostgreSQL rolls back instead of committing. Pipelines no longer copy the connection's prepared-statement cache.
- `qsql check --strict` requires nonempty, exhaustive coverage in the requested files. Invalid association declarations and unnamed queries produce diagnostics; utility statements are described without execution. `qsql show` displays exact variants and the keys and forwarded binds of a named load plan.
- `qsql show` accepts hydration constants and prints the declared model, explicit column aliases and association mappings, followed by the wrapped SQL. With string model names, `qsql show` and `qsql check` load hydration declarations without `require "qsql/rails"`, app boot, or model loading.
- PostgreSQL enum result types (including enum arrays) are checked by qualified name and ordered labels across shards, not by database-local OID. Other database-local result types require a common SQL cast across database endpoints, including a replica or a second pooler address.
- **Notification API change:** on failure, `event.error` (Rails: `payload[:error]`) contains `class_name` and `sqlstate`, not the original exception. The caller still receives the exception. Integer-bind errors no longer echo supplied values.

## 0.2.0

- Fixed the Rails integration to hold Active Record's adapter lock throughout `Qsql.with`, preventing QSQL and Rails queries from interleaving on connections shared across threads, such as in transactional system tests.
- Added `Qsql.source.with(connection_owner: ApplicationRecord)` so Rails apps can follow role and shard switches scoped to an abstract model. The default remains `ActiveRecord::Base`.
- Added opt-in pipeline instrumentation via `Qsql.subscribe(:pipeline)`, reporting the statement count and acknowledged PostgreSQL Syncs for execution batches.
- Expanded the benchmarks and documented practical patterns for batching, nullable key pairs, and porting Rails reads to QSQL.

## 0.1.0

Initial RubyGems release of qsql, a SQL-first data access layer for Ruby and PostgreSQL.

- Define named SQL queries with keyword binds, prepared statements, and generated row classes. Return rows, scalars, tuples, affected row counts, or keyed collections.
- Compose optional SQL variants and reuse shared SQL. Batch independent queries with PostgreSQL pipelines and related rows with association load plans.
- Use a standalone connection pool or share Active Record's connection and transactions through the Rails integration, which respects Rails' read-only guards. PgBouncer transaction pooling is supported with prepared-statement tracking enabled.
- Check every query and SQL variant against a live schema without executing the statements using `qsql check` or the Rails Rake tasks. Use `qsql show` to inspect SQL, binds, and result columns.
- Includes an agent skill covering query patterns, diagnostics, and verification.

Requires Ruby 3.3+ and libpq 14+. `qsql check` requires PostgreSQL 16+.
