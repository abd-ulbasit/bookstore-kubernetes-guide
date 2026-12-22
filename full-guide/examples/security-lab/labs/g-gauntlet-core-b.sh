#!/usr/bin/env bash
# Appendix G gauntlet, recording pack core-b: scenarios 8 to 15 of the core pack
# (node resources, DNS and Services). Tier A (kind).
#
# What it shows. It sets up the core pack with scenarios 8 to 15 and runs the
# whole loop on each: inject, the symptom, a check that must say "not fixed",
# the fix as a reader types it, a check that must say "fixed", and a reset that
# must end in "known-good: ok". Scenario 10 runs twice, once for each variant
# (a: the container is OOMKilled at its memory limit; b: the kubelet evicts the
# Pod for an emptyDir over its sizeLimit). The scenarios, in order:
#   8   Pods evicted from the worker, over and over (19.01)
#   9   A small HTTP service is slow under load (19.02, 01.03)
#   10  A Pod ended Failed: which death was it? (19.01, 08.03, 01.03)
#   11  In-cluster name lookups fail and CoreDNS keeps restarting (02.03)
#   12  An app's lookup of an external name makes several queries (02.03)
#   13  Requests to a Service fail while its Pods look healthy (08.03, 02.02, 01.08)
#   14  A new Deployment whose Pods never become Ready (08.03, 01.02)
#   15  Name lookups time out in one namespace (02.06, 08.03)
# The fixes in this file are the answers the appendix prints; g-gauntlet.sh,
# the helpers and the scenario file g-gauntlet/core-b.sh contain no fix.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Namespaces g-base
# and g-s08 to g-s15, restricted, each with a ServiceAccount that mounts no
# token and a default-deny NetworkPolicy with allows for DNS and the namespace
# (scenario 9 adds an ingress allow for TCP 8080 because its load comes from
# the worker node; scenario 15 deletes the DNS allow of its namespace on
# purpose). The cluster is deleted at the end and again on exit. A kind node is
# a container on the machine that runs kind, so the node-side steps are docker
# exec into that container. Scenario 8 writes 500 MiB into an emptyDir on the
# worker, more than once, and restarts the worker's kubelet. Nothing here
# reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync and a 32 MiB quota: the lab
# cluster is disposable and a runner's disk is slow, so the fsync is skipped.
# Never set it on a cluster whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a
# pinned release and checked against the SHA-256 their projects publish before
# they are used; a mismatch stops this script (the check is in set-up and again
# here, outside any printed command). Third-party images are pinned by digest.
# jq (used by two fixes), Docker, curl and python3 are taken from the machine.
# The dig commands of scenario 12 print only the header and question lines, so
# no public address can appear; no command here prints one, so nothing is
# filtered.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine. The steps
# that fail on purpose are labelled "expected" or "deliberate".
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
VARIANT=

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

fix_08() {
  g_each <<'CMD'
kubectl -n g-s08 get pods --field-selector=status.phase=Failed -o jsonpath='{.items[0].status.message}{"\n"}'
docker exec pg-gauntlet-worker sh -c 'journalctl -u kubelet --no-pager | grep "pods ranked for eviction" | tail -1' | sed -E 's/^.*(Eviction manager: .*)$/\1/'
docker exec pg-gauntlet-worker sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -oE -- '--config-dir=[^ ]+'
docker exec pg-gauntlet-worker sh -c 'tail -n +1 /etc/kubernetes/kubelet.conf.d/*.conf'
kubectl get --raw /api/v1/nodes/pg-gauntlet-worker/proxy/configz | jq -c '.kubeletconfig.evictionHard'
CMD
  echo '# the threshold was set from the free space when the fault was made, so freeing disk would not help; remove it'
  g_each <<'CMD'
docker exec pg-gauntlet-worker rm /etc/kubernetes/kubelet.conf.d/40-disk.conf
docker exec pg-gauntlet-worker systemctl restart kubelet
kubectl -n g-s08 delete pods --field-selector=status.phase=Failed
CMD
}

fix_09() {
  g_each <<'CMD'
echo "the same service with no CPU limit, measured at set-up: median $(cat "$(dirname "$KUBECONFIG")/work/09/baseline") ms"
kubectl -n g-s09 get pods -l app=web -o jsonpath='{.items[0].spec.containers[0].resources}{"\n"}'
docker exec pg-gauntlet-worker sh -c "cat \$(find /sys/fs/cgroup -type d -name cri-containerd-$(kubectl -n g-s09 get pods -l app=web -o jsonpath='{.items[0].status.containerStatuses[0].containerID}' | sed 's#.*://##').scope)/cpu.stat"
CMD
  echo '# a 40 ms burst in each 100 ms period needs about 400m; 500m leaves room, as the 500m Pod of 19.02 did'
  g_each <<'CMD'
kubectl -n g-s09 set resources deploy/web --limits=cpu=500m
kubectl -n g-s09 rollout status deploy/web --timeout=120s
CMD
}

fix_10() {
  g_each <<'CMD'
kubectl -n g-s10 get pod report-job -o jsonpath='{.status.containerStatuses[0].state.terminated.reason} {.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
kubectl -n g-s10 get pod report-job -o jsonpath='{.status.reason}: {.status.message}{"\n"}'
CMD
  # A bare Pod's resources and volumes cannot be edited in place: read it, change it, replace it.
  if [ "$VARIANT" = a ]; then
    echo '# OOMKilled at a limit: raise the memory limit above the real working set (the process holds 200 MiB)'
    g_run <<'CMD'
kubectl -n g-s10 get pod report-job -o json | jq 'del(.status, .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .spec.nodeName) | .spec.containers[0].resources.limits.memory = "320Mi"' | kubectl replace --force -f -
CMD
  else
    echo '# Evicted for an emptyDir: raise the sizeLimit above what the writer puts there (60 MiB)'
    g_run <<'CMD'
kubectl -n g-s10 get pod report-job -o json | jq 'del(.status, .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .spec.nodeName) | .spec.volumes[0].emptyDir.sizeLimit = "100Mi"' | kubectl replace --force -f -
CMD
  fi
}

fix_11() {
  g_each <<'CMD'
kubectl -n kube-system logs -l k8s-app=kube-dns --tail=4
kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.dnsPolicy} {.spec.template.spec.dnsConfig}{"\n"}'
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}'
CMD
  echo '# the Corefile forwards to /etc/resolv.conf, and the Pods now get a resolv.conf that names a loopback address'
  echo '# 02.03 step 6d breaks such a loop in the Corefile (forward to an explicit upstream) or at the kubelet (its resolvConf). This fault sits in the Deployment, so the fix adds a third route: put dnsPolicy back to Default, which gives CoreDNS the node'"'"'s own resolv.conf'
  g_each <<'CMD'
kubectl -n kube-system patch deploy coredns --type=merge -p '{"spec":{"template":{"spec":{"dnsPolicy":"Default","dnsConfig":null}}}}'
kubectl -n kube-system rollout status deploy/coredns --timeout=120s
kubectl -n kube-system get pods -l k8s-app=kube-dns
CMD
}

fix_12() {
  g_each <<'CMD'
kubectl -n g-s12 patch deploy ndots-app -p '{"spec":{"template":{"spec":{"dnsConfig":{"options":[{"name":"ndots","value":"1"}]}}}}}'
kubectl -n g-s12 rollout status deploy/ndots-app --timeout=120s
kubectl -n g-s12 exec deploy/ndots-app -- dig +search +showsearch +noall +comments +question api.github.com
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

fix_14() {
  g_each <<'CMD'
kubectl -n g-s14 get deploy web -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet}{"\n"}'
CMD
  g_run <<'CMD'
kubectl patch deploy/web -n g-s14 --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/readyz"}]'
CMD
  g_run <<'CMD'
kubectl rollout status deploy/web -n g-s14 --timeout=90s
CMD
}

fix_15() {
  g_each <<'CMD'
kubectl -n g-s15 get networkpolicy
kubectl -n g-s15 get networkpolicy default-deny -o jsonpath='{.spec}{"\n"}'
CMD
  g_run <<'CMD'
kubectl -n g-s15 apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
EOF
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject (deliberate: the fault is made here)${VARIANT:+ (variant $VARIANT, pinned by this script)}"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); h reset || FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and symptom"
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$(printf %02d "$n")"
  echo "## scenario $n: check"
  if ! h check "$n"; then
    FAILS=$((FAILS+1))
    echo "## the check failed after the fix (this run is not accepted); what the cluster shows:"
    kubectl get pods -A | grep -vE ' (Running|Completed) '
    kubectl get events -A --sort-by=.lastTimestamp | tail -n 25
  fi
  g_timer_lap "scenario $n fixed"
  echo "## scenario $n: reset"
  g_timer_start
  if ! h reset; then
    FAILS=$((FAILS+1))
    # A failed reset blocks every later scenario: show what is wrong, clear it, try once more.
    echo "## the reset failed (this run is not accepted); what is not Running or Succeeded:"
    kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
    kubectl delete pods -A --field-selector=status.phase=Failed --now --ignore-not-found >/dev/null 2>&1
    h reset || FAILS=$((FAILS+1))
  fi
  g_timer_lap "scenario $n reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
jq --version
CMD

echo '## step 2: set up the core pack with scenarios 8 to 15 (kind and kubectl are downloaded and checked here)'
g_timer_start
printf '$ g-gauntlet.sh setup core 8 9 10 11 12 13 14 15\n'
bash "$H" setup core 8 9 10 11 12 13 14 15
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools in use and the cluster'
g_each <<'CMD'
kind version
kubectl version --client | head -1
kubectl config get-contexts -o name
kubectl get nodes
CMD
h list

scenario 8
scenario 9
for v in a b; do export G_VARIANT=$v; VARIANT=$v; scenario 10; done
unset G_VARIANT; VARIANT=
scenario 11
scenario 12
scenario 13
scenario 14
scenario 15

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
