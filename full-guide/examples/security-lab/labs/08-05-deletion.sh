#!/usr/bin/env bash
# Lab 08.05, steps 12a to 12n: deletion mechanics and stuck namespaces. Tier A
# (kind).
#
# What it shows. (12a to 12d) The three cascade modes on ConfigMaps that name an
# owner, with a finalizer on each child so the garbage collector's work can be
# read before it finishes: background (the default), foreground with
# blockOwnerDeletion, and orphan. (12e to 12g) A namespace stuck Terminating
# because one object carries a finalizer whose controller is gone: the
# namespace's conditions, the list of what remains, and the fix on the object.
# (12h to 12k) A namespace stuck because an APIService is unavailable: the two
# reasons the aggregator gives for a missing Service and for a Service nothing
# answers behind (ServiceNotFound, FailedDiscoveryCheck), the namespace
# condition, the line the garbage collector logs, a background delete that
# the collector still completes meanwhile, and the fix. (12l) The
# finalize subresource as the last resort, and what it leaves behind. (12m) The
# footprint. (12n) The last cleanup.
#
# What it creates. Nothing outside the kind cluster the kubectl context names:
# it refuses to run unless that context starts with kind-. In it, five
# namespaces p08-05-gc, p08-05-stuck, p08-05-victim, p08-05-agg and
# p08-05-force, each labelled restricted, ConfigMaps, one Service with a
# hand-written EndpointSlice, and one APIService. No workload runs, so no
# image is pulled and the section 1 baseline has nothing to apply to. The
# steps delete all of it, and an exit trap clears what an early stop leaves.
# Nothing here reaches a cloud account. Run it from any directory, on a kind
# cluster built from examples/security-lab/kind/cluster-restricted-default.yaml.
#
# Tools. kubectl and jq are taken from the machine. This lab pins no tool by
# digest: the workflow installs kubectl at v1.37.2, and jq comes from the runner
# image and is not pinned. The script refuses to run unless the kubectl client
# and the cluster's API server are both 1.37, and step 12a prints their
# versions. Docker is used for the footprint step only and must be a local
# engine.
#
# Polling. Where a step reads state that a controller sets a moment later (the
# namespace conditions in 12e, 12h, 12i and 12j, and the children's removal
# after each cascade mode), the script waits for it first with wait_until, and
# the wait is not printed. Run by hand, a read can come back empty: repeat it.
#
# The steps that induce a failure are labelled "deliberate". The APIService in
# 12i sets insecureSkipTLSVerify so that the API server accepts it without a
# CA bundle: that is a lab shortcut, and a real registration carries caBundle.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every second until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }
gone() { ! kubectl get "$@" >/dev/null 2>&1; }
none_left() { [ -z "$(kubectl -n p08-05-gc get configmap -l lab=p08-05 -o name 2>/dev/null)" ]; }
has_ts() { [ -n "$(kubectl get "$@" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ]; }
cond_true() { [ "$(kubectl get namespace "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null)" = True ]; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }
# The output depends on 1.37 (the Endpoints warning, the -v=8 body, the FQDN
# warning), so refuse any other minor version, client or server.
for who in clientVersion serverVersion; do
  v=$(kubectl version -o json 2>/dev/null | jq -r ".$who.gitVersion // empty")
  case "$v" in
    v1.37.*) ;;
    *) echo "refusing to run: $who is '${v:-unknown}', and this lab needs 1.37" >&2; exit 2 ;;
  esac
done
for n in gc stuck victim agg force; do
  if kubectl get namespace "p08-05-$n" >/dev/null 2>&1; then
    echo "refusing to run: namespace p08-05-$n already exists" >&2; exit 2
  fi
done
export ctx

# mk PARENT: a ConfigMap and two children that name it as their owner. Both
# children carry a finalizer nobody will run, so each stays visible while the
# garbage collector acts on it. Only the first sets blockOwnerDeletion.
mk() {
  kubectl -n p08-05-gc create configmap "$1" >/dev/null || return
  local uid; uid=$(kubectl -n p08-05-gc get configmap "$1" -o jsonpath='{.metadata.uid}')
  for pair in blocker:true bystander:false; do
    kubectl -n p08-05-gc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1-${pair%%:*}
  labels: {lab: p08-05}
  finalizers: ["example.com/lab-hold"]
  ownerReferences:
  - {apiVersion: v1, kind: ConfigMap, name: $1, uid: $uid, blockOwnerDeletion: ${pair##*:}}
EOF
  done
}
# release PARENT: remove the finalizer from both children, so that they can go.
# A child that is already gone is skipped quietly.
release() {
  for c in blocker bystander; do
    kubectl -n p08-05-gc patch configmap "$1-$c" --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null
  done
}
show() {
  kubectl -n p08-05-gc get configmap -l lab=p08-05 --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,DELETING:.metadata.deletionTimestamp,OWNER:.metadata.ownerReferences[0].name,BLOCKS:.metadata.ownerReferences[0].blockOwnerDeletion,FINALIZERS:.metadata.finalizers'
}

# On any exit, clear what the lab made, quietly: finalizers first, so no
# namespace is left Terminating on the cluster.
cleanup() {
  kubectl delete apiservice v1alpha1.ghost.example.com --ignore-not-found >/dev/null 2>&1
  for n in gc stuck victim agg force; do
    for c in $(kubectl -n p08-05-$n get configmap -o name 2>/dev/null); do
      kubectl -n p08-05-$n patch "$c" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
    done
    kubectl delete namespace p08-05-$n --ignore-not-found --wait=false >/dev/null 2>&1
  done
}
trap cleanup EXIT

echo '## step 12a: the versions, five namespaces labelled restricted, and a parent with two children'
run <<'CMD'
kubectl version
CMD
run <<'CMD'
for n in gc stuck victim agg force; do
  kubectl create namespace p08-05-$n
  kubectl label namespace p08-05-$n pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
CMD
run <<'CMD'
declare -f mk release
CMD
run <<'CMD'
mk bg
show
CMD

echo '## step 12b: background deletion, the default: the owner goes at once, the children are deleted behind it'
run <<'CMD'
kubectl -n p08-05-gc delete configmap bg --wait=false
CMD
wait_until 30 has_ts -n p08-05-gc configmap bg-blocker
run <<'CMD'
show
CMD
check 'background: the owner is gone and both children are deleting' sh -c 'kubectl -n p08-05-gc get configmap bg >/dev/null 2>&1 && exit 1; kubectl -n p08-05-gc get configmap bg-blocker bg-bystander -o jsonpath="{.items[*].metadata.deletionTimestamp}" | wc -w | grep -qx 2'
run <<'CMD'
release bg
CMD
wait_until 30 none_left

echo '## step 12c: foreground deletion: the owner waits for the children that block it'
run <<'CMD'
mk fg
kubectl -n p08-05-gc delete configmap fg --cascade=foreground --wait=false -v=8 2>&1 | grep -A1 '"Request Body"' | tail -n 1 | sed 's/^[[:space:]]*//'
CMD
wait_until 30 has_ts -n p08-05-gc configmap fg-blocker
run <<'CMD'
kubectl -n p08-05-gc get configmap fg -o jsonpath='{.metadata.deletionTimestamp}{"\n"}{.metadata.finalizers}{"\n"}'
show
CMD
check 'foreground: the owner is still there with the foregroundDeletion finalizer' sh -c 'kubectl -n p08-05-gc get configmap fg -o jsonpath="{.metadata.finalizers}" | grep -q foregroundDeletion'
echo '# Release only the child that blocks. The owner goes; the bystander stays.'
run <<'CMD'
kubectl -n p08-05-gc patch configmap fg-blocker --type=merge -p '{"metadata":{"finalizers":null}}'
CMD
wait_until 30 gone -n p08-05-gc configmap fg
run <<'CMD'
show
CMD
check 'foreground: the owner is gone, the bystander is still deleting' sh -c 'kubectl -n p08-05-gc get configmap fg >/dev/null 2>&1 && exit 1; kubectl -n p08-05-gc get configmap fg-bystander -o jsonpath="{.metadata.deletionTimestamp}" | grep -q .'
run <<'CMD'
release fg
CMD
wait_until 30 none_left

echo '## step 12d: orphan deletion: the children stay and lose their owner reference'
run <<'CMD'
mk orph
kubectl -n p08-05-gc delete configmap orph --cascade=orphan --wait=true
show
CMD
check 'orphan: both children remain, not deleting, with no owner' sh -c '[ "$(kubectl -n p08-05-gc get configmap orph-blocker orph-bystander -o json | jq "[.items[] | select(.metadata.deletionTimestamp == null and .metadata.ownerReferences == null)] | length")" = 2 ]'
run <<'CMD'
release orph
CMD
wait_until 30 none_left

echo '## step 12e: a finalizer whose controller is gone holds the namespace (deliberate: the delete times out)'
run <<'CMD'
kubectl -n p08-05-stuck create configmap plain
kubectl -n p08-05-stuck create configmap held
kubectl -n p08-05-stuck patch configmap held --type=merge -p '{"metadata":{"finalizers":["example.com/lab-cleanup"]}}'
CMD
run <<'CMD'
kubectl delete namespace p08-05-stuck --timeout=15s
CMD
wait_until 60 cond_true p08-05-stuck NamespaceFinalizersRemaining
run <<'CMD'
kubectl get namespace p08-05-stuck -o json | jq -r '.status.phase, (.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message)")'
CMD
check 'stuck: the namespace is Terminating and names the finalizer' sh -c '[ "$(kubectl get namespace p08-05-stuck -o jsonpath="{.status.phase}")" = Terminating ] && kubectl get namespace p08-05-stuck -o jsonpath="{.status.conditions[*].message}" | grep -q example.com/lab-cleanup'

echo '## step 12f: list what remains, then read the finalizer on it'
run <<'CMD'
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n p08-05-stuck
CMD
run <<'CMD'
kubectl -n p08-05-stuck get configmap held -o jsonpath='{.metadata.finalizers}{"\n"}'
CMD

echo '## step 12g: no controller will remove it, so remove it from that one object'
t12g=$SECONDS
run <<'CMD'
kubectl -n p08-05-stuck patch configmap held --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl wait --for=delete namespace/p08-05-stuck --timeout=120s
CMD
echo "# the namespace was gone $((SECONDS-t12g)) seconds after the patch"
check 'stuck: the namespace is gone' gone namespace p08-05-stuck

echo '## step 12h: an APIService that points at a Service which is not there'
run <<'CMD'
kubectl apply -f - <<EOF
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata:
  name: v1alpha1.ghost.example.com
spec:
  group: ghost.example.com
  version: v1alpha1
  groupPriorityMinimum: 1000
  versionPriority: 15
  insecureSkipTLSVerify: true # lab only: a real one carries caBundle
  service: {namespace: p08-05-agg, name: ghost-api, port: 443}
EOF
CMD
wait_until 60 sh -c '[ -n "$(kubectl get apiservice v1alpha1.ghost.example.com -o jsonpath="{.status.conditions[0].reason}")" ]'
run <<'CMD'
kubectl get apiservice v1alpha1.ghost.example.com
kubectl get apiservice v1alpha1.ghost.example.com -o json | jq -r '.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message)"'
kubectl get --raw /apis/ghost.example.com/v1alpha1
kubectl api-resources --api-group=ghost.example.com
CMD

echo '## step 12i: the Service exists and has an address, but nothing answers: FailedDiscoveryCheck'
run <<'CMD'
kubectl -n p08-05-agg apply -f - <<EOF
apiVersion: v1
kind: Service
metadata: {name: ghost-api}
spec:
  ports: [{port: 443, targetPort: 443}]
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: ghost-api-manual
  labels: {kubernetes.io/service-name: ghost-api}
addressType: FQDN
ports: [{port: 443}]
endpoints:
- addresses: ["ghost.invalid"] # .invalid never resolves, and kube-proxy routes no FQDN endpoint
  conditions: {ready: true}
EOF
CMD
wait_until 90 sh -c '[ "$(kubectl get apiservice v1alpha1.ghost.example.com -o jsonpath="{.status.conditions[0].reason}")" = FailedDiscoveryCheck ]'
run <<'CMD'
kubectl get apiservice v1alpha1.ghost.example.com -o json | jq -r '.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message | gsub("[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+"; "<ip>"))"' | cut -c1-230
CMD
check 'agg: the reason is FailedDiscoveryCheck' sh -c '[ "$(kubectl get apiservice v1alpha1.ghost.example.com -o jsonpath="{.status.conditions[0].reason}")" = FailedDiscoveryCheck ]'

echo '## step 12j: a namespace holding one ConfigMap does not finish deleting (deliberate)'
run <<'CMD'
kubectl -n p08-05-victim create configmap plain
kubectl delete namespace p08-05-victim --wait=false
CMD
wait_until 90 cond_true p08-05-victim NamespaceDeletionDiscoveryFailure
run <<'CMD'
kubectl get namespace p08-05-victim -o json | jq -r '.status.phase, (.status.conditions[] | select(.status == "True") | "\(.type) \(.reason): \(.message)")' | cut -c1-230
CMD
run <<'CMD'
kubectl api-resources --verbs=list --namespaced -o name 2>/dev/null | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n p08-05-victim
CMD
gc_logged() { kubectl -n kube-system logs -l component=kube-controller-manager --tail=-1 | grep -q 'failed to discover some groups'; }
wait_until 90 gc_logged
run <<'CMD'
kubectl -n kube-system logs -l component=kube-controller-manager --tail=-1 | grep -m1 'failed to discover some groups' | sed -E 's/^[IWE][0-9]{4} [0-9:.]+ +[0-9]+ //'
CMD
echo '# The collector still works while the APIService is unavailable: delete an owner in the background and wait for its child.'
run <<'CMD'
kubectl -n p08-05-gc create configmap gcprobe
uid=$(kubectl -n p08-05-gc get configmap gcprobe -o jsonpath='{.metadata.uid}')
kubectl -n p08-05-gc apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: gcprobe-child
  ownerReferences:
  - {apiVersion: v1, kind: ConfigMap, name: gcprobe, uid: $uid}
EOF
kubectl -n p08-05-gc delete configmap gcprobe
kubectl -n p08-05-gc wait --for=delete configmap/gcprobe-child --timeout=60s
kubectl -n p08-05-gc get configmap gcprobe-child
kubectl get apiservice v1alpha1.ghost.example.com
CMD
check 'victim: the namespace is held by a discovery failure' cond_true p08-05-victim NamespaceDeletionDiscoveryFailure
check 'gc: the child was deleted while the APIService was unavailable' gone -n p08-05-gc configmap gcprobe-child

echo '## step 12k: fix the cause, not the namespace: remove the registration'
t12k=$SECONDS
run <<'CMD'
kubectl delete apiservice v1alpha1.ghost.example.com
kubectl wait --for=delete namespace/p08-05-victim --timeout=180s
CMD
echo "# the namespace was gone $((SECONDS-t12k)) seconds after the APIService was deleted"
check 'victim: the namespace is gone after the APIService is' gone namespace p08-05-victim

echo '## step 12l: the last resort: the finalize subresource, and what it leaves behind'
run <<'CMD'
kubectl -n p08-05-force create configmap held
kubectl -n p08-05-force patch configmap held --type=merge -p '{"metadata":{"finalizers":["example.com/lab-cleanup"]}}'
kubectl delete namespace p08-05-force --wait=false
CMD
wait_until 60 cond_true p08-05-force NamespaceFinalizersRemaining
run <<'CMD'
kubectl get namespace p08-05-force -o json | jq '.spec.finalizers = []' | kubectl replace --raw /api/v1/namespaces/p08-05-force/finalize -f - | jq -r '.status.phase'
CMD
wait_until 30 gone namespace p08-05-force
run <<'CMD'
kubectl get namespace p08-05-force
kubectl create namespace p08-05-force
kubectl label namespace p08-05-force pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n p08-05-force get configmap held -o jsonpath='{.metadata.name}{" "}{.metadata.finalizers}{"\n"}'
CMD
check 'force: the ConfigMap came back with its finalizer in the recreated namespace' sh -c 'kubectl -n p08-05-force get configmap held -o jsonpath="{.metadata.finalizers}" | grep -q lab-cleanup'
run <<'CMD'
kubectl -n p08-05-force patch configmap held --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl delete namespace p08-05-force --wait=true --timeout=180s
CMD
check 'force: the namespace is gone' gone namespace p08-05-force

echo '## step 12m: the footprint'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} cpu {{.CPUPerc}}' "${ctx#kind-}-control-plane"
CMD
run <<'CMD'
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD

echo '## step 12n: delete the last two namespaces and look for anything left'
run <<'CMD'
kubectl delete namespace p08-05-gc p08-05-agg --wait=true --timeout=180s
kubectl get namespace -o name | grep p08-05- ; kubectl get apiservice -o name | grep ghost
echo "leftovers: $(( $(kubectl get namespace -o name | grep -c p08-05-) + $(kubectl get apiservice -o name | grep -c ghost) ))"
CMD
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
[ "$FAILS" = 0 ] || { echo "$FAILS check(s) failed" >&2; exit 1; }
