#!/usr/bin/env bash
# Lab 13.02: the chapter's hands-on on one kind cluster. Kueue and Crossplane are installed from
# charts checked against a pinned SHA-256, the provider ClusterRole and the scope policy are tried
# with dry runs as the provider's identity, and then the Composition brings a tenant up: its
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
securityContextRBACManager:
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
podSecurityContextRBACManager:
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

echo '## step 4: the chart Deployments under restricted, with the values from section 1'
run <<'CMD'
helm template crossplane crossplane-2.4.3.tgz -n crossplane-values-check -f crossplane-values.yaml --show-only templates/deployment.yaml --show-only templates/rbac-manager-deployment.yaml > crossplane-deployments.yaml
kubectl create namespace crossplane-values-check
kubectl label namespace crossplane-values-check pod-security.kubernetes.io/enforce=restricted
kubectl apply --dry-run=server -n crossplane-values-check -f crossplane-deployments.yaml
kubectl delete namespace crossplane-values-check
CMD

echo '## step 5: Crossplane, provider-kubernetes and the pipeline function'
cat > provider.yaml <<'EOF'
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata: { name: provider-kubernetes }
spec:
  serviceAccountTemplate:
    metadata: { name: provider-kubernetes }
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
helm install crossplane crossplane-2.4.3.tgz -n crossplane-system -f crossplane-values.yaml --wait --timeout 5m | grep -E '^(NAME|NAMESPACE|STATUS)'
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

echo '## step 7: what the provider identity can reach directly'
run <<'CMD'
kubectl auth can-i create namespaces --as="$PROV"
kubectl auth can-i create networkpolicies -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i get secrets -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i create clusterrolebindings --as="$PROV"
kubectl auth can-i '*' '*' --as="$PROV"
kubectl auth can-i get secrets -n kube-system --as="$PROV"
kubectl get clusterrolebinding -o custom-columns=NAME:.metadata.name,ROLE:.roleRef.name,SUBJECT:.subjects[*].name | grep -E '^NAME|provider-kubernetes'
kubectl get clusterrole -o name | grep -E 'crossplane:provider:provider-kubernetes-.*:system$' | xargs kubectl describe | grep -E '^Name:|Resources|secrets|configmaps|leases|events'
CMD

echo '## step 8: the provider scope policy'
run <<'CMD'
kubectl apply -f examples/bookstore-platform/crossplane/provider-scope-policy.yaml
sleep 10
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books --clusterrole=bookstore-platform-tenant-admin --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-untenanted probe=1 --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-acme-books probe=1 --dry-run=server --as="$PROV"
CMD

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

echo '## step 14: delete the tenant'
run <<'CMD'
kubectl delete bookstoretenant acme-books
kubectl wait --for=delete namespace/bookstore-platform-acme-books --timeout=900s
kubectl get ns bookstore-platform-acme-books
CMD

echo '## step 15: deliberate checks, the old API version and the old field name'
sed -e 's#kueue.x-k8s.io/v1beta2#kueue.x-k8s.io/v1beta1#' -e 's/^  cohortName:/  cohort:/' examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml > old-v1beta1.yaml
sed -e 's/^  cohortName:/  cohort:/' examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml > half-converted.yaml
run <<'CMD'
kubectl apply --dry-run=server -f old-v1beta1.yaml
kubectl apply --dry-run=server -f half-converted.yaml
CMD

echo "failed checks: $FAILS"
[ "$FAILS" -eq 0 ]
