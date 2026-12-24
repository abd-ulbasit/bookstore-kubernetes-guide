#!/usr/bin/env bash
# Chapter 20.03: PostgreSQL for the person who writes the queries. Tier A, with
# no cluster: PostgreSQL 16 and a Go program run as containers on your machine.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote one.
# It creates a container p20-03-db, a volume p20-03-data, an internal network
# p20-03-net (no route out, no published port) and an image p20-03-plans, and
# removes all four on exit. LAB_KEEP=1 keeps them for the rebuild exercise.
# Nothing reaches a cloud. It needs docker, openssl and about 5 GB of disk. The
# two images are pinned by digest; Go modules are verified against go.sum.
#
# What it shows:
#   1  the database and its settings, the data, two roles that are not superusers
#   2  reading a plan; EXPLAIN ANALYZE runs the statement
#   3  pg_stat_statements: total time, not the slowest call
#   4  case 1, deep OFFSET paging against a cursor on the key
#   5  case 2, composite, partial and covering indexes, and their write cost
#   6  case 3, statistics after a bulk load, and correlated columns
#   7  case 4, dead rows behind an old transaction; autovacuum for one table
#   8  one slow statement and a Go pool of 8 connections
#   9  what statement text gives away
#  10  the fifth slow query, checked by rebuild/check.sh
#  11  footprint
#
# Steps labelled deliberate fail or misbehave on purpose. Nothing is insecure on
# purpose. The server runs with synchronous_commit=off because the data is
# thrown away; do not copy that. Timings are from one machine: compare the
# before and after of one run, not one run with another.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

PG=postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
DB=p20-03-db NET=p20-03-net VOL=p20-03-data IMG=p20-03-plans

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/services/postgres-plans"
[ -f "$SRC/seed.sql" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v openssl >/dev/null 2>&1 || { echo "openssl is not installed" >&2; exit 2; }
for o in "$DB" "$NET" "$VOL"; do
  docker inspect "$o" >/dev/null 2>&1 && { echo "refusing to run: $o already exists; remove it first" >&2; exit 2; }
done

work=$(mktemp -d) || exit 1
cleanup() {
  exec 3>&- 2>/dev/null
  if [ "${LAB_KEEP:-0}" = 1 ]; then
    echo "kept: remove with: docker rm -f $DB; docker volume rm $VOL; docker network rm $NET; docker rmi $IMG"
  else
    docker rm -f "$DB" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker rmi "$IMG" >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# psql inside the database container, over its local socket. as ROLE opens a
# session as that role; sql ROLE STATEMENT... runs statements one after another.
as() { docker exec -i -u 70 "$DB" psql -X -q -U "$1" -d shop "${@:2}"; }
sql() { local role=$1; shift; printf '%s;\n' "$@" | as "$role" 2>&1; }
# plan SQL: the plan PostgreSQL ran, with actual rows and buffers.
plan() { sql app "EXPLAIN (ANALYZE, BUFFERS) $1"; }
# spread SQL: one warm-up run, then the execution time of three more.
spread() {
  local i t all=""
  for i in 0 1 2 3; do
    t=$(sql app "EXPLAIN (ANALYZE, TIMING OFF) $1" | sed -n 's/.*Execution Time: \([0-9.]*\) ms.*/\1/p')
    [ "$i" = 0 ] || all="$all $t"
  done
  # shellcheck disable=SC2086
  printf '%s\n' $all | sort -n | awk '{v[NR]=$1} END {printf "execution time, 3 runs: min %s ms, median %s ms, max %s ms\n", v[1], v[2], v[3]}'
}
# bench FILE ARGS...: pgbench in the container, running the script read from stdin.
bench() {
  local f=$1; shift
  docker exec -i -u 70 "$DB" sh -c "cat > /tmp/$f"
  docker exec -u 70 "$DB" pgbench -n -U postgres -f "/tmp/$f" "$@" shop 2>&1
}

echo '## step 1: PostgreSQL 16 in a locked-down container, with the settings the plans depend on'
PGPASSWORD=$(openssl rand -hex 16) POSTGRES_PASSWORD=$(openssl rand -hex 16)
export PGPASSWORD POSTGRES_PASSWORD
docker pull -q "$PG" >/dev/null || fail "could not pull the PostgreSQL image"
docker network create --internal "$NET" >/dev/null || fail "no network"
docker run -d --name "$DB" --network "$NET" --user 70:70 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --tmpfs /tmp --tmpfs /var/run/postgresql:uid=70,gid=70 \
  --memory 1536m --shm-size 256m -v "$VOL":/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD -e POSTGRES_DB=shop "$PG" \
  -c shared_buffers=256MB -c effective_cache_size=1GB -c work_mem=4MB \
  -c random_page_cost=1.1 -c default_statistics_target=100 -c jit=off \
  -c max_parallel_workers_per_gather=0 -c max_wal_size=2GB -c autovacuum_naptime=5s \
  -c synchronous_commit=off -c track_io_timing=on \
  -c shared_preload_libraries=pg_stat_statements >/dev/null || fail "the database did not start"
# The first start initialises the data on the socket only; TCP means it is done.
for _ in $(seq 1 60); do docker exec "$DB" pg_isready -q -h 127.0.0.1 && break; sleep 2; done
docker exec "$DB" pg_isready -q -h 127.0.0.1 || { docker logs "$DB" 2>&1 | tail -20; fail "database not ready"; }

run <<'CMD'
sql postgres "SELECT version()"
sql postgres "SELECT name, setting, unit FROM pg_settings WHERE name IN ('shared_buffers','effective_cache_size','work_mem','random_page_cost','default_statistics_target','jit','max_parallel_workers_per_gather','autovacuum_naptime','synchronous_commit') ORDER BY name"
CMD

echo '## step 2: the data, generated in the database, and the two roles'
as postgres -v ON_ERROR_STOP=1 < "$SRC/seed.sql" || fail "seed.sql"
docker exec -i -u 70 -e PGPASSWORD "$DB" psql -X -q -U postgres -d shop -v ON_ERROR_STOP=1 < "$SRC/roles.sql" || fail "roles.sql"
run <<'CMD'
sql app "SELECT relname, reltuples::bigint AS rows_estimate, pg_size_pretty(pg_total_relation_size(oid)) AS size FROM pg_class WHERE relname IN ('books','orders','inventory') ORDER BY relname" "SELECT pg_size_pretty(pg_database_size('shop')) AS database"
sql postgres "SELECT rolname, rolsuper, rolcanlogin FROM pg_roles WHERE rolname IN ('app','plan_reader') ORDER BY 1"
CMD

echo '## step 3: read a plan from the inside out'
run <<'CMD'
plan "SELECT b.title, i.qty FROM inventory i JOIN books b ON b.id = 'book-' || to_char(i.book_no, 'FM0000000') WHERE i.book_no <= 3"
CMD

echo '## step 4: EXPLAIN ANALYZE runs the statement. Deliberate: a write without a rollback'
run <<'CMD'
sql app "SELECT total_cents FROM orders WHERE id = 1"
sql app "EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET total_cents = total_cents + 500 WHERE id = 1"
sql app "SELECT total_cents FROM orders WHERE id = 1"
CMD
echo '## step 5: the same inside BEGIN and ROLLBACK leaves the row, but not everything'
run <<'CMD'
sql app "BEGIN" "EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) UPDATE orders SET total_cents = total_cents + 500 WHERE id = 1" "ROLLBACK" "SELECT total_cents FROM orders WHERE id = 1"
sql postgres "SELECT last_value FROM orders_id_seq"
sql app "BEGIN" "EXPLAIN (ANALYZE, COSTS OFF) INSERT INTO orders (customer_id, status, created_at, total_cents, note) VALUES (1, 'paid', now(), 1, 'x')" "ROLLBACK"
sql postgres "SELECT last_value FROM orders_id_seq"
CMD

echo '## step 6: find the costly statement by total time, not by the slowest call'
sql postgres "SELECT pg_stat_statements_reset()" >/dev/null
echo 'For 20 seconds four clients mix a book by key, very often, with a customer order count, often. A fifth runs a report twice.'
cat > "$work/point.sql" <<'SQL'
\set n random(1, 2000000)
SELECT title FROM books WHERE id = 'book-' || lpad(:n::text, 7, '0');
SQL
cat > "$work/customer.sql" <<'SQL'
\set c random(1, 100000)
SELECT count(*) FROM orders WHERE customer_id = :c;
SQL
cat > "$work/report.sql" <<'SQL'
SELECT status, count(DISTINCT customer_id), sum(total_cents) FROM orders GROUP BY status;
SQL
for f in point customer report; do docker exec -i -u 70 "$DB" sh -c "cat > /tmp/$f.sql" < "$work/$f.sql"; done
# The report has its own client and a fixed count. As a third weight in the mix (1 in 5061) it was
# drawn about twice in a run, and not at all in about one run in seven.
docker exec -u 70 "$DB" pgbench -n -U app -c 1 -t 2 -f /tmp/report.sql shop >"$work/report.out" 2>&1 &
report_pid=$!
docker exec -u 70 "$DB" pgbench -n -U app -c 4 -j 2 -T 20 \
  -f /tmp/point.sql@5000 -f /tmp/customer.sql@60 shop >"$work/pgbench.out" 2>&1 || cat "$work/pgbench.out"
wait "$report_pid" || cat "$work/report.out"
run <<'CMD'
sql plan_reader "SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time::numeric, 2) AS mean_ms, round(max_exec_time) AS max_ms, left(query, 62) AS query FROM pg_stat_statements WHERE query LIKE 'SELECT%FROM %' ORDER BY max_exec_time DESC LIMIT 3"
sql plan_reader "SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time::numeric, 2) AS mean_ms, round(max_exec_time) AS max_ms, left(query, 62) AS query FROM pg_stat_statements WHERE query LIKE 'SELECT%FROM %' ORDER BY total_exec_time DESC LIMIT 3"
CMD

echo '## step 7: case 1, deep paging. Before running: predict how page 1 and OFFSET 1900000 compare'
run <<'CMD'
plan "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 0"
plan "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 1900000"
spread "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 0"
spread "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 1900000"
CMD
echo '## step 8: the fix, a cursor on the key. Before running: predict the buffers'
run <<'CMD'
plan "SELECT id, title, author, isbn FROM books WHERE id > 'book-1900000' ORDER BY id LIMIT 50"
spread "SELECT id, title, author, isbn FROM books WHERE id > 'book-1900000' ORDER BY id LIMIT 50"
CMD

echo '## step 9: the same two through pgx, from a Go program built and tested with the race detector'
docker build -q -t "$IMG" "$SRC" >"$work/build.log" 2>&1 || { tail -30 "$work/build.log"; fail "the Go build failed"; }
sql postgres "CREATE DATABASE plans_test OWNER app" >/dev/null
# The client runs on the internal network as an unprivileged user with a read-only filesystem.
client() {
  docker run --rm --network "$NET" --read-only --tmpfs /tmp --cap-drop ALL \
    --security-opt no-new-privileges --memory 1g -e PGPASSWORD \
    -e PLANS_TEST_DSN="postgres://app@$DB:5432/plans_test?sslmode=disable" "$IMG" "$@"
}
DSN="postgres://app@$DB:5432/shop?sslmode=disable&application_name=plans"
run <<'CMD'
client plans.test -test.v 2>&1 | grep -E '^(=== RUN|--- |    ---|PASS|FAIL|ok)|_test.go' | grep -v '^=== RUN'
client plans -dsn "$DSN" page
CMD

echo '## step 10: case 2, the latest paid orders of one customer, with no useful index. Predict the node types'
LATEST="SELECT id, created_at, total_cents FROM orders WHERE customer_id = 1234 AND status = 'paid' ORDER BY created_at DESC LIMIT 20"
echo "LATEST=\"$LATEST\""
run <<'CMD'
plan "$LATEST"
spread "$LATEST"
CMD
echo '## step 11: an index with the sort column first. Predict: better or not?'
run <<'CMD'
sql postgres "CREATE INDEX orders_created_customer ON orders (created_at, customer_id)"
plan "$LATEST"
spread "$LATEST"
CMD
echo '## step 12: equality columns first, then the sort column'
run <<'CMD'
sql postgres "DROP INDEX orders_created_customer" "CREATE INDEX orders_customer_status_created ON orders (customer_id, status, created_at DESC)"
plan "$LATEST"
spread "$LATEST"
CMD

echo '## step 13: a partial index for the 1 percent of orders that are pending'
PENDING="SELECT id, customer_id, created_at FROM orders WHERE status = 'pending' ORDER BY created_at LIMIT 50"
echo "PENDING=\"$PENDING\""
run <<'CMD'
plan "$PENDING"
spread "$PENDING"
sql postgres "CREATE INDEX orders_pending_created ON orders (created_at) WHERE status = 'pending'" "CREATE INDEX orders_status_created ON orders (status, created_at)"
sql postgres "SELECT indexrelname, pg_size_pretty(pg_relation_size(indexrelid)) AS size FROM pg_stat_user_indexes WHERE relname = 'orders' ORDER BY pg_relation_size(indexrelid) DESC"
sql postgres "DROP INDEX orders_status_created"
plan "$PENDING"
spread "$PENDING"
CMD

echo '## step 14: a covering index for a total over the 100000 orders of customer 42'
TOTAL="SELECT count(*), sum(total_cents) FROM orders WHERE customer_id = 42"
echo "TOTAL=\"$TOTAL\""
run <<'CMD'
plan "$TOTAL"
spread "$TOTAL"
sql postgres "CREATE INDEX orders_customer_total ON orders (customer_id) INCLUDE (total_cents)" "VACUUM orders"
plan "$TOTAL"
spread "$TOTAL"
CMD
echo '## step 15: an index-only scan reads the heap for pages the visibility map does not mark'
run <<'CMD'
sql postgres "ALTER TABLE orders SET (autovacuum_enabled = false)"
sql app "UPDATE orders SET note = note || ' (seen)' WHERE customer_id = 42"
plan "$TOTAL"
sql postgres "VACUUM orders"
plan "$TOTAL"
sql postgres "ALTER TABLE orders RESET (autovacuum_enabled)"
CMD

echo '## step 16: what the indexes cost on write: 40000 inserts, then the same updates, three times each'
# A million-row copy, so both forms start from the same rows. WAL is the measure
# that depends least on how busy the machine is. The first change to a page after
# a checkpoint writes the whole page to WAL, so both cases are measured.
# Autovacuum is off on the two copies so that only the statements write WAL.
sql postgres "CREATE TABLE orders_plain (LIKE orders INCLUDING DEFAULTS INCLUDING IDENTITY)" \
  "INSERT INTO orders_plain OVERRIDING SYSTEM VALUE SELECT * FROM orders WHERE id <= 1000000" \
  "ALTER TABLE orders_plain ALTER id RESTART WITH 10000000" "ALTER TABLE orders_plain ADD PRIMARY KEY (id)" \
  "CREATE TABLE orders_indexed (LIKE orders_plain INCLUDING DEFAULTS INCLUDING IDENTITY INCLUDING INDEXES)" \
  "INSERT INTO orders_indexed OVERRIDING SYSTEM VALUE SELECT * FROM orders_plain" \
  "ALTER TABLE orders_indexed ALTER id RESTART WITH 10000000" \
  "CREATE INDEX ON orders_indexed (customer_id, status, created_at DESC)" \
  "CREATE INDEX ON orders_indexed (created_at) WHERE status = 'pending'" \
  "CREATE INDEX ON orders_indexed (customer_id) INCLUDE (total_cents)" \
  "ALTER TABLE orders_plain SET (autovacuum_enabled = false)" \
  "ALTER TABLE orders_indexed SET (autovacuum_enabled = false)" \
  "VACUUM ANALYZE orders_plain, orders_indexed" >/dev/null
# write_cost TABLE STATEMENT [between]: WAL and full-page images per transaction
# over 40000 transactions, three runs. Each run starts right after a CHECKPOINT.
# With "between": one CHECKPOINT, one run that is not counted, then three runs
# with no CHECKPOINT of their own.
write_cost() {
  local table=$1 stmt=$2 mode=${3:-} i before images wal fpi tps
  local load='\\set c random(1, 100000)\n\\set n random(1, 1000000)\n%s;\n'
  if [ "$mode" = between ]; then
    sql postgres "CHECKPOINT" >/dev/null
    printf "$load" "${stmt//TABLE/$table}" | bench write.sql -c 4 -j 2 -t 10000 >/dev/null
  fi
  for i in 1 2 3; do
    [ "$mode" = between ] || sql postgres "CHECKPOINT" >/dev/null
    sleep 1 # the last run's backends report their counters as they exit
    before=$(printf 'SELECT pg_current_wal_insert_lsn();\n' | as postgres -At)
    images=$(printf 'SELECT wal_fpi FROM pg_stat_wal;\n' | as postgres -At)
    tps=$(printf "$load" "${stmt//TABLE/$table}" |
      bench write.sql -c 4 -j 2 -t 10000 | sed -n 's/^tps = \([0-9]*\).*/\1/p')
    sleep 1
    wal=$(printf "SELECT round(pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '%s') / 40000);\n" "$before" | as postgres -At)
    fpi=$(printf 'SELECT wal_fpi - %s FROM pg_stat_wal;\n' "$images" | as postgres -At)
    echo "$table run $i: $wal bytes of WAL per transaction, $fpi full-page images, $tps tps"
  done
}
INSERT="INSERT INTO TABLE (customer_id, status, created_at, total_cents, note) VALUES (:c, 'pending', now(), 100, 'load')"
echo "INSERT=\"$INSERT\""
UPDATE="UPDATE TABLE SET status = 'paid', total_cents = total_cents + 1 WHERE id = :n"
echo "UPDATE=\"$UPDATE\""
run <<'CMD'
write_cost orders_plain "$INSERT"
write_cost orders_indexed "$INSERT"
write_cost orders_plain "$UPDATE"
write_cost orders_indexed "$UPDATE"
sql postgres "SELECT relname, n_tup_upd AS updates, n_tup_hot_upd AS hot_updates, pg_size_pretty(pg_indexes_size(relid)) AS indexes FROM pg_stat_user_tables WHERE relname LIKE 'orders\_%' ORDER BY 1"
CMD
echo 'The same four again, between checkpoints.'
run <<'CMD'
write_cost orders_plain "$INSERT" between
write_cost orders_indexed "$INSERT" between
write_cost orders_plain "$UPDATE" between
write_cost orders_indexed "$UPDATE" between
CMD
sql postgres "DROP TABLE orders_plain, orders_indexed" >/dev/null

echo '## step 17: case 3, a bulk load the statistics have not seen. Autovacuum is off for these two tables to hold the moment still'
sql postgres "CREATE TABLE shipments (order_no int NOT NULL, batch int NOT NULL) WITH (autovacuum_enabled = false)" \
  "CREATE TABLE scans (order_no int NOT NULL, batch int NOT NULL) WITH (autovacuum_enabled = false)" \
  "INSERT INTO shipments SELECT g, 1 + g % 30 FROM generate_series(1, 300000) g" \
  "INSERT INTO scans SELECT g, 1 + g % 30 FROM generate_series(1, 300000) g" \
  "ANALYZE shipments, scans" \
  "INSERT INTO shipments SELECT g, 31 FROM generate_series(300001, 302000) g" \
  "INSERT INTO scans SELECT g, 31 FROM generate_series(300001, 302000) g" \
  "GRANT SELECT ON shipments, scans TO app" >/dev/null
JOIN="SELECT count(*) FROM shipments s JOIN scans c ON c.order_no = s.order_no WHERE s.batch = 31 AND c.batch = 31"
echo "JOIN=\"$JOIN\""
echo 'Predict: how many rows will the planner expect from batch 31, and what join will it pick?'
run <<'CMD'
plan "$JOIN"
spread "$JOIN"
sql postgres "ANALYZE shipments, scans"
plan "$JOIN"
spread "$JOIN"
CMD

echo '## step 18: two columns that are not independent'
sql postgres "CREATE TABLE addresses (country text NOT NULL, city text NOT NULL)" \
  "INSERT INTO addresses SELECT 'country-' || (g % 100) % 20, 'city-' || g % 100 FROM generate_series(1, 1000000) g" \
  "GRANT SELECT ON addresses TO app" "ANALYZE addresses" >/dev/null
CITY="SELECT * FROM addresses WHERE country = 'country-7' AND city = 'city-47'"
echo "CITY=\"$CITY\""
echo 'Predict: the planner multiplies the two selectivities. By what factor is it wrong?'
run <<'CMD'
sql app "EXPLAIN (ANALYZE, TIMING OFF) $CITY"
sql postgres "CREATE STATISTICS addresses_city_country (dependencies, mcv) ON country, city FROM addresses" "ANALYZE addresses"
sql app "EXPLAIN (ANALYZE, TIMING OFF) $CITY"
CMD

echo '## step 19: case 4, an old transaction and a hot table. Deliberate: a report that stays open'
READ_ALL="SELECT sum(qty) FROM inventory"
echo "READ_ALL=\"$READ_ALL\""
ONE="SELECT qty FROM inventory WHERE book_no = 500"
echo "ONE=\"$ONE\""
SIZE="SELECT pg_size_pretty(pg_table_size('inventory')) AS table_size, pg_size_pretty(pg_indexes_size('inventory')) AS index_size"
echo "SIZE=\"$SIZE\""
run <<'CMD'
sql app "$SIZE"
spread "$READ_ALL"
plan "$ONE"
CMD
# Two sessions sit idle inside a transaction. Only the first holds a snapshot.
mkfifo "$work/hold" "$work/idle"
as app <"$work/hold" >/dev/null 2>&1 & holder=$!
exec 3>"$work/hold"
printf "SET application_name = 'nightly-report';\nBEGIN ISOLATION LEVEL REPEATABLE READ;\nSELECT count(*) FROM inventory;\n" >&3
as app <"$work/idle" >/dev/null 2>&1 3>&- & idler=$!
exec 4>"$work/idle"
printf "SET application_name = 'idle-read-committed';\nBEGIN;\nSELECT count(*) FROM inventory;\n" >&4
sleep 3
CHURN='\set n random(1, 100000)
UPDATE inventory SET qty = qty + 1 WHERE book_no = :n;'
printf 'CHURN is the pgbench script:\n%s\n' "$CHURN"
run <<'CMD'
printf '%s\n' "$CHURN" | bench churn.sql -U app -c 4 -j 2 -t 100000 | grep -E 'transactions actually|^tps'
sql postgres "VACUUM (VERBOSE) inventory" | grep -E 'tuples:|removable cutoff' | head -2   # the table; its TOAST table follows
sql app "$SIZE"
spread "$READ_ALL"
plan "$ONE"
CMD
echo '## step 20: find who holds the rows back'
run <<'CMD'
sql plan_reader "SELECT application_name, state, age(backend_xmin) AS xmin_age, age(backend_xid) AS xid_age, date_trunc('second', now() - xact_start) AS open_for FROM pg_stat_activity WHERE datname = 'shop' AND xact_start IS NOT NULL AND pid <> pg_backend_pid() ORDER BY greatest(age(backend_xmin), age(backend_xid)) DESC NULLS LAST"
sql postgres "SELECT (SELECT count(*) FROM pg_prepared_xacts) AS prepared_transactions, (SELECT count(*) FROM pg_replication_slots) AS replication_slots"
sql postgres "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'nightly-report'"
sql postgres "VACUUM (VERBOSE) inventory" | grep -E 'tuples:|removable cutoff' | head -2   # the table; its TOAST table follows
sql app "$SIZE"
spread "$READ_ALL"
CMD
exec 3>&- 4>&-
wait "$holder" "$idler" 2>/dev/null
echo '## step 21: plain VACUUM leaves the file its size; the space is reused. Rewriting it takes an exclusive lock'
run <<'CMD'
sql postgres "VACUUM FULL inventory" "ANALYZE inventory"
sql app "$SIZE"
spread "$READ_ALL"
CMD

echo '## step 22: autovacuum settings for one hot table: 10000 updates, default thresholds, then lower ones'
STATS="SELECT n_dead_tup, autovacuum_count FROM pg_stat_user_tables WHERE relname = 'inventory'"
echo "STATS=\"$STATS\""
sql postgres "SELECT pg_stat_reset_single_table_counters('inventory'::regclass)" >/dev/null
churn_small() { printf '%s\n' "$CHURN" | bench churn.sql -U app -c 2 -t 5000 >/dev/null; sleep 15; sql postgres "$STATS"; }
run <<'CMD'
sql postgres "$STATS"
churn_small
sql postgres "ALTER TABLE inventory SET (autovacuum_vacuum_scale_factor = 0.01, autovacuum_vacuum_threshold = 1000)"
churn_small
CMD

echo '## step 23: one slow statement and a Go pool of 8 connections. Predict what a lookup by key does'
client plans -dsn "$DSN" pool >"$work/pool.out" 2>&1 &
pool_job=$!
# Wait for the second phase: all 8 connections busy with the slow statement.
for _ in $(seq 1 120); do
  n=$(printf "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'plans' AND state = 'active' AND query LIKE 'SELECT pg_sleep%%';\n" | as postgres -At)
  [ "${n:-0}" -ge 8 ] && break
  sleep 0.5
done
echo 'While the pool is full, ask the server itself:'
run <<'CMD'
sql plan_reader "SELECT state, wait_event, count(*), left(query, 30) AS query FROM pg_stat_activity WHERE application_name = 'plans' GROUP BY 1, 2, 4 ORDER BY 3 DESC"
sql app "SHOW max_connections"
printf '\\timing on\nSELECT title FROM books WHERE id = %s;\n' "'book-0000001'" | as app
docker stats --no-stream --format '{{.Name}} cpu {{.CPUPerc}}' p20-03-db
CMD
wait "$pool_job"
run <<'CMD'
cat "$work/pool.out"
CMD

echo '## step 24: statement_timeout as a guard. Deliberate: a report that is cancelled'
run <<'CMD'
sql plan_reader "SHOW statement_timeout" "SELECT pg_sleep(6)"
sql plan_reader "SET statement_timeout = 0" "SELECT pg_sleep(6)" "SELECT 'finished: the role setting was only a default' AS result"
CMD

echo '## step 25: what the plan reader may not do. Deliberate: two refusals'
run <<'CMD'
sql plan_reader "EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET total_cents = 0 WHERE id = 1"
sql plan_reader "SELECT pg_read_file('PG_VERSION')"
CMD

echo '## step 26: statement text can hold data. The value below is invented'
sql postgres "SELECT pg_stat_statements_reset()" >/dev/null
run <<'CMD'
sql app "SELECT count(*) FROM orders WHERE id = 1 AND note = 'patient 17 has diabetes'"
sql app "SELECT /* for patient 17, diabetes */ count(*) FROM books WHERE id = 'book-0000001'"
sql app "SET app.reason = 'patient 17 has diabetes'"
sql plan_reader "SELECT query FROM pg_stat_statements WHERE query ~ '(note =|patient|app.reason)' AND query !~ 'pg_stat' ORDER BY query"
CMD

echo '## step 27: rebuild it. A fifth slow query: the check fails as shipped, then passes with the sealed answer'
sql postgres "DROP INDEX orders_customer_status_created, orders_pending_created, orders_customer_total" "ANALYZE orders" >/dev/null
mkdir "$work/answer"
for f in fix query; do base64 -d < "$SRC/rebuild/answer/$f.sql.b64" > "$work/answer/$f.sql" || fail "answer/$f.sql.b64"; done
run <<'CMD'
cat "$SRC/rebuild/slow.sql"
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
CMD

echo '## step 28: footprint'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' p20-03-db
docker exec p20-03-db sh -c 'echo "peak of the database container, page cache included: $(($(cat /sys/fs/cgroup/memory.peak)/1048576)) MiB"'
sql postgres "SELECT pg_size_pretty(pg_database_size('shop')) AS database"
docker image ls --format '{{.Repository}} {{.Size}}' | grep -E '^(postgres|golang|p20-03)'
docker system df -v --format '{{range .Volumes}}{{.Name}} {{.Size}}{{println}}{{end}}' | grep p20-03
cat /proc/pressure/memory
CMD
echo "lab 20-03 finished after $SECONDS seconds"
