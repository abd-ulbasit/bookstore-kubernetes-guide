#!/usr/bin/env bash
# Appendix G gauntlet, recording pack gpu-a: scenarios 25 to 28 of the gpu pack
# (queues, device claims, device plugins and node health). Tier A (kind), with no
# GPU anywhere.
#
# What it shows. It sets up the gpu pack with scenarios 25, 26, 27 and 28, then runs
# the whole loop on each, in this order (28 last, because it drains the worker):
# inject, the symptom, a check that must say "not fixed", the fix as a reader types
# it, a check that must say "fixed", and a reset that must end in "known-good: ok".
# It then injects each fault a second time and resets without a fix, which shows that
# a reset works from the broken state too.
#   25  a JobSet queued in Kueue creates no Pods: the ClusterQueue's cpu quota is 0
#   26  a Pod waits on a DRA claim whose CEL selector matches no device (100Gi
#       asked, 80Gi published)
#   27  the fake device plugin's DaemonSet is gone and a Pod bound to the worker
#       with nodeName ends Failed with UnexpectedAdmissionError
#   28  a fatal Xid in a fake kernel log turns a node condition True, and a script
#       that stands in for a remediation controller taints, cordons and drains
#       the worker
# The GPU pack is a stand-in: fake devices (the fake device plugin of lab 12.11
# and the dra-example-driver), and node-problem-detector reading a log file the
# harness writes. The fixes in this file are the answers the appendix prints;
# g-gauntlet.sh, lib.sh, base.sh and g-gauntlet/gpu-a.sh contain no fix. Scenario
# 28's remediation script is part of the fault, not of the fix.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is touched.
# The harness refuses to run if a cluster of that name exists. Namespaces, add-ons
# and the privileged namespaces are listed in the header of g-gauntlet/gpu-a.sh:
# Kueue and JobSet, the dra-example-driver, the fake device plugin and
# node-problem-detector, each installed by the prep of the scenario that needs
# it. A Docker image, g-gauntlet/fakegpu:lab, is built from
# examples/security-lab/fake-device-plugin and loaded into the nodes. The cluster
# is deleted at the end and again on exit, and the image is removed. A kind node
# is a container on the machine that runs kind, so the node-side steps are
# docker exec into that container. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and a
# runner's disk is slow, so the fsync is skipped. Never set it on a cluster whose
# data you need. (The gpu pack keeps etcd's default quota.)
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a pinned
# release and checked against the SHA-256 their projects publish before they are
# used; a mismatch stops this script. The Helm charts are pulled by OCI digest and
# their controller images are pinned by digest; the plugin image is built from a
# pinned golang image and a pinned distroless image, with the modules checked
# against go.sum. jq is used by two fixes. Docker, curl, tar and python3 are taken
# from the machine. It needs internet access: charts and images come from
# registry.k8s.io, Docker Hub and gcr.io, modules from the Go proxy. No command
# here prints a public address, so nothing is filtered.
#
# It runs docker exec on nodes and builds an image, so it refuses a remote Docker
# engine. The steps that fail on purpose are labelled "expected".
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

fix_25() {
  g_each <<'CMD'
kubectl get workloads.kueue.x-k8s.io -n g-s25 -o jsonpath='{.items[0].status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}'
kubectl get clusterqueue g-s25-cq -o jsonpath='{range .spec.resourceGroups[0].flavors[0].resources[*]}{.name}{" nominalQuota "}{.nominalQuota}{"\n"}{end}'
CMD
  g_run <<'CMD'
kubectl patch clusterqueue g-s25-cq --type=json -p '[{"op":"replace","path":"/spec/resourceGroups/0/flavors/0/resources/0/nominalQuota","value":"4"}]'
CMD
  g_each <<'CMD'
kubectl wait --for=condition=Completed jobset/train -n g-s25 --timeout=240s
kubectl get workloads.kueue.x-k8s.io -n g-s25
CMD
}

fix_26() {
  g_each <<'CMD'
kubectl get events -n g-s26 --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message --no-headers | sort -u | head -n 1 | cut -c1-230
kubectl get resourceclaim -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" holds "}{.status.allocation.devices.results[*].device}{"\n"}{end}'
kubectl get resourceslices -o jsonpath='{range .items[*].spec.devices[*]}{.name}{" memory "}{.capacity.memory.value}{"\n"}{end}'
kubectl get resourceclaimtemplate big-gpu -n g-s26 -o jsonpath='{.spec.spec.devices.requests[0].exactly.selectors[0].cel.expression}{"\n"}'
CMD
  g_run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: gpu-80gi, namespace: g-s26}
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.example.com
            selectors:
              - cel:
                  expression: "device.capacity['gpu.example.com'].memory.compareTo(quantity('64Gi')) >= 0"
YAML
CMD
  g_run <<'CMD'
kubectl get pod dra-pod -n g-s26 -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields, .status) | .spec.resourceClaims[0].resourceClaimTemplateName = "gpu-80gi"' | kubectl replace --force -f -
CMD
  g_each <<'CMD'
kubectl wait pod/dra-pod -n g-s26 --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n g-s26
CMD
}

fix_27() {
  g_each <<'CMD'
kubectl get node pg-gauntlet-worker -o jsonpath='example.com/gpu capacity {.status.capacity.example\.com/gpu}, allocatable {.status.allocatable.example\.com/gpu}{"\n"}'
kubectl get pods -n g-s27-plugin
CMD
  g_run <<'CMD'
kubectl apply -f "$(dirname "$KUBECONFIG")/work/27/fake-gpu.yaml"
kubectl -n g-s27-plugin rollout status ds/fake-gpu --timeout=120s
kubectl wait node/pg-gauntlet-worker --for=jsonpath='{.status.allocatable.example\.com/gpu}'=4 --timeout=90s
CMD
  g_each <<'CMD'
kubectl get pod gpu-pod -n g-s27
kubectl get pod gpu-pod -n g-s27 -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields, .status)' | kubectl replace --force -f -
kubectl wait pod/gpu-pod -n g-s27 --for=condition=Ready --timeout=120s
kubectl get pods -n g-s27
CMD
}

fix_28() {
  g_each <<'CMD'
kubectl get node pg-gauntlet-worker -o jsonpath='{range .status.conditions[?(@.type=="GPUFatalXid")]}{.type}={.status} reason={.reason}{"\n"}{end}'
kubectl get node pg-gauntlet-worker -o jsonpath='{.spec.taints}{"\n"}'
docker exec pg-gauntlet-worker sh -c ': > /var/log/gpu-fake/kern.log'
kubectl -n g-s28-npd delete pod -l app=node-problem-detector --wait=true
kubectl wait node/pg-gauntlet-worker --for=condition=GPUFatalXid=False --timeout=120s
kubectl taint node pg-gauntlet-worker gpu.example.com/unhealthy-
kubectl uncordon pg-gauntlet-worker
kubectl rollout status deployment/trainer -n g-s28 --timeout=120s
kubectl get pods -n g-s28
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject (the fault is deliberate)"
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

echo '## step 2: set up the gpu pack with scenarios 25 to 28 (kind and kubectl are downloaded and checked here; Kueue, the DRA driver, the fake plugin and node-problem-detector are installed by the preps)'
g_timer_start
printf '$ g-gauntlet.sh setup gpu 25 26 27 28\n'
bash "$H" setup gpu 25 26 27 28
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl && [ -x "$G_HOME/bin/helm" ] || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools that are in use, and the cluster'
g_each <<'CMD'
kind version
kubectl version --client | head -1
g_helm version --short
kubectl config get-contexts -o name
kubectl get nodes
CMD
h list
h list all

scenario 25
scenario 26
scenario 27
scenario 28

echo '## reset without a fix: each fault is injected again and the reset must still end in known-good: ok (28 last: it drains the worker)'
for n in 25 26 27 28; do
  echo "## scenario $n again: give up and reset"
  h inject "$n" || FAILS=$((FAILS+1))
  h reset || FAILS=$((FAILS+1))
done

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
