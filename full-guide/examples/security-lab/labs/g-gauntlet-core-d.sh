#!/usr/bin/env bash
# Appendix G gauntlet, recording pack core-d: traffic during change. Scenarios
# 22 (a node drain that never finishes), 23 (errors during a rolling restart)
# and 24 (uneven load across gRPC backends) of the core pack. Tier A (kind).
#
# What it shows. It sets up the core pack with scenarios 22, 23 and 24 and runs
# the whole loop on each: inject, the symptom, a check that must say "not
# fixed", the fix as a reader types it, a check that must say "fixed", and a
# reset that must end in "known-good: ok". The fixes in this file are the
# answers the appendix prints; g-gauntlet.sh, lib.sh, base.sh and the scenario
# file g-gauntlet/core-d.sh contain no fix.
#   22  the PodDisruptionBudget web in g-s22 has minAvailable 3 for three
#       replicas, so a drain of the worker is refused until the floor is lowered
#       (06.05 step 3) and the worker is uncordoned.
#   23  the Deployment web in g-s23 has no readiness probe, no preStop and a 2 s
#       grace period, so a rolling restart under load through Traefik answers
#       some requests with 502 (06.05 step 7). The fix adds the probe, a 30 s
#       grace period and a preStop sleep of 5 s.
#   24  a client with one long-lived gRPC channel to a ClusterIP Service lands on
#       one Pod. The fix makes the server end its connections: MAX_AGE_MS=5000
#       (02.08 step 8).
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Namespaces g-base,
# g-s22, g-s23, g-s23-edge and g-s24, restricted. Traefik (chart 42.2.0) in
# g-s23-edge, a fortio load Pod and the apps of 23 and 24. The cluster is
# deleted at the end and again on exit. A kind node is a container on the
# machine that runs kind. Nothing here reaches a cloud account.
#
# Deviations from the baseline are stated in g-gauntlet/core-d.sh: Traefik
# mounts its ServiceAccount token (06.05 makes the same choice), g-s23-edge has
# no NetworkPolicy, and g-s24 allows TCP 443 egress so that each Pod can install
# grpcio from hashed wheels at start (02.08 step 3). The faults themselves are
# not baseline settings.
#
# The cluster. etcd runs with unsafe-no-fsync and a 32 MiB quota: the lab
# cluster is disposable and a runner's disk is slow, so the fsync is skipped.
# Never set it on a cluster whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a
# pinned release and checked against the SHA-256 their projects publish before
# they are used; the Traefik chart is checked against the digest in the chart
# repository's index. A mismatch stops this script. Third-party images are
# pinned by digest. Docker, curl and python3 are taken from the machine. No
# command here prints a public address, so nothing is filtered.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine. The steps
# that fail on purpose are labelled "expected" or "deliberate": a check before
# each fix must say "not fixed", the drain of scenario 22 times out, and the
# first patch of scenario 23 is refused by the API server.
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
trap 'bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

fix_22() {
  g_each <<'CMD'
kubectl get pdb web -n g-s22
kubectl get pods -n g-s22 -o wide
kubectl describe pdb web -n g-s22 | sed -n '1,14p'
CMD
  echo '(the drain cordoned the worker and left it cordoned; the budget allows no eviction)'
  g_run <<'CMD'
kubectl patch pdb web -n g-s22 --type merge -p '{"spec":{"minAvailable":2}}'
CMD
  g_each <<'CMD'
kubectl uncordon pg-gauntlet-worker
kubectl get pdb web -n g-s22
kubectl get nodes
CMD
}

fix_23() {
  g_each <<'CMD'
kubectl get deploy web -n g-s23 -o jsonpath='grace={.spec.template.spec.terminationGracePeriodSeconds} readiness={.spec.template.spec.containers[0].readinessProbe} preStop={.spec.template.spec.containers[0].lifecycle}{"\n"}'
CMD
  echo '(deliberate) first the sleep alone: the API server refuses a sleep that is not shorter than the 2 s grace period'
  g_run <<'CMD'
kubectl patch deploy web -n g-s23 -p '{"spec":{"template":{"spec":{"containers":[{"name":"app","lifecycle":{"preStop":{"sleep":{"seconds":5}}}}]}}}}'
CMD
  echo 'now the grace period, the readiness probe and the sleep together, with maxUnavailable 0:'
  g_each <<'CMD'
kubectl patch deploy web -n g-s23 -p '{"spec":{"strategy":{"rollingUpdate":{"maxUnavailable":0}},"template":{"spec":{"terminationGracePeriodSeconds":30,"containers":[{"name":"app","readinessProbe":{"httpGet":{"path":"/healthz","port":8080},"periodSeconds":1},"lifecycle":{"preStop":{"sleep":{"seconds":5}}}}]}}}}'
kubectl rollout status deploy/web -n g-s23 --timeout=180s | tail -n 1
CMD
}

fix_24() {
  g_each <<'CMD'
kubectl get svc grpc -n g-s24
kubectl get deploy grpc -n g-s24 -o jsonpath='{.spec.template.spec.containers[0].env}{"\n"}'
CMD
  g_each <<'CMD'
kubectl set env deploy/grpc -n g-s24 MAX_AGE_MS=5000
kubectl rollout status deploy/grpc -n g-s24 --timeout=240s | tail -n 1
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and symptom"
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$(printf %02d "$n")"
  echo "## scenario $n: check"
  h check "$n" || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n fixed"
  echo "## scenario $n: reset"
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: set up the core pack with scenarios 22, 23 and 24 (kind and kubectl are downloaded and checked here; Traefik is installed from its chart)'
g_timer_start
printf '$ g-gauntlet.sh setup core 22 23 24\n'
bash "$H" setup core 22 23 24
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools in use, the cluster and the prepared scenarios'
g_each <<'CMD'
kind version
kubectl version --client | head -1
kubectl config get-contexts -o name
kubectl get nodes
kubectl get pods -n g-s23-edge
CMD
h list

scenario 22
scenario 23
scenario 24

echo '## the footprint, then cleanup'
g_footprint
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
printf '$ g-gauntlet.sh teardown\n'
bash "$H" teardown
echo
leftover=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')
g_check 'no pg-gauntlet container is left' test "$leftover" = 0
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
