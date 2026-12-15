#!/usr/bin/env bash
# Chapter 12.11: the device plugin API from the inside, and operating a DRA driver. Tier A (kind).
#
# What it shows. Part A, with a fake device plugin built from examples/security-lab/fake-device-plugin
# (Go, in a pinned golang image): it registers example.com/gpu with the kubelet, the node reports
# capacity and allocatable, a Pod receives two devices, the kubelet's pod-resources API lists them,
# the extended-resource model refuses a fraction and counts only integers, one device goes Unhealthy
# (allocatable falls, capacity does not), and the plugin disappears: a Pod bound to the node by name
# is refused at the kubelet's admission. Part B, with the kubernetes-sigs dra-example-driver v0.5.0:
# the feature gates this cluster reports, the kubelet plugin's registration, a ResourceClaim's
# status and reservedFor through a Pod's life, ResourceSlices while the driver Pod is deleted,
# removed and rolled, a Pod stuck Terminating while the driver is away and a claim after a
# force delete, admin access, device taints (DeviceTaintRule: None, NoSchedule, NoExecute),
# partitionable devices and consumable capacity, and the pod-resources API for a DRA Pod.
# The extended-resource-name path and the first claim walk-through are in lab 12-02 (12-02-dra.sh).
#
# What it creates. A kind cluster of its own, p12-11-dp (one control-plane node, one worker, its own
# kubeconfig file), so no cluster of yours is touched; it refuses to run if the name exists and it
# checks that the kubectl context starts with kind-. Namespaces: p12-11-plugin (the fake plugin and
# the pod-resources reader: enforce privileged, because both mount kubelet directories from the
# host and the plugin runs as root; audit and warn restricted), p12-11-dra-driver (the example
# driver's kubelet plugin: enforce privileged for the same reason), and p12-11-work, p12-11-dra
# and p12-11-admin (restricted, with a ServiceAccount, no token mounted, and a default-deny
# NetworkPolicy). p12-11-admin also carries resource.kubernetes.io/admin-access=true, the label the
# API server requires before it accepts adminAccess. Cluster-scoped: one DeviceTaintRule, deleted in
# step 13. Workloads carry the authoring spec's section 1 baseline. The cluster, the built image and the
# work directory are removed at the end, and again on exit. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab clusters are disposable and the lab host's disk
# is slow, so the fsync is skipped. Never set it on a cluster whose data you need. The Pod Security
# default is the one of examples/security-lab/kind/. The node image is Kubernetes v1.37.0.
#
# Tools and pins. kind, kubectl and helm are downloaded at a pinned release and checked against the
# SHA-256 the project publishes. The Go build (a pinned golang image, modules checked against go.sum)
# and the images are pinned by digest. The driver chart is pulled by its OCI digest.
#
# It needs a local Docker engine: it builds an image, loads it into the nodes and runs docker exec on
# them, so it refuses a remote engine. Run it with bash; the file is not marked executable.
# The steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CHART=oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver
CHART_DIGEST=sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417 # chart 0.5.0
DRIVER_IMAGE_TAG='v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f'
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
IMG=p12-11/fakegpu:lab
C=p12-11-dp NSP=p12-11-plugin NSD=p12-11-dra-driver NSW=p12-11-work NS=p12-11-dra NSA=p12-11-admin
D=gpu.example.com
W=$C-worker

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
SRC="$REPO/full-guide/examples/security-lab/fake-device-plugin"
[ -f "$PSA" ] && [ -f "$SRC/main.go" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH" KUBECONFIG="$work/kubeconfig" HELM_CONFIG_HOME="$work/helm/config" HELM_CACHE_HOME="$work/helm/cache" HELM_DATA_HOME="$work/helm/data"
CREATED=
cleanup() {
  [ -n "$CREATED" ] && kind delete cluster --name "$C" >/dev/null 2>&1
  docker rmi "$IMG" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file with the pin and the pin
# with the checksum the project publishes (the first field of the first line).
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(curl -fsSL --retry 3 "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# A restricted workload Pod. Environment: LIM (an extra limit, as "name: n"), CCL (a claim name for the
# container), PCL (a pod-level resourceClaims entry, as a YAML flow mapping), NODE (spec.nodeName).
wpod() { # NAME NAMESPACE
cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $2
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
${NODE:+  nodeName: $NODE}
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BUSYBOX # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(FAKE_GPU|GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 32Mi
${LIM:+          $LIM}
${CCL:+        claims:
          - name: $CCL}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
${PCL:+  resourceClaims:
    - $PCL}
YAML
}
# A restricted namespace with its ServiceAccount and a default-deny NetworkPolicy. EXTRA adds a label.
ns_yaml() { # NAME [EXTRA_LABEL]
cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
${2:+    $2}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: $1}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $1}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
YAML
}
# A ResourceClaim or ResourceClaimTemplate for one device of class $D. $3 adds lines under "exactly".
claim_yaml() { # NAME NAMESPACE [EXTRA]
cat <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: $1, namespace: $2}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: $D
${3}
YAML
}
tmpl_yaml() { # NAME NAMESPACE [EXTRA]
cat <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: $1, namespace: $2}
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: $D
${3}
YAML
}
alloc_is() { local v; v=$(kubectl get node "$W" -o jsonpath='{.status.allocatable.example\.com/gpu}' 2>/dev/null); [ "${v:-0}" = "$1" ]; }
have_slices() { [ -n "$(kubectl get resourceslices -o name 2>/dev/null)" ]; }
has_msg() { [ -n "$(kubectl get devicetaintrule p12-11-maintenance -o jsonpath='{.status.conditions[0].message}' 2>/dev/null)" ]; }
phase_is() { [ "$(kubectl get pod "$2" -n "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "$3" ]; }
pod_gone() { ! kubectl get pod "$2" -n "$1" >/dev/null 2>&1; }

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz --strip-components=1 -C bin "$os-$arch/helm" && chmod +x bin/kind bin/kubectl bin/helm || exit 2
kind get clusters 2>/dev/null | grep -qx "$C" && { echo "refusing to run: a kind cluster named $C already exists; delete it first" >&2; exit 2; }
CREATED=1
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## step 2: a kind cluster of its own, one control plane and one worker, Pod Security restricted by default'
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $C
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $PSA, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >create.log 2>&1 || { tail -8 create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo
run <<'CMD'
kubectl get nodes
CMD
run <<'CMD'
kubectl get --raw /metrics | grep -E '^kubernetes_feature_enabled\{name="(DynamicResourceAllocation|DRAAdminAccess|DRADeviceTaints|DRADeviceTaintRules|DRAExtendedResource|DRAPartitionableDevices|DRAConsumableCapacity|DRAResourceClaimDeviceStatus|DRAWorkloadResourceClaims|ResourceHealthStatus|KubeletPodResourcesGet|KubeletPodResourcesDynamicResources)"' | sed 's/kubernetes_feature_enabled//' | sort
CMD

echo '## step 3: build the fake device plugin and load it into the nodes'
run <<'CMD'
docker build -q -t "$IMG" "$SRC" && docker save "$IMG" -o fakegpu.tar && kind load image-archive fakegpu.tar --name "$C"
CMD

echo '## part A: the device plugin API'
echo '## step 4: the plugin registers example.com/gpu and the node reports it'
cat >plugin.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: fake-gpu, namespace: $NSP}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NSP}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: fake-gpu, namespace: $NSP}
spec:
  selector:
    matchLabels: {app: fake-gpu}
  template:
    metadata:
      labels: {app: fake-gpu}
    spec:
      serviceAccountName: fake-gpu
      automountServiceAccountToken: false
      securityContext:
        runAsUser: 0
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: plugin
          image: $IMG
          imagePullPolicy: Never
          args: [plugin, -resource=example.com/gpu, -count=4]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: device-plugins, mountPath: /var/lib/kubelet/device-plugins}
      volumes:
        - name: device-plugins
          hostPath: {path: /var/lib/kubelet/device-plugins, type: Directory}
YAML
cat >podres.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: podres, namespace: $NSP}
spec:
  backoffLimit: 0
  template:
    spec:
      serviceAccountName: fake-gpu
      automountServiceAccountToken: false
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: $W}
      securityContext:
        runAsUser: 0
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: podres
          image: $IMG
          imagePullPolicy: Never
          args: [podres]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: pod-resources, mountPath: /var/lib/kubelet/pod-resources}
      volumes:
        - name: pod-resources
          hostPath: {path: /var/lib/kubelet/pod-resources, type: Directory}
YAML
run <<'CMD'
kubectl create namespace p12-11-plugin && kubectl label namespace p12-11-plugin \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
CMD
run <<'CMD'
cat plugin.yaml
kubectl apply -f plugin.yaml
CMD
run <<'CMD'
kubectl -n "$NSP" rollout status ds/fake-gpu --timeout=120s
kubectl -n "$NSP" logs ds/fake-gpu
CMD
run <<'CMD'
docker exec "$W" ls -l /var/lib/kubelet/device-plugins
CMD
wait_until 60 alloc_is 4
run <<'CMD'
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
CMD
kubectl apply -f - >/dev/null <<YAML
$(ns_yaml "$NSW")
YAML

echo '## step 5: a Pod asks for two devices; Allocate runs and the kubelet reports the assignment'
LIM='example.com/gpu: 2' wpod gpu-pod "$NSW" >pod.yaml
run <<'CMD'
cat pod.yaml
kubectl apply -f pod.yaml
kubectl wait pod/gpu-pod -n "$NSW" --for=condition=Ready --timeout=120s
CMD
run <<'CMD'
kubectl logs gpu-pod -n "$NSW"
kubectl -n "$NSP" logs ds/fake-gpu | grep Allocate
CMD
run <<'CMD'
kubectl describe node "$W" | grep -E 'example.com/gpu'
CMD
# The pod-resources reader is a Job in the plugin namespace: the socket sits in a root-only directory of the
# node, so it needs a hostPath and root, which restricted refuses.
run <<'CMD'
kubectl apply -f podres.yaml && kubectl -n "$NSP" wait --for=condition=complete job/podres --timeout=90s
kubectl -n "$NSP" logs job/podres | jq -c '.list.podResources[] | select(.name == "gpu-pod") | {name, namespace, containers: [.containers[] | {name, devices}]}'
kubectl -n "$NSP" logs job/podres | jq -c '.allocatable.devices'
CMD

echo '## step 6: what the model cannot say: a fraction is refused, and the scheduler counts integers'
echo '## step 6 (deliberate): half a device is refused by the API server'
LIM='example.com/gpu: 500m' wpod half "$NSW" >half.yaml
run <<'CMD'
kubectl apply --dry-run=server -f half.yaml
CMD
echo '## step 6 (deliberate): three devices are asked for and two are free, so the Pod stays Pending'
LIM='example.com/gpu: 3' wpod gpu-big "$NSW" >big.yaml
run <<'CMD'
kubectl apply -f big.yaml
kubectl wait pod/gpu-big -n "$NSW" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NSW" --field-selector involvedObject.name=gpu-big,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
CMD

echo '## step 7: one device goes Unhealthy: allocatable falls, capacity does not'
run <<'CMD'
docker exec "$W" sh -c 'echo gpu-3 > /var/lib/kubelet/device-plugins/fake-gpu.unhealthy'
CMD
wait_until 60 alloc_is 3
run <<'CMD'
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
kubectl -n "$NSP" logs ds/fake-gpu | grep 'ListAndWatch: sent' | tail -n 2
kubectl get pod gpu-pod -n "$NSW" -o jsonpath='{.status.phase}{"\n"}'
CMD
run <<'CMD'
docker exec "$W" rm /var/lib/kubelet/device-plugins/fake-gpu.unhealthy
CMD
wait_until 60 alloc_is 4

echo '## step 8: the plugin disappears'
run <<'CMD'
kubectl delete pod gpu-big -n "$NSW" --wait=false
CMD
run <<'CMD'
kubectl -n "$NSP" delete daemonset fake-gpu --wait=true
CMD
wait_until 90 alloc_is 0
run <<'CMD'
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
docker exec "$W" ls /var/lib/kubelet/device-plugins
kubectl get pod gpu-pod -n "$NSW" -o jsonpath='{.status.phase}{"\n"}'
CMD
echo '## step 8 (deliberate): a Pod named onto the node, which skips the scheduler, meets the kubelet alone'
NODE=$W LIM='example.com/gpu: 1' wpod gpu-orphan "$NSW" >orphan.yaml
run <<'CMD'
kubectl apply -f orphan.yaml
kubectl wait pod/gpu-orphan -n "$NSW" --for=jsonpath='{.status.phase}'=Failed --timeout=60s
kubectl get pod gpu-orphan -n "$NSW" -o json | jq '.status | {phase, reason, message}'
CMD
LIM='example.com/gpu: 1' wpod gpu-late "$NSW" >late.yaml
run <<'CMD'
kubectl apply -f late.yaml
kubectl wait pod/gpu-late -n "$NSW" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NSW" --field-selector involvedObject.name=gpu-late,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
CMD
echo '## step 8: the plugin comes back and the waiting Pod runs'
run <<'CMD'
kubectl apply -f plugin.yaml >/dev/null && kubectl -n "$NSP" rollout status ds/fake-gpu --timeout=120s
kubectl wait pod/gpu-late -n "$NSW" --for=condition=Ready --timeout=120s
kubectl get pods -n "$NSW" --no-headers | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
kubectl delete pod gpu-pod gpu-late gpu-orphan -n "$NSW" --wait=false
CMD

echo '## part B: operating a DRA driver'
echo '## step 9: the driver installs and registers with the kubelet'
kubectl apply -f - >/dev/null <<YAML
$(ns_yaml "$NS")
---
$(ns_yaml "$NSA" 'resource.kubernetes.io/admin-access: "true"')
YAML
run <<'CMD'
kubectl create namespace p12-11-dra-driver && kubectl label namespace p12-11-dra-driver \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
CMD
run <<'CMD'
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" \
  --set image.tag="$DRIVER_IMAGE_TAG" --set kubeletPlugin.numDevices=2 \
  --set kubeletPlugin.containers.plugin.securityContext.privileged=false \
  --set kubeletPlugin.containers.plugin.securityContext.allowPrivilegeEscalation=false \
  --set 'kubeletPlugin.containers.plugin.securityContext.capabilities.drop={ALL}' \
  --set kubeletPlugin.podSecurityContext.seccompProfile.type=RuntimeDefault \
  --wait --timeout 300s 2>&1 | grep -E '^(NAME|STATUS|REVISION|Error)'
CMD
kubectl -n "$NSD" rollout status ds/dra-example-driver-kubeletplugin --timeout=300s >/dev/null 2>&1
run <<'CMD'
kubectl get pods -n "$NSD" -o wide --no-headers | awk '{print $1, $2, $3, $7}'
docker exec "$W" ls /var/lib/kubelet/plugins_registry /var/lib/kubelet/plugins/$D
docker exec "$W" journalctl -u kubelet --no-pager | grep -E 'gpu.example.com' | grep -iE 'regist' | cut -c1-200 | tail -n 3
CMD
wait_until 60 have_slices
run <<'CMD'
kubectl get resourceslices -o json | jq -c '.items[] | {driver: .spec.driver, node: .spec.nodeName, pool: .spec.pool.name, generation: .spec.pool.generation, slices: .spec.pool.resourceSliceCount, devices: [.spec.devices[].name]}'
CMD

echo "## step 10: a claim's status through a Pod's life"
claimstate() { kubectl get resourceclaim "$1" -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), devices: [.status.allocation.devices.results[]?.device], reservedFor: [.status.reservedFor[]? | .resource + "/" + .name]}'; }
claim_yaml one-gpu "$NS" >claim.yaml
CCL=gpu PCL='{name: gpu, resourceClaimName: one-gpu}' wpod claim-pod "$NS" >claim-pod.yaml
run <<'CMD'
cat claim.yaml
kubectl apply -f claim.yaml
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq -c '{status: .status}'
CMD
run <<'CMD'
kubectl apply -f claim-pod.yaml && kubectl wait pod/claim-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq '.status'
kubectl logs claim-pod -n "$NS"
CMD
run <<'CMD'
TIMEFORMAT='the delete took %Rs'; time kubectl delete pod claim-pod -n "$NS" --wait=true
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: .status.reservedFor}'
CMD
run <<'CMD'
kubectl delete resourceclaim one-gpu -n "$NS" --wait=true
CMD

echo '## step 11: the driver goes away: slices stay, a new Pod cannot start, and a delete blocks on the node'
OFF='{"spec":{"template":{"spec":{"nodeSelector":{"p12-11/driver":"off"}}}}}'
claim_yaml held-gpu "$NS" >held.yaml
CCL=gpu PCL='{name: gpu, resourceClaimName: held-gpu}' wpod held-pod "$NS" >held-pod.yaml
run <<'CMD'
kubectl apply -f held.yaml -f held-pod.yaml && kubectl wait pod/held-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl patch daemonset dra-example-driver-kubeletplugin -n "$NSD" -p "$OFF"
CMD
wait_until 90 pod_gone "$NSD" "$(kubectl get pods -n "$NSD" -o name 2>/dev/null | head -n 1 | cut -d/ -f2)"
run <<'CMD'
kubectl get pods -n "$NSD" --no-headers | wc -l
kubectl get resourceslices -o json | jq -c '.items | map({pool: .spec.pool.name, generation: .spec.pool.generation, devices: (.spec.devices | length)})'
CMD
echo '## step 11 (deliberate): delete the running Pod while no driver can unprepare its claim'
run <<'CMD'
kubectl delete pod held-pod -n "$NS" --wait=false
kubectl wait --for=delete pod/held-pod -n "$NS" --timeout=45s
kubectl get pod held-pod -n "$NS" -o json | jq -c '{phase: .status.phase, deletionTimestamp: (.metadata.deletionTimestamp != null)}'
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
CMD
run <<'CMD'
kubectl delete pod held-pod -n "$NS" --force --grace-period=0
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
CMD
echo '## step 11: the driver returns'
run <<'CMD'
kubectl patch daemonset dra-example-driver-kubeletplugin -n "$NSD" --type=json -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector/p12-11~1driver"}]'
kubectl -n "$NSD" rollout status ds/dra-example-driver-kubeletplugin --timeout=120s
CMD
sleep 5
run <<'CMD'
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
kubectl get resourceslices -o json | jq -c '.items | map({pool: .spec.pool.name, generation: .spec.pool.generation, devices: (.spec.devices | length)})'
CMD
run <<'CMD'
kubectl delete resourceclaim held-gpu -n "$NS" --wait=true
CMD

echo '## step 12: admin access: a monitoring Pod sees devices that are in use'
tmpl_yaml one-gpu "$NS" >tmpl.yaml
tmpl_yaml all-gpus "$NSA" $'            allocationMode: All\n            adminAccess: true' >admin-tmpl.yaml
tmpl_yaml all-gpus "$NS" $'            allocationMode: All\n            adminAccess: true' >admin-bad.yaml
CCL=gpu PCL='{name: gpu, resourceClaimTemplateName: one-gpu}' wpod worker "$NS" >worker.yaml
CCL=gpu PCL='{name: gpu, resourceClaimTemplateName: all-gpus}' wpod monitor "$NSA" >monitor.yaml
run <<'CMD'
kubectl apply -f tmpl.yaml -f worker.yaml && kubectl wait pod/worker -n "$NS" --for=condition=Ready --timeout=120s
kubectl logs worker -n "$NS"
CMD
echo '## step 12 (deliberate): adminAccess in a namespace without the admin-access label is refused'
run <<'CMD'
cat admin-bad.yaml
kubectl apply --dry-run=server -f admin-bad.yaml
CMD
run <<'CMD'
kubectl get namespace "$NSA" -o jsonpath='{.metadata.labels.resource\.kubernetes\.io/admin-access}{"\n"}'
kubectl apply -f admin-tmpl.yaml -f monitor.yaml && kubectl wait pod/monitor -n "$NSA" --for=condition=Ready --timeout=120s
kubectl logs monitor -n "$NSA"
kubectl get resourceclaim -n "$NSA" -o json | jq -c '.items[] | {adminAccess: [.status.allocation.devices.results[] | {device, adminAccess}]}'
CMD
run <<'CMD'
kubectl delete pod monitor -n "$NSA" --wait=true
CMD

echo '## step 13: device taints: a DeviceTaintRule with effect None, then NoSchedule, then NoExecute'
cat >taint.yaml <<YAML
apiVersion: resource.k8s.io/v1
kind: DeviceTaintRule
metadata:
  name: p12-11-maintenance
spec:
  deviceSelector:
    driver: $D
  taint:
    key: example.com/maintenance
    value: "true"
    effect: None
YAML
tmpl_yaml tolerant-gpu "$NS" $'            tolerations:\n              - {key: example.com/maintenance, operator: Exists, effect: NoSchedule}' >tolerant-tmpl.yaml
CCL=gpu PCL='{name: gpu, resourceClaimTemplateName: one-gpu}' wpod blocked "$NS" >blocked.yaml
CCL=gpu PCL='{name: gpu, resourceClaimTemplateName: tolerant-gpu}' wpod tolerant "$NS" >tolerant.yaml
run <<'CMD'
cat taint.yaml
kubectl apply -f taint.yaml
CMD
wait_until 60 has_msg
run <<'CMD'
kubectl get devicetaintrule p12-11-maintenance -o jsonpath='{.status.conditions[0].message}{"\n"}'
CMD
run <<'CMD'
kubectl patch devicetaintrule p12-11-maintenance --type=merge -p '{"spec":{"taint":{"effect":"NoSchedule"}}}'
kubectl apply -f blocked.yaml
kubectl wait pod/blocked -n "$NS" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NS" --field-selector involvedObject.name=blocked,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
kubectl get pod worker -n "$NS" -o jsonpath='{.status.phase}{"\n"}'
CMD
run <<'CMD'
cat tolerant-tmpl.yaml
kubectl apply -f tolerant-tmpl.yaml -f tolerant.yaml && kubectl wait pod/tolerant -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pods -n "$NS" --no-headers | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
kubectl patch devicetaintrule p12-11-maintenance --type=merge -p '{"spec":{"taint":{"effect":"NoExecute"}}}'
kubectl wait pod/worker pod/tolerant -n "$NS" --for=delete --timeout=90s
kubectl wait --for=condition=EvictionInProgress=false devicetaintrule/p12-11-maintenance --timeout=90s
kubectl get devicetaintrule p12-11-maintenance -o json | jq -c '.status.conditions[] | select(.type == "EvictionInProgress") | {type, status, reason, message}'
CMD
run <<'CMD'
kubectl delete pod blocked -n "$NS" --wait=false
kubectl delete devicetaintrule p12-11-maintenance
kubectl get pods -n "$NS" --no-headers | awk '{print $1, $2, $3}'
CMD

echo '## step 14: partitionable devices, then consumable capacity (the driver is upgraded twice)'
cat >partition.yaml <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: part, namespace: $NS}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: $D
          selectors:
            - cel:
                expression: "device.attributes['$D'].index == 0 && 'partition' in device.attributes['$D']"
---
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: whole, namespace: $NS}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: $D
          selectors:
            - cel:
                expression: "device.attributes['$D'].index == 0 && !('partition' in device.attributes['$D'])"
YAML
CCL=gpu PCL='{name: gpu, resourceClaimName: part}' wpod part-pod "$NS" >part-pod.yaml
CCL=gpu PCL='{name: gpu, resourceClaimName: whole}' wpod whole-pod "$NS" >whole-pod.yaml
run <<'CMD'
helm upgrade dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" --reuse-values --set kubeletPlugin.gpuPartitions=2 --wait --timeout 240s 2>&1 | grep -E '^(STATUS|REVISION|Error)'
CMD
sleep 10
run <<'CMD'
kubectl get resourceslices -o json | jq -c '.items[] | {pool: .spec.pool.name, generation: .spec.pool.generation, counterSets: [.spec.sharedCounters[]?.name], devices: [.spec.devices[]?.name]}'
kubectl get resourceslices -o json | jq -c '[.items[].spec.devices[]? | select(.name == "gpu-0-partition-0")][0] | {name, consumesCounters}'
CMD
run <<'CMD'
kubectl apply -f partition.yaml -f part-pod.yaml && kubectl wait pod/part-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim part -n "$NS" -o json | jq -c '[.status.allocation.devices.results[] | {device}]'
CMD
echo '## step 14 (deliberate): the whole device 0 is asked for while one of its partitions is allocated'
run <<'CMD'
kubectl apply -f whole-pod.yaml
kubectl wait pod/whole-pod -n "$NS" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NS" --field-selector involvedObject.name=whole-pod,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
CMD
run <<'CMD'
kubectl delete pod whole-pod -n "$NS" --wait=false
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
CMD
echo '## step 14: pod-resources lists the DRA claim of the running Pod'
run <<'CMD'
kubectl -n "$NSP" delete job podres --wait=true
CMD
run <<'CMD'
kubectl apply -f podres.yaml && kubectl -n "$NSP" wait --for=condition=complete job/podres --timeout=90s
kubectl -n "$NSP" logs job/podres | jq -c '.list.podResources[] | select(.name == "part-pod") | {name, containers: [.containers[] | {name, dynamicResources}]}'
CMD
run <<'CMD'
kubectl delete pod part-pod -n "$NS" --wait=true
kubectl delete resourceclaim part whole -n "$NS" --wait=true
CMD
cat >shared.yaml <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: share-a, namespace: $NS}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: $D
          selectors:
            - cel:
                expression: "device.attributes['$D'].index == 0"
          capacity:
            requests: {memory: 16Gi, compute: "20"}
YAML
sed 's/share-a/share-b/' shared.yaml >shared-b.yaml
CCL=gpu PCL='{name: gpu, resourceClaimName: share-a}' wpod share-a "$NS" >share-a-pod.yaml
CCL=gpu PCL='{name: gpu, resourceClaimName: share-b}' wpod share-b "$NS" >share-b-pod.yaml
run <<'CMD'
helm upgrade dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" --reuse-values --set kubeletPlugin.gpuPartitions=0 --set gpuAllowMultipleAllocations=true --wait --timeout 240s 2>&1 | grep -E '^(STATUS|REVISION|Error)'
CMD
sleep 10
run <<'CMD'
kubectl get resourceslices -o json | jq -c '[.items[].spec.devices[] | select(.name == "gpu-0")][0] | {name, allowMultipleAllocations, memory: .capacity.memory}'
CMD
run <<'CMD'
kubectl apply -f shared.yaml -f shared-b.yaml -f share-a-pod.yaml -f share-b-pod.yaml
kubectl wait pod/share-a pod/share-b -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -c '.items[] | {claim: .metadata.name, results: [.status.allocation.devices.results[] | {device, consumedCapacity}]}'
CMD

echo '## step 15: the footprint, then everything is removed'
run <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$C-control-plane" "$W"
head -n 1 /proc/pressure/memory 2>/dev/null || echo 'PSI memory: not available on this host'
CMD
kind delete cluster --name "$C" >/dev/null 2>&1; CREATED=
run <<'CMD'
kind get clusters | grep -c "$C"; docker ps -a --format '{{.Names}}' | grep -c "$C"; true
CMD
