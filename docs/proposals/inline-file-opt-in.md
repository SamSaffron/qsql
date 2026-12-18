# Can the SQL stay inside the method?

**Decision: don't ship `Qsql.inline!(__FILE__)` as proposed.** Keep ordinary named queries as the default. Spend at most **one more day** comparing a file-scoped alternative with adjacent constants in two real Discourse files. If it needs another loader workaround, or the difference isn't worth it to the people migrating those files, stop. The inline API, `local_files` and `--scan` are proposals, not features of qsql 0.4.0.

This supplements the [MiniSql migration and composition plan](inline-and-composable-queries.md). Its `.build` / `.use` work and parse-only tooling can proceed without this experiment. The question here is narrower: **can a one-off read stay in the middle of an algorithm without turning a database connection into a general-purpose SQL-string executor?**

## What the developer would write

In `../discourse/lib/topic_query.rb:1371–1392`, one timestamp determines which topics the user sees. A comment explains why this isn't a join. This is where locality earns its keep. Keep the existing method signature and both callers (`:671`, `:711`):

```ruby
# frozen_string_literal: true
using Qsql.inline!(__FILE__)

class TopicQuery
  # ...
  private

  def apply_max_age_limit(results, options)
    return results unless @user

    # Avoid loading all of user_stats for one timestamp.
    unread_at = Qsql.with do |db|
      db.value(<<~SQL, user_id: @user.id)
        SELECT first_unread_at
        FROM user_stats
        WHERE user_id = :user_id
      SQL
    end

    if max_age = options[:max_age]
      max_age_date = max_age.days.ago
      unread_at ||= max_age_date
      unread_at = unread_at > max_age_date ? unread_at : max_age_date
    end

    age_column = options[:age_column] == :bumped_at ? "bumped_at" : "updated_at"
    results.where("topics.#{age_column} >= ?", unread_at)
  end
end
```

The final `where` is the existing Active Record relation, **not** interpolated qsql. `Qsql.with` is explicit because these callers don't have a `db`. The current MiniSql adapter uses `ActiveRecord::Base` (`../discourse/lib/mini_sql_multisite_connection.rb:74–82`); use the [Rails-managed source](../rails.md) and verify site and transaction ownership. Where the method already takes `db`, keep it and omit the lease. Never infer the connection from the query.

**The control** is ordinary Ruby in the same class, immediately above the method. No `using`, production Prism, caller inspection or new execution API:

```ruby
class TopicQuery
  module SQL
    extend ::Qsql::Queries

    FirstUnreadAt = value <<~SQL
      SELECT first_unread_at
      FROM user_stats
      WHERE user_id = :user_id
    SQL
  end

  # Inside the existing method, after the same guard:
  # unread_at = Qsql.with { |db| SQL::FirstUnreadAt.call(db, user_id: @user.id) }
end
```

Both versions need a way to inspect this host file without executing it in CI. Only the first needs runtime agreement between source and Ruby bytecode. Compare the **whole diff**, including configuration and tests, not just `db.value` versus `.call`.

The other pilot, `../discourse/app/models/ignored_user.rb:10–22`, tests whether inline SQL is still worth it when the query makes up almost the entire method. Keep the existing signature used by `../discourse/lib/topic_view.rb:1189` and `../discourse/lib/nested_replies/post_tree_serializer.rb:9`. In particular, a nil user must return **before** checkout:

```ruby
# frozen_string_literal: true
using Qsql.inline!(__FILE__)

class IgnoredUser < ActiveRecord::Base
  # Existing associations and validations omitted.
  def self.ignored_ids_for(user)
    return [] unless user

    Qsql.with do |db|
      db.column(<<~SQL, current_user_id: user.id)
        SELECT ig.ignored_user_id
        FROM ignored_users AS ig
        JOIN users AS u ON u.id = ig.ignored_user_id
        WHERE ig.user_id = :current_user_id
          AND ig.ignored_user_id <> :current_user_id
          AND NOT u.admin
          AND NOT u.moderator
      SQL
    end
  end
end
```

## What changed in four rounds with Fable and Neon

| Challenge | Decision |
|---|---|
| Could we just learn each string the first time it's called? | **No.** Even a dynamically constructed string can be the same interned object as a literal. Discover before execution. Never admit a new template on a cache miss. |
| Can path, line, mode and exact bytes identify a call? | **Not across reloads.** An old callback can run yesterday's Ruby at today's identical site. Both reviewers rejected the bare header and globally available `DB` methods. Use a fresh lexical refinement per file evaluation, and revoke it on unload. |
| Can we avoid inspecting a caller by matching a literal within that file? | Fable initially preferred this. Neon wanted the site as well. A second method calling through `other = db` with matching bytes executed under the first method's label in the bytes-only probe. Both favored the site check after seeing the comparison. This was **misattribution**, not injection. |
| Verify the method with `Owner.instance_method(...).source_location`? | **Drop it.** Both spotted that a plugin prepending a method and calling `super` changes the reported owner. Real prepend sites: `../discourse/plugins/discourse-templates/plugin.rb:38` and `../discourse/plugins/discourse-topic-voting/plugin.rb:52`. These illustrate the mechanism, not a claim that they override this method. |
| Publish from the header, at EOF, or in Zeitwerk `on_load`? | **None of them.** A file can raise after the header; EOF still precedes callbacks. A later callback actually raised after our simulated publisher ran. For the experiment, wait until qsql's `load_file` returns and compilation succeeds. No qsql publication hook. |
| Is the remaining complexity justified? | **Final split:** Fable backs the restricted trial, with real-call CI coverage. Neon says stop now: neither successful loading nor a byte check proves Ruby ran the source Prism read. Neither recommends shipping. |

**My call:** Neon's objection rules out making this the normal path. Fable's simpler load boundary worked in the fixture, so a short comparison in Discourse is defensible. The only reason to continue is the value of reading the SQL *inside* the algorithm. Faster execution, fewer configuration entries and broader migration coverage are not reasons to do it.

## The smallest experiment worth running

### 1. Declare once, with a real file boundary

`using` is the important change. `Qsql.inline!(__FILE__)` would return a Ruby module that refines `Qsql::DB` for code defined in that lexical scope. It would **not** add `value` or `column` to every connection. Each evaluation closes over a different generation token. Old method bodies keep their old token, even if the filename, line and SQL are identical. A token starts inactive and cannot be reused after revocation.

Use one explicit, hand-maintained list for the pilot. This is the proposed `local_files` input from the parent plan, not a generated SQL manifest. Only one type of declaration per file. The header selects the inline grammar; an adjacent-constant file uses the ordinary `--scan` grammar.

```ruby
# Proposed Discourse pilot in config/application.rb
config.qsql.query_globs = [] # never require Discourse's unrelated app/queries tree
config.qsql.local_files = %w[app/models/ignored_user.rb lib/topic_query.rb]
```

- Only the main Zeitwerk loader, Rails-managed leases and real, trusted `.rb` files in this first trial. Validate exact paths, expected owner and non-overlap before use. Reject unlisted, shadowed, manually required, unmanaged, preloaded outside the lifecycle or multiply evaluated files. No `require` fallback. Discourse autoloads `lib` but excludes it from normal eager loading (`../discourse/config/application.rb:126–127`). Count transitive loads too: `TopicQuery` includes `PrivateMessageLists` at line 9.
- Require frozen literals, UTF-8, the exact unconditional top-level `using` header, one statically named owner and ordinary `def` / `def self.x`. One site per method, one per line. Accept `db` as an explicit parameter or the block argument of a direct `Qsql.with`. The receiver, method and opening literal must start on the same line. A scanner can check that syntax, **not** infer the receiver's Ruby type.
- `db.value` and `db.column` only. A quoted literal or literal heredoc, explicit named keyword arguments, no interpolation, concatenation, variables, splats, forwarding or helper-generated SQL. Reject ambiguous `value`/`column` calls taking arguments in an opted file rather than guessing. No claims about arbitrary Ruby metaprogramming, mocks or overridden DB methods.
- Only single-statement `SELECT`s without qsql markers or fragments. Validate with the [SQL lexer](../../lib/qsql/sql.rb), named-bind numbering and [single-statement check](../../lib/qsql/db.rb); compare the exact keyword set and reject classified writes, locking reads and modifying CTEs. Both modes require one result column. Ban side effects in review: `SELECT nextval(...)` illustrates why classification isn't a security boundary. Use database privileges for enforcement.
- For a second query in a method, writes, reuse, optional parts, keyed rows, associations, custom plans or pipelines, extract an ordinary constant. No inline builder, implicit lease or raw fallback.

### 2. Keep a single definition and a single executor

Derive `TopicQuery#apply_max_age_limit` and `IgnoredUser.ignored_ids_for` from the lexical declaration, preserving method spelling and instance versus class scope. A method rename intentionally renames its audit label; moving lines does not. Never invent `TopicQuery::ApplyMaxAgeLimit` or install fake Ruby constants. Reject duplicate labels before [registry deduplication](../../lib/qsql.rb). Use an internal explicitly named, sealed [query definition](../../lib/qsql/statement.rb) with its source span. Keep raw literal bytes for comparison **before** qsql strips or numbers binds.

| Phase | Rule |
|---|---|
| File evaluation | Parse this file once with Prism and stage immutable site data privately. No live query registration and no database work. Header alone cannot make the method usable. |
| Normal Rails preparation | Under Rails' load/reload coordination, use `autoloaders.main.load_file` for each listed owner. Confirm the expected owner and current staged generation, not the currently winning method implementation. Compile via normal qsql on the intended Rails lease. Publish this file's sites and registry entries together only on success. Do not hold qsql's registry lock across loading or database I/O. Repeated preparation of the same generation is a no-op. |
| Call | Check active generation, mode, immediate `caller_locations(1, 1)` path/line and `base_label`, then exact String bytes and encoding. Match the precomputed loaded path, no filesystem call. On success invoke the **stored** query's `.call` on the same `db`. No SQL from the argument is executed. One caller lookup is an exception **only here**, not in normal `.call` or pipelines. |
| Failure or reload | Revoke before unload, unregister by object identity, clear pending state even if no `on_unload` fires. A failed file stays unavailable and preparation reports failure; never restore stale entries or erase unrelated named queries. Reject stale, unpublished and mismatched calls before statement I/O, with distinct diagnostics and a rejection event that excludes SQL and bind values. No automatic retry. |
| `skip_boot` | Do not force model loads, publish inline sites or check out a connection. Unlike named queries, inline sites are **unavailable** in this mode. A method invoked anyway must fail explicitly, never switch connections. If a task or spec needs that read, leave it named. Existing direct-write validation stays intact. |

The normal [Railtie](../../lib/qsql/rails.rb) already loads declared query files before `prepare_app` decides whether to skip compilation. Don't put these models in that path. Install staging and revocation before any opted owner can load, and make the separate preparation step respect both `config.qsql.skip_boot` and `QSQL_SKIP_BOOT=1`. If Rails already loaded a managed owner, require a matching pending token from this generation; don't reconstruct it from disk.

No global `require` patch, `TracePoint`, stack search, dynamic registration or secondary SQL engine. No direct or sidecar pools, standalone Ruby or inline calls during file loading in the pilot. A singleton spy can bypass a refinement; test actual calls and observe `sql.qsql` rather than stubbing `db.value`.

### 3. Make the checker useful even if the runtime experiment loses

Build the [parse-only reader](inline-and-composable-queries.md#b-discover-nearby-constants-without-executing-the-host-file-offline) first. Use the same extraction rules for offline and runtime inline definitions. Proposed commands, **not available today**:

```sh
qsql list --scan app/models/ignored_user.rb lib/topic_query.rb
qsql show --scan --sql-only 'TopicQuery#apply_max_age_limit' lib/topic_query.rb
qsql check --scan --strict app/models/ignored_user.rb lib/topic_query.rb
qsql affected --scan --table public.user_stats lib/topic_query.rb
qsql callers 'IgnoredUser.ignored_ids_for' app lib
```

`--scan` parses **all** positional inputs without requiring hosts. `check` and `affected` still use PostgreSQL. Extend [CLI resolution](../../lib/qsql/cli.rb) with exact, scoped non-constant labels; [callers](../../lib/qsql/callers.rb) reports the SQL expression, not every Ruby caller of the enclosing method. [Rails standalone check](../../lib/qsql/rails/standalone_check.rb) must merge disjoint trusted and scan-only inputs without booting the app. Fail on partial coverage, missing files, unsupported syntax or conflicts. CI scans declared application roots for unlisted opt-ins and compares each site's label, mode, location, SQL and binds with a separate loaded application run. A green scan or Describe alone isn't enough.

## Evidence, including what failed

These are temporary experiments, **not** a committed implementation, a complete extractor or a Discourse test run. qsql `d7dd102a5e1a`, Discourse `2a8599f9be90`.

- **Real Rails fixture.** A copy of the [test app](../../test/fixtures/rails_app/config/application.rb), one synthetic `Reader#fetch`, a minimal literal extractor, an experimental named `Qsql::Query` and disposable PostgreSQL. Verified transaction visibility and rollback, `sql.qsql` labels, integer validation, prepends before and after activation, rejection of an unapproved caller and of the retained old instance after a same-line, same-text rename. Delaying publication until after `load_file` and compilation survived a partial file raise, a later throwing Zeitwerk callback, a missing column, deletion and subsequent repairs. A first attempt failed on repeated `to_prepare`; making preparation idempotent fixed it. Skipped boot and reload did not force the model or a connection; the unpublished method rejected dispatch.
- **Documented scalar example.** The `TopicQuery` example above also ran in the temporary Rails app against synthetic `user_stats` with a recording stand-in for `results.where`. The anonymous branch issued no statement. Five other calls covered both date branches, both age columns and missing stats with and without a cutoff, each emitting one `TopicQuery#apply_max_age_limit` event. The `IgnoredUser` example still needs an execution test.
- **Literal and line probes.** CRuby 3.3.12, 3.4.12 and 4.0.9 with YJIT, each with Prism 1.9.0 and 2.1.0. Seven small cases under LF and CRLF, including the lease block, tabs, UTF-8, quoted and dedented heredocs: 14/14 matched bytes, encoding, method and line in each pairing. Live refinement counts leveled off in repeated 100-load batches through 300 reloads in a small Ruby harness. This isn't a multi-threaded Rails leak test.
- **Real counterexample, Bootsnap 1.26.2.** On Ruby 4.0.9, preserving path, byte length and mtime while renaming `def first` to `def other` produced a cache hit. Prism saw `other`, Ruby ran `first`; line and SQL still matched. `base_label` catches that rename, **not** a changed authorization guard in a same-named method. Require immutable, matching sources and a per-build cache. Don't claim bytecode provenance or authorization correctness. See `../discourse/config/boot.rb:18–23`.
- **Scope.** Of the [71 literal `query` / `query_single` calls](inline-and-composable-queries.md#how-common-are-the-two-problems), 43 had a simple top-level owner, ordinary method and matching explicit keywords or no binds. A conservative single-`SELECT`, non-write, no simple `IN (:list)` screen left 23, **15** of them `query_single`. These are prospects, not guaranteed one-column conversions. `TopicQuery` itself needs a positional-to-named bind change.

### Is the extra lookup expensive?

On one warm Rails lease, same compiled statement and connection, local PostgreSQL 18.7, CRuby 4.0.9, Rails 8.1.4.1, Zeitwerk 2.8.3, diagnostics off, two equivalent `prepend` / `super` wrappers. Twelve rounds of 3,000 scalar reads per path, rotating all six orders twice. Median **paired extra time per call** relative to direct `.call`; objects are total Ruby allocations per call.

| Dispatch | YJIT on | YJIT off | Objects | Other method supplying the same bytes |
|---|---:|---:|---:|---|
| Named reference to same compiled query | baseline | baseline | 3 | No string API |
| File token + template lookup | +0.32 µs | +0.40 µs | 4 | Accepted under the wrong label |
| File token + site, method and template | +0.47 µs | +0.57 µs | 7 | Rejected |

This measures dispatch in a tiny one-site fixture, not full requests, boot, a production index or the effect on unrelated calls. The four extra objects are real. The harder decision is whether to own the loader and diagnostic behavior, not how to save a fraction of a microsecond.

## One-day decision plan, not a release commitment

The time box is for **comparing the two ports**, not building a general CLI or Railtie. Start once the parent plan's independent parse-only spike is available. Use an isolated branch, a minimal adapter and disposable test data. If the two examples alone require a generalized loader, stop there.

1. **First half: compare the two ports.** Start with `../discourse/app/models/ignored_user.rb:10–22`: `db.column` keeps the nil guard and excludes self, admins and moderators. Run `../discourse/spec/models/ignored_user_spec.rb` and add the missing negative cases. Then `TopicQuery` above: anonymous, no stats row, both cutoff branches, both age columns, and `../discourse/spec/lib/topic_query_spec.rb:2194`. Keep signatures and Rails ownership identical in both versions. Do not enable a pilot requiring inline execution under skipped boot.
2. **Second half: try to break them.** Run both real application paths with plugins, warm and cold Bootsnap, normal and skipped boot, eager load and dev reload. Edit an unrelated controller and count transitive loads and reload time against the constant version. Repeat deletion, same-line rename, failed load, late callback, stale holder and recovery. Check site/shard isolation, transaction rollback, exactly one statement per read and zero unexplained dispatch rejections. A one-file fixture cannot settle these.
3. **Decide, don't widen.** Stop if either port needs a loader patch, loses audit coverage or materially worsens unrelated reloads. A file that needs unsupported behavior stays named. If the inline version doesn't clearly win on readability in real diffs, close the experiment. Even a win only justifies a separate implementation proposal: require committed regression tests, all-tool parity, concurrent reload and lease checks, unchanged ordinary-call benchmarks and real-path CI execution of every opted site before release. Roll back by extracting the constant and removing the header; no schema change.

**Default outcome if time runs out:** ship neither inline syntax nor a partially working registry. Keep the adjacent constant, the offline tooling work and the independent invocation plan.
