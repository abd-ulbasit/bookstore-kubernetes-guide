# Appendix G gauntlet, recording pack gpu-b (pack gpu): inference serving.
# Sourced by g-gauntlet.sh. It defines functions and registrations only.
#
#   29  ttft-spike-low-max-num-seqs      25 min  Inference requests slow down under steady load
#   30  prefix-cache-hits-collapse       30 min  Repeated prompts stop hitting the cache
#   31  epp-scaled-to-zero-failclose     25 min  Requests through the inference gateway return 500
#
# Chapters they rest on: 12.13 (operating an inference engine: the running and
# waiting gauges, max-num-seqs and the queue), 12.14 (the queue-depth rule that
# adds replicas) and 12.19 (the knee is max-num-seqs divided by service time)
# for 29; 12.15 (inference routing: step 8 with the prefix scorer, step 9
# without it, the profile edited in pluginsCustomConfig and the chart upgraded)
# for 30; 12.15 step 11 (the picker at zero under FailOpen and FailClose, and
# the gateway's own failure_mode_allow) for 31.
#
# What this file creates, and where.
#   Scenario 29. Namespace g-s29 (restricted, default-deny NetworkPolicy with
#   allows for DNS and the namespace, ServiceAccount "app"). In it: the Deployment
#   and Service "sim" (llm-d-inference-sim v1.1.0 with 12.13's flags and
#   --max-num-seqs=4), the Deployment "load" (replicas 0 until an inject: four
#   closed-loop users and a sampler, curl from a hardened Pod), the ConfigMaps
#   "load-script" and "baseline" (the client p95 at four users, measured by prep).
#   Scenarios 30 and 31 share one stack, made by whichever of the two preps runs
#   first (the other finds it): the Gateway API v1.7.0 and inference-extension
#   v1.6.2 CRDs and the llm-d router CRDs (cluster-scoped, from checked
#   downloads), Istio 1.32.1 (base and istiod from checked chart archives), the
#   llm-d-router-gateway chart v1.1.0 (checked against its published digest), three
#   simulator replicas, a Gateway and an HTTPRoute. Three namespaces carry the
#   scenario label 30 and the prep label: g-s30-istio, g-s30-igw and g-s30-pool.
#   Scenario 31 has no namespace of its own. The checked downloads and the chart
#   archive stay under $G_HOME/work/30/. Nothing is made outside the cluster
#   and $G_HOME. Local ports 18080 and 18101 to 18103 (and 18199, 18291, 15000 as
#   fallbacks) are used for short port-forwards and must be free.
#
# Namespaces that are not default-deny, and the chapter that makes the same
# choice. Each is restricted for Pod Security.
#   g-s30-istio  no NetworkPolicy: the API server calls istiod's webhooks from an
#                address a policy cannot select by label (12.15 labels the Istio
#                namespace restricted and adds no policy).
#   g-s30-igw    default-deny for ingress only (12.15 step 4), egress open, because
#                the gateway reaches istiod, the picker and the replicas.
#   g-s30-pool   ingress policies of 12.15 step 4: default-deny, the gateway and
#                the picker may reach the replicas on 8000, the gateway may reach
#                the picker on 9002. Egress open (the picker scrapes the replicas
#                and talks to the API server).
# No namespace here enforces privileged.
#
# Baseline. Every Pod this file applies carries the section 1 baseline of
# docs/security-first-authoring.md: non-root, read-only root filesystem, no
# capabilities, RuntimeDefault seccomp, no token, requests and a memory limit, a
# /tmp emptyDir, the ServiceAccount "app". Two deliberate gaps, as in 12.15 and
# 12.06: the endpoint picker and the Istio components are installed by their
# charts, which cannot add a /tmp emptyDir (the picker runs with a read-only root
# filesystem and no /tmp), and the Istio-made gateway Deployment is the one istiod
# renders. The setting that is the fault in scenario 29 is the flag
# --max-num-seqs; in scenario 30 it is the scheduling profile of the picker; in
# scenario 31 it is the picker at zero replicas together with failureMode
# FailClose on the pool. None of them is a baseline field.
#
# Pins. Downloads are checked against a SHA-256 before they are applied; a
# mismatch stops the prep. The chart is checked against its published OCI digest.
# Third-party images are pinned by digest.
#
# Naming: a helper function of this file starts with the scenario's prefix (s29_,
# s30_, s31_) or with gpu_b_; a variable starts with GPU_B_.

readonly GPU_B_SIM_IMAGE=ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
readonly GPU_B_ISTIOD_IMAGE=docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f # 1.32.1
readonly GPU_B_PROXY_IMAGE=docker.io/istio/proxyv2@sha256:1fff279f1949f8739496a194dd7ea73745303f6d20d0abff5d7fdb7ce5411384 # 1.32.1
readonly GPU_B_EPP_TAG='v1.1.0@sha256:66cac0fba6de24a582e3cc8b1bd5d4b803da8dbfcb78aec08fb1192faff60940'
readonly GPU_B_CHART_DIGEST=sha256:d9d95c9c41c8cc507dfd5f35d6cf969ea64f210f0e494503081de67f3a8e8ec6 # llm-d-router-gateway v1.1.0
readonly GPU_B_NS_ISTIO=g-s30-istio GPU_B_NS_IGW=g-s30-igw GPU_B_NS_POOL=g-s30-pool

g_register 29 gpu ttft-spike-low-max-num-seqs 25 "Inference requests slow down under steady load"
g_register 30 gpu prefix-cache-hits-collapse 30 "Repeated prompts stop hitting the cache"
g_register 31 gpu epp-scaled-to-zero-failclose 25 "Requests through the inference gateway return 500"

gpu_b_dir() { printf '%s/work/30' "$G_HOME"; }

# gpu_b_sumcheck: read "SHA256  FILE" lines on stdin and check them.
gpu_b_sumcheck() { if command -v sha256sum >/dev/null 2>&1; then sha256sum -c -; else shasum -a 256 -c -; fi; }

# ====================================================================================
# Scenario 29: the engine's batch is full
# ====================================================================================

# The load script: four users in a closed loop (C lines: status and seconds) and a
# sampler of the engine's gauges every two seconds (M lines: running, waiting, cache).
s29_load_script() {
  cat <<'SH'
#!/bin/sh
START=$(date +%s)
TAIL=$(i=0; while [ "$i" -lt 40 ]; do printf 'term%s ' "$i"; i=$((i + 1)); done)
user() {
  u=$1; n=0
  while :; do
    n=$((n + 1))
    curl -s -o /dev/null -m 120 -w 'C %{http_code} %{time_total}\n' http://sim:8000/v1/chat/completions \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"chat-sim\",\"max_tokens\":24,\"min_tokens\":24,\"messages\":[{\"role\":\"user\",\"content\":\"r$START-u$u-$n $TAIL\"}]}"
  done
}
sampler() {
  while :; do
    curl -s -m 3 http://sim:8000/metrics | awk '/^vllm:num_requests_running\{/ {r=$NF} /^vllm:num_requests_waiting\{/ {w=$NF} /^vllm:kv_cache_usage_perc\{/ {k=$NF} END {if (r != "") print "M", r + 0, w + 0, k + 0}'
    sleep 2
  done
}
user 1 &
user 2 &
user 3 &
user 4 &
sampler &
wait
SH
}

s29_yaml() {
  { cat <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: load-script, namespace: g-s29}
data:
  load.sh: |
YAML
    s29_load_script | sed 's/^/    /'
    cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sim, namespace: g-s29, labels: {app: sim}}
spec:
  replicas: 1
  selector: {matchLabels: {app: sim}}
  template:
    metadata: {labels: {app: sim}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: engine
          # ghcr.io/llm-d/llm-d-inference-sim:v1.1.0
          image: $GPU_B_SIM_IMAGE
          args:
            - --model=chat-sim
            - --port=8000
            - --max-num-seqs=4
            - --max-model-len=1024
            - --latency-calculator=per-token
            - --prefill-overhead=30ms
            - --prefill-time-per-token=2ms
            - --inter-token-latency=25ms
            - --time-factor-under-load=1.5
            - --enable-kvcache
            - --kv-cache-size=64
            - --block-size=16
          env:
            - name: POD_IP
              valueFrom: {fieldRef: {fieldPath: status.podIP}}
          ports: [{containerPort: 8000, name: http}]
          readinessProbe: {httpGet: {path: /health/ready, port: 8000}, periodSeconds: 2}
          resources:
            requests: {cpu: 100m, memory: 64Mi}
            limits: {memory: 128Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: sim, namespace: g-s29, labels: {app: sim}}
spec:
  selector: {app: sim}
  ports: [{port: 8000, name: http}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: load, namespace: g-s29, labels: {app: load}}
spec:
  replicas: 0
  selector: {matchLabels: {app: load}}
  template:
    metadata: {labels: {app: load}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: load
          # curlimages/curl 8.10.1
          image: $G_CURL
          command: ["sh", "/scripts/load.sh"]
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: scripts, mountPath: /scripts, readOnly: true}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: scripts
          configMap: {name: load-script}
YAML
  }
}

# s29_apply: apply the known-good objects with the prep label. Reset calls it too, so
# the arguments, the replica counts and the Service are back as prep made them.
s29_apply() { s29_yaml | ( G_PHASE=prep; g_apply 29 ) >/dev/null; }

# s29_window: the last 20 seconds of the load Pod's log, as one line:
# requests-ok p95-ms waiting-average running-average cache-max non-200 samples
s29_window() {
  kubectl -n g-s29 logs deployment/load --since=20s 2>/dev/null | awk '
    $1 == "C" { if ($2 == "200") { n++; t[n] = $3 * 1000 } else bad++ }
    $1 == "M" { m++; run += $2; wait += $3; if ($4 + 0 > kv) kv = $4 + 0 }
    END {
      for (i = 2; i <= n; i++) { v = t[i]; j = i - 1; while (j >= 1 && t[j] > v) { t[j + 1] = t[j]; j-- } t[j + 1] = v }
      k = int(0.95 * n); if (k < 0.95 * n) k++; if (k < 1) k = 1
      printf "%d %d %.2f %.2f %.3f %d %d\n", n, (n ? t[k] : 0), (m ? wait / m : 0), (m ? run / m : 0), kv, bad + 0, m
    }'
}
# s29_read: run s29_window into S29_N S29_P95 S29_WAIT S29_RUN S29_KV S29_BAD S29_M.
s29_read() {
  local line
  line=$(s29_window)
  S29_N=0 S29_P95=0 S29_WAIT=0 S29_RUN=0 S29_KV=0 S29_BAD=0 S29_M=0
  [ -n "$line" ] && read -r S29_N S29_P95 S29_WAIT S29_RUN S29_KV S29_BAD S29_M <<EOF
$line
EOF
  return 0
}
s29_baseline_ms() { kubectl -n g-s29 get configmap baseline -o jsonpath='{.data.p95_ms}' 2>/dev/null; }

s29_baseline() {
  local try
  for try in 1 2; do
    kubectl -n g-s29 scale deployment/load --replicas=1 >/dev/null || return 1
    kubectl -n g-s29 rollout status deployment/load --timeout=120s >/dev/null || return 1
    sleep 30
    s29_read
    echo "baseline attempt $try: requests $S29_N, p95 ${S29_P95} ms, waiting $S29_WAIT, running $S29_RUN, non-200 $S29_BAD, samples $S29_M"
    if [ "$S29_N" -ge 30 ] && [ "$S29_BAD" -eq 0 ] && [ "$S29_M" -ge 6 ] && awk -v w="$S29_WAIT" 'BEGIN {exit !(w < 0.5)}'; then
      cat <<YAML | g_apply 29 >/dev/null || return 1
apiVersion: v1
kind: ConfigMap
metadata: {name: baseline, namespace: g-s29}
data:
  p95_ms: "$S29_P95"
  waiting_avg: "$S29_WAIT"
  users: "4"
  window_seconds: "20"
YAML
      kubectl -n g-s29 scale deployment/load --replicas=0 >/dev/null || return 1
      kubectl -n g-s29 wait --for=delete pod -l app=load --timeout=90s >/dev/null 2>&1
      return 0
    fi
    sleep 10
  done
  return 1
}

s29_prep() {
  g_ns 29 >/dev/null || return 1
  s29_apply || return 1
  kubectl -n g-s29 rollout status deployment/sim --timeout=180s >/dev/null || return 1
  s29_baseline
}

s29_inject() {
  kubectl -n g-s29 patch deployment sim --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/args/2","value":"--max-num-seqs=1"}]' >/dev/null || return 1
  kubectl -n g-s29 rollout status deployment/sim --timeout=120s >/dev/null || return 1
  kubectl -n g-s29 scale deployment/load --replicas=1 >/dev/null || return 1
  kubectl -n g-s29 rollout status deployment/load --timeout=120s >/dev/null || return 1
  g_wait 120 s29_queue_seen
}
s29_queue_seen() {
  s29_read
  [ "$S29_M" -ge 4 ] && awk -v w="$S29_WAIT" 'BEGIN {exit !(w >= 1.5)}'
}

s29_symptom() {
  g_say "Under steady load of 4 users, requests to the inference service in g-s29 are much slower than at set-up."
  g_each <<'CMD'
kubectl -n g-s29 get pods
kubectl -n g-s29 get configmap baseline -o jsonpath='the client p95 measured at set-up: {.data.p95_ms} ms{"\n"}'
kubectl -n g-s29 logs deployment/load --since=20s | awk '$1 == "C" && $2 == "200" {n++; s += $3; if ($3 > m) m = $3} END {printf "last 20 s: %d requests, mean %.2f s, slowest %.2f s\n", n, s / n, m}'
CMD
  g_run <<'CMD'
kubectl -n g-s29 port-forward svc/sim 18291:8000 >/dev/null 2>&1 </dev/null & pf=$!
sleep 3
curl -s localhost:18291/metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)\{'
kill $pf
CMD
}

s29_in_place() {
  local seqs reps
  seqs=$(kubectl -n g-s29 get deployment sim -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null | grep -o 'max-num-seqs=[0-9]*' | head -n 1 | cut -d= -f2)
  reps=$(kubectl -n g-s29 get deployment sim -o jsonpath='{.spec.replicas}' 2>/dev/null)
  [ "${seqs:-1}" -ge 2 ] 2>/dev/null || [ "${reps:-1}" -ge 2 ] 2>/dev/null
}
# s29_eval: read the window and succeed only if it is a clean, healthy window.
s29_eval() {
  local base
  base=$(s29_baseline_ms)
  s29_read
  [ -n "$base" ] && [ "$S29_N" -ge 20 ] && [ "$S29_BAD" -eq 0 ] && [ "$S29_M" -ge 6 ] &&
    awk -v w="$S29_WAIT" -v p="$S29_P95" -v b="$base" 'BEGIN {exit !(w < 1 && p < 1.5 * b)}'
}
s29_ok_wait() { awk -v w="$S29_WAIT" 'BEGIN {exit !(w < 1)}'; }
s29_ok_p95() { local base; base=$(s29_baseline_ms); [ -n "$base" ] && [ "$S29_N" -ge 20 ] && awk -v p="$S29_P95" -v b="$base" 'BEGIN {exit !(p < 1.5 * b)}'; }

s29_check() {
  if s29_in_place; then
    kubectl -n g-s29 rollout status deployment/sim --timeout=120s >/dev/null 2>&1
    g_wait 120 s29_eval
  else
    s29_eval
  fi
  g_check "the waiting gauge averages ${S29_WAIT} over the last 20 s (it must be below 1)" s29_ok_wait
  g_check "the client p95 is ${S29_P95} ms over ${S29_N} requests (it must be below 1.5 times the baseline of $(s29_baseline_ms) ms)" s29_ok_p95
  g_check_result
}

s29_reset() {
  s29_apply || return 1
  kubectl -n g-s29 rollout status deployment/sim --timeout=120s
  kubectl -n g-s29 wait --for=delete pod -l app=load --timeout=90s
  return 0
}

# ====================================================================================
# The inference stack shared by scenarios 30 and 31 (12.15, on a control plane and a worker)
# ====================================================================================

# gpu_b_fetch: the downloads of 12.15 step 3, each at a pinned release, checked
# against its SHA-256 before anything is applied. Stops (returns 1) on a mismatch.
gpu_b_fetch() {
  local d; d=$(gpu_b_dir)/dl
  mkdir -p "$d" || return 1
  (
    cd "$d" || exit 1
    curl -fsSL --retry 5 --retry-all-errors -o gateway-api-v1.7.0-standard-install.yaml https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml &&
    curl -fsSL --retry 5 --retry-all-errors -o gie-v1.6.2-v1-manifests.yaml https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml &&
    curl -fsSL --retry 5 --retry-all-errors -o llm-d-router-v1.1.0-manifests.yaml https://github.com/llm-d/llm-d-router/releases/download/v1.1.0/manifests.yaml &&
    curl -fsSL --retry 5 --retry-all-errors -o base-1.32.1.tgz https://blob.istio.io/istio-release/charts/base-1.32.1.tgz &&
    curl -fsSL --retry 5 --retry-all-errors -o istiod-1.32.1.tgz https://blob.istio.io/istio-release/charts/istiod-1.32.1.tgz || { echo "a download failed"; exit 1; }
    gpu_b_sumcheck <<'SUMS' || { echo "checksum mismatch: nothing was applied"; rm -f ./*.yaml ./*.tgz; exit 1; }
4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1  gateway-api-v1.7.0-standard-install.yaml
f410dfca474608c02903087b47f1ac081706dfb6dfe7f83d00a7cc7e00c4ad0d  gie-v1.6.2-v1-manifests.yaml
e0959091420547a6cce7b883eff3480346ae58599c8f04eda48c1273c97e766e  llm-d-router-v1.1.0-manifests.yaml
0e0086f92ce212d2ec0268eaefbc79ffab0b794efe2b52fb649f4ec915814ff7  base-1.32.1.tgz
2ce2c49f69991fb6aa613fb3d1fafe573ef73ee48793d2cba1878c97c3c28ee9  istiod-1.32.1.tgz
SUMS
  )
}

# gpu_b_epp_values PREFIX_WEIGHT FAILURE_MODE: the chart's values of 12.15 step 5. An
# empty PREFIX_WEIGHT leaves the prefix scorer out of the profile (step 9).
gpu_b_epp_values() {
  cat <<EOF
provider:
  name: istio
router:
  inferencePool:
    failureMode: $2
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
EOF
  if [ -n "$1" ]; then echo '        - type: prefix-cache-scorer'; fi
  cat <<EOF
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
EOF
  if [ -n "$1" ]; then printf '          - pluginRef: prefix-cache-scorer\n            weight: %s\n' "$1"; fi
  cat <<EOF
    flags:
      v: 4
    image:
      tag: $GPU_B_EPP_TAG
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
}

# gpu_b_chart: the verified chart archive saved by prep.
gpu_b_chart() { printf '%s/llm-d-router-gateway-v1.1.0.tgz' "$(gpu_b_dir)"; }

gpu_b_sim_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: vllm-sim, namespace: $GPU_B_NS_POOL, labels: {app: vllm-sim}}
spec:
  replicas: 3
  selector: {matchLabels: {app: vllm-sim}}
  template:
    metadata: {labels: {app: vllm-sim}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          # ghcr.io/llm-d/llm-d-inference-sim:v1.1.0
          image: $GPU_B_SIM_IMAGE
          args: [--model, bookstore-sim, --mode, echo, --port, "8000", --max-num-seqs, "2", --time-to-first-token, 100ms, --inter-token-latency, 50ms, --enable-kvcache, --kv-cache-size, "60"]
          env:
            - name: POD_IP
              valueFrom: {fieldRef: {fieldPath: status.podIP}}
          ports: [{name: http, containerPort: 8000}]
          readinessProbe: {httpGet: {path: /health, port: http}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $GPU_B_NS_POOL}
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-gateway-and-epp-to-model-servers, namespace: $GPU_B_NS_POOL}
spec:
  podSelector: {matchLabels: {app: vllm-sim}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $GPU_B_NS_IGW}}
        - podSelector: {matchLabels: {llm-d-router-gateway: vllm-sim-epp}}
      ports: [{port: 8000, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-gateway-to-epp, namespace: $GPU_B_NS_POOL}
spec:
  podSelector: {matchLabels: {llm-d-router-gateway: vllm-sim-epp}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $GPU_B_NS_IGW}}
      ports: [{port: 9002, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $GPU_B_NS_IGW}
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
YAML
}

gpu_b_gateway_yaml() {
  cat <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gateway, namespace: $GPU_B_NS_IGW}
spec:
  gatewayClassName: istio
  infrastructure:
    annotations:
      networking.istio.io/service-type: ClusterIP
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Selector
          selector: {matchLabels: {kubernetes.io/metadata.name: $GPU_B_NS_POOL}}
        kinds:
          - group: gateway.networking.k8s.io
            kind: HTTPRoute
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: inference, namespace: $GPU_B_NS_POOL}
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gateway
      namespace: $GPU_B_NS_IGW
      sectionName: http
  rules:
    - matches:
        - path: {type: PathPrefix, value: /v1}
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: vllm-sim
      timeouts: {request: 120s}
YAML
}

# The three-prompt script of 12.15 step 8: TAG names a set of three system prompts, URL
# the endpoint. Each prompt is sent 12 times with a different question.
gpu_b_prompts_script() {
  cat <<'SH'
n=1
while [ $n -le 12 ]; do
  for p in 1 2 3; do
    sys=""; i=1
    while [ $i -le 40 ]; do sys="$sys rule $TAG-$p-$i: answer in one line and cite the catalog."; i=$((i+1)); done
    curl -s -o /dev/null -w '%{http_code} ' "$URL/v1/chat/completions" -H 'Content-Type: application/json' \
      -d "{\"model\":\"bookstore-sim\",\"max_tokens\":4,\"messages\":[{\"role\":\"system\",\"content\":\"$sys\"},{\"role\":\"user\",\"content\":\"question $n\"}]}"
  done
  n=$((n+1))
done
echo
SH
}

# gpu_b_pf_up gw|all: port-forwards for the gateway (18080) and, for "all", the three
# replicas (18101 to 18103). A port-forward is not subject to the pool's policies.
gpu_b_pf_up() {
  local pod i=1
  GPU_B_PF=""
  kubectl -n "$GPU_B_NS_IGW" port-forward svc/gateway-istio 18080:80 >/dev/null 2>&1 </dev/null &
  GPU_B_PF="$GPU_B_PF $!"
  if [ "$1" = all ]; then
    for pod in $(kubectl -n "$GPU_B_NS_POOL" get pods -l app=vllm-sim -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' | awk 'NF == 1 {print $1}' | sort); do
      [ "$i" -le 3 ] || break
      kubectl -n "$GPU_B_NS_POOL" port-forward "pod/$pod" "1810$i:8000" >/dev/null 2>&1 </dev/null &
      GPU_B_PF="$GPU_B_PF $!"; i=$((i + 1))
    done
    [ "$i" -eq 4 ] || { gpu_b_pf_down; return 1; }
    g_wait 30 curl -sf localhost:18103/metrics || { gpu_b_pf_down; return 1; }
    g_wait 30 curl -sf localhost:18101/metrics || { gpu_b_pf_down; return 1; }
    g_wait 30 curl -sf localhost:18102/metrics || { gpu_b_pf_down; return 1; }
  fi
  g_wait 40 gpu_b_gw_listening || { gpu_b_pf_down; return 1; }
}
# Any HTTP answer at all means the forward reaches the gateway (an answer of 500 included).
gpu_b_gw_listening() { curl -s -o /dev/null -m 5 localhost:18080/; }
gpu_b_pf_down() {
  local p
  for p in $GPU_B_PF; do kill "$p" 2>/dev/null; done
  for p in $GPU_B_PF; do wait "$p" 2>/dev/null; done
  GPU_B_PF=""
  return 0
}

# gpu_b_ask: one request through the gateway; prints the status code.
gpu_b_ask() {
  curl -s -o /dev/null -m 15 -w '%{http_code}' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' \
    -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'
}
gpu_b_ask_ok() { [ "$(gpu_b_ask)" = 200 ]; }

# gpu_b_counts: hits and queries of the prefix cache, summed over the three replicas.
gpu_b_counts() {
  local p
  for p in 18101 18102 18103; do curl -s -m 5 "localhost:$p/metrics"; done |
    awk '/^vllm:prefix_cache_hits_total\{/ {h += $NF} /^vllm:prefix_cache_queries_total\{/ {q += $NF} END {printf "%d %d\n", h, q}'
}
# gpu_b_send TAG: the three-prompt script through the gateway (needs gpu_b_pf_up all).
gpu_b_send() { TAG=$1 URL=localhost:18080 sh "$(gpu_b_dir)/send-prompts.sh" >/dev/null 2>&1; }

# gpu_b_fma: the failure_mode_allow values the gateway's own Envoy carries in its ext_proc
# overrides (true, false, or both), read from the gateway Pod with pilot-agent.
gpu_b_fma() {
  local dump
  dump=$(kubectl -n "$GPU_B_NS_IGW" exec deployment/gateway-istio -c istio-proxy -- pilot-agent request GET config_dump 2>/dev/null)
  [ -n "$dump" ] || return 1
  printf '%s' "$dump" | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
seen = set()
def walk(x):
    if isinstance(x, dict):
        o = x.get("overrides")
        if isinstance(o, dict) and "failure_mode_allow" in o:
            seen.add(str(o["failure_mode_allow"]).lower())
        for v in x.values():
            walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
walk(d)
print(" ".join(sorted(seen)))
'
}

gpu_b_stack_ready() {
  g_helm status vllm-sim -n "$GPU_B_NS_POOL" >/dev/null 2>&1 &&
    kubectl -n "$GPU_B_NS_IGW" get deployment gateway-istio >/dev/null 2>&1 &&
    [ -f "$(gpu_b_dir)/send-prompts.sh" ]
}

# gpu_b_stack_prep: 12.15 steps 3 to 6 at their pins. Idempotent: the prep that runs
# second finds the stack and returns.
gpu_b_stack_prep() {
  local d; d=$(gpu_b_dir)
  gpu_b_stack_ready && return 0
  mkdir -p "$d" || return 1
  echo "step: downloads, each checked against its SHA-256"
  gpu_b_fetch || return 1
  gpu_b_prompts_script > "$d/send-prompts.sh"
  gpu_b_epp_values 3 FailOpen > "$d/epp-values.yaml"
  gpu_b_epp_values "" FailOpen > "$d/epp-values-no-prefix.yaml"
  echo "step: the CRDs"
  kubectl apply --server-side -f "$d/dl/gateway-api-v1.7.0-standard-install.yaml" >/dev/null || return 1
  kubectl apply --server-side -f "$d/dl/gie-v1.6.2-v1-manifests.yaml" >/dev/null || return 1
  kubectl apply --server-side -f "$d/dl/llm-d-router-v1.1.0-manifests.yaml" >/dev/null || return 1
  echo "step: Istio"
  g_ns_open 30 istio "istiod's webhooks are called by the API server from an address a policy cannot select by label" >/dev/null || return 1
  g_helm install istio-base "$d/dl/base-1.32.1.tgz" -n "$GPU_B_NS_ISTIO" --set defaultRevision=default --set global.istioNamespace="$GPU_B_NS_ISTIO" >/dev/null || return 1
  g_helm install istiod "$d/dl/istiod-1.32.1.tgz" -n "$GPU_B_NS_ISTIO" --wait --timeout 5m \
    --set global.istioNamespace="$GPU_B_NS_ISTIO" \
    --set global.proxy.image="$GPU_B_PROXY_IMAGE" \
    --set image="$GPU_B_ISTIOD_IMAGE" \
    --set autoscaleEnabled=false \
    --set seccompProfile.type=RuntimeDefault \
    --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
    --set global.proxy.resources.requests.cpu=50m --set global.proxy.resources.requests.memory=64Mi \
    --set global.proxy.resources.limits.memory=256Mi \
    --set gateways.seccompProfile.type=RuntimeDefault \
    --set meshConfig.rootNamespace="$GPU_B_NS_ISTIO" \
    --set meshConfig.accessLogFile=/dev/stdout \
    --set env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
    --set env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true >/dev/null || return 1
  kubectl wait --for=condition=Accepted gatewayclass/istio --timeout=120s >/dev/null || return 1
  echo "step: the model servers"
  g_ns_open 30 igw "the gateway reaches istiod, the picker and the replicas; 12.15 step 4 sets a default-deny for ingress only" >/dev/null || return 1
  g_ns_open 30 pool "12.15 step 4: ingress policies only; the picker scrapes the replicas and calls the API server" >/dev/null || return 1
  gpu_b_sim_yaml | g_apply 30 >/dev/null || return 1
  kubectl rollout status deployment/vllm-sim -n "$GPU_B_NS_POOL" --timeout=240s >/dev/null || return 1
  echo "step: the endpoint picker chart, checked against its published digest"
  mkdir -p "$d/pull"
  g_helm pull oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version v1.1.0 -d "$d/pull" > "$d/helm-pull.txt" 2>&1 || { cat "$d/helm-pull.txt"; return 1; }
  grep -q "Digest: $GPU_B_CHART_DIGEST" "$d/helm-pull.txt" || { echo "chart digest mismatch, nothing was installed"; rm -rf "$d/pull"; return 1; }
  mv "$d/pull/llm-d-router-gateway-v1.1.0.tgz" "$(gpu_b_chart)" || return 1
  echo "chart digest matches the pin"
  g_helm upgrade --install vllm-sim "$(gpu_b_chart)" -n "$GPU_B_NS_POOL" -f "$d/epp-values.yaml" --wait --timeout 5m >/dev/null || return 1
  echo "step: the Gateway and the route"
  { gpu_b_gateway_yaml; } | g_apply 30 >/dev/null || return 1
  kubectl wait --for=create deployment/gateway-istio -n "$GPU_B_NS_IGW" --timeout=120s >/dev/null || return 1
  kubectl rollout status deployment/gateway-istio -n "$GPU_B_NS_IGW" --timeout=240s >/dev/null || return 1
  echo "step: one request through the gateway"
  gpu_b_pf_up gw || { echo "the gateway does not answer"; gpu_b_pf_down; return 1; }
  g_wait 120 gpu_b_ask_ok; local rc=$?
  gpu_b_pf_down
  [ "$rc" -eq 0 ] || { echo "a request through the gateway did not return 200"; return 1; }
  echo "the stack is ready"
}

# ====================================================================================
# Scenario 30: the prefix scorer is gone from the picker's profile
# ====================================================================================

s30_prep() { gpu_b_stack_prep; }

# s30_ratio BEFORE_H BEFORE_Q AFTER_H AFTER_Q: the hit ratio of the delta, in percent.
s30_ratio() { awk -v bh="$1" -v bq="$2" -v ah="$3" -v aq="$4" 'BEGIN {dq = aq - bq; if (dq <= 0) {print 0; exit} printf "%.0f\n", 100 * (ah - bh) / dq}'; }

s30_inject() {
  local d ratio h q
  d=$(gpu_b_dir)
  g_helm upgrade vllm-sim "$(gpu_b_chart)" -n "$GPU_B_NS_POOL" -f "$d/epp-values-no-prefix.yaml" --wait --timeout 5m || return 1
  kubectl rollout restart deployment/vllm-sim -n "$GPU_B_NS_POOL" || return 1
  kubectl rollout status deployment/vllm-sim -n "$GPU_B_NS_POOL" --timeout=240s || return 1
  sleep 15
  gpu_b_pf_up all || return 1
  g_wait 60 gpu_b_ask_ok
  gpu_b_send "f$(date +%s)"
  read -r h q <<EOF
$(gpu_b_counts)
EOF
  gpu_b_pf_down
  ratio=$(s30_ratio 0 0 "$h" "$q")
  echo "after the fault: hits $h of $q queries ($ratio percent)"
  [ "$q" -gt 0 ] && [ "$ratio" -lt 75 ]
}

s30_symptom() {
  g_say "Repeated system prompts no longer hit the prefix cache in g-s30-pool: the hit ratio over the prompt script is far below the healthy figure."
  g_run <<'CMD'
for pod in $(kubectl -n g-s30-pool get pods -l app=vllm-sim -o name | sort); do
  kubectl -n g-s30-pool port-forward "$pod" 18199:8000 >/dev/null 2>&1 </dev/null & pf=$!
  sleep 3
  echo "$pod $(curl -s localhost:18199/metrics | awk '/^vllm:prefix_cache_hits_total\{/ {h = $NF} /^vllm:prefix_cache_queries_total\{/ {q = $NF} END {printf "%d %d", h, q}')"
  kill $pf
done | awk '{printf "%-34s hits %6d  queries %6d\n", $1, $2, $3; H += $2; Q += $3} END {printf "%-34s hits %6d  queries %6d  (%.0f%%)\n", "all replicas", H, Q, (Q ? 100 * H / Q : 0)}'
CMD
}

s30_epp_has_prefix_scorer() { g_helm get values vllm-sim -n "$GPU_B_NS_POOL" -o yaml 2>/dev/null | grep -q 'prefix-cache-scorer'; }
s30_epp_ready() { [ "$(kubectl -n "$GPU_B_NS_POOL" get deployment vllm-sim-epp -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]; }
S30_RATIO=0
s30_measure() {
  local bh bq ah aq
  gpu_b_pf_up all || { gpu_b_pf_down; return 1; }
  g_wait 60 gpu_b_ask_ok
  read -r bh bq <<EOF
$(gpu_b_counts)
EOF
  gpu_b_send "c$(date +%s)$RANDOM"
  read -r ah aq <<EOF
$(gpu_b_counts)
EOF
  gpu_b_pf_down
  S30_RATIO=$(s30_ratio "$bh" "$bq" "$ah" "$aq")
  [ "$S30_RATIO" -ge 85 ]
}
s30_ratio_ok() { [ "$S30_RATIO" -ge 85 ]; }

s30_check() {
  if s30_epp_has_prefix_scorer; then
    kubectl rollout status deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --timeout=120s >/dev/null 2>&1
    sleep 5
  fi
  g_check 'the endpoint picker is ready' s30_epp_ready
  # The share of hits over one run of the script varies by a few points. When the fix is
  # plainly in place and the run misses the bar, one more run with a fresh tag decides.
  if ! s30_measure && s30_epp_has_prefix_scorer; then s30_measure; fi
  g_check "the prompt script hits the prefix cache for ${S30_RATIO} percent of its queries (at least 85 percent)" s30_ratio_ok
  g_check_result
}

s30_reset() {
  local d; d=$(gpu_b_dir)
  gpu_b_pf_down
  g_helm upgrade vllm-sim "$(gpu_b_chart)" -n "$GPU_B_NS_POOL" -f "$d/epp-values.yaml" --wait --timeout 5m || return 1
  kubectl scale deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --replicas=1
  kubectl rollout status deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --timeout=180s
  return 0
}

# ====================================================================================
# Scenario 31: the picker at zero under FailClose
# ====================================================================================

s31_prep() { gpu_b_stack_prep; }

s31_closed() { [ "$(gpu_b_fma)" = false ]; }
s31_opened() { [ "$(gpu_b_fma)" = true ]; }
s31_gets_500() { [ "$(gpu_b_ask)" = 500 ]; }

s31_restart_istiod() {
  kubectl rollout restart deployment/istiod -n "$GPU_B_NS_ISTIO" || return 1
  kubectl rollout status deployment/istiod -n "$GPU_B_NS_ISTIO" --timeout=180s
}

s31_inject() {
  local t0=$SECONDS tries=0 rc
  kubectl patch inferencepool vllm-sim -n "$GPU_B_NS_POOL" --type merge -p '{"spec":{"endpointPickerRef":{"failureMode":"FailClose"}}}' || return 1
  g_wait 20 s31_closed
  while ! s31_closed; do
    echo "failure_mode_allow reads: $(gpu_b_fma)"
    [ "$tries" -ge 2 ] && return 1
    [ $((SECONDS - t0)) -ge 200 ] && return 1
    tries=$((tries + 1))
    s31_restart_istiod || return 1
    g_wait 75 s31_closed
  done
  echo "the gateway runs FailClose; istiod restarts needed: $tries"
  kubectl scale deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --replicas=0 || return 1
  kubectl wait --for=delete pod -l llm-d-router-gateway=vllm-sim-epp -n "$GPU_B_NS_POOL" --timeout=120s || return 1
  gpu_b_pf_up gw || { gpu_b_pf_down; return 1; }
  g_wait 40 s31_gets_500; rc=$?
  gpu_b_pf_down
  return "$rc"
}

s31_symptom() {
  g_say "Every request through the inference gateway returns 500 within milliseconds, while the model server Pods are Ready."
  g_run <<'CMD'
kubectl -n g-s30-pool get pods -l app=vllm-sim
kubectl -n g-s30-igw port-forward svc/gateway-istio 18080:80 >/dev/null 2>&1 </dev/null & pf=$!
sleep 3
for i in 1 2 3; do curl -s -o /dev/null -m 15 -w '%{http_code} in %{time_total}s\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done
kill $pf
CMD
}

s31_epp_ready() { [ "$(kubectl -n "$GPU_B_NS_POOL" get deployment vllm-sim-epp -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]; }
s31_three_ok() {
  local i
  gpu_b_pf_up gw || { gpu_b_pf_down; return 1; }
  for i in 1 2 3; do
    gpu_b_ask_ok || { gpu_b_pf_down; return 1; }
  done
  gpu_b_pf_down
}
s31_check() {
  local want
  want=$(kubectl -n "$GPU_B_NS_POOL" get deployment vllm-sim-epp -o jsonpath='{.spec.replicas}' 2>/dev/null)
  if [ "${want:-0}" -ge 1 ] 2>/dev/null; then g_wait 120 s31_epp_ready; fi
  g_check 'the endpoint picker Deployment has 1 ready replica' s31_epp_ready
  g_check 'three requests through the gateway return 200' s31_three_ok
  g_check_result
}

s31_reset() {
  local tries=0
  gpu_b_pf_down
  kubectl patch inferencepool vllm-sim -n "$GPU_B_NS_POOL" --type merge -p '{"spec":{"endpointPickerRef":{"failureMode":"FailOpen"}}}' || return 1
  kubectl scale deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --replicas=1 || return 1
  kubectl rollout status deployment/vllm-sim-epp -n "$GPU_B_NS_POOL" --timeout=180s || return 1
  g_wait 30 s31_opened
  while ! s31_opened; do
    echo "failure_mode_allow reads: $(gpu_b_fma)"
    [ "$tries" -ge 3 ] && return 1
    tries=$((tries + 1))
    s31_restart_istiod || return 1
    g_wait 75 s31_opened
  done
  gpu_b_pf_up gw || { gpu_b_pf_down; return 1; }
  g_wait 60 gpu_b_ask_ok; local rc=$?
  gpu_b_pf_down
  return "$rc"
}
