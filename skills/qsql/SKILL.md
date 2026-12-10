---
name: qsql
description: ALWAYS activate before reading, writing or debugging code that uses qsql (Ruby + PostgreSQL) - files that `extend Qsql::Queries` (often `*_queries.rb`), code calling `Query.call(db, ...)`, `Qsql.with`, `db.pipeline`, `index_by`/`group_by`, `/*marker*/` optional parts, or any `Qsql::` error.
---

# qsql

Queries are SQL assigned to constants in a module that does `extend Qsql::Queries`. Each is compiled once against the live schema; per call it binds, runs and builds plain row objects. There is no ORM behind it: no lazy loading, no models, nothing fetched that you didn't SELECT. Get a connection with `Qsql.with { |db| ... }` (leases Active Record by default in Rails).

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
6. **Rails role/shard switches:** By default `Qsql.with` leases `ActiveRecord::Base`. Inside a switch scoped to an abstract model, e.g. `ApplicationRecord.connected_to(role: :reading)`, use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }`. Check the role of later lazy reads separately.
7. **Direct Rails pools:** `config.qsql.pools = :direct` switches `Qsql.with` to separate libpq connections for the primary abstract class's role/shard. To keep `Qsql.with` Rails-leased, set `config.qsql.direct_pool_size = 2` (per database/role/shard per process, clamped to the Rails pool's max if finite; zero rejects the lease) and use `Qsql.direct_source.with(connection_owner: ApplicationRecord) { |db| ... }` only at explicit sidecar call sites. Direct connections don't share Rails transactions or fixtures. `config.qsql.allowed_writes` takes exact write labels (including variant suffixes), validated from SQL at boot/reload without a connection, even with `skip_boot`. Sidecar blocks are read-only unless given a subset via `allowed_writes: ["Namespace::Query"]`; reuse a frozen array of frozen labels for hot writer paths. Nested blocks on the same pool replace, not inherit, those grants. Pipeline writes need a grant at enqueue and send. All direct writes need an active non-replica lease on the owner's current shard, owner and pool in `ActiveRecord.writing_role`, and write guards off. Named PostgreSQL errors from Rails-leased and direct queries raise Active Record exceptions with a label prefix and PG `cause`.
8. **Rails records:** `Qsql::Rails.instantiate(Marker, row)` checks a complete typed row and returns a persisted record for `update!` or `destroy!`. Select all model columns at their database types (including primary key, lock version and STI column); use `columns: { id: :marker_id }` for aliases. Use a Rails finder for unsupported types such as JSON/JSONB. Hydrating a `RETURNING` row doesn't run create callbacks.

   For loaded associations, use `Qsql::Rails.hydrate(Topics.with(:posts), "Topic")`. Select complete rows and match the exact Rails association keys; SQL controls filtering and order. The Railtie prepares metadata at boot/reload. For other roles/shards, call `.prepare!` inside the matching startup `connected_to` block; with `skip_boot`, use `prepare!(db)`. Use string model names so `qsql show`, `qsql check`, and `qsql:check` can load the declarations without loading models.
9. **Rails-managed transactions:** Use `Qsql.source.transaction(connection_owner: ApplicationRecord) { |db, transaction| ... }` for the shared lease and Rails' `after_commit`/`after_rollback` token. Joins by default; `requires_new: true` asks for a nested transaction, not a second connection. Use `db.transaction` only for standalone or direct leases. Rescue outside the failed Rails scope; an aborted transaction must not run commit callbacks. SQL writes don't run model validations, callbacks or `dependent: :destroy`.
10. **Paired nullable keys:** Transpose the list of pairs into two equal-length arrays (two empty arrays for no pairs), then use `unnest(:a::text[], :b::text[]) AS wanted(a, b)` in `EXISTS`. Use `IS NOT DISTINCT FROM` on a nullable column. Separate `ANY` predicates would match unintended cross-pairs.
11. **Write primitives are SQL.** Use `many` with multi-row `INSERT … RETURNING` for typed output and return a correlation key, not an assumed row order. Use `ON CONFLICT` for unique-key upserts and `MERGE` for conditional DML (PostgreSQL 15+, `RETURNING` 17+; concurrency semantics differ). Use equally sized, typed `unnest` arrays with unique keys for bulk inserts or `UPDATE ... FROM`; use `FOR UPDATE ... SKIP LOCKED` inside a statement to claim rows. In data-modifying CTEs, pass rows via `RETURNING` instead of rereading a sibling CTE's target table. Batch independent writes on the same transaction; do not change dependency or error ordering just to save a trip.

`has_many` children must be read queries. `.with(:tags, :posts)` reads the parents first, then batches the two children. Use `Qsql.subscribe(:pipeline)` for execution batch counts.

## Project rows without moving a read

For an `.index_by` query, declare `RelatedRecord = Qsql::Rails.project(Related, "Status")`. Keep the read in place: `RelatedRecord.transform_values!(Related.call(db, ids:))`. It replaces typed values in place, keeps the keys, and rejects untyped values or rows from another query. It does not load associations. Select the complete model at its original types; use `columns: { id: :status_id }` for aliases. The Railtie prepares metadata at boot/reload. For other roles/shards, prepare at startup in the corresponding `connected_to` block (`prepare!(db)` with `skip_boot`). `prepared?` is a pool readiness check without a checkout; `transform_values!` never prepares or queries on demand. Active Record instantiation callbacks still run. Use the result at the original read checkpoint; discard it on error, since earlier values may already have been converted.

## Preload metadata for application-owned serializers

If your serializer already uses Active Record's `instantiate` on JSON or partial attributes, set `config.qsql.preload_model_metadata = ["Account", "Doorkeeper::Application"]` in the Rails environment that uses that path. The list takes concrete model names, not class objects. On boot and reload the Railtie loads Rails schema and primary keys with temporary leases from each model's current pool, without switching roles or shards. Both `config.qsql.skip_boot` and `QSQL_SKIP_BOOT=1` suppress this; `qsql:check` doesn't load the models. This is metadata only, not JSON hydration or an association loader, and adds no request-time preparation.

## Verify

- Run `qsql check --strict --json PATH`, or `QSQL_CHECK_STRICT=1 bin/rake qsql:check:json` in Rails. Strict mode fails on empty or incomplete coverage, not on a sequential-scan warning. If the variant cap is too small, set `QSQL_MAX_VARIANTS` explicitly.
- The checker loads **trusted Ruby files** and checks the declarations in the requested paths; it plans queries but only describes utility SQL such as `SHOW`. It does not run those statements. It isn't a sandbox or a test of access rules. Rails needs database configuration available before initializers run.
- `qsql show NAME PATH` prints SQL and signatures for a query, exact variant, or named load plan (parent, children, keys, forwarded binds). For hydration constants it adds the model name, explicit aliases and association mappings.
- Test the real call path and assert the result. For access-scoped queries, test both a caller who should see a row and one who must not.
- Project instructions win: look for an `AGENTS.md` next to the query files.
