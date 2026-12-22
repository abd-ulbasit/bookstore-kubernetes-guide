#!/usr/bin/env bash
# Lab 13.06, Kafka delivery semantics, run. Tier A (kind).
#
# Run this ONLY against a kind cluster you own, from the guide's full-guide/
# directory. The kubectl context must start with kind-, the cluster must not
# already run Strimzi (the preflight refuses, exit 2), and Docker must be the
# engine that hosts the kind node, because the script builds one image and
# loads it with kind. Nothing here reaches a cloud account.
#
# What it shows, on the Bookstore Platform's own Kafka manifests
# (examples/bookstore-platform/kafka/) with a lab override of memory, storage
# and release:
#   1  the example's pinned Strimzi 0.40.0 does not start on Kubernetes 1.37
#      (deliberate), its v1beta2 manifests are refused by Strimzi 1.4.0
#      (deliberate), and with the API version and the Kafka version changed the
#      three-broker KRaft cluster of cluster.yaml and nodepool.yaml runs
#   2  acks=1 against acks=all when the leader is killed while the followers
#      are stopped: the acknowledged records that are gone, and none gone
#   3  refused writes: NOT_ENOUGH_REPLICAS when a topic wants three in-sync
#      replicas and one broker is stopped, and what a second stopped broker
#      does in a pool of combined broker and controller nodes (deliberate)
#   4  a consumer group of two, one consumer killed: the records delivered
#      twice, and a ledger with a primary key that charges each once
#
# It creates one namespace, p13-06-kafka, labelled restricted, with the
# operator, the Kafka cluster (three brokers), a one-Pod Postgres and short
# client Pods, plus the Strimzi CRDs and cluster roles of the chart, a local
# image p13-06-kclient:lab built from labs/13-06-kafka/, and deletes all of it.
# The lab stops the Strimzi operator for two steps to keep a broker down, and
# kills broker Pods with no grace period. The Postgres has no TLS and keeps its
# data in an emptyDir: it is a lab ledger, not a model of the production
# database. The lab sets no NetworkPolicy; the payments policies are probed in
# the chapter's step 14.
#
# Tools: kubectl, helm, kind and docker are the ones on the PATH (the runner
# job installs kubectl v1.37.2, helm v3.22.1 and kind v0.33.0). Step 8a prints
# their versions, and the script stops when kubectl, helm or kind is older than
# those. It checks no checksum of these tools. The Strimzi
# chart is downloaded from its release page and checked against the SHA-256
# the chart repository index publishes and against the one pinned here. Images
# are pinned by digest: the Strimzi operator and Kafka images, Postgres and the
# Go image the client builds in. The client's Go modules are checked against
# go.sum. Deliberate failing steps say "deliberate" in their step line.
set +e

# The harness and the workflow run this from the repository root, a reader from
# full-guide/: work from full-guide/ either way.
cd "$(dirname "$0")/../../.." || exit 1

NS=p13-06-kafka
CL=bookstore-platform-kafka
BR=$CL-bookstore-platform-kafka-pool
KDIR=examples/bookstore-platform/kafka
LABD=examples/security-lab/labs/13-06-kafka
CHART_BASE=https://github.com/strimzi/strimzi-kafka-operator/releases/download
CHART_INDEX=https://strimzi.io/charts/index.yaml
# The example's release, and the release the lab runs.
OLD=0.40.0
OLD_SHA=a005735c8b397f92ef6c599023a7ee1f2354eabbd8f0282b192f331f02592cc1
OLD_OP=sha256:2228d89b53e3524e69d1bcf5c2cd373884ce696d9005389a6c78dad23310e837      # quay.io/strimzi/operator:0.40.0
NEW=1.4.0
NEW_SHA=945a43e45448aa345fdc9046630df6a320204923df756d1bee4af7502f073c25
NEW_OP=sha256:e06a6319f408b919d357e3dda90c1d675171b984afae485c9c6688295c05e0d9      # quay.io/strimzi/operator:1.4.0
NEW_KAFKA=sha256:a6510260e8b84b20c240a6bf5c3f0c16649b1234623aa7b7b7d14a1e0b3f97c3  # quay.io/strimzi/kafka:1.4.0-kafka-4.3.2
KAFKA_VERSION=4.3.2
PG_IMAGE=postgres:17.12@sha256:1b1eb5b6a5814539681da4115da7c68dba070af277f94e0a771b05d3b2ff4b3a
IMG=p13-06-kclient:lab
BOOT=$CL-kafka-bootstrap.$NS.svc:9093
K="kubectl -n $NS"
PSQL="kubectl -n $NS exec deploy/pg -- psql -U lab -d lab -X"
FAIL=0
SEQ=0

# Read commands from stdin, one per line (a line ending in a backslash or a pipe
# joins the next), print each exactly as it runs, then run it.
run() {
  local line cmd
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    cmd=$line
    while [[ "$cmd" == *'\' || "$cmd" == *'|' ]]; do IFS= read -r line || break; cmd=$cmd$'\n'$line; done
    printf '$ %s\n' "$cmd"
    eval "$cmd" 2>&1 </dev/null
    echo
  done
}
# fetch_chart VERSION SHA FILE: download the release asset and the repository
# index, print the three digests, and remove the file unless the published
# digest, the pinned one and the file all agree.
fetch_chart() {
  local v=$1 sha=$2 f=$3 pub
  rm -f "$f"
  curl -fsSL -o "$f" "$CHART_BASE/$v/strimzi-kafka-operator-helm-3-chart-$v.tgz" &&
    curl -fsSL -o "$work/index.yaml" "$CHART_INDEX" || { rm -f "$f"; echo "fetch failed; removed" >&2; return 1; }
  pub=$(awk -v v="$v" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm=="strimzi-kafka-operator" {print d}' "$work/index.yaml")
  echo "published by the index: $pub"
  echo "pinned in this script:  $sha"
  echo "downloaded file:        $(sha256sum "$f" | cut -d' ' -f1)"
  if [ -n "$pub" ] && echo "$pub  $f" | sha256sum -c - >/dev/null 2>&1 && echo "$sha  $f" | sha256sum -c - >/dev/null 2>&1; then
    echo "chart $v: the three digests agree"
  else
    rm -f "$f"; echo "chart $v: digest mismatch; file removed" >&2; return 1
  fi
}
note() { [ -n "$LAB_SUMMARY" ] && echo "$*" >> "$LAB_SUMMARY"; return 0; }
check() { # check "what" test-exit-status
  if [ "$2" = 0 ]; then echo "check: $1: ok"; note "ok: $1"; else echo "check: $1: FAILED"; note "FAILED: $1"; FAIL=1; fi
}
val() { sed -n "s/.*[ ]$2=\([0-9-]*\).*/\1/p" <<<"$1" | tail -1; }  # val "text" key

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
KIND_CLUSTER=${ctx#kind-}
[ -f "$KDIR/cluster.yaml" ] || { echo "run this from the guide's full-guide/ directory" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in helm kind jq curl sha256sum awk; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
if kubectl get crd kafkas.kafka.strimzi.io >/dev/null 2>&1 || kubectl get clusterrole -o name 2>/dev/null | grep -q 'strimzi'; then
  echo "refusing to run: Strimzi CRDs or cluster roles are already there, and this lab deletes them at the end" >&2; exit 2
fi

work=$(mktemp -d) || exit 1
cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return 0
  cleaned=1
  kubectl -n $NS scale deploy/strimzi-cluster-operator --replicas=1 >/dev/null 2>&1
  kubectl -n $NS delete kafkatopic,kafkauser --all --timeout=240s >/dev/null 2>&1
  kubectl -n $NS delete kafka,kafkanodepool --all --timeout=240s >/dev/null 2>&1
  helm -n $NS uninstall strimzi-operator >/dev/null 2>&1
  kubectl delete namespace $NS --timeout=240s >/dev/null 2>&1
  kubectl delete crd -l app=strimzi --timeout=120s >/dev/null 2>&1
  docker rmi $IMG >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "$*" >&2; rm -f "$work"/*.tgz; exit 1; }
# A pinned file that is not there, or does not match, stops the script before
# anything uses it (the run blocks only echo and run what they are given).
guard() { [ -f "$2" ] && echo "$1  $2" | sha256sum -c - >/dev/null 2>&1 || fail "$2 did not match its pinned SHA-256; removed, stopping"; }

# A client Pod that runs kclient with the given arguments. It meets the
# restricted profile: a numeric non-root user, no service account token, a
# read-only root filesystem, no capabilities, a seccomp profile. The Kafka user
# certificate and the cluster CA arrive as one projected volume.
kpod() {
  local name=$1; shift
  local a; a=$(printf '"%s",' "$@"); a=${a%,}
  kubectl -n $NS apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $NS
  labels: {app.kubernetes.io/name: kclient, app.kubernetes.io/part-of: p13-06-lab}
spec:
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: kclient
      image: $IMG
      imagePullPolicy: Never
      args: [$a]
      env:
        - {name: KAFKA_BOOTSTRAP, value: "$BOOT"}
        - {name: KAFKA_CA, value: /kafka/ca.crt}
        - {name: KAFKA_CERT, value: /kafka/user.crt}
        - {name: KAFKA_KEY, value: /kafka/user.key}
        - name: DATABASE_URL
          valueFrom: {secretKeyRef: {name: pg, key: url}}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 50m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: kafka, mountPath: /kafka, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: tmp
      emptyDir: {}
    - name: kafka
      projected:
        defaultMode: 0440
        sources:
          - secret:
              name: lab-client
              items: [{key: user.crt, path: user.crt}, {key: user.key, path: user.key}]
          - secret:
              name: $CL-cluster-ca-cert
              items: [{key: ca.crt, path: ca.crt}]
EOF
  echo "pod/$name created"
}
# kwait POD [SECONDS]: wait until the Pod has finished, say how.
kwait() {
  local n=$1 t=${2:-300} i=0 p
  while [ $i -lt "$t" ]; do
    p=$(kubectl -n $NS get pod "$n" -o jsonpath='{.status.phase}' 2>/dev/null)
    case $p in Succeeded|Failed) echo "pod/$n $p"; return 0 ;; esac
    sleep 2; i=$((i+2))
  done
  echo "pod/$n still ${p:-missing} after ${t}s"; return 1
}
# klogwait POD TEXT [SECONDS]: wait until the Pod's log holds TEXT.
klogwait() {
  local i=0
  while [ $i -lt "${3:-120}" ]; do
    kubectl -n $NS logs "$1" 2>/dev/null | grep -q "$2" && return 0
    sleep 1; i=$((i+1))
  done
  return 1
}
# leader_of TOPIC: the broker id that leads partition 0.
leader_of() {
  local n="whois-$((++SEQ))"
  kpod "$n" isr -topic "$1" >/dev/null; kwait "$n" 120 >/dev/null
  kubectl -n $NS logs "$n" 2>/dev/null | sed -n 's/.*leader=\([0-9-]*\).*/\1/p' | head -1
  kubectl -n $NS delete pod "$n" --wait=false >/dev/null 2>&1
}
# jfreeze POD 1|0: freeze (1) or thaw (0) the broker container of a Pod, from
# the kind node, with the cgroup freezer. A frozen broker keeps its connections
# and its place in the in-sync replica lists and fetches nothing: a long GC
# pause, or a node that stops answering, looks the same from outside. (A SIGSTOP
# sent with kubectl exec gave no loss in two runs. Those runs also lacked
# wait_gone, so this freezer stops every process of the container instead.)
jfreeze() {
  local node=$KIND_CLUSTER-control-plane cid st
  cid=$(docker exec $node crictl ps --name kafka --label io.kubernetes.pod.name="$1" -q | head -1)
  [ -n "$cid" ] || { echo "$1: no running kafka container" >&2; return 1; }
  st=$(docker exec $node sh -c 'f=$(find /sys/fs/cgroup -path "*cri-containerd-$0*.scope/cgroup.freeze" | head -1); [ -n "$f" ] || exit 1; echo "$1" > "$f"; sleep 1; grep frozen "${f%freeze}events"' "$cid" "$2") || { echo "$1: could not write cgroup.freeze" >&2; return 1; }
  echo "$1: $st"
}
# wait_gone POD: wait until the Pod's broker container has stopped on the node.
# A forced delete removes the Pod object at once, but the kubelet stops the
# container a moment later, and a follower thawed before then would copy the
# leader's last records.
wait_gone() {
  local node=$KIND_CLUSTER-control-plane i=0
  while [ $i -lt 60 ]; do
    if [ -z "$(docker exec $node crictl ps -q --name kafka --label io.kubernetes.pod.name="$1")" ]; then echo "$1: the broker container has stopped"; return 0; fi
    sleep 1; i=$((i+1))
  done
  echo "$1: the broker container is still running" >&2; return 1
}
# wait_brokers: wait until all three broker Pods exist and are Ready.
wait_brokers() {
  local i=0 r
  while [ $i -lt "${1:-600}" ]; do
    r=$(kubectl -n $NS get pods -l strimzi.io/pool-name=bookstore-platform-kafka-pool -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{" "}{end}' 2>/dev/null)
    [ "$r" = "true true true " ] && { echo "three brokers Ready"; return 0; }
    sleep 3; i=$((i+3))
  done
  echo "brokers not Ready after ${1:-600}s: $r"; return 1
}
# wait_ge 'SQL that returns a number' MIN [SECONDS]
wait_ge() {
  local q=$1 min=$2 t=${3:-180} i=0 v
  while [ $i -lt "$t" ]; do
    v=$($PSQL -tAc "$q" 2>/dev/null)
    [ "${v:-0}" -ge "$min" ] 2>/dev/null && return 0
    sleep 2; i=$((i+2))
  done
  return 1
}

echo "## step 8a: tools and a cluster that has no Strimzi"
run <<'CMD'
kubectl config current-context
kubectl version | grep -E 'Client Version|Server Version'
helm version --short
kind version
docker version --format 'docker {{.Server.Version}}'
kubectl get crd | grep -c strimzi
CMD
# Silent guard: the versions the lab was written and recorded with are the
# floor. (The run block above only echoes and runs what it is given.)
ver_ge() { [ "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | head -1)" = "${2#v}" ]; }
v_kubectl=$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion' 2>/dev/null)
v_helm=$(helm version --template '{{.Version}}' 2>/dev/null | sed 's/+.*//')
v_kind=$(kind version 2>/dev/null | awk '{print $2; exit}')
ver_ge "${v_kubectl:-v0}" v1.37.2 || fail "kubectl ${v_kubectl:-?} is older than v1.37.2; stopping"
ver_ge "${v_helm:-v0}" v3.22.1 || fail "helm ${v_helm:-?} is older than v3.22.1; stopping"
ver_ge "${v_kind:-v0}" v0.33.0 || fail "kind ${v_kind:-?} is older than v0.33.0; stopping"

echo "## step 8b: the namespace and the client image"
run <<'CMD'
kubectl create namespace $NS
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl get namespace $NS --show-labels
docker build -q -t $IMG $LABD
kind load docker-image $IMG --name $KIND_CLUSTER
CMD
docker image inspect $IMG >/dev/null 2>&1 || fail "the client image did not build"

echo "## step 8c: the example's pinned Strimzi release on this Kubernetes (deliberate)"
run <<'CMD'
fetch_chart $OLD $OLD_SHA "$work/strimzi-$OLD.tgz"
CMD
guard $OLD_SHA "$work/strimzi-$OLD.tgz"
cat > "$work/pin-old.sh" <<PIN
#!/bin/sh
# Helm post-renderer: the chart builds image references from tags, so add the digest.
exec sed -e 's#quay.io/strimzi/operator:$OLD#quay.io/strimzi/operator:$OLD@$OLD_OP#g'
PIN
chmod +x "$work/pin-old.sh"
run <<'CMD'
helm install strimzi-old "$work/strimzi-$OLD.tgz" --namespace $NS -f $KDIR/strimzi-values.yaml --post-renderer "$work/pin-old.sh" | head -3
sleep 75
$K get pods
$K logs deploy/strimzi-cluster-operator | grep -E 'Detection of Kubernetes version failed|Unrecognized field|Unable to start operator' | cut -c1-210
CMD
run <<'CMD'
helm -n $NS uninstall strimzi-old
kubectl delete crd -l app=strimzi --timeout=120s | wc -l
CMD
kubectl get crd kafkas.kafka.strimzi.io >/dev/null 2>&1 && fail "the Strimzi CRDs of the first release are still there"

echo "## step 8d: the release the lab runs, and the example's manifests against it (deliberate)"
run <<'CMD'
fetch_chart $NEW $NEW_SHA "$work/strimzi-$NEW.tgz"
CMD
guard $NEW_SHA "$work/strimzi-$NEW.tgz"
cat > "$work/pin-new.sh" <<PIN
#!/bin/sh
# Helm post-renderer: the chart builds image references from tags, so add the digest.
exec sed -e 's#quay.io/strimzi/operator:$NEW#quay.io/strimzi/operator:$NEW@$NEW_OP#g' \\
         -e 's#quay.io/strimzi/kafka:$NEW-kafka-$KAFKA_VERSION#quay.io/strimzi/kafka:$NEW-kafka-$KAFKA_VERSION@$NEW_KAFKA#g'
PIN
chmod +x "$work/pin-new.sh"
cat > "$work/lab-values.yaml" <<'VALUES'
# Lab addition to examples/bookstore-platform/kafka/strimzi-values.yaml:
# every Pod the operator creates meets the restricted profile.
extraEnvs:
  - name: STRIMZI_POD_SECURITY_PROVIDER_CLASS
    value: restricted
VALUES
run <<'CMD'
helm install strimzi-operator "$work/strimzi-$NEW.tgz" --namespace $NS -f $KDIR/strimzi-values.yaml -f "$work/lab-values.yaml" --post-renderer "$work/pin-new.sh" --wait --timeout 5m | head -3
$K get deploy strimzi-cluster-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
$K get deploy strimzi-cluster-operator -o jsonpath='{range .spec.template.spec.containers[0].env[?(@.name=="STRIMZI_POD_SECURITY_PROVIDER_CLASS")]}{.name}={.value}{"\n"}{end}'
$K get pods
CMD
op_img=$($K get deploy strimzi-cluster-operator -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
case "$op_img" in *"@$NEW_OP") ;; *) fail "the operator image is not pinned by digest: $op_img" ;; esac
run <<'CMD'
kubectl get crd kafkas.kafka.strimzi.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
sed "s/kafka-system/$NS/g" $KDIR/cluster.yaml | kubectl apply --dry-run=server -f -
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/cluster.yaml | kubectl apply --dry-run=server -f -
CMD

echo "## step 8e: the Kafka cluster of the example, three brokers, with a lab override"
# The example files are applied as they are, with the namespace and the API
# version swapped and these overrides put in with jq: the Kafka version of the
# release, 512Mi requested and 768Mi at most per broker, a 256m heap, 1Gi of
# storage that goes with the cluster, and small Entity Operator containers. The
# listener (mutual TLS on 9093), the simple authorizer, min.insync.replicas 2
# and the three replicas are the example's.
run <<'CMD'
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/cluster.yaml | \
  kubectl create --dry-run=client -o json -f - | \
  jq --arg v $KAFKA_VERSION '.spec.kafka.version = $v | .spec.entityOperator.topicOperator = {resources: {requests: {cpu: "50m", memory: "192Mi"}, limits: {memory: "256Mi"}}, jvmOptions: {"-Xms": "96m", "-Xmx": "128m"}} | .spec.entityOperator.userOperator = .spec.entityOperator.topicOperator' | \
  kubectl apply -f -
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/nodepool.yaml | \
  kubectl create --dry-run=client -o json -f - | \
  jq '.spec.resources = {requests: {cpu: "100m", memory: "512Mi"}, limits: {memory: "768Mi"}} | .spec.jvmOptions = {"-Xms": "256m", "-Xmx": "256m"} | .spec.storage.volumes[0].size = "1Gi" | .spec.storage.volumes[0].deleteClaim = true' | \
  kubectl apply -f -
CMD
run <<'CMD'
$K wait kafka/$CL --for=condition=Ready --timeout=900s
$K get kafkanodepool,pods
CMD
check "the Kafka cluster became Ready" $([ "$($K get kafka $CL -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && echo 0 || echo 1)
run <<'CMD'
$K get kafka $CL -o jsonpath='{"kafka "}{.status.kafkaVersion}{" listeners="}{.status.listeners[*].name}{"\n"}'
$K get kafkanodepool bookstore-platform-kafka-pool -o jsonpath='{.spec.roles}{" replicas="}{.spec.replicas}{" "}{.spec.resources}{" "}{.spec.jvmOptions}{"\n"}'
$K get pod $BR-0 -o jsonpath='{.spec.containers[0].image}{"\n"}'
$K exec $BR-0 -- sh -c 'grep -hE "^(min.insync.replicas|default.replication.factor|auto.create.topics.enable|process.roles)=" /tmp/strimzi.properties'
CMD

echo "## step 8f: topics, a Kafka user, and a Postgres for the lab's ledgers"
run <<'CMD'
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/topics.yaml | kubectl apply -f -
CMD
# Three topics of the lab's own, in the example's shape. lab.acks and
# lab.strict have one partition so that one broker leads them; lab.strict wants
# three in-sync replicas.
kubectl apply -f - >/dev/null <<EOF
apiVersion: kafka.strimzi.io/v1
kind: KafkaTopic
metadata: {name: lab.acks, namespace: $NS, labels: {strimzi.io/cluster: $CL}}
spec:
  partitions: 1
  replicas: 3
  config: {min.insync.replicas: "2", retention.ms: "3600000"}
---
apiVersion: kafka.strimzi.io/v1
kind: KafkaTopic
metadata: {name: lab.strict, namespace: $NS, labels: {strimzi.io/cluster: $CL}}
spec:
  partitions: 1
  replicas: 3
  config: {min.insync.replicas: "3", retention.ms: "3600000"}
---
apiVersion: kafka.strimzi.io/v1
kind: KafkaTopic
metadata: {name: lab.orders, namespace: $NS, labels: {strimzi.io/cluster: $CL}}
spec:
  partitions: 3
  replicas: 3
  config: {min.insync.replicas: "2", retention.ms: "3600000"}
---
apiVersion: kafka.strimzi.io/v1
kind: KafkaUser
metadata: {name: lab-client, namespace: $NS, labels: {strimzi.io/cluster: $CL}}
spec:
  authentication: {type: tls}
  authorization:
    type: simple
    acls:
      - {resource: {type: topic, name: lab., patternType: prefix}, operations: [Read, Write, Describe, DescribeConfigs]}
      - {resource: {type: group, name: lab-, patternType: prefix}, operations: [Read, Describe]}
      - {resource: {type: cluster}, operations: [Describe, IdempotentWrite]}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: pg, namespace: $NS}
automountServiceAccountToken: false
EOF
# The database password is generated here and never printed.
pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=')
kubectl -n $NS create secret generic pg --from-literal=password="$pw" \
  --from-literal=url="postgres://lab:$pw@pg.$NS.svc:5432/lab?sslmode=disable" >/dev/null
unset pw
kubectl apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: pg, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: pg}}
  template:
    metadata: {labels: {app: pg}}
    spec:
      serviceAccountName: pg
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: pg
          image: $PG_IMAGE
          env:
            - {name: POSTGRES_USER, value: lab}
            - {name: POSTGRES_DB, value: lab}
            - {name: PGDATA, value: /var/lib/postgresql/data/pgdata}
            - name: POSTGRES_PASSWORD
              valueFrom: {secretKeyRef: {name: pg, key: password}}
          ports: [{containerPort: 5432}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 96Mi}
            limits: {memory: 256Mi}
          # Over TCP: the image starts a temporary server on the socket alone
          # while it initialises, and a socket probe would call that ready.
          readinessProbe:
            exec: {command: [pg_isready, -h, 127.0.0.1, -p, "5432", -U, lab, -d, lab]}
            periodSeconds: 3
          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql/data}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: data, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: pg, namespace: $NS}
spec:
  selector: {app: pg}
  ports: [{port: 5432}]
EOF
run <<'CMD'
$K wait kafkatopic --all --for=condition=Ready --timeout=300s | wc -l
$K wait kafkauser/lab-client --for=condition=Ready --timeout=300s
$K get kafkatopic lab.acks lab.strict lab.orders
$K rollout status deploy/pg --timeout=300s
CMD
run <<'CMD'
$PSQL -c "CREATE TABLE acked (run text, id int, part int, off bigint, PRIMARY KEY (run, id)); CREATE TABLE deliveries (grp text, id text, consumer text); CREATE TABLE ledger_plain (id text, consumer text); CREATE TABLE ledger_dedup (id text PRIMARY KEY, consumer text);"
$K get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,RESTARTS:.status.containerStatuses[0].restartCount
CMD

echo "## step 8g: a healthy cluster: acks=all, nothing lost, all three replicas in sync"
run <<'CMD'
kpod p-base produce -topic lab.acks -run base -acks all -n 1000 -rate 500
kwait p-base 180
$K logs p-base
CMD
run <<'CMD'
kpod v-base verify -topic lab.acks -run base
kwait v-base 120
$K logs v-base
kpod i-base isr -topic lab.acks -isr 3
kwait i-base 120
$K logs i-base
CMD
base_log=$($K logs v-base 2>/dev/null)
check "healthy cluster, acks=all: no acknowledged record lost" $([ "$(val "$base_log" lost_acked)" = 0 ] && echo 0 || echo 1)

echo "## step 8h: acks=1, the leader killed while the followers are stopped (deliberate)"
# A healthy follower is milliseconds behind, which leaves too small a loss
# window to repeat (a throttle on follower fetches did not widen it either: the
# broker applies it only to replicas that are out of sync). So the lab stops
# the two followers' containers for a few seconds, which keeps them in the in-sync
# list, as a long pause or an unreachable node would for replica.lag.time.max.ms
# (30 s by default), writes to the leader, kills the leader, lets the followers
# go on, and brings the old leader back only after one of them leads. The
# operator is stopped so that it does not restart the leader at once: a leader
# that comes back before anyone replaces it keeps its whole log.
run <<'CMD'
$K scale deploy/strimzi-cluster-operator --replicas=0
LEAD=$(leader_of lab.acks); F1=$(( (LEAD+1)%3 )); F2=$(( (LEAD+2)%3 )); echo "lab.acks is led by broker $LEAD, followers are brokers $F1 and $F2"
kpod p-acks1 produce -topic lab.acks -run acks1 -acks 1 -n 2000 -rate 500 -timeout 180s
klogwait p-acks1 producing 60; sleep 1
jfreeze $BR-$F1 1
jfreeze $BR-$F2 1
sleep 2
$K delete pod $BR-$LEAD --grace-period=0 --force --wait=false
wait_gone $BR-$LEAD
jfreeze $BR-$F1 0
jfreeze $BR-$F2 0
kwait p-acks1 600
$K logs p-acks1
CMD
run <<'CMD'
kpod i-acks1a isr -topic lab.acks -isr 2 -wait 120s; kwait i-acks1a 150; $K logs i-acks1a
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-acks1b isr -topic lab.acks -isr 3 -wait 300s; kwait i-acks1b 330; $K logs i-acks1b
kpod v-acks1 verify -topic lab.acks -run acks1
kwait v-acks1 120
$K logs v-acks1
CMD
a1_log=$($K logs v-acks1 2>/dev/null)
check "acks=1: acknowledged records are gone after the leader is killed" $([ "$(val "$a1_log" lost_acked)" -gt 0 ] 2>/dev/null && echo 0 || echo 1)
note "acks=1: acked=$(val "$a1_log" acked) lost_acked=$(val "$a1_log" lost_acked)"

echo "## step 8i: acks=all with min.insync.replicas 2, the same stop and the same kill"
run <<'CMD'
$K scale deploy/strimzi-cluster-operator --replicas=0
LEAD=$(leader_of lab.acks); F1=$(( (LEAD+1)%3 )); F2=$(( (LEAD+2)%3 )); echo "lab.acks is led by broker $LEAD, followers are brokers $F1 and $F2"
kpod p-all produce -topic lab.acks -run acksall -acks all -n 2000 -rate 500 -timeout 180s
klogwait p-all producing 60; sleep 1
jfreeze $BR-$F1 1
jfreeze $BR-$F2 1
sleep 2
$K delete pod $BR-$LEAD --grace-period=0 --force --wait=false
wait_gone $BR-$LEAD
jfreeze $BR-$F1 0
jfreeze $BR-$F2 0
kwait p-all 600
$K logs p-all
CMD
run <<'CMD'
kpod i-alla isr -topic lab.acks -isr 2 -wait 120s; kwait i-alla 150; $K logs i-alla
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-allb isr -topic lab.acks -isr 3 -wait 300s; kwait i-allb 330; $K logs i-allb
kpod v-all verify -topic lab.acks -run acksall
kwait v-all 120
$K logs v-all
CMD
all_log=$($K logs v-all 2>/dev/null)
check "acks=all, min.insync.replicas 2: no acknowledged record lost" $([ "$(val "$all_log" lost_acked)" = 0 ] && [ "$(val "$all_log" acked)" -gt 0 ] && echo 0 || echo 1)
note "acks=all: acked=$(val "$all_log" acked) lost_acked=$(val "$all_log" lost_acked)"

echo "## step 8j: brokers stopped, writes refused (deliberate)"
# The operator is stopped so that it does not start a deleted broker again.
run <<'CMD'
$K scale deploy/strimzi-cluster-operator --replicas=0
$K delete pod $BR-2 --wait=true
kpod i-one isr -topic lab.strict -isr 2 -wait 90s; kwait i-one 120; $K logs i-one
CMD
run <<'CMD'
kpod p-strict produce -topic lab.strict -run strict -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-strict 90
$K logs p-strict
kpod p-two produce -topic lab.acks -run two -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-two 90
$K logs p-two
CMD
strict_log=$($K logs p-strict 2>/dev/null)
check "min.insync.replicas 3 with two in sync: the write is refused with NOT_ENOUGH_REPLICAS" $(grep -q NOT_ENOUGH_REPLICAS <<<"$strict_log" && echo 0 || echo 1)
two_log=$($K logs p-two 2>/dev/null)
check "min.insync.replicas 2 with two in sync: the writes are acknowledged" $([ "$(val "$two_log" acked)" = 20 ] && echo 0 || echo 1)
echo "# A second broker, in a pool whose nodes are also the controllers."
run <<'CMD'
$K delete pod $BR-1 --wait=true
kpod p-three produce -topic lab.acks -run three -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-three 90
$K logs p-three
kpod i-three isr -topic lab.acks -isr 1 -wait 30s; kwait i-three 60; $K logs i-three
CMD
run <<'CMD'
$K logs $BR-0 --tail=300 | grep -E 'Completed transition to (Unattached|Prospective)State' | tail -2 | cut -c1-175
CMD
run <<'CMD'
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-back isr -topic lab.acks -isr 3 -wait 300s; kwait i-back 330; $K logs i-back
kpod i-back2 isr -topic lab.strict -isr 3 -wait 300s; kwait i-back2 330; $K logs i-back2
CMD

echo "## step 8k: a consumer group of two, one consumer killed"
run <<'CMD'
kpod p-orders produce -topic lab.orders -run orders -acks all -n 2000 -rate 1000
kwait p-orders 180
$K logs p-orders | tail -2
kpod v-orders verify -topic lab.orders -run orders
kwait v-orders 120
$K logs v-orders
CMD
run <<'CMD'
kpod plain-a consume -group lab-plain -topic lab.orders -name plain-a -delay 5ms
kpod plain-b consume -group lab-plain -topic lab.orders -name plain-b -delay 5ms
kpod dedup-a consume -group lab-dedup -topic lab.orders -name dedup-a -delay 5ms -dedupe=true
kpod dedup-b consume -group lab-dedup -topic lab.orders -name dedup-b -delay 5ms -dedupe=true
$K wait --for=condition=Ready pod/plain-a pod/plain-b pod/dedup-a pod/dedup-b --timeout=120s
CMD
run <<'CMD'
wait_ge "SELECT count(*) FROM deliveries WHERE grp = 'lab-plain'" 500 120
$K delete pod plain-a dedup-a --grace-period=0 --force --wait=false
CMD
run <<'CMD'
wait_ge "SELECT count(DISTINCT id) FROM deliveries WHERE grp = 'lab-plain'" 2000 240
wait_ge "SELECT count(DISTINCT id) FROM deliveries WHERE grp = 'lab-dedup'" 2000 240
$K logs plain-b | grep -E 'assigned|revoked|lost' | cut -c1-120
$K logs dedup-b | grep -E 'assigned|revoked|lost' | cut -c1-120
CMD
run <<'CMD'
$PSQL -c "SELECT grp, count(*) AS deliveries, count(DISTINCT id) AS events, count(*) - count(DISTINCT id) AS delivered_again FROM deliveries GROUP BY grp ORDER BY grp"
$PSQL -c "SELECT 'ledger_plain' AS ledger, count(*) AS rows, count(DISTINCT id) AS events FROM ledger_plain UNION ALL SELECT 'ledger_dedup', count(*), count(DISTINCT id) FROM ledger_dedup"
CMD
plain_rows=$($PSQL -tAc "SELECT count(*) FROM ledger_plain" 2>/dev/null)
dedup_rows=$($PSQL -tAc "SELECT count(*) FROM ledger_dedup" 2>/dev/null)
check "without the key, a killed consumer's batch is charged twice" $([ "${plain_rows:-0}" -gt 2000 ] && echo 0 || echo 1)
check "with the primary key, every event is charged exactly once" $([ "${dedup_rows:-0}" = 2000 ] && echo 0 || echo 1)
note "consumer group: ledger_plain rows=$plain_rows ledger_dedup rows=$dedup_rows (2000 events)"

echo "## step 8l: the footprint, then clean up"
run <<'CMD'
for p in $($K get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -E "^($BR-[0-9]|strimzi-cluster-operator|$CL-entity-operator|pg-)"); do \
  for c in $($K get pod $p -o jsonpath='{.spec.containers[*].name}'); do \
    echo "$p/$c $($K exec $p -c $c -- cat /sys/fs/cgroup/memory.current | awk '{printf "%.0f", $1/1048576}') MiB"; \
  done; \
done | awk '{print; s += $2} END {print "total, these containers: " s " MiB"}'
CMD
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $KIND_CLUSTER-control-plane
CMD
run <<'CMD'
$K delete pod -l app.kubernetes.io/name=kclient --wait=false | wc -l
$K delete kafkatopic,kafkauser --all --timeout=240s | wc -l
$K delete kafka,kafkanodepool --all --timeout=240s
helm -n $NS uninstall strimzi-operator
kubectl delete namespace $NS --timeout=240s
kubectl delete crd -l app=strimzi --timeout=120s | wc -l
docker rmi $IMG
CMD
cleaned=1
rm -rf "$work"
echo "## done"
exit $FAIL
