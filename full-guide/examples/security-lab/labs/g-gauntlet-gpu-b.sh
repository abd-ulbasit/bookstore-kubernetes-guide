#!/usr/bin/env bash
# Appendix G gauntlet, the gpu-b recording: inference serving. Tier A (kind).
#
# What it shows. It sets up the gpu pack with scenarios 29, 30 and 31 and plays
# the whole loop on each: inject, the symptom, a check that must say "not fixed",
# the fix as a reader types it, a check that must say "fixed", and a reset that
# must end in "known-good: ok".
#   29  steady load of four users is slow, and the engine's queue is long while
#       its KV cache is nearly empty (12.13: the batch is full)
#   30  repeated system prompts stop hitting the prefix cache (12.15 step 9: the
#       picker's profile has no prefix-cache-scorer)
#   31  every request through the inference gateway returns 500 while the model
#       servers are Ready (12.15 step 11: the picker is at zero under FailClose)
# The fixes in this file are the answers an appendix would print; g-gauntlet.sh,
# lib.sh, base.sh and g-gauntlet/gpu-b.sh contain no fix.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and checks
# that the only kubectl context is kind-pg-gauntlet. Namespaces g-s29, g-s30-istio,
# g-s30-igw and g-s30-pool (g-base too), restricted; g-s29 has a default-deny
# NetworkPolicy with allows for DNS and the namespace, the other three the
# policies that 12.15 step 4 sets (the header of g-gauntlet/gpu-b.sh says why
# each differs). The inference stack of 12.15 is installed by the prep of
# scenario 30: Istio 1.32.1, the Gateway API and inference-extension CRDs, the
# llm-d router chart v1.1.0 and three simulator replicas. The cluster is deleted at
# the end and again on exit. Nothing here reaches a cloud account. Local ports
# 18080, 18101 to 18103 and 18291 are used for port-forwards and must be free.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and a
# runner's disk is slow, so the fsync is skipped. Never set it on a cluster whose
# data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2 and Helm v3.22.1 are downloaded at a pinned
# release and checked against the SHA-256 their projects publish before they are
# used. The CRD manifests and the Istio charts are checked against pinned SHA-256
# values, and the llm-d chart against its published digest, before they are
# applied; a mismatch stops this script. Third-party images are pinned by digest.
# Docker, curl, python3 and jq are taken from the machine. Nothing here prints a
# public address, so nothing is filtered, except the diagnostics block, which
# prints only if a scenario failed and is filtered.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine. The steps
# that fail on purpose are labelled "expected". The faults are deliberate: a
# simulator with one batch slot (29), a profile without the
# prefix scorer (30) and a picker at zero replicas under FailClose (31).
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

# note_inject N: keep what the inject itself reported about how it got there (the log
# is the harness's; the recording prints it at the end, apart from the reader's output).
NOTES=""
note_inject() {
  local t
  t=$(grep -E 'after the fault|failure_mode_allow|gateway runs FailClose' "$G_HOME/work/inject-$1.log" 2>/dev/null | tr '\n' ';' | cut -c1-300)
  [ -n "$t" ] && NOTES="$NOTES
scenario $1: $t"
  return 0
}

# diag: what the cluster holds, printed only after a failure.
diag() {
  echo "## diagnostics (a scenario failed)"
  { kubectl get pods -A 2>&1 | grep -v ' Running ' | head -n 20
    echo "-- the picker:"; kubectl -n g-s30-pool logs deployment/vllm-sim-epp --tail=15 2>&1
    echo "-- istiod:"; kubectl -n g-s30-istio logs deployment/istiod --tail=15 2>&1
    echo "-- the load Pod:"; kubectl -n g-s29 logs deployment/load --tail=8 2>&1
    echo "-- the inject log of the last scenario:"; cat "$G_HOME"/work/inject-*.log 2>&1 | tail -n 15
  } | g_hide_public_ips
  echo
}

# --- scenario 29: the batch is full (12.13) ---------------------------------------------

fix_29() {
  g_each <<'CMD'
kubectl -n g-s29 get deployment sim -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'
CMD
  g_run <<'CMD'
kubectl -n g-s29 port-forward svc/sim 18291:8000 >/dev/null 2>&1 </dev/null & pf=$!
sleep 3
curl -s localhost:18291/metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)\{'
kill $pf
CMD
  g_say "running sits at the slot limit, waiting is above 0 and the cache is nearly empty: the queue is slot-bound, not cache-bound. The Deployment runs --max-num-seqs=1 where 12.13 runs 4."
  g_each <<'CMD'
kubectl -n g-s29 patch deployment sim --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/args/2","value":"--max-num-seqs=4"}]'
kubectl -n g-s29 rollout status deployment/sim --timeout=120s
CMD
}

# --- scenario 30: the prefix scorer is missing from the profile (12.15) ----------------

fix_30() {
  g_each <<'CMD'
kubectl -n g-s30-pool logs deployment/vllm-sim-epp | jq -r 'select(.body == "Calculated score") | .plugin' | sort | uniq -c
helm get values vllm-sim -n g-s30-pool -o yaml | grep -n -E 'type:|pluginRef|weight'
CMD
  g_say "the profile scores with queue-scorer and kv-cache-utilization-scorer only. Put prefix-cache-scorer back, weight 3, under the default profile, and upgrade the chart with the edited file."
  g_run <<'CMD'
cat > "$G_HOME/work/30/epp-values-fixed.yaml" <<'EOF'
provider:
  name: istio
router:
  inferencePool:
    failureMode: FailOpen
  modelServers:
    matchLabels:
      app: vllm-sim
  epp:
    replicas: 1
    haMode: ""
    pluginsConfigFile: lab-plugins.yaml
    pluginsCustomConfig:
      lab-plugins.yaml: |
        apiVersion: llm-d.ai/v1
        kind: EndpointPickerConfig
        plugins:
        - type: queue-scorer
        - type: kv-cache-utilization-scorer
        - type: prefix-cache-scorer
        - type: metrics-data-source
          parameters: {scheme: "http", path: "/metrics"}
        - type: core-metrics-extractor
        schedulingProfiles:
        - name: default
          plugins:
          - pluginRef: queue-scorer
            weight: 2
          - pluginRef: kv-cache-utilization-scorer
            weight: 2
          - pluginRef: prefix-cache-scorer
            weight: 3
    flags:
      v: 4
    image:
      tag: v1.1.0@sha256:66cac0fba6de24a582e3cc8b1bd5d4b803da8dbfcb78aec08fb1192faff60940
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        memory: 512Mi
    podSecurityContext:
      runAsNonRoot: true
      runAsUser: 65532
      runAsGroup: 65532
      seccompProfile:
        type: RuntimeDefault
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
EOF
CMD
  g_each <<'CMD'
helm upgrade vllm-sim "$G_HOME/work/30/llm-d-router-gateway-v1.1.0.tgz" -n g-s30-pool -f "$G_HOME/work/30/epp-values-fixed.yaml" --wait --timeout 5m
kubectl rollout status deployment/vllm-sim-epp -n g-s30-pool --timeout=120s
CMD
}

# --- scenario 31: the picker at zero under FailClose (12.15) ---------------------------

fix_31() {
  g_run <<'CMD'
kubectl -n g-s30-igw port-forward svc/gateway-istio 18080:80 >/dev/null 2>&1 </dev/null & pf=$!
sleep 3
curl -s -o /dev/null -m 15 -w '%{http_code} in %{time_total}s\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'
CMD
  g_each <<'CMD'
kubectl -n g-s30-pool get deployment vllm-sim-epp
kubectl -n g-s30-pool get inferencepool vllm-sim -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
kubectl -n g-s30-igw exec deployment/gateway-istio -c istio-proxy -- pilot-agent request GET config_dump 2>/dev/null | jq -c '[.. | objects | select(has("overrides")) | .overrides | {failure_mode_allow, grpc: (.grpc_service.envoy_grpc.cluster_name // "?")}] | unique'
CMD
  g_say "the picker is at zero replicas, the pool says FailClose and the gateway's own configuration agrees (failure_mode_allow false), so the gateway refuses what it cannot score. Scale the picker back to 1."
  g_each <<'CMD'
kubectl scale deployment/vllm-sim-epp -n g-s30-pool --replicas=1
kubectl rollout status deployment/vllm-sim-epp -n g-s30-pool --timeout=180s
CMD
  g_run <<'CMD'
sleep 5
for i in 1 2 3; do curl -s -o /dev/null -m 15 -w '%{http_code} in %{time_total}s\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done
kill $pf
CMD
  g_say "FailClose stays as a choice: it refuses a request rather than send it unscored, and it needs an alert on the picker's health, because a picker outage becomes a request outage."
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1 before=$FAILS
  if [ "$SECONDS" -gt 3000 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); diag; return; }
  note_inject "$n"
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
  [ "$FAILS" -gt "$before" ] && diag
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: set up the gpu pack with scenarios 29, 30 and 31 (kind and kubectl are downloaded and checked here; the inference stack is installed)'
g_timer_start
printf '$ g-gauntlet.sh setup gpu 29 30 31\n'
bash "$H" setup gpu 29 30 31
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

scenario 29
scenario 30
scenario 31

echo '## scenario 31 again: give up. Reset without a fix'
h inject 31 || FAILS=$((FAILS+1))
note_inject 31
h reset || FAILS=$((FAILS+1))
echo '## scenario 30 again: give up. Reset without a fix'
h inject 30 || FAILS=$((FAILS+1))
note_inject 30
h reset || FAILS=$((FAILS+1))
echo '## reset with nothing injected'
h reset || FAILS=$((FAILS+1))

echo '## what each inject reported about itself (the recording only; a reader does not see this)'
printf '%s\n' "$NOTES"
echo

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
