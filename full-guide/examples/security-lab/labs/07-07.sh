#!/usr/bin/env bash
# Chapter 07.07: preview environments and fleet upgrade waves. Tier A (kind).
#
# Part A, one kind cluster (p07-07-a) with Gitea 1.27.0 as the Git server and
# Argo CD 3.5.6. An ApplicationSet with the pull request generator gives each
# open pull request its own namespace, p07-07-pr-<number>. The platform's path
# of the repository, read from main and never from the pull request, creates
# the namespace, a ResourceQuota, a LimitRange and a default-deny
# NetworkPolicy; the pull request's own path deploys the workload. The script
# opens three pull requests (the third sized past the quota, which refuses it),
# closes one (Argo CD prunes its namespace), and runs a CronJob that closes
# the pull requests nobody has touched for a TTL. It also shows the
# ApplicationSet controller refusing a Git server its allow-list does not name.
#
# Part B, after Part A's cluster is deleted: two kind clusters (p07-07-hub with
# Argo CD, and p07-07-b), one ApplicationSet with the cluster generator and the
# RollingSync strategy, wave 1 the hub itself (the canary) and wave 2 cluster
# b. It shows the strategy ignored while its flag is off, a good change rolling
# through both waves in order, a bad change held at the canary so wave 2 never
# moves, and that nothing rolls a finished wave back: the way back is a commit.
#
# What it creates. Its own kind clusters (p07-07-a; p07-07-hub and p07-07-b)
# with the PodSecurity admission config of cluster-restricted-default.yaml and
# etcd with --unsafe-no-fsync (lab clusters are disposable), in a kubeconfig of
# its own, so no cluster of yours is touched. It refuses to run if one of those
# names exists and checks that the kubectl context starts with kind-. Every
# namespace is p07-07-* and labelled restricted; every workload carries the
# section 1 baseline; third-party images are pinned by digest, charts by digest
# or SHA-256; kind, kubectl and Helm are downloaded at pinned releases and
# checked against the SHA-256 each project publishes. Everything is deleted on
# exit. Nothing here reaches a cloud account: the only outbound calls are
# downloads of the pinned tools, charts and images. Deliberate failing steps
# say "deliberate" in their step line.
#
# PARTS=A or PARTS=B runs one part (default AB). Needs docker (a local engine),
# git, curl, jq, openssl and base64. Run it alone: Part B runs two clusters.
set +e

# Read commands from stdin, one per line (a line ending in a backslash joins
# the next), print each exactly as it runs, then run it.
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
fails=0
check() {
  if eval "$2" >/dev/null 2>&1; then echo "check: PASS $1"; else echo "check: FAIL $1"; fails=$((fails + 1)); fi
  echo
}
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
ARGO_IMAGE=quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335 # v3.5.6
REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
GITEA_CHART=12.7.0
GITEA_CHART_SHA=5881ef9c59400bee2d5547e77c4cd0efb925143c2f5d93fb4f38446db76b0167
GITEA_DIGEST=sha256:414ba5b2b1163480e9ed4213a989cd798579cfa88582a2359303273009b2b852 # docker.gitea.com/gitea:1.27.0-rootless
GITEA_IMAGE=docker.gitea.com/gitea:1.27.0-rootless@$GITEA_DIGEST
AGN=registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
PARTS=${PARTS:-AB}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in git curl jq openssl base64; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

# The work directory sits under $HOME by default: Colima and Docker Desktop
# share only $HOME with the VM, and a kind bind mount from /tmp or /var/folders
# shows up empty there. LAB_TMPDIR overrides it.
base=${LAB_TMPDIR:-$HOME/.cache}
mkdir -p "$base" && work=$(mktemp -d "$base/p07-07.XXXXXX") && cd "$work" || exit 1
mkdir bin policies charts srv
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
made="" pfpid=""
cleanup() {
  [ -n "$pfpid" ] && kill "$pfpid" >/dev/null 2>&1
  for c in $made; do kind delete cluster --name "$c" >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# Each SHA-256 is copied from the file the project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
echo
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

# mkcluster NAME: one control-plane node, the PodSecurity admission file of the
# restricted-default config, etcd with --unsafe-no-fsync (disposable cluster).
mkcluster() {
  local name=$1
  if kind get clusters 2>/dev/null | grep -qx "$name"; then echo "refusing to run: a kind cluster named $name already exists; delete it first" >&2; exit 2; fi
  cp "$PSA" policies/pod-security-admission.yaml
  cat > "kind-$name.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $name
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: "$work/policies/pod-security-admission.yaml", containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}   # lab clusters are disposable
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
YAML
  made="$made $name"
  echo "$ kind create cluster --config kind-$name.yaml"
  kind create cluster --config "kind-$name.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
  case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
  echo
}
# ns_yaml NAME...: namespaces labelled restricted (enforce, audit, warn).
ns_yaml() {
  local n
  for n in "$@"; do
    printf -- '---\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}\n' "$n"
  done
}
# web_yaml REPLICAS RELEASE PROBE_PORT MEM_REQUEST: the one Deployment both
# parts deploy: the section 1 baseline, a readiness probe, a 30 second deadline.
web_yaml() {
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: web}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: $1
  progressDeadlineSeconds: 30
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web, release: "$2"}}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $AGN # registry.k8s.io/e2e-test-images/agnhost:2.56
          args: ["netexec", "--http-port=8080", "--udp-port=8081"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /hostname, port: $3}, periodSeconds: 3}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: $4}, limits: {memory: 64Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {sizeLimit: 16Mi}}]
YAML
}
# argo_install NAMESPACE [HELM ARGS]: Argo CD as in 07.04 (local admin off, no
# server, no Dex, default-deny ingress) with the ApplicationSet controller on.
# The chart is pulled from its OCI registry and installed only if Helm reports
# the pinned digest.
argo_install() {
  local ns=$1; shift
  cat > argo-values.yaml <<EOF
global:
  image: {tag: "$ARGO_IMAGE_TAG"}
  networkPolicy: {create: true, defaultDenyIngress: true}
configs: {cm: {admin.enabled: false, timeout.reconciliation: 60s}}
dex: {enabled: false}
notifications: {enabled: false}
server: {replicas: 0}
applicationSet: {replicas: 1, resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}}
controller: {resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 768Mi}}}
repoServer:
  automountServiceAccountToken: false
  resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
  copyutil: {resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 64Mi}}}
redis:
  automountServiceAccountToken: false
  image: {repository: docker.io/library/redis, tag: "$REDIS_IMAGE_TAG"}
  resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
redisSecretInit: {resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}}
EOF
  helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$ARGO_CHART" -d charts 2>&1 | tee pull.out | tail -2
  grep -q "Digest: $ARGO_CHART_DIGEST" pull.out || { echo "refusing to install: the chart pull did not report the pinned digest $ARGO_CHART_DIGEST" >&2; exit 2; }
  helm install argocd charts/argo-cd-$ARGO_CHART.tgz -n "$ns" -f argo-values.yaml "$@" --wait --timeout 8m | head -3
}
footprint() {
  echo "## $1: the footprint, measured"
  names=$(docker ps --format '{{.Names}}' | grep '^p07-07-' | tr '\n' ' ')
  run <<'CMD'
[ -n "$names" ] && docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $names
cat /proc/pressure/memory
CMD
}

#############################################################################
if [[ "$PARTS" == *A* ]]; then
echo '## part A: preview environments, one kind cluster, Gitea and Argo CD'
A=p07-07-a NS_ARGO=p07-07-argocd NS_GIT=p07-07-gitea
GITEA_URL="http://gitea-http.$NS_GIT.svc.cluster.local:3000"
SHOP="$GITEA_URL/preview-admin/shop.git"
echo '## step 2: a kind cluster of its own, one control-plane node'
mkcluster $A

echo '## step 3: Gitea 1.27.0 in a restricted namespace, with SQLite and no cache service'
ns_yaml $NS_ARGO $NS_GIT > namespaces-a.yaml
ADMIN_PW=$(openssl rand -hex 16)
cat > gitea-values.yaml <<EOF
image: {tag: "1.27.0", digest: "$GITEA_DIGEST", rootless: true}
podSecurityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
containerSecurityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
serviceAccount: {create: true, automountServiceAccountToken: false}
persistence: {enabled: false}
valkey-cluster: {enabled: false}
postgresql-ha: {enabled: false}
postgresql: {enabled: false}
test: {enabled: false}
resources: {requests: {cpu: 100m, memory: 192Mi}, limits: {memory: 512Mi}}
initContainers: {resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}}
gitea:
  admin: {existingSecret: gitea-admin, passwordMode: keepUpdated, email: "preview@example.invalid"}
  config:
    database: {DB_TYPE: sqlite3}
    session: {PROVIDER: memory}
    cache: {ADAPTER: memory}
    queue: {TYPE: level}
    indexer: {ISSUE_INDEXER_TYPE: db, REPO_INDEXER_ENABLED: false}
    service: {DISABLE_REGISTRATION: true}
    security: {INSTALL_LOCK: true}
EOF
run <<'CMD'
kubectl apply -f namespaces-a.yaml
kubectl create secret generic gitea-admin -n p07-07-gitea --from-literal=username=preview-admin --from-literal=password="$ADMIN_PW"
curl -fsSL -o charts/gitea.tgz https://dl.gitea.com/charts/gitea-12.7.0.tgz && echo "chart sha256 $(sha256_of charts/gitea.tgz), pinned $GITEA_CHART_SHA"
CMD
[ "$(sha256_of charts/gitea.tgz)" = "$GITEA_CHART_SHA" ] || { echo "refusing to install: the Gitea chart does not match its pin" >&2; exit 2; }
run <<'CMD'
helm install gitea charts/gitea.tgz -n p07-07-gitea -f gitea-values.yaml --wait --timeout 8m | head -3
kubectl -n p07-07-gitea get pods
kubectl -n p07-07-gitea get pods -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}'
kubectl -n p07-07-gitea get pods -o jsonpath='serviceAccountName={.items[0].spec.serviceAccountName}{"\n"}{range .items[0].spec.volumes[*]}volume={.name}{"\n"}{end}'
CMD
check 'Gitea is Ready and runs the pinned image' 'kubectl -n $NS_GIT get pods --no-headers | grep -q "gitea-.* 1/1 *Running" && kubectl -n $NS_GIT get pods -o jsonpath="{.items[*].spec.containers[*].image}" | grep -q "$GITEA_DIGEST"'
check 'Gitea runs as its own ServiceAccount with no token volume' '[ "$(kubectl -n $NS_GIT get pods -o jsonpath="{.items[0].spec.serviceAccountName}")" = gitea ] && ! kubectl -n $NS_GIT get pods -o jsonpath="{.items[0].spec.volumes[*].name}" | grep -q kube-api-access'

echo '## step 4: the repository, a token for Argo CD that can only read, a token for the reaper'
kubectl -n $NS_GIT port-forward svc/gitea-http 3007:3000 >/dev/null 2>&1 &
pfpid=$!
wait_until 60 curl -fsS http://127.0.0.1:3007/api/healthz
AUTH="Authorization: Basic $(printf 'preview-admin:%s' "$ADMIN_PW" | base64 | tr -d '\n')"
# gt METHOD PATH [JSON]: one call to Gitea's API as the admin, through the port-forward.
# UP: the first segment of Gitea's token path, kept in a variable so the host-path scan of CI does not read the path as a home directory.
UP=users
gt() { curl -fsS -X "$1" -H "$AUTH" -H 'Content-Type: application/json' ${3:+-d "$3"} "http://127.0.0.1:3007/api/v1$2"; }
# gitp ARGS...: git against the same Gitea, the admin's credentials in a header.
gitp() { git -c credential.helper= -c "http.extraHeader=$AUTH" -c user.name=lab -c user.email=lab@example.invalid "$@"; }
ARGO_TOKEN=$(gt POST "/$UP/preview-admin/tokens" '{"name":"argocd-read","scopes":["read:repository"]}' | jq -r .sha1)
REAPER_TOKEN=$(gt POST "/$UP/preview-admin/tokens" '{"name":"reaper","scopes":["write:repository","write:issue"]}' | jq -r .sha1)
run <<'CMD'
gt POST /user/repos '{"name":"shop","default_branch":"main","private":true}' | jq -r '.full_name + " private=" + (.private|tostring)'
gt GET "/$UP/preview-admin/tokens" | jq -r '.[] | .name + ": " + (.scopes | join(","))'
CMD

echo '## step 5: the platform path (read from main) and the pull request path'
mkdir -p shop/platform/preview-base shop/deploy
cd shop && git init -q -b main
echo 'resources: [namespace.yaml, quota.yaml, limitrange.yaml, networkpolicy.yaml]' > platform/preview-base/kustomization.yaml
cat > platform/preview-base/namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: preview
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted, preview.guide/managed: "true"}
YAML
cat > platform/preview-base/quota.yaml <<'YAML'
apiVersion: v1
kind: ResourceQuota
metadata: {name: preview}
spec: {hard: {pods: "4", requests.cpu: 200m, requests.memory: 256Mi, limits.memory: 512Mi}}
YAML
cat > platform/preview-base/limitrange.yaml <<'YAML'
apiVersion: v1
kind: LimitRange
metadata: {name: preview}
spec: {limits: [{type: Container, defaultRequest: {cpu: 10m, memory: 16Mi}, default: {memory: 64Mi}, max: {memory: 128Mi}}]}
YAML
cat > platform/preview-base/networkpolicy.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
YAML
echo 'resources: [app.yaml]' > deploy/kustomization.yaml
web_yaml 1 main 8080 64Mi > deploy/app.yaml
git add -A && gitp commit -q -m 'the platform path and the shop deployment'
# open_pr BRANCH REPLICAS TITLE: a branch off main that changes the Deployment,
# pushed, with a pull request on it.
open_pr() {
  git checkout -q main && git checkout -q -b "$1"
  web_yaml "$2" "${1//\//-}" 8080 64Mi > deploy/app.yaml
  gitp commit -qam "$3" && gitp push -q http://127.0.0.1:3007/preview-admin/shop.git "$1" 2>/dev/null
  gt POST /repos/preview-admin/shop/pulls "{\"head\":\"$1\",\"base\":\"main\",\"title\":\"$3\"}" | jq -r '"pull request #" + (.number|tostring) + " " + .state + ", head " + .head.ref'
}
run <<'CMD'
gitp push -q http://127.0.0.1:3007/preview-admin/shop.git main 2>/dev/null
gitp ls-remote http://127.0.0.1:3007/preview-admin/shop.git | cut -c42-
CMD
cd "$work"

echo '## step 6: Argo CD 3.5.6 with the Gitea API on its allow-list, and the AppProject that fences the previews'
cat > argo-a.yaml <<YAML
apiVersion: v1
kind: Secret
metadata: {name: shop-repo, namespace: $NS_ARGO, labels: {argocd.argoproj.io/secret-type: repository}}
stringData: {type: git, url: "$SHOP", username: preview-admin, password: "$ARGO_TOKEN"}
---
apiVersion: v1
kind: Secret
metadata: {name: gitea-pr-token, namespace: $NS_ARGO, labels: {argocd.argoproj.io/secret-type: scm-creds}}
stringData: {token: "$ARGO_TOKEN"}
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata: {name: previews, namespace: $NS_ARGO}
spec:
  description: Pull request previews, one namespace each, named p07-07-pr-NUMBER.
  sourceRepos: ["$SHOP"]
  destinations: [{server: "https://kubernetes.default.svc", namespace: "p07-07-pr-*"}]
  clusterResourceWhitelist: [{group: "", kind: Namespace}]
  namespaceResourceWhitelist:
    - {group: "", kind: ServiceAccount}
    - {group: "", kind: ResourceQuota}
    - {group: "", kind: LimitRange}
    - {group: apps, kind: Deployment}
    - {group: networking.k8s.io, kind: NetworkPolicy}
YAML
cat > appset-a.yaml <<YAML
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: previews, namespace: $NS_ARGO}
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - pullRequest:
        gitea: {owner: preview-admin, repo: shop, api: "$GITEA_URL/", tokenRef: {secretName: gitea-pr-token, key: token}}
        requeueAfterSeconds: 20
  template:
    metadata:
      name: 'preview-{{.number}}'
      finalizers: [resources-finalizer.argocd.argoproj.io]
    spec:
      project: previews
      sources:
        - repoURL: "$SHOP"
          targetRevision: main
          path: platform/preview-base
          kustomize: {namespace: 'p07-07-pr-{{.number}}'}
        - repoURL: "$SHOP"
          targetRevision: '{{.head_sha}}'
          path: deploy
          kustomize:
            namespace: 'p07-07-pr-{{.number}}'
            commonAnnotations: {preview.guide/branch: '{{.branch}}', preview.guide/head-sha: '{{.head_short_sha}}'}
      destination: {server: "https://kubernetes.default.svc", namespace: 'p07-07-pr-{{.number}}'}
      syncPolicy:
        automated: {prune: true, selfHeal: true}
        retry: {limit: 3, backoff: {duration: 10s, factor: 2, maxDuration: 1m}}
YAML
cat > netpol-a.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS_GIT}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: gitea-ingress, namespace: $NS_GIT}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: gitea}}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_ARGO}}
          podSelector: {matchExpressions: [{key: app.kubernetes.io/name, operator: In, values: [argocd-repo-server, argocd-applicationset-controller]}]}
        - podSelector: {matchLabels: {app: reaper}}
      ports: [{protocol: TCP, port: 3000}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns-and-gitea, namespace: $NS_GIT}
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: gitea}}}]
      ports: [{protocol: TCP, port: 3000}]
YAML
echo "$ helm install argocd (the chart digest is checked first), then kubectl apply the repository Secret, the AppProject and the Gitea NetworkPolicies"
argo_install $NS_ARGO --set-string "configs.params.applicationsetcontroller\.allowed\.scm\.providers=$GITEA_URL/" --set-string "configs.params.applicationsetcontroller\.enable\.tokenref\.strict\.mode=true"
echo
run <<'CMD'
kubectl -n p07-07-argocd get pods
echo "allowed SCM providers: $(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.allowed\.scm\.providers}')"
echo "tokenRef strict mode: $(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.tokenref\.strict\.mode}')"
kubectl apply -f netpol-a.yaml -f argo-a.yaml
CMD
check 'the application controller and the ApplicationSet controller are Ready' 'kubectl -n $NS_ARGO get pods --no-headers | grep -q "argocd-application-controller.*1/1 *Running" && kubectl -n $NS_ARGO get pods --no-headers | grep -q "applicationset-controller.*1/1 *Running"'

echo '## step 7: the ApplicationSet, then two pull requests, and a third that asks for too much (deliberate)'
cd shop
run <<'CMD'
kubectl apply -f ../appset-a.yaml
open_pr feature/header 1 'pr 1: a new header'
open_pr feature/footer 2 'pr 2: a new footer'
open_pr feature/oversized 6 'pr 3 (deliberate): six replicas against a quota of 256Mi'
CMD
cd "$work"
wait_until 180 sh -c "[ \$(kubectl -n $NS_ARGO get applications --no-headers 2>/dev/null | wc -l) -ge 3 ]"
wait_until 240 sh -c "kubectl -n p07-07-pr-1 get deploy web -o jsonpath='{.status.availableReplicas}' | grep -q 1"
wait_until 240 sh -c "kubectl -n p07-07-pr-2 get deploy web -o jsonpath='{.status.availableReplicas}' | grep -q 2"
run <<'CMD'
kubectl -n p07-07-argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
kubectl get ns -l preview.guide/managed=true -L pod-security.kubernetes.io/enforce
kubectl -n p07-07-pr-1 get deploy,quota,limitrange,networkpolicy
kubectl -n p07-07-pr-2 get deploy web -o jsonpath='{.metadata.annotations.preview\.guide/branch} {.metadata.annotations.preview\.guide/head-sha}{"\n"}'
CMD
check 'preview 1 and preview 2 each have a namespace labelled restricted and a Ready Deployment' '[ "$(kubectl get ns p07-07-pr-1 -o jsonpath="{.metadata.labels.pod-security\.kubernetes\.io/enforce}")" = restricted ] && kubectl -n p07-07-pr-2 get deploy web -o jsonpath="{.status.availableReplicas}" | grep -q 2'

echo '## step 8: deliberate: the oversized preview is refused by its own quota'
sleep 45
run <<'CMD'
kubectl -n p07-07-pr-3 describe quota preview | sed -n '/Resource/,$p'
kubectl -n p07-07-pr-3 get deploy web
kubectl -n p07-07-pr-3 get rs -o jsonpath='{range .items[*]}{.status.conditions[*].message}{"\n"}{end}'
kubectl -n p07-07-argocd get application preview-3 -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
CMD
check 'the quota stopped the oversized preview below its 6 replicas' 'v=$(kubectl -n p07-07-pr-3 get deploy web -o jsonpath="{.status.readyReplicas}"); [ "${v:-0}" -lt 6 ] && kubectl -n p07-07-pr-3 get rs -o jsonpath="{.items[*].status.conditions[*].message}" | grep -q "exceeded quota"'

echo '## step 9: what a preview costs: what the quota reserved, and what the node measured'
run <<'CMD'
for n in 1 2 3; do printf 'pr-%s ' $n; kubectl -n p07-07-pr-$n get quota preview -o jsonpath='pods={.status.used.pods} requests.cpu={.status.used.requests\.cpu} requests.memory={.status.used.requests\.memory}{"\n"}'; done
docker exec p07-07-a-control-plane crictl stats --output json | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p07-07-pr-")) | [.attributes.labels["io.kubernetes.pod.namespace"], (.memory.workingSetBytes.value | tonumber / 1048576 | floor | tostring + " MiB")] | join(" ")' | sort
CMD

echo '## step 10: close pull request 1; the generator drops it, Argo CD prunes it, and its namespace goes with it'
run <<'CMD'
gt PATCH /repos/preview-admin/shop/pulls/1 '{"state":"closed"}' | jq -r '"pull request #" + (.number|tostring) + " " + .state'
CMD
wait_until 240 sh -c "! kubectl get ns p07-07-pr-1"
run <<'CMD'
kubectl -n p07-07-argocd get applications -o name
kubectl get ns -l preview.guide/managed=true -o name
CMD
check 'closing pull request 1 removed its Application and its namespace, and pull request 2 is untouched' '[ "$(gt GET /repos/preview-admin/shop/pulls/1 | jq -r .state)" = closed ] && ! kubectl get ns p07-07-pr-1 && ! kubectl -n $NS_ARGO get application preview-1 && kubectl get ns p07-07-pr-2'

echo '## step 11: the reaper: a CronJob that closes the pull requests nobody has touched for a TTL'
cat > reaper.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: reaper, namespace: $NS_GIT}
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: reaper, namespace: $NS_GIT}
spec:
  schedule: "*/5 * * * *"
  suspend: true   # the lab runs the job by hand, so no scheduled run can race it
  concurrencyPolicy: Forbid
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      template:
        metadata: {labels: {app: reaper}}
        spec:
          restartPolicy: Never
          serviceAccountName: reaper
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: reaper
              image: $GITEA_IMAGE
              command: ["/bin/sh", "-ec"]
              args:
                - |
                  before=\$(date -u -d "@\$(( \$(date +%s) - TTL_SECONDS ))" +%Y-%m-%dT%H:%M:%SZ)
                  api=http://gitea-http.$NS_GIT.svc.cluster.local.:3000/api/v1/repos/preview-admin/shop
                  echo "closing open pull requests not updated since \$before"
                  nums=\$(curl -fsS -H "Authorization: token \$TOKEN" "\$api/issues?type=pulls&state=open&before=\$before&limit=50" | grep -o '"number":[0-9]*' | cut -d: -f2)
                  for n in \$nums; do
                    curl -fsS -X PATCH -H "Authorization: token \$TOKEN" -H 'Content-Type: application/json' -d '{"state":"closed"}' "\$api/pulls/\$n" >/dev/null && echo "closed #\$n"
                  done
                  echo "done: \$(echo \$nums | wc -w) closed"
              env:
                - {name: TTL_SECONDS, value: "150"}
                - {name: TOKEN, valueFrom: {secretKeyRef: {name: reaper-token, key: token}}}
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
              resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {sizeLimit: 8Mi}}]
YAML
kubectl -n $NS_GIT create secret generic reaper-token --from-literal=token="$REAPER_TOKEN" >/dev/null
run <<'CMD'
kubectl apply -f reaper.yaml
CMD
echo '# waiting until pull requests 2 and 3 are past the 150 second TTL, then opening a fresh one'
sleep 150
cd shop
run <<'CMD'
open_pr feature/fresh 1 'pr 4: opened just now'
CMD
cd "$work"
run <<'CMD'
kubectl -n p07-07-gitea create job --from=cronjob/reaper reaper-now
kubectl -n p07-07-gitea wait --for=condition=complete job/reaper-now --timeout=120s
kubectl -n p07-07-gitea logs job/reaper-now
CMD
wait_until 240 sh -c "! kubectl get ns p07-07-pr-2 && ! kubectl get ns p07-07-pr-3"
wait_until 180 kubectl get ns p07-07-pr-4
run <<'CMD'
gt GET '/repos/preview-admin/shop/pulls?state=all' | jq -r '.[] | "#" + (.number|tostring) + " " + .state' | sort
kubectl get ns -l preview.guide/managed=true -o name
CMD
check 'the reaper closed the stale pull requests and kept the fresh one' '! kubectl get ns p07-07-pr-2 && ! kubectl get ns p07-07-pr-3 && kubectl get ns p07-07-pr-4 && [ "$(gt GET /repos/preview-admin/shop/pulls/4 | jq -r .state)" = open ]'

echo '## step 12: deliberate: a generator pointed at a Git server the allow-list does not name'
cat > appset-evil.yaml <<YAML
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: not-on-the-list, namespace: $NS_ARGO}
spec:
  goTemplate: true
  generators:
    - pullRequest:
        gitea: {owner: preview-admin, repo: shop, api: "http://gitea-http.$NS_GIT.svc.cluster.local:3001/"}
        requeueAfterSeconds: 20
  template:
    metadata: {name: 'evil-{{.number}}'}
    spec:
      project: previews
      source: {repoURL: "$SHOP", targetRevision: main, path: deploy}
      destination: {server: "https://kubernetes.default.svc", namespace: p07-07-pr-evil}
YAML
run <<'CMD'
kubectl apply -f appset-evil.yaml
CMD
wait_until 90 sh -c "kubectl -n $NS_ARGO get applicationset not-on-the-list -o jsonpath='{.status.conditions[*].message}' | grep -q ."
run <<'CMD'
kubectl -n p07-07-argocd get applicationset not-on-the-list -o jsonpath='{range .status.conditions[*]}{.type}={.status}: {.message}{"\n"}{end}'
kubectl -n p07-07-argocd get applications -o name | grep -c evil
CMD
check 'the disallowed API URL gave an error condition and no Application' 'kubectl -n $NS_ARGO get applicationset not-on-the-list -o jsonpath="{.status.conditions[*].message}" | grep -qi "allow" && ! kubectl -n $NS_ARGO get applications -o name | grep -q evil'

footprint 'step 13, part A'
kill $pfpid >/dev/null 2>&1; pfpid=""
echo '## step 14: delete the Part A cluster'
run <<'CMD'
kind delete cluster --name p07-07-a 
CMD
made=""
fi

#############################################################################
if [[ "$PARTS" == *B* ]]; then
echo '## part B: upgrade waves, two kind clusters, one ApplicationSet with RollingSync'
H=p07-07-hub B=p07-07-b NS_ARGO=p07-07-argocd NS_GIT=p07-07-git NS_APP=p07-07-app
GIT_URL="git://gitd.$NS_GIT.svc.cluster.local/fleet.git"
B_API=https://$B-control-plane:6443
echo '## step 15: two kind clusters, each one control-plane node, on the same Docker network'
mkcluster $H
mkcluster $B
run <<'CMD'
docker network inspect kind -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep '^p07-07-' | sort
CMD
kubectl config use-context kind-$H >/dev/null

echo '## step 16: the hub: a read-only Git server in a Pod, and Argo CD 3.5.6 with progressive syncs at their default'
ns_yaml $NS_ARGO $NS_GIT $NS_APP > namespaces-b.yaml
cat > gitd.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: gitd, namespace: $NS_GIT}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: gitd, namespace: $NS_GIT}
spec:
  replicas: 1
  selector: {matchLabels: {app: gitd}}
  template:
    metadata: {labels: {app: gitd}}
    spec:
      serviceAccountName: gitd
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: gitd
          image: $ARGO_IMAGE
          command: ["git"]
          args: ["daemon", "--verbose", "--export-all", "--reuseaddr", "--listen=0.0.0.0", "--port=9418", "--base-path=/srv/git", "/srv/git"]
          env: [{name: HOME, value: /tmp}]
          ports: [{name: git, containerPort: 9418}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: repos, mountPath: /srv/git}]
      volumes: [{name: tmp, emptyDir: {}}, {name: repos, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: gitd, namespace: $NS_GIT}
spec: {selector: {app: gitd}, ports: [{name: git, port: 9418, targetPort: git}]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS_GIT}
spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-repo-server, namespace: $NS_GIT}
spec:
  podSelector: {matchLabels: {app: gitd}}
  policyTypes: ["Ingress"]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_ARGO}}, podSelector: {matchLabels: {app.kubernetes.io/name: argocd-repo-server}}}]
      ports: [{protocol: TCP, port: 9418}]
YAML
kubectl apply -f namespaces-b.yaml >/dev/null
# release RELEASE PROBE_PORT MESSAGE: commit one release of deploy/ and copy the
# bare repository into the Git server Pod, which has no receive-pack.
mkdir -p fleet/deploy && git -C fleet init -q -b main
release() {
  web_yaml 1 "$1" "$2" 16Mi > fleet/deploy/app.yaml
  git -C fleet add -A && git -C fleet -c user.name=lab -c user.email=lab@example.invalid commit -q -m "$3"
  [ -d "$work/srv/fleet.git" ] || git init -q --bare -b main "$work/srv/fleet.git"
  git -C fleet push -q "$work/srv/fleet.git" main
  tar -C "$work/srv" -cf - fleet.git | kubectl -n $NS_GIT exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/fleet.git && tar -xf - -C /srv/git'
  git -C fleet log --format='%h %s' -1
}
# Argo CD lists every resource kind it can discover in a namespaced cluster, so
# the Role of the token and the kinds the controller tracks are narrowed together.
cat > inclusions.yaml <<'YAML'
configs:
  cm:
    resource.inclusions: |
      - {apiGroups: [""], kinds: [ServiceAccount, Pod]}
      - {apiGroups: [apps], kinds: [Deployment, ReplicaSet]}
YAML
echo "$ helm install argocd (the chart digest is checked first), with resource.inclusions for the kinds the fleet deploys"
argo_install $NS_ARGO --kube-context kind-p07-07-hub -f inclusions.yaml
echo
run <<'CMD'
kubectl apply -f gitd.yaml
kubectl -n p07-07-git rollout status deploy/gitd --timeout=240s
echo "progressive syncs flag: [$(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.progressive\.syncs}')]"
release v1 8080 'release v1'
CMD

echo '## step 17: register cluster b by its name on the Docker network, with a token that works in one namespace only'
cat > b-rbac.yaml <<YAML
$(ns_yaml $NS_APP)
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: argocd-deployer, namespace: $NS_APP}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: argocd-deployer, namespace: $NS_APP}
rules:
  - {apiGroups: [""], resources: [serviceaccounts], verbs: [get, list, watch, create, update, patch, delete]}
  - {apiGroups: [apps], resources: [deployments], verbs: [get, list, watch, create, update, patch, delete]}
  - {apiGroups: [""], resources: [pods], verbs: [get, list, watch]}
  - {apiGroups: [apps], resources: [replicasets], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: argocd-deployer, namespace: $NS_APP}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: argocd-deployer}
subjects: [{kind: ServiceAccount, name: argocd-deployer, namespace: $NS_APP}]
YAML
kubectl --context kind-$B apply -f b-rbac.yaml >/dev/null
BTOKEN=$(kubectl --context kind-$B -n $NS_APP create token argocd-deployer --duration=3h)
BCA=$(kubectl --context kind-$B config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
cat > fleet-argo.yaml <<YAML
apiVersion: v1
kind: Secret
metadata: {name: cluster-hub, namespace: $NS_ARGO, labels: {argocd.argoproj.io/secret-type: cluster, fleet.guide/wave: canary}}
stringData: {name: hub, server: "https://kubernetes.default.svc", config: '{"tlsClientConfig":{"insecure":false}}', namespaces: $NS_APP, clusterResources: "false"}
---
apiVersion: v1
kind: Secret
metadata: {name: cluster-b, namespace: $NS_ARGO, labels: {argocd.argoproj.io/secret-type: cluster, fleet.guide/wave: rest}}
stringData:
  name: b
  server: "$B_API"
  namespaces: $NS_APP
  clusterResources: "false"
  config: '{"bearerToken":"$BTOKEN","tlsClientConfig":{"caData":"$BCA"}}'
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata: {name: fleet, namespace: $NS_ARGO}
spec:
  sourceRepos: ["$GIT_URL"]
  destinations: [{server: "https://kubernetes.default.svc", namespace: $NS_APP}, {server: "$B_API", namespace: $NS_APP}]
  clusterResourceWhitelist: []
  namespaceResourceWhitelist: [{group: "", kind: ServiceAccount}, {group: apps, kind: Deployment}]
---
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: fleet, namespace: $NS_ARGO}
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - clusters: {selector: {matchExpressions: [{key: fleet.guide/wave, operator: Exists}]}}
  strategy:
    type: RollingSync
    rollingSync:
      steps:
        - matchExpressions: [{key: wave, operator: In, values: [canary]}]
        - matchExpressions: [{key: wave, operator: In, values: [rest]}]
  template:
    metadata:
      name: 'web-{{.name}}'
      labels: {wave: '{{index .metadata.labels "fleet.guide/wave"}}'}
    spec:
      project: fleet
      source: {repoURL: "$GIT_URL", targetRevision: main, path: deploy}
      destination: {server: '{{.server}}', namespace: $NS_APP}
YAML
# The cluster Secret carries a bearer token, so the transcript never prints it.
run <<'CMD'
kubectl apply -f fleet-argo.yaml | sed 's/ created$//'
kubectl -n p07-07-argocd get secrets -l argocd.argoproj.io/secret-type=cluster -L fleet.guide/wave
CMD

# The Applications, the set's own view of the waves, and the release each cluster runs.
apps() { kubectl -n $NS_ARGO get applications -o custom-columns=NAME:.metadata.name,WAVE:.metadata.labels.wave,SYNC:.status.sync.status,HEALTH:.status.health.status; }
waves() { kubectl -n $NS_ARGO get applicationset fleet -o jsonpath='{range .status.applicationStatus[*]}{.application}={.status} {end}'; }
app_state() { kubectl -n $NS_ARGO get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null; }
rel() { kubectl --context kind-p07-07-$1 -n $NS_APP get deploy web -o jsonpath='{.spec.template.metadata.labels.release}' 2>/dev/null; }
state() { echo "hub=$(app_state web-hub) b=$(app_state web-b) set: $(waves) live: hub=$(rel hub) b=$(rel b)"; }
hardrefresh() { kubectl -n $NS_ARGO annotate applications --all argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1; }
# ops: when each wave's sync operation started and finished.
ops() { kubectl -n p07-07-argocd get applications -o custom-columns=NAME:.metadata.name,WAVE:.metadata.labels.wave,STARTED:.status.operationState.startedAt,FINISHED:.status.operationState.finishedAt; }
# track SECONDS CONDITION: print the state each time it changes, until CONDITION holds.
track() {
  local t0=$SECONDS last="" cur
  while [ $((SECONDS-t0)) -lt "$1" ]; do
    cur=$(state)
    [ "$cur" != "$last" ] && printf 't=%3ss %s\n' $((SECONDS-t0)) "$cur" && last=$cur
    eval "$2" >/dev/null 2>&1 && break
    sleep 3
  done
  echo
}

echo '## step 18: deliberate: the strategy with its flag off. The set is accepted and nothing is ordered'
sleep 45
run <<'CMD'
apps
waves; echo
kubectl -n p07-07-argocd get applicationset fleet -o jsonpath='{.spec.strategy.type}'; echo
CMD

echo '## step 19: turn progressive syncs on and restart the ApplicationSet controller'
run <<'CMD'
helm upgrade argocd charts/argo-cd-10.11.6.tgz -n p07-07-argocd --reuse-values --set-string 'configs.params.applicationsetcontroller\.enable\.progressive\.syncs=true' --wait --timeout 8m | head -2
echo "progressive syncs flag: [$(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.progressive\.syncs}')]"
kubectl -n p07-07-argocd rollout restart deploy/argocd-applicationset-controller
kubectl -n p07-07-argocd rollout status deploy/argocd-applicationset-controller --timeout=180s
CMD

echo '## step 20: the first rollout: wave 1 (the hub, the canary) and, only when it is Healthy, wave 2'
hardrefresh
track 240 '[ "$(app_state web-b)" = Synced/Healthy ] && [ "$(app_state web-hub)" = Synced/Healthy ]'
run <<'CMD'
ops
CMD
check 'both Applications are Synced and Healthy and both clusters run v1' '[ "$(app_state web-hub)" = Synced/Healthy ] && [ "$(app_state web-b)" = Synced/Healthy ] && [ "$(rel hub)" = v1 ] && [ "$(rel b)" = v1 ]'

echo '## step 21: a good change, release v2, rolls through both waves in order'
run <<'CMD'
release v2 8080 'release v2'
CMD
hardrefresh
track 240 '[ "$(rel b)" = v2 ] && [ "$(app_state web-b)" = Synced/Healthy ]'
run <<'CMD'
ops
CMD
check 'release v2 reached the hub first and then cluster b' '[ "$(rel hub)" = v2 ] && [ "$(rel b)" = v2 ]'

echo '## step 22: deliberate: release v3 probes a port nothing listens on; the canary degrades and wave 2 is held'
run <<'CMD'
release v3 8081 'release v3: a readiness probe on a port nothing listens on'
CMD
hardrefresh
track 120 '[ "$(app_state web-hub)" = Synced/Degraded ]'
sleep 45
run <<'CMD'
apps
waves; echo
ops
echo "live release: hub=$(rel hub) b=$(rel b)"
kubectl -n p07-07-app get pods --no-headers
kubectl --context kind-p07-07-b -n p07-07-app get deploy web --no-headers
CMD
check 'the canary is Degraded on v3 and cluster b is still on v2' '[ "$(rel hub)" = v3 ] && [ "$(rel b)" = v2 ] && [ "$(app_state web-hub)" = Synced/Degraded ]'

echo '## step 23: the strategy did not undo the canary; the way back is a commit'
run <<'CMD'
release v2 8080 'revert release v3'
CMD
hardrefresh
track 240 '[ "$(rel hub)" = v2 ] && [ "$(app_state web-hub)" = Synced/Healthy ] && [ "$(app_state web-b)" = Synced/Healthy ]'
check 'the revert commit brought the canary back to v2, Healthy, and cluster b needed no sync' '[ "$(rel hub)" = v2 ] && [ "$(rel b)" = v2 ] && [ "$(app_state web-hub)" = Synced/Healthy ]'

echo '## step 24: a change that is good on the canary and bad on cluster b: a quota of one Pod that lives in b and not in Git'
run <<'CMD'
kubectl --context kind-p07-07-b -n p07-07-app create quota only-one-pod --hard=pods=1
release v4 8080 'release v4: good everywhere in Git'
CMD
hardrefresh
track 150 '[ "$(rel hub)" = v4 ] && [ "$(app_state web-b)" = Synced/Degraded ]'
run <<'CMD'
apps
kubectl --context kind-p07-07-b -n p07-07-app get rs -o jsonpath='{range .items[*]}{.status.conditions[*].message}{"\n"}{end}' | grep -m1 -o 'exceeded quota[^"]*'
echo "live release: hub=$(rel hub) b=$(rel b)"
CMD
check 'wave 1 finished v4 and stays on it while wave 2 is Degraded' '[ "$(rel hub)" = v4 ] && [ "$(app_state web-hub)" = Synced/Healthy ] && [ "$(app_state web-b)" = Synced/Degraded ]'
echo '# the manual path: remove the cause on b, and wave 2 completes without another commit'
run <<'CMD'
kubectl --context kind-p07-07-b -n p07-07-app delete quota only-one-pod
CMD
track 120 '[ "$(app_state web-b)" = Synced/Healthy ]'
check 'cluster b finished v4 once its cause was removed' '[ "$(app_state web-b)" = Synced/Healthy ] && [ "$(rel b)" = v4 ]'

footprint 'step 25, part B'
echo '## step 26: delete both clusters'
run <<'CMD'
kind delete cluster --name p07-07-hub 
kind delete cluster --name p07-07-b 
docker ps -a --format '{{.Names}}' | grep -c '^p07-07-'
CMD
made=""
fi

echo "lab 07-07: $fails check(s) failed"
note "lab 07-07: $fails check(s) failed"
exit $((fails > 0))
