#!/usr/bin/env bash
# Lab 11.10, DORA steps 7a to 7l. Tier A (kind).
#
# What it shows. The four DORA metrics, read from data a platform already has.
#   1  Git alone. A small history is built here with dated commits (the dates
#      come from GIT_AUTHOR_DATE and GIT_COMMITTER_DATE) and annotated
#      deployment tags. A short script reads change lead time and deployment
#      frequency from it, and says what Git cannot see.
#   2  Argo CD. A repository served inside the cluster by `git daemon` is the
#      source of one Application. Four revisions are synced: two good, one
#      that degrades the Deployment's health, and a rollback by `git revert`.
#      The Application's status.history (revision, deployedAt) and a health
#      log sampled from its status give deployment frequency, change fail rate
#      and failed deployment recovery time, with kubectl and jq.
#   3  The four numbers in one table.
#
# What it creates. Three namespaces on a kind cluster you own, each labelled
# restricted before anything runs in it: p11-10-git (the Git server Pod),
# p11-10-argocd (Argo CD) and p11-10-app (the Application's Deployment). It also
# creates Argo CD's cluster-wide parts: its CRDs, ClusterRoles and
# ClusterRoleBindings, which cannot be namespaced. It refuses to start when
# the cluster already has Argo CD CRDs or a p11-10 namespace, checks that the
# kubectl context starts with kind-, and removes everything it made. Nothing
# reaches a cloud account. The only outbound traffic is the pull of the pinned
# chart and images.
#
# Argo CD is the project's Helm chart at a pinned version. The script pulls
# it by version and refuses to install it unless the pulled chart has the
# pinned digest. It installs with the API server, Dex, the notifications
# controller and the ApplicationSet controller switched off. What is left is
# the headless shape of Argo CD Core: the application controller, the
# repository server and Redis, each with a memory limit. The Application's
# source is `git daemon` (git:// on 9418) in a
# Pod of the Argo CD image, which already carries git, so no further image is
# pulled for it. The daemon serves read-only; the revisions are committed by
# `kubectl exec` into that Pod, to the bare repository on the Pod's own disk.
# The Pod is the lab's stand-in for a Git host. A real one needs
# authentication.
#
# kubectl, Helm, git, jq and awk come from the machine. The Helm chart is
# checked against its pinned digest; third-party images are pinned by digest.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; if eval "$2" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS_GIT=p11-10-git NS_ARGO=p11-10-argocd NS_APP=p11-10-app
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
ARGO_IMAGE='quay.io/argoproj/argocd:v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # 1.36
GIT_URL=git://git.p11-10-git.svc.cluster.local/app.git

for t in kubectl helm git jq awk; do
  command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t" >&2; exit 2; }
done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
found=$( { kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io'
           kubectl get ns -o name 2>/dev/null | grep p11-10; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Argo CD or p11-10 objects:" >&2
  echo "$found" >&2
  exit 2
fi

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p charts
export work NS_GIT NS_ARGO NS_APP
HEALTH_PID=''
crds_ours=0
cleanup() {
  [ -n "$HEALTH_PID" ] && kill "$HEALTH_PID" >/dev/null 2>&1
  if [ "$crds_ours" = 1 ]; then
    kubectl -n "$NS_ARGO" delete application --all --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall argocd -n "$NS_ARGO" >/dev/null 2>&1
    kubectl delete ns "$NS_GIT" "$NS_ARGO" "$NS_APP" --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get clusterrole,clusterrolebinding -l 'app.kubernetes.io/instance=argocd' -o name 2>/dev/null | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

#############################################################################
echo '## step 7a: a Git history with dated commits and deployment tags, built here'
# Every commit and every deployment tag gets a fixed date, so the numbers are
# the same on every run. A tag is annotated, so its date is the tagger date.
mkdir hist && cd hist || exit 1
git init -q -b main .
git config user.name lab && git config user.email lab@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
commit_at() { # commit_at 'DATE' MESSAGE
  echo "$2" >> changes.txt
  git add changes.txt
  GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1" git commit -q -m "$2"
}
deploy_at() { GIT_COMMITTER_DATE="$1" git tag -a "$2" -m "deploy $2"; }
commit_at '2026-11-02 09:00:00 +0000' 'catalog: add ISBN lookup'
commit_at '2026-11-02 15:30:00 +0000' 'catalog: validate ISBN length'
commit_at '2026-11-03 11:00:00 +0000' 'orders: reject empty carts'
deploy_at '2026-11-04 10:00:00 +0000' deploy-1
commit_at '2026-11-05 09:30:00 +0000' 'orders: add order total'
commit_at '2026-11-06 14:00:00 +0000' 'catalog: cache author list'
deploy_at '2026-11-06 16:00:00 +0000' deploy-2
commit_at '2026-11-09 10:15:00 +0000' 'orders: send confirmation'
commit_at '2026-11-09 13:45:00 +0000' 'catalog: paginate search'
commit_at '2026-11-10 09:00:00 +0000' 'orders: fix rounding'
deploy_at '2026-11-10 15:00:00 +0000' deploy-3
commit_at '2026-11-12 11:00:00 +0000' 'catalog: fix author sort'
deploy_at '2026-11-13 09:30:00 +0000' deploy-4
commit_at '2026-11-15 10:00:00 +0000' 'orders: add gift wrap'
commit_at '2026-11-15 16:00:00 +0000' 'catalog: add cover images'
run <<'CMD'
git log --format='%h %cd%d  %s' --date=format:'%m-%d %H:%M' --decorate-refs='refs/tags/*'
CMD
check 'the history has 11 commits and 4 deployment tags' '[ "$(git rev-list --count HEAD)" = 11 ] && [ "$(git tag | wc -l | tr -d " ")" = 4 ]'
cd "$work"

#############################################################################
echo '## step 7b: change lead time and deployment frequency from Git alone'
# For each deployment tag, take the commits that tag shipped (those since the
# previous tag) and subtract each commit's committer date from the tag's date.
# Commits after the last tag have not reached production, so they have no lead
# time yet.
cat > leadtime.sh <<'SH'
prev=""
git for-each-ref --sort=creatordate --format='%(refname:short) %(creatordate:unix)' 'refs/tags/deploy-*' |
while read -r tag t; do
  range=$tag; [ -n "$prev" ] && range="$prev..$tag"
  git log --format='%h %ct' "$range" | awk -v tag="$tag" -v t="$t" '{ print tag, $1, t - $2 }'
  prev=$tag
done > "$1"
sort -k3 -n "$1" | awk '{ a[NR] = $3; s += $3 }
  END { m = (NR % 2) ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2
        printf "commits shipped: %d\nchange lead time, median: %.2f h\nchange lead time, mean:   %.2f h\n", NR, m / 3600, s / NR / 3600 }'
first=$(git log --reverse --format=%ct | head -1); last=$(git log -1 --format=%ct)
days=$(( (last - first + 86399) / 86400 ))
git for-each-ref 'refs/tags/deploy-*' --format='%(refname:short)' | awk -v days="$days" '
  { n++ } END { printf "deployment frequency: %d deployments in %d days (%.1f a week)\n", n, days, n / days * 7 }'
SH
run <<'CMD'
cat leadtime.sh
(cd hist && sh ../leadtime.sh ../leads.txt | tee ../git-metrics.txt)
CMD
run <<'CMD'
cat leads.txt
CMD
check 'lead time and frequency came out of Git alone' '[ "$(wc -l < leads.txt | tr -d " ")" = 9 ]'

#############################################################################
echo '## step 7c: three namespaces at restricted, and a Git server Pod inside the cluster'
cat > ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
APISERVER_IP=$(kubectl -n default get endpointslice kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}' 2>/dev/null)
[ -n "$APISERVER_IP" ] || APISERVER_IP=$(kubectl -n default get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}' 2>/dev/null)
[ -n "$APISERVER_IP" ] || { echo "cannot find the API server address in the default namespace" >&2; exit 1; }
export APISERVER_IP
cat > git.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: git
  namespace: p11-10-git
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: git
  namespace: p11-10-git
  labels:
    app: git
spec:
  serviceAccountName: git
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: git
      image: $ARGO_IMAGE
      command: ["sh", "-c"]
      args:
        - |
          git init -q --bare -b main /srv/git/app.git
          exec git daemon --reuseaddr --export-all --base-path=/srv/git --listen=0.0.0.0 --port=9418
      env:
        - name: HOME
          value: /tmp
      ports:
        - containerPort: 9418
      readinessProbe:
        tcpSocket:
          port: 9418
        periodSeconds: 2
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: repos, mountPath: /srv/git}
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: repos, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: git
  namespace: p11-10-git
spec:
  selector:
    app: git
  ports:
    - port: 9418
      targetPort: 9418
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-git
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-repo-server
  namespace: p11-10-git
spec:
  podSelector:
    matchLabels:
      app: git
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-10-argocd
          podSelector:
            matchLabels:
              app.kubernetes.io/name: argocd-repo-server
      ports:
        - port: 9418
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
YAML
crds_ours=1
run <<'CMD'
kubectl apply -f ns.yaml
kubectl apply -f git.yaml
kubectl -n p11-10-git wait --for=condition=Ready pod/git --timeout=180s
kubectl -n p11-10-git exec git -- git --version
CMD
check 'the Git Pod is Ready' 'kubectl -n "$NS_GIT" wait --for=condition=Ready pod/git --timeout=5s'

# publish MESSAGE < manifest: commit the manifest on stdin as app/catalog.yaml in the
# bare repository, by cloning it in the Pod, committing and pushing back to its path.
publish() {
  kubectl -n "$NS_GIT" exec -i git -- sh -ec '
    rm -rf /tmp/w
    git clone -q /srv/git/app.git /tmp/w 2>/dev/null
    cd /tmp/w
    git config user.name lab; git config user.email lab@example.invalid
    mkdir -p app; cat > app/catalog.yaml
    git add -A; git commit -q -m "$1"
    git push -q origin HEAD:main 2>&1
    git rev-parse HEAD' sh "$1"
}
# manifest VERSION READY: the Bookstore catalog stand-in, at the section 1 baseline.
# READY=yes creates the file the readiness probe reads, READY=no never does.
manifest() {
  local start='touch /tmp/ready; exec sleep 3600'
  [ "$2" = no ] && start='exec sleep 3600'
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog
spec:
  replicas: 1
  progressDeadlineSeconds: 20
  selector:
    matchLabels:
      app: catalog
  template:
    metadata:
      labels:
        app: catalog
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX
          command: ["sh", "-c", "$start"]
          env:
            - name: VERSION
              value: "$1"
          readinessProbe:
            exec:
              command: ["cat", "/tmp/ready"]
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
}

#############################################################################
echo '## step 7d: Argo CD at a pinned version, kept small: controller, repository server and Redis only'
cat > argo-values.yaml <<EOF
global:
  image:
    tag: "$ARGO_IMAGE_TAG"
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
    requests: {cpu: 50m, memory: 128Mi}
    limits: {memory: 384Mi}
repoServer:
  automountServiceAccountToken: false
  resources:
    requests: {cpu: 25m, memory: 64Mi}
    limits: {memory: 256Mi}
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: "$REDIS_IMAGE_TAG"
  resources:
    requests: {cpu: 10m, memory: 16Mi}
    limits: {memory: 64Mi}
EOF
cat > argo-policy.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: same-namespace
  namespace: p11-10-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector: {}
  egress:
    - to:
        - podSelector: {}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-git-apiserver
  namespace: p11-10-argocd
spec:
  podSelector: {}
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
        - {port: 53, protocol: UDP}
        - {port: 53, protocol: TCP}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-10-git
          podSelector:
            matchLabels:
              app: git
      ports:
        - {port: 9418, protocol: TCP}
    - to:
        - ipBlock:
            cidr: $APISERVER_IP/32
      ports:
        - {port: 6443, protocol: TCP}
YAML
run <<'CMD'
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$ARGO_CHART" -d charts 2>&1 | tee pull.out | tail -2
grep -q "Digest: $ARGO_CHART_DIGEST" pull.out && echo "chart digest matches the pin" || { echo "chart digest differs from the pin, so nothing is installed"; exit 1; }
CMD
run <<'CMD'
kubectl apply -f argo-policy.yaml
helm install argocd "charts/argo-cd-$ARGO_CHART.tgz" -n p11-10-argocd -f argo-values.yaml --wait --timeout 8m | head -3
kubectl -n p11-10-argocd get pods
CMD
check 'the chart digest matched the pin' 'grep -q "Digest: $ARGO_CHART_DIGEST" pull.out'
check 'Argo CD controller, repo server and Redis are running' 'kubectl -n "$NS_ARGO" get pods --no-headers | grep -c " 1/1 *Running" | grep -qx 3'

#############################################################################
echo '## step 7e: an Application on the in-cluster repository, revision 1, and a health log'
cat > argo-app.yaml <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p11-10
  namespace: p11-10-argocd
spec:
  description: DORA lab project
  sourceRepos:
    - "git://git.p11-10-git.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p11-10-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ServiceAccount
    - group: apps
      kind: Deployment
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: catalog
  namespace: p11-10-argocd
spec:
  project: p11-10
  source:
    repoURL: $GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: p11-10-app
  syncPolicy:
    automated:
      prune: true
EOF
APP="kubectl -n $NS_ARGO get application catalog -o json"
# settle COMMIT EXPECTED: ask Argo CD to compare again (a hard refresh, so the lab
# does not wait for the 3 minute poll), wait until status.history ends at COMMIT,
# then until the health is the one expected. A rollout that should succeed is
# also waited for in the Deployment itself, so a stale Healthy cannot pass.
settle() {
  local i
  kubectl -n "$NS_ARGO" annotate application catalog argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 60); do
    $APP | jq -e --arg c "$1" '(.status.history // [])[-1].revision == $c' >/dev/null 2>&1 && break
    sleep 2
  done
  [ "$2" = Healthy ] && kubectl -n "$NS_APP" rollout status deploy/catalog --timeout=90s >/dev/null 2>&1
  for i in $(seq 1 60); do
    [ "$($APP | jq -r '.status.health.status')" = "$2" ] && break
    sleep 2
  done
  $APP | jq -c --arg c "$1" '{revision: .status.history[-1].revision[0:7], deployedAt: .status.history[-1].deployedAt, sync: .status.sync.status, health: .status.health.status, history_entries: (.status.history | length)}'
}
# A health log, the way a monitoring system would keep one: the Application's
# health, sampled every 2 seconds with the time in epoch seconds.
( while :; do
    echo "$(date -u +%s) $(kubectl -n "$NS_ARGO" get application catalog -o jsonpath='{.status.health.status}' 2>/dev/null)"
    sleep 2
  done ) > "$work/health.log" 2>/dev/null &
HEALTH_PID=$!
echo '# revision 1'
C1=$(manifest v1 yes | publish 'release v1' | tail -1)
export C1
run <<'CMD'
kubectl apply -f argo-app.yaml
kubectl -n p11-10-argocd get application catalog -o jsonpath='{.spec.source.repoURL}{"\n"}{.spec.syncPolicy}{"\n"}'
CMD
echo '$ settle "$C1" Healthy'
settle "$C1" Healthy 2>&1; echo
run <<'CMD'
kubectl -n p11-10-app get deploy,pods
CMD
check 'revision 1 is deployed and healthy' '$APP | jq -e ".status.health.status == \"Healthy\" and (.status.history | length) == 1"'

#############################################################################
echo '## step 7f: revision 2, a good change'
C2=$(manifest v2 yes | publish 'release v2' | tail -1); export C2
echo '$ settle "$C2" Healthy'
settle "$C2" Healthy 2>&1; echo
check 'revision 2 is deployed and healthy' '$APP | jq -e ".status.health.status == \"Healthy\" and (.status.history | length) == 2"'

#############################################################################
echo '## step 7g: deliberate, revision 3 never becomes ready, so the Deployment stalls and the health goes Degraded'
C3=$(manifest v3 no | publish 'release v3' | tail -1); export C3
echo '$ settle "$C3" Degraded'
settle "$C3" Degraded 2>&1; echo
sleep 2  # the health log now holds a Degraded sample before the revert is pushed
run <<'CMD'
kubectl -n p11-10-app get deploy,pods
kubectl -n p11-10-app get deploy catalog -o json | jq -c '.status.conditions[] | select(.type == "Progressing") | {type, status, reason}'
kubectl -n p11-10-argocd get application catalog -o json | jq -c '{sync: .status.sync.status, health: .status.health.status, message: .status.health.message}'
CMD
check 'revision 3 synced and the health is Degraded' '$APP | jq -e ".status.health.status == \"Degraded\" and (.status.history | length) == 3"'

#############################################################################
echo '## step 7h: the rollback, by reverting revision 3 in Git'
# The Application has automated sync on, and Argo CD does not roll back such an
# Application with its own command, so the rollback is a new commit.
C4=$(kubectl -n "$NS_GIT" exec git -- sh -ec '
  cd /tmp/w && git pull -q origin main 2>/dev/null
  git revert --no-edit HEAD >/dev/null
  git push -q origin HEAD:main 2>&1
  git rev-parse HEAD' | tail -1); export C4
run <<'CMD'
kubectl -n p11-10-git exec git -- git --git-dir=/srv/git/app.git log --format='%h %s'
CMD
echo '$ settle "$C4" Healthy'
settle "$C4" Healthy 2>&1; echo
check 'the rollback is deployed and healthy' '$APP | jq -e ".status.health.status == \"Healthy\" and (.status.history | length) == 4"'
sleep 4


#############################################################################
echo '## step 7i: status.history and the health log, and the numbers they give'
# The commit times come from the Git server, the deployment times from
# status.history, and the health from the log sampled above. A deployment
# counts as failed when the health turns Degraded inside the window that runs
# from its deployedAt to the next deployment's (a Degraded state carried over
# from an earlier deployment is not a turn). Recovery runs from the failed
# deployment's deployedAt to the first Healthy sample after that turn.
kubectl -n "$NS_GIT" exec git -- git --git-dir=/srv/git/app.git log --format='%H %ct' > commits.txt
$APP > app.json
cat > dora.jq <<'JQ'
def hms: if . == null then "n/a" else floor as $s | if $s < 60 then "\($s) s" else "\($s / 60 | floor) min \($s % 60) s" end end;
def median: sort | if length % 2 == 1 then .[length / 2 | floor] else (.[length / 2 - 1] + .[length / 2]) / 2 end;
($health | split("\n") | map(select(length > 0) | split(" ") | {t: (.[0] | tonumber), s: .[1]})) as $samples
| ($commits | split("\n") | map(select(length > 0) | split(" ") | {(.[0]): (.[1] | tonumber)}) | add) as $ct
| [.status.history[] | {id, revision, rev: .revision[0:7], deployedAt, at: (.deployedAt | fromdateiso8601)}] as $d
| [range(1; $samples | length) as $k
   | select($samples[$k].s == "Degraded" and $samples[$k - 1].s != "Degraded")
   | $samples[$k].t] as $turned
| [range(0; $d | length) as $i
   | $d[$i] as $x
   | (if $i + 1 < ($d | length) then $d[$i + 1].at else 9999999999 end) as $end
   | ([$turned[] | select(. >= $x.at and . < $end)][0]) as $dg
   | $x + {lead: (if $ct[$x.revision] then $x.at - $ct[$x.revision] else null end),
           degraded: ($dg != null),
           recovery: (if $dg then (([$samples[] | select(.t > $dg and .s == "Healthy")][0].t) as $r | if $r then $r - $x.at else null end) else null end)}
   | . + {failed: .degraded}] as $rows
| ($rows | map(select(.failed))) as $bad
| {rows: $rows,
   deployments: ($rows | length),
   span: ($rows[-1].at - $rows[0].at),
   failed: ($bad | map(.rev)),
   change_fail_rate: (($bad | length) * 100 / ($rows | length)),
   recovery: ($bad | map(.recovery)),
   lead_median: ($rows | map(.lead | select(. != null)) | median)}
| . + {summary: [
    "deployments:                 \(.deployments) in \(.span | hms)",
    "failed deployments:          \(.failed | length) (\(.failed | join(", ")))",
    "change fail rate:            \(.failed | length) / \(.deployments) = \(.change_fail_rate)%",
    "failed deployment recovery:  \(.recovery | map(if . == null then "not recovered" else hms end) | join(", "))",
    "change lead time, median:    \(.lead_median | hms)"]}
JQ
run <<'CMD'
jq -r '.status.history[] | [.id, .revision[0:7], .deployStartedAt, .deployedAt] | @tsv' app.json
CMD
run <<'CMD'
cat dora.jq
CMD
run <<'CMD'
jq --rawfile health health.log --rawfile commits commits.txt -f dora.jq app.json > dora.json
jq -r '.rows[] | [.id, .rev, .deployedAt, (if .degraded then "turned Degraded" else "never Degraded" end), (if .lead == null then "no commit time" else "\(.lead) s" end)] | @tsv' dora.json
jq -r '.summary[]' dora.json
CMD
check 'four deployments, one failed, one recovery time' 'jq -e ".deployments == 4 and (.failed | length) == 1 and (.recovery | length) == 1 and .recovery[0] > 0" dora.json'

#############################################################################
echo '## step 7j: the four numbers in one table'
gl=$(sed -n 's/^change lead time, median: *//p' git-metrics.txt)
gf=$(sed -n 's/^deployment frequency: //p' git-metrics.txt)
al=$(jq -r '.lead_median | if . == null then "n/a" else "\(floor) s" end' dora.json)
af=$(jq -r '"\(.deployments) in \(.span) s"' dora.json)
cf=$(jq -r '"\(.failed | length) / \(.deployments) = \(.change_fail_rate)%"' dora.json)
rc=$(jq -r '.recovery | map(if . == null then "not recovered" else "\(.) s" end) | join(", ")' dora.json)
echo '$ the table'
{
  printf '%-34s %-38s %s\n' 'metric' 'Git alone (step 7b)' 'Argo CD history and health (step 7i)'
  printf '%-34s %-38s %s\n' 'deployment frequency' "$gf" "$af"
  printf '%-34s %-38s %s\n' 'change lead time (median)' "$gl" "$al"
  printf '%-34s %-38s %s\n' 'change fail rate' 'not in Git' "$cf"
  printf '%-34s %-38s %s\n' 'failed deployment recovery time' 'not in Git' "$rc"
}
echo
echo '(the lab commits and syncs within seconds, so its lead time on the right is pipeline latency, not review and waiting time)'
echo '(the fifth DORA metric, deployment rework rate, and the security measures of 18.03 are not computed here)'
echo

#############################################################################
echo '## step 7k: what Argo CD costs in memory'
run <<'CMD'
for p in $(kubectl -n p11-10-argocd get pods --field-selector=status.phase=Running -o name); do
  b=$(kubectl -n p11-10-argocd exec "$p" -- cat /sys/fs/cgroup/memory.current)
  echo "$p $((b / 1048576)) MiB"
done
kubectl -n p11-10-argocd get pods --field-selector=status.phase=Running -o json |
  jq -r '.items[] | .metadata.name as $n | .spec.containers[] | "\($n) limit \(.resources.limits.memory)"'
CMD

#############################################################################
echo '## step 7l: clean up what the lab created'
[ -n "$HEALTH_PID" ] && kill "$HEALTH_PID" >/dev/null 2>&1; HEALTH_PID=''
run <<'CMD'
kubectl -n p11-10-argocd delete application catalog --wait=false
helm uninstall argocd -n p11-10-argocd --wait --timeout 3m
kubectl delete ns p11-10-git p11-10-argocd p11-10-app --wait=true --timeout=3m
kubectl get crd -o name | grep 'argoproj\.io' | xargs kubectl delete --wait=true --timeout=2m
CMD
run <<'CMD'
echo "p11-10 namespaces left: $(kubectl get ns -o name | grep -c p11-10)"
echo "argoproj.io CRDs left: $(kubectl get crd -o name | grep -c 'argoproj\.io')"
echo "ClusterRoles left from the chart: $(kubectl get clusterrole -o name | grep -c argocd)"
CMD
crds_ours=0

if [ "$FAILS" = 0 ]; then
  echo '## lab complete: every check passed'
else
  echo "## lab complete: $FAILS check(s) failed"
fi
[ "$FAILS" = 0 ]
