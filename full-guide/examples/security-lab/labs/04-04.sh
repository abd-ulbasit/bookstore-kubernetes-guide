#!/usr/bin/env bash
# Chapter 04.04: the scheduler's configuration and scale tests on fake nodes.
# Tier A (kind).
#
# What it shows. Part A, on a one-node kind cluster whose kube-scheduler reads a
# KubeSchedulerConfiguration with two profiles: the default one and a bin-packing
# one (NodeResourcesFit with MostAllocated) chosen by schedulerName. KWOK v0.8.0
# supplies fake nodes, so the same 12 Pods can be placed node by node under each
# profile, a placement can be explained from the scheduler's log at -v=10, and
# the scheduler's metrics can be read before and after 3000 Pods on 200 fake
# nodes. It also reads an unschedulable event, a QueueingHint requeue and a
# preemption, and runs the descheduler v0.37.0 as a Job to evict duplicates
# the scheduler never revisits. Part B, on a second one-node cluster, builds
# Karpenter v1.15.2's KWOK provider in a golang container (ko, KWOK_REPO=kind.local)
# and shows NodeClaims created for Pending Pods, a NodePool limit, consolidation
# after consolidateAfter and a disruption budget holding nodes.
#
# What it creates. Two kind clusters of its own, p04-04-sched and p04-04-karp
# (one control-plane node each, in their own kubeconfig files), so no cluster of
# yours is touched; it refuses to run if either name exists and it checks that the
# kubectl context starts with kind-. Workloads sit in p04-04-* namespaces
# labelled restricted and carry the section 1 baseline. The KWOK controller of
# Part A runs in p04-04-kwok under restricted. Part B runs upstream's own
# `make install-kwok`, which installs KWOK into kube-system (exempt from Pod
# Security on these clusters), and the Karpenter chart goes to p04-04-karpenter
# under restricted. Both clusters are deleted at the end. Nothing here reaches a
# cloud account. The fake nodes have no kubelet and no container runtime.
#
# Part B mounts the Docker socket into its build container, which is root on the
# machine that runs Docker. It is the pinned golang image and Karpenter's own
# Makefile, on a throwaway clone, and it needs a local engine: the script refuses
# a remote one. The KWOK provider must never run beside a real Karpenter, so the
# cluster is new, and the script checks first that no Karpenter API exists in it.
#
# The clusters. etcd runs with unsafe-no-fsync: the lab clusters are disposable
# and the lab host's disk is slow, so the fsync is skipped. Never set it on a
# cluster whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/.
#
# Tools. kind, kubectl, ko and helm are downloaded here at a pinned release and
# checked against the SHA-256 the project publishes. The two KWOK manifests are
# checked against the SHA-256 GitHub shows for the release assets, copied here.
# The images this script applies are pinned by digest. Part B is the exception: upstream's
# `make install-kwok` fetches KWOK's manifests from raw.githubusercontent.com by tag with no
# checksum, builds them with remote kustomize bases, and runs the image by tag, as root, in
# kube-system. That is accepted here only because the cluster is thrown away; the pinned recipe
# of Part A (step 3) is the one to copy. LAB_PART=A or LAB_PART=B runs one part.
#
# Both parts need a local Docker engine with /var/run/docker.sock: the script refuses a remote
# one, even for LAB_PART=A. Run it with bash; the file is not marked executable.
#
# The steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 KWOK_V=v0.8.0 DESCHED_V=v0.37.0 KARPENTER_V=v1.15.2 KO_V=v0.19.1 HELM_V=v3.22.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PAUSE=registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
KWOK_IMG=registry.k8s.io/kwok/kwok@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
DESCHED_IMG=registry.k8s.io/descheduler/descheduler@sha256:88deef34ff5c85cb69676d7073dd641bd5c35b156bc1ef4a35ca8fbf9644da98 # v0.37.0
GOLANG_IMG=golang@sha256:dd1390438221f8eeb6ac8d2c298a22a55a7212a09d2e66bee100f6103e036d62 # 1.26.11
DOCKERCLI_IMG=docker@sha256:35cfcf893c20f2931f4909151b5407aaaeab711277de7ce8b8f521f095d54c32 # 29.8.2-cli
KO_BASE=gcr.io/distroless/static@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 # nonroot
KARPENTER_COMMIT=8987374bebec3ebe5812b4f7e7c5081f244eeb4d # tag v1.15.2
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
NODES=200 PODS=3000
A=p04-04-sched B=p04-04-karp

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
[ -S /var/run/docker.sock ] || { echo "Part B needs the engine at /var/run/docker.sock" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin ctools
export PATH="$work/bin:$PATH"
CREATED= # set once the existence check below passes: cleanup deletes only clusters this run made
cleanup() {
  [ -n "$CREATED" ] && for c in $A $B; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  docker rm -f p04-04-dockercli p04-04-ko-build >/dev/null 2>&1
  [ -d "$work/karpenter-src" ] && docker run --rm -v "$work:/w" --entrypoint chown "$GOLANG_IMG" -R "$(id -u):$(id -g)" /w >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 KO_ARCH=x86_64 ;; aarch64|arm64) arch=arm64 KO_ARCH=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# The tools Part B runs inside the Linux build container, for the engine's architecture.
case "$arch" in
  amd64) CK_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 KO_SHA=635ac6ea3fd376c935fee597fbb29ab2c2449f49ef1655085fe3aa9c25fed7a5 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea ;;
  arm64) CK_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 KO_SHA=4099b2d1170d3b8a70e049237462efc2dd14d5fa30e9d2e5e108fb4f778cdd3f HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with
# the checksum the project publishes. PUBLISHED is a checksum file's URL, URL|PATTERN for a file that lists
# several (the line holding PATTERN is used), or - when the project publishes none for this file.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in
    -) ;;
    *\|*) pub=$(curl -fsSL "${4%%|*}" | grep -F "${4#*|}" | cut -d' ' -f1); how="matches the pin and the published file" ;;
    *) pub=$(curl -fsSL "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;;
  esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# ---- the pinned KWOK block: 12.16 copies this function and its two variables ----
# kwok.yaml and stage-fast.yaml are the release's own files. The overlay moves the controller to
# namespace p04-04-kwok under restricted: a non-root user, a config path outside /root, a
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
namespace: p04-04-kwok
resources: [kwok.yaml]
images:
  - name: registry.k8s.io/kwok/kwok
    digest: ${KWOK_IMG#*@}
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p04-04-kwok}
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
  kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p04-04-kwok
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
YAML
  kubectl apply -k "$d" && kubectl apply -f "$d/stage-fast.yaml" && kubectl -n p04-04-kwok rollout status deploy/kwok-controller --timeout=180s
}
# ---- end of the pinned KWOK block ----

# kind_cluster NAME KUBECONFIG EXTRA_KUBEADM_PATCH_FILE: one control-plane node, Pod Security default,
# etcd without fsync (lab only). EXTRA is a file holding more kubeadm lines under ClusterConfiguration
# (or an empty file) and a second file with extra mounts.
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
# fake_nodes PREFIX COUNT CPU MEMORY GROUP: COUNT KWOK Node manifests, tainted so real Pods stay away.
fake_nodes() {
  local i
  for i in $(seq 1 "$2"); do cat <<YAML
apiVersion: v1
kind: Node
metadata:
  name: $1-$i
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, group: "$5", kubernetes.io/hostname: $1-$i, topology.kubernetes.io/zone: zone-$((i%3)), kubernetes.io/os: linux, kubernetes.io/arch: amd64}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "$3", memory: $4, pods: "110"${6:+, nvidia.com/gpu: '$6'}}
  allocatable: {cpu: "$3", memory: $4, pods: "110"${6:+, nvidia.com/gpu: '$6'}}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
---
YAML
  done
}
# fake_deploy NAME NAMESPACE REPLICAS SCHEDULER CPU GROUP: a Deployment of fake Pods with the baseline.
fake_deploy() {
cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $2}
spec:
  replicas: $3
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      schedulerName: $4
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      nodeSelector: {group: "$6"}
      tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
      containers:
        - name: app
          image: $PAUSE
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: $5, memory: 32Mi}, limits: {memory: 32Mi${7:+, nvidia.com/gpu: $7}}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
# fake_pod NAME NAMESPACE PRIORITYCLASS CPU GROUP: one bare fake Pod with the baseline.
fake_pod() {
cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $2}
spec:
  priorityClassName: $3
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  nodeSelector: {group: "$5"}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers:
    - name: app
      image: $PAUSE
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "$4", memory: 32Mi}, limits: {memory: 32Mi${6:+, nvidia.com/gpu: $6}}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
}
by_node() { kubectl -n "$1" get pods ${2:+-l "$2"} -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | sed 's/^ *//'; }
cp_ready() { kubectl wait --for=condition=Ready "node/$1" --timeout=240s >/dev/null 2>&1; }
footprint() { # CONTAINER...: the measured memory, as the chapter quotes it
  docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$@"; printf 'PSI memory: '; head -1 /proc/pressure/memory 2>/dev/null || echo 'not available on this host'
}

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
for c in $A $B; do kind get clusters 2>/dev/null | grep -qx "$c" && { echo "refusing to run: a kind cluster named $c already exists; delete it first" >&2; exit 2; }; done
CREATED=1
each <<'CMD'
kind version; kubectl version --client | head -1
CMD

part_a() {
echo '## part A: the scheduler configuration, fake nodes and the descheduler'
# The scheduler config: its own client credentials (the file replaces the flags) and two profiles.
# V1 changes only the scoring strategy of the second profile. V2 also switches off two score
# plugins that pull the other way.
sched_config() {
cat <<YAML
apiVersion: kubescheduler.config.k8s.io/v1
kind: KubeSchedulerConfiguration
clientConnection:
  kubeconfig: /etc/kubernetes/scheduler.conf
leaderElection:
  leaderElect: true
profiles:
  - schedulerName: default-scheduler
  - schedulerName: binpack-scheduler
YAML
[ "$1" = v2 ] && cat <<'YAML'
    plugins:
      score:
        disabled:
          - name: PodTopologySpread
          - name: NodeResourcesBalancedAllocation
YAML
cat <<'YAML'
    pluginConfig:
      - name: NodeResourcesFit
        args:
          scoringStrategy:
            type: MostAllocated
            resources:
              - {name: cpu, weight: 1}
              - {name: memory, weight: 1}
              - {name: nvidia.com/gpu, weight: 3}
YAML
}
export KUBECONFIG="$work/kc-a"
CP=$A-control-plane
sched_config v1 >scheduler-config.yaml
cat >kind-a.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $A
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $PSA, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
      - {hostPath: $work/scheduler-config.yaml, containerPath: /etc/kubernetes/scheduler-config.yaml}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        scheduler:
          extraArgs:
            - {name: config, value: /etc/kubernetes/scheduler-config.yaml}
            - {name: v, value: "2"}
          extraVolumes:
            - {name: scheduler-config, hostPath: /etc/kubernetes/scheduler-config.yaml, mountPath: /etc/kubernetes/scheduler-config.yaml, readOnly: true, pathType: File}
        controllerManager:
          extraArgs:
            - {name: kube-api-qps, value: "100"}
            - {name: kube-api-burst, value: "200"}
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
YAML
echo "## step 2: a kind cluster of its own whose kube-scheduler reads a two-profile configuration"
# make_cluster FILE: create the kind cluster, keep the log, and say why on failure.
make_cluster() { kind create cluster --config "$1" --kubeconfig "$KUBECONFIG" --wait 240s >create.log 2>&1 || { tail -8 create.log; return 1; }; grep -E 'Creating cluster|Set kubectl context' create.log; }
t0=$SECONDS
each <<'CMD'
cat scheduler-config.yaml
CMD
make_cluster kind-a.yaml || return 1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
cp_ready "$CP"; echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo
each <<'CMD'
kubectl get nodes
kubectl -n kube-system get pod -l component=kube-scheduler -o jsonpath='{.items[0].spec.containers[0].command}{"\n"}' | tr ',' '\n' | grep -E 'config|--v='
CMD
holder() { kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.holderIdentity}'; }
holder_changed() { [ -n "$(holder)" ] && [ "$(holder)" != "$OLD_HOLDER" ]; }
# sched_restart: stop the scheduler container; the kubelet starts it again with the file as it is now.
sched_restart() { OLD_HOLDER=$(holder); docker exec "$CP" sh -c 'crictl stop $(crictl ps -q --name kube-scheduler)' >/dev/null 2>&1; wait_until 120 holder_changed; }
# sched_verbosity N: edit the static Pod manifest; the kubelet recreates the scheduler.
sched_verbosity() { OLD_HOLDER=$(holder); docker exec "$CP" sed -i "s/--v=[0-9]*/--v=$1/" /etc/kubernetes/manifests/kube-scheduler.yaml; wait_until 120 holder_changed; }
# smetrics: the scheduler's /metrics, read from the control-plane node with a token that may only GET /metrics.
smetrics() { docker exec "$CP" curl -sk -H "Authorization: Bearer $(cat "$work/token")" https://127.0.0.1:10259/metrics; }
# sched_summary: the metrics the chapter reads.
sched_summary() {
  smetrics | grep -E '^scheduler_(pending_pods\{|schedule_attempts_total\{profile="default-scheduler"|scheduling_attempt_duration_seconds_(sum|count)\{profile="default-scheduler",result="scheduled")'
}

echo "## step 3: KWOK $KWOK_V in its own restricted namespace, from the pinned block"
ns_yaml p04-04-ops | kubectl apply -f - >/dev/null
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: p04-04-metrics, namespace: p04-04-ops}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-04-metrics}
rules: [{nonResourceURLs: [/metrics], verbs: [get]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-04-metrics}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-04-metrics}
subjects: [{kind: ServiceAccount, name: p04-04-metrics, namespace: p04-04-ops}]
YAML
kubectl -n p04-04-ops create token p04-04-metrics --duration=3h >"$work/token"
install_kwok "$work/kwok" >kwok-install.log 2>&1 || { tail -8 kwok-install.log; return 1; }
grep -v '^customresourcedefinition\|^serviceaccount\|^clusterrole\|^service/\|^configmap\|^flowschema\|^stage\.' kwok-install.log
echo
each <<'CMD'
kubectl auth can-i get /metrics --as=system:serviceaccount:p04-04-ops:p04-04-metrics
kubectl auth can-i get /configz --as=system:serviceaccount:p04-04-ops:p04-04-metrics
CMD
check "the metrics token may read /metrics" [ "$(kubectl auth can-i get /metrics --as=system:serviceaccount:p04-04-ops:p04-04-metrics)" = yes ]
check "the metrics token may not read /configz" [ "$(kubectl auth can-i get /configz --as=system:serviceaccount:p04-04-ops:p04-04-metrics)" = no ]
each <<'CMD'
kubectl -n p04-04-kwok get deploy,pod -o wide | cut -c1-110
kubectl -n p04-04-kwok get pod -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
kubectl get stages.kwok.x-k8s.io
CMD

echo '## step 4: the same 12 Pods through each profile, counted per fake node'
ns_yaml p04-04-pack | kubectl apply -f - >/dev/null
fake_nodes kwok-a 6 4 8Gi pack | kubectl apply -f - >/dev/null
wait_until 120 sh -c "[ \$(kubectl get nodes -l group=pack --no-headers | grep -c ' Ready') = 6 ]" || { echo "the fake nodes never became Ready"; return 1; }
each <<'CMD'
kubectl get nodes -l group=pack
CMD
# place SCHEDULER NAME [keep]: 12 Pods of 500m through one profile, then the per-node count (LAST_MAX is the largest).
place() {
  fake_deploy "$2" p04-04-pack 12 "$1" 500m pack | kubectl apply -f - >/dev/null
  wait_until 120 sh -c "[ \"\$(kubectl -n p04-04-pack get deploy $2 -o jsonpath='{.status.readyReplicas}')\" = 12 ]"
  echo "\$ kubectl -n p04-04-pack get pods   # profile $1: Pods per node"; by_node p04-04-pack; echo
  LAST_MAX=$(by_node p04-04-pack | sort -rn | head -1 | cut -d' ' -f1)
  [ -n "$3" ] && return
  kubectl -n p04-04-pack delete deploy "$2" --wait=true >/dev/null; wait_until 60 sh -c "[ \$(kubectl -n p04-04-pack get pods --no-headers | wc -l) = 0 ]"
}
echo '## step 4a: schedulerName default-scheduler spreads them (LeastAllocated plus the default spread)'
place default-scheduler web-default; check "the default profile spreads 12 Pods 2 to a node" [ "$LAST_MAX" = 2 ]
echo '## step 4b: binpack-scheduler with only MostAllocated set: the other score plugins still pull'
place binpack-scheduler web-pack-v1
echo '## step 4c: the second profile with PodTopologySpread and NodeResourcesBalancedAllocation off in score'
sched_config v2 | docker exec -i "$CP" sh -c 'cat >/etc/kubernetes/scheduler-config.yaml'
sched_restart
place binpack-scheduler web-pack-v2 keep; check "the packing profile fills one node first (the most any node holds is 7: 3.5 CPU, with kindnet's 100m, of 4)" [ "$LAST_MAX" = 7 ]

echo '## step 5: explaining a placement from the scheduler log at -v=10, on the state above'
sched_verbosity 10
for pr in default-scheduler binpack-scheduler; do
  fake_pod "probe-${pr%-scheduler}" p04-04-pack system-cluster-critical 500m pack | sed "s/^  priorityClassName: .*/  schedulerName: $pr/" | kubectl apply -f - >/dev/null
done
wait_until 60 sh -c "[ \$(kubectl -n p04-04-pack get pods -l '!app' --no-headers | grep -c Running) = 2 ]"
each <<'CMD'
by_node p04-04-pack
kubectl -n p04-04-pack get pods probe-default probe-binpack -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,NODE:.spec.nodeName
CMD
for pr in default binpack; do
  run <<CMD
kubectl -n kube-system logs kube-scheduler-$CP --since=300s | grep "p04-04-pack/probe-$pr" | grep -E 'final score|plugin="NodeResourcesFit"' | sed -E 's/^.*"(Calculated node.s final score|Plugin scored node) for pod" pod="[^"]*" (plugin="[^"]*" )?node="([^"]*)" score=([0-9]+).*/\1 \2\3 score=\4/' | sort | uniq
CMD
done
sched_verbosity 2
kubectl -n p04-04-pack delete pod probe-default probe-binpack >/dev/null; kubectl -n p04-04-pack delete deploy web-pack-v2 >/dev/null
wait_until 60 sh -c "[ \$(kubectl -n p04-04-pack get pods --no-headers | wc -l) = 0 ]"
echo '## step 6 (deliberate): a Pod that fits no node, the event text, and a QueueingHint requeue'
kubectl create priorityclass p04-04-low --value=100 --description='lab: evictable' >/dev/null
kubectl create priorityclass p04-04-high --value=1000 --description='lab: preempts' >/dev/null
fake_pod too-big p04-04-pack p04-04-low 6 pack | kubectl apply -f - >/dev/null
wait_until 60 sh -c "kubectl -n p04-04-pack get events --field-selector reason=FailedScheduling -o name | grep -q ."
each <<'CMD'
kubectl -n p04-04-pack get pod too-big
kubectl -n p04-04-pack get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
smetrics | grep -E '^scheduler_(pending_pods|unschedulable_pods)\{'
CMD
echo "A new 8 CPU fake node arrives; watch how long the Pending Pod waits."
fake_nodes kwok-big 1 8 16Gi pack | kubectl apply -f - >/dev/null
t0=$SECONDS; wait_until 60 sh -c "kubectl -n p04-04-pack get pod too-big -o jsonpath='{.status.phase}' | grep -q Running"
echo "the Pod was Running $((SECONDS-t0)) second(s) after the node was applied"; echo
each <<'CMD'
kubectl -n p04-04-pack get pod too-big -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
smetrics | grep -E '^scheduler_queueing_hint_execution_duration_seconds_count\{.*NodeResourcesFit' | head -3
CMD
kubectl -n p04-04-pack delete pod too-big --wait=false >/dev/null

echo '## step 7: preemption on a 3 CPU fake node (a 2 CPU Pod fills it), and the metrics it leaves'
fake_nodes kwok-pre 1 3 4Gi pre | kubectl apply -f - >/dev/null
wait_until 60 sh -c "kubectl get node kwok-pre-1 --no-headers | grep -q ' Ready'"
fake_pod low p04-04-pack p04-04-low 2 pre | kubectl apply -f - >/dev/null
wait_until 60 sh -c "kubectl -n p04-04-pack get pod low -o jsonpath='{.status.phase}' | grep -q Running"
fake_pod high p04-04-pack p04-04-high 2 pre | kubectl apply -f - >/dev/null
wait_until 60 sh -c "kubectl -n p04-04-pack get pod high -o jsonpath='{.status.phase}' | grep -q Running"
each <<'CMD'
kubectl -n p04-04-pack get pods low high
kubectl -n p04-04-pack get events --sort-by=.lastTimestamp -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | grep -E 'Preempt|low|high' | cut -c1-200
smetrics | grep -E '^scheduler_(preemption_attempts_total|preemption_victims_(sum|count)|preemption_goroutines_execution_total)'
CMD
kubectl -n p04-04-pack delete pod high --wait=false >/dev/null

echo '## step 8: GPU capacity on fake nodes: four nodes of 8 GPUs, ten Pods of 2 GPUs, then a Pod that wants a whole node'
fake_nodes kwok-g 4 16 128Gi gpu 8 | kubectl apply -f - >/dev/null
wait_until 60 sh -c "[ \$(kubectl get nodes -l group=gpu --no-headers | grep -c ' Ready') = 4 ]"
each <<'CMD'
kubectl get nodes -l group=gpu -o custom-columns=NAME:.metadata.name,GPU:.status.allocatable.nvidia\\.com/gpu,CPU:.status.allocatable.cpu
CMD
# gpu_try SCHEDULER NAME: ten Pods of 2 GPUs through one profile, then one Pod of 8 GPUs through the same profile.
gpu_try() {
  fake_deploy "$2" p04-04-pack 10 "$1" 100m gpu 2 | kubectl apply -f - >/dev/null
  wait_until 60 sh -c "[ \"\$(kubectl -n p04-04-pack get deploy $2 -o jsonpath='{.status.readyReplicas}')\" = 10 ]"
  echo "\$ kubectl -n p04-04-pack get pods -l app=$2   # $1: Pods of 2 GPUs per node"; by_node p04-04-pack "app=$2"; echo
  fake_pod big p04-04-pack p04-04-low 1 gpu 8 | sed "s/^  priorityClassName: .*/  schedulerName: $1/" | kubectl apply -f - >/dev/null
  sleep 10; BIG_PHASE=$(kubectl -n p04-04-pack get pod big -o jsonpath='{.status.phase}')
  echo "\$ kubectl -n p04-04-pack get pod big   # 8 GPUs, $1"; kubectl -n p04-04-pack get pod big --no-headers | cut -c1-60
  kubectl -n p04-04-pack get events --field-selector involvedObject.name=big,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}' | cut -c1-200; echo
  kubectl -n p04-04-pack delete pod big >/dev/null; kubectl -n p04-04-pack delete deploy "$2" >/dev/null
  wait_until 60 sh -c "[ \$(kubectl -n p04-04-pack get pods --no-headers | wc -l) = 0 ]"
}
gpu_try default-scheduler gpu-default; check "spread over the GPU nodes, the 8-GPU Pod stays Pending" [ "$BIG_PHASE" = Pending ]
gpu_try binpack-scheduler gpu-pack; check "packed, a node is free and the 8-GPU Pod runs" [ "$BIG_PHASE" = Running ]

# scale_to N: scale the Deployment of fake Pods and report how long N Pods take to be Running.
ready_is() { [ "$(kubectl -n p04-04-scale get deploy load -o jsonpath='{.status.readyReplicas}')" = "${1#0}" ]; }
scale_to() { local t=$SECONDS; kubectl -n p04-04-scale scale deploy/load --replicas="$1" >/dev/null; wait_until 600 ready_is "$1"; echo "$1 Pods Running after $((SECONDS-t)) seconds"; echo; }
mean_attempt() { smetrics | awk '/^scheduler_scheduling_attempt_duration_seconds_(sum|count)\{profile="default-scheduler",result="scheduled"/{a[$1~/sum/]=$2} END{printf "mean scheduling attempt: %.2f s over %d Pods\n", a[1]/a[0], a[0]}'; }
echo "## step 8: $PODS Pods on $NODES fake nodes, with the scheduler's default client rate limit, then with a higher one"
t0=$SECONDS; fake_nodes kwok-s "$NODES" 32 128Gi scale | kubectl apply -f - >/dev/null
wait_until 300 sh -c "[ \$(kubectl get nodes -l group=scale --no-headers | grep -c ' Ready') = $NODES ]" || { echo "the scale nodes never became Ready"; return 1; }
echo "$NODES fake nodes were applied and Ready after $((SECONDS-t0)) seconds"; echo
ns_yaml p04-04-scale | kubectl apply -f - >/dev/null
fake_deploy load p04-04-scale 0 default-scheduler 100m scale | kubectl apply -f - >/dev/null
each <<'CMD'
sched_summary
scale_to "$PODS"
sched_summary
mean_attempt
by_node p04-04-scale | awk '{n++; s+=$1; if(!min||$1<min)min=$1; if($1>max)max=$1} END{print n " nodes hold Pods; per node: min " min ", max " max ", mean " s/n}'
CMD
check "all $PODS fake Pods are Running" ready_is "$PODS"
echo "The scheduler's client-go limit (clientConnection qps 50, burst 100 by default) caps its bind calls. Raise it, restart, and run it again."
scale_to 0
sched_config v2 | sed 's/^  kubeconfig: \(.*\)$/  kubeconfig: \1\n  qps: 300\n  burst: 600/' | docker exec -i "$CP" sh -c 'cat >/etc/kubernetes/scheduler-config.yaml'
sched_restart
each <<'CMD'
docker exec "$CP" grep -A2 clientConnection /etc/kubernetes/scheduler-config.yaml
scale_to "$PODS"
mean_attempt
CMD
echo "the control plane while it holds $PODS fake Pods on $NODES fake nodes"
each <<'CMD'
kubectl get --raw /metrics | grep -E '^(apiserver_storage_objects|etcd_db_total_size_in_bytes)' | grep -E 'pods|nodes|etcd_db'
docker exec "$CP" sh -c 'for d in /proc/[0-9]*; do c=$(cat $d/comm 2>/dev/null); case $c in kube-apiserver|etcd|kube-scheduler|kube-controller|kubelet) echo "$c $(grep VmRSS $d/status | tr -s " " | cut -d" " -f2) kB";; esac; done'
footprint "$CP"
CMD
kubectl delete ns p04-04-scale --timeout=300s >/dev/null 2>&1; kubectl delete nodes -l group=scale --wait=false >/dev/null

echo '## step 9: duplicates the scheduler never revisits, and the descheduler Job'
ns_yaml p04-04-dup | kubectl apply -f - >/dev/null
ns_yaml p04-04-desched | kubectl apply -f - >/dev/null
fake_nodes kwok-d 4 4 8Gi dup | kubectl apply -f - >/dev/null
wait_until 120 sh -c "[ \$(kubectl get nodes -l group=dup --no-headers | grep -c ' Ready') = 4 ]"
kubectl cordon kwok-d-2 kwok-d-3 kwok-d-4 >/dev/null
fake_deploy dup p04-04-dup 8 default-scheduler 100m dup | kubectl apply -f - >/dev/null
wait_until 120 sh -c "[ \"\$(kubectl -n p04-04-dup get deploy dup -o jsonpath='{.status.readyReplicas}')\" = 8 ]"
kubectl uncordon kwok-d-2 kwok-d-3 kwok-d-4 >/dev/null; sleep 20
echo '$ kubectl -n p04-04-dup get pods   # 20 seconds after the other three nodes opened: Pods per node'; by_node p04-04-dup; echo
# desched_job NAME EVICTOR_ARGS: run the descheduler once, with RemoveDuplicates limited to p04-04-dup.
desched_job() {
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: $1, namespace: p04-04-desched}
data:
  policy.yaml: |
    apiVersion: descheduler/v1alpha2
    kind: DeschedulerPolicy
    profiles:
      - name: duplicates
        pluginConfig:
          - name: DefaultEvictor
            args: $2
          - name: RemoveDuplicates
            args:
              namespaces: {include: [p04-04-dup]}
        plugins:
          balance: {enabled: [RemoveDuplicates]}
---
apiVersion: batch/v1
kind: Job
metadata: {name: $1, namespace: p04-04-desched}
spec:
  backoffLimit: 0
  template:
    spec:
      serviceAccountName: descheduler
      restartPolicy: Never
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: descheduler
          image: $DESCHED_IMG # $DESCHED_V
          command: [/bin/descheduler]
          args: [--policy-config-file, /policy/policy.yaml, --cert-dir, /tmp, --v, "4"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: policy, mountPath: /policy, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: policy, configMap: {name: $1}}, {name: tmp, emptyDir: {}}]
YAML
kubectl -n p04-04-desched wait --for=condition=complete "job/$1" --timeout=240s >/dev/null 2>&1
}
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: descheduler, namespace: p04-04-desched}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-04-descheduler}
rules:
  - {apiGroups: [events.k8s.io], resources: [events], verbs: [create, update]}
  - {apiGroups: [""], resources: [nodes, namespaces, pods, persistentvolumeclaims], verbs: [get, watch, list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [scheduling.k8s.io], resources: [priorityclasses], verbs: [get, watch, list]}
  - {apiGroups: [policy], resources: [poddisruptionbudgets], verbs: [get, watch, list]}
  - {apiGroups: [coordination.k8s.io], resources: [leases], verbs: [create, update]}
  - {apiGroups: [coordination.k8s.io], resources: [leases], resourceNames: [descheduler], verbs: [get, patch, delete]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-04-descheduler}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-04-descheduler}
subjects: [{kind: ServiceAccount, name: descheduler, namespace: p04-04-desched}]
YAML
echo '## step 9 (role check): the descheduler may evict Pods and may not delete them'
each <<'CMD'
kubectl auth can-i create pods --subresource=eviction -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler
kubectl auth can-i delete pods -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler
CMD
check "the descheduler may evict Pods" [ "$(kubectl auth can-i create pods --subresource=eviction -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler)" = yes ]
check "the descheduler may not delete Pods" [ "$(kubectl auth can-i delete pods -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler)" = no ]
dlog() { kubectl -n p04-04-desched logs "job/$1" | grep -vE 'Processing node|Adjusting|Average occurrence' | sed -E 's/^[IEW][0-9]+ [0-9:.]+ +[0-9]+ //' | cut -c1-200 | tail -"${2:-6}"; }
echo '## step 9a: the descheduler with its default evictor: the baseline'"'"'s emptyDir /tmp counts as local storage'
desched_job default '{}'
each <<'CMD'
dlog default 5
by_node p04-04-dup
CMD
echo '## step 9b: the same policy with PodsWithLocalStorage switched off for the evictor (RemoveDuplicates stays on p04-04-dup only)'
desched_job evict-emptydir '{podProtections: {defaultDisabled: [PodsWithLocalStorage]}}'
wait_until 120 sh -c "[ \"\$(kubectl -n p04-04-dup get deploy dup -o jsonpath='{.status.readyReplicas}')\" = 8 ]"
each <<'CMD'
dlog evict-emptydir 8
by_node p04-04-dup
CMD
check "no node holds more than 2 of the 8 duplicates after the run" sh -c "[ \"\$(kubectl -n p04-04-dup get pods -o jsonpath='{range .items[*]}{.spec.nodeName}{\"\\n\"}{end}' | sort | uniq -c | sort -rn | head -1 | awk '{print \$1}')\" -le 2 ]"
echo '## part A footprint'
each <<'CMD'
footprint "$CP"
echo "peak of the node container since it started: $(( $(docker exec "$CP" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB"
CMD
kind delete cluster --name "$A" >/dev/null 2>&1
}

part_b() {
echo '## part B: Karpenter v1.15.2 with its KWOK provider, built from a pinned clone'
export KUBECONFIG="$work/kc-b"
CP=$B-control-plane
cat >kind-b.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $B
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
echo "## step 10: a second, fresh cluster; nothing of Karpenter may exist in it"
t0=$SECONDS
make_cluster kind-b.yaml || return 1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
cp_ready "$CP"; echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo
each <<'CMD'
kubectl api-resources --api-group=karpenter.sh --no-headers | wc -l
kubectl get deploy -A --no-headers | grep -ci karpenter
kubectl taint nodes "$CP" CriticalAddonsOnly:NoSchedule
CMD

echo "## step 11: the clone at the pinned tag, and the toolchain it asks for"
git clone -q --depth 1 --branch "$KARPENTER_V" https://github.com/kubernetes-sigs/karpenter karpenter-src 2>&1 | tail -2
[ -d karpenter-src ] || return 1
each <<'CMD'
git -C karpenter-src rev-parse HEAD
grep -E '^go ' karpenter-src/go.mod
ls karpenter-src/kwok
CMD
F0=$FAILS
check "the clone is the pinned commit" sh -c "[ \"\$(git -C karpenter-src rev-parse HEAD)\" = $KARPENTER_COMMIT ]"
check "the golang image is the version go.mod asks for" sh -c "docker run --rm --entrypoint go $GOLANG_IMG version | grep -q \"go\$(grep -E '^go ' karpenter-src/go.mod | cut -d' ' -f2) \""
[ "$FAILS" = "$F0" ] || { echo "an integrity check failed; nothing is built"; return 1; }
get "kubectl $KUBECTL_V (linux)" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl" "$CK_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl.sha256" ctools/kubectl || return 1
get "ko $KO_V" "https://github.com/ko-build/ko/releases/download/$KO_V/ko_${KO_V#v}_Linux_$KO_ARCH.tar.gz" "$KO_SHA" "https://github.com/ko-build/ko/releases/download/$KO_V/checksums.txt|ko_${KO_V#v}_Linux_$KO_ARCH.tar.gz" ko.tgz && tar -xzf ko.tgz -C ctools ko
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-linux-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-linux-$arch.tar.gz.sha256sum" helm.tgz && tar -xzf helm.tgz --strip-components=1 -C ctools "linux-$arch/helm"
docker create --name p04-04-dockercli "$DOCKERCLI_IMG" >/dev/null && docker cp p04-04-dockercli:/usr/local/bin/docker ctools/docker >/dev/null && docker rm p04-04-dockercli >/dev/null
chmod +x ctools/*
[ -x ctools/ko ] && [ -x ctools/helm ] && [ -x ctools/docker ] && [ -x ctools/kubectl ] || { echo "a build tool is missing"; return 1; }
echo

# mk COMMAND...: run COMMAND in the pinned golang image, in Karpenter's clone, with the Docker socket and this
# cluster's kubeconfig. KWOK_REPO=kind.local and KIND_CLUSTER_NAME are the two variables its README names for kind.
mk() {
  docker run --rm --name p04-04-ko-build --network host -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$work/karpenter-src:/src" -v "$work/ctools:/ctools:ro" -v "$KUBECONFIG:/kubeconfig:ro" -w /src \
    -e KUBECONFIG=/kubeconfig -e PATH=/ctools:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e KWOK_REPO=kind.local -e KIND_CLUSTER_NAME="$B" -e HELM_OPTS -e KO_DEFAULTBASEIMAGE="$KO_BASE" \
    -e GOMAXPROCS=3 -e GOMEMLIMIT=1800MiB -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
    "$GOLANG_IMG" sh -c "$* ; rc=\$?; chown -R $(id -u):$(id -g) /src; echo \"container memory peak: \$(( \$(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB\"; exit \$rc"
}
echo "## step 12: make install-kwok, then make apply (build with ko into the kind node, install the chart)"
ns_yaml p04-04-karpenter | kubectl apply -f - >/dev/null
t0=$SECONDS
echo '$ make install-kwok'
mk make install-kwok >install-kwok.log 2>&1; rc=$?; echo "exit=$rc"; tail -3 install-kwok.log; echo
[ "$rc" = 0 ] || return 1
# Lab-sized chart values. Setting HELM_OPTS replaces the Makefile's default (1 CPU, 1Gi and three
# --set settings.featureGates.*=true lines), so the two gates the chart leaves without a default are
# set here: its Deployment template renders StaticCapacity and CapacityBuffer from empty values.
export HELM_OPTS="--set logLevel=info --set controller.resources.requests.cpu=250m --set controller.resources.requests.memory=512Mi --set controller.resources.limits.memory=1Gi --set settings.featureGates.staticCapacity=false --set settings.featureGates.capacityBuffer=false"
t1=$SECONDS
echo '$ make -o verify KARPENTER_NAMESPACE=p04-04-karpenter IMG_DIGEST= apply   # -o skips code generation and linters; IMG_DIGEST= because ko prints no digest for kind'
mk make -o verify KARPENTER_NAMESPACE=p04-04-karpenter IMG_DIGEST= apply >apply.log 2>&1; rc=$?; echo "exit=$rc"
[ "$rc" = 0 ] || { tail -15 apply.log | sed 's/@v/ v/g' | cut -c1-200; return 1; }
grep -E 'kind.local|Published|Loading|STATUS|Release|rror' apply.log | cut -c1-200 | tail -8
echo "make apply took $((SECONDS-t1)) seconds"; grep 'container memory peak' apply.log; echo
kubectl -n p04-04-karpenter rollout status deploy/karpenter --timeout=180s 2>&1 | tail -1
kubectl -n kube-system rollout status deploy/kwok-controller-a --timeout=120s 2>&1 | tail -1
each <<'CMD'
kubectl -n p04-04-karpenter get deploy,pod -o wide | cut -c1-120
kubectl -n kube-system get deploy | grep -E 'kwok|NAME'
kubectl get crd | grep -E 'karpenter|NAME' | cut -c1-80
CMD
karp_ready() { [ "$(kubectl -n p04-04-karpenter get deploy karpenter -o jsonpath='{.status.readyReplicas}')" = 1 ]; }
check "the Karpenter controller is Ready" karp_ready
check "the KWOK controller of the recipe is Ready" [ "$(kubectl -n kube-system get deploy kwok-controller-a -o jsonpath='{.status.readyReplicas}')" = 1 ]
if ! karp_ready; then
  echo "Karpenter did not become Ready: its last log lines and the Pod's state"
  kubectl -n p04-04-karpenter logs deploy/karpenter --previous --tail=20 2>&1 | sed 's/@v/ v/g' | cut -c1-300
  kubectl -n p04-04-karpenter get pod -l app.kubernetes.io/name=karpenter -o jsonpath='{.items[0].status.containerStatuses[0].lastState}{"\n"}' | cut -c1-300
  return 1
fi

echo '## step 13: a NodePool and a KWOKNodeClass, then Pods Pending that Karpenter turns into fake nodes'
cat >nodepool.yaml <<YAML
apiVersion: karpenter.sh/v1
kind: NodePool
metadata: {name: default}
spec:
  template:
    spec:
      requirements:
        - {key: kubernetes.io/arch, operator: In, values: [amd64]}
        - {key: kubernetes.io/os, operator: In, values: [linux]}
        - {key: karpenter.sh/capacity-type, operator: In, values: [on-demand]}
        - {key: karpenter.kwok.sh/instance-family, operator: In, values: [s]}
        - {key: karpenter.kwok.sh/instance-cpu, operator: In, values: ["4"]}
      nodeClassRef: {group: karpenter.kwok.sh, kind: KWOKNodeClass, name: default}
      expireAfter: 720h
  limits: {cpu: "16"}
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 10s
    budgets: [{nodes: "100%"}]
---
apiVersion: karpenter.kwok.sh/v1alpha1
kind: KWOKNodeClass
metadata: {name: default}
YAML
ns_yaml p04-04-app | kubectl apply -f - >/dev/null
cat >inflate.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: inflate, namespace: p04-04-app}
spec:
  replicas: 5
  selector: {matchLabels: {app: inflate}}
  template:
    metadata: {labels: {app: inflate}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $PAUSE
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: "1", memory: 64Mi}, limits: {memory: 64Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
each <<'CMD'
kubectl apply -f nodepool.yaml
kubectl apply -f inflate.yaml
CMD
running() { kubectl -n p04-04-app get pods --no-headers 2>/dev/null | grep -c ' Running '; }
nodes() { kubectl get nodes -l karpenter.sh/nodepool=default --no-headers 2>/dev/null | wc -l | tr -d ' '; }
t0=$SECONDS; wait_until 120 sh -c "[ \"\$(kubectl -n p04-04-app get pods --no-headers | grep -c ' Running ')\" = 5 ]"
echo "5 Pods Running on $(nodes) Karpenter nodes $((SECONDS-t0)) seconds after the Deployment was applied"; echo
each <<'CMD'
kubectl get nodeclaims -o custom-columns='NAME:.metadata.name,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,CAPACITY:.metadata.labels.karpenter\.sh/capacity-type,READY:.status.conditions[?(@.type=="Ready")].status'
kubectl get nodes -l karpenter.sh/nodepool=default -o custom-columns='NAME:.metadata.name,CPU:.status.allocatable.cpu,PODS:.status.allocatable.pods,ZONE:.metadata.labels.topology\.kubernetes\.io/zone'
kubectl -n p04-04-app get pods -o wide | cut -c1-110
CMD
check "5 Pods run on fake nodes Karpenter made" sh -c "[ \"\$(kubectl -n p04-04-app get pods --no-headers | grep -c ' Running ')\" = 5 ]"

echo '## step 14: a NodePool limit refuses more nodes (deliberate: 20 Pods against limits.cpu 16)'
kubectl -n p04-04-app scale deploy/inflate --replicas=20 >/dev/null
sleep 45
each <<'CMD'
kubectl -n p04-04-app get pods --no-headers | awk '{c[$3]++} END{for(k in c) print c[k], k}'
kubectl get nodepool default -o jsonpath='{.status.resources}{"\n"}'
kubectl -n p04-04-app get events --field-selector reason=FailedScheduling -o jsonpath='{.items[-1:].message}{"\n"}' | cut -c1-230
kubectl get events -A --field-selector involvedObject.kind=NodePool -o custom-columns=REASON:.reason,MESSAGE:.message | head -4 | cut -c1-200
CMD

echo '## step 15: consolidation: the Deployment shrinks to 1 Pod and empty nodes go after consolidateAfter (10s)'
kubectl -n p04-04-app scale deploy/inflate --replicas=1 >/dev/null
t0=$SECONDS
for i in 1 2 3 4 5 6; do printf 'after %3s s: %s Karpenter nodes, %s NodeClaims\n' $((SECONDS-t0)) "$(nodes)" "$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l | tr -d ' ')"; sleep 10; done; echo
each <<'CMD'
kubectl get events -A --field-selector reason=DisruptionTerminating -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | head -5 | cut -c1-200
kubectl get nodeclaims -o custom-columns='NAME:.metadata.name,CONSOLIDATABLE:.status.conditions[?(@.type=="Consolidatable")].status'
CMD
check "consolidation left fewer nodes than the limit allowed" sh -c "[ \"\$(kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l)\" -lt 4 ]"

echo '## step 16: a disruption budget of 0 holds an empty node past consolidateAfter, then 100% releases it'
kubectl patch nodepool default --type=merge -p '{"spec":{"disruption":{"budgets":[{"nodes":"0"}]}}}' >/dev/null
kubectl -n p04-04-app scale deploy/inflate --replicas=0 >/dev/null
sleep 60
each <<'CMD'
kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l
kubectl get nodeclaims -o custom-columns='NAME:.metadata.name,CONSOLIDATABLE:.status.conditions[?(@.type=="Consolidatable")].status'
kubectl get events -A --field-selector reason=DisruptionBlocked -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | head -3 | cut -c1-200
CMD
check "the budget kept an empty node for a minute" sh -c "[ \"\$(kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l)\" -ge 1 ]"
kubectl patch nodepool default --type=merge -p '{"spec":{"disruption":{"budgets":[{"nodes":"100%"}]}}}' >/dev/null
t0=$SECONDS; wait_until 120 sh -c "[ \"\$(kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l)\" = 0 ]"
echo "the budget was set to 100% and the last node was gone $((SECONDS-t0)) seconds later"; echo
check "the empty node went once the budget allowed it" sh -c "[ \"\$(kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l)\" = 0 ]"

echo '## part B footprint'
each <<'CMD'
footprint "$CP"
echo "peak of the node container since it started: $(( $(docker exec "$CP" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB"
CMD
kind delete cluster --name "$B" >/dev/null 2>&1
}
[ "${LAB_PART:-AB}" != B ] && { part_a || echo "part A stopped early"; }
[ "${LAB_PART:-AB}" = B -o "${LAB_PART:-AB}" = AB ] && { part_b || echo "part B stopped early"; }
echo
[ "$FAILS" = 0 ] && echo "result: every check passed" || echo "result: $FAILS check(s) FAILED"
