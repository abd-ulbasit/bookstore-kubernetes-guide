#!/usr/bin/env bash
# Lab 07.04, steps 10a to 10l: Argo CD refuses to sync a commit that is not
# signed by a key the project trusts. Tier A (kind).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must hold no Argo CD custom resource definitions
# and no p07-04-gpg namespace (the preflight refuses, exit 2, because the lab
# installs Argo CD and removes its definitions at the end). Needs git, gpg,
# ssh-keygen, jq, helm and kubectl on a linux host. No cloud account and no
# credential is used. Nothing is downloaded as a binary: the chart comes from
# its OCI registry by version, the script compares the digest Helm reports
# with the one pinned below before it installs, and the images are pinned by
# digest.
#
# What it shows, in this order:
#   10a  two throwaway GnuPG keys and one SSH key, and a Git history that mixes
#        commits signed by each key with one unsigned commit
#   10b  a read-only Git server in a Pod (git daemon), the repository copied
#        into it, a default-deny NetworkPolicy that lets only the repo-server in
#   10c  Argo CD 3.5.6 from the pinned chart, in a namespace labelled restricted
#   10d  the Git server answers the repo-server and drops another Pod
#   10e  the two public keys added to argocd-gpg-keys-cm, then seen in the
#        repo-server's keyring
#   10f  an AppProject with signatureKeys naming one key, an Application on the
#        repository, and the signed commit syncing
#   10g  deliberate: an unsigned commit, refused in the Application status
#   10h  deliberate: a commit signed with an SSH key, refused
#   10i  deliberate: a commit signed by a key that is in the keyring but not in
#        the project, refused
#   10j  a signed commit on top of the three bad ones syncs, because
#        signatureKeys checks only the commit the revision points to
#   10k  the same project converted to sourceIntegrity in strict mode, which
#        checks the ancestors and refuses
#   10l  cleanup
#
# It creates three namespaces, all labelled restricted: p07-04-gpg-argocd,
# p07-04-gpg-git and p07-04-gpg-app. It also creates the Argo CD custom resource
# definitions and cluster roles, and on the machine that runs the script a bare
# Git repository and a throwaway GnuPG home. It deletes all of it. No lab
# workload is privileged. The Application deploys one ConfigMap.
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

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

NS_ARGO=p07-04-gpg-argocd
NS_GIT=p07-04-gpg-git
NS_APP=p07-04-gpg-app

found=$( { kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io'
           kubectl get ns -o name 2>/dev/null | grep p07-04-gpg; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Argo CD or p07-04-gpg objects:" >&2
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

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p charts srv
# GnuPG sockets need a short path, so the throwaway home is under /tmp.
export GNUPGHOME=$(mktemp -d /tmp/p0704gpg.XXXXXX)
chmod 700 "$GNUPGHOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
crds_ours=0

# The baseline fields of every running container in a namespace, as the API
# server holds them: pod-level fields count when the container sets none.
baseline_table() {
  { echo "POD CONTAINER NONROOT ROOTFS-RO ALLOW-PRIVESC DROP SECCOMP SA-TOKEN MEM-LIMIT"
    kubectl -n "$1" get pods -o json | jq -r '.items[] | select(.status.phase == "Running") | .spec as $s | (.metadata.name | sub("-[a-z0-9]+-[a-z0-9]{5}$"; "")) as $n | $s.containers[] | [$n, .name, ((.securityContext.runAsNonRoot // $s.securityContext.runAsNonRoot) | tostring), (.securityContext.readOnlyRootFilesystem | tostring), (.securityContext.allowPrivilegeEscalation | tostring), ((.securityContext.capabilities.drop // []) | join(",")), ((.securityContext.seccompProfile.type // $s.securityContext.seccompProfile.type) | tostring), ($s.automountServiceAccountToken | tostring), (.resources.limits.memory // "none")] | join(" ")'
  } | column -t
}

wait_gone() {
  local i n
  for i in $(seq 1 60); do
    n=$(kubectl get ns -o name | grep -c p07-04-gpg)
    [ "$n" = 0 ] && break
    sleep 3
  done
  echo "p07-04-gpg namespaces left: $n"
}

cleanup() {
  gpgconf --kill gpg-agent >/dev/null 2>&1
  if [ "$crds_ours" = 1 ]; then
    kubectl delete application,appproject -n $NS_ARGO --all --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall argocd -n $NS_ARGO >/dev/null 2>&1
    kubectl delete ns $NS_ARGO $NS_GIT $NS_APP --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep 'argoproj\.io' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete clusterrole,clusterrolebinding -l 'app.kubernetes.io/instance=argocd' --ignore-not-found >/dev/null 2>&1
  fi
  rm -rf "$GNUPGHOME" "$work"
}
trap cleanup EXIT

#############################################################################
echo '## step 10a: two throwaway GnuPG keys, one SSH key, and a repository that mixes signed and unsigned commits'
run <<'CMD'
git --version
gpg --version | head -1
helm version --short
kubectl version --client | head -1
CMD
run <<'CMD'
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p07-04 lab signer' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p07-04 lab other' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --list-keys --keyid-format long --with-colons 2>/dev/null | awk -F: '/^pub/ {k=$5} /^uid/ {print k, $10}'
ssh-keygen -q -t ed25519 -N '' -C p07-04-lab -f "$work/sshkey" && echo "ssh key: $(ssh-keygen -l -f "$work/sshkey.pub" | cut -d' ' -f1,2)"
CMD
SIGNER=$(gpg --list-keys --with-colons 'p07-04 lab signer' | awk -F: '/^pub/ {print $5}')
OTHER=$(gpg --list-keys --with-colons 'p07-04 lab other' | awk -F: '/^pub/ {print $5}')
export SIGNER OTHER
check 'both GnuPG keys exist and differ' '[ -n "$SIGNER" ] && [ -n "$OTHER" ] && [ "$SIGNER" != "$OTHER" ] && [ -s "$work/sshkey.pub" ]'
echo "lab ssh-ed25519 $(cut -d' ' -f2 "$work/sshkey.pub")" > "$work/allowed_signers"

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
git add app && git commit -q -S -m 'release v1, signed by the trusted key' && C1=$(git rev-parse HEAD)
sed -i 's/"v1"/"v2"/' app/configmap.yaml
git commit -q -a --no-gpg-sign -m 'release v2, unsigned' && C2=$(git rev-parse HEAD)
sed -i 's/"v2"/"v3"/' app/configmap.yaml
git -c gpg.format=ssh -c user.signingkey="$work/sshkey" commit -q -a -S -m 'release v3, signed with an SSH key' && C3=$(git rev-parse HEAD)
sed -i 's/"v3"/"v4"/' app/configmap.yaml
git -c user.signingkey="$OTHER" commit -q -a -S -m 'release v4, signed by the other key' && C4=$(git rev-parse HEAD)
export C1 C2 C3 C4
run <<'CMD'
git log --format='%h %G? %s'
git -c gpg.ssh.allowedSignersFile="$work/allowed_signers" log -1 --format='git itself reads the SSH signature on %h: %G?' "$C3"
CMD
check 'Git verifies the first and fourth commits and not the second' 'git verify-commit "$C1" && git verify-commit "$C4" && ! git verify-commit "$C2"'
cd "$work"
tick

#############################################################################
echo '## step 10b: a read-only Git server in a Pod, a default-deny NetworkPolicy, and the repository copied in'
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
git init -q --bare -b main srv/bookstore.git
git -C repo push -q ../srv/bookstore.git "$C1":refs/heads/main
# publish COMMIT: move main to COMMIT in the bare repository and copy the whole
# repository into the Pod. The Git server never receives a push: it has no
# receive-pack, and nothing outside this script can write to it.
publish() {
  git -C repo push -q ../srv/bookstore.git "$1":refs/heads/main || return 1
  tar -C srv -cf - bookstore.git |
    kubectl -n $NS_GIT exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/bookstore.git && tar -xf - -C /srv/git'
}
# From here the script owns the namespaces, so an interrupt cleans them up.
crds_ours=1
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns p07-04-gpg-argocd p07-04-gpg-git p07-04-gpg-app -L pod-security.kubernetes.io/enforce
kubectl apply -f gitd.yaml
kubectl -n p07-04-gpg-git rollout status deploy/gitd --timeout=240s
publish "$C1"
kubectl -n p07-04-gpg-git exec deploy/gitd -- git --git-dir=/srv/git/bookstore.git log --format='%h %s'
kubectl -n p07-04-gpg-git get networkpolicy
CMD
check 'the Git server Pod is running and serves the first commit' 'kubectl -n $NS_GIT get deploy gitd -o jsonpath="{.status.readyReplicas}" | grep -q 1 && kubectl -n $NS_GIT exec deploy/gitd -- git --git-dir=/srv/git/bookstore.git rev-parse main | grep -q "^$C1"'
tick

#############################################################################
echo '## step 10c: install Argo CD 3.5.6 from the pinned chart, in a namespace labelled restricted'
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
if grep -q "Digest: $ARGO_CHART_DIGEST" "$work/pull.out"; then
  echo ok > "$work/.digest-ok"
else
  echo "refusing to install: the chart pull did not report the pinned digest $ARGO_CHART_DIGEST" >&2
  exit 2
fi
run <<'CMD'
helm install argocd charts/argo-cd-10.11.6.tgz -n p07-04-gpg-argocd -f argo-values.yaml --wait --timeout 8m | head -3
kubectl -n p07-04-gpg-argocd get pods
kubectl -n p07-04-gpg-argocd get pods -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}' | sort -u
kubectl -n p07-04-gpg-argocd get networkpolicy -o name
CMD
check 'the chart digest is the pinned one, and the repo-server and controller are Ready' '[ -e "$work/.digest-ok" ] && kubectl -n $NS_ARGO get pods --no-headers | grep -q "argocd-repo-server.*1/1 *Running" && kubectl -n $NS_ARGO get pods --no-headers | grep -q "argocd-application-controller.*1/1 *Running"'
run <<'CMD'
baseline_table p07-04-gpg-argocd
baseline_table p07-04-gpg-git
CMD
tick

#############################################################################
echo '## step 10d: the Git server answers the repo-server, and drops a Pod in another namespace'
cat > probe.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe
  namespace: $NS_APP
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: $NS_APP
spec:
  serviceAccountName: probe
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: $ARGO_IMAGE
      command: ["timeout", "10", "git", "ls-remote", "$GIT_URL"]
      env:
        - name: HOME
          value: /tmp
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
kubectl apply -f probe.yaml >/dev/null 2>&1
run <<'CMD'
kubectl -n p07-04-gpg-argocd exec deploy/argocd-repo-server -c repo-server -- git ls-remote "$GIT_URL" | awk '{print substr($1,1,7), $2}'
CMD
check 'the repo-server reads the repository over git://' 'kubectl -n $NS_ARGO exec deploy/argocd-repo-server -c repo-server -- git ls-remote "$GIT_URL" | grep -q refs/heads/main'
for i in $(seq 1 40); do
  ph=$(kubectl -n $NS_APP get pod probe -o jsonpath='{.status.phase}' 2>/dev/null)
  case "$ph" in Succeeded|Failed) break ;; esac
  sleep 3
done
run <<'CMD'
kubectl -n p07-04-gpg-app get pod probe -o jsonpath='{.status.phase}{" exit="}{.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
kubectl -n p07-04-gpg-app logs probe
CMD
check 'the probe Pod in the other namespace timed out' '[ "$(kubectl -n $NS_APP get pod probe -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" = 124 ]'
kubectl -n $NS_APP delete pod probe --wait=false >/dev/null 2>&1
tick

#############################################################################
echo '## step 10e: add both public keys to argocd-gpg-keys-cm, and read the repo-server keyring'
jq -n --arg a "$SIGNER" --arg ak "$(gpg --armor --export "$SIGNER")" --arg b "$OTHER" --arg bk "$(gpg --armor --export "$OTHER")" \
  '{data: {($a): $ak, ($b): $bk}}' > gpg-keys-patch.json
run <<'CMD'
kubectl -n p07-04-gpg-argocd patch configmap argocd-gpg-keys-cm --type merge --patch-file gpg-keys-patch.json
kubectl -n p07-04-gpg-argocd get configmap argocd-gpg-keys-cm -o json | jq -r '.data | keys[]' | wc -l
CMD
for i in $(seq 1 40); do
  n=$(kubectl -n $NS_ARGO exec deploy/argocd-repo-server -c repo-server -- sh -c 'GNUPGHOME=/app/config/gpg/keys gpg --list-keys --keyid-format long 2>/dev/null' | grep -c -E "^uid.*p07-04 lab")
  [ "$n" = 2 ] && break
  sleep 3
done
run <<'CMD'
kubectl -n p07-04-gpg-argocd exec deploy/argocd-repo-server -c repo-server -- sh -c "GNUPGHOME=/app/config/gpg/keys gpg --list-keys --keyid-format long $SIGNER $OTHER 2>/dev/null" | grep -E '^(pub|uid)'
CMD
check 'the repo-server keyring holds both keys' '[ "$n" = 2 ]'
tick

#############################################################################
echo '## step 10f: a project that trusts one key through signatureKeys, an Application on the repository, and the signed commit syncing'
cat > argo-app.yaml <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p07-04-gpg
  namespace: $NS_ARGO
spec:
  description: Lab project, commits must be signed by one key
  sourceRepos:
    - "git://gitd.$NS_GIT.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: $NS_APP
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ConfigMap
  signatureKeys:
    - keyID: "$SIGNER"
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: release
  namespace: $NS_ARGO
spec:
  project: p07-04-gpg
  source:
    repoURL: $GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: $NS_APP
EOF
APP='kubectl -n p07-04-gpg-argocd get application release -o json'
# Ask Argo CD to compare the repository again and wait until it has done so for
# the given commit (the full id), whether the comparison passed or was refused.
#   look COMMIT
look() {
  local i t0
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n $NS_ARGO annotate application release argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 40); do
    if $APP | jq -e --arg c "$1" --arg t "$t0" '((.status.reconciledAt // "") >= $t) and ((.status.sync.revision // "") == $c or ((.status.conditions // []) | map((.message // "") | contains($c)) | any))' >/dev/null 2>&1; then
      echo "compared after about $((i * 3)) s"; return 0
    fi
    sleep 3
  done
  echo "not compared in 120 s"
  return 1
}
# Start a sync the way `argocd app sync` does, by setting the operation, and wait
# for it to finish.
sync_now() {
  local t0 i ph
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n $NS_ARGO patch application release --type merge -p '{"operation":{"sync":{}}}' >/dev/null
  for i in $(seq 1 30); do
    ph=$($APP | jq -r --arg t "$t0" 'if (.status.operationState.startedAt // "") >= $t then .status.operationState.phase else "" end')
    case "$ph" in Succeeded|Failed|Error) break ;; esac
    sleep 3
  done
  $APP | jq -c '.status.operationState | {phase, message}'
}
show() {
  $APP | jq -c '{sync: .status.sync.status, health: .status.health.status, revision: (.status.sync.revision // "none")[0:7], conditions: [.status.conditions[]? | {type, message}]}'
  echo "ConfigMap release version: $(kubectl -n p07-04-gpg-app get cm release -o jsonpath='{.data.version}' 2>/dev/null || echo none)"
}
version() { kubectl -n $NS_APP get cm release -o jsonpath='{.data.version}' 2>/dev/null; }

run <<'CMD'
kubectl apply -f argo-app.yaml
kubectl -n p07-04-gpg-argocd get appproject p07-04-gpg -o jsonpath='{.spec.signatureKeys}{"\n"}'
look "$C1"
show
sync_now
show
CMD
check 'the commit signed by the trusted key synced and the ConfigMap says v1' '[ "$(version)" = v1 ]'
tick

#############################################################################
echo '## step 10g: deliberate, the second commit is unsigned: Argo CD refuses it in the Application status'
publish "$C2"
run <<'CMD'
look "$C2"
show
sync_now
show
CMD
check 'the unsigned commit was refused with a ComparisonError and the ConfigMap still says v1' '[ "$(version)" = v1 ] && $APP | jq -e "[.status.conditions[]? | select(.type == \"ComparisonError\")] | length > 0"'
tick

#############################################################################
echo '## step 10h: deliberate, the third commit is signed with an SSH key, which Argo CD does not read'
publish "$C3"
run <<'CMD'
look "$C3"
show
sync_now
show
CMD
check 'the SSH-signed commit was refused and the ConfigMap still says v1' '[ "$(version)" = v1 ] && $APP | jq -e "[.status.conditions[]? | select(.type == \"ComparisonError\")] | length > 0"'
tick

#############################################################################
echo '## step 10i: deliberate, the fourth commit is signed by a key that is in the keyring but not in the project'
publish "$C4"
run <<'CMD'
look "$C4"
show
sync_now
show
CMD
check 'the commit signed by the other key was refused and the ConfigMap still says v1' '[ "$(version)" = v1 ] && $APP | jq -e "[.status.conditions[]? | select(.type == \"ComparisonError\")] | length > 0"'
tick

#############################################################################
echo '## step 10j: a fifth commit, signed by the trusted key, syncs even on top of the three bad ones'
cd repo || exit 1
sed -i 's/"v4"/"v5"/' app/configmap.yaml
git commit -q -a -S -m 'release v5, signed by the trusted key' && C5=$(git rev-parse HEAD)
export C5
cd "$work"
publish "$C5"
run <<'CMD'
look "$C5"
show
sync_now
show
git -C repo log --format='%h %G? %s'
CMD
check 'the signed head synced and the ConfigMap says v5' '[ "$(version)" = v5 ]'
tick

#############################################################################
echo '## step 10k: the same project converted to sourceIntegrity in strict mode, which checks every ancestor'
cd repo || exit 1
sed -i 's/"v5"/"v6"/' app/configmap.yaml
git commit -q -a -S -m 'release v6, signed by the trusted key' && C6=$(git rev-parse HEAD)
export C6
cd "$work"
publish "$C6"
cat > strict-patch.json <<EOF
{"spec":{"signatureKeys":null,"sourceIntegrity":{"git":{"policies":[{"repos":[{"url":"git://gitd.$NS_GIT.svc.cluster.local/*"}],"gpg":{"mode":"strict","keys":["$SIGNER"]}}]}}}}
EOF
run <<'CMD'
kubectl -n p07-04-gpg-argocd patch appproject p07-04-gpg --type merge --patch-file strict-patch.json
kubectl -n p07-04-gpg-argocd get appproject p07-04-gpg -o json | jq -c '.spec | {signatureKeys, mode: .sourceIntegrity.git.policies[0].gpg.mode}'
look "$C6"
show
sync_now
show
CMD
check 'strict mode refused the signed head over the unsigned history and the ConfigMap still says v5' '[ "$(version)" = v5 ] && $APP | jq -e "[.status.conditions[]? | select(.type == \"ComparisonError\")] | length > 0"'
tick

#############################################################################
echo '## step 10l: cleanup: everything this run created'
run <<'CMD'
kubectl -n p07-04-gpg-argocd delete application release --wait=false
helm uninstall argocd -n p07-04-gpg-argocd --wait --timeout 3m
kubectl delete ns p07-04-gpg-argocd p07-04-gpg-git p07-04-gpg-app --wait=false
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
note "Argo CD signatureKeys and sourceIntegrity verification against an in-cluster Git server ran; $fails check(s) failed"
[ "$fails" = 0 ]
