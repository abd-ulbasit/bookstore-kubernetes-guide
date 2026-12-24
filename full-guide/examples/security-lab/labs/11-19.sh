#!/usr/bin/env bash
# Chapter 11.19: a node repair controller. Tier A (kind), with no GPU anywhere.
#
# What it shows. No cluster: the controller of examples/node-repair tested under
# the race detector, the same tests against a deliberately wrong limit count, one
# test against a real API server (envtest), the alert rules under promtool, and
# the "Rebuild it" checks failing as shipped and passing with the sealed answer.
# On kind with three workers: what the controller's identity may change on a
# Node, a flapping signal with and without a hold time, one incident end to end
# with the controller killed in the middle, a drain that a PodDisruptionBudget
# blocks, a failed acceptance test, and a node that a person cordoned. With
# twenty KWOK nodes: the fleet limit, the same limit counted wrongly, and the
# breaker on and off.
#
# What is stood in. The "detector" is this script writing the node condition
# GPUFatalXid (the one chapter 12.12's node-problem-detector sets). The repair
# service repairs nothing: it answers "done" after a delay. The acceptance Job is
# a shell test, not the gate of chapter 12.20. No GPU is involved.
#
# What it creates. Its own kind cluster, p11-19-repair (one control plane, three
# workers), in its own kubeconfig file. It refuses to run if a cluster of that
# name exists. Namespaces p11-19-system and p11-19-apps (restricted) and
# p11-19-kwok (restricted); a CRD, a ValidatingAdmissionPolicy and RBAC in that
# cluster; three images tagged p11-19/..., which it removes at the end with the
# cluster. Nothing reaches a cloud.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable.
# Never set it on a cluster whose data you need.
#
# Tools. Go, kind, kubectl, promtool and the KWOK manifests are downloaded at a
# pinned release and checked against a pinned SHA-256; envtest is checked against
# the SHA-512 of its index. Images are pinned by digest. docker, curl, tar, jq,
# patch and a C compiler (for the race detector) come from the machine.
#
# LAB_ONLY="9 10" runs only those steps and what they need (for rehearsals).
# Steps that break something are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*" >&2; exit 1; }
# wait_for SECONDS 'COMMAND': poll every 2 seconds until COMMAND succeeds.
wait_for() { local t0=$SECONDS; until eval "$2" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$1" ] && { echo "TIMED OUT after $1s waiting for: $2"; return 1; }; sleep 2; done; }

GO_V=1.26.12 KIND_V=v0.33.0 KUBECTL_V=v1.37.2 PROM_V=3.16.0 KWOK_V=v0.8.0
SETUP_ENVTEST_V=v0.25.3 ENVTEST_K8S=1.37.0
CLUSTER=p11-19-repair SYS=p11-19-system APPS=p11-19-apps
W1=$CLUSTER-worker W2=$CLUSTER-worker2 W3=$CLUSTER-worker3
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
KWOK_IMG=registry.k8s.io/kwok/kwok@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0 # v0.8.0
KWOK_YAML_SHA=a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405
KWOK_STAGE_SHA=2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24
IMAGES="p11-19/node-repair:v1 p11-19/node-repair:owncount p11-19/fakerepair:v1"
BAD=GPUFatalXid TAINT=repair.bookstore.example/repairing POOL=repair.bookstore.example/pool
AS=system:serviceaccount:$SYS:node-repair

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
EX="$REPO/full-guide/examples/node-repair"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] && [ -f "$EX/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq tar patch gcc; do command -v $t >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
for i in $IMAGES; do docker image inspect "$i" >/dev/null 2>&1 && { echo "refusing to run: image $i exists; remove it first" >&2; exit 2; }; done

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unsupported ;; esac
case "$os-$arch" in
  linux-amd64)  GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
                ENVTEST_SHA512=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a ;;
  darwin-arm64) GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01
                ENVTEST_SHA512=fb38cfacdd71b5e97a4d4cceac861af5f55069cf783f0e49cf181bfc32eb3e557c2091a534dc5d38f1b92c5ba142bc1979f215a5385b3630ea6a661be6fa161b ;;
  *) echo "unsupported host $os-$arch (linux-amd64 and darwin-arm64 are pinned)" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin dl policies kwok
export KUBECONFIG="$work/kubeconfig" PATH="$work/bin:$work/go/bin:$PATH"
export GOROOT="$work/go" GOPATH="$work/gopath" GOBIN="$work/bin" GOCACHE="$work/gocache" GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org
have_cluster=0 made_cluster=0 have_kwok=0 have_go=0 PIDS=""
cleanup() {
  [ -n "$PIDS" ] && kill $PIDS 2>/dev/null
  if [ "$made_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker image rm $IMAGES >/dev/null 2>&1
  cd / && chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"
}
trap cleanup EXIT

# fetch URL FILE SHA256: download, compare with the pin, remove on a mismatch.
fetch() {
  curl -fsSL --retry 3 -o "$2" "$1" || fail "download: $1"
  [ "$(sha256_of "$2")" = "$3" ] || { rm -f "$2"; fail "$(basename "$2"): CHECKSUM MISMATCH"; }
  echo "$(basename "$2"): sha256 ${3:0:16}... matches the pin"
}

s1() {
  echo '## step 1: tools, each at a pinned release and checked against its SHA-256'
  fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" bin/kind "$KIND_SHA"
  fetch "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" bin/kubectl "$KUBECTL_SHA"
  local pt="prometheus-$PROM_V.$os-$arch"
  fetch "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/$pt.tar.gz" "dl/$pt.tar.gz" "$PROM_SHA"
  tar -xzf "dl/$pt.tar.gz" -C bin --strip-components=1 "$pt/promtool"
  chmod +x bin/kind bin/kubectl
  fetch "https://go.dev/dl/go$GO_V.$os-$arch.tar.gz" dl/go.tgz "$GO_SHA"
  tar -xzf dl/go.tgz -C "$work" && echo "go$GO_V unpacked"
  cp -R "$EX" "$work/src"
  echo
}

# Test names vary only in their timings, which are replaced so runs compare.
tidy() { sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(ok[[:space:]]+[^[:space:]]+).*/\1/'; }

s2() {
  echo '## step 2: the controller, its tests under the race detector, and what the random walks reached'
  (cd src && go mod download) || fail "go mod download"
  run <<'CMD'
(cd src && find . -name '*.go' ! -name '*_test.go' | xargs wc -l | tail -n 1; find . -name '*_test.go' | xargs wc -l | tail -n 1)
CMD
  run <<'CMD'
(cd src && go vet ./... && CGO_ENABLED=1 go test -race -count=1 -v ./internal/... 2>&1 | grep -E '^(--- |    --- FAIL|ok|FAIL)|takes [0-9]+ writes|where the walks' | tidy)
CMD
}

s3() {
  echo '## step 3 (deliberate): the same tests with the limit counted from our own objects, build tag owncount'
  run <<'CMD'
(cd src && go test -tags owncount -count=1 -run 'TestDecisions|TestStaleCache|TestRandomWalk' ./internal/repair/ 2>&1 | grep -vE '^=== ' | tidy)
CMD
}

s4() {
  echo '## step 4: one incident against a real API server (envtest), no kubelet'
  run <<'CMD'
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
CMD
  local index
  index=$(curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml | awk -v f="envtest-v$ENVTEST_K8S-$os-$arch.tar.gz:" '$1==f{getline; print $2}')
  [ "$index" = "$ENVTEST_SHA512" ] || fail "envtest-releases.yaml: HASH MISMATCH"
  echo "envtest-releases.yaml: SHA-512 ${index:0:16}... for envtest-v$ENVTEST_K8S-$os-$arch.tar.gz is the pin"
  export KUBEBUILDER_ASSETS=$(setup-envtest use "$ENVTEST_K8S" --bin-dir "$work/envtest" -p path 2>/dev/null)
  [ -x "$KUBEBUILDER_ASSETS/kube-apiserver" ] || fail "setup-envtest left no checked kube-apiserver"
  run <<'CMD'
(cd src && go test -count=1 -v -run TestAgainstAnAPIServer ./internal/repair/ 2>&1 | grep -E '^(--- |ok|FAIL)|envtest_test' | tidy)
CMD
  unset KUBEBUILDER_ASSETS
}

s5() {
  echo '## step 5: the three alert rules, checked and tested with promtool'
  run <<'CMD'
(cd src/deploy && promtool check rules alerts.rules.yml && promtool test rules alerts.test.yaml)
CMD
}

s6() {
  echo '## step 6: rebuild it. The acceptance checks fail as shipped, then pass with the sealed answer'
  run <<'CMD'
(cd src && bash rebuild/check.sh . 2>&1 | grep -vE '^=== ' | tidy; echo "exit=${PIPESTATUS[0]}")
CMD
  cp -R src rebuilt
  base64 -d < rebuilt/rebuild/answer/cancel.patch.b64 > cancel.patch || fail "the sealed answer did not decode"
  run <<'CMD'
(cd rebuilt && patch -p1 < ../cancel.patch && bash rebuild/check.sh . 2>&1 | tidy)
CMD
}

# ---- the cluster ----
s7() {
  echo '## step 7: three images and a kind cluster with three workers (etcd fsync off, lab only)'
  kind get clusters 2>/dev/null | grep -qx "$CLUSTER" && fail "a kind cluster named $CLUSTER exists; delete it first"
  local i cmd tags
  for i in $IMAGES; do
    cmd=${i#p11-19/}; cmd=${cmd%:*}; tags=""; case $i in *:owncount) tags=owncount ;; esac
    DOCKER_BUILDKIT=1 docker build -q --build-arg "CMD=$cmd" --build-arg "TAGS=$tags" -t "$i" src >/dev/null 2>build.log || { tail -20 build.log; fail "docker build $i"; }
    echo "built $i"
  done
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
  - {role: worker, image: "$NODE_IMAGE"}
  - {role: worker, image: "$NODE_IMAGE"}
  - {role: worker, image: "$NODE_IMAGE"}
YAML
  made_cluster=1
  kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s >kind-create.log 2>&1 || { tail -20 kind-create.log; fail "kind create"; }
  case "$(kubectl config current-context)" in kind-*) ;; *) fail "the kubectl context is not a kind cluster" ;; esac
  kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null || fail "nodes not Ready"
  kind load docker-image --name "$CLUSTER" $IMAGES >load.log 2>&1 || { tail -10 load.log; fail "kind load"; }
  kubectl label node $W1 $W2 $W3 $POOL=gpu >/dev/null
  run <<'CMD'
kubectl config current-context; kubectl get nodes -L repair.bookstore.example/pool
CMD
}

s8() {
  echo '## step 8: the CRD, the controller with least RBAC, the repair stand-in, and a workload with a budget'
  local api
  api=$(kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  sed "s#192\.0\.2\.1/32#$api/32#" src/deploy/controller.yaml >controller.yaml
  run <<'CMD'
kubectl apply -f src/deploy/crd.yaml && kubectl wait --for=condition=Established crd/noderepairs.repair.bookstore.example --timeout=60s
kubectl apply -f controller.yaml
CMD
  set_ctl v1 --max-out=1 --hold=20s
  kubectl -n $SYS rollout status deploy/fakerepair --timeout=180s >/dev/null || fail "fakerepair not ready"
  cat >train.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $APPS, labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $APPS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: train, namespace: $APPS}
spec:
  replicas: 3
  selector: {matchLabels: {app: train}}
  template:
    metadata: {labels: {app: train}}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      nodeSelector: {repair.bookstore.example/pool: gpu}
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - {topologyKey: kubernetes.io/hostname, labelSelector: {matchLabels: {app: train}}}
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: train
          image: $BUSYBOX # busybox 1.36
          command: ["sleep", "infinity"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: train, namespace: $APPS}
spec: {minAvailable: 2, selector: {matchLabels: {app: train}}}
YAML
  kubectl apply -f train.yaml >/dev/null
  trained
  run <<'CMD'
kubectl -n p11-19-apps get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
A=system:serviceaccount:p11-19-system:node-repair
printf 'patch nodes: ';  kubectl auth can-i patch nodes --as=$A 2>/dev/null
printf 'delete nodes: '; kubectl auth can-i delete nodes --as=$A 2>/dev/null
printf 'delete pods: ';  kubectl auth can-i delete pods -n p11-19-apps --as=$A 2>/dev/null
printf 'evict pods: ';   kubectl auth can-i create pods --subresource=eviction -n p11-19-apps --as=$A 2>/dev/null
printf 'read secrets: '; kubectl auth can-i get secrets -n p11-19-system --as=$A 2>/dev/null
CMD
}

ensure_cluster() {
  if [ "$have_cluster" = 0 ]; then s7; s8; have_cluster=1; fi
}

# set_ctl TAG ARGS...: run the controller image TAG with these flags.
set_ctl() {
  local tag=$1 args; shift
  args=$(printf '%s\n' --window=5m --drain-timeout=60s --test-timeout=90s --poll=3s "$@" | jq -R . | jq -sc .)
  kubectl -n $SYS patch deploy node-repair --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",\"value\":\"p11-19/node-repair:$tag\"},{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":$args}]" >/dev/null
  kubectl -n $SYS scale deploy node-repair --replicas=1 >/dev/null
  kubectl -n $SYS rollout status deploy/node-repair --timeout=180s >/dev/null || { kubectl -n $SYS get pods; kubectl -n $SYS logs deploy/node-repair | tail -20; fail "controller not ready"; }
}

trained() { wait_for 120 "[ \$(kubectl -n $APPS get pods -l app=train --field-selector=status.phase=Running --no-headers | wc -l) = 3 ]"; }

# signal NODE True|False [TIME]: what a detector does, a node status condition.
signal() {
  local t=${3:-$(date -u +%FT%TZ)}
  kubectl patch node "$1" --subresource=status --type=strategic -p "{\"status\":{\"conditions\":[{\"type\":\"$BAD\",\"status\":\"$2\",\"reason\":\"LabSignal\",\"message\":\"written by the lab\",\"lastTransitionTime\":\"$t\",\"lastHeartbeatTime\":\"$t\"}]}}" >/dev/null
}
# phase NODE: phase/reason of the node's repair that is not Returned.
phase() { kubectl get noderepairs -o json | jq -r --arg n "$1" '.items[] | select(.spec.nodeName==$n and .status.phase!="Returned") | "\(.status.phase // "")/\(.status.reason // "")"'; }
repairs() { kubectl get noderepairs -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason; }
taints() { kubectl get node "$1" -o json | jq -c '{node: .metadata.name, unschedulable: (.spec.unschedulable // false), taints: [(.spec.taints // [])[].key]}'; }
# watch_start / watch_show: every change of every NodeRepair, across restarts.
watch_start() { kubectl get noderepairs -w --no-headers -o custom-columns=NODE:.spec.nodeName,PHASE:.status.phase,REASON:.status.reason >watch.log 2>/dev/null & WATCH=$!; PIDS="$PIDS $WATCH"; }
watch_show() { sleep 2; kill "$WATCH" 2>/dev/null; awk '$2!="<none>" && $0!=last[$1] {print; last[$1]=$0}' watch.log; echo; }
# stats: what the repair service was asked for.
stats() {
  kubectl -n $SYS port-forward deploy/fakerepair 18081:8080 >/dev/null 2>&1 & local pf=$!
  wait_for 20 'curl -fsS http://127.0.0.1:18081/healthz'
  curl -fsS http://127.0.0.1:18081/stats | jq -c '{repairs, calls: [(.byKey // {})[] | {node, calls}]}'
  kill $pf 2>/dev/null; wait $pf 2>/dev/null
}
# restart_repair: the stand-in forgets its repairs, so the next counts start at none.
restart_repair() { kubectl -n $SYS rollout restart deploy/fakerepair >/dev/null; kubectl -n $SYS rollout status deploy/fakerepair --timeout=180s >/dev/null || fail "fakerepair"; }
# fit NODES...: the signal clears, and a person removes what is left over.
fit() {
  local n
  for n in "$@"; do signal "$n" False; done
  kubectl -n $SYS scale deploy node-repair --replicas=0 >/dev/null
  kubectl -n $SYS wait --for=delete pod -l app=node-repair --timeout=120s >/dev/null 2>&1
  kubectl delete noderepairs --all >/dev/null
  for n in "$@"; do kubectl taint node "$n" "$TAINT-" >/dev/null 2>&1; kubectl annotate node "$n" repair.bookstore.example/repair- >/dev/null 2>&1; kubectl uncordon "$n" >/dev/null 2>&1; done
}

s9() {
  ensure_cluster
  echo '## step 9: RBAC grants "patch nodes"; the admission policy says which fields. Three refused (deliberate), one allowed'
  kubectl apply -f src/deploy/policy.yaml >/dev/null || fail "policy"
  wait_for 60 "! kubectl --as=$AS patch node $W1 --dry-run=server --type=merge -p '{\"spec\":{\"unschedulable\":true}}'"
  run <<'CMD'
A=system:serviceaccount:p11-19-system:node-repair; N=p11-19-repair-worker
kubectl --as=$A patch node $N --dry-run=server --type=merge -p '{"spec":{"unschedulable":true}}'
kubectl --as=$A label node $N node-role.example.com/anything=yes --dry-run=server
kubectl --as=$A taint node $N repair.bookstore.example/repairing=true:NoExecute --dry-run=server
kubectl --as=$A taint node $N repair.bookstore.example/repairing=true:NoSchedule --dry-run=server
CMD
}

s10() {
  ensure_cluster
  echo '## step 10 (deliberate): no hold time. The condition is True for 8 seconds, once'
  set_ctl v1 --max-out=1 --hold=0s
  trained
  watch_start
  signal $W1 True; sleep 8; signal $W1 False
  wait_for 150 "kubectl get noderepairs -o jsonpath='{.items[*].status.phase}' | grep -q Returned"
  watch_show
  run <<'CMD'
kubectl -n p11-19-apps get events --field-selector reason=Killing --no-headers -o custom-columns=REASON:.reason,POD:.involvedObject.name
CMD
  kubectl delete noderepairs --all >/dev/null; trained

  echo '## step 10b: a 20 second hold. The condition flaps four times, 8 seconds True and 4 False'
  set_ctl v1 --max-out=1 --hold=20s
  local i
  for i in 1 2 3 4; do signal $W1 True; sleep 8; signal $W1 False; sleep 4; done
  run <<'CMD'
kubectl get noderepairs
CMD
  taints $W1; echo
}

s11() {
  ensure_cluster
  echo '## step 11: one incident end to end, with the controller killed while the repair runs'
  set_ctl v1 --max-out=1 --hold=20s
  trained
  restart_repair
  watch_start
  signal $W1 True
  wait_for 90 "phase $W1 | grep -q Drained"
  run <<'CMD'
kubectl get node p11-19-repair-worker -o jsonpath='{.spec.taints}{"\n"}{.metadata.annotations.repair\.bookstore\.example/repair}{"\n"}'
kubectl -n p11-19-apps get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
CMD
  run <<'CMD'
kubectl -n p11-19-system delete pod -l app=node-repair --grace-period=0 --force 2>&1 | grep -v '^Warning'
CMD
  signal $W1 False
  wait_for 180 "kubectl get noderepairs -o jsonpath='{.items[*].status.phase}' | grep -q Returned"
  echo 'every phase the NodeRepair went through, from a watch that outlived the killed controller:'
  watch_show
  run <<'CMD'
kubectl -n p11-19-system logs job/$(kubectl -n p11-19-system get jobs -o jsonpath='{.items[0].metadata.name}')
stats
CMD
  taints $W1; trained; echo
  kubectl delete noderepairs --all >/dev/null
}

s12() {
  ensure_cluster
  echo '## step 12 (deliberate): a PodDisruptionBudget that allows no eviction. The drain reaches its deadline'
  set_ctl v1 --max-out=1 --hold=10s
  trained
  restart_repair
  run <<'CMD'
kubectl -n p11-19-apps patch pdb train --type=merge -p '{"spec":{"minAvailable":3}}'
CMD
  signal $W1 True
  wait_for 180 "phase $W1 | grep -q NeedsPerson"
  run <<'CMD'
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason,MESSAGE:.status.message
kubectl -n p11-19-apps get pods --field-selector=spec.nodeName=p11-19-repair-worker
CMD
  run <<'CMD'
stats
CMD
  taints $W1; echo
  echo '## step 12b: a person fixes the budget and deletes the NodeRepair; a new one takes over the held node'
  watch_start
  run <<'CMD'
kubectl -n p11-19-apps patch pdb train --type=merge -p '{"spec":{"minAvailable":2}}'
kubectl delete noderepairs --all
CMD
  wait_for 90 "phase $W1 | grep -q Drained"
  signal $W1 False
  wait_for 150 "kubectl get noderepairs -o jsonpath='{.items[*].status.phase}' | grep -q Returned"
  watch_show
  taints $W1; trained; echo
  kubectl delete noderepairs --all >/dev/null
}

s13() {
  ensure_cluster
  echo '## step 13 (deliberate): the acceptance test fails on worker2'
  set_ctl v1 --max-out=1 --hold=10s
  trained
  kubectl -n $SYS get configmap acceptance -o yaml | sed "s/value: \"\"}/value: \"$W2\"}/" | kubectl apply -f - >/dev/null 2>&1
  run <<'CMD'
kubectl -n p11-19-system get configmap acceptance -o jsonpath='{.data.job\.yaml}' | grep 'name: FAIL_NODES'
CMD
  watch_start
  signal $W2 True
  wait_for 90 "phase $W2 | grep -q Drained"
  signal $W2 False
  wait_for 120 "phase $W2 | grep -q NeedsPerson"
  sleep 15
  watch_show
  run <<'CMD'
kubectl -n p11-19-system logs job/$(kubectl -n p11-19-system get jobs -o jsonpath='{.items[0].metadata.name}')
kubectl -n p11-19-system get jobs --no-headers | wc -l
CMD
  taints $W2; echo
  kubectl -n $SYS get configmap acceptance -o yaml | sed "s/value: \"$W2\"}/value: \"\"}/" | kubectl apply -f - >/dev/null 2>&1
  fit $W2
}

s14() {
  ensure_cluster
  echo '## step 14: a person has cordoned worker3. The controller waits, and later leaves the cordon in place'
  set_ctl v1 --max-out=1 --hold=10s
  trained
  run <<'CMD'
kubectl cordon p11-19-repair-worker3
CMD
  signal $W3 True
  wait_for 90 "phase $W3 | grep -q Suspected/Cordoned"
  run <<'CMD'
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason,MESSAGE:.status.message
CMD
  taints $W3; echo
  watch_start
  run <<'CMD'
kubectl uncordon p11-19-repair-worker3
CMD
  wait_for 90 "phase $W3 | grep -q Drained"
  run <<'CMD'
kubectl cordon p11-19-repair-worker3
CMD
  signal $W3 False
  wait_for 150 "kubectl get noderepairs -o jsonpath='{.items[*].status.phase}' | grep -q Returned"
  run <<'CMD'
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason
CMD
  watch_show
  taints $W3; echo
  fit $W3
}

# ---- twenty fake nodes ----
KNODES=$(for i in $(seq -w 1 20); do printf 'kwok-%s ' "$i"; done)

s15() {
  ensure_cluster
  echo '## step 15: KWOK and twenty fake nodes in a second pool (no kubelet; nothing runs on them)'
  local u=https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK_V
  fetch "$u/kwok.yaml" kwok/kwok.yaml "$KWOK_YAML_SHA"
  fetch "$u/stage-fast.yaml" kwok/stage-fast.yaml "$KWOK_STAGE_SHA"
  # The release's own files, moved to a restricted namespace with the image by digest (as in lab 12-25).
  cat >kwok/config-patch.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: kwok, namespace: kube-system}
data:
  kwok.yaml: |
    apiVersion: config.kwok.x-k8s.io/v1alpha1
    kind: KwokConfiguration
    options:
      enableCRDs: [Stage, Metric, Attach, ClusterAttach, Exec, ClusterExec, Logs, ClusterLogs, PortForward, ClusterPortForward, ResourceUsage, ClusterResourceUsage]
      manageAllNodes: false
      manageNodesWithAnnotationSelector: 'kwok.x-k8s.io/node=fake'
      nodeLeaseDurationSeconds: 40
      nodeLeaseParallelism: 8
      podPlayStageParallelism: 8
      nodePlayStageParallelism: 8
      nodePort: 10247
      cidr: 10.0.0.0/24
YAML
  cat >kwok/kustomization.yaml <<YAML
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p11-19-kwok
resources: [kwok.yaml]
images:
  - {name: registry.k8s.io/kwok/kwok, digest: "${KWOK_IMG#*@}"}
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p11-19-kwok}
  - target: {kind: Deployment, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/template/spec/containers/0/args, value: ["--config=/etc/kwok/kwok.yaml", "--node-ip=\$(POD_IP)"]}
      - {op: replace, path: /spec/template/spec/containers/0/volumeMounts, value: [{name: kwok-config, mountPath: /etc/kwok, readOnly: true}, {name: tmp, mountPath: /tmp}]}
      - {op: add, path: /spec/template/spec/volumes/-, value: {name: tmp, emptyDir: {}}}
      - {op: add, path: /spec/template/spec/automountServiceAccountToken, value: true}
      - {op: add, path: /spec/template/spec/securityContext, value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}}
      - {op: add, path: /spec/template/spec/containers/0/securityContext, value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}}
      - {op: add, path: /spec/template/spec/containers/0/resources, value: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}}
YAML
  kubectl create namespace p11-19-kwok >/dev/null
  kubectl label namespace p11-19-kwok pod-security.kubernetes.io/enforce=restricted >/dev/null
  { kubectl apply -k kwok && kubectl apply -f kwok/stage-fast.yaml && kubectl -n p11-19-kwok rollout status deploy/kwok-controller --timeout=180s; } >kwok.log 2>&1 || { tail -10 kwok.log; fail "kwok"; }
  local n
  for n in $KNODES; do cat <<YAML
---
apiVersion: v1
kind: Node
metadata:
  name: $n
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, $POOL: kwok, kubernetes.io/hostname: $n, kubernetes.io/os: linux, kubernetes.io/arch: amd64}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
YAML
  done >nodes.yaml
  kubectl apply -f nodes.yaml >/dev/null
  wait_for 120 "[ \$(kubectl get nodes -l type=kwok --no-headers | grep -c ' Ready') = 20 ]"
  # Repairs now take an hour, so a node that is taken out stays out.
  kubectl -n $SYS patch deploy fakerepair --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/args","value":["--delay=1h"]}]' >/dev/null
  kubectl -n $SYS rollout status deploy/fakerepair --timeout=180s >/dev/null
  run <<'CMD'
kubectl get nodes -l type=kwok --no-headers | awk '{print $2}' | sort | uniq -c
CMD
  have_kwok=1
}
ensure_kwok() { [ "$have_kwok" = 1 ] || s15; }

first() { echo $KNODES | tr ' ' '\n' | head -n "$1"; }
# burst N: N nodes turn bad with one and the same transition time.
burst() { local t n; t=$(date -u +%FT%TZ); for n in $(first "$1"); do signal "$n" True "$t"; done; }
# tally: the pool's nodes that are out, and its repairs by phase and reason.
tally() {
  kubectl get nodes -l $POOL=kwok -o json | jq -r --arg k "$TAINT" '"nodes out: \([.items[] | select(.spec.unschedulable or any(.spec.taints[]?; .key==$k))] | length) of \(.items|length) (held by the controller: \([.items[] | select(any(.spec.taints[]?; .key==$k))] | length), cordoned by a person: \([.items[] | select(.spec.unschedulable)] | length))"'
  kubectl get noderepairs -o json | jq -r '[.items[] | "\(.status.phase // "new")/\(.status.reason // "")"] | group_by(.) | map("  \(length) \(.[0])") | .[]'
}
settle() { sleep 25; }
clear_kwok() { fit $KNODES; }

s16() {
  ensure_kwok
  echo '## step 16: the limit is 10% of 20 nodes. A person cordons one node, then five others turn bad'
  clear_kwok
  set_ctl v1 --max-out=10% --hold=10s
  run <<'CMD'
kubectl cordon kwok-20
CMD
  burst 5; settle
  run <<'CMD'
tally
CMD
  run <<'CMD'
kubectl get noderepairs -o json | jq -r '.items[] | select(.status.reason=="Limit") | .status.message' | head -n 1
CMD
}

s17() {
  ensure_kwok
  echo '## step 17 (deliberate): the same events with the limit counted from the controller'"'"'s own objects (build tag owncount)'
  clear_kwok
  set_ctl owncount --max-out=10% --hold=10s
  kubectl cordon kwok-20 >/dev/null
  burst 5; settle
  run <<'CMD'
tally
CMD
  echo '## step 17b: the wrong count again with no person involved, so that only its own lagging cache can mislead it'
  clear_kwok
  set_ctl owncount --max-out=10% --hold=10s
  burst 5; settle
  run <<'CMD'
tally
CMD
}

s18() {
  ensure_kwok
  echo '## step 18: twelve of twenty nodes turn bad at once. The breaker (30%) stops the controller'
  clear_kwok
  set_ctl v1 --max-out=10% --hold=10s
  burst 12; settle
  run <<'CMD'
tally
kubectl get noderepairs -o json | jq -r '.items[0].status.message'
CMD
  kubectl -n $SYS port-forward deploy/node-repair 18080:8080 >/dev/null 2>&1 & local pf=$!
  wait_for 20 'curl -fsS http://127.0.0.1:18080/metrics'
  run <<'CMD'
curl -fsS http://127.0.0.1:18080/metrics | grep '^noderepair_.*"kwok"'
CMD
  kill $pf 2>/dev/null; wait $pf 2>/dev/null
  echo '## step 18b (deliberate): the same twelve with the breaker off (--breaker-percent=0)'
  clear_kwok
  set_ctl v1 --max-out=10% --hold=10s --breaker-percent=0
  burst 12; settle
  run <<'CMD'
tally
CMD
}

s19() {
  ensure_cluster
  echo '## step 19: footprint with everything running'
  run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(kind get nodes --name p11-19-repair)
docker exec p11-19-repair-control-plane sh -c 'crictl stats -o json' | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-19")) | "\(.attributes.labels["io.kubernetes.pod.name"] | sub("-[a-z0-9]+-[a-z0-9]+$"; "")): \((.memory.workingSetBytes.value|tonumber)/1048576|floor) MiB"'
for n in $(kind get nodes --name p11-19-repair | sort); do echo "$n peak: $(( $(docker exec $n cat /sys/fs/cgroup/memory.peak) / 1048576 )) MiB"; done
cat /proc/pressure/memory
CMD
}

steps=${LAB_ONLY:-2 3 4 5 6 9 10 11 12 13 14 16 17 18 19}
s1
for n in $steps; do "s$n"; done
echo '## end: the cluster, the images and the work directory are removed by the script'
