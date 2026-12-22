#!/usr/bin/env bash
# Chapter 12.25: placing and feeding large training jobs: topology-aware gangs and the data path.
# Tier A (kind), with no GPU anywhere. The fake GPU nodes are KWOK v0.8.0 Nodes, so no step time is
# measured and no fabric exists; the object store is a Garage container image on a kind node, so the
# throughput figures show the method and do not transfer to NVMe, Lustre or WEKA on a GPU fleet.
#
# Part A. Kueue v0.21.1 Topology Aware Scheduling on eight fake nodes in two blocks of two racks,
# four fake GPUs each, with three levels (block, rack, hostname). A JobSet gang with a required
# topology at block level, one at rack level, one with a preferred topology that climbs a level, the
# TopologyAssignment read from each Workload, a gang left Pending because no block fits although the
# queue has quota (after two nodes are cordoned), the same gang admitted across blocks with a
# preferred annotation, a ValidatingAdmissionPolicy that lets only labelled namespaces ask for a
# required topology, a lost node replaced in place (hot swap), and two lost nodes that evict the gang.
#
# Part B. The data path, on the same cluster. Garage v2.6.0 (08.06's image and flags) runs as a
# Pod behind a default-deny NetworkPolicy and holds 48 shards of 8 MiB. A torch DataLoader in the
# training image of 12.21 (12.12's hash-pinned recipe, plus numpy and boto3) streams the shards: one
# process with no prefetch, then workers, then a cold epoch against a warm one from a node-local
# volume, a corrupted cache shard caught by its manifest hash, and a checkpoint-sized write at one
# and four parts. The training step is a sleep; the figures are the share of time spent waiting for
# data. It ends with the sizing arithmetic and the memory footprint.
#
# What it creates. One kind cluster of its own, p12-25-tas (one control-plane node), in a kubeconfig
# of its own, and one Docker image, p12-25/data:dev. It refuses to run if the cluster exists and it
# checks that the kubectl context starts with kind-. Namespaces, all restricted with no exception:
# p12-25-kueue, p12-25-jobset, p12-25-kwok, p12-25-team (labelled as allowed to ask for required
# topologies), p12-25-tenant (not labelled) and p12-25-data (Garage and the loaders). Every workload
# carries the section 1 baseline; third-party images are pinned by digest. The cluster, the image
# and the work directory are deleted on exit. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and the disk may be slow.
# Never set it on a cluster whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/. The script talks to Docker (docker build, docker exec, docker stats)
# and refuses a remote engine.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked against a SHA-256;
# the Kueue and JobSet charts and the KWOK manifests are checked against pinned SHA-256 values
# before they are used. Python wheels install with --require-hashes. Run it with the harness as
# cluster=none. KWOK's stage-fast.yaml completes the Pods a Job owns at once; the script deletes that
# one Stage so the gangs keep running. Steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 KWOK_V=v0.8.0 KUEUE_V=0.21.1 JOBSET_V=0.13.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PAUSE=registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
KWOK_IMG=registry.k8s.io/kwok/kwok@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
JOBSET_TAG='v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa' # index digest of v0.13.1
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013 # index digest of v2.6.0
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
JOBSET_CHART_SHA=976eeb2963e32f99597078cb5ff3385cbc9aea8650a0f6e8044924460de8c207
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
CLUSTER=p12-25-tas NODE=p12-25-tas-control-plane IMG=p12-25/data:dev
KQNS=p12-25-kueue JSNS=p12-25-jobset TEAM=p12-25-team TENANT=p12-25-tenant DNS=p12-25-data
BLK=topology.example.com/block RACK=topology.example.com/rack

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
LABS="$REPO/full-guide/examples/security-lab/labs"
CALC="$REPO/full-guide/examples/checkpoint-calc"
[ -f "$PSA" ] && [ -f "$CALC/checkpoint_calc.py" ] && [ -f "$LABS/12-12-requirements.txt" ] && [ -f "$LABS/12-21-requirements.txt" ] && [ -f "$LABS/12-25-requirements.txt" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in jq curl docker openssl python3; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin img
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
CREATED= SAMPLER=
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" >/dev/null 2>&1
  [ -n "$CREATED" ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  docker image rm "$IMG" >/dev/null 2>&1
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
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with the
# checksum the project publishes. PUBLISHED is a checksum file's URL, or - when the project publishes none
# for this file; then the pin is the only check. A mismatch removes the file.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL --retry 3 "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# ---- functions ----
jarr() { local o= w; for w in $1; do o="$o${o:+,}\"$w\""; done; printf '[%s]' "$o"; }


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
# ---- the pinned KWOK block, copied from the lab of chapter 04.04 (namespace renamed to p12-25-kwok) ----
# kwok.yaml and stage-fast.yaml are the release's own files. The overlay moves the controller to
# namespace p12-25-kwok under restricted: a non-root user, a config path outside /root, a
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
namespace: p12-25-kwok
resources: [kwok.yaml]
images:
  - name: registry.k8s.io/kwok/kwok
    digest: ${KWOK_IMG#*@}
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p12-25-kwok}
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
  ns_yaml p12-25-kwok | kubectl apply -f - && kubectl apply -k "$d" && kubectl apply -f "$d/stage-fast.yaml" && kubectl -n p12-25-kwok rollout status deploy/kwok-controller --timeout=180s
}
# ---- end of the pinned KWOK block ----
# fake_node NAME BLOCK RACK: one KWOK Node with four fake GPUs, labelled with its place in the fabric.
fake_node() { cat <<YAML
apiVersion: v1
kind: Node
metadata:
  name: $1
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, group: gpu, kubernetes.io/hostname: $1, kubernetes.io/os: linux, kubernetes.io/arch: amd64, $BLK: $2, $RACK: $3}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "32", memory: 128Gi, pods: "110", nvidia.com/gpu: "4"}
  allocatable: {cpu: "32", memory: 128Gi, pods: "110", nvidia.com/gpu: "4"}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
---
YAML
}
# gang NAME NAMESPACE PODS ANNOTATION VALUE: a JobSet of PODS ranks, one per fake node (four GPUs each), with one topology annotation.
gang() { cat <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata: {name: $1, namespace: $2, labels: {kueue.x-k8s.io/queue-name: gpu}}
spec:
  replicatedJobs:
    - name: ranks
      replicas: 1
      template:
        spec:
          parallelism: $3
          completions: $3
          backoffLimit: 6
          template:
            metadata:
              annotations: {$4: "$5"}
            spec:
              restartPolicy: Never
              automountServiceAccountToken: false
              securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
              containers:
                - name: rank
                  image: $PAUSE
                  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
                  resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 16Mi, nvidia.com/gpu: 4}}
                  volumeMounts: [{name: tmp, mountPath: /tmp}]
              volumes: [{name: tmp, emptyDir: {}}]
YAML
}
wl_of() { kubectl -n "$1" get workload -o json | jq -r --arg n "$2" '[.items[] | select(any(.metadata.ownerReferences[]?; .name == $n))] | .[0].metadata.name // empty'; }
admitted() { [ "$(kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o jsonpath='{.status.conditions[?(@.type=="Admitted")].status}' 2>/dev/null)" = True ]; }
# placement NS JOBSET: each Pod, its node, and the node's block and rack.
placement() {
  kubectl get nodes -o json >nodes.json
  kubectl -n "$1" get pods -l "jobset.sigs.k8s.io/jobset-name=$2" -o json | jq -r --slurpfile n nodes.json --arg b "$BLK" --arg r "$RACK" \
    '($n[0].items | map({(.metadata.name): .metadata.labels}) | add) as $L | .items[] | select(.metadata.deletionTimestamp == null) | [.metadata.name, (.spec.nodeName // "-"), ($L[.spec.nodeName][$b] // "-"), ($L[.spec.nodeName][$r] // "-"), .status.phase] | @tsv' | sort | column -t
}
assignment() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o jsonpath='{.status.admission.podSetAssignments[0].topologyAssignment}'; echo; }
wl_state() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o json | jq -c '{admitted: ([.status.conditions[]? | select(.type == "Admitted") | .status] | first), quotaReserved: ([.status.conditions[]? | select(.type == "QuotaReserved") | .status + "/" + .reason] | first), evicted: ([.status.conditions[]? | select(.type == "Evicted" and .status == "True") | .reason] | first), unhealthyNodes: [.status.unhealthyNodes[]?.name], evictions: [.status.schedulingStats.evictions[]? | {reason, count}]}'; }
wl_msg() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o json | jq -r '.status.conditions[]? | select(.type == "QuotaReserved" and .status == "False") | .message' | cut -c1-260; }
# end_gang NS JOBSET: delete it and wait until its Pods and Workload are gone.
end_gang() { kubectl -n "$1" delete jobset "$2" --wait=false >/dev/null 2>&1; wait_until 120 eval '[ -z "$(kubectl -n '$1' get pods -l jobset.sigs.k8s.io/jobset-name='$2' -o name)" ] && [ -z "$(kubectl -n '$1' get workload -o name)" ]'; }
# data_job NAME "ARGS" [PVC]: a one-Pod Job that runs /app/data.py in the training image, in the data namespace.
data_job() {
  local vm= vc=
  [ -n "$3" ] && { vm=', {name: cache, mountPath: /cache}'; vc='        - {name: cache, persistentVolumeClaim: {claimName: p12-25-cache}}'; }
  cat <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $1, namespace: $DNS}
spec:
  backoffLimit: 0
  template:
    metadata: {labels: {ml.bookstore/role: loader}}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: loader
          image: $IMG
          command: $(jarr "python /app/data.py $2")
          env:
            - {name: HOME, value: /tmp}
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: OMP_NUM_THREADS, value: "1"}
            - {name: S3_ENDPOINT, value: "http://garage.$DNS.svc:3900"}
            - {name: BUCKET, value: shards}
            - {name: AWS_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: s3-creds, key: access}}}
            - {name: AWS_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: s3-creds, key: secret}}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 500m, memory: 512Mi}, limits: {memory: 1Gi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}$vm]
      volumes:
        - {name: tmp, emptyDir: {}}
$vc
YAML
}
# run_job NAME "ARGS" [PVC]: apply the Job, wait for it to finish, print the end of its log.
run_job() {
  data_job "$@" >"job-$1.yaml"
  printf '$ kubectl apply -f job-%s.yaml   # python /app/data.py %s\n' "$1" "$2"
  kubectl apply -f "job-$1.yaml" 2>&1
  wait_until 900 eval 'kubectl -n '$DNS' get job '$1' -o jsonpath="{.status.succeeded}{.status.failed}" | grep -q .'
  kubectl -n $DNS logs "job/$1" 2>&1 | tail -${LOGN:-12}; echo
}
sample_mem() { while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else {sub(/MiB/,"",v)}; print v+0}' >>mem.log; sleep 4; done; }
# ---- end of functions ----

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
get "Kueue chart $KUEUE_V" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz" "$KUEUE_CHART_SHA" - "kueue-$KUEUE_V.tgz" || exit 2
get "JobSet chart $JOBSET_V" "https://github.com/kubernetes-sigs/jobset/releases/download/v$JOBSET_V/jobset-$JOBSET_V.tgz" "$JOBSET_CHART_SHA" - "jobset-$JOBSET_V.tgz" || exit 2
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## step 2: kind create, one control-plane node, Pod Security restricted by default, etcd with fsync off (lab only)'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; fi
cp "$PSA" pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $work/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk may be slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
YAML
CREATED=1
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind-create.log 2>&1 || { tail -8 kind-create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx"; echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
: >mem.log; sample_mem & SAMPLER=$!

echo '## step 3: KWOK and eight fake nodes in two blocks of two racks, four fake GPUs each'
for n in $KQNS $JSNS $TEAM $TENANT $DNS; do ns_yaml $n; echo ---; done | kubectl apply -f - >/dev/null
kubectl label ns $TEAM ml.bookstore/topology-gangs=allowed >/dev/null
install_kwok "$work/kwok" >kwok-install.log 2>&1 || { tail -8 kwok-install.log; exit 1; }
grep -E 'sha256|successfully rolled out' kwok-install.log
# KWOK's stage-fast.yaml completes every Pod that a Job owns at once. The gangs must keep running.
kubectl delete stage.kwok.x-k8s.io pod-complete
for b in b1 b2; do for r in r1 r2; do for i in 1 2; do fake_node kwok-$b-$r-n$i $b $r; done; done; done | kubectl apply -f - >/dev/null
wait_until 90 eval '[ "$(kubectl get nodes -l type=kwok --no-headers | grep -c " Ready")" = 8 ]'
run <<'CMD'
kubectl get nodes -l type=kwok -L topology.example.com/block,topology.example.com/rack
kubectl get nodes -l type=kwok -o custom-columns=NAME:.metadata.name,GPUS:.status.allocatable.nvidia\\.com/gpu
CMD

echo '## step 4: JobSet and Kueue, each in a restricted namespace, images by digest'
cat >jobset-values.yaml <<YAML
image: {tag: "$JOBSET_TAG"}
YAML
helm install jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait --timeout 5m -f jobset-values.yaml >helm-jobset.log 2>&1 || { tail -5 helm-jobset.log; exit 1; }
cat >probe-js.yaml <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata: {name: probe, namespace: $TEAM}
spec:
  replicatedJobs:
    - name: r
      template: {spec: {template: {spec: {restartPolicy: Never, containers: [{name: c, image: $BUSYBOX}]}}}}
YAML
wait_until 120 eval 'kubectl apply --dry-run=server -f probe-js.yaml 2>&1 | grep -q "dry run"'
cat >kueue-values.yaml <<YAML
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
    integrations: {frameworks: ["batch/job", "jobset.x-k8s.io/jobset"]}
    # The fake Pods ask for cpu and memory too (the baseline wants requests and limits), but the queue meters only GPUs.
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
YAML
helm install kueue "kueue-$KUEUE_V.tgz" -n "$KQNS" --wait --timeout 5m -f kueue-values.yaml >helm-kueue.log 2>&1 || { tail -5 helm-kueue.log; kubectl -n $KQNS get pods; exit 1; }
kubectl -n $KQNS rollout status deploy/kueue-controller-manager --timeout=180s >/dev/null
printf 'apiVersion: kueue.x-k8s.io/v1beta2\nkind: ResourceFlavor\nmetadata: {name: p12-25-probe}\n' >probe-rf.yaml
wait_until 120 eval 'kubectl apply --dry-run=server -f probe-rf.yaml'
run <<'CMD'
kubectl -n p12-25-jobset get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl -n p12-25-kueue get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get crd topologies.kueue.x-k8s.io -o jsonpath='{.spec.versions[*].name}{"\n"}'
CMD

echo '## step 5: a Topology of three levels, a flavor that points at it, one queue with more quota than the fleet has GPUs'
cat >queues.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: Topology
metadata: {name: p12-25-fabric}
spec:
  levels:
    - nodeLabel: $BLK
    - nodeLabel: $RACK
    - nodeLabel: kubernetes.io/hostname
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-25-gpu}
spec:
  nodeLabels: {type: kwok, group: gpu}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  topologyName: p12-25-fabric
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-25-fleet}
spec:
  namespaceSelector: {}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-25-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 64}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: $TEAM}
spec: {clusterQueue: p12-25-fleet}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: $TENANT}
spec: {clusterQueue: p12-25-fleet}
YAML
run <<'CMD'
kubectl apply -f queues.yaml
CMD
wait_until 60 eval '[ "$(kubectl get clusterqueue p12-25-fleet -o jsonpath="{.status.conditions[?(@.type==\"Active\")].status}")" = True ]'
run <<'CMD'
kubectl get clusterqueue p12-25-fleet -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
CMD
check "the ClusterQueue is active" [ "$(kubectl get clusterqueue p12-25-fleet -o jsonpath='{.status.conditions[?(@.type=="Active")].status}')" = True ]

echo '## step 6: a ValidatingAdmissionPolicy: only a namespace labelled topology-gangs=allowed may ask for a required topology'
cat >policy.yaml <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: p12-25-required-topology}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - {apiGroups: ["jobset.x-k8s.io"], apiVersions: ["v1alpha2"], operations: ["CREATE", "UPDATE"], resources: ["jobsets"]}
  variables:
    - name: allowed
      expression: >-
        has(namespaceObject.metadata.labels) && 'ml.bookstore/topology-gangs' in namespaceObject.metadata.labels &&
        namespaceObject.metadata.labels['ml.bookstore/topology-gangs'] == 'allowed'
  validations:
    - expression: >-
        variables.allowed || object.spec.replicatedJobs.all(r,
        !has(r.template.spec.template.metadata) || !has(r.template.spec.template.metadata.annotations) ||
        !('kueue.x-k8s.io/podset-required-topology' in r.template.spec.template.metadata.annotations))
      message: "a required topology fixes where a gang may run; ask the platform team to label the namespace ml.bookstore/topology-gangs=allowed"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p12-25-required-topology}
spec:
  policyName: p12-25-required-topology
  validationActions: ["Deny"]
YAML
run <<'CMD'
kubectl apply -f policy.yaml
CMD
gang probe-vap $TENANT 1 kueue.x-k8s.io/podset-required-topology $RACK >probe-vap.yaml
wait_until 60 eval 'kubectl apply --dry-run=server -f probe-vap.yaml 2>&1 | grep -q "ask the platform team"'

echo '## part A: placement'
echo '## step 7: a gang of four ranks (16 GPUs) that must sit in one block'
gang g-block $TEAM 4 kueue.x-k8s.io/podset-required-topology $BLK >g-block.yaml
run <<'CMD'
kubectl apply -f g-block.yaml
CMD
wait_until 90 eval 'admitted p12-25-team g-block'
wait_until 60 eval '[ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-block --no-headers | grep -c Running)" = 4 ]'
run <<'CMD'
placement p12-25-team g-block
assignment p12-25-team g-block
wl_state p12-25-team g-block
kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-block -o jsonpath='{range .items[*]}{.metadata.name}{" nodeSelector="}{.spec.nodeSelector}{"\n"}{end}'
CMD
check "four ranks in one block" [ "$(placement $TEAM g-block | awk '{print $3}' | sort -u | wc -l)" = 1 ]
end_gang $TEAM g-block

echo '## step 8: a gang of two ranks that must sit in one rack, then a gang of four that prefers one rack but cannot have it'
gang g-rack $TEAM 2 kueue.x-k8s.io/podset-required-topology $RACK >g-rack.yaml
gang g-pref $TEAM 4 kueue.x-k8s.io/podset-preferred-topology $RACK >g-pref.yaml
run <<'CMD'
kubectl apply -f g-rack.yaml
CMD
wait_until 90 eval 'admitted p12-25-team g-rack'
wait_until 60 eval '[ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-rack --no-headers | grep -c Running)" = 2 ]'
run <<'CMD'
placement p12-25-team g-rack
CMD
check "two ranks in one rack" [ "$(placement $TEAM g-rack | awk '{print $3 $4}' | sort -u | wc -l)" = 1 ]
run <<'CMD'
kubectl apply -f g-pref.yaml
CMD
wait_until 90 eval 'admitted p12-25-team g-pref'
wait_until 60 eval '[ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-pref --no-headers | grep -c Running)" = 4 ]'
run <<'CMD'
placement p12-25-team g-pref
CMD
end_gang $TEAM g-rack; end_gang $TEAM g-pref

echo '## step 9 (deliberate): cordon one node in each block; 24 GPUs are free but no block holds 16, so the required gang waits although the queue has quota'
kubectl cordon kwok-b1-r2-n2 kwok-b2-r2-n2 >/dev/null
run <<'CMD'
kubectl get nodes -l type=kwok --no-headers -o custom-columns=NAME:.metadata.name,UNSCHEDULABLE:.spec.unschedulable | grep true
kubectl apply -f g-block.yaml
CMD
wait_until 60 eval '[ -n "$(wl_msg p12-25-team g-block)" ]'
sleep 5
run <<'CMD'
wl_state p12-25-team g-block
wl_msg p12-25-team g-block
kubectl get clusterqueue p12-25-fleet -o jsonpath='{.status.flavorsReservation[0].resources[0].total}{" GPUs reserved of "}{.spec.resourceGroups[0].flavors[0].resources[0].nominalQuota}{"\n"}'
CMD
check "the required gang is not admitted" [ -n "$(wl_msg $TEAM g-block)" ]
end_gang $TEAM g-block
echo '## step 10: the same four ranks with a preferred block: admitted, across both blocks'
gang g-spread $TEAM 4 kueue.x-k8s.io/podset-preferred-topology $BLK >g-spread.yaml
run <<'CMD'
kubectl apply -f g-spread.yaml
CMD
wait_until 90 eval 'admitted p12-25-team g-spread'
wait_until 60 eval '[ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-spread --no-headers | grep -c Running)" = 4 ]'
run <<'CMD'
placement p12-25-team g-spread
CMD
check "the preferred gang spans two blocks" [ "$(placement $TEAM g-spread | awk '{print $3}' | sort -u | wc -l)" = 2 ]
end_gang $TEAM g-spread
kubectl uncordon kwok-b1-r2-n2 kwok-b2-r2-n2 >/dev/null

echo '## step 11 (deliberate): a namespace that is not labelled asks for a required topology and is refused'
run <<'CMD'
kubectl apply -f probe-vap.yaml
CMD

echo '## step 12: a node is lost under a gang of three ranks in a block of four nodes: the workload keeps its place and one rank moves to the spare'
gang g-swap $TEAM 3 kueue.x-k8s.io/podset-required-topology $BLK >g-swap.yaml
kubectl apply -f g-swap.yaml >/dev/null
wait_until 90 eval 'admitted p12-25-team g-swap'
wait_until 60 eval '[ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-swap --no-headers | grep -c Running)" = 3 ]'
run <<'CMD'
placement p12-25-team g-swap
CMD
LOST1=$(placement $TEAM g-swap | awk 'NR==1{print $2}')
printf '$ kubectl delete node %s   # a lost node, as Kueue sees it: the Node object is gone\n' "$LOST1"
kubectl delete node "$LOST1" --wait=false 2>&1
wait_until 240 eval '[ "$(placement p12-25-team g-swap | awk "{print \$2}" | grep -c "^kwok")" = 3 ] && ! placement p12-25-team g-swap | grep -q '$LOST1
sleep 3
run <<'CMD'
placement p12-25-team g-swap
wl_state p12-25-team g-swap
assignment p12-25-team g-swap
CMD
check "the gang runs on three live nodes of one block" [ "$(placement $TEAM g-swap | awk '{print $3}' | sort -u | wc -l)" = 1 ]

echo '## step 13: two more nodes are lost: hot swap handles one node at a time, so the workload is evicted and the whole gang is admitted again in the other block'
LOST2=$(placement $TEAM g-swap | awk 'NR==1{print $2}'); LOST3=$(placement $TEAM g-swap | awk 'NR==2{print $2}')
old=$(wl_of $TEAM g-swap)
printf '$ kubectl delete node %s %s\n' "$LOST2" "$LOST3"
kubectl delete node "$LOST2" "$LOST3" --wait=false 2>&1
wait_until 240 eval '[ "$(wl_of p12-25-team g-swap)" != "'$old'" ] || kubectl -n p12-25-team get workload '$old' -o json | jq -e "[.status.conditions[]? | select(.type == \"Evicted\" and .status == \"True\")] | length > 0"'
wait_until 240 eval 'admitted p12-25-team g-swap && [ "$(kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-swap --no-headers | grep -c Running)" = 3 ]'
run <<'CMD'
placement p12-25-team g-swap
wl_state p12-25-team g-swap
CMD
end_gang $TEAM g-swap

echo '## part B: the data path'
echo '## step 14: the training image, built here from 12.12'"'"'s digest-pinned base and hash-pinned wheels, plus numpy and boto3, and the loader'
cat "$LABS/12-12-requirements.txt" "$LABS/12-21-requirements.txt" "$LABS/12-25-requirements.txt" >img/requirements.txt
cat >img/data.py <<'PY'
"""Lab 12-25: write shards, stream them with a DataLoader, write a checkpoint-sized object. CPU only; the GPU step is a sleep."""
import argparse, hashlib, json, multiprocessing as mp, os, resource, sys, time
import boto3, numpy as np, torch
from boto3.s3.transfer import TransferConfig
from botocore.config import Config
from torch.utils.data import DataLoader, IterableDataset, get_worker_info

DIM, PER = 4096, 512  # float32: 16 KiB per sample, 8 MiB per shard
BUCKET = os.environ["BUCKET"]

def s3():  # credentials come from AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY
    return boto3.client("s3", endpoint_url=os.environ["S3_ENDPOINT"], region_name="garage",
                        config=Config(s3={"addressing_style": "path"}, retries={"max_attempts": 3}))

def gen(a):
    c, man = s3(), {}
    for i in range(a.shards):
        buf = np.random.default_rng(i).standard_normal((PER, DIM), dtype=np.float32).tobytes()
        key = f"train/shard-{i:04d}.bin"
        c.put_object(Bucket=BUCKET, Key=key, Body=buf)
        man[key] = hashlib.sha256(buf).hexdigest()
    body = json.dumps(man, sort_keys=True).encode()
    c.put_object(Bucket=BUCKET, Key="train/manifest.json", Body=body)
    print(f"wrote {a.shards} shards of {PER * DIM * 4 >> 20} MiB")
    print("manifest sha256", hashlib.sha256(body).hexdigest())

class Shards(IterableDataset):
    """Each worker takes every n-th shard. A shard comes from the cache directory when it is there and its hash matches, else from S3."""
    def __init__(self, man, cache, cnt, batch):
        self.man, self.cache, self.cnt, self.batch = man, cache, cnt, batch
    def add(self, i, n):  # the counters are shared by the worker processes
        with self.cnt.get_lock(): self.cnt[i] += n
    def shard(self, c, key):
        want, path = self.man[key], self.cache and os.path.join(self.cache, key.replace("/", "_"))
        if path and os.path.exists(path):
            buf = open(path, "rb").read()
            if hashlib.sha256(buf).hexdigest() == want:
                self.add(1, len(buf)); return buf
            print(f"cache shard {os.path.basename(path)} FAILED its hash: fetching it again", flush=True)
            self.add(2, 1)
        buf = c.get_object(Bucket=BUCKET, Key=key)["Body"].read()
        if hashlib.sha256(buf).hexdigest() != want:
            raise SystemExit(f"{key}: the object store returned bytes that do not match the manifest")
        self.add(0, len(buf))
        if path:
            tmp = f"{path}.{os.getpid()}.tmp"
            open(tmp, "wb").write(buf); os.replace(tmp, path)
        return buf
    def __iter__(self):
        w = get_worker_info(); wid, n = (w.id, w.num_workers) if w else (0, 1)
        c = s3()
        for key in sorted(self.man)[wid::n]:
            arr = np.frombuffer(self.shard(c, key), dtype=np.float32).reshape(PER, DIM)
            for i in range(0, PER, self.batch):
                yield torch.from_numpy(arr[i:i + self.batch].copy())

def bench(a):
    body = s3().get_object(Bucket=BUCKET, Key="train/manifest.json")["Body"].read()
    if hashlib.sha256(body).hexdigest() != a.manifest_sha256:
        print("the manifest does not match the digest in the Job: refusing to train"); sys.exit(3)
    man, cnt = json.loads(body), mp.Array("q", 3)  # bytes from S3, bytes from cache, cache hash failures
    for ep in range(1, a.epochs + 1):
        for i in range(3): cnt[i] = 0
        dl = DataLoader(Shards(man, a.cache, cnt, a.batch), batch_size=None, num_workers=a.workers,
                        prefetch_factor=a.prefetch if a.workers else None)
        wait = n = 0; first = None; t0 = time.time(); it = iter(dl)
        while True:
            t = time.time()
            try: x = next(it)
            except StopIteration: break
            dt = time.time() - t; n += len(x)
            if first is None: first = dt  # worker start-up and the first shard: not counted as waiting
            else: wait += dt
            time.sleep(a.step_ms / 1000)  # stands in for the GPU step
        wall = time.time() - t0; mib = (cnt[0] + cnt[1]) / 2**20
        rss = max(resource.getrusage(r).ru_maxrss for r in (resource.RUSAGE_SELF, resource.RUSAGE_CHILDREN)) / 1024
        print(f"epoch={ep} workers={a.workers} cache={'yes' if a.cache else 'no'} wall_s={wall:.1f} samples_per_s={n / wall:.0f} "
              f"read_mib_s={mib / wall:.0f} from_s3_mib={cnt[0] / 2**20:.0f} from_cache_mib={cnt[1] / 2**20:.0f} "
              f"first_batch_s={first:.1f} data_wait_s={wait:.1f} gpu_idle_share={wait / (wall - first):.2f} cache_hash_failures={cnt[2]} peak_rss_mib={rss:.0f}", flush=True)

def ckpt(a):
    c, path = s3(), "/tmp/ckpt.bin"
    with open(path, "wb") as f:
        for _ in range(a.mib): f.write(os.urandom(1 << 20))
    want = hashlib.sha256(open(path, "rb").read()).hexdigest()
    for k in a.concurrency:
        cfg = TransferConfig(multipart_threshold=8 << 20, multipart_chunksize=8 << 20, max_concurrency=k)
        t = time.time(); c.upload_file(path, BUCKET, f"ckpt/step-{k}.bin", Config=cfg); w = time.time() - t
        os.remove(path); t = time.time(); c.download_file(BUCKET, f"ckpt/step-{k}.bin", path, Config=cfg); r = time.time() - t
        ok = hashlib.sha256(open(path, "rb").read()).hexdigest() == want
        print(f"checkpoint {a.mib} MiB parts_in_flight={k} write_mib_s={a.mib / w:.0f} read_mib_s={a.mib / r:.0f} restored_hash_matches={ok}", flush=True)

p = argparse.ArgumentParser(); sub = p.add_subparsers(dest="cmd", required=True)
g = sub.add_parser("gen"); g.add_argument("--shards", type=int, default=48)
b = sub.add_parser("bench")
b.add_argument("--manifest-sha256", required=True); b.add_argument("--epochs", type=int, default=1)
b.add_argument("--workers", type=int, default=0); b.add_argument("--prefetch", type=int, default=2)
b.add_argument("--batch", type=int, default=64); b.add_argument("--step-ms", type=float, default=5)
b.add_argument("--cache", default="")
k = sub.add_parser("ckpt"); k.add_argument("--mib", type=int, default=128); k.add_argument("--concurrency", type=int, nargs="+", default=[1, 4])
a = p.parse_args()
{"gen": gen, "bench": bench, "ckpt": ckpt}[a.cmd](a)
PY
cat >img/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, numpy, boto3; print('torch', torch.__version__, 'numpy', numpy.__version__, 'boto3', boto3.__version__)"
COPY data.py /app/data.py
USER 65532:65532
DOCKER
t0=$SECONDS
run <<'CMD'
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1; echo "kind load exit=$?"
CMD
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "the image was not built" >&2; exit 1; }
echo "the image was built and loaded in $((SECONDS-t0)) seconds"; echo

echo '## step 15: Garage v2.6.0 as a Pod in its own namespace, a default-deny NetworkPolicy, and one allow rule for the loaders'
GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
kubectl -n $DNS create secret generic s3-creds --from-literal=access="$GKEY" --from-literal=secret="$GSECRET" >/dev/null
kubectl -n $DNS create secret generic garage-rpc --from-literal=secret="$(openssl rand -hex 32)" >/dev/null
cat >garage.yaml <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: garage-config, namespace: $DNS}
data:
  garage.toml: |
    metadata_dir = "/tmp/meta"
    data_dir = "/tmp/data"
    db_engine = "sqlite"
    replication_factor = 1
    rpc_bind_addr = "0.0.0.0:3901"
    rpc_public_addr = "127.0.0.1:3901"
    [s3_api]
    s3_region = "garage"
    api_bind_addr = "0.0.0.0:3900"
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: garage, namespace: $DNS}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: garage}}
  template:
    metadata: {labels: {app: garage}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: garage
          image: $GARAGE_IMAGE
          command: ["/garage", "-c", "/etc/garage/garage.toml", "server", "--single-node", "--default-bucket"]
          env:
            - {name: GARAGE_DEFAULT_BUCKET, value: shards}
            - {name: GARAGE_DEFAULT_ACCESS_KEY, valueFrom: {secretKeyRef: {name: s3-creds, key: access}}}
            - {name: GARAGE_DEFAULT_SECRET_KEY, valueFrom: {secretKeyRef: {name: s3-creds, key: secret}}}
            - {name: GARAGE_RPC_SECRET, valueFrom: {secretKeyRef: {name: garage-rpc, key: secret}}}
          ports: [{containerPort: 3900, name: s3}]
          readinessProbe: {tcpSocket: {port: 3900}, periodSeconds: 3}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: config, mountPath: /etc/garage, readOnly: true}]
      volumes:
        - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
        - {name: config, configMap: {name: garage-config}}
---
apiVersion: v1
kind: Service
metadata: {name: garage, namespace: $DNS}
spec: {selector: {app: garage}, ports: [{name: s3, port: 3900, targetPort: s3}]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $DNS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: loaders-to-garage, namespace: $DNS}
spec:
  podSelector: {matchLabels: {ml.bookstore/role: loader}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: garage}}}]
      ports: [{protocol: TCP, port: 3900}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: garage-from-loaders, namespace: $DNS}
spec:
  podSelector: {matchLabels: {app: garage}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/role: loader}}}]
      ports: [{protocol: TCP, port: 3900}]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: p12-25-cache, namespace: $DNS}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
YAML
run <<'CMD'
kubectl apply -f garage.yaml
CMD
kubectl -n $DNS rollout status deploy/garage --timeout=180s >/dev/null 2>&1
run <<'CMD'
kubectl -n p12-25-data get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl -n p12-25-data logs deploy/garage 2>&1 | tail -4 | cut -c1-160
CMD
check "Garage is ready" kubectl -n $DNS wait --for=condition=Available deploy/garage --timeout=5s

echo '## step 16 (deliberate): a Pod in another namespace tries to reach Garage and is refused by the NetworkPolicy'
cat >probe-net.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe, namespace: $TENANT}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $BUSYBOX
      command: ["sh", "-c", "nc -z -w 3 garage.$DNS.svc 3900; echo nc-exit=\$?"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
kubectl apply -f probe-net.yaml >/dev/null
wait_until 60 eval 'kubectl -n '$TENANT' logs probe 2>&1 | grep -q nc-exit'
run <<'CMD'
kubectl -n p12-25-tenant logs probe
CMD
check "the other namespace cannot reach Garage" eval 'kubectl -n $TENANT logs probe | grep -qv "nc-exit=0"'

echo '## step 17: 48 shards of 8 MiB (384 MiB) written to the bucket, and the manifest digest the loaders will be pinned to'
LOGN=4 run_job gen "gen --shards 48"
MAN=$(kubectl -n $DNS logs job/gen 2>/dev/null | sed -n 's/^manifest sha256 //p')
[ -n "$MAN" ] || { echo "the shards were not written" >&2; exit 1; }
STEP=${STEP_MS:-5}

echo "## step 18: a loader with no worker processes: every shard is fetched, then trained on, one after the other (the GPU step is a $STEP ms sleep per batch of 64)"
run_job starved "bench --manifest-sha256 $MAN --workers 0 --step-ms $STEP" "" | tee log-starved.txt
echo "## step 19: the same epoch with two worker processes and a prefetch of 4 batches each"
run_job workers "bench --manifest-sha256 $MAN --workers 2 --prefetch 4 --step-ms $STEP" "" | tee log-workers.txt
echo '## step 20: two epochs against a node-local volume (a PersistentVolumeClaim on the node): cold, then warm'
run_job cache "bench --manifest-sha256 $MAN --workers 2 --prefetch 4 --step-ms $STEP --epochs 2 --cache /cache" pvc | tee log-cache.txt

echo '## step 21 (deliberate): one byte of one cached shard is flipped from another Pod; the next run catches it by its hash'
cat >tamper.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: tamper, namespace: $DNS}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: tamper
      image: $BUSYBOX
      command: ["sh", "-c", "printf X | dd of=/cache/train_shard-0003.bin bs=1 seek=100 conv=notrunc 2>&1; ls /cache | wc -l"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
      volumeMounts: [{name: cache, mountPath: /cache}]
  volumes: [{name: cache, persistentVolumeClaim: {claimName: p12-25-cache}}]
YAML
kubectl apply -f tamper.yaml >/dev/null
wait_until 90 eval '[ "$(kubectl -n '$DNS' get pod tamper -o jsonpath="{.status.phase}")" = Succeeded ]'
run <<'CMD'
kubectl -n p12-25-data logs tamper | tail -2
CMD
run_job verify "bench --manifest-sha256 $MAN --workers 2 --prefetch 4 --step-ms $STEP --epochs 1 --cache /cache" pvc | tee log-verify.txt
check "the bad cache shard was caught" grep -q 'cache_hash_failures=1' log-verify.txt
echo '## step 22 (deliberate): a Job pinned to the wrong manifest digest refuses to train'
run_job wrongmanifest "bench --manifest-sha256 0000000000000000000000000000000000000000000000000000000000000000 --step-ms $STEP" ""

echo '## step 23: a checkpoint-sized object (128 MiB) written and read back with one part in flight, then four'
run_job ckpt "ckpt --mib 128 --concurrency 1 4" "" | tee log-ckpt.txt

echo '## step 24: sizing, from the measured rates and the checkpoint calculator of chapter 12.21'
cat >sizing.py <<'PY'
import argparse
p = argparse.ArgumentParser()
p.add_argument("--gpus", type=int, required=True); p.add_argument("--samples-per-s-per-gpu", type=float, required=True)
p.add_argument("--sample-kib", type=float, required=True); p.add_argument("--tier-mib-s", type=float, required=True)
a = p.parse_args()
per_gpu = a.samples_per_s_per_gpu * a.sample_kib / 1024
print(f"one GPU consumes {a.samples_per_s_per_gpu:g} samples/s x {a.sample_kib:g} KiB = {per_gpu:.1f} MiB/s")
print(f"{a.gpus} GPUs consume {per_gpu * a.gpus:.0f} MiB/s ({per_gpu * a.gpus / 1024:.2f} GiB/s)")
print(f"a tier that serves {a.tier_mib_s:g} MiB/s feeds {int(a.tier_mib_s // per_gpu)} such GPUs; {-(-per_gpu * a.gpus // a.tier_mib_s):.0f} such readers are needed for {a.gpus}")
PY
COLD=$(sed -n 's/.*epoch=1 .*read_mib_s=\([0-9]*\).*/\1/p' log-cache.txt | head -1)
WARM=$(sed -n 's/.*epoch=2 .*read_mib_s=\([0-9]*\).*/\1/p' log-cache.txt | head -1)
WRITE=$(sed -n 's/.*parts_in_flight=4 write_mib_s=\([0-9]*\).*/\1/p' log-ckpt.txt | head -1)
echo "measured here: cold epoch $COLD MiB/s, warm epoch $WARM MiB/s, checkpoint write with four parts in flight $WRITE MiB/s (one reader, one small machine)"
run <<CMD
python3 -I sizing.py --gpus 64 --samples-per-s-per-gpu 2000 --sample-kib 16 --tier-mib-s ${COLD:-100}
python3 -I sizing.py --gpus 64 --samples-per-s-per-gpu 2000 --sample-kib 16 --tier-mib-s ${WARM:-100}
python3 -I "$CALC/checkpoint_calc.py" write --size-gb 980 --mibs ${WRITE:-100} --writers 1
python3 -I "$CALC/checkpoint_calc.py" write --size-gb 980 --mibs ${WRITE:-100} --writers 64
CMD

echo '## step 25: the footprint of the whole lab'
sleep 5
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p12-25-tas-control-plane
cat /proc/pressure/memory
docker exec p12-25-tas-control-plane crictl stats 2>/dev/null | sort -k4 -h | tail -8
CMD
echo "the node container's memory peaked at $(sort -n mem.log | tail -1 | cut -d. -f1) MiB across $(wc -l <mem.log) samples taken every 4 seconds"
echo; echo "checks failed: $FAILS"
