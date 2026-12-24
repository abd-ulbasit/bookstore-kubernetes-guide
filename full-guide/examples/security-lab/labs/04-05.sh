#!/usr/bin/env bash
# Chapter 04.05: a scheduler plugin in Go, and native gang scheduling. Tier A (kind).
#
# What it shows. The module examples/scheduler-plugin is kube-scheduler with one
# plugin, GPUWholeNode, compiled in. The lab tests and builds it (measuring the
# build), runs it as a second scheduler with its own ServiceAccount and lease,
# and limits who may use it with a ValidatingAdmissionPolicy. On KWOK fake GPU
# nodes it compares the plugin with NodeResourcesFit (MostAllocated and
# RequestedToCapacityRatio) on the same Pods, measures how long a rejected Pod
# waits under right and wrong queueing registrations, and lets two schedulers
# fill the same nodes at once. Then two gangs share a cluster that fits one:
# first without the PodGroup API, then on a second cluster with the
# GenericWorkload feature gate and the scheduling.k8s.io/v1beta1 API group.
#
# What it creates. Two kind clusters of its own, p04-05-sched and p04-05-gang
# (one control-plane node each, one after the other, in their own kubeconfig
# files), so no cluster of yours is touched; it refuses to run if either name
# exists. Namespaces are p04-05-* labelled restricted and every real workload
# carries the section 1 baseline. It also creates two Docker volumes
# (p04-05-gomod, p04-05-gocache) and the image bookstore/gpu-scheduler:lab.
# Everything is removed when the script exits. Nothing reaches a cloud account.
# The fake nodes have no kubelet: a result on them is a scheduling result only.
#
# The clusters. etcd runs with unsafe-no-fsync: the lab clusters are disposable.
# Never set it on a cluster whose data you need.
#
# Run it with bash; the file is not marked executable. It needs a local Docker
# engine, curl and python3. LAB_ONLY="pack requeue"
# runs the named steps with the set-up they need; unset runs everything.
# The steps that fail on purpose are labelled "deliberate".
set +e

# Read commands from stdin, print each exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
ok() { echo "check: $1: ok"; }
bad() { echo "check: $1: FAILED"; FAILS=$((FAILS+1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
die() { echo "FAILED: $*"; exit 1; }
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 KWOK_V=v0.8.0 STATICCHECK_V=v0.8.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PAUSE=registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
KWOK_DIGEST=sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
GOLANG_IMG=golang:1.26.12-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
A=p04-05-sched B=p04-05-gang
NS=p04-05-gpu
IMG=bookstore/gpu-scheduler:lab

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
MOD="$REPO/full-guide/examples/scheduler-plugin"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] && [ -f "$MOD/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
# The clusters and builds run on the local Docker engine only.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }

work=$(mktemp -d) || exit 1
mkdir "$work/bin"
export PATH="$work/bin:$PATH"
MADE_CLUSTERS= MADE_DOCKER=
cleanup() {
  local c
  for c in $MADE_CLUSTERS; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  if [ -n "$MADE_DOCKER" ]; then
    docker volume rm p04-05-gomod p04-05-gocache >/dev/null 2>&1
    docker image rm "$IMG" >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# get NAME URL PINNED_SHA256 DEST: download and compare with the pin; a file
# that does not match is removed and the script stops.
get() {
  curl -fsSL -o "$4" "$2" || die "$1: download failed"
  [ "$(sha256_of "$4")" = "$3" ] || { rm -f "$4"; die "$1: CHECKSUM MISMATCH"; }
  echo "$1: sha256 ${3:0:16}... matches the pin"
}
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) die "unsupported architecture" ;; esac
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) die "unsupported platform $os-$arch" ;;
esac

step_tools() {
  echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
  get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "$work/bin/kind"
  get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "$work/bin/kubectl"
  chmod +x "$work/bin/kind" "$work/bin/kubectl"
  local c
  for c in $A $B; do kind get clusters 2>/dev/null | grep -qx "$c" && die "a kind cluster named $c already exists; delete it first"; done
  docker image inspect "$IMG" >/dev/null 2>&1 && die "the image $IMG already exists; remove it first"
  MADE_DOCKER=1
}

# gorun CMD: run CMD in the pinned Go container, the module mounted read-only,
# held to 3 GiB so that a pass here means it fits a small machine.
gorun() { docker run --rm --memory=3g --memory-swap=3g -v "$MOD:/src:ro" -v p04-05-gomod:/go/pkg/mod -v p04-05-gocache:/root/.cache/go-build -w /src -e GOTOOLCHAIN=local "$GOLANG_IMG" bash -ec "$1"; }

step_build() {
  echo '## step 2: build the scheduler from an empty build cache, and measure it'
  run <<'CMD'
gorun 'go mod download' && echo "modules downloaded"
CMD
  run <<'CMD'
gorun 'start=$SECONDS; CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /tmp/gpu-scheduler ./cmd/gpu-scheduler; echo "go build: $((SECONDS-start)) s on $(nproc) CPUs"; echo "peak memory of the build container (limit 3072 MiB), page cache included: $(($(cat /sys/fs/cgroup/memory.peak)/1048576)) MiB"; ls -l /tmp/gpu-scheduler | awk "{print \"binary: \" int(\$5/1048576) \" MiB\"}"; echo "go.mod modules in the binary: $(go version -m /tmp/gpu-scheduler | grep -cE "^[[:space:]]+dep[[:space:]]")"'
CMD
  echo '## step 3: format, vet, tests under the race detector, and staticcheck'
  run <<'CMD'
gorun 'test -z "$(gofmt -l .)" && echo "gofmt: clean"; go vet ./... && echo "go vet: clean"' || bad "gofmt and vet"
CMD
  run <<'CMD'
gorun 'go test -race -count=1 -v ./internal/... 2>&1 | grep -E "^(=== RUN|--- |PASS|FAIL|ok)" | grep -v "=== RUN"' || bad "tests with -race"
CMD
  run <<'CMD'
gorun "go run honnef.co/go/tools/cmd/staticcheck@$STATICCHECK_V ./... && echo 'staticcheck: clean'" || bad "staticcheck"
CMD
  echo '## step 4: rebuild it. The reservation checks fail as shipped (deliberate), then pass with the sealed answer'
  run <<'CMD'
gorun 'bash rebuild/check.sh 2>&1 | grep -E "^\s+reservation|^(--- FAIL|FAIL|ok|rebuild)"; echo "exit=${PIPESTATUS[0]}"'
CMD
  run <<'CMD'
gorun 'cp -r /src /tmp/copy; cd /tmp/copy; base64 -d rebuild/answer/reservation.patch.b64 | git apply; bash rebuild/check.sh; echo "exit=$?"'
CMD
}

need_image() {
  docker image inspect "$IMG" >/dev/null 2>&1 && return
  echo '## step 5: the image, from the module Dockerfile'
  local t0=$SECONDS
  docker build -q -t "$IMG" "$MOD" >/dev/null || die "docker build"
  echo "docker build: $((SECONDS-t0)) s"
  run <<'CMD'
docker image ls "$IMG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'; docker image inspect "$IMG" --format 'runs as {{.Config.User}}, entrypoint {{.Config.Entrypoint}}'
CMD
}

# ---- kind clusters ----
# new_cluster NAME FEATURE_GATES_YAML
new_cluster() {
  local name=$1 ready=${3:-wait}
  cat >"$work/$name.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
$2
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
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}
YAML
  MADE_CLUSTERS="$MADE_CLUSTERS $name"
  export KUBECONFIG="$work/$name.kubeconfig"
  kind create cluster --name "$name" --config "$work/$name.yaml" >"$work/kind.log" 2>&1 || { tail -30 "$work/kind.log"; die "kind create $name"; }
  case "$(kubectl config current-context)" in kind-*) ;; *) die "the context is not a kind cluster" ;; esac
  CP=$name-control-plane
  [ "$ready" = wait ] || return 0
  kubectl wait --for=condition=Ready "node/$CP" --timeout=240s >/dev/null || die "node not Ready"
}

ns_yaml() {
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

# The pinned KWOK set-up of chapter 04.04, in namespace p04-05-kwok: the
# release's two files, a non-root user, a read-only root filesystem, no
# capabilities and the image by digest.
install_kwok() {
  local u=https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK_V d=$work/kwok
  mkdir -p "$d"
  get "kwok.yaml $KWOK_V" "$u/kwok.yaml" "$KWOK_YAML_SHA" "$d/kwok.yaml"
  get "stage-fast.yaml $KWOK_V" "$u/stage-fast.yaml" "$KWOK_STAGE_SHA" "$d/stage-fast.yaml"
  cat >"$d/config-patch.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: kwok, namespace: kube-system}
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
namespace: p04-05-kwok
resources: [kwok.yaml]
images:
  - {name: registry.k8s.io/kwok/kwok, digest: "$KWOK_DIGEST"}
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p04-05-kwok}
  - target: {kind: Deployment, name: kwok-controller}
    patch: |-
      - op: replace
        path: /spec/template/spec/containers/0/args
        value: ["--config=/etc/kwok/kwok.yaml", "--node-ip=\$(POD_IP)"]
      - op: replace
        path: /spec/template/spec/containers/0/volumeMounts
        value: [{name: kwok-config, mountPath: /etc/kwok, readOnly: true}, {name: tmp, mountPath: /tmp}]
      - {op: add, path: /spec/template/spec/volumes/-, value: {name: tmp, emptyDir: {}}}
      - {op: add, path: /spec/template/spec/automountServiceAccountToken, value: true}
      - {op: add, path: /spec/template/spec/securityContext, value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}}
      - {op: add, path: /spec/template/spec/containers/0/securityContext, value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}}
      - {op: add, path: /spec/template/spec/containers/0/resources, value: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 768Mi}}}
YAML
  ns_yaml p04-05-kwok | kubectl apply -f - >/dev/null
  { kubectl apply -k "$d" && kubectl apply -f "$d/stage-fast.yaml" && kubectl -n p04-05-kwok rollout status deploy/kwok-controller --timeout=240s; } >"$work/kwok.log" 2>&1 || { tail -20 "$work/kwok.log"; die "KWOK"; }
  echo "KWOK $KWOK_V is running in p04-05-kwok"
}

# ---- fake nodes and Pods ----
# node NAME GPUS GROUP [LABEL...]: a KWOK node, tainted so real Pods stay off.
# Each GPU comes with 4 CPU and 32 GiB in a Pod's requests; a node has that and
# 1 CPU and 4 GiB more, for the DaemonSet Pods that land on fake nodes too.
node() {
  local name=$1 gpus=$2 group=$3 extra=; shift 3
  local cpu=$((4*gpus+1)) mem=$((32*gpus+4))Gi
  local l; for l in "$@"; do extra="$extra, $l"; done
cat <<YAML
apiVersion: v1
kind: Node
metadata:
  name: $name
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, group: "$group", size: "$gpus", kubernetes.io/hostname: $name, kubernetes.io/os: linux, kubernetes.io/arch: amd64$extra}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "$cpu", memory: $mem, pods: "110", nvidia.com/gpu: "$gpus"}
  allocatable: {cpu: "$cpu", memory: $mem, pods: "110", nvidia.com/gpu: "$gpus"}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
---
YAML
}
BURNT='gpu.bookstore.example/burn-in: passed'
# pod NAME SCHEDULER GPUS SELECTOR [EXTRA_SPEC_LINE]: a Pod with the baseline.
pod() {
  local cpu=100m mem=16Mi
  [ "$3" -gt 0 ] && cpu=$((4*$3)) mem=$((32*$3))Gi
cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: "${1%-*}"}}
spec:
  schedulerName: $2
  ${5:-}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  nodeSelector: {$4}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers:
    - name: app
      image: $PAUSE
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "$cpu", memory: $mem}, limits: {memory: $mem, nvidia.com/gpu: $3}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
YAML
}
k() { kubectl -n $NS "$@"; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}'; }
# settled NAME: the scheduler has decided, one way or the other.
settled() {
  local j; j=$(k get pod "$1" -o jsonpath='{.spec.nodeName}|{.status.conditions[?(@.type=="PodScheduled")].status}')
  [ -n "${j%%|*}" ] || [ "${j#*|}" = False ]
}
# place NAME SCHEDULER GPUS SELECTOR: create one Pod and wait for the decision.
place() { pod "$@" | kubectl apply -f - >/dev/null || die "apply $1"; wait_until 60 settled "$1" || echo "no decision for $1"; }
# gpus_by_node GROUP: "node used/total" for every node of the group.
gpus_by_node() {
  { kubectl get nodes -l group="$1" -o jsonpath='{range .items[*]}node {.metadata.name} {.status.allocatable.nvidia\.com/gpu}{"\n"}{end}'
    k get pods -o jsonpath='{range .items[*]}pod {.spec.nodeName} {.spec.containers[0].resources.limits.nvidia\.com/gpu}{"\n"}{end}'
  } | awk '$1=="node"{t[$2]=$3; o[++n]=$2} $1=="pod"&&NF==3{u[$2]+=$3} END{for(i=1;i<=n;i++) printf "%s=%d/%d ", o[i], u[o[i]], t[o[i]]; print ""}'
}
clear_pods() { k delete pods --all --grace-period=0 --wait=true --timeout=120s >/dev/null 2>&1; wait_until 120 sh -c "[ -z \"\$(kubectl -n $NS get pods -o name)\" ]" || echo "pods left behind"; }

# nodes_ready SELECTOR: Ready, and free of the not-ready taint that a new node
# carries until the node controller removes it.
nodes_ready() {
  kubectl wait --for=condition=Ready nodes -l "$1" --timeout=120s >/dev/null || die "fake nodes"
  wait_until 60 sh -c "! kubectl get nodes -l '$1' -o jsonpath='{.items[*].spec.taints[*].key}' | grep -q not-ready" || die "fake nodes keep the not-ready taint"
}

# ---- cluster A: the second scheduler ----
# profile NAME PLUGIN SCORE [ARGS]: an extra, lab-only profile. PLUGIN is the
# filter variant, SCORE the one score plugin ("" for none).
profile() {
  local score=; [ -n "$3" ] && score="{name: $3, weight: 1}"
cat <<YAML
      - schedulerName: $1
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: $2}]
          score:
            disabled: [{name: "*"}]
            enabled: [$score]
YAML
  if [ -n "${4:-}" ]; then echo "        pluginConfig: [{name: NodeResourcesFit, args: {scoringStrategy: $4}}]"; fi
}
lab_config() {
  cat "$MOD/deploy/config.yaml"
  profile gpu-mostallocated GPUWholeNode NodeResourcesFit '{type: MostAllocated, resources: [{name: nvidia.com/gpu, weight: 1}]}'
  profile gpu-ratio GPUWholeNode NodeResourcesFit '{type: RequestedToCapacityRatio, resources: [{name: nvidia.com/gpu, weight: 1}], requestedToCapacityRatio: {shape: [{utilization: 0, score: 0}, {utilization: 50, score: 2}, {utilization: 100, score: 10}]}}'
  profile gpu-noevents GPUWholeNodeNoEvents ''
  profile gpu-skips GPUWholeNodeSkips ''
  profile gpu-nointerface GPUWholeNodeNoInterface ''
}

HAVE_A=
need_cluster_a() {
  [ -n "$HAVE_A" ] && return
  need_image
  echo '## step 6: cluster A, KWOK, and the second scheduler'
  new_cluster $A ''
  HAVE_A=1
  run <<'CMD'
kubectl version 2>/dev/null | grep Server
CMD
  install_kwok
  kind load docker-image "$IMG" --name $A >/dev/null 2>&1 || die "kind load"
  ns_yaml $NS | kubectl apply -f - >/dev/null
  run <<'CMD'
kubectl apply -f "$MOD/deploy/scheduler.yaml"
kubectl apply -f "$MOD/deploy/config.yaml"
kubectl apply -f "$MOD/deploy/policy.yaml"
CMD
  # One lab-only argument: log each plugin's score, without raising the level
  # of everything else.
  kubectl -n p04-05-sched patch deploy gpu-scheduler --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--vmodule=schedule_one=10"}]' >/dev/null
  restarted
  echo '## with the module'"'"'s own profile and role: one Pod on one fake node'
  node probe-1 1 probe "$BURNT" | kubectl apply -f - >/dev/null
  nodes_ready group=probe
  place probe-1 gpu-scheduler 1 'group: probe'
  wait_until 90 on_node probe-1 || why probe-1 "the module's role is not enough for its own profile"
  run <<'CMD'
kubectl -n p04-05-gpu get pod probe-1 -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,NODE:.spec.nodeName
slog | grep -c 'is forbidden'
kubectl -n p04-05-sched get lease gpu-scheduler -o jsonpath='{.metadata.namespace}/{.metadata.name} held by {.spec.holderIdentity}{"\n"}' | cut -c1-90
kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.metadata.namespace}/{.metadata.name} held by {.spec.holderIdentity}{"\n"}' | cut -c1-90
CMD
  clear_pods
  echo '## add the lab profiles, one of which has no EnqueueExtensions (deliberate: the role is now too small)'
  lab_config >"$work/lab-config.yaml"
  run <<'CMD'
kubectl apply -f "$work/lab-config.yaml"
kubectl -n p04-05-sched rollout restart deploy/gpu-scheduler
kubectl -n p04-05-sched rollout status deploy/gpu-scheduler --timeout=60s
CMD
  new=$(kubectl -n p04-05-sched get pods --sort-by=.metadata.creationTimestamp -o name | tail -1)
  run <<'CMD'
kubectl -n p04-05-sched get pods
forbidden "$new"
CMD
  place probe-2 gpu-scheduler 1 'group: probe'
  wait_until 90 on_node probe-2 || why probe-2 "the old scheduler Pod stopped scheduling"
  run <<'CMD'
kubectl -n p04-05-gpu get pod probe-2 -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
CMD
  echo '## a lab-only role that lets it watch what that registration asks for'
  cat >"$work/watch-all.yaml" <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-05-lab-watch-all}
rules:
  - {apiGroups: [""], resources: [persistentvolumes, persistentvolumeclaims], verbs: [get, list, watch]}
  - {apiGroups: [storage.k8s.io], resources: [storageclasses, csidrivers, csistoragecapacities], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-05-lab-watch-all}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-05-lab-watch-all}
subjects:
  - {kind: ServiceAccount, name: gpu-scheduler, namespace: p04-05-sched}
YAML
  run <<'CMD'
kubectl apply -f "$work/watch-all.yaml"
CMD
  restarted # no restart needed: the new Pod's watches retry and then succeed
  clear_pods
  place probe-3 gpu-scheduler 1 'group: probe'
  wait_until 90 on_node probe-3 || why probe-3 "the second scheduler does not schedule"
  run <<'CMD'
kubectl -n p04-05-gpu get pod probe-3 -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
slog | grep -c 'is forbidden'
CMD
  clear_pods
  kubectl delete node probe-1 >/dev/null
}
# the watches the API server refused, counted per type
forbidden() { kubectl -n p04-05-sched logs "${1:-deploy/gpu-scheduler}" --tail=-1 | grep 'is forbidden' | grep -o 'failed to list \*[^:]*' | sort | uniq -c; }
on_node() { [ -n "$(node_of "$1")" ]; }
# why POD MESSAGE: what the reader needs when the second scheduler is stuck.
why() {
  forbidden
  k get pod "$1" -o jsonpath='{.status.conditions}{"\n"}' | cut -c1-300
  slog | grep -E '^E|leader|sync' | cut -c1-250 | tail -12
  die "$2"
}
restarted() { kubectl -n p04-05-sched rollout status deploy/gpu-scheduler --timeout=180s >/dev/null || { kubectl -n p04-05-sched get pods; slog | tail -30; die "the scheduler did not start"; }; }
slog() { kubectl -n p04-05-sched logs deploy/gpu-scheduler --tail=-1 2>&1; }

rules() { kubectl get clusterrole "$@" -o json | python3 -I -c '
import json,sys
d=json.load(sys.stdin); roles=d.get("items",[d])
pairs={(g,r,v) for c in roles for x in c["rules"] for g in x.get("apiGroups",[""]) for r in x.get("resources",[]) for v in x["verbs"]}
print(len(pairs),"(group, resource, verb) permissions")'; }
cani() { local who=$1 v; shift; for v in "$@"; do printf '%-34s %s\n' "$v" "$(kubectl auth can-i $v --as="$who" -A 2>/dev/null)"; done; }

step_policy() {
  need_cluster_a
  echo '## step 7: what the second scheduler may do, compared with kube-scheduler'
  run <<'CMD'
printf 'system:kube-scheduler and system:volume-scheduler: '; rules system:kube-scheduler system:volume-scheduler
printf 'p04-05-gpu-scheduler: '; rules p04-05-gpu-scheduler
CMD
  run <<'CMD'
cani system:serviceaccount:p04-05-sched:gpu-scheduler "create pods --subresource=binding" "delete pods" "create pods" "get secrets"
CMD
  run <<'CMD'
cani system:kube-scheduler "create pods --subresource=binding" "delete pods"
CMD
  echo '## step 8: only one namespace may name a gpu-* scheduler (the second apply is a deliberate denial)'
  ns_yaml p04-05-other | kubectl apply -f - >/dev/null
  # The binding takes a moment to be enforced: wait with a server-side dry run.
  denied() { ! pod probe-0 gpu-scheduler 1 'group: none' | sed "s/namespace: $NS/namespace: p04-05-other/" | kubectl apply --dry-run=server -f - ; }
  wait_until 60 denied || bad "the policy never enforced"
  pod job-0 gpu-scheduler 1 'group: none' >"$work/job.yaml"
  sed "s/namespace: $NS/namespace: p04-05-other/" "$work/job.yaml" >"$work/job-other.yaml"
  run <<'CMD'
kubectl apply -f "$work/job-other.yaml"
CMD
  check "p04-05-other has no Pod" sh -c '[ -z "$(kubectl -n p04-05-other get pods -o name)" ]'
  run <<'CMD'
kubectl apply --dry-run=server -f "$work/job.yaml"
CMD
}

# fill SCHEDULER GROUP N GPUS: N Pods, one at a time.
fill() { local i; for i in $(seq 1 "$3"); do place "f-$i" "$1" "$4" "group: $2"; done; }
# whole SCHEDULER GROUP SIZE N: ask for N whole nodes of SIZE GPUs; count them.
whole() {
  local i got=0
  for i in $(seq 1 "$4"); do
    place "w$3-$i" "$1" "$3" "group: $2, size: \"$3\""
    [ -n "$(node_of "w$3-$i")" ] && got=$((got+1))
  done
  echo "$got"
}
PROFILES="default-scheduler gpu-mostallocated gpu-ratio gpu-scheduler"

step_pack() {
  need_cluster_a
  echo '## step 9: the same Pods through four schedulers. Uniform fleet: six 8-GPU nodes, twenty 2-GPU Pods, then whole-node Pods'
  { for i in 1 2 3 4 5 6; do node uni-$i 8 uni "$BURNT"; done
    for i in 1 2 3; do node mix8-$i 8 mix "$BURNT"; node mix4-$i 4 mix "$BURNT"; done
    node mix4-4 4 mix "$BURNT"; } | kubectl apply -f - >/dev/null
  nodes_ready type=kwok
  local s n
  for s in $PROFILES; do
    clear_pods; fill $s uni 20 2
    echo "$s: $(gpus_by_node uni)"
    n=$(whole $s uni 8 3)
    echo "$s: whole 8-GPU Pods that then ran: $n of 3"
    [ "$s" != gpu-scheduler ] || check "uniform fleet: the plugin leaves a whole node" test "$n" = 1
  done
  echo
  echo '## step 10: mixed sizes from empty: three 8-GPU and four 4-GPU nodes, six 2-GPU Pods'
  for s in $PROFILES; do
    clear_pods; fill $s mix 6 2
    echo "$s: $(gpus_by_node mix)"
    echo "$s: then ran: $(whole $s mix 4 4) of 4 whole 4-GPU Pods, $(whole $s mix 8 3) of 3 whole 8-GPU Pods"
  done
  echo
  echo '## step 11: mixed sizes with one 1-GPU Pod already on mix8-1, then three 2-GPU Pods (three trials each)'
  local t
  for s in $PROFILES; do
    for t in 1 2 3; do
      clear_pods
      pod old-0 default-scheduler 1 'group: mix' "nodeName: mix8-1" | kubectl apply -f - >/dev/null
      fill $s mix 3 2
      [ $t = 1 ] && echo "$s: $(gpus_by_node mix)"
      n=$(whole $s mix 4 4)
      echo "$s trial $t: then ran: $n of 4 whole 4-GPU Pods, $(whole $s mix 8 3) of 3 whole 8-GPU Pods"
      [ "$s" != gpu-scheduler ] || check "with a resident Pod, the plugin keeps all four small nodes whole" test "$n" = 4
      [ "$s" != gpu-mostallocated ] || check "MostAllocated breaks two small nodes" test "$n" = 2
    done
  done
  echo
  echo '## step 12: the scores behind the first 2-GPU Pod of step 11'
  clear_pods
  pod old-0 default-scheduler 1 'group: mix' "nodeName: mix8-1" | kubectl apply -f - >/dev/null
  place score-most gpu-mostallocated 2 'group: mix'
  k delete pod score-most --grace-period=0 >/dev/null 2>&1
  place score-whole gpu-scheduler 2 'group: mix'
  sleep 2
  check "the scheduler logged its scores" sh -c 'kubectl -n p04-05-sched logs deploy/gpu-scheduler --tail=-1 | grep -q "final score"'
  run <<'CMD'
slog | grep -E 'Calculated node.s final score.*score-(most|whole)' | sed -E 's/^.*score for pod" pod="p04-05-gpu\///; s/"//g' | sort
CMD
  clear_pods
  kubectl delete nodes -l 'group in (uni,mix)' >/dev/null
}

step_requeue() {
  need_cluster_a
  clear_pods
  echo '## step 13: a Pod waits for a node label (deliberate). Four registrations of the same Filter'
  local v
  for v in scheduler noevents skips nointerface; do node "rq-$v" 8 "rq-$v"; done | kubectl apply -f - >/dev/null
  nodes_ready type=kwok
  sleep 5
  for v in scheduler noevents skips nointerface; do place "r-$v" "gpu-$v" 1 "group: rq-$v"; done
  run <<'CMD'
kubectl -n p04-05-gpu get pods -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,PHASE:.status.phase
kubectl -n p04-05-gpu get pod r-scheduler -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | cut -c1-200
CMD
  sleep 20 # past the backoff, so every Pod is parked before the change
  local t0=$SECONDS
  run <<'CMD'
kubectl label node rq-scheduler rq-noevents rq-skips rq-nointerface gpu.bookstore.example/burn-in=passed
CMD
  local left="scheduler noevents skips nointerface" still
  while [ -n "$left" ] && [ $((SECONDS-t0)) -lt 420 ]; do
    still=
    for v in $left; do
      if [ -n "$(node_of "r-$v")" ]; then echo "r-$v: scheduled $((SECONDS-t0)) s after the label"; eval "T_$v=$((SECONDS-t0))"; else still="$still $v"; fi
    done
    left=$(echo $still); sleep 1
  done
  [ -z "$left" ] || bad "still Pending after 420 s: $left"
  check "the right registration wakes the Pod at once" test "${T_scheduler:-999}" -lt 60
  check "no interface: woken at once" test "${T_nointerface:-999}" -lt 60
  check "no events: left to the periodic flush" test "${T_noevents:-0}" -gt 200
  check "a hint that skips: left to the periodic flush" test "${T_skips:-0}" -gt 200
  clear_pods
  kubectl delete node rq-scheduler rq-noevents rq-skips rq-nointerface >/dev/null
}

placed() { k get pods -l app="$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | grep -c .; }

step_race() {
  need_cluster_a
  clear_pods
  echo '## step 14: two schedulers fill the same two 8-GPU nodes at once, 16 one-GPU Pods each'
  { node race-1 8 race "$BURNT"; node race-2 8 race "$BURNT"; } | kubectl apply -f - >/dev/null
  nodes_ready group=race
  local i t
  for i in $(seq 1 16); do pod "d-$i" default-scheduler 1 'group: race'; done >"$work/race-d.yaml"
  for i in $(seq 1 16); do pod "g-$i" gpu-scheduler 1 'group: race'; done >"$work/race-g.yaml"
  for t in 1 2 3; do
    clear_pods
    kubectl apply -f "$work/race-d.yaml" >/dev/null & local p1=$!
    kubectl apply -f "$work/race-g.yaml" >/dev/null & local p2=$!
    wait $p1 $p2
    sleep 15
    echo "trial $t: $(gpus_by_node race) default-scheduler placed $(placed d) of 16, gpu-scheduler placed $(placed g) of 16"
  done
  echo
  echo '## refused watches in this Pod'"'"'s log: the same count as before the lab role was bound, so none since'
  run <<'CMD'
slog | grep -ci forbidden
CMD
  clear_pods
  kubectl delete node race-1 race-2 >/dev/null
}

# gang_pods SCHEDULER WITH_GROUP: a-1 b-1 a-2 b-2 ... a-6 b-6, one at a time.
gang_nodes() { { node gang-1 4 gang "$BURNT"; node gang-2 4 gang "$BURNT"; } | kubectl apply -f - >/dev/null; nodes_ready group=gang; }
gang_count() { echo "gang $1: $(placed "$1") of $(k get pods -l app="$1" -o name | grep -c .) Pods on a node"; }

step_gang_before() {
  need_cluster_a
  clear_pods
  echo '## step 15: two gangs of six one-GPU Pods, eight GPUs, the default scheduler (deliberate: neither completes)'
  gang_nodes
  local i g
  for i in 1 2 3 4 5 6; do for g in a b; do place "$g-$i" default-scheduler 1 'group: gang'; done; done
  run <<'CMD'
gang_count a; gang_count b
CMD
  clear_pods
  echo '## step 16: the same cluster has no PodGroup API, and drops the Pod field that would name one (deliberate)'
  cat >"$work/pg.yaml" <<'YAML'
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: gang-a, namespace: p04-05-gpu}
spec:
  schedulingPolicy: {gang: {minCount: 6}}
YAML
  pod s-1 default-scheduler 1 'group: gang' 'schedulingGroup: {podGroupName: gang-a}' >"$work/sg.yaml"
  run <<'CMD'
kubectl api-resources --api-group=scheduling.k8s.io -o name
kubectl apply -f "$work/pg.yaml"
grep schedulingGroup "$work/sg.yaml"
kubectl apply -f "$work/sg.yaml"
kubectl -n p04-05-gpu get pod s-1 -o jsonpath='schedulingGroup on the server: "{.spec.schedulingGroup}"{"\n"}'
CMD
  clear_pods
  kubectl delete node gang-1 gang-2 >/dev/null
}

gang_yaml() { # NAME MINCOUNT: a PodGroup made from the Workload's template
cat <<YAML
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: gang-$1, namespace: $NS}
spec:
  workloadRef: {workloadName: training, templateName: workers}
  schedulingPolicy: {gang: {minCount: $2}}
---
YAML
}
member() { pod "$1" default-scheduler 1 'group: gang' "schedulingGroup: {podGroupName: gang-${1%-*}}"; }
served() { kubectl api-resources --api-group=scheduling.k8s.io -o name | grep -q '^podgroups\.'; }
pg_status() { k get podgroup "gang-$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}: {.message}{"\n"}{end}' | cut -c1-220; }

step_gang_native() {
  local c
  for c in $MADE_CLUSTERS; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  MADE_CLUSTERS= HAVE_A=
  echo '## step 18: cluster B with the GenericWorkload feature gate, and not yet the API group'
  new_cluster $B 'featureGates: {GenericWorkload: true}' nowait
  ns_yaml $NS | kubectl apply -f - >/dev/null
  sleep 90 # the time cluster A's node needed to become Ready, and more
  run <<'CMD'
kubectl version 2>/dev/null | grep Server
kubectl api-resources --api-group=scheduling.k8s.io -o name
kubectl get nodes
kubectl -n kube-system get pods -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n kube-system logs kube-scheduler-p04-05-gang-control-plane | grep -ci 'podgroup'
kubectl -n kube-system logs kube-scheduler-p04-05-gang-control-plane | grep -i 'podgroup' | tail -3 | cut -c1-220
CMD
  echo '## step 19: add --runtime-config to the API server'
  run <<'CMD'
docker exec p04-05-gang-control-plane sh -c "sed -i -e '/--runtime-config=/d' -e 's|^\( *\)- kube-apiserver\$|&\n\1- --runtime-config=scheduling.k8s.io/v1beta1=true|' /etc/kubernetes/manifests/kube-apiserver.yaml && grep -E 'runtime-config|feature-gates' /etc/kubernetes/manifests/kube-apiserver.yaml"
CMD
  wait_until 240 served || die "the API server never served podgroups"
  run <<'CMD'
kubectl api-resources --api-group=scheduling.k8s.io -o wide | cut -c1-110
CMD
  local t0=$SECONDS
  kubectl wait --for=condition=Ready "node/$CP" --timeout=300s >/dev/null || die "node not Ready with the API group on"
  echo "the node became Ready $((SECONDS-t0)) s after podgroups were served"
  run <<'CMD'
kubectl get nodes
CMD
  install_kwok
  gang_nodes
  echo '## step 20: the same two gangs, now as PodGroups with minCount 6'
  cat >"$work/workload.yaml" <<'YAML'
apiVersion: scheduling.k8s.io/v1beta1
kind: Workload
metadata: {name: training, namespace: p04-05-gpu}
spec:
  podGroupTemplates:
    - name: workers
      schedulingPolicy: {gang: {minCount: 6}}
YAML
  { gang_yaml a 6; gang_yaml b 6; } >"$work/podgroups.yaml"
  run <<'CMD'
kubectl apply -f "$work/workload.yaml" -f "$work/podgroups.yaml"
CMD
  local i g
  for i in 1 2 3 4 5 6; do for g in a b; do member "$g-$i" | kubectl apply -f - >/dev/null; done; done
  sleep 20
  run <<'CMD'
kubectl -n p04-05-gpu get pod a-1 -o jsonpath='schedulingGroup on the server: {.spec.schedulingGroup}{"\n"}'
CMD
  run <<'CMD'
gang_count a; gang_count b
pg_status a
pg_status b
kubectl -n p04-05-gpu get pod b-1 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | cut -c1-220
CMD
  echo '## step 21: the first gang finishes, and the second runs whole'
  local t0=$SECONDS
  k delete pod -l app=a --wait=true --timeout=60s >/dev/null
  wait_until 420 sh -c "[ \$(kubectl -n $NS get pods -l app=b -o jsonpath='{range .items[*]}{.spec.nodeName}{\"\\n\"}{end}' | grep -c .) = 6 ]"
  echo "gang b complete $((SECONDS-t0)) s after gang a was deleted"
  run <<'CMD'
gang_count b
pg_status b
CMD
  clear_pods
  echo '## step 22: a gang whose Pods do not all exist yet (deliberate)'
  gang_yaml c 4 | kubectl apply -f - >/dev/null
  for i in 1 2 3; do member c-$i | kubectl apply -f - >/dev/null; done
  sleep 10
  run <<'CMD'
gang_count c
kubectl -n p04-05-gpu get pods -l app=c
kubectl -n p04-05-gpu get pod c-1 -o jsonpath='{.status.conditions}{"\n"}' | cut -c1-220
CMD
  member c-4 | kubectl apply -f - >/dev/null
  sleep 10
  run <<'CMD'
gang_count c
CMD
  clear_pods
  echo '## step 23: footprint of cluster B'
  footprint $B
}

footprint() {
  docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$1-control-plane"
  printf 'PSI memory: '; head -1 /proc/pressure/memory 2>/dev/null || echo 'not available on this host'
}

step_footprint_a() {
  [ -n "$HAVE_A" ] || return
  echo '## step 17: footprint of cluster A'
  footprint $A
  run <<'CMD'
docker exec p04-05-sched-control-plane crictl stats 2>/dev/null | grep -E 'MEM|scheduler|kwok' | cut -c1-100
CMD
}

step_tools
ALL="build policy pack requeue race gang_before footprint_a gang_native"
for s in ${LAB_ONLY:-$ALL}; do "step_$s"; done
echo "lab 04-05 finished after $SECONDS seconds, failed checks: $FAILS"
[ "$FAILS" = 0 ]
