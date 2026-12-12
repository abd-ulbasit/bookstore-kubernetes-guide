#!/usr/bin/env bash
# Lab 06.05, extension: rollouts and a node drain under load, the status codes
# of an edge, and a rollout with no spare accelerator. Tier A (kind).
#
# What it shows. (1) Steady traffic through an ingress controller while a
# Deployment rolls, with a negative control first (no readiness probe, no
# preStop, a 2 s grace period) and then four fixes added one at a time. The
# result of each configuration is the count of failed requests, for short
# requests and for long streams, over two rolling restarts. (The API server
# refuses a preStop sleep longer than the grace period; one step shows that.)
# (2) The time from deleting a Pod to its removal from the EndpointSlice and
# from the controller's backend list, read by a small watcher Pod on one
# clock. (3) A node drain under the same traffic, with the fixes and without.
# (4) The status code each fault at the edge produces (404, 503, 502, 504) and
# the HTTPRoute conditions that name the same faults. (5) A rolling update when
# the cluster has no spare accelerator: a fake extended resource with one unit
# per worker, maxSurge 1 against 0.
#
# What it creates. Its own kind cluster, p06-05-zd (one control plane, two
# workers), in its own kubeconfig file, so no cluster of yours is touched. It
# refuses to run if a cluster of that name exists, and checks that the kubectl
# context starts with kind-. In it: Gateway API CRDs (standard channel), Traefik
# in namespace p06-05-edge, and namespace p06-05-app with the app, a watcher,
# load generators and a default-deny ingress NetworkPolicy plus explicit allows.
# Both namespaces are labelled restricted, and every workload carries the
# section 1 baseline. The watcher and Traefik are the two workloads that mount
# a ServiceAccount token: the watcher reads Pods and EndpointSlices of
# p06-05-app, Traefik watches the objects it routes (the chart's RBAC). The
# cluster is deleted at the end. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow, so the fsync is skipped. Never set it on a
# cluster whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/. The Traefik API is switched on without
# authentication (api.insecure) so the watcher can read the backend list; the
# NetworkPolicy lets only p06-05-app reach it. Lab only.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked
# against the SHA-256 published beside it; so are the Traefik chart (against
# the digest in the chart repository's index) and the Gateway API CRDs (against
# the digest GitHub publishes for the release asset). Third-party images are
# pinned by digest. docker, curl, jq, awk and diff are taken from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
LET=(a b c d e f g h i j k l m n o p q r s t u v w x y z); STEP=0
step() { echo "## step 5${LET[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p06-05-zd
NS=p06-05-app
EDGE=p06-05-edge
HOST=zd.example.test
URL=http://traefik.$EDGE.svc
KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 GW_V=v1.6.3 CHART_V=42.2.0
CHART_SHA=03ec772e0caab39f3d265db14014f56832ab420da98d6210f83d3ef908c077e5
GW_SHA=356c2b8e286a964dc20995435659ad1095386329974793af10bbfe3eff977fe5
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PY=python@sha256:03d49e06b761277805c529646a538515c22d7b1e2240fc62b704b0e027a2ae2e # 3.14.11-slim
FORTIO=fortio/fortio@sha256:516a4d9369652532ce85c1a7bb7893478fb8deb8f984df01d0a7cd7bcc3afeec # 1.77.0
TRAEFIK=v3.7.16@sha256:1336e85aaed293bd63d005086e0dd013b04078b26aaeb1c18b26a2f928af7e65
CP=$CLUSTER-control-plane W1=$CLUSTER-worker W2=$CLUSTER-worker2

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
ghapi() { local h=(); [ -n "$GITHUB_TOKEN" ] && h=(-H "Authorization: Bearer $GITHUB_TOKEN"); curl -fsSL "${h[@]}" "$@"; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published value" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# ---- manifests -------------------------------------------------------------
# The section 1 baseline, as the Pod-level and container-level lines every
# workload below carries.
PODSEC='  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'
CTRSEC='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}'
ns_yaml() {
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
EOF
}
# app_yaml NAME REPLICAS GRACE PRESTOP READY MAXSURGE MAXUNAVAILABLE GPU
# PRESTOP is seconds of native sleep (0 = none), READY 1 adds a readiness probe,
# GPU 1 asks for one example.com/gpu. The app is app.py: it starts listening 4 s
# after the container starts, as a service that loads something does.
app_yaml() {
  local rp='' lc='' res='{requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}'
  [ "$5" = 1 ] && rp='readinessProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 1}'
  [ "$4" -gt 0 ] && lc="lifecycle: {preStop: {sleep: {seconds: $4}}}"
  [ "$8" = 1 ] && res='{requests: {cpu: 50m, memory: 32Mi, example.com/gpu: 1}, limits: {memory: 64Mi, example.com/gpu: 1}}'
  cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS, labels: {app: $1}}
spec:
  replicas: $2
  selector: {matchLabels: {app: $1}}
  strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: $6, maxUnavailable: $7}}
  template:
    metadata: {labels: {app: $1, role: backend}}
    spec:
      serviceAccountName: app
$(echo "$PODSEC" | sed 's/^/    /')
      terminationGracePeriodSeconds: $3
      containers:
        - name: app
          image: $PY
          command: [python, -B, /app/app.py]
          env: [{name: START_DELAY, value: "4"}, {name: POD, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]
          ports: [{containerPort: 8080}]
          resources: $res
          $rp
          $lc
          $CTRSEC
          volumeMounts: [{name: app, mountPath: /app, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: app, configMap: {name: app}}, {name: tmp, emptyDir: {}}]
EOF
}
# route NAME HOST [PORT]: a Service and an Ingress for a host. The Service
# selects app=web unless SELECTOR is set, and sends to PORT (8080 by default).
route() {
  cat <<EOF
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS}
spec: {selector: {app: ${SELECTOR:-web}}, ports: [{port: 80, targetPort: ${3:-8080}}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: $1, namespace: $NS}
spec:
  ingressClassName: traefik
  rules: [{host: $2, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: $1, port: {number: 80}}}}]}}]
EOF
}
# cpod NAME IMAGE COMMAND ARG...: a restricted one-shot Pod. It runs on the
# control-plane node, so draining a worker never evicts the load generator.
cpod() {
  local n=$1 img=$2 cmd=$3 a="" x; shift 3
  for x in "$@"; do a="$a, \"$x\""; done
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $n, namespace: $NS, labels: {role: client}}
spec:
  restartPolicy: Never
  serviceAccountName: app
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
$PODSEC
  containers:
    - name: c
      image: $img
      command: $cmd
      args: [${a#, }]
      resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 128Mi}}
      $CTRSEC
      volumeMounts: [{name: app, mountPath: /app, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes: [{name: app, configMap: {name: app}}, {name: tmp, emptyDir: {}}]
EOF
}
fortio_pod() { local n=$1; shift; cpod "$n" "$FORTIO" '[/usr/bin/fortio]' "$@"; }
pod_done() { local i p; for i in $(seq 1 240); do p=$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null); case "$p" in Succeeded|Failed) return 0 ;; esac; sleep 1; done; return 1; }
# edge HOST PATH: one request through the ingress controller, from a throwaway
# Pod running get.py. It prints the status, the first line of the body and the
# time the request took.
edge() {
  local p=c$RANDOM
  cpod "$p" "$PY" '[python, -B, /app/get.py]' "$URL$2" "$1"
  pod_done "$p"
  kubectl -n $NS logs "$p"
  kubectl -n $NS delete pod "$p" --wait=false >/dev/null
}
code() { edge "$@" | awk '{print $1; exit}'; }
# load NAME PATH SECONDS QPS CONNS: steady traffic to HOST through the ingress.
# -stdclient: fortio's own client counts a stream cut before its last chunk as
# 200, the standard client as 204 ("OK code despite read error").
load() { fortio_pod "$1" load -stdclient -qps "$4" -c "$5" -t "$3"s -timeout 20s -allow-initial-errors -quiet -H "Host: $HOST" "$URL$2"; }
counts() { kubectl -n $NS logs "$1" | grep -E '^(Code|All done)' | sed 's/ [0-9.]* ms avg.*//'; }
workers() { kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | sed 's|node/||'; }
# timing SINCE: the watcher's numbers for the Pods deleted since SINCE.
timing() { kubectl -n $NS logs poller --since-time="$1" | awk '/fenced/{n=$(NF-1); if(n>f)f=n} /endpoint removed/{n=$(NF-1); if(m==""||n<m)m=n; if(n>x)x=n} END{printf "slowest Traefik fence: %d ms; Pods left the EndpointSlice after %d to %d ms", f, m, x}'; }
# fewest SINCE: the fewest ready endpoints the watcher saw after SINCE.
fewest() { kubectl -n $NS logs poller --since-time="$1" | awk '/ready endpoints/{if(m==""||$NF<m)m=$NF} END{print m}'; }

# ---- the two programs the Pods run -----------------------------------------
cat > app.py <<'PY'
# A small HTTP server that behaves like a well-written service: on SIGTERM it
# stops accepting, closes idle connections, finishes the requests in flight and
# exits.  /healthz: readiness.  /: the Pod name.  /slow?s=N: answer after N s.
# /stream?s=N: N one-second chunks (a generation).  /reset: close with a RST.
import os, signal, socket, struct, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
POD = os.environ.get("POD", "?")
conns, draining, done, srv = {}, threading.Event(), threading.Event(), None
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def setup(self): super().setup(); conns[self.connection] = False
    def finish(self):
        try: super().finish()
        finally: conns.pop(self.connection, None)
    def chunk(self, s):
        b = s.encode(); self.wfile.write(b"%x\r\n%s\r\n" % (len(b), b)); self.wfile.flush()
    def do_GET(self):
        conns[self.connection] = True
        try:
            path, _, q = self.path.partition("?"); n = float(q.partition("=")[2] or 0)
            if path == "/reset":
                self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.connection.close(); self.close_connection = True
            elif path == "/stream":
                print("stream start", flush=True)
                self.send_response(200); self.send_header("Transfer-Encoding", "chunked"); self.end_headers(); self.wfile.flush()
                for i in range(int(n)): time.sleep(1); self.chunk("tick %d\n" % i)
                self.chunk("done " + POD + "\n"); self.wfile.write(b"0\r\n\r\n")
                print("stream done", flush=True)
            else:
                if path == "/slow": time.sleep(n)
                b = (POD + "\n").encode(); self.send_response(200); self.send_header("Content-Length", str(len(b)))
                if draining.is_set(): self.send_header("Connection", "close"); self.close_connection = True
                self.end_headers(); self.wfile.write(b)
        except OSError: self.close_connection = True
        finally: conns[self.connection] = False
class S(ThreadingHTTPServer): request_queue_size = 128
def drain(*_):
    def go():
        draining.set(); print("SIGTERM: %d connection(s) open, %d busy" % (len(conns), sum(conns.values())), flush=True)
        if srv: srv.shutdown(); srv.socket.close()
        while conns:
            for c, busy in list(conns.items()):
                if not busy:
                    try: c.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
            time.sleep(0.2)
        print("drained, exiting", flush=True); done.set()
    threading.Thread(target=go).start()
signal.signal(signal.SIGTERM, drain)
time.sleep(float(os.environ.get("START_DELAY", "0")))
srv = S(("", 8080), H)
srv.serve_forever()
done.wait()
PY
cat > get.py <<'PY'
# One GET with a Host header: prints the status, the first line of the body
# and the time taken.
import sys, time, urllib.error as e, urllib.request as u
t = time.time()
try:
    r = u.urlopen(u.Request(sys.argv[1], headers={"Host": sys.argv[2]}), timeout=20); c, b = r.status, r.read()
except e.HTTPError as x: c, b = x.code, x.read()
except Exception as x: c, b = "no response", repr(x).encode()
print("%s %s (%.1f s)" % (c, (b.decode().strip().splitlines() or [""])[0][:90], time.time() - t))
PY
cat > poller.py <<'PY'
# Watches the Pods and the EndpointSlices of the app through the API, and the
# backend list of Traefik through its API, and prints on one clock how long
# after a Pod's deletion was requested each of them dropped it.
import json, os, ssl, threading, time, urllib.request as u
NS, TAPI = os.environ["NS"], os.environ["TRAEFIK_API"]
SA = "/var/run/secrets/kubernetes.io/serviceaccount/"
TOK = open(SA + "token").read().strip()
CTX = ssl.create_default_context(cafile=SA + "ca.crt")
t0, ip2pod, slices, last = {}, {}, {}, [None]
def log(m):
    t = time.time(); print(time.strftime("%H:%M:%S", time.gmtime(t)) + ".%03d " % (t * 1000 % 1000) + m, flush=True)
def ms(p): return int((time.time() - t0[p]) * 1000)
def watch(path, fn):
    while True:
        try:
            for line in u.urlopen(u.Request("https://kubernetes.default.svc" + path, headers={"Authorization": "Bearer " + TOK}), context=CTX):
                fn(json.loads(line))
        except Exception: time.sleep(1)
def pod(ev):
    o = ev["object"]; n = o["metadata"]["name"]; ip = o.get("status", {}).get("podIP")
    if ip: ip2pod[ip] = n
    if o["metadata"].get("deletionTimestamp") and n not in t0: t0[n] = time.time(); log(n + " deletion requested")
def eslice(ev):
    o = ev["object"]; sn = o["metadata"]["name"]; new = {}
    for e in o.get("endpoints", []): new[e["targetRef"]["name"]] = e.get("conditions", {}).get("ready") is not False
    old = slices.get(sn, {}); slices[sn] = {} if ev["type"] == "DELETED" else new
    for n, r in new.items():
        if old.get(n) and not r and n in t0: log("%s EndpointSlice: ready=false after %d ms" % (n, ms(n)))
    for n in old:
        if n not in new and n in t0: log("%s EndpointSlice: endpoint removed after %d ms" % (n, ms(n)))
    r = sum(v for s in slices.values() for v in s.values())
    if r != last[0]: last[0] = r; log("ready endpoints: %d" % r)
def traefik():
    prev = {}
    while True:
        try:
            now = {}
            for s in json.load(u.urlopen(TAPI + "/api/http/services", timeout=2)):
                if s["name"].endswith("@kubernetes"):
                    for x in s.get("loadBalancer", {}).get("servers", []):
                        ip = x["url"].split("//")[1].split(":")[0]; now[ip] = now.get(ip, True) and x.get("fenced", False)
            for ip, fenced in prev.items():
                p = ip2pod.get(ip)
                if p not in t0: continue
                if ip not in now: log("%s Traefik: dropped from the backend list after %d ms" % (p, ms(p)))
                elif now[ip] and not fenced: log("%s Traefik: fenced, no new requests after %d ms" % (p, ms(p)))
            prev = now
        except Exception: pass
        time.sleep(0.05)
for p, f in (("/api/v1/namespaces/%s/pods?watch=true&labelSelector=app%%3Dweb" % NS, pod),
             ("/apis/discovery.k8s.io/v1/namespaces/%s/endpointslices?watch=true&labelSelector=kubernetes.io/service-name%%3Dweb" % NS, eslice)):
    threading.Thread(target=watch, args=(p, f), daemon=True).start()
traefik()
PY

# =============================================================================
step 'the tools, the chart and the CRDs, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "curl -fsSL https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum | cut -d' ' -f1" helm.tgz || exit 2
get "traefik chart $CHART_V" "https://traefik.github.io/charts/traefik/traefik-$CHART_V.tgz" "$CHART_SHA" "curl -fsSL https://traefik.github.io/charts/index.yaml | awk '/^    digest:/{d=\$2} /^    version: $CHART_V\$/{print d; exit}'" traefik.tgz || exit 2
get "Gateway API $GW_V standard-install.yaml" "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GW_V/standard-install.yaml" "$GW_SHA" "ghapi https://api.github.com/repos/kubernetes-sigs/gateway-api/releases/tags/$GW_V | jq -r '.assets[] | select(.name==\"standard-install.yaml\") | .digest | sub(\"sha256:\";\"\")'" gateway-crds.yaml || exit 2
tar -xzf helm.tgz "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
echo
each <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

step 'a kind cluster of its own: one control plane, two workers, etcd without fsync'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $work/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
each <<'CMD'
kubectl get nodes
kubectl version -o json | jq -r '.serverVersion.gitVersion'
CMD

step 'the edge: Gateway API CRDs, two restricted namespaces and Traefik, with a default-deny ingress policy'
ns_yaml $EDGE > ns.yaml; echo --- >> ns.yaml; ns_yaml $NS >> ns.yaml
cat > netpol.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-edge-and-clients, namespace: $NS}
spec:
  podSelector: {matchLabels: {role: backend}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $EDGE}}}, {podSelector: {matchLabels: {role: client}}}]
      ports: [{port: 8080}, {port: 8081}]   # 8081: a port nothing listens on, step 5p
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $EDGE}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-app-namespace, namespace: $EDGE}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}}]
      ports: [{port: 8000}, {port: 8080}]
EOF
cat > traefik-values.yaml <<EOF
image:
  tag: $TRAEFIK
ingressClass: {enabled: true, name: traefik, isDefaultClass: false}
providers:
  kubernetesIngress: {ingressClass: traefik, namespaces: [$NS]}
  kubernetesCRD: {enabled: false}
  # The Gateway provider reads the controller's own Service to set the Gateway
  # address, so its watch list must hold the controller's namespace too.
  kubernetesGateway: {enabled: true, namespaces: [$NS, $EDGE]}
gateway: {enabled: false}
api: {insecure: true}        # lab only: the watcher reads the backend list
accessLog: {enabled: true, format: json, filters: {statusCodes: "400-599"}}
additionalArguments: ["--serverstransport.forwardingtimeouts.responseheadertimeout=2s"]
service: {spec: {type: ClusterIP}}
resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 256Mi}}
nodeSelector: {node-role.kubernetes.io/control-plane: ""}   # off the workers that get drained
tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
EOF
each <<'CMD'
kubectl apply -f ns.yaml
kubectl apply --server-side -f gateway-crds.yaml | wc -l
kubectl get crd httproutes.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
kubectl apply -f netpol.yaml
helm install traefik traefik.tgz --namespace "$EDGE" -f traefik-values.yaml --wait --timeout 4m | grep -E '^(NAME|STATUS):'
kubectl -n "$EDGE" get pods
kubectl get ingressclass,gatewayclass
CMD

step 'the app: four Pods behind a Service and an Ingress, and a watcher'
kubectl -n $NS create configmap app --from-file=app.py --from-file=get.py --from-file=poller.py >/dev/null
TIP=$(kubectl -n $EDGE get pod -l app.kubernetes.io/name=traefik -o jsonpath='{.items[0].status.podIP}')
cat > rbac.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: app, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: poller, namespace: $NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: poller, namespace: $NS}
rules:
  - {apiGroups: [""], resources: [pods], verbs: [get, list, watch]}
  - {apiGroups: [discovery.k8s.io], resources: [endpointslices], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: poller, namespace: $NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: poller}
subjects: [{kind: ServiceAccount, name: poller, namespace: $NS}]
---
apiVersion: v1
kind: Pod
metadata: {name: poller, namespace: $NS, labels: {role: poller}}
spec:
  serviceAccountName: poller
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  automountServiceAccountToken: true   # the one workload here that calls the API
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: poller
      image: $PY
      command: [python, -B, /app/poller.py]
      env: [{name: NS, value: $NS}, {name: TRAEFIK_API, value: "http://$TIP:8080"}]
      resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}
      $CTRSEC
      volumeMounts: [{name: app, mountPath: /app, readOnly: true}]
  volumes: [{name: app, configMap: {name: app}}]
EOF
app_yaml web 4 2 0 0 1 1 0 > web.yaml; cp web.yaml prev.yaml
route web $HOST > route.yaml
each <<'CMD'
kubectl apply -f rbac.yaml
kubectl apply -f web.yaml -f route.yaml
kubectl -n "$NS" rollout status deploy/web --timeout=180s
kubectl -n "$NS" get deploy web -o jsonpath='{.spec.template.spec.securityContext}{"\n"}{.spec.template.spec.containers[0].securityContext}{"\n"}'
CMD
route_ok() { [ "$(code $HOST /)" = 200 ]; }
wait_until 120 route_ok
each <<'CMD'
edge "$HOST" /
CMD

# One configuration per step: GRACE PRESTOP READY MAXUNAVAILABLE.
# The API server refuses a preStop sleep longer than the grace period, so the
# grace period is raised before the sleep is added.
CONFIGS=("2 0 0 1" "2 0 1 1" "30 0 1 1" "30 5 1 1" "30 5 1 0")
TITLES=('the negative control: no readiness probe, no preStop, a 2 s grace period'
        'fix 1: a readiness probe'
        'fix 2: a 30 s grace period'
        'fix 3: a preStop sleep of 5 s'
        'fix 4: maxUnavailable 0')
for i in 0 1 2 3 4; do
  step "a rolling restart under load. ${TITLES[$i]}"
  if [ "$i" = 3 ]; then
    echo '(deliberate) first the sleep alone, with the 2 s grace period of the earlier steps:'
    app_yaml web 4 2 5 1 1 1 0 > refused.yaml
    each <<'CMD'
kubectl apply -f refused.yaml
CMD
  fi
  if [ "$i" -gt 0 ]; then
    read -r g p r m <<<"${CONFIGS[$i]}"
    app_yaml web 4 "$g" "$p" "$r" 1 "$m" 0 > web.yaml
    run <<'CMD'
diff prev.yaml web.yaml
CMD
    out=$(kubectl apply -f web.yaml 2>&1) || echo "APPLY FAILED: $out"
    kubectl -n $NS rollout status deploy/web --timeout=180s >/dev/null; cp web.yaml prev.yaml
  fi
  each <<'CMD'
kubectl -n "$NS" get deploy web -o jsonpath='grace={.spec.template.spec.terminationGracePeriodSeconds} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} readiness={.spec.template.spec.containers[0].readinessProbe.httpGet.path} preStop={.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}{"\n"}'
CMD
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  load fast / 105 100 8; load long '/stream?s=6' 105 1 6
  sleep 8
  each <<'CMD'
for r in 1 2; do kubectl -n "$NS" rollout restart deploy/web; kubectl -n "$NS" rollout status deploy/web --timeout=180s | tail -n 1; sleep 8; done
CMD
  pod_done fast; pod_done long
  echo '100 requests per second for 105 s over two rolling restarts, each answered at once (fast):'; counts fast
  echo; echo 'one request per second, each a 6 s stream (long; Code 204 is a stream cut before its end):'; counts long
  echo; echo "fewest ready endpoints during the rolls: $(fewest "$since")"
  echo "$(timing "$since")"; echo
  kubectl -n $NS delete pod fast long --wait=false >/dev/null
  sleep 12
done

step 'endpoint propagation: from the delete to the EndpointSlice and to Traefik'
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
run <<'CMD'
for i in 1 2 3; do
  p=$(kubectl -n "$NS" get pod -l app=web -o jsonpath='{.items[?(@.status.phase=="Running")].metadata.name}' | cut -d' ' -f1)
  kubectl -n "$NS" delete pod "$p" --wait=false
  sleep 1
  [ "$i" = 1 ] && kubectl -n "$NS" get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[0].endpoints[*]}{.targetRef.name} ready={.conditions.ready} serving={.conditions.serving} terminating={.conditions.terminating}{"\n"}{end}'
  sleep 13
done
CMD
each <<'CMD'
kubectl -n "$NS" logs poller --since-time="$since"
CMD

step 'a node drain under the same load, with all four fixes'
cat > pdb.yaml <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web, namespace: $NS}
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  selector: {matchLabels: {app: web}}
EOF
kubectl apply -f pdb.yaml >/dev/null
busiest() { kubectl -n $NS get pod -l app=web -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | sort -rn | awk 'NR==1{print $2}'; }
drain_trial() {
  local node since; node=$(busiest); NODE=$node; since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  load fast / 90 100 8; load long '/stream?s=6' 90 1 6
  sleep 8
  each <<'CMD'
kubectl cordon "$NODE"
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=150s
CMD
  pod_done fast; pod_done long
  echo '100 requests per second for 90 s (fast):'; counts fast
  echo; echo 'one 6 s stream per second (long; Code 204 is a stream cut before its end):'; counts long
  echo; echo "fewest ready endpoints during the drain: $(fewest "$since")"; echo
  kubectl -n $NS delete pod fast long --wait=false >/dev/null
  kubectl uncordon "$NODE" >/dev/null
}
sleep 3
each <<'CMD'
kubectl -n "$NS" get pdb web
CMD
drain_trial

step 'the same drain with the negative control (deliberate: expect failed requests)'
app_yaml web 4 2 0 0 1 1 0 > web.yaml
kubectl apply -f web.yaml >/dev/null; kubectl -n $NS rollout status deploy/web --timeout=180s >/dev/null
sleep 5
drain_trial
app_yaml web 4 30 5 1 1 0 0 > web.yaml
kubectl apply -f web.yaml >/dev/null; kubectl -n $NS rollout status deploy/web --timeout=180s >/dev/null

# ---- the status codes of an edge -------------------------------------------
TRI=$(date -u +%Y-%m-%dT%H:%M:%SZ)
step '404: no router matches the Host header'
each <<'CMD'
edge nothing.example.test /
kubectl -n "$NS" get ingress web -o custom-columns=NAME:.metadata.name,HOSTS:.spec.rules[*].host
CMD

step '503: the router matches and the Service has no ready endpoint (a selector typo)'
SELECTOR=wbe route empty empty.example.test > empty.yaml
kubectl apply -f empty.yaml >/dev/null
sleep 5
each <<'CMD'
edge empty.example.test /
kubectl -n "$NS" get svc empty -o jsonpath='selector={.spec.selector}{"\n"}'
kubectl -n "$NS" get pod -l app=wbe
kubectl -n "$NS" get endpointslice -l kubernetes.io/service-name=empty -o jsonpath='{range .items[*]}endpoints={.endpoints}{"\n"}{end}'
kubectl -n "$NS" describe ingress empty | sed -n '/^Rules/,$p'
CMD

step '502, first way: the backend closes the connection before it answers'
each <<'CMD'
edge "$HOST" /reset
CMD

step '502, second way: the Service points at a port nothing listens on'
route badport badport.example.test 8081 > badport.yaml
kubectl apply -f badport.yaml >/dev/null
sleep 5
each <<'CMD'
edge badport.example.test /
kubectl -n "$NS" get endpointslice -l kubernetes.io/service-name=badport -o jsonpath='port={.items[0].ports[0].port} ready={.items[0].endpoints[*].conditions.ready}{"\n"}'
kubectl -n "$NS" get pod -l app=web -o jsonpath='containerPort={.items[0].spec.containers[0].ports[0].containerPort}{"\n"}'
CMD

step '504: the backend answers after the proxy gave up (a 2 s header timeout, a 5 s answer)'
each <<'CMD'
edge "$HOST" '/slow?s=5'
CMD

step 'Gateway API: the same faults read from the route status'
cat > gw.yaml <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: zd, namespace: $NS}
spec:
  gatewayClassName: traefik
  listeners: [{name: http, port: 8000, protocol: HTTP, hostname: "*.example.test", allowedRoutes: {namespaces: {from: Same}}}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: ok, namespace: $NS}
spec: {parentRefs: [{name: zd}], hostnames: [gw.example.test], rules: [{backendRefs: [{name: web, port: 80}]}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: missing-backend, namespace: $NS}
spec: {parentRefs: [{name: zd}], hostnames: [missing.example.test], rules: [{backendRefs: [{name: no-such-service, port: 80}]}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: wrong-host, namespace: $NS}
spec: {parentRefs: [{name: zd}], hostnames: [app.other.test], rules: [{backendRefs: [{name: web, port: 80}]}]}
EOF
kubectl apply -f gw.yaml >/dev/null
hr_ok() { [ -n "$(kubectl -n $NS get httproute wrong-host -o jsonpath='{.status.parents[0].conditions[0].type}')" ]; }
wait_until 60 hr_ok
sleep 3
each <<'CMD'
kubectl -n "$NS" get gateway zd -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
kubectl -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{range .status.parents[*].conditions[*]}  {.type}={.status} ({.reason}){"\n"}{end}{end}'
edge gw.example.test /
edge missing.example.test /
edge app.other.test /
CMD

step 'who answered: the controller access log for those requests'
run <<'CMD'
kubectl -n "$EDGE" logs deploy/traefik --since-time="$TRI" | jq -cR 'fromjson? | select(.DownstreamStatus != null) | {RequestHost, RequestPath, DownstreamStatus, OriginStatus, Router: (.RouterName // "none")}'
CMD


# ---- no spare accelerator ---------------------------------------------------
step 'a fake accelerator: one example.com/gpu on each worker, set by a patch to the node status'
each <<'CMD'
for n in $(workers); do kubectl patch node "$n" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/example.com~1gpu","value":"1"}]'; done
CMD
gpu_ok() { [ "$(kubectl get nodes -o jsonpath='{.items[*].status.allocatable.example\.com/gpu}')" = "1 1" ]; }
wait_until 60 gpu_ok
each <<'CMD'
kubectl get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.example\.com/gpu'
CMD

step 'maxSurge 1 with no spare accelerator: the surge Pod waits Pending (deliberate)'
app_yaml infer 2 30 5 1 1 0 1 > infer.yaml
SELECTOR=infer route infer infer.example.test > infer-route.yaml
kubectl apply -f infer.yaml -f infer-route.yaml >/dev/null
kubectl -n $NS rollout status deploy/infer --timeout=120s >/dev/null
each <<'CMD'
kubectl -n "$NS" get deploy infer -o jsonpath='maxSurge={.spec.strategy.rollingUpdate.maxSurge} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} gpu={.spec.template.spec.containers[0].resources.limits.example\.com/gpu}{"\n"}'
kubectl -n "$NS" rollout restart deploy/infer
sleep 20
kubectl -n "$NS" get pod -l app=infer -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName'
kubectl -n "$NS" get events --field-selector reason=FailedScheduling -o jsonpath='{.items[-1:].message}{"\n"}'
kubectl -n "$NS" rollout status deploy/infer --timeout=20s
CMD

# generation WHAT: two 20 s streams through the ingress, then WHAT happens to
# the Deployment while they run. The Pods' own logs, with the container runtime's
# timestamps, show the streams and the SIGTERM.
generation() {
  each <<'CMD'
kubectl -n "$NS" get deploy infer -o jsonpath='grace={.spec.template.spec.terminationGracePeriodSeconds} preStop={.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}{"\n"}'
CMD
  fortio_pod gen load -stdclient -n 2 -c 2 -qps 0 -timeout 40s -quiet -H "Host: infer.example.test" "$URL/stream?s=20"
  wait_until 60 sh -c "kubectl -n $NS logs -l app=infer --prefix | grep -c 'stream start' | grep -qx 2"
  kubectl -n $NS logs -f -l app=infer --prefix --timestamps --ignore-errors > logs.txt 2>&1 &
  local lp=$!; sleep 2; t0=$SECONDS
  each <<CMD
$1
kubectl -n "\$NS" rollout status deploy/infer --timeout=180s | tail -n 1
CMD
  echo "the roll took $((SECONDS-t0)) seconds"; echo
  pod_done gen; sleep 3; kill $lp 2>/dev/null
  echo 'two 20 s generations, started before the roll:'; counts gen; echo
  echo 'what the old Pods logged (container runtime timestamps):'
  sed -E 's/(\.[0-9]{3})[0-9]{6}Z/\1Z/; s/^\[pod\/infer-[a-z0-9]+-([a-z0-9]+)\/app\]/[\1]/' logs.txt | grep -E 'stream|SIGTERM|drained' | sort -k2; echo
  kubectl -n $NS delete pod gen --wait=false >/dev/null
}

step 'maxSurge 0, maxUnavailable 1: the new Pod takes the accelerator the old one frees, and a generation in flight finishes (30 s grace)'
app_yaml infer 2 30 5 1 0 1 1 > infer.yaml
generation 'kubectl apply -f infer.yaml'

step 'the same roll with a 2 s grace period and no preStop: the generations are cut (deliberate)'
app_yaml infer 2 2 0 1 0 1 1 > infer.yaml
out=$(kubectl apply -f infer.yaml 2>&1) || echo "APPLY FAILED: $out"
kubectl -n $NS rollout status deploy/infer --timeout=180s >/dev/null
generation 'kubectl -n "$NS" rollout restart deploy/infer'

step 'the footprint, then cleanup'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$W1" "$W2"
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
check 'the API answers' kubectl get --raw /readyz
check 'no worker is left cordoned' sh -c '! kubectl get nodes -o jsonpath="{.items[*].spec.unschedulable}" | grep -q true'
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
each <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0
