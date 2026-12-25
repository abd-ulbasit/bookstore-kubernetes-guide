#!/usr/bin/env bash
# Chapter 03.06: CSI in practice, snapshots, clones, expansion and storage
# failures. Tier A (kind).
#
# What it shows. The CSI machinery kind lacks, installed and then driven: the
# snapshot CRDs and controller (external-snapshotter v8.7.1) and the
# csi-driver-host-path driver (v1.19.0) with its sidecars. Then a claim
# provisioned and attached, a VolumeSnapshot and a restore from it, a clone, an
# online expansion, and the failures read from events and sidecar logs: a
# restore claim too small, a resize past the driver's limit and its recovery, a
# claim with no class, a class no node satisfies, a claim held by the
# kubernetes.io/pvc-protection finalizer. Last, static local volumes with a
# no-provisioner class: a volume filling up (read from the kubelet metrics the
# KubePersistentVolumeFillingUp alert uses), and the worker node stopped and
# then removed, so the Pod cannot move because its data is on that node.
#
# What it creates. Its own kind cluster, p03-06-csi (one control plane, one
# worker), in its own kubeconfig file; it refuses to run if a cluster of that
# name exists and checks that the kubectl context starts with kind-. In it:
# p03-06-snapshot (restricted) for the snapshot controller, p03-06-app
# (restricted) for claims and Pods, and p03-06-csi for the driver. p03-06-csi
# is first labelled restricted, to show the refusal, then privileged for
# enforce (audit and warn stay restricted): the driver's node container needs
# hostPath mounts with bidirectional propagation and a privileged container.
# The sidecars drop every capability. The exception is registered in
# security/namespace-exceptions.yaml. The cluster is deleted at the end. A kind
# node is a container on the machine that runs kind, so node commands are
# docker exec, docker stop and docker rm. Nothing here reaches a cloud.
#
# LAB_KEEP=1 leaves the result in the cluster, for `make lab-check CH=03.06`.
# The script then also takes a cluster of this name that is already there and
# has not run the lab, such as the one `make lab-start CH=03.06` makes, and it
# deletes no cluster.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow. Never set it on a cluster whose data you need.
# The Pod Security default is the one of examples/security-lab/kind/.
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the SHA-256 published beside it. The upstream manifests (snapshot CRDs, the
# sidecars' RBAC) come from a pinned tag and are checked against a SHA-256 pinned
# here, since the projects publish none. Third-party images are pinned by digest.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read commands from stdin, one per line: print each exactly as it runs, then run it.
run() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
# watch_pvc NAME WANT SECONDS: print each change of the claim's size, conditions and resize
# status, until its capacity is WANT or SECONDS have passed.
watch_pvc() {
  local last="" cur t0=$SECONDS
  while [ $((SECONDS-t0)) -lt "$3" ]; do
    cur=$(kubectl get pvc "$1" -o jsonpath='request={.spec.resources.requests.storage} capacity={.status.capacity.storage} conditions={range .status.conditions[*]}{.type}/{end} resize={.status.allocatedResourceStatuses.storage}' 2>/dev/null)
    [ "$cur" != "$last" ] && { echo "t+$((SECONDS-t0))s $cur"; last=$cur; }
    case "$cur" in *"capacity=$2 "*) break ;; esac
    sleep 1
  done
}
# footprint: the node containers' memory and the host's memory pressure.
footprint() {
  run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p03-06-csi-control-plane p03-06-csi-worker
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
}

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p03-06-csi
NS=p03-06-app
CP=$CLUSTER-control-plane
WK=$CLUSTER-worker
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
SIG=registry.k8s.io/sig-storage
SNAPCTL=$SIG/snapshot-controller:v8.7.1@sha256:d3c3893704c86f0fe428a6429c705b7103a653bea151db0fc5ab0fdb25bb2290
HOSTPATH=$SIG/hostpathplugin:v1.19.0@sha256:3af7d1b51d7af6e1858fcb0f08d87c89b4cc64cc709adfa9d75320da8f2f175c
SNAPPER=$SIG/csi-snapshotter:v8.7.1@sha256:b534b99edb61a5f95e297da8e2a133d36e27ad098e2f643393986e86f093d425
PROVISIONER=$SIG/csi-provisioner:v6.4.1@sha256:9e76a2c599ffd7a66f08feeb62ddec61e3545eaa442f8f8f6a495569c0b06829
RESIZER=$SIG/csi-resizer:v2.3.1@sha256:d5b040c2f6ffb25127169feeb845aaf1fa3279e510d71fbebe386b5becc625cc
ATTACHER=$SIG/csi-attacher:v4.13.1@sha256:b398d0f5a30202b5261412023b24057bc5a493d8b2b5dad25ebf5c89966e1559
REGISTRAR=$SIG/csi-node-driver-registrar:v2.18.0@sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0
RAW=https://raw.githubusercontent.com/kubernetes-csi

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies up
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0 made_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    docker start "$WK" >/dev/null 2>&1
    [ -n "${LAB_KEEP:-}" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  fi
  # A cluster that was made here and is kept has a mount of a file in $work.
  if [ -n "${LAB_KEEP:-}" ] && [ "$made_cluster" = 1 ]; then echo "kept: $work"; return; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac

# The pinned SHA-256 of each tool, copied from the file each project publishes
# beside its release. The script also compares the download with that file.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
get() {
  curl -fsSL --retry 5 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL --retry 5 "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}
# pinned NAME URL SHA256 DEST: download and compare with the pin only.
pinned() {
  curl -fsSL --retry 5 -o "$4" "$2" || { echo "$1: download failed"; return 1; }
  [ "$(sha256_of "$4")" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
ES=$RAW/external-snapshotter/v8.7.1
pinned "external-snapshotter v8.7.1 VolumeSnapshotClass CRD" "$ES/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml" 75e6565aac2c0f2949ed13ea884bbaa388cb7be576b558b709cf1168e011828d up/crd-class.yaml || exit 2
pinned "external-snapshotter v8.7.1 VolumeSnapshotContent CRD" "$ES/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml" 895a3c1e73b60f06a0deb566dd123d01bdf1b2efc5d5ff5231ff8bbcf42dafc7 up/crd-content.yaml || exit 2
pinned "external-snapshotter v8.7.1 VolumeSnapshot CRD" "$ES/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml" b032116e987fb1d7d93cec7d942833adeb9d95c9bdc7e00c10b280c2fe4a6c33 up/crd-snapshot.yaml || exit 2
pinned "snapshot-controller v8.7.1 RBAC" "$ES/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml" 99c4ac480b6c9563be0d85599e29cc7b68b25a82d250b0e789726727551e8d38 up/rbac-snapshot-controller.yaml || exit 2
pinned "csi-snapshotter v8.7.1 RBAC" "$ES/deploy/kubernetes/csi-snapshotter/rbac-csi-snapshotter.yaml" de67f66412f17fab9868494f657fed4319d4c13777b921045afc04100bdc9c98 up/rbac-snapshotter.yaml || exit 2
pinned "csi-provisioner v6.4.1 RBAC" "$RAW/external-provisioner/v6.4.1/deploy/kubernetes/rbac.yaml" 0ee8427b746a1d3b695705b74c2d7fb165121110b1a10c0b6e204918d93e814f up/rbac-provisioner.yaml || exit 2
pinned "csi-attacher v4.13.1 RBAC" "$RAW/external-attacher/v4.13.1/deploy/kubernetes/rbac.yaml" 3a38b5198b0496927c0ce26c63e71d43e2263e2dbbb93a83acdec71d7c90a766 up/rbac-attacher.yaml || exit 2
pinned "csi-resizer v2.3.1 RBAC" "$RAW/external-resizer/v2.3.1/deploy/kubernetes/rbac.yaml" 3615af0d007d51e02e53cd6f7415ff7b418c3a21d33bb6ce506639223619cd82 up/rbac-resizer.yaml || exit 2
echo
run <<'CMD'
kind version; kubectl version --client | head -1
CMD

echo '## step 2: a kind cluster of its own: one control plane, one worker, etcd without fsync'
reuse=0
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  if [ -z "${LAB_KEEP:-}" ]; then
    echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
    exit 2
  fi
  kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG" || exit 2
  if kubectl get namespace p03-06-snapshot >/dev/null 2>&1; then
    echo "refusing to run: the lab has run in $CLUSTER; start again: make lab-start CH=03.06" >&2
    exit 2
  fi
  reuse=1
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
if [ "$reuse" = 0 ]; then
made_cluster=1
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
fi
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
run <<'CMD'
kubectl get nodes
kubectl get storageclass
kubectl get csidrivers,csinodes
CMD

echo '## step 3: the snapshot API: three CRDs, which no distribution installs for you on kind'
run <<'CMD'
kubectl get crd | grep snapshot
kubectl apply -f up/crd-class.yaml -f up/crd-content.yaml -f up/crd-snapshot.yaml
kubectl get crd | grep snapshot | awk '{print $1}'
kubectl get crd volumesnapshots.snapshot.storage.k8s.io -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
CMD

# roles_only FILE NAMESPACE: the ClusterRole and Role documents of an upstream
# RBAC file, moved to NAMESPACE. The upstream files also make a ServiceAccount and
# bindings for each sidecar, which the driver below replaces with one account.
roles_only() {
  local doc="" line
  { cat "$1"; echo '---'; } | while IFS= read -r line; do
    if [ "$line" = '---' ]; then
      printf '%s' "$doc" | grep -Eq '^kind: (ClusterRole|Role)$' && printf '%s---\n' "$doc"
      doc=""
    else
      doc+="$line"$'\n'
    fi
  done | sed -e "s/^\( *namespace:\) \(default\|kube-system\).*/\1 $2/"
}
# ns NAME LEVEL: a namespace with Pod Security enforce at LEVEL, audit and warn at restricted.
# Each call below says what it labels in a registry comment, which the
# registry gate reads, because the level here is a parameter.
ns() {
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: $2
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
YAML
}

echo '## step 4: the snapshot controller, in its own restricted namespace'
# registry: p03-06-snapshot restricted
ns p03-06-snapshot restricted >snapshot-ns.yaml
cat >snapshot-controller.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: snapshot-controller
  namespace: p03-06-snapshot
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: snapshot-controller
  template:
    metadata:
      labels:
        app.kubernetes.io/name: snapshot-controller
    spec:
      serviceAccountName: snapshot-controller
      automountServiceAccountToken: true # it calls the API, with its own ServiceAccount
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: snapshot-controller
          image: $SNAPCTL # v8.7.1
          args: ["--v=5", "--leader-election=true", "--feature-gates=CSIVolumeGroupSnapshot=false"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
YAML
sed 's/namespace: kube-system/namespace: p03-06-snapshot/' up/rbac-snapshot-controller.yaml >up/rbac-snapshot-controller-ns.yaml
run <<'CMD'
kubectl apply -f snapshot-ns.yaml -f up/rbac-snapshot-controller-ns.yaml
kubectl apply -f snapshot-controller.yaml
kubectl -n p03-06-snapshot rollout status deploy/snapshot-controller --timeout=240s
kubectl -n p03-06-snapshot logs deploy/snapshot-controller | head -4 | cut -c1-150
CMD
check "the snapshot controller is available" kubectl -n p03-06-snapshot wait --for=condition=Available deploy/snapshot-controller --timeout=60s

echo '## step 5: the driver in a restricted namespace is refused (deliberate): its node container needs more'
# p03-06-csi starts restricted. Step 6 relabels it privileged with a literal
# kubectl label, which is what keeps its registry entry in use.
# registry: p03-06-csi restricted
ns p03-06-csi restricted >csi-ns.yaml
for f in provisioner attacher resizer snapshotter; do roles_only up/rbac-$f.yaml p03-06-csi; done >csi-roles.yaml
{
cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: csi-hostpathplugin-sa
  namespace: p03-06-csi
YAML
for pair in external-attacher-runner:external-attacher-cfg external-provisioner-runner:external-provisioner-cfg external-resizer-runner:external-resizer-cfg external-snapshotter-runner:external-snapshotter-leaderelection; do
  cr=${pair%%:*} role=${pair##*:}
  cat <<YAML
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: csi-hostpathplugin-$cr
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: $cr}
subjects: [{kind: ServiceAccount, name: csi-hostpathplugin-sa, namespace: p03-06-csi}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: csi-hostpathplugin-$role
  namespace: p03-06-csi
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: $role}
subjects: [{kind: ServiceAccount, name: csi-hostpathplugin-sa, namespace: p03-06-csi}]
YAML
done
} >csi-bindings.yaml
# One Pod serves as both the controller and the node plugin, as upstream's example
# deploy does. The sidecars run as root only to reach the driver's socket, which
# its privileged container creates; they hold no capability and no write access to
# their root filesystem. Left out against upstream: the livenessprobe sidecar and
# the health probes.
sidecar() { # NAME IMAGE ARGS...
  local name=$1 image=$2; shift 2
  cat <<YAML
        - name: $name
          image: $image
          args: [$(printf '"%s", ' "$@" | sed 's/, $//')]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
YAML
}
{
cat <<YAML
apiVersion: storage.k8s.io/v1
kind: CSIDriver
metadata:
  name: hostpath.csi.k8s.io
spec:
  volumeLifecycleModes: [Persistent]
  podInfoOnMount: true
  fsGroupPolicy: File
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: csi-hostpathplugin
  namespace: p03-06-csi
spec:
  serviceName: csi-hostpathplugin
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: csi-hostpathplugin
  template:
    metadata:
      labels:
        app.kubernetes.io/name: csi-hostpathplugin
    spec:
      serviceAccountName: csi-hostpathplugin-sa
      automountServiceAccountToken: true # the sidecars call the API, with this account
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: hostpath
          image: $HOSTPATH # v1.19.0
          args: ["--drivername=hostpath.csi.k8s.io", "--v=5", "--endpoint=\$(CSI_ENDPOINT)", "--nodeid=\$(KUBE_NODE_NAME)"]
          env:
            - {name: CSI_ENDPOINT, value: "unix:///csi/csi.sock"}
            - name: KUBE_NODE_NAME
              valueFrom: {fieldRef: {fieldPath: spec.nodeName}}
          securityContext:
            privileged: true # mounts volumes into the kubelet's Pod directories
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
            - {name: mountpoint-dir, mountPath: /var/lib/kubelet/pods, mountPropagation: Bidirectional}
            - {name: plugins-dir, mountPath: /var/lib/kubelet/plugins, mountPropagation: Bidirectional}
            - {name: csi-data-dir, mountPath: /csi-data-dir}
            - {name: dev-dir, mountPath: /dev}
YAML
sidecar node-driver-registrar "$REGISTRAR" --v=5 --csi-address=/csi/csi.sock --kubelet-registration-path=/var/lib/kubelet/plugins/csi-hostpath/csi.sock | sed 's|{name: socket-dir, mountPath: /csi}|{name: socket-dir, mountPath: /csi}\n            - {name: registration-dir, mountPath: /registration}|'
sidecar csi-attacher "$ATTACHER" --v=5 --csi-address=/csi/csi.sock
sidecar csi-provisioner "$PROVISIONER" -v=5 --csi-address=/csi/csi.sock --feature-gates=Topology=true
sidecar csi-resizer "$RESIZER" -v=5 -csi-address=/csi/csi.sock
sidecar csi-snapshotter "$SNAPPER" -v=5 --csi-address=/csi/csi.sock
cat <<YAML
      volumes:
        - name: socket-dir
          hostPath: {path: /var/lib/kubelet/plugins/csi-hostpath, type: DirectoryOrCreate}
        - name: mountpoint-dir
          hostPath: {path: /var/lib/kubelet/pods, type: DirectoryOrCreate}
        - name: registration-dir
          hostPath: {path: /var/lib/kubelet/plugins_registry, type: Directory}
        - name: plugins-dir
          hostPath: {path: /var/lib/kubelet/plugins, type: Directory}
        - name: csi-data-dir
          hostPath: {path: /var/lib/csi-hostpath-data, type: DirectoryOrCreate}
        - name: dev-dir
          hostPath: {path: /dev, type: Directory}
YAML
} >csi-driver.yaml
run <<'CMD'
kubectl apply -f csi-ns.yaml -f csi-roles.yaml -f csi-bindings.yaml -f csi-driver.yaml 2>&1 | cut -c1-200
CMD
wait_until 60 sh -c 'kubectl -n p03-06-csi describe sts csi-hostpathplugin | grep -q FailedCreate'
run <<'CMD'
kubectl -n p03-06-csi get pods
kubectl -n p03-06-csi get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | sed 's/), /),\n/g; s/^/  /'; echo
CMD

echo '## step 6: the namespace is relabelled privileged for enforce, audit and warn stay at restricted'
run <<'CMD'
kubectl label ns p03-06-csi pod-security.kubernetes.io/enforce=privileged --overwrite
kubectl -n p03-06-csi rollout status sts/csi-hostpathplugin --timeout=300s
kubectl -n p03-06-csi get pods
kubectl -n p03-06-csi get pod csi-hostpathplugin-0 -o jsonpath='{range .spec.containers[*]}{.name}{"\n"}{end}'
CMD
check "the driver Pod is Ready" kubectl -n p03-06-csi wait --for=condition=Ready pod/csi-hostpathplugin-0 --timeout=60s

echo '## step 7: the objects CSI adds: CSIDriver, CSINode and the sidecars registering'
run <<'CMD'
kubectl get csidriver hostpath.csi.k8s.io -o jsonpath='attachRequired={.spec.attachRequired} podInfoOnMount={.spec.podInfoOnMount} fsGroupPolicy={.spec.fsGroupPolicy} modes={.spec.volumeLifecycleModes}{"\n"}'
kubectl get csinode -o custom-columns=NODE:.metadata.name,DRIVERS:.spec.drivers[*].name,TOPOLOGY:.spec.drivers[*].topologyKeys
kubectl get nodes -L topology.hostpath.csi/node
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c node-driver-registrar | grep -iE 'registered|Registration' | head -3 | cut -c1-180
CMD

echo '## step 8: a StorageClass and a VolumeSnapshotClass, then a claim that waits for its first consumer'
# registry: p03-06-app restricted
ns p03-06-app restricted | kubectl apply -f - >/dev/null
kubectl config set-context --current --namespace p03-06-app >/dev/null
cat >classes.yaml <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-sc
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: csi-hostpath-snapclass
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
YAML
# pvc NAME CLASS SIZE [KIND/NAME]: a claim, filled from the VolumeSnapshot or the claim KIND/NAME when given.
pvc() {
  local src=""
  case "$4" in
    VolumeSnapshot/*) src=$'  dataSource:\n    apiGroup: snapshot.storage.k8s.io\n    kind: VolumeSnapshot\n    name: '${4#*/} ;;
    PersistentVolumeClaim/*) src=$'  dataSource:\n    kind: PersistentVolumeClaim\n    name: '${4#*/} ;;
  esac
  cat <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $1
  namespace: p03-06-app
spec:
  storageClassName: $2
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: $3
${src}
YAML
}
# pod NAME CLAIM COMMAND [EXTRA]: a Pod with the baseline that mounts CLAIM at /data, runs COMMAND,
# then sleeps. EXTRA is more Pod spec lines, already indented. LABELS is the app label, for a Deployment.
podspec() {
  cat <<YAML
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
${3}  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BUSYBOX # 1.36
      command: ["sh", "-c"]
      args:
        - |
          $2
          sleep 86400
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - {name: data, mountPath: /data}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $1
    - name: tmp
      emptyDir: {}
YAML
}
pod() { { printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: %s\n  namespace: p03-06-app\nspec:\n' "$1"; podspec "$2" "$3"; } >"pod-$1.yaml"; }
pvc data csi-hostpath-sc 1Gi >pvc-data.yaml
pod writer data 'echo before-snapshot > /data/marker'
run <<'CMD'
kubectl apply -f classes.yaml -f pvc-data.yaml
sleep 5; kubectl get pvc data
kubectl describe pvc data | grep -A3 '^Events'
CMD

echo '## step 9: a Pod uses the claim: provisioning, binding, and the attachment'
run <<'CMD'
cat pod-writer.yaml
kubectl apply -f pod-writer.yaml
kubectl wait --for=condition=Ready pod/writer --timeout=180s
kubectl get pvc data
kubectl get pv
kubectl get volumeattachment
kubectl exec writer -- cat /data/marker
kubectl get pvc data -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-provisioner | grep -E 'GRPC call: /csi.v1.Controller/CreateVolume' | head -1 | cut -c1-170
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-attacher | grep -E 'using (trivial|real CSI) handler' | head -1 | cut -c1-170
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c hostpath | grep -E 'GRPC call: /csi.v1.Node/(NodePublishVolume|NodeStageVolume)' | head -2 | cut -c1-170
CMD
check "the claim is Bound" sh -c '[ "$(kubectl get pvc data -o jsonpath={.status.phase})" = Bound ]'

echo '## step 10: a snapshot of the claim, then the data changes'
cat >snap1.yaml <<'YAML'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: snap1
  namespace: p03-06-app
spec:
  volumeSnapshotClassName: csi-hostpath-snapclass
  source:
    persistentVolumeClaimName: data
YAML
run <<'CMD'
cat snap1.yaml
kubectl apply -f snap1.yaml
kubectl wait volumesnapshot/snap1 --for=jsonpath='{.status.readyToUse}'=true --timeout=120s
kubectl get volumesnapshot snap1
kubectl get volumesnapshotcontent -o custom-columns=NAME:.metadata.name,DRIVER:.spec.driver,POLICY:.spec.deletionPolicy,READY:.status.readyToUse,SIZE:.status.restoreSize
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-snapshotter | grep -E 'CreateSnapshot' | head -1 | cut -c1-170
kubectl -n p03-06-snapshot logs deploy/snapshot-controller | grep -E 'createSnapshotContent: Creating' | head -1 | cut -c1-170
kubectl exec writer -- sh -c 'echo changed > /data/marker; echo new-file > /data/after-snapshot; ls /data; cat /data/marker'
CMD
check "the snapshot is ready" sh -c '[ "$(kubectl get volumesnapshot snap1 -o jsonpath={.status.readyToUse})" = true ]'

echo '## step 11: restore into a new claim; the data is the data at snapshot time'
pvc restored csi-hostpath-sc 1Gi VolumeSnapshot/snap1 >pvc-restored.yaml
pod restored restored 'echo restored-pod-read:; cat /data/marker; ls /data'
run <<'CMD'
cat pvc-restored.yaml
kubectl apply -f pvc-restored.yaml -f pod-restored.yaml
kubectl wait --for=condition=Ready pod/restored --timeout=180s
kubectl logs restored
kubectl get pvc data restored
CMD
check "the restore holds the snapshot-time marker" sh -c '[ "$(kubectl exec restored -- cat /data/marker)" = before-snapshot ]'

echo '## step 12: a restore claim smaller than the snapshot (deliberate), read from the events'
pvc restored-small csi-hostpath-sc 512Mi VolumeSnapshot/snap1 >pvc-small.yaml
pod restored-small restored-small true
run <<'CMD'
kubectl apply -f pvc-small.yaml -f pod-restored-small.yaml
sleep 15
kubectl get pvc restored-small
kubectl get events --field-selector involvedObject.name=restored-small --sort-by=.lastTimestamp | tail -2 | cut -c1-260
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-provisioner | grep -E 'less than' | tail -1 | cut -c1-120
kubectl delete -f pod-restored-small.yaml -f pvc-small.yaml --wait=false
CMD

echo '## step 13: a clone of the live claim; the data is the data now'
pvc cloned csi-hostpath-sc 1Gi PersistentVolumeClaim/data >pvc-cloned.yaml
pod cloned cloned 'echo cloned-pod-read:; cat /data/marker; ls /data'
run <<'CMD'
cat pvc-cloned.yaml
kubectl apply -f pvc-cloned.yaml -f pod-cloned.yaml
kubectl wait --for=condition=Ready pod/cloned --timeout=180s
kubectl logs cloned
CMD
check "the clone holds the data as it is now" sh -c '[ "$(kubectl exec cloned -- cat /data/marker)" = changed ]'

echo '## step 14: expand the claim while the Pod runs'
run <<'CMD'
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}'
watch_pvc data 2Gi 120
kubectl get pvc data
kubectl get events --field-selector involvedObject.name=data --sort-by=.lastTimestamp | grep -E 'Resiz' | cut -c1-200
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-resizer | grep -E 'Resize' | head -2 | cut -c1-200
CMD
check "the claim reports 2Gi" sh -c '[ "$(kubectl get pvc data -o jsonpath={.status.capacity.storage})" = 2Gi ]'

echo '## step 15: a resize the driver cannot do (deliberate), then the recovery by asking for less'
run <<'CMD'
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"2Ti"}}}}'
watch_pvc data 2Ti 20
kubectl get events --field-selector involvedObject.name=data --sort-by=.lastTimestamp | grep -E 'VolumeResizeFailed' | tail -1 | cut -c1-300
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"3Gi"}}}}'
watch_pvc data 3Gi 120
kubectl get pvc data
CMD
check "the claim recovered to 3Gi" sh -c '[ "$(kubectl get pvc data -o jsonpath={.status.capacity.storage})" = 3Gi ]'
echo '## the footprint with the driver, three claims, a snapshot and a resize in play'
footprint

echo '## step 16: Pending claims (deliberate): a class that does not exist, and a class no node satisfies'
{
pvc no-class does-not-exist 1Gi; echo '---'
cat <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-nowhere
provisioner: hostpath.csi.k8s.io
volumeBindingMode: WaitForFirstConsumer
allowedTopologies:
  - matchLabelExpressions:
      - key: topology.hostpath.csi/node
        values: ["no-such-node"]
YAML
echo '---'; pvc nowhere csi-hostpath-nowhere 1Gi
} >pending.yaml
pod nowhere nowhere true
run <<'CMD'
kubectl apply -f pending.yaml -f pod-nowhere.yaml
sleep 15
kubectl get pvc no-class nowhere
kubectl describe pvc no-class | grep -A3 '^Events' | cut -c1-200
kubectl describe pod nowhere | grep -A3 '^Events' | cut -c1-330
kubectl get sc csi-hostpath-nowhere -o jsonpath='{.allowedTopologies}{"\n"}'
kubectl delete -f pod-nowhere.yaml -f pending.yaml --wait=false
CMD

echo '## step 17: a claim held by kubernetes.io/pvc-protection (deliberate: delete it while a Pod uses it)'
pvc held csi-hostpath-sc 1Gi >pvc-held.yaml
pod holder held 'echo held > /data/marker'
run <<'CMD'
kubectl apply -f pvc-held.yaml -f pod-holder.yaml
kubectl wait --for=condition=Ready pod/holder --timeout=180s
kubectl delete pvc held --wait=false
kubectl get pvc held
kubectl get pvc held -o jsonpath='finalizers={.metadata.finalizers}{"\n"}'
kubectl describe pvc held | grep -E '^(Status|Finalizers|Used By)'
kubectl delete pod holder --wait=true
sleep 5; kubectl get pvc held
CMD

echo '## step 18: deleting the snapshot: the class says Delete, so the content goes with it'
run <<'CMD'
kubectl delete volumesnapshot snap1
sleep 5; kubectl get volumesnapshotcontent
CMD

echo '## step 19: a static local volume: a no-provisioner class, a PV pinned to the worker, a claim and a Pod'
# localpv NAME SIZE PATH [NODE]: a PersistentVolume on the disk of NODE (the worker by default) at PATH.
localpv() {
  cat <<YAML
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $1
spec:
  capacity:
    storage: $2
  accessModes: ["ReadWriteOnce"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  local:
    path: $3
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: ["${4:-$WK}"]
YAML
}
{
cat <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-storage
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
---
YAML
localpv local-vol1 1Gi /mnt/disks/vol1; echo '---'
localpv local-small 16Mi /mnt/disks/small; echo '---'
pvc localdata local-storage 1Gi; echo '---'
pvc small local-storage 16Mi
} >local.yaml
pod filler small 'dd if=/dev/zero of=/data/fill bs=64k count=250 2>&1 | tail -1'
run <<'CMD'
docker exec p03-06-csi-worker sh -c 'mkdir -p /mnt/disks/vol1 /mnt/disks/small && mount -t tmpfs -o size=16m tmpfs /mnt/disks/small && df -h /mnt/disks/small | tail -1'
kubectl apply -f local.yaml -f pod-filler.yaml
kubectl wait --for=condition=Ready pod/filler --timeout=120s
kubectl get pv local-vol1 local-small
kubectl get pv local-vol1 -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0]}{"\n"}'
kubectl get pvc small localdata
CMD

echo '## step 20: the volume fills up: ENOSPC in the Pod, and the ratio the KubePersistentVolumeFillingUp alert reads'
free_ratio() {
  kubectl get --raw "/api/v1/nodes/$WK/proxy/metrics" 2>/dev/null | awk '/^kubelet_volume_stats_(available|capacity)_bytes\{.*persistentvolumeclaim="small"/ { if ($1 ~ /available/) a=$2; else c=$2 } END { if (c > 0) printf "available_bytes=%d capacity_bytes=%d free_ratio=%.3f critical_below_0.03=%s\n", a, c, a/c, (a/c < 0.03) ? "true" : "false" }'
}
low_free() { free_ratio | grep -q 'critical_below_0.03=true'; }
wait_until 200 low_free
run <<'CMD'
kubectl logs filler
kubectl exec filler -- sh -c 'dd if=/dev/zero of=/data/more bs=64k count=20 2>&1 | grep -E "No space|bytes"; df -h /data | tail -1'
free_ratio
CMD
check "the volume metrics show the claim below 3 percent free" low_free

echo '## step 21: the node is lost (deliberate: docker stop): a Pod with a local volume cannot move'
{
cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: localdb
  namespace: p03-06-app
spec:
  replicas: 1
  selector:
    matchLabels: {app: localdb}
  template:
    metadata:
      labels: {app: localdb}
    spec:
YAML
podspec localdata '[ -f /data/marker ] && echo "marker found: $(cat /data/marker)" || echo "no marker: this volume is new"; echo local-data > /data/marker' '  tolerations:
    - {key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
    - {key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
' | sed 's/^/    /'
} >localdb.yaml
pending_replacement() { kubectl get pods -l app=localdb --no-headers | grep -q Pending; }
unschedulable() { kubectl get events --field-selector reason=FailedScheduling --no-headers | grep -q localdb; }
node_not_ready() { kubectl get node "$WK" --no-headers | grep -q NotReady; }
node_ready() { kubectl get node "$WK" --no-headers | grep -qw Ready; }
run <<'CMD'
kubectl apply -f localdb.yaml
kubectl rollout status deploy/localdb --timeout=120s
kubectl logs deploy/localdb
kubectl taint nodes p03-06-csi-control-plane node-role.kubernetes.io/control-plane:NoSchedule-
kubectl get volumeattachment -o custom-columns=PV:.spec.source.persistentVolumeName,NODE:.spec.nodeName,ATTACHED:.status.attached
docker stop p03-06-csi-worker
CMD
wait_until 180 node_not_ready
wait_until 240 pending_replacement
wait_until 60 unschedulable
run <<'CMD'
kubectl get nodes
kubectl get pods -l app=localdb -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName,DELETING:.metadata.deletionTimestamp
kubectl get events --field-selector reason=FailedScheduling | grep localdb | cut -c1-330
kubectl get volumeattachment -o custom-columns=PV:.spec.source.persistentVolumeName,NODE:.spec.nodeName,ATTACHED:.status.attached
CMD

echo '## step 22: the node comes back: the Pod starts again and the data is there'
run <<'CMD'
docker start p03-06-csi-worker
CMD
wait_until 240 node_ready
wait_until 240 sh -c 'kubectl rollout status deploy/localdb --timeout=5s'
run <<'CMD'
kubectl get nodes
kubectl get pods -l app=localdb -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName,DELETING:.metadata.deletionTimestamp
kubectl logs deploy/localdb
CMD
check "the Pod runs again with its data" sh -c 'kubectl logs deploy/localdb | grep -q "marker found: local-data"'

echo '## the footprint with the local volumes and a drill behind it'
footprint

echo '## step 23: the node is gone for good (deliberate: docker rm -f): the data went with it'
no_fit() { local p; p=$(kubectl get pods -l app=localdb --no-headers | awk '$3=="Pending"{print $1}'); [ -n "$p" ] && kubectl describe pod "$p" | grep -q "didn't match PersistentVolume"; }
run <<'CMD'
docker rm -f p03-06-csi-worker
kubectl delete node p03-06-csi-worker
CMD
wait_until 240 no_fit
{ localpv local-vol2 1Gi /mnt/disks/vol2 p03-06-csi-control-plane; echo '---'; pvc localdata local-storage 1Gi; } >local-new.yaml
run <<'CMD'
kubectl get pv local-vol1
kubectl get pods -l app=localdb
kubectl describe pod -l app=localdb | grep -A3 '^Events' | cut -c1-300
CMD
echo '## step 24: the way out is a new volume on a node that exists, and a restore from a backup'
run <<'CMD'
kubectl delete deploy localdb
kubectl delete pvc localdata
kubectl delete pv local-vol1
docker exec p03-06-csi-control-plane mkdir -p /mnt/disks/vol2
kubectl apply -f local-new.yaml -f localdb.yaml
kubectl rollout status deploy/localdb --timeout=120s
kubectl logs deploy/localdb
CMD
check "the replacement volume is new" sh -c 'kubectl logs deploy/localdb | grep -q "no marker: this volume is new"'

echo "checks failed: $FAILS"
echo "total run time: $((SECONDS-t0)) seconds"
if [ -n "${LAB_KEEP:-}" ]; then
  echo 'LAB_KEEP is set: the cluster and what is in it stay'
else
run <<'CMD'
kind delete cluster --name p03-06-csi 2>&1 | head -n 1
CMD
have_cluster=0
fi
