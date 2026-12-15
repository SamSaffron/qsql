# qsql

SQL-first data access for Ruby and PostgreSQL. Put the SQL, its binds, and its result shape in one named definition.

- **Fast by design.** Compile at boot or first use. Warm calls encode binds, execute SQL, and shape the result. [See measured costs](#benchmarks).
- **Easy to secure and audit.** Declare SQL and variants in source; pass request values separately as binds. Inspect what actually runs with [`qsql show`](#check).
- **Agent first.** No hidden joins or lazy loads. Errors name what went wrong and point back to the definition. Prefer one explicit query over helpers an agent has to trace across files.

## Quick start

Add `gem "qsql"` to your Gemfile and run `bundle install`. Needs Ruby 3.3+ and `pg` built with libpq 14+; `qsql check` needs PostgreSQL 16+.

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

Rows expose only the selected columns, as methods (`row.username`, not `row[:username]`). A missing reader raises; nothing fetches more data. Bind keywords match the SQL exactly. For a standalone app, set `Qsql.source` to a `Qsql::Pool` and use `Qsql.with { |db| ... }` to lease for a block.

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

Use `Qsql.source.transaction` for Rails-managed transactions and callbacks. Opt-in direct pools use separate connections **and do not share Rails transactions or fixtures**. See the [Rails guide](docs/rails.md) for leases, write grants, and typed rows as Active Record records.

## Check

```sh
bundle exec qsql show --sql-only UserQueries::ById app/queries  # no database
bundle exec qsql check --strict --json --lint app/queries       # live schema
# Rails: QSQL_CHECK_STRICT=1 QSQL_CHECK_LINT=1 bin/rake qsql:check:json
```

`show` expands an exact query, variant (`'QueryName[part]'`), or named load plan. Omit `--sql-only` to see database types and signatures. `check` plans SQL without executing the statements. Strict mode fails on empty or incomplete coverage; `--lint` flags direct Ruby interpolation in query declarations. Both commands **load trusted Ruby files**. Neither proves access rules: test who can and can't see the same row. [Audit options and coverage](docs/operations.md#check-and-show).

## Batch reads

Use `WHERE id = ANY(:ids)` and key results by ID instead of querying once per item. `.skip_if_empty(:ids)` is only for an empty array that guarantees no rows **and no required side effects**. For related rows, declare `.has_many` and call a named `.with(:children)` plan; it loads children once for all parents. [Association and array examples](docs/queries.md#batch-by-key).

### Optional parts and shared SQL

Declare `.optional(:by_author, "AND author_id = :author_id")` at a `/*by_author*/` marker. Call `.variant(:by_author)` with the binds that variant uses. Choose from trusted parts at runtime; don't build SQL from request values. [Variants, alternative markers, and fragments](docs/queries.md#optional-parts-and-shared-sql).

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

## Benchmarks

In the [published benchmark](https://github.com/SamSaffron/qsql/blob/main/bench/RESULTS.md), warm primary-key reads took **8.12 µs** for qsql rows vs **8.01 µs** for hand-written binary `pg`. With **0.30 ms** of injected RTT, eight independent reads went from **3.74 to 0.66 ms** per batch. These are measurements for those workloads, not production predictions. [Run or reproduce benchmarks](docs/development.md#benchmarks).

## Guides

| If you need to… | Read |
|---|---|
| Batch nullable keys, write with `RETURNING`, or control prepares | [Query patterns](docs/queries.md) |
| Pick a Rails source, keep transaction semantics, or hydrate records | [Rails](docs/rails.md) |
| Audit SQL, instrument calls, or configure PgBouncer | [Checking and operations](docs/operations.md) |
| Run tests or benchmark qsql against `pg` | [Development](docs/development.md) |

### For coding agents

Find callers offline (no load): `qsql callers UserQueries::ById [--json] app` (flags uncertain dynamic calls). Copy the [qsql skill](skills/qsql/SKILL.md):

```sh
mkdir -p .agents/skills
cp -R "$(bundle info --path qsql)/skills/qsql" .agents/skills/
```

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
