#!/usr/bin/env bash
# Lab 05.02, migration step: moving a namespace to restricted without an
# outage, and a cluster-wide Pod Security default with an exemption.
#
# What it shows. Part one takes a namespace that enforces baseline, with
# workloads that restricted would refuse, to enforce restricted in the order
# warn and audit, dry run, fix, enforce, and pins enforce-version. Part two
# builds a second kind cluster whose API server loads a PodSecurity
# AdmissionConfiguration (--admission-control-config-file): restricted is the
# default, and one namespace, one username and one runtime class are exempt.
# The same root Pod is refused in an ordinary namespace and admitted in the
# exempt one.
#
# What it creates. Part one runs in the kind cluster that kubectl points at,
# in two namespaces, p05-02-legacy and p05-02-oldver. Part two creates its own
# kind cluster, p05-02-psa, and in it two namespaces, p05-02-plain and
# p05-02-exempt, and a RuntimeClass. Everything is deleted at the end, and an
# exit trap deletes the cluster and the namespaces if the script stops early.
# It runs only against kind clusters you own: it refuses any kubectl context
# that is not kind-*, it refuses to start if one of its names is taken, and it
# stops with exit 2 if kind create does not leave kubectl on the new cluster.
#
# Needs kubectl, docker and curl. It downloads kind v0.33.0 itself and checks
# it against the SHA-256 that the release publishes. The node image of the
# second cluster is the one kind/cluster-restricted-default.yaml pins by digest.
# The Pods that cannot pass restricted are marked INSECURE ON PURPOSE in their
# YAML, and they live only in p05-02-* namespaces that are labelled for exactly
# that.
#
# Run from the repository root, against a kind cluster that is the current
# context:
#   bash full-guide/examples/security-lab/labs/05-02-migrate.sh
# On a runner:
#   gh workflow run lab-on-runner.yml -f script=05-02-migrate \
#     -f chapter=05-security/02-pod-security.md -f cluster=kind
# Its output is appended to the chapter's transcript as steps 12a to 12p. The
# exit code is the number of failed checks, capped at 1.
set +e

IMG='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # busybox:1.36
KIND_VERSION=v0.33.0
NODE_IMAGE='kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5'
PSA_CLUSTER=p05-02-psa
NS_LEGACY=p05-02-legacy
NS_OLDVER=p05-02-oldver
NS_PLAIN=p05-02-plain
NS_EXEMPT=p05-02-exempt
RC_EXEMPT=p05-02-exempt-rc
FAILS=0
OUT=
export IMG

# Read commands from stdin, one per line. Each is printed exactly as it runs,
# then run, so the output under it is that command's. @IMG@ is replaced by the
# pinned busybox reference. OUT holds all the output of the call, for expect.
run() {
  local cmd line o; cmd=$(cat)
  cmd=${cmd//@IMG@/$IMG}
  OUT=
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    printf '$ %s\n' "$line"
    o=$(eval "$line" 2>&1 </dev/null)
    [ -n "$o" ] && printf '%s\n' "$o"
    OUT+="$o"$'\n'
  done <<<"$cmd"
}

# expect DESC REGEX: the last output must match. absent DESC REGEX: it must not.
expect() {
  if printf '%s\n' "$OUT" | grep -Eq -- "$2"; then echo "check ok: $1"
  else echo "check FAILED: $1"; FAILS=$((FAILS + 1)); fi
}
absent() {
  if printf '%s\n' "$OUT" | grep -Eq -- "$2"; then echo "check FAILED: $1"; FAILS=$((FAILS + 1))
  else echo "check ok: $1"; fi
}

# Wait until a namespace's default ServiceAccount exists and no Pod in it is
# still terminating. Not part of the transcript: a reader does not need it.
wait_sa() {
  for _ in $(seq 60); do kubectl -n "$1" get serviceaccount default >/dev/null 2>&1 && return; sleep 1; done
}
settle() {
  for _ in $(seq 90); do
    [ -z "$(kubectl -n "$1" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{end}' 2>/dev/null)" ] && return
    sleep 1
  done
}

CONTEXT=$(kubectl config current-context 2>/dev/null)
case "$CONTEXT" in
  kind-*) ;;
  *) echo "refusing: kubectl context '$CONTEXT' is not a kind cluster" >&2; exit 2 ;;
esac
# The names of part two are checked here too: the exit trap deletes them in the
# starting cluster, in case part two ever ran there.
for ns in "$NS_LEGACY" "$NS_OLDVER" "$NS_PLAIN" "$NS_EXEMPT"; do
  if kubectl get namespace "$ns" >/dev/null 2>&1; then
    echo "refusing: namespace $ns exists; delete the old lab first" >&2
    exit 2
  fi
done
if kubectl get runtimeclass "$RC_EXEMPT" >/dev/null 2>&1; then
  echo "refusing: runtimeclass $RC_EXEMPT exists; delete the old lab first" >&2
  exit 2
fi

WORK=$(mktemp -d)
MADE_CLUSTER=
cleanup_quietly() {
  # Part one's namespaces, and part two's names in the starting cluster, which
  # only exist there if the guard after step 12k did not hold.
  kubectl --context "$CONTEXT" delete namespace "$NS_LEGACY" "$NS_OLDVER" "$NS_PLAIN" "$NS_EXEMPT" --wait=false >/dev/null 2>&1
  kubectl --context "$CONTEXT" delete runtimeclass "$RC_EXEMPT" --wait=false >/dev/null 2>&1
  [ -n "$MADE_CLUSTER" ] && "$WORK/bin/kind" delete cluster --name "$PSA_CLUSTER" >/dev/null 2>&1
  kubectl config use-context "$CONTEXT" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup_quietly EXIT
mkdir -p "$WORK/bin" "$WORK/psa"
cd "$WORK" || exit 2

# The hardened Deployment of the guide's baseline, for the migrated workloads.
hardened_pod_spec() {
cat <<'SPEC'
        spec:
          serviceAccountName: legacy-sa
          automountServiceAccountToken: false
          terminationGracePeriodSeconds: 1
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: app
              image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
              command: ["sleep", "3600"]
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              resources:
                requests: {cpu: 10m, memory: 8Mi}
                limits: {memory: 16Mi}
              volumeMounts:
                - name: tmp
                  mountPath: /tmp
          volumes:
            - name: tmp
              emptyDir: {}
SPEC
}
hardened_deployment() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
  namespace: $NS_LEGACY
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $1
  template:
    metadata:
      labels:
        app: $1
YAML
  hardened_pod_spec | sed 's/^    //'
}
hardened_cronjob() {
  cat <<YAML
apiVersion: batch/v1
kind: CronJob
metadata:
  name: legacy-nightly
  namespace: $NS_LEGACY
spec:
  schedule: "0 3 * * *"
  jobTemplate:
    spec:
      template:
        metadata:
          labels:
            app: legacy-nightly
YAML
  hardened_pod_spec
  echo "          restartPolicy: OnFailure"
}

echo '## step 12a: the tools this run used'
KIND_OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64) KIND_ARCH=amd64 ;; aarch64|arm64) KIND_ARCH=arm64 ;; *) KIND_ARCH=$(uname -m) ;; esac
case "$KIND_OS-$KIND_ARCH" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 ;;
  *) echo "no pinned kind checksum for $KIND_OS-$KIND_ARCH" >&2; exit 2 ;;
esac
export KIND_OS KIND_ARCH KIND_SHA KIND_VERSION
run <<'CMD'
curl -fsSL -o bin/kind "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-$KIND_OS-$KIND_ARCH"
echo "$KIND_SHA  bin/kind" | { sha256sum -c - 2>/dev/null || shasum -a 256 -c -; } && chmod +x bin/kind
bin/kind version
kubectl version --client
CMD
# curl writes bin/kind without the execute bit, so the chmod, which runs only if
# the check before it passes, is what makes the file runnable: on a mismatch
# the line above cannot execute it. This silent gate stops the lab and removes
# the file, so nothing below uses a kind binary that is not the pinned one.
echo "$KIND_SHA  bin/kind" | { sha256sum -c - 2>/dev/null || shasum -a 256 -c -; } >/dev/null 2>&1 \
  || { rm -f bin/kind; echo "kind does not match its pinned SHA-256; stopping" >&2; exit 1; }
expect "kind matches its published SHA-256" 'bin/kind: OK'
expect "kind is the pinned release" "kind $KIND_VERSION"
if [ -x "$WORK/bin/kind" ] && "$WORK/bin/kind" get clusters 2>/dev/null | grep -qx "$PSA_CLUSTER"; then
  echo "refusing: kind cluster $PSA_CLUSTER exists; delete the old lab first" >&2
  exit 2
fi

echo '## step 12b: a namespace that enforces baseline, and four workloads written before restricted'
cat > legacy.yaml <<YAML
# INSECURE ON PURPOSE: three workloads written before the namespace had a restricted label, one of them a CronJob that never fires in this lab. Lab cluster only.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: legacy-web
  namespace: $NS_LEGACY
spec:
  replicas: 1
  selector:
    matchLabels:
      app: legacy-web
  template:
    metadata:
      labels:
        app: legacy-web
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: app
          image: $IMG  # busybox:1.36
          command: ["sleep", "3600"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: legacy-api
  namespace: $NS_LEGACY
spec:
  replicas: 1
  selector:
    matchLabels:
      app: legacy-api
  template:
    metadata:
      labels:
        app: legacy-api
    spec:
      terminationGracePeriodSeconds: 1
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $IMG  # busybox:1.36
          command: ["sleep", "3600"]
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: legacy-nightly
  namespace: $NS_LEGACY
spec:
  schedule: "0 3 * * *"
  jobTemplate:
    spec:
      template:
        metadata:
          labels:
            app: legacy-nightly
        spec:
          restartPolicy: OnFailure
          containers:
            - name: app
              image: $IMG  # busybox:1.36
              command: ["true"]
YAML
{ hardened_deployment legacy-ok; } > legacy-ok.yaml
run <<'CMD'
kubectl create namespace p05-02-legacy
kubectl label namespace p05-02-legacy pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/audit=baseline pod-security.kubernetes.io/warn=baseline
kubectl create serviceaccount legacy-sa -n p05-02-legacy
CMD
wait_sa "$NS_LEGACY"
run <<'CMD'
kubectl apply -f legacy.yaml -f legacy-ok.yaml
kubectl rollout status deployment/legacy-web deployment/legacy-api deployment/legacy-ok -n p05-02-legacy --timeout=180s
CMD
expect "the legacy workloads are admitted under baseline" 'deployment.apps/legacy-web created'
absent "baseline draws no warning" 'Warning|Error'
run <<'CMD'
kubectl get pods -n p05-02-legacy -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,UID:.spec.securityContext.runAsUser
CMD

echo '## step 12c: a dry run of enforce at restricted names the Pods that would break'
run <<'CMD'
kubectl label --dry-run=server --overwrite ns p05-02-legacy pod-security.kubernetes.io/enforce=restricted
CMD
expect "the dry run warns about existing Pods" 'existing pods in namespace "p05-02-legacy" violate the new PodSecurity enforce level "restricted:latest"'
expect "the dry run names legacy-web" 'legacy-web-.*runAsNonRoot != true'
expect "the dry run names legacy-api" 'legacy-api-.*unrestricted capabilities'
absent "the hardened Pod is not named" 'legacy-ok-'
run <<'CMD'
kubectl get ns p05-02-legacy --show-labels | tr ',' '\n' | grep -c 'enforce=restricted'
CMD
expect "the dry run changed nothing" '^0$'

echo '## step 12d: warn and audit at restricted: what a dry run cannot see, a change to the object does'
run <<'CMD'
kubectl label --overwrite ns p05-02-legacy pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=latest pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=latest
kubectl apply --dry-run=server -f legacy.yaml
CMD
absent "applying an unchanged manifest draws no warning" 'Warning'
run <<'CMD'
kubectl patch deployment legacy-web -n p05-02-legacy --dry-run=server -p '{"spec":{"template":{"metadata":{"annotations":{"lab/touched":"1"}}}}}'
CMD
expect "a change to the Deployment's Pod template draws the restricted warning" 'Warning: would violate PodSecurity "restricted:latest".*runAsNonRoot != true'
run <<'CMD'
kubectl patch cronjob legacy-nightly -n p05-02-legacy --dry-run=server -p '{"spec":{"jobTemplate":{"spec":{"template":{"metadata":{"annotations":{"lab/touched":"1"}}}}}}}'
CMD
expect "the CronJob template is judged the same way, though no Pod of it exists" 'Warning: would violate PodSecurity "restricted:latest"'
run <<'CMD'
kubectl get pods -n p05-02-legacy -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
CMD
absent "no running Pod was touched" 'Terminating|Error'

echo '## step 12e: fix the workloads, and check the fixed manifests against the labels'
{ hardened_deployment legacy-web; echo '---'; hardened_deployment legacy-api; echo '---'; hardened_cronjob; } > fixed.yaml
run <<'CMD'
kubectl apply --dry-run=server -f fixed.yaml
CMD
absent "the fixed manifests draw no warning" 'Warning'
run <<'CMD'
kubectl apply -f fixed.yaml
kubectl rollout status deployment/legacy-web deployment/legacy-api -n p05-02-legacy --timeout=180s
CMD
settle "$NS_LEGACY"
run <<'CMD'
kubectl get pods -n p05-02-legacy -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,UID:.spec.securityContext.runAsUser
CMD

echo '## step 12f: enforce restricted, pinned to the cluster minor'
run <<'CMD'
kubectl label --dry-run=server --overwrite ns p05-02-legacy pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=v1.37
CMD
absent "the dry run is clean once the workloads are fixed" 'Warning'
run <<'CMD'
kubectl label --overwrite ns p05-02-legacy pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=v1.37
kubectl get ns p05-02-legacy --show-labels | tr ',' '\n' | grep pod-security
CMD
expect "enforce is restricted at v1.37" 'enforce-version=v1.37'
expect "audit and warn follow latest" 'warn-version=latest'

echo '## step 12g: why the version is pinned: the same Pod, judged by two versions of restricted'
cat > semi-pod.yaml <<YAML
# INSECURE ON PURPOSE: a Pod that is non-root and forbids privilege escalation but sets no seccomp profile and drops no capabilities, which restricted only required from v1.19 and v1.22. Lab cluster only.
apiVersion: v1
kind: Pod
metadata:
  name: semi
spec:
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
  containers:
    - name: app
      image: $IMG  # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
YAML
run <<'CMD'
kubectl create namespace p05-02-oldver
kubectl label namespace p05-02-oldver pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=v1.18 pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=v1.18 pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=v1.18
CMD
run <<'CMD'
kubectl apply --dry-run=server -n p05-02-oldver -f semi-pod.yaml
kubectl apply --dry-run=server -n p05-02-legacy -f semi-pod.yaml
CMD
expect "restricted:v1.18 admits the Pod" 'pod/semi created \(server dry run\)'
expect "restricted:v1.37 refuses it" 'violates PodSecurity "restricted:v1.37".*seccompProfile'

echo '## step 12h: what a workload that missed the migration looks like after enforce'
run <<'CMD'
kubectl create deployment late-comer --image=@IMG@ -n p05-02-legacy -- sleep 3600
CMD
for _ in $(seq 60); do
  kubectl get rs -n "$NS_LEGACY" -l app=late-comer -o jsonpath='{.items[0].status.conditions[?(@.type=="ReplicaFailure")].reason}' 2>/dev/null | grep -q FailedCreate && break
  sleep 1
done
run <<'CMD'
kubectl get deployment late-comer -n p05-02-legacy
kubectl get rs -n p05-02-legacy -l app=late-comer -o jsonpath='{.items[0].status.conditions[?(@.type=="ReplicaFailure")].message}'
CMD
expect "the Deployment exists with no Pod" 'late-comer +0/1'
expect "the ReplicaSet reports the PodSecurity refusal" 'violates PodSecurity "restricted:v1.37"'

echo '## step 12i: tear down part one'
run <<'CMD'
kubectl delete namespace p05-02-legacy p05-02-oldver --wait=true --timeout=300s
CMD

echo '## step 12j: the AdmissionConfiguration and the kind config that passes it to the API server'
cat > psa/pod-security-admission.yaml <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: AdmissionConfiguration
plugins:
  - name: PodSecurity
    configuration:
      apiVersion: pod-security.admission.config.k8s.io/v1
      kind: PodSecurityConfiguration
      defaults:
        enforce: restricted
        enforce-version: v1.37
        audit: restricted
        audit-version: v1.37
        warn: restricted
        warn-version: v1.37
      exemptions:
        usernames:
          - p05-02-breakglass
        runtimeClasses:
          - p05-02-exempt-rc
        namespaces:
          - kube-system
          - kube-public
          - kube-node-lease
          - local-path-storage
          - p05-02-exempt
YAML
cat > psa/kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: psa/pod-security-admission.yaml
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
YAML
run <<'CMD'
cat psa/pod-security-admission.yaml
CMD
run <<'CMD'
cat psa/kind.yaml
CMD

echo '## step 12k: create the cluster and read the flag back from the API server'
MADE_CLUSTER=1
run <<'CMD'
bin/kind create cluster --name p05-02-psa --config psa/kind.yaml --wait 180s --quiet
kubectl config current-context
kubectl get nodes
CMD
expect "the second cluster is the current context" 'kind-p05-02-psa'
# Every part-two command below runs against the current context. Stop here
# rather than create root Pods in whatever cluster kubectl points at.
NOW=$(kubectl config current-context 2>/dev/null)
if [ "$NOW" != "kind-$PSA_CLUSTER" ]; then
  echo "refusing: kubectl context is '$NOW', not kind-$PSA_CLUSTER, after kind create" >&2
  exit 2
fi
run <<'CMD'
kubectl -n kube-system wait --for=condition=Ready pod -l component=kube-apiserver --timeout=120s
kubectl -n kube-system get pod -l component=kube-apiserver -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep admission-control-config-file
CMD
expect "the API server carries the flag" 'admission-control-config-file=/etc/kubernetes/policies/pod-security-admission.yaml'

echo '## step 12l: the default refuses a root Pod, the exempt namespace admits it'
run <<'CMD'
kubectl create namespace p05-02-plain
kubectl create namespace p05-02-exempt
kubectl label namespace p05-02-exempt pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=v1.37
CMD
wait_sa "$NS_PLAIN"
wait_sa "$NS_EXEMPT"
run <<'CMD'
kubectl get ns p05-02-plain p05-02-exempt --show-labels
CMD
# INSECURE ON PURPOSE: kubectl run makes a Pod with no securityContext, which restricted refuses.
run <<'CMD'
kubectl run root-default --image=@IMG@ --restart=Never -n p05-02-plain -- sleep 3600
CMD
expect "the default refuses a root Pod in a namespace with no labels" 'Forbidden.*violates PodSecurity "restricted:v1.37"'
run <<'CMD'
kubectl run root-exempt --image=@IMG@ --restart=Never -n p05-02-exempt -- sleep 3600
kubectl wait --for=condition=Ready pod/root-exempt -n p05-02-exempt --timeout=120s
CMD
expect "the exempt namespace admits the same Pod, though it carries an enforce label" 'pod/root-exempt created'
absent "the exempt namespace draws no warning" 'Warning|Forbidden'
run <<'CMD'
kubectl exec -n p05-02-exempt root-exempt -- id
CMD
expect "the admitted Pod runs as root" 'uid=0\(root\)'

echo '## step 12m: the username exemption: a Pod is admitted, a Deployment is not'
run <<'CMD'
kubectl run root-breakglass --image=@IMG@ --restart=Never -n p05-02-plain --as=p05-02-breakglass --as-group=system:masters -- sleep 3600
kubectl run root-other --image=@IMG@ --restart=Never -n p05-02-plain --as=p05-02-other --as-group=system:masters -- sleep 3600
CMD
expect "the exempt username creates a root Pod in the default namespace" 'pod/root-breakglass created'
expect "another username is refused" 'pods "root-other" is forbidden: violates PodSecurity "restricted:v1.37"'
run <<'CMD'
kubectl create deployment root-deploy --image=@IMG@ -n p05-02-plain --as=p05-02-breakglass --as-group=system:masters -- sleep 3600
CMD
for _ in $(seq 60); do
  kubectl get rs -n "$NS_PLAIN" -l app=root-deploy -o jsonpath='{.items[0].status.conditions[?(@.type=="ReplicaFailure")].reason}' 2>/dev/null | grep -q FailedCreate && break
  sleep 1
done
run <<'CMD'
kubectl get deployment root-deploy -n p05-02-plain
kubectl get rs -n p05-02-plain -l app=root-deploy -o jsonpath='{.items[0].status.conditions[?(@.type=="ReplicaFailure")].message}'
CMD
expect "the exempt user's Deployment is created but its Pod is refused" 'violates PodSecurity "restricted:v1.37"'

echo '## step 12n: the runtime class exemption'
cat > runtimeclass.yaml <<'YAML'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: p05-02-exempt-rc
handler: runc
YAML
run <<'CMD'
kubectl apply -f runtimeclass.yaml
kubectl run root-rc --image=@IMG@ --restart=Never -n p05-02-plain --overrides='{"spec":{"runtimeClassName":"p05-02-exempt-rc"}}' -- sleep 3600
kubectl wait --for=condition=Ready pod/root-rc -n p05-02-plain --timeout=120s
kubectl get pod root-rc -n p05-02-plain -o jsonpath='{.spec.runtimeClassName}{"\n"}'
CMD
expect "a Pod that names the exempt runtime class is admitted" 'pod/root-rc created'

echo '## step 12o: the exemption counter on the API server'
run <<'CMD'
kubectl get --raw /metrics | grep -F 'pod_security_exemptions_total{request_operation="create",resource="pod"'
CMD
BEFORE=$(printf '%s\n' "$OUT" | awk '/pod_security_exemptions_total/ {print $2; exit}')
run <<'CMD'
kubectl run root-metric --image=@IMG@ --restart=Never -n p05-02-exempt -- sleep 3600
kubectl get --raw /metrics | grep -F 'pod_security_exemptions_total{request_operation="create",resource="pod"'
CMD
AFTER=$(printf '%s\n' "$OUT" | awk '/pod_security_exemptions_total/ {print $2; exit}')
if [ -n "$BEFORE" ] && [ -n "$AFTER" ] && [ "$AFTER" -gt "$BEFORE" ]; then echo "check ok: one more exempt Pod create is counted ($BEFORE to $AFTER)"
else echo "check FAILED: the exemption counter did not rise ($BEFORE to $AFTER)"; FAILS=$((FAILS + 1)); fi

echo '## step 12p: tear down part two'
run <<'CMD'
kubectl delete namespace p05-02-plain p05-02-exempt --wait=true --timeout=300s
kubectl delete runtimeclass p05-02-exempt-rc
bin/kind delete cluster --name p05-02-psa
bin/kind get clusters
CMD
kubectl config use-context "$CONTEXT" >/dev/null 2>&1

echo '## done'
echo "failed checks: $FAILS"
[ -n "${LAB_SUMMARY:-}" ] && echo "05-02-migrate: $FAILS failed check(s)" >> "$LAB_SUMMARY"
[ "$FAILS" -eq 0 ]
