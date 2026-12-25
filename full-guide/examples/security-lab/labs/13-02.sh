#!/usr/bin/env bash
# Lab 13.02: the chapter's hands-on on one kind cluster. Kueue and Crossplane are installed from
# charts checked against a pinned SHA-256, Crossplane's RBAC manager off and its RBAC written by
# hand, the provider ClusterRole and the scope policy tried with dry runs as the provider's
# identity, and then the Composition brings a tenant up. The run fails if the provider can read
# a Secret, by can-i or by a real request with its own token. Crossplane and the
# provider run with --debug here, so that reconcile errors reach their logs. The tenant's
# LocalQueue is kueue.x-k8s.io/v1beta2, a Job is admitted through it, a deleted NetworkPolicy comes
# back, and deleting the tenant removes the namespace. It ends by showing what the API server says
# to a v1beta1 manifest.
#
# Needs a kind cluster (the kubectl context must start with kind-), kubectl 1.37, helm 3.22 and curl.
# About 15 minutes on a 4 vCPU runner, most of it the wait for drift to be healed. It does not
# remove what it installs: the harness deletes the cluster.
set +e

# Read commands from stdin, one per line: print each as "$ command" and run it, with its output below
# it and an [exit N] line when it fails. A blank line follows the block.
run() { local line rc; while IFS= read -r line; do printf '$ %s\n' "$line"; eval "$line" 2>&1; rc=$?; [ "$rc" -ne 0 ] && echo "[exit $rc]"; done; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

KUEUE_V=0.21.2 CROSSPLANE_V=2.4.3
KUEUE_CHART_SHA=1f3f3af5671175f1dabdf2ddea0c2eb505d0fd2eaccbd1d49a3882a38fcb3a94 # the release asset's digest
CROSSPLANE_CHART_SHA=eeace77cdc7e727a8400cb7a229e290d4d28dd730b440a1b06fb6df4569cd33c
KUEUE_TAG='v0.21.2@sha256:7df5b566a921c7ce1be9cc8813c424ea829f0cd9504d3a01d3e07d9cc7ee0d3d' # index digest of v0.21.2
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36

GUIDE=$(cd "$(dirname "$0")/../../.." && pwd)
P=examples/bookstore-platform
for t in curl kubectl helm; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
if kubectl get crd -o name 2>/dev/null | grep -qE 'kueue\.x-k8s\.io|crossplane\.io'; then
  echo "refusing to run: this cluster already has Kueue or Crossplane CRDs" >&2; exit 2; fi

work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
cp -r "$GUIDE/examples" "$work/" && cd "$work" || exit 1

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
get() { # NAME URL SHA256 DEST
  curl -fsSL --retry 3 -o "$4" "$2" || { echo "$1: download failed"; return 1; }
  [ "$(sha256_of "$4")" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$4"; return 1; }
}

echo '## step 1: the charts, checked against a pinned SHA-256, and the cluster'
get "Kueue chart $KUEUE_V" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz" "$KUEUE_CHART_SHA" "kueue-$KUEUE_V.tgz" || exit 2
get "Crossplane chart $CROSSPLANE_V" "https://charts.crossplane.io/stable/crossplane-$CROSSPLANE_V.tgz" "$CROSSPLANE_CHART_SHA" "crossplane-$CROSSPLANE_V.tgz" || exit 2
run <<'CMD'
kubectl version
helm version --short
kubectl get nodes -o name
CMD

echo '## step 2: Kueue, in a namespace labelled restricted, and the platform ClusterQueue'
run <<'CMD'
kubectl create namespace kueue-system
kubectl label namespace kueue-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm install kueue kueue-0.21.2.tgz -n kueue-system --wait --timeout 5m --set controllerManager.manager.image.tag="$KUEUE_TAG" | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl get pods -n kueue-system -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get crd clusterqueues.kueue.x-k8s.io localqueues.kueue.x-k8s.io resourceflavors.kueue.x-k8s.io -o jsonpath='{range .items[*]}{.metadata.name}{range .spec.versions[*]} {.name} served={.served} storage={.storage}{end}{"\n"}{end}'
kubectl apply -f examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml
kubectl wait --for=condition=Active clusterqueue/bookstore-platform-ml-cq --timeout=120s
kubectl get clusterqueue bookstore-platform-ml-cq -o jsonpath='{.apiVersion} cohortName={.spec.cohortName}{"\n"}'
CMD

echo '## step 3: the Crossplane namespace label and the chart pod template'
cat > crossplane-values.yaml <<'EOF'
rbacManager:
  deploy: false
securityContextCrossplane:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
  seccompProfile:
    type: RuntimeDefault
podSecurityContextCrossplane:
  runAsNonRoot: true
  seccompProfile:
    type: RuntimeDefault
EOF
run <<'CMD'
kubectl create namespace crossplane-system
kubectl label namespace crossplane-system pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm template crossplane crossplane-2.4.3.tgz -n crossplane-system --show-only templates/deployment.yaml > crossplane-deployment.yaml
kubectl apply --dry-run=server -f crossplane-deployment.yaml
CMD

echo '## step 4: the chart Deployment under restricted, with the values from section 1'
run <<'CMD'
helm template crossplane crossplane-2.4.3.tgz -n crossplane-values-check -f crossplane-values.yaml --show-only templates/deployment.yaml > crossplane-deployments.yaml
kubectl create namespace crossplane-values-check
kubectl label namespace crossplane-values-check pod-security.kubernetes.io/enforce=restricted
kubectl apply --dry-run=server -n crossplane-values-check -f crossplane-deployments.yaml
kubectl delete namespace crossplane-values-check
CMD

echo '## step 5: Crossplane without its RBAC manager, the hand-written RBAC, the provider and the function'
cat > provider.yaml <<'EOF'
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata: { name: provider-kubernetes }
spec:
  serviceAccountTemplate:
    metadata: { name: provider-kubernetes }
  # Lab only: reconcile errors are logged at debug level.
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          containers:
            - name: package-runtime
              args: [--debug]
---
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata: { name: provider-kubernetes }
spec:
  package: xpkg.crossplane.io/crossplane-contrib/provider-kubernetes@sha256:19bac959b88d49fee4f1b2cc76a085210a4663aff04a9d1a307ac7339e2ae82a
  runtimeConfigRef: { name: provider-kubernetes }
EOF
cat > function.yaml <<'EOF'
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata: { name: function-patch-and-transform }
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform@sha256:c05a9add149bfa6fd0e6fc485e669d60a5d50c2f816b8303af4d5a89586795d0
EOF
cat > providerconfig.yaml <<'EOF'
apiVersion: kubernetes.crossplane.io/v1alpha1
kind: ProviderConfig
metadata: { name: default }
spec:
  credentials: { source: InjectedIdentity }
EOF
run <<'CMD'
helm install crossplane crossplane-2.4.3.tgz -n crossplane-system -f crossplane-values.yaml --set 'args={--debug}' --wait --timeout 5m | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl get deployment -n crossplane-system -o name
kubectl apply -f examples/bookstore-platform/crossplane/crossplane-rbac.yaml
kubectl apply -f provider.yaml
kubectl wait --for=condition=Healthy provider/provider-kubernetes --timeout=300s
kubectl apply -f function.yaml
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout=300s
kubectl apply -f providerconfig.yaml
kubectl -n crossplane-system get pods -l pkg.crossplane.io/provider=provider-kubernetes -o jsonpath='{.items[0].spec.serviceAccountName}{"\n"}'
CMD

echo '## step 6: the tenant-admin role, the scoped ClusterRole and the bind rule'
cat > clusterrole.yaml <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: bookstore-platform-provider-kubernetes }
rules:
  - apiGroups: [""]
    resources: [namespaces, resourcequotas, limitranges]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [rbac.authorization.k8s.io]
    resources: [rolebindings]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [rbac.authorization.k8s.io]
    resources: [clusterroles]
    resourceNames: [bookstore-platform-tenant-admin]
    verbs: [bind]
  - apiGroups: [networking.k8s.io]
    resources: [networkpolicies]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [kueue.x-k8s.io]
    resources: [localqueues]
    verbs: [get, list, watch, create, update, patch, delete]
EOF
awk '/- apiGroups: \[rbac.authorization.k8s.io\]/ {held=$0; next}
     held != "" && /resources: \[clusterroles\]/ {getline; getline; held=""; next}
     held != "" {print held; held=""} {print}' clusterrole.yaml > clusterrole-nobind.yaml
export PROV="system:serviceaccount:crossplane-system:provider-kubernetes"
run <<'CMD'
kubectl apply -f examples/bookstore-platform/platform-base/01-rbac.yaml
kubectl create namespace bookstore-platform-acme-books
kubectl label namespace bookstore-platform-acme-books bookstore-platform.example.com/tenant=acme-books
kubectl create namespace bookstore-platform-untenanted
kubectl apply -f clusterrole-nobind.yaml
kubectl create clusterrolebinding bookstore-platform-provider-kubernetes --clusterrole=bookstore-platform-provider-kubernetes --serviceaccount=crossplane-system:provider-kubernetes
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl apply -f clusterrole.yaml
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
CMD

# FAIL unless the API server answers exactly "no" to get, list and watch on Secrets.
no_secrets() { # IDENTITY SCOPE_LABEL KUBECTL_SCOPE_ARGS...
  local who=$1 label=$2 verb ans; shift 2
  for verb in get list watch; do
    ans=$(kubectl auth can-i "$verb" secrets "$@" --as="$who" 2>/dev/null)
    check "can-i $verb secrets $label answers no" test "$ans" = no
  done
}

echo '## step 7: what the provider identity and Crossplane itself can reach'
run <<'CMD'
kubectl auth can-i create namespaces --as="$PROV"
kubectl auth can-i create networkpolicies -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i get secrets -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i list secrets -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i watch secrets -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i get secrets -n kube-system --as="$PROV"
kubectl auth can-i list secrets -n kube-system --as="$PROV"
kubectl auth can-i watch secrets -n kube-system --as="$PROV"
kubectl auth can-i get secrets -A --as="$PROV"
kubectl auth can-i list secrets -A --as="$PROV"
kubectl auth can-i watch secrets -A --as="$PROV"
kubectl auth can-i create clusterrolebindings --as="$PROV"
kubectl auth can-i '*' '*' --as="$PROV"
kubectl get clusterrolebinding -o custom-columns=NAME:.metadata.name,ROLE:.roleRef.name,SUBJECT:.subjects[*].name | grep -E '^NAME|crossplane|provider-kubernetes'
kubectl get clusterrole -o name | grep crossplane
kubectl auth can-i get secrets -A --as=system:serviceaccount:crossplane-system:crossplane
kubectl describe clusterrole crossplane | grep -E '^Name:|Resources|secrets'
CMD
# Crossplane's own identity: what else the chart's ClusterRole allows, and one real
# impersonated request with its own token.
export XP="system:serviceaccount:crossplane-system:crossplane"
run <<'CMD'
kubectl auth can-i impersonate serviceaccounts -n kube-system --as="$XP"
kubectl auth can-i create deployments -n kube-system --as="$XP"
kubectl auth can-i create mutatingwebhookconfigurations --as="$XP"
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ca.crt
kubectl --kubeconfig=xp.kubeconfig config set-cluster lab --server="$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')" --certificate-authority=ca.crt --embed-certs=true
kubectl --kubeconfig=xp.kubeconfig config set-credentials crossplane --token="$(kubectl create token crossplane -n crossplane-system --duration=10m)"
kubectl --kubeconfig=xp.kubeconfig config set-context crossplane --cluster=lab --user=crossplane
kubectl --kubeconfig=xp.kubeconfig config use-context crossplane
kubectl --kubeconfig=xp.kubeconfig auth whoami --as=system:serviceaccount:kube-system:default -o jsonpath='{.status.userInfo.username}{"\n"}'
CMD
echo '## step 8: the provider scope policy'
run <<'CMD'
kubectl apply -f examples/bookstore-platform/crossplane/provider-scope-policy.yaml
sleep 10
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl create rolebinding self-grant -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --serviceaccount=crossplane-system:provider-kubernetes --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-untenanted probe=1 --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-acme-books probe=1 --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-acme-books bookstore-platform.example.com/tenant=globex --overwrite --dry-run=server --as="$PROV"
CMD
# The policy must keep refusing: each request is tried as the provider and must fail with its message.
denied() { # WHY ARGS...
  local why=$1 out; shift
  out=$(kubectl "$@" --dry-run=server --as="$PROV" 2>&1) && return 1
  case "$out" in *"$why"*) return 0 ;; *) return 1 ;; esac
}
check "a RoleBinding outside a tenant namespace is refused" denied "bind roles only in a tenant namespace" create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins
check "updating a namespace that is no tenant's is refused" denied "only tenant namespaces" label namespace bookstore-platform-untenanted probe=1
check "changing the tenant label is refused" denied "tenant label" label namespace bookstore-platform-acme-books bookstore-platform.example.com/tenant=globex --overwrite
check "removing the tenant label is refused" denied "tenant label" label namespace bookstore-platform-acme-books bookstore-platform.example.com/tenant-
echo

echo '## step 9: deliberate check, a second identity bound to the same ClusterRole is not matched'
run <<'CMD'
kubectl create clusterrolebinding lookalike-check --clusterrole=bookstore-platform-provider-kubernetes --serviceaccount=crossplane-system:provider-kubernetes-abc123 --serviceaccount=other:provider-kubernetes
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as=system:serviceaccount:crossplane-system:provider-kubernetes-abc123
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as=system:serviceaccount:other:provider-kubernetes
kubectl delete clusterrolebinding lookalike-check
kubectl delete namespace bookstore-platform-acme-books bookstore-platform-untenanted
CMD

echo '## step 10: the XRD and the Composition'
run <<'CMD'
kubectl apply -f examples/bookstore-platform/crossplane/xrd-bookstoretenant.yaml
kubectl wait --for=condition=Established crd/bookstoretenants.platform.bookstore.example.com --timeout=120s
kubectl apply -f examples/bookstore-platform/crossplane/composition-bookstoretenant.yaml
sleep 10
kubectl api-resources --api-group=platform.bookstore.example.com
sed -e 's/name: acme-books$/name: system/' -e 's/tenantName: acme-books/tenantName: system/' examples/bookstore-platform/crossplane/sample-claim-acme-books.yaml > system-claim.yaml
kubectl apply --dry-run=server -f system-claim.yaml
CMD

echo '## step 11: the sample tenant comes up'
NS=bookstore-platform-acme-books
run <<'CMD'
kubectl apply -f examples/bookstore-platform/crossplane/sample-claim-acme-books.yaml
kubectl wait --for=condition=Ready bookstoretenant/acme-books --timeout=600s
sleep 30
kubectl get bookstoretenant acme-books
kubectl get ns bookstore-platform-acme-books -o jsonpath='{.metadata.labels}' | tr ',' '\n'; echo
kubectl get resourcequota,limitrange,rolebinding,networkpolicy,localqueue -n bookstore-platform-acme-books
kubectl get localqueue tenant-ml -n bookstore-platform-acme-books -o jsonpath='{.apiVersion} clusterQueue={.spec.clusterQueue}{"\n"}'
CMD
check "the XR is Ready" kubectl wait --for=condition=Ready bookstoretenant/acme-books --timeout=1s
check "the LocalQueue is Active" kubectl wait -n $NS --for=condition=Active localqueue/tenant-ml --timeout=60s
echo

echo "## step 11b: real requests with the provider's own token"
kubectl create secret generic probe-secret -n $NS --from-literal=k=v >/dev/null
kubectl create secret generic probe-secret -n kube-system --from-literal=k=v >/dev/null
# A kubeconfig that holds only the token: with --token on the admin kubeconfig, its client certificate would win.
run <<'CMD'
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ca.crt
kubectl --kubeconfig=prov.kubeconfig config set-cluster lab --server="$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')" --certificate-authority=ca.crt --embed-certs=true
TOKEN=$(kubectl create token provider-kubernetes -n crossplane-system --duration=1h)
kubectl --kubeconfig=prov.kubeconfig config set-credentials provider --token="$TOKEN"
kubectl --kubeconfig=prov.kubeconfig config set-context provider --cluster=lab --user=provider
kubectl --kubeconfig=prov.kubeconfig config use-context provider
kubectl --kubeconfig=prov.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig=prov.kubeconfig get objects.kubernetes.crossplane.io -o name | wc -l
kubectl --kubeconfig=prov.kubeconfig get secret probe-secret -n bookstore-platform-acme-books
kubectl --kubeconfig=prov.kubeconfig get secrets -n bookstore-platform-acme-books
kubectl --kubeconfig=prov.kubeconfig get --raw '/api/v1/namespaces/bookstore-platform-acme-books/secrets?watch=1&timeoutSeconds=5'
kubectl --kubeconfig=prov.kubeconfig get secret probe-secret -n kube-system
kubectl --kubeconfig=prov.kubeconfig get secrets -n kube-system
kubectl --kubeconfig=prov.kubeconfig get --raw '/api/v1/namespaces/kube-system/secrets?watch=1&timeoutSeconds=5'
kubectl --kubeconfig=prov.kubeconfig get secrets -A
kubectl --kubeconfig=prov.kubeconfig get --raw '/api/v1/secrets?watch=1&timeoutSeconds=5'
kubectl --kubeconfig=prov.kubeconfig create rolebinding self-grant -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --serviceaccount=crossplane-system:provider-kubernetes
CMD
# A refusal counts only if the request fails and the API server says why.
refused() { # WHY ARGS...
  local why=$1 out; shift
  out=$(kubectl --kubeconfig=prov.kubeconfig "$@" 2>&1) && return 1
  case "$out" in *"$why"*) return 0 ;; *) return 1 ;; esac
}
whoami_is_provider() { [ "$(kubectl --kubeconfig=prov.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}')" = "$PROV" ]; }
check "the token is the provider's" whoami_is_provider
check "the token works for the provider's own kinds" kubectl --kubeconfig=prov.kubeconfig get objects.kubernetes.crossplane.io
for n in $NS kube-system; do
  check "get one Secret in $n is refused" refused Forbidden get secret probe-secret -n $n
  check "list Secrets in $n is refused" refused Forbidden get secrets -n $n
  check "watch Secrets in $n is refused" refused Forbidden get --raw "/api/v1/namespaces/$n/secrets?watch=1&timeoutSeconds=5"
  no_secrets "$PROV" "in $n" -n $n
done
check "list Secrets cluster-wide is refused" refused Forbidden get secrets -A
check "watch Secrets cluster-wide is refused" refused Forbidden get --raw "/api/v1/secrets?watch=1&timeoutSeconds=5"
no_secrets "$PROV" "cluster-wide" -A
check "binding tenant-admin to itself is refused" refused "only the tenant's own admin group" create rolebinding self-grant -n $NS --clusterrole=bookstore-platform-tenant-admin --serviceaccount=crossplane-system:provider-kubernetes
echo

echo '## step 12: a Job in the tenant namespace is admitted through that LocalQueue'
cat > tenant-job.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: queue-probe
  namespace: $NS
  labels:
    kueue.x-k8s.io/queue-name: tenant-ml
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: probe
          image: $BUSYBOX
          command: ["sh", "-c", "echo admitted and ran"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 100m, memory: 32Mi }
            limits: { memory: 64Mi }
YAML
run <<'CMD'
kubectl apply -f tenant-job.yaml
kubectl wait -n bookstore-platform-acme-books --for=condition=Complete job/queue-probe --timeout=180s
kubectl get workloads -n bookstore-platform-acme-books -o custom-columns='QUEUE:.spec.queueName,CLUSTERQUEUE:.status.admission.clusterQueue,ADMITTED:.status.conditions[?(@.type=="Admitted")].status'
kubectl logs -n bookstore-platform-acme-books job/queue-probe
CMD
check "the Job completed" kubectl wait -n $NS --for=condition=Complete job/queue-probe --timeout=1s
run <<'CMD'
kubectl delete job queue-probe -n bookstore-platform-acme-books
CMD

echo '## step 13: delete the NetworkPolicy by hand and time its return'
run <<'CMD'
kubectl delete networkpolicy default-deny -n bookstore-platform-acme-books
CMD
t0=$SECONDS
until kubectl get networkpolicy default-deny -n $NS >/dev/null 2>&1; do
  [ $((SECONDS - t0)) -ge 900 ] && break
  sleep 5
done
echo "default-deny present again after $((SECONDS - t0)) seconds (polled every 5)"
run <<'CMD'
kubectl get networkpolicy -n bookstore-platform-acme-books
CMD
check "the deleted NetworkPolicy is back" kubectl get networkpolicy default-deny -n $NS

echo '## step 13b: did either controller hit a refusal?'
# Both run with --debug, so reconcile errors are in the logs. Forbidden lines there, in the events
# and in the objects' conditions, then restarts of every Crossplane pod.
run <<'CMD'
kubectl logs -n crossplane-system deployment/crossplane --all-containers | grep -ci forbidden
kubectl logs -n crossplane-system -l pkg.crossplane.io/provider=provider-kubernetes --tail=-1 | grep -ci forbidden
kubectl get events -A -o custom-columns=MESSAGE:.message | grep -ci forbidden
kubectl get bookstoretenants,objects.kubernetes.crossplane.io,providerconfigs.kubernetes.crossplane.io -o jsonpath='{range .items[*]}{.status.conditions}{"\n"}{end}' | grep -ci forbidden
kubectl get pods -n crossplane-system -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
CMD
read_xp() { kubectl logs -n crossplane-system deployment/crossplane --all-containers > xp.log && test -s xp.log; }
read_prov() { kubectl logs -n crossplane-system -l pkg.crossplane.io/provider=provider-kubernetes --tail=-1 > prov.log && test -s prov.log; }
read_events() { kubectl get events -A -o custom-columns=MESSAGE:.message > events.txt && test -s events.txt; }
read_conditions() { kubectl get bookstoretenants,objects.kubernetes.crossplane.io,providerconfigs.kubernetes.crossplane.io -o jsonpath='{range .items[*]}{.status.conditions}{"\n"}{end}' > conditions.txt && test -s conditions.txt; }
check "Crossplane's log was read" read_xp
check "the provider's log was read" read_prov
check "Crossplane logged at debug level" grep -q DEBUG xp.log
check "the provider logged at debug level" grep -q DEBUG prov.log
check "the events were read" read_events
check "the conditions were read" read_conditions
none_forbidden() { local f; for f in xp.log prov.log events.txt conditions.txt; do [ -f "$f" ] || return 1; done; ! grep -i forbidden xp.log prov.log events.txt conditions.txt; }
check "no refusal in the logs, events or conditions" none_forbidden
none_forbidden 2>/dev/null | head -5
echo

echo '## step 14: delete the tenant'
run <<'CMD'
kubectl delete bookstoretenant acme-books
kubectl wait --for=delete namespace/bookstore-platform-acme-books --timeout=900s
kubectl get ns bookstore-platform-acme-books
CMD
ns_gone() { [ -z "$(kubectl get ns $NS --ignore-not-found -o name)" ]; }
check "the tenant namespace is gone" ns_gone

echo '## step 14b: remove the XRD, which deletes its XRs as Crossplane'
run <<'CMD'
kubectl delete compositeresourcedefinition bookstoretenants.platform.bookstore.example.com --timeout=180s
CMD
xrd_gone() { [ -z "$(kubectl get crd bookstoretenants.platform.bookstore.example.com --ignore-not-found -o name)" ]; }
check "the XRD and its CRD are gone" xrd_gone

echo '## step 15: deliberate checks, the old API version and the old field name'
sed -e 's#kueue.x-k8s.io/v1beta2#kueue.x-k8s.io/v1beta1#' -e 's/^  cohortName:/  cohort:/' examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml > old-v1beta1.yaml
sed -e 's/^  cohortName:/  cohort:/' examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml > half-converted.yaml
run <<'CMD'
kubectl apply --dry-run=server -f old-v1beta1.yaml
kubectl apply --dry-run=server -f half-converted.yaml
CMD

echo "failed checks: $FAILS"
[ "$FAILS" -eq 0 ]
