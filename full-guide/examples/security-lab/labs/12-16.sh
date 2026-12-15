#!/usr/bin/env bash
# Chapter 12.16: sharing a GPU fleet with Kueue v0.21.1: cohorts, borrowing,
# preemption, fair sharing, an admission check and MultiKueue. Tier A (kind).
#
# What it shows. On a manager cluster with two KWOK v0.8.0 nodes that advertise
# eight fake nvidia.com/gpu: (1) two teams in one cohort, one borrowing the
# other's idle quota, then reclaimed by preemption, first refused and then
# allowed by one policy field, and a priority preemption inside one queue;
# (2) the same two-team flood run under classic preemption and then under fair
# sharing, with the weighted shares read over time and a weight change;
# (3) a ProvisioningRequest admission check satisfied, and failed, by a status
# patch that stands in for Cluster Autoscaler; (4) MultiKueue: a second kind
# cluster as the worker, a scoped ServiceAccount kubeconfig in a Secret, a Job
# dispatched to the worker with its status mirrored back, and what the manager
# reports once the worker cluster is deleted.
#
# What it creates. Two kind clusters of its own, p12-16-mgr and p12-16-wrk (one
# control-plane node each, in kubeconfig files of its own), so no cluster of yours
# is touched; it refuses to run if either name exists and it checks that the
# kubectl context starts with kind-. Namespaces are p12-16-*, labelled restricted:
# the Kueue controllers (p12-16-kueue), the KWOK controllers (p12-16-kwok) and the
# two team namespaces. Every workload carries the section 1 baseline. Both clusters
# are deleted at the end. Nothing here reaches a cloud account. The fake nodes have
# no kubelet and no container runtime, so no GPU is used and no Pod runs a process.
#
# The clusters. etcd runs with unsafe-no-fsync: the lab clusters are disposable and
# the lab host's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need. The Pod Security default is the one of examples/security-lab/kind/.
# The two clusters need a local Docker engine: the manager reaches the worker by the
# worker's container name on the kind network, and the script refuses a remote engine.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked against
# the SHA-256 the project publishes. The Kueue chart is the release asset, checked
# against the pin, and against the GitHub digest when the API provides one. The KWOK manifests and the ProvisioningRequest
# CRD are checked against pinned SHA-256 values. Images are pinned by digest.
#
# KWOK's stage-fast.yaml completes every Pod that a Job owns at once. The script deletes
# that one Stage where a Job has to keep its GPUs, and says so. The steps that fail
# on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 KWOK_V=v0.8.0 KUEUE_V=0.21.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PAUSE=registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
KWOK_IMG=registry.k8s.io/kwok/kwok@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
# The ProvisioningRequest CRD of the Cluster Autoscaler repository at the commit of tag cluster-autoscaler-1.37.0.
PR_CRD_URL=https://raw.githubusercontent.com/kubernetes/autoscaler/186ce11da81c3e160381bd265382ec588ab2543b/cluster-autoscaler/apis/config/crd/autoscaling.x-k8s.io_provisioningrequests.yaml
PR_CRD_SHA=e76c84cba9188a45117445abe4ff24fb28f8d52cacf7a90ccf11e47915a95162
M=p12-16-mgr W=p12-16-wrk TA=p12-16-team-a TB=p12-16-team-b KQ=p12-16-kueue

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
CREATED= # set once the existence check passes: cleanup deletes only clusters this run made
cleanup() {
  [ -n "$CREATED" ] && for c in $M $W; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with
# the checksum the project publishes. PUBLISHED is a checksum file's URL, or - when the project publishes
# none for this file; then the pin is the only check.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# ---- the pinned KWOK block, copied from the lab of chapter 04.04 (namespace renamed to p12-16-kwok) ----
# kwok.yaml and stage-fast.yaml are the release's own files. The overlay moves the controller to
# namespace p12-16-kwok under restricted: a non-root user, a config path outside /root, a
# read-only root filesystem, no capabilities, and the image by digest.
install_kwok() {
  local u=https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK_V d=$1
  mkdir -p "$d" && get "kwok.yaml $KWOK_V" "$u/kwok.yaml" "$KWOK_YAML_SHA" - "$d/kwok.yaml" || return 1
  get "stage-fast.yaml $KWOK_V" "$u/stage-fast.yaml" "$KWOK_STAGE_SHA" - "$d/stage-fast.yaml" || return 1
  cat >"$d/config-patch.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: kwok
  namespace: kube-system
data:
  kwok.yaml: |
    apiVersion: config.kwok.x-k8s.io/v1alpha1
    kind: KwokConfiguration
    options:
      enableCRDs: [Stage, Metric, Attach, ClusterAttach, Exec, ClusterExec, Logs, ClusterLogs, PortForward, ClusterPortForward, ResourceUsage, ClusterResourceUsage]
      manageAllNodes: false
      manageNodesWithAnnotationSelector: 'kwok.x-k8s.io/node=fake'
      nodeLeaseDurationSeconds: 40
      nodeLeaseParallelism: 8
      podPlayStageParallelism: 8
      nodePlayStageParallelism: 8
      nodePort: 10247
      cidr: 10.0.0.0/24
YAML
  cat >"$d/kustomization.yaml" <<YAML
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p12-16-kwok
resources: [kwok.yaml]
images:
  - name: registry.k8s.io/kwok/kwok
    digest: ${KWOK_IMG#*@}
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p12-16-kwok}
  - target: {kind: Deployment, name: kwok-controller}
    patch: |-
      - op: replace
        path: /spec/template/spec/containers/0/args
        value: ["--config=/etc/kwok/kwok.yaml", "--node-ip=\$(POD_IP)"]
      - op: replace
        path: /spec/template/spec/containers/0/volumeMounts
        value: [{name: kwok-config, mountPath: /etc/kwok, readOnly: true}, {name: tmp, mountPath: /tmp}]
      - op: add
        path: /spec/template/spec/volumes/-
        value: {name: tmp, emptyDir: {}}
      - op: add
        path: /spec/template/spec/automountServiceAccountToken
        value: true
      - op: add
        path: /spec/template/spec/securityContext
        value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      - op: add
        path: /spec/template/spec/containers/0/securityContext
        value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 768Mi}}
YAML
  ns_yaml p12-16-kwok | kubectl apply -f - && kubectl apply -k "$d" && kubectl apply -f "$d/stage-fast.yaml" && kubectl -n p12-16-kwok rollout status deploy/kwok-controller --timeout=180s
}
# ---- end of the pinned KWOK block ----

ns_yaml() { # NAME: a restricted namespace
cat <<YAML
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
YAML
}
# gpu_node NAME GPUS: one KWOK Node manifest, tainted so real Pods stay away.
gpu_node() {
cat <<YAML
apiVersion: v1
kind: Node
metadata:
  name: $1
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, group: gpu, kubernetes.io/hostname: $1, kubernetes.io/os: linux, kubernetes.io/arch: amd64}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "32", memory: 128Gi, pods: "110", nvidia.com/gpu: "$2"}
  allocatable: {cpu: "32", memory: 128Gi, pods: "110", nvidia.com/gpu: "$2"}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
YAML
}
# job_yaml NAME NAMESPACE QUEUE GPUS [PRIORITYCLASS]: a one-Pod Job that asks for GPUS fake GPUs through a LocalQueue.
job_yaml() {
cat <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $1
  namespace: $2
  labels: {kueue.x-k8s.io/queue-name: $3${5:+, kueue.x-k8s.io/priority-class: $5}}
spec:
  suspend: true
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $PAUSE
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 16Mi, nvidia.com/gpu: $4}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
# submit NAME NAMESPACE QUEUE GPUS [PRIORITYCLASS] [CONTEXT]: write the Job, print the apply, run it.
submit() {
  job_yaml "$@" >"job-$1.yaml"
  printf '$ kubectl %sapply -f job-%s.yaml   # %s, queue %s, %s GPU(s)%s\n' "${6:+--context $6 }" "$1" "$2" "$3" "$4" "${5:+, priority class $5}"
  kubectl ${6:+--context $6} apply -f "job-$1.yaml" 2>&1
}
used() { local v; v=$(kubectl get clusterqueue "$1" -o jsonpath='{.status.flavorsReservation[0].resources[0].total}' 2>/dev/null); echo "${v:-0}"; }
admitted_jobs() { kubectl get workloads -n "$1" -o jsonpath='{range .items[?(@.status.admission)]}{.metadata.ownerReferences[0].name}{" "}{end}' 2>/dev/null; }
sh_kind() { # NAME KUBECONFIG: one control-plane node, Pod Security default, etcd without fsync (lab only)
cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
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
YAML
}
# kueue_values [fair]: the chart values. The manager image is pinned by digest. Only the Job integration is on.
kueue_values() {
cat <<YAML
controllerManager:
  manager:
    image:
      tag: $KUEUE_TAG
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job"]}
    # The fake Jobs ask for cpu and memory too (the baseline wants requests and limits), but the queues meter only GPUs:
    # without this line a Job is refused with "resource memory unavailable in ClusterQueue".
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
    multiKueue: {workerLostTimeout: 30s}
$( [ "$1" = fair ] && printf '    fairSharing: {preemptionStrategies: [LessThanOrEqualToFinalShare, LessThanInitialShare]}\n' )
YAML
}
# kueue_install CONTEXT [fair]: label the namespace, install the pinned chart, then wait until the webhooks answer
# (a Deployment can be Ready a moment before the webhook endpoint serves, and then the first apply is refused).
kueue_install() {
  ns_yaml "$KQ" | kubectl --context "$1" apply -f - >/dev/null
  kueue_values $2 >values.yaml
  helm --kubeconfig "$KUBECONFIG" --kube-context "$1" upgrade --install kueue "kueue-$KUEUE_V.tgz" -n "$KQ" --wait --timeout 5m -f values.yaml >helm.log 2>&1; local rc=$?
  grep -E '^(NAME|NAMESPACE|STATUS|REVISION|Error)' helm.log
  [ $rc = 0 ] || { kubectl --context "$1" -n "$KQ" get pods; kubectl --context "$1" -n "$KQ" logs deploy/kueue-controller-manager --tail=15; return 1; }
  kubectl --context "$1" -n "$KQ" rollout status deploy/kueue-controller-manager --timeout=180s >/dev/null
  printf 'apiVersion: kueue.x-k8s.io/v1beta2\nkind: ResourceFlavor\nmetadata: {name: p12-16-probe}\n' >probe.yaml
  wait_until 120 eval "kubectl --context $1 apply --dry-run=server -f probe.yaml" && echo "the Kueue webhooks answer on $1"
}

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
# The chart is the release asset; GitHub shows the SHA-256 of each asset in the release's API record.
pub=$(curl -fsSL "https://api.github.com/repos/kubernetes-sigs/kueue/releases/tags/v$KUEUE_V" | grep -A2 "\"name\": \"kueue-$KUEUE_V.tgz\"" | grep -o 'sha256:[0-9a-f]*' | head -1)
curl -fsSL -o "kueue-$KUEUE_V.tgz" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz"
if [ "$(sha256_of kueue-$KUEUE_V.tgz)" = "$KUEUE_CHART_SHA" ] && { [ -z "$pub" ] || [ "$pub" = "sha256:$KUEUE_CHART_SHA" ]; }; then
  echo "kueue chart $KUEUE_V: sha256 ${KUEUE_CHART_SHA:0:16}... matches the pin${pub:+ and the digest GitHub shows for the asset}"
else echo "kueue chart: CHECKSUM MISMATCH"; exit 2; fi
get "ProvisioningRequest CRD (autoscaler 1.37.0)" "$PR_CRD_URL" "$PR_CRD_SHA" - pr-crd.yaml || exit 2
for c in $M $W; do kind get clusters 2>/dev/null | grep -qx "$c" && { echo "refusing to run: a kind cluster named $c already exists; delete it first" >&2; exit 2; }; done
CREATED=1
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## step 2: the manager cluster'
export KUBECONFIG="$work/kc-mgr"
sh_kind $M >kind-m.yaml; sh_kind $W >kind-w.yaml # the worker is created in step 18, so the two clusters never start together
t0=$SECONDS
kind create cluster --config kind-m.yaml --kubeconfig "$work/kc-mgr" --wait 240s >create-m.log 2>&1 || { tail -8 create-m.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
echo "the manager was ready after $((SECONDS-t0)) seconds"; echo

echo '## step 3: KWOK, the ProvisioningRequest CRD and Kueue on the manager, each in a restricted namespace'
install_kwok "$work/kwok" >kwok-install.log 2>&1 || { tail -8 kwok-install.log; exit 1; }
grep -E 'sha256|successfully rolled out' kwok-install.log
kubectl apply -f pr-crd.yaml >/dev/null
# KWOK's stage-fast.yaml completes every Pod that a Job owns at once. The lab needs Pods that stay Running.
kubectl delete stage.kwok.x-k8s.io pod-complete
gpu_node kwok-gpu-1 4 | kubectl apply -f - >/dev/null; gpu_node kwok-gpu-2 4 | kubectl apply -f - >/dev/null
wait_until 90 eval '[ "$(kubectl get nodes -l type=kwok --no-headers | grep -c " Ready")" = 2 ]'
kueue_install "kind-$M" >kueue-install.log 2>&1; rc=$?; cat kueue-install.log; [ $rc = 0 ] || exit 1
for n in $TA $TB; do ns_yaml $n | kubectl apply -f - >/dev/null; done
run <<'CMD'
kubectl get nodes -l type=kwok -o custom-columns=NAME:.metadata.name,GPUS:.status.allocatable.nvidia\\.com/gpu
kubectl get pods -A -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.containerStatuses[0].ready --no-headers | grep 'p12-16'
kubectl -n p12-16-kueue get deploy kueue-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].args}{"\n"}'
CMD

echo '## part 1: cohorts, borrowing and the three preemption policies (classic preemption)'
echo '## step 4: one flavor for the fake nodes, two ClusterQueues in one cohort, and a LocalQueue each'
cat >classic.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-gpu}
spec:
  nodeLabels: {type: kwok, group: gpu}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-16-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-16-high}
value: 1000
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-team-a}
spec:
  cohortName: p12-16-fleet
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  preemption: {reclaimWithinCohort: Never, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-team-b}
spec:
  cohortName: p12-16-fleet
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TB}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  preemption: {reclaimWithinCohort: Never, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: $TA}
spec: {clusterQueue: p12-16-team-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: $TB}
spec: {clusterQueue: p12-16-team-b}
YAML
cat >cq.cols <<'COLS'
NAME            COHORT               NOMINAL                                                    RESERVED                                         BORROWED                                          ADMITTED         PENDING
.metadata.name  .spec.cohortName     .spec.resourceGroups[0].flavors[0].resources[0].nominalQuota  .status.flavorsReservation[0].resources[0].total  .status.flavorsReservation[0].resources[0].borrowed  .status.admittedWorkloads  .status.pendingWorkloads
COLS
cat >wl.cols <<'COLS'
NS                  JOB                                  QUEUE            PRIORITY       ADMITTED                                               EVICTED_BECAUSE                                  PREEMPTED_BECAUSE
.metadata.namespace  .metadata.ownerReferences[0].name    .spec.queueName  .spec.priority .status.conditions[?(@.type=="Admitted")].status       .status.conditions[?(@.type=="Evicted")].reason  .status.conditions[?(@.type=="Preempted")].reason
COLS
kubectl apply -f classic.yaml >/dev/null
run <<'CMD'
kubectl get clusterqueue -o custom-columns-file=cq.cols
CMD

echo '## step 5: team-a submits three 2-GPU Jobs: two fit its quota of 4, the third borrows 2 from team-b'
submit a1 $TA gpu 2; submit a2 $TA gpu 2; submit a3 $TA gpu 2
wait_until 90 eval '[ "$(used p12-16-team-a)" = 6 ]'
run <<'CMD'
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl get pods -n p12-16-team-a -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD
check "team-a holds 6 GPUs against a quota of 4" [ "$(used p12-16-team-a)" = 6 ]

echo '## step 6 (deliberate): team-b asks for its own 4 GPUs, and with reclaimWithinCohort Never it waits'
submit b1 $TB gpu 4 p12-16-low
sleep 10
run <<'CMD'
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl get workloads -n p12-16-team-b -o jsonpath='{.items[0].status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}'
CMD

echo '## step 7: one field changes: team-b may reclaim what team-a borrowed'
run <<'CMD'
kubectl patch clusterqueue p12-16-team-b --type=merge -p '{"spec":{"preemption":{"reclaimWithinCohort":"Any"}}}'
CMD
wait_until 90 eval '[ "$(used p12-16-team-b)" = 4 ]'
run <<'CMD'
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl -n p12-16-team-a get workloads -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{": "}{.status.conditions[?(@.type=="Preempted")].message}{"\n"}{end}'
kubectl -n p12-16-team-a get jobs -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
CMD
check "team-b reclaimed its 4 GPUs" [ "$(used p12-16-team-b)" = 4 ]
check "team-a is back at its quota of 4" [ "$(used p12-16-team-a)" = 4 ]

echo '## step 8: preemption inside one queue: a high-priority Job takes the GPUs of a low-priority one'
run <<'CMD'
kubectl patch clusterqueue p12-16-team-b --type=merge -p '{"spec":{"preemption":{"withinClusterQueue":"LowerPriority"}}}'
CMD
kubectl delete job a3 -n $TA >/dev/null
submit b2 $TB gpu 4 p12-16-high
wait_until 90 eval '[ "$(admitted_jobs '$TB')" = "b2 " ]'
run <<'CMD'
kubectl get workloads -n p12-16-team-b -o custom-columns-file=wl.cols
kubectl -n p12-16-team-b get workloads -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{": "}{.status.conditions[?(@.type=="Preempted")].message}{"\n"}{end}'
CMD
check "the high-priority Job runs and the low-priority one waits" [ "$(admitted_jobs $TB)" = "b2 " ]
kubectl delete jobs --all -n $TA >/dev/null; kubectl delete jobs --all -n $TB >/dev/null
wait_until 60 eval '[ "$(kubectl get workloads -A --no-headers 2>/dev/null | wc -l)" = 0 ]'

echo '## part 2: the same flood under classic preemption and under fair sharing'
echo '## step 9: three ClusterQueues in a second cohort: team-a and team-b have 2 GPUs each and a pool queue holds 4 that nobody asks for'
kubectl delete clusterqueue p12-16-team-a p12-16-team-b >/dev/null
cat >fair.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-a}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-b}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TB}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-pool}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-nobody}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: fair, namespace: $TA}
spec: {clusterQueue: p12-16-fair-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: fair, namespace: $TB}
spec: {clusterQueue: p12-16-fair-b}
YAML
kubectl delete localqueue gpu -n $TA >/dev/null; kubectl delete localqueue gpu -n $TB >/dev/null
kubectl apply -f fair.yaml >/dev/null
# flood PREFIX: team-a fills the whole cohort with four 2-GPU Jobs, then team-b submits four of its own.
flood() {
  for i in 1 2 3 4; do submit "$1a$i" $TA fair 2; done
  wait_until 90 eval '[ "$(used p12-16-fair-a)" = 8 ]'
  for i in 1 2 3 4; do submit "$1b$i" $TB fair 2; done
  wait_until 120 eval '[ "$(used p12-16-fair-b)" -ge 2 ]'
  sleep 40
}
echo '## step 10: classic preemption: team-a floods the cohort, then team-b submits four Jobs'
flood c
run <<'CMD'
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
CMD
CLASSIC_A=$(used p12-16-fair-a); CLASSIC_B=$(used p12-16-fair-b)
echo "classic result: team-a $CLASSIC_A GPUs, team-b $CLASSIC_B GPUs"
kubectl delete jobs --all -n $TA >/dev/null; kubectl delete jobs --all -n $TB >/dev/null
wait_until 60 eval '[ "$(kubectl get workloads -A --no-headers 2>/dev/null | wc -l)" = 0 ]'

echo '## step 11: fair sharing is one stanza of the Kueue configuration, applied by upgrading the chart'
kueue_install "kind-$M" fair >kueue-fair.log 2>&1; rc=$?; cat kueue-fair.log; [ $rc = 0 ] || exit 1
kubectl -n p12-16-kueue rollout status deploy/kueue-controller-manager --timeout=120s >/dev/null
run <<'CMD'
kubectl -n p12-16-kueue get configmap kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' | grep -A2 fairSharing
CMD

echo '## step 12: the same flood under fair sharing, with the weighted shares sampled while it settles'
for i in 1 2 3 4; do submit "fa$i" $TA fair 2; done
wait_until 90 eval '[ "$(used p12-16-fair-a)" = 8 ]'
for i in 1 2 3 4; do submit "fb$i" $TB fair 2; done
t0=$SECONDS
run <<'CMD'
for i in 1 2 3 4 5 6; do printf 't+%ss ' $((SECONDS-t0)); kubectl get clusterqueue p12-16-fair-a p12-16-fair-b -o jsonpath='{range .items[*]}{.metadata.name}{" reserved="}{.status.flavorsReservation[0].resources[0].total}{" share="}{.status.fairSharing.weightedShare}{"  "}{end}{"\n"}'; sleep 8; done
CMD
sleep 20
run <<'CMD'
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
CMD
FAIR_A=$(used p12-16-fair-a); FAIR_B=$(used p12-16-fair-b)
echo "fair sharing result: team-a $FAIR_A GPUs, team-b $FAIR_B GPUs (classic: $CLASSIC_A and $CLASSIC_B)"
check "fair sharing leaves team-b more GPUs than classic preemption did" [ "$FAIR_B" -gt "$CLASSIC_B" ]

echo '## step 13: a weight of 3 on team-b, and the allocation moves while team-b still has Jobs waiting'
run <<'CMD'
kubectl patch clusterqueue p12-16-fair-b --type=merge -p '{"spec":{"fairSharing":{"weight":"3"}}}'
CMD
t0=$SECONDS
run <<'CMD'
for i in 1 2 3 4 5; do printf 't+%ss ' $((SECONDS-t0)); kubectl get clusterqueue p12-16-fair-a p12-16-fair-b -o jsonpath='{range .items[*]}{.metadata.name}{" reserved="}{.status.flavorsReservation[0].resources[0].total}{" share="}{.status.fairSharing.weightedShare}{"  "}{end}{"\n"}'; sleep 10; done
CMD
run <<'CMD'
kubectl get workloads -A -o custom-columns-file=wl.cols
CMD
kubectl delete jobs --all -n $TA >/dev/null; kubectl delete jobs --all -n $TB >/dev/null
wait_until 60 eval '[ "$(kubectl get workloads -A --no-headers 2>/dev/null | wc -l)" = 0 ]'

echo '## part 3: an admission check that waits for capacity, with a status patch in place of Cluster Autoscaler'
echo '## step 14: a ProvisioningRequestConfig, an AdmissionCheck and a ClusterQueue that lists the check'
cat >prov.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ProvisioningRequestConfig
metadata: {name: p12-16-prov}
spec:
  provisioningClassName: check-capacity.autoscaling.x-k8s.io
  managedResources: [nvidia.com/gpu]
  retryStrategy: {backoffLimitCount: 1, backoffBaseSeconds: 5, backoffMaxSeconds: 60}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata: {name: p12-16-capacity}
spec:
  controllerName: kueue.x-k8s.io/provisioning-request
  parameters: {apiGroup: kueue.x-k8s.io, kind: ProvisioningRequestConfig, name: p12-16-prov}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-prov}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  admissionChecksStrategy:
    admissionChecks: [{name: p12-16-capacity}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: prov, namespace: $TA}
spec: {clusterQueue: p12-16-prov}
YAML
kubectl apply -f prov.yaml >/dev/null
sleep 5
run <<'CMD'
kubectl get admissionchecks.kueue.x-k8s.io -o 'custom-columns=NAME:.metadata.name,CONTROLLER:.spec.controllerName,ACTIVE:.status.conditions[?(@.type=="Active")].status'
CMD

echo '## step 15: a Job gets its quota, then waits on the check, and nothing runs'
submit g1 $TA prov 2
wait_until 60 eval '[ "$(kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io --no-headers 2>/dev/null | wc -l)" = 1 ]'
run <<'CMD'
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].name,STATE:.status.admissionChecks[0].state'
kubectl get clusterqueue p12-16-prov -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io
kubectl -n p12-16-team-a get job g1 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend
kubectl -n p12-16-team-a get pods
CMD
PR=$(kubectl -n $TA get provisioningrequests.autoscaling.x-k8s.io -o jsonpath='{.items[0].metadata.name}')

echo '## step 16: the stand-in for the autoscaler marks the request Provisioned, and the Job is admitted'
# Cluster Autoscaler would write this condition. Here a status patch from the person running the lab does.
patch_pr() { # NAME TYPE REASON
  kubectl -n $TA patch provisioningrequests.autoscaling.x-k8s.io "$1" --subresource=status --type=merge \
    -p "{\"status\":{\"conditions\":[{\"type\":\"$2\",\"status\":\"True\",\"reason\":\"$3\",\"message\":\"set by hand in the lab\",\"lastTransitionTime\":\"$(date -u +%FT%TZ)\"}]}}"
}
printf '$ kubectl -n p12-16-team-a patch provisioningrequests.autoscaling.x-k8s.io %s --subresource=status --type=merge -p <condition Provisioned=True>\n' "$PR"
patch_pr "$PR" Provisioned CapacityAvailable 2>&1; echo
wait_until 60 eval '[ "$(admitted_jobs '$TA')" = "g1 " ]'
run <<'CMD'
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,STATE:.status.admissionChecks[0].state'
kubectl -n p12-16-team-a get job g1 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
kubectl -n p12-16-team-a get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD
check "the Job runs once the check is Ready" [ "$(admitted_jobs $TA)" = "g1 " ]

echo '## step 17 (deliberate): the request fails, and Kueue gives the quota back and tries again'
submit g2 $TA prov 2
wait_until 60 eval '[ "$(kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io --no-headers 2>/dev/null | wc -l)" = 2 ]'
PR2=$(kubectl -n $TA get provisioningrequests.autoscaling.x-k8s.io -o name | grep -v "$PR" | head -1 | cut -d/ -f2)
printf '$ kubectl -n p12-16-team-a patch provisioningrequests.autoscaling.x-k8s.io %s --subresource=status --type=merge -p <condition Failed=True>\n' "$PR2"
patch_pr "$PR2" Failed CapacityNotFound 2>&1; echo
sleep 3
run <<'CMD'
kubectl get clusterqueue p12-16-prov -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,STATE:.status.admissionChecks[0].state'
CMD
sleep 12
run <<'CMD'
kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io
CMD
kubectl delete jobs --all -n $TA >/dev/null
wait_until 60 eval '[ "$(kubectl get workloads -A --no-headers 2>/dev/null | wc -l)" = 0 ]'

echo '## part 4: MultiKueue, a manager cluster dispatching Jobs to a worker cluster'
echo '## step 18: the worker cluster, with KWOK, Kueue and its own queue, and one ServiceAccount for the manager'
t0=$SECONDS
kind create cluster --config kind-w.yaml --kubeconfig "$work/kc-wrk" --wait 240s >create-w.log 2>&1 || { tail -8 create-w.log; exit 1; }
echo "the worker was ready after $((SECONDS-t0)) seconds"
KUBECONFIG="$work/kc-mgr:$work/kc-wrk" kubectl config view --flatten >kc-both && export KUBECONFIG="$work/kc-both"
chmod 600 kc-both
kubectl config use-context "kind-$M" >/dev/null
kubectl config use-context "kind-$W" >/dev/null
install_kwok "$work/kwok-w" >kwok-install-w.log 2>&1 || { tail -8 kwok-install-w.log; exit 1; }
gpu_node kwok-gpu-w1 4 | kubectl apply -f - >/dev/null
kubectl config use-context "kind-$M" >/dev/null
wait_until 90 eval '[ "$(kubectl --context kind-$W get nodes -l type=kwok --no-headers | grep -c " Ready")" = 1 ]'
kueue_install "kind-$W" >kueue-install-w.log 2>&1; rc=$?; cat kueue-install-w.log; [ $rc = 0 ] || exit 1
ns_yaml $TA | kubectl --context "kind-$W" apply -f - >/dev/null
cat >worker.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-gpu}
spec:
  nodeLabels: {type: kwok, group: gpu}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-worker}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: mk, namespace: $TA}
spec: {clusterQueue: p12-16-worker}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: multikueue-sa, namespace: $KQ}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-16-multikueue}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [create, delete, get, list, watch]}
  - {apiGroups: [batch], resources: [jobs/status], verbs: [get]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloads], verbs: [create, delete, get, list, watch, update, patch]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloads/status], verbs: [get, update, patch]}
  - {apiGroups: [kueue.x-k8s.io], resources: [clusterqueues, localqueues, resourceflavors], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-16-multikueue}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-16-multikueue}
subjects: [{kind: ServiceAccount, name: multikueue-sa, namespace: $KQ}]
YAML
kubectl --context "kind-$W" apply -f worker.yaml >/dev/null
# The kubeconfig for the manager: the worker's address on the kind network, its CA, and a one-hour token.
ca=$(kubectl --context "kind-$W" config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
tok=$(kubectl --context "kind-$W" -n $KQ create token multikueue-sa --duration 1h)
cat >worker.kubeconfig <<YAML
apiVersion: v1
kind: Config
clusters: [{name: worker, cluster: {server: "https://$W-control-plane:6443", certificate-authority-data: $ca}}]
users: [{name: multikueue-sa, user: {token: $tok}}]
contexts: [{name: worker, context: {cluster: worker, user: multikueue-sa}}]
current-context: worker
YAML
chmod 600 worker.kubeconfig
run <<'CMD'
kubectl --context kind-p12-16-wrk auth can-i create jobs.batch -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i create workloads.kueue.x-k8s.io -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i get secrets -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i create clusterroles.rbac.authorization.k8s.io --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i delete nodes --as system:serviceaccount:p12-16-kueue:multikueue-sa
CMD
check "the worker credential cannot read Secrets" [ "$(kubectl --context kind-$W auth can-i get secrets -n $TA --as system:serviceaccount:$KQ:multikueue-sa)" = no ]

echo '## step 19: on the manager, the Secret, the MultiKueueCluster, the MultiKueueConfig, the check and a queue that uses it'
run <<'CMD'
kubectl -n p12-16-kueue create secret generic worker-kubeconfig --from-file=kubeconfig=worker.kubeconfig
CMD
cat >mk.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: MultiKueueCluster
metadata: {name: p12-16-worker}
spec:
  clusterSource:
    kubeConfig: {locationType: Secret, location: worker-kubeconfig}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: MultiKueueConfig
metadata: {name: p12-16-workers}
spec: {clusters: [p12-16-worker]}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata: {name: p12-16-multikueue}
spec:
  controllerName: kueue.x-k8s.io/multikueue
  parameters: {apiGroup: kueue.x-k8s.io, kind: MultiKueueConfig, name: p12-16-workers}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-remote}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-mk}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-remote, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  admissionChecksStrategy:
    admissionChecks: [{name: p12-16-multikueue}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: mk, namespace: $TA}
spec: {clusterQueue: p12-16-mk}
YAML
kubectl apply -f mk.yaml >/dev/null
wait_until 90 eval '[ "$(kubectl get multikueuecluster p12-16-worker -o jsonpath="{.status.conditions[?(@.type==\"Active\")].status}")" = True ]'
run <<'CMD'
kubectl get multikueuecluster p12-16-worker -o 'custom-columns=NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="Active")].status,REASON:.status.conditions[?(@.type=="Active")].reason'
kubectl get admissionchecks.kueue.x-k8s.io p12-16-multikueue -o 'custom-columns=NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="Active")].status'
CMD
check "the manager reaches the worker" [ "$(kubectl get multikueuecluster p12-16-worker -o jsonpath='{.status.conditions[?(@.type=="Active")].status}')" = True ]

echo '## step 20: a Job on the manager runs on the worker, and its status comes back'
submit m1 $TA mk 2
wait_until 90 eval '[ "$(kubectl -n p12-16-team-a get job m1 -o jsonpath="{.status.succeeded}")" = 1 ]'
run <<'CMD'
kubectl -n p12-16-team-a get job m1 -o jsonpath='managedBy={.spec.managedBy}{"\n"}'
kubectl -n p12-16-team-a get job m1 -o 'custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,SUCCEEDED:.status.succeeded,COMPLETE:.status.conditions[?(@.type=="Complete")].status'
kubectl -n p12-16-team-a get workloads -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state,MESSAGE:.status.admissionChecks[0].message'
kubectl -n p12-16-team-a get pods
CMD
sleep 5
run <<'CMD'
kubectl --context kind-p12-16-wrk -n p12-16-team-a get jobs,workloads
CMD
echo 'KWOK completes a Job'"'"'s Pods at once. The worker'"'"'s Stage is removed so that the next Job keeps running.'
run <<'CMD'
kubectl --context kind-p12-16-wrk delete stage.kwok.x-k8s.io pod-complete
CMD
submit m2 $TA mk 2
wait_until 90 eval '[ "$(kubectl --context kind-$W -n p12-16-team-a get pods --no-headers 2>/dev/null | grep -c Running)" = 1 ]'
sleep 5
run <<'CMD'
kubectl -n p12-16-team-a get job m2 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active,READY:.status.ready
kubectl -n p12-16-team-a get pods
kubectl --context kind-p12-16-wrk -n p12-16-team-a get job,pods -o wide
kubectl get clusterqueue p12-16-mk -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
CMD

echo '## step 21: the footprint of the two clusters, measured before the worker is lost'
run <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' p12-16-mgr-control-plane p12-16-wrk-control-plane
head -1 /proc/pressure/memory 2>/dev/null || echo 'PSI memory: not available on this host'
CMD

echo '## step 22 (deliberate): the worker cluster is deleted, and the manager is watched for 100 seconds, with workerLostTimeout set to 30'
run <<'CMD'
kind delete cluster --name p12-16-wrk
CMD
t0=$SECONDS
run <<'CMD'
for i in 1 2 3 4 5 6 7 8 9 10; do printf 't+%ss ' $((SECONDS-t0)); kubectl get multikueuecluster p12-16-worker -o jsonpath='active={.status.conditions[?(@.type=="Active")].status}'; kubectl -n p12-16-team-a get workloads -o jsonpath='{range .items[*]}{"  "}{.metadata.ownerReferences[0].name}{": admitted="}{.status.conditions[?(@.type=="Admitted")].status}{" check="}{.status.admissionChecks[0].state}{end}'; kubectl get clusterqueue p12-16-mk -o jsonpath='  reserved={.status.flavorsReservation[0].resources[0].total}{"\n"}'; sleep 10; done
CMD
run <<'CMD'
kubectl get multikueuecluster p12-16-worker -o jsonpath='{.status.conditions[?(@.type=="Active")].reason}: {.status.conditions[?(@.type=="Active")].message}{"\n"}'
kubectl -n p12-16-team-a get workloads -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state,MESSAGE:.status.admissionChecks[0].message'
kubectl -n p12-16-team-a get job m2 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
kubectl get clusterqueue p12-16-mk -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads,PENDING:.status.pendingWorkloads
CMD
check "the Workload leaves Ready once the worker has been gone for longer than workerLostTimeout" [ "$(kubectl -n $TA get workloads -o jsonpath='{.items[?(@.metadata.ownerReferences[0].name=="m2")].status.admissionChecks[0].state}')" != Ready ]

echo '## step 23: cleanup'
kubectl delete jobs --all -n $TA >/dev/null 2>&1
echo "the script deletes the manager cluster on exit; checks failed: $FAILS"
