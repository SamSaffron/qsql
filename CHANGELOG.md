# Changelog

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
