#!/usr/bin/env bash
# Chapter 12.13, runner part: a concurrency sweep against real vLLM on CPU.
# Tier A (kind), recorded on a GitHub Actions runner, not reproducible on a small
# host.
#
# What it shows. vLLM v0.35.0 (the CPU image 12.09 runs) serving SmolLM2-135M
# with --max-num-seqs 4, under the closed-model sweep of labs/12-13.sh: the same
# k6 method, the same metric names, but real latencies. It reads the KV cache
# size vLLM logs at startup and checks it against the per-token formula of the
# chapter, then reads running, waiting and KV usage under 1 to 16 users, the
# knee, and the prefix-cache counters for a repeated prompt.
#
# Why a runner. The server requests 2 CPU and 3Gi with a 6Gi limit and the lab
# needs about 6 GiB of free disk for the image and the model volume (12.09 has
# the numbers), so it does not fit the 4-core, 7 GiB lab laptop. The numbers
# here are CPU numbers on a shared runner: they show the method, not what a GPU
# does.
#
# What it creates. Nothing outside the cluster it is given. It refuses to run
# unless the kubectl context starts with kind-, and it creates one namespace,
# p12-13-vllm, labelled restricted for enforce, audit and warn. There is no
# exception. The namespace has a default-deny NetworkPolicy, one allow for DNS
# and one for each connection (k6 and Prometheus to vLLM). It runs four
# workloads with the guide's baseline: a loader Pod that puts the model on a
# volume, vLLM, Prometheus and k6 (a Job per run). The model comes from the
# public hub at a pinned commit, over the runner's network, checked against the
# SHA-256 of every file. It deletes the namespace at the end.
#
# Tools. kind and kubectl come from the harness or the reader. vLLM, k6,
# Prometheus and the loader image are pinned by digest. Needs curl, sha256sum,
# jq, awk and envsubst.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p12-13-vllm
REPO=HuggingFaceTB/SmolLM2-135M-Instruct
REV=12fd25f77366fa6b3b4b768ec3050bf629380bac
VLLM_IMAGE=vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
PY_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
export NS VLLM_IMAGE K6_IMAGE PROM_IMAGE PY_IMAGE

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl jq envsubst awk curl sha256sum; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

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
  name: p12-13-vllm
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
metadata: {name: default-deny, namespace: p12-13-vllm}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-13-vllm}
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
metadata: {name: clients-to-vllm, namespace: p12-13-vllm}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchLabels: {app: vllm}}}]
      ports: [{protocol: TCP, port: 8000}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: vllm-from-clients, namespace: p12-13-vllm}
spec:
  podSelector: {matchLabels: {app: vllm}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom]}]}
      ports: [{protocol: TCP, port: 8000}]
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
CMD
have_ns=1

echo "## step 2: the model, at commit $REV, every file checked against its SHA-256"
mkdir model
cat >model.sha256 <<'SUMS'
8eb740e8bbe4cff95ea7b4588d17a2432deb16e8075bc5828ff7ba9be94d982a  config.json
87b916edaaab66b3899b9d0dd0752727dff6666686da0504d89ae0a6e055a013  generation_config.json
0b54e8aa4e53d5383e2e4bc635a56b43f9647f7b13832d5d9ecd8f82dac4f510  merges.txt
5af571cbf074e6d21a03528d2330792e532ca608f24ac70a143f6b369968ab8c  model.safetensors
2b7379f3ae813529281a5c602bc5a11c1d4e0a99107aaa597fe936c1e813ca52  special_tokens_map.json
9ca9acddb6525a194ec8ac7a87f24fbba7232a9a15ffa1af0c1224fcd888e47c  tokenizer.json
4ec77d44f62efeb38d7e044a1db318f6a939438425312dfa333b8382dbad98df  tokenizer_config.json
82b84012e3add4d01d12ba14442026e49b8cbbaead1f79ecf3d919784f82dc79  vocab.json
SUMS
run <<'CMD'
for f in $(awk '{print $2}' model.sha256); do curl -fsSL --retry 3 -o model/$f "https://huggingface.co/$REPO/resolve/$REV/$f" || echo "download failed: $f"; done; (cd model && sha256sum -c ../model.sha256)
du -sh model | cut -f1
CMD
check "every model file matches its pinned SHA-256" bash -c 'cd model && sha256sum -c ../model.sha256'
[ "$FAILS" -eq 0 ] || { echo 'model checksum mismatch, stopping' >&2; exit 2; }

echo '## step 3: a volume for the model, a loader Pod, and the model copied in'
cat >loader.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: loader, namespace: p12-13-vllm}
automountServiceAccountToken: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: models, namespace: p12-13-vllm}
spec:
  accessModes: ["ReadWriteOnce"]
  resources: {requests: {storage: 2Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: loader, namespace: p12-13-vllm, labels: {app: loader}}
spec:
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: ${PY_IMAGE}
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: models, mountPath: /models}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: models, persistentVolumeClaim: {claimName: models}}
    - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
envsubst '$PY_IMAGE' <loader.yaml | kubectl apply -f - | grep -E 'pod|persistentvolumeclaim'
kubectl -n "$NS" wait --for=condition=Ready pod/loader --timeout=300s
kubectl -n "$NS" exec loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl -n "$NS" exec -i loader -- tar -xf - -C /models/smollm2 --no-same-owner
kubectl -n "$NS" exec loader -- du -sh /models/smollm2
kubectl -n "$NS" delete pod loader --wait=true >/dev/null && echo "loader removed; the volume stays"
CMD

echo '## step 4: vLLM with --max-num-seqs 4, and Prometheus'
cat >vllm.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: vllm, namespace: p12-13-vllm}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: vllm, namespace: p12-13-vllm}
spec:
  replicas: 1
  strategy: {type: Recreate}
  progressDeadlineSeconds: 1800
  selector: {matchLabels: {app: vllm}}
  template:
    metadata: {labels: {app: vllm}}
    spec:
      serviceAccountName: vllm
      automountServiceAccountToken: false
      # A Service named vllm makes the kubelet inject VLLM_PORT=tcp://..., which vLLM
      # refuses as a URI (envs.py, get_vllm_port). Service links are off for that.
      enableServiceLinks: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: vllm
          image: ${VLLM_IMAGE}
          args: ["/models/smollm2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "512", "--max-num-seqs", "4"]
          env:
            - {name: HF_HUB_OFFLINE, value: "1"}
            - {name: VLLM_NO_USAGE_STATS, value: "1"}
            - {name: DO_NOT_TRACK, value: "1"}
            - {name: HOME, value: /tmp}
            - {name: XDG_CACHE_HOME, value: /tmp/.cache}
            - {name: XDG_CONFIG_HOME, value: /tmp/.config}
            - {name: VLLM_CPU_KVCACHE_SPACE, value: "1"}
          ports: [{containerPort: 8000}]
          startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10, failureThreshold: 90}
          readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10}
          resources:
            requests: {cpu: "2", memory: 3Gi}
            limits: {memory: 6Gi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: models, mountPath: /models, readOnly: true}
            - {name: tmp, mountPath: /tmp}
            - {name: shm, mountPath: /dev/shm}
      volumes:
        - {name: models, persistentVolumeClaim: {claimName: models, readOnly: true}}
        - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
        - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
---
apiVersion: v1
kind: Service
metadata: {name: vllm, namespace: p12-13-vllm}
spec:
  selector: {app: vllm}
  ports: [{port: 8000, name: http}]
YAML
cat >prometheus.yml <<'YAML'
global: {scrape_interval: 1s, evaluation_interval: 5s}
scrape_configs:
  - job_name: vllm
    static_configs: [{targets: ["vllm:8000"]}]
YAML
cat >prom.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p12-13-vllm}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p12-13-vllm}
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
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - | grep -E 'deployment'
envsubst '$VLLM_IMAGE' <vllm.yaml | kubectl apply -f - | grep -E 'deployment|service/'
kubectl -n "$NS" rollout status deploy/prom --timeout=240s
kubectl -n "$NS" rollout status deploy/vllm --timeout=900s
CMD
check "vLLM is ready" kubectl -n "$NS" wait --for=condition=Ready pod -l app=vllm --timeout=60s
if ! kubectl -n "$NS" wait --for=condition=Ready pod -l app=vllm --timeout=1s >/dev/null 2>&1; then
  echo '## diagnostics: vLLM did not become ready'
  kubectl -n "$NS" describe pod -l app=vllm 2>&1 | tail -25
  kubectl -n "$NS" logs deploy/vllm --previous 2>&1 | grep -E 'ERROR|Error|VLLM_PORT' | head -12
  kubectl -n "$NS" logs deploy/vllm --tail=20 2>&1
  echo "checks failed: $FAILS"
  exit 1
fi

# prom_q QUERY: the first value of an instant query, or nothing.
prom_q() {
  kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data "query=$1" http://localhost:9090/api/v1/query 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty'
}

echo '## step 5: the KV cache size vLLM logged, against the formula'
# KV bytes per token = 2 (keys and values) x layers x KV heads x head dimension x
# bytes per element. SmolLM2-135M: 30 layers, 3 KV heads, head dimension 576 / 9 = 64.
# The weights are run in float32 (--dtype float32), and the KV cache follows the
# model type (--kv-cache-dtype auto), so 4 bytes per element.
run <<'CMD'
kubectl -n "$NS" logs deploy/vllm | grep -E 'GPU KV cache size|Maximum concurrency|KV cache|block_size' | sed 's/^.*) //' | head -8
jq -c '{layers: .num_hidden_layers, heads: .num_attention_heads, kv_heads: .num_key_value_heads, hidden: .hidden_size}' model/config.json
awk 'BEGIN{b=2*30*3*64*4; printf "KV bytes per token = 2 x 30 x 3 x 64 x 4 = %d\n", b; printf "VLLM_CPU_KVCACHE_SPACE=1 (GiB) holds 1073741824 / %d = %.0f tokens\n", b, 1073741824/b}'
CMD

echo '## step 6: a closed-model concurrency sweep against vLLM'
cat >load.js <<'JS'
import http from 'k6/http';

const secs = parseInt(__ENV.DURATION || '30', 10);
const tail = Array.from({ length: 40 }, (_, i) => 'term' + i).join(' ');
const longA = Array.from({ length: 150 }, (_, i) => 'alpha' + i).join(' ');
const params = { headers: { 'Content-Type': 'application/json' }, timeout: '120s' };

function ask(prompt) {
  const body = JSON.stringify({ model: 'smollm2', prompt, max_tokens: 32, ignore_eos: true, temperature: 0 });
  return http.post('http://vllm:8000/v1/completions', body, params);
}

const scenarios = {};
if (__ENV.MODE === 'closed') {
  scenarios.closed = { executor: 'constant-vus', vus: parseInt(__ENV.VUS, 10), duration: `${secs}s`, exec: 'closed', gracefulStop: '90s' };
}
if (__ENV.MODE === 'prefix') {
  scenarios.prefix = { executor: 'per-vu-iterations', vus: 1, iterations: 4, exec: 'prefix', maxDuration: '5m' };
}
export const options = { scenarios, thresholds: { http_req_failed: ['rate<0.01'] }, summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'] };

// A unique first token changes every block hash after it, so these prompts miss the prefix cache.
export function closed() { ask(`u${__VU}x${__ITER} ${tail}`); }
export function prefix() {
  const res = ask(longA);
  console.log(`PREFIX n=${__ITER + 1} ms=${res.timings.duration.toFixed(0)}`);
}

export function handleSummary(data) {
  if (__ENV.MODE !== 'closed') return {};
  const v = data.metrics.http_req_duration.values;
  const it = data.metrics.iterations.values;
  return { stdout: `LOAD vus=${__ENV.VUS} thr_per_s=${it.rate.toFixed(2)} requests=${it.count}` +
    ` avg_ms=${v.avg.toFixed(0)} p50_ms=${v.med.toFixed(0)} p95_ms=${v['p(95)'].toFixed(0)}` +
    ` max_ms=${v.max.toFixed(0)} failed=${data.metrics.http_req_failed.values.passes}\n` };
}
JS
cat >k6-job.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: k6, namespace: p12-13-vllm}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata: {name: "k6-${RUN}", namespace: p12-13-vllm}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 600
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
kubectl -n "$NS" create configmap k6-script --from-file=load.js >/dev/null
k6start() {
  export RUN=$1 MODE=$2 VUS=$3 DURATION=$4
  envsubst '$RUN $MODE $VUS $DURATION $K6_IMAGE' <k6-job.yaml | kubectl apply -f - >/dev/null
  local i
  for i in $(seq 1 90); do
    [ "$(kubectl -n "$NS" get pod -l "job-name=k6-$RUN" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ] && break
    sleep 1
  done
  T0=$(date +%s)
}
k6finish() {
  local i
  for i in $(seq 1 600); do
    [ -n "$(kubectl -n "$NS" get "job/k6-$1" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null)" ] && break
    sleep 1
  done
  T1=$(date +%s)
  kubectl -n "$NS" logs "job/k6-$1" >"$1.log" 2>&1
  grep -q '^LOAD\|PREFIX' "$1.log" || { echo "DIAG k6 $1 printed no result:"; tail -15 "$1.log"; }
}
: >sweep.tsv
sweep_point() {
  local c=$1 q='{job="vllm"}'
  k6start "sw$c" closed "$c" 30s
  sleep 18
  RUNNING=$(prom_q "avg_over_time(vllm:num_requests_running${q}[10s])")
  WAITING=$(prom_q "avg_over_time(vllm:num_requests_waiting${q}[10s])")
  KV=$(prom_q "max_over_time(vllm:kv_cache_usage_perc${q}[10s])")
  k6finish "sw$c"
  local w=$((T1 - T0 + 1))
  TTFT=$(prom_q "increase(vllm:time_to_first_token_seconds_sum${q}[${w}s]) / increase(vllm:time_to_first_token_seconds_count${q}[${w}s])")
  ITL=$(prom_q "increase(vllm:inter_token_latency_seconds_sum${q}[${w}s]) / increase(vllm:inter_token_latency_seconds_count${q}[${w}s])")
  TOK=$(prom_q "increase(vllm:generation_tokens_total${q}[${w}s]) / ${w}")
  LINE=$(grep '^LOAD' "sw$c.log")
  THR=$(echo "$LINE" | sed -n 's/.* thr_per_s=\([0-9.]*\) .*/\1/p')
  AVG=$(echo "$LINE" | sed -n 's/.* avg_ms=\([0-9]*\) .*/\1/p')
  P95=$(echo "$LINE" | sed -n 's/.* p95_ms=\([0-9]*\) .*/\1/p')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$THR" "$AVG" "$P95" "${RUNNING:-0}" "${WAITING:-0}" "${KV:-0}" "${TTFT:-0}" "${ITL:-0}" "${TOK:-0}" >>sweep.tsv
  echo "c=$c: $LINE"
}
run <<'CMD'
kubectl -n "$NS" exec deploy/prom -- wget -qO- --header 'Content-Type: application/json' --post-data '{"model":"smollm2","prompt":"warm up","max_tokens":4}' http://vllm:8000/v1/completions | jq -c '{model, usage}'
for c in 1 2 4 8 16; do sweep_point $c; done
CMD

echo '## step 7: the sweep as a table, and Little'"'"'s law'
run <<'CMD'
awk -F'\t' 'BEGIN{printf "%4s %8s %8s %8s %8s %8s %7s %9s %8s %9s\n","vus","thr/s","avg_ms","p95_ms","running","waiting","kv","ttft_ms","itl_ms","tokens/s"}
  {printf "%4d %8.2f %8d %8d %8.2f %8.2f %7.4f %9.0f %8.1f %9.1f\n",$1,$2,$3,$4,$5,$6,$7,$8*1000,$9*1000,$10}' sweep.tsv
awk -F'\t' '{printf "Little: vus=%2d  thr x avg latency (k6) = %5.2f\n", $1, $2*$3/1000}' sweep.tsv
CMD
check "a queue forms past max-num-seqs" awk -F'\t' '$1==16 && $6>6 {ok=1} END{exit !ok}' sweep.tsv
check "no queue at 1 and 2 users" awk -F'\t' '$1<=2 && $6>0.3 {bad=1} END{exit bad}' sweep.tsv
check "Little's law holds on the k6 numbers within 15 percent" awk -F'\t' '{x=$2*$3/1000; if (x<0.85*$1 || x>1.15*$1) bad=1} END{exit bad}' sweep.tsv

echo '## step 8: prefix caching, the same 150-word prompt four times'
run <<'CMD'
H0=$(prom_q 'sum(vllm:prefix_cache_hits_total{job="vllm"})'); Q0=$(prom_q 'sum(vllm:prefix_cache_queries_total{job="vllm"})')
k6start prefix prefix 1 30s
k6finish prefix
sed -n 's/.*msg="\(PREFIX [^"]*\)".*/\1/p' prefix.log
sleep 3
H1=$(prom_q 'sum(vllm:prefix_cache_hits_total{job="vllm"})'); Q1=$(prom_q 'sum(vllm:prefix_cache_queries_total{job="vllm"})')
echo "prefix cache over the run: hits +$(awk -v a="$H1" -v b="$H0" 'BEGIN{printf "%.0f", a-b}') tokens of +$(awk -v a="$Q1" -v b="$Q0" 'BEGIN{printf "%.0f", a-b}') queried"
CMD

echo '## step 9: the footprint, with every workload still running'
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}')
run <<'CMD'
kubectl -n "$NS" get pods --field-selector=status.phase=Running -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
nproc
df -h / | tail -1 | awk '{print "disk: " $2 " total, " $4 " free"}'
CMD

echo '## step 10: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=300s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo '## done'
exit $((FAILS > 0))
