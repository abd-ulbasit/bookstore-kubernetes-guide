#!/usr/bin/env bash
# Chapters 13.05 and 13.06: one row through Debezium, without a cluster. Tier A:
# PostgreSQL, one Kafka broker and one Kafka Connect worker run as containers.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote one.
# It creates containers named p13-05-*, the volumes p13-05-data and
# p13-05-connect and an internal network p13-05-net (no route out, no published
# port), and removes them all on exit. Nothing reaches a cloud. It needs docker,
# curl, openssl, python3, about 2 GB of disk and 2.5 GiB of memory. One broker
# and no TLS are for this lab only.
#
# The images are pinned by digest and the Debezium plugin by its SHA-512. The
# Connect worker is the one in the Kafka image, with the plugin from Maven
# Central, a file that does not change once it is published. Debezium's own
# image cannot be pinned for long: quay.io rebuilds its tag 3.8.0.Final nearly
# every night and lets the older digests expire, so a pin made one day answered
# 404 the next. Tag history:
# https://quay.io/api/v1/repository/debezium/connect/tag/?specificTag=3.8.0.Final&onlyActiveTags=false
#
# What it shows:
#   1  Kafka Connect with the PostgreSQL connector, and a role that may replicate
#   2  13.05: a row in books becomes a message in books.cdc
#   3  13.06: the outbox event router as the chapter's fragment sets it (deliberate
#      failure), then with the columns of the guide's outbox table named
#
# The Meilisearch sink and the Strimzi resources of 13.05 are not run here.
set +e

run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

# apache/kafka:4.4.0, postgres:16.16-alpine, curlimages/curl:8.9.1
KAFKA=apache/kafka@sha256:833b867a9585a141da455dc2b57431c65cbccb27f11c91f694444cca9f777e0f
PG=postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
CURL=curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4
PLUGIN=debezium-connector-postgres-3.8.0.Final-plugin.tar.gz
PLUGIN_URL=https://repo1.maven.org/maven2/io/debezium/debezium-connector-postgres/3.8.0.Final/$PLUGIN
PLUGIN_SHA512=600d5d9de7ae7a40ad5b5ffd7b8dc02a59b70e5bb9c69ea95091ffe164df07d30394f546544575a430c4362e9c763282b2bca7019f71932d07ed05d59537cba5
NET=p13-05-net VOL=p13-05-data CONVOL=p13-05-connect BROKER=p13-05-kafka DB=p13-05-db CON=p13-05-connect

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
DDL="$REPO/full-guide/examples/bookstore-platform/payments/outbox-ddl.sql"
[ -f "$DDL" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl openssl python3; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
for o in "$BROKER" "$DB" "$CON" "$NET" "$VOL"; do
  docker inspect "$o" >/dev/null 2>&1 && { echo "refusing to run: $o already exists; remove it first" >&2; exit 2; }
done

WORK=$(mktemp -d) || exit 2
cleanup() {
  rm -f "$WORK/$PLUGIN"; rmdir "$WORK"
  docker rm -f -v "$CON" "$BROKER" "$DB" >/dev/null 2>&1
  docker volume rm "$VOL" "$CONVOL" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
}
trap cleanup EXIT

sql() { docker exec -i -u 70 "$DB" psql -X -q -U postgres -d bookstore_platform -v ON_ERROR_STOP=1 "$@" 2>&1; }
kt() { local tool=$1; shift; docker exec -i "$BROKER" "/opt/kafka/bin/$tool.sh" --bootstrap-server "$BROKER:9092" "$@"; }
# The Kafka image has no curl, so requests to Connect come from a second
# container in the same network namespace.
rest() { docker run --rm -i --network "container:$CON" --cap-drop ALL --security-opt no-new-privileges --read-only "$CURL" -s "$@"; }
# message TOPIC: the first record, with its key and headers.
message() {
  kt kafka-console-consumer --topic "$1" --from-beginning --max-messages 1 --timeout-ms 30000 \
    --formatter-property print.headers=true --formatter-property print.key=true 2>/dev/null
}
# state NAME: the connector and task state, and the last line that says why.
state() {
  rest "http://localhost:8083/connectors/$1/status" |
    python3 -c 'import json,sys
s=json.load(sys.stdin)
print(s["name"], "connector=" + s["connector"]["state"], " ".join("task=" + t["state"] for t in s["tasks"]))
for t in s["tasks"]:
    why=[l for l in t.get("trace","").splitlines() if l.startswith("Caused by:")]
    if why: print(why[-1][:200])'
}
# connector NAME SLOT TABLE EXTRA-JSON: what both connectors share.
connector() {
  printf '{"connector.class":"io.debezium.connector.postgresql.PostgresConnector","tasks.max":"1",
    "database.hostname":"%s","database.port":"5432","database.user":"debezium",
    "database.password":"${env:DEBEZIUM_PASSWORD}","database.dbname":"bookstore_platform",
    "plugin.name":"pgoutput","slot.name":"%s","publication.name":"%s",
    "publication.autocreate.mode":"disabled","snapshot.mode":"initial",
    "topic.prefix":"%s","table.include.list":"%s",%s}' "$DB" "$2" "$2" "$1" "$3" "$4" |
    rest -X PUT -H 'Content-Type: application/json' --data @- -o /dev/null -w "PUT $1: HTTP %{http_code}\n" "http://localhost:8083/connectors/$1/config"
}

echo '## step 1: PostgreSQL with logical WAL, one broker, one Connect worker'
POSTGRES_PASSWORD=$(openssl rand -hex 16) DEBEZIUM_PASSWORD=$(openssl rand -hex 16)
export POSTGRES_PASSWORD DEBEZIUM_PASSWORD
for i in "$KAFKA" "$PG" "$CURL"; do docker pull -q "$i" >/dev/null || fail "could not pull $i"; done
run <<'CMD'
curl -fsSL --retry 3 -o "$WORK/$PLUGIN" "$PLUGIN_URL"
openssl dgst -sha512 -r "$WORK/$PLUGIN" | cut -d' ' -f1
CMD
[ "$(openssl dgst -sha512 -r "$WORK/$PLUGIN" | cut -d' ' -f1)" = "$PLUGIN_SHA512" ] || fail "the plugin is not the file this script expects"
echo "The checksum is the pinned one."; echo
docker network create --internal "$NET" >/dev/null || fail "no network"
docker run -d --name "$DB" --network "$NET" --user 70:70 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --tmpfs /tmp --tmpfs /var/run/postgresql:uid=70,gid=70 \
  --memory 512m -v "$VOL":/var/lib/postgresql/data -e POSTGRES_PASSWORD \
  -e POSTGRES_DB=bookstore_platform "$PG" -c wal_level=logical >/dev/null || fail "the database did not start"
docker run -d --name "$BROKER" --network "$NET" --user 1000:1000 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --memory 1g \
  --tmpfs /tmp:exec --tmpfs /opt/kafka/config:uid=1000,gid=1000 --tmpfs /opt/kafka/logs:uid=1000,gid=1000 \
  -e KAFKA_HEAP_OPTS='-Xms512m -Xmx512m' -e KAFKA_NODE_ID=1 -e KAFKA_PROCESS_ROLES=broker,controller \
  -e KAFKA_LISTENERS=PLAINTEXT://:9092,CONTROLLER://:9093 \
  -e KAFKA_ADVERTISED_LISTENERS=PLAINTEXT://$BROKER:9092 \
  -e KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER \
  -e KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT \
  -e KAFKA_CONTROLLER_QUORUM_VOTERS=1@localhost:9093 -e KAFKA_LOG_DIRS=/var/lib/kafka/data \
  -e KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=1 -e KAFKA_OFFSETS_TOPIC_NUM_PARTITIONS=4 \
  -e KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=1 -e KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=1 \
  -e KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR=1 \
  "$KAFKA" >/dev/null || fail "the broker did not start"
for _ in $(seq 1 60); do docker exec "$DB" pg_isready -q -h 127.0.0.1 && break; sleep 1; done
for _ in $(seq 1 60); do kt kafka-topics --list >/dev/null 2>&1 && break; sleep 2; done
# The volume gets the plugin and the worker's configuration. The worker mounts it
# read-only.
fill() { docker run --rm -i --network none --user 0:0 --cap-drop ALL --security-opt no-new-privileges --read-only -v "$CONVOL":/connect --entrypoint sh "$KAFKA" -c "$1"; }
fill 'mkdir /connect/plugins && tar -xz --no-same-owner -C /connect/plugins' <"$WORK/$PLUGIN" || fail "the plugin was not unpacked"
fill 'cat >/connect/worker.properties' <<PROPERTIES || fail "the worker's configuration was not written"
bootstrap.servers=$BROKER:9092
group.id=cdc
plugin.path=/connect/plugins
config.storage.topic=connect-configs
offset.storage.topic=connect-offsets
status.storage.topic=connect-status
config.storage.replication.factor=1
offset.storage.replication.factor=1
status.storage.replication.factor=1
key.converter=org.apache.kafka.connect.json.JsonConverter
value.converter=org.apache.kafka.connect.json.JsonConverter
key.converter.schemas.enable=false
value.converter.schemas.enable=false
config.providers=env
config.providers.env.class=org.apache.kafka.common.config.provider.EnvVarConfigProvider
PROPERTIES
docker run -d --name "$CON" --network "$NET" --user 1000:1000 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --memory 1g \
  --tmpfs /tmp:exec --tmpfs /opt/kafka/logs:uid=1000,gid=1000 -v "$CONVOL":/connect:ro \
  -e DEBEZIUM_PASSWORD -e KAFKA_HEAP_OPTS='-Xms256m -Xmx512m' \
  --entrypoint /opt/kafka/bin/connect-distributed.sh "$KAFKA" /connect/worker.properties >/dev/null || fail "Connect did not start"
for _ in $(seq 1 90); do rest -f http://localhost:8083/connectors >/dev/null 2>&1 && break; sleep 2; done
rest -f http://localhost:8083/connectors >/dev/null 2>&1 || { docker logs "$CON" 2>&1 | tail -30; fail "Connect not ready"; }

# The DDL of 13.06 grants to two roles that must exist first.
sql -c "CREATE ROLE outbox" -c "CREATE ROLE payments_worker" >/dev/null || fail "roles"
sql -f - <"$DDL" >/dev/null || fail "outbox-ddl.sql"
sql >/dev/null <<SQL || fail "books, the role and the publications"
CREATE TABLE books (id text PRIMARY KEY, title text NOT NULL, author text NOT NULL, price numeric(8,2) NOT NULL, tenant_id text NOT NULL);
CREATE ROLE debezium LOGIN REPLICATION PASSWORD '$DEBEZIUM_PASSWORD';
GRANT USAGE ON SCHEMA bookstore_platform TO debezium;
GRANT SELECT ON books, bookstore_platform.outbox TO debezium;
CREATE PUBLICATION books_pub FOR TABLE books;
CREATE PUBLICATION outbox_asis FOR TABLE bookstore_platform.outbox;
CREATE PUBLICATION outbox_named FOR TABLE bookstore_platform.outbox;
SQL
run <<'CMD'
rest http://localhost:8083/connector-plugins | tr '}' '\n' | grep -o 'postgresql.PostgresConnector[^}]*'
sql -At -c "SELECT rolname || ' superuser=' || rolsuper || ' replication=' || rolreplication FROM pg_roles WHERE rolname = 'debezium'" -c "SHOW wal_level"
CMD

echo '## step 2: 13.05: a row in books becomes a message in books.cdc'
connector books books_pub public.books '"transforms":"route,unwrap",
  "transforms.route.type":"org.apache.kafka.connect.transforms.RegexRouter",
  "transforms.route.regex":"books\\.public\\.books","transforms.route.replacement":"books.cdc",
  "transforms.unwrap.type":"io.debezium.transforms.ExtractNewRecordState",
  "transforms.unwrap.delete.tombstone.handling.mode":"tombstone",
  "decimal.handling.mode":"string"'
sleep 15
run <<'CMD'
state books
sql -c "INSERT INTO books VALUES ('k8s-in-action', 'Kubernetes in Action', 'Marko Luksa', 49.99, 'acme-books')"
message books.cdc
sql -At -c "SELECT slot_name, plugin, active FROM pg_replication_slots ORDER BY 1"
CMD

echo '## step 3: 13.06: the outbox event router. Deliberate failure: the fragment as the chapter first had it'
ROUTER='"transforms":"outbox","transforms.outbox.type":"io.debezium.transforms.outbox.EventRouter","transforms.outbox.route.by.field":"aggregate"'
echo "ROUTER=$ROUTER"
connector asis outbox_asis bookstore_platform.outbox "$ROUTER"
sleep 15
run <<'CMD'
sql -c "INSERT INTO bookstore_platform.outbox (event_id, aggregate, aggregate_id, event_type, payload, tenant_id) VALUES ('6f1c1d2e-0000-4000-8000-000000000001', 'orders', 'order-17', 'OrderPlaced', '{\"schema_version\":1,\"total_cents\":4999}', 'acme-books')"
sleep 10; state asis
CMD
rest -X DELETE http://localhost:8083/connectors/asis
echo 'The router looks for columns named id and aggregateid. Name the columns this table has.'
NAMED="$ROUTER,"'"transforms.outbox.table.field.event.id":"event_id","transforms.outbox.table.field.event.key":"aggregate_id","transforms.outbox.table.expand.json.payload":"true","value.converter":"org.apache.kafka.connect.json.JsonConverter","value.converter.schemas.enable":"false"'
echo "NAMED=$NAMED"
connector named outbox_named bookstore_platform.outbox "$NAMED"
sleep 15
run <<'CMD'
state named
message outbox.event.orders
CMD

echo '## step 4: footprint'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' "$BROKER" "$DB" "$CON"
cat /proc/pressure/memory
CMD
