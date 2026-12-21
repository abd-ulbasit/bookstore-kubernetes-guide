#!/usr/bin/env bash
# Chapter 10.04 extension: a LoadBalancer Service on kind, with
# cloud-provider-kind. Tier A (kind on a Linux host with Docker).
#
# What it shows. A kind cluster (one control plane, one worker) has no cloud
# controller, so a Service of type LoadBalancer stays <pending>. cloud-provider-
# kind (alpha, pinned, checksum-checked) runs beside the cluster, gives each
# such Service an Envoy container on the kind Docker network, and writes the
# container's address to the Service status: an ip and an ipMode of Proxy, plus
# the service.kubernetes.io/load-balancer-cleanup finalizer. The test client is
# the machine that runs this script. Then the lab reads the load balancer's own
# view of its backends (Envoy's admin endpoint): under externalTrafficPolicy
# Cluster every eligible node is healthy, under Local only the node with a Pod
# answers the health-check node port, so the others are taken out of rotation,
# which is how a cloud load balancer decides where to send traffic. It also
# shows what this emulator does that a provider may not: it enforces
# loadBalancerSourceRanges, it is a proxy (the Pod sees the load balancer's
# address, not the client's), it fails closed when no node is healthy (AWS
# fails open; the chapter cites that), and it ignores a Service that sets
# loadBalancerClass. Nothing here shows a provider's behaviour: the cross-zone
# and Azure parts of the chapter are cited from provider documentation.
#
# What it creates. A kind cluster p10-04-lb (kubeconfig in a temporary
# directory; no kubectl context of yours changes), namespace p10-04-lb-app
# (restricted), and, made by cloud-provider-kind, one Docker container per
# LoadBalancer Service (names kindccm-..., label
# io.x-k8s.cloud-provider-kind.cluster=p10-04-lb). It tags the Envoy image as
# docker.io/envoyproxy/envoy:v1.33.2 (a tag you may already own). It refuses to
# run when any kind cluster exists, because cloud-provider-kind serves every
# kind cluster on the Docker engine, and it checks that the kubectl context
# starts with kind-. It deletes the cluster, the load balancer containers and
# its temporary files at the end. Nothing reaches a cloud account.
#
# Privilege, and why. cloud-provider-kind runs as your user, not as root, and
# talks to Docker. Access to the Docker socket is root on the machine, and each
# load balancer container it starts is --privileged (its source says it needs
# that to run containers in a container) with an unauthenticated Envoy admin
# port. cloud-provider-kind v0.12.0 starts each container with
# --publish=10000/tcp and --publish-all, on Linux too, so Docker binds the
# admin port (and every port the image exposes) to a random host port on all
# interfaces (0.0.0.0 and [::]). Another machine on the host's network can reach
# it unless a host firewall blocks it. Step 4d prints the binding with docker
# port. Run this on a machine you own that no other host can reach, or block
# inbound traffic to the ephemeral port range, and stop the tool when done.
# Pods stay inside the restricted baseline: the namespace enforces restricted.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable.
# Never set it on a cluster whose data you need. The Pod Security default is the
# one of examples/security-lab/kind/. No NetworkPolicy blocks the traffic: the
# namespace has a default-deny ingress policy and one allow for the Pod port.
#
# Tools. kind v0.33.0 and kubectl v1.37.2 are used from the machine when the
# version matches and are downloaded and checked against the published SHA-256
# when not. cloud-provider-kind v0.12.0 is always downloaded, checked against
# its pinned and published SHA-256, and stops the script on a mismatch. Images
# are pinned by digest. The Envoy image that cloud-provider-kind starts is
# docker.io/envoyproxy/envoy:v1.33.2; the script pulls it by digest, tags it
# with that name, and stops if `cloud-provider-kind list-images` names another.
# Steps that fail on purpose say "deliberate".
# Step numbers continue the chapter's lab, which ends at step 4.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
# check DESCRIPTION 'SHELL CONDITION': evaluated silently, reported as one line.
check() { if eval "$2" >/dev/null 2>&1; then echo "check: $1: ok"; else echo "check: $1: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
# wait_until SECONDS CMD...: poll every second until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }
fail() { echo "$*" >&2; exit 2; }

CLUSTER=p10-04-lb
NS=p10-04-lb-app
CP=$CLUSTER-control-plane
WK=$CLUSTER-worker
XLB=node.kubernetes.io/exclude-from-external-load-balancers

# Pinned releases. Each download is checked against a published SHA-256.
KIND_V=v0.33.0
KUBECTL_V=v1.37.2
CPK_V=v0.12.0
KIND_SHA_AMD64=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
KIND_SHA_ARM64=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2
KUBECTL_SHA_AMD64=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
KUBECTL_SHA_ARM64=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509
CPK_SHA_AMD64=5716aca8f01a85172c12f3b6329c70f151bec02c91b6f600c9f230845ee138e6
CPK_SHA_ARM64=8c13bb92ec621d23a77397fe894ac36c10e9d22b92c04fe54d8c9256355d3263

# Third-party images, by digest. The tag is in the comment.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# registry.k8s.io/e2e-test-images/agnhost:2.53
AGNHOST='registry.k8s.io/e2e-test-images/agnhost@sha256:99c6b4bb4a1e1df3f0b3752168c89358794d02258ebebc26bf21c29399011a85'
# docker.io/envoyproxy/envoy:v1.33.2 (the multi-arch index digest)
ENVOY_REF=docker.io/envoyproxy/envoy:v1.33.2
ENVOY_DIGEST=sha256:e2baf0b155d0f54881b54621fdd997e3ec81dc6454f299d4e590afe18256a176

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in curl jq tar awk; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  arch=amd64; KIND_SHA=$KIND_SHA_AMD64; KUBECTL_SHA=$KUBECTL_SHA_AMD64; CPK_SHA=$CPK_SHA_AMD64 ;;
  Linux-aarch64) arch=arm64; KIND_SHA=$KIND_SHA_ARM64; KUBECTL_SHA=$KUBECTL_SHA_ARM64; CPK_SHA=$CPK_SHA_ARM64 ;;
  *) echo "this lab needs a Linux host with Docker, so that the kind network is reachable: $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kind.kubeconfig"
export PATH="$work/bin:$PATH"
export CP WK NS CLUSTER XLB
have_kind=0
cpk_pid=
cleanup() {
  [ -n "$cpk_pid" ] && kill "$cpk_pid" >/dev/null 2>&1
  # Anything cloud-provider-kind left behind for this cluster.
  docker ps -aq --filter "label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER" | xargs -r docker rm -f >/dev/null 2>&1
  [ "$have_kind" = 1 ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file. A mismatch removes
# the file and returns 1; the caller stops the script.
get() {
  curl -fsSL --retry 3 --retry-delay 5 -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | awk -v f="$(basename "$2")" '$2 == f || $2 ~ ("/" f "$") {print $1; exit} NF == 1 {print $1; exit}')
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then
    echo "$1: sha256 ${3:0:16}... matches the pin and the published file"
  else
    echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1
  fi
}

echo '## step 4a: the tools, each at a pinned release; cloud-provider-kind is alpha'
if [ "$(kind version 2>/dev/null | awk '{print $2}')" != "$KIND_V" ]; then
  get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-linux-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-linux-$arch.sha256sum" bin/kind || exit 2
  chmod +x bin/kind
fi
if ! kubectl version --client 2>/dev/null | grep -q "$KUBECTL_V"; then
  get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/linux/$arch/kubectl.sha256" bin/kubectl || exit 2
  chmod +x bin/kubectl
fi
# cloud-provider-kind serves every kind cluster on the Docker engine, so a lab
# that starts it must be the only one.
if [ -n "$(kind get clusters 2>/dev/null)" ]; then
  fail "refusing to run: a kind cluster exists, and cloud-provider-kind would serve it too; delete it first"
fi
cpk_file="cloud-provider-kind_${CPK_V#v}_linux_$arch.tar.gz"
cpk_base="https://github.com/kubernetes-sigs/cloud-provider-kind/releases/download/$CPK_V"
get "cloud-provider-kind $CPK_V" "$cpk_base/$cpk_file" "$CPK_SHA" "$cpk_base/cloud-provider-kind_${CPK_V#v}_checksums.txt" "$cpk_file" || exit 2
tar -xzf "$cpk_file" -C bin cloud-provider-kind || fail "cannot unpack $cpk_file"
rm -f "$cpk_file"
# The proxy image is an implementation detail of cloud-provider-kind: pull the
# pinned digest (Docker verifies the content against it), then give it the name
# cloud-provider-kind will start, so that nothing else is pulled.
docker pull -q "envoyproxy/envoy@$ENVOY_DIGEST" >/dev/null 2>&1 || fail "cannot pull the Envoy image by digest"
docker tag "envoyproxy/envoy@$ENVOY_DIGEST" "$ENVOY_REF" || fail "cannot tag the Envoy image"
if [ "$(cloud-provider-kind list-images 2>/dev/null | sort -u)" != "$ENVOY_REF" ] ||
   ! docker image inspect --format '{{json .RepoDigests}}' "$ENVOY_REF" 2>/dev/null | grep -q "${ENVOY_DIGEST#sha256:}"; then
  docker rmi "$ENVOY_REF" >/dev/null 2>&1
  fail "cloud-provider-kind $CPK_V does not use the pinned Envoy image; stopping"
fi
run <<'CMD'
kind version; kubectl version --client | head -1; cloud-provider-kind version
CMD
run <<'CMD'
cloud-provider-kind list-images
CMD
run <<'CMD'
docker image inspect --format '{{index .RepoDigests 0}}' docker.io/envoyproxy/envoy:v1.33.2
CMD
run <<'CMD'
echo "uid $(id -u), in the docker group: $(id -Gn | tr ' ' '\n' | grep -cx docker)"
CMD
run <<'CMD'
curl --version | head -1
CMD

echo '## step 4b: a kind cluster of its own: one control plane, one worker'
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
              # Lab cluster only: the cluster is disposable.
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
[ -n "$subnet" ] || fail "the kind network has no IPv4 /16 subnet"
cp_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$CP")
wk_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$WK")
gw_ip=$(docker network inspect kind -f '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
export subnet cp_ip wk_ip gw_ip
run <<'CMD'
kubectl get nodes -o wide
CMD
run <<'CMD'
echo "kind network $subnet; control plane $cp_ip; worker $wk_ip; the host on that network $gw_ip"
CMD
run <<'CMD'
kubectl get nodes -o json | jq -r '.items[] | .metadata.name + " has the exclude label: " + ((.metadata.labels | has("node.kubernetes.io/exclude-from-external-load-balancers")) | tostring)'
CMD

echo '## step 4c: a Deployment and the chapter'"'"'s storefront-lb Service, with no cloud controller'
cat >app.yaml <<YAML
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
  name: storefront
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: storefront
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: storefront
  template:
    metadata:
      labels:
        app: storefront
    spec:
      serviceAccountName: storefront
      automountServiceAccountToken: false
      # The control plane is tainted, so the Pod runs on the worker; the chapter
      # needs one node with a backend and one without.
      nodeSelector:
        kubernetes.io/hostname: $WK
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
---
# Default deny for ingress, then one allow for the Pod port. The allow admits any
# source in this lab; the chapter's overlay narrows it to the load balancer's
# subnets.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: $NS
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-storefront-port
  namespace: $NS
spec:
  podSelector:
    matchLabels:
      app: storefront
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - ipBlock:
            cidr: 0.0.0.0/0
      ports:
        - { protocol: TCP, port: 8080 }
---
# The chapter's storefront-lb Service, with the namespace set to this lab's.
apiVersion: v1
kind: Service
metadata:
  name: storefront-lb
  namespace: $NS
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal
    service.beta.kubernetes.io/aws-load-balancer-target-group-attributes: preserve_client_ip.enabled=true
    service.beta.kubernetes.io/load-balancer-source-ranges: 10.0.0.0/16
spec:
  type: LoadBalancer
  loadBalancerSourceRanges:
    - 10.0.0.0/16
  allocateLoadBalancerNodePorts: false
  selector:
    app: storefront
  ports:
    - name: http
      port: 80
      targetPort: http
YAML
run <<'CMD'
kubectl apply -f app.yaml
CMD
kubectl -n "$NS" rollout status deployment/storefront --timeout=180s >/dev/null 2>&1
sleep 5
run <<'CMD'
kubectl -n p10-04-lb-app get pods -o wide
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc storefront-lb -o wide
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='{.status}{"\n"}{.metadata.finalizers}{"\n"}'
CMD

echo '## step 4d: cloud-provider-kind starts, and the Service gets an address'
# Gateway API and the default Ingress are switched off: this lab needs only the
# Service controller, and the Gateway part would install CRDs into the cluster.
printf '$ %s\n' 'cloud-provider-kind --gateway-channel disabled --enable-default-ingress=false > cpk.log 2>&1 &'
cloud-provider-kind --gateway-channel disabled --enable-default-ingress=false >cpk.log 2>&1 &
cpk_pid=$!
echo
wait_until 120 sh -c "[ -n \"\$(kubectl -n $NS get svc storefront-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}')\" ]"
LB1=$(kubectl -n "$NS" get svc storefront-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
export LB1
run <<'CMD'
grep 'Creating new cloud provider' cpk.log | sed -E 's/^[IWE][0-9]+ [0-9:.]+ +[0-9]+ //'
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc storefront-lb -o wide
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='{.status}{"\n"}{.metadata.finalizers}{"\n"}'
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get events --field-selector involvedObject.name=storefront-lb -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers
CMD
run <<'CMD'
docker ps --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb --format '{{.Names}}  {{.Image}}  {{.Status}}'
CMD
run <<'CMD'
docker inspect --format 'privileged={{.HostConfig.Privileged}} restart={{.HostConfig.RestartPolicy.Name}} address={{(index .NetworkSettings.Networks "kind").IPAddress}}' $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
CMD
run <<'CMD'
docker port $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
CMD
check 'the Envoy admin port is published on all host interfaces' "docker port \$(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER) 10000/tcp | grep -Eq '^(0\\.0\\.0\\.0|\\[::\\]):'"
check 'the Service address is on the kind network' "[ -n '$LB1' ] && docker inspect -f '{{(index .NetworkSettings.Networks \"kind\").IPAddress}}' \$(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER) | grep -qx '$LB1'"
check 'status.loadBalancer.ingress[0].ipMode is Proxy' "[ \"\$(kubectl -n $NS get svc storefront-lb -o jsonpath='{.status.loadBalancer.ingress[0].ipMode}')\" = Proxy ]"
check 'the cleanup finalizer is on the Service' "kubectl -n $NS get svc storefront-lb -o jsonpath='{.metadata.finalizers}' | grep -q service.kubernetes.io/load-balancer-cleanup"

echo '## step 4e: deliberate: the chapter'"'"'s manifest on kind, which is refused twice'
# First by the source range (the client is not in 10.0.0.0/16), then, once the
# range admits the client, because allocateLoadBalancerNodePorts is false and
# the emulator sends to node ports. The transcript does not isolate the first
# cause. The tool's source (proxy.go, v0.12.0) enforces the range with
# filter_chain_match source_prefix_ranges on the Envoy listener, so a client
# outside the range matches no filter chain.
run <<'CMD'
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='ranges={.spec.loadBalancerSourceRanges} nodePort={.spec.ports[0].nodePort}{"\n"}'
CMD
run <<'CMD'
curl -sS -m 5 -o /dev/null "http://$LB1/hostname"; echo "curl exit $?"
CMD
check 'a client outside the source range is refused' "! curl -s -m 5 -o /dev/null http://$LB1/hostname"
run <<'CMD'
kubectl -n p10-04-lb-app patch svc storefront-lb --type merge -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"$subnet\"]}}"
CMD
sleep 8
run <<'CMD'
curl -sS -m 5 -o /dev/null "http://$LB1/hostname"; echo "curl exit $?"
CMD
run <<'CMD'
curl -s -m 5 "http://$LB1:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
check 'the chapter manifest has no node port to send to' "[ -z \"\$(kubectl -n $NS get svc storefront-lb -o jsonpath='{.spec.ports[0].nodePort}')\" ] && ! curl -s -m 5 -o /dev/null http://$LB1/hostname"

echo '## step 4f: a Service with node ports, externalTrafficPolicy Cluster, and the exclude label'
cat >lb-demo.yaml <<YAML
apiVersion: v1
kind: Service
metadata:
  name: lb-demo
  namespace: $NS
spec:
  type: LoadBalancer
  selector:
    app: storefront
  ports:
    - name: http
      port: 80
      targetPort: http
YAML
run <<'CMD'
kubectl apply -f lb-demo.yaml
CMD
wait_until 120 sh -c "[ -n \"\$(kubectl -n $NS get svc lb-demo -o jsonpath='{.status.loadBalancer.ingress[0].ip}')\" ]"
LB2=$(kubectl -n "$NS" get svc lb-demo -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
export LB2
sleep 6
run <<'CMD'
kubectl -n p10-04-lb-app get svc lb-demo -o wide
CMD
run <<'CMD'
curl -sS -m 5 "http://$LB2/hostname"; echo
CMD
echo '### the load balancer'"'"'s own view of its backends, with the control plane still labelled'
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
echo '### the label removed, as the cloud-provider-kind README says'
run <<'CMD'
kubectl label node "$CP" node.kubernetes.io/exclude-from-external-load-balancers-
CMD
wait_until 60 sh -c "[ \"\$(curl -s -m 5 http://$LB2:10000/clusters | grep -c '::health_flags::')\" = 2 ]"
sleep 4
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
run <<'CMD'
curl -s -m 5 -X POST "http://$LB2:10000/reset_counters"; for i in $(seq 20); do curl -s -m 5 -o /dev/null "http://$LB2/hostname"; done
CMD
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::cx_total::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
check 'under Cluster both nodes are healthy and both receive connections' "[ \"\$(curl -s -m 5 http://$LB2:10000/clusters | grep '::health_flags::healthy' | wc -l)\" = 2 ] && [ \"\$(curl -s -m 5 http://$LB2:10000/clusters | grep '::cx_total::0\$' | wc -l)\" = 0 ]"

echo '## step 4g: externalTrafficPolicy Local: the health-check node port decides who gets traffic'
run <<'CMD'
kubectl -n p10-04-lb-app patch svc lb-demo --type merge -p '{"spec":{"externalTrafficPolicy":"Local"}}'
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc lb-demo -o jsonpath='externalTrafficPolicy={.spec.externalTrafficPolicy} healthCheckNodePort set={.spec.healthCheckNodePort}{"\n"}' | sed -E 's/set=[0-9]+/set=yes/'
CMD
HCP=$(kubectl -n "$NS" get svc lb-demo -o jsonpath='{.spec.healthCheckNodePort}')
export HCP
wait_until 60 sh -c "curl -s -m 5 http://$LB2:10000/clusters | grep '::health_flags::' | grep -q failed_active_hc"
run <<'CMD'
for n in "$cp_ip" "$wk_ip"; do printf '%s ' "$n"; curl -s -m 5 -o /dev/null -w 'HTTP %{http_code}\n' "http://$n:$HCP/healthz"; done | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
run <<'CMD'
curl -s -m 5 -X POST "http://$LB2:10000/reset_counters"; for i in $(seq 20); do curl -s -m 5 -o /dev/null "http://$LB2/hostname"; done
CMD
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::cx_total::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
check 'under Local the control plane fails its health check and the worker passes' "[ \"\$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://$cp_ip:$HCP/healthz)\" = 503 ] && [ \"\$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://$wk_ip:$HCP/healthz)\" = 200 ]"
echo '### the Pod sees the load balancer, not the client'
run <<'CMD'
curl -s -m 5 "http://$LB2/clientip" | cut -d: -f1 | sed "s/^$LB2\$/the load balancer address ($LB2)/;s/^$gw_ip\$/the client address ($gw_ip)/"
CMD

echo '## step 4h: deliberate: no node healthy, and this load balancer fails closed'
run <<'CMD'
kubectl -n p10-04-lb-app scale deployment storefront --replicas=0
CMD
wait_until 60 sh -c "[ \"\$(curl -s -m 5 http://$LB2:10000/clusters | grep '::health_flags::' | grep -c failed_active_hc)\" = 2 ]"
run <<'CMD'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
CMD
run <<'CMD'
curl -sS -m 5 -o /dev/null "http://$LB2/hostname"; echo "curl exit $?"
CMD
check 'with no healthy node the request fails' "! curl -s -m 5 -o /dev/null http://$LB2/hostname"
run <<'CMD'
kubectl -n p10-04-lb-app scale deployment storefront --replicas=1
CMD
kubectl -n "$NS" rollout status deployment/storefront --timeout=120s >/dev/null 2>&1
wait_until 60 curl -s -m 5 -o /dev/null "http://$LB2/hostname"
run <<'CMD'
curl -sS -m 5 "http://$LB2/hostname" | sed 's/-[a-z0-9]*-[a-z0-9]*$/-<hash>-<id>/'; echo
CMD

echo '## step 4i: loadBalancerClass: the controller leaves the Service alone'
cat >lb-classed.yaml <<YAML
apiVersion: v1
kind: Service
metadata:
  name: lb-classed
  namespace: $NS
spec:
  type: LoadBalancer
  loadBalancerClass: example.com/internal-vip
  selector:
    app: storefront
  ports:
    - name: http
      port: 80
      targetPort: http
YAML
run <<'CMD'
kubectl apply -f lb-classed.yaml
CMD
sleep 15
run <<'CMD'
kubectl -n p10-04-lb-app get svc lb-classed
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc lb-classed -o jsonpath='class={.spec.loadBalancerClass} finalizers={.metadata.finalizers}{"\n"}'
CMD
run <<'CMD'
echo "load balancer containers: $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb | wc -l)"
CMD
check 'the classed Service has no address and no finalizer' "[ -z \"\$(kubectl -n $NS get svc lb-classed -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.metadata.finalizers}')\" ] && [ \"\$(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER | wc -l)\" = 2 ]"

echo '## step 4j: the footprint'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster=p10-04-lb) $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
CMD
run <<'CMD'
cat /proc/pressure/memory
CMD

echo '## step 4k: delete the Services: the finalizer holds each until its load balancer is gone'
run <<'CMD'
kubectl -n p10-04-lb-app delete svc storefront-lb lb-demo lb-classed --wait=true
CMD
wait_until 60 sh -c "[ -z \"\$(docker ps -aq --filter label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER)\" ]"
run <<'CMD'
echo "load balancer containers left: $(docker ps -aq --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb | wc -l)"
CMD
run <<'CMD'
kubectl -n p10-04-lb-app get svc
CMD
check 'no load balancer container is left' "[ -z \"\$(docker ps -aq --filter label=io.x-k8s.cloud-provider-kind.cluster=$CLUSTER)\" ]"

echo '## step 4l: tear down what the lab created'
run <<'CMD'
kind delete cluster --name p10-04-lb
CMD
have_kind=0
run <<'CMD'
kind get clusters | wc -l
CMD

echo "## done: $FAILS check(s) failed"
[ "$FAILS" = 0 ]
