#!/usr/bin/env bash
# Chapter 12.14: autoscaling and cold start for inference. Tier A (kind).
# HEAVY: it makes two kind clusters one after the other and runs on a
# GitHub-hosted runner when the harness runs it (cluster=none).
#
# What it shows. Part A (one node): an HPA and a KEDA ScaledObject following
# vllm:num_requests_waiting of a simulated vLLM server under a k6 ramp, with a
# target worked from 12.13's knee; scale to zero and the latency of the first
# request; the fallback when Prometheus stops; a ScaledJob that runs one Job
# per batch item; a Pod outside the NetworkPolicy list refused on /metrics.
# Part B (1 control plane and 2 workers, and a registry
# container): weights shipped as an image volume with the pull timed; the same
# image pulled by two nodes at once; three Pods on one node; a pre-pull
# DaemonSet; a startupProbe sized from the measured start.
#
# The engine in Part A is llm-d-inference-sim v1.1.0. Its latencies and its
# --startup-duration are CONFIGURED, not measured on any model. The weights in
# Part B are random bytes (320 MiB), and the "engine" there is busybox: it
# really reads the real volume, then waits a configured warm-up. The chapter
# says so wherever a number is read.
#
# What it creates. Two kind clusters, p12-14-a and p12-14-b, each in its own
# kubeconfig file, and one registry container, p12-14-registry, on the kind
# docker network. It refuses to run if any of these exists, and it checks that
# the kubectl context starts with kind-. Namespaces p12-14-infer, p12-14-keda
# and p12-14-adapter (Part A) and p12-14-weights (Part B) are labelled
# restricted: nothing needs more, and an image volume passes `restricted`.
# Every workload carries the section 1 baseline. Both clusters and the
# registry are deleted at the end. Nothing here reaches a cloud account.
#
# The clusters. etcd runs with unsafe-no-fsync: the lab clusters are disposable
# and the lab host's disk is slow. Never set it on a cluster whose data you
# need. The Pod Security default is the one of examples/security-lab/kind/.
#
# Tools. kind, kubectl and Helm are downloaded at a pinned release and checked
# against the SHA-256 published beside it. Third-party images are pinned by
# digest. Needs docker (a local engine: the script runs docker exec against the
# node containers), jq, curl, python3, awk and envsubst.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
need() { "$@" >/dev/null 2>&1 || { echo "stopping: $* failed" >&2; diag; exit 3; }; }
# diag: what a failed step leaves behind, for the transcript's reader.
diag() { kubectl -n p12-14-infer exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/targets 2>/dev/null | jq -c '.data.activeTargets[] | {job: .labels.job, health, lastError}' 2>/dev/null | head -6; kubectl -n p12-14-infer logs deploy/prom --tail=400 2>&1 | grep -i -m4 'dns\|error' | cut -c1-260; kubectl -n p12-14-infer exec deploy/prom -- nslookup sim-hpa-pods.p12-14-infer.svc.cluster.local 2>&1 | tail -4; kubectl -n p12-14-infer get endpoints sim-hpa-pods 2>&1 | cut -c1-120; kubectl get pods -A --no-headers 2>&1 | grep -E 'p12-14|Pending|Error|CrashLoop' | head -20; kubectl get events -A --sort-by=.lastTimestamp 2>&1 | grep -E 'Warning' | tail -8 | cut -c1-220; }
# now_ms: a monotonic clock in milliseconds (the machine's uptime, 10 ms steps). A wall clock can be
# stepped by time sync during a run, and a first recording once printed a negative duration.
now_ms() { local up _; if [ -r /proc/uptime ]; then read -r up _ </proc/uptime; echo "${up/./}0"; else python3 -c 'import time; print(time.monotonic_ns() // 1000000)'; fi; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v4.3.3
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
SIM_IMAGE=ghcr.io/llm-d/llm-d-inference-sim:v1.1.0@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 # 2.4.0
PROM_IMAGE=quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
PY_IMAGE=python:3.13-alpine@sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d # 3.13.18
BUSYBOX=busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 # 1.37.0
REGISTRY_IMAGE=registry:3@sha256:478f5cb50b0be69cec368703677c25cfc92f69b47dc35ad0d79f797f461f00d2 # 3.1.2
export SIM_IMAGE K6_IMAGE PROM_IMAGE PY_IMAGE BUSYBOX

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in jq curl python3 envsubst awk; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

docker inspect p12-14-registry >/dev/null 2>&1 && { echo "refusing to run: a container named p12-14-registry already exists; remove it first" >&2; exit 2; }
work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export PATH="$work/bin:$PATH"
export HELM_CONFIG_HOME="$work/helm/config" HELM_CACHE_HOME="$work/helm/cache" HELM_DATA_HOME="$work/helm/data"
CLUSTERS=
cleanup() {
  for c in $CLUSTERS; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  docker rm -f p12-14-registry >/dev/null 2>&1
  docker rmi localhost:5001/weights:v1 >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release; the script compares the download with the pin
# and the pin with the published file, so a changed pin and a changed release
# both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4df87b2eb63600185b960efb3eb16524e4cc50a0165555943639fae4ca462637 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=f9159afca8952e25e7fd4f9b74b07cb402b11a6c38c5366f930cfd2ef27f5462 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=5507653dc84c6df03802241446486777b421737ea15cf16f5bc59db8b31244fe ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
get() { # NAME URL PINNED_SHA256 PUBLISHED_URL DEST
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
K="https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch"
get "kind $KIND_V" "$K" "$KIND_SHA" "$K.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
H="https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz"
get "helm $HELM_V" "$H" "$HELM_SHA" "$H.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C bin --strip-components=1 "$os-$arch/helm" && rm helm.tgz
chmod +x bin/kind bin/kubectl bin/helm
echo
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

# mkcluster NAME WORKERS: a kind cluster of its own with Pod Security restricted as the cluster default.
mkcluster() {
  if kind get clusters 2>/dev/null | grep -qx "$1"; then echo "refusing to run: a kind cluster named $1 already exists; delete it first" >&2; exit 2; fi
  cp "$PSA" policies/pod-security-admission.yaml
  { cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $work/policies/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs: [{name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}]
          extraVolumes: [{name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}]
        etcd:
          local:
            extraArgs: [{name: unsafe-no-fsync, value: "true"}]   # lab cluster only: disposable, slow disk
YAML
    for _ in $(seq 1 "$2"); do printf '  - role: worker\n    image: %s\n' "$NODE_IMAGE"; done; } >"$1.yaml"
  export KUBECONFIG="$work/$1.kubeconfig"
  CLUSTERS="$CLUSTERS $1"
  kind create cluster --config "$1.yaml" --kubeconfig "$KUBECONFIG" --wait 240s >"$1.log" 2>&1; grep -E 'Creating cluster|Set kubectl context' "$1.log"
  local ctx; ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster"; tail -8 "$1.log"; exit 2 ;; esac
  kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
}
mkns() { kubectl create namespace "$1" >/dev/null && kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null; }

# ===========================================================================
echo '## part A, step 2: a kind cluster of one node, and the namespaces'
t0=$SECONDS
run <<'CMD'
mkcluster p12-14-a 0
CMD
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
NS=p12-14-infer
for n in $NS p12-14-keda p12-14-adapter; do mkns $n; done
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
kubectl get namespaces -l pod-security.kubernetes.io/enforce=restricted
CMD
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1
helm repo add kedacore https://kedacore.github.io/charts >/dev/null 2>&1
helm repo update >/dev/null 2>&1

echo '## part A, step 3: the workload namespace, with default-deny and the connections the lab needs'
cat >netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-14-infer}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-14-infer}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: clients-egress, namespace: p12-14-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom, front]}]}
  policyTypes: ["Egress"]
  egress:
    - to: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [sim, front]}]}}]
      ports: [{protocol: TCP, port: 8000}, {protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: workloads-ingress, namespace: p12-14-infer}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [sim, front]}]}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [k6, prom, front]}]}}]
      ports: [{protocol: TCP, port: 8000}, {protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prom-ingress, namespace: p12-14-infer}
spec:
  podSelector: {matchLabels: {app: prom}}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{namespaceSelector: {matchExpressions: [{key: kubernetes.io/metadata.name, operator: In, values: [p12-14-keda, p12-14-adapter]}]}}]
      ports: [{protocol: TCP, port: 9090}]
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
CMD

# ---------------------------------------------------------------------------
# Script-only manifests: the engines, the front, Prometheus and the k6 Job.
# One engine template, two Deployments. Both engines scrape as a headless
# Service named NAME-pods (the DNS names Prometheus discovers the Pods by).
cat >sim.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: "${NAME}", namespace: p12-14-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: "${NAME}", namespace: p12-14-infer}
spec:
  replicas: ${REPLICAS}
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
            - --startup-duration=${STARTUP}
          env: [{name: POD_IP, valueFrom: {fieldRef: {fieldPath: status.podIP}}}]   # the engine's KV cache needs its own address
          ports: [{containerPort: 8000, name: http}]
          readinessProbe: {httpGet: {path: /health/ready, port: 8000}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 128Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: "${NAME}", namespace: p12-14-infer}
spec: {selector: {app: sim, sim: "${NAME}"}, ports: [{port: 8000, name: http}]}
---
apiVersion: v1
kind: Service
metadata: {name: "${NAME}-pods", namespace: p12-14-infer}
spec: {clusterIP: None, selector: {app: sim, sim: "${NAME}"}, ports: [{port: 8000, name: http}]}
YAML
# The front stands in for the part of a gateway that stays up when the engines
# are at zero: it counts the requests it holds, holds them until an engine is
# ready, and counts batch items. It is not an activator product (12.14 says so).
cat >front.py <<'PY'
import http.client, os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
HOST, PORT = os.environ["UPSTREAM"].split(":"); PORT = int(PORT)
lock = threading.Lock(); S = {"inflight": 0, "total": 0, "batch": 0}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body, ctype="text/plain"):
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path == "/metrics":
            self.reply(200, ("# TYPE front_inflight_requests gauge\nfront_inflight_requests %d\n# TYPE front_requests_total counter\nfront_requests_total %d\n# TYPE front_batch_pending gauge\nfront_batch_pending %d\n" % (S["inflight"], S["total"], S["batch"])).encode())
        else: self.reply(200, b"ok")
    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path.startswith("/batch"):   # /batch?n=3 sets the backlog, /batch/take removes one item
            with lock:
                if self.path == "/batch/take": ok = S["batch"] > 0; S["batch"] -= 1 if ok else 0
                else: ok = True; S["batch"] = int(self.path.split("n=")[1])
            return self.reply(200 if ok else 204, b"1" if ok else b"")
        with lock: S["inflight"] += 1; S["total"] += 1
        code, body, end = 504, b"no engine became ready in 180 s", time.time() + 180
        try:
            while time.time() < end:
                try:
                    c = http.client.HTTPConnection(HOST, PORT, timeout=60); c.request("POST", self.path, data, {"Content-Type": "application/json"})
                    r = c.getresponse(); b = r.read()
                    if r.status < 500: code, body = r.status, b; break
                except OSError: pass
                time.sleep(0.5)
        finally:
            with lock: S["inflight"] -= 1
        self.reply(code, body, "application/json")
ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
cat >front.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: front, namespace: p12-14-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: front, namespace: p12-14-infer}
spec:
  replicas: 1
  selector: {matchLabels: {app: front}}
  template:
    metadata: {labels: {app: front}}
    spec:
      serviceAccountName: front
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: front
          image: ${PY_IMAGE}
          command: ["python", "/app/front.py"]
          env: [{name: UPSTREAM, value: "sim-keda:8000"}, {name: PYTHONDONTWRITEBYTECODE, value: "1"}]
          ports: [{containerPort: 8080, name: http}]
          readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 2}
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 96Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: app, mountPath: /app, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: app, configMap: {name: front-app}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: front, namespace: p12-14-infer}
spec: {selector: {app: front}, ports: [{port: 8080, name: http}]}
YAML
cat >prometheus.yml <<'YAML'
global: {scrape_interval: 5s, evaluation_interval: 5s}
scrape_configs:
  - job_name: sim-hpa
    dns_sd_configs: [{names: ["sim-hpa-pods.p12-14-infer.svc.cluster.local."], type: A, port: 8000, refresh_interval: 5s}]
    relabel_configs: [{target_label: namespace, replacement: p12-14-infer}, {target_label: service, replacement: sim-hpa}]
  - job_name: sim-keda
    dns_sd_configs: [{names: ["sim-keda-pods.p12-14-infer.svc.cluster.local."], type: A, port: 8000, refresh_interval: 5s}]
    relabel_configs: [{target_label: namespace, replacement: p12-14-infer}]
  - job_name: front
    static_configs: [{targets: ["front.p12-14-infer.svc.cluster.local:8080"], labels: {namespace: p12-14-infer}}]
YAML
cat >prom.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prom, namespace: p12-14-infer}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prom, namespace: p12-14-infer}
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
---
apiVersion: v1
kind: Service
metadata: {name: prom, namespace: p12-14-infer}
spec: {selector: {app: prom}, ports: [{port: 9090, name: http}]}
YAML
cat >load.js <<'JS'
import http from 'k6/http';
const body = JSON.stringify({ model: 'chat-sim', max_tokens: 24, min_tokens: 24, messages: [{ role: 'user', content: 'term ' + Math.random() }] });
const params = { headers: { 'Content-Type': 'application/json' } };
const url = `http://${__ENV.TARGET}/v1/chat/completions`;
export const options = __ENV.MODE === 'once' ? { vus: 1, iterations: 1 }
  : { noConnectionReuse: true,   // a new connection per request, so kube-proxy spreads the users over the replicas that exist now
      scenarios: { ramp: { executor: 'ramping-vus', startVUs: 1, stages: JSON.parse(__ENV.STAGES), gracefulRampDown: '5s' } } };
export default function () {
  const r = http.post(url, body, params);
  if (__ENV.MODE === 'once') console.log(`FIRST ms=${r.timings.duration.toFixed(0)} status=${r.status}`);
}
export function handleSummary(data) {
  if (__ENV.MODE === 'once') return {};
  const v = data.metrics.http_req_duration.values;
  return { stdout: `LOAD requests=${data.metrics.iterations.values.count} p50_ms=${v.med.toFixed(0)} p95_ms=${v['p(95)'].toFixed(0)} failed=${data.metrics.http_req_failed.values.passes}\n` };
}
JS
cat >k6-job.yaml <<'YAML'
apiVersion: batch/v1
kind: Job
metadata: {name: "k6-${RUN}", namespace: p12-14-infer}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
  template:
    metadata: {labels: {app: k6}}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 12345, runAsGroup: 12345, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: k6
          image: ${K6_IMAGE}
          args: ["run", "--quiet", "/scripts/load.js"]
          env:
            - {name: MODE, value: "${MODE}"}
            - {name: TARGET, value: "${TARGET}"}
            - {name: STAGES, value: '${STAGES}'}
            - {name: K6_NO_USAGE_REPORT, value: "true"}
            - {name: HOME, value: /tmp}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: scripts, configMap: {name: k6-script}}, {name: tmp, emptyDir: {}}]
YAML
# k6start RUN MODE TARGET [STAGES]: start a k6 Job. k6wait RUN: wait for it and keep its log.
k6start() {
  export RUN=$1 MODE=$2 TARGET=$3 STAGES=${4:-[]}; envsubst '$RUN $MODE $TARGET $STAGES $K6_IMAGE' <k6-job.yaml | kubectl apply -f - >/dev/null
  wait_until 240 sh -c "[ \"\$(kubectl -n $NS get pod -l job-name=k6-$1 -o jsonpath='{.items[0].status.phase}')\" = Running ]"   # the clock starts when k6 does, not when the image is pulled
}
k6wait() { wait_until 300 sh -c "[ -n \"\$(kubectl -n $NS get job/k6-$1 -o jsonpath='{.status.succeeded}{.status.failed}')\" ]"; kubectl -n $NS logs "job/k6-$1" >"$1.log" 2>&1; }
prom_q() { kubectl -n $NS exec deploy/prom -- wget -qO- --post-data "query=$1" http://localhost:9090/api/v1/query 2>/dev/null | jq -r '.data.result[0].value[1] // empty'; }
spec_is() { [ "$(kubectl -n $NS get deploy "$1" -o jsonpath='{.spec.replicas}')" = "$2" ]; }
ready_is() { [ "$(kubectl -n $NS get deploy "$1" -o jsonpath='{.status.readyReplicas}')" = "$2" ]; }

echo '## part A, step 4: KEDA and prometheus-adapter, installed at pinned versions and digests'
cat >keda-values.yaml <<'YAML'
image:
  keda: {tag: "2.21.0@sha256:81fe6547ce8d1cc29273f887b76507e9b853e5bc1f875ec23fe60061a38ed809"}
  metricsApiServer: {tag: "2.21.0@sha256:255375037fe592732eeb554743aae360c2da88cf0b9b1258d0a987ef885f0881"}
  webhooks: {tag: "2.21.0@sha256:e1969628cca6123e32eea13c47c75817091af2657fa68d9d0d58a8620d1b75b1"}
YAML
cat >adapter-values.yaml <<'YAML'
image:
  # registry.k8s.io/prometheus-adapter/prometheus-adapter:v0.12.0
  tag: "v0.12.0@sha256:932eae60e2bcf9c4660d6442da066ef1a79b4ea7cc232c61c7303069216ca006"
prometheus: {url: http://prom.p12-14-infer.svc, port: 9090}
metricsRelistInterval: 15s          # lab only: the default is 1m
resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 192Mi}}
rules:
  default: false
  custom:
    - seriesQuery: '{__name__="vllm:num_requests_waiting",namespace!="",service!=""}'
      resources: {overrides: {namespace: {resource: namespace}, service: {resource: service}}}
      name: {matches: "^vllm:(.*)$", as: "vllm_${1}"}
      metricsQuery: 'sum(<<.Series>>{<<.LabelMatchers>>}) by (<<.GroupBy>>)'
YAML
kubectl -n $NS create configmap prom-config --from-file=prometheus.yml >/dev/null
kubectl -n $NS create configmap front-app --from-file=front.py >/dev/null
kubectl -n $NS create configmap k6-script --from-file=load.js >/dev/null
export STARTUP=0s REPLICAS=1 NAME=sim-hpa; envsubst '$NAME $REPLICAS $STARTUP $SIM_IMAGE' <sim.yaml | kubectl apply -f - >/dev/null
# sim-keda starts at 1 and the ScaledObject takes it to zero. Its engine answers 503 on
# /health/ready for 10 s after the start (a configured stand-in for loading weights).
export STARTUP=10s REPLICAS=1 NAME=sim-keda; envsubst '$NAME $REPLICAS $STARTUP $SIM_IMAGE' <sim.yaml | kubectl apply -f - >/dev/null
envsubst '$PROM_IMAGE' <prom.yaml | kubectl apply -f - >/dev/null
envsubst '$PY_IMAGE' <front.yaml | kubectl apply -f - >/dev/null
run <<'CMD'
helm install keda kedacore/keda --version 2.21.0 --namespace p12-14-keda -f keda-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
helm install prometheus-adapter prometheus-community/prometheus-adapter --version 5.4.3 --namespace p12-14-adapter -f adapter-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
CMD
need kubectl -n $NS wait --for=condition=Available deploy/prom deploy/front deploy/sim-hpa deploy/sim-keda --timeout=300s
targets_up() { [ "$(prom_q 'count(up == 1)')" = 3 ]; }
wait_until 120 targets_up || diag
check "Prometheus scrapes the front and both engines" targets_up
wait_until 180 sh -c "kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1/namespaces/$NS/services/sim-hpa/vllm_num_requests_waiting | jq -e '.items | length > 0'"
run <<'CMD'
kubectl -n p12-14-infer exec deploy/prom -- wget -qO- http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | .labels.job + " " + .health' | sort
kubectl get apiservice v1beta1.external.metrics.k8s.io v1beta1.custom.metrics.k8s.io -o custom-columns=NAME:.metadata.name,SERVICE:.spec.service.namespace,AVAILABLE:.status.conditions[0].status
kubectl -n p12-14-infer get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready
kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1/namespaces/p12-14-infer/services/sim-hpa/vllm_num_requests_waiting | jq -c '.items[] | {describedObject: .describedObject.name, metricName, value}'
CMD

echo '## part A, step 4a (deliberate): a Pod that is not on the list asks an engine for /metrics'
# The probe runs in its own namespace, which has no policy, so its own egress is open and DNS works.
# The only thing that can stop it is the engines' ingress policy (workloads-ingress), which admits
# only k6, prom and front Pods of p12-14-infer. The control is Prometheus, which is on the list.
mkns p12-14-probe
kubectl apply -f - <<YAML >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: probe, namespace: p12-14-probe}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $BUSYBOX
      command: ["sleep", "600"]
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
kubectl -n p12-14-probe wait --for=condition=Ready pod/probe --timeout=180s >/dev/null 2>&1
run <<'CMD'
kubectl -n p12-14-probe exec probe -- nslookup sim-hpa.p12-14-infer.svc.cluster.local | grep -A1 '^Name'
kubectl -n p12-14-probe exec probe -- wget -T3 -qO- http://sim-hpa.p12-14-infer.svc.cluster.local:8000/metrics | head -2; echo "probe: wget exit code ${PIPESTATUS[0]:-$?}"
kubectl -n p12-14-infer exec deploy/prom -- wget -T3 -qO- http://sim-hpa:8000/metrics | grep -m1 '^vllm:num_requests_waiting'
CMD
check "the probe Pod resolves the engine's Service name" sh -c "kubectl -n p12-14-probe exec probe -- nslookup sim-hpa.p12-14-infer.svc.cluster.local | grep -q '^Name'"
check "the probe Pod's request for /metrics is refused (times out)" sh -c "! kubectl -n p12-14-probe exec probe -- wget -T3 -qO- http://sim-hpa.p12-14-infer.svc.cluster.local:8000/metrics"
check "Prometheus, which is on the list, gets the same /metrics" sh -c "kubectl -n p12-14-infer exec deploy/prom -- wget -T3 -qO- http://sim-hpa:8000/metrics | grep -q '^vllm:num_requests_waiting'"
kubectl delete namespace p12-14-probe --wait=false >/dev/null 2>&1
echo

echo '## part A, step 5: an HPA on the engine queue, and a k6 ramp from 1 to 24 users'
# The target. 12.13's sweep put the knee at 4 users per replica (max-num-seqs 4): with 8 users
# the queue held 4 and p95 doubled. A target of 2 waiting requests per replica holds the queue at
# half the batch. The Object metric is the sum over the Service; AverageValue divides it by the
# replica count. The adapter serves custom.metrics.k8s.io: KEDA owns external.metrics.k8s.io.
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: sim-hpa, namespace: p12-14-infer}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: sim-hpa}
  minReplicas: 1
  maxReplicas: 6
  metrics:
    - type: Object
      object:
        describedObject: {apiVersion: v1, kind: Service, name: sim-hpa}
        metric: {name: vllm_num_requests_waiting}
        target: {type: AverageValue, averageValue: "2"}
  behavior:
    scaleDown: {stabilizationWindowSeconds: 45}   # lab only: the default is 300
YAML
CMD
wait_until 120 sh -c "kubectl -n $NS get hpa sim-hpa -o jsonpath='{.status.conditions[?(@.type==\"ScalingActive\")].status}' | grep -q True"
run <<'CMD'
kubectl -n p12-14-infer get hpa sim-hpa
CMD
STAGES='[{"duration":"15s","target":4},{"duration":"10s","target":24},{"duration":"90s","target":24},{"duration":"5s","target":2},{"duration":"75s","target":2}]'
echo '$ k6 ramp: 15 s to 4 users, 10 s to 24, 90 s at 24, 5 s to 2, 75 s at 2; sampled every 10 s'
k6start ramp ramp sim-hpa:8000 "$STAGES"
T0=$SECONDS; MAXREP=0; NODE=p12-14-a-control-plane; : >ramp-stats.txt
while [ $((SECONDS-T0)) -le 195 ]; do
  rep=$(kubectl -n $NS get deploy sim-hpa -o jsonpath='{.status.replicas}')
  printf 't=%3ss replicas=%s ready=%s waiting_total=%s waiting_per_replica=%s desired=%s\n' "$((SECONDS-T0))" "$rep" \
    "$(kubectl -n $NS get deploy sim-hpa -o jsonpath='{.status.readyReplicas}')" "$(prom_q 'sum(vllm:num_requests_waiting{job="sim-hpa"})')" \
    "$(kubectl -n $NS get hpa sim-hpa -o jsonpath='{.status.currentMetrics[0].object.current.averageValue}')" "$(kubectl -n $NS get hpa sim-hpa -o jsonpath='{.status.desiredReplicas}')"
  [ "${rep:-0}" -gt "$MAXREP" ] && MAXREP=$rep
  [ $((SECONDS-T0)) -ge 70 ] && [ ! -s ramp-stats.txt ] && docker stats --no-stream --format '{{.MemUsage}}' $NODE >ramp-stats.txt
  sleep 10
done
echo
k6wait ramp
run <<'CMD'
grep '^LOAD' ramp.log
kubectl -n p12-14-infer describe hpa sim-hpa | sed -n '/^Events:/,$p' | cut -c1-150
CMD
check "the HPA grew the Deployment past one replica under the ramp" test "$MAXREP" -ge 3
wait_until 120 spec_is sim-hpa 1
check "the HPA went back to one replica once the queue emptied" spec_is sim-hpa 1

echo '## part A, step 6: a ScaledObject on the same signal, to zero, and the first request'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: {name: sim-keda, namespace: p12-14-infer}
spec:
  scaleTargetRef: {name: sim-keda}
  pollingInterval: 5               # lab only: the default is 30
  cooldownPeriod: 20               # lab only: the default is 300
  minReplicaCount: 0
  maxReplicaCount: 4
  fallback: {failureThreshold: 3, replicas: 3}
  triggers:
    - type: prometheus             # what the front holds: the signal that exists at zero
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(front_inflight_requests) or vector(0)
        threshold: "4"             # one replica per 4 requests in flight: the knee
    - type: prometheus             # what the engines report: the queue
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(vllm:num_requests_waiting{job="sim-keda"}) or vector(0)
        threshold: "2"             # the same target as the HPA
YAML
CMD
wait_until 120 spec_is sim-keda 0
run <<'CMD'
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
CMD
check "KEDA took the idle engine to zero" spec_is sim-keda 0
echo '$ one request to the front with no engine running; replicas and readiness each second until the answer'
k6start first once front:8080
T0=$SECONDS; last=
while [ -z "$(kubectl -n $NS get job/k6-first -o jsonpath='{.status.succeeded}{.status.failed}')" ] && [ $((SECONDS-T0)) -lt 120 ]; do
  st="replicas=$(kubectl -n $NS get deploy sim-keda -o jsonpath='{.spec.replicas}') ready=$(kubectl -n $NS get deploy sim-keda -o jsonpath='{.status.readyReplicas}')"
  [ "$st" != "$last" ] && { echo "t=+$((SECONDS-T0))s $st"; last=$st; }
  sleep 1
done
k6wait first
echo
run <<'CMD'
sed -n 's/.*msg="\(FIRST [^"]*\)".*/first request after zero: \1/p' first.log
CMD
k6start warm once front:8080; k6wait warm
run <<'CMD'
sed -n 's/.*msg="\(FIRST [^"]*\)".*/second request, an engine running:  \1/p' warm.log
CMD
FIRST_MS=$(sed -n 's/.*FIRST ms=\([0-9]*\).*/\1/p' first.log); WARM_MS=$(sed -n 's/.*FIRST ms=\([0-9]*\).*/\1/p' warm.log)
check "the first request waited longer than the 10 s the engine takes to load" test "${FIRST_MS:-0}" -gt 10000
check "the second request did not wait" test "${WARM_MS:-99999}" -lt 3000
wait_until 120 spec_is sim-keda 0
run <<'CMD'
kubectl -n p12-14-infer get scaledobject sim-keda
CMD

echo '## part A, step 7 (deliberate): Prometheus stops'
run <<'CMD'
kubectl -n p12-14-infer scale deploy/prom --replicas=0
CMD
wait_until 150 spec_is sim-keda 3
run <<'CMD'
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
kubectl -n p12-14-infer get scaledobject sim-keda -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
CMD
wait_until 90 sh -c "kubectl -n $NS get hpa sim-hpa -o jsonpath='{.status.conditions[?(@.type==\"ScalingActive\")].reason}' | grep -q FailedGetObjectMetric"
run <<'CMD'
kubectl -n p12-14-infer get hpa sim-hpa -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
CMD
check "KEDA held the fallback replica count while Prometheus was down" spec_is sim-keda 3
run <<'CMD'
kubectl -n p12-14-infer scale deploy/prom --replicas=1
CMD
need kubectl -n $NS rollout status deploy/prom --timeout=240s
wait_until 120 spec_is sim-keda 0
run <<'CMD'
kubectl -n p12-14-infer get scaledobject sim-keda
kubectl -n p12-14-infer get deploy sim-keda
CMD

echo '## part A, step 8: a ScaledJob, one Job per batch item'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledJob
metadata: {name: batch, namespace: p12-14-infer}
spec:
  pollingInterval: 5
  maxReplicaCount: 3
  successfulJobsHistoryLimit: 5
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prom.p12-14-infer.svc:9090
        query: sum(front_batch_pending) or vector(0)
        threshold: "1"             # one Job per item
  jobTargetRef:
    backoffLimit: 0
    activeDeadlineSeconds: 120
    template:
      metadata: {labels: {app: k6}}
      spec:
        restartPolicy: Never
        automountServiceAccountToken: false
        securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
        containers:
          - name: item
            image: busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
            command: ["sh", "-c", "wget -qO- --post-data '' http://front:8080/batch/take >/dev/null && wget -qO- --header 'Content-Type: application/json' --post-data '{\"model\":\"chat-sim\",\"max_tokens\":24,\"min_tokens\":24,\"messages\":[{\"role\":\"user\",\"content\":\"batch item\"}]}' http://sim-hpa:8000/v1/chat/completions >/dev/null && echo done"]
            resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
CMD
run <<'CMD'
kubectl -n p12-14-infer exec deploy/front -- python -c "import urllib.request as u; print(u.urlopen(u.Request('http://localhost:8080/batch?n=3', data=b'')).status)"
CMD
wait_until 180 sh -c "[ \"\$(kubectl -n $NS get jobs -l scaledjob.keda.sh/name=batch -o jsonpath='{.items[*].status.succeeded}' | wc -w)\" -ge 3 ]"
run <<'CMD'
kubectl -n p12-14-infer get jobs -l scaledjob.keda.sh/name=batch
kubectl -n p12-14-infer logs -l scaledjob.keda.sh/name=batch --tail=1 | sort | uniq -c
CMD
check "the ScaledJob ran three Jobs for three items" test "$(kubectl -n $NS get jobs -l scaledjob.keda.sh/name=batch -o jsonpath='{.items[*].status.succeeded}' | wc -w)" = 3

echo '## part A, step 9: the footprint with every workload of Part A up, and teardown'
run <<'CMD'
kubectl get pods -A --no-headers --field-selector=status.phase=Running -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,READY:.status.containerStatuses[0].ready | grep -E '^p12-14'
echo "node container memory at the 24-user plateau, 2 engines, KEDA, adapter and Prometheus up: $(cat ramp-stats.txt)"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' p12-14-a-control-plane
cat /proc/pressure/memory
CMD
run <<'CMD'
kind delete cluster --name p12-14-a
CMD
CLUSTERS=${CLUSTERS/p12-14-a/}

# ===========================================================================
echo '## part B, step 10: a cluster of 1 control plane and 2 workers, and a registry container'
t0=$SECONDS
run <<'CMD'
mkcluster p12-14-b 2
CMD
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
W1=p12-14-b-worker W2=p12-14-b-worker2; NS=p12-14-weights
mkns $NS
need docker run -d --name p12-14-registry --network kind -p 127.0.0.1:5001:5000 "$REGISTRY_IMAGE"
for n in $W1 $W2; do
  docker exec $n mkdir -p /etc/containerd/certs.d/localhost:5001
  printf '[host."http://p12-14-registry:5000"]\n  capabilities = ["pull", "resolve"]\n' | docker exec -i $n sh -c 'cat >/etc/containerd/certs.d/localhost:5001/hosts.toml'
  docker exec $n crictl pull "$BUSYBOX" >/dev/null 2>&1   # the busybox image is not what this part times
done
kubectl apply -f - <<'YAML' >/dev/null
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-14-weights}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
YAML
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,RUNTIME:.status.nodeInfo.containerRuntimeVersion
docker exec p12-14-b-worker cat /etc/containerd/certs.d/localhost:5001/hosts.toml
CMD

echo '## part B, step 11: 320 MiB of random bytes as an image with one layer, pushed to the registry'
mkdir weights && dd if=/dev/urandom of=weights/model.safetensors bs=1M count=320 2>/dev/null
printf 'FROM scratch\nCOPY model.safetensors /model.safetensors\n' >weights/Dockerfile
WSUM=$(sha256_of weights/model.safetensors)
run <<'CMD'
docker build -q --provenance=false --sbom=false -t localhost:5001/weights:v1 weights/ >/dev/null && docker push localhost:5001/weights:v1 2>&1 | tee push.txt | tail -1
CMD
WDIGEST=$(sed -n 's/.*digest: \(sha256:[0-9a-f]*\).*/\1/p' push.txt | tail -1)
getm() { curl -s -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json' "http://localhost:5001/v2/weights/manifests/$1"; }
MANIFEST=$(getm "$WDIGEST")
jq -e .manifests >/dev/null 2>&1 <<<"$MANIFEST" && MANIFEST=$(getm "$(jq -r '.manifests[0].digest' <<<"$MANIFEST")")
WREF=localhost:5001/weights@$WDIGEST
LAYER=$(jq -r '.layers[0].digest' <<<"$MANIFEST"); LSIZE=$(jq -r '.layers[0].size' <<<"$MANIFEST")
run <<'CMD'
jq -c '{layers: [.layers[] | {size, digest}]}' <<<"$MANIFEST"
CMD
check "the registry holds a one-layer image of about 320 MiB" test "${LSIZE:-0}" -gt 300000000
echo "weights reference: $WREF"
echo

# mkpod NAME NODE: a Pod that mounts the weights image as a volume, on one node.
mkpod() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: p12-14-weights, labels: {app: loader}}
spec:
  nodeSelector: {kubernetes.io/hostname: $2}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sh", "-c", "ls -l /weights; sleep 3600"]
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: weights
      image: {reference: $WREF, pullPolicy: IfNotPresent}
    - {name: tmp, emptyDir: {}}
YAML
}
# ready_ms NAME T0: milliseconds from T0 until the Pod is Ready.
ready_ms() { kubectl -n $NS wait --for=condition=Ready "pod/$1" --timeout=300s >/dev/null 2>&1; echo $(( $(now_ms) - $2 )); }
# evict: delete the loader Pods and remove the weights image from both workers.
evict() { kubectl -n $NS delete pod -l app=loader --wait=true >/dev/null 2>&1; for n in $W1 $W2; do docker exec $n crictl rmi "$WREF" >/dev/null 2>&1; done; }
blob_gets() { docker logs p12-14-registry 2>&1 | grep "http.request.method=GET" | grep -c "blobs/$LAYER"; }
blob_bytes() { docker logs p12-14-registry 2>&1 | grep "http.request.method=GET" | grep "blobs/$LAYER" | grep -o 'http.response.written=[0-9]*' | cut -d= -f2 | awk '{s+=$1} END{print s+0}'; }

echo '## part B, step 12: one Pod mounts the weights as an image volume; the first pull, timed'
G0=$(blob_gets); B0=$(blob_bytes); T=$(now_ms); mkpod loader-1 $W1; MS=$(ready_ms loader-1 $T); G1=$(blob_gets); B1=$(blob_bytes); ONE_MS=$MS; ONE_GETS=$((G1 - G0))
run <<'CMD'
echo "Pod Ready $ONE_MS ms after the apply; the layer is $LSIZE bytes; the registry served $((B1 - B0)) bytes in $ONE_GETS requests"
kubectl -n p12-14-weights get pod loader-1 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n p12-14-weights logs loader-1
kubectl -n p12-14-weights get events --field-selector involvedObject.name=loader-1 -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | cut -c1-170
CMD
check "the Pod mounted the 320 MiB file from the image volume" sh -c "kubectl -n $NS exec loader-1 -- stat -c %s /weights/model.safetensors | grep -qx 335544320"
check "the mounted file is the file that was built (sha256)" sh -c "[ \"\$(kubectl -n $NS exec loader-1 -- sha256sum /weights/model.safetensors | cut -d' ' -f1)\" = $WSUM ]"
echo '$ a second Pod on the same node, image present: no pull'
T=$(now_ms); mkpod loader-2 $W1; MS=$(ready_ms loader-2 $T)
echo "Pod Ready $MS ms after the apply (the first took $ONE_MS ms)"
echo
echo '## part B, step 13: three Pods at once on one node, the image evicted first: does containerd fetch once?'
evict
# Count the images on the node itself, before any Pod exists. busybox is the positive control:
# if crictl printed nothing, busybox would be missing too and the check would fail.
imgs() { docker exec "$1" crictl images 2>/dev/null; }
run <<'CMD'
imgs $W1 | grep -E 'IMAGE|busybox|weights'
echo "weights images on worker 1 after the eviction, before the Pods: $(imgs $W1 | grep -c weights)"
CMD
check "busybox is listed on worker 1 (the listing works)" sh -c "docker exec $W1 crictl images | grep -q busybox"
check "no weights image is left on worker 1 before the Pods start" sh -c "! docker exec $W1 crictl images | grep -q weights"
G0=$(blob_gets); B0=$(blob_bytes); T=$(now_ms)
for p in a b c; do mkpod loader-$p $W1; done
for p in a b c; do kubectl -n $NS wait --for=condition=Ready pod/loader-$p --timeout=300s >/dev/null 2>&1; done
THREE_MS=$(( $(now_ms) - T )); G1=$(blob_gets); B1=$(blob_bytes)
run <<'CMD'
echo "three Pods on one node, all Ready $THREE_MS ms after the apply; the registry served $((B1 - B0)) bytes in $((G1 - G0)) requests (one pull: $ONE_GETS requests)"
CMD
check "three Pods on one node cost the registry one pull, not three" test "$((G1 - G0))" = "$ONE_GETS"

echo '## part B, step 14: two nodes pull the same image at once'
evict; G0=$(blob_gets); B0=$(blob_bytes); T=$(now_ms)
mkpod loader-w1 $W1; mkpod loader-w2 $W2
( ready_ms loader-w1 $T >m1.txt ) & ( ready_ms loader-w2 $T >m2.txt ) & wait
M1=$(cat m1.txt); M2=$(cat m2.txt); G1=$(blob_gets); B1=$(blob_bytes)
run <<'CMD'
echo "two nodes pulling at once: worker 1 Ready $M1 ms, worker 2 Ready $M2 ms after the apply; the registry served $((B1 - B0)) bytes in $((G1 - G0)) requests"
echo "one node alone (step 12): $ONE_MS ms; one node, three Pods (step 13): $THREE_MS ms"
CMD
check "two nodes cost the registry two pulls" test "$((G1 - G0))" = "$((2 * ONE_GETS))"
echo '$ the single pull again, for the spread between two recordings of the same thing'
evict; T=$(now_ms); mkpod loader-again $W2; AGAIN_MS=$(ready_ms loader-again $T)
echo "one node alone, a second time: $AGAIN_MS ms (the first time: $ONE_MS ms)"
echo

echo '## part B, step 15: a pre-pull DaemonSet, then the Pod that needs the weights'
evict; T=$(now_ms)
run <<'CMD'
kubectl apply -f - <<YAML
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: prepull, namespace: p12-14-weights}
spec:
  selector: {matchLabels: {app: prepull}}
  template:
    metadata: {labels: {app: prepull}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sleep
          image: $BUSYBOX
          command: ["sleep", "infinity"]
          resources: {requests: {cpu: 5m, memory: 4Mi}, limits: {memory: 16Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}]
      volumes:
        - name: weights
          image: {reference: $WREF, pullPolicy: IfNotPresent}
YAML
CMD
need kubectl -n $NS rollout status ds/prepull --timeout=300s; DS_MS=$(( $(now_ms) - T ))
T=$(now_ms); mkpod loader-after $W2; AFTER_MS=$(ready_ms loader-after $T)
run <<'CMD'
echo "DaemonSet Ready on both workers after $DS_MS ms; a Pod that mounts the weights then took $AFTER_MS ms (a cold pull took $ONE_MS ms)"
docker exec p12-14-b-worker2 crictl images 2>/dev/null | grep -E 'IMAGE|weights'
CMD
check "the pre-pulled Pod started faster than the cold pull" test "$AFTER_MS" -lt "$ONE_MS"
kubectl -n $NS delete ds/prepull --wait=true >/dev/null 2>&1; kubectl -n $NS delete pod -l app=loader --wait=true >/dev/null 2>&1

echo '## part B, step 16: a startupProbe sized from the measured load time'
# mkengine NAME PERIOD FAILURES: reads the weights (a sha256 over the whole file), waits a configured
# warm-up (the stand-in for compiling and capturing graphs), then serves /health.
mkengine() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: p12-14-weights, labels: {app: loader}}
spec:
  nodeSelector: {kubernetes.io/hostname: $W2}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: engine
      image: $BUSYBOX
      command: ["sh", "-c", "s=\$(date +%s); sha256sum /weights/model.safetensors >/tmp/sum; echo load_s=\$((\$(date +%s)-s)); sleep 20; echo warm_s=20; mkdir -p /tmp/www; echo ok >/tmp/www/health; exec httpd -f -p 8000 -h /tmp/www"]
      startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: $2, failureThreshold: $3}
      livenessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 5, failureThreshold: 3}
      readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 5}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 64Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      volumeMounts: [{name: weights, mountPath: /weights, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: weights
      image: {reference: $WREF, pullPolicy: IfNotPresent}
    - {name: tmp, emptyDir: {}}
YAML
}
echo '$ (deliberate) a guess: startupProbe every 1 s, 3 failures allowed, so the container gets 3 s'
mkengine guess 1 3
wait_until 120 sh -c "[ \"\$(kubectl -n $NS get pod guess -o jsonpath='{.status.containerStatuses[0].restartCount}')\" -ge 1 ]"
run <<'CMD'
kubectl -n p12-14-weights get pod guess -o jsonpath='restarts={.status.containerStatuses[0].restartCount} ready={.status.containerStatuses[0].ready}{"\n"}'
kubectl -n p12-14-weights get events --field-selector involvedObject.name=guess -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'Unhealthy|Killing' | head -3 | cut -c1-150
CMD
check "the guessed startupProbe killed the container before it could serve" test "$(kubectl -n $NS get pod guess -o jsonpath='{.status.containerStatuses[0].restartCount}')" -ge 1
kubectl -n $NS delete pod guess --wait=true >/dev/null 2>&1
echo '$ measure once with a generous probe (a start that takes as long as it takes)'
mkengine measured 5 60
T=$(now_ms); MEAS_MS=$(ready_ms measured $T)
LOAD_S=$(kubectl -n $NS logs measured | sed -n 's/^load_s=//p' | head -1)
FAILS_NEEDED=$(awk -v ms="$MEAS_MS" 'BEGIN{printf "%d", int((2*ms/1000)/5 + 0.999)}')
run <<'CMD'
kubectl -n p12-14-weights logs measured
echo "Ready $MEAS_MS ms after the apply, of which the volume read took ${LOAD_S}s and the configured warm-up 20 s"
echo "sizing: 2 x $((MEAS_MS / 1000)) s, divided by a 5 s period, rounded up: failureThreshold $FAILS_NEEDED"
CMD
kubectl -n $NS delete pod measured --wait=true >/dev/null 2>&1
mkengine sized 5 "$FAILS_NEEDED"
T=$(now_ms); SIZED_MS=$(ready_ms sized $T)
run <<'CMD'
kubectl -n p12-14-weights get pod sized -o jsonpath='restarts={.status.containerStatuses[0].restartCount} ready={.status.containerStatuses[0].ready}{"\n"}'
kubectl -n p12-14-weights get pod sized -o jsonpath='startupProbe: period {.spec.containers[0].startupProbe.periodSeconds} s, failureThreshold {.spec.containers[0].startupProbe.failureThreshold}, budget {.spec.containers[0].startupProbe.periodSeconds}x{.spec.containers[0].startupProbe.failureThreshold} s{"\n"}'
CMD
check "the sized startupProbe let the engine start with no restart" test "$(kubectl -n $NS get pod sized -o jsonpath='{.status.containerStatuses[0].restartCount}')" = 0

echo '## part B, step 17: the footprint with the registry and both workers up, and teardown'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' p12-14-b-control-plane p12-14-b-worker p12-14-b-worker2 p12-14-registry
cat /proc/pressure/memory
CMD
run <<'CMD'
kind delete cluster --name p12-14-b
docker rm -f p12-14-registry
kind get clusters 2>/dev/null | grep -c '^p12-14' || true
CMD
CLUSTERS=
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
[ "$FAILS" = 0 ] || exit 1
