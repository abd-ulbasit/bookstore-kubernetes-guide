# Appendix G gauntlet, recording pack delivery-b: two scenarios of the delivery
# pack, written the way the framework's contract asks (g-gauntlet/smoke.sh is
# the reference). Sourced by g-gauntlet.sh; it defines functions and
# registrations only and runs nothing at source time.
#
#   37  argocd-invalidspec-destination  20 min  An Argo CD Application that does not sync
#   38  cert-manager-missing-issuer     15 min  A cert-manager Certificate that never becomes Ready
#
# Chapters they rest on. Scenario 37: 07.04 (GitOps with Argo CD: the install
# from the pinned chart, the git daemon Pod that serves the repository, and the
# AppProject that fences a tenant to one namespace; the recorded refusal of an
# Application whose destination is outside its project). Scenario 38: 11.12
# (PKI and workload identity: cert-manager from the pinned chart, a CA
# ClusterIssuer, and step 7, the Certificate whose issuer does not exist,
# debugged from the object chain).
#
# What this file creates.
#   Scenario 37, in prep: the namespaces g-s37-argocd, g-s37-git and g-s37-apps
#   (restricted); Argo CD 3.5.6 from chart 10.11.6 (a Helm release named argocd
#   in g-s37-argocd, with the CRDs and the ClusterRoles the chart makes); a git
#   daemon Deployment and Service in g-s37-git that serves one repository (a
#   ConfigMap) read-only; an AppProject g-s37 and an Application g-s37-web in
#   g-s37-argocd, which deploys the ConfigMap into g-s37-apps. The repository is
#   built under $G_HOME/work/37 and copied into the Pod. Inject changes the
#   Application's destination namespace; reset changes it back.
#   Scenario 38, in prep: the namespaces g-s38-certmanager and g-s38 (restricted);
#   cert-manager v1.21.3 from its chart (a Helm release named cert-manager in
#   g-s38-certmanager, with its CRDs, ClusterRoles and webhook configurations);
#   the ClusterIssuers g-s38-selfsigned and g-s38-ca and the root Certificate
#   g-s38-root with its Secret g-s38-ca. Inject applies the Certificate
#   g-s38-tls in g-s38; reset deletes it and the Secret cert-manager made.
#   No node files, no containers outside the cluster. The chart installs make
#   their own cluster-scoped objects and CRDs, which the cluster's deletion
#   removes; teardown needs no hook.
#
# Namespaces. g-s37-argocd and g-s38-certmanager have no NetworkPolicy of
# their own, as g_ns_open allows with a reason: the Argo CD controller and
# repo-server and cert-manager's controller, webhook and cainjector call the API
# server, which a default-deny egress policy would block. 07.04 and 11.12 make
# the same choice (they install into a namespace with no default-deny egress);
# Argo CD's chart adds its own ingress policies, and the chart is installed with
# defaultDenyIngress true as 07.04 does. g-s37-git and g-s37-apps and g-s38 use
# g_ns (default-deny with the DNS and same-namespace allows) and g-s37-git adds
# one allow, from the Argo CD repo-server on port 9418, as 07.04 does. There
# are no privileged namespaces. The fault of scenario 37 is the destination of
# an Application, and the fault of scenario 38 is the issuerRef of a
# Certificate: neither is a baseline setting.
#
# Baseline. The git daemon Pod carries the section 1 baseline (UID 999, which
# the Argo CD image declares; no token; read-only root; no capabilities;
# RuntimeDefault; requests and a memory limit; /tmp from an emptyDir). The two
# charts' Pods carry what the charts set, as in the chapters, with the resource
# limits of 07.04's values for Argo CD and limits added to the cert-manager
# values. Images are pinned by digest: the Argo CD and redis images as 07.04
# pins them, the five cert-manager images as 11.12 pins them. Both charts are
# pulled by version with Helm and compared with the OCI digest pinned below; a
# mismatch deletes the download and stops the prep, so nothing unchecked is
# installed.
#
# Naming: a helper function of this file starts with the scenario's prefix
# (s37_, s38_) or with the file's stem (delivery_b_); a variable starts with
# DELIVERY_B_.

readonly DELIVERY_B_ARGO_CHART=10.11.6
readonly DELIVERY_B_ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
readonly DELIVERY_B_ARGO_IMAGE=quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335 # v3.5.6
readonly DELIVERY_B_ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
readonly DELIVERY_B_REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
readonly DELIVERY_B_CM_CHART=v1.21.3
readonly DELIVERY_B_CM_CHART_DIGEST=sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
readonly DELIVERY_B_GIT_URL=git://gitd.g-s37-git.svc.cluster.local/web.git

g_register 37 delivery argocd-invalidspec-destination 20 "An Argo CD Application that does not sync"
g_register 38 delivery cert-manager-missing-issuer 15 "A cert-manager Certificate that never becomes Ready"

# delivery_b_pull_chart REF VERSION DIGEST DIR: pull an OCI chart with Helm,
# compare the digest Helm reports with the pin, and delete the file on a
# mismatch. Prints the path of the chart file on success; returns 1 otherwise.
delivery_b_pull_chart() {
  local ref=$1 ver=$2 digest=$3 dir=$4 out file
  mkdir -p "$dir"
  file="$dir/$(basename "$ref")-${ver}.tgz"
  rm -f "$file"
  out=$(g_helm pull "$ref" --version "$ver" -d "$dir" 2>&1) || { echo "chart pull failed: $out" >&2; return 1; }
  if printf '%s\n' "$out" | grep -q "^Digest: $digest\$" && [ -s "$file" ]; then
    printf '%s\n' "$file"
  else
    echo "CHART DIGEST MISMATCH for $ref $ver (expected $digest)" >&2
    printf '%s\n' "$out" >&2
    rm -f "$file"; return 1
  fi
}

# ================================================================================
# Scenario 37: an Application whose destination is outside its AppProject
# ================================================================================

s37_conditions() { kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.status.conditions}' 2>/dev/null; }
s37_invalid() { s37_conditions | grep -q InvalidSpecError; }
s37_not_invalid() { ! s37_invalid; }
s37_dest_ns() { kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.spec.destination.namespace}' 2>/dev/null; }
s37_dest_ok() { [ "$(s37_dest_ns)" = g-s37-apps ]; }
s37_sync() { kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.status.sync.status}' 2>/dev/null; }
s37_health() { kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.status.health.status}' 2>/dev/null; }
s37_synced() { [ "$(s37_sync)" = Synced ] && [ "$(s37_health)" = Healthy ]; }
s37_fence() { [ "$(kubectl -n g-s37-argocd get appproject g-s37 -o jsonpath='{range .spec.destinations[*]}{.namespace}{"\n"}{end}' 2>/dev/null)" = g-s37-apps ]; }
# True once the destination is the allowed one and Argo CD has dropped the
# condition. Fails at once while the destination is still outside the project,
# so a check before the fix does not wait.
# Argo CD compares again on its own within about three minutes, so the wait is long.
s37_cleared() { s37_dest_ok && g_wait 240 s37_not_invalid; }

# The project and the Application, labelled for the harness and for prep. The
# labels are written here so that reset can apply the same text.
s37_argo_yaml() {
  cat <<YAML
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: g-s37
  namespace: g-s37-argocd
  labels: {gauntlet.example/scenario: "37", gauntlet.example/prep: "true"}
spec:
  description: Tenant project, one destination namespace
  sourceRepos:
    - "git://gitd.g-s37-git.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: g-s37-apps
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ConfigMap
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: g-s37-web
  namespace: g-s37-argocd
  labels: {gauntlet.example/scenario: "37", gauntlet.example/prep: "true"}
spec:
  project: g-s37
  source:
    repoURL: $DELIVERY_B_GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: g-s37-apps
  syncPolicy:
    automated: {prune: false, selfHeal: false}
YAML
}

s37_values_yaml() {
  cat <<YAML
global:
  image:
    tag: "$DELIVERY_B_ARGO_IMAGE_TAG"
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
    tag: "$DELIVERY_B_REDIS_IMAGE_TAG"
  resources:
    requests: {cpu: 20m, memory: 32Mi}
    limits: {memory: 128Mi}
redisSecretInit:
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
YAML
}

s37_gitd_yaml() {
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: gitd, namespace: g-s37-git}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: gitd, namespace: g-s37-git}
spec:
  replicas: 1
  selector:
    matchLabels: {app: gitd}
  template:
    metadata:
      labels: {app: gitd}
    spec:
      serviceAccountName: gitd
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: gitd
          image: $DELIVERY_B_ARGO_IMAGE
          command: ["git"]
          args: ["daemon", "--verbose", "--export-all", "--reuseaddr", "--listen=0.0.0.0", "--port=9418", "--base-path=/srv/git", "/srv/git"]
          env:
            - {name: HOME, value: /tmp}
          ports:
            - {name: git, containerPort: 9418}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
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
metadata: {name: gitd, namespace: g-s37-git}
spec:
  selector: {app: gitd}
  ports:
    - {name: git, port: 9418, targetPort: git}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-repo-server, namespace: g-s37-git}
spec:
  podSelector:
    matchLabels: {app: gitd}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: g-s37-argocd}
          podSelector:
            matchLabels: {app.kubernetes.io/name: argocd-repo-server}
      ports:
        - {protocol: TCP, port: 9418}
YAML
}

# s37_publish: build the repository (one commit, a ConfigMap) under the work
# directory, then copy it into the git daemon Pod. The daemon serves
# upload-pack only, so nothing can push to it.
s37_publish() {
  local w="$G_HOME/work/37"
  rm -rf "$w/repo" "$w/srv"; mkdir -p "$w/repo/app" "$w/srv" || return 1
  cat > "$w/repo/app/configmap.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: web
data:
  version: "v1"
YAML
  # A subshell, so the Git settings do not leak into the harness's environment.
  (
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    git -C "$w/repo" init -q -b main && git -C "$w/repo" add app \
      && git -C "$w/repo" -c user.name=gauntlet -c user.email=gauntlet commit -q -m 'web v1' \
      && git init -q --bare -b main "$w/srv/web.git" \
      && git -C "$w/repo" push -q "$w/srv/web.git" main:refs/heads/main
  ) || return 1
  tar -C "$w/srv" -cf - web.git \
    | kubectl -n g-s37-git exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/web.git && tar -xf - -C /srv/git'
}

s37_prep() {
  local w="$G_HOME/work/37" chart
  mkdir -p "$w"
  g_ns_open 37 argocd "the Argo CD controller and repo-server call the API server; the chart adds its own ingress policies (07.04 makes the same choice)" >/dev/null || return 1
  g_ns 37 git >/dev/null || return 1
  g_ns 37 apps >/dev/null || return 1
  s37_gitd_yaml | g_apply 37 >/dev/null || return 1
  kubectl -n g-s37-git rollout status deployment/gitd --timeout=240s || return 1
  s37_publish || return 1
  chart=$(delivery_b_pull_chart oci://ghcr.io/argoproj/argo-helm/argo-cd "$DELIVERY_B_ARGO_CHART" "$DELIVERY_B_ARGO_CHART_DIGEST" "$w/charts") || return 1
  [ -s "$chart" ] || return 1
  s37_values_yaml > "$w/argo-values.yaml"
  g_helm upgrade --install argocd "$chart" -n g-s37-argocd -f "$w/argo-values.yaml" --wait --timeout 8m || return 1
  g_wait 120 sh -c 'kubectl get crd applications.argoproj.io appprojects.argoproj.io' || return 1
  s37_argo_yaml | kubectl apply -f - || return 1
  g_wait 300 s37_synced || return 1
  g_wait 60 s37_not_invalid
}

s37_inject() {
  kubectl -n g-s37-argocd patch application g-s37-web --type merge -p '{"spec":{"destination":{"namespace":"kube-system"}}}' || return 1
  g_wait 150 s37_invalid
}

s37_symptom() {
  g_say "Nothing new deploys: the Application g-s37-web in g-s37-argocd does not sync."
  g_each <<'CMD'
kubectl -n g-s37-argocd get application g-s37-web
CMD
}

s37_check() {
  g_check 'the Application has no InvalidSpecError condition' s37_cleared
  g_check 'the project still allows only the namespace g-s37-apps' s37_fence
  # Read as a second line, not a condition: an unreachable repository also leaves it Unknown.
  s37_dest_ok && g_wait 120 s37_synced
  g_say "sync status: $(s37_sync)"
  g_check_result
}

s37_reset() {
  # The project first (a reader may have widened it), then the Application.
  if kubectl -n g-s37-argocd get appproject g-s37 >/dev/null 2>&1; then
    kubectl -n g-s37-argocd patch appproject g-s37 --type merge -p '{"spec":{"destinations":[{"server":"https://kubernetes.default.svc","namespace":"g-s37-apps"}]}}'
  fi
  if kubectl -n g-s37-argocd get application g-s37-web >/dev/null 2>&1; then
    kubectl -n g-s37-argocd patch application g-s37-web --type merge -p '{"spec":{"project":"g-s37","destination":{"server":"https://kubernetes.default.svc","namespace":"g-s37-apps"}}}'
  else
    s37_argo_yaml | kubectl apply -f -
  fi
  kubectl -n g-s37-argocd annotate application g-s37-web argocd.argoproj.io/refresh=normal --overwrite
  g_wait 240 s37_not_invalid || return 1
  g_wait 240 s37_synced
}

# ================================================================================
# Scenario 38: a Certificate whose issuer does not exist
# ================================================================================

s38_cr_message() { kubectl -n g-s38 get certificaterequest -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}' 2>/dev/null; }
s38_blocked() { s38_cr_message | grep -q 'not found'; }
s38_issuer_name() { kubectl -n g-s38 get certificate g-s38-tls -o jsonpath='{.spec.issuerRef.name}' 2>/dev/null; }
s38_issuer_exists() { local n; n=$(s38_issuer_name); [ -n "$n" ] && kubectl get clusterissuer "$n" >/dev/null 2>&1; }
s38_ready_now() { [ "$(kubectl -n g-s38 get certificate g-s38-tls -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
# The Certificate reaches Ready; fails at once while its issuer does not exist.
s38_ready() { s38_issuer_exists && g_wait 90 s38_ready_now; }
s38_secret() { s38_issuer_exists && g_wait 60 kubectl -n g-s38 get secret g-s38-tls; }
s38_api_ready() { s38_issuers_yaml | kubectl apply --dry-run=server -f - >/dev/null 2>&1; }

s38_issuers_yaml() {
  cat <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: g-s38-selfsigned
  labels: {gauntlet.example/scenario: "38", gauntlet.example/prep: "true"}
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: g-s38-root
  namespace: g-s38-certmanager
  labels: {gauntlet.example/scenario: "38", gauntlet.example/prep: "true"}
spec:
  isCA: true
  commonName: g-s38-root
  secretName: g-s38-ca
  duration: 24h
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {group: cert-manager.io, kind: ClusterIssuer, name: g-s38-selfsigned}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: g-s38-ca
  labels: {gauntlet.example/scenario: "38", gauntlet.example/prep: "true"}
spec:
  ca:
    secretName: g-s38-ca
YAML
}

s38_values_yaml() {
  cat <<'YAML'
crds:
  enabled: true
  keep: false
global:
  leaderElection:
    namespace: g-s38-certmanager
image:
  digest: sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc  # cert-manager-controller v1.21.3
resources:
  requests: {cpu: 20m, memory: 64Mi}
  limits: {memory: 256Mi}
webhook:
  image:
    digest: sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458  # cert-manager-webhook v1.21.3
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
cainjector:
  image:
    digest: sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f  # cert-manager-cainjector v1.21.3
  resources:
    requests: {cpu: 10m, memory: 64Mi}
    limits: {memory: 256Mi}
acmesolver:
  image:
    digest: sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7  # cert-manager-acmesolver v1.21.3
startupapicheck:
  image:
    digest: sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1  # cert-manager-startupapicheck v1.21.3
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
YAML
}

s38_prep() {
  local w="$G_HOME/work/38" chart
  mkdir -p "$w"
  g_ns_open 38 certmanager "cert-manager's controller, webhook and cainjector call the API server (11.12 makes the same choice)" >/dev/null || return 1
  g_ns 38 >/dev/null || return 1
  chart=$(delivery_b_pull_chart oci://quay.io/jetstack/charts/cert-manager "$DELIVERY_B_CM_CHART" "$DELIVERY_B_CM_CHART_DIGEST" "$w/charts") || return 1
  [ -s "$chart" ] || return 1
  s38_values_yaml > "$w/cm-values.yaml"
  g_helm upgrade --install cert-manager "$chart" -n g-s38-certmanager -f "$w/cm-values.yaml" --wait --timeout 5m || return 1
  # The readiness guard: the webhook answers a server-side dry run of the issuers.
  g_wait 180 s38_api_ready || return 1
  s38_issuers_yaml | kubectl apply -f - || return 1
  kubectl wait --for=condition=Ready clusterissuer/g-s38-ca --timeout=120s
}

s38_inject() {
  g_apply 38 <<'YAML' || return 1
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: g-s38-tls, namespace: g-s38}
spec:
  secretName: g-s38-tls
  dnsNames: ["web.g-s38.example.test"]
  privateKey: {algorithm: ECDSA, size: 256, rotationPolicy: Always}
  issuerRef: {group: cert-manager.io, kind: ClusterIssuer, name: g-s38-ca-typo}
YAML
  g_wait 120 s38_blocked
}

s38_symptom() {
  g_say "A Certificate in the namespace g-s38 never becomes Ready."
  g_each <<'CMD'
kubectl get certificate -n g-s38
kubectl get certificaterequest -n g-s38
CMD
}

s38_check() {
  g_check 'the Certificate names a ClusterIssuer that exists' s38_issuer_exists
  g_check 'the Certificate is Ready' s38_ready
  g_check 'the Secret g-s38-tls exists' s38_secret
  g_check_result
}

s38_reset() {
  kubectl -n g-s38 delete certificate g-s38-tls --ignore-not-found --timeout=60s
  kubectl -n g-s38 delete certificaterequest --all --ignore-not-found --timeout=60s
  kubectl -n g-s38 delete secret --all --ignore-not-found --timeout=60s
  kubectl delete clusterissuer g-s38-ca-typo --ignore-not-found
  # The issuers prep made, in case the reader changed or deleted one.
  s38_issuers_yaml | kubectl apply -f - || return 1
  kubectl wait --for=condition=Ready clusterissuer/g-s38-ca --timeout=120s
}
