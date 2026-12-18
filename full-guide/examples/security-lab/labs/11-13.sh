#!/usr/bin/env bash
# Chapter 11.13: a CRD API that lasts: validation, versions and storage
# migration. Tier A (kind).
#
# What it shows, on one CustomResourceDefinition (BookstoreTenant, the 11.02
# shape without the operator), in thirteen steps (the "## step N" lines):
#   1  the cluster: server version, and that the StorageVersionMigration API is
#      served with no runtime-config
#   2  the CRD at v1alpha1 with CEL rules, a transition rule, status, defaults;
#      three objects; the objects read back with printer columns and a field
#      selector
#   3  bad objects refused with the rule's own message and fieldPath
#      (deliberate), and a rule that does not compile refused (deliberate)
#   4  a transition rule refusing a change to an immutable field (deliberate);
#      a change to a mutable field accepted
#   5  the CEL cost budget: an unbounded rule refused, a bounded one accepted
#      (a server dry run; nothing is created)
#   6  status: the subresource, conditions as a map list, and a write to status
#      through the main resource ignored
#   7  ratcheting: the schema is tightened under an object that already breaks
#      the new rules; an unrelated update still passes, a change to the broken
#      field is refused (deliberate), a fix to it passes
#   8  v1beta1 added and made the storage version (conversion None, a schema-only
#      change); storedVersions before and after; what etcd holds per object;
#      no migration object appears by itself
#   9  removing v1alpha1 from the CRD is refused while it is in storedVersions
#      (deliberate)
#  10  a StorageVersionMigration rewrites the stored objects while v1alpha1 is
#      still served; storedVersions afterwards; what etcd holds now; a migration
#      for a resource that does not exist fails (deliberate)
#  11  v1alpha1 stops being served, then leaves the CRD
#  12  a second CRD (gadgets): storedVersions trimmed by hand before the objects
#      are rewritten, the version dropped, and the objects unreadable
#      (deliberate); the recovery
#  13  the footprint, then cleanup
#
# Run this ONLY against a kind cluster you own (or were given), from the
# repository root, with the context of that cluster current. It checks that the
# context starts with kind-. Nothing here reaches a cloud account.
#
# What it creates. Namespace p11-13-api, labelled restricted, which holds only
# custom resources: the lab runs no Pod, so the section 1 baseline has no
# workload to apply to. One CustomResourceDefinition,
# bookstoretenants.lab.p11-13.example, which has no controller and no
# conversion webhook, and a second one, gadgets.lab.p11-13.example, for step 12.
# Three StorageVersionMigrations named p11-13-*. The cost-budget step applies
# scratch CRDs only as server dry runs. Everything it created is deleted at the
# end.
#
# The cluster. When the lab runs under the harness, etcd runs with
# unsafe-no-fsync (the lab cluster is disposable and the host's disk is slow).
# Never set that on a cluster whose data you need. Steps 8 to 12 read the
# stored objects with etcdctl through kubectl exec into the etcd Pod; the
# footprint at the end calls docker, which must be local to this machine.
#
# Tools. The script uses kubectl and jq from the machine and records their
# versions. No tool is downloaded, so there is nothing to check a hash against.
# No image is pulled beyond the ones the kind node already runs.
#
# The steps that fail on purpose are labelled "deliberate".
set +e

# Read commands from stdin, one per line, print each exactly as it runs, then run it.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
# Remote-engine guard: the footprint at the end calls docker, which must be local to this machine.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }
for res in ns/p11-13-api crd/bookstoretenants.lab.p11-13.example crd/gadgets.lab.p11-13.example storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants; do
  if kubectl get "$res" >/dev/null 2>&1; then
    echo "refusing to run: $res exists and the cleanup would delete it" >&2; exit 2
  fi
done

GROUP=lab.p11-13.example
NS=p11-13-api
work=$(mktemp -d)
cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  cd / || true
  kubectl delete storageversionmigration.storagemigration.k8s.io p11-13-bookstoretenants p11-13-nosuchthings p11-13-gadgets --ignore-not-found --timeout=60s >/dev/null 2>&1
  kubectl delete ns "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  kubectl delete crd "bookstoretenants.$GROUP" "gadgets.$GROUP" --ignore-not-found --timeout=120s >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$work"' EXIT
cd "$work" || exit 2

# ---------------------------------------------------------------------------
# The CRD, in five stages. crd FILE TIGHT ALPHA BETA writes one stage.
#   TIGHT  0 or 1: 1 adds the pattern on domain and the CEL rule on owner
#   ALPHA  none, or SERVED,STORAGE,DEPRECATED for v1alpha1 (true or false each)
#   BETA   none, or SERVED,STORAGE for v1beta1
# The two versions share one schema, except that v1beta1 adds spec.costCenter
# with a default. That is a schema-only change, so conversion stays None.
# ---------------------------------------------------------------------------
version() { # name served storage deprecated tight beta
  local name=$1 served=$2 storage=$3 depr=$4 tight=$5 beta=$6
  local pattern='' rule='' cc='' sel=''
  [ "$tight" = 1 ] && pattern="                  pattern: '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?\$'"
  if [ "$tight" = 1 ]; then rule="                  x-kubernetes-validations:
                    - rule: \"self.matches('^[a-z][a-z0-9-]*\$')\"
                      message: \"owner must be a lowercase DNS label\""; fi
  [ "$beta" = 1 ] && sel="        - jsonPath: .spec.costCenter"
  if [ "$beta" = 1 ]; then cc="                costCenter:
                  type: string
                  maxLength: 32
                  default: unassigned"; fi
  {
    echo "    - name: $name"
    echo "      served: $served"
    echo "      storage: $storage"
    if [ "$depr" = true ]; then
      echo "      deprecated: true"
      echo "      deprecationWarning: \"$GROUP/$name BookstoreTenant is deprecated; use $GROUP/v1beta1\""
    fi
    cat <<YAML
      subresources:
        status: {}
      selectableFields:
        - jsonPath: .spec.tier
${sel}
      additionalPrinterColumns:
        - { name: Tier, type: string, jsonPath: .spec.tier }
        - { name: Replicas, type: integer, jsonPath: .spec.replicas }
        - { name: Domain, type: string, jsonPath: .spec.domain }
        - { name: Age, type: date, jsonPath: .metadata.creationTimestamp }
      schema:
        openAPIV3Schema:
          type: object
          required: [spec]
          properties:
            spec:
              type: object
              required: [tenantName, tier]
              x-kubernetes-validations:
                - rule: "self.minReplicas <= self.replicas && self.replicas <= self.maxReplicas"
                  messageExpression: "'tenant ' + self.tenantName + ' needs minReplicas <= replicas <= maxReplicas'"
                  fieldPath: ".replicas"
                - rule: "self.tier != 'small' || self.replicas <= 2"
                  message: "a small tenant runs at most 2 replicas"
                  reason: FieldValueForbidden
                  fieldPath: ".replicas"
              properties:
                tenantName:
                  type: string
                  maxLength: 40
                  pattern: '^[a-z][a-z0-9-]*\$'
                  x-kubernetes-validations:
                    - rule: "self == oldSelf"
                      message: "tenantName is immutable"
                tier:
                  type: string
                  enum: [small, medium, large]
                replicas:
                  type: integer
                  minimum: 0
                  maximum: 5
                  default: 1
                minReplicas:
                  type: integer
                  minimum: 0
                  default: 1
                maxReplicas:
                  type: integer
                  maximum: 5
                  default: 5
                domain:
                  type: string
                  maxLength: 253
${pattern}
                owner:
                  type: string
                  maxLength: 63
${rule}
${cc}
            status:
              type: object
              properties:
                phase:
                  type: string
                  maxLength: 32
                observedGeneration:
                  type: integer
                  format: int64
                conditions:
                  type: array
                  maxItems: 8
                  x-kubernetes-list-type: map
                  x-kubernetes-list-map-keys: [type]
                  items:
                    type: object
                    required: [type, status, reason]
                    properties:
                      type: { type: string, maxLength: 63 }
                      status: { type: string, enum: ["True", "False", "Unknown"] }
                      reason: { type: string, maxLength: 63 }
                      message: { type: string, maxLength: 256 }
                      lastTransitionTime: { type: string, format: date-time }
YAML
  } | grep -v '^$'
}
crd() { # file tight alpha beta
  local file=$1 tight=$2 alpha=$3 beta=$4 a b
  {
    cat <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: bookstoretenants.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names:
    plural: bookstoretenants
    singular: bookstoretenant
    kind: BookstoreTenant
    listKind: BookstoreTenantList
  conversion:
    strategy: None
  versions:
YAML
    if [ "$alpha" != none ]; then IFS=, read -r a1 a2 a3 <<<"$alpha"; version v1alpha1 "$a1" "$a2" "$a3" "$tight" 0; fi
    if [ "$beta" != none ]; then IFS=, read -r b1 b2 <<<"$beta"; version v1beta1 "$b1" "$b2" false "$tight" 1; fi
  } > "$file"
}
# Apply a CRD file, then give the API server a moment to load the new schema.
applycrd() { printf '$ kubectl apply -f %s\n' "$1"; kubectl apply -f "$1" 2>&1; sleep 5; echo; }
# Print what changed between two stages, without the file header lines.
crddiff() { printf '$ diff -u %s %s\n' "$1" "$2"; diff -u "$1" "$2" | tail -n +3; echo; }

# What etcd holds for each tenant: the apiVersion the object was stored at.
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name)
ETCD_FLAGS="--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
stored() { # the plural, bookstoretenants by default
  local k v
  for k in $(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS get "/registry/$GROUP/${1:-bookstoretenants}/$NS/" --prefix --keys-only 2>/dev/null); do
    v=$(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS get "$k" --print-value-only 2>/dev/null)
    printf '%-7s %s %s\n' "${k##*/}" "$(printf '%s' "$v" | grep -ao '^{"apiVersion":"[^"]*"' | cut -d'"' -f4)" "$(printf '%s' "$v" | grep -ao '"costCenter":"[^"]*"')"
  done
}

echo '## step 1: the cluster, and the StorageVersionMigration API'
each <<'CMD'
kubectl version --client | head -1
kubectl version -o json | jq -r '"server " + .serverVersion.gitVersion'
jq --version
kubectl api-resources --api-group=storagemigration.k8s.io
kubectl get --raw /apis/storagemigration.k8s.io/v1 | jq -r '.groupVersion'
CMD

echo '## step 2: the CRD at v1alpha1, the objects it holds, and how they read back'
each <<'CMD'
kubectl create namespace p11-13-api
kubectl label namespace p11-13-api pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
CMD
crd crd-1.yaml 0 true,true,false none
echo '$ cat crd-1.yaml'
cat crd-1.yaml
echo
applycrd crd-1.yaml
cat >acme.yaml <<YAML
apiVersion: $GROUP/v1alpha1
kind: BookstoreTenant
metadata:
  name: acme
  namespace: $NS
spec:
  tenantName: acme
  tier: medium
  replicas: 2
  domain: acme.example.com
  owner: team-books
YAML
cat >legacy.yaml <<YAML
apiVersion: $GROUP/v1alpha1
kind: BookstoreTenant
metadata:
  name: legacy
  namespace: $NS
spec:
  tenantName: legacy
  tier: small
  domain: Shop.Example.COM
  owner: Team_Books
YAML
cat >third.yaml <<YAML
apiVersion: $GROUP/v1alpha1
kind: BookstoreTenant
metadata:
  name: third
  namespace: $NS
spec:
  tenantName: third
  tier: large
  replicas: 3
YAML
each <<'CMD'
kubectl apply -f acme.yaml -f legacy.yaml -f third.yaml
kubectl -n p11-13-api get bookstoretenants
kubectl -n p11-13-api get bookstoretenants --field-selector spec.tier=small
kubectl -n p11-13-api get bookstoretenant third -o jsonpath='{.spec}{"\n"}'
CMD

echo '## step 3: bad objects, refused with the rule message and the field path (deliberate)'
bad() { # file, then the spec lines
  local f=$1; shift
  { printf 'apiVersion: %s/v1alpha1\nkind: BookstoreTenant\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n' "$GROUP" "${f%.yaml}" "$NS"; printf '  %s\n' "$@"; } > "$f"
}
bad bad-range.yaml 'tenantName: bad-range' 'tier: medium' 'replicas: 4' 'maxReplicas: 3'
bad bad-small.yaml 'tenantName: bad-small' 'tier: small' 'replicas: 3'
bad bad-schema.yaml 'tenantName: Bad_Name' 'tier: huge'
echo '$ cat bad-range.yaml bad-small.yaml bad-schema.yaml'
cat bad-range.yaml bad-small.yaml bad-schema.yaml
echo
each <<'CMD'
kubectl apply --dry-run=server -f bad-range.yaml
kubectl apply --dry-run=server -f bad-small.yaml
kubectl apply --dry-run=server -f bad-schema.yaml
CMD
cat >bad-rule.yaml <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: broken.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names: { plural: broken, singular: broken, kind: Broken, listKind: BrokenList }
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                size: { type: integer }
              x-kubernetes-validations:
                - rule: "self.sizee > 0"
YAML
echo '## step 3b: a rule that does not compile is refused when the CRD is applied (deliberate)'
each <<'CMD'
kubectl apply --dry-run=server -f bad-rule.yaml
CMD

echo '## step 4: a transition rule: tenantName cannot change, replicas can (deliberate refusal first)'
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"spec":{"tenantName":"acme2"}}'
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"spec":{"replicas":3}}'
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.spec.tenantName} {.spec.replicas}{"\n"}'
CMD

echo '## step 5: the CEL cost budget, as a server dry run (nothing is created)'
costcrd() { # file bounded(0|1): the same rule with and without length limits
  local file=$1 limits='' ml=''
  [ "$2" = 1 ] && { limits="                  maxItems: 25"; ml="                    maxLength: 10"; }
  cat > "$file" <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: costs.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names: { plural: costs, singular: cost, kind: Cost, listKind: CostList }
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                hosts:
                  type: array
${limits}
                  items:
                    type: string
${ml}
                  x-kubernetes-validations:
                    - rule: "self.all(h, h.contains('.example.com'))"
YAML
  grep -v '^$' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}
costcrd cost-unbounded.yaml 0
costcrd cost-bounded.yaml 1
echo '$ diff -u cost-unbounded.yaml cost-bounded.yaml'
diff -u cost-unbounded.yaml cost-bounded.yaml | tail -n +3
echo
each <<'CMD'
kubectl apply --dry-run=server -f cost-unbounded.yaml
kubectl apply --dry-run=server -f cost-bounded.yaml
CMD
# A message can blow the budget too: the estimator takes string(int) as unbounded.
cat >cost-message.yaml <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: messages.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names: { plural: messages, singular: message, kind: Message, listKind: MessageList }
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                low: { type: integer }
                high: { type: integer }
              x-kubernetes-validations:
                - rule: "self.low <= self.high"
                  messageExpression: "'low ' + string(self.low) + ' is above high'"
YAML
echo '## step 5, deliberate: a rule that is cheap, with a message that is not'
each <<'CMD'
kubectl apply --dry-run=server -f cost-message.yaml
CMD

echo '## step 6: status is a subresource, conditions are a map list'
cat >conditions.json <<'JSON'
{"status":{"phase":"Ready","observedGeneration":1,"conditions":[
 {"type":"Ready","status":"True","reason":"Reconciled","lastTransitionTime":"2026-12-18T10:00:00Z"},
 {"type":"Degraded","status":"False","reason":"NoProblem","lastTransitionTime":"2026-12-18T10:00:00Z"}]}}
JSON
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant acme --type=merge --subresource=status --patch-file conditions.json
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.status.phase} {.status.conditions[*].type}{"\n"}'
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"status":{"phase":"Hacked"}}'
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.status.phase}{"\n"}'
CMD
echo '## step 6, deliberate: a condition status outside True, False and Unknown is refused'
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant acme --type=merge --subresource=status -p '{"status":{"conditions":[{"type":"Ready","status":"Maybe","reason":"Reconciled"}]}}'
CMD

echo '## step 7: ratcheting. Tighten the schema under an object that already breaks it'
crd crd-2.yaml 1 true,true,false none
crddiff crd-1.yaml crd-2.yaml
applycrd crd-2.yaml
each <<'CMD'
kubectl -n p11-13-api get bookstoretenant legacy -o jsonpath='{.spec.domain} {.spec.owner}{"\n"}'
CMD
echo '## step 7, deliberate: a new object with the same values is refused'
cat >legacy-copy.yaml <<YAML
apiVersion: $GROUP/v1alpha1
kind: BookstoreTenant
metadata:
  name: legacy-copy
  namespace: $NS
spec:
  tenantName: legacy-copy
  tier: small
  domain: Shop.Example.COM
  owner: Team_Books
YAML
each <<'CMD'
kubectl apply -f legacy-copy.yaml
CMD
echo '## step 7: an update that leaves the broken fields alone passes'
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"replicas":2}}'
kubectl -n p11-13-api get bookstoretenant legacy -o jsonpath='{.spec.replicas} {.spec.domain} {.spec.owner}{"\n"}'
CMD
echo '## step 7, deliberate: an update that changes a broken field to another broken value is refused'
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"domain":"Other.Example.COM"}}'
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"owner":"Other_Team"}}'
CMD
echo '## step 7: a fix passes'
each <<'CMD'
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"domain":"shop.example.com","owner":"team-books"}}'
CMD

echo '## step 8: v1beta1 added and made the storage version (conversion None)'
each <<'CMD'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
type stored | tail -n +2
stored
CMD
crd crd-3.yaml 1 true,false,true true,true
crddiff crd-2.yaml crd-3.yaml
applycrd crd-3.yaml
each <<'CMD'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage} deprecated={.deprecated}{"\n"}{end}'
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example
kubectl -n p11-13-api get bookstoretenant.v1beta1.lab.p11-13.example third -o jsonpath='{.apiVersion} {.spec.costCenter}{"\n"}'
kubectl -n p11-13-api get bookstoretenant.v1alpha1.lab.p11-13.example third -o jsonpath='{.apiVersion} [{.spec.costCenter}]{"\n"}'
stored
CMD
cat >fresh.yaml <<YAML
apiVersion: $GROUP/v1beta1
kind: BookstoreTenant
metadata:
  name: fresh
  namespace: $NS
spec:
  tenantName: fresh
  tier: medium
YAML
each <<'CMD'
kubectl apply -f fresh.yaml
kubectl -n p11-13-api patch bookstoretenant.v1beta1.lab.p11-13.example acme --type=merge -p '{"spec":{"replicas":2}}'
stored
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
kubectl get storageversionmigrations.storagemigration.k8s.io
CMD

echo '## step 9: the CRD cannot drop v1alpha1 while objects may still be stored at it (deliberate)'
crd crd-4.yaml 1 false,false,true true,true
crd crd-5.yaml 1 none true,true
each <<'CMD'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
kubectl apply -f crd-5.yaml
stored
CMD

# Debugging aid, stderr only (the transcript does not hold it): when a migration did not
# succeed, show its status and what the controller manager logged about it.
diag() { { echo "[diag] $1"; kubectl get storageversionmigration.storagemigration.k8s.io "$1" -o yaml | sed -n '/^status:/,$p'; kubectl -n kube-system logs -l component=kube-controller-manager --tail=-1 | grep -i 'migrat\|p11-13\|storage' | tail -40; } >&2; }
# Wait until a migration has either succeeded or failed, for at most 3 minutes.
svm_wait() { local i=0; while [ $i -lt 180 ]; do kubectl get storageversionmigration.storagemigration.k8s.io "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>/dev/null | grep -q 'Succeeded=True\|Failed=True' && return 0; sleep 3; i=$((i+3)); done; return 1; }

echo '## step 10: a StorageVersionMigration rewrites the stored objects, while v1alpha1 is still served'
cat >svm.yaml <<'YAML'
apiVersion: storagemigration.k8s.io/v1
kind: StorageVersionMigration
metadata:
  name: p11-13-bookstoretenants
spec:
  resource:
    group: lab.p11-13.example
    resource: bookstoretenants
YAML
each <<'CMD'
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o custom-columns=NAME:.metadata.name,RV:.metadata.resourceVersion
kubectl -n p11-13-api get bookstoretenant.v1beta1.lab.p11-13.example third -o jsonpath='{.spec.costCenter}{"\n"}'
kubectl apply -f svm.yaml
kubectl wait --for=condition=Succeeded storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants --timeout=300s
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-bookstoretenants -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
stored
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o custom-columns=NAME:.metadata.name,RV:.metadata.resourceVersion
kubectl -n p11-13-api get bookstoretenant.v1beta1.lab.p11-13.example third -o jsonpath='{.spec.costCenter}{"\n"}'
CMD
[ "$(kubectl get storageversionmigration.storagemigration.k8s.io p11-13-bookstoretenants -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)" = True ] || diag p11-13-bookstoretenants
cat >svm-missing.yaml <<'YAML'
apiVersion: storagemigration.k8s.io/v1
kind: StorageVersionMigration
metadata:
  name: p11-13-nosuchthings
spec:
  resource:
    group: lab.p11-13.example
    resource: nosuchthings
YAML
echo '## step 10, deliberate: a migration for a resource that does not exist fails, and says so'
each <<'CMD'
kubectl apply -f svm-missing.yaml
kubectl wait --for=condition=Failed storageversionmigration.storagemigration.k8s.io/p11-13-nosuchthings --timeout=120s
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-nosuchthings -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl delete storageversionmigration.storagemigration.k8s.io p11-13-nosuchthings
CMD

echo '## step 11: v1alpha1 stops being served, then leaves the CRD'
crddiff crd-3.yaml crd-4.yaml
applycrd crd-4.yaml
each <<'CMD'
kubectl get --raw /apis/lab.p11-13.example/v1alpha1/namespaces/p11-13-api/bookstoretenants
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o name
CMD
crddiff crd-4.yaml crd-5.yaml
applycrd crd-5.yaml
each <<'CMD'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
kubectl -n p11-13-api get bookstoretenants
CMD

# ---------------------------------------------------------------------------
# Step 12: the wrong order, on a second CRD. gadgets has one field and two versions.
# ---------------------------------------------------------------------------
gadgetcrd() { # file alpha(served,storage|none) beta(served,storage)
  local file=$1 alpha=$2 beta=$3 a1 a2 b1 b2
  {
    cat <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: gadgets.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names: { plural: gadgets, singular: gadget, kind: Gadget, listKind: GadgetList }
  versions:
YAML
    for v in v1alpha1 v1beta1; do
      if [ "$v" = v1alpha1 ]; then IFS=, read -r a1 a2 <<<"$alpha"; [ "$alpha" = none ] && continue; sv=$a1; st=$a2
      else IFS=, read -r b1 b2 <<<"$beta"; [ "$beta" = none ] && continue; sv=$b1; st=$b2; fi
      cat <<YAML
    - name: $v
      served: $sv
      storage: $st
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                color: { type: string, maxLength: 16 }
YAML
    done
  } > "$file"
}
gadgetcrd gadget-1.yaml true,true none
gadgetcrd gadget-2.yaml true,false true,true
gadgetcrd gadget-5.yaml none true,true
cat >gadgets.yaml <<YAML
apiVersion: $GROUP/v1alpha1
kind: Gadget
metadata:
  name: red
  namespace: $NS
spec:
  color: red
---
apiVersion: $GROUP/v1alpha1
kind: Gadget
metadata:
  name: blue
  namespace: $NS
spec:
  color: blue
YAML
cat >svm-gadgets.yaml <<'YAML'
apiVersion: storagemigration.k8s.io/v1
kind: StorageVersionMigration
metadata:
  name: p11-13-gadgets
spec:
  resource:
    group: lab.p11-13.example
    resource: gadgets
YAML
echo '## step 12: a second CRD, gadgets. Two objects stored at v1alpha1, then v1beta1 becomes the storage version'
applycrd gadget-1.yaml
each <<'CMD'
kubectl apply -f gadgets.yaml
CMD
applycrd gadget-2.yaml
each <<'CMD'
kubectl get crd gadgets.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
stored gadgets
CMD
echo '## step 12, deliberate: storedVersions trimmed by hand before the objects are rewritten, then v1alpha1 dropped'
each <<'CMD'
kubectl patch crd gadgets.lab.p11-13.example --subresource=status --type=merge -p '{"status":{"storedVersions":["v1beta1"]}}'
kubectl apply -f gadget-5.yaml
kubectl -n p11-13-api get gadgets.v1beta1.lab.p11-13.example
CMD
echo '## step 12: recovery. The version goes back into the CRD, storedVersions says what the objects need, then the migration runs'
each <<'CMD'
kubectl apply -f gadget-2.yaml
kubectl patch crd gadgets.lab.p11-13.example --subresource=status --type=merge -p '{"status":{"storedVersions":["v1alpha1","v1beta1"]}}'
kubectl -n p11-13-api get gadgets.v1beta1.lab.p11-13.example
CMD
# Let the controller manager settle after the CRD change before it is asked to migrate.
sleep 60
each <<'CMD'
kubectl apply -f svm-gadgets.yaml
svm_wait p11-13-gadgets
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-gadgets -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl get crd gadgets.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
stored gadgets
CMD
[ "$(kubectl get storageversionmigration.storagemigration.k8s.io p11-13-gadgets -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)" = True ] || diag p11-13-gadgets

echo '## step 13: the footprint, then clean up'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
cat /proc/pressure/memory
CMD
cleanup
each <<'CMD'
kubectl get ns p11-13-api 2>&1 | tail -1
kubectl get crd bookstoretenants.lab.p11-13.example gadgets.lab.p11-13.example 2>&1 | tail -2
kubectl get storageversionmigration.storagemigration.k8s.io 2>&1 | tail -1
CMD
echo '## done'
