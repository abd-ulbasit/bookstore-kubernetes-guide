#!/usr/bin/env bash
# Chapter 11.06, ClusterMesh step: two kind clusters joined by Cilium
# ClusterMesh, a global Service that fails over between them, and a policy that
# names the cluster a client comes from. Tier A (kind).
#
# What it shows. Two single-node kind clusters with non-overlapping Pod and
# Service CIDRs, each running Cilium 1.20.5 with its own cluster name and id
# (the install of labs/02-07.sh, Hubble off, plus those two values). The
# clustermesh-apiserver of each cluster is exposed as a NodePort on the kind
# network, because kind has no load-balancer controller; the nodes of both
# clusters are containers on that one Docker network, which is the node-to-node
# IP reachability ClusterMesh needs. The cilium CLI enables the mesh and
# connects the clusters (first without a shared CA, which it refuses, then with
# --allow-mismatching-ca). Then: the same Service in both clusters, first
# cluster local, then global (service.cilium.io/global), then with affinity
# local; the backends in one cluster scaled to zero while a client loops, to
# measure the failover; and a CiliumNetworkPolicy that admits only clients of the
# local cluster (a deliberate refusal) followed by one that names the other
# cluster. The Multi-Cluster Services API (ServiceExport, ServiceImport) is not
# run here: the chapter cites it.
#
# What it creates. Its own two kind clusters, p11-06-a and p11-06-b, in its own
# kubeconfig file, so no other cluster of yours is touched. It refuses to run if
# a cluster of one of those names exists, and it checks that the kubectl
# context starts with kind-. Each cluster is built from the PodSecurity
# admission config of examples/security-lab/kind/cluster-restricted-default.yaml
# and the etcd of each has --unsafe-no-fsync: these clusters are disposable and
# the lab host's disk is slow, so the fsync is not worth waiting for. Every
# workload runs in the namespace p11-06-app, labelled restricted, with the
# baseline fields. Cilium installs into kube-system, which the cluster's default
# exempts, as 02.07 and 12.10 do. Both clusters are deleted at the end and on
# exit, and the host is checked for eBPF state and network devices they left
# behind. Nothing here reaches a cloud: the only outbound calls are the
# downloads of the pinned tools and images.
#
# Memory. The footprint step records the two node containers (about 1.1 GiB
# each on a runner). For a laptop the lab needs about 3 to 4 GiB, an estimate:
# nobody has run it on a laptop. Run it alone. A runner (4 vCPU, 16 GiB) is
# comfortable.
#
# Tools. Each is downloaded here at a pinned release and checked against the
# SHA-256 published beside it (Cilium's chart is checked against the digest in
# its repository index). Third-party images are pinned by digest. A kind that
# the host already has is used only if "kind version" reports the pinned
# release; otherwise the downloaded one comes first on PATH.
#
# Host needs. A Linux host with a local Docker engine. The eBPF check of the
# last step uses bpftool through "sudo -n" when both exist and says so when they
# do not; the other checks do not need them.
#
# Deliberate steps are labelled "deliberate": a request with no backend, a
# connect that must be refused, and requests that a policy must refuse.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

KIND_V=v0.33.0 HELM_V=v3.22.1 KUBECTL_V=v1.37.2 CILIUM_V=1.20.5 CLI_V=v0.20.3
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
AGN=registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
NS=p11-06-app
CA=p11-06-a CB=p11-06-b
A=kind-$CA B=kind-$CB
export CA CB A B NS AGN

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
# Pre-flight, before anything is created: refuse if either cluster name exists.
for c in $CA $CB; do
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qE "^$c-control-plane\$"; then
    echo "refusing to run: a kind cluster named $c already exists; delete it first" >&2
    exit 2
  fi
done
# bpftool is optional here: without it the eBPF part of the host check is skipped, and says so.
HAVE_BPF=0
if sudo -n true >/dev/null 2>&1 && sudo -n bpftool cgroup tree >/dev/null 2>&1; then HAVE_BPF=1; fi
export HAVE_BPF

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
if command -v kind >/dev/null 2>&1 && kind version 2>/dev/null | grep -q " $KIND_V "; then
  export PATH="$work/bin:$PATH:$work/bin-kind"
else
  export PATH="$work/bin:$work/bin-kind:$PATH"
fi
# Clusters this run created, so that cleanup never deletes one it refused to touch.
made=""
cleanup() {
  for c in $made; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 CLI_SHA=b987ad0d195310d3fc96553aa7bcd41d1e97b64713ecdfee3eb48dd27e1ec7d7 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 CLI_SHA=fa1bd66b407ec205e88746fc0b17590a247f255bf71bb9dfb0008b14d158f68d ;;
  *) echo "the lab needs a Linux host (got $os-$arch)" >&2; exit 2 ;;
esac
CILIUM_SHA=0c7592eb75179ecf46dd3ec22145916f0164c4401214ea15afb5b230b1d11a21

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 7a: the tools, each at a pinned release and checked against a published SHA-256'
mkdir bin-kind
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin-kind/kind || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "cilium CLI $CLI_V" "https://github.com/cilium/cilium-cli/releases/download/$CLI_V/cilium-$os-$arch.tar.gz" "$CLI_SHA" "https://github.com/cilium/cilium-cli/releases/download/$CLI_V/cilium-$os-$arch.tar.gz.sha256sum" cilium-cli.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
tar -xzf cilium-cli.tgz -C bin cilium
chmod +x bin-kind/kind bin/kubectl bin/helm bin/cilium
docker pull -q "$AGN" >/dev/null 2>&1
curl -fsSL -o cilium.tgz "https://helm.cilium.io/cilium-$CILIUM_V.tgz"
# the chart has no checksum file: its digest is the one in the repository index
idx=$(curl -fsSL https://helm.cilium.io/index.yaml | awk '/^  - annotations:/{blk=""} {blk=blk"\n"$0} /^    version: '"$CILIUM_V"'$/{print blk}' | grep -m1 '^    digest: ' | awk '{print $2}')
if [ "$(sha256_of cilium.tgz)" = "$CILIUM_SHA" ] && [ "$idx" = "$CILIUM_SHA" ]; then
  echo "cilium chart $CILIUM_V: sha256 ${CILIUM_SHA:0:16}... matches the pin and the digest in the repository index"
else echo "cilium chart: CHECKSUM MISMATCH"; exit 2; fi
echo
run <<'CMD'
kind version; helm version --short; kubectl version --client | head -1; cilium version --client
CMD

# A kind config for one single-node cluster: NAME, POD-SUBNET, SERVICE-SUBNET.
# No default CNI and no kube-proxy: Cilium replaces both, as in 02.07.
mkconfig() {
  cat >"kind-$1.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
networking:
  kubeProxyMode: "none"
  disableDefaultCNI: true
  podSubnet: "$2"
  serviceSubnet: "$3"
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync   # lab clusters are disposable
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

# A cluster of this lab's own: refuse a name that exists, create it, check the context.
mkcluster() {
  local name=$1
  if kind get clusters 2>/dev/null | grep -qx "$name"; then
    echo "refusing to run: a kind cluster named $name already exists; delete it first" >&2
    exit 2
  fi
  made="$made $name"
  echo "$ kind create cluster --config kind-$name.yaml"
  kind create cluster --config "kind-$name.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
  case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
  echo
}

# One Deployment of the web backend (agnhost's netexec answers /hostname with
# the Pod name) or of the client (agnhost's pause; curl is in the image).
# Arguments: NAME KIND (web or client) REPLICAS.
workload() {
  local args='["pause"]'
  if [ "$2" = web ]; then args='["netexec", "--http-port=8080", "--udp-port=8081"]'; fi
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  replicas: $3
  selector:
    matchLabels: {app: $2, name: $1}
  template:
    metadata:
      labels: {app: $2, name: $1}
    spec:
      serviceAccountName: $2
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: $AGN
          args: $args
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {sizeLimit: 16Mi}}
YAML
}

# The namespace, ServiceAccounts, the backend Deployment WEB, a client and the
# Service "web" for one cluster. Argument: the backend's Deployment name.
app() {
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: client, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: $NS}
spec:
  selector: {app: web}
  ports:
    - {name: http, port: 80, targetPort: 8080}
---
YAML
  workload "$1" web 1; echo ---
  workload client client 1
}

# footprint: the memory the node containers use now, and the host's memory pressure.
footprint() {
  run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p11-06-')
CMD
  run <<'CMD'
cat /proc/pressure/memory
CMD
}

##############################################################################
echo '## step 7b: what the host has before the clusters exist'
run <<'CMD'
echo "Cilium socket programs attached to a cgroup on the host: $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_'; else echo 'not checked, no bpftool'; fi)"
echo "Cilium network devices on the host: $(ip -br link | grep -cE 'cilium|lxc')"
CMD

echo '## step 7c: two clusters with address plans that do not overlap'
mkconfig $CA 10.10.0.0/16 10.11.0.0/16
mkconfig $CB 10.20.0.0/16 10.21.0.0/16
run <<'CMD'
grep -A6 '^networking' kind-$CA.yaml kind-$CB.yaml | grep -E 'Subnet'
CMD
mkcluster $CA
mkcluster $CB
run <<'CMD'
kubectl config get-contexts -o name
CMD
run <<'CMD'
docker network inspect kind -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep '^p11-06-' | sort
CMD

echo '## step 7d: Cilium in each cluster, with its own cluster name and id'
run <<'CMD'
helm template cilium cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set k8sServiceHost=$CA-control-plane --set k8sServicePort=6443 --set ipam.mode=kubernetes | grep -o 'image: "[^"]*"' | sed 's/@sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/@sha256:\1.../' | sort -u
CMD
i=1
for c in $CA $CB; do
  run <<CMD
helm --kube-context kind-$c install cilium cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=$c-control-plane --set k8sServicePort=6443 --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set cluster.name=$c --set cluster.id=$i 2>&1 | head -3
CMD
  i=$((i+1))
done
run <<'CMD'
for c in $A $B; do
  kubectl --context $c -n kube-system rollout status daemonset/cilium --timeout=300s
  kubectl --context $c -n kube-system rollout status deployment/cilium-operator --timeout=300s
  kubectl --context $c wait --for=condition=Ready nodes --all --timeout=300s
  kubectl --context $c -n kube-system rollout status deployment/coredns --timeout=300s
done
CMD
run <<'CMD'
for c in $A $B; do echo "$c: $(kubectl --context $c -n kube-system get cm cilium-config -o jsonpath='cluster-name={.data.cluster-name} cluster-id={.data.cluster-id}')"; done
CMD
run <<'CMD'
for c in $A $B; do echo "$c: node podCIDR $(kubectl --context $c get nodes -o jsonpath='{.items[0].spec.podCIDR}'), API Service IP $(kubectl --context $c get svc kubernetes -o jsonpath='{.spec.clusterIP}')"; done
CMD

echo '## step 7e: the same Service in both clusters, still cluster-local'
app web-a >app-a.yaml; app web-b >app-b.yaml
run <<'CMD'
kubectl --context $A apply -f app-a.yaml
kubectl --context $B apply -f app-b.yaml
CMD
run <<'CMD'
for c in $A $B; do kubectl --context $c -n $NS rollout status deployment --timeout=300s 2>&1 | tail -2; done
CMD
run <<'CMD'
hits() { kubectl --context "$1" -n $NS exec deploy/client -- sh -c 'for i in $(seq 1 '"$2"'); do curl -s -m 2 http://web/hostname || echo fail; echo; done' | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//' | grep . | sort | uniq -c; }
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
CMD
echo '## step 7f (deliberate): with no backend in A, the cluster-local Service has nothing to answer'
run <<'CMD'
kubectl --context $A -n $NS scale deployment web-a --replicas=0 && kubectl --context $A -n $NS wait --for=delete pod -l name=web-a --timeout=60s
hits $A 5
kubectl --context $A -n $NS scale deployment web-a --replicas=1 && kubectl --context $A -n $NS rollout status deployment/web-a --timeout=120s
CMD

echo '## step 7g: enable ClusterMesh in each cluster, the apiserver as a NodePort'
run <<'CMD'
cilium clustermesh enable --context $A --service-type NodePort 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
cilium clustermesh enable --context $B --service-type NodePort 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
CMD
run <<'CMD'
cilium clustermesh status --context $A --wait 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
CMD
run <<'CMD'
kubectl --context $A -n kube-system get svc clustermesh-apiserver
kubectl --context $A -n kube-system get pods -l k8s-app=clustermesh-apiserver -o jsonpath='{range .items[*].spec.containers[*]}{.name}{"\n"}{end}'
CMD

echo '## step 7h (deliberate): connect with each cluster holding its own CA'
run <<'CMD'
cilium clustermesh connect --context $A --destination-context $B 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
CMD
echo '## step 7i: connect, adding each remote CA to the bundle of the other'
run <<'CMD'
cilium clustermesh connect --context $A --destination-context $B --allow-mismatching-ca 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
CMD
run <<'CMD'
cilium clustermesh status --context $A --wait 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
cilium clustermesh status --context $B --wait 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name' | tail -3
CMD
run <<'CMD'
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg troubleshoot clustermesh 2>&1 | sed -E 's/[^ -~]+ ?//g' | head -8
CMD
run <<'CMD'
kubectl --context $A -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg troubleshoot 2>&1 | sed -E 's/[^ -~]+ ?//g' | head -14
CMD

echo '## step 7j: a global Service, load-balanced across both clusters'
run <<'CMD'
for c in $A $B; do kubectl --context $c -n $NS annotate service web service.cilium.io/global=true; done
sleep 5
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
CMD
run <<'CMD'
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
CMD

echo '## step 7k: affinity local keeps traffic in the cluster that has healthy backends'
run <<'CMD'
for c in $A $B; do kubectl --context $c -n $NS annotate service web service.cilium.io/affinity=local; done
sleep 5
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
CMD
run <<'CMD'
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list --clustermesh-affinity | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
CMD

echo '## step 7l: failover, measured: the backends in A are scaled to zero while the client in A keeps asking'
run <<'CMD'
kubectl --context $A -n $NS exec deploy/client -- sh -c 'for i in $(seq 1 80); do echo "$(curl -s -m 1 http://web/hostname || echo fail)"; sleep 0.25; done' > loop.txt &
sleep 6
kubectl --context $A -n $NS scale deployment web-a --replicas=0
wait
sed -E 's/-[a-z0-9]+-[a-z0-9]+$//' loop.txt | grep . | uniq -c
CMD
run <<'CMD'
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list --clustermesh-affinity | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
echo "20 requests from the client in A:"; hits $A 20
CMD

echo '## step 7m (deliberate): a policy in B that admits only clients of its own cluster'
run <<'CMD'
kubectl --context $B apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: web-from-local-clients, namespace: p11-06-app}
spec:
  endpointSelector:
    matchLabels: {app: web}
  ingress:
    - fromEndpoints:
        - matchLabels: {app: client}
      toPorts:
        - ports: [{port: "8080", protocol: TCP}]
YAML
sleep 5
echo "10 requests from the client in A, whose only backend is now in B:"; hits $A 10
echo "10 requests from the client in B:"; hits $B 10
CMD
echo '## step 7n: the same policy with the cluster named'
run <<'CMD'
kubectl --context $B apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: web-from-cluster-a, namespace: p11-06-app}
spec:
  endpointSelector:
    matchLabels: {app: web}
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: client
            io.cilium.k8s.policy.cluster: p11-06-a
      toPorts:
        - ports: [{port: "8080", protocol: TCP}]
YAML
sleep 5
echo "10 requests from the client in A:"; hits $A 10
CMD

echo '## step 7o: the backends return to A, and so does the traffic'
run <<'CMD'
kubectl --context $A -n $NS scale deployment web-a --replicas=1 && kubectl --context $A -n $NS rollout status deployment/web-a --timeout=120s
sleep 5
echo "20 requests from the client in A:"; hits $A 20
CMD

echo '## step 7p: the footprint of both clusters'
footprint
CIDA=$(docker inspect -f '{{.Id}}' $CA-control-plane)
CIDB=$(docker inspect -f '{{.Id}}' $CB-control-plane)
export CIDA CIDB
run <<'CMD'
echo "Cilium socket programs attached on the host, clusters up: $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_'; else echo 'not checked, no bpftool'; fi)"
CMD

echo '## step 7q: delete both clusters, then check the host for what they left behind'
run <<'CMD'
kind delete cluster --name $CA 2>&1 | grep -E 'Deleted|Deleting'
kind delete cluster --name $CB 2>&1 | grep -E 'Deleted|Deleting'
CMD
run <<'CMD'
echo "programs under the old nodes' cgroups:                $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -cE "docker-($CIDA|$CIDB)"; else echo 'not checked, no bpftool'; fi)"
echo "Cilium socket programs attached on the host:          $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_'; else echo 'not checked, no bpftool'; fi)"
echo "Cilium network devices on the host:                   $(ip -br link | grep -cE 'cilium|lxc')"
echo "node containers left:                                 $(docker ps -a --format '{{.Names}}' | grep -c '^p11-06-')"
echo "clusters of this lab left:                            $(kind get clusters 2>/dev/null | grep -c '^p11-06-')"
CMD
