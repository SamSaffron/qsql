# Benchmark results

2026-12-05, Intel(R) Core(TM) i9-14900K, Linux 7.3.6-arch1-1. Reproduce with `rake bench`.

Each runner answers the same question, reads every field once, and must return the same checksum.
`pg, hand-written` uses the pg gem directly with hand-prepared statements and reads rows as arrays;
it is the floor for anything built on pg.

### Ruby 3.4.13, YJIT on

PostgreSQL 18.7 over a Unix socket. pg 1.6.3, mini_sql 1.6.0, sequel 5.104.0, activerecord 8.1.4, sequel_pg 1.21.0.
Median of 15 rounds, microseconds per call (objects allocated per call).

| | one row by primary key | 30 topics and their tags | 1000 posts |
|---|---:|---:|---:|
| pg, hand-written | 9 (9) | 270 (226) | 649 (3008) |
| qsql | 9 (7) | 267 (205) | 746 (3003) |
| mini_sql, prepared | 11 (42) | 269 (304) | 740 (3058) |
| Sequel + sequel_pg | 15 (16) | 391 (612) | 819 (3064) |
| ActiveRecord, joins + pluck | 31 (127) | 637 (1259) | 1390 (7149) |
| ActiveRecord, models + preload | 22 (59) | 1090 (4064) | 2555 (12145) |

### Ruby 3.4.13, YJIT off

PostgreSQL 18.7 over a Unix socket. pg 1.6.3, mini_sql 1.6.0, sequel 5.104.0, activerecord 8.1.4, sequel_pg 1.21.0.
Median of 15 rounds, microseconds per call (objects allocated per call).

| | one row by primary key | 30 topics and their tags | 1000 posts |
|---|---:|---:|---:|
| pg, hand-written | 9 (9) | 261 (226) | 690 (3008) |
| qsql | 9 (7) | 272 (205) | 888 (3003) |
| mini_sql, prepared | 12 (41) | 295 (301) | 955 (3056) |
| Sequel + sequel_pg | 17 (16) | 459 (612) | 905 (3064) |
| ActiveRecord, joins + pluck | 79 (124) | 909 (1244) | 1871 (7147) |
| ActiveRecord, models + preload | 45 (59) | 2220 (4023) | 4352 (12143) |
