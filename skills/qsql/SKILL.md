---
name: qsql
description: ALWAYS activate before reading, writing or debugging code that uses qsql (Ruby + PostgreSQL) - files that `extend Qsql::Queries` (often `*_queries.rb`), code calling `Query.call(db, ...)`, `Qsql.with`, `db.pipeline`, `index_by`/`group_by`, `/*marker*/` optional parts, or any `Qsql::` error.
---

# qsql

Declare queries as constants in a module with `extend Qsql::Queries`. qsql compiles against the live schema and returns plain data. No lazy loads. `Qsql.with { |db| ... }` leases a connection (Active Record by default in Rails).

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
2. **Declare SQL. Bind values.** Never reuse rendered SQL as a template. For `name ILIKE :pattern`, pass `pattern: "%#{term}%"`. Pass exactly the keywords the statement uses. Bind arrays with `= ANY(:ids)` / `<> ALL(:ids)`. For `json`/`jsonb` binds, pass a `Hash` or `Array` (a Ruby `String` encodes as a JSON string). Integer binds (including `oid`/`oid[]`) reject strings like `"12abc"`.
3. **One query per batch, never per item.** Load a page of ids with `ANY(:ids)` and look rows up in a keyed hash; never call a query inside a loop over rows.
4. **Pipelines:** `handle = db.pipeline { |p| p.call(Query, **binds) }`; read `handle.value` after the block. Queue independent calls on the same `p`; start the next stage only when it needs the previous results. `sql.qsql` counts statements, not trips. [Pipeline measurements](https://github.com/SamSaffron/qsql#pipelines).
5. **Optional parts:** `Q.optional(:part, "SQL")` replaces every occurrence of `/*part*/`; `Q.optional(:part, marker_a: "...", marker_b: "...")` replaces several markers. Pick at runtime with `Q.variant(*parts)` using declared `Symbol` names. Parts that replace the same marker are alternatives and can't be selected together. Never build SQL strings at runtime.

   Across helpers, start with `q = Q.build(**base_binds)`, add `q.use(:part, **part_binds)` and run `q.call(db)`. Shared binds must be the same object. `statement, binds = q.resolve` seals the selection without I/O; pass `p.call(statement, **binds)` in a pipeline. Don't share invocations across requests.
6. **Rails role/shard switches:** By default `Qsql.with` leases `ActiveRecord::Base`. Inside a switch scoped to an abstract model, e.g. `ApplicationRecord.connected_to(role: :reading)`, use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }`. Check the role of later lazy reads separately.
7. **Direct Rails pools:** `config.qsql.pools = :direct` gives `Qsql.with` its own pools. To opt in only at specific call sites, keep the default and set `config.qsql.direct_pool_size`, then call `Qsql.direct_source.with`. Direct leases don't share Rails transactions or fixtures. They permit only exact, configured write labels, including variant suffixes, on a current non-replica writing lease. Sidecar writes also need `allowed_writes:` on that block; nested scopes replace grants. Pipeline writes need permission at enqueue and send. Outside Railtie boot, call `validate_allowed_writes!` before issuing writes. Use PostgreSQL roles and grants for enforcement; don't mutate session state in pooled leases ([Rails sources](https://github.com/SamSaffron/qsql/blob/main/docs/rails.md#choose-a-connection-source) · [runtime boundaries](https://github.com/SamSaffron/qsql/blob/main/docs/operations.md#sessions-and-runtime-boundaries)).
8. **Rails records:** `Qsql::Rails.instantiate(Marker, row)` checks a complete typed row and returns a persisted record for `update!` or `destroy!`. Select all model columns at their database types (including primary key, lock version and STI column); use `columns: { id: :marker_id }` for aliases. Use a Rails finder for unsupported types such as JSON/JSONB. Hydrating a `RETURNING` row doesn't run create callbacks.

   For loaded associations, use `Qsql::Rails.hydrate(Topics.with(:posts), "Topic")`. Select complete rows and match the exact Rails association keys; SQL controls filtering and order. `hydrate(...).call(db, ...)` rejects a Rails-leased or direct-leased `db` for a different `db_config`, role, or shard (or without an active lease); standalone `Qsql::DB`, `instantiate`, and `project` check shape only. The Railtie prepares metadata at boot/reload. For other roles/shards, call `.prepare!` inside the matching startup `connected_to` block; with `skip_boot`, use `prepare!(db)`. Use string model names so `qsql show`, `qsql check`, and `qsql:check` can load the declarations without loading models.
9. **Rails-managed transactions:** Use `Qsql.source.transaction(connection_owner: ApplicationRecord) { |db, transaction| ... }` for the shared lease and Rails' `after_commit`/`after_rollback` token. Joins by default; `requires_new: true` asks for a nested transaction, not a second connection. Use `db.transaction` only for standalone or direct leases. Rescue outside the failed Rails scope; an aborted transaction must not run commit callbacks. SQL writes don't run model validations, callbacks or `dependent: :destroy`.
10. **Paired nullable keys:** Transpose the list of pairs into two equal-length arrays (two empty arrays for no pairs), then use `unnest(:a::text[], :b::text[]) AS wanted(a, b)` in `EXISTS`. Use `IS NOT DISTINCT FROM` on a nullable column. Separate `ANY` predicates would match unintended cross-pairs.
11. **Write primitives are SQL.** Use `many` with multi-row `INSERT … RETURNING` for typed output and return a correlation key, not an assumed row order. Use `ON CONFLICT` for unique-key upserts and `MERGE` for conditional DML (PostgreSQL 15+, `RETURNING` 17+; concurrency semantics differ). Use equally sized, typed `unnest` arrays with unique keys for bulk inserts or `UPDATE ... FROM`; use `FOR UPDATE ... SKIP LOCKED` inside a statement to claim rows. In data-modifying CTEs, pass rows via `RETURNING` instead of rereading a sibling CTE's target table. Batch independent writes on the same transaction; do not change dependency or error ordering just to save a trip.

`has_many` children must be read queries. `.with(:tags, :posts)` reads the parents first, then batches the two children. Use `Qsql.subscribe(:pipeline)` for execution batch counts.

## Project rows without moving a read

Run `RelatedRecord.transform_values!(Related.call(db, ids:))` where the read already happens. The declaration is `RelatedRecord = Qsql::Rails.project(Related, "Status")` for a complete `.index_by` query. It replaces typed values in place, keeps keys, and does not load associations. On a later conversion error, discard the partly converted hash. Boot or explicitly prepare metadata for the model's current pool; `prepared?` checks readiness without I/O, and conversion never prepares on demand. Active Record callbacks may still issue SQL. [Projection and preparation](https://github.com/SamSaffron/qsql/blob/main/docs/rails.md#project-already-read-keyed-rows).

For an existing serializer that calls Active Record's `instantiate` on JSON or partial attributes, opt into `config.qsql.preload_model_metadata = ["Account"]`. It warms Rails schema metadata at boot/reload without reading rows; it does not add JSON hydration to qsql.

## Verify

- Run `qsql check --strict --json --static-sql PATH`, or `QSQL_CHECK_STRICT=1 QSQL_CHECK_STATIC_SQL=1 bin/rake qsql:check:json` in Rails. `--strict` requires nonempty, complete coverage; sequential scans only warn. Raise `QSQL_MAX_VARIANTS` if needed. `--lint` rejects direct interpolation and dynamic string builders whose parts aren't literals before loading files; `--static-sql` extends `--lint` to require literal SQL at recognized declarations. Neither traces data flow.
- Discover queries with `qsql list PATH`. Expand variants or plans offline with `qsql show --sql-only NAME PATH`; omit `--sql-only` for types. Pass **trusted `.rb` files** or directories: explicit paths are taken literally (no implicit `.rb`), non-`.rb` paths are refused, and syntax errors fail before any file loads. Run `check` against a development or staging database; it plans without executing SQL. Configure Rails databases before initializers run.
- For literal declarations next to a model or service method, use `qsql list --scan PATH` or add `--scan` to `show`, `check` or `affected` to parse **all** input paths without loading the Ruby. Use a named module starting with `extend ::Qsql::Queries`, direct query assignments and separate literal `.optional` or `.custom_plan` calls. Keep complex declarations in trusted files. This doesn't change Rails loading. `qsql callers NAME PATH` is always parse-only.
- Test the real call path and assert the result. For access-scoped queries, test both a caller who should see a row and one who must not.
- Project instructions win: look for an `AGENTS.md` next to the query files.
