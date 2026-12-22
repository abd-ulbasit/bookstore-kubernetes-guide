#!/usr/bin/env bash
# Chapter 13.07, later recording: local against global rate limiting, run on
# Envoy Gateway. Tier A (kind).
#
# What it shows, on one kind node. An Envoy Gateway data plane with two replicas
# and a per-tenant limit of 20 requests an hour keyed on the x-tenant header:
# (A) the local limiter, where each replica keeps its own bucket, so a tenant
# gets about twice the limit through; (B) the global limiter, where the rate
# limit service and Redis keep one count for both replicas; (C) Redis stopped,
# with the gateway failing open (the default) and then failing closed, and Redis
# back with its counters gone. The Istio edge of the chapter uses the same Envoy
# filters; this lab does not install Istio, so it says nothing about that edge.
#
# What it creates. It runs only against a fresh kind cluster that it owns or was
# given: the kubectl context must start with kind-, and the cluster must hold no
# Gateway API CRD, no envoy-gateway-system, no p13-07-app and no p13-07-redis
# (a preflight exits 2). It installs Envoy Gateway v1.10.1 (namespace
# envoy-gateway-system, labelled restricted first, plus its CRDs and the Gateway
# API v1.6.1 CRDs that the release bundles), and creates two namespaces labelled
# restricted: p13-07-app (an echo server, a small Python client, a Gateway and a
# route) and p13-07-redis (Redis). The workloads in those two namespaces carry
# the section 1 baseline, with default-deny ingress NetworkPolicies and explicit
# allows; envoy-gateway-system, where Envoy Gateway runs the controller, the data
# plane and the rate limit service, has no NetworkPolicy. Redis
# keeps its counters in memory only (no save, no append file) and has no
# password: the policy lets only the rate limit Pods reach it, and the chapter
# says what production adds. It deletes all of it at the end. A kind node is a
# container on the machine that runs kind, so the last step reads docker stats
# for it. Nothing here reaches a cloud account.
#
# The cluster. The harness builds it from kind/cluster-restricted-default.yaml
# with etcd running unsafe-no-fsync: lab clusters are disposable, so the fsync
# is skipped. Never set it on a cluster whose data you need.
#
# Tools. The Envoy Gateway install manifest is checked against the SHA-256 pin
# and the digest GitHub publishes for the asset, before it is used. kubectl and
# docker are taken from the machine. Every image the script names is pinned by
# digest, and the data plane image is Envoy Gateway's default, which v1.10.1 pins
# by digest. The request counts come from a stdlib Python client, so nothing else
# is installed.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local line; : >"$work/last.txt"; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null | tee -a "$work/last.txt"; done; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
last_has() { grep -Eq "$1" "$work/last.txt"; }
fail() { echo "$1" >&2; exit 2; }
# accepted KIND NAME: the policy reports Accepted=True for its current generation
accepted() {
  local g o t
  g=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.metadata.generation}' 2>/dev/null)
  o=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.status.ancestors[*].conditions[?(@.type=="Accepted")].observedGeneration}' 2>/dev/null)
  t=$(kubectl -n $NS get "$1" "$2" -o jsonpath='{.status.ancestors[*].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
  [ -n "$g" ] && [ "$g" = "$o" ] && [ "$t" = True ]
}
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

EG_V=v1.10.1
EG_SHA=fee298f4b50aecf1e61a356ca89df7efa12b07e897ed1e1a86f57e9fbe0ffb70
EG_IMG=docker.io/envoyproxy/gateway@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd # v1.10.1
RL_IMG=docker.io/envoyproxy/ratelimit@sha256:0277b070ac7c1856d7bf430cecc413d84d7cb2023443e8560aaa12d30aba6e55 # a7a61514, the tag install.yaml names
REDIS=docker.io/library/redis@sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2 # 8.12.2-alpine
PY=python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # python:3.13-slim, the digest 02.08 pins
NS=p13-07-app
RNS=p13-07-redis
LIMIT=20
work=$(mktemp -d) && cd "$work" || exit 1
mkdir code
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kubectl delete ns $NS $RNS --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete gatewayclass p13-07-eg --ignore-not-found >/dev/null 2>&1
    kubectl delete -f "$work/install.yaml" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
have_cluster=0
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
# Preflight: the lab brings Envoy Gateway's bundled Gateway API CRDs and removes them at the end.
if kubectl get crd -o name 2>/dev/null | grep -q '\.gateway\.networking\.k8s\.io$'; then fail "refusing to run: Gateway API CRDs already exist on this cluster; use a fresh kind cluster"; fi
for n in envoy-gateway-system $NS $RNS; do
  if kubectl get ns "$n" >/dev/null 2>&1; then fail "refusing to run: namespace $n already exists; use a fresh kind cluster"; fi
done
# The counters are windows aligned to the clock hour, and the lab reads exact counts. A run
# that crossed the top of an hour would see its counters reset half way, so wait for the
# next hour when fewer than 5 minutes of this one are left (the lab takes about 2 minutes).
r=$(( $(date +%s) % 3600 )); if [ "$r" -gt 3300 ]; then echo "waiting $((3600-r)) s for the next clock hour"; sleep $((3600-r+2)); fi
k() { kubectl -n $NS "$@"; }
lg() { kubectl -n $NS exec deploy/lg -c app -- python -u /code/lg.py "$@"; }

echo '## step 1: the install manifest, checked against a pinned SHA-256 and the digest GitHub publishes'
curl -fsSL -o install.yaml "https://github.com/envoyproxy/gateway/releases/download/$EG_V/install.yaml" || fail "download of install.yaml failed"
pub=$(curl -fsSL "https://api.github.com/repos/envoyproxy/gateway/releases/tags/$EG_V" | python3 -c "import json,sys; print([a['digest'] for a in json.load(sys.stdin)['assets'] if a['name']=='install.yaml'][0].split(':')[1])" 2>/dev/null)
got=$(sha256_of install.yaml)
if [ "$got" = "$EG_SHA" ] && [ "$pub" = "$EG_SHA" ]; then echo "envoy gateway $EG_V install.yaml: sha256 ${EG_SHA:0:16}... matches the pin and the digest GitHub publishes"; else rm -f install.yaml; echo "install.yaml: CHECKSUM MISMATCH (got ${got:0:16}, published ${pub:0:16})"; exit 2; fi
echo
run <<'CMD'
kubectl version --client | head -1
kubectl get nodes -o custom-columns='NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion'
CMD

echo '## step 2: Redis, in a namespace of its own, labelled restricted, reachable only from the rate limit Pods'
kubectl create namespace $RNS >/dev/null 2>&1
kubectl label namespace $RNS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
have_cluster=1
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: v1
kind: ServiceAccount
metadata: {name: redis, namespace: $RNS}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $RNS}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-rate-limit-service, namespace: $RNS}
spec:
  podSelector: {matchLabels: {app: redis}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}
          podSelector: {matchLabels: {app.kubernetes.io/name: envoy-ratelimit}}
      ports: [{port: 6379}]
---
apiVersion: v1
kind: Service
metadata: {name: redis, namespace: $RNS}
spec: {selector: {app: redis}, ports: [{name: redis, port: 6379, targetPort: 6379}]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: $RNS}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata: {labels: {app: redis}}
    spec:
      serviceAccountName: redis
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          image: $REDIS
          args: [redis-server, --save, "", --appendonly, "no", --protected-mode, "no"]
          ports: [{containerPort: 6379}]
          readinessProbe: {tcpSocket: {port: 6379}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
      volumes:
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
YAML
kubectl -n $RNS wait --for=condition=Available deploy/redis --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl -n p13-07-redis get deploy,svc,networkpolicy
kubectl -n p13-07-redis exec deploy/redis -c redis -- redis-cli ping
kubectl -n p13-07-redis exec deploy/redis -c redis -- redis-server --version
CMD
check 'Redis answers' last_has '^PONG'

echo '## step 3: Envoy Gateway with the rate limit backend set to that Redis, the images pinned by digest'
# Three edits to the release manifest: the controller image by digest, the rate limit
# service image by digest, and the rateLimit block in the envoy-gateway-config ConfigMap.
# timeout is raised from its 20ms default so a busy CI runner does not fail open by accident.
python3 - install.yaml "$EG_V" "$EG_IMG" "$RL_IMG" "$RNS" <<'PY'
import sys
p, v, eg, rl, rns = sys.argv[1:]
s = open(p).read()
s = s.replace("image: envoyproxy/gateway:" + v, "image: " + eg)
s = s.replace("image: docker.io/envoyproxy/ratelimit:a7a61514", "image: " + rl)
block = ("    rateLimit:\n      backend:\n        type: Redis\n        redis:\n          url: redis.%s.svc.cluster.local:6379\n"
         "      failClosed: false\n      timeout: 100ms\n" % rns)
s = s.replace("    extensionApis: {}\n", "    extensionApis: {}\n" + block, 1)
open(p, "w").write(s)
PY
[ "$(grep -c "image: $EG_IMG" install.yaml)" = 3 ] && ! grep -q 'image: envoyproxy/gateway:' install.yaml && [ "$(grep -c "image: $RL_IMG" install.yaml)" = 1 ] && [ "$(grep -c 'failClosed: false' install.yaml)" = 1 ] || fail "install.yaml edits did not apply"
kubectl create namespace envoy-gateway-system >/dev/null 2>&1
kubectl label namespace envoy-gateway-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
run <<'CMD'
kubectl apply --server-side --force-conflicts -f install.yaml 2>&1 | grep -c ' serverside-applied'
CMD
kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-gateway --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl -n envoy-gateway-system get deploy envoy-gateway
kubectl -n envoy-gateway-system get cm envoy-gateway-config -o jsonpath='{.data.envoy-gateway\.yaml}' | sed -n '/rateLimit:/,/timeout:/p'
kubectl get crd backendtrafficpolicies.gateway.envoyproxy.io -o jsonpath='{.spec.versions[*].name}{"\n"}'
CMD
check 'the rate limit block is in the controller config' last_has 'type: Redis'
# The rate limit service is made by the controller at start, because the rateLimit
# block is set, and before any policy exists. Show that, and that this namespace has no NetworkPolicy.
wait_until 240 kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-ratelimit --timeout=5s
run <<'CMD'
kubectl get backendtrafficpolicy -A
kubectl -n envoy-gateway-system get deploy -l app.kubernetes.io/name=envoy-ratelimit
kubectl -n envoy-gateway-system get networkpolicy
CMD
check 'the rate limit service exists before any policy does' bash -c "grep -q 'No resources found' '$work/last.txt' && grep -q '^envoy-ratelimit  *1/1' '$work/last.txt'"

echo '## step 4: the app namespace: an echo server, a client, a Gateway with two data-plane replicas, one route'
cat >code/srv.py <<'PY'
# An HTTP server that answers 200 with the Pod's name.
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
POD = os.environ["POD_NAME"]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        b = ("shop " + POD + "\n").encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
PY
cat >code/lg.py <<'PY'
# The client: count the status codes of N requests, show one response's headers, or send until a status shows (all: N times in a row).
# Each request is a new connection, so a Service picks a Pod for it. A tenant of "-" sends no x-tenant header.
import collections, http.client, sys, time
def hit(target, tenant):
    host, port = target.rsplit(":", 1); t0 = time.time()
    c = http.client.HTTPConnection(host, int(port), timeout=10)
    try:
        c.request("GET", "/", headers={} if tenant == "-" else {"x-tenant": tenant}); r = c.getresponse(); r.read()
        return r.status, time.time() - t0, r.getheaders()
    except Exception as e:
        return type(e).__name__, time.time() - t0, []
    finally: c.close()
cmd, target = sys.argv[1], sys.argv[2]
if cmd == "count":
    n, tenant = int(sys.argv[3]), sys.argv[4]; codes = collections.Counter(); slow = 0
    for _ in range(n):
        s, d, _h = hit(target, tenant); codes[s] += 1; slow = max(slow, d)
    print("%s: %s  (%d requests, slowest %d ms)" % (tenant, " ".join("%s=%d" % kv for kv in sorted(codes.items(), key=str)), n, slow * 1000))
elif cmd == "head":   # the first response whose status is argv[4] (up to 100 requests), or just one response
    want = sys.argv[4] if len(sys.argv) > 4 else None
    for _ in range(100 if want else 1):
        s, d, h = hit(target, sys.argv[3])
        if want is None or str(s) == want: break
    print("HTTP %s" % s)
    for k, v in sorted(h):
        if k.lower() not in ("date",): print("%s: %s" % (k.lower(), v))
elif cmd == "all":   # N requests, each from a tenant of its own, all with status argv[4]: both replicas and the Redis path agree
    tenant, want, n = sys.argv[3], sys.argv[4], int(sys.argv[5])
    sys.exit(0 if all(str(hit(target, "%s-%d" % (tenant, i))[0]) == want for i in range(n)) else 1)
elif cmd == "until":
    tenant, want, tries = sys.argv[3], sys.argv[4], int(sys.argv[5])
    for i in range(tries):
        if str(hit(target, tenant)[0]) == want: print("saw %s after %d requests" % (want, i + 1)); sys.exit(0)
    sys.exit(1)
PY
kubectl create namespace $NS >/dev/null 2>&1
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null
kubectl -n $NS create configmap code --from-file=code >/dev/null
workload() { # NAME COMMAND ROLE
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1, role: $3}}
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $PY
          command: $2
          env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: code, mountPath: /code}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: code, configMap: {name: code}}
---
YAML
}
{ workload shop '[python, -u, /code/srv.py]' server; workload lg '[sleep, infinity]' client; } >workloads.yaml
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
metadata: {name: allow-gateway, namespace: $NS}
spec:
  podSelector: {matchLabels: {role: server}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}
          podSelector: {matchLabels: {app.kubernetes.io/name: envoy}}
      ports: [{port: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: shop, namespace: $NS}
spec: {selector: {app: shop}, ports: [{port: 8080, targetPort: 8080}]}
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: p13-07-proxy, namespace: envoy-gateway-system}
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 2
        container: {resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}}
      envoyService: {type: ClusterIP}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: p13-07-eg}
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: p13-07-proxy, namespace: envoy-gateway-system}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw, namespace: $NS}
spec:
  gatewayClassName: p13-07-eg
  listeners: [{name: http, port: 80, protocol: HTTP, allowedRoutes: {namespaces: {from: Same}}}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: shop, namespace: $NS}
spec:
  parentRefs: [{name: gw}]
  rules: [{backendRefs: [{name: shop, port: 8080}]}]
YAML
kubectl apply -n $NS -f workloads.yaml >/dev/null
k wait --for=condition=Available deploy --all --timeout=300s >/dev/null 2>&1
wait_until 240 kubectl -n $NS wait --for=condition=Programmed gateway/gw --timeout=5s
wait_until 180 kubectl -n envoy-gateway-system wait --for=condition=Available deploy -l gateway.envoyproxy.io/owning-gateway-name=gw --timeout=5s
GWSVC=$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
GW=$(kubectl -n envoy-gateway-system get svc $GWSVC -o jsonpath='{.spec.clusterIP}')   # an address, so a stalled DNS lookup cannot enter a count
PORT=$(kubectl -n envoy-gateway-system get svc $GWSVC -o jsonpath='{.spec.ports[0].targetPort}')
ENVOYPODS=$(kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[*].status.podIP}')
R1=${ENVOYPODS%% *}; R2=${ENVOYPODS##* }
run <<'CMD'
k get gateway,httproute,deploy,pods --no-headers | awk '{print $1, $2, $3}'
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw --no-headers | awk '{print $1, $2, $3}'
lg head $GW:80 acme-books
CMD
check 'two data-plane replicas, and a request through the route answers 200' bash -c "[ \$(kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw --no-headers | grep -c Running) -eq 2 ] && grep -q '^HTTP 200' '$work/last.txt'"

policy() { # KIND (local|global): one rule, LIMIT requests an hour for each distinct x-tenant
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata: {name: tenant-$1, namespace: $NS}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: shop}]
  rateLimit:
    $1:
      rules:
        - clientSelectors: [{headers: [{name: x-tenant, type: Distinct}]}]
          limit: {requests: $LIMIT, unit: Hour}
YAML
}

echo "## step 5: a local limit, $LIMIT an hour per tenant (part A)"
policy local
wait_until 120 accepted backendtrafficpolicy tenant-local
wait_until 120 lg until $GW:80 warmup-local 429 100
run <<'CMD'
k get backendtrafficpolicy tenant-local -o jsonpath='{.spec.rateLimit}{"\n"}'
lg head $GW:80 warmup-local 429
CMD
check 'a limited request is a 429 with the x-ratelimit headers' bash -c "grep -q '^HTTP 429' '$work/last.txt' && grep -q '^x-ratelimit-limit: 20' '$work/last.txt'"

echo '## step 6: 80 requests per tenant through the Service: each replica lets 20 through'
run <<'CMD'
lg count $GW:80 80 acme-books
lg count $GW:80 80 northwind-books
CMD
check 'two replicas let twice the limit through, for each tenant' bash -c "[ \$(grep -c '200=40 429=40' '$work/last.txt') -eq 2 ]"

echo '## step 7: the same tenant, sent to one replica at a time, straight to its Pod'
run <<'CMD'
lg count $R1:$PORT 30 contoso-books
lg count $R2:$PORT 30 contoso-books
CMD
check 'each replica keeps its own bucket: 20 pass on each' bash -c "[ \$(grep -c '200=20 429=10' '$work/last.txt') -eq 2 ]"

echo '## step 8: a request with no x-tenant header matches no rule'
run <<'CMD'
lg count $GW:80 40 -
CMD
check 'no header, no limit' last_has '200=40 '

echo "## step 9: the global limit: the same rule, in the rate limit service and Redis (part B)"
kubectl -n $NS delete backendtrafficpolicy tenant-local >/dev/null 2>&1
policy global
wait_until 120 accepted backendtrafficpolicy tenant-global
wait_until 240 kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-ratelimit --timeout=5s
wait_until 120 lg until $GW:80 warmup-global 429 100
run <<'CMD'
k get backendtrafficpolicy tenant-global -o jsonpath='{.spec.rateLimit}{"\n"}'
kubectl -n envoy-gateway-system get deploy,pods -l app.kubernetes.io/name=envoy-ratelimit --no-headers | awk '{print $1, $2, $3}'
kubectl -n envoy-gateway-system get pods -l app.kubernetes.io/name=envoy-ratelimit -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}{.items[0].spec.containers[0].securityContext}{"\n"}'
CMD

echo '## step 10: 80 requests per tenant through the Service: one count for both replicas'
run <<'CMD'
lg count $GW:80 80 acme-books
lg count $GW:80 80 northwind-books
CMD
check 'exactly the limit gets through, for each tenant' bash -c "[ \$(grep -c '200=20 429=60' '$work/last.txt') -eq 2 ]"
run <<'CMD'
lg head $GW:80 acme-books
CMD

echo '## step 11: the same tenant, sent to one replica and then to the other'
run <<'CMD'
lg count $R1:$PORT 30 contoso-books
lg count $R2:$PORT 30 contoso-books
CMD
check 'the second replica passes none: the count is shared' bash -c "grep -q 'contoso-books: 200=20 429=10' '$work/last.txt' && grep -q 'contoso-books: 429=30 ' '$work/last.txt'"

echo '## step 12: what Redis holds'
run <<'CMD'
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done'
CMD

echo '## step 13: deliberate: Redis is stopped (part C); the gateway is at its default, fail open; acme-books is already over its limit'
run <<'CMD'
kubectl -n p13-07-redis scale deploy/redis --replicas=0
kubectl -n p13-07-redis wait --for=delete pod -l app=redis --timeout=120s
lg count $GW:80 40 acme-books
kubectl -n envoy-gateway-system logs deploy/envoy-ratelimit --tail=30 | grep -v 'pool' | tail -3 | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g' | cut -c1-220
CMD
check 'with Redis down and failClosed false, every request passes' last_has 'acme-books: 200=40 '

echo '## step 14: deliberate: still no Redis; failClosed: true in the controller config, then the same requests'
run <<'CMD'
kubectl -n envoy-gateway-system get cm envoy-gateway-config -o yaml | sed 's/failClosed: false/failClosed: true/' | kubectl replace -f -
kubectl -n envoy-gateway-system rollout restart deploy/envoy-gateway
kubectl -n envoy-gateway-system rollout status deploy/envoy-gateway --timeout=180s
CMD
wait_until 180 lg all $GW:80 probe-closed 500 20
run <<'CMD'
lg count $GW:80 40 acme-books
lg head $GW:80 acme-books
CMD
check 'with Redis down and failClosed true, every request is a 500' last_has 'acme-books: 500=40 '

echo '## step 15: Redis back: its counters were in memory and are gone'
run <<'CMD'
kubectl -n p13-07-redis scale deploy/redis --replicas=1
kubectl -n p13-07-redis rollout status deploy/redis --timeout=180s
CMD
wait_until 180 lg all $GW:80 probe-back 200 30
run <<'CMD'
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done' | sed 's#^.*_rule-0-match-0_##'
lg count $GW:80 80 fabrikam-books
lg count $GW:80 80 acme-books
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done' | sed 's#^.*_rule-0-match-0_##'
CMD
check 'a tenant not seen before: 20 pass, 60 are limited' last_has 'fabrikam-books: 200=20 429=60 '
check 'acme-books, limited before, passes requests again' last_has 'acme-books: 200=[1-9]'

echo '## step 16: the footprint of the whole lab, measured'
cname=${ctx#kind-}
run <<'CMD'
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker stats --no-stream --format '{{.Name}}  memory {{.MemUsage}}  cpu {{.CPUPerc}}' "$n"; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do printf 'memory.peak of the node container (includes page cache): '; docker exec "$n" cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}'; done
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker exec "$n" crictl stats 2>/dev/null | awk 'NR>1{v=$4; u=v; gsub(/[0-9.]/,"",u); n=v+0; if(u=="kB")n/=1024; else if(u=="B")n/=1048576; else if(u=="GB")n*=1024; s+=n; c++} END{printf "%d containers, working sets add up to about %.0f MiB\n", c, s}'; done
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory here"
CMD

echo '## step 17: cleanup'
kubectl delete ns $NS $RNS --ignore-not-found --wait=false >/dev/null 2>&1
kubectl delete gatewayclass p13-07-eg --ignore-not-found >/dev/null 2>&1
kubectl delete -f install.yaml --ignore-not-found --wait=false >/dev/null 2>&1
have_cluster=0
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
