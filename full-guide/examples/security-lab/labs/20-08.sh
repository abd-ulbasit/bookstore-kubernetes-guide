#!/usr/bin/env bash
# Chapter 20.08: a process that takes days. Tier A (kind).
#
# One bookstore order process (reserve stock, charge, book the parcel, wait for
# "shipped", finish; or undo) is run first as a function in a service and then
# as a Temporal workflow, and both are killed while they work. A fake provider
# counts every call per order, and every number below comes from it, from the
# Temporal server or from PostgreSQL.
#
#   1  the function in a service, killed during 50 orders
#   2  the workflow, killed the same way; then an activity with no key
#   3  one history, replay, a clock in workflow code, workflowcheck
#   4  timeouts, retries, a heartbeat, an error that is not retried
#   5  undo: declined card, cancel, a refund that keeps failing
#   6  a timer, and three days in a test
#   7  a code change with 30 orders open: broken, patched, replay test, versioning
#   8  rollout, server down, backlog, retention, restored backup, shard count
#   9  what the history holds, and a payload codec
#   10 who can reach the server, before and after a NetworkPolicy; the schema
#      upgrade under that policy
#   11 "Rebuild it": the acceptance checks, as shipped and with the answer
#
# It creates namespaces p20-08-temporal, p20-08-shop and p20-08-other (all
# restricted), and builds one image with docker and loads it into the cluster.
# It runs only against a kind cluster you own or were given: the kubectl context
# must start with kind-. Nothing reaches a cloud. The killing is done with
# docker exec on the kind node, so the Docker engine must be local.
#
# LAB_ONLY="4 5" runs the set-up and only those steps.
set +e

run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "stopping: $*" >&2; exit 2; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC=$REPO/full-guide/examples/services/fulfilment
[ -f "$SRC/order.go" ] || fail "not in the repository: $REPO"
for t in docker kubectl kind jq openssl; do command -v $t >/dev/null 2>&1 || fail "$t is not installed"; done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) fail "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) fail "refusing to run: the Docker context points at a remote engine" ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) fail "the kubectl context is '$ctx', not a kind cluster" ;; esac
CLUSTER=${ctx#kind-}
NODES=$(kind get nodes --name "$CLUSTER" 2>/dev/null)
[ -n "$NODES" ] || fail "kind has no nodes for cluster $CLUSTER"
for n in $NODES; do docker exec "$n" sh -c 'command -v pkill' >/dev/null 2>&1 || fail "no pkill on node $n"; done

TNS=p20-08-temporal
SHOP=p20-08-shop
OTHER=p20-08-other
IMAGE=p20-08/fulfilment:1
SERVER=temporalio/server:1.33.0@sha256:186e82429c2c22489a82cd1ef38f22b101d3b9e06a4e1d88b662061587182518
ADMIN=temporalio/admin-tools:1.33.0@sha256:6a92ffde3fd4d949204e3216b0c749bcc536b2902ec808ea665059762fcca27f
UI=temporalio/ui:2.61.0@sha256:182cf87609221e4629beb63e81642c04933b4527681f2ac0a669188e4cd2901a
POSTGRES=postgres:18.6-alpine@sha256:9ba53c7d41ea093baf5c1ba635ba5434c4f979880527d49bb7d9237d3193085b

work=$(mktemp -d) || exit 1
cleanup() {
  kubectl delete ns $TNS $SHOP $OTHER --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
cd "$work" || exit 1

# Shorthands the rest of the lab uses.
tp() { kubectl -n $TNS exec deploy/admin -- temporal "$@"; }
shop() { kubectl -n $SHOP exec deploy/client -- fulfilment "$@"; }
summary() { shop get "/summary?prefix=$1"; }
calls() { shop get "/calls/$1"; }
sql() { kubectl -n $TNS exec -i deploy/postgres -- psql -U temporal -v ON_ERROR_STOP=1 -At -d "${2:-temporal}" -c "$1"; }
running() { tp workflow count --query "ExecutionStatus='Running' AND WorkflowId STARTS_WITH '$1'" 2>/dev/null | awk '{print $NF}'; }

# wait_done PREFIX SECONDS: wait until no run with that ID prefix is open.
wait_done() {
  local start=$SECONDS
  while [ "$(running "$1")" != 0 ]; do
    if [ $((SECONDS - start)) -ge "$2" ]; then echo "still open after $2 s: $(running "$1")"; return 1; fi
    sleep 3
  done
  echo "no run with prefix $1 is open (waited $((SECONDS - start)) s)"
}

# wait_for SECONDS COMMAND...: wait until the command succeeds.
wait_for() {
  local i n=$1; shift
  for i in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}

# crash APP: SIGKILL every process of that role on the node, as a lost machine
# or an out-of-memory kill would, then replace the Pods so that no restart
# backoff is counted. Deleting the Pod alone would let the worker shut down
# politely.
crash() {
  local n
  for n in $NODES; do docker exec "$n" pkill -KILL -f "^fulfilment $1" >/dev/null 2>&1; done
  kubectl -n $SHOP delete pod -l app="$1" --grace-period=0 --force >/dev/null 2>&1
}
kill_loop() {
  local i
  for i in 1 2 3 4; do sleep 7; crash "$1"; echo "kill $i of app=$1 (SIGKILL)"; done
}

ns() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
}

# app NAME REPLICAS ARGS-JSON [ENV-JSON]: one Deployment of the program. It
# needs no ServiceAccount token: it never calls the Kubernetes API.
app() {
  local name=$1 replicas=$2 args=$3 envs=${4:-[]} keymount="" keyvolume=""
  # The codec key goes to the Pods that start and run workflows, and no other:
  # an optional Secret that appears later is projected into running Pods.
  case $name in
    client|worker*)
      keymount='- {name: codec, mountPath: /etc/codec, readOnly: true}'
      keyvolume='- {name: codec, secret: {secretName: codec-key, optional: true, defaultMode: 0440}}' ;;
  esac
  cat >"$name.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $name
  namespace: $SHOP
spec:
  replicas: $replicas
  selector:
    matchLabels: {app: $name}
  template:
    metadata:
      labels: {app: $name, part-of: fulfilment}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $IMAGE
          imagePullPolicy: Never
          args: $args
          env: $envs
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            $keymount
      volumes:
        - name: tmp
          emptyDir: {}
        $keyvolume
YAML
  kubectl apply -f "$name.yaml" >/dev/null || fail "apply $name"
}
rolled() { kubectl -n "${2:-$SHOP}" rollout status deploy/"$1" --timeout=180s >/dev/null || fail "$1 did not roll out"; }
# worker [ENV-JSON]: the two workers of the main task queue.
worker() { app worker 2 '["worker"]' "${1:-[]}"; rolled worker; }
service() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $2}
spec:
  selector: {app: $1}
  ports: [{port: $3, targetPort: $3}]
YAML
}

# The shop's namespace: nothing in or out but what the program uses. naive is
# step 1's service without an engine; worker-v1 and -v2 are step 7e's.
shop_policies() {
  cat >shop-policy.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $SHOP}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns, namespace: $SHOP}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: program, namespace: $SHOP}
spec:
  podSelector:
    matchExpressions:
      - {key: app, operator: In, values: [client, worker, worker-v1, worker-v2]}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: $TNS}
          podSelector:
            matchLabels: {app: temporal}
      ports: [{port: 7233}]
    - to:
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [provider, naive]}
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: naive, namespace: $SHOP}
spec:
  podSelector:
    matchLabels: {app: naive}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: client}
      ports: [{port: 8080}]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: provider}
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: provider, namespace: $SHOP}
spec:
  podSelector:
    matchLabels: {app: provider}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [client, naive, worker, worker-v1, worker-v2]}
      ports: [{port: 8080}]
YAML
  kubectl apply -f shop-policy.yaml >/dev/null || fail "shop NetworkPolicy"
}

setup_shop() {
  echo "## set up: the image (gofmt, vet and the tests with the race detector run in it)"
  run <<'CMD'
docker build -q -t $IMAGE "$SRC"
CMD
  docker image inspect $IMAGE >/dev/null 2>&1 || fail "the image was not built"
  kind load docker-image $IMAGE --name "$CLUSTER" >/dev/null 2>&1 || fail "kind load"
  ns $SHOP
  shop_policies
  app provider 1 '["provider"]'
  service provider $SHOP 8080
  app client 1 '["idle"]'
  rolled provider; rolled client
}

setup_temporal() {
  echo "## set up: PostgreSQL, the schema, the server and an operator Pod"
  ns $TNS
  openssl rand -hex 24 | tr -d '\n' >dbpw # a trailing newline would be part of the password
  kubectl -n $TNS create secret generic db --from-file=password=dbpw >/dev/null || fail secret
  rm -f dbpw
  cat >postgres.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: postgres, namespace: $TNS}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: postgres}
  template:
    metadata:
      labels: {app: postgres}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        fsGroup: 70
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: postgres
          image: $POSTGRES
          env:
            - {name: POSTGRES_USER, value: temporal}
            - {name: POSTGRES_DB, value: postgres}
            - name: POSTGRES_PASSWORD
              valueFrom: {secretKeyRef: {name: db, key: password}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 768Mi}
          readinessProbe:
            exec: {command: [pg_isready, -h, 127.0.0.1, -U, temporal]}
            periodSeconds: 2
          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        # Lab only: the database is gone with the Pod.
        - {name: data, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
YAML
  kubectl apply -f postgres.yaml >/dev/null || fail postgres
  service postgres $TNS 5432
  rolled postgres $TNS

  cat >schema.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: schema, namespace: $TNS}
spec:
  backoffLimit: 4
  template:
    metadata:
      labels: {app: schema}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: schema
          image: $ADMIN
          command: [sh, -ec]
          args:
            - |
              for db in temporal temporal_visibility; do
                kind=temporal; [ \$db = temporal ] || kind=visibility
                t="temporal-sql-tool --plugin postgres12 --ep postgres -p 5432 -u temporal --db \$db"
                \$t create-database
                \$t setup-schema -v 0.0
                \$t update-schema --schema-name postgresql/v12/\$kind
              done
          env:
            - name: SQL_PASSWORD
              valueFrom: {secretKeyRef: {name: db, key: password}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl apply -f schema.yaml >/dev/null || fail schema
  kubectl -n $TNS wait --for=condition=complete job/schema --timeout=240s >/dev/null || { kubectl -n $TNS logs job/schema | tail -20; fail "schema job"; }

  # One process with all four server roles (frontend, history, matching, worker):
  # the smallest deployment that keeps its state in a real database.
  cat >server.yaml <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: dynamic, namespace: $TNS}
data:
  docker.yaml: "{}"
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: temporal, namespace: $TNS}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: temporal}
  template:
    metadata:
      labels: {app: temporal}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: server
          image: $SERVER
          env:
            - {name: DB, value: postgres12}
            - {name: POSTGRES_SEEDS, value: postgres}
            - {name: POSTGRES_USER, value: temporal}
            - name: POSTGRES_PWD
              valueFrom: {secretKeyRef: {name: db, key: password}}
            - {name: NUM_HISTORY_SHARDS, value: "4"}
            - name: BIND_ON_IP
              valueFrom: {fieldRef: {fieldPath: status.podIP}}
            - {name: DYNAMIC_CONFIG_FILE_PATH, value: /etc/temporal/dynamic/docker.yaml}
            - {name: LOG_LEVEL, value: warn}
          ports: [{containerPort: 7233}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 200m, memory: 256Mi}
            limits: {memory: 1Gi}
          readinessProbe:
            tcpSocket: {port: 7233}
            periodSeconds: 2
          volumeMounts:
            - {name: dynamic, mountPath: /etc/temporal/dynamic, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: dynamic, configMap: {name: dynamic}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: admin, namespace: $TNS}
spec:
  replicas: 1
  selector:
    matchLabels: {app: admin}
  template:
    metadata:
      labels: {app: admin}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: admin
          image: $ADMIN
          env:
            - {name: TEMPORAL_ADDRESS, value: "temporal:7233"}
            - {name: TEMPORAL_NAMESPACE, value: bookstore}
            - {name: HOME, value: /tmp}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl apply -f server.yaml >/dev/null || fail server
  service temporal $TNS 7233
  rolled temporal $TNS; rolled admin $TNS
  wait_for 120 tp operator cluster health || fail "the server is not healthy"
  wait_for 60 tp operator namespace create --retention 72h -n bookstore || fail "namespace create"
  wait_for 60 tp operator namespace describe -n bookstore || fail "namespace describe"
  sleep 15 # the server's services cache the namespace list
  run <<'CMD'
kubectl -n $TNS get deploy,job
tp operator cluster health
CMD
  # The address as the program inside the shop sees it.
  TADDR=temporal.$TNS:7233
}
TADDR=temporal.p20-08-temporal:7233
ENV_T="{name: TEMPORAL_ADDRESS, value: '$TADDR'}"
# envs EXTRA...: the env list of a worker or client.
envs() { local out="$ENV_T" e; for e in "$@"; do out="$out, $e"; done; echo "[$out]"; }
kv() { echo "{name: $1, value: '$2'}"; }
# shop_temporal: the client and two v1 workers, pointed at the server.
shop_temporal() {
  app client 1 '["idle"]' "$(envs)"; rolled client
  worker "$(envs)"
}

step1() {
  echo "## step 1: no engine, the process is a function in a service; kill it during 50 orders"
  app naive 1 '["naive"]'; rolled naive
  service naive $SHOP 8080
  run <<'CMD'
(shop drive -mode naive -prefix naive -n 50 -every 600ms -ship-after 5s -book-seconds 2 >drive.out) & d=$!
kill_loop naive
wait $d; cat drive.out
sleep 10
summary naive-
CMD
  kubectl -n $SHOP delete deploy naive >/dev/null 2>&1
}

step2() {
  shop_temporal
  echo "## step 2a: the same process as a workflow, both workers killed the same way"
  run <<'CMD'
(shop drive -prefix wf -n 50 -every 600ms -ship-after 5s -book-seconds 2 >drive.out) & d=$!
kill_loop worker
wait $d; cat drive.out
rolled worker
wait_done wf- 240
summary wf-
CMD
  echo "## step 2b: the charge reaches the provider and the answer is lost, with an idempotency key"
  run <<'CMD'
shop drive -prefix keyed -n 10 -card lost-reply -ship-after 2s
wait_done keyed- 90
summary keyed-
calls keyed-001
CMD
  echo "## step 2c (deliberate): the same orders with the key taken off the charge"
  worker "$(envs "$(kv NO_CHARGE_KEY true)")"
  run <<'CMD'
shop drive -prefix nokey -n 10 -card lost-reply -ship-after 2s
wait_done nokey- 90
summary nokey-
calls nokey-001
CMD
  worker "$(envs)"
}

history_lines() {
  tp workflow show -w "$1" -o json | jq -r '.events[] | [.eventId, (.eventType|sub("EVENT_TYPE_";"")),
    (.activityTaskScheduledEventAttributes.activityType.name // .workflowExecutionSignaledEventAttributes.signalName // "")] | @tsv'
}

step3() {
  shop_temporal
  echo "## step 3a: one order's history"
  run <<'CMD'
shop drive -prefix hist -n 1 -ship-after 3s
wait_done hist- 60
history_lines hist-001
CMD
  echo "## step 3b (deliberate): workflow code that reads the machine's clock"
  worker "$(envs "$(kv RELEASE clock)")"
  run <<'CMD'
shop drive -prefix clock -n 1 -ship-after -1s
sleep 20
kubectl -n $SHOP rollout restart deploy/worker
rolled worker
shop drive -prefix clock -n 1 -ship-only -ship-after 0s
sleep 15
status clock-001
tp workflow show -w clock-001 -o json | jq -r '[.events[] | select(.eventType=="EVENT_TYPE_WORKFLOW_TASK_FAILED")][0].workflowTaskFailedEventAttributes | .cause, .failure.message'
calls clock-001
CMD
  worker "$(envs)"
  run <<'CMD'
tp workflow terminate -w clock-001 --reason "lab: broken release"
CMD
  echo "## step 3c: the static check, on the real code and on the broken package"
  docker build -q --target tools -t p20-08/tools:1 "$SRC" >/dev/null || fail "tools image"
  run <<'CMD'
docker run --rm p20-08/tools:1 sh -c 'workflowcheck . && echo "workflowcheck .: no finding"'
docker run --rm p20-08/tools:1 sh -c 'workflowcheck ./broken; echo "exit=$?"' | grep -E '^/|^exit' | sed 's|^/src/||'
CMD
}

# attempts ID: each activity start with its attempt number and the failure
# that caused the retry.
attempts() {
  tp workflow show -w "$1" -o json | jq -r '.events as $e | $e[] | select(.activityTaskStartedEventAttributes) |
    .activityTaskStartedEventAttributes as $a |
    ($e[] | select(.eventId==$a.scheduledEventId) | .activityTaskScheduledEventAttributes.activityType.name) as $n |
    "\($n) attempt=\($a.attempt // 1) after=\($a.lastFailure.message // "-")"'
}
booking_started() { calls "$1" | grep -q 'charge=1'; }
ship_done() { calls "$1" | grep -q 'ship=1'; }
# kill_booking ID: start a 20 s booking, kill the workers 5 s into it, and time
# how long until the parcel is booked.
kill_booking() {
  local id=$1 start; shift
  shop drive -prefix "${id%-001}" -n 1 -ship-after -1s -book-seconds 20 "$@"
  wait_for 60 booking_started "$id"; sleep 5
  start=$SECONDS
  crash worker; echo "workers killed 5 s into a 20 s booking"
  rolled worker; sleep 8
  tp workflow describe -w "$id" | sed -n '/Pending Activities/,$p' | grep -E '^ *(Type|State|Attempt|LastStartedTime) '

  wait_for 200 ship_done "$id"
  echo "parcel booked $((SECONDS - start)) s after the kill"
}

step4() {
  shop_temporal
  echo "## step 4a: a declined card is not retried; an unavailable provider is"
  run <<'CMD'
shop drive -prefix t4decl -n 1 -card declined -ship-after -1s
shop drive -prefix t4flaky -n 1 -card flaky -ship-after 8s
sleep 20
attempts t4decl-001
calls t4decl-001
attempts t4flaky-001
calls t4flaky-001
CMD
  echo "## step 4b: an attempt that gets no answer ends at Start-To-Close (10 s)"
  run <<'CMD'
shop drive -prefix t4hang -n 1 -card hang -ship-after 18s
wait_done t4hang- 90
attempts t4hang-001 | grep Charge
calls t4hang-001
CMD
  echo "## step 4c: a long step with a heartbeat timeout of 5 s, its worker killed"
  run <<'CMD'
kill_booking t4beat-001
CMD
  echo "## step 4d (deliberate): the same with no heartbeat; only Start-To-Close (2 min) is left"
  run <<'CMD'
kill_booking t4nobeat-001 -no-heartbeat
CMD
  run <<'CMD'
shop drive -prefix t4beat -n 1 -ship-only -ship-after 0s
shop drive -prefix t4nobeat -n 1 -ship-only -ship-after 0s
wait_done t4 90
CMD
}

status() { tp workflow list --query "WorkflowId='$1'"; }
cancel_case() {
  shop drive -prefix "${1%-001}" -n 1 -ship-after -1s -book-seconds 15
  wait_for 60 booking_started "$1"; sleep 4
  tp workflow cancel -w "$1"
  sleep 20
  status "$1"
  calls "$1"
}

step5() {
  shop_temporal
  echo "## step 5a: a declined payment releases the stock"
  run <<'CMD'
shop drive -prefix u5decl -n 5 -card declined -ship-after -1s
wait_done u5decl- 60
summary u5decl-
CMD
  echo "## step 5b (deliberate): cancel during booking; the undo steps get the cancelled context"
  worker "$(envs "$(kv RELEASE no-disconnect)")"
  run <<'CMD'
cancel_case u5bad-001
CMD
  echo "## step 5c: the same with a disconnected context"
  worker "$(envs)"
  run <<'CMD'
cancel_case u5good-001
CMD
  echo "## step 5d: a refund that keeps failing is kept, and somebody is told"
  run <<'CMD'
shop drive -prefix u5ref -n 1 -card refund-fails -ship-after -1s -ship-within 5s
sleep 45
tp workflow describe -w u5ref-001 | sed -n '/Pending Activities/,$p' | grep -E 'Type|State|Attempt|LastFailure|message' | head -8
calls u5ref-001
kubectl -n $SHOP logs -l app=worker --tail=-1 | grep -m1 'telling a person' | cut -c1-200
shop get -method POST /repair
wait_done u5ref- 90
calls u5ref-001
CMD
}

step6() {
  shop_temporal
  echo "## step 6a: a timer; nothing reports shipped within 15 s"
  run <<'CMD'
shop drive -prefix wait -n 1 -ship-after -1s -ship-within 15s
sleep 8
history_lines wait-001 | tail -3
wait_done wait- 60
history_lines wait-001 | grep -E 'TIMER|FAILED'
calls wait-001
CMD
  echo "## step 6b: three days of waiting in a unit test"
  docker build -q --target tools -t p20-08/tools:1 "$SRC" >/dev/null || fail "tools image"
  run <<'CMD'
docker run --rm p20-08/tools:1 sh -c 'go test -count=1 -run "ThreeDays|NeverShipped" -v . 2>&1 | grep -E "^(---|ok|FAIL)"'
CMD
}

# replay DIR RELEASE: the CI check, on a copy of the module holding the
# histories just exported from this cluster.
replay() {
  rm -rf mod && cp -R "$SRC" mod && rm -f mod/testdata/*.json && cp "$1"/*.json mod/testdata/
  if docker build --progress=plain --no-cache-filter replay --target replay --build-arg RELEASE="$2" mod >replay.log 2>&1; then
    echo "replay of $(ls "$1" | wc -l | tr -d ' ') saved histories with release $2: pass"
  else
    echo "replay with release $2: FAIL"
    grep -m1 -o 'release v2[^ ]* cannot continue this run: \[TMPRL1100\][^.]*\.' replay.log
  fi
}
deploy_release() { worker "$(envs "$(kv RELEASE "$1")")"; }
vworker() { app "worker-$1" 1 '["worker","-task-queue","versioned"]' "$(envs "$(kv BUILD_ID "$1")" "$(kv RELEASE "$2")")"; rolled "worker-$1"; }
current() { tp worker deployment set-current-version --deployment-name fulfilment --build-id "$1" --yes; }

step7() {
  shop_temporal
  echo "## step 7a: 30 orders wait for the warehouse; save three histories"
  run <<'CMD'
shop drive -prefix chg -n 30 -every 100ms -ship-after -1s
sleep 10
echo "open: $(running chg-)"
mkdir -p histories
for i in 001 002 003; do tp workflow show -w chg-$i -o json >histories/chg-$i.json; done
CMD
  echo "## step 7b: the replay test, before anything is deployed"
  run <<'CMD'
replay histories v2-unpatched
replay histories v2-patched
CMD
  echo "## step 7c (deliberate): deploy the new step as it is, then report the orders shipped"
  deploy_release v2-unpatched
  run <<'CMD'
shop drive -prefix chg -n 30 -every 100ms -ship-only -ship-after 0s
sleep 20
echo "open: $(running chg-)"
status chg-001
tp workflow show -w chg-001 -o json | jq -r '[.events[] | select(.eventType=="EVENT_TYPE_WORKFLOW_TASK_FAILED")][0].workflowTaskFailedEventAttributes | .cause, .failure.message'
summary chg-
CMD
  echo "## step 7d: the same step behind GetVersion"
  deploy_release v2-patched
  run <<'CMD'
wait_done chg- 180
summary chg-
shop drive -prefix after -n 1 -ship-after 2s
wait_done after- 60
calls chg-001
calls after-001
CMD
  deploy_release v1

  echo "## step 7e: Worker Versioning: the old build keeps its runs, the new one takes new orders"
  vworker v1 v1
  wait_for 60 current v1 || fail "set current v1"
  run <<'CMD'
shop drive -task-queue versioned -prefix pin -n 10 -every 100ms -ship-after -1s
CMD
  vworker v2 v2-unpatched
  wait_for 60 tp worker deployment describe-version --deployment-name fulfilment --build-id v2 || fail "v2 not seen"
  run <<'CMD'
current v2
sleep 5
shop drive -task-queue versioned -prefix newv -n 10 -every 100ms -ship-after 2s
shop drive -task-queue versioned -prefix pin -n 10 -every 100ms -ship-only -ship-after 0s
wait_done pin- 90
wait_done newv- 90
calls pin-001
calls newv-001
tp worker deployment describe --name fulfilment | sed -n '/Version Summaries/,$p'
CMD
  kubectl -n $SHOP delete deploy worker-v1 worker-v2 >/dev/null 2>&1
}

step8() {
  shop_temporal
  echo "## step 8a: two rollouts of the workers while 60 orders run"
  run <<'CMD'
(shop drive -prefix roll -n 60 -every 500ms -ship-after 3s -book-seconds 2 >drive.out) & d=$!
for i in 1 2; do sleep 8; kubectl -n $SHOP rollout restart deploy/worker; rolled worker; done
wait $d; cat drive.out
wait_done roll- 180
summary roll-
CMD
  echo "## step 8b: the server is gone for a minute"
  run <<'CMD'
shop drive -prefix down -n 10 -every 100ms -ship-after -1s
shop drive -prefix downtimer -n 1 -ship-after -1s -ship-within 20s
(shop drive -prefix during -n 5 -every 200ms -ship-after 2s -book-seconds 1 >drive.out) & d=$!
sleep 1
kubectl -n $TNS scale deploy/temporal --replicas=0
kubectl -n $TNS wait --for=delete pod -l app=temporal --timeout=90s
sleep 60
echo "-- one start while there is no server:"
tp workflow start --type Order --task-queue fulfilment -w nobody-001 --command-timeout 10s 2>&1 | grep -o 'Nothing is listening at [a-z0-9:.-]*'
calls downtimer-001
kubectl -n $TNS scale deploy/temporal --replicas=1
rolled temporal $TNS
t=$SECONDS; wait_for 90 tp operator cluster health; echo "healthy $((SECONDS - t)) s after the Pod was ready"
wait $d; cat drive.out
shop drive -prefix down -n 10 -every 100ms -ship-only -ship-after 0s
wait_done down 180
wait_done during- 180
summary down-
calls downtimer-001
summary during-
CMD
  echo "## step 8c: the backlog, with no worker"
  run <<'CMD'
kubectl -n $SHOP scale deploy/worker --replicas=0
kubectl -n $SHOP wait --for=delete pod -l app=worker --timeout=90s
shop drive -prefix back -n 30 -every 100ms -ship-after -1s
sleep 30
tp task-queue describe -t fulfilment
kubectl -n $SHOP scale deploy/worker --replicas=2
rolled worker
sleep 20
tp task-queue describe -t fulfilment | grep -A3 'Task Queue Statistics'
shop drive -prefix back -n 30 -every 100ms -ship-only -ship-after 0s
wait_done back- 120
CMD
  echo "## step 8d: how long a finished run is kept"
  run <<'CMD'
tp operator namespace describe -n bookstore | grep -i retention
CMD
  echo "## step 8e (deliberate): restore a backup taken before two orders were charged"
  run <<'CMD'
kubectl -n $SHOP scale deploy/worker --replicas=0
kubectl -n $SHOP wait --for=delete pod -l app=worker --timeout=90s
shop drive -prefix rest -n 2 -ship-after -1s
for db in temporal temporal_visibility; do kubectl -n $TNS exec deploy/postgres -- pg_dump -U temporal -Fc -f /tmp/$db.dump $db; done
echo "backup taken: both orders started, nothing reserved or charged"
kubectl -n $SHOP scale deploy/worker --replicas=2; rolled worker
shop drive -prefix rest -n 2 -ship-only -ship-after 3s
wait_done rest- 90
summary rest-
CMD
  run <<'CMD'
shop get -method POST /forget/rest-002
kubectl -n $TNS scale deploy/temporal --replicas=0
kubectl -n $TNS wait --for=delete pod -l app=temporal --timeout=90s
for db in temporal temporal_visibility; do
  kubectl -n $TNS exec deploy/postgres -- sh -c "dropdb -U temporal --force $db && createdb -U temporal $db && pg_restore -U temporal -d $db /tmp/$db.dump"
done
kubectl -n $TNS scale deploy/temporal --replicas=1; rolled temporal $TNS
wait_for 90 tp operator cluster health; sleep 30
echo "the server believes these are open: $(running rest-)"
shop drive -prefix rest -n 2 -ship-only -ship-after 0s
wait_done rest- 120
calls rest-001
calls rest-002
CMD
  echo "## step 8f (deliberate): change the shard count of a running cluster"
  run <<'CMD'
kubectl -n $TNS set env deploy/temporal NUM_HISTORY_SHARDS=8
rolled temporal $TNS
wait_for 90 tp operator cluster health
kubectl -n $TNS logs deploy/temporal | grep -m1 numHistoryShards | jq -c 'del(.ts, .component, ."logging-call-at")'
sql 'select count(*) as shards, min(shard_id), max(shard_id) from shards'
CMD
  kubectl -n $TNS set env deploy/temporal NUM_HISTORY_SHARDS=4 >/dev/null
  rolled temporal $TNS
  wait_for 90 tp operator cluster health
}

# The workflow's argument as the UI's API returns it: base64 inside JSON.
INPUT='.history.events[0].workflowExecutionStartedEventAttributes.input.payloads[0].data | @base64d'
# name_rows NAME: rows of the history table whose bytes contain the name.
name_rows() { sql "select count(*) from history_node where position(convert_to('$1','UTF8') in data) > 0"; }
ui_history() { kubectl -n $TNS exec deploy/admin -- wget -qO- "http://ui:8080/api/v1/namespaces/bookstore/workflows/$1/history"; }

step9() {
  shop_temporal
  cat >ui.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: ui, namespace: $TNS}
spec:
  replicas: 1
  selector:
    matchLabels: {app: ui}
  template:
    metadata:
      labels: {app: ui}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: ui
          image: $UI
          env:
            - {name: TEMPORAL_ADDRESS, value: "temporal:7233"}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 256Mi}
          readinessProbe:
            tcpSocket: {port: 8080}
            periodSeconds: 2
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl apply -f ui.yaml >/dev/null || fail ui
  service ui $TNS 8080
  rolled ui $TNS
  echo "## step 9a: what the database and the UI hold"
  run <<'CMD'
shop drive -prefix pii -n 1 -customer "Grace Hopper" -card declined -ship-after -1s
wait_done pii- 180
echo "history rows holding the name: $(name_rows 'Grace Hopper')"
ui_history pii-001 | grep -o 'card declined for [A-Za-z ]*' | head -1
ui_history pii-001 | jq -r "$INPUT"
CMD
  echo "## step 9b: a payload codec in the client and the workers"
  openssl rand 32 >codec.bin
  kubectl -n $SHOP create secret generic codec-key --from-file=key=codec.bin >/dev/null || fail "codec secret"
  rm -f codec.bin
  app client 1 '["idle"]' "$(envs "$(kv CODEC_KEY_FILE /etc/codec/key)")"; rolled client
  worker "$(envs "$(kv CODEC_KEY_FILE /etc/codec/key)")"
  run <<'CMD'
shop drive -prefix enc -n 1 -customer "Katherine Johnson" -card declined -ship-after -1s
wait_done enc- 60
echo "history rows holding the name: $(name_rows 'Katherine Johnson')"
ui_history enc-001 | jq -r "$INPUT" | grep -a -c 'Katherine'
ui_history enc-001 | jq -c '.history.events[0].workflowExecutionStartedEventAttributes.input.payloads[0]' | cut -c1-120
echo "-- still readable:"
tp workflow describe -w enc-001 | grep -E 'WorkflowId|Type|TaskQueue|Status|Failure|Message' | head -8
history_lines enc-001 | grep ACTIVITY_TASK_SCHEDULED
CMD
}

step10() {
  shop_temporal
  ns $OTHER
  cat >other.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: stranger, namespace: $OTHER}
spec:
  replicas: 1
  selector:
    matchLabels: {app: stranger}
  template:
    metadata:
      labels: {app: stranger}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: stranger
          image: $ADMIN
          env:
            - {name: TEMPORAL_ADDRESS, value: "$TADDR"}
            - {name: TEMPORAL_NAMESPACE, value: bookstore}
            - {name: HOME, value: /tmp}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl apply -f other.yaml >/dev/null || fail stranger
  rolled stranger $OTHER
  echo "## step 10a (deliberate): a Pod of another namespace, with no credential"
  run <<'CMD'
shop drive -prefix sec -n 2 -ship-after -1s
sleep 5
stranger() { kubectl -n $OTHER exec deploy/stranger -- temporal "$@"; }
stranger workflow list --query "WorkflowId STARTS_WITH 'sec-'"
stranger workflow signal -w sec-001 --name shipped
stranger workflow terminate -w sec-002 --reason "not mine"
sleep 5
calls sec-001
status sec-002
calls sec-002
CMD
  # Only the program's Pods and the operator reach the server; only the server
  # and the schema Job reach the database. Both ends of a connection need a
  # rule. upgrade.yaml is the schema Job with only its upgrade commands.
  sed -e 's/name: schema, namespace/name: schema-upgrade, namespace/' \
    -e '/create-database/d' -e '/setup-schema/d' schema.yaml >upgrade.yaml
  cat >policy.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $TNS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns, namespace: $TNS}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: server, namespace: $TNS}
spec:
  podSelector:
    matchLabels: {app: temporal}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: $SHOP}
          podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [worker, client]}
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [admin, ui]}
      ports: [{port: 7233}]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: postgres}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: database, namespace: $TNS}
spec:
  podSelector:
    matchLabels: {app: postgres}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [temporal, schema]}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: schema, namespace: $TNS}
spec:
  podSelector:
    matchLabels: {app: schema}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: postgres}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: operators, namespace: $TNS}
spec:
  podSelector:
    matchExpressions:
      - {key: app, operator: In, values: [admin, ui]}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: temporal}
      ports: [{port: 7233}]
YAML
  echo "## step 10b: the NetworkPolicy"
  run <<'CMD'
kubectl apply -f policy.yaml
sleep 5
stranger workflow list --command-timeout 10s 2>&1 | tail -3
kubectl -n $SHOP exec deploy/client -- fulfilment drive -prefix closed -n 1 -ship-after 2s
wait_done closed- 90
calls closed-001
CMD
  echo "## step 10c: the schema upgrade still reaches the database"
  run <<'CMD'
kubectl apply -f upgrade.yaml
kubectl -n $TNS wait --for=condition=complete job/schema-upgrade --timeout=120s
CMD
  kubectl -n $TNS wait --for=condition=complete job/schema-upgrade --timeout=1s >/dev/null 2>&1 ||
    { kubectl -n $TNS logs job/schema-upgrade | tail -20; fail "the schema upgrade cannot reach the database"; }
}

step11() {
  echo "## step 11: rebuild it. The return: the checks fail as shipped, then pass with the sealed answer"
  mkdir -p answer
  base64 -d <"$SRC/rebuild/answer/returns.go.b64" >answer/returns.go || fail "answer/returns.go.b64"
  run <<'CMD'
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
CMD
}

want() { [ -z "${LAB_ONLY:-}" ] || case " $LAB_ONLY " in *" $1 "*) ;; *) return 1 ;; esac; }

setup_shop
if [ "${LAB_ONLY:-}" != 1 ]; then setup_temporal; fi
for s in 1 2 3 4 5 6 7 8 9 10 11; do
  if want $s; then "step$s"; fi
done

echo "## footprint"
run <<'CMD'
for n in $NODES; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $n; done
for n in $NODES; do docker exec $n cat /sys/fs/cgroup/memory.peak | awk '{printf "node cgroup memory peak: %.0f MiB\n", $1/1048576}'; done
cat /proc/pressure/memory 2>/dev/null || docker exec $(echo $NODES | head -1) cat /proc/pressure/memory
CMD
echo "## done"
