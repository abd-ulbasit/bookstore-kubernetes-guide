#!/usr/bin/env bash
# Chapter 19.03, exhaustion inside the Pod boundary. Tier A (kind).
#
# What it shows. Three limits that a workload hits inside its own Pod, each
# induced on purpose and read from the Pod and from the node:
# (1) the kubelet's Pod PID limit (podPidsLimit): a fork loop is refused with
# EAGAIN, the pids controller's counters on the node say so, and a shell that
# kubectl exec starts in that Pod cannot fork a pipeline while a neighbour Pod
# is untouched; (2) a low nofile
# limit: EMFILE ("Too many open files"), the same error text from a glibc and
# a musl image, and where the limit a container starts with comes from;
# (3) ephemeral ports: net.ipv4.ip_local_port_range narrowed for one Pod with
# a safe sysctl, then connect() fails with EADDRNOTAVAIL, while the node's own
# range and a neighbour Pod's range stay as they were, and a sysctl that is not
# safe is refused at admission. Conntrack exhaustion is not induced: the limit
# and the hash table are kernel-global, shared by every kind node and the host,
# so a flood would use memory the host needs; the script only reads the counters.
# The same step reads the node's socket summary and its TIME_WAIT count.
#
# What it creates. Its own kind cluster, p19-03-exhaustion (one control plane,
# one worker), in its own kubeconfig file, so no cluster of yours is touched.
# It checks that the kubectl context starts with kind-. In that cluster it
# creates one namespace, p19-03-limits, labelled restricted, where every Pod
# carries the section 1 baseline and a default-deny NetworkPolicy applies. The
# script deletes the cluster at the end. A kind node is a container on the
# machine that runs kind, so node work is a docker exec into it. Nothing here
# reaches a cloud account; the images come from Docker Hub.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable.
# Never set it on a cluster whose data you need. The Pod Security default is
# the one of examples/security-lab/kind/. The worker's kubelet gets a drop-in
# file with podPidsLimit: 64; the control plane keeps the default.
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
CLUSTER=p19-03-exhaustion
NS=p19-03-limits
CP=$CLUSTER-control-plane W=$CLUSTER-worker
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
PY=docker.io/library/python@sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d      # 3.13.18-alpine (musl)
PYS=docker.io/library/python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7     # 3.13.18-slim-trixie (glibc)
DROPIN=/etc/kubernetes/kubelet.conf.d

# The two remote-engine guards come before the first docker call: node work is
# a docker exec, so the engine must be on the host that runs the script.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0 SAMPLER=""
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file. A mismatch removes
# the file and stops the script before the tool is used.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# --- helpers -------------------------------------------------------------------
# pod NAME IMAGE RESTART SCRIPTFILE [SECURITYCONTEXT_EXTRA]: print a complete Pod
# that carries the baseline and runs python -c with the contents of SCRIPTFILE.
# The extra is YAML already indented 4 spaces, for the Pod's securityContext.
pod() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
spec:
  restartPolicy: $3
  serviceAccountName: p19-03-app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
${5:-}
  containers:
    - name: app
      image: $2
      command: ["python", "-c"]
      args:
        - |
$(sed 's/^/          /' "$4")
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 128Mi}}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {sizeLimit: 64Mi}}
YAML
}
SLEEP='import time; time.sleep(3600)'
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
waitp() { kubectl -n $NS wait --for=condition=Ready "pod/$1" --timeout="${2:-120}s" >/dev/null 2>&1 || echo "timeout: $1 is not Ready after ${2:-120}s"; }
waitdone() { kubectl -n $NS wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$1" --timeout="${2:-120}s" >/dev/null 2>&1 || echo "timeout: $1 did not finish after ${2:-120}s"; }
# podcg POD: the Pod's cgroup directory on the worker.
podcg() { local u; u=$(kubectl -n $NS get pod "$1" -o jsonpath='{.metadata.uid}' | tr - _); docker exec $W find /sys/fs/cgroup -type d -name "*-pod$u.slice" | head -1; }
# pidsof POD: the pids controller files of the Pod's cgroup on the worker.
pidsof() {
  local d f; d=$(podcg "$1")
  for f in pids.max pids.current pids.peak pids.events; do printf '%s: ' $f; docker exec $W cat "$d/$f" | tr '\n' ' '; echo; done
}
# limits NODE: how many Pod cgroups on the node carry each pids.max.
limits() { docker exec "$1" sh -c "find /sys/fs/cgroup -path '*-pod*.slice/pids.max' -exec cat {} + | sort | uniq -c"; }

# Sample the two node containers' memory every few seconds, for the peak at the end.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$CP" "$W" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); s+=v} END{if (NR) print s}'; sleep 4; done ) >"$work/samples.txt" &
SAMPLER=$!

echo '## step 20b: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
each <<'CMD'
kind version
kubectl version --client | head -1
CMD

echo '## step 20c: a kind cluster of its own and a restricted namespace'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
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
              # Lab cluster only: the cluster is disposable, so the fsync is skipped.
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
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
kubectl apply -f ns.yaml
kubectl get ns $NS -o jsonpath='{.metadata.labels}{"\n"}'
CMD
# Pull the two images onto the worker now, so a Pod's start does not wait for them.
docker exec $W crictl pull $PY >/dev/null 2>&1; docker exec $W crictl pull $PYS >/dev/null 2>&1

echo '## step 20d: the kubelet limits the processes of a Pod: unlimited by default, 64 here'
each <<'CMD'
cfg -c '.kubeletconfig.podPidsLimit'
docker exec $W sh -c "mkdir -p $DROPIN; printf ' --config-dir=$DROPIN' >> /etc/default/kubelet"
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\npodPidsLimit: 64\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pids.conf"
restart_kubelet
cfg -c '.kubeletconfig.podPidsLimit'
CMD

echo '## step 20e: a fork loop (deliberate): the Pod runs out of process IDs, and a shell in it cannot start a pipeline'
cat >fork.py <<'PY'
import os, time
kids = []
try:
    while len(kids) < 1000:
        pid = os.fork()
        if pid == 0:
            os.execv("/bin/sleep", ["sleep", "300"])
        kids.append(pid)
except OSError as e:
    print(f"fork refused after {len(kids)} children: {e}", flush=True)
time.sleep(3600)
PY
echo "$SLEEP" >sleep.py
pod forker $PY Never fork.py >forker.yaml
pod neighbour $PY Never sleep.py >neighbour.yaml
each <<'CMD'
cat fork.py
kubectl apply -f forker.yaml -f neighbour.yaml
CMD
waitp forker; waitp neighbour
each <<'CMD'
kubectl -n $NS logs forker
kubectl -n $NS get pod forker -o jsonpath='{.status.phase} restarts={.status.containerStatuses[0].restartCount}{"\n"}'
CMD
each <<'CMD'
pidsof forker
kubectl -n $NS exec forker -- ps | wc -l
kubectl -n $NS exec forker -- sh -c 'ls | wc -l'; echo "exit status $?"
pidsof forker | grep events
kubectl -n $NS exec neighbour -- sh -c 'ls | wc -l'; echo "exit status $?"
pidsof neighbour | grep -E 'max |current'
CMD
echo 'Pod cgroups on each node, by pids.max (a count and a value):'
each <<'CMD'
limits $CP
limits $W
CMD

echo '## step 20f: a low nofile limit (deliberate): EMFILE from a glibc image and from a musl image'
cat >nofile.py <<'PY'
import errno, resource
def limits():
    return [l.strip() for l in open("/proc/self/limits") if l.startswith("Max open files")][0]
print("inherited:", limits())
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (32, hard))
print("after setrlimit:", limits())
files = []
try:
    while True:
        files.append(open("/dev/null"))
except OSError as e:
    print(f"opened {len(files)} files, then errno {e.errno} ({errno.errorcode[e.errno]}): {e.strerror}")
PY
pod nofile-glibc $PYS Never nofile.py >nofile-glibc.yaml
pod nofile-musl $PY Never nofile.py >nofile-musl.yaml
each <<'CMD'
cat nofile.py
kubectl apply -f nofile-glibc.yaml -f nofile-musl.yaml
CMD
waitdone nofile-glibc; waitdone nofile-musl
each <<'CMD'
kubectl -n $NS logs nofile-glibc
kubectl -n $NS logs nofile-musl
CMD
echo 'Where the limit a container starts with comes from, and the system-wide counters (not induced):'
each <<'CMD'
docker exec $W systemctl show containerd -p LimitNOFILE -p LimitNOFILESoft
docker exec $W sh -c 'grep "open files" /proc/$(pgrep -x containerd)/limits'
docker exec $W cat /proc/sys/fs/file-nr
kubectl explain pod.spec.securityContext --recursive | grep -ic 'rlimit\|nofile\|ulimit'
kubectl explain pod.spec.containers.securityContext --recursive | grep -ic 'rlimit\|nofile\|ulimit'
CMD

echo '## step 20g: a namespaced sysctl for one Pod: the unsafe one is refused (deliberate), the safe one narrows the ephemeral ports'
cat >ports.py <<'PY'
import socket, threading
srv = socket.socket()
srv.bind(("127.0.0.1", 9000))
srv.listen(128)
held = []
threading.Thread(target=lambda: [held.append(srv.accept()) for _ in iter(int, 1)], daemon=True).start()
print("ephemeral range:", open("/proc/sys/net/ipv4/ip_local_port_range").read().split())
clients = []
try:
    while True:
        clients.append(socket.create_connection(("127.0.0.1", 9000)))
except OSError as e:
    print(f"connected {len(clients)} times to one address, then errno {e.errno}: {e.strerror}")
PY
pod swappy $PY Never sleep.py '    sysctls: [{name: vm.swappiness, value: "10"}]' >swappy.yaml
pod ports $PY Never ports.py '    sysctls: [{name: net.ipv4.ip_local_port_range, value: "32768 32783"}]' >ports.yaml
each <<'CMD'
kubectl apply -f swappy.yaml
grep -A1 sysctls ports.yaml
kubectl apply -f ports.yaml
CMD
waitdone ports
each <<'CMD'
cat ports.py
kubectl -n $NS logs ports
kubectl -n $NS exec neighbour -- cat /proc/sys/net/ipv4/ip_local_port_range
docker exec $W cat /proc/sys/net/ipv4/ip_local_port_range
CMD
echo 'Conntrack is not induced: its limit and hash table are shared with the host. The counters, read only:'
each <<'CMD'
docker exec $W sh -c 'cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max'
CMD
echo 'The worker node'"'"'s own sockets (not induced): the summary and the TIME_WAIT count, read in the node'"'"'s network namespace:'
each <<'CMD'
docker exec $W sh -c 'ss -s | sed -n "1,2p"'
docker exec $W sh -c 'ss -Htan state time-wait | wc -l'
CMD

echo '## step 25b: the footprint of this lab, and the cleanup'
echo "peak memory of the two node containers, sampled every few seconds: $(sort -n "$work/samples.txt" | tail -1)MiB"
echo
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W
CMD
[ -r /proc/pressure/memory ] && each <<'CMD'
cat /proc/pressure/memory
CMD
each <<'CMD'
kubectl delete ns $NS --wait=true
kind delete cluster --name $CLUSTER 2>&1 | head -1
kind get clusters 2>&1
CMD
have_cluster=0
