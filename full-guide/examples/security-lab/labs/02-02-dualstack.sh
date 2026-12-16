#!/usr/bin/env bash
# Lab 02.02, extension: address planning, dual-stack, ServiceCIDR and traffic
# distribution, steps 6a to 6l. Tier A (kind).
#
# What it shows. (1) The address plan of a dual-stack kind cluster, read back
# from the cluster and checked with arithmetic. (2) Services with both address
# families, one, or the order reversed; A and AAAA answers; a request over IPv6;
# the change the API refuses (the primary family of a Service). (3) A Service
# range that runs full (deliberate), a ServiceCIDR that extends it with no API
# server restart, and the finalizer that keeps a ServiceCIDR while a Service
# uses it (deliberate). (4) spec.trafficDistribution with PreferSameZone,
# PreferSameNode and the deprecated PreferClose: the hints in the
# EndpointSlices, where 60 requests from each of two clients land, the hot spot
# a zone with one Pod gets, and the fallback when a zone has no Pod. (5)
# internalTrafficPolicy: Local on the same layout, answered on the node that
# has an endpoint, against PreferSameNode, which also answers a client whose
# node has none (the Local timeout itself is chapter 02.07, step 7c).
#
# What it creates. Its own kind cluster, p02-02-ds (one control plane, two
# workers labelled zone-a and zone-b by hand, since kind has no zones), in its
# own kubeconfig file, so no cluster of yours is touched. It refuses to run if a
# cluster of that name exists, and checks that the kubectl context starts with
# kind-. In it: namespace p02-02-ds, labelled restricted, with three server
# Pods and two client Pods that carry the section 1 baseline. No NetworkPolicy
# is applied: chapter 02.06, which teaches it, comes later. The cluster is
# deleted at the end. Nothing here reaches a cloud account.
#
# The cluster. Pod range 10.244.0.0/16 and fd00:10:244::/56; Service range
# 10.96.0.0/28 and fd00:10:96::/112 (the IPv4 range is small on purpose, so
# that it can run full). etcd runs with unsafe-no-fsync: the cluster is
# disposable and the lab host's disk is slow. Never set it on a cluster whose
# data you need. kind puts IPv6 inside the node containers, so the Docker host
# must support IPv6 (sysctl net.ipv6.conf.all.disable_ipv6 is 0).
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the SHA-256 published beside it. The image is pinned by digest. docker, curl,
# jq, python3 and awk come from the machine. The steps that fail on purpose are
# labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
LET=(a b c d e f g h i j k l m n o p q r s t u v w x y z); STEP=0
step() { echo "## step 6${LET[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p02-02-ds
NS=p02-02-ds
KIND_V=v0.33.0 KUBECTL_V=v1.37.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
AGNHOST=registry.k8s.io/e2e-test-images/agnhost@sha256:bca0907778bb7505ffc553c3cc7ff58d0d532ba5529797546e080e931b25d062 # 2.68.0
W1=$CLUSTER-worker W2=$CLUSTER-worker2

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in jq python3 curl; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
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
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published value" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

# ---- manifests -------------------------------------------------------------
# The section 1 baseline, as the Pod-level and container-level lines every
# workload below carries.
PODSEC='      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'
CTRSEC='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}'
TMPVOL='      volumes: [{name: tmp, emptyDir: {}}]'
RES='resources: {requests: {cpu: 20m, memory: 24Mi}, limits: {memory: 64Mi}}'
# web_yaml NAME PLACE ZONE REPLICAS: the server. agnhost netexec answers
# /hostname with the Pod's name and /clientip with the caller's address, on
# both families, since Go listens on :8080 for IPv4 and IPv6.
web_yaml() { cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: $NS}
spec:
  replicas: $4
  selector: {matchLabels: {app: web, place: $2}}
  template:
    metadata: {labels: {app: web, place: $2}}
    spec:
$PODSEC
      nodeSelector: {topology.kubernetes.io/zone: $3}
      containers:
        - name: app
          image: $AGNHOST
          args: [netexec, --http-port=8080, --udp-port=-1]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {httpGet: {path: /hostname, port: http}, periodSeconds: 2}
          $CTRSEC
          $RES
          volumeMounts: [{name: tmp, mountPath: /tmp}]
$TMPVOL
EOF
}
# client_yaml NAME NODE: a Pod that only waits, to run curl from.
client_yaml() { cat <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: client}}
spec:
${PODSEC//      /  }
  nodeName: $2
  containers:
    - name: app
      image: $AGNHOST
      args: [pause]
      $CTRSEC
      $RES
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
EOF
}
# svc_yaml NAME SELECTOR EXTRA-SPEC-LINES: a ClusterIP Service on port 80.
svc_yaml() { cat <<EOF
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS}
spec:
  selector: {$2}
  ports: [{name: http, port: 80, targetPort: http}]
$3
EOF
}
# tally CLIENT SERVICE: 60 requests from CLIENT, counted by the Pod that answered.
tally() {
  kubectl -n $NS get pods -l app=web -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}' > "$work/podnode"
  echo "60 requests from $1 to $2:"
  kubectl -n $NS exec "$1" -- sh -c "for i in \$(seq 60); do curl -s -m 3 http://$2/hostname; echo; done" | sort | uniq -c |
    awk 'NR==FNR{n[$1]=$2; next} NF==1{print $0, "(no answer)"; next} {sub(/^p02-02-ds-/,"",n[$2]); print $0, "on", n[$2]}' "$work/podnode" -
}
# hints SERVICE: where the EndpointSlice controller told kube-proxy to send each endpoint's traffic.
hints() {
  kubectl -n $NS get endpointslice -l kubernetes.io/service-name=$1 -o json |
    jq -r '.items[] | select(.addressType=="IPv4") | .endpoints[] | "\(.nodeName|sub("^p02-02-ds-";"")) zone=\(.zone) hints=\(.hints // "none" | tojson)"' | sort
}
# wait_hints SERVICE KEY WANT: wait until the slices have (1) or lack (0) hints of kind KEY, then let kube-proxy sync.
wait_hints() { wait_until 90 sh -c "kubectl -n $NS get endpointslice -l kubernetes.io/service-name=$1 -o json | jq -e '([.items[].endpoints[].hints.$2 // empty] | length > 0) == ($3 == 1)'"; sleep 6; }
dist() { kubectl -n $NS patch svc "$1" --type merge -p "{\"spec\":{\"trafficDistribution\":$2}}"; }

# =============================================================================
step 'the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
each <<'CMD'
kind version; kubectl version --client | head -1
CMD

step 'a dual-stack kind cluster of its own: one control plane, two workers in two zones, etcd without fsync'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
networking:
  ipFamily: dual
  podSubnet: "10.244.0.0/16,fd00:10:244::/56"
  # Small on purpose, so that step 6f can fill it. kubeadm's default is /12.
  serviceSubnet: "10.96.0.0/28,fd00:10:96::/112"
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
    labels: {topology.kubernetes.io/zone: zone-a}
  - role: worker
    image: $NODE_IMAGE
    labels: {topology.kubernetes.io/zone: zone-b}
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
# On a busy host the control plane can miss kubeadm's first deadline; the cluster
# is deleted and created again, up to three attempts, and each failure is shown.
run <<'CMD'
for try in 1 2 3; do
  kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1 && break
  echo "attempt $try failed: $(grep -m1 -E '^(ERROR|error)' kind.log | cut -c1-200)"
  kind delete cluster --name p02-02-ds >/dev/null 2>&1
done
grep -E 'Creating cluster|Set kubectl context' kind.log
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
kubectl get nodes -L topology.kubernetes.io/zone
kubectl version -o json | jq -r '.serverVersion.gitVersion'
CMD

step 'the address plan, read back from the cluster and checked with arithmetic'
run <<'CMD'
kubectl get nodes -o custom-columns='NODE:.metadata.name,POD RANGES:.spec.podCIDRs[*],NODE IPS:.status.addresses[?(@.type=="InternalIP")].address,MAX PODS:.status.capacity.pods'
CMD
run <<'CMD'
kubectl -n kube-system get pod -l component=kube-controller-manager -o json | jq -r '.items[0].spec.containers[0].command[]' | grep -E 'cidr|service-cluster'
kubectl -n kube-system get pod -l component=kube-apiserver -o json | jq -r '.items[0].spec.containers[0].command[]' | grep -E 'service-cluster'
CMD
run <<'CMD'
python3 -I - <<'PY'
import ipaddress as ip
for label, pods, node_mask in (("IPv4", "10.244.0.0/16", 24), ("IPv6", "fd00:10:244::/56", 64)):
    p = ip.ip_network(pods)
    print(f"{label} pods {pods}: {2**(node_mask-p.prefixlen)} node ranges of /{node_mask}, {2**(p.max_prefixlen-node_mask)} addresses each")
for svc in ("10.96.0.0/28", "fd00:10:96::/112"):
    print(f"services {svc}: {ip.ip_network(svc).num_addresses} addresses")
# Each plan is (Pod range, Service range, node network). The node network is
# the Docker network of kind here, a VPC or host subnet elsewhere.
plan = {"a": ("10.244.0.0/16", "10.96.0.0/16", "172.18.0.0/16"), "b": ("10.244.0.0/16", "10.96.0.0/16", "172.18.0.0/16"), "c": ("10.245.0.0/16", "10.97.0.0/16", "172.19.0.0/16")}
own = [ip.ip_network(r) for r in plan["a"]]
print("cluster a, its own three ranges:", "overlap" if any(p.overlaps(q) for i, p in enumerate(own) for q in own[i+1:]) else "no overlap")
# Two clusters that both keep the defaults cannot be joined; a plan with room can.
for x, y in (("a", "b"), ("a", "c")):
    clash = [ip.ip_network(p).overlaps(ip.ip_network(q)) for p in plan[x] for q in plan[y]]
    print(f"clusters {x} and {y}: {'overlap' if any(clash) else 'no overlap'}")
PY
CMD
run <<'CMD'
kubectl get servicecidr
kubectl get ipaddress
CMD

step 'a restricted namespace, three servers in two zones, two clients, and Services with one or both families'
kubectl create namespace $NS >/dev/null
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=latest \
  pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=latest >/dev/null
{ web_yaml web-a a zone-a 2; echo ---; web_yaml web-b b zone-b 1; echo ---; client_yaml client-a $W1; echo ---; client_yaml client-b $W2; } > workloads.yaml
{ svc_yaml web 'app: web' '  ipFamilyPolicy: PreferDualStack'; echo ---
  svc_yaml web-default 'app: web' ''; echo ---
  svc_yaml web-v6first 'app: web' '  ipFamilyPolicy: PreferDualStack
  ipFamilies: [IPv6, IPv4]'; } > services.yaml
run <<'CMD'
kubectl apply -f workloads.yaml -f services.yaml
kubectl -n p02-02-ds wait --for=condition=Ready pod --all --timeout=420s || kubectl -n p02-02-ds get events --sort-by=.lastTimestamp | tail -8
CMD
run <<'CMD'
kubectl -n p02-02-ds get pods -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,POD IPS:.status.podIPs[*].ip'
CMD
run <<'CMD'
kubectl -n p02-02-ds get svc -o custom-columns='SERVICE:.metadata.name,POLICY:.spec.ipFamilyPolicy,FAMILIES:.spec.ipFamilies[*],CLUSTER IPS:.spec.clusterIPs[*]'
CMD
run <<'CMD'
kubectl -n p02-02-ds get endpointslice -l kubernetes.io/service-name=web -o custom-columns='SLICE TYPE:.addressType,ENDPOINTS:.endpoints[*].addresses[*]'
CMD
run <<'CMD'
kubectl -n p02-02-ds exec client-a -- dig +short A web.p02-02-ds.svc.cluster.local
kubectl -n p02-02-ds exec client-a -- dig +short AAAA web.p02-02-ds.svc.cluster.local
CMD
V6=$(kubectl -n $NS get svc web -o jsonpath='{.spec.clusterIPs[1]}')
export V6
run <<'CMD'
kubectl -n p02-02-ds exec client-a -- curl -s -m 5 -g -6 "http://[$V6]:80/clientip"; echo
CMD

step 'the primary family of a Service cannot change (deliberate), but a second family can be added'
run <<'CMD'
kubectl -n p02-02-ds patch svc web-default --type merge -p '{"spec":{"ipFamilies":["IPv6"]}}'
CMD
run <<'CMD'
kubectl -n p02-02-ds patch svc web-default --type merge -p '{"spec":{"ipFamilyPolicy":"PreferDualStack"}}'
kubectl -n p02-02-ds get svc web-default -o custom-columns='SERVICE:.metadata.name,POLICY:.spec.ipFamilyPolicy,FAMILIES:.spec.ipFamilies[*],CLUSTER IPS:.spec.clusterIPs[*]'
CMD

step 'the Service range runs full (deliberate)'
run <<'CMD'
n=0
for i in $(seq 1 30); do
  out=$(kubectl -n p02-02-ds create service clusterip fill-$i --tcp=80 -o jsonpath='{.spec.clusterIP}' 2>&1)
  case "$out" in [0-9]*) n=$((n+1)) ;; *) echo "$n Services created, then: $out"; break ;; esac
done
CMD

step 'a ServiceCIDR extends the range with no restart of the API server'
cat > servicecidr.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: ServiceCIDR
metadata: {name: p02-02-extra}
spec:
  cidrs: ["10.97.0.0/24"]
YAML
run <<'CMD'
cat servicecidr.yaml
kubectl apply -f servicecidr.yaml
kubectl wait --for=condition=Ready servicecidr/p02-02-extra --timeout=60s
kubectl get servicecidr
CMD
svc_yaml web-ext 'app: web' '' | kubectl apply -f - >/dev/null
EXT=$(kubectl -n $NS get svc web-ext -o jsonpath='{.spec.clusterIP}')
export EXT
# kube-proxy programs a new Service within a few seconds; a request sent at once can time out.
wait_until 60 kubectl -n $NS exec client-b -- curl -sf -m 3 "http://$EXT/hostname"
run <<'CMD'
kubectl -n p02-02-ds get svc web-ext -o custom-columns='SERVICE:.metadata.name,CLUSTER IP:.spec.clusterIP'
kubectl get ipaddress "$EXT" -o custom-columns='IPADDRESS:.metadata.name,PARENT:.spec.parentRef.name'
kubectl -n p02-02-ds exec client-b -- curl -s -m 5 "http://$EXT/hostname"; echo
CMD

step 'a ServiceCIDR that a Service still uses is kept (deliberate)'
run <<'CMD'
kubectl delete servicecidr p02-02-extra --wait=false
kubectl get servicecidr p02-02-extra -o json | jq -r '.metadata.finalizers[], (.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)")'
kubectl -n p02-02-ds exec client-b -- curl -s -m 5 "http://$EXT/hostname"; echo
CMD
run <<'CMD'
kubectl -n p02-02-ds delete svc web-ext
kubectl wait --for=delete servicecidr/p02-02-extra --timeout=60s
kubectl get servicecidr
CMD
for i in $(seq 1 30); do kubectl -n $NS delete svc fill-$i --ignore-not-found >/dev/null 2>&1; done

step 'trafficDistribution: the hints, and where 60 requests from each client land'
run <<'CMD'
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
tally client-a web
tally client-b web
CMD
dist web '"PreferSameZone"' >/dev/null
wait_hints web forZones 1
run <<'CMD'
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
hints web
tally client-a web
tally client-b web
CMD
dist web '"PreferSameNode"' >/dev/null
wait_hints web forNodes 1
run <<'CMD'
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
hints web
tally client-a web
tally client-b web
CMD

step 'a zone with no Pod falls back to every zone; PreferClose is the old name of PreferSameZone'
dist web '"PreferSameZone"' >/dev/null
wait_hints web forNodes 0
kubectl -n $NS scale deploy web-b --replicas=0 >/dev/null
wait_until 60 sh -c "[ \$(kubectl -n $NS get pods -l place=b --no-headers 2>/dev/null | wc -l) = 0 ]"
sleep 8
run <<'CMD'
kubectl -n p02-02-ds get pods -l app=web -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName'
hints web
tally client-b web
CMD
kubectl -n $NS scale deploy web-b --replicas=1 >/dev/null
kubectl -n $NS wait --for=condition=Ready pod -l place=b --timeout=120s >/dev/null 2>&1
# Clear the field first, so that the hints go away and come back: that is the
# condition to wait for, not a fixed sleep.
dist web null >/dev/null
wait_hints web forZones 0
run <<'CMD'
kubectl -n p02-02-ds patch svc web --type merge -p '{"spec":{"trafficDistribution":"PreferClose"}}'
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
CMD
wait_hints web forZones 1
run <<'CMD'
hints web
CMD

step 'internalTrafficPolicy: Local is a rule, trafficDistribution a preference'
svc_yaml web-a-only 'app: web, place: a' '  internalTrafficPolicy: Local' | kubectl apply -f - >/dev/null
sleep 6
run <<'CMD'
kubectl -n p02-02-ds get svc web-a-only -o jsonpath='internalTrafficPolicy={.spec.internalTrafficPolicy}{"\n"}'
tally client-a web-a-only
CMD
# client-b runs on a node with no web-a Pod, so under Local it would get no
# answer (chapter 02.07, step 7c, records that timeout); the switch below gives
# it one.
kubectl -n $NS patch svc web-a-only --type merge -p '{"spec":{"internalTrafficPolicy":"Cluster","trafficDistribution":"PreferSameNode"}}' >/dev/null
wait_hints web-a-only forNodes 1
run <<'CMD'
kubectl -n p02-02-ds get svc web-a-only -o jsonpath='internalTrafficPolicy={.spec.internalTrafficPolicy} trafficDistribution={.spec.trafficDistribution}{"\n"}'
tally client-a web-a-only
tally client-b web-a-only
CMD

step 'the footprint, then the cluster is deleted'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p02-02-ds-control-plane p02-02-ds-worker p02-02-ds-worker2
cat /proc/pressure/memory
CMD
run <<'CMD'
kind delete cluster --name p02-02-ds
CMD
have_cluster=0
echo "## done"
