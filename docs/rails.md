# Rails integration

In the Gemfile, use `gem "qsql", require: "qsql/rails"`. Put standalone query declarations in `app/queries/`; call them from a Rails executor scope (request, job, or equivalent).

## Choose a connection source

| Mode | Call | Connection and transaction |
|---|---|---|
| Default (`config.qsql.pools = :rails`) | `Qsql.with` | Active Record's `Base` connection for the block; shares Rails transactions and fixtures |
| Global direct (`config.qsql.pools = :direct`) | `Qsql.with` | Separate qsql-owned pool; no shared Rails transaction or cache |
| Explicit sidecar (`config.qsql.direct_pool_size = n`) | `Qsql.direct_source.with` | Separate, capped pool for opt-in call sites; the default source is unchanged |

All Rails sources respect Rails' `prepared_statements: false` database configuration and `ActiveRecord.disable_prepared_statements`. The default source also yields `db.unprepared` inside Active Record `unprepared_statement` blocks without changing the underlying connection wrapper.

On the default source, the connection goes back to Active Record's pool when the block ends, as it does after Active Record's own queries. A transaction, `with_connection` or `lease_connection` around the block keeps it. Two blocks can therefore get different connections: keep work that depends on the session (temporary tables, advisory locks, `SET`) in one block or transaction, and don't use `db` after its block.

`Qsql.with` follows switches scoped to `ActiveRecord::Base`. If your abstract class owns the switch, use the same owner for the lease:

```ruby
ApplicationRecord.connected_to(role: :reading) do
  Qsql.source.with(connection_owner: ApplicationRecord) do |db|
    UserQueries::ById.call(db, id: 7)
  end
end
```

Global direct and sidecar sources default to Rails' primary abstract class (`primary_abstract_class`, or `ApplicationRecord` by convention), not necessarily `Base`. Direct sources select its current role and shard using the resolved Rails database config, including URL overrides. Supply `connection_owner:` for another abstract class. An unconfigured role doesn't fall back to a writer. A role switch only covers work inside that scope; check later serializer reads separately. Testing two pools against the same database proves routing, not behavior under replica lag.

### Direct leases and writes

Direct pools never borrow a Rails adapter. Global direct uses the configured Rails pool size (`max_connections` or `pool`), which must be finite and positive. A positive `direct_pool_size` enables the sidecar and sets a cap per process, database config, role, and shard. The smaller finite Rails cap wins; a disabled Rails pool (`max_connections: 0`) is rejected at first lease. Both sources inherit `checkout_timeout` and open connections on demand. If both modes are enabled, budget both sets of pools. Avoid borrowing Rails connections from inside a sidecar lease if other threads can hold Rails connections while waiting for the sidecar.

Direct pools quote array `schema_search_path` values per schema, prevent `variables:` from overriding `schema_search_path` (or `schema_order`) or disabling `standard_conforming_strings`, and verify the effective `search_path` after connecting. Configuring `search_path` over a non-session pooler fails closed under statement pooling or PgBouncer on PostgreSQL < 18; behind PgBouncer transaction pooling on PostgreSQL 18+, set `track_extra_parameters = search_path` or configure `search_path` on the role or database. Direct pools enforce `standard_conforming_strings = on` and retire connections on session drift ([sessions and runtime boundaries](operations.md#sessions-and-runtime-boundaries)).

Direct pools permit no classified named writes by default. In either mode, list exact write labels in `config.qsql.allowed_writes`, including canonical variant suffixes such as `TokenQueries::TouchLastUsed[expired]`. Validation runs at boot and reload without a database connection, even with `skip_boot`. Writes also need an active lease for the owner's current shard, a non-replica pool, owner and pool in `ActiveRecord.writing_role`, and Rails' write guards off.

Each **sidecar** lease additionally needs an explicit subset of the configured write labels. Omit it for a read-only lease. A nested lease on the same pool replaces the outer grants for the block; it does not inherit them. Reuse a frozen array of frozen strings to avoid copying on hot write paths:

```ruby
# config/application.rb
config.qsql.direct_pool_size = 2
config.qsql.allowed_writes = ["TokenQueries::TouchLastUsed"]

# Call site (define the constant once)
TOUCH_WRITES = ["TokenQueries::TouchLastUsed".freeze].freeze
Qsql.direct_source.with(connection_owner: ApplicationRecord, allowed_writes: TOUCH_WRITES) do |db|
  TokenQueries::TouchLastUsed.call(db, id: 7)
end
```

qsql classifies the **SQL**, not `one`/`exec`; its checks include data-modifying CTEs, row locks, `SELECT INTO`, `EXECUTE`, and unterminated literals or comments. Write policy runs at `DB#exec` and pipeline enqueue/send, and does not replace PostgreSQL roles and grants ([sessions and runtime boundaries](operations.md#sessions-and-runtime-boundaries)). On Rails-leased connections a pipeline clears the Rails query cache before sending writes, not while collecting them. An empty `skip_if_empty` call sends nothing and doesn't clear the cache.

Both Rails sources translate named PostgreSQL errors, including prepare and pipeline errors, to Active Record exceptions (e.g. `ActiveRecord::RecordNotUnique`). The message starts with the query label and the original PG exception is the `cause`. A statement that [a migration made stale](operations.md#migrations-while-processes-run) inside a transaction raises `ActiveRecord::PreparedStatementCacheExpired`; retry the whole transaction. Unnamed failures (e.g. `COMMIT`) have no query label. Don't log raw causes unredacted.

## Rails-managed transactions

Use the default Rails source to get the transaction and its lease together:

```ruby
Qsql.source.transaction(connection_owner: ApplicationRecord) do |db, transaction|
  id = ListQueries::Insert.call(db, title: "Favorites")
  transaction.after_commit { RefreshListsJob.perform_later(id) }
  id
end
```

The owner defaults to `ActiveRecord::Base`. This joins its existing transaction; `requires_new: true` requests Rails nesting, usually a savepoint. `isolation:` is forwarded and the callback token is Rails' transaction object. An existing `ApplicationRecord.transaction` around `Qsql.source.with(connection_owner: ApplicationRecord)` also works. Rescue **outside** the failed transaction or savepoint. If PostgreSQL is aborted, qsql raises instead of treating the transaction as committed and running commit callbacks. qsql doesn't replay the block.

`db.transaction` is only for standalone and direct qsql leases. Direct sources cannot join Rails transactions. Do not retain a handle beyond its lease. SQL writes do not run model validation, lifecycle callbacks, or `dependent: :destroy`; keep the operation in Rails when you need those semantics.

## Use typed rows as Rails records

Use `Qsql::Rails.instantiate(Model, row, columns: { id: :row_id })` when a single checked read must feed a model operation such as `update!`. Select every model column, including all primary keys, the lock version, and the STI column when present, with original database types. Explicit aliases map model names to row readers; extra query columns are ignored. Missing or incompatible columns, or `NULL` in a required field, raise before instantiation. This checks shape, **not** row provenance or authorization. Supported column types are boolean, date, timestamps, numeric, float, integer, string/text, uuid, PostgreSQL enums, `json`, `jsonb`, `inet`, and arrays of boolean, integer, string/text and `inet`. Keep the normal Rails finder for other types.

### JSON, JSONB and inet columns

These columns hydrate only with Active Record's own attribute type; a custom, serialized, encrypted or normalized attribute on the model or a loaded STI subclass raises at `prepare!` (or `instantiate`). Rails receives raw values as from a finder and parses them itself: JSON as JSON text, and addresses as PostgreSQL's inet text. In-place edits such as `record.payload["k"] = v` or `record.ips << ip` are dirty-tracked and saved, and records never share mutable values with the qsql row. Rails applies `ActiveSupport.parse_json_times` as it would for a finder.

- Rows read both SQL `NULL` and JSON `null` as `nil`. qsql records which nils were JSON `null`, so Rails gets the finder's raw `"null"`. A `NOT NULL` JSON column still rejects SQL `NULL`, such as from an outer join or `NULL::jsonb`.
- JSON `*_before_type_cast` is equivalent compact JSON, not PostgreSQL's text. For inet it is PostgreSQL's text, without non-default `inet[]` bounds and without host bits beyond the prefix: as with Rails' own cast, a decoded inet has none (`192.168.1.5/24` reads as `192.168.1.0/24`).
- JSON numbers and booleans pass through. A non-finite number inside a `json` array or object (such as `[1e400]`) can't become JSON text and raises `ArgumentError`; read such rows with a finder.
- `cidr`, `json[]`, `jsonb[]` and domains are not supported for hydration. IPv4-mapped IPv6 addresses such as `::ffff:1.2.3.4` work in `inet` and `inet[]` even on versions of `pg` that cannot decode them directly.

Each value costs one `JSON.generate` (objects, arrays and strings) or one short address string. Rows decode these columns eagerly and Rails parses its own copy again on first read, so a finder that reads few of them can be cheaper. Other column types use the same code as before.

### Hydrate a query and its associations

```ruby
module TopicQueries
  extend Qsql::Queries

  Posts = many("SELECT posts.* FROM posts WHERE topic_id = ANY(:topic_ids) ORDER BY id")
  Topics = many("SELECT topics.* FROM topics WHERE id = ANY(:ids) ORDER BY id")
    .has_many(:posts, Posts, foreign_key: :topic_id)
  WithPosts = Qsql::Rails.hydrate(Topics.with(:posts), "Topic")
end

# ids have already been scoped to this viewer
Qsql.with { |db| TopicQueries::WithPosts.call(db, ids:) }.first&.posts
```

Select `*` here. Running processes ignore a column that a migration adds, but once a process restarts its model has that column and the row must too. `qsql check` doesn't warn about `*` in hydrated or projected queries.

`hydrate` accepts an unkeyed `one`/`many`, a variant, or its load plan. Match the model's actual association keys and select complete typed child rows. Only direct, non-polymorphic `has_one`, `belongs_to`, and `has_many` associations on the same Rails pool are supported. Before running SQL, `call(db, ...)` checks that a Rails-leased or direct-leased `db` matches the model's current Active Record pool — accepting distinct pool objects with the same `db_config`, role, and shard, and rejecting other roles, shards, databases, or an inactive lease with `Qsql::Error`. Standalone `Qsql::DB` handles carry no pool provenance, so callers passing one are responsible for matching the model's role and shard. SQL controls which records are loaded and their order; Rails doesn't reapply scopes, infer additional loads, or set inverses. A missing child is loaded as `nil` or `[]`; multiple rows for a singular association raise. To rename an edge, use `associations: { selected_posts: :posts }`; for child aliases, use `associations: { selected_posts: { as: :posts, columns: { id: :post_id } } }`.

### Project already-read keyed rows

```ruby
# In StatusQueries, where Related is a complete .index_by query:
RelatedRecord = Qsql::Rails.project(Related, "Status")
# At the original read location:
related = StatusQueries::Related.call(db, ids:)
StatusQueries::RelatedRecord.transform_values!(related)
```

`project` converts the keyed hash in place; keys stay intact, associations don't load, and a row from another query is rejected. The wrapper does not read rows or fetch column metadata. Like `Hash#transform_values!`, it can leave earlier values converted if a later one fails: discard the result on error. `prepared?` checks the model's current pool without a checkout; like `instantiate`, `project` receives already-read rows and checks shape only, not which pool, role, or shard produced them.

Hydration and projection run normal persisted-record instantiation (including STI and find/initialize callbacks); those callbacks can issue SQL. Hydrating a `RETURNING` row does **not** run create callbacks. Use **string model names** so declaration files can be audited without loading models. The Railtie prepares metadata on boot and reload for the current pool. For another role or shard, call the wrapper's `prepare!` inside the matching startup scope (with `skip_boot`, use `prepare!(db)` after the schema is available). An unwarmed pool raises rather than preparing in a request.

## Boot and query discovery

Boot and the checker discover standalone query files from `config.qsql.query_globs` (default `["app/queries/**/*.rb"]`). Use Zeitwerk naming in reloadable paths; query files should depend only on qsql and load without the app. For queries declared inline inside models or services, set `config.qsql.scan_globs` (e.g. `["app/models/**/*.rb"]`) so `rake qsql:check` and `rake qsql:check:json` also audit them with the parse-only scanner without loading those files at boot, reload, or check time. Files must not match both `query_globs` and `scan_globs`. `config.qsql.skip_boot = true` or `QSQL_SKIP_BOOT=1` skips connection-dependent boot work for tasks such as asset precompilation. Boot still validates declared direct write grants.

If existing serializer code uses Active Record's `instantiate` on JSON or partial attributes, `config.qsql.preload_model_metadata = ["Account", "Doorkeeper::Application"]` preloads schema and primary keys at boot/reload using temporary leases from those models' current pools. Use concrete model names. This does not load rows, check or convert attributes, or switch roles and shards. `skip_boot` suppresses it; `qsql:check` does not load models.

[Checking without app boot and Rails SQL notifications](operations.md) · [Standalone/direct transaction patterns](queries.md#writes-and-transactions)
