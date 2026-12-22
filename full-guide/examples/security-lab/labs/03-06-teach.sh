#!/usr/bin/env bash
# Chapter 03.06, a later addition: a VolumeSnapshot with no snapshot class, and
# the storage class of an existing claim. Tier A (kind). The setup is that of
# labs/03-06.sh, with the same pins.
#
# What it shows. Steps 10a to 10d: a VolumeSnapshot with no
# volumeSnapshotClassName when the driver has no default VolumeSnapshotClass
# (deliberate), then the fix by marking a class default, then two default
# classes for one driver (deliberate) and the fix by naming the class. Steps
# 16a to 16c: the API server's refusal to change spec.storageClassName, the
# recreation of a Pending claim, and moving a bound claim's data to another
# class through a snapshot and a new claim.
#
# What it creates. Its own kind cluster, p03-06-teach (one node), in its own
# kubeconfig file; it refuses to run if a cluster of that name exists and checks
# that the kubectl context starts with kind-. In it the namespaces of
# labs/03-06.sh: p03-06-snapshot and p03-06-app (restricted), and p03-06-csi,
# privileged for enforce (audit and warn stay restricted) because the hostpath
# driver's container is privileged and mounts hostPath volumes; labs/03-06.sh
# shows the refusal under restricted, and security/namespace-exceptions.yaml
# holds the entry. The cluster is deleted at the end. Nothing reaches a cloud.
#
# etcd runs with unsafe-no-fsync: the lab cluster is disposable. Never set it on
# a cluster whose data you need. The steps that induce a failure are labelled
# "deliberate".
set +e

# Read commands from stdin, one per line: print each exactly as it runs, then run it.
run() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
# quiet CMD...: run a setup command without its output, and stop the lab if it fails.
quiet() { "$@" >setup.out 2>&1 || { echo "setup failed: $*" >&2; tail -5 setup.out >&2; exit 2; }; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p03-06-teach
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
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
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
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}
# pinned NAME URL SHA256 DEST: download and compare with the pin only.
pinned() {
  curl -fsSL -o "$4" "$2" || { echo "$1: download failed"; return 1; }
  [ "$(sha256_of "$4")" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 10a: the setup of chapter steps 1 to 5 again, on a one-node cluster: pinned tools, snapshot controller, driver'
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
              # Lab cluster only: lab clusters are disposable.
              - name: unsafe-no-fsync
                value: "true"
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
quiet kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx" ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
quiet kubectl wait --for=condition=Ready nodes --all --timeout=240s
quiet kubectl apply -f up/crd-class.yaml -f up/crd-content.yaml -f up/crd-snapshot.yaml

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
quiet kubectl apply -f snapshot-ns.yaml -f up/rbac-snapshot-controller-ns.yaml
quiet kubectl apply -f snapshot-controller.yaml
quiet kubectl -n p03-06-snapshot rollout status deploy/snapshot-controller --timeout=240s

# The driver namespace starts restricted and is then relabelled with a literal
# kubectl label, as in steps 5 and 6 of labs/03-06.sh.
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
quiet kubectl apply -f csi-ns.yaml
kubectl label ns p03-06-csi pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null || { echo "setup failed: could not label p03-06-csi" >&2; exit 2; }
quiet kubectl apply -f csi-roles.yaml -f csi-bindings.yaml -f csi-driver.yaml
quiet kubectl -n p03-06-csi rollout status sts/csi-hostpathplugin --timeout=300s
# registry: p03-06-app restricted
ns p03-06-app restricted >app-ns.yaml
quiet kubectl apply -f app-ns.yaml
quiet kubectl config set-context --current --namespace p03-06-app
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
pod writer data 'echo keep-me > /data/marker'
quiet kubectl apply -f classes.yaml -f pvc-data.yaml -f pod-writer.yaml
quiet kubectl wait --for=condition=Ready pod/writer --timeout=180s
echo "the snapshot controller, the driver and a claim with data were ready after $((SECONDS-t0)) seconds"
echo

# snap NAME: a VolumeSnapshot of the claim data with no volumeSnapshotClassName.
snap() {
  cat <<YAML
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: $1
  namespace: p03-06-app
spec:
  source:
    persistentVolumeClaimName: data
YAML
}
has_reason() { kubectl get events --field-selector "involvedObject.kind=VolumeSnapshot,involvedObject.name=$1,reason=SetDefaultSnapshotClassFailed" -o jsonpath='{.items[*].message}' | grep -q "$2"; }
ready() { [ "$(kubectl get volumesnapshot "$1" -o jsonpath='{.status.readyToUse}')" = true ]; }

echo '## step 10b: a snapshot with no class, and no default VolumeSnapshotClass (deliberate)'
snap noclass >snap-noclass.yaml
run <<'CMD'
kubectl get volumesnapshotclass -o 'custom-columns=NAME:.metadata.name,DRIVER:.driver,DEFAULT:.metadata.annotations.snapshot\.storage\.kubernetes\.io/is-default-class'
cat snap-noclass.yaml
kubectl apply -f snap-noclass.yaml
CMD
wait_until 90 has_reason noclass 'cannot find default snapshot class'
run <<'CMD'
kubectl get volumesnapshot noclass
kubectl get volumesnapshot noclass -o jsonpath='readyToUse={.status.readyToUse}{"\n"}error={.status.error.message}{"\n"}'
kubectl get events --field-selector involvedObject.name=noclass -o custom-columns=TYPE:.type,REASON:.reason,FROM:.source.component,MESSAGE:.message
kubectl -n p03-06-snapshot logs deploy/snapshot-controller | grep -E 'failed to setDefaultClass' | tail -1 | cut -c1-200
kubectl get volumesnapshotcontent
CMD
check "the snapshot with no class is not ready" sh -c '[ "$(kubectl get volumesnapshot noclass -o jsonpath={.status.readyToUse})" != true ]'

echo '## step 10c: mark the class default: the waiting snapshot is picked up on a retry'
t1=$SECONDS
run <<'CMD'
kubectl annotate volumesnapshotclass csi-hostpath-snapclass snapshot.storage.kubernetes.io/is-default-class=true
kubectl wait volumesnapshot/noclass --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
CMD
echo "ready $((SECONDS-t1)) seconds after the annotation"
echo
run <<'CMD'
kubectl get volumesnapshot noclass
kubectl get volumesnapshot noclass -o jsonpath='class={.spec.volumeSnapshotClassName} readyToUse={.status.readyToUse} error={.status.error.message}{"\n"}'
CMD
check "the default class was written into the snapshot" sh -c '[ "$(kubectl get volumesnapshot noclass -o jsonpath={.spec.volumeSnapshotClassName})" = csi-hostpath-snapclass ]'
check "the waiting snapshot is ready" ready noclass

echo '## step 10d: two default classes for one driver (deliberate), then the fix by naming the class'
cat >second-class.yaml <<'YAML'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: second-snapclass
  annotations:
    snapshot.storage.kubernetes.io/is-default-class: "true"
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
YAML
snap twodefaults >snap-two.yaml
run <<'CMD'
kubectl apply -f second-class.yaml
kubectl apply -f snap-two.yaml
CMD
wait_until 90 has_reason twodefaults 'default snapshot classes were found'
run <<'CMD'
kubectl get volumesnapshot twodefaults -o jsonpath='readyToUse={.status.readyToUse}{"\n"}error={.status.error.message}{"\n"}'
kubectl patch volumesnapshot twodefaults --type merge -p '{"spec":{"volumeSnapshotClassName":"csi-hostpath-snapclass"}}'
kubectl wait volumesnapshot/twodefaults --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
kubectl get volumesnapshot twodefaults
kubectl delete volumesnapshotclass second-snapclass
CMD
check "naming the class made the snapshot ready" ready twodefaults

echo '## step 16a: spec.storageClassName of an existing claim cannot be changed (deliberate)'
pvc no-class does-not-exist 1Gi >pvc-no-class.yaml
run <<'CMD'
kubectl apply -f pvc-no-class.yaml
kubectl get pvc data no-class
CMD
run <<'CMD'
kubectl patch pvc no-class --type merge -p '{"spec":{"storageClassName":"csi-hostpath-sc"}}' 2>&1 | head -8 | cut -c1-200
kubectl patch pvc data --type merge -p '{"spec":{"storageClassName":"standard"}}' 2>&1 | head -1 | cut -c1-200
CMD
check "both claims kept their class" sh -c '[ "$(kubectl get pvc no-class -o jsonpath={.spec.storageClassName})/$(kubectl get pvc data -o jsonpath={.spec.storageClassName})" = does-not-exist/csi-hostpath-sc ]'

echo '## step 16b: a Pending claim holds no data: delete it and create it again with a class that exists'
pvc no-class csi-hostpath-sc 1Gi >pvc-no-class.yaml
pod no-class no-class true
run <<'CMD'
kubectl delete pvc no-class
kubectl apply -f pvc-no-class.yaml -f pod-no-class.yaml
kubectl wait --for=condition=Ready pod/no-class --timeout=180s
kubectl get pvc no-class
kubectl delete pod no-class
kubectl delete pvc no-class
CMD

echo '## step 16c: a bound claim with data: stop the writer, snapshot, restore into a new claim of the other class, check, then delete the old claim'
cat >moved-class.yaml <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-retain
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
YAML
snap data-move | sed 's/^spec:$/spec:\n  volumeSnapshotClassName: csi-hostpath-snapclass/' >snap-move.yaml
pvc data-moved csi-hostpath-retain 1Gi VolumeSnapshot/data-move >pvc-moved.yaml
pod moved data-moved true
run <<'CMD'
kubectl apply -f moved-class.yaml
kubectl delete pod writer
cat snap-move.yaml
kubectl apply -f snap-move.yaml
kubectl wait volumesnapshot/data-move --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
kubectl apply -f pvc-moved.yaml -f pod-moved.yaml
kubectl wait --for=condition=Ready pod/moved --timeout=180s
kubectl exec moved -- cat /data/marker
kubectl get pvc data data-moved
CMD
moved_ok() { [ "$(kubectl exec moved -- cat /data/marker)" = keep-me ]; }
check "the new claim holds the old claim's data" moved_ok
# Delete the old claim only once the copy has been read back.
if moved_ok >/dev/null 2>&1; then
run <<'CMD'
kubectl delete pvc data
kubectl get pvc
CMD
fi

echo '## the footprint with the driver, three snapshots and a moved claim'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p03-06-teach-control-plane
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD

echo "checks failed: $FAILS"
echo "total run time: $((SECONDS-t0)) seconds"
run <<'CMD'
kind delete cluster --name p03-06-teach 2>&1 | head -n 1
CMD
have_cluster=0
