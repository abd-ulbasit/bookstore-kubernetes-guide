#!/usr/bin/env bash
# Chapter 08.06: restore drills: Velero, data movement and cluster migration.
# Tier A (kind).
#
# The script makes and deletes two one-node kind clusters of its own, one after
# the other: p08-06-src (the source) and p08-06-dst (the migration target). It
# runs only against those clusters: it uses a private KUBECONFIG that holds
# only its own kind clusters, it checks the context after each creation, and
# nothing here reaches a cloud. It needs Linux x86_64 and a local Docker engine
# (it fetches linux-amd64 binaries and reaches the object store container by
# its address on the kind network). Lab clusters are
# disposable and the lab host's disk is slow, so the kubeadm patch sets etcd's
# unsafe-no-fsync: do not copy that flag to a cluster you care about. The
# clusters keep the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml.
#
# What it shows, in order: a snapshot-capable CSI driver (csi-driver-host-path,
# external-snapshotter), Velero v1.19.0 with its node agent against a Garage
# object store that is a container on the kind network, a Postgres StatefulSet
# with a marker row, a backup with snapshotMoveData (the data mover uploads the
# volume to the bucket), the node agent refused under restricted, a timed
# restore after the namespace is deleted, the source cluster deleted, a timed
# rebuild on a new cluster with a StorageClass mapping and a read-only bucket,
# what did not travel, a volume moved between classes by claimRef rebinding,
# and a copy with pv-migrate, one attempt failing on purpose.
#
# It creates: two kind clusters (one at a time), one Garage container
# (p08-06-garage), the namespaces p08-06-csi (privileged: the driver is
# privileged), p08-06-snapshots (restricted), p08-06-velero (baseline: the data
# mover runs as root) and p08-06-app (restricted), and temporary directories.
# It deletes all of them on exit. Tools are downloaded at pinned releases and
# checked against the published SHA-256: Velero v1.19.0 and pv-migrate v3.9.0.
# The Velero Helm chart is pulled at its pinned version and checked against the
# digest in the chart repository's index.
# The CSI manifests are fetched at pinned tags and checked against SHA-256 values
# taken when they were pinned. Third-party images are pinned by digest.
set +e

# RTO targets for this lab-sized cluster, stated before the run (seconds).
RTO_RESTORE=300
RTO_REBUILD=1200
SRC=p08-06-src
DST=p08-06-dst
CLUSTER=$SRC
NODE=$CLUSTER-control-plane
NS=p08-06-app
VNS=p08-06-velero
CSI_NS=p08-06-csi
SNAP_NS=p08-06-snapshots
GARAGE=p08-06-garage
BUCKET=velero
# The Kubernetes 1.37.0 node image kind v0.33.0 publishes, pinned by digest.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# dxflrs/garage:v2.6.0 (index digest).
GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
# postgres:16 as pinned by the Bookstore.
PG=postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c
VELERO_VER=v1.19.0
VELERO_SHA=048d6965f152e9fe3e39e290caa3e8297009eaaa071946ff414417de20281ffe
VELERO_CHART=12.2.5
# The digest field for 12.2.5 in the chart repository's index.yaml.
VELERO_CHART_SHA=faf074aacc580ddffa63e85582cafd54b3dde018442af9623a710a3825f644b8
# velero/velero:v1.19.0 and velero/velero-plugin-for-aws:v1.15.0 (index digests).
VELERO_DIGEST=sha256:da94e0de154f837db0ada37ea0c168428943dab2c872efc10481189925de395f
AWS_PLUGIN=velero/velero-plugin-for-aws:v1.15.0@sha256:cb8fdbefc54e2d99b124f6611bc8cad31a1e546689dfb2a32c9307339c492750
PVM_VER=v3.9.0
PVM_SHA=c46b28288abcfba8b7754a80d0b738e210b18eadb52734175eee7e19d360426c
# utkuozdemir/pv-migrate-rsync:v3.9.0 (index digest).
PVM_RSYNC=sha256:4fd8f5c7d31c255af3d62068481ced465292fa12784ff46939dd286bbda93b94
# CSI manifests: external-snapshotter v8.7.1 (snapshot-controller, CRDs), the
# sidecar RBAC at the tags the driver's manifest runs, and csi-driver-host-path
# v1.19.0 (its deploy/kubernetes-1.35 directory, which kubernetes-latest links to).
ES=https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter
HPD=https://raw.githubusercontent.com/kubernetes-csi/csi-driver-host-path/v1.19.0/deploy/kubernetes-1.35/hostpath

# Read commands from stdin. A command ends at the first line where the text so
# far is complete shell (a trailing backslash continues it). Each command is
# printed as "$ command", run in this shell, and followed by its output, with
# IPv4 addresses masked (127.0.0.1 and 0.0.0.0 stay).
run() {
  local line acc="" out="$work/.out"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$acc" ] && [ -z "$line" ] && continue
    acc=${acc:+$acc$'\n'}$line
    case $line in *\\) continue ;; esac
    bash -n <<<"$acc" 2>/dev/null || continue
    printf '$ %s\n' "$acc"
    eval "$acc" </dev/null >"$out" 2>&1
    sed -E 's/\b(127\.0\.0\.1|0\.0\.0\.0)\b/@@\1/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<ip>/g; s/@@//g' "$out"
    acc=""
  done
  echo
}
# wait_for 'command' N: poll the command every 5 seconds, N times.
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
context_check() {
  local ctx; ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-"$CLUSTER") echo "kubectl context: $ctx"; echo ;;
    *) echo "refusing to run: kubectl context '$ctx' is not the kind-$CLUSTER cluster" >&2; exit 2 ;; esac
}
# diag: what a stuck data movement looks like. Run only when a step did not complete.
diag() {
  kubectl -n "$VNS" get pods,dataupload,datadownload
  kubectl -n "$VNS" get events --sort-by=.lastTimestamp | tail -n 12 | cut -c1-300
  kubectl -n "$VNS" logs ds/node-agent --tail=20 | cut -c1-300
  kubectl -n "$VNS" logs deploy/velero --tail=20 | cut -c1-300
}
# psql in the database Pod: the marker row, by its token.
marker() { kubectl -n "$NS" exec "${1:-postgres-0}" -- psql -U app -d app -tAc "select token from marker order by id desc limit 1"; }

[ "$(uname -sm)" = "Linux x86_64" ] || { echo "refusing to run: needs Linux x86_64" >&2; exit 2; }
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
# Refuse before anything is made and before the cleanup trap exists, so a
# refusal never deletes what it found.
if kind get clusters 2>/dev/null | grep -qx -e "$SRC" -e "$DST" \
  || docker ps -a --format '{{.Names}}' | grep -qx "$GARAGE"; then
  echo "refusing to run: $SRC, $DST or $GARAGE already exists" >&2; exit 2
fi
work=$(mktemp -d) && cd "$work" || exit 1
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
BIN=$work/bin DL=$work/dl
mkdir -p "$BIN" "$DL"
export HELM_CONFIG_HOME=$work/helm/config HELM_CACHE_HOME=$work/helm/cache HELM_DATA_HOME=$work/helm/data KUBECONFIG=$work/kubeconfig VELERO_NAMESPACE=$VNS PATH="$BIN:$PATH"
cleanup() {
  kind delete cluster --name "$SRC" >/dev/null 2>&1
  kind delete cluster --name "$DST" >/dev/null 2>&1
  kill "$SAMPLER" 2>/dev/null
  docker rm -f "$GARAGE" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
# Sample the memory of the node containers and the store every 10 seconds, to report the peak.
( while :; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' 2>/dev/null | grep '^p08-06-' >>"$work/mem.log"; sleep 10; done ) >/dev/null 2>&1 &
SAMPLER=$!

# kind_config NAME: a one-node cluster config.
kind_config() {
  cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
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
}

# ns NAME LEVEL [AUDIT]: a namespace labelled at LEVEL; audit and warn stay at restricted.
# Each call outside a helper says what it labels in a registry comment,
# which the registry gate reads, because the level here is a parameter.
ns() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: $2
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
}
# egress NS TYPES [CIDR:PORT ...]: default deny for TYPES (Ingress,Egress or Egress), then DNS
# and the listed addresses out. Addresses are single hosts.
egress() {
  local n=$1 types=$2; shift 2
  {
    printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: default-deny, namespace: %s}\nspec:\n  podSelector: {}\n  policyTypes: [%s]\n---\n' "$n" "$types"
    printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: allow-egress, namespace: %s}\nspec:\n  podSelector: {}\n  policyTypes: [Egress]\n  egress:\n' "$n"
    printf '    - to:\n        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}\n          podSelector: {matchLabels: {k8s-app: kube-dns}}\n      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]\n'
    for a in "$@"; do printf '    - to: [{ipBlock: {cidr: %s/32}}]\n      ports: [{port: %s, protocol: TCP}]\n' "${a%%:*}" "${a##*:}"; done
  } | kubectl apply -f - >/dev/null
}
# probe NAME HOST PORT...: a short-lived Pod in the Velero namespace (restricted-
# compliant; the Bookstore's Postgres image supplies bash) opens a TCP
# connection to HOST on each port and says what happened: a dropped packet
# times out, a closed port is refused. The Pod waits 30 seconds before it
# connects: on kindnet a new Pod's first seconds are not filtered (a probe with
# no wait connected through a policy that should drop it). Prints the Pod's
# log, then deletes it.
probe() {
  local name=$1 host=$2 p; shift 2
  kubectl -n "$VNS" delete pod "$name" --ignore-not-found >/dev/null
  {
    sed "s|@NAME@|$name|; s|@HOST@|$host|; s|@IMAGE@|$PG|" <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: "@NAME@", namespace: p08-06-velero}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: "@IMAGE@"
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      command: [bash, -c]
      args:
        - |
          sleep 30
          for p in "$@"; do
            timeout 5 bash -c "exec 3<>/dev/tcp/@HOST@/$p" 2>/dev/null
            case $? in 0) echo "port $p: connected" ;; 124) echo "port $p: timed out" ;; *) echo "port $p: refused" ;; esac
          done
        - probe
YAML
    for p in "$@"; do printf '        - "%s"\n' "$p"; done
  } | kubectl apply -f - >/dev/null
  wait_for "[ \"\$(kubectl -n $VNS get pod $name -o jsonpath={.status.phase})\" = Succeeded ]" 60
  kubectl -n "$VNS" logs "$name"
  kubectl -n "$VNS" delete pod "$name" --wait=false >/dev/null
}

# new_cluster NAME: create, wait for the node, check the context.
new_cluster() {
  CLUSTER=$1 NODE=$1-control-plane
  kind_config "$1"
  kind create cluster --name "$1" --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
  kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
}

# storage CLASS: the snapshot controller, the CSI driver and one StorageClass.
storage() {
  local class=$1
  kubectl annotate sc standard storageclass.kubernetes.io/is-default-class- >/dev/null 2>&1
  ns "$SNAP_NS" restricted; ns "$CSI_NS" privileged
  kubectl apply -f "$DL/crds.yaml" >/dev/null
  kubectl apply -k "$DL/snap" >/dev/null
  kubectl apply -k "$DL/csi" >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: $class
  annotations: {storageclass.kubernetes.io/is-default-class: "true"}
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: p08-06-snapclass
  labels: {velero.io/csi-volumesnapshot-class: "true"}
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
YAML
  kubectl -n "$SNAP_NS" rollout status deploy/snapshot-controller --timeout=240s >/dev/null 2>&1
  kubectl -n "$CSI_NS" rollout status sts/csi-hostpathplugin --timeout=600s >/dev/null 2>&1
  local api; api=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  egress "$SNAP_NS" Egress "$api:6443"
  egress "$CSI_NS" Egress "$api:6443"
}

# velero_install ACCESS-MODE: Velero and its node agent against the store.
velero_install() {
  local api; api=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  GIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$GARAGE")
  cat >velero-values.yaml <<YAML
image: {repository: velero/velero, tag: $VELERO_VER, digest: $VELERO_DIGEST}
initContainers:
  - name: velero-plugin-for-aws
    image: $AWS_PLUGIN
    imagePullPolicy: IfNotPresent
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{mountPath: /target, name: plugins}]
podSecurityContext: {runAsNonRoot: true, runAsUser: 1002, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
containerSecurityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
# The server's root filesystem is read-only; Kopia writes its repository config and cache under the home directory.
extraVolumes: [{name: udmrepo, emptyDir: {sizeLimit: 64Mi}}, {name: kopia-cache, emptyDir: {sizeLimit: 256Mi}}]
extraVolumeMounts: [{name: udmrepo, mountPath: /home/cnb/udmrepo}, {name: kopia-cache, mountPath: /home/cnb/.cache}]
upgradeCRDs: false
cleanUpCRDs: false
snapshotsEnabled: false
deployNodeAgent: true
credentials: {existingSecret: velero-cloud-credentials}
configuration:
  features: EnableCSI
  backupSyncPeriod: 30s
  backupStorageLocation:
    - name: default
      provider: aws
      bucket: $BUCKET
      accessMode: $1
      config: {region: garage, s3Url: "http://$GARAGE:3900", publicUrl: "http://$GIP:3900", s3ForcePathStyle: "true"}
nodeAgent:
  disableHostPath: true
  podSecurityContext: {runAsUser: 0, seccompProfile: {type: RuntimeDefault}}
  containerSecurityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
  resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 1Gi}}
YAML
  ns "$VNS" restricted
  kubectl -n "$VNS" create secret generic velero-cloud-credentials --from-file=cloud=creds >/dev/null
  velero install --crds-only --dry-run -o yaml | kubectl apply --server-side -f - >/dev/null
  VAPI=$api
}

echo '## step 1: pinned tools and manifests, checked against SHA-256'
cat >fetch.sh <<'SH'
set -e
dl() { curl -fsSL --retry 3 -o "$2" "$1"; }
sum() { echo "$1  $2" | sha256sum -c -; }
dl https://github.com/velero-io/velero/releases/download/$VELERO_VER/velero-$VELERO_VER-linux-amd64.tar.gz velero.tgz
dl https://github.com/velero-io/velero/releases/download/$VELERO_VER/CHECKSUM CHECKSUM
grep " velero-$VELERO_VER-linux-amd64.tar.gz\$" CHECKSUM | grep -q "^$VELERO_SHA" && echo "velero $VELERO_VER: the pin matches the release's CHECKSUM"
sum "$VELERO_SHA" velero.tgz
tar -xzf velero.tgz --strip-components=1 -C "$BIN" velero-$VELERO_VER-linux-amd64/velero
helm pull velero --repo https://vmware-tanzu.github.io/helm-charts --version "$VELERO_CHART" -d "$DL" >/dev/null
(cd "$DL" && sum "$VELERO_CHART_SHA" velero-$VELERO_CHART.tgz)
dl https://github.com/utkuozdemir/pv-migrate/releases/download/$PVM_VER/pv-migrate_${PVM_VER}_linux_x86_64.tar.gz pvm.tgz
dl https://github.com/utkuozdemir/pv-migrate/releases/download/$PVM_VER/checksums.txt PVMSUMS
grep " pv-migrate_${PVM_VER}_linux_x86_64.tar.gz\$" PVMSUMS | grep -q "^$PVM_SHA" && echo "pv-migrate $PVM_VER: the pin matches the release's checksums.txt"
sum "$PVM_SHA" pvm.tgz
tar -xzf pvm.tgz -C "$BIN" pv-migrate
cd "$DL"; mkdir -p snap csi
# name  URL  SHA-256: files that a tag names are checked, not trusted.
while read -r name url sha; do dl "$url" "$name"; sum "$sha" "$name"; done <<EOF
crd-classes.yaml $ES/v8.7.1/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml 75e6565aac2c0f2949ed13ea884bbaa388cb7be576b558b709cf1168e011828d
crd-contents.yaml $ES/v8.7.1/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml 895a3c1e73b60f06a0deb566dd123d01bdf1b2efc5d5ff5231ff8bbcf42dafc7
crd-snapshots.yaml $ES/v8.7.1/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml b032116e987fb1d7d93cec7d942833adeb9d95c9bdc7e00c10b280c2fe4a6c33
snap/rbac.yaml $ES/v8.7.1/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml 99c4ac480b6c9563be0d85599e29cc7b68b25a82d250b0e789726727551e8d38
snap/setup.yaml $ES/v8.7.1/deploy/kubernetes/snapshot-controller/setup-snapshot-controller.yaml 54b9342a7433c377b83a671babf416660078a716ec2e63f658a77aa629de5581
csi/provisioner-rbac.yaml https://raw.githubusercontent.com/kubernetes-csi/external-provisioner/v6.4.0/deploy/kubernetes/rbac.yaml 0ee8427b746a1d3b695705b74c2d7fb165121110b1a10c0b6e204918d93e814f
csi/attacher-rbac.yaml https://raw.githubusercontent.com/kubernetes-csi/external-attacher/v4.13.0/deploy/kubernetes/rbac.yaml 3a38b5198b0496927c0ce26c63e71d43e2263e2dbbb93a83acdec71d7c90a766
csi/resizer-rbac.yaml https://raw.githubusercontent.com/kubernetes-csi/external-resizer/v2.3.0/deploy/kubernetes/rbac.yaml 3615af0d007d51e02e53cd6f7415ff7b418c3a21d33bb6ce506639223619cd82
csi/snapshotter-rbac.yaml $ES/v8.7.0/deploy/kubernetes/csi-snapshotter/rbac-csi-snapshotter.yaml de67f66412f17fab9868494f657fed4319d4c13777b921045afc04100bdc9c98
csi/driverinfo.yaml $HPD/csi-hostpath-driverinfo.yaml 464307265464b77189bd4b339774cd2de69589458a62a740028b248f248c7e9a
csi/plugin.yaml $HPD/csi-hostpath-plugin.yaml c3d075ee1dd17fa2b93d0ea216cd94d47b57f1f825210d0ca101607c58f9fdfa
EOF
cat crd-classes.yaml crd-contents.yaml crd-snapshots.yaml >crds.yaml
touch fetched.ok
SH
export VELERO_VER VELERO_SHA VELERO_CHART VELERO_CHART_SHA PVM_VER PVM_SHA BIN DL ES HPD
run <<'CMD'
bash fetch.sh
velero version --client-only
pv-migrate --version
CMD
# fetch.sh stops at the first failed check, but this script (set +e) would go on
# and use the file that failed: stop here unless every download passed.
[ -f "$DL/fetched.ok" ] || { echo 'refusing to continue: a pinned download failed its checksum' >&2; exit 2; }
[ -x "$BIN/velero" ] && [ -x "$BIN/pv-migrate" ] || { echo 'refusing to continue: a pinned tool is missing' >&2; exit 2; }
# Kustomizations: move the manifests out of "default" and kube-system, pin the
# images by digest, give the snapshot controller the baseline fields.
cat >dl/csi/kustomization.yaml <<YAML
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $CSI_NS
resources: [driverinfo.yaml, plugin.yaml, provisioner-rbac.yaml, attacher-rbac.yaml, resizer-rbac.yaml, snapshotter-rbac.yaml]
images:
  - {name: registry.k8s.io/sig-storage/hostpathplugin, digest: "sha256:3af7d1b51d7af6e1858fcb0f08d87c89b4cc64cc709adfa9d75320da8f2f175c"}
  - {name: registry.k8s.io/sig-storage/csi-node-driver-registrar, digest: "sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0"}
  - {name: registry.k8s.io/sig-storage/livenessprobe, digest: "sha256:19f2cf2f40e1987c7943945deca5f65cd4e4bf5cc0657fc78a5df131861578e8"}
  - {name: registry.k8s.io/sig-storage/csi-attacher, digest: "sha256:d1a26170efed45491074ca4545c81844eee2b9043fb885ac01fb4aed6f8b72d2"}
  - {name: registry.k8s.io/sig-storage/csi-provisioner, digest: "sha256:6ebe60fd8ed67a7f8a90d34402e9e706b274e53612d6fa5fbb8285728db622e2"}
  - {name: registry.k8s.io/sig-storage/csi-resizer, digest: "sha256:48fb3deb93cd848e3c8998b6368f4322c93bb5ce4a90d1307b6dda0dbefb9a0e"}
  - {name: registry.k8s.io/sig-storage/csi-snapshotter, digest: "sha256:b03d3334f8035fa42660b166f6eb819a659a14774da020eb1b6c52cd422eaadb"}
YAML
cat >dl/snap/kustomization.yaml <<YAML
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $SNAP_NS
resources: [rbac.yaml, setup.yaml]
replicas: [{name: snapshot-controller, count: 1}]
images:
  - {name: registry.k8s.io/sig-storage/snapshot-controller, digest: "sha256:d3c3893704c86f0fe428a6429c705b7103a653bea151db0fc5ab0fdb25bb2290"}
patches:
  - target: {kind: Deployment, name: snapshot-controller}
    patch: |-
      - {op: add, path: /spec/template/spec/automountServiceAccountToken, value: true}
      - op: add
        path: /spec/template/spec/securityContext
        value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      - op: add
        path: /spec/template/spec/containers/0/securityContext
        value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
YAML

echo '## step 2: a one-node kind cluster'
run <<'CMD'
kind version
new_cluster p08-06-src
CMD
context_check

echo '## step 3: an object store outside the cluster, on the kind network'
GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s\n' "$GKEY" "$GSECRET" >creds
cat >garage.toml <<TOML
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"
[s3_api]
s3_region = "garage"
api_bind_addr = "0.0.0.0:3900"
TOML
chmod 0644 garage.toml
export GARAGE_DEFAULT_ACCESS_KEY=$GKEY GARAGE_DEFAULT_SECRET_KEY=$GSECRET GARAGE_DEFAULT_BUCKET=$BUCKET
run <<'CMD'
docker pull -q "$GARAGE_IMAGE"
docker run -d --name "$GARAGE" --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  "$GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null && echo started
CMD
docker ps --format '{{.Names}}' | grep -qx "$GARAGE" || { echo "the object store did not start" >&2; exit 1; }

echo '## step 4: a snapshot-capable CSI driver: snapshot CRDs, controller, csi-driver-host-path'
# storage makes the snapshot controller's and the CSI driver's namespaces.
# registry: p08-06-snapshots restricted
# registry: p08-06-csi privileged
run <<'CMD'
storage p08-06-standard
kubectl get csidriver
kubectl get sc,volumesnapshotclass
kubectl -n "$SNAP_NS" get pods
kubectl -n "$CSI_NS" get pods
CMD

echo '## step 5: Velero with a node agent. Deliberate: the data mover under restricted'
# registry: p08-06-velero restricted
run <<'CMD'
velero_install ReadWrite
helm install velero "$DL/velero-$VELERO_CHART.tgz" -n "$VNS" --skip-crds -f velero-values.yaml 2>&1 | grep -E '^(NAME|STATUS):'
kubectl -n "$VNS" rollout status deploy/velero --timeout=240s
CMD
wait_for 'kubectl -n "$VNS" get events --field-selector reason=FailedCreate | grep -q node-agent' 24
run <<'CMD'
kubectl -n "$VNS" get ds node-agent
kubectl -n "$VNS" get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | cut -c1-330; echo
CMD
echo '## step 5b: the data mover runs as root: baseline, with audit and warn still at restricted'
# registry: p08-06-velero baseline
run <<'CMD'
ns "$VNS" baseline
kubectl -n "$VNS" rollout status ds/node-agent --timeout=240s
kubectl get ns "$VNS" -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/audit,pod-security.kubernetes.io/warn
egress "$VNS" Ingress,Egress "$VAPI:6443" "$GIP:3900"
wait_for 'velero backup-location get | grep -q Available' 24
velero backup-location get
CMD
echo '## step 5c: what the node agent and the controller run as'
run <<'CMD'
kubectl -n "$VNS" get ds node-agent -o jsonpath='{.spec.template.spec.volumes[*].name}'; echo
kubectl -n "$VNS" get pods -o custom-columns=NAME:.metadata.name,UID:.spec.securityContext.runAsUser,NONROOT:.spec.securityContext.runAsNonRoot
velero version
CMD

echo '## step 5d: what the default-deny policy blocks'
run <<'CMD'
kubectl -n "$VNS" get networkpolicy -o custom-columns=NAME:.metadata.name,TYPES:.spec.policyTypes
DNSIP=$(kubectl -n kube-system get pod -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
probe to-store "$GIP" 3900 3901
probe to-coredns "$DNSIP" 53 9153
docker exec "$NODE" bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/$GIP/3901' && echo 'port 3901 from the node: connected'"
CMD

echo '## step 6: the workload: a Postgres StatefulSet with a marker row'
POSTGRES_PASSWORD=$(openssl rand -hex 16)
# registry: p08-06-app restricted
ns "$NS" restricted
kubectl -n "$NS" create secret generic db --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD" --from-literal=POSTGRES_USER=app --from-literal=POSTGRES_DB=app >/dev/null
cat >app.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: postgres, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p08-06-reader}
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: reader, namespace: $NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p08-06-reader}
subjects: [{kind: ServiceAccount, name: postgres, namespace: $NS}]
---
apiVersion: v1
kind: Service
metadata: {name: postgres, namespace: $NS}
spec:
  selector: {app: postgres}
  ports: [{port: 5432}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: postgres, namespace: $NS}
spec:
  serviceName: postgres
  replicas: 1
  selector: {matchLabels: {app: postgres}}
  template:
    metadata: {labels: {app: postgres}}
    spec:
      serviceAccountName: postgres
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: postgres
          image: $PG  # postgres:16 as pinned by the Bookstore
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          envFrom: [{secretRef: {name: db}}]
          env: [{name: PGDATA, value: /var/lib/postgresql/data/pgdata}]
          readinessProbe:
            exec: {command: ["pg_isready", "-U", "app", "-d", "app"]}
            periodSeconds: 5
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 384Mi}
          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql/data}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: run, emptyDir: {sizeLimit: 8Mi}}
        - {name: tmp, emptyDir: {sizeLimit: 32Mi}}
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: p08-06-standard
        resources: {requests: {storage: 1Gi}}
YAML
MARK=marker-$(openssl rand -hex 6)
export MARK NS
run <<'CMD'
kubectl apply -f app.yaml
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
kubectl -n "$NS" get pvc,svc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase,CLUSTER-IP:.spec.clusterIP
kubectl -n "$NS" exec postgres-0 -- psql -U app -d app -c "create table marker(id serial primary key, token text, at timestamptz default now())" -c "insert into marker(token) select md5(random()::text) from generate_series(1,200000)" -c "insert into marker(token) values ('$MARK')" -c "checkpoint"
marker
kubectl -n "$NS" exec postgres-0 -- psql -U app -d app -tAc "select count(*) from marker"
CMD
OLD_IP=$(kubectl -n "$NS" get svc postgres -o jsonpath='{.spec.clusterIP}')

echo '## step 7: back up with snapshotMoveData: the data mover uploads the volume to the bucket'
T0=$SECONDS
run <<'CMD'
velero backup create b1 --include-namespaces "$NS" --snapshot-move-data --wait 2>&1 | tail -n 3
velero backup get
velero backup describe b1 --details | sed -n '/^Backup Volumes:/,/^HooksAttempted:/p' | cut -c1-160 | head -n 22
kubectl -n "$VNS" get dataupload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone,NODE:.status.node,START:.status.startTimestamp,END:.status.completionTimestamp
kubectl -n "$VNS" get dataupload -o jsonpath='{.items[*].status.message}{"\n"}' | cut -c1-600
kubectl get volumesnapshot,volumesnapshotcontent -A --no-headers | wc -l
docker exec "$GARAGE" /garage bucket info "$BUCKET" 2>/dev/null | grep -E '^(Size|Objects)'
CMD
echo "backup took $((SECONDS - T0)) seconds"
velero backup get b1 | grep -q Completed || { echo '## diagnostics: the backup did not complete'; echo 'diag' | run; }
echo '## step 7b: footprint of the source cluster and the store'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
cat /proc/pressure/memory
CMD

echo "## step 8: the namespace is deleted: the restore drill. Target: $RTO_RESTORE seconds"
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=300s
kubectl get pv --no-headers | wc -l
CMD
T0=$SECONDS
run <<'CMD'
velero restore create r1 --from-backup b1 --wait 2>&1 | tail -n 2
kubectl -n "$VNS" get datadownload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone
kubectl -n "$VNS" get datadownload -o jsonpath='{.items[*].status.message}{"\n"}' | cut -c1-600
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
echo "expected: $MARK"
marker
CMD
velero restore get r1 | grep -q Completed || { echo '## diagnostics: the restore did not complete'; echo 'diag' | run; }
RT=$((SECONDS - T0))
echo "restore RTO: $RT seconds against a target of $RTO_RESTORE: $([ "$RT" -le "$RTO_RESTORE" ] && echo within || echo over)"

echo '## step 9: the source cluster is deleted; a new cluster with a different StorageClass name'
run <<'CMD'
kind delete cluster --name "$SRC" 2>&1 | head -n 1
CMD
echo "## step 9b: the rebuild from the bucket alone. Target: $RTO_REBUILD seconds"
T1=$SECONDS
run <<'CMD'
new_cluster p08-06-dst
CMD
context_check
echo "rebuild clock: the cluster is ready after $((SECONDS - T1)) seconds"
# The rebuild repeats steps 4, 5 and 5b: storage, then Velero at restricted,
# then its namespace at baseline.
# registry: p08-06-snapshots restricted
# registry: p08-06-csi privileged
# registry: p08-06-velero restricted
# registry: p08-06-velero baseline
run <<'CMD'
storage p08-06-fast
velero_install ReadOnly
echo "rebuild clock: the storage layer is ready after $((SECONDS - T1)) seconds"
helm install velero "$DL/velero-$VELERO_CHART.tgz" -n "$VNS" --skip-crds -f velero-values.yaml 2>&1 | grep -E '^(NAME|STATUS):'
ns "$VNS" baseline
kubectl -n "$VNS" rollout status deploy/velero --timeout=240s
kubectl -n "$VNS" rollout status ds/node-agent --timeout=240s
egress "$VNS" Ingress,Egress "$VAPI:6443" "$GIP:3900"
wait_for 'velero backup get b1' 36
echo "rebuild clock: Velero has synced the backup after $((SECONDS - T1)) seconds"
velero backup-location get
velero backup get
kubectl get sc
CMD
echo '## step 9c: map the StorageClass on restore, then restore'
cat >sc-map.yaml <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: change-storage-class
  namespace: $VNS
  labels:
    velero.io/plugin-config: ""
    velero.io/change-storage-class: RestoreItemAction
data:
  p08-06-standard: p08-06-fast
YAML
run <<'CMD'
kubectl apply -f sc-map.yaml
velero restore create r2 --from-backup b1 --wait 2>&1 | tail -n 2
kubectl -n "$VNS" get datadownload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone
kubectl -n "$VNS" get datadownload -o jsonpath='{.items[*].status.message}{"\n"}' | cut -c1-600
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
echo "expected: $MARK"
marker
CMD
velero restore get r2 | grep -q Completed || { echo '## diagnostics: the restore did not complete'; echo 'diag' | run; }
RB=$((SECONDS - T1))
echo "rebuild RTO: $RB seconds against a target of $RTO_REBUILD: $([ "$RB" -le "$RTO_REBUILD" ] && echo within || echo over)"
echo '## step 9d: what did not travel'
run <<'CMD'
kubectl -n "$NS" get pvc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase
kubectl -n "$NS" get sts postgres -o jsonpath='the StatefulSet template names class {.spec.volumeClaimTemplates[0].spec.storageClassName}{"\n"}'
NEW_IP=$(kubectl -n "$NS" get svc postgres -o jsonpath='{.spec.clusterIP}')
[ "$NEW_IP" = "$OLD_IP" ] && echo "the Service kept its address" || echo "the Service has a new address"
kubectl -n "$NS" get rolebinding reader -o jsonpath='{.roleRef.kind} {.roleRef.name}{"\n"}'
kubectl get clusterrole p08-06-reader 2>&1
velero restore get r2
velero restore describe r2 | sed -n '/^Warnings:/,/^Errors:/p' | cut -c1-220
CMD

echo '## step 10: move the volume to another class by rebinding the claim'
cat >archive.yaml <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: p08-06-archive}
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Retain
volumeBindingMode: Immediate
YAML
PV=$(kubectl -n "$NS" get pvc data-postgres-0 -o jsonpath='{.spec.volumeName}')
cat >pvc-archive.yaml <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data-postgres-0, namespace: $NS}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: p08-06-archive
  volumeName: $PV
  resources: {requests: {storage: 1Gi}}
YAML
run <<'CMD'
kubectl apply -f archive.yaml
kubectl -n "$NS" scale sts/postgres --replicas=0
wait_for '[ "$(kubectl -n "$NS" get pods --no-headers | wc -l)" = 0 ]' 24
kubectl patch pv "$PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
kubectl -n "$NS" delete pvc data-postgres-0 --wait=true --timeout=120s
kubectl get pv "$PV" -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,RECLAIM:.spec.persistentVolumeReclaimPolicy,CLASS:.spec.storageClassName
kubectl patch pv "$PV" --type merge -p '{"spec":{"storageClassName":"p08-06-archive","claimRef":null}}'
kubectl apply -f pvc-archive.yaml
wait_for 'kubectl -n "$NS" get pvc data-postgres-0 -o jsonpath={.status.phase} | grep -q Bound' 24
kubectl -n "$NS" scale sts/postgres --replicas=1
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
kubectl -n "$NS" get pvc data-postgres-0 -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,VOLUME:.spec.volumeName
kubectl -n "$NS" get sts postgres -o jsonpath='the StatefulSet template names class {.spec.volumeClaimTemplates[0].spec.storageClassName}{"\n"}'
kubectl -n "$NS" patch sts postgres --dry-run=server --type=json -p '[{"op":"replace","path":"/spec/volumeClaimTemplates/0/spec/storageClassName","value":"p08-06-archive"}]' 2>&1 | sed -E 's/Invalid value: \[.*\]:/Invalid value: [the claim template]:/'
echo "expected: $MARK"
marker
CMD

# data-fail takes the attempt that fails on purpose: its files are made by another user.
for c in data-fail data-copy; do
  cat >pvc-$c.yaml <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $c, namespace: $NS}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: p08-06-fast
  resources: {requests: {storage: 1Gi}}
YAML
done
echo '## step 11: copy the volume to a new claim with pv-migrate'
run <<'CMD'
kubectl -n "$NS" scale sts/postgres --replicas=0
wait_for '[ "$(kubectl -n "$NS" get pods --no-headers | wc -l)" = 0 ]' 24
kubectl apply -f pvc-data-fail.yaml -f pvc-data-copy.yaml
CMD
cat >mover-values.yaml <<YAML
rsync:
  image: {tag: "$PVM_VER@$PVM_RSYNC"}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: RuntimeDefault}}
  securityContext: {runAsUser: 999, runAsGroup: 999, allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
YAML
cat >mover-fast.yaml <<YAML
rsync: {image: {tag: "$PVM_VER@$PVM_RSYNC"}, maxRetries: 2, retryPeriodSeconds: 2}
YAML
echo '## step 11b: deliberate failure: the mover that --non-root starts runs as UID 10000 and the files belong to UID 999'
run <<'CMD'
pv-migrate --source data-postgres-0 --dest data-fail --source-namespace "$NS" --dest-namespace "$NS" --strategies mount --non-root -f mover-fast.yaml --no-cleanup-on-failure --helm-timeout 3m --show-progress-bar=false 2>&1 | tail -n 2 | cut -c1-300
POD=$(kubectl -n "$NS" get pods -o name | grep rsync | head -n 1)
kubectl -n "$NS" logs "$POD" | grep -v attempt | head -n 6 | cut -c1-200
kubectl -n "$NS" get "$POD" -o jsonpath='{.spec.securityContext}{"\n"}{.spec.containers[0].securityContext}{"\n"}'
pv-migrate cleanup --all --force 2>&1 | tail -n 1
CMD
echo '## step 11c: the mover runs as the volume owner (UID 999), still under restricted'
run <<'CMD'
pv-migrate --source data-postgres-0 --dest data-copy --source-namespace "$NS" --dest-namespace "$NS" --strategies mount --non-root -f mover-values.yaml --no-cleanup-on-failure --helm-timeout 3m --show-progress-bar=false 2>&1 | tail -n 6 | cut -c1-300
POD=$(kubectl -n "$NS" get pods -o name | grep rsync | head -n 1); [ -n "$POD" ] && kubectl -n "$NS" logs "$POD" | grep -v attempt | head -n 6 | cut -c1-200
pv-migrate cleanup --all --force 2>&1 | tail -n 1
CMD
cat >copy-pod.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: postgres-copy, namespace: $NS, labels: {app: postgres-copy}}
spec:
  serviceAccountName: postgres
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: postgres
      image: $PG  # postgres:16 as pinned by the Bookstore
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      envFrom: [{secretRef: {name: db}}]
      env: [{name: PGDATA, value: /var/lib/postgresql/data/pgdata}]
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 384Mi}
      volumeMounts:
        - {name: data, mountPath: /var/lib/postgresql/data}
        - {name: run, mountPath: /var/run/postgresql}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: data-copy}
    - {name: run, emptyDir: {sizeLimit: 8Mi}}
    - {name: tmp, emptyDir: {sizeLimit: 32Mi}}
YAML
echo '## step 11d: the copy holds the marker row'
run <<'CMD'
kubectl apply -f copy-pod.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/postgres-copy --timeout=240s
wait_for 'kubectl -n "$NS" exec postgres-copy -- pg_isready -U app -d app' 24
echo "expected: $MARK"
marker postgres-copy
kubectl -n "$NS" get pvc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase
CMD

echo '## step 12: footprint of the second cluster and the store'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
cat /proc/pressure/memory
awk '{n=$2+0; if ($2 ~ /GiB/) n*=1024; else if ($2 ~ /KiB|kB/) n/=1024; if (n>m[$1]) m[$1]=n} END {for (k in m) printf "peak %s %.0f MiB\n", k, m[k]}' mem.log | sort
CMD
echo '## step 13: cleanup runs on exit: both clusters, the store and the temporary directory'
