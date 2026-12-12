#!/usr/bin/env bash
# Chapter 19.07: upgrades you run: kubeadm, certificates, skew and removed APIs.
# Tier A (kind).
#
# What it shows. Part 1 needs no cluster: pluto 5.24.7, kubent 0.7.3 and
# kubectl-convert v1.37.2 read a folder of manifests that hold APIs removed
# from Kubernetes, and the script records what each tool finds and misses.
# Part 2 builds a kind cluster at v1.36.4 (one control plane, one worker), reads
# its versions and the skew they allow, checks and renews the kubeadm
# certificates, takes an etcd snapshot, and finds a deprecated API in use through
# the API server's own metric. Part 3 upgrades that cluster to v1.37.4 the way
# kubeadm documents it: kubeadm and kubelet v1.37.4 are downloaded from dl.k8s.io,
# checked against the published SHA-256 and copied into the nodes with docker cp,
# then kubeadm upgrade plan, diff and apply on the control plane, and drain,
# kubeadm upgrade node, a kubelet swap and uncordon on each node, with the
# versions printed at every step. It records which certificates the upgrade
# renewed and which it did not, which feature gates changed, and that the beta
# API the cluster served is gone.
#
# What it creates. Its own kind cluster, p19-07-upgrade, in its own kubeconfig
# file, so no cluster of yours is touched. It refuses to run if a cluster of that
# name exists, and it checks that the kubectl context starts with kind-. In the
# cluster it creates one namespace, p19-07-app, labelled restricted, with a
# ServiceAccount, a default-deny NetworkPolicy and one Deployment that carries
# the section 1 baseline. It deletes the cluster at the end. A kind node is a
# container on the machine that runs kind, so the node work is docker exec and
# docker cp into that container, which is why a remote Docker engine is refused.
# Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/. The API server serves two beta API versions that
# are off by default (runtimeConfig), so the upgrade has something to remove.
#
# kind only. A kind node has no kernel config file to read, so kubeadm's
# SystemVerification preflight check fails there: upgrade apply and upgrade node
# are run with --ignore-preflight-errors=SystemVerification. On a real node do not
# ignore it. The kubelet and kubeadm binaries are replaced by docker cp, where
# a real node uses its package manager.
#
# Tools. kind, kubectl, kubectl-convert, kubeadm, kubelet and pluto are downloaded
# here at a pinned release and checked against the SHA-256 the project publishes
# beside it. kubent publishes no checksum, so its pin is this script's own, and
# the output says so. openssl, curl, jq and docker are taken from the machine.
#
# The steps that fail on purpose are labelled "deliberate".
set +e
export LC_ALL=C

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 PLUTO_V=5.24.7 KUBENT_V=0.7.3
FROM_V=v1.36.4 TO_V=v1.37.4
CLUSTER=p19-07-upgrade
NS=p19-07-app
CP=$CLUSTER-control-plane
WK=$CLUSTER-worker
NODE_IMAGE=kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in openssl curl jq; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies legacy
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export CP WK NS
have_cluster=0
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
SAMPLER=
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac

# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release (kubent publishes none: its pin is this script's).
# The script also compares the download with the published file where there is one.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 CONVERT_SHA=f4aa33d6dac624ce79979c9ab085bb9c07173455ba0c2b1e15d9330b141f36a9 KUBENT_SHA=ac96ace138f18a864a6b5bd64643cecbab2887f868da35853812cfdecd307b6d ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 CONVERT_SHA=ace7710e25749a275e742dbdfb0bc510f0c2cdf2d5a207556063c4ecfee561b2 KUBENT_SHA=f6f669e19414b6ea3201103791d5c0965ad5c6f20cd6efbd5265d08d7bf6e478 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 CONVERT_SHA=e06de6e3945020ab760f55c533d8b1f20c0f890dc03560e5fda31a02934056e2 KUBENT_SHA=23d5ae5b7ecb46e870be555d87f1a7792a8d170a8fe488da63a5a31fcca5b176 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 CONVERT_SHA=ffb42767294817b093a8c4ab18785a55f653a615e2a05cf46f71fdd730db9830 KUBENT_SHA=e6682a9595ee2767f0dd633c61006ccc2492e641ed64146d17aca671578e9e48 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# pluto's checksums.txt lists each archive; the pin is the line for this platform.
case "$os-$arch" in
  linux-amd64)  PLUTO_SHA=32893d46f2af9de39c124e09be8ab64bfbe36479c672fd4528b304907e7df7cb ;;
  linux-arm64)  PLUTO_SHA=339a176929daf16db03be4fe0a397b3dd52984bbc29bfaac89bb295199462a4c ;;
  darwin-arm64) PLUTO_SHA=33b1d8742c948d54c1168bdec72792bd24372850f19a20ceb653a02d47a2bb7b ;;
  darwin-amd64) PLUTO_SHA=cf3d98a01f62d20078bf3b3ef8f82e91acc979692daa5ec0067e40dc68fab417 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file. PUBLISHED_URL may be
# "-" (no published file), "URL" (a file holding only the digest) or "URL#FILE"
# (a checksums file: the line for FILE).
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  case "$4" in
    -) [ "$got" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin (the project publishes no checksum, so the pin is ours)" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
       return 0 ;;
    *'#'*) pub=$(curl -fsSL "${4%%#*}" | awk -v f="${4##*#}" '$2 == f {print $1}') ;;
    *) pub=$(curl -fsSL "$4" | cut -d' ' -f1) ;;
  esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the host tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "kubectl-convert $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl-convert" "$CONVERT_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl-convert.sha256" bin/kubectl-convert || exit 2
get "pluto $PLUTO_V" "https://github.com/FairwindsOps/pluto/releases/download/v$PLUTO_V/pluto_${PLUTO_V}_${os}_$arch.tar.gz" "$PLUTO_SHA" "https://github.com/FairwindsOps/pluto/releases/download/v$PLUTO_V/checksums.txt#pluto_${PLUTO_V}_${os}_$arch.tar.gz" pluto.tgz || exit 2
get "kubent $KUBENT_V" "https://github.com/doitintl/kube-no-trouble/releases/download/$KUBENT_V/kubent-$KUBENT_V-$os-$arch.tar.gz" "$KUBENT_SHA" - kubent.tgz || exit 2
tar -xzf pluto.tgz -C bin pluto && tar -xzf kubent.tgz -C bin kubent
chmod +x bin/kind bin/kubectl bin/kubectl-convert bin/pluto bin/kubent
echo
each <<'CMD'
kind version; kubectl version --client | head -1; kubectl-convert --help | head -1; pluto version; kubent --version 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | cut -c8-
CMD

echo '## part 1: removed APIs found in files, no cluster'
echo '## step 2: four manifests that use APIs Kubernetes no longer serves, and one that is current'
cat >legacy/cronjob.yaml <<YAML
apiVersion: batch/v1beta1
kind: CronJob
metadata: {name: nightly, namespace: p19-07-legacy}
spec:
  schedule: "0 3 * * *"
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          containers:
            - {name: job, image: $BUSYBOX, command: ["true"]}
YAML
cat >legacy/hpa.yaml <<'YAML'
apiVersion: autoscaling/v2beta2
kind: HorizontalPodAutoscaler
metadata: {name: web, namespace: p19-07-legacy}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 1
  maxReplicas: 3
  metrics:
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 80}}
YAML
cat >legacy/flowschema.yaml <<'YAML'
apiVersion: flowcontrol.apiserver.k8s.io/v1beta3
kind: FlowSchema
metadata: {name: batch-tenants}
spec:
  priorityLevelConfiguration: {name: workload-low}
  matchingPrecedence: 5000
  rules:
    - subjects: [{kind: Group, group: {name: batch-tenants}}]
      resourceRules: [{verbs: ["list"], apiGroups: [""], resources: ["pods"]}]
YAML
cat >legacy/vac.yaml <<'YAML'
apiVersion: storage.k8s.io/v1beta1
kind: VolumeAttributesClass
metadata: {name: gold}
driverName: example.invalid
parameters: {tier: gold}
YAML
cat >legacy/current.yaml <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web-current, namespace: p19-07-legacy}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 1
  maxReplicas: 3
  metrics:
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 80}}
YAML
each <<'CMD'
grep -H '^apiVersion' legacy/*.yaml
CMD

echo '## step 3: pluto, aimed at the version we will upgrade to'
run <<'CMD'
pluto detect-files -d legacy --target-versions k8s=v1.37.0 -o wide; echo "exit=$?"
CMD

echo '## step 4: kubent on the same folder (its log goes to stderr, so it is dropped here)'
run <<'CMD'
kubent -f legacy/cronjob.yaml -f legacy/hpa.yaml -f legacy/flowschema.yaml -f legacy/vac.yaml -f legacy/current.yaml --helm3=false -c=false -t 1.37 2>/dev/null; echo "exit=$?"
CMD

echo '## step 5: kubectl-convert rewrites what its scheme still knows'
each <<'CMD'
kubectl-convert -f legacy/cronjob.yaml --output-version batch/v1 | head -n 4
kubectl-convert -f legacy/flowschema.yaml --output-version flowcontrol.apiserver.k8s.io/v1 | head -n 4
CMD
echo '## step 5b: deliberate: kubectl-convert on an API version it no longer knows'
each <<'CMD'
kubectl-convert -f legacy/hpa.yaml --output-version autoscaling/v2
CMD

echo '## part 2: the cluster at v1.36.4'
echo '## step 6: a kind cluster of its own: one control plane, one worker, a beta API switched on'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
# Two beta API versions that are off by default. Both are deprecated in v1.34 and
# no longer served from v1.37, so the upgrade has something to take away.
runtimeConfig:
  "networking.k8s.io/v1beta1": "true"
  "storage.k8s.io/v1beta1": "true"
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
# Sample the two node containers' memory every 10 seconds, for the peak.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$CP" "$WK" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else if (v ~ /kB$/) {sub(/kB/,"",v); v/=1024} else sub(/MiB/,"",v); s+=v} END {if (NR) printf "%d\n", s}'; sleep 10; done ) >"$work/mem.log" &
SAMPLER=$!
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
node_arch=$(docker exec "$CP" dpkg --print-architecture)

echo '## step 7: the versions: client, server, kubelets, kubeadm, the runtime and the control-plane images'
each <<'CMD'
kubectl version
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
docker exec "$CP" kubeadm version -o short
docker exec "$CP" kubelet --version
docker exec "$CP" containerd --version
kubectl -n kube-system get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
CMD

echo '## step 8: the skew policy, applied to these numbers'
srv=$(kubectl version -o json | jq -r .serverVersion.minor | tr -dc 0-9)
cli=$(kubectl version -o json | jq -r .clientVersion.minor | tr -dc 0-9)
kub=$(kubectl get node "$WK" -o jsonpath='{.status.nodeInfo.kubeletVersion}' | cut -d. -f2)
echo "kube-apiserver minor $srv, kubectl minor $cli, kubelet minor $kub, kubeadm minor $(docker exec "$CP" kubeadm version -o short | cut -d. -f2)"
echo "kubectl may differ from the API server by one minor: difference is $((cli-srv))"
echo "a kubelet may be up to three minors older than the API server and never newer: difference is $((srv-kub))"
echo

echo '## step 9: a workload in a restricted namespace, so the upgrade has something to disturb'
cat >workload.yaml <<YAML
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
  name: p19-07-app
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
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      serviceAccountName: p19-07-app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
each <<'CMD'
kubectl apply -f workload.yaml
kubectl -n "$NS" rollout status deploy/web --timeout=120s
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD

echo '## step 10: an etcd snapshot before anything changes (19.06 covers snapshots and restore in full)'
ETCD="etcd-$CP"
each <<'CMD'
kubectl -n kube-system exec "$ETCD" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key snapshot save /var/lib/etcd/pre-upgrade.db 2>&1 | tail -n 2
kubectl -n kube-system exec "$ETCD" -- etcdutl snapshot status /var/lib/etcd/pre-upgrade.db -w table
docker cp "$CP:/var/lib/etcd/pre-upgrade.db" "$work/pre-upgrade.db" && ls -l "$work/pre-upgrade.db" | awk '{print "copied off the node:", $5, "bytes"}'
CMD

echo '## step 11: the kubeadm certificates, before any renewal'
cert_line() { printf '%-26s %s\n' "$1" "$(eval "$2" | openssl x509 -noout -serial -enddate 2>/dev/null | sed -e 's/serial=.*\(........\)$/serial=...\1/' | tr '\n' ' ')"; }
conf_pem() { docker exec "$CP" grep client-certificate-data "$1" | awk '{print $2}' | openssl base64 -d -A; }
cert_table() {
  local f
  for f in apiserver apiserver-kubelet-client etcd/server front-proxy-client; do cert_line "$f" "docker exec \"\$CP\" cat /etc/kubernetes/pki/$f.crt"; done
  for f in admin super-admin controller-manager scheduler; do cert_line "$f.conf" "conf_pem /etc/kubernetes/$f.conf"; done
  cert_line "kubelet client (rotates)" "docker exec \"\$CP\" cat /var/lib/kubelet/pki/kubelet-client-current.pem"
}
# served_serial: the serial of the certificate the API server presents on the wire.
served_serial() { echo | openssl s_client -connect "${SERVER#https://}" 2>/dev/null | openssl x509 -noout -serial | sed 's/serial=.*\(........\)$/serial=...\1/'; }
run <<'CMD'
docker exec "$CP" kubeadm certs check-expiration
CMD
each <<'CMD'
docker exec "$CP" ls /var/lib/kubelet/pki
docker exec "$CP" grep client-certificate /etc/kubernetes/kubelet.conf
cert_table
served_serial
CMD

echo '## step 12: renew three certificates by hand, then see which ones the running components present without a restart'
# etcd_served: the serial of the certificate etcd presents on its client port (inside the node).
etcd_served() { docker exec "$CP" sh -c 'echo | openssl s_client -connect 127.0.0.1:2379 2>/dev/null | openssl x509 -noout -serial' | sed 's/serial=.*\(........\)$/serial=...\1/'; }
each <<'CMD'
docker exec "$CP" kubeadm certs renew apiserver
docker exec "$CP" kubeadm certs renew admin.conf
docker exec "$CP" kubeadm certs renew etcd-server
cert_table
echo "the API server presents: $(served_serial)"
echo "etcd presents:           $(etcd_served)"
CMD
echo '## step 12b: the kubeconfig kind wrote is a copy: it still holds the old admin certificate and still works until that one expires'
each <<'CMD'
echo "kubeconfig kind wrote:  $(grep client-certificate-data "$KUBECONFIG" | awk '{print $2}' | openssl base64 -d -A | openssl x509 -noout -serial | sed 's/serial=.*\(........\)$/serial=...\1/')"
echo "admin.conf on the node: $(conf_pem /etc/kubernetes/admin.conf | openssl x509 -noout -serial | sed 's/serial=.*\(........\)$/serial=...\1/')"
docker exec "$CP" cat /etc/kubernetes/admin.conf | sed "s#server: .*#server: $SERVER#" >"$work/admin-renewed.conf"
kubectl --kubeconfig "$work/admin-renewed.conf" auth whoami | head -n 3
CMD
cert_table >"$work/certs-before.txt"

# gate_list: one line per gate: name stage enabled (the metric leaves the stage empty for GA).
gate_list() { kubectl get --raw /metrics | grep '^kubernetes_feature_enabled{' | sed -e 's/stage=""/stage="GA"/' -E -e 's/.*name="([^"]*)",stage="([A-Z]*)".*\} ([01])$/\1 \2 \3/' | sort; }
echo '## step 13: release literacy on the running cluster: feature gates and a deprecated API in use'
each <<'CMD'
gate_list | awk '{print $2, "enabled=" $3}' | sort | uniq -c
kubectl get --raw /metrics | grep -E '^kubernetes_feature_enabled\{name="(SELinuxMount|SidecarContainers|VolumeAttributesClass|MultiCIDRServiceAllocator)"'
CMD
gate_list >"$work/gates-before.txt"
each <<'CMD'
kubectl api-versions | grep -E '^(networking|storage).k8s.io/v1beta1$'
kubectl get servicecidrs.v1beta1.networking.k8s.io
kubectl get volumeattributesclasses.v1beta1.storage.k8s.io
kubectl get --raw /metrics | grep '^apiserver_requested_deprecated_apis{' | sed -E 's/^apiserver_requested_deprecated_apis//'
CMD

echo '## step 14: the new binaries, downloaded and checked against the published SHA-256'
case "$node_arch" in
  amd64) KUBEADM_SHA=f1f1220ac7efed54cae24a273207986317677c086f45c0ef95e4359b20bd7acd KUBELET_SHA=a5ff029af81e589483737d40bf1e1a755bdee0cc84eebddcb270999cfbe209cf ;;
  arm64) KUBEADM_SHA=ca49dc50d601a6bce96417140d8fdd48d6bdadaf8a685c714bd2d8e0221fcc32 KUBELET_SHA=de1384450c1fb83199883eedfbd747d7722c88d3ba6ea78251cdb606bc1b4fbc ;;
  *) echo "unsupported node architecture $node_arch" >&2; exit 2 ;;
esac
get "kubeadm $TO_V linux/$node_arch" "https://dl.k8s.io/release/$TO_V/bin/linux/$node_arch/kubeadm" "$KUBEADM_SHA" "https://dl.k8s.io/release/$TO_V/bin/linux/$node_arch/kubeadm.sha256" bin/kubeadm.new || exit 2
get "kubelet $TO_V linux/$node_arch" "https://dl.k8s.io/release/$TO_V/bin/linux/$node_arch/kubelet" "$KUBELET_SHA" "https://dl.k8s.io/release/$TO_V/bin/linux/$node_arch/kubelet.sha256" bin/kubelet.new || exit 2
chmod +x bin/kubeadm.new bin/kubelet.new
echo
# put_bin NODE NAME: copy the new binary beside the old one, then rename it over the
# old one. A rename works while the old kubelet runs; overwriting it would not.
put_bin() { docker cp "$work/bin/$2.new" "$1:/usr/bin/$2.new" && docker exec "$1" mv -f "/usr/bin/$2.new" "/usr/bin/$2"; }
each <<'CMD'
put_bin "$CP" kubeadm
docker exec "$CP" kubeadm version -o short
docker exec "$CP" kubelet --version
CMD

echo '## step 15: pull the v1.37.4 control-plane images first, so the upgrade itself does not wait on the network'
t1=$SECONDS
each <<'CMD'
docker exec "$CP" kubeadm config images list --kubernetes-version v1.37.4
docker exec "$CP" kubeadm config images pull --kubernetes-version v1.37.4
CMD
echo "the pull took $((SECONDS-t1)) seconds"
echo

echo '## part 3: the upgrade'
echo '## step 16: kubeadm upgrade plan'
run <<'CMD'
docker exec "$CP" kubeadm upgrade plan
CMD
echo '## step 16b: deliberate: ask kubeadm v1.37.4 for a second minor in one go'
run <<'CMD'
docker exec "$CP" kubeadm upgrade apply v1.38.0 --dry-run --yes --ignore-preflight-errors=SystemVerification 2>&1 | grep -E '^(error|\[upgrade|\[preflight)|not supported|FATAL' | head -n 12
CMD

echo '## step 17: the stale beta-API switch lives in the kubeadm-config ConfigMap; take it out before the upgrade'
each <<'CMD'
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' >cc.yaml; grep -n -A1 'name: runtime-config' cc.yaml
CMD
awk '/- name: runtime-config/ {skip=1; next} skip && /value:/ {skip=0; next} {print}' cc.yaml >cc-new.yaml
KC_PATCH=$(jq -n --rawfile c cc-new.yaml '{data: {ClusterConfiguration: $c}}')
each <<'CMD'
kubectl -n kube-system patch cm kubeadm-config --type merge -p "$KC_PATCH"
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep -c runtime-config
CMD
echo '## step 17b: a hand edit of a static Pod manifest: kubeadm owns these files and the next upgrade rewrites them'
apiserver_id() { docker exec "$CP" crictl ps --name kube-apiserver -q | head -n 1; }
OLD_ID=$(apiserver_id)
restarted() { local n; n=$(apiserver_id); [ -n "$n" ] && [ "$n" != "$OLD_ID" ] && kubectl get --raw /readyz; }
each <<'CMD'
docker exec "$CP" sed -i 's/^    - --allow-privileged=true$/&\n    - --request-timeout=90s/' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec "$CP" grep -n 'request-timeout' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD
wait_until 150 restarted
echo "the kubelet restarted the API server on the edited manifest"
echo
echo '## step 17c: kubeadm upgrade diff: what the new static Pod manifests change'
run <<'CMD'
docker exec "$CP" kubeadm upgrade diff v1.37.4 2>&1 | grep -E '^[-+] ' | grep -v 'creationTimestamp' | head -n 30
CMD

echo '## step 18: kubeadm upgrade apply on the control plane (the first and here the only one)'
t1=$SECONDS
docker exec "$CP" kubeadm upgrade apply v1.37.4 --yes --ignore-preflight-errors=SystemVerification >"$work/apply.txt" 2>&1
apply_rc=$?
printf '$ %s\n' 'docker exec "$CP" kubeadm upgrade apply v1.37.4 --yes --ignore-preflight-errors=SystemVerification'
cat "$work/apply.txt"
echo "exit=$apply_rc"
echo "kubeadm upgrade apply took $((SECONDS-t1)) seconds"
echo
[ "$apply_rc" = 0 ] || { echo "the control-plane upgrade failed; stopping before any kubelet is touched" >&2; exit 1; }
wait_until 180 kubectl get --raw /readyz
each <<'CMD'
kubectl version
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
docker exec "$CP" ls /etc/kubernetes/tmp
docker exec "$CP" crictl ps --name 'kube-apiserver|kube-controller-manager|kube-scheduler|etcd|kube-proxy' -o json | jq -r '.containers[] | .metadata.name + " " + .image.image + " " + .state'
CMD
echo '## step 18b: the beta APIs are gone with the version that stopped serving them'
each <<'CMD'
kubectl api-versions | grep -E '^(networking|storage).k8s.io/v1' || true
kubectl get servicecidrs.v1beta1.networking.k8s.io
kubectl get volumeattributesclasses.v1beta1.storage.k8s.io
kubectl get servicecidrs
docker exec "$CP" grep -c -e runtime-config -e request-timeout /etc/kubernetes/manifests/kube-apiserver.yaml
CMD

echo '## step 19: which certificates the upgrade renewed, and which it did not'
cert_table >"$work/certs-after.txt"
run <<'CMD'
diff "$work/certs-before.txt" "$work/certs-after.txt"
CMD
each <<'CMD'
grep -h 'kubelet client' "$work/certs-before.txt" "$work/certs-after.txt"
docker exec "$CP" kubeadm certs check-expiration | head -n 12
docker exec "$CP" ls /var/lib/kubelet/pki
docker exec "$CP" crictl ps --name etcd
CMD
if docker exec "$CP" sh -c 'command -v openssl' >/dev/null 2>&1; then
  each <<'CMD'
docker exec "$CP" cat /etc/kubernetes/pki/etcd/server.crt | openssl x509 -noout -serial -dates
docker exec "$CP" sh -c 'echo | openssl s_client -connect 127.0.0.1:2379 2>/dev/null | openssl x509 -noout -serial'
CMD
fi

echo '## step 20: the feature gates that changed between v1.36.4 and v1.37.4'
gate_list >"$work/gates-after.txt"
cut -d' ' -f1 "$work/gates-before.txt" >"$work/g-b"; cut -d' ' -f1 "$work/gates-after.txt" >"$work/g-a"
each <<'CMD'
echo "gates before: $(wc -l <"$work/gates-before.txt" | tr -d ' '), after: $(wc -l <"$work/gates-after.txt" | tr -d ' ')"
echo "gone in v1.37.4: $(comm -23 "$work/g-b" "$work/g-a" | tr '\n' ' ' | fold -s -w 70)"
echo "new in v1.37.4: $(comm -13 "$work/g-b" "$work/g-a" | tr '\n' ' ' | fold -s -w 70)"
join -j1 "$work/gates-before.txt" "$work/gates-after.txt" | awk '$2 != $4 || $3 != $5 {print $1": "$2" enabled="$3" -> "$4" enabled="$5}' | head -n 30
CMD

echo '## step 21: the control plane is at v1.37.4 and both kubelets are still at v1.36.4: the skew in use'
each <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion
kubectl -n "$NS" get pods
CMD

echo '## step 22: the control-plane node: drain, swap the kubelet, restart it, uncordon'
t_cp=$SECONDS
each <<'CMD'
kubectl drain "$CP" --ignore-daemonsets --delete-emptydir-data --timeout=180s
put_bin "$CP" kubelet
docker exec "$CP" systemctl restart kubelet
docker exec "$CP" kubelet --version
CMD
wait_until 120 sh -c "kubectl get node $CP -o jsonpath='{.status.nodeInfo.kubeletVersion}' | grep -q v1.37.4"
each <<'CMD'
kubectl get nodes
kubectl uncordon "$CP"
CMD

echo '## step 23: the worker: kubeadm upgrade node, drain, swap the kubelet, restart it, uncordon'
t_wk=$SECONDS
each <<'CMD'
put_bin "$WK" kubeadm
docker exec "$WK" kubeadm version -o short
docker exec "$WK" kubeadm upgrade node --ignore-preflight-errors=SystemVerification
kubectl drain "$WK" --ignore-daemonsets --delete-emptydir-data --timeout=180s
CMD
echo '## step 23b: with one worker the app has nowhere to run while it is drained'
each <<'CMD'
kubectl -n "$NS" get pods
kubectl -n "$NS" get events --field-selector reason=FailedScheduling -o custom-columns=REASON:.reason,MESSAGE:.message | cut -c1-150 | head -n 3
put_bin "$WK" kubelet
docker exec "$WK" systemctl restart kubelet
docker exec "$WK" kubelet --version
CMD
wait_until 120 sh -c "kubectl get node $WK -o jsonpath='{.status.nodeInfo.kubeletVersion}' | grep -q v1.37.4"
each <<'CMD'
kubectl uncordon "$WK"
kubectl -n "$NS" wait --for=condition=Ready pod -l app=web --timeout=180s
CMD
echo "the web Pod was away for about $((SECONDS-t_wk)) seconds of the worker's upgrade"
echo

echo '## step 24: the result'
each <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
kubectl -n kube-system get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
kubectl -n "$NS" get pods
CMD
check "both nodes report v1.37.4" sh -c "[ \"\$(kubectl get nodes -o jsonpath='{.items[*].status.nodeInfo.kubeletVersion}')\" = 'v1.37.4 v1.37.4' ]"
check "the API server reports v1.37.4" sh -c "kubectl version -o json | jq -e '.serverVersion.gitVersion == \"v1.37.4\"'"
check "the web Deployment is Available again" kubectl -n "$NS" wait --for=condition=Available deploy/web --timeout=60s

echo '## step 25: what --upload-certs stores in the cluster, for the HA join read-through in the chapter'
each <<'CMD'
docker exec "$CP" kubeadm init phase upload-certs --upload-certs | sed -E 's/^[0-9a-f]{64}$/<certificate key: 64 hex digits, not shown>/'
kubectl -n kube-system get secret kubeadm-certs -o json | jq -r '.data | keys | join(" ")'
OWNER=$(kubectl -n kube-system get secret kubeadm-certs -o jsonpath='{.metadata.ownerReferences[0].name}'); echo "owner: ${OWNER%%-*}-token-<id>"
echo "the token that owns it expires: $(kubectl -n kube-system get secret "$OWNER" -o jsonpath='{.data.expiration}' | openssl base64 -d -A)"; date -u +'now:                           %FT%TZ'
kubectl -n kube-system delete secret "$OWNER" kubeadm-certs --ignore-not-found | sed -E 's/bootstrap-token-[a-z0-9]+/bootstrap-token-<id>/'
CMD

echo '## step 26: what the two nodes used, measured'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$WK"
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
echo "sum of the two node containers' memory, sampled every 10 seconds: peak $(sort -n "$work/mem.log" | tail -n 1) MiB over $(wc -l <"$work/mem.log" | tr -d ' ') samples"
echo
echo "checks failed: $FAILS"
echo "the cluster is deleted when the script exits"
