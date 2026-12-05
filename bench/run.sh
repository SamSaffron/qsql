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
  echo "Each runner answers the same question, reads every field once, and must return the same checksum."
  echo "\`pg, hand-written\` uses the pg gem directly with hand-prepared statements and reads rows as arrays;"
  echo "it is the floor for anything built on pg."
  echo
  bundle exec ruby --yjit bench/run.rb --seed
  echo
  bundle exec ruby --disable-yjit bench/run.rb
} > bench/RESULTS.md
cat bench/RESULTS.md
