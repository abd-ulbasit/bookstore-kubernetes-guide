#!/usr/bin/env bash
# Chapter 12.17: serving a model on several GPUs, memory and out-of-memory triage.
# Tier A (kind). Needs no GPU: the numbers are formulas, the Pods run on CPU.
#
# Part A needs no cluster. It runs the stdlib serving calculators of
# examples/serving-calc and their tests: weights per GPU over the tensor-parallel
# degree, the KV heads that must divide it, KV cache per GPU and what is left,
# the decode ceiling from memory bandwidth, and the bytes the two splits put on
# a link. Most tests reproduce a published figure (the chapter names them); the
# rest check invariants.
#
# Part B runs only against a kind cluster you own: the kubectl context must
# start with kind-. It creates one namespace, p12-17-oom, labelled restricted for
# enforce, audit and warn (no exception), with a default-deny NetworkPolicy. A
# Pod whose memory limit is below the working set of a model load is OOMKilled
# (deliberate: a failing step), then the same Pod with a larger limit completes.
# The step reads the reason and exit code from status, the events, and the
# kernel's count in the Pod's cgroup. It ends with the node's footprint
# (docker stats and /proc/pressure/memory). It deletes the namespace.
#
# The kind node is a container on the machine that runs kind. Nothing here reaches
# a cloud. The harness's kind cluster keeps etcd on unsafe-no-fsync, which is fine
# for a disposable lab cluster and wrong for a real one (19.06).
#
# Tools. python3 (3.9 or newer, standard library only), kubectl, jq, docker (for
# docker stats and docker exec on the node). Run with the harness as cluster=kind.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p12-17-oom
PY_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
export NS PY_IMAGE

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CALCDIR="$REPO/full-guide/examples/serving-calc"
[ -f "$CALCDIR/serving_calc.py" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
calc="python3 -I $CALCDIR/serving_calc.py"
export CALCDIR calc

for t in python3 kubectl jq; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
have_ns=0
cleanup() {
  if [ "$have_ns" = 1 ]; then kubectl delete ns "$NS" --wait=false >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## part A: the serving calculators, no cluster'

echo '## step 1: the calculators and their tests, most against a published figure'
run <<'CMD'
python3 --version
python3 -I -m unittest discover -s "$CALCDIR" 2>&1 | tail -4
CMD
check "the calculator tests pass" python3 -I -m unittest discover -s "$CALCDIR"

echo '## step 2: which tensor-parallel degrees a model accepts (the rule, in one function)'
run <<'CMD'
$calc tp qwen2.5-7b --limit 8
$calc tp llama-3.1-70b --limit 16 | grep -v refused
CMD

echo '## step 3: Llama 3.1 70B in BF16 on 80 GiB cards: weights and KV cache per GPU over the degree'
run <<'CMD'
for t in 1 2 4 8; do echo "tp=$t"; $calc report llama-3.1-70b --tp $t | sed -n '3,7p'; done
CMD

echo "## step 4: the same formulas on 12.13's card, a 24 GiB GPU at 0.90 (12.13 has 7.41 GiB and 138,839 tokens)"
run <<'CMD'
$calc report qwen2.5-7b --gpu-gib 24 --max-model-len 32768 | sed -n '3,6p'
CMD
check "12.13's figure of 138,839 tokens is reproduced" bash -c "$calc report qwen2.5-7b --gpu-gib 24 --max-model-len 32768 | grep -q ' 138839 '"

echo '## step 5: the 405B model: one node of 8 cards in FP8, then BF16 on one and on two nodes'
run <<'CMD'
echo "FP8, tp=8"; $calc report llama-3.1-405b --dtype fp8 --tp 8 | sed -n '3,7p'
echo "BF16, tp=8"; $calc report llama-3.1-405b --tp 8 | sed -n '3,7p'
echo "BF16, tp=8 x pp=2"; $calc report llama-3.1-405b --tp 8 --pp 2 | sed -n '3,7p'
CMD

echo '## step 6: the decode ceiling from memory bandwidth, batch 1, 8,192 tokens of context'
run <<'CMD'
for t in 2 4 8; do echo "70B BF16, H100 SXM, tp=$t"; $calc report llama-3.1-70b --tp $t | tail -1; done
echo "70B BF16, A100 80GB SXM, tp=8"; $calc report llama-3.1-70b --tp 8 --gpu "A100 80GB SXM" | tail -1
CMD

echo '## step 7: what the two splits put on a link in one decode step (payload only)'
run <<'CMD'
$calc wire llama-3.1-70b --batch 32 --pp 2
CMD

echo '## part B: a Pod whose memory limit is below its working set, on a kind cluster'

echo '## step 8: the cluster is a kind cluster, and one restricted namespace with default-deny'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx" ;;
  *) echo "refusing to run part B: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kubectl get ns "$NS" >/dev/null 2>&1; then echo "refusing to run: namespace $NS exists" >&2; exit 2; fi
echo
cat >namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p12-17-oom
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-17-oom}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: loader, namespace: p12-17-oom}
automountServiceAccountToken: false
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
CMD
have_ns=1

# A loader Pod: it reads a "checkpoint" of MIB mebibytes into memory, the way a naive
# loader stages weights in host memory before they go to the GPU, then holds it for 20
# seconds so the Pod's cgroup can be read while it runs (the kubelet removes the cgroup
# of a finished Pod soon after). NAME, LIMIT, MIB, RESTART (the Pod's restartPolicy).
mkpod() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: p12-17-oom, labels: {app: loader}}
spec:
  restartPolicy: $4
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: ${PY_IMAGE}
      command: ["python3", "-c", "import time; b = b'x' * ($3 * 1024 * 1024); print('loaded', len(b) // 1048576, 'MiB', flush=True); time.sleep(20)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 50m, memory: $2}
        limits: {memory: $2}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
}
# Wait until a container has been terminated once (state or lastState), up to SECONDS.
await_kill() { # POD SECONDS
  local i
  for i in $(seq 1 "$2"); do
    [ -n "$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason}' 2>/dev/null)" ] && return 0
    sleep 1
  done
  return 1
}
await_log() { # POD TEXT SECONDS
  local i
  for i in $(seq 1 "$3"); do
    kubectl -n "$NS" logs "$1" 2>/dev/null | grep -q "$2" && return 0
    sleep 1
  done
  return 1
}
await() { # POD PHASE SECONDS
  local i
  for i in $(seq 1 "$3"); do
    [ "$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "$2" ] && return 0
    sleep 1
  done
  return 1
}

NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}' | head -1)
export NODE
# What the kernel counted in a Pod's cgroup (v2), found by the Pod's UID: systemd
# names use underscores, cgroupfs names dashes. Read it while the Pod is fresh: the
# kubelet removes the cgroup of a finished Pod soon after.
podmem() {
  local u; u=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.metadata.uid}')
  docker exec "$NODE" sh -c "d=\$(find /sys/fs/cgroup -type d \\( -name '*pod${u//-/_}.slice' -o -name 'pod$u' \\) | head -1); echo memory.max: \$(cat \$d/memory.max); echo memory.peak: \$(cat \$d/memory.peak); grep -E '^oom_kill ' \$d/memory.events"
}

echo '## step 9: DELIBERATE FAILURE: a 256 MiB load under a 128Mi memory limit'
mkpod load-small 128Mi 256 Always >load-small.yaml
run <<'CMD'
grep -A3 'resources:' load-small.yaml
kubectl apply -f load-small.yaml
CMD
await_kill load-small 180
# The previous container's log first: the kubelet can remove a dead container
# once the next one has started, and then kubectl cannot read its log. Print the
# exit status and the byte count so a failure shows as a failure.
run <<'CMD'
kubectl -n "$NS" logs load-small --previous >previous.log 2>&1; rc=$?
echo "kubectl logs --previous: exit status $rc, $(wc -c <previous.log | tr -d ' ') bytes"
cat previous.log; echo
CMD
run <<'CMD'
kubectl -n "$NS" get pod load-small
kubectl -n "$NS" get pod load-small -o json | jq -c '.status.containerStatuses[0] | {restartCount, lastState: (.lastState.terminated | {reason, exitCode})}'
podmem load-small
CMD
check "the container was OOMKilled with exit code 137" bash -c "kubectl -n $NS get pod load-small -o json | jq -e '.status.containerStatuses[0].lastState.terminated | .reason == \"OOMKilled\" and .exitCode == 137'"

echo '## step 10: the Pod events show a back-off, not the cause; the status named it in step 9'
run <<'CMD'
kubectl -n "$NS" get events --field-selector involvedObject.name=load-small -o custom-columns=TYPE:.type,REASON:.reason,MESSAGE:.message --no-headers | cut -c1-110
CMD

echo '## step 11: the same load with a 512Mi limit completes'
mkpod load-large 512Mi 256 Never >load-large.yaml
run <<'CMD'
kubectl apply -f load-large.yaml
CMD
await_log load-large loaded 180
run <<'CMD'
kubectl -n "$NS" get pod load-large
podmem load-large
CMD
await load-large Succeeded 180
run <<'CMD'
kubectl -n "$NS" get pod load-large
kubectl -n "$NS" get pod load-large -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
kubectl -n "$NS" logs load-large
CMD
check "the larger limit completes" bash -c "kubectl -n $NS get pod load-large -o json | jq -e '.status.containerStatuses[0].state.terminated | .reason == \"Completed\" and .exitCode == 0'"

echo '## step 12: the footprint of the cluster for this part'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>&1
CMD

echo '## step 13: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo '## done'
exit $((FAILS > 0))
