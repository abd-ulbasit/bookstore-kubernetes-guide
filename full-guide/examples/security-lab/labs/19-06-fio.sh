#!/usr/bin/env bash
# Chapter 19.06, disk check: the fio fdatasync test that etcd's hardware guide
# points to, run in a Pod on a disk-backed emptyDir and on a memory-backed one
# (tmpfs), with the 99th percentile read against the 10 ms that etcd's FAQ
# gives for wal_fsync_duration_seconds. Tier A (kind).
#
# Run it from the repository root. Its output is appended to the chapter's
# transcript as steps 6b to 6f. It makes one one-node kind cluster of its own,
# p19-06-fio, and runs only against it: it refuses to start if that cluster
# or the local image p19-06-fio:3.43-r0 exists. Its own KUBECONFIG file holds
# only this cluster, and context_check confirms the context is
# kind-p19-06-fio. Nothing reaches a cloud. Lab clusters are disposable, so
# the kubeadm patch sets etcd's unsafe-no-fsync: never copy that flag to a
# cluster you care about. The cluster keeps the PodSecurity admission config of
# examples/security-lab/kind/pod-security-admission.yaml. Because the flag
# turns etcd's own fsync off, the lab measures the disk with fio and does not
# read etcd's histogram (step 6c shows why).
#
# What it shows, in order: a fio image built from an Alpine base pinned by
# digest with a pinned fio package (6b); which filesystem holds the node's etcd
# directory and the kubelet's emptyDir volumes, and what etcd's own fsync
# histogram holds in this cluster (6c); the etcd test on the disk-backed
# emptyDir, three runs (6d); the same test on a memory-backed emptyDir (6e); and
# a deliberate failure, the same test without fdatasync (6f). It records the
# disk of whatever machine runs it, so the numbers differ between machines.
# Each fio run starts on an empty /data, and the script stops with an error if
# a fio run exits non-zero (a full volume, for one): a run that ends early is
# not a result.
#
# It creates: the kind cluster p19-06-fio, a namespace p19-06-fio labelled
# restricted, a ServiceAccount, a default-deny NetworkPolicy, two Pods, the
# local image p19-06-fio:3.43-r0 and temporary directories. It deletes all of
# them on exit, except the pulled alpine base image, which stays in the local
# image cache. Needs docker (a local engine), kind, kubectl and jq. The
# image is built from alpine, pinned by digest, with the fio package pinned by
# version; apk checks the package signatures.
set +e

CLUSTER=p19-06-fio
NODE=$CLUSTER-control-plane
NS=p19-06-fio
# The Kubernetes 1.37.0 node image kind v0.33.0 publishes, pinned by digest.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# alpine:3.25.1 (index digest). Its community repository has fio 3.43-r0.
ALPINE=alpine@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
FIO_PKG=3.43-r0
FIO_VERSION=fio-3.43
IMAGE=p19-06-fio:$FIO_PKG
# etcd's FAQ: the 99th percentile of wal_fsync_duration_seconds should be
# under 10 ms. In microseconds, as fio reports it.
LIMIT_US=10000

# Read a command from stdin, print it as "$ command", run it, print its output.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "refusing to continue: $*" >&2; cleanup; exit 1; }

# The two remote-engine guards: the script builds an image, loads it into the
# node and reads the node's disk, so the engine must be local.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in docker kind kubectl jq; do
  command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }
done
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
# Refuse before anything is made and before the cleanup trap exists, so a
# refusal never deletes what it found.
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: the kind cluster $CLUSTER already exists" >&2; exit 2
fi
if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "refusing to run: the local image $IMAGE already exists" >&2; exit 2
fi
work=$(mktemp -d) && cd "$work" || exit 1
export KUBECONFIG=$work/kubeconfig
cleanup() {
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1
  docker rmi -f "$IMAGE" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

context_check() {
  local ctx; ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-"$CLUSTER") echo "kubectl context: $ctx" ;;
    *) echo "refusing to run: kubectl context '$ctx' is not the kind-$CLUSTER cluster" >&2; cleanup; exit 2 ;; esac
}
# fio_run POD NAME [none]: the etcd test in the Pod, with an fdatasync after
# every write unless the third argument is "none". The volume is emptied first,
# so every run has the whole volume to itself (a 64Mi memory volume holds two
# 22 MiB files, not three). fio writes its report (the text and the JSON, in one
# file) to the Pod's /tmp, and the function reads it back into $work, where
# fio_json, summary and verdict read it. It returns fio's exit status.
fio_run() {
  local pod=$1 name=$2 sync=--fdatasync=1
  [ "${3:-}" = none ] && sync=
  kubectl -n "$NS" exec "$pod" -- sh -c "rm -f /data/*; fio --rw=write --ioengine=sync $sync --directory=/data --size=22m --bs=2300 --name=$name --output=/tmp/$name.out --output-format=normal,json >/dev/null 2>/tmp/$name.err; rc=\$?; cat /tmp/$name.out; cat /tmp/$name.err >&2; exit \$rc" >"$work/$pod-$name.out" 2>"$work/$pod-$name.err"
}
# fio_must POD NAME [none]: fio_run, and stop the script (after the cleanup)
# when fio failed.
fio_must() { fio_run "$@" || fail "fio failed in $1 ($2): $(tail -n 3 "$work/$1-$2.err" | tr '\n' ' ')"; }
fio_json() { sed -n '/^{/,/^}/p' "$1"; }
# summary FILE: one line with the fdatasync percentiles, in microseconds, or
# "fio error N" when the job reports an error.
summary() {
  local out
  out=$(fio_json "$1" | jq -r '.jobs[0] as $j
    | if ($j.error // 0) != 0 then "fio error \($j.error)"
      elif ($j.sync.lat_ns.percentile // null) == null then "no fdatasync samples; write IOPS \($j.write.iops | round)"
      else $j.sync.lat_ns.percentile as $p
        | "\($j.sync.total_ios) fdatasync calls, p50 \($p["50.000000"] / 1000 | ceil) us, p99 \($p["99.000000"] / 1000 | ceil) us, p99.9 \($p["99.900000"] / 1000 | ceil) us, max \($j.sync.lat_ns.max / 1000 | round) us" end' 2>/dev/null)
  echo "${out:-no fio report}"
}
p99_us() { fio_json "$1" | jq -r '.jobs[0].sync.lat_ns.percentile["99.000000"] // 0 | . / 1000 | ceil' 2>/dev/null || echo 0; }
# verdict FILE: the p99 against etcd's 10 ms, as a sentence.
verdict() {
  local us; us=$(p99_us "$1")
  if [ "${us:-0}" -eq 0 ]; then echo "no p99: the test did not sync"
  elif [ "$us" -lt "$LIMIT_US" ]; then echo "p99 is $us us: under etcd's 10 ms"
  else echo "p99 is $us us: over etcd's 10 ms"; fi
}

echo '## step 6b: a one-node cluster and a pinned fio image'
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        timeouts:
          controlPlaneComponentHealthCheck: 15m0s
          kubeletHealthCheck: 15m0s
          kubernetesAPICall: 5m0s
          tlsBootstrap: 15m0s
          discovery: 15m0s
      - |
        kind: ClusterConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        etcd:
          local:
            extraArgs:
              # Lab clusters are disposable: etcd skips fsync here. Never copy.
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
YAML
run <<'CMD'
kind create cluster --name "$CLUSTER" --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context|ERROR|rror'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
CMD
context_check; echo
cat >Dockerfile <<DOCKERFILE
# alpine:3.25.1, pinned by digest; the fio package is pinned by version.
FROM $ALPINE
RUN apk add --no-cache fio=$FIO_PKG
USER 65534:65534
DOCKERFILE
run <<'CMD'
cat Dockerfile
docker build --quiet --tag "$IMAGE" . >/dev/null && docker run --rm "$IMAGE" fio --version
CMD
# Fail closed: the image must hold exactly the pinned fio before it is loaded.
[ "$(docker run --rm "$IMAGE" fio --version 2>/dev/null)" = "$FIO_VERSION" ] || fail "the image does not hold $FIO_VERSION"
run <<'CMD'
kind load docker-image "$IMAGE" --name "$CLUSTER" >/dev/null 2>&1
docker exec "$NODE" crictl images 2>/dev/null | awk 'NR==1 || /p19-06-fio/ {print $1, $2}'
CMD
# Fail closed: the Pods start only if the node holds the image.
docker exec "$NODE" crictl images 2>/dev/null | grep -q 'p19-06-fio' || fail "the node does not hold $IMAGE"
run <<'CMD'
kubectl create namespace "$NS"
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n "$NS" create serviceaccount fio
kubectl -n "$NS" apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
YAML
CMD

echo '## step 6c: where etcd and the volumes sit, and what etcd measures here'
run <<'CMD'
docker exec "$NODE" df -T /var/lib/etcd /var/lib/kubelet | awk '{print $1, $2, $7}'
CMD
run <<'CMD'
docker exec "$NODE" grep -n 'unsafe-no-fsync' /etc/kubernetes/manifests/etcd.yaml
docker exec "$NODE" curl -s http://127.0.0.1:2381/metrics | grep -E '^etcd_disk_(wal_fsync|backend_commit)_duration_seconds_count'
CMD

echo '## step 6d: the etcd test on a disk-backed emptyDir'
cat >fio-disk.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: fio-disk
  namespace: p19-06-fio
spec:
  serviceAccountName: fio
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: fio
      image: p19-06-fio:3.43-r0   # built in step 6b from alpine, pinned by digest
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: data, mountPath: /data}
  volumes:
    - name: tmp
      emptyDir: {}
    - name: data
      emptyDir: {}   # the volume under test
YAML
run <<'CMD'
cat fio-disk.yaml
kubectl apply -f fio-disk.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/fio-disk --timeout=180s
CMD
run <<'CMD'
kubectl -n "$NS" exec fio-disk -- grep ' /data ' /proc/self/mounts | awk '{print $1, $2, $3}'
CMD
echo '# In the Pod, three times (the report goes to /tmp and is read back; the excerpt is its sync lines):'
echo '$ fio --rw=write --ioengine=sync --fdatasync=1 --directory=/data --size=22m --bs=2300 --name=run1'
fio_must fio-disk run1; sed -n '/fsync\/fdatasync/,/99.99th/p' "$work/fio-disk-run1.out"; echo
fio_must fio-disk run2; fio_must fio-disk run3
run <<'CMD'
for n in run1 run2 run3; do printf '%s: ' "$n"; summary "$work/fio-disk-$n.out"; done
CMD
run <<'CMD'
for n in run1 run2 run3; do printf '%s: ' "$n"; verdict "$work/fio-disk-$n.out"; done
CMD

echo '## step 6e: the same test on a memory-backed emptyDir'
run <<'CMD'
sed -e 's/name: fio-disk/name: fio-mem/' -e 's/emptyDir: {}   # the volume under test/emptyDir: {medium: Memory, sizeLimit: 64Mi}/' fio-disk.yaml >fio-mem.yaml
diff fio-disk.yaml fio-mem.yaml
kubectl apply -f fio-mem.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/fio-mem --timeout=180s
CMD
run <<'CMD'
kubectl -n "$NS" exec fio-mem -- grep ' /data ' /proc/self/mounts | awk '{print $1, $2, $3}'
CMD
for n in run1 run2 run3; do fio_must fio-mem $n; done
run <<'CMD'
for n in run1 run2 run3; do printf '%s: ' "$n"; summary "$work/fio-mem-$n.out"; done
CMD
run <<'CMD'
for n in run1 run2 run3; do printf '%s: ' "$n"; verdict "$work/fio-mem-$n.out"; done
CMD
disk_best=$(for n in run1 run2 run3; do p99_us "$work/fio-disk-$n.out"; done | sort -n | head -1)
mem_worst=$(for n in run1 run2 run3; do p99_us "$work/fio-mem-$n.out"; done | sort -n | tail -1)
echo "check: the slowest tmpfs p99 ($mem_worst us) is below the fastest disk p99 ($disk_best us): $([ "$mem_worst" -lt "$disk_best" ] && echo yes || echo no)"
echo

echo '## step 6f: deliberate failure: the same test without fdatasync'
echo '# Deliberate. Buffered writes with no sync: the test looks fast and says nothing about etcd.'
echo '$ fio --rw=write --ioengine=sync --directory=/data --size=22m --bs=2300 --name=nosync'
fio_must fio-disk nosync none
printf 'nosync: '; summary "$work/fio-disk-nosync.out"
printf 'nosync: '; verdict "$work/fio-disk-nosync.out"
echo

echo '## done'
