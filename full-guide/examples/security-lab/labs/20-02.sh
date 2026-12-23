#!/usr/bin/env bash
# Chapter 20.02: writes that stay correct. Tier A, with no cluster: PostgreSQL 16,
# a small Go order service, a proxy that loses answers and a load client, all as
# containers on your machine.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote one.
# It creates containers p20-02-db, p20-02-stock and p20-02-proxy, a network
# p20-02-net, a volume p20-02-data, images p20-02-stock and p20-02-build, and a
# directory ~/p20-02.* with a throwaway signing key, and removes all of them on
# exit. LAB_KEEP=1 keeps the database for the rebuild exercise. Two ports are
# published on localhost only: 18080 (service) and 18081 (proxy). It needs
# docker, curl, openssl and about 4 GB of disk. Nothing reaches a cloud. Images
# are pinned by digest and Go modules are verified against go.sum.
#
# What it shows:
#   1-3    the database, the checks and tests, a fuzz run
#   4-5    the contract of the API, and a change that breaks a strict client
#   6-9    a request sent twice: lost answer, crash, key kept too short
#   10-12  two buyers and one copy, and two orders that deadlock
#   13-14  isolation levels, and retries counted under load
#   15     constraints as the last guard
#   16-18  tenants: a forgotten filter, row policies, pooled connections
#   19     a stale value written back to a cache
#   20     the proof: an audit of the broken and the repaired build, three each
#   21     every repair removed once, and the test that fails
#   22-23  the rebuild check, and the footprint
#
# Steps labelled deliberate fail or misbehave on purpose. BREAK=name removes one
# repair from the service; it exists for this lab. Nothing is insecure on
# purpose. The server runs with synchronous_commit=off because the data is
# thrown away; do not copy that.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

PG=postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
DB=p20-02-db NET=p20-02-net VOL=p20-02-data IMG=p20-02-stock
S=http://localhost:18080 P=http://localhost:18081

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/services/stock"
[ -f "$SRC/schema.sql" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in openssl curl; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
for o in "$DB" "$NET" "$VOL" p20-02-stock p20-02-proxy; do
  docker inspect "$o" >/dev/null 2>&1 && { echo "refusing to run: $o already exists; remove it first" >&2; exit 2; }
done

# Under HOME, so that a Docker engine in a local VM can mount it.
work=$(mktemp -d "$HOME/p20-02.XXXXXX") || exit 1
cleanup() {
  docker rm -f p20-02-stock p20-02-proxy >/dev/null 2>&1
  if [ "${LAB_KEEP:-0}" = 1 ]; then
    echo "kept: remove with: docker rm -f $DB; docker volume rm $VOL; docker network rm $NET; docker rmi $IMG p20-02-build"
  else
    docker rm -f "$DB" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker rmi "$IMG" p20-02-build >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# Every container of the lab: no capabilities, no new privileges, read-only.
LOCKED=(--network "$NET" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges)
dsn() { echo "postgres://$1@$DB:5432/${2:-stock}?sslmode=disable"; }

# psql in the database container over its local socket: psql_as ROLE DATABASE.
psql_as() { docker exec -i -u 70 "$DB" psql -X -q -v VERBOSITY=verbose -U "$1" -d "$2" "${@:3}"; }
# sql ROLE STATEMENT...: one session, the statements one after another.
sql() { local role=$1; shift; printf '%s;\n' "$@" | psql_as "$role" stock 2>&1; }
# Three books per tenant, ten copies each, and no orders.
reset() {
  sql postgres "TRUNCATE orders, order_lines, idempotency_keys, carts, books RESTART IDENTITY" \
    "INSERT INTO books (tenant, id, title, stock) SELECT t, n, 'book ' || n, 10 FROM unnest(ARRAY['north','south']) t, generate_series(1, 3) n" >/dev/null
}
counts() { sql postgres "SELECT (SELECT count(*) FROM orders) AS orders, (SELECT count(*) FROM idempotency_keys) AS keys, (SELECT stock FROM books WHERE tenant = 'north' AND id = 1) AS stock_of_book_1"; }

# service [NAME=value...]: replace the service with one started with these
# settings (BREAK, STRATEGY, CRASH).
service() {
  local e=() v
  for v in "$@"; do e+=(-e "$v"); done
  docker rm -f p20-02-stock >/dev/null 2>&1
  docker run -d --name p20-02-stock "${LOCKED[@]}" --memory 512m -p 127.0.0.1:18080:8080 \
    -v "$work/public:/keys:ro" -e JWT_PUBLIC_KEY_FILE=/keys/public.pem \
    -e DB_DSN="$(dsn stock_app)" -e PGPASSWORD ${e[@]+"${e[@]}"} "$IMG" stock >/dev/null || fail "service did not start"
  for _ in $(seq 1 50); do curl -sf -o /dev/null "$S/stats" && return 0; sleep 0.2; done
  docker logs p20-02-stock 2>&1 | tail -5; fail "service not ready"
}
# proxy EVERY: lose every Nth answer; 0 loses only the first.
proxy() {
  docker rm -f p20-02-proxy >/dev/null 2>&1
  docker run -d --name p20-02-proxy "${LOCKED[@]}" --memory 256m -p 127.0.0.1:18081:8081 "$IMG" proxy -every "$1" >/dev/null || fail "proxy did not start"
  for _ in $(seq 1 50); do [ -n "$(docker logs p20-02-proxy 2>&1)$(docker ps -q -f name=p20-02-proxy)" ] && break; sleep 0.2; done
  sleep 1
}
token() { docker run --rm --network none --read-only --cap-drop ALL --user "$(id -u):$(id -g)" -v "$work/private:/keys:ro" "$IMG" token -key /keys/private.pem "$@"; }
# c: curl that prints the status line, the headers that matter and the body.
c() {
  local out rc
  out=$(curl -sS -i --max-time 10 "$@" 2>&1); rc=$?
  printf '%s\n' "$out" | tr -d '\r' | grep -Eiv '^(date|content-length|connection):|^$'
  [ "$rc" = 0 ] || echo "(curl exit $rc)"
}
demo() { docker run --rm -i "${LOCKED[@]}" -e ADMIN_DSN="$(dsn postgres)" -e PGPASSWORD "$IMG" demo "$@"; }
# tests [ENV=value...] -- FLAGS...: the test binary against the database stock_test.
tests() {
  local e=()
  while [ "$1" != -- ]; do e+=(-e "$1"); shift; done; shift
  docker run --rm "${LOCKED[@]}" --memory 1g -e PGPASSWORD -e STOCK_SQL_DIR=/sql \
    -e STOCK_ADMIN_DSN="$(dsn postgres stock_test)" -e STOCK_OWNER_DSN="$(dsn stock_owner stock_test)" \
    -e STOCK_TEST_DSN="$(dsn stock_app stock_test)" ${e[@]+"${e[@]}"} "$IMG" stock.test "$@" 2>&1
}
brief() { grep -E '^ *(--- |PASS|FAIL|ok)|_test.go'; }
# load: 4000 orders against a fresh service and a proxy that loses every 7th answer.
load() {
  service "$@"; proxy 7
  docker run --rm "${LOCKED[@]}" --memory 512m --user "$(id -u):$(id -g)" -v "$work/private:/keys:ro" \
    -e ADMIN_DSN="$(dsn postgres)" -e PGPASSWORD "$IMG" load -url http://p20-02-proxy:8081 -key /keys/private.pem 2>&1
  curl -s "$S/stats"
}

echo '## step 1: PostgreSQL 16 in a locked-down container, two ordinary roles, the tables and the row policies'
PGPASSWORD=$(openssl rand -hex 16); POSTGRES_PASSWORD=$PGPASSWORD
export PGPASSWORD POSTGRES_PASSWORD
docker pull -q "$PG" >/dev/null || fail "could not pull the PostgreSQL image"
docker network create "$NET" >/dev/null || fail "no network"
docker run -d --name "$DB" --network "$NET" --user 70:70 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --tmpfs /tmp --tmpfs /var/run/postgresql:uid=70,gid=70 \
  --memory 1g --shm-size 256m -v "$VOL":/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD -e POSTGRES_DB=stock "$PG" -c synchronous_commit=off >/dev/null || fail "the database did not start"
for _ in $(seq 1 60); do docker exec "$DB" pg_isready -q -h 127.0.0.1 && break; sleep 2; done
docker exec "$DB" pg_isready -q -h 127.0.0.1 || { docker logs "$DB" 2>&1 | tail -20; fail "database not ready"; }
docker exec -i -u 70 -e PGPASSWORD "$DB" psql -X -q -U postgres -d stock -v ON_ERROR_STOP=1 < "$SRC/roles.sql" || fail "roles.sql"
psql_as stock_owner stock -v ON_ERROR_STOP=1 < "$SRC/schema.sql" || fail "schema.sql"
psql_as stock_owner stock -v ON_ERROR_STOP=1 < "$SRC/rls.sql" || fail "rls.sql"
sql postgres "CREATE DATABASE stock_test" >/dev/null || fail "no test database"
printf 'GRANT CREATE, USAGE ON SCHEMA public TO stock_owner;\nGRANT USAGE ON SCHEMA public TO stock_app;\n' |
  psql_as postgres stock_test -v ON_ERROR_STOP=1 || fail "grants"
run <<'CMD'
sql postgres "SHOW server_version" "SHOW default_transaction_isolation" "SELECT rolname, rolsuper, rolbypassrls FROM pg_roles WHERE rolname IN ('postgres','stock_owner','stock_app') ORDER BY 1"
CMD

echo '## step 2: build. gofmt, go vet and staticcheck fail the build; the tests are built with the race detector'
docker build -q --target build -t p20-02-build "$SRC" >"$work/build.log" 2>&1 || { tail -30 "$work/build.log"; fail "the Go build failed"; }
docker build -q -t "$IMG" "$SRC" >>"$work/build.log" 2>&1 || { tail -30 "$work/build.log"; fail "the image build failed"; }
mkdir "$work/private" "$work/public"
openssl genpkey -algorithm ed25519 -out "$work/private/private.pem" 2>/dev/null || fail "no key"
openssl pkey -in "$work/private/private.pem" -pubout -out "$work/public/public.pem" || fail "no public key"
chmod 755 "$work" "$work/public"; chmod 644 "$work/public/public.pem"; chmod 700 "$work/private"
run <<'CMD'
docker run --rm --network none p20-02-build go version
tests -- -test.count=1 -test.v | brief
CMD
echo '## step 3: twenty seconds of fuzzing on the cursor decoder'
run <<'CMD'
docker run --rm --network none --cap-drop ALL --security-opt no-new-privileges p20-02-build go test -run '^$' -fuzz FuzzDecodeCursor -fuzztime 20s . 2>&1 | tail -4
CMD

echo '## step 4: the contract. c is curl that prints the status, the headers and the body'
reset
service
NORTH=$(token -tenant north) SOUTH=$(token -tenant south -sub bea) OLD=$(token -ttl -1m)
[ -n "$NORTH" ] && [ -n "$SOUTH" ] && [ -n "$OLD" ] || fail "no tokens"
ONE='{"lines":[{"book_id":1,"qty":1}]}'
TWO='{"lines":[{"book_id":2,"qty":1}]}'
MANY='{"lines":[{"book_id":1,"qty":100}]}'
# post URL KEY BODY [TOKEN]
post() { c -X POST "$1/orders" -H "Authorization: Bearer ${4:-$NORTH}" -H "Idempotency-Key: $2" -d "$3"; }
echo "ONE='$ONE' TWO='$TWO' MANY='$MANY'; post URL KEY BODY sends one order with a token for tenant north"
run <<'CMD'
post $S order-1 "$ONE"
post $S order-1 "$ONE"
post $S order-1 "$TWO"
c -X POST $S/orders -H "Authorization: Bearer $NORTH" -d "$ONE"
post $S order-2 "$MANY"
post $S order-3 "$ONE" "$OLD"
c -X POST $S/orders -H "Authorization: Bearer $NORTH" -H "Idempotency-Key: order-4" -d '{"lines":[{"book_id":1,"qty":1}],"tenant":"south"}'
CMD
echo '## step 5: the list and its cursor, then a change that looks compatible. Predict what a strict client does with a new field'
for k in a b c; do post $S "list-$k" "$TWO" >/dev/null; done
run <<'CMD'
c "$S/orders?limit=2" -H "Authorization: Bearer $NORTH"
NEXT=$(curl -s "$S/orders?limit=2" -H "Authorization: Bearer $NORTH" | sed -n 's/.*"next_cursor":"\([^"]*\)".*/\1/p'); echo "$NEXT" | base64 -d 2>/dev/null; echo
c "$S/orders?limit=2&cursor=$NEXT" -H "Authorization: Bearer $NORTH"
c "$S/orders?cursor=MS4x%27%20OR%201=1" -H "Authorization: Bearer $NORTH"
curl -s "$S/orders?limit=1" -H "Authorization: Bearer $NORTH" | demo strict
CMD
echo 'Deliberate: the server now adds a "currency" field to each order.'
service BREAK=extra-field
run <<'CMD'
curl -s "$S/orders?limit=1" -H "Authorization: Bearer $NORTH" | tee /dev/stderr | demo strict
CMD

echo '## step 6: a lost answer, no key. Deliberate: BREAK=no-key, and the proxy drops the first answer. Predict the order count'
reset; service BREAK=no-key; proxy 0
run <<'CMD'
post $P order-1 "$ONE"
post $P order-1 "$ONE"
counts
CMD
echo '## step 7: the same two sends with the key honoured'
reset; service; proxy 0
run <<'CMD'
post $P order-1 "$ONE"
post $P order-1 "$ONE"
counts
CMD
echo '## step 8: the process dies between the insert and the commit, then between the commit and the answer. Predict each count'
reset; service CRASH=before-commit
run <<'CMD'
post $S order-1 "$ONE"
docker inspect -f 'service exit code {{.State.ExitCode}}' p20-02-stock
counts
service
post $S order-1 "$ONE"
counts
CMD
echo 'Deliberate: the key is written in its own transaction after the order (BREAK=key-outside-tx), and the process dies in between.'
reset; service BREAK=key-outside-tx CRASH=after-commit
run <<'CMD'
post $S order-1 "$ONE"
counts
service BREAK=key-outside-tx
post $S order-1 "$ONE"
counts
CMD
echo 'The same crash point with the key inside the transaction.'
reset; service CRASH=after-commit
run <<'CMD'
post $S order-1 "$ONE"
counts
service
post $S order-1 "$ONE"
counts
CMD
echo '## step 9: how long keys are kept. Deliberate: the key is made 25 hours old, standing in for a day passing'
run <<'CMD'
sql postgres "UPDATE idempotency_keys SET created_at = now() - interval '25 hours'" "DELETE FROM idempotency_keys WHERE created_at < now() - interval '24 hours'"
post $S order-1 "$ONE"
counts
CMD

echo '## step 10: two buyers, one copy, in a fixed order: one transaction stops after its read while the other runs'
echo 'Deliberate: BREAK=read-then-write. Predict how many of the two get the book.'
run <<'CMD'
tests STOCK_BREAK=read-then-write -- -test.run 'TwoBuyers/atomic' -test.v | brief
CMD
echo 'The four repairs, each in the same interleaving.'
run <<'CMD'
tests -- -test.run 'TwoBuyers' -test.v | brief
CMD
echo '## step 11: two transactions, two rows, opposite order'
run <<'CMD'
demo deadlock
docker logs p20-02-db 2>&1 | grep -A1 'deadlock detected' | tail -2 | cut -c1-200
CMD
echo '## step 12: the service locks books in id order. Deliberate: BREAK=lock-order takes them as the caller listed them'
run <<'CMD'
tests STOCK_BREAK=lock-order -- -test.run OppositeOrders -test.v | brief
tests -- -test.run OppositeOrders -test.v | brief
CMD

echo '## step 13: what each isolation level allows. Predict the nine outcomes before reading them'
run <<'CMD'
demo isolation
CMD
echo '## step 14: 4000 orders under each repair, with retries counted'
for s in atomic forupdate version serializable; do
  echo "STRATEGY=$s"
  run <<'CMD'
load STRATEGY=$s
CMD
done
echo 'Deliberate: BREAK=notify-in-tx sends the confirmation inside the function that is retried.'
run <<'CMD'
load STRATEGY=serializable BREAK=notify-in-tx | tail -1
CMD

echo '## step 15: constraints as the last guard'
reset; service
run <<'CMD'
c -X POST $S/carts -H "Authorization: Bearer $NORTH"
c -X POST $S/carts -H "Authorization: Bearer $NORTH"
sql postgres "SELECT indexdef FROM pg_indexes WHERE indexname = 'one_open_cart'"
sql postgres "UPDATE books SET stock = stock - 11 WHERE tenant = 'north' AND id = 1"
CMD

echo '## step 16: tenants. Deliberate: the list query forgets its tenant filter, and the row policy is off'
reset; service BREAK=no-tenant-filter
post $S n1 "$ONE" >/dev/null; post $S s1 "$TWO" "$SOUTH" >/dev/null
sql stock_owner "ALTER TABLE orders DISABLE ROW LEVEL SECURITY" >/dev/null
run <<'CMD'
c "$S/orders" -H "Authorization: Bearer $NORTH"
CMD
echo 'The policy is switched on again. The query still has no filter.'
run <<'CMD'
sql stock_owner "ALTER TABLE orders ENABLE ROW LEVEL SECURITY"
c "$S/orders" -H "Authorization: Bearer $NORTH"
CMD
echo '## step 17: one psql session stands in for one pooled connection. Predict the third count'
run <<'CMD'
sql stock_app "SELECT count(*) AS no_tenant_set FROM orders" "SET app.tenant = 'north'" "SELECT count(*) AS first_request_north FROM orders" "SELECT count(*) AS next_request_set_nothing FROM orders"
sql stock_app "BEGIN" "SELECT set_config('app.tenant', 'north', true)" "SELECT count(*) AS first_request_north FROM orders" "COMMIT" "SELECT count(*) AS next_request_set_nothing FROM orders"
CMD
echo '## step 18: who the policy does not filter'
run <<'CMD'
sql stock_owner "ALTER TABLE orders NO FORCE ROW LEVEL SECURITY" "SELECT count(*) AS owner_without_force FROM orders" "ALTER TABLE orders FORCE ROW LEVEL SECURITY" "SELECT count(*) AS owner_with_force FROM orders"
sql postgres "SELECT count(*) AS superuser_with_force FROM orders"
CMD

echo '## step 19: a reader stores what it loaded before a writer committed. Deliberate: first without the version check'
run <<'CMD'
tests STOCK_BREAK=stale-cache -- -test.run SlowReader -test.v | brief
tests -- -test.run SlowReader -test.v | brief
CMD

echo '## step 20: the proof. 4000 orders, 32 at a time, every 7th answer lost, every 10th request sent twice at once'
echo 'Deliberate: the broken build reads then writes and ignores the key. Predict: how many errors will it report?'
for i in 1 2 3; do
  echo "broken, run $i"
  run <<'CMD'
load BREAK=read-then-write,no-key
CMD
done
for i in 1 2 3; do
  echo "repaired, run $i"
  run <<'CMD'
load
CMD
done

echo '## step 21: remove each repair once and run all tests three times. Deliberate failures: the count is how often each test failed'
for f in no-key key-outside-tx read-then-write lock-order notify-in-tx no-tenant-filter session-tenant stale-cache no-rls; do
  run <<'CMD'
echo "without: $f"; tests STOCK_BREAK=$f -- -test.count=3 -test.v | grep -E '^--- FAIL' | sed 's/ (.*//' | sort | uniq -c
CMD
done
echo 'And with every repair in place:'
run <<'CMD'
tests -- -test.count=3 | tail -1
CMD

echo '## step 22: rebuild it. A transfer between two warehouses: the check fails as shipped, then passes with the sealed answer'
docker rm -f p20-02-stock p20-02-proxy >/dev/null 2>&1
mkdir "$work/answer"
base64 -d < "$SRC/rebuild/answer/transfer.sql.b64" > "$work/answer/transfer.sql" || fail "answer"
run <<'CMD'
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
CMD

echo '## step 23: footprint'
service; proxy 0
run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' p20-02-db p20-02-stock p20-02-proxy
docker exec p20-02-db sh -c 'echo "peak of the database container, page cache included: $(($(cat /sys/fs/cgroup/memory.peak)/1048576)) MiB"'
docker image ls --format '{{.Repository}} {{.Size}}' | grep -E '^(postgres|p20-02)'
cat /proc/pressure/memory
CMD
echo "lab 20-02 finished after $SECONDS seconds"
