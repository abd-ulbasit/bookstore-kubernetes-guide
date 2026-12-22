#!/usr/bin/env bash
# Appendix G gauntlet, recording pack core-c: API objects, admission,
# autoscaling and metrics. Scenarios 16 to 21 of the core pack. Tier A (kind).
#
# What it shows. It sets up the core pack with scenarios 16 to 21 and runs the
# whole loop on each: inject, the symptom, a check that must say "not fixed",
# the fix as a reader types it, a check that must say "fixed", and a reset that
# must end in "known-good: ok". The scenarios, in order: 16 a PersistentVolumeClaim
# that stays Pending on a StorageClass that does not exist; 17 a namespace held
# Terminating by an unavailable APIService; 18 a namespace held Terminating by
# a custom resource whose finalizer has no controller; 19 a validating webhook
# with failurePolicy Fail and no backend, which refuses every Pod in its
# namespace; 20 an HPA with ScalingActive False, because metrics-server, at its
# chart defaults, never becomes Ready on kind's kubelet serving certificates;
# 21 a Prometheus scrape target dropped by sample_limit after a release added an
# unbounded label. The fixes are the ones the chapters teach: 16 and 17 and 18
# 03.06 and 08.05, 19 11.01, 20 06.04 (the kubelet's serverTLSBootstrap and the
# approval of each serving-certificate request after inspection, never an
# insecure flag), 21 06.08. The fixes live in this file only; g-gauntlet.sh,
# lib.sh, base.sh and g-gauntlet/core-c.sh contain none. The scenarios are
# defined in g-gauntlet/core-c.sh, which g-gauntlet.sh loads because it exists.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Namespaces g-base,
# g-s16, g-s17, g-s20, g-s20-metrics (no NetworkPolicy, because metrics-server
# must reach the kubelets), g-s21, and the namespaces some scenarios make while
# they are injected (g-s17-victim, g-s18). All enforce Pod Security restricted.
# A kind node is a container on the machine that runs kind, so the node-side
# fix in scenario 20 is a docker exec into that container. Scenario 20 changes
# the kubelet configuration of both nodes and restarts the kubelets; the reset
# puts each file back. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync and a 32 MiB quota: the lab
# cluster is disposable and a runner's disk is slow, so the fsync is skipped.
# Never set it on a cluster whose data you need. The scenarios that fail on
# purpose are labelled "deliberate"; the checks that must fail before the fix
# are labelled "expected: not fixed".
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.2 are downloaded at a
# pinned release by g-gauntlet.sh setup and checked against the SHA-256 their
# projects publish before they are used; a mismatch stops this script (the
# guard after setup, outside any heredoc, is what stops it). The metrics-server
# chart 3.14.0 is checked against its pin and against the digest of the chart
# repository's index; a mismatch fails the prep of scenario 20, so setup fails.
# Third-party images are pinned by digest (busybox, curl, Prometheus, python and
# metrics-server). Docker, curl, jq, openssl and python3 are taken from the
# machine. No command here prints a public address, so nothing is filtered; the
# one command that prints a node's address (the request inspection in scenario
# 20) masks it with sed, the way 08.05 masks a Service address.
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

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

# --- the fixes: each command is printed as a reader types it ---------------------------

fix_16() {
  g_say "The claim names a class. Read the claim, then the classes the cluster has."
  g_each <<'CMD'
kubectl get pvc data -n g-s16 -o jsonpath='{.spec.storageClassName}{"\n"}'
kubectl get storageclass
CMD
  g_say "storageClassName cannot be changed on an existing claim, so the class the claim names is created, as a copy of standard."
  g_run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: fast-ssd
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
EOF
CMD
  g_each <<'CMD'
kubectl wait --for=jsonpath='{.status.phase}'=Bound pvc/data -n g-s16 --timeout=90s
kubectl wait --for=condition=Ready pod/app -n g-s16 --timeout=90s
CMD
}

fix_17() {
  g_say "The namespace has no content left. Read the condition and the registrations that are not available."
  g_each <<'CMD'
kubectl get apiservice v1alpha1.ghost.example.com -o jsonpath='{range .status.conditions[*]}{.type} {.status} {.reason}: {.message}{"\n"}{end}'
kubectl -n g-s17-victim get configmap
CMD
  g_say "Fix the registration, not the namespace: delete the APIService, because nothing should serve this group."
  g_each <<'CMD'
kubectl delete apiservice v1alpha1.ghost.example.com
kubectl wait --for=delete namespace/g-s17-victim --timeout=180s
CMD
}

fix_18() {
  g_say "Read what remains in the namespace and who owns the finalizer's key (its domain is gauntlet.example)."
  g_each <<'CMD'
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n g-s18 2>/dev/null
kubectl get crd | grep gauntlet.example
kubectl get deploy,statefulset,daemonset -A | grep -i -E 'widget|gauntlet' || echo 'no controller for gauntlet.example is running'
CMD
  g_say "No controller runs and the Widget stands for nothing outside the cluster (deliberate: this lab made it), so the key is cleared on that one object. The namespace finalize shortcut is not used: it leaves the Widget in storage."
  g_each <<'CMD'
kubectl patch widget w1 -n g-s18 --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl wait --for=delete namespace/g-s18 --timeout=120s
CMD
}

fix_19() {
  g_say "Read the webhook configuration and the Service it calls."
  g_each <<'CMD'
kubectl get validatingwebhookconfiguration g-s19-webhook -o jsonpath='{.webhooks[0].failurePolicy} {.webhooks[0].clientConfig.service}{"\n"}'
kubectl get service,endpoints -n g-s19
CMD
  g_say "There is no backend to bring back here, so the emergency step of 11.01 is the end: failurePolicy Ignore. A real backend would be restored and the reviewed configuration applied again."
  g_each <<'CMD'
kubectl patch validatingwebhookconfiguration g-s19-webhook --type=json -p '[{"op":"replace","path":"/webhooks/0/failurePolicy","value":"Ignore"}]'
kubectl rollout status deployment/web -n g-s19 --timeout=120s
CMD
}

fix_20() {
  g_say "Follow the HPA to the metrics API, then to the metrics-server Pod and its log."
  g_each <<'CMD'
kubectl -n g-s20-metrics get pods
kubectl -n g-s20-metrics logs deploy/metrics-server --tail=200 | grep 'Failed to scrape' | head -2 | cut -c1-330 | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<node address>/g'
CMD
  g_say "Each kubelet's serving certificate lists no IP address and metrics-server refuses it. Verification stays on. Each kubelet is set to ask the cluster CA for a serving certificate."
  g_run <<'CMD'
for n in pg-gauntlet-control-plane pg-gauntlet-worker; do
  docker exec "$n" sh -c 'cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.orig && echo "serverTLSBootstrap: true" >> /var/lib/kubelet/config.yaml && systemctl restart kubelet && grep serverTLSBootstrap /var/lib/kubelet/config.yaml'
done
CMD
  g_run <<'CMD'
for i in $(seq 1 30); do [ "$(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name | wc -l)" -ge 2 ] && break; sleep 2; done
kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving
CMD
  g_say "The controller manager does not approve these. Each request is checked first: the requestor is the node it names, and the names inside are that node's own (the address is masked here)."
  g_run <<'CMD'
for c in $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name); do
  u=$(kubectl get "$c" -o jsonpath='{.spec.username}')
  s=$(kubectl get "$c" -o jsonpath='{.spec.request}' | base64 -d | openssl req -noout -text | grep -A1 'Alternative Name' | tail -1 | sed -E 's/^ *//; s/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<node address>/')
  echo "${c#*/} $u $s"
done
kubectl certificate approve $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name)
CMD
  g_each <<'CMD'
kubectl -n g-s20-metrics rollout status deployment/metrics-server --timeout=300s
kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=120s
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl -n g-s20-metrics get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'
kubectl -n g-s20-metrics get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -c insecure
CMD
}

fix_21() {
  g_say "The target's samples per scrape against the limit in the configuration, and the release that changed the app."
  g_each <<'CMD'
kubectl -n g-s21 exec prometheus-0 -- wget -qO- 'http://localhost:9090/api/v1/query?query=scrape_samples_scraped' | jq -r '.data.result[] | select(.metric.job=="bookstore") | "scrape_samples_scraped = \(.value[1])"'
kubectl -n g-s21 get configmap prom-config -o jsonpath='{.data.prometheus\.yml}' | grep sample_limit
kubectl -n g-s21 set env deploy/catalog --list
CMD
  g_say "Roll the release back and keep sample_limit in place."
  g_each <<'CMD'
kubectl -n g-s21 set env deploy/catalog USERS-
kubectl -n g-s21 rollout status deploy/catalog --timeout=120s
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local num=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $num (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $num: inject"
  g_timer_start
  h inject "$num" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $num fault and symptom"
  echo "## scenario $num: check before the fix (expected: not fixed)"
  h check "$num"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $num: the fix"
  g_timer_start
  "fix_$(printf %02d "$num")"
  echo "## scenario $num: check"
  h check "$num" || FAILS=$((FAILS+1))
  g_timer_lap "scenario $num fixed"
  echo "## scenario $num: reset"
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "scenario $num reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: set up the core pack with scenarios 16 to 21 (kind and kubectl are downloaded and checked here)'
g_timer_start
printf '$ g-gauntlet.sh setup core 16 17 18 19 20 21\n'
bash "$H" setup core 16 17 18 19 20 21
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools in use'
g_each <<'CMD'
kind version
kubectl version --client | head -1
g_helm version --short
kubectl config get-contexts -o name
kubectl get nodes
CMD
[ -x "$G_HOME/bin/helm" ] || { echo "helm did not pass its checksum: stopping"; exit 2; }
h list

scenario 16
scenario 17
scenario 18
scenario 19
scenario 20
scenario 21

# Give up on a scenario: reset must still end in known-good, whatever state the fault is in.
echo '## scenario 17 again: give up. Reset without a fix'
bash "$H" inject 17 >/dev/null 2>&1 || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))
echo '## scenario 18 again: give up. Reset without a fix'
bash "$H" inject 18 >/dev/null 2>&1 || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))
echo '## scenario 20 again: half a fix (the kubelets are changed, no request is approved), then reset'
bash "$H" inject 20 >/dev/null 2>&1 || FAILS=$((FAILS+1))
g_run <<'CMD'
for n in pg-gauntlet-control-plane pg-gauntlet-worker; do
  docker exec "$n" sh -c 'cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.orig && echo "serverTLSBootstrap: true" >> /var/lib/kubelet/config.yaml && systemctl restart kubelet && grep serverTLSBootstrap /var/lib/kubelet/config.yaml'
done
CMD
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
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
