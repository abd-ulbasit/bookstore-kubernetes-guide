#!/usr/bin/env bash
# Chapter 20.01: a Go service that survives production. Tier A (kind).
#
# What it shows. The service in examples/services/orders, with each fault
# switched back on through BROKEN, then repaired, under the same load: a body
# sent one byte a second, a server-wide WriteTimeout on a streamed answer, a
# paused database, a broker connection per message, load at twice the capacity,
# many callers for one missing item, and shutdown (the unchanged Bookstore
# orders service first). Then, on a kind cluster, a rollout under load and one
# request followed through two services in Tempo.
#
# What it creates. In a temporary directory: the tools and binaries. In Docker:
# containers p20-01-pg and p20-01-mq, published on 127.0.0.1 only, the image
# p20-01/orders:dev, and its own kind cluster p20-01-orders with namespace
# p20-01-app (Pod Security restricted, default-deny NetworkPolicy). It touches
# no other cluster and nothing reaches a cloud. Everything it created is removed
# on exit; pulled images and the Docker build cache stay.
#
# The cluster is disposable: etcd runs with unsafe-no-fsync. Never set that on
# a cluster whose data you need. Database, broker and trace queries are not
# encrypted here (OTLP is); the NetworkPolicy limits who can reach them.
#
# Needs: Linux with docker, curl, jq, openssl, sha256sum and a C compiler (the
# race detector), and ports 8080, 8081, 55432, 55672 and 3200 free. Go, kind
# and kubectl are downloaded at a pinned release and checked.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "lab stopped: $*" >&2; exit 2; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SVC="$REPO/full-guide/examples/services/orders"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$SVC/main.go" ] && [ -f "$PSA" ] || fail "not in the repository: $REPO"
docker info >/dev/null 2>&1 || fail "docker is not reachable"
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq openssl sha256sum gcc awk; do command -v "$t" >/dev/null 2>&1 || fail "missing tool: $t"; done

STATICCHECK_V=v0.8.2 GOVULNCHECK_V=v1.11.0
CLUSTER=p20-01-orders NS=p20-01-app IMG=p20-01/orders:dev
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PG_IMG=postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c # postgres:16
MQ_IMG=rabbitmq@sha256:e582c0bc7766f3342496d8485efb5a1df782b5ce3886ad017e2eaae442311f69 # rabbitmq:3.13-management
TEMPO_IMG=grafana/tempo@sha256:65a5789759435f1ef696f1953258b9bbdb18eb571d5ce711ff812d2e128288a4 # 2.9.0
OTELCOL_IMG=ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0 # 0.167.0

work=$(mktemp -d) || exit 1
mkdir -p "$work/bin" "$work/policies"
export KUBECONFIG="$work/kubeconfig" PATH="$work/bin:$work/go/bin:$PATH"
export GOPATH="$work/gopath" GOCACHE="$work/gocache" GOTOOLCHAIN=local GOFLAGS=-modcacherw
SRV= have_cluster=0 have_containers=0
cleanup() {
  [ -n "$SRV" ] && kill -9 "$SRV" 2>/dev/null
  jobs -p | xargs -r kill 2>/dev/null
  [ "$have_cluster" = 1 ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  if [ "$have_containers" = 1 ]; then
    docker rm -f -v p20-01-pg p20-01-mq >/dev/null 2>&1
    docker image rm "$IMG" >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT
cd "$work" || exit 1
[ -z "$(docker ps -aq --filter name='^p20-01-(pg|mq)$')" ] || fail "containers p20-01-pg or p20-01-mq exist; remove them first"

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) arch=amd64 GO_SHA=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91 KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  Linux-aarch64) arch=arm64 GO_SHA=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  *) fail "this lab runs on Linux, amd64 or arm64" ;;
esac
# get URL SHA256 DEST: a file that does not match its pin is removed and stops the run.
get() {
  curl -fsSL -o "$3" "$1" || fail "download failed: $1"
  echo "$2  $3" | sha256sum -c - >/dev/null 2>&1 || { rm -f "$3"; fail "checksum mismatch: $1"; }
  echo "${1##*/}: sha256 ${2:0:16}... matches the pin"
}
get "https://go.dev/dl/go1.27.5.linux-$arch.tar.gz" "$GO_SHA" go.tgz
get "https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-$arch" "$KIND_SHA" bin/kind
get "https://dl.k8s.io/release/v1.37.2/bin/linux/$arch/kubectl" "$KUBECTL_SHA" bin/kubectl
tar -xzf go.tgz && rm go.tgz && chmod +x bin/kind bin/kubectl || fail "unpack"
echo
run <<'CMD'
go version; kind version; kubectl version --client | head -1; docker version --format 'docker {{.Server.Version}}'; nproc
CMD

echo '## step 2: build the service, start PostgreSQL and RabbitMQ on 127.0.0.1'
PW=$(openssl rand -hex 16) # never printed
have_containers=1
POSTGRES_PASSWORD=$PW docker run -d --name p20-01-pg --user 999:999 --cap-drop=ALL --security-opt=no-new-privileges \
  -e POSTGRES_USER=bookstore -e POSTGRES_DB=bookstore -e POSTGRES_PASSWORD -p 127.0.0.1:55432:5432 "$PG_IMG" >/dev/null || fail "postgres did not start"
RABBITMQ_DEFAULT_PASS=$PW docker run -d --name p20-01-mq --user 999:999 --cap-drop=ALL --security-opt=no-new-privileges \
  -e RABBITMQ_DEFAULT_USER=bookstore -e RABBITMQ_DEFAULT_PASS -p 127.0.0.1:55672:5672 "$MQ_IMG" >/dev/null || fail "rabbitmq did not start"
psql_() { docker exec -i p20-01-pg psql -qtA -h 127.0.0.1 -U bookstore -d bookstore "$@"; }
pg_wait() { for _ in $(seq 120); do psql_ -c 'select 1' >/dev/null 2>&1 && return; sleep 1; done; fail "postgres is not ready"; }
mq_wait() { for _ in $(seq 90); do docker exec p20-01-mq rabbitmq-diagnostics -q check_port_connectivity >/dev/null 2>&1 && return; sleep 2; done; fail "rabbitmq is not ready"; }
pg_wait; mq_wait
psql_ <"$SVC/schema.sql" || fail "schema"
DSN="postgres://bookstore:$PW@127.0.0.1:55432/bookstore?sslmode=disable"
MQ="amqp://bookstore:$PW@127.0.0.1:55672/"
(cd "$SVC" && go build -p 4 -o "$work/bin/" . ./cmd/load) || fail "build"
(cd "$REPO/full-guide/examples/bookstore/app/orders" && go build -o "$work/bin/orders-original" .) || fail "build of the original service"
run <<'CMD'
ls bin | tr '\n' ' '; echo
CMD

echo '## step 3: the gates the code passes: format, vet, staticcheck, tests under the race detector, a fuzz run'
cd "$SVC" || exit 1
STATICCHECK="honnef.co/go/tools/cmd/staticcheck@$STATICCHECK_V" GOVULNCHECK="golang.org/x/vuln/cmd/govulncheck@$GOVULNCHECK_V"
export TEST_DATABASE_URL=$DSN
run <<'CMD'
gofmt -l . ; go vet ./... && echo "gofmt and vet: clean"
go run "$STATICCHECK" ./... && echo "staticcheck: clean"
go test -race -count=1 -v . 2>&1 | grep -E '^(=== RUN   Fuzz|--- |PASS|FAIL|ok)' | sed 's/ ([0-9.]*s)//'
go test -run '^$' -fuzz FuzzDecodeOrder -fuzztime 20s . 2>&1 | tail -3
CMD
echo '## step 3b: deliberate: a goroutine that can never be woken, and the leak check that reports it'
run <<'CMD'
LEAK_ON_PURPOSE=1 go test -count=1 -run TestLeakOnPurpose . 2>&1 | grep -E 'leak|orders\.Test|^FAIL' | sed 's/@ 0x.*//'
CMD
run <<'CMD'
go run "$GOVULNCHECK" ./... 2>&1 | tail -4
CMD
unset TEST_DATABASE_URL
cd "$work" || exit 1

U=http://127.0.0.1:8080
export ADDR=127.0.0.1:8080 DB_DSN=$DSN AMQP_URL=$MQ LOG_LEVEL=error DRAIN_DELAY=0s
# start [NAME=VALUE ...]: run the service with those settings, wait until it answers.
start() {
  printf '$ %s orders &\n' "$*"
  env "$@" orders >>server.log 2>&1 & SRV=$!
  for _ in $(seq 50); do curl -fsS -o /dev/null $U/healthz 2>/dev/null && return; sleep 0.2; done
  tail -5 server.log; fail "the service did not start"
}
stop() { kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=; }
metric() { curl -s --max-time 2 $U/metrics | awk -v n="$1" '$1==n {printf "%d\n", $2}'; }
# Sample goroutines and resident memory every 200 ms; print the highest seen.
peak_start() {
  : >peak
  (while :; do curl -s --max-time 1 $U/metrics | awk '$1=="go_goroutines"{g=$2} $1=="process_resident_memory_bytes"{r=$2} END{if(g)printf "%d %d\n",g,r/1048576}' >>peak; sleep 0.2; done) & SAMPLER=$!
}
peak_stop() { kill "$SAMPLER"; wait "$SAMPLER" 2>/dev/null; awk '$1>g{g=$1} $2>r{r=$2} END{printf "peak goroutines=%d peak resident=%dMiB\n",g,r}' peak; }

echo '## step 4: 500 callers that send their body one byte a second'
for v in no-read-limit ""; do
  echo "# ${v:-repaired: a 1s read deadline for each body}"
  start BROKEN=$v
  for i in 1 2 3; do
    load -slow 500 -for 5s >slow.out & L=$!
    sleep 3
    g=$(metric go_goroutines); c=$(metric http_open_connections)
    wait $L
    echo "run $i: after 3s goroutines=$g open_connections=$c; $(cat slow.out)"
  done
  stop; echo
done
echo '## step 4b: what a refused request is told: a status, and none of the input or the error'
start >/dev/null
run <<'CMD'
curl -s -w ' %{http_code}\n' -d '{"book_id":"; DROP TABLE orders","qty":1}' $U/orders
head -c 100000 /dev/zero | tr '\0' ' ' | curl -s -w ' %{http_code}\n' --data-binary @- $U/orders
CMD
stop

echo '## step 5: a streamed answer of 10 lines (5 seconds) and a server-wide WriteTimeout of 3 seconds'
for v in global-write-timeout ""; do
  echo "# ${v:-repaired: the write deadline moves before each write}"
  start BROKEN=$v
  run <<'CMD'
curl -sN "$U/orders/stream?n=10" >stream.out; echo "curl exit=$? lines=$(wc -l <stream.out) last: $(tail -1 stream.out)"
CMD
  stop
done

echo '## step 6: deliberate: the database is paused for 10 seconds while 200 orders a second arrive'
for v in no-deadline,no-admission no-admission; do
  echo "# BROKEN=$v ($([ $v = no-admission ] && echo 'deadlines and a bounded pool wait, no limiter' || echo 'no deadline anywhere'))"
  for i in 1 2 3; do
    start BROKEN=$v >/dev/null
    curl -s -o /dev/null -d '{"book_id":1,"qty":1}' $U/orders
    docker pause p20-01-pg >/dev/null
    peak_start
    load -rate 200 -for 8s -timeout 30s >load.out & L=$!
    sleep 10
    docker unpause p20-01-pg >/dev/null
    wait $L
    echo "run $i: $(peak_stop); $(cat load.out)"
    stop; pg_wait
  done
  echo
done

echo '## step 7: a broker connection for every message, against one confirmed channel (50 orders a second, 5s)'
for v in dial-per-publish ""; do
  echo "# ${v:-repaired: one connection, publisher confirms}"
  for i in 1 2 3; do
    start BROKEN=$v >/dev/null
    out=$(load -rate 50 -for 5s -timeout 5s)
    echo "run $i: broker connections opened=$(metric amqp_dials_total); $out"
    stop
  done
  echo
done

echo '## step 7b: deliberate: the broker is stopped, then started again'
start LOG_LEVEL=warn
run <<'CMD'
curl -s -d '{"book_id":2,"qty":1}' $U/orders
docker stop p20-01-mq >/dev/null; curl -s -w 'after %{time_total}s\n' -d '{"book_id":2,"qty":1}' $U/orders
psql_ -c "select id, status from orders where book_id = 2 order by id"
docker start p20-01-mq >/dev/null; mq_wait; curl -s -d '{"book_id":2,"qty":1}' $U/orders
echo "broker connections opened since the service started: $(metric amqp_dials_total)"
grep -c "$PW" server.log
grep '"publish order event"' server.log | tail -1 | jq -c 'del(.time)'
CMD
stop

echo '## step 8: twice the capacity. 8 connections x 50ms per insert = at most 160 orders a second; 320 arrive, each caller waits 1s'
export AMQP_URL=
start DB_WORK=50ms >/dev/null
echo "at 120 a second, repaired: $(load -rate 120 -for 5s)"; stop; echo
for v in no-admission,no-pool-limit no-admission ""; do
  case $v in
    no-admission,no-pool-limit) echo "# no limiter, the pool wait bounded only by the 3s request deadline" ;;
    no-admission) echo "# no limiter, at most 200ms waiting for a pool connection" ;;
    *) echo "# limiter: 8 in flight, 16 waiting 100ms, the rest refused at once" ;;
  esac
  start DB_WORK=50ms BROKEN=$v >/dev/null
  for i in 1 2 3; do
    peak_start
    load -rate 320 -for 10s >load.out
    echo "run $i: $(peak_stop); $(cat load.out)"
    sleep 4
  done
  stop; echo
done

echo '## step 9: 200 callers at once ask for the same book, and it is not in the cache'
for v in no-coalesce,no-pool-limit no-pool-limit; do
  echo "# BROKEN=$v"
  for i in 1 2 3; do
    start DB_WORK=100ms BROKEN=$v >/dev/null
    out=$(load -burst 200 -body '' -url $U/books/1 -timeout 10s)
    echo "run $i: queries=$(metric book_queries_total); $out"
    stop
  done
  echo
done
export AMQP_URL=$MQ

echo '## step 10: deliberate: shutdown with a request stuck on a locked table. First the unchanged Bookstore service'
# hold SECONDS: lock the orders table for that long, in the background.
hold() { psql_ -c "BEGIN; LOCK TABLE orders IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep($1); COMMIT;" >/dev/null & HOLD=$!; sleep 1; }
term() { # send SIGTERM to the service, report its exit status and how long it took
  local t0 rc; t0=$(date +%s.%N); kill -TERM "$SRV"; wait "$SRV"; rc=$?; SRV=
  awk -v a="$t0" -v b="$(date +%s.%N)" -v rc="$rc" 'BEGIN{printf "the process exited %.1fs after SIGTERM, status %d\n", b-a, rc}'
}
post99() { curl -s -o /dev/null -w 'the caller got HTTP %{http_code} after %{time_total}s' --max-time 40 -d '{"book_id":99,"qty":1}' $U/orders >curl.out; echo " (curl exit $?)" >>curl.out; }
: >server.log
PORT=8080 orders-original >server.log 2>&1 & SRV=$!
sleep 1
hold 22
post99 & C=$!
sleep 1
term
wait $C; cat curl.out
jq -r 'select(.level=="ERROR") | "log: \(.msg): \(.err)"' server.log
wait $HOLD

echo '## step 10b: the repaired service, the same lock and the same SIGTERM'
: >server.log
start LOG_LEVEL=info DRAIN_DELAY=5s >/dev/null
hold 8
post99 & C=$!
sleep 0.3
term
wait $C; cat curl.out
jq -r 'select(.msg|test("shutdown|insert")) | "log: \(.msg) \(.error_class // "")"' server.log
wait $HOLD; echo

echo '## step 10c: a request longer than the shutdown timeout: a 30 second stream, SIGTERM after 2 seconds'
for v in naive-shutdown ""; do
  echo "# ${v:-repaired: streams are told to end once the drain delay is over}"
  : >server.log
  start DRAIN_DELAY=5s BROKEN=$v >/dev/null
  curl -sN "$U/orders/stream?n=60" >stream.out & C=$!
  sleep 2
  term
  wait $C; echo "curl exit=$? lines=$(wc -l <stream.out) last: $(tail -1 stream.out)"; echo
done
jobs -p | xargs -r kill 2>/dev/null
echo '## step 10d: the memory the two containers of steps 2 to 10 used'
run <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' p20-01-pg p20-01-mq
CMD
docker rm -f -v p20-01-pg p20-01-mq >/dev/null 2>&1
unset ADDR DB_DSN AMQP_URL LOG_LEVEL DRAIN_DELAY

echo '## step 11: a kind cluster, restricted by default, and the image'
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" && fail "a kind cluster named $CLUSTER exists; delete it first"
cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $work/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
YAML
docker build -q -t "$IMG" "$SVC" >/dev/null || fail "image build"
have_cluster=1
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null && echo "image loaded"
CMD
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) fail "the kubectl context is not a kind cluster" ;; esac
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
CMD

# A CA and one certificate each for the Collector and Tempo.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=p20-01-ca -keyout ca.key -out ca.crt >/dev/null 2>&1 || fail "CA"
for n in otel-collector tempo; do
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$n" -keyout $n.key -out $n.csr >/dev/null 2>&1 &&
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 \
    -extfile <(echo "subjectAltName=DNS:$n") -out $n.crt >/dev/null 2>&1 || fail "certificate $n"
done
kubectl create namespace $NS >/dev/null
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted >/dev/null
kubectl -n $NS create secret generic db --from-literal=POSTGRES_PASSWORD="$PW" \
  --from-literal=DB_DSN="postgres://bookstore:$PW@postgres:5432/bookstore?sslmode=disable" \
  --from-literal=AMQP_URL="amqp://bookstore:$PW@rabbitmq:5672/" >/dev/null
for n in otel-collector tempo; do kubectl -n $NS create secret generic $n-tls --from-file=tls.crt=$n.crt --from-file=tls.key=$n.key --from-file=ca.crt=ca.crt >/dev/null; done
kubectl -n $NS create configmap schema --from-file="$SVC/schema.sql" >/dev/null
kubectl -n $NS create configmap ca --from-file=ca.crt >/dev/null

# workload NAME IMAGE UID MEMORY_LIMIT: the baseline every Deployment here
# shares. What differs is patched in below.
cat >tempo.yaml <<'YAML'
server: {http_listen_port: 3200}
distributor:
  receivers:
    otlp:
      protocols:
        grpc:
          endpoint: 0.0.0.0:4317
          tls: {cert_file: /etc/tls/tls.crt, key_file: /etc/tls/tls.key}
storage:
  trace: {backend: local, local: {path: /var/tempo/blocks}, wal: {path: /var/tempo/wal}}
YAML
cat >collector.yaml <<'YAML'
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
        tls: {cert_file: /etc/tls/tls.crt, key_file: /etc/tls/tls.key}
exporters:
  otlp_grpc:
    endpoint: tempo:4317
    tls: {ca_file: /etc/tls/ca.crt}
processors:
  batch: {}
service:
  pipelines:
    traces: {receivers: [otlp], processors: [batch], exporters: [otlp_grpc]}
YAML
kubectl -n $NS create configmap tempo --from-file=tempo.yaml >/dev/null
kubectl -n $NS create configmap collector --from-file=collector.yaml >/dev/null
workload() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      serviceAccountName: $1
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: $3
        runAsGroup: $3
        fsGroup: $3
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: $4}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
# add NAME JSON: merge the container fields and volumes in JSON into the Deployment.
add() {
  workload "$1" "$2" "$3" "$4" | kubectl create --dry-run=client -o json -f - |
    jq --argjson c "$5" --argjson v "$6" '.spec.template.spec.containers[0] |= (. + ($c | del(.volumeMounts)) | .volumeMounts += ($c.volumeMounts // [])) | .spec.template.spec.volumes += $v' |
    kubectl apply -f - >/dev/null
}
add postgres "$PG_IMG" 999 512Mi '{"env":[{"name":"POSTGRES_USER","value":"bookstore"},{"name":"POSTGRES_DB","value":"bookstore"},{"name":"POSTGRES_PASSWORD","valueFrom":{"secretKeyRef":{"name":"db","key":"POSTGRES_PASSWORD"}}},{"name":"PGDATA","value":"/var/lib/postgresql/data/pgdata"}],"readinessProbe":{"exec":{"command":["pg_isready","-h","127.0.0.1","-U","bookstore"]},"periodSeconds":2},"volumeMounts":[{"name":"data","mountPath":"/var/lib/postgresql/data"},{"name":"run","mountPath":"/var/run/postgresql"},{"name":"init","mountPath":"/docker-entrypoint-initdb.d"}]}' \
  '[{"name":"data","emptyDir":{}},{"name":"run","emptyDir":{}},{"name":"init","configMap":{"name":"schema"}}]'
add rabbitmq "$MQ_IMG" 999 1Gi '{"env":[{"name":"RABBITMQ_DEFAULT_USER","value":"bookstore"},{"name":"RABBITMQ_DEFAULT_PASS","valueFrom":{"secretKeyRef":{"name":"db","key":"POSTGRES_PASSWORD"}}}],"readinessProbe":{"tcpSocket":{"port":5672},"periodSeconds":3},"volumeMounts":[{"name":"data","mountPath":"/var/lib/rabbitmq"}]}' \
  '[{"name":"data","emptyDir":{}}]'
add tempo "$TEMPO_IMG" 10001 512Mi '{"args":["-config.file=/etc/tempo/tempo.yaml"],"readinessProbe":{"httpGet":{"path":"/ready","port":3200},"periodSeconds":3},"volumeMounts":[{"name":"cfg","mountPath":"/etc/tempo"},{"name":"tls","mountPath":"/etc/tls"},{"name":"data","mountPath":"/var/tempo"}]}' \
  '[{"name":"cfg","configMap":{"name":"tempo"}},{"name":"tls","secret":{"secretName":"tempo-tls"}},{"name":"data","emptyDir":{}}]'
add otel-collector "$OTELCOL_IMG" 10001 256Mi '{"args":["--config=/etc/otelcol/collector.yaml"],"volumeMounts":[{"name":"cfg","mountPath":"/etc/otelcol"},{"name":"tls","mountPath":"/etc/tls"}]}' \
  '[{"name":"cfg","configMap":{"name":"collector"}},{"name":"tls","secret":{"secretName":"otel-collector-tls"}}]'
for s in postgres:5432 rabbitmq:5672 tempo:4317 otel-collector:4318 orders:8080; do
  kubectl -n $NS create service clusterip "${s%:*}" --tcp="${s#*:}" >/dev/null
done

# Each workload has its own ServiceAccount, none of them with any rights.
for a in postgres rabbitmq tempo otel-collector orders-consumer load; do
  kubectl -n $NS create serviceaccount "$a" >/dev/null
done
kubectl apply -f - >/dev/null <<'YAML' || fail "the orders ServiceAccount"
apiVersion: v1
kind: ServiceAccount
metadata: {name: orders, namespace: p20-01-app}
automountServiceAccountToken: false
YAML
cat >orders.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: orders, namespace: p20-01-app}
spec:
  replicas: 2
  strategy:
    rollingUpdate: {maxUnavailable: 0, maxSurge: 1}
  selector: {matchLabels: {app: orders}}
  template:
    metadata: {labels: {app: orders}}
    spec:
      serviceAccountName: orders
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30 # drain 5s + wait 10s + joining and closing
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: orders
          image: p20-01/orders:dev
          env:
            - name: DB_DSN
              valueFrom: {secretKeyRef: {name: db, key: DB_DSN}}
            - name: AMQP_URL
              valueFrom: {secretKeyRef: {name: db, key: AMQP_URL}}
            - {name: OTEL_SERVICE_NAME, value: orders}
            - {name: LOG_LEVEL, value: debug} # so each refusal is logged with its reason
            - {name: OTEL_EXPORTER_OTLP_ENDPOINT, value: "https://otel-collector:4318"}
            - {name: OTEL_EXPORTER_OTLP_CERTIFICATE, value: /etc/otel/ca.crt}
          ports: [{containerPort: 8080}]
          readinessProbe:
            httpGet: {path: /readyz, port: 8080}
            periodSeconds: 2
          livenessProbe:
            httpGet: {path: /healthz, port: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: ca, mountPath: /etc/otel, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: ca
          configMap: {name: ca}
        - name: tmp
          emptyDir: {}
YAML
# The consumer is the same image with one argument and no port or probe.
kubectl create --dry-run=client -o json -f orders.yaml | jq '
  .metadata.name="orders-consumer" | .spec.replicas=1 | .spec.selector.matchLabels.app="orders-consumer" |
  .spec.template.metadata.labels.app="orders-consumer" |
  .spec.template.spec.serviceAccountName="orders-consumer" |
  .spec.template.spec.containers[0] |= (del(.readinessProbe,.livenessProbe,.ports) | .args=["consume"] |
    (.env[] | select(.name=="OTEL_SERVICE_NAME")).value="orders-consumer")' >consumer.json

cat >netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p20-01-app}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns, namespace: p20-01-app}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
YAML
# allow FROM TO PORT: the two halves of one edge.
allow() {
  cat >>netpol.yaml <<YAML
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: $1-to-$2, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: $1}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {app: $2}}}], ports: [{port: $3}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: $2-from-$1, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: $2}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: $1}}}], ports: [{port: $3}]}]
YAML
}
allow orders postgres 5432; allow orders rabbitmq 5672; allow orders otel-collector 4318
allow orders-consumer rabbitmq 5672; allow orders-consumer otel-collector 4318
allow otel-collector tempo 4317; allow load orders 8080
run <<'CMD'
kubectl apply -f netpol.yaml | wc -l
kubectl -n p20-01-app rollout status deploy/postgres --timeout=240s | tail -1
kubectl -n p20-01-app rollout status deploy/rabbitmq --timeout=240s | tail -1
kubectl -n p20-01-app rollout status deploy/tempo --timeout=240s | tail -1
kubectl -n p20-01-app rollout status deploy/otel-collector --timeout=240s | tail -1
kubectl apply -f orders.yaml -f consumer.json
kubectl -n p20-01-app rollout status deploy/orders --timeout=120s | tail -1
kubectl -n p20-01-app rollout status deploy/orders-consumer --timeout=120s | tail -1
CMD

echo '## step 12: a rollout restart while 100 orders a second arrive'
# The load generator as a Job: the same image, another entry point.
loadjob() {
  kubectl -n $NS delete job load --ignore-not-found --wait >/dev/null
  cat >load.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: load, namespace: $NS}
spec:
  backoffLimit: 0
  template:
    metadata: {labels: {app: load}}
    spec:
      restartPolicy: Never
      serviceAccountName: load
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: load
          image: $IMG
          command: ["/load", "-url", "http://orders:8080/orders", "-rate", "100", "-for", "40s", "-timeout", "5s"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
  kubectl apply -f load.yaml >/dev/null
}
rollouts() {
  for i in 1 2 3; do
    loadjob
    # Follow the Pods that are about to be replaced, so their last lines are kept.
    : >pods.log
    for p in $(kubectl -n $NS get pods -l app=orders -o name); do kubectl -n $NS logs -f --since=1s "$p" >>pods.log 2>/dev/null & done
    kubectl -n $NS wait --for=condition=Ready pod -l job-name=load --timeout=60s >/dev/null
    sleep 8
    kubectl -n $NS rollout restart deploy/orders >/dev/null
    kubectl -n $NS rollout status deploy/orders --timeout=90s >/dev/null || echo "rollout did not finish"
    kubectl -n $NS wait --for=condition=complete job/load --timeout=90s >/dev/null
    echo "run $i: $(kubectl -n $NS logs job/load)"
    kubectl -n $NS logs -l app=orders --tail=-1 --since=60s >>pods.log
    why=$(jq -r 'select(.error_class) | "\(.msg)/\(.error_class)"' pods.log 2>/dev/null | sort | uniq -c | tr -s ' \n' ' ')
    echo "  Pod log lines kept: $(wc -l <pods.log), refusal reasons in them: ${why:-none}"
    sleep 10
  done
  echo
}
kubectl -n $NS set env deploy/orders BROKEN=naive-shutdown >/dev/null
kubectl -n $NS rollout status deploy/orders --timeout=120s >/dev/null
echo '# BROKEN=naive-shutdown: the listener closes the moment SIGTERM arrives'
rollouts
kubectl -n $NS set env deploy/orders BROKEN- >/dev/null
kubectl -n $NS rollout status deploy/orders --timeout=120s >/dev/null
echo '# repaired: 5s of drain delay, then Shutdown'
rollouts

echo '## step 13: one request through two services. The caller sends its own traceparent'
kubectl -n $NS delete job load --ignore-not-found --wait >/dev/null
# A port-forward goes through the kubelet, so it is not stopped by the policies.
kubectl -n $NS port-forward deploy/orders 8081:8080 >/dev/null 2>&1 & PF1=$!
kubectl -n $NS port-forward deploy/tempo 3200:3200 >/dev/null 2>&1 & PF2=$!
for _ in $(seq 50); do curl -fsS -o /dev/null http://127.0.0.1:8081/healthz 2>/dev/null && curl -fsS -o /dev/null http://127.0.0.1:3200/ready 2>/dev/null && break; sleep 0.5; done
run <<'CMD'
curl -s -H 'traceparent: 00-11111111111111111111111111111111-2222222222222222-01' -d '{"book_id":7,"qty":3}' http://127.0.0.1:8081/orders | tee order.json
CMD
id=$(jq -r .order_id order.json)
sleep 8
TID=$(kubectl -n $NS logs -l app=orders --tail=-1 | jq -r --argjson id "${id:-0}" 'select(.msg=="order placed" and .order_id==$id) | .trace_id' | head -1)
[ -n "$TID" ] || echo "no log line for order $id"
run <<'CMD'
kubectl -n p20-01-app logs -l app=orders --tail=-1 | grep "$TID" | jq -c 'del(.time)'
kubectl -n p20-01-app logs -l app=orders-consumer --tail=-1 | grep "$TID" | jq -c 'del(.time)'
CMD
for _ in $(seq 20); do
  curl -fsS "http://127.0.0.1:3200/api/traces/$TID" >trace.json 2>/dev/null && [ "$(jq '[.batches[].scopeSpans[].spans[]]|length' trace.json)" -ge 5 ] && break
  sleep 3
done
echo "the trace from Tempo (service, span, kind, parent span; links show the caller's trace ID):"
jq -r '
  def hex: @base64d | explode | map([./16|floor, .%16] | map("0123456789abcdef"[.:.+1]) | add) | add;
  [.batches[] | (.resource.attributes[] | select(.key=="service.name").value.stringValue) as $s
    | .scopeSpans[].spans[] | . + {service: $s}] as $all
  | ($all | map({key: .spanId, value: .name}) | from_entries) as $names
  | $all | sort_by(.startTimeUnixNano)[]
  | "\(.service)  \(.name)  \(.kind | ltrimstr("SPAN_KIND_"))  parent=\($names[.parentSpanId // ""] // "none")"
    + (if .links then "  links=" + ([.links[].traceId | @text] | length | tostring) else "" end)' trace.json
echo "trace ID of these spans is the caller's: $([ "$TID" = 11111111111111111111111111111111 ] && echo yes || echo no)"
echo "linked trace ID: $(jq -r '[.batches[].scopeSpans[].spans[].links[]?.traceId][0]' trace.json | base64 -d | od -An -tx1 | tr -d ' \n')"
echo
echo '## step 13b: the duration histogram of one Pod: a series for each route and status, never for a path or an ID'
run <<'CMD'
curl -s http://127.0.0.1:8081/books/7; curl -s http://127.0.0.1:8081/books/8; curl -s http://127.0.0.1:8081/metrics | grep '^http_request_duration_seconds_count'
CMD
kill $PF1 $PF2 2>/dev/null

echo '## step 14: deliberate: a Pod labelled like the load generator calls the Collector, which only the two services may reach'
sed 's#name: load, namespace#name: probe, namespace#; s#command: \[.*\]#command: ["/load", "-url", "http://otel-collector:4318", "-body", "", "-burst", "1", "-timeout", "3s"]#' load.yaml >probe.yaml
kubectl apply -f probe.yaml >/dev/null && kubectl -n $NS wait --for=condition=complete job/probe --timeout=60s >/dev/null
run <<'CMD'
kubectl -n p20-01-app logs job/probe
CMD

echo '## step 15: no password in any log, then the footprint and cleanup'
run <<'CMD'
kubectl -n p20-01-app logs -l 'app in (orders,orders-consumer)' --tail=-1 --prefix | grep -c "$PW"
kubectl -n p20-01-app get pods --no-headers | awk '{print $1, $2, $3, $4}'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' $(kind get nodes --name "$CLUSTER")
docker exec p20-01-orders-control-plane crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"]=="p20-01-app" and .memory.workingSetBytes.value != null) | {n: .attributes.metadata.name, p: .attributes.labels["io.kubernetes.pod.name"], m: (.memory.workingSetBytes.value|tonumber/1048576|floor)}] | (sort_by(.p)[] | "\(.p) \(.m)MiB"), "Pods of the lab: \(map(.m)|add)MiB"'
cat /proc/pressure/memory
CMD
run <<'CMD'
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; kind get clusters
CMD
have_cluster=0
echo "lab finished after ${SECONDS}s"
