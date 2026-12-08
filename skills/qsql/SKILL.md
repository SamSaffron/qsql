---
name: qsql
description: ALWAYS activate before reading, writing or debugging code that uses qsql (Ruby + PostgreSQL) - files that `extend Qsql::Queries` (often `*_queries.rb`), code calling `Query.call(db, ...)`, `Qsql.with`, `db.pipeline`, `index_by`/`group_by`, `/*marker*/` optional parts, or any `Qsql::` error.
---

# qsql

Queries are SQL assigned to constants in a module that does `extend Qsql::Queries`. Each is compiled once against the live schema; per call it binds, runs and builds plain row objects. There is no ORM behind it: no lazy loading, no models, nothing fetched that you didn't SELECT. Get a connection with `Qsql.with { |db| ... }` (in Rails this is the current Active Record connection).

## What a call returns

| Declared as | `.call(db, **binds)` returns |
|---|---|
| `many(sql)` | Array of rows |
| `many(sql).index_by(:col)` | `{ col_value => row }`. Raises if two rows share a key |
| `many(sql).group_by(:col)` | `{ col_value => [rows] }`. Use for one-to-many (tags per topic) |
| `one(sql)` | first row or `nil` |
| `column(sql)` / `value(sql)` | Array of one column / one scalar or `nil` |
| `tuples(sql)` | Array of Arrays |
| `exec(sql)` | rows affected |

A key with no rows is absent from a keyed hash: use `hash[id]` (may be nil) or `hash.fetch(id, [])`. `.skip_if_empty(:ids)` returns an empty result without querying when that array bind is empty.

## Rules that bite

1. **A row has exactly the columns in its SELECT.** Need another value? Add it to the SELECT (alias with `AS name`). `row[:x]` does not exist; call `row.x`.
2. **Binds are keywords named after `:name` in the SQL.** Pass every bind the chosen statement uses and nothing else. Arrays go in as `= ANY(:ids)` / `<> ALL(:ids)`.
3. **One query per batch, never per item.** Load a page of ids with `ANY(:ids)` and look rows up in a keyed hash; never call a query inside a loop over rows.
4. **Pipelines:** `db.pipeline { |p| handle = p.call(Query, **binds) }` sends independent statements in one round trip once statement types are known. Pass the same `p` to helpers with independent reads; read `handle.value` after the block returns, and put reads that need those values in the next stage. `sql.qsql` counts statements, not trips; `Qsql.subscribe(:pipeline) { |event| ... }` reports `statement_count` and acknowledged `sync_count` for execution batches only.
5. **Optional parts:** `Q.optional(:part, "SQL")` replaces `/*part*/`; `Q.optional(:part, marker_a: "...", marker_b: "...")` replaces several markers. Pick at runtime with `Q.variant(*parts)`. Parts that replace the same marker are alternatives and can't be selected together. Never build SQL strings at runtime.
6. **Rails role/shard switches:** `Qsql.with` leases `ActiveRecord::Base`. Inside `ApplicationRecord.connected_to(role: :reading)` (or a switch on another abstract model), use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }` to follow that model's pool. Check the role of later lazy reads separately. Writes are detected from the SQL and raise `ActiveRecord::ReadOnlyError` on a read-only lease.
7. **Rails transactions aren't model operations.** Use `Qsql.source.transaction(connection_owner: ApplicationRecord) { |db, transaction| ... }` for the same Rails lease plus Rails' `after_commit`/`after_rollback` token. It joins by default; `requires_new: true` asks Rails for a nested transaction, not a second connection. Let database errors leave the failed scope before rescuing. SQL writes never run model validations, model callbacks or `dependent: :destroy`.
8. **Keep model writes when needed.** `Qsql::Rails.instantiate(Marker, row)` checks a complete typed qsql row before handing it back to Rails as a persisted record. Select every model column at its database type (especially the primary key, lock version and STI column); use `columns: { id: :marker_id }` for aliases. Then call stock `update!` or `destroy!`. Use a Rails finder for unsupported types such as JSON/JSONB. Hydrating a `RETURNING` row does not run create callbacks.
9. **Paired nullable keys:** Transpose the list of pairs into two equal-length arrays (two empty arrays for no pairs), then use `unnest(:a::text[], :b::text[]) AS wanted(a, b)` in `EXISTS`. Use `IS NOT DISTINCT FROM` on a nullable column. Separate `ANY` predicates would match unintended cross-pairs.

10. **Write primitives are SQL.** Use `many` with multi-row `INSERT … RETURNING` for typed output and return a correlation key, not an assumed row order. Use `ON CONFLICT` for unique-key upserts and `MERGE` for conditional DML (PostgreSQL 15+, `RETURNING` 17+; concurrency semantics differ). Use equally sized, typed `unnest` arrays with unique keys for bulk inserts or `UPDATE ... FROM`; use `FOR UPDATE ... SKIP LOCKED` inside a statement to claim rows. In data-modifying CTEs, pass rows via `RETURNING` instead of rereading a sibling CTE's target table. Batch independent writes on the same transaction; do not change dependency or error ordering just to save a trip.

For scale: in two warmed, in-process Rails sweeps of Mastodon's first 40 Home statuses (synthetic data, local Redis, 50 total warmups per point, 80 measurements per arm per point), the same 20 statements took **20 → 11 trips** (five unchanged AR auth trips). Whole-request p50 sequential → pipelined was **16.32 → 15.42 / 15.94 → 15.11 ms** on Unix and **39.24 → 28.86 / 37.59 → 28.80 ms** at about **+1.014 ms** calibrated DB RTT vs Unix. The Unix ranges overlapped. These are request measurements, not gem CPU timings or production estimates; see [Pipelines in the README](../../README.md#pipelines).

## Verify

- After any SQL change run the check: `bin/rake qsql:check:json` in Rails, or `qsql check PATH`. It parses, describes and plans every statement and every combination of optional parts, but **executes nothing**: it doesn't prove the feature works.
- `qsql show NAME PATH` prints one query's binds, result columns, final SQL and generated row class.
- Prove behaviour with a test that goes through the real code path and asserts the output. "The check passed" is not "it works".
- Read qsql errors to the end: they name the query, the variant, the expected binds, the available columns and where the SELECT lives.
- Project instructions win: look for an `AGENTS.md` next to the query files.
