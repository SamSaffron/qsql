#!/usr/bin/env bash
# Run the whole suite against a private, disposable PostgreSQL cluster.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-run}
case "$mode" in
  run|publish) export BENCH_QUICK=0 ;;
  smoke) export BENCH_QUICK=1 ;;
  *) echo "Usage: bench/run.sh [run|publish|smoke]" >&2; exit 2 ;;
esac

root=$(mktemp -d /tmp/qsql-bench.XXXXXX)
cleanup() {
  if [ -f "$root/data/postmaster.pid" ]; then
    pg_ctl -D "$root/data" -m fast -w stop >&2 || return
  fi
  rm -rf -- "$root"
}
trap cleanup EXIT

if [ "$mode" = publish ]; then
  # Pin Bundler to the checked lockfile for all benchmark subprocesses.
  export BUNDLE_FROZEN=true
  ruby bench/report.rb snapshot "$root"
  bundle check >&2
fi

for cmd in initdb pg_ctl createdb; do
  command -v "$cmd" >/dev/null || { echo "Put PostgreSQL's $cmd on PATH to run the benchmarks" >&2; exit 1; }
done

unset DATABASE_URL PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
export PGHOST="$root" PGPORT="${QSQL_BENCH_PORT:-$(ruby -rsocket -e 'TCPServer.open("127.0.0.1", 0) { |s| print s.local_address.ip_port }')}"
export PGUSER="$(id -un)" PGDATABASE=qsql PGCONNECT_TIMEOUT=5
if ! [[ "$PGPORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$PGPORT" -gt 65535 ]; then
  echo 'QSQL_BENCH_PORT must be between 1 and 65535' >&2
  exit 2
fi
export PGPASSWORD="$(ruby -rsecurerandom -e 'print SecureRandom.hex(24)')"
export QSQL_DIAGNOSTICS="${QSQL_DIAGNOSTICS:-0}"
printf '%s\n' "$PGPASSWORD" > "$root/password"
initdb -D "$root/data" --auth-local=trust --auth-host=scram-sha-256 --pwfile="$root/password" -U "$PGUSER" --no-locale --encoding=UTF8 > "$root/init.log" || { cat "$root/init.log" >&2; exit 1; }
rm "$root/password"
pg_ctl -D "$root/data" -w -o "-k $root -h 127.0.0.1 -p $PGPORT" -l "$root/postgres.log" start >/dev/null || { cat "$root/postgres.log" >&2; exit 1; }
createdb "$PGDATABASE"

# Use the same seeded data for the warm benchmark's second run and the application benchmarks.
yjit=(--disable-yjit)
if ruby --yjit -e 'exit(defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?)' 2>/dev/null; then
  yjit=(--yjit)
fi
run() {
  local output=$1 script=$2
  shift 2
  echo "Benchmark: $output" >&2
  bundle exec ruby "${yjit[@]}" "bench/$script.rb" --json "$@" > "$root/$output.json"
}
if [ "$mode" = smoke ]; then
  run forum run --seed
else
  ROUNDS="${ROUNDS:-15}" run forum run --seed
fi
parts=("$root/forum.json")
if [ "$mode" != smoke ] && [ "${yjit[0]}" = --yjit ]; then
  echo 'Benchmark: forum (YJIT off)' >&2
  ROUNDS="${ROUNDS:-15}" bundle exec ruby --disable-yjit bench/run.rb --json > "$root/forum-no-yjit.json"
  parts+=("$root/forum-no-yjit.json")
fi
for script in lifecycle rails overhead pipeline writes; do
  run "$script" "$script"
  parts+=("$root/$script.json")
done
mkdir -p tmp/bench
if [ "$mode" = publish ]; then
  parts=("$root" "${parts[@]}")
fi
bundle exec ruby bench/report.rb "$mode" "${parts[@]}"
