#!/usr/bin/env bash
# Appendix G gauntlet, recording pack data: scenario 32 (WAL archiving fails).
# Tier A (kind).
#
# What it shows. It sets up the data pack with scenario 32 and runs the loop on
# it: inject, the symptom, a check that must say "not fixed", the fix as a reader
# types it, a check that must say "fixed", and a reset that must end in
# "known-good: ok". The fix is the one 08.07 step 16b teaches: the object store
# is a container beside the cluster, it was taken off the kind network, and it
# goes back at the address it had.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists. In the
# cluster: the namespaces g-base, g-s32, cert-manager and cnpg-system (all
# restricted), cert-manager v1.21.3, CloudNativePG 1.31.0, the Barman Cloud
# plugin v0.16.0, and a one-instance PostgreSQL 16 Cluster that archives WAL to
# an object store. Outside the cluster: one container, pg-gauntlet-garage
# (Garage v2.6.0), on the kind network. The fault and the fix are docker network
# commands on that container. The cluster and the container are deleted at the
# end and again on exit. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# a runner's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need.
#
# Tools. kind v0.33.0 and kubectl v1.37.2 are downloaded at a pinned release and
# checked against the SHA-256 their projects publish before they are used. The
# three install manifests are checked against pinned SHA-256 values (and against
# the digest GitHub records for each release asset when its API answers). A
# mismatch stops this script before the file is used. Third-party images are
# pinned by digest (the cert-manager manifest also names an ACME solver image in
# an argument; no Pod here runs it, and step 3 lists every image that does).
# Docker, curl and python3 are taken from the machine. No command here prints a public address, so nothing is filtered; the address of
# the object store is a private one on the kind network and is never printed.
#
# It runs docker commands against its own containers, so it refuses a remote
# Docker engine. The steps that fail on purpose are labelled "expected".
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
trap 'bash "$H" teardown >/dev/null 2>&1; docker rm -f pg-gauntlet-garage >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

fix_32() {
  g_each <<'CMD'
kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason} {.message}{"\n"}{end}'
kubectl -n g-s32 get objectstore store -o jsonpath='{.spec.configuration.endpointURL}{"\n"}'
kubectl -n g-s32 logs db-1 -c plugin-barman-cloud | grep -o 'Could not connect to the endpoint URL' | sort | uniq -c
docker ps --filter name=pg-gauntlet-garage --format '{{.Names}}: {{.Status}}'
docker network inspect kind -f '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}'
CMD
  g_run <<'CMD'
GIP=$(kubectl -n g-s32 get networkpolicy allow-object-store -o jsonpath='{.spec.egress[0].to[0].ipBlock.cidr}' | cut -d/ -f1)
CMD
  g_run <<'CMD'
docker network connect --ip "$GIP" kind pg-gauntlet-garage && echo "the object store is back"
CMD
  g_each <<'CMD'
kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT pg_switch_wal() IS NOT NULL AS switched"
sleep 20
kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT last_archived_time > last_failed_time AS archiving_again FROM pg_stat_archiver"
kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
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

echo '## step 2: set up the data pack with scenario 32 (kind and kubectl are downloaded and checked here; the add-ons take several minutes)'
g_timer_start
printf '$ g-gauntlet.sh setup data 32\n'
bash "$H" setup data 32
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: what the set-up of scenario 32 did, and the tools in use'
g_each <<'CMD'
cat "$G_HOME/work/prep-32.log"
kind version
kubectl version --client | head -1
kubectl config get-contexts -o name
kubectl get nodes
kubectl -n g-s32 get cluster,objectstore,pods
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{range .spec.initContainers[*]}{.image}{" "}{end}{range .spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' | awk '$1=="cert-manager"||$1=="cnpg-system"||$1=="g-s32"{for(i=2;i<=NF;i++) print $i}' | sort -u | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{range .spec.initContainers[*]}{.image}{" "}{end}{range .spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' | awk '$1=="cert-manager"||$1=="cnpg-system"||$1=="g-s32"{for(i=2;i<=NF;i++) print $i}' | grep -vc '@sha256:'
CMD
h list

scenario 32

echo '## scenario 32 again: a wrong fix on purpose (the store is reconnected without its address), then a reset'
h inject 32 || FAILS=$((FAILS+1))
g_run <<'CMD'
docker network connect kind pg-gauntlet-garage && echo "reconnected, deliberately without --ip"
CMD
h check 32; [ $? -eq 1 ] || { echo "FAILED: a check passed with the store at another address"; FAILS=$((FAILS+1)); }
h reset || FAILS=$((FAILS+1))

echo '## scenario 32 again: give up. Reset without a fix'
h inject 32 || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))

echo '## a blind round: the harness shows only the symptom'
g_timer_start
G_SEED=3 h blind || FAILS=$((FAILS+1))
BLIND_N=$(g_state_get injected)
g_timer_lap "blind fault and symptom"
echo "(the recording script reads the number from the harness's state directory. The harness does not print it, but the namespace in the symptom, g-sNN, carries it: blind play is on your honour)"
echo '## blind: an inject and a check with a number are refused, so they cannot say which scenario it is'
h inject "$BLIND_N"; [ $? -eq 2 ] || { echo "FAILED: inject was not refused while a blind scenario was injected"; FAILS=$((FAILS+1)); }
h check "$BLIND_N"; [ $? -eq 2 ] || { echo "FAILED: check with a number was not refused while a blind scenario was injected"; FAILS=$((FAILS+1)); }
echo "## blind: check before the fix (expected: not fixed, and no description of a condition)"
h check; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
echo "## blind: the fix"
"fix_$(printf %02d "$BLIND_N")"
echo "## blind: check"
h check || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))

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
g_check 'the object store container is gone' test -z "$(docker ps -a --filter name=pg-gauntlet-garage --format '{{.Names}}')"
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
