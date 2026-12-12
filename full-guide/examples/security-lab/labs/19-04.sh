#!/usr/bin/env bash
# Chapter 19.04: node maintenance, failure and replacement. Tier A (kind).
#
# What it shows, in order. (1) The eviction API called directly: a Pod eviction
# answered 201, then 429 with its body once the PodDisruptionBudget has nothing
# left, and `kubectl drain --disable-eviction`, with the budget it breaks. (2) A
# lost node: a StatefulSet Pod with a CSI volume on a worker stopped with docker
# stop, stuck Terminating with its VolumeAttachment left behind; then the
# out-of-service taint, which force-deletes the Pod and starts the detach. (3)
# Replacement: the Node, its Lease and the CertificateSigningRequests before and
# after the worker is deleted and a new one joins with a fresh identity. (4)
# kured with a harmless reboot command on two workers: the lock, the drain and
# the sentinel, not a reboot. (5) Graceful node shutdown read from the kubelet
# and tried on a kind node. The memory of the node containers is recorded twice.
#
# What it creates. Its own kind cluster, p19-04-nodes (one control-plane node and
# two workers, a third worker joined later), in its own kubeconfig file, so no
# cluster of yours is touched. It refuses to run if a cluster of that name exists
# and checks that the kubectl context starts with kind-. Namespaces p19-04-evict,
# p19-04-db and p19-04-replace are labelled restricted, with the section 1
# baseline and a default-deny NetworkPolicy. Two need more, each labelled for
# exactly that: p19-04-csi is privileged because the csi-driver-host-path plugin
# bind-mounts under /var/lib/kubelet with bidirectional propagation, and
# p19-04-kured because kured runs privileged with hostPID to enter the host mount
# namespace and reads the sentinel from a hostPath. Their audit and warn modes
# keep the cluster default (restricted), so the apply prints what restricted
# would refuse. A kind node is a container on the machine that runs kind, so the
# node faults are docker commands. The script deletes the cluster at the end.
# Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow. Never set it on a cluster whose data you need.
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the SHA-256 published beside it. Third-party images are pinned by digest. The
# kured manifest is the release's own, with its namespace changed and the
# control-plane toleration replaced by an affinity.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
# watch_until SECONDS DESCRIBE DONE: print DESCRIBE's output, with the seconds since the
# start, whenever it changes (sampled every 3 seconds), until DONE succeeds.
watch_until() { local limit=$1 desc=$2 done_=$3 t0=$SECONDS last="" cur; while :; do
  cur=$(eval "$desc" 2>&1)
  [ "$cur" != "$last" ] && { printf '[%3ds] %s\n' $((SECONDS-t0)) "$cur"; last=$cur; }
  eval "$done_" >/dev/null 2>&1 && return 0
  [ $((SECONDS-t0)) -ge "$limit" ] && return 1
  sleep 3; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p19-04-nodes
CP=$CLUSTER-control-plane W1=$CLUSTER-worker W2=$CLUSTER-worker2 W3=$CLUSTER-worker3
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
HP_PLUGIN=registry.k8s.io/sig-storage/hostpathplugin@sha256:44e2cb773c42f31ea2b6c1d736b53e96805ab03aec743d2ceea445b17b75b85c # v1.18.0
HP_REGISTRAR=registry.k8s.io/sig-storage/csi-node-driver-registrar@sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0 # v2.18.0
HP_ATTACHER=registry.k8s.io/sig-storage/csi-attacher@sha256:d1a26170efed45491074ca4545c81844eee2b9043fb885ac01fb4aed6f8b72d2 # v4.13.0
HP_PROVISIONER=registry.k8s.io/sig-storage/csi-provisioner@sha256:6ebe60fd8ed67a7f8a90d34402e9e706b274e53612d6fa5fbb8285728db622e2 # v6.4.0
KURED=ghcr.io/kubereboot/kured@sha256:8dfd3c2e889337595731d801afc5c031b545876a29427897b3f711d2983f30c4 # 1.23.0
NSE=p19-04-evict NSD=p19-04-db NSC=p19-04-csi NSK=p19-04-kured NSR=p19-04-replace

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export CP W1 W2 W3 BUSYBOX NSE NSD NSC NSK NSR
have_cluster=0 proxy_pid=""
cleanup() {
  [ -n "$proxy_pid" ] && kill "$proxy_pid" 2>/dev/null
  if [ "$have_cluster" = 1 ]; then
    kind delete cluster --name "$CLUSTER" >/dev/null 2>&1   # also removes the joined worker: it carries kind's label
    docker rm -f "$W3" >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac

# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
get() { # NAME URL PINNED_SHA256 PUBLISHED_URL DEST
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
each <<'CMD'
kind version; kubectl version --client | head -1
CMD

echo '## step 2: a kind cluster of its own: one control plane and two workers'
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
kubectl get nodes
CMD


# A restricted namespace with a default-deny NetworkPolicy, for the lab's own workloads.
mkns() { # NAME
  cat <<YAML | kubectl apply -f - 2>&1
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
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $1}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
YAML
}
# mkdeploy NS NAME REPLICAS [POD_SPEC_LINES]: a complete Deployment with the section 1 baseline and
# its ServiceAccount. A Pod is Ready 8 seconds after it starts. POD_SPEC_LINES go into the Pod spec.
mkdeploy() {
  printf 'apiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: %s}\nautomountServiceAccountToken: false\n---\n' "$2" "$1"
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $2, namespace: $1}
spec:
  replicas: $3
  selector: {matchLabels: {app: $2}}
  template:
    metadata: {labels: {app: $2}}
    spec:
      serviceAccountName: $2
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
$(printf '%s\n' "${4:-}" | sed 's/^/      /')
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sh", "-c", "sleep 8; touch /tmp/ready; sleep 3600"]
          readinessProbe: {exec: {command: ["cat", "/tmp/ready"]}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 16Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
footprint() { # the memory of the node containers and of the host
  each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster=p19-04-nodes)
cat /proc/pressure/memory
CMD
}

############################################################################
echo '## part 1: the eviction API, called directly'
echo "## step 3: three Pods of one Deployment on $W2 and a PodDisruptionBudget that allows one disruption"
mkns $NSE
{ mkdeploy $NSE web 3 "nodeSelector: {kubernetes.io/hostname: $W2}"; cat <<YAML
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web, namespace: $NSE}
spec: {minAvailable: 2, selector: {matchLabels: {app: web}}}
YAML
} >web.yaml
each <<'CMD'
kubectl apply -f web.yaml
kubectl -n p19-04-evict rollout status deploy/web --timeout=180s
kubectl -n p19-04-evict get pdb web
CMD

kubectl proxy --port=0 >proxy.log 2>&1 &
proxy_pid=$!
wait_until 20 grep -q 'Starting to serve' proxy.log
PROXY=$(sed -n 's/.*Starting to serve on //p' proxy.log | head -1)
# evict NS POD: POST an Eviction and print the HTTP status code and the body.
evict() {
  printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$2" "$1" >evict.json
  local code
  code=$(curl -s -o evict.out -w '%{http_code}' -H 'Content-Type: application/json' -X POST "http://$PROXY/api/v1/namespaces/$1/pods/$2/eviction" -d @evict.json)
  echo "HTTP $code"; cat evict.out; echo
}
P1=$(kubectl -n $NSE get pods -l app=web -o jsonpath='{.items[0].metadata.name}')
P2=$(kubectl -n $NSE get pods -l app=web -o jsonpath='{.items[1].metadata.name}')

echo '## step 4: two evictions in a row, straight at the API; the budget has one disruption to give'
each <<'CMD'
evict p19-04-evict "$P1"
evict p19-04-evict "$P2"
kubectl -n p19-04-evict get pdb web
CMD
wait_until 120 kubectl -n $NSE rollout status deploy/web --timeout=5s

echo "## step 5 (deliberate): drain $W2 with eviction while the budget has nothing to give"
each <<'CMD'
kubectl drain p19-04-nodes-worker2 --ignore-daemonsets --delete-emptydir-data --timeout=20s 2>&1 | grep -v '^evicting pod' | tail -3
CMD
echo "## step 6 (deliberate): the last resort, --disable-eviction: Pods are deleted, the budget is not asked"
each <<'CMD'
kubectl -n p19-04-evict get pdb web -o custom-columns=NAME:.metadata.name,MIN-AVAILABLE:.spec.minAvailable,HEALTHY:.status.currentHealthy,ALLOWED:.status.disruptionsAllowed
kubectl drain p19-04-nodes-worker2 --ignore-daemonsets --delete-emptydir-data --disable-eviction --timeout=60s 2>&1 | tail -2
sleep 3; kubectl -n p19-04-evict get pdb web -o custom-columns=NAME:.metadata.name,MIN-AVAILABLE:.spec.minAvailable,HEALTHY:.status.currentHealthy,ALLOWED:.status.disruptionsAllowed
kubectl -n p19-04-evict get pods -l app=web -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
CMD
kubectl uncordon "$W2" >/dev/null 2>&1
kubectl delete ns $NSE --wait=false >/dev/null 2>&1

############################################################################
echo '## part 2: a lost node with a CSI volume'
echo "## step 7: install the csi-driver-host-path plugin on $W1 (cordon $W2 for the install, then uncordon)"
cat >csi.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: p19-04-csi
  labels:
    # Privileged, for exactly this: the plugin bind-mounts under /var/lib/kubelet with
    # Bidirectional propagation, which needs a privileged container.
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
YAML
cat >>csi.yaml <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: csi-hostpathplugin, namespace: $NSC}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-04-csi-hostpathplugin}
rules:
  - {apiGroups: [""], resources: [persistentvolumes], verbs: [get, list, watch, create, patch, delete]}
  - {apiGroups: [""], resources: [persistentvolumeclaims], verbs: [get, list, watch, update]}
  - {apiGroups: [storage.k8s.io], resources: [storageclasses, csinodes], verbs: [get, list, watch]}
  - {apiGroups: [""], resources: [events], verbs: [list, watch, create, update, patch]}
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, watch]}
  - {apiGroups: [storage.k8s.io], resources: [volumeattachments], verbs: [get, list, watch, patch]}
  - {apiGroups: [storage.k8s.io], resources: [volumeattachments/status], verbs: [patch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-04-csi-hostpathplugin}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p19-04-csi-hostpathplugin}
subjects: [{kind: ServiceAccount, name: csi-hostpathplugin, namespace: $NSC}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: csi-hostpathplugin, namespace: $NSC}
rules:
  - {apiGroups: [coordination.k8s.io], resources: [leases], verbs: [get, watch, list, delete, update, create]}
  - {apiGroups: [storage.k8s.io], resources: [csistoragecapacities], verbs: [get, list, watch, create, update, patch, delete]}
  - {apiGroups: [""], resources: [pods], verbs: [get]}
  - {apiGroups: [apps], resources: [replicasets], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: csi-hostpathplugin, namespace: $NSC}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: csi-hostpathplugin}
subjects: [{kind: ServiceAccount, name: csi-hostpathplugin, namespace: $NSC}]
---
# The CSIDriver of csi-driver-host-path v1.19.0 (deploy/kubernetes-1.35), unchanged. It sets
# no attachRequired, so the API default (true) applies.
apiVersion: storage.k8s.io/v1
kind: CSIDriver
metadata: {name: hostpath.csi.k8s.io}
spec: {volumeLifecycleModes: [Persistent, Ephemeral], podInfoOnMount: true, fsGroupPolicy: File}
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: p19-04-hostpath}
provisioner: hostpath.csi.k8s.io
volumeBindingMode: Immediate
reclaimPolicy: Delete
---
# One replica holding the plugin and the attacher, provisioner and registrar sidecars, as the
# upstream deployment does. --enable-attach makes the driver advertise attach, so the attacher
# puts a finalizer on each VolumeAttachment. Only the plugin container is privileged.
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: csi-hostpathplugin, namespace: $NSC}
spec:
  serviceName: csi-hostpathplugin
  replicas: 1
  selector: {matchLabels: {app: csi-hostpathplugin}}
  template:
    metadata: {labels: {app: csi-hostpathplugin}}
    spec:
      serviceAccountName: csi-hostpathplugin
      automountServiceAccountToken: true   # the sidecars call the API
      securityContext: {seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: hostpath
          image: $HP_PLUGIN
          args: ["--drivername=hostpath.csi.k8s.io", "--v=4", "--enable-attach", "--endpoint=\$(CSI_ENDPOINT)", "--nodeid=\$(KUBE_NODE_NAME)"]
          env:
            - {name: CSI_ENDPOINT, value: "unix:///csi/csi.sock"}
            - {name: KUBE_NODE_NAME, valueFrom: {fieldRef: {fieldPath: spec.nodeName}}}
          securityContext: {privileged: true}
          resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
            - {name: mountpoint-dir, mountPath: /var/lib/kubelet/pods, mountPropagation: Bidirectional}
            - {name: plugins-dir, mountPath: /var/lib/kubelet/plugins, mountPropagation: Bidirectional}
            - {name: csi-data-dir, mountPath: /csi-data-dir}
        - name: node-driver-registrar
          image: $HP_REGISTRAR
          args: ["--v=4", "--csi-address=/csi/csi.sock", "--kubelet-registration-path=/var/lib/kubelet/plugins/csi-hostpath/csi.sock"]
          securityContext: &sidecar {runAsUser: 0, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: &small {requests: {cpu: 5m, memory: 16Mi}, limits: {memory: 64Mi}}
          volumeMounts: [{name: socket-dir, mountPath: /csi}, {name: registration-dir, mountPath: /registration}]
        - name: csi-attacher
          image: $HP_ATTACHER
          args: ["--v=4", "--csi-address=/csi/csi.sock"]
          securityContext: *sidecar
          resources: *small
          volumeMounts: [{name: socket-dir, mountPath: /csi}]
        - name: csi-provisioner
          image: $HP_PROVISIONER
          args: ["-v=4", "--csi-address=/csi/csi.sock", "--feature-gates=Topology=true"]
          securityContext: *sidecar
          resources: *small
          volumeMounts: [{name: socket-dir, mountPath: /csi}]
      volumes:
        - {name: socket-dir, hostPath: {path: /var/lib/kubelet/plugins/csi-hostpath, type: DirectoryOrCreate}}
        - {name: mountpoint-dir, hostPath: {path: /var/lib/kubelet/pods, type: DirectoryOrCreate}}
        - {name: registration-dir, hostPath: {path: /var/lib/kubelet/plugins_registry, type: Directory}}
        - {name: plugins-dir, hostPath: {path: /var/lib/kubelet/plugins, type: Directory}}
        - {name: csi-data-dir, hostPath: {path: /var/lib/csi-hostpath-data/, type: DirectoryOrCreate}}
YAML
kubectl cordon "$W2" >/dev/null 2>&1
each <<'CMD'
kubectl apply -f csi.yaml
kubectl -n p19-04-csi rollout status sts/csi-hostpathplugin --timeout=240s
CMD
kubectl uncordon "$W2" >/dev/null 2>&1
wait_until 60 kubectl get csinode "$W1" -o jsonpath='{.spec.drivers[0].name}'
each <<'CMD'
kubectl -n p19-04-csi get pod csi-hostpathplugin-0 -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,NODE:.spec.nodeName
kubectl get csidriver hostpath.csi.k8s.io -o jsonpath='attachRequired={.spec.attachRequired}{"\n"}'
kubectl get csinode -o custom-columns=NODE:.metadata.name,DRIVERS:.spec.drivers[*].name
CMD

echo "## step 8: a StatefulSet Pod with a 64Mi volume of that driver, and the VolumeAttachment that holds it"
mkns $NSD >/dev/null
cat >db.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: p19-04-db, namespace: $NSD}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db, namespace: $NSD}
spec:
  serviceName: db
  replicas: 1
  selector: {matchLabels: {app: db}}
  template:
    metadata: {labels: {app: db}}
    spec:
      serviceAccountName: p19-04-db
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      # Shorter than the 300 second default, so the Pod reaches Terminating soon after
      # its node is lost; 08.03 explains these two tolerations.
      tolerations:
        - {key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
        - {key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sh", "-c", "echo started \$(hostname) >> /data/boot.log; while true; do sleep 30; done"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 16Mi}}
          volumeMounts: [{name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: p19-04-hostpath
        resources: {requests: {storage: 64Mi}}
YAML
each <<'CMD'
kubectl apply -f db.yaml
kubectl -n p19-04-db rollout status sts/db --timeout=180s
kubectl -n p19-04-db get pod db-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl get pv -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,NODE-AFFINITY:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]
kubectl get volumeattachment -o custom-columns=ATTACHER:.spec.attacher,NODE:.spec.nodeName,ATTACHED:.status.attached,FINALIZERS:.metadata.finalizers
kubectl -n p19-04-db exec db-0 -- cat /data/boot.log
CMD
echo '## step 9: the footprint with the plugin and the database running'
footprint

echo "## step 10: mark $W1 the way an administrator does (a label and a taint), then lose it"
each <<'CMD'
kubectl label node p19-04-nodes-worker p19-04/pool=blue
kubectl taint node p19-04-nodes-worker p19-04/maintenance=soon:PreferNoSchedule
CMD
echo "## step 11 (deliberate): docker stop on the worker that holds db-0 and the CSI plugin"
t_stop=$SECONDS
each <<'CMD'
docker stop "$W1"
CMD
watch_until 240 "kubectl get node $W1 --no-headers | awk '{print \$2}'; kubectl -n $NSD get pod db-0 --no-headers | awk '{print \"db-0\", \$2, \$3}'" "kubectl -n $NSD get pod db-0 --no-headers | grep -q Terminating"
echo "the Pod reached Terminating $((SECONDS-t_stop)) seconds after the stop"
echo
echo "## step 12: twenty seconds on: the Pod is Terminating, the StatefulSet makes no replacement, the attachment is still there"
sleep 20
run <<'CMD'
kubectl get node "$W1"
kubectl -n p19-04-db get pod db-0
kubectl -n p19-04-db get pod db-0 -o jsonpath='deletionTimestamp={.metadata.deletionTimestamp} node={.spec.nodeName}{"\n"}'
kubectl -n p19-04-db get sts db
kubectl get volumeattachment -o custom-columns=NODE:.spec.nodeName,ATTACHED:.status.attached,DELETION:.metadata.deletionTimestamp,FINALIZERS:.metadata.finalizers
docker exec "$CP" grep -E -e '- --(controllers|node-monitor|attach-detach|disable-force-detach)' /etc/kubernetes/manifests/kube-controller-manager.yaml || echo "no attach/detach flag is set, so the defaults apply (6 minutes before a force detach)"
CMD

echo '## step 13: the out-of-service taint, after checking the node is down (it is: docker stop)'
t_taint=$SECONDS
each <<'CMD'
docker inspect -f '{{.State.Status}}' "$W1"
kubectl taint node "$W1" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
CMD
watch_until 60 "kubectl -n $NSD get pod db-0 --no-headers 2>&1 | awk '{print \$1, \$2, \$3}'; kubectl get volumeattachment --no-headers -o custom-columns=NODE:.spec.nodeName,DELETION:.metadata.deletionTimestamp,FINALIZERS:.metadata.finalizers 2>&1; kubectl -n $NSC get pod csi-hostpathplugin-0 --no-headers 2>&1 | awk '{print \$1, \$2, \$3}'" "[ \$(kubectl get volumeattachment --no-headers 2>/dev/null | wc -l) = 0 ]"
echo "the attachment was $(kubectl get volumeattachment --no-headers 2>/dev/null | grep -q . && echo still there || echo gone) $((SECONDS-t_taint)) seconds after the taint"
echo
if kubectl get volumeattachment --no-headers 2>/dev/null | grep -q .; then
  echo '## step 13b: the attachment is still there; the new attacher asks this driver to detach from a node it does not know'
  each <<'CMD'
kubectl -n p19-04-csi logs csi-hostpathplugin-0 -c csi-attacher --tail=-1 | grep -m1 -E 'does not match to expected Node ID' | cut -c1-300
CMD
  echo '## step 13c (deliberate): remove the finalizer by hand, which is safe here only because the volume and its node are gone'
  each <<'CMD'
kubectl get volumeattachment -o name | xargs -r -I{} kubectl patch {} --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl get volumeattachment
CMD
fi
echo '## step 14: where the replacement Pod stands, and why'
sleep 10
run <<'CMD'
kubectl -n p19-04-db get pod db-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n p19-04-db get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message | tail -1
kubectl -n p19-04-csi get pod csi-hostpathplugin-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD

############################################################################
echo '## part 3: replace the worker'
echo "## step 15: what $W1 is, before it goes: its UID, its Lease and the CertificateSigningRequests"
csrs() { kubectl get csr --no-headers -o custom-columns=REQUESTOR:.spec.username,CONDITION:.status.conditions[*].type | sed 's/system:bootstrap:[a-z0-9]*/system:bootstrap:<id>/' | sort | uniq -c; }
run <<'CMD'
kubectl get node "$W1" -o jsonpath='uid={.metadata.uid}{"\n"}label p19-04/pool={.metadata.labels.p19-04/pool}{"\n"}taints: {.spec.taints[*].key}{"\n"}'
kubectl -n kube-node-lease get lease "$W1" -o jsonpath='owner={.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}{"\n"}'
csrs
CMD
OLD_UID=$(kubectl get node "$W1" -o jsonpath='{.metadata.uid}')
echo "## step 16: delete the Node object and the container"
each <<'CMD'
kubectl delete node "$W1"
docker rm -f "$W1"
CMD
wait_until 60 sh -c "! kubectl -n kube-node-lease get lease $W1"
run <<'CMD'
kubectl get nodes
kubectl -n kube-node-lease get lease
csrs
CMD

echo "## step 17: a new worker, $W3, joined the way kind joins one: a node container, then kubeadm join"
JOIN=$(docker exec "$CP" kubeadm token create --ttl 15m --print-join-command 2>/dev/null)
echo '$ docker run -d --privileged --name p19-04-nodes-worker3 --hostname p19-04-nodes-worker3 --network kind --label io.x-k8s.kind.cluster=p19-04-nodes ... kindest/node:v1.37.0@sha256:a1ed56cf...'
docker run -d --name "$W3" --hostname "$W3" --privileged --network kind \
  --label io.x-k8s.kind.cluster="$CLUSTER" --label io.x-k8s.kind.role=worker \
  --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
  --tmpfs /tmp --tmpfs /run --volume /var --volume /lib/modules:/lib/modules:ro \
  --restart=on-failure:1 --cgroupns=private "$NODE_IMAGE" >/dev/null 2>&1
wait_until 90 docker exec "$W3" crictl info
echo '$ docker exec p19-04-nodes-worker3 kubeadm join <control-plane>:6443 --token <redacted> --discovery-token-ca-cert-hash <hash> --ignore-preflight-errors=all'
docker exec "$W3" $JOIN --ignore-preflight-errors=all --cri-socket=unix:///run/containerd/containerd.sock 2>&1 | grep -E 'This node has joined|^error'
echo
wait_until 120 kubectl wait --for=condition=Ready "node/$W3" --timeout=5s
wait_until 60 sh -c "[ -z \"\$(kubectl get node $W3 -o jsonpath='{.spec.taints[*].key}')\" ]"
echo "## step 18: the new Node has a new UID, a new Lease and a new request, and none of the old label or taint"
run <<'CMD'
kubectl get nodes
kubectl get node "$W3" -o jsonpath='label p19-04/pool={.metadata.labels.p19-04/pool}{"\n"}taints: {.spec.taints[*].key}{"\n"}'
kubectl -n kube-node-lease get lease
csrs
CMD
NEW_UID=$(kubectl get node "$W3" -o jsonpath='{.metadata.uid}')
check "the new Node has a different UID" test -n "$NEW_UID" -a "$NEW_UID" != "$OLD_UID"

echo "## step 19 (deliberate): a Deployment that selects the old pool label stays Pending on the new node"
mkns $NSR >/dev/null
mkdeploy $NSR probe 1 "nodeSelector: {p19-04/pool: blue}" >probe.yaml
kubectl apply -f probe.yaml >/dev/null 2>&1
sleep 8
run <<'CMD'
kubectl -n p19-04-replace get pod -l app=probe -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n p19-04-replace get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message | tail -1
CMD
echo "## step 20: the administrator's step, again: label the new node, and the Pod lands on it"
each <<'CMD'
kubectl label node p19-04-nodes-worker3 p19-04/pool=blue
CMD
wait_until 90 kubectl -n $NSR wait --for=condition=Ready pod -l app=probe --timeout=5s
each <<'CMD'
kubectl -n p19-04-replace get pod -l app=probe -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD

############################################################################
echo '## part 4: reboot coordination with kured and a harmless reboot command'
echo "## step 21: clear the earlier Pods, spread two Pods over $W2 and $W3, and install kured on both"
kubectl delete ns $NSD --wait=false >/dev/null 2>&1
wait_until 90 sh -c "[ \$(kubectl get pv --no-headers 2>/dev/null | wc -l) = 0 ]"
kubectl delete sts -n $NSC csi-hostpathplugin --wait=false >/dev/null 2>&1
mkdeploy $NSR spread 2 'topologySpreadConstraints: [{maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: ScheduleAnyway, labelSelector: {matchLabels: {app: spread}}}]' | kubectl apply -f - >/dev/null 2>&1
cat >kured.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: p19-04-kured
  labels:
    # Privileged, for exactly this: privileged: true and hostPID: true, to run the reboot
    # command in the host mount namespace, and a hostPath for the sentinel.
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: kured, namespace: $NSK}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-04-kured}
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, patch]}
  - {apiGroups: [""], resources: [pods], verbs: [list, delete, get]}
  - {apiGroups: [apps], resources: [daemonsets], verbs: [get]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-04-kured}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p19-04-kured}
subjects: [{kind: ServiceAccount, name: kured, namespace: $NSK}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: kured, namespace: $NSK}
rules: [{apiGroups: [apps], resources: [daemonsets], resourceNames: [kured], verbs: [update]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: kured, namespace: $NSK}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: kured}
subjects: [{kind: ServiceAccount, name: kured, namespace: $NSK}]
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: kured, namespace: $NSK}
spec:
  selector: {matchLabels: {name: kured}}
  updateStrategy: {type: RollingUpdate}
  template:
    metadata: {labels: {name: kured}}
    spec:
      serviceAccountName: kured
      hostPID: true
      securityContext: {seccompProfile: {type: RuntimeDefault}}
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms: [{matchExpressions: [{key: node-role.kubernetes.io/control-plane, operator: DoesNotExist}]}]
      volumes: [{name: sentinel, hostPath: {path: /var/run, type: Directory}}]
      containers:
        - name: kured
          image: $KURED
          securityContext: {privileged: true, readOnlyRootFilesystem: true}
          resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
          env: [{name: KURED_NODE_ID, valueFrom: {fieldRef: {fieldPath: spec.nodeName}}}]
          volumeMounts: [{name: sentinel, mountPath: /sentinel, readOnly: true}]
          command:
            - /usr/bin/kured
            - --ds-namespace=$NSK
            - --period=10s
            - --annotate-nodes=true
            - --reboot-sentinel=/sentinel/reboot-required
            # Harmless: what a reboot would leave behind (no sentinel), plus a marker file.
            - --reboot-command=/bin/sh -c "rm -f /var/run/reboot-required; date -u > /var/run/p19-04-fake-reboot"
YAML
each <<'CMD'
kubectl apply -f kured.yaml
kubectl -n p19-04-kured rollout status ds/kured --timeout=180s
kubectl -n p19-04-replace rollout status deploy/spread --timeout=120s
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD

echo "## step 22: raise the sentinel on both nodes at once; one kured takes the lock, the other waits"
each <<'CMD'
docker exec "$W2" touch /var/run/reboot-required
docker exec "$W3" touch /var/run/reboot-required
CMD
lockjson() { kubectl -n $NSK get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}' 2>/dev/null; }
wait_until 120 sh -c "[ -n \"\$(kubectl -n $NSK get ds kured -o jsonpath='{.metadata.annotations.weave\\.works/kured-node-lock}')\" ]"
H1=$(lockjson | sed -n 's/.*"nodeID":"\([^"]*\)".*/\1/p')
O1=$([ "$H1" = "$W2" ] && echo "$W3" || echo "$W2")
export H1 O1
echo "first lock holder: $H1"
wait_until 120 docker exec "$H1" test -f /var/run/p19-04-fake-reboot
wait_until 60 sh -c "kubectl -n $NSK logs -l name=kured --tail=-1 | grep -q 'Lock already held'"
run <<'CMD'
kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl get nodes
kubectl get node "$H1" -o jsonpath='{.metadata.annotations}{"\n"}'
docker exec "$H1" sh -c 'cat /var/run/p19-04-fake-reboot; ls /var/run/reboot-required'
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD
echo "## step 23: what each kured says"
each <<'CMD'
kubectl -n p19-04-kured logs -l name=kured --prefix --tail=-1 | grep -E 'Reboot required|Lock already held|Triggering reboot|Invoking command|Waiting for reboot|Draining' | sed 's/time="[^"]*" //' | sort -u | cut -c1-230
CMD

echo "## step 24: the command cleared the sentinel and kured waits for a reboot; restart it (delete its Pod), as a real reboot would"
finish() { # NODE: delete kured's Pod on NODE; wait until the node is schedulable and NODE no longer holds the lock
  kubectl -n $NSK delete pod -l name=kured --field-selector spec.nodeName="$1" --wait=false
  wait_until 150 sh -c "[ \"\$(kubectl get node $1 -o jsonpath='{.spec.unschedulable}')\" != true ] && ! kubectl -n $NSK get ds kured -o jsonpath='{.metadata.annotations.weave\\.works/kured-node-lock}' | grep -q $1"
}
t_fin=$SECONDS
run <<'CMD'
finish "$H1"
kubectl get nodes
CMD
echo "the first node was back after $((SECONDS-t_fin)) seconds"
echo
echo "## step 25: the lock passes to the other node, which drains and takes its turn"
wait_until 120 sh -c "kubectl -n $NSK get ds kured -o jsonpath='{.metadata.annotations.weave\\.works/kured-node-lock}' | grep -q $O1"
wait_until 60 docker exec "$O1" test -f /var/run/p19-04-fake-reboot
run <<'CMD'
kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl get nodes
finish "$O1"
kubectl get nodes
kubectl -n p19-04-kured get ds kured -o jsonpath='lock={.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD

############################################################################
echo '## part 5: graceful node shutdown, read from the kubelet'
echo "## step 26: the shutdown settings a kubelet runs with by default, from its /configz endpoint"
each <<'CMD'
kubectl get --raw "/api/v1/nodes/$W2/proxy/configz" | tr ',' '\n' | grep -E 'shutdownGracePeriod'
CMD
echo "## step 27 (deliberate): set shutdownGracePeriod on $W3; a kind node has no D-Bus socket to raise the inhibitor lock"
each <<'CMD'
docker exec "$W3" sh -c "printf 'shutdownGracePeriod: 30s\nshutdownGracePeriodCriticalPods: 10s\n' >> /var/lib/kubelet/config.yaml && systemctl restart kubelet"
CMD
sleep 15
run <<'CMD'
kubectl get node "$W3"
kubectl get --raw "/api/v1/nodes/$W3/proxy/configz" | tr ',' '\n' | grep -E 'shutdownGracePeriod'
docker exec "$W3" journalctl -u kubelet --no-pager | grep -E -m2 'Creating node shutdown manager|Failed to start node shutdown manager' | sed 's/^.*\] "/"/' | cut -c1-200
CMD

echo '## step 28: the footprint at the end, with kured running and the third worker in place of the first'
footprint
echo "## step 29: every check"
echo "checks failed: $FAILS"
exit 0
