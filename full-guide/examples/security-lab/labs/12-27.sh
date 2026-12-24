#!/usr/bin/env bash
# Chapter 12.27: a model release controller. Tier A (kind), with no GPU.
#
# What it shows. With no cluster: the controller of examples/model-release under
# the race detector, killed after every write it makes, two deliberately broken
# builds, a test against a real API server (envtest), the alert rules and the
# "Rebuild it" checks. With Docker: how a score on the raw prompt misleads. On
# kind: an Envoy Gateway route between two llama.cpp servers, and one release
# after another through a quality gate on SmolLM2-135M-Instruct: a first
# release, a copy that answers well and slowly, a file that does not match its
# digest, a copy with one flipped bit, an 8-bit copy that nobody calls, a
# damaged copy that passes, a person editing the weights, and a release that
# fails at 50 percent with the controller killed on the way.
#
# What it creates. In the kind cluster your context points at (make one from
# examples/security-lab/kind/cluster-restricted-default.yaml): the namespaces
# p12-27-system, p12-27-eval, p12-27-serve, p12-27-open (for one control probe)
# and envoy-gateway-system, all labelled restricted, two PersistentVolumes, a
# CRD, a GatewayClass, the Gateway API and Envoy Gateway CRDs of the chart, and
# files under /models on the node. A Docker image p12-27/model-release:v1 and a
# container p12-27-engine. It removes all of those on exit. The pulled
# llama.cpp, python and busybox images stay on your Docker host. Before the
# first long step it refuses to run if the context is not a kind cluster, or if
# one of its namespaces or a Gateway API or Envoy Gateway CRD exists, and it
# then works on a private copy of that context, so that a later
# "kubectl config use-context" of yours does not move it. Nothing reaches a
# cloud. A lab cluster may run etcd with unsafe-no-fsync; never set
# that on a cluster whose data you need.
#
# Downloads, all pinned and checked: about 560 MB of weights, two small question
# sets (CC BY-SA 4.0: allenai/ai2_arc and rajpurkar/squad), the llama.cpp
# images (about 5 GB unpacked) and tools. Allow 15 GB of free disk and about
# 45 minutes; most of it is the model scoring questions on the CPU.
#
# LAB_ONLY="10 12" runs only those steps and what they need (for rehearsals).
# Steps that break something are labelled "deliberate". The exit status says
# only that the script reached its end.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*" >&2; echo "FAILED: $*"; exit 1; }
# wait_for SECONDS 'COMMAND': poll every 2 seconds until COMMAND succeeds.
wait_for() { local t0=$SECONDS; until eval "$2" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$1" ] && { echo "TIMED OUT after $1s waiting for: $2"; return 1; }; sleep 2; done; }
step() { echo "step $1 starts at ${SECONDS}s" >&2; echo "## step $1: $2"; }

GO_V=1.26.12 KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 PROM_V=3.16.0
SETUP_ENVTEST_V=v0.25.3 ENVTEST_K8S=1.37.0 GWAPI_V=v1.7.0 EG_V=v1.10.1
EG_CHART=sha256:5f9c690878489c3560d841a73a9d1228ed6616bbb4e40844aee9a853e0fdee9a
# llama.cpp v1.2.0: the server image serves, the full image converts and quantises.
SERVER=ghcr.io/ggml-org/llama.cpp@sha256:e3f7294ef852457f7eaebcd34bf021e26a5d3433d5f8f01183787debd3e109ca
FULL=ghcr.io/ggml-org/llama.cpp@sha256:e3db2e54fd94373e50a1a2b225a6b910a34006e5f670b37ab509bc90944ce1a7
PYTHON=python@sha256:df5f432ededef71dda688441d1e57f631b2427541ac6cce5cf65da41745d3f76 # 3.12-slim
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
INSTRUCT_REV=12fd25f77366fa6b3b4b768ec3050bf629380bac BASE_REV=93efa2f097d58c2a74874c7e644dbc9b0cee75a2
ARC_REV=210d026faf9955653af8916fad021475a3f00453 SQUAD_REV=7b6d24c440a36b6815f21b70d25016731768db1f
ARC_SHA=4160597d618ae851c7eb04e281574f3f654776216ac6b6641588d64527b47177
SQUAD_SHA=8c6646d36bd5a95061e076788cf3161d11f6f3e7d625dac7a83bbed0a49f69f7
QUESTIONS_SHA=5b5286e2ddba8d7afc864e8324a3bbb2de06645bcd4dbef597465e38f0b19d32
SET_SHA=c9a06a823986a67836708e137d02aac21996676ca4947002736ed6aeeeedb0d7
IMG=p12-27/model-release:v1
SYS=p12-27-system EVAL=p12-27-eval SERVE=p12-27-serve OPEN=p12-27-open GW=envoy-gateway-system
GW_CRDS='\.(gateway\.networking\.k8s\.io|gateway\.networking\.x-k8s\.io|gateway\.envoyproxy\.io)$'

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
EX="$REPO/full-guide/examples/model-release"
[ -f "$EX/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in curl jq tar gcc base64 patch python3; do command -v $t >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unsupported ;; esac
case "$os-$arch" in
  linux-amd64)  GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
                ENVTEST_SHA512=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a ;;
  darwin-arm64) GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a
                ENVTEST_SHA512=fb38cfacdd71b5e97a4d4cceac861af5f55069cf783f0e49cf181bfc32eb3e557c2091a534dc5d38f1b92c5ba142bc1979f215a5385b3630ea6a661be6fa161b ;;
  *) echo "unsupported host $os-$arch (linux-amd64 and darwin-arm64 are pinned)" >&2; exit 2 ;;
esac

# Under the home directory: some Docker VMs share nothing else with containers.
work=$(mktemp -d "$HOME/p12-27.XXXXXX") && cd "$work" || exit 1
mkdir bin dl models out; chmod 755 models
export PATH="$work/bin:$work/go/bin:$PATH"
export GOROOT="$work/go" GOPATH="$work/gopath" GOBIN="$work/bin" GOCACHE="$work/gocache" GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org
made_cluster_objects=0 PIDS="" have_tools="" have_models="" have_cluster=""
cleanup() {
  rm -f load.on
  [ -n "$PIDS" ] && kill $PIDS 2>/dev/null
  if [ "$made_cluster_objects" = 1 ]; then
    kubectl delete ns $SERVE $EVAL $SYS $OPEN --ignore-not-found --timeout=120s >/dev/null 2>&1
    kubectl delete gatewayclass p12-27 --ignore-not-found >/dev/null 2>&1
    helm uninstall eg -n $GW >/dev/null 2>&1
    kubectl delete ns $GW --ignore-not-found --timeout=120s >/dev/null 2>&1
    kubectl delete pv p12-27-models-eval p12-27-models-serve --ignore-not-found >/dev/null 2>&1
    kubectl delete crd modelreleases.release.bookstore.example --ignore-not-found >/dev/null 2>&1
    # helm uninstall keeps a chart's CRDs. There were none before this run.
    local crds
    crds=$(kubectl get crd -o name 2>/dev/null | grep -E "$GW_CRDS")
    [ -n "$crds" ] && kubectl delete $crds --timeout=120s >/dev/null 2>&1
    kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io --ignore-not-found >/dev/null 2>&1
    echo "cleanup: $(kubectl get crd -o name | grep -cE "$GW_CRDS") gateway CRDs left" >&2
    for n in $(kind get nodes --name "$CLUSTER" 2>/dev/null); do docker exec "$n" rm -rf /models >/dev/null 2>&1; done
  fi
  docker rm -f p12-27-engine >/dev/null 2>&1
  docker image rm $IMG >/dev/null 2>&1
  cd / && chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"
}
trap cleanup EXIT

# fetch URL FILE SHA256: download, compare with the pin, remove on a mismatch.
fetch() {
  curl -fsSL --retry 5 --retry-all-errors -o "$2" "$1" || fail "download: $1"
  [ "$(sha256_of "$2")" = "$3" ] || { rm -f "$2"; fail "$(basename "$2"): CHECKSUM MISMATCH"; }
  echo "$(basename "$2"): sha256 ${3:0:16}... matches the pin"
}
# Test timings differ from run to run, so they are replaced.
tidy() { sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(ok[[:space:]]+[^[:space:]]+).*/\1/'; }

# ---- tools and code, no cluster ----
s1() {
  step 1 "tools, each at a pinned release and checked against its SHA-256"
  fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" bin/kind "$KIND_SHA"
  fetch "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" bin/kubectl "$KUBECTL_SHA"
  fetch "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" dl/helm.tgz "$HELM_SHA"
  tar -xzf dl/helm.tgz -C bin --strip-components=1 "$os-$arch/helm"
  local pt="prometheus-$PROM_V.$os-$arch"
  fetch "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/$pt.tar.gz" "dl/$pt.tar.gz" "$PROM_SHA"
  tar -xzf "dl/$pt.tar.gz" -C bin --strip-components=1 "$pt/promtool"
  chmod +x bin/kind bin/kubectl
  fetch "https://go.dev/dl/go$GO_V.$os-$arch.tar.gz" dl/go.tgz "$GO_SHA"
  tar -xzf dl/go.tgz -C "$work" && echo "go$GO_V unpacked"
  cp -R "$EX" "$work/src"
  (cd src && go mod download) || fail "go mod download"
  (cd src && go build -o "$work/bin/" ./cmd/scorer ./cmd/model-release) || fail "go build"
  echo
}
ensure_tools() { [ -n "$have_tools" ] || { have_tools=1; s1; }; }

# The checks on the cluster come before anything slow, and pin the context.
preflight() {
  local ctx n
  ctx=$(kubectl config current-context)
  case "$ctx" in kind-*) CLUSTER=${ctx#kind-} ;; *) fail "the kubectl context is $ctx, not a kind cluster" ;; esac
  kubectl config view --minify --flatten --raw > "$work/kubeconfig" || fail "cannot copy the context $ctx"
  chmod 600 "$work/kubeconfig"; export KUBECONFIG="$work/kubeconfig"
  kubectl get ns default >/dev/null || fail "cannot reach the cluster of $ctx"
  for n in $SYS $EVAL $SERVE $OPEN $GW; do kubectl get ns "$n" >/dev/null 2>&1 && fail "namespace $n exists; this lab makes its own"; done
  kubectl get crd -o name | grep -qE "$GW_CRDS" && fail "Gateway API or Envoy Gateway CRDs exist; use a fresh kind cluster (the lab installs and deletes its own)"
}

s2() {
  ensure_tools
  step 2 "the controller and its tests under the race detector"
  run <<'CMD'
(cd src && find . -name '*.go' ! -name '*_test.go' ! -path './rebuild/*' | xargs wc -l | tail -n 1; find . -name '*_test.go' | xargs wc -l | tail -n 1)
CMD
  run <<'CMD'
(cd src && go vet ./... && CGO_ENABLED=1 go test -race -count=1 -v ./internal/... 2>&1 | grep -E '^(--- |ok|FAIL)|takes [0-9]+ writes|kill points|where the walks' | tidy)
CMD
}

s3() {
  ensure_tools
  step 3 "(deliberate) two broken builds: a generated Job name, and a health check that divides by zero requests"
  run <<'CMD'
(cd src && go test -tags genname -count=1 -run 'TestKilledAfterEveryWrite' ./internal/release/ 2>&1 | grep -vE '^=== ' | head -n 6 | tidy)
CMD
  run <<'CMD'
(cd src && go test -tags zerodiv -count=1 -run 'TestDecisions|TestJudge' ./internal/release/ 2>&1 | grep -vE '^=== ' | tidy)
CMD
}

s4() {
  ensure_tools
  step 4 "a real API server (envtest): the CRD's rules, and apply against a person's patch"
  fetch "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GWAPI_V/standard-install.yaml" dl/gateway-api.yaml 4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1
  go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'
  local index
  index=$(curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml | awk -v f="envtest-v$ENVTEST_K8S-$os-$arch.tar.gz:" '$1==f{getline; print $2}')
  [ "$index" = "$ENVTEST_SHA512" ] || fail "envtest-releases.yaml: HASH MISMATCH"
  export KUBEBUILDER_ASSETS=$(setup-envtest use "$ENVTEST_K8S" --bin-dir "$work/envtest" -p path 2>/dev/null)
  [ -x "$KUBEBUILDER_ASSETS/kube-apiserver" ] || fail "setup-envtest left no checked kube-apiserver"
  export GATEWAY_CRDS="$work/dl/gateway-api.yaml"
  run <<'CMD'
(cd src && go test -count=1 -v -run TestAgainstAnAPIServer ./internal/release/ 2>&1 | grep -E '^(--- |ok|FAIL)|envtest_test' | tidy)
CMD
  unset KUBEBUILDER_ASSETS GATEWAY_CRDS
}

s5() {
  ensure_tools
  step 5 "the three alert rules, checked and tested with promtool"
  run <<'CMD'
(cd src/deploy && promtool check rules alerts.rules.yml && promtool test rules alerts.test.yaml)
CMD
}

s6() {
  ensure_tools
  step 6 "rebuild it: pause and resume. The checks fail as shipped and pass with the sealed answer"
  run <<'CMD'
(cd src && bash rebuild/check.sh . 2>&1 | grep -vE '^=== ' | cut -c1-150 | tidy; echo "exit=${PIPESTATUS[0]}")
CMD
  cp -R src rebuilt
  base64 -d < rebuilt/rebuild/answer/pause.patch.b64 > pause.patch || fail "the sealed answer did not decode"
  run <<'CMD'
(cd rebuilt && patch -p1 < ../pause.patch && bash rebuild/check.sh . 2>&1 | tidy)
CMD
}

# ---- the model files ----
s7() {
  ensure_tools
  step 7 "the weights and the question sets by revision and checksum; conversion; three changed copies"
  local part repo rev sum f
  while read -r sum f; do
    part=$(echo "$f" | cut -d/ -f2); f=${f##*/}
    if [ "$part" = instruct ]; then repo=SmolLM2-135M-Instruct rev=$INSTRUCT_REV; else repo=SmolLM2-135M rev=$BASE_REV; fi
    mkdir -p "st/$part"
    fetch "https://huggingface.co/HuggingFaceTB/$repo/resolve/$rev/$f" "st/$part/$f" "$sum" >/dev/null
  done < src/data/models.sha256
  echo "$(wc -l < src/data/models.sha256 | tr -d ' ') weight and tokenizer files match their pinned SHA-256"
  mkdir q
  fetch "https://huggingface.co/datasets/allenai/ai2_arc/resolve/$ARC_REV/ARC-Easy/test-00000-of-00001.parquet" q/arc-easy-test.parquet "$ARC_SHA"
  fetch "https://huggingface.co/datasets/rajpurkar/squad/resolve/$SQUAD_REV/plain_text/validation-00000-of-00001.parquet" q/squad-validation.parquet "$SQUAD_SHA"
  cp src/data/prep_questions.py src/data/make_set.py src/data/requirements.txt src/data/damage.py q/
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$work/q:/q" "$PYTHON" sh -c \
    'pip install -q --require-hashes --no-deps --target /tmp/p -r /q/requirements.txt 2>&1 | grep -v notice; PYTHONPATH=/tmp/p python -P /q/prep_questions.py /q /q/questions.json' || fail "preparing the questions"
  [ "$(sha256_of q/questions.json)" = "$QUESTIONS_SHA" ] || { rm -f q/questions.json; fail "questions.json: CHECKSUM MISMATCH"; }
  python3 -I q/make_set.py q/questions.json q/set.json
  [ "$(sha256_of q/set.json)" = "$SET_SHA" ] || { rm -f q/set.json; fail "set.json: CHECKSUM MISMATCH"; }
  echo "the gate's set: $(jq -r '"\(.mc|length) multiple choice, \(.gen|length) short answers"' q/set.json), sha256 ${SET_SHA:0:16}..."
  for part in instruct base; do
    docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e USER=lab -v "$work:/w" --entrypoint python3 "$FULL" \
      /app/convert_hf_to_gguf.py "/w/st/$part" --outtype f16 --outfile "/w/models/$part.gguf" >convert.log 2>&1 || { tail -5 convert.log; fail "convert $part"; }
    rm -rf "st/$part"
  done
  local v
  for v in flip-exp zero-rows; do
    docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e USER=lab -v "$work:/w" --entrypoint python3 "$FULL" \
      -I /w/q/damage.py "$v" /w/models/instruct.gguf /w/models/base.gguf "/w/models/$v.gguf" || fail "damage $v"
  done
  docker run --rm --network none --user "$(id -u):$(id -g)" -v "$work:/w" --entrypoint /app/llama-quantize "$FULL" \
    /w/models/instruct.gguf /w/models/q8.gguf Q8_0 >quantize.log 2>&1 || { tail -5 quantize.log; fail "quantize"; }
  chmod 644 models/*.gguf
  cp q/set.json models/set.json
  for v in instruct base flip-exp zero-rows q8; do
    local s; s=$(sha256_of "models/$v.gguf")
    printf '%-10s %10s bytes  sha256 %s\n' "$v" "$(wc -c < "models/$v.gguf" | tr -d ' ')" "$s"
    eval "SHA_$(echo "$v" | tr -d -)=$s"
  done
  echo
}
ensure_models() { [ -n "$have_models" ] || { have_models=1; s7; }; }

# ---- what a score can and cannot see ----
# engine FILE [extra server args]: one llama.cpp server on 127.0.0.1:18080.
engine() {
  local file=$1; shift
  docker rm -f p12-27-engine >/dev/null 2>&1
  docker run -d --name p12-27-engine -p 127.0.0.1:18080:8080 --user 65532:65532 --read-only --cap-drop ALL \
    --security-opt no-new-privileges -v "$work/models:/models:ro" "$SERVER" \
    -m "/models/$file" --host 0.0.0.0 --port 8080 -c 4096 -np 4 --cache-ram 0 "$@" >/dev/null || fail "engine $file"
}
# score NAME raw|chat: multiple choice only.
score() { scorer score --url http://127.0.0.1:18080 --questions mc.json --prompt "$2" --out "out/$1-$2.json" || fail "score $1 $2"; }

s8() {
  ensure_models
  step 8 "300 multiple choice questions on the raw prompt and through the chat template"
  jq -c '{mc: .mc, gen: []}' models/set.json > mc.json
  printf '%s' "{% for m in messages %}{% if m['role'] == 'user' %}{{ '[INST] ' + m['content'] + ' [/INST]' }}{% else %}{{ m['content'] }}{% endif %}{% endfor %}" > models/wrong.jinja
  engine instruct.gguf; score instruct raw; score instruct chat
  engine base.gguf; score base raw; score base chat
  echo '(deliberate) the instruct model served with a chat template that is not its own'
  engine instruct.gguf --jinja --chat-template-file /models/wrong.jinja; score wrongtemplate raw; score wrongtemplate chat
  docker rm -f p12-27-engine >/dev/null
  run <<'CMD'
for m in instruct base wrongtemplate; do for p in raw chat; do printf '%-14s %-5s ' $m $p; scorer show out/$m-$p.json; done; done
CMD
  run <<'CMD'
scorer spread out/instruct-chat.json 50,100,300
CMD
}

# ---- the cluster ----
s9() {
  ensure_models
  step 9 "Envoy Gateway, the controller with least RBAC, two empty slots and the route"
  local n f
  made_cluster_objects=1
  DOCKER_BUILDKIT=1 docker build -q -t $IMG src >/dev/null 2>build.log || { tail -20 build.log; fail "docker build"; }
  kind load docker-image --name "$CLUSTER" $IMG >load.log 2>&1 || { tail -5 load.log; fail "kind load"; }
  # Each file goes to the node under its own digest.
  for n in $(kind get nodes --name "$CLUSTER"); do
    docker exec "$n" mkdir -p /models
    for f in instruct flip-exp zero-rows q8; do put "$n" "models/$f.gguf" "$(sha256_of "models/$f.gguf").gguf"; done
    put "$n" models/set.json "$SET_SHA.json"
  done
  kubectl create namespace $GW >/dev/null
  kubectl label namespace $GW pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
  helm pull oci://docker.io/envoyproxy/gateway-helm --version $EG_V >pull.txt 2>&1
  grep -q "Digest: $EG_CHART" pull.txt || { rm -f gateway-helm-$EG_V.tgz; fail "gateway-helm: DIGEST MISMATCH"; }
  echo "gateway-helm $EG_V: chart digest matches the pin"
  cat > eg-values.yaml <<'YAML'
global:
  images:
    envoyGateway: {image: "docker.io/envoyproxy/gateway:v1.10.1@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd"}
YAML
  helm install eg gateway-helm-$EG_V.tgz -n $GW -f eg-values.yaml --wait --timeout 5m >helm.log 2>&1 || { tail -20 helm.log; fail "helm install"; }
  local api
  api=$(kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  sed "s#192\.0\.2\.1/32#$api/32#" src/deploy/controller.yaml > controller.yaml
  run <<'CMD'
kubectl apply -f src/deploy/crd.yaml && kubectl wait --for=condition=Established crd/modelreleases.release.bookstore.example --timeout=60s
kubectl apply -f src/deploy/base.yaml -f src/deploy/serving.yaml -f src/deploy/gateway.yaml -f controller.yaml
CMD
  model-release --print-route llm > route.json
  run <<'CMD'
kubectl apply -n p12-27-serve --server-side --field-manager=model-release -f route.json
kubectl -n p12-27-system rollout status deploy/model-release --timeout=240s
kubectl -n p12-27-serve wait --for=condition=Programmed gateway/llm --timeout=300s
kubectl get pods -n envoy-gateway-system -o json | jq -r '.items[] | .metadata.name as $p | .spec.containers[] | "\(.name) \(.image | sub("@sha256:(?<d>.{12}).*"; "@sha256:\(.d)..."))"'
A=system:serviceaccount:p12-27-system:model-release
printf 'patch httproute llm: ';   kubectl auth can-i patch httproutes/llm -n p12-27-serve --as=$A 2>/dev/null
printf 'patch any httproute: ';   kubectl auth can-i patch httproutes -n p12-27-serve --as=$A 2>/dev/null
printf 'create deployments: ';    kubectl auth can-i create deployments -n p12-27-serve --as=$A 2>/dev/null
printf 'read secrets: ';          kubectl auth can-i get secrets -n p12-27-serve --as=$A 2>/dev/null
CMD
  local svc; svc=$(kubectl get svc -n $GW -l gateway.envoyproxy.io/owning-gateway-name=llm -o jsonpath='{.items[0].metadata.name}')
  kubectl port-forward -n $GW "svc/$svc" 18081:80 >/dev/null 2>&1 & PIDS="$PIDS $!"
}
put() { docker cp "$2" "$1:/models/$3" >/dev/null && docker exec "$1" chmod 444 "/models/$3" || fail "copy $3 to the node"; }

# mr NAME MODELSHA SAMEMODEL [CPU] [DEADLINE]: a ModelRelease file and apply it.
mr() {
  cat > "$1.yaml" <<YAML
apiVersion: release.bookstore.example/v1alpha1
kind: ModelRelease
metadata: {name: $1, namespace: $SERVE}
spec:
  route: llm
  model: $2
  image: $SERVER
  questions: $SET_SHA
  sameModel: $3
  cpu: "${4:-2}"
  margins: {accuracy: 30, goldProbability: 20, contains: 30, agreement: 950}
  traffic:
    steps: [10, 50, 100]
    holdSeconds: 30
    deadlineSeconds: ${5:-240}
    minRequests: 20
    latencyLimitMs: 2500
    maxSlowPercent: 5
    maxErrorPercent: 2
YAML
  printf '$ kubectl apply -f %s.yaml   # model %s..., sameModel %s, cpu %s\n' "$1" "${2:0:12}" "$3" "${4:-2}"
  kubectl apply -f "$1.yaml" 2>&1
}
get() { kubectl -n $SERVE get mr "$1" -o jsonpath="{$2}" 2>/dev/null; }
# watch_mr NAME [UNTIL]: print each change of phase or weight, until the release
# is done, or until the line holds UNTIL.
watch_mr() {
  local t0=$SECONDS last="" now phase
  while [ $((SECONDS-t0)) -lt 600 ]; do
    now=$(kubectl -n $SERVE get mr "$1" -o json 2>/dev/null | jq -r '"\(.status.phase // "") weight=\(.status.weight // 0) \(.status.reason // "")"')
    [ -n "$now" ] && [ "$now" != "$last" ] && { printf 't+%3ss  %s\n' $((SECONDS-t0)) "$now"; last=$now; }
    phase=${now%% *}
    case $phase in Released|Rejected|RolledBack|NeedsPerson) break ;; esac
    [ -n "$2" ] && case "$now" in *"$2"*) break ;; esac
    sleep 2
  done
  [ $((SECONDS-t0)) -ge 600 ] && echo "TIMED OUT watching $1"
  echo "status: $(get "$1" .status.message)"
}
weights() { kubectl -n $SERVE get httproute llm -o json | jq -r '.spec.rules[0].backendRefs | map("\(.name) \(.weight)") | join(", ")'; }

# Two clients that ask one question after another through the gateway.
load_start() {
  : > load.log; touch load.on
  local i
  for i in 1 2; do
    ( while [ -f load.on ]; do
        rm -f "h$i"
        r=$(curl -s -m 60 -o /dev/null -D "h$i" -w '%{http_code} %{time_total}' http://127.0.0.1:18081/v1/chat/completions \
          -H 'Content-Type: application/json' -d '{"messages":[{"role":"user","content":"Why does ice float on water?"}],"max_tokens":24,"temperature":0}')
        s=$(tr -d '\r' < "h$i" 2>/dev/null | awk 'tolower($1)=="x-model-slot:" {print $2}')
        echo "$r ${s:-none}" >> load.log
        sleep 0.2
      done ) &
  done
}
load_stop() { rm -f load.on; sleep 3; }
load_summary() {
  awk '{n[$3]++; t[$3]+=$2; if ($1!=200) {e[$3]++; code[$1]++}; if ($2>2.5) s[$3]++}
    END {for (k in n) printf "%-6s %5d requests, %d not 200, %d slower than 2.5 s, mean %.2f s\n", k, n[k], e[k], s[k], t[k]/n[k]
         for (c in code) printf "status %s: %d\n", c, code[c]}' load.log | sort
}

s10() {
  step 10 "the first release, and a shard of its evaluation killed on the way"
  mr v1 "$SHA_instruct" false
  run <<'CMD'
cat v1.yaml
CMD
  wait_for 120 "kubectl -n $EVAL get pods -l job-name --field-selector=status.phase=Running --no-headers | grep -q evaluate"
  sleep 20
  echo "(deliberate) delete one of the two running evaluation Pods"
  run <<'CMD'
kubectl -n p12-27-eval delete pod $(kubectl -n p12-27-eval get pods --field-selector=status.phase=Running -o name | grep evaluate | head -n 1 | cut -d/ -f2) --wait=false
CMD
  sleep 30
  run <<'CMD'
kubectl -n p12-27-eval get pods -o json | jq -r '[.items[] | select(.status.phase=="Running")][0] | "token mounted: \(.spec.automountServiceAccountToken), model volume read-only: \(.spec.volumes[0].persistentVolumeClaim.readOnly), containers: \([.spec.initContainers[].name, .spec.containers[].name] | join(" "))"'
CMD
  cat > probe.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $BUSYBOX # busybox 1.36
      command: [sh, -c, "sleep 5; wget -S --spider -T 8 http://1.1.1.1 2>&1 | grep -q 'HTTP/' && echo the internet answers || echo no route out"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
  kubectl create namespace $OPEN >/dev/null
  kubectl label namespace $OPEN pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
  echo 'the same Pod in the evaluation namespace and in one with no NetworkPolicy:'
  run <<'CMD'
for ns in p12-27-eval p12-27-open; do kubectl -n $ns apply -f probe.yaml >/dev/null; done
for ns in p12-27-eval p12-27-open; do kubectl -n $ns wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe --timeout=120s >/dev/null; printf '%-13s ' $ns; kubectl -n $ns logs probe; kubectl -n $ns delete pod probe >/dev/null; done
CMD
  run <<'CMD'
docker exec $(kind get nodes --name "$CLUSTER" | head -n 1) crictl stats 2>/dev/null | awk '/ (engine|score|envoy|llama|controller) / {printf "%-12s %s\n", $2, $4}'
CMD
  watch_mr v1
  [ "$(get v1 .status.phase)" = Released ] || fail "the first release did not happen; nothing later can be compared with it"
  run <<'CMD'
kubectl -n p12-27-eval get job -o custom-columns=JOB:.metadata.name,SUCCEEDED:.status.succeeded,FAILED:.status.failed
uid=$(kubectl -n p12-27-serve get mr v1 -o jsonpath='{.metadata.uid}')
kubectl -n p12-27-eval get configmap v1-results-${uid:0:8} -o json | jq -r '"immutable: \(.immutable), \(.data.results | length) characters of results"'
kubectl -n p12-27-serve get mr v1 -o json | jq -c .status.scores
kubectl -n p12-27-serve get deploy llm-blue llm-green; kubectl -n p12-27-serve get httproute llm -o json | jq -r '.spec.rules[0].backendRefs | map("\(.name) \(.weight)") | join(", ")'
CMD
}
ensure_cluster() { [ -n "$have_cluster" ] || { have_cluster=1; s9; s10; }; }
# Results belong to the release object: its name and the start of its UID.
evalsize() { local uid; uid=$(get "$1" .metadata.uid); kubectl -n $EVAL get configmap "$1-results-${uid:0:8}" -o jsonpath='{.data.results}' > "out/$1.json"; }

s12() {
  ensure_cluster
  step 12 "(deliberate) the same file, served on 0.15 of a CPU: good answers, bad speed"
  mr v2-slow "$SHA_instruct" true 150m
  watch_mr v2-slow Shifting
  echo 'two clients start calling:'
  load_start
  watch_mr v2-slow
  load_stop
  run <<'CMD'
kubectl -n p12-27-serve get mr v2-slow -o json | jq -c .status.scores
kubectl -n p12-27-serve get mr v2-slow -o json | jq -c .status.seen
load_summary
weights
CMD
}

s13() {
  ensure_cluster
  step 13 "(deliberate) the file under the release's name is not the file it names"
  local n
  for n in $(kind get nodes --name "$CLUSTER"); do docker exec "$n" mv "/models/$SHA_q8.gguf" /models/q8.aside; put "$n" models/flip-exp.gguf "$SHA_q8.gguf"; done
  mr v3-swapped "$SHA_q8" true
  watch_mr v3-swapped
  for n in $(kind get nodes --name "$CLUSTER"); do docker exec "$n" mv -f /models/q8.aside "/models/$SHA_q8.gguf"; done
}

s14() {
  ensure_cluster
  step 14 "(deliberate) one flipped bit, released under its own digest"
  mr v4-bitflip "$SHA_flipexp" false
  watch_mr v4-bitflip
  run <<'CMD'
kubectl -n p12-27-serve get mr v4-bitflip -o json | jq -c .status.scores
evalsize v1; evalsize v4-bitflip; scorer compare out/v1.json out/v4-bitflip.json
CMD
}

s15() {
  ensure_cluster
  step 15 "an 8-bit copy as the same model, with no clients calling"
  mr v5-8bit "$SHA_q8" true 2 90
  watch_mr v5-8bit
  run <<'CMD'
evalsize v1; evalsize v5-8bit; scorer compare -same-model out/v1.json out/v5-8bit.json
kubectl -n p12-27-serve get mr v5-8bit -o json | jq -c .status.seen
weights
CMD
}

s16() {
  ensure_cluster
  step 16 "(deliberate) 1 percent of the embedding rows zeroed passes; then a person edits the weights"
  mr v6-zerorows "$SHA_zerorows" false
  watch_mr v6-zerorows Shifting
  load_start
  watch_mr v6-zerorows 'weight=10 ' 
  sleep 10
  echo 'a person takes the candidate out by hand:'
  run <<'CMD'
kubectl -n p12-27-serve patch httproute llm --type=json -p '[{"op":"replace","path":"/spec/rules/0/backendRefs/0/weight","value":100},{"op":"replace","path":"/spec/rules/0/backendRefs/1/weight","value":0}]'
CMD
  watch_mr v6-zerorows
  sleep 10
  run <<'CMD'
evalsize v1; evalsize v6-zerorows; scorer compare out/v1.json out/v6-zerorows.json
weights
kubectl -n p12-27-serve get httproute llm -o json --show-managed-fields | jq -r '.metadata.managedFields[] | "\(.manager) \(.operation) \(.subresource // "spec"): \(.fieldsV1 | (."f:spec" // {}) | keys | join(" "))"'
CMD
  load_stop
  echo 'the person hands the route back. First try: apply what is there, with force'
  owners() { kubectl -n $SERVE get httproute llm -o json --show-managed-fields | jq -r '"owners of spec.rules: " + ([.metadata.managedFields[] | select(.subresource == null and .fieldsV1."f:spec"."f:rules") | .manager] | join(" and "))'; }
  run <<'CMD'
kubectl apply -n p12-27-serve --server-side --force-conflicts --field-manager=model-release -f route.json
owners
CMD
  echo 'applying equal values only shares them. A different value that splits traffic the same way moves them:'
  run <<'CMD'
jq '.spec.rules[0].backendRefs[0].weight = 1' route.json | kubectl apply -n p12-27-serve --server-side --force-conflicts --field-manager=model-release -f -
owners; weights
kubectl -n p12-27-serve scale deploy llm-green --replicas=0
CMD
}

s17() {
  ensure_cluster
  step 17 "one release end to end: the controller killed at 10 percent, the candidate starved at 50"
  local t0=$SECONDS
  mr v7 "$SHA_instruct" true
  watch_mr v7 Shifting
  load_start
  watch_mr v7 'weight=10 ' 
  echo "(deliberate) t+$((SECONDS-t0))s from the apply: delete the controller's Pod"
  run <<'CMD'
kubectl -n p12-27-system logs deploy/model-release | grep '"release":"v7"' > v7-first.log; tail -n 1 v7-first.log | jq -r '"last line: \(.msg) \(.phase // "") \(.result // "")"'
kubectl -n p12-27-system delete pod -l app=model-release
CMD
  watch_mr v7 'weight=50 '
  local slot; slot=$(get v7 .status.slot)
  echo "(deliberate) t+$((SECONDS-t0))s: someone resizes the running candidate, llm-$slot, down to 0.15 of a CPU"
  run <<'CMD'
kubectl -n p12-27-serve patch $(kubectl -n p12-27-serve get pod -l app=llm-$(get v7 .status.slot) -o name) --subresource resize -p '{"spec":{"containers":[{"name":"llama","resources":{"requests":{"cpu":"150m"},"limits":{"cpu":"150m"}}}]}}'
CMD
  watch_mr v7
  echo "t+$((SECONDS-t0))s: rolled back"
  sleep 15
  load_stop
  run <<'CMD'
{ cat v7-first.log; kubectl -n p12-27-system logs deploy/model-release | grep '"release":"v7"'; } | jq -r 'select(.msg=="phase" or (.msg|startswith("step"))) | "\(.time[11:19]) \(.msg) \(.phase // "") \(.why // .reason // "") \(.result // "")"'
kubectl -n p12-27-serve get mr v7 -o json | jq -c '{seen: .status.seen, weight: (.status.weight // 0)}'
load_summary
weights
CMD
}

s18() {
  ensure_cluster
  step 18 "what is left: every release, one evaluation each, the metrics, the footprint"
  run <<'CMD'
kubectl -n p12-27-serve get mr
kubectl -n p12-27-eval get job -o custom-columns=JOB:.metadata.name,SUCCEEDED:.status.succeeded,FAILED:.status.failed
CMD
  kubectl -n $SYS port-forward deploy/model-release 18090:8080 >/dev/null 2>&1 & local pf=$!
  wait_for 30 'curl -fsS http://127.0.0.1:18090/metrics'
  run <<'CMD'
curl -fsS http://127.0.0.1:18090/metrics | grep -E '^modelrelease_info'
CMD
  kill $pf 2>/dev/null
  run <<'CMD'
for n in $(kind get nodes --name "$CLUSTER"); do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $n; docker exec $n cat /sys/fs/cgroup/memory.peak; done
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory here'
kubectl get pods -A --no-headers | awk '$5>0' | awk '{print "restarts:", $1, $2, $5}'
CMD
}

ALL="1 2 3 4 5 6 7 8 9 10 12 13 14 15 16 17 18"
if [ -z "${LAB_ONLY:-}" ]; then
  s1; have_tools=1
  preflight
  s2; s3; s4; s5; s6
  s7; have_models=1
  s8
  s9; s10; have_cluster=1
  s12; s13; s14; s15; s16; s17; s18
else
  for i in $LAB_ONLY; do
    case " $ALL " in *" $i "*) ;; *) fail "no step $i" ;; esac
  done
  for i in $LAB_ONLY; do
    [ "$i" -ge 9 ] && { ensure_tools; preflight; break; }
  done
  for i in $LAB_ONLY; do
    case $i in 1) ensure_tools ;; 7) ensure_models ;; 9|10) ensure_cluster ;; *) "s$i" ;; esac
  done
fi
echo "lab 12-27 reached its end"
