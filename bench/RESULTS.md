# qsql benchmarks

- **date:** 2026-12-07T05:40:40Z
- **revision:** `25a7e1dc6890fb5b872cbc0dbb0eec0a6ce4309c` (benchmark inputs have working-tree changes)
- **source fingerprint:** SHA-256 `20956b2161ecf3945a41c9cf0ae4bec0d1a5c60c8ab756d6b173f96af19c155a`
- **host:** Intel(R) Core(TM) i9-14900K, Linux 7.3.7-arch1-1
- **allowed cpus:** 4,6,8

Run the full suite with `bundle exec rake bench`. It starts a throwaway PostgreSQL
instance, prints this report, and saves unrounded samples to `tmp/bench/results.json`.
`bundle exec rake bench:publish` also replaces this file after all checks pass.
`bundle exec rake bench:smoke` checks the workloads without publishing timings.
The launcher defaults to production-style bind validation (`QSQL_DIAGNOSTICS=0`;
set `QSQL_DIAGNOSTICS=1` to measure the development mode outside the Rails worker,
which always uses the production Railtie settings).

The warm forum workloads compare both matched controls and common application styles.
The other sections measure different costs: fresh process/connection lifecycle,
the Rails integration, result shaping and dispatch, and independent reads in a pipeline.
Smaller times are better. Bracketed min–max ranges are the spread of **round averages**,
not request percentiles or confidence intervals. Small gaps may not be resolved by a run.

## Warm forum benchmarks (YJIT on)

Observed medians: Primary key: `qsql-rows` 8.12 µs vs `pg-binary` 8.01 µs (1.01×); 1,000 posts: `qsql-tuples` 513.16 µs vs `pg-text` 617.08 µs (0.83×).

Connections and statements are warm. Validation, setup and GC before each sample are untimed.

Only pg-binary and qsql-tuples are matched controls. Application cases keep their normal query and result shapes.

- **ruby:** ruby 4.0.9 (2026-10-23 revision 3e93b23afc) +YJIT +PRISM [x86_64-linux]
- **yjit:** true
- **postgresql:** 18.7
- **transport:** Unix socket
- **libraries:** pg 1.7.1, mini_sql 1.6.0, sequel 5.111.1, sequel_pg 1.21.0, activerecord 8.1.4.1
- **qsql:** 0.1.0
- **qsql diagnostics:** false
- **rounds:** 15
- **quick:** false
- **baseline:** pg-binary
- **baseline selected:** true
- **quality gates:** Passed: exact ordered values (including timestamp fractions), tag names per topic, expected row counts and timed-consumer sinks.

### Cases and comparison roles

| Case ID | Implementation | Role |
| --- | ---: | ---: |
| pg-binary | pg, hand-written binary | Matched baseline: prepared SQL, per-column binary result maps, text bind maps and the same checks and tuple consumers as qsql tuples. |
| qsql-tuples | qsql, tuples | Matched comparison: same prepared SQL, binary tuple and tag materialization, bind encoding and consumer as pg binary. |
| pg-text | pg, hand-written text | Text protocol comparison: prepared SQL, basic result type map, streams posts and tags via each_row. |
| qsql-rows | qsql, rows + load plan | Application comparison: named row objects, unread? and attached tag arrays via a two-query load plan. |
| mini-sql | mini_sql, prepared | Application comparison: prepared SQL, row objects, tag tuples summed by topic. |
| sequel | Sequel + sequel_pg | Application comparison: Sequel model for user, selected dataset hashes for topics and posts, unprepared SQL. |
| ar-pluck | ActiveRecord, joins + pluck | Application comparison: projected joins via pick/pluck, no models, uses the array consumer. |
| ar-models | ActiveRecord, models + preload | Application comparison: full models, scopes and association preload, plus one read-state query. |

### Warm latency

Minimum and maximum are round-average spread, not request percentiles. Ratios use unrounded values.

| Workload | Case ID | Median µs/call | Min round avg | Max round avg | × pg-binary |
| --- | ---: | ---: | ---: | ---: | ---: |
| One row by primary key | pg-binary | 8.01 | 7.59 | 8.97 | 1.0 |
| One row by primary key | qsql-tuples | 8.38 | 7.89 | 8.73 | 1.047 |
| One row by primary key | pg-text | 8.34 | 7.71 | 9.99 | 1.041 |
| One row by primary key | qsql-rows | 8.12 | 7.64 | 9.76 | 1.014 |
| One row by primary key | mini-sql | 11.15 | 10.67 | 12.25 | 1.392 |
| One row by primary key | sequel | 14.6 | 14.1 | 15.84 | 1.823 |
| One row by primary key | ar-pluck | 31.35 | 29.74 | 34.49 | 3.915 |
| One row by primary key | ar-models | 19.93 | 19.1 | 24.31 | 2.489 |
| 30 topics and their tags | pg-binary | 281.74 | 259.05 | 330.33 | 1.0 |
| 30 topics and their tags | qsql-tuples | 283.83 | 260.64 | 331.48 | 1.007 |
| 30 topics and their tags | pg-text | 279.85 | 261.8 | 309.03 | 0.993 |
| 30 topics and their tags | qsql-rows | 278.52 | 264.27 | 295.26 | 0.989 |
| 30 topics and their tags | mini-sql | 301.29 | 285.87 | 320.03 | 1.069 |
| 30 topics and their tags | sequel | 461.85 | 417.92 | 499.54 | 1.639 |
| 30 topics and their tags | ar-pluck | 714.41 | 678.57 | 779.02 | 2.536 |
| 30 topics and their tags | ar-models | 1124.64 | 1029.0 | 1212.53 | 3.992 |
| 1000 posts | pg-binary | 525.84 | 507.3 | 539.42 | 1.0 |
| 1000 posts | qsql-tuples | 513.16 | 503.14 | 553.05 | 0.976 |
| 1000 posts | pg-text | 617.08 | 598.18 | 631.09 | 1.174 |
| 1000 posts | qsql-rows | 564.01 | 545.98 | 597.3 | 1.073 |
| 1000 posts | mini-sql | 618.99 | 610.52 | 674.35 | 1.177 |
| 1000 posts | sequel | 758.73 | 736.8 | 790.6 | 1.443 |
| 1000 posts | ar-pluck | 1198.86 | 1153.89 | 1226.07 | 2.28 |
| 1000 posts | ar-models | 2067.77 | 2042.24 | 2137.42 | 3.932 |

### Ruby object allocations

Measured separately from latency using Ruby's total allocated object counter (not native allocations or bytes).

| Workload | Case ID | Objects/call | × pg-binary |
| --- | ---: | ---: | ---: |
| One row by primary key | pg-binary | 7.01 | 1.0 |
| One row by primary key | qsql-tuples | 7.0 | 0.999 |
| One row by primary key | pg-text | 9.0 | 1.284 |
| One row by primary key | qsql-rows | 6.0 | 0.856 |
| One row by primary key | mini-sql | 37.0 | 5.278 |
| One row by primary key | sequel | 16.0 | 2.282 |
| One row by primary key | ar-pluck | 118.0 | 16.833 |
| One row by primary key | ar-models | 53.0 | 7.561 |
| 30 topics and their tags | pg-binary | 218.0 | 1.0 |
| 30 topics and their tags | qsql-tuples | 218.0 | 1.0 |
| 30 topics and their tags | pg-text | 226.0 | 1.037 |
| 30 topics and their tags | qsql-rows | 205.0 | 0.94 |
| 30 topics and their tags | mini-sql | 298.0 | 1.367 |
| 30 topics and their tags | sequel | 590.0 | 2.706 |
| 30 topics and their tags | ar-pluck | 1264.03 | 5.798 |
| 30 topics and their tags | ar-models | 3807.0 | 17.463 |
| 1000 posts | pg-binary | 3003.0 | 1.0 |
| 1000 posts | qsql-tuples | 3003.0 | 1.0 |
| 1000 posts | pg-text | 3008.0 | 1.002 |
| 1000 posts | qsql-rows | 3003.0 | 1.0 |
| 1000 posts | mini-sql | 3051.0 | 1.016 |
| 1000 posts | sequel | 3060.0 | 1.019 |
| 1000 posts | ar-pluck | 7139.0 | 2.377 |
| 1000 posts | ar-models | 12134.0 | 4.041 |

## Warm forum benchmarks (YJIT off)

Observed medians: Primary key: `qsql-rows` 8.45 µs vs `pg-binary` 8.02 µs (1.05×); 1,000 posts: `qsql-tuples` 555.43 µs vs `pg-text` 591.84 µs (0.94×).

Connections and statements are warm. Validation, setup and GC before each sample are untimed.

Only pg-binary and qsql-tuples are matched controls. Application cases keep their normal query and result shapes.

- **ruby:** ruby 4.0.9 (2026-10-23 revision 3e93b23afc) +PRISM [x86_64-linux]
- **yjit:** false
- **postgresql:** 18.7
- **transport:** Unix socket
- **libraries:** pg 1.7.1, mini_sql 1.6.0, sequel 5.111.1, sequel_pg 1.21.0, activerecord 8.1.4.1
- **qsql:** 0.1.0
- **qsql diagnostics:** false
- **rounds:** 15
- **quick:** false
- **baseline:** pg-binary
- **baseline selected:** true
- **quality gates:** Passed: exact ordered values (including timestamp fractions), tag names per topic, expected row counts and timed-consumer sinks.

### Cases and comparison roles

| Case ID | Implementation | Role |
| --- | ---: | ---: |
| pg-binary | pg, hand-written binary | Matched baseline: prepared SQL, per-column binary result maps, text bind maps and the same checks and tuple consumers as qsql tuples. |
| qsql-tuples | qsql, tuples | Matched comparison: same prepared SQL, binary tuple and tag materialization, bind encoding and consumer as pg binary. |
| pg-text | pg, hand-written text | Text protocol comparison: prepared SQL, basic result type map, streams posts and tags via each_row. |
| qsql-rows | qsql, rows + load plan | Application comparison: named row objects, unread? and attached tag arrays via a two-query load plan. |
| mini-sql | mini_sql, prepared | Application comparison: prepared SQL, row objects, tag tuples summed by topic. |
| sequel | Sequel + sequel_pg | Application comparison: Sequel model for user, selected dataset hashes for topics and posts, unprepared SQL. |
| ar-pluck | ActiveRecord, joins + pluck | Application comparison: projected joins via pick/pluck, no models, uses the array consumer. |
| ar-models | ActiveRecord, models + preload | Application comparison: full models, scopes and association preload, plus one read-state query. |

### Warm latency

Minimum and maximum are round-average spread, not request percentiles. Ratios use unrounded values.

| Workload | Case ID | Median µs/call | Min round avg | Max round avg | × pg-binary |
| --- | ---: | ---: | ---: | ---: | ---: |
| One row by primary key | pg-binary | 8.02 | 7.62 | 8.26 | 1.0 |
| One row by primary key | qsql-tuples | 8.36 | 8.05 | 8.52 | 1.042 |
| One row by primary key | pg-text | 8.27 | 8.05 | 8.52 | 1.03 |
| One row by primary key | qsql-rows | 8.45 | 8.11 | 8.87 | 1.053 |
| One row by primary key | mini-sql | 11.18 | 10.91 | 11.51 | 1.394 |
| One row by primary key | sequel | 15.51 | 15.2 | 16.19 | 1.934 |
| One row by primary key | ar-pluck | 77.97 | 75.16 | 79.11 | 9.717 |
| One row by primary key | ar-models | 44.36 | 42.93 | 45.79 | 5.528 |
| 30 topics and their tags | pg-binary | 265.28 | 258.92 | 275.34 | 1.0 |
| 30 topics and their tags | qsql-tuples | 264.08 | 252.92 | 277.98 | 0.995 |
| 30 topics and their tags | pg-text | 267.29 | 251.04 | 278.18 | 1.008 |
| 30 topics and their tags | qsql-rows | 274.3 | 264.9 | 282.83 | 1.034 |
| 30 topics and their tags | mini-sql | 300.36 | 267.02 | 310.67 | 1.132 |
| 30 topics and their tags | sequel | 493.0 | 433.81 | 539.32 | 1.858 |
| 30 topics and their tags | ar-pluck | 895.29 | 821.45 | 1036.03 | 3.375 |
| 30 topics and their tags | ar-models | 2072.71 | 1980.32 | 2165.15 | 7.813 |
| 1000 posts | pg-binary | 550.61 | 539.54 | 576.97 | 1.0 |
| 1000 posts | qsql-tuples | 555.43 | 543.84 | 571.5 | 1.009 |
| 1000 posts | pg-text | 591.84 | 575.18 | 643.17 | 1.075 |
| 1000 posts | qsql-rows | 695.24 | 683.76 | 710.0 | 1.263 |
| 1000 posts | mini-sql | 781.95 | 769.89 | 808.35 | 1.42 |
| 1000 posts | sequel | 837.93 | 818.0 | 874.16 | 1.522 |
| 1000 posts | ar-pluck | 1775.26 | 1723.15 | 1859.88 | 3.224 |
| 1000 posts | ar-models | 3947.33 | 3881.67 | 4023.55 | 7.169 |

### Ruby object allocations

Measured separately from latency using Ruby's total allocated object counter (not native allocations or bytes).

| Workload | Case ID | Objects/call | × pg-binary |
| --- | ---: | ---: | ---: |
| One row by primary key | pg-binary | 7.01 | 1.0 |
| One row by primary key | qsql-tuples | 7.0 | 0.999 |
| One row by primary key | pg-text | 9.0 | 1.284 |
| One row by primary key | qsql-rows | 6.0 | 0.856 |
| One row by primary key | mini-sql | 36.0 | 5.136 |
| One row by primary key | sequel | 16.0 | 2.282 |
| One row by primary key | ar-pluck | 113.0 | 16.12 |
| One row by primary key | ar-models | 53.0 | 7.561 |
| 30 topics and their tags | pg-binary | 218.0 | 1.0 |
| 30 topics and their tags | qsql-tuples | 218.0 | 1.0 |
| 30 topics and their tags | pg-text | 226.0 | 1.037 |
| 30 topics and their tags | qsql-rows | 205.0 | 0.94 |
| 30 topics and their tags | mini-sql | 295.0 | 1.353 |
| 30 topics and their tags | sequel | 590.0 | 2.706 |
| 30 topics and their tags | ar-pluck | 1245.04 | 5.711 |
| 30 topics and their tags | ar-models | 3708.0 | 17.009 |
| 1000 posts | pg-binary | 3003.0 | 1.0 |
| 1000 posts | qsql-tuples | 3003.0 | 1.0 |
| 1000 posts | pg-text | 3008.0 | 1.002 |
| 1000 posts | qsql-rows | 3003.0 | 1.0 |
| 1000 posts | mini-sql | 3049.0 | 1.015 |
| 1000 posts | sequel | 3060.0 | 1.019 |
| 1000 posts | ar-pluck | 7135.0 | 2.376 |
| 1000 posts | ar-models | 12130.0 | 4.039 |

## Qsql lifecycle

- **ruby:** ruby 4.0.9 (2026-10-23 revision 3e93b23afc) +YJIT +PRISM [x86_64-linux]
- **yjit:** true
- **qsql:** 0.1.0
- **pg:** 1.7.1
- **postgresql:** 18.7
- **transport:** Unix socket
- **schema:** qsql_bench
- **diagnostics:** false
- **quick:** false
- **forum queries:** 8
- **compiled statements:** 10
- **compiled load plans:** 2
- **warmup calls:** 60
- **rounds:** 9
- **boot scope:** Forum statement, optional variant, and load-plan compilation; excludes Ruby startup, requires, connection and Qsql wrapping.
- **first page scope:** 30 topics and their tags after boot, on a second connection; includes statement preparation and shaping, not connection or wrapping.
- **warm scope:** Same workload and connection after warm-up, reusing prepared statements. PostgreSQL is not restarted between rounds.

### Time per operation (µs)

| Case | Median | Min | Max |
| --- | ---: | ---: | ---: |
| Qsql.boot! (forum query set) | 9299.51 | 9163.12 | 9811.02 |
| First topic page on a fresh connection | 1684.32 | 1586.19 | 1784.2 |
| Warm topic page (same connection) | 254.13 | 247.23 | 275.0 |

## Qsql on Rails

- **ruby:** ruby 4.0.9 (2026-10-23 revision 3e93b23afc) +YJIT +PRISM [x86_64-linux]
- **yjit:** true
- **qsql:** 0.1.0
- **pg:** 1.7.1
- **postgresql:** 18.7
- **transport:** Unix socket
- **schema:** qsql_bench
- **diagnostics:** false
- **quick:** false
- **rails:** 8.1.4.1
- **rails env:** production
- **warmup calls per case:** 60
- **rounds:** 9
- **scope:** 30 topics and their tags, with prepared statements on one cached Active Record adapter per worker. Only checkout + release includes those pool operations on every call; no case includes HTTP, Rails boot, warm-up or validation.
- **isolation:** Separate production Rails workers for notifications disabled and the default bridge. The listener is installed only for its case; its callback does not retain events during timing.
- **diagnostics scope:** QSQL_DIAGNOSTICS=1 affects standalone workloads such as lifecycle; the default production Railtie sets diagnostics off regardless.

### Time per operation (µs)

| Case | Median | Min | Max |
| --- | ---: | ---: | ---: |
| Direct held Qsql DB, notifications disabled | 247.42 | 241.93 | 250.74 |
| Qsql.with, notifications disabled | 250.93 | 246.23 | 280.19 |
| Qsql.with, default bridge without a listener | 253.88 | 246.75 | 301.56 |
| Qsql.with, default bridge with one listener | 253.69 | 248.03 | 280.36 |
| Qsql.with, default bridge, checkout + release | 251.93 | 246.23 | 289.56 |

## Dispatch and result shaping

- **qsql diagnostics:** false

### Prepared dispatch with stubbed transport

Both cases reuse the same PG result; no wire I/O, bind encoding, row materialization, or subscriber lookup is timed. 11 rounds of 500000 calls per case.

| Case | ns/call, median [min–max] | Objects/call |
| --- | ---: | ---: |
| No subscribers | 128.58 [126.91–130.46] | 1.00 |
| One no-op subscriber | 575.97 [571.03–584.35] | 3.00 |

### Result shaping and empty binds

Real SQL over PostgreSQL. The keyed readers build the Hash without an intermediate row array; the empty-array shortcut sends no SQL. 11 rounds of 1000 calls per case.

| Case | µs/call, median [min–max] | Objects/call |
| --- | ---: | ---: |
| 1,000 rows, index in Ruby | 236.95 [222.81–250.33] | 1005.00 |
| 1,000 rows, qsql index_by | 206.40 [202.35–214.47] | 1003.00 |
| 1,000 rows, group in Ruby | 232.01 [226.53–248.95] | 1035.00 |
| 1,000 rows, qsql group_by | 208.12 [196.31–223.89] | 1033.00 |
| Empty array, SQL round trip | 6.76 [6.40–6.89] | 6.00 |
| Empty array, skip_if_empty | 0.07 [0.06–0.08] | 2.00 |

## Qsql pipeline benchmark

Eight prepared statements over the delay relay: **3.735 → 0.657 ms/batch (5.69×)** with 0.3 ms of injected RTT.

- **ruby:** 4.0.9
- **yjit:** true
- **pg:** 1.7.1
- **libpq:** 190000
- **postgresql:** 18.7
- **qsql diagnostics:** false
- **topic ids per statement:** 30
- **topics:** 8192
- **attribute sets:** 30
- **quick:** false
- **warmup batches per case:** 40
- **batches per round:** 40
- **rounds:** 7

### Transport calibration

Observed SELECT 1 includes query execution, Ruby/libpq, and relay/scheduling overhead; it is not network RTT. Both TCP paths use loopback; the relay injects half the configured RTT each way.

| Transport | Injected RTT (ms) | Observed median SELECT 1 (ms) |
| --- | ---: | ---: |
| Unix | 0 | 0.007 |
| Direct TCP | 0 | 0.010 |
| TCP + delay relay | 0.3 | 0.451 |

### Session-local working set

| Transport | temp_buffers | temp_buffers (bytes) | Temp table and indexes (bytes) |
| --- | ---: | ---: | ---: |
| Unix | 64MB | 67108864 | 24387584 |
| Direct TCP | 64MB | 67108864 | 24387584 |
| TCP + delay relay | 64MB | 67108864 | 24387584 |

### Prepared reads (ms per batch)

Median [min–max] of round averages. Speedup is sequential median / pipeline median. Canonical decoded-result checksums match for every case.

| Transport | Statements | Sequential | Pipeline | Speedup |
| --- | ---: | ---: | ---: | ---: |
| Unix | 1 | 0.031 [0.030–0.033] | 0.033 [0.033–0.034] | 0.95× |
| Unix | 2 | 0.063 [0.060–0.063] | 0.061 [0.058–0.062] | 1.04× |
| Unix | 4 | 0.126 [0.122–0.129] | 0.109 [0.107–0.113] | 1.16× |
| Unix | 8 | 0.255 [0.251–0.278] | 0.204 [0.202–0.216] | 1.25× |
| Unix | 30 | 1.022 [1.007–1.085] | 0.799 [0.790–0.829] | 1.28× |
| Direct TCP | 1 | 0.035 [0.032–0.037] | 0.037 [0.036–0.040] | 0.95× |
| Direct TCP | 2 | 0.067 [0.065–0.069] | 0.063 [0.061–0.065] | 1.08× |
| Direct TCP | 4 | 0.138 [0.132–0.154] | 0.116 [0.112–0.120] | 1.19× |
| Direct TCP | 8 | 0.276 [0.270–0.290] | 0.217 [0.208–0.238] | 1.27× |
| Direct TCP | 30 | 1.092 [1.061–1.124] | 0.814 [0.784–0.842] | 1.34× |
| TCP + delay relay | 1 | 0.460 [0.455–0.496] | 0.479 [0.463–0.504] | 0.96× |
| TCP + delay relay | 2 | 0.931 [0.914–0.997] | 0.494 [0.481–0.519] | 1.89× |
| TCP + delay relay | 4 | 1.849 [1.834–1.975] | 0.544 [0.539–0.565] | 3.40× |
| TCP + delay relay | 8 | 3.735 [3.711–3.756] | 0.657 [0.647–0.663] | 5.69× |
| TCP + delay relay | 30 | 14.143 [14.038–14.308] | 1.255 [1.242–1.319] | 11.27× |

### Unnamed reads (ms per batch)

Median [min–max] of round averages. Speedup is sequential median / pipeline median. Canonical decoded-result checksums match for every case.

| Transport | Statements | Sequential | Pipeline | Speedup |
| --- | ---: | ---: | ---: | ---: |
| Unix | 1 | 0.047 [0.046–0.048] | 0.050 [0.049–0.057] | 0.94× |
| Unix | 2 | 0.090 [0.088–0.099] | 0.092 [0.083–0.100] | 0.98× |
| Unix | 4 | 0.185 [0.177–0.196] | 0.167 [0.161–0.188] | 1.11× |
| Unix | 8 | 0.366 [0.361–0.378] | 0.322 [0.310–0.336] | 1.13× |
| Unix | 30 | 1.484 [1.433–1.534] | 1.241 [1.190–1.397] | 1.20× |
| Direct TCP | 1 | 0.049 [0.048–0.061] | 0.052 [0.050–0.055] | 0.93× |
| Direct TCP | 2 | 0.096 [0.093–0.103] | 0.088 [0.087–0.103] | 1.09× |
| Direct TCP | 4 | 0.196 [0.188–0.205] | 0.170 [0.164–0.181] | 1.15× |
| Direct TCP | 8 | 0.390 [0.381–0.405] | 0.326 [0.321–0.333] | 1.20× |
| Direct TCP | 30 | 1.538 [1.485–1.687] | 1.225 [1.207–1.451] | 1.26× |
| TCP + delay relay | 1 | 0.483 [0.473–0.509] | 0.504 [0.485–0.541] | 0.96× |
| TCP + delay relay | 2 | 0.962 [0.949–1.036] | 0.533 [0.504–0.551] | 1.80× |
| TCP + delay relay | 4 | 1.931 [1.916–1.977] | 0.615 [0.596–0.665] | 3.14× |
| TCP + delay relay | 8 | 3.923 [3.842–3.987] | 0.782 [0.769–0.793] | 5.02× |
| TCP + delay relay | 30 | 14.713 [14.626–14.879] | 1.748 [1.651–1.791] | 8.42× |
