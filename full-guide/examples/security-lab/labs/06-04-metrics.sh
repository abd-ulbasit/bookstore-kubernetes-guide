#!/usr/bin/env bash
# Lab 06.04, steps 5 to 9: where the autoscalers get their numbers. Tier A (kind).
#
# What it shows. (5) A Prometheus query served to the HPA through
# prometheus-adapter on custom.metrics.k8s.io: the HPA on catalog reports
# ScalingActive False before the adapter and True after, and scales on the
# request rate. (6) KEDA's Prometheus scaler beside the RabbitMQ one: `or
# vector(0)`, activationThreshold and fallback. (7) HPA behaviour on 1.37: the
# tolerance field, the stabilization window, and native scale to zero on an
# external metric. (8) In-place Pod resize: the resize subresource, resizePolicy,
# the restart count, the Deferred and Infeasible outcomes, and pod-level
# resources. (9) VPA in InPlaceOrRecreate mode applying a recommendation to
# running Pods, once its admission controller is running: the updater skips its
# loop without one.
#
# What it creates. Its own kind cluster, p06-04-metrics (one node), in its own
# kubeconfig file, so no cluster of yours is touched. It refuses to run if a
# cluster of that name exists, and it checks that the kubectl context starts
# with kind-. In it: five namespaces, p06-04-app, p06-04-monitoring,
# p06-04-keda, p06-04-vpa and p06-04-metrics-server, each labelled restricted,
# and a stand-in catalog (the guide's catalog image, built here, with no
# database) and two tiny stand-ins for a queue and its consumers. Every
# workload carries the section 1 baseline. The cluster is deleted at the end.
# Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow. Never set it on a cluster whose data you need.
# The kubelet asks the cluster CA for a serving certificate (serverTLSBootstrap),
# as 06.04 step 0 does, so metrics-server verifies the kubelet. The Pod
# Security default is the one of examples/security-lab/kind/. On Kubernetes
# 1.37 the HPAScaleToZero gate is on by default, so no gate is set here.
#
# Tools. kind, kubectl and Helm are downloaded at a pinned release and checked
# against the SHA-256 published beside it. kind is used from the machine when
# it reports the pinned version (the lab host wraps the same release), and the
# download is used otherwise. Helm's repositories and cache live in the work
# directory, not in your Helm configuration. Third-party images are pinned by
# digest. docker, jq, curl and openssl are taken from the machine. Run it from any directory;
# it needs docker on this machine to build the catalog image.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
# need CMD...: stop the lab when something every later step needs has not happened.
need() { "$@" >/dev/null 2>&1 || { echo "stopping: $* failed" >&2; exit 3; }; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v4.3.3
CLUSTER=p06-04-metrics
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# quay.io/prometheus/prometheus:v3.16.0
PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
# busybox:1.37.0
BUSYBOX=busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
GUIDE=$REPO/full-guide
PSA="$GUIDE/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in jq curl openssl; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
# Helm keeps its repositories and cache in the work directory, so the lab adds
# nothing to your own Helm configuration.
export HELM_CONFIG_HOME="$work/helm/config" HELM_CACHE_HOME="$work/helm/cache" HELM_DATA_HOME="$work/helm/data"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  # The catalog image built for the lab, if the run stopped before step 9e.
  docker rmi bookstore/catalog:p06-04-lab >/dev/null 2>&1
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
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4df87b2eb63600185b960efb3eb16524e4cc50a0165555943639fae4ca462637 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=f9159afca8952e25e7fd4f9b74b07cb402b11a6c38c5366f930cfd2ef27f5462 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=5507653dc84c6df03802241446486777b421737ea15cf16f5bc59db8b31244fe ;;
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

echo '## step 5a: the tools, each at a pinned release and checked against a published SHA-256'
K="https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch"
get "kind $KIND_V" "$K" "$KIND_SHA" "$K.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
H="https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz"
get "helm $HELM_V" "$H" "$HELM_SHA" "$H.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C bin --strip-components=1 "$os-$arch/helm" && rm helm.tgz
chmod +x bin/kind bin/kubectl bin/helm
# The lab host's kind is a wrapper around this same release; keep it when it reports the pinned version.
outer_path=${PATH#"$work/bin:"}
if PATH=$outer_path kind version 2>/dev/null | grep -q " $KIND_V "; then rm bin/kind; fi
echo
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## step 5b: a kind cluster of its own, with kubelet serving certificates'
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
      - |
        apiVersion: kubelet.config.k8s.io/v1beta1
        kind: KubeletConfiguration
        serverTLSBootstrap: true
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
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
run <<'CMD'
kubectl get nodes
CMD
# The kubelet-serving requests: approve one only after checking it comes from the node.
wait_until 120 sh -c 'kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name | grep -q .'
run <<'CMD'
for c in $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name); do
  u=$(kubectl get "$c" -o jsonpath='{.spec.username}')
  echo "${c#*/} $u"
done
CMD
ok=1
for c in $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name); do
  u=$(kubectl get "$c" -o jsonpath='{.spec.username}')
  kubectl get nodes -o name | sed 's|node/||' | grep -qx "${u#system:node:}" || ok=0
done
[ "$ok" = 1 ] || { echo 'stopping: a request does not come from a node' >&2; exit 3; }
run <<'CMD'
kubectl certificate approve $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name)
CMD

mkns() { kubectl create namespace "$1" >/dev/null && kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null; }
for n in p06-04-app p06-04-monitoring p06-04-keda p06-04-vpa p06-04-metrics-server; do mkns $n; done
run <<'CMD'
kubectl get namespaces -l pod-security.kubernetes.io/enforce=restricted
CMD

# ---------------------------------------------------------------------------
# Quiet set-up: values files, the baseline workloads. Each Deployment carries
# the section 1 baseline.
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null 2>&1
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1
helm repo add kedacore https://kedacore.github.io/charts >/dev/null 2>&1
helm repo add fairwinds-stable https://charts.fairwinds.com/stable >/dev/null 2>&1
helm repo update >/dev/null 2>&1

cat >ms-values.yaml <<'YAML'
image:
  # registry.k8s.io/metrics-server/metrics-server:v0.9.0
  tag: "v0.9.0@sha256:d9862115e7c7881280d3d75ca26bda8ffc0fc213315979575bf23ce9826205c0"
YAML
cat >keda-values.yaml <<'YAML'
image:
  keda:
    tag: "2.21.0@sha256:81fe6547ce8d1cc29273f887b76507e9b853e5bc1f875ec23fe60061a38ed809"
  metricsApiServer:
    tag: "2.21.0@sha256:255375037fe592732eeb554743aae360c2da88cf0b9b1258d0a987ef885f0881"
  webhooks:
    tag: "2.21.0@sha256:e1969628cca6123e32eea13c47c75817091af2657fa68d9d0d58a8620d1b75b1"
YAML
cat >vpa-values.yaml <<'YAML'
admissionController:
  enabled: false
recommender:
  image:
    tag: "1.7.1@sha256:89cea705535f9d8df6e62d5084916ec447e85d64369cfff2f7c6ac9d1cc5cd1e"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
updater:
  image:
    tag: "1.7.1@sha256:feb42a5269708d065d5a43c5379d0e4700c3eca333231723d6a7c24f222ab446"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
YAML

# A busybox Deployment with the baseline: busybox_deploy NAME REPLICAS 'SHELL COMMAND'.
busybox_deploy() {
  local cmd=${3//\"/\\\"}
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: { name: $1, namespace: p06-04-app }
spec:
  replicas: $2
  selector: { matchLabels: { app: $1 } }
  template:
    metadata: { labels: { app: $1 } }
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sh", "-c", "$cmd"]
          ports: [{ name: http, containerPort: 8080 }]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 5m, memory: 4Mi }
            limits: { cpu: 100m, memory: 16Mi }
          volumeMounts: [{ name: tmp, mountPath: /tmp }, { name: www, mountPath: /www }]
      volumes: [{ name: tmp, emptyDir: {} }, { name: www, emptyDir: {} }]
YAML
}
# backlog N: set the stand-in queue's depth, the series lab_backlog{queue="jobs"}.
backlog() { kubectl -n p06-04-app exec deploy/backlog -- sh -c "printf '# TYPE lab_backlog gauge\nlab_backlog{queue=\"jobs\"} $1\n' > /www/metrics.txt"; }
# prom 'QUERY': ask Prometheus through the API server's service proxy.
prom() { kubectl get --raw "/api/v1/namespaces/p06-04-monitoring/services/prometheus:9090/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" | jq -r 'if (.data.result|length)==0 then "empty result" else (.data.result[] | (.metric|tojson) + " " + .value[1]) end'; }
# spec_is DEPLOY N: succeed when the Deployment's desired replica count is N.
spec_is() { [ "$(kubectl -n p06-04-app get deploy "$1" -o jsonpath='{.spec.replicas}')" = "$2" ]; }
# sample TOTAL EVERY CMD: print the clock and run CMD every EVERY seconds for TOTAL seconds.
sample() {
  local total=$1 every=$2 cmd=$3 t0=$SECONDS
  printf '$ every %ss for %ss: %s\n' "$every" "$total" "$cmd"
  while :; do printf 't=+%ss\n' "$((SECONDS-t0))"; eval "$cmd" 2>&1; [ $((SECONDS-t0)) -ge "$total" ] && break; sleep "$every"; done
  echo
}
conds() { kubectl -n p06-04-app get "$1" "$2" -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'; }

# hpa_at HPA N: succeed when the HPA reports N current replicas (its status lags the scale by one sync).
hpa_at() { [ "$(kubectl -n p06-04-app get hpa "$1" -o jsonpath='{.status.currentReplicas}')" = "$2" ]; }
# reason_is HPA TYPE REASON: succeed when the HPA's condition TYPE has that reason.
reason_is() { [ "$(kubectl -n p06-04-app get hpa "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].reason}")" = "$3" ]; }
NS=p06-04-app

# ---------------------------------------------------------------------------
echo '## step 5c: metrics-server, with the kubelet check left on'
run <<'CMD'
helm install metrics-server metrics-server/metrics-server --version 3.14.0 --namespace p06-04-metrics-server -f ms-values.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
CMD
wait_until 180 kubectl top nodes
run <<'CMD'
kubectl top nodes
CMD

echo '## step 5d: the catalog image is built here, loaded, and run with its stand-ins'
( cd "$GUIDE" && run <<'CMD'
docker build -q -t bookstore/catalog:p06-04-lab examples/bookstore/app/catalog >/dev/null && docker image inspect bookstore/catalog:p06-04-lab --format '{{.Config.User}} {{.Os}}/{{.Architecture}}'
CMD
)
run <<'CMD'
kind load docker-image bookstore/catalog:p06-04-lab --name p06-04-metrics 2>&1 | grep -c 'Image:'
CMD

# The workloads of namespace p06-04-app, quiet: catalog (in-memory, no database),
# a stand-in queue that serves a series the lab sets by hand, and a load pod.
cat >app.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: { name: catalog, namespace: $NS }
spec:
  replicas: 2
  selector: { matchLabels: { app: catalog } }
  template:
    metadata: { labels: { app: catalog } }
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: catalog
          image: bookstore/catalog:p06-04-lab
          ports: [{ name: http, containerPort: 8080 }]
          readinessProbe: { httpGet: { path: /readyz, port: http }, periodSeconds: 5 }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 100m, memory: 16Mi }
            limits: { memory: 64Mi }
          volumeMounts: [{ name: tmp, mountPath: /tmp }]
      volumes: [{ name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: catalog, namespace: $NS }
spec:
  selector: { app: catalog }
  ports: [{ name: http, port: 8080, targetPort: http }]
---
apiVersion: v1
kind: Service
metadata: { name: backlog, namespace: $NS }
spec:
  selector: { app: backlog }
  ports: [{ name: http, port: 8080, targetPort: http }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-ingress, namespace: $NS }
spec: { podSelector: {}, policyTypes: [Ingress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-prometheus-scrape, namespace: $NS }
spec:
  podSelector: { matchExpressions: [{ key: app, operator: In, values: [catalog, backlog] }] }
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: p06-04-monitoring } } }]
      ports: [{ port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-load-to-catalog, namespace: $NS }
spec:
  podSelector: { matchLabels: { app: catalog } }
  ingress:
    - from: [{ podSelector: { matchLabels: { app: load } } }]
      ports: [{ port: 8080 }]
YAML
kubectl apply -f app.yaml >/dev/null
busybox_deploy backlog 1 "{ echo '# TYPE lab_backlog gauge'; echo 'lab_backlog{queue=\"jobs\"} 0'; } > /www/metrics.txt; exec httpd -f -p 8080 -h /www"
busybox_deploy load 0 "while :; do wget -q -O /dev/null http://catalog:8080/books; done"
need kubectl -n $NS rollout status deploy/catalog deploy/backlog --timeout=240s
run <<'CMD'
kubectl -n p06-04-app get pods
CMD

# ---------------------------------------------------------------------------
echo '## step 5e (deliberate): an HPA on a Pods metric, before any adapter serves it'
run <<'CMD'
kubectl get apiservice v1beta1.custom.metrics.k8s.io
CMD
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: catalog, namespace: p06-04-app }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: catalog }
  minReplicas: 2
  maxReplicas: 4
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 70 } }
    - type: Pods
      pods:
        metric: { name: http_requests_per_second }
        target: { type: AverageValue, averageValue: "10" }
  behavior:
    scaleDown: { stabilizationWindowSeconds: 30 }   # lab only: the chapter's HPA keeps 300
YAML
CMD
wait_until 120 reason_is catalog ScalingActive FailedGetPodsMetric
run <<'CMD'
kubectl -n p06-04-app get hpa catalog
CMD
run <<'CMD'
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Conditions:/,/^Events:/p'
CMD

# ---------------------------------------------------------------------------
echo '## step 5f: one Prometheus replica, scraping catalog and the stand-in queue'
cat >prometheus.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: { name: prometheus, namespace: p06-04-monitoring }
automountServiceAccountToken: true     # it calls the API for service discovery, and has this ServiceAccount to itself
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: prometheus-discovery, namespace: p06-04-app }
rules: [{ apiGroups: [""], resources: [pods], verbs: [get, list, watch] }]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: prometheus-discovery, namespace: p06-04-app }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: prometheus-discovery }
subjects: [{ kind: ServiceAccount, name: prometheus, namespace: p06-04-monitoring }]
---
apiVersion: v1
kind: ConfigMap
metadata: { name: prometheus, namespace: p06-04-monitoring }
data:
  prometheus.yml: |
    global: { scrape_interval: 5s }
    scrape_configs:
      - job_name: catalog
        kubernetes_sd_configs: [{ role: pod, namespaces: { names: [p06-04-app] } }]
        relabel_configs:
          - { source_labels: [__meta_kubernetes_pod_label_app], regex: catalog, action: keep }
          - { source_labels: [__meta_kubernetes_pod_container_port_name], regex: http, action: keep }
          - { source_labels: [__meta_kubernetes_namespace], target_label: namespace }
          - { source_labels: [__meta_kubernetes_pod_name], target_label: pod }
          - { source_labels: [__meta_kubernetes_pod_label_app], target_label: app }
      - job_name: backlog
        metrics_path: /metrics.txt
        kubernetes_sd_configs: [{ role: pod, namespaces: { names: [p06-04-app] } }]
        relabel_configs:
          - { source_labels: [__meta_kubernetes_pod_label_app], regex: backlog, action: keep }
          - { source_labels: [__meta_kubernetes_pod_container_port_name], regex: http, action: keep }
          - { source_labels: [__meta_kubernetes_namespace], target_label: namespace }
          - { source_labels: [__meta_kubernetes_pod_name], target_label: pod }
          - { target_label: service, replacement: backlog }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: prometheus, namespace: p06-04-monitoring }
spec:
  replicas: 1
  selector: { matchLabels: { app: prometheus } }
  template:
    metadata: { labels: { app: prometheus } }
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: prometheus
          image: PROM_IMAGE
          args: [--config.file=/etc/prometheus/prometheus.yml, --storage.tsdb.path=/prometheus, --storage.tsdb.retention.time=2h, --web.listen-address=:9090]
          ports: [{ name: http, containerPort: 9090 }]
          readinessProbe: { httpGet: { path: /-/ready, port: http }, periodSeconds: 5 }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 50m, memory: 128Mi }
            limits: { memory: 384Mi }
          volumeMounts:
            - { name: config, mountPath: /etc/prometheus, readOnly: true }
            - { name: data, mountPath: /prometheus }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - { name: config, configMap: { name: prometheus } }
        - { name: data, emptyDir: {} }
        - { name: tmp, emptyDir: {} }
---
apiVersion: v1
kind: Service
metadata: { name: prometheus, namespace: p06-04-monitoring }
spec:
  selector: { app: prometheus }
  ports: [{ name: http, port: 9090, targetPort: http }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-ingress, namespace: p06-04-monitoring }
spec: { podSelector: {}, policyTypes: [Ingress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-prometheus-queries, namespace: p06-04-monitoring }
spec:
  podSelector: { matchLabels: { app: prometheus } }
  ingress:
    - from:
        - { podSelector: {} }
        - { namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: p06-04-keda } } }
      ports: [{ port: 9090 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-aggregated-api, namespace: p06-04-monitoring }
spec:
  podSelector: {}
  ingress: [{ ports: [{ port: 6443 }] }]     # the API server calls the adapter; its address is not a Pod's
YAML
sed -i.bak "s|PROM_IMAGE|$PROM_IMAGE|" prometheus.yaml && rm prometheus.yaml.bak
run <<'CMD'
kubectl apply -f prometheus.yaml | grep -c created
CMD
need kubectl -n p06-04-monitoring rollout status deploy/prometheus --timeout=240s
wait_until 180 sh -c "kubectl get --raw '/api/v1/namespaces/p06-04-monitoring/services/prometheus:9090/proxy/api/v1/targets' | jq -e '[.data.activeTargets[] | select(.health==\"up\")] | length >= 3'"
run <<'CMD'
kubectl get --raw /api/v1/namespaces/p06-04-monitoring/services/prometheus:9090/proxy/api/v1/targets | jq -r '.data.activeTargets[] | .labels.job + " " + .labels.pod + " " + .health'
CMD
sleep 20
run <<'CMD'
prom 'sum(rate(http_requests_total{namespace="p06-04-app",app="catalog"}[1m])) by (pod)'
CMD
run <<'CMD'
prom 'lab_backlog'
CMD

# ---------------------------------------------------------------------------
echo '## step 5g: prometheus-adapter serves the query on custom.metrics.k8s.io'
run <<'CMD'
cat > adapter-values.yaml <<'YAML'
image:
  # registry.k8s.io/prometheus-adapter/prometheus-adapter:v0.12.0
  tag: "v0.12.0@sha256:932eae60e2bcf9c4660d6442da066ef1a79b4ea7cc232c61c7303069216ca006"
prometheus: { url: http://prometheus.p06-04-monitoring.svc, port: 9090 }
metricsRelistInterval: 15s          # lab only: the default is 1m
resources:
  requests: { cpu: 20m, memory: 64Mi }
  limits: { memory: 192Mi }
rules:
  default: false
  custom:
    - seriesQuery: 'http_requests_total{namespace!="",pod!=""}'
      resources:
        overrides:
          namespace: { resource: namespace }
          pod: { resource: pod }
      name: { matches: "^(.*)_total$", as: "${1}_per_second" }
      metricsQuery: 'sum(rate(<<.Series>>{<<.LabelMatchers>>}[1m])) by (<<.GroupBy>>)'
    - seriesQuery: 'lab_backlog{namespace!="",service!=""}'
      resources:
        overrides:
          namespace: { resource: namespace }
          service: { resource: service }
      metricsQuery: 'sum(<<.Series>>{<<.LabelMatchers>>}) by (<<.GroupBy>>)'
YAML
helm install prometheus-adapter prometheus-community/prometheus-adapter --version 5.4.3 --namespace p06-04-monitoring -f adapter-values.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
CMD
wait_until 120 sh -c "kubectl get apiservice v1beta1.custom.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' | grep -q True"
run <<'CMD'
kubectl get apiservice v1beta1.custom.metrics.k8s.io
CMD
wait_until 120 sh -c "kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1 | jq -e '[.resources[].name] | index(\"pods/http_requests_per_second\")'"
run <<'CMD'
kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1 | jq -r '.resources[].name'
CMD
run <<'CMD'
kubectl get --raw "/apis/custom.metrics.k8s.io/v1beta1/namespaces/p06-04-app/pods/*/http_requests_per_second" | jq -r '.items[] | .describedObject.name + " " + .metricName + " " + .value'
CMD
wait_until 120 reason_is catalog ScalingActive ValidMetricFound
run <<'CMD'
kubectl -n p06-04-app get hpa catalog
CMD
run <<'CMD'
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Conditions:/,/^Events:/p'
CMD

echo '## step 5h: load on catalog; the HPA scales on the request rate'
run <<'CMD'
kubectl -n p06-04-app scale deploy/load --replicas=1
CMD
sample 90 30 "kubectl -n p06-04-app get hpa catalog --no-headers"
wait_until 150 hpa_at catalog 4
run <<'CMD'
kubectl -n p06-04-app get hpa catalog
CMD
run <<'CMD'
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Metrics:/,/^Min replicas/p'
CMD
run <<'CMD'
kubectl -n p06-04-app scale deploy/load --replicas=0
CMD

# ---------------------------------------------------------------------------
echo '## step 6a: KEDA, installed as in step 3 with the same pinned images'
run <<'CMD'
helm install keda kedacore/keda --version 2.21.0 --namespace p06-04-keda -f keda-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
CMD
run <<'CMD'
kubectl get apiservice v1beta1.external.metrics.k8s.io -o jsonpath='{.spec.service.namespace}/{.spec.service.name}{"\n"}'
CMD

echo '## step 6b: a query that can come back empty, and what "or vector(0)" changes'
run <<'CMD'
prom 'sum(lab_backlog{queue="gone"})'
CMD
run <<'CMD'
prom 'sum(lab_backlog{queue="gone"}) or vector(0)'
CMD
run <<'CMD'
prom 'sum(lab_backlog{queue="jobs"}) or vector(0)'
CMD

busybox_deploy consumer-keda 1 "sleep 100000"
echo '## step 6c: a ScaledObject on the query, with an activation threshold and a fallback'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: { name: consumer-keda, namespace: p06-04-app }
spec:
  scaleTargetRef: { name: consumer-keda }
  pollingInterval: 5               # lab only: the default is 30
  cooldownPeriod: 20               # lab only: the default is 300
  minReplicaCount: 0
  maxReplicaCount: 5
  fallback: { failureThreshold: 3, replicas: 4 }
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.p06-04-monitoring.svc:9090
        query: sum(lab_backlog{queue="jobs"}) or vector(0)
        threshold: "10"            # one replica per 10 jobs
        activationThreshold: "5"   # at 5 or fewer jobs the workload stays at zero
YAML
CMD
wait_until 120 spec_is consumer-keda 0
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda
CMD
run <<'CMD'
kubectl -n p06-04-app get hpa keda-hpa-consumer-keda
CMD

echo '## step 6d: three jobs stay below the activation threshold; twelve switch it on'
run <<'CMD'
backlog 3
CMD
sleep 25
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
CMD
run <<'CMD'
backlog 12
CMD
wait_until 90 spec_is consumer-keda 2
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
CMD

echo '## step 6e (deliberate): the queue exporter dies; "or vector(0)" reads that as an empty queue'
run <<'CMD'
kubectl -n p06-04-app scale deploy/backlog --replicas=0
CMD
wait_until 150 spec_is consumer-keda 0
run <<'CMD'
prom 'sum(lab_backlog{queue="jobs"})'
CMD
run <<'CMD'
prom 'sum(lab_backlog{queue="jobs"}) or vector(0)'
CMD
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
CMD

echo '## step 6f (deliberate): without "or vector(0)" and with ignoreNullValues false, the same outage is an error, and the fallback holds 4 replicas'
run <<'CMD'
kubectl -n p06-04-app patch scaledobject consumer-keda --type merge -p '{"spec":{"triggers":[{"type":"prometheus","metadata":{"serverAddress":"http://prometheus.p06-04-monitoring.svc:9090","query":"sum(lab_backlog{queue=\"jobs\"})","threshold":"10","activationThreshold":"5","ignoreNullValues":"false"}}]}}'
CMD
wait_until 120 spec_is consumer-keda 4
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
CMD
run <<'CMD'
kubectl -n p06-04-app get scaledobject consumer-keda -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
CMD
run <<'CMD'
kubectl -n p06-04-app delete scaledobject consumer-keda
kubectl -n p06-04-app scale deploy/consumer-keda --replicas=0
kubectl -n p06-04-app scale deploy/backlog --replicas=1
CMD
need kubectl -n $NS rollout status deploy/backlog --timeout=120s

# ---------------------------------------------------------------------------
echo '## step 7a: native HPA on the same series, as an Object metric, with a tolerance on scale-up'
busybox_deploy consumer 1 "sleep 100000"
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: consumer, namespace: p06-04-app }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: consumer }
  minReplicas: 0                   # needs an Object or External metric, beta in 1.37
  maxReplicas: 5
  metrics:
    - type: Object
      object:
        describedObject: { apiVersion: v1, kind: Service, name: backlog }
        metric: { name: lab_backlog }
        target: { type: AverageValue, averageValue: "10" }
  behavior:
    scaleUp: { tolerance: 0.3 }                  # default 0.1, GA in 1.37
    scaleDown: { stabilizationWindowSeconds: 30 }  # lab only: the default is 300
YAML
CMD
run <<'CMD'
backlog 20
CMD
wait_until 120 spec_is consumer 2
run <<'CMD'
kubectl -n p06-04-app get hpa consumer
CMD

echo '## step 7b: 24 jobs is 20 percent over target. The HPA waits at tolerance 0.3, and acts at the default'
run <<'CMD'
backlog 24
CMD
sample 60 20 "kubectl -n p06-04-app get hpa consumer --no-headers"
run <<'CMD'
kubectl -n p06-04-app patch hpa consumer --type merge -p '{"spec":{"behavior":{"scaleUp":{"tolerance":null}}}}'
CMD
wait_until 90 hpa_at consumer 3
run <<'CMD'
kubectl -n p06-04-app get hpa consumer
CMD

echo '## step 7c: the queue empties; the stabilization window holds the count, then it goes to zero'
run <<'CMD'
backlog 0
CMD
sample 90 15 "kubectl -n p06-04-app get hpa consumer --no-headers"
wait_until 60 hpa_at consumer 0
run <<'CMD'
kubectl -n p06-04-app get hpa consumer
CMD
run <<'CMD'
kubectl -n p06-04-app get hpa consumer -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
CMD

echo '## step 7d: jobs arrive; the HPA scales from zero'
run <<'CMD'
backlog 25
CMD
wait_until 90 hpa_at consumer 3
run <<'CMD'
kubectl -n p06-04-app get hpa consumer
CMD
run <<'CMD'
kubectl -n p06-04-app get hpa consumer -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
CMD

echo '## step 7e (deliberate): Prometheus goes away; no adapter answer means no scaling decision'
run <<'CMD'
kubectl -n p06-04-monitoring scale deploy/prometheus --replicas=0
CMD
wait_until 150 reason_is consumer ScalingActive FailedGetObjectMetric
run <<'CMD'
kubectl -n p06-04-app describe hpa consumer | sed -n '/^Conditions:/,/^Events:/p'
CMD
run <<'CMD'
kubectl -n p06-04-monitoring scale deploy/prometheus --replicas=1
CMD
need kubectl -n p06-04-monitoring rollout status deploy/prometheus --timeout=240s
wait_until 150 reason_is consumer ScalingActive ValidMetricFound
run <<'CMD'
kubectl -n p06-04-app get hpa consumer
CMD
run <<'CMD'
kubectl -n p06-04-app delete hpa consumer
CMD

# ---------------------------------------------------------------------------
BB=busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
echo '## step 8a: a Pod with a resizePolicy per resource'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: resize-demo, namespace: p06-04-app }
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec   # 1.37.0
      command: ["sleep", "100000"]
      resizePolicy:
        - { resourceName: cpu, restartPolicy: NotRequired }
        - { resourceName: memory, restartPolicy: RestartContainer }
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      resources:
        requests: { cpu: 100m, memory: 32Mi }
        limits: { cpu: 100m, memory: 32Mi }
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
CMD
need kubectl -n $NS wait --for=condition=Ready pod/resize-demo --timeout=120s
run <<'CMD'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.qosClass} restarts={.status.containerStatuses[0].restartCount}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "cpu.max: $(cat /sys/fs/cgroup/cpu.max)"; echo "memory.max: $(cat /sys/fs/cgroup/memory.max)"'
CMD

echo '## step 8b: CPU 100m to 200m through the resize subresource; the restart count stays 0'
run <<'CMD'
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"200m"},"limits":{"cpu":"200m"}}}]}}'
CMD
wait_until 60 sh -c "kubectl -n p06-04-app exec resize-demo -- cat /sys/fs/cgroup/cpu.max | grep -q '^20000 '"
run <<'CMD'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='restarts={.status.containerStatuses[0].restartCount} spec={.spec.containers[0].resources.limits.cpu} status={.status.containerStatuses[0].resources.limits.cpu}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "cpu.max: $(cat /sys/fs/cgroup/cpu.max)"'
CMD

echo '## step 8c: memory 32Mi to 48Mi; its policy is RestartContainer, so the container restarts'
run <<'CMD'
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"memory":"48Mi"},"limits":{"memory":"48Mi"}}}]}}'
CMD
wait_until 90 sh -c "[ \"\$(kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.containerStatuses[0].restartCount}')\" = 1 ]"
need kubectl -n $NS wait --for=condition=Ready pod/resize-demo --timeout=60s
run <<'CMD'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='restarts={.status.containerStatuses[0].restartCount}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "memory.max: $(cat /sys/fs/cgroup/memory.max)"'
CMD

echo '## step 8d (deliberate): a CPU request larger than the whole node'
run <<'CMD'
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"64"},"limits":{"cpu":"64"}}}]}}'
CMD
run <<'CMD'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.spec.containers[0].resources.limits.cpu}{" "}{.status.containerStatuses[0].resources.limits.cpu}{"\n"}'
CMD

echo '## step 8e (deliberate): a CPU request that fits the node but not beside the other Pods, Deferred'
run <<'CMD'
alloc=$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.cpu}')
others=$(kubectl get pods -A -o json | jq '
  def m: if endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end;
  [.items[] | select(.metadata.name != "resize-demo" and .spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending"))
   | .spec.containers[] | (.resources.requests.cpu // "0") | m] | add')
case "$alloc" in *m) alloc_m=${alloc%m} ;; *) alloc_m=$((alloc * 1000)) ;; esac
want=$((alloc_m - others + 100))
echo "allocatable ${alloc_m}m, requested by the other Pods ${others}m, asking for ${want}m"
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch "{\"spec\":{\"containers\":[{\"name\":\"app\",\"resources\":{\"requests\":{\"cpu\":\"${want}m\"},\"limits\":{\"cpu\":\"${want}m\"}}}]}}"
CMD
wait_until 60 sh -c "kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.conditions[?(@.type==\"PodResizePending\")].reason}' | grep -q ."
run <<'CMD'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{range .status.conditions[?(@.type=="PodResizePending")]}{.type}{" "}{.status}{" "}{.reason}{" "}{.message}{"\n"}{end}'
CMD
run <<'CMD'
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"200m"},"limits":{"cpu":"200m"}}}]}}'
CMD

echo '## step 8f: pod-level resources, resized in place (beta in 1.36)'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: resize-pod-level, namespace: p06-04-app }
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: { type: RuntimeDefault }
  resources:                               # the whole Pod's budget
    requests: { cpu: 200m, memory: 64Mi }
    limits: { cpu: 400m, memory: 64Mi }
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec   # 1.37.0
      command: ["sleep", "100000"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
CMD
need kubectl -n $NS wait --for=condition=Ready pod/resize-pod-level --timeout=120s
run <<'CMD'
kubectl -n p06-04-app patch pod resize-pod-level --subresource resize --patch '{"spec":{"resources":{"requests":{"cpu":"300m"},"limits":{"cpu":"600m"}}}}'
CMD
wait_until 60 sh -c "[ \"\$(kubectl -n p06-04-app get pod resize-pod-level -o jsonpath='{.status.resources.limits.cpu}')\" = 600m ]"
run <<'CMD'
kubectl -n p06-04-app get pod resize-pod-level -o jsonpath='spec={.spec.resources}{"\n"}status={.status.resources}{"\n"}restarts={.status.containerStatuses[0].restartCount}{"\n"}'
CMD

# ---------------------------------------------------------------------------
echo '## step 9a: the VPA recommender and updater, with the admission controller left off'
run <<'CMD'
helm install vpa fairwinds-stable/vpa --version 5.2.1 --namespace p06-04-vpa -f vpa-values.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|Error)'
CMD
run <<'CMD'
kubectl -n p06-04-vpa get pods
CMD

echo '## step 9b (deliberate): a VerticalPodAutoscaler in InPlaceOrRecreate mode; the updater does nothing without the admission controller'
busybox_deploy vpa-demo 2 "while :; do :; done"
need kubectl -n $NS rollout status deploy/vpa-demo --timeout=120s
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: autoscaling.k8s.io/v1
kind: VerticalPodAutoscaler
metadata: { name: vpa-demo, namespace: p06-04-app }
spec:
  targetRef: { apiVersion: apps/v1, kind: Deployment, name: vpa-demo }
  updatePolicy: { updateMode: InPlaceOrRecreate }
  resourcePolicy:
    containerPolicies:
      - containerName: app
        controlledResources: [cpu]
        controlledValues: RequestsOnly      # the limit stays at 100m
YAML
CMD
run <<'CMD'
kubectl -n p06-04-app get pods -l app=vpa-demo -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,CPU_REQUEST:.spec.containers[0].resources.requests.cpu,CPU_LIMIT:.spec.containers[0].resources.limits.cpu
CMD
sleep 100
run <<'CMD'
kubectl -n p06-04-app get vpa vpa-demo -o jsonpath='{range .status.recommendation.containerRecommendations[*]}{.containerName}{" lowerBound="}{.lowerBound}{" target="}{.target}{" uncappedTarget="}{.uncappedTarget}{"\n"}{end}'
CMD
run <<'CMD'
kubectl -n p06-04-vpa logs deploy/vpa-updater | grep -v reflector | tail -2
CMD

echo '## step 9c: the admission controller joins, and the updater resizes the Pods in place'
run <<'CMD'
cat > vpa-values2.yaml <<'YAML'
admissionController:
  enabled: true
  image:
    # registry.k8s.io/autoscaling/vpa-admission-controller:1.7.1
    tag: "1.7.1@sha256:be29624f7f12a0b6f7fe18e2e042195eb6e39ae37d4490000f2643a480873572"
  certGen:
    image:
      # registry.k8s.io/ingress-nginx/kube-webhook-certgen:v20230312-helm-chart-4.5.2-28-g66a760794
      tag: "v20230312-helm-chart-4.5.2-28-g66a760794@sha256:01d181618f270f2a96c04006f33b2699ad3ccb02da48d0f89b22abce084b292f"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
recommender:
  image:
    tag: "1.7.1@sha256:89cea705535f9d8df6e62d5084916ec447e85d64369cfff2f7c6ac9d1cc5cd1e"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
updater:
  image:
    tag: "1.7.1@sha256:feb42a5269708d065d5a43c5379d0e4700c3eca333231723d6a7c24f222ab446"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
YAML
helm upgrade vpa fairwinds-stable/vpa --version 5.2.1 --namespace p06-04-vpa -f vpa-values2.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|Error)'
CMD
run <<'CMD'
kubectl -n p06-04-vpa get pods
CMD
no_small_request() { ! kubectl -n p06-04-app get pods -l app=vpa-demo -o jsonpath='{.items[*].spec.containers[0].resources.requests.cpu}' | grep -qw 5m; }
wait_until 360 no_small_request
run <<'CMD'
kubectl -n p06-04-app get pods -l app=vpa-demo -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,CPU_REQUEST:.spec.containers[0].resources.requests.cpu,CPU_LIMIT:.spec.containers[0].resources.limits.cpu,APPLIED:.status.containerStatuses[0].resources.requests.cpu
CMD
run <<'CMD'
kubectl -n p06-04-app get pods -l app=vpa-demo
CMD
run <<'CMD'
kubectl -n p06-04-app get events --field-selector reason=InPlaceResizedByVPA -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message
CMD

echo '## step 9d: the footprint'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} cpu {{.CPUPerc}}' p06-04-metrics-control-plane
CMD
run <<'CMD'
kubectl top pods -A --sort-by=memory | head -12
CMD
run <<'CMD'
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
check 'the custom metrics API is served' kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1
check 'resize-demo restarted once, for the memory change only' sh -c "[ \"\$(kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.containerStatuses[0].restartCount}')\" = 1 ]"
vpa_ok() { no_small_request && kubectl -n p06-04-app get pods -l app=vpa-demo -o jsonpath='{.items[*].status.containerStatuses[0].restartCount}' | grep -q '^0 0$'; }
check 'the VPA resized both Pods and neither restarted' vpa_ok
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo

echo '## step 9e: cleanup'
run <<'CMD'
kind delete cluster --name p06-04-metrics
CMD
have_cluster=0
run <<'CMD'
docker rmi bookstore/catalog:p06-04-lab >/dev/null && echo 'image removed'
kind get clusters 2>/dev/null | grep -c '^p06-04' || true
CMD
[ "$FAILS" = 0 ] || exit 1
