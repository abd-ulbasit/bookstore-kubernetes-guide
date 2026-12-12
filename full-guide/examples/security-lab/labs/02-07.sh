#!/usr/bin/env bash
# Chapter 02.07: the Service data path, read from a node. Tier A (kind).
#
# What it shows. One set of Services (ClusterIP, NodePort, LoadBalancer, a UDP
# Service and an internalTrafficPolicy: Local Service) followed on a node:
# the iptables rules kube-proxy writes (KUBE-SERVICES, KUBE-SVC, KUBE-SEP,
# probability-based endpoint choice) and then the nftables rules (verdict
# maps); EndpointSlice conditions (ready, serving, terminating) through a
# scale-down and a rollout; externalTrafficPolicy and internalTrafficPolicy
# with the source IP the backend sees and the health-check node port;
# conntrack entries for a TCP and a UDP flow; tcpdump inside a Pod's netns, on
# its veth and on the node's eth0, across one DNAT; and a path-MTU black hole
# made on one node, found with ping -M do and fixed three ways. Part B runs the
# same Service on a one-node cluster with no kube-proxy, where Cilium's BPF
# service map replaces the rules, and checks the host for eBPF state left
# behind after that cluster is deleted.
#
# What it creates. Its own kind clusters, in its own kubeconfig file, so no
# other cluster of yours is touched: p02-07-i (one control plane and one
# worker, kube-proxy in iptables mode), then p02-07-n (the same, in nftables
# mode) after p02-07-i is deleted, then p02-07-c (one node, kube-proxy off,
# Cilium) after p02-07-n is deleted. It refuses to run if a cluster of one of
# those names exists, and it checks that the kubectl context starts with kind-.
# Each cluster is built from the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml, and the etcd of
# each has --unsafe-no-fsync: these clusters are disposable and the lab host's
# disk is slow, so the fsync is not worth waiting for. Every workload runs in
# the namespace p02-07-app, labelled restricted, with the baseline fields. Cilium
# installs into kube-system, which the cluster's default exempts, as 12.10 does.
#
# A kind node is a container on the machine that runs kind, and all nodes share
# the host's kernel. The script therefore never writes a host sysctl and never
# fills the conntrack table: it only reads conntrack counters. The one network
# fault it makes (a lower MTU and a dropped ICMP type on one node's own eth0) is
# inside that node's network namespace and is removed in the step that fixes it.
# Packet captures run in a pinned netshoot container that joins a node's network
# namespace (docker run --net container:NODE), because a restricted Pod may not
# hold NET_RAW. Nothing here reaches a cloud: the only outbound calls are the
# downloads of the pinned tools and images.
#
# Tools. Each is downloaded here at a pinned release and checked against the
# SHA-256 published beside it (Cilium's chart is checked against the digest in
# its repository index). Third-party images are pinned by digest. A kind that
# the lab host already has is used only if "kind version" reports the pinned
# release (the lab host keeps node images on an SSD through its own kind);
# otherwise the downloaded one comes first on PATH.
#
# Host needs. A Linux host (the lab reads node kernels), bpftool, and root
# through "sudo -n" (no password prompt), which part B uses to list the eBPF
# programs attached to cgroups. The script checks these before it makes any
# cluster and exits 2 if one is missing, because a missing bpftool would
# otherwise print a count of 0 that reads like a clean host.
#
# Deliberate steps are labelled "deliberate": a request that must be refused,
# a connection that must time out, and the MTU fault itself.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

KIND_V=v0.33.0 HELM_V=v3.22.1 KUBECTL_V=v1.37.2 CILIUM_V=1.20.5
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
AGN=registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
NETSHOOT=nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70 # v0.16
LBIP=192.0.2.10 # a documentation address (RFC 5737): kind has no load-balancer controller, so the lab writes one into the Service status
NS=p02-07-app
CI=p02-07-i CN=p02-07-n CC=p02-07-c

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
# Pre-flight, before anything is created: refuse if any of this lab's three
# cluster names exists, and check what part B needs on the host.
for c in $CI $CN $CC; do
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qE "^$c-(control-plane|worker)\$"; then
    echo "refusing to run: a kind cluster named $c already exists; delete it first" >&2
    exit 2
  fi
done
sudo -n true >/dev/null 2>&1 || { echo "part B needs root through sudo -n (no password prompt)" >&2; exit 2; }
sudo -n bpftool cgroup tree >/dev/null 2>&1 || { echo "sudo -n bpftool cgroup tree fails: part B needs bpftool" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
# Use the host's kind only if it is the pinned release; else the download first.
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
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  *) echo "the lab reads node kernels: it needs a Linux host (got $os-$arch)" >&2; exit 2 ;;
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

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
mkdir bin-kind
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin-kind/kind || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin-kind/kind bin/kubectl bin/helm
docker pull -q "$NETSHOOT" >/dev/null 2>&1; docker pull -q "$AGN" >/dev/null 2>&1
curl -fsSL -o cilium.tgz "https://helm.cilium.io/cilium-$CILIUM_V.tgz"
# the chart has no checksum file: its digest is the one in the repository index
idx=$(curl -fsSL https://helm.cilium.io/index.yaml | awk '/^  - annotations:/{blk=""} {blk=blk"\n"$0} /^    version: '"$CILIUM_V"'$/{print blk}' | grep -m1 '^    digest: ' | awk '{print $2}')
if [ "$(sha256_of cilium.tgz)" = "$CILIUM_SHA" ] && [ "$idx" = "$CILIUM_SHA" ]; then
  echo "cilium chart $CILIUM_V: sha256 ${CILIUM_SHA:0:16}... matches the pin and the digest in the repository index"
else echo "cilium chart: CHECKSUM MISMATCH"; exit 2; fi
echo
run <<'CMD'
kind version; helm version --short; kubectl version --client | head -1
CMD

# A kind config: NAME, kube-proxy MODE, WORKERS (0 or 1), DISABLE-CNI (true or false).
mkconfig() {
  local name=$1 mode=$2 workers=$3 nocni=$4 f=kind-$1.yaml
  cat >"$f" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $name
networking:
  kubeProxyMode: "$mode"
  disableDefaultCNI: $nocni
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
  if [ "$workers" = 1 ]; then printf '  - role: worker\n    image: %s\n' "$NODE_IMAGE" >>"$f"; fi
}

# A cluster of this lab's own: refuse a name that exists, create it, check the context.
mkcluster() {
  local name=$1 wait=${2:-wait}
  if kind get clusters 2>/dev/null | grep -qx "$name"; then
    echo "refusing to run: a kind cluster named $name already exists; delete it first" >&2
    exit 2
  fi
  made="$made $name"
  echo "$ kind create cluster --config kind-$name.yaml"
  kind create cluster --config "kind-$name.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
  case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
  if [ "$wait" = wait ]; then kubectl wait --for=condition=Ready nodes --all --timeout=300s 2>&1 | sed 's/^/  /'; fi
  echo
}

# One Deployment of the web backend (agnhost's netexec: HTTP on 8080, UDP on
# 8081, and a 15 second delay between SIGTERM and exit, so a Pod stays visible
# as terminating). Arguments: NAME REPLICAS TRACK READINESS-PATH.
web_deploy() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  replicas: $2
  selector:
    matchLabels: {app: web, track: $3}
  template:
    metadata:
      labels: {app: web, track: $3}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: $AGN
          args: ["netexec", "--http-port=8080", "--udp-port=8081", "--delay-shutdown=15"]
          ports:
            - {name: http, containerPort: 8080, protocol: TCP}
            - {name: udp, containerPort: 8081, protocol: UDP}
          readinessProbe:
            httpGet: {path: "$4", port: http}
            periodSeconds: 2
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
        - {name: tmp, emptyDir: {}}
YAML
}

# One client Deployment (netshoot, sleeping). NAME, then "cp" to pin it to the
# control-plane node (it tolerates that node's taint) or "wk" to leave it on the worker.
probe_deploy() {
  local place=""
  if [ "$2" = cp ]; then place='
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}'; fi
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      serviceAccountName: probe
      automountServiceAccountToken: false$place
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
        sysctls:
          - {name: net.ipv4.ping_group_range, value: "0 65535"}
      containers:
        - name: probe
          # nicolaka/netshoot:v0.16
          image: $NETSHOOT
          command: ["sleep", "86400"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
}

# A Service of this lab: NAME, then the rest of its spec after "selector: {app: web}".
svc() { printf -- '---\napiVersion: v1\nkind: Service\nmetadata: {name: %s, namespace: %s}\nspec:\n  selector: {app: web}\n%s\n' "$1" "$NS" "$2"; }

# The workloads and Services every cluster gets. All Services select app=web.
{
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
metadata: {name: probe, namespace: $NS}
automountServiceAccountToken: false
---
YAML
  web_deploy web 3 stable /healthz; echo ---
  probe_deploy probe-cp cp; echo ---
  probe_deploy probe-wk wk
  svc web '  ports:
    - {name: http, port: 80, targetPort: http}'
  svc web-udp '  ports:
    - {name: udp, port: 8081, targetPort: udp, protocol: UDP}'
  svc web-np '  type: NodePort
  ports:
    - {name: http, port: 80, targetPort: http, nodePort: 30080}'
  svc web-lb '  type: LoadBalancer
  externalTrafficPolicy: Local
  healthCheckNodePort: 30082
  ports:
    - {name: http, port: 80, targetPort: http, nodePort: 30081}'
  svc web-local '  internalTrafficPolicy: Local
  ports:
    - {name: http, port: 80, targetPort: http}'
  cat <<YAML
---
# Default deny for ingress, then one explicit allow: the web ports from any
# source, because NodePort and LoadBalancer clients are outside the cluster.
# Egress policy is 02.06's subject and is not needed to read the data path.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-web, namespace: $NS}
spec:
  podSelector:
    matchLabels: {app: web}
  policyTypes: [Ingress]
  ingress:
    - ports:
        - {protocol: TCP, port: 8080}
        - {protocol: UDP, port: 8081}
YAML
} >app.yaml

# Apply app.yaml, wait for the Pods, and put an address in web-lb's status.
deploy_app() {
  run <<'CMD'
kubectl apply -f app.yaml | sed 's/ \(created\|configured\)$//' | sort | tr '\n' ' '; echo
CMD
  for d in web probe-cp probe-wk; do kubectl -n $NS rollout status deploy/$d --timeout=240s >/dev/null 2>&1; done
  run <<'CMD'
kubectl -n p02-07-app get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,NODE:.spec.nodeName,IP:.status.podIP
CMD
  run <<'CMD'
kubectl -n p02-07-app patch svc web-lb --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"192.0.2.10"}]}}}'
CMD
  sleep 3
}

# Memory of the node containers and the host's memory pressure.
footprint() {
  run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p02-07-')
CMD
  run <<'CMD'
cat /proc/pressure/memory
CMD
}

##############################################################################
echo '## part A: iptables mode on a control plane and a worker'

echo '## step 2: cluster p02-07-i, kube-proxy in iptables mode'
mkconfig $CI iptables 1 false
mkcluster $CI
CP=$CI-control-plane WK=$CI-worker
CPIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $CP)
WKIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $WK)
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,INTERNAL-IP:.status.addresses[0].address
CMD
run <<'CMD'
kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | awk '/^conntrack:/{p=1} /^[a-zA-Z]/ && !/^conntrack:/{p=0} p || /^mode:|^metricsBindAddress:/'
CMD
run <<'CMD'
docker exec $WK curl -s localhost:10249/proxyMode; echo
CMD
run <<'CMD'
kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 | grep -m2 -E 'Using iptables|iptables'  | sed -E 's/^[IWE][0-9]{4} [0-9:.]+ +[0-9]+ //'
CMD

echo '## step 3: the namespace, the backends, the clients and five Services'
deploy_app
run <<'CMD'
kubectl -n p02-07-app get svc -o custom-columns=NAME:.metadata.name,TYPE:.spec.type,CLUSTER-IP:.spec.clusterIP,PORT:.spec.ports[0].port,NODEPORT:.spec.ports[0].nodePort,EXTERNAL:.status.loadBalancer.ingress[0].ip,EXT-POLICY:.spec.externalTrafficPolicy,INT-POLICY:.spec.internalTrafficPolicy
CMD

echo '## step 4: a ClusterIP followed through the nat table: KUBE-SERVICES, KUBE-SVC, KUBE-SEP'
run <<'CMD'
docker exec $WK iptables-save -t nat | grep -E '^-A (PREROUTING|OUTPUT|POSTROUTING) .*-j KUBE-'
CMD
run <<'CMD'
LINE=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SERVICES .*p02-07-app/web:http cluster IP'); echo "$LINE"
SVC=${LINE##* }
CMD
run <<'CMD'
docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | sed 's/ -m comment --comment "[^"]*"//'
CMD
run <<'CMD'
for sep in $(docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | grep -o 'KUBE-SEP-[A-Z0-9]*'); do docker exec $WK iptables-save -t nat | grep -E "^-A $sep " | sed 's/ -m comment --comment "[^"]*"//'; done
CMD
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
CMD

echo '## step 5: a NodePort and a LoadBalancer Service in the same table'
run <<'CMD'
docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-NODEPORTS .*web-np'
EXT=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-NODEPORTS .*web-np' | grep -o 'KUBE-EXT-[A-Z0-9]*' | head -1)
CMD
run <<'CMD'
docker exec $WK iptables-save -t nat | grep -E "^-A $EXT " | sed 's/ -m comment --comment "[^"]*"//'
CMD
run <<'CMD'
LINE=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SERVICES .*web-lb:http loadbalancer IP'); echo "$LINE"
LB=${LINE##* }
CMD
run <<'CMD'
docker exec $WK iptables-save -t nat | grep -E "^-A $LB " | sed 's/ -m comment --comment "[^"]*"//'
docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SVL-' | sed 's/ -m comment --comment "[^"]*"//' | head -3
CMD
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 3 http://192.0.2.10/hostname; echo
CMD
run <<'CMD'
docker run --rm --net container:$WK $NETSHOOT curl -s -m 3 http://127.0.0.1:30080/hostname; echo " exit=$?"
CMD

echo '## step 6: EndpointSlices, their conditions, and what kube-proxy programs from them'
run <<'CMD'
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=NAME:.metadata.name,MANAGED-BY:.metadata.labels.endpointslice\.kubernetes\.io/managed-by,TYPE:.addressType,PORT:.ports[0].port,READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
CMD
# A fourth Pod with the web labels whose readiness probe can never pass
# (the probe path makes netexec answer 503).
web_deploy web-broken 1 broken '/echo?msg=no&code=503' >web-broken.yaml
echo '## step 6a: a Pod that is not ready is in the slice, and not in the rules'
run <<'CMD'
kubectl apply -f web-broken.yaml; sleep 12
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=ENDPOINTS:.endpoints[*].addresses[0],READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
echo "backends in the KUBE-SVC chain: $(docker exec $WK iptables-save -t nat | grep -cE "^-A $SVC .*-j KUBE-SEP")"
CMD
echo '## step 6b: scale down by one: the Pod keeps serving while it terminates, and kube-proxy stops sending to it'
run <<'CMD'
kubectl -n p02-07-app scale deploy/web --replicas=2; sleep 3
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | grep -v 'MARK-MASQ' | sed 's/ -m comment --comment "[^"]*"//'
CMD
run <<'CMD'
sleep 20
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
CMD
echo '## step 6c: a rolling restart, sampled every 2 seconds'
run <<'CMD'
kubectl -n p02-07-app scale deploy/web --replicas=3 >/dev/null
kubectl -n p02-07-app rollout status deploy/web --timeout=120s >/dev/null
kubectl -n p02-07-app delete deploy/web-broken >/dev/null
kubectl -n p02-07-app wait --for=delete pod -l track=broken --timeout=90s >/dev/null
kubectl -n p02-07-app rollout restart deploy/web >/dev/null
for i in $(seq 1 12); do
  printf 't=%02ds ' $((i*2))
  kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}/{.conditions.serving}/{.conditions.terminating}{"\n"}{end}' | sort | uniq -c | awk '{printf "%s x ready/serving/terminating=%s   ", $1, $2}'
  echo
  sleep 2
done
kubectl -n p02-07-app rollout status deploy/web --timeout=120s
CMD

echo '## step 6d: how often kube-proxy has programmed the rules, from its metrics port'
run <<'CMD'
docker exec $WK curl -s localhost:10249/metrics | grep -E '^kubeproxy_sync[a-z_]*_(sum|count)[ {]|^kubeproxy_sync_proxy_rules_endpoint_changes_total ' | cut -c1-110
CMD
echo '## step 7: traffic policies, and the source IP the backend sees'
run <<'CMD'
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$WKIP:30080/clientip; echo
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$CPIP:30080/clientip; echo
CMD
run <<'CMD'
kubectl -n p02-07-app patch svc web-np -p '{"spec":{"externalTrafficPolicy":"Local"}}'; sleep 3
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$WKIP:30080/clientip; echo
docker exec $WK iptables-save -t nat | grep -E "^-A $EXT " | sed 's/ -m comment --comment "[^"]*"//'
CMD
echo '## step 7a (deliberate): a Local NodePort on the node that has no endpoint drops the request'
run <<'CMD'
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$CPIP:30080/clientip; echo "exit=$?"
CMD
run <<'CMD'
docker run --rm --network kind $NETSHOOT curl -s -m 5 -w ' HTTP %{http_code}\n' http://$WKIP:30082/healthz
docker run --rm --network kind $NETSHOOT curl -s -m 5 -w ' HTTP %{http_code}\n' http://$CPIP:30082/healthz
CMD
echo '## step 7b: internalTrafficPolicy: Local, from a Pod on the node with endpoints and from one on the node without'
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 5 http://web-local/hostname; echo
CMD
echo '## step 7c (deliberate): the same Service from the control-plane node, which has no endpoint'
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 http://web-local/hostname; echo "exit=$?"
CMD

echo '## step 8: conntrack entries for a TCP flow and a UDP flow'
CIP=$(kubectl -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
UIP=$(kubectl -n $NS get svc web-udp -o jsonpath='{.spec.clusterIP}')
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w '%{http_code}\n' http://web/hostname
docker exec $CP conntrack -L -p tcp -d $CIP 2>&1 | head -3
CMD
run <<'CMD'
VICTIM=$(kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo hostname | nc -u -w1 -p 40000 web-udp 8081')
echo "answered by: $VICTIM"
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
CMD
run <<'CMD'
kubectl -n p02-07-app delete pod $VICTIM --wait=false; sleep 8
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
CMD
run <<'CMD'
kubectl -n p02-07-app wait --for=delete pod/$VICTIM --timeout=60s; sleep 2
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo hostname | nc -u -w1 -p 40000 web-udp 8081'; echo
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
CMD
run <<'CMD'
docker exec $CP sh -c 'echo "entries in this netns: $(cat /proc/sys/net/netfilter/nf_conntrack_count)   table limit: $(cat /proc/sys/net/netfilter/nf_conntrack_max)"; conntrack -C'
CMD
run <<'CMD'
docker exec $CP conntrack -S | head -2
CMD

PROBE=$(kubectl -n $NS get pod -l app=probe-cp -o jsonpath='{.items[0].metadata.name}')
SB=$(docker exec $CP crictl pods --name "$PROBE" -q)
PPID_=$(docker exec $CP crictl inspectp --output go-template --template '{{.info.pid}}' "$SB")
IFL=$(kubectl -n $NS exec "$PROBE" -- cat /sys/class/net/eth0/iflink)
VETH=$(docker exec $CP ip -o link | awk -F': ' -v n="$IFL" '$1==n{print $2}' | cut -d@ -f1)
echo '## step 9: a restricted Pod cannot hold NET_RAW, so the capture runs beside the Pod'
echo '## step 9a (deliberate): an ephemeral debug container with network capabilities is refused'
run <<'CMD'
kubectl -n p02-07-app debug $PROBE --image=$NETSHOOT --profile=netadmin --target=probe -- sleep 60 2>&1 | cut -c1-420
CMD
echo '## step 9b: find the Pod'"'"'s network namespace and its veth on the node'
run <<'CMD'
echo "pid of the Pod's sandbox on the node: $PPID_"
kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo "eth0 in the Pod: index $(cat /sys/class/net/eth0/ifindex), peer index $(cat /sys/class/net/eth0/iflink), mtu $(cat /sys/class/net/eth0/mtu)"'
echo "the peer on the node: $VETH"
CMD
echo '## step 9c: one request to a ClusterIP, seen inside the Pod'"'"'s network namespace'
run <<'CMD'
docker run --rm --privileged --pid container:$CP --net container:$CP $NETSHOOT nsenter -t $PPID_ -n tcpdump -Z root -nn -l -i eth0 -c 6 'tcp port 80' > cap-ns.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-ns.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-ns.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
CMD
echo '## step 9d: the same request on the Pod'"'"'s veth, still addressed to the ClusterIP'
run <<'CMD'
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i $VETH -c 6 'tcp port 80' > cap-veth.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-veth.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-veth.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
CMD
echo '## step 9e: the same request on the node'"'"'s eth0, after the DNAT: the backend Pod IP and port 8080'
run <<'CMD'
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i eth0 -c 6 'tcp port 8080' > cap-eth0.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-eth0.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-eth0.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
CMD

echo '## step 10: an MTU black hole on the worker node, found and fixed'
BIG=$(head -c 6000 /dev/zero | tr '\0' x)
WEBIP=$(kubectl -n $NS get pod -l app=web -o jsonpath='{.items[0].status.podIP}')
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'small %{http_code}, %{size_download} bytes\n' http://web/hostname
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
CMD
MTU0=$(docker exec $WK cat /sys/class/net/eth0/mtu) # the MTU the node starts with, restored in step 10g
echo '## step 10a (deliberate): the worker'"'"'s eth0 gets a lower MTU and the node drops the ICMP that would say so'
run <<'CMD'
docker exec $WK ip link set dev eth0 mtu 1400
docker exec $WK iptables -A OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
docker exec $WK ip -br link show eth0 | awk '{print $1, $2}'; docker exec $WK cat /sys/class/net/eth0/mtu
CMD
echo '## step 10b: small requests work and large ones hang'
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'small %{http_code}, %{size_download} bytes\n' http://web/hostname
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"; echo "exit=$?"
CMD
echo '## step 10c: find the size that fits, with DF set, by pinging the control-plane node from a Pod on the worker'
run <<'CMD'
for s in 1472 1400 1372 1373; do printf 'payload %s: ' $s; kubectl -n p02-07-app exec deploy/probe-wk -- ping -M do -c 1 -W 2 -s $s $CPIP 2>&1 | grep -E 'received|bytes from' | tr '\n' ' '; echo; done
CMD
echo '## step 10d: the large segments leave the Pod and never reach the wire'
run <<'CMD'
docker run --rm --net container:$WK --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i any -c 4 "tcp src port 8080 and greater 1400" > cap-mtu.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-mtu.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 4 -o /dev/null "http://web/echo?msg=$BIG"
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-mtu.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-120
CMD
echo '## step 10e: fix 1, clamp the MSS of the SYN so the server never sends a segment above 1360 bytes'
run <<'CMD'
docker exec $WK iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
docker exec $WK iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 4 -o /dev/null -w 'large, clamp removed %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
CMD
echo '## step 10f: fix 2, let the ICMP through: the server learns the path MTU and resends smaller segments'
run <<'CMD'
docker exec $WK iptables -D OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 8 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
CMD
echo '## step 10g: fix 3, the real one: make the MTU the same on both ends'
run <<'CMD'
docker exec $WK ip link set dev eth0 mtu $MTU0
docker exec $WK cat /sys/class/net/eth0/mtu
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
CMD
footprint
echo '## step 11: delete cluster p02-07-i before the next one starts'
run <<'CMD'
kind delete cluster --name p02-07-i 2>&1 | grep -E 'Deleted|Deleting'
CMD

##############################################################################
echo '## part A, again: nftables mode'
echo '## step 12: cluster p02-07-n, kube-proxy in nftables mode'
mkconfig $CN nftables 1 false
mkcluster $CN
CP=$CN-control-plane WK=$CN-worker
run <<'CMD'
docker exec $WK curl -s localhost:10249/proxyMode; echo
CMD
echo '## step 13: the same namespace and Services'
deploy_app
echo '## step 14: iptables sees none of it; the rules are in one nftables table'
run <<'CMD'
echo "KUBE-SVC chains in iptables-save: $(docker exec $WK iptables-save | grep -c KUBE-SVC)"
docker exec $WK nft list tables
echo "lines in nft list table ip kube-proxy: $(docker exec $WK nft list table ip kube-proxy | wc -l)"
CMD
run <<'CMD'
docker exec $WK nft list table ip kube-proxy | grep -E '^\s+(chain|map|set) ' | sed -E 's/(service|endpoint)-[0-9A-Z]{8}-/\1-<hash>-/' | sort | uniq -c | sort -rn
CMD
echo '## step 15: a ClusterIP in nftables: one map lookup picks the Service, one vmap picks the endpoint'
run <<'CMD'
docker exec $WK nft list chain ip kube-proxy services
CMD
run <<'CMD'
docker exec $WK nft list map ip kube-proxy service-ips | grep -E 'type|comment|web/tcp|web-np/tcp'
SVC=$(docker exec $WK nft list table ip kube-proxy | grep -o 'service-[0-9A-Z]*-p02-07-app/web/tcp/http' | head -1)
echo "chain: $SVC"
CMD
run <<'CMD'
docker exec $WK nft list chain ip kube-proxy $SVC
CMD
run <<'CMD'
kubectl -n p02-07-app scale deploy/web --replicas=2 >/dev/null; sleep 4
docker exec $WK nft list chain ip kube-proxy $SVC
kubectl -n p02-07-app scale deploy/web --replicas=3 >/dev/null; kubectl -n p02-07-app rollout status deploy/web --timeout=120s >/dev/null; sleep 4
docker exec $WK nft list chain ip kube-proxy $SVC
CMD
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
CMD
echo '## step 16: NodePort and LoadBalancer in nftables'
run <<'CMD'
docker exec $WK nft list map ip kube-proxy service-nodeports
CMD
run <<'CMD'
docker exec $WK nft list map ip kube-proxy service-ips | grep -E '192.0.2.10'
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 3 http://192.0.2.10/hostname; echo
CMD
echo '## step 16a (deliberate): in nftables mode a NodePort is not open on the loopback address'
run <<'CMD'
docker run --rm --net container:$WK $NETSHOOT curl -s -m 3 http://127.0.0.1:30080/hostname; echo "exit=$?"
docker run --rm --network kind $NETSHOOT curl -s -m 3 http://$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $WK):30080/hostname; echo
CMD
footprint
echo '## step 17: delete cluster p02-07-n before the next one starts'
run <<'CMD'
kind delete cluster --name p02-07-n 2>&1 | grep -E 'Deleted|Deleting'
CMD

##############################################################################
echo '## part B: no kube-proxy, Cilium on a one-node cluster'
echo '## step 18: what the host has before the cluster exists'
run <<'CMD'
echo "Cilium socket programs attached to a cgroup on the host: $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_')"
echo "Cilium network devices on the host: $(ip -br link | grep -cE 'cilium|lxc')"
CMD
echo '## step 19: cluster p02-07-c, no default CNI, kube-proxy off, one node'
mkconfig $CC none 0 true
mkcluster $CC nowait
CP=$CC-control-plane
run <<'CMD'
kubectl get nodes
echo "kube-proxy Pods: $(kubectl -n kube-system get pods -l k8s-app=kube-proxy --no-headers 2>/dev/null | wc -l)"
CMD
run <<'CMD'
helm template cilium cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set k8sServiceHost=$CP --set k8sServicePort=6443 --set ipam.mode=kubernetes | grep -o 'image: "[^"]*"' | sed 's/@sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/@sha256:\1.../' | sort -u
CMD
run <<'CMD'
helm install cilium cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=$CP --set k8sServicePort=6443 --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 2>&1 | head -3
CMD
run <<'CMD'
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl -n kube-system get pods --no-headers | awk '{print $1, $2, $3}' 
CMD
echo '## step 20: the agent runs in kube-proxy replacement mode'
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'KubeProxyReplacement|Hubble|Cilium:'
CMD
run <<'CMD'
echo "host cgroup namespace:  $(readlink /proc/self/ns/cgroup)"
echo "node cgroup namespace:  $(docker exec $CP readlink /proc/self/ns/cgroup)"
CMD
echo '## step 21: the same Services, now served from BPF maps'
deploy_app
CIP=$(kubectl -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
run <<'CMD'
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
CMD
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | grep -A2 " $CIP:80/TCP"
CMD
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list | grep -E "^SERVICE ADDRESS|$CIP:80/TCP" | head -6
CMD
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list | grep -E "30080|30081|192.0.2.10" | sort | head -8
CMD
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list --backends | head -5
CMD
echo '## step 21b: with socket load balancing the Pod already connects to the backend: no packet is addressed to the ClusterIP'
run <<'CMD'
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i any -c 3 "tcp port 8080 or host $CIP" > cap-cilium.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-cilium.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-cilium.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-120
CMD
echo '## step 22: no kube-proxy rules on the node'
run <<'CMD'
echo "KUBE-SVC chains in iptables-save: $(docker exec $CP iptables-save | grep -c KUBE-SVC)"
echo "kube-proxy table in nft:          $(docker exec $CP nft list tables | grep -c kube-proxy)"
docker exec $CP crictl ps -q --name kube-proxy | wc -l
CMD
footprint
run <<'CMD'
docker exec $CP crictl stats --output table 2>/dev/null | awk 'NR==1 || /cilium|etcd|apiserver|coredns/' | cut -c1-110
CMD
CID=$(docker inspect -f '{{.Id}}' $CP)
echo '## step 23: the node cgroup carries Cilium programs while the cluster exists'
run <<'CMD'
sudo -n bpftool cgroup tree 2>/dev/null | grep -A8 "docker-$CID" | grep -E 'cil_' | awk '{print $2, $NF}' | sort | uniq -c
CMD
echo '## step 24: delete cluster p02-07-c, then check the host for what it left behind'
run <<'CMD'
kind delete cluster --name p02-07-c 2>&1 | grep -E 'Deleted|Deleting'
CMD
run <<'CMD'
echo "programs under the old node's cgroup:                 $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c "docker-$CID")"
echo "Cilium socket programs attached on the host:          $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_')"
echo "Cilium network devices on the host:                   $(ip -br link | grep -cE 'cilium|lxc')"
echo "node containers left:                                 $(docker ps -a --format '{{.Names}}' | grep -c '^p02-07-')"
CMD
run <<'CMD'
for c in p02-07-i p02-07-n p02-07-c; do kind get clusters 2>/dev/null | grep -x $c; done; echo "clusters of this lab left: $(kind get clusters 2>/dev/null | grep -c '^p02-07-')"
CMD
