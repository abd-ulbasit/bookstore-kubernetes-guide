#!/usr/bin/env bash
# Chapter 18.09: runners and repository governance on Kubernetes. Tier A (kind).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must not already hold Argo CD or actions-runner-
# controller custom resource definitions (the preflight refuses, exit 2). It
# needs a linux/amd64 host with Docker on the same host as kind, and curl, git,
# gpg, jq, unzip, python3, helm and kubectl. Nothing here reaches a cloud
# account and no GitHub credential is used. The script downloads Terraform
# from its release page and charts and images from their registries, each at a
# pinned version, and checks every download against the SHA-256 or digest the
# publisher lists and against a value pinned in this file. The runner pods'
# egress test makes one unauthenticated request to api.github.com, the endpoint
# a runner needs.
#
# What it shows, in three parts:
#   1  actions-runner-controller 0.15.1 on kind. The controller installed under
#      the baseline; the runner pod templates the scale-set chart renders in
#      Docker-in-Docker mode, in Kubernetes mode, and with the docker.sock
#      pattern, each server dry-run against a restricted namespace; the Roles
#      the chart creates; a stand-in runner Pod (the runner image under the
#      baseline, command replaced); a NetworkPolicy for runner Pods, tested
#      before and after; two trust levels in two namespaces. No scale set is
#      installed, because registering one needs a GitHub App or token, which
#      this lab does not have. No runner registers and no job runs.
#   2  Org Actions policy and rulesets as code. The Terraform GitHub provider
#      6.13.0 applies an org Actions policy, a branch ruleset and a tag ruleset
#      to a local stand-in for the GitHub API. The stand-in records each
#      request, so the transcript shows what the provider sends. It proves the
#      field names and the plan, not what GitHub accepts. A policy gate reads
#      the plan and refuses a plan that turns SHA pinning off.
#   3  Signed commits and Argo CD source verification. Two throwaway GnuPG keys,
#      a Git repository with signed and unsigned commits served read-only over
#      HTTP from the machine that runs the script and reached from the cluster
#      through a Service, and Argo CD 3.5.6 with an AppProject sourceIntegrity
#      policy: an unsigned commit and a commit signed by an untrusted key are
#      refused, signed commits sync, strict mode refuses a history with an
#      unsigned commit, and a signed seal commit restores it.
#
# It creates seven namespaces, all labelled restricted: p18-09-controller,
# p18-09-runners-trusted, p18-09-runners-fork, p18-09-victim, p18-09-git,
# p18-09-argocd and p18-09-app. It also creates the controller and Argo CD
# custom resource definitions and RBAC, and on the machine that runs the script
# two local servers (the GitHub API stand-in and the Git server), a bare Git
# repository and a throwaway GnuPG home. It deletes all of it. No lab workload
# is privileged: the privileged Docker-in-Docker and docker.sock Pods are server
# dry runs that restricted refuses, and are never created.
#
# Deliberate failing steps are labelled "deliberate" in their step line.
set +e

# Read commands from stdin, one per line (a line ending in a backslash joins the
# next), print each exactly as it runs, then run it. The output is also kept in
# $LAST so a check can read it.
run() {
  local line cmd
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    cmd=$line
    while [[ "$cmd" == *'\' ]]; do IFS= read -r line || break; cmd=$cmd$'\n'$line; done
    printf '$ %s\n' "$cmd"
    eval "$cmd" 2>&1 </dev/null | tee "${LAST:-/dev/null}"
    echo
  done
}
note() { [ -n "$LAB_SUMMARY" ] && echo "$*" >> "$LAB_SUMMARY"; return 0; }
tick() { printf '# elapsed: %ss\n\n' "$SECONDS"; }
fails=0
# check DESCRIPTION SHELL-CONDITION: the lab's own assertion that a step did what
# the chapter says.
check() {
  if eval "$2" >/dev/null 2>&1; then echo "check: PASS $1"; else echo "check: FAIL $1"; fails=$((fails + 1)); fi
  echo
}

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

NAMESPACES="p18-09-controller p18-09-runners-trusted p18-09-runners-fork p18-09-victim p18-09-git p18-09-argocd p18-09-app"

# Preflight: the lab installs actions-runner-controller and Argo CD and removes
# their custom resource definitions at the end, so it needs a cluster with
# neither, and no p18-09 namespace from an earlier run.
found=$( { kubectl get crd -o name 2>/dev/null | grep -E 'argoproj\.io|actions\.github\.com'
           kubectl get ns -o name 2>/dev/null | grep p18-09; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Argo CD, actions-runner-controller or p18-09 objects:" >&2
  echo "$found" >&2
  exit 2
fi

# Versions and digests, each from the publisher. Images carry the tag in a
# comment; the digest is the manifest list.
TF_VER=1.14.8;  TF_SHA=56a5d12f47cbc1c6bedb8f5426ae7d5df984d1929572c24b56f4c82e9f9bf709
TF_PROVIDER=6.13.0
ARC_VER=0.15.1
ARC_CTL_CHART_DIGEST=sha256:c2497a6dedaaa723322abfe9ea2f5a81b9b8fbb90b38e45d7835b6c7629a3aae
ARC_RS_CHART_DIGEST=sha256:2ae7e43db61047aa3c4182e73c8f58ace35e796fa07d41b64fb3c39e81e1f365
ARC_CTL_IMAGE_TAG='0.15.1@sha256:4b51a20db717b194e2f3fa96cfe2ddcb21602811f79053c75fd1a383517b9f90'
RUNNER_IMAGE='ghcr.io/actions/actions-runner:2.338.1@sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690'
BUSYBOX_IMAGE='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662'  # busybox:1.36
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
GIT_URL=http://git.p18-09-git.svc.cluster.local:8000/repo.git

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin charts
export PATH="$work/bin:$PATH"
export LAST="$work/last.out"
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1 TF_PLUGIN_CACHE_DIR="$work/plugin-cache"
mkdir -p "$work/plugin-cache"
# GnuPG sockets need a short path, so the throwaway home is under /tmp.
export GNUPGHOME=$(mktemp -d /tmp/p1809gpg.XXXXXX)
chmod 700 "$GNUPGHOME"
MOCK_PID=''
GIT_PID=''
crds_ours=0

# Wait for the lab's namespaces to go. Prints what is left.
wait_gone() {
  local i n
  for i in $(seq 1 60); do
    n=$(kubectl get ns -o name | grep -c p18-09)
    [ "$n" = 0 ] && break
    sleep 3
  done
  echo "p18-09 namespaces left: $n"
}

cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  [ -n "$GIT_PID" ] && kill "$GIT_PID" 2>/dev/null
  gpgconf --kill gpg-agent >/dev/null 2>&1
  if [ "$crds_ours" = 1 ]; then
    kubectl delete application,appproject -n p18-09-argocd --all --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall argocd -n p18-09-argocd >/dev/null 2>&1
    helm uninstall arc -n p18-09-controller >/dev/null 2>&1
    kubectl delete ns $NAMESPACES --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep -E 'argoproj\.io|actions\.github\.com' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete clusterrole,clusterrolebinding -l 'app.kubernetes.io/instance in (arc,argocd)' --ignore-not-found >/dev/null 2>&1
  fi
  rm -rf "$GNUPGHOME" "$work"
}
trap cleanup EXIT

# Pull a chart by version from an OCI registry and compare the digest Helm
# reports with the one pinned here.  chart_pull REF VERSION PINNED_DIGEST
chart_pull() {
  local out
  out=$(helm pull "$1" --version "$2" -d charts 2>&1) || { echo "$out"; return 1; }
  echo "$out"
  # Fail closed: a chart whose digest differs is deleted, so the helm install
  # that follows in the same block finds nothing to install.
  echo "$out" | grep -q "Digest: $3" || {
    echo "digest differs from the pinned $3"
    rm -f "charts/$(basename "$1")-$2.tgz"
    return 1
  }
  touch "$work/.ok-$(basename "$1")-$2"
}

#############################################################################
echo '## step 0: the tools, checked before anything runs'
run <<'CMD'
curl -fsSLO https://releases.hashicorp.com/terraform/1.14.8/terraform_1.14.8_linux_amd64.zip
curl -fsSLO https://releases.hashicorp.com/terraform/1.14.8/terraform_1.14.8_SHA256SUMS
grep ' terraform_1.14.8_linux_amd64.zip$' terraform_1.14.8_SHA256SUMS | sha256sum -c -
CMD
echo "$TF_SHA  terraform_${TF_VER}_linux_amd64.zip" | sha256sum -c --quiet - && tf_ok=1 || tf_ok=0
# Gate, before the archive is unpacked or run: terraform must be the pinned
# build and the one HashiCorp lists. run prints each line on its own, so the
# transcript reads the same with the block split here.
{ [ "$tf_ok" = 1 ] && grep " terraform_${TF_VER}_linux_amd64.zip\$" "terraform_${TF_VER}_SHA256SUMS" | sha256sum -c - >/dev/null 2>&1; } \
  || { rm -f bin/terraform "terraform_${TF_VER}_linux_amd64.zip"; echo "terraform does not match its pinned and published SHA-256; stopping" >&2; exit 1; }
run <<'CMD'
unzip -q -o terraform_1.14.8_linux_amd64.zip -d bin
terraform version | head -1
CMD
check 'terraform matches the checksum pinned in this script' '[ "$tf_ok" = 1 ]'
run <<'CMD'
kubectl version --client | head -1
helm version --short
jq --version
git --version
gpg --version | head -1
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
CMD

#############################################################################
echo '## part 1: actions-runner-controller on kind, with no GitHub credential'

echo '## step 1: seven namespaces, each labelled restricted before anything runs in it'
cat > namespaces.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-controller
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-runners-trusted
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-runners-fork
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-victim
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
crds_ours=1
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o name | grep p18-09 | sort
CMD

echo '## step 2: the two charts, pulled by version and checked against the pinned digest'
run <<'CMD'
chart_pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller "$ARC_VER" "$ARC_CTL_CHART_DIGEST"
chart_pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set "$ARC_VER" "$ARC_RS_CHART_DIGEST"
CMD
check 'both ARC charts match their pinned digests' '[ -e "$work/.ok-gha-runner-scale-set-controller-0.15.1" ] && [ -e "$work/.ok-gha-runner-scale-set-0.15.1" ]'
[ -e "$work/.ok-gha-runner-scale-set-controller-0.15.1" ] && [ -e "$work/.ok-gha-runner-scale-set-0.15.1" ] \
  || { echo "an ARC chart does not match its pinned digest; stopping" >&2; exit 1; }

echo '## step 3: the chart sets no security context of its own, so the values carry the baseline'
run <<'CMD'
helm show values charts/gha-runner-scale-set-controller-0.15.1.tgz | grep -E '^(podSecurityContext|securityContext|resources):'
CMD
cat > ctl-values.yaml <<EOF
image:
  tag: "$ARC_CTL_IMAGE_TAG"
flags:
  logLevel: "info"
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  seccompProfile:
    type: RuntimeDefault
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
resources:
  requests: {cpu: 50m, memory: 64Mi}
  limits: {memory: 256Mi}
EOF
run <<'CMD'
helm install arc charts/gha-runner-scale-set-controller-0.15.1.tgz -n p18-09-controller -f ctl-values.yaml --wait --timeout 5m | head -3
kubectl -n p18-09-controller get pods
CMD
check 'the controller is Running under restricted' 'kubectl -n p18-09-controller get pods --no-headers | grep -q "1/1 *Running"'

echo '## step 4: what the controller runs as, and the scale-set CRDs it brought'
run <<'CMD'
kubectl -n p18-09-controller get pod -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
kubectl -n p18-09-controller get pod -o jsonpath='{.items[0].spec.securityContext}{"\n"}{.items[0].spec.containers[0].securityContext}{"\n"}'
kubectl get crd -o name | grep actions.github.com
kubectl get clusterrole arc-gha-rs-controller -o json | jq -r '.rules[] | select(.apiGroups[0] != "actions.github.com") | "\(.apiGroups | join(",") | if . == "" then "core" else . end): \(.resources | join(",")): \(.verbs | join(","))"'
CMD

echo '## step 5: render a scale set three ways, and the Roles the chart creates'
T=p18-09-runners-trusted
F=p18-09-runners-fork
cat > dind-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: dind
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
containerMode:
  type: dind
template:
  spec:
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
cat > trusted-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: trusted
runnerGroup: trusted
minRunners: 0
maxRunners: 3
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
containerMode:
  type: kubernetes
  kubernetesModeWorkVolumeClaim:
    accessModes: ["ReadWriteOnce"]
    storageClassName: standard
    resources:
      requests:
        storage: 1Gi
template:
  spec:
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      fsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
cat > fork-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: untrusted
runnerGroup: untrusted
minRunners: 0
maxRunners: 2
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
template:
  spec:
    automountServiceAccountToken: false
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
RS=charts/gha-runner-scale-set-0.15.1.tgz
# The chart gives each Role a finalizer that only a running scale set removes, so
# the lab applies the Roles without it.
#   apply_roles RELEASE NAMESPACE VALUES TEMPLATE...
apply_roles() {
  local rel=$1 ns=$2 vals=$3 args=() t
  shift 3
  for t in "$@"; do args+=(--show-only "templates/$t.yaml"); done
  helm template "$rel" "$RS" -n "$ns" -f "$vals" "${args[@]}" \
    | sed '/^  finalizers:$/,/cleanup-protection/d' | kubectl apply -f -
}
# The AutoscalingRunnerSet's pod template, as a Pod a restricted namespace can judge.
asrs_pod() {
  helm template "$1" "$RS" -n "$2" -f "$3" --show-only templates/autoscalingrunnerset.yaml > "$1-asrs.yaml"
  kubectl create --dry-run=server -f "$1-asrs.yaml" -o json | jq --arg n "$4" --arg ns "$2" \
    '{apiVersion:"v1",kind:"Pod",metadata:{name:$n,namespace:$ns,labels:{"actions-ephemeral-runner":"True"}},spec:.spec.template.spec}'
}
run <<'CMD'
apply_roles trusted $T trusted-values.yaml kube_mode_serviceaccount kube_mode_role kube_mode_role_binding
apply_roles untrusted $F fork-values.yaml no_permission_serviceaccount
apply_roles dind $T dind-values.yaml no_permission_serviceaccount
asrs_pod dind $T dind-values.yaml tmpl-dind > tmpl-dind.json; jq -r '.spec | (.initContainers[] | select(.name=="dind") | "dind sidecar: image \(.image), privileged \(.securityContext.privileged)"), ("runner container: " + .containers[0].name)' tmpl-dind.json
asrs_pod trusted $T trusted-values.yaml tmpl-trusted > tmpl-trusted.json; jq -r '.spec | "kubernetes mode: serviceAccount \(.serviceAccountName), work volume \(.volumes[0] | keys | join(","))"' tmpl-trusted.json
asrs_pod untrusted $F fork-values.yaml tmpl-fork > tmpl-fork.json; jq -r '.spec | "fork set: serviceAccount \(.serviceAccountName), automountServiceAccountToken \(.automountServiceAccountToken)"' tmpl-fork.json
CMD

echo '## step 6: deliberate, the Docker-in-Docker template server dry-run into a restricted namespace'
run <<'CMD'
kubectl apply --dry-run=server -f tmpl-dind.json
CMD
check 'restricted refuses the Docker-in-Docker pod template' 'grep -q "privileged" "$LAST"'

echo '## step 7: deliberate, the docker.sock pattern, a Pod that mounts the host socket'
cat > dockersock.yaml <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: dockersock
  namespace: p18-09-runners-trusted
  labels:
    actions-ephemeral-runner: "True"
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: runner
      image: $RUNNER_IMAGE
      command: ["/home/runner/run.sh"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 500m, memory: 1Gi}
        limits: {memory: 2Gi}
      volumeMounts:
        - name: docker-sock
          mountPath: /var/run/docker.sock
  volumes:
    - name: docker-sock
      hostPath:
        path: /var/run/docker.sock
        type: Socket
EOF
run <<'CMD'
kubectl apply --dry-run=server -f dockersock.yaml
CMD
check 'restricted refuses the hostPath docker.sock pod' 'grep -q "hostPath" "$LAST"'

echo '## step 8: the Kubernetes-mode template and the fork template, server dry-run, are admitted'
run <<'CMD'
kubectl apply --dry-run=server -f tmpl-trusted.json
kubectl apply --dry-run=server -f tmpl-fork.json
CMD
check 'restricted admits the hardened Kubernetes-mode and fork templates' '[ "$(kubectl apply --dry-run=server -f tmpl-trusted.json 2>&1 | grep -c "created (server dry run)")" = 1 ] && [ "$(kubectl apply --dry-run=server -f tmpl-fork.json 2>&1 | grep -c "created (server dry run)")" = 1 ]'

echo '## step 9: what each runner ServiceAccount can do, asked of the API server'
run <<'CMD'
kubectl -n $T get role trusted-gha-rs-kube-mode -o json | jq -r '.rules[] | "\(.resources | join(",")): \(.verbs | join(","))"'
kubectl auth can-i create pods -n $T --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
kubectl auth can-i get secrets -n $T --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
kubectl auth can-i create pods -n p18-09-victim --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
kubectl auth can-i create pods -n $F --as=system:serviceaccount:$F:untrusted-gha-rs-no-permission
kubectl auth can-i get secrets -n $F --as=system:serviceaccount:$F:untrusted-gha-rs-no-permission
CMD

echo '## step 10: a stand-in runner Pod, the runner image under the baseline with its command replaced'
for ns in $T $F; do
  cat >> standin.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: standin
  namespace: $ns
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: standin
  namespace: $ns
  labels:
    actions-ephemeral-runner: "True"
spec:
  serviceAccountName: standin
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    fsGroup: 1001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: runner
      image: $RUNNER_IMAGE
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - name: work
          mountPath: /home/runner/_work
        - name: diag
          mountPath: /home/runner/_diag
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: work
      emptyDir: {}
    - name: diag
      emptyDir: {}
    - name: tmp
      emptyDir: {}
---
EOF
done
run <<'CMD'
kubectl apply -f standin.yaml
kubectl -n $T wait --for=condition=Ready pod/standin --timeout=300s
kubectl -n $F wait --for=condition=Ready pod/standin --timeout=300s
kubectl -n $T exec standin -- id
kubectl -n $T exec standin -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1 | head -1'
kubectl -n $T exec standin -- sh -c 'touch "$HOME/_work/probe" && echo "wrote a file under _work"'
kubectl -n $T exec standin -- sh -c 'touch "$HOME/probe" 2>&1; echo "exit=$?"'
kubectl -n $T exec standin -- sh -c '"$HOME/bin/Runner.Listener" --version 2>&1 | grep -E "^[0-9]+[.][0-9]+[.][0-9]+$"'
CMD
check 'the stand-in runs under restricted with a read-only root' 'kubectl -n $T get pod standin --no-headers | grep -q "1/1 *Running"'

# Wait until the victim Service has a ready endpoint, then a moment for kube-proxy.
until_endpoints() {
  local i
  for i in $(seq 1 30); do
    kubectl -n p18-09-victim get endpointslices -l kubernetes.io/service-name=victim -o jsonpath='{.items[0].endpoints[0].addresses[0]}' 2>/dev/null | grep -q . && break
    sleep 2
  done
  sleep 3
  echo "victim Service has an endpoint"
}

echo '## step 11: a victim in another namespace, and what the runner can reach before any policy'
cat > victim.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: victim
  namespace: p18-09-victim
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: victim
  namespace: p18-09-victim
  labels:
    app: victim
spec:
  serviceAccountName: victim
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: httpd
      image: $BUSYBOX_IMAGE
      command: ["sh", "-c", "echo victim > /www/index.html && exec httpd -f -p 8080 -h /www"]
      ports:
        - containerPort: 8080
      readinessProbe:
        httpGet:
          port: 8080
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: www
          mountPath: /www
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: www
      emptyDir: {}
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: victim
  namespace: p18-09-victim
spec:
  selector:
    app: victim
  ports:
    - port: 8080
      targetPort: 8080
EOF
run <<'CMD'
kubectl apply -f victim.yaml
kubectl -n p18-09-victim wait --for=condition=Ready pod/victim --timeout=120s
until_endpoints
kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null -w 'victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/
kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null -w 'API server http=%{http_code}\n' https://kubernetes.default.svc/version
kubectl -n $T exec standin -- curl -sS -m 10 -o /dev/null -w 'api.github.com http=%{http_code}\n' https://api.github.com/zen
CMD
check 'before the policy the stand-in reaches the victim and the API server' 'kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null http://victim.p18-09-victim.svc.cluster.local:8080/ && kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null https://kubernetes.default.svc/version'

echo '## step 12: the NetworkPolicy for runner Pods, default deny and then the allows a runner needs'
for ns in $T $F; do
  cat >> netpol.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: runner-egress
  namespace: $ns
spec:
  podSelector:
    matchLabels:
      actions-ephemeral-runner: "True"
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
      ports:
        - protocol: TCP
          port: 443
---
EOF
done
run <<'CMD'
kubectl apply -f netpol.yaml
CMD
sleep 10

echo '## step 13: the same three requests after the policy, and DNS, which the policy still allows'
run <<'CMD'
kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null -w 'victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/; echo "exit=$?"
kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null -w 'API server http=%{http_code}\n' https://kubernetes.default.svc/version; echo "exit=$?"
kubectl -n $T exec standin -- curl -sS -m 10 -o /dev/null -w 'api.github.com http=%{http_code}\n' https://api.github.com/zen; echo "exit=$?"
kubectl -n $T exec standin -- getent hosts victim.p18-09-victim.svc.cluster.local | awk '{print "DNS resolves", $2}'
CMD
check 'after the policy the victim and the API server are unreachable' '! kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null http://victim.p18-09-victim.svc.cluster.local:8080/ && ! kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null https://kubernetes.default.svc/version'
check 'after the policy the runner can still reach api.github.com' 'kubectl -n $T exec standin -- curl -sS -m 10 -o /dev/null https://api.github.com/zen'

echo '## step 14: two trust levels, side by side: the fork set has no cluster role and no token, and the same policy'
run <<'CMD'
for f in trusted untrusted; do grep -E '^  (runnerGroup|runnerScaleSetName):' $f-asrs.yaml | tr -s ' \n' ' '; echo; done
for f in trusted fork; do jq -r '"\(.metadata.namespace): serviceAccount \(.spec.serviceAccountName), automountServiceAccountToken \(.spec.automountServiceAccountToken)"' tmpl-$f.json; done
kubectl -n $F exec standin -- curl -sS -m 5 -o /dev/null -w 'fork runner to victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/; echo "exit=$?"
kubectl -n $F exec standin -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1 | head -1'
CMD
tick

#############################################################################
echo '## part 2: an org Actions policy and two rulesets as code, against a local stand-in for the GitHub API'

# The stand-in answers the few calls the provider makes and writes every request
# it receives, with its body, to a log. It does not model GitHub.
cat > mock_github.py <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

LOG = sys.argv[2]
STORE = {}
NEXT_ID = [100]

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj=None):
        body = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            return json.loads(raw) if raw else None
        except ValueError:
            return None

    def _path(self):
        p = self.path.split("?")[0]
        if p.startswith("/api/v3"):
            p = p[len("/api/v3"):]
        return p.rstrip("/")

    def _log(self, body):
        with open(LOG, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self._path(), "body": body}, sort_keys=True) + "\n")

    def do_GET(self):
        p = self._path()
        self._log(None)
        if p in STORE:
            return self._send(200, STORE[p])
        if p == "/orgs/example-org":
            return self._send(200, {"login": "example-org", "id": 1, "type": "Organization"})
        if p == "/repos/example-org/example-repo":
            return self._send(200, {"id": 42, "name": "example-repo", "full_name": "example-org/example-repo", "node_id": "R_example"})
        self._send(404, {"message": "Not Found"})

    def do_PUT(self):
        body = self._body()
        self._log(body)
        STORE[self._path()] = body if body is not None else {}
        self._send(204)

    def do_POST(self):
        body = self._body()
        self._log(body)
        p = self._path()
        if p.endswith("/rulesets"):
            NEXT_ID[0] += 1
            stored = dict(body)
            stored["id"] = NEXT_ID[0]
            STORE[p + "/" + str(NEXT_ID[0])] = stored
            return self._send(201, stored)
        self._send(404, {"message": "Not Found"})

    def do_DELETE(self):
        self._log(None)
        STORE.pop(self._path(), None)
        self._send(204)

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 -I mock_github.py 8099 requests.jsonl &
MOCK_PID=$!
sleep 1

mkdir -p tf && cd tf
cat > main.tf <<'HCL'
terraform {
  required_providers {
    github = {
      source  = "integrations/github"
      version = "6.13.0"
    }
  }
}

variable "sha_pinning_required" {
  type    = bool
  default = true
}

variable "release_app_id" {
  type        = number
  default     = 1
  description = "Placeholder for the numeric ID of the release GitHub App."
}

# A throwaway token and a local base URL: this plan and apply never reach GitHub.
provider "github" {
  owner    = "example-org"
  token    = "not-a-real-token"
  base_url = "http://127.0.0.1:8099/"
}

resource "github_actions_organization_permissions" "policy" {
  enabled_repositories = "all"
  allowed_actions      = "selected"
  sha_pinning_required = var.sha_pinning_required

  allowed_actions_config {
    github_owned_allowed = true
    verified_allowed     = false
    patterns_allowed     = ["step-security/harden-runner@*"]
  }
}

resource "github_actions_organization_workflow_permissions" "token" {
  organization_slug                = "example-org"
  default_workflow_permissions     = "read"
  can_approve_pull_request_reviews = false
}

resource "github_repository_ruleset" "main" {
  name        = "protect main"
  repository  = "example-repo"
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  bypass_actors {
    actor_id    = 5 # the repository admin role
    actor_type  = "RepositoryRole"
    bypass_mode = "pull_request"
  }

  rules {
    deletion            = true
    non_fast_forward    = true
    required_signatures = true

    pull_request {
      required_approving_review_count = 1
      require_code_owner_review       = true
      dismiss_stale_reviews_on_push   = true
    }

    required_status_checks {
      strict_required_status_checks_policy = true
      required_check {
        context = "pipeline / sign"
      }
    }
  }
}

resource "github_repository_ruleset" "release_tags" {
  name        = "protect release tags"
  repository  = "example-repo"
  target      = "tag"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["refs/tags/v*"]
      exclude = []
    }
  }

  bypass_actors {
    actor_id    = var.release_app_id
    actor_type  = "Integration"
    bypass_mode = "always"
  }

  rules {
    creation            = true
    update              = true
    deletion            = true
    non_fast_forward    = true
    required_signatures = true
  }
}
HCL

# A policy gate on the plan. It fails closed: no plan, no resources, no pass.
cat > policy-gate.sh <<'SH'
#!/usr/bin/env bash
# usage: policy-gate.sh PLAN.json
plan=$1 rc=0
jq -e '[.resource_changes[]?] | length > 0' "$plan" >/dev/null 2>&1 || { echo "gate: plan unreadable or empty"; exit 2; }
gate() {
  if jq -e "$2" "$plan" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; rc=1; fi
}
gate 'org requires actions pinned to a full commit SHA' \
  '[.resource_changes[] | select(.type=="github_actions_organization_permissions") | .change.after.sha_pinning_required] | length == 1 and all(. == true)'
gate 'org default token is read-only and cannot approve PRs' \
  '[.resource_changes[] | select(.type=="github_actions_organization_workflow_permissions") | .change.after] | length == 1 and all(.default_workflow_permissions == "read" and .can_approve_pull_request_reviews == false)'
gate 'the branch ruleset is active, signed and reviewed' \
  '[.resource_changes[] | select(.type=="github_repository_ruleset" and .change.after.target=="branch") | .change.after] | length >= 1 and all(.enforcement == "active" and .rules[0].required_signatures == true and .rules[0].pull_request[0].required_approving_review_count >= 1 and (.rules[0].required_status_checks[0].required_check | length) >= 1)'
gate 'the tag ruleset blocks creation, update, deletion and force pushes' \
  '[.resource_changes[] | select(.type=="github_repository_ruleset" and .change.after.target=="tag") | .change.after.rules[0]] | length >= 1 and all(.creation and .update and .deletion and .non_fast_forward)'
exit $rc
SH
chmod +x policy-gate.sh

echo '## step 15: init pins the provider, validate reads its schema'
run <<'CMD'
terraform init -no-color 2>&1 | grep -E 'Installing|Installed|successfully'
terraform validate -no-color
CMD
check 'terraform validate accepts the configuration' 'terraform validate -no-color'

echo '## step 16: deliberate, a misspelled argument, caught by validate before any request'
sed 's/required_signatures = true$/required_signature = true/' main.tf > bad.tf.txt
mkdir -p bad && cp bad.tf.txt bad/main.tf && cp .terraform.lock.hcl bad/ 2>/dev/null
run <<'CMD'
(cd bad && terraform init -no-color >/dev/null 2>&1; terraform validate -no-color | head -8)
CMD
check 'validate rejects the misspelled argument' 'grep -q "Unsupported argument" "$LAST"'

echo '## step 17: plan, then the policy gate reads the plan'
run <<'CMD'
terraform plan -no-color -out=tfplan | grep -E '^  # |^Plan:'
terraform show -json tfplan > plan.json
./policy-gate.sh plan.json; echo "gate exit=$?"
CMD
check 'the gate passes the good plan' '[ "$(./policy-gate.sh plan.json | grep -c "^PASS")" = 4 ]'

echo '## step 18: deliberate, a plan that turns SHA pinning off, refused by the gate'
run <<'CMD'
terraform plan -no-color -var sha_pinning_required=false -out=tfplan-bad | grep -E '^Plan:'
terraform show -json tfplan-bad > plan-bad.json
./policy-gate.sh plan-bad.json; echo "gate exit=$?"
CMD
check 'the gate refuses the plan without SHA pinning' '! ./policy-gate.sh plan-bad.json'

echo '## step 19: apply the good plan to the stand-in, then read what the provider sent'
: > ../requests.jsonl
run <<'CMD'
terraform apply -no-color tfplan | grep -E 'Creation complete|Apply complete'
jq -c 'select(.method != "GET") | {method, path}' ../requests.jsonl
jq -c 'select(.method == "PUT" and .path == "/orgs/example-org/actions/permissions") | .body' ../requests.jsonl
jq -c 'select(.method == "PUT" and .path == "/orgs/example-org/actions/permissions/workflow") | .body' ../requests.jsonl
jq -c 'select(.method == "POST" and .body.target == "branch") | {name: .body.name, target: .body.target, enforcement: .body.enforcement, bypass_actors: .body.bypass_actors, include: .body.conditions.ref_name.include, rules: [.body.rules[].type]}' ../requests.jsonl
jq -c 'select(.method == "POST" and .body.target == "tag") | {name: .body.name, target: .body.target, bypass_actors: .body.bypass_actors, include: .body.conditions.ref_name.include, rules: [.body.rules[].type]}' ../requests.jsonl
CMD
check 'the provider sent sha_pinning_required true and required_signatures on both rulesets' 'jq -e "select(.method == \"PUT\" and .path == \"/orgs/example-org/actions/permissions\") | .body.sha_pinning_required == true" ../requests.jsonl && [ "$(jq -c "select(.method == \"POST\") | .body.rules[].type" ../requests.jsonl | grep -c required_signatures)" = 2 ]'
cd "$work"
kill "$MOCK_PID" 2>/dev/null; MOCK_PID=''
tick

#############################################################################
echo '## part 3: signed commits, and Argo CD refusing to sync one that is not'

echo '## step 20: two throwaway GnuPG keys, one the project will trust and one it will not'
run <<'CMD'
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p18-09 lab signer' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p18-09 lab other' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --list-keys --keyid-format long --with-colons 2>/dev/null | awk -F: '/^pub/ {k=$5} /^uid/ {print k, $10}'
CMD
SIGNER=$(gpg --list-keys --with-colons 'p18-09 lab signer' | awk -F: '/^pub/ {print $5}')
OTHER=$(gpg --list-keys --with-colons 'p18-09 lab other' | awk -F: '/^pub/ {print $5}')
check 'both keys exist' '[ -n "$SIGNER" ] && [ -n "$OTHER" ] && [ "$SIGNER" != "$OTHER" ]'

echo '## step 21: a repository with a signed commit, an unsigned one and one signed by the other key'
mkdir -p repo/app && cd repo || exit 1
git init -q -b main .
git config user.name lab
git config user.email lab
git config gpg.program gpg
git config user.signingkey "$SIGNER"
cat > app/configmap.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: release
data:
  version: "v1"
YAML
git add app && git commit -q -S -m 'release v1' && C1=$(git rev-parse HEAD)
sed -i 's/"v1"/"v2"/' app/configmap.yaml
git commit -q -a --no-gpg-sign -m 'release v2' && C2=$(git rev-parse HEAD)
sed -i 's/"v2"/"v3"/' app/configmap.yaml
git -c user.signingkey="$OTHER" commit -q -a -S -m 'release v3' && C3=$(git rev-parse HEAD)
run <<'CMD'
git log --format='%h %G? %GK %s'
git verify-commit "$C1" 2>&1 | grep -E 'Good signature|BAD' | sed 's/^gpg: //'
git verify-commit "$C2"; echo "exit=$?"
CMD
check 'the first commit verifies and the second has no signature' 'git verify-commit "$C1" && ! git verify-commit "$C2"'
cd "$work"

echo '## step 22: serve the repository over smart HTTP from this machine, and reach it from the cluster through a Service'
# A short server that hands every request to git http-backend, read-only. Argo CD
# lists refs with its own Git library, which does not speak the plain-file HTTP
# protocol, so the repository needs a real Git server. The lab pushes to the bare
# repository directly and the server never receives a push.
cat > git_http.py <<'PY'
import os, subprocess, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = sys.argv[2]

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _serve(self):
        path, _, query = self.path.partition("?")
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "GIT_PROJECT_ROOT": ROOT,
            "GIT_HTTP_EXPORT_ALL": "1",
            "REQUEST_METHOD": self.command,
            "PATH_INFO": path,
            "QUERY_STRING": query,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": str(len(body)),
            "REMOTE_ADDR": self.client_address[0],
            "GIT_CONFIG_NOSYSTEM": "1",
            "HOME": ROOT,
        }
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, sep, payload = out.partition(b"\r\n\r\n")
        if not sep:
            head, sep, payload = out.partition(b"\n\n")
        code, reason, headers = 200, "OK", []
        for line in head.decode("latin-1").splitlines():
            k, _, v = line.partition(":")
            if k.lower() == "status":
                code = int(v.split()[0])
                reason = " ".join(v.split()[1:]) or "OK"
            elif k:
                headers.append((k, v.strip()))
        self.send_response(code, reason)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = _serve
    do_POST = _serve

ThreadingHTTPServer(("0.0.0.0", int(sys.argv[1])), H).serve_forever()
PY
mkdir -p srv
git clone -q --bare repo srv/repo.git
# The served repository starts at the first commit only.
git -C srv/repo.git update-ref refs/heads/main "$C1"
python3 -I git_http.py 8000 "$work/srv" &
GIT_PID=$!
sleep 1
# Pods reach this machine through the gateway of the Docker network kind created.
GW=$(docker network inspect kind | jq -r '.[0].IPAM.Config[] | select(.Gateway | test("^[0-9.]+$")) | .Gateway' | head -1)
cat > git-service.yaml <<YAML
apiVersion: v1
kind: Service
metadata:
  name: git
  namespace: p18-09-git
spec:
  ports:
    - port: 8000
      targetPort: 8000
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: git
  namespace: p18-09-git
  labels:
    kubernetes.io/service-name: git
addressType: IPv4
ports:
  - port: 8000
    protocol: TCP
endpoints:
  - addresses: ["$GW"]
YAML
run <<'CMD'
git ls-remote http://127.0.0.1:8000/repo.git
kubectl apply -f git-service.yaml
CMD
check 'the repository is served and the Service exists' 'git ls-remote http://127.0.0.1:8000/repo.git | grep -q refs/heads/main && kubectl -n p18-09-git get svc git'

echo '## step 23: install Argo CD 3.5.6 with both public keys in its keyring'
{
  echo 'configs:'
  echo '  gpg:'
  echo '    keys:'
  for id in "$SIGNER" "$OTHER"; do
    echo "      $id: |"
    gpg --armor --export "$id" | sed 's/^/        /'
  done
} > keys-values.yaml
cat > argo-values.yaml <<EOF
global:
  image:
    tag: "$ARGO_IMAGE_TAG"
configs:
  cm:
    admin.enabled: false
dex:
  enabled: false
notifications:
  enabled: false
applicationSet:
  replicas: 0
server:
  replicas: 0
repoServer:
  automountServiceAccountToken: false
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: "$REDIS_IMAGE_TAG"
EOF
run <<'CMD'
chart_pull oci://ghcr.io/argoproj/argo-helm/argo-cd "$ARGO_CHART" "$ARGO_CHART_DIGEST"
helm install argocd charts/argo-cd-10.11.6.tgz -n p18-09-argocd -f argo-values.yaml -f keys-values.yaml --wait --timeout 8m | head -3
kubectl -n p18-09-argocd get pods
kubectl -n p18-09-argocd get cm argocd-gpg-keys-cm -o json | jq -r '.data | keys[]'
CMD
check 'Argo CD is installed and its keyring lists both keys' '[ -e "$work/.ok-argo-cd-10.11.6" ] && [ "$(kubectl -n p18-09-argocd get cm argocd-gpg-keys-cm -o json | jq -r ".data | keys | length")" = 2 ] && kubectl -n p18-09-argocd get pods --no-headers | grep -q "argocd-repo-server.*1/1 *Running"'

echo '## step 24: a project that trusts one key in head mode, and an application on the repository'
cat > argo-app.yaml <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p18-09
  namespace: p18-09-argocd
spec:
  description: Lab project, commits must be signed by one key
  sourceRepos:
    - "http://git.p18-09-git.svc.cluster.local:8000/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p18-09-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ConfigMap
  sourceIntegrity:
    git:
      policies:
        - repos:
            - url: "http://git.p18-09-git.svc.cluster.local:8000/*"
          gpg:
            mode: head
            keys:
              - "$SIGNER"
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: p18-09-app
  namespace: p18-09-argocd
spec:
  project: p18-09
  source:
    repoURL: $GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: p18-09-app
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-09-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: same-namespace-only
  namespace: p18-09-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {}
EOF

APP='kubectl -n p18-09-argocd get application p18-09-app -o json'
# Ask Argo CD to compare the repository again and wait until its status names the
# given commit, whether the comparison passed or was refused.
#   look COMMIT
look() {
  local i
  kubectl -n p18-09-argocd annotate application p18-09-app argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 30); do
    if $APP | jq -e --arg c "$1" '(.status.sync.revision // "") == $c' >/dev/null 2>&1; then
      echo "compared after about $((i * 3)) s"; return 0
    fi
    sleep 3
  done
  echo "not compared in 90 s"
  return 1
}
# Start a sync the way `argocd app sync` does, by setting the operation, and wait
# for it to finish.
sync_now() {
  local t0 i ph
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n p18-09-argocd patch application p18-09-app --type merge -p '{"operation":{"sync":{}}}' >/dev/null
  for i in $(seq 1 30); do
    ph=$($APP | jq -r --arg t "$t0" 'if (.status.operationState.startedAt // "") >= $t then .status.operationState.phase else "" end')
    case "$ph" in Succeeded|Failed|Error) break ;; esac
    sleep 3
  done
  $APP | jq -c '.status.operationState | {phase, message}'
}
show() {
  $APP | jq -c '{sync: .status.sync.status, health: .status.health.status, revision: (.status.sync.revision // "none")[0:7], conditions: [.status.conditions[]? | {type, message}]}'
  echo "ConfigMap release version: $(kubectl -n p18-09-app get cm release -o jsonpath='{.data.version}' 2>/dev/null || echo none)"
}

run <<'CMD'
kubectl apply -f argo-app.yaml
CMD

echo '## step 25: the first commit is signed by the trusted key, so the sync is allowed'
run <<'CMD'
look "$C1"
show
sync_now
show
CMD
check 'the commit signed by the trusted key synced and the ConfigMap says v1' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v1 ]'

echo '## step 26: deliberate, the second commit is unsigned. Argo CD refuses to compare it and the sync fails'
(cd repo && git push -q ../srv/repo.git "$C2":refs/heads/main 2>&1 | tail -1)
run <<'CMD'
look "$C2"
show
sync_now
show
CMD
check 'the unsigned commit did not sync and the ConfigMap still says v1' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v1 ] && $APP | jq -e "(.status.conditions // []) | length > 0"'

echo '## step 27: deliberate, the third commit is signed by a key that is in the keyring but not in the project policy'
(cd repo && git push -q ../srv/repo.git "$C3":refs/heads/main 2>&1 | tail -1)
run <<'CMD'
look "$C3"
show
sync_now
show
CMD
check 'the commit signed by the other key did not sync' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v1 ]'

echo '## step 28: a fourth commit, signed by the trusted key, syncs in head mode even on top of the two bad ones'
cd repo || exit 1
sed -i 's/"v3"/"v4"/' app/configmap.yaml
git commit -q -a -S -m 'release v4' && C4=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
cd "$work"
run <<'CMD'
look "$C4"
show
sync_now
show
CMD
check 'the signed head syncs in head mode and the ConfigMap says v4' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v4 ]'

echo '## step 29: strict mode verifies every ancestor, so the same project now refuses a signed head over an unsigned commit'
cd repo || exit 1
sed -i 's/"v4"/"v5"/' app/configmap.yaml
git commit -q -a -S -m 'release v5' && C5=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
cd "$work"
run <<'CMD'
kubectl -n p18-09-argocd patch appproject p18-09 --type merge -p '{"spec":{"sourceIntegrity":{"git":{"policies":[{"repos":[{"url":"http://git.p18-09-git.svc.cluster.local:8000/*"}],"gpg":{"mode":"strict","keys":["'"$SIGNER"'"]}}]}}}}'
look "$C5"
show
sync_now
show
CMD
check 'strict mode refused the signed head, the ConfigMap still says v4' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v4 ]'

echo '## step 30: a signed seal commit says the earlier history was reviewed, and strict mode stops looking behind it'
cd repo || exit 1
git commit -q --allow-empty -S --signoff --trailer='Argocd-gpg-seal: lab review of commits v2 and v3' -m 'seal: history up to v5 reviewed' && C6=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
git log --format='%h %G? %s' -3
cd "$work"
run <<'CMD'
look "$C6"
show
sync_now
show
CMD
check 'after the seal commit strict mode syncs and the ConfigMap says v5' '[ "$(kubectl -n p18-09-app get cm release -o jsonpath="{.data.version}")" = v5 ]'
tick

#############################################################################
echo '## step 31: cleanup: everything this run created'
run <<'CMD'
kubectl -n p18-09-argocd delete application p18-09-app --wait=false
helm uninstall argocd -n p18-09-argocd --wait --timeout 3m
helm uninstall arc -n p18-09-controller --wait --timeout 3m
kubectl delete ns p18-09-controller p18-09-runners-trusted p18-09-runners-fork p18-09-victim p18-09-git p18-09-argocd p18-09-app --wait=false
kubectl get crd -o name | grep -E 'argoproj\.io|actions\.github\.com' | xargs kubectl delete --wait=false
CMD
run <<'CMD'
wait_gone
echo "argoproj and actions.github.com CRDs left: $(kubectl get crd -o name | grep -cE 'argoproj\.io|actions\.github\.com')"
echo "ClusterRoles left from the two charts: $(kubectl get clusterrole -o name | grep -cE 'argocd|arc-gha')"
CMD
crds_ours=0
tick

if [ "$fails" = 0 ]; then
  echo '## lab complete: every check passed'
else
  echo "## lab complete: $fails check(s) failed"
fi
note "ARC controller, scale-set templates, runner NetworkPolicy, Terraform policy gate and Argo CD source integrity ran; $fails check(s) failed"
[ "$fails" = 0 ]
