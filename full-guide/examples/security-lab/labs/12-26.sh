#!/usr/bin/env bash
# Chapter 12.26: an LLM gateway in Go. Tier A (kind).
#
# The program is examples/llm-gateway. The script tests it, builds it, runs it
# in front of two CPU model simulators and breaks one thing at a time (the
# BROKEN variable leaves one fix out), measuring from a client Pod.
#
# It uses a kind cluster you already have: the kubectl context must start with
# kind- (00.07 builds one). It creates the namespaces p12-26-models,
# p12-26-gateway and p12-26-client, all at Pod Security "restricted", with their
# workloads and NetworkPolicies, builds two images with your local Docker engine
# and loads them into that cluster. It deletes the namespaces, the images it
# built and its work directory when it ends. LAB_KEEP=1 keeps the namespaces.
# It refuses a remote Docker engine. Nothing here reaches a cloud. There is no
# GPU and no model: the simulator only keeps time and counts tokens.
#
# Needs: a local Docker engine, curl, jq, openssl and tar. kind and kubectl are
# downloaded at pinned releases and checked against their published SHA-256.
#
# LAB_ONLY="3 4" runs only those steps, with the set-up they need.
set +e

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
SIM=ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
GO_IMAGE=golang:1.26.12@sha256:32e4116251cf38ec753a68834050bf4c973d3fd6678ffc02a0d932d1bcd4b0f3
STATICCHECK=2026.2.2
NSM=p12-26-models NSG=p12-26-gateway NSC=p12-26-client
GW_IMG=p12-26/gateway:lab LOAD_IMG=p12-26/load:lab

die() { echo "FAILED: $1" >&2; exit 1; }
FAILED=0
# A claim the chapter makes did not hold: say so, carry on, exit 1 at the end.
bad() { echo "FAILED: $1" >&2; FAILED=1; }
# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >"$work/last" 2>&1; cat "$work/last"; echo; }
# The last block's output must match.
want() { grep -qE -- "$1" "$work/last" || bad "expected '$1' in the output above"; }
step() { echo "## step $1: $2"; }
only() { [ -z "${LAB_ONLY:-}" ] || [[ " $LAB_ONLY " == *" $1 "* ]]; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
MOD="$REPO/full-guide/examples/llm-gateway"
[ -f "$MOD/go.mod" ] || die "not in the repository: $REPO"
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || die "docker is not reachable"
for tool in curl jq openssl tar; do command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"; done

work=$(mktemp -d) || exit 1
mkdir "$work/bin" "$work/files"
HAVE_NS=0 BUILT=0
cleanup() {
  if [ "$HAVE_NS" = 1 ] && [ "${LAB_KEEP:-0}" != 1 ]; then
    kubectl delete ns "$NSM" "$NSG" "$NSC" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  [ "$BUILT" = 1 ] && docker image rm "$GW_IMG" "$LOAD_IMG" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
fetch_tool() { # fetch_tool NAME URL SHA256
  curl -fsSL --retry 5 --retry-all-errors -o "$work/bin/$1" "$2" || die "$1: download failed"
  [ "$(sha256_of "$work/bin/$1")" = "$3" ] || { rm -f "$work/bin/$1"; die "$1: checksum mismatch, it was removed"; }
  chmod +x "$work/bin/$1"
  echo "$1 ${2##*/download/}: SHA-256 as published"
}
tools() {
  local os arch kind_sha kubectl_sha
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  arch=$(uname -m); case "$arch" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
  case "$os-$arch" in
    linux-amd64)  kind_sha=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d kubectl_sha=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
    linux-arm64)  kind_sha=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 kubectl_sha=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
    darwin-arm64) kind_sha=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f kubectl_sha=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
    darwin-amd64) kind_sha=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 kubectl_sha=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
    *) die "no pinned tools for $os-$arch" ;;
  esac
  fetch_tool kind "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$kind_sha"
  fetch_tool kubectl "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$kubectl_sha"
  export PATH="$work/bin:$PATH"
}

# The Go toolchain runs in a container, fed the module on stdin, so that the
# host needs none and nothing is mounted.
in_go() { tar -C "$MOD" -c . | docker run --rm -i "$GO_IMAGE" sh -ec "mkdir /src && cd /src && tar -x && $1"; }

namespace() {
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $1}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
YAML
}

models_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: model, namespace: $NSM}
spec:
  replicas: 2
  selector: {matchLabels: {app: model}}
  strategy:
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  template:
    metadata: {labels: {app: model}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          image: $SIM # v1.1.0
          args: [--model, bookstore-sim, --mode, random, --port, "8000", --max-num-seqs, "8",
                 --max-model-len, "16384", --time-to-first-token, 300ms, --inter-token-latency, 50ms]
          ports: [{name: http, containerPort: 8000}]
          readinessProbe: {httpGet: {path: /health, port: http}, periodSeconds: 2}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: model, namespace: $NSM}
spec:
  selector: {app: model}
  ports: [{name: http, port: 8000, targetPort: http}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: from-the-gateway, namespace: $NSM}
spec:
  podSelector: {matchLabels: {app: model}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSG}}
          podSelector: {matchLabels: {app: llm-gateway}}
      ports: [{port: 8000}]
---
YAML
}

# gateway_yaml REPLICAS NAME=VALUE... : the extra pairs become environment.
gateway_yaml() {
  local replicas=$1 pair; shift
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: llm-gateway, namespace: $NSG}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: llm-gateway, namespace: $NSM}
rules:
  - apiGroups: [discovery.k8s.io]
    resources: [endpointslices]
    verbs: [list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: llm-gateway, namespace: $NSM}
subjects: [{kind: ServiceAccount, name: llm-gateway, namespace: $NSG}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: llm-gateway}
---
apiVersion: v1
kind: Service
metadata: {name: llm-gateway, namespace: $NSG}
spec:
  selector: {app: llm-gateway}
  ports:
    - {name: http, port: 8080}
    - {name: metrics, port: 9090}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: llm-gateway, namespace: $NSG}
spec:
  podSelector: {matchLabels: {app: llm-gateway}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSC}}}]
      ports: [{port: 8080}, {port: 9090}]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSM}}
          podSelector: {matchLabels: {app: model}}
      ports: [{port: 8000}]
    # The API server, for the EndpointSlice watch. It is not a Pod, so there is
    # no selector for it; on kind it listens on 6443.
    - ports: [{port: 6443}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: llm-gateway, namespace: $NSG}
spec:
  replicas: $replicas
  selector: {matchLabels: {app: llm-gateway}}
  # Recreate only so that the lab never measures an old configuration.
  strategy: {type: Recreate}
  template:
    metadata: {labels: {app: llm-gateway}}
    spec:
      serviceAccountName: llm-gateway
      automountServiceAccountToken: true # it watches EndpointSlices
      terminationGracePeriodSeconds: 30
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: gateway
          image: $GW_IMG
          imagePullPolicy: Never
          ports: [{name: http, containerPort: 8080}, {name: metrics, containerPort: 9090}]
          env:
            - {name: MODEL_NAMESPACE, value: $NSM}
            - {name: MODEL_SERVICE, value: model}
            - {name: KEYS_FILE, value: /keys/keys.json}
            - {name: OTEL_SERVICE_NAME, value: llm-gateway}
YAML
  for pair in "$@"; do printf '            - {name: %s, value: "%s"}\n' "${pair%%=*}" "${pair#*=}"; done
  cat <<YAML
          readinessProbe: {httpGet: {path: /healthz, port: metrics}, periodSeconds: 1}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: keys, mountPath: /keys, readOnly: true}]
      volumes: [{name: keys, secret: {secretName: llm-gateway-keys}}]
YAML
}

client_yaml() {
  cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: load, namespace: $NSC}
spec:
  podSelector: {matchLabels: {app: load}}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSG}}}]
      ports: [{port: 8080}, {port: 9090}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: load, namespace: $NSC}
spec:
  replicas: 1
  selector: {matchLabels: {app: load}}
  template:
    metadata: {labels: {app: load}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: load
          image: $LOAD_IMG
          imagePullPolicy: Never
          args: [idle]
          envFrom: [{secretRef: {name: load-keys}}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 16Mi}, limits: {memory: 128Mi}}
YAML
}

# gateway NAME=VALUE... : run the gateway with exactly these settings and wait.
REPLICAS=1
gateway() {
  printf '$ gateway%s\n' "${*:+ $*}"
  gateway_yaml "$REPLICAS" "$@" >"$work/files/gateway.yaml"
  kubectl apply -f "$work/files/gateway.yaml" >"$work/apply" 2>&1 || { cat "$work/apply"; die "the gateway manifest was refused"; }
  # A restart even when nothing changed, so budgets and counters start at zero.
  kubectl rollout restart deployment/llm-gateway -n "$NSG" >/dev/null
  kubectl rollout status deployment/llm-gateway -n "$NSG" --timeout=120s >/dev/null || die "the gateway did not become ready"
  for _ in $(seq 60); do
    [ "$(kubectl get pods -n "$NSG" -l app=llm-gateway --no-headers 2>/dev/null | wc -l | tr -d ' ')" = "$REPLICAS" ] && break
    sleep 1
  done
  sleep 2
  echo
}

client() { kubectl exec -n "$NSC" deploy/load -- /app "$@"; }
metrics() { client get "http://llm-gateway.$NSG:9090/metrics" | grep -E "$1"; }
# A gauge or counter summed over the model servers, read through the API server.
model_metric() {
  local p total=0 v
  for p in $(kubectl get pods -n "$NSM" -l app=model --field-selector=status.phase=Running -o name); do
    v=$(kubectl get --raw "/api/v1/namespaces/$NSM/pods/${p#pod/}:8000/proxy/metrics" | awk -v m="$1" 'index($1, m"{") == 1 || $1 == m {s += $NF} END {printf "%d", s}')
    total=$((total + v))
  done
  echo "$total"
}
# The gateway's own account of the last request of each line asked for.
usage_log() { kubectl logs -n "$NSG" deploy/llm-gateway | grep '"msg":"usage"' | tail -n "${1:-1}" | jq -c '{tenant, tokens_in, tokens_out, estimated, first_token_ms, total_ms, end}'; }

SET_UP=0
set_up() {
  [ "$SET_UP" = 1 ] && return
  SET_UP=1
  step 0 "tools, images, namespaces and two model simulators"
  tools
  local ctx name
  ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-*) ;; *) die "the kubectl context must start with kind-, it is '$ctx'" ;; esac
  name=${ctx#kind-}
  BUILT=1
  docker build -q -t "$GW_IMG" "$MOD" >/dev/null || die "the gateway image did not build"
  docker build -q --build-arg CMD=load -t "$LOAD_IMG" "$MOD" >/dev/null || die "the load image did not build"
  kind load docker-image --name "$name" "$GW_IMG" "$LOAD_IMG" >/dev/null 2>&1 || die "kind load failed"
  HAVE_NS=1
  # After a LAB_KEEP=1 run the client Pod is there already, with the old keys.
  local had_client=0
  kubectl get deployment load -n "$NSC" >/dev/null 2>&1 && had_client=1
  { namespace "$NSM"; namespace "$NSG"; namespace "$NSC"; models_yaml; client_yaml; } >"$work/files/lab.yaml"
  kubectl apply -f "$work/files/lab.yaml" >"$work/apply" 2>&1 || { cat "$work/apply"; die "the manifests were refused"; }
  # Two random keys. The gateway gets their hashes, the client the keys.
  local chat batch
  chat=$(openssl rand -hex 24); batch=$(openssl rand -hex 24)
  jq -n --arg c "$(printf %s "$chat" | openssl dgst -sha256 -r | cut -d' ' -f1)" \
        --arg b "$(printf %s "$batch" | openssl dgst -sha256 -r | cut -d' ' -f1)" \
        '[{tenant:"chat",sha256:$c},{tenant:"batch",sha256:$b}]' >"$work/keys.json"
  kubectl create secret generic llm-gateway-keys -n "$NSG" --from-file="keys.json=$work/keys.json" --dry-run=client -o yaml |
    kubectl apply -f - >/dev/null 2>&1 || die "no keys Secret"
  printf 'KEY_CHAT=%s\nKEY_BATCH=%s\n' "$chat" "$batch" >"$work/load.env"
  kubectl create secret generic load-keys -n "$NSC" --from-env-file="$work/load.env" --dry-run=client -o yaml |
    kubectl apply -f - >/dev/null 2>&1 || die "no client Secret"
  rm -f "$work/load.env"
  kubectl rollout status deployment/model -n "$NSM" --timeout=240s >/dev/null || die "the simulators did not become ready"
  [ "$had_client" = 1 ] && kubectl rollout restart deployment/load -n "$NSC" >/dev/null
  kubectl rollout status deployment/load -n "$NSC" --timeout=120s >/dev/null || die "the client did not become ready"
  for _ in $(seq 60); do
    [ "$(kubectl get pods -n "$NSC" -l app=load --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 1 ] && break
    sleep 1
  done
  echo "two simulators (first token 300 ms, then 50 ms a token) and a client Pod are ready"
  echo
  gateway
}

step1() {
  step 1 "vet, staticcheck, the tests under the race detector, and a short fuzz run"
  docker pull -q "$GO_IMAGE" >/dev/null || die "cannot pull the Go image"
  run <<'CMD'
in_go "go version && go vet ./... && echo 'vet: clean' && go run honnef.co/go/tools/cmd/staticcheck@$STATICCHECK ./... && echo 'staticcheck: clean'" 2>&1 | grep -v '^go: downloading'
CMD
  want 'staticcheck: clean'
  run <<'CMD'
in_go "go test -race -count=1 ./..." 2>&1 | grep -v '^go: downloading'
CMD
  want '^ok .*internal/gateway'
  grep -q FAIL "$work/last" && bad "a test failed"
  run <<'CMD'
in_go "go test -run='^\$' -fuzz=FuzzEvents -fuzztime=20s -parallel=2 ./internal/gateway" 2>&1 | grep -v '^go: downloading' | tail -n 3
CMD
  want '^ok .*internal/gateway'
}

step2() {
  set_up
  step 2 "who the caller is, what a request may ask for, and who can reach the models"
  gateway MAX_TOKENS=64
  run <<'CMD'
client one -max 5
client one -max 5 -key guessed-key
client one -max 5 -tenant chat -forge batch
usage_log
CMD
  want 'status=401'; want '"tenant":"chat"'
  run <<'CMD'
client one -max 100000                 # the gateway's cap is 64 here
client one -words 20000                # a 100 kB prompt; the limit is 64 KiB
CMD
  want 'pieces=64 '; want 'status=413'
  echo '# deliberate: the client Pod tries to reach a model server directly'
  run <<'CMD'
client get http://model.p12-26-models:8000/health; echo "exit=$?"
CMD
  want 'exit=1'
  run <<'CMD'
for verb in "list endpointslices.discovery.k8s.io" "watch endpointslices.discovery.k8s.io" "get pods" "get secrets"; do
  echo "$verb: $(kubectl auth can-i $verb -n p12-26-models --as=system:serviceaccount:p12-26-gateway:llm-gateway)"
done
CMD
  want 'get pods: no'
}

# The first_piece_ms values of the last block, in order.
first_pieces() { grep -oE 'first_piece_ms=[0-9]+' "$work/last" | cut -d= -f2 | tr '\n' ' '; }
step3() {
  local a b c d
  set_up
  step 3 "pass the stream through: the client sees each piece when the gateway does"
  gateway
  run <<'CMD'
client one -max 12; usage_log
client one -max 200; usage_log
CMD
  want 'end=done'
  read -r a b <<<"$(first_pieces)"
  echo '# deliberate: the logging middleware wraps the ResponseWriter and hides Flush'
  gateway BROKEN=hide-flush
  run <<'CMD'
client one -max 12; usage_log
client one -max 200; usage_log
CMD
  want 'end=done'
  read -r c d <<<"$(first_pieces)"
  [ "${c:-0}" -gt "${a:-999999}" ] && [ "${d:-0}" -gt "${b:-999999}" ] ||
    bad "with Flush hidden the first piece was not later: $a $b, then $c $d"
}

leave_and_count() {
  run <<'CMD'
before=$(model_metric vllm:generation_tokens_total)
client one -max 200 -leave 1s          # 200 tokens take about 10 s
sleep 1
echo "1 s after the client left: running on the models=$(model_metric vllm:num_requests_running)"
metrics '^gateway_inflight_requests '
sleep 12
echo "tokens the models finished for that request: $(( $(model_metric vllm:generation_tokens_total) - before ))"
metrics '^gateway_orphaned_pieces_total '
usage_log
CMD
}
step4() {
  set_up
  step 4 "the client leaves: the upstream call must end"
  gateway
  leave_and_count
  want 'running on the models=0'; want '"end":"client_gone"'
  echo '# deliberate: the upstream call uses a context that the client cannot cancel'
  gateway BROKEN=detached-context
  leave_and_count
  want 'running on the models=1'; want 'for that request: 200'
}

step5() {
  set_up
  step 5 "three clocks"
  gateway TTFT_TIMEOUT=2s IDLE_TIMEOUT=1s TOTAL_TIMEOUT=60s
  echo '# a healthy 10 s answer passes a 2 s first-token clock and a 1 s gap clock'
  run <<'CMD'
client one -max 200; usage_log
CMD
  want 'pieces=200 end=done'
  echo '# deliberate: one clock for everything, set short enough to notice a dead model'
  gateway BROKEN=one-clock TOTAL_TIMEOUT=5s
  run <<'CMD'
client one -max 200; usage_log
CMD
  want 'total_timeout'
  echo '# deliberate: each clock set below what the simulator does, to see it fire'
  gateway TTFT_TIMEOUT=100ms
  run <<'CMD'
client one -max 20; usage_log
CMD
  want 'status=504'; want 'first_token_timeout'
  gateway IDLE_TIMEOUT=20ms
  run <<'CMD'
client one -max 20; usage_log
CMD
  want 'idle_timeout'
}

# A client that stops reading, then a short request for the only slot.
stall_and_ask() {
  run <<'CMD'
client stall -max 1200 -hold 40s > stall.txt 2>&1 &     # a 60 s answer
sleep 30
metrics '^gateway_inflight_requests '
echo "running on the models=$(model_metric vllm:num_requests_running)"
client one -max 5 -tenant batch                         # the gateway has one slot
wait
cat stall.txt; rm stall.txt
usage_log 2
CMD
}
step6() {
  set_up
  step 6 "a client that stops reading holds a slot"
  gateway SLOTS=1 WRITE_TIMEOUT=2s
  stall_and_ask
  want '"end":"client_slow"'; want 'answer complete=false'
  echo '# deliberate: no deadline on the writes'
  gateway SLOTS=1 BROKEN=no-write-deadline
  stall_and_ask
  want 'gateway_inflight_requests 1'
  echo '# a slow reader that does read, 2000 bytes a second, with the deadline on'
  gateway SLOTS=1 WRITE_TIMEOUT=2s
  run <<'CMD'
client stall -max 1200 -hold 40s -rate 2000
usage_log
CMD
}

step7() {
  set_up
  step 7 "the in-flight limit: 429 for one tenant's queue, 503 for the whole gateway"
  gateway SLOTS=2 QUEUE_LEN=2 MAX_WAITING=3
  run <<'CMD'
client many -tenant batch -n 8 -max 100 > batch.txt &
sleep 1
client many -tenant chat -n 4 -max 100
wait
cat batch.txt; rm batch.txt
CMD
  want '429_refused retry_after="1"'; want '503_refused retry_after="5"'
}

two_tenants() {
  run <<'CMD'
client many -tenant batch -n 12 -max 100 > batch.txt &     # 12 answers of 5 s
sleep 1
client many -tenant chat -n 8 -max 10                      # 8 answers of 0.8 s
wait
cat batch.txt; rm batch.txt
CMD
}
# chat's median wait for a slot in the last block.
chat_median() { sed -n 's/^tenant=chat .*queue_wait_ms: median=\([0-9]*\).*/\1/p' "$work/last"; }
step8() {
  local one per
  set_up
  step 8 "fairness by tokens, two slots"
  echo '# deliberate: one queue, first come first served'
  gateway SLOTS=2 BROKEN=fifo
  two_tenants
  one=$(chat_median)
  echo '# a queue per tenant, deficit round robin by token cost'
  gateway SLOTS=2
  two_tenants
  per=$(chat_median)
  [ "${per:-999999}" -lt "${one:-0}" ] || bad "a queue per tenant did not shorten chat's wait: $one, then $per"
}

step9() {
  set_up
  step 9 "a budget of 350 tokens: reserve, call, settle"
  echo '# each request reserves about 105 tokens: 100 of max_tokens and the prompt'
  gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m
  run <<'CMD'
client many -n 20 -max 100
CMD
  want '3 x 200_done'; want '17 x 429_refused'
  echo '# deliberate: check the budget, call the model, then charge'
  gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m BROKEN=check-then-charge
  run <<'CMD'
client many -n 20 -max 100
CMD
  want '20 x 200_done'
  echo '# the honest limit: the budget is in the process, and here are two replicas'
  REPLICAS=2
  gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m
  run <<'CMD'
client many -n 30 -max 100
CMD
  want '6 x 200_done'
  REPLICAS=1
}

step10() {
  set_up
  step 10 "roll the model servers under load"
  gateway SLOTS=8
  run <<'CMD'
kubectl get endpointslices -n p12-26-models -l kubernetes.io/service-name=model -o json | jq -r '.items[].endpoints[] | "\(.targetRef.name) ready=\(.conditions.ready) serving=\(.conditions.serving) terminating=\(.conditions.terminating)"'
CMD
  run <<'CMD'
client loop -for 40s -workers 4 -max 40 > loop.txt &       # 2.3 s answers
sleep 5
kubectl rollout restart deployment/model -n p12-26-models
kubectl rollout status deployment/model -n p12-26-models --timeout=180s | tail -n 1
wait
cat loop.txt; rm loop.txt
metrics '^gateway_requests_total'
kubectl get endpointslices -n p12-26-models -l kubernetes.io/service-name=model -o json | jq -r '.items[].endpoints[] | "\(.targetRef.name) ready=\(.conditions.ready)"'
CMD
  want 'successfully rolled out'
  want 'outcomes=\{"200_done":[0-9]+\}' # every request completed
}

step11() {
  set_up
  step 11 "one usage record, one span and a bounded set of series per request"
  gateway
  run <<'CMD'
client one -words 6 -max 20
sleep 7                                   # spans are exported in batches
kubectl logs -n p12-26-gateway deploy/llm-gateway | grep '"msg":"usage"' | tail -n 1
kubectl logs -n p12-26-gateway deploy/llm-gateway | jq -c 'select(.SpanContext != null) | {Name, TraceID: .SpanContext.TraceID, Status: .Status.Code, Attributes: (.Attributes | add)}' | tail -n 1
echo "lines with the prompt in them: $(kubectl logs -n p12-26-gateway deploy/llm-gateway | grep -c 'book book')"
metrics '^gateway_(requests|tokens|refused)_total'
CMD
  want 'lines with the prompt in them: 0'; want 'gen_ai.usage.output_tokens'
}

step12() {
  step 12 "rebuild it: one retry before the first byte, within a budget"
  docker pull -q "$GO_IMAGE" >/dev/null || die "cannot pull the Go image"
  echo '# the acceptance checks fail on the program as shipped'
  run <<'CMD'
in_go "bash rebuild/check.sh" 2>&1 | grep -v '^go: downloading' | grep -E '^(--- FAIL|FAIL|ok|rebuild)|_test.go' | head -n 12
CMD
  want 'FAIL'
  echo '# and pass with the sealed answer applied to a copy'
  run <<'CMD'
in_go "base64 -d rebuild/answer/retry.patch.b64 | git apply && bash rebuild/check.sh" 2>&1 | grep -v '^go: downloading' | tail -n 4
CMD
  want 'rebuild: PASS'
}

step13() {
  set_up
  step 13 "what the lab used"
  gateway SLOTS=8
  run <<'CMD'
client many -n 32 -max 100
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(kind get nodes --name "$(kubectl config current-context | sed 's/^kind-//')")
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
}

for n in 1 2 3 4 5 6 7 8 9 10 11 12 13; do
  only "$n" && { cd "$work" || exit 1; "step$n"; }
done
[ "$FAILED" = 0 ] && echo "lab 12-26: every check held" || echo "lab 12-26: a check failed, see above"
exit "$FAILED"
