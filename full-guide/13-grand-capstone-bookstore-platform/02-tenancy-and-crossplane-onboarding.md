# 13.02: Tenancy model and onboarding via Crossplane

> A bookstore owner is a tenant; onboarding a new tenant is a Crossplane
> Composition apply.

**Estimated time:** ~45 min read · half-day hands-on

**Prerequisites:** [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md): Crossplane XRD/Composition/Claim model · [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md): namespace-as-tenant pattern this chapter productises · [Part 13 ch.01](01-bookstore-2-from-toy-to-platform.md): v2 framing this chapter starts from

**You'll know after this:**

- compare the four tenancy shapes (namespace / cluster / vCluster / hybrid) on
  isolation + blast + cost
- author a Crossplane XRD + Composition that onboards a tenant in one apply
- design the per-tenant namespace bundle (RBAC + Quota + NetworkPolicy + PSA
  labels)
- wire tenant onboarding into a Backstage software template
- plan tenant offboarding without orphaning resources

<!-- tags: bookstore-v2, multi-tenancy, crossplane, platform-engineering -->

## Why this exists

Multi-tenancy is the **first dimension the platform has to pick** because
every other dimension (region, identity, observability, cost) attaches to
it. Get tenancy wrong and you spend the next year fixing the joins.

There are four popular shapes for Kubernetes multi-tenancy:

| Shape | Isolation | Blast radius | Cost | When it wins |
|-------|-----------|--------------|------|--------------|
| Namespace-per-tenant | Soft (PSA + NetPol + RBAC + Quota) | One ns | Lowest | SaaS with similar-shape workloads (this is us) |
| Virtual cluster (vcluster) | Stronger (own API server) | One vcluster | Higher | Tenants need cluster-admin |
| Cluster-per-tenant | Hardest (own control plane) | One cluster | Highest | Regulatory / security boundary |
| Hybrid | Mixed | Mixed | Mixed | Large customer mixed with small |

The Bookstore Platform v2 picks **namespace-per-tenant + per-tenant cloud
resources**, because every tenant is the same shape (a customer running a
bookstore on top of our platform) and the cost / blast-radius tradeoff is
the one a real SaaS makes. The hard part is **not the namespace**: the v1
Bookstore showed in Part 08 ch.04 how to stamp a namespace with PSA + RBAC
+ Quota + NetPol. The hard part is **the cloud resources that have to land
atomically with the namespace**: a per-tenant logical Postgres database, a
per-tenant S3 bucket for assets, an IRSA role + trust policy bound to the
tenant's catalog ServiceAccount, an Argo Workflow scaffold, a Backstage
catalog entry. They all need to exist; they all need to come up together;
they all need to come down together; and the onboarding has to be one
`kubectl apply`, not a runbook.

That is what **Crossplane Composition** is for. The Composition is the
recipe; the developer-experience surface (a Backstage form, an `argocd
app create`, a `kubectl apply` of a 15-line claim) creates the high-level
API; Crossplane reconciles.

> **In production:** This chapter and Part 11 ch.02 ("Operator
> development") deliberately share the name `BookstoreTenant`. They are
> two different artifacts solving the same surface in two different
> shapes: the trade-off is laid out in *Mental model* below. Both
> approaches work; the platform v2 picks Composition because the work is
> mostly "stamp these primitives", not "reconcile a custom state machine".

## Mental model

**A tenant is not a namespace; it is the *fan-out* of one developer-
experience surface (one BookstoreTenant claim) into the full per-tenant
stack: namespace + Kueue + Quota + LimitRange + NetworkPolicy +
**per-tenant Kyverno policy assignment** + per-tenant Postgres + S3 +
IRSA + Argo Workflow scaffold + Backstage catalog entry. The Composition
is the recipe; the claim is the input; Crossplane is the reconciler.**

- **Onboarding is one apply.** A new customer becomes a 15-line
  `BookstoreTenant` claim. Apply; a minute later the per-tenant stack
  exists. Delete; a minute later it is gone. No runbook. No ticket. No
  "you also have to remember to add the NetworkPolicy": the Composition
  is the only producer.
- **Composition vs operator: the explicit trade.** Part 11 ch.02 shipped a
  Kubebuilder operator for the same surface. When does each win?
  - **Operator wins** when the reconciliation is **imperative**: when the
    business logic has steps (a saga across systems, a state machine with
    failure / retry / compensation, a controller that needs to call a
    third-party API). The v1 Bookstore's `BookstoreTenant` operator did
    almost no business logic so it under-paid for the operator framework;
    a real BookstoreTenant operator that orchestrates Stripe customer
    creation + tenant database migration + Backstage catalog registration
    is a justifiable operator.
  - **Composition wins** when the desired state is a **composition of
    pre-existing primitives**: the namespace, the Quota, the NetPol, the
    RBAC, the Kueue queue, the cloud DB CR, the cloud bucket CR. No
    state machine; just "these objects exist together, named per the
    tenant". The platform v2 picks Composition for onboarding because
    99 % of "create a tenant" is exactly that. If a future iteration adds
    real saga logic (cross-system rollback on partial failure), that
    saga becomes an operator that *creates the BookstoreTenant claim*:
    composing both patterns rather than replacing one with the other.
- **Cluster-scoped XR vs namespaced XR: the deliberate trade.** Part 11
  ch.10 used a `scope: Namespaced` XR for `BookstoreEnvironment`. The v2
  `BookstoreTenant` uses `scope: Cluster` and we are explicit about why:
  a namespaced XR cannot own a cluster-scoped Namespace via
  `ownerReferences`, so deleting the XR **leaks the per-tenant
  namespace**. Cluster scope plus an explicit finalizer cleans up
  correctly. This is the same namespace-leak footgun Part 11 ch.02
  documented honestly; here we pick the scope that avoids it.
- **Cluster-only path is fully kind-runnable; cloud-resource path is
  documented + commented.** The Composition stamps Namespace + Quota +
  LimitRange + RoleBinding + NetPol + Kueue LocalQueue on any cluster
  with Crossplane + provider-kubernetes + function-patch-and-transform
  installed. The cloud-resource path (CNPG `Database`, S3 `Bucket`, IAM
  `Role`) is sketched + commented in the same Composition; it activates
  when the respective provider Crossplane provider is installed
  ([Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md))
  for the IRSA piece). On kind the chapter walks the cluster-only path
  end-to-end; the cloud path is a strict superset and the YAML difference
  is explicit. The Composition carries a commented Kyverno `Policy` stub
  that would bind the tenant namespace to an image-signature check. It
  stays commented: this chapter installs no Kyverno.
  [05.03](../05-security/03-supply-chain.md) covers signature checks.
- **Tenant onboarding stays with the platform team.** A platform team
  member running `kubectl apply -f tenant-claim.yaml` is the path in this
  chapter. The Backstage form in 13.11 creates a service inside a tenant that
  already exists. It cannot create a tenant. This chapter writes the Workflow
  that renders the claim and opens a PR for a platform reviewer, and the
  platform team starts it. The Backstage install itself lives in 13.11.

The trap to keep in view: **the BookstoreTenant API is the platform's
public face**. Every field is a permanent commitment: once `tier:
[trial, standard, premium]` is shipped, you cannot remove `trial` without
a CRD conversion webhook (Part 11 ch.02). Design it small. The XRD ships
six spec fields total; add the seventh only when a real tenant asked for
it.

## Threats and controls

Tenants share one API server, one set of nodes and one kernel, so this is
soft isolation. The controls below narrow what a tenant can reach. They do
not stop a kernel exploit; the hard shapes in the table above do. A
NetworkPolicy works only where the CNI enforces it. kind has enforced it out
of the box since v0.24 through
[kube-network-policies](https://github.com/kubernetes-sigs/kube-network-policies),
as its release notes say, and a probe on this guide's kind cluster showed both
ingress and egress refused (13.06, step 4). On any other CNI, check that it
enforces before you count the default-deny as proven.

The default-deny above covers tenant namespaces only. The platform namespaces
this part creates (argocd, cnpg-system, keycloak, crossplane-system and the
Istio namespaces) have no default-deny NetworkPolicy in this tree. Writing one
for each means allowing DNS and the API server first, and that is open work,
not something these chapters deliver.

| Threat | Control taught here | Deeper |
|--------|---------------------|--------|
| A tenant admin reads or changes another tenant's objects | RoleBinding to the tenant-admin ClusterRole, created in the tenant namespace only | [08.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) |
| A tenant pod reaches another tenant's pods | Default-deny NetworkPolicy composed into every tenant namespace; later chapters add allows only | [02.06](../02-networking/06-network-policies.md) |
| One tenant exhausts the cluster | ResourceQuota and LimitRange composed per tenant | [01.03](../01-core-workloads/03-resources-and-qos.md) |
| A tenant name lands on a platform namespace | The XRD refuses reserved names (Hands-on section 3) | This chapter |
| A tenant pod runs privileged | Tenant namespace labelled `restricted` | [05.02](../05-security/02-pod-security.md) |
| The Crossplane provider credential is stolen or over-used | Provider ServiceAccount with a fixed name, bound only to two named ClusterRoles that name no Secret, with Crossplane's RBAC manager off. A ValidatingAdmissionPolicy matches that one identity and confines its RoleBindings to tenant namespaces and to the group that the namespace's tenant label names, and stops it changing that label, so it cannot give itself the Secret reads of tenant-admin (Hands-on section 1) | [05.01](../05-security/01-authn-authz-rbac.md) |
| Crossplane's own credential is stolen | Not narrowed here, so treat it as cluster-admin. The chart's ClusterRole lets the `crossplane` ServiceAccount read and change every Secret, impersonate any ServiceAccount and run workloads in any namespace. Control who can create Pods, exec or request tokens in `crossplane-system` (Hands-on section 1) | [05.01](../05-security/01-authn-authz-rbac.md) |

## Diagrams

### Diagram A: Composition resolution chain (Mermaid)

```mermaid
flowchart TB
    dev["platform-team operator<br/>(or Backstage scaffolder)"]

    claim["BookstoreTenant XR<br/>(spec.tenantName: acme-books)<br/>(spec.tier: trial)<br/>(spec.regions: [us-east, eu-west, ap-southeast])"]

    subgraph crossplane["Crossplane (crossplane-system ns)"]
      xrd["CompositeResourceDefinition<br/>(scope: Cluster)"]
      comp["Composition<br/>bookstore-tenant-cluster-only<br/>(mode: Pipeline)"]
      func["function-patch-and-transform<br/>(pipeline function)"]
    end

    subgraph cluster_scope["cluster-scope (what the Composition creates)"]
      ns["Namespace<br/>bookstore-platform-acme-books<br/>PSA enforce=restricted"]
    end

    subgraph ns_scope["per-tenant namespace (what the Composition creates inside it)"]
      rq["ResourceQuota<br/>(tier=trial defaults)"]
      lr["LimitRange"]
      rb["RoleBinding<br/>-> bookstore-platform-tenant-admin"]
      np["NetworkPolicy<br/>default-deny ingress+egress"]
      lq["Kueue LocalQueue<br/>-> bookstore-platform-ml-cq"]
    end

    subgraph cloud_optional["cloud (optional; requires provider-cnpg + provider-aws)"]
      cnpg[("CNPG Database<br/>tenant_acme_books")]
      s3[("S3 Bucket<br/>acme-books-assets")]
      iam["IAM Role<br/>+ IRSA trust policy"]
    end

    dev --> claim
    claim -->|reconcile| xrd
    xrd --> comp
    comp -->|step: render-tenant-stack| func
    func --> ns
    func --> rq
    func --> lr
    func --> rb
    func --> np
    func --> lq
    func -.-> cnpg
    func -.-> s3
    func -.-> iam
    note["The cloud-resource step is COMMENTED in the source Composition.<br/>Uncomment + install the matching provider; the rest unchanged."]
    func -.-> note
    %% order: rq lr rb np lq
    %% order: cnpg s3 iam
```

### Diagram B: tenant resource matrix (ASCII)

```text
RESOURCE                CLUSTER-SCOPED?   PER-TENANT?   RECONCILER             KIND-RUNNABLE?
──────────────────────  ───────────────   ───────────   ────────────────────   ──────────────
BookstoreTenant XR      Yes               Yes (one)     Crossplane core        Yes
Namespace               Yes               Yes           provider-kubernetes    Yes
ResourceQuota           No                Yes           provider-kubernetes    Yes
LimitRange              No                Yes           provider-kubernetes    Yes
RoleBinding             No                Yes           provider-kubernetes    Yes
NetworkPolicy           No                Yes           provider-kubernetes    Yes
Kueue LocalQueue        No                Yes           provider-kubernetes    Yes (Kueue installed)
ClusterQueue            Yes               No (shared)   Kueue                  Yes (platform-base/03-)
ClusterRole tenant-admin Yes              No (shared)   kube-rbac              Yes (platform-base/01-)
CNPG Database           No                Yes           provider-cnpg          No (needs cloud)
S3 Bucket               Yes               Yes (one)     provider-aws           No (needs cloud)
IAM Role + trust policy Yes               Yes (one)     provider-aws           No (needs cloud)
Backstage CatalogInfo   No                Yes           Backstage scaffolder   No (13.11 installs it)
```

## Hands-on with the Bookstore Platform

This chapter assumes the three regions from
[13.01](01-bookstore-2-from-toy-to-platform.md) are up (you can run the
hands-on against just the us-east cluster for the install steps; the
ApplicationSet in 13.03 fans the Composition out to all three).

Install Kueue before section 2. The Composition stamps a Kueue `LocalQueue`
for each tenant, and that CRD comes from Kueue. Without it the tenant's
`LocalQueue` cannot be created, and the claim never becomes Ready. This part
uses Kueue 0.21.2, released on 2026-12-17
([release notes](https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.2),
checked 2026-12-25). [Part 12 ch.03](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md)
installs an older release for its own steps, so use a cluster without that
install. Label the namespace `restricted` before the install, because
`--create-namespace` cannot set labels and would leave it to the cluster's
default. Then apply the platform's `ClusterQueue` and `ResourceFlavor`, which
every tenant's `LocalQueue` points at.

```sh
KUEUE_VERSION="0.21.2"
kubectl create namespace kueue-system
kubectl label namespace kueue-system \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version "$KUEUE_VERSION" -n kueue-system --wait
kubectl get crd clusterqueues.kueue.x-k8s.io localqueues.kueue.x-k8s.io \
  resourceflavors.kueue.x-k8s.io \
  -o jsonpath='{range .items[*]}{.metadata.name}{range .spec.versions[*]} {.name} served={.served} storage={.storage}{end}{"\n"}{end}'
kubectl apply -f examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml
kubectl wait --for=condition=Active clusterqueue/bookstore-platform-ml-cq --timeout=120s
kubectl get clusterqueue bookstore-platform-ml-cq \
  -o jsonpath='{.apiVersion} cohortName={.spec.cohortName}{"\n"}'
```

The output below is from the [lab run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51684556671), which installed the same chart
from the release asset, checked against its SHA-256, with the controller image
pinned by digest ([transcript](../examples/security-lab/evidence/13-02.txt)):

<!-- gate: output -->
```text
NAME: kueue
NAMESPACE: kueue-system
STATUS: deployed
# ...
clusterqueues.kueue.x-k8s.io v1beta2 served=true storage=true
localqueues.kueue.x-k8s.io v1beta2 served=true storage=true
resourceflavors.kueue.x-k8s.io v1beta2 served=true storage=true
# ...
resourceflavor.kueue.x-k8s.io/default-cpu created
clusterqueue.kueue.x-k8s.io/bookstore-platform-ml-cq created
# ...
clusterqueue.kueue.x-k8s.io/bookstore-platform-ml-cq condition met
# ...
kueue.x-k8s.io/v1beta2 cohortName=bookstore-platform-cohort
```

**If you have `v1beta1` manifests.** Kueue 0.21 removed `v1beta1` from its
CRDs ([0.21.0 release notes](https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.0)),
so the API server no longer knows that version. Edit the files:

- change `apiVersion` to `kueue.x-k8s.io/v1beta2`;
- in a `ClusterQueue`, rename `spec.cohort` to `spec.cohortName`;
- move `spec.admissionChecks` under `spec.admissionChecksStrategy`, as a list
  of `name` entries;
- in `spec.flavorFungibility`, write `MayStopSearch` where you had `Borrow`
  or `Preempt`.

The last three are what Kueue's own
[conversion code](https://github.com/kubernetes-sigs/kueue/blob/v0.17.0/apis/kueue/v1beta1/clusterqueue_conversion.go)
did. `LocalQueue` and `ResourceFlavor` as this chapter writes them need only
the new `apiVersion`; for other kinds, read the
[v1beta2 reference](https://kueue.sigs.k8s.io/docs/reference/kueue.v1beta2/).
On a cluster that already runs an older Kueue, do this before the upgrade: run
[`hack/migrate-to-v1beta2.sh`](https://github.com/kubernetes-sigs/kueue/blob/v0.21.2/hack/migrate-to-v1beta2.sh)
and remove `v1beta1` from `status.storedVersions` of the Kueue CRDs, or the CRD
update is rejected (same release notes). The upgrade path was not run here.
The lab did run the two mistakes, as server-side dry runs: the old file, and a
file with the new `apiVersion` and the old `cohort` key. The second error is
long, so only its end is shown:

<!-- gate: output -->
```text
resource mapping not found for name: "default-cpu" namespace: "" from "old-v1beta1.yaml": no matches for kind "ResourceFlavor" in version "kueue.x-k8s.io/v1beta1"
ensure CRDs are installed first
resource mapping not found for name: "bookstore-platform-ml-cq" namespace: "" from "old-v1beta1.yaml": no matches for kind "ClusterQueue" in version "kueue.x-k8s.io/v1beta1"
ensure CRDs are installed first
```

It ends `strict decoding error: unknown field "spec.cohort"`.

### 1. Install Crossplane (pinned-Helm, own namespace)

The Crossplane install pattern + provider-kubernetes + function-patch-and-
transform are taught in detail in
[Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md).
This chapter does not repeat that material; it pins the versions and runs
the install. Use the management cluster (us-east): Crossplane runs there
and reconciles into all three regions via provider-kubernetes' `kubeconfig`
ProviderConfigs (a configuration the chapter sketches but defers to 13.03
for the multi-cluster fan-out).

```sh
kubectl config use-context kind-bookstore-platform-us-east

# Pinned versions. Bump deliberately, not silently. Crossplane 2.x serves
# the v2 XRD in section 2; the 1.x chart does not.
CROSSPLANE_CHART_VERSION="2.4.3"
# Packages pin by digest, written out in each manifest below so that every
# manifest is complete as shown. The digests are provider-kubernetes v1.4.1 and
# function-patch-and-transform v0.8.2 (the version Part 11 ch.10 uses).

# Label the namespace before the install: enforce baseline, and warn and audit
# at restricted so the gap stays visible (section 1 explains why).
kubectl create namespace crossplane-system
kubectl label namespace crossplane-system \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted

helm repo add crossplane-stable https://charts.crossplane.io/stable
cat > crossplane-values.yaml <<'EOF'
# The RBAC manager binds each provider to a role with all verbs on Secrets in
# every namespace. It is off, and this chapter writes the RBAC by hand.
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
helm install crossplane crossplane-stable/crossplane \
  --version "$CROSSPLANE_CHART_VERSION" \
  -n crossplane-system -f crossplane-values.yaml --wait

# With the RBAC manager off, nothing adds rights automatically beyond the
# chart's own ClusterRole for Crossplane. This file has Crossplane's rights on the tenant API
# and on Objects, and what the provider needs to run. Apply it before the
# Provider, so the provider pod starts with its rights.
kubectl apply -f examples/bookstore-platform/crossplane/crossplane-rbac.yaml

# provider-kubernetes lets the Composition manage in-cluster objects. The
# DeploymentRuntimeConfig gives its pod a ServiceAccount with a fixed name; the
# RBAC and the admission policy below both name that one identity.
kubectl apply -f - <<EOF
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
kubectl wait --for=condition=Healthy provider/provider-kubernetes --timeout=300s

# function-patch-and-transform — the pipeline function the Composition uses.
# WITHOUT it Healthy, the Composition's functionRef silently never runs and
# the XR sits SYNCED/READY=False forever — the #1 Crossplane footgun.
kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata: { name: function-patch-and-transform }
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform@sha256:c05a9add149bfa6fd0e6fc485e669d60a5d50c2f816b8303af4d5a89586795d0
EOF
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout=180s

# Bind provider-kubernetes to a ProviderConfig that uses the provider's own
# in-cluster identity (its ServiceAccount).
kubectl apply -f - <<EOF
apiVersion: kubernetes.crossplane.io/v1alpha1
kind: ProviderConfig
metadata: { name: default }
spec:
  credentials: { source: InjectedIdentity }
EOF

```

**Why the RBAC manager is off.** It is a second chart Deployment that writes
RBAC for every provider and XRD. For each provider it binds the provider's
ServiceAccount to a role with all verbs on Secrets, ConfigMaps, Events and
Leases in every namespace. It adds those for every provider, whatever the
package asks for
([`roles.go` at v2.4.3](https://github.com/crossplane/crossplane/blob/v2.4.3/internal/controller/rbac/provider/roles/roles.go)).
With
`rbacManager.deploy=false` it is never written, and in exchange you maintain
these rules by hand
([Crossplane's RBAC for composed resources](https://docs.crossplane.io/latest/composition/compositions/)):

| You add or change | Write the rule in |
|---|---|
| An XRD, or a Composition that composes a new kind directly (not wrapped in an `Object`) | Crossplane's ClusterRole, in [`crossplane-rbac.yaml`](../examples/bookstore-platform/crossplane/crossplane-rbac.yaml) |
| A new kind inside an `Object` | The provider's tenant-object ClusterRole below, and the policy if it must be scoped |
| A new provider, or an upgrade that adds a CRD | A ClusterRole for its ServiceAccount, with a fixed name set by a `DeploymentRuntimeConfig` |
| People who use the new API | Their own roles; nothing aggregates them for you |

A missing rule shows as a `forbidden` error, in the conditions and events of
the XR or the `Object`, or in a controller log. Both controllers log many
reconcile errors at debug level only, so run them with `--debug` while you
look for one.

On a cluster where Crossplane already ran with the manager on, turning it off
is not enough: the roles and bindings it wrote stay while the package revision
exists. List them with `kubectl get clusterrolebinding` and delete the
`crossplane:provider:...:system` binding after your own rules are in place.
That switch was not run here; the lab installs with the manager off.

The chart's defaults set the run-as user, no privilege escalation and a
read-only root filesystem, but no seccomp profile and no dropped capabilities.
The values file adds those to the one chart Deployment left, `crossplane`, and
to its pod. Render that Deployment with those values and dry-run it in a
namespace labelled `restricted`. The output block below is from the lab run:

```sh
helm template crossplane crossplane-stable/crossplane \
  --version "$CROSSPLANE_CHART_VERSION" -n crossplane-values-check \
  -f crossplane-values.yaml \
  --show-only templates/deployment.yaml > crossplane-deployments.yaml
kubectl create namespace crossplane-values-check
kubectl label namespace crossplane-values-check \
  pod-security.kubernetes.io/enforce=restricted
kubectl apply --dry-run=server -n crossplane-values-check -f crossplane-deployments.yaml
kubectl delete namespace crossplane-values-check
```

<!-- gate: output -->
```text
deployment.apps/crossplane created (server dry run)
```

`crossplane-system` keeps `enforce=baseline`, with warn and audit at
`restricted`, for one reason. Crossplane creates the provider and function
pods from their packages, and the pod template it gives them sets no seccomp
profile. Those pods are what the `crossplane-system` entry in
`security/namespace-exceptions.yaml` now covers. The chart's own pods do not
need the exception.

The provider's ServiceAccount is the most valuable credential in this
chapter: it creates every tenant namespace and binds roles inside them. The
grant and the restriction on it must name the same identity, so the identity
has a fixed name. Left alone, Crossplane names the ServiceAccount after the
package revision, and that name changes with each upgrade. A grant or a
policy written against a pattern of generated names fails open the first time
the pod runs under a name the pattern does not cover. The
`DeploymentRuntimeConfig` in the install block sets
`serviceAccountTemplate.metadata.name`, and Crossplane creates the
ServiceAccount with that name in its own namespace. The Crossplane v2.4.3
source shows this:
[`runtime.go`](https://github.com/crossplane/crossplane/blob/v2.4.3/internal/controller/pkg/runtime/runtime.go)
falls back to the revision name only when the template leaves the name empty.
Once the provider is Healthy, confirm that its pod runs as that
ServiceAccount:

```sh
kubectl -n crossplane-system get pods \
  -l pkg.crossplane.io/provider=provider-kubernetes \
  -o jsonpath='{.items[0].spec.serviceAccountName}{"\n"}'
```

<!-- gate: output -->
```text
provider-kubernetes
```

Give that identity the kinds the Composition stamps, then scope where it may
use them. This is its second ClusterRole; the first, in `crossplane-rbac.yaml`,
covers only the provider's own machinery. The ClusterRole below is bound
cluster-wide, so a policy has to
narrow it. The `bind` rule matters. Kubernetes refuses a RoleBinding to a
ClusterRole unless the creator holds that role's permissions or holds `bind`
on it. The binding below names that one ServiceAccount and nothing wider.

```sh
kubectl apply -f - <<EOF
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
kubectl create clusterrolebinding bookstore-platform-provider-kubernetes \
  --clusterrole=bookstore-platform-provider-kubernetes \
  --serviceaccount=crossplane-system:provider-kubernetes
```

The dry runs need the tenant-admin ClusterRole and two namespaces: one with
the tenant label that the Composition stamps, and one without it.

```sh
kubectl apply -f examples/bookstore-platform/platform-base/01-rbac.yaml
kubectl create namespace bookstore-platform-acme-books
kubectl label namespace bookstore-platform-acme-books \
  bookstore-platform.example.com/tenant=acme-books
kubectl create namespace bookstore-platform-untenanted
```

Then ask what the identity can do. These rows test direct grants only, so the
bind path is tested after the policy below. On Secrets the lab asked `get`,
`list` and `watch` in the tenant namespace, in `kube-system` and cluster-wide.
All nine answered `no`, and three of the nine are shown:

```sh
PROV="system:serviceaccount:crossplane-system:provider-kubernetes"
kubectl auth can-i create namespaces --as="$PROV"
kubectl auth can-i create networkpolicies -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i get secrets -n bookstore-platform-acme-books --as="$PROV"
kubectl auth can-i list secrets -n kube-system --as="$PROV"
kubectl auth can-i watch secrets -A --as="$PROV"
kubectl auth can-i create clusterrolebindings --as="$PROV"
kubectl auth can-i '*' '*' --as="$PROV"
```

<!-- gate: output -->
```text
Warning: resource 'namespaces' is not namespace scoped

yes
# ...
yes
# ...
no
# ...
no
# ...
no
# ...
Warning: resource 'clusterrolebindings' is not namespace scoped in group 'rbac.authorization.k8s.io'

no
# ...
no
```

**What each identity holds.** Two controllers act here, and they are not equal:

| ServiceAccount in `crossplane-system` | Bound to | Secrets |
|---|---|---|
| `provider-kubernetes` | `bookstore-platform-provider-runtime`: its own `Object`, `ProviderConfig`, `ClusterProviderConfig` and usage kinds, CRD reads, events | None |
| `provider-kubernetes` | `bookstore-platform-provider-kubernetes`: the tenant objects, and `bind` on tenant-admin, scoped by the policy | None |
| `crossplane` | `bookstore-platform-crossplane-tenants`: the `BookstoreTenant` XR and `Object` | None |
| `crossplane` | `crossplane`, the chart's own ClusterRole: its package and composition APIs, CRDs, Deployments, Services, ServiceAccounts (every verb), webhooks and more | Read and write, every namespace |

```sh
kubectl get clusterrolebinding \
  -o custom-columns=NAME:.metadata.name,ROLE:.roleRef.name,SUBJECT:.subjects[*].name \
  | grep -E '^NAME|crossplane|provider-kubernetes'
kubectl get clusterrole -o name | grep crossplane
kubectl auth can-i get secrets -A --as=system:serviceaccount:crossplane-system:crossplane
kubectl describe clusterrole crossplane | grep -E '^Name:|Resources|secrets'
```

<!-- gate: output -->
```text
NAME                                                                    ROLE                                                                    SUBJECT
bookstore-platform-crossplane-tenants                                   bookstore-platform-crossplane-tenants                                   crossplane
bookstore-platform-provider-kubernetes                                  bookstore-platform-provider-kubernetes                                  provider-kubernetes
bookstore-platform-provider-runtime                                     bookstore-platform-provider-runtime                                     provider-kubernetes
crossplane                                                              crossplane                                                              crossplane
# ...
clusterrole.rbac.authorization.k8s.io/bookstore-platform-crossplane-tenants
clusterrole.rbac.authorization.k8s.io/crossplane
# ...
yes
# ...
Name:         crossplane
  Resources                                                     Non-Resource URLs  Resource Names  Verbs
  secrets                                                       []                 []              [get list watch create update patch delete]
```

No `crossplane:provider:` role exists, because nothing wrote one. The last
answer is the limit of this chapter. **Crossplane's own ServiceAccount is in
effect cluster-admin**, with the RBAC manager on or off, because the chart's
own ClusterRole grants all this:

- read and change every Secret in the cluster;
- every verb on ServiceAccounts, `impersonate` included
  ([`mode.go` at v1.37.0](https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apiserver/pkg/endpoints/filters/impersonation/mode.go)),
  so it can act as any ServiceAccount, one that holds more included;
- create and patch Deployments in every namespace, running as any
  ServiceAccount there;
- write mutating and validating webhook configurations.

The lab asked about three of these, then used a token for `crossplane` to send
one impersonated request, which named `kube-system:default` as its user:

```sh
XP="system:serviceaccount:crossplane-system:crossplane"
kubectl auth can-i impersonate serviceaccounts -n kube-system --as="$XP"
kubectl auth can-i create deployments -n kube-system --as="$XP"
kubectl auth can-i create mutatingwebhookconfigurations --as="$XP"
```

<!-- gate: output -->
```text
yes
# ...
yes
# ...
yes
# ...
system:serviceaccount:kube-system:default
```

This chapter does not trim that role. Restrict who can create pods, exec or
request tokens in `crossplane-system` as you would for cluster-admin.

`can-i` is the API server's answer about a name. The lab also asked with the
provider's own credential: a token from `kubectl create token`, in a kubeconfig
that holds nothing else. `auth whoami` named the provider, it could list its
`Object` resources, and every Secret request was refused. Two of the refusals:

<!-- gate: output -->
```text
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:crossplane-system:provider-kubernetes" cannot list resource "secrets" in API group "" in the namespace "bookstore-platform-acme-books"
# ...
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:crossplane-system:provider-kubernetes" cannot list resource "secrets" in API group "" at the cluster scope
```

Without the `bind` rule, the provider's RoleBinding step fails. The captured
run applied the ClusterRole without that rule first and dry-ran the tenant
RoleBinding as the provider. The refusal lists what the provider lacks, the
Secret reads of tenant-admin among them, and three of its lines are shown:

```sh
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books \
  --clusterrole=bookstore-platform-tenant-admin \
  --group=oidc:tenant-acme-books-admins \
  --dry-run=server --as="$PROV"
```

<!-- gate: output -->
```text
error: failed to create rolebinding: rolebindings.rbac.authorization.k8s.io "bookstore-tenant-admin" is forbidden: user "system:serviceaccount:crossplane-system:provider-kubernetes" (groups=["system:serviceaccounts" "system:serviceaccounts:crossplane-system" "system:authenticated"]) is attempting to grant RBAC permissions not currently held:
# ...
{APIGroups:[""], Resources:["pods"], Verbs:["get" "list" "watch" "create" "update" "patch" "delete" "deletecollection"]}
{APIGroups:[""], Resources:["secrets"], Verbs:["get" "list" "watch"]}
{APIGroups:[""], Resources:["serviceaccounts"], Verbs:["get" "list" "watch" "create" "update" "patch" "delete" "deletecollection"]}
```

With the `bind` rule in place, the same dry run prints
`rolebinding.rbac.authorization.k8s.io/bookstore-tenant-admin created (server dry run)`.

The ClusterRole is bound cluster-wide, and its rules do not limit where the
provider may bind. Without a scope, a RoleBinding to tenant-admin in
`kube-system` passes both the `rolebindings` rule and the `bind` rule, and it
can name any subject. That subject then creates Pods there and reads Secrets.
The `can-i` rows above test direct grants, so they do not show that path. The
policy below closes it. It
matches exactly one identity,
`system:serviceaccount:crossplane-system:provider-kubernetes`. That is the
ServiceAccount the `DeploymentRuntimeConfig` names and the only subject of the
ClusterRoleBinding, so the grant and the restriction name the same identity.
The match is an equality test on the full user name, not a pattern. If the
`DeploymentRuntimeConfig` name ever changes, the binding stops reaching the
pod and the provider loses its rights; it does not keep them unrestricted. The
policy allows the provider's RoleBindings only in tenant namespaces, only to
`bookstore-platform-tenant-admin`, and only for that tenant's own group,
`oidc:tenant-<TENANT>-admins`. The last rule matters because tenant-admin can
read Secrets: without it the provider could bind the role to its own
ServiceAccount and read them one request later. It also limits the provider's
namespace updates and deletes to tenant namespaces, and refuses an update that
changes or removes the tenant label. Without that, the provider could relabel
one tenant's namespace and then bind another tenant's admin group there. The
policy file is
[`provider-scope-policy.yaml`](../examples/bookstore-platform/crossplane/provider-scope-policy.yaml).

```sh
kubectl apply -f examples/bookstore-platform/crossplane/provider-scope-policy.yaml
```

The dry runs below use the provider's identity with `--as`, in the two
namespaces created above:

```sh
PROV="system:serviceaccount:crossplane-system:provider-kubernetes"
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted \
  --clusterrole=bookstore-platform-tenant-admin \
  --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-acme-books \
  --clusterrole=bookstore-platform-tenant-admin \
  --group=oidc:tenant-acme-books-admins --dry-run=server --as="$PROV"
kubectl create rolebinding self-grant -n bookstore-platform-acme-books \
  --clusterrole=bookstore-platform-tenant-admin \
  --serviceaccount=crossplane-system:provider-kubernetes --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-untenanted probe=1 --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-acme-books probe=1 --dry-run=server --as="$PROV"
kubectl label namespace bookstore-platform-acme-books \
  bookstore-platform.example.com/tenant=globex --overwrite --dry-run=server --as="$PROV"
```

<!-- gate: output -->
```text
validatingadmissionpolicy.admissionregistration.k8s.io/bookstore-platform-provider-scope created
validatingadmissionpolicybinding.admissionregistration.k8s.io/bookstore-platform-provider-scope created
# ...
error: failed to create rolebinding: rolebindings.rbac.authorization.k8s.io "bookstore-tenant-admin" is forbidden: ValidatingAdmissionPolicy 'bookstore-platform-provider-scope' with binding 'bookstore-platform-provider-scope' denied request: The provider may bind roles only in a tenant namespace.
# ...
rolebinding.rbac.authorization.k8s.io/bookstore-tenant-admin created (server dry run)
# ...
error: failed to create rolebinding: rolebindings.rbac.authorization.k8s.io "self-grant" is forbidden: ValidatingAdmissionPolicy 'bookstore-platform-provider-scope' with binding 'bookstore-platform-provider-scope' denied request: The provider may bind only the tenant's own admin group.
# ...
The namespaces "bookstore-platform-untenanted" is invalid: : ValidatingAdmissionPolicy 'bookstore-platform-provider-scope' with binding 'bookstore-platform-provider-scope' denied request: The provider may update or delete only tenant namespaces.
# ...
namespace/bookstore-platform-acme-books labeled (server dry run)
# ...
The namespaces "bookstore-platform-acme-books" is invalid: : ValidatingAdmissionPolicy 'bookstore-platform-provider-scope' with binding 'bookstore-platform-provider-scope' denied request: The provider may not change or remove a namespace's tenant label.
```

The first, third, fourth and sixth calls are refused by the policy even though the
RBAC rules allow them. The second and fifth pass.

One more check shows why the binding must stay on a single subject. It is a
deliberate step, not part of the install. It binds the same ClusterRole to two
other names: a generated-looking name in `crossplane-system`, and the same
name in another namespace. It then dry-runs the refused RoleBinding as each.
The policy matches neither, so both pass. The step bound them by hand; nothing
else in this chapter does. Delete the binding afterwards:

```sh
kubectl create clusterrolebinding lookalike-check \
  --clusterrole=bookstore-platform-provider-kubernetes \
  --serviceaccount=crossplane-system:provider-kubernetes-abc123 \
  --serviceaccount=other:provider-kubernetes
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted \
  --clusterrole=bookstore-platform-tenant-admin \
  --group=oidc:tenant-acme-books-admins --dry-run=server \
  --as=system:serviceaccount:crossplane-system:provider-kubernetes-abc123
kubectl create rolebinding bookstore-tenant-admin -n bookstore-platform-untenanted \
  --clusterrole=bookstore-platform-tenant-admin \
  --group=oidc:tenant-acme-books-admins --dry-run=server \
  --as=system:serviceaccount:other:provider-kubernetes
kubectl delete clusterrolebinding lookalike-check
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io/bookstore-tenant-admin created (server dry run)
# ...
rolebinding.rbac.authorization.k8s.io/bookstore-tenant-admin created (server dry run)
```

Both calls pass, in the namespace without the tenant label. That is the
failure the earlier prefix match allowed whenever a ServiceAccount under
another name held the role. Keep the binding on `provider-kubernetes` alone,
and treat any second subject on that ClusterRole as a change to this policy as
well.

Delete the two namespaces before you go on. A namespace that already exists
without the tenant label cannot be taken over by the provider, because the
policy refuses the update.

```sh
kubectl delete namespace bookstore-platform-acme-books bookstore-platform-untenanted
```

### 2. Apply the XRD + Composition

```sh
kubectl apply -f examples/bookstore-platform/crossplane/xrd-bookstoretenant.yaml
kubectl wait --for=condition=Established \
  crd/bookstoretenants.platform.bookstore.example.com --timeout=120s

kubectl apply -f examples/bookstore-platform/crossplane/composition-bookstoretenant.yaml
```

Verify the new API is served:

```sh
kubectl api-resources --api-group=platform.bookstore.example.com
```

<!-- gate: output -->
```text
NAME               SHORTNAMES   APIVERSION                                NAMESPACED   KIND
bookstoretenants                platform.bookstore.example.com/v1alpha1   false        BookstoreTenant
```

### 3. Apply the sample BookstoreTenant claim

```sh
kubectl apply -f examples/bookstore-platform/crossplane/sample-claim-acme-books.yaml
```

Wait for the XR to become Ready, then look at it. In the lab run it was Ready
well within the timeout:

```sh
kubectl wait --for=condition=Ready bookstoretenant/acme-books --timeout=600s
kubectl get bookstoretenant acme-books
```

<!-- gate: output -->
```text
NAME         SYNCED   READY   COMPOSITION                     AGE
acme-books   True     True    bookstore-tenant-cluster-only   33s
```

And the per-tenant stack:

```sh
kubectl get ns bookstore-platform-acme-books -o jsonpath='{.metadata.labels}' \
  | tr ',' '\n'
kubectl get resourcequota,limitrange,rolebinding,networkpolicy,localqueue \
  -n bookstore-platform-acme-books
kubectl get localqueue tenant-ml -n bookstore-platform-acme-books \
  -o jsonpath='{.apiVersion} clusterQueue={.spec.clusterQueue}{"\n"}'
```

<!-- gate: output -->
```text
{"app.kubernetes.io/part-of":"bookstore-platform"
"bookstore-platform.example.com/scope":"tenant"
"bookstore-platform.example.com/tenant":"acme-books"
"kubernetes.io/metadata.name":"bookstore-platform-acme-books"
"pod-security.kubernetes.io/audit":"restricted"
"pod-security.kubernetes.io/audit-version":"latest"
"pod-security.kubernetes.io/enforce":"restricted"
"pod-security.kubernetes.io/enforce-version":"latest"
"pod-security.kubernetes.io/warn":"restricted"
"pod-security.kubernetes.io/warn-version":"latest"}
```

<!-- gate: output -->
```text
NAME                             REQUEST                                                 LIMIT                                   AGE
resourcequota/bookstore-tenant   pods: 0/20, requests.cpu: 0/1, requests.memory: 0/1Gi   limits.cpu: 0/2, limits.memory: 0/2Gi   32s

NAME                          CREATED AT
limitrange/bookstore-tenant   2026-12-24T23:54:07Z

NAME                                                           ROLE                                          AGE
rolebinding.rbac.authorization.k8s.io/bookstore-tenant-admin   ClusterRole/bookstore-platform-tenant-admin   32s

NAME                                           POD-SELECTOR   AGE
networkpolicy.networking.k8s.io/default-deny   <none>         32s

NAME                                  CLUSTERQUEUE               PENDING WORKLOADS   ADMITTED WORKLOADS
localqueue.kueue.x-k8s.io/tenant-ml   bookstore-platform-ml-cq   0                   0
```

<!-- gate: output -->
```text
kueue.x-k8s.io/v1beta2 clusterQueue=bookstore-platform-ml-cq
```

That is the platform's tenancy boundary, stood up from a 15-line claim. The
lab also ran a Job in the namespace with the label
`kueue.x-k8s.io/queue-name: tenant-ml` and the baseline fields. Kueue admitted
it through the tenant's queue into the platform's `ClusterQueue`:

<!-- gate: output -->
```text
QUEUE       CLUSTERQUEUE               ADMITTED
tenant-ml   bookstore-platform-ml-cq   True
```

A reserved name is refused at admission, before Crossplane reconciles
anything. Make a copy of the sample claim with the name and `tenantName`
changed to `system`, and dry-run it:

```sh
sed -e 's/name: acme-books$/name: system/' \
  -e 's/tenantName: acme-books/tenantName: system/' \
  examples/bookstore-platform/crossplane/sample-claim-acme-books.yaml \
  > system-claim.yaml
kubectl apply --dry-run=server -f system-claim.yaml
```

<!-- gate: output -->
```text
The BookstoreTenant "system" is invalid: spec.tenantName: Invalid value: "system": tenantName is reserved for a platform namespace
```

### 4. Prove self-healing: delete a piece, watch it come back

The "operator pattern, generalised" lesson: each composed object is owned
by Crossplane via a provider-kubernetes `Object` CR, and the provider puts it
back. It does so on its poll, not at once. provider-kubernetes checks each
object for drift every 10 minutes by default, with some jitter
([`--poll` at v1.4.1](https://github.com/crossplane-contrib/provider-kubernetes/blob/v1.4.1/cmd/provider/main.go)).
Delete the NetworkPolicy by hand, then wait:

```sh
kubectl delete networkpolicy default-deny -n bookstore-platform-acme-books
until kubectl get networkpolicy default-deny -n bookstore-platform-acme-books \
  >/dev/null 2>&1; do sleep 5; done
kubectl get networkpolicy -n bookstore-platform-acme-books
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "default-deny" deleted from bookstore-platform-acme-books namespace
# ...
default-deny present again after 560 seconds (polled every 5)
# ...
NAME           POD-SELECTOR   AGE
default-deny   <none>         2s
```

The `present again` line is the lab script's own timer. For more than 9
minutes the tenant namespace had no default-deny. That is the window to plan
for. A shorter `--poll`, set through the `DeploymentRuntimeConfig`, narrows it
at the cost of more API calls. An `Object` can also set `spec.watch: true`, an
[alpha field](https://github.com/crossplane-contrib/provider-kubernetes/blob/v1.4.1/apis/cluster/object/v1alpha2/types.go)
that reacts to changes without waiting for the poll. Neither was run. The
Quota, the RoleBinding and the LimitRange are composed the same way; the lab
timed only the NetworkPolicy.

By this point, with the tenant up, its Job run and the NetworkPolicy
restored, the lab found no `forbidden` in the Crossplane log, the provider log,
the cluster's events or the conditions of the XR, the `Object`s and the
`ProviderConfig`, and no pod in `crossplane-system` had restarted. The lab ran
both controllers with `--debug`, which the commands above do not set, so that
reconcile errors reached the logs. The hand-written rules cover what this
chapter does. They were not tried against features it does not
use, such as `ObservedObjectCollection`, `Object` references or
`ClusterProviderConfig`.

### 5. The Backstage scaffolder hook (Workflow Template; install lives in 13.11)

Backstage runs in 13.11, but its form does not onboard tenants: that form
creates a service inside an existing tenant. The **Argo Workflow Template**
below is started by the platform team, for a tenant request that a reviewer
has accepted. The Workflow renders the `BookstoreTenant` YAML and, on a real
install, opens a PR against the platform's Git repo for approval. The template needs Argo Workflows, which 13.08 installs.
This chapter shows the step graph only, as a fragment to read, not apply:

```yaml
# Fragment: the step graph only. Not applied in this chapter.
entrypoint: onboard
templates:
  - name: onboard
    steps:
      - - { name: render-claim, template: render-tenant-claim }
      - - { name: open-pr,      template: open-platform-pr }
      - - { name: notify,       template: notify-backstage-catalog }
```

### 6. Delete the tenant (proving the finalizer + cluster-scope decision)

The reason the XRD picked `scope: Cluster` is exactly this step:

```sh
kubectl delete bookstoretenant acme-books
kubectl wait --for=delete namespace/bookstore-platform-acme-books --timeout=900s
kubectl get ns bookstore-platform-acme-books
```

<!-- gate: output -->
```text
bookstoretenant.platform.bookstore.example.com "acme-books" deleted
# ...
namespace/bookstore-platform-acme-books condition met
# ...
Error from server (NotFound): namespaces "bookstore-platform-acme-books" not found
```

Compare with the *namespaced-XR* shape of Part 11 ch.10's
`BookstoreEnvironment`: deleting that XR leaves the per-tenant namespace
behind (a namespaced parent cannot own a cluster-scoped Namespace via
`ownerReferences`; the GC ignores it). Part 11 ch.02 documented this
honestly as a finalizer footgun; cluster-scope avoids it by construction.

> **In production:** the namespace deletion above is *immediate* in this
> demo. Real-world tenant deletion is **24-hour soft-delete + actual
> delete + audit log**. The Composition would add a deletion annotation
> at delete-request time, hold for 24 hours, then a separate controller
> (or a `kubectl` cron) performs the actual delete. The shape is the
> standard SaaS retention pattern; the Production notes section details
> it.

## How it works under the hood

**XRD -> Composition reconciliation.** When a `BookstoreTenant` claim
lands, Crossplane core picks it up, looks up the XRD
(`bookstoretenants.platform.bookstore.example.com`), finds the matching
Composition (compositeTypeRef.apiVersion + .kind matches), runs the
Composition's pipeline. The pipeline mode in v2 is `Pipeline` (the older
inline `spec.resources` is deprecated); each step's `functionRef` invokes a
Composition Function. `function-patch-and-transform` is the standard
"render these resources, patch with these field paths" function; richer
functions exist (function-kcl, function-go-templating) for cases where
patch-and-transform's expressiveness is the bottleneck.

**Function-patch-and-transform pipeline.** The input is a `Resources`
spec: a list of base manifests + per-base `patches`. Each patch has a
`fromFieldPath` (read from the XR's spec) and a `toFieldPath` (write into
the base manifest), optionally with a string-format `transforms` chain
(`fmt: "bookstore-platform-%s"`). The output is the rendered list of
composed resources; Crossplane creates them (via provider-kubernetes for
in-cluster objects, via provider-aws / -cnpg / etc. for cloud objects).

**The namespace-leak footgun, explained.** A Kubernetes `Namespace` is
cluster-scoped. Kubernetes garbage-collects objects via `ownerReferences`:
delete the owner, GC removes the owned objects. But an `ownerReference`
**cannot point from a cluster-scoped object to a namespaced parent** (and
even namespaced -> cluster-scoped does not GC the cluster-scoped resource:
the cluster-scoped object survives). A namespaced XR therefore cannot own
its created Namespace via `ownerReferences`; delete the XR and the
Namespace persists. The Part 11 ch.10 `BookstoreEnvironment` (namespaced
XR) hits this; Part 11 ch.02's operator hits the same shape ("the operator's
finalizer doesn't delete the namespace by design", documented honestly
there). The v2 `BookstoreTenant` picks `scope: Cluster` so the XR is a
cluster-scoped object and can own a Namespace via `ownerReferences`
cleanly. (Alternative: namespaced XR + explicit finalizer that deletes the
Namespace when the XR is being deleted. Equally valid; one more moving
part.)

**Per-tier ResourceQuota mapping: why one Composition vs three.** The
shipped Composition hardcodes the `trial` quota defaults. Three approaches
to per-tier quota differ:

1. *One Composition with conditional patches*: function-patch-and-transform
   does not (cleanly) do "if spec.tier == standard, set requests.cpu=4".
   Possible with a transform pipeline; awkward.
2. *Three Compositions, one per tier*: pick the matching Composition via
   the `BookstoreTenant`'s `compositionRef.name` (`bookstore-tenant-trial`,
   `-standard`, `-premium`). Clean; the XRD's `compositionSelector` field
   matches.
3. *One Composition + a richer function*: write a function-kcl or
   function-go-templating function that switches on tier. Most flexible;
   more moving parts.

We ship approach (1) here because the Composition already illustrates
the transform-pipeline pattern for tenantName; adding a second conditional
would double the Composition's length for a concept the Production notes
cover. A real platform that ships three tiers picks (2) or (3); the trade
is documented in Production notes.

## Production notes

> **In production:** **Tenant deletion is 24-hour soft-delete.** A real
> SaaS does not delete on a `kubectl delete`. The pattern: the
> `BookstoreTenant` carries a `spec.deletionRequest` field (date the
> tenant asked to leave). A controller flags the XR with
> `bookstore-platform.example.com/deletion-scheduled-at: <RFC3339>` 24
> hours in the future. Cron checks; on expiry, the controller deletes the
> XR (Crossplane GC then removes the per-tenant stack). The 24-hour
> window covers "tenant said delete by mistake" and "tenant wants their
> data export". The audit log records the deletion sequence. Treat as a
> compliance requirement, not a nice-to-have.

> **In production:** **Importing an existing manual tenant**: when v2
> adopts a v1-shape tenant whose namespace was created by hand, the
> Crossplane import flow applies. Create the `BookstoreTenant` claim with
> the matching `tenantName`; before applying, annotate the existing
> namespace with `crossplane.io/external-name: bookstore-platform-
> <TENANT>` so Crossplane "adopts" the existing object instead of trying
> to create a duplicate. The same applies to the Quota / NetPol /
> RoleBinding: annotate the existing ones with their matching external-
> names, then apply the XR. After reconciliation, drift is healed; the
> manual objects are now managed.

> **In production:** **Per-tier Compositions, not per-tier transforms.**
> Ship one Composition per tier (`bookstore-tenant-trial`,
> `bookstore-tenant-standard`, `bookstore-tenant-premium`), and let the
> XRD's `compositionSelector` match on `spec.tier`. Three Compositions is
> easier to diff in code review than one Composition with three
> conditional branches; tier upgrades become a single-field PR (change
> `compositionRef.name`) rather than a quota-by-quota patch.

## Quick Reference

```sh
# Kueue 0.21.2 and the platform ClusterQueue (kueue.x-k8s.io/v1beta2)
kubectl create namespace kueue-system
kubectl label namespace kueue-system \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version 0.21.2 -n kueue-system --wait
kubectl apply -f examples/bookstore-platform/platform-base/03-kueue-clusterqueue.yaml

# Install Crossplane + provider-kubernetes + function-patch-and-transform
CROSSPLANE_CHART_VERSION="2.4.3"
# Packages pin by digest, written out in each manifest below so that every
# manifest is complete as shown. The digests are provider-kubernetes v1.4.1 and
# function-patch-and-transform v0.8.2 (the version Part 11 ch.10 uses).

kubectl create namespace crossplane-system
kubectl label namespace crossplane-system \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm repo add crossplane-stable https://charts.crossplane.io/stable
# crossplane-values.yaml from section 1 sets rbacManager.deploy=false.
helm install crossplane crossplane-stable/crossplane \
  --version "$CROSSPLANE_CHART_VERSION" -n crossplane-system \
  -f crossplane-values.yaml --wait
kubectl apply -f examples/bookstore-platform/crossplane/crossplane-rbac.yaml
kubectl apply -f - <<EOF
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
kubectl wait --for=condition=Healthy provider/provider-kubernetes --timeout=300s
kubectl apply -f - <<EOF
apiVersion: kubernetes.crossplane.io/v1alpha1
kind: ProviderConfig
metadata: { name: default }
spec:
  credentials: { source: InjectedIdentity }
EOF
# The tenant-admin role. Then the tenant-object ClusterRole and binding from
# section 1 (not cluster-admin), and provider-scope-policy.yaml.
kubectl apply -f examples/bookstore-platform/platform-base/01-rbac.yaml
kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata: { name: function-patch-and-transform }
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform@sha256:c05a9add149bfa6fd0e6fc485e669d60a5d50c2f816b8303af4d5a89586795d0
EOF
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout=180s

# Apply the XRD + Composition + sample claim
kubectl apply -f examples/bookstore-platform/crossplane/xrd-bookstoretenant.yaml
kubectl wait --for=condition=Established \
  crd/bookstoretenants.platform.bookstore.example.com --timeout=120s
kubectl apply -f examples/bookstore-platform/crossplane/composition-bookstoretenant.yaml
kubectl apply -f examples/bookstore-platform/crossplane/sample-claim-acme-books.yaml

# Verify
kubectl get bookstoretenant
kubectl get ns,resourcequota,networkpolicy,localqueue \
  -n bookstore-platform-acme-books
```

Minimal skeleton, a BookstoreTenant claim:

```yaml
apiVersion: platform.bookstore.example.com/v1alpha1
kind: BookstoreTenant
metadata:
  name: <TENANT>
  labels:
    bookstore-platform.example.com/tenant: <TENANT>
spec:
  tenantName: <TENANT>
  displayName: "<DISPLAY-NAME>"
  tier: trial   # or standard, premium
  regions: [us-east, eu-west, ap-southeast]
  cloudResources:
    cnpgDatabase: false   # true on cloud with provider-cnpg installed
    s3Bucket: false       # true on cloud with provider-aws installed
    irsaRole: false       # true on EKS with the IRSA wiring (Part 10 ch.03)
```

Checklist (a tenant is correctly onboarded when all five are yes):

- [ ] `BookstoreTenant` XR is `SYNCED=True READY=True`.
- [ ] Namespace `bookstore-platform-<TENANT>` exists with PSA labels
      (`enforce: restricted`).
- [ ] Does `kubectl get resourcequota,limitrange,rolebinding,networkpolicy,localqueue -n bookstore-platform-<TENANT>` return 5 objects (not Error or 0)?
- [ ] Deleting one of the composed objects by hand triggers a
      Crossplane re-create on the provider's next poll, 10 minutes by default.
- [ ] Deleting the `BookstoreTenant` XR removes the namespace + every
      composed object (no leak: verifies the `scope: Cluster`
      decision).

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Compare the four tenancy shapes on isolation + blast + cost: namespace, cluster, vCluster, hybrid.**
    <details><summary>Show answer</summary>

    **Namespace-per-tenant**: cheapest, weakest isolation (shared kernel, shared apiserver, shared CNI), blast radius = cluster. **Cluster-per-tenant**: strongest isolation, blast radius = one cluster, cost = N control planes + node minimums. **vCluster-per-tenant**: virtual apiserver per tenant inside a host cluster, mid-isolation (separate API surface, shared kernel/CNI), mid-cost. **Hybrid**: namespace for small tenants, vCluster for noisy or regulated ones, dedicated cluster for the largest customers. Most platforms start namespace-per-tenant, escalate offenders. Bookstore v2 picks namespace + Crossplane to provision per-tenant infrastructure (Postgres, DNS, queues) per tenant.

    </details>

2. **A tenant's `BookstoreTenant` XR shows `READY=False` for 10 minutes. What's the diagnostic path?**
    <details><summary>Show answer</summary>

    (1) `kubectl describe bookstoretenant <name>`, read `status.conditions`; look for `Synced=False` (Composition rejected the input) vs `Ready=False` (composed resources exist but aren't healthy). (2) `kubectl get composite -A`, find the composite resource Crossplane created and `describe` it. (3) Check each composed object: `kubectl get rolebinding,networkpolicy,resourcequota,localqueue -n bookstore-platform-<tenant>`. (4) Look at Crossplane logs (`-n crossplane-system`) for reconcile errors. Common causes: a missing RBAC rule (the RBAC manager is off, so a `forbidden` in the conditions, events or logs means nobody wrote it), a Composition step references a missing field on the XR, the Composition's `patchSets` has a typo, or an admission webhook rejects a composed object.

    </details>

3. **A teammate hand-edits `ResourceQuota` for the `acme-books` tenant to bump CPU from 2 to 8. Some minutes later it's back to 2. Why, and what's the right way to make that change?**
    <details><summary>Show answer</summary>

    The ResourceQuota is *composed* by the `BookstoreTenant` Composition; Crossplane continuously reconciles it back to the declared state. Drift is fought, not allowed. The right path: bump the tenant's `spec.tier` (or `spec.cpu`) on the XR, commit to Git, Argo CD syncs, Crossplane re-renders the Composition, ResourceQuota changes. Drift-back is a *feature*: it prevents one-off cluster-admin edits from creating inconsistent tenant state. The XR is the source of truth; everything else is rendered.

    </details>

4. **You're offboarding tenant `acme-books`. What's the safe sequence to avoid orphaning resources or losing data?**
    <details><summary>Show answer</summary>

    (1) **Export tenant data**: Postgres dump, Velero backup of the namespace, mlflow registry export. (2) **Verify retention**: DB snapshot stored off-cluster, data retention period communicated to the customer. (3) **Delete the BookstoreTenant XR**: Crossplane cascades the Composition's deletion in dependency order (apps → PVCs → namespace), with finalizers ensuring external resources (cloud DNS, S3 bucket via a Crossplane managed resource) are deleted first. (4) **Verify**: `kubectl get namespace bookstore-platform-acme-books` returns NotFound, cloud bucket is gone, OpenCost shows 0 spend tomorrow. The risk in offboarding is orphaned cloud resources; the finalizer + Composition delete-order is what makes this safe. See [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md).

    </details>

5. **Hands-on: a platform team member starts the onboarding Workflow for an accepted tenant request. What's the boundary between the request, the render, the reviewed PR, and the XR? Why can't a developer's Backstage form do this step?**
    <details><summary>What you should see</summary>

    A platform team member starts the Workflow for a tenant request that a reviewer has accepted (Tenant name, tier, region, contact email). The Workflow renders a YAML manifest (`apiVersion: platform.bookstore.example.com/v1alpha1, kind: BookstoreTenant`) and opens a PR against the GitOps repo. A reviewer approves the PR. The merge → Argo CD picks up the new file → applies the XR → Crossplane composes the namespace + RBAC + quota + Postgres + ... → tenant is live. The request is the input; the reviewed PR is the approval; Argo CD handles deploy; Crossplane handles infrastructure reconciliation. A developer's Backstage form in [Part 13 ch.11](11-backstage-developer-portal-idp.md) creates services inside a tenant and does not reach this step.

    </details>

6. **Why does the provider's ClusterRole carry a `bind` rule, and what would cluster-admin add?**
    <details><summary>Show answer</summary>

    Kubernetes refuses to create a RoleBinding that grants permissions the
    creator does not hold, unless the creator holds `bind` on the referenced
    role, so the provider needs `bind` on `bookstore-platform-tenant-admin` and
    nothing more. Bound cluster-wide, that rule alone would let a stolen
    provider token bind tenant-admin to any subject in any namespace,
    kube-system included, and run Pods there. The `can-i` rows test direct grants and do not show
    that path. The `bookstore-platform-provider-scope` policy closes it: the
    provider's RoleBindings go only into tenant namespaces, and only to
    tenant-admin for that tenant's group, and it may not change a namespace's
    tenant label. The policy matches the one ServiceAccount the binding names,
    `crossplane-system:provider-kubernetes`, which the
    `DeploymentRuntimeConfig` fixes. A prefix match on generated names would
    leave any ServiceAccount outside the pattern holding the role without the
    restriction. Cluster-admin would add every verb on every kind in every
    namespace, reads of every Secret included. The provider has none of those
    reads: its ClusterRoles name no Secret, Crossplane's RBAC manager is off,
    and the policy lets it bind tenant-admin, which does read Secrets, only to
    the group the namespace's tenant label names.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.4: "Multi-tenant
  Clusters"**: the namespace-per-tenant + PSA + RBAC + Quota + NetPol
  pattern this chapter expresses as a Crossplane Composition.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Operator* (ch.28)**: the
  controller pattern Crossplane generalises; the Composition is the same
  reconciliation loop applied to "compose primitives" rather than "run
  custom code".
- Official: **Crossplane v2 Composition Functions guide**
  <https://docs.crossplane.io/latest/concepts/composition-functions/>;
  **Crossplane provider-kubernetes**
  <https://github.com/crossplane-contrib/provider-kubernetes>;
  **Backstage Scaffolder docs**
  <https://backstage.io/docs/features/software-templates/>; Kubernetes
  **Pod Security Admission**
  <https://kubernetes.io/docs/concepts/security/pod-security-admission/>.
