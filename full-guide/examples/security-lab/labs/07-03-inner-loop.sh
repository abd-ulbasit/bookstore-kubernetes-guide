#!/usr/bin/env bash
# Lab 07.03, extension: the inner loop on kind, steps 0a to 0i. Tier A (kind).
#
# What it shows. (1) A local registry wired into a kind node the way kind
# documents it: a registry container on the kind network, a containerd
# hosts.toml that makes localhost:5001 mean that container, and the
# local-registry-hosting ConfigMap. (2) Skaffold running a small Node.js
# service in a namespace that enforces Pod Security restricted, first with a
# rebuild and rollout for every edit, then with file sync: the seconds from
# saving a file to the new answer, the Pod that answered, and what the
# registry holds afterwards. (3) A sync rule aimed at a path the container
# cannot write (deliberate): what Skaffold does when a sync cannot land.
# (4) deploy.kubeContext pinning a deploy to the kind cluster while kubectl's
# current context is something else. (5) The footprint.
#
# What it creates. Its own kind cluster, p07-03-inner (one control plane), in
# its own kubeconfig file, so no cluster of yours is touched; a registry
# container, p07-03-registry, on the kind network and on 127.0.0.1:5001; and in
# the cluster the namespace p07-03-inner, labelled restricted, with a
# default-deny NetworkPolicy, one allow rule, and the greeter Deployment and
# Service (the section 1 baseline). The script refuses to run if the cluster,
# the registry or port 5001 or 18080 is taken, and checks that the kubectl
# context starts with kind-. The cluster and the registry are deleted at the
# end. Nothing here reaches a cloud account: the only downloads are the tools
# (GitHub, dl.k8s.io), the base image (Docker Hub) and the node image.
#
# The cluster. etcd runs with unsafe-no-fsync: the cluster is disposable and a
# lab host's disk can be slow. Never set it on a cluster whose data you need.
#
# Tools. kind, kubectl and skaffold are downloaded at a pinned release and
# checked against the SHA-256 published beside it. The images are pinned by
# digest. docker, curl, jq and python3 come from the machine. Skaffold's
# telemetry is turned off in a config file inside the scratch directory.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
# wait_until SECONDS CMD...: poll every second until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 1; done; }
LET=(a b c d e f g h i j k l m n o p q r s t u v w x y z); STEP=0
step() { echo "## step 0${LET[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p07-03-inner
NS=p07-03-inner
CTX=kind-$CLUSTER
REGISTRY=p07-03-registry
KIND_V=v0.33.0 KUBECTL_V=v1.37.2 SKAFFOLD_V=v2.26.0
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
REG_IMAGE=registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a
NODE_BASE=node:26.15.1-alpine@sha256:5f34ae846dc28d3666d2929d94301a3cf79ca946c36f467525ee869dfb171e33
URL=http://127.0.0.1:18080/

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in jq python3 curl; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin app app/k8s
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export SKAFFOLD_UPDATE_CHECK=false
DEV_PID=
have_cluster=0 have_registry=0
cleanup() {
  [ -n "$DEV_PID" ] && kill -INT "$DEV_PID" 2>/dev/null && wait "$DEV_PID" 2>/dev/null
  if [ "$have_registry" = 1 ]; then docker rm -f "$REGISTRY" >/dev/null 2>&1; fi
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
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 SKAFFOLD_SHA=29ddc9e660d7a244ed8e896391720c0c9ffb30c8a388df0714ff868f58597f8e ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 SKAFFOLD_SHA=3c5cef74dc734cef7571123d15dab354fa903616ef2af38f451165e885ad942d ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 SKAFFOLD_SHA=b366eceeee29646c92949a5609461360cce25b6c1ec99e0a2100d38e2e4fb743 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 SKAFFOLD_SHA=8d8143c2bc525e468e2746b865f157d1593d042c5a892f9f4a998969e6d95a66 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published value" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}
# now: seconds since the epoch, to the millisecond (python3, so macOS works too).
now() { python3 -c 'import time; print("%.3f" % time.time())'; }
# edit_to_answer N [LIMIT]: save the service with the greeting "hello vN" (the
# command is shown), then poll until the answer carries it, for at most LIMIT
# seconds. Prints the seconds from save to answer.
edit_to_answer() {
  local t0 t1 limit=${2:-120}
  printf "\$ sed -i.bak 's/hello v[0-9]*/hello v%s/' server.js   # save the file\n" "$1"
  t0=$(now)
  sed -i.bak "s/hello v[0-9]*/hello v$1/" app/server.js && rm -f app/server.js.bak
  until curl -fsS -m 1 "$URL" 2>/dev/null | grep -q "hello v$1 "; do
    [ "$(python3 -c "print(int($(now) - $t0 > $limit))")" = 1 ] && { echo "the answer still is not v$1 after $limit s"; return 1; }
    sleep 0.1
  done
  t1=$(now)
  python3 -c "print('the answer says v$1 after %.1f s' % ($t1 - $t0))"
}
# start_dev FILE LOG: skaffold dev in the background, until it watches for edits.
start_dev() {
  (cd app && exec skaffold dev -f "$1" --default-repo localhost:5001 --kube-context "$CTX" --namespace "$NS" \
    --port-forward=off --interactive=false --config "$work/skaffold-config" >"$work/$2" 2>&1) &
  DEV_PID=$!
  wait_until 300 grep -q 'Watching for changes' "$work/$2" || { echo "skaffold dev did not reach the watching state; log tail:"; tail -15 "$work/$2"; return 1; }
  wait_until 60 sh -c "curl -fsS -m 1 $URL | grep -q 'hello v'" || { echo "no answer from the service"; return 1; }
}
# stop_dev: Ctrl-C to skaffold dev, which deletes what it deployed.
stop_dev() { kill -INT "$DEV_PID" 2>/dev/null; wait "$DEV_PID" 2>/dev/null; DEV_PID=; }
# pods: the greeter Pods, with the command shown as run() shows it.
pods() { printf '$ kubectl -n %s get pods -l app=greeter\n' "$NS"; kubectl -n "$NS" get pods -l app=greeter 2>&1; }

# ---- the service and its manifests -----------------------------------------
cat >app/server.js <<'JS'
const http = require('node:http');
const os = require('node:os');
http.createServer((req, res) => {
  res.end('hello v1 from ' + os.hostname() + '\n');
}).listen(8080);
JS
# The root filesystem is read-only, so the code the Pod runs lives in an
# emptyDir at /app/live. The image carries the first copy in /app/src, and the
# start command copies it over. File sync writes into /app/live.
cat >app/Dockerfile <<DOCKER
FROM $NODE_BASE
WORKDIR /app
COPY --chown=1000:1000 server.js src/server.js
USER 1000:1000
CMD ["sh", "-c", "cp /app/src/server.js /app/live/server.js && exec node --watch /app/live/server.js"]
DOCKER
cat >app/k8s/greeter.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: greeter, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: greeter}}
  template:
    metadata: {labels: {app: greeter}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: greeter
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {httpGet: {path: /, port: http}, periodSeconds: 1}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 192Mi}}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: live, mountPath: /app/live}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: live, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: greeter, namespace: $NS}
spec:
  type: NodePort
  selector: {app: greeter}
  ports: [{name: http, port: 80, targetPort: http, nodePort: 30080}]
YAML
# skaffold-rebuild.yaml: every edit builds, pushes and rolls out. The file
# beside it, skaffold-sync.yaml, adds only the sync stanza.
cat >app/skaffold-rebuild.yaml <<YAML
apiVersion: skaffold/v4beta14
kind: Config
metadata: {name: greeter}
build:
  tagPolicy: {inputDigest: {}}
  local: {push: true}
  artifacts:
    - image: greeter
      docker: {dockerfile: Dockerfile}
manifests: {rawYaml: [k8s/greeter.yaml]}
deploy:
  kubeContext: $CTX
  kubectl: {}
YAML
sed 's|^      docker: {dockerfile: Dockerfile}|&\n      sync:\n        manual:\n          - {src: server.js, dest: /app/live}|' app/skaffold-rebuild.yaml > app/skaffold-sync.yaml
sed 's|dest: /app/live|dest: /app/src|' app/skaffold-sync.yaml > app/skaffold-readonly.yaml

# =============================================================================
step 'the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "skaffold $SKAFFOLD_V" "https://github.com/GoogleContainerTools/skaffold/releases/download/$SKAFFOLD_V/skaffold-$os-$arch" "$SKAFFOLD_SHA" "curl -fsSL https://github.com/GoogleContainerTools/skaffold/releases/download/$SKAFFOLD_V/skaffold-$os-$arch.sha256 | cut -d' ' -f1" bin/skaffold || exit 2
chmod +x bin/kind bin/kubectl bin/skaffold
echo
skaffold config set --global collect-metrics false --config "$work/skaffold-config" >/dev/null 2>&1
each <<'CMD'
kind version; kubectl version --client | head -1; skaffold version
CMD

step 'a kind cluster of its own with one node, and the local registry beside it'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; fi
if [ -n "$(docker ps -aq --filter "name=^$REGISTRY\$")" ]; then echo "refusing to run: a container named $REGISTRY exists; remove it first" >&2; exit 2; fi
for p in 5001 18080; do
  python3 -c "import socket,sys; s=socket.socket(); sys.exit(1 if s.connect_ex(('127.0.0.1',$p)) else 0)" && { echo "refusing to run: port $p is in use" >&2; exit 2; }
done
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    # The Service below is a NodePort; this maps it to 127.0.0.1:18080.
    extraPortMappings:
      - {containerPort: 30080, hostPort: 18080, listenAddress: "127.0.0.1"}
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
              # Lab cluster only: the disk can be slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
run <<'CMD'
for try in 1 2 3; do
  kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1 && break
  echo "attempt $try failed: $(grep -m1 -E '^(ERROR|error)' kind.log | cut -c1-200)"
  kind delete cluster --name p07-03-inner >/dev/null 2>&1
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
kubectl get nodes
kubectl version -o json | jq -r '.serverVersion.gitVersion'
CMD
# kind's documented pattern: the registry joins the kind network, and each node
# is told that localhost:5001 is that container (kind v0.27 and later node
# images read /etc/containerd/certs.d without a containerd patch).
have_registry=1
run <<CMD
docker pull -q $REG_IMAGE
CMD
run <<CMD
docker run -d --restart=no --name $REGISTRY --network kind -p 127.0.0.1:5001:5000 $REG_IMAGE >/dev/null && echo "registry started"
CMD
wait_until 60 curl -fsS -m 2 http://127.0.0.1:5001/v2/ || echo "the registry did not answer"
printf '[host."http://%s:5000"]\n' "$REGISTRY" > hosts.toml
run <<CMD
for n in \$(kind get nodes --name $CLUSTER); do
  docker exec "\$n" mkdir -p /etc/containerd/certs.d/localhost:5001
  docker exec -i "\$n" sh -c 'cat > /etc/containerd/certs.d/localhost:5001/hosts.toml' < hosts.toml
  docker exec "\$n" cat /etc/containerd/certs.d/localhost:5001/hosts.toml
done
CMD
cat >registry-cm.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:5001"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
YAML
run <<'CMD'
kubectl apply -f registry-cm.yaml
curl -s http://127.0.0.1:5001/v2/_catalog
CMD

step 'a namespace that enforces restricted, with default-deny and one allow'
cat >netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-greeter-8080, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: greeter}}
  policyTypes: [Ingress]
  ingress:
    - ports: [{protocol: TCP, port: 8080}]
YAML
run <<CMD
kubectl create ns $NS
kubectl label ns $NS pod-security.kubernetes.io/enforce=restricted \\
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl apply -f netpol.yaml
kubectl get ns $NS -L pod-security.kubernetes.io/enforce
CMD

step 'the service, its Dockerfile, its manifest and the two Skaffold files'
run <<'CMD'
cat app/server.js
cat app/Dockerfile
CMD
run <<'CMD'
cat app/k8s/greeter.yaml
CMD
run <<'CMD'
cat app/skaffold-rebuild.yaml
diff app/skaffold-rebuild.yaml app/skaffold-sync.yaml
CMD

step 'without sync: every edit builds, pushes and rolls out a new Pod'
echo '$ skaffold dev -f skaffold-rebuild.yaml --default-repo localhost:5001 --kube-context '"$CTX"' --namespace '"$NS"' --port-forward=off   # in the background'
start_dev skaffold-rebuild.yaml dev-rebuild.log
echo
run <<'CMD'
curl -s http://127.0.0.1:18080/
CMD
pods
echo
for v in 2 3 4; do
  edit_to_answer $v
  pods
  echo
done
run <<'CMD'
curl -s http://127.0.0.1:5001/v2/greeter/tags/list | jq -c '{name, tags: (.tags | length)}'
grep -m1 'Found \[' dev-rebuild.log
grep -c 'Build \[greeter\] succeeded' dev-rebuild.log
grep -c 'Syncing' dev-rebuild.log
CMD
stop_dev
run <<CMD
kubectl -n $NS wait --for=delete pod -l app=greeter --timeout=60s
kubectl -n $NS get deploy,svc,pods
CMD

step 'with sync: the same edit lands in the running container'
echo '$ skaffold dev -f skaffold-sync.yaml --default-repo localhost:5001 --kube-context '"$CTX"' --namespace '"$NS"' --port-forward=off   # in the background'
start_dev skaffold-sync.yaml dev-sync.log
echo
tags_before=$(curl -s http://127.0.0.1:5001/v2/greeter/tags/list | jq '.tags | length')
run <<'CMD'
curl -s http://127.0.0.1:18080/
CMD
pods
echo
for v in 5 6 7; do
  edit_to_answer $v
  pods
  echo
done
echo "tags in the registry before the three edits: $tags_before, after: $(curl -s http://127.0.0.1:5001/v2/greeter/tags/list | jq '.tags | length')"
echo
run <<'CMD'
grep -E '^Syncing|^\[app\]' dev-sync.log | cut -c1-72 | head -9
grep -c 'Build \[greeter\] succeeded' dev-sync.log
CMD
stop_dev

step 'deliberate: a sync rule aimed at a path the container cannot write'
echo '$ diff app/skaffold-sync.yaml app/skaffold-readonly.yaml'
diff app/skaffold-sync.yaml app/skaffold-readonly.yaml
echo
start_dev skaffold-readonly.yaml dev-readonly.log
edit_to_answer 8 15
echo
run <<'CMD'
grep -c 'Skipping deploy due to sync error' dev-readonly.log
grep -c 'Sync failed after retries' dev-readonly.log
grep -m1 -o "tar: can't remove old file[^\\]*" dev-readonly.log
grep -c 'Build \[greeter\] succeeded' dev-readonly.log
curl -s http://127.0.0.1:18080/
CMD
pods
echo
stop_dev

step 'deploy.kubeContext pins the deploy while kubectl points somewhere else'
run <<CMD
kubectl config set-context decoy --cluster=nowhere --user=nobody >/dev/null
kubectl config use-context decoy
kubectl config current-context
CMD
echo "# deliberate: kubectl itself now points at a cluster that does not exist"
run <<CMD
kubectl --request-timeout=5s -n $NS get pods -l app=greeter 2>&1 | tail -1
CMD
echo "\$ skaffold run -f skaffold-sync.yaml --default-repo localhost:5001 --namespace $NS   # no --kube-context"
(cd app && skaffold run -f skaffold-sync.yaml --default-repo localhost:5001 --namespace "$NS" --interactive=false --config "$work/skaffold-config" 2>&1 | grep -E 'level=warning|created|configured|stabilize|is ready' | sed 's/^time="[^"]*" level=//' | cut -c1-230)
echo
kubectl config use-context "$CTX" >/dev/null
run <<CMD
kubectl config current-context
kubectl -n $NS get pods -l app=greeter
CMD
(cd app && skaffold delete -f skaffold-sync.yaml --kube-context "$CTX" --namespace "$NS" --interactive=false --config "$work/skaffold-config" >/dev/null 2>&1)

step 'the footprint of the whole loop, then the cluster and the registry are deleted'
run <<CMD
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CLUSTER-control-plane $REGISTRY
cat /proc/pressure/memory
CMD
run <<CMD
docker image ls --format '{{.Repository}} {{.Size}}' | grep -E '^(kindest/node|node|registry|localhost:5001/greeter) ' | sort -u
CMD
run <<CMD
docker rm -f $REGISTRY
kind delete cluster --name $CLUSTER
CMD
have_registry=0 have_cluster=0
echo "## done"
