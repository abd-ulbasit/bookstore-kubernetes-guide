#!/usr/bin/env bash
# Chapter 10.08 extension: BGP, kube-vip and distributions. Tier A (kind, and
# one k3d cluster, on a Linux host with Docker).
#
# What it shows. Part A gives a kind cluster (one control plane, one worker)
# a LoadBalancer address by BGP. An FRR container on the kind Docker network is
# the upstream router. MetalLB 0.16.2 in native BGP mode peers with it from each
# node, and the router learns one route per Service address: two next hops
# (ECMP) for externalTrafficPolicy Cluster, one for Local. A wrong local AS
# number (deliberate) leaves the address assigned and not routed. A paused node
# keeps its routes until the BGP hold timer expires, a stopped node loses them
# when its connection closes (the step times docker stop on its own, then the
# wait for the route), and Kubernetes drops its Pods from the endpoints later. kube-vip then
# runs as a static Pod on the control plane and gives the API server a virtual
# IP (ARP mode); a client that checks the certificate is refused at that address
# (deliberate). Part B deletes that cluster, creates a one-node k3d cluster
# (k3s) and probes what a distribution changes against kubeadm: the datastore
# (kine over SQLite), the CNI (Flannel inside the k3s process), the packaged
# add-ons and the node image. The guide's Pod Security default is applied to it.
#
# What it creates. A kind cluster p10-08-bgp, a Docker container p10-08-bgp-frr
# on the kind network, and later a k3d cluster p10-08-k3d, each with its own
# kubeconfig file in a temporary directory; no kubectl context of yours is
# changed. In the kind cluster: namespaces p10-08-bgp-app (restricted) and
# p10-08-bgp-metallb (below), one Helm release and the MetalLB resources. It
# refuses to run if a cluster of either name or the container exists, and it
# checks that each kubectl context starts with kind- or k3d-. It deletes its
# clusters, the container and its temporary files at the end; the images it
# pulled stay in the local Docker image cache, and it tags the k3s image as
# rancher/k3s:v1.37.3-k3s1 (a tag you may already own). Nothing here reaches a
# cloud account.
#
# Privilege, and why. (1) The MetalLB speaker needs host networking and NET_RAW,
# so namespace p10-08-bgp-metallb enforces privileged with audit and warn at
# restricted, as in the chapter's layer 2 lab. (2) kube-vip is a static Pod in
# kube-system, which the Pod Security default exempts. It needs host networking
# and exactly NET_ADMIN (to add the address) and NET_RAW (to send ARP); it runs
# as root because a non-root process has no effective capabilities in a
# container. Its manifest keeps the rest of the section 1 baseline (ALL is
# dropped, then those two are added back). (3) The FRR
# container stands in for network gear and is a Docker container, not a Pod:
# NET_ADMIN (to install routes) and SYS_ADMIN (which FRR's zebra keeps), beyond
# Docker's defaults.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable
# and the lab host's disk is slow. Never set it on a cluster whose data you
# need. The Pod Security default is the one of examples/security-lab/kind/.
#
# Tools. kind, kubectl and helm are used from the machine when their version is
# the pinned one; kind and kubectl are downloaded and checked against the
# published SHA-256 when not. k3d is always downloaded and checked. Third-party
# images are pinned by digest, except the ones k3d and k3s pull themselves:
# ghcr.io/k3d-io/k3d-tools:5.9.0 (by tag) and the add-on images that k3s
# v1.37.3+k3s1 pulls by tag at run time (the rancher/k3s image carries none;
# its k3s-images.txt release asset lists them: coredns, traefik, metrics-server,
# local-path-provisioner, klipper-helm, klipper-lb, busybox and pause). Steps
# that induce a failure say "deliberate".
# Step numbers continue the chapter's lab, which ends at step 27.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
# wait_until SECONDS CMD...: poll every second until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }

CLUSTER=p10-08-bgp
K3D_CLUSTER=p10-08-k3d
NS_APP=p10-08-bgp-app
NS_LB=p10-08-bgp-metallb
FRR=p10-08-bgp-frr
CP=$CLUSTER-control-plane
WK=$CLUSTER-worker
K3S_NODE=k3d-$K3D_CLUSTER-server-0
ROUTER_ASN=64512
NODE_ASN=64513
POOL=10.200.0.0/28

# Pinned releases. kind, kubectl, helm: used from the machine when the version
# matches. Each download is checked against a published SHA-256.
KIND_V=v0.33.0
KUBECTL_V=v1.37.2
HELM_V=v3.22.1
K3D_V=v5.9.0
K3D_SHA_AMD64=06d8f25bc3a971c4eb29e0ff08429b180402db0f4dec838c9eac427e296800a0
K3D_SHA_ARM64=03cde5cf23e6e8e67de5a039ecf26e5b85aca82fba3e5d13dadf904cd218a250
KIND_SHA_AMD64=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
KIND_SHA_ARM64=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2
KUBECTL_SHA_AMD64=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
KUBECTL_SHA_ARM64=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509
METALLB_CHART_VERSION=0.16.2
METALLB_CHART_SHA=96667a810bdf9b9d1e6d320af16a4e66c63ba56301bc21005e645cd7a1c298a4

# Third-party images, by digest. The tag is in the comment.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# quay.io/metallb/controller:v0.16.2
METALLB_CONTROLLER='v0.16.2@sha256:34a6f107f29c4fc6e9d084a7f3bdb781aae7b5ee2b534195a2775ab68c09c503'
# quay.io/metallb/speaker:v0.16.2
METALLB_SPEAKER='v0.16.2@sha256:01666518b091a6651d68891c802db84b2219495d7e0e41c2e61c46f9976be231'
# registry.k8s.io/e2e-test-images/agnhost:2.53
AGNHOST='registry.k8s.io/e2e-test-images/agnhost@sha256:99c6b4bb4a1e1df3f0b3752168c89358794d02258ebebc26bf21c29399011a85'
# quay.io/frrouting/frr:10.7.1
FRR_IMAGE='quay.io/frrouting/frr@sha256:e995beaa50fdc9edb35eadcfefa29b7f062cc06f2b812613789b68fa541554d2'
# ghcr.io/kube-vip/kube-vip:v1.3.2
KUBEVIP_IMAGE='ghcr.io/kube-vip/kube-vip@sha256:50b25c001fe19628a932b42ec6f8ec31bb65a5e1811a723a57ceddbc5cd5aade'
# docker.io/rancher/k3s:v1.37.3-k3s1
K3S_IMAGE_REF='rancher/k3s@sha256:80bfd663457d6bab8f12c97a6023bd681ceca2a3e9de8279e995665a33a2b956'
K3S_TAG='rancher/k3s:v1.37.3-k3s1'

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  arch=amd64; K3D_SHA=$K3D_SHA_AMD64; KIND_SHA=$KIND_SHA_AMD64; KUBECTL_SHA=$KUBECTL_SHA_AMD64 ;;
  Linux-aarch64) arch=arm64; K3D_SHA=$K3D_SHA_ARM64; KIND_SHA=$KIND_SHA_ARM64; KUBECTL_SHA=$KUBECTL_SHA_ARM64 ;;
  *) echo "this lab needs a Linux host with Docker: $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kind.kubeconfig"
export PATH="$work/bin:$PATH"
export CP WK FRR NS_APP NS_LB CLUSTER K3S_NODE K3D_CLUSTER
have_kind=0
have_k3d=0
have_frr=0
cleanup() {
  [ "$have_frr" = 1 ] && docker rm -f "$FRR" >/dev/null 2>&1
  [ "$have_kind" = 1 ] && { docker unpause "$WK" >/dev/null 2>&1; kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; }
  [ "$have_k3d" = 1 ] && k3d cluster delete "$K3D_CLUSTER" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL --retry 3 --retry-delay 5 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | awk -v f="$(basename "$2")" '$2 == f || $2 ~ ("/" f "$") {print $1; exit} NF == 1 {print $1; exit}')
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# ---------------------------------------------------------------- part A
echo '## part A: BGP, with an FRR router on the kind network, and kube-vip'

echo '## step 27a: the tools, each at a pinned release'
if [ "$(kind version 2>/dev/null | awk '{print $2}')" != "$KIND_V" ]; then
  get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-linux-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-linux-$arch.sha256sum" bin/kind || exit 2
  chmod +x bin/kind
fi
if ! kubectl version --client 2>/dev/null | grep -q "$KUBECTL_V"; then
  get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl.sha256" bin/kubectl || exit 2
  chmod +x bin/kubectl
fi
command -v helm >/dev/null 2>&1 && helm version --short 2>/dev/null | grep -q "^$HELM_V" || { echo "helm $HELM_V is not installed" >&2; exit 2; }
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo "## step 27b: a kind cluster of its own: one control plane, one worker"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
if docker ps -a --format '{{.Names}}' | grep -qx "$FRR"; then
  echo "refusing to run: a container named $FRR already exists; remove it first" >&2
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
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
YAML
t0=$SECONDS
have_kind=1   # set before the create, so an interrupt during it still deletes the cluster
run <<'CMD'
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
subnet=$(docker network inspect kind -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/16$')
if [ -z "$subnet" ]; then echo 'the kind network has no IPv4 /16 subnet' >&2; exit 2; fi
prefix=${subnet%.*.*}
VIP="$prefix.255.100"
cp_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$CP")
wk_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$WK")
export subnet VIP cp_ip wk_ip
run <<'CMD'
kubectl get nodes -o wide
CMD
run <<'CMD'
echo "kind network $subnet; control plane $cp_ip; worker $wk_ip"
CMD

echo '## step 27c: the router: FRR in a container on the kind network, with BGP on and nothing else'
# The image starts only zebra and staticd; the daemons file turns bgpd on.
# NET_ADMIN lets zebra install routes in the container's network namespace;
# SYS_ADMIN is kept by zebra's own privilege setup. Layer 4 hashing is set in
# the container's network namespace, so that connections differ by port (the
# kernel default, 0, hashes the addresses only).
have_frr=1
run <<'CMD'
docker run -d --name "$FRR" --network kind --cap-add NET_ADMIN --cap-add SYS_ADMIN \
  --sysctl net.ipv4.fib_multipath_hash_policy=1 --memory 128m --entrypoint /bin/sh "$FRR_IMAGE" \
  -c 'sed -i s/^bgpd=no/bgpd=yes/ /etc/frr/daemons && touch /etc/frr/frr.conf /etc/frr/vtysh.conf && chown frr:frr /etc/frr/frr.conf /etc/frr/vtysh.conf && exec /sbin/tini -- /usr/lib/frr/docker-start'
CMD
wait_until 60 docker exec "$FRR" pidof bgpd
frr_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$FRR")
export frr_ip FRR_IMAGE ROUTER_ASN NODE_ASN
cat >frr.vty <<VTY
log file /tmp/frr.log informational
! Accept routes only inside the pool, announce nothing (RFC 8212: eBGP needs
! a policy in both directions).
ip prefix-list LB-POOL seq 5 permit $POOL le 32
route-map FROM-NODES permit 10
 match ip address prefix-list LB-POOL
exit
route-map TO-NODES deny 10
exit
router bgp $ROUTER_ASN
 bgp router-id $frr_ip
 ! Any node on the kind network may peer, up to 4 sessions.
 neighbor NODES peer-group
 neighbor NODES remote-as $NODE_ASN
 bgp listen range $subnet peer-group NODES
 bgp listen limit 4
 address-family ipv4 unicast
  neighbor NODES route-map FROM-NODES in
  neighbor NODES route-map TO-NODES out
  maximum-paths 4
 exit-address-family
VTY
run <<'CMD'
cat frr.vty
CMD
run <<'CMD'
docker cp frr.vty "$FRR":/tmp/frr.vty && docker exec "$FRR" vtysh -f /tmp/frr.vty
docker exec "$FRR" vtysh -c 'show version' | head -1
docker exec "$FRR" sysctl net.ipv4.fib_multipath_hash_policy
CMD
run <<'CMD'
docker exec "$FRR" vtysh -c 'show bgp summary'
CMD

echo '## step 27d: MetalLB in native BGP mode: the chart is checked against its published SHA-256, then installed'
chart_url="https://github.com/metallb/metallb/releases/download/metallb-chart-$METALLB_CHART_VERSION/metallb-$METALLB_CHART_VERSION.tgz"
export METALLB_CHART_VERSION METALLB_CHART_SHA
run <<CMD
curl -fsSLo metallb-$METALLB_CHART_VERSION.tgz $chart_url && curl -fsSLo index.yaml https://metallb.github.io/metallb/index.yaml
CMD
run <<'CMD'
echo "pinned in this script: $METALLB_CHART_SHA"
awk -v v="$METALLB_CHART_VERSION" '/^    digest: /{d=$2} $0 == "    version: " v {print "published digest:      " d; exit}' index.yaml
echo "$METALLB_CHART_SHA  metallb-$METALLB_CHART_VERSION.tgz" | sha256sum -c -
CMD
published=$(awk -v v="$METALLB_CHART_VERSION" '/^    digest: /{d=$2} $0 == "    version: " v {print d; exit}' index.yaml)
if [ "$published" != "$METALLB_CHART_SHA" ] || ! echo "$METALLB_CHART_SHA  metallb-$METALLB_CHART_VERSION.tgz" | sha256sum -c - >/dev/null 2>&1; then
  echo 'the chart does not match its published digest; stopping' >&2
  exit 2
fi
cat >metallb-values.yaml <<YAML
crds:
  enabled: true
# Native BGP mode: neither FRR-K8s (the chart default, which adds BFD and
# IPv6) nor the deprecated FRR mode. See the chapter for the choice.
frrk8s:
  enabled: false
networkpolicies:
  enabled: true
  defaultDeny: true
controller:
  image:
    # quay.io/metallb/controller:v0.16.2
    tag: $METALLB_CONTROLLER
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
speaker:
  # kind labels its control plane node exclude-from-external-load-balancers, so
  # the speaker there would stay silent. A lab with one worker needs it to announce.
  ignoreExcludeLB: true
  image:
    # quay.io/metallb/speaker:v0.16.2
    tag: $METALLB_SPEAKER
  frr:
    enabled: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
YAML
run <<'CMD'
kubectl create namespace "$NS_LB"
kubectl label namespace p10-08-bgp-metallb pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/enforce-version=v1.37 pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=v1.37 pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=v1.37
CMD
run <<'CMD'
helm install metallb metallb-0.16.2.tgz -n "$NS_LB" -f metallb-values.yaml --wait --timeout 5m 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|STATUS|REVISION|TEST SUITE|NOTES)' | head -20
CMD
kubectl -n "$NS_LB" rollout status daemonset/metallb-speaker --timeout=120s >/dev/null 2>&1
run <<'CMD'
kubectl -n "$NS_LB" get deployment,daemonset
CMD

echo '## step 27e: a pool, a peer and an advertisement'
cat >bgp.yaml <<YAML
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: p10-08-bgp-pool
  namespace: $NS_LB
spec:
  addresses:
    - $POOL
  autoAssign: true
---
apiVersion: metallb.io/v1beta2
kind: BGPPeer
metadata:
  name: p10-08-bgp-router
  namespace: $NS_LB
spec:
  myASN: $NODE_ASN
  peerASN: $ROUTER_ASN
  peerAddress: $frr_ip
  # A short hold time, so the pause in step 27k does not take minutes. Native
  # mode takes no keepaliveTime: its webhook refuses one.
  holdTime: 9s
---
apiVersion: metallb.io/v1beta1
kind: BGPAdvertisement
metadata:
  name: p10-08-bgp-adv
  namespace: $NS_LB
spec:
  ipAddressPools:
    - p10-08-bgp-pool
YAML
run <<'CMD'
cat bgp.yaml
CMD
# The validating webhook may need a moment after the rollout, so retry.
run <<'CMD'
for i in 1 2 3 4 5 6 7 8 9 10; do kubectl apply -f bgp.yaml && break; sleep 3; done
CMD

echo '## step 27f: both nodes peer with the router, and the router sees two sessions'
sessions_up() { [ "$(docker exec "$FRR" vtysh -c 'show bgp summary json' 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sum(1 for p in d.get("ipv4Unicast",{}).get("peers",{}).values() if p.get("state")=="Established"))')" = 2 ]; }
t0=$SECONDS
wait_until 90 sessions_up
echo "two sessions Established after $((SECONDS-t0)) seconds"
echo
run <<'CMD'
docker exec "$FRR" vtysh -c 'show bgp summary'
CMD
run <<'CMD'
kubectl -n "$NS_LB" logs -l app.kubernetes.io/component=speaker --tail=-1 --prefix 2>/dev/null | grep -i 'BGP session established' | sed -E 's/"ts":"[^"]*",?//' | cut -c1-200
CMD
check 'two BGP sessions are Established' sessions_up

echo '## step 27g: two Services: an address that every node announces, and one that only a node with the Pod announces'
# deploy NAME REPLICAS EXTRA: one Deployment with the section 1 baseline; EXTRA
# is more Pod spec, indented 6 spaces.
deploy() {
cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
  namespace: $NS_APP
spec:
  replicas: $2
  selector:
    matchLabels:
      app.kubernetes.io/name: $1
  template:
    metadata:
      labels:
        app.kubernetes.io/name: $1
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
$3
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.53
          image: $AGNHOST
          args: ["netexec", "--http-port=8080"]
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /hostname
              port: http
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 25m
              memory: 32Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
YAML
}
# One Pod per node for web-everywhere: the control plane is tainted, so it
# tolerates the taint (a lab cluster only; production control planes keep it).
EVERYWHERE="      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: web-everywhere"
PINNED="      nodeSelector:
        kubernetes.io/hostname: $WK"
cat >app.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_APP
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: $NS_APP
automountServiceAccountToken: false
YAML
deploy web-everywhere 2 "$EVERYWHERE" >>app.yaml
deploy web-pinned 1 "$PINNED" >>app.yaml
cat >>app.yaml <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: web-everywhere
  namespace: $NS_APP
spec:
  type: LoadBalancer
  externalTrafficPolicy: Cluster
  selector:
    app.kubernetes.io/name: web-everywhere
  ports:
    - name: http
      port: 80
      targetPort: http
---
apiVersion: v1
kind: Service
metadata:
  name: web-pinned
  namespace: $NS_APP
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local
  selector:
    app.kubernetes.io/name: web-pinned
  ports:
    - name: http
      port: 80
      targetPort: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS_APP
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-http-from-the-kind-network
  namespace: $NS_APP
spec:
  # The router and the nodes are on the kind network; the Pods are not.
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - ipBlock:
            cidr: $subnet
      ports:
        - protocol: TCP
          port: 8080
YAML
run <<'CMD'
kubectl apply -f app.yaml
CMD
run <<'CMD'
kubectl -n "$NS_APP" rollout status deployment/web-everywhere deployment/web-pinned --timeout=300s || kubectl -n "$NS_APP" get events --sort-by=.lastTimestamp | tail -6
kubectl -n "$NS_APP" get pods -o wide
CMD
for i in $(seq 1 60); do
  A=$(kubectl -n "$NS_APP" get svc web-everywhere -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  B=$(kubectl -n "$NS_APP" get svc web-pinned -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  [ -n "$A" ] && [ -n "$B" ] && break
  sleep 2
done
export A B
run <<'CMD'
kubectl -n "$NS_APP" get svc
CMD

echo '## step 27h: the route table on the router: one route per Service address, one next hop per announcing node'
route_nexthops() { docker exec "$FRR" ip route show "$1" 2>/dev/null | grep -o 'via' | wc -l; }
routes_ready() { [ "$(route_nexthops "$A")" = 2 ] && [ "$(route_nexthops "$B")" = 1 ]; }
wait_until 60 routes_ready
run <<'CMD'
echo "web-everywhere $A (externalTrafficPolicy Cluster); web-pinned $B (Local); nodes $cp_ip $wk_ip"
docker exec "$FRR" vtysh -c 'show ip route bgp'
CMD
run <<'CMD'
docker exec "$FRR" vtysh -c 'show bgp ipv4 unicast'
CMD
run <<'CMD'
docker exec "$FRR" ip route show proto bgp
CMD
check "the Cluster address has 2 next hops and the Local address 1" routes_ready

echo '## step 27i: ECMP: the router spreads connections over both next hops'
run <<'CMD'
for port in $(seq 40000 40015); do
  docker exec "$FRR" ip route get "$A" ipproto tcp sport $port dport 80 | awk 'NR==1 {print $3}'
done | sort | uniq -c | awk '{print $1 " of 16 connections go via " $2}'
CMD
run <<'CMD'
for i in 1 2 3 4 5 6; do docker exec "$FRR" wget -qO- -T 3 "http://$A/hostname"; echo; done | sort | uniq -c
docker exec "$FRR" wget -qO- -T 3 "http://$B/hostname"; echo
CMD

echo '## step 27j: deliberate: a wrong local AS number leaves the address assigned and not routed'
run <<'CMD'
kubectl -n "$NS_LB" patch bgppeer p10-08-bgp-router --type merge -p '{"spec":{"myASN":64999}}'
CMD
no_sessions() { [ "$(docker exec "$FRR" vtysh -c 'show bgp summary json' 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sum(1 for p in d.get("ipv4Unicast",{}).get("peers",{}).values() if p.get("state")=="Established"))')" = 0 ]; }
t0=$SECONDS
wait_until 60 no_sessions
echo "no session Established $((SECONDS-t0)) seconds after the change"
echo
run <<'CMD'
docker exec "$FRR" vtysh -c 'show bgp summary'
docker exec "$FRR" vtysh -c 'show ip route bgp'
CMD
run <<'CMD'
docker exec "$FRR" grep 'OPEN receipt failed' /tmp/frr.log | tail -2 | cut -c1-200
CMD
run <<'CMD'
kubectl -n "$NS_APP" get svc
CMD
run <<'CMD'
docker exec "$FRR" wget -qO- -T 3 "http://$A/hostname" || echo "no route to $A: the connection fails"
CMD
check 'with the wrong AS there is no session and no route' no_sessions
run <<'CMD'
kubectl -n "$NS_LB" patch bgppeer p10-08-bgp-router --type merge -p '{"spec":{"myASN":'"$NODE_ASN"'}}'
CMD
t0=$SECONDS
wait_until 90 routes_ready
echo "sessions and routes are back after $((SECONDS-t0)) seconds"
echo
check 'after the fix the routes are back' routes_ready

echo '## step 27k: a hung node: its routes stay until the BGP hold timer expires'
t0=$SECONDS
run <<'CMD'
docker pause "$WK"
CMD
b_gone() { [ "$(route_nexthops "$B")" = 0 ]; }
wait_until 90 b_gone
echo "the route to $B (only the worker announced it) was withdrawn $((SECONDS-t0)) seconds after the pause; the hold time is 9 seconds"
echo
run <<'CMD'
docker exec "$FRR" ip route show proto bgp
CMD
check 'the pinned address lost its route and the other address kept one next hop' sh -c "[ \"\$(docker exec $FRR ip route show $B | wc -l)\" = 0 ] && [ \"\$(docker exec $FRR ip route show $A | grep -o via | wc -l)\" = 1 ]"
run <<'CMD'
docker unpause "$WK"
CMD
t0=$SECONDS
wait_until 120 routes_ready
echo "both addresses have their routes back $((SECONDS-t0)) seconds after the unpause"
echo

echo '## step 27l: a stopped node: its routes go when its connection closes, its Pods stay in the endpoints for a while'
s=$SECONDS
run <<'CMD'
docker stop "$WK"
CMD
echo "docker stop took $((SECONDS-s)) seconds"
echo
t0=$SECONDS
wait_until 60 b_gone
echo "the route to $B was withdrawn $((SECONDS-t0)) seconds after docker stop returned"
echo
run <<'CMD'
docker exec "$FRR" vtysh -c 'show ip route bgp'
docker exec "$FRR" vtysh -c 'show bgp summary'
CMD
# Six requests to the Cluster address, two seconds each. The control plane
# still announces it, but kube-proxy there may pick the Pod on the dead node.
probe6() { local ok=0 i; for i in 1 2 3 4 5 6; do docker exec "$FRR" wget -qO- -T 2 "http://$A/hostname" >/dev/null 2>&1 && ok=$((ok+1)); done; echo "$ok"; }
echo "requests answered out of 6, right after the stop: $(probe6)"
echo
all6() { [ "$(probe6)" = 6 ]; }
t0=$SECONDS
wait_until 150 all6
echo "all 6 requests answered $((SECONDS-t0)) seconds later"
echo
run <<'CMD'
kubectl get nodes
kubectl -n "$NS_APP" get endpointslices -l kubernetes.io/service-name=web-everywhere -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{" ready="}{.conditions.ready}{"\n"}{end}'
CMD

echo '## step 27m: the node comes back and announces again'
t0=$SECONDS
run <<'CMD'
docker start "$WK"
CMD
wait_until 240 routes_ready
echo "both addresses have their routes back $((SECONDS-t0)) seconds after the start"
echo
run <<'CMD'
kubectl get nodes
docker exec "$FRR" ip route show proto bgp
CMD
check 'the routes came back after the node started' routes_ready

echo '## step 27n: kube-vip: a virtual IP for the API server, as a static Pod on the control plane'
# kube-vip's own generator names the capabilities it needs.
run <<'CMD'
docker run --rm "$KUBEVIP_IMAGE" manifest pod --interface eth0 --address "$VIP" --controlplane --arp --leaderElection >gen.yaml 2>&1; grep -A4 'capabilities:' gen.yaml || head -5 gen.yaml
CMD
cat >kube-vip.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: kube-vip
  namespace: kube-system
spec:
  hostNetwork: true
  hostAliases:
    - ip: 127.0.0.1
      hostnames: ["kubernetes"]
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: kube-vip
      # ghcr.io/kube-vip/kube-vip:v1.3.2
      image: $KUBEVIP_IMAGE
      args: ["manager"]
      env:
        - {name: vip_arp, value: "true"}
        - {name: port, value: "6443"}
        - name: vip_nodename
          valueFrom:
            fieldRef:
              fieldPath: spec.nodeName
        - {name: vip_interface, value: eth0}
        - {name: vip_subnet, value: "32"}
        - {name: cp_enable, value: "true"}
        - {name: cp_namespace, value: kube-system}
        - {name: vip_leaderelection, value: "true"}
        - {name: vip_leasename, value: plndr-cp-lock}
        - {name: vip_leaseduration, value: "15"}
        - {name: vip_renewdeadline, value: "10"}
        - {name: vip_retryperiod, value: "2"}
        - {name: address, value: "$VIP"}
      securityContext:
        # Root, because a non-root process has no effective capabilities.
        # Exactly the two capabilities the generator asks for.
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          add: ["NET_ADMIN", "NET_RAW"]
          drop: ["ALL"]
      resources:
        requests:
          cpu: 20m
          memory: 32Mi
        limits:
          memory: 64Mi
      volumeMounts:
        - name: kubeconfig
          mountPath: /etc/kubernetes/admin.conf
          readOnly: true
  volumes:
    - name: kubeconfig
      hostPath:
        path: /etc/kubernetes/admin.conf
        type: File
YAML
run <<'CMD'
cat kube-vip.yaml
CMD
run <<'CMD'
docker cp kube-vip.yaml "$CP":/etc/kubernetes/manifests/kube-vip.yaml
CMD
vip_pod_ready() { kubectl -n kube-system wait --for=condition=Ready "pod/kube-vip-$CP" --timeout=5s; }
wait_until 300 vip_pod_ready
vip_on_node() { docker exec "$CP" ip -4 -o addr show dev eth0 | grep -q " $VIP/32 "; }
wait_until 60 vip_on_node
run <<'CMD'
kubectl -n kube-system get pod "kube-vip-$CP"
docker exec "$CP" ip -4 -o addr show dev eth0
CMD
run <<'CMD'
kubectl -n kube-system get lease plndr-cp-lock -o jsonpath='{.spec.holderIdentity}{"\n"}'
CMD
run <<'CMD'
docker exec "$WK" curl -s --max-time 5 --cacert /etc/kubernetes/pki/ca.crt --resolve "kubernetes:6443:$VIP" https://kubernetes:6443/version | grep gitVersion
CMD
check 'the virtual IP is on the control plane and answers' vip_on_node

echo '## step 27o: deliberate: the API server certificate does not name the virtual IP'
run <<'CMD'
kubectl --server "https://$VIP:6443" get --raw=/version
CMD
run <<'CMD'
kubectl --server "https://$VIP:6443" --tls-server-name kubernetes get --raw=/version
CMD
run <<'CMD'
docker exec "$CP" rm /etc/kubernetes/manifests/kube-vip.yaml
CMD
vip_gone() { ! vip_on_node; }
t0=$SECONDS
wait_until 60 vip_gone
echo "the address was off the interface $((SECONDS-t0)) seconds after the manifest was removed"
echo
run <<'CMD'
docker exec "$CP" ip -4 -o addr show dev eth0
CMD

echo '## step 27p: the footprint of the BGP lab, then the cluster and the router are deleted'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$WK" "$FRR"
cat /proc/pressure/memory
CMD
run <<'CMD'
docker rm -f "$FRR"
kind delete cluster --name "$CLUSTER"
CMD
have_frr=0
have_kind=0
run <<'CMD'
kind get clusters 2>&1 | grep -c "^$CLUSTER$"
docker ps -a --format '{{.Names}}' | grep -c "^$FRR$"
CMD

# ---------------------------------------------------------------- part B
echo '## part B: a distribution that is not kubeadm: k3s, in a k3d cluster'
unset KUBECONFIG
export KUBECONFIG="$work/k3d.kubeconfig"

echo '## step 27q: k3d, downloaded at a pinned release and checked against its published checksums'
get "k3d $K3D_V" "https://github.com/k3d-io/k3d/releases/download/$K3D_V/k3d-linux-$arch" "$K3D_SHA" "https://github.com/k3d-io/k3d/releases/download/$K3D_V/checksums.txt" bin/k3d || exit 2
chmod +x bin/k3d
run <<'CMD'
k3d version
CMD
if k3d cluster list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$K3D_CLUSTER"; then
  echo "refusing to run: a k3d cluster named $K3D_CLUSTER already exists; delete it first" >&2
  exit 2
fi

echo '## step 27r: one server, no load balancer, the guide'"'"'s Pod Security default, an image checked by digest'
cp "$PSA" psa.yaml
run <<'CMD'
docker pull -q "$K3S_IMAGE_REF" >/dev/null && docker tag "$K3S_IMAGE_REF" "$K3S_TAG"
docker image inspect "$K3S_TAG" --format '{{index .RepoDigests 0}}'
CMD
have_k3d=1
run <<'CMD'
k3d cluster create "$K3D_CLUSTER" --servers 1 --agents 0 --no-lb --image "$K3S_TAG" \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false \
  --volume "$work/psa.yaml:/var/lib/rancher/k3s/server/psa.yaml@server:0" \
  --k3s-arg "--kube-apiserver-arg=admission-control-config-file=/var/lib/rancher/k3s/server/psa.yaml@server:0" \
  --wait --timeout 300s 2>&1 | grep -E 'created successfully'
CMD
k3d kubeconfig get "$K3D_CLUSTER" >"$KUBECONFIG" 2>/dev/null
chmod 600 "$KUBECONFIG"
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  k3d-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a k3d cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null 2>&1
# k3s deploys its add-ons a little after the node is Ready.
k3s_addons() { local d; for d in coredns local-path-provisioner metrics-server traefik; do kubectl -n kube-system wait --for=condition=Available "deploy/$d" --timeout=2s >/dev/null 2>&1 || return 1; done; }
wait_until 300 k3s_addons
run <<'CMD'
kubectl get nodes -o wide
CMD

echo '## step 27s: probe 1, the datastore: no etcd, kine over SQLite'
run <<'CMD'
docker exec "$K3S_NODE" ls -l /var/lib/rancher/k3s/server/db
CMD
run <<'CMD'
docker exec "$K3S_NODE" ls /var/lib/rancher/k3s/server/db/etcd 2>&1 | head -1
docker logs "$K3S_NODE" 2>&1 | grep -iE 'kine|sqlite' | head -3 | cut -c1-200
CMD
run <<'CMD'
kubectl get --raw '/readyz?verbose' | grep etcd
CMD

echo '## step 27t: probe 2, the CNI: Flannel runs inside the k3s process, so there is no CNI Pod'
run <<'CMD'
kubectl -n kube-system get pods
CMD
run <<'CMD'
docker exec "$K3S_NODE" ls /var/lib/rancher/k3s/agent/etc/cni/net.d
docker exec "$K3S_NODE" cat /var/lib/rancher/k3s/agent/etc/flannel/net-conf.json
docker exec "$K3S_NODE" ip -d link show flannel.1 | head -3
CMD
run <<'CMD'
ls_pkg='/var/lib/rancher/k3s/server/manifests'
docker exec "$K3S_NODE" ls "$ls_pkg"
CMD

echo '## step 27u: probe 3, the node image: one binary, and k3s is a plain process, not a systemd unit'
run <<'CMD'
docker exec "$K3S_NODE" cat /etc/os-release | head -3
docker exec "$K3S_NODE" ls -l /bin/k3s /bin/kubectl /bin/crictl /bin/ctr
docker exec "$K3S_NODE" k3s --version
CMD
run <<'CMD'
docker exec "$K3S_NODE" ps | head -6 | cut -c1-110
CMD
run <<'CMD'
docker image inspect "$K3S_TAG" --format 'image size: {{.Size}} bytes'
CMD

echo '## step 27v: deliberate: the guide'"'"'s Pod Security default applies to k3s: a privileged Pod is refused'
cat >priv.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: privileged
  namespace: p10-08-k3d-app
spec:
  automountServiceAccountToken: false
  containers:
    - name: app
      # registry.k8s.io/e2e-test-images/agnhost:2.53
      image: $AGNHOST
      securityContext:
        privileged: true
YAML
# A namespace with no Pod Security label: the cluster default applies.
kubectl create namespace p10-08-k3d-app >/dev/null
wait_until 60 kubectl -n p10-08-k3d-app get serviceaccount default
run <<'CMD'
kubectl apply -f priv.yaml
CMD
run <<'CMD'
kubectl delete namespace p10-08-k3d-app --wait=false
CMD

echo '## step 27w: the footprint of the k3d lab, then the cluster is deleted'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$K3S_NODE"
cat /proc/pressure/memory
CMD
run <<'CMD'
k3d cluster delete "$K3D_CLUSTER"
CMD
have_k3d=0
run <<'CMD'
k3d cluster list
CMD

echo "## done: $FAILS check(s) failed"
[ "$FAILS" = 0 ]
