# Changelog

## 0.1.0

Initial RubyGems release of qsql, a SQL-first data access layer for Ruby and PostgreSQL.

- Define named SQL queries with keyword binds, prepared statements, and generated row classes. Return rows, scalars, tuples, affected row counts, or keyed collections.
- Compose optional SQL variants and reuse shared SQL. Batch independent queries with PostgreSQL pipelines and related rows with association load plans.
- Use a standalone connection pool or share Active Record's connection and transactions through the Rails integration, which respects Rails' read-only guards. PgBouncer transaction pooling is supported with prepared-statement tracking enabled.
- Check every query and SQL variant against a live schema without executing the statements using `qsql check` or the Rails Rake tasks. Use `qsql show` to inspect SQL, binds, and result columns.
- Includes an agent skill covering query patterns, diagnostics, and verification.

Requires Ruby 3.3+ and libpq 14+. `qsql check` requires PostgreSQL 16+.
