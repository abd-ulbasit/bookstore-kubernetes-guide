#!/usr/bin/env bash
# Chapter 02.08: gRPC, streaming and a retry storm at the gateway. Tier A (kind).
#
# What it shows, on one kind node with Envoy Gateway. (A) A gRPC client pinned
# to one Pod through a ClusterIP Service, and three fixes with per-Pod request
# counts: a headless Service with dns:/// and round_robin, a GRPCRoute, and the
# server's MaxConnectionAge sending GOAWAY. (B) A Server-Sent Events stream
# through the gateway: the default 15 second route timeout, the timeouts that
# fix it, a stream idle timeout and heartbeats, an nginx hop that buffers, and
# what the stream sees when its backend Pod is deleted (three kinds of server)
# or the gateway Pod is. (C) A retry storm against a failing backend, counted
# as upstream requests: no retries, three retries, a retry budget, then one bad
# Pod among three with retries only and with outlier detection, and a circuit
# breaker limit. (D) ingress2gateway run on 02.04's Ingress.
#
# What it creates. It runs only against a fresh kind cluster that it owns or was
# given: the kubectl context must start with kind-, and the cluster must hold no
# Gateway API CRD, no envoy-gateway-system and no p02-08-app (a preflight exits
# 2). It installs Envoy Gateway
# v1.10.1 (namespace envoy-gateway-system, labelled restricted first, plus its
# CRDs and the Gateway API v1.6.1 CRDs that the release bundles) and creates
# one namespace, p02-08-app, labelled restricted, with a default-deny ingress
# NetworkPolicy and explicit allows, one ServiceAccount, and small Python
# Deployments that carry the section 1 baseline. The servers are stdlib Python
# or grpcio 1.86.0 (installed by an initContainer from hashed wheels) in a
# python:3.13-slim image pinned by digest. It deletes all of it at the end,
# unless LAB_KEEP is set: `make lab-check CH=02.08` reads what it leaves. A
# kind node is a container on the machine that runs kind, so the last step
# reads docker stats for it. Nothing here reaches a cloud account.
#
# The cluster. The harness builds it from kind/cluster-restricted-default.yaml
# with etcd running unsafe-no-fsync: the lab cluster is disposable and the lab
# host's disk is slow, so the fsync is skipped. Never set it on a cluster whose
# data you need. NetworkPolicy here restricts ingress only, so the pip install
# can reach PyPI; 02.06 owns egress policy.
#
# Tools. ingress2gateway v1.2.0 is downloaded at a pinned release and checked
# against the SHA-256 in the release's checksums.txt. The Envoy Gateway install
# manifest is checked against the digest GitHub publishes for the asset. kubectl
# and docker are taken from the machine. Third-party images are pinned by digest.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local line; : >"$work/last.txt"; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null | tee -a "$work/last.txt"; done; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
last_has() { grep -Eq "$1" "$work/last.txt"; }
# accepted KIND NAME: the route or policy reports Accepted=True for its current generation
accepted() {
  local g o t
  g=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.metadata.generation}' 2>/dev/null)
  o=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].observedGeneration}{.status.ancestors[*].conditions[?(@.type=="Accepted")].observedGeneration}' 2>/dev/null)
  t=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].status}{.status.ancestors[*].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
  [ -n "$g" ] && [ "$g" = "$o" ] && [ "$t" = True ]
}
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

EG_V=v1.10.1
EG_SHA=fee298f4b50aecf1e61a356ca89df7efa12b07e897ed1e1a86f57e9fbe0ffb70
EG_IMG=docker.io/envoyproxy/gateway@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd # v1.10.1
I2G_V=v1.2.0
PY=python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # python:3.13-slim
NGINX=nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55 # 1.31.11-alpine
NS=p02-08-app
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin code
export PATH="$work/bin:$PATH"
cleanup() {
  if [ "$have_cluster" = 1 ] && [ -z "${LAB_KEEP:-}" ]; then
    kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete gatewayclass p02-08-eg --ignore-not-found >/dev/null 2>&1
    kubectl delete -f "$work/install.yaml" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
have_cluster=0
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s); case "$(uname -m)" in x86_64|amd64) arch=x86_64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  Linux-x86_64) I2G_SHA=9aaef850521a6b217bc358fc2267429629990dfe624ede601178c73f32ccad6d ;;
  Linux-arm64)  I2G_SHA=f8d298723da7a32782adb15dc110d14a9de7eb7c9ff2f7e46068c96cdd77b8d2 ;;
  Darwin-arm64) I2G_SHA=de81a23fbc9decb8668a11c06d2148e42687befae956c9b645ba71550d86c13c ;;
  Darwin-x86_64) I2G_SHA=e83436f80487e755262268f240aba6c388d31f7a3909dcb06f9f08d0589a1d86 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
# Preflight: the lab brings its own Gateway API CRDs (Envoy Gateway's bundled v1.6.1
# experimental set) and removes them at the end, so it needs a cluster that holds no
# Gateway API CRD, no envoy-gateway-system and no p02-08-app. A cluster that ran 02.05
# has v1.7.0 standard CRDs, which the bundle's safe-upgrades policy refuses to replace.
if kubectl get crd -o name 2>/dev/null | grep -q '\.gateway\.networking\.k8s\.io$'; then echo "refusing to run: Gateway API CRDs already exist on this cluster; use a fresh kind cluster (the lab installs and then deletes its own)" >&2; exit 2; fi
for n in envoy-gateway-system p02-08-app; do
  if kubectl get ns "$n" >/dev/null 2>&1; then echo "refusing to run: namespace $n already exists; use a fresh kind cluster" >&2; exit 2; fi
done
k() { kubectl -n $NS "$@"; }
lg() { kubectl -n $NS exec deploy/lg -c app -- python -u /code/lg.py "$@"; }

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
tgz=ingress2gateway_${os}_${arch}.tar.gz
base=https://github.com/kubernetes-sigs/ingress2gateway/releases/download/$I2G_V
curl -fsSL --retry 5 -o "$tgz" "$base/$tgz" && pub=$(curl -fsSL --retry 5 "$base/checksums.txt" | awk -v f="$tgz" '$2==f{print $1}')
got=$(sha256_of "$tgz")
if [ "$got" = "$I2G_SHA" ] && [ "$pub" = "$I2G_SHA" ]; then echo "ingress2gateway $I2G_V: sha256 ${I2G_SHA:0:16}... matches the pin and checksums.txt"; else echo "ingress2gateway: CHECKSUM MISMATCH"; exit 2; fi
mkdir i2g && tar -xzf "$tgz" -C i2g && mv i2g/ingress2gateway bin/
curl -fsSL --retry 5 -o install.yaml "https://github.com/envoyproxy/gateway/releases/download/$EG_V/install.yaml"
pub=$(curl -fsSL --retry 5 "https://api.github.com/repos/envoyproxy/gateway/releases/tags/$EG_V" | python3 -c "import json,sys; print([a['digest'] for a in json.load(sys.stdin)['assets'] if a['name']=='install.yaml'][0].split(':')[1])" 2>/dev/null)
got=$(sha256_of install.yaml)
if [ "$got" = "$EG_SHA" ] && [ "$pub" = "$EG_SHA" ]; then echo "envoy gateway $EG_V install.yaml: sha256 ${EG_SHA:0:16}... matches the pin and the digest GitHub publishes"; else echo "install.yaml: CHECKSUM MISMATCH (got ${got:0:16}, published ${pub:0:16})"; exit 2; fi
echo
run <<'CMD'
kubectl version --client | head -1; ingress2gateway version | head -1
CMD

echo '## step 2: Envoy Gateway, installed into a namespace labelled restricted first'
sed -i.bak "s#image: envoyproxy/gateway:$EG_V#image: $EG_IMG#" install.yaml
have_cluster=1
kubectl create namespace envoy-gateway-system >/dev/null 2>&1
kubectl label namespace envoy-gateway-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
run <<'CMD'
grep -c 'image: docker.io/envoyproxy/gateway@sha256' install.yaml; kubectl apply --server-side --force-conflicts -f install.yaml 2>&1 | grep -c ' serverside-applied'
CMD
kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-gateway --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl -n envoy-gateway-system get deploy envoy-gateway
kubectl get crd grpcroutes.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io -o custom-columns='NAME:.metadata.name,BUNDLE:.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version,CHANNEL:.metadata.annotations.gateway\.networking\.k8s\.io/channel'
kubectl explain httproute.spec.rules.retry --api-version=gateway.networking.k8s.io/v1 | sed -n 1,12p
CMD

echo "## step 3: the namespace, the code, the policies and the workloads"
cat >code/requirements.txt <<'TXT'
grpcio==1.86.0 --hash=sha256:a7d969459deb815cbb8e2a3c3a445df1836c55c32f2a94f208bb09c9ce8d4580 --hash=sha256:7142c2f150e6196367fc85ad83b5b56c9bdef987bd05eecadf7f112d93e43f76
typing-extensions==4.16.0 --hash=sha256:481caa481374e813c1b176ada14e97f1f67a4539ce9cfeb3f350d78d6370c2e8
TXT
cat >code/srv_grpc.py <<'PY'
# A gRPC server with no generated code: one unary method that answers with the Pod's name.
import os, threading
from concurrent import futures
import grpc
pod, age = os.environ["POD_NAME"], int(os.environ.get("MAX_AGE_MS", "0"))
who = lambda req, ctx: pod.encode()
opts = [("grpc.max_connection_age_ms", age), ("grpc.max_connection_age_grace_ms", 5000)] if age else []
srv = grpc.server(futures.ThreadPoolExecutor(8), options=opts)
srv.add_generic_rpc_handlers((grpc.method_handlers_generic_handler("demo.Whoami", {"Who": grpc.unary_unary_rpc_method_handler(who)}),))
srv.add_insecure_port("0.0.0.0:50051"); srv.start(); srv.wait_for_termination()
PY
cat >code/srv_http.py <<'PY'
# An HTTP server: /sse streams events, any other path answers 200 (MODE=ok) or 503 (MODE=fail),
# /count and /reset are the per-Pod request counter. TERM_MODE is what SIGTERM does.
import json, os, signal, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
POD, MODE, TERM = os.environ["POD_NAME"], os.environ.get("MODE", "ok"), os.environ.get("TERM_MODE", "none")
counts, lock, draining, active = {}, threading.Lock(), threading.Event(), [0]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body):
        b = body.encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def chunk(self, s):
        b = s.encode(); self.wfile.write(b if self.raw else b"%x\r\n%s\r\n" % (len(b), b)); self.wfile.flush()
    def do_GET(self):
        u = urlparse(self.path); q = {k: v[0] for k, v in parse_qs(u.query).items()}; p = u.path
        if p == "/count": return self.reply(200, json.dumps({"pod": POD, "counts": counts}))
        if p == "/reset": counts.clear(); return self.reply(200, "ok")
        with lock: counts[p] = counts.get(p, 0) + 1
        time.sleep(float(q.get("delay", "0")))
        if p.startswith("/sse"): return self.sse(q)
        self.reply(503 if MODE == "fail" else 200, POD + "\n")
    def sse(self, q):
        n, every, beat = int(q.get("n", "10")), float(q.get("every", "1")), float(q.get("beat", "0"))
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Cache-Control", "no-cache")
        self.raw = q.get("raw") == "1"   # raw: no chunking, the end of the body is the close of the connection
        self.send_header("Connection", "close") if self.raw else self.send_header("Transfer-Encoding", "chunked")
        if q.get("xab") == "no": self.send_header("X-Accel-Buffering", "no")
        self.end_headers(); active[0] += 1; self.close_connection = True
        try:
            for i in range(1, n + 1):
                t0 = last = time.time()
                while time.time() - t0 < every:
                    time.sleep(0.1)
                    if draining.is_set(): return self.chunk("event: bye\ndata: %s is draining\n\n" % POD) or self.chunk("")
                    if beat and time.time() - last >= beat: self.chunk(": ping\n\n"); last = time.time()
                self.chunk("id: %d\ndata: %s token %d\n\n" % (i, POD, i))
            self.chunk("event: done\ndata: end\n\n"); self.chunk("")
        finally: active[0] -= 1
def on_term(*a):
    if TERM == "exit": os._exit(0)
    draining.set()
    def later():
        while active[0]: time.sleep(0.2)
        os._exit(0)
    threading.Thread(target=later, daemon=True).start()
if TERM in ("exit", "bye"): signal.signal(signal.SIGTERM, on_term)
ThreadingHTTPServer.request_queue_size = 128
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
PY
cat >code/lg.py <<'PY'
# The client side: gRPC callers, an SSE reader and a concurrent HTTP load generator.
import collections, http.client, json, sys, threading, time, urllib.parse
def fmt(c): return ", ".join("%s: %d" % kv for kv in sorted(c.items()))
def chan(target, rr=False):
    import grpc
    cfg = json.dumps({"loadBalancingConfig": [{"round_robin": {}}]})
    return grpc.insecure_channel(target, options=[("grpc.service_config", cfg)] if rr else [])
def who(ch): return ch.unary_unary("/demo.Whoami/Who")(b"", timeout=10, wait_for_ready=True).decode()
def get(host, path, port=8080, timeout=30):
    c = http.client.HTTPConnection(host, port, timeout=timeout); c.request("GET", path); r = c.getresponse(); b = r.read(); c.close(); return r.status, b
def line(r):  # one line read byte by byte: read() raises IncompleteRead on a cut chunked body, readline() hides it
    b = bytearray()
    while True:
        c = r.read(1)
        if not c: return bytes(b)
        b += c
        if c == b"\n": return bytes(b)
def sse(url):
    u = urllib.parse.urlparse(url); t0 = time.time(); ev = []; bye = done = False; end = "clean"
    try:
        c = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=90); c.request("GET", u.path + "?" + u.query); r = c.getresponse()
        if r.status != 200: return print("status=%d" % r.status)
        while True:
            raw = line(r)
            if not raw: break
            l = raw.decode().strip()
            if "token" in l: ev.append(round(time.time() - t0, 1))
            if l.startswith("event: bye"): bye = True
            if l.startswith("event: done"): done = True
    except Exception as e: end = "cut (%s)" % type(e).__name__
    arr = "arrivals=%s " % ev if len(ev) <= 8 else ""
    print("events=%d %sfirst=%.1fs last=%.1fs done_event=%s bye_event=%s http_end=%s after=%.1fs" % (len(ev), arr, ev[0] if ev else 0, ev[-1] if ev else 0, done, bye, end, time.time() - t0))
def probe(url):
    u = urllib.parse.urlparse(url)
    try: print("reached: HTTP %d" % get(u.hostname, u.path, u.port or 80, timeout=3)[0])
    except Exception as e: print("no answer in 3 s: %s" % type(e).__name__)
def load(hostport, path, n, conc, ips):
    host, port = hostport.split(":"); st = collections.Counter(); lock = threading.Lock(); todo = [n]
    for ip in ips: get(ip, "/reset")
    def w():
        while True:
            with lock:
                if todo[0] <= 0: return
                todo[0] -= 1
            try: s = get(host, path, int(port))[0]
            except Exception as e: s = type(e).__name__
            with lock: st[s] += 1
    t0 = time.time(); ts = [threading.Thread(target=w) for _ in range(conc)]
    [t.start() for t in ts]; [t.join() for t in ts]
    per = {}
    for ip in ips: d = json.loads(get(ip, "/count")[1]); per[d["pod"]] = sum(d["counts"].values())
    tot = sum(per.values())
    print("client requests=%d concurrency=%d statuses=%s" % (n, conc, dict(st)))
    print("upstream requests=%d (%.2f per client request) by Pod: %s" % (tot, tot / n, fmt(per)))
a = sys.argv[1:]
if a[0] == "grpc-one": print(fmt(collections.Counter(who(c) for c in [chan(a[1], a[3:] == ["rr"])] for _ in range(int(a[2])))))
elif a[0] == "grpc-many": print(fmt(collections.Counter(who(chan(a[1])) for _ in range(int(a[2])))))
elif a[0] == "grpc-age":
    c, t0, win = chan(a[1]), time.time(), collections.defaultdict(collections.Counter)
    while time.time() - t0 < int(a[2]): win[int((time.time() - t0) // 5)][who(c)] += 1; time.sleep(0.1)
    for w in sorted(win): print("%3d-%3ds  %s" % (w * 5, w * 5 + 5, fmt(win[w])))
elif a[0] == "sse": sse(a[1])
elif a[0] == "probe": probe(a[1])
elif a[0] == "load": load(a[1], a[2], int(a[3]), int(a[4]), a[5:])
PY
cat >code/nginx.conf <<'CONF'
pid /tmp/nginx.pid;
events {}
http {
  access_log off; error_log /dev/stderr warn;
  client_body_temp_path /tmp/c; proxy_temp_path /tmp/p; fastcgi_temp_path /tmp/f; uwsgi_temp_path /tmp/u; scgi_temp_path /tmp/s;
  server {
    listen 8080;
    location / { proxy_pass http://sse-bye:8080; proxy_http_version 1.1; proxy_set_header Connection ""; }
  }
}
CONF

kubectl create namespace $NS >/dev/null 2>&1
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
kubectl -n $NS create configmap code --from-file=code >/dev/null
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: v1
kind: ServiceAccount
metadata: {name: demo, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-clients-and-gateway, namespace: $NS}
spec:
  podSelector: {matchLabels: {role: server}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchExpressions: [{key: app, operator: In, values: [lg, nginx-hop]}]}
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}
          podSelector: {matchLabels: {app.kubernetes.io/name: envoy}}
YAML

# deploy NAME REPLICAS SCRIPT [ENV=VALUE...]: one Deployment with the section 1 baseline.
# TIER labels the Pods for Services; GRACE is terminationGracePeriodSeconds; PRESTOP is a sleep in seconds.
deploy() {
  local name=$1 rep=$2 script=$3 port=8080 e envs="" init="" pre="" role=server; shift 3
  for e in "$@"; do envs="$envs
            - {name: ${e%%=*}, value: \"${e#*=}\"}"; done
  case "$script" in srv_grpc.py) port=50051 ;; esac
  case "$script" in srv_grpc.py|lg.py) init="
      initContainers:
        - name: pip
          image: $PY
          command: [python, -m, pip, install, --disable-pip-version-check, --no-cache-dir, '--only-binary=:all:', --require-hashes, --target, /pylib, -r, /code/requirements.txt]
          env: [{name: HOME, value: /tmp}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: pylib, mountPath: /pylib}, {name: code, mountPath: /code}]" ;; esac
  [ -n "$PRESTOP" ] && pre="
          lifecycle: {preStop: {exec: {command: [sleep, \"$PRESTOP\"]}}}"
  [ "$script" = lg.py ] && { role=client; script=none; }
  local cmd="[python, -u, /code/$script]" probe="
          readinessProbe: {tcpSocket: {port: $port}, periodSeconds: 2}"
  [ "$script" = none ] && { cmd="[sleep, infinity]"; probe=""; }
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: $NS}
spec:
  replicas: $rep
  selector: {matchLabels: {app: $name}}
  template:
    metadata:
      labels: {app: $name, tier: ${TIER:-$name}, role: $role, app.kubernetes.io/part-of: p02-08}
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: ${GRACE:-30}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}$init
      containers:
        - name: app
          image: $PY
          command: $cmd
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: PYTHONPATH, value: /pylib}$envs
          ports: [{containerPort: $port}]
$probe$pre
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 48Mi}, limits: {memory: 192Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: pylib, mountPath: /pylib}, {name: code, mountPath: /code}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pylib, emptyDir: {}}
        - {name: code, configMap: {name: code}}
YAML
}
# svc NAME SELECTOR PORT [appProtocol] [headless]: a ClusterIP Service, or a headless one
svc() {
  local pn=http; [ -n "$4" ] && pn=grpc
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS}
spec:
  selector: {$2}
  ports: [{name: ${pn}, port: $3, targetPort: $3${4:+, appProtocol: $4}}]${5:+
  clusterIP: None}
YAML
}
deploy lg 1 lg.py
deploy grpc 3 srv_grpc.py
svc grpc 'tier: grpc' 50051 kubernetes.io/h2c
svc grpc-headless 'tier: grpc' 50051 kubernetes.io/h2c headless
GRACE=10 deploy sse-ignore 1 srv_http.py TERM_MODE=none
deploy sse-exit 1 srv_http.py TERM_MODE=exit
PRESTOP=2 deploy sse-bye 1 srv_http.py TERM_MODE=bye
TIER=shop deploy shop-good 2 srv_http.py MODE=ok
TIER=shop deploy shop-bad 1 srv_http.py MODE=fail
for s in sse-ignore sse-exit sse-bye; do svc $s "app: $s" 8080; done
svc shop 'tier: shop' 8080; svc good 'app: shop-good' 8080; svc down 'app: shop-bad' 8080
# the nginx hop: a real nginx, same baseline, config from the ConfigMap
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: nginx-hop, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: nginx-hop}}
  template:
    metadata: {labels: {app: nginx-hop, tier: nginx-hop, role: server, app.kubernetes.io/part-of: p02-08}}
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 101, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: nginx
          image: $NGINX
          args: [nginx, -g, "daemon off;", -c, /code/nginx.conf]
          ports: [{containerPort: 8080}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 16Mi}, limits: {memory: 64Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: code, mountPath: /code}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: code, configMap: {name: code}}
YAML
svc nginx-hop 'app: nginx-hop' 8080
k wait --for=condition=Available deploy --all --timeout=300s >/dev/null 2>&1
run <<'CMD'
k get pods -o wide --no-headers | awk '{print $1, $2, $3}'
CMD
check 'every workload is Ready' k wait --for=condition=Available deploy --all --timeout=5s
echo '# deliberate: lg is on the allow list, sse-bye is not; both call a shop-good Pod'
run <<'CMD'
SG=$(k get pod -l app=shop-good -o jsonpath='{.items[0].status.podIP}'); lg probe http://$SG:8080/count
SG=$(k get pod -l app=shop-good -o jsonpath='{.items[0].status.podIP}'); k exec deploy/sse-bye -c app -- python /code/lg.py probe http://$SG:8080/count
CMD
check 'the allowed client reaches the server and the one outside the allow list gets no answer' bash -c "sed -n 1p '$work/last.txt' | grep -q '^reached: HTTP 200' && sed -n 2p '$work/last.txt' | grep -q '^no answer'"

echo '## step 4: the gateway: an EnvoyProxy with a short drain, a GatewayClass and a Gateway'
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: p02-08-proxy, namespace: envoy-gateway-system}
spec:
  shutdown: {drainTimeout: 20s, minDrainDuration: 5s}
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container: {resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}}
      envoyService: {type: ClusterIP}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: p02-08-eg}
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: p02-08-proxy, namespace: envoy-gateway-system}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw, namespace: $NS}
spec:
  gatewayClassName: p02-08-eg
  listeners: [{name: http, port: 80, protocol: HTTP, allowedRoutes: {namespaces: {from: Same}}}]
YAML
wait_until 240 kubectl -n $NS wait --for=condition=Programmed gateway/gw --timeout=5s
wait_until 120 kubectl -n envoy-gateway-system wait --for=condition=Available deploy -l gateway.envoyproxy.io/owning-gateway-name=gw --timeout=5s
GWSVC=$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
GW=$(kubectl -n envoy-gateway-system get svc $GWSVC -o jsonpath='{.spec.clusterIP}')   # an address, so a stalled DNS lookup cannot enter a timing
run <<'CMD'
k get gateway gw
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{range .items[0].spec.containers[*]}{.name}{"  "}{.image}{"\n"}{end}'
echo "the gateway Service: $GWSVC, a ClusterIP Service on port 80"
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{range .items[0].spec.containers[*]}{.name}{" "}{.securityContext}{"\n"}{end}'
kubectl -n envoy-gateway-system get deploy -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='terminationGracePeriodSeconds={.items[0].spec.template.spec.terminationGracePeriodSeconds}{"\n"}'
CMD

echo '## part A: a gRPC client and a ClusterIP'
echo '## step 5: one channel, 300 calls through the ClusterIP; then 300 channels'
run <<'CMD'
lg grpc-one grpc:50051 300
lg grpc-many grpc:50051 300
CMD
check 'one channel stays on one Pod' bash -c "sed -n 1p '$work/last.txt' | grep -qE '^[^,]*$'"

echo '## step 6: fix one, a headless Service, dns:/// and round_robin on the client'
run <<'CMD'
k get svc grpc grpc-headless -o custom-columns='NAME:.metadata.name,CLUSTER-IP:.spec.clusterIP'
lg grpc-one dns:///grpc-headless.p02-08-app.svc.cluster.local:50051 300 rr
CMD
check 'round_robin spreads over three Pods' bash -c "[ \$(tail -n1 '$work/last.txt' | tr ',' '\n' | wc -l) -eq 3 ]"

echo '## step 7: fix two, a GRPCRoute: the gateway balances each call'
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata: {name: who, namespace: $NS}
spec:
  parentRefs: [{name: gw}]
  rules:
    - matches: [{method: {service: demo.Whoami, method: Who}}]
      backendRefs: [{name: grpc, port: 50051}]
YAML
wait_until 60 accepted grpcroute who
sleep 5
run <<'CMD'
k get grpcroute who -o jsonpath='{.status.parents[0].conditions[*].type}={.status.parents[0].conditions[*].status}{"\n"}'
lg grpc-one $GW:80 300
CMD
check 'the gateway spreads one channel over three Pods' bash -c "[ \$(tail -n1 '$work/last.txt' | tr ',' '\n' | wc -l) -eq 3 ]"

echo '## step 8: fix three, MaxConnectionAge 5 s on the servers: GOAWAY, then a new connection'
k set env deploy/grpc MAX_AGE_MS=5000 >/dev/null
k rollout status deploy/grpc --timeout=240s >/dev/null 2>&1
# an old Pod can still be in the Service just after the rollout reports done, and it ignores SIGTERM for its 30 s grace period: wait until only the three new Pods are left
wait_until 90 bash -c "[ \$(kubectl -n $NS get pod -l tier=grpc -o name | wc -l) -eq 3 ]"
run <<'CMD'
k get deploy grpc -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="MAX_AGE_MS")].value}{"\n"}'
lg grpc-age grpc:50051 40
CMD

echo '## part B: streams through the gateway'
streams() { # streams REQUEST_TIMEOUT_OR_EMPTY
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: streams, namespace: $NS}
spec:
  parentRefs: [{name: gw}]
  rules:
$(for s in sse-ignore sse-exit sse-bye; do printf '    - matches: [{path: {type: PathPrefix, value: /%s}}]\n      backendRefs: [{name: %s, port: 8080}]\n' $s $s; [ -n "$1" ] && printf '      timeouts: {request: %s}\n' "$1"; done)
YAML
  wait_until 60 accepted httproute streams
  sleep 12
}
streams ""
echo '## step 9: a 20 event stream, one event a second, with no timeout set on the route'
run <<'CMD'
lg sse "http://$GW/sse-bye?n=20&every=1"
CMD
check 'the default 15 s route timeout cut the stream' last_has 'done_event=False'

echo '## step 10: the same stream with timeouts.request: 0s on the route'
streams 0s
run <<'CMD'
k get httproute streams -o jsonpath='{.spec.rules[0].timeouts}{"\n"}'
lg sse "http://$GW/sse-bye?n=20&every=1"
CMD
check 'the stream ran to its end' last_has 'events=20 .*done_event=True'

echo '## step 11: a quiet stream, a stream idle timeout of 4 s, then heartbeats'
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata: {name: stream-idle, namespace: $NS}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: streams}]
  timeout: {http: {streamIdleTimeout: 4s}}
YAML
wait_until 60 accepted backendtrafficpolicy stream-idle
sleep 30
run <<'CMD'
lg sse "http://$GW/sse-bye?n=2&every=6"
lg sse "http://$GW/sse-bye?n=2&every=6&beat=2"
CMD
check 'the quiet stream was cut by the idle timeout, the heartbeating one ran to its end' bash -c "head -n1 '$work/last.txt' | grep -q 'events=0 ' && tail -n1 '$work/last.txt' | grep -q 'done_event=True'"

echo '## step 12: where a buffer can be: nginx in front, a chunked or a close-delimited body, X-Accel-Buffering: no'
run <<'CMD'
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1"
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1&raw=1"
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1&raw=1&xab=no"
lg sse "http://$GW/sse-bye?n=8&every=1&raw=1"
CMD
check 'nginx held a close-delimited body until its end, and X-Accel-Buffering: no released it' bash -c "sed -n 2p '$work/last.txt' | grep -q 'first=8.0s' && sed -n 3p '$work/last.txt' | grep -q 'first=1.0s'"

echo '## step 13: delete the backend Pod 5 s into a 30 s stream, for three kinds of server'
kill_during() { # kill_during DEPLOY: stream through the gateway, delete the Pod at 5 s
  printf '$ lg sse "http://$GW/%s?n=30&every=1" &  sleep 5; k delete pod -l app=%s --wait=false\n' "$1" "$1"
  lg sse "http://$GW/$1?n=30&every=1" > "$work/s.txt" 2>&1 &
  sleep 5; k delete pod -l app=$1 --wait=false >/dev/null; wait; cat "$work/s.txt"; echo
  k rollout status deploy/$1 --timeout=120s >/dev/null 2>&1
}
echo '# sse-exit: SIGTERM ends the process at once (a handler that calls exit)'
kill_during sse-exit
echo '# sse-ignore: SIGTERM is ignored (a PID 1 with no handler), grace period 10 s'
kill_during sse-ignore
echo '# sse-bye: a 2 s preStop, then SIGTERM; the server sends an event: bye and ends the stream'
kill_during sse-bye

echo '## step 14: delete the gateway Pod 5 s into a 40 s stream (drainTimeout 20s, minDrainDuration 5s)'
printf '$ lg sse "http://$GW/sse-bye?n=40&every=1" &  sleep 5; kubectl -n envoy-gateway-system delete pod -l gateway.envoyproxy.io/owning-gateway-name=gw --wait=false\n'
lg sse "http://$GW/sse-bye?n=40&every=1" > s.txt 2>&1 &
sleep 5; kubectl -n envoy-gateway-system delete pod -l gateway.envoyproxy.io/owning-gateway-name=gw --wait=false >/dev/null; wait; cat s.txt; echo
sleep 20
wait_until 120 kubectl -n envoy-gateway-system wait --for=condition=Available deploy -l gateway.envoyproxy.io/owning-gateway-name=gw --timeout=5s
sleep 5

echo '## part C: a retry storm, counted at the backends'
shop() { # shop: one HTTPRoute with a path for each pool
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: $1, namespace: $NS}
spec:
  parentRefs: [{name: gw}]
  rules: [{matches: [{path: {type: PathPrefix, value: /$1}}], backendRefs: [{name: $2, port: 8080}]}]
YAML
}
shop down down; shop mixed shop; shop slow good
for r in down mixed slow; do wait_until 60 accepted httproute $r; done
sleep 4
IPS_DOWN=$(k get pod -l app=shop-bad -o jsonpath='{.items[*].status.podIP}')
IPS_ALL=$(k get pod -l tier=shop -o jsonpath='{.items[*].status.podIP}')
IPS_GOOD=$(k get pod -l app=shop-good -o jsonpath='{.items[*].status.podIP}')
export IPS_DOWN IPS_ALL IPS_GOOD
policy() { # policy NAME ROUTE  (the spec fields come on stdin)
  { printf 'apiVersion: gateway.envoyproxy.io/v1alpha1\nkind: BackendTrafficPolicy\nmetadata: {name: %s, namespace: %s}\nspec:\n  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: %s}]\n' $1 $NS $2; cat; } | kubectl apply -f - >/dev/null
  wait_until 60 accepted backendtrafficpolicy $1
  sleep 30   # 10 to 16 s measured the previous policy: the new one reaches Envoy later than Accepted
}
echo '## step 15: a backend that answers 503 after 100 ms: 400 requests, 40 at a time, no retries'
run <<'CMD'
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
CMD
check 'no retries: one upstream request per client request' last_has 'upstream requests=400 '

echo '## step 16: BackendTrafficPolicy retry: numRetries 3 on 5xx'
policy storm down <<'YAML'
  retry: {numRetries: 3, retryOn: {triggers: ["5xx"]}, perRetry: {backOff: {baseInterval: 25ms, maxInterval: 250ms}}}
YAML
run <<'CMD'
k get backendtrafficpolicy storm -o jsonpath='{.spec.retry}{"\n"}'
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
CMD
check 'three retries made the backend take about four times the load' last_has 'upstream requests=1[2-6][0-9][0-9] '

echo '## step 17: the same retries inside a retry budget of 20 percent of concurrent requests'
policy storm down <<'YAML'
  retry: {numRetries: 3, retryOn: {triggers: ["5xx"]}, perRetry: {backOff: {baseInterval: 25ms, maxInterval: 250ms}}}
  circuitBreaker: {retryBudget: {percent: {numerator: 20}, minRetryConcurrency: 3}}
YAML
run <<'CMD'
k get backendtrafficpolicy storm -o jsonpath='{.spec.circuitBreaker}{"\n"}'
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
CMD
check 'the retry budget kept the backend under twice the client load' last_has 'upstream requests=([4-7][0-9][0-9]) '

echo '## step 18: one bad Pod among three (shop-good x2, shop-bad x1), two retries, no outlier detection'
policy storm2 mixed <<'YAML'
  retry: {numRetries: 2, retryOn: {triggers: ["5xx"]}}
YAML
run <<'CMD'
lg load $GW:80 "/mixed" 300 30 $IPS_ALL
CMD

echo '## step 19: the same with passive health checking: eject a Pod after 3 consecutive 5xx for 30 s'
policy storm2 mixed <<'YAML'
  retry: {numRetries: 2, retryOn: {triggers: ["5xx"]}}
  healthCheck: {passive: {consecutive5XxErrors: 3, interval: 1s, baseEjectionTime: 30s, maxEjectionPercent: 50}}
YAML
run <<'CMD'
k get backendtrafficpolicy storm2 -o jsonpath='{.spec.healthCheck}{"\n"}'
lg load $GW:80 "/mixed" 300 30 $IPS_ALL
CMD
check 'the bad Pod was ejected after a handful of requests' last_has 'shop-bad-[a-z0-9-]+: [0-9]{1,2},'

echo '## step 20: a circuit breaker limit: 10 requests in flight, the rest refused; 40 clients send a 1 s request'
policy limit slow <<'YAML'
  circuitBreaker: {maxParallelRequests: 10}
YAML
run <<'CMD'
lg load $GW:80 "/slow?delay=1" 40 40 $IPS_GOOD
CMD
policy limit slow <<'YAML'
  circuitBreaker: {maxParallelRequests: 5}
YAML
run <<'CMD'
lg load $GW:80 "/slow?delay=1" 40 40 $IPS_GOOD
CMD

echo '## step 21: the migration tool, on 02.04 Ingress (the Traefik one), run locally'
run <<'CMD'
ingress2gateway print --no-color --providers traefik --input-file "$REPO/full-guide/examples/bookstore/raw-manifests/50-ingress-traefik.yaml" 2>&1 | grep -v '^$\|generator\|^status\|parents: \[\]'
ingress2gateway print --no-color --providers traefik --input-file "$REPO/full-guide/examples/bookstore/raw-manifests/50-ingress-traefik.yaml" 2>/dev/null | grep -c 'URLRewrite\|replacePath'
CMD

echo '## step 22: the footprint of the whole lab, measured'
cname=${ctx#kind-}
run <<'CMD'
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker stats --no-stream --format '{{.Name}}  memory {{.MemUsage}}  cpu {{.CPUPerc}}' "$n"; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do printf 'memory.peak of the node container (includes page cache): '; docker exec "$n" cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}'; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker exec "$n" crictl stats 2>/dev/null | awk 'NR>1{v=$4; u=v; gsub(/[0-9.]/,"",u); n=v+0; if(u=="kB")n/=1024; else if(u=="B")n/=1048576; else if(u=="GB")n*=1024; s+=n; c++} END{printf "%d containers, working sets add up to about %.0f MiB\n", c, s}'; done
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory here"
CMD

echo '## step 23: cleanup'
if [ -n "${LAB_KEEP:-}" ]; then
  echo 'LAB_KEEP is set: everything stays in the cluster'
else
  kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete gatewayclass p02-08-eg --ignore-not-found >/dev/null 2>&1
  kubectl delete -f install.yaml --ignore-not-found --wait=false >/dev/null 2>&1
fi
have_cluster=0
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
