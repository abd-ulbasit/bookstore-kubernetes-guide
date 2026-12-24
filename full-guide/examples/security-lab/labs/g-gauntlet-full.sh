#!/usr/bin/env bash
# Appendix G gauntlet, the whole-pack smoke test: "setup core" or "setup gpu"
# with no scenario numbers, then two blind rounds. Tier A (kind). The wrappers
# g-gauntlet-full-core.sh, g-gauntlet-full-gpu.sh and g-gauntlet-full-app.sh run
# it for one pack each, so that each stays within a runner job's hour. Its output is not joined into
# ap-G.txt; it exists to show that the default set-up
# of a pack (every scenario of the pack in one cluster) works.
#
# What it shows. The recording scripts of the packs set up only a few scenarios
# at a time. A reader who has finished the path plays the whole pack blind, so
# this script does what that reader does. For the core pack (scenarios 1 to 24
# in one cluster with a 32 MiB etcd quota), the gpu pack (25 to 31 together,
# G_FULL_PACK=gpu) or the app pack (41 to 46, one service under load) it runs "setup PACK" with no numbers, lists the scenarios, plays two
# blind rounds (inject, a check that must say "not fixed", a reset that must end
# in "known-good: ok", with no fix in between), then injects, checks and resets
# every scenario of the pack in turn in that one cluster, and tears the cluster
# down. The
# interactions it tests are the ones a subset never meets: the etcd quota with
# scenario 24's prep, the kubelet files of 8 and 20 in one node, the resolver
# edit of 12 beside CoreDNS of 11, and the GPU add-ons side by side. It fixes no
# scenario: the fixes are in the pack recordings. The checks that fail on
# purpose are labelled "expected".
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory. If a
# cluster of that name exists, the harness refuses and removes nothing, because
# teardown removes only a cluster that its own state directory made. Namespaces
# are g-base and g-sNN (or g-sNN-WORD), restricted, each with a ServiceAccount
# that mounts no token and a default-deny NetworkPolicy with allows for DNS and
# the namespace, except where a scenario's file says otherwise. Each pack's
# own add-ons, images and downloads are named in its scenario files. The cluster
# is deleted at the end and again on exit. Nothing here reaches a cloud
# account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# a runner's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a
# pinned release and checked against the SHA-256 their projects publish before
# they are used; a mismatch stops this script. Third-party images and charts are
# pinned by digest or checksum in the scenario files. Docker, curl, jq, openssl
# and python3 are taken from the machine. The commands whose output could carry
# a public address are piped through g_hide_public_ips in the scenario files.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine.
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
# Seconds after which no further round starts, and after which a running inject
# is snapshotted.
BUDGET=${G_FULL_BUDGET:-2100}
SLOW=${G_FULL_SLOW:-150}

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

# blind_round: inject one scenario blind (unseeded, so the pick is random), check that it
# is not fixed, reset.
blind_round() {
  echo "## a blind round: inject, check (expected: not fixed), reset"
  g_timer_start
  h blind || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "blind fault and symptom"
  h check; [ $? -eq 1 ] || { echo "FAILED: a check passed with nothing fixed"; FAILS=$((FAILS+1)); }
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "blind reset"
}

# sweep_snapshot N: the state that explains an inject that does not finish.
sweep_snapshot() {
  if [ "${G_FULL_PACK:-core}" = app ]; then
    kubectl -n g-app get pods 2>&1
    kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 ALERTS 2>&1
    kubectl -n g-app logs deploy/orders --since=1m 2>&1 | grep -o '"error_class":"[a-z_]*"' | sort | uniq -c
    return
  fi
  local ns; ns=$(printf 'g-s%02d' "$1")
  kubectl get node "$G_NODE_WK" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}{.spec.taints}{"\n"}'
  kubectl -n "$ns" get pods -o wide 2>&1 | head -n 8
  kubectl -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | tail -n 8 | cut -c1-240
  kubectl get --raw "/api/v1/nodes/$G_NODE_WK/proxy/configz" 2>&1 | grep -o '"evictionHard":{[^}]*}'
  docker exec "$G_NODE_WK" sh -c 'cat /etc/default/kubelet; ls -l /etc/kubernetes/kubelet.conf.d; df -h /var/lib/kubelet | tail -n 1' 2>&1
  kubectl get --raw "/api/v1/nodes/$G_NODE_WK/proxy/stats/summary" 2>&1 | grep -o '"availableBytes":[0-9]*' | head -n 1
}

# sweep: every scenario of the pack in the one cluster, by number: inject, check (must say
# not fixed), reset (must end known-good). Only the exit codes are printed, so that the
# interactions show without 24 symptoms.
sweep() {
  local nn n t i c r out snap
  echo "## every scenario of the pack in turn: inject, check (expected: 1), reset"
  for nn in $(bash "$H" list | awk '{print $1}'); do
    if [ "$SECONDS" -gt "$BUDGET" ]; then echo "skipped: scenario $((10#$nn)) and the rest (time budget)"; FAILS=$((FAILS+1)); break; fi
    n=$((10#$nn)); t=$SECONDS
    # An inject that takes more than $SLOW s is about to fail: take a snapshot before the harness resets.
    ( sleep "$SLOW"; echo "snapshot of the cluster while inject $n is still running ($SLOW s in):"; sweep_snapshot "$n" ) > "$G_HOME/snapshot-$n.txt" 2>&1 &
    snap=$!
    out=$(bash "$H" inject "$n" 2>&1); i=$?
    if kill -0 "$snap" 2>/dev/null; then pkill -P "$snap" 2>/dev/null; kill "$snap" 2>/dev/null; else cat "$G_HOME/snapshot-$n.txt" 2>/dev/null; fi
    wait "$snap" 2>/dev/null
    if [ "$i" -ne 0 ]; then
      echo "inject $n failed; the harness's log tail and the state of the cluster:"
      printf '%s\n' "$out" | tail -n 25
      kubectl get pods -A --no-headers | grep -v ' Running \| Completed ' | head -n 10
      docker exec "$G_NODE_WK" journalctl -u kubelet --no-pager -n 12 2>&1 | cut -c1-240
    fi
    out=$(bash "$H" check "$n" 2>&1); c=$?
    [ "$c" -eq 1 ] || printf '%s\n' "$out" | tail -n 12
    out=$(bash "$H" reset 2>&1); r=$?
    [ "$r" -eq 0 ] || printf '%s\n' "$out" | tail -n 25
    printf 'scenario %s: inject exit %s, check exit %s (expected 1), reset exit %s, %ss\n' "$n" "$i" "$c" "$r" "$((SECONDS-t))"
    [ "$i" -eq 0 ] && [ "$c" -eq 1 ] && [ "$r" -eq 0 ] || { echo "FAILED: scenario $n"; FAILS=$((FAILS+1)); }
  done
  echo
}

# whole_pack PACK: set up with no numbers, list, two blind rounds, tear down.
whole_pack() {
  local pack=$1 rc
  if [ "$SECONDS" -gt "$BUDGET" ]; then echo "skipped: the $pack pack (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## the $pack pack: set up with no scenario numbers (every scenario of the pack in one cluster)"
  g_timer_start
  printf '$ g-gauntlet.sh setup %s\n' "$pack"
  bash "$H" setup "$pack"
  rc=$?
  echo "(exit $rc)"; echo
  # A failed checksum or a failed set-up stops the script before anything is used.
  [ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; FAILS=$((FAILS+1)); bash "$H" teardown >/dev/null 2>&1; return; }
  g_timer_lap "setup of the $pack pack"
  h list
  g_each <<'CMD'
kubectl get nodes
kubectl get pods -A --no-headers | awk '{print $4}' | sort | uniq -c
CMD
  blind_round
  blind_round
  sweep
  echo "## the footprint with the whole $pack pack set up"
  g_footprint
  printf '$ g-gauntlet.sh teardown\n'
  bash "$H" teardown
  echo
  g_check "no pg-gauntlet container is left after the $pack pack" test "$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')" = 0
  mkdir -p "$G_HOME" 2>/dev/null
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

# One pack per script, so that each stays within a runner job's hour: the wrappers
# g-gauntlet-full-core.sh, -gpu.sh and -app.sh set G_FULL_PACK.
whole_pack "${G_FULL_PACK:-core}"

echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
g_check 'no pg-gauntlet container is left' test "$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')" = 0
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
