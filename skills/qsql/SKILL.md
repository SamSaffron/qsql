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

A key with no rows is absent from a keyed hash: use `hash[id]` or `hash.fetch(id, [])`. Only declare `.skip_if_empty(:ids)` if an empty array guarantees **no rows and no required side effects**. `id <> ALL(:ids)` means “exclude nothing” for `[]`; skipping would return the wrong result.

## Rules that bite

1. **A row has exactly the columns in its SELECT.** Need another value? Add it to the SELECT (alias with `AS name`). `row[:x]` does not exist; call `row.x`.
2. **Binds are keywords named after `:name` in the SQL.** Pass every bind the chosen statement uses and nothing else. Arrays go in as `= ANY(:ids)` / `<> ALL(:ids)`.
3. **One query per batch, never per item.** Load a page of ids with `ANY(:ids)` and look rows up in a keyed hash; never call a query inside a loop over rows.
4. **Pipelines:** `handle = db.pipeline { |p| p.call(Query, **binds) }`; read `handle.value` after the block. Queue independent calls on the same `p`; start the next stage only when it needs the previous results. `sql.qsql` counts statements, not trips. [Pipeline measurements](https://github.com/SamSaffron/qsql#pipelines).
5. **Optional parts:** `Q.optional(:part, "SQL")` replaces `/*part*/`; `Q.optional(:part, marker_a: "...", marker_b: "...")` replaces several markers. Pick at runtime with `Q.variant(*parts)`. Parts that replace the same marker are alternatives and can't be selected together. Never build SQL strings at runtime.
6. **Rails role/shard switches:** By default `Qsql.with` leases `ActiveRecord::Base`. Inside `ApplicationRecord.connected_to(role: :reading)` (or a switch on another abstract model), use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }` to follow that model's pool. With `config.qsql.pools = :direct`, `Qsql.with` follows the application's primary abstract class and opens its own role-specific connections from `database.yml`; it does not share Rails transactions or fixtures. Direct pools only write exact labels listed in `config.qsql.allowed_writes`, in the current writing role with Rails' write guard off. Named database errors surface as Active Record exceptions with the original PG exception as the cause. Check the role of later lazy reads separately.
7. **Rails transactions aren't model operations.** Use `Qsql.source.transaction(connection_owner: ApplicationRecord) { |db, transaction| ... }` for the same Rails lease plus Rails' `after_commit`/`after_rollback` token. It joins by default; `requires_new: true` asks Rails for a nested transaction, not a second connection. `db.transaction` is standalone only. Rescue database errors outside the failed Rails scope; an aborted transaction must not run commit callbacks. SQL writes never run model validations, model callbacks or `dependent: :destroy`.
8. **Keep model writes when needed.** `Qsql::Rails.instantiate(Marker, row)` checks a complete typed qsql row before handing it back to Rails as a persisted record. Select every model column at its database type (especially the primary key, lock version and STI column); use `columns: { id: :marker_id }` for aliases. Then call stock `update!` or `destroy!`. Use a Rails finder for unsupported types such as JSON/JSONB. Hydrating a `RETURNING` row does not run create callbacks.
9. **Paired nullable keys:** Transpose the list of pairs into two equal-length arrays (two empty arrays for no pairs), then use `unnest(:a::text[], :b::text[]) AS wanted(a, b)` in `EXISTS`. Use `IS NOT DISTINCT FROM` on a nullable column. Separate `ANY` predicates would match unintended cross-pairs.
10. **Write primitives are SQL.** Use `many` with multi-row `INSERT … RETURNING` for typed output and return a correlation key, not an assumed row order. Use `ON CONFLICT` for unique-key upserts and `MERGE` for conditional DML (PostgreSQL 15+, `RETURNING` 17+; concurrency semantics differ). Use equally sized, typed `unnest` arrays with unique keys for bulk inserts or `UPDATE ... FROM`; use `FOR UPDATE ... SKIP LOCKED` inside a statement to claim rows. In data-modifying CTEs, pass rows via `RETURNING` instead of rereading a sibling CTE's target table. Batch independent writes on the same transaction; do not change dependency or error ordering just to save a trip.

`has_many` children must be read queries. `.with(:tags, :posts)` reads the parents first, then batches the two children. Use `Qsql.subscribe(:pipeline)` for execution batch counts.

For persisted Rails records with loaded associations, wrap the typed plan: `Qsql::Rails.hydrate(Topics.with(:posts), "Topic")`. Select complete model columns and join the exact Rails association keys; SQL owns the association filtering and order. Rails warms declared metadata at boot. For a different role or shard, call the hydration plan's `.prepare!` inside that role's startup `connected_to` scope. Use a string model name so `qsql:check` can load the query without loading the model.

## Verify

- Run `qsql check --strict --json PATH`, or `QSQL_CHECK_STRICT=1 bin/rake qsql:check:json` in Rails. Strict mode fails on empty or incomplete coverage, not on a sequential-scan warning. If the variant cap is too small, set `QSQL_MAX_VARIANTS` explicitly.
- The checker loads **trusted Ruby files** and checks the declarations in the requested paths; it plans queries but only describes utility SQL such as `SHOW`. It does not run those statements. It isn't a sandbox or a test of access rules. Rails needs database configuration available before initializers run.
- `qsql show NAME PATH` prints the final SQL and signature of a query, exact variant, or named load plan (parent and children, including the keys and forwarded binds).
- Test the real call path and assert the result. For access-scoped queries, test both a caller who should see a row and one who must not.
- Project instructions win: look for an `AGENTS.md` next to the query files.
