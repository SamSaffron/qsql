#!/usr/bin/env bash
# Runs the benchmark with YJIT on and off against a throwaway PostgreSQL and writes bench/RESULTS.md.
set -euo pipefail
cd "$(dirname "$0")/.."
eval "$(bin/pg start)"
trap 'bin/pg stop' EXIT
{
  echo "# Benchmark results"
  echo
  echo "$(date -u +%Y-%m-%d), $(lscpu | sed -n 's/^Model name: *//p'), $(uname -sr). Reproduce with \`rake bench\`."
  echo
  echo "Each runner answers the same three questions, reads every field once, and must return the same checksum."
  echo
  echo "- \`pg, hand-written\` uses the pg gem directly with hand-prepared statements and reads rows as arrays."
  echo "  It is the floor for anything built on pg with text results."
  echo "- \`qsql, tuples\` runs the same SQL through Qsql and also reads arrays."
  echo "- \`qsql\` and \`mini_sql\` build one object per row. \`qsql\` also builds the tag arrays on each topic;"
  echo "  the array runners only sum them."
  echo "- Sequel sends unprepared SQL, as it does by default. ActiveRecord decides for itself: here it prepared"
  echo "  the three model queries and sent the pluck and preload queries unprepared."
  echo "- The 1000-row query was chosen so its plan does not depend on the bind values."
  echo
  bundle exec ruby --yjit bench/run.rb --seed
  echo
  bundle exec ruby --disable-yjit bench/run.rb
} > bench/RESULTS.md
cat bench/RESULTS.md
