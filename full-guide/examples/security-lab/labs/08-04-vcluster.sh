#!/usr/bin/env bash
# Lab 08.04, steps 6a to 6g: a virtual cluster, Capsule tenants and per-team
# alert routing on one kind node. Tier A (kind).
#
# Run this ONLY against a kind cluster you own, as the workflow
# lab-on-runner.yml does with cluster=kind (script=08-04-vcluster), or by hand
# on a cluster built from examples/security-lab/kind/cluster-restricted-
# default.yaml. It refuses a context that is not kind-*, and a cluster that
# already has any Capsule or Prometheus Operator CRD, so it never removes what
# it did not install. Nothing reaches a cloud account; the images, charts and
# the operator bundle come from public registries and release hosts.
#
#   6a  vCluster 0.38.0, chart checked against its published SHA-256, in a
#       restricted namespace: what the defaults ask for, then an install that
#       complies (CoreDNS needs NET_BIND_SERVICE added back, nothing more)
#   6b  what a team gets inside it (a DNS lookup included), and what stays
#       shared with the host
#   6c  Capsule 0.15.2 and two Tenants
#   6d  what Capsule enforces on a tenant's namespaces, and what it refuses
#   6e  Prometheus Operator 0.95.2, one Prometheus, one Alertmanager
#   6f  one AlertmanagerConfig per team, and the label that makes it hold
#   6g  the footprint, then everything removed
#
# It creates the namespaces p08-04-vc-a, -capsule-system, -monitoring and
# -team-a, -b, -c, all labelled restricted: no step needs more, and step 6a
# shows what the chart's defaults ask for beyond it. It also creates the
# namespaces the two Tenants' owners make (Capsule labels them restricted), the
# Capsule and Prometheus Operator CRDs and RBAC, two Tenants and one
# GlobalTenantResource. Every Pod carries the guide's baseline; the Pods the
# lab runs itself are the pause image. Needs kubectl, helm, jq, curl,
# sha256sum and docker.
set +e

PAUSE='registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c'
# busybox 1.37.0 (index digest): its nslookup is the DNS client of the check in step 6b.
BUSYBOX='docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028'
# vCluster chart 0.38.0 and the digest charts.loft.sh/index.yaml publishes for it.
VC_CHART=0.38.0
VC_CHART_SHA256=01bb304b1aa201971a53c117d78ba709811e7388d2dca2b87a2d24f131045bc7
# Capsule chart 0.15.2 and the digest projectcapsule.github.io/charts publishes.
CAP_CHART=0.15.2
CAP_CHART_SHA256=df9c4b2eb90909851d38c861520384f236bbe240195b9f478785398809ae7a22
# Prometheus Operator v0.95.2 bundle.yaml, the release asset's published digest.
PO_VER=v0.95.2
PO_SHA256=4bc269572c7b0a6849a6933eef2843bf2a0eaa6e55eb5d7b185efe1d2dc44335
PO_IMG=sha256:7986c2afa118c9dea07d01c5e1a29555824582e92f6ee8607591d1a7178acf29
PO_RELOAD_IMG=sha256:cc74ddedad4ab1c49446971f6d51302ad4303d8660a2018af925c7f62c114304
PROM_IMG='quay.io/prometheus/prometheus:v3.16.0@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd'
AM_IMG='quay.io/prometheus/alertmanager:v0.35.1@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09'

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
if kubectl get crd -o name 2>/dev/null | grep -qE 'capsule\.clastix\.io|monitoring\.coreos\.com'; then
  echo "refusing to run: the cluster already has a Capsule or Prometheus Operator CRD" >&2; exit 2
fi

work=$(mktemp -d) && cd "$work" || exit 1
FAILS=0
PF_PID=""
redact() { sed -e "s|$work|work|g" -e "s|$HOME|~|g"; }
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$(printf '%s\n' "$cmd" | redact)"; eval "$cmd" 2>&1 | redact; echo; }
check() { if eval "$2" >/dev/null 2>&1; then echo "check: $1: ok"; else echo "check: $1: FAILED"; FAILS=$((FAILS+1)); fi; }
# until_ok SECONDS COMMAND: run COMMAND every 3 seconds until it succeeds.
until_ok() { local t=$1; shift; local end=$((SECONDS+t)); until eval "$*" >/dev/null 2>&1; do [ $SECONDS -ge $end ] && return 1; sleep 3; done; }

ALICE='--as=alice --as-group=projectcapsule.dev'
BOB='--as=bob --as-group=projectcapsule.dev'
AMAPI='/api/v1/namespaces/p08-04-monitoring/services/alertmanager-operated:web/proxy/api/v2/alerts'
AMSTATUS='/api/v1/namespaces/p08-04-monitoring/services/alertmanager-operated:web/proxy/api/v2/status'
export work PAUSE BUSYBOX ALICE BOB AMAPI AMSTATUS VC_CHART VC_CHART_SHA256 CAP_CHART CAP_CHART_SHA256 PO_VER PO_SHA256 PO_IMG PO_RELOAD_IMG PROM_IMG AM_IMG

cleanup() {
  [ -n "$PF_PID" ] && kill "$PF_PID" >/dev/null 2>&1
  kubectl delete tenant p08-04-solar p08-04-wind --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  kubectl delete globaltenantresource p08-04-default-deny --ignore-not-found >/dev/null 2>&1
  helm uninstall capsule --namespace p08-04-capsule-system --wait --timeout 3m >/dev/null 2>&1
  kubectl get crd -o name 2>/dev/null | grep -E 'capsule\.clastix\.io' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete -f "$work/po-bundle.yaml" --ignore-not-found --wait=false >/dev/null 2>&1
  helm uninstall team-a --namespace p08-04-vc-a --wait --timeout 3m >/dev/null 2>&1
  kubectl delete namespace p08-04-vc-a p08-04-capsule-system p08-04-monitoring p08-04-team-a p08-04-team-b p08-04-team-c p08-04-solar-dev p08-04-solar-prod p08-04-solar-extra p08-04-wind-dev --ignore-not-found --wait=false >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$work"' EXIT

# A Pod with the guide's baseline; NAME is replaced by sed.
cat > pod.tmpl <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: NAME
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $PAUSE
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
EOF

diag() { { echo "# $1 did not become ready:"; kubectl -n "$1" get pods 2>&1; kubectl -n "$1" get events 2>&1 | grep -E 'Warning|violates' | tail -8
  for p in $(kubectl -n "$1" get pods -o name | head -6); do kubectl -n "$1" logs "$p" --all-containers --tail=15 --previous 2>&1 | tail -15; kubectl -n "$1" logs "$p" --all-containers --tail=15 2>&1 | tail -15; done; } 2>&1 | cut -c1-300 | redact; }
label_of() { kubectl get ns "$1" -o json | jq -r --arg k "$2" '.metadata.labels[$k] // ""'; }

footprint() {
  local node; node=$(docker ps --filter label=io.x-k8s.kind.role=control-plane --format '{{.Names}}' | head -1)
  echo "-- footprint, $1"
  docker stats --no-stream --format 'node container {{.Name}}: {{.MemUsage}} ({{.MemPerc}}), {{.CPUPerc}} cpu' "$node" 2>&1
  kubectl get --raw "/api/v1/nodes/${node}/proxy/stats/summary" 2>/dev/null | jq -r '
    [.pods[] | {ns: .podRef.namespace, b: (.memory.workingSetBytes // 0)}] as $p
    | "all Pods, working set: \(($p | map(.b) | add) / 1048576 | floor) MiB in \($p | length) Pods",
      ($p | group_by(.ns) | map({ns: .[0].ns, mib: ((map(.b) | add) / 1048576 | floor)}) | sort_by(-.mib)[] | select(.ns | test("^(p08-04|kube-system)")) | "  \(.ns): \(.mib) MiB")'
  echo
}

echo '## step 6a: vCluster in a restricted namespace: what the chart asks for, then an install that complies'
run <<'CMD'
kubectl config current-context
kubectl version --client | head -1
kubectl version -o json | jq -r '"server " + .serverVersion.gitVersion'
helm version --short
CMD
run <<'CMD'
helm pull vcluster --repo https://charts.loft.sh --version "$VC_CHART" --destination .
echo "$VC_CHART_SHA256  vcluster-$VC_CHART.tgz" | sha256sum -c -
CMD
[ -f "vcluster-$VC_CHART.tgz" ] || { echo "the vCluster chart did not download"; exit 1; }
echo "$VC_CHART_SHA256  vcluster-$VC_CHART.tgz" | sha256sum -c - >/dev/null 2>&1 || { echo "the vCluster chart digest is not the published one"; exit 1; }
run <<'CMD'
kubectl create namespace p08-04-vc-a
kubectl label namespace p08-04-vc-a pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
CMD
echo '# deliberate: the chart with its default values, checked against the restricted namespace (server dry run, nothing is stored)'
run <<'CMD'
helm template team-a vcluster-$VC_CHART.tgz --namespace p08-04-vc-a | kubectl apply --dry-run=server -n p08-04-vc-a -f - 2>&1 | grep -E 'Warning|Error' | fold -s -w 150
CMD
echo '# the same chart with values that comply: the OSS image and the Kubernetes distribution pinned by digest, a non-root user, a read-only root file system, no telemetry, a host quota of 5 Pods'
run <<'CMD'
cat > vc-values.yaml <<'YAML'
controlPlane:
  distro:
    k8s:
      enabled: true
      image:
        tag: "v1.36.6@sha256:967b956bd407adcacc5e6323bb20346c58e190d8a292cc63dea7cef60b5e9cbc"
      securityContext: &container
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        capabilities: {drop: ["ALL"]}
  statefulSet:
    image:
      repository: loft-sh/vcluster-oss
      tag: "0.38.0@sha256:d8214360f7c1c62eabce0f15ca39d5a701b95bfb82b4a4bc0e9233f591e7f3d4"
    resources:
      requests: {cpu: 100m, memory: 256Mi, ephemeral-storage: 256Mi}
      limits: {memory: 1Gi, ephemeral-storage: 2Gi}
    security:
      podSecurityContext: &pod
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        fsGroup: 12345
        seccompProfile: {type: RuntimeDefault}
      containerSecurityContext: *container
    persistence:
      volumeClaim: {enabled: false}
  coredns:
    deployment:
      image: "registry.k8s.io/coredns/coredns:v1.14.2@sha256:e7e6440cfd1e919280958f5b5a6ab2b184d385bba774c12ad2a9e1e4183f90d9"
    security:
      podSecurityContext: *pod
      containerSecurityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        capabilities: {drop: ["ALL"], add: ["NET_BIND_SERVICE"]}
policies:
  podSecurityStandard: restricted
  resourceQuota:
    enabled: true
    quota: {count/pods: 5}
  limitRange: {enabled: true}
telemetry: {enabled: false}
YAML
helm install team-a vcluster-$VC_CHART.tgz --namespace p08-04-vc-a -f vc-values.yaml --wait --timeout 5m
CMD
until_ok 30 "kubectl -n p08-04-vc-a get secret vc-team-a" || diag p08-04-vc-a
until_ok 180 "kubectl -n p08-04-vc-a get pods --no-headers | grep coredns | grep -q ' 1/1 .*Running'" || diag p08-04-vc-a
kubectl -n p08-04-vc-a port-forward svc/team-a 18443:443 >/dev/null 2>&1 &
PF_PID=$!
vc_connect() {
  kubectl -n p08-04-vc-a get secret vc-team-a -o jsonpath='{.data.config}' | base64 -d > vc-a.kubeconfig &&
    kubectl --kubeconfig vc-a.kubeconfig config set-cluster "$(kubectl --kubeconfig vc-a.kubeconfig config view -o jsonpath='{.clusters[0].name}')" --server=https://localhost:18443 >/dev/null
}
export VC=vc-a.kubeconfig
until_ok 120 "vc_connect && kubectl --kubeconfig $VC get namespace default" || diag p08-04-vc-a
echo '# the virtual cluster'"'"'s CoreDNS Pod runs under the restricted contexts, with NET_BIND_SERVICE added back to the dropped capabilities'
run <<'CMD'
kubectl -n p08-04-vc-a get pods
kubectl --kubeconfig "$VC" -n kube-system get deployment,service
kubectl -n p08-04-vc-a get resourcequota vc-team-a -o json | jq -r '"host ResourceQuota vc-team-a, Pods used/hard: \(.status.used["count/pods"])/\(.status.hard["count/pods"])"'
kubectl -n p08-04-vc-a get limitrange -o name
CMD

echo '## step 6b: what is virtual and what is shared'
run <<'CMD'
kubectl --kubeconfig "$VC" version -o json | jq -r '"virtual cluster server " + .serverVersion.gitVersion'
kubectl --kubeconfig "$VC" auth can-i '*' '*'
kubectl --kubeconfig "$VC" get namespaces
CMD
echo '# a CRD and a namespace created inside the virtual cluster exist only there'
run <<'CMD'
cat <<'YAML' | kubectl --kubeconfig "$VC" apply -f -
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: widgets.example.com
spec:
  group: example.com
  scope: Namespaced
  names: {plural: widgets, singular: widget, kind: Widget}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}
YAML
kubectl --kubeconfig "$VC" create namespace team-a-prod
kubectl --kubeconfig "$VC" get crd widgets.example.com -o name
kubectl get crd widgets.example.com -o name
kubectl get namespace team-a-prod -o name
CMD
echo '# a Deployment of two Pods in the virtual cluster: the host runs them'
run <<'CMD'
kubectl --kubeconfig "$VC" create namespace demo
cat <<YAML | kubectl --kubeconfig "$VC" apply -n demo -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 2
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $PAUSE
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 64Mi}
YAML
kubectl --kubeconfig "$VC" -n demo rollout status deploy/web --timeout=180s
CMD
run <<'CMD'
echo "inside the virtual cluster:"
kubectl --kubeconfig "$VC" -n demo get pods -o wide
echo "on the host, the same Pods:"
kubectl -n p08-04-vc-a get pods -o wide
CMD
run <<'CMD'
echo "node of every Pod in the host namespace:"
kubectl -n p08-04-vc-a get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
echo "nodes of the host:"
kubectl get nodes -o name
echo "nodes the virtual cluster shows:"
kubectl --kubeconfig "$VC" get nodes -o name
CMD
echo '# DNS inside the virtual cluster: a Service made there, looked up by a Pod made there (the Pod uses the virtual CoreDNS, which the host does not know about)'
run <<'CMD'
kubectl --kubeconfig "$VC" -n demo create service clusterip web --tcp=80:8080
cat <<YAML | kubectl --kubeconfig "$VC" -n demo apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: dns-probe
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: probe
      image: $BUSYBOX
      command: ["sh", "-c", "nslookup web.demo.svc.cluster.local; nslookup kubernetes.default.svc.cluster.local"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
YAML
kubectl --kubeconfig "$VC" -n demo wait --for=jsonpath='{.status.phase}'=Succeeded pod/dns-probe --timeout=180s
kubectl --kubeconfig "$VC" -n demo logs dns-probe
kubectl --kubeconfig "$VC" -n demo get service web -o jsonpath='virtual Service web, ClusterIP {.spec.clusterIP}{"\n"}'
CMD
check "a Pod in the virtual cluster resolves a Service made in the virtual cluster" "kubectl --kubeconfig $VC -n demo logs dns-probe | grep -q 'Name:.*web.demo.svc.cluster.local'"
kubectl --kubeconfig "$VC" -n demo delete pod dns-probe --wait=false >/dev/null 2>&1
echo '# deliberate: a privileged Pod inside the virtual cluster'
run <<'CMD'
kubectl --kubeconfig "$VC" -n demo run escape-probe --image="$PAUSE" --privileged --restart=Never
kubectl -n p08-04-vc-a get pods -o name | grep -c escape-probe
CMD
echo '# deliberate: five replicas inside, a host quota of 5 Pods for the whole namespace (the control plane and the virtual CoreDNS count)'
run <<'CMD'
kubectl --kubeconfig "$VC" -n demo scale deploy/web --replicas=5
sleep 40
kubectl --kubeconfig "$VC" -n demo get pods --no-headers | awk '{print $3}' | sort | uniq -c
kubectl -n p08-04-vc-a get resourcequota vc-team-a -o json | jq -r '"host quota, Pods used/hard: \(.status.used["count/pods"])/\(.status.hard["count/pods"])"'
CMD
kubectl --kubeconfig "$VC" -n demo scale deploy/web --replicas=2 >/dev/null 2>&1
check "the virtual cluster's Pods run as Pods of the host namespace" "[ \"\$(kubectl -n p08-04-vc-a get pods -o name | wc -l)\" -ge 3 ]"
check "the CRD made inside is absent on the host" "! kubectl get crd widgets.example.com"
footprint "after the virtual cluster"

echo '## step 6c: Capsule, and two Tenants'
run <<'CMD'
helm pull capsule --repo https://projectcapsule.github.io/charts --version "$CAP_CHART" --destination .
echo "$CAP_CHART_SHA256  capsule-$CAP_CHART.tgz" | sha256sum -c -
CMD
[ -f "capsule-$CAP_CHART.tgz" ] || { echo "the Capsule chart did not download"; exit 1; }
echo "$CAP_CHART_SHA256  capsule-$CAP_CHART.tgz" | sha256sum -c - >/dev/null 2>&1 || { echo "the Capsule chart digest is not the published one"; exit 1; }
run <<'CMD'
kubectl create namespace p08-04-capsule-system
kubectl label namespace p08-04-capsule-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
cat > cap-values.yaml <<'YAML'
manager:
  image:
    tag: "v0.15.2@sha256:dea92877d23f56e48190f8cb078586cabdbdbe6c4886d14f1593d0035ef5ef44"
  resources:
    requests: {cpu: 50m, memory: 64Mi}
    limits: {memory: 256Mi}
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    runAsNonRoot: true
    capabilities: {drop: ["ALL"]}
certManager: {generateCertificates: false}
tls: {create: true, enableController: true}
global:
  jobs:
    kubectl:
      image:
        tag: "v1.35@sha256:eba976b9c2e9208c7e72a19e89fb8f84519e3b749235efbc0ea0fee6cdfc2ff2"
YAML
helm install capsule capsule-$CAP_CHART.tgz --namespace p08-04-capsule-system -f cap-values.yaml --wait --timeout 5m
CMD
until_ok 120 "kubectl get crd tenants.capsule.clastix.io && kubectl -n p08-04-capsule-system rollout status deploy/capsule-controller-manager --timeout=10s" || diag p08-04-capsule-system
run <<'CMD'
kubectl -n p08-04-capsule-system get pods
kubectl get capsuleconfiguration default -o jsonpath='{.spec.users}{"\n"}'
kubectl get crd tenants.capsule.clastix.io -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
CMD
echo '# two Tenants: alice owns solar (two namespaces at most, one quota for the whole Tenant, Pod Security labels the owner cannot change), bob owns wind'
run <<'CMD'
cat <<'YAML' | kubectl apply -f -
apiVersion: capsule.clastix.io/v1beta2
kind: Tenant
metadata:
  name: p08-04-solar
  labels:
    lab: p08-04
spec:
  owners:
    - {kind: User, name: alice}
  namespaceOptions:
    quota: 2
  rules:
    - quota:
        - name: compute
          hard:
            pods: "3"
            requests.memory: 256Mi
    - enforce:
        action: allow
        metadata:
          - apiGroups: ["v1"]
            kinds: [Namespace]
            labels:
              pod-security.kubernetes.io/enforce: {managed: restricted}
              pod-security.kubernetes.io/audit: {managed: restricted}
              pod-security.kubernetes.io/warn: {managed: restricted}
---
apiVersion: capsule.clastix.io/v1beta2
kind: Tenant
metadata:
  name: p08-04-wind
  labels:
    lab: p08-04
spec:
  owners:
    - {kind: User, name: bob}
  rules:
    - enforce:
        action: allow
        metadata:
          - apiGroups: ["v1"]
            kinds: [Namespace]
            labels:
              pod-security.kubernetes.io/enforce: {managed: restricted}
              pod-security.kubernetes.io/audit: {managed: restricted}
              pod-security.kubernetes.io/warn: {managed: restricted}
---
apiVersion: capsule.clastix.io/v1beta2
kind: GlobalTenantResource
metadata:
  name: p08-04-default-deny
spec:
  tenantSelector:
    matchLabels: {lab: p08-04}
  resyncPeriod: 20s
  resources:
    - rawItems:
        - apiVersion: networking.k8s.io/v1
          kind: NetworkPolicy
          metadata: {name: default-deny}
          spec:
            podSelector: {}
            policyTypes: [Ingress, Egress]
YAML
CMD
sleep 5
run <<'CMD'
kubectl get tenants
CMD

echo '## step 6d: what Capsule enforces on a tenant, and what it refuses'
run <<'CMD'
kubectl $ALICE create namespace p08-04-solar-dev
kubectl $ALICE create namespace p08-04-solar-prod
kubectl $BOB create namespace p08-04-wind-dev
kubectl get namespaces -l capsule.clastix.io/tenant -L capsule.clastix.io/tenant -L pod-security.kubernetes.io/enforce
CMD
until_ok 60 "[ \"\$(kubectl get tenant p08-04-solar -o jsonpath='{.status.size}')\" = 2 ]"
echo '# deliberate: a third namespace for alice, and two users who are in no Tenant'
run <<'CMD'
kubectl $ALICE create namespace p08-04-solar-extra
kubectl --as=carol --as-group=projectcapsule.dev create namespace p08-04-carol-ns
kubectl --as=dave create namespace p08-04-dave-ns
CMD
until_ok 90 "kubectl -n p08-04-solar-dev get networkpolicy default-deny && kubectl -n p08-04-solar-prod get networkpolicy default-deny && kubectl -n p08-04-wind-dev get networkpolicy default-deny"
run <<'CMD'
kubectl -n p08-04-solar-dev get networkpolicy
kubectl -n p08-04-solar-dev get rolebindings
kubectl $ALICE auth can-i create pods -n p08-04-solar-dev
kubectl $ALICE auth can-i create pods -n p08-04-wind-dev
kubectl $ALICE auth can-i create pods -n kube-system
kubectl $ALICE auth can-i list nodes
CMD
echo '# the Tenant quota is one budget for both namespaces: three Pods fit, the fourth is refused'
run <<'CMD'
for n in a1 a2; do sed "s/^  name: NAME$/  name: $n/" pod.tmpl | kubectl $ALICE apply -n p08-04-solar-dev -f -; done
for n in a3 a4; do sed "s/^  name: NAME$/  name: $n/" pod.tmpl | kubectl $ALICE apply -n p08-04-solar-prod -f -; done
kubectl get globalresourcequota
kubectl get tenant p08-04-solar -o jsonpath='{.status.namespaces}{"\n"}'
CMD
echo '# deliberate: the owner relabels her namespace (the label is put back), deletes the guard rail, and reaches into the other tenant'
run <<'CMD'
kubectl $ALICE label namespace p08-04-solar-dev pod-security.kubernetes.io/enforce=privileged --overwrite
sleep 10
kubectl get namespace p08-04-solar-dev -L pod-security.kubernetes.io/enforce
kubectl $ALICE -n p08-04-solar-dev delete networkpolicy default-deny
kubectl $ALICE -n p08-04-wind-dev get pods
kubectl $ALICE get namespace p08-04-wind-dev
CMD
echo '# deliberate: a privileged Pod in the tenant namespace, refused by the label Capsule set'
run <<'CMD'
kubectl $ALICE -n p08-04-solar-dev run escape-probe --image="$PAUSE" --privileged --restart=Never --dry-run=server
CMD
echo '# what is still shared: both tenants run on the same node and kernel, and the API server is one'
run <<'CMD'
kubectl -n p08-04-solar-dev get pod a1 -o jsonpath='alice a1 node: {.spec.nodeName}{"\n"}'
sed "s/^  name: NAME$/  name: b1/" pod.tmpl | kubectl $BOB apply -n p08-04-wind-dev -f -
kubectl -n p08-04-wind-dev get pod b1 -o jsonpath='bob b1 node:   {.spec.nodeName}{"\n"}'
kubectl get node -o jsonpath='kernel of that node: {.items[0].status.nodeInfo.kernelVersion}{"\n"}'
CMD
check "Capsule put the owner's label back" "[ \"\$(label_of p08-04-solar-dev pod-security.kubernetes.io/enforce)\" = restricted ]"
check "the fourth Pod of the Tenant was refused" "! kubectl -n p08-04-solar-prod get pod a4 -o name"
footprint "with the virtual cluster and Capsule"

echo '## step 6e: Prometheus Operator, one Prometheus and one Alertmanager'
run <<'CMD'
curl -fsSL -o bundle.yaml "https://github.com/prometheus-operator/prometheus-operator/releases/download/$PO_VER/bundle.yaml"
echo "$PO_SHA256  bundle.yaml" | sha256sum -c -
CMD
[ -f bundle.yaml ] && echo "$PO_SHA256  bundle.yaml" | sha256sum -c - >/dev/null 2>&1 || { echo "the operator bundle is not the published one"; exit 1; }
echo '# the bundle installs into the default namespace; here the namespace is renamed, and the two images get their digests'
run <<'CMD'
sed -e 's/^\( *\)namespace: default$/\1namespace: p08-04-monitoring/' \
    -e "s|quay.io/prometheus-operator/prometheus-operator:$PO_VER|quay.io/prometheus-operator/prometheus-operator:$PO_VER@$PO_IMG|" \
    -e "s|--prometheus-config-reloader=quay.io/prometheus-operator/prometheus-config-reloader:$PO_VER|--prometheus-config-reloader=quay.io/prometheus-operator/prometheus-config-reloader:$PO_VER@$PO_RELOAD_IMG|" \
    bundle.yaml > po-bundle.yaml
diff bundle.yaml po-bundle.yaml | grep -c '^>'
kubectl create namespace p08-04-monitoring
kubectl label namespace p08-04-monitoring pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl apply --server-side -f po-bundle.yaml | grep -v '^customresourcedefinition'
kubectl -n p08-04-monitoring rollout status deploy/prometheus-operator --timeout=180s
CMD
run <<'CMD'
kubectl get crd alertmanagerconfigs.monitoring.coreos.com -o jsonpath='{range .spec.versions[*]}AlertmanagerConfig {.name} served={.served} storage={.storage}{"\n"}{end}'
CMD
echo '# a ServiceAccount for Prometheus that can read endpoints in this namespace only, then Alertmanager and Prometheus. AlertmanagerConfigs are read from namespaces labelled team, with the default OnNamespace matcher.'
run <<'CMD'
cat <<YAML | kubectl apply -n p08-04-monitoring -f -
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: prometheus-discovery}
rules:
  - apiGroups: [""]
    resources: [endpoints, services, pods]
    verbs: [get, list, watch]
  - apiGroups: [discovery.k8s.io]
    resources: [endpointslices]
    verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: prometheus-discovery}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: prometheus-discovery}
subjects:
  - {kind: ServiceAccount, name: prometheus, namespace: p08-04-monitoring}
---
apiVersion: monitoring.coreos.com/v1
kind: Alertmanager
metadata: {name: alertmanager}
spec:
  image: $AM_IMG
  replicas: 1
  automountServiceAccountToken: false
  alertmanagerConfigSelector: {}
  alertmanagerConfigNamespaceSelector:
    matchExpressions:
      - {key: team, operator: Exists}
  alertmanagerConfigMatcherStrategy: {type: OnNamespace}
  resources:
    requests: {cpu: 10m, memory: 48Mi}
    limits: {memory: 128Mi}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 2000
    fsGroup: 2000
    seccompProfile: {type: RuntimeDefault}
---
apiVersion: monitoring.coreos.com/v1
kind: Prometheus
metadata: {name: prometheus}
spec:
  image: $PROM_IMG
  replicas: 1
  serviceAccountName: prometheus
  evaluationInterval: 15s
  additionalArgs:
    - {name: rules.alert.resend-delay, value: 15s}
  retention: 1h
  ruleSelector: {}
  ruleNamespaceSelector:
    matchExpressions:
      - {key: team, operator: Exists}
  alerting:
    alertmanagers:
      - {namespace: p08-04-monitoring, name: alertmanager-operated, port: web, apiVersion: v2}
  resources:
    requests: {cpu: 50m, memory: 128Mi}
    limits: {memory: 384Mi}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 2000
    fsGroup: 2000
    seccompProfile: {type: RuntimeDefault}
YAML
CMD
until_ok 240 "kubectl -n p08-04-monitoring wait --for=condition=Ready pod -l app.kubernetes.io/name=alertmanager --timeout=10s && kubectl -n p08-04-monitoring wait --for=condition=Ready pod -l app.kubernetes.io/name=prometheus --timeout=10s" || diag p08-04-monitoring
run <<'CMD'
kubectl -n p08-04-monitoring get pods
CMD

echo '## step 6f: one AlertmanagerConfig per team'
run <<'CMD'
for t in a b c; do
  kubectl create namespace p08-04-team-$t
  kubectl label namespace p08-04-team-$t team=$t pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
CMD
echo '# teams a and b each own one route with no matcher and one receiver. Team c has an alert and no route. Team a also has a rule that writes team b'"'"'s namespace into its alert.'
run <<'CMD'
for t in a b; do
cat <<YAML | kubectl apply -n p08-04-team-$t -f -
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
metadata: {name: team-$t}
spec:
  route: {receiver: pager-$t, groupBy: [alertname], groupWait: 5s}
  receivers:
    - name: pager-$t
      webhookConfigs:
        - url: http://pager.p08-04-team-$t.svc.cluster.local:8080/alerts
YAML
done
for t in a b c; do
cat <<YAML | kubectl apply -n p08-04-team-$t -f -
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: team-$t}
spec:
  groups:
    - name: team-$t
      interval: 15s
      rules:
        - {alert: Team$(echo $t | tr a-z A-Z)Down, expr: vector(1), labels: {severity: page}}
YAML
done
cat <<'YAML' | kubectl apply -n p08-04-team-a -f -
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: team-a-spoof}
spec:
  groups:
    - name: spoof
      interval: 15s
      rules:
        - {alert: SpoofFromA, expr: vector(1), labels: {severity: page, namespace: p08-04-team-b}}
YAML
CMD
ROUTES='.[] | select(.status.state == "active") | [.labels.alertname, (.labels.namespace // "(no namespace label)"), ([.receivers[].name] | join(","))] | @tsv'
export ROUTES
until_ok 240 "kubectl get --raw '$AMSTATUS' | jq -e '.config.original | contains(\"pager-b\")'" || { kubectl get alertmanagerconfig -A 2>&1 | redact; kubectl -n p08-04-monitoring logs deploy/prometheus-operator --tail=15 2>&1 | cut -c1-300 | redact; }
echo '# the routes Alertmanager runs: each team'"'"'s route sits under a matcher the Operator adds'
run <<'CMD'
kubectl get --raw "$AMSTATUS" | jq -r '.config.original' | sed -n '/^route:/,/^receivers:/p'
CMD
until_ok 180 "[ \$(kubectl get --raw '$AMAPI' | jq '[.[] | select(.status.state==\"active\")] | length') -ge 4 ]"
echo '# alert, the namespace label it carries, and the receivers Alertmanager routed it to'
run <<'CMD'
kubectl get --raw "$AMAPI" | jq -r "$ROUTES" | sort
CMD
echo '# the Prometheus now enforces the namespace label on every alert from a PrometheusRule; the alerts it sent without the label expire within a minute'
run <<'CMD'
kubectl -n p08-04-monitoring patch prometheus prometheus --type=merge -p '{"spec":{"enforcedNamespaceLabel":"namespace"}}'
CMD
until_ok 300 "kubectl get --raw '$AMAPI' | jq -e '[.[] | select(.status.state==\"active\")] | length == 4 and all(.labels.namespace != null)'"
run <<'CMD'
kubectl get --raw "$AMAPI" | jq -r "$ROUTES" | sort
CMD
receivers_of() { kubectl get --raw "$AMAPI" | jq -c --arg n "$1" '[.[] | select(.labels.alertname == $n) | .receivers[].name]'; }
check "team a's alert reaches team a's receiver only" "[ \"\$(receivers_of TeamADown)\" = '[\"p08-04-team-a/team-a/pager-a\"]' ]"
check "team b's alert reaches team b's receiver only" "[ \"\$(receivers_of TeamBDown)\" = '[\"p08-04-team-b/team-b/pager-b\"]' ]"
check "the spoofed alert is team a's own once the label is enforced" "[ \"\$(receivers_of SpoofFromA)\" = '[\"p08-04-team-a/team-a/pager-a\"]' ]"
check "an alert with no AlertmanagerConfig falls to the default receiver" "[ \"\$(receivers_of TeamCDown)\" = '[\"null\"]' ]"

echo '## step 6g: the footprint, then everything removed'
footprint "with the virtual cluster, Capsule, Prometheus Operator, Prometheus and Alertmanager"
run <<'CMD'
cat /proc/pressure/memory
CMD
cleanup
until_ok 240 "[ \$(kubectl get ns -o name | grep -c 'p08-04-') -eq 0 ] && [ \$(kubectl get crd -o name | grep -cE 'capsule.clastix.io|monitoring.coreos.com') -eq 0 ]"
run <<'CMD'
kubectl get ns -o name | grep -c 'p08-04-'
kubectl get crd -o name | grep -cE 'capsule.clastix.io|monitoring.coreos.com'
helm list -A --short | grep -c -E 'team-a|capsule'
CMD
echo "lab 08.04 vcluster done, $FAILS failed check(s)"
[ "$FAILS" -eq 0 ]
