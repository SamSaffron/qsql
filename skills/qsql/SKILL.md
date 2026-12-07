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
4. **Pipelines:** `db.pipeline { |p| handle = p.call(Query, **binds) }` sends independent statements in one round trip. `handle.value` works only **after the block returns**. A read that needs another read's result goes in a later pipeline.
5. **Optional parts:** `Q.optional(:part, "SQL")` replaces `/*part*/`; `Q.optional(:part, marker_a: "...", marker_b: "...")` replaces several markers. Pick at runtime with `Q.variant(*parts)`. Parts that replace the same marker are alternatives and can't be selected together. Never build SQL strings at runtime.
6. **Rails role/shard switches:** `Qsql.with` leases `ActiveRecord::Base`. Inside a switch scoped to `ApplicationRecord` (or another abstract model), use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }` to follow that model's pool. Writes are detected from the SQL and raise `ActiveRecord::ReadOnlyError` on a read-only lease.

## Verify

- After any SQL change run the check: `bin/rake qsql:check:json` in Rails, or `qsql check PATH`. It parses, describes and plans every statement and every combination of optional parts, but **executes nothing**: it doesn't prove the feature works.
- `qsql show NAME PATH` prints one query's binds, result columns, final SQL and generated row class.
- Prove behaviour with a test that goes through the real code path and asserts the output. "The check passed" is not "it works".
- Read qsql errors to the end: they name the query, the variant, the expected binds, the available columns and where the SELECT lives.
- Project instructions win: look for an `AGENTS.md` next to the query files.
