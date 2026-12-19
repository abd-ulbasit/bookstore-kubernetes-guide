#!/usr/bin/env bash
# Chapter 11.14: controller engineering, tested two ways. Tier A (kind).
#
# Part A needs no cluster. It installs a pinned Go toolchain, fetches envtest
# (a real kube-apiserver and etcd, no kubelet) with setup-envtest, and runs the
# unit tests of a small controller (examples/controller-engineering): owner
# references, a finalizer, idempotence, a hand edit repaired, and how often a
# cached read right after a write misses it. Then the same tests with a planted
# bug (build tag "bug": no requeue while a Secret is missing). It then checks the
# manifests offline with kubeconform, including two deliberate failures.
#
# Part B makes its own one-node kind cluster, p11-14-ctl, builds three images of
# the controller from its multi-stage Dockerfile (v1, v2, and v2 with the bug), loads them, and runs Chainsaw:
# an upgrade test (v1 objects adopted by v2), the pass tests, and the planted bug
# caught. It then shows leader handover with and without release-on-cancel
# (both are clean exits; no crash is simulated), the secure metrics endpoint
# (refused without a token), a client-go tool and the same tool in Python, and
# a stale write refused with 409. Two steps show the controller refusing to be
# a confused deputy: a Shelf that names a Secret that has not opted in (step
# 12b), and a Shelf named after a ConfigMap that it does not control, deleted
# while the ConfigMap stays (step 12c). It refuses to start if an image tagged
# shelf-controller:v1, :v2 or :v2-bug is already in the local Docker image store,
# and on exit it removes those three images it built.
#
# Run this ONLY on a machine you own. It never reaches a cloud account. The
# kind cluster is made and deleted by the script, its etcd has unsafe-no-fsync
# (the cluster is disposable; never set that on one whose data you need), and
# the PodSecurity admission config is that of
# examples/security-lab/kind/cluster-restricted-default.yaml. Namespaces
# p11-14-ctl and p11-14-apps are labelled restricted; the controller image is
# FROM scratch and runs as 65532 with the section 1 baseline.
#
# Tools are downloaded at pinned releases and checked against SHA-256 (Go,
# kind, Chainsaw, kubeconform) and against pip hashes (--require-hashes). For
# envtest, the script compares the index's SHA-512 for this host's tarball with
# a pin; setup-envtest then checks the tarball it downloads against the index.
# Hosts supported: linux-amd64 and darwin-arm64.
# Steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

GO_V=1.26.12 KIND_V=v0.33.0 CHAINSAW_V=v0.2.15 KUBECONFORM_V=v0.8.0
SETUP_ENVTEST_V=v0.25.3 ENVTEST_K8S=1.37.0 K8S_SCHEMA=1.37.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CLUSTER=p11-14-ctl CTL=p11-14-ctl APPS=p11-14-apps

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
EX="$REPO/full-guide/examples/controller-engineering"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] && [ -f "$EX/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v kubectl >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || { echo "kubectl and curl are needed" >&2; exit 2; }
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^$CLUSTER-control-plane\$"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2
fi

for t in v1 v2 v2-bug; do
  if docker image inspect "shelf-controller:$t" >/dev/null 2>&1; then
    echo "refusing to run: the image shelf-controller:$t already exists here, and this script removes it on exit; remove or retag it first" >&2; exit 2
  fi
done

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d CHAINSAW_SHA=295d226c89f126c0a97775d364be149f47a810c8a3f9829ee410583d0c1abe3c KUBECONFORM_SHA=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
                ENVTEST_SHA512=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a ;;
  darwin-arm64) GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f CHAINSAW_SHA=502bef17dd822217e82590e9ccf01c1e26a56b3fa34a835789b9af73e82a169a KUBECONFORM_SHA=f84f4dfbebf4a6b0b230385fa065a39ea35e02608c2b50d025dcf64775a69d67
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
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
  if [ "$made" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker rmi shelf-controller:v1 shelf-controller:v2 shelf-controller:v2-bug >/dev/null 2>&1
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
fetch "https://github.com/kyverno/chainsaw/releases/download/$CHAINSAW_V/chainsaw_${os}_$arch.tar.gz" dl/chainsaw.tgz "$CHAINSAW_SHA"
tar -xzf dl/chainsaw.tgz -C bin chainsaw
fetch "https://github.com/yannh/kubeconform/releases/download/$KUBECONFORM_V/kubeconform-$os-$arch.tar.gz" dl/kubeconform.tgz "$KUBECONFORM_SHA"
tar -xzf dl/kubeconform.tgz -C bin kubeconform
if command -v kind >/dev/null 2>&1 && kind version 2>/dev/null | grep -q " $KIND_V "; then echo "kind $KIND_V is on the machine"
else fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" bin/kind "$KIND_SHA"; chmod +x bin/kind; fi
echo
run <<'CMD'
go version; kind version; chainsaw version; kubeconform -v; kubectl version --client | head -1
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

echo '## step 3: the unit tests against a real API server'
run <<'CMD'
(cd src && go test ./internal/shelf/ -v -count=1 2>&1 | grep -E '^(=== RUN|--- |    shelf_test|PASS|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^ok.*/ok (package)/')
CMD

echo '## step 4 (deliberate): the same tests with the planted bug, build tag bug; the Secret that arrives later is never noticed'
run <<'CMD'
(cd src && go test -tags bug ./internal/shelf/ -run 'TestSecretArrivesLater' -v -count=1 2>&1 | grep -E '^(=== RUN|--- |    shelf_test|FAIL|ok)' | cut -c1-210)
CMD

echo '## step 5: kubeconform checks the manifests offline against the Kubernetes 1.37.2 schemas'
mkdir schemas
(cd src && go run ./cmd/crd2schema deploy/crd.yaml 2>&1 | grep -v '^go: downloading') > schemas/shelf_v1alpha1.json
cat > shelf-ok.yaml <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: dune
  namespace: p11-14-apps
spec:
  title: Dune
  isbnSecret: isbn
YAML
sed -e 's/isbnSecret: isbn/isbnSecret: Not_A_Name/' -e 's/title: Dune/titel: Dune/' shelf-ok.yaml > shelf-bad.yaml
sed 's/replicas: 1/replicas: "two"/' src/deploy/controller.yaml > controller-bad.yaml
KC="kubeconform -strict -summary -kubernetes-version $K8S_SCHEMA -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'"
run <<CMD
$KC src/deploy/controller.yaml shelf-ok.yaml
CMD
echo '## step 5, deliberate: a Deployment with replicas "two", and a Shelf with a bad name and an unknown field'
run <<CMD
$KC controller-bad.yaml shelf-bad.yaml 2>&1 | sed -E "s#file://[^']*/schemas/#schemas/#"; echo "exit=\${PIPESTATUS[0]}"
CMD

echo '## step 6: the Python client from hash-pinned requirements'
run <<'CMD'
python3 --version && python3 -m venv venv && ./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r src/python/requirements.txt && ./venv/bin/pip list 2>/dev/null | grep -i '^kubernetes '
CMD
# Silent guard: the install above must have passed --require-hashes. Running it
# again changes nothing when it did, and fails when it did not.
./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r src/python/requirements.txt >/dev/null 2>&1 || fail "the Python requirements did not install against their hashes"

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
echo '## step 7: create the cluster and check the context'
echo "$ kind create cluster --config kind.yaml"
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=300s 2>&1 | sed 's/^/  /'
echo

echo '## step 8: build three images of the controller (v1, v2, v2 with the bug) and load them'
for v in v1:v1 v2: v2-bug:bug; do
  tag=${v%%:*}; tags=${v#*:}
  docker build -q -t shelf-controller:$tag ${tags:+--build-arg TAGS=$tags} src >/dev/null && kind load docker-image shelf-controller:$tag --name "$CLUSTER" >/dev/null 2>&1
done
run <<'CMD'
docker images shelf-controller --format '{{.Repository}}:{{.Tag}} {{.Size}}' | sort
CMD
node=$CLUSTER-control-plane

echo '## step 9: install the CRD and the controller, starting with the OLD controller (v1)'
run <<CMD
kubectl apply -f src/deploy/crd.yaml
sed 's|shelf-controller:v2|shelf-controller:v1|' src/deploy/controller.yaml | kubectl apply -f -
kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s
CMD

# chainsaw test, with its start-up banner, empty lines and begin/end markers left out
cs() { chainsaw test "$@" --no-color 2>&1 | tr -d '\010' | grep -vE '^\s*$|^- |^Loading|^Version|^=== (PAUSE|CONT)|\| (TRY|CLEANUP) +\| (BEGIN|END)|\| (APPLY|ASSERT|SCRIPT|PATCH|ERROR) +\| RUN' | sed -E 's/^([[:space:]]*)sink\.go:61:[[:space:]]+[|] [0-9:]+ [|] /\1| /; s/\(([0-9.]+)s\)/(Ns)/; s/^(\s+)(Waiting for deployment.*)$/\1(rollout progress)/' | uniq | cut -c1-190; }

echo '## step 10: Chainsaw upgrade test: v1 builds the objects, v2 replaces v1, nothing is recreated'
run <<'CMD'
cs --test-dir src/tests/chainsaw/upgrade
CMD

echo '## step 11: Chainsaw tests that pass, on v2'
run <<'CMD'
cs --test-dir src/tests/chainsaw/reconcile --test-dir src/tests/chainsaw/secret-later --parallel 1
CMD

echo '## step 12 (deliberate): swap in the controller with the planted bug; the secret-later test must fail'
run <<CMD
kubectl -n $CTL set image deploy/shelf-controller manager=shelf-controller:v2-bug && kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s | tail -1
cs --test-dir src/tests/chainsaw/secret-later --assert-timeout 20s --skip-delete
CMD
echo '## step 12, what the Shelf says after the failure: not ready, and nothing will change that'
run <<CMD
kubectl -n $APPS get shelf emma
kubectl -n $APPS get shelf emma -o jsonpath='{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n $APPS delete shelf emma --wait=true && kubectl -n $APPS delete secret emma-isbn
CMD
echo '## step 12, the fix: back to v2, the same test passes'
run <<CMD
kubectl -n $CTL set image deploy/shelf-controller manager=shelf-controller:v2 && kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s | tail -1
cs --test-dir src/tests/chainsaw/secret-later
CMD

echo '## step 12b (deliberate): a Shelf names a Secret that has not opted in; the controller refuses it'
run <<CMD
kubectl -n $APPS apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: private-isbn
stringData:
  isbn: "9780000000099"
---
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: peek
spec: {title: Peek, isbnSecret: private-isbn}
YAML
kubectl -n $APPS wait shelf/peek --for=jsonpath='{.status.conditions[0].reason}'=SecretNotAllowed --timeout=60s
kubectl -n $APPS get shelf peek -o jsonpath='{.status.conditions[0].status}{" "}{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n $APPS get configmap peek-shelf
echo "ConfigMaps in the namespace that hold the Secret's ISBN: \$(kubectl -n $APPS get configmap -o json | grep -c 9780000000099)"
CMD
echo '## step 12b, the Secret opts in with a label and the same Shelf becomes Ready'
run <<CMD
kubectl -n $APPS label secret private-isbn lab.bookstore.example/shelf-input=true
kubectl -n $APPS wait shelf/peek --for=jsonpath='{.status.conditions[0].reason}'=Reconciled --timeout=90s
kubectl -n $APPS get configmap peek-shelf -o jsonpath='{.data.isbn}{"\n"}'
kubectl -n $APPS delete shelf peek --wait=true && kubectl -n $APPS delete secret private-isbn
CMD

echo '## step 12c (deliberate): a Shelf named after a ConfigMap it does not control; the controller leaves it alone'
run <<CMD
kubectl -n $APPS create configmap clash-shelf --from-literal=owner="another team" >/dev/null
kubectl -n $APPS create configmap clash-receipt --from-literal=owner="another team" >/dev/null
kubectl -n $APPS apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: clash-isbn
  labels: {lab.bookstore.example/shelf-input: "true"}
stringData:
  isbn: "9780000000101"
---
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: clash
spec: {title: Clash, isbnSecret: clash-isbn}
YAML
kubectl -n $APPS wait shelf/clash --for=jsonpath='{.status.conditions[0].reason}'=ConfigMapConflict --timeout=60s
kubectl -n $APPS get shelf clash -o jsonpath='{.status.conditions[0].status}{" "}{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n $APPS get configmap clash-shelf -o jsonpath='{.data}{" ownerReferences="}{.metadata.ownerReferences}{"\n"}'
CMD
echo '## step 12c, delete the Shelf: the deletion completes and both foreign ConfigMaps are still there'
run <<CMD
kubectl -n $APPS delete shelf clash --wait=true --timeout=60s
sleep 15
kubectl -n $APPS get configmap clash-shelf clash-receipt -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.data}{"\n"}{end}'
kubectl -n $APPS get configmap -o name | grep clash | sed -E 's/receipt-[a-z0-9]{5}\$/receipt-xxxxx/'
kubectl -n $APPS get configmap -o name | grep 'clash-receipt-' | xargs kubectl -n $APPS delete >/dev/null
kubectl -n $APPS delete configmap clash-shelf clash-receipt >/dev/null && kubectl -n $APPS delete secret clash-isbn
CMD

LEASE=shelf-controller.lab.bookstore.example
holder() { kubectl -n $CTL get lease $LEASE -o jsonpath='{.spec.holderIdentity}' 2>/dev/null | sed 's/_.*//'; }
sole_leader() {
  local pod i
  pod=$(kubectl -n $CTL get pod -l app=shelf-controller -o name | head -1 | sed 's|pod/||')
  for i in $(seq 1 80); do [ "$(holder)" = "$pod" ] && break; sleep 0.5; done
  echo "$pod"
}

echo '## step 13: the metrics endpoint is TLS with authentication; scrape it through a port-forward'
pod=$(sole_leader)
echo '$ kubectl -n p11-14-ctl port-forward "pod/$pod" 18443:8443 &   # $pod is the Pod that holds the Lease'
kubectl -n $CTL port-forward "pod/$pod" 18443:8443 >/dev/null 2>&1 &
PF_PID=$!; disown "$PF_PID" 2>/dev/null
sleep 4
echo '$ curl -sk -o /dev/null -w "%{http_code}\n" https://127.0.0.1:18443/metrics   # deliberate: no token (-k only because the certificate is self-signed on loopback)'
curl -sk -o /dev/null -w '%{http_code}\n' https://127.0.0.1:18443/metrics; echo
echo '$ TOKEN=$(kubectl -n p11-14-ctl create token metrics-reader --duration=10m)'
TOKEN=$(kubectl -n $CTL create token metrics-reader --duration=10m)
echo '$ curl -sk -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $(kubectl -n p11-14-ctl create token shelf-controller --duration=10m)" https://127.0.0.1:18443/metrics   # deliberate: a valid token that lacks the /metrics grant'
curl -sk -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $(kubectl -n $CTL create token shelf-controller --duration=10m)" https://127.0.0.1:18443/metrics; echo
run <<'CMD'
curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:18443/metrics > metrics.txt
grep -oE '^(controller_runtime|workqueue|rest_client|leader_election)[a-z_]*' metrics.txt | sort -u
CMD
run <<'CMD'
grep -E '^(controller_runtime_reconcile_total|controller_runtime_reconcile_errors_total|controller_runtime_max_concurrent_reconciles|controller_runtime_active_workers|workqueue_depth|workqueue_adds_total|workqueue_retries_total|leader_election_master_status|controller_runtime_client_consistency_wait_duration_seconds_count)[{ ]' metrics.txt | sort
CMD
run <<'CMD'
awk '/^process_resident_memory_bytes /{printf "resident memory: %.0f MiB\n", $2/1048576}' metrics.txt
kubectl -n p11-14-ctl logs "$pod" | grep -c '"level":"error"' | sed 's/^/error log lines: /'
CMD
kill "$PF_PID" 2>/dev/null; PF_PID=""
echo '## step 13, what the controller'"'"'s Role allows: Secrets in its own namespace, nowhere else'
for where in $APPS kube-system; do
  echo "\$ kubectl auth can-i list secrets -n $where --as=system:serviceaccount:$CTL:shelf-controller"
  kubectl auth can-i list secrets -n $where --as=system:serviceaccount:$CTL:shelf-controller
done
echo

echo '## step 13b: the 1.36 staleness mitigation, as kube-controller-manager reports it'
echo '$ docker exec NODE curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10257/metrics | grep ...   # the token of metrics-reader, authorised for /metrics by the ClusterRole above'
docker exec "$node" curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10257/metrics > kcm.txt
grep -E '^kubernetes_feature_enabled\{name="(AtomicFIFO|UnlockWhileProcessingFIFO|StaleControllerConsistency[A-Za-z]*)"' kcm.txt | sort
grep -E '^[a-z_]*stale_sync_skips_total|^informer_store_resource_version.*resource="(pods|replicasets|daemonsets|jobs|statefulsets)"' kcm.txt | sort | cut -c1-200
echo
echo '## step 14: leader election, two replicas and one Lease'
# The time from deleting the leader Pod to a new name in the Lease.
handover() {
  local old new t0 t1
  old=$(holder)
  t0=$(date +%s.%N)
  kubectl -n $CTL delete pod "$old" --wait=false >/dev/null 2>&1
  for _ in $(seq 1 160); do new=$(holder); [ -n "$new" ] && [ "$new" != "$old" ] && break; sleep 0.25; done
  t1=$(date +%s.%N)
  echo "leader $old deleted; new leader $new after $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.0f", b-a}') s"
}
run <<CMD
kubectl -n $CTL scale deploy/shelf-controller --replicas=2 && kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s | tail -1
kubectl -n $CTL get lease $LEASE -o jsonpath='leaseDurationSeconds={.spec.leaseDurationSeconds}{"\n"}'
CMD
sleep 8
echo '$ delete the leader Pod; --release-on-cancel=true, so the manager gives the Lease up on SIGTERM'
handover
kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s >/dev/null 2>&1; sleep 8
echo; echo '$ the same with --release-on-cancel=false (controller-runtime'"'"'s default): the Lease must run out'
kubectl -n $CTL patch deploy/shelf-controller --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--release-on-cancel=false"}]' >/dev/null
kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s >/dev/null 2>&1; sleep 15
handover
kubectl -n $CTL rollout status deploy/shelf-controller --timeout=120s >/dev/null 2>&1
echo

echo '## step 15: a stale write is refused with 409 Conflict (deliberate)'
run <<CMD
kubectl -n $APPS apply -f - <<'YAML' >/dev/null
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: conflict
spec: {title: Ulysses, isbnSecret: none}
YAML
kubectl -n $APPS get shelf conflict -o json > old.json
kubectl -n $APPS patch shelf conflict --type=merge -p '{"spec":{"title":"Ulysses (2nd ed.)"}}'
kubectl replace -f old.json
CMD

echo '## step 16: a client-go tool: apply with server-side apply, list, and watch'
(cd src && go build -o "$work/bin/shelfctl" ./cmd/shelfctl)
run <<CMD
kubectl -n $APPS delete shelf conflict --wait=true >/dev/null
kubectl -n $APPS apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: tool-isbn
  labels: {lab.bookstore.example/shelf-input: "true"}
stringData:
  isbn: "9780000000033"
YAML
shelfctl apply $APPS tool "Go Programming" tool-isbn
CMD
shelfctl watch $APPS 25 > watch.out 2>&1 &
WATCH_PID=$!
sleep 3
shelfctl apply $APPS tool "Go Programming, 2nd ed." tool-isbn >/dev/null
sleep 4
kubectl -n $APPS delete shelf tool --wait=true >/dev/null 2>&1
wait "$WATCH_PID"; WATCH_PID=""
echo '$ shelfctl watch  (the events that arrived while the two commands above and a delete ran)'
sed -E 's/rv=[0-9]+/rv=N/' watch.out; echo
run <<CMD
shelfctl apply $APPS tool "Go Programming" tool-isbn
sleep 3
shelfctl list $APPS
kubectl -n $APPS get shelf tool -o jsonpath='{range .metadata.managedFields[*]}{.manager}{" "}{.operation}{"\n"}{end}'
CMD

echo '## step 17: the same tool in Python'
PYC="./venv/bin/python src/python/shelfctl.py"
run <<CMD
$PYC apply $APPS tool "Python Programming" tool-isbn
sleep 3
$PYC list $APPS
kubectl -n $APPS get shelf tool -o jsonpath='{range .metadata.managedFields[*]}{.manager}{" "}{.operation}{"\n"}{end}'
CMD
echo '$ python shelfctl.py watch  (five seconds of events)'
($PYC watch $APPS 5 2>&1 | sed -E 's/rv=[0-9]+/rv=N/' | head -5); echo

echo '## step 18: footprint'
run <<CMD
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $node
docker exec $node sh -c 'echo "node cgroup memory.peak: \$(( \$(cat /sys/fs/cgroup/memory.peak) / 1048576 )) MiB"' 2>/dev/null || echo "node cgroup memory.peak: not available on this host"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
CMD
echo '## step 19: cleanup, the cluster is deleted when the script exits'
