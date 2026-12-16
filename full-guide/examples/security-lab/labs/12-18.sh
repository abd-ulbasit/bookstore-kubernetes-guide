#!/usr/bin/env bash
# Lab 12.18, releasing and metering an LLM service. Tier A (kind).
#
# Run this ONLY on a machine whose Docker engine is local. It makes two kind
# clusters of its own, one after the other, each with its own kubeconfig file,
# so no cluster of yours is touched, and it deletes both. Nothing reaches a
# cloud account. It needs no GPU and no image from this repository; it needs
# docker, curl, jq, tar, openssl and xxd. A CPU simulator (llm-d-inference-sim)
# plays every model version and every provider: "slower" is a configured time
# to first token and "worse" is a canned answer. Nothing here measures model
# quality or real engine behaviour.
#
# Part A (steps 2 to 13), cluster p12-18-release, one node: 12.15's install
# (Istio as the gateway, one llm-d picker and one InferencePool per model
# version), then a weight split between the two pools driven by a script that
# gates on the model servers' own metrics (Argo Rollouts' Gateway API plugin does
# not fit an InferencePool: the facts file says why), a canary that fails and is
# rolled back, mirrored traffic, a golden-prompt gate, a new engine image through
# the gate, LoRA adapters pinned by digest, a client that leaves a stream, and a
# Pod deleted under a long generation.
#
# Part B (steps 14 to 22), cluster p12-18-meter, one node: Envoy Gateway v1.10.1
# and Envoy AI Gateway v1.3.0 with Redis for the rate limit service, two
# simulators, tokens-per-minute limits per tenant, a max_tokens cap, a tenant
# identity that comes from a verified token, fallback to a second pool, and the
# charge for a streamed answer.
#
# Namespaces (all restricted): p12-18-istio, p12-18-igw and p12-18-pool in
# cluster A; envoy-gateway-system, envoy-ai-gateway-system, redis-system and
# p12-18-meter in cluster B. Every workload carries the baseline of
# docs/security-first-authoring.md section 1. The picker's chart cannot add an
# emptyDir, so it runs with a read-only root filesystem and no /tmp (as in
# 12.15). envoy-gateway-system and envoy-ai-gateway-system have no
# NetworkPolicy: the API server calls their webhooks from an address a policy
# cannot select by label. Cluster-scoped objects live inside the kind clusters
# and go with them. Everything downloaded is pinned and checked against a
# SHA-256 that the project publishes or that its release metadata gives; a
# mismatch stops the script before anything is applied. Images are pinned by
# digest. etcd runs with unsafe-no-fsync: the clusters are disposable and the lab
# host's disk is slow; never set it on a cluster whose data you need. Steps that
# induce a failure are labelled "deliberate". The exit status only says the
# script reached its end: read the transcript to see how each step went.
set +e

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1
CA=p12-18-release CB=p12-18-meter
NS_ISTIO=p12-18-istio NS_IGW=p12-18-igw NS_POOL=p12-18-pool NS_METER=p12-18-meter
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for tool in curl jq tar openssl xxd; do command -v "$tool" >/dev/null 2>&1 || { echo "refusing to run: $tool is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
DIR="$work/files"; mkdir -p "$DIR"
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
PIDS=""
HAVE_A=0 HAVE_B=0
cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  [ "$HAVE_A" = 1 ] && kind delete cluster --name "$CA" >/dev/null 2>&1
  [ "$HAVE_B" = 1 ] && kind delete cluster --name "$CB" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# Print each command the way a reader would type it, then its output. The
# commands come from stdin and may span lines (a trailing backslash, an open
# quote, a pipe, a here-document); state set by one command in a block is kept
# for the next. A command that exits 1 under "set -e" style checks stops the
# script.
run() {
  (
    cd "$DIR" || exit 1
    local line buf="" tag
    while IFS= read -r line <&3; do
      buf+="$line"$'\n'
      [[ $line == *'\' ]] && continue
      tag=$(printf '%s' "$buf" | sed -n -E "s/.*<<-?[[:space:]]*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?.*/\1/p" | head -n 1)
      if [ -n "$tag" ] && ! printf '%s' "$buf" | grep -q -x "$tag"; then continue; fi
      bash -n <<<"$buf" 2>/dev/null || continue
      printf '$ %s\n' "${buf%$'\n'}"
      eval "$buf" </dev/null 2>&1
      buf=""
    done 3<&0
  )
  local rc=$?
  echo
  if [ "$rc" -ne 0 ]; then echo "stopping: a command in the last block exited with status $rc" >&2; exit 1; fi
}
# Print a label for a helper, then run the helper.
note() { printf '$ %s\n' "$1"; shift; "$@" 2>&1; echo; }
# Apply a manifest from stdin under a file name the reader can recognise.
manifest() { local name=$1; cat > "$DIR/$name"; printf '$ kubectl apply -f %s\n' "$name"; (cd "$DIR" && kubectl apply -f "$name") 2>&1; echo; }
wait_for() { local n=$1; shift; while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return 0; sleep 2; n=$((n - 2)); done; return 1; }
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
label_restricted() { kubectl create namespace "$1" >/dev/null && kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null && echo "namespace $1: restricted"; }
footprint() { docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$@"; cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'; }
make_cluster() { # make_cluster NAME WORKERS: restricted-by-default, etcd without fsync
  cp "$PSA" "$work/policies/pod-security-admission.yaml"
  { cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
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
YAML
    for _ in $(seq 1 "$2"); do printf '  - role: worker\n    image: %s\n' "$NODE_IMAGE"; done; } > "$DIR/$1.yaml"
}

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL --retry 5 --retry-all-errors -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5"); pub=$(curl -fsSL --retry 5 --retry-all-errors "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo "## step 1: the tools, each at a pinned release and checked against a published SHA-256"
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C "$work" "$os-$arch/helm" && mv "$work/$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
echo
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo "## step 2: cluster A, one node, restricted by default"
kind get clusters 2>/dev/null | grep -qx "$CA" && { echo "refusing to run: a kind cluster named $CA exists; delete it first" >&2; exit 2; }
kind get clusters 2>/dev/null | grep -qx "$CB" && { echo "refusing to run: a kind cluster named $CB exists; delete it first" >&2; exit 2; }
make_cluster "$CA" 0
HAVE_A=1   # set before the create, so an interrupt during it still deletes the cluster
run <<'CMD'
kind create cluster --config p12-18-release.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac

echo "## step 3: the CRDs and Istio, each downloaded at a pinned release and checked against its SHA-256"
run <<'CMD'
curl -fsSL --retry 5 --retry-all-errors -o gateway-api-v1.7.0-standard-install.yaml https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
curl -fsSL --retry 5 --retry-all-errors -o gie-v1.6.2-v1-manifests.yaml https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml
curl -fsSL --retry 5 --retry-all-errors -o llm-d-router-v1.1.0-manifests.yaml https://github.com/llm-d/llm-d-router/releases/download/v1.1.0/manifests.yaml
curl -fsSL --retry 5 --retry-all-errors -o base-1.32.1.tgz https://blob.istio.io/istio-release/charts/base-1.32.1.tgz
curl -fsSL --retry 5 --retry-all-errors -o istiod-1.32.1.tgz https://blob.istio.io/istio-release/charts/istiod-1.32.1.tgz
sha256sum -c - <<'SUMS' || { echo 'checksum mismatch, nothing was applied' >&2; exit 1; }
4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1  gateway-api-v1.7.0-standard-install.yaml
f410dfca474608c02903087b47f1ac081706dfb6dfe7f83d00a7cc7e00c4ad0d  gie-v1.6.2-v1-manifests.yaml
e0959091420547a6cce7b883eff3480346ae58599c8f04eda48c1273c97e766e  llm-d-router-v1.1.0-manifests.yaml
0e0086f92ce212d2ec0268eaefbc79ffab0b794efe2b52fb649f4ec915814ff7  base-1.32.1.tgz
2ce2c49f69991fb6aa613fb3d1fafe573ef73ee48793d2cba1878c97c3c28ee9  istiod-1.32.1.tgz
SUMS
CMD
run <<'CMD'
kubectl apply --server-side -f gateway-api-v1.7.0-standard-install.yaml | wc -l
kubectl apply --server-side -f gie-v1.6.2-v1-manifests.yaml | wc -l
kubectl apply --server-side -f llm-d-router-v1.1.0-manifests.yaml | wc -l
kubectl get crd inferencepools.inference.networking.k8s.io inferenceobjectives.llm-d.ai -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"; "}{end}{"\n"}{end}'
CMD
label_restricted "$NS_ISTIO"
run <<'CMD'
helm install istio-base base-1.32.1.tgz -n p12-18-istio --set defaultRevision=default --set global.istioNamespace=p12-18-istio -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
helm install istiod istiod-1.32.1.tgz -n p12-18-istio --wait --timeout 5m \
  --set global.istioNamespace=p12-18-istio \
  --set global.proxy.image=docker.io/istio/proxyv2@sha256:1fff279f1949f8739496a194dd7ea73745303f6d20d0abff5d7fdb7ce5411384 \
  --set image=docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f \
  --set autoscaleEnabled=false \
  --set seccompProfile.type=RuntimeDefault \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set global.proxy.resources.requests.cpu=50m --set global.proxy.resources.requests.memory=64Mi \
  --set global.proxy.resources.limits.memory=256Mi \
  --set gateways.seccompProfile.type=RuntimeDefault \
  --set meshConfig.rootNamespace=p12-18-istio \
  --set meshConfig.accessLogFile=/dev/stdout \
  --set env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
  --set env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
kubectl wait --for=condition=Accepted gatewayclass/istio --timeout=120s
CMD


echo "## step 4: two model versions, a picker for each, a gateway and a weighted route"
# Pins: the simulator v1.0.2 plays the engine in production today (SIM_OLD) and
# v1.1.0 the engine you are upgrading to (SIM_NEW). Both are read from the
# registry by digest.
SIM_OLD=ghcr.io/llm-d/llm-d-inference-sim@sha256:4b148788d156a753760a0320478345002863e515d831696862c9c0d2df999bdc
SIM_NEW=ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
label_restricted "$NS_IGW"; label_restricted "$NS_POOL"
# model_manifest VERSION REPLICAS IMAGE FIRST_TOKEN MODE GRACE_SECONDS. A version is a
# Deployment. "Slower" is a configured time to first token, "worse" is the
# random mode (canned sentences instead of an echo of the prompt). --lora-modules
# gives each replica one placeholder adapter, because the simulator publishes
# vllm:lora_requests_info only when an adapter is configured at start.
model_manifest() {
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: model-$1, namespace: $NS_POOL}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: model-$1
  namespace: $NS_POOL
  labels: {app: model, version: $1}
spec:
  replicas: $2
  selector:
    matchLabels: {app: model, version: $1}
  template:
    metadata:
      labels: {app: model, version: $1}
    spec:
      serviceAccountName: model-$1
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: $6
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          image: $3
          args: [--model, bookstore-sim, --mode, "$5", --port, "8000", --max-num-seqs, "4", --time-to-first-token, $4, --inter-token-latency, 20ms, --max-loras, "1", --max-cpu-loras, "2", --lora-modules, "{\"name\":\"base-warm\",\"path\":\"/adapters/base-warm\",\"base_model_name\":\"bookstore-sim\"}"]
          ports: [{name: http, containerPort: 8000}]
          readinessProbe: {httpGet: {path: /health, port: http}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
# One picker and one InferencePool per version. The chart's default EPP asks for
# 8 CPUs and 8 GiB, so the values replace them (as in 12.15).
epp_values() { # epp_values VERSION
  cat > "$DIR/epp-$1.yaml" <<YAML
provider: {name: istio}
router:
  modelServers:
    matchLabels: {app: model, version: $1}
  epp:
    pluginsConfigFile: lab-plugins.yaml
    pluginsCustomConfig:
      lab-plugins.yaml: |
        apiVersion: llm-d.ai/v1
        kind: EndpointPickerConfig
        plugins:
        - type: queue-scorer
        - type: kv-cache-utilization-scorer
        - type: lora-affinity-scorer
        - type: metrics-data-source
          parameters: {scheme: "http", path: "/metrics", insecureSkipVerify: true}
        - type: core-metrics-extractor
        schedulingProfiles:
        - name: default
          plugins:
          - {pluginRef: queue-scorer, weight: 2}
          - {pluginRef: kv-cache-utilization-scorer, weight: 2}
          - {pluginRef: lora-affinity-scorer, weight: 3}
    flags: {v: 4}
    image: {tag: "v1.1.0@sha256:66cac0fba6de24a582e3cc8b1bd5d4b803da8dbfcb78aec08fb1192faff60940"}
    resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 512Mi}}
    podSecurityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
}
epp_install() { epp_values "$1"; (cd "$DIR" && helm upgrade --install "pool-$1" llm-d-router-gateway-v1.1.0.tgz -n "$NS_POOL" -f "epp-$1.yaml" --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'); }
route_manifest() { # route_manifest split|mirror
  cat <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: inference, namespace: $NS_POOL}
spec:
  parentRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: gateway, namespace: $NS_IGW, sectionName: http}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /v1}}]
$( [ "$1" = mirror ] && printf '      filters:\n        - type: RequestMirror\n          requestMirror:\n            backendRef: {group: inference.networking.k8s.io, kind: InferencePool, name: pool-v2}\n      backendRefs:\n        - {group: inference.networking.k8s.io, kind: InferencePool, name: pool-v1}\n' )
$( [ "$1" = split ] && printf '      backendRefs:\n        - {group: inference.networking.k8s.io, kind: InferencePool, name: pool-v1, weight: 100}\n        - {group: inference.networking.k8s.io, kind: InferencePool, name: pool-v2, weight: 0}\n' )
      timeouts: {request: 120s}
YAML
}
model_manifest v1 2 "$SIM_OLD" 100ms echo 10 | manifest model-v1.yaml
manifest pool-network-policy.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p12-18-pool}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
# The gateway and the pickers reach the model servers on 8000 (the pickers also
# scrape their metrics there). The API server's proxy, which the lab uses to read
# metrics, comes from the node and is not selected by a pod or namespace label.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-gateway-and-pickers-to-models, namespace: p12-18-pool}
spec:
  podSelector: {matchLabels: {app: model}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-18-igw}}
        - podSelector: {matchExpressions: [{key: llm-d-router-gateway, operator: Exists}]}
      ports: [{port: 8000, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-gateway-to-pickers, namespace: p12-18-pool}
spec:
  podSelector: {matchExpressions: [{key: llm-d-router-gateway, operator: Exists}]}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-18-igw}}}]
      ports: [{port: 9002, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p12-18-igw}
spec: {podSelector: {}, policyTypes: [Ingress]}
EOF
run <<'CMD'
kubectl rollout status deployment/model-v1 -n p12-18-pool --timeout=300s
helm pull oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version v1.1.0 2>&1 | tee helm-pull.txt
grep -q 'Digest: sha256:d9d95c9c41c8cc507dfd5f35d6cf969ea64f210f0e494503081de67f3a8e8ec6' helm-pull.txt || { echo 'chart digest mismatch, nothing was installed' >&2; exit 1; }
echo "chart digest matches the pin"
CMD
note 'epp_install v1   # helm upgrade --install pool-v1 ...: one picker and one InferencePool for version v1' epp_install v1
note 'epp_install v2   # the same for version v2, which has no Pods yet' epp_install v2
manifest gateway.yaml <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gateway, namespace: $NS_IGW}
spec:
  gatewayClassName: istio
  infrastructure: {annotations: {networking.istio.io/service-type: ClusterIP}}
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces: {from: Selector, selector: {matchLabels: {kubernetes.io/metadata.name: $NS_POOL}}}
        kinds: [{group: gateway.networking.k8s.io, kind: HTTPRoute}]
EOF
route_manifest split | manifest route.yaml
run <<'CMD'
kubectl wait --for=create deployment/gateway-istio -n p12-18-igw --timeout=120s
kubectl rollout status deployment/gateway-istio -n p12-18-igw --timeout=240s
kubectl get gateway gateway -n p12-18-igw -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl get inferencepool -n p12-18-pool -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .status.parents[0].conditions[*]}{.type}={.status} {end}{"\n"}{end}'
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.kind}/{.name} weight={.weight}{"\n"}{end}'
CMD
kubectl port-forward -n "$NS_IGW" svc/gateway-istio 18080:80 >/dev/null 2>&1 &
PIDS="$PIDS $!"
wait_for 60 curl -sf localhost:18080/v1/models

echo "## step 5: the release tooling: what the lab reads, and the baseline of the stable version"
# Everything below reads the model servers through the API server's pod proxy (no
# port-forward per Pod) and the gateway's own request counters.
gw_pod() { kubectl get pods -n "$NS_IGW" -l gateway.networking.k8s.io/gateway-name=gateway -o jsonpath='{.items[0].metadata.name}'; }
mpods() { kubectl get pods -n "$NS_POOL" -l "app=model,version=$1" -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.containerStatuses[0].ready == true) | .metadata.name] | join(" ")'; }
scrape() { kubectl get --raw "/api/v1/namespaces/$NS_POOL/pods/$1:8000/proxy/$2"; }
post() { kubectl create --raw "/api/v1/namespaces/$NS_POOL/pods/$1:8000/proxy/$2" -f "$3"; }
vm() { local p; for p in $(mpods "$1"); do scrape "$p" metrics; done | awk -v m="$2" '$1 == m || index($1, m "{") == 1 {s += $NF} END {print s + 0}'; }
buckets() { local p; for p in $(mpods "$1"); do scrape "$p" metrics; done | awk '/^vllm:time_to_first_token_seconds_bucket/ {match($0, /le="[^"]*"/); k = substr($0, RSTART + 4, RLENGTH - 5); if (k == "+Inf") k = 99999; c[k] += $NF} END {for (k in c) print k, c[k]}' | sort -g; }
p95() { awk 'FILENAME == ARGV[1] {b[$1] = $2; next} {n++; le[n] = $1; cum[n] = $2 - b[$1]} END {t = 0.95 * cum[n]; if (t <= 0) {print "nan"; exit} prev = 0; pc = 0; for (i = 1; i <= n; i++) {if (cum[i] >= t) {if (le[i] == 99999) {print prev; exit} print prev + (le[i] - prev) * (t - pc) / (cum[i] - pc); exit} prev = le[i]; pc = cum[i]}}' "$1" "$2"; }
codes() { kubectl get --raw "/api/v1/namespaces/$NS_IGW/pods/$(gw_pod):15090/proxy/stats/prometheus" | awk -v w="model-$1" 'index($0, "istio_requests_total{") == 1 && index($0, "destination_workload=\"" w "\"") {match($0, /response_code="[0-9]+"/); c = substr($0, RSTART + 15, RLENGTH - 16); t += $NF; if (c ~ /^5/) b += $NF} END {print t + 0, b + 0}'; }
series_ok() { local p s miss=0; p=$(mpods "$1" | cut -d' ' -f1); for s in "${@:2}"; do scrape "$p" metrics | grep -q "^$s" || { echo "series missing on $1: $s"; miss=1; }; done; [ "$miss" = 0 ]; }
rep() { local i; for ((i = 0; i < $1; i++)); do printf '%s ' "$2"; done; }
idle() { [ "$(($(vm "$1" vllm:num_requests_running) + $(vm "$1" vllm:num_requests_waiting)))" = 0 ]; }
drive() { seq "$1" | xargs -P 4 -I{} curl -s -o /dev/null -m 60 -w '%{http_code} %{time_total}\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book about trains."}]}' | awk '{c[$1]++; if ($2 > m) m = $2; s += $2; n++} END {for (k in c) printf "%d x %s  ", c[k], k; printf "mean %.2f s, slowest %.2f s\n", s / n, m}'; }
SERIES="vllm:time_to_first_token_seconds_bucket vllm:num_requests_waiting vllm:kv_cache_usage_perc vllm:request_success_total"
gate() { # gate VERSION REQUESTS: judge a version that already has weight
  local v=$1 n=$2 t0 b0 t1 b1 samples ms ok=0
  buckets "$v" > "$DIR/b0.txt"; read -r t0 b0 < <(codes "$v")
  echo "driving $n requests at the current weights: $(drive "$n")"
  buckets "$v" > "$DIR/b1.txt"; read -r t1 b1 < <(codes "$v")
  samples=$(awk 'FILENAME == ARGV[1] {b[$1] = $2; next} $1 == 99999 {print $2 - b[$1]}' "$DIR/b0.txt" "$DIR/b1.txt")
  ms=$(p95 "$DIR/b0.txt" "$DIR/b1.txt" | awk '$1 ~ /^[0-9.]+$/ {printf "%.0f", $1 * 1000}')
  echo "$v: $samples requests measured, TTFT p95 $ms ms (limit 500), 5xx $((b1 - b0)) of $((t1 - t0)) (limit 2%)"
  [ "${samples:-0}" -ge 15 ] && [ "${ms:-9999}" -le 500 ] && [ $(((b1 - b0) * 100)) -le $(((t1 - t0) * 2)) ] && series_ok "$v" $SERIES && ok=1
  [ "$ok" = 1 ] && echo "GATE PASS: $v" || echo "GATE FAIL: $v"
  [ "$ok" = 1 ]
}
weights() { kubectl patch httproute inference -n "$NS_POOL" --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/rules/0/backendRefs/0/weight\",\"value\":$1},{\"op\":\"replace\",\"path\":\"/spec/rules/0/backendRefs/1/weight\",\"value\":$2}]" && sleep 4; }
release() { # release VERSION: 10, then 50, then 100 percent, the gate at each step, any failure rolls back
  local w
  for w in 10 50; do
    weights $((100 - w)) "$w" >/dev/null; echo "weights: stable $((100 - w)), $1 $w"
    gate "$1" $((w == 10 ? 300 : 120)) || { echo "rolling back"; weights 100 0; return 1; }
  done
  weights 0 100 && echo "promoted: $1 takes 100 percent"
}
run <<'CMD'
declare -f buckets p95 gate weights release | grep -v '^\s*$' | head -n 70
CMD
run <<'CMD'
buckets v1 > base0.txt
echo "stable v1, 100 requests: $(drive 100)"
buckets v1 > base1.txt
echo "stable v1 TTFT p95: $(p95 base0.txt base1.txt | awk '{printf "%.0f ms", $1 * 1000}')"
buckets v1 | head -n 12
CMD

echo "## step 6: a slower, worse model version is Ready (deliberate: the canary is configured slow and random)"
# v2 is the candidate. Its first token takes 1500 ms instead of 100 ms and it
# answers from canned sentences instead of echoing the prompt.
model_manifest v2 1 "$SIM_NEW" 1500ms random 10 | manifest model-v2.yaml
run <<'CMD'
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
kubectl get deployment -n p12-18-pool -l app=model -o json | jq -r '.items[] | "\(.metadata.name) ready=\(.status.readyReplicas) mode=\(.spec.template.spec.containers[0].args[3]) first-token=\(.spec.template.spec.containers[0].args[9])"'
kubectl get inferencepool -n p12-18-pool -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .status.parents[0].conditions[*]}{.type}={.status} {end}{"\n"}{end}'
weights 90 10 >/dev/null
echo "10 percent canary, 60 requests: $(drive 60)"
CMD

echo "## step 7: the gate fails the canary at 10 percent and the release rolls back (deliberate)"
run <<'CMD'
before=$(vm v2 vllm:request_success_total)
release v2
during=$(vm v2 vllm:request_success_total)
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name} weight={.weight}{"\n"}{end}'
echo "after the rollback, 60 requests: $(drive 60)"
echo "v2 served $((during - before)) requests while the gate ran and $(( $(vm v2 vllm:request_success_total) - during )) after the rollback"
CMD

echo "## step 8: mirrored traffic: v2 gets a copy of every request, the client sees only v1"
route_manifest mirror | manifest mirror-route.yaml
run <<'CMD'
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
buckets v2 > m0.txt; before=$(vm v2 vllm:request_success_total)
scored() { kubectl logs deployment/pool-v2-epp -n p12-18-pool | grep -c 'Calculated score'; }
scored0=$(scored)
echo "client view, 40 requests: $(drive 40)"
wait_for 120 idle v2
echo "v2 received $(( $(vm v2 vllm:request_success_total) - before )) mirrored requests"
buckets v2 > m1.txt
echo "TTFT p95 measured on v2 from the mirrored traffic: $(p95 m0.txt m1.txt | awk '{printf "%.0f ms", $1 * 1000}')"
echo "scoring lines the mirrored requests added to pool-v2's picker log: $(( $(scored) - scored0 ))"
CMD
route_manifest split | manifest route-back-to-split.yaml
weights 100 0 >/dev/null

echo "## step 9: a golden-prompt gate over canned outputs: it shows the method, not model quality"
ask() { jq -n --arg p "$2" '{model:"bookstore-sim",max_tokens:60,messages:[{role:"user",content:$p}]}' > "$DIR/ask.json"; post "$1" v1/chat/completions "$DIR/ask.json" | jq -r '.choices[0].message.content'; }
golden_record() { local pod p; pod=$(mpods "$1" | cut -d' ' -f1); while IFS= read -r p; do printf '%s\t%s\n' "$p" "$(ask "$pod" "$p")"; done < "$DIR/prompts.txt" > "$DIR/golden.tsv"; }
golden_check() { local pod n=0 bad=0 p want got; pod=$(mpods "$1" | cut -d' ' -f1); while IFS=$'\t' read -r p want; do got=$(ask "$pod" "$p"); n=$((n + 1)); [ "$got" = "$want" ] || { bad=$((bad + 1)); printf 'MISMATCH %s\n  want: %s\n  got:  %s\n' "$p" "$want" "$got"; }; done < "$DIR/golden.tsv"; echo "golden prompts on $1: $((n - bad)) of $n match"; [ "$bad" = 0 ]; }
run <<'CMD'
printf '%s\n' 'Recommend a book about trains.' 'Summarise the return policy in one line.' 'Which title is cheaper, A or B?' 'Reply with the word ready.' > prompts.txt
golden_record v1
cat golden.tsv
golden_check v1
echo "deliberate: v2 is still the slow, random canary"
golden_check v2
CMD

echo "## step 10: a new engine image through the same gate, and a failing one (deliberate)"
# The new image is the simulator v1.1.0 with v1's own configuration.
model_manifest v2 1 "$SIM_NEW" 100ms echo 10 | manifest model-v2-new-engine.yaml
run <<'CMD'
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
kubectl get pods -n p12-18-pool -l app=model -L version -o json | jq -r '.items[] | "\(.metadata.labels.version) \(.spec.containers[0].image | sub("^.*@sha256:"; "sha256:") | .[0:19])"'
golden_check v2
series_ok v2 $SERIES && echo "every series the SLIs read is present on v2"
CMD
run <<'CMD'
echo "deliberate: the old name of the cache gauge, which a dashboard may still query:"
series_ok v2 vllm:gpu_cache_usage_perc || echo "a query on this name returns no data and no error; the gate refuses to pass"
CMD
run <<'CMD'
echo "deliberate: 30 percent of v2's answers are server errors"
echo '{"failure-injection-rate":30,"failure-types":["server_error"]}' > fi.json
post "$(mpods v2)" admin/config fi.json >/dev/null
weights 90 10 >/dev/null
gate v2 300
echo '{"failure-injection-rate":0}' > fi.json
post "$(mpods v2)" admin/config fi.json >/dev/null
weights 100 0 >/dev/null
CMD
run <<'CMD'
release v2
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name} weight={.weight}{"\n"}{end}'
CMD
run <<'CMD'
kubectl scale deployment/model-v2 -n p12-18-pool --replicas=2
kubectl scale deployment/model-v1 -n p12-18-pool --replicas=0
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
CMD

echo "## step 11: LoRA adapters: pinned by digest, loaded at runtime, kept on one replica by the picker"
run <<'CMD'
mkdir -p adapters
printf 'adapter weights: book-tone, revision 1\n' > adapters/book-tone.bin
printf 'adapter weights: sql-helper, revision 1\n' > adapters/sql-helper.bin
sha256sum adapters/*.bin | tee adapters.lock
CMD
load_adapter() { # load_adapter POD NAME: refuse unless the file matches its pinned digest
  (cd "$DIR" && grep " adapters/$2.bin\$" adapters.lock | sha256sum -c -) || { echo "refusing to load $2: the file does not match its pinned digest"; return 1; }
  jq -n --arg n "$2" --arg p "/adapters/$2.bin" '{lora_name: $n, lora_path: $p}' > "$DIR/lora.json"
  post "$1" v1/load_lora_adapter "$DIR/lora.json" && echo "loaded $2 on $1"
}
adapter_counts() { local p; for p in $(mpods v2); do echo "$p requests=$(scrape "$p" metrics | awk '/^vllm:request_success_total/ {s += $NF} END {print s + 0}') adapters=$(scrape "$p" v1/models | jq -r '[.data[].id] | join(",")')"; done; }
run <<'CMD'
declare -f load_adapter
A=$(mpods v2 | cut -d' ' -f1); B=$(mpods v2 | cut -d' ' -f2)
load_adapter "$A" book-tone
adapter_counts
CMD
run <<'CMD'
A=$(mpods v2 | cut -d' ' -f1); B=$(mpods v2 | cut -d' ' -f2)
jq -n --arg p "$(rep 250 word)" '{model: "book-tone", max_tokens: 300, messages: [{role: "user", content: $p}]}' > lora-long.json
post "$A" v1/chat/completions lora-long.json >/dev/null &
sleep 2
for p in $A $B; do echo "$p running adapters: $(scrape "$p" metrics | grep '^vllm:lora_requests_info' | grep -o 'running_lora_adapters="[^"]*"' | tr '\n' ' ')"; done
for i in 1 2 3 4 5 6; do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"book-tone","max_tokens":5,"messages":[{"role":"user","content":"Write a blurb."}]}'; done; echo
wait
adapter_counts
CMD
run <<'CMD'
B=$(mpods v2 | cut -d' ' -f2)
echo "deliberate: the adapter is not on $B, so a request that reaches it is refused"
jq -n '{model: "book-tone", max_tokens: 5, messages: [{role: "user", content: "Write a blurb."}]}' > lora-b.json
post "$B" v1/chat/completions lora-b.json 2>&1 | head -n 3
CMD
run <<'CMD'
A=$(mpods v2 | cut -d' ' -f1)
echo "deliberate: sql-helper's file changes after its digest was pinned"
printf 'one extra byte\n' >> adapters/sql-helper.bin
load_adapter "$A" sql-helper
jq -n '{lora_name: "book-tone"}' > unload.json
post "$A" v1/unload_lora_adapter unload.json && echo "unloaded book-tone from $A"
adapter_counts
CMD

echo "## step 12: streams: a client that leaves, and a Pod deleted under a long generation"
jq -n --arg p "$(rep 250 word)" '{model: "bookstore-sim", stream: true, max_tokens: 300, messages: [{role: "user", content: $p}]}' > "$DIR/stream-short.json"
jq -n --arg p "$(rep 70 'a b c d e f g h')" '{model: "bookstore-sim", stream: true, max_tokens: 450, messages: [{role: "user", content: $p}]}' > "$DIR/stream.json"
running() { local n=0 p; for p in $(mpods v2); do n=$((n + $(scrape "$p" metrics | awk '/^vllm:num_requests_running/ {print $NF}'))); done; echo "$n"; }
run <<'CMD'
echo "running requests on v2 before: $(running)"
curl -sN -m 1.5 localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d @stream-short.json -o /dev/null &
curl -sN -m 30 localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d @stream-short.json -o /dev/null &
sleep 1
echo "both clients connected (0.8 s after the start): $(running)"
sleep 2.2
echo "one client left at 1.5 s, measured at 3.2 s: $(running)"
wait
echo "the other client finished: $(running)"
CMD
drain() { # drain GRACE_SECONDS: delete the Pod that serves a long stream with this grace period
  local p v c
  ( curl -sN -m 40 localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d @"$DIR/stream.json" > "$DIR/stream.out" 2>/dev/null; echo "$?" > "$DIR/stream.rc" ) & c=$!
  sleep 2
  for p in $(mpods v2); do [ "$(scrape "$p" metrics | awk '/^vllm:num_requests_running/ {print $NF}')" = 1 ] && v=$p; done
  echo "deleting the Pod that serves the stream, with a $1 s grace period"
  kubectl delete pod "$v" -n "$NS_POOL" --grace-period="$1" --wait=false >/dev/null
  wait "$c"
  echo "client: curl exit $(cat "$DIR/stream.rc"), $(grep -c '^data: {' "$DIR/stream.out") chunks, [DONE] seen: $(grep -c '^data: \[DONE\]' "$DIR/stream.out")"
  kubectl rollout status deployment/model-v2 -n "$NS_POOL" --timeout=120s >/dev/null
}
run <<'CMD'
echo "deliberate: a grace period shorter than the generation"
drain 2
echo "a grace period longer than the generation"
drain 20
CMD

echo "## step 13: what cluster A held, measured, and cleanup"
run <<'CMD'
kubectl get pods -A --no-headers | wc -l
kubectl get pods -A -o json | jq -r '[.items[] | select(.metadata.namespace | test("^p12-18")) | .spec.containers[].resources.requests.memory // "0Mi" | sub("Mi$"; "") | tonumber] | add | "memory requested by the lab Pods: \(.) Mi"'
footprint "$CA-control-plane"
CMD
kind delete cluster --name "$CA" >/dev/null 2>&1 && HAVE_A=0
for p in $PIDS; do kill "$p" 2>/dev/null; done; PIDS=""
note 'kind get clusters | grep -c p12-18-release   # cluster A is gone' bash -c 'kind get clusters 2>/dev/null | grep -c p12-18-release'

echo "## step 14: cluster B, one node, restricted by default (cluster A is gone: the two never run together)"
kind get clusters 2>/dev/null | grep -qx "$CB" && { echo "refusing to run: a kind cluster named $CB exists; delete it first" >&2; exit 2; }
make_cluster "$CB" 0
HAVE_B=1
run <<'CMD'
kind create cluster --config p12-18-meter.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac

echo "## step 15: Envoy Gateway v1.10.1, Envoy AI Gateway v1.3.0 and Redis, each in a restricted namespace"
for n in envoy-gateway-system envoy-ai-gateway-system redis-system "$NS_METER"; do label_restricted "$n"; done
manifest redis.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: {name: redis, namespace: redis-system}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: redis-system, labels: {app: redis}}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata: {labels: {app: redis}}
    spec:
      serviceAccountName: redis
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          # docker.io/redis:8.2.4-alpine3.22
          image: docker.io/redis@sha256:a308ca111032fa8f306a2dc7be7ba5deb8b777ed5d258c733cddba48a1fd7904
          args: [--save, "", --appendonly, "no", --dir, /tmp]
          ports: [{name: redis, containerPort: 6379}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: redis, namespace: redis-system}
spec:
  selector: {app: redis}
  ports: [{name: redis, port: 6379}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: redis-system}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
# Only the rate limit service, which Envoy Gateway starts in its own namespace.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ratelimit-to-redis, namespace: redis-system}
spec:
  podSelector: {matchLabels: {app: redis}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}}]
      ports: [{port: 6379, protocol: TCP}]
EOF
# The values keep the chart's own restricted-compatible securityContexts. The
# images are pinned by digest: the controller and the rate limit service from
# Envoy Gateway's own defaults, the AI Gateway images from the registry.
cat > "$DIR/eg-values.yaml" <<'EOF'
global:
  images:
    envoyGateway: {image: "docker.io/envoyproxy/gateway:v1.10.1@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd"}
    ratelimit: {image: "docker.io/envoyproxy/ratelimit:a7a61514@sha256:0277b070ac7c1856d7bf430cecc413d84d7cb2023443e8560aaa12d30aba6e55"}
config:
  envoyGateway:
    gateway: {controllerName: gateway.envoyproxy.io/gatewayclass-controller}
    provider: {type: Kubernetes}
    extensionApis: {enableEnvoyPatchPolicy: true, enableBackend: true}
    rateLimit:
      backend: {type: Redis, redis: {url: "redis.redis-system.svc.cluster.local:6379"}}
    extensionManager:
      hooks:
        xdsTranslator:
          translation:
            listener: {includeAll: true}
            route: {includeAll: true}
            cluster: {includeAll: true}
            secret: {includeAll: true}
          post: [Translation, Cluster, Route]
      service:
        fqdn: {hostname: ai-gateway-controller.envoy-ai-gateway-system.svc.cluster.local, port: 1063}
EOF
cat > "$DIR/aigw-values.yaml" <<'EOF'
extProc: {image: {repository: docker.io/envoyproxy/ai-gateway-extproc, tag: "v1.3.0@sha256:6df5c4eb99ede8a6e6f774bb2af543bf18dd7f557c222c1c0001f2d3cf30d8fe"}}
controller:
  image: {repository: docker.io/envoyproxy/ai-gateway-controller, tag: "v1.3.0@sha256:10849676ab2b9015d456a30ec4c56e3b974f601116714adf63a5a45fe80564a0"}
  resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
EOF
pull_pinned() { helm pull "$1" --version "$2" 2>&1 | tee "$DIR/pull.txt" | grep -E '^(Pulled|Digest)'; grep -q "Digest: $3" "$DIR/pull.txt" && echo "digest matches the pin" || { echo "DIGEST MISMATCH, nothing was installed"; return 1; }; }
run <<'CMD'
pull_pinned oci://docker.io/envoyproxy/gateway-helm v1.10.1 sha256:5f9c690878489c3560d841a73a9d1228ed6616bbb4e40844aee9a853e0fdee9a || exit 1
pull_pinned oci://docker.io/envoyproxy/ai-gateway-crds-helm v1.3.0 sha256:03a81d91fc93a2b47b03779f71b7e2b2180dccfdf6561d2fbccafc598125aa80 || exit 1
pull_pinned oci://docker.io/envoyproxy/ai-gateway-helm v1.3.0 sha256:a78d01521215b0a3fe9fe2ab3eaa35991e6b571fe00969765a0abce3ca3b9dde || exit 1
CMD
run <<'CMD'
helm upgrade --install eg gateway-helm-v1.10.1.tgz -n envoy-gateway-system -f eg-values.yaml --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
helm upgrade --install aieg-crd ai-gateway-crds-helm-v1.3.0.tgz -n envoy-ai-gateway-system -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
helm upgrade --install aieg ai-gateway-helm-v1.3.0.tgz -n envoy-ai-gateway-system -f aigw-values.yaml --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
kubectl rollout status deployment/redis -n redis-system --timeout=180s
kubectl get pods -A --no-headers | grep -E 'envoy|redis' | awk '{print $1, $2, $3, $4}'
CMD

echo "## step 16: two simulators (a primary and a fallback pool), a gateway, a route and the policies"
sim_manifest() { # sim_manifest NAME
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: $1, namespace: $NS_METER}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS_METER, labels: {app: $1}}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      serviceAccountName: $1
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          # ghcr.io/llm-d/llm-d-inference-sim:v1.1.0
          image: $SIM_NEW
          args: [--model, bookstore-sim, --mode, echo, --port, "8000", --time-to-first-token, 50ms, --inter-token-latency, 10ms]
          ports: [{name: http, containerPort: 8000}]
          readinessProbe: {httpGet: {path: /health, port: http}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS_METER}
spec:
  selector: {app: $1}
  ports: [{name: http, port: 8000, targetPort: http}]
YAML
}
{ sim_manifest primary; echo '---'; sim_manifest fallback; } | manifest simulators.yaml
manifest meter-network-policy.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p12-18-meter}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
# The Envoy proxy Pods run in envoy-gateway-system and call the simulators.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-proxy-to-simulators, namespace: p12-18-meter}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}}]
      ports: [{port: 8000, protocol: TCP}]
EOF
manifest ai-gateway.yaml <<'EOF'
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: p12-18-proxy, namespace: envoy-gateway-system}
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
metadata: {name: p12-18-aigw}
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: p12-18-proxy, namespace: envoy-gateway-system}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw, namespace: p12-18-meter}
spec:
  gatewayClassName: p12-18-aigw
  listeners: [{name: http, port: 80, protocol: HTTP}]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: Backend
metadata: {name: primary, namespace: p12-18-meter}
spec: {endpoints: [{fqdn: {hostname: primary.p12-18-meter.svc.cluster.local, port: 8000}}]}
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: Backend
metadata: {name: fallback, namespace: p12-18-meter}
spec: {endpoints: [{fqdn: {hostname: fallback.p12-18-meter.svc.cluster.local, port: 8000}}]}
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIServiceBackend
metadata: {name: primary, namespace: p12-18-meter}
spec:
  schema: {name: OpenAI}
  backendRef: {group: gateway.envoyproxy.io, kind: Backend, name: primary}
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIServiceBackend
metadata: {name: fallback, namespace: p12-18-meter}
spec:
  schema: {name: OpenAI}
  backendRef: {group: gateway.envoyproxy.io, kind: Backend, name: fallback}
---
# The tenant "free" gets a lower max_tokens. bodyMutation sets the field, it does
# not take a minimum: a request that asked for less is raised to the value too.
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIGatewayRoute
metadata: {name: chat, namespace: p12-18-meter}
spec:
  parentRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: gw}]
  llmRequestCosts:
    - {metadataKey: llm_input_token, type: InputToken}
    - {metadataKey: llm_output_token, type: OutputToken}
    - {metadataKey: llm_total_token, type: TotalToken}
  rules:
    - matches:
        - headers:
            - {type: Exact, name: x-ai-eg-model, value: bookstore-sim}
            - {type: Exact, name: x-tenant-id, value: free}
      backendRefs:
        - name: primary
          priority: 0
          bodyMutation: {set: [{path: max_tokens, value: "20"}]}
        - name: fallback
          priority: 1
          bodyMutation: {set: [{path: max_tokens, value: "20"}]}
    - matches:
        - headers:
            - {type: Exact, name: x-ai-eg-model, value: bookstore-sim}
      backendRefs:
        - {name: primary, priority: 0}
        - {name: fallback, priority: 1}
---
# One policy on the route holds both the token limit and the retry that moves a
# failed request to the next priority. A policy on the Gateway would be
# overridden by a policy on the route: the first recording showed that.
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata: {name: chat-policy, namespace: p12-18-meter}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: chat}]
  rateLimit:
    type: Global
    global:
      rules:
        - clientSelectors:
            - headers: [{name: x-tenant-id, type: Distinct}]
          limit: {requests: 200, unit: Minute}
          cost:
            request: {from: Number, number: 0}
            response: {from: Metadata, metadata: {namespace: io.envoy.ai_gateway, key: llm_total_token}}
  retry:
    numAttemptsPerPriority: 1
    numRetries: 3
    perRetry: {backOff: {baseInterval: 100ms, maxInterval: 1s}, timeout: 10s}
    retryOn: {httpStatusCodes: [500, 503], triggers: [connect-failure, retriable-status-codes]}
EOF
run <<'CMD'
kubectl rollout status deployment/primary deployment/fallback -n p12-18-meter --timeout=300s
kubectl wait --for=condition=Programmed gateway/gw -n p12-18-meter --timeout=180s
kubectl get aigatewayroute,aiservicebackend -n p12-18-meter
kubectl get backendtrafficpolicy chat-policy -n p12-18-meter -o jsonpath='{range .status.ancestors[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
CMD
# The AI Gateway controller injects its external processor into the proxy Pod,
# which rolls the Deployment once. Wait until one live Pod has it, then forward.
proxy_ready() { [ "$(kubectl get pods -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=gw -o json | jq '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running" and ([.spec.initContainers[]?.name, .spec.containers[].name] | index("ai-gateway-extproc")) and ([.status.containerStatuses[]?, .status.initContainerStatuses[]?] | all(.ready)))] | length')" = 1 ]; }
wait_for 300 proxy_ready
bm() { kubectl get pods -n "$NS_METER" -l "app=$1" -o jsonpath='{.items[0].metadata.name}'; }
bscrape() { kubectl get --raw "/api/v1/namespaces/$NS_METER/pods/$(bm "$1"):8000/proxy/$2"; }
bpost() { kubectl create --raw "/api/v1/namespaces/$NS_METER/pods/$(bm "$1"):8000/proxy/$2" -f "$3"; }
served() { local d; for d in primary fallback; do echo "$d served $(bscrape "$d" metrics | awk '/^vllm:request_success_total/ {s += $NF} END {print s + 0}') requests"; done; }
chat() { # chat TENANT [MAX_TOKENS] [PROMPT]; CHAT_AUTH adds a bearer token. Prints the status code.
  curl -s -D "$DIR/hdr.txt" -o "$DIR/body.txt" -w '%{http_code}' localhost:18081/v1/chat/completions -H 'Content-Type: application/json' -H "x-tenant-id: $1" ${CHAT_AUTH:+-H "Authorization: Bearer $CHAT_AUTH"} \
    -d "$(jq -n --arg p "${3:-Recommend a book about trains}" --argjson m "${2:-50}" '{model: "bookstore-sim", max_tokens: $m, messages: [{role: "user", content: $p}]}')"
}
usage() { jq -c '.usage | {prompt_tokens, completion_tokens, total_tokens}' "$DIR/body.txt" 2>/dev/null; }
remaining() { grep -i '^x-ratelimit-remaining' "$DIR/hdr.txt" | tr -d '\r'; }
GWSVC=$(kubectl get svc -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
kubectl port-forward -n envoy-gateway-system "svc/$GWSVC" 18081:80 >/dev/null 2>&1 &
PIDS="$PIDS $!"
probe() { [ "$(chat probe 5)" = 200 ]; }
wait_for 90 probe
run <<'CMD'
kubectl get pods -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=gw -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)][0].spec | ((.initContainers // []) + .containers)[] | "\(.name) \(.image | sub("^.*@sha256:"; "sha256:") | .[0:19])"'
declare -f chat usage remaining
echo "alpha asks once: $(chat alpha)"; usage; remaining
CMD

echo "## step 17: tokens, not requests: one tenant sends many small requests, another a few large ones"
# The limit is 200 total tokens per minute for each value of x-tenant-id. The
# gateway charges a request's usage after its response is complete, so the first
# request that crosses the limit is still served.
run <<'CMD'
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "reader, 12 small requests: $(for i in $(seq 12); do chat reader; echo -n ' '; done)"; usage; remaining
echo "writer, 4 large requests: $(for i in 1 2 3 4; do chat writer 150 "$LONGP"; echo -n ' '; done)"
CMD
run <<'CMD'
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
chat writer 150 "$LONGP"; echo
head -n 1 hdr.txt | tr -d '\r'; grep -i -E '^(x-ratelimit|content-length)' hdr.txt | tr -d '\r'; head -c 200 body.txt; echo
echo "while writer is refused, reader is served: $(chat reader)"; remaining
CMD

echo "## step 18: a max_tokens cap for one tenant"
run <<'CMD'
P='one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone twentytwo twentythree'
echo "tenant pro asks for up to 200 tokens: $(chat pro 200 "$P")"; usage
echo "tenant free asks for up to 200 tokens: $(chat free 200 "$P")"; usage; jq -c '.choices[0].finish_reason' body.txt
echo "tenant free asks for 5 tokens: $(chat free 5 "$P")"; usage
CMD

echo "## step 19: the tenant is whatever the client says, until the gateway checks a token (deliberate)"
run <<'CMD'
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "victim, before: $(chat victim)"; remaining
echo "attacker names victim in the header and sends one large request: $(chat victim 150 "$LONGP")"
echo "victim, after: $(chat victim)"
CMD
openssl genrsa -out "$DIR/tenant-key.pem" 2048 2>/dev/null
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
N=$(openssl rsa -in "$DIR/tenant-key.pem" -noout -modulus | sed 's/^Modulus=//' | xxd -r -p | b64url)
kubectl create configmap tenant-jwks -n "$NS_METER" --from-literal=jwks="{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"lab\",\"alg\":\"RS256\",\"use\":\"sig\",\"n\":\"$N\",\"e\":\"AQAB\"}]}" >/dev/null
mkjwt() { local h p s; h=$(printf '{"alg":"RS256","typ":"JWT","kid":"lab"}' | b64url); p=$(printf '{"iss":"https://tenants.lab.invalid","tenant":"%s","exp":%s}' "$1" $(( $(date +%s) + 3600 )) | b64url); s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$DIR/tenant-key.pem" -binary | b64url); printf '%s.%s.%s' "$h" "$p" "$s"; }
manifest tenant-jwt.yaml <<'EOF'
# The gateway verifies the signature, then writes the "tenant" claim into
# x-tenant-id, replacing any value the client sent. recomputeRoute makes the route
# match again after that, so the max_tokens rule sees the verified tenant.
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: {name: tenant-jwt, namespace: p12-18-meter}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: chat}]
  jwt:
    providers:
      - name: lab
        issuer: https://tenants.lab.invalid
        recomputeRoute: true
        claimToHeaders: [{claim: tenant, header: x-tenant-id}]
        localJWKS:
          type: ValueRef
          valueRef: {group: "", kind: ConfigMap, name: tenant-jwks}
EOF
sleep 10
run <<'CMD'
kubectl get securitypolicy tenant-jwt -n p12-18-meter -o jsonpath='{range .status.ancestors[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
echo "no token: $(chat victim)"
echo "the header alone: $(chat free)"
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "a token for mallory, with a header naming bystander, one large request: $(CHAT_AUTH=$(mkjwt mallory) chat bystander 150 "$LONGP")"; usage
echo "bystander's own token afterwards: $(CHAT_AUTH=$(mkjwt bystander) chat bystander 50)"; remaining
P='one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone twentytwo twentythree'
echo "a token for free, asking for 200 tokens: $(CHAT_AUTH=$(mkjwt free) chat anything 200 "$P")"; usage
CMD

echo "## step 20: fallback to a second pool when the primary fails (deliberate: the primary is made to fail)"
run <<'CMD'
served
echo '{"failure-injection-rate":100,"failure-types":["server_error"]}' > fi.json
bpost primary admin/config fi.json >/dev/null
echo "primary failing, 6 requests: $(for i in $(seq 6); do CHAT_AUTH=$(mkjwt fb$i) chat x 20; echo -n ' '; done)"
served
echo '{"failure-injection-rate":0}' > fi.json
bpost primary admin/config fi.json >/dev/null
echo "primary healthy again, 4 requests: $(for i in $(seq 4); do CHAT_AUTH=$(mkjwt ok$i) chat x 20; echo -n ' '; done)"
served
CMD

echo "## step 21: a streamed response is charged when the stream ends"
run <<'CMD'
CHAT_AUTH=$(mkjwt streamer) chat x 20 >/dev/null; echo "before the stream: $(remaining)"
curl -sN localhost:18081/v1/chat/completions -H 'Content-Type: application/json' -H "Authorization: Bearer $(mkjwt streamer)" -d '{"model":"bookstore-sim","stream":true,"max_tokens":40,"messages":[{"role":"user","content":"one two three four five six seven eight nine ten"}]}' | grep -o '"usage":{[^}]*}' | tail -n 1
CHAT_AUTH=$(mkjwt streamer) chat x 20 >/dev/null; echo "after the stream and one more small request: $(remaining)"
CMD

echo "## step 22: what cluster B held, measured, and cleanup"
run <<'CMD'
kubectl get pods -A --no-headers | wc -l
kubectl get pods -A -o json | jq -r '[.items[] | select(.metadata.namespace | test("^(p12-18|redis|envoy)")) | .spec.containers[].resources.requests.memory // "0Mi" | sub("Mi$"; "") | tonumber] | add | "memory requested by the Pods of the lab and its controllers: \(.) Mi"'
footprint "$CB-control-plane"
CMD
for p in $PIDS; do kill "$p" 2>/dev/null; done; PIDS=""
kind delete cluster --name "$CB" >/dev/null 2>&1 && HAVE_B=0
note 'kind get clusters | grep -c p12-18   # both clusters are gone' bash -c 'kind get clusters 2>/dev/null | grep -c p12-18'
echo "done: the exit status says the script reached its end, read the transcript for each step"
