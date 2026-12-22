#!/usr/bin/env bash
# Appendix G gauntlet, recording pack delivery-b: scenarios 37 and 38 of the
# delivery pack. Tier A (kind).
#
# What it shows. It sets up the delivery pack with scenarios 37 (an Argo CD
# Application that does not sync) and 38 (a cert-manager Certificate that never
# becomes Ready), and runs the whole loop on each: inject, the symptom, a check
# that must say "not fixed", the fix as a reader types it, a check that must
# say "fixed", and a reset that must end in "known-good: ok". The fixes in this
# file are the answers the appendix prints; g-gauntlet.sh, lib.sh, base.sh and
# the scenario file g-gauntlet/delivery-b.sh contain no fix.
#
# Scenario 37 rests on 07.04 (the AppProject fence, and the recorded refusal of
# an Application whose destination is outside its project). The chapter records
# the diagnosis, not a repair, so the fix here follows from its fence text: the
# destination goes back to the one namespace the project allows, and the
# project is not widened. Scenario 38 rests on 11.12 step 7 and 7b (the object
# chain, then the issuerRef patch).
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Argo CD 3.5.6 (chart
# 10.11.6) in g-s37-argocd with a git daemon Pod in g-s37-git that serves one
# repository read-only, and cert-manager v1.21.3 in g-s38-certmanager, each from
# its pinned chart; namespaces g-base, g-s37-apps, g-s38, restricted, each with a
# ServiceAccount that mounts no token. The two install namespaces carry no
# default-deny policy because the controllers call the API server (the reason is
# an annotation on each, and the scenario file's header names the chapters that
# make the same choice). Both Helm charts are pulled with Helm and compared with
# a pinned OCI digest before they are installed; a mismatch stops the prep and
# so the setup. The cluster is deleted at the end and again on exit. Nothing
# here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# a runner's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.1 are downloaded at a
# pinned release and checked against the SHA-256 their projects publish before
# they are used; a mismatch stops this script. Third-party images are pinned by
# digest. Docker, curl, git and tar are taken from the machine. No command here
# prints a public address, so nothing is filtered.
#
# It runs docker exec on nodes only through the harness, so it refuses a remote
# Docker engine. The steps that fail on purpose are labelled "expected".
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

fix_37() {
  g_each <<'CMD'
kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.status.conditions}{"\n"}'
kubectl -n g-s37-argocd get appproject g-s37 -o jsonpath='{.spec.destinations}{"\n"}'
kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.spec.destination}{"\n"}'
CMD
  g_say "The Application asks for a namespace the project does not allow. Widening the project would undo the tenant fence, so the Application's destination goes back to the allowed namespace."
  g_run <<'CMD'
kubectl -n g-s37-argocd patch application g-s37-web --type merge -p '{"spec":{"destination":{"namespace":"g-s37-apps"}}}'
CMD
  g_say "Argo CD polls on a three minute cycle by default, so it can take a while to notice the change. To not wait, ask it to look now."
  g_run <<'CMD'
kubectl -n g-s37-argocd annotate application g-s37-web argocd.argoproj.io/refresh=normal --overwrite
CMD
}

fix_38() {
  g_each <<'CMD'
kubectl describe certificate g-s38-tls -n g-s38 | sed -n '/^Spec:/,/^Status:/p'
kubectl get certificaterequest -n g-s38 -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}'
kubectl get clusterissuer
CMD
  g_run <<'CMD'
kubectl patch certificate g-s38-tls -n g-s38 --type=merge -p '{"spec":{"issuerRef":{"name":"g-s38-ca"}}}'
CMD
  g_run <<'CMD'
kubectl wait --for=condition=Ready certificate/g-s38-tls -n g-s38 --timeout=90s
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 3000 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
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

echo '## step 2: set up the delivery pack with scenarios 37 and 38 (kind, kubectl and Helm are downloaded and checked here; both charts are pulled and compared with their pinned digests)'
g_timer_start
printf '$ g-gauntlet.sh setup delivery 37 38\n'
bash "$H" setup delivery 37 38
rc=$?
echo "(exit $rc)"; echo
# A failed checksum, a failed digest check or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl && [ -x "$G_HOME/bin/helm" ] || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools that are in use, and what the pack installed'
g_each <<'CMD'
kind version
kubectl version --client | head -1
helm version --short
kubectl config get-contexts -o name
kubectl get nodes
helm list -A
CMD
h list

scenario 37
scenario 38

# Reset must work whatever state the reader left, so two more rounds: a wrong
# fix that widens the project (deliberate: it undoes the tenant fence, and the
# check must refuse it), and a give-up on scenario 38.
echo '## scenario 37 again: deliberate wrong fix, widening the project (expected: not fixed), then reset'
h inject 37 || FAILS=$((FAILS+1))
g_run <<'CMD'
kubectl -n g-s37-argocd patch appproject g-s37 --type merge -p '{"spec":{"destinations":[{"server":"https://kubernetes.default.svc","namespace":"g-s37-apps"},{"server":"https://kubernetes.default.svc","namespace":"kube-system"}]}}'
CMD
h check 37; [ $? -eq 1 ] || { echo "FAILED: the wrong fix passed the check"; FAILS=$((FAILS+1)); }
h reset || FAILS=$((FAILS+1))
echo '## scenario 38 again: give up, reset without a fix'
h inject 38 || FAILS=$((FAILS+1))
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
