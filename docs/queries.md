# Query patterns

[Quick start and result shapes](../README.md#quick-start) · [Rails](rails.md) · [Checking and operations](operations.md)

## Connections and bind errors

```ruby
Qsql.source = Qsql::Pool.new(size: 8, checkout_timeout: 2) do
  PG.connect(dbname: "forum")
end
Qsql.boot! # optional: compile through the configured source
Qsql.with { |db| Forum::UserById.call(db, id: 7) }
```

Keep the handle inside the lease. Nested standalone leases on the same thread or fiber share a connection. Exhaustion raises `Qsql::Pool::CheckoutTimeout`. Broken connections and pooled connections with drifted session state are retired, not replayed ([sessions and runtime boundaries](operations.md#sessions-and-runtime-boundaries)). `pool.disconnect!` closes idle connections immediately and checked-out connections on return. Fork outside connection setup; children open their own sessions.

Pass only the keywords that the selected statement uses. Integer validation follows PostgreSQL's `pg` encoder (`int2`, `int4`, `int8`, `oid`, `oid[]`, and any other integer-encoded type): non-integer values and strings like `"12abc"` raise `ArgumentError` (with `Qsql::InvalidBind` as cause), naming the bind, query, and definition without echoing the supplied value. Missing and unknown keywords get query-aware errors outside production by default. For that extra context in production, set `Qsql.diagnostics = true`, `QSQL_DIAGNOSTICS=1`, or Rails `config.qsql.diagnostics` **before compiling**. With diagnostics off, Ruby reports its normal keyword errors.

For `timestamp without time zone`, qsql converts `Time` and `DateTime` binds to UTC without changing the caller's value. Both `timestamp` and `timestamptz` binds truncate sub-microseconds (`floor(6)`) before encoding—matching Active Record, MiniSql, and PostgreSQL's binary format so nanosecond values such as `Time.now` or Active Support's `end_of_day` (`.999999999`) don't round up. Prefer an exclusive upper bound (`created_at < :next_day`) when querying whole days.

For `json` and `jsonb` binds, pass a `Hash` or `Array` (or `nil`); binding a Ruby `String` such as `'{"a":1}'` stores a JSON string because `pg`'s JSON encoder serializes strings. Named binds follow PostgreSQL lexical rules: `arr[:hi]` is parsed as a bind subscript (`arr[$1]`), so for an array slice with an omitted lower bound and a column upper bound write `arr[:"hi"]` or `arr[1:hi]`. Declared SQL must be valid UTF-8 (or ASCII-only in an ASCII-compatible encoding) with no NUL bytes, and compilation fails closed if PostgreSQL describes a different parameter count than qsql's binds.

## Batch by key

```ruby
PostsByTopic = many(<<~SQL).group_by(:topic_id).skip_if_empty(:ids)
  SELECT topic_id, id FROM posts WHERE topic_id = ANY(:ids) ORDER BY id
SQL
```

Call once per page, not once per topic. `index_by` is for unique keys; `group_by` keeps all rows for each key in result order. Missing keys are absent: use `grouped.fetch(topic_id, [])`. Skip an empty array only when it returns no rows and has no required side effects. `<> ALL(:ids)` with an empty array means “exclude nothing”; do not skip it. `nil` still reaches PostgreSQL.

For named association plans, keep the parent unkeyed. Here is the association declaration from the [forum example](https://github.com/SamSaffron/qsql/blob/main/examples/forum.rb):

```ruby
TagNames = many <<~SQL
  SELECT tt.topic_id, tags.name
  FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id
  WHERE tt.topic_id = ANY(:topic_ids)
  ORDER BY tt.topic_id, tt.tag_id
SQL
LatestTopics.has_many :tags, TagNames, foreign_key: :topic_id, pluck: :name
TopicList = LatestTopics.with(:tags)
```

`TopicList.call(db, viewer: 1, limit: 30)` runs the parent then one read for all tags. Calling `.tags` without the load plan raises `Qsql::NotLoaded`, not a lazy query. The parent key defaults to `:id`; without `pluck:` the children are typed rows. The child must be a read-only `many` (locking reads are rejected), and extra binds come from matching parent keywords. Declare `bind:` if more than one array bind could carry the parent keys. Multiple independent children run in one pipeline after the parent keys are known.

### Paired nullable keys

Separate `ANY` predicates would match combinations you never requested. Use equally sized typed arrays zipped by `unnest`:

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

`IS NOT DISTINCT FROM` matches two null domains; `EXISTS` doesn't duplicate a row when an input pair repeats. PostgreSQL pads a shorter array with `NULL`, so derive both arrays from the same list.

## Optional parts and shared SQL

```ruby
fragment :live, "t.visible AND t.deleted_at IS NULL"
Topics = many <<~SQL
  SELECT t.id, t.title FROM topics t
  /*author_join*/
  WHERE {live} /*author_filter*/
  ORDER BY t.id DESC LIMIT :limit
SQL
Topics.optional :by_author,
  author_join: "JOIN users u ON u.id = t.user_id",
  author_filter: "AND u.username = :author"
ByAuthor = Topics.variant(:by_author)
```

Declare every replacement up front, including multi-marker changes; an optional part replaces every occurrence of its `/*marker*/` in the template. Two parts that target the same marker are alternatives; selecting both raises. Reusing a fragment or part name also raises, with both declaration sites. Variants share the same selected columns and types. `ByAuthor.call(db, limit: 30, author: "sam")` uses only the binds in its SQL; the base query takes just `limit:`. `Qsql.boot!` compiles the base, individual parts, and variants already selected by declarations. Other combinations compile on first use. [Inspect an exact variant or check all combinations](operations.md#check-and-show).

Declaration names accept a `Symbol` or plain ASCII `String` matching the relevant identifier rule: `/\A[a-z_][a-z0-9_]*\z/` for `index_by`, `group_by`, and `has_many` (`name`, `key:`, `foreign_key:`, `pluck:`); `/\A[a-z_]\w*\z/` for `skip_if_empty` and `has_many` `bind:`; and `/\A\w+\z/` for `fragment`, `optional`, `custom_plan` part names, and marker names. Runtime selectors (`variant(...)` and `.with(...)`) require declared `Symbol` names and keep bounded lookup caches.

### Reuse a named read as a subquery

Use `fragment` for a local snippet. Use `subquery` for a complete read that should also work on its own. For example, a feed may show only categories visible to **both** the owner and the viewer. Import the same rule twice rather than copying the SQL or fetching category IDs into Ruby:

```ruby
module Access
  extend ::Qsql::Queries

  Categories = column <<~SQL
    SELECT c.id FROM categories c
    WHERE NOT c.restricted OR EXISTS (
      SELECT 1 FROM category_visibilities cv
      WHERE cv.category_id = c.id AND cv.user_id = :viewer
    )
  SQL
end

module Feed
  extend ::Qsql::Queries

  subquery :as_owner, ::Access::Categories, binds: { viewer: :owner }
  subquery :as_viewer, ::Access::Categories
  Topics = column <<~SQL
    SELECT t.id FROM topics t
    WHERE t.visible AND t.deleted_at IS NULL
      AND t.category_id IN {as_owner}
      AND t.category_id IN {as_viewer}
      /*selected*/
  SQL
  Topics.optional :selected, "AND t.id = ANY(:ids)"
end

module ReadState
  extend ::Qsql::Queries

  subquery :visible, ::Feed::Topics.variant(:selected)
  Mark = column <<~SQL
    UPDATE topic_users tu SET last_read_post_number = :position
    WHERE tu.user_id = :owner AND tu.topic_id IN {visible}
    RETURNING tu.topic_id
  SQL
end
```

`Feed::Topics.call(db, owner: 1, viewer: 2)` and `ReadState::Mark.call(db, owner: 1, viewer: 2, ids: [1, 5], position: 3)` each execute **one** statement. Compile at boot to move the separate schema checks off the request path. The update is still a write, even though it returns a column. Check that the caller can perform the action as well as see the rows.

- Declare the source first, including its optional parts. Importing seals its definition. Use a named, standalone, non-locking read without a trailing semicolon. A variant fixes that selection at declaration time. A parent's optional parts can't replace markers inside it. Imports can themselves appear in optional parts; **keep mandatory permissions in the base SQL**.
- qsql wraps each import in parentheses, so even a `UNION` stays one operand of an outer `INTERSECT`. Use `IN {ids}`, `EXISTS {visible}`, `JOIN {rows} AS r ON …` or `WITH rows AS {rows}`. An extra pair of parentheses is fine. Only the SQL is inlined, not Ruby result shaping, associations, `.skip_if_empty`, or the source's plan choice. `one`/`value` do not imply `LIMIT 1`. Imports are limited to 32 levels and 1 MiB of expanded SQL.
- **An import is not a security boundary.** A consumer's `WITH category_visibilities AS (...)` can silently change what `FROM category_visibilities` reads, even when the bind and column types still check. `qsql check` warns for simple matches between a CTE name and an unqualified `FROM`/`JOIN`/`TABLE` name in an import. This is a heuristic, not SQL scope resolution; it can miss quoted identifiers or flag unrelated nested scopes. Schema-qualify permission tables where the schema is fixed (e.g. `FROM public.category_visibilities`), or reserve distinct CTE names in a multi-schema app. Compare standalone and composed results for denied as well as allowed callers. Write classification doesn't inspect the effects of functions.
- Matching bind names share one keyword and position. Use `binds: { source: :destination }` to rename, not supply values. Two distinct inputs of one import cannot collapse into one. The PostgreSQL type of each imported bind must match the standalone type. Outer SQL is numbered once, after expansion. `subquery` and `fragment` share names within the importing module.
- `qsql show --sql-only --json ReadState::Mark PATH` includes the expanded SQL and direct imports (statement, definition location and bind mapping). `qsql callers 'Feed::Topics[selected]' PATH` identifies the import. `qsql check` also checks imported statements, but include their source files to check **all** variants. See [parse-only imports](operations.md#scan-without-loading-application-code). Reload the source and consumers together after edits.

### Build a call across helpers

Use `.variant(...).call(db, ...)` when you already know the selection. If several branches or helpers choose parts, start from the **base query** and pass them one invocation. Using [the forum definitions](https://github.com/SamSaffron/qsql/blob/main/examples/forum.rb):

```ruby
def latest(db, viewer:, category_id: nil, author_id: nil)
  q = Forum::LatestTopics.build(viewer:, limit: 30)
  q.use(:in_category, category_id:) if category_id
  q.use(:by_author, author_id:) if author_id
  q.call(db)
end
```

With both filters this calls `Forum::LatestTopics.variant(:by_author, :in_category)` with all four keywords. With neither, it calls the base query. Keep required visibility checks in the base SQL. No SQL text or connection is passed to the builder.

- `.build` takes only base binds. `.use` takes a declared symbol and only binds from that part's SQL; it returns the same invocation. An invalid addition leaves the previous selection intact. Keep bind tokens whole across markers.
- Repeating a part is fine. Two helpers supplying `since:` must pass the **same object** (`equal?`), not two equal strings or times. Compute it once, or let just one helper supply it. Missing binds are checked when you resolve or call.
- The first successful resolution seals the selection. Further `.use` raises. Calling again executes again. The keyword hash is frozen, **not** the values it references. Build a fresh invocation per use; don't share one across requests, threads or reloads.

For a pipeline or association plan, resolve without database I/O and pass the statement and keywords separately:

```ruby
q = Forum::LatestTopics.build(viewer: 7, limit: 30).use(:by_author, author_id: 6)
statement, binds = q.resolve
handle = db.pipeline { |p| p.call(statement, **binds) }
rows = handle.value
# Or, instead of the pipeline, load the tags too:
# rows = statement.with(:tags).call(db, **binds)
```

The pipeline still snapshots values at enqueue. Write permissions still apply to the exact selected variant.

## Writes and transactions

Use `exec` for affected-row counts and `one`, `value`, or `many` with `RETURNING` for typed results. For bulk writes, return a correlation key; don't match returned rows to inputs by position. Use `ON CONFLICT` for unique-key upserts. `MERGE` is an option for more general conditional DML on PostgreSQL 15+ (`RETURNING` needs 17+); it has different concurrency semantics.

When a write needs another write's output, pass it through `RETURNING`, not by rereading the target of a sibling CTE. For example, this query claims jobs without waiting on rows already locked by another worker:

```ruby
LogAttempts = many <<~SQL
  WITH input AS (
    SELECT * FROM unnest(:ids::bigint[], :deltas::integer[]) AS batch(id, delta)
  ), locked AS (
    SELECT j.id, input.delta FROM jobs j JOIN input USING (id)
    ORDER BY j.id FOR UPDATE OF j SKIP LOCKED
  ), changed AS (
    UPDATE jobs j SET attempts = j.attempts + locked.delta
    FROM locked WHERE j.id = locked.id RETURNING j.id, j.attempts
  )
  INSERT INTO job_audit (job_id, attempts)
  SELECT id, attempts FROM changed RETURNING job_id, attempts
SQL
```

Feed `unnest` equally sized arrays and unique input keys. With duplicate matches, `UPDATE ... FROM` may use an arbitrary one. Batch only independent writes; do not change the order of dependencies or errors just to save a round trip.

Use `db.transaction { ... }` on standalone and direct leases. It doesn't nest and returns the block value only after an acknowledged commit. An exception, `throw`, `break`, or `return` rolls back. Rescue database errors **outside** the failed scope; a swallowed error can leave PostgreSQL aborted and qsql will raise `Qsql::TransactionRolledBack` instead of reporting a commit. For a Rails-managed lease, [use the Rails source transaction](rails.md#rails-managed-transactions).

## Pipelines

[Working example](../README.md#pipelines). Queue statements sharing one dependency stage, then read the handles. Don't read `.value` inside the block or start a pipeline per helper. A helper can accept the caller's pipeline and return handles. Pipelines can run inside a transaction but cannot nest. Load plans run separately from `p.call` because their children need the parent result first. Binds are encoded to frozen wire values at enqueue, so mutating caller objects afterwards cannot change what is sent. Write policies are checked at enqueue and rechecked at send ([sessions and runtime boundaries](operations.md#sessions-and-runtime-boundaries)).

A standalone statement failure raises `Qsql::PipelineError` with the query label and PG cause. Skipped handles raise `Qsql::PipelineSkipped`. Earlier results can be readable **even if the writes roll back**. An error first detected at commit names the batch. Rails translates named PostgreSQL errors into Active Record exceptions. A failed batch isn't replayed, with one exception: outside a transaction, qsql sends it again if [a migration made a prepared statement stale](operations.md#migrations-while-processes-run) and no write had run.

## Plans and schemas

Prepared statements are the default. Under PostgreSQL's default `plan_cache_mode = auto`, a named prepared statement runs five custom plans on a connection and then switches to a cached generic plan if its estimated cost looks cheaper. When data skew or bind ranges cause huge plan variance—e.g. a category or tenant holding half the table, `LIMIT` swinging from 1 to 10,000, `ANY(:ids)` ranging from 1 to thousands of elements, or `LIKE :pattern` alternating between prefix and substring matches—that generic plan can be far slower than planning with the real values.

Leave a query or call unprepared so PostgreSQL runs it on the unnamed extended-protocol path (`exec_params` / `send_query_params`), building a fresh custom plan from the actual bind values on every execution while keeping out-of-band binds, binary decoding, and `pg_stat_statements` normalization:

- **Whole query:** `TopicPosts.custom_plan` or `TopicPosts = many(<<~SQL).custom_plan` forces the query and all its variants onto unnamed execution.
- **Specific optional parts:** `LatestTopics.custom_plan(:in_category, :search)` taints any variant that includes `:in_category` **or** `:search` (whether selected via `.variant(...)` or `.build`/`.use`), while keeping the base query and other variants prepared.
- **Call site / pipeline:** `Query.call(db.unprepared, ...)` shares the connection, transaction, and caches without using or evicting named plans. Inside a mixed `db.pipeline`, use `p.unprepared.call(Query, ...)` to run individual entries unprepared alongside prepared calls in the same batch.
- **Boot-time override / connection default:** calling `.custom_plan` on named query constants before `Qsql.boot!` works as a config-driven kill switch. Set `prepare: false` on the connection or pool (Rails: `config.qsql.prepare = false`) to default an entire database or site to unnamed execution. To keep parse trees cached while always custom-planning across a role, configure `ALTER ROLE ... SET plan_cache_mode = force_custom_plan` in PostgreSQL rather than mutating session state in pooled leases.

`qsql check` and `qsql show` report `plan=custom` for custom-planned statements and skip generic-plan sequential scan warnings on them. Because `subquery` embeds SQL only, a source query's `custom_plan` declaration does not propagate to consumers—declare `custom_plan` on the consumer if its plan depends on the values.

With libpq 17+ protocol Close support, `max_prepared` (default 1,000) caps the connection's prepared statements by closing the least recently used names. A pipeline can briefly exceed the cap until Sync. Use `db.reset_session!` instead of declaring reset SQL ([sessions and runtime boundaries](operations.md#sessions-and-runtime-boundaries) · [PgBouncer](operations.md#behind-pgbouncer)).

Every endpoint must return the compiled columns; extra columns are ignored, and some type changes are compatible ([migrations while processes run](operations.md#migrations-while-processes-run)). Enums and enum arrays compare by schema, type name, and ordered labels, not by numeric OID. Other database-local result types need an explicit cast to a common type across endpoints (including replicas). Restart after DDL that drops, renames or retypes result columns. A timestamp without time zone is treated as UTC; a `Qsql::DB` is for one thread at a time.
