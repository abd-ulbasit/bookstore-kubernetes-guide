#!/usr/bin/env bash
# Chapter 12.12: GPU fleet operations. Tier A (kind), with no GPU anywhere.
#
# What it shows. Part 1, no cluster: GPU alert rules checked and unit-tested with
# promtool, and one deliberately wrong test failing. Part 2: a stub of NVIDIA's
# dcgm-exporter serving DCGM-style series for two fake GPUs (the worker advertises
# nvidia.com/gpu: 2 through a status patch). Part 3: node-problem-detector reads a
# fake Xid line the lab writes on the worker, raises an Event for an application
# Xid and a node condition for a fatal one; a script that STANDS IN for a
# remediation controller taints and drains the node and opens a ticket; the GPU
# Pods go Pending (no second GPU node); then the repair and the way back. Part 4:
# a Pod's restartPolicyRules. Part 5: Multus and a macvlan second interface net1,
# a gloo all-reduce between two Pods over net1 with the interface counters before
# and after, and a default-deny NetworkPolicy that does not cover net1. Every
# namespace gets a default-deny ingress policy in step 6; p12-12-net adds an allow
# for its two ranks before the all-reduce, so step 29 tests a policy in force.
#
# What it creates. Its own kind cluster, p12-12-gpu (one control-plane node and one
# worker), in its own kubeconfig file, so no cluster of yours is touched. It refuses
# to run if a cluster of that name exists, and checks that the kubectl context
# starts with kind-. Four namespaces: p12-12-gpu and p12-12-net, restricted;
# p12-12-npd, privileged for node-problem-detector alone (it mounts one host
# directory, which baseline forbids); p12-12-multus, privileged for Multus alone
# (privileged, hostNetwork, hostPath). Both exceptions are in
# security/namespace-exceptions.yaml. A kind node is a container on the machine
# that runs kind, so the lab writes the fake Xid line (to a file in the worker's
# /var/log, not to any kernel log) and installs the macvlan plugin with docker exec
# and docker cp. It builds one image, p12-12/gloo:dev, with Docker, loads it into
# the worker and removes it at the end, with the cluster. Nothing reaches a cloud.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and the
# lab host's disk is slow. Never set it on a cluster whose data you need.
#
# Tools. kind, kubectl, promtool and the CNI reference plugins are downloaded at a
# pinned release and checked against the SHA-256 published beside it. Third-party
# images are pinned by digest; the Python packages in the image by hash in
# 12-12-requirements.txt. docker, curl and tar come from the machine.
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

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 PROM_V=3.16.0 CNI_V=v1.10.0 MULTUS_V=v4.3.2
CLUSTER=p12-12-gpu
W=$CLUSTER-worker
GPU=p12-12-gpu NPDNS=p12-12-npd MULTUS=p12-12-multus NET=p12-12-net
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
NPD_IMAGE=registry.k8s.io/node-problem-detector/node-problem-detector@sha256:a222c1bc31efe64a5698e8ba4ac7acf7f09f065eb2fbfb5c436488439decd69a # v1.37.0
MULTUS_IMAGE=ghcr.io/k8snetworkplumbingwg/multus-cni@sha256:109b885d8752fe7a7bc3b2371750bfad6789b8b8e2d0b0820b337386ba9b93c9 # v4.3.2-thick
MULTUS_MANIFEST_SHA=5e25393b382931836b48a77a085c536b133d545dc2a1254702442ea4c0f2ed73
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
GLOO=p12-12/gloo:dev

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
EX="$REPO/full-guide/examples/bookstore/ml/gpu-health"
LABS="$REPO/full-guide/examples/security-lab/labs"
[ -f "$PSA" ] && [ -f "$EX/dcgm-exporter-stub.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies gloo
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker image rm "$GLOO" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unsupported ;; esac
# The kind node is a Linux container of the Docker engine's own architecture.
case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in x86_64) narch=amd64 ;; aarch64|arm64) narch=arm64 ;; *) narch=unsupported ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes
# beside its release. The script also requires that published file to list it.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 PROM_SHA=fd8571b8162f4020232d886f17340bcf92e1722985ae3b4c1d096157826c0fbe ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
case "$narch" in
  amd64) CNI_SHA=ce8603d6a1bd448efba5bd6dc44f38dce349f821aa57e1bb354b52628ebf1853 ;;
  arm64) CNI_SHA=4f25d7f136be368746185fba6557d799cf3e1890f7556d450744ea20d300d68c ;;
  *) echo "unsupported Docker engine architecture" >&2; exit 2 ;;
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
PT="prometheus-${PROM_V#v}.$os-$arch.tar.gz"
get "promtool $PROM_V" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/$PT" "$PROM_SHA" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/sha256sums.txt" "$PT" || exit 2
CT="cni-plugins-linux-$narch-$CNI_V.tgz"
get "CNI plugins $CNI_V" "https://github.com/containernetworking/plugins/releases/download/$CNI_V/$CT" "$CNI_SHA" "https://github.com/containernetworking/plugins/releases/download/$CNI_V/$CT.sha256" "$CT" || exit 2
tar -xzf "$PT" -C bin --strip-components=1 "prometheus-$PROM_V.$os-$arch/promtool" && tar -xzf "$CT" -C bin ./macvlan || exit 2
chmod +x bin/kind bin/kubectl
echo
run <<'CMD'
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3
CMD

echo '## part 1: the alert rules, proven without a GPU or a cluster'
cp "$EX"/gpu-alerts.rules.yml "$EX"/gpu-alerts.test.yaml .
echo '## step 2: promtool checks the rules'
run <<'CMD'
promtool check rules gpu-alerts.rules.yml
CMD
echo '## step 3: promtool runs the unit tests: a fatal Xid, the ones that are not, ECC, heat, a missing GPU, a missing node'
run <<'CMD'
grep -E '^  - name:' gpu-alerts.test.yaml | cut -c1-110
promtool test rules gpu-alerts.test.yaml
CMD
check "the seven unit tests pass" promtool test rules gpu-alerts.test.yaml

echo '## step 4: deliberate: a test that expects Xid 31 to page, to see a failing test'
cat >wrong.test.yaml <<'YAML'
rule_files:
  - gpu-alerts.rules.yml
tests:
  - name: wrong on purpose, Xid 31 does not page
    interval: 1m
    input_series:
      - series: 'DCGM_FI_DEV_XID_ERROR{gpu="0",hostname="gpu-a"}'
        values: '31x10'
    alert_rule_test:
      - eval_time: 5m
        alertname: GPUXidFatal
        exp_alerts:
          - exp_labels: {severity: critical, gpu: "0", hostname: gpu-a}
YAML
run <<'CMD'
promtool test rules wrong.test.yaml 2>&1 | head -n 8; echo "exit=${PIPESTATUS[0]}"
CMD

echo '## part 2: a cluster of its own, one control-plane node and one worker'
echo '## step 5: kind create, Pod Security restricted by default, etcd with fsync off (lab only)'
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
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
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
  - role: worker
    image: $NODE_IMAGE
YAML
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s > kind-create.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind-create.log; grep -q 'Set kubectl context' kind-create.log || grep -iE '✗|error|fail|timed out|unhealthy' kind-create.log | cut -c1-240 | head -n 12
CMD
have_cluster=1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl get nodes
CMD

echo '## step 6: four namespaces; two stay restricted, the other two are labelled for one component each'
# The level is the loop's second word, so each namespace is named here for the
# registry gate.
# registry: p12-12-gpu restricted
# registry: p12-12-net restricted
# registry: p12-12-npd privileged
# registry: p12-12-multus privileged
for spec in "$GPU restricted" "$NET restricted" "$NPDNS privileged" "$MULTUS privileged"; do
  set -- $spec
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: $2
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
YAML
done >namespaces.yaml
# A default-deny ingress policy in each namespace, from one template. The
# explicit allows come later: the stub's own policy (step 8) and the ranks' (step 26).
for ns in "$GPU" "$NET" "$NPDNS" "$MULTUS"; do
  cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $ns}
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
YAML
done >default-deny.yaml
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns "$GPU" "$NET" "$NPDNS" "$MULTUS" -L pod-security.kubernetes.io/enforce
CMD
run <<'CMD'
kubectl apply -f default-deny.yaml
CMD

echo '## step 7: the worker advertises two GPUs it does not have (a status patch, as for any extended resource)'
run <<'CMD'
kubectl patch node "$W" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' >/dev/null
kubectl label node "$W" nvidia.com/gpu.present=true
CMD
wait_for 90 "kubectl get node $W -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' | grep -q 2"
run <<'CMD'
kubectl get node "$W" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'
CMD

echo '## step 8: the DCGM exporter stub, applied unchanged into a restricted namespace'
run <<'CMD'
kubectl -n "$GPU" apply -f "$EX/dcgm-exporter-stub.yaml"
kubectl -n "$GPU" rollout status daemonset/dcgm-exporter-stub --timeout=240s
kubectl -n "$GPU" get pods -l app.kubernetes.io/name=dcgm-exporter-stub -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD
# Two throwaway Pods: one labelled as a scraper, one not.
scraper() { cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $GPU
  labels:
    app.kubernetes.io/component: $2
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
}
{ scraper scraper metrics-scraper; echo ---; scraper stranger other; } >scrapers.yaml
kubectl apply -f scrapers.yaml >/dev/null
kubectl -n "$GPU" wait --for=condition=Ready pod/scraper pod/stranger --timeout=120s >/dev/null 2>&1
echo '## step 9: scrape the stub from the labelled Pod, lint the exposition, check the rules use only names it serves'
run <<'CMD'
kubectl -n "$GPU" exec scraper -- wget -qO- -T 5 http://dcgm-exporter:9400/metrics > scrape.txt; grep -c '^DCGM_' scrape.txt
grep -E '^DCGM_FI_DEV_(XID_ERROR|GPU_TEMP_CELSIUS)\{' scrape.txt | sed -E 's/\{gpu="([0-9])".*hostname="([^"]*)"\}/{gpu="\1",hostname="\2"}/'
promtool check metrics < scrape.txt 2>&1 | sed -E 's/^[A-Za-z_]+ //' | sort | uniq -c
for m in $(grep -o 'DCGM_[A-Z_]*' gpu-alerts.rules.yml | sort -u); do grep -q "^$m{" scrape.txt && echo "served: $m" || echo "NOT served: $m"; done
CMD
echo '## step 10: deliberate: the same scrape from a Pod without the scraper label'
run <<'CMD'
kubectl -n "$GPU" exec stranger -- wget -qO- -T 5 http://dcgm-exporter:9400/metrics 2>&1 | head -n 2; echo "exit=${PIPESTATUS[0]}"
CMD
echo '## step 10b: a fault through the stub: edit its ConfigMap, and the next scrape carries Xid 79 on GPU 1'
run <<'CMD'
kubectl -n "$GPU" get configmap dcgm-exporter-stub -o json | python3 -c 'import json,re,sys; d=json.load(sys.stdin); d["data"]["metrics.txt"]=re.sub(r"(DCGM_FI_DEV_XID_ERROR\{gpu=\"1\"[^\n]*\}) 0", r"\1 79", d["data"]["metrics.txt"]); json.dump(d, sys.stdout)' | kubectl replace -f -
CMD
seen79() { kubectl -n "$GPU" exec scraper -- wget -qO- -T 5 http://dcgm-exporter:9400/metrics | grep -q '^DCGM_FI_DEV_XID_ERROR{gpu="1".* 79$'; }
SECONDS=0; wait_for 180 seen79; echo "the scrape carried Xid 79 after about $(( (SECONDS / 10) * 10 )) seconds (the kubelet refreshes mounted ConfigMaps on its sync period)"; echo
check "the stub served the fault" seen79

kubectl -n "$GPU" delete pod scraper stranger --wait=false >/dev/null 2>&1
echo '## step 11: the GPU workload: two Pods that each ask for one GPU'
cat >trainer.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: trainer
  namespace: $GPU
spec:
  replicas: 2
  selector:
    matchLabels: {app: trainer}
  template:
    metadata:
      labels: {app: trainer}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sleep", "3600"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi, nvidia.com/gpu: 1}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
run <<'CMD'
kubectl apply -f trainer.yaml
kubectl -n "$GPU" rollout status deployment/trainer --timeout=120s
kubectl -n "$GPU" get pods -l app=trainer -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl describe node "$W" | grep -E '^ +nvidia.com/gpu( |:)' | tr -s ' '
CMD

echo '## part 3: node health, from a log line to a drained node'
echo '## step 12: deliberate: the NPD DaemonSet checked against a restricted namespace'
cat >npd.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: node-problem-detector
  namespace: $NPDNS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p12-12-npd
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: system:node-problem-detector}
subjects:
  - {kind: ServiceAccount, name: node-problem-detector, namespace: $NPDNS}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: gpu-xid-monitor
  namespace: $NPDNS
data:
  gpu-xid-monitor.json: |
    {
      "plugin": "filelog",
      "pluginConfig": {
        "timestamp": "^.{15}",
        "message": "kernel: \\\\[.*\\\\] (.*)",
        "timestampFormat": "Jan _2 15:04:05"
      },
      "logPath": "/var/log/gpu-fake/kern.log",
      "lookback": "5m",
      "bufferSize": 10,
      "source": "gpu-xid-monitor",
      "conditions": [
        {"type": "GPUFatalXid", "reason": "NoFatalXid", "message": "no fatal Xid in the kernel log"}
      ],
      "rules": [
        {"type": "temporary", "reason": "GPUApplicationXid", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (13|31|43),.*"},
        {"type": "temporary", "reason": "GPUContainedMemoryXid", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 94,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGPUOffBus", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 79,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidMemoryError", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (48|95),.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidRowRemapFailure", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 64,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGSPError", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (119|120),.*"}
      ]
    }
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-problem-detector
  namespace: $NPDNS
spec:
  selector:
    matchLabels: {app: node-problem-detector}
  template:
    metadata:
      labels: {app: node-problem-detector}
    spec:
      serviceAccountName: node-problem-detector
      automountServiceAccountToken: true
      nodeSelector:
        nvidia.com/gpu.present: "true"
      tolerations:
        - {key: gpu.example.com/unhealthy, operator: Exists, effect: NoSchedule}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: node-problem-detector
          # registry.k8s.io node-problem-detector v1.37.0, pinned by digest
          image: $NPD_IMAGE
          args: ["--logtostderr", "--config.system-log-monitor=/custom/gpu-xid-monitor.json"]
          env:
            - name: NODE_NAME
              valueFrom: {fieldRef: {fieldPath: spec.nodeName}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 96Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: monitor, mountPath: /custom, readOnly: true}
            - {name: gpulog, mountPath: /var/log/gpu-fake, readOnly: true}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: monitor
          configMap: {name: gpu-xid-monitor}
        - name: gpulog
          hostPath: {path: /var/log/gpu-fake, type: Directory}
YAML
run <<'CMD'
sed "s/namespace: $NPDNS/namespace: $GPU/" npd.yaml | kubectl apply --dry-run=server -f - 2>&1 | grep 'would violate' | cut -c1-200
CMD

echo '## step 13: the fake kernel log on the worker, then NPD with its custom monitor in the privileged namespace'
docker exec "$W" sh -c 'mkdir -p /var/log/gpu-fake && : > /var/log/gpu-fake/kern.log && chmod 755 /var/log/gpu-fake && chmod 644 /var/log/gpu-fake/kern.log'
run <<'CMD'
kubectl apply -f npd.yaml
kubectl -n "$NPDNS" rollout status daemonset/node-problem-detector --timeout=420s
kubectl -n "$NPDNS" get pod -l app=node-problem-detector -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
CMD
kubectl -n "$NPDNS" rollout status daemonset/node-problem-detector --timeout=1s >/dev/null 2>&1 || { kubectl -n "$NPDNS" get pod -o wide; kubectl -n "$NPDNS" describe pod -l app=node-problem-detector | tail -n 15; }
cond() { kubectl get node "$W" -o jsonpath='{range .status.conditions[?(@.type=="GPUFatalXid")]}{.type}={.status} reason={.reason}{"\n"}  message: {.message}{"\n"}{end}'; }
condstatus() { kubectl get node "$W" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].status}'; }
xid() { printf '%s gpu-worker kernel: [ 4242.123456] %s\n' "$(date -u '+%b %e %H:%M:%S')" "$1" | docker exec -i "$W" sh -c 'cat >> /var/log/gpu-fake/kern.log'; }
need 'wait_for 90 "[ \"\$(condstatus)\" = False ]"'
echo '## step 14: the condition NPD starts with'
run <<'CMD'
cond
CMD

echo '## step 15: an application Xid (31) is written: an Event, and the condition stays False'
xid "NVRM: Xid (PCI:0000:86:00): 31, pid=4242, name=python, Ch 00000008, MMU Fault"
wait_for 60 "kubectl get events -A --field-selector reason=GPUApplicationXid -o name | grep -q ."
run <<'CMD'
kubectl get events -A --field-selector reason=GPUApplicationXid -o custom-columns=REASON:.reason,SOURCE:.source.component,KIND:.involvedObject.kind,MESSAGE:.message
cond
CMD

echo '## step 16: a fatal Xid (79, the GPU fell off the bus) is written: the condition turns True'
xid "NVRM: Xid (PCI:0000:86:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus."
wait_for 60 '[ "$(condstatus)" = True ]'
run <<'CMD'
docker exec "$W" cat /var/log/gpu-fake/kern.log
cond
kubectl get nodes
CMD

echo '## step 17: the remediation controller is a stand-in: its permissions first, least privilege, then proved'
cat >remediator.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: remediator
  namespace: $GPU
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p12-12-remediator
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, patch]}
  - {apiGroups: [""], resources: [pods], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [apps], resources: [daemonsets], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p12-12-remediator
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-12-remediator}
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: $GPU}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: remediator-tickets
  namespace: $GPU
rules:
  - {apiGroups: [""], resources: [configmaps], verbs: [create, get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: remediator-tickets
  namespace: $GPU
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: remediator-tickets}
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: $GPU}
YAML
kubectl apply -f remediator.yaml >/dev/null
AS="system:serviceaccount:$GPU:remediator"
run <<'CMD'
printf 'patch nodes: ';            kubectl auth can-i patch nodes --as="$AS"
printf 'evict a Pod: ';            kubectl auth can-i create pods --subresource=eviction -n "$GPU" --as="$AS"
printf 'delete nodes: ';           kubectl auth can-i delete nodes --as="$AS"
printf 'read Secrets: ';           kubectl auth can-i get secrets -n "$GPU" --as="$AS"
printf 'create Pods: ';            kubectl auth can-i create pods -n "$GPU" --as="$AS"
CMD

cat >remediate.sh <<'SH'
#!/usr/bin/env bash
# STAND-IN for a remediation controller (Node Health Check, a Cluster API
# MachineHealthCheck or your own operator): one pass of the loop for one node.
NODE=$1; K="kubectl --as=$AS"
state=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].status}')
[ "$state" = True ] || { echo "$NODE: GPUFatalXid is $state; nothing to do"; exit 0; }
reason=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].reason}')
echo "$NODE: GPUFatalXid is True ($reason)"
$K taint node "$NODE" "gpu.example.com/unhealthy=$reason:NoSchedule" --overwrite
$K drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=120s
case "$reason" in
  XidGPUOffBus)       action="GPU fell off the bus: replace or reset, then uncordon" ;;
  XidMemoryError)     action="GPU memory error: follow the Xid catalog (usually a GPU reset), then uncordon" ;;
  XidRowRemapFailure) action="row remap failed: reset the GPU and contact support, then uncordon" ;;
  XidGSPError)        action="GSP error: reset the GPU as the Xid catalog says, then uncordon" ;;
  *)                  action="read the Xid catalog entry for this reason, repair or reset, then uncordon" ;;
esac
$K -n "$GPU" create configmap "ticket-$NODE" --from-literal=node="$NODE" --from-literal=reason="$reason" --from-literal=action="$action"
SH
echo '## step 18: one pass of the remediation script: taint, drain, ticket'
run <<'CMD'
AS=$AS GPU=$GPU bash remediate.sh "$W"
CMD
run <<'CMD'
kubectl get node "$W" -o jsonpath='{.spec.taints}{"\n"}'
kubectl -n "$GPU" get configmap "ticket-$W" -o jsonpath='{.data}{"\n"}'
CMD

echo '## step 19: the drained GPU Pods go Pending: there is no second GPU node, which is the capacity lesson'
wait_for 90 "kubectl -n $GPU get pods -l app=trainer --no-headers | grep -c Pending | grep -q 2"
run <<'CMD'
kubectl -n "$GPU" get pods -l app=trainer
kubectl -n "$GPU" get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message --no-headers | sort -u | head -n 1 | cut -c1-230
kubectl -n "$GPU" get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
CMD

echo '## step 20: the repair is a stand-in too: the log is emptied and NPD restarted, and in the lab that is what clears the condition'
docker exec "$W" sh -c ': > /var/log/gpu-fake/kern.log'
run <<'CMD'
cond | head -n 1
CMD
run <<'CMD'
kubectl -n "$NPDNS" delete pod -l app=node-problem-detector --wait=true
CMD
wait_for 120 '[ "$(condstatus)" = False ]'
run <<'CMD'
cond | head -n 1
kubectl taint node "$W" gpu.example.com/unhealthy- ; kubectl uncordon "$W"
CMD
wait_for 120 "kubectl -n $GPU get pods -l app=trainer --no-headers | grep -c Running | grep -q 2"
run <<'CMD'
kubectl -n "$GPU" get pods -l app=trainer
CMD
check "both GPU Pods are Running again" wait_for 5 "kubectl -n $GPU get pods -l app=trainer --no-headers | grep -c Running | grep -q 2"

echo '## part 4: restartPolicyRules, a retriable exit code'
rpod() { # rpod NAME COMMAND: a Pod whose container restarts in place on exit code 42
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $GPU}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sh", "-c", "$2"]
      restartPolicy: Never
      restartPolicyRules:
        - action: Restart
          exitCodes: {operator: In, values: [42]}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
}
# first run: touch a marker and exit 42 (retriable); the rerun finds it and exits 0
{ rpod rr-retriable 'if [ -e /tmp/seen ]; then echo second run; exit 0; fi; touch /tmp/seen; echo first run; exit 42'; echo ---; rpod rr-fatal 'echo fatal; exit 1'; } >restart.yaml
echo '## step 21: exit 42 restarts the container in place; exit 1 does not'
kubectl apply -f restart.yaml >/dev/null
wait_for 120 "kubectl -n $GPU get pod rr-retriable -o jsonpath='{.status.phase}' | grep -q Succeeded"
wait_for 60 "kubectl -n $GPU get pod rr-fatal -o jsonpath='{.status.phase}' | grep -q Failed"
run <<'CMD'
for p in rr-retriable rr-fatal; do kubectl -n "$GPU" get pod $p -o jsonpath='{.metadata.name} phase={.status.phase} restarts={.status.containerStatuses[0].restartCount}{"\n"}'; done
kubectl -n "$GPU" get pod rr-retriable -o jsonpath='first exit code: {.status.containerStatuses[0].lastState.terminated.exitCode}{"\n"}'
kubectl -n "$GPU" logs rr-retriable
CMD
kubectl -n "$GPU" delete pod rr-retriable rr-fatal --wait=false >/dev/null 2>&1

echo '## part 5: a second interface, and traffic that leaves the Pod network'
echo '## step 22: the macvlan binary on the worker (kind ships host-local, loopback, portmap and ptp only)'
run <<'CMD'
docker exec "$W" ls /opt/cni/bin | tr '\n' ' '; echo
docker cp bin/macvlan "$W":/opt/cni/bin/macvlan && docker exec "$W" chmod 755 /opt/cni/bin/macvlan
docker exec "$W" ls /opt/cni/bin | tr '\n' ' '; echo
CMD

echo '## step 23: read the Multus manifest before applying it, then apply it in its own namespace'
need "curl -fsSL -o multus.yml https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/$MULTUS_V/deployments/multus-daemonset-thick.yml"
if [ "$(sha256_of multus.yml)" = "$MULTUS_MANIFEST_SHA" ]; then echo "multus-daemonset-thick.yml $MULTUS_V: sha256 ${MULTUS_MANIFEST_SHA:0:16}... matches the pin"; else echo "MULTUS MANIFEST CHANGED"; exit 2; fi
echo
run <<'CMD'
grep -nE 'privileged|hostNetwork|hostPID|image:|memory:' multus.yml
grep -nE -B1 'path: (/|/run|/etc/cni/net.d|/opt/cni/bin)$' multus.yml | grep -E 'path:|name:' | tr -s ' '
CMD
sed -e "s#namespace: kube-system#namespace: $MULTUS#" -e "s#image: ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick#image: $MULTUS_IMAGE#" multus.yml > multus-lab.yml
run <<'CMD'
kubectl apply -f multus-lab.yml | cut -c1-170
kubectl -n "$MULTUS" rollout status daemonset/kube-multus-ds --timeout=480s
docker exec "$W" ls /etc/cni/net.d
CMD

echo '## step 24: a NetworkAttachmentDefinition, the macvlan network the Pods will share'
cat >nad.yaml <<YAML
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: train-net
  namespace: $NET
spec:
  config: |
    {"cniVersion": "1.0.0", "type": "macvlan", "master": "eth0", "mode": "bridge",
     "ipam": {"type": "host-local", "subnet": "10.77.0.0/24", "rangeStart": "10.77.0.10", "rangeEnd": "10.77.0.50"}}
YAML
run <<'CMD'
kubectl apply -f nad.yaml
kubectl -n "$NET" get network-attachment-definitions
CMD

echo '## step 25: the all-reduce image, built here from a digest-pinned base and hash-pinned wheels'
cp "$LABS/12-12-requirements.txt" gloo/requirements.txt
cat >gloo/allreduce.py <<'PY'
import os, resource, time, torch, torch.distributed as dist
rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
dist.init_process_group("gloo", init_method=f"tcp://{os.environ['MASTER_ADDR']}:29500", rank=rank, world_size=world)
x = torch.full((16 * 1024 * 1024,), float(rank + 1))   # 64 MiB of float32
dist.all_reduce(x)                                       # sum over the ranks
ok = bool(torch.all(x == sum(range(1, world + 1))).item())
t0 = time.time()
for _ in range(20):
    dist.all_reduce(x)
dt = time.time() - t0
if rank == 0:
    print(f"sum ok={ok} ranks={world} GLOO_SOCKET_IFNAME={os.environ.get('GLOO_SOCKET_IFNAME', '(unset)')} 20 x 64 MiB in {dt:.1f}s")
print(f"rank {rank} peak RSS {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024} MiB")
dist.destroy_process_group()
PY
cat >gloo/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \
 && python -c "import torch, torch.distributed as d; print('torch', torch.__version__, 'gloo', d.is_gloo_available())"
COPY allreduce.py /app/allreduce.py
USER 65532:65532
DOCKER
run <<'CMD'
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$GLOO" --format '{{.Size}} bytes'
kind load docker-image "$GLOO" --name "$CLUSTER" --nodes "$W" >/dev/null 2>&1
CMD

pod() { # pod NAME IMAGE NETWORKS-ANNOTATION-OR-EMPTY ARGS-JSON
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NET
  labels: {app: $1}
YAML
  [ -n "$3" ] && printf '  annotations:\n    k8s.v1.cni.cncf.io/networks: %s\n' "$3"
  cat <<YAML
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $2
      command: $4
      env: [{name: HOME, value: /tmp}, {name: PYTHONDONTWRITEBYTECODE, value: "1"}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 1Gi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
}
{ pod rank0 "$GLOO" train-net '["sleep","3600"]'; echo ---; pod rank1 "$GLOO" train-net '["sleep","3600"]'; } >ranks.yaml
echo '## step 26: a policy that admits the two ranks, then two Pods on the same worker, each with eth0 and net1'
cat >allow-ranks.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: $NET}
spec:
  podSelector:
    matchExpressions: [{key: app, operator: In, values: [rank0, rank1]}]
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchExpressions: [{key: app, operator: In, values: [rank0, rank1]}]
YAML
run <<'CMD'
kubectl apply -f allow-ranks.yaml
CMD
kubectl apply -f ranks.yaml >/dev/null
kubectl -n "$NET" wait --for=condition=Ready pod/rank0 pod/rank1 --timeout=480s >/dev/null 2>&1
run <<'CMD'
kubectl -n "$NET" get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n "$NET" get pod rank0 -o jsonpath='{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}' | python3 -c 'import json,sys; [print(n["interface"], n["name"], n["ips"]) for n in json.load(sys.stdin)]'
kubectl -n "$NET" exec rank0 -- sh -c 'ls /sys/class/net | tr "\n" " "; echo; cat /sys/class/net/net1/address'
CMD

M0=$(kubectl -n "$NET" get pod rank0 -o jsonpath='{.status.podIP}')
ctr() { kubectl -n "$NET" exec rank0 -- cat /sys/class/net/$1/statistics/tx_bytes; }
allreduce() { # allreduce IFACE: both ranks at once
  kubectl -n "$NET" exec rank1 -- env RANK=1 WORLD_SIZE=2 MASTER_ADDR="$M0" GLOO_SOCKET_IFNAME=$1 python /app/allreduce.py 2>&1 | grep -E 'peak RSS' &
  kubectl -n "$NET" exec rank0 -- env RANK=0 WORLD_SIZE=2 MASTER_ADDR="$M0" GLOO_SOCKET_IFNAME=$1 python /app/allreduce.py 2>&1 | grep -E 'sum ok|peak RSS' &
  wait
}
echo '## step 27: the all-reduce over net1, with rank 0 transmit counters before and after'
b1=$(ctr net1); b0=$(ctr eth0)
printf '$ GLOO_SOCKET_IFNAME=net1 python /app/allreduce.py   (two ranks)\n'
allreduce net1 2>&1
a1=$(ctr net1); a0=$(ctr eth0)
echo "net1 tx_bytes: $b1 -> $a1 (+$(( (a1-b1)/1048576 )) MiB)"
echo "eth0 tx_bytes: $b0 -> $a0 (+$(( (a0-b0)/1024 )) KiB)"
echo
check "the data crossed net1 (more than 400 MiB)" test $(( a1-b1 )) -gt 419430400
check "eth0 carried only the rendezvous (under 1 MiB)" test $(( a0-b0 )) -lt 1048576
echo '## step 28: the same all-reduce with GLOO_SOCKET_IFNAME=eth0: the traffic moves to the Pod network'
b1=$(ctr net1); b0=$(ctr eth0)
printf '$ GLOO_SOCKET_IFNAME=eth0 python /app/allreduce.py   (two ranks)\n'
allreduce eth0 2>&1
a1=$(ctr net1); a0=$(ctr eth0)
echo "net1 tx_bytes: +$(( (a1-b1)/1024 )) KiB"
echo "eth0 tx_bytes: +$(( (a0-b0)/1048576 )) MiB"
echo
check "the data crossed eth0 this time" test $(( a0-b0 )) -gt 419430400

echo '## step 29 (deliberate): a NetworkPolicy does not cover net1'
{ pod target "$GLOO" train-net '["python","-m","http.server","8080","-d","/tmp"]'; echo ---; pod intruder "$BUSYBOX" train-net '["sleep","3600"]'; } >probe.yaml
kubectl apply -f probe.yaml >/dev/null
kubectl -n "$NET" wait --for=condition=Ready pod/target pod/intruder --timeout=180s >/dev/null 2>&1
T_ETH=$(kubectl -n "$NET" get pod target -o jsonpath='{.status.podIP}')
T_NET1=$(kubectl -n "$NET" get pod target -o jsonpath='{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}' | python3 -c 'import json,sys; print([n["ips"][0] for n in json.load(sys.stdin) if n["interface"]=="net1"][0])')
echo 'the intruder is a Pod with no business near the target; both Pods listen on the same port 8080'
run <<'CMD'
kubectl -n "$NET" get networkpolicy
CMD
run <<'CMD'
echo "over eth0 (the Pod network, covered by the policy):"
kubectl -n "$NET" exec intruder -- wget -qO- -T 4 "http://$T_ETH:8080/" 2>&1 | head -n 2; echo "exit=${PIPESTATUS[0]}"
echo "over net1 (the macvlan network, not covered):"
kubectl -n "$NET" exec intruder -- wget -qO- -T 4 "http://$T_NET1:8080/" 2>&1 | head -n 3 | cut -c1-70; echo "exit=${PIPESTATUS[0]}"
CMD
via() { kubectl -n "$NET" exec intruder -- wget -qO- -T 4 "http://$1:8080/" >/dev/null 2>&1; }
notvia() { ! via "$1"; }
check "the policy stops the intruder on eth0" notvia "$T_ETH"
check "the intruder still reaches the target on net1" via "$T_NET1"

echo '## step 30: the footprint: the two node containers with everything running, and the host memory pressure'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
CMD
echo '## step 31: clean up (the cluster, the image and the work directory go with the script)'
echo "checks failed: $FAILS"
