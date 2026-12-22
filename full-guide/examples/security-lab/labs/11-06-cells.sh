#!/usr/bin/env bash
# Chapter 11.06, cells step: two cells, a router in front of them, one cell
# stopped, and one tenant moved between cells. Tier A (kind).
#
# What it shows. A cell is a complete copy of the stack with its own data and
# no state shared with another cell. Here a cell is a single-node kind cluster
# (default CNI, no Cilium, no link to the other cell) holding a small stack in
# its own namespace: a read-only web tier (busybox httpd) on a PersistentVolume
# that holds the tenants' files, behind a NodePort Service. An Envoy container
# on the Docker network "kind" is the cell router: it picks the cell from the
# x-tenant request header, rewrites the path to the tenant's directory, and
# adds an x-cell response header. The route table is a file that Envoy watches,
# so a route changes by moving a new file into place. Then: every tenant
# reaches its own cell; a tenant the router does not know is refused (there is
# no default cell); one cell's node is stopped, its tenants fail and the other
# cell's tenants do not notice; the cell returns with its data. Shuffle sharding
# is arithmetic, enumerated here, not run on the cluster. Last, one tenant is
# moved from cell a to cell b: drain (the router answers 503 for that tenant
# only), copy (tar through kubectl, checked by a SHA-256 of the tree on both
# sides, and the script stops if they differ), flip the route, then remove the
# old copy. A flip before the copy is shown once, deliberately.
#
# What it creates. Its own two kind clusters, p11-06-cell-a and p11-06-cell-b,
# and a container named p11-06-router, plus one directory under mktemp for the
# router's files. It refuses to run if a cluster or container of those names
# exists, and it checks that every kubectl context starts with kind-. Each
# cluster is built from the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml, and the etcd of
# each has --unsafe-no-fsync: these clusters are disposable. Every workload
# runs in the namespace p11-06-cell, labelled restricted, with the baseline
# fields, a default-deny NetworkPolicy and one allow from the kind network. The
# router runs as the caller's own user, so the script refuses to run as root,
# and it runs with a read-only root filesystem, all capabilities dropped and a
# memory limit, and publishes its port on the loopback address only. The x-tenant header is trusted as sent: that is a
# stand-in for the partition key a real router takes from a token or a host
# name, and the router has no TLS. The lab router is not a pattern to copy for
# an exposed endpoint. Everything is deleted at the end and on exit. Nothing
# here reaches a cloud: the only outbound calls are the downloads of the pinned
# tools and images.
#
# Memory. The footprint step records both node containers and the router. The
# two nodes used about 1 GiB on a runner (4 vCPU, 16 GiB). Do not run this
# script beside 11-06-clustermesh.sh: the two together are heavy.
#
# Tools. kind and kubectl are downloaded at pinned releases and checked against
# the SHA-256 published beside each; the node image, the Envoy image and the
# busybox image are pinned by digest. A kind that the host already has is used
# only if "kind version" reports the pinned release.
#
# Host needs. A Linux host with a local Docker engine, curl 7.84 or later,
# python3 and sha256sum. Deliberate steps are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*"; exit 1; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ENVOY=docker.io/envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded
BB=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
NS=p11-06-cell
CA=p11-06-cell-a CB=p11-06-cell-b
A=kind-$CA B=kind-$CB
ROUTER=p11-06-router PORT=18080 LOOP=127.0.0.1
export CA CB A B NS BB ROUTER PORT LOOP

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
[ "$(id -u)" != 0 ] || { echo "refusing to run as root: the router runs as the caller, and it must not be root" >&2; exit 2; }
for t in curl python3; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
# Pre-flight, before anything is created: refuse if a name of this lab exists.
for c in $CA-control-plane $CB-control-plane $ROUTER; do
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
    echo "refusing to run: a container named $c already exists; delete it first" >&2
    exit 2
  fi
done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin bin-kind envoy envoy/rds
export work
export KUBECONFIG="$work/kubeconfig"
if command -v kind >/dev/null 2>&1 && kind version 2>/dev/null | grep -q " $KIND_V "; then
  export PATH="$work/bin:$PATH:$work/bin-kind"
else
  export PATH="$work/bin:$work/bin-kind:$PATH"
fi
# What this run created, so that cleanup never deletes what it refused to touch.
made="" router_made=0
cleanup() {
  [ "$router_made" = 1 ] && docker rm -f "$ROUTER" >/dev/null 2>&1
  for c in $made; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  *) echo "the lab needs a Linux host (got $os-$arch)" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file. A mismatch removes
# the file, so that nothing downloaded is used.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then
    echo "$1: sha256 ${3:0:16}... matches the pin and the published file"
  else
    echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1
  fi
}

echo '## step 10a: the tools at pinned releases, checked against a published SHA-256, and the images by digest'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin-kind/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin-kind/kind bin/kubectl
# docker verifies a pulled image against the digest in its reference
for img in "$ENVOY" "$BB"; do
  docker pull -q "$img" >/dev/null 2>&1 || fail "could not pull $img"
  echo "pulled by digest: ${img%%@*}"
done
echo
run <<'CMD'
kind version; kubectl version --client | head -1
docker run --rm "$ENVOY" --version | grep -o 'version: .*'
docker run --rm "$BB" sh -c 'busybox | head -1'
CMD

# A kind config for one single-node cluster. The default CNI and kube-proxy
# stay: a cell needs neither Cilium nor a link to another cell, so both cells
# can use the same Pod and Service ranges.
mkconfig() {
  cat >"kind-$1.yaml" <<YAML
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

mkcluster() {
  local name=$1
  if kind get clusters 2>/dev/null | grep -qx "$name"; then
    echo "refusing to run: a kind cluster named $name already exists; delete it first" >&2
    exit 2
  fi
  made="$made $name"
  mkconfig "$name"
  echo "$ kind create cluster --config kind-$name.yaml"
  kind create cluster --config "kind-$name.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
  case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
  echo
}

echo '## step 10b: two cells, each a single-node kind cluster of its own'
mkcluster $CA
mkcluster $CB
run <<'CMD'
kubectl config get-contexts -o name | grep -E "^kind-p11-06-cell-" | sort
kubectl --context $A wait --for=condition=Ready node --all --timeout=180s
kubectl --context $B wait --for=condition=Ready node --all --timeout=180s
kubectl --context $A get nodes --no-headers | awk '{print "cell a: " $1 " " $2 " " $5}'
kubectl --context $B get nodes --no-headers | awk '{print "cell b: " $1 " " $2 " " $5}'
CMD

# The kind network's IPv4 range: the one source the cells' policy admits.
KINDNET=$(docker network inspect kind --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' 2>/dev/null | grep -v ':' | head -1)
[ -n "$KINDNET" ] || fail "the kind network has no IPv4 range"
export KINDNET

# The cell's stack: namespace, ServiceAccount, volume, the store, a NodePort
# Service, and a default-deny NetworkPolicy with one allow.
cellstack() {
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
metadata: {name: store, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data, namespace: $NS}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 64Mi}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: store, namespace: $NS}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: store}
  template:
    metadata:
      labels: {app: store}
    spec:
      serviceAccountName: store
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # busybox:1.36, httpd serving /data read-only over HTTP
          image: $BB
          command: ["httpd", "-f", "-p", "8080", "-h", "/data"]
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: data, mountPath: /data}
      volumes:
        - {name: tmp, emptyDir: {sizeLimit: 8Mi}}
        - {name: data, persistentVolumeClaim: {claimName: data}}
---
apiVersion: v1
kind: Service
metadata: {name: store, namespace: $NS}
spec:
  type: NodePort
  selector: {app: store}
  ports: [{port: 8080, targetPort: 8080, nodePort: 30080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-router, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: store}}
  policyTypes: [Ingress]
  ingress:
    - from: [{ipBlock: {cidr: $KINDNET}}]
      ports: [{protocol: TCP, port: 8080}]
YAML
}

echo '## step 10c: the same stack in each cell, in a namespace labelled restricted'
cellstack > cellstack.yaml
run <<'CMD'
for c in $A $B; do
  kubectl --context $c apply -f cellstack.yaml 2>&1 | grep -E 'namespace|deployment|service/' | sed "s/^/$c: /"
done
for c in $A $B; do
  kubectl --context $c -n $NS rollout status deploy/store --timeout=240s | sed "s/^/$c: /"
done
kubectl --context $A get ns $NS -L pod-security.kubernetes.io/enforce --no-headers | awk '{print "cell a namespace " $1 ": enforce=" $NF}'
kubectl --context $B get pvc,svc,networkpolicy -n $NS --no-headers | awk '{print "cell b: " $1 " " $2}'
CMD
for c in $A $B; do
  kubectl --context $c -n $NS rollout status deploy/store --timeout=10s >/dev/null 2>&1 || fail "the store is not ready in $c"
done

# Seed one tenant's files into one cell: CONTEXT TENANT BALANCE.
seed() {
  kubectl --context "$1" -n $NS exec deploy/store -- sh -c "mkdir -p /data/$2 && echo '$2 balance $3' > /data/$2/balance && echo '$2 order 1001' > /data/$2/orders"
}
echo '## step 10d: tenants t1 and t2 live in cell a, t3 and t4 in cell b; no cell holds another cell'"'"'s tenants'
run <<'CMD'
seed $A t1 100; seed $A t2 200
seed $B t3 300; seed $B t4 400
echo "cell a holds: $(kubectl --context $A -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
echo "cell b holds: $(kubectl --context $B -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
CMD

# The router: an Envoy bootstrap with a listener whose route table is a file
# that Envoy watches, and one cluster per cell that names the cell's node
# container on the Docker network "kind" (the NodePort is on every node).
cat >envoy/envoy.yaml <<YAML
node: {id: $ROUTER, cluster: p11-06}
static_resources:
  listeners:
    - name: ingress
      address: {socket_address: {address: 0.0.0.0, port_value: 8080}}
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: ingress
                access_log:
                  - name: envoy.access_loggers.stdout
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog
                      log_format:
                        text_format_source:
                          inline_string: "tenant=%REQ(X-TENANT)% upstream=%UPSTREAM_CLUSTER% code=%RESPONSE_CODE% flags=%RESPONSE_FLAGS% detail=%RESPONSE_CODE_DETAILS%\n"
                http_filters:
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
                rds:
                  route_config_name: tenants
                  config_source:
                    resource_api_version: V3
                    path_config_source:
                      path: /etc/envoy/rds/routes.yaml
                      poll_interval: 1s
  clusters:
    - name: cell_a
      type: STRICT_DNS
      dns_lookup_family: V4_ONLY
      connect_timeout: 1s
      load_assignment:
        cluster_name: cell_a
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: $CA-control-plane, port_value: 30080}}}
    - name: cell_b
      type: STRICT_DNS
      dns_lookup_family: V4_ONLY
      connect_timeout: 1s
      load_assignment:
        cluster_name: cell_b
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: $CB-control-plane, port_value: 30080}}}
YAML

# The route table for a MAPPING such as "t1=a t2=a t3=b t4=drain": a tenant goes
# to the cell named, or (drain) gets a 503 from the router itself. A request
# with no known tenant gets a 404: there is no default cell. The file is moved
# into place, which is what Envoy watches for.
ROUTES_V=0
mkroutes() {
  ROUTES_V=$((ROUTES_V+1)); MAP=$1
  {
    echo "version_info: \"$ROUTES_V\""
    echo "resources:"
    echo "  - \"@type\": type.googleapis.com/envoy.config.route.v3.RouteConfiguration"
    echo "    name: tenants"
    echo "    virtual_hosts:"
    echo "      - name: tenants"
    echo "        domains: [\"*\"]"
    echo "        routes:"
    for kv in $1; do
      t=${kv%%=*} c=${kv#*=}
      if [ "$c" = drain ]; then
        echo "          - match: {prefix: \"/\", headers: [{name: x-tenant, string_match: {exact: $t}}]}"
        echo "            direct_response: {status: 503, body: {inline_string: \"tenant $t is being moved, retry shortly\\n\"}}"
      else
        echo "          - match: {prefix: \"/\", headers: [{name: x-tenant, string_match: {exact: $t}}]}"
        echo "            route: {cluster: cell_$c, prefix_rewrite: \"/$t/\"}"
        echo "            response_headers_to_add: [{header: {key: x-cell, value: \"$c\"}}]"
      fi
    done
    echo "          - match: {prefix: \"/\"}"
    echo "            direct_response: {status: 404, body: {inline_string: \"no cell for this tenant\\n\"}}"
  } > envoy/rds/routes.new
  mv envoy/rds/routes.new envoy/rds/routes.yaml
}

# The route entry of one tenant in the file Envoy reads.
route_of() { awk -v t="$1" '$0 ~ "exact: " t "}" {f=1; print; next} /- match/ {f=0} f' envoy/rds/routes.yaml | sed 's/^ *//'; }

# One request through the router: TENANT [PATH].
req() {
  local out
  out=$(curl -4 -s -m 5 -H "x-tenant: $1" -o body.txt -w '%{http_code} cell=%header{x-cell}' "http://localhost:$PORT${2:-/balance}")
  printf '%s %s -> %s | %s\n' "$1" "${2:-/balance}" "$out" "$(tr '\n' ' ' < body.txt | cut -c1-60)"
}
code_is() { [ "$(curl -4 -s -m 3 -o /dev/null -w '%{http_code}' -H "x-tenant: $1" "http://localhost:$PORT/balance")" = "$2" ]; }
nohealthy() { curl -4 -s -m 3 -H "x-tenant: $1" "http://localhost:$PORT/balance" | grep -q 'no healthy upstream'; }
cell_is() { [ "$(curl -4 -s -m 3 -o /dev/null -w '%header{x-cell}' -H "x-tenant: $1" "http://localhost:$PORT/balance")" = "$2" ]; }
# until_ok WHAT SECONDS COMMAND...: poll silently, and stop the script if the
# command never succeeds. The polls are requests too: their access log lines
# are skipped once it holds.
until_ok() { local what=$1 limit=$2 i=0; shift 2; while ! "$@" >/dev/null 2>&1; do i=$((i+1)); [ $i -ge "$limit" ] && fail "$what"; sleep 1; done; newlog >/dev/null 2>&1; }
# The router's access log lines written since the last call.
LOGN=0
newlog() {
  local all n
  sleep 1
  all=$(docker logs "$ROUTER" 2>&1 | grep '^tenant=')
  n=$(printf '%s\n' "$all" | grep -c .)
  printf '%s\n' "$all" | tail -n +$((LOGN+1))
  LOGN=$n
}

mkroutes "t1=a t2=a t3=b t4=b"
echo '## step 10e: the router, an Envoy container on the kind network that picks the cell from a header'
run <<'CMD'
docker run --rm --user "$(id -u):$(id -g)" -v "$work/envoy:/etc/envoy:ro" "$ENVOY" --mode validate -c /etc/envoy/envoy.yaml --log-level error
docker run -d --name $ROUTER --network kind --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --memory 256m --pids-limit 256 -p "$LOOP:$PORT:8080" -v "$work/envoy:/etc/envoy:ro" "$ENVOY" -c /etc/envoy/envoy.yaml --log-level warning --disable-hot-restart --file-flush-interval-msec 100 >/dev/null
docker inspect $ROUTER --format 'router: user={{.Config.User}} readonly-rootfs={{.HostConfig.ReadonlyRootfs}} cap-drop={{.HostConfig.CapDrop}} memory={{.HostConfig.Memory}} network={{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}'
echo "routes: $MAP"
CMD
router_made=1
docker inspect "$ROUTER" >/dev/null 2>&1 || router_made=0
until_ok "the router does not answer" 40 code_is t1 200

echo '## step 10f: each tenant reaches its own cell through the one endpoint'
run <<'CMD'
for t in t1 t2 t3 t4; do req $t; done
req t2 /orders
newlog
CMD

# A client Pod in a namespace of its own, with no policy, for the NetworkPolicy
# check.
probe() {
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: p11-06-probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: probe, namespace: p11-06-probe}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata: {name: probe, namespace: p11-06-probe}
spec:
  serviceAccountName: probe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      # busybox:1.36
      image: $BB
      command: ["sleep", "600"]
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
    - {name: tmp, emptyDir: {sizeLimit: 8Mi}}
YAML
}
probe > probe.yaml
echo '## step 10g (deliberate): a Pod in another namespace of cell a is refused by the cell'"'"'s NetworkPolicy; without the policy it is answered'
run <<'CMD'
kubectl --context $A apply -f probe.yaml | grep pod/
kubectl --context $A -n p11-06-probe wait --for=condition=Ready pod/probe --timeout=180s
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
CMD
run <<'CMD'
kubectl --context $A -n $NS delete networkpolicy default-deny allow-router
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
kubectl --context $A apply -f cellstack.yaml | grep networkpolicy
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
CMD

echo '## step 10h (deliberate): a tenant the router does not know, and a request with no tenant, get no cell'
run <<'CMD'
req t9
curl -4 -s -m 5 -o /dev/null -w 'no x-tenant header -> %{http_code}\n' "http://localhost:$PORT/balance"
newlog
CMD

echo '## step 10i (deliberate): cell b is stopped; its tenants fail and cell a'"'"'s do not'
run <<'CMD'
docker stop $CB-control-plane
CMD
until_ok "the router still sees cell b after its node stopped" 60 nohealthy t3
run <<'CMD'
for t in t1 t2 t3 t4; do req $t; done
newlog
echo "tenants answered: $(for t in t1 t2 t3 t4; do code_is $t 200 && echo $t; done | grep -c .) of 4"
CMD

echo '## step 10j: cell b is started again and still holds its tenants'"'"' data'
run <<'CMD'
docker start $CB-control-plane
CMD
until_ok "cell b did not return" 240 code_is t3 200
until_ok "the API of cell b did not return" 120 kubectl --context $B get nodes
run <<'CMD'
kubectl --context $B wait --for=condition=Ready node --all --timeout=120s
for t in t1 t2 t3 t4; do req $t; done
CMD

echo '## step 10k: shuffle sharding is arithmetic: how many tenants share every worker, enumerated'
run <<'CMD'
python3 -I - <<'PY'
from itertools import combinations
from math import comb
W, K = 8, 2
shards = list(combinations(range(W), K))
print(f"{W} workers, shards of {K}: {len(shards)} shuffle shards, C({W},{K})")
bad = shards[0]
share = {}
for s in shards:
    n = len(set(s) & set(bad))
    share[n] = share.get(n, 0) + 1
print("one shard per tenant; a bad tenant takes down its two workers; every other shard shares:")
for n in sorted(share, reverse=True):
    print(f"  {n} of its workers with the bad tenant's shard: {share[n]} of {len(shards)} shards")
pairs = [(a, b) for a in shards for b in shards]
same = sum(1 for a, b in pairs if a == b)
print(f"two tenants given a shard at random hold the same one: {same} of {len(pairs)} pairs, 1 in {len(pairs) // same}")
print(f"plain sharding, {W // K} shards of {K} workers: the bad tenant takes down 1 of {W // K} shards, {100 / (W // K):.1f}% of tenants")
print(f"shuffle sharding: {100 / len(shards):.1f}% of tenants lose both workers; the rest keep at least one")
W, K = 100, 5
print(f"{W} workers, shards of {K}: {comb(W, K):,} shuffle shards")
PY
CMD

echo '## step 10l: move t2 to cell b, part 1: a write lands in cell a, then the router drains t2'
run <<'CMD'
kubectl --context $A -n $NS exec deploy/store -- sh -c "echo 't2 order 1002' >> /data/t2/orders"
req t2 /orders
mkroutes "t1=a t2=drain t3=b t4=b"
route_of t2
CMD
until_ok "the drain of t2 did not take effect" 30 code_is t2 503
run <<'CMD'
for t in t1 t2 t3 t4; do req $t; done
newlog
CMD

echo '## step 10m (deliberate): the route flipped before the copy sends t2 to a cell that has no data for it'
run <<'CMD'
mkroutes "t1=a t2=b t3=b t4=b"
route_of t2
CMD
until_ok "the early flip did not take effect" 30 code_is t2 404
run <<'CMD'
req t2 /orders
mkroutes "t1=a t2=drain t3=b t4=b"
route_of t2
CMD
until_ok "the second drain of t2 did not take effect" 30 code_is t2 503

# SHA-256 over the files of tenant t2 in one cell: CONTEXT.
tree_sha() { kubectl --context "$1" -n $NS exec deploy/store -- sh -c 'cd /data && find t2 -type f | sort | xargs sha256sum' | sha256sum | cut -c1-16; }
echo '## step 10n: move t2 to cell b, part 2: copy the tenant'"'"'s files, then compare a checksum of the tree on both sides'
run <<'CMD'
kubectl --context $A -n $NS exec deploy/store -- tar -C /data -cf - t2 | kubectl --context $B -n $NS exec -i deploy/store -- tar -C /data -xf -
echo "tree of t2 in cell a: $(tree_sha $A)"
echo "tree of t2 in cell b: $(tree_sha $B)"
CMD
SA=$(tree_sha $A); SB=$(tree_sha $B)
[ -n "$SA" ] && [ "$SA" = "$SB" ] || fail "the copy of t2 differs from the original; the route is not flipped"

echo '## step 10o: move t2 to cell b, part 3: flip the route, then remove the old copy'
run <<'CMD'
mkroutes "t1=a t2=b t3=b t4=b"
route_of t2
CMD
until_ok "the flip of t2 did not take effect" 30 cell_is t2 b
run <<'CMD'
for t in t1 t2 t3 t4; do req $t; done
req t2 /orders
kubectl --context $A -n $NS exec deploy/store -- rm -r /data/t2
echo "cell a holds: $(kubectl --context $A -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
echo "cell b holds: $(kubectl --context $B -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
newlog
CMD

echo '## step 10p: the footprint of both cells and the router'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep -E '^p11-06-(cell-|router$)')
CMD
run <<'CMD'
cat /proc/pressure/memory
CMD

echo '## step 10q: delete the router and both cells, then check the host for what they left behind'
run <<'CMD'
docker rm -f $ROUTER
kind delete cluster --name $CA 2>&1 | grep -E 'Deleted|Deleting'
kind delete cluster --name $CB 2>&1 | grep -E 'Deleted|Deleting'
echo "containers left: $(docker ps -a --format '{{.Names}}' | grep -cE '^p11-06-(cell-|router$)')"
echo "clusters of this lab left: $(kind get clusters 2>/dev/null | grep -c '^p11-06-cell-')"
CMD
router_made=0
echo '## done'
