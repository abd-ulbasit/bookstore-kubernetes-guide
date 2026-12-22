#!/usr/bin/env bash
# Appendix G gauntlet, the smoke recording: the harness framework with two
# scenarios of the core pack. Tier A (kind).
#
# What it shows. It sets up the core pack with scenarios 2 (the scheduler's
# manifest moved out: Pods stay Pending with no events) and 13 (a Service
# selector that matches no Pod), and runs the whole loop on each: inject, the
# symptom, a check that must say "not fixed", the fix as a reader types it, a
# check that must say "fixed", and a reset that must end in "known-good: ok".
# It then injects scenario 2 and resets without fixing it, and plays one blind
# round: it reads the injected number from the harness's state directory (the
# harness itself does not print it, though the namespace in the symptom carries
# it), applies that scenario's fix, and checks.
# It also shows the refusals (a second inject, an unknown number, a scenario of
# another pack) and the full cleanup. The fixes in this file are the answers an
# appendix would print; g-gauntlet.sh, lib.sh, base.sh and the scenario file
# contain no fix. Scenarios 2 and 13 are defined in g-gauntlet/smoke.sh, which
# g-gauntlet.sh loads because this script sets G_SMOKE=1.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Namespaces g-base,
# g-s02 and g-s13, restricted, each with a ServiceAccount that mounts no token
# and a default-deny NetworkPolicy with allows for DNS and the namespace. The
# cluster is deleted at the end and again on exit. A kind node is a container
# on the machine that runs kind, so the node-side fault is a docker exec into
# that container. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync and a 32 MiB quota: the lab
# cluster is disposable and a runner's disk is slow, so the fsync is skipped.
# Never set it on a cluster whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a
# pinned release and checked against the SHA-256 their projects publish before
# they are used; a mismatch stops this script. Third-party images are pinned by
# digest. Docker, curl and python3 are taken from the machine. No command here
# prints a public address, so nothing is filtered.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine. The steps
# that fail on purpose are labelled "expected".
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
export G_SMOKE=1
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
trap 'bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }
# expect RC ARGS...: run a harness command that must exit with RC.
expect() { local want=$1; shift; h "$@"; [ $? -eq "$want" ] || { echo "FAILED: expected exit $want from: $*"; FAILS=$((FAILS+1)); }; }

fix_02() {
  g_each <<'CMD'
kubectl -n kube-system get pods -l component=kube-scheduler
docker exec pg-gauntlet-control-plane ls /etc/kubernetes/manifests /root
CMD
  g_run <<'CMD'
docker exec pg-gauntlet-control-plane mv /root/kube-scheduler.yaml /etc/kubernetes/manifests/kube-scheduler.yaml
CMD
}
fix_13() {
  g_each <<'CMD'
kubectl get svc web -n g-s13 -o jsonpath='{.spec.selector}{"\n"}'
kubectl get pods -n g-s13 --show-labels
CMD
  g_run <<'CMD'
kubectl patch svc web -n g-s13 -p '{"spec":{"selector":{"app":"web"}}}'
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

echo '## step 2: set up the core pack with scenarios 2 and 13 (kind and kubectl are downloaded and checked here)'
g_timer_start
printf '$ g-gauntlet.sh setup core 2 13\n'
bash "$H" setup core 2 13
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools that are in use, and the helper Helm (downloaded and checked on first use)'
g_each <<'CMD'
kind version
kubectl version --client | head -1
g_helm version --short
CMD
[ -x "$G_HOME/bin/helm" ] || { echo "helm did not pass its checksum: stopping"; exit 2; }
g_each <<'CMD'
kubectl config get-contexts -o name
kubectl get nodes
CMD
h list
h list all

scenario 13
scenario 2

echo '## scenario 2 again: give up. Reset without a fix'
h inject 2 || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))

echo '## refusals (expected: exit 2 each)'
h inject 2 || FAILS=$((FAILS+1))
expect 2 inject 2
h reset || FAILS=$((FAILS+1))
expect 2 inject 99
expect 2 inject 3
expect 2 setup gpu
expect 2 setup core

# blind_round SEED: the harness injects one scenario without naming it; the
# script reads the number from the state directory and applies that fix.
blind_round() {
  local n
  echo "## a blind round, seed $1: the harness shows only the symptom"
  g_timer_start
  G_SEED=$1 h blind || FAILS=$((FAILS+1))
  n=$(g_state_get injected); BLIND_N=$n
  g_timer_lap "blind fault and symptom"
  echo "(the recording script reads the number from the harness's state directory. The harness does not print it, but the namespace in the symptom, g-sNN, carries it: blind play is on your honour)"
  echo '## blind: an inject and a check with a number are refused, so they cannot say which scenario it is'
  h inject "$BLIND_N"; [ $? -eq 2 ] || { echo "FAILED: inject was not refused while a blind scenario was injected"; FAILS=$((FAILS+1)); }
  h check "$BLIND_N"; [ $? -eq 2 ] || { echo "FAILED: check with a number was not refused while a blind scenario was injected"; FAILS=$((FAILS+1)); }
  echo "## blind: check before the fix (expected: not fixed, and no description of a condition)"
  h check; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## blind: the fix"
  "fix_$(printf %02d "$n")"
  echo "## blind: check"
  h check || FAILS=$((FAILS+1))
  g_timer_lap "blind fixed"
  h reset || FAILS=$((FAILS+1))
}
# Seeds are tried in order until a round has met each of the two scenarios
# (at most eight rounds), so the node-side fault and the in-cluster fault are
# both played blind.
seen=""
for seed in 3 4 5 6 7 8 9 10; do
  blind_round "$seed"
  seen="$seen $BLIND_N"
  case "$seen" in *" 02"*) case "$seen" in *" 13"*) break ;; esac ;; esac
done

echo '## reset with nothing injected'
h reset || FAILS=$((FAILS+1))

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
