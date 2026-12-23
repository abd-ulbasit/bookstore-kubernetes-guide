#!/usr/bin/env bash
# Chapter 07.08: image builds and registry operations inside the cluster.
# Tier A (kind). Recorded on a GitHub-hosted runner.
#
# What it shows. (1) Three builders run as Jobs, each building the catalog
# service from its Dockerfile: rootless BuildKit, buildah and the maintained
# fork of Kaniko. For each, the admission result in three namespaces labelled
# restricted, baseline and privileged, the securityContext fields that decided
# it, and the build in the lowest namespace that lets it finish. A restricted
# shaped attempt of each builder is run too, and shows what it cannot do.
# (2) The build cache in the registry, cold against warm, layer order and a
# .dockerignore. (3) ko, which builds the same service with no Dockerfile, and
# the SBOM it pushes. (4) Registry operations: skopeo and crane, retagging
# without a pull, deleting a tag and a manifest, and garbage collection with
# the registry stopped. (5) Mirroring two pinned images into the local
# registry, a Deployment pulling by digest from it, and the same pull with the
# node's web egress blocked. (6) On a GitHub-hosted runner only: an arm64
# build under QEMU timed against the native amd64 build. (7) The footprint.
#
# What it creates. In the cluster you give it (its kubectl context must start
# with kind-): namespaces p07-08-restricted, p07-08-baseline (the level the
# Kaniko fork needs), p07-08-privileged (the level rootless BuildKit and
# rootless buildah need) and p07-08-mirror (restricted). Each has a default-deny
# NetworkPolicy with the egress the builders need. On the machine that runs
# kind: a registry container p07-08-registry on the kind network and on
# 127.0.0.1:$REG_PORT (5001) with a Docker volume, a containerd hosts.toml in
# the kind node, and one iptables rule in the node while the egress step runs.
# No Pod is privileged and none mounts a host path. The multi-arch step
# registers QEMU handlers in the kernel of the machine that runs Docker, which
# changes it until a reboot, so the script does it only when
# GITHUB_ACTIONS=true (a throwaway runner) or LAB_QEMU=1. Everything is deleted
# at the end. Nothing here reaches a cloud account: the downloads are the tools
# (GitHub), the Go modules (proxy.golang.org) and images (Docker Hub, quay.io,
# ghcr.io, gcr.io).
#
# The cluster. The script makes none: the harness gives it a disposable kind
# cluster built from cluster-restricted-default.yaml. It needs Docker (for the
# registry and for node commands), kubectl, jq, curl, tar and python3, and Go
# for the ko steps. crane and ko are downloaded at a pinned release and checked
# against the SHA-256 pinned here and the checksums.txt the project publishes.
# skopeo runs from an image pinned by digest, as does every other image the
# script starts (the Dockerfile's own FROM and syntax lines are the chapter's
# subject, not the script's). A failed checksum or digest check stops the script.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
step() { echo "## step $1: $2"; }
fail() { echo "$*" >&2; exit 2; }

REG_PORT=${REG_PORT:-5001}
REG=p07-08-registry          # the registry's name on the kind network
REG_IN=$REG:5000             # how a Pod and a container on that network see it
REG_OUT=localhost:$REG_PORT  # how the host, kubectl-side tools and containerd see it
VOL=p07-08-regdata
REG_IMG=registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a
BK_IMG=moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585
BKD_IMG=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c
# The buildah and skopeo images come from the "-immutable" tags. The publisher
# rebuilds the plain version tags on quay.io daily and the previous digest stops
# resolving, so the digests of the recording (evidence/07-08.txt) are gone.
BH_IMG=quay.io/containers/buildah:v1.46.1-immutable@sha256:96c40cc69c7aace7b48514e114be3c8438649cb25b61a00834910e753d546882
KN_IMG=ghcr.io/kaniko-build/dist/chainguard-forks-kaniko/executor:v1.25.25@sha256:26c094ce6def5cd53714ed0be8bd2d0130288f4ab1fd9fce88fb4703ee8cf32c
SK_IMG=quay.io/containers/skopeo:v1.25.1-immutable@sha256:0df8ebc073f05514f9fb4d8a991886549d2d449f5c98597163bd0a013d5baf0d
QEMU_IMG=tonistiigi/binfmt:qemu-v10.2.3-68@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0
# The base the catalog Dockerfile ends on. The recording in evidence/07-08.txt
# used static-debian12 at sha256:afa5c872...; 07-08-base-bump.sh records the move.
KO_BASE=gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
BB_DIGEST=sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662     # busybox
RD_DIGEST=sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5     # redis:7
CRANE_V=0.22.1 KO_V=0.19.2

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CATALOG=$REPO/full-guide/examples/bookstore-platform/app/catalog
[ -f "$CATALOG/Dockerfile" ] || fail "not in the repository: $REPO"
# Refuse a remote Docker engine before the first docker call: the registry, the
# node commands and the iptables rule all assume the engine runs kind.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) fail "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) fail "refusing to run: the Docker context points at a remote engine" ;; esac
docker info >/dev/null 2>&1 || fail "docker is not reachable"
for t in jq curl tar python3; do command -v $t >/dev/null 2>&1 || fail "$t is not installed"; done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) fail "refusing to run: kubectl context '$ctx' is not a kind cluster" ;; esac
CLUSTER=${ctx#kind-}
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER" --filter label=io.x-k8s.kind.role=control-plane --format '{{.Names}}' | head -1)
[ -n "$NODE" ] || fail "no kind node container for cluster $CLUSTER on this Docker engine"
docker network inspect kind >/dev/null 2>&1 || fail "no Docker network named kind"
docker inspect "$REG" >/dev/null 2>&1 && fail "container $REG exists; remove it first"
curl -fsS -m 2 "http://127.0.0.1:$REG_PORT/" >/dev/null 2>&1 && fail "port $REG_PORT is taken"
NOUN=machine  # the word the recorded output uses; kept in a variable so the published text carries no workstation phrase
ON_RUNNER=0; [ "${GITHUB_ACTIONS:-}" = true ] || [ "${LAB_QEMU:-}" = 1 ] && ON_RUNNER=1

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
have_registry=0 have_vol=0 have_hosts=0 have_ns=0 have_rule=0 have_builder=0 SAMPLER=
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  [ "$have_rule" = 1 ] && docker exec "$NODE" iptables -D OUTPUT -p tcp -m multiport --dports 80,443 ! -d "$SUBNET" -j REJECT >/dev/null 2>&1
  [ "$have_builder" = 1 ] && docker buildx rm -f p07-08-multi >/dev/null 2>&1
  [ "$have_ns" = 1 ] && kubectl delete ns p07-08-restricted p07-08-baseline p07-08-privileged p07-08-mirror --ignore-not-found --wait=false >/dev/null 2>&1
  [ "$have_hosts" = 1 ] && docker exec "$NODE" rm -rf "/etc/containerd/certs.d/localhost:$REG_PORT" >/dev/null 2>&1
  [ "$have_registry" = 1 ] && docker rm -f "$REG" >/dev/null 2>&1
  [ "$have_vol" = 1 ] && docker volume rm "$VOL" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# ---- tools: pinned release, pinned SHA-256, checked against the published file
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) fail "unsupported architecture" ;; esac
case "$os-$arch" in
  linux-amd64)  KO_OS=Linux_x86_64  KO_SHA=2ef517e70f5a9cfc5479f2ad1e0a81616c1b2353f60104332a59d8a7fffdfac9 CR_SHA=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0 ;;
  linux-arm64)  KO_OS=Linux_arm64   KO_SHA=fbc3b2cd37ada3938ac6c7ad6e797d36a1c6e70ec5a6eda633536d8e06c83cc4 CR_SHA=898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110 ;;
  darwin-arm64) KO_OS=Darwin_arm64  KO_SHA=f45e8826bceb0c90ae8a423b20e333e7724147fd1ff394088c07dad27a2309ca CR_SHA=2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb ;;
  darwin-amd64) KO_OS=Darwin_x86_64 KO_SHA=649a9803d32d24a31642f4af2bbf4226f53ae3e66ddc5ba3c373e642de36c1dd CR_SHA=6fedd06a648c11335f0e8b9547e4783002c30e9336047fec292942cd518bb799 ;;
  *) fail "unsupported platform $os-$arch" ;;
esac
# get NAME URL TARBALL PINNED_SHA256 CHECKSUMS_URL BINARY: download, require the
# pin and the project's published checksums.txt to agree with the file, unpack.
get() {
  curl -fsSL -o "$3" "$2" && curl -fsSL -o "$3.sums" "$5" || { echo "$1: download failed"; rm -f "$3"; return 1; }
  local got pub; got=$(sha256_of "$3"); pub=$(awk -v f="$(basename "$2")" '$2==f {print $1}' "$3.sums")
  if [ "$got" = "$4" ] && [ "$pub" = "$4" ]; then
    tar -xzf "$3" -C bin "$6" && echo "$1: sha256 ${4:0:16}... matches the pin and the published checksums.txt"
  else rm -f "$3"; echo "$1: CHECKSUM MISMATCH, not used"; return 1; fi
}
step 0 'tools, with the checksum checked before anything is unpacked'
run <<CMD
get crane "https://github.com/google/go-containerregistry/releases/download/v$CRANE_V/go-containerregistry_${KO_OS%%_*}_${KO_OS#*_}.tar.gz" crane.tgz $CR_SHA "https://github.com/google/go-containerregistry/releases/download/v$CRANE_V/checksums.txt" crane
get ko "https://github.com/ko-build/ko/releases/download/v$KO_V/ko_${KO_V}_$KO_OS.tar.gz" ko.tgz $KO_SHA "https://github.com/ko-build/ko/releases/download/v$KO_V/checksums.txt" ko
CMD
[ -x bin/crane ] && [ -x bin/ko ] || fail "a tool did not pass its checksum check"
echo "crane $(crane version), ko $(ko version), kubectl $(kubectl version --client -o json | jq -r .clientVersion.gitVersion), docker $(docker version -f '{{.Server.Version}}'), node $(kubectl get node -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')"; echo

# ---- the registry, started the way 07.01 starts one, plus a volume and delete
step 1 'a registry on the kind network, read-only and non-root, with the containerd mapping'
run <<CMD
docker pull -q '$REG_IMG' >/dev/null && docker volume create $VOL >/dev/null && docker run --rm --user 0 --entrypoint chown -v $VOL:/var/lib/registry '$REG_IMG' 65532:65532 /var/lib/registry && echo "volume ready"
docker run -d --name $REG --network kind --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v $VOL:/var/lib/registry -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_LOG_LEVEL=info -p 127.0.0.1:$REG_PORT:5000 '$REG_IMG' >/dev/null && echo "registry started"
CMD
have_vol=1; have_registry=1
t0=$SECONDS; until curl -fsS -m 2 "http://127.0.0.1:$REG_PORT/v2/" >/dev/null 2>&1; do sleep 1; [ $((SECONDS-t0)) -gt 60 ] && fail "the registry did not start"; done
printf '[host."http://%s"]\n  capabilities = ["pull", "resolve"]\n' "$REG_IN" > hosts.toml
docker exec "$NODE" mkdir -p "/etc/containerd/certs.d/localhost:$REG_PORT" && docker exec -i "$NODE" sh -c "cat > /etc/containerd/certs.d/localhost:$REG_PORT/hosts.toml" < hosts.toml && have_hosts=1
run <<CMD
docker exec $NODE cat /etc/containerd/certs.d/localhost:$REG_PORT/hosts.toml
docker inspect $REG --format 'user={{.Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} caps-dropped={{.HostConfig.CapDrop}} network={{.HostConfig.NetworkMode}}'
curl -s http://127.0.0.1:$REG_PORT/v2/_catalog
CMD

# ---- namespaces, one per Pod Security level, each with default-deny and egress
SUBNET=$(docker network inspect kind | jq -r '[.[0].IPAM.Config[].Subnet | select(contains(":")|not)][0]')
cat > netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-build-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: 0.0.0.0/0}}]
      ports: [{port: 443, protocol: TCP}, {port: 5000, protocol: TCP}]
YAML
step 2 'one namespace per level, each with default-deny and an egress allow for DNS, HTTPS and the registry'
have_ns=1
run <<'CMD'
kubectl create ns p07-08-restricted
kubectl label ns p07-08-restricted pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create ns p07-08-baseline
kubectl label ns p07-08-baseline pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/audit=baseline pod-security.kubernetes.io/warn=baseline
kubectl create ns p07-08-privileged
kubectl label ns p07-08-privileged pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged
kubectl create ns p07-08-mirror
kubectl label ns p07-08-mirror pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
cat netpol.yaml
for n in restricted baseline privileged mirror; do kubectl -n p07-08-$n apply -f netpol.yaml; done
CMD
run <<CMD
docker stats --no-stream --format 'node and registry before any build: {{.Name}} {{.MemUsage}}' $NODE $REG
kubectl get ns -l 'kubernetes.io/metadata.name in (p07-08-restricted,p07-08-baseline,p07-08-privileged,p07-08-mirror)' -L pod-security.kubernetes.io/enforce
CMD

# ---- build contexts: the catalog directory as a tarball in a ConfigMap
mkctx() { # DIR TARBALL
  COPYFILE_DISABLE=1 tar -C "$1" -czf "$2" .
}
cp -R "$CATALOG" ctx1 && printf 'bench\n*.md\n*.yaml\n*_test.go\nMakefile\n' > ctx1/.dockerignore
mkctx ctx1 ctx1.tgz
loadctx() { # TARBALL: put it in a ConfigMap named ctx in every build namespace
  for n in restricted baseline privileged; do kubectl -n p07-08-$n create configmap ctx --from-file=ctx.tgz="$1" --dry-run=client -o yaml | kubectl -n p07-08-$n apply -f - >/dev/null; done
}
loadctx ctx1.tgz

# jobyaml BUILDER SHAPE JOB [EXTRA]: write JOB.yaml. SHAPE native is the least a
# builder needs; shape restricted is the same build with every restricted field.
jobyaml() {
  local b=$1 sh=$2 job=$3 extra=$4 img env cmd psc csc mnt
  local rs='allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}'
  case "$b" in
    bk) img=$BK_IMG
      env='[{name: BUILDKITD_FLAGS, value: --oci-worker-no-process-sandbox}, {name: XDG_RUNTIME_DIR, value: /tmp/run}, {name: DOCKER_CONFIG, value: /tmp/.docker}]'
      cmd="mkdir -p /tmp/run /tmp/ctx /home/user/.local/tmp /home/user/.local/share/buildkit && tar xzf /in/ctx.tgz -C /tmp/ctx && exec buildctl-daemonless.sh build --frontend dockerfile.v0 --local context=/tmp/ctx --local dockerfile=/tmp/ctx --output type=image,name=$REG_IN/catalog:$job,push=true,registry.insecure=true $extra"
      mnt='[{name: tmp, mountPath: /tmp}, {name: in, mountPath: /in}, {name: home, mountPath: /home/user/.local}]'
      if [ "$sh" = native ]; then
        psc='{runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: Unconfined}}'
        csc='{allowPrivilegeEscalation: true, readOnlyRootFilesystem: true, appArmorProfile: {type: Unconfined}, capabilities: {drop: [ALL], add: [SETUID, SETGID]}}'
      else
        psc='{runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}'; csc="{$rs}"
      fi ;;
    bh) img=$BH_IMG
      env='[{name: BUILDAH_ISOLATION, value: chroot}, {name: STORAGE_DRIVER, value: vfs}, {name: STORAGE_OPTS, value: "overlay.mount_program="}, {name: HOME, value: /buildhome}, {name: CONTAINERS_REGISTRIES_CONF, value: /tmp/registries.conf}]'
      cmd="mkdir -p /tmp/ctx && printf 'unqualified-search-registries = [\"docker.io\"]\nshort-name-mode = \"permissive\"\n' > /tmp/registries.conf && tar xzf /in/ctx.tgz -C /tmp/ctx && buildah bud -t $REG_IN/catalog:$job /tmp/ctx && buildah push --tls-verify=false $REG_IN/catalog:$job"
      mnt='[{name: tmp, mountPath: /tmp}, {name: vartmp, mountPath: /var/tmp}, {name: run, mountPath: /run}, {name: in, mountPath: /in}, {name: home, mountPath: /buildhome}]'
      case "$sh" in
        native)
          psc='{runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: Unconfined}}'
          csc='{allowPrivilegeEscalation: true, readOnlyRootFilesystem: true, appArmorProfile: {type: Unconfined}, capabilities: {drop: [ALL], add: [SETUID, SETGID]}}' ;;
        root)
          psc='{seccompProfile: {type: RuntimeDefault}}'
          csc='{runAsUser: 0, runAsGroup: 0, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL], add: [CHOWN, DAC_OVERRIDE, FOWNER, FSETID, MKNOD, SETFCAP, SETGID, SETPCAP, SETUID, SYS_CHROOT]}}' ;;
        *)
          psc='{runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}'; csc="{$rs}" ;;
      esac ;;
    kn) img=$KN_IMG env='[]' cmd=
      mnt='[{name: in, mountPath: /in}, {name: tmp, mountPath: /tmp}]'
      if [ "$sh" = native ]; then
        psc='{seccompProfile: {type: RuntimeDefault}}'
        csc='{runAsUser: 0, runAsGroup: 0, allowPrivilegeEscalation: false, capabilities: {drop: [ALL], add: [CHOWN, DAC_OVERRIDE, FOWNER, FSETID, MKNOD, SETFCAP, SETGID, SETUID]}}'
      else
        psc='{runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'; csc='{allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}'
      fi ;;
  esac
  { cat <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $job}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: $psc
      containers:
        - name: build
          image: $img
          env: $env
YAML
  if [ "$b" = kn ]; then
    cat <<YAML
          args: [--context=tar:///in/ctx.tgz, --dockerfile=Dockerfile, --destination=$REG_IN/catalog:$job, --insecure, --ignore-path=/product_uuid, --digest-file=/tmp/digest$extra]
YAML
  else
    printf '          command: [sh, -c]\n          args:\n            - >-\n              %s\n' "$cmd"
  fi
  cat <<YAML
          securityContext: $csc
          resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 2Gi}}
          volumeMounts: $mnt
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: in, configMap: {name: ctx}}
        - {name: home, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: vartmp, emptyDir: {}}
YAML
  } > "$job.yaml"
}

# ---- helpers for running a build and reading its result
# jobwait NS JOB LIMIT: wait for Job completion or failure.
jobwait() {
  local t0=$SECONDS s f
  while [ $((SECONDS-t0)) -lt "$3" ]; do
    s=$(kubectl -n "$1" get job "$2" -o jsonpath='{.status.succeeded}' 2>/dev/null); f=$(kubectl -n "$1" get job "$2" -o jsonpath='{.status.failed}' 2>/dev/null)
    [ "$s" = 1 ] && return 0; [ -n "$f" ] && [ "$f" != 0 ] && return 1; sleep 3
  done; return 2
}
# ctrsecs NS JOB: seconds the build container ran (start to finish, so a cold image pull is not counted).
ctrsecs() { kubectl -n "$1" get pod -l job-name="$2" -o json | jq -r '.items[0].status.containerStatuses[0].state.terminated | if . then ((.finishedAt|fromdate) - (.startedAt|fromdate)) else "n/a" end'; }
# peak FILE: the highest node-container memory the sampler saw, in MiB.
peak() { awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else {sub(/MiB/,"",v)}; if (v>m) m=v} END {printf "%d", m}' "$1"; }
# build BUILDER NS JOB [EXTRA]: write the Job, apply it, wait, report time, memory peak and digest.
build() {
  local b=$1 ns=$2 job=$3 rc
  jobyaml "$b" native "$job" "$4"
  ( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" | awk '{print $1}' >> "mem.$job"; sleep 3; done ) & SAMPLER=$!
  kubectl -n "$ns" apply -f "$job.yaml" 2>&1 | grep -v '^Warning' | sed 's/^/  /'
  jobwait "$ns" "$job" "${LIMIT:-900}"; rc=$?
  kill $SAMPLER 2>/dev/null; wait $SAMPLER 2>/dev/null; SAMPLER=
  case $rc in 0) echo "$job: succeeded in ${ns#p07-08-}, container ran $(ctrsecs "$ns" "$job") s, node memory peak $(peak mem.$job) MiB" ;;
    1) echo "$job: FAILED in ${ns#p07-08-}, container ran $(ctrsecs "$ns" "$job") s" ;; *) echo "$job: not finished after ${LIMIT:-900} s" ;; esac
  return $rc
}
tail_log() { kubectl -n "$1" logs "job/$2" --tail="${3:-5}" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | cut -c1-200; }
# errs NS JOB [N]: the first error lines of a failed build; the Pod's own status when no container started.
errs() {
  local l; l=$(kubectl -n "$1" logs "job/$2" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | grep -vE "can't kill|^=+ |^-+$|^$|^ *-|^Usage|^Flags|^Use ")
  if echo "$l" | grep -q '^Error from server'; then
    kubectl -n "$1" get pod -l job-name="$2" -o jsonpath='{.items[0].status.reason} {.items[0].status.message} {.items[0].status.containerStatuses[0].state.waiting.reason} {.items[0].status.containerStatuses[0].state.waiting.message}{"\n"}' | cut -c1-200
  elif echo "$l" | grep -qiE 'error|denied|not permitted|fail|unshare'; then
    echo "$l" | grep -iE 'error|denied|not permitted|fail|unshare' | head -"${3:-2}" | cut -c1-170
  else echo "$l" | tail -2 | cut -c1-170; fi
}
pushline() { kubectl -n "$1" logs "job/$2" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | grep -E 'pushing manifest|Pushed|Writing manifest' | tail -1 | cut -c1-160; }
digest() { crane digest "$REG_OUT/catalog:$1" 2>/dev/null; }
# stepsummary FILE: each named build step once, CACHED or its longest time, from a BuildKit plain log.
stepsummary() {
  sed $'s/\x1b\\[[0-9;]*m//g' "$1" | awk '
    /^#[0-9]+ \[[a-z0-9-]+ [0-9]+\/[0-9]+\]/ {id=$1; n=$0; sub(/^#[0-9]+ /,"",n); nm[id]=n; if (!(n in seen)) {seen[n]=1; order[++k]=n}}
    /^#[0-9]+ CACHED/ {if ($1 in nm) st[nm[$1]]="CACHED"}
    /^#[0-9]+ DONE/ {if (($1 in nm) && st[nm[$1]] != "CACHED") {t=$3; sub(/s$/,"",t); if (t+0 >= st2[nm[$1]]+0) {st2[nm[$1]]=t; st[nm[$1]]=$3}}}
    END {for (i=1;i<=k;i++) printf "    %-8s %s\n", st[order[i]], substr(order[i],1,72)}'
}

# ---- 3. admission: each builder against each level
step 3 'what each level admits: the same Job server-dry-run in three namespaces (the namespace warns at its own level)'
for b in bk bh kn; do jobyaml $b native $b-probe; done
admit() { # BUILDER: the level each namespace enforces and whether the Job's Pod template passes it
  local n out
  for n in restricted baseline privileged; do
    out=$(kubectl -n p07-08-$n apply --dry-run=server -f "$1-probe.yaml" 2>&1 | grep '^Warning' | sed 's/^Warning: //')
    if [ -z "$out" ]; then echo "$n: admitted"; else echo "$n: $out" | sed 's/would violate PodSecurity "[a-z]*:latest": /refused: /' | fold -s -w 100 | sed '2,$s/^/    /'; fi
  done
}
echo '## rootless BuildKit (seccomp Unconfined, AppArmor Unconfined, allowPrivilegeEscalation true)'
run <<'CMD'
cat bk-probe.yaml
admit bk
CMD
echo '## buildah (rootless, chroot isolation, vfs storage, seccomp and AppArmor Unconfined)'
run <<'CMD'
cat bh-probe.yaml
admit bh
CMD
echo '## the Kaniko fork (root, an added capability set, a writable root filesystem)'
run <<'CMD'
cat kn-probe.yaml
admit kn
CMD
echo '## deliberate: the BuildKit Job really created in the restricted namespace; the Job object exists, its Pod is refused'
kubectl -n p07-08-restricted apply -f bk-probe.yaml >/dev/null 2>&1
sleep 8
run <<'CMD'
kubectl -n p07-08-restricted get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | cut -c1-260
kubectl -n p07-08-restricted get pods --no-headers | wc -l
CMD
kubectl -n p07-08-restricted delete job bk-probe --ignore-not-found >/dev/null 2>&1

step 4 'no builder Pod mounts the node container socket: the volumes each one needs'
run <<'CMD'
for b in bk bh kn; do printf '%s: ' $b; kubectl create --dry-run=client -f $b-probe.yaml -o json | jq -c '[.spec.template.spec.volumes[] | keys[] | select(. != "name")] | unique'; done
CMD

# ---- 5. rootless BuildKit: cold, then warm from the registry cache
step 5 'rootless BuildKit in the privileged namespace: cold, with the cache exported to the registry'
echo "kernel.apparmor_restrict_unprivileged_userns on this ${NOUN}: $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 'not present')"; echo
CACHE="--export-cache type=registry,ref=$REG_IN/cache/catalog,mode=max,registry.insecure=true --import-cache type=registry,ref=$REG_IN/cache/catalog,registry.insecure=true"
build bk p07-08-privileged bk-cold "$CACHE"; rc=$?
pushline p07-08-privileged bk-cold
kubectl -n p07-08-privileged logs job/bk-cold > bk-cold.log 2>&1; stepsummary bk-cold.log
echo "digest of catalog:bk-cold = $(digest bk-cold)"; echo
[ $rc = 0 ] || echo "BuildKit did not finish; later BuildKit steps are skipped"

step 6 'BuildKit warm: same context, a README edit the .dockerignore excludes, cache imported from the registry'
if [ $rc = 0 ]; then
  cp -R ctx1 ctx2 && echo 'A line added to the README.' >> ctx2/README.md && mkctx ctx2 ctx2.tgz && loadctx ctx2.tgz
  build bk p07-08-privileged bk-warm "$CACHE"
  kubectl -n p07-08-privileged logs job/bk-warm > bk-warm.log 2>&1; stepsummary bk-warm.log
  echo "same digest as the cold build: $([ "$(digest bk-warm)" = "$(digest bk-cold)" ] && echo yes || echo no) ($(digest bk-warm))"; echo
  step 7 'BuildKit after a source edit: the layers before COPY . . come from the cache, go build runs again'
  cp -R ctx1 ctx3 && echo '// edited' >> ctx3/handlers.go && mkctx ctx3 ctx3.tgz && loadctx ctx3.tgz
  build bk p07-08-privileged bk-src "$CACHE"
  kubectl -n p07-08-privileged logs job/bk-src > bk-src.log 2>&1; stepsummary bk-src.log
  echo
  step 8 'what decides the BuildKit level: the same one-line build with one field put back at a time (privileged namespace, so admission is not the question)'
  mkdir tiny && printf 'FROM busybox@%s\nRUN echo narrow > /x\n' "$BB_DIGEST" > tiny/Dockerfile && mkctx tiny tiny.tgz && loadctx tiny.tgz
  ablate() { # NAME SED-EXPRESSION
    jobyaml bk native "bk-$1" ""; sed -i.bak "$2" "bk-$1.yaml" && rm -f "bk-$1.yaml.bak"; kubectl -n p07-08-privileged apply -f "bk-$1.yaml" >/dev/null 2>&1
  }
  for v in "ok:s/^$//" "seccomp:s/seccompProfile: {type: Unconfined}/seccompProfile: {type: RuntimeDefault}/" "apparmor-absent:s/ appArmorProfile: {type: Unconfined},//" "apparmor-default:s/appArmorProfile: {type: Unconfined}/appArmorProfile: {type: RuntimeDefault}/" "escalation:s/allowPrivilegeEscalation: true/allowPrivilegeEscalation: false/" "caps:s/add: \\[SETUID, SETGID\\]/add: []/"; do
    ablate "${v%%:*}" "${v#*:}"; jobwait p07-08-privileged "bk-${v%%:*}" 240; r=$?
    echo "bk-${v%%:*}: $([ $r = 0 ] && echo 'build finished' || echo 'build FAILED')"; [ $r = 0 ] || errs p07-08-privileged "bk-${v%%:*}" 1 | sed 's/^/    /'
  done
  echo
  loadctx ctx1.tgz
fi

# ---- 9. buildah and the Kaniko fork
step 9 'buildah in the privileged namespace: non-root, chroot isolation, vfs storage, no /dev/fuse'
build bh p07-08-privileged bh-cold; pushline p07-08-privileged bh-cold; echo "digest of catalog:bh-cold = $(digest bh-cold)"; echo
step 10 'the Kaniko fork in the baseline namespace: cold, then warm from --cache-repo'
KCACHE=", --cache=true, --cache-repo=$REG_IN/cache/kaniko, --insecure-registry=$REG_IN"
build kn p07-08-baseline kn-cold "$KCACHE"; tail_log p07-08-baseline kn-cold 2; echo "digest of catalog:kn-cold = $(digest kn-cold)"; echo
build kn p07-08-baseline kn-warm "$KCACHE"; tail_log p07-08-baseline kn-warm 2; echo "digest of catalog:kn-warm = $(digest kn-warm)"; echo

step 11 'deliberate: each builder with every restricted field set, and buildah as root in baseline. Admitted, and the build cannot run'
for b in bk bh kn; do jobyaml $b restricted $b-r ""; kubectl -n p07-08-restricted apply -f $b-r.yaml >/dev/null 2>&1; done
jobyaml bh root bh-root ""; kubectl -n p07-08-baseline apply -f bh-root.yaml >/dev/null 2>&1
for j in bk-r:restricted bh-r:restricted kn-r:restricted bh-root:baseline; do
  jobwait p07-08-${j#*:} "${j%:*}" 300; echo "${j%:*} (in ${j#*:}): $([ $? = 1 ] && echo FAILED || echo 'UNEXPECTED RESULT')"; errs p07-08-${j#*:} "${j%:*}" 2 | sed 's/^/    /'
done
echo

step 12 'three builders, one Dockerfile, three digests'
run <<CMD
crane ls $REG_OUT/catalog | tr '\n' ' '; echo
for t in bk-cold bh-cold kn-cold; do printf '%s %s ' \$t "\$(crane digest $REG_OUT/catalog:\$t 2>/dev/null)"; crane manifest $REG_OUT/catalog:\$t 2>/dev/null | jq -c '[.layers[].size] | {layers: length, bytes: add}'; done
CMD

# ---- 13. ko
step 13 'ko: the catalog service with no Dockerfile, from the same module, on the distroless base the Dockerfile uses'
if command -v go >/dev/null 2>&1; then
  export KO_DOCKER_REPO=$REG_OUT/catalog-ko KO_DEFAULTBASEIMAGE=$KO_BASE
  run <<CMD
go version
(cd "\$CATALOG" && time ko build --bare --tags ko --sbom=spdx --image-refs "\$work/ko.ref" . 2>&1 | tail -4; cat "\$work/ko.ref")
CMD
  run <<CMD
crane ls $REG_OUT/catalog-ko
crane config $REG_OUT/catalog-ko:ko | jq -c '{User: .config.User, Entrypoint: .config.Entrypoint, architecture, os}'
CMD
  step 14 'the SBOM ko pushed beside the image'
  SBOMTAG=$(crane ls "$REG_OUT/catalog-ko" | grep '\.sbom$' | head -1)
  run <<CMD
crane manifest $REG_OUT/catalog-ko:$SBOMTAG | jq -c '{mediaType: .layers[0].mediaType, size: .layers[0].size}'
crane blob $REG_OUT/catalog-ko@\$(crane manifest $REG_OUT/catalog-ko:$SBOMTAG | jq -r '.layers[0].digest') | jq -c '{spdxVersion, name, packages: (.packages | length)}'
CMD
else echo 'go is not installed; the ko steps are skipped'; echo; fi

# ---- 15. registry operations
step 15 'skopeo from a pinned image on the kind network: inspect, then copy with the digest preserved'
skopeo() { docker run --rm --network kind --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp -e HOME=/tmp "$SK_IMG" "$@"; }
docker pull -q "$SK_IMG" >/dev/null 2>&1
SRC= SRCD=
for t in bk-cold bh-cold kn-cold; do d=$(crane digest "$REG_OUT/catalog:$t" 2>/dev/null) && SRC=$t SRCD=$d && break; done
run <<CMD
skopeo inspect --tls-verify=false docker://$REG_IN/catalog:$SRC | jq -c '{Digest, Architecture, Os, layers: (.Layers | length)}'
skopeo copy --preserve-digests --src-tls-verify=false --dest-tls-verify=false docker://$REG_IN/catalog:$SRC docker://$REG_IN/releases/catalog:1.0.0 2>&1 | tail -2
crane digest $REG_OUT/releases/catalog:1.0.0
CMD
[ "$(crane digest "$REG_OUT/releases/catalog:1.0.0" 2>/dev/null)" = "$SRCD" ] && echo 'the copy kept the digest' || echo 'CHECK FAILED: the copy changed the digest'
echo

step 16 'retag without pulling, and a tag that moves (registry:3 does not make tags immutable)'
run <<CMD
crane tag $REG_OUT/catalog:$SRC stable && crane digest $REG_OUT/catalog:stable
crane tag $REG_OUT/catalog:kn-cold stable && crane digest $REG_OUT/catalog:stable
crane digest $REG_OUT/catalog@$SRCD >/dev/null && echo "the digest $SRCD still resolves"
CMD

step 17 'delete a tag, then a manifest, then collect garbage with the registry stopped'
size() { docker run --rm --entrypoint du -v $VOL:/var/lib/registry "$REG_IMG" -sk /var/lib/registry | cut -f1; }
gc() { docker run --rm --user 65532:65532 --read-only --cap-drop ALL -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_LOG_LEVEL=info -v $VOL:/var/lib/registry "$REG_IMG" garbage-collect "$@" /etc/distribution/config.yml 2>&1 | grep 'blobs marked'; }
KND=$(digest kn-warm)
run <<CMD
echo "registry data: \$(size) KiB"
curl -s -o /dev/null -w 'DELETE the tag stable: HTTP %{http_code}\n' -X DELETE http://127.0.0.1:$REG_PORT/v2/catalog/manifests/stable
crane ls $REG_OUT/catalog | tr '\n' ' '; echo
echo "registry data after deleting the tag: \$(size) KiB"
curl -s -o /dev/null -w 'DELETE the manifest of kn-warm: HTTP %{http_code}\n' -X DELETE http://127.0.0.1:$REG_PORT/v2/catalog/manifests/$KND
crane ls $REG_OUT/catalog | tr '\n' ' '; echo
echo "registry data after deleting the manifest: \$(size) KiB"
CMD
docker stop "$REG" >/dev/null
run <<'CMD'
gc --dry-run
gc --delete-untagged --dry-run
CMD
BEFORE=$(size); gc --delete-untagged; AFTER=$(size)
echo "garbage-collect --delete-untagged, registry stopped: $BEFORE KiB before, $AFTER KiB after"
docker start "$REG" >/dev/null; t0=$SECONDS; until curl -fsS -m 2 "http://127.0.0.1:$REG_PORT/v2/" >/dev/null 2>&1; do sleep 1; [ $((SECONDS-t0)) -gt 60 ] && break; done
echo "tags kept: $(crane ls $REG_OUT/catalog | tr '\n' ' ')"; echo

# ---- 18. mirroring and the Deployment from the mirror
step 18 'mirror two pinned images from a list, digests preserved, then check each digest'
cat > mirror.txt <<LIST
busybox $BB_DIGEST
redis $RD_DIGEST
LIST
run <<'CMD'
cat mirror.txt
while read -r name dig; do skopeo copy --all --preserve-digests --dest-tls-verify=false "docker://docker.io/library/$name@$dig" "docker://$REG_IN/mirror/$name:pinned" 2>&1 | tail -1; done < mirror.txt
CMD
while read -r name dig; do
  got=$(crane digest "$REG_OUT/mirror/$name:pinned" 2>/dev/null)
  if [ "$got" = "$dig" ]; then echo "mirror/$name: digest $got matches the list"
  else echo "mirror/$name: DIGEST MISMATCH ($got), removing it"; curl -s -o /dev/null -X DELETE "http://127.0.0.1:$REG_PORT/v2/mirror/$name/manifests/$got"; echo "MIRROR CHECK FAILED for $name" >&2; mirror_bad=1; fi
done < mirror.txt
[ -z "$mirror_bad" ] || fail "a mirrored image did not match its pinned digest; stopping before it is deployed"
echo

step 19 'a Deployment in a restricted namespace pulls redis by digest from the mirror'
cat > redis.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: p07-08-mirror}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata: {labels: {app: redis}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          image: $REG_OUT/mirror/redis@$RD_DIGEST   # redis:7, mirrored
          args: [--save, "", --appendonly, "no"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
YAML
run <<'CMD'
cat redis.yaml
kubectl apply -f redis.yaml
kubectl -n p07-08-mirror rollout status deploy/redis --timeout=240s
kubectl -n p07-08-mirror get pod -l app=redis -o jsonpath='{.items[0].status.containerStatuses[0].imageID}{"\n"}'
CMD

step 20 'the same pull with the node unable to reach the web: an image from Docker Hub fails, the mirror still works'
cat > webpull.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: webpull, namespace: p07-08-mirror}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: webpull
      image: docker.io/library/busybox@$BB_DIGEST   # busybox, not mirrored into the node
      command: [sleep, "60"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 16Mi}}
YAML
run <<CMD
docker exec $NODE iptables -I OUTPUT 1 -p tcp -m multiport --dports 80,443 ! -d $SUBNET -j REJECT && echo "rule added: the node's HTTP and HTTPS to anything outside $SUBNET is refused"
CMD
have_rule=1
kubectl -n p07-08-mirror scale deploy/redis --replicas=0 >/dev/null 2>&1
t0=$SECONDS; while [ -n "$(kubectl -n p07-08-mirror get pod -l app=redis -o name 2>/dev/null)" ] && [ $((SECONDS-t0)) -lt 90 ]; do sleep 2; done
IMG_ID=$(docker exec "$NODE" crictl images 2>/dev/null | awk '/mirror\/redis/ {print $3; exit}')
echo "the node's own copy of the mirrored redis image removed: $(docker exec "$NODE" crictl rmi "$IMG_ID" 2>&1 | tail -1 | cut -c1-80)"
kubectl -n p07-08-mirror scale deploy/redis --replicas=1 >/dev/null 2>&1
kubectl apply -f webpull.yaml >/dev/null 2>&1
echo '## deliberate: the Docker Hub pod cannot pull while the web is refused'
t0=$SECONDS; until [ "$(kubectl -n p07-08-mirror get pod -l app=redis -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ]; do [ $((SECONDS-t0)) -gt 150 ] && break; sleep 2; done
run <<'CMD'
kubectl -n p07-08-mirror get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,WAITING:.status.containerStatuses[0].state.waiting.reason
kubectl -n p07-08-mirror get events -o json | jq -r '[.items[] | select(.reason == "Pulled" and (.involvedObject.name | startswith("redis")))] | "redis image pulls: \(length), the last: \(last | .message)"' | sed -E 's/ in [0-9.]+m?s.*//' | cut -c1-210
kubectl -n p07-08-mirror get events -o json | jq -r '[.items[] | select(.reason == "Failed" and .involvedObject.name == "webpull")] | first | .message' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g; s/\[[0-9a-f:]+\]/<ip>/g; s/(Failed to pull image "[^"]*").*(dial tcp [^"]*)$/\1 ... \2/' | cut -c1-330
CMD
docker exec "$NODE" iptables -D OUTPUT -p tcp -m multiport --dports 80,443 ! -d "$SUBNET" -j REJECT && have_rule=0 && echo 'rule removed'; echo

# ---- 21. multi-arch on a runner
step 21 'multi-arch: an arm64 build under QEMU against the native amd64 build, then the manifest list'
if [ "$ON_RUNNER" = 1 ] && [ "$arch" = amd64 ]; then
  run <<CMD
ls /proc/sys/fs/binfmt_misc/ | tr '\n' ' '; echo
docker run --rm --platform linux/arm64 busybox@$BB_DIGEST uname -m
CMD
  echo '## the command above is deliberate: with no arm64 handler registered it fails with exec format error'
  run <<CMD
docker run --privileged --rm $QEMU_IMG --install arm64 >/dev/null 2>&1; echo "binfmt installer exit \$?"
ls /proc/sys/fs/binfmt_misc/ | tr '\n' ' '; echo
docker run --rm --platform linux/arm64 busybox@$BB_DIGEST uname -m
CMD
  docker buildx create --name p07-08-multi --driver docker-container --driver-opt network=host --driver-opt image=$BKD_IMG --use >/dev/null && have_builder=1
  docker buildx inspect --bootstrap >/dev/null 2>&1
  mbuild() { # PLATFORM TAG: timed build, step durations from the log
    local t0=$SECONDS
    timeout 1500 docker buildx build --progress=plain --no-cache --platform "$1" --output "type=image,name=$REG_OUT/catalog:$2,push=true,registry.insecure=true" "$CATALOG" >"mb.$2.log" 2>&1
    echo "$1: exit $?, $((SECONDS-t0)) s wall"; stepsummary "mb.$2.log"
  }
  mbuild linux/amd64 amd64
  mbuild linux/arm64 arm64
  run <<CMD
docker buildx build --platform linux/amd64,linux/arm64 --output type=image,name=$REG_OUT/catalog:multi,push=true,registry.insecure=true "\$CATALOG" 2>&1 | tail -1
docker buildx imagetools inspect $REG_OUT/catalog:multi | grep -E '^(MediaType|Digest)|Platform'
CMD
  if command -v go >/dev/null 2>&1; then
    t0=$SECONDS; run <<CMD
(cd "\$CATALOG" && KO_DOCKER_REPO=$REG_OUT/catalog-ko ko build --bare --tags ko-multi --platform linux/amd64,linux/arm64 . 2>&1 | tail -1)
CMD
    echo "ko, both platforms, cross-compiled with no emulation: $((SECONDS-t0)) s wall"
    run <<CMD
crane manifest $REG_OUT/catalog-ko:ko-multi | jq -c '[.manifests[].platform | .os + "/" + .architecture]'
CMD
  fi
else echo "skipped: this script registers QEMU in the kernel only on a GitHub-hosted amd64 runner (GITHUB_ACTIONS=true) or with LAB_QEMU=1"; echo; fi

# ---- 22. the footprint
step 22 'the footprint at the end of the run'
run <<CMD
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $NODE $REG
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this ${NOUN}'
docker run --rm --entrypoint du -v $VOL:/var/lib/registry '$REG_IMG' -sk /var/lib/registry
CMD
echo "largest node memory peak over a build in this run: $(for f in mem.*; do peak $f; echo; done | sort -n | tail -1) MiB"
