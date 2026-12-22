#!/usr/bin/env bash
# Chapter 19.03: two node faults taken all the way to the fix. Tier A (kind).
# It stands alone: it does not need 19-03.sh to have run.
#
# What it shows. (1) Steps 13b to 13d: the exec format error of step 13, how to
# read the CPU architecture a digest is for (the registry, with docker buildx
# imagetools, and the node, with crictl inspecti), and the fix: the Pod's image
# set to the multi-arch index digest. (2) Steps 23b to 23f: a hosts.toml whose
# server line points at a dead mirror (deliberate). Pulls from that registry
# fail and name the mirror, while ctr without --hosts-dir still pulls. The fix
# is the server line alone; containerd is not restarted (same PID).
#
# What it creates. Its own kind cluster, p19-03-teach (one control plane, one
# worker), in its own kubeconfig file, and one namespace in it, p19-03-teach,
# labelled restricted, with a default-deny NetworkPolicy. Node work is docker
# exec into the worker container: it writes
# /etc/containerd/certs.d/registry.k8s.io/hosts.toml there and removes it. The
# registry used for the fault is registry.k8s.io and the dead address is a
# closed port on the node itself. The cluster is deleted at the end. Nothing
# reaches a cloud account.
#
# etcd runs with unsafe-no-fsync: the lab cluster is disposable. Never set it
# on a cluster whose data you need.
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the published SHA-256. Images are pinned by digest. docker (with buildx),
# curl and jq are taken from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
fail() { echo "FAILED: $*" >&2; exit 1; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p19-03-teach
NS=p19-03-teach
W=$CLUSTER-worker
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BB_INDEX=docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36, an index
BB_AMD64=docker.io/library/busybox@sha256:b7f3d86d6e84fc17718c48bcde1450807faa2d56704205c697b4bd5df7b9e29f # 1.36, linux/amd64 only
BB_ARM64=docker.io/library/busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05 # 1.36, linux/arm64 only
PAUSE=registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097 # 3.9, an index
DEAD=http://127.0.0.1:5999
HOSTS=/etc/containerd/certs.d/registry.k8s.io

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
docker buildx version >/dev/null 2>&1 || { echo "docker buildx is not installed" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export W NS
have_cluster=0
cleanup() {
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
SLEEP='["sleep","3600"]'
case "$arch" in
  amd64) WRONG=$BB_ARM64 ;;
  arm64) WRONG=$BB_AMD64 ;;
esac
export BB_INDEX WRONG PAUSE DEAD HOSTS

echo '## step 1b: the tools and a kind cluster of its own, p19-03-teach'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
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
              # Lab clusters are disposable.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
YAML
have_cluster=1
each <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1 || fail "nodes are not Ready"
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
YAML
each <<'CMD'
kubectl apply -f ns.yaml
kubectl get node $W -o jsonpath='{.status.nodeInfo.architecture}{" "}{.status.nodeInfo.containerRuntimeVersion}{"\n"}'
CMD

echo '## step 13b: the failure again (deliberate): the image digest is for the other CPU architecture'
pod f-arch "$WRONG" '["/bin/sleep","3600"]' >f-arch.yaml
each <<'CMD'
kubectl apply -f f-arch.yaml
CMD
waitn f-arch 2 240
each <<'CMD'
kubectl -n $NS get pod f-arch
kubectl -n $NS logs f-arch
CMD

echo '## step 13c: read the architecture a digest is for: at the registry, then on the node'
each <<'CMD'
docker buildx imagetools inspect --raw $WRONG | jq -c '{mediaType, platform, config: .config.mediaType}'
docker buildx imagetools inspect $WRONG --format '{{json .Image}}' | jq -c '{os, architecture}'
docker exec $W crictl inspecti $WRONG | jq -c '.info.imageSpec | {os, architecture}'
docker buildx imagetools inspect --raw $BB_INDEX | jq -r '.mediaType, (.manifests[] | select(.platform.architecture == "amd64" or .platform.architecture == "arm64") | .platform.os + "/" + .platform.architecture + " " + .digest)'
CMD

echo '## step 13d: the fix: set the image to the index digest, and the same Pod starts'
before=$(kubectl -n $NS get pod f-arch -o jsonpath='{.metadata.uid}')
each <<'CMD'
kubectl -n $NS set image pod/f-arch app=$BB_INDEX
CMD
waitp f-arch 330
after=$(kubectl -n $NS get pod f-arch -o jsonpath='{.metadata.uid}')
each <<'CMD'
kubectl -n $NS get pod f-arch
kubectl -n $NS get pod f-arch -o json | jq -r '.spec.containers[0].image, .status.containerStatuses[0].imageID'
kubectl -n $NS exec f-arch -- uname -m
docker exec $W crictl inspecti $BB_INDEX | jq -c '.info.imageSpec | {os, architecture}'
CMD
[ -n "$before" ] && [ "$before" = "$after" ] && echo "Pod UID: unchanged" || echo "Pod UID: changed"
echo

echo '## step 23b: a hosts.toml whose server line points at a dead mirror (deliberate), and a Pod that pulls from that registry'
docker exec $W sh -c "[ ! -e $HOSTS ]" || fail "$HOSTS already exists on the node"
docker exec $W curl -s -m 5 $DEAD/v2/ >/dev/null 2>&1
rc=$?
[ "$rc" = 7 ] || fail "$DEAD did not refuse the connection (curl exit $rc)"
echo "curl to $DEAD from the node exits $rc: connection refused, nothing listens there"
echo
PID1=$(docker exec $W systemctl show -p MainPID --value containerd)
run <<'CMD'
docker exec $W systemctl show -p MainPID -p ActiveEnterTimestamp containerd
CMD
run <<'CMD'
docker exec -i $W sh -c "mkdir -p $HOSTS && cat > $HOSTS/hosts.toml" <<TOML
server = "$DEAD"

[host."$DEAD"]
  capabilities = ["pull", "resolve"]
TOML
docker exec $W cat $HOSTS/hosts.toml
CMD
pod mirror-pull "$PAUSE" '["/pause"]' >mirror-pull.yaml
each <<'CMD'
kubectl apply -f mirror-pull.yaml
CMD
waitr mirror-pull ImagePullBackOff 240
each <<'CMD'
kubectl -n $NS get pod mirror-pull
ev mirror-pull | cut -c1-200
kubectl -n $NS get events --field-selector involvedObject.name=mirror-pull -o json | jq -r '[.items[].message | select(startswith("Failed to pull image"))][0]' | sed 's/: failed /:\n  failed /g'
CMD

echo '## step 23c: the same pull on the node: crictl fails too, and the containerd journal shows each host tried'
each <<'CMD'
docker exec $W crictl pull $PAUSE 2>&1 | tail -n 1 | sed 's/: failed /:\n  failed /g'
docker exec $W journalctl -u containerd --no-pager -o cat | grep 'trying next host' | tail -n 1 | cut -c1-330
CMD

echo '## step 23d: ctr reads hosts.toml only with --hosts-dir: with it the pull fails, without it the pull works'
each <<'CMD'
docker exec $W ctr -n p19-03-scratch images pull --hosts-dir /etc/containerd/certs.d $PAUSE 2>&1 | tail -n 1 | cut -c1-400
docker exec $W ctr -n p19-03-scratch images pull $PAUSE >/dev/null 2>&1 && echo "ctr without --hosts-dir: pulled"
docker exec $W ctr -n p19-03-scratch images rm --sync $PAUSE
docker exec $W crictl pull $PAUSE >/dev/null 2>&1 && echo "crictl pull: works" || echo "crictl pull: still fails"
CMD

echo '## step 23e: fix the server line only; containerd is not restarted and the next pull works'
sleep 2 # so that --since below starts after the last failing pull
FIXED=$(docker exec $W date +%s)
export FIXED
run <<'CMD'
docker exec $W sed -i 's|^server = .*|server = "https://registry.k8s.io"|' $HOSTS/hosts.toml
docker exec $W cat $HOSTS/hosts.toml
docker exec $W crictl pull $PAUSE
docker exec $W systemctl show -p MainPID -p ActiveEnterTimestamp containerd
CMD
PID2=$(docker exec $W systemctl show -p MainPID --value containerd)
[ -n "$PID1" ] && [ "$PID1" = "$PID2" ] && echo "containerd PID: unchanged ($PID1)" || echo "containerd PID: changed ($PID1 to $PID2)"
echo

run <<'CMD'
docker exec $W journalctl -u containerd --since "@$FIXED" --no-pager -o cat | grep -E 'trying next host|PullImage' | cut -c1-260
CMD

echo "## step 23f: the Pod recovers by itself at the kubelet's next retry; the mirror is still dead"
t0=$SECONDS
waitp mirror-pull 330
echo "the Pod was Ready $((SECONDS - t0))s after the wait began"
echo
each <<'CMD'
kubectl -n $NS get pod mirror-pull
ev mirror-pull | tail -n 3 | cut -c1-200
CMD

echo '## step 23g: the footprint, and the cleanup'
each <<'CMD'
docker exec $W rm -r $HOSTS
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $CLUSTER-control-plane $W
cat /proc/pressure/memory
kubectl delete namespace $NS --wait=true
CMD
kind delete cluster --name "$CLUSTER" 2>&1 && have_cluster=0
