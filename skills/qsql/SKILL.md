---
name: qsql
description: ALWAYS activate before reading, writing or debugging code that uses qsql (Ruby + PostgreSQL) - `*_queries.rb`, `extend Qsql::Queries`, `Query.call(db, ...)`, `Query.build` / `.use` / `.resolve`, `Qsql.with`, `db.pipeline`, `index_by`/`group_by`, `/*marker*/` parts, `qsql check` / `--scan`, MiniSql migrations to qsql, or any `Qsql::` error.
---

# qsql

Declare queries as constants in a module with `extend Qsql::Queries`. qsql compiles against the live schema and returns plain data. No lazy loads. `Qsql.with { |db| ... }` leases a connection (Active Record by default in Rails); reuse the caller's `db` if supplied. Requires Ruby 3.3+, PostgreSQL 16+, libpq 14+ and `standard_conforming_strings = on`.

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

A key with no rows is absent from a keyed hash: use `hash[id]` or `hash.fetch(id, [])`. Only declare `.skip_if_empty(:ids)` on `many` if an empty array guarantees **no rows and no required side effects**. `id <> ALL(:ids)` means “exclude nothing” for `[]`; skipping would return the wrong result.

**Porting MiniSql:** `query_single` can flatten multiple columns; `column` and `value` require exactly one. Check whether consumers expect string-keyed hashes or row readers. MiniSql's `where` wraps predicates in parentheses; qsql doesn't add that grouping, so write `AND (a OR b)`. Preserve the distinction between an absent filter, an empty selection and no access grants.

## Rules that bite

1. **A row has exactly the columns in its SELECT.** Need another value? Add it to the SELECT (alias with `AS name`). `row[:x]` does not exist; call `row.x`.
2. **Declare SQL. Bind values.** Never reuse rendered SQL as a template. For `name ILIKE :pattern`, pass `pattern: "%#{term}%"`. Pass exactly the keywords the statement uses. Bind arrays with `= ANY(:ids)` / `<> ALL(:ids)`. For `json`/`jsonb` binds, pass a `Hash` or `Array` (a Ruby `String` encodes as a JSON string). Integer binds (including `oid`/`oid[]`) reject strings like `"12abc"`.
3. **One query per batch, never per item.** Load a page of ids with `ANY(:ids)` and look rows up in a keyed hash; never call a query inside a loop over rows.
4. **Pipelines:** `handle = db.pipeline { |p| p.call(Query, **binds) }`; read `handle.value` after the block. Queue independent calls on the same `p`; start the next stage only when it needs the previous results. Use `p.unprepared.call(Query, **binds)` to run an individual call unnamed inside a prepared pipeline. `sql.qsql` counts statements, not trips. [Pipeline measurements](https://github.com/SamSaffron/qsql#pipelines).
5. **Optional parts:** `Q.optional(:part, "SQL")` replaces every occurrence of `/*part*/`; `Q.optional(:part, marker_a: "...", marker_b: "...")` replaces several markers. Pick at runtime with `Q.variant(*parts)` using declared `Symbol` names. Parts that replace the same marker are alternatives and can't be selected together. Never build SQL strings at runtime.

   When branches or helpers contribute filters, start on the **base query** (not a variant). Keep mandatory access checks in the base SQL. For example, one choice can add both a join and its filter:

   ```ruby
   module SQL
     extend ::Qsql::Queries

     Posts = many <<~SQL
       SELECT p.id FROM posts p /*membership*/
       WHERE p.topic_id = ANY(:visible_topic_ids) /*scope*/
     SQL
     Posts.optional :in_group, membership: "JOIN group_users gu ON gu.user_id = p.user_id",
                               scope: "AND gu.group_id = :group_id"
   end

   # Inside the caller, after checking access to the topics and group:
   q = SQL::Posts.build(visible_topic_ids:)
   q.use(:in_group, group_id:) if group_id
   rows = q.call(db)
   ```

   `.build` takes base binds only; `.use` takes that part's binds and returns the same invocation. Keep bind tokens whole across markers. Repeating a part is fine; supply a shared bind once or pass the **same object** (`equal?`). All variants must return the same columns and types.

   `statement, binds = q.resolve` returns the canonical statement and frozen keywords without I/O. Use `p.call(statement, **binds)` in a pipeline or `statement.with(:tags).call(db, **binds)` separately for a load plan. Don't pass `q` to `p.call`. Both `resolve` and `call` seal the selection on successful resolution: no further `.use`. Calling again executes again. Values aren't deep-frozen; pipelines snapshot them at enqueue. Don't share invocations across requests, threads or reloads.

   **Shared scopes:** use `subquery :visible, ::Access::Categories, binds: { viewer: :owner }` and `WHERE category_id IN {visible}` in a read or write. qsql adds parentheses. Avoid outer CTEs that shadow a permission table; schema-qualify it where possible. Import a previously declared, non-locking read or fixed `.variant(:part)` without a trailing semicolon. Finish declaring the source before importing it. Unmapped binds share names; rename explicitly for owner vs viewer, keep PostgreSQL types identical. Only SQL is embedded, not Ruby result shaping (`one` doesn't add a limit), skip rules or associations. Test both permitted and denied callers. [Example](https://github.com/SamSaffron/qsql/blob/main/docs/queries.md#reuse-a-named-read-as-a-subquery).
6. **Rails connections, roles and shards:** By default `Qsql.with` borrows `ActiveRecord::Base`'s connection for the block and then gives it back. Don't keep `db` afterwards, and keep session state (temp tables, advisory locks, `SET`) in one block or transaction. Inside a switch scoped to an abstract model, e.g. `ApplicationRecord.connected_to(role: :reading)`, use `Qsql.source.with(connection_owner: ApplicationRecord) { |db| ... }`. Check the role of later lazy reads separately.
7. **Direct Rails pools:** `config.qsql.pools = :direct` gives `Qsql.with` its own pools. To opt in only at specific call sites, keep the default and set `config.qsql.direct_pool_size`, then call `Qsql.direct_source.with`. Direct leases don't share Rails transactions or fixtures. They permit only exact, configured write labels, including variant suffixes, on a current non-replica writing lease. Sidecar writes also need `allowed_writes:` on that block; nested scopes replace grants. Pipeline writes need permission at enqueue and send. Outside Railtie boot, call `validate_allowed_writes!` before issuing writes. Use PostgreSQL roles and grants for enforcement; don't mutate session state in pooled leases ([Rails sources](https://github.com/SamSaffron/qsql/blob/main/docs/rails.md#choose-a-connection-source) · [runtime boundaries](https://github.com/SamSaffron/qsql/blob/main/docs/operations.md#sessions-and-runtime-boundaries)).
8. **Rails records:** `Qsql::Rails.instantiate(Marker, row)` checks a complete typed row and returns a persisted record for `update!` or `destroy!`. Select all model columns at their database types (including primary key, lock version and STI column); use `columns: { id: :marker_id }` for aliases. Built-in `json`, `jsonb`, `inet` and `inet[]` columns work with Rails' own types. Use a finder for custom attribute types on these columns, `jsonb[]`, `cidr` or partial records. Hydrating a `RETURNING` row doesn't run create callbacks.

   For loaded associations, use `Qsql::Rails.hydrate(Topics.with(:posts), "Topic")`. Select complete rows and match the exact Rails association keys; SQL controls filtering and order. `hydrate(...).call(db, ...)` rejects a Rails-leased or direct-leased `db` for a different `db_config`, role, or shard (or without an active lease); standalone `Qsql::DB`, `instantiate`, and `project` check shape only. The Railtie prepares metadata at boot/reload. For other roles/shards, call `.prepare!` inside the matching startup `connected_to` block; with `skip_boot`, use `prepare!(db)`. Use string model names so `qsql show`, `qsql check`, and `qsql:check` can load the declarations without loading models.
9. **Rails-managed transactions:** Use `Qsql.source.transaction(connection_owner: ApplicationRecord) { |db, transaction| ... }` for the shared lease and Rails' `after_commit`/`after_rollback` token. Joins by default; `requires_new: true` asks for a nested transaction, not a second connection. Use `db.transaction` only for standalone or direct leases. Rescue outside the failed Rails scope; an aborted transaction must not run commit callbacks. SQL writes don't run model validations, callbacks or `dependent: :destroy`.
10. **Paired nullable keys:** Transpose the list of pairs into two equal-length arrays (two empty arrays for no pairs), then use `unnest(:a::text[], :b::text[]) AS wanted(a, b)` in `EXISTS`. Use `IS NOT DISTINCT FROM` on a nullable column. Separate `ANY` predicates would match unintended cross-pairs.
11. **Write primitives are SQL.** Use `many` with multi-row `INSERT … RETURNING` for typed output and return a correlation key, not an assumed row order. Use `ON CONFLICT` for unique-key upserts and `MERGE` for conditional DML (`MERGE … RETURNING` requires PostgreSQL 17+; concurrency semantics differ). Use equally sized, typed `unnest` arrays with unique keys for bulk inserts or `UPDATE ... FROM`; use `FOR UPDATE ... SKIP LOCKED` inside a statement to claim rows. In data-modifying CTEs, pass rows via `RETURNING` instead of rereading a sibling CTE's target table. Batch independent writes on the same transaction; do not change dependency or error ordering just to save a trip.
12. **Time boundaries:** qsql treats `timestamp without time zone` as UTC and truncates sub-microseconds on `timestamp` and `timestamptz` binds (`floor(6)`), matching Active Record and PostgreSQL binary encoding (so `end_of_day` and `Time.now` don't round up). Still prefer `created_at >= :start_at AND created_at < :next_start` for whole days.
13. **Custom plans when stats vary widely:** Named prepared statements switch to a cached generic plan after 5 calls if it estimates cheaper. When bind values drive very different plans (skewed IDs, wide `LIMIT` swings, variable `ANY(:ids)` cardinality, prefix `LIKE`), declare `Query.custom_plan` (whole query, or chained `many(<<~SQL).custom_plan`) or `Query.custom_plan(:part_a, :part_b)` (only variants activating those optional parts) to run on unnamed `exec_params` with real values. For a single skewed call, pass `db.unprepared` or use `p.unprepared.call(...)` inside a pipeline. `subquery` embeds SQL only and does not propagate `custom_plan` to consumers.
14. **Migrations under running processes:** list the columns; use `*` only for rows that become Active Record records (`qsql check` warns about others). Running processes ignore added columns and accept integer width and `varchar`/`text` changes. Dropped, renamed or otherwise retyped result columns raise `Qsql::SchemaMismatch` until restart, so deploy code that no longer selects them first. Never change a result column to an incompatible type in place: unnamed (`custom_plan`, `prepare: false`) and pooled calls on open connections can misread it. In a transaction, the first use of a statement made stale by a migration fails once per connection: retry the whole transaction. [Details](https://github.com/SamSaffron/qsql/blob/main/docs/operations.md#migrations-while-processes-run).

`has_many` needs an unkeyed `one`/`many` parent and read-only `many` children. `.with(:tags, :posts)` reads the parents first, then batches the two children. Use `Qsql.subscribe(:pipeline)` for execution batch counts.

## Project rows without moving a read

Run `RelatedRecord.transform_values!(Related.call(db, ids:))` where the read already happens. The declaration is `RelatedRecord = Qsql::Rails.project(Related, "Status")` for a complete `.index_by` query. It replaces typed values in place, keeps keys, and does not load associations. On a later conversion error, discard the partly converted hash. Boot or explicitly prepare metadata for the model's current pool; `prepared?` checks readiness without I/O, and conversion never prepares on demand. Active Record callbacks may still issue SQL. [Projection and preparation](https://github.com/SamSaffron/qsql/blob/main/docs/rails.md#project-already-read-keyed-rows).

For serializers calling Active Record's own `instantiate`, `config.qsql.preload_model_metadata = ["Account"]` warms Rails schema metadata at boot/reload without loading rows or checking the attributes. Test with populated rows. For serializers that require MiniSql's `read_attribute_for_serialization` hook, use a separate `Scores.row { def read_attribute_for_serialization(name) = public_send(name) }` on that query. `--scan` accepts `.row` blocks containing only instance method definitions on `many` or `one`; it doesn't install or run them.

## Port MiniSql calls

Run `qsql migrate inspect --json PATH` first. It parses Ruby offline, including files that aren't qsql query declarations. For trusted inputs, `qsql migrate check --json PATH` plans single static candidates on a development database, without running the application. Read `warnings` and `skipped` as well as failures. Neither command rewrites files or proves parity. Follow `builder_escape` sites into helpers and plugins before porting filters, especially permissions. Check the caller: replace list expansion (`IN (:ids)` or `ARRAY[:ids]` can typecheck as a scalar), pass exactly the declared keys, and check Rails exception translation and retries. Compare both implementations on equivalent disposable fixtures, including nulls, empty arrays, denied viewers, returned types, affected rows, persisted state and rollback. [Migration guide](https://github.com/SamSaffron/qsql/blob/main/docs/migration.md).

## Verify

- Run `qsql check --strict --json --static-sql PATH`, or `QSQL_CHECK_STRICT=1 QSQL_CHECK_STATIC_SQL=1 bin/rake qsql:check:json` in Rails. `--strict` requires nonempty, complete coverage overall, not that each file declares a query; sequential scans only warn. Raise `QSQL_MAX_VARIANTS` if needed. `--lint` rejects direct interpolation and dynamic string builders whose parts aren't literals before loading files; `--static-sql` extends `--lint` to require literal SQL at recognized declarations. Neither traces data flow.
- Discover queries with `qsql list PATH`. Expand variants or plans offline with `qsql show --sql-only NAME PATH`; omit `--sql-only` for types. Pass **trusted `.rb` files** or directories: explicit paths are taken literally (no implicit `.rb`), non-`.rb` paths are refused, and syntax errors fail before any file loads. Run `check` against a development or staging database; it plans without executing SQL. Configure Rails databases before initializers run.
- **Queries inside application files:** use `qsql list --scan PATH`, `qsql show --scan --sql-only 'SQL::Posts[in_group]' PATH` or `qsql check --scan --strict PATH`. `--scan` parses **all** paths without running Ruby or following `require`. Typed `show`, `check` and `affected --table TABLE` still need PostgreSQL. Run a separate check for trusted query files.
- **Scan subset:** use an unconditional named module like the example above, outside methods and blocks (including `class_methods do`). Start with `extend ::Qsql::Queries`, declare literal `fragment :name, "SQL"` before use, assign literal SQL directly to query constants via a constructor, then use separate literal `.optional` calls. You can reopen the same query module unconditionally within the **same enclosing class/module and file** (for example, placing `module SQL` next to each method); repeating `extend ::Qsql::Queries` is optional. Any query accepts `.custom_plan` (chained on the constructor or on a preceding query, with optional literal symbol part names for per-part custom planning), and a `many` query accepts `.index_by(:id)` or `.group_by(:topic_id)` and `.skip_if_empty(:ids)` separately or chained, on the constructor or a preceding query. A `subquery` import must name an earlier local query or an absolute `::Module::Query` in the scanned inputs; use literal symbols for parts and binds. No cross-file or conditional reopening, interpolation, other chains or associations in scanned declarations. Rails must still load the owner normally. Use `config.qsql.scan_globs` to include scanned application files in `rake qsql:check` without adding them to Rails boot or reload.
- `qsql callers NAME PATH` is always parse-only. If the app defines `DB.call(Query, ...)` and `DB.pipeline`, pass `--facade DB` (or the app's namespaced constant). A `.build` hit shows construction, not execution. Inspect uncertain local invocation and variant matches.
- Test the real call path and assert the result. For access-scoped queries, test both a caller who should see a row and one who must not.
- Project instructions win: look for an `AGENTS.md` next to the query files.
