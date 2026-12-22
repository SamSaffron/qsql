# qsql

SQL-first data access for Ruby and PostgreSQL. Put the SQL, its binds, and its result shape in one named definition.

- **Fast by design.** Compile at boot or first use. Warm calls bind, execute and shape results. [Benchmarks](#benchmarks).
- **Declare SQL. Bind values.** qsql replaces `:id` with `$1`, never with the value. Even unprepared calls send values separately.
- **Agent first.** No hidden joins or lazy loads. Errors point to the definition. Prefer one explicit query over chains of helpers.

## Quick start

Add `gem "qsql"` to your Gemfile and run `bundle install`. Needs Ruby 3.3+, PostgreSQL 16+, `pg` built with libpq 14+, and `standard_conforming_strings = on`.

```ruby
require "qsql"

module UserQueries
  extend Qsql::Queries

  ById = one <<~SQL
    SELECT id, username FROM users WHERE id = :id
  SQL
end

db = Qsql.connect(PG.connect(dbname: "forum"))
Qsql.boot!(db) # optional: compile definitions now instead of on first use
user = UserQueries::ById.call(db, id: 7)
user&.username
```

Rows expose only selected columns (`row.username`, not `row[:username]`). Missing readers raise. Bind keywords match the SQL exactly. Standalone apps can set `Qsql.source` to a `Qsql::Pool` and lease with `Qsql.with { |db| ... }`.

| Declaration | Returns |
|---|---|
| `many` / `one` | Array of rows / first row or `nil` |
| `column` / `value` | Array of one column / first scalar or `nil` |
| `tuples` | Array of arrays |
| `exec` | Rows affected |
| `many(...).index_by(:id)` | Hash of rows; duplicate keys raise |
| `many(...).group_by(:key)` | Hash of row arrays in result order |

## Rails

Use `gem "qsql", require: "qsql/rails"` and declare queries in `app/queries/`. The Railtie compiles them on boot and reload. `Qsql.with` leases `ActiveRecord::Base` by default and shares its transaction. For a role or shard switch on an abstract class, lease from that same owner:

```ruby
ApplicationRecord.connected_to(role: :reading) do
  Qsql.source.with(connection_owner: ApplicationRecord) do |db|
    UserQueries::ById.call(db, id: 7)
  end
end
```

Use `Qsql.source.transaction` for Rails-managed transactions and callbacks. Opt-in direct pools use separate connections **and do not share Rails transactions or fixtures**. The [Rails guide](docs/rails.md) covers leases, write grants and hydrating complete rows as persisted Active Record records, including [JSON, JSONB and inet columns](docs/rails.md#json-jsonb-and-inet-columns).

## Check

```sh
bundle exec qsql list app/queries
bundle exec qsql show --sql-only UserQueries::ById app/queries
bundle exec qsql check --strict --json --static-sql app/queries  # live schema
# Rails: QSQL_CHECK_STRICT=1 QSQL_CHECK_STATIC_SQL=1 bin/rake qsql:check:json
```

`list` shows names, binds, parts and locations offline. `show` expands queries, variants (`'QueryName[part]'`) and plans; omit `--sql-only` for database types. `check` plans single statements without executing them (run against a development or staging database). `--strict` requires complete, nonempty coverage. `--lint` rejects direct interpolation and dynamic string builders whose parts aren't literals before loading files; `--static-sql` includes `--lint` and requires literal SQL at recognized declarations. Pass **trusted `.rb` files** or directories: explicit paths are taken literally (no implicit `.rb`), non-`.rb` paths are refused, and syntax errors fail before any file loads. Test permitted and excluded viewers separately. [Audit options and coverage](docs/operations.md#check-and-show).

For query constants next to a service or model, `qsql list --scan app/models/topic.rb` parses the file **without running it**. Use `--scan` with `show`, `check` or `affected` too. [Supported declarations and limits](docs/operations.md#scan-without-loading-application-code).

## Migrating from MiniSql

Start with `qsql migrate inspect --json app lib`. It parses Ruby offline, suggests a result shape for each `DB` call, and flags risks such as shared argument hashes and retries that depend on a `PG` exception. For a trusted file, `qsql migrate check app/models/topic_user.rb` also plans static candidates against a development database without running them. **A successful plan isn't proof of parity:** `IN (:ids)` can typecheck as an integer even when the caller passes an array. [Migration guide](docs/migration.md).

## Batch reads

Use `WHERE id = ANY(:ids)` and key results by ID instead of querying once per item. `.skip_if_empty(:ids)` is only for an empty array that guarantees no rows **and no required side effects**. For related rows, declare `.has_many` and call a named `.with(:children)` plan; it loads children once for all parents. [Association and array examples](docs/queries.md#batch-by-key).

## Values and query structure

A search helper should return a pattern, not a `WHERE` clause. For `name ILIKE :pattern`, pass `pattern: "%#{term}%"`. A `?` or `:id` in `term` can't add a bind. `%` and `_` remain wildcards. Never reuse rendered SQL as a template. For `json`/`jsonb` binds, pass a `Hash` or `Array`; a Ruby `String` encodes as a JSON string.

To change structure, declare `.optional(:by_author, "AND author_id = :author_id")` at `/*by_author*/`. Select `.variant(:by_author)` and supply its binds. When different branches add filters, keep each choice and its binds together:

```ruby
q = Forum::LatestTopics.build(viewer: viewer.id, limit: 30)
q.use(:in_category, category_id:) if category_id
q.use(:by_author, author_id:) if author_id
rows = q.call(db)
```

This uses the same named variant and the same connection as an explicit `.variant(...).call(db, ...)`. [Variants, fragments and building a call](docs/queries.md#optional-parts-and-shared-sql).

To reuse a permission check inside another read or write, import a named read: `subquery :visible, ::Access::Categories, binds: { viewer: :owner }`. Use `WHERE category_id IN {visible}` in the consumer. It's one statement, not a separate lookup. [Shared scopes, variants and bind contracts](docs/queries.md#reuse-a-named-read-as-a-subquery).

## Pipelines

Queue independent statements together and read their handles after the block. Start another stage only when it needs the previous results:

```ruby
# Using the bundled repository's examples/forum.rb declarations:
user, topics = db.pipeline do |p|
  [p.call(Forum::UserById, id: 7), p.call(Forum::LatestTopics, viewer: 7, limit: 30)]
end
user.value&.username
topics.value.first&.title
```

Warm statements in a batch share one execution round trip. Boot moves schema discovery out of the batch. `sql.qsql` counts statements, not trips. [Batch errors and ordering](docs/queries.md#pipelines) · [Measuring round trips](docs/development.md#pipeline-measurements).

## Prepared statements and custom plans

Prepared statements are the default. When table statistics vary widely across bind values (skewed tenant/category IDs, wide `LIMIT` swings, or variable `ANY(:ids)` sizes), opt out of cached generic plans so PostgreSQL plans each call with its real values:

- **Whole query:** `TopicPosts.custom_plan` (or `TopicPosts = many(<<~SQL).custom_plan`) always executes via unnamed `exec_params`.
- **Specific optional parts:** `LatestTopics.custom_plan(:in_category, :search)` uses custom planning for any variant that activates those parts while keeping the base query and other variants prepared.
- **Single call or pipeline entry:** `Query.call(db.unprepared, ...)` or `p.unprepared.call(Query, ...)` inside `db.pipeline`.

[Plans and schemas](docs/queries.md#plans-and-schemas).

## Benchmarks

In the [published benchmark](https://github.com/SamSaffron/qsql/blob/main/bench/RESULTS.md), warm primary-key reads took **8.12 µs** for qsql rows vs **8.01 µs** for hand-written binary `pg`. With **0.30 ms** of injected RTT, eight independent reads went from **3.74 to 0.66 ms** per batch. These are measurements for those workloads, not production predictions. [Run or reproduce benchmarks](docs/development.md#benchmarks).

## Guides

| If you need to… | Read |
|---|---|
| Inventory MiniSql calls, check candidates and verify a port | [Migration](docs/migration.md) |
| Batch nullable keys, write with `RETURNING`, or control prepares | [Query patterns](docs/queries.md) |
| Pick a Rails source, keep transaction semantics, or hydrate records | [Rails](docs/rails.md) |
| Audit SQL, migrate under running processes, instrument calls, or configure PgBouncer | [Checking and operations](docs/operations.md) |
| Run tests or benchmark qsql against `pg` | [Development](docs/development.md) |

### For coding agents

Find callers offline: `qsql callers UserQueries::ById [--json] app` (flags uncertain calls). Copy the [qsql skill](skills/qsql/SKILL.md):

```sh
mkdir -p .agents/skills
cp -R "$(bundle info --path qsql)/skills/qsql" .agents/skills/
```

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
