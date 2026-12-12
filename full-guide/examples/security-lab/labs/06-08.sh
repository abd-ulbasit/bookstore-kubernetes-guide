#!/usr/bin/env bash
# Lab 06.08: platform alerting and Prometheus at scale, without an operator.
# Tier A (kind).
#
# What it shows. Part A: the kubernetes-mixin (kubernetes-sigs) and the etcd
# mixin rendered to plain rule files with jsonnet, checked and unit-tested with
# promtool, then loaded by a standalone Prometheus StatefulSet beside
# kube-state-metrics, node-exporter, Alertmanager, the blackbox exporter and a
# small webhook receiver. Alerts are made to fire and resolve on purpose: a
# stopped scheduler, a crash-looping Pod and a full volume. The Watchdog reaches
# the receiver, and stopping Alertmanager trips the receiver's dead man's switch.
# Part B, on the same cluster: a release that adds a user_id label explodes the
# series count, a relabel drop contains it, sample_limit fails the scrape with
# the signals that show it, and a blackbox probe fails for a network policy that
# breaks the route while the app's own metrics stay healthy.
#
# What it creates. Its own kind cluster, p06-08-alerts (one node), in its own
# kubeconfig file, so no cluster of yours is touched. It refuses to run if a
# cluster of that name exists and checks that the kubectl context starts with
# kind-. Three namespaces: p06-08-mon and p06-08-app, labelled restricted, and
# p06-08-nodes, labelled privileged for node-exporter alone because it needs
# hostNetwork (registered in security/namespace-exceptions.yaml). Every workload
# carries the section 1 baseline; each namespace has a default-deny
# NetworkPolicy plus explicit allows. A 16 MiB tmpfs is mounted inside the kind
# node container (docker exec) for the volume drill. The cluster is deleted at
# the end. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# the lab host's disk is slow. Never set it on a cluster whose data you need.
# Lab-only settings: the scheduler, controller-manager and etcd metrics listen
# on 0.0.0.0 (kubeadm binds them to 127.0.0.1) so a Pod can scrape them, and
# Prometheus skips verifying their self-signed certificates. The scheduler and
# controller-manager still demand a ServiceAccount token with get on /metrics.
# Every alert's "for" is cut to 30 seconds in the copy the cluster loads, so a
# drill takes minutes, not an hour; the rendered files keep the real values.
#
# Tools. kind, kubectl, promtool and jsonnet are downloaded at a pinned release
# and checked against the SHA-256 published beside it. The mixins are cloned at
# a pinned tag and the commit is checked against a pinned hash. Third-party
# images are pinned by digest. docker, jq, curl and git come from the machine.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_for SECONDS 'COMMAND': poll every 3 seconds until COMMAND succeeds.
wait_for() { local limit=$1 t0=$SECONDS; until eval "$2" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 3; done; }
need() { eval "$1" >/dev/null 2>&1 || { echo "stopping: $1 failed" >&2; exit 3; }; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 PROM_V=3.16.0 JSONNET_V=0.22.0
MIXIN_TAG=version-1.6.0 MIXIN_COMMIT=a819073e9cfae0ca5ddfec0c0dfd8058d9efefb6
ETCD_TAG=v3.7.4 ETCD_COMMIT=2e8a5c99e4982c8d4c521be15364ea4c5c68a489
CLUSTER=p06-08-alerts
NODE=$CLUSTER-control-plane
MON=p06-08-mon APP=p06-08-app NODES=p06-08-nodes
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# quay.io/prometheus/prometheus:v3.16.0
PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
# quay.io/prometheus/alertmanager:v0.35.1
AM_IMAGE=quay.io/prometheus/alertmanager@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09
# registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0
KSM_IMAGE=registry.k8s.io/kube-state-metrics/kube-state-metrics@sha256:f087de8d12aa88c73469aaec9e72371c299bab95ee662144ba7a31ce848b0b47
# quay.io/prometheus/node-exporter:v1.13.1
NE_IMAGE=quay.io/prometheus/node-exporter@sha256:011e2d12c5bff759b90804bda642664775d7b4b127bf5148539bb82d3f590bb7
# quay.io/prometheus/blackbox-exporter:v0.30.0
BB_IMAGE=quay.io/prometheus/blackbox-exporter@sha256:d3ba6493692667093eba46635d7ab4ea31bc462825572990faac0bb824bdbd95
# python:3.14-alpine
PY_IMAGE=python@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86
# busybox:1.37.0
BUSYBOX=busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in jq curl git; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin render drill policies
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
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unsupported ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes
# beside its release. The script also requires that published file to list it.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 JSONNET_SHA=e87a93ea44e34da92c15636205c7f2240bf3ac92d00ccb855dbb4e7e03ea6941 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 PROM_SHA=fd8571b8162f4020232d886f17340bcf92e1722985ae3b4c1d096157826c0fbe JSONNET_SHA=3016b049254cb92548ba99304b6f44ec3795e6173f908e3ce3c5add57243fe20 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01 JSONNET_SHA=112534191b6e27f2ae01bb80c6ab82950fb7bf5772e2e81c5472f59a069700f5 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED PUBLISHED_URL FILE: download, compare with the pin, and
# require the published checksum file to carry the same hash.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(curl -fsSL --retry 3 "$4")
  [ "$got" = "$3" ] && echo "$pub" | grep -q "$3" && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
K="https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch"
get "kind $KIND_V" "$K" "$KIND_SHA" "$K.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
PT="prometheus-$PROM_V.$os-$arch.tar.gz"
get "promtool $PROM_V" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/$PT" "$PROM_SHA" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/sha256sums.txt" "$PT" || exit 2
JT="go-jsonnet_${JSONNET_V}_${os}_${arch}.tar.gz"
get "jsonnet $JSONNET_V" "https://github.com/google/go-jsonnet/releases/download/v$JSONNET_V/$JT" "$JSONNET_SHA" "https://github.com/google/go-jsonnet/releases/download/v$JSONNET_V/checksums.txt" "$JT" || exit 2
tar -xzf "$PT" -C bin --strip-components=1 "prometheus-$PROM_V.$os-$arch/promtool" && tar -xzf "$JT" -C bin jsonnet || exit 2
chmod +x bin/kind bin/kubectl
echo
run <<'CMD'
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3; jsonnet --version
CMD

echo '## step 2: render the mixins to plain rule files (no operator, no Grafana, no jsonnet-bundler)'
git clone -q --depth 1 --branch "$MIXIN_TAG" https://github.com/kubernetes-sigs/kubernetes-mixin mixin 2>/dev/null
git clone -q --depth 1 --branch "$ETCD_TAG" --filter=blob:none --sparse https://github.com/etcd-io/etcd etcd 2>/dev/null
git -C etcd sparse-checkout set contrib/mixin 2>/dev/null
[ "$(git -C mixin rev-parse HEAD)" = "$MIXIN_COMMIT" ] && [ "$(git -C etcd rev-parse HEAD)" = "$ETCD_COMMIT" ] || { echo "a mixin checkout is not the pinned commit" >&2; exit 2; }
echo "kubernetes-mixin $MIXIN_TAG at ${MIXIN_COMMIT:0:12}, etcd mixin $ETCD_TAG at ${ETCD_COMMIT:0:12}: the commits match the pins"
echo
run <<'CMD'
(cd mixin && jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)' > ../render/kubernetes-alerts.yml
 jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusRules)' > ../render/kubernetes-rules.yml
 jsonnet -e '(import "mixin.libsonnet").prometheusAlerts' > ../render/kubernetes-alerts.json)
(cd etcd/contrib/mixin && jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)' > ../../../render/etcd-alerts.yml)
wc -l render/*.yml
CMD
echo '## step 2a: what each group covers, and which alerts page (critical), open a ticket (warning) or only inform'
run <<'CMD'
jq -r '.groups[] | [.name, (.rules|length), ([.rules[]|select(.labels.severity=="critical")]|length), ([.rules[]|select(.labels.severity=="warning")]|length), ([.rules[]|select(.labels.severity=="info")]|length)] | @tsv' render/kubernetes-alerts.json | column -t
CMD
run <<'CMD'
sed -n 1,10p render/kubernetes-alerts.yml
CMD
echo '## step 2b: the same mixin with a platform SLO of 99.9 percent instead of the default 99 percent'
run <<'CMD'
grep -m1 'burnrate1h) >' render/kubernetes-alerts.yml
(cd mixin && jsonnet -S -e 'std.manifestYamlDoc(((import "mixin.libsonnet") + { _config+:: { SLOs+: { apiserver+: { target: 0.999 } } } }).prometheusAlerts)' | grep -m1 'burnrate1h) >')
CMD

echo '## step 3: the rules the mixins do not have, written by hand, and promtool on both'
cat >platform.rules.yml <<'YAML'
groups:
  - name: platform
    rules:
      - alert: Watchdog
        expr: vector(1)
        labels: {severity: none}
        annotations: {summary: "Always firing; if it stops reaching the receiver, the alert path is broken."}
      - alert: TargetDown
        expr: up == 0
        for: 5m
        labels: {severity: warning}
        annotations: {summary: A scrape target has been down for 5 minutes.}
      - alert: BlackboxProbeFailed
        expr: probe_success == 0
        for: 2m
        labels: {severity: critical}
        annotations: {summary: A probe from outside the workload fails.}
      - alert: NodeConntrackTableFilling
        expr: node_nf_conntrack_entries / node_nf_conntrack_entries_limit > 0.75
        for: 5m
        labels: {severity: warning}
        annotations: {summary: The conntrack table is over 75 percent full.}
      - alert: CoreDNSServfailRatioHigh
        expr: sum(rate(coredns_dns_responses_total{rcode="SERVFAIL"}[5m])) / sum(rate(coredns_dns_responses_total[5m])) > 0.05
        for: 10m
        labels: {severity: warning}
        annotations: {summary: More than 5 percent of DNS answers are SERVFAIL.}
      - alert: ScrapeSampleLimitHit
        expr: increase(prometheus_target_scrapes_exceeded_sample_limit_total[5m]) > 0
        for: 5m
        labels: {severity: warning}
        annotations: {summary: A scrape failed because it exceeded its sample_limit.}
YAML
run <<'CMD'
promtool check rules render/kubernetes-alerts.yml render/etcd-alerts.yml platform.rules.yml
CMD
echo '## step 3a: the mixin recording rules trip the duplicate-rules lint, and the exit code stays 0'
run <<'CMD'
lint=$(promtool check rules render/kubernetes-rules.yml 2>&1); rc=$?; echo "$lint" | head -6; echo "exit=$rc"
promtool check rules --lint=none render/kubernetes-rules.yml | tail -2
CMD
cat >platform.test.yaml <<'YAML'
rule_files:
  - render/kubernetes-alerts.yml
  - render/etcd-alerts.yml
  - platform.rules.yml
evaluation_interval: 1m
tests:
  - name: Watchdog fires from the first evaluation
    alert_rule_test:
      - {eval_time: 1m, alertname: Watchdog, exp_alerts: [{exp_labels: {severity: none}, exp_annotations: {summary: "Always firing; if it stops reaching the receiver, the alert path is broken."}}]}
  - name: a crash loop opens a ticket after 15 minutes, not before
    interval: 1m
    input_series:
      - series: 'kube_pod_container_status_waiting_reason{job="kube-state-metrics",namespace="shop",pod="api-0",container="app",reason="CrashLoopBackOff"}'
        values: '1x40'
    alert_rule_test:
      - {eval_time: 10m, alertname: KubePodCrashLooping, exp_alerts: []}
      - eval_time: 20m
        alertname: KubePodCrashLooping
        exp_alerts:
          - exp_labels: {severity: warning, job: kube-state-metrics, namespace: shop, pod: api-0, container: app, reason: CrashLoopBackOff}
            exp_annotations:
              description: 'Pod shop/api-0 (app) is in waiting state (reason: "CrashLoopBackOff").'
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubepodcrashlooping
              summary: Pod is crash looping.
  - name: the scheduler target vanishing pages, a target that is only down does not
    interval: 1m
    input_series:
      - series: 'up{job="kube-scheduler",instance="10.0.0.5:10259"}'
        values: '1x10 stale'
      - series: 'up{job="kube-controller-manager",instance="10.0.0.5:10257"}'
        values: '1x10 0x30'
    alert_rule_test:
      - eval_time: 30m
        alertname: KubeSchedulerDown
        exp_alerts:
          - exp_labels: {severity: critical, job: kube-scheduler}
            exp_annotations:
              description: KubeScheduler has disappeared from Prometheus target discovery.
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubeschedulerdown
              summary: Target disappeared from Prometheus target discovery.
      - {eval_time: 30m, alertname: KubeControllerManagerDown, exp_alerts: []}
  - name: the API server burns its error budget fast
    interval: 1m
    input_series:
      - {series: 'apiserver_request:burnrate1h{cluster="c"}', values: '0.2x30'}
      - {series: 'apiserver_request:burnrate5m{cluster="c"}', values: '0.2x30'}
    alert_rule_test:
      - eval_time: 10m
        alertname: KubeAPIErrorBudgetBurn
        exp_alerts:
          - exp_labels: {severity: critical, long: 1h, short: 5m, cluster: c}
            exp_annotations:
              description: The Kube API server is burning too much error budget.
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubeapierrorbudgetburn
              summary: The Kube API server is burning too much error budget.
YAML
echo '## step 3b: promtool unit tests, on the workstation, before any cluster exists'
run <<'CMD'
promtool test rules platform.test.yaml
CMD
check "the four unit tests pass" promtool test rules platform.test.yaml
echo '## step 3c: the copy the cluster loads has every "for" cut to 30 seconds (lab only)'
run <<'CMD'
grep -h '"for"' render/kubernetes-alerts.yml render/etcd-alerts.yml | sort | uniq -c | sort -rn | head -4
for f in render/kubernetes-alerts.yml render/kubernetes-rules.yml render/etcd-alerts.yml platform.rules.yml; do
  sed -E 's/^( *)"for": ".*"$/\1"for": "30s"/; s/^( *)for: .*$/\1for: 30s/' "$f" > "drill/$(basename "$f")"
done
grep -h '"for"' drill/kubernetes-alerts.yml drill/etcd-alerts.yml | sort | uniq -c
promtool check rules --lint=none drill/*.yml | grep -c SUCCESS
CMD

echo '## step 4: a kind cluster of its own, with the control-plane metrics reachable'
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
        scheduler:
          extraArgs:
            - name: bind-address
              value: "0.0.0.0"
        controllerManager:
          extraArgs:
            - name: bind-address
              value: "0.0.0.0"
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
              - name: listen-metrics-urls
                value: http://0.0.0.0:2381
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind.log || tail -15 kind.log
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
NODE_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$NODE")
API_IP=$(kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}')
run <<'CMD'
kubectl get nodes
kubectl -n kube-system get pods -l 'component in (kube-scheduler,kube-controller-manager,etcd)' -o json | jq -r '.items[] | .metadata.labels.component + ": " + (.spec.containers[0].command | map(select(test("bind-address|listen-metrics|no-fsync"))) | join(" "))'
CMD

echo '## step 4a: namespaces, labelled before anything runs in them'
for n in $MON $APP; do kubectl create namespace $n >/dev/null && kubectl label namespace $n pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null; done
# node-exporter needs hostNetwork, which baseline forbids: this one namespace is
# privileged for it alone, with audit and warn at restricted (registry entry:
# chapter 06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md).
kubectl create namespace $NODES >/dev/null && kubectl label namespace p06-08-nodes pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
for sa in prometheus alertmanager kube-state-metrics blackbox receiver; do kubectl -n $MON create serviceaccount $sa >/dev/null; done
kubectl -n $APP create serviceaccount catalog >/dev/null; kubectl -n $APP create serviceaccount crasher >/dev/null; kubectl -n $APP create serviceaccount volume >/dev/null
kubectl -n $NODES create serviceaccount node-exporter >/dev/null
run <<'CMD'
kubectl get namespaces -l 'pod-security.kubernetes.io/enforce in (restricted,privileged)' -L pod-security.kubernetes.io/enforce | grep p06-08
CMD

echo '## step 4b: default-deny in both namespaces, then explicit allows'
cat >netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: $MON }
spec: { podSelector: {}, policyTypes: [Ingress, Egress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-in-namespace-and-node, namespace: $MON }
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{ podSelector: {} }]
  egress:
    - to: [{ podSelector: {} }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }, podSelector: { matchLabels: { k8s-app: kube-dns } } }]
      ports: [{ port: 53, protocol: UDP }, { port: 53, protocol: TCP }, { port: 9153, protocol: TCP }]
    - to: [{ ipBlock: { cidr: $NODE_IP/32 } }, { ipBlock: { cidr: $API_IP/32 } }]
      ports: [{ port: 443 }, { port: 6443 }, { port: 10250 }, { port: 10257 }, { port: 10259 }, { port: 2381 }, { port: 9100 }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: $APP } } }]
      ports: [{ port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: $APP }
spec: { podSelector: {}, policyTypes: [Ingress, Egress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-prometheus, namespace: $APP }
spec:
  podSelector: { matchLabels: { app: catalog } }
  policyTypes: [Ingress]
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: $MON } }, podSelector: { matchLabels: { app: prometheus } } }]
      ports: [{ port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-blackbox, namespace: $APP }
spec:
  podSelector: { matchLabels: { app: catalog } }
  policyTypes: [Ingress]
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: $MON } }, podSelector: { matchLabels: { app: blackbox } } }]
      ports: [{ port: 8080 }]
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
CMD

echo '## step 5: the stack, without an operator: RBAC first, then the workloads'
cat >rbac.yaml <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: p06-08-prometheus }
rules:
  - { apiGroups: [""], resources: [nodes, nodes/metrics, services, endpoints, pods], verbs: [get, list, watch] }
  - { nonResourceURLs: [/metrics], verbs: [get] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: p06-08-prometheus }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p06-08-prometheus }
subjects: [{ kind: ServiceAccount, name: prometheus, namespace: $MON }]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: p06-08-kube-state-metrics }
rules:
  - { apiGroups: [""], resources: [namespaces, nodes, persistentvolumeclaims, persistentvolumes, pods, resourcequotas], verbs: [list, watch] }
  - { apiGroups: [apps], resources: [daemonsets, deployments, replicasets, statefulsets], verbs: [list, watch] }
  - { apiGroups: [batch], resources: [cronjobs, jobs], verbs: [list, watch] }
  - { apiGroups: [autoscaling], resources: [horizontalpodautoscalers], verbs: [list, watch] }
  - { apiGroups: [policy], resources: [poddisruptionbudgets], verbs: [list, watch] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: p06-08-kube-state-metrics }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p06-08-kube-state-metrics }
subjects: [{ kind: ServiceAccount, name: kube-state-metrics, namespace: $MON }]
YAML
run <<'CMD'
kubectl apply -f rbac.yaml
CMD

echo '## step 5a: the kube-state-metrics account reads Pods and is refused Secrets'
run <<'CMD'
kubectl auth can-i list pods --all-namespaces --as=system:serviceaccount:$MON:kube-state-metrics
kubectl auth can-i list secrets --all-namespaces --as=system:serviceaccount:$MON:kube-state-metrics
CMD

# The receiver prints one line per alert it is sent, and answers GET /deadman
# with ok or ALARM depending on how long ago the last Watchdog arrived.
cat >receiver.py <<'PY'
import json, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
T0 = time.time(); last = {"watchdog": None}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        for a in body["alerts"]:
            l = a["labels"]
            print(f"t={time.time()-T0:5.0f}s route={self.path} {a['status']} severity={l.get('severity','-')} alert={l['alertname']}", flush=True)
            if l["alertname"] == "Watchdog": last["watchdog"] = time.time()
        self.send_response(200); self.end_headers()
    def do_GET(self):
        limit = float(self.path.split("max=")[-1]) if "max=" in self.path else 60.0
        age = None if last["watchdog"] is None else time.time() - last["watchdog"]
        word = "ok" if age is not None and age <= limit else "ALARM"
        self.send_response(200); self.end_headers()
        self.wfile.write(f"{word}: last Watchdog {'never' if age is None else '%.0fs ago' % age}, limit {limit:.0f}s\n".encode())
ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
# The stand-in catalog serves /healthz and /books, and /metrics with one counter.
# USERS=0 is the old release; USERS=500 is a release that adds a user_id label.
cat >catalog.py <<'PY'
import json, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
USERS = int(os.environ.get("USERS", "0")); T0 = time.time()
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/metrics":
            n = int(time.time() - T0)
            rows = ["# TYPE bookstore_http_requests_total counter", "# TYPE bookstore_orders_total counter"]
            for s in ("paid", "failed", "pending"): rows.append(f'bookstore_orders_total{{status="{s}"}} {n}')
            for r in ("/books", "/books/{id}", "/cart", "/orders"):
                for c in ("200", "500"):
                    if USERS: rows += [f'bookstore_http_requests_total{{route="{r}",code="{c}",user_id="u{u}"}} {n+u}' for u in range(USERS)]
                    else: rows.append(f'bookstore_http_requests_total{{route="{r}",code="{c}"}} {n}')
            body, ctype = "\n".join(rows) + "\n", "text/plain; version=0.0.4"
        elif self.path == "/healthz": body, ctype = "ok\n", "text/plain"
        else: body, ctype = json.dumps([{"id": 1, "title": "Dune"}]), "application/json"
        self.send_response(200); self.send_header("Content-Type", ctype); self.end_headers(); self.wfile.write(body.encode())
ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
kubectl -n $MON create configmap receiver-script --from-file=receiver.py >/dev/null
kubectl -n $APP create configmap catalog-script --from-file=catalog.py >/dev/null

cat >alertmanager.yml <<'YAML'
route:
  receiver: ticket
  group_by: [alertname, severity]
  group_wait: 5s
  group_interval: 10s
  repeat_interval: 1h
  routes:
    - matchers: ['alertname="Watchdog"']
      receiver: watchdog
      group_wait: 0s
      repeat_interval: 20s
    - matchers: ['severity="critical"']
      receiver: page
inhibit_rules:
  - source_matchers: ['severity="critical"']
    target_matchers: ['severity="warning"']
    equal: [alertname, namespace, persistentvolumeclaim]
receivers:
  - { name: page, webhook_configs: [{ url: "http://receiver:8080/page" }] }
  - { name: ticket, webhook_configs: [{ url: "http://receiver:8080/ticket" }] }
  - { name: watchdog, webhook_configs: [{ url: "http://receiver:8080/watchdog" }] }
YAML
kubectl -n $MON create configmap alertmanager-config --from-file=alertmanager.yml >/dev/null
cat >blackbox.yml <<'YAML'
modules:
  http_2xx: { prober: http, timeout: 5s, http: { preferred_ip_protocol: ip4 } }
  dns_kube:
    prober: dns
    timeout: 5s
    dns: { query_name: kubernetes.default.svc.cluster.local, query_type: A, preferred_ip_protocol: ip4, transport_protocol: udp }
YAML
kubectl -n $MON create configmap blackbox-config --from-file=blackbox.yml >/dev/null

# prometheus.yml is regenerated by this function; $1 is extra, already indented
# settings for the bookstore job (a relabel rule, a sample_limit).
# Four jobs scrape static or system Pods in kube-system at the Pod IP: name, label value, port, scheme.
podjob() {
  local auth=''
  [ "$4" = https ] && auth='    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }   # lab only: the control-plane certificates are self-signed'
  cat <<YAML
  - job_name: $1
    scheme: $4
$auth
    kubernetes_sd_configs: [{ role: pod, namespaces: { names: [kube-system] } }]
    relabel_configs:
      - { source_labels: [$5], regex: $2, action: keep }
      - { source_labels: [__meta_kubernetes_pod_ip], replacement: '\${1}:$3', target_label: __address__ }
YAML
}
prom_config() {
PODJOBS="$(podjob kube-scheduler kube-scheduler 10259 https __meta_kubernetes_pod_label_component; podjob kube-controller-manager kube-controller-manager 10257 https __meta_kubernetes_pod_label_component; podjob etcd etcd 2381 http __meta_kubernetes_pod_label_component; podjob coredns kube-dns 9153 http __meta_kubernetes_pod_label_k8s_app)"
cat >prometheus.yml <<YAML
global: { scrape_interval: 15s, evaluation_interval: 15s }
alerting: { alertmanagers: [{ static_configs: [{ targets: ['alertmanager:9093'] }] }] }
rule_files: [/etc/prom-rules/kubernetes-alerts.yml, /etc/prom-rules/kubernetes-rules.yml, /etc/prom-rules/etcd-alerts.yml, /etc/prom-rules/platform.rules.yml]
scrape_configs:
  - job_name: prometheus
    static_configs: [{ targets: ['localhost:9090'] }]
  - job_name: alertmanager
    static_configs: [{ targets: ['alertmanager:9093'] }]
  - job_name: kube-state-metrics
    static_configs: [{ targets: ['kube-state-metrics:8080'] }]
  - job_name: kube-apiserver
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt, server_name: kubernetes }
    kubernetes_sd_configs: [{ role: endpoints, namespaces: { names: [default] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_service_name, __meta_kubernetes_endpoint_port_name], regex: kubernetes;https, action: keep }
  - job_name: kubelet
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }   # lab only: the kubelet certificate is self-signed
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
  - job_name: cadvisor
    metrics_path: /metrics/cadvisor
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
  - job_name: node-exporter
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_address_InternalIP], regex: (.+), replacement: '\${1}:9100', target_label: __address__ }
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
$PODJOBS
  - job_name: bookstore
$1
    static_configs: [{ targets: ['catalog.$APP.svc.cluster.local:8080'] }]
  - job_name: blackbox-http
    metrics_path: /probe
    params: { module: [http_2xx] }
    static_configs: [{ targets: ['http://catalog.$APP.svc.cluster.local:8080/healthz'] }]
    relabel_configs: &probe
      - { source_labels: [__address__], target_label: __param_target }
      - { source_labels: [__param_target], target_label: instance }
      - { target_label: __address__, replacement: 'blackbox:9115' }
  - job_name: blackbox-dns
    metrics_path: /probe
    params: { module: [dns_kube] }
    static_configs: [{ targets: ['kube-dns.kube-system.svc.cluster.local:53'] }]
    relabel_configs: *probe
YAML
kubectl -n $MON create configmap prom-config --from-file=prometheus.yml --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}
prom_config '    scrape_interval: 15s'
kubectl -n $MON create configmap prom-rules --from-file=drill/kubernetes-alerts.yml --from-file=drill/kubernetes-rules.yml --from-file=drill/etcd-alerts.yml --from-file=drill/platform.rules.yml >/dev/null

cat >stack.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: { name: receiver, namespace: $MON }
spec:
  replicas: 1
  selector: { matchLabels: { app: receiver } }
  template:
    metadata: { labels: { app: receiver } }
    spec:
      serviceAccountName: receiver
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: receiver
          image: $PY_IMAGE
          args: ["python", "-u", "-B", "/app/receiver.py"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 64Mi } }
          volumeMounts: [{ name: app, mountPath: /app }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: app, configMap: { name: receiver-script } }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: receiver, namespace: $MON }
spec: { selector: { app: receiver }, ports: [{ port: 8080 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: alertmanager, namespace: $MON }
spec:
  replicas: 1
  selector: { matchLabels: { app: alertmanager } }
  template:
    metadata: { labels: { app: alertmanager } }
    spec:
      serviceAccountName: alertmanager
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: alertmanager
          image: $AM_IMAGE
          # One replica: clustering is switched off. Two or more replicas peer with --cluster.peer.
          args: ["--config.file=/etc/alertmanager/alertmanager.yml", "--storage.path=/alertmanager", "--cluster.listen-address="]
          ports: [{ containerPort: 9093 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { memory: 96Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/alertmanager }, { name: data, mountPath: /alertmanager }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: config, configMap: { name: alertmanager-config } }, { name: data, emptyDir: {} }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: alertmanager, namespace: $MON }
spec: { selector: { app: alertmanager }, ports: [{ port: 9093 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: kube-state-metrics, namespace: $MON }
spec:
  replicas: 1
  selector: { matchLabels: { app: kube-state-metrics } }
  template:
    metadata: { labels: { app: kube-state-metrics } }
    spec:
      serviceAccountName: kube-state-metrics
      automountServiceAccountToken: true   # dedicated ServiceAccount; it lists objects through the API
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: kube-state-metrics
          image: $KSM_IMAGE
          args: ["--resources=cronjobs,daemonsets,deployments,horizontalpodautoscalers,jobs,namespaces,nodes,persistentvolumeclaims,persistentvolumes,poddisruptionbudgets,pods,replicasets,resourcequotas,statefulsets"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 48Mi }, limits: { memory: 192Mi } }
---
apiVersion: v1
kind: Service
metadata: { name: kube-state-metrics, namespace: $MON }
spec: { selector: { app: kube-state-metrics }, ports: [{ port: 8080 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: blackbox, namespace: $MON }
spec:
  replicas: 1
  selector: { matchLabels: { app: blackbox } }
  template:
    metadata: { labels: { app: blackbox } }
    spec:
      serviceAccountName: blackbox
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: blackbox
          image: $BB_IMAGE
          args: ["--config.file=/etc/blackbox/blackbox.yml"]
          ports: [{ containerPort: 9115 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 64Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/blackbox }]
      volumes: [{ name: config, configMap: { name: blackbox-config } }]
---
apiVersion: v1
kind: Service
metadata: { name: blackbox, namespace: $MON }
spec: { selector: { app: blackbox }, ports: [{ port: 9115 }] }
---
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: prometheus, namespace: $MON }
spec:
  serviceName: prometheus
  replicas: 1
  selector: { matchLabels: { app: prometheus } }
  template:
    metadata: { labels: { app: prometheus } }
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: true   # dedicated ServiceAccount; its token authenticates the scrapes
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: prometheus
          image: $PROM_IMAGE
          # No --web.enable-lifecycle: the config is reloaded with SIGHUP, so no HTTP endpoint can rewrite it.
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=6h"]
          ports: [{ containerPort: 9090 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 100m, memory: 256Mi }, limits: { memory: 768Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/prometheus }, { name: rules, mountPath: /etc/prom-rules }, { name: data, mountPath: /prometheus }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: config, configMap: { name: prom-config } }, { name: rules, configMap: { name: prom-rules } }, { name: data, emptyDir: {} }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: prometheus, namespace: $MON }
spec: { selector: { app: prometheus }, ports: [{ port: 9090 }] }
---
apiVersion: apps/v1
kind: DaemonSet
metadata: { name: node-exporter, namespace: $NODES }
spec:
  selector: { matchLabels: { app: node-exporter } }
  template:
    metadata: { labels: { app: node-exporter } }
    spec:
      serviceAccountName: node-exporter
      automountServiceAccountToken: false
      hostNetwork: true   # the reason this namespace is privileged
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: node-exporter
          image: $NE_IMAGE
          args: ["--web.listen-address=:9100"]
          ports: [{ containerPort: 9100 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 96Mi } }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: catalog, namespace: $APP }
spec:
  replicas: 1
  selector: { matchLabels: { app: catalog } }
  template:
    metadata: { labels: { app: catalog } }
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: catalog
          image: $PY_IMAGE
          args: ["python", "-u", "-B", "/app/catalog.py"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 96Mi } }
          volumeMounts: [{ name: app, mountPath: /app }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: app, configMap: { name: catalog-script } }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: catalog, namespace: $APP }
spec: { selector: { app: catalog }, ports: [{ port: 8080 }] }
YAML
# kubectl apply of the namespace-labelled objects: the node-exporter pod is the only privileged one.
run <<'CMD'
kubectl apply -f stack.yaml
CMD
need "kubectl -n $MON rollout status deploy/receiver deploy/alertmanager deploy/kube-state-metrics deploy/blackbox --timeout=240s"
need "kubectl -n $MON rollout status statefulset/prometheus --timeout=240s"
need "kubectl -n $NODES rollout status daemonset/node-exporter --timeout=240s"
need "kubectl -n $APP rollout status deploy/catalog --timeout=240s"

# Queries go through the Prometheus Pod, so no port is published.
prom() { kubectl -n $MON exec prometheus-0 -c prometheus -- wget -qO- "http://localhost:9090/api/v1/$1"; }
q() { prom "query?query=$(jq -rn --arg q "$1" '$q|@uri')" | jq -r "${2:-.data.result[]|[(.metric|del(.__name__)|tostring),.value[1]]|@tsv}"; }
alert_is() { prom alerts | jq -e --arg n "$1" --arg s "$2" '[.data.alerts[]|select(.labels.alertname==$n and .state==$s)]|length>0' >/dev/null; }
show_alerts() { prom alerts | jq -r '.data.alerts[]|[.labels.alertname,.labels.severity,.state]|@tsv' | sort -u | column -t; }
rlog() { kubectl -n $MON logs deploy/receiver | grep -- "$1"; }
mark=$SECONDS

echo '## step 6: every target is up, and the rules are loaded'
wait_for 300 "prom targets | jq -e '(.data.activeTargets|length) >= 15 and all(.data.activeTargets[]; .health==\"up\")'"
echo 'columns: job, targets, up'
run <<'CMD'
prom targets | jq -r '.data.activeTargets | group_by(.labels.job)[] | [.[0].labels.job, length, ([.[]|select(.health=="up")]|length)] | @tsv' | column -t
CMD
run <<'CMD'
prom rules | jq -r '.data.groups | [length, ([.[].rules[]|select(.type=="alerting")]|length), ([.[].rules[]|select(.type=="recording")]|length)] | "groups=\(.[0]) alerting=\(.[1]) recording=\(.[2])"'
prom status/config 2>/dev/null | jq -r '.status'
q 'prometheus_config_last_reload_successful' '.data.result[0].value[1]'
CMD

echo '## step 6a: the scheduler and controller-manager metrics need a token (deliberate: one request without it)'
TOKEN=$(kubectl -n $MON create token prometheus --duration=10m)
run <<'CMD'
docker exec "$NODE" curl -sk -o /dev/null -w 'without a token: HTTP %{http_code}\n' "https://$NODE_IP:10259/metrics"
docker exec "$NODE" curl -sk -o /dev/null -w "with the prometheus token: HTTP %{http_code}\n" -H "Authorization: Bearer $TOKEN" "https://$NODE_IP:10259/metrics"
CMD

echo '## step 6b: the network policy holds (deliberate: a Pod outside the allow list calls Prometheus)'
run <<'CMD'
kubectl -n $APP run probe --rm -i --restart=Never --image=$BUSYBOX --overrides='{"spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"probe","image":"'"$BUSYBOX"'","command":["wget","-T","4","-qO-","http://prometheus.p06-08-mon.svc:9090/-/ready"],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}' 2>&1 | grep -E 'wget|^OK|Ready|ready|terminated' 
CMD

echo '## step 6c: the lifecycle API is off (deliberate: ask Prometheus to reload over HTTP)'
run <<'CMD'
kubectl -n $MON exec prometheus-0 -c prometheus -- wget -qO- --post-data='' http://127.0.0.1:9090/-/reload
CMD

echo '## step 7: the Watchdog reaches the receiver, and the alert path is Prometheus, Alertmanager, webhook'
wait_for 120 'rlog "alert=Watchdog"'
run <<'CMD'
rlog 'alert=Watchdog' | tail -3
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=60'
CMD
echo '## step 7a: what fires on a quiet one-node cluster, with every "for" at 30 seconds'
sleep 60
run <<'CMD'
show_alerts
CMD

echo '## step 8: the platform SLO series the mixin records for the API server'
wait_for 180 "q 'sum(apiserver_request:burnrate5m)' '.data.result[0].value[1]' | grep -Eq '^[0-9]'"
run <<'CMD'
q 'count by (__name__) ({__name__=~"(apiserver_request|code_resource|cluster_verb|cluster_quantile).*:.*"})' '.data.result[]|[.metric.__name__,.value[1]]|@tsv' | column -t
q 'sum(apiserver_request:burnrate5m)' '.data.result[0].value[1]|tonumber|.*1000000|round/1000000'
CMD

echo '## drill 1: stop the scheduler (deliberate): remove its static Pod manifest from the node'
run <<'CMD'
docker exec "$NODE" mv /etc/kubernetes/manifests/kube-scheduler.yaml /etc/kubernetes/kube-scheduler.yaml.off
CMD
wait_for 240 "alert_is KubeSchedulerDown firing"
run <<'CMD'
kubectl -n kube-system get pods -l component=kube-scheduler
q 'up{job="kube-scheduler"}'
show_alerts | grep -E 'KubeSchedulerDown'
CMD
wait_for 60 'rlog "route=/page.*firing.*alert=KubeSchedulerDown"'
run <<'CMD'
docker exec "$NODE" mv /etc/kubernetes/kube-scheduler.yaml.off /etc/kubernetes/manifests/kube-scheduler.yaml
CMD
wait_for 240 "! alert_is KubeSchedulerDown firing && ! alert_is KubeSchedulerDown pending"
wait_for 60 'rlog "route=/page.*resolved.*alert=KubeSchedulerDown"'
run <<'CMD'
rlog 'alert=KubeSchedulerDown'
CMD

echo '## drill 2: a crash-looping Pod (deliberate: the container exits 1)'
cat >crasher.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: { name: crasher, namespace: $APP }
spec:
  replicas: 1
  selector: { matchLabels: { app: crasher } }
  template:
    metadata: { labels: { app: crasher } }
    spec:
      serviceAccountName: crasher
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sh", "-c", "echo starting; sleep 2; exit 1"]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 5m, memory: 8Mi }, limits: { memory: 16Mi } }
YAML
run <<'CMD'
kubectl apply -f crasher.yaml
CMD
wait_for 300 "alert_is KubePodCrashLooping firing"
wait_for 60 'rlog "alert=KubePodCrashLooping"'
run <<'CMD'
kubectl -n $APP get pods -l app=crasher
rlog 'alert=KubePodCrashLooping'
CMD
run <<'CMD'
kubectl delete -f crasher.yaml
CMD
echo 'the crash-loop alert looks 5 minutes back (max_over_time), so it resolves later: drill 3 runs meanwhile'

echo '## drill 3: a volume that fills up (a 16 MiB tmpfs inside the node, bound as a local PersistentVolume)'
run <<'CMD'
docker exec "$NODE" sh -c 'mkdir -p /mnt/p06-08-vol && mount -t tmpfs -o size=16m tmpfs /mnt/p06-08-vol && chmod 777 /mnt/p06-08-vol && df -h /mnt/p06-08-vol | tail -1'
CMD
cat >volume.yaml <<YAML
apiVersion: v1
kind: PersistentVolume
metadata: { name: p06-08-vol }
spec:
  capacity: { storage: 16Mi }
  accessModes: [ReadWriteOnce]
  storageClassName: p06-08-local
  persistentVolumeReclaimPolicy: Retain
  local: { path: /mnt/p06-08-vol }
  nodeAffinity:
    required:
      nodeSelectorTerms: [{ matchExpressions: [{ key: kubernetes.io/hostname, operator: In, values: [$NODE] }] }]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: data, namespace: $APP }
spec: { accessModes: [ReadWriteOnce], storageClassName: p06-08-local, volumeName: p06-08-vol, resources: { requests: { storage: 16Mi } } }
---
apiVersion: v1
kind: Pod
metadata: { name: volume, namespace: $APP, labels: { app: volume } }
spec:
  serviceAccountName: volume
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sleep", "3600"]
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
      resources: { requests: { cpu: 5m, memory: 8Mi }, limits: { memory: 64Mi } }   # written tmpfs pages are charged to the writer's memory cgroup
      volumeMounts: [{ name: data, mountPath: /data }]
  volumes: [{ name: data, persistentVolumeClaim: { claimName: data } }]
YAML
run <<'CMD'
kubectl apply -f volume.yaml
CMD
need "kubectl -n $APP wait --for=condition=Ready pod/volume --timeout=120s"
wait_for 240 "q 'kubelet_volume_stats_capacity_bytes{persistentvolumeclaim=\"data\"}' '.data.result[0].value[1]' | grep -Eq '^[0-9]'"
run <<'CMD'
q 'kubelet_volume_stats_available_bytes{persistentvolumeclaim="data"} / kubelet_volume_stats_capacity_bytes{persistentvolumeclaim="data"}' '.data.result[0].value[1]|tonumber|.*100|round/100'
CMD
echo 'fill it (deliberate): write until the volume is full'
run <<'CMD'
kubectl -n $APP exec volume -- sh -c 'dd if=/dev/zero of=/data/fill bs=4k 2>&1 | tail -1; df -k /data | tail -1'
CMD
wait_for 300 "alert_is KubePersistentVolumeFillingUp firing"
wait_for 60 'rlog "route=/page.*firing.*alert=KubePersistentVolumeFillingUp"'
run <<'CMD'
show_alerts | grep KubePersistentVolumeFillingUp
rlog 'alert=KubePersistentVolumeFillingUp'
CMD
run <<'CMD'
kubectl -n $APP exec volume -- rm /data/fill
CMD
wait_for 300 "! alert_is KubePersistentVolumeFillingUp firing"
wait_for 90 'rlog "resolved.*alert=KubePersistentVolumeFillingUp"'
run <<'CMD'
rlog 'alert=KubePersistentVolumeFillingUp'
CMD

echo '## drill 2, resolved: the alert cleared after its 5 minute window'
wait_for 420 "! alert_is KubePodCrashLooping firing"
wait_for 90 'rlog "resolved.*alert=KubePodCrashLooping"'
run <<'CMD'
rlog 'alert=KubePodCrashLooping'
CMD

echo '## drill 4: the dead man switch. Stop Alertmanager (deliberate): the receiver notices the silence'
run <<'CMD'
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
kubectl -n $MON scale deploy/alertmanager --replicas=0
CMD
wait_for 120 "! kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45' | grep -q '^ok'"
run <<'CMD'
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
kubectl -n $MON scale deploy/alertmanager --replicas=1
CMD
need "kubectl -n $MON rollout status deploy/alertmanager --timeout=120s"
wait_for 120 "kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45' | grep -q '^ok'"
run <<'CMD'
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
CMD

echo '## part B, step 9: the series budget before a bad release'
HEAD0=$(q 'prometheus_tsdb_head_series' '.data.result[0].value[1]')
run <<'CMD'
q 'count({job="bookstore"})' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
echo "head series: $HEAD0"
CMD
echo '## step 9a: a release adds a user_id label to the request counter (500 users)'
run <<'CMD'
kubectl -n $APP set env deploy/catalog USERS=500
kubectl -n $APP rollout status deploy/catalog --timeout=120s
CMD
wait_for 180 "q 'prometheus_tsdb_head_series' '.data.result[0].value[1]|tonumber > $HEAD0 + 3000' | grep -q true"
run <<'CMD'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
echo "head series: $(q 'prometheus_tsdb_head_series' '.data.result[0].value[1]'), was $HEAD0"
q 'process_resident_memory_bytes{job="prometheus"} / 1024 / 1024' '.data.result[0].value[1]|tonumber|round'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
CMD
echo '## step 9b: find it: the top series by metric name, and the labels with the most values'
run <<'CMD'
prom 'status/tsdb?limit=3' | jq -c '.data.seriesCountByMetricName'
prom 'status/tsdb?limit=3' | jq -c '.data.labelValueCountByLabelName'
q 'topk(2, count by (__name__) ({job="bookstore"}))' '.data.result[]|[.metric.__name__,.value[1]]|@tsv'
CMD

echo '## step 10: contain it with a relabel drop on the one metric, while the app is fixed'
prom_config "    metric_relabel_configs:
      - { source_labels: [__name__, user_id], regex: 'bookstore_http_requests_total;.+', action: drop }"
# A new Pod reads the changed ConfigMap at once; a running one would wait for the kubelet's next sync.
run <<'CMD'
kubectl -n $MON rollout restart statefulset/prometheus && kubectl -n $MON rollout status statefulset/prometheus --timeout=180s
CMD
wait_for 120 "q 'scrape_samples_post_metric_relabeling{job=\"bookstore\"}' '.data.result[0].value[1]|tonumber<100' | grep -q true"
wait_for 60 "q 'prometheus_config_last_reload_successful' '.data.result[0].value[1]' | grep -qx 1"
run <<'CMD'
q 'prometheus_config_last_reload_successful' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_post_metric_relabeling{job="bookstore"}' '.data.result[0].value[1]'
q 'count({job="bookstore"})' '.data.result[0].value[1]'
CMD

echo '## step 11: sample_limit as the hard stop. Drop the relabel rule, set sample_limit: 500 (deliberate: the 500-user release is still running)'
prom_config "    sample_limit: 500"
run <<'CMD'
kubectl -n $MON rollout restart statefulset/prometheus && kubectl -n $MON rollout status statefulset/prometheus --timeout=180s
CMD
wait_for 120 "q 'up{job=\"bookstore\"}' '.data.result[0].value[1]' | grep -qx 0"
run <<'CMD'
q 'up{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_post_metric_relabeling{job="bookstore"}' '.data.result[0].value[1]'
prom targets | jq -r '.data.activeTargets[]|select(.labels.job=="bookstore")|"lastError: "+.lastError'
CMD
wait_for 90 "q 'prometheus_target_scrapes_exceeded_sample_limit_total' '.data.result[0].value[1]|tonumber>0' | grep -q true"
run <<'CMD'
q 'prometheus_target_scrapes_exceeded_sample_limit_total' '.data.result[0].value[1]|tonumber>0'
CMD
echo '## step 11a: the platform rule opens a ticket for the failed scrapes (increase() needs two failed scrapes to see a change)'
wait_for 300 "alert_is ScrapeSampleLimitHit firing"
wait_for 60 'rlog "alert=ScrapeSampleLimitHit"'
run <<'CMD'
rlog 'alert=ScrapeSampleLimitHit'
CMD
echo '## step 11b: only the bookstore job fails; every other target is still up'
run <<'CMD'
q 'up == 0' '.data.result[]|.metric.job'
CMD
echo '## step 11c: roll the release back; the scrape recovers and the hard stop stays'
run <<'CMD'
kubectl -n $APP set env deploy/catalog USERS-
kubectl -n $APP rollout status deploy/catalog --timeout=120s
CMD
wait_for 180 "q 'up{job=\"bookstore\"}' '.data.result[0].value[1]' | grep -qx 1"
run <<'CMD'
q 'up{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
CMD

echo '## step 12: a probe from outside the workload (blackbox exporter): healthy first'
run <<'CMD'
q 'probe_success' '.data.result[]|[.metric.job,.metric.instance,.value[1]]|@tsv' | column -t
CMD
echo '## step 12a: break the route (deliberate): delete the policy that lets the probe reach the catalog'
run <<'CMD'
kubectl -n $APP delete networkpolicy allow-blackbox
CMD
wait_for 240 "alert_is BlackboxProbeFailed firing"
wait_for 60 'rlog "route=/page.*firing.*alert=BlackboxProbeFailed"'
run <<'CMD'
q 'probe_success{job="blackbox-http"}' '.data.result[0].value[1]'
q 'probe_http_status_code{job="blackbox-http"}' '.data.result[0].value[1]'
q 'up{job="bookstore"}' '.data.result[0].value[1]'
rlog 'alert=BlackboxProbeFailed'
CMD
run <<'CMD'
kubectl apply -f netpol.yaml 2>&1 | grep -E 'allow-blackbox |created'
CMD
wait_for 240 "! alert_is BlackboxProbeFailed firing"
wait_for 90 'rlog "resolved.*alert=BlackboxProbeFailed"'
run <<'CMD'
rlog 'alert=BlackboxProbeFailed'
CMD
echo '## step 12b: the DNS probe, and what CoreDNS and the node report about the network'
run <<'CMD'
q 'probe_success{job="blackbox-dns"}' '.data.result[0].value[1]'
q 'probe_dns_lookup_time_seconds{job="blackbox-dns"}' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
q 'sum by (rcode) (increase(coredns_dns_responses_total[10m]))' '.data.result[]|[.metric.rcode,(.value[1]|tonumber|round)]|@tsv'
q 'sum(rate(coredns_dns_requests_total[10m]))' '.data.result[0].value[1]|tonumber|.*100|round/100'
q 'histogram_quantile(0.99, sum by (le) (rate(coredns_dns_request_duration_seconds_bucket[10m])))' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
q 'node_nf_conntrack_entries' '.data.result[0].value[1]'
q 'node_nf_conntrack_entries / node_nf_conntrack_entries_limit' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
CMD

echo '## step 13: the footprint, measured'
run <<'CMD'
q 'sum by (namespace) (container_memory_working_set_bytes{job="cadvisor",namespace=~"p06-08-.*",container!=""}) / 1024 / 1024' '.data.result[]|[.metric.namespace,(.value[1]|tonumber|round)]|@tsv' | column -t
q 'process_resident_memory_bytes{job="prometheus"} / 1024 / 1024' '.data.result[0].value[1]|tonumber|round'
q 'prometheus_tsdb_head_series' '.data.result[0].value[1]'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory
CMD

echo '## step 14: teardown'
run <<'CMD'
kind delete cluster --name "$CLUSTER" 2>&1 | tail -1
CMD
have_cluster=0
echo "the lab took $((SECONDS-t0)) seconds after the cluster was requested; failed checks: $FAILS"
echo '## done'
