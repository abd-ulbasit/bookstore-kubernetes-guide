#!/usr/bin/env bash
# Lab 06.06, headroom steps 19a to 19o. Tier A (kind).
#
# What it shows. Headroom for fast scale-up. A PriorityClass with a negative
# value and a Deployment of pause Pods that reserve part of each worker node
# (the "overprovisioner"). A real Deployment scales up and its Pods preempt the
# placeholders instead of waiting for a node, which the Pod timestamps measure
# (creationTimestamp to the PodScheduled and Ready conditions). The same
# scale-up is measured again with no headroom, where the nodes are full of
# ordinary Pods. Then the Cluster Autoscaler with its kwok cloud provider (fake
# nodes) shows the full loop: the preempted placeholders go Pending, the
# autoscaler adds a node, and they run again. Last, a CronJob with a
# ServiceAccount that can scale only that one Deployment raises the headroom
# before a known peak.
#
# What it creates. Its own kind cluster, p06-06-headroom (one control-plane
# node and two workers), in its own kubeconfig file, so no cluster of yours is
# touched. It refuses to run if a cluster of that name exists, and it checks
# that the kubectl context starts with kind-. In that cluster it creates three
# namespaces, all labelled restricted for enforce, audit and warn: p06-06-headroom
# for the workloads and the CronJob, p06-06-autoscaler for the Cluster
# Autoscaler and p06-06-kwok for the kwok controller. Nothing needs more than
# restricted, so there is no exception. The kwok controller does not use the
# release's kube-system install: the script applies only its CRDs and its
# ClusterRole, and runs the controller in its own namespace with the guide's
# baseline. Each namespace has a default-deny NetworkPolicy and one allow for
# DNS and the API server, whose address the script reads from the cluster, so
# the same steps work on any kind cluster. Nothing here serves traffic.
# It deletes the cluster at the end. Nothing here reaches a cloud
# account.
#
# The three controllers (kwok, the autoscaler and the CronJob's curl) run on the
# control-plane node, so their large images are pulled once and the workers'
# free CPU is the workloads' alone.
#
# The workloads (orders, checkout, the placeholders) all run the pause image, so
# the lab measures scheduling and not image pulls or application start-up. The
# requests are sized from the free CPU of the workers, measured in step 19c, so
# the same steps work on a host with a different number of CPUs. The sizes are
# chosen so that a worker holds exactly one orders Pod, one placeholder and one
# checkout Pod, which is 20 of its 20 units. Two orders Pods never fit on one
# worker (22 units), so the burst in step 19f fits only by preempting a
# placeholder. The scheduler's default spreading puts the two placeholders on
# different workers, and step 19e checks that it did. The sizes avoid spread
# constraints on the hostname label, which the kwok provider's fake nodes cannot
# give each node a different value of.
#
# Cluster Autoscaler version. The kwok provider is in the Cluster Autoscaler
# 1.36.x releases and was removed from the kubernetes/autoscaler tree for 1.37
# (it moved to kubernetes-sigs/cluster-autoscaler, which publishes no image).
# This script therefore runs the 1.36.2 image against Kubernetes 1.37. The
# project supports a Cluster Autoscaler only at its own minor version, so this
# is a lab pairing for the kwok provider, not a pairing to run in production.
#
# Tools. kind and kubectl are downloaded here at a pinned release and checked
# against the SHA-256 published beside it. The kwok release files are pinned
# the same way, against the digest GitHub publishes for each release asset.
# Third-party images are pinned by digest. Needs docker, curl, jq and python3.
#
# The steps that show a refusal are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
KWOK_V=v0.8.0
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
CLUSTER=p06-06-headroom
NS=p06-06-headroom
AS=p06-06-autoscaler
KW=p06-06-kwok
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PAUSE=registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c # 3.10.1
CA_IMAGE=registry.k8s.io/autoscaling/cluster-autoscaler:v1.36.2@sha256:40931a15d371437b7c85c27096816346c4549ff9b9d7077c0d6c6118220214c4 # v1.36.2
KWOK_IMAGE=registry.k8s.io/kwok/kwok:v0.8.0@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
CURL_IMAGE=curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69 # 8.11.1
BURST=8

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in curl jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac

# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# getkwok NAME PINNED_SHA256: download a kwok release file and compare it with
# the pin and with the digest GitHub publishes for that release asset.
getkwok() {
  curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "$1" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK_V/$1" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$1")
  pub=$(jq -r --arg n "$1" '.assets[] | select(.name==$n) | .digest' kwok-release.json | sed 's/^sha256://')
  [ "$got" = "$2" ] && [ "$pub" = "$2" ] && echo "kwok $KWOK_V $1: sha256 ${2:0:16}... matches the pin and the published digest" || { echo "kwok $KWOK_V $1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 19a: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o kwok-release.json "https://api.github.com/repos/kubernetes-sigs/kwok/releases/tags/$KWOK_V" || { echo "kwok release data: download failed"; exit 2; }
getkwok kwok.yaml "$KWOK_YAML_SHA" || exit 2
getkwok stage-fast.yaml "$KWOK_STAGE_SHA" || exit 2
echo
run <<'CMD'
kind version; kubectl version --client | head -1
CMD

echo '## step 19b: a three-node kind cluster of its own, Pod Security restricted by default, etcd with fsync off, controller images pulling in the background'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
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
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
  - role: worker
    image: $NODE_IMAGE
YAML
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
have_cluster=1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; docker ps -a --filter "name=$CLUSTER" >&2; docker logs --tail 15 "$CLUSTER-control-plane" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl get nodes
CMD
run <<'CMD'
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep fsync
CMD
# The three controller images are large and the lab host's network is slow, so
# they are pulled onto the control-plane node in the background, one pull each,
# while the next steps run. Step 19f waits for them before it measures anything,
# because pulls that are still running slow the whole host down.
run <<'CMD'
n=0; for i in "$CA_IMAGE" "$KWOK_IMAGE" "$CURL_IMAGE"; do n=$((n+1)); docker exec "$CLUSTER-control-plane" crictl pull "$i" >"pull-$n.log" 2>&1 & done
CMD

echo '## step 19c: three restricted namespaces, and the free CPU of each worker'
for n in "$NS" "$AS" "$KW"; do
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $n
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
YAML
done >namespaces.yaml
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns "$NS" "$AS" "$KW" -L pod-security.kubernetes.io/enforce
CMD
# The API server's address, read from the cluster. A Pod reaches it by the
# Service address, and the policy plugin may see either that or the endpoint
# behind it, so the policy allows both.
run <<'CMD'
API_IP=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
API_PORT=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].ports[0].port}')
SVC_IP=$(kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}')
SVC_PORT=$(kubectl get svc kubernetes -o jsonpath='{.spec.ports[0].port}')
echo "API server endpoint port $API_PORT, Service port $SVC_PORT"
CMD
# The file holds the two documentation addresses 203.0.113.10 and 203.0.113.20
# in place of the Service address and the API server's endpoint; sed puts the
# cluster's own into the copy it applies.
for n in "$NS" "$AS" "$KW"; do
  cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $n
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-and-api-server
  namespace: $n
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock: {cidr: 203.0.113.10/32}
      ports:
        - {protocol: TCP, port: 443}
    - to:
        - ipBlock: {cidr: 203.0.113.20/32}
      ports:
        - {protocol: TCP, port: 6443}
---
YAML
done >networkpolicies.yaml
run <<'CMD'
sed -e "s|203.0.113.10/32|$SVC_IP/32|" -e "s|203.0.113.20/32|$API_IP/32|" networkpolicies.yaml | kubectl apply -f -
kubectl get networkpolicy -A
CMD
check "the API server ports are the ones the policy file names" test "$SVC_PORT $API_PORT" = "443 6443"
check "each lab namespace has the default-deny and the allow" test "$(kubectl get networkpolicy -A --no-headers | grep -c 'p06-06-')" = 6
# Free CPU per worker: allocatable minus the requests of every Pod on it.
cat >free.jq <<'JQ'
def m: if endswith("m") then rtrimstr("m")|tonumber else (tonumber*1000) end;
.items[] | .metadata.name as $n | (.status.allocatable.cpu|m) as $a |
([$p[0].items[] | select(.spec.nodeName==$n and (.status.phase=="Running" or .status.phase=="Pending"))
  | .spec.containers[] | (.resources.requests.cpu // "0m") | m] | add // 0) as $r |
"\($n) allocatable=\($a)m requested=\($r)m free=\($a-$r)m"
JQ
run <<'CMD'
cat free.jq
CMD
free_cpu() {
  kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o json >nodes.json
  kubectl get pods -A -o json >pods.json
  jq -r --slurpfile p pods.json -f free.jq nodes.json
}
run <<'CMD'
kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o json >nodes.json
kubectl get pods -A -o json >pods.json
jq -r --slurpfile p pods.json -f free.jq nodes.json
CMD
FREE=$(free_cpu | sed 's/.*free=//; s/m$//' | sort -n | head -1)
UNIT=$((FREE / 20))
ORD=$((UNIT * 11)) PH=$((UNIT * 7)) CHK=$((UNIT * 2))
echo "the smaller free CPU is ${FREE}m; one unit is a twentieth of it, ${UNIT}m"
echo "orders Pods ask for 11 units (${ORD}m), placeholders for 7 (${PH}m), checkout Pods for 2 (${CHK}m)"
echo "so a worker holds one orders Pod, one placeholder and one checkout Pod with no CPU left, and two orders Pods never fit on one worker"
echo

echo '## step 19d: a negative PriorityClass and the overprovisioner, the placeholder Pods that reserve headroom'
cat >workloads.yaml <<YAML
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: headroom-placeholder
value: -10
globalDefault: false
preemptionPolicy: Never
description: "Placeholder Pods that reserve headroom. Any Pod at priority 0 or higher preempts them."
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headroom-workload
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: overprovisioner
  namespace: $NS
spec:
  replicas: 2
  selector:
    matchLabels:
      app: overprovisioner
  template:
    metadata:
      labels:
        app: overprovisioner
    spec:
      priorityClassName: headroom-placeholder
      serviceAccountName: headroom-workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          image: $PAUSE
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: ${PH}m
              memory: 16Mi
            limits:
              memory: 16Mi
YAML
run <<'CMD'
cat workloads.yaml
CMD
run <<'CMD'
kubectl apply -f workloads.yaml
CMD
# The ordinary load: orders is already running, checkout is the Deployment that scales.
mkapp() { # mkapp NAME REPLICAS CPU
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
  namespace: $NS
spec:
  replicas: $2
  selector:
    matchLabels:
      app: $1
  template:
    metadata:
      labels:
        app: $1
    spec:
      serviceAccountName: headroom-workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          image: $PAUSE
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: ${3}m
              memory: 16Mi
            limits:
              memory: 16Mi
YAML
}
mkapp orders 2 "$ORD" >orders.yaml
mkapp checkout 2 "$CHK" >checkout.yaml
mkapp packed 2 "$PH" >packed.yaml
run <<'CMD'
kubectl apply -f orders.yaml -f checkout.yaml
kubectl -n "$NS" rollout status deploy/overprovisioner deploy/orders deploy/checkout --timeout=180s 2>&1 | tail -3
CMD

echo '## step 19e: the baseline, the headroom is reserved'
run <<'CMD'
kubectl get priorityclass headroom-placeholder -o custom-columns=NAME:.metadata.name,VALUE:.value,PREEMPTION:.preemptionPolicy
CMD
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name
CMD
run <<'CMD'
kubectl describe node "$CLUSTER-worker" | grep -A5 'Allocated resources' | grep -E 'Resource|cpu'
CMD
check "the two placeholders sit on different workers" test "$(kubectl -n "$NS" get pods -l app=overprovisioner -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)" = 2
check "orders and checkout are Ready" test "$(kubectl -n "$NS" get deploy orders checkout -o jsonpath='{range .items[*]}{.status.readyReplicas}{"\n"}{end}' | paste -sd' ')" = "2 2"

echo '## step 19f: the image pulls finish, then checkout scales up, its Pods preempt the placeholders and are scheduled within seconds'
run <<'CMD'
wait; cat pull-*.log | cut -c1-120
CMD
run <<'CMD'
lat() { # lat SELECTOR SINCE: seconds from creationTimestamp to PodScheduled and to Ready
  kubectl -n "$NS" get pods -l "$1" -o json | jq -r --arg since "$2" '
    def t: fromdateiso8601;
    def secs: if . == null then "never" else "\(.)s" end;
    [.items[] | select(.metadata.creationTimestamp >= $since)
      | (.metadata.creationTimestamp|t) as $c
      | ([.status.conditions[]? | select(.type=="PodScheduled" and .status=="True") | .lastTransitionTime|t][0]) as $s
      | ([.status.conditions[]? | select(.type=="Ready" and .status=="True") | .lastTransitionTime|t][0]) as $r
      | {n: .metadata.name, node: (.spec.nodeName // "-"), s: (if $s then $s-$c else null end), r: (if $r then $r-$c else null end)}] as $p
    | ($p | sort_by(.n)[] | "\(.n)  scheduled after \(.s|secs)  Ready after \(.r|secs)  on \(.node)"),
      "\($p|length) Pods; slowest scheduled after \([$p[].s]|max|secs), slowest Ready after \([$p[].r]|max|secs); \($p|map(select(.r==null))|length) not Ready"'
}
CMD
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ); S0=$(date +%s)
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
CMD
until [ "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = "$BURST" ] || [ $(( $(date +%s) - S0 )) -gt 120 ]; do sleep 1; done
echo "checkout had $BURST Ready Pods $(( $(date +%s) - S0 )) seconds after the scale command (polled once a second)"
echo
run <<'CMD'
lat app=checkout "$T0"
CMD
run <<'CMD'
kubectl -n "$NS" get pods -l 'app in (checkout,overprovisioner)' -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.spec.priority
CMD
run <<'CMD'
kubectl -n "$NS" get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,POD:.involvedObject.name,MESSAGE:.message
CMD
run <<'CMD'
kubectl -n "$NS" get pods -l app=overprovisioner -o json | jq -r '.items[] | .metadata.name + " " + (.status.conditions[] | select(.type=="PodScheduled") | .status + " " + .reason + ": " + (.message | .[0:140]))'
CMD
check "checkout reached $BURST Ready Pods" test "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}')" = "$BURST"
# The bound is 30 seconds. The first preemption of a run was scheduled after 5 to
# 6 seconds in one recording and 11 in another, and the lab did not find out why,
# so a 10 second bound failed on a slow host. A node boot on a cloud takes minutes.
check "the slowest burst Pod was scheduled within 30 seconds" test "$(lat app=checkout "$T0" | sed -n 's/.*slowest scheduled after \([0-9]*\)s.*/\1/p')" -le 30
check "both placeholders were preempted and are Pending" test "$(kubectl -n "$NS" get pods -l app=overprovisioner --field-selector status.phase=Pending --no-headers | wc -l | tr -d ' ')" = 2

echo '## step 19g: the burst ends, and the placeholders come back by themselves'
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=0
kubectl -n "$NS" rollout status deploy/overprovisioner --timeout=180s
kubectl -n "$NS" get pods -l app=overprovisioner -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=2
kubectl -n "$NS" rollout status deploy/checkout --timeout=180s
CMD
check "both placeholders are Running again" test "$(kubectl -n "$NS" get deploy overprovisioner -o jsonpath='{.status.readyReplicas}')" = 2

echo '## step 19h: the Cluster Autoscaler with the kwok provider, which makes fake nodes'
run <<'CMD'
docker exec "$CLUSTER-control-plane" crictl images 2>&1 | grep -E 'cluster-autoscaler|kwok|curl' | awk '{print $1, $3}'
CMD
# The kwok controller: the release's CRDs and ClusterRole only, in a restricted namespace.
python3 -I - kwok.yaml "$KW" >kwok-cluster.yaml <<'PY'
import re, sys
text = open(sys.argv[1]).read()
docs = re.split(r"(?m)^---\s*$", text)
keep = []
for d in docs:
    m = re.search(r"(?m)^kind: (\S+)$", d)
    if m and m.group(1) in ("CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding"):
        keep.append(d.replace("namespace: kube-system", "namespace: " + sys.argv[2]).strip("\n"))
print("\n---\n".join(keep))
PY
cat >kwok-controller.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kwok-controller
  namespace: $KW
automountServiceAccountToken: true
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: kwok
  namespace: $KW
data:
  kwok.yaml: |
    apiVersion: config.kwok.x-k8s.io/v1alpha1
    kind: KwokConfiguration
    options:
      enableProfilingHandler: false
      enableContentionProfiling: false
      enablePodsOnNodeSyncListPager: false
      enablePodsOnNodeSyncStreamWatch: true
      nodeLeaseParallelism: 4
      podPlayStageParallelism: 4
      nodePlayStageParallelism: 4
      nodePort: 10247
      cidr: 10.0.0.0/24
      manageAllNodes: false
      manageNodesWithAnnotationSelector: 'kwok.x-k8s.io/node=fake'
      manageNodesWithLabelSelector: ''
      manageSingleNode: ''
      nodeLeaseDurationSeconds: 40
      enableCRDs:
      - Stage
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kwok-controller
  namespace: $KW
spec:
  replicas: 1
  selector:
    matchLabels:
      app: kwok-controller
  template:
    metadata:
      labels:
        app: kwok-controller
    spec:
      serviceAccountName: kwok-controller
      automountServiceAccountToken: true
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: kwok-controller
          image: $KWOK_IMAGE
          args:
            - --config=/etc/kwok/kwok.yaml
            - --node-ip=\$(POD_IP)
          env:
            - name: POD_IP
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
            - name: HOME
              value: /tmp
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          readinessProbe:
            httpGet:
              path: /healthz
              port: 10247
            periodSeconds: 5
          resources:
            requests:
              cpu: 20m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: config
              mountPath: /etc/kwok
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: config
          configMap:
            name: kwok
YAML
run <<'CMD'
kubectl apply --server-side -f kwok-cluster.yaml 2>&1 | grep -c -E 'serverside-applied' | sed 's/^/objects applied: /'
kubectl get crd stages.kwok.x-k8s.io -o name
kubectl wait --for=condition=Established crd/stages.kwok.x-k8s.io --timeout=60s
kubectl apply -f stage-fast.yaml
kubectl apply -f kwok-controller.yaml
kubectl -n "$KW" rollout status deploy/kwok-controller --timeout=300s
CMD
if [ "$(kubectl -n "$KW" get deploy kwok-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" != 1 ]; then
  echo "diagnostics: the kwok controller is not Ready"
  kubectl -n "$KW" get pods -o wide 2>&1 | cut -c1-200
  kubectl -n "$KW" describe pod 2>&1 | grep -E -A12 '^Events:|State:|Reason:|Message:' | cut -c1-200 | head -40
  kubectl -n "$KW" logs deploy/kwok-controller --tail=20 2>&1 | cut -c1-200
  echo
fi
# The Cluster Autoscaler: RBAC from the chart's ClusterRole (9.61.0), without the
# ProvisioningRequest and CapacityBuffer rules, and a node template for the fake nodes.
cat >autoscaler.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: cluster-autoscaler
  namespace: $AS
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p06-06-cluster-autoscaler
rules:
  - apiGroups: [""]
    resources: ["events", "endpoints"]
    verbs: ["create", "patch"]
  - apiGroups: [""]
    resources: ["pods/eviction"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["pods/status"]
    verbs: ["update"]
  - apiGroups: [""]
    resources: ["endpoints"]
    resourceNames: ["cluster-autoscaler"]
    verbs: ["get", "update"]
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["watch", "list", "get", "update", "create", "delete"]
  - apiGroups: [""]
    resources: ["namespaces", "pods", "services", "replicationcontrollers", "persistentvolumeclaims", "persistentvolumes", "configmaps"]
    verbs: ["watch", "list", "get"]
  - apiGroups: ["resource.k8s.io"]
    resources: ["resourceslices", "deviceclasses", "resourceclaims"]
    verbs: ["watch", "list", "get"]
  - apiGroups: ["batch"]
    resources: ["jobs", "cronjobs"]
    verbs: ["watch", "list", "get"]
  - apiGroups: ["apps"]
    resources: ["daemonsets", "deployments", "replicasets", "statefulsets"]
    verbs: ["watch", "list", "get"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["watch", "list"]
  - apiGroups: ["storage.k8s.io"]
    resources: ["storageclasses", "csinodes", "csidrivers", "csistoragecapacities", "volumeattachments"]
    verbs: ["watch", "list", "get"]
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["create"]
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    resourceNames: ["cluster-autoscaler"]
    verbs: ["get", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p06-06-cluster-autoscaler
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p06-06-cluster-autoscaler
subjects:
  - kind: ServiceAccount
    name: cluster-autoscaler
    namespace: $AS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: cluster-autoscaler
  namespace: $AS
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["cluster-autoscaler-status"]
    verbs: ["delete", "get", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: cluster-autoscaler
  namespace: $AS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: cluster-autoscaler
subjects:
  - kind: ServiceAccount
    name: cluster-autoscaler
    namespace: $AS
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: kwok-provider-config
  namespace: $AS
data:
  config: |-
    apiVersion: v1alpha1
    readNodesFrom: configmap
    nodegroups:
      fromNodeLabelKey: "kwok-nodegroup"
    nodes:
      skipTaint: true
    configmap:
      name: kwok-provider-templates
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: kwok-provider-templates
  namespace: $AS
data:
  templates: |-
    apiVersion: v1
    kind: List
    items:
      - apiVersion: v1
        kind: Node
        metadata:
          name: headroom
          annotations:
            cluster-autoscaler.kwok.nodegroup/min-count: "0"
            cluster-autoscaler.kwok.nodegroup/max-count: "2"
          labels:
            kwok-nodegroup: headroom
            kubernetes.io/arch: amd64
            kubernetes.io/os: linux
        status:
          allocatable:
            cpu: "4"
            memory: 4Gi
            pods: "110"
          capacity:
            cpu: "4"
            memory: 4Gi
            pods: "110"
          nodeInfo:
            architecture: amd64
            operatingSystem: linux
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cluster-autoscaler
  namespace: $AS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: cluster-autoscaler
  template:
    metadata:
      labels:
        app: cluster-autoscaler
    spec:
      serviceAccountName: cluster-autoscaler
      automountServiceAccountToken: true
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: cluster-autoscaler
          image: $CA_IMAGE
          command: ["/cluster-autoscaler"]
          args:
            - --cloud-provider=kwok
            - --namespace=$AS
            - --logtostderr=true
            - --stderrthreshold=info
            - --v=2
            - --scale-down-delay-after-add=30s
            - --scale-down-unneeded-time=30s
          env:
            - name: POD_NAMESPACE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.namespace
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          livenessProbe:
            httpGet:
              path: /health-check
              port: 8085
          resources:
            requests:
              cpu: 20m
              memory: 64Mi
            limits:
              memory: 300Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
YAML
run <<'CMD'
kubectl apply -f autoscaler.yaml
kubectl -n "$AS" rollout status deploy/cluster-autoscaler --timeout=300s
CMD
sleep 15
run <<'CMD'
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -i -E 'kwok|node ?group|cloud provider' | cut -c1-200 | head -8
CMD
run <<'CMD'
kubectl -n "$AS" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n "$KW" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
CMD
check "the autoscaler is running" test "$(kubectl -n "$AS" get deploy cluster-autoscaler -o jsonpath='{.status.readyReplicas}')" = 1
check "the kwok controller is running" test "$(kubectl -n "$KW" get deploy kwok-controller -o jsonpath='{.status.readyReplicas}')" = 1

echo '## step 19i: no headroom, the nodes full of ordinary Pods, checkout scales up and waits for a node'
run <<'CMD'
kubectl -n "$NS" scale deploy/overprovisioner --replicas=0
kubectl apply -f packed.yaml
kubectl -n "$NS" rollout status deploy/packed --timeout=180s
CMD
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name | grep -v overprovisioner
CMD
T1=$(date -u +%Y-%m-%dT%H:%M:%SZ); S1=$(date +%s)
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
CMD
sleep 5
run <<'CMD'
kubectl -n "$NS" get pods -l app=checkout -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.creationTimestamp | tail -6
kubectl -n "$NS" get pods -l app=checkout --field-selector status.phase=Pending -o json | jq -r '.items[0] | .status.conditions[] | select(.type=="PodScheduled") | .reason + ": " + (.message | .[0:150])'
CMD
until [ "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = "$BURST" ] || [ $(( $(date +%s) - S1 )) -gt 240 ]; do sleep 1; done
echo "checkout had $BURST Ready Pods $(( $(date +%s) - S1 )) seconds after the scale command (polled once a second)"
echo
if [ "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" != "$BURST" ]; then
  echo "diagnostics: checkout is not fully Ready"
  kubectl -n "$KW" logs deploy/kwok-controller --tail=15 2>&1 | cut -c1-220
  kubectl -n "$NS" get pods -l app=checkout -o wide 2>&1 | cut -c1-200
  echo
fi
run <<'CMD'
kubectl get nodes
CMD
run <<'CMD'
lat app=checkout "$T1"
CMD
run <<'CMD'
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -E 'Scale-up|scale-up|Expanding Node Group|Final scale-up plan' | cut -c1-220 | head -6
CMD
check "checkout reached $BURST Ready Pods on the fake node" test "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}')" = "$BURST"
check "a fake node joined" test "$(kubectl get nodes -l kwok-nodegroup=headroom --no-headers | wc -l | tr -d ' ')" -ge 1

echo '## step 19j: the scale-down, and the nodes back to three'
S2=$(date +%s)
run <<'CMD'
kubectl -n "$NS" delete deploy/checkout deploy/packed --wait=true
CMD
until [ "$(kubectl get nodes --no-headers | wc -l | tr -d ' ')" = 3 ] || [ $(( $(date +%s) - S2 )) -gt 300 ]; do sleep 2; done
echo "the fake node was gone $(( $(date +%s) - S2 )) seconds after the Deployments were deleted (the autoscaler runs with a 30 second unneeded time here, the default is 10 minutes)"
echo
run <<'CMD'
kubectl get nodes
CMD
run <<'CMD'
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -i -E 'scale-down|removing node|Scale down' | cut -c1-200 | tail -4
CMD
check "the nodes are back to three" test "$(kubectl get nodes --no-headers | wc -l | tr -d ' ')" = 3

echo '## step 19k: the full loop, headroom and the autoscaler together'
run <<'CMD'
kubectl -n "$NS" scale deploy/overprovisioner --replicas=2
kubectl apply -f checkout.yaml
kubectl -n "$NS" rollout status deploy/overprovisioner deploy/checkout --timeout=180s
CMD
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name
kubectl describe node "$CLUSTER-worker" | grep -A5 'Allocated resources' | grep -E 'Resource|cpu'
CMD
T3=$(date -u +%Y-%m-%dT%H:%M:%SZ); S3=$(date +%s)
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
CMD
until [ "$(kubectl -n "$NS" get deploy checkout -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = "$BURST" ] || [ $(( $(date +%s) - S3 )) -gt 120 ]; do sleep 1; done
echo "checkout had $BURST Ready Pods $(( $(date +%s) - S3 )) seconds after the scale command"
echo
run <<'CMD'
lat app=checkout "$T3"
CMD
run <<'CMD'
kubectl -n "$NS" get events --field-selector reason=Preempted -o json | jq -r --arg since "$T3" '.items[] | select(.metadata.creationTimestamp >= $since) | "\(.reason)  \(.involvedObject.name)  \(.message)"'
CMD
run <<'CMD'
kubectl -n "$NS" get pods -l app=overprovisioner -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
kubectl get nodes --no-headers | wc -l | sed 's/^/nodes: /'
CMD
until [ "$(kubectl -n "$NS" get deploy overprovisioner -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 2 ] || [ $(( $(date +%s) - S3 )) -gt 240 ]; do sleep 1; done
echo "both placeholders were Ready again $(( $(date +%s) - S3 )) seconds after the scale command"
echo
run <<'CMD'
kubectl get nodes
kubectl -n "$NS" get pods -l app=overprovisioner -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD
run <<'CMD'
lat app=overprovisioner "$T3"
CMD
run <<'CMD'
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -E 'Scale-up|scale-up|Expanding Node Group|Final scale-up plan' | cut -c1-220 | tail -4
CMD
check "the burst preempted the placeholders again" test "$(kubectl -n "$NS" get events --field-selector reason=Preempted -o json | jq --arg since "$T3" '[.items[] | select(.metadata.creationTimestamp >= $since)] | length')" -ge 2
check "the slowest burst Pod was scheduled within 30 seconds" test "$(lat app=checkout "$T3" | sed -n 's/.*slowest scheduled after \([0-9]*\)s.*/\1/p')" -le 30
check "the autoscaler added a node for the placeholders" test "$(kubectl get nodes -l kwok-nodegroup=headroom --no-headers | wc -l | tr -d ' ')" -ge 1
check "both placeholders are Ready again" test "$(kubectl -n "$NS" get deploy overprovisioner -o jsonpath='{.status.readyReplicas}')" = 2

echo '## step 19l: scheduled scaling, a CronJob that can scale only the overprovisioner'
cat >scaler.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headroom-scaler
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: headroom-scaler
  namespace: $NS
rules:
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    resourceNames: ["overprovisioner"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: headroom-scaler
  namespace: $NS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: headroom-scaler
subjects:
  - kind: ServiceAccount
    name: headroom-scaler
    namespace: $NS
YAML
mkcron() { # mkcron NAME SCHEDULE REPLICAS
  cat <<YAML
apiVersion: batch/v1
kind: CronJob
metadata:
  name: $1
  namespace: $NS
spec:
  schedule: "$2"
  timeZone: Etc/UTC
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 120
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 120
      ttlSecondsAfterFinished: 600
      template:
        spec:
          restartPolicy: Never
          serviceAccountName: headroom-scaler
          automountServiceAccountToken: true
          nodeSelector:
            node-role.kubernetes.io/control-plane: ""
          tolerations:
            - key: node-role.kubernetes.io/control-plane
              operator: Exists
              effect: NoSchedule
          securityContext:
            runAsNonRoot: true
            runAsUser: 100
            runAsGroup: 101
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: scale
              image: $CURL_IMAGE
              command: ["sh", "-c"]
              args:
                - |
                  sa=/var/run/secrets/kubernetes.io/serviceaccount
                  curl --silent --show-error --cacert \$sa/ca.crt \\
                    --header "Authorization: Bearer \$(cat \$sa/token)" \\
                    --header "Content-Type: application/merge-patch+json" \\
                    --request PATCH --data '{"spec":{"replicas":$3}}' \\
                    --output /dev/null --write-out "scale to $3: HTTP %{http_code}\\n" \\
                    https://kubernetes.default.svc/apis/apps/v1/namespaces/$NS/deployments/overprovisioner/scale
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              resources:
                requests:
                  cpu: 10m
                  memory: 16Mi
                limits:
                  memory: 32Mi
YAML
}
# The lab fires the first one every minute. A real peak at 09:00 on weekdays would
# raise the headroom at "50 8 * * 1-5" and lower it again at "30 18 * * 1-5".
{ mkcron headroom-before-peak "*/1 * * * *" 3; echo '---'; mkcron headroom-after-peak "30 18 * * 1-5" 2; } >crons.yaml
run <<'CMD'
cat scaler.yaml
CMD
run <<'CMD'
kubectl apply -f scaler.yaml -f crons.yaml
kubectl -n "$NS" get cronjob -o custom-columns=NAME:.metadata.name,SCHEDULE:.spec.schedule,TIMEZONE:.spec.timeZone,SUSPEND:.spec.suspend
CMD
echo '## step 19m: the ServiceAccount can scale the overprovisioner and nothing else (deliberate refusals)'
SA="system:serviceaccount:$NS:headroom-scaler"
run <<'CMD'
kubectl auth can-i patch deployments/overprovisioner --subresource=scale -n "$NS" --as="$SA"
kubectl auth can-i patch deployments/checkout --subresource=scale -n "$NS" --as="$SA"
kubectl auth can-i delete pods -n "$NS" --as="$SA"
kubectl auth can-i get secrets -n "$NS" --as="$SA"
CMD
run <<'CMD'
kubectl -n "$NS" scale deploy/checkout --replicas=0 --as="$SA"
CMD
echo '## step 19n: the CronJob fires and the headroom grows, then the second one lowers it'
S4=$(date +%s); JOB=
until [ -n "$JOB" ] || [ $(( $(date +%s) - S4 )) -gt 300 ]; do
  JOB=$(kubectl -n "$NS" get jobs -o jsonpath='{range .items[?(@.status.succeeded==1)]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)
  [ -n "$JOB" ] || sleep 2
done
echo "a Job of the CronJob had completed $(( $(date +%s) - S4 )) seconds after the wait began (the CronJob schedule is every minute)"
echo
run <<'CMD'
kubectl -n "$NS" get jobs -o custom-columns=NAME:.metadata.name,SUCCEEDED:.status.succeeded,OWNER:.metadata.ownerReferences[0].name
kubectl -n "$NS" logs job/"$JOB"
kubectl -n "$NS" get deploy overprovisioner -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas
CMD
check "the CronJob raised the overprovisioner to 3" test "$(kubectl -n "$NS" get deploy overprovisioner -o jsonpath='{.spec.replicas}')" = 3
run <<'CMD'
kubectl -n "$NS" patch cronjob headroom-before-peak -p '{"spec":{"suspend":true}}'
kubectl -n "$NS" create job lower-headroom-now --from=cronjob/headroom-after-peak
kubectl -n "$NS" wait --for=condition=Complete job/lower-headroom-now --timeout=240s
kubectl -n "$NS" get deploy overprovisioner -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas
CMD
check "the second Job lowered it to 2" test "$(kubectl -n "$NS" get deploy overprovisioner -o jsonpath='{.spec.replicas}')" = 2

echo '## step 19o: tear down'
run <<'CMD'
kind delete cluster --name "$CLUSTER"
kind get clusters 2>&1 | grep -c "^$CLUSTER$" | sed 's/^/clusters named like this one: /'
CMD
have_cluster=0
echo "checks failed: $FAILS"
echo '## done'
