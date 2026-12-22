#!/usr/bin/env bash
# Chapter 12.24: observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs.
# Tier A (kind), with no GPU anywhere: three CPU ranks run a data-parallel loop over gloo in the
# torch 2.15.0+cpu image of chapter 12.12 (plus numpy, as chapter 12.21 builds it), and export
# their own metrics: a step-time histogram, the seconds spent in each phase (data, compute,
# communicate), a step counter, the last checkpoint time. One Prometheus without the operator
# scrapes them, kube-state-metrics, and the stub DCGM exporter of chapter 12.12 unchanged.
#
# Part A needs no cluster: promtool checks the alert rules and runs their unit tests, and one
# deliberately wrong test fails. Part B creates a kind cluster of its own, p12-24-obs (one
# node), and injects each fault, reading it from the metrics: a slow node (one rank's CPU limit
# cut in place), a slow network (tc netem on that rank's host-side veth, run from inside the kind
# node container, so no Pod gets NET_ADMIN), a starved input loader, an allocated-but-idle GPU
# (the stub's utilisation joined to kube-state-metrics' GPU requests, then the Pod deleted), and a
# hang (SIGSTOP on one rank, then the gloo timeout). The memory footprint is read in step 14, with
# every Pod running, before the hang. The deliberate failures are step 3 (a wrong unit test), the
# denied request of step 8 (a Pod outside the training group reads a rank's metrics port) and the
# hang of step 15, which the script causes on purpose. The alerts of steps 9 and 15 are timed by
# background pollers that start at the fault, so a latency is the time from the fault to the first
# poll that saw the alert fire, to within about 2 seconds.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and the disk may be
# slow. Never set it on a cluster whose data you need. The script refuses to run if a kind
# cluster of that name exists, checks that the kubectl context starts with kind-, and deletes its
# own cluster, image and work directory on exit. Namespaces: p12-24-train (the ranks, the volume,
# two Pods that ask for a GPU) and p12-24-obs (Prometheus, kube-state-metrics and the stub), both
# restricted with no exception, each under a default-deny NetworkPolicy. A kind node is a
# container on the machine that runs kind, and the lab builds one image with Docker and loads it
# into the node; step 11 runs `tc` inside that container with docker exec. Nothing reaches a cloud.
# Run it only against a machine you own. Step 11 needs the sch_netem kernel module in the kernel
# of the Docker host (a Docker Desktop or other VM kernel may lack it), and step 14 reads
# /proc/pressure, which exists on Linux only.
#
# Tools. kind, kubectl and promtool are downloaded at a pinned release and checked against a
# SHA-256 before use. Run it with the harness as cluster=none. About 13 minutes on a 4 vCPU
# runner (the torch image build is the longest wait); a laptop with a loaded Docker VM needs longer.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 PROM_V=3.16.0
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# Third-party images, pinned by digest (the tags are in the comments; the digests are those of chapters 12.8 and 12.12).
PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd # v3.16.0
KSM_IMAGE=registry.k8s.io/kube-state-metrics/kube-state-metrics@sha256:f087de8d12aa88c73469aaec9e72371c299bab95ee662144ba7a31ce848b0b47 # v2.21.0
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
CLUSTER=p12-24-obs NODE=p12-24-obs-control-plane NS=p12-24-train OBS=p12-24-obs
IMG=p12-24/train:dev

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
LABS="$REPO/full-guide/examples/security-lab/labs"
OT="$REPO/full-guide/examples/bookstore/ml/observed-train"
STUB="$REPO/full-guide/examples/bookstore/ml/gpu-health/dcgm-exporter-stub.yaml"
[ -f "$PSA" ] && [ -f "$OT/train.py" ] && [ -f "$OT/training-alerts.rules.yml" ] && [ -f "$STUB" ] && [ -f "$LABS/12-12-requirements.txt" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in python3 jq curl docker; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin img
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
CREATED= PF=
cleanup() {
  [ -n "$PF" ] && kill "$PF" >/dev/null 2>&1
  [ -n "$WATCHERS" ] && kill $WATCHERS >/dev/null 2>&1
  [ -n "$CREATED" ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  docker image rm "$IMG" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 PROM_SHA=fd8571b8162f4020232d886f17340bcf92e1722985ae3b4c1d096157826c0fbe ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with the
# checksum the project publishes (a checksum file's URL; the file's line is picked by DEST's base name in
# PUBLISHED_NAME when the file lists several). A mismatch removes the file.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5")
  pub=$(curl -fsSL --retry 3 "$4" | grep -F "${PUBLISHED_NAME:-}" | head -1 | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# ---- functions ----
# One PromQL query through the port-forward to Prometheus; the second argument is a jq filter.
pq() { curl -sS --max-time 10 --get http://127.0.0.1:19091/api/v1/query --data-urlencode "query=$1" | jq -r "${2:-.data.result[] | \"\\(.metric | del(.__name__)) \\(.value[1])\"}"; }
# Values of a per-rank query, rounded to 3 decimals, one line per rank.
byrank() { pq "$1" '.data.result | sort_by(.metric.rank)[] | "rank \(.metric.rank)\(if .metric.phase then " " + .metric.phase else "" end): \(.value[1] | tonumber * 1000 | round / 1000)"'; }
# The firing instances of one alert, as the JSON the query API returns. The query is built in a variable first: bash 3.2, the macOS default, mis-parses an escaped quote inside $( ) inside quotes.
alert_q() { local q="ALERTS{alertname=\"$1\",alertstate=\"firing\"}"; curl -sS --max-time 10 --get http://127.0.0.1:19091/api/v1/query --data-urlencode "query=$q"; }
alert_firing() { local n; n=$(alert_q "$1" | jq '.data.result | length'); [ "${n:-0}" -gt 0 ] 2>/dev/null; }
# labels_are ALERT LABEL VALUES: the LABEL values of the firing instances, joined by commas, equal VALUES.
labels_are() { [ "$(alert_q "$1" | jq -r --arg l "$2" '[.data.result[].metric[$l]] | sort | join(",")')" = "$3" ]; }
# all_clear ALERT...: none of them fires.
all_clear() { local a; for a in "$@"; do alert_firing "$a" && return 1; done; return 0; }
steps_over() { [ "$(pq 'min(train_steps_total)' '.data.result[0].value[1] // 0' | cut -d. -f1)" -ge "$1" ] 2>/dev/null; }
gpu_requests_seen() { [ "$(pq 'count(kube_pod_container_resource_requests{resource="nvidia_com_gpu"})' '.data.result[0].value[1] // 0')" = 2 ]; }
prom_up() { pq up .status | grep -q success; }
three_scraped() { [ "$(pq 'count(up{job="train"} == 1)' '.data.result[0].value[1]')" = 3 ]; }
pod_phase_is() { [ "$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.phase}')" = "$2" ]; }
logged() { kubectl -n $NS logs "$1" | grep -q "$2"; }
firing() { pq 'ALERTS{alertstate="firing"}' '[.data.result[] | .metric.alertname + (if .metric.rank then "(rank " + .metric.rank + ")" else "" end)] | unique | if length == 0 then "none" else join(", ") end'; }
# until_fires NAME SECONDS: wait for the alert and say how long it took, counted from FAULT_T (set when the fault went in).
until_fires() { local t0=${FAULT_T:-$SECONDS}; if wait_until "$2" alert_firing "$1"; then echo "$1 fired $((SECONDS-t0)) s after the fault"; else echo "$1 did NOT fire within $2 s of the fault"; fi; }
# watch_alert NAME SECONDS T0 FROM OUT: in the background, poll for the alert from now on and write how long it took
# to first be seen firing, counted from T0, to OUT. Polling starts at the fault, so each alert gets its own time.
WATCHERS=
watch_alert() { local n=$1 limit=$2 t0=$3 from=$4 out=$5; rm -f "$out"
  ( if wait_until "$limit" alert_firing "$n"; then echo "$n fired $((SECONDS-t0)) s after $from" > "$out.tmp"; else echo "$n did NOT fire within $limit s of $from" > "$out.tmp"; fi; mv "$out.tmp" "$out" ) &
  WATCHERS="$WATCHERS $!"; }
watch_done() { local f; for f in "$@"; do [ -s "$f" ] || return 1; done; }
outsider_done() { case "$(kubectl -n $NS get pod outsider -o jsonpath='{.status.phase}' 2>/dev/null)" in Succeeded|Failed) return 0 ;; *) return 1 ;; esac; }
ns_yaml() { cat <<YAML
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
---
YAML
}
# The Pod of rank $1: the section 1 baseline, the training image, the checkpoint volume.
rank_pod() { cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: rank-$1
  namespace: $NS
  labels: {app: train, ml.bookstore/training-group: p12-24}
spec:
  hostname: rank-$1
  subdomain: train
  restartPolicy: Never
  serviceAccountName: train
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 5
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: trainer
      image: $IMG
      # A shell stays PID 1 and python is its child: the kernel ignores SIGSTOP sent to PID 1 from inside its own namespace.
      command: ["sh", "-c", "python /app/train.py --pg-timeout 150"]
      env:
        - {name: HOME, value: /tmp}
        - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
        - {name: OMP_NUM_THREADS, value: "1"}
        - {name: RANK, value: "$1"}
        - {name: WORLD_SIZE, value: "3"}
        - {name: MASTER_ADDR, value: rank-0.train}
        - {name: MASTER_PORT, value: "29500"}
      ports: [{name: metrics, containerPort: 9100}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 500m, memory: 512Mi}, limits: {cpu: "1", memory: 768Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: ckpt, mountPath: /ckpt}]
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: ckpt, persistentVolumeClaim: {claimName: p12-24-ckpt}}
---
YAML
}
gpu_pod() { cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: gpu-holder}}
spec:
  restartPolicy: Never
  serviceAccountName: train
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: main
      image: $PYBASE
      command: ["python", "-B", "-c", "import time; time.sleep(100000)"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 64Mi, nvidia.com/gpu: 1}}
---
YAML
}
# The Pod of step 8's denied request: in the training namespace, outside the training group, with an egress allow of its own
# (the ranks' Service name, DNS, the API server) so that only the ranks' ingress policy can stop it.
outsider_pod() { cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: outsider, namespace: $NS, labels: {app: outsider}}
spec:
  restartPolicy: Never
  serviceAccountName: train
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $PYBASE
      command: ["python", "-B", "-c"]
      args:
        - |
          import os, socket
          def probe(label, host, port):
              s = socket.socket(); s.settimeout(5)
              try:
                  s.connect((host, port)); print(label + ": connected")
              except Exception as e:
                  print(label + ": " + type(e).__name__)
              finally:
                  s.close()
          probe("API server", os.environ["KUBERNETES_SERVICE_HOST"], int(os.environ["KUBERNETES_SERVICE_PORT"]))
          probe("rank-0 metrics port", "rank-0.train.$NS.svc.cluster.local", 9100)
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 64Mi}}
---
YAML
}
# veth_of POD: the host-side veth of a Pod, found from its eth0's peer index; run in the kind node container.
veth_of() { local idx; idx=$(kubectl -n $NS exec "$1" -- cat /sys/class/net/eth0/iflink); docker exec $NODE ip -o link | awk -v i="$idx" -F': ' '$1 == i {sub(/@.*/, "", $2); print $2}'; }
# ---- end of functions ----

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
PUBLISHED_NAME=
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
PT="prometheus-$PROM_V.$os-$arch.tar.gz"
PUBLISHED_NAME=$PT get "promtool $PROM_V" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/$PT" "$PROM_SHA" "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/sha256sums.txt" "$PT" || exit 2
tar -xzf "$PT" -C bin --strip-components=1 "prometheus-$PROM_V.$os-$arch/promtool" || exit 2
chmod +x bin/kind bin/kubectl bin/promtool
run <<'CMD'
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3
CMD

echo '## part A: the alert rules, proven without a GPU or a cluster'
cp "$OT"/*.yml "$OT"/*.yaml .
echo '## step 2: promtool checks the rules, then runs the unit tests (a straggler, the network, the input, a hang, a missing rank, a stale checkpoint, goodput, MFU, a slow loader on one rank, a job that is gone, an idle GPU)'
run <<'CMD'
promtool check rules training-alerts.rules.yml gpu-efficiency.rules.yml
promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml
grep -c '^  - name:' training-alerts.test.yaml gpu-efficiency.test.yaml
CMD
check "the unit tests pass" promtool test rules training-alerts.test.yaml gpu-efficiency.test.yaml
echo '## step 3: deliberate: a test that expects the straggler alert while it is still pending'
sed 's/eval_time: 2m$/eval_time: 70s/' training-alerts.test.yaml > wrong.test.yaml
run <<'CMD'
promtool test rules wrong.test.yaml 2>&1 | grep -v '^$' | head -n 14; echo "exit=${PIPESTATUS[0]}"
CMD

echo '## part B: a cluster of its own'
echo '## step 4: kind create, one node, Pod Security restricted by default, etcd with fsync off (lab only)'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; fi
cp "$PSA" pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $work/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
YAML
CREATED=1
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind-create.log 2>&1 || { tail -8 kind-create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx"; echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl get nodes
docker exec "$NODE" sh -c 'command -v tc; tc -V'
CMD

echo '## step 5: two namespaces, both restricted; each under default-deny, with the allows the scrapes need'
for n in $NS $OBS; do ns_yaml $n; done | kubectl apply -f - >/dev/null
API_IP=$(kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
DNS='{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}'
cat >netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-training-group, namespace: $NS}
spec:
  podSelector: {matchLabels: {ml.bookstore/training-group: p12-24}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/training-group: p12-24}}}]
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $OBS}}, podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{protocol: TCP, port: 9100}]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/training-group: p12-24}}}]
    - to: [$DNS]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: train, namespace: $NS}
automountServiceAccountToken: false   # the ranks and the GPU Pods call no API; nothing uses the namespace's default account
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: outsider-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: outsider}}
  policyTypes: [Egress]
  egress:
    - to: [$DNS]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to: [{podSelector: {matchLabels: {app: train}}}]
      ports: [{protocol: TCP, port: 9100}]
    - to: [{ipBlock: {cidr: $API_IP/32}}]
      ports: [{protocol: TCP, port: 6443}]
---
apiVersion: v1
kind: Service
metadata: {name: train, namespace: $NS}
spec: {clusterIP: None, selector: {app: train}, ports: [{name: metrics, port: 9100}]}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: p12-24-ckpt, namespace: $NS}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $OBS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prometheus, namespace: $OBS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  policyTypes: [Ingress, Egress]
  # No ingress rule: nothing in the cluster may open a connection to Prometheus. The lab reaches it with
  # kubectl port-forward, which runs inside the Pod's own network namespace and is not subject to the policy.
  egress:
    - to: [$DNS]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}}]
      ports: [{protocol: TCP, port: 8080}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: dcgm-exporter-stub}}}]
      ports: [{protocol: TCP, port: 9400}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}, podSelector: {matchLabels: {app: train}}}]
      ports: [{protocol: TCP, port: 9100}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: kube-state-metrics, namespace: $OBS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{protocol: TCP, port: 8080}]
  egress:
    - to: [{ipBlock: {cidr: $API_IP/32}}]
      ports: [{protocol: TCP, port: 6443}]
YAML
run <<'CMD'
kubectl apply -f netpol.yaml | sed 's/ created//'
kubectl get ns "$NS" "$OBS" -L pod-security.kubernetes.io/enforce
CMD

echo '## step 6: the training image, built here from 12.12'"'"'s digest-pinned base and hash-pinned wheels, plus numpy (12.21'"'"'s file)'
cat "$LABS/12-12-requirements.txt" "$LABS/12-21-requirements.txt" >img/requirements.txt
cp "$OT/train.py" img/train.py
cat >img/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, numpy, torch.distributed as d; print('torch', torch.__version__, 'numpy', numpy.__version__, 'gloo', d.is_gloo_available())"
COPY train.py /app/train.py
USER 65532:65532
DOCKER
t0=$SECONDS
run <<'CMD'
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1; echo "kind load exit=$?"
CMD
echo "the image was built and loaded in $((SECONDS-t0)) seconds"; echo

echo '## step 7: Prometheus (no operator), kube-state-metrics and the stub DCGM exporter of 12.12, unchanged, in p12-24-obs'
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' >/dev/null
kubectl label node "$NODE" nvidia.com/gpu.present=true >/dev/null
cat >prometheus.yml <<YAML
global: {scrape_interval: 5s, evaluation_interval: 5s}
rule_files: [/etc/prometheus/rules/*.yml]
scrape_configs:
  - job_name: train
    # The headless Service gives each rank an A record. The Pod name becomes a label, so `up` says which rank; the series carry their own rank label.
    dns_sd_configs: [{names: ['rank-0.train.$NS.svc.cluster.local', 'rank-1.train.$NS.svc.cluster.local', 'rank-2.train.$NS.svc.cluster.local'], type: A, port: 9100, refresh_interval: 5s}]
    relabel_configs:
      - {source_labels: [__meta_dns_name], regex: '(rank-[0-9]+)\..*', target_label: pod}
  - job_name: kube-state-metrics
    honor_labels: true
    static_configs: [{targets: ['kube-state-metrics:8080']}]
  - job_name: dcgm-exporter
    static_configs: [{targets: ['dcgm-exporter:9400']}]
    # The stub carries no Pod; a real exporter adds these labels itself (12.8 does the same).
    metric_relabel_configs:
      - {source_labels: [gpu], regex: "0", target_label: namespace, replacement: $NS}
      - {source_labels: [gpu], regex: "0", target_label: pod, replacement: gpu-busy}
      - {source_labels: [gpu], regex: "1", target_label: namespace, replacement: $NS}
      - {source_labels: [gpu], regex: "1", target_label: pod, replacement: idle-notebook}
YAML
cat >monitoring.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus, namespace: $OBS}
automountServiceAccountToken: false   # static and DNS discovery need no API access
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: kube-state-metrics, namespace: $OBS}
automountServiceAccountToken: true    # it lists objects through the API
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-24-kube-state-metrics}
rules:
  - {apiGroups: [""], resources: [namespaces, nodes, pods], verbs: [list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-24-kube-state-metrics}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-24-kube-state-metrics}
subjects: [{kind: ServiceAccount, name: kube-state-metrics, namespace: $OBS}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus-server, namespace: $OBS}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  template:
    metadata:
      labels:
        app.kubernetes.io/name: prometheus
        app.kubernetes.io/component: metrics-scraper   # the stub exporter admits this label only
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: prometheus
          image: $PROM_IMAGE
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=2h", "--web.listen-address=:9090"]
          ports: [{name: web, containerPort: 9090}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 384Mi}}
          volumeMounts: [{name: config, mountPath: /etc/prometheus}, {name: rules, mountPath: /etc/prometheus/rules}, {name: data, mountPath: /prometheus}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: config, configMap: {name: prometheus-config}}, {name: rules, configMap: {name: prometheus-rules}}, {name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: prometheus-server, namespace: $OBS}
spec: {selector: {app.kubernetes.io/name: prometheus}, ports: [{name: web, port: 9090, targetPort: web}]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: kube-state-metrics, namespace: $OBS}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}
  template:
    metadata: {labels: {app.kubernetes.io/name: kube-state-metrics}}
    spec:
      serviceAccountName: kube-state-metrics
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: kube-state-metrics
          image: $KSM_IMAGE
          args: ["--resources=namespaces,nodes,pods"]
          ports: [{containerPort: 8080}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 10m, memory: 48Mi}, limits: {memory: 192Mi}}
---
apiVersion: v1
kind: Service
metadata: {name: kube-state-metrics, namespace: $OBS}
spec: {selector: {app.kubernetes.io/name: kube-state-metrics}, ports: [{port: 8080}]}
YAML
run <<'CMD'
kubectl -n "$OBS" create configmap prometheus-config --from-file=prometheus.yml
kubectl -n "$OBS" create configmap prometheus-rules --from-file=training-alerts.rules.yml --from-file=gpu-efficiency.rules.yml
kubectl apply -f monitoring.yaml | sed 's/ created//' | wc -l
kubectl -n "$OBS" apply -f "$STUB" | sed 's/ created//'
kubectl -n "$OBS" rollout status deployment/prometheus-server deployment/kube-state-metrics daemonset/dcgm-exporter-stub --timeout=300s
CMD
kubectl -n $OBS port-forward svc/prometheus-server 19091:9090 >/dev/null 2>&1 &
PF=$!
wait_until 60 prom_up

echo '## step 8: three ranks start; one Prometheus scrapes all of them, and nothing alerts while the job is healthy'
for r in 0 1 2; do rank_pod $r; done > ranks.yaml
run <<'CMD'
kubectl apply -f ranks.yaml | sed 's/ created//'
kubectl -n "$NS" wait --for=condition=Ready pod -l app=train --timeout=240s
CMD
wait_until 300 steps_over 400
echo "waiting 75 s so every 30 s window holds healthy data and the step-time reference exists"; sleep 75; echo
kubectl -n $NS exec rank-1 -- python -B -c 'import urllib.request as u; print(u.urlopen("http://localhost:9100/metrics").read().decode(), end="")' > scrape.txt
run <<'CMD'
grep -c '^train_' scrape.txt
grep -E '^train_(steps_total|samples_total|phase_seconds_total|world_size|checkpoint_interval_seconds|step_seconds_(count|bucket\{rank="1",le="(0.1|0.15|\+Inf)"\}))' scrape.txt
promtool check metrics < scrape.txt 2>&1; echo "promtool check metrics: exit=$?"
pq 'count(up{job="train"} == 1)' '"ranks scraped: " + .data.result[0].value[1]'
curl -sS http://127.0.0.1:19091/api/v1/rules | jq -r '.data.groups[] | "rule group \(.name): \(.rules | length) rules"'
CMD
run <<'CMD'
kubectl -n "$NS" get pods -o wide | awk '{print $1, $2, $3, $5}' | column -t
pq 'up{job="train"}' '.data.result | sort_by(.metric.pod)[] | "up{pod=\(.metric.pod), instance=\(.metric.instance)} \(.value[1])"' | sed -E 's/instance=[0-9.]+:/instance=<pod ip>:/'
kubectl -n "$NS" logs rank-0 | head -n 2
CMD
run <<'CMD'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "median step time, seconds:"; pq 'histogram_quantile(0.5, sum by (le) (rate(train_step_seconds_bucket[30s])))' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "training goodput (against the healthy step time) and the stand-in MFU:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "age of the newest checkpoint, seconds:"; pq 'time() - max(train_checkpoint_last_success_timestamp_seconds)' '.data.result[0].value[1] | tonumber | round'
echo "alerts firing: $(firing)"
CMD
check "the three ranks are scraped" three_scraped

echo '## step 8, continued (deliberate): a Pod outside the training group tries a rank'"'"'s metrics port'
outsider_pod > outsider.yaml
run <<'CMD'
kubectl apply -f outsider.yaml | sed 's/ created//'
CMD
wait_until 180 outsider_done
run <<'CMD'
kubectl -n "$NS" logs outsider
CMD
check "a Pod outside the training group cannot open a rank's metrics port" logged outsider "rank-0 metrics port: TimeoutError"
check "the same Pod does reach the API server, so its own network works" logged outsider "API server: connected"
kubectl -n $NS delete pod outsider --wait=false >/dev/null 2>&1

echo '## step 9: two Pods ask for a GPU (the node advertises two it does not have); the stub says one of them is idle from now on'
{ gpu_pod gpu-busy; gpu_pod idle-notebook; } > gpupods.yaml
kubectl apply -f gpupods.yaml >/dev/null
kubectl -n $NS wait --for=condition=Ready pod/gpu-busy pod/idle-notebook --timeout=120s >/dev/null 2>&1
wait_until 90 gpu_requests_seen
IDLE_T=$SECONDS
watch_alert GPUAllocatedIdle 480 $IDLE_T "the ConfigMap edit" idle-fired.txt
kubectl -n $OBS get configmap dcgm-exporter-stub -o json | python3 -I -c 'import json,re,sys; d=json.load(sys.stdin); d["data"]["metrics.txt"]=re.sub(r"(DCGM_FI_DEV_GPU_UTIL_RATIO\{gpu=\"1\"[^\n]*\}) 0\.35", r"\1 0.01", d["data"]["metrics.txt"]); json.dump(d, sys.stdout)' | kubectl replace -f - >/dev/null
run <<'CMD'
kubectl -n "$NS" get pods -l app=gpu-holder -o custom-columns=NAME:.metadata.name,GPU:.spec.containers[0].resources.limits.nvidia\\.com/gpu
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu"}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1]) \(.metric.resource)"' | sort
CMD
echo "the kubelet refreshes the stub's mounted ConfigMap within about a minute and the rule averages two minutes, so the alert is read in step 13; a background poller times it from the edit"; echo

echo '## step 10: a slow node: rank 1 loses three quarters of its CPU, in place (no restart); the others wait for it'
FAULT_T=$SECONDS
run <<'CMD'
kubectl -n "$NS" patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"125m"},"limits":{"cpu":"250m"}}}]}}' | sed 's/ patched//'
kubectl -n "$NS" get pod rank-1 -o jsonpath='cpu limit {.spec.containers[0].resources.limits.cpu}, restarts {.status.containerStatuses[0].restartCount}{"\n"}'
CMD
until_fires TrainStraggler 240
sleep 20
run <<'CMD'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "training goodput, MFU:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "alerts firing: $(firing)"
CMD
check "TrainStraggler names rank 1 only" labels_are TrainStraggler rank 1
kubectl -n $NS patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"1"}}}]}}' >/dev/null
wait_until 240 all_clear TrainStraggler TrainGoodputLow
echo "the CPU limit is back; alerts firing: $(firing)"; echo

echo '## step 11: a slow network: tc netem on rank 2'"'"'s host-side veth, run from inside the kind node container'
V=$(veth_of rank-2)
export V
FAULT_T=$SECONDS
run <<'CMD'
echo "rank 2's eth0 peers with index $(kubectl -n "$NS" exec rank-2 -- cat /sys/class/net/eth0/iflink); on the node that is $V"
docker exec "$NODE" tc qdisc add dev "$V" root netem delay 25ms
docker exec "$NODE" tc qdisc show dev "$V"
kubectl -n "$NS" get pod rank-2 -o jsonpath='capabilities added: {.spec.containers[0].securityContext.capabilities.add}{"\n"}'
CMD
until_fires TrainCommunicationBound 240
sleep 20
run <<'CMD'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "alerts firing: $(firing)"
CMD
check "TrainStraggler stays quiet while the network is slow" all_clear TrainStraggler
docker exec $NODE tc qdisc del dev "$V" root
wait_until 240 all_clear TrainCommunicationBound TrainGoodputLow
echo "the delay is removed; alerts firing: $(firing)"; echo

echo '## step 12: a starved loader: every rank'"'"'s data phase takes 0.2 s longer (a control file on the checkpoint volume)'
FAULT_T=$SECONDS
run <<'CMD'
kubectl -n "$NS" exec rank-0 -- sh -c 'echo "{\"data_delay_s\": 0.2}" > /ckpt/control.json; cat /ckpt/control.json'
CMD
until_fires TrainInputBound 240
sleep 20
run <<'CMD'
echo "share of the step in each phase:"; byrank 'job_rank_phase:train_phase_share:ratio{phase="data"}'
echo "compute seconds per step:"; byrank 'job_rank:train_compute_seconds_per_step:ratio'
echo "stand-in MFU:"; pq 'job:train_mfu:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "alerts firing: $(firing)"
CMD
kubectl -n $NS exec rank-0 -- rm -f /ckpt/control.json >/dev/null 2>&1
wait_until 240 all_clear TrainInputBound TrainGoodputLow
echo "the delay is removed; alerts firing: $(firing)"; echo

echo '## step 13: the allocated-but-idle GPU: the stub reports 1 percent on the GPU of idle-notebook, 92 percent on the other'
echo "step 13 starts $((SECONDS-IDLE_T)) s after the edit of the stub's ConfigMap"
wait_until 480 watch_done idle-fired.txt
cat idle-fired.txt
run <<'CMD'
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO' '.data.result | sort_by(.metric.gpu)[] | "gpu \(.metric.gpu) held by \(.metric.namespace)/\(.metric.pod): \(.value[1])"'
pq 'ALERTS{alertname="GPUAllocatedIdle"}' '.data.result[] | "\(.metric.alertname) \(.metric.alertstate) gpu=\(.metric.gpu) pod=\(.metric.namespace)/\(.metric.pod)"'
CMD
check "GPUAllocatedIdle fires for idle-notebook only" labels_are GPUAllocatedIdle pod idle-notebook
echo "the reclaim action, by hand: delete the Pod that holds the idle GPU (a culler or a quota would do this); the stub still reports the GPU idle, but no Pod asks for it now"
kubectl -n $NS delete pod idle-notebook --wait=false >/dev/null 2>&1
T1=$SECONDS; wait_until 120 all_clear GPUAllocatedIdle
run <<'CMD'
echo "GPUAllocatedIdle cleared $((SECONDS-T1)) s after the Pod was deleted; alerts firing: $(firing)"
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO{gpu="1"}' '.data.result[] | "gpu \(.metric.gpu) still reports \(.value[1]), held by \(.metric.pod)"'
CMD

echo '## step 14: the footprint, with every pod running (before the hang)'
run <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure on this host (Linux only)"
docker exec "$NODE" sh -c 'cat /sys/fs/cgroup/memory.peak' | awk '{printf "the node container peak: %.0f MiB\n", $1/1048576}'
docker exec "$NODE" awk '$1 == "anon" || $1 == "file" || $1 == "kernel" {printf "the node container now: %s %.0f MiB\n", $1, $2/1048576}' /sys/fs/cgroup/memory.stat
docker exec "$NODE" crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-24-")) | {n: (.attributes.labels["io.kubernetes.pod.name"] | sub("-[0-9a-f]{9,10}-[a-z0-9]{5}$"; "") | sub("-[a-z0-9]{5}$"; "")), m: (.memory.workingSetBytes.value | tonumber)}] | (sort_by(.n)[] | "\(.n): \(.m / 1048576 | round) MiB working set"), "the lab pods together: \(map(.m) | add / 1048576 | round) MiB"'
CMD
echo '## step 15: a hang: SIGSTOP on rank 1; the step counter stops on every rank, the alerts fire, and the gloo timeout ends the job'
FAULT_T=$SECONDS
run <<'CMD'
kubectl -n "$NS" exec rank-1 -- sh -c 'kill -STOP $(cat /tmp/worker.pid); grep State /proc/$(cat /tmp/worker.pid)/status'
CMD
for a in TrainNoProgress TrainRankScrapeFailing TrainCheckpointStale TrainJobGone; do watch_alert $a 400 $FAULT_T "the stop" "fired-$a.txt"; done
wait_until 240 watch_done fired-TrainNoProgress.txt fired-TrainRankScrapeFailing.txt fired-TrainCheckpointStale.txt
echo "each alert is timed by its own poller, started at the stop:"
cat fired-TrainNoProgress.txt fired-TrainRankScrapeFailing.txt fired-TrainCheckpointStale.txt
run <<'CMD'
echo "steps per second:"; byrank 'sum by (rank) (rate(train_steps_total[30s]))'
echo "training goodput:"; pq 'job:train_goodput:ratio' '.data.result[0].value[1] | tonumber * 1000 | round / 1000'
echo "age of the newest checkpoint, seconds:"; pq 'time() - max(train_checkpoint_last_success_timestamp_seconds)' '.data.result[0].value[1] | tonumber | round'
echo "alerts firing: $(firing)"
CMD
echo "the stop was $((SECONDS-FAULT_T)) s ago; the gloo timeout is 150 s, so the other ranks give up soon"
wait_until 240 pod_phase_is rank-0 Failed
run <<'CMD'
kubectl -n "$NS" get pods -l app=train -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,EXIT:.status.containerStatuses[0].state.terminated.exitCode
kubectl -n "$NS" logs rank-0 | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#'
kubectl -n "$NS" logs rank-2 | tail -n 1 | sed -E 's/^t=[0-9.]+ //; s#\[[^]]*/gloo/#[gloo/#'
CMD
wait_until 240 watch_done fired-TrainJobGone.txt
cat fired-TrainJobGone.txt
run <<'CMD'
echo "alerts firing: $(firing)"
CMD
check "TrainJobGone fires once no rank reports, though TrainRankMissing and TrainNoProgress cannot" alert_firing TrainJobGone
check "the gloo timeout ended the job on the ranks that were not stopped" logged rank-0 "Timed out waiting"

echo "failed checks: $FAILS"
echo '## done'
