# qsql

A data access layer for PostgreSQL and Ruby, built on three rules:

1. **Fast by design.** Compile queries at boot or first use. A warm call encodes its binds, runs the SQL and builds the requested result. [Measure it against hand-written `pg`](#benchmarks).
2. **Easy to secure, easy to audit.** Make the safe path the fast path: declare SQL and its variants in source, and pass request values separately as binds. Inspect the final SQL with `qsql show` when reviewing access rules. A query can pass a schema check and still be missing its tenant filter.
3. **Agent first.** Optimize for the tokens an agent needs to get a change right, not for the shortest call site. An agent's context window is finite: an explicit `JOIN` costs one line, but a helper that hides it can take three files to understand. Keep the SQL, its binds and its result shape in one named definition.

   Errors are part of the API: make mistakes hard to miss and easy to fix. Reading a column the query didn't select raises instead of returning `nil` or fetching more data. The message names the query, lists the available columns and points to the `SELECT`, so the agent can decide whether to fix the caller or the SQL. [`qsql check --strict --json app/queries`](#check) checks the SQL against the schema and fails on incomplete coverage without booting the app.

## Installation

Add [qsql from RubyGems](https://rubygems.org/gems/qsql) to your `Gemfile` and run `bundle install`:

```ruby
gem "qsql"
```

To install the `qsql` command without Bundler, run `gem install qsql`.

Needs Ruby 3.3+ and the `pg` gem built against libpq 14 or newer. `qsql check` needs a PostgreSQL 16+ server. See the [changelog](CHANGELOG.md) for release notes.

## For coding agents

The gem ships an [Agent Skill](skills/qsql/SKILL.md) that covers result shapes, common mistakes, and how to verify a change. Copy it into your app so agents can load it:

```sh
mkdir -p .agents/skills
cp -R "$(bundle info --path qsql)/skills/qsql" .agents/skills/
```

## Define queries

A query is SQL assigned to a constant. The method says what comes back.

```ruby
require "qsql"

module Forum
  extend Qsql::Queries

  UserById = one <<~SQL
    SELECT id, username, name, trust_level, created_at
    FROM users
    WHERE id = :id
  SQL

  TopicIdsByAuthor = column <<~SQL
    SELECT id FROM topics WHERE user_id = :user_id ORDER BY id
  SQL

  RenameUser = exec <<~SQL
    UPDATE users SET name = :name WHERE id = :id
  SQL
end
```

| Method | Returns |
|---|---|
| `many` | Array of rows |
| `one` | first row or `nil` |
| `column` | Array of the single column |
| `value` | the single column of the first row, or `nil` |
| `tuples` | Array of Arrays, no row objects |
| `exec` | number of rows affected |

A `many` query can build a Hash directly. `index_by` requires unique keys and raises on duplicates; use `group_by` to keep all rows in result order. Declare at most one of the two. Read columns on each row with methods, not `[]`.

```ruby
PostsByTopic = many("SELECT topic_id, id FROM posts WHERE topic_id = ANY(:ids) ORDER BY id")
  .group_by(:topic_id).skip_if_empty(:ids)
```

Only declare `skip_if_empty` when an empty array guarantees no rows **and no required side effects**. After compilation it returns `[]` or `{}` without SQL. `nil` is still sent to PostgreSQL. Keep association load plans on unkeyed parent queries.

## Call them

```ruby
db = Qsql.connect(PG.connect(dbname: "forum"))   # one per PG::Connection
Qsql.boot!(db)                                   # compile everything now, not on the first request

user = Forum::UserById.call(db, id: 7)
user.username                                    # => "user7"
user.to_h                                        # => { id: 7, username: "user7", name: "User Number 7", ... }

Forum::TopicIdsByAuthor.call(db, user_id: 7)     # => [6, 2006, 4006, 6006, 8006]
Forum::RenameUser.call(db, id: 7, name: "Sam")   # => 1
```

Binds are keyword arguments, so mistakes are named:

```
Forum::UserById.call(db)             # ArgumentError: Forum::UserById missing bind :id (expects: id)
Forum::UserById.call(db, id: "x")    # ArgumentError: bind :id expects an integer, got String
```

Naming the query and its binds costs a forwarding call (~30ns under YJIT), so it is on outside production (`Qsql.diagnostics`, `QSQL_DIAGNOSTICS=0|1`, Rails `config.qsql.diagnostics`). In production `call` is the generated method itself and Ruby's plain `missing keyword: :id` is raised. Set it before queries compile.

Rows are generated classes with one reader per selected column, plus `to_h`. Nothing else: no lazy loading, no dirty tracking. Calling a column that isn't selected names the query, its columns and where to add it.

## Connection sources

```ruby
pool = Qsql::Pool.new(size: 8, checkout_timeout: 2) { PG.connect(dbname: "forum") }
Qsql.source = pool
Qsql.boot!  # use the configured source
user = Qsql.with { |db| Forum::UserById.call(db, id: 7) }
pool.transaction { |db| Forum::RenameUser.call(db, id: 7, name: "Sam") }
```

Outside Rails, set `Qsql.source` to the pool. Inside Rails, use its source, which leases Active Record by default. `pool.with` and `Qsql.with` lease for the block; don't keep the `db` afterward. A nested `with` on the same thread or fiber gets the same connection, as in Rails, so an outer transaction covers it. The timeout is in seconds and raises `Qsql::Pool::CheckoutTimeout`. Broken connections are replaced, never retried on your behalf. `pool.disconnect!` closes idle connections immediately and checked-out ones on return. Fork from outside connection setup; children open their own sessions.

## Rails

```ruby
# Gemfile
gem "qsql", require: "qsql/rails"

# app/queries/user_queries.rb
module UserQueries
  extend Qsql::Queries
  ById = one("SELECT id, username FROM users WHERE id = :id")
end

# In a controller, job or other Rails executor block:
user = Qsql.with { |db| UserQueries::ById.call(db, id: 7) }
```

Rails lends qsql its current `ActiveRecord::Base` connection by default. There is no second pool: queries see the same transaction, session settings, and role or shard switch for that connection owner. Open a Rails transaction with `ActiveRecord::Base.transaction` and call `Qsql.with` inside it.

If your app switches roles or shards on an abstract model such as `ApplicationRecord`, pass that same class to the configured Rails source. A switch scoped to `ApplicationRecord` alone does not change the connection used by `Qsql.with`.

```ruby
ApplicationRecord.connected_to(role: :reading) do
  Qsql.source.with(connection_owner: ApplicationRecord) do |db|
    UserQueries::ById.call(db, id: 7)
  end
end
```

A role switch only covers the queries you run inside that scope. If a serializer or other later code still issues SQL, check its role separately. Testing two pools on the same database can prove pool selection, not behavior under replica lag.

Writes respect Rails' write guard (`while_preventing_writes`, reading roles) before the write is executed, and PostgreSQL read-only errors surface as `ActiveRecord::ReadOnlyError`. Cold compilation can still describe the statement. qsql classifies the SQL, not `one` or `exec`: it recognizes data-modifying commands (including inside `WITH`), row locks, `SELECT INTO`, and `EXECUTE`. `qsql check --json` shows the reason as `writes`. A function that writes behind a `SELECT` cannot be seen by this check; enforce read-only access in PostgreSQL when it is required.

A pipelined write is checked against the Rails role when queued. The batch checks the role again and clears the Rails query cache just before sending writes, so reads cached while collecting the batch do not survive it. An empty `skip_if_empty` call sends nothing and does not clear the cache.

The Railtie compiles queries after initialization and again on development reload. Set `config.qsql.skip_boot = true` or `QSQL_SKIP_BOOT=1` for database-free tasks such as asset precompilation.

To avoid a first-use metadata checkout when your application calls Active Record's own `instantiate` (for example, on JSON or partial attributes in a serializer), declare the concrete model names in the environment that uses that path:

```ruby
# config/environments/production.rb, inside Rails.application.configure
config.qsql.preload_model_metadata = ["Account", "Doorkeeper::Application"]
```

The default is an empty list. On boot and reload, the Railtie loads each model's Rails schema and primary key using a temporary lease from its current Rails pool. This works even without any qsql queries and with direct qsql pools; it does not switch roles or shards. Both skip-boot settings suppress the preload, and the standalone SQL checker does not resolve the models. The declaration loads metadata only: it does not fetch rows, assemble associations, change qsql's hydration type checks, or add a request-time fallback.

For an allocation comparison on the default, global direct, and explicit sidecar Rails sources, run `bundle exec ruby --disable-yjit bench/rails_allocations.rb` against a disposable database. This includes a reentrant direct lease to measure warm pool lookup without another checkout. The script shows how to select a baseline checkout using the same dependency lock.

### Direct Rails pools (opt in)

Set `config.qsql.pools = :direct` in the Rails environments where you want qsql to own its PostgreSQL connections. Leave it unset in development or tests if you need qsql to share Active Record transactions, including transactional fixtures.

Direct `Qsql.with` follows the application's primary abstract class (`primary_abstract_class`, or `ApplicationRecord` by convention) and its current `connected_to` role and shard. Use `Qsql.source.with(connection_owner: OtherRecord)` to follow another owner. Configure Rails' `connects_to` as usual; qsql uses the resolved `database.yml` settings for that pool, including replicas and URL overrides. An unconfigured role raises rather than falling back to the writer. If both roles should use the same database, map them both explicitly in `connects_to`.

The extra pools open libpq connections on demand, without checking out an Active Record adapter. Budget each pool separately: its size (`max_connections` or `pool`) must be finite and positive, and waiting is bounded by Rails' `checkout_timeout`. Forked children open their own connections. Direct pools are read-only by default and do not share Rails transactions, query caches or transactional fixtures. Use `db.transaction` for a standalone SQL transaction; `Qsql.source.transaction` is only available in the default Rails-leased mode.

Direct writes need an active lease on a non-replica pool for the owner's current shard. Both owner and pool must be in `ActiveRecord.writing_role` with Rails' write guards off. Allowlist the exact query label:

```ruby
config.qsql.allowed_writes = ["TokenQueries::TouchLastUsed"]
```

List a variant by its full label (e.g. `TokenQueries::TouchLastUsed[expired]`). The list applies only to direct pools and is validated from the SQL at boot and reload, without a database connection, even with `skip_boot`. Write rejections name the failed check and how to fix it. This is a guard on named statements, not a security boundary: it cannot detect side effects hidden in functions or restrict access to the raw connection. Use PostgreSQL credentials with the minimum grants you need.

### Explicit direct sidecar

Keep `config.qsql.pools = :rails` (the default) to preserve Rails transactions and fixtures for `Qsql.with`, and set a separate connection cap for call sites that opt out of the Rails lease:

```ruby
# config/application.rb or the environment config
config.qsql.direct_pool_size = 2
config.qsql.allowed_writes = ["TokenQueries::TouchLastUsed"]

# This lease permits no named writes, even on the primary.
Qsql.direct_source.with(connection_owner: ApplicationRecord) do |db|
  UserQueries::ById.call(db, id: 7)
end

# app/queries/token_queries.rb or the writer's class/module
TOUCH_LAST_USED_WRITES = ["TokenQueries::TouchLastUsed".freeze].freeze

# Grant only this path's exact write labels, for this block.
Qsql.direct_source.with(allowed_writes: TOUCH_LAST_USED_WRITES) do |db|
  TokenQueries::TouchLastUsed.call(db, id: 7)
end
```

`Qsql.direct_source` is `nil` by default. Set `direct_pool_size` to a positive integer to enable it. The cap is per process and per resolved database config, role, and shard. The sidecar uses the smaller of that cap and the selected Rails pool's `max_connections` (`pool` on older Rails). If Rails has no limit, the sidecar uses its cap. The sidecar inherits `checkout_timeout` but never consumes a Rails connection slot or borrows an adapter. Connections open on first use; a disabled Rails pool (`max_connections: 0`) is rejected on its first sidecar lease. Boot still compiles through `Qsql.source`. Avoid borrowing a Rails adapter inside a sidecar lease if other threads can hold Rails adapters while waiting for the sidecar. If you enable the sidecar alongside global `:direct` mode, the two direct sources have separate pools and caps; the global source still uses the Rails pool size and its existing allowlist behavior. Budget all the pools together.

Pass an array of exact labels from `config.qsql.allowed_writes`, validated at boot and reload even with `skip_boot`. Reuse a frozen array of frozen label strings to avoid copying the grants on every lease; mutable inputs are snapshotted. The direct role, shard, replica and write guards still apply. A nested sidecar lease on the same pool reuses the connection and replaces (does not inherit or add to) the outer grants until it exits. Pipelined writes must be permitted both when queued and when the batch sends. Sidecar SQL never joins a Rails transaction; use `db.transaction` inside the sidecar block. This guards classified named writes, not functions or raw SQL; use database grants for enforcement.

Rails-leased and direct sources translate PostgreSQL errors from named queries, including prepare and pipeline errors, into Active Record exceptions (e.g. `ActiveRecord::RecordNotUnique`). The message starts with `Label: ` and the original PG exception is the `cause`. Errors without a named statement (e.g. `COMMIT`) have no label. Standalone qsql keeps its existing errors.

### Boot and query discovery

Both boot and the Rake tasks discover `app/queries/**/*.rb`. Set `config.qsql.query_globs` in `config/application.rb` to change that; paths are relative to the app root. For development reloading, keep query files in Rails autoload paths and follow Zeitwerk's naming conventions. Query files should only depend on qsql: no `defined?(Qsql)` guards or `git grep` file lists.

```sh
RAILS_ENV=production bundle exec rake qsql:check
RAILS_ENV=production bundle exec rake qsql:check:json
```

The tasks use the selected environment's primary Rails database configuration, including its `DATABASE_URL` override and search path. They load `config/application.rb` and the query files, not `config/environment.rb` or initializers. Put any database configuration the checker needs where it can read it without app boot.

### SQL logging and profiling

The Railtie publishes `sql.qsql` notifications. Subscribe in an initializer to log qsql statements or show them in rack-mini-profiler. The payload has `label`, `sql`, `prepared`, `rows`, `duration` (seconds), and the raw PostgreSQL `connection`. On failure, `error` is a `Qsql::ErrorSummary` (`class_name` and `sqlstate`), **not an exception**. Notifications do not include bound values or server error text. The caller still gets the full exception and cause, which can contain row values; do not log them unredacted. SQL literals are part of the logged SQL, so keep request data in binds. Use `Qsql::Rails.with_notification_name("sql.qsql.shadow") { ... }` to distinguish auxiliary reads from request SQL.

```ruby
ActiveSupport::Notifications.subscribe("sql.qsql") do |event|
  payload = event.payload
  Rails.logger.debug { "#{payload[:label]} (#{event.duration.round(2)}ms) #{payload[:sql]}" }
  Rack::MiniProfiler.record_sql(payload[:sql], event.duration) if defined?(Rack::MiniProfiler)
end
```

If rack-mini-profiler already patches the `pg` driver, don’t also forward qsql events to it or statements may show up twice. Set `config.qsql.notifications = false` to disable the Rails bridge.

## Behind PgBouncer

Use PgBouncer **1.26.1+** and start with:

```ini
pool_mode = transaction
max_prepared_statements = 200
server_reset_query_always = 0
```

Keep Rails `prepared_statements: false` in `database.yml` and `config.qsql.prepare = true`. Named prepares need a `pg` build with `close_prepared` (libpq 17+); otherwise use `prepare: false`. On direct PostgreSQL with an older driver, `max_prepared` is a soft limit: reconnect or reset to reclaim names. `db.pooler` exposes the startup version, pool mode and server cache limit. If an older pooler or proxy hides those parameters, use `pooler: :pgbouncer` (`config.qsql.pooler = :pgbouncer` in Rails) for supported transaction pools.

Use `db.reset_session!(:discard_all)` or `db.reset_session!(:deallocate_all)` outside transactions and pipelines. If you reset the raw driver yourself, call `db.session_reset!` immediately after a successful reset on that same connection; don't clear only the Ruby cache. Rails `reset!` is handled automatically. Failed batches are never replayed; if the frontend is lost, get a fresh lease. A backend `26000` can mean a stale physical cache: investigate and recycle the PgBouncer backends (`RECONNECT`), rather than retrying the write.

Watch `SHOW STATS` deltas for `total_client_parse_count`, `total_server_parse_count`, and `total_bind_count`; steady-state server Parses should be low relative to Binds. `db.prepared` lists frontend names; `pg_prepared_statements` shows the physical backend. Don't depend on session temp tables, locks or arbitrary `SET` state across transactions. Prefer a fixed `search_path` per pool; for signature-changing DDL recycle backends and restart qsql so it recompiles its metadata.

Run the integration suite against a disposable PostgreSQL 18 database with `QSQL_TEST_PGBOUNCER=1 bundle exec rake test`. Set `PGBOUNCER_BIN` if the pinned PgBouncer 1.26.1 binary isn't on your `PATH`.

## Associations

A `has_many` is one more read, run once for all parents with `= ANY(:ids)`. Nothing loads unless you ask. qsql rejects child statements it classifies as writes, including locking reads; run those explicitly instead.

```ruby
LatestTopics = many <<~SQL
  SELECT t.id, t.title, t.highest_post_number, tu.last_read_post_number
  FROM topics t
  LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = :viewer
  WHERE t.visible AND t.deleted_at IS NULL
  ORDER BY t.created_at DESC
  LIMIT :limit
SQL

TagNames = many <<~SQL
  SELECT tt.topic_id, tags.name
  FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id
  WHERE tt.topic_id = ANY(:topic_ids)
SQL

LatestTopics.has_many :tags, TagNames, foreign_key: :topic_id, pluck: :name

# Add behaviour to a row with plain Ruby.
LatestTopics.row do
  def unread? = last_read_post_number.nil? || last_read_post_number < highest_post_number
end

TopicList = LatestTopics.with(:tags)   # a load plan; keep it in a constant
```

```ruby
topics = Forum::TopicList.call(db, viewer: 1, limit: 30)   # 2 statements
topics.first.tags      # => ["support", "performance"]
topics.first.unread?   # => true

Forum::LatestTopics.call(db, viewer: 1, limit: 30).first.tags
# Qsql::NotLoaded: Forum::LatestTopics#tags is not loaded; call it through .with(:tags)
```

- Without `pluck:` the children are rows of the child query.
- `key:` is the parent column to match, `:id` by default.
- The child may take other binds if the parent takes them too. A child that filters on `:viewer` gets the parent's `:viewer`.

## Paired array binds

For keys such as `(shortcode, domain)`, where a `NULL` domain means local, pass two equal-length typed arrays to `unnest`. It zips the arrays by position. Use `IS NOT DISTINCT FROM` to match a null domain to another null domain, and `EXISTS` so repeated input pairs don't duplicate result rows.

```ruby
ByKeys = many <<~SQL
  SELECT e.shortcode, e.domain FROM custom_emojis e
  WHERE EXISTS (
    SELECT 1 FROM unnest(:shortcodes::text[], :domains::text[]) AS wanted(shortcode, domain)
    WHERE wanted.shortcode = e.shortcode AND wanted.domain IS NOT DISTINCT FROM e.domain
  )
SQL

pairs = [["party", nil], ["wave", "example.org"]]
shortcodes, domains = pairs.empty? ? [[], []] : pairs.transpose
ByKeys.call(db, shortcodes:, domains:)
```

Don't use separate `ANY` predicates: that would combine keys that never appeared together. Build both arrays from the same list; PostgreSQL pads a shorter `unnest` input with `NULL`.

## Optional parts and shared SQL

SQL is never built per call. A query declares its optional parts; each combination you use is its own statement.

```ruby
fragment :live, "t.visible AND t.deleted_at IS NULL"

Topics = many <<~SQL
  SELECT t.id, t.title FROM topics t
  WHERE {live}
    /*in_category*/
  ORDER BY t.id DESC LIMIT :limit
SQL
Topics.optional :in_category, "AND t.category_id = :category_id"
```

```ruby
Forum::Topics.call(db, limit: 30)
Forum::Topics.variant(:in_category).call(db, limit: 30, category_id: 2)
```

`variant` returns a statement, so `.with(:tags)` works on it too. Optional parts must not change the columns.

If a clause needs a join as well as a filter, switch both markers with one part:

```ruby
# In a query with /*join_author*/ after FROM and /*filter_author*/ in WHERE:
Topics.optional :by_author,
  join_author: "JOIN users u ON u.id = t.user_id",
  filter_author: "AND u.username = :author"

ByAuthor = Topics.variant(:by_author)
```

Replacement SQL can use the module's `{fragments}`. Two parts can target the same marker as alternatives, but cannot be enabled together.

Choose parts per request. `Qsql.boot!` compiles the base, individual parts and variants already named; other combinations compile on first use. Each is prepared on a connection only when that connection runs it:

```ruby
parts, binds = [], { limit: 30 }
(parts << :in_category; binds[:category_id] = category_id) if category_id
(parts << :by_author; binds[:author] = username) if username
Forum::Topics.variant(*parts).call(db, **binds)   # a variant takes only the binds its SQL uses
```

Missing or unknown binds name the statement, selected parts, and expected binds. Missing row readers list the selected columns and point back to the SQL definition.

`qsql check` checks every compatible combination if they fit within `--max-variants` (4096 per query by default). Above that cap it checks the known variants and reports incomplete coverage. Use `--strict` in CI.

## Check

```
$ qsql check app/queries
ok   Forum::UserById  (id int4) -> {id int4, username text, name text?, trust_level int4, created_at timestamp} or nil
warn Forum::TopicIdsByAuthor  (user_id int4) -> [id int4]
     app/queries/forum.rb:12: seq scan on topics (~10000 rows)
ok   Forum::RenameUser  (name text, id int4) -> rows affected
ok   Forum::Topics  (limit int8) -> [{id int4, title text}]
ok   Forum::Topics[in_category]  (category_id int4, limit int8) -> [{id int4, title text}]
fail Forum::Typo
     app/queries/forum.rb:30: column t.titel does not exist. Perhaps you meant to reference the column "t.title".
       t.titel
6 statements: 4 ok, 1 warn, 1 fail
```

`check` parses and describes declarations in the requested files without running them or needing bind values. It plans queries where PostgreSQL supports `EXPLAIN`; utility statements such as `SHOW work_mem` are marked as described but not planned. It also checks association declarations and dependencies. Include a dependency’s file in the inputs to check its other queries and variants. Query files are Ruby code: both `check` and `show` **load and run those files**. Use trusted code and a database role appropriate for the schema; this is not a sandbox. A passing check does not prove a tenant filter is correct. Test both permitted and excluded rows.

- For CI, use `qsql check --strict --json app/queries` (Rails: `QSQL_CHECK_STRICT=1 bin/rake qsql:check:json`). Finding no queries or exceeding the variant cap normally produces a warning (`coverage: "empty"` or `"incomplete"` in JSON). Strict mode makes either a failure with exit status 1. Increase `--max-variants N` or `QSQL_MAX_VARIANTS` to check more combinations. A sequential scan remains a performance warning.
- The database comes from `--database`, `DATABASE_URL` or the `PG*` variables.
- `qsql check --json app/queries` prints the same facts as JSON: SQL, binds, columns, types, nullability, source location, SQLSTATE.
- `qsql show 'Forum::LatestTopics[in_category]' app/queries` shows that exact variant, independent of the check cap. `qsql show Forum::TopicList app/queries` shows the parent and each child, including their SQL, result shapes, association keys, array bind, forwarded binds and any plucked column.
- `qsql show TopicQueries::WithPosts app/queries` prints the hydration's declared model, explicit column aliases and association mappings, followed by the wrapped SQL. Use a string model name so `qsql show` and `qsql check` can load the declaration without `require "qsql/rails"`, app boot, or model loading.

A `?` after a type means the value can be `nil`. A column is only shown as not null when it is a `NOT NULL` table column that no outer join can null. Override it with an alias: `AS "name?"` or `AS "name!"`.

## Writes and transactions

Writes are queries like any other. To read back what changed, use `RETURNING` with `value`, `one` or `many`. A `many` query can return typed rows from a bulk `INSERT … SELECT FROM unnest(:keys::bigint[], :values::text[]) … RETURNING` (supply equally sized arrays), including server-generated IDs. Use plain SQL for atomic counters (`SET count = count + :delta`), `ON CONFLICT`, and row locks. Do not zip `RETURNING` rows back to inputs by position; return a correlation key. Batch only independent writes in a pipeline, and move dependent writes to the next stage on the same transaction.

```ruby
MarkRead = value <<~SQL
  INSERT INTO topic_users (topic_id, user_id, last_read_post_number)
  VALUES (:topic_id, :viewer, :post_number)
  ON CONFLICT (topic_id, user_id) DO UPDATE
    SET last_read_post_number = GREATEST(topic_users.last_read_post_number, EXCLUDED.last_read_post_number)
  RETURNING last_read_post_number
SQL
```

Use a data-modifying CTE when the next write needs the first write's results. In this example, rows locked by another worker are skipped; `Logged` returns the actual updated attempts as typed rows:

```ruby
Logged = many <<~SQL
  WITH input AS (
    SELECT * FROM unnest(:ids::bigint[], :deltas::integer[]) AS batch(id, delta)
  ), locked AS (
    SELECT j.id, input.delta FROM jobs j JOIN input USING (id)
    ORDER BY j.id FOR UPDATE OF j SKIP LOCKED
  ), changed AS (
    UPDATE jobs j SET attempts = j.attempts + locked.delta
    FROM locked WHERE j.id = locked.id RETURNING j.id, j.attempts
  ), logged AS (
    INSERT INTO job_audit (job_id, attempts)
    SELECT id, attempts FROM changed RETURNING job_id, attempts
  )
  SELECT job_id, attempts FROM logged
SQL
```

Build the arrays from the same pairs and make the input keys unique: PostgreSQL pads shorter arrays with NULL, and an `UPDATE ... FROM` can choose an arbitrary match if the input repeats a key. Inside data-modifying CTEs, use `RETURNING` to pass changed rows between steps; do not reread the base table expecting to see a sibling CTE's changes.

Use `ON CONFLICT` for unique-key upserts. For more general conditional DML, `MERGE` works with `exec` on PostgreSQL 15+, or with `one`/`many` and `RETURNING` on PostgreSQL 17+. `MERGE` has different concurrency guarantees from `INSERT ... ON CONFLICT`; choose based on the semantics you need, not just syntax.

```ruby
db.transaction do
  Forum::MarkRead.call(db, topic_id: 1, viewer: 9, post_number: 4)   # => 4
  Forum::RenameUser.call(db, id: 9, name: "Sam")                     # => 1
end
```

`db.transaction` returns the block value only after PostgreSQL acknowledges the commit. An exception, `throw`, `break` or `return` rolls back. Rescue database errors outside the block: swallowing one can leave the transaction aborted, in which case PostgreSQL rolls it back and qsql raises `Qsql::TransactionRolledBack`. Calls to `db.transaction` cannot be nested.

On a Rails-managed handle, `db.transaction` is rejected: a raw transaction would let an intervening model save commit it early. Use the Rails source to get a qsql handle and Rails transaction together:

```ruby
Qsql.source.transaction(connection_owner: ApplicationRecord) do |db, transaction|
  id = ListQueries::Insert.call(db, title: "Favorites")
  transaction.after_commit { RefreshListsJob.perform_later(id) }
  id
end
```

The source defaults to `ActiveRecord::Base`. It joins the selected owner's existing transaction, or opens one if needed. `requires_new: true` requests Rails' nested transaction semantics (normally a savepoint); `isolation:` is forwarded to Rails. The second argument is Rails' own transaction object, not a qsql callback registry. In a normal joinable transaction, callbacks from a released savepoint follow the outer transaction; rolling back a savepoint runs its rollback callbacks and discards its commit callbacks. Rails controls callback timing, including in non-joinable test transactions. Rescue database errors **outside** the transaction or savepoint that failed. If a rescued error leaves PostgreSQL’s transaction aborted, a Rails transaction that used the qsql lease raises `Qsql::TransactionRolledBack` instead of acknowledging the write or running `after_commit`. qsql does not replay the block. Do not keep the `db` after the block.

An existing `ApplicationRecord.transaction` with `Qsql.source.with(connection_owner: ApplicationRecord)` is also valid. A qsql write participates in the transaction but does not run model validation, model callbacks (including model `after_commit`), or associations' `dependent: :destroy` behavior. Keep those model operations in Rails if you need them. Do not move an in-transaction effect to `after_commit` if its original timing is required.

For a hybrid path, hand a **complete** qsql row back to Active Record when the write still needs model behavior:

```ruby
# MarkerQueries::Owned selects every Marker column from one owned row.
Qsql.source.transaction(connection_owner: Marker) do |db, _transaction|
  if (row = MarkerQueries::Owned.call(db, id: marker_id, user_id: current_user.id))
    marker = Qsql::Rails.instantiate(Marker, row)
    marker.update!(last_read_id: new_id)
  end
end
```

`Qsql::Rails.instantiate(Model, row, columns: { id: :marker_id })` maps model column names to explicit row aliases when needed. Other columns map by name; extra query columns are ignored. Pass a `one`/`many` row from the model's database and role, with each model column (including every key, the lock version and the STI column when present) at its original PostgreSQL type. Missing columns, incompatible PostgreSQL types and NULL required fields raise `ArgumentError` before instantiation. The helper checks the shape, not row provenance or authorization.

Hydration supports the common scalar types (including bigint, timestamps, UUIDs and database or integer-backed Rails enums) and boolean, integer and text arrays. Keep the normal Rails finder for unsupported types such as JSON/JSONB: a qsql-decoded JSON `null` may already be indistinguishable from SQL `NULL`. The helper runs Active Record's normal persisted-record instantiation, including STI and find/initialize callbacks. Only the later `update!` or `destroy!` runs the model's write lifecycle. Hydrating an `INSERT … RETURNING` result does not retroactively run create callbacks.

### Hydrate query results with loaded associations

Keep a typed row query or load plan and give it an additional Rails result shape:

```ruby
module TopicQueries
  extend Qsql::Queries

  Posts = many("SELECT posts.* FROM posts WHERE topic_id = ANY(:topic_ids) ORDER BY id")
  Topics = many("SELECT topics.* FROM topics WHERE id = ANY(:ids) ORDER BY id")
    .has_many(:posts, Posts, foreign_key: :topic_id)
  WithPosts = Qsql::Rails.hydrate(Topics.with(:posts), "Topic")
end

topics = Qsql.with { |db| TopicQueries::WithPosts.call(db, ids: [1, 2]) }
topics.first.posts # Already loaded; no lazy read.
```

`hydrate` accepts an unkeyed `one` or `many` query, variant, or its `.with(...)` plan. It checks model columns and PostgreSQL types as `Qsql::Rails.instantiate` does and builds the Rails attribute hash straight from typed columns. `columns: { id: :topic_id }` aliases parent columns. Map an association under a different name with `associations: { selected_posts: :posts }`, or give it aliases with `{ selected_posts: { as: :posts, columns: { id: :post_id } } }`.

Targets must be direct, non-polymorphic associations on the same Rails pool; the child query must select the complete model and join on the association's keys. SQL controls which records are loaded and in what order; Rails does not reapply scopes, populate inverse associations, or infer additional loads. An absent child is loaded as `nil` or `[]`; multiple rows for a singular association raise. Model callbacks still run and may issue their own SQL.

The Railtie warms metadata for declared models and already-loaded STI subclasses at boot and reload on the current Rails role and shard. Pass model names as strings so `qsql:check` can inspect the SQL without loading model classes. For other roles or shards, call `TopicQueries::WithPosts.prepare!` at startup inside the matching `connected_to` block. With `skip_boot`, use `prepare!(db)` after the schema is available. Calls on an unwarmed pool raise instead of opening a Rails connection for metadata. Run `bundle exec ruby --yjit bench/hydration.rb` to compare the declarative and hand-wired forms.

### Project already-read typed rows into Rails records

Use `Qsql::Rails.project` when you want to instantiate records from a query without changing where the read happens or how its results are keyed:

```ruby
module StatusQueries
  extend Qsql::Queries

  Related = many("SELECT statuses.* FROM statuses WHERE id = ANY(:ids)").index_by(:id)
  RelatedRecord = Qsql::Rails.project(Related, "Status")
end

Qsql.with do |db|
  related = StatusQueries::Related.call(db, ids: [1, 2])
  StatusQueries::RelatedRecord.transform_values!(related)
end
```

`project` accepts an `.index_by` query. `transform_values!` replaces the typed rows in its result in place, preserving the hash and its keys. It rejects non-row values and rows from other queries; variants of the declared query share its row class. Empty results are returned unchanged. The projector uses `hydrate`'s complete-column, PostgreSQL type, and required-value checks, including `columns: { id: :status_id }` for a SELECT alias. It ignores extra selected columns and does not load associations. It resolves the Rails pool once for the batch, without a connection checkout, SQL, or column metadata lookup. Normal Active Record instantiation callbacks can still issue their own SQL.

The Railtie prepares projections at boot and reload, like `hydrate`. `RelatedRecord.prepared?` checks readiness for the model's current Rails pool without checking out a connection. For another role or shard, call `RelatedRecord.prepare!` at startup while that role and shard are active; with `skip_boot`, use `prepare!(db)` after the schema is available. On an unprepared pool the projector does not prepare itself on demand. Pool readiness does not check which database a row was read from. Use a string model name so the SQL checker can load the declaration without loading the model.

Like Ruby's `Hash#transform_values!`, it may leave earlier values converted if a later row or callback raises; discard the result on failure. Records reflect the snapshot of the read connection, not the pool used for projection. Run `bundle exec ruby --yjit bench/row_projection.rb` to compare repeatedly projecting an already-read keyed hash with `row.to_h.stringify_keys`.

## Plans

By default a statement is prepared once per connection, and PostgreSQL may reuse one plan for every call. When the best plan depends on the values, say so, and that query is parsed and planned on every call instead:

```ruby
# A topic has 2 posts or 20,000.
TopicPosts = many <<~SQL
  SELECT p.id, p.raw FROM posts p WHERE p.topic_id = :topic_id ORDER BY p.post_number LIMIT :limit
SQL
TopicPosts.custom_plan
```

Use `Forum::TopicPosts.call(db.unprepared, topic_id: 7, limit: 30)` to choose unnamed execution at a call site. `db.unprepared` shares the connection, transaction, and caches; it does not use or evict named plans. Set `prepare: false` on the pool or `Qsql.connect` to default to unnamed everywhere. In PgBouncer transaction mode, use unnamed execution unless named-statement tracking is configured and supported by your driver.

With protocol Close (libpq 17+), a connection keeps up to 1000 statements prepared, like Rails. Past that, qsql closes the least recently used name before preparing a new one. Change the limit with `Qsql.connect(pg, max_prepared: 200)`; `db.prepared` lists the current names.

## Pipelines

```ruby
user, topic_ids = db.pipeline do |p|
  [p.call(Forum::UserById, id: 7), p.call(Forum::TopicIdsByAuthor, user_id: 7)]
end
user.value.username
topic_ids.value
```

Independent statements execute in one round trip, including first-use named prepares. Run `Qsql.boot!` to move the initial type discovery out of the batch. `db.unprepared.pipeline` uses unnamed statements. Pipelines work inside a transaction and cannot nest. A load plan runs the parent first. One child runs directly; multiple independent children share one pipeline after the parent keys are known.

Batch by dependency, not by loader method. For example, Home can load the page of statuses and the viewer's filters together, then use the resolved status and poll IDs to pipeline mentions, tags and attachments. Once the results supply the account IDs, load accounts in a later stage. A helper can accept the caller's pipeline and return handles; the caller reads `.value` only after the whole stage returns. Don't start a separate pipeline per helper or move reads across a real data dependency.

In two Mastodon experiments, the sequential and pipelined versions used the same SQL and renderer: **20 statements** (5 Active Record auth + 15 qsql data). Warm libpq traces counted **20 → 11 database round trips**: 5 unchanged auth trips, and **15 → 6** data trips (4 pipeline Syncs + 2 standalone reads). These are execution boundaries, not packet counts. Whole-request p50, in milliseconds:

| Measured added DB RTT vs Unix (sweep 1 / 2) | Sequential (1 / 2) | Pipelined (1 / 2) |
| --- | ---: | ---: |
| Unix socket (0 / 0 ms) | 16.32 / 15.94 | 15.42 / 15.11 |
| +0.3125 / +0.3123 ms | 22.80 / 22.85 | 19.47 / 19.54 |
| +1.0141 / +1.0149 ms | 39.24 / 37.59 | 28.86 / 28.80 |

Typical viewer's first 40 home statuses on a synthetic fixture; warmed, in-process Rails with local Redis, 50 warmups total per point and 8 × 10 measured requests per arm per point. TCP used a delay relay calibrated by median `SELECT 1` RTT minus direct Unix (500 samples per route). The Unix-socket round medians overlap; the larger gains are at higher added RTT. These are request timings, not per-statement costs or production predictions.

A failed statement raises `Qsql::PipelineError` naming the query, with the PostgreSQL error as its cause. Later statements the server skipped raise `Qsql::PipelineSkipped` on `.value`. Earlier successful results are readable even if PostgreSQL rolls writes back. An error that surfaces only at commit names the batch, not a particular statement. The batch is not replayed. A batch may briefly exceed `max_prepared`; qsql trims with protocol Close after Sync.

## Instrumentation

```ruby
subscription = Qsql.subscribe do |event|
  warn "#{event.label}: #{event.rows} rows in #{event.duration}s"
end
# Later:
Qsql.unsubscribe(subscription)
```

Statement events include `label`, SQL (no binds), `prepared`, row count, duration in seconds, the raw `connection`, and an `error` summary on failure (exception class name and SQLSTATE when available). Associations and pipelines emit their statements too. A Ruby error while shaping returned rows (for example, a duplicate `index_by` key) still raises to the caller; it does not turn successful SQL into a failed statement event. Without a statement subscriber there is no statement event allocated and no clock read.

To count pipeline batches instead of statements, subscribe separately (also available in Rails):

```ruby
subscription = Qsql.subscribe(:pipeline) do |event|
  metrics.increment("qsql.pipeline.statements", event.statement_count)
  metrics.increment("qsql.pipeline.syncs", event.sync_count)
end
# Later: Qsql.unsubscribe(subscription)
```

A pipeline event includes the raw `connection`. It counts statements sent, including commands PostgreSQL skips after an earlier SQL error, and one acknowledged execution Sync. It excludes unsent calls (including `skip_if_empty`), prepares and cold Describe, post-Sync prepared-cache maintenance, standalone queries, and batches that never get a Sync response. Use it to count warmed pipeline boundaries, not every network exchange. `sql.qsql` still reports individual statements. Without a pipeline subscriber, qsql does not count commands or allocate a pipeline event.

## Benchmarks

On Ruby 4.0.9 with YJIT and PostgreSQL 18, these warm Unix-socket reads were close to
hand-written `pg`. Median microseconds per call, 15 rounds; lower is better.

| Workload | Hand-written `pg` (binary) | qsql tuples | qsql rows |
|---|---:|---:|---:|
| One row by primary key | 8.01 | 8.38 | 8.12 |
| 30 topics and their tags | 282 | 284 | 279 |
| 1,000 posts | 526 | 513 | 564 |

The binary `pg` and qsql tuple cases use matching prepared SQL, decoding and
array materialization. The qsql row case builds named objects and attaches tag
arrays to topics. On 1,000 posts, qsql tuples came in clearly below the hand-written
**text** runner (617 µs); their round range overlapped the matched **binary** baseline.

Pipelining made a bigger difference once the connection had latency. With **0.30 ms
of injected RTT**, two independent prepared reads went from **0.93 to 0.49 ms**
and eight from **3.74 to 0.66 ms** per batch. A single read did not benefit.

[Full results](bench/RESULTS.md) include round spreads, Ruby allocations, YJIT off,
Active Record and Sequel comparisons, boot and first-call costs, production Rails
notifications, and pipelines on Unix sockets and direct TCP. Run the whole suite
with `bundle exec rake bench`; it uses a disposable PostgreSQL instance and saves
raw samples without changing the published report.

## Limits

- PostgreSQL only.
- Every database a process talks to must have the same schema for the queries it runs. Qsql checks the result columns on each connection’s first call. PostgreSQL enums and their arrays compare by schema, type name and ordered labels, not a shard’s numeric OID. Other database-local result types are scoped to a database **and its connection endpoint**. This includes a physical replica or a second pooler address for the same database: cast these results to a common SQL type (for example, `citext_column::text`) rather than relying on equal OIDs. A mismatch raises `Qsql::SchemaMismatch`.
- Deploy schema changes with a restart.
- qsql load plans only use `has_many` declarations; `Qsql::Rails.hydrate` can attach those rows to a direct, non-polymorphic Rails `has_one`, `belongs_to`, or `has_many`.
- A `timestamp` without time zone is read and written as UTC.
- A `Qsql::DB`, like its `PG::Connection`, belongs to one thread at a time.

## Development

```
eval "$(bin/pg start)"   # a throwaway PostgreSQL under tmp/
bundle exec rake test    # seeds qsql_test; the shard tests create and drop temporary databases
bundle exec rake bench   # works in a schema called qsql_bench
bin/pg stop
```

### Releasing

Update `lib/qsql/version.rb` and `CHANGELOG.md` for the release, then commit the changes. From a clean checkout on `main`, run:

```sh
bundle exec rake release
```

This builds the gem in `pkg/`, pushes `main` and the version tag to GitHub, and publishes the gem to RubyGems. Run it in a terminal so you can enter your RubyGems MFA code. To build without publishing or tagging, run `bundle exec rake build`.

MIT license.
