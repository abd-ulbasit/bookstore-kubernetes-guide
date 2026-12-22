#!/usr/bin/env bash
# Lab 07.01, a release stuck in pending-upgrade: kill a helm upgrade in the
# middle, read what is left, and clear it, on Helm 3 and on Helm 4.
#
# Run this from any directory with a kind cluster you own (or were given) as
# the current kubectl context; the script refuses any other context. Its
# output is appended to the chapter's transcript as steps 14a to 14j. It
# creates a scratch directory with one small chart, two namespaces named
# p07-01-stuck3 (Helm 3) and p07-01-stuck4 (Helm 4), both labelled Pod
# Security restricted, with a default-deny ingress policy, and removes all of
# it at the end. Nothing reaches a cloud. The only image is agnhost, pinned by
# digest, which the kind node pulls from registry.k8s.io.
#
# The flow:
#   14a the two Helm releases, by published SHA-256; one install each
#   14b Helm 3: an upgrade that never becomes ready, a second one refused while
#       it is still running, then SIGKILL (deliberate)
#   14c Helm 3: what the dead upgrade left behind
#   14d Helm 3: helm rollback clears it
#   14e Helm 4: the same fault and the same fix
#   14f SIGTERM in place of SIGKILL, both versions
#   14g a first install that is killed: there is nothing to roll back to
#   14h the last resort, deleting the release Secret by hand, and what it costs
#   14i the footprint
#   14j clean up
#
# Needs: Linux x86_64 (or macOS arm64 for a dry run), kubectl, curl, jq, tar,
# pgrep and Docker (only to read the node's memory at the end). Both Helm
# releases are downloaded here, so no Helm needs to be installed first.
set +e

# Pins: the chapter's two Helm releases, the same values as 07-01-helm4.sh.
HELM3_V=v3.22.2
HELM4_V=v4.3.3
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    HELM3_SHA=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
    HELM4_SHA=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656
    HPLAT=linux-amd64 ;;
  Darwin-arm64)
    HELM3_SHA=b27f240a5dd58a5a13173b90427fcd6a231f99dc8f3a5ae0246bac3766d0f189
    HELM4_SHA=f9159afca8952e25e7fd4f9b74b07cb402b11a6c38c5366f930cfd2ef27f5462
    HPLAT=darwin-arm64 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m): the pins cover linux-x86_64 and darwin-arm64" >&2; exit 2 ;;
esac
# agnhost 2.68.0, the multi-architecture index digest the registry reports.
IMAGE=registry.k8s.io/e2e-test-images/agnhost
DIGEST=sha256:bca0907778bb7505ffc553c3cc7ff58d0d532ba5529797546e080e931b25d062
N3=p07-01-stuck3
N4=p07-01-stuck4

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
command -v sha256sum >/dev/null 2>&1 || sha256sum() { shasum -a 256 "$@"; }
fail() { echo "FAIL: $*"; exit 1; }

for t in curl jq tar kubectl docker pgrep; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on the PATH" >&2; exit 2; }
done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
CTX=$(kubectl config current-context 2>/dev/null)
case "$CTX" in
  kind-*) ;;
  *) echo "refusing to run: the current context is '$CTX', not a kind cluster" >&2; exit 2 ;;
esac
# Every kubectl and helm call, and the clean-up trap, stays on the context
# checked above, even if something else switches the current context.
kubectl() { command kubectl --context "$CTX" "$@"; }
export HELM_KUBECONTEXT="$CTX"
# Both namespaces are removed at the end, so refuse to run if either one exists.
for n in "$N3" "$N4"; do
  if kubectl get namespace "$n" >/dev/null 2>&1; then
    echo "refusing to run: namespace $n already exists, and this lab deletes it at the end" >&2
    exit 2
  fi
done

work=$(mktemp -d) && cd "$work" || exit 2
mkdir -p bin charts/web/templates
# Keep Helm's cache, config and data out of the host's own.
export HELM_CACHE_HOME="$work/h-cache" HELM_CONFIG_HOME="$work/h-config" HELM_DATA_HOME="$work/h-data"
export N3 N4 IMAGE DIGEST
HPID=
cleanup() {
  [ -n "$HPID" ] && kill -9 "$HPID" >/dev/null 2>&1
  kubectl delete namespace "$N3" "$N4" --ignore-not-found --wait=false >/dev/null 2>&1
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
  echo "sha256 MISMATCH: $1  pinned $3  published $4  got $got  (refusing to use it)"; rm -f "$1"; return 1
}

echo '## step 14a: both Helm releases by published SHA-256, one chart, one install each'
for pair in "3 $HELM3_V $HELM3_SHA" "4 $HELM4_V $HELM4_SHA"; do
  set -- $pair
  f=helm-$2-$HPLAT.tar.gz
  pub=$(curl -fsSL "https://get.helm.sh/$f.sha256sum" | cut -d' ' -f1)
  fetch "$f" "https://get.helm.sh/$f" "$3" "$pub" || fail "helm $2 did not pass its checksum"
  mkdir "h$1" && tar -xzf "$f" -C "h$1" --strip-components=1 && cp "h$1/helm" "bin/helm$1" || fail "could not unpack helm $2"
done
echo

# The chart: a ServiceAccount, a Deployment with the whole baseline, and a
# ConfigMap that only flags.enabled renders. probePort points the readiness
# probe at a port; a wrong one gives a Pod that runs and is never Ready.
cat > charts/web/Chart.yaml <<'YAML'
apiVersion: v2
name: web
description: One agnhost web server, to get stuck with
type: application
version: 0.1.0
appVersion: "2.68.0"
YAML
cat > charts/web/values.yaml <<YAML
image: $IMAGE@$DIGEST # 2.68.0
probePort: 8080
note: first
flags:
  enabled: false
YAML
cat > charts/web/templates/serviceaccount.yaml <<'TPL'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ .Release.Name }}
automountServiceAccountToken: false
TPL
cat > charts/web/templates/flags.yaml <<'TPL'
{{- if .Values.flags.enabled }}
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-flags
data:
  newCheckout: "on"
{{- end }}
TPL
cat > charts/web/templates/deployment.yaml <<'TPL'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}
spec:
  replicas: 2
  strategy:
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  selector:
    matchLabels: {app: {{ .Release.Name }}}
  template:
    metadata:
      labels: {app: {{ .Release.Name }}}
      annotations: {note: {{ .Values.note | quote }}}
    spec:
      serviceAccountName: {{ .Release.Name }}
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 1
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: web
          image: {{ .Values.image }}
          args: ["netexec", "--http-port=8080", "--udp-port=-1"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 64Mi}
          readinessProbe:
            httpGet: {path: /hostname, port: {{ .Values.probePort }}}
            periodSeconds: 2
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: tmp
          emptyDir: {}
TPL

for n in "$N3" "$N4"; do
  kubectl create namespace "$n" >/dev/null || fail "could not create namespace $n"
  kubectl label namespace "$n" pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null || fail "could not label $n"
  kubectl apply -n "$n" -f - >/dev/null <<'YAML' || fail "could not apply the NetworkPolicy in $n"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
YAML
done

run <<'CMD'
./bin/helm3 version --short
./bin/helm4 version --short
kubectl version -o json | jq -r '"kubectl " + .clientVersion.gitVersion + ", Kubernetes " + .serverVersion.gitVersion'
kubectl get namespace $N3 $N4 -L pod-security.kubernetes.io/enforce
CMD
run <<'CMD'
./bin/helm3 install web charts/web -n $N3 --wait --timeout 3m | grep -E '^(NAME|STATUS|REVISION):'
./bin/helm4 install web charts/web -n $N4 --wait --timeout 3m | grep -E '^(NAME|STATUS|REVISION):'
CMD

# wait_applied NS NAME: until the ConfigMap the upgrade adds exists and the
# Deployment's surge Pod is there, so the kill lands after the apply.
wait_applied() {
  local i
  for i in $(seq 1 90); do
    if kubectl get configmap "$2-flags" -n "$1" >/dev/null 2>&1 &&
      [ "$(kubectl get pods -n "$1" -l "app=$2" --no-headers 2>/dev/null | grep -c Running)" -ge 3 ]; then return 0; fi
    sleep 2
  done
  fail "the background upgrade never applied its objects in $1"
}
# wait_pods NS: until only the two serving Pods are left.
wait_pods() {
  local i
  for i in $(seq 1 60); do
    [ "$(kubectl get pods -n "$1" -l app=web --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 2 ] && return 0
    sleep 2
  done
  return 0
}
# expect_status HELM NS RELEASE STATUS: silent unless the release is not there.
expect_status() {
  local got
  got=$("./bin/$1" status "$3" -n "$2" -o json 2>/dev/null | jq -r .info.status)
  [ "$got" = "$4" ] || echo "UNEXPECTED: $3 in $2 is '$got', not '$4'"
}

echo '## step 14b: Helm 3, an upgrade that cannot become ready, a second one refused, then SIGKILL (deliberate)'
run <<'CMD'
# deliberate: the probe points at a closed port, so --wait cannot finish
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > upgrade3.log 2>&1 &
HPID=$!
CMD
wait_applied "$N3" web
run <<'CMD'
pgrep -f 'bin/helm3 upgrade' | wc -l | tr -d ' '
./bin/helm3 status web -n $N3 | grep -E '^(STATUS|REVISION|DESCRIPTION):'
# deliberate: a second upgrade while the first is still running
./bin/helm3 upgrade web charts/web -n $N3 --set note=second
echo "exit status $?"
CMD
run <<'CMD'
# deliberate: SIGKILL, what a killed CI runner or an OOM kill does to helm
kill -9 $HPID
wait $HPID 2>/dev/null
echo "exit status $?"
CMD
HPID=

echo '## step 14c: Helm 3, what the dead upgrade left behind'
run <<'CMD'
pgrep -f 'bin/helm3 upgrade' || echo 'no helm3 upgrade process is running'
CMD
run <<'CMD'
./bin/helm3 list -n $N3
./bin/helm3 list -n $N3 --pending
CMD
run <<'CMD'
./bin/helm3 status web -n $N3 | grep -E '^(STATUS|REVISION|DESCRIPTION):'
./bin/helm3 history web -n $N3
CMD
run <<'CMD'
kubectl get secret -n $N3 -l owner=helm -L status,version,modifiedAt
CMD
run <<'CMD'
# deliberate: the next upgrade, with the mistake removed, is still refused
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=8080
echo "exit status $?"
CMD
run <<'CMD'
kubectl get pods -n $N3
kubectl get configmap web-flags -n $N3
CMD
expect_status helm3 "$N3" web pending-upgrade

echo '## step 14d: Helm 3, roll back to the last deployed revision'
run <<'CMD'
./bin/helm3 rollback web 1 -n $N3 --wait --timeout 3m
./bin/helm3 history web -n $N3
kubectl get secret -n $N3 -l owner=helm -L status,version
CMD
wait_pods "$N3"
run <<'CMD'
kubectl get pods -n $N3
kubectl get configmap web-flags -n $N3
CMD
run <<'CMD'
./bin/helm3 upgrade web charts/web -n $N3 --set note=fixed --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
CMD
expect_status helm3 "$N3" web deployed

echo '## step 14e: Helm 4, the same fault and the same fix (deliberate kill)'
run <<'CMD'
# deliberate: the same broken upgrade, then SIGKILL once it has applied
./bin/helm4 upgrade web charts/web -n $N4 --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > upgrade4.log 2>&1 &
HPID=$!
CMD
wait_applied "$N4" web
run <<'CMD'
# deliberate: a second upgrade while the first is still running
./bin/helm4 upgrade web charts/web -n $N4 --set note=second
echo "exit status $?"
kill -9 $HPID
wait $HPID 2>/dev/null
echo "exit status $?"
CMD
HPID=
run <<'CMD'
./bin/helm4 list -n $N4
./bin/helm4 status web -n $N4 | grep -E '^(STATUS|REVISION|DESCRIPTION):'
./bin/helm4 history web -n $N4
kubectl get secret -n $N4 -l owner=helm -L status,version
CMD
run <<'CMD'
# deliberate: refused after the process is gone
./bin/helm4 upgrade web charts/web -n $N4 --set probePort=8080
echo "exit status $?"
CMD
expect_status helm4 "$N4" web pending-upgrade
run <<'CMD'
./bin/helm4 rollback web 1 -n $N4 --wait --timeout 3m
./bin/helm4 history web -n $N4
kubectl get configmap web-flags -n $N4
./bin/helm4 upgrade web charts/web -n $N4 --set note=fixed --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
CMD
expect_status helm4 "$N4" web deployed

echo '## step 14f: SIGTERM in place of SIGKILL, both versions (deliberate)'
for v in 3 4; do
  if [ "$v" = 3 ]; then ns=$N3; else ns=$N4; fi
  wait_pods "$ns"
  export v ns
  echo "# Helm $v, namespace $ns"
  run <<'CMD'
# deliberate: the same broken upgrade, to be cancelled politely
./bin/helm$v upgrade web charts/web -n $ns --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > term$v.log 2>&1 &
HPID=$!
CMD
  wait_applied "$ns" web
  run <<'CMD'
kill -TERM $HPID
wait $HPID 2>/dev/null
echo "exit status $?"
cat term$v.log
./bin/helm$v history web -n $ns | tail -n 2
CMD
  HPID=
  expect_status "helm$v" "$ns" web failed
  run <<'CMD'
./bin/helm$v upgrade web charts/web -n $ns --set note=after-term --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
CMD
  expect_status "helm$v" "$ns" web deployed
  run <<'CMD'
# what did the cancelled upgrade leave in the cluster?
kubectl get configmap web-flags -n $ns
./bin/helm$v get manifest web -n $ns | grep -c 'kind: ConfigMap'
kubectl delete configmap web-flags -n $ns --ignore-not-found
CMD
done

echo '## step 14g: a first install that is killed has no revision to go back to (deliberate)'
run <<'CMD'
# deliberate: kill the first install of a release
./bin/helm3 install first charts/web -n $N3 --set probePort=9999 --wait --timeout 10m > first.log 2>&1 &
HPID=$!
CMD
for i in $(seq 1 60); do
  [ "$(kubectl get pods -n "$N3" -l app=first --no-headers 2>/dev/null | grep -c Running)" -ge 2 ] && break
  sleep 2
done
run <<'CMD'
kill -9 $HPID
wait $HPID 2>/dev/null
./bin/helm3 status first -n $N3 | grep -E '^(STATUS|REVISION):'
./bin/helm3 upgrade --install first charts/web -n $N3
echo "exit status $?"
./bin/helm3 rollback first -n $N3
echo "exit status $?"
CMD
HPID=
run <<'CMD'
./bin/helm3 uninstall first -n $N3 --wait
CMD

echo '## step 14h: the last resort, deleting the release Secret by hand (deliberate)'
wait_pods "$N3"
kubectl get configmap web-flags -n "$N3" >/dev/null 2>&1 && echo "UNEXPECTED: web-flags exists before 14h"
run <<'CMD'
# deliberate: stick the release again
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > upgrade3.log 2>&1 &
HPID=$!
CMD
wait_applied "$N3" web
run <<'CMD'
kill -9 $HPID
wait $HPID 2>/dev/null
# the label alone also matches the older dead revision, so take the newest one
kubectl get secret -n $N3 -l owner=helm,name=web,status=pending-upgrade -o name
REV=$(./bin/helm3 status web -n $N3 -o json | jq .version)
PENDING=secret/sh.helm.release.v1.web.v$REV
echo "$PENDING"
CMD
HPID=
case "${PENDING:-}" in secret/sh.helm.release.v1.web.v*) ;; *) echo "UNEXPECTED: no pending Secret found"; PENDING=secret/none ;; esac
run <<'CMD'
# deliberate: remove Helm's record of the killed upgrade, not its objects
kubectl delete -n $N3 $PENDING
./bin/helm3 upgrade web charts/web -n $N3 --set note=after-delete --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
CMD
run <<'CMD'
kubectl get configmap web-flags -n $N3
./bin/helm3 get manifest web -n $N3 | grep -c 'kind: ConfigMap'
CMD
run <<'CMD'
# the object no release knows about has to be removed by hand
kubectl delete configmap web-flags -n $N3
CMD
expect_status helm3 "$N3" web deployed

echo '## step 14i: the footprint'
run <<'CMD'
kubectl get pods -n $N3 --no-headers | wc -l | tr -d ' '
kubectl get pods -n $N4 --no-headers | wc -l | tr -d ' '
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' $(docker ps --filter label=io.x-k8s.kind.role --format '{{.Names}}')
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
CMD

echo '## step 14j: clean up'
run <<'CMD'
./bin/helm3 uninstall web -n $N3 --wait
./bin/helm4 uninstall web -n $N4 --wait
kubectl delete namespace $N3 $N4 --wait=true
CMD
