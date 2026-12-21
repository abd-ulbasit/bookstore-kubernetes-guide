#!/usr/bin/env bash
# Chapter 11.17: controllers for external systems. Tier A (kind).
#
# A CloudBucket controller (examples/external-controller) keeps a bucket in a
# fake cloud API that lives in the cluster and has the faults a real one has:
# creates that finish later (an operation to poll), reads that lag writes, 429s
# past a request rate, a share of 500s, and an outage switch. The API is a lab
# fixture written for this chapter; nothing here talks to a real cloud.
#
# Part A needs no cluster. It installs a pinned Go toolchain, fetches envtest
# (a real kube-apiserver and etcd, no kubelet) with setup-envtest, runs the
# fake API's own tests, then the controller's tests against envtest: a create
# through the operation, the controller killed between the create and the
# status write (with and without an idempotency key), adoption by tag, both
# deletion policies, a delete while the API is down, 429 and its backoff, a
# bucket deleted behind the controller's back, and drift.
#
# Part B makes its own one-node kind cluster, p11-17-ctl, builds the fake API
# and the controller as two images from one multi-stage Dockerfile, and runs
# the same faults in the cluster: a create reaching Ready, adoption, the
# controller killed after the create (duplicate without the key, none with it),
# a 429 storm with the work queue's backoff and then without it (deliberate),
# a bucket deleted outside the cluster under both policies, drift, a delete
# while the API is down (the finalizer holds), and Orphan followed by adoption.
#
# Run this ONLY on a machine you own. It never reaches a cloud account. The
# kind cluster is made and deleted by the script, its etcd has unsafe-no-fsync
# (the cluster is disposable; never set that on one whose data you need), and
# the PodSecurity admission config is that of
# examples/security-lab/kind/cluster-restricted-default.yaml. Namespaces
# p11-17-cloud, p11-17-ctl and p11-17-apps are labelled restricted; both images
# are FROM scratch and run as 65532 with the section 1 baseline. The fake API's
# control panel listens on the Pod's loopback only and the script reaches it
# with kubectl port-forward. It refuses to start if a kind cluster named
# p11-17-ctl or an image tagged fakecloud:v1 or bucket-controller:v1 exists
# here, because it removes them on exit.
#
# Tools are downloaded at pinned releases and checked against SHA-256 (Go,
# kind). For envtest, the script compares the index's SHA-512 for this host's
# tarball with a pin; setup-envtest then checks the tarball it downloads
# against the index. Hosts supported: linux-amd64 and darwin-arm64.
# Steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

GO_V=1.26.12 KIND_V=v0.33.0 SETUP_ENVTEST_V=v0.25.3 ENVTEST_K8S=1.37.0
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CLUSTER=p11-17-ctl CLOUD=p11-17-cloud CTL=p11-17-ctl APPS=p11-17-apps
PF_API=18943 PF_ADMIN=18944

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
EX="$REPO/full-guide/examples/external-controller"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] && [ -f "$EX/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v kubectl >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || { echo "kubectl and curl are needed" >&2; exit 2; }
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^$CLUSTER-control-plane\$"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2
fi
for t in fakecloud:v1 bucket-controller:v1; do
  if docker image inspect "$t" >/dev/null 2>&1; then
    echo "refusing to run: the image $t already exists here, and this script removes it on exit; remove or retag it first" >&2; exit 2
  fi
done

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
                ENVTEST_SHA512=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a ;;
  darwin-arm64) GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f
                ENVTEST_SHA512=fb38cfacdd71b5e97a4d4cceac861af5f55069cf783f0e49cf181bfc32eb3e557c2091a534dc5d38f1b92c5ba142bc1979f215a5385b3630ea6a661be6fa161b ;;
  *) echo "unsupported host $os-$arch (linux-amd64 and darwin-arm64 are pinned)" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin dl
export KUBECONFIG="$work/kubeconfig" PATH="$work/bin:$PATH"
export GOROOT="$work/go" GOPATH="$work/gopath" GOBIN="$work/bin" GOCACHE="$work/gocache" GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org
export PATH="$GOROOT/bin:$PATH"
made=0
cleanup() {
  [ -n "$PF1" ] && kill "$PF1" 2>/dev/null
  [ -n "$PF2" ] && kill "$PF2" 2>/dev/null
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if [ "$made" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker rmi fakecloud:v1 bucket-controller:v1 >/dev/null 2>&1
  cd / && chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"
}
trap cleanup EXIT

# fail MESSAGE: a silent check that does not hold stops the script here, before
# the artefact is used. The EXIT trap above still cleans up.
fail() { echo "FAILED: $*" >&2; exit 1; }

# fetch URL FILE SHA256: download, check, say so.
fetch() {
  curl -fsSL --retry 3 -o "$2" "$1" || { echo "download failed: $1" >&2; exit 2; }
  if [ "$(sha256_of "$2")" = "$3" ]; then echo "$(basename "$2"): sha256 ${3:0:16}... matches the pin"
  else echo "$(basename "$2"): CHECKSUM MISMATCH" >&2; exit 2; fi
}

echo '## step 1: tools, each at a pinned release and checked against its SHA-256'
fetch "https://go.dev/dl/go$GO_V.$os-$arch.tar.gz" dl/go.tgz "$GO_SHA"
tar -xzf dl/go.tgz -C "$work" && echo "go$GO_V unpacked"
if command -v kind >/dev/null 2>&1 && kind version 2>/dev/null | grep -q " $KIND_V "; then echo "kind $KIND_V is on the machine"
else fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" bin/kind "$KIND_SHA"; chmod +x bin/kind; fi
echo
run <<'CMD'
go version; kind version; kubectl version --client | head -1
CMD
cp -R "$EX" src
run <<'CMD'
(cd src && go mod verify)
CMD
(cd src && go mod verify) >/dev/null 2>&1 || fail "go mod verify: a module does not match go.sum"

echo '## part A: envtest, no cluster'
echo '## step 2: setup-envtest lists Kubernetes 1.37 binaries for darwin-arm64 (a Mac) and fetches this host'"'"'s'
run <<'CMD'
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
CMD
run <<'CMD'
setup-envtest list --os darwin --arch arm64 --bin-dir envtest | head -3
CMD
index=$(curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml | awk -v f="envtest-v$ENVTEST_K8S-$os-$arch.tar.gz:" '$1==f{getline; print $2}')
if [ "$index" = "$ENVTEST_SHA512" ]; then echo "envtest-releases.yaml: the index lists SHA-512 ${index:0:16}... for envtest-v$ENVTEST_K8S-$os-$arch.tar.gz, the same as the pin"
else echo "envtest-releases.yaml: HASH MISMATCH" >&2; exit 2; fi
echo
export KUBEBUILDER_ASSETS=$(setup-envtest use "$ENVTEST_K8S" --bin-dir "$work/envtest" -p path 2>/dev/null)
[ -x "$KUBEBUILDER_ASSETS/kube-apiserver" ] || fail "setup-envtest did not leave a checked kube-apiserver at $KUBEBUILDER_ASSETS"
run <<'CMD'
ls "$KUBEBUILDER_ASSETS" && "$KUBEBUILDER_ASSETS/kube-apiserver" --version
CMD

# gt PACKAGE: go test, with the log shortened: timings become (Ns) and the
# generated namespace names (t-xxxxx) are made the same on every run.
gt() { (cd src && go test "$1" -v -count=1 2>&1 | grep -E '^( *=== RUN| *--- |  *[a-z]+_test|PASS|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/t-[a-z0-9]{5}/t-xxxxx/g; s/^ok.*/ok (package)/'); }

echo '## step 3: the fake API tests: an asynchronous create, a lagging read, a replayed key, 429, 500 and an outage'
run <<'CMD'
gt ./internal/fakecloud/
CMD

echo '## step 4: the controller tests against a real API server, with the fake API in the same process'
run <<'CMD'
gt ./internal/bucket/
CMD

echo '## part B: a one-node kind cluster of this lab'"'"'s own'
cat > kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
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
YAML
made=1
echo '## step 5: create the cluster and check the context'
echo "$ kind create cluster --config kind.yaml"
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=300s 2>&1 | sed 's/^/  /'
echo
node=$CLUSTER-control-plane
# A sample of the node container's memory every 5 seconds, for the footprint at the end.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$node" 2>/dev/null | cut -d/ -f1; sleep 5; done ) > memlog &
SAMPLER=$!

echo '## step 6: build the two images from one multi-stage Dockerfile and load them'
for c in fakecloud bucket-controller; do
  docker build -q -t $c:v1 --build-arg CMD=$c src >/dev/null && kind load docker-image $c:v1 --name "$CLUSTER" >/dev/null 2>&1
done
run <<'CMD'
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -E '^(fakecloud|bucket-controller):v1' | sort
CMD

# Helpers the commands below use.
# admin METHOD PATH: the fake API's control panel, through a port-forward to the Pod's loopback.
admin() { curl -fsS -X "$1" "http://127.0.0.1:$PF_ADMIN$2"; }
# cbs [ARGS]: the CloudBuckets of the lab namespace, with the columns that matter.
cbs() { kubectl -n $APPS get cb "$@" -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,REASON:.status.conditions[?(@.type=="Ready")].reason,EXTERNAL:.status.externalID,INCARNATION:.status.incarnation'; }
# evs NAME: the events of one CloudBucket, oldest first.
evs() { kubectl -n $APPS get events --field-selector involvedObject.name="$1" --sort-by=.metadata.creationTimestamp -o custom-columns='TYPE:.type,REASON:.reason,MESSAGE:.message'; }
# await NAME SECONDS: print each change of external ID, operation and Ready until Ready=True.
await() {
  local n=$2 prev='' line
  while [ "$n" -gt 0 ]; do
    line=$(kubectl -n $APPS get cb "$1" -o jsonpath='{.status.externalID}{" op="}{.status.operationID}{" Ready="}{.status.conditions[?(@.type=="Ready")].status}{"/"}{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null)
    [ "$line" != "$prev" ] && echo "t+$(( $2 - n ))s  $line"
    prev=$line; case $line in *Ready=True/*) return 0 ;; esac
    sleep 1; n=$((n - 1))
  done
  echo "not Ready after $2 seconds"; return 1
}
# ctl_args FLAG...: replace the controller's arguments and wait for the roll-out.
ctl_args() {
  local j; j=$(printf '"%s",' "$@")
  kubectl -n $CTL patch deploy bucket-controller --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":[${j%,}]}]" >/dev/null &&
    kubectl -n $CTL rollout status deploy/bucket-controller --timeout=120s | tail -1
}
# apilog PATTERN: lines of the fake API's own log that match, without the log's prefix and with the idempotency keys shortened.
apilog() { kubectl -n $CLOUD logs deploy/fakecloud | grep -E "$1" | sed -E 's/^time=([0-9:.]+) level=INFO msg=request /\1 /; s/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<uid>/g'; }
# until_true SECONDS CMD: run CMD every second until it succeeds.
until_true() { local n=$1; shift; while [ "$n" -gt 0 ]; do eval "$*" >/dev/null 2>&1 && return 0; sleep 1; n=$((n - 1)); done; return 1; }
# ready_count LABEL: how many CloudBuckets with that label are Ready.
ready_count() { kubectl -n $APPS get cb -l "$1" -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c True; }
ARGS="--watch-namespace=p11-17-apps --resync=10s"

echo '## step 7: install the CRD, the fake API and the controller; the API token is a Secret in both namespaces'
TOKEN=$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32)
run <<'CMD'
kubectl apply -f src/deploy/crd.yaml -f src/deploy/cloud.yaml -f src/deploy/controller.yaml
CMD
run <<'CMD'
for ns in $CLOUD $CTL; do kubectl -n $ns create secret generic cloud-token --from-literal=token="$TOKEN"; done
CMD
run <<'CMD'
kubectl -n $CLOUD rollout status deploy/fakecloud --timeout=180s && kubectl -n $CTL rollout status deploy/bucket-controller --timeout=180s
CMD
kubectl -n $CLOUD port-forward deploy/fakecloud $PF_API:8080 >/dev/null 2>&1 & PF1=$!
kubectl -n $CLOUD port-forward deploy/fakecloud $PF_ADMIN:8081 >/dev/null 2>&1 & PF2=$!
until_true 30 "admin GET /admin/faults" || fail "the control panel did not answer through the port-forward"
run <<'CMD'
kubectl -n $CLOUD get deploy,svc,networkpolicy -o name
CMD
run <<'CMD'
admin GET /admin/faults
CMD

echo '## step 8 (deliberate): the API refuses a call without the token, and with a wrong one'
run <<'CMD'
curl -s -o /dev/null -w 'no token:    %{http_code}\n' http://127.0.0.1:$PF_API/v1/buckets
curl -s -o /dev/null -w 'wrong token: %{http_code}\n' -H 'Authorization: Bearer not-the-token' http://127.0.0.1:$PF_API/v1/buckets
curl -s -o /dev/null -w 'right token: %{http_code}\n' -H "Authorization: Bearer $TOKEN" http://127.0.0.1:$PF_API/v1/buckets
CMD

echo '## step 8b: what the controller'"'"'s ServiceAccount may do in the namespace it watches'
run <<'CMD'
for v in "get secrets" "delete cloudbuckets" "patch cloudbuckets" "patch cloudbuckets/status" "create events.events.k8s.io"; do
  printf '%-28s %s\n' "$v" "$(kubectl auth can-i $v -n $APPS --as=system:serviceaccount:$CTL:bucket-controller)"
done
CMD

echo '## step 9: a CloudBucket reaches Ready through the asynchronous operation'
run <<'CMD'
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: books
spec:
  retentionDays: 30
YAML
CMD
run <<'CMD'
await books 60
CMD
run <<'CMD'
cbs books
evs books
CMD
run <<'CMD'
apilog 'POST|buckets/bkt-1' | head -12
CMD

echo '## step 10: adopt a bucket that already exists, by its tag'
run <<'CMD'
admin POST '/admin/stats/reset'
admin POST '/admin/buckets?name=legacy&retentionDays=45&tag=lab.bookstore.example/owner=p11-17-apps/legacy'
CMD
run <<'CMD'
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: legacy
spec:
  retentionDays: 45
  adoptExisting: true
YAML
CMD
run <<'CMD'
await legacy 40
cbs legacy
evs legacy
CMD
run <<'CMD'
admin GET /admin/stats
CMD

# crash_case NAME: apply a CloudBucket that may adopt, wait for the controller to be killed once, right
# after the create is accepted, and for the restarted controller to write an external ID.
crash_case() {
  kubectl -n $APPS apply -f - <<YAML
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: $1
spec:
  retentionDays: 30
  adoptExisting: true
YAML
  until_true 90 "[ \"\$(kubectl -n $CTL get pod -l app=bucket-controller -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')\" = 1 ]" || echo "the controller was not killed"
  until_true 90 "[ -n \"\$(kubectl -n $APPS get cb $1 -o jsonpath='{.status.externalID}')\" ]" || echo "no external ID after the restart"
}

echo '## step 11 (deliberate): no idempotency key; the controller is killed after the create and before the status write'
run <<'CMD'
ctl_args $ARGS --idempotency=false --crash-once-after-create=/tmp/crashed
CMD
run <<'CMD'
admin POST '/admin/faults?readLag=20s'
admin POST '/admin/stats/reset'
CMD
run <<'CMD'
crash_case dup
CMD
run <<'CMD'
kubectl -n $CTL logs deploy/bucket-controller --previous | grep 'crash hook'
kubectl -n $CTL get pod -l app=bucket-controller -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount'
CMD
run <<'CMD'
cbs dup
admin GET /admin/buckets | grep 'name=dup'
CMD
run <<'CMD'
apilog 'created|matched' | tail -4
CMD
echo '## step 11, the cost: deleting the CloudBucket removes the bucket its status names, and the other one stays'
run <<'CMD'
admin POST '/admin/faults?readLag=2s'
kubectl -n $APPS delete cb dup --wait=true --timeout=120s
CMD
run <<'CMD'
admin GET /admin/buckets | grep 'name=dup'
CMD
run <<'CMD'
for id in $(admin GET /admin/buckets | awk '/name=dup/{print $1}'); do admin DELETE /admin/buckets/$id; done
CMD

echo '## step 12: the same kill with the idempotency key; the second create is a replay'
run <<'CMD'
ctl_args $ARGS --idempotency=true --crash-once-after-create=/tmp/crashed
CMD
run <<'CMD'
admin POST '/admin/faults?readLag=20s'
admin POST '/admin/stats/reset'
CMD
run <<'CMD'
crash_case once
CMD
run <<'CMD'
kubectl -n $CTL logs deploy/bucket-controller --previous | grep 'crash hook'
kubectl -n $CTL get pod -l app=bucket-controller -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount'
CMD
run <<'CMD'
cbs once
admin GET /admin/buckets | grep 'name=once'
admin GET /admin/stats
CMD
run <<'CMD'
apilog 'created|replay|matched' | tail -4
CMD
run <<'CMD'
admin POST '/admin/faults?readLag=2s'
await once 60
CMD
run <<'CMD'
kubectl -n $APPS delete cb once --wait=true --timeout=120s
admin GET /admin/buckets | grep -c 'name=once'
CMD

# storm: twelve CloudBuckets at once; print the time to all Ready and what the API saw.
storm() {
  local i t0=$SECONDS
  for i in $(seq -w 1 12); do
    printf 'apiVersion: lab.bookstore.example/v1alpha1\nkind: CloudBucket\nmetadata:\n  name: storm-%s\n  labels: {batch: storm}\nspec:\n  retentionDays: 30\n---\n' "$i"
  done | kubectl -n $APPS apply -f - >/dev/null
  until_true 240 "[ \"\$(ready_count batch=storm)\" = 12 ]" || echo "not all Ready in 240 seconds"
  echo "all $(ready_count batch=storm) Ready after $((SECONDS - t0)) seconds"
}
unstorm() { kubectl -n $APPS delete cb -l batch=storm --wait=true --timeout=240s | tail -1; }
# spread: the bucket or operation the API refused most often, with the seconds between its first eight refusals.
spread() {
  local p; p=$(apilog 'status=429' | grep -oE 'path=/v1/[a-z]+/[a-z]+-[0-9]+' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')
  echo "refused most: ${p#path=}"
  apilog "$p status=429" 2>/dev/null | head -8 | awk '{split($1,a,":"); t=a[1]*3600+a[2]*60+a[3]; printf "  %s  %+.2fs\n", $1, (NR>1 ? t-prev : 0); prev=t}'
}

echo '## step 13: a 429 storm: twelve CloudBuckets at once against an API that allows 4 requests a second'
run <<'CMD'
ctl_args $ARGS
admin POST '/admin/faults?reset=1&opDelay=3s&readLag=2s&ratePerSec=4&burst=4&error500Pct=10'
admin POST '/admin/stats/reset'
CMD
run <<'CMD'
storm
admin GET /admin/stats
CMD
run <<'CMD'
spread
CMD
run <<'CMD'
kubectl -n $APPS get events -o custom-columns='REASON:.reason' --no-headers | sort | uniq -c | sort -rn | head -5
CMD
run <<'CMD'
admin POST '/admin/faults?ratePerSec=0&error500Pct=0'
unstorm
CMD
echo '## step 13 (deliberate): the same storm with the backoff off: a 429 is retried after 100 milliseconds'
run <<'CMD'
ctl_args $ARGS --backoff=false
admin POST '/admin/faults?opDelay=3s&readLag=2s&ratePerSec=4&burst=4&error500Pct=10'
admin POST '/admin/stats/reset'
CMD
run <<'CMD'
storm
admin GET /admin/stats
CMD
run <<'CMD'
spread
CMD
run <<'CMD'
admin POST '/admin/faults?ratePerSec=0&error500Pct=0'
unstorm
ctl_args $ARGS
CMD

echo '## step 14: a bucket deleted outside the cluster: Recreate makes a new one, Report says so and leaves it'
run <<'CMD'
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: gone-recreate
spec: {retentionDays: 30, onExternalDelete: Recreate}
---
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: gone-report
spec: {retentionDays: 30, onExternalDelete: Report}
YAML
CMD
await gone-recreate 60 >/dev/null; await gone-report 60 >/dev/null
REC=$(kubectl -n $APPS get cb gone-recreate -o jsonpath='{.status.externalID}') REP=$(kubectl -n $APPS get cb gone-report -o jsonpath='{.status.externalID}')
run <<'CMD'
cbs gone-recreate gone-report
CMD
run <<'CMD'
admin POST '/admin/stats/reset'
admin DELETE /admin/buckets/$REC; admin DELETE /admin/buckets/$REP
CMD
until_true 90 "[ \"\$(kubectl -n $APPS get cb gone-recreate -o jsonpath='{.status.incarnation}')\" = 1 ]"
until_true 60 "[ \"\$(kubectl -n $APPS get cb gone-report -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = ExternalResourceMissing ]"
run <<'CMD'
await gone-recreate 60
cbs gone-recreate gone-report
admin GET /admin/stats
CMD
run <<'CMD'
evs gone-recreate
CMD
run <<'CMD'
evs gone-report
CMD

echo '## step 15: drift: someone changes retentionDays in the cloud, and the next resync sets it back'
BOOKS=$(kubectl -n $APPS get cb books -o jsonpath='{.status.externalID}')
run <<'CMD'
admin PATCH "/admin/buckets/$BOOKS?retentionDays=1"
admin GET /admin/buckets | grep "^$BOOKS "
CMD
until_true 60 "admin GET /admin/buckets | grep \"^$BOOKS \" | grep -q retentionDays=30"
run <<'CMD'
admin GET /admin/buckets | grep "^$BOOKS "
evs books | grep -E 'TYPE|Drift'
CMD

echo '## step 16: deleted while the API is down (deliberate): the finalizer holds until the API answers'
run <<'CMD'
admin POST '/admin/faults?down=true'
kubectl -n $APPS delete cb books --wait=false
CMD
sleep 12
run <<'CMD'
echo "deletionTimestamp: $(kubectl -n $APPS get cb books -o jsonpath='{.metadata.deletionTimestamp}' | sed -E 's/.+/set/')"
kubectl -n $APPS get cb books -o jsonpath='finalizers: {.metadata.finalizers}{"\nSynced: "}{.status.conditions[?(@.type=="Synced")].reason}{": "}{.status.conditions[?(@.type=="Synced")].message}{"\n"}'
CMD
run <<'CMD'
evs books | grep -E 'TYPE|DeleteFailed' | head -3
CMD
run <<'CMD'
admin POST '/admin/faults?down=false'
kubectl -n $APPS wait --for=delete cb/books --timeout=120s
CMD
run <<'CMD'
admin GET /admin/buckets | grep -c "^$BOOKS "
apilog 'DELETE' | tail -3
evs books | grep -E 'TYPE|Deleted'
CMD

echo '## step 17: policy Orphan leaves the bucket, with its owner tag; a new CloudBucket adopts it'
run <<'CMD'
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: keep
spec:
  retentionDays: 30
  deletionPolicy: Orphan
YAML
CMD
run <<'CMD'
await keep 60
KEEP=$(kubectl -n $APPS get cb keep -o jsonpath='{.status.externalID}')
kubectl -n $APPS delete cb keep --wait=true --timeout=120s
CMD
run <<'CMD'
admin GET /admin/buckets | grep "^$KEEP "
evs keep
CMD
run <<'CMD'
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: keep
spec:
  retentionDays: 30
  adoptExisting: true
YAML
CMD
run <<'CMD'
await keep 40
cbs keep
echo "the same bucket again: $([ "$(kubectl -n $APPS get cb keep -o jsonpath='{.status.externalID}')" = "$KEEP" ] && echo yes || echo no)"
CMD

echo '## step 18: the footprint, and the clean up'
run <<'CMD'
docker stats --no-stream --format 'node container: {{.MemUsage}} of memory, {{.CPUPerc}} CPU' $node
CMD
run <<'CMD'
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
CMD
run <<'CMD'
echo "peak node memory in $(wc -l < memlog | tr -d ' ') samples, 5 s apart: $(awk '{v=$1; if (v ~ /GiB/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); if (v+0>m) m=v+0} END{printf "%.0f MiB", m}' memlog)"
CMD
run <<'CMD'
kubectl -n $APPS delete cb --all --wait=true --timeout=180s | tail -1
admin GET /admin/buckets | tail -1
CMD
