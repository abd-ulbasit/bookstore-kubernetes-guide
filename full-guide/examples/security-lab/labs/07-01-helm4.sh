#!/usr/bin/env bash
# Lab 07.01, Helm 4 steps: chart tests, helm-unittest, chart-testing (ct), a
# library chart, a post-renderer that works on Helm 3 and fails on Helm 4, and
# what server-side apply changes. One kind node is enough.
#
# Run this from any directory with a kind cluster you own (or were given) as
# the current kubectl context; the script refuses any other context. Its
# output is appended to the chapter's transcript as steps 13a to 13i. It
# creates a scratch directory with two small charts, two namespaces named
# p07-01-hello and p07-01-ct (both labelled Pod Security restricted, with a
# default-deny ingress policy), and removes all of it at the end. Nothing
# reaches a cloud. The only image is agnhost, pinned by digest, which the
# kind node pulls from registry.k8s.io.
#
# The flow:
#   13a the tools, by pinned release and published SHA-256: Helm 3 and Helm 4
#       side by side, each called by its own path; the two namespaces
#   13b a library chart consumed by an application chart, and the same render
#       under both Helm versions
#   13c a chart test that passes, then one that fails on a Service mistake
#       that the Pods hide
#   13d server-side apply by default, the renamed flags, and Helm 3 upgrading
#       and rolling back a release that Helm 4 wrote
#   13e a shell-script post-renderer on Helm 3, and on Helm 4
#   13f helm-unittest, with negative cases and a deliberate failing suite
#   13g ct: the version-increment check, then lint and install on kind
#   13h the footprint
#   13i clean up
#
# Needs: Linux x86_64 (or macOS arm64 for a dry run), kubectl, curl, jq, git,
# tar and Docker (only to read the node's memory at the end). Helm, helm-unittest
# and ct are downloaded here, so no Helm needs to be installed first.
set +e

# ---------------------------------------------------------------------------
# Pins. Each SHA-256 was read from the release's own published checksum file
# and is compared with that file again at run time.
HELM3_V=v3.22.2
HELM4_V=v4.3.3
UNITTEST_V=1.3.0
CT_V=3.15.0
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    HELM3_SHA=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
    HELM4_SHA=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656
    HPLAT=linux-amd64
    UNITTEST_FILE=helm-unittest-linux-amd64-${UNITTEST_V}.tgz
    UNITTEST_BIN=untt-linux-amd64
    UNITTEST_SHA=086174ce86e866266a70d1144764a8eac7dc04b9825141df09df0900773b040a
    CT_FILE=chart-testing_${CT_V}_linux_amd64.tar.gz
    CT_SHA=467561730f25fe09d5e6cd09a3e1f6aa759871c657a57602947c716d9be2c583 ;;
  Darwin-arm64)
    HELM3_SHA=b27f240a5dd58a5a13173b90427fcd6a231f99dc8f3a5ae0246bac3766d0f189
    HELM4_SHA=f9159afca8952e25e7fd4f9b74b07cb402b11a6c38c5366f930cfd2ef27f5462
    HPLAT=darwin-arm64
    UNITTEST_FILE=helm-unittest-macos-arm64-${UNITTEST_V}.tgz
    UNITTEST_BIN=untt-macos-arm64
    UNITTEST_SHA=8935d30523bcfe29775ea0a42aa2a3947cc409a5a9037a92b2aaaa2430bfd5c4
    CT_FILE=chart-testing_${CT_V}_darwin_arm64.tar.gz
    CT_SHA=cbf7eb16c9d460b12cd330d6366ce998c8f00267904632f272b632bf1c8606fb ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m): the pins cover linux-x86_64 and darwin-arm64" >&2; exit 2 ;;
esac
# agnhost 2.68.0, the multi-architecture index digest the registry reports.
IMAGE=registry.k8s.io/e2e-test-images/agnhost
DIGEST=sha256:bca0907778bb7505ffc553c3cc7ff58d0d532ba5529797546e080e931b25d062
NS=p07-01-hello
CTNS=p07-01-ct

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
command -v sha256sum >/dev/null 2>&1 || sha256sum() { shasum -a 256 "$@"; }

for t in curl jq git tar kubectl docker; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on the PATH" >&2; exit 2; }
done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
CTX=$(kubectl config current-context 2>/dev/null)
case "$CTX" in
  kind-*) ;;
  *) echo "refusing to run: the current context is '$CTX', not a kind cluster" >&2; exit 2 ;;
esac
export CTX
# Every kubectl call, and the clean-up trap, stays on the context checked above, even if
# something else switches the current context while the lab runs.
kubectl() { command kubectl --context "$CTX" "$@"; }
# Both namespaces are removed at the end, so refuse to run if either one exists.
for n in p07-01-hello p07-01-ct; do
  if kubectl get namespace "$n" >/dev/null 2>&1; then
    echo "refusing to run: namespace $n already exists, and this lab deletes it at the end" >&2
    exit 2
  fi
done

work=$(mktemp -d) && cd "$work" || exit 2
mkdir bin charts ctbin
export PATH="$work/ctbin:$PATH"
# Keep Helm's cache, config and data (which holds the plugins) out of the host's own.
export HELM_CACHE_HOME="$work/h-cache" HELM_CONFIG_HOME="$work/h-config" HELM_DATA_HOME="$work/h-data"
# ct and git need an identity to commit in the scratch repository; it is never printed.
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
export NS CTNS IMAGE DIGEST UNITTEST_V UNITTEST_BIN
cleanup() {
  kubectl delete namespace "$NS" "$CTNS" --ignore-not-found --wait=false >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# fetch FILE URL PINNED PUBLISHED: download, then accept only a file whose
# SHA-256 equals both the pin and the value the release publishes.
fetch() {
  local got
  curl -fsSL --retry 3 -o "$1" "$2" || { echo "download failed: $2"; return 1; }
  got=$(sha256sum "$1" | cut -d' ' -f1)
  if [ "$got" = "$3" ] && [ "$got" = "$4" ]; then echo "sha256 ok: $1  $got"; return 0; fi
  echo "sha256 MISMATCH: $1  pinned $3  published $4  got $got  (refusing to use it)"; return 1
}

echo '## step 13a: the tools, by pinned release and published SHA-256'
{
  for pair in "3 $HELM3_V $HELM3_SHA" "4 $HELM4_V $HELM4_SHA"; do
    set -- $pair
    f=helm-$2-$HPLAT.tar.gz
    pub=$(curl -fsSL "https://get.helm.sh/$f.sha256sum" | cut -d' ' -f1)
    fetch "$f" "https://get.helm.sh/$f" "$3" "$pub" && mkdir "h$1" && tar -xzf "$f" -C "h$1" --strip-components=1 && cp "h$1/helm" "bin/helm$1"
  done
  base=https://github.com/helm-unittest/helm-unittest/releases/download/v$UNITTEST_V
  pub=$(curl -fsSL "$base/helm-unittest-checksum.sha" | awk -v n="$UNITTEST_FILE" '$2 ~ n"$" {print $1}')
  fetch unittest.tgz "$base/$UNITTEST_FILE" "$UNITTEST_SHA" "$pub" && mkdir unittest && tar -xzf unittest.tgz -C unittest
  base=https://github.com/helm/chart-testing/releases/download/v$CT_V
  pub=$(curl -fsSL "$base/checksums.txt" | awk -v n="$CT_FILE" '$2==n {print $1}')
  fetch ct.tgz "$base/$CT_FILE" "$CT_SHA" "$pub" && mkdir ctx && tar -xzf ct.tgz -C ctx && cp ctx/ct bin/ct
  echo
} 2>&1
for t in helm3 helm4 ct; do
  [ -x "bin/$t" ] || { echo "tool $t is missing, so the lab cannot continue"; exit 2; }
done
[ -f "unittest/$UNITTEST_BIN" ] || { echo "helm-unittest binary is missing"; exit 2; }
# ct runs "helm" from the PATH. Give it Helm 4 by name here, so it is clear which Helm ct drives.
ln -s "$work/bin/helm4" ctbin/helm
run <<'CMD'
./bin/helm3 version --short
./bin/helm4 version --short
./bin/ct version 2>&1 | head -n 1
helm version --short   # the helm that ct finds on its PATH
kubectl version -o json | jq -r '"kubectl " + .clientVersion.gitVersion + ", Kubernetes " + .serverVersion.gitVersion'
kubectl config current-context | sed 's/^kind-.*/a kind- context/'
CMD

# ---------------------------------------------------------------------------
# The charts. A library chart of three shared templates (labels, the restricted
# securityContext, a probe), and one application chart that consumes it.
mkdir -p charts/baseline/templates charts/hello/templates/tests charts/hello/tests
cat > charts/baseline/Chart.yaml <<'YAML'
apiVersion: v2
name: baseline
description: Shared labels, restricted securityContext and probe for the lab's charts
type: library
version: 0.1.0
YAML
cat > charts/baseline/templates/_baseline.tpl <<'TPL'
{{- define "baseline.selector" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
{{- define "baseline.labels" -}}
{{ include "baseline.selector" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
{{- define "baseline.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
seccompProfile:
  type: RuntimeDefault
{{- end }}
{{- define "baseline.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}
{{- define "baseline.readiness" -}}
readinessProbe:
  httpGet: {path: {{ .path }}, port: {{ .port }}}
  periodSeconds: 2
{{- end }}
TPL
cat > charts/hello/Chart.yaml <<'YAML'
apiVersion: v2
name: hello
description: One agnhost web server, a Service and a connection test
type: application
version: 0.1.0
appVersion: "2.68.0"
dependencies:
  - name: baseline
    version: 0.1.0
    repository: file://../baseline
YAML
cat > charts/hello/values.yaml <<YAML
replicaCount: 1
image:
  repository: $IMAGE
  digest: $DIGEST # 2.68.0
port: 8080
service:
  port: 8080
  targetPort: http
resources:
  requests: {cpu: 10m, memory: 32Mi}
  limits: {memory: 64Mi}
YAML
cat > charts/hello/values.schema.json <<'JSON'
{
  "$schema": "https://json-schema.org/draft-07/schema#",
  "type": "object",
  "required": ["replicaCount", "image"],
  "properties": {
    "replicaCount": {"type": "integer", "minimum": 1, "maximum": 3},
    "image": {
      "type": "object",
      "required": ["repository", "digest"],
      "properties": {
        "repository": {"type": "string"},
        "digest": {"type": "string", "pattern": "^sha256:[a-f0-9]{64}$"}
      }
    },
    "service": {
      "type": "object",
      "properties": {
        "port": {"type": "integer"},
        "targetPort": {"type": ["string", "integer"]}
      }
    }
  }
}
JSON
printf '/tests/\n' > charts/hello/.helmignore  # the unit tests at the chart root, not templates/tests/
cat > charts/hello/templates/serviceaccount.yaml <<'TPL'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "baseline.labels" . | nindent 4 }}
automountServiceAccountToken: false
TPL
cat > charts/hello/templates/deployment.yaml <<'TPL'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "baseline.labels" . | nindent 4 }}
spec:
  replicas: {{ .Values.replicaCount }}
  selector:
    matchLabels:
      {{- include "baseline.selector" . | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "baseline.selector" . | nindent 8 }}
    spec:
      serviceAccountName: {{ .Release.Name }}
      automountServiceAccountToken: false
      securityContext:
        {{- include "baseline.podSecurityContext" . | nindent 8 }}
      containers:
        - name: app
          image: {{ .Values.image.repository }}@{{ .Values.image.digest }}
          args: [netexec, --http-port={{ .Values.port }}, --udp-port=-1]
          ports: [{name: http, containerPort: {{ .Values.port }}}]
          {{- include "baseline.readiness" (dict "path" "/hostname" "port" "http") | nindent 10 }}
          securityContext:
            {{- include "baseline.containerSecurityContext" . | nindent 12 }}
          resources:
            {{- toYaml .Values.resources | nindent 12 }}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
TPL
cat > charts/hello/templates/service.yaml <<'TPL'
apiVersion: v1
kind: Service
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "baseline.labels" . | nindent 4 }}
spec:
  selector:
    {{- include "baseline.selector" . | nindent 4 }}
  ports:
    - {name: http, port: {{ .Values.service.port }}, targetPort: {{ .Values.service.targetPort }}}
TPL
cat > charts/hello/templates/networkpolicy.yaml <<'TPL'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ .Release.Name }}-allow-namespace
  labels:
    {{- include "baseline.labels" . | nindent 4 }}
spec:
  podSelector:
    matchLabels:
      {{- include "baseline.selector" . | nindent 6 }}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {}}]
      ports: [{port: {{ .Values.port }}, protocol: TCP}]
TPL
# The chart test: a Pod that must exit 0. It carries its own labels, so the
# Service never selects it. It tries six times: the cluster's network-policy
# agent takes a while to program the allow for a new Pod (02.06 waits for it
# too), and the chart-tests page says a test run straight after an install
# may need another go.
cat > charts/hello/templates/tests/test-connection.yaml <<'TPL'
apiVersion: v1
kind: Pod
metadata:
  name: {{ .Release.Name }}-test-connection
  labels:
    app.kubernetes.io/name: {{ .Chart.Name }}-test
    app.kubernetes.io/instance: {{ .Release.Name }}
  annotations:
    "helm.sh/hook": test
    "helm.sh/hook-delete-policy": before-hook-creation
spec:
  serviceAccountName: {{ .Release.Name }}
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    {{- include "baseline.podSecurityContext" . | nindent 4 }}
  containers:
    - name: connect
      image: {{ .Values.image.repository }}@{{ .Values.image.digest }}
      command: [/bin/sh, -c]
      args:
        - |
          for i in 1 2 3 4 5 6; do
            /agnhost connect {{ .Release.Name }}:{{ .Values.service.port }} --timeout=3s && exit 0
            sleep 2
          done
          exit 1
      securityContext:
        {{- include "baseline.containerSecurityContext" . | nindent 8 }}
      resources:
        {{- toYaml .Values.resources | nindent 8 }}
TPL
cat > charts/hello/tests/deployment_test.yaml <<'YAML'
suite: the Deployment keeps the baseline
templates:
  - deployment.yaml
tests:
  - it: runs non-root, seccomp on, no token, read-only root, no capabilities
    asserts:
      - isKind: {of: Deployment}
      - equal: {path: spec.template.spec.securityContext.runAsNonRoot, value: true}
      - equal: {path: spec.template.spec.securityContext.seccompProfile.type, value: RuntimeDefault}
      - equal: {path: spec.template.spec.automountServiceAccountToken, value: false}
      - equal: {path: "spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem", value: true}
      - equal: {path: "spec.template.spec.containers[0].securityContext.capabilities.drop", value: ["ALL"]}
  - it: pins the image by digest
    asserts:
      - matchRegex: {path: "spec.template.spec.containers[0].image", pattern: '@sha256:[a-f0-9]{64}$'}
  - it: takes its labels from the library chart
    asserts:
      - equal: {path: 'metadata.labels["app.kubernetes.io/name"]', value: hello}
  - it: refuses a tag where a digest belongs
    set: {image.digest: latest}
    asserts:
      - failedTemplate: {errorPattern: digest}
  - it: refuses zero replicas
    set: {replicaCount: 0}
    asserts:
      - failedTemplate: {errorPattern: replicaCount}
YAML

# Both namespaces enforce restricted, audit and warn at restricted, and deny
# ingress by default; the chart adds one allow for its own namespace.
for n in "$NS" "$CTNS"; do
  kubectl apply -f - >/dev/null 2>&1 <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $n
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $n}
spec: {podSelector: {}, policyTypes: [Ingress]}
YAML
done
run <<'CMD'
kubectl get namespace $NS $CTNS -L pod-security.kubernetes.io/enforce
kubectl get networkpolicy -n $NS
CMD

# ---------------------------------------------------------------------------
echo '## step 13b: a library chart, consumed by an application chart, under both Helm versions'
run <<'CMD'
grep -E '^(name|type):' charts/baseline/Chart.yaml
./bin/helm4 install nope charts/baseline -n $NS
CMD
run <<'CMD'
./bin/helm4 dependency update charts/hello
grep -v '^generated:' charts/hello/Chart.lock
CMD
run <<'CMD'
./bin/helm4 lint charts/hello
./bin/helm3 template hello charts/hello -n $NS > render3.yaml
./bin/helm4 template hello charts/hello -n $NS > render4.yaml
cmp render3.yaml render4.yaml
diff render3.yaml render4.yaml | grep -c '^>'
diff -B render3.yaml render4.yaml && echo "the same $(grep -c '^kind:' render4.yaml) objects, apart from empty lines"
CMD

# ---------------------------------------------------------------------------
echo '## step 13c: a chart test that passes, and one that fails where the Pods look healthy'
run <<'CMD'
./bin/helm4 install hello charts/hello -n $NS --wait --timeout 3m | grep -E '^(STATUS|TEST SUITE)'
./bin/helm4 test hello -n $NS | grep -E '^(STATUS|TEST SUITE|Phase)'
CMD
echo '# deliberate: the Service sends traffic to a port nothing listens on'
run <<'CMD'
./bin/helm4 upgrade hello charts/hello -n $NS --wait --timeout 3m --set service.targetPort=9090 | grep -E '^(STATUS|REVISION)'
kubectl get pods -n $NS -l app.kubernetes.io/name=hello
kubectl get endpointslices -n $NS -l kubernetes.io/service-name=hello -o jsonpath='the Service now sends to port {.items[0].ports[0].port}{"\n"}'
./bin/helm4 test hello -n $NS --logs 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|REVISION|DESCRIPTION|Last Started|Last Completed)'
echo "helm test exit status: ${PIPESTATUS[0]}"
CMD
# An upgrade with no values on the command line reuses the last release's values, so the
# repair says so: --reset-values goes back to the chart's own.
run <<'CMD'
./bin/helm4 upgrade hello charts/hello -n $NS --wait --timeout 3m --reset-values | grep -E '^(STATUS|REVISION)'
./bin/helm4 test hello -n $NS | grep -E '^(STATUS|TEST SUITE|Phase)'
CMD

# ---------------------------------------------------------------------------
echo '## step 13d: server-side apply by default, and the renamed flags'
run <<'CMD'
./bin/helm3 install legacy charts/hello -n $NS --wait --timeout 3m | grep -E '^(STATUS|REVISION)'
./bin/helm4 upgrade legacy charts/hello -n $NS --wait --timeout 3m --set replicaCount=2 | grep -E '^(STATUS|REVISION)'
CMD
run <<'CMD'
for r in hello legacy; do
  kubectl get deployment $r -n $NS --show-managed-fields -o json | jq -r --arg r "$r" '.metadata.managedFields[] | select(.manager | test("helm|kubectl")) | $r + ": manager=" + .manager + " operation=" + .operation'
done
CMD
run <<'CMD'
./bin/helm4 upgrade legacy charts/hello -n $NS --wait --timeout 3m --server-side=true 2>&1 | grep -E '^(STATUS|REVISION|Error)'
kubectl get deployment legacy -n $NS --show-managed-fields -o json | jq -r '.metadata.managedFields[] | select(.manager | test("helm|kubectl")) | "legacy: manager=" + .manager + " operation=" + .operation'
CMD
run <<'CMD'
./bin/helm3 list -n $NS
./bin/helm4 upgrade hello charts/hello -n $NS --atomic --timeout 3m 2>&1 | grep -E '^(Flag|STATUS)'
./bin/helm4 upgrade hello charts/hello -n $NS --rollback-on-failure --timeout 3m 2>&1 | grep -E '^(Flag|STATUS)'
CMD
echo '# Helm 3 upgrades, then rolls back, the hello release that Helm 4 wrote (the Service port is the visible change)'
run <<'CMD'
./bin/helm3 upgrade hello charts/hello -n $NS --wait --timeout 3m --set service.port=8081 | grep -E '^(STATUS|REVISION)'
kubectl get service hello -n $NS -o jsonpath='Service port after the Helm 3 upgrade: {.spec.ports[0].port}{"\n"}'
./bin/helm3 rollback hello -n $NS --wait --timeout 3m
kubectl get service hello -n $NS -o jsonpath='Service port after the Helm 3 rollback: {.spec.ports[0].port}{"\n"}'
./bin/helm3 history hello -n $NS -o json | jq -r '.[-3:][] | "revision \(.revision): \(.status), \(.description)"'
CMD

# ---------------------------------------------------------------------------
echo '## step 13e: a shell-script post-renderer, on Helm 3 and on Helm 4'
cat > postrender.sh <<'SH'
#!/bin/sh
# Reads the rendered manifests on stdin, adds one annotation to the Deployment, writes them to stdout.
awk '/^kind: Deployment$/ {d=1} d && /^metadata:$/ {print; print "  annotations:"; print "    p07-01/post-rendered: \"shell script\""; d=0; next} {print}'
SH
chmod +x postrender.sh
run <<'CMD'
./bin/helm3 template hello charts/hello -n $NS --post-renderer ./postrender.sh | grep -B1 'post-rendered'
CMD
echo '# deliberate: the same flag and the same script on Helm 4'
run <<'CMD'
./bin/helm4 template hello charts/hello -n $NS --post-renderer ./postrender.sh
echo "exit status: $?"
CMD
mkdir -p plugin-src/annotate
cat > plugin-src/annotate/plugin.yaml <<'YAML'
apiVersion: v1
type: postrenderer/v1
name: annotate
version: 0.1.0
runtime: subprocess
runtimeConfig:
  platformCommand:
    - command: ${HELM_PLUGIN_DIR}/annotate.sh
YAML
sed 's/shell script/plugin/' postrender.sh > plugin-src/annotate/annotate.sh && chmod +x plugin-src/annotate/annotate.sh
run <<'CMD'
cat plugin-src/annotate/plugin.yaml
./bin/helm4 plugin install plugin-src/annotate
./bin/helm4 plugin list
./bin/helm4 template hello charts/hello -n $NS --post-renderer annotate | grep -B1 'post-rendered'
CMD
echo '# a plugin written for Helm 4 sits in the plugin directory Helm 3 reads'
run <<'CMD'
./bin/helm3 version --short 2>&1 | sed "s|$work|WORK|g"
CMD

# ---------------------------------------------------------------------------
echo '## step 13f: helm-unittest, with negative cases'
# The platform archive's plugin.yaml names an install hook the archive does not
# contain, so the lab writes the six-line Helm 4 manifest for the binary it holds.
cat > unittest/plugin.yaml <<YAML
apiVersion: v1
type: cli/v1
name: unittest
version: $UNITTEST_V
runtime: subprocess
runtimeConfig:
  platformCommand:
    - command: \${HELM_PLUGIN_DIR}/$UNITTEST_BIN
YAML
run <<'CMD'
cat unittest/plugin.yaml
./bin/helm4 plugin install unittest
./bin/helm4 plugin list
CMD
run <<'CMD'
./bin/helm4 unittest charts/hello
CMD
echo '# deliberate: a suite that expects two replicas of a chart that renders one'
cat > charts/hello/tests/zz_deliberate_test.yaml <<'YAML'
suite: deliberate failure
templates:
  - deployment.yaml
tests:
  - it: expects two replicas
    asserts:
      - equal: {path: spec.replicas, value: 2}
YAML
run <<'CMD'
./bin/helm4 unittest -f 'tests/zz_deliberate_test.yaml' charts/hello
echo "exit status: $?"
CMD
rm -f charts/hello/tests/zz_deliberate_test.yaml

# ---------------------------------------------------------------------------
echo '## step 13g: ct, the version-increment check and lint, then install on kind'
mkdir ctrepo
cp -R charts ctrepo/charts
cat > ctrepo/ct.yaml <<'YAML'
chart-dirs: [charts]
target-branch: main
# Chart.yaml schema and YAML checks need yamale and yamllint, which the lab does not install.
validate-chart-schema: false
validate-yaml: false
validate-maintainers: false
check-version-increment: true
YAML
(cd ctrepo && git init -q -b main && git add -A && git commit -q -m "hello 0.1.0" &&
  git remote add origin "$PWD" && git fetch -q origin && git checkout -q -b change)
# A template change without a version bump.
sed -i.bak 's/^  name: {{ .Release.Name }}$/&\n  annotations: {owner: platform}/;' ctrepo/charts/hello/templates/service.yaml && rm ctrepo/charts/hello/templates/service.yaml.bak
(cd ctrepo && git commit -q -a -m "service: owner annotation")
echo '# deliberate: the chart changed and its version did not'
run <<'CMD'
(cd ctrepo && ../bin/ct lint --config ct.yaml 2>&1 | grep -v '^$' | tail -n 8)
CMD
sed -i.bak 's/^version: 0.1.0$/version: 0.1.1/' ctrepo/charts/hello/Chart.yaml && rm ctrepo/charts/hello/Chart.yaml.bak
(cd ctrepo && git commit -q -a -m "hello 0.1.1")
run <<'CMD'
(cd ctrepo && ../bin/ct lint --config ct.yaml 2>&1 | grep -v '^$' | tail -n 8)
CMD
run <<'CMD'
(cd ctrepo && ../bin/ct install --config ct.yaml --charts charts/hello --namespace $CTNS --helm-extra-args '--timeout 3m' 2>&1 | grep -E '^(Installing|TEST SUITE|Phase|release |All charts)| ✔')
CMD

# ---------------------------------------------------------------------------
echo '## step 13h: the footprint'
run <<'CMD'
kubectl get pods -n $NS -o json | jq -r '.items | length | "pods in the lab namespace: \(.)"'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' $(docker ps --filter label=io.x-k8s.kind.role --format '{{.Names}}')
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
CMD

# ---------------------------------------------------------------------------
echo '## step 13i: clean up'
run <<'CMD'
./bin/helm4 uninstall hello legacy -n $NS --wait
kubectl delete namespace $NS $CTNS --wait=true
kubectl get namespaces | grep -c p07-01
CMD
echo 'scratch directory removed on exit'
echo '## done'
