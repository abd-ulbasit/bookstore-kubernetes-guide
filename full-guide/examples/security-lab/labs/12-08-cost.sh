#!/usr/bin/env bash
# Lab 12.08, cost step: cost per million tokens, and OpenCost reading GPU
# allocations on a kind cluster that has a made-up GPU. Tier A (kind).
#
# What it shows. Part A, no cluster: a small Python script turns a GPU hourly
# price, a throughput and a utilisation into a cost per million output tokens,
# prints every input beside its source, and refuses to run when one is missing.
# Part B, on kind: the node advertises two fake nvidia.com/gpu, two teams hold
# one each, and OpenCost (chart 2.5.33) charges them for it next to a stub
# DCGM exporter that Prometheus scrapes. The stub has no Pod labels, so
# OpenCost's usage input stays empty; the lab then maps the stub's two GPUs to
# the two Pods in Prometheus, as a stand-in for the mapping a real exporter
# adds, and OpenCost's efficiency fields fill in.
#
# What it creates. Four namespaces, all labelled restricted: p12-08-prom
# (Prometheus, kube-state-metrics and the stub exporter), p12-08-opencost,
# p12-08-team-a and p12-08-team-b. Every workload carries the section 1
# baseline, every namespace has a default-deny NetworkPolicy plus explicit
# allows, and every third-party image is pinned by digest. It labels the node
# nvidia.com/gpu.present=true and adds nvidia.com/gpu to its capacity, and it
# removes both at the end. It runs only against a kind cluster (the kubectl
# context must start with kind-); the harness or you create that cluster, and
# it is deleted afterwards. If the run is interrupted, an exit trap removes
# what it added to the cluster. Nothing here reaches a cloud account.
#
# Inputs. The GPU price and the throughputs are not measured here. Each is
# printed with the page it comes from, read on 2026-12-15. The utilisation is a
# what-if the lab varies; it is not a measurement. The stub exporter's values
# are made up and are not used for any cost.
#
# Run it from the guide's full-guide/ directory or from the repository root.
# Needs kubectl, helm, curl, jq, python3, sha256sum and docker (for the footprint
# step). The harness supplies the tools and this script does not pin them; the
# OpenCost chart is pinned by version and by the SHA-256 of its archive.
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

cd "$(dirname "$0")/../../.." || exit 2
[ -f examples/bookstore/ml/gpu-health/dcgm-exporter-stub.yaml ] || { echo "run this from the guide's full-guide/ directory" >&2; exit 2; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
CLUSTER=${ctx#kind-}

PROM=p12-08-prom
OC=p12-08-opencost
TA=p12-08-team-a
TB=p12-08-team-b
# Pins, all read from the registries on 2026-12-15 with docker buildx imagetools inspect.
# quay.io/prometheus/prometheus:v3.16.0
PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
# registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0
KSM_IMAGE=registry.k8s.io/kube-state-metrics/kube-state-metrics@sha256:f087de8d12aa88c73469aaec9e72371c299bab95ee662144ba7a31ce848b0b47
# docker.io/library/python:3.12-slim, the stub exporter's image
PY_IMAGE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
# The inputs of the cost script, with their sources (see the heredoc below).
GPU_PRICE=4.79
export PROM OC TA TB PROM_IMAGE KSM_IMAGE PY_IMAGE GPU_PRICE

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

LABS_FULL=$(pwd)
export LABS_FULL
work=$(mktemp -d) && cd "$work" || exit 2
pf_pids=""
# The commands of step 13j, run quietly and once. The EXIT trap calls this, so
# an interrupted run still removes the release, the namespaces, the cluster
# roles, the node label and the made-up GPU capacity from the cluster.
cleaned=0
undo_cluster() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  helm uninstall opencost -n "$OC" >/dev/null 2>&1
  kubectl delete namespace "$OC" "$PROM" "$TA" "$TB" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1
  if [ -n "${NODE:-}" ]; then
    kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"remove","path":"/status/capacity/nvidia.com~1gpu"},{"op":"remove","path":"/status/allocatable/nvidia.com~1gpu"}]' >/dev/null 2>&1
    kubectl label node "$NODE" nvidia.com/gpu.present- >/dev/null 2>&1
  fi
  kubectl delete clusterrolebinding p12-08-prometheus p12-08-kube-state-metrics --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterrole p12-08-prometheus p12-08-kube-state-metrics --ignore-not-found >/dev/null 2>&1
}
cleanup() {
  for p in $pf_pids; do kill "$p" 2>/dev/null; done
  undo_cluster
  cd / && rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo '## step 13a: versions, and the pins that the rest of the lab uses'
run <<'CMD'
kubectl version --client | head -1
helm version --short
python3 --version; jq --version
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.nodeInfo.kubeletVersion}{"\n"}{end}'
helm repo add opencost https://opencost.github.io/opencost-helm-chart >/dev/null 2>&1; helm repo update opencost >/dev/null 2>&1
helm show chart opencost/opencost --version 2.5.33 | grep -E '^(version|appVersion):'
CMD

echo '## step 13b: cost per million tokens, with no cluster'
cat > cost_per_mtok.py <<'PY'
#!/usr/bin/env python3
"""Cost per million output tokens from a GPU price, a throughput and a utilisation."""
import argparse, sys

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--label", required=True, help="what is being priced")
p.add_argument("--usd-per-gpu-hour", type=float, required=True, help="price of one GPU for one hour")
p.add_argument("--gpus", type=int, required=True, help="GPUs the model server holds")
p.add_argument("--tokens-per-second", type=float, required=True, help="output tokens per second at full load")
p.add_argument("--utilisation", type=float, required=True, help="share of that throughput the traffic uses, above 0 and at most 1")
a = p.parse_args()
if not 0 < a.utilisation <= 1:
    sys.exit("utilisation must be above 0 and at most 1")
if a.tokens_per_second <= 0 or a.gpus < 1 or a.usd_per_gpu_hour < 0:
    sys.exit("tokens per second must be above 0, GPUs at least 1 and the price not negative")
usd_per_hour = a.usd_per_gpu_hour * a.gpus
tokens_per_hour = a.tokens_per_second * a.utilisation * 3600
print(f"{a.label}: {a.usd_per_gpu_hour} USD x {a.gpus} GPU = {usd_per_hour:.2f} USD/h; "
      f"{a.tokens_per_second:,.2f} tok/s x {a.utilisation:g} = {tokens_per_hour:,.0f} tok/h; "
      f"{usd_per_hour / tokens_per_hour * 1e6:.4f} USD per million tokens")
PY
cat <<'INPUTS'
# Inputs, each read on 2026-12-15:
# price: 4.79 USD per GPU-hour, Lambda on-demand, 2x H100 SXM 80 GB, https://lambda.com/pricing
# 8B model: Llama 3.1 8B FP8, TP 1, H100, input 1000 and output 1000 tokens,
#   14991.62 output tokens/s at maximum load, NVIDIA TensorRT-LLM performance overview
# 70B model: Llama 3.3 70B FP8, TP 2, H100, input 1000 and output 1000 tokens,
#   4181.06 output tokens/s at maximum load (two GPUs), same page
#   https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html
# utilisation: a what-if, not a measurement
INPUTS
echo
run <<'CMD'
for u in 1 0.5 0.25 0.1; do
  python3 -I cost_per_mtok.py --label "8B FP8, 1 GPU, utilisation $u" --usd-per-gpu-hour "$GPU_PRICE" --gpus 1 --tokens-per-second 14991.62 --utilisation "$u"
done
CMD
run <<'CMD'
for u in 1 0.5 0.25 0.1; do
  python3 -I cost_per_mtok.py --label "70B FP8, 2 GPU, utilisation $u" --usd-per-gpu-hour "$GPU_PRICE" --gpus 2 --tokens-per-second 4181.06 --utilisation "$u"
done
CMD
echo '## step 13b deliberate: a missing throughput is refused, not guessed'
run <<'CMD'
python3 -I cost_per_mtok.py --label "no throughput" --usd-per-gpu-hour "$GPU_PRICE" --gpus 1 --utilisation 0.5; echo "exit code: $?"
CMD

echo '## step 13c: a made-up GPU on the node'
# Refuse a node that already advertises a GPU: the patch below would overwrite
# a real device plugin's advertisement, and the cleanup would then delete it.
# NODE is set only after this check, so the EXIT trap leaves such a node alone.
[ -z "$(kubectl get nodes -o jsonpath='{.items[0].status.capacity.nvidia\.com/gpu}')" ] || { echo 'refusing: the node already advertises nvidia.com/gpu' >&2; exit 2; }
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
API_IP=$(kubectl get endpoints kubernetes -n default -o jsonpath='{.subsets[0].addresses[0].ip}')
NODE_IP=$(kubectl get node "$NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
export NODE API_IP NODE_IP
run <<'CMD'
kubectl label node "$NODE" nvidia.com/gpu.present=true
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1gpu","value":"2"}]' | head -1
kubectl get node "$NODE" -o jsonpath='capacity {.status.capacity.nvidia\.com/gpu}, allocatable {.status.allocatable.nvidia\.com/gpu}{"\n"}'
CMD

echo '## step 13d: four restricted namespaces and the two teams that hold a GPU each'
gpu_pod() { # name namespace
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $2, labels: {app.kubernetes.io/name: $1}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: server
      image: $PY_IMAGE
      command: ["python", "-B", "-c", "import time; time.sleep(86400)"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources:
        requests: {cpu: 10m, memory: 16Mi, nvidia.com/gpu: "1"}
        limits: {memory: 32Mi, nvidia.com/gpu: "1"}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
YAML
}
{ gpu_pod gpu-a $TA; gpu_pod gpu-b $TB; } > gpu-pods.yaml
run <<'CMD'
for ns in "$PROM" "$OC" "$TA" "$TB"; do
  kubectl create namespace "$ns" && kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
done
kubectl apply -f gpu-pods.yaml
kubectl wait pod/gpu-a -n "$TA" --for=condition=Ready --timeout=120s
kubectl wait pod/gpu-b -n "$TB" --for=condition=Ready --timeout=120s
CMD
gpu_pod gpu-b2 $TB > gpu-b2.yaml
echo '## step 13d deliberate: a third GPU request finds no capacity'
run <<'CMD'
kubectl apply -f gpu-b2.yaml
sleep 8
kubectl get pod gpu-b2 -n "$TB" -o jsonpath='{.status.phase}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | sed 's/^\(.\{0,200\}\).*/\1/'
CMD

echo '## step 13e: Prometheus, kube-state-metrics and the stub exporter, under default-deny'
cat > prometheus.yml <<YAML
global: {scrape_interval: 15s, evaluation_interval: 15s}
scrape_configs:
  - job_name: kube-state-metrics
    honor_labels: true
    static_configs: [{targets: ['kube-state-metrics:8080']}]
  - job_name: cadvisor
    metrics_path: /metrics/cadvisor
    scheme: https
    authorization: {credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token}
    tls_config: {insecure_skip_verify: true}   # lab only: the kubelet certificate is self-signed
    kubernetes_sd_configs: [{role: node}]
    relabel_configs:
      - {source_labels: [__meta_kubernetes_node_name], target_label: node}
  - job_name: opencost
    honor_labels: true
    static_configs: [{targets: ['opencost.$OC.svc:9003']}]
  - job_name: dcgm-exporter
    static_configs: [{targets: ['dcgm-exporter:9400']}]
YAML
cat > monitoring.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus, namespace: $PROM}
automountServiceAccountToken: true   # Prometheus lists nodes to find the kubelets
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: kube-state-metrics, namespace: $PROM}
automountServiceAccountToken: true   # it lists objects through the API
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-08-prometheus}
rules:
  - {apiGroups: [""], resources: [nodes, nodes/metrics], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-08-prometheus}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-08-prometheus}
subjects: [{kind: ServiceAccount, name: prometheus, namespace: $PROM}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-08-kube-state-metrics}
rules:
  - {apiGroups: [""], resources: [namespaces, nodes, pods, persistentvolumeclaims, persistentvolumes, resourcequotas], verbs: [list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-08-kube-state-metrics}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-08-kube-state-metrics}
subjects: [{kind: ServiceAccount, name: kube-state-metrics, namespace: $PROM}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus-server, namespace: $PROM}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  template:
    metadata:
      labels:
        app.kubernetes.io/name: prometheus
        app.kubernetes.io/component: metrics-scraper   # the stub exporter admits this label only
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: prometheus
          image: $PROM_IMAGE
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=2h", "--web.listen-address=:9090"]
          ports: [{name: web, containerPort: 9090}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
          volumeMounts: [{name: config, mountPath: /etc/prometheus}, {name: data, mountPath: /prometheus}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: config, configMap: {name: prometheus-config}}, {name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: prometheus-server, namespace: $PROM}
spec: {selector: {app.kubernetes.io/name: prometheus}, ports: [{name: web, port: 80, targetPort: web}]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: kube-state-metrics, namespace: $PROM}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}
  template:
    metadata: {labels: {app.kubernetes.io/name: kube-state-metrics}}
    spec:
      serviceAccountName: kube-state-metrics
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: kube-state-metrics
          image: $KSM_IMAGE
          args: ["--resources=namespaces,nodes,pods,persistentvolumeclaims,persistentvolumes,resourcequotas"]
          ports: [{containerPort: 8080}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 10m, memory: 48Mi}, limits: {memory: 192Mi}}
---
apiVersion: v1
kind: Service
metadata: {name: kube-state-metrics, namespace: $PROM}
spec: {selector: {app.kubernetes.io/name: kube-state-metrics}, ports: [{port: 8080}]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $PROM}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prometheus, namespace: $PROM}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $OC}}}]
      ports: [{port: 9090, protocol: TCP}]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}}]
      ports: [{port: 8080, protocol: TCP}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: dcgm-exporter-stub}}}]
      ports: [{port: 9400, protocol: TCP}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $OC}}}]
      ports: [{port: 9003, protocol: TCP}]
    - to: [{ipBlock: {cidr: $API_IP/32}}]    # the API server (node discovery) and the kubelet's cAdvisor port
      ports: [{port: 6443, protocol: TCP}, {port: 10250, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: kube-state-metrics, namespace: $PROM}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{port: 8080, protocol: TCP}]
  egress:
    - to: [{ipBlock: {cidr: $API_IP/32}}]
      ports: [{port: 6443, protocol: TCP}]
YAML
run <<'CMD'
kubectl create configmap prometheus-config -n "$PROM" --from-file=prometheus.yml --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f monitoring.yaml | sed 's/ created//' | wc -l
kubectl apply -n "$PROM" -f "$LABS_FULL/examples/bookstore/ml/gpu-health/dcgm-exporter-stub.yaml" | sed 's/ created//'
kubectl rollout status deployment/prometheus-server deployment/kube-state-metrics -n "$PROM" --timeout=420s
kubectl rollout status daemonset/dcgm-exporter-stub -n "$PROM" --timeout=240s
CMD
# Diagnostics go to stderr, which the harness keeps apart from the transcript.
diag() { { echo "--- diag $1"; kubectl get pods -n "$1" -o wide; kubectl describe pods -n "$1" | grep -E -A6 '^Events|Last State|State:' | tail -40; for p in $(kubectl get pods -n "$1" -o name); do echo "-- logs $p"; kubectl logs -n "$1" "$p" --tail=15; done; } >&2; }
diag $PROM
kubectl -n $PROM port-forward svc/prometheus-server 19091:80 >&2 &
pf_pids="$pf_pids $!"
sleep 3
# One PromQL query against Prometheus, through the port-forward; the second argument is a jq filter.
pq() { curl -sS --get http://127.0.0.1:19091/api/v1/query --data-urlencode "query=$1" | jq -r "${2:-.data.result[] | \"\\(.metric | del(.__name__)) \\(.value[1])\"}"; }
sleep 45
run <<'CMD'
pq 'count by (job) (up == 1)' '.data.result[] | "\(.metric.job) up: \(.value[1])"' | sort
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO' '.data.result[] | "gpu \(.metric.gpu) on \(.metric.hostname): \(.value[1])"'
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu"}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1]) \(.metric.resource) on node \"\(.metric.node // "none")\""' | sort
CMD

echo '## step 13f: OpenCost from the chapter'"'"'s chart and values, with the GPU price from step 13b'
cat > opencost-values.yaml <<'YAML'
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1001
  runAsGroup: 1001
  seccompProfile:
    type: RuntimeDefault
extraVolumes:
  - name: tmp
    emptyDir: {}
networkPolicies:
  enabled: false        # the chart's policy would block the API server
opencost:
  mcp:
    enabled: false      # default on; this chapter does not use it
  updateCaTrust:
    enabled: false      # default off; it would run a root container
  ui:
    enabled: false      # default on; the API on 9003 is all this chapter uses
  exporter:
    extraVolumeMounts:
      - name: tmp
        mountPath: /tmp
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
YAML
cat > opencost-lab-values.yaml <<YAML
opencost:
  prometheus:
    internal:
      serviceName: prometheus-server
      namespaceName: $PROM
      port: 80
  customPricing:
    enabled: true
    provider: custom
    costModel:
      description: p12-08 lab, GPU price from the Lambda page, CPU and RAM from the OpenCost on-prem defaults
      CPU: 0.031611
      spotCPU: 0.006655
      RAM: 0.004237
      spotRAM: 0.000892
      GPU: $GPU_PRICE
      storage: 0.00005479452
YAML
cat > opencost-netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $OC}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: opencost-api-and-prometheus, namespace: $OC}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: opencost}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $PROM}}, podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{protocol: TCP, port: 9003}]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to: [{ipBlock: {cidr: $API_IP/32}}]
      ports: [{protocol: TCP, port: 6443}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $PROM}}, podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{protocol: TCP, port: 9090}]
YAML
run <<'CMD'
helm pull opencost/opencost --version 2.5.33
echo 'b5f9599dd8952fd0421632a035a3e2d8f01ea9583140043760eaeeaabe5f610f  opencost-2.5.33.tgz' | sha256sum -c - || { echo 'checksum mismatch, nothing was installed' >&2; exit 1; }
kubectl apply -f opencost-netpol.yaml
helm install opencost ./opencost-2.5.33.tgz -n "$OC" -f opencost-values.yaml -f opencost-lab-values.yaml --wait --timeout 5m | grep -E '^(NAME|STATUS|REVISION):'
kubectl rollout status deployment/opencost -n "$OC" --timeout=300s
kubectl get deployment opencost -n "$OC" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
CMD
kubectl -n $OC port-forward svc/opencost 19003:9003 >&2 &
pf_pids="$pf_pids $!"
sleep 3

echo '## step 13g: the Pods run a few minutes, then OpenCost is asked who holds the GPUs'
# OpenCost reads Prometheus over a window, so the Pods need minutes of samples.
sleep 360
OCQ='http://127.0.0.1:19003/allocation?window=30m&aggregate=namespace&accumulate=true'
export OCQ
diag $OC
curl -sS "$OCQ" | jq -c '.data[0]["p12-08-team-a"]' >&2
run <<'CMD'
pq 'node_gpu_count' '.data.result[] | "node_gpu_count \(.value[1])"'
pq 'node_gpu_hourly_cost' '.data.result[] | "node_gpu_hourly_cost \(.value[1])"'
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu", node!=""}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1])"' | sort
curl -sS "$OCQ" | jq -r '.data[0] | to_entries[] | select(.key | startswith("p12-08-team")) | .key as $ns | .value | "\($ns): gpuCount \(.gpuCount), minutes \(.minutes), gpuHours \(.gpuHours), gpuCost \(.gpuCost), gpuCost / gpuHours \(.gpuCost / .gpuHours | . * 100 | round / 100), usage \(.gpuAllocation.gpuUsageAverage), efficiency \(.gpuEfficiency)"' | sort
CMD
run <<'CMD'
kubectl get pod gpu-a -n "$TA" -o jsonpath='gpu-a started {.status.startTime}{"\n"}'
curl -sS "$OCQ" | jq -r '.data[0]["p12-08-team-a"] | "OpenCost counts gpu-a from \(.start) to \(.end)"'
pq 'min_over_time(timestamp(node_gpu_hourly_cost)[1h:15s])' '"first node_gpu_hourly_cost sample at \(.data.result[0].value[1] | tonumber | todate)"'
CMD

echo '## step 13h: the stub gets a pod mapping, as a stand-in for dcgm-exporter'"'"'s own'
# The stub's series have no pod, namespace or container label and none is named
# DCGM_FI_PROF_GR_ENGINE_ACTIVE, the series OpenCost reads for usage. This second
# job gives the stub's utilisation ratio that name and maps GPU 0 to gpu-a and
# GPU 1 to gpu-b. The mapping is the lab's, and the values are the stub's made-up
# values: it shows where OpenCost's usage field comes from, not a real utilisation.
cat >> prometheus.yml <<YAML
  - job_name: dcgm-exporter-mapped
    static_configs: [{targets: ['dcgm-exporter:9400']}]
    metric_relabel_configs:
      - {source_labels: [__name__], regex: DCGM_FI_DEV_GPU_UTIL_RATIO, action: keep}
      - {source_labels: [__name__], regex: DCGM_FI_DEV_GPU_UTIL_RATIO, target_label: __name__, replacement: DCGM_FI_PROF_GR_ENGINE_ACTIVE}
      - {source_labels: [gpu], regex: "0", target_label: namespace, replacement: $TA}
      - {source_labels: [gpu], regex: "0", target_label: pod, replacement: gpu-a}
      - {source_labels: [gpu], regex: "1", target_label: namespace, replacement: $TB}
      - {source_labels: [gpu], regex: "1", target_label: pod, replacement: gpu-b}
      - {target_label: container, replacement: server}
YAML
run <<'CMD'
tail -12 prometheus.yml
kubectl create configmap prometheus-config -n "$PROM" --from-file=prometheus.yml --dry-run=client -o yaml | kubectl apply -f -
for i in $(seq 1 30); do kubectl exec -n "$PROM" deploy/prometheus-server -- grep -q dcgm-exporter-mapped /etc/prometheus/prometheus.yml 2>/dev/null && break; sleep 5; done
kubectl exec -n "$PROM" deploy/prometheus-server -- kill -HUP 1
CMD
sleep 150
run <<'CMD'
pq 'DCGM_FI_PROF_GR_ENGINE_ACTIVE' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) \(.metric.container): \(.value[1])"' | sort
curl -sS "$OCQ" | jq -r '.data[0] | to_entries[] | select(.key | startswith("p12-08-team")) | .key as $ns | .value | "\($ns): minutes \(.minutes), gpuHours \(.gpuHours), gpuCost \(.gpuCost), usage \(.gpuAllocation.gpuUsageAverage), request \(.gpuAllocation.gpuRequestAverage), efficiency \(.gpuEfficiency)"' | sort
CMD

diag $OC; diag $PROM
echo '## step 13i: the footprint, before the cleanup'
run <<'CMD'
pq 'sum by (namespace) (container_memory_working_set_bytes{namespace=~"p12-08-.*", container!=""}) / 1048576' '.data.result[] | "\(.metric.namespace) \(.value[1] | tonumber | floor) MiB"' | sort
docker stats --no-stream --format '{{.Name}} cpu {{.CPUPerc}} memory {{.MemUsage}}' "$(kubectl config current-context | sed 's/^kind-//')-control-plane"
cat /proc/pressure/memory
CMD

echo '## step 13j: cleanup'
run <<'CMD'
helm uninstall opencost -n "$OC" | head -1
kubectl delete namespace "$OC" "$PROM" "$TA" "$TB" --wait=true --timeout=180s
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"remove","path":"/status/capacity/nvidia.com~1gpu"},{"op":"remove","path":"/status/allocatable/nvidia.com~1gpu"}]' | head -1
kubectl label node "$NODE" nvidia.com/gpu.present-
kubectl delete clusterrolebinding p12-08-prometheus p12-08-kube-state-metrics
kubectl delete clusterrole p12-08-prometheus p12-08-kube-state-metrics
CMD
cleaned=1
echo '## done'
