# Changelog

## Unreleased

- In Rails, `Qsql.source.transaction` shares Active Record's transaction and callbacks. `Qsql::Rails.instantiate(Model, row)` checks a complete qsql row against the model's columns before handing it to Active Record.
- Rails-managed handles reject standalone `db.transaction`. Rails transactions that use qsql detect aborted commits before `after_commit` and preserve earlier writes when an inner savepoint rolls back. A qsql lease no longer forces subsequent Rails transactions to issue `BEGIN`/`COMMIT`.
- Pipelined writes invalidate the Rails query cache at send time, not while collecting calls. Direct and batched calls agree on empty-array skips and on SQL telemetry when Ruby result shaping fails.
- `has_many` rejects write-classified child queries. Forwarded binds keep their values regardless of name. Plans with multiple children now batch sibling reads after the parent returns.
- `db.transaction` raises `Qsql::TransactionRolledBack` if PostgreSQL rolls back instead of committing. Pipelines no longer copy the connection's prepared-statement cache.
- `qsql check --strict` requires nonempty, exhaustive coverage in the requested files. Invalid association declarations and unnamed queries produce diagnostics; utility statements are described without execution. `qsql show` displays exact variants and the keys and forwarded binds of a named load plan.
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
