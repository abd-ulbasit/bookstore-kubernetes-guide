#!/usr/bin/env bash
# Lab 06.05, extension: a PodDisruptionBudget sized by quorum, run on a
# three-member etcd StatefulSet. Tier A (kind).
#
# What it shows. (1) A three-member etcd with a budget of maxUnavailable 1:
# a drain of the node that holds one member evicts it, and a drain of the
# node that holds the other two is refused while that member is down, so the
# two members left keep the quorum and a write still succeeds. (2) The same
# drains under a budget copied from a Deployment habit (minAvailable 1): the
# API server lets them evict two of the three members, the quorum is lost and a
# write fails.
# (3) unhealthyPodEvictionPolicy: with the quorum lost, the default
# (IfHealthyBudget) refuses to evict the Pod that is Running but not Ready, and
# AlwaysAllow lets the drain proceed. The data is still there when the members
# come back. (4) What a budget does not cover: a worker stopped without
# warning (docker stop) is an involuntary disruption, no eviction is asked, and
# the budget only reads it afterwards.
#
# What it creates. Its own kind cluster, p06-05-q (one control plane, two
# workers), in its own kubeconfig file, so no cluster of yours is touched. It
# refuses to run if a cluster of that name exists, refuses a remote Docker
# engine, and checks that the kubectl context starts with kind-. In it:
# namespace p06-05-q, labelled restricted, with a ServiceAccount (no token
# mounted), a headless Service, a default-deny ingress NetworkPolicy plus one
# allow for the members, a StatefulSet of three etcd members and a budget.
# Every workload carries the section 1 baseline. The members keep their data on
# the cluster's default StorageClass (local-path), so each claim is bound to the
# node its member first ran on. The cluster is deleted at the end. Nothing here
# reaches a cloud account.
#
# The cluster. etcd of the control plane runs with unsafe-no-fsync: the lab
# cluster is disposable and a runner's disk is shared, so the fsync is skipped.
# Never set it on a cluster whose data you need. The Pod Security default is the
# one of examples/security-lab/kind/. The members of this lab speak plain HTTP
# and have no authentication: a lab setting, not a deployment to copy (the
# NetworkPolicy lets only the members reach each other).
#
# The drains name the member Pods with --pod-selector, so the lab shows the
# etcd budget and not the DNS and storage Pods a full drain would also move.
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the SHA-256 published beside it. The etcd image is the one kubeadm runs for
# Kubernetes 1.37 (3.7.0), pinned by digest. docker, curl and jq are taken from
# the machine, with cut, grep, mktemp and sha256sum (or shasum).
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
# The steps continue the chapter's numbering: 5a to 5x are in the other script.
IDS=(5y 5z 5aa 5ab 5ac 5ad 5ae 5af 5ag); STEP=0
step() { echo "## step ${IDS[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p06-05-q
NS=p06-05-q
KIND_V=v0.33.0 KUBECTL_V=v1.37.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CP=$CLUSTER-control-plane W1=$CLUSTER-worker W2=$CLUSTER-worker2

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

# The work directory sits under $HOME by default: Colima shares only $HOME with
# its VM, and a kind bind mount from /tmp or /var/folders shows up empty there.
# LAB_TMPDIR overrides it.
base=${LAB_TMPDIR:-$HOME/.cache}
mkdir -p "$base" && work=$(mktemp -d "$base/p06-05-q.XXXXXX") && cd "$work" || exit 1
mkdir bin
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
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints. A mismatch
# removes the file and returns 1, and the caller stops the script.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then echo "$1: sha256 ${3:0:16}... matches the pin and the published value"; else echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; fi
}

# ---- manifests -------------------------------------------------------------
# etcd 3.7.0, the version kubeadm runs for Kubernetes 1.37 (the image has no
# shell: etcd and etcdctl only). The environment of the container sets the
# etcdctl defaults, so kubectl exec runs etcdctl against the member itself.
cat >etcd.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: {name: etcd, namespace: p06-05-q}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: etcd, namespace: p06-05-q}
spec:
  clusterIP: None
  publishNotReadyAddresses: true   # members find each other before any is Ready
  selector: {app: etcd}
  ports: [{name: client, port: 2379}, {name: peer, port: 2380}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: etcd, namespace: p06-05-q}
spec:
  replicas: 3
  serviceName: etcd
  podManagementPolicy: Parallel    # a member is not Ready until a quorum exists
  selector: {matchLabels: {app: etcd}}
  template:
    metadata: {labels: {app: etcd}}
    spec:
      serviceAccountName: etcd
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 10
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      topologySpreadConstraints:
        - {maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: ScheduleAnyway, nodeTaintsPolicy: Honor, labelSelector: {matchLabels: {app: etcd}}}
      containers:
        - name: etcd
          image: registry.k8s.io/etcd@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5 # 3.7.0-0
          command: [etcd]
          args:
            - --name=$(POD_NAME)
            - --data-dir=/var/lib/etcd/data
            - --listen-client-urls=http://0.0.0.0:2379
            - --advertise-client-urls=http://$(POD_NAME).etcd.p06-05-q.svc.cluster.local:2379
            - --listen-peer-urls=http://0.0.0.0:2380
            - --initial-advertise-peer-urls=http://$(POD_NAME).etcd.p06-05-q.svc.cluster.local:2380
            - --initial-cluster-token=p06-05-q
            - --initial-cluster=etcd-0=http://etcd-0.etcd.p06-05-q.svc.cluster.local:2380,etcd-1=http://etcd-1.etcd.p06-05-q.svc.cluster.local:2380,etcd-2=http://etcd-2.etcd.p06-05-q.svc.cluster.local:2380
            - --initial-cluster-state=new
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: ETCDCTL_ENDPOINTS, value: "http://127.0.0.1:2379"}
            - {name: ETCDCTL_COMMAND_TIMEOUT, value: 5s}
          ports: [{name: client, containerPort: 2379}, {name: peer, containerPort: 2380}]
          readinessProbe: {httpGet: {path: /health, port: 2379}, periodSeconds: 2, timeoutSeconds: 2, failureThreshold: 2}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: data, mountPath: /var/lib/etcd}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
EOF
cat >netpol.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p06-05-q}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-members, namespace: p06-05-q}
spec:
  podSelector: {matchLabels: {app: etcd}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: etcd}}}]
      ports: [{port: 2379}, {port: 2380}]
EOF
cat >ns.yaml <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: p06-05-q
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
EOF
# pdb_yaml LIMIT POLICY: the budget of the three members.
pdb_yaml() {
  cat <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: etcd, namespace: p06-05-q}
spec:
  $1
  unhealthyPodEvictionPolicy: $2
  selector: {matchLabels: {app: etcd}}
EOF
}

# ---- helpers ----------------------------------------------------------------
PODS="kubectl -n $NS get pods -l app=etcd --sort-by=.metadata.name -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type==\"Ready\")].status,PHASE:.status.phase,NODE:.spec.nodeName'"
PDBS="kubectl -n $NS get pdb etcd -o json | jq -c '.status | {expectedPods, currentHealthy, desiredHealthy, disruptionsAllowed}'"
allowed() { kubectl -n $NS get pdb etcd -o jsonpath='{.status.disruptionsAllowed}' 2>/dev/null; }
healthy() { kubectl -n $NS get pdb etcd -o jsonpath='{.status.currentHealthy}' 2>/dev/null; }
ready_count() { kubectl -n $NS get pods -l app=etcd -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True; }
# wait_val FUNCTION VALUE SECONDS: poll until FUNCTION prints VALUE.
wait_val() { local f=$1 v=$2 limit=$3 t0=$SECONDS; until [ "$($f)" = "$v" ]; do [ $((SECONDS-t0)) -ge "$limit" ] && { echo "TIMEOUT: $f did not reach $v in ${limit}s"; FAILS=$((FAILS+1)); return 1; }; sleep 2; done; }
pods_on() { kubectl -n $NS get pods -l app=etcd --field-selector spec.nodeName="$1" -o name 2>/dev/null | wc -l | tr -d ' '; }
first_pod_on() { kubectl -n $NS get pods -l app=etcd --field-selector spec.nodeName="$1" --sort-by=.metadata.name -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }

step 'the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
each <<'CMD'
kind version; kubectl version --client | head -1
CMD

step 'a kind cluster of its own: one control plane, two workers, etcd without fsync'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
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
              # Lab cluster only: the cluster is disposable and the disk is shared.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
each <<'CMD'
kubectl get nodes
kubectl get storageclass
CMD

step 'three etcd members and a budget of maxUnavailable 1: the quorum of three is two'
pdb_yaml 'maxUnavailable: 1' AlwaysAllow >pdb.yaml
each <<CMD
cat etcd.yaml
cat pdb.yaml
kubectl apply -f ns.yaml -f netpol.yaml -f etcd.yaml -f pdb.yaml
CMD
wait_val ready_count 3 300
wait_val allowed 1 60
each <<CMD
$PODS
kubectl get pv -o 'custom-columns=CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]'
$PDBS
kubectl -n $NS exec etcd-0 -- etcdctl member list | cut -d, -f2,3
kubectl -n $NS exec etcd-0 -- etcdctl put orders/1 paid
kubectl -n $NS exec etcd-1 -- etcdctl get orders/1
CMD
# The node with fewer members is drained first. kind and the scheduler decide the
# spread, so the script reads it and names the nodes in the commands below.
n1=$(pods_on $W1); n2=$(pods_on $W2)
echo "members on $W1: $n1, on $W2: $n2"; echo
if [ "$n1" = 1 ] && [ "$n2" = 2 ]; then SMALL=$W1 BIG=$W2
elif [ "$n1" = 2 ] && [ "$n2" = 1 ]; then SMALL=$W2 BIG=$W1
else echo "the members are not spread two and one: stopping" >&2; exit 1; fi

step "first drain: $SMALL holds one member; the budget allows it"
each <<CMD
kubectl drain $SMALL --pod-selector=app=etcd --delete-emptydir-data --timeout=60s
CMD
wait_val allowed 0 60
P=$(first_pod_on $BIG)
each <<CMD
$PODS
$PDBS
kubectl -n $NS exec $P -- etcdctl put orders/2 shipped
kubectl -n $NS exec $P -- etcdctl get orders/ --prefix
CMD

step "second drain, deliberate: $BIG holds two members and one is already down; the budget refuses"
each <<CMD
kubectl drain $BIG --pod-selector=app=etcd --delete-emptydir-data --timeout=20s; echo "exit status: \$?"
$PODS
$PDBS
kubectl -n $NS exec $P -- etcdctl put orders/3 refunded
CMD
echo "# the failed drain left $BIG cordoned: uncordon both nodes, wait for the member to rejoin"; echo
each <<CMD
kubectl uncordon $SMALL $BIG
CMD
wait_val ready_count 3 180
wait_val allowed 1 60
each <<CMD
$PODS
$PDBS
CMD

step 'a budget copied from a Deployment habit, deliberate: minAvailable 1 lets two evictions through and the quorum is lost'
pdb_yaml 'minAvailable: 1' IfHealthyBudget >pdb-min1.yaml
each <<CMD
cat pdb-min1.yaml
kubectl apply -f pdb-min1.yaml
CMD
wait_val allowed 2 60
each <<CMD
$PDBS
kubectl drain $SMALL --pod-selector=app=etcd --delete-emptydir-data --timeout=60s
kubectl drain $BIG --pod-selector=app=etcd --delete-emptydir-data --timeout=20s; echo "exit status: \$?"
CMD
wait_val ready_count 0 90
S=$(kubectl -n $NS get pods -l app=etcd --field-selector spec.nodeName="$BIG" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
each <<CMD
$PODS
$PDBS
kubectl -n $NS exec $S -- etcdctl put orders/4 lost 2>&1 | grep -v '^{"level"'; echo "exit status: \${PIPESTATUS[0]}"
kubectl -n $NS exec $S -- etcdctl endpoint health 2>&1 | grep -v '^{"level"'; echo "exit status: \${PIPESTATUS[0]}"
CMD

step 'unhealthyPodEvictionPolicy: the default keeps the member that is Running but not Ready; AlwaysAllow lets the drain evict it'
# The budget is still the one of the last step: IfHealthyBudget, written out.
each <<CMD
kubectl -n $NS get pdb etcd -o jsonpath='{.spec.unhealthyPodEvictionPolicy}{"\n"}'
kubectl -n $NS patch pdb etcd --type merge -p '{"spec":{"unhealthyPodEvictionPolicy":"AlwaysAllow"}}'
kubectl -n $NS get pdb etcd -o jsonpath='{.spec.unhealthyPodEvictionPolicy}{"\n"}'
kubectl drain $BIG --pod-selector=app=etcd --delete-emptydir-data --timeout=60s; echo "exit status: \$?"
$PODS
CMD
echo "# the budget sized by quorum again, the nodes uncordoned: the claims are bound to their nodes, so the members come back with their data"; echo
pdb_yaml 'maxUnavailable: 1' AlwaysAllow >pdb.yaml
each <<CMD
kubectl apply -f pdb.yaml
kubectl uncordon $SMALL $BIG
CMD
wait_val ready_count 3 240
wait_val allowed 1 60
each <<CMD
$PODS
$PDBS
kubectl -n $NS exec etcd-0 -- etcdctl get orders/ --prefix
kubectl -n $NS exec etcd-0 -- etcdctl put orders/5 restored
CMD

step "what a budget does not cover: $SMALL stopped without warning (docker stop), deliberate"
SMALLPOD=$(first_pod_on $SMALL)
P=$(first_pod_on $BIG)
each <<CMD
docker stop $SMALL
CMD
wait_val healthy 2 180
each <<CMD
kubectl get nodes
$PODS
$PDBS
kubectl -n $NS exec $P -- etcdctl put orders/6 survived
kubectl -n $NS get events --field-selector reason=Evicted
CMD
echo "# no eviction was asked for: the budget read the loss afterwards. Start the node again."; echo
each <<CMD
docker start $SMALL
CMD
kubectl wait --for=condition=Ready "node/$SMALL" --timeout=180s >/dev/null 2>&1
wait_val ready_count 3 240
wait_val allowed 1 60
each <<CMD
kubectl get nodes
$PODS
$PDBS
kubectl -n $NS exec $SMALLPOD -- etcdctl get orders/ --prefix
CMD

step 'the footprint, then cleanup'
each <<CMD
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W1 $W2
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
check 'the API answers' kubectl get --raw /readyz
check 'three members are Ready' test "$(ready_count)" = 3
check 'the three orders written before the quorum loss are still there' sh -c "test \"\$(kubectl -n $NS exec etcd-0 -- etcdctl get orders/ --prefix --keys-only | grep -c orders/)\" -ge 3"
check 'no node is left cordoned' sh -c '! kubectl get nodes -o jsonpath="{.items[*].spec.unschedulable}" | grep -q true'
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
each <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0
exit $((FAILS > 0))
