#!/usr/bin/env bash
# Lab 12.03, submission step: `submit` and `why`, two commands in a small Python package
# (examples/ml-submit) that stamp a queued JobSet for a researcher and say why a job is pending.
# CPU only: Kueue and JobSet are the real controllers, and the "training" is a shell loop that
# writes a step counter to a checkpoint volume. No job trains anything, and no GPU is involved.
#
# Part A needs no cluster: uv at a pinned release, the locked packages, ruff and pytest.
# Part B runs against a kind cluster it was given (the kubectl context must start with kind-):
# it installs JobSet v0.13.1 and Kueue v0.21.1 (charts checked against a pinned SHA-256, images
# pinned by digest), makes two tenant namespaces, p12-03-team-a and p12-03-team-b, each with its
# own LocalQueue, a researcher identity and a checkpoint volume, and then runs the two commands as
# a researcher: a first job, borrowing, a job that waits for quota, three refusals, a preemption,
# and a workload that waits on an admission check. Every namespace is labelled restricted, and
# every Pod carries the section 1 baseline. Nothing reaches a cloud.
#
# The lab removes everything it created (the Helm releases, the namespaces, the cluster-scoped
# queue objects, the roles and the CRDs) and the work directory. Run it from any directory; it
# finds the repository from its own path. Needs kubectl 1.37 and helm 3.22 on the PATH, curl, jq,
# tar and docker. About 3 minutes on a 4 vCPU runner, setup included. The harness runs it with cluster=kind (one
# node, etcd with fsync on, from cluster-restricted-default.yaml).
set +e

# Read commands from stdin, one per line: print each as "$ command" and run it, with its output below
# it and an [exit N] line when it fails. A blank line follows the block.
run() { local line rc; while IFS= read -r line; do printf '$ %s\n' "$line"; eval "$line" 2>&1; rc=$?; [ "$rc" -ne 0 ] && echo "[exit $rc]"; done; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

UV_V=0.14.0 JOBSET_V=0.13.1 KUEUE_V=0.21.1
JOBSET_TAG='v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa' # index digest of v0.13.1
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
JOBSET_CHART_SHA=976eeb2963e32f99597078cb5ff3385cbc9aea8650a0f6e8044924460de8c207
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
JSNS=p12-03-jobset KQNS=p12-03-kueue TA=p12-03-team-a TB=p12-03-team-b

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PKG="$REPO/full-guide/examples/ml-submit"
OPS="$REPO/full-guide/examples/ops-scripts/python"
[ -f "$PKG/pyproject.toml" ] && [ -f "$OPS/kube_ops.py" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in curl jq tar kubectl helm docker; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
if kubectl get crd -o name 2>/dev/null | grep -qE 'kueue\.x-k8s\.io|jobset\.x-k8s\.io'; then
  echo "refusing to run: this cluster already has Kueue or JobSet CRDs; the lab installs and removes them" >&2; exit 2; fi

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
export UV_CACHE_DIR="$work/uv-cache" UV_PROJECT_ENVIRONMENT="$work/venv" PYTHONDONTWRITEBYTECODE=1
INSTALLED=
cleanup() {
  if [ -n "$INSTALLED" ]; then
    kubectl delete jobset --all -A --wait=false >/dev/null 2>&1
    kubectl delete clusterqueue,resourceflavor,workloadpriorityclass,admissioncheck --all >/dev/null 2>&1
    helm uninstall kueue -n "$KQNS" >/dev/null 2>&1; helm uninstall jobset -n "$JSNS" >/dev/null 2>&1
    kubectl delete namespace "$TA" "$TB" "$KQNS" "$JSNS" --wait=false >/dev/null 2>&1
    kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=p12-03 >/dev/null 2>&1
    for c in $(kubectl get crd -o name 2>/dev/null | grep -E 'kueue\.x-k8s\.io|jobset\.x-k8s\.io'); do
      kubectl delete "$c" --wait=false >/dev/null 2>&1; done
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of uv's archive, copied from the .sha256 file the release publishes beside it.
case "$os-$arch" in
  linux-amd64)  UV_TRIPLE=x86_64-unknown-linux-gnu UV_SHA=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9 ;;
  linux-arm64)  UV_TRIPLE=aarch64-unknown-linux-gnu UV_SHA=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef ;;
  darwin-arm64) UV_TRIPLE=aarch64-apple-darwin UV_SHA=9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1 ;;
  darwin-amd64) UV_TRIPLE=x86_64-apple-darwin UV_SHA=07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with the
# checksum the project publishes. PUBLISHED is a checksum file's URL, or - when the project publishes none
# for this file; then the pin is the only check. A mismatch removes the file.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL --retry 3 "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# The two commands, as a team's researcher. TEAM picks the kubeconfig. Each runs `python -m bksubmit`
# from the package directory, with the package and 08.08's kube_ops.py on the path.
TEAM=a
bk() { (cd "$PKG" && PYTHONPATH="$PKG/src:$OPS" KUBECONFIG="$work/researcher-$TEAM.kubeconfig" uv run --frozen --no-sync python -m bksubmit -n "p12-03-team-$TEAM" "$@"); }
submit() { local f=$1; shift; bk submit "$work/$f" "$@"; }
why() { bk why "$@"; }
# The training stand-in: a loop that writes its step to the checkpoint volume and resumes from it.
mkspec() { # NAME WORKERS PRIORITY STEPS [IMAGE]
  cat >"$work/$1.yaml" <<YAML
name: $1
image: ${5:-$BUSYBOX}
command:
  - sh
  - -c
  - |
    d=\$CKPT_DIR/\$RANK; mkdir -p "\$d"; s=\$(cat "\$d/step" 2>/dev/null || echo 0)
    trap 'echo "rank \$RANK: SIGTERM at step \$s"; exit 143' TERM
    echo "rank \$RANK of \$WORLD_SIZE resumed from step \$s"
    while [ "\$s" -lt $4 ]; do s=\$((s+1)); echo "\$s" > "\$d/step.tmp"; mv "\$d/step.tmp" "\$d/step"; sleep 1; done
    echo "rank \$RANK finished at step \$s"
workers: $2
cpu: 250m
memory: 64Mi
priority: $3
checkpoint: ckpt
YAML
}
ready() { kubectl -n "$1" get workloads -o json | jq -e --arg o "$2" '[.items[] | select(.metadata.ownerReferences[0].name == $o) | select(any(.status.conditions[]?; .type == "PodsReady" and .status == "True"))] | length == 1'; }
# The ClusterQueue's own status trails the Workload's by a moment: wait until it shows this much cpu reserved.
cq_cpu() { kubectl get clusterqueue "$1" -o json | jq -e --arg v "$2" '[.status.flavorsReservation[]?.resources[]? | select(.name == "cpu" and .total == $v)] | length == 1'; }
admitted() { kubectl -n "$1" get workloads -o json | jq -e --arg o "$2" '[.items[] | select(.metadata.ownerReferences[0].name == $o) | select(any(.status.conditions[]?; .type == "Admitted" and .status == "True"))] | length == 1'; }
reason() { kubectl -n "$1" get workloads -o json | jq -e --arg o "$2" --arg r "$3" '[.items[] | select(.metadata.ownerReferences[0].name == $o) | select(any(.status.conditions[]?; .type == "QuotaReserved" and .reason == $r))] | length == 1'; }
evicted() { kubectl -n "$TA" get workloads -o json | jq -r '[.items[] | select(any(.status.conditions[]?; .type == "Evicted" and .status == "True")) | .metadata.ownerReferences[0].name][0] // empty'; }

echo '## step 8a: the tools and the charts, each checked against a SHA-256 before it is used'
get "uv $UV_V" "https://github.com/astral-sh/uv/releases/download/$UV_V/uv-$UV_TRIPLE.tar.gz" "$UV_SHA" "https://github.com/astral-sh/uv/releases/download/$UV_V/uv-$UV_TRIPLE.tar.gz.sha256" uv.tgz || exit 2
tar -xzf uv.tgz -C . "uv-$UV_TRIPLE/uv" && mv "uv-$UV_TRIPLE/uv" bin/uv && chmod +x bin/uv
get "JobSet chart $JOBSET_V" "https://github.com/kubernetes-sigs/jobset/releases/download/v$JOBSET_V/jobset-$JOBSET_V.tgz" "$JOBSET_CHART_SHA" - "jobset-$JOBSET_V.tgz" || exit 2
get "Kueue chart $KUEUE_V" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz" "$KUEUE_CHART_SHA" - "kueue-$KUEUE_V.tgz" || exit 2
run <<'CMD'
uv --version; kubectl version --client | head -1; helm version --short
kubectl config current-context
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
CMD

echo '## part A: the unit tests, no cluster'
echo '## step 8b: the locked packages, the linter and the tests (uv installs only files whose hash is in uv.lock)'
run <<'CMD'
(cd "$PKG" && uv sync --locked --managed-python --python 3.12 2>&1 | grep -E '^(Installed|Audited)')
(cd "$PKG" && uv run --frozen --no-sync python --version)
(cd "$PKG" && uv run --frozen --no-sync python -c 'import kubernetes; print("kubernetes client", kubernetes.__version__)')
(cd "$PKG" && uv run --frozen --no-sync ruff check --no-cache)
(cd "$PKG" && uv run --frozen --no-sync pytest -q -p no:cacheprovider 2>&1 | tail -n 1)
CMD
echo '--- (deliberate) one wheel hash in a copy of uv.lock is changed to zeros: uv refuses the file and installs nothing from it'
mkdir tamper && cp "$PKG/pyproject.toml" "$PKG/uv.lock" tamper/
sed -E -i.bak '/certifi-[^"]*py3-none-any\.whl/ s/hash = "sha256:[0-9a-f]{64}"/hash = "sha256:0000000000000000000000000000000000000000000000000000000000000000"/' tamper/uv.lock
rm -f tamper/uv.lock.bak
run <<'CMD'
(cd tamper && UV_CACHE_DIR="$work/tamper-cache" UV_PROJECT_ENVIRONMENT="$work/tamper-venv" uv sync --locked --python 3.12 2>&1 | grep -E 'Failed to download|Hash mismatch|sha256:')
CMD
check "uv stopped on the wrong hash" sh -c '! (cd tamper && UV_CACHE_DIR="$1/tamper-cache" UV_PROJECT_ENVIRONMENT="$1/tamper-venv" uv sync --locked --python 3.12)' _ "$work"
check "ruff is clean" sh -c 'cd "$1" && uv run --frozen --no-sync ruff check --no-cache' _ "$PKG"
check "the unit tests pass" sh -c 'cd "$1" && uv run --frozen --no-sync pytest -q -p no:cacheprovider' _ "$PKG"

echo '## part B: a cluster'
echo '## step 8c: four namespaces, all restricted; JobSet and Kueue at pinned versions, images by digest'
INSTALLED=1
for n in "$JSNS" "$KQNS" "$TA" "$TB"; do
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    app.kubernetes.io/part-of: p12-03\n    pod-security.kubernetes.io/enforce: restricted\n    pod-security.kubernetes.io/audit: restricted\n    pod-security.kubernetes.io/warn: restricted\n---\n' "$n"
done | kubectl apply -f - >/dev/null
cat >jobset-values.yaml <<YAML
image: {tag: "$JOBSET_TAG"}
YAML
cat >kueue-values.yaml <<YAML
controllerManager:
  manager:
    image:
      tag: $KUEUE_TAG
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["jobset.x-k8s.io/jobset"]}
YAML
run <<'CMD'
helm install jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait --timeout 5m -f jobset-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
helm install kueue "kueue-$KUEUE_V.tgz" -n "$KQNS" --wait --timeout 5m -f kueue-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl get pods -n "$JSNS" -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get pods -n "$KQNS" -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get ns "$JSNS" "$KQNS" "$TA" "$TB" -L pod-security.kubernetes.io/enforce
CMD

echo '## step 8d: the platform side: a cohort of two ClusterQueues, a LocalQueue per tenant, two priority classes'
cat >queues.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-03-default}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: research-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: research-high}
value: 1000
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-03-team-a-cq}
spec:
  cohortName: p12-03-research
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  preemption: {withinClusterQueue: LowerPriority}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-03-default
          resources:
            - {name: cpu, nominalQuota: "1", borrowingLimit: 500m}
            - {name: memory, nominalQuota: 1Gi, borrowingLimit: 512Mi}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-03-team-b-cq}
spec:
  cohortName: p12-03-research
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TB}}
  preemption: {withinClusterQueue: LowerPriority}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-03-default
          resources:
            - {name: cpu, nominalQuota: "1"}
            - {name: memory, nominalQuota: 1Gi}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: research, namespace: $TA}
spec: {clusterQueue: p12-03-team-a-cq}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: research, namespace: $TB}
spec: {clusterQueue: p12-03-team-b-cq}
YAML
# Kueue's webhook answers a few seconds after its Pod is Ready: poll a server-side dry run, which calls it.
wait_until 120 eval 'kubectl apply --dry-run=server -f queues.yaml'
run <<'CMD'
cat queues.yaml
kubectl apply -f queues.yaml
kubectl wait --for=condition=Active clusterqueue/p12-03-team-a-cq clusterqueue/p12-03-team-b-cq --timeout=60s
CMD

echo '## step 8e: each tenant: a ServiceAccount for the job, a checkpoint volume, default-deny, and a researcher who can only submit and read'
for t in a b; do
  ns=p12-03-team-$t
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: trainer, namespace: $ns}
automountServiceAccountToken: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: ckpt, namespace: $ns}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $ns}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: researcher, namespace: $ns}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: researcher, namespace: $ns}
rules:
  - {apiGroups: [jobset.x-k8s.io], resources: [jobsets], verbs: [get, list, create, patch, delete]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloads, localqueues], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods, events], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods/log], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: researcher, namespace: $ns}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: researcher}
subjects: [{kind: ServiceAccount, name: researcher, namespace: $ns}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-03-team-$t-queue, labels: {app.kubernetes.io/part-of: p12-03}}
rules:
  - {apiGroups: [kueue.x-k8s.io], resources: [clusterqueues], resourceNames: [p12-03-team-$t-cq], verbs: [get]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloadpriorityclasses], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-03-team-$t-queue, labels: {app.kubernetes.io/part-of: p12-03}}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-03-team-$t-queue}
subjects: [{kind: ServiceAccount, name: researcher, namespace: $ns}]
---
YAML
done >tenants.yaml
# One kubeconfig per researcher: the cluster's address and CA, and a one-hour token for that ServiceAccount.
server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >ca.crt
mkkube() { # TEAM
  local ns=p12-03-team-$1 out="$work/researcher-$1.kubeconfig" tok
  tok=$(kubectl -n "$ns" create token researcher --duration=1h) || return 1
  kubectl --kubeconfig "$out" config set-cluster lab --server="$server" --certificate-authority="$work/ca.crt" --embed-certs >/dev/null
  kubectl --kubeconfig "$out" config set-credentials researcher --token="$tok" >/dev/null
  kubectl --kubeconfig "$out" config set-context lab --cluster=lab --user=researcher --namespace="$ns" >/dev/null
  kubectl --kubeconfig "$out" config use-context lab >/dev/null
}
run <<'CMD'
kubectl apply -f tenants.yaml | wc -l
kubectl -n "$TA" get serviceaccount,persistentvolumeclaim,networkpolicy,role,rolebinding -o name
CMD
mkkube a; mkkube b
# ra is kubectl with team-a's researcher kubeconfig, so every answer below is the researcher's.
ra() { kubectl --kubeconfig "$work/researcher-a.kubeconfig" "$@"; }
echo '$ # ra is kubectl with team-a'"'"'s researcher kubeconfig'
run <<'CMD'
ra auth can-i create jobsets.jobset.x-k8s.io -n p12-03-team-a
ra auth can-i create jobsets.jobset.x-k8s.io -n p12-03-team-b
ra auth can-i create pods -n p12-03-team-a
ra auth can-i get secrets -n p12-03-team-a
ra auth can-i get clusterqueues.kueue.x-k8s.io/p12-03-team-a-cq 2>/dev/null
ra auth can-i get clusterqueues.kueue.x-k8s.io/p12-03-team-b-cq 2>/dev/null
ra auth can-i patch workloads.kueue.x-k8s.io --subresource=status -n p12-03-team-a
CMD

echo '## step 8f: the first job: the spec, a server-side dry run, then the real thing, twice'
mkspec tune-1 2 research-low 150
mkspec tune-2 4 research-low 150
run <<'CMD'
cat "$work/tune-1.yaml"
CMD
run <<'CMD'
submit tune-1.yaml --dry-run
CMD
run <<'CMD'
kubectl -n "$TA" get jobsets 2>&1
submit tune-1.yaml
submit tune-1.yaml
CMD
run <<'CMD'
submit tune-2.yaml
CMD
wait_until 120 admitted "$TA" tune-1
wait_until 120 admitted "$TA" tune-2
check "tune-1 is admitted" admitted "$TA" tune-1
check "tune-2 is admitted" admitted "$TA" tune-2
wait_until 120 ready "$TA" tune-1
wait_until 120 ready "$TA" tune-2
wait_until 30 cq_cpu p12-03-team-a-cq 1500m

echo '## step 8g: why, for a job that is running, and for one that is borrowing'
run <<'CMD'
why tune-1
why tune-2
CMD

echo '## step 8h: a job that has to wait, and the namespace at a glance (two jobs to a page: the list follows the continue token)'
mkspec tune-3 2 research-low 150
run <<'CMD'
submit tune-3.yaml
CMD
wait_until 60 reason "$TA" tune-3 WaitingForQuota
run <<'CMD'
why tune-3
why --page-size 2
CMD
check "tune-3 waits for quota" reason "$TA" tune-3 WaitingForQuota

echo '## step 8i: three refusals, deliberate: a gang that can never fit, an image without a digest, and a neighbour'"'"'s namespace'
mkspec xl 8 research-low 150
mkspec tagged 2 research-low 150 busybox:1.36
echo '--- (deliberate) the gang asks for more than nominal plus borrowing: submit refuses before anything is sent'
run <<'CMD'
submit xl.yaml
CMD
echo '--- the check is advisory: --allow-over-quota sends it, and Kueue says the same thing in its own words'
run <<'CMD'
submit xl.yaml --allow-over-quota
CMD
wait_until 60 reason "$TA" xl ExceedsMaxQuota
run <<'CMD'
why xl
CMD
echo '--- (deliberate) a tag instead of a digest'
run <<'CMD'
submit tagged.yaml
CMD
echo '--- (deliberate) team-a'"'"'s researcher asks for team-b'"'"'s namespace'
run <<'CMD'
submit tune-1.yaml -n p12-03-team-b
CMD
check "xl is ExceedsMaxQuota" reason "$TA" xl ExceedsMaxQuota
run <<'CMD'
ra delete jobset xl tune-3
CMD

echo '## step 8j: a higher priority job takes quota from a lower one, and why says who and what happens next'
mkspec hi-1 2 research-high 25
run <<'CMD'
submit hi-1.yaml
CMD
wait_until 90 eval '[ -n "$(evicted)" ]'
VICTIM=$(evicted)
check "a lower priority job was evicted" test -n "$VICTIM"
wait_until 90 reason "$TA" "$VICTIM" WaitingForQuota
run <<'CMD'
why "$VICTIM"
why
CMD
wait_until 150 eval 'kubectl -n "$TA" get jobset hi-1 -o jsonpath="{.status.terminalState}" | grep -q Completed'
wait_until 150 admitted "$TA" "$VICTIM"
wait_until 90 ready "$TA" "$VICTIM"
run <<'CMD'
why "$VICTIM"
kubectl -n "$TA" logs -l "jobset.sigs.k8s.io/jobset-name=$VICTIM" --max-log-requests 8 | grep resumed | sort | head -n 2
CMD
check "the victim was admitted again and resumed from its checkpoint" sh -c 'kubectl -n "$1" logs -l "jobset.sigs.k8s.io/jobset-name=$2" --max-log-requests 8 | grep -qE "resumed from step [1-9]"' _ "$TA" "$VICTIM"

echo '## step 8k: a workload that waits on an admission check (the lab sets the check'"'"'s state, standing in for the controller that would)'
cat >check.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata: {name: p12-03-manual-check}
spec: {controllerName: example.com/p12-03-manual}
YAML
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
run <<'CMD'
kubectl apply -f check.yaml
kubectl patch admissioncheck p12-03-manual-check --subresource=status --type=merge -p "{\"status\":{\"conditions\":[{\"type\":\"Active\",\"status\":\"True\",\"reason\":\"Active\",\"message\":\"the lab stands in for the check controller\",\"lastTransitionTime\":\"$(now)\"}]}}"
kubectl patch clusterqueue p12-03-team-b-cq --type=merge -p '{"spec":{"admissionChecksStrategy":{"admissionChecks":[{"name":"p12-03-manual-check"}]}}}'
kubectl wait --for=condition=Active clusterqueue/p12-03-team-b-cq --timeout=60s
CMD
mkspec sweep-1 2 research-low 20
TEAM=b
run <<'CMD'
submit sweep-1.yaml
CMD
wait_until 60 eval 'kubectl -n "$TB" get workloads -o json | jq -e "[.items[] | select(any(.status.conditions[]?; .type == \"QuotaReserved\" and .status == \"True\"))] | length == 1"'
wait_until 30 cq_cpu p12-03-team-b-cq 500m
run <<'CMD'
why sweep-1
CMD
check "sweep-1 waits on the check" sh -c 'kubectl -n "$1" get workloads -o json | jq -e "[.items[] | select(.status.admissionChecks[0].state == \"Pending\")] | length == 1"' _ "$TB"
W=$(kubectl -n "$TB" get workloads -o name | head -n 1)
run <<'CMD'
kubectl -n "$TB" patch "$W" --subresource=status --type=merge -p "{\"status\":{\"admissionChecks\":[{\"name\":\"p12-03-manual-check\",\"state\":\"Ready\",\"message\":\"released by the lab\",\"lastTransitionTime\":\"$(now)\"}]}}"
CMD
wait_until 60 admitted "$TB" sweep-1
wait_until 90 ready "$TB" sweep-1
run <<'CMD'
why sweep-1
CMD
check "sweep-1 is admitted once the check is Ready" admitted "$TB" sweep-1
TEAM=a

echo '## step 8l: the footprint with both controllers and the jobs running'
NODE="${ctx#kind-}-control-plane"  # kind names the node container after the cluster, here the one kubectl points at
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
docker exec "$NODE" crictl stats -o json 2>/dev/null | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-03")) | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(((.memory.workingSetBytes.value // "0") | tonumber) / 1048576 | floor) MiB"' | awk '{t += $3; if ($2 ~ /controller|manager/) print} END {print "working set of all p12-03 Pods, in total: " t " MiB"}'
CMD

echo '## step 8m: remove everything, CRDs included'
run <<'CMD'
kubectl delete jobset --all -A --wait=true --timeout=180s
kubectl delete clusterqueue,resourceflavor,workloadpriorityclass,admissioncheck --all --wait=true --timeout=120s
CMD
run <<'CMD'
helm uninstall kueue -n "$KQNS" --wait
helm uninstall jobset -n "$JSNS" --wait
kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=p12-03
kubectl delete namespace "$TA" "$TB" "$KQNS" "$JSNS" --wait=true --timeout=240s
CMD
for c in $(kubectl get crd -o name 2>/dev/null | grep -E 'kueue\.x-k8s\.io|jobset\.x-k8s\.io'); do kubectl delete "$c" --wait=true --timeout=240s >/dev/null 2>&1; done
INSTALLED=
run <<'CMD'
echo "Kueue and JobSet CRDs left: $(kubectl get crd -o name | grep -c -E 'kueue|jobset')"
echo "p12-03 namespaces left: $(kubectl get namespace -o name | grep -c p12-03)"
CMD
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
