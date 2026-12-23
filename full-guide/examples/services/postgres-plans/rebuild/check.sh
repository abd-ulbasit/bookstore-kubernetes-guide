#!/usr/bin/env bash
# Check a fix for the fifth slow query. Usage: check.sh [DIR], where DIR holds
# fix.sql (indexes, or nothing) and query.sql (one SELECT). DIR defaults to the
# directory of this script. It passes when the query returns the same rows as
# slow.sql and reads at most MAX_BLOCKS buffers. Buffers, not milliseconds: they
# do not change with how busy the machine is.
#
# Everything runs in one transaction that is rolled back, so the database is left
# as it was. It runs as a superuser against the lab's own throwaway database.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dir=${1:-$here}
MAX_BLOCKS=1000
PSQL=${PSQL:-docker exec -i -u 70 p20-03-db psql -U postgres -d shop}

strip() { sed -e '/^[[:space:]]*--/d' "$1" | sed -e '$ s/;[[:space:]]*$//'; }

out=$({
  echo 'BEGIN;'
  echo 'CREATE TEMP TABLE want AS'
  strip "$here/slow.sql"
  echo ';'
  cat "$dir/fix.sql"
  echo ';'
  echo 'CREATE TEMP TABLE got AS'
  strip "$dir/query.sql"
  echo ';'
  echo "SELECT 'differences=' || count(*) FROM ((TABLE want EXCEPT ALL TABLE got) UNION ALL (TABLE got EXCEPT ALL TABLE want)) d;"
  echo 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)'
  strip "$dir/query.sql"
  echo ';'
  echo 'ROLLBACK;'
} | $PSQL -X -q -At -v ON_ERROR_STOP=1) || { echo "FAIL: the SQL did not run"; exit 1; }

differences=$(printf '%s\n' "$out" | sed -n 's/^differences=//p')
# The first counters in the JSON belong to the top node, which includes its children.
hit=$(printf '%s\n' "$out" | sed -n 's/.*"Shared Hit Blocks": \([0-9]*\).*/\1/p' | sed -n 1p)
read_=$(printf '%s\n' "$out" | sed -n 's/.*"Shared Read Blocks": \([0-9]*\).*/\1/p' | sed -n 1p)
[ -n "$differences" ] && [ -n "$hit" ] && [ -n "$read_" ] || { echo "FAIL: could not read the result"; exit 1; }
blocks=$((hit + read_))

echo "rows that differ from slow.sql: $differences; buffers: $blocks (limit $MAX_BLOCKS)"
if [ "$differences" = 0 ] && [ "$blocks" -le "$MAX_BLOCKS" ]; then
  echo PASS
else
  echo FAIL
  exit 1
fi
