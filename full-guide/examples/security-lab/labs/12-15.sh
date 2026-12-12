#!/usr/bin/env bash
# Lab 12.15, inference routing under load and multi-host serving. Tier A (kind).
#
# Run this ONLY on a machine whose Docker engine is local. It makes two kind
# clusters of its own, one after the other, each with its own kubeconfig file,
# so no cluster of yours is touched, and it deletes both. It needs no GPU, no
# cloud and no image from this repository; it needs docker, curl, jq and tar.
# Heavy: the harness sends it to a 16 GiB runner, but the footprint is meant to
# fit a laptop with about 4.4 GiB free (steps 16 and 23 record it).
#
# Part A (steps 2 to 17), cluster p12-15-route, one node: the 12.06 install
# (pinned Istio as the gateway, the llm-d router's endpoint picker (EPP), an
# InferencePool, three replicas of the vLLM simulator with its prefix cache on),
# then (a) load shedding by priority at saturation, (b) prefix-cache hits per
# replica with the prefix scorer, without it and through a plain Service, (c)
# the picker down under FailOpen and FailClose, (d) two picker replicas under a
# PodDisruptionBudget, and (e) a rolling update of the model servers under
# traffic with the errors counted.
#
# Part B (steps 18 to 23), cluster p12-15-multihost, one control plane and two
# workers: LeaderWorkerSet v1.1.0 from its Helm chart and CPU stubs (the curl
# image running sleep) as groups: group scaling, a member killed and the group
# recreated, a rolling update by group, and exclusive placement.
#
# Namespaces (all restricted): p12-15-istio, -igw, -pool and -client in cluster
# A; lws-system and p12-15-lws in cluster B. Every workload carries the
# baseline of docs/security-first-authoring.md section 1. The EPP chart cannot
# add an emptyDir, so the EPP runs with a read-only root filesystem and no /tmp
# (as in 12.06). lws-system has no NetworkPolicy: the API server calls the
# controller's webhook from an address a policy cannot select by label.
# Cluster-scoped objects live inside the kind clusters and go with them.
# Everything downloaded is pinned and checked against a SHA-256 that the
# project publishes or that its release metadata gives; a mismatch stops the
# script before anything is applied. Images are pinned by digest. etcd runs with
# unsafe-no-fsync: the clusters are disposable and the lab host's disk is slow;
# never set it on a cluster whose data you need. Steps that induce a failure are
# labelled "deliberate". The exit status only says the script reached its end:
# read the transcript to see how each step went.
set +e

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1
CA=p12-15-route CB=p12-15-multihost
NS_ISTIO=p12-15-istio NS_IGW=p12-15-igw NS_POOL=p12-15-pool NS_CLIENT=p12-15-client NS_LWS=p12-15-lws
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for tool in curl jq tar; do command -v "$tool" >/dev/null 2>&1 || { echo "refusing to run: $tool is not installed" >&2; exit 2; }; done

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
kind create cluster --config p12-15-route.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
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
helm install istio-base base-1.32.1.tgz -n p12-15-istio --set defaultRevision=default --set global.istioNamespace=p12-15-istio -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
helm install istiod istiod-1.32.1.tgz -n p12-15-istio --wait --timeout 5m \
  --set global.istioNamespace=p12-15-istio \
  --set global.proxy.image=docker.io/istio/proxyv2@sha256:1fff279f1949f8739496a194dd7ea73745303f6d20d0abff5d7fdb7ce5411384 \
  --set image=docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f \
  --set autoscaleEnabled=false \
  --set seccompProfile.type=RuntimeDefault \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set global.proxy.resources.requests.cpu=50m --set global.proxy.resources.requests.memory=64Mi \
  --set global.proxy.resources.limits.memory=256Mi \
  --set gateways.seccompProfile.type=RuntimeDefault \
  --set meshConfig.rootNamespace=p12-15-istio \
  --set meshConfig.accessLogFile=/dev/stdout \
  --set env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
  --set env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
kubectl wait --for=condition=Accepted gatewayclass/istio --timeout=120s
CMD

echo "## step 4: three simulated model servers with the prefix cache on, under the baseline, behind a default-deny"
label_restricted "$NS_IGW"; label_restricted "$NS_POOL"; label_restricted "$NS_CLIENT"
manifest vllm-sim.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: vllm-sim
  namespace: p12-15-pool
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: vllm-sim
  namespace: p12-15-pool
  labels:
    app: vllm-sim
spec:
  replicas: 3
  selector:
    matchLabels:
      app: vllm-sim
  template:
    metadata:
      labels:
        app: vllm-sim
    spec:
      serviceAccountName: vllm-sim
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          # ghcr.io/llm-d/llm-d-inference-sim:v1.1.0
          image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
          args:
            - --model
            - bookstore-sim
            - --mode
            - echo
            - --port
            - "8000"
            - --max-num-seqs
            - "2"
            - --time-to-first-token
            - 100ms
            - --inter-token-latency
            - 50ms
            - --enable-kvcache
            - --kv-cache-size
            - "60"
          env:
            - name: POD_IP   # the simulator puts it in its KV-event topic
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
          ports:
            - name: http
              containerPort: 8000
          readinessProbe:
            httpGet:
              path: /health
              port: http
            periodSeconds: 2
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
EOF
manifest pool-network-policy.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p12-15-pool
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
# The gateway and the EPP reach the model servers on 8000. The EPP also
# scrapes their metrics there.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-gateway-and-epp-to-model-servers
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      app: vllm-sim
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-igw
        - podSelector:
            matchLabels:
              llm-d-router-gateway: vllm-sim-epp
      ports:
        - port: 8000
          protocol: TCP
---
# Only the gateway calls the EPP, on its ext-proc port.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-gateway-to-epp
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      llm-d-router-gateway: vllm-sim-epp
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-igw
      ports:
        - port: 9002
          protocol: TCP
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p12-15-igw
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
EOF
run <<'CMD'
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=240s
CMD

echo "## step 5: the endpoint picker with the chart's default scorers, an InferencePool and two objectives"
# queue-scorer weight 2, kv-cache-utilization-scorer weight 2 and
# prefix-cache-scorer weight 3 are the chart's default profile. PREFIX= (empty)
# leaves the prefix scorer out. The chart's default EPP requests 8 CPUs and
# 8 GiB, so the values below replace them.
epp_values() { # epp_values PREFIX_WEIGHT REPLICAS HAMODE [FAILURE_MODE]
  cat > "$DIR/epp-values.yaml" <<EOF
provider:
  name: istio
router:
  inferencePool:
    failureMode: ${4:-FailOpen}
  modelServers:
    matchLabels:
      app: vllm-sim
  epp:
    replicas: $2
    haMode: "$3"
$( [ "$2" -gt 1 ] && printf '    deploymentStrategy: {type: RollingUpdate, rollingUpdate: {maxUnavailable: 1, maxSurge: 0}}\n    podDisruptionBudget: {enabled: true, minAvailable: 1}\n' )
    pluginsConfigFile: lab-plugins.yaml
    pluginsCustomConfig:
      lab-plugins.yaml: |
        apiVersion: llm-d.ai/v1
        kind: EndpointPickerConfig
        plugins:
        - type: queue-scorer
        - type: kv-cache-utilization-scorer
$( [ -n "$1" ] && echo '        - type: prefix-cache-scorer' )
        - type: metrics-data-source
          parameters: {scheme: "http", path: "/metrics", insecureSkipVerify: true}
        - type: core-metrics-extractor
        schedulingProfiles:
        - name: default
          plugins:
          - pluginRef: queue-scorer
            weight: 2
          - pluginRef: kv-cache-utilization-scorer
            weight: 2
$( [ -n "$1" ] && printf '          - pluginRef: prefix-cache-scorer\n            weight: %s\n' "$1" )
    flags:
      v: 4
    image:
      tag: v1.1.0@sha256:66cac0fba6de24a582e3cc8b1bd5d4b803da8dbfcb78aec08fb1192faff60940
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        memory: 512Mi
    podSecurityContext:
      runAsNonRoot: true
      runAsUser: 65532
      runAsGroup: 65532
      seccompProfile:
        type: RuntimeDefault
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
EOF
}
epp_install() { epp_values "$@"; (cd "$DIR" && helm upgrade --install vllm-sim llm-d-router-gateway-v1.1.0.tgz -n "$NS_POOL" -f epp-values.yaml --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version) revision \(.version)"'); }
run <<'CMD'
helm pull oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version v1.1.0 2>&1 | tee helm-pull.txt
grep -q 'Digest: sha256:d9d95c9c41c8cc507dfd5f35d6cf969ea64f210f0e494503081de67f3a8e8ec6' helm-pull.txt || { echo 'chart digest mismatch, nothing was installed' >&2; exit 1; }
echo "chart digest matches the pin"
CMD
note 'epp_install 3 1 ""   # helm upgrade --install vllm-sim ... with the three scorers at 2, 2 and 3' epp_install 3 1 ""
manifest inference-objectives.yaml <<'EOF'
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: interactive
  namespace: p12-15-pool
spec:
  priority: 10
  poolRefs:
    - name: vllm-sim
---
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: batch
  namespace: p12-15-pool
spec:
  priority: -1
  poolRefs:
    - name: vllm-sim
EOF
run <<'CMD'
kubectl get pods -n p12-15-pool -l llm-d-router-gateway=vllm-sim-epp
kubectl get inferenceobjective -n p12-15-pool
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
kubectl get deployment vllm-sim-epp -n p12-15-pool -o jsonpath='{.spec.template.spec.containers[0].ports}{"\n"}'
CMD

echo "## step 6: the Gateway, the route, and the port-forwards the lab reads through"
manifest gateway.yaml <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gateway
  namespace: p12-15-igw
spec:
  gatewayClassName: istio
  infrastructure:
    annotations:
      networking.istio.io/service-type: ClusterIP
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-pool
        kinds:
          - group: gateway.networking.k8s.io
            kind: HTTPRoute
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: inference
  namespace: p12-15-pool
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gateway
      namespace: p12-15-igw
      sectionName: http
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: vllm-sim
      timeouts:
        request: 120s
EOF
run <<'CMD'
kubectl wait --for=create deployment/gateway-istio -n p12-15-igw --timeout=120s
kubectl rollout status deployment/gateway-istio -n p12-15-igw --timeout=240s
kubectl get gateway gateway -n p12-15-igw -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
CMD
# The gateway on 18080 and each replica on 18101 to 18103 (a port-forward does
# not pass through the network policy). The replicas are read to count
# requests, queues and cache hits.
kubectl port-forward -n "$NS_IGW" svc/gateway-istio 18080:80 >/dev/null 2>&1 &
PIDS="$PIDS $!"
i=1
for pod in $(kubectl get pods -n "$NS_POOL" -l app=vllm-sim -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | sort); do
  kubectl port-forward -n "$NS_POOL" "pod/$pod" "1810$i:8000" >/dev/null 2>&1 &
  PIDS="$PIDS $!"; i=$((i + 1))
done
wait_for 60 curl -sf localhost:18080/v1/models
wait_for 30 curl -sf localhost:18103/metrics
# Helpers a reader can copy. rep_metric prints one counter of each replica.
rep_metric() { local p; for p in 18101 18102 18103; do printf '%s ' "$(curl -s localhost:$p/metrics | awk -v m="$1" '$1 == m || index($1, m "{") == 1 {s += $NF} END {print s + 0}')"; done; echo; }
rep_waiting() { local p; for p in 18101 18102 18103; do printf '%s ' "$(curl -s localhost:$p/metrics | grep '^vllm:num_requests_waiting' | awk '{print $NF}')"; done; echo; }
idle_all() { ! curl -s localhost:18101/metrics localhost:18102/metrics localhost:18103/metrics | grep -E '^vllm:num_requests_(running|waiting)' | grep -q -v ' 0$'; }
# An authenticated scrape of the picker (a ServiceAccount token, never printed).
epp_metrics() {
  local tok out pf
  tok=$(kubectl create token epp-metrics-reader -n "$NS_POOL" --duration 10m 2>/dev/null)
  kubectl port-forward -n "$NS_POOL" deployment/vllm-sim-epp 19090:9090 >/dev/null 2>&1 & pf=$!
  sleep 3
  out=$(curl -sk -m 10 -H "Authorization: Bearer $tok" https://localhost:19090/metrics)
  [ -n "$out" ] || out=$(curl -s -m 10 -H "Authorization: Bearer $tok" http://localhost:19090/metrics)
  kill "$pf" 2>/dev/null
  printf '%s\n' "$out" | grep -E "$1" | grep -v '^#' | sed -E 's/(model_name|target_model_name|fairness_id|api_surface)="[^"]*",?//g; s/,\}/}/'
}
run <<'CMD'
kubectl create serviceaccount epp-metrics-reader -n p12-15-pool
kubectl create clusterrole p12-15-epp-metrics-reader --verb=get --non-resource-url=/metrics
kubectl create clusterrolebinding p12-15-epp-metrics-reader --clusterrole=p12-15-epp-metrics-reader --serviceaccount=p12-15-pool:epp-metrics-reader
CMD
run <<'CMD'
curl -s localhost:18080/v1/models | jq -c '{object, models: [.data[].id]}'
for h in interactive batch; do curl -s -o /dev/null -w "$h %{http_code}\n" localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H "x-llm-d-inference-objective: $h" -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done
CMD

echo "## step 7: saturation: every replica gets a queue, then batch and interactive requests arrive"
# Each replica runs 2 requests (max-num-seqs) and queues the rest. The default
# saturation detector counts a pool saturated when the average of
# max(queue / 5, kv-cache use / 0.8) over the replicas reaches 1.0. Priority
# below zero is sheddable: refused while the pool is saturated.
run <<'CMD'
LONG=$(printf 'hold %.0s' $(seq 1 100))
for port in 18101 18102 18103; do for n in 1 2 3 4 5 6 7 8 9 10 11 12; do curl -s -o /dev/null -m 120 localhost:$port/v1/chat/completions -H 'Content-Type: application/json' -d "{\"model\":\"bookstore-sim\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"$LONG\"}]}" & done; done
sleep 4
echo "waiting per replica: $(for p in 18101 18102 18103; do curl -s localhost:$p/metrics | grep '^vllm:num_requests_waiting' | awk '{printf "%s ", $NF}'; done)"
echo "batch, 10 requests:"
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done; echo
curl -si localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}' | head -n 12
for i in $(seq 1 10); do curl -s -o /dev/null -m 100 -w '%{http_code} %{time_total}\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: interactive' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}' & done > interactive.codes
wait
echo "interactive, 10 requests, status codes and the slowest answer:"
awk '{c[$1]++; if ($2 > m) m = $2} END {for (k in c) print c[k], "x", k; print "slowest", m "s"}' interactive.codes
CMD
note 'epp-metrics "llm_d_epp_request_(total|error_total)"   # the picker, by priority' epp_metrics 'llm_d_epp_request_(total|error_total)'
wait_for 120 idle_all
run <<'CMD'
for i in 1 2 3; do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done; echo
CMD

echo "## step 8: prefix-cache hits per replica, through the pool with the prefix scorer"
cat > "$DIR/send-prompts.sh" <<'EOF'
# TAG names a set of three system prompts, URL the endpoint. Each prompt (40
# rules, about 580 tokens, 36 cache blocks) is sent 12 times with a different
# question. A replica's cache (60 blocks) holds one prompt, not two.
n=1
while [ $n -le 12 ]; do
  for p in 1 2 3; do
    sys=""; i=1
    while [ $i -le 40 ]; do sys="$sys rule $TAG-$p-$i: answer in one line and cite the catalog."; i=$((i+1)); done
    curl -s -o /dev/null -w '%{http_code} ' "$URL/v1/chat/completions" -H 'Content-Type: application/json' \
      -d "{\"model\":\"bookstore-sim\",\"max_tokens\":4,\"messages\":[{\"role\":\"system\",\"content\":\"$sys\"},{\"role\":\"user\",\"content\":\"question $n\"}]}"
  done
  n=$((n+1))
done
echo
EOF
snap() { { rep_metric 'vllm:prefix_cache_hits_total'; rep_metric 'vllm:prefix_cache_queries_total'; } > "$DIR/snap.txt"; }
delta() { { rep_metric 'vllm:prefix_cache_hits_total'; rep_metric 'vllm:prefix_cache_queries_total'; cat "$DIR/snap.txt"; } | awk 'NR==1{for(i=1;i<=3;i++)h[i]=$i} NR==2{for(i=1;i<=3;i++)q[i]=$i} NR==3{for(i=1;i<=3;i++)h[i]-=$i} NR==4{for(i=1;i<=3;i++){q[i]-=$i; printf "replica-%d  hits %d  queries %d\n", i, h[i], q[i]; H+=h[i]; Q+=q[i]}; printf "total      hits %d  queries %d  (%.0f%%)\n", H, Q, (Q ? 100*H/Q : 0)}'; }
run <<'CMD'
cat send-prompts.sh
CMD
note 'snap   # the three replicas prefix-cache counters, before' snap
run <<'CMD'
TAG=a URL=localhost:18080 sh send-prompts.sh
CMD
note 'delta  # hits and queries per replica since the snapshot' delta
run <<'CMD'
kubectl logs deployment/vllm-sim-epp -n p12-15-pool | jq -r 'select(.body == "Calculated score") | [.plugin, (.endpoint.name | sub("-rank-0$"; "")), .score] | @tsv' | tail -n 9
CMD

echo "## step 9: the same prompts with the prefix scorer left out of the profile"
note 'epp_install "" 1 ""   # the profile keeps queue-scorer and kv-cache-utilization-scorer only' epp_install "" 1 ""
note 'snap' snap
run <<'CMD'
TAG=b URL=localhost:18080 sh send-prompts.sh
CMD
note 'delta' delta

echo "## step 10: the same prompts through a plain Service"
kubectl create serviceaccount client -n "$NS_CLIENT" >/dev/null && echo "serviceaccount client created"
manifest direct-service.yaml <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: vllm-sim-direct
  namespace: p12-15-pool
spec:
  selector:
    app: vllm-sim
  ports:
    - port: 8000
---
# The client's namespace may reach the model servers on 8000, and nothing else.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-to-model-servers
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      app: vllm-sim
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-client
      ports:
        - port: 8000
---
# The client has no ingress, and egress to the model servers and DNS only.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress
  namespace: p12-15-client
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-pool
      ports:
        - port: 8000
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p12-15-client
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      # docker.io/curlimages/curl:8.16.0
      image: docker.io/curlimages/curl@sha256:463eaf6072688fe96ac64fa623fe73e1dbe25d8ad6c34404a669ad3ce1f104b6
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
EOF
run <<'CMD'
kubectl wait --for=condition=Ready pod/client -n p12-15-client --timeout=120s
CMD
note 'snap' snap
run <<'CMD'
kubectl exec -i -n p12-15-client client -- env TAG=c URL=http://vllm-sim-direct.p12-15-pool:8000 sh -s < send-prompts.sh
CMD
note 'delta' delta

echo "## step 11: the picker scaled to zero, under FailOpen and then FailClose (deliberate)"
note 'epp_install 3 1 ""   # the three scorers again' epp_install 3 1 ""
ask() { curl -s -o /dev/null -m 15 -w '%{http_code} in %{time_total}s\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; }
# What the gateway was told: the failure mode on Istio's shadow Service for the
# pool, and the failure_mode_allow settings in the gateway's Envoy.
failure_mode() {
  kubectl get svc -n "$NS_POOL" -l istio.io/inferencepool-name -o jsonpath='{.items[0].metadata.labels.istio\.io/inferencepool-extension-failure-mode}{"\n"}'
  kubectl port-forward -n "$NS_IGW" deployment/gateway-istio 15000:15000 >/dev/null 2>&1 & local pf=$!
  sleep 2; curl -s localhost:15000/config_dump | jq -c '[.. | objects | select(has("overrides")) | .overrides | {failure_mode_allow, grpc: (.grpc_service.envoy_grpc.cluster_name // "?")}] | unique'
  curl -s localhost:15000/stats | grep 'ext_proc' | grep -v ': 0$' | sed -E 's/^[^ ]*ext_proc\./ext_proc./' | sort -u | head -n 8; kill "$pf" 2>/dev/null
}
run <<'CMD'
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
kubectl scale deployment/vllm-sim-epp -n p12-15-pool --replicas=0
kubectl wait --for=delete pod -l llm-d-router-gateway=vllm-sim-epp -n p12-15-pool --timeout=120s
sleep 5
echo "failureMode FailOpen, the picker down, 6 requests:"
for i in $(seq 1 6); do ask; done
CMD
note 'failure-mode   # the label on the pool service, and failure_mode_allow in the gateway' failure_mode
run <<'CMD'
kubectl patch inferencepool vllm-sim -n p12-15-pool --type merge -p '{"spec":{"endpointPickerRef":{"failureMode":"FailClose"}}}'
sleep 10
echo "failureMode FailClose, the picker down, 6 requests:"
for i in $(seq 1 6); do ask; done
CMD
note 'failure-mode' failure_mode
# The gateway still allows failure. Istio keeps the mode in a label on its own
# Service for the pool, so restart istiod and read both again.
run <<'CMD'
kubectl rollout restart deployment/istiod -n p12-15-istio
kubectl rollout status deployment/istiod -n p12-15-istio --timeout=240s
sleep 15
CMD
note 'failure-mode   # after istiod restarted' failure_mode
run <<'CMD'
echo "failureMode FailClose, the picker down, istiod restarted, 6 requests:"
for i in $(seq 1 6); do ask; done
kubectl scale deployment/vllm-sim-epp -n p12-15-pool --replicas=1
kubectl rollout status deployment/vllm-sim-epp -n p12-15-pool --timeout=120s
sleep 5
echo "FailClose, the picker back:"
for i in 1 2 3; do ask; done
CMD
note 'epp_install 3 1 "" FailOpen   # back to the default, the picker back' epp_install 3 1 "" FailOpen

echo "## step 12: two picker replicas and a PodDisruptionBudget, leader-elected (the default)"
# Traffic helpers: three loops send requests through the gateway until stopped.
traffic_start() { # traffic_start FILE [MAX_TOKENS]
  rm -f "${DIR:?}/$1"; touch "$DIR/traffic.on"; TP=""
  for _ in 1 2 3; do
    ( while [ -e "$DIR/traffic.on" ]; do curl -s -o /dev/null -m 30 -w '%{http_code} %{time_total}\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d "{\"model\":\"bookstore-sim\",\"max_tokens\":${2:-20},\"messages\":[{\"role\":\"user\",\"content\":\"Recommend a book.\"}]}" >> "$DIR/$1"; sleep 0.2; done ) &
    TP="$TP $!"; PIDS="$PIDS $!"
  done
}
traffic_stop() { rm -f "${DIR:?}/traffic.on"; wait $TP 2>/dev/null; awk '{c[$1]++; n++; if ($2 > m) m = $2} END {printf "%d requests, slowest %ss\n", n, m; for (k in c) print c[k], "x", k}' "$DIR/$1"; }
# The pickers that are not terminating, the Lease holder, and one eviction.
epp_pods() { kubectl get pods -n "$NS_POOL" -l llm-d-router-gateway=vllm-sim-epp -o json | jq -r '.items[] | select(.metadata.deletionTimestamp | not) | "\(.metadata.name)  ready=\(.status.containerStatuses[0].ready)"'; }
epp_is() { kubectl get pods -n "$NS_POOL" -l llm-d-router-gateway=vllm-sim-epp -o json | jq -e --argjson p "$1" --argjson r "$2" '[.items[] | select(.metadata.deletionTimestamp | not)] | (length == $p) and (([.[] | select(.status.containerStatuses[0].ready)] | length) == $r)'; }
epp_leader() { kubectl get lease -n "$NS_POOL" -o jsonpath='{.items[0].spec.holderIdentity}' | cut -d_ -f1; }
evict() { jq -n --arg n "$1" --arg ns "$NS_POOL" '{apiVersion:"policy/v1",kind:"Eviction",metadata:{name:$n,namespace:$ns}}' | kubectl create --raw "/api/v1/namespaces/$NS_POOL/pods/$1/eviction" -f - 2>&1 | head -n 3; echo; }
failover() { # delete the leader at once and time the standby taking the Lease
  local old t0=$SECONDS; old=$(epp_leader)
  kubectl delete pod "$old" -n "$NS_POOL" --wait=false --grace-period=0 --force >/dev/null 2>&1
  until [ -n "$(epp_leader)" ] && [ "$(epp_leader)" != "$old" ]; do sleep 1; [ $((SECONDS - t0)) -gt 90 ] && break; done
  echo "the leader was deleted; another pod held the Lease after $((SECONDS - t0)) seconds"
}
note 'epp_install 3 2 ""   # replicas 2, minAvailable 1, haMode left to the chart' epp_install 3 2 ""
wait_for 120 epp_is 2 1
note 'epp-pods' epp_pods
run <<'CMD'
kubectl get pdb -n p12-15-pool
kubectl get lease -n p12-15-pool
CMD
echo '$ evict "$(epp_leader)"   # deliberate: evict the leader while the standby is not Ready'
evict "$(epp_leader)"
note 'traffic_start leader-kill.codes 20' traffic_start leader-kill.codes 20
sleep 6
note 'failover   # deliberate: the leader deleted at once, under traffic' failover
sleep 6
note 'traffic_stop leader-kill.codes' traffic_stop leader-kill.codes
wait_for 120 epp_is 2 1

echo "## step 13: the same, all-active"
note 'epp_install 3 2 all-active' epp_install 3 2 all-active
wait_for 120 epp_is 2 2
note 'epp-pods' epp_pods
run <<'CMD'
kubectl get pdb -n p12-15-pool
CMD
echo '$ evict "$(epp_pods | head -n 1 | cut -d" " -f1)"   # one of two Ready pods'
evict "$(epp_pods | head -n 1 | cut -d' ' -f1)"
wait_for 120 epp_is 2 2
note 'traffic_start all-active.codes 20' traffic_start all-active.codes 20
sleep 6
echo '$ kubectl delete pod ... --grace-period=0 --force   # deliberate: one of two pickers deleted at once, under traffic'
kubectl delete pod "$(epp_pods | head -n 1 | cut -d' ' -f1)" -n "$NS_POOL" --wait=false --grace-period=0 --force 2>&1 | tail -n 1
sleep 20
note 'traffic_stop all-active.codes' traffic_stop all-active.codes
wait_for 120 epp_is 2 2

echo "## step 14: a rolling update of the model servers under traffic"
note 'traffic_start restart.codes 60   # about 3 seconds per request' traffic_start restart.codes 60
run <<'CMD'
sleep 4
kubectl rollout restart deployment/vllm-sim -n p12-15-pool
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=240s | tail -n 1
sleep 4
CMD
note 'traffic_stop restart.codes   # default surge and unavailable, no preStop hook' traffic_stop restart.codes

echo "## step 15: one model server deleted at once under traffic (deliberate)"
note 'traffic_start delete.codes 60' traffic_start delete.codes 60
run <<'CMD'
sleep 6
kubectl delete -n p12-15-pool "$(kubectl get pods -n p12-15-pool -l app=vllm-sim -o name | head -n 1)" --grace-period=0 --force 2>&1 | tail -n 1
sleep 20
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=120s | tail -n 1
sleep 4
CMD
note 'traffic_stop delete.codes' traffic_stop delete.codes
run <<'CMD'
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
CMD

echo "## step 16: what cluster A held, measured"
note 'footprint   # docker stats of the node, and the host memory pressure' footprint "$CA-control-plane"
run <<'CMD'
kubectl get pods -A --no-headers | wc -l
kubectl describe node | grep -A7 'Allocated resources'
CMD

echo "## step 17: cluster A deleted"
run <<'CMD'
kind delete cluster --name p12-15-route
CMD
HAVE_A=0; PIDS=""

echo "## step 18: cluster B, one control plane and two workers, and LeaderWorkerSet v1.1.0 from its chart"
make_cluster "$CB" 2
HAVE_B=1
run <<'CMD'
kind create cluster --config p12-15-multihost.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kubectl get nodes -o custom-columns=NAME:.metadata.name,ROLES:.metadata.labels.node-role\\.kubernetes\\.io/control-plane,TAINTS:.spec.taints[*].key
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
label_restricted lws-system; label_restricted "$NS_LWS"
run <<'CMD'
curl -fsSL --retry 5 --retry-all-errors -o lws-chart-v1.1.0.tgz https://github.com/kubernetes-sigs/lws/releases/download/v1.1.0/lws-chart-v1.1.0.tgz
echo '27a93c618abc3ef97d025156e2a55d6553bb37551bce1704a27157052c488887  lws-chart-v1.1.0.tgz' | sha256sum -c - || { echo 'checksum mismatch, nothing was installed' >&2; exit 1; }
helm install lws lws-chart-v1.1.0.tgz -n lws-system --wait --timeout 5m \
  --set replicaCount=1 --set pdb.enabled=false \
  --set image.manager.digest=sha256:b16852b549d4aecb2fdb51489def4f2e7fdd8228c75d637f854bdb172bb767ee \
  --set resources.requests.cpu=100m --set resources.requests.memory=128Mi -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
kubectl get pods -n lws-system
kubectl get crd leaderworkersets.leaderworkerset.x-k8s.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
CMD

echo "## step 19: a group of three Pods is one replica; two replicas, exclusive placement per node"
manifest lws-stub.yaml <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: stub
  namespace: p12-15-lws
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p12-15-lws
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: leaderworkerset.x-k8s.io/v1
kind: LeaderWorkerSet
metadata:
  name: stub
  namespace: p12-15-lws
spec:
  replicas: 2
  placementPolicy:
    type: ExclusiveTopology
    topology: kubernetes.io/hostname
  rolloutStrategy:
    type: RollingUpdate
    rollingUpdateConfiguration:
      maxUnavailable: 1
      maxSurge: 0
  leaderWorkerTemplate:
    size: 3
    restartPolicy: RecreateGroupOnPodRestart
    workerTemplate:
      metadata:
        labels:
          app: stub
      spec:
        serviceAccountName: stub
        terminationGracePeriodSeconds: 2
        automountServiceAccountToken: false
        securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
        containers:
          - name: stub
            # docker.io/curlimages/curl:8.16.0, a stand-in for a model-server shard
            image: docker.io/curlimages/curl@sha256:463eaf6072688fe96ac64fa623fe73e1dbe25d8ad6c34404a669ad3ce1f104b6
            command: ["sleep", "3600"]
            env: [{name: MODEL_REV, value: v1}]
            readinessProbe: {exec: {command: ["true"]}, initialDelaySeconds: 12, periodSeconds: 3}
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
            resources:
              requests: {cpu: 10m, memory: 8Mi}
              limits: {memory: 16Mi}
            volumeMounts: [{name: tmp, mountPath: /tmp}]
        volumes: [{name: tmp, emptyDir: {}}]
EOF
lws_pods() { kubectl get pods -n "$NS_LWS" -l leaderworkerset.sigs.k8s.io/name="${1:-stub}" --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,GROUP:.metadata.labels.leaderworkerset\.sigs\.k8s\.io/group-index,WORKER:.metadata.labels.leaderworkerset\.sigs\.k8s\.io/worker-index,NODE:.spec.nodeName,READY:.status.containerStatuses[0].ready'; }
lws_uids() { kubectl get pods -n "$NS_LWS" -l leaderworkerset.sigs.k8s.io/name=stub --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,UID:.metadata.uid,AGE:.metadata.creationTimestamp' | sed -E 's/(UID +)|([0-9a-f]{8})-[0-9a-f-]{27}/\1\2/'; }
lws_ready() { [ "$(kubectl get pods -n "$NS_LWS" -l leaderworkerset.sigs.k8s.io/name=stub -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true)" = "$1" ]; }
wait_for 180 lws_ready 6
note 'lws-pods   # six Pods, three per group, each group on its own node' lws_pods
run <<'CMD'
kubectl get leaderworkerset stub -n p12-15-lws
kubectl get statefulset,svc -n p12-15-lws
kubectl get pod stub-0-1 -n p12-15-lws -o jsonpath='{range .spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}'
kubectl get pod stub-0 -n p12-15-lws -o jsonpath='{.metadata.labels}{"\n"}' | jq -c 'with_entries(select(.key | startswith("leaderworkerset")))'
CMD

echo "## step 20: scaling by group, and the third group has no node to itself (deliberate)"
run <<'CMD'
kubectl scale leaderworkerset stub -n p12-15-lws --replicas=3
sleep 15
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --sort-by=.metadata.name
kubectl get events -n p12-15-lws --field-selector reason=FailedScheduling -o jsonpath='{.items[0].involvedObject.name}: {.items[0].message}{"\n"}'
CMD
run <<'CMD'
kubectl scale leaderworkerset stub -n p12-15-lws --replicas=2
sleep 10
kubectl get leaderworkerset stub -n p12-15-lws
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --no-headers | wc -l
CMD

echo "## step 21: one member killed, and the whole group is recreated (deliberate)"
note 'lws-uids   # before: the first eight characters of each Pod UID' lws_uids
group0_uids() { kubectl get pods -n "$NS_LWS" -l leaderworkerset.sigs.k8s.io/name=stub,leaderworkerset.sigs.k8s.io/group-index=0 -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}'; }
group0_new() { ! group0_uids | grep -qxFf "$DIR/group0.uids"; }
group0_uids > "$DIR/group0.uids"
run <<'CMD'
kubectl delete pod stub-0-2 -n p12-15-lws --wait=false
sleep 3
kubectl get events -n p12-15-lws -o json | jq -r '.items[] | select((.reportingComponent // .source.component // "") | test("kubelet|scheduler|statefulset-controller") | not) | "\(.reason)  \(.involvedObject.name)  \(.message)"' | sort -u | head -n 8
CMD
wait_for 120 group0_new
wait_for 180 lws_ready 6
note 'lws-uids   # after: group 0 has new UIDs, group 1 has the old ones' lws_uids

echo "## step 22: a rolling update by group"
run <<'CMD'
kubectl get leaderworkerset stub -n p12-15-lws -o jsonpath='{.spec.rolloutStrategy}{"\n"}'
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub,leaderworkerset.sigs.k8s.io/worker-index=0 -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.leaderworkerset\.sigs\.k8s\.io/template-revision-hash}{"\n"}{end}'
CMD
run <<'CMD'
kubectl patch leaderworkerset stub -n p12-15-lws --type json -p '[{"op":"replace","path":"/spec/leaderWorkerTemplate/workerTemplate/spec/containers/0/env/0/value","value":"v2"}]'
for i in $(seq 1 40); do
  printf '%s  ' "$(date +%T)"
  kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub,leaderworkerset.sigs.k8s.io/worker-index=0 --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.leaderworkerset\.sigs\.k8s\.io/template-revision-hash}/{.status.containerStatuses[0].ready}{"  "}{end}'
  echo "  pods: $(kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --no-headers | wc -l)"
  [ "$(kubectl get leaderworkerset stub -n p12-15-lws -o jsonpath='{.status.updatedReplicas}/{.status.readyReplicas}')" = "2/2" ] && break
  sleep 3
done
kubectl get leaderworkerset stub -n p12-15-lws
kubectl get pod stub-0-1 stub-1-1 -n p12-15-lws -o jsonpath='{range .items[*]}{.metadata.name}{" MODEL_REV="}{.spec.containers[0].env[?(@.name=="MODEL_REV")].value}{"\n"}{end}'
CMD
note 'lws-pods   # after the update: still one group per node' lws_pods

echo "## step 23: what cluster B held, measured, and cleanup"
note 'footprint' footprint "$CB-control-plane" "$CB-worker" "$CB-worker2"
run <<'CMD'
kind delete cluster --name p12-15-multihost
CMD
HAVE_B=0
echo "the lab ran for $((SECONDS / 60)) minutes"
