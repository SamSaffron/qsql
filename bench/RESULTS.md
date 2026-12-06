# Benchmark results

2026-12-06, Intel(R) Core(TM) i9-14900K, Linux 7.3.6-arch1-1. Reproduce with `rake bench`.

Each runner answers the same three questions, reads every field once, and must return the same checksum.

- `pg, hand-written` uses the pg gem directly with hand-prepared statements and reads rows as arrays.
  It is the floor for anything built on pg with text results.
- `qsql, tuples` runs the same SQL through Qsql and also reads arrays.
- `qsql` and `mini_sql` build one object per row. `qsql` also builds the tag arrays on each topic;
  the array runners only sum them.
- Sequel sends unprepared SQL, as it does by default. ActiveRecord decides for itself: here it prepared
  the three model queries and sent the pluck and preload queries unprepared.
- The 1000-row query was chosen so its plan does not depend on the bind values.

### Ruby 3.4.13, YJIT on

PostgreSQL 18.7 over a Unix socket. pg 1.6.3, mini_sql 1.6.0, sequel 5.104.0, activerecord 8.1.4, sequel_pg 1.21.0.
Median of 15 rounds, lowest to highest round in square brackets, microseconds per call. Objects allocated per call in round brackets.

| | one row by primary key | 30 topics and their tags | 1000 posts |
|---|---:|---:|---:|
| pg, hand-written | 9 [8–10] (9) | 272 [258–306] (226) | 640 [633–857] (3008) |
| qsql, tuples | 9 [8–12] (7) | 269 [261–283] (218) | 577 [565–614] (3003) |
| qsql | 9 [8–14] (6) | 263 [261–280] (205) | 653 [644–812] (3003) |
| mini_sql, prepared | 12 [11–12] (42) | 277 [271–324] (304) | 727 [721–843] (3058) |
| Sequel + sequel_pg | 15 [14–15] (16) | 400 [393–524] (620) | 799 [779–935] (3064) |
| ActiveRecord, joins + pluck | 31 [30–34] (127) | 703 [624–821] (1281) | 1291 [1267–1497] (7149) |
| ActiveRecord, models + preload | 20 [20–21] (59) | 1065 [1041–1232] (4064) | 2266 [2238–2671] (12145) |

### Ruby 3.4.13, YJIT off

PostgreSQL 18.7 over a Unix socket. pg 1.6.3, mini_sql 1.6.0, sequel 5.104.0, activerecord 8.1.4, sequel_pg 1.21.0.
Median of 15 rounds, lowest to highest round in square brackets, microseconds per call. Objects allocated per call in round brackets.

| | one row by primary key | 30 topics and their tags | 1000 posts |
|---|---:|---:|---:|
| pg, hand-written | 9 [9–10] (9) | 268 [254–296] (226) | 672 [643–868] (3008) |
| qsql, tuples | 9 [8–9] (7) | 270 [256–298] (218) | 600 [590–779] (3003) |
| qsql | 9 [9–10] (6) | 280 [259–303] (205) | 789 [767–976] (3003) |
| mini_sql, prepared | 12 [12–14] (41) | 283 [269–337] (301) | 949 [909–1275] (3056) |
| Sequel + sequel_pg | 16 [16–19] (16) | 488 [441–596] (620) | 905 [879–1100] (3064) |
| ActiveRecord, joins + pluck | 78 [78–82] (124) | 889 [872–1067] (1266) | 1830 [1781–2075] (7147) |
| ActiveRecord, models + preload | 45 [45–46] (59) | 2211 [2118–2457] (4023) | 4368 [4299–4495] (12143) |
