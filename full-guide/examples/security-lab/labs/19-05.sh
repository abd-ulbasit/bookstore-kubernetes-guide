#!/usr/bin/env bash
# Chapter 19.05: control-plane failure drills. Tier A (kind).
#
# What it shows. Four faults on the control plane of a kind cluster, each
# injected with docker exec, observed, diagnosed and reverted, with the error
# text and the time to recover. (1) A typo in the kube-apiserver static Pod
# manifest: the API is gone, so the work moves to the node (crictl, the kubelet
# journal, the health ports) and the fix is a sed. (2) The scheduler's manifest
# and then the controller manager's moved out: Pods stay Pending with no events,
# and a Deployment creates no ReplicaSet. (3) etcd out of space: a small
# --quota-backend-bytes set at cluster creation, history written until the
# NOSPACE alarm, then compact, defrag and alarm disarm. (4) An expired client
# certificate: a CSR with expirationSeconds 600, used until it expires, then
# replaced; the new certificate then meets a Forbidden, to tell 401 from 403.
# Around the faults it reads /livez, /readyz, the leader-election
# Leases (twice while the holder runs, and again after its manifest is moved),
# /statusz, /flagz and the node log query.
#
# What it creates. Its own kind cluster, p19-05-drills (one control-plane node
# and one worker), in its own kubeconfig file, so no cluster of yours is
# touched. It refuses to run if a cluster of that name exists, and it checks
# that the kubectl context starts with kind-. In that cluster it creates one
# namespace, p19-05-drills, labelled restricted, with a ServiceAccount, a
# default-deny NetworkPolicy, a Role for one test user, a read-only ServiceAccount
# for the z-pages and a few tiny Deployments and Pods that carry the section 1
# baseline. It deletes the
# cluster at the end. A kind node is a container on the machine that runs
# kind, so every fault is a docker exec into that container. Nothing here
# reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow, so the fsync is skipped. Never set it on a
# cluster whose data you need. etcd also runs with a 32 MiB
# quota-backend-bytes, small enough to fill in a minute and large enough for
# the cluster to start. The kubelets enable the node log query. The Pod
# Security default is the one of examples/security-lab/kind/.
#
# Tools. kind and kubectl are downloaded here at a pinned release and checked
# against the SHA-256 published beside it. Third-party images are pinned by
# digest. openssl, curl and docker are taken from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
# lease_line NAME: the clock, then the last renewal of the Lease NAME.
lease_line() { date -u +'now:        %FT%TZ'; kubectl -n kube-system get lease "$1" -o jsonpath='renewTime:  {.spec.renewTime}{"\n"}'; }
# lease_moves NAME: succeed when the Lease NAME was renewed during the last 3 seconds.
lease_moves() { local a b; a=$(kubectl -n kube-system get lease "$1" -o jsonpath='{.spec.renewTime}'); sleep 3; b=$(kubectl -n kube-system get lease "$1" -o jsonpath='{.spec.renewTime}'); [ -n "$b" ] && [ "$a" != "$b" ]; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p19-05-drills
NS=p19-05-drills
CP=$CLUSTER-control-plane
WK=$CLUSTER-worker
QUOTA=33554432
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v openssl >/dev/null 2>&1 || { echo "openssl is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export CP WK NS BUSYBOX
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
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

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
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

echo '## step 2: a kind cluster of its own: one control plane, one worker, etcd with a 32 MiB quota'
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
              - name: quota-backend-bytes
                value: "$QUOTA"
  - role: worker
    image: $NODE_IMAGE
kubeadmConfigPatches:
  - |
    apiVersion: kubelet.config.k8s.io/v1beta1
    kind: KubeletConfiguration
    enableSystemLogQuery: true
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
docker exec "$CP" cat /etc/kubernetes/manifests/etcd.yaml | grep -n 'quota-backend-bytes\|unsafe-no-fsync'
docker exec "$CP" ls /etc/kubernetes/manifests
docker exec "$CP" grep staticPodPath /var/lib/kubelet/config.yaml
docker exec "$CP" crictl ps --name 'kube-apiserver|kube-scheduler|kube-controller-manager|etcd'
CMD

echo '## step 3: the workload: a restricted namespace, a ServiceAccount, a default-deny policy and one Deployment'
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
  name: p19-05-app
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
      serviceAccountName: p19-05-app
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
# A Pod and a Deployment used by the faults, built from the same baseline.
mkpod() { # KIND NAME: print a complete Pod or Deployment named NAME that sleeps
  local kind=$1 name=$2 pre="" ind=""
  if [ "$kind" = Deployment ]; then
    printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: %s, namespace: %s}\nspec:\n  replicas: 1\n  selector: {matchLabels: {app: %s}}\n  template:\n    metadata: {labels: {app: %s}}\n    spec:\n' "$name" "$NS" "$name" "$name"
    ind="      "
  else
    printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: %s, namespace: %s, labels: {app: %s}}\nspec:\n' "$name" "$NS" "$name"
    ind="  "
  fi
  cat <<YAML | sed "s/^/$ind/"
serviceAccountName: p19-05-app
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
}
each <<'CMD'
kubectl apply -f workload.yaml
kubectl -n "$NS" rollout status deployment/web --timeout=180s
CMD

echo '## step 4: a client certificate that lives ten minutes, requested now because it takes ten minutes to expire'
cat >rbac.yaml <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: pod-reader, namespace: $NS}
rules:
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: alice-pod-reader, namespace: $NS}
subjects:
  - {kind: User, name: p19-05-alice, apiGroup: rbac.authorization.k8s.io}
roleRef: {kind: Role, name: pod-reader, apiGroup: rbac.authorization.k8s.io}
YAML
# csr_for NAME: submit the CSR for the key in alice.key with expirationSeconds 600.
csr_for() {
  cat <<YAML | kubectl apply -f -
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata: {name: $1}
spec:
  request: $(base64 < alice.csr | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 600
  usages: [client auth]
YAML
}
# issue NAME: approve the CSR, wait for the certificate, and write alice.kubeconfig.
issue() {
  kubectl certificate approve "$1"
  wait_until 60 sh -c "kubectl get csr $1 -o jsonpath='{.status.certificate}' | grep -q ."
  kubectl get csr "$1" -o jsonpath='{.status.certificate}' | base64 -d > alice.crt
  kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ca.crt
  kubectl config --kubeconfig alice.kubeconfig set-cluster "$CLUSTER" --server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')" --certificate-authority=ca.crt --embed-certs=true >/dev/null
  kubectl config --kubeconfig alice.kubeconfig set-credentials p19-05-alice --client-certificate=alice.crt --client-key=alice.key --embed-certs=true >/dev/null
  kubectl config --kubeconfig alice.kubeconfig set-context alice --cluster="$CLUSTER" --user=p19-05-alice --namespace="$NS" >/dev/null
  kubectl config --kubeconfig alice.kubeconfig use-context alice >/dev/null
}
openssl req -new -newkey rsa:2048 -nodes -keyout alice.key -out alice.csr -subj "/CN=p19-05-alice" >/dev/null 2>&1
chmod 600 alice.key
each <<'CMD'
kubectl apply -f rbac.yaml
csr_for p19-05-alice
issue p19-05-alice
kubectl get csr p19-05-alice
openssl x509 -in alice.crt -noout -subject -startdate -enddate
CMD
CERT_AT=$SECONDS
each <<'CMD'
kubectl --kubeconfig alice.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig alice.kubeconfig get pods
CMD

echo '## step 5: the health of the control plane without kubectl, from the node, and the Leases with it'
run <<'CMD'
for probe in "apiserver https://127.0.0.1:6443/livez" "scheduler https://127.0.0.1:10259/livez" "controller-manager https://127.0.0.1:10257/healthz" "etcd http://127.0.0.1:2381/health" "kubelet http://127.0.0.1:10248/healthz"; do
  set -- $probe; printf '%-20s %s\n' "$1" "$(docker exec "$CP" curl -sk -o /dev/null -w '%{http_code}' "$2")"
done
CMD
each <<'CMD'
kubectl get --raw '/readyz?verbose' | tail -n 4
kubectl -n kube-system get lease kube-scheduler kube-controller-manager
CMD

echo '## step 6: /statusz and /flagz on the API server and the scheduler, and the node log query'
each <<'CMD'
kubectl get --raw /statusz
kubectl get --raw /flagz | head -n 4
kubectl get --raw /flagz | grep -i 'etcd-servers\|allow-privileged'
CMD
# The scheduler's z-pages are on its secure port. A ServiceAccount that may only
# get /statusz and /flagz reads them, so no administrator credential is needed.
cat >zpages-rbac.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: p19-05-zpages, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-05-zpages}
rules:
  - {nonResourceURLs: [/statusz, /flagz], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-05-zpages}
subjects: [{kind: ServiceAccount, name: p19-05-zpages, namespace: $NS}]
roleRef: {kind: ClusterRole, name: p19-05-zpages, apiGroup: rbac.authorization.k8s.io}
YAML
kubectl apply -f zpages-rbac.yaml >/dev/null
TOKEN=$(kubectl -n "$NS" create token p19-05-zpages --duration=10m)
each <<'CMD'
docker exec "$CP" curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10259/statusz
docker exec "$CP" curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10259/flagz | grep -i 'leader-elect'
CMD
each <<'CMD'
kubectl get --raw "/api/v1/nodes/$WK/proxy/logs/?query=kubelet&tailLines=2" | cut -c1-150
kubectl get --raw "/api/v1/nodes/$WK/proxy/configz" | grep -o '"enableSystemLog[A-Za-z]*":[a-z]*'
CMD

echo '## step 7: fault 1, deliberate: a typo in the kube-apiserver static Pod manifest'
docker exec "$CP" cp /etc/kubernetes/manifests/kube-apiserver.yaml /root/kube-apiserver.yaml.orig
each <<'CMD'
docker exec "$CP" sed -i 's/--allow-privileged=true/--allow-priviliged=true/' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec "$CP" grep -n 'allow-priv' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD
FAULT_AT=$SECONDS
# The newest apiserver container is the one that exited, and the API is down.
typo_effect() { docker exec "$CP" crictl ps -a --name kube-apiserver | sed -n 2p | grep -q Exited && ! kubectl get --raw /readyz --request-timeout=3s; }
each <<'CMD'
wait_until 180 typo_effect; echo "the API was down, and the new container had exited, $((SECONDS-FAULT_AT)) seconds after the edit"
kubectl get nodes --request-timeout=5s
CMD
echo '## step 8: with the API down: what the node says'
each <<'CMD'
docker exec "$CP" crictl ps -a --name kube-apiserver
docker exec "$CP" crictl logs "$(docker exec "$CP" crictl ps -a --name kube-apiserver -q | head -1)" 2>&1 | head -n 2
docker exec "$CP" journalctl -u kubelet --no-pager --since '-3min' | grep -i 'kube-apiserver' | grep -o 'StartContainer.*CrashLoopBackOff: [^,]*' | tail -n 1 | tr -d '\\' | cut -c1-200
docker exec "$CP" curl -sk -o /dev/null -w 'apiserver port 6443: %{http_code}\n' https://127.0.0.1:6443/livez
CMD
each <<'CMD'
kubectl get --raw "/api/v1/nodes/$WK/proxy/logs/?query=kubelet&tailLines=2" --request-timeout=5s
docker exec "$WK" crictl ps --name app
CMD
echo '## step 9: fault 1, the fix: undo the typo, and time the recovery'
FIX_AT=$SECONDS
each <<'CMD'
docker exec "$CP" sed -i 's/--allow-priviliged=true/--allow-privileged=true/' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec "$CP" diff /root/kube-apiserver.yaml.orig /etc/kubernetes/manifests/kube-apiserver.yaml && echo "the manifest matches the saved copy"
wait_until 240 kubectl get --raw /readyz --request-timeout=3s; echo "the API answered again $((SECONDS-FIX_AT)) seconds after the fix"
kubectl get --raw /readyz
CMD
check 'both nodes are Ready again' wait_until 120 sh -c 'kubectl get nodes --no-headers | grep -c " Ready" | grep -qx 2'

echo '## step 10: fault 2, deliberate: the scheduler manifest moved out of the manifests directory'
# First wait until the Lease moves again after fault 1, then read it twice, 6 seconds apart.
each <<'CMD'
wait_until 120 lease_moves kube-scheduler; echo "the scheduler Lease is being renewed"
lease_line kube-scheduler
sleep 6
lease_line kube-scheduler
CMD
each <<'CMD'
docker exec "$CP" mv /etc/kubernetes/manifests/kube-scheduler.yaml /root/kube-scheduler.yaml
wait_until 120 sh -c '[ -z "$(docker exec "$CP" crictl ps --name kube-scheduler -q)" ]'; echo "the scheduler container is gone"
mkpod Pod pending-demo > pending-demo.yaml
kubectl apply -f pending-demo.yaml
CMD
sleep 20
each <<'CMD'
kubectl -n "$NS" get pod pending-demo -o wide
kubectl -n "$NS" describe pod pending-demo | sed -n '/^Events:/,$p'
kubectl -n kube-system get pods -l component=kube-scheduler
lease_line kube-scheduler
CMD
echo '## step 11: fault 2, the fix: put the manifest back'
FIX_AT=$SECONDS
each <<'CMD'
docker exec "$CP" mv /root/kube-scheduler.yaml /etc/kubernetes/manifests/kube-scheduler.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/pending-demo --timeout=180s; echo "the Pod was Running $((SECONDS-FIX_AT)) seconds after the fix"
kubectl -n "$NS" describe pod pending-demo | sed -n '/^Events:/,$p' | head -n 4
CMD
# With a scheduler, a Pod that fits no node is Pending too, but it has an event.
mkpod Pod stuck-demo | awk '{print} /^spec:/{print "  nodeSelector: {p19-05: none}"}' > stuck-demo.yaml
each <<'CMD'
kubectl apply -f stuck-demo.yaml
wait_until 60 sh -c 'kubectl -n "$NS" describe pod stuck-demo | grep -q FailedScheduling'
kubectl -n "$NS" describe pod stuck-demo | sed -n '/^Events:/,$p' | cut -c1-170
kubectl -n "$NS" delete pod stuck-demo --grace-period=1
CMD

echo '## step 12: fault 2 again, deliberate: the controller manager manifest moved out'
each <<'CMD'
wait_until 120 lease_moves kube-controller-manager; echo "the controller manager Lease is being renewed"
lease_line kube-controller-manager
sleep 6
lease_line kube-controller-manager
CMD
each <<'CMD'
docker exec "$CP" mv /etc/kubernetes/manifests/kube-controller-manager.yaml /root/kube-controller-manager.yaml
wait_until 120 sh -c '[ -z "$(docker exec "$CP" crictl ps --name kube-controller-manager -q)" ]'; echo "the controller manager container is gone"
kubectl -n "$NS" delete pod -l app=web --grace-period=1 --wait=false
mkpod Deployment cm-demo > cm-demo.yaml
kubectl apply -f cm-demo.yaml
CMD
sleep 25
each <<'CMD'
kubectl -n "$NS" get deployments,replicasets
kubectl -n "$NS" get pods
lease_line kube-controller-manager
CMD
echo '## step 13: fault 2 again, the fix: put the manifest back'
FIX_AT=$SECONDS
each <<'CMD'
docker exec "$CP" mv /root/kube-controller-manager.yaml /etc/kubernetes/manifests/kube-controller-manager.yaml
kubectl -n "$NS" rollout status deployment/cm-demo --timeout=180s; echo "the Deployment was available $((SECONDS-FIX_AT)) seconds after the fix"
kubectl -n "$NS" rollout status deployment/web --timeout=180s
kubectl -n "$NS" get deployments,replicasets
CMD

echo '## step 14: fault 3, deliberate: history written until etcd raises the NOSPACE alarm'
ETCD=$(docker exec "$CP" crictl ps --name '^etcd$' -q | head -n 1)
ectl() { docker exec "$CP" crictl exec "$ETCD" etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key --command-timeout=60s "$@"; }
# bloat N: update one ConfigMap with a new 650 KB random value. Each update keeps
# the old value as history, so the database grows while the live data stays small.
bloat() { printf '{"data":{"blob":"%s"}}' "$(head -c 650000 /dev/urandom | base64 | tr -d '\n')" > bloat.json; kubectl -n "$NS" patch configmap bloat --type merge --patch-file bloat.json 2>&1; }
restarts() { kubectl -n kube-system get pod "kube-apiserver-$CP" -o jsonpath='{.status.containerStatuses[0].restartCount}'; }
RESTARTS_BEFORE=$(restarts)
each <<'CMD'
ectl endpoint status -w table
kubectl -n "$NS" create configmap bloat --from-literal=blob=start
CMD
BLOATS=0
t0=$SECONDS
echo '$ bloat   # in a loop of up to 120 updates, until the API server returns an error'
while [ "$BLOATS" -lt 120 ]; do
  out=$(bloat); rc=$?
  [ "$rc" -ne 0 ] && { echo "update $((BLOATS+1)) failed: $out"; break; }
  BLOATS=$((BLOATS+1))
done
echo "$BLOATS updates succeeded in $((SECONDS-t0)) seconds"
echo
echo '## step 15: fault 3, what NOSPACE looks like'
each <<'CMD'
ectl alarm list
kubectl -n kube-system exec "etcd-$CP" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key alarm list
ectl endpoint status -w table
kubectl -n "$NS" get configmap bloat -o name
kubectl -n "$NS" create configmap another --from-literal=k=v
CMD
each <<'CMD'
kubectl get --raw '/readyz?verbose' | grep -i etcd
docker exec "$CP" curl -s http://127.0.0.1:2381/health; echo
kubectl -n "$NS" delete configmap bloat
kubectl -n "$NS" create configmap another --from-literal=k=v
CMD
echo '## step 16: fault 3, the fix: compact, defrag, then disarm'
each <<'CMD'
REV=$(ectl endpoint status -w json | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2); echo "current revision: $REV"
ectl compact "$REV"
ectl defrag
ectl endpoint status -w table
ectl alarm list
kubectl -n "$NS" create configmap another --from-literal=k=v
CMD
FIX_AT=$SECONDS
each <<'CMD'
ectl alarm disarm
ectl alarm list
kubectl -n "$NS" create configmap another --from-literal=k=v; echo "a write succeeded $((SECONDS-FIX_AT)) seconds after the disarm"
kubectl -n "$NS" delete configmap another
echo "API server restarts: $RESTARTS_BEFORE before the fault, $(restarts) after the disarm"
CMD

echo '## step 17: fault 4, deliberate: the client certificate expires'
each <<'CMD'
docker exec "$CP" kubeadm certs check-expiration 2>&1 | grep -E '^(CERTIFICATE +EXPIRES|admin.conf|apiserver )' | cut -c1-72
openssl x509 -in alice.crt -noout -enddate
CMD
t0=$SECONDS
echo "waiting for the certificate to expire; it was issued $((t0-CERT_AT)) seconds ago"
wait_until 900 sh -c '! kubectl --kubeconfig alice.kubeconfig get pods --request-timeout=5s'
echo "the first refusal came $((SECONDS-CERT_AT)) seconds after the certificate was issued"
echo
each <<'CMD'
kubectl --kubeconfig alice.kubeconfig get pods
kubectl --kubeconfig alice.kubeconfig auth whoami
kubectl -n "$NS" get pods -o name | head -n 1
CMD
echo '## step 18: fault 4, the fix: a new CSR for the same key, approved, and a new kubeconfig'
FIX_AT=$SECONDS
each <<'CMD'
csr_for p19-05-alice-2
issue p19-05-alice-2
kubectl get csr
kubectl --kubeconfig alice.kubeconfig get pods -o name; echo "alice was back $((SECONDS-FIX_AT)) seconds after the request"
CMD
# A valid certificate is not permission: alice may read Pods and nothing else.
each <<'CMD'
kubectl --kubeconfig alice.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig alice.kubeconfig get secrets
CMD

echo '## step 19: the footprint, then cleanup'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$WK"
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
kubectl delete csr p19-05-alice p19-05-alice-2 --ignore-not-found >/dev/null 2>&1
check 'the API answers' kubectl get --raw /readyz
check 'every control-plane manifest is back' docker exec "$CP" sh -c 'ls /etc/kubernetes/manifests | wc -l | grep -q 4'
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
each <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0
