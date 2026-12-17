# Development and benchmarks

Commands on this page run from the qsql source checkout.

## Tests

```sh
bundle install
eval "$(bin/pg start)"  # throwaway PostgreSQL under tmp/
bundle exec rake test
bin/pg stop
```

The suite seeds `qsql_test` and creates and drops temporary schemas and databases. Use only a disposable cluster. Set `QSQL_PG_ROOT` and `QSQL_PG_PORT` to override `bin/pg`'s default cluster directory (`tmp/pg`) and port (`55440`). For the PgBouncer integration tests, use PostgreSQL 18 with `QSQL_TEST_PGBOUNCER=required bundle exec rake test`. Install PgBouncer 1.26.1, or point `PGBOUNCER_BIN` at that binary.

## Benchmarks

```sh
bundle exec rake bench:smoke   # check workloads/correctness, no timings to publish
bundle exec rake bench         # full suite on its own disposable PostgreSQL
bundle exec rake bench:publish # publish a report from clean benchmark inputs
```

[Published results](https://github.com/SamSaffron/qsql/blob/main/bench/RESULTS.md) compare *matched* prepared SQL and binary decoding against handwritten `pg`, plus typical Active Record and Sequel styles. Use matching result shapes when interpreting differences: building named rows is different work from returning arrays. The report separates warm runs from boot and first call, and records allocations, YJIT modes, Rails notifications, and pipeline timings. Min/max ranges are round averages, not request percentiles. Don't interpret small overlapping ranges as regressions.

The full run records unrounded samples in `tmp/bench/results.json` without overwriting the report. Publication requires committed benchmark inputs and archives `RESULTS.md`, `results.json`, and the exact `Gemfile.lock` under `tmp/bench/publication-*`. Keep that directory with the report. To reproduce a result, check out the recorded revision, restore its lockfile, and use the recorded runtime and benchmark overrides. The original dirty-tree timings are historical; the fingerprint doesn't reconstruct the modified source.

For more focused comparisons with the same dependencies, use `bench/rails_allocations.rb` (Rails-leased, global direct, and sidecar), `bench/hydration.rb`, or `bench/row_projection.rb` against a disposable database. The script headers describe setup and comparison options. The allocation benchmark validates its direct write allowlists during setup, outside the measured loop, just as Rails does at boot.

### Pipeline measurements

On the local benchmark, with 0.30 ms added DB RTT, two independent prepared reads went from about **0.93 to 0.49 ms** and eight from **3.74 to 0.66 ms** per batch. A single statement did not benefit.

In two Mastodon experiments, the sequential and pipelined versions used the same SQL and renderer. Warm libpq traces counted **20 → 11 round trips** with **20 statements** in both arms: 5 unchanged Active Record auth trips and **15 → 6** data trips (4 pipeline Syncs plus 2 standalone reads). Whole-request p50, in milliseconds:

| Measured added DB RTT vs Unix (sweep 1 / 2) | Sequential (1 / 2) | Pipelined (1 / 2) |
| --- | ---: | ---: |
| Unix socket (0 / 0 ms) | 16.32 / 15.94 | 15.42 / 15.11 |
| +0.3125 / +0.3123 ms | 22.80 / 22.85 | 19.47 / 19.54 |
| +1.0141 / +1.0149 ms | 39.24 / 37.59 | 28.86 / 28.80 |

A typical viewer's first 40 home statuses on a synthetic fixture: warmed, in-process Rails with local Redis, 50 warmups per point, and eight rounds of ten requests per arm. RTT was calibrated using median `SELECT 1` (500 samples per route). Round trips are execution boundaries, not packets. Unix-socket medians overlap; the bigger gains were at higher RTT. These are measurements, not production predictions.

## Releasing

Update `lib/qsql/version.rb` and `CHANGELOG.md`. Use `bundle exec rake build` to package without tagging or publishing. From a clean `main` after committing, `bundle exec rake release` builds the gem, pushes `main` and the tag, and publishes to RubyGems. Run it in a terminal for MFA.
