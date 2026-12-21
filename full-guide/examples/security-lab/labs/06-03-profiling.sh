#!/usr/bin/env bash
# Lab 06.03, profiling steps: continuous profiling as a fourth signal next to
# metrics, logs and traces. Tier A (kind).
#
# Run this ONLY against a kind cluster you own, from any directory. It refuses
# any kubectl context that is not kind-*. Its output is appended to the
# chapter's transcript as steps 8a to 8g.
#
# What it shows:
#   8a  a Go service, Grafana Pyroscope 2.5.1 in single-binary mode, which
#       serves net/http/pprof on its own port, run with the baseline
#   8b  a CPU profile and a heap profile taken on demand through
#       kubectl port-forward
#   8c  both read with go tool pprof -top
#   8d  Grafana Alloy scraping the service in pull mode and writing to
#       Pyroscope, which stores the profiles
#   8e  a stored profile read back with profilecli and the HTTP API
#   8f  who may reach the pprof endpoint: a policy refuses a Pod in another
#       namespace
#   8g  cleanup
#
# Pyroscope plays two roles here: it is the profile store and, because it is a
# Go program that serves /debug/pprof, the service that gets profiled. With
# your own service, only the scrape target changes. Span profiles and eBPF
# profiling are not run: the first needs a service built with the Pyroscope Go
# SDK and a Grafana with Tempo and Pyroscope data sources, the second needs a
# privileged DaemonSet. The chapter describes both from the upstream docs.
#
# It creates two namespaces, p06-03-profiling and p06-03-prof-probe, both
# labelled restricted, with default-deny NetworkPolicies, and nothing outside
# them. Needs kubectl, docker, curl, jq and sha256sum (or shasum) on the
# machine that runs it, which must be Linux on amd64 with a local Docker
# engine. go tool pprof runs from the golang image pinned below, because the
# host need not have Go: the function go() starts that image with no network, a
# read-only root, no capabilities and the current directory mounted read-only.
# profilecli is downloaded at a pinned release and checked against its
# published SHA-256.
set +e

NS=p06-03-profiling
PROBE=p06-03-prof-probe
PYROSCOPE_IMG=grafana/pyroscope@sha256:ffa320ec820b7d0b3c4f043d50c322172a7efad3c66a2eb3e2b3d18b9f58ecbd # grafana/pyroscope:2.5.1
ALLOY_IMG=grafana/alloy@sha256:4c3615f23c8dd0de91ba7bac5498f1303cd1c118d6105a7b68ea6038d8df1a90 # grafana/alloy:v1.22.1-distroless
CURL_IMG=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # curlimages/curl:8.10.1
GO_IMG=golang@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1 # golang:1.27.5-alpine
PROFILECLI_VER=2.5.1
PROFILECLI_SHA=7855959655601f0f564949252b1e249dce4a99c2864c613302be96f1b63e48a1 # profilecli_2.5.1_linux_amd64.tar.gz
PORT=4040
export NS PROBE PYROSCOPE_IMG ALLOY_IMG CURL_IMG GO_IMG PROFILECLI_VER PROFILECLI_SHA PORT

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

# The lab API server restarts now and then when the host is busy. Retry a
# kubectl call that failed that way, so the transcript shows the answer and
# not the restart. port-forward runs in the background and is passed through.
kubectl() {
  local out rc n=0 a
  for a in "$@"; do
    [ "$a" = port-forward ] && { command kubectl "$@"; return; }
  done
  while :; do
    out=$(command kubectl "$@" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && [ "$n" -lt 36 ] && printf '%s' "$out" | grep -Eq ': EOF|rbac: RBAC|connection refused|TLS handshake timeout|Client.Timeout|cannot (get|list|watch|create|patch|update|delete) resource'; then
      n=$((n + 1)); sleep 5; continue
    fi
    [ -n "$out" ] && printf '%s\n' "$out"
    return "$rc"
  done
}

# go tool pprof from the pinned golang image. The profile files are in the
# current directory, which the container sees read-only. The go command builds
# the pprof tool on first use, and runs it from /tmp, so /tmp allows exec; a
# build cache in the work directory keeps the later calls short.
go() {
  docker run --rm --network none --read-only --tmpfs /tmp:exec --cap-drop ALL \
    --security-opt no-new-privileges -u "$(id -u):$(id -g)" -e HOME=/tmp -e GOCACHE=/gocache \
    -v "$work/gocache:/gocache" -v "$PWD:/w:ro" -w /w "$GO_IMG" go "$@"
}

ctx=$(command kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
# The pinned profilecli archive and its digest are for Linux on amd64, and go()
# bind-mounts the work directory, so the Docker engine must run on the machine that runs this script.
plat=$(uname -sm)
[ "$plat" = "Linux x86_64" ] || { echo "refusing to run: this lab is pinned to the linux_amd64 profilecli archive, and this machine is '$plat'" >&2; exit 2; }
dh=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)}
case "$dh" in
  ""|unix://*) ;;
  *) echo "refusing to run: the Docker engine at '$dh' is not local, and go() mounts a local directory" >&2; exit 2 ;;
esac
# Accept shasum -a 256 where sha256sum is missing.
if ! command -v sha256sum >/dev/null && command -v shasum >/dev/null; then
  sha256sum() { shasum -a 256 "$@"; }
fi
for t in docker curl jq sha256sum tar; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
if command kubectl get ns "$NS" >/dev/null 2>&1 || command kubectl get ns "$PROBE" >/dev/null 2>&1; then
  echo "refusing to start: namespace $NS or $PROBE already exists" >&2; exit 2
fi

work=$(mktemp -d) && mkdir "$work/gocache" && cd "$work" || exit 1
PF=""
cleanup() {
  [ -n "$PF" ] && kill "$PF" 2>/dev/null
  command kubectl delete ns "$NS" "$PROBE" --wait=false >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# ---------------------------------------------------------------- manifests
cat > namespaces.yaml <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: p06-03-profiling
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p06-03-prof-probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
EOF

cat > policies.yaml <<'EOF'
# The profiling namespace: nothing in, nothing out, then three explicit allows.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p06-03-profiling
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pyroscope-from-alloy
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: pyroscope}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: alloy}
      ports:
        - {protocol: TCP, port: 4040}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: alloy-to-pyroscope-and-dns
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: alloy}
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: pyroscope}
      ports:
        - {protocol: TCP, port: 4040}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
# The probe namespace may send to the profiling namespace and to DNS, so a
# refusal can only come from the profiling side.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p06-03-prof-probe
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: probe-egress
  namespace: p06-03-prof-probe
spec:
  podSelector:
    matchLabels: {app: probe}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-03-profiling}
      ports:
        - {protocol: TCP, port: 4040}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
EOF

cat > pyroscope.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pyroscope
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pyroscope
  namespace: $NS
spec:
  replicas: 1
  strategy:
    type: Recreate        # one instance, local filesystem storage
  selector:
    matchLabels: {app: pyroscope}
  template:
    metadata:
      labels: {app: pyroscope}
    spec:
      serviceAccountName: pyroscope
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        fsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pyroscope
          image: $PYROSCOPE_IMG
          args:
            - -config.file=/etc/pyroscope/config.yaml
            - -self-profiling.disable-push=true   # only scraped profiles get stored
          ports:
            - {name: http, containerPort: 4040}
          readinessProbe:
            httpGet: {path: /ready, port: http}
            periodSeconds: 5
            failureThreshold: 24
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 100m, memory: 256Mi}
            limits: {memory: 768Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: data, mountPath: /data}
      volumes:
        - name: tmp
          emptyDir: {}
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pyroscope
  namespace: $NS
spec:
  selector: {app: pyroscope}
  ports:
    - {name: http, port: 4040, targetPort: http}
EOF

cat > alloy.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: alloy
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: alloy-config
  namespace: $NS
data:
  config.alloy: |
    pyroscope.write "store" {
      endpoint {
        url = "http://pyroscope:4040"
      }
    }

    pyroscope.scrape "service" {
      targets         = [{"__address__" = "pyroscope:4040", "service_name" = "pyroscope"}]
      forward_to      = [pyroscope.write.store.receiver]
      scrape_interval = "15s"

      profiling_config {
        profile.process_cpu { enabled = true }
        profile.memory      { enabled = true }
        profile.goroutine   { enabled = true }
        profile.block       { enabled = false }
        profile.mutex       { enabled = false }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: alloy
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels: {app: alloy}
  template:
    metadata:
      labels: {app: alloy}
    spec:
      serviceAccountName: alloy
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: alloy
          image: $ALLOY_IMG
          args:
            - run
            - --server.http.listen-addr=0.0.0.0:12345
            - --storage.path=/var/lib/alloy/data
            - --disable-reporting
            - /etc/alloy/config.alloy
          ports:
            - {name: http, containerPort: 12345}
          readinessProbe:
            httpGet: {path: /-/ready, port: http}
            periodSeconds: 5
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 192Mi}
            limits: {memory: 512Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/alloy, readOnly: true}
            - {name: data, mountPath: /var/lib/alloy}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap:
            name: alloy-config
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
EOF

cat > probe.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe
  namespace: $PROBE
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: $PROBE
  labels: {app: probe}
spec:
  serviceAccountName: probe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: $CURL_IMG
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: tmp
      emptyDir: {}
EOF

# One more policy, applied for a moment in step 8f: the profiling namespace
# lets the probe namespace reach the pprof port.
cat > allow-probe.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pyroscope-from-probe
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: pyroscope}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-03-prof-probe}
      ports:
        - {protocol: TCP, port: 4040}
EOF

# ------------------------------------------------------------------ step 8a
echo '## step 8a: a Go service that serves pprof, with the baseline'
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns p06-03-profiling p06-03-prof-probe -L pod-security.kubernetes.io/enforce
CMD
run <<'CMD'
kubectl apply -f policies.yaml
CMD
run <<'CMD'
kubectl apply -f pyroscope.yaml
kubectl -n p06-03-profiling rollout status deployment/pyroscope --timeout=300s
CMD
run <<'CMD'
kubectl -n p06-03-profiling get pods -l app=pyroscope
kubectl -n p06-03-profiling get deployment pyroscope -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
CMD
run <<'CMD'
kubectl -n p06-03-profiling port-forward svc/pyroscope 4040:4040 >/dev/null 2>&1 &
PF=$!
for i in $(seq 1 30); do curl -sf "localhost:4040/ready" >/dev/null && break; sleep 2; done
curl -s -o /dev/null -w '%{http_code}\n' localhost:4040/debug/pprof/
curl -s localhost:4040/debug/pprof/ | grep -oE "href='[a-z]+\?debug=1'" | sed "s/href='//; s/?debug=1'//" | sort
CMD

# ------------------------------------------------------------------ step 8b
echo
echo '## step 8b: a CPU profile and a heap profile, on demand'
run <<'CMD'
pids=""
for i in 1 2 3 4; do
  ( end=$((SECONDS + 14)); while [ $SECONDS -lt $end ]; do curl -s -H 'Accept-Encoding: gzip' -o /dev/null "localhost:4040/metrics"; done ) &
  pids="$pids $!"
done
curl -s -o cpu.pb.gz "localhost:4040/debug/pprof/profile?seconds=10"
wait $pids
curl -s -o heap.pb.gz "localhost:4040/debug/pprof/heap"
ls cpu.pb.gz heap.pb.gz
gzip -t cpu.pb.gz heap.pb.gz && echo "both files are gzip: a pprof profile is a gzipped protobuf"
CMD

# ------------------------------------------------------------------ step 8c
echo
echo '## step 8c: read them with go tool pprof'
run <<'CMD'
docker pull -q golang@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1
go version
CMD
run <<'CMD'
go tool pprof -top -nodecount=10 cpu.pb.gz
CMD
run <<'CMD'
go tool pprof -top -cum -nodecount=10 cpu.pb.gz
CMD
run <<'CMD'
go tool pprof -top -nodecount=8 -sample_index=inuse_space heap.pb.gz
CMD

# ------------------------------------------------------------------ step 8d
echo
echo '## step 8d: Alloy scrapes the service and Pyroscope stores the profiles'
run <<'CMD'
kubectl apply -f alloy.yaml
kubectl -n p06-03-profiling rollout status deployment/alloy --timeout=600s
CMD
# Wait until Pyroscope answers a merge query for the scraped service, and
# record how long that took.
run <<'CMD'
SECONDS=0; total=0
for i in $(seq 1 60); do
  now=$(date +%s)
  jq -n --argjson s $(( (now - 3600) * 1000 )) --argjson e $(( now * 1000 )) \
    '{start: $s, end: $e, labelSelector: "{service_name=\"pyroscope\"}", profileTypeID: "process_cpu:cpu:nanoseconds:cpu:nanoseconds"}' > merge.json
  total=$(curl -s -H 'Content-Type: application/json' -d @merge.json "localhost:4040/querier.v1.QuerierService/SelectMergeStacktraces" | jq -r '.flamegraph.total // 0' 2>/dev/null)
  [ "${total:-0}" -gt 0 ] && break
  sleep 5
done
echo "seconds from the first poll to a stored profile: $SECONDS"
[ "${total:-0}" -gt 0 ] || { echo "nothing stored after 5 minutes; the logs follow"; kubectl -n p06-03-profiling logs deploy/alloy --tail=40 | grep -v 'finished node evaluation\|finished complete graph' | cut -c1-220; kubectl -n p06-03-profiling logs deploy/pyroscope --tail=30 | grep -v 'polling compaction' | cut -c1-220; }
curl -s -H 'Content-Type: application/json' -d @merge.json "localhost:4040/querier.v1.QuerierService/SelectMergeStacktraces" |
  jq -r '"names in the flame graph: \(.flamegraph.names | length)", "total: \(.flamegraph.total) ns of CPU"'
CMD

# ------------------------------------------------------------------ step 8e
echo
echo '## step 8e: read a stored profile back'
run <<'CMD'
curl -fsSL -o profilecli.tar.gz "https://github.com/grafana/pyroscope/releases/download/v2.5.1/profilecli_2.5.1_linux_amd64.tar.gz"
curl -fsSL -o checksums.txt "https://github.com/grafana/pyroscope/releases/download/v2.5.1/checksums.txt"
echo "7855959655601f0f564949252b1e249dce4a99c2864c613302be96f1b63e48a1  profilecli.tar.gz" | sha256sum -c - &&
grep " profilecli_2.5.1_linux_amd64.tar.gz\$" checksums.txt | cut -d' ' -f1 | grep -qx 7855959655601f0f564949252b1e249dce4a99c2864c613302be96f1b63e48a1 && echo "the release's checksums.txt lists the same digest" &&
tar -xzf profilecli.tar.gz profilecli &&
./profilecli --version | head -1
CMD
# The unpacking and the first run in the block above happen only if both checks
# before them pass (the && chain). This silent gate stops the lab otherwise: the
# queries below run only if the archive is the pinned one and checksums.txt
# lists the same hash.
{ echo "$PROFILECLI_SHA  profilecli.tar.gz" | sha256sum -c - \
  && grep " profilecli_${PROFILECLI_VER}_linux_amd64.tar.gz\$" checksums.txt | cut -d' ' -f1 | grep -qx "$PROFILECLI_SHA"; } >/dev/null 2>&1 \
  || { rm -f profilecli profilecli.tar.gz; echo "profilecli does not match its pinned and published SHA-256; stopping" >&2; exit 1; }
run <<'CMD'
./profilecli query series --url http://localhost:4040 --output=json > series.json 2> series.err
jq -r '.series[].__profile_type__' series.json | sort -u
CMD
run <<'CMD'
./profilecli query profile --url http://localhost:4040 --query '{service_name="pyroscope"}' \
  --profile-type=process_cpu:cpu:nanoseconds:cpu:nanoseconds --from=now-1h --to=now \
  --output=pprof=stored-cpu.pprof 2>&1 | sed -E 's/ (from|to)=[^ ]+//g'
go tool pprof -top -nodecount=8 stored-cpu.pprof
CMD

# ------------------------------------------------------------------ step 8f
echo
echo '## step 8f: who may reach the pprof endpoint'
run <<'CMD'
kubectl apply -f probe.yaml
kubectl -n p06-03-prof-probe wait --for=condition=Ready pod/probe --timeout=300s
CMD
run <<'CMD'
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
CMD
run <<'CMD'
kubectl apply -f allow-probe.yaml
sleep 10
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
CMD
run <<'CMD'
kubectl delete -f allow-probe.yaml
sleep 20
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
CMD

# ------------------------------------------------------------------ step 8g
echo
echo '## step 8g: tear down what the lab created'
run <<'CMD'
kill "$PF"; PF=""
kubectl delete ns p06-03-profiling p06-03-prof-probe --wait=true --timeout=300s
kubectl get ns --no-headers | grep -c '^p06-03-prof' | sed 's/^/namespaces left: /'
CMD
echo '## done'
