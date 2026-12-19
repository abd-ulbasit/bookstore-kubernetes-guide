#!/usr/bin/env bash
# Chapter 11.15: the platform API, built twice. A self-service InferenceEndpoint
# as a Crossplane v2 composition, then the same API as a kro ResourceGraphDefinition,
# then Score as a workload spec. Tier A (kind).
#
# It runs only against a kind cluster that you own or were given: the kubectl context
# must start with kind-. It creates a disposable lab, so do not run it on a shared
# cluster. Nothing here reaches a cloud, and the "GPUs" are a number written on the
# kind node (a fake nvidia.com/gpu), and the engine is a CPU simulator.
#
# What it creates. Namespaces, all labelled restricted: p11-15-crossplane (Crossplane
# and its two functions), p11-15-kueue, p11-15-kro, p11-15-xp (the endpoints Crossplane
# serves), p11-15-kro-demo (the endpoints kro serves) and p11-15-score. The two endpoint
# namespaces carry a default-deny NetworkPolicy and a GPU quota. The crossplane and kueue
# namespaces carry no NetworkPolicy: the lab applied none to them and tested no network
# path there (chapter 12.20 recorded a default-deny blocking the Kueue controller's
# egress to the API server). Cluster scope: the CRDs of Gateway API
# v1.7.0 and of the ServiceMonitor (the kinds the endpoint expands to), the Crossplane
# and kro CRDs, one fake GPU on the node, one Kueue ClusterQueue, one XRD, two
# Compositions, two ClusterRoles for the composing controllers, and one kro RGD. The
# script removes all of it. The cluster is the harness's and goes with the run.
#
# One at a time. Crossplane is installed, used and removed before kro is installed, so
# the memory the two cost is measured separately. Step 13 prints the node's memory
# after each and the peak of a sampler that ran from the start.
#
# Tools. The crossplane CLI and score-k8s are downloaded at a pinned release and checked
# against the SHA-256 the project publishes. Gateway API, the ServiceMonitor CRD, the
# Kueue chart and the Crossplane chart are checked against pinned SHA-256 values. The kro chart is pulled by
# version and its OCI digest compared with the pin. Images and function packages are
# pinned by digest. Steps that fail on purpose are labelled "deliberate". The exit
# status only says the script reached its end: read the transcript to see each step.
# The crossplane CLI runs the functions of `composition render` in Docker, so the script
# needs a local Docker engine and refuses a remote one.
set +e

# Read commands from stdin, print each exactly as it runs (a line ending in a backslash joins the next), then run it.
run() {
  local cmd line acc=""; cmd=$(cat)
  while IFS= read -r line; do
    acc="${acc:+$acc$'\n'}$line"
    case "$line" in *\\) continue ;; esac
    printf '$ %s\n' "$acc"; eval "$acc" 2>&1 </dev/null; acc=""
  done <<<"$cmd"
  echo
}
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

XP_CHART=2.5.0
XP_CHART_SHA=bba8762b21d33c766fb32f23a18c4af34fabeeb59e90a8e7f2a3f3c55ca1e882
XP_IMAGE_TAG='v2.5.0@sha256:c94d330a1a9db1d407ee3d8f163d8ac3bd9ae0872a3fa3e81381575fe6e05957' # core v2.5.0, index digest
XP_CLI=v2.5.1
GOTPL=xpkg.crossplane.io/crossplane-contrib/function-go-templating:v0.13.3@sha256:583ec9f23a14bc4834e4dd4db9ea97fbe92b44828c30f7c79ed6443bca06008b
AUTOREADY=xpkg.crossplane.io/crossplane-contrib/function-auto-ready:v0.7.5@sha256:28feeeb3309b63657bb37b1de32956ebf963f44d3bc71a0ce7d042b4a127ec6b
SIM=ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617 # v1.1.0
KRO_V=0.10.0
KRO_CHART_DIGEST=sha256:56561368ed4c574520e8bd6a677a2e6c66333fb90e759ff4f2f068341fe9956c
KRO_IMAGE_TAG='v0.10.0@sha256:ec329ba111448553ca9f77f020c875a6348caa0382de79620414bb14a227395e'
KUEUE_V=0.21.1
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb'
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
GW_SHA=4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1
SM_SHA=df0799848d7fcb2beb7c58fbb9443f532a472f55ea12935344c5af8737a3ca75
SCORE_V=0.25.0
XRK=inferenceendpoints.v1beta1.platform.bookstore.example.com
XRA=inferenceendpoints.v1alpha1.platform.bookstore.example.com

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq tar; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
SAMPLER=
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if [ -n "${READY:-}" ]; then
    kubectl delete ns p11-15-xp p11-15-kro-demo p11-15-score --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete resourcegraphdefinition inferenceendpoints.kro.bookstore.example.com --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete xrd inferenceendpoints.platform.bookstore.example.com --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete compositions inferenceendpoint-alpha inferenceendpoint-beta --ignore-not-found >/dev/null 2>&1
    kubectl -n p11-15-xp delete usages.protection.crossplane.io --all --ignore-not-found --timeout=60s >/dev/null 2>&1
    kubectl delete functions.pkg.crossplane.io function-go-templating function-auto-ready --ignore-not-found --timeout=60s >/dev/null 2>&1
    kubectl delete deploymentruntimeconfigs.pkg.crossplane.io p11-15-restricted --ignore-not-found >/dev/null 2>&1
    helm uninstall crossplane -n p11-15-crossplane >/dev/null 2>&1
    helm uninstall kro -n p11-15-kro >/dev/null 2>&1
    kubectl delete clusterqueue p11-15-gpus --ignore-not-found --timeout=60s >/dev/null 2>&1 # before Kueue goes: its finalizer needs the controller
    kubectl delete resourceflavor p11-15-gpu --ignore-not-found --timeout=60s >/dev/null 2>&1
    helm uninstall kueue -n p11-15-kueue >/dev/null 2>&1
    kubectl delete clusterrole,clusterrolebinding p11-15-crossplane-composes p11-15-kro-composes --ignore-not-found >/dev/null 2>&1
    [ -n "$NODE" ] && kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"remove","path":"/status/capacity/nvidia.com~1gpu"}]' >/dev/null 2>&1
    kubectl delete ns p11-15-crossplane p11-15-kueue p11-15-kro --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  XPCLI_SHA=00e56a7a40750d8e6d54c9d9d50bf44a22042f9fb2c27435bebabfbe566d9edb SCORE_SHA=d691abfee3916eef8162917bf73d5167e80421efde092f5b68e4dc252c2d2787 ;;
  linux-arm64)  XPCLI_SHA=928f079f121613b04c42c507823e170c2f80446fea58e8be03747cd8ad14c45d SCORE_SHA=4a0a7d611ffeabe40680f684bb81c61562cba1855f44c688ba9aa7f25c98fa1d ;;
  darwin-arm64) XPCLI_SHA=a77e88a11011ae134eba8fb546eb2853d04b5e54ba2cef3f05a650d0d47c690d SCORE_SHA=84c7ce1d6d2b3470100a0f6a27e7241df95da7074e24f7f863a42815b0e92d16 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with
# the checksum the project publishes. PUBLISHED is a checksum file's URL, or - when there is none for this file.
get() {
  curl -fsSL --retry 5 --retry-all-errors -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL --retry 5 "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}
restricted_ns() { printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    pod-security.kubernetes.io/enforce: restricted\n    pod-security.kubernetes.io/audit: restricted\n    pod-security.kubernetes.io/warn: restricted\n' "$1"; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
READY=1
NODE=$(kubectl get nodes -o name | head -1 | cut -d/ -f2)
NODEC="${ctx#kind-}-control-plane" # kind names the node container <cluster>-control-plane, so this is the cluster kubectl talks to
docker inspect "$NODEC" >/dev/null 2>&1 || { echo "no node container named $NODEC for the context $ctx" >&2; exit 2; }
# A sampler of the node container's memory, one line every 10 seconds; step 13 reads the peak.
( while true; do docker stats --no-stream --format '{{.MemUsage}}' "$NODEC" 2>/dev/null | cut -d/ -f1 >>"$work/mem.txt"; sleep 10; done ) &
SAMPLER=$!
mem_now() { docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' "$NODEC"; }
# top_pods: the five biggest containers by working set, and the sum for everything outside kube-system.
top_pods() {
  docker exec "$NODEC" crictl stats -o json | jq -r '[.stats[] | {ns: .attributes.labels["io.kubernetes.pod.namespace"], name: .attributes.metadata.name, mib: (((.memory.workingSetBytes.value // "0")|tonumber)/1048576|floor)}] as $s
    | ($s | sort_by(-.mib) | .[0:5][] | "\(.mib) MiB \(.ns)/\(.name)"), "outside kube-system: \([$s[] | select(.ns != "kube-system") | .mib] | add) MiB"'
}

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "crossplane CLI $XP_CLI" "https://cli.crossplane.io/stable/$XP_CLI/bin/${os}_${arch}/crossplane" "$XPCLI_SHA" "https://cli.crossplane.io/stable/$XP_CLI/bin/${os}_${arch}/crossplane.sha256" bin/crossplane || exit 2
get "score-k8s $SCORE_V" "https://github.com/score-spec/score-k8s/releases/download/$SCORE_V/score-k8s_${SCORE_V}_${os}_${arch}.tar.gz" "$SCORE_SHA" - score.tgz || exit 2
tar -xzf score.tgz -C bin score-k8s
chmod +x bin/crossplane bin/score-k8s
run <<'CMD'
kubectl version --client | head -1; helm version --short; crossplane version --client; score-k8s --version | head -1
CMD

echo '## step 2: the kinds an endpoint expands to, the fake GPUs, and the namespaces'
get "Gateway API v1.7.0 standard install" "https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml" "$GW_SHA" - gw.yaml || exit 2
get "ServiceMonitor CRD (prometheus-operator v0.96.0)" "https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.96.0/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml" "$SM_SHA" - sm.yaml || exit 2
get "Kueue chart $KUEUE_V" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz" "$KUEUE_CHART_SHA" - kueue.tgz || exit 2
for n in p11-15-crossplane p11-15-kueue p11-15-kro p11-15-xp p11-15-kro-demo p11-15-score; do restricted_ns $n; echo ---; done | kubectl apply -f - | sed 's/ created//'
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
    integrations: {frameworks: ["batch/job"]}
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
YAML
run <<'CMD'
kubectl apply --server-side -f gw.yaml | wc -l; kubectl apply --server-side -f sm.yaml
helm upgrade --install kueue kueue.tgz -n p11-15-kueue --wait --timeout 8m -f kueue-values.yaml | grep -E '^(NAME|STATUS)'
CMD
printf 'apiVersion: kueue.x-k8s.io/v1beta2\nkind: ResourceFlavor\nmetadata: {name: p11-15-probe}\n' >probe.yaml
wait_until 180 eval "kubectl apply --dry-run=server -f probe.yaml" && echo "the Kueue webhooks answer"
# One fake extended resource, as the Kubernetes task "Advertise Extended Resources for a Node" does it.
cat >platform.yaml <<'YAML'
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p11-15-gpu}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p11-15-gpus}
spec:
  namespaceSelector: {}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors:
        - name: p11-15-gpu
          resources: [{name: nvidia.com/gpu, nominalQuota: 2}]
YAML
for ns in p11-15-xp p11-15-kro-demo; do cat >>platform.yaml <<YAML
---
apiVersion: v1
kind: ResourceQuota
metadata: {name: gpus, namespace: $ns}
spec:
  hard: {requests.nvidia.com/gpu: "2"}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $ns}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
YAML
done
run <<CMD
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' | cut -d' ' -f1
CMD
wait_until 120 eval 'kubectl get node "$NODE" -o jsonpath="{.status.allocatable.nvidia\\.com/gpu}" | grep -qx 2'
run <<CMD
kubectl get node "$NODE" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'
CMD
run <<'CMD'
kubectl apply -f platform.yaml
CMD

echo '## step 3: Crossplane v2.5.0 at the restricted level, and two functions'
get "Crossplane chart $XP_CHART" "https://charts.crossplane.io/stable/crossplane-$XP_CHART.tgz" "$XP_CHART_SHA" - crossplane-chart.tgz || exit 2
run <<CMD
helm install crossplane ./crossplane-chart.tgz --namespace p11-15-crossplane --wait --timeout 8m \
  --set rbacManager.deploy=false --set image.tag="$XP_IMAGE_TAG" \
  --set-json 'podSecurityContextCrossplane={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'securityContextCrossplane={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' | grep -E '^(NAME|STATUS)'
CMD
cat >functions.yaml <<YAML
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata:
  name: p11-15-restricted
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: package-runtime
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              resources:
                requests: {cpu: 50m, memory: 64Mi}
                limits: {memory: 256Mi}
              volumeMounts:
                - {name: tmp, mountPath: /tmp}
          volumes:
            - {name: tmp, emptyDir: {}}
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-go-templating
spec:
  package: $GOTPL
  runtimeConfigRef: {name: p11-15-restricted}
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-auto-ready
spec:
  package: $AUTOREADY
  runtimeConfigRef: {name: p11-15-restricted}
YAML
# The RBAC manager is off, so the platform names, in one ClusterRole, every kind Crossplane may write.
# kro gets the same list in step 11, under its own API group. Each ClusterRole is built from rules().
rules() { local g=$1 r r2; cat <<YAML
rules:
  - apiGroups: [$g]
    resources: [inferenceendpoints, inferenceendpoints/status]
    verbs: [get, list, watch, create, update, patch, delete, deletecollection]
YAML
for r in ':services' 'apps:deployments' ':serviceaccounts' 'policy:poddisruptionbudgets' 'monitoring.coreos.com:servicemonitors' 'gateway.networking.k8s.io:httproutes' 'kueue.x-k8s.io:localqueues'; do
  printf '  - apiGroups: ["%s"]\n    resources: [%s]\n    verbs: [get, list, watch, create, update, patch, delete]\n' "${r%%:*}" "${r##*:}"; done; }
{ printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: p11-15-crossplane-composes\n'; rules platform.bookstore.example.com
  printf -- '---\napiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: p11-15-crossplane-composes\nroleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p11-15-crossplane-composes}\nsubjects:\n  - {kind: ServiceAccount, name: crossplane, namespace: p11-15-crossplane}\n'; } >xp-rbac.yaml
run <<'CMD'
kubectl apply -f functions.yaml -f xp-rbac.yaml
kubectl wait --for=condition=Healthy function/function-go-templating function/function-auto-ready --timeout=300s
CMD
mem_now >mem-crossplane-installed.txt

echo '## step 4: the API, version v1alpha1: an XRD, a Composition and one request'
# The XRD is built from a header and one block per version. v1beta1 adds an optional gpus field with no default.
xrd_head() { printf 'apiVersion: apiextensions.crossplane.io/v2\nkind: CompositeResourceDefinition\nmetadata:\n  name: inferenceendpoints.platform.bookstore.example.com\nspec:\n  scope: Namespaced\n  group: platform.bookstore.example.com\n  names: {kind: InferenceEndpoint, plural: inferenceendpoints}\n  versions:\n'; }
xrd_ver() { cat <<YAML
    - name: $1
      served: true
      referenceable: $2
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: [model]
              properties:
                model: {type: string, maxLength: 63}
                replicas: {type: integer, minimum: 1, maximum: 3, default: 1}
$3            status:
              type: object
              properties:
                url: {type: string}
YAML
}
{ xrd_head; xrd_ver v1alpha1 true; } >xrd-alpha.yaml
{ xrd_head; xrd_ver v1alpha1 false; xrd_ver v1beta1 true '                gpus: {type: integer, minimum: 0, maximum: 2}
'; } >xrd-beta.yaml
# One template, three renderings: the Composition's name, the XR version it targets, and --max-num-seqs.
cat >composition.tpl <<'YAML'
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: @@NAME@@
spec:
  compositeTypeRef:
    apiVersion: platform.bookstore.example.com/@@TYPEVER@@
    kind: InferenceEndpoint
  mode: Pipeline
  pipeline:
    - step: render
      functionRef:
        name: function-go-templating
      input:
        apiVersion: gotemplating.fn.crossplane.io/v1beta1
        kind: GoTemplate
        source: Inline
        inline:
          template: |
            {{- $xr := .observed.composite.resource }}
            {{- $name := $xr.metadata.name }}
            {{- $ns := $xr.metadata.namespace }}
            {{- $replicas := $xr.spec.replicas | default 1 | int }}
            {{- $gpus := $xr.spec.gpus | default 0 | int }}
            {{- $seqs := @@SEQS@@ }}
            {{- $obs := .observed.resources | default dict }}
            ---
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: deployment
              labels:
                app.kubernetes.io/name: {{ $name }}
            spec:
              replicas: {{ $replicas }}
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
              template:
                metadata:
                  labels:
                    app.kubernetes.io/name: {{ $name }}
                spec:
                  serviceAccountName: {{ $name }}
                  automountServiceAccountToken: false
                  securityContext:
                    runAsNonRoot: true
                    runAsUser: 65532
                    runAsGroup: 65532
                    seccompProfile:
                      type: RuntimeDefault
                  containers:
                    - name: engine
                      image: @@SIM@@
                      args: ["--model={{ $xr.spec.model }}", "--port=8000", "--max-num-seqs={{ $seqs }}"]
                      ports:
                        - {name: http, containerPort: 8000}
                      readinessProbe:
                        httpGet: {path: /health/ready, port: 8000}
                        periodSeconds: 2
                      resources:
                        requests: {cpu: 50m, memory: 64Mi}
                        limits:
                          memory: 128Mi
                          {{- if gt $gpus 0 }}
                          nvidia.com/gpu: {{ $gpus }}
                          {{- end }}
                      securityContext:
                        allowPrivilegeEscalation: false
                        readOnlyRootFilesystem: true
                        capabilities: {drop: ["ALL"]}
                      volumeMounts:
                        - {name: tmp, mountPath: /tmp}
                  volumes:
                    - {name: tmp, emptyDir: {}}
            ---
            apiVersion: v1
            kind: ServiceAccount
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: serviceaccount
                {{- if hasKey $obs "serviceaccount" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            automountServiceAccountToken: false
            ---
            apiVersion: v1
            kind: Service
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: service
              labels:
                app.kubernetes.io/name: {{ $name }}
            spec:
              selector:
                app.kubernetes.io/name: {{ $name }}
              ports:
                - {name: http, port: 8000, targetPort: http}
            ---
            apiVersion: policy/v1
            kind: PodDisruptionBudget
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: pdb
                {{- if hasKey $obs "pdb" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              maxUnavailable: 1
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
            ---
            apiVersion: monitoring.coreos.com/v1
            kind: ServiceMonitor
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: servicemonitor
                {{- if hasKey $obs "servicemonitor" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
              endpoints:
                - {port: http, path: /metrics, interval: 15s}
            ---
            apiVersion: gateway.networking.k8s.io/v1
            kind: HTTPRoute
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: httproute
                {{- if hasKey $obs "httproute" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              parentRefs:
                - {name: inference, namespace: p11-15-gateway}
              rules:
                - matches:
                    - path: {type: PathPrefix, value: /{{ $ns }}/{{ $name }}}
                  backendRefs:
                    - {name: {{ $name }}, port: 8000}
            ---
            apiVersion: kueue.x-k8s.io/v1beta2
            kind: LocalQueue
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: localqueue
                {{- if hasKey $obs "localqueue" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              clusterQueue: p11-15-gpus
            ---
            apiVersion: {{ $xr.apiVersion }}
            kind: InferenceEndpoint
            status:
              url: http://{{ $name }}.{{ $ns }}.svc:8000
    - step: ready
      functionRef:
        name: function-auto-ready
YAML
mkcomp() { sed "s|@@NAME@@|$1|;s|@@TYPEVER@@|$2|;s|@@SEQS@@|$3|;s|@@SIM@@|$SIM|" composition.tpl; }
mkcomp inferenceendpoint-alpha v1alpha1 4 >comp-alpha.yaml
cat >chat-alpha.yaml <<'YAML'
apiVersion: platform.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-alpha
  namespace: p11-15-xp
spec:
  model: chat-sim
YAML
run <<'CMD'
kubectl apply -f xrd-alpha.yaml
kubectl wait --for=condition=Established xrd/inferenceendpoints.platform.bookstore.example.com --timeout=120s
kubectl apply -f comp-alpha.yaml -f chat-alpha.yaml
CMD
wait_until 400 eval "kubectl -n p11-15-xp wait --for=condition=Ready $XRA/chat-alpha --timeout=5s"
run <<'CMD'
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com
kubectl -n p11-15-xp get deployments,serviceaccounts,poddisruptionbudgets,servicemonitors,httproutes,localqueues -l crossplane.io/composite=chat-alpha
kubectl -n p11-15-xp get services -l crossplane.io/composite=chat-alpha -o custom-columns=NAME:.metadata.name,PORT:.spec.ports[0].port,TARGET:.spec.ports[0].targetPort
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com chat-alpha -o jsonpath='{.status.url}{"\n"}'
CMD
check "step 4: the request is Ready and has seven children" test "$(kubectl -n p11-15-xp get deploy,sa,svc,pdb,servicemonitor,httproute,localqueue -l crossplane.io/composite=chat-alpha -o name | wc -l | tr -d ' ')" = 7

echo '## step 5: a second API version, with the old request kept'
run <<'CMD'
kubectl apply -f xrd-beta.yaml
kubectl wait --for=condition=Established xrd/inferenceendpoints.platform.bookstore.example.com --timeout=120s
kubectl get crd inferenceendpoints.platform.bookstore.example.com -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
CMD
echo '# The XRD page says a schema change needs a restart of the Crossplane pod to take effect, so restart it.'
run <<'CMD'
kubectl -n p11-15-crossplane rollout restart deploy/crossplane
kubectl -n p11-15-crossplane rollout status deploy/crossplane --timeout=300s
CMD
echo '## step 5, deliberate: edit compositeTypeRef of the existing Composition to the new version'
mkcomp inferenceendpoint-alpha v1beta1 4 >comp-alpha-edited.yaml
run <<'CMD'
kubectl apply -f comp-alpha-edited.yaml
CMD
echo '## step 5: the request written before the change can no longer use that Composition'
wait_until 120 eval "kubectl -n p11-15-xp get $XRK chat-alpha -o jsonpath='{.status.conditions[?(@.type==\"Synced\")].status}' | grep -qx False"
run <<'CMD'
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com chat-alpha -o jsonpath='{range .status.conditions[?(@.type=="Synced")]}{.status} {.reason} {.message}{"\n"}{end}'
CMD
echo '## step 5: a Composition for the new version, and the request pointed at it'
mkcomp inferenceendpoint-beta v1beta1 4 >comp-beta.yaml
run <<'CMD'
kubectl apply -f comp-beta.yaml
kubectl -n p11-15-xp patch inferenceendpoint.v1beta1.platform.bookstore.example.com chat-alpha --type=merge -p '{"spec":{"crossplane":{"compositionRef":{"name":"inferenceendpoint-beta"}}}}'
CMD
wait_until 300 eval "kubectl -n p11-15-xp wait --for=condition=Ready $XRK/chat-alpha --timeout=5s"
run <<'CMD'
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com
kubectl delete composition inferenceendpoint-alpha
CMD
echo '## step 5: a new request at v1beta1, and the v1alpha1 manifest applied again with one change'
cat >chat-beta.yaml <<'YAML'
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-beta
  namespace: p11-15-xp
spec:
  model: chat-sim
  gpus: 1
  crossplane:
    compositionUpdatePolicy: Manual
YAML
sed -i.bak 's/^  model: chat-sim$/  model: chat-sim\n  replicas: 2/' chat-alpha.yaml
run <<'CMD'
kubectl apply -f chat-beta.yaml -f chat-alpha.yaml
CMD
wait_until 400 eval "kubectl -n p11-15-xp wait --for=condition=Ready $XRK/chat-beta $XRK/chat-alpha --timeout=5s"
run <<'CMD'
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas,GPU:.spec.template.spec.containers[0].resources.limits.nvidia\\.com/gpu
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,APIVERSION:.apiVersion,GPUS:.spec.gpus
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,APIVERSION:.apiVersion,GPUS:.spec.gpus
CMD
check "step 5: both versions are served and both requests are Ready" test "$(kubectl -n p11-15-xp get $XRK -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c True)" = 2

echo '## step 6: Composition revisions, one rollout, one request held back'
run <<'CMD'
kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,POLICY:.spec.crossplane.compositionUpdatePolicy,REVISION:.spec.crossplane.compositionRevisionRef.name
CMD
mkcomp inferenceendpoint-beta v1beta1 8 >comp-beta-seqs8.yaml
echo '# Revision 2 of the Composition raises --max-num-seqs from 4 to 8.'
run <<'CMD'
kubectl apply -f comp-beta-seqs8.yaml
CMD
wait_until 200 eval "kubectl -n p11-15-xp get deploy chat-alpha -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'max-num-seqs=8'"
run <<'CMD'
kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,POLICY:.spec.crossplane.compositionUpdatePolicy,REVISION:.spec.crossplane.compositionRevisionRef.name
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,ARGS:.spec.template.spec.containers[0].args[2]
CMD
REV2=$(kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta --sort-by=.spec.revision -o jsonpath='{.items[-1:].metadata.name}')
echo "# chat-beta follows the Manual policy, so it stays on revision 1. Pin it to revision 2, $REV2."
run <<CMD
kubectl -n p11-15-xp patch $XRK chat-beta --type=merge -p '{"spec":{"crossplane":{"compositionRevisionRef":{"name":"$REV2"}}}}'
CMD
wait_until 200 eval "kubectl -n p11-15-xp get deploy chat-beta -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'max-num-seqs=8'"
run <<'CMD'
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,ARGS:.spec.template.spec.containers[0].args[2]
CMD
check "step 6: the Manual request moved only after it was pinned" wait_until 5 eval "kubectl -n p11-15-xp get deploy chat-beta -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'max-num-seqs=8'"

echo '## step 7: crossplane composition render, offline, as a CI check'
cat >render-functions.yaml <<YAML
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-go-templating
spec:
  package: $GOTPL
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-auto-ready
spec:
  package: $AUTOREADY
YAML
cat >render-xr.yaml <<'YAML'
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-render
  namespace: p11-15-xp
spec:
  model: chat-sim
  replicas: 2
  gpus: 1
YAML
cp comp-beta-seqs8.yaml render-composition.yaml
run <<'CMD'
crossplane composition render render-xr.yaml render-composition.yaml render-functions.yaml --timeout=5m > golden.yaml; echo "exit=$?"
grep -E '^(kind|  name):' golden.yaml | paste -sd' ' | fold -w 150
grep -c . golden.yaml
CMD
echo '# The pull request changes the Composition: --max-num-seqs 8 becomes 16. CI renders again and diffs against the committed golden file.'
mkcomp inferenceendpoint-beta v1beta1 16 >render-composition.yaml
run <<'CMD'
crossplane composition render render-xr.yaml render-composition.yaml render-functions.yaml --timeout=5m > candidate.yaml; echo "render exit=$?"
diff golden.yaml candidate.yaml; echo "diff exit=$? (1 means the check fails the pull request)"
CMD
check "step 7: render is deterministic" bash -c "crossplane composition render render-xr.yaml comp-beta-seqs8.yaml render-functions.yaml --timeout=5m | diff -q golden.yaml - "

echo '## step 8: a Usage refuses a delete'
cat >usage.yaml <<'YAML'
apiVersion: protection.crossplane.io/v1beta1
kind: Usage
metadata:
  name: chat-beta-deployment
  namespace: p11-15-xp
spec:
  of:
    apiVersion: apps/v1
    kind: Deployment
    resourceRef:
      name: chat-beta
  reason: "the billing team's traffic is routed to this engine"
YAML
run <<'CMD'
kubectl apply -f usage.yaml
kubectl -n p11-15-xp get usages.protection.crossplane.io
CMD
echo '## step 8, deliberate: delete the protected Deployment'
run <<'CMD'
kubectl -n p11-15-xp delete deployment chat-beta
kubectl -n p11-15-xp get deployment chat-beta -o jsonpath='{.metadata.labels.crossplane\.io/in-use}{"\n"}'
kubectl -n p11-15-xp delete usages.protection.crossplane.io chat-beta-deployment
CMD
check "step 8: the Deployment survived the refused delete" kubectl -n p11-15-xp get deployment chat-beta

echo '## step 9: a request the quota refuses, found with crossplane resource trace'
cat >chat-big.yaml <<'YAML'
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-big
  namespace: p11-15-xp
spec:
  model: chat-sim
  gpus: 2
YAML
run <<'CMD'
kubectl apply -f chat-big.yaml
CMD
wait_until 120 eval "kubectl -n p11-15-xp get deploy chat-big -o jsonpath='{.status.conditions[?(@.type==\"ReplicaFailure\")].status}' | grep -qx True"
run <<'CMD'
crossplane resource trace inferenceendpoint.v1beta1.platform.bookstore.example.com/chat-big -n p11-15-xp
kubectl -n p11-15-xp get deploy chat-big -o jsonpath='{.status.conditions[?(@.type=="ReplicaFailure")].message}{"\n"}'
CMD
echo '# The fix is in the request: two GPUs become one, which the quota (2, with chat-beta holding 1) allows.'
run <<CMD
kubectl -n p11-15-xp patch $XRK chat-big --type=merge -p '{"spec":{"gpus":1}}'
CMD
wait_until 300 eval "kubectl -n p11-15-xp wait --for=condition=Ready $XRK/chat-big --timeout=5s"
run <<'CMD'
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com
kubectl -n p11-15-xp describe resourcequota gpus | grep -E 'requests.nvidia.com/gpu'
CMD
mem_now >mem-crossplane-loaded.txt; top_pods >top-crossplane.txt
echo '# What the Crossplane controller itself may do, asked of the API server (the chart gives it the Secrets verbs cluster-wide).'
run <<'CMD'
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-crossplane:crossplane
kubectl auth can-i create deployments -n p11-15-xp --as=system:serviceaccount:p11-15-crossplane:crossplane
kubectl auth can-i create nodes --as=system:serviceaccount:p11-15-crossplane:crossplane 2>/dev/null
CMD

echo '## step 10: Crossplane out, so that kro is measured alone'
run <<CMD
kubectl -n p11-15-xp delete $XRK --all --wait=true --timeout=300s
kubectl delete xrd inferenceendpoints.platform.bookstore.example.com --wait=false
CMD
wait_until 300 eval '! kubectl get crd inferenceendpoints.platform.bookstore.example.com'
run <<'CMD'
kubectl get xrd,crd inferenceendpoints.platform.bookstore.example.com 2>&1 | tail -2
kubectl delete composition inferenceendpoint-beta
kubectl delete -f functions.yaml -f xp-rbac.yaml
helm uninstall crossplane -n p11-15-crossplane
CMD
wait_until 120 eval "[ \$(kubectl -n p11-15-crossplane get pods --no-headers 2>/dev/null | wc -l) = 0 ]"
run <<'CMD'
kubectl -n p11-15-xp get deploy,svc,pdb,localqueue 2>&1 | head -3
CMD

echo '## step 11: kro v0.10.0 (alpha), the same API as a ResourceGraphDefinition'
run <<CMD
helm pull oci://registry.k8s.io/kro/charts/kro --version $KRO_V -d . 2>&1 | grep Digest
CMD
F0=$FAILS
check "step 11: the pulled chart is the pinned digest" bash -c "helm pull oci://registry.k8s.io/kro/charts/kro --version $KRO_V -d . 2>&1 | grep -q $KRO_CHART_DIGEST"
[ "$FAILS" = "$F0" ] || { echo "kro chart digest mismatch: nothing was installed" >&2; exit 2; }
cat >kro-values.yaml <<YAML
image:
  tag: $KRO_IMAGE_TAG
rbac:
  mode: aggregation
deployment:
  securityContext:
    runAsUser: 65532
    runAsGroup: 65532
    runAsNonRoot: true
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities: {drop: ["ALL"]}
  extraVolumes:
    - {name: tmp, emptyDir: {}}
  extraVolumeMounts:
    - {name: tmp, mountPath: /tmp}
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}
YAML
{ printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: p11-15-kro-composes\n  labels:\n    rbac.kro.run/aggregate-to-controller: "true"\n'; rules kro.bookstore.example.com; } >kro-rbac.yaml
run <<CMD
kubectl apply -f kro-rbac.yaml
helm install kro kro-$KRO_V.tgz -n p11-15-kro --wait --timeout 8m -f kro-values.yaml | grep -E '^(NAME|STATUS)'
kubectl -n p11-15-kro get pods
kubectl get crd resourcegraphdefinitions.kro.run -o jsonpath='{range .spec.versions[*]}{.name} served={.served}{"\n"}{end}'
CMD
echo '# What the kro controller may do in aggregation mode, the same three questions.'
run <<'CMD'
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-kro:kro
kubectl auth can-i create deployments -n p11-15-kro-demo --as=system:serviceaccount:p11-15-kro:kro
kubectl auth can-i create nodes --as=system:serviceaccount:p11-15-kro:kro 2>/dev/null
CMD
cat >rgd.yaml <<YAML
apiVersion: kro.run/v1alpha1
kind: ResourceGraphDefinition
metadata:
  name: inferenceendpoints.kro.bookstore.example.com
spec:
  schema:
    apiVersion: v1alpha1
    group: kro.bookstore.example.com
    kind: InferenceEndpoint
    spec:
      model: string | required=true
      replicas: integer | default=1 minimum=1 maximum=3
      gpus: integer | default=0 minimum=0 maximum=2
    status:
      url: http://\${service.metadata.name}.\${service.metadata.namespace}.svc:8000
      availableReplicas: \${deployment.status.availableReplicas}
  resources:
    - id: serviceaccount
      template:
        apiVersion: v1
        kind: ServiceAccount
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
        automountServiceAccountToken: false
    - id: deployment
      readyWhen:
        - \${deployment.status.availableReplicas == deployment.spec.replicas}
      template:
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
          labels:
            app.kubernetes.io/name: \${schema.metadata.name}
        spec:
          replicas: \${schema.spec.replicas}
          selector:
            matchLabels:
              app.kubernetes.io/name: \${schema.metadata.name}
          template:
            metadata:
              labels:
                app.kubernetes.io/name: \${schema.metadata.name}
            spec:
              serviceAccountName: \${serviceaccount.metadata.name}
              automountServiceAccountToken: false
              securityContext:
                runAsNonRoot: true
                runAsUser: 65532
                runAsGroup: 65532
                seccompProfile:
                  type: RuntimeDefault
              containers:
                - name: engine
                  image: $SIM
                  args:
                    - --model=\${schema.spec.model}
                    - --port=8000
                    - --max-num-seqs=4
                  ports:
                    - {name: http, containerPort: 8000}
                  readinessProbe:
                    httpGet: {path: /health/ready, port: 8000}
                    periodSeconds: 2
                  resources:
                    requests: {cpu: 50m, memory: 64Mi}
                    limits: '\${schema.spec.gpus > 0 ? {"memory": "128Mi", "nvidia.com/gpu": string(schema.spec.gpus)} : {"memory": "128Mi"}}'
                  securityContext:
                    allowPrivilegeEscalation: false
                    readOnlyRootFilesystem: true
                    capabilities: {drop: ["ALL"]}
                  volumeMounts:
                    - {name: tmp, mountPath: /tmp}
              volumes:
                - {name: tmp, emptyDir: {}}
    - id: service
      template:
        apiVersion: v1
        kind: Service
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
          labels:
            app.kubernetes.io/name: \${schema.metadata.name}
        spec:
          selector:
            app.kubernetes.io/name: \${schema.metadata.name}
          ports:
            - {name: http, port: 8000, targetPort: http}
    - id: pdb
      template:
        apiVersion: policy/v1
        kind: PodDisruptionBudget
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
        spec:
          maxUnavailable: 1
          selector:
            matchLabels:
              app.kubernetes.io/name: \${schema.metadata.name}
    - id: servicemonitor
      template:
        apiVersion: monitoring.coreos.com/v1
        kind: ServiceMonitor
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
        spec:
          selector:
            matchLabels:
              app.kubernetes.io/name: \${schema.metadata.name}
          endpoints:
            - {port: http, path: /metrics, interval: 15s}
    - id: httproute
      template:
        apiVersion: gateway.networking.k8s.io/v1
        kind: HTTPRoute
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
        spec:
          parentRefs:
            - {name: inference, namespace: p11-15-gateway}
          rules:
            - matches:
                - path: {type: PathPrefix, value: "/\${schema.metadata.namespace}/\${schema.metadata.name}"}
              backendRefs:
                - {name: "\${service.metadata.name}", port: 8000}
    - id: localqueue
      includeWhen:
        - \${schema.spec.gpus > 0}
      template:
        apiVersion: kueue.x-k8s.io/v1beta2
        kind: LocalQueue
        metadata:
          name: \${schema.metadata.name}
          namespace: \${schema.metadata.namespace}
        spec:
          clusterQueue: p11-15-gpus
YAML
run <<'CMD'
kubectl apply -f rgd.yaml
CMD
wait_until 120 eval "kubectl get resourcegraphdefinition inferenceendpoints.kro.bookstore.example.com -o jsonpath='{.status.state}' | grep -qx Active"
run <<'CMD'
kubectl get resourcegraphdefinitions
kubectl get crd inferenceendpoints.kro.bookstore.example.com -o jsonpath='{range .spec.versions[*]}{.name} served={.served}{"\n"}{end}'
CMD
echo '## step 11, deliberate: an RGD that reads a status field Deployment does not have'
sed 's/inferenceendpoints.kro.bookstore.example.com/typo.kro.bookstore.example.com/;s/kind: InferenceEndpoint/kind: TypoEndpoint/;s/availableReplicas: ${deployment.status.availableReplicas}/availableReplicas: ${deployment.status.avilableReplicas}/' rgd.yaml >rgd-typo.yaml
run <<'CMD'
kubectl apply -f rgd-typo.yaml
kubectl get resourcegraphdefinition typo.kro.bookstore.example.com -o jsonpath='{.status.state}{"\n"}{.status.conditions[?(@.type=="Ready")].message}{"\n"}'
kubectl delete resourcegraphdefinition typo.kro.bookstore.example.com --ignore-not-found
CMD
cat >kro-instances.yaml <<'YAML'
apiVersion: kro.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-kro
  namespace: p11-15-kro-demo
spec:
  model: chat-sim
  gpus: 1
---
apiVersion: kro.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-kro-cpu
  namespace: p11-15-kro-demo
spec:
  model: chat-sim
YAML
run <<'CMD'
kubectl apply -f kro-instances.yaml
CMD
wait_until 400 eval "kubectl -n p11-15-kro-demo wait --for=condition=Ready inferenceendpoints.kro.bookstore.example.com --all --timeout=5s"
run <<'CMD'
kubectl -n p11-15-kro-demo get inferenceendpoints.kro.bookstore.example.com
kubectl -n p11-15-kro-demo get deployments,serviceaccounts,poddisruptionbudgets,servicemonitors,httproutes,localqueues
kubectl -n p11-15-kro-demo get services -o custom-columns=NAME:.metadata.name,PORT:.spec.ports[0].port,TARGET:.spec.ports[0].targetPort
kubectl -n p11-15-kro-demo get inferenceendpoints.kro.bookstore.example.com chat-kro -o jsonpath='{.status.url} {.status.availableReplicas}{"\n"}'
CMD
check "step 11: includeWhen left the CPU endpoint without a LocalQueue" test "$(kubectl -n p11-15-kro-demo get localqueue -o name | wc -l | tr -d ' ')" = 1
mem_now >mem-kro-loaded.txt; top_pods >top-kro.txt

echo '## step 12: Score, a workload spec, and what it leaves out'
mkdir score && cd score || exit 1
cat >score.yaml <<YAML
apiVersion: score.dev/v1b1
metadata:
  name: chat-score
containers:
  engine:
    image: $SIM
    args: ["--model=chat-sim", "--port=8000"]
    resources:
      requests: {cpu: 50m, memory: 64Mi}
      limits: {memory: 128Mi}
service:
  ports:
    http: {port: 8000, targetPort: 8000}
YAML
run <<'CMD'
score-k8s init --no-sample 2>&1 | tail -1
score-k8s generate score.yaml --namespace p11-15-score 2>&1 | tail -1
grep -E '^kind:' manifests.yaml
echo "securityContext lines: $(grep -c securityContext manifests.yaml)"
CMD
echo '## step 12, deliberate: send the Score output to the restricted namespace as it is'
run <<'CMD'
kubectl apply --dry-run=server -f manifests.yaml 2>&1 | cut -c1-230
CMD
cat >baseline.tpl <<'YAML'
{{ range $i, $m := .Manifests }}
{{ if eq $m.kind "Deployment" }}
- op: set
  path: {{ $i }}.spec.template.spec.serviceAccountName
  value: {{ $m.metadata.name }}
- op: set
  path: -1
  value:
    apiVersion: v1
    kind: ServiceAccount
    metadata: {name: {{ $m.metadata.name }}, namespace: {{ $m.metadata.namespace }}}
    automountServiceAccountToken: false
- op: set
  path: {{ $i }}.spec.template.spec.automountServiceAccountToken
  value: false
- op: set
  path: {{ $i }}.spec.template.spec.securityContext
  value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
- op: set
  path: {{ $i }}.spec.template.spec.containers.0.securityContext
  value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
- op: set
  path: {{ $i }}.spec.template.spec.containers.0.volumeMounts
  value: [{name: tmp, mountPath: /tmp}]
- op: set
  path: {{ $i }}.spec.template.spec.volumes
  value: [{name: tmp, emptyDir: {}}]
{{ end }}
{{ end }}
YAML
rm -rf .score-k8s manifests.yaml
echo '# The platform team puts the baseline in a patch template, once, for every Score workload.'
run <<'CMD'
score-k8s init --no-sample --patch-templates baseline.tpl 2>&1 | tail -1
score-k8s generate score.yaml --namespace p11-15-score 2>&1 | tail -1
echo "securityContext lines: $(grep -c securityContext manifests.yaml)"
kubectl apply --dry-run=server -f manifests.yaml 2>&1 | cut -c1-230
CMD
cd "$work" || exit 1

echo '## step 13: the footprint'
sleep 12
run <<'CMD'
for f in mem-crossplane-installed mem-crossplane-loaded top-crossplane mem-kro-loaded top-kro; do printf '%s: ' "$f"; echo; cat $f.txt; done
CMD
PEAK=$(sed 's/ //g' mem.txt | awk '/GiB/{v=$0; sub(/GiB.*/,"",v); v=v*1024} /MiB/{v=$0; sub(/MiB.*/,"",v); v=v+0} /[GM]iB/{if (v>m) m=v} END{printf "%d", m}')
echo "peak memory of the node container over the whole run: $PEAK MiB"
run <<'CMD'
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
CMD
echo '## step 14: clean up'
run <<'CMD'
kubectl -n p11-15-kro-demo delete inferenceendpoints.kro.bookstore.example.com --all --timeout=180s
kubectl delete resourcegraphdefinition inferenceendpoints.kro.bookstore.example.com --timeout=120s
kubectl delete ns p11-15-xp p11-15-kro-demo p11-15-score --wait=false
CMD
echo "failed checks: $FAILS"
