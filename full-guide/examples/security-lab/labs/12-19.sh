#!/usr/bin/env bash
# Chapter 12.19: planning an LLM serving fleet, capacity, cost and the P/D
# network. Tier A (kind).
#
# What it shows. A concurrency sweep against two simulated engines side by
# side, one fed only short prompts and one fed a stated token-length mix, and
# the knee of each. Then a capacity script (standard library, no cluster, run
# in a pinned python image with no network) with its unit tests: GPUs per
# replica, a planning rate from the sweep and an SLO, replicas for a forecast
# peak, N+1 and zone-loss headroom when a replica is a whole node, headroom per
# region, SLO-met tokens per dollar across GPU classes, a reserved base and
# burst, a commitment break-even, the cost of a spot interruption, and a
# build-against-API break-even. Last, a prefill/decode run on the simulator:
# KV bytes per request, a link speed, and the time to first token split into
# the prefill and the transfer.
#
# The engine is llm-d-inference-sim v1.1.0. Its latencies are CONFIGURED (2 ms
# per prompt token, 25 ms per output token and a load factor of 1.5 for the
# sweeps; 0.1 ms per prompt token for the P/D run), not measured on any model
# or accelerator. The shape of a knee is real queueing; its absolute numbers do
# not transfer. GPU prices and GPU throughput are CITED with their dates in
# this script and were not measured here. Nothing is run on a GPU.
#
# What it creates. Nothing outside the cluster it is given. It refuses to run
# unless the kubectl context starts with kind-, and it creates one namespace,
# p12-19-fleet, labelled restricted for enforce, audit and warn. Nothing needs
# more than restricted, so there is no exception. The namespace has a
# default-deny NetworkPolicy, one allow for DNS and one allow each for k6 and
# Prometheus to reach the engines, and a Pod outside those allows is shown to
# get no answer from an engine. It runs five engines, one Prometheus and k6
# Jobs, all with the guide's baseline, and one python container outside the
# cluster (docker run, no network, read-only, non-root). It deletes the
# namespace at the end. Nothing here reaches a cloud.
#
# The capacity script and its tests are in examples/inference-fleet (standard
# library); its tensor-parallel rule is examples/serving-calc/serving_calc.py
# from 12.17, copied next to it.
# Tools. kind and kubectl come from the harness or the reader. The engines,
# k6, Prometheus and python are third-party images pinned by digest. Needs
# docker, jq, awk and envsubst. The one deliberate failure is labelled.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p12-19-fleet
SIM_IMAGE=ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
PY_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim, index digest
export NS SIM_IMAGE K6_IMAGE PROM_IMAGE

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
SCRIPT_T0=$(date +%s)
for t in kubectl jq envsubst awk; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
work=$(mktemp -d) && cd "$work" || exit 1
have_ns=0
cleanup() {
  if [ "$have_ns" = 1 ]; then kubectl delete ns "$NS" --wait=false >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## step 1: the cluster is a kind cluster, and one restricted namespace with default-deny'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx" ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kubectl get ns "$NS" >/dev/null 2>&1; then echo "refusing to run: namespace $NS exists" >&2; exit 2; fi
echo
cat >namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p12-19-fleet
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/audit-version: latest, pod-security.kubernetes.io/warn: restricted, pod-security.kubernetes.io/warn-version: latest}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-19-fleet}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-19-fleet}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-to-engines, namespace: p12-19-fleet}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
  policyTypes: ["Egress"]
  egress: [{to: [{podSelector: {matchLabels: {app: sim}}}], ports: [{protocol: TCP, port: 8000}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: engines-from-clients, namespace: p12-19-fleet}
spec:
  podSelector: {matchLabels: {app: sim}}
  policyTypes: ["Ingress"]
  ingress: [{from: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}}], ports: [{protocol: TCP, port: 8000}]}]
YAML
have_ns=1
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
CMD

# The capacity script and its tests are in examples/inference-fleet. The lab
# copies them, so the container below mounts a directory it owns read-only.
mkdir cap && cp "$REPO"/full-guide/examples/inference-fleet/*.py "$REPO"/full-guide/examples/serving-calc/serving_calc.py cap/ || { echo "not in the repository: $REPO" >&2; exit 2; }
chmod -R a+rX cap

# The k6 script. MODE closed: VUS virtual users, each waiting for its last answer,
# for DURATION. MIXNAME short draws every request from the chat class; mix draws
# from three classes (a stated synthetic distribution, below). MODE pd: for three
# prompt lengths, three requests each: one hop to the prefill engine, then one to
# each decode engine with the transfer parameters the prefill engine returned.
cat >load.js <<'JS'
import http from 'k6/http';

const mode = __ENV.MODE;
const secs = parseInt(__ENV.DURATION || '50', 10);
const params = { headers: { 'Content-Type': 'application/json' } };
// The token-length mix: share, prompt words (one word is one token in the
// simulator's tokenizer), output tokens. Uniform within each range.
const CLASSES = {
  short: [{ p: 1.0, inn: [20, 100], out: [16, 64] }],
  mix: [{ p: 0.75, inn: [20, 100], out: [16, 64] },
        { p: 0.22, inn: [400, 1200], out: [64, 192] },
        { p: 0.03, inn: [2500, 3500], out: [32, 128] }],
}[__ENV.MIXNAME || 'short'];

// A small seeded generator, so the same run draws the same lengths.
function rng(seed) {
  let a = seed >>> 0;
  return () => { a = (a + 0x6D2B79F5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
}
let rnd;
const between = (lo, hi) => lo + Math.floor(rnd() * (hi - lo + 1));
const words = (n, tag) => `${tag} ` + Array.from({ length: n }, (_, i) => 'w' + i).join(' ');
function post(target, body) {
  return http.post(`http://${target}:8000/v1/chat/completions`, JSON.stringify({ model: 'chat-sim', ...body }), params);
}

const scenarios = {};
if (mode === 'closed') scenarios.closed = { executor: 'constant-vus', vus: parseInt(__ENV.VUS, 10), duration: `${secs}s`, exec: 'closed' };
if (mode === 'pd') scenarios.pd = { executor: 'per-vu-iterations', vus: 1, iterations: 1, maxDuration: '280s', exec: 'pd' };
export const options = { scenarios, thresholds: { http_req_failed: ['rate<0.01'] }, summaryTrendStats: ['avg', 'p(95)', 'max'] };

export function closed() {
  rnd = rnd || rng(1000 + __VU);
  let u = rnd(), c = CLASSES[0];
  for (const k of CLASSES) { if (u < k.p) { c = k; break; } u -= k.p; }
  const n = between(...c.inn), out = between(...c.out);
  post(__ENV.TARGET, { max_tokens: out, min_tokens: out, messages: [{ role: 'user', content: words(n, `${__ENV.RUN}u${__VU}x${__ITER}`) }] });
}

export function pd() {
  for (const n of [100, 1000, 3000]) {
    for (let rep = 0; rep < 3; rep++) {
      const prompt = [{ role: 'user', content: words(n, `${__ENV.RUN}n${n}r${rep}`) }];
      const a = post(__ENV.TARGET_P, { max_tokens: 1, kv_transfer_params: { do_remote_decode: true }, messages: prompt });
      const kv = a.json().kv_transfer_params;
      const f = post(__ENV.TARGET_D1, { max_tokens: 1, kv_transfer_params: kv, messages: prompt });
      const s = post(__ENV.TARGET_D2, { max_tokens: 1, kv_transfer_params: kv, messages: prompt });
      console.log(`PD n=${n} prefill_ms=${a.timings.duration.toFixed(0)} fast_ms=${f.timings.duration.toFixed(0)} slow_ms=${s.timings.duration.toFixed(0)} codes=${a.status}/${f.status}/${s.status}`);
    }
  }
}

export function handleSummary(data) {
  if (mode !== 'closed') return {};
  const it = data.metrics.iterations.values;
  return { stdout: `LOAD mix=${__ENV.MIXNAME} vus=${__ENV.VUS} completed=${it.count} failed=${data.metrics.http_req_failed.values.passes}\n` };
}
JS
cat >k6-job.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: k6, namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata: {name: "k6-${RUN}", namespace: p12-19-fleet}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 400
  template:
    metadata: {labels: {app: k6}}
    spec:
      restartPolicy: Never
      serviceAccountName: k6
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 12345, runAsGroup: 12345, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: k6
          image: ${K6_IMAGE}
          args: ["run", "--quiet", "/scripts/load.js"]
          env:
            - {name: MODE, value: "${MODE}"}
            - {name: MIXNAME, value: "${MIXNAME}"}
            - {name: VUS, value: "${VUS}"}
            - {name: DURATION, value: "${DURATION}"}
            - {name: TARGET, value: "${TARGET}"}
            - {name: TARGET_P, value: "${TARGET_P}"}
            - {name: TARGET_D1, value: "${TARGET_D1}"}
            - {name: TARGET_D2, value: "${TARGET_D2}"}
            - {name: RUN, value: "${RUN}"}
            - {name: K6_NO_USAGE_REPORT, value: "true"}
            - {name: HOME, value: /tmp}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: scripts, configMap: {name: k6-script}}, {name: tmp, emptyDir: {}}]
YAML

# One engine template. XFER is the KV transfer time per prompt token (P/D decode
# engines only), PREFILL the prefill time per prompt token.
cat >sim.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: "${NAME}", namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: "${NAME}", namespace: p12-19-fleet}
spec:
  replicas: 1
  selector: {matchLabels: {app: sim, sim: "${NAME}"}}
  template:
    metadata: {labels: {app: sim, sim: "${NAME}"}}
    spec:
      serviceAccountName: ${NAME}
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: engine
          image: ${SIM_IMAGE}
          args: [--model=chat-sim, --port=8000, --max-num-seqs=4, --max-model-len=4096, --latency-calculator=per-token, --prefill-overhead=30ms, "--prefill-time-per-token=${PREFILL}", --inter-token-latency=25ms, --time-factor-under-load=1.5, "--kv-cache-transfer-time-per-token=${XFER}", --enable-kvcache, --kv-cache-size=2048, --block-size=16]
          env: [{name: POD_IP, valueFrom: {fieldRef: {fieldPath: status.podIP}}}]
          ports: [{containerPort: 8000, name: http}]
          readinessProbe: {httpGet: {path: /health/ready, port: 8000}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 128Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: "${NAME}", namespace: p12-19-fleet}
spec: {selector: {app: sim, sim: "${NAME}"}, ports: [{port: 8000, name: http}]}
YAML
cat >prometheus.yml <<'YAML'
global: {scrape_interval: 1s, evaluation_interval: 1s}
scrape_configs:
  - job_name: sim-short
    static_configs: [{targets: ["sim-short:8000"]}]
  - job_name: sim-mix
    static_configs: [{targets: ["sim-mix:8000"]}]
  - job_name: sim-d25
    static_configs: [{targets: ["sim-d25:8000"]}]
YAML
cat >prom.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p12-19-fleet}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p12-19-fleet}
spec:
  replicas: 1
  selector: {matchLabels: {app: prom}}
  template:
    metadata: {labels: {app: prom}}
    spec:
      serviceAccountName: prom
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: prometheus
          image: ${PROM_IMAGE}
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/data", "--storage.tsdb.retention.time=1h"]
          ports: [{containerPort: 9090}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9090}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 256Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: config, mountPath: /etc/prometheus, readOnly: true}, {name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: config, configMap: {name: prom-config}}, {name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
YAML

# prom_q QUERY: the first value of an instant query, or nothing.
prom_q() {
  kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data "query=$1" http://localhost:9090/api/v1/query 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty'
}
# pq0 QUERY: the same, but 0 when there is no value, so a column never goes missing.
pq0() { local v; v=$(prom_q "$1"); echo "${v:-0}"; }
k6start() {
  export RUN=$1 MODE=$2 VUS=${3:-1} DURATION=${4:-50s} TARGET=${5:-x} MIXNAME=${6:-short} TARGET_P=${7:-x} TARGET_D1=${8:-x} TARGET_D2=${9:-x}
  envsubst '$RUN $MODE $VUS $DURATION $TARGET $MIXNAME $TARGET_P $TARGET_D1 $TARGET_D2 $K6_IMAGE' <k6-job.yaml | kubectl apply -f - >/dev/null
  local i
  for i in $(seq 1 90); do
    [ "$(kubectl -n "$NS" get pod -l "job-name=k6-$RUN" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ] && break
    sleep 1
  done
  T0=$(date +%s)
}
k6finish() {
  local i
  for i in $(seq 1 300); do
    [ -n "$(kubectl -n "$NS" get "job/k6-$1" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null)" ] && break
    sleep 1
  done
  kubectl -n "$NS" logs "job/k6-$1" >"$1.log" 2>&1
  EXIT=$(kubectl -n "$NS" get pod -l "job-name=k6-$1" -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.exitCode}')
}

NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}')
docker pull -q "$PY_IMAGE" >/dev/null 2>&1
MEMS=

echo '## step 2: five simulated engines and one Prometheus'
# sim-short and sim-mix take the sweeps. sim-p, sim-d25 and sim-d5 are the P/D run.
# The decode engines' transfer time per token comes from the capacity script
# (the pd command, in step 9), so this step starts only the sweep engines, and
# step 9 starts the rest.
run <<'CMD'
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml
kubectl -n "$NS" create configmap k6-script --from-file=load.js
for n in sim-short sim-mix; do NAME=$n PREFILL=2ms XFER=0s envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment; done
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep deployment
for d in sim-short sim-mix prom; do kubectl -n "$NS" rollout status deploy/$d --timeout=240s; done
CMD
check "the engines and Prometheus are ready" kubectl -n "$NS" wait --for=condition=Ready pod -l 'app in (sim,prom)' --timeout=60s
run <<'CMD'
kubectl -n "$NS" get deploy sim-mix -o jsonpath='{.spec.template.spec.containers[0].args}' | jq -c .
CMD

# The control working: a Pod without the allowed labels asks an engine for its
# readiness page and gets no answer, while the Prometheus Pod gets one. The
# first request below is the deliberate failure of this step. The intruder Pod
# is restricted too, and uses the Prometheus image only for its wget.
cat >intruder.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: intruder, namespace: p12-19-fleet, labels: {app: intruder}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: intruder
      image: ${PROM_IMAGE}
      command: ["sh", "-c", "if wget -q -T 5 -O /dev/null http://sim-short:8000/health/ready; then echo 'reached sim-short:8000'; else echo 'no answer from sim-short:8000 in 5 s'; fi"]
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
run <<'CMD'
echo "a Pod labelled app=intruder, which no allow rule names (deliberate: this request must get no answer):"
envsubst '$PROM_IMAGE' <intruder.yaml | kubectl apply -f -
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/intruder --timeout=90s
kubectl -n "$NS" logs intruder
echo "the Prometheus Pod, labelled app=prom, which clients-to-engines and engines-from-clients name:"
kubectl -n "$NS" exec deploy/prom -- sh -c "if wget -q -T 5 -O /dev/null http://sim-short:8000/health/ready; then echo 'reached sim-short:8000'; else echo 'no answer from sim-short:8000 in 5 s'; fi"
CMD
check "a Pod without the allowed labels gets no answer from an engine" bash -c "kubectl -n $NS logs intruder | grep -q 'no answer'"
check "the Prometheus Pod reaches the same engine" bash -c "kubectl -n $NS exec deploy/prom -- sh -c 'wget -q -T 5 -O /dev/null http://sim-short:8000/health/ready'"
kubectl -n "$NS" delete pod intruder --wait=false >/dev/null 2>&1

echo '## step 3: the token-length mix, and the one-request check that prefill follows prompt length'
run <<'CMD'
sed -n '/^const CLASSES/,/^}\[__ENV/p' load.js
CMD
ask() { # ask ENGINE WORDS: one request, the prompt words and the answer's time
  local body s e
  body=$(jq -nc --argjson n "$2" '{model:"chat-sim",max_tokens:1,min_tokens:1,messages:[{role:"user",content:("t" + (now|tostring) + " " + ([range(0;$n)|"w\(.)"]|join(" ")))}]}')
  s=$(date +%s%N)
  kubectl -n "$NS" exec -i deploy/prom -- wget -qO- --header 'Content-Type: application/json' --post-data "$body" "http://$1:8000/v1/chat/completions" >/dev/null 2>&1
  e=$(date +%s%N)
  echo "$2 words: $(( (e - s) / 1000000 )) ms"
}
run <<'CMD'
for n in 10 100 1000 3000; do ask sim-short $n; done
echo "configured: 30 ms + 2 ms per prompt token, and one output token adds no decode time"
CMD

echo '## step 4: a closed sweep, 1 to 8 users, on both engines at the same time'
# Per point: both k6 Jobs run 50 s; the script reads the engines' own histograms
# over a 30 s window that ends 45 s after the second Job started.
: >sweep-short.tsv; : >sweep-mix.tsv
sweep_point() {
  local c=$1 j q w=30
  k6start "s$c" closed "$c" 50s sim-short short
  k6start "m$c" closed "$c" 50s sim-mix mix
  while [ $(( $(date +%s) - T0 )) -lt 45 ]; do sleep 1; done
  for j in short mix; do
    q="{job=\"sim-$j\"}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$c" \
      "$(pq0 "sum(increase(vllm:request_success_total${q}[${w}s])) / $w")" \
      "$(pq0 "histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket${q}[${w}s])))")" \
      "$(pq0 "increase(vllm:generation_tokens_total${q}[${w}s]) / $w")" \
      "$(pq0 "avg_over_time(vllm:num_requests_running${q}[${w}s])")" \
      "$(pq0 "avg_over_time(vllm:num_requests_waiting${q}[${w}s])")" \
      "$(pq0 "max_over_time(vllm:kv_cache_usage_perc${q}[${w}s])")" >>"sweep-$j.tsv"
  done
  MEMS="$MEMS c=$c:$(docker stats --no-stream --format '{{.MemUsage}}' "$NODE" | cut -d/ -f1)"
  k6finish "s$c"; k6finish "m$c"
  echo "c=$c: $(grep '^LOAD' "s$c.log") | $(grep '^LOAD' "m$c.log")"
}
run <<'CMD'
for c in 1 2 4 8; do sweep_point $c; done
CMD
for j in short mix; do { echo 'c thr ttft_p95_s tok_s running waiting kv'; cat "sweep-$j.tsv"; } >t && mv t "sweep-$j.tsv"; done
cp sweep-short.tsv sweep-mix.tsv cap/ && chmod a+r cap/*.tsv

echo '## step 5: the sweeps side by side, and the knee of each'
run <<'CMD'
paste sweep-short.tsv sweep-mix.tsv | awk -F'\t' 'NR==1{printf "%4s | %9s %11s %9s | %9s %11s %9s\n","users","short r/s","short TTFT95","short tok/s","mix r/s","mix TTFT95","mix tok/s"; next}
  {printf "%4d | %9.3f %9.2f s %9.1f | %9.3f %9.2f s %9.1f\n",$1,$2,$3,$4,$9,$10,$11}'
CMD
check "no sweep row is empty" awk -F'\t' 'FNR>1 && ($2=="" || $3=="" || $4=="") {bad=1} END{exit bad}' sweep-short.tsv sweep-mix.tsv

echo '## step 6: the capacity script, its tests, and GPUs per replica'
# The script runs in a python container with no network, a read-only root, no
# capabilities and the invoking user, with the files mounted read-only.
PYRUN="docker run --rm --network none --read-only --tmpfs /tmp:rw,noexec,size=16m --cap-drop ALL --security-opt no-new-privileges --pids-limit 64 --memory 128m --user $(id -u):$(id -g) -e PYTHONDONTWRITEBYTECODE=1 -e PYTHONPATH=/cap -v $work/cap:/cap:ro -w /cap $PY_IMAGE"
export PYRUN
run <<'CMD'
wc -l cap/fleet.py cap/test_fleet.py cap/serving_calc.py
$PYRUN python -m unittest -v test_fleet 2>&1 | tail -n 32
CMD
$PYRUN python -m unittest test_fleet >/dev/null 2>&1; TESTS=$?
check "the capacity script's tests pass" test "$TESTS" = 0
echo 'The rule, in one line: the smallest valid tensor-parallel degree, one that keeps weights plus KV cache per GPU within 90 percent of GPU memory. Valid means it divides the attention heads, and divides the KV heads or is a multiple of them. 12.17 derives it.'
echo
# Model facts, from the model cards' config.json: Qwen2.5-7B-Instruct has 28 layers and 4 KV
# heads (12.13); Qwen2.5-32B-Instruct has 64 layers, 8 KV heads, hidden size 5120 over 40
# heads (head size 128), 32,763,876,352 BF16 parameters. KV bytes per token = 2 x layers x
# KV heads x 128 x 2 = 57,344 and 262,144.
run <<'CMD'
echo "7B, 64 sequences of 2,048 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 7615616512 --bytes-per-param 2 --kv-bytes-per-token 57344 --attention-heads 28 --kv-heads 4 --tokens-in-flight 131072 --gpu-gib 80 --usable 0.9
echo "32B, 64 sequences of 4,096 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 32763876352 --bytes-per-param 2 --kv-bytes-per-token 262144 --attention-heads 40 --kv-heads 8 --tokens-in-flight 262144 --gpu-gib 80 --usable 0.9
echo "32B, 32 sequences of 32,768 tokens, 80 GiB GPUs:"; $PYRUN python fleet.py gpus --params 32763876352 --bytes-per-param 2 --kv-bytes-per-token 262144 --attention-heads 40 --kv-heads 8 --tokens-in-flight 1048576 --gpu-gib 80 --usable 0.9
CMD

echo '## step 7: a planning rate from each sweep, replicas for a forecast peak, N+1 and zone loss'
SLO=2.5
run <<'CMD'
echo "SLO: TTFT p95 at most $SLO s. Forecast peak: 12 requests per second."
echo "short prompts only:"; $PYRUN python fleet.py plan --sweep sweep-short.tsv --slo-ttft-s $SLO --peak-rps 12
echo "the mix:";            $PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s $SLO --peak-rps 12
echo "an SLO nothing meets (deliberate: the script must refuse):"; $PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s 0.1 --peak-rps 12
CMD
PLAN_MIX=$($PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s $SLO --peak-rps 12)
REPL=$(echo "$PLAN_MIX" | sed -n 's/.*replicas for [0-9.]* requests\/s: \([0-9]*\).*/\1/p'); REPL=${REPL:-0}
PLAN_TTFT=$(echo "$PLAN_MIX" | sed -n 's/.*TTFT p95 \([0-9.]*\) s (SLO.*/\1/p')
FACTOR=$(echo "$PLAN_MIX" | sed -n 's/.*SLO factor \([0-9.]*\);.*/\1/p')
check "the mix has a planning point" test -n "$FACTOR"
check "the script refuses an SLO nothing meets" bash -c "$PYRUN python fleet.py plan --sweep sweep-mix.tsv --slo-ttft-s 0.1 --peak-rps 12 | grep -q refuse"
run <<'CMD'
echo "$REPL replicas of the 7B model (1 GPU each, 8 per node), 3 zones:"; $PYRUN python fleet.py zones --replicas $REPL --gpus-per-replica 1 --gpus-per-node 8 --zones 3
echo "9 replicas of the 32B model at 32,768 tokens (8 GPUs each, a whole node), 3 zones:"; $PYRUN python fleet.py zones --replicas 9 --gpus-per-replica 8 --gpus-per-node 8 --zones 3
CMD

echo '## step 8: headroom per region, cost, reserved and burst, spot, and build against API'
# Cited, dated 2026-12-16, each read from the page named:
#  Azure Retail Prices API, region westus, Virtual Machines, USD per hour for one 8-GPU VM
#  (https://prices.azure.com/api/retail/prices): ND96isr H100 v5 on demand 127.816, spot 23.620397,
#  1-year reservation 716588 (the whole term), 3-year 1474603; ND96isr H200 v5 on demand 110.24.
#  Lambda on-demand per GPU-hour (https://lambda.com/pricing): H100 SXM 4.89 (1x), GH200 2.59 (1x).
#  NVIDIA TensorRT-LLM performance overview (updated 2025-09-15), Llama 3.1 8B FP8, 1000 in and
#  1000 out, output tokens per second: H100 14,991.62, H200 17,162.49, GH200 16,352.99.
#  Azure P50 round trip (updated 2026-08-20): East US to West US 2 71 ms, East US to West Europe 83 ms.
#  Anthropic API price, Claude Haiku 5.5 (prompts up to 100,000 tokens): 0.10 in, 0.50 out per million.
#  12.14's measured start of its stand-in: 25.330 s to Ready.
run <<'CMD'
echo "per GPU-hour, Azure westus, from the VM prices over 8 GPUs and the reservations over their term hours:"
awk 'BEGIN{printf "  H100 on demand %.3f  spot %.3f  1-year reserved %.3f  3-year reserved %.3f\n  H200 on demand %.3f\n", 127.816/8, 23.620397/8, 716588/8760/8, 1474603/26280/8, 110.24/8}'
echo "regions, a peak of 12 replicas, the mix's planning-point TTFT p95 of $PLAN_TTFT s, East US to West US 2:"
for r in 2 3 4; do $PYRUN python fleet.py regions --peak-replicas 12 --regions $r --ttft-s $PLAN_TTFT --rtt-ms 71; done
CMD
H100_OD=$(awk 'BEGIN{printf "%.4f", 127.816/8}'); H200_OD=$(awk 'BEGIN{printf "%.4f", 110.24/8}')
H100_1Y=$(awk 'BEGIN{printf "%.4f", 716588/8760/8}'); H100_SPOT=$(awk 'BEGIN{printf "%.4f", 23.620397/8}')
export H100_OD H200_OD H100_1Y H100_SPOT FACTOR PLAN_TTFT
run <<'CMD'
echo "SLO factor from the mix sweep: $FACTOR"
echo "SLO-met tokens per dollar across classes (Llama 3.1 8B FP8 throughput, the cited page):"
echo -n "  Azure H100 on demand: "; $PYRUN python fleet.py cost --usd-per-gpu-hour $H100_OD --gpus 1 --tok-s 14991.62 --slo-factor $FACTOR
echo -n "  Azure H200 on demand: "; $PYRUN python fleet.py cost --usd-per-gpu-hour $H200_OD --gpus 1 --tok-s 17162.49 --slo-factor $FACTOR
echo -n "  Lambda H100 SXM:      "; $PYRUN python fleet.py cost --usd-per-gpu-hour 4.89 --gpus 1 --tok-s 14991.62 --slo-factor $FACTOR
echo -n "  Lambda GH200:         "; $PYRUN python fleet.py cost --usd-per-gpu-hour 2.59 --gpus 1 --tok-s 16352.99 --slo-factor $FACTOR
echo "a day of 20 h at 2 replicas and 4 h at 6, Azure H100, 1 GPU each:"
$PYRUN python fleet.py reserve --profile 20:2,4:6 --gpus-per-replica 1 --on-demand $H100_OD --reserved $H100_1Y
echo "a day of 2 h at 4 replicas (a short peak only):"
$PYRUN python fleet.py reserve --profile 2:4,22:0 --gpus-per-replica 1 --on-demand $H100_OD --reserved $H100_1Y
CMD
run <<'CMD'
echo "spot, H100 westus; a restart of 25.33 s (12.14's stand-in), then a slow real load of 300 s (an input, not a measurement):"
$PYRUN python fleet.py spot --on-demand $H100_OD --spot $H100_SPOT --restart-s 25.33 --redo-s 30
$PYRUN python fleet.py spot --on-demand $H100_OD --spot $H100_SPOT --restart-s 300 --redo-s 30
echo "build against API: the mix averages about 311 prompt and 61 output tokens a request; one Lambda H100 at 14,991.62 output tokens per second:"
$PYRUN python fleet.py api --gpu-usd-per-hour 4.89 --tok-s 14991.62 --in-tokens 311 --out-tokens 61 --api-in 0.10 --api-out 0.50
CMD

echo '## step 9: prefill and decode apart on the simulator, a latency model'
# KV bytes per token are 57,344 (the 7B model). Two decode links, 25 and 5 Gbit/s at
# 80 percent efficiency (an assumption), and a prefill of 10,000 tokens a second
# (0.1 ms per token, an assumption). The pd command turns those into the
# simulator's kv-cache-transfer-time-per-token.
run <<'CMD'
$PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 25 --efficiency 0.8 --prefill-tok-s 10000
$PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 5 --efficiency 0.8 --prefill-tok-s 10000
awk 'BEGIN{printf "a 3,000-token prompt moves %.0f MiB of KV cache\n", 3000*57344/1048576}'
CMD
X25=$($PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 25 --efficiency 0.8 --prefill-tok-s 10000 | sed -n 's/.*: \([0-9]*\) ns per prompt token.*/\1/p')
X5=$($PYRUN python fleet.py pd --kv-bytes-per-token 57344 --gbit 5 --efficiency 0.8 --prefill-tok-s 10000 | sed -n 's/.*: \([0-9]*\) ns per prompt token.*/\1/p')
run <<'CMD'
NAME=sim-p PREFILL=100us XFER=0s envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
NAME=sim-d25 PREFILL=100us XFER=${X25}ns envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
NAME=sim-d5 PREFILL=100us XFER=${X5}ns envsubst '$NAME $PREFILL $XFER $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep deployment
for d in sim-p sim-d25 sim-d5; do kubectl -n "$NS" rollout status deploy/$d --timeout=240s; done
CMD
run <<'CMD'
k6start pd pd 1 280s x short sim-p sim-d25 sim-d5
k6finish pd
sed -n 's/.*msg="\(PD [^"]*\)".*/\1/p' pd.log
CMD
sed -n 's/.*msg="PD n=\([0-9]*\) prefill_ms=\([0-9]*\) fast_ms=\([0-9]*\) slow_ms=\([0-9]*\) codes=200\/200\/200".*/\1 \2 \3 \4/p' pd.log >pd.txt
run <<'CMD'
awk '{n[$1]++; p[$1]+=$2; f[$1]+=$3; s[$1]+=$4}
  END{printf "%6s %12s %16s %16s %20s %20s\n","tokens","prefill ms","transfer 25G ms","transfer 5G ms","TTFT split 25G","TTFT split 5G";
      for (k in n) printf "%6d %12.0f %16.0f %16.0f %12.0f + %4.0f ms %12.0f + %4.0f ms\n",k,p[k]/n[k],f[k]/n[k],s[k]/n[k],p[k]/n[k],f[k]/n[k],p[k]/n[k],s[k]/n[k]}' pd.txt | sort -n
CMD
check "every P/D request returned 200 on all three hops" test "$(wc -l <pd.txt | tr -d ' ')" = 9
check "the 5 Gbit/s transfer takes more than 3 times as long as the 25 Gbit/s one at 3,000 tokens" awk '$1==3000 && $4 > 3*$3 {ok=1} END{exit !ok}' pd.txt
echo
run <<'CMD'
kubectl -n "$NS" exec deploy/prom -- wget -qO- http://sim-d25:8000/metrics | grep -E '^vllm:prompt_tokens_by_source_total'
CMD
check "the decode engine counts prompt tokens by source external_kv_transfer" bash -c "kubectl -n $NS exec deploy/prom -- wget -qO- http://sim-d25:8000/metrics | grep 'source=\"external_kv_transfer\"' | grep -v ' 0\$'"

echo '## step 10: the SGLang CPU step, checked first'
run <<'CMD'
echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')"
echo "AMX flags: $(grep -o 'amx[a-z_0-9]*' /proc/cpuinfo | sort -u | tr '\n' ' ')"
if grep -q amx_tile /proc/cpuinfo 2>/dev/null; then echo "AMX present: the SGLang CPU step could run here"; else echo "no AMX: SGLang's CPU backend is not run"; fi
CMD

echo '## step 11: the footprint, with every workload of the lab still running'
run <<'CMD'
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
echo "node container memory at 45 s into each sweep point (both k6 Jobs and both engines busy):$MEMS"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo 'no PSI on this host'; fi
CMD

echo '## step 12: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo "script run time: $(( $(date +%s) - SCRIPT_T0 )) s"
echo '## done'
exit $((FAILS > 0))
