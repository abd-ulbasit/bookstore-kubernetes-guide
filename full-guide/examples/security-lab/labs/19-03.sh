#!/usr/bin/env bash
# Chapter 19.03: the Pod start path, the container runtime and node debugging.
# Tier A (kind).
#
# What it shows. One kind cluster of its own (one control plane, one worker).
# (1) A healthy Pod's start, read from the API (events, conditions), from the
# runtime (the containerd journal, crictl pods, ps, inspectp) and as the OCI
# runtime spec the container really got, set beside the Pod spec. (2) Eight
# start failures induced on purpose, one for each step of the start path:
# FailedScheduling, FailedMount, ErrImagePull then ImagePullBackOff,
# CreateContainerConfigError, an image of the other CPU architecture (exec
# format error), a missing command, a start-up crash, and FailedCreatePodSandBox
# from a broken CNI configuration file. Each is read from the Pod status, the
# events and crictl on the node. A CNI plugin is also called by hand. (3) A
# static Pod and its mirror Pod. (4) The node toolkit: nsenter, ss, ip, tcpdump
# and strace from a debug Pod made by kubectl debug node (a node image does not
# ship tcpdump or strace), and the kernel log after an OOM kill. (5) The runtime
# and registries: containerd config dump, a hosts.toml, a pull-through mirror
# (registry:2 proxying Docker Hub) that the node pulls through, the mirror's log,
# a mirror outage that falls back to Docker Hub, and the kubelet's
# serializeImagePulls and maxParallelImagePulls.
#
# What it creates. Its own kind cluster, p19-03-startpath, in its own
# kubeconfig file, so no cluster of yours is touched. It checks that the kubectl
# context starts with kind-. In that cluster it creates two namespaces:
# p19-03-start, labelled restricted, where every Pod carries the section 1
# baseline and a default-deny NetworkPolicy applies; and p19-03-debug, labelled
# privileged for enforce (and restricted for audit and warn), which holds only
# the debug Pod that kubectl debug node needs (host namespaces, a privileged
# container and the node's root filesystem). The privilege is the point of that
# step, and the namespace has an entry in security/namespace-exceptions.yaml.
# It also starts one Docker container, p19-03-mirror, on the kind network. The
# script deletes the cluster and the container at the end. A kind node is a
# container on the machine that runs kind, so node work is a docker exec into
# it. Nothing here reaches a cloud account; the images come from Docker Hub.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow, so the fsync is skipped. Never set it on a
# cluster whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/.
#
# Tools. kind and kubectl are downloaded here at a pinned release and checked
# against the SHA-256 published beside it. Third-party images are pinned by
# digest. docker, curl and jq are taken from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p19-03-startpath
NS=p19-03-start DBG=p19-03-debug
CP=$CLUSTER-control-plane W=$CLUSTER-worker
MIRROR=p19-03-mirror
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BB=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36, an index
BB_AMD64=busybox@sha256:b7f3d86d6e84fc17718c48bcde1450807faa2d56704205c697b4bd5df7b9e29f # 1.36, linux/amd64 only
BB_ARM64=busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05 # 1.36, linux/arm64 only
NETSHOOT=nicolaka/netshoot@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a # v0.17
REGISTRY=registry@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373 # 2.8.3
PY_D=sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d # python 3.13.18-alpine
RD_D=sha256:5624857f9a20b7d187dcf8d14b2aa7a5e4bf853ffb8658ceb83b6dfa74d6ab22 # redis 8.6.10-alpine
NX_D=sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e # nginx-unprivileged 1.31.7-alpine
PY=docker.io/library/python@$PY_D RD=docker.io/library/redis@$RD_D NX=docker.io/nginxinc/nginx-unprivileged@$NX_D
DROPIN=/etc/kubernetes/kubelet.conf.d

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export CP W NS DBG BB
have_cluster=0 SAMPLER=""
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  docker rm -f "$MIRROR" >/dev/null 2>&1
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 OTHER=$BB_ARM64 ;; aarch64|arm64) arch=arm64 OTHER=$BB_AMD64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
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
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# --- helpers for Pods, events and the node -----------------------------------
# pod NAME IMAGE COMMAND_JSON [CONTAINER_EXTRA] [POD_EXTRA] [MOUNT_EXTRA]: print a complete Pod
# that carries the baseline. RES overrides the resources; the extras are YAML
# lines already indented (6 spaces inside the container, 2 for the Pod).
pod() {
  local res=${RES:-'{requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 64Mi}}'}
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
  labels: {app: $1}
spec:
  serviceAccountName: p19-03-app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $2
      command: $3
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources: $res
${4:-}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
${6:-}
  volumes:
    - {name: tmp, emptyDir: {}}
${5:-}
YAML
}
SLEEP='["sleep","3600"]'
# ev POD [NS]: the events of one object: type, reason, the component that wrote it, message.
ev() { kubectl -n "${2:-$NS}" get events --field-selector involvedObject.name="$1" -o json | jq -r '.items | sort_by(.lastTimestamp // .eventTime) | .[] | [.type, .reason, (.source.component // .reportingComponent), (.message | gsub("\n"; " "))] | join(" | ")' | cut -c1-430 | uniq; }
# st POD: where the Pod stands: phase, node, container state and the last exit.
st() { kubectl -n $NS get pod "$1" -o json | jq -c '{phase: .status.phase, node: .spec.nodeName, state: ((.status.containerStatuses[0].state // {"none": {}}) | to_entries[0] | {(.key): (.value.reason // "")}), last_exit: (.status.containerStatuses[0].lastState.terminated // {} | {reason, exitCode}), restarts: .status.containerStatuses[0].restartCount, not_true: [.status.conditions[]? | select(.status != "True") | .type]}'; }
# reason POD: the waiting or terminated reason of the first container.
reason() { kubectl -n $NS get pod "$1" -o json 2>/dev/null | jq -r '.status.containerStatuses[0].state | (.waiting.reason // .terminated.reason // (if .running then "Running" else "" end))'; }
# waitr POD REASON [SECONDS]: poll until the Pod's reason is REASON.
waitr() { local t0=$SECONDS; until [ "$(reason "$1")" = "$2" ]; do [ $((SECONDS-t0)) -ge "${3:-120}" ] && { echo "timeout: $1 is '$(reason "$1")', not $2"; return 1; }; sleep 2; done; }
# waitn POD N [SECONDS]: poll until the first container has restarted N times.
waitn() { local t0=$SECONDS; until [ "$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo 0)" -ge "$2" ]; do [ $((SECONDS-t0)) -ge "${3:-120}" ] && { echo "timeout: $1 restarted fewer than $2 times"; return 1; }; sleep 2; done; }
# waitp POD [SECONDS]: poll until the Pod is Running and Ready.
waitp() { kubectl -n "${3:-$NS}" wait --for=condition=Ready "pod/$1" --timeout="${2:-120}s" >/dev/null 2>&1 || echo "timeout: $1 is not Ready after ${2:-120}s"; }
# crictl on the worker.
cr() { docker exec "$W" crictl "$@"; }
# sandbox and container ids of a Pod, by name.
sbid() { cr pods --name "^$1\$" -q | head -1; }
cid() { cr ps -a --label "io.kubernetes.pod.name=$1" -q | head -1; }
cfg() { kubectl get --raw "/api/v1/nodes/$W/proxy/configz" | jq "$@"; }
restart_kubelet() {
  local t0=$SECONDS i
  docker exec $W systemctl restart kubelet || return 1
  sleep 5
  for i in $(seq 1 40); do cfg -e .kubeletconfig >/dev/null 2>&1 && break; sleep 3; done
  sleep 10
  kubectl wait --for=condition=Ready node/$W --timeout=90s >/dev/null 2>&1
  echo "kubelet restarted: configz answers and the node reported Ready again after about $((SECONDS - t0))s"
}
# rmi DIGEST: remove the worker's images whose repo digest is DIGEST.
rmi() { local id; for id in $(cr images -o json | jq -r --arg d "$1" '.images[] | select(any(.repoDigests[]?; endswith($d))) | .id'); do cr rmi "$id" >/dev/null 2>&1; done; }
# pulled PREFIX: the "Pulled" events of Pods whose name starts with PREFIX.
pulled() { kubectl -n $NS get events -o json | jq -r --arg p "$1" '.items | map(select(.reason == "Pulled" and (.involvedObject.name | startswith($p)))) | sort_by(.lastTimestamp) | .[] | [.involvedObject.name, (.message | sub("^Successfully pulled image \"[^\"]*\" "; "") | sub(" Image size: [0-9]+ bytes."; ""))] | join(" | ")'; }

# Sample the two node containers' memory every few seconds, for the peak at the end.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$CP" "$W" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); s+=v} END{if (NR) print s}'; sleep 4; done ) >"$work/samples.txt" &
SAMPLER=$!

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
each <<'CMD'
kind version
kubectl version --client | head -1
CMD

echo '## step 2: a kind cluster of its own: one control plane, one worker'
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
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
each <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
docker exec $W runc --version | head -1
docker exec $W crictl --version
CMD

echo '## step 3: what the node image ships, and what it does not'
each <<'CMD'
docker exec $W sh -c 'for t in crictl ctr nsenter ip ss journalctl dmesg tcpdump strace perf bpftrace; do printf "%-10s " $t; command -v $t || echo "not in the image"; done'
CMD

# The debug image is large: pull it on the worker now, while the earlier steps run.
docker exec $W crictl pull $NETSHOOT >"$work/prepull.log" 2>&1 &

echo '## step 4: the namespaces: restricted for the Pods, privileged for one debug Pod, and the allow rules'
cat >ns.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
# Privileged on purpose, for the one node debug Pod of step 18. Registered in
# security/namespace-exceptions.yaml. Lab cluster only.
apiVersion: v1
kind: Namespace
metadata:
  name: p19-03-debug
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-03-app
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-to-web
  namespace: $NS
spec:
  podSelector: {matchLabels: {app: web}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: client}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress
  namespace: $NS
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: web}}}]
      ports: [{protocol: TCP, port: 8080}]
YAML
each <<'CMD'
kubectl apply -f ns.yaml
kubectl get ns $NS $DBG -L pod-security.kubernetes.io/enforce
CMD

echo '## step 5: a healthy Pod, read from the API: events and conditions'
pod ok $BB "$SLEEP" >ok.yaml
each <<'CMD'
kubectl apply -f ok.yaml
CMD
waitp ok 240
each <<'CMD'
ev ok
kubectl -n $NS get pod ok -o json | jq -r '.status.conditions[] | [.lastTransitionTime, .type, .status] | join(" ")' | sort
CMD

echo '## step 6: the same start, read from the runtime: the containerd journal and crictl'
SB=$(sbid ok); CID=$(cid ok)
each <<'CMD'
docker exec $W journalctl -u containerd --no-pager -o cat | grep -E "$SB|$CID|PullImage.*busybox" | grep -E 'RunPodSandbox for|PullImage|CreateContainer within|StartContainer for' | sed -E 's/^time="[^"]*" level=info msg=//' | cut -c1-230
docker exec $W crictl pods --name '^ok$'
docker exec $W crictl ps -a --label io.kubernetes.pod.name=ok
docker exec $W crictl inspectp "$SB" | jq '{state: .status.state, ip: .status.network.ip, runtimeHandler: .status.runtimeHandler, pid: .info.pid, netns: [.info.runtimeSpec.linux.namespaces[] | select(.type == "network")]}'
CMD

echo '## step 7: the OCI runtime spec the container got, beside the Pod spec'
each <<'CMD'
kubectl -n $NS get pod ok -o json | jq -c '{podUser: .spec.securityContext | {runAsUser, runAsGroup, seccompProfile}, container: .spec.containers[0].securityContext, memory: .spec.containers[0].resources.limits.memory, volumeMounts: [.spec.containers[0].volumeMounts[].mountPath]}'
docker exec $W crictl inspect "$CID" | jq -c '.info.runtimeSpec | {user: .process.user, noNewPrivileges: .process.noNewPrivileges, oomScoreAdj: .process.oomScoreAdj, capabilities: .process.capabilities, rootReadonly: .root.readonly, seccomp: (.linux.seccomp | {defaultAction, rules: (.syscalls | length)}), memoryLimit: .linux.resources.memory.limit, cpuShares: .linux.resources.cpu.shares, maskedPaths: (.linux.maskedPaths | length), readonlyPaths: (.linux.readonlyPaths | length), args: .process.args}'
docker exec $W crictl inspect "$CID" | jq -r '.info.runtimeSpec.mounts[] | [.destination, .type, (.options | join(","))] | @tsv'
docker exec $W crictl inspect "$CID" | jq -c '.info.runtimeSpec.linux.namespaces[] | [.type, .path]'
CMD

echo '## step 8: seven start failures at once (deliberate), one Pod for each'
cat >failures.yaml <<YAML
$(RES='{requests: {cpu: "64", memory: 8Mi}, limits: {memory: 64Mi}}' pod f-sched $BB "$SLEEP")
---
$(pod f-mount $BB "$SLEEP" "" $'  # deliberate: the ConfigMap does not exist yet\n    - {name: cfgvol, configMap: {name: p19-03-missing}}' $'        - {name: cfgvol, mountPath: /etc/cfg}')
---
$(pod f-pull busybox:no-such-tag-p19-03 "$SLEEP")
---
$(pod f-cfg $BB "$SLEEP" $'      env: [{name: APP_MODE, valueFrom: {configMapKeyRef: {name: p19-03-cfg, key: mode}}}]')
---
$(pod f-arch $OTHER '["/bin/sleep","3600"]')
---
$(pod f-cmd $BB '["/no/such/binary"]')
---
$(pod f-crash $BB '["sh","-c","echo fatal: no config at /etc/app.conf >&2; exit 3"]')
YAML
each <<'CMD'
kubectl create configmap p19-03-cfg -n $NS --from-literal=other=1
kubectl apply -f failures.yaml
CMD
waitr f-pull ImagePullBackOff 180; waitr f-cfg CreateContainerConfigError 60; waitn f-crash 3 180; waitn f-cmd 3 60; waitn f-arch 3 60
echo

echo '## step 9: FailedScheduling: no node yet, so the scheduler owns the Pod'
each <<'CMD'
st f-sched
ev f-sched
CMD
echo '## step 10: FailedMount: a volume the kubelet cannot set up keeps the Pod in ContainerCreating'
each <<'CMD'
st f-mount
ev f-mount
CMD
echo '## step 11: ErrImagePull, then ImagePullBackOff: the image step, which the kubelet asks the runtime for'
each <<'CMD'
st f-pull
ev f-pull
docker exec $W crictl pull docker.io/library/busybox:no-such-tag-p19-03
CMD
echo '## step 12: CreateContainerConfigError: the kubelet cannot build the container config, so no container exists'
each <<'CMD'
st f-cfg
ev f-cfg
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-cfg
CMD
echo '## step 12b: add the missing key; the same Pod starts without being recreated'
each <<'CMD'
kubectl -n $NS patch configmap p19-03-cfg --type merge -p '{"data":{"mode":"fast"}}'
CMD
waitp f-cfg 120
each <<'CMD'
st f-cfg
CMD
echo '## step 13: exec format error: the image is for the other CPU architecture, found only when the runtime starts it'
each <<'CMD'
st f-arch
ev f-arch
kubectl -n $NS logs f-arch
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-arch
docker exec $W crictl inspect "$(cid f-arch)" | jq -c '.status | {state, reason, exitCode, message}'
CMD
echo '## step 14: a command that does not exist (the runtime), and a process that exits at once (the app)'
each <<'CMD'
st f-cmd
docker exec $W crictl inspect "$(cid f-cmd)" | jq -c '.status | {state, reason, exitCode, message}'
st f-crash
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-crash
docker exec $W crictl logs "$(cid f-crash)"
docker exec $W crictl inspect "$(cid f-crash)" | jq -c '.status | {state, reason, exitCode}'
CMD
echo '## step 14b: create the ConfigMap the volume names; the mount recovers and the Pod starts'
each <<'CMD'
kubectl -n $NS create configmap p19-03-missing --from-literal=a=1
CMD
waitp f-mount 240
each <<'CMD'
st f-mount
kubectl -n $NS get pods
CMD

echo '## step 15: FailedCreatePodSandBox from a broken CNI file (deliberate)'
kubectl delete pod f-sched f-pull f-arch f-cmd f-crash -n $NS --wait=false >/dev/null 2>&1
pod f-cni $BB "$SLEEP" >f-cni.yaml
each <<'CMD'
docker exec $W ls /etc/cni/net.d /opt/cni/bin
docker exec $W crictl info | jq -r '.status.conditions[] | [.type, .status] | @tsv'
CMD
run <<'CMD'
docker exec -i $W sh -c 'cat > /etc/cni/net.d/05-p19-03-broken.conflist' <<'JSON'
{"cniVersion": "1.0.0", "name": "p19-03-broken", "plugins": [{"type": "p19-03-missing"}]}
JSON
CMD
sleep 3
each <<'CMD'
kubectl apply -f f-cni.yaml
CMD
sleep 40
each <<'CMD'
st f-cni
ev f-cni
docker exec $W crictl pods --name '^f-cni$'
docker exec $W crictl info | jq -r '.status.conditions[] | [.type, .status] | @tsv'
CMD
echo '## step 15b: remove the broken file; the kubelet retries the sandbox and the Pod starts'
each <<'CMD'
docker exec $W rm /etc/cni/net.d/05-p19-03-broken.conflist
CMD
waitp f-cni 240
each <<'CMD'
st f-cni
ev f-cni | tail -n 4
CMD

echo '## step 16: a CNI plugin called by hand, in a network namespace of its own'
each <<'CMD'
docker exec $W sh -c 'cat /etc/cni/net.d/*.conflist' | jq -c '{name, plugins: [.plugins[].type]}'
docker exec $W ip netns add p19-03-demo
docker exec $W sh -c 'echo "{\"cniVersion\":\"1.0.0\"}" | CNI_COMMAND=VERSION /opt/cni/bin/loopback'
docker exec $W sh -c 'echo "{\"cniVersion\":\"1.0.0\",\"name\":\"lo\",\"type\":\"loopback\"}" | CNI_COMMAND=ADD CNI_CONTAINERID=p19-03-demo CNI_NETNS=/var/run/netns/p19-03-demo CNI_IFNAME=lo CNI_PATH=/opt/cni/bin /opt/cni/bin/loopback' | jq -c '{cniVersion, interfaces}'
docker exec $W ip netns exec p19-03-demo ip -br link
docker exec $W ip netns del p19-03-demo
CMD

echo '## step 17: a static Pod and its mirror Pod'
sed "s/name: ok/name: static-web/; s/app: ok/app: static-web/; /serviceAccountName/d" ok.yaml >static-web.yaml
each <<'CMD'
docker exec $W grep staticPodPath /var/lib/kubelet/config.yaml
docker exec -i $W sh -c 'cat > /etc/kubernetes/manifests/static-web.yaml' < static-web.yaml
CMD
M=static-web-$W
waitp $M 120
each <<'CMD'
kubectl -n $NS get pod $M -o wide
kubectl -n $NS get pod $M -o json | jq -c '{owner: [.metadata.ownerReferences[] | {kind, name}], annotations: (.metadata.annotations | with_entries(select(.key | startswith("kubernetes.io/config"))))}'
docker exec $W crictl ps --label io.kubernetes.pod.name=$M
CMD
UID1=$(kubectl -n $NS get pod $M -o jsonpath='{.metadata.uid}'); C1=$(cid $M)
echo '## step 17b: delete the mirror Pod through the API (deliberate): the kubelet recreates it and the container is untouched'
each <<'CMD'
kubectl -n $NS delete pod $M
CMD
sleep 12
UID2=$(kubectl -n $NS get pod $M -o jsonpath='{.metadata.uid}'); C2=$(cid $M)
each <<'CMD'
kubectl -n $NS get pod $M
[ "$UID1" != "$UID2" ] && echo "mirror Pod UID: changed" || echo "mirror Pod UID: same"
[ "$C1" = "$C2" ] && echo "container id: unchanged" || echo "container id: changed"
CMD
echo '## step 17c: remove the manifest from the node; the kubelet notices on its next scan and the Pod and its mirror go'
each <<'CMD'
docker exec $W rm /etc/kubernetes/manifests/static-web.yaml
CMD
for i in $(seq 1 30); do kubectl -n $NS get pod $M >/dev/null 2>&1 || break; sleep 3; done
each <<'CMD'
kubectl -n $NS get pod $M
CMD

echo '## step 18: kubectl debug node: refused in the restricted namespace (deliberate), allowed in the privileged one'
each <<'CMD'
kubectl debug node/$W -n $NS --image=$NETSHOOT --profile=sysadmin -- sleep 60
kubectl debug node/$W -n $DBG --image=$NETSHOOT --profile=sysadmin -- sleep 3000
CMD
D=$(kubectl -n $DBG get pods -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
waitp "$D" 600 $DBG
dx() { kubectl -n $DBG exec "$D" -- "$@"; }
each <<'CMD'
kubectl -n $DBG get pod $D -o json | jq -c '.spec | {hostPID, hostNetwork, hostIPC, privileged: .containers[0].securityContext.privileged, hostPaths: [.volumes[].hostPath.path | select(. != null)]}'
dx sh -c 'for t in nsenter ss ip tcpdump strace; do command -v $t; done'
CMD

echo '## step 19: a web Pod and a client, then its sockets, packets and system calls from the node'
pod web $BB '["sh","-c","echo hello-from-web > /tmp/index.html; exec httpd -f -p 8080 -h /tmp"]' >web.yaml
kubectl apply -f web.yaml >/dev/null 2>&1; waitp web 120
WEBIP=$(kubectl -n $NS get pod web -o jsonpath='{.status.podIP}')
pod client $BB "[\"sh\",\"-c\",\"while true; do wget -q -T 2 -O /dev/null http://$WEBIP:8080/; sleep 1; done\"]" >client.yaml
kubectl apply -f client.yaml >/dev/null 2>&1; waitp client 120
WPID=$(docker exec $W crictl inspect "$(cid web)" | jq .info.pid)
each <<'CMD'
echo "the web container is PID $WPID on the node"
dx chroot /host crictl inspect "$(cid web)" | jq .info.pid
docker exec $W nsenter -t "$WPID" -n ip -br addr
dx nsenter -t "$WPID" -n ip -br addr
dx nsenter -t "$WPID" -n ss -tlnp
dx nsenter -t "$WPID" -m -p ps
dx nsenter -t "$WPID" -n timeout 20 tcpdump -l -nn -i eth0 -c 8 -A 'tcp port 8080' 2>&1 | grep -E 'listening|IP |GET|Host:|User-Agent|packets captured'
dx sh -c "timeout 6 strace -f -p $WPID -e trace=accept4,read,write -tt 2>&1 | head -n 10"
CMD

echo '## step 20: the kernel log: an OOM kill (deliberate) seen from the node'
pod hog $BB '["tail","/dev/zero"]' "" $'  restartPolicy: Never' >hog.yaml
kubectl apply -f hog.yaml >/dev/null 2>&1; waitr hog OOMKilled 120
HUID=$(kubectl -n $NS get pod hog -o jsonpath='{.metadata.uid}' | tr - _)
sleep 3
each <<'CMD'
st hog
dx sh -c "dmesg | grep -F '$HUID' | grep -o 'kubelet-kubepods-burstable-pod[0-9a-f_]*.slice' | head -n 1"
dx sh -c "dmesg | grep -F '$HUID' | grep -E '\] oom-kill:' | sed -E 's/oom-kill:(constraint=[A-Z_]+).*(task=[^,]*,pid=[0-9]+,uid=[0-9]+).*/\1 \2/'"
dx sh -c "dmesg | grep -E 'Killed process [0-9]+ \(tail\)' | tail -n 1 | cut -c1-200"
CMD

echo '## step 21: the runtime: its configuration, as containerd 2 dumps it'
each <<'CMD'
docker exec $W containerd config dump 2>/dev/null | grep -nE "^version|config_path|SystemdCgroup|snapshotter =|sandbox =|default_runtime_name"
docker exec $W crictl info | jq -c '.config.cni'
docker exec $W sh -c 'ls /etc/containerd; ls /etc/containerd/certs.d 2>&1 | head -n 5'
CMD

echo '## step 22: a pull-through mirror: registry:2 proxying Docker Hub, and a hosts.toml on the node'
docker pull -q $REGISTRY >/dev/null 2>&1
each <<'CMD'
docker run -d --name $MIRROR --network kind --memory 256m --read-only --tmpfs /var/lib/registry --cap-drop ALL --security-opt no-new-privileges -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io $REGISTRY >/dev/null && echo "mirror started"
CMD
for i in $(seq 1 30); do docker exec $W curl -fs http://$MIRROR:5000/v2/ >/dev/null 2>&1 && break; sleep 1; done
# The lab host's harness may have put its own docker.io entry on the node: move it aside.
docker exec $W sh -c '[ -d /etc/containerd/certs.d/docker.io ] && mv /etc/containerd/certs.d/docker.io /etc/containerd/certs.d/docker.io.saved'
run <<'CMD'
docker exec $W curl -s http://$MIRROR:5000/v2/; echo
docker exec -i $W sh -c 'mkdir -p /etc/containerd/certs.d/docker.io && cat > /etc/containerd/certs.d/docker.io/hosts.toml' <<TOML
server = "https://registry-1.docker.io"

[host."http://$MIRROR:5000"]
  capabilities = ["pull", "resolve"]
TOML
docker exec $W cat /etc/containerd/certs.d/docker.io/hosts.toml
CMD
# A pull, tried up to three times: Docker Hub is a network away and the lab host may be busy.
cpull() { local i; for i in 1 2 3; do timeout 240 docker exec $W crictl pull "$1" 2>&1 && return 0; echo "(pull attempt $i failed)"; done; return 1; }
each <<'CMD'
cpull $PY
cpull $RD
docker logs $MIRROR 2>&1 | grep 'response completed' | sed -E 's/.*method=([A-Z]+).*uri="([^"]*)".*useragent="([^"]*)".*status=([0-9]+).*/\1 \2 \3 \4/' | cut -c1-170 | head -n 12
docker exec $MIRROR sh -c 'ls /var/lib/registry/docker/registry/v2/repositories/library; du -sh /var/lib/registry | cut -f1'
CMD

echo '## step 23: the mirror stops (deliberate): containerd falls back to Docker Hub'
each <<'CMD'
docker stop $MIRROR >/dev/null && echo "mirror stopped"
cpull $NX
docker exec $W journalctl -u containerd --no-pager -o cat | grep 'trying next host' | tail -n 2 | cut -c1-260
docker start $MIRROR >/dev/null && echo "mirror started again"
CMD
for i in $(seq 1 30); do docker exec $W curl -fs http://$MIRROR:5000/v2/ >/dev/null 2>&1 && break; sleep 1; done

echo '## step 24: the kubelet pulls one image at a time by default; three Pods, three images'
pod pull-py $PY "$SLEEP" >pull-py.yaml; pod pull-rd $RD "$SLEEP" >pull-rd.yaml; pod pull-nx $NX "$SLEEP" >pull-nx.yaml
# pulls: remove the three images, create three Pods at once, print each Pod's pull time.
pulls() {
  rmi $PY_D; rmi $RD_D; rmi $NX_D; kubectl -n $NS delete events --all >/dev/null 2>&1
  kubectl apply -f pull-py.yaml -f pull-rd.yaml -f pull-nx.yaml >/dev/null 2>&1
  kubectl -n $NS wait --for=condition=Ready pod/pull-py pod/pull-rd pod/pull-nx --timeout=300s >/dev/null 2>&1
  pulled pull-
  kubectl -n $NS delete pod pull-py pull-rd pull-nx --wait=true >/dev/null 2>&1
}
cpull $RD >/dev/null; cpull $NX >/dev/null
each <<'CMD'
cfg -c '.kubeletconfig | {serializeImagePulls, maxParallelImagePulls}'
pulls
CMD
echo '## step 24b: maxParallelImagePulls with serializeImagePulls left true (deliberate): the kubelet refuses to start'
docker exec $W sh -c "mkdir -p $DROPIN; printf ' --config-dir=$DROPIN' >> /etc/default/kubelet"
each <<'CMD'
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nmaxParallelImagePulls: 3\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pulls.conf"
docker exec $W systemctl restart kubelet
CMD
sleep 12
each <<'CMD'
docker exec $W systemctl is-active kubelet
docker exec $W journalctl -u kubelet --no-pager -o cat | grep -i 'maxParallelImagePulls' | tail -n 1 | cut -c1-260
CMD
echo '## step 24c: serializeImagePulls false and maxParallelImagePulls 3; the same three pulls'
each <<'CMD'
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nserializeImagePulls: false\nmaxParallelImagePulls: 3\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pulls.conf"
restart_kubelet
cfg -c '.kubeletconfig | {serializeImagePulls, maxParallelImagePulls}'
pulls
CMD

echo '## step 25: the footprint'
echo "peak memory of the two node containers, sampled every few seconds: $(sort -n "$work/samples.txt" | tail -1)MiB"
echo
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W $MIRROR
CMD
[ -r /proc/pressure/memory ] && each <<'CMD'
cat /proc/pressure/memory
CMD
