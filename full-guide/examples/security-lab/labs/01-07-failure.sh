#!/usr/bin/env bash
# Lab 01.07, failure steps 4a to 4k: what a Job's failure rules do, read from
# the Job's status. Tier A (a kind cluster).
#
# Run this ONLY against a kind cluster you own. The script refuses any kubectl
# context that is not a kind cluster. It creates the namespace p01-07-failure
# (Pod Security restricted) and a few small busybox Jobs, one rule at a time:
# an exit code that fails the Job at once, an eviction that does not use up
# the retry budget, per-index retries with maxFailedIndexes, a success
# policy, and Pod replacement only after termination. It drains the node for
# a few seconds with --pod-selector, so only the lab's Pods are evicted, and
# uncordons it again. Everything it made is deleted at the end. Nothing
# reaches a cloud account.
#
# Run it from the guide's full-guide/ directory. Its output is appended to the
# chapter's transcript as steps 4a to 4k. The images are busybox, pinned by
# digest. It needs kubectl, jq and a kind cluster on a local Docker engine
# (the footprint step reads docker stats).
set +e

NS=p01-07-failure
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # busybox:1.36
export NS

# Read a command from stdin, print it exactly as written, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }
command -v docker >/dev/null 2>&1 || { echo "docker is not installed" >&2; exit 2; }
# The drain takes the first node, so on a cluster with workers it would drain
# the control plane and evict nothing.
[ "$(kubectl get nodes --no-headers | wc -l)" -eq 1 ] || { echo "refusing to run: the lab needs a one-node kind cluster" >&2; exit 2; }
kubectl get namespace "$NS" >/dev/null 2>&1 && { echo "refusing to run: namespace $NS exists; delete the old lab first" >&2; exit 2; }

work=$(mktemp -d) || exit 1
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
export NODE work
cleanup() { kubectl uncordon "$NODE" >/dev/null 2>&1; kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT

# The Pod template every Job here shares: the baseline from 01.01. @CMD@,
# @GRACE@ and @LAB@ are filled in by mkjob.
cat > "$work/template.yaml" <<YAML
  template:
    metadata:
      labels: {lab: "@LAB@"}
    spec:
      restartPolicy: Never             # a podFailurePolicy needs Never
      serviceAccountName: batch-sa
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: @GRACE@
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: main
          image: $BUSYBOX
          command: ["/bin/sh", "-c", "@CMD@"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML

# mkjob NAME 'COMMAND' [GRACE] [LAB]: a Job with the spec lines from stdin
# and the shared Pod template. COMMAND must hold no double quote and no ampersand.
mkjob() {
  local t; t=$(cat "$work/template.yaml")
  t=${t//@CMD@/$2}; t=${t//@GRACE@/${3:-2}}; t=${t//@LAB@/${4:-$1}}
  printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: %s\nspec:\n  ttlSecondsAfterFinished: 600\n' "$1"
  cat; printf '%s\n' "$t"
}
# st JOB: the part of the Job's status that explains how it ended.
st() {
  kubectl get job "$1" -n "$NS" -o json | jq -c --arg j "$1" '{job: $j} + (.status |
    {active, succeeded, failed, terminating, completedIndexes, failedIndexes,
     conditions: [.conditions[]? | .type + "/" + .reason]} | with_entries(select(.value != null)))'
}

echo '## step 4a: a namespace, a ServiceAccount, and the Pod template every Job here shares'
run <<'CMD'
kubectl create namespace "$NS"
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create serviceaccount batch-sa -n "$NS"
kubectl patch serviceaccount batch-sa -n "$NS" -p '{"automountServiceAccountToken":false}'
CMD
run <<'CMD'
sed 's/@GRACE@/2/' "$work/template.yaml"
CMD
run <<'CMD'
declare -f st
CMD

echo '## step 4b: deliberate failure, exit 42 with no policy uses up the retry budget'
run <<'CMD'
mkjob exit42-count 'echo bug found; exit 42' <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 1
SPEC
kubectl wait --for=condition=Failed job/exit42-count -n "$NS" --timeout=150s
st exit42-count
CMD

echo '## step 4c: an exit code that fails the Job at once'
run <<'CMD'
mkjob exit42-failjob 'echo bug found; exit 42' <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 6
  podFailurePolicy:
    rules:
      - action: FailJob
        onExitCodes: {containerName: main, operator: In, values: [42]}
SPEC
kubectl wait --for=condition=Failed job/exit42-failjob -n "$NS" --timeout=150s
st exit42-failjob
kubectl get job exit42-failjob -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="FailureTarget")].message}{"\n"}'
CMD

echo '## step 4d: a drain does not use up the retry budget under an Ignore rule'
run <<'CMD'
mkjob drain-ignore 'sleep 25' 20 drain <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 0
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
mkjob drain-count 'sleep 25' 20 drain <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 0
SPEC
kubectl wait --for=condition=Ready pod -l lab=drain -n "$NS" --timeout=90s
CMD
run <<'CMD'
kubectl drain "$NODE" --pod-selector=lab=drain --delete-emptydir-data --timeout=120s >"$work/drain.txt" 2>&1 &
sleep 4
kubectl get pods -n "$NS" -l lab=drain -o json | jq -r '.items[] | .metadata.labels["job-name"] + " " + .status.phase + " deleting=" + (.metadata.deletionTimestamp != null | tostring) + " " + ([.status.conditions[] | select(.type == "DisruptionTarget") | .type + "/" + .reason + "/" + .status] | join(","))'
wait
cat "$work/drain.txt"
CMD
run <<'CMD'
kubectl uncordon "$NODE"
kubectl wait --for=condition=Complete job/drain-ignore -n "$NS" --timeout=150s
kubectl wait --for=condition=Failed job/drain-count -n "$NS" --timeout=60s
st drain-ignore
st drain-count
CMD

echo '## step 4e: a retry budget per index, and FailIndex'
run <<'CMD'
mkjob per-index 'case $JOB_COMPLETION_INDEX in 1) exit 1;; 3) exit 42;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 6
  parallelism: 6
  completionMode: Indexed
  backoffLimitPerIndex: 1          # one retry for each index
  maxFailedIndexes: 3
  podFailurePolicy:
    rules:
      - action: FailIndex          # no retry for this index
        onExitCodes: {containerName: main, operator: In, values: [42]}
SPEC
kubectl wait --for=condition=Failed job/per-index -n "$NS" --timeout=150s
st per-index
kubectl get job per-index -n "$NS" -o jsonpath='backoffLimit={.spec.backoffLimit}{"\n"}'
CMD

echo '## step 4f: maxFailedIndexes stops the Job while other indexes still run'
run <<'CMD'
mkjob max-failed 'case $JOB_COMPLETION_INDEX in 0|1) exit 1;; *) sleep 300;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 6
  parallelism: 6
  completionMode: Indexed
  backoffLimitPerIndex: 0
  maxFailedIndexes: 1
SPEC
kubectl wait --for=condition=Failed job/max-failed -n "$NS" --timeout=150s
st max-failed
kubectl get pods -n "$NS" -l lab=max-failed --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
CMD

echo '## step 4g: a success policy ends the Job before every index has finished'
run <<'CMD'
mkjob early-success 'case $JOB_COMPLETION_INDEX in 0|1) exit 0;; *) sleep 300;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 5
  parallelism: 5
  completionMode: Indexed
  successPolicy:
    rules:
      - succeededCount: 2
SPEC
kubectl wait --for=condition=Complete job/early-success -n "$NS" --timeout=150s
st early-success
kubectl get job early-success -n "$NS" -o json | jq -c '.status.conditions[] | {type, reason, message}'
kubectl get pods -n "$NS" -l lab=early-success --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
CMD

echo '## step 4h: podReplacementPolicy Failed waits for the old Pod to finish terminating'
run <<'CMD'
mkjob repl-default 'sleep 300' 20 <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 10
SPEC
mkjob repl-failed 'sleep 300' 20 <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 10
  podReplacementPolicy: Failed
SPEC
kubectl wait --for=condition=Ready pod -l 'lab in (repl-default,repl-failed)' -n "$NS" --timeout=90s
kubectl delete pod -n "$NS" -l 'lab in (repl-default,repl-failed)' --wait=false
for t in 7 14 21 28 35; do
  sleep 7
  echo "about $t s after the delete: Pods that exist (any phase): default=$(kubectl get pods -n "$NS" -l lab=repl-default --no-headers | wc -l) Failed-policy=$(kubectl get pods -n "$NS" -l lab=repl-failed --no-headers | wc -l)"
  st repl-default
  st repl-failed
done
kubectl delete job repl-default repl-failed -n "$NS" --wait=false
CMD

echo '## step 4i: deliberate refusals, the API rejects three combinations'
run <<'CMD'
mkjob bad-restart 'exit 0' <<'SPEC' | sed 's/restartPolicy: Never/restartPolicy: OnFailure/' | kubectl apply --dry-run=server -n "$NS" -f -
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
mkjob bad-success 'exit 0' <<'SPEC' | kubectl apply --dry-run=server -n "$NS" -f -
  completions: 3
  successPolicy:
    rules:
      - succeededCount: 1
SPEC
mkjob bad-replacement 'exit 0' <<'SPEC' | kubectl apply --dry-run=server -n "$NS" -f -
  podReplacementPolicy: TerminatingOrFailed
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
CMD

echo '## step 4j: the footprint of this lab'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${ctx#kind-}-control-plane"
cat /proc/pressure/memory
CMD

echo '## step 4k: tear down what the lab created'
run <<'CMD'
kubectl delete namespace "$NS" --wait=true --timeout=120s
kubectl get nodes
CMD
echo '## done'
