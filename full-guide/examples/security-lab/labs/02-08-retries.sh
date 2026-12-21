#!/usr/bin/env bash
# Chapter 02.08, retries step: jitter, deadlines and retry amplification. Tier A (kind).
#
# What it shows, on one kind node with Envoy Gateway, against one backend that
# is made to fail. (C) Sixty clients retry in step against a backend that
# answers 503, with exponential backoff and no jitter, then with full jitter:
# the backend's requests are counted in 100 ms windows. (D) A client that gives
# up after 1 s calls a Pod that calls a backend that hangs for 5 s: with no
# deadline passed on, the second hop keeps retrying a request nobody waits for;
# with the remaining time passed in a header, it stops and the backend abandons
# its work. (E) Retries at the client, at the gateway (Envoy Gateway's
# BackendTrafficPolicy) and at the second hop, counted at the backend: 1, 3, 9,
# 27 and, with three retries at each layer, 64 requests for each client request.
# (F) A retry budget at each of the three layers, on the same failing backend.
# It builds on the chapter's own retry storm (steps 15 to 17), which has one
# layer of retries and one budget; this script adds the layers around it.
#
# What it creates. It runs only against a fresh kind cluster that it owns or was
# given: the kubectl context must start with kind-, and the cluster must hold no
# Gateway API CRD, no envoy-gateway-system and no p02-08-retries (a preflight
# exits 2). It installs Envoy Gateway v1.10.1 (namespace envoy-gateway-system,
# labelled restricted first, plus its CRDs and the Gateway API CRDs that the
# release bundles) and creates one namespace, p02-08-retries, labelled
# restricted, with a default-deny ingress NetworkPolicy and explicit allows, one
# ServiceAccount, a Gateway with five HTTPRoutes and four BackendTrafficPolicies,
# and small stdlib Python Deployments (a client, one backend, six second-hop
# servers) that carry the section 1 baseline, in a python:3.13-slim image pinned
# by digest. It deletes all of it at the end. A kind node is a container on the
# machine that runs kind, so the last step reads docker stats for it. Nothing
# here reaches a cloud account.
#
# The cluster. Build it from kind/cluster-restricted-default.yaml, which sets no
# etcd flag, so etcd keeps its default fsync (the recorded runner run did the
# same). A lab host with a slow disk may add etcd unsafe-no-fsync to a
# disposable cluster. Never set it on a cluster whose data you need. The script
# sets no etcd flag itself. NetworkPolicy here restricts ingress only; 02.06
# owns egress policy.
#
# Tools. The Envoy Gateway install manifest is checked against the SHA-256 in
# this script and against the digest GitHub publishes for the release asset; a
# mismatch stops the script before anything is applied. kubectl is taken from
# the machine. Third-party images are pinned by digest.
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
PY=python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # python:3.13-slim
NS=p02-08-retries
work=$(mktemp -d) && cd "$work" || exit 1
mkdir code
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete gatewayclass p02-08-retries-eg --ignore-not-found >/dev/null 2>&1
    kubectl delete -f "$work/install.yaml" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
have_cluster=0
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
# Preflight: the lab brings its own Gateway API CRDs (Envoy Gateway's bundle) and removes them
# at the end, so it needs a cluster that holds none, no envoy-gateway-system and no p02-08-retries.
if kubectl get crd -o name 2>/dev/null | grep -q '\.gateway\.networking\.k8s\.io$'; then echo "refusing to run: Gateway API CRDs already exist on this cluster; use a fresh kind cluster (the lab installs and then deletes its own)" >&2; exit 2; fi
for n in envoy-gateway-system $NS; do
  if kubectl get ns "$n" >/dev/null 2>&1; then echo "refusing to run: namespace $n already exists; use a fresh kind cluster" >&2; exit 2; fi
done
k() { kubectl -n $NS "$@"; }
lg() { kubectl -n $NS exec deploy/lg -c app -- python -u /code/lg.py "$@"; }

echo '## step 20a: the Envoy Gateway install manifest, checked against its pin and the digest GitHub publishes'
curl -fsSL -o install.yaml "https://github.com/envoyproxy/gateway/releases/download/$EG_V/install.yaml"
pub=""
for try in 1 2 3; do
  pub=$(curl -fsSL "https://api.github.com/repos/envoyproxy/gateway/releases/tags/$EG_V" | python3 -c "import json,sys; print([a['digest'] for a in json.load(sys.stdin)['assets'] if a['name']=='install.yaml'][0].split(':')[1])" 2>/dev/null)
  [ -n "$pub" ] && break; sleep 5
done
got=$(sha256_of install.yaml)
if [ "$got" = "$EG_SHA" ] && [ "$pub" = "$EG_SHA" ]; then
  echo "envoy gateway $EG_V install.yaml: sha256 ${EG_SHA:0:16}... matches the pin and the digest GitHub publishes"
else
  rm -f install.yaml; echo "install.yaml: CHECKSUM MISMATCH or no published digest (got ${got:0:16}, pin ${EG_SHA:0:16}, published ${pub:0:16})"; exit 2
fi
echo
run <<'CMD'
kubectl version --client | head -1
kubectl get nodes -o custom-columns='NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion'
CMD

echo '## step 20b: Envoy Gateway in a restricted namespace, the servers, the gateway and five routes'
sed -i.bak "s#image: envoyproxy/gateway:$EG_V#image: $EG_IMG#" install.yaml
have_cluster=1
kubectl create namespace envoy-gateway-system >/dev/null 2>&1
kubectl label namespace envoy-gateway-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
run <<'CMD'
grep -c 'image: docker.io/envoyproxy/gateway@sha256' install.yaml; kubectl apply --server-side --force-conflicts -f install.yaml 2>&1 | grep -c ' serverside-applied'
CMD
kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-gateway --timeout=240s >/dev/null 2>&1

cat >code/srv.py <<'PY'
# One file, two roles. ROLE=backend: /work?delay=S&status=N answers N after S seconds, or 504 after the time
# the X-Deadline-Ms header allows if that is shorter; it counts what it did (/stats, /reset). ROLE=api: any other
# path calls the backend up to ATTEMPTS times, with full-jitter backoff; BUDGET=R keeps its retries under a ratio R
# of the requests it served; PROPAGATE=1 gives each try the time left of the caller's X-Deadline-Ms (less 0.1 s).
import http.client, json, os, random, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
E = os.environ.get
ROLE = E("ROLE")
lock = threading.Lock()
S = {"started": 0, "busy": 0.0, "aborted": 0, "times": []}
class Budget:  # a retry may happen only while retries stay under ratio * requests (at most 10 saved up)
    def __init__(s, ratio): s.ratio, s.tokens, s.lock = ratio, 0.0, threading.Lock()
    def deposit(s):
        with s.lock: s.tokens = min(10.0, s.tokens + s.ratio)
    def take(s):
        with s.lock:
            if s.tokens >= 1: s.tokens -= 1; return True
            return False
BUDGET = Budget(float(E("BUDGET"))) if E("BUDGET") else None
def stats(window):
    with lock: ts, d = sorted(S["times"]), {k: S[k] for k in ("started", "busy", "aborted")}
    peak, j, b = 0, 0, {}
    for i in range(len(ts)):
        while ts[i] - ts[j] > window: j += 1
        peak = max(peak, i - j + 1)
        k = int((ts[i] - ts[0]) * 10); b[k] = b.get(k, 0) + 1
    d.update(busy=round(d["busy"], 1), retries=len(ts), peak=peak, buckets=len(b), top=[[k / 10, n] for k, n in sorted(b.items(), key=lambda kv: (-kv[1], kv[0]))[:6]])
    return d
def backend(path, q, hdr):
    if path == "/reset":
        with lock: S.update(started=0, busy=0.0, aborted=0, times=[])
        return 200, "ok"
    if path == "/stats": return 200, json.dumps(stats(float(q.get("window", "0.1"))))
    t0 = time.monotonic()
    with lock:
        S["started"] += 1
        if q.get("retry") == "1": S["times"].append(t0)   # the times of retries only: the first attempts are one burst by definition
    delay, status, left = float(q.get("delay", "0")), int(q.get("status", "200")), hdr.get("X-Deadline-Ms")
    if left is not None and delay > max(0, int(left)) / 1000: time.sleep(max(0, int(left)) / 1000); status = 504; ab = 1
    else: time.sleep(delay); ab = 0
    with lock: S["busy"] += time.monotonic() - t0; S["aborted"] += ab
    return status, "backend\n"
def api(query, hdr):
    t0 = time.monotonic(); n_max, per_try = int(E("ATTEMPTS", "1")), float(E("PER_TRY", "5"))
    ddl = t0 + int(hdr["X-Deadline-Ms"]) / 1000 if E("PROPAGATE") == "1" and hdr.get("X-Deadline-Ms") else None
    if BUDGET: BUDGET.deposit()
    trail, code = [], 502
    for n in range(n_max):
        if n:
            if BUDGET and not BUDGET.take(): trail.append("retry %d refused by the budget" % n); break
            time.sleep(random.uniform(0, min(0.1, 0.01 * 2 ** (n - 1))))
        tmo, h = per_try, {}
        if ddl is not None:
            rem = ddl - time.monotonic() - 0.1
            if rem <= 0.05: trail.append("attempt %d not made: no time left" % (n + 1)); code = 504; break
            tmo, h = min(per_try, rem), {"X-Deadline-Ms": str(int((min(per_try, rem) - 0.05) * 1000))}
        ts = time.monotonic()
        try:
            c = http.client.HTTPConnection("backend", 8080, timeout=tmo); c.request("GET", "/work?" + query, headers=h)
            r = c.getresponse(); r.read(); c.close(); code = r.status
        except Exception: code = 504
        trail.append("attempt %d: allowed %d ms, got %d after %d ms" % (n + 1, tmo * 1000, code, (time.monotonic() - ts) * 1000))
        if code < 500: break
    return (code if code < 500 else 504 if code == 504 else 502), json.dumps({"attempts": len(trail), "trail": trail})
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        u = urlparse(self.path); q = {k: v[0] for k, v in parse_qs(u.query).items()}
        code, body = backend(u.path, q, self.headers) if ROLE == "backend" else api(u.query, self.headers)
        b = body.encode()
        try: self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        except Exception: pass   # the caller gave up
ThreadingHTTPServer.request_queue_size = 128
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
PY
cat >code/lg.py <<'PY'
# The client side. herd: N clients retry in step or with jitter. load: N requests with client-side retries.
# deadline: N calls that each give up after SECS and say so in X-Deadline-Ms. stats: the backend's counters.
import collections, http.client, json, random, sys, threading, time
BK = "backend:8080"
def get(hostport, path, timeout=60, headers=None):
    h, p = hostport.split(":"); c = http.client.HTTPConnection(h, int(p), timeout=timeout)
    c.request("GET", path, headers=headers or {}); r = c.getresponse(); b = r.read(); c.close(); return r.status, b
def stats(window=0.1): return json.loads(get(BK, "/stats?window=%s" % window)[1])
def full_jitter(base, cap, n): return random.uniform(0, min(cap, base * 2 ** n))   # uniform between 0 and min(cap, base * 2^n)
def threads(n, fn):
    ts = [threading.Thread(target=fn) for _ in range(n)]; [t.start() for t in ts]; [t.join() for t in ts]
def herd(n, attempts, base, cap, jitter):
    get(BK, "/reset"); bar = threading.Barrier(n)
    def w():
        bar.wait()
        for i in range(attempts):
            try: s = get(BK, "/work?status=503" + ("&retry=1" if i else ""))[0]
            except Exception: s = 0
            if s < 500 and s: return
            if i < attempts - 1: time.sleep(full_jitter(base, cap, i) if jitter else min(cap, base * 2 ** i))
    threads(n, w); s = stats(0.1)
    print("%d clients, %d attempts each, backoff base %g s, cap %g s, %s" % (n, attempts, base, cap, "full jitter" if jitter else "no jitter"))
    print("backend requests=%d, of which retries=%d; most retries in any 100 ms window=%d, 100 ms buckets with retries=%d" % (s["started"], s["retries"], s["peak"], s["buckets"]))
    print("busiest 100 ms buckets of retries (seconds after the first retry: retries): " + ", ".join("%.1f: %d" % tuple(t) for t in s["top"]))
def load(hostport, path, n, conc, attempts, ratio):
    get(BK, "/reset"); st = collections.Counter(); lock = threading.Lock(); todo, tokens = [n], [0.0]
    def w():
        while True:
            with lock:
                if todo[0] <= 0: return
                todo[0] -= 1; tokens[0] = min(10.0, tokens[0] + ratio)
            s = None
            for i in range(attempts):
                if i:
                    with lock:
                        ok = not ratio or tokens[0] >= 1
                        if ok and ratio: tokens[0] -= 1
                    if not ok: break
                    time.sleep(full_jitter(0.02, 0.2, i - 1))
                try: s = get(hostport, path)[0]
                except Exception as e: s = type(e).__name__
                if isinstance(s, int) and s < 500: break
            with lock: st[s] += 1
    threads(conc, w); b = stats()["started"]
    print("client requests=%d concurrency=%d attempts per request<=%d client budget=%s statuses=%s" % (n, conc, attempts, ratio or "none", dict(st)))
    print("backend requests=%d (%.2f per client request)" % (b, b / n))
def deadline(hostport, path, n, secs):
    get(BK, "/reset"); res = []
    def w():
        t0 = time.time()
        try: s, b = get(hostport, path, timeout=secs, headers={"X-Deadline-Ms": str(int(secs * 1000))}); r = (s, b.decode())
        except Exception: r = ("client timeout", "")
        res.append((r[0], r[1], time.time() - t0))
    threads(n, w)
    print("calls=%d client deadline=%.1f s outcomes=%s slowest=%.1f s" % (n, secs, dict(collections.Counter(r[0] for r in res)), max(r[2] for r in res)))
    if n == 1: print("answer after %.2f s: %s" % (res[0][2], res[0][1] or "none"))
a = sys.argv[1:]
if a[0] == "herd": herd(int(a[1]), int(a[2]), float(a[3]), float(a[4]), a[5] == "jitter")
elif a[0] == "load": load(a[1], a[2], int(a[3]), int(a[4]), int(a[5]), float(a[6]))
elif a[0] == "deadline": deadline(a[1], a[2], int(a[3]), float(a[4]))
elif a[0] == "stats": s = stats(); print("backend started=%d busy=%.1f s aborted=%d" % (s["started"], s["busy"], s["aborted"]))
PY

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
metadata: {name: allow-to-backend, namespace: $NS}
spec:
  podSelector: {matchLabels: {tier: backend}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchLabels: {tier: api}}
        - podSelector: {matchLabels: {tier: client}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-to-api, namespace: $NS}
spec:
  podSelector: {matchLabels: {tier: api}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchLabels: {tier: client}}
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}
          podSelector: {matchLabels: {app.kubernetes.io/name: envoy}}
YAML

# srv NAME TIER [ENV=VALUE...]: a Deployment and a ClusterIP Service for one Pod with the section 1 baseline.
# TIER client is the load client: it runs sleep and has no Service.
srv() {
  local name=$1 tier=$2 e envs="" cmd="[python, -u, /code/srv.py]" probe="
          readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}" svc=1; shift 2
  for e in "$@"; do envs="$envs
            - {name: ${e%%=*}, value: \"${e#*=}\"}"; done
  [ "$tier" = client ] && { cmd="[sleep, infinity]"; probe=""; svc=0; }
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: $name}}
  template:
    metadata:
      labels: {app: $name, tier: $tier, app.kubernetes.io/part-of: p02-08-retries}
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $PY
          command: $cmd
          env:$envs
          ports: [{containerPort: 8080}]
$probe
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 48Mi}, limits: {memory: 192Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: code, mountPath: /code}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: code, configMap: {name: code}}
YAML
  [ "$svc" = 1 ] && cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Service
metadata: {name: $name, namespace: $NS}
spec:
  selector: {app: $name}
  ports: [{name: http, port: 8080, targetPort: 8080}]
YAML
}
srv lg client
srv backend backend ROLE=backend
# the second hop. api1, api3 and api4 differ only in how many times they try the backend (ATTEMPTS);
# apib keeps its retries under 10 percent of its requests; apid0 and apid1 have a 3 s timeout per try
# and differ in whether they pass the caller's deadline on (PROPAGATE)
srv api1 api ROLE=api ATTEMPTS=1
srv api3 api ROLE=api ATTEMPTS=3
srv api4 api ROLE=api ATTEMPTS=4
srv apib api ROLE=api ATTEMPTS=3 BUDGET=0.1
srv apid0 api ROLE=api ATTEMPTS=3 PER_TRY=3 PROPAGATE=0
srv apid1 api ROLE=api ATTEMPTS=3 PER_TRY=3 PROPAGATE=1
k wait --for=condition=Available deploy --all --timeout=300s >/dev/null 2>&1
run <<'CMD'
k get pods --no-headers | awk '{print $1, $2, $3}'
CMD
check 'every workload is Ready' k wait --for=condition=Available deploy --all --timeout=5s

cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: p02-08-retries-proxy, namespace: envoy-gateway-system}
spec:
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
metadata: {name: p02-08-retries-eg}
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: p02-08-retries-proxy, namespace: envoy-gateway-system}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw, namespace: $NS}
spec:
  gatewayClassName: p02-08-retries-eg
  listeners: [{name: http, port: 80, protocol: HTTP, allowedRoutes: {namespaces: {from: Same}}}]
YAML
wait_until 240 kubectl -n $NS wait --for=condition=Programmed gateway/gw --timeout=5s
wait_until 120 kubectl -n envoy-gateway-system wait --for=condition=Available deploy -l gateway.envoyproxy.io/owning-gateway-name=gw --timeout=5s
GWSVC=$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
GW=$(kubectl -n envoy-gateway-system get svc $GWSVC -o jsonpath='{.spec.clusterIP}')   # an address, so a stalled DNS lookup cannot enter a timing
# route NAME BACKEND: one HTTPRoute with the path /NAME. The five routes differ in the second hop they reach
# and in whether a BackendTrafficPolicy retries at the gateway
route() {
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: $1, namespace: $NS}
spec:
  parentRefs: [{name: gw}]
  rules: [{matches: [{path: {type: PathPrefix, value: /$1}}], backendRefs: [{name: $2, port: 8080}]}]
YAML
}
# policy NAME ROUTE  (the spec fields come on stdin)
policy() { { printf 'apiVersion: gateway.envoyproxy.io/v1alpha1\nkind: BackendTrafficPolicy\nmetadata: {name: %s, namespace: %s}\nspec:\n  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: %s}]\n' $1 $NS $2; cat; } | kubectl apply -f - >/dev/null; }
route a1 api1; route g3 api1; route all3 api3; route all4 api4; route bud apib
for r in a1 g3 all3 all4 bud; do wait_until 60 accepted httproute $r; done
policy g3 g3 <<'YAML'
  retry: {numRetries: 2, retryOn: {triggers: ["5xx"]}}
YAML
policy all3 all3 <<'YAML'
  retry: {numRetries: 2, retryOn: {triggers: ["5xx"]}}
YAML
policy all4 all4 <<'YAML'
  retry: {numRetries: 3, retryOn: {triggers: ["5xx"]}}
YAML
policy bud bud <<'YAML'
  retry: {numRetries: 2, retryOn: {triggers: ["5xx"]}}
  circuitBreaker: {retryBudget: {percent: {numerator: 20}, minRetryConcurrency: 3}}
YAML
for p in g3 all3 all4 bud; do wait_until 60 accepted backendtrafficpolicy $p; done
sleep 30   # an Accepted policy reaches Envoy a few seconds to 16 s later
run <<'CMD'
k get gateway gw -o custom-columns='NAME:.metadata.name,CLASS:.spec.gatewayClassName,PROGRAMMED:.status.conditions[?(@.type=="Programmed")].status'
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{range .items[0].spec.containers[*]}{.name}{"  "}{.image}{"\n"}{end}'
k get httproute -o custom-columns='ROUTE:.metadata.name,SECOND_HOP:.spec.rules[0].backendRefs[0].name'
k get deploy -o custom-columns='SERVER:.metadata.name,ATTEMPTS:.spec.template.spec.containers[0].env[?(@.name=="ATTEMPTS")].value,BUDGET:.spec.template.spec.containers[0].env[?(@.name=="BUDGET")].value,PROPAGATE:.spec.template.spec.containers[0].env[?(@.name=="PROPAGATE")].value'
k get backendtrafficpolicy -o custom-columns='POLICY:.metadata.name,ROUTE:.spec.targetRefs[0].name,RETRIES:.spec.retry.numRetries,BUDGET%:.spec.circuitBreaker.retryBudget.percent.numerator'
CMD

echo '## part C: retries, deadlines and amplification against one failing backend'
echo '## step 20c (deliberate): 60 clients retry a failing backend, with backoff and no jitter, then with full jitter'
run <<'CMD'
lg herd 60 5 1.0 8 nojitter
lg herd 60 5 1.0 8 jitter
CMD
check 'without jitter the retries arrive in step: the busiest 100 ms window holds at least 50 of 60' bash -c "grep -E 'most retries in any 100 ms window=' '$work/last.txt' | sed -n 1p | grep -Eq 'window=(5[0-9]|60),'"
check 'with full jitter the busiest 100 ms window of retries holds at most 30 of 60' bash -c "grep -E 'most retries in any 100 ms window=' '$work/last.txt' | sed -n 2p | grep -Eq 'window=([0-9]|[12][0-9]|30),'"

echo '## step 20d (deliberate): a client deadline of 1 s, two hops, a backend that hangs for 5 s'
run <<'CMD'
lg deadline apid0:8080 "/call?delay=5" 10 1.0
sleep 16
lg stats
CMD
check 'with no deadline passed on, the backend started three tries for each of 10 calls and worked about 150 s' bash -c "grep -Eq 'backend started=30 busy=1[45][0-9]\.[0-9] s aborted=0' '$work/last.txt'"
run <<'CMD'
lg deadline apid1:8080 "/call?delay=5" 1 1.0
lg deadline apid1:8080 "/call?delay=5" 10 1.0
sleep 3
lg stats
CMD
check 'with the deadline passed on, the backend started one try for each call and abandoned all 10' bash -c "grep -Eq 'backend started=10 busy=[0-9]\.[0-9] s aborted=10' '$work/last.txt'"

echo '## step 20e (deliberate): retries at the client, at the gateway and at the second hop, counted at the backend'
run <<'CMD'
for a in 3 4; do echo "$a attempts at each of 3 layers: $a x $a x $a = $((a*a*a)) requests at the bottom for one client request"; done
CMD
echo '# a backend that answers 503 after 100 ms; 40 client requests, 20 at a time; the route /a1 has no gateway retries and a second hop that tries once'
run <<'CMD'
lg load $GW:80 "/a1?delay=0.1&status=503" 40 20 1 0
lg load $GW:80 "/a1?delay=0.1&status=503" 40 20 3 0
CMD
check 'one layer: three client attempts make three backend requests for each' last_has 'backend requests=120 \(3\.00 per'
echo '# the route /g3 adds three attempts at the gateway: numRetries 2'
run <<'CMD'
lg load $GW:80 "/g3?delay=0.1&status=503" 40 20 1 0
lg load $GW:80 "/g3?delay=0.1&status=503" 40 20 3 0
CMD
check 'two layers: three client attempts over three gateway attempts make nine' last_has 'backend requests=360 \(9\.00 per'
echo '# the route /all3 reaches a second hop that also tries three times'
run <<'CMD'
lg load $GW:80 "/all3?delay=0.1&status=503" 40 20 3 0
CMD
check 'three layers: 3 x 3 x 3 = 27 backend requests for each client request' last_has 'backend requests=1080 \(27\.00 per'
echo '# the route /all4: three retries at each layer is four attempts: client 4, gateway numRetries 3, second hop 4'
run <<'CMD'
lg load $GW:80 "/all4?delay=0.1&status=503" 40 20 4 0
CMD
check 'three retries at each of three layers: 4 x 4 x 4 = 64 for each client request' last_has 'backend requests=2560 \(64\.00 per'

echo '## step 20f: the same three layers, each with a retry budget'
run <<'CMD'
lg load $GW:80 "/all3?delay=0.1&status=503" 100 20 3 0
lg load $GW:80 "/bud?delay=0.1&status=503" 100 20 3 0.1
CMD
check 'with a budget at each layer, the backend sees fewer than twice the client requests' bash -c "grep -E 'backend requests=' '$work/last.txt' | sed -n 2p | grep -Eq '\(1\.[0-9]{2} per'"

echo '## step 20g: the footprint of the whole lab, measured'
cname=${ctx#kind-}
run <<'CMD'
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker stats --no-stream --format '{{.Name}}  memory {{.MemUsage}}  cpu {{.CPUPerc}}' "$n"; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do printf 'memory.peak of the node container (includes page cache): '; docker exec "$n" cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}'; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker exec "$n" crictl stats 2>/dev/null | awk 'NR>1{v=$4; u=v; gsub(/[0-9.]/,"",u); n=v+0; if(u=="kB")n/=1024; else if(u=="B")n/=1048576; else if(u=="GB")n*=1024; s+=n; c++} END{printf "%d containers, working sets add up to about %.0f MiB\n", c, s}'; done
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory here"
CMD

echo '## step 20h: cleanup'
kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
kubectl delete gatewayclass p02-08-retries-eg --ignore-not-found >/dev/null 2>&1
kubectl delete -f install.yaml --ignore-not-found --wait=false >/dev/null 2>&1
have_cluster=0
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
