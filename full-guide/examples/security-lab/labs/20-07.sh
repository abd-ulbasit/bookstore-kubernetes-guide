#!/usr/bin/env bash
# Chapter 20.07: running a message pipeline from the consumer side. Tier A, with
# no cluster: one Kafka broker, PostgreSQL, Prometheus and a Go consumer run as
# containers on your machine.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote one.
# It creates containers named p20-07-*, a volume p20-07-data, an internal network
# p20-07-net (no route out, no published port) and the images p20-07-consumer and
# p20-07-prom, and removes them all on exit. LAB_KEEP=1 keeps them for the
# rebuild exercise. Nothing reaches a cloud. It needs docker, openssl and about
# 4 GB of disk. All images are pinned by digest; Go modules are verified
# against go.sum.
#
# One broker, one replica and no TLS or SASL are for this lab only: nothing can
# reach the network but these containers. 13.06 shows three brokers with TLS,
# client certificates and ACLs.
#
# What it shows:
#   1  the broker, the database, the program
#   2  lag per partition, in messages and in seconds; a hot partition; a spare consumer
#   3  workers per key: what they speed up, and what one hot key leaves as it was
#   4  a slow batch: removed from the group, the work done again, in a loop
#   5  a message that always fails blocks its partition
#   6  bounded attempts, a dead letter topic, alerts
#   7  replay: dry run, rate limit, twice without harm; a forged header, a refusal
#   8  a database outage is not a bad message
#   9  a producer renames a field; a schema and a compatibility test
#  10  shutdown with SIGTERM against SIGKILL
#  11  rebuild it: delayed retry, checked by rebuild/check.sh
#  12  footprint
#
# Steps labelled deliberate fail or misbehave on purpose. Nothing is insecure on
# purpose. Timings are from one machine: compare within one run.
#
# LAB_ONLY="4 8" runs the set-up and only those steps (5 stands for 5 to 7).
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

# apache/kafka:4.4.0, postgres:16.16-alpine, prom/prometheus:v3.17.0 (quay.io)
KAFKA=apache/kafka@sha256:833b867a9585a141da455dc2b57431c65cbccb27f11c91f694444cca9f777e0f
PG=postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
PROM=quay.io/prometheus/prometheus@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438
NET=p20-07-net VOL=p20-07-data IMG=p20-07-consumer PIMG=p20-07-prom
BROKER=p20-07-kafka DB=p20-07-db

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/services/consumer"
[ -f "$SRC/schema.sql" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v openssl >/dev/null 2>&1 || { echo "openssl is not installed" >&2; exit 2; }
for o in "$BROKER" "$DB" "$NET" "$VOL"; do
  docker inspect "$o" >/dev/null 2>&1 && { echo "refusing to run: $o already exists; remove it first" >&2; exit 2; }
done

work=$(mktemp -d) || exit 1
remove_consumers() {
  local c
  for c in $(docker ps -aq --filter name=p20-07-c --filter name=p20-07-lag --filter name=p20-07-prometheus); do
    # SIGTERM first: a member that leaves its group hands over at once.
    docker stop -t 3 "$c" >/dev/null 2>&1
    docker rm "$c" >/dev/null 2>&1
  done
}
cleanup() {
  remove_consumers
  if [ "${LAB_KEEP:-0}" = 1 ]; then
    echo "kept: remove with: docker rm -f $BROKER $DB; docker volume rm $VOL; docker network rm $NET; docker rmi $IMG $PIMG"
  else
    docker rm -f -v "$BROKER" "$DB" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker rmi "$IMG" "$PIMG" >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# The same locks on every container of the program.
LOCKED="--network $NET --read-only --cap-drop ALL --security-opt no-new-privileges --memory 128m --pids-limit 200"
DBENV="-e PGHOST=$DB -e PGDATABASE=shop -e PGUSER=app -e PGPASSWORD"
# client ARGS: one run of the program. consume NAME ARGS: a consumer left running.
# REPLAY_SOURCES: the only topics a replay may write to.
client() { docker run --rm $LOCKED $DBENV -e REPLAY_SOURCES=poison,strict "$IMG" "$@" 2>&1; }
consume() {
  local name=$1; shift
  docker rm -f "p20-07-$name" >/dev/null 2>&1
  docker run -d --name "p20-07-$name" $LOCKED $DBENV "$IMG" consume -member "$name" "$@" >/dev/null || fail "consumer $name"
}
logs() { docker logs "p20-07-$1" 2>&1 | sed 's/^/['"$1"'] /'; }
sql() { local s; for s in "$@"; do docker exec -i -u 70 "$DB" psql -X -q -U postgres -d shop -v ON_ERROR_STOP=1 -c "$s" 2>&1; done; }
val() { docker exec -i -u 70 "$DB" psql -X -At -U postgres -d shop -c "$1" 2>&1; }
kt() { local tool=$1; shift; docker exec -i "$BROKER" "/opt/kafka/bin/$tool.sh" --bootstrap-server "$BROKER:9092" "$@"; }
topic() { kt kafka-topics --create --topic "$1" --partitions "$2" >/dev/null || fail "topic $1"; }
# end TOPIC: messages ever written to it.
end() { kt kafka-get-offsets --topic "$1" | awk -F: '{n+=$3} END {print n+0}'; }
letters() {
  kt kafka-console-consumer --topic "$1" --from-beginning --max-messages "$2" --timeout-ms 20000 \
    --formatter-property print.headers=true --formatter-property print.key=true 2>/dev/null
}
fresh() { sql "TRUNCATE applied, work_log, provider_down" >/dev/null; }
# until_applied PATTERN N SECONDS: wait for N rows of applied with such ids.
until_applied() {
  local i
  for i in $(seq 1 "$3"); do
    [ "$(val "SELECT count(*) FROM applied WHERE event_id LIKE '$1'")" -ge "$2" ] && return 0
    sleep 1
  done
  echo "still waiting for $2 applied after $3 s"
}
redone() { val "SELECT 'attempts=' || count(*) || ' distinct_events=' || count(DISTINCT event_id) FROM work_log"; }
drain_time() { val "SELECT round(extract(epoch FROM (SELECT max(at) FROM applied) - (SELECT min(at) FROM work_log))::numeric, 1) || ' s from the first attempt to the last effect'"; }
out_of_order() { val "SELECT 'customers with an event applied out of order: ' || count(DISTINCT customer) FROM (SELECT customer, split_part(event_id, '-', 2)::int < lag(split_part(event_id, '-', 2)::int) OVER (PARTITION BY customer ORDER BY seq) AS bad FROM applied) x WHERE bad"; }
db_ready() {
  local i
  for i in $(seq 1 60); do docker exec "$DB" pg_isready -q -h 127.0.0.1 && return 0; sleep 1; done
  docker logs "$DB" 2>&1 | tail -20; fail "database not ready"
}

setup() {
  local i
  echo '## step 1: one Kafka broker, PostgreSQL, and the program'
  PGPASSWORD=$(openssl rand -hex 16) POSTGRES_PASSWORD=$(openssl rand -hex 16)
  export PGPASSWORD POSTGRES_PASSWORD
  for i in "$KAFKA" "$PG" "$PROM"; do docker pull -q "$i" >/dev/null || fail "could not pull $i"; done
  docker build -q -t "$IMG" "$SRC" >"$work/build.log" 2>&1 || { tail -40 "$work/build.log"; fail "the Go build or its tests failed"; }
  printf 'FROM %s\nCOPY prometheus.yml alerts.yaml alerts_test.yaml /etc/prometheus/\n' "$PROM" |
    docker build -q -t "$PIMG" -f - "$SRC" >/dev/null || fail "the Prometheus image"
  docker network create --internal "$NET" >/dev/null || fail "no network"
  docker run -d --name "$DB" --network "$NET" --user 70:70 --cap-drop ALL \
    --security-opt no-new-privileges --read-only --tmpfs /tmp --tmpfs /var/run/postgresql:uid=70,gid=70 \
    --memory 512m -v "$VOL":/var/lib/postgresql/data \
    -e POSTGRES_PASSWORD -e POSTGRES_DB=shop "$PG" >/dev/null || fail "the database did not start"
  docker run -d --name "$BROKER" --network "$NET" --user 1000:1000 --cap-drop ALL \
    --security-opt no-new-privileges --read-only --memory 1536m \
    --tmpfs /tmp:exec --tmpfs /opt/kafka/config:uid=1000,gid=1000 --tmpfs /opt/kafka/logs:uid=1000,gid=1000 \
    -e KAFKA_HEAP_OPTS='-Xms512m -Xmx512m' -e KAFKA_NODE_ID=1 -e KAFKA_PROCESS_ROLES=broker,controller \
    -e KAFKA_LISTENERS=PLAINTEXT://:9092,CONTROLLER://:9093 \
    -e KAFKA_ADVERTISED_LISTENERS=PLAINTEXT://$BROKER:9092 \
    -e KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER \
    -e KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT \
    -e KAFKA_CONTROLLER_QUORUM_VOTERS=1@localhost:9093 -e KAFKA_LOG_DIRS=/var/lib/kafka/data \
    -e KAFKA_AUTO_CREATE_TOPICS_ENABLE=false -e KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0 \
    -e KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=1 -e KAFKA_OFFSETS_TOPIC_NUM_PARTITIONS=4 \
    -e KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=1 -e KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=1 \
    -e KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR=1 \
    "$KAFKA" >/dev/null || fail "the broker did not start"
  db_ready
  for i in $(seq 1 60); do kt kafka-topics --list >/dev/null 2>&1 && break; sleep 2; done
  kt kafka-topics --list >/dev/null 2>&1 || { docker logs "$BROKER" 2>&1 | tail -30; fail "broker not ready"; }
  docker exec -i -u 70 "$DB" psql -X -q -U postgres -d shop -v ON_ERROR_STOP=1 <"$SRC/schema.sql" || fail "schema.sql"
  docker exec -i -u 70 "$DB" psql -X -q -U postgres -d shop -v ON_ERROR_STOP=1 <<SQL || fail "the app role"
CREATE ROLE app LOGIN PASSWORD '$PGPASSWORD';
GRANT SELECT ON customers, provider_down TO app;
GRANT SELECT, INSERT ON applied, work_log TO app;
GRANT USAGE ON SEQUENCE applied_seq_seq TO app;
SQL
  run <<'CMD'
kt kafka-topics --version
val "SELECT version()"
docker image ls --format '{{.Repository}} {{.Size}}' "$IMG"
val "SELECT rolname || ' superuser=' || rolsuper FROM pg_roles WHERE rolname = 'app'"
CMD
}

step_2() {
  local i
  fresh; topic orders 4
  echo '## step 2: four partitions, five consumers, half of all events for one customer'
  echo 'Predict: after 30 seconds, what does the total lag say, what does each partition say, and what does the fifth consumer do?'
  for i in 1 2 3 4 5; do consume "c$i" -topic orders -group payments -work 20ms; sleep 1; done
  sleep 5
  run <<'CMD'
kt kafka-consumer-groups --describe --group payments --members | awk '$1=="payments" {print "member " ++n, "partitions=" $(NF)}'
CMD
  client produce -topic orders -n 6000 -rate 200 -keys 1000 -hot 0.5 -prefix s2 >"$work/produce.out" &
  local producer=$!
  sleep 28
  run <<'CMD'
client lag -group payments -topic orders
CMD
  wait $producer
  cat "$work/produce.out"
  run <<'CMD'
client lag -group payments -topic orders
kt kafka-consumer-groups --describe --group payments | awk '$2=="orders" {print "partition=" $3, "committed=" $4, "end=" $5, "lag=" $6}'
CMD
  remove_consumers
}

# drain TOPIC WORKERS PRODUCE-FLAGS: how long 1000 waiting events of 20 ms take.
drain() {
  local t=$1 w=$2; shift 2
  fresh; topic "$t" 1
  client produce -topic "$t" -n 1000 -prefix "$t" "$@" >/dev/null
  consume c1 -topic "$t" -group "$t" -work 20ms -workers "$w" -max-records 500
  until_applied "$t-%" 1000 90
  echo "$t, workers=$w: $(drain_time)"
  out_of_order
  remove_consumers
}

step_3() {
  echo '## step 3: 1000 events of 20 ms each, waiting in one partition'
  echo 'Predict the three times: one worker, 16 workers over 200 customers, 16 workers when every event is for one customer.'
  run <<'CMD'
drain bulkserial 1 -keys 200
drain bulkpool 16 -keys 200
drain bulkhot 16 -hot 1
CMD
}

slow_loop() { # TOPIC FLAGS...: two members, 40 events of 1 s each
  local t=$1 i; shift
  fresh; topic "$t" 4
  client produce -topic "$t" -n 40 -keys 40 -prefix "$t" >/dev/null
  consume cA -topic "$t" -group "$t" -work 1s -rebalance-timeout 10s "$@"
  sleep 5
  consume cB -topic "$t" -group "$t" -work 1s -rebalance-timeout 10s "$@"
  for i in 1 2 3 4 5; do
    sleep 20
    echo "after $((i * 20 + 5)) s: $(redone) applied=$(val 'SELECT count(*) FROM applied')"
  done
  docker logs -t p20-07-cA 2>&1 | sed 's/^\([^.]*\)\.[0-9]*Z/\1 [A]/' >"$work/slow.log"
  docker logs -t p20-07-cB 2>&1 | sed 's/^\([^.]*\)\.[0-9]*Z/\1 [B]/' >>"$work/slow.log"
  sort "$work/slow.log" | sed 's/^[0-9-]*T\([0-9:]*\) \(\[.\]\) [0-9/]* [0-9:]* /\1 \2 /' | head -30
  client lag -group "$t" -topic "$t" | tail -1
  remove_consumers
}

step_4() {
  echo '## step 4: deliberate: 40 records per poll, 1 s each, and a rebalance timeout of 10 s'
  echo 'Member B joins 5 seconds after member A. Predict: how many attempts for 40 events after 105 seconds?'
  run <<'CMD'
slow_loop slow40 -max-records 40
CMD
  echo 'The fix: a poll can hold the group for at most max-records x the time of one message, so make that less than the timeout.'
  run <<'CMD'
slow_loop slow5 -max-records 5
CMD
  echo 'Deliberate: 40 records again, with the KIP-848 group protocol. Predict: does it end the loop?'
  run <<'CMD'
slow_loop slow848 -max-records 40 -next-gen
CMD
}

prom_get() { docker exec p20-07-prometheus wget -qO- "http://$1" 2>&1; }
alerts() {
  docker exec p20-07-prometheus promtool query instant http://localhost:9090 ALERTS 2>&1 | sed 's/ @\[.*//' | sort
}

step_5() {
  local P="-topic poison -group poison -dlq poison.dlq"
  fresh; topic poison 1; topic poison.dlq 1
  echo '## step 5: deliberate: a message that always fails, and a consumer that retries for ever'
  docker run -d --name p20-07-lag $LOCKED "$IMG" lag -listen :9101 -group poison -topic poison >/dev/null || fail "lag exporter"
  docker run -d --name p20-07-prometheus --network "$NET" --read-only --cap-drop ALL \
    --security-opt no-new-privileges --memory 256m --tmpfs /prometheus:uid=65534,gid=65534 "$PIMG" >/dev/null || fail "prometheus"
  client produce -topic poison -n 5 -prefix a >/dev/null
  client produce -topic poison -n 1 -customer cust-unknown -prefix unknown >/dev/null
  client produce -topic poison -n 20 -prefix b >/dev/null
  echo 'One partition: 5 good events, one for a customer that does not exist, 20 good ones. Predict: how many are applied after a minute?'
  consume c1 $P -attempts 0
  sleep 15
  run <<'CMD'
val "SELECT 'applied=' || count(*) FROM applied"
val "SELECT 'attempts on the bad event=' || count(*) FROM work_log WHERE event_id = 'unknown-0'"
client lag -group poison -topic poison
CMD
  sleep 60
  run <<'CMD'
val "SELECT 'attempts on the bad event=' || count(*) FROM work_log WHERE event_id = 'unknown-0'"
client lag -group poison -topic poison
alerts
CMD
  docker stop -t 15 p20-07-c1 >/dev/null

  echo '## step 6: three attempts with backoff, permanent errors at once, then the dead letter topic'
  consume c1 $P -attempts 3
  until_applied 'b-%' 20 30
  echo '{"schema_version":1,' | kt kafka-console-producer --topic poison >/dev/null
  sql "INSERT INTO provider_down VALUES ('cust-7')" >/dev/null
  client produce -topic poison -n 1 -customer cust-7 -prefix held >/dev/null
  sleep 5
  sql "DELETE FROM provider_down" >/dev/null
  client produce -topic poison -n 1 -customer cust-7 -prefix later >/dev/null
  until_applied 'later-%' 1 20
  run <<'CMD'
val "SELECT 'applied=' || count(*) FROM applied"
logs c1 | grep 'sent to'
letters poison.dlq 3
prom_get p20-07-c1:9100/metrics | grep -v ' 0$'
client lag -group poison -topic poison
CMD
  sleep 15
  echo 'The alert rules, tested without a broker, then what the running Prometheus says:'
  run <<'CMD'
docker run --rm --network none --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --entrypoint promtool -w /etc/prometheus "$PIMG" test rules alerts_test.yaml
alerts
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' $(docker ps -q --filter name=p20-07-)
CMD
  remove_consumers

  echo '## step 7: replay, after the fix'
  run <<'CMD'
client replay -dlq poison.dlq -group poison
sql "INSERT INTO customers VALUES ('cust-unknown')"
consume c1 -topic poison -group poison -dlq poison.dlq
sleep 3; time client replay -dlq poison.dlq -group poison -rate 1 -dry-run=false
sleep 5; val "SELECT event_id || ' ' || customer FROM applied WHERE event_id ~ '^(held|later|unknown)-' ORDER BY seq"
echo "dead letters ever written: $(end poison.dlq)"
client replay -dlq poison.dlq -group poison
CMD
  echo 'The same letters a second time: a new replay group starts from the beginning.'
  run <<'CMD'
val "SELECT 'applied=' || count(*) FROM applied"
client replay -dlq poison.dlq -group again -rate 5 -dry-run=false
sleep 8; val "SELECT 'applied=' || count(*) FROM applied"
redone
CMD
  echo 'Deliberate: a truncated payload with a forged header, then a replay that does not list its topic.'
  run <<'CMD'
printf 'origin.topic:payouts\t{"schema_version":1,\n' | kt kafka-console-producer --topic poison --reader-property parse.headers=true
sleep 5; letters poison.dlq "$(end poison.dlq)" | tail -1
client replay -dlq poison.dlq -group refuse -sources strict -dry-run=false
CMD
  remove_consumers
}

outage() { # TOPIC FLAGS...: 150 events at 10 a second, the database away for 8 s
  local t=$1 producer; shift
  fresh; topic "$t" 1; topic "$t.dlq" 1
  consume c1 -topic "$t" -group "$t" -dlq "$t.dlq" "$@"
  sleep 3
  client produce -topic "$t" -n 150 -rate 10 -prefix "$t" >/dev/null &
  producer=$!
  sleep 4
  docker stop -t 5 "$DB" >/dev/null
  sleep 8
  docker start "$DB" >/dev/null; db_ready
  wait $producer
  sleep 15
  echo "$t: applied=$(val 'SELECT count(*) FROM applied') dead_letters=$(end "$t.dlq") of 150"
  logs c1 | grep -E 'paused|resumed' | head -6
  remove_consumers
}

step_8() {
  echo '## step 8: deliberate: the database is away for 8 seconds and the consumer blames the messages'
  echo 'Predict: how many of the 150 good events end up as dead letters?'
  run <<'CMD'
outage blame -pause-when-down=false
CMD
  echo 'The same outage, and the consumer pauses instead.'
  run <<'CMD'
outage pause
CMD
}

compat() { # DIR: the check a CI job runs on a change to an event
  docker build --progress=plain --no-cache-filter compat --target compat "$1" 2>&1 |
    sed -n 's/^#[0-9]* [0-9.]* //p' | grep -E '^(--- |    ---|    event_test|FAIL|PASS|ok)'
}

change() { # NAME CONSUMER-RELEASE: 5 events of release 1, then 5 of release 3
  local t=$1
  fresh; topic "$t" 1; topic "$t.dlq" 1
  client produce -topic "$t" -n 5 -release 1 -prefix r1 >/dev/null
  client produce -topic "$t" -n 5 -release 3 -prefix r3 >/dev/null
  consume c1 -topic "$t" -group "$t" -dlq "$t.dlq" -release "$2"
  sleep 8
  sql "SELECT split_part(event_id, '-', 1) AS producer, count(*) AS events, sum(amount_cents) AS cents FROM applied GROUP BY 1 ORDER BY 1"
  echo "dead_letters=$(end "$t.dlq")"
}

step_9() {
  echo '## step 9: deliberate: the producer renames amount_cents to total_cents, the consumer has no schema'
  echo 'Every event is worth 100 cents. Predict what the consumer records for the renamed ones, and what it logs.'
  run <<'CMD'
change lenient 0
logs c1
CMD
  remove_consumers
  echo 'The same two batches against the release 1 schema.'
  run <<'CMD'
change strict 1
CMD
  remove_consumers
  echo 'Expand: release 2 accepts either name. Replaying the refused events now works.'
  run <<'CMD'
consume c1 -topic strict -group strict -dlq strict.dlq -release 2
client replay -dlq strict.dlq -group strict -rate 10 -dry-run=false | tail -1
sleep 5; sql "SELECT split_part(event_id, '-', 1) AS producer, count(*) AS events, sum(amount_cents) AS cents FROM applied GROUP BY 1 ORDER BY 1"
CMD
  remove_consumers
  cp -R "$SRC/." "$work/rename"
  # Deliberate: rename in one release, with no expand step.
  sed -i.bak 's/"required": \["schema_version", "event_id", "customer"\],/"required": ["schema_version", "event_id", "customer", "total_cents"],/; s/^  "anyOf".*$/  "title": "rename"/' "$work/rename/schema/order-r2.json"
  rm -f "$work/rename/schema/order-r2.json.bak"
  echo 'The compatibility test in CI: as committed, then (deliberate) with release 2 requiring the new name at once.'
  run <<'CMD'
compat "$SRC"
compat "$work/rename"
CMD
}

members_of() { val "SELECT member || ': ' || count(*) FROM work_log WHERE at > clock_timestamp() - interval '2 s' GROUP BY member ORDER BY member"; }
# takeover SIGNAL: signal member S1, time until S2 is given more partitions.
takeover() {
  local before start
  before=$(docker logs p20-07-cS2 2>&1 | grep -c 'partitions assigned')
  start=$SECONDS
  if [ "$1" = TERM ]; then docker stop -t 20 p20-07-cS1 >/dev/null; else docker kill --signal KILL p20-07-cS1 >/dev/null; fi
  while [ "$(docker logs p20-07-cS2 2>&1 | grep -c 'partitions assigned')" = "$before" ] && [ $((SECONDS - start)) -lt 90 ]; do sleep 1; done
  echo "SIG$1: the other member took over the partitions after about $((SECONDS - start)) s"
  sleep 3
  client lag -group stop -topic stop
}

step_10() {
  local S="-topic stop -group stop -work 20ms -workers 4" producer
  fresh; topic stop 4
  echo '## step 10: stopping a consumer. Predict the takeover time and the repeated work for SIGTERM and for SIGKILL'
  consume cS1 $S; consume cS2 $S
  sleep 5
  client produce -topic stop -n 10000 -rate 100 -prefix stop >/dev/null &
  producer=$!
  sleep 10
  run <<'CMD'
takeover TERM
logs cS1 | grep -E 'stopped polling'
redone
CMD
  consume cS1 $S
  sleep 10
  run <<'CMD'
takeover KILL
CMD
  wait $producer
  until_applied 'stop-%' 10000 60
  run <<'CMD'
redone
val "SELECT 'applied=' || count(*) FROM applied"
CMD
  remove_consumers
}

step_11() {
  echo '## step 11: rebuild it. Delayed retry: the check fails as shipped, then passes with the sealed answer'
  fresh
  mkdir -p "$work/answer"
  base64 -d <"$SRC/rebuild/answer/delayed.go.b64" >"$work/answer/delayed.go" || fail "answer/delayed.go.b64"
  run <<'CMD'
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
CMD
}

step_12() {
  echo '## step 12: footprint'
  fresh; topic foot 4
  consume cF -topic foot -group foot -workers 16
  client produce -topic foot -n 20000 -prefix foot >/dev/null
  run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' $(docker ps -q --filter name=p20-07-)
for c in "$BROKER" "$DB"; do echo "peak of $c, page cache included: $(($(docker exec $c cat /sys/fs/cgroup/memory.peak) / 1048576)) MiB"; done
docker image ls --format '{{.Repository}} {{.Size}}' | grep -E 'kafka|postgres|prom|golang|distroless|p20-07'
cat /proc/pressure/memory
CMD
  remove_consumers
}

setup
for s in ${LAB_ONLY:-2 3 4 5 8 9 10 11 12}; do
  "step_$s"
done
