# qsql next benchmarks

Ruby 3.4.13 with YJIT, pg 1.6.3 with libpq 18.0.1, PostgreSQL 18.7. Intel Core i9-14900K, Linux 7.3.6-arch1-1. Timings are warm and exclude database setup and qsql compilation.

## Existing hot path

`PGDATABASE=qsql_dev ROUNDS=15 bundle exec ruby --yjit bench/run.rb --only qsql`, using the same `qsql_bench` data on a Unix socket. Paired rerun of the original `a024efe` and `next` with the same gems (including Active Record 8.1.4.1). Median before → after in µs/call; objects allocated per call are in parentheses and did not change.

| Runner | One row by primary key | 30 topics and their tags | 1,000 posts |
|---|---:|---:|---:|
| qsql, tuples | 8 → 9 (7) | 255 → 259 (218) | 538 → 524 (3,003) |
| qsql | 8 → 9 (6) | 265 → 256 (205) | 621 → 609 (3,003) |

The primary-key round ranges overlap (8–12 → 8–9 µs for tuples; 8–10 → 8–12 µs for rows); the whole-microsecond medians do not resolve the instrumentation cost. An earlier unpaired run measured 9 → 9 µs for both. The association and bulk changes also fall within the observed round spreads.

## Instrumentation and result shaping

`DATABASE_URL=postgres:///qsql_dev bundle exec ruby --yjit bench/overhead.rb`. Both dispatch arms use the same warmed statement and preallocated PG result with a stubbed transport; the control has the same warmed dispatch but no subscriber check. 11 rounds of 2 million calls. Median **155.7 → 163.1 ns/call (+7.4 ns)** with no subscribers and no extra allocations. No event or clock read without a subscriber. The microbenchmark's one object/call is shared by both arms (stub dispatch).

The shaping comparisons execute real SQL over the Unix socket: 11 rounds of 1,000 calls with matched results. The keyed readers build the Hash as they decode, without an intermediate row array. The empty-list shortcut allocates a fresh result but does not send SQL after compilation.

| Case | Before µs/call (objects) | After µs/call (objects) |
|---|---:|---:|
| Index 1,000 rows | 267.25 (1,005) | 242.49 (1,003) |
| Group 1,000 rows | 267.12 (1,035) | 242.51 (1,033) |
| Empty array | 7.08 (6) | 0.07 (2) |

## Independent reads in a pipeline

```sh
DATABASE_URL=postgres:///qsql_dev PGHOST=/run/postgresql RTT_MS=0.3 \
  bundle exec ruby --yjit bench/pipeline.rb
```

The benchmark uses a temporary table with 8,192 topics and 30 attribute sets. Each statement fetches the same 30 indexed topic IDs with `= ANY(:ids)` but reads a different attribute set. The checksum covers every decoded value, and all arms must agree. 40 warm-up batches and seven rotating rounds of 40 batches per arm. Median [min–max] in **ms per batch**; N is the number of statements per batch.

The TCP relay uses loopback and delays traffic by **0.150 ms per direction**, **0.300 ms injected RTT**. Median `SELECT 1` was 0.025 ms over direct TCP and 0.460 ms through the relay; the difference includes scheduling and forwarding overhead and is not a network RTT measurement.

| Transport | N | Prepared sequential | Prepared pipeline | Unnamed sequential | Unnamed pipeline |
|---|---:|---:|---:|---:|---:|
| Unix | 8 | 0.268 [0.261–0.273] | 0.215 [0.214–0.216] | 0.383 [0.380–0.391] | 0.327 [0.325–0.348] |
| Unix | 30 | 2.833 [2.745–2.922] | 2.594 [2.562–2.633] | 3.307 [3.208–3.410] | 3.098 [3.057–3.123] |
| TCP + proxy | 8 | 3.613 [3.580–3.798] | 0.646 [0.638–0.653] | 3.756 [3.737–3.848] | 0.771 [0.760–0.784] |
| TCP + proxy | 30 | 15.619 [15.429–16.150] | 3.045 [2.993–3.491] | 16.314 [16.182–16.756] | 3.545 [3.469–3.782] |
