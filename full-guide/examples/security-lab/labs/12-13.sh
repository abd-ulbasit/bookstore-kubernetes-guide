#!/usr/bin/env bash
# Chapter 12.13: operating an inference engine, its metrics and its load tests.
# Tier A (kind).
#
# What it shows. The NetworkPolicies at work (a Pod with no allow rule is
# timed out, and so is a Pod labelled like k6 when it asks for anything but an
# engine), then a simulated vLLM server under a closed-model concurrency sweep:
# the queue that forms when concurrency passes max-num-seqs (num_requests_waiting
# against num_requests_running), KV-cache usage under the sweep, the knee from
# the sweep, Little's law as a check on the numbers, prefix-cache hit counters
# rising for a repeated prompt, a CI baseline gate that fails on a deliberately
# slower configuration, and a multi-window burn-rate alert on time to first token.
#
# The engine is llm-d-inference-sim v1.1.0, which imitates vLLM's HTTP API and
# metric names. Its latencies are CONFIGURED (prefill 30 ms plus 2 ms per
# uncached prompt token, 25 ms per output token, a load factor of 1.5), not
# measured on any model or accelerator. The lab teaches the method and the
# metric names; it says nothing about the speed of a real model.
#
# What it creates. Nothing outside the cluster it is given. It refuses to run
# unless the kubectl context starts with kind-, and it creates one namespace,
# p12-13-infer, labelled restricted for enforce, audit and warn. Nothing needs
# more than restricted, so there is no exception. The namespace has a
# default-deny NetworkPolicy, one allow for DNS and an allow for each connection
# a step needs (k6 to the simulators, Prometheus to the simulators). It runs
# four workloads with the guide's baseline (and, for step 3b only, two probe Pods): two simulators (sim-a, the baseline
# configuration, and sim-b, deliberately slower), one Prometheus, and k6 (a Job
# per run). It deletes the namespace at the end. Nothing here reaches a cloud.
#
# Tools. kind and kubectl come from the harness or the reader. The simulator,
# k6 and Prometheus are third-party images pinned by digest. Needs docker (only
# for the footprint in step 12), jq, awk and envsubst.
#
# The step that shows a failure is labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p12-13-infer
SIM_IMAGE=ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
export NS SIM_IMAGE K6_IMAGE PROM_IMAGE

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl jq envsubst awk; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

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
  name: p12-13-infer
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-13-infer}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-13-infer}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-to-engines, namespace: p12-13-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchLabels: {app: sim}}}]
      ports: [{protocol: TCP, port: 8000}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: engines-from-clients, namespace: p12-13-infer}
spec:
  podSelector: {matchLabels: {app: sim}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
      ports: [{protocol: TCP, port: 8000}]
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
kubectl -n "$NS" get networkpolicy
CMD
have_ns=1

echo '## step 2: two simulated engines with a low max-num-seqs, and one Prometheus'
# One template, two Deployments. sim-a is the baseline configuration. sim-b is the
# same engine with a slower decode (45 ms per output token instead of 25 ms), the
# "regression" that step 9 gates on. max-num-seqs is 4, so the engine runs four
# requests at a time and queues the rest. kv-cache-size is 64 blocks of 16 tokens.
cat >sim.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: "${NAME}", namespace: p12-13-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: "${NAME}", namespace: p12-13-infer}
spec:
  replicas: 1
  selector: {matchLabels: {app: sim, sim: "${NAME}"}}
  template:
    metadata: {labels: {app: sim, sim: "${NAME}"}}
    spec:
      serviceAccountName: ${NAME}
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: engine
          image: ${SIM_IMAGE}
          args:
            - --model=chat-sim
            - --port=8000
            - --max-num-seqs=4
            - --max-model-len=1024
            - --latency-calculator=per-token
            - --prefill-overhead=30ms
            - --prefill-time-per-token=2ms
            - --inter-token-latency=${ITL}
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
metadata: {name: "${NAME}", namespace: p12-13-infer}
spec:
  selector: {app: sim, sim: "${NAME}"}
  ports: [{port: 8000, name: http}]
YAML
# The rules are the SLI block that 12.14 copies. The burn-rate alert follows
# 06.07: one recording rule per window, `and` across a long and a short window,
# no `for:`. The lab compresses the windows (1 m and 5 s) so the alert can be
# seen in a minute. The objective is 95% of requests with a first token within
# 0.5 s, so the budget is 0.05, and 14.4 x 0.05 = 0.72.
cat >rules.yml <<'YAML'
groups:
  - name: llm-sli
    rules:
      - record: llm:ttft_bad:ratio_rate1m
        expr: |
          1 - sum by (job) (rate(vllm:time_to_first_token_seconds_bucket{le="0.5"}[1m]))
              / sum by (job) (rate(vllm:time_to_first_token_seconds_count[1m]))
      - record: llm:ttft_bad:ratio_rate5s
        expr: |
          1 - sum by (job) (rate(vllm:time_to_first_token_seconds_bucket{le="0.5"}[5s]))
              / sum by (job) (rate(vllm:time_to_first_token_seconds_count[5s]))
      - record: llm:ttft:p95_30s
        expr: |
          histogram_quantile(0.95, sum by (job, le) (rate(vllm:time_to_first_token_seconds_bucket[30s])))
      - record: llm:itl:mean_30s
        expr: |
          sum by (job) (rate(vllm:inter_token_latency_seconds_sum[30s]))
          / sum by (job) (rate(vllm:inter_token_latency_seconds_count[30s]))
      - record: llm:tokens_per_second:rate30s
        expr: sum by (job) (rate(vllm:generation_tokens_total[30s]))
      - record: llm:prefix_cache_hit:ratio_rate30s
        expr: |
          sum by (job) (rate(vllm:prefix_cache_hits_total[30s]))
          / sum by (job) (rate(vllm:prefix_cache_queries_total[30s]))
  - name: llm-alerts
    rules:
      - alert: LLMTTFTBudgetBurnPage
        expr: |
          llm:ttft_bad:ratio_rate1m > (14.4 * 0.05)
          and llm:ttft_bad:ratio_rate5s > (14.4 * 0.05)
        labels: {severity: page}
YAML
# A [5s] range window needs at least two samples, so the scrape interval must be
# 2 s or less. The lab scrapes every 1 s. With a default 15 s scrape the 5 s ratio has
# no value, and the alert never fires.
cat >prometheus.yml <<'YAML'
global: {scrape_interval: 1s, evaluation_interval: 1s}
rule_files: [/etc/prometheus/rules.yml]
scrape_configs:
  - job_name: sim-a
    static_configs: [{targets: ["sim-a:8000"]}]
  - job_name: sim-b
    static_configs: [{targets: ["sim-b:8000"]}]
YAML
cat >prom.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p12-13-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p12-13-infer}
spec:
  replicas: 1
  selector: {matchLabels: {app: prom}}
  template:
    metadata: {labels: {app: prom}}
    spec:
      serviceAccountName: prom
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: prometheus
          image: ${PROM_IMAGE}
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/data", "--storage.tsdb.retention.time=1h"]
          ports: [{containerPort: 9090}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9090}, periodSeconds: 2}
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 256Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: config, configMap: {name: prom-config}}
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
cat prometheus.yml
CMD
run <<'CMD'
cat rules.yml
CMD
run <<'CMD'
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml --from-file=rules.yml
NAME=sim-a ITL=25ms envsubst '$NAME $ITL $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep -E 'deployment|service/'
NAME=sim-b ITL=45ms envsubst '$NAME $ITL $SIM_IMAGE' <sim.yaml | kubectl apply -f - | grep -E 'deployment|service/'
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep -E 'deployment|service/'
kubectl -n "$NS" rollout status deploy/sim-a --timeout=240s
kubectl -n "$NS" rollout status deploy/sim-b --timeout=240s
kubectl -n "$NS" rollout status deploy/prom --timeout=240s
CMD
check "the engines and Prometheus are ready" kubectl -n "$NS" wait --for=condition=Ready pod -l 'app in (sim,prom)' --timeout=60s
run <<'CMD'
kubectl -n "$NS" get deploy sim-a -o jsonpath='{.spec.template.spec.containers[0].args}' | jq -c .
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,SIM:.metadata.labels.sim,READY:.status.containerStatuses[0].ready,PHASE:.status.phase
CMD

# prom_q QUERY: the first value of an instant query, or nothing.
prom_q() {
  kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data "query=$1" http://localhost:9090/api/v1/query 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty'
}
# fmt VALUE: a query value with two decimals, NaN as it is, nothing as "none".
fmt() { awk -v v="$1" 'BEGIN{ if (v == "") print "none"; else if (v == "NaN") print "NaN"; else printf "%.2f", v }'; }
# engine NAME PATH: fetch a path from an engine, from inside the Prometheus Pod.
engine() { kubectl -n "$NS" exec deploy/prom -- wget -qO- "http://$1:8000$2" 2>/dev/null; }

echo '## step 3: one request, and the metric names the engine serves'
run <<'CMD'
kubectl -n "$NS" exec deploy/prom -- wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"chat-sim","max_tokens":8,"min_tokens":8,"messages":[{"role":"user","content":"What does a KV cache hold?"}]}' \
  http://sim-a:8000/v1/chat/completions | jq -c '{model, usage: .usage, finish: .choices[0].finish_reason}'
CMD
run <<'CMD'
engine sim-a /metrics | grep -E '^# TYPE vllm:' | sed 's/^# TYPE //' | sort | head -40
CMD
engine sim-a /metrics >metrics0.txt
check "the engine serves the current metric names" bash -c 'for m in num_requests_running num_requests_waiting kv_cache_usage_perc time_to_first_token_seconds inter_token_latency_seconds prefix_cache_hits_total prefix_cache_queries_total; do grep -q "^# TYPE vllm:$m " metrics0.txt || exit 1; done'
run <<'CMD'
echo "gpu_cache_usage_perc series on the engine: $(grep -c gpu_cache_usage_perc metrics0.txt)"
echo "num_requests_waiting_by_reason series on the engine: $(grep -c num_requests_waiting_by_reason metrics0.txt)"
CMD

echo '## step 3b: the policies at work, one request denied and one allowed'
# Two throwaway Pods from the Prometheus image (busybox wget). other has no
# allow rule. k6-probe carries the label app=k6, so it gets the same egress
# allow as the k6 Job: the engines only. Both are deleted at the end of the step.
cat >probe.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: "${NAME}", namespace: p12-13-infer, labels: {app: "${APP}"}}
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: probe
      image: ${PROM_IMAGE}
      command: ["sleep", "600"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
YAML
# probe POD URL: one GET with a 3 s timeout, the first line of the reply or the error, and the time taken.
probe() {
  local s e out
  s=$(date +%s)
  out=$(kubectl -n "$NS" exec "$1" -- wget -T3 -qO- "$2" 2>&1 | head -n 1 | cut -c1-70)
  e=$(date +%s)
  echo "$1 -> $2: ${out:-no reply} ($((e - s)) s)"
}
run <<'CMD'
NAME=other APP=other envsubst '$NAME $APP $PROM_IMAGE' <probe.yaml | kubectl apply -f -
NAME=k6-probe APP=k6 envsubst '$NAME $APP $PROM_IMAGE' <probe.yaml | kubectl apply -f -
kubectl -n "$NS" wait --for=condition=Ready pod/other pod/k6-probe --timeout=120s
sleep 5
kubectl -n "$NS" get pods -l 'app in (other,k6)' -L app
CMD
run <<'CMD'
probe deploy/prom http://sim-a:8000/metrics
probe k6-probe http://sim-a:8000/metrics
probe other http://sim-a:8000/metrics
probe k6-probe http://kubernetes.default.svc.cluster.local.:443/
CMD
check "Prometheus reaches the engine" kubectl -n "$NS" exec deploy/prom -- wget -T3 -qO- http://sim-a:8000/metrics
check "a Pod labelled app=k6 reaches the engine" kubectl -n "$NS" exec k6-probe -- wget -T3 -qO- http://sim-a:8000/metrics
# blocked POD URL: true when the GET timed out, which is how a dropped packet looks.
blocked() { kubectl -n "$NS" exec "$1" -- wget -T3 -qO- "$2" 2>&1 | grep -q 'timed out'; }
check "a Pod with no allow rule cannot reach the engine" blocked other http://sim-a:8000/metrics
check "a Pod labelled app=k6 cannot reach anything but the engines" blocked k6-probe http://kubernetes.default.svc.cluster.local.:443/
run <<'CMD'
kubectl -n "$NS" delete pod other k6-probe --wait=true >/dev/null && echo "probe Pods removed"
CMD

# The k6 script. MODE closed: VUS virtual users, each waiting for its last answer,
# for DURATION. MODE prefix: one user, the same long prompt five times, then a
# different long prompt. GATE_P95 and GATE_RPS (when set) become thresholds.
cat >load.js <<'JS'
import http from 'k6/http';

const target = __ENV.TARGET;
const mode = __ENV.MODE;
const secs = parseInt(__ENV.DURATION || '20', 10);
const tail = Array.from({ length: parseInt(__ENV.WORDS || '40', 10) }, (_, i) => 'term' + i).join(' ');
const longA = Array.from({ length: 200 }, (_, i) => 'alpha' + i).join(' ');
const longB = Array.from({ length: 200 }, (_, i) => 'bravo' + i).join(' ');
const params = { headers: { 'Content-Type': 'application/json' } };

function ask(prompt) {
  const body = JSON.stringify({ model: 'chat-sim', max_tokens: 24, min_tokens: 24,
    messages: [{ role: 'user', content: prompt }] });
  return http.post(`http://${target}:8000/v1/chat/completions`, body, params);
}

const scenarios = {};
if (mode === 'closed') {
  scenarios.closed = { executor: 'constant-vus', vus: parseInt(__ENV.VUS, 10), duration: `${secs}s`, exec: 'closed' };
}
if (mode === 'prefix') {
  scenarios.prefix = { executor: 'per-vu-iterations', vus: 1, iterations: 6, exec: 'prefix' };
}
const thresholds = { http_req_failed: ['rate<0.01'] };
if (__ENV.GATE_P95) thresholds.http_req_duration = [`p(95)<${__ENV.GATE_P95}`];
if (__ENV.GATE_RPS) thresholds.iterations = [`rate>=${__ENV.GATE_RPS}`];

export const options = { scenarios, thresholds, summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'] };

// A unique first token changes every block hash after it, so these prompts miss the prefix cache.
// The run name is part of it, so a later run does not reuse an earlier run's blocks.
export function closed() { ask(`${__ENV.RUN}u${__VU}x${__ITER} ${tail}`); }
export function prefix() {
  const res = ask(__ITER < 5 ? longA : longB);
  console.log(`PREFIX n=${__ITER + 1} prompt=${__ITER < 5 ? 'A' : 'B'} ms=${res.timings.duration.toFixed(0)}`);
}

export function handleSummary(data) {
  if (mode !== 'closed') return {};
  const v = data.metrics.http_req_duration.values;
  const it = data.metrics.iterations.values;
  const failed = data.metrics.http_req_failed.values.passes;
  return { stdout: `LOAD vus=${__ENV.VUS} thr_per_s=${it.rate.toFixed(2)} requests=${it.count}` +
    ` avg_ms=${v.avg.toFixed(0)} p50_ms=${v.med.toFixed(0)} p95_ms=${v['p(95)'].toFixed(0)}` +
    ` p99_ms=${v['p(99)'].toFixed(0)} max_ms=${v.max.toFixed(0)} failed=${failed}\n` };
}
JS
cat >k6-job.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: k6, namespace: p12-13-infer}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata: {name: "k6-${RUN}", namespace: p12-13-infer}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
  template:
    metadata: {labels: {app: k6}}
    spec:
      restartPolicy: Never
      serviceAccountName: k6
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: k6
          image: ${K6_IMAGE}
          args: ["run", "--quiet", "/scripts/load.js"]
          env:
            - {name: MODE, value: "${MODE}"}
            - {name: VUS, value: "${VUS}"}
            - {name: DURATION, value: "${DURATION}"}
            - {name: TARGET, value: "${TARGET}"}
            - {name: RUN, value: "${RUN}"}
            - {name: WORDS, value: "${WORDS}"}
            - {name: GATE_P95, value: "${GATE_P95}"}
            - {name: GATE_RPS, value: "${GATE_RPS}"}
            - {name: K6_NO_USAGE_REPORT, value: "true"}
            - {name: HOME, value: /tmp}
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 512Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: scripts, mountPath: /scripts, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: scripts, configMap: {name: k6-script}}
        - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
cat load.js
CMD
kubectl -n "$NS" create configmap k6-script --from-file=load.js >/dev/null

# k6start RUN MODE VUS DURATION TARGET [GATE_P95 GATE_RPS]: start a Job and wait
# until its Pod runs. T0 is the second it started. WORDS sets the prompt length
# in words (default 40).
k6start() {
  export RUN=$1 MODE=$2 VUS=$3 DURATION=$4 TARGET=$5 GATE_P95=${6:-} GATE_RPS=${7:-} WORDS=${WORDS:-40}
  envsubst '$RUN $MODE $VUS $DURATION $TARGET $WORDS $GATE_P95 $GATE_RPS $K6_IMAGE' <k6-job.yaml | kubectl apply -f - >/dev/null
  local i
  for i in $(seq 1 90); do
    [ "$(kubectl -n "$NS" get pod -l "job-name=k6-$RUN" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ] && break
    sleep 1
  done
  T0=$(date +%s)
}
# k6finish RUN: wait for the Job to end, keep its log and its exit code.
k6finish() {
  local i
  for i in $(seq 1 240); do
    [ -n "$(kubectl -n "$NS" get "job/k6-$1" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null)" ] && break
    sleep 1
  done
  T1=$(date +%s)
  kubectl -n "$NS" logs "job/k6-$1" >"$1.log" 2>&1
  EXIT=$(kubectl -n "$NS" get pod -l "job-name=k6-$1" -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.exitCode}')
  grep -q '^LOAD\|PREFIX' "$1.log" || { echo "DIAG k6 $1 printed no result:"; tail -15 "$1.log"; }
}

echo '## step 4: a closed-model concurrency sweep, 1 to 16 virtual users against max-num-seqs 4'
# For each point the script samples Prometheus 11 s into the 20 s run (an 8 s
# average), and after the run reads the engine's own histograms over the run's
# length. The columns are in sweep.tsv.
: >sweep.tsv
sweep_point() {
  local c=$1 tgt=$2 run=$3 out=${4:-sweep.tsv} q
  k6start "$run" closed "$c" 20s "$tgt"
  sleep 11
  q="{job=\"$tgt\"}"
  RUNNING=$(prom_q "avg_over_time(vllm:num_requests_running${q}[8s])")
  WAITING=$(prom_q "avg_over_time(vllm:num_requests_waiting${q}[8s])")
  KV=$(prom_q "max_over_time(vllm:kv_cache_usage_perc${q}[8s])")
  k6finish "$run"
  local w=$((T1 - T0 + 1))
  TTFT95=$(prom_q "histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket${q}[${w}s])))")
  E2E=$(prom_q "increase(vllm:e2e_request_latency_seconds_sum${q}[${w}s]) / increase(vllm:e2e_request_latency_seconds_count${q}[${w}s])")
  TOK=$(prom_q "increase(vllm:generation_tokens_total${q}[${w}s]) / ${w}")
  LINE=$(grep '^LOAD' "$run.log")
  THR=$(echo "$LINE" | sed -n 's/.* thr_per_s=\([0-9.]*\) .*/\1/p')
  AVG=$(echo "$LINE" | sed -n 's/.* avg_ms=\([0-9]*\) .*/\1/p')
  P95=$(echo "$LINE" | sed -n 's/.* p95_ms=\([0-9]*\) .*/\1/p')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$THR" "$AVG" "$P95" "${RUNNING:-0}" "${WAITING:-0}" "${KV:-0}" "${TTFT95:-0}" "${E2E:-0}" "${TOK:-0}" >>"$out"
  echo "c=$c: $LINE"
}
run <<'CMD'
for c in 1 2 4 8 16; do sweep_point $c sim-a "sw$c"; done
CMD

echo '## step 5: the sweep as a table, the queue and the cache under it'
run <<'CMD'
awk -F'\t' 'BEGIN{printf "%4s %9s %8s %8s %8s %8s %7s %12s %11s\n","vus","thr/s","avg_ms","p95_ms","running","waiting","kv","ttft_p95_ms","tokens/s"}
  {printf "%4d %9.2f %8d %8d %8.2f %8.2f %7.3f %12.0f %11.1f\n",$1,$2,$3,$4,$5,$6,$7,$8*1000,$10}' sweep.tsv
CMD
check "no queue at or below max-num-seqs" awk -F'\t' '$1<=4 && $6>0.5 {bad=1} END{exit bad}' sweep.tsv
check "a queue of several requests at 8 and 16 users" awk -F'\t' '($1==8 && $6>2.5) || ($1==16 && $6>8) {n++} END{exit n!=2}' sweep.tsv
check "running requests stop at max-num-seqs" awk -F'\t' '$1>=4 && ($5>4.01 || $5<3.5) {bad=1} END{exit bad}' sweep.tsv

echo '## step 5b: the same four users with 200-word prompts instead of 40-word prompts'
: >long.tsv
run <<'CMD'
WORDS=200 sweep_point 4 sim-a long long.tsv; unset WORDS
echo "4 users, 40-word prompts (step 5):  $(awk -F'\t' '$1==4 {printf "kv_cache_usage_perc %.3f, TTFT p95 %.0f ms, %.2f requests per second", $7, $8*1000, $2}' sweep.tsv)"
echo "4 users, 200-word prompts:           $(awk -F'\t' '{printf "kv_cache_usage_perc %.3f, TTFT p95 %.0f ms, %.2f requests per second", $7, $8*1000, $2}' long.tsv)"
CMD
check "longer prompts hold more of the KV cache" awk -F'\t' '$7 > 0.5 {ok=1} END{exit !ok}' long.tsv

echo '## step 6: the knee, and Little'"'"'s law as a check on the numbers'
# The knee, by a rule this lab chooses: the smallest concurrency C such that
# doubling it raises throughput by less than 10%.
run <<'CMD'
awk -F'\t' '{thr[$1]=$2; avg[$1]=$3; p95[$1]=$4; run[$1]=$5; wait[$1]=$6; e2e[$1]=$9}
  END{
    knee=""; n=split("1 2 4 8",cs," ");
    for(i=1;i<=n;i++){c=cs[i]; if(thr[2*c] < 1.10*thr[c]){knee=c; break}}
    printf "knee: the smallest concurrency whose doubling adds under 10%% throughput: %s\n", knee
    printf "floor: p95 %d ms at 1 user; at the knee p95 is %d ms (%.1f times the floor)\n", p95[1], p95[knee], p95[knee]/p95[1]
    for(i=1;i<=5;i++){c=(i==1?1:(i==2?2:(i==3?4:(i==4?8:16))));
      printf "Little: vus=%2d  thr x avg latency (k6) = %5.2f   running+waiting (engine) = %5.2f   thr x e2e (engine) = %5.2f\n", c, thr[c]*avg[c]/1000, run[c]+wait[c], thr[c]*e2e[c]}
  }' sweep.tsv
CMD
KNEE=$(awk -F'\t' '{thr[$1]=$2} END{n=split("1 2 4 8",cs," "); for(i=1;i<=n;i++){c=cs[i]; if(thr[2*c] < 1.10*thr[c]){print c; break}}}' sweep.tsv)
check "the knee is at max-num-seqs (4)" test "$KNEE" = 4
check "Little's law holds on the k6 numbers within 10 percent" awk -F'\t' '{x=$2*$3/1000; if (x<0.9*$1 || x>1.1*$1) bad=1} END{exit bad}' sweep.tsv
check "Little's law holds on the engine's numbers within 15 percent" awk -F'\t' '{n=$5+$6; x=$2*$9; if (x<0.85*n || x>1.15*n) bad=1} END{exit bad}' sweep.tsv

echo '## step 7: the engine'"'"'s own /metrics during load, 12 users against 4 slots'
run <<'CMD'
k6start raw closed 12 20s sim-a
sleep 9
engine sim-a /metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc|prefix_cache_hits_total|prefix_cache_queries_total)\{'
k6finish raw
grep '^LOAD' raw.log
CMD

echo '## step 8: prefix caching, the same 200-word prompt five times, then another'
run <<'CMD'
H0=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_hits_total{[^}]*} //p')
Q0=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_queries_total{[^}]*} //p')
k6start prefix prefix 1 20s sim-a
k6finish prefix
sed -n 's/.*msg="\(PREFIX [^"]*\)".*/\1/p' prefix.log
H1=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_hits_total{[^}]*} //p')
Q1=$(engine sim-a /metrics | sed -n 's/^vllm:prefix_cache_queries_total{[^}]*} //p')
echo "prefix cache over the run: hits +$((H1 - H0)) tokens of +$((Q1 - Q0)) queried"
CMD
sed -n 's/.*msg="PREFIX n=\([0-9]*\) prompt=\([AB]\) ms=\([0-9]*\)".*/\1 \2 \3/p' prefix.log >prefix.txt
check "the repeats are faster than the first request" awk 'NR==1{a=$3} NR==2{b=$3} END{exit !(b < a - 100)}' prefix.txt
check "a new prompt misses again" awk 'NR==2{b=$3} NR==6{c=$3} END{exit !(c > b + 100)}' prefix.txt

echo '## step 9: a baseline gate for CI, and a deliberately slower engine (deliberate)'
# The baseline is the k6 result at the knee (4 users) on sim-a in step 4. The gate
# allows p95 up to 1.25 times the baseline and a throughput down to 0.8 times.
BASE_P95=$(awk -F'\t' '$1==4{print $4}' sweep.tsv)
BASE_THR=$(awk -F'\t' '$1==4{print $2}' sweep.tsv)
jq -n --argjson p "$BASE_P95" --argjson t "$BASE_THR" '{users: 4, p95_ms: $p, throughput_per_s: $t}' >baseline.json
GP95=$(awk -v p="$BASE_P95" 'BEGIN{printf "%.0f", p*1.25}')
GRPS=$(awk -v t="$BASE_THR" 'BEGIN{printf "%.2f", t*0.8}')
run <<'CMD'
cat baseline.json
echo "gate: p(95) < $GP95 ms and iterations rate >= $GRPS per second, at 4 users for 20 s"
k6start gatea closed 4 20s sim-a "$GP95" "$GRPS"
k6finish gatea
grep '^LOAD' gatea.log
echo "gate on sim-a (the baseline configuration): k6 exit code $EXIT"
CMD
GATE_A=$EXIT
run <<'CMD'
echo "deliberate: sim-b decodes at 45 ms per token instead of 25 ms; the same gate on it must fail"
k6start gateb closed 4 20s sim-b "$GP95" "$GRPS"
k6finish gateb
grep '^LOAD' gateb.log
grep -o 'thresholds on metrics.*' gateb.log
echo "gate on sim-b (the slower configuration): k6 exit code $EXIT"
CMD
GATE_B=$EXIT
check "the gate passes on the baseline configuration" test "$GATE_A" = 0
check "the gate fails on the slower configuration with k6's threshold exit code 99" test "$GATE_B" = 99

echo '## step 10: the time-to-first-token burn-rate alert, 16 users for 80 s, then the load stops'
run <<'CMD'
kubectl -n "$NS" exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/rules | jq -r '.data.groups[] | select(.name=="llm-alerts") | .rules[] | "\(.name) state=\(.state) health=\(.health)"'
CMD
echo '$ (every 10 s) ttft_bad is the share of first tokens later than 0.5 s over 1 m and over 5 s, then the alert'
k6start alert closed 16 80s sim-a
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}')
T_FIRE=; T_CLEAR=; T_END=; START=$T0; : >alert-stats.txt; : >sli.txt
for i in $(seq 1 12); do
  sleep 10
  t=$(( $(date +%s) - START ))
  long=$(prom_q 'llm:ttft_bad:ratio_rate1m{job="sim-a"}')
  short=$(prom_q 'llm:ttft_bad:ratio_rate5s{job="sim-a"}')
  fire=$(prom_q 'count(ALERTS{alertname="LLMTTFTBudgetBurnPage",alertstate="firing"})')
  p95=$(prom_q 'llm:ttft:p95_30s{job="sim-a"}')
  [ "$i" = 4 ] && for q in llm:itl:mean_30s llm:tokens_per_second:rate30s llm:prefix_cache_hit:ratio_rate30s; do echo "$q{job=\"sim-a\"} = $(prom_q "$q{job=\"sim-a\"}")" >>sli.txt; done
  case "$i" in 2|4|6) docker stats --no-stream --format '{{.MemUsage}}' "$NODE" >>alert-stats.txt ;; esac
  load=running
  if [ -n "$(kubectl -n "$NS" get job/k6-alert -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null)" ]; then load=ended; [ -z "$T_END" ] && T_END=$t; fi
  [ -n "$fire" ] && [ -z "$T_FIRE" ] && T_FIRE=$t
  [ -z "$fire" ] && [ -n "$T_FIRE" ] && [ -z "$T_CLEAR" ] && T_CLEAR=$t
  printf 't=%3ds load=%-7s ttft_bad_1m=%-5s ttft_bad_5s=%-5s ttft_p95_30s=%-6s alert=%s\n' "$t" "$load" "$(fmt "$long")" "$(fmt "$short")" "$(fmt "$p95")" "$([ -n "$fire" ] && echo firing || echo no)"
done
k6finish alert
echo "alert first firing at t=${T_FIRE:-never}s, gone at t=${T_CLEAR:-not yet}s; the 80 s of load had ended by t=${T_END:-never}s"
echo
check "the burn-rate alert fired under overload" test -n "$T_FIRE"
check "the alert cleared after the load ended" test -n "$T_CLEAR"
check "the alert did not fire for the idle engine" test -z "$(prom_q 'count(ALERTS{alertname="LLMTTFTBudgetBurnPage",alertstate="firing",job="sim-b"})')"

echo '## step 11: the other SLI recording rules, read 40 s into the overload'
run <<'CMD'
cat sli.txt
CMD

echo '## step 12: the footprint, with every workload of the lab still running'
run <<'CMD'
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
echo "node container memory at 20, 40 and 60 s into the 16-user run (k6, both engines and Prometheus up): $(tr '\n' ' ' <alert-stats.txt)"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo 'no PSI on this host'; fi
CMD

echo '## step 13: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo '## done'
exit $((FAILS > 0))
