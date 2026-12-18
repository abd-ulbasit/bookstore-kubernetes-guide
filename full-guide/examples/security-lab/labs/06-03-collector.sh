#!/usr/bin/env bash
# Lab 06.03, collector steps: the OpenTelemetry Collector in two tiers, so tail
# sampling sees whole traces. Tier A (kind, a cluster this script creates).
#
# Run this ONLY on a machine where creating and deleting a kind cluster named
# p06-03-collector is fine. It refuses any kubectl context that is not kind-*.
# Its output is appended to the chapter's transcript as steps 9a to 9h. Nothing
# here reaches a cloud account.
#
# What it shows:
#   9a  kind and kubectl at pinned releases, checked against published SHA-256;
#       a two-node kind cluster (the restricted default of the guide's kind
#       config), with etcd fsync off because the cluster is disposable
#   9b  a namespace labelled restricted, default-deny NetworkPolicies, an agent
#       DaemonSet (one per node), a gateway Deployment (two replicas) and two
#       sender Pods, all with the section 1 baseline
#   9c  deliberate: the agents route by service name, so one trace reaches two
#       gateway replicas, and tail sampling keeps half a trace
#   9d  the agents route by trace ID (the loadbalancing exporter): the same
#       traces arrive whole on one replica, and only the error traces are kept
#   9e  spanmetrics and servicegraph connectors on the gateways: RED metrics
#       and a service graph from every span, before sampling
#   9f  the Collector's own metrics: accepted, sent, queue, tail-sampling
#       decisions
#   9g  deliberate: the gateway is gone; the agents keep reporting spans as
#       sent and retry against the old Pod addresses, then drop them when the
#       endpoint list changes; what the gateways accepted is the check
#   9h  the footprint, then cleanup
#
# The spans are OTLP/HTTP JSON posted by curl from two sender Pods, one per
# node, each to the agent on its own node (a Service with internalTrafficPolicy
# Local). A debug exporter stands in for the OTLP exporter to Tempo of step 2.
# The tiers talk plain OTLP inside the namespace, which the NetworkPolicies
# fence; the chapter's steps 1 to 5 show the TLS version.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable,
# so the fsync is skipped. Never set it on a cluster whose data you need. The
# Pod Security default is the one of examples/security-lab/kind/. Needs
# docker, curl and sha256sum (or shasum). kind and kubectl are downloaded at
# a pinned release and checked against the SHA-256 published beside it.
# Third-party images are pinned by digest. The steps that induce a failure are
# labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p06-03-collector
NS=p06-03-collector
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
OTELCOL_IMG=ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0 # 0.167.0
CURL_IMG=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # 8.10.1
export NS OTELCOL_IMG CURL_IMG

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl awk; do command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t" >&2; exit 2; }; done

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
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5"); pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# ---------------------------------------------------------------- helpers
# sumby METRIC KEYS: from Prometheus text on stdin, sum METRIC over the series,
# grouped by the comma-separated label KEYS (or "none"). Pod IPs inside a label
# value print as <ip>.
sumby() { awk -v m="$1" -v keys="$2" '
  index($0, m "{") == 1 || index($0, m " ") == 1 {
    lab = ""
    if (keys != "none") { n = split(keys, k, ","); for (j = 1; j <= n; j++) {
      v = "-"; if (match($0, k[j] "=\"[^\"]*\"")) v = substr($0, RSTART + length(k[j]) + 2, RLENGTH - length(k[j]) - 3)
      gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?/, "<ip>", v); lab = lab v " " } }
    s[lab] += $NF; seen = 1 }
  END { if (!seen) print (keys == "none" ? "0" : "(no series)"); for (l in s) printf "%s%d\n", l, s[l] }' | sort; }
# scrape APP PORT: the /metrics text of every Pod of APP, read from a sender Pod
# (the NetworkPolicies allow it).
scrape() { local ip; for ip in $(kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$1" -o jsonpath='{.items[*].status.podIP}'); do kubectl -n "$NS" exec sender-a -- curl -s --max-time 5 "http://$ip:$2/metrics"; done; }
# send TAG N: N traces of two spans each. The client span leaves sender-a and
# the server span sender-b, each to the agent on its own node. Even-numbered
# traces carry an error on the server span.
send() { kubectl -n "$NS" exec sender-a -- sh /scripts/send.sh client "$1" "$2"; kubectl -n "$NS" exec sender-b -- sh /scripts/send.sh server "$1" "$2"; }
# kept TAG: what the gateways' debug exporters printed for traces of this TAG,
# grouped by how many spans of one trace were kept and on how many gateway Pods.
kept() { kubectl -n "$NS" logs -l app.kubernetes.io/name=gateway -c collector --prefix --tail=-1 | grep 'Trace ID' | grep -F "$1" |
  awk '{ id = $NF; n[id]++; if (!((id, $1) in seen)) { seen[id, $1] = 1; p[id]++ } }
       END { if (!NR) print "no trace kept"; for (id in n) c[n[id] " span(s) kept, on " p[id] " gateway Pod(s)"]++; for (k in c) print c[k] " trace(s) with " k }' | sort; }
# gw_ip: the address of one gateway Pod.
gw_ip() { kubectl -n "$NS" get pods -l app.kubernetes.io/name=gateway -o jsonpath='{.items[0].status.podIP}'; }
# agents_accepted: spans each agent accepted since it started, and its node.
agents_accepted() {
  local p
  for p in $(kubectl -n "$NS" get pods -l app.kubernetes.io/name=agent -o jsonpath='{.items[*].metadata.name}'); do
    echo "$p on $(kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.nodeName}'): $(kubectl -n "$NS" exec sender-a -- curl -s --max-time 5 "http://$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.podIP}'):8888/metrics" | sumby otelcol_receiver_accepted_spans none) spans accepted since it started"
  done
}
# agent_log: the log of both agents.
agent_log() { kubectl -n "$NS" logs -l app.kubernetes.io/name=agent -c collector --tail=-1; }
export -f sumby scrape send kept agents_accepted gw_ip agent_log 2>/dev/null

echo '## step 9a: the tools, each at a pinned release and checked against a published SHA-256, and a kind cluster of two nodes'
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
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind version; kubectl version --client | head -1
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
# The sender script: OTLP/HTTP JSON, with trace and span IDs as hex strings.
# Seven edges, eight services. Client spans are OK; the server span of every even
# trace is an ERROR (status code 2).
cat >send.sh <<'EOF'
role=$1 tag=$2 n=$3
i=1
while [ "$i" -le "$n" ]; do
  case $((i % 7)) in 0) c=web s=catalog ;; 1) c=catalog s=inventory ;; 2) c=web s=orders ;; 3) c=orders s=payments ;; 4) c=orders s=shipping ;; 5) c=web s=search ;; 6) c=catalog s=reviews ;; esac
  tid=$(printf '%s%016x' "$tag" "$i"); cid=$(printf '%016x' $((i + 4096))); sid=$(printf '%016x' $((i + 8192)))
  t=$(date +%s)000000000
  if [ "$role" = client ]; then svc=$c; kind=3; id=$cid; parent=""; code=1
  else svc=$s; kind=2; id=$sid; parent=$cid; code=1; [ $((i % 2)) -eq 0 ] && code=2; fi
  printf '{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"%s"}}]},"scopeSpans":[{"scope":{"name":"lab"},"spans":[{"traceId":"%s","spanId":"%s","parentSpanId":"%s","name":"op-%s","kind":%s,"startTimeUnixNano":"%s","endTimeUnixNano":"%s","status":{"code":%s}}]}]}]}' \
    "$svc" "$tid" "$id" "$parent" "$i" "$kind" "$t" "$((t + 20000000))" "$code" |
    curl -s -o /dev/null -w '%{http_code}\n' --max-time 5 -X POST -H 'Content-Type: application/json' --data-binary @- http://agent:4318/v1/traces
  i=$((i + 1))
done | sort | uniq -c | sed "s/^ *\([0-9]*\) \(.*\)/$role: \1 posts returned HTTP \2/"
EOF

# The agent config. __ROUTE__ is the routing key.
cat >agent.tpl <<'EOF'
extensions:
  health_check: {endpoint: "0.0.0.0:13133"}
receivers:
  otlp:
    protocols:
      http: {endpoint: "0.0.0.0:4318"}
processors:
  memory_limiter: {check_interval: 1s, limit_mib: 150, spike_limit_mib: 30}
  batch: {timeout: 200ms}
exporters:
  loadbalancing:
    routing_key: __ROUTE__
    protocol:
      otlp:
        tls: {insecure: true}
        timeout: 5s
    resolver:
      dns: {hostname: gateway-headless.p06-03-collector.svc.cluster.local, port: "4317", interval: 5s}
service:
  extensions: [health_check]
  telemetry:
    metrics:
      level: normal
      readers:
        - pull: {exporter: {prometheus: {host: "0.0.0.0", port: 8888}}}
  pipelines:
    traces: {receivers: [otlp], processors: [memory_limiter, batch], exporters: [loadbalancing]}
EOF

# The gateway config. Spanmetrics and servicegraph read every span, so their
# pipeline has no sampler; tail sampling keeps a trace that has an ERROR span.
cat >gateway.yaml <<'EOF'
extensions:
  health_check: {endpoint: "0.0.0.0:13133"}
receivers:
  otlp:
    protocols:
      grpc: {endpoint: "0.0.0.0:4317"}
connectors:
  spanmetrics: {metrics_flush_interval: 5s}
  service_graph: {store: {ttl: 2s}, metrics_flush_interval: 5s}
processors:
  memory_limiter: {check_interval: 1s, limit_mib: 200, spike_limit_mib: 40}
  tail_sampling:
    decision_wait: 3s
    num_traces: 5000
    policies:
      - {name: errors, type: status_code, status_code: {status_codes: [ERROR]}}
  batch: {timeout: 200ms}
exporters:
  debug: {verbosity: detailed, sampling_initial: 1000, sampling_thereafter: 1}
  prometheus: {endpoint: "0.0.0.0:8889"}
service:
  extensions: [health_check]
  telemetry:
    metrics:
      level: normal
      readers:
        - pull: {exporter: {prometheus: {host: "0.0.0.0", port: 8888}}}
  pipelines:
    traces/derive: {receivers: [otlp], processors: [memory_limiter], exporters: [spanmetrics, service_graph]}
    traces/sample: {receivers: [otlp], processors: [memory_limiter, tail_sampling, batch], exporters: [debug]}
    metrics: {receivers: [spanmetrics, service_graph], exporters: [prometheus]}
EOF

cat >workloads.yaml <<EOF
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
metadata: {name: agent, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: gateway, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: sender, namespace: $NS}
automountServiceAccountToken: false
---
# Node-local entry point: a sender reaches only the agent on its own node.
apiVersion: v1
kind: Service
metadata: {name: agent, namespace: $NS}
spec:
  selector: {app.kubernetes.io/name: agent}
  internalTrafficPolicy: Local
  ports: [{name: otlp-http, port: 4318}]
---
# Headless: the agents' DNS resolver reads the gateway Pod addresses from it.
apiVersion: v1
kind: Service
metadata: {name: gateway-headless, namespace: $NS}
spec:
  clusterIP: None
  selector: {app.kubernetes.io/name: gateway}
  ports: [{name: otlp-grpc, port: 4317}]
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: $NS}
spec:
  selector: {matchLabels: {app.kubernetes.io/name: agent}}
  template:
    metadata: {labels: {app.kubernetes.io/name: agent}}
    spec:
      serviceAccountName: agent
      automountServiceAccountToken: false
      # One agent per node, the control-plane node of this kind cluster included.
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: collector
          image: $OTELCOL_IMG
          args: ["--config=/conf/config.yaml"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 96Mi}, limits: {memory: 192Mi}}
          readinessProbe: {httpGet: {path: /, port: 13133}}
          volumeMounts: [{name: conf, mountPath: /conf, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: conf, configMap: {name: agent-config}}, {name: tmp, emptyDir: {sizeLimit: 64Mi}}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: gateway, namespace: $NS}
spec:
  replicas: 2
  selector: {matchLabels: {app.kubernetes.io/name: gateway}}
  template:
    metadata: {labels: {app.kubernetes.io/name: gateway}}
    spec:
      serviceAccountName: gateway
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: collector
          image: $OTELCOL_IMG
          args: ["--config=/conf/gateway.yaml"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 256Mi}}
          readinessProbe: {httpGet: {path: /, port: 13133}}
          volumeMounts: [{name: conf, mountPath: /conf, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: conf, configMap: {name: gateway-config}}, {name: tmp, emptyDir: {sizeLimit: 64Mi}}]
EOF
for n in a b; do
  node=$CLUSTER-control-plane; [ "$n" = b ] && node=$CLUSTER-worker
  cat >>workloads.yaml <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: sender-$n
  namespace: $NS
  labels: {app.kubernetes.io/name: sender}
spec:
  serviceAccountName: sender
  automountServiceAccountToken: false
  nodeName: $node
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: $CURL_IMG
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}, {name: tmp, mountPath: /tmp}]
  volumes: [{name: scripts, configMap: {name: sender-script}}, {name: tmp, emptyDir: {sizeLimit: 64Mi}}]
EOF
done

# Default deny, then the paths the lab uses: DNS; senders to their agent and to
# the metrics ports; agents to gateways.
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
metadata: {name: sender-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: sender}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: agent}}}]
      ports: [{port: 4318}, {port: 8888}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: gateway}}}]
      ports: [{port: 8888}, {port: 8889}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: agent-in-out, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: agent}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: sender}}}]
      ports: [{port: 4318}, {port: 8888}]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: gateway}}}]
      ports: [{port: 4317}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: gateway-in, namespace: $NS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: gateway}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: agent}}}]
      ports: [{port: 4317}]
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: sender}}}]
      ports: [{port: 8888}, {port: 8889}]
EOF

# configure ROUTE: apply the agent config and roll the agents.
configure() {
  sed "s/__ROUTE__/$1/" agent.tpl >agent.yaml
  kubectl -n "$NS" create configmap agent-config --from-file=config.yaml=agent.yaml --dry-run=client -o yaml | kubectl replace -f - >/dev/null
  kubectl -n "$NS" rollout restart ds/agent >/dev/null
  kubectl -n "$NS" rollout status ds/agent --timeout=180s
}

echo '## step 9b: a restricted namespace, default-deny policies, two agents, two gateway replicas, two senders'
sed "s/__ROUTE__/service/" agent.tpl >agent.yaml
each <<'CMD'
kubectl apply -f workloads.yaml
kubectl -n "$NS" create configmap gateway-config --from-file=gateway.yaml
kubectl -n "$NS" create configmap agent-config --from-file=config.yaml=agent.yaml
kubectl -n "$NS" create configmap sender-script --from-file=send.sh
kubectl apply -f policies.yaml
kubectl -n "$NS" rollout status ds/agent --timeout=240s
kubectl -n "$NS" rollout status deploy/gateway --timeout=240s
kubectl -n "$NS" wait --for=condition=Ready pod/sender-a pod/sender-b --timeout=120s
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,READY:.status.containerStatuses[0].ready
kubectl -n "$NS" get svc agent -o jsonpath='{.spec.internalTrafficPolicy}{"\n"}'
CMD
sleep 8   # the first DNS lookups of the agents
each <<'CMD'
kubectl -n "$NS" logs -l app.kubernetes.io/name=agent -c collector --tail=-1 | grep -o '"loadbalancing" alias is deprecated; use "load_balancing" instead' | sort | uniq -c
CMD
echo '# Deliberate: a sender may read the gateway'"'"'s metrics port, and the policies refuse its OTLP port (curl exits 28 after its 4-second limit).'
each <<'CMD'
kubectl -n "$NS" exec sender-a -- curl -s -m 4 -o /dev/null -w 'metrics port 8888: HTTP %{http_code}\n' "http://$(gw_ip):8888/metrics"
kubectl -n "$NS" exec sender-a -- curl -sS -m 4 -o /dev/null "http://$(gw_ip):4317/"
CMD

TAG1=00000000000000a1 TAG2=00000000000000b2 TAG3=00000000000000c3
export TAG1 TAG2 TAG3
echo '## step 9c: deliberate: the agents route by service name, so one trace reaches two gateway replicas'
echo '# 14 traces, 7 of them with an error on the server span. Tail sampling keeps a trace that has an error.'
each <<'CMD'
kubectl -n "$NS" get cm agent-config -o jsonpath='{.data.config\.yaml}' | grep -n 'routing_key'
send "$TAG1" 14
sleep 9
kept "$TAG1"
scrape gateway 8888 | sumby otelcol_processor_tail_sampling_count_traces_sampled decision,policy
scrape gateway 8889 | sumby traces_service_graph_request_total client,server
CMD
check "some error traces were kept as half a trace" bash -c '[ "$(kept "$TAG1" | grep -c "1 span(s) kept")" -ge 1 ]'

echo '## step 9d: the agents route by trace ID: the same traces arrive whole, on one gateway replica'
each <<'CMD'
configure traceID
kubectl -n "$NS" get cm agent-config -o jsonpath='{.data.config\.yaml}' | grep -n 'routing_key'
sleep 8
send "$TAG2" 14
sleep 9
kept "$TAG2"
agents_accepted
CMD
check "every kept trace is whole and on one gateway Pod" bash -c '[ "$(kept "$TAG2" | grep -c "^7 trace(s) with 2 span(s) kept, on 1 gateway Pod(s)")" = 1 ] && [ "$(kept "$TAG2" | wc -l)" = 1 ]'

echo '## step 9e: RED metrics and a service graph from every span, read from the gateways'
echo '# Calls by service, span kind and status, summed over the two gateways. The connectors see every span, before sampling:'
each <<'CMD'
scrape gateway 8889 | sumby traces_span_metrics_calls_total service_name,span_kind,status_code
scrape gateway 8889 | grep '^traces_span_metrics_calls_total' | grep -o 'collector_instance_id="[^"]*"' | sort -u | wc -l
CMD
echo '# Service graph edges (client, server, count), from the traces of steps 9c and 9d together. The "unknown" rows are from 9c:'
each <<'CMD'
scrape gateway 8889 | sumby traces_service_graph_request_total client,server
scrape gateway 8889 | sumby traces_service_graph_request_failed_total client,server
scrape gateway 8889 | sumby traces_service_graph_unpaired_spans_total client,server
CMD
check "all seven edges of the service graph exist" bash -c '[ "$(scrape gateway 8889 | sumby traces_service_graph_request_total client,server | grep -vc unknown)" = 7 ]'

echo '## step 9f: the Collector monitors itself: accepted, sent, queued, refused'
each <<'CMD'
scrape agent 8888 | sumby otelcol_receiver_accepted_spans none
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
scrape agent 8888 | sumby otelcol_exporter_queue_size exporter
scrape agent 8888 | sumby otelcol_exporter_queue_capacity exporter
scrape agent 8888 | grep '^otelcol_exporter_queue_capacity' | awk '{print $NF}'
scrape agent 8888 | sumby otelcol_exporter_send_failed_spans exporter
scrape gateway 8888 | sumby otelcol_receiver_accepted_spans none
scrape gateway 8888 | sumby otelcol_receiver_refused_spans none
scrape gateway 8888 | sumby otelcol_processor_tail_sampling_count_traces_sampled decision,policy
CMD

echo '## step 9g: deliberate: the gateway is gone, and the agents still report spans as sent'
each <<'CMD'
kubectl -n "$NS" scale deploy/gateway --replicas=0
kubectl -n "$NS" wait --for=delete pod -l app.kubernetes.io/name=gateway --timeout=90s
sleep 8
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
send "$TAG3" 14
sleep 6
scrape agent 8888 | sumby otelcol_receiver_accepted_spans none
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
scrape agent 8888 | sumby otelcol_exporter_send_failed_spans exporter
scrape agent 8888 | sumby otelcol_exporter_queue_size exporter
scrape agent 8888 | sumby otelcol_loadbalancer_num_resolutions resolver,success
scrape agent 8888 | sumby otelcol_loadbalancer_num_backends none
agent_log | grep -c 'Will retry the request after interval'
agent_log | grep -m1 -o 'Exporting failed. Will retry the request after interval.'
agent_log | grep -m1 'Will retry the request after interval' | grep -o '"error": ".*", "interval"' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g'
agent_log | grep -m1 'failed to resolve' | grep -o '"error": "[^"]*"' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g'
agent_log | grep -c 'Exporting failed. Dropping data'
kubectl -n "$NS" scale deploy/gateway --replicas=2
kubectl -n "$NS" rollout status deploy/gateway --timeout=240s
sleep 25
agent_log | grep 'Exporting failed. Dropping data' | grep -o '"dropped_items": [0-9]*' | awk '{n += $2} END {print n + 0, "spans dropped"}'
agent_log | grep -m1 -o 'Exporting failed. Dropping data.'
agent_log | grep -m1 'Exporting failed. Dropping data' | grep -o 'interrupted due to shutdown'
scrape gateway 8888 | sumby otelcol_receiver_accepted_spans none
kept "$TAG3"
CMD
check "the gateways accepted none of the spans sent during the outage, and the agents counted no send failure" bash -c '[ "$(scrape gateway 8888 | sumby otelcol_receiver_accepted_spans none)" = 0 ] && [ "$(scrape agent 8888 | sumby otelcol_exporter_send_failed_spans exporter)" = "(no series)" ]'

echo '## step 9h: the footprint, then cleanup'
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
