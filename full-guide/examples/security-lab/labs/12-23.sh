#!/usr/bin/env bash
# Chapter 12.23: Ray on Kubernetes with KubeRay v1.8.0 and Kueue v0.21.1. Tier A (kind), CPU only.
#
# What it shows. On a kind cluster of its own (one control plane, two workers) it installs KubeRay
# and Kueue, each in a restricted namespace, then: (1) reads the operator's RBAC before the install
# and installs it scoped to one namespace; (2) runs a RayCluster with the Ray autoscaler (v2) inside a
# Kueue quota: workers added by Ray, a third worker held back by Kueue, and Ray placement groups
# (PACK, STRICT_PACK, STRICT_SPREAD) against that gang admission; (3) checks the dashboard and job API
# from three places (another namespace, a client Pod, a group member) and kills the head with no GCS
# fault tolerance; (4) admits a RayJob through Kueue and preempts it with a higher-priority one;
# (5) runs Ray Train on two CPU workers (torch, gloo) with token authentication, kills a worker, and
# shows the run resume from its checkpoint; (6) runs a RayService with GCS fault tolerance on an
# external Redis, kills its head under a request loop, and rolls a config change to a new cluster.
#
# What it creates. One kind cluster, p12-23-ray, whose name is checked first (the script refuses to
# run if it exists) and which it deletes on exit; the kubectl context must start with kind-. The
# namespaces are p12-23-kuberay, p12-23-kueue, p12-23-ray, p12-23-redis and p12-23-probe, all
# labelled restricted. Every workload carries the section 1 baseline; third-party images are pinned
# by digest. The torch and Ray image is built on the host from the Ray image (pinned by digest) and
# the 12.12 hash-pinned torch requirements, then loaded into the two worker nodes. Nothing here
# reaches a cloud account. There is no GPU: every Ray Pod is CPU only.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and a runner's disk is
# slow, so the fsync is skipped. Never set it on a cluster whose data you need. The Pod Security
# default is the one of examples/security-lab/kind/. The script needs a local Docker engine (it builds
# an image and loads it into the nodes) and refuses a remote one.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked against the SHA-256
# the project publishes. The KubeRay and Kueue charts are release assets, checked against pinned
# SHA-256 values before they are installed. The steps that fail on purpose are labelled "deliberate".
set +e

# Read commands from stdin, one per line: print each exactly as it runs, then run it.
run() { local line; while IFS= read -r line; do printf '$ %s\n' "$line"; eval "$line" 2>&1; done; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
ind() { sed "s/^/$(printf '%*s' "$1" '')/"; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 KUEUE_V=0.21.1 KUBERAY_V=1.8.0 RAY_V=2.61.0
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
KUBERAY_CHART_SHA=5a52af6c4781fb2e85404cda7c88c759a7dfd3697fa1246e59a46768f17da29f
KUBERAY_TAG='v1.8.0@sha256:3c3fa129852bdf8801e885189c0561d8848e73be5745f2204a49760216d42a58' # index digest of v1.8.0
RAY_BASE=rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
REDIS_IMG=redis:7.4.12-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
IMG=p12-23-ray-torch:2.61.0 # built here from RAY_BASE; the guide's own images use the tag the build produced
CLUSTER=p12-23-ray
NS=p12-23-ray KQ=p12-23-kueue KR=p12-23-kuberay RD=p12-23-redis PR=p12-23-probe
CP=$CLUSTER-control-plane W1=$CLUSTER-worker W2=$CLUSTER-worker2

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
REQS="$REPO/full-guide/examples/security-lab/labs/12-12-requirements.txt"
APPDIR="$REPO/full-guide/examples/security-lab/labs/12-23-app"
[ -f "$PSA" ] && [ -f "$REQS" ] && [ -d "$APPDIR" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
export KUBECONFIG="$work/kubeconfig"
CREATED= # set once the existence check passes: cleanup deletes only a cluster this run made
cleanup() {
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
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with
# the checksum the project publishes. PUBLISHED is a checksum file's URL, or - when the project publishes
# none for this file; then the pin is the only check. A mismatch removes the file and stops the caller.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

ns_yaml() { # NAME: a restricted namespace
cat <<YAML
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
YAML
}

# ---- the Ray Pod template, with the section 1 baseline -----------------------------------------------
# Globals read by cluster_spec: AS (1: autoscaler v2 and the Kueue elastic settings), WMIN, WMAX,
# FT (1: GCS fault tolerance on the Redis of p12-23-redis), TOKEN (1: token authentication), PVC (1: the
# checkpoint volume), APPV (the APP_VERSION the Serve app reports).
ray_tpl() { # head | worker
  local mem_req=768Mi mem_lim=1536Mi ports='' mounts='{name: tmp, mountPath: /tmp}' vols='{name: tmp, emptyDir: {}}' am=false why=''
  [ "$1" = head ] && [ "$AS" = 1 ] && am=true why=' # the autoscaler sidecar needs the API; KubeRay gives it a dedicated ServiceAccount'
  if [ "$1" = head ]; then
    mem_req=1Gi mem_lim=3Gi
    ports='ports: [{containerPort: 6379, name: gcs-server}, {containerPort: 8265, name: dashboard}, {containerPort: 10001, name: client}, {containerPort: 8000, name: serve}]'
  fi
  [ "$PVC" = 1 ] && mounts="$mounts, {name: ckpt, mountPath: /ckpt}" && vols="$vols, {name: ckpt, persistentVolumeClaim: {claimName: ray-ckpt}}"
cat <<YAML
metadata:
  labels: {ml.bookstore/ray: "true"}
spec:
  automountServiceAccountToken: $am$why
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: ray-$1
      image: $IMG
      imagePullPolicy: IfNotPresent
      env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "$APPV"}]
      $ports
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 500m, memory: $mem_req}, limits: {memory: $mem_lim}}
      volumeMounts: [$mounts]
  volumes: [$vols]
YAML
}
autoscaler_opts() {
cat <<YAML
enableInTreeAutoscaling: true
autoscalerOptions:
  version: v2
  upscalingMode: Default
  idleTimeoutSeconds: 30
  # The settings Kueue's RayCluster page recommends with a quota (Ray 2.60.0 or later, autoscaler v2).
  env: [{name: AUTOSCALER_MAX_CONCURRENT_LAUNCHES, value: "1024"}, {name: RAY_AUTOSCALER_PENDING_NODE_IDLE_TIMEOUT_S, value: "60"}, {name: HOME, value: /tmp}]
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, capabilities: {drop: [ALL]}, seccompProfile: {type: RuntimeDefault}}
  resources: {requests: {cpu: 100m, memory: 192Mi}, limits: {memory: 384Mi}}
YAML
}
cluster_spec() { _cluster_spec | sed "/^[[:space:]]*\$/d"; } # the body of a RayClusterSpec, at indent 0, without blank lines
_cluster_spec() {
cat <<YAML
rayVersion: "$RAY_V"
$( [ "$TOKEN" = 1 ] && printf 'authOptions: {mode: token, secretName: ray-token}\n' )
$( [ "$FT" = 1 ] && printf 'gcsFaultToleranceOptions:\n  redisAddress: redis.%s.svc:6379\n  redisPassword: {valueFrom: {secretKeyRef: {name: redis-password, key: password}}}\n' "$RD" )
$( [ "$AS" = 1 ] && autoscaler_opts )
headGroupSpec:
  rayStartParams: {num-cpus: "0", object-store-memory: "104857600"}
  template:
$(ray_tpl head | ind 4)
workerGroupSpecs:
  - groupName: workers
    replicas: $WMIN
    minReplicas: $WMIN
    maxReplicas: $WMAX
    rayStartParams: {num-cpus: "1", object-store-memory: "104857600"}
    template:
$(ray_tpl worker | ind 6)
YAML
}
defaults() { AS=0 WMIN=1 WMAX=1 FT=0 TOKEN=0 PVC=0 APPV=v1; }

# rayjob NAME PRIORITYCLASS ENTRYPOINT: a RayJob through the queue, head plus WMIN workers.
rayjob() {
cat <<YAML
apiVersion: ray.io/v1
kind: RayJob
metadata:
  name: $1
  namespace: $NS
  labels: {kueue.x-k8s.io/queue-name: ray, kueue.x-k8s.io/priority-class: $2}
spec:
  entrypoint: "$3"
  shutdownAfterJobFinishes: true # Kueue requires it: the quota is held for the cluster's life
  activeDeadlineSeconds: 1500
  submitterPodTemplate:
    metadata:
      labels: {ml.bookstore/ray: "true"}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ray-job-submitter # the name KubeRay expects
          image: $IMG
          imagePullPolicy: IfNotPresent
          env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 192Mi}, limits: {memory: 384Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  rayClusterSpec:
$(cluster_spec | ind 4)
YAML
}

# probe NAMESPACE NAME LABELS CODE [token]: a one-shot Pod in the Ray image that runs CODE, prints its output,
# and is deleted. LABELS is the inside of a YAML flow mapping. With "token" the Ray token Secret is in $TOKEN.
probe() {
  local tokenenv=''
  [ "$5" = token ] && tokenenv=', {name: RAY_AUTH_TOKEN, valueFrom: {secretKeyRef: {name: ray-token, key: auth_token}}}, {name: RAY_AUTH_MODE, value: token}'
cat >"probe-$2.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {$3}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $IMG
      imagePullPolicy: IfNotPresent
      command: [python, -c, "import os; exec(os.environ['CODE'])"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 20m, memory: 128Mi}, limits: {memory: 384Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
      env:
        - {name: HOME, value: /tmp}
        - {name: RAY_USAGE_STATS_ENABLED, value: "0"}
        - name: CODE
          value: |
$(printf '%s\n' "$4" | ind 12)
$( [ -n "$tokenenv" ] && printf '        - {name: RAY_AUTH_TOKEN, valueFrom: {secretKeyRef: {name: ray-token, key: auth_token}}}\n        - {name: RAY_AUTH_MODE, value: token}\n' )
  volumes: [{name: tmp, emptyDir: {}}]
YAML
  kubectl apply -f "probe-$2.yaml" >/dev/null || return 1
  wait_until 120 eval "case \$(kubectl -n $1 get pod $2 -o jsonpath='{.status.phase}') in Succeeded|Failed) true ;; *) false ;; esac"
  kubectl -n "$1" logs "$2" 2>&1 | tail -8
  kubectl -n "$1" delete pod "$2" --wait=false >/dev/null 2>&1
}
HTTP_CODE='import urllib.request, urllib.error, os
try:
    r = urllib.request.urlopen(os.environ.get("URL"), timeout=5)
    print("HTTP", r.status)
except urllib.error.HTTPError as e:
    print("HTTP", e.code, e.reason)
except Exception as e:
    print("no answer:", type(e).__name__)'

# podmem CLUSTER: memory.current and memory.peak of every container of every Pod of a Ray cluster, in MiB.
podmem() {
  local p c
  for p in $(kubectl -n $NS get pods -l ray.io/cluster=$1 -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null); do
    for c in $(kubectl -n $NS get pod $p -o jsonpath='{.spec.containers[*].name}'); do
      kubectl -n $NS exec $p -c $c -- sh -c 'echo $(( $(cat /sys/fs/cgroup/memory.current) / 1048576 )) $(( $(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 ))' 2>/dev/null \
        | awk -v n="$p/$c" '{printf "%-62s current %5d MiB  peak %5d MiB\n", n, $1, $2}'
    done
  done
}
# snap LABEL: what the nodes and the host hold now.
snap() {
  echo "-- footprint: $1"
  docker stats --no-stream --format '{{.Name}}  {{.MemUsage}}  cpu {{.CPUPerc}}' $CP $W1 $W2
  [ -r /proc/pressure/memory ] && { printf 'psi '; head -1 /proc/pressure/memory; }
  echo
}
head_of() { kubectl -n $NS get pod -l ray.io/cluster=$1,ray.io/node-type=head -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
rc_ready() { [ "$(kubectl -n $NS get raycluster $1 -o jsonpath='{.status.state}' 2>/dev/null)" = ready ]; }
workers_of() { kubectl -n $NS get pod -l ray.io/cluster=$1,ray.io/node-type=worker --no-headers 2>/dev/null | awk '{print $1":"$3}' | tr '\n' ' '; }

# ---- the files baked into the image are in labs/12-23-app: a Serve app and small Ray drivers ------------
mkdir -p img
cp "$REQS" img/requirements.txt && cp -R "$APPDIR" img/app
cat >img/Dockerfile <<DOCKER
FROM $RAY_BASE
COPY --chown=1000:100 requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, ray; print('torch', torch.__version__, 'ray', ray.__version__)" && (pip check | head -5; true)
COPY --chown=1000:100 app/ /opt/app/
DOCKER

kind_cfg() {
cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $PSA, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
  - {role: worker, image: $NODE_IMAGE}
  - {role: worker, image: $NODE_IMAGE}
YAML
}

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
# The charts are release assets, each checked against its pinned SHA-256 before it is installed.
curl -fsSL -o "kueue-$KUEUE_V.tgz" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz"
if [ "$(sha256_of kueue-$KUEUE_V.tgz)" = "$KUEUE_CHART_SHA" ]; then echo "kueue chart $KUEUE_V: sha256 ${KUEUE_CHART_SHA:0:16}... matches the pin"
else echo "kueue chart: CHECKSUM MISMATCH"; rm -f "kueue-$KUEUE_V.tgz"; exit 2; fi
curl -fsSL -o "kuberay-operator-$KUBERAY_V.tgz" "https://github.com/ray-project/kuberay-helm/releases/download/kuberay-operator-$KUBERAY_V/kuberay-operator-$KUBERAY_V.tgz"
if [ "$(sha256_of kuberay-operator-$KUBERAY_V.tgz)" = "$KUBERAY_CHART_SHA" ]; then echo "kuberay-operator chart $KUBERAY_V: sha256 ${KUBERAY_CHART_SHA:0:16}... matches the pin"
else echo "kuberay-operator chart: CHECKSUM MISMATCH"; rm -f "kuberay-operator-$KUBERAY_V.tgz"; exit 2; fi
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" && { echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; }
CREATED=1
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## step 2: a kind cluster of its own: one control plane, two workers, etcd without fsync'
kind_cfg >kind.yaml
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >create.log 2>&1 || { tail -8 create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
echo "the cluster was ready after $((SECONDS-t0)) seconds"
run <<'CMD'
kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
CMD

echo '## step 3: the Ray image: pulled by digest, torch added from the 12.12 hash-pinned requirements, loaded into the workers'
docker system df | head -2
if docker image inspect "$RAY_BASE" >/dev/null 2>&1; then BASE_HAD=1; else BASE_HAD=0; fi # remove the base image later only if this run pulled it
t0=$SECONDS
docker pull -q "$RAY_BASE" >/dev/null 2>&1 || { echo "the Ray image did not pull"; exit 1; }
if [ "$BASE_HAD" = 0 ]; then
  echo "docker pull of the Ray image took $((SECONDS-t0)) seconds on this host (no registry mirror, cold cache)"
else
  echo "the Ray image was already on this host; the pull took $((SECONDS-t0)) seconds and the image is left in place"
fi
t0=$SECONDS
docker build --progress=plain -t "$IMG" img >build.log 2>&1 || { tail -20 build.log; exit 1; }
grep -E "^#[0-9]+ [0-9.]+ (torch |WARNING|ERROR|ray |[a-z.-]+ [0-9].* has requirement)" build.log | sed 's/^#[0-9]* [0-9.]* //' | head -8
echo "docker build took $((SECONDS-t0)) seconds"
printf 'as docker reports them: the base image %s MiB, the built image %s MiB (the registry manifest of the base sums to 861 MiB of compressed layers for linux/amd64)\n' "$(docker image inspect "$RAY_BASE" --format '{{.Size}}' | awk '{printf "%d", $1/1048576}')" "$(docker image inspect "$IMG" --format '{{.Size}}' | awk '{printf "%d", $1/1048576}')"
nodesz() { docker exec "$W1" du -sm /var/lib/containerd 2>/dev/null | cut -f1; }
n0=$(nodesz)
t0=$SECONDS
kind load docker-image "$IMG" --name "$CLUSTER" --nodes "$W1,$W2" >load.log 2>&1 || { tail -5 load.log; exit 1; }
echo "kind load into the two workers took $((SECONDS-t0)) seconds; the image takes $(( $(nodesz) - n0 )) MiB unpacked in one worker's containerd store"
[ "$BASE_HAD" = 0 ] && docker rmi "$RAY_BASE" >/dev/null 2>&1
run <<'CMD'
docker exec p12-23-ray-worker crictl images | grep -E 'IMAGE|p12-23-ray-torch'
docker system df | head -2
CMD

echo '## step 4: the namespaces, each labelled restricted before anything is installed in it'
for n in $KR $KQ $NS $RD $PR; do ns_yaml $n | kubectl apply -f - >/dev/null; done
run <<'CMD'
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\\.kubernetes\\.io/enforce --no-headers | grep p12-23
CMD

echo '## step 5: KubeRay v1.8.0: the operator RBAC read before the install, then the install scoped to one namespace'
cat <<'EOF'
# The default install: what the chart would grant.
EOF
run <<'CMD'
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay | grep -E '^kind: (ClusterRole|ClusterRoleBinding|Role|RoleBinding)$' | sort | uniq -c
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay -s templates/role.yaml | grep -B2 -A8 '^  - secrets$' | grep -E 'kind|secrets|- (get|list|create|update|delete|watch)$' | tr '\n' ' '; echo
CMD
echo '# With singleNamespaceInstall and watchNamespace: Roles in the watched namespace instead of one ClusterRole.'
run <<'CMD'
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay --set singleNamespaceInstall=true --set 'watchNamespace={p12-23-ray}' | grep -E '^kind: (ClusterRole|ClusterRoleBinding|Role|RoleBinding)$' | sort | uniq -c
CMD
cat >kuberay-values.yaml <<YAML
image: {tag: "$KUBERAY_TAG"}
singleNamespaceInstall: true
watchNamespace: [$NS]
resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
YAML
helm upgrade --install kuberay-operator "kuberay-operator-$KUBERAY_V.tgz" -n $KR --wait --timeout 5m -f kuberay-values.yaml >helm-kuberay.log 2>&1; rc=$?
grep -E '^(NAME|NAMESPACE|STATUS|REVISION|Error)' helm-kuberay.log
[ $rc = 0 ] || { kubectl -n $KR get pods; kubectl -n $KR describe pods | tail -20; exit 1; }
run <<'CMD'
kubectl get crd | grep ray.io | awk '{print $1}'
kubectl get crd rayclusters.ray.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
kubectl -n p12-23-kuberay get deploy kuberay-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].args}{"\n"}'
kubectl -n p12-23-kuberay get pod -l app.kubernetes.io/name=kuberay-operator -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
CMD

echo '## step 6: Kueue v0.21.1 with the RayJob, RayCluster and RayService integrations, and a quota of 1700m CPU'
cat >kueue-values.yaml <<YAML
controllerManager:
  manager:
    image:
      tag: $KUEUE_TAG
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["ray.io/rayjob", "ray.io/raycluster", "ray.io/rayservice"]}
YAML
helm upgrade --install kueue "kueue-$KUEUE_V.tgz" -n $KQ --wait --timeout 5m -f kueue-values.yaml >helm-kueue.log 2>&1; rc=$?
grep -E '^(NAME|NAMESPACE|STATUS|REVISION|Error)' helm-kueue.log
[ $rc = 0 ] || { kubectl -n $KQ get pods; kubectl -n $KQ logs deploy/kueue-controller-manager --tail=15; exit 1; }
kubectl -n $KQ rollout status deploy/kueue-controller-manager --timeout=180s >/dev/null
printf 'apiVersion: kueue.x-k8s.io/v1beta2\nkind: ResourceFlavor\nmetadata: {name: p12-23-probe}\n' >probe.yaml
wait_until 120 eval "kubectl apply --dry-run=server -f probe.yaml" && echo "the Kueue webhooks answer"
cat >queues.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-23-default}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-23-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-23-high}
value: 1000
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-23-ray}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-23-default
          resources: [{name: cpu, nominalQuota: 1700m}, {name: memory, nominalQuota: 6Gi}]
  preemption: {withinClusterQueue: LowerPriority}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: ray, namespace: $NS}
spec: {clusterQueue: p12-23-ray}
YAML
run <<'CMD'
kubectl apply -f queues.yaml
kubectl -n p12-23-kueue get deploy kueue-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}'
CMD

echo '## step 7: a default-deny NetworkPolicy per namespace with explicit allows, and Redis with a password from a Secret'
APIIP=$(kubectl get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
cat >policies.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
# The group: Pods that carry ml.bookstore/ray. They reach each other on every port, the operator reaches the
# dashboard port only, a client reaches the Serve port only, and the head reaches Redis and the API server.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ray-group, namespace: $NS}
spec:
  podSelector: {matchLabels: {ml.bookstore/ray: "true"}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $KR}}, podSelector: {matchLabels: {app.kubernetes.io/name: kuberay-operator}}}]
      ports: [{port: 8265, protocol: TCP}]
    - from: [{podSelector: {matchLabels: {ml.bookstore/role: client}}}]
      ports: [{port: 8000, protocol: TCP}]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $RD}}, podSelector: {matchLabels: {app: redis}}}]
      ports: [{port: 6379, protocol: TCP}]
    - to: [{ipBlock: {cidr: $APIIP/32}}]
      ports: [{port: 6443, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: client, namespace: $NS}
spec:
  podSelector: {matchLabels: {ml.bookstore/role: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
      ports: [{port: 8000, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $RD}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ray-to-redis, namespace: $RD}
spec:
  podSelector: {matchLabels: {app: redis}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}, podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
      ports: [{port: 6379, protocol: TCP}]
YAML
RPW=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
kubectl -n $RD create secret generic redis-password --from-literal=password="$RPW" >/dev/null
kubectl -n $NS create secret generic redis-password --from-literal=password="$RPW" >/dev/null
kubectl -n $NS create secret generic ray-token --from-literal=auth_token="$(head -c 32 /dev/urandom | base64)" >/dev/null
unset RPW
cat >redis.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: redis, namespace: $RD}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: $RD}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata:
      labels: {app: redis}
    spec:
      serviceAccountName: redis
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          image: $REDIS_IMG
          args: [redis-server, --requirepass, "\$(REDIS_PASSWORD)", --save, "", --appendonly, "no", --dir, /data]
          env: [{name: REDIS_PASSWORD, valueFrom: {secretKeyRef: {name: redis-password, key: password}}}]
          ports: [{containerPort: 6379, name: redis}]
          readinessProbe: {tcpSocket: {port: redis}, periodSeconds: 5}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: redis, namespace: $RD}
spec:
  selector: {app: redis}
  ports: [{name: redis, port: 6379, targetPort: redis}]
YAML
run <<'CMD'
kubectl apply -f policies.yaml -f redis.yaml
kubectl -n p12-23-redis rollout status deploy/redis --timeout=120s
kubectl get networkpolicy -A --no-headers | grep p12-23 | awk '{print $1, $2}'
CMD

echo '## step 8: a RayCluster with the Ray autoscaler (v2) inside the quota; Kueue admits it as one Workload'
defaults; AS=1 WMIN=1 WMAX=3
{ cat <<YAML
apiVersion: ray.io/v1
kind: RayCluster
metadata:
  name: elastic
  namespace: $NS
  labels: {kueue.x-k8s.io/queue-name: ray}
  annotations: {kueue.x-k8s.io/elastic-job: "true"} # an elastic workload: Kueue admits each scale-up as a slice
spec:
YAML
cluster_spec | ind 2; } >elastic.yaml
run <<'CMD'
cat elastic.yaml
CMD
t0=$SECONDS
kubectl apply -f elastic.yaml
wait_until 360 rc_ready elastic && echo "the RayCluster was ready after $((SECONDS-t0)) seconds" || { echo "the RayCluster is not ready"; kubectl -n $NS get raycluster,pods; kubectl -n $NS describe raycluster elastic | tail -15; kubectl -n $NS get events --sort-by=.lastTimestamp | tail -8; }
H=$(head_of elastic)
run <<'CMD'
kubectl -n p12-23-ray get raycluster elastic
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.flavorsReservation[0].resources[*]}{.name}={.total} {end}{"\n"}'
kubectl -n p12-23-ray exec $H -c ray-head -- ray status
CMD
check "the RayCluster is admitted" eval "kubectl -n $NS get workload -o jsonpath='{.items[*].status.conditions[?(@.type==\"Admitted\")].status}' | grep -q True"
echo '-- memory of each Pod container, from its cgroup'
podmem elastic
echo

echo '## step 9: placement groups against gang admission: PACK, STRICT_PACK, and STRICT_SPREAD beyond the quota'
echo "# PACK is a soft preference. Two 1-CPU bundles on 1-CPU nodes: the autoscaler adds the second worker (the quota allows it) and PACK spreads."
run <<'CMD'
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/pg_demo.py PACK 2 120 0
CMD
echo "# STRICT_PACK is a hard rule: both bundles on one node. No node has 2 CPUs, so Ray never places it."
run <<'CMD'
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/pg_demo.py STRICT_PACK 2 20 0
CMD
echo "# STRICT_SPREAD of three bundles needs three workers. The quota holds the head and two workers, so Kueue holds the third slice."
kubectl -n $NS exec $H -c ray-head -- sh -c 'nohup python /opt/app/pg_demo.py STRICT_SPREAD 3 60 5 >/tmp/pg-spread.log 2>&1 &' >/dev/null 2>&1
gated() { kubectl -n $NS get pods -l ray.io/cluster=elastic --no-headers 2>/dev/null | grep -q SchedulingGated; }
wait_until 120 gated && echo "a worker Pod is SchedulingGated"
run <<'CMD'
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic,ray.io/node-type=worker --no-headers | awk '{print $1, $2, $3}'
kubectl -n p12-23-ray get workload -o jsonpath='{range .items[*]}{.metadata.name}{"  admitted="}{.status.conditions[?(@.type=="Admitted")].status}{"  "}{.status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}{end}' | cut -c1-230
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.flavorsReservation[0].resources[*]}{.name}={.total} {end}{"\n"}'
CMD
wait_until 120 eval "kubectl -n $NS exec $H -c ray-head -- grep -q 'placement group' /tmp/pg-spread.log"
run <<'CMD'
kubectl -n p12-23-ray exec $H -c ray-head -- cat /tmp/pg-spread.log
CMD
check "STRICT_SPREAD stayed pending under the quota" eval "kubectl -n $NS exec $H -c ray-head -- cat /tmp/pg-spread.log | grep -q 'state=PENDING'"
echo "# The demand is gone. Ray removes the idle worker after 30 s and the gated one after 60 s (the pending-node idle timeout)."
one_worker() { [ "$(kubectl -n $NS get pods -l ray.io/cluster=elastic,ray.io/node-type=worker --no-headers | grep -c ' 1/1 *Running')" = 1 ] && [ "$(kubectl -n $NS get pods -l ray.io/cluster=elastic,ray.io/node-type=worker --no-headers | wc -l)" = 1 ]; }
wait_until 300 one_worker && echo "back to one worker"
run <<'CMD'
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic --no-headers | awk '{print $1, $2, $3}'
CMD
snap "elastic cluster: two workers have run, the third was held back"

echo '## step 10: the dashboard and job API, from another namespace, from a client Pod and from a group member (no token on this cluster)'
echo "# From another namespace: the default-deny policy drops it."
export URLX="http://elastic-head-svc.$NS.svc:8265/api/version"
probe $PR other-ns '' "$(printf 'import os\nos.environ["URL"] = "%s"\n%s' "$URLX" "$HTTP_CODE")"
echo "# From a client Pod in the Ray namespace: it may reach the Serve port only."
probe $NS client-pod 'ml.bookstore/role: client' "$(printf 'import os\nos.environ["URL"] = "%s"\n%s' "$URLX" "$HTTP_CODE")"
echo "# From a Pod that carries the group label (deliberate: this is what the label grants). KubeRay 1.8.0 sets RAY_AUTH_MODE=disabled when authOptions is unset, so the job API answers and runs a job."
probe $NS group-member 'ml.bookstore/ray: "true"' "$(printf 'import os, re, subprocess\nos.environ["URL"] = "%s"\n%s\nos.environ["RAY_AUTH_MODE"] = "disabled"\nr = subprocess.run(["ray", "job", "submit", "--no-wait", "--address", "http://elastic-head-svc.%s.svc:8265", "--", "echo", "ran-by-an-unauthenticated-client"], capture_output=True, text=True)\nprint("job API:", "accepted a job" if "submitted successfully" in r.stdout + r.stderr else "refused")' "$URLX" "$HTTP_CODE" "$NS")"

echo '## step 11: the head killed on a cluster with no GCS fault tolerance'
run <<'CMD'
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/actor_demo.py create
CMD
before=$(workers_of elastic)
t0=$SECONDS
kubectl -n $NS delete pod $H --wait=false >/dev/null
sleep 5
newhead() { local h; h=$(head_of elastic); [ -n "$h" ] && [ "$h" != "$H" ] && kubectl -n $NS get pod $h -o jsonpath='{.status.containerStatuses[*].ready}' | grep -q true; }
wait_until 240 newhead && echo "a new head Pod was ready after $((SECONDS-t0)) seconds"
wait_until 240 rc_ready elastic
sleep 45
H2=$(head_of elastic)
echo "head before: $H"; echo "head after:  $H2"
echo "workers before: $before"; echo "workers after:  $(workers_of elastic)"
run <<'CMD'
kubectl -n p12-23-ray exec $H2 -c ray-head -- python /opt/app/actor_demo.py look
CMD
check "the actor was lost with the head (no GCS fault tolerance)" eval "kubectl -n $NS exec $H2 -c ray-head -- python /opt/app/actor_demo.py look | grep -q 'is gone'"
kubectl -n $NS delete raycluster elastic --wait=true >/dev/null 2>&1
wait_until 120 eval "[ \$(kubectl -n $NS get pods --no-headers 2>/dev/null | wc -l) = 0 ]"

rjs() { kubectl -n $NS get rayjob $1 -o jsonpath='suspend={.spec.suspend} deployment={.status.jobDeploymentStatus} job={.status.jobStatus}' 2>/dev/null; }

echo '## step 12: a RayJob admitted through Kueue, then preempted by a higher-priority RayJob'
defaults; WMIN=1 WMAX=1
rayjob low-a p12-23-low "python /opt/app/jobs.py sleep 900" >low-a.yaml
rayjob high-b p12-23-high "python /opt/app/jobs.py quick" >high-b.yaml
t0=$SECONDS
run <<'CMD'
kubectl apply --dry-run=server -f low-a.yaml -o jsonpath='the webhook sets suspend={.spec.suspend} on creation{"\n"}'
kubectl apply -f low-a.yaml
CMD
wait_until 300 eval "[ \"\$(kubectl -n $NS get rayjob low-a -o jsonpath='{.status.jobStatus}')\" = RUNNING ]" && echo "low-a was RUNNING $((SECONDS-t0)) seconds after the apply"
run <<'CMD'
kubectl -n p12-23-ray get rayjob,raycluster,pods -o wide --no-headers | awk '{print $1, $2, $3, $4}'
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
kubectl -n p12-23-ray get workload -o jsonpath='{range .items[*]}{.metadata.name}{" PodSets: "}{.spec.podSets[*].name}{"\n"}{end}'
kubectl -n p12-23-ray logs job/low-a --tail=3
CMD
t0=$SECONDS
run <<'CMD'
kubectl apply -f high-b.yaml
CMD
wait_until 120 eval "[ \"\$(kubectl -n $NS get rayjob low-a -o jsonpath='{.spec.suspend}')\" = true ]" && echo "low-a was suspended $((SECONDS-t0)) seconds after high-b was applied"
run <<'CMD'
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status',EVICTED:'.status.conditions[?(@.type=="Evicted")].reason'
kubectl -n p12-23-ray get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | cut -c1-200
kubectl -n p12-23-ray get rayjob --no-headers -o custom-columns=NAME:.metadata.name,SUSPEND:.spec.suspend,DEPLOYMENT:.status.jobDeploymentStatus,JOB:.status.jobStatus
CMD
check "low-a was preempted" eval "[ \"\$(kubectl -n $NS get rayjob low-a -o jsonpath='{.spec.suspend}')\" = true ]"
wait_until 300 eval "[ \"\$(kubectl -n $NS get rayjob high-b -o jsonpath='{.status.jobStatus}')\" = SUCCEEDED ]" && echo "high-b SUCCEEDED $((SECONDS-t0)) seconds after it was applied"
wait_until 240 eval "[ \"\$(kubectl -n $NS get rayjob low-a -o jsonpath='{.spec.suspend}')\" = false ]" && echo "low-a was admitted again $((SECONDS-t0)) seconds after high-b was applied"
run <<'CMD'
kubectl -n p12-23-ray get rayjob --no-headers -o custom-columns=NAME:.metadata.name,SUSPEND:.spec.suspend,DEPLOYMENT:.status.jobDeploymentStatus,JOB:.status.jobStatus
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
CMD
kubectl -n $NS delete rayjob low-a high-b --wait=true >/dev/null 2>&1
wait_until 120 eval "[ \$(kubectl -n $NS get pods --no-headers 2>/dev/null | wc -l) = 0 ]"

echo '## step 13: Ray Train on two CPU workers (torch, gloo), token authentication on, a worker killed'
cat >pvc.yaml <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: ray-ckpt, namespace: $NS}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
YAML
defaults; TOKEN=1 PVC=1 WMIN=2 WMAX=2
rayjob train p12-23-low "python /opt/app/train.py" >train.yaml
run <<'CMD'
kubectl apply -f pvc.yaml
cat train.yaml
CMD
t0=$SECONDS
kubectl apply -f train.yaml
at_epoch() { kubectl -n $NS logs job/train 2>/dev/null | grep -q "TRAIN rank=0 epoch=$1 "; }
diag() { kubectl -n $NS get rayjob,raycluster,pods,workload --no-headers | cut -c1-150; kubectl -n $NS describe rayjob $1 | tail -12 | cut -c1-200; kubectl -n $NS logs job/$1 --tail=25 2>&1 | cut -c1-200; }
wait_until 300 at_epoch 4 && echo "epoch 4 was reached $((SECONDS-t0)) seconds after the apply" || diag train
RC=$(kubectl -n $NS get rayjob train -o jsonpath='{.status.rayClusterName}')
echo "-- the job API of this cluster, from a group member"
probe $NS tok-none 'ml.bookstore/ray: "true"' "$(printf 'import os\nos.environ["URL"] = "http://%s-head-svc.%s.svc:8265/api/version"\n%s' "$RC" "$NS" "$HTTP_CODE")"
probe $NS tok-yes 'ml.bookstore/ray: "true"' "$(printf 'import os, subprocess\nr = subprocess.run(["ray", "job", "list", "--address", "http://%s-head-svc.%s.svc:8265"], capture_output=True, text=True)\nprint("with the token, exit", r.returncode, [l[:90] for l in (r.stdout + r.stderr).splitlines() if "raysubmit" in l or "rror" in l][:2])' "$RC" "$NS")" token
echo "-- memory of each Pod container while training"
podmem "$RC"
snap "Ray Train: head, two workers, a submitter"
WK=$(kubectl -n $NS get pod -l ray.io/cluster=$RC,ray.io/node-type=worker -o jsonpath='{.items[0].metadata.name}')
echo "-- deleting worker $WK with no grace period (deliberate: the worker dies mid-run)"
t0=$SECONDS
run <<'CMD'
kubectl -n p12-23-ray delete pod $WK --grace-period=0 --force
CMD
wait_until 420 eval "case \$(kubectl -n $NS get rayjob train -o jsonpath='{.status.jobStatus}') in SUCCEEDED|FAILED|STOPPED) true ;; *) false ;; esac"
echo "the run ended $((SECONDS-t0)) seconds after the kill: $(rjs train)"
run <<'CMD'
kubectl -n p12-23-ray logs job/train | grep -E 'TRAIN rank=0 epoch=|start_epoch|TRAIN finished|FailurePolicy|Attempting|Started training|Graceful shutdown' | sed 's/^([A-Za-z]* pid=[0-9]*, ip=[0-9.]*) //' | uniq | cut -c1-200
CMD
check "Ray Train finished after the kill" eval "[ \"\$(kubectl -n $NS get rayjob train -o jsonpath='{.status.jobStatus}')\" = SUCCEEDED ]"
check "the restarted workers resumed from a checkpoint" eval "kubectl -n $NS logs job/train | grep -q 'resumed=True'"
kubectl -n $NS delete rayjob train --wait=true >/dev/null 2>&1
kubectl -n $NS delete pvc ray-ckpt --wait=false >/dev/null 2>&1
wait_until 120 eval "[ \$(kubectl -n $NS get pods --no-headers 2>/dev/null | wc -l) = 0 ]"

echo '## step 14: a RayService with GCS fault tolerance on Redis: the head killed under a request loop, then a config change rolled to a new cluster'
svc_yaml() { # APP_VERSION
  defaults; FT=1 APPV=$1 WMIN=1 WMAX=1
cat <<YAML
apiVersion: ray.io/v1
kind: RayService
metadata: {name: hello, namespace: $NS}
spec:
  serveConfigV2: |
    applications:
      - name: hello
        import_path: serve_app:app
        route_prefix: /
  rayClusterConfig:
$(cluster_spec | ind 4)
YAML
}
svc_yaml v1 >hello-v1.yaml
svc_yaml v2 >hello-v2.yaml
cat >client.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: $NS, labels: {ml.bookstore/role: client}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: client
      image: $IMG
      imagePullPolicy: IfNotPresent
      command: [python, -c, "import os; exec(os.environ['CODE'])"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 20m, memory: 96Mi}, limits: {memory: 256Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
      env:
        - {name: HOME, value: /tmp}
        - name: CODE
          value: |
            import time, urllib.request
            while True:
                t = time.time()
                try:
                    v = urllib.request.urlopen("http://hello-serve-svc:8000/", timeout=2).read().decode()
                except Exception:
                    v = "ERR"
                print(f"{t:.1f} {v}", flush=True)
                time.sleep(0.1)
  volumes: [{name: tmp, emptyDir: {}}]
YAML
summarise() { # the request loop's log, by answer: how many, and when the first and the last came
  kubectl -n $NS logs client | awk 'NR==1{t0=$1} {n[$2]++; if(!($2 in f)) f[$2]=$1; l[$2]=$1} END{for(k in n) printf "answer %-4s %5d requests, first at +%ds, last at +%ds\n", k, n[k], f[k]-t0, l[k]-t0}' | sort
}
svc_ready() { [ "$(kubectl -n $NS get rayservice hello -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
t0=$SECONDS
run <<'CMD'
kubectl apply -f hello-v1.yaml
CMD
wait_until 420 svc_ready && echo "the RayService was Ready after $((SECONDS-t0)) seconds" || { kubectl -n $NS get rayservice,pods; kubectl -n $NS describe rayservice hello | tail -20; }
kubectl apply -f client.yaml >/dev/null
wait_until 60 eval "kubectl -n $NS logs client 2>/dev/null | grep -q ' v1'"
run <<'CMD'
kubectl -n p12-23-ray get rayservice,raycluster,pods -o wide --no-headers | awk '{print $1, $2, $3, $4}'
kubectl -n p12-23-redis exec deploy/redis -- sh -c 'REDISCLI_AUTH=$REDIS_PASSWORD redis-cli --scan | sed "s/^RAY[0-9a-f-]*@/RAY<cluster uid>@/" | sort | uniq -c'
CMD
echo "-- memory of each Pod container, RayService with one worker"
RC1=$(kubectl -n $NS get rayservice hello -o jsonpath='{.status.activeServiceStatus.rayClusterName}')
podmem "$RC1"
H=$(head_of "$RC1")
run <<'CMD'
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/actor_demo.py create
CMD
echo "-- deleting the head Pod $H (deliberate); the request loop keeps running"
sleep 10
t0=$SECONDS
kubectl -n $NS delete pod $H --wait=false >/dev/null
newhead2() { local h; h=$(head_of "$RC1"); [ -n "$h" ] && [ "$h" != "$H" ] && kubectl -n $NS get pod $h -o jsonpath='{.status.containerStatuses[*].ready}' | grep -q true; }
wait_until 300 newhead2 && echo "a new head Pod was ready after $((SECONDS-t0)) seconds"
sleep 20
H2=$(head_of "$RC1")
run <<'CMD'
kubectl -n p12-23-ray get pods -l ray.io/cluster=$RC1 --no-headers | awk '{print $1, $2, $3, $4}'
kubectl -n p12-23-ray exec $H2 -c ray-head -- python /opt/app/actor_demo.py look
CMD
check "the actor survived the head with GCS fault tolerance" eval "kubectl -n $NS exec $H2 -c ray-head -- python /opt/app/actor_demo.py look | grep -q 'still there'"
summarise
echo "# The request loop's log is cut here: a fresh loop for the upgrade."
kubectl -n $NS delete pod client --wait=true >/dev/null 2>&1; kubectl apply -f client.yaml >/dev/null
wait_until 60 eval "kubectl -n $NS logs client 2>/dev/null | grep -q ' v1'"
echo "-- the config change: the Pod template's APP_VERSION v1 to v2 (a change to rayClusterConfig, so a new RayCluster)"
t0=$SECONDS
run <<'CMD'
kubectl apply -f hello-v2.yaml
CMD
wait_until 120 eval "[ \$(kubectl -n $NS get raycluster --no-headers | wc -l) = 2 ]" && echo "a second RayCluster exists after $((SECONDS-t0)) seconds"
run <<'CMD'
kubectl -n p12-23-ray get rayservice hello -o jsonpath='active={.status.activeServiceStatus.rayClusterName} pending={.status.pendingServiceStatus.rayClusterName}{"\n"}'
CMD
snap "RayService during the upgrade: two RayClusters, each with a head and a worker"
upgraded() { [ "$(kubectl -n $NS get raycluster --no-headers | wc -l)" = 1 ] && [ "$(kubectl -n $NS get rayservice hello -o jsonpath='{.status.activeServiceStatus.rayClusterName}')" != "$RC1" ]; }
wait_until 420 upgraded && echo "the switch was done and the old cluster gone after $((SECONDS-t0)) seconds"
sleep 10
summarise
run <<'CMD'
kubectl -n p12-23-ray get raycluster --no-headers | awk '{print $1, $2}'
CMD
check "traffic moved to v2" eval "kubectl -n $NS logs client | tail -3 | grep -q v2"
kubectl -n $NS delete pod client --wait=false >/dev/null 2>&1
kubectl -n $NS delete rayservice hello --wait=true >/dev/null 2>&1
echo "-- KubeRay's Redis cleanup after the RayService is deleted"
sleep 30
run <<'CMD'
kubectl -n p12-23-ray get jobs --no-headers | awk '{print $1, $2}'
kubectl -n p12-23-redis exec deploy/redis -- sh -c 'REDISCLI_AUTH=$REDIS_PASSWORD redis-cli dbsize'
CMD

echo '## step 15: the footprint, and the checks'
snap "end of the run"
echo "checks failed: $FAILS"
echo "done"
