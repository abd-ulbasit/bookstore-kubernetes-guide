#!/usr/bin/env bash
# Lab 07.04, steps 11a to 11j: an Argo CD sync that fails, read and fixed.
# Tier A (kind).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must hold no Argo CD custom resource definitions
# and no p07-04-sync namespace (the preflight refuses, exit 2, because the lab
# installs Argo CD and removes its definitions at the end). Needs git, jq,
# helm, kubectl and a local Docker engine (only for the footprint step) on a
# linux host. No cloud account and no credential is used. Nothing is downloaded
# as a binary: the chart comes from its OCI registry by version, the script
# compares the digest Helm reports with the one pinned below before it
# installs, and the images are pinned by digest.
#
# What it shows:
#   11a  a read-only Git server in a Pod, Argo CD 3.5.6, and an Application
#        with automated sync that reaches Synced
#   11b  deliberate: a commit that the restricted namespace refuses
#   11c  the retries run out, then git revert
#   11d  git revert while the failed operation is still retrying
#   11e  the same with retry.refresh: true
#   11f  deliberate: the same commit with a manual sync policy
#   11g  deliberate: two invalid manifests
#   11h  a Deployment that breaks restricted: the sync succeeds
#   11i  drift with selfHeal off and on
#   11j  footprint and cleanup
#
# It creates three namespaces, all labelled restricted: p07-04-sync-argocd,
# p07-04-sync-git and p07-04-sync-app. It also creates the Argo CD custom
# resource definitions and cluster roles, and a bare Git repository on the
# machine that runs the script. It deletes all of it. The workloads it commits
# to break the restricted level are refused at admission, so none ever runs.
#
# Deliberate failing steps are labelled "deliberate" in their step line.
set +e

# Read commands from stdin, one per line (a line ending in a backslash joins the
# next), print each exactly as it runs, then run it.
run() {
  local line cmd
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    cmd=$line
    while [[ "$cmd" == *'\' ]]; do IFS= read -r line || break; cmd=$cmd$'\n'$line; done
    printf '$ %s\n' "$cmd"
    eval "$cmd" 2>&1 </dev/null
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

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

NS_ARGO=p07-04-sync-argocd
NS_GIT=p07-04-sync-git
NS_APP=p07-04-sync-app

found=$( { kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io'
           kubectl get ns -o name 2>/dev/null | grep p07-04-sync; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Argo CD or p07-04-sync objects:" >&2
  echo "$found" >&2
  exit 2
fi

# Versions and digests, each from the publisher. Images carry the tag in a
# comment; the digest is the manifest list.
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
ARGO_IMAGE=quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335  # v3.5.6
ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
GIT_URL="git://gitd.$NS_GIT.svc.cluster.local/bookstore.git"
export ARGO_IMAGE GIT_URL

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p charts srv
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
crds_ours=0

wait_gone() {
  local i n
  for i in $(seq 1 60); do
    n=$(kubectl get ns -o name | grep -c p07-04-sync)
    [ "$n" = 0 ] && break
    sleep 3
  done
  echo "p07-04-sync namespaces left: $n"
}

cleanup() {
  if [ "$crds_ours" = 1 ]; then
    kubectl delete application,appproject -n $NS_ARGO --all --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall argocd -n $NS_ARGO >/dev/null 2>&1
    kubectl delete ns $NS_ARGO $NS_GIT $NS_APP --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete clusterrole,clusterrolebinding -l 'app.kubernetes.io/instance=argocd' --ignore-not-found >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

#############################################################################
echo '## step 11a: a Git server in a Pod, Argo CD 3.5.6, and an Application with automated sync that reaches Synced'
run <<'CMD'
git --version
helm version --short
kubectl version --client | head -1
CMD
cat > namespaces.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_ARGO
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_GIT
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_APP
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
cat > gitd.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: gitd
  namespace: $NS_GIT
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gitd
  namespace: $NS_GIT
spec:
  replicas: 1
  selector:
    matchLabels:
      app: gitd
  template:
    metadata:
      labels:
        app: gitd
    spec:
      serviceAccountName: gitd
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: gitd
          image: $ARGO_IMAGE
          command: ["git"]
          args:
            - daemon
            - --verbose
            - --export-all
            - --reuseaddr
            - --listen=0.0.0.0
            - --port=9418
            - --base-path=/srv/git
            - /srv/git
          env:
            - name: HOME
              value: /tmp
          ports:
            - name: git
              containerPort: 9418
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: repos
              mountPath: /srv/git
      volumes:
        - name: tmp
          emptyDir: {}
        - name: repos
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: gitd
  namespace: $NS_GIT
spec:
  selector:
    app: gitd
  ports:
    - name: git
      port: 9418
      targetPort: git
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS_GIT
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-repo-server
  namespace: $NS_GIT
spec:
  podSelector:
    matchLabels:
      app: gitd
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: $NS_ARGO
          podSelector:
            matchLabels:
              app.kubernetes.io/name: argocd-repo-server
      ports:
        - protocol: TCP
          port: 9418
YAML
git init -q -b main repo
git -C repo config user.name lab
git -C repo config user.email lab
mkdir -p repo/app
cat > repo/app/configmap.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: release
data:
  version: "v1"
YAML
git -C repo add app && git -C repo commit -q -m 'release v1'
git init -q --bare -b main srv/bookstore.git
# publish: push main to the bare repository and copy the whole repository into
# the Pod. The Git server never receives a push: it has no receive-pack.
publish() {
  git -C repo push -q -f ../srv/bookstore.git main:refs/heads/main || return 1
  tar -C srv -cf - bookstore.git |
    kubectl -n $NS_GIT exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/bookstore.git && tar -xf - -C /srv/git'
}
head_sha() { git -C repo rev-parse HEAD; }
crds_ours=1
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl apply -f gitd.yaml
kubectl -n p07-04-sync-git rollout status deploy/gitd --timeout=240s
publish
CMD
check 'the Git server serves the first commit' 'kubectl -n $NS_GIT exec deploy/gitd -- git --git-dir=/srv/git/bookstore.git rev-parse main | grep -q "^$(head_sha)"'
cat > argo-values.yaml <<EOF
global:
  image:
    tag: "$ARGO_IMAGE_TAG"
  networkPolicy:
    create: true
    defaultDenyIngress: true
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
controller:
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 768Mi}
repoServer:
  automountServiceAccountToken: false
  resources:
    requests: {cpu: 50m, memory: 128Mi}
    limits: {memory: 512Mi}
  copyutil:
    resources:
      requests: {cpu: 10m, memory: 32Mi}
      limits: {memory: 64Mi}
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: "$REDIS_IMAGE_TAG"
  resources:
    requests: {cpu: 20m, memory: 32Mi}
    limits: {memory: 128Mi}
redisSecretInit:
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
EOF
run <<'CMD'
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$ARGO_CHART" -d charts 2>&1 | tee pull.out | tail -2
CMD
# The digest is compared before anything is installed from the pulled file.
if ! grep -q "Digest: $ARGO_CHART_DIGEST" "$work/pull.out"; then
  echo "refusing to install: the chart pull did not report the pinned digest $ARGO_CHART_DIGEST" >&2
  rm -rf charts
  exit 2
fi
run <<'CMD'
helm install argocd charts/argo-cd-10.11.6.tgz -n p07-04-sync-argocd -f argo-values.yaml --wait --timeout 8m | head -3
kubectl -n p07-04-sync-argocd get pods
CMD
cat > argo-app.yaml <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p07-04-sync
  namespace: $NS_ARGO
spec:
  sourceRepos:
    - "git://gitd.$NS_GIT.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: $NS_APP
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - {group: "", kind: ConfigMap}
    - {group: "", kind: Pod}
    - {group: "", kind: Service}
    - {group: apps, kind: Deployment}
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: release
  namespace: $NS_ARGO
spec:
  project: p07-04-sync
  source:
    repoURL: $GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: $NS_APP
  syncPolicy:
    automated:
      prune: true
EOF
APP='kubectl -n p07-04-sync-argocd get application release -o json'
# show: the Application's sync status, health and operation state.
show() {
  $APP | jq -c '{sync: .status.sync.status, health: .status.health.status, wants: (.status.sync.revision // "none")[0:7]}'
  $APP | jq -c '.status.operationState // {} | {phase, operationRevision: ((.syncResult.revision // .operation.sync.revision // "none")[0:7]), retryCount, message}'
  echo "ConfigMap release version: $(kubectl -n p07-04-sync-app get cm release -o jsonpath='{.data.version}' 2>/dev/null || echo none)"
}
results() {
  $APP | jq -r '.status.operationState.syncResult.resources[]? | "\(.kind)/\(.name) \(.status // "-"): \(.message // "")"'
}
refresh() { kubectl -n $NS_ARGO annotate application release argocd.argoproj.io/refresh=hard --overwrite >/dev/null; }
# wait_app JQ-CONDITION [SECONDS]: refresh once, then poll the Application.
wait_app() {
  local t0=$SECONDS
  refresh
  while [ $((SECONDS - t0)) -lt "${2:-120}" ]; do
    if $APP | jq -e "$1" >/dev/null 2>&1; then echo "after $((SECONDS - t0)) s"; return 0; fi
    sleep 2
  done
  echo "condition not met in ${2:-120} s"
  return 1
}
# compared: wait until Argo CD has compared the commit now at the head.
compared() { wait_app ".status.sync.revision == \"$(head_sha)\""; }
# sync_now: start a sync the way `argocd app sync` does, and wait for it to end.
sync_now() {
  local t0 i ph op='{"operation":{"sync":{}}}'
  [ "$1" = prune ] && op='{"operation":{"sync":{"prune":true}}}'
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n $NS_ARGO patch application release --type merge -p "$op" >/dev/null
  for i in $(seq 1 40); do
    ph=$($APP | jq -r --arg t "$t0" 'if (.status.operationState.startedAt // "") >= $t then .status.operationState.phase else "" end')
    case "$ph" in Succeeded|Failed|Error) echo "sync ended: $ph"; return 0 ;; esac
    sleep 3
  done
  echo "sync still running after 120 s"
}
version() { kubectl -n $NS_APP get cm release -o jsonpath='{.data.version}' 2>/dev/null; }
phase() { $APP | jq -r '.status.operationState.phase'; }
# op_done REVISION: the condition "the operation on REVISION has Succeeded".
op_done() { echo ".status.operationState.operation.sync.revision == \"$1\" and .status.operationState.phase == \"Succeeded\""; }
# failed_events: the start and the end of each failed-sync event message.
failed_events() {
  kubectl -n $NS_ARGO get events --field-selector involvedObject.name=release,reason=OperationCompleted -o json |
    jq -r '.items[] | select(.message | contains(" failed: ")) | .message[0:72] + " [...] " + .message[-48:]'
}
synced_head() { echo ".status.sync.status == \"Synced\" and .status.sync.revision == \"$(head_sha)\""; }

run <<'CMD'
kubectl apply -f argo-app.yaml
wait_app "$(synced_head) and .status.operationState.phase == \"Succeeded\""
show
CMD
check 'automated sync applied v1' '[ "$(version)" = v1 ] && [ "$(phase)" = Succeeded ]'
tick

#############################################################################
echo '## step 11b: deliberate, a commit the restricted namespace refuses: ConfigMap v2, plus a Pod with no securityContext'
# DELIBERATE: this Pod has none of the baseline, so admission refuses it.
cat > bad-pod.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: smoke
spec:
  containers:
    - name: smoke
      image: $ARGO_IMAGE
      command: ["true"]
YAML
# bad VERSION: one commit that changes the ConfigMap and adds the refused Pod.
bad() {
  sed -i "s/version: \".*\"/version: \"$1\"/" repo/app/configmap.yaml
  cp bad-pod.yaml repo/app/smoke.yaml
  git -C repo add app && git -C repo commit -q -m "release $1 with a smoke Pod"
}
revert_head() { git -C repo revert --no-edit HEAD >/dev/null; }
bad v2
BAD1=$(head_sha); export BAD1
run <<'CMD'
git -C repo log --oneline -2
publish
wait_app '(.status.operationState.retryCount // 0) >= 1'
show
results
kubectl -n p07-04-sync-app get pods
CMD
check 'the Pod is SyncFailed, the operation is retrying, and the ConfigMap already says v2' '[ "$(version)" = v2 ] && results | grep -q "Pod/smoke SyncFailed" && [ "$(phase)" = Running ]'
tick

#############################################################################
echo '## step 11c: leave the bad commit in place until the retries run out, then git revert'
run <<'CMD'
wait_app '.status.operationState.phase == "Failed"' 400
show
$APP | jq -r '.status.operationState.message | .[0:60] + " [...] " + .[-60:]'
$APP | jq -r '.status.conditions[]? | .type + ": " + .message[0:100]'
CMD
check 'the operation ended Failed after 5 retries, with a SyncError condition' '$APP | jq -e ".status.operationState.phase == \"Failed\" and .status.operationState.retryCount == 5 and ([.status.conditions[]?.type] | index(\"SyncError\") != null)"'
revert_head
T0=$SECONDS
run <<'CMD'
git -C repo log --oneline -3
publish
wait_app "$(op_done "$(head_sha)")" 120
show
$APP | jq -c '{automated: .spec.syncPolicy.automated, conditions: [.status.conditions[]?.type]}'
CMD
echo "# seconds from the revert to the synced revert: $((SECONDS - T0))"
echo
check 'the revert was synced by automated sync, without selfHeal and without a manual sync' '[ "$(version)" = v1 ] && [ "$(phase)" = Succeeded ]'
tick

#############################################################################
echo '## step 11d: deliberate, the bad commit again, and git revert while the operation is still retrying'
bad v3
BAD2=$(head_sha); export BAD2
run <<'CMD'
publish
wait_app '(.status.operationState.retryCount // 0) >= 1'
CMD
revert_head
T0=$SECONDS
run <<'CMD'
publish
compared
show
CMD
check 'right after the revert the operation still runs the bad revision' '$APP | jq -e --arg b "$BAD2" ".status.operationState.phase == \"Running\" and .status.operationState.operation.sync.revision == \$b"'
run <<'CMD'
wait_app "$(op_done "$(head_sha)")" 400
show
failed_events
CMD
echo "# seconds from the revert to the synced revert: $((SECONDS - T0))"
echo
check 'the revert waited for the old operation to end, then synced' '[ "$(version)" = v1 ] && [ $((SECONDS - T0)) -ge 90 ]'
tick

#############################################################################
echo '## step 11e: the same failure with retry.refresh: true, so a retry takes the newest commit'
run <<'CMD'
kubectl -n p07-04-sync-argocd patch application release --type merge -p '{"spec":{"syncPolicy":{"retry":{"limit":5,"refresh":true}}}}'
CMD
bad v4
run <<'CMD'
publish
wait_app '(.status.operationState.retryCount // 0) >= 2'
show
git -C repo revert --no-edit HEAD | head -1
publish
CMD
T0=$SECONDS
run <<'CMD'
wait_app "$(synced_head) and .status.operationState.phase == \"Succeeded\"" 300
show
CMD
echo "# seconds from the revert to Succeeded: $((SECONDS - T0))"
echo
check 'the retried operation succeeded on the revert' '[ "$(version)" = v1 ] && [ "$(phase)" = Succeeded ]'
tick

#############################################################################
echo '## step 11f: deliberate, the same bad commit with a manual sync policy, then the revert'
run <<'CMD'
kubectl -n p07-04-sync-argocd patch application release --type merge -p '{"spec":{"syncPolicy":null}}'
CMD
bad v5
run <<'CMD'
publish
compared
sync_now
show
results
CMD
check 'the manual sync ended Failed at once, with no retry' '[ "$(phase)" = Failed ] && $APP | jq -e ".status.operationState.retryCount == null"'
revert_head
run <<'CMD'
publish
compared
sleep 30
show
CMD
check 'after the revert the app is OutOfSync and nothing syncs it' '[ "$(version)" = v5 ] && $APP | jq -e ".status.sync.status == \"OutOfSync\" and .status.operationState.phase == \"Failed\""'
run <<'CMD'
sync_now
show
CMD
check 'a manual sync applied the revert' '[ "$(version)" = v1 ] && [ "$(phase)" = Succeeded ]'
tick

#############################################################################
echo '## step 11g: deliberate, manifests that are invalid rather than refused by policy'
# variant NAME: commit NAME.yaml next to the ConfigMap, sync by hand, read the
# result, revert, and read what the revert alone leaves behind.
variant() {
  cp "$1.yaml" "repo/app/$1.yaml"
  git -C repo add app && git -C repo commit -q -m "add $1"
  publish
  wait_app ".status.sync.revision == \"$(head_sha)\" or ([.status.conditions[]? | select(.type == \"ComparisonError\")] | length > 0)" 60
  sync_now
  show
  results
  $APP | jq -r '.status.conditions[]? | "\(.type): \(.message)"' | cut -c1-400
  revert_head
  publish
  compared
  show
}
cat > typo.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: typo
datta:
  a: "1"
YAML
cat > badport.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: badport
spec:
  selector: {app: none}
  ports:
    - port: 70000
YAML
run <<'CMD'
variant typo
kubectl -n p07-04-sync-app get cm typo -o json | jq -c '{data}'
sync_now prune
show
results
CMD
check 'the typo synced with no data, and only a prune removed it after the revert' '! kubectl -n $NS_APP get cm typo && $APP | jq -e ".status.sync.status == \"Synced\""'
run <<'CMD'
variant badport
CMD
check 'after the revert the app is Synced and the operation state still says Failed' '$APP | jq -e ".status.sync.status == \"Synced\" and .status.operationState.phase == \"Failed\""'
tick

#############################################################################
echo '## step 11h: a Deployment that breaks restricted: the sync succeeds, and only the health shows the refusal'
cat > web.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  progressDeadlineSeconds: 30
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      containers:
        - name: web
          image: $ARGO_IMAGE
          command: ["true"]
YAML
cp web.yaml repo/app/web.yaml
git -C repo add app && git -C repo commit -q -m 'add web'
run <<'CMD'
publish
compared
sync_now
wait_app '.status.health.status == "Degraded"' 150
show
results
kubectl -n p07-04-sync-app get deploy web -o json | jq -r '.status.conditions[] | select(.type == "ReplicaFailure") | .message' | cut -c1-200
CMD
check 'the sync Succeeded and the Deployment has no Pod' '[ "$(phase)" = Succeeded ] && [ -z "$(kubectl -n $NS_APP get pods -l app=web -o name)" ]'
revert_head
run <<'CMD'
publish
compared
sync_now prune
show
kubectl -n p07-04-sync-app get deploy web 2>&1
CMD
check 'the prune removed the Deployment' '! kubectl -n $NS_APP get deploy web'
tick

#############################################################################
echo '## step 11i: drift, with automated sync: selfHeal off, then on'
run <<'CMD'
kubectl -n p07-04-sync-argocd patch application release --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true}}}}'
wait_app "$(synced_head)"
kubectl -n p07-04-sync-app patch cm release --type merge -p '{"data":{"version":"hotfix"}}'
wait_app '.status.sync.status == "OutOfSync"'
sleep 30
show
CMD
check 'without selfHeal the hand edit stays' '[ "$(version)" = hotfix ]'
run <<'CMD'
kubectl -n p07-04-sync-argocd patch application release --type merge -p '{"spec":{"syncPolicy":{"automated":{"selfHeal":true}}}}'
wait_app '.status.sync.status == "Synced"'
show
CMD
check 'with selfHeal the hand edit is reverted' '[ "$(version)" = v1 ]'
tick

#############################################################################
echo '## step 11j: footprint, then cleanup'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
cat /proc/pressure/memory
CMD
run <<'CMD'
kubectl -n p07-04-sync-argocd delete application release --wait=false
helm uninstall argocd -n p07-04-sync-argocd --wait --timeout 3m
kubectl delete ns p07-04-sync-argocd p07-04-sync-git p07-04-sync-app --wait=false
kubectl get crd -o name | grep 'argoproj\.io' | xargs kubectl delete --wait=false
CMD
run <<'CMD'
wait_gone
echo "argoproj CRDs left: $(kubectl get crd -o name | grep -c 'argoproj\.io')"
echo "ClusterRoles left from the chart: $(kubectl get clusterrole -o name | grep -c argocd)"
CMD
crds_ours=0
tick

if [ "$fails" = 0 ]; then
  echo '## lab complete: every check passed'
else
  echo "## lab complete: $fails check(s) failed"
fi
note "Argo CD failed syncs, reverts and self-heal ran; $fails check(s) failed"
[ "$fails" = 0 ]
