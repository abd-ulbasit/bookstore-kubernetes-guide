#!/usr/bin/env bash
# Lab 07.05, extension: moving a service that runs outside the cluster onto
# Kubernetes by the strangler pattern. Tier A (kind).
#
# What it shows. (1) What the service must do before it moves: take its
# configuration from the environment, log to stdout, answer health probes and
# stop on SIGTERM (a process that ignores SIGTERM is killed, exit 137, after the
# grace period; the catalog stops at once, exit 0). (2) A plain container on the
# kind Docker network stands in for the VM. A Service with no selector and an
# EndpointSlice written by hand put it behind the cluster's Gateway, and an
# HTTPRoute sends it all the traffic. (3) The same service started in the
# cluster, first unable to reach the state that stayed on the VM side (deliberate:
# a default-deny egress policy), then allowed. (4) Weighted backendRefs move the
# traffic 10, 50 and 100 percent to the cluster, counted from the controller's
# access log, with the cache both sides share. (5) A backend that fails at 50
# percent and the rollback, which is a weight edit. (6) The VM is stopped.
#
# What it creates. Its own kind cluster, p07-05-mig (one control plane), in its
# own kubeconfig file, so no cluster of yours is touched. It refuses to run if a
# cluster of that name exists, and checks that the kubectl context starts with
# kind-. In it: Gateway API CRDs (standard channel), Traefik in namespace
# p07-05-edge, and namespace p07-05-app with the catalog, a client Pod, the
# Gateway, the route and NetworkPolicies. On the Docker host: four containers,
# p07-05-state (Valkey), p07-05-vm (the catalog as the "VM"), and short-lived
# p07-05-legacy and p07-05-probe, plus the image bookstore/catalog:p07-05. Both
# namespaces are labelled restricted and every workload carries the section 1
# baseline. Traefik is the one workload that mounts a ServiceAccount token (the
# chart's RBAC). The containers, the cluster and the image are removed at the
# end; the images it pulled and the build cache stay in the Docker cache.
# Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk may be slow, so the fsync is skipped. Never set it on a
# cluster whose data you need. The Pod Security default is the one of
# examples/security-lab/kind/. Valkey runs with protected mode off and no
# password because the catalog's Redis client sets no password; it is on the
# kind network only and publishes no port. Lab only.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked
# against the SHA-256 published beside it; so are the Traefik chart (against
# the digest in the chart repository's index) and the Gateway API CRDs (against
# the digest GitHub publishes for the release asset). Third-party images are
# pinned by digest. docker, curl, jq, awk and sed are taken from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every second until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }
LET=(a b c d e f g h i j k l m n o p q r s t u v w x y z); STEP=0
step() { echo "## step 10${LET[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p07-05-mig
NS=p07-05-app
EDGE=p07-05-edge
HOST=books.example.test
URL=http://traefik.$EDGE.svc
IMG=bookstore/catalog:p07-05
KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 GW_V=v1.7.0 CHART_V=42.2.0
CHART_SHA=03ec772e0caab39f3d265db14014f56832ab420da98d6210f83d3ef908c077e5
GW_SHA=4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CURL=curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c # 8.24.0
VALKEY=valkey/valkey@sha256:ae04a5023e8dcdcf6aee74542ca38e1e55769bad888e7b2fb99c232b6a63b21a # 9.2.2-alpine
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36.1
TRAEFIK=v3.7.16@sha256:1336e85aaed293bd63d005086e0dd013b04078b26aaeb1c18b26a2f928af7e65
CP=$CLUSTER-control-plane

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
APP="$REPO/full-guide/examples/bookstore/app/catalog"
[ -f "$PSA" ] && [ -f "$APP/Dockerfile" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }

# The kind node mounts a file from this directory, so on macOS with Colima or
# Docker Desktop (which share only the home directory) set TMPDIR to a
# directory under your home before running this.
work=$(mktemp -d "${TMPDIR:-/tmp}/p07-05.XXXXXX") && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  docker rm -f p07-05-vm p07-05-state p07-05-legacy p07-05-probe >/dev/null 2>&1
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker rmi "$IMG" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
ghapi() { local h=(); [ -n "$GITHUB_TOKEN" ] && h=(-H "Authorization: Bearer $GITHUB_TOKEN"); curl -fsSL "${h[@]}" "$@"; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints. A mismatch
# removes the file and returns 1, and the caller stops the script.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then echo "$1: sha256 ${3:0:16}... matches the pin and the published value"
  else echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; fi
}

# ---- manifests -------------------------------------------------------------
# The section 1 baseline, as the Pod-level and container-level lines every
# workload below carries.
PODSEC='  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'
CTRSEC='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}'
ns_yaml() {
  cat <<EOF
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
EOF
}
# route VM_WEIGHT CLUSTER_WEIGHT: the HTTPRoute. A backend with a weight of 0
# gets no traffic; with no cluster weight given, the route names the VM only.
route() {
  local b="    - {name: catalog-vm, port: 8080, weight: $1}"
  [ -n "$2" ] && b="$b
    - {name: catalog, port: 8080, weight: $2}"
  cat <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: catalog, namespace: $NS}
spec:
  parentRefs: [{name: bookstore}]
  hostnames: [$HOST]
  rules:
  - backendRefs:
$b
EOF
}
# load N PATH: N requests from the client Pod through the gateway; the status
# codes, counted.
load() { kubectl -n $NS exec client -- sh -c "for i in \$(seq $1); do curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: $HOST' $URL$2; done" | sort | uniq -c; }
# alog: the controller's access log, one JSON object per request.
alog() { kubectl -n $EDGE logs deploy/traefik | jq -cR 'fromjson? | select(.DownstreamStatus != null)'; }
# mark: remember how many requests the log holds; who: the answer counts since.
mark() { MARK=$(alog | wc -l); }
side() { alog | tail -n +$((MARK+1)) | jq -r --arg vm "$VMIP:8080" '(.ServiceAddr // "") | if . == $vm then "VM" elif . == "" then "no backend" else "cluster" end'; }
who() { side | sort | uniq -c; }
both_sides() { [ "$(side | sort -u | wc -l | tr -d ' ')" = 2 ]; }
# in_range SIDE LOW HIGH: the number of requests that side answered since the mark.
in_range() { local n; n=$(side | grep -c "^$1\$"); [ "$n" -ge "$2" ] && [ "$n" -le "$3" ]; }
# xcache N: the X-Cache header of N requests through the gateway, in order.
xcache() { kubectl -n $NS exec client -- sh -c "for i in \$(seq $1); do curl -s -D - -o /dev/null -H 'Host: $HOST' $URL/books | tr -d '\\r' | awk '/^X-Cache/{print \$2}'; done" | tr '\n' ' '; echo; }
# vmcurl ARGS: curl from a container on the kind network, as any client of the VM.
vmcurl() { docker run --rm --network kind --user 100:101 --read-only --cap-drop ALL --security-opt no-new-privileges "$CURL" "$@"; }
hr_ok() { [ "$(kubectl -n $NS get httproute catalog -o jsonpath='{.status.parents[0].conditions[?(@.type=="ResolvedRefs")].status}')" = True ]; }
via_gateway() { [ "$(kubectl -n $NS exec client -- curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" $URL/books)" = 200 ]; }

# =============================================================================
step 'the tools, the chart and the CRDs, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "curl -fsSL https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum | cut -d' ' -f1" helm.tgz || exit 2
get "traefik chart $CHART_V" "https://traefik.github.io/charts/traefik/traefik-$CHART_V.tgz" "$CHART_SHA" "curl -fsSL https://traefik.github.io/charts/index.yaml 2>/dev/null | awk '/^    digest:/{d=\$2} /^    version: $CHART_V\$/{print d; exit}'" traefik.tgz || exit 2
get "Gateway API $GW_V standard-install.yaml" "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GW_V/standard-install.yaml" "$GW_SHA" "ghapi https://api.github.com/repos/kubernetes-sigs/gateway-api/releases/tags/$GW_V | jq -r '.assets[] | select(.name==\"standard-install.yaml\") | .digest | sub(\"sha256:\";\"\")'" gateway-crds.yaml || exit 2
tar -xzf helm.tgz "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
echo
echo
each <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

step 'a kind cluster of its own: one control plane, etcd without fsync'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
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
              # Lab cluster only: the cluster is disposable and the disk may be slow.
              - name: unsafe-no-fsync
                value: "true"
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
each <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context|ERROR|error'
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
kubectl version -o json | jq -r '.serverVersion.gitVersion'
docker network ls --filter name=^kind$ --format '{{.Name}} {{.Driver}}'
CMD

step 'the stand-in for the VM: a plain container on the kind network, with its state beside it'
each <<'CMD'
docker pull -q "$VALKEY"
docker pull -q "$CURL"
docker pull -q "$BUSYBOX"
docker build -q -t "$IMG" "$APP" | cut -c1-19
kind load docker-image "$IMG" --name "$CLUSTER" 2>&1 | tail -n 1
docker run -d --name p07-05-state --network kind --user 999:1000 --read-only --tmpfs /data --cap-drop ALL --security-opt no-new-privileges "$VALKEY" --save '' --appendonly no --protected-mode no | cut -c1-12
CMD
STATEIP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' p07-05-state)
# The VM's whole configuration is one environment file, as a unit file's
# EnvironmentFile would hold it.
printf 'PORT=8080\nLOG_LEVEL=info\nREDIS_ADDR=%s:6379\n' "$STATEIP" > vm.env
each <<'CMD'
cut -d= -f1 vm.env
docker run -d --name p07-05-vm --network kind --env-file vm.env --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges --memory 64m "$IMG" | cut -c1-12
CMD
VMIP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' p07-05-vm)
vm_up() { [ "$(vmcurl -s -o /dev/null -w '%{http_code}' http://$VMIP:8080/healthz)" = 200 ]; }
wait_until 30 vm_up
echo '(a client on the kind network asks the VM stand-in, as the Pods will later)'
each <<'CMD'
vmcurl -s http://$VMIP:8080/healthz
vmcurl -s http://$VMIP:8080/readyz
vmcurl -s -D - -o /dev/null http://$VMIP:8080/books | grep -iE '^(HTTP|x-cache)'
vmcurl -s -D - -o /dev/null http://$VMIP:8080/books | grep -iE '^(HTTP|x-cache)'
docker logs p07-05-vm | jq -r '.msg'
CMD

step 'what the service does when it is told to stop: a process that ignores SIGTERM and the catalog (deliberate)'
echo '(deliberate) a shell loop as PID 1 has no SIGTERM handler, so the signal is ignored and docker stop waits out the 3 s, then kills it:'
each <<'CMD'
docker run -d --name p07-05-legacy --user 65534:65534 --read-only --cap-drop ALL --security-opt no-new-privileges "$BUSYBOX" sh -c 'while true; do sleep 1; done' | cut -c1-12
t=$SECONDS; docker stop -t 3 p07-05-legacy; echo "docker stop took at least $((SECONDS-t)) s"
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-legacy
CMD
echo 'the catalog handles SIGTERM, drains and exits 0:'
each <<'CMD'
docker run -d --name p07-05-probe --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges "$IMG" | cut -c1-12
sleep 1
t=$SECONDS; docker stop -t 3 p07-05-probe; echo "docker stop took at least $((SECONDS-t)) s"
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-probe
docker logs p07-05-probe | jq -r '.msg'
CMD
docker rm -f p07-05-legacy p07-05-probe >/dev/null 2>&1

step 'the edge: Gateway API CRDs, two restricted namespaces, Traefik, and default-deny policies'
ns_yaml $EDGE > ns.yaml; echo --- >> ns.yaml; ns_yaml $NS >> ns.yaml
cat > netpol.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-edge-to-catalog, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: catalog}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $EDGE}}}]
      ports: [{port: 8080}]
---
# The catalog Pods may send nothing at all until a policy names a destination.
# It is applied here, before the Pods exist. That alone did not make the denial
# show (run 1 had the Pods Ready about 20 s after it); the 30 s probe delay
# below does.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-egress, namespace: $NS}
spec: {podSelector: {matchLabels: {app: catalog}}, policyTypes: [Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $EDGE}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-app-namespace, namespace: $EDGE}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}}]
      ports: [{port: 8000}]
EOF
cat > traefik-values.yaml <<EOF
image:
  tag: $TRAEFIK
ingressClass: {enabled: false}
providers:
  kubernetesIngress: {enabled: false}
  kubernetesCRD: {enabled: false}
  # The Gateway provider reads the controller's own Service to set the Gateway
  # address, so its watch list must hold the controller's namespace too.
  kubernetesGateway: {enabled: true, namespaces: [$NS, $EDGE]}
gateway: {enabled: false}
accessLog: {enabled: true, format: json}
service: {spec: {type: ClusterIP}}
resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 256Mi}}
EOF
cat > client.yaml <<EOF
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: $NS, labels: {role: client}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}   # the curl image's own user
  containers:
    - name: curl
      image: $CURL
      command: [sleep, "3600"]
      resources: {requests: {cpu: 20m, memory: 16Mi}, limits: {memory: 64Mi}}
      $CTRSEC
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
EOF
each <<'CMD'
kubectl apply -f ns.yaml
kubectl apply --server-side -f gateway-crds.yaml | wc -l
kubectl get crd httproutes.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
kubectl apply -f netpol.yaml
helm install traefik traefik.tgz --namespace "$EDGE" -f traefik-values.yaml --wait --timeout 4m | grep -E '^(NAME|STATUS):'
kubectl -n "$EDGE" get pods
kubectl get gatewayclass
kubectl apply -f client.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/client --timeout=120s
CMD

step 'the VM behind the Gateway: a Service with no selector and an EndpointSlice written by hand'
cat > vm-service.yaml <<EOF
apiVersion: v1
kind: Service
metadata: {name: catalog-vm, namespace: $NS}
spec:
  # No selector: Kubernetes creates no EndpointSlice for this Service.
  ports: [{name: http, port: 8080, targetPort: 8080}]
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: catalog-vm-1
  namespace: $NS
  labels:
    kubernetes.io/service-name: catalog-vm
    endpointslice.kubernetes.io/managed-by: cluster-admins   # manual management, not the controller's value
addressType: IPv4
ports: [{name: http, appProtocol: http, protocol: TCP, port: 8080}]
endpoints:
  - addresses: ["$VMIP"]
    conditions: {ready: true}
EOF
cat > gw.yaml <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: bookstore, namespace: $NS}
spec:
  gatewayClassName: traefik
  listeners: [{name: http, port: 8000, protocol: HTTP, hostname: "*.example.test", allowedRoutes: {namespaces: {from: Same}}}]
EOF
route 100 > route.yaml
each <<'CMD'
kubectl apply -f vm-service.yaml -f gw.yaml -f route.yaml
CMD
wait_until 90 hr_ok
wait_until 60 via_gateway
each <<'CMD'
kubectl -n "$NS" get endpointslices -o custom-columns='NAME:.metadata.name,SERVICE:.metadata.labels.kubernetes\.io/service-name,MANAGED-BY:.metadata.labels.endpointslice\.kubernetes\.io/managed-by,READY:.endpoints[*].conditions.ready'
kubectl -n "$NS" get httproute catalog -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
CMD
mark
each <<'CMD'
load 20 /books
who
CMD
echo 'one access-log line; the counts group the requests by its ServiceAddr, the address the controller sent to:'
each <<'CMD'
alog | tail -n 1 | jq -c '{RequestHost, RequestPath, DownstreamStatus, ServiceAddr: (.ServiceAddr | sub("^[0-9.]+"; "<the VM address>")), ServiceName: (.ServiceName | sub(".*-svc-"; "svc-"))}'
CMD
check 'the route resolved its references' hr_ok
check 'all 20 requests were answered by the VM' in_range VM 20 20

# The readiness probe starts 30 seconds after the container does. On kindnet a
# new Pod's first seconds are not filtered (the 08.06 lab saw a probe connect
# through a policy that should have dropped it), and the catalog keeps the
# Redis connection it opens on its first check, so a probe that ran at once
# would pass here and the denial would never show.
step 'the same service in the cluster, unable to reach the state that stayed on the VM side (deliberate)'
cat > catalog.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: catalog, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog, namespace: $NS, labels: {app: catalog}}
spec:
  replicas: 2
  selector: {matchLabels: {app: catalog}}
  template:
    metadata: {labels: {app: catalog}}
    spec:
      serviceAccountName: catalog
$(echo "$PODSEC" | sed 's/^/    /')
      containers:
        - name: catalog
          image: $IMG
          imagePullPolicy: Never   # loaded into the node with kind load
          env:
            - {name: PORT, value: "8080"}
            - {name: LOG_LEVEL, value: info}
            - {name: REDIS_ADDR, value: "$STATEIP:6379"}
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /readyz, port: 8080}, initialDelaySeconds: 30, periodSeconds: 2, failureThreshold: 2}   # see the note above the step
          livenessProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 10}
          resources: {requests: {cpu: 20m, memory: 16Mi}, limits: {memory: 64Mi}}
          $CTRSEC
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: $NS}
spec: {selector: {app: catalog}, ports: [{name: http, port: 8080, targetPort: 8080}]}
EOF
cat > allow-state.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-state-on-the-vm-side, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: catalog}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: $STATEIP/32}}]
      ports: [{port: 6379}]
EOF
kubectl apply -f catalog.yaml >/dev/null
sleep 45
each <<'CMD'
kubectl -n "$NS" get networkpolicy
kubectl -n "$NS" get pods -l app=catalog
kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=catalog -o jsonpath='ready endpoints: {.items[0].endpoints[*].conditions.ready}{"\n"}'
kubectl -n "$NS" logs -l app=catalog --tail=3 | jq -r 'select(.level == "WARN") | .msg + ": " + .err' | sort -u
CMD
check 'no catalog Pod is ready while its egress is denied' sh -c "[ -z \"\$(kubectl -n $NS get deploy catalog -o jsonpath='{.status.readyReplicas}')\" ]"

step 'the policy that names the state, and the Pods become ready'
each <<'CMD'
kubectl apply -f allow-state.yaml
kubectl -n "$NS" rollout status deploy/catalog --timeout=120s
kubectl -n "$NS" get pods -l app=catalog
CMD
check 'both catalog Pods are ready' sh -c "[ \"\$(kubectl -n $NS get deploy catalog -o jsonpath='{.status.readyReplicas}')\" = 2 ]"

step 'ten percent to the cluster: weights 90 and 10'
route 90 10 > route.yaml
each <<'CMD'
kubectl apply -f route.yaml
CMD
sleep 5
mark
each <<'CMD'
load 100 /books
who
CMD
check 'about 10 of 100 requests reached the cluster' in_range cluster 8 12

step 'fifty percent, one client on both sides, and the cache both sides share'
route 50 50 > route.yaml
each <<'CMD'
kubectl apply -f route.yaml
CMD
sleep 5
mark
each <<'CMD'
load 100 /books
who
CMD
check 'about 50 of 100 requests reached the cluster' in_range cluster 45 55
echo 'one client, ten requests in a row: which side answered each (no stickiness):'
mark
each <<'CMD'
load 10 /books
side | tr '\n' ' '; echo
CMD
check 'one client reached both sides' both_sides
echo 'the state is shared: the cache entry is deleted, then four requests go through the gateway. The first side to answer writes it (MISS), the other side reads what it wrote (HIT):'
mark
each <<'CMD'
docker exec p07-05-state valkey-cli del catalog:books
xcache 4
side | tr '\n' ' '; echo
docker exec p07-05-state valkey-cli ttl catalog:books | awk '{print ($1 > 0 && $1 <= 30) ? "one entry in the shared Valkey, with a TTL of 30 seconds or less" : "unexpected TTL " $1}'
CMD

step 'a hundred percent to the cluster'
route 0 100 > route.yaml
each <<'CMD'
kubectl apply -f route.yaml
CMD
sleep 5
mark
each <<'CMD'
load 100 /books
who
CMD
check 'all 100 requests reached the cluster' in_range cluster 100 100
check 'none reached the VM' in_range VM 0 0

step 'the new side fails at fifty percent, and the rollback is a weight edit (deliberate)'
route 50 50 > route.yaml
kubectl apply -f route.yaml >/dev/null
sleep 5
kubectl -n $NS scale deploy/catalog --replicas=0 >/dev/null
wait_until 60 sh -c "[ -z \"\$(kubectl -n $NS get pods -l app=catalog -o name)\" ]"
sleep 3
mark
echo '(deliberate) the Deployment is scaled to zero while the route still sends half of the traffic to it:'
each <<'CMD'
load 40 /books
who
CMD
check 'with no ready Pod, half of the requests found no backend' in_range 'no backend' 15 25
route 100 0 > route.yaml
echo 'the rollback, one edit to the route:'
each <<'CMD'
kubectl apply -f route.yaml
CMD
sleep 5
mark
each <<'CMD'
load 40 /books
who
CMD
check 'after the rollback all 40 requests were answered by the VM' in_range VM 40 40
kubectl -n $NS scale deploy/catalog --replicas=2 >/dev/null
kubectl -n $NS rollout status deploy/catalog --timeout=120s >/dev/null 2>&1

step 'the footprint with the VM, its state, Traefik and two catalog Pods running'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" p07-05-state p07-05-vm
docker exec "$CP" crictl stats -o json | jq -r '"working set of every container in the node: \([.stats[].memory.workingSetBytes.value | tonumber] | add / 1048576 | floor) MiB"'
docker exec "$CP" crictl stats -o json | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p07-05")) | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(.memory.workingSetBytes.value | tonumber / 1048576 | floor) MiB"' | sort
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD

step 'the cutover is finished: all traffic to the cluster, then the VM stops and its Service goes'
route 0 100 > route.yaml
kubectl apply -f route.yaml >/dev/null
sleep 5
cat > route-final.yaml <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: catalog, namespace: $NS}
spec:
  parentRefs: [{name: bookstore}]
  hostnames: [$HOST]
  rules:
  - backendRefs:
    - {name: catalog, port: 8080}
EOF
each <<'CMD'
kubectl apply -f route-final.yaml
kubectl -n "$NS" delete service catalog-vm
kubectl -n "$NS" get endpointslices -o custom-columns='NAME:.metadata.name,SERVICE:.metadata.labels.kubernetes\.io/service-name'
kubectl -n "$NS" delete endpointslice catalog-vm-1
CMD
sleep 5
each <<'CMD'
docker stop -t 10 p07-05-vm
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-vm
docker logs p07-05-vm | jq -r '.msg' | tail -n 2
load 20 /books
CMD
check 'every request after the cutover was answered' sh -c "[ \"\$(kubectl -n $NS exec client -- curl -s -o /dev/null -w '%{http_code}' -H 'Host: $HOST' $URL/books)\" = 200 ]"

step 'cleanup'
check 'the API answers' kubectl get --raw /readyz
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
each <<'CMD'
docker rm -f p07-05-vm p07-05-state
kind delete cluster --name "$CLUSTER"
docker rmi "$IMG"
CMD
have_cluster=0
[ "$FAILS" = 0 ]
