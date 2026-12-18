# Proposal: SQL beside its caller, composable calls for qsql

**Status: revised after independent Fable High and Neon XHigh reviews.** The [invocation API](../queries.md#build-a-call-across-helpers) and [CLI scanner](../operations.md#scan-without-loading-application-code) are implemented on this branch. The Rails `local_files` integration and application migrations remain proposals. Goal: move Discourse from MiniSql to qsql one query at a time, without giving up SQL visibility, audit coverage, typed binds or explicit connections.

**Recommendation:** build the invocation API first. In parallel, prove that tools can inspect ordinary qsql constants **directly above the method that uses them**, without requiring the model. Keep declarations in Ruby, not in a second runtime registry. Neither change depends on the other.

**Follow-up: [Can the SQL stay inside the method?](inline-file-opt-in.md)** Fable and Neon both rejected a bare `Qsql.inline!(__FILE__)` and global string-taking DB methods. A lexical `using` variant survived some real Rails tests but split the reviewers. It is a bounded comparison against B, not a dependency or a shipping recommendation.

| Problem | Proposed answer | Not in this release |
|---|---|---|
| Several helpers contribute predicates | `Query.build(…)`, `q.use(:part, …)`, `q.call(db)` over existing variants | Runtime SQL strings or a relation DSL |
| A one-use query is far from its caller | Nested query module in the caller's file; parse-only `--scan` tooling | Literal lookup inside a method, hidden leases or new SQL syntax |
| Plugins mutate arbitrary statements | Keep these sites on MiniSql for now | `.append`, `.filter`, shared filter mixins or automated rewrites |

The acceptance test: can an engineer see the SQL and its caller together, enable a predicate without managing two parallel collections, and inspect the exact variant with `qsql show --sql-only` **before running the method**?

## What the migration should feel like

Today, in `../discourse/lib/statistics.rb:297`:

```ruby
def self.logged_in_visitors_count(since)
  DB.query_single(<<~SQL, since:).first
    SELECT COUNT(DISTINCT user_id)
    FROM user_visits
    WHERE visited_at >= :since
  SQL
end
```

Proposed placement in that **same file**:

```ruby
class Statistics
  module SQL
    extend ::Qsql::Queries

    LoggedInVisitors = value <<~SQL
      SELECT COUNT(DISTINCT user_id)
      FROM user_visits
      WHERE visited_at >= :since
    SQL
  end

  def self.logged_in_visitors_count(since)
    Qsql.with { |db| SQL::LoggedInVisitors.call(db, since:) }
  end
end
```

This Ruby already works when the class is loaded. The missing piece is **discovery without loading application code in the checker**, not another executor. `SQL` is an ordinary nested module, not a special constant name. It keeps `one`, `exec`, etc. off the model and yields the stable label `Statistics::SQL::LoggedInVisitors`. Reuse the module for nearby queries. If the caller already owns `db`, pass it through instead of leasing again.

This costs a few more lines than MiniSql and puts SQL *above*, not *inside*, the method. In exchange, Ruby creates one query object when the file loads. It works in a standalone script, carries the same name in logs and CI, and doesn't compare a heredoc with a stored string on every call.

### How common are the two problems?

A Prism survey of Discourse `2a8599f9be90` (2,525 Ruby files, `app/**/*.rb` and `lib/**/*.rb`, including jobs and migration helpers):

| Direct receiver `DB` or `::DB` | Calls | Literal SQL argument |
|---|---:|---:|
| `query` | 86 | 28 |
| `query_single` | 87 | 43 |
| `query_hash` | 9 | 1 |
| `exec` | 221 | 131 |
| **Direct executions** | **403** | **203** |
| `build` (separate) | 31 | 15 |

Count `Prism::CallNode`s with the receiver spelling above and the indicated method. A literal is a `StringNode` or an `InterpolatedStringNode` consisting only of literal string parts (including dedented multiline heredocs). Of the other 200 direct calls, 100 had interpolation and 100 another expression such as a variable. This is **not** a count of safe automatic conversions or runtime traffic. No data flow, aliases, chained prepared receivers, plugins, tests or builder executions were counted. A literal can still contain positional binds, DDL or a surprising result shape.

On this checkout three local runs parsing those files and visiting the calls took 0.338–0.340 s and about 1.53 million Ruby object allocations per pass (Ruby 4.0.9, bundled Prism 2.1.0, warm filesystem). This is an inventory, **not** a benchmark of a proposed extractor. It argues for broad scans in CI rather than on every development reload.

### Evidence and source map

Paths in this table start at the qsql checkout. The Discourse revision is pinned above; MiniSql paths use the sibling layout, verified against the installed **1.6.0** release locked in `../discourse/Gemfile.lock:322` and qsql's `Gemfile.lock:67`.

| Source | What motivated the design |
|---|---|
| `../mini_sql/lib/mini_sql/builder.rb:19–145` | Mutable clause lists, `where`/`where2`, grouped predicates, joins, arbitrary literals, merged hashes, `to_sql` and execution. Keep the local conditional Ruby, not arbitrary text or last-write-wins binds. |
| `../mini_sql/lib/mini_sql/postgres/connection.rb:78–219` | `query_single` can flatten multiple columns; `query_hash` gives string-keyed hashes. Result modes are not mechanical aliases. |
| `../discourse/config/initializers/000-mini_sql.rb:4`, `../discourse/lib/mini_sql_multisite_connection.rb:3–113` | `DB` is a multisite-aware Rails adapter with custom `secure_category`, parameter encoding, notifications, transaction hooks and per-connection prepares. Replacing the global is not a migration plan. |
| `../discourse/lib/statistics.rb:274–318`, `../discourse/lib/topic_query.rb:1375` | A scalar, a string-keyed result, a positional lookup and, right next door, a schema-dependent UNION built from AR SQL. Only some belong in the first wave. |
| `../discourse/app/models/concerns/reports/top_uploads.rb:43–82` | A long report with mandatory conditions, an interpolated username and limit, and just one optional filter. |
| `../discourse/lib/score_calculator.rb:19–129`, `../discourse/app/models/topic.rb:2030–2119` | Several queries share conditional Ruby. Dynamic score expressions are a separate problem; the filter helper is reusable. |
| `../discourse/app/models/category_user.rb:124–177`, `../discourse/lib/nested_replies/ancestor_walker.rb:7–38` | One choice changes two scopes, sometimes with different aliases. Bind-free switches also matter. |
| `../discourse/app/models/topic_link.rb:37–132,232–269`, `../discourse/app/models/category_activity_daily_rollup.rb:16–54` | Visibility, missing categories, alias differences and an authenticated join plus predicate. `nil` and `[]` may deliberately mean different things. |
| `../discourse/app/models/user_action.rb:80–136,217–305,439–519` | Shared visibility, list vs individual action, plugin-extensible projection and the stream modifier. Do not mistake support for the modifier for support for the entire query. |
| `../discourse/plugins/discourse-reactions/plugin.rb:385–391`, `../discourse/plugins/discourse-solved/plugin.rb:330–335` | Independent plugins add a join plus restriction and a disjunctive predicate to the same stream. |
| `../discourse/lib/discourse_tagging.rb:324–439`, `../discourse/app/models/topic.rb:1973–2004` | Dynamic projection, `DISTINCT ON`, AR subqueries and `DB.exec(SELECT …) > 0` are counterexamples to blind rewrites. |

## Contracts that must survive

The [README](../../README.md), [query patterns](../queries.md), [operations](../operations.md) and [Rails guide](../rails.md) describe qsql 0.4.0 (`d7dd102a5e1a`). These are constraints, not aspirations for a second engine:

- **Declare SQL; bind values.** Ruby may branch on caller inputs. qsql never inspects bind values to decide structure. No reusing rendered SQL as a template, interpolating identifiers, or silently falling back to MiniSql.
- **Named and inspectable.** Preserve stable statement and variant labels, source locations, exact keyword sets, result modes, one projection per query, diagnostics and schema checks. A named write is still classified from the final SQL, not from the method name.
- **Fast after compilation.** Keep today's generated `.call(db, …)` and pipeline paths untouched. No request-time Ruby parsing, stack inspection, SQL construction on warm calls, or new cache keyed by request data. Cold variant compilation stays possible. Only the separate [method-local experiment](inline-file-opt-in.md) considers one immediate caller lookup, exclusively inside its opt-in refinement.
- **No hidden reads or relationships.** No relation, lazy enumeration, implicit join inference or ORM. Required authorization belongs in the base SQL or a mandatory explicit policy, not in a forgettable `if` branch. SQL validation cannot establish access rights.
- **Auditable scope.** CLI and Rails agree on the selected definitions. `list` and `show --sql-only` work offline. `check --strict` fails on incomplete coverage; `affected` still reports incomplete enumeration. Preserve direct write grants for exact canonical labels, including when boot compilation is skipped.

## A. Compose an invocation, not a statement

Today `LatestTopics` in [`examples/forum.rb`](../../examples/forum.rb) already declares two independent parts. The issue is keeping `parts << :in_category` and `binds[:category_id] = id` synchronized across helpers. No new SQL grammar is necessary for this improvement.

```ruby
q = Forum::LatestTopics.build(viewer: viewer.id, limit: 30)
q.use(:in_category, category_id:) if category_id
q.use(:by_author, author_id:) if author_id
rows = q.call(db)
```

For both branches taken this means exactly:

```ruby
Forum::LatestTopics.variant(:in_category, :by_author).call(
  db, viewer: viewer.id, limit: 30, category_id:, author_id:
)
```

### Invocation contract

- Only a base `Query` has `.build(**base_binds)`. It returns a fresh, mutable invocation, not a `Statement`. It owns no connection and does not mutate the definition. Existing `.variant(...).call(db, …)` remains the low-allocation path.
- `use(:part, **binds)` returns the invocation. Validate before mutation: reject unknown or non-symbol parts, competing replacements, and keys not used by that part. Check base keys against base SQL. Cache name sets from the expanded declaration, never by rescanning SQL per request. Support only whole bind tokens; if a split-token template cannot be understood safely, require the explicit variant path instead. Missing binds can still arrive from another selected part. The final statement's generated keyword signature remains authoritative.
- Repeating a part is idempotent. A repeated key must refer to the **same object** (`equal?`, including `nil`), not merely an equal value. Otherwise raise, naming both sources and the key, not the data. Never overwrite. This lets two independent helpers pass the same `since` object when either, both or neither need it. Compute it once; use distinct bind names for distinct meanings. Values are held by reference, not copied or frozen by the builder.
- `q.call(db)` resolves the invocation and dispatches the existing `statement.call(db, **binds)`. No extra keyword overlay at execution. On first resolution sort and deduplicate names before calling `.variant`, then seal the selection and shallow-freeze the bind hash. This avoids filling the bounded noncanonical lookup cache. Subsequent `.use` raises. Repeated explicit calls execute again with the same selection, useful for batched updates; never retry implicitly. Do not retain invocations across requests, threads or reloads.
- One explicit bridge, `statement, binds = q.resolve`, returns the same sealed pair without database I/O. Then use `p.call(statement, **binds)` in a pipeline or `statement.with(:tags).call(db, **binds)` on a compatible parent. No new pipeline input type, delayed bind encoding, `.with` on invocations or implicit hydration. The pipeline still snapshots values at enqueue and enforces write policy at enqueue and send.

A helper like `ScoreCalculator#filter_topics` can operate on two unrelated queries:

```ruby
def filter_topics(q, opts)
  return q unless opts

  if (age = opts[:min_topic_age])
    q.use(:min_age, bumped_at: age)
  end
  if (length = opts[:max_topic_length])
    q.use(:max_length, max_topic_length: length)
  end
  q
end
```

Both ranking definitions must declare `:min_age` and `:max_length` on the `topics` alias. Where there is no mandatory predicate, use `WHERE TRUE /*min_age*/ /*max_length*/` and `AND …` replacements, not implicit WHERE insertion. Bind the batch limit and hold one explicit lease across the loop. Verify that running with **no filters** is intended before permitting a broad write.

### The combined case: Top Uploads

This is the query portion of `Reports::TopUploads`. Place the nested module **outside** the concern's `class_methods` block. Leave labels, filter UI and row rendering in the existing method. This uses today's `.optional`, not a second SQL template language.

```ruby
module Reports::TopUploads
  module SQL
    extend ::Qsql::Queries

    Largest = many <<~SQL
      SELECT u.id AS user_id, u.username, u.uploaded_avatar_id,
             up.filesize, up.original_filename, up.extension, up.url
      FROM uploads up
      JOIN users u ON u.id = up.user_id
      WHERE up.id > :seeded_id_threshold
        AND up.created_at >= :start_date
        AND up.created_at < :end_date
        AND u.username <> :system_username
        /*extension*/
      ORDER BY up.filesize DESC
      LIMIT :limit
    SQL
    Largest.optional :extension, "AND up.extension = :extension"
  end
end
```

```ruby
# Inside report_top_uploads, after reading extension_filter as today:
q = SQL::Largest.build(
  seeded_id_threshold: Upload::SEEDED_ID_THRESHOLD,
  start_date: report.start_date,
  end_date: report.end_date,
  system_username: Discourse.system_user.username,
  limit: report.limit || 250,
)
if extension_filter
  q.use(:extension, extension: extension_filter.sub(/\A\./, ""))
end
rows = Qsql.with { |db| q.call(db) }
```

`Reports::TopUploads::SQL::Largest` has five parameters; `[extension]` has six. The optional predicate is `$5`, moving the limit to `$6`. The projection is unchanged. This is a **migration candidate**, not proof that a generic prepared plan for `LIMIT :limit` will match the old plan. Compare small/large limits and common/rare extensions on representative data. Use `Largest.custom_plan` only if measurements justify it.

### One choice, several places

`CategoryUser.auto_watch` uses MiniSql's `where2` and `where` together. Keep the mandatory predicates and parenthesize `(should_watch OR should_track)`. Put separate `/*inner_topic*/` and `/*outer_topic*/` markers after them. One existing declaration covers both:

```ruby
AutoWatch.optional :topic,
  inner_topic: "AND tu1.topic_id = :topic_id",
  outer_topic: "AND tu.topic_id = :topic_id"
```

`q.use(:topic, topic_id:)` must change both scopes, with one bound value. The same technique couples a join and predicate or two bind-free deleted-row checks in the recursive ancestor walker. Prefer fewer variants when straightforward SQL suffices: a required `AND (NOT COALESCE(c.read_restricted, false) OR c.id = ANY(:secure_category_ids))` can express the two branches **inside** `CustomBuilder#secure_category` with `[]` for no grants. This is not the entire access policy. Preserve separate checks for missing categories, and callers where `nil` explicitly means the authorized caller bypasses that helper. Never infer a bypass from an empty list.

## B. Discover nearby constants without executing the host file offline

**This is a tooling experiment, not permission to `require` arbitrary models in `qsql check`.** The runtime above uses regular constants and `Qsql.register`. The offline tools need to recognize a small, explicit subset of declarations inside a larger application file.

### Proposed input boundary

```sh
# New --scan is a boolean mode: every positional Ruby path is parse-only.
bundle exec qsql list --scan lib/statistics.rb
bundle exec qsql show --scan --sql-only Statistics::SQL::LoggedInVisitors lib/statistics.rb
bundle exec qsql check --scan --strict lib/statistics.rb app/models/concerns/reports/top_uploads.rb
bundle exec qsql affected --scan --table public.user_visits lib/statistics.rb
# Already parse-only; extend recognition of .build and uncertainty.
bundle exec qsql callers Statistics::SQL::LoggedInVisitors app lib
```

These commands assume converted files. `--scan` never mixes positional load and scan modes, even after shell glob expansion. `check` and `affected` still use PostgreSQL; only Ruby loading is suppressed. Without `--scan`, preserve current trusted-file semantics. For a combined Rails check use two **disjoint** input sets declared in `config/application.rb`:

```ruby
# Discourse pilot. Do not load its unrelated existing app/queries tree.
config.qsql.query_globs = [] # or a dedicated directory of trusted qsql files
config.qsql.local_files = %w[
  lib/statistics.rb
  app/models/concerns/reports/top_uploads.rb
]
```

`local_files` is proposed, opt-in and exact, not a recursive glob. `../discourse/app/queries/notification/feed.rb:3` already depends on `Notification`; passing `app/queries` to the existing loader is not safe here. `../discourse/config/application.rb:126–127` autoloads `lib` but excludes it from normal eager loading. Don't assume `Statistics` is already loaded in production.

### Offline reader

1. Validate real paths, `.rb` inputs, syntax and mode overlap before loading any trusted files or connecting. Reject unreadable, missing, ambiguous or duplicate inputs. Each configured local file must contain a recognized declaration. CI also scans the application roots for direct `extend ::Qsql::Queries` declarations outside either configured set; report uncovered files, not silent success.
2. Accept an unconditional, named nested module with `extend ::Qsql::Queries`, direct constant assignments to the six existing constructors and simple static namespaces (including top-level `module Reports::TopUploads`). The first slice supports only these and literal SQL. Next support `.optional` with literal names and single or multi-marker replacements, and `.custom_plan`. No conditionals, reopenings, helper calls, cross-file patches or arbitrary Ruby inside the declaration module. Reject unsupported forms with locations; keep complex definitions in trusted files. `--scan` always requires literal SQL, independently of `--lint`.
3. Decode Ruby string/heredoc contents with Prism. Do not `eval` slices, execute host code, resolve the parent constant or call `const_missing`. Build audit-only query objects with the qualified name and source span from syntax, using the same SQL validation and variant code. Scope lookup to the input set. Reject duplicate qualified names **before** today's last-definition-wins registry deduplication can hide them. Keep ordinary CLI behavior for legacy-only inputs.
4. `list`, `show`, `check`, `affected` and `qsql:check` must agree on labels, locations, modes, binds and concrete SQL. `callers` reports the named `.build` site; report dynamic selection and matching helper `.use` sites as uncertain, not proof of execution or absence. Static analysis doesn't follow arbitrary Ruby. In CI compare scanned metadata and every variant's SQL bytes to a separately booted test app's actual constants; unsupported or divergent definitions block migration.

### Runtime and reload boundary

- **No production Prism registry.** In Rails, explicitly load only opted-in, main-Zeitwerk-managed owners during normal preparation, via the existing loader before `Qsql.boot!`. This executes the host class body in the app. Opt in only if that is safe; otherwise keep a separate query file. Track query identities by source path through unload/reload, including owners Rails already loaded. Standalone Ruby uses its normal `require` and optional `Qsql.boot!`.
- Reject conflicting live labels while retaining normal replacement of unloaded definitions. On a failed reload, fail preparation rather than serving a partially replaced set. A removed declaration must disappear. Editing an unrelated file must not trigger a full Prism scan in development. Do not promise to reload manually required, non-Zeitwerk files.
- Limit the first `local_files` pilot to Rails-managed leases without direct or sidecar pools; reject unsupported combinations up front. `skip_boot` must not cause qsql to load host models or check out connections. Existing trusted-file write grant validation still runs. Supporting local direct writes later requires proving exact-label validation even on skipped boot, not expanding the grant by prefix. Phase A on ordinary definitions has no such restriction.

If extraction, eager loading or parity is unreliable, **do not ship `local_files`**. Keep load-safe declarations in trusted files immediately beside the service where practical, and ship A independently.

## What the reviews changed

Fable High and Neon XHigh independently challenged the original design. Both supported composing a call. Neither recommended shipping the original in-method registry. The following are decisions, not additional roadmap items.

| Draft idea | Decision and concrete failure mode |
|---|---|
| `Qsql.value("Statistics::LoggedInVisitors", <<~SQL).run(since:)` inside the method, pre-indexed by Prism | **Replace with ordinary constants.** The disk index can advance while an already-required file still runs old Ruby. A perfectly checked declaration can fail on the first request, or a standalone `require` needs a separate indexing step. An explicit label can drift from the owner. No per-call string comparison is needed for constants. |
| `.run` automatically leases `Qsql.source` | **Drop.** A switch on `ApplicationRecord` need not affect `ActiveRecord::Base`. A direct connection cannot see an uncommitted Rails update and could wait on a lock held by its own caller. Use the caller's `db` or explicitly lease the intended owner. |
| Repeated `--inline PATH` beside ordinary positional paths | **Replace with all-path `--scan`.** `--inline lib/*.rb` could scan only the first file and `require` the rest. Test with two files that raise on load. |
| Reject every duplicate assignment | **Narrow the rule.** Two helpers may share the same input object. Reject competing assignments, not a repeat of the same reference. Validate at `.use` and canonicalize before variant lookup. |
| `/*?topic*/ … /*end*/` optional regions | **Cut.** Unrecognized comment delimiters leave their contents live; `/*end*/` is already a valid marker. Omission can merge tokens. Different aliases need distinct sites. Existing multi-marker parts do the job without a new grammar. |
| Additive `Topics.filter`, `Stream.append`, `Qsql::Filters` | **Defer, not v1.** Reactions adds a join and predicate; Solved adds an OR predicate. Distinct predeclared markers admit four combinations, shared replacement markers are alternatives. Plugin mutation adds reload ordering, cross-plugin bind collisions and alias contracts, and does not solve `UserAction.stream`'s dynamic projection. Keep the stream on MiniSql. |

## Migration and proof plan

### What not to convert automatically

| MiniSql idiom | Candidate qsql shape | Check first |
|---|---|---|
| `query`, `query(...).first` | `many`, `one` | Column aliases and types; first row without changing SQL order. |
| `query_single`, `query_single(...).first` | `column`, `value` | **Only** one selected column. `UserAction.private_messages_stats` flattens three; use a row or tuples and explicitly unpack. |
| `query_array`, `query_hash` | `tuples`, `many` with explicit adaptation | String keys are not row readers or symbol-keyed `to_h`. Preserve external data contracts. |
| `exec` | `exec` for affected counts | DML with returned columns needs a result mode. `Topic#message_archived?` uses SELECT row count, not a qsql `exec`. |
| `?`, `IN (:ids)`, interpolated values | Named binds, `= ANY(:ids)`, explicit binds | Verify arrays, `NULL`, empty inputs, casts and wildcard behavior. Never string-substitute identifiers. |
| `to_sql`, changing SELECT lists, optional tables, DDL, session state | Redesign or leave in place | Don't add a raw escape hatch to complete a migration count. |

### Migration is also a protocol change

Discourse's default MiniSql path uses Rails sanitization and sends rendered SQL, unlike its opt-in prepared path. qsql always sends bind values separately using PostgreSQL's inferred parameter types. Compare **results and effects**, not SQL text, between the libraries. In particular:

- `user_visits.visited_at` is a `date` (`../discourse/db/structure.sql:14393`), while `../discourse/lib/statistics.rb:90–131` passes time-like values. Compare `Date`, `Time` and `TimeWithZone` around a non-UTC midnight. Decide the intended date boundary before normalizing inputs.
- For `json`/`jsonb`, a Ruby string binds as a JSON string, not a parsed object. Test structured values and already serialized inputs. Compare old empty-list semantics explicitly: `<> ALL('{}'::int[])` excludes nothing, whereas `NOT IN (NULL)` does not return true. Test `nil` separately, including null elements and the access-denied case.
- Keep the initial rollout on the Rails source. For a switch owned by `ApplicationRecord`, lease with `Qsql.source.with(connection_owner: ApplicationRecord)` and pass `db` through. Test rollback, callbacks, replicas and two different site databases in one process. A successful Describe on the default site is not proof about other sites: audit schema versions, extension types, enum identities and parameter/result compatibility per target. Never dual-execute a write in production.
- `../discourse/spec/support/helpers.rb:288–299` counts `sql.mini_sql` and `sql.active_record`. Include `sql.qsql` in the migration harness, check for double counting and don't expect rendered values in the event. Measure statements separately from pipeline trips.

### Evidence so far

The inventory above was reproduced on the pinned checkout. The nested Statistics and Top Uploads declarations were loaded in isolation against qsql 0.4.0. Its offline `Show` path produced the expected scalar, both upload variants and all four forum combinations, including parameter order. The Ruby selector helper was exercised with a recording stand-in. These checks establish that ordinary qsql definitions can express the shapes. They do **not** test a new builder, an extractor, Rails reload or result parity against live Discourse databases.

### Rollout and stop conditions

| Stage | Smallest useful change | Must pass before expanding |
|---|---|---|
| 1. Invocation | Implement A on ordinary definitions. Start with `Forum::LatestTopics` and both fixed ranking queries, not dynamic score generation. | For all four forum combinations, same canonical statement, bind order, results and policy as explicit `.variant`. Test duplicates, conflicts without partial mutation, shared binds, reversed selection order, repeated calls, concurrent independent invocations and pipeline enqueue/send. An ungranted write variant must fail. |
| 2. Independent tooling spike | Extract the Statistics module and inspect it with `--scan` without booting Rails. | Two shell-expanded input files that raise at top level must not run. Reject invalid, conditional, interpolated or ambiguous declarations. Check literal bytes for escapes, tabs, CRLF, dedent and UTF-8 on supported Ruby/Prism versions, including Discourse's locked Prism (`../discourse/Gemfile.lock:446`). Compare with actual runtime constants. |
| 3. Local Rails pilot | Opt in exact files. Support `.optional` and `.custom_plan` before Top Uploads. | Compare `list`, exact `show`, strict `check`, `affected`, `callers` and Rails checks. Test missed roots, duplicate names, edits, removals, failed/recovered reload and `QSQL_SKIP_BOOT=1` on a fresh database. No surprise host load in checks or skipped boot. No enablement of unaudited local direct writes. |
| 4. Discourse trials | Statistics, Top Uploads, recursive walker, then a controlled `auto_watch` write on disposable data. | Existing consumer tests plus boundary dates, all switches, no-filter scope, empty arrays, missing categories, staff/anonymous viewers, transaction and site isolation. Keep each port a separate reversible change. Leave dynamic and plugin-heavy queries alone. |

Run the [qsql suite and matched benchmarks](../development.md) against disposable PostgreSQL. Compare explicit `.variant(...).call` and an invocation on the same warm lease with the same SQL and shape; report time and allocations with and without YJIT. Measure cold compilation, scan, owner load and reload separately. A builder may allocate; the direct path must not pay for it. Stop on regressions to that path, repeated source/SQL parsing, extra statements or incomplete audit coverage. Fifteen independent switches mean 32,768 shapes, over today's 4,096 default cap. Split the query or declare alternatives instead of weakening `--strict`.

Discourse test anchors: `../discourse/spec/lib/statistics_spec.rb:207,264`, `../discourse/spec/models/report_spec.rb:1625`, `../discourse/spec/lib/nested_replies/ancestor_walker_spec.rb`, `../discourse/spec/models/category_user_spec.rb:304` and `../discourse/spec/models/topic_link_spec.rb:512`. Before ever revisiting plugins, read `../discourse/spec/models/user_action_spec.rb:218` (expects a mutable MiniSql builder) and `../discourse/plugins/discourse-reactions/spec/plugin_spec.rb:53` (actual visibility behavior).

### Where an implementation would land

- [Declarations](../../lib/qsql/queries.rb), [registry and boot](../../lib/qsql.rb), [statements and variants](../../lib/qsql/statement.rb) — keep ordinary constant ownership and generated entry points. A separate invocation selects an existing statement.
- [SQL lexer](../../lib/qsql/sql.rb), [source lint](../../lib/qsql/source_lint.rb), [callers](../../lib/qsql/callers.rb) — reuse tokenization and Prism recognition, but distinguish a lint heuristic from a strict extractor.
- [CLI inputs and name resolution](../../lib/qsql/cli.rb), [check](../../lib/qsql/check.rb), [show](../../lib/qsql/show.rb), [affected](../../lib/qsql/affected.rb) — scoped audit objects, not a second application registry. Today's CLI resolves loaded constants.
- [Railtie](../../lib/qsql/rails.rb), [standalone check](../../lib/qsql/rails/standalone_check.rb), [direct write validation](../../lib/qsql/rails/direct_source.rb), [pipeline](../../lib/qsql/pipeline.rb) — test lifecycle and policy boundaries without a new execution path.

**Decision to make now:** approve the small invocation API and a time-boxed parse-only prototype. Judge the latter against two real files before expanding the supported DSL. The [file opt-in comparison](inline-file-opt-in.md) asks whether moving SQL the last few lines into the method is worth a runtime dependency on Prism and Rails loading. Keep B as the control and fallback.
