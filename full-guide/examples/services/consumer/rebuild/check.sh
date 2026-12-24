#!/usr/bin/env bash
# Acceptance checks for the delayed retry. Usage: check.sh [DIR], where DIR holds
# delayed.go; without DIR the shipped one is checked. It needs the lab running
# (LAB_KEEP=1): the broker p20-07-kafka, the database p20-07-db.
#
# It builds the consumer with your delayed.go, runs one consumer on a topic and
# one on its retry topic, and asks:
#   1  a message that fails does not hold up the 20 behind it
#   2  once the provider is back, that message is applied, and is not a dead letter
#   3  a message that never recovers is a dead letter after 3 rounds, not before
#      3 delays have passed, and still names the first topic it came from
set -euo pipefail
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
here=$(cd "$(dirname "$0")" && pwd)
module=$(cd "$here/.." && pwd)
net=p20-07-net img=p20-07-rebuild run=$(date +%s)
t=check-$run
work=$(mktemp -d)
cleanup() {
  docker rm -f p20-07-check-main p20-07-check-retry >/dev/null 2>&1 || true
  docker rmi "$img" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

cp -R "$module/." "$work/"
[ $# -eq 0 ] || cp "$1/delayed.go" "$work/delayed.go"
docker build -q -t "$img" "$work" >"$work.log" 2>&1 || { tail -20 "$work.log"; rm -f "$work.log"; echo "FAIL: it did not build"; exit 1; }
rm -f "$work.log"

sql() { docker exec -i -u 70 p20-07-db psql -X -At -U postgres -d shop -v ON_ERROR_STOP=1 -c "$1"; }
# Run after the lab, this shell does not know the app role's password: set a new one.
if [ -z "${PGPASSWORD:-}" ]; then
  PGPASSWORD=$(openssl rand -hex 16)
  export PGPASSWORD
  echo "ALTER ROLE app PASSWORD '$PGPASSWORD';" | docker exec -i -u 70 p20-07-db psql -X -q -U postgres -d shop
fi
for name in "$t" "$t.retry" "$t.dlq"; do
  docker exec p20-07-kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server p20-07-kafka:9092 --create --topic "$name" --partitions 1 >/dev/null
done
sql "INSERT INTO provider_down VALUES ('cust-1'), ('cust-2') ON CONFLICT DO NOTHING" >/dev/null

client() {
  docker run --rm --network "$net" --read-only --cap-drop ALL --security-opt no-new-privileges \
    -e PGHOST=p20-07-db -e PGDATABASE=shop -e PGUSER=app -e PGPASSWORD "$img" "$@"
}
consume() { # NAME TOPIC GROUP
  docker run -d --name "$1" --network "$net" --read-only --cap-drop ALL --security-opt no-new-privileges \
    -e PGHOST=p20-07-db -e PGDATABASE=shop -e PGUSER=app -e PGPASSWORD "$img" consume \
    -topic "$2" -group "$3" -dlq "$t.dlq" -member "$1" -attempts 2 \
    -retry-topic "$t.retry" -retry-delay 4s -retry-rounds 3 >/dev/null
}
dead() { docker exec p20-07-kafka /opt/kafka/bin/kafka-get-offsets.sh --bootstrap-server p20-07-kafka:9092 --topic "$t.dlq" | cut -d: -f3; }
count() { sql "SELECT count(*) FROM applied WHERE event_id LIKE '$1'"; }

client produce -topic "$t" -customer cust-1 -n 1 -prefix "$t-held" >/dev/null
client produce -topic "$t" -customer cust-2 -n 1 -prefix "$t-never" >/dev/null
client produce -topic "$t" -customer cust-10 -n 20 -prefix "$t-ok" >/dev/null
consume p20-07-check-main "$t" "$t"
consume p20-07-check-retry "$t.retry" "$t.retry"

failed=0
check() { if "${@:2}"; then echo "PASS: $1"; else echo "FAIL: $1"; failed=1; fi; }
for _ in $(seq 1 30); do [ "$(count "$t-ok-%")" = 20 ] && break; sleep 1; done
check "1: the 20 messages behind were applied" [ "$(count "$t-ok-%")" = 20 ]
check "1: and no failing message is a dead letter yet" [ "$(dead)" = 0 ]

sql "DELETE FROM provider_down WHERE customer = 'cust-1'" >/dev/null
for _ in $(seq 1 30); do [ "$(count "$t-held-%")" = 1 ] && break; sleep 1; done
check "2: the held message was applied after the provider came back" [ "$(count "$t-held-%")" = 1 ]

for _ in $(seq 1 45); do [ "$(dead)" != 0 ] && break; sleep 1; done
# From the first attempt on the message that never recovers to its last one.
took=$(sql "SELECT coalesce(round(extract(epoch FROM max(at) - min(at))), 0) FROM work_log WHERE event_id LIKE '$t-never-%'")
check "3: exactly one dead letter" [ "$(dead)" = 1 ]
check "3: not before three delays of 4 s (took ${took} s)" [ "$took" -ge 12 ]
letter=$(docker exec p20-07-kafka /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server p20-07-kafka:9092 \
  --topic "$t.dlq" --from-beginning --max-messages 1 --timeout-ms 20000 \
  --formatter-property print.headers=true 2>/dev/null || true)
check "3: it names the first topic" grep -q "origin.topic:$t," <<<"$letter"
sql "DELETE FROM provider_down WHERE customer IN ('cust-1', 'cust-2')" >/dev/null
[ "$failed" = 0 ] && { echo PASS; exit 0; }
docker logs p20-07-check-main 2>&1 | grep 'sent to' | tail -3
echo FAIL
exit 1
