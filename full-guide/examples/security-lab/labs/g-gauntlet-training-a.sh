#!/usr/bin/env bash
# Appendix G gauntlet, recording pack training-a: scenarios 39 and 40, the
# training pack. Tier A (kind). Both scenarios are CPU stand-ins: ranks train a
# small model over gloo with no GPU, no NCCL and no real storage.
#
# What it shows. It sets up the training pack with both scenarios, which is
# the pack's default set-up, and runs the loop on each: inject, the symptom, a
# check that must say "not fixed", the fix as a reader types it, a check that
# must say "fixed", and a reset that must end in "known-good: ok". Scenario 39
# (a hung rank) is fixed as chapter 12.21 drill 5 teaches: a process-group
# timeout short enough to fail fast, a restart budget on the JobSet, and a
# deadline on the child Jobs; the hang is found with the no-progress alert of
# 12.24. Scenario 39 is then run a second time with a wrong fix (the same
# manifest applied again), and the fixed job is stopped once more to show the
# group restart. Scenario 40 (a slow rank) is found with the per-rank step
# time rule of 12.24 and fixed as its step 10 undoes the fault: the CPU limit
# goes back, in place. 40 is then run once more and reset without a fix. The
# trainer and the rules are 12.24's, unchanged. The recording measures the
# training image (the time to build it, its size, the time to load it into the
# worker) and the memory of the cluster with the ranks running.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists. In the
# cluster: the namespaces g-base, g-s39, g-s40, g-s39-jobset and g-s39-obs (all
# restricted, none privileged), JobSet 0.13.1, and Prometheus v3.16.0 with the
# rules of 12.24. Outside the cluster: one Docker image, g-gauntlet/train:lab,
# built from 12.21's recipe. The cluster and the image are deleted at the end
# and again on exit. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# a runner's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need.
#
# Tools. kind v0.33.0 and kubectl v1.37.2 are downloaded at a pinned release
# and checked against the SHA-256 their projects publish before they are used;
# so is Helm v3.22.2. The JobSet chart is checked against a pinned SHA-256
# before Helm sees it, and the script stops if it does not match. Third-party
# images are pinned by digest, and the training image's wheels are installed
# with pip's --require-hashes. Docker, curl, jq and python3 are taken from the
# machine. No command here prints a public address, so nothing is filtered.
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
trap 'bash "$H" teardown >/dev/null 2>&1; docker rmi g-gauntlet/train:lab >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a
# blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

# rec_pod INDEX: the live Pod of rank INDEX of the JobSet in g-s39, and
# rec_ready: how many of its Pods are Ready.
rec_pod() { kubectl -n g-s39 get pods -l "jobset.sigs.k8s.io/jobset-name=train,jobset.sigs.k8s.io/job-index=$1" -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'; }
rec_ready() { kubectl -n g-s39 get pods -l jobset.sigs.k8s.io/jobset-name=train -o json 2>/dev/null | jq '[.items[] | select(.metadata.deletionTimestamp == null) | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length'; }
# Two live Pods and no other: the ones of an earlier run are gone.
rec_two_ready() { [ "$(rec_ready)" = 2 ] && [ "$(kubectl -n g-s39 get pods -l jobset.sigs.k8s.io/jobset-name=train -o name | wc -l | tr -d ' ')" = 2 ]; }
# pq QUERY JQ: one instant query, read through the Prometheus Pod.
pq() { kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- -T 10 --post-data "query=$1" http://127.0.0.1:9090/api/v1/query | jq -r "$2"; }

# The measurements: node memory with the ranks running, the working set of
# each Pod, memory pressure.
training_footprint() {
  g_each <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' pg-gauntlet-control-plane pg-gauntlet-worker
docker exec pg-gauntlet-worker sh -c 'cat /sys/fs/cgroup/memory.peak' | awk '{printf "the worker container peak: %.0f MiB\n", $1/1048576}'
docker exec pg-gauntlet-worker crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | test("^g-s(39|40)")) | {n: (.attributes.labels["io.kubernetes.pod.namespace"] + "/" + .attributes.labels["io.kubernetes.pod.name"] | sub("-[0-9a-f]{9,10}-[a-z0-9]{5}$"; "") | sub("-[a-z0-9]{5}$"; "")), m: (.memory.workingSetBytes.value | tonumber)}] | (sort_by(.n)[] | "\(.n): \(.m / 1048576 | round) MiB working set"), "the Pods of the pack together: \(map(.m) | add / 1048576 | round) MiB"'
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory on this host"
CMD
}

fix_39() {
  g_each <<'CMD'
kubectl -n g-s39 exec "$(kubectl -n g-s39 get pods -l jobset.sigs.k8s.io/job-index=1 -o name)" -- sh -c 'grep State /proc/$(cat /tmp/worker.pid)/status'
kubectl -n g-s39 get jobset train -o jsonpath='maxRestarts={.spec.failurePolicy.maxRestarts} deadline={.spec.replicatedJobs[0].template.spec.activeDeadlineSeconds}{"\n"}{.spec.replicatedJobs[0].template.spec.template.spec.containers[0].command[2]}{"\n"}'
J="$(dirname "$KUBECONFIG")/work/39/jobset.yaml"
cp "$J" "$J.orig"
sed -i.bak 's/--pg-timeout 1800/--pg-timeout 20/' "$J"
sed -i.bak 's/maxRestarts: 0/maxRestarts: 3/' "$J"
sed -i.bak 's/backoffLimit: 0/backoffLimit: 0\n          activeDeadlineSeconds: 1800/' "$J"
diff "$J.orig" "$J"
kubectl delete -f "$J" --cascade=foreground --wait
kubectl apply -f "$J"
CMD
  g_wait 240 rec_two_ready
  g_run <<'CMD'
kubectl -n g-s39 get jobset,pods
CMD
}

# The fixed job is stopped again: the process-group timeout raises, rank 0
# exits, the JobSet restarts the group.
after_check_39() {
  echo '## scenario 39: the fix holds. Stop the same rank again and watch the group restart'
  local old0 tk i
  old0=$(rec_pod 0); tk=$SECONDS
  g_run <<'CMD'
kubectl -n g-s39 exec "$(kubectl -n g-s39 get pods -l jobset.sigs.k8s.io/job-index=1 -o name)" -- sh -c 'kill -STOP $(cat /tmp/worker.pid) && echo "rank 1 worker stopped"'
CMD
  for i in $(seq 1 60); do
    kubectl -n g-s39 logs "$old0" > "$G_HOME/old0.log.new" 2>/dev/null && mv "$G_HOME/old0.log.new" "$G_HOME/old0.log"
    [ -n "$(rec_pod 0)" ] && [ "$(rec_pod 0)" != "$old0" ] && break
    sleep 2
  done
  g_wait 150 rec_two_ready
  echo "the group restarted $((SECONDS-tk)) s after the stop, and both ranks are Ready again"
  echo "rank 0 said, before its Pod was replaced:"
  grep -iE 'collective failed' "$G_HOME/old0.log" | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#' | cut -c1-200
  g_each <<'CMD'
kubectl -n g-s39 get jobset train -o jsonpath='{.status.restarts}{" restart, "}{.status.restartsCountTowardsMax}{" counted toward maxRestarts"}{"\n"}'
kubectl -n g-s39 get pods
CMD
}

# A wrong fix: the group is only recreated from the same manifest, which
# changes none of the three settings.
wrong_fix_39() {
  g_each <<'CMD'
J="$(dirname "$KUBECONFIG")/work/39/jobset.yaml"
kubectl delete -f "$J" --cascade=foreground --wait
kubectl apply -f "$J"
CMD
  g_wait 240 rec_two_ready
}

fix_40() {
  g_each <<'CMD'
kubectl get pods -n g-s40 -o custom-columns=NAME:.metadata.name,CPU_LIMIT:.spec.containers[0].resources.limits.cpu,RESTARTS:.status.containerStatuses[0].restartCount
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=job_rank:train_compute_seconds_per_step:ratio' http://127.0.0.1:9090/api/v1/query | jq -r '.data.result | sort_by(.metric.rank)[] | "rank " + .metric.rank + ": " + (.value[1] | tonumber * 1000 | round / 1000 | tostring) + " s of compute per step"'
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=job_rank_phase:train_phase_share:ratio' http://127.0.0.1:9090/api/v1/query | jq -r '.data.result | sort_by(.metric.rank, .metric.phase)[] | "rank " + .metric.rank + " " + .metric.phase + ": " + (.value[1] | tonumber * 100 | round | tostring) + " percent of the step"'
kubectl -n g-s40 patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"1"}}}]}}'
kubectl get pods -n g-s40 -o custom-columns=NAME:.metadata.name,CPU_LIMIT:.spec.containers[0].resources.limits.cpu,RESTARTS:.status.containerStatuses[0].restartCount
CMD
}
after_check_40() {
  g_each <<'CMD'
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=job_rank:train_compute_seconds_per_step:ratio' http://127.0.0.1:9090/api/v1/query | jq -r '.data.result | sort_by(.metric.rank)[] | "rank " + .metric.rank + ": " + (.value[1] | tonumber * 1000 | round / 1000 | tostring) + " s of compute per step"'
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- http://127.0.0.1:9090/api/v1/alerts | jq -r '[.data.alerts[] | select(.state == "firing") | .labels.alertname] | if length == 0 then "no alert is firing" else join(", ") end'
CMD
}

# scenario N: inject, the footprint, check before the fix (must say not
# fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2400 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and symptom"
  echo "## scenario $n: the footprint with the ranks running"
  training_footprint
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$(printf %02d "$n")"
  echo "## scenario $n: check"
  h check "$n" || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n fixed"
  type "after_check_$n" >/dev/null 2>&1 && "after_check_$n"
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

echo '## step 2: set up the training pack with scenarios 39 and 40 (kind, kubectl and Helm are downloaded and checked here; the image is built from 12.21'"'"'s recipe; the add-ons take several minutes)'
g_timer_start
printf '$ g-gauntlet.sh setup training\n'
bash "$H" setup training
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl && [ -x "$G_HOME/bin/helm" ] || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: what the set-up did (the image, the chart check, the pins), and the tools in use'
g_each <<'CMD'
cat "$G_HOME/work/prep-39.log"
kind version
kubectl version --client | head -1
kubectl config get-contexts -o name
kubectl get nodes
kubectl get pods -n g-s39-jobset
kubectl get pods -n g-s39-obs
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | awk '$1=="g-s39-jobset" || $1=="g-s39-obs" {print $2}' | sort -u | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
docker image inspect g-gauntlet/train:lab --format 'training image {{.Size}} bytes, from {{index .RepoTags 0}}'
CMD
h list

scenario 39

echo '## scenario 39 again: a wrong fix on purpose (the group is recreated from the same manifest), then a reset'
h inject 39 || FAILS=$((FAILS+1))
wrong_fix_39
h check 39; [ $? -eq 1 ] || { echo "FAILED: a check passed with none of the three settings changed"; FAILS=$((FAILS+1)); }
h reset || FAILS=$((FAILS+1))

scenario 40

echo '## scenario 40 again: give up. Reset without a fix'
h inject 40 || FAILS=$((FAILS+1))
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
g_check 'the training image is gone' test -z "$(docker images -q g-gauntlet/train:lab)"
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
