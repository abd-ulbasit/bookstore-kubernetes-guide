#!/usr/bin/env bash
# Lab 06.03, timing steps: one request to a TLS front door, timed by curl from
# outside and by the spans of every hop from inside, then set side by side.
# Tier A (kind, a cluster this script creates).
#
# Run this ONLY on a machine where creating and deleting a kind cluster named
# p06-03-timing is fine. It refuses any kubectl context that is not kind-*.
# Its output is appended to the chapter's transcript as steps 10a to 10g.
# Nothing here reaches a cloud account.
#
# What it shows:
#   10a  kind and kubectl at pinned releases, checked against published SHA-256;
#        a one-node kind cluster (the restricted default of the guide's kind
#        config), with etcd fsync off because the cluster is disposable
#   10b  a namespace labelled restricted, default-deny policies, a Collector,
#        three Envoy proxies standing in for storefront, orders and payments
#        (the Bookstore's binaries emit no spans), a curl client; a TLS
#        certificate made with openssl for the front door; deliberate: the
#        client cannot reach the second hop directly
#   10c  one request with curl -w: DNS, connect, TLS, first byte, total
#   10d  the same request's spans, found by the x-request-id of the response:
#        start, duration and self time of each
#   10e  the two views set side by side as one ledger that adds up to curl's
#        total, and what no span contains
#   10f  two more requests in one curl run: a new connection with warm hops,
#        then the same connection reused
#   10g  the footprint, then cleanup
#
# The three proxies emit spans through Envoy's OpenTelemetry tracer to a
# Collector, whose debug exporter prints them; the chapter's Tempo is not used
# here. Each proxy injects a fixed delay (30, 60 and 120 ms) with Envoy's fault
# filter, so the self time of each hop has a known answer. Those delays are the
# lab's stand-in for handler work; the proxies are not the Bookstore's services.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable,
# so the fsync is skipped. Never set it on a cluster whose data you need. The
# Pod Security default is the one of examples/security-lab/kind/. Needs docker,
# curl, openssl and sha256sum (or shasum). kind and kubectl are downloaded at a
# pinned release and checked against the SHA-256 published beside it. Third-
# party images are pinned by digest. The step that induces a failure is
# labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p06-03-timing
NS=p06-03-timing
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ENVOY_IMG=docker.io/envoyproxy/envoy@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded # distroless-v1.40.2
OTELCOL_IMG=ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0 # 0.167.0
CURL_IMG=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # 8.10.1
SUF=.$NS.svc.cluster.local
export NS

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl awk openssl paste sort; do command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release; the script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file. On any mismatch the
# download is removed and the caller stops the script.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub
  got=$(sha256_of "$5"); pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then echo "$1: sha256 ${3:0:16}... matches the pin and the published file"; else echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; fi
}

# ---------------------------------------------------------------- awk helpers
# parse.awk: the Collector's debug exporter prints spans as text. This turns
# each span into one tab-separated line: trace, parent, id, service, kind, name,
# start and end (microseconds since midnight UTC), and the x-request-id tag.
cat >parse.awk <<'EOF'
function emit() { if (id != "") printf "%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\t%s\n", tid, (pid == "" ? "-" : pid), id, svc, kd, nm, st, en, (rid == "" ? "-" : rid); id = "" }
function val(s) { sub(/^[^:]*: /, "", s); return s }
function us(s,   a) { sub(/^[0-9-]+ /, "", s); sub(/ .*/, "", s); split(s, a, ":"); return int((a[1] * 3600 + a[2] * 60 + a[3]) * 1000000 + 0.5) }
/ResourceSpans #/ { emit(); inres = 0 }
/^Resource attributes:/ { inres = 1; next }
inres && /-> service.name:/ { svc = $0; sub(/.*Str\(/, "", svc); sub(/\)$/, "", svc) }
/^ScopeSpans #/ { inres = 0 }
/^Span #/ { emit(); tid = pid = nm = kd = st = en = rid = ""; id = "-"; next }
/^    Trace ID/ { tid = val($0) }
/^    Parent ID/ { pid = val($0) }
/^    ID  / { id = val($0) }
/^    Name/ { nm = val($0) }
/^    Kind/ { kd = val($0) }
/^    Start time/ { st = us(val($0)) }
/^    End time/ { en = us(val($0)) }
/-> guid:x-request-id:/ { rid = $0; sub(/.*Str\(/, "", rid); sub(/\)$/, "", rid) }
END { emit() }
EOF
# table.awk: the lines of one trace, as a tree in start order: the offset from
# the first span, the duration, and the self time (the duration minus the
# durations of the span's children), in milliseconds.
cat >table.awk <<'EOF'
BEGIN { FS = "\t" }
{ n++; o[n] = $3; par[$3] = $2; svc[$3] = $4; kd[$3] = $5; nm[$3] = $6; st[$3] = $7; en[$3] = $8 }
END {
  for (i = 1; i <= n; i++) { s = o[i]; if (par[s] in st) kid[par[s]] += en[s] - st[s]; else root = s }
  for (i = 1; i <= n; i++) { s = o[i]; d = 0; p = par[s]; while (p in st) { d++; p = par[p] }; dep[s] = d }
  printf "%8s %8s %8s  %s\n", "start", "duration", "self", "span"
  for (i = 1; i <= n; i++) { s = o[i]
    printf "%8.1f %8.1f %8.1f  %*s%s %s %s\n", (st[s] - st[root]) / 1000, (en[s] - st[s]) / 1000, (en[s] - st[s] - kid[s]) / 1000, dep[s] * 2, "", svc[s], tolower(kd[s]), nm[s] }
}
EOF
# ledger.awk: one column of the ledger for one request. -v c is curl's line
# for the request: id, then the times in seconds from the start of the transfer
# (namelookup, connect, appconnect, pretransfer, starttransfer, total). The
# input is the request's trace in start order. A reused connection reports 0 for
# connect and appconnect, so each time is raised to the one before it. The rows
# up to "download" add up to curl's total. Output: label, tab, milliseconds.
cat >ledger.awk <<'EOF'
BEGIN { FS = "\t"; split(c, k, " ") }
function row(l, v) { printf "%s\t%.1f\n", l, v }
{ n++; o[n] = $3; par[$3] = $2; svc[$3] = $4; kd[$3] = $5; nm[$3] = $6; st[$3] = $7; en[$3] = $8 }
END {
  for (i = 1; i <= n; i++) { s = o[i]; if (par[s] in st) kid[par[s]] += en[s] - st[s]; else root = s }
  a = k[2]; b = (k[3] > a ? k[3] : a); t = (k[4] > b ? k[4] : b)
  wait = (k[6] - k[5]) * 1000; first = (en[root] - st[root]) / 1000
  row("dns lookup", a * 1000); row("tcp connect", (b - a) * 1000); row("tls handshake", (t - b) * 1000)
  row("request sent", (k[5] - t) * 1000); row("wait for the first byte", wait)
  row("  outside every span", wait - first)
  for (i = 1; i <= n; i++) { s = o[i]; self = (en[s] - st[s] - kid[s]) / 1000
    if (kd[s] == "Server") row("  " svc[s] ", own time", self)
    else { split(nm[s], w, " "); row("  " svc[s] " to " w[2] ", connect and transfer", self) } }
  row("download of the body", (k[7] - k[6]) * 1000); row("total (curl time_total)", k[7] * 1000)
}
EOF

# ---------------------------------------------------------------- helpers
# curl_lines FILE: the labelled -w output of curl (seven lines per request)
# as one line per request: id, then the six times in seconds.
curl_lines() { awk '{ v[(NR - 1) % 7 + 1] = $NF } NR % 7 == 0 { print v[1], v[2], v[3], v[4], v[5], v[6], v[7] }' "$1"; }
# col_log: what the Collector's debug exporter printed so far.
col_log() { kubectl -n "$NS" logs deploy/collector --tail=-1; }
# trace_of REQID: the trace ID of the spans that carry this x-request-id.
trace_of() { col_log | awk -f parse.awk | awk -F'\t' -v r="$1" '$9 == r { print $1; exit }'; }
# trace_tsv REQID: every span of that request's trace, in start order.
trace_tsv() { local t; t=$(trace_of "$1"); col_log | awk -f parse.awk | awk -F'\t' -v t="$t" '$1 == t' | sort -t "$(printf '\t')" -k7,7n; }
# wait_trace REQID: wait (up to 60 seconds) until all five spans have arrived.
wait_trace() { local i=0; while [ "$i" -lt 60 ]; do [ "$(trace_tsv "$1" | wc -l)" -ge 5 ] && return 0; sleep 1; i=$((i + 1)); done; return 1; }
# spans REQID: the span tree of a request.
spans() { trace_tsv "$1" | awk -f table.awk; }
# ledger FILE NAME...: one column per request of FILE (curl_lines output).
ledger() {
  local f=$1 i=0 line rid; shift; rm -f led-*.tsv
  while read -r line; do i=$((i + 1)); rid=${line%% *}; trace_tsv "$rid" | awk -v c="$line" -f ledger.awk >"led-$i.tsv"; done <"$f"
  printf '%-44s' "milliseconds"; for n in "$@"; do printf ' %16s' "$n"; done; echo
  paste led-*.tsv | awk -F'\t' '{ printf "%-44s", $1; for (j = 2; j <= NF; j += 2) printf " %16s", $j; printf "\n" }'
}
# led N LABEL: a number of the ledger column N.
led() { awk -F'\t' -v l="$2" '$1 == l { print $2 }' "led-$1.tsv"; }
# hops_ok REQID: the own time of each Server span is between 90 percent of the
# delay injected there and that delay plus 40 ms (30, 60 and 120 ms).
hops_ok() { trace_tsv "$1" | awk -F'\t' 'BEGIN { d["storefront"] = 30; d["orders"] = 60; d["payments"] = 120 }
  { n++; o[n] = $3; par[$3] = $2; svc[$3] = $4; kd[$3] = $5; st[$3] = $7; en[$3] = $8 }
  END { for (i = 1; i <= n; i++) { s = o[i]; if (par[s] in st) kid[par[s]] += en[s] - st[s] }
        for (i = 1; i <= n; i++) { s = o[i]; if (kd[s] != "Server") continue; m = (en[s] - st[s] - kid[s]) / 1000; seen++
          if (m < 0.9 * d[svc[s]] || m > d[svc[s]] + 40) bad++ }
        exit (seen == 3 && !bad) ? 0 : 1 }'; }
# trace_ok REQID: five spans, from three services, in one trace.
trace_ok() { [ "$(trace_tsv "$1" | wc -l)" -eq 5 ] && [ "$(trace_tsv "$1" | cut -f4 | sort -u | wc -l)" -eq 3 ]; }
# Checks that read the ledger columns written by ledger().
inside_ok() { [ -n "$(led 1 "  outside every span")" ] && awk -v v="$(led 1 "  outside every span")" 'BEGIN { exit !(v > 0) }'; }
reuse_ok() { [ -n "$(led 3 "dns lookup")" ] && awk -v a="$(led 3 "dns lookup")" -v b="$(led 3 "tcp connect")" -v c="$(led 3 "tls handshake")" 'BEGIN { exit !(a + b + c < 1) }'; }
tls_ok() { [ -n "$(led 2 "tls handshake")" ] && awk -v c="$(led 2 "tls handshake")" 'BEGIN { exit !(c > 0) }'; }
all_ok() { local r; for r in "$REQ1" "$REQ2" "$REQ3"; do trace_ok "$r" && hops_ok "$r" || return 1; done; }

echo '## step 10a: the tools, each at a pinned release and checked against a published SHA-256, and a kind cluster of one node'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; fi
cp "$PSA" policies/pod-security-admission.yaml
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
              # Lab cluster only: the cluster is disposable, so skip the fsync.
              - name: unsafe-no-fsync
                value: "true"
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind version; kubectl version --client | head -1; openssl version
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo
each <<'CMD'
kubectl get nodes
CMD

# ---------------------------------------------------------------- manifests
# The certificate of the front door: one self-signed ECDSA P-256 certificate,
# valid for one day, for the names a client in the namespace may use. The key
# stays in this directory and in one Secret; both go with the cluster.
cat >san.cnf <<EOF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = storefront
[v3]
subjectAltName = DNS:storefront,DNS:storefront.$NS,DNS:storefront.$NS.svc,DNS:storefront$SUF
basicConstraints = critical,CA:FALSE
EOF
openssl ecparam -name prime256v1 -genkey -noout -out tls.key 2>/dev/null
openssl req -x509 -new -key tls.key -config san.cnf -days 1 -out tls.crt 2>/dev/null
[ -s tls.crt ] && [ -s tls.key ] || { echo "could not make the certificate" >&2; exit 2; }

# The format of curl -w: one label and one value per line, times in seconds.
# curl reads a format file with its line ends removed, so each line ends in \n.
cat >timing.fmt <<'EOF'
request     %header{x-request-id}\n
namelookup  %{time_namelookup}\n
connect     %{time_connect}\n
appconnect  %{time_appconnect}\n
pretransfer %{time_pretransfer}\n
firstbyte   %{time_starttransfer}\n
total       %{time_total}\n
EOF

# envoy_conf NAME PORT TLS DELAY UPSTREAM: the static config of one proxy. It
# listens on PORT (with TLS for 1), waits DELAY seconds with the fault filter,
# then forwards to the cluster UPSTREAM, or answers 200 itself when UPSTREAM is
# "-". The tracer sends spans to the Collector; spawn_upstream_span adds a
# client span for each upstream request.
envoy_conf() {
  local name=$1 port=$2 tls=$3 delay=$4 up=$5
  {
cat <<EOF
static_resources:
  listeners:
    - name: $name
      address: {socket_address: {address: 0.0.0.0, port_value: $port}}
      filter_chains:
        -
EOF
if [ "$tls" = 1 ]; then cat <<EOF
          transport_socket:
            name: envoy.transport_sockets.tls
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
              common_tls_context:
                tls_certificates:
                  - certificate_chain: {filename: /certs/tls.crt}
                    private_key: {filename: /certs/tls.key}
EOF
fi
cat <<EOF
          filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: $name
                always_set_request_id_in_response: true
                tracing:
                  spawn_upstream_span: true
                  provider:
                    name: envoy.tracers.opentelemetry
                    typed_config:
                      "@type": type.googleapis.com/envoy.config.trace.v3.OpenTelemetryConfig
                      grpc_service: {envoy_grpc: {cluster_name: otel}, timeout: 1s}
                      service_name: $name
                http_filters:
                  - name: envoy.filters.http.fault
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.fault.v3.HTTPFault
                      delay: {fixed_delay: ${delay}s, percentage: {numerator: 100, denominator: HUNDRED}}
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
                route_config:
                  virtual_hosts:
                    - name: all
                      domains: ["*"]
                      routes:
EOF
if [ "$up" = - ]; then cat <<EOF
                        - match: {prefix: "/"}
                          direct_response: {status: 200, body: {inline_string: "ok\n"}}
EOF
else cat <<EOF
                        - match: {prefix: "/"}
                          route: {cluster: $up, timeout: 5s}
EOF
fi
cat <<EOF
  clusters:
    - name: otel
      type: STRICT_DNS
      connect_timeout: 2s
      typed_extension_protocol_options:
        envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
          "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
          explicit_http_config: {http2_protocol_options: {}}
      load_assignment:
        cluster_name: otel
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: collector$SUF, port_value: 4317}}}
EOF
if [ "$up" != - ]; then cat <<EOF
    - name: $up
      type: STRICT_DNS
      connect_timeout: 2s
      load_assignment:
        cluster_name: $up
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: $up$SUF, port_value: 8080}}}
EOF
fi
  } >"envoy-$name.yaml"
}
envoy_conf storefront 8443 1 0.030 orders
envoy_conf orders 8080 0 0.060 payments
envoy_conf payments 8080 0 0.120 -

cat >collector.yaml <<'EOF'
receivers:
  otlp:
    protocols:
      grpc: {endpoint: "0.0.0.0:4317"}
processors:
  memory_limiter: {check_interval: 1s, limit_mib: 150, spike_limit_mib: 30}
  batch: {timeout: 200ms}
exporters:
  # Stands in for the OTLP exporter to Tempo of step 2: it prints each span.
  debug: {verbosity: detailed}
service:
  telemetry:
    metrics: {level: none}
  pipelines:
    traces: {receivers: [otlp], processors: [memory_limiter, batch], exporters: [debug]}
EOF

# One Deployment and one Service per proxy, each with the baseline of section 1
# of the authoring spec. The proxy image declares UID 65532.
proxy_manifest() {
  local name=$1 port=$2 svcport=$3 extra_vol=$4 extra_mount=$5
  cat <<EOF
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $name, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: $name, namespace: $NS}
spec:
  selector: {app.kubernetes.io/name: $name}
  ports: [{name: http, port: $svcport, targetPort: $port}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: $name}}
  template:
    metadata: {labels: {app.kubernetes.io/name: $name}}
    spec:
      serviceAccountName: $name
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: envoy
          image: $ENVOY_IMG
          args: ["-c", "/conf/envoy.yaml", "--disable-hot-restart", "--log-level", "warn"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 25m, memory: 64Mi}, limits: {memory: 160Mi}}
          readinessProbe: {tcpSocket: {port: $port}}
          volumeMounts: [{name: conf, mountPath: /conf, readOnly: true}, {name: tmp, mountPath: /tmp}$extra_mount]
      volumes: [{name: conf, configMap: {name: envoy-$name}}, {name: tmp, emptyDir: {sizeLimit: 16Mi}}$extra_vol]
EOF
}
{
cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: collector, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: client, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: collector, namespace: $NS}
spec:
  selector: {app.kubernetes.io/name: collector}
  ports: [{name: otlp-grpc, port: 4317}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: collector, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: collector}}
  template:
    metadata: {labels: {app.kubernetes.io/name: collector}}
    spec:
      serviceAccountName: collector
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: collector
          image: $OTELCOL_IMG
          args: ["--config=/conf/collector.yaml"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 96Mi}, limits: {memory: 192Mi}}
          readinessProbe: {tcpSocket: {port: 4317}}
          volumeMounts: [{name: conf, mountPath: /conf, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: conf, configMap: {name: collector-config}}, {name: tmp, emptyDir: {sizeLimit: 16Mi}}]
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: $NS
  labels: {app.kubernetes.io/name: client}
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: $CURL_IMG
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: files, mountPath: /files, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes: [{name: files, configMap: {name: client-files}}, {name: tmp, emptyDir: {sizeLimit: 16Mi}}]
EOF
proxy_manifest storefront 8443 443 ', {name: certs, secret: {secretName: storefront-tls, defaultMode: 0440}}' ', {name: certs, mountPath: /certs, readOnly: true}'
proxy_manifest orders 8080 8080 '' ''
proxy_manifest payments 8080 8080 '' ''
} >workloads.yaml

# Default deny, then the paths the lab uses: DNS; the client to the front door;
# each proxy to the next hop and to the Collector.
cat >policies.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-all, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: client-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: storefront}}}]
      ports: [{port: 8443}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: storefront, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: storefront}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: client}}}]
      ports: [{port: 8443}]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: orders}}}]
      ports: [{port: 8080}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: collector}}}]
      ports: [{port: 4317}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: orders, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: orders}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: storefront}}}]
      ports: [{port: 8080}]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: payments}}}]
      ports: [{port: 8080}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: collector}}}]
      ports: [{port: 4317}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: payments, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: payments}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: orders}}}]
      ports: [{port: 8080}]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: collector}}}]
      ports: [{port: 4317}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: collector, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: collector}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchExpressions: [{key: app.kubernetes.io/name, operator: In, values: [storefront, orders, payments]}]}
      ports: [{port: 4317}]
EOF

echo '## step 10b: a restricted namespace, default-deny policies, a Collector, three proxies and a client'
each <<'CMD'
grep -H -o 'fixed_delay: [0-9.]*s' envoy-storefront.yaml envoy-orders.yaml envoy-payments.yaml
kubectl apply -f workloads.yaml
kubectl -n "$NS" create secret generic storefront-tls --from-file=tls.crt --from-file=tls.key
kubectl -n "$NS" create configmap collector-config --from-file=collector.yaml
kubectl -n "$NS" create configmap envoy-storefront --from-file=envoy.yaml=envoy-storefront.yaml
kubectl -n "$NS" create configmap envoy-orders --from-file=envoy.yaml=envoy-orders.yaml
kubectl -n "$NS" create configmap envoy-payments --from-file=envoy.yaml=envoy-payments.yaml
kubectl -n "$NS" create configmap client-files --from-file=tls.crt --from-file=timing.fmt
kubectl apply -f policies.yaml
kubectl -n "$NS" rollout status deploy/collector deploy/storefront deploy/orders deploy/payments --timeout=240s
kubectl -n "$NS" wait --for=condition=Ready pod/client --timeout=120s
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount
CMD
echo '# Deliberate: the policies let the client reach the front door only. The second hop is not open to it (curl fails: exit 28 after its 4-second limit if the packets are dropped, exit 7 if the connection is refused at once).'
each <<'CMD'
kubectl -n "$NS" exec client -- curl -sS -m 4 -o /dev/null "http://orders:8080/"; echo "curl exit code: $?"
CMD
sleep 5

echo '## step 10c: one request, timed by curl'
run <<'CMD'
cat timing.fmt
CMD
each <<'CMD'
kubectl -n "$NS" exec client -- curl -s -o /dev/null --cacert /files/tls.crt -w @/files/timing.fmt https://storefront/ | tee curl-1.txt
CMD
curl_lines curl-1.txt >req-1.txt
REQ1=$(cut -d' ' -f1 req-1.txt)
t1=$SECONDS
wait_trace "$REQ1"
echo "# the five spans had reached the Collector $((SECONDS - t1)) seconds after the response (the tracer sends spans in batches; polled once a second)"
echo

echo '## step 10d: the same request, as spans'
echo '# The response carries x-request-id. Every proxy puts it on its server span as the tag guid:x-request-id, so it finds the trace.'
echo "# x-request-id of the response: $REQ1"
echo "# trace ID of the spans that carry it: $(trace_of "$REQ1")"
echo "# spans in that trace: $(trace_tsv "$REQ1" | wc -l), from $(trace_tsv "$REQ1" | cut -f4 | sort -u | wc -l) services"
each <<'CMD'
spans "$REQ1"
CMD
check "the request's trace has five spans from three services" trace_ok "$REQ1"
check "each hop's own time is between 90 percent of its injected delay and the delay plus 40 ms" hops_ok "$REQ1"

echo '## step 10e: both views, one ledger'
echo '# The rows under "wait for the first byte" add up to it. Nothing before it is in any span: the proxies started their spans when the request arrived.'
each <<'CMD'
ledger req-1.txt "first request"
CMD
check "the spans fit inside curl's wait for the first byte" inside_ok

echo '## step 10f: two more requests in one curl run: a new connection with warm hops, then the same connection reused'
each <<'CMD'
kubectl -n "$NS" exec client -- curl -s -o /dev/null -o /dev/null --cacert /files/tls.crt -w @/files/timing.fmt https://storefront/ https://storefront/ | tee curl-2.txt
CMD
curl_lines curl-2.txt >req-2.txt
REQ2=$(sed -n 1p req-2.txt | cut -d' ' -f1); REQ3=$(sed -n 2p req-2.txt | cut -d' ' -f1)
wait_trace "$REQ2"; wait_trace "$REQ3"
cat req-1.txt req-2.txt >req-all.txt
each <<'CMD'
ledger req-all.txt "first request" "new connection" "reused"
CMD
check "all three requests have five spans from three services and hop times near the injected delays" all_ok
check "the reused connection spent under 1 ms on DNS, TCP and TLS together" reuse_ok
check "the new connection paid for a TLS handshake" tls_ok

echo '## step 10g: the footprint, then cleanup'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter "name=$CLUSTER" --format '{{.Names}}')
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory
CMD
if [ "$FAILS" = 0 ]; then echo "all checks passed"; else echo "$FAILS check(s) FAILED"; fi
echo
run <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0
exit $((FAILS > 0))
