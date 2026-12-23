#!/usr/bin/env bash
# Check a stock transfer. Usage: check.sh [DIR], where DIR holds transfer.sql
# (default: the directory of this script). It makes 1600 calls from 16 sessions,
# many of them repeats and in opposite directions, and then audits the tables.
# A call that ends in a deadlock or a serialization failure is run again, five
# times at most; one that still fails counts against you.
#
# It writes only the schema "rebuild" of the lab's own throwaway database.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dir=${1:-$here}
DB=${DB:-p20-02-db}
sql() { docker exec -i -u 70 "$DB" psql -X -q -At -v ON_ERROR_STOP=1 -U postgres -d stock "$@"; }

sql < "$here/schema.sql" >/dev/null
sql < "$dir/transfer.sql" >/dev/null || { echo "FAIL: the SQL did not load"; exit 1; }

# The contract, one call at a time: the three answers, and one copy of book 1
# that moved from east to west. The ids 0 and -1 are outside the load's range.
got=$(sql -c "SELECT rebuild.transfer(0, 1, 'east', 'west', 1)" \
  -c "SELECT rebuild.transfer(0, 1, 'east', 'west', 1)" \
  -c "SELECT rebuild.transfer(-1, 1, 'east', 'west', 100000)" \
  -c "SELECT string_agg(qty::text, ' ' ORDER BY warehouse) FROM rebuild.warehouse_stock WHERE book = 1" |
  paste -sd' ' -) || got=error
[ "$got" = "done repeat insufficient 499 501" ] ||
  { echo "FAIL: the three answers and the stock of book 1 were: $got"; exit 1; }

# One request id always means the same transfer, so a repeat is a true repeat.
docker exec -i -u 70 "$DB" sh -c 'cat > /tmp/transfer.pgbench' <<'PGBENCH'
\set r random(1, 1200)
\set book 1 + :r % 3
\set east (:r / 3) % 2
\set qty 1 + :r % 4
SELECT rebuild.transfer(:r, :book, CASE :east WHEN 1 THEN 'east' ELSE 'west' END, CASE :east WHEN 1 THEN 'west' ELSE 'east' END, :qty);
PGBENCH
# deadlock_timeout is how long a session waits before PostgreSQL looks for a
# deadlock. 1 s by default; shortened here so a bad answer fails in seconds.
report=$(docker exec -u 70 -e PGOPTIONS='-c deadlock_timeout=20ms' "$DB" pgbench -n -U postgres -f /tmp/transfer.pgbench -c 16 -j 4 -t 100 \
  --max-tries=5 --random-seed=20 --failures-detailed stock 2>&1) || true
printf '%s\n' "$report" | grep -E 'transactions actually|failed transactions|retried|deadlock|serialization' || true
failed=$(printf '%s\n' "$report" | sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p')
processed=$(printf '%s\n' "$report" | sed -n 's|^number of transactions actually processed: \([0-9]*\)/.*|\1|p')

read -r twice wrong <<<"$(sql -F ' ' <<'AUDIT'
WITH moved AS (
  SELECT dst AS warehouse, book, sum(qty) AS n FROM rebuild.transfers GROUP BY 1, 2
  UNION ALL
  SELECT src, book, -sum(qty) FROM rebuild.transfers GROUP BY 1, 2
), expected AS (
  SELECT warehouse, book, 500 + coalesce(sum(n), 0) AS qty
  FROM rebuild.warehouse_stock LEFT JOIN moved USING (warehouse, book) GROUP BY 1, 2
)
SELECT
  (SELECT count(*) - count(DISTINCT request_id) FROM rebuild.transfers),
  (SELECT count(*) FROM rebuild.warehouse_stock s JOIN expected e USING (warehouse, book) WHERE s.qty <> e.qty);
AUDIT
)"
[ -n "$failed" ] && [ -n "$processed" ] && [ -n "$twice" ] && [ -n "$wrong" ] || { echo "FAIL: could not read the result"; exit 1; }
echo "calls that ran: $processed of 1600; calls that failed: $failed; requests applied twice: $twice; stock rows that do not match the transfers: $wrong"
if [ "$processed" = 1600 ] && [ "$failed" = 0 ] && [ "$twice" = 0 ] && [ "$wrong" = 0 ]; then
  echo PASS
else
  echo FAIL
  exit 1
fi
