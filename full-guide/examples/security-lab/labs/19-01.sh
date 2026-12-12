#!/usr/bin/env bash
# Chapter 19.01: kubelet configuration, eviction and node resource managers. Tier A (kind).
#
# What it shows, on one worker node: the kubelet's drop-in directory and the
# merged result from configz; Capacity against Allocatable as reserved
# resources and the hard eviction threshold are subtracted; Pod overhead from a
# RuntimeClass, counted by the scheduler and in the Pod's cgroup; a soft and a
# hard memory eviction, with the node condition, the taint, the event and the
# victim order; a container OOMKilled at its limit and a kernel OOM that no
# container limit caused, side by side; ephemeral-storage evictions and
# DiskPressure; image garbage collection thresholds; the static CPU manager
# with a Guaranteed Pod's exclusive cpuset next to a Burstable Pod's, read
# through the kubelet pod-resources API; and hugepages as a Pod request.
#
# What it creates. Its own kind cluster, p19-01-kubelet (one control plane and
# one worker), in its own kubeconfig file, so no other cluster of yours is
# touched. It refuses to run if a cluster of that name exists, and it checks
# that the kubectl context starts with kind-. In it: one namespace, p19-01-lab,
# labelled restricted, a ServiceAccount, about fifteen Pods, a RuntimeClass and
# two PriorityClasses named p19-01-*. On the worker node it writes kubelet
# drop-in files under /etc/kubernetes/kubelet.conf.d, restarts the kubelet
# several times, limits the node container's memory once, and removes the
# cluster at the end. The cluster's etcd runs with --unsafe-no-fsync: lab
# clusters are disposable and the lab host's disk is slow. Never use that flag
# on a cluster whose data you keep. A kind node is a container that shares the
# kernel of the machine running kind, so the memory hogs below do take memory
# from that machine (step 12 prints the measured peak of the two node
# containers, about 1.7 GiB) and the kernel-OOM step makes the kernel kill a
# process inside the node container. Nothing here reaches a
# cloud account. The only outbound calls are downloads of the pinned tools,
# the .proto file and the images.
#
# Tools. kind, kubectl and grpcurl are downloaded here at a pinned release and
# checked against the SHA-256 published beside each. jq and docker must be
# installed. The pod-resources .proto is read from the kubelet repository at a
# pinned tag and checked against a pinned SHA-256 (the repository publishes
# none). Third-party images are pinned by digest.
#
# Deliberate steps are labelled "deliberate": a Pod that asks for more memory
# than Allocatable holds once overhead is added, Pods that exceed their
# memory and storage limits, a Pod that fills the node's disk, a kubelet
# restart that skips the CPU manager state file, and a hugepages request the
# node cannot meet (when the host has none).
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 GRPCURL_V=v1.9.4
CLUSTER=p19-01-kubelet
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
BUSYBOX_UNUSED=busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec # 1.37
PY=python@sha256:4f5e968fa5626f4e8cd05b669f930d985d25643c98017d71e4a013f42c5debe0 # 3.14.11-slim-trixie
PODRES_REF=v0.37.0 PODRES_SHA=b261f07b951c6ae807c90a3137475733a105c085d3fee62ac62199e0d986c823
NS=p19-01-lab
CP=$CLUSTER-control-plane W=$CLUSTER-worker
DROPIN=/etc/kubernetes/kubelet.conf.d

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0 sampler=
cleanup() {
  [ -n "$sampler" ] && kill "$sampler" 2>/dev/null
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The node image runs on the Docker engine's architecture, and grpcurl runs inside it.
case "$(docker info --format '{{.Architecture}}')" in
  x86_64) GRPCURL_ARCH=x86_64 GRPCURL_SHA=97e13d58d2733a0e62cd2571d1d5f0c02823f0d25282f08bddedf1ad9c5d1736 ;;
  aarch64) GRPCURL_ARCH=arm64 GRPCURL_SHA=ad66227d90631da5428b4a5ccf28d63846f0f15649d8b2367df044a59edbb617 ;;
  *) echo "unsupported engine architecture" >&2; exit 2 ;;
esac
# The pinned SHA-256 of each download, copied from the file each project publishes
# beside its release. The script also compares the download with that published
# file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST [NAME_IN_LIST]: download, then compare
# the file with the pin and the pin with the published checksum file.
get() {
  curl -fsSL --retry 3 --retry-all-errors -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | awk -v n="$6" 'n == "" || $2 == n { print $1; exit }')
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# pod NAME: print a Pod that carries the guide's baseline (01.01). Knobs, all
# optional: IMG, CMD (a JSON array), RES (flow-style resources), EXTRA (more pod
# spec lines, two-space indent), TMPVOL (flow-style /tmp emptyDir).
pod() {
  local cmd=${CMD:-'["sleep", "3600"]'} res=${RES:-'{}'} tmpvol=${TMPVOL:-'{}'}
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
${EXTRA:+$EXTRA
}  containers:
    - name: app
      image: ${IMG:-$BUSYBOX}
      command: $cmd
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: $res
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: $tmpvol
YAML
}
# python -c source that waits $1 seconds, then holds $2 MiB, then sleeps.
hog() { printf '["python", "-c", "import time;time.sleep(%s);b=bytes([1])*(%s<<20);time.sleep(3600)"]' "$1" "$2"; }

# await POD PHASE SECONDS: wait for a Pod phase.
await() {
  local i p
  for i in $(seq 1 $(($3 / 3))); do
    p=$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)
    [ "$p" = "$2" ] && { echo "$1: $2 after about $((i * 3))s"; return 0; }
    sleep 3
  done
  echo "$1: still $p after $3s"; return 1
}
# nodecond TYPE STATUS SECONDS: wait for a node condition on the worker.
nodecond() {
  local i c
  for i in $(seq 1 $(($3 / 2))); do
    c=$(kubectl get node $W -o jsonpath="{.status.conditions[?(@.type==\"$1\")].status}" 2>/dev/null)
    [ "$c" = "$2" ] && { echo "$1=$2 after about $((i * 2))s"; return 0; }
    sleep 2
  done
  echo "$1 is $c, not $2, after $3s"; return 1
}
cfg() { kubectl get --raw "/api/v1/nodes/$W/proxy/configz" | jq "$@"; }
dropin() { docker exec -i $W sh -c "cat > $DROPIN/$1"; }
# restart_kubelet: restart the worker's kubelet and wait until configz answers
# and the node has reported again.
restart_kubelet() {
  local t0=$SECONDS i
  docker exec $W systemctl restart kubelet || return 1
  sleep 5
  for i in $(seq 1 40); do cfg -e .kubeletconfig >/dev/null 2>&1 && break; sleep 3; done
  sleep 10
  kubectl wait --for=condition=Ready node/$W --timeout=90s >/dev/null 2>&1
  echo "kubelet restarted: configz answers and the node reported Ready again after about $((SECONDS - t0))s"
}
res() { kubectl describe node $W | sed -n '/^Capacity:/,/^System Info:/p' | grep -E '^(Capacity|Allocatable)|cpu:|memory:|hugepages-2Mi:'; }
# mi QUANTITY: a Ki, Mi, Gi or byte quantity in whole MiB.
mi() { case $1 in *Ki) echo $((${1%Ki} / 1024)) ;; *Mi) echo "${1%Mi}" ;; *Gi) echo $((${1%Gi} * 1024)) ;; ''|0) echo 0 ;; *) echo $(($1 / 1048576)) ;; esac; }
nq() { kubectl get node $W -o json | jq -r ".status.$1[\"$2\"]"; }
# pcat POD FILE: read a file from the Pod's cgroup on the worker (the kubelet's
# cgroupRoot is /kubelet, so the path is not the usual one). ccat does the same
# for the Pod's first container.
pcat() {
  local u d; u=$(kubectl -n $NS get pod "$1" -o jsonpath='{.metadata.uid}' | tr - _)
  d=$(docker exec $W find /sys/fs/cgroup -type d -name "*pod$u.slice" | head -1)
  docker exec $W cat "$d/$2"
}
ccat() {
  local id d; id=$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.containerStatuses[0].containerID}' | sed 's|.*://||')
  d=$(docker exec $W find /sys/fs/cgroup -type d -name "cri-containerd-$id.scope" | head -1)
  docker exec $W cat "$d/$2"
}
podtable() {
  kubectl -n $NS get pods -o json | jq -r '.items[] | [.metadata.name, .status.phase, (.status.reason // "-"), (.status.containerStatuses[0].state.terminated | if . then "\(.reason) \(.exitCode)" else "-" end)] | @tsv' | awk -F'\t' 'BEGIN { printf "%-16s %-8s %-9s %s\n", "POD", "PHASE", "REASON", "CONTAINER" } { printf "%-16s %-8s %-9s %s\n", $1, $2, $3, $4 }'
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "grpcurl $GRPCURL_V" "https://github.com/fullstorydev/grpcurl/releases/download/$GRPCURL_V/grpcurl_${GRPCURL_V#v}_linux_$GRPCURL_ARCH.tar.gz" "$GRPCURL_SHA" "https://github.com/fullstorydev/grpcurl/releases/download/$GRPCURL_V/grpcurl_${GRPCURL_V#v}_checksums.txt" grpcurl.tgz "grpcurl_${GRPCURL_V#v}_linux_$GRPCURL_ARCH.tar.gz" || exit 2
tar -xzf grpcurl.tgz grpcurl
curl -fsSL -o api.proto "https://raw.githubusercontent.com/kubernetes/kubelet/$PODRES_REF/pkg/apis/podresources/v1/api.proto"
[ "$(sha256_of api.proto)" = "$PODRES_SHA" ] && echo "pod-resources api.proto at kubelet $PODRES_REF: sha256 ${PODRES_SHA:0:16}... matches the pin" || { echo "api.proto: CHECKSUM MISMATCH"; exit 2; }
chmod +x bin/kind bin/kubectl
echo
run <<'CMD'
kind version; kubectl version --client | head -1; jq --version
CMD

echo '## step 2: a kind cluster of its own: one control plane, one worker, Pod Security restricted by default'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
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
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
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
  - role: worker
    image: $NODE_IMAGE
YAML
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" >kind-create.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind-create.log || tail -25 kind-create.log
CMD
have_cluster=1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null 2>&1
# Docker copies the host's resolver search line into each node; drop it.
for n in $CP $W; do docker exec "$n" sh -c 'grep -v "^search" /etc/resolv.conf > /tmp/resolv.new && cat /tmp/resolv.new > /etc/resolv.conf'; done
cat >lab.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: lab
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: p19-01-low
value: 100
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: p19-01-high
value: 10000
YAML
run <<'CMD'
kubectl apply -f lab.yaml; kubectl get nodes
CMD
# The Python image is large for a busy host: pull it into the worker now, while the steps that follow run.
docker exec -d $W sh -c "crictl pull $PY > /root/pull-python.log 2>&1"

# Peak memory of the two node containers (every Pod runs inside one of them), sampled every few seconds.
sample() { docker stats --no-stream --format '{{.MemUsage}}' $CP $W 2>/dev/null | awk '{ v = $1; if (v ~ /GiB$/) { sub(/GiB/, "", v); v *= 1024 } else sub(/MiB/, "", v); s += v } END { printf "%d\n", s }'; }
( while :; do sample >>"$work/samples.txt"; sleep 4; done ) &
sampler=$!

echo '## step 3: what the worker runs with today'
run <<'CMD'
docker exec $W sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -oE -- '--(config|runtime-cgroups)=[^ ]+'
CMD
run <<'CMD'
docker exec $W grep -E '^(cgroupDriver|cgroupRoot|failSwapOn|imageGCHighThresholdPercent|evictionHard):|^  [a-z]+\.[a-zA-Z]+: ' /var/lib/kubelet/config.yaml
CMD
run <<'CMD'
cfg -c '.kubeletconfig | {cpuManagerPolicy, evictionHard, imageGCHighThresholdPercent, kubeReserved, systemReserved, enforceNodeAllocatable, maxPods}'
CMD
run <<'CMD'
res
CMD

echo '## step 4: the drop-in directory: reserve resources and set a hard eviction threshold'
cat >10-reserve.conf <<'YAML'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
kubeReserved:
  cpu: 200m
  memory: 256Mi
systemReserved:
  memory: 128Mi
evictionHard:
  memory.available: 100Mi
YAML
run <<'CMD'
docker exec $W mkdir -p $DROPIN
docker exec $W sh -c "printf ' --config-dir=$DROPIN' >> /etc/default/kubelet; cat /etc/default/kubelet"
CMD
dropin 10-reserve.conf <10-reserve.conf
run <<'CMD'
docker exec $W sh -c "tail -n +1 $DROPIN/*.conf"
CMD
run <<'CMD'
restart_kubelet
CMD
run <<'CMD'
docker exec $W sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -oE -- '--config-dir=[^ ]+'
cfg -c '.kubeletconfig | {evictionHard, kubeReserved, systemReserved}'
CMD
run <<'CMD'
res
CMD
cap=$(mi "$(nq capacity memory)") hp=$(mi "$(nq capacity hugepages-2Mi)") al=$(mi "$(nq allocatable memory)")
echo "memory: capacity ${cap}Mi - hugepages ${hp}Mi - kubeReserved 256Mi - systemReserved 128Mi - evictionHard 100Mi = $((cap - hp - 484))Mi; Allocatable reports ${al}Mi"
echo

echo '## step 5: Pod overhead: a RuntimeClass on the runc handler'
cat >runtimeclass.yaml <<'YAML'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: p19-01-overhead
handler: runc
overhead:
  podFixed:
    cpu: 100m
    memory: 64Mi
YAML
run <<'CMD'
cat runtimeclass.yaml; kubectl apply -f runtimeclass.yaml
CMD
RES='{requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 192Mi}}' EXTRA='  runtimeClassName: p19-01-overhead' pod with-overhead >with-overhead.yaml
RES='{requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 192Mi}}' pod without-overhead >without-overhead.yaml
run <<'CMD'
diff without-overhead.yaml with-overhead.yaml
CMD
run <<'CMD'
kubectl apply -f with-overhead.yaml -f without-overhead.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
CMD
run <<'CMD'
kubectl -n $NS get pod with-overhead -o jsonpath='{.spec.overhead}{"\n"}'; kubectl -n $NS get pod without-overhead -o jsonpath='{.spec.overhead}{"\n"}'
CMD
run <<'CMD'
kubectl describe node $W | grep -E 'Name +CPU Requests|^  p19-01-lab '
CMD
run <<'CMD'
for p in with-overhead without-overhead; do echo "$p: memory.max $(pcat $p memory.max), cpu.weight $(pcat $p cpu.weight)"; done
CMD
kubectl -n $NS delete pod with-overhead without-overhead --wait=true >/dev/null 2>&1
# The most one Pod can request: Allocatable minus what is requested already, less 32 MiB.
used=$(mi "$(kubectl describe node $W | awk '/^Allocated resources/ {f=1} f && /^  memory/ {print $2; exit}')")
al=$(mi "$(nq allocatable memory)")
fit=$((al - used - 32))
echo "worker: Allocatable ${al}Mi, already requested ${used}Mi; a Pod asking for ${fit}Mi fits, and the RuntimeClass adds 64Mi to it"
RES="{requests: {memory: ${fit}Mi}}" pod fits-plain >fits-plain.yaml
RES="{requests: {memory: ${fit}Mi}}" EXTRA='  runtimeClassName: p19-01-overhead' pod fits-no-more >fits-no-more.yaml
echo
run <<'CMD'
kubectl apply -f fits-plain.yaml; kubectl -n $NS wait --for=condition=Ready pod/fits-plain --timeout=90s; kubectl -n $NS delete pod fits-plain --wait=true
CMD
echo '# deliberate: the same request with the RuntimeClass no longer fits'
run <<'CMD'
kubectl apply -f fits-no-more.yaml; sleep 8; kubectl -n $NS get events --field-selector reason=FailedScheduling,involvedObject.name=fits-no-more -o jsonpath='{.items[0].message}{"\n"}'; kubectl -n $NS delete pod fits-no-more --wait=true
CMD

echo '## step 6: eviction: a soft and a hard memory threshold, then three hogs'
# The kubelet measures memory.available as capacity (the laptop's memory) minus
# the node container's working set, so a threshold that trips near a few hundred
# MiB of Pod memory sits near the top of the laptop's memory.
run <<'CMD'
docker exec $W rm $DROPIN/10-reserve.conf
CMD
A=$(kubectl get --raw "/api/v1/nodes/$W/proxy/stats/summary" | jq '.node.memory.availableBytes'); AM=$((A / 1048576))
echo "memory.available on the idle worker: ${AM}Mi"
echo
cat >20-eviction.conf <<YAML
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
evictionSoft:
  memory.available: "$((AM - 400))Mi"
evictionSoftGracePeriod:
  memory.available: 30s
evictionMaxPodGracePeriod: 10
evictionHard:
  memory.available: "$((AM - 700))Mi"
evictionMinimumReclaim:
  memory.available: 50Mi
evictionPressureTransitionPeriod: 30s
YAML
dropin 20-eviction.conf <20-eviction.conf
run <<'CMD'
cat 20-eviction.conf; restart_kubelet; res | grep -A4 Allocatable
CMD
RES='{requests: {memory: 64Mi}, limits: {memory: 64Mi, cpu: 100m}}' pod guaranteed-ok >guaranteed-ok.yaml
RES='{requests: {memory: 128Mi}}' pod burstable-ok >burstable-ok.yaml
CMD_HOG=$(hog 20 250)
echo '# the python image must be on the worker before the hogs start'
for i in $(seq 1 100); do docker exec $W crictl images 2>/dev/null | grep -q '^docker.io/library/python' && break; sleep 5; done
echo "python image on the worker after about $((i * 5))s"
echo
CMD=$CMD_HOG IMG=$PY RES='{requests: {memory: 16Mi}}' EXTRA='  priorityClassName: p19-01-low' pod hog-low >hog-low.yaml
CMD=$CMD_HOG IMG=$PY RES='{requests: {memory: 16Mi}}' EXTRA='  priorityClassName: p19-01-high' pod hog-high >hog-high.yaml
run <<'CMD'
cat hog-low.yaml; diff hog-low.yaml hog-high.yaml
CMD
echo '# deliberate: each hog has a small request and no memory limit, and grows to about 250 MiB'
run <<'CMD'
kubectl apply -f guaranteed-ok.yaml -f burstable-ok.yaml -f hog-low.yaml -f hog-high.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
CMD
nodecond MemoryPressure True 180
run <<'CMD'
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "MemoryPressure") | {type, status, reason}], .spec.taints'
CMD
await hog-low Failed 120
echo
run <<'CMD'
podtable
CMD
run <<'CMD'
kubectl -n $NS get pod hog-low -o json | jq '.status | {phase, reason, message}'
CMD
run <<'CMD'
kubectl get events -A --field-selector reason=EvictionThresholdMet,involvedObject.kind=Node -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
kubectl -n $NS get events --field-selector reason=Evicted -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
CMD
run <<'CMD'
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep "pods ranked for eviction" | tail -1' | sed -E 's/^.*(Eviction manager: pods ranked.*)$/\1/'
CMD
nodecond MemoryPressure False 150
run <<'CMD'
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "MemoryPressure") | {type, status, reason}], .spec.taints'
CMD
echo '# deliberate: a third hog, 700 MiB, at the default priority; the hard threshold needs no grace period'
CMD=$(hog 5 700) IMG=$PY RES='{requests: {memory: 16Mi}}' pod hog-hard >hog-hard.yaml
run <<'CMD'
kubectl apply -f hog-hard.yaml
CMD
await hog-hard Failed 120
run <<'CMD'
kubectl -n $NS get pod hog-hard -o json | jq '.status | {phase, reason, message}'; podtable
kubectl -n $NS get events --field-selector reason=Evicted --sort-by=.metadata.creationTimestamp -o custom-columns=OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
CMD
run <<'CMD'
kubectl -n $NS delete pod --all --wait=true
CMD

echo '## step 7: three ways to die, and the evidence each leaves'
echo '# deliberate: 1. a container that passes its own memory limit (64 MiB limit, 200 MiB write)'
RES='{requests: {memory: 32Mi}, limits: {memory: 64Mi}}' CMD=$(hog 2 200) IMG=$PY pod oom-limit >oom-limit.yaml
run <<'CMD'
kubectl apply -f oom-limit.yaml
CMD
await oom-limit Failed 90
run <<'CMD'
kubectl -n $NS get pod oom-limit -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
docker exec $W dmesg | grep 'oom-kill:constraint' | tail -1 | grep -oE 'oom_memcg=[^,]*,task_memcg=[^,]*' | sed -E 's/[0-9a-f]{64}/<id>/g'
docker exec $W dmesg | grep 'Memory cgroup out of memory' | tail -1 | grep -oE 'oom_score_adj:[0-9]+'
CMD
echo '# 2. the kubelet evicts a Pod: step 6 left the node conditions, the events and the status above'
echo '# 3. deliberate: no container limit at all, and the node container itself runs out of memory.'
echo '#    The kubelet thresholds go back to kind defaults (no memory eviction), and the node'
echo '#    container is limited to 900 MiB. The kubelet still believes the laptop has its memory.'
run <<'CMD'
docker exec $W rm $DROPIN/20-eviction.conf; restart_kubelet
docker update --memory 900m --memory-swap 900m $W
docker exec $W cat /sys/fs/cgroup/memory.max
docker exec $W cat /sys/fs/cgroup/memory.events
CMD
CMD=$(hog 5 1400) IMG=$PY pod oom-node >oom-node.yaml
run <<'CMD'
kubectl apply -f oom-node.yaml
CMD
await oom-node Failed 90
run <<'CMD'
podtable
CMD
run <<'CMD'
kubectl -n $NS get pod oom-node -o json | jq -c '{qos: .status.qosClass, limits: .spec.containers[0].resources.limits}'
docker exec $W dmesg | grep 'oom-kill:constraint' | tail -1 | grep -oE 'oom_memcg=[^,]*,task_memcg=[^,]*' | sed -E 's/[0-9a-f]{64}/<id>/g'
docker exec $W cat /sys/fs/cgroup/memory.events
kubectl get events -A --field-selector reason=SystemOOM
CMD
# docker update cannot clear a limit (0 means unchanged), so raise it out of reach.
docker update --memory 64g --memory-swap 64g $W >/dev/null
kubectl -n $NS delete pod --all --wait=true >/dev/null 2>&1
kubectl wait --for=condition=Ready node/$W --timeout=90s >/dev/null 2>&1

echo '## step 8: ephemeral storage: two limits, then a full disk'
echo '# deliberate: an emptyDir with a 30 Mi sizeLimit and 60 Mi written; a container limit of 40 Mi and 80 Mi written'
CMD='["sh", "-c", "dd if=/dev/zero of=/tmp/f bs=1M count=60 2>/dev/null; sleep 3600"]' TMPVOL='{sizeLimit: 30Mi}' pod scratch-over >scratch-over.yaml
CMD='["sh", "-c", "dd if=/dev/zero of=/tmp/f bs=1M count=80 2>/dev/null; sleep 3600"]' RES='{requests: {ephemeral-storage: 20Mi}, limits: {ephemeral-storage: 40Mi}}' pod limit-over >limit-over.yaml
run <<'CMD'
kubectl apply -f scratch-over.yaml -f limit-over.yaml
CMD
await scratch-over Failed 150
await limit-over Failed 150
run <<'CMD'
for p in scratch-over limit-over; do kubectl -n $NS get pod $p -o json | jq -c '.status | {phase, reason, message}'; done
CMD
nfs=$(kubectl get --raw "/api/v1/nodes/$W/proxy/stats/summary" | jq '.node.fs.availableBytes'); nfm=$((nfs / 1048576))
echo "nodefs.available on the worker: ${nfm}Mi"
echo
cat >40-disk.conf <<YAML
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
evictionHard:
  nodefs.available: "$((nfm - 300))Mi"
evictionPressureTransitionPeriod: 30s
YAML
dropin 40-disk.conf <40-disk.conf
run <<'CMD'
cat 40-disk.conf; restart_kubelet
CMD
echo '# deliberate: a Pod that writes 500 MiB to its emptyDir, past a threshold 300 MiB below what is free'
CMD='["sh", "-c", "dd if=/dev/zero of=/tmp/f bs=1M count=500 2>/dev/null; sleep 3600"]' RES='{requests: {ephemeral-storage: 10Mi}}' pod disk-hog >disk-hog.yaml
run <<'CMD'
kubectl apply -f disk-hog.yaml
CMD
nodecond DiskPressure True 120
run <<'CMD'
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "DiskPressure") | {type, status, reason}], .spec.taints'
CMD
await disk-hog Failed 90
run <<'CMD'
kubectl -n $NS get pod disk-hog -o json | jq '.status | {phase, reason, message}'
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep -E "pods ranked for eviction|cannot evict a critical pod" | tail -3' | sed -E 's/^.*(Eviction manager: .*)$/\1/'
CMD
run <<'CMD'
docker exec $W rm $DROPIN/40-disk.conf; kubectl -n $NS delete pod --all --wait=true; restart_kubelet; nodecond DiskPressure False 120
CMD

echo '## step 9: image garbage collection: the kubelet reclaims unused images before it evicts a Pod'
# kind turns image GC off (imageGCHighThresholdPercent: 100), and the kubelet's own
# image GC loop runs every five minutes, too slow for a lab. A hard threshold on
# imagefs.available above what is free runs the same reclaim at once.
ifm=$(( $(kubectl get --raw "/api/v1/nodes/$W/proxy/stats/summary" | jq '.node.runtime.imageFs.availableBytes') / 1048576 ))
cat >50-imagegc.conf <<YAML
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageMinimumGCAge: 10s
evictionHard:
  imagefs.available: "$((ifm + 1024))Mi"
evictionPressureTransitionPeriod: 30s
YAML
dropin 50-imagegc.conf <50-imagegc.conf
run <<'CMD'
docker exec $W crictl pull $BUSYBOX_UNUSED | tail -1
echo "images on the worker before: $(docker exec $W crictl images -q | wc -l)"
cat 50-imagegc.conf; restart_kubelet
CMD
nodecond DiskPressure True 90
sleep 15
run <<'CMD'
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "DiskPressure") | {type, status, reason}], .spec.taints'
echo "images on the worker after: $(docker exec $W crictl images -q | wc -l)"
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep -E "Attempting to delete unused images|unable to evict any pods|cannot evict a critical pod" | tail -4' | sed -E 's/^.*(image_gc_manager.go|eviction_manager.go)/\1/'
CMD
run <<'CMD'
docker exec $W rm $DROPIN/50-imagegc.conf; restart_kubelet; nodecond DiskPressure False 90
CMD

echo '## step 10: the static CPU manager, with a CPU reserved for the system'
cat >30-cpu.conf <<'YAML'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cpuManagerPolicy: static
cpuManagerPolicyOptions:
  strict-cpu-reservation: "true"
reservedSystemCPUs: "0"
YAML
dropin 30-cpu.conf <30-cpu.conf
echo '# deliberate: restart with the new policy and the old state file still in place'
run <<'CMD'
cat 30-cpu.conf; docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
docker exec $W systemctl restart kubelet; sleep 15; docker exec $W systemctl is-active kubelet
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep "differs from state checkpoint" | tail -1' | sed -E 's/^.*(could not restore state.*)$/\1/' | cut -c1-260
CMD
echo '# the documented procedure: stop the kubelet, delete the state file, start it'
run <<'CMD'
docker exec $W sh -c 'systemctl stop kubelet; rm /var/lib/kubelet/cpu_manager_state'
restart_kubelet
cfg -c '.kubeletconfig | {cpuManagerPolicy, cpuManagerPolicyOptions, reservedSystemCPUs}'
docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
res | grep -A3 Allocatable
CMD
RES='{requests: {cpu: "2", memory: 64Mi}, limits: {cpu: "2", memory: 64Mi}}' pod guaranteed-cpu >guaranteed-cpu.yaml
RES='{requests: {cpu: 100m, memory: 32Mi}, limits: {memory: 64Mi}}' pod burstable-cpu >burstable-cpu.yaml
run <<'CMD'
diff guaranteed-cpu.yaml burstable-cpu.yaml
kubectl apply -f guaranteed-cpu.yaml -f burstable-cpu.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
CMD
run <<'CMD'
for p in guaranteed-cpu burstable-cpu; do echo "$p: $(kubectl -n $NS get pod $p -o jsonpath='{.status.qosClass}') $(kubectl -n $NS exec $p -- grep Cpus_allowed_list /proc/self/status)"; done
docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
CMD
run <<'CMD'
for p in guaranteed-cpu burstable-cpu; do echo "$p: cpuset.cpus.effective $(ccat $p cpuset.cpus.effective)"; done
CMD
echo '# the pod-resources API, read over the kubelet socket with grpcurl inside the node'
docker cp grpcurl $W:/usr/local/bin/grpcurl >/dev/null 2>&1
docker cp api.proto $W:/usr/local/share/api.proto >/dev/null 2>&1
PRC='grpcurl -plaintext -unix -import-path /usr/local/share -proto api.proto -d {} /var/lib/kubelet/pod-resources/kubelet.sock v1.PodResourcesLister'
run <<CMD
docker exec $W sh -c "$PRC/List" | jq -c '.podResources[] | select(.namespace == "$NS") | {name, cpuIds: (.containers[0].cpuIds // [] | sort)}'
docker exec $W sh -c "$PRC/GetAllocatableResources" | jq -c '{cpuIds: (.cpuIds | sort), memory: (.memory // [] | length)}'
CMD
run <<'CMD'
kubectl -n $NS delete pod --all --wait=true
CMD

echo '## step 11: hugepages: a Pod request is a node resource of its own'
hp=$(nq capacity hugepages-2Mi)
echo "the worker reports hugepages-2Mi: $hp (kind nodes share the laptop's kernel; the pages come from the host)"
echo
if [ "$(mi "$hp")" -gt 8 ]; then
  RES='{requests: {memory: 32Mi, hugepages-2Mi: 4Mi}, limits: {memory: 32Mi, hugepages-2Mi: 4Mi}}' pod hugepages >hugepages.yaml
  run <<'CMD'
kubectl apply -f hugepages.yaml; kubectl -n $NS wait --for=condition=Ready pod/hugepages --timeout=90s
kubectl describe node $W | grep -E 'hugepages-2Mi'
echo "hugetlb.2MB.max in the Pod's cgroup: $(pcat hugepages hugetlb.2MB.max)"
CMD
else
  echo '# deliberate: the node has no hugepages, so the request cannot be met'
  RES='{requests: {memory: 32Mi, hugepages-2Mi: 4Mi}, limits: {memory: 32Mi, hugepages-2Mi: 4Mi}}' pod hugepages >hugepages.yaml
  run <<'CMD'
kubectl apply -f hugepages.yaml; sleep 8; kubectl -n $NS get events --field-selector reason=FailedScheduling,involvedObject.name=hugepages -o jsonpath='{.items[0].message}{"\n"}'
CMD
fi
kubectl -n $NS delete pod --all --wait=true >/dev/null 2>&1

echo '## step 12: the footprint, and the drop-in directory as the run leaves it'
echo "peak memory of the two node containers, sampled every few seconds: $(sort -n "$work/samples.txt" | tail -1)MiB"
echo
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W
CMD
[ -r /proc/pressure/memory ] && run <<'CMD'
cat /proc/pressure/memory
CMD
run <<'CMD'
docker exec $W ls $DROPIN
CMD
run <<'CMD'
kubectl delete -f lab.yaml -f runtimeclass.yaml --ignore-not-found --wait=false
CMD
