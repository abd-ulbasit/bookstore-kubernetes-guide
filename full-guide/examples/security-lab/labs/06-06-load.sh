#!/usr/bin/env bash
# Lab 06.06, load steps 19p to 19y. Tier A (kind).
#
# What it shows. One service with a known capacity, measured three ways with k6
# (a load generator that runs as a Job): a closed model, where a fixed number of
# virtual users each wait for their last answer, and an open model, where
# requests arrive at a fixed rate whatever the service does. It finds the
# capacity, sweeps the arrival rate to find the knee of the latency curve,
# makes the service stall for three seconds to show coordinated omission (the
# closed model leaves out the requests that should have arrived while it was
# stuck), turns the measured knee into node counts for N+1 and for the loss of
# a zone, and fires a predict_linear alert on a volume that fills. Prometheus
# evaluates the alert; nothing routes it.
#
# What it creates. Nothing outside the cluster it is given. It refuses to run
# unless the kubectl context starts with kind-, and it creates one namespace,
# p06-06-load, labelled restricted for enforce, audit and warn. Nothing here
# needs more than restricted, so there is no exception. The namespace has a
# default-deny NetworkPolicy and one allow for DNS, and an allow for each
# connection a step needs (k6 to the service, Prometheus to the volume
# exporter). It runs four workloads, all with the guide's baseline: the
# service under test, k6 (a Job per run), Prometheus and a volume exporter. It
# deletes the namespace at the end. Nothing here reaches a cloud account.
#
# The service is a Python standard-library server that handles one request at a
# time and sleeps an exponentially distributed time (mean 20 ms) for each. That
# gives it a capacity of a little under 50 requests per second that does not
# depend on the host's CPU, so the knee is the same on a laptop and a runner.
# The script measures the capacity in step 19r and derives every rate after it,
# so no rate is typed in. The service stalls for three seconds when asked for
# /stall?s=3. The volume exporter fills a 100 MiB memory-backed volume at 1 MiB
# per second and exposes the same numbers kubelet reports for a PersistentVolumeClaim
# (kubelet_volume_stats_available_bytes), under a lab name, because kind's
# default volumes share the node's disk and cannot be filled.
#
# Tools. kind and kubectl come from the harness or the reader. k6 and
# Prometheus are third-party images pinned by digest. Needs docker (only for
# the footprint in step 19x), jq and envsubst.
#
# The steps that show a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p06-06-load
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
PY_IMAGE=python:3.13-slim@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # 3.13-slim
export NS K6_IMAGE PROM_IMAGE PY_IMAGE

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl jq envsubst; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
have_ns=0
cleanup() {
  if [ "$have_ns" = 1 ]; then kubectl delete ns "$NS" --wait=false >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## step 19p: the cluster is a kind cluster, and one restricted namespace with default-deny'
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
  name: p06-06-load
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
metadata: {name: default-deny, namespace: p06-06-load}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p06-06-load}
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
metadata: {name: k6-to-sut, namespace: p06-06-load}
spec:
  podSelector: {matchLabels: {app: k6}}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchLabels: {app: sut}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: sut-from-k6, namespace: p06-06-load}
spec:
  podSelector: {matchLabels: {app: sut}}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{podSelector: {matchLabels: {app: k6}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prom-to-volsim, namespace: p06-06-load}
spec:
  podSelector: {matchLabels: {app: prom}}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchLabels: {app: volsim}}}]
      ports: [{protocol: TCP, port: 9100}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: volsim-from-prom, namespace: p06-06-load}
spec:
  podSelector: {matchLabels: {app: volsim}}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{podSelector: {matchLabels: {app: prom}}}]
      ports: [{protocol: TCP, port: 9100}]
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
kubectl -n "$NS" get networkpolicy
CMD
have_ns=1

echo '## step 19q: the service under test, one request at a time with a mean service time of 20 ms'
cat >svc.py <<'PY'
import http.server, os, random, time

MEAN = float(os.environ.get("MEAN_MS", "20")) / 1000
rnd = random.Random(1)

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/stall"):          # /stall?s=3 blocks the only worker
            time.sleep(float(self.path.split("=")[1]))
        else:
            time.sleep(min(rnd.expovariate(1 / MEAN), 10 * MEAN))
        self.send_response(200)
        self.send_header("Content-Length", "3")
        self.end_headers()
        self.wfile.write(b"ok\n")
    def log_message(self, *args):
        pass

class Server(http.server.HTTPServer):
    request_queue_size = 1024                       # the default of 5 would hide the queue

Server(("", 8080), Handler).serve_forever()
PY
cat >sut.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: sut, namespace: p06-06-load}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sut, namespace: p06-06-load}
spec:
  replicas: 1
  selector: {matchLabels: {app: sut}}
  template:
    metadata: {labels: {app: sut}}
    spec:
      serviceAccountName: sut
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: ${PY_IMAGE}
          command: ["python", "-I", "/app/svc.py"]
          env: [{name: PYTHONDONTWRITEBYTECODE, value: "1"}]
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}, initialDelaySeconds: 2, periodSeconds: 10, failureThreshold: 6}
          resources:
            requests: {cpu: 100m, memory: 64Mi}
            limits: {memory: 128Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: app, mountPath: /app, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: app
          configMap: {name: sut-app}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: sut, namespace: p06-06-load}
spec:
  selector: {app: sut}
  ports: [{port: 8080}]
YAML
run <<'CMD'
cat svc.py
CMD
run <<'CMD'
kubectl -n "$NS" create configmap sut-app --from-file=svc.py
envsubst '$PY_IMAGE' <sut.yaml | kubectl apply -f -
kubectl -n "$NS" rollout status deploy/sut --timeout=240s
kubectl -n "$NS" get pod -l app=sut -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,PHASE:.status.phase
CMD
check "the service is ready" kubectl -n "$NS" wait --for=condition=Ready pod -l app=sut --timeout=60s

# The k6 script is shared by every run. MODE picks the scenarios; RATES holds the
# arrival rates, derived from the capacity measured in step 19r.
cat >load.js <<'JS'
import http from 'k6/http';
import { sleep } from 'k6';

const URL = 'http://sut:8080/';
const mode = __ENV.MODE;
const rates = (__ENV.RATES || '').split(',').filter(Boolean).map(Number);
// Open model: iterations start at `rate` per second, whatever the service does.
const open = (rate, duration, startTime) => ({
  executor: 'constant-arrival-rate', rate, timeUnit: '1s', duration, startTime,
  preAllocatedVUs: 20, maxVUs: 100, exec: 'hit',
});
const scenarios = {};
const seconds = {};
if (mode === 'sat') {            // closed model: 20 VUs, each waits for its last answer
  scenarios.sat = { executor: 'constant-vus', vus: 20, duration: '20s', exec: 'hit' };
  seconds.sat = 20;
}
if (mode === 'over') {           // open model above the capacity
  scenarios.over = open(rates[0], '15s', '0s');
  seconds.over = 15;
}
if (mode === 'sweep') {          // one scenario per rate, 25 s apart so each queue drains
  rates.forEach((r, i) => { scenarios['r' + i] = open(r, '20s', (i * 25) + 's'); seconds['r' + i] = 20; });
}
if (mode === 'stall') {          // the same 3 s stall under a closed and an open model
  scenarios.closed = { executor: 'constant-vus', vus: 2, duration: '20s', exec: 'think' };
  scenarios.open = open(rates[0], '20s', '0s');
  scenarios.stall = { executor: 'per-vu-iterations', vus: 1, iterations: 1, startTime: '8s', exec: 'stall' };
  seconds.closed = 20; seconds.open = 20;
}
// A threshold on a tagged sub-metric makes k6 keep that sub-metric for the summary.
const thresholds = {};
for (const name of Object.keys(seconds)) {
  thresholds[`http_req_duration{scenario:${name}}`] = ['max>=0'];
  thresholds[`http_reqs{scenario:${name}}`] = ['count>=0'];
  thresholds[`dropped_iterations{scenario:${name}}`] = ['count>=0'];
}
if (__ENV.GATE) thresholds[`http_req_duration{scenario:over}`].push(__ENV.GATE);

export const options = { scenarios, thresholds, summaryTrendStats: ['med', 'p(95)', 'p(99)', 'max'] };

export function hit() { http.get(URL); }
export function think() { http.get(URL); sleep(0.1); }        // closed model with think time
export function stall() { http.get(URL + 'stall?s=3', { timeout: '30s' }); }

export function handleSummary(data) {
  let out = '';
  for (const name of Object.keys(seconds)) {
    const d = data.metrics[`http_req_duration{scenario:${name}}`];
    const n = data.metrics[`http_reqs{scenario:${name}}`];
    const x = data.metrics[`dropped_iterations{scenario:${name}}`];
    if (!d || !n) continue;
    const v = d.values;
    const offered = scenarios[name].rate !== undefined ? scenarios[name].rate.toFixed(1) : 'n/a';
    out += `LOAD ${name} offered_per_s=${offered} done_per_s=${(n.values.count / seconds[name]).toFixed(1)}` +
      ` requests=${n.values.count} p50_ms=${v.med.toFixed(0)} p95_ms=${v['p(95)'].toFixed(0)}` +
      ` p99_ms=${v['p(99)'].toFixed(0)} max_ms=${v.max.toFixed(0)} dropped=${x ? x.values.count : 0}\n`;
  }
  return { stdout: out };
}
JS
cat >k6-job.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: k6, namespace: p06-06-load}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata: {name: "k6-${RUN}", namespace: p06-06-load}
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
            - {name: RATES, value: "${RATES}"}
            - {name: GATE, value: "${GATE}"}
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
        - name: scripts
          configMap: {name: k6-script}
        - name: tmp
          emptyDir: {}
YAML
run <<'CMD'
cat load.js
CMD
kubectl -n "$NS" create configmap k6-script --from-file=load.js >/dev/null
export K6_IMAGE
# k6run RUN MODE RATES [GATE]: start the Job, wait for it, keep its log.
k6run() {
  export RUN=$1 MODE=$2 RATES=$3 GATE=$4
  envsubst '$RUN $MODE $RATES $GATE $K6_IMAGE' <k6-job.yaml | kubectl apply -f - >/dev/null
  local i
  for i in $(seq 1 120); do
    [ -n "$(kubectl -n "$NS" get "job/k6-$RUN" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null)" ] && break
    sleep 2
  done
  kubectl -n "$NS" logs "job/k6-$RUN" >"$RUN.log" 2>&1
  grep -q '^LOAD' "$RUN.log" || { echo "DIAG k6 $RUN printed no result:"; tail -15 "$RUN.log"; }
}

echo '## step 19r: a closed model, 20 virtual users with no pause, finds the capacity and hides the queue'
run <<'CMD'
RUN=sat MODE=sat RATES= GATE= envsubst '$RUN $MODE $RATES $GATE $K6_IMAGE' <k6-job.yaml | grep -E 'name: k6-|image:|args:|MODE|RATES'
CMD
run <<'CMD'
k6run sat sat "" ""
kubectl -n "$NS" get job k6-sat
grep '^LOAD' sat.log
CMD
CAP=$(sed -n 's/.* done_per_s=\([0-9.]*\) .*/\1/p' sat.log | head -1)
check "the closed run measured a capacity" test -n "$CAP"
run <<'CMD'
echo "capacity C = $CAP requests per second; the 20 users keep 20 requests in the queue, so every request waits for the 19 ahead of it: 20 / C = $(awk -v c="$CAP" 'BEGIN{printf "%.0f", 20/c*1000}') ms"
CMD

echo '## step 19s: an open model at 1.3 times the capacity, and a threshold that stops the run (deliberate)'
OVER=$(awk -v c="$CAP" 'BEGIN{printf "%.0f", c*1.3}')
run <<'CMD'
echo "arrival rate: 1.3 x $CAP = $OVER requests per second, for 15 s, with p(95)<250 ms as the gate"
k6run over over "$OVER" 'p(95)<250'
grep '^LOAD' over.log
echo "k6 exit code: $(kubectl -n "$NS" get pod -l job-name=k6-over -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.exitCode}')"
kubectl -n "$NS" get job k6-over
CMD

echo '## step 19t: the knee, one arrival rate after another'
RATES=$(awk -v c="$CAP" 'BEGIN{n=split("0.2 0.4 0.6 0.8 0.9 1.0 1.1",f," "); for(i=1;i<=n;i++) printf "%s%.0f", (i>1?",":""), c*f[i]; print ""}')
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}')
run <<'CMD'
# a memory sample 100 s into the sweep, while k6 is running
(sleep 100; docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}' "$NODE" >sweep-stats.txt) &
echo "rates, as 0.2, 0.4, 0.6, 0.8, 0.9, 1.0 and 1.1 times $CAP: $RATES"
k6run sweep sweep "$RATES" ""
grep '^LOAD' sweep.log
CMD
# The knee, by a rule this lab chooses: the first rate whose p95 is more than
# three times the p95 at the lowest rate. The planning rate is the rate before it.
grep '^LOAD' sweep.log | sed 's/.*offered_per_s=\([0-9.]*\).* p95_ms=\([0-9]*\) .*/\1 \2/' >p95.txt
run <<'CMD'
read -r R0 P0 <p95.txt
KNEE=$(awk -v p0="$P0" '$2 > 3*p0 {print $1; exit}' p95.txt)
PLAN=$(awk -v p0="$P0" '$2 > 3*p0 {exit} {r=$1} END{print r}' p95.txt)
echo "p95 at the lowest rate ($R0 per second): $P0 ms; the knee is the first rate above 3 x $P0 = $((3*P0)) ms: ${KNEE:-none} per second"
echo "planning rate, the last rate below the knee: $PLAN requests per second per Pod"
CMD
check "the sweep found a knee" test -n "$KNEE"
check "the planning rate is below the capacity" awk -v p="$PLAN" -v c="$CAP" 'BEGIN{exit !(p < c)}'

echo '## step 19u: coordinated omission, the same 3 s stall under a closed and an open model'
STALLRATE=$(awk -v c="$CAP" 'BEGIN{printf "%.0f", c*0.3}')
run <<'CMD'
echo "the service stalls for 3 s at t=8 s; the open arrivals are $STALLRATE per second and the closed model has 2 users with a 100 ms pause"
k6run stall stall "$STALLRATE" ""
grep '^LOAD' stall.log
CMD
run <<'CMD'
awk -v r="$STALLRATE" 'BEGIN{printf "requests that arrive during a 3 s stall at %s per second: %.0f of %.0f in the run\n", r, r*3, r*20}'
CMD

echo '## step 19v: headroom for N+1 and for the loss of a zone, from the planning rate'
run <<'CMD'
PEAK=600 PODS_PER_NODE=4 ZONES=3
awk -v plan="$PLAN" -v peak="$PEAK" -v ppn="$PODS_PER_NODE" -v z="$ZONES" '
function ceil(x) { return (x == int(x)) ? x : int(x) + 1 }
BEGIN {
  pods = ceil(peak / plan); nodes = ceil(pods / ppn)
  printf "peak %d requests per second at %.1f per Pod (the planning rate): %d Pods\n", peak, plan, pods
  printf "at %d Pods per node: %d nodes with no headroom\n", ppn, nodes
  printf "N+1, one node may fail: %d nodes, and %d Pods still fit on the %d that are left\n", nodes + 1, pods, nodes
  zpods = ceil(pods / (z - 1)); total = zpods * z; znodes = ceil(zpods / ppn)
  printf "one of %d zones may fail: the other %d must hold %d Pods, so each zone runs %d Pods, %d in all\n", z, z - 1, pods, zpods, total
  printf "  %d Pods fit on %d nodes, so %d nodes in all (%.0f%% more than %d)\n", zpods, znodes, znodes * z, 100 * (znodes * z - nodes) / nodes, nodes
  printf "  load per Pod: %.1f with every zone up, %.1f after the loss (planning rate %.1f)\n", peak / total, peak / (zpods * (z - 1)), plan
}'
CMD

echo '## step 19w: a predict_linear alert on a filling volume, and the static alert for comparison'
cat >volsim.py <<'PY'
import http.server, os, threading, time

VOLUMES = {"filling": "/fill", "steady": "/steady"}

def fill():                                     # 1 MiB per second until the volume is full
    i = 0
    while True:
        try:
            with open(f"/fill/f{i}", "wb") as f:
                f.write(b"x" * 1048576)
            i += 1
        except OSError:
            return
        time.sleep(1)

class Metrics(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        lines = []
        for name, path in VOLUMES.items():
            s = os.statvfs(path)
            lines.append(f'lab_volume_available_bytes{{volume="{name}"}} {s.f_bavail * s.f_frsize}')
            lines.append(f'lab_volume_size_bytes{{volume="{name}"}} {s.f_blocks * s.f_frsize}')
        body = ("\n".join(lines) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")   # Prometheus 3 refuses a blank one
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass

with open("/steady/base", "wb") as f:           # the second volume holds 10 MiB and never grows
    f.write(b"x" * 10 * 1048576)
threading.Thread(target=fill, daemon=True).start()
http.server.HTTPServer(("", 9100), Metrics).serve_forever()
PY
cat >rules.yml <<'YAML'
groups:
  - name: lab-volume
    rules:
      # Fires when the straight line through the last 30 s reaches zero within 40 s.
      - alert: VolumeFillsSoon
        expr: predict_linear(lab_volume_available_bytes[30s], 40) < 0
        for: 10s
      # The static alert: fires only when under 10% is left.
      - alert: VolumeBelowTenPercent
        expr: lab_volume_available_bytes / lab_volume_size_bytes < 0.10
        for: 10s
YAML
cat >prometheus.yml <<'YAML'
global: {scrape_interval: 5s, evaluation_interval: 5s}
rule_files: [/etc/prometheus/rules.yml]
scrape_configs:
  - job_name: volsim
    static_configs: [{targets: ["volsim:9100"]}]
YAML
cat >mon.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p06-06-load}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p06-06-load}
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
        - name: config
          configMap: {name: prom-config}
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: volsim, namespace: p06-06-load}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: volsim, namespace: p06-06-load}
spec:
  replicas: 1
  selector: {matchLabels: {app: volsim}}
  template:
    metadata: {labels: {app: volsim}}
    spec:
      serviceAccountName: volsim
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: ${PY_IMAGE}
          command: ["python", "-I", "/app/volsim.py"]
          env: [{name: PYTHONDONTWRITEBYTECODE, value: "1"}]
          ports: [{containerPort: 9100}]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}    # the memory-backed volumes count against it
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: app, mountPath: /app, readOnly: true}
            - {name: fill, mountPath: /fill}
            - {name: steady, mountPath: /steady}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: app
          configMap: {name: volsim-app}
        - name: fill
          emptyDir: {medium: Memory, sizeLimit: 100Mi}
        - name: steady
          emptyDir: {medium: Memory, sizeLimit: 100Mi}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: volsim, namespace: p06-06-load}
spec:
  selector: {app: volsim}
  ports: [{port: 9100}]
YAML
run <<'CMD'
cat rules.yml
CMD
run <<'CMD'
kubectl -n "$NS" create configmap prom-config --from-file=prometheus.yml --from-file=rules.yml
kubectl -n "$NS" create configmap volsim-app --from-file=volsim.py
# Prometheus starts first, so the volume fills while it is already scraping.
envsubst '$PROM_IMAGE $PY_IMAGE' <mon.yaml | kubectl apply -f - | grep -E 'deployment|service/'
kubectl -n "$NS" rollout status deploy/prom --timeout=240s
kubectl -n "$NS" rollout status deploy/volsim --timeout=240s
CMD
# prom_q QUERY: the first value of an instant query, or nothing.
prom_q() {
  kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data "query=$1" http://localhost:9090/api/v1/query 2>/dev/null |
    jq -r '.data.result[0].value[1] // empty'
}
echo '$ (every 10 s) avail is the filling volume, predicted is predict_linear(avail[30s], 40), then the two alerts'
START=$(date +%s); T_PRED=; T_STATIC=; T_FULL=
for i in $(seq 1 14); do
  sleep 10
  t=$(( $(date +%s) - START ))
  avail=$(prom_q 'lab_volume_available_bytes{volume="filling"}')
  if [ -z "$avail" ] && [ "$i" -le 2 ]; then
    echo "DIAG no value yet"; kubectl -n "$NS" get pods; kubectl -n "$NS" logs deploy/volsim --tail=5
    kubectl -n "$NS" exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/targets | head -c 600; echo
    kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data 'query=lab_volume_available_bytes' http://localhost:9090/api/v1/query | head -c 400; echo
  fi
  pred=$(prom_q 'predict_linear(lab_volume_available_bytes{volume="filling"}[30s], 40)')
  steady=$(prom_q 'lab_volume_available_bytes{volume="steady"}')
  a1=$(prom_q 'count(ALERTS{alertname="VolumeFillsSoon",alertstate="firing"})')
  a2=$(prom_q 'count(ALERTS{alertname="VolumeBelowTenPercent",alertstate="firing"})')
  [ -n "$a1" ] && [ -z "$T_PRED" ] && T_PRED=$t
  [ -n "$a2" ] && [ -z "$T_STATIC" ] && T_STATIC=$t
  [ -n "$avail" ] && awk -v v="$avail" 'BEGIN{exit !(v < 1048576)}' && [ -z "$T_FULL" ] && T_FULL=$t
  printf 't=%3ds avail=%5.1f MiB predicted_in_40s=%7.1f MiB steady_avail=%5.1f MiB predictive_alert=%s static_alert=%s\n' \
    "$t" "$(awk -v v="${avail:-0}" 'BEGIN{print v/1048576}')" "$(awk -v v="${pred:-0}" 'BEGIN{print v/1048576}')" \
    "$(awk -v v="${steady:-0}" 'BEGIN{print v/1048576}')" "$([ -n "$a1" ] && echo firing || echo no)" "$([ -n "$a2" ] && echo firing || echo no)"
  [ -n "$T_STATIC" ] && [ $((t - T_STATIC)) -ge 10 ] && break
done
echo "predictive alert firing at t=${T_PRED:-never}s, static alert at t=${T_STATIC:-never}s, volume nearly full at t=${T_FULL:-not yet}s"
echo
run <<'CMD'
kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data 'query=count(ALERTS{alertname="VolumeFillsSoon",alertstate="firing",volume="steady"})' http://localhost:9090/api/v1/query | jq -c '.data.result'
CMD
check "the predictive alert fired" test -n "$T_PRED"
check "the static alert fired" test -n "$T_STATIC"
check "the predictive alert fired before the static alert" test -n "$T_PRED" -a -n "$T_STATIC" -a "${T_PRED:-999}" -lt "${T_STATIC:-0}"
check "the steady volume never fired the predictive alert" test -z "$(prom_q 'count(ALERTS{alertname="VolumeFillsSoon",alertstate="firing",volume="steady"})')"

echo '## step 19x: the footprint, with every workload of the lab still running'
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
echo "node container 100 s into the sweep (k6 running): $(cat sweep-stats.txt)"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
cat /proc/pressure/memory
CMD

echo '## step 19y: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=180s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo '## done'
exit $((FAILS > 0))
