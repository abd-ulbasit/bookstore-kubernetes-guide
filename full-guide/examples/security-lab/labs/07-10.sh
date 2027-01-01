#!/usr/bin/env bash
# Chapter 07.10: shipping software into a cluster you do not run. Tier A (kind).
#
# It shows the vendor's whole job on a product made of the Bookstore chart: the
# release checks in CI, a signed offline bundle, its install into a cluster with
# no route out by an installer with one namespaced Role, a read-only preflight,
# a support bundle without secrets, diagnosis from that bundle alone, and the
# upgrade that skips a version, on real rows.
#
# It creates and deletes two kind clusters of its own, p07-10-customer and
# p07-10-vendor (one after the other, never both under load), and two registry
# containers, p07-10-registry and p07-10-vendor-registry. Both clusters switch
# off etcd's fsync (unsafe-no-fsync): lab clusters are disposable, never do this
# to a cluster you keep. It refuses to run if any of these already exist, and a
# remote Docker engine. Nothing reaches a cloud; it downloads tools, Go modules
# and images from their public sources.
#
# Needs docker, curl, jq and a few GB of free disk; Linux amd64 or macOS
# arm64. Every tool is downloaded at a pinned release and checked against the
# SHA-256 the project publishes.
#
# LAB_ONLY="3 4" runs the set-up those steps need and then only those steps.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
fail() { echo "STOP: $*" >&2; exit 1; }

ARCH=amd64
CUST=p07-10-customer VEND=p07-10-vendor
REG=p07-10-registry VREG=p07-10-vendor-registry
NS=p07-10-shop
NODE=$CUST-control-plane
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
REGISTRY_IMAGE=registry@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586 # registry:3
BUSYBOX=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 # 1.37
# Not a real password: a marker to search bundles for.
MARKER=p0710-MARKER-password-7f3a
APPS='catalog storefront orders payments-worker'
export STATICCHECK=honnef.co/go/tools/cmd/staticcheck@2026.1

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || fail "not in the repository: $REPO"
docker info >/dev/null 2>&1 || fail "docker is not reachable"
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;; esac
case "$os-$ARCH" in
  linux-amd64)
    KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
    KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
    HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
    ORAS_SHA=a3f9600ede822fa0eacc1160cb27243c1253f62cf2ddada7bebe203c551e6bb6
    COSIGN_SHA=51c91de4d1a42872db0067b48518175e8cb08f6c1d53c21bdc8cb1c552f53afe
    GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f ;;
  darwin-arm64)
    KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f
    KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581
    HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a
    ORAS_SHA=a863b01fcd45366c9eb203a4a3665675d23201ea50c86c180cfcd66c25d00360
    COSIGN_SHA=b631fe3891235e5359c0564b789b958862b36cb16ef476954caac7e57c150522
    GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d ;;
  *) fail "unsupported platform $os-$ARCH" ;;
esac
# The nodes are Linux also on a Mac, so the check inside a node needs this one.
case $ARCH in
  amd64) NODE_COSIGN_SHA=51c91de4d1a42872db0067b48518175e8cb08f6c1d53c21bdc8cb1c552f53afe ;;
  arm64) NODE_COSIGN_SHA=c84ae4e7cf6e53144927a255cc74f160d737d916332d2e78eec681ec33b90977 ;;
esac

kind_has() { kind get clusters 2>/dev/null | grep -qx "$1"; }

# Under $HOME, because some engines (Colima) share only that with their VM.
work=$(mktemp -d "$HOME/.p07-10.XXXXXX") || exit 1
cd "$work" || exit 1
mkdir bin policies src dist
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$work/go/bin:$PATH"
export GOTOOLCHAIN=local GOPATH="$work/gopath" GOCACHE="$work/gocache" GOFLAGS=-modcacherw
export HELM_CACHE_HOME="$work/helm/cache" HELM_CONFIG_HOME="$work/helm/config" HELM_DATA_HOME="$work/helm/data"
export MARKER NS
made_clusters='' made_containers=''
cleanup() {
  local c
  for c in $made_clusters; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  for c in $made_containers; do docker rm -f -v "$c" >/dev/null 2>&1; done
  for c in $APPS; do docker rmi "127.0.0.1:5002/bookstore/$c:1.0" >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# get URL SHA256 DEST: a download that does not match is removed and stops the run.
get() {
  curl -fsSL -o "$3" "$1" || fail "download failed: $1"
  echo "$2  $3" | sha256sum -c - >/dev/null 2>&1 || { rm -f "$3"; fail "checksum mismatch: $1"; }
  echo "sha256 ${2:0:16}... ok: ${1##*/}"
}

tools() {
  get "https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-$os-$ARCH" "$KIND_SHA" bin/kind
  get "https://dl.k8s.io/release/v1.37.2/bin/$os/$ARCH/kubectl" "$KUBECTL_SHA" bin/kubectl
  get "https://get.helm.sh/helm-v3.22.1-$os-$ARCH.tar.gz" "$HELM_SHA" helm.tgz
  get "https://github.com/oras-project/oras/releases/download/v1.5.0/oras_1.5.0_${os}_$ARCH.tar.gz" "$ORAS_SHA" oras.tgz
  get "https://github.com/sigstore/cosign/releases/download/v3.1.7/cosign-$os-$ARCH" "$COSIGN_SHA" bin/cosign
  # The node needs the Linux binary; on Linux that is the file just checked.
  if [ "$os" = linux ]; then cp bin/cosign cosign-node
  else get "https://github.com/sigstore/cosign/releases/download/v3.1.7/cosign-linux-$ARCH" "$NODE_COSIGN_SHA" cosign-node; fi
  get "https://go.dev/dl/go1.26.12.$os-$ARCH.tar.gz" "$GO_SHA" go.tgz
  tar -xzf helm.tgz -C bin --strip-components=1 "$os-$ARCH/helm" && tar -xzf oras.tgz -C bin oras && tar -xzf go.tgz || fail "cannot unpack the tools"
  chmod +x bin/* cosign-node
}

# A copy of the sources, so that nothing is written into the checkout.
sources() {
  local ex="$REPO/full-guide/examples"
  cp -R "$ex/ship-to-customer" src/
  mkdir -p src/bookstore && cp -R "$ex/bookstore/helm" "$ex/bookstore/app" src/bookstore/
  SHIP="$work/src/ship-to-customer"
  export SHIP
  helm dependency build "$SHIP/chart" >/dev/null || fail "helm dependency build"
  (cd "$SHIP" && go mod download) || fail "go mod download"
}

binaries() {
  [ -x bin/preflight ] && return
  (cd "$SHIP" && go build -trimpath -o "$work/bin/" ./cmd/preflight ./cmd/collect) || fail "go build"
}

# kind_up NAME: one node, Pod Security restricted by default.
kind_up() {
  kind_has "$1" && fail "a kind cluster named $1 already exists; delete it first"
  cp "$PSA" policies/pod-security-admission.yaml
  cat >"kind-$1.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $1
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
YAML
  made_clusters="$made_clusters $1"
  kind create cluster --name "$1" --config "kind-$1.yaml" --wait 180s >"kind-$1.log" 2>&1 || { tail -20 "kind-$1.log"; fail "kind create cluster $1"; }
  case "$(kubectl config current-context)" in kind-*) ;; *) fail "the kubectl context is not a kind cluster" ;; esac
}

registry_up() { # name host-port [network]
  docker inspect "$1" >/dev/null 2>&1 && fail "a container named $1 already exists; remove it first"
  # Recorded before the run: a port that is taken still leaves a container behind.
  made_containers="$made_containers $1"
  docker run -d --name "$1" ${3:+--network "$3"} --cap-drop ALL --security-opt no-new-privileges \
    -p "127.0.0.1:$2:5000" "$REGISTRY_IMAGE" >/dev/null || fail "cannot start $1"
  local i; for i in $(seq 1 30); do curl -fs "http://127.0.0.1:$2/v2/" >/dev/null 2>&1 && return; sleep 1; done
  fail "$1 does not answer"
}

# The vendor's build: the four application images, pushed to its own registry.
images_built() {
  [ -n "${built:-}" ] && return
  built=1
  registry_up "$VREG" 5002
  local a
  for a in $APPS; do
    docker build -q --provenance=false -t "127.0.0.1:5002/bookstore/$a:1.0" "$SHIP/../bookstore/app/$a" >/dev/null || fail "docker build $a"
    docker push -q "127.0.0.1:5002/bookstore/$a:1.0" >/dev/null || fail "docker push $a"
  done
}

# make_bundle IMAGES_TXT OUT: package release 1.0 and build its bundle.
make_bundle() {
  "$SHIP/release.sh" 1.0 cumulative "$work/dist/1.0" >/dev/null || fail "release.sh"
  [ -f vendor.key ] || COSIGN_PASSWORD='' cosign generate-key-pair --output-key-prefix vendor >/dev/null 2>&1 || fail "cosign key"
  "$SHIP/bundle.sh" dist/1.0/bookstore-product-1.0.0.tgz "$1" 127.0.0.1:5002 "linux/$ARCH" vendor.key "$2" || fail "bundle.sh"
}

# carry BUNDLE: unpack at the customer, copy to the node, which has no route out.
carry() {
  rm -rf carried && mkdir carried && tar -xf "$1" -C carried || fail "cannot unpack the bundle"
  docker exec "$NODE" rm -rf /root/p07-10
  docker exec "$NODE" mkdir -p /root/p07-10/bundle &&
    docker cp carried/. "$NODE:/root/p07-10/bundle" &&
    docker cp cosign-node "$NODE:/root/p07-10/cosign" &&
    docker cp vendor.pub "$NODE:/root/p07-10/vendor.pub" &&
    docker cp "$SHIP/verify.sh" "$NODE:/root/p07-10/verify.sh" || fail "cannot copy the bundle to the node"
}
verify_on_node() {
  docker exec -e HOME=/tmp "$NODE" bash -c 'PATH=/root/p07-10:$PATH bash /root/p07-10/verify.sh /root/p07-10/bundle /root/p07-10/vendor.pub'
}
load_images() { "$SHIP/load.sh" carried 127.0.0.1:5001 "$REG:5000" >images.values.yaml || fail "load.sh"; }

# What the installer runs. $1 is the chart; the rest is added to helm.
helm_install() {
  local chart=$1; shift
  helm upgrade --install shop "$chart" --kubeconfig "$work/installer.kubeconfig" -n "$NS" \
    -f carried/sizes/small.yaml -f images.values.yaml \
    --set "bookstore.dbCredentials.POSTGRES_PASSWORD=$MARKER" --set reports.enabled=true "$@"
}
render_for_preflight() {
  helm template shop carried/chart.tgz -n "$NS" -f "carried/sizes/${1:-small}.yaml" -f images.values.yaml \
    --set "bookstore.dbCredentials.POSTGRES_PASSWORD=$MARKER" --set reports.enabled=true >rendered.yaml
}
preflight_run() {
  preflight -kubeconfig "$work/installer.kubeconfig" -namespace "$NS" -manifest rendered.yaml \
    -size "carried/sizes/${1:-small}.yaml" -registry http://127.0.0.1:5001 -images carried/images.lock
}
psql_shop() { kubectl -n "$NS" exec postgres-0 -c postgres -- psql -U bookstore -d bookstore -Atc "$1"; }
export -f psql_shop
available() { kubectl -n "$NS" wait --for=condition=Available "deploy/$1" --timeout=180s >/dev/null 2>&1; }

s1() {
  echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
  tools
  run <<'CMD'
kind version | cut -d' ' -f1-2; helm version --short; oras version | head -1; go version | cut -d' ' -f3
CMD
  sources
}

s2() {
  echo '## step 2: the release checks, which CI runs before a release exists'
  (cd "$SHIP" && go run "$STATICCHECK" -version) >/dev/null 2>&1 || fail "cannot fetch staticcheck"
  run <<'CMD'
(cd "$SHIP" && gofmt -l . && go vet ./... && go run "$STATICCHECK" ./...) && echo "gofmt, vet and staticcheck: clean"
CMD
  run <<'CMD'
(cd "$SHIP" && go test -race -count=1 ./... 2>&1) | tee "$work/test.log"
CMD
  check "every test passes with the race detector" bash -c '! grep -q FAIL test.log && grep -q "^ok" test.log'
  run <<'CMD'
(cd "$SHIP" && go test -count=1 -v -run 'Minimum|Setting' ./internal/release/ | grep -E 'size |reads ')
CMD
  echo '## step 2b: deliberate: the image list as someone would write it by hand, without the image only a hook uses'
  grep -v '^busybox ' "$SHIP/images.txt" >hand-images.txt
  run <<'CMD'
(cd "$SHIP" && IMAGES_FILE="$work/hand-images.txt" go test -count=1 -run ImageList ./internal/release/) | tee "$work/hand.log"
CMD
  check "the hand-written list fails the release" grep -q 'renders busybox' hand.log
  echo '## step 2c: deliberate: a setting the program reads is missing in the chart'
  sed '/extraEnv:/d' "$SHIP/chart/values.yaml" >chart-values.bak
  rm -rf drift && cp -R "$SHIP/chart" drift && cp chart-values.bak drift/values.yaml
  run <<'CMD'
(cd "$SHIP" && CHART_DIR="$work/drift" go test -count=1 -run Setting ./internal/release/ | grep -vE 'reads [A-Z_ ]+$') | tee "$work/drift.log"
CMD
  check "the missing setting fails the release" grep -q 'orders reads LOG_LEVEL and the chart does not set it' drift.log
}

s3() {
  echo "## step 3: the customer's cluster, and then no route out of it"
  binaries
  kind_up "$CUST"
  registry_up "$REG" 5001 kind
  # The customer's node is told that its own registry speaks plain HTTP.
  docker exec "$NODE" mkdir -p "/etc/containerd/certs.d/$REG:5000" &&
    printf '[host."http://%s:5000"]\n' "$REG" | docker exec -i "$NODE" cp /dev/stdin "/etc/containerd/certs.d/$REG:5000/hosts.toml" || fail "registry config"
  run <<'CMD'
docker exec $NODE ip route | sed 's/[0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}/x.x.x.x/g'
CMD
  run <<'CMD'
docker exec $NODE sh -c 'ip route del default; ip -6 route del default 2>/dev/null; ip route show default | wc -l'
CMD
  echo '## step 3b: deliberate: a pull from a public registry, from the node'
  run <<'CMD'
docker exec $NODE crictl pull $BUSYBOX 2>&1 | grep -m1 'level=fatal' | sed 's/.*failed to do request: //; s/[0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}/x.x.x.x/g; s/\[[0-9a-f:]*\]/[x::x]/g' | cut -c1-220
CMD
  check "the node cannot pull from a public registry" bash -c "! docker exec $NODE crictl pull $BUSYBOX"
  run <<'CMD'
kubectl get nodes
CMD
  check "the API server is still reachable" kubectl get --raw /readyz
}

s4() {
  echo '## step 4: the bundle (first built from the hand-written list), carried in and checked with no network'
  images_built
  [ -f hand-images.txt ] || grep -v '^busybox ' "$SHIP/images.txt" >hand-images.txt
  make_bundle hand-images.txt "$work/dist/hand.tar"
  run <<'CMD'
ls -l dist/hand.tar | awk '{printf "%.0f MiB %s\n", $5/1048576, $NF}'; tar -tf dist/hand.tar | grep -vE 'images/blobs/' | sort
CMD
  carry dist/hand.tar
  run <<'CMD'
verify_on_node
CMD
  check "the bundle verifies on a node with no route out" verify_on_node
  echo '## step 4b: deliberate: one byte added to the chart on the way'
  run <<'CMD'
docker exec $NODE sh -c 'cp /root/p07-10/bundle/chart.tgz /root/chart.bak; printf x >>/root/p07-10/bundle/chart.tgz'; verify_on_node
CMD
  check "a changed file is refused" bash -c "! docker exec -e HOME=/tmp $NODE bash -c 'PATH=/root/p07-10:\$PATH bash /root/p07-10/verify.sh /root/p07-10/bundle /root/p07-10/vendor.pub'"
  echo '## step 4c: deliberate: the checksum list rewritten to match the changed file'
  run <<'CMD'
docker exec $NODE sh -c 'cd /root/p07-10/bundle && sed -i "s/^[0-9a-f]*  .\/chart.tgz$/$(sha256sum ./chart.tgz | cut -d" " -f1)  .\/chart.tgz/" SHA256SUMS'; verify_on_node
CMD
  check "a rewritten checksum list is refused" bash -c "! docker exec -e HOME=/tmp $NODE bash -c 'PATH=/root/p07-10:\$PATH bash /root/p07-10/verify.sh /root/p07-10/bundle /root/p07-10/vendor.pub'"
  echo '## step 4d: deliberate: a file added beside the listed ones'
  carry dist/hand.tar
  run <<'CMD'
docker exec $NODE cp /root/p07-10/bundle/admin/cluster-admin.yaml /root/p07-10/bundle/admin/SHA256SUMS-extra.yaml; verify_on_node
CMD
  check "an added file is refused" bash -c "docker exec -e HOME=/tmp $NODE bash -c 'PATH=/root/p07-10:\$PATH bash /root/p07-10/verify.sh /root/p07-10/bundle /root/p07-10/vendor.pub' 2>&1 | grep -q 'does not list: ./admin/SHA256SUMS-extra.yaml'"
  docker exec "$NODE" rm -rf /root/p07-10 /root/chart.bak
  echo "## step 4e: load the images into the customer's registry and point the chart at it"
  load_images
  run <<'CMD'
cat carried/images.lock | awk '{print $1, substr($2,1,19) "..."}'; grep -E '^  (catalog|redis):' images.values.yaml | cut -c1-110
CMD
}

s5() {
  echo '## step 5: what needs a cluster administrator, and what the installer may do'
  run <<'CMD'
kubectl apply -f carried/admin/cluster-admin.yaml
CMD
  local server ca token
  server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  ca=$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
  token=$(kubectl -n "$NS" create token installer --duration=2h) || fail "installer token"
  (umask 077; printf 'apiVersion: v1\nkind: Config\nclusters: [{name: c, cluster: {server: "%s", certificate-authority-data: %s}}]\nusers: [{name: installer, user: {token: %s}}]\ncontexts: [{name: kind-installer, context: {cluster: c, user: installer, namespace: %s}}]\ncurrent-context: kind-installer\n' "$server" "$ca" "$token" "$NS" >installer.kubeconfig)
  run <<'CMD'
for q in "create deployments" "create clusterrolebindings" "create namespaces" "create priorityclasses" "list secrets -n kube-system"; do printf '%-34s %s\n' "$q" "$(kubectl --kubeconfig installer.kubeconfig auth can-i $q 2>/dev/null)"; done
CMD
  echo '## step 5b: deliberate: an install that also asks for the cluster-scoped PriorityClasses'
  run <<'CMD'
helm_install carried/chart.tgz --set bookstore.priorityClasses.create=true 2>&1 | grep -oE '(Unable to continue|priorityclasses).{0,230}' | head -1; echo "releases: $(helm list -n $NS -q | wc -l | tr -d ' ')"
CMD
}

s6() {
  echo "## step 6: preflight, with the installer's rights, against a cluster with three problems"
  render_for_preflight
  # Three problems, made by the administrator.
  run <<'CMD'
kubectl annotate storageclass standard storageclass.kubernetes.io/is-default-class=false --overwrite
kubectl -n $NS create quota team-budget --hard=requests.memory=512Mi
kubectl -n $NS patch role installer --type=json -p '[{"op":"remove","path":"/rules/5"}]'
CMD
  sleep 5
  run <<'CMD'
kubectl -n $NS get all,configmap,secret -o name | sort >before.txt; preflight_run | tee preflight-broken.log; echo "exit=${PIPESTATUS[0]}"; kubectl -n $NS get all,configmap,secret -o name | sort | diff before.txt - && echo "objects in the namespace: unchanged"
CMD
  check "one run reports all three" test "$(grep -cE '^FAIL (storageclass|room|rights)' preflight-broken.log)" = 3
  echo '## step 6b: the three fixed'
  run <<'CMD'
kubectl annotate storageclass standard storageclass.kubernetes.io/is-default-class=true --overwrite
kubectl -n $NS delete quota team-budget
kubectl apply -f carried/admin/cluster-admin.yaml | grep role.rbac
CMD
  sleep 3
  run <<'CMD'
preflight_run | tee preflight-clean.log
CMD
  check "the clean cluster passes every check" bash -c '[ "$(grep -c ^PASS preflight-clean.log)" = 6 ] && ! grep -q ^FAIL preflight-clean.log'
  echo '## step 6c: the large size does not fit this cluster'
  render_for_preflight large
  run <<'CMD'
preflight_run large | grep -A1 ' room '
CMD
  render_for_preflight
}

s7() {
  echo '## step 7: deliberate: install the bundle that was built from the hand-written list'
  run <<'CMD'
time helm_install carried/chart.tgz --wait --timeout 5m
CMD
  run <<'CMD'
kubectl -n $NS get events --field-selector reason=Failed -o jsonpath='{range .items[*]}{.involvedObject.name}{": "}{.message}{"\n"}{end}' | grep -m2 busybox | sed 's/[0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}/x.x.x.x/g; s/\[[0-9a-f:]*\]/[x::x]/g' | cut -c1-230
kubectl -n $NS get job product-smoke; helm list -n $NS -o json | jq -r '.[] | .name + " " + .status'
CMD
  check "the install failed on the missing image" bash -c "helm list -n $NS -o json | jq -e '.[0].status == \"failed\"' && kubectl -n $NS get events -o yaml | grep -q busybox"
  echo '## step 7b: the list that the release check accepts, a new bundle, the same installer'
  # The database volume belongs to the customer: only the administrator removes it.
  helm uninstall shop -n "$NS" --kubeconfig installer.kubeconfig --wait >/dev/null 2>&1
  kubectl -n "$NS" delete job --all >/dev/null 2>&1
  kubectl -n "$NS" delete pvc --all --timeout=120s >/dev/null 2>&1
  make_bundle "$SHIP/images.txt" "$work/dist/full.tar"
  carry dist/full.tar
  run <<'CMD'
verify_on_node | tail -1
CMD
  verify_on_node >/dev/null 2>&1 || fail "the full bundle does not verify"
  docker exec "$NODE" rm -rf /root/p07-10
  load_images
  render_for_preflight
  run <<'CMD'
time helm_install carried/chart.tgz --wait --timeout 6m | grep -E '^(NAME|STATUS|REVISION)'
CMD
  run <<'CMD'
kubectl -n $NS get pods -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,IMAGE:.spec.containers[0].image' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'
CMD
  check "the release is deployed" bash -c "helm list -n $NS -o json | jq -e '.[0].status == \"deployed\"'"
  check "every image comes from the customer's registry" bash -c "! kubectl -n $NS get pods -o jsonpath='{..containers[*].image}' | tr ' ' '\n' | grep -v '^$REG:5000/'"
  psql_shop "INSERT INTO invoices (customer, amount) SELECT 'customer-'||g, (g % 97) + 0.99 FROM generate_series(1,1000) g" >/dev/null || fail "cannot insert rows"
}

# bundle_of NAME: collect, count the marker, unpack into ./NAME.
bundle_of() {
  collect -kubeconfig installer.kubeconfig -namespace "$NS" -out "$1.tar.gz" >/dev/null || echo "collect failed"
  rm -rf "$1" && mkdir "$1" && tar -xzf "$1.tar.gz" -C "$1" --strip-components=1
}
marker_zero() { check "no marker in $1.tar.gz" bash -c "collect -marker '$MARKER' $1.tar.gz | grep -qx 'marker found 0 times'"; }

s8() {
  echo '## step 8: deliberate: the simple support collector, and where the password goes'
  sleep 15
  run <<'CMD'
"$SHIP/simple-collect.sh" installer.kubeconfig $NS simple.tar.gz && rm -rf simple && mkdir simple && tar -xzf simple.tar.gz -C simple
CMD
  run <<'CMD'
(cd simple/dump && grep -rc "$MARKER" . | grep -v ':0$' | sort); echo "in base64: $(grep -rc "$(printf %s "$MARKER" | base64)" simple/dump | awk -F: '{s+=$2} END {print s}')"
CMD
  run <<'CMD'
collect -marker "$MARKER" simple.tar.gz
CMD
  echo "## step 8b: Helm's release Secret: a plain search finds nothing, and the password is in it"
  run <<'CMD'
kubectl --kubeconfig installer.kubeconfig -n $NS get secret sh.helm.release.v1.shop.v1 -o jsonpath='{.data.release}' >release.b64
echo "plain grep: $(base64 -d release.b64 | base64 -d | grep -ac "$MARKER")"; echo "after gunzip: $(base64 -d release.b64 | base64 -d | gunzip | grep -o "$MARKER" | wc -l | tr -d ' ') times"
CMD
  echo '## step 8c: the collector that takes a fixed list, drops values and redacts'
  run <<'CMD'
collect -kubeconfig installer.kubeconfig -namespace $NS -out support.tar.gz; collect -marker "$MARKER" support.tar.gz
CMD
  marker_zero support
  bundle_of support
  run <<'CMD'
cat support/INDEX.md
CMD
  run <<'CMD'
grep -h 'connecting to' support/logs/reports-*.log | head -1 | sed 's/@postgres[^/]*/@<postgres>/'; cat support/helm-releases.txt; grep -h -B1 -A1 'REPORT_DSN' support/workloads.yaml | head -6
CMD
}

s9() {
  echo '## step 9: break the install, then read only the bundle. Break 1'
  run <<'CMD'
kubectl -n $NS create quota team-budget --hard=requests.memory=600Mi && sleep 3 && kubectl -n $NS delete pod -l app=orders
CMD
  sleep 30
  bundle_of break1; marker_zero break1
  run <<'CMD'
echo "orders pods listed: $(grep -c '^orders-' break1/pods.txt)"
grep -m1 'FailedCreate ReplicaSet/orders' break1/events.txt | cut -c1-260
cat break1/quotas.txt
CMD
  check "the bundle names the quota" grep -q 'exceeded quota: team-budget' break1/events.txt
  kubectl -n "$NS" delete quota team-budget >/dev/null
  kubectl -n "$NS" rollout restart deploy/orders >/dev/null; available orders || echo "orders did not recover"

  echo '## step 9b: break 2'
  psql_shop "ALTER USER bookstore PASSWORD 'changed-in-the-database-only'" >/dev/null
  sleep 45
  bundle_of break2; marker_zero break2
  run <<'CMD'
grep -A1 '^reports-' break2/pods.txt | cut -c1-200
grep -h -m1 'password authentication failed' break2/logs/reports-*.log | sed 's/[0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}/x.x.x.x/g' | cut -c1-200
grep -h -m1 'query failed' break2/logs/reports-*.log
CMD
  check "the bundle shows the refused password" grep -q 'password authentication failed' -r break2/logs
  psql_shop "ALTER USER bookstore PASSWORD '$MARKER'" >/dev/null; available reports || echo "reports did not recover"

  echo '## step 9c: break 3'
  kubectl -n "$NS" set image deploy/orders "orders=$REG:5000/bookstore/orders@sha256:$(printf %064d 0)" >/dev/null
  sleep 30
  bundle_of break3; marker_zero break3
  run <<'CMD'
grep -A1 '^orders-' break3/pods.txt | grep -m1 -E 'waiting=' | cut -c1-230
grep -E '^(Warning|Normal) (Failed|BackOff) Pod/orders' break3/events.txt | head -2 | cut -c1-230
CMD
  check "the bundle shows the image the registry does not have" grep -qE 'ImagePullBackOff|ErrImagePull' break3/pods.txt
  kubectl -n "$NS" rollout undo deploy/orders >/dev/null; available orders || echo "orders did not recover"
}

# The release packages and the database-only install of the upgrade rehearsal.
rehearsal_up() {
  kind_up "$VEND"
  kubectl apply -f "$SHIP/admin/cluster-admin.yaml" >/dev/null || fail "admin objects"
  local p
  for p in "1.0 cumulative" "1.1 cumulative" "1.2 naive" "1.2 gated" "1.2 cumulative"; do
    # shellcheck disable=SC2086 # two words on purpose
    "$SHIP/release.sh" $p "dist/${p// /-}" >/dev/null || fail "release.sh $p"
  done
  cat >db-only.yaml <<YAML
bookstore:
  catalog: { enabled: false }
  storefront: { enabled: false }
  orders: { enabled: false }
  paymentsWorker: { enabled: false }
  redis: { enabled: false }
  rabbitmq: { enabled: false }
  cleanupCronJob: { enabled: false }
  dbCredentials: { POSTGRES_PASSWORD: "$MARKER" }
smoke: { enabled: false }
YAML
}
to() { helm upgrade --install shop "dist/$1/bookstore-product-$2.0.tgz" -n "$NS" -f db-only.yaml --wait --timeout 5m; }
wipe() {
  helm uninstall shop -n "$NS" --wait >/dev/null 2>&1
  kubectl -n "$NS" delete job --all >/dev/null 2>&1
  kubectl -n "$NS" delete pvc --all --timeout=120s >/dev/null 2>&1
}
fresh_1_0() {
  wipe
  to 1.0-cumulative 1.0 >/dev/null || fail "install 1.0"
  psql_shop "INSERT INTO invoices (customer, amount) SELECT 'customer-'||g, (g % 97) + 0.99 FROM generate_series(1,1000) g" >/dev/null || fail "cannot insert rows"
}
money() {
  psql_shop "SELECT 'columns: ' || string_agg(column_name, ', ' ORDER BY ordinal_position) FROM information_schema.columns WHERE table_name='invoices'"
  if psql_shop "SELECT amount FROM invoices LIMIT 0" >/dev/null 2>&1; then
    psql_shop "SELECT 'rows=' || count(*) || ' sum(amount)=' || sum(amount) FROM invoices"
  else
    psql_shop "SELECT 'rows=' || count(*) || ' sum(amount_cents)=' || sum(amount_cents) FROM invoices"
  fi
  psql_shop "SELECT 'schema changes: ' || string_agg(id, ' ' ORDER BY id) FROM schema_migrations"
}

s10() {
  echo "## step 10: the upgrade that skips a version, rehearsed on the vendor's own cluster"
  kubectl config use-context "kind-$VEND" >/dev/null 2>&1 || rehearsal_up
  fresh_1_0
  run <<'CMD'
money
CMD
  echo '## step 10b: deliberate: 1.0 to 1.2, which carries only its own change'
  run <<'CMD'
to 1.2-naive 1.2 | grep -E '^(STATUS|REVISION)'; money
CMD
  check "the amounts are gone and Helm says deployed" test "$(psql_shop 'SELECT sum(amount_cents) FROM invoices')" = 0
  echo '## step 10c: what a rollback brings back'
  run <<'CMD'
helm rollback shop 1 -n $NS --wait --timeout 5m; money
CMD
  check "rollback does not bring the column back" bash -c "! psql_shop 'SELECT amount FROM invoices LIMIT 0'"

  echo '## step 10d: fix A: 1.2 refuses and names the version to stop at'
  fresh_1_0
  run <<'CMD'
to 1.2-gated 1.2 2>&1 | grep -m1 -i 'error' | cut -c1-160; kubectl -n $NS logs job/product-upgrade-gate
CMD
  run <<'CMD'
helm history shop -n $NS -o json | jq -r '.[] | "\(.revision) \(.chart) \(.status)"'; money
CMD
  check "the refused upgrade changed no data" test "$(psql_shop 'SELECT sum(amount) IS NOT NULL FROM invoices')" = t
  run <<'CMD'
to 1.1-cumulative 1.1 | grep -E '^STATUS'; to 1.2-gated 1.2 | grep -E '^STATUS'; money
CMD
  check "through 1.1 the amounts survive" test "$(psql_shop 'SELECT sum(amount_cents) > 0 FROM invoices')" = t
  echo '## step 10d, again: a fresh install of 1.2, then an upgrade of it'
  wipe
  run <<'CMD'
to 1.2-gated 1.2 | grep -E '^(STATUS|REVISION)'; to 1.2-gated 1.2 | grep -E '^(STATUS|REVISION)'; psql_shop "SELECT 'schema changes: ' || string_agg(id, ' ' ORDER BY id) FROM schema_migrations"
CMD
  check "a fresh install of 1.2 can be upgraded" bash -c "helm history shop -n $NS -o json | jq -e '.[-1].revision == 2 and .[-1].status == \"deployed\"'"

  echo '## step 10d, last: deliberate: uninstall 1.0, then install the gated 1.2 over the volume it leaves'
  fresh_1_0
  run <<'CMD'
helm uninstall shop -n $NS --wait; kubectl -n $NS delete job --all >/dev/null; kubectl -n $NS get pvc -o name
CMD
  run <<'CMD'
to 1.2-gated 1.2 2>&1 | grep -m1 -i 'error' | cut -c1-160; kubectl -n $NS logs job/product-migrate 2>/dev/null
CMD
  run <<'CMD'
helm history shop -n $NS -o json | jq -r '.[] | "\(.revision) \(.chart) \(.status)"'; money
CMD
  check "the refused install changed no data" test "$(psql_shop 'SELECT sum(amount) IS NOT NULL FROM invoices')" = t

  echo '## step 10e: fix B: 1.2 carries every earlier change, in order'
  fresh_1_0
  run <<'CMD'
to 1.2-cumulative 1.2 | grep -E '^STATUS'; money
CMD
  check "straight from 1.0 the amounts survive" test "$(psql_shop 'SELECT sum(amount_cents) > 0 FROM invoices')" = t
}

footprint() {
  echo "## footprint, with $1 running"
  run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' | grep p07-10
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; fi
CMD
}

# --- order ---------------------------------------------------------------
# A step needs the ones before it on the same cluster. With LAB_ONLY unset,
# which is the recording, every step runs once, in order.
want() { [ -z "${LAB_ONLY:-}" ] || [[ " $LAB_ONLY " == *" $1 "* ]]; }
last_customer=0
for n in 3 4 5 6 7 8 9; do want $n && last_customer=$n; done

s1
want 2 && s2
for n in 3 4 5 6 7 8 9; do
  [ "$n" -le "$last_customer" ] && "s$n"
done
[ "$last_customer" -gt 0 ] && footprint "the customer's cluster"
if want 10; then
  if [ "$last_customer" -gt 0 ]; then
    kind delete cluster --name "$CUST" >/dev/null 2>&1
    docker rm -f -v "$REG" >/dev/null 2>&1
  fi
  s10
  footprint "the vendor's cluster"
fi

echo "## result: $FAILS check(s) failed"
[ "$FAILS" = 0 ]
