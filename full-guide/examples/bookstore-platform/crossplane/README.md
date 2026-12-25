# `crossplane/`: tenant onboarding as a Composition

These files turn "onboard a tenant" into a single
`kubectl apply`. Walk-through in
[`13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md`](../../../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md).

| File | Kind | Purpose |
|------|------|---------|
| `xrd-bookstoretenant.yaml` | `CompositeResourceDefinition` (v2, `scope: Cluster`) | Declares the new `BookstoreTenant` API. |
| `composition-bookstoretenant.yaml` | `Composition` (Pipeline + function-patch-and-transform) | The recipe: ns + Quota + LimitRange + RoleBinding + NetworkPolicy + Kueue LocalQueue per tenant. |
| `sample-claim-acme-books.yaml` | `BookstoreTenant` | Example XR for the fictional "Acme Books" customer. |
| `crossplane-rbac.yaml` | `ClusterRole` + `ClusterRoleBinding` | What Crossplane and the provider need with the RBAC manager off. |
| `provider-scope-policy.yaml` | `ValidatingAdmissionPolicy` | Confines the provider's RoleBindings and namespace writes to tenants. |

## Why `scope: Cluster` (not the Part 11 ch.10 namespaced XR)

A namespaced XR cannot own a cluster-scoped Namespace via `ownerReferences`,
so deleting the XR leaks the per-tenant ns. Cluster scope plus an explicit
finalizer cleans up correctly. 13.02 explains the trade-off in detail and
contrasts with the Part 11 ch.10 `BookstoreEnvironment` choice.

## Install order

The commands, with the pinned digests and the values file, are in
[13.02 section 1](../../../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md#1-install-crossplane-pinned-helm-own-namespace).
In order:

1. Kueue 0.21.2 and `../platform-base/03-kueue-clusterqueue.yaml`.
2. The `crossplane-system` namespace with its Pod Security labels.
3. The Crossplane 2.4.3 chart with `rbacManager.deploy=false`.
4. `kubectl apply -f examples/bookstore-platform/crossplane/crossplane-rbac.yaml`
5. The `DeploymentRuntimeConfig` (it fixes the provider's ServiceAccount name),
   the Provider, the Function and the `ProviderConfig`.
6. `../platform-base/01-rbac.yaml`, the provider's tenant-object ClusterRole
   from section 1 and `provider-scope-policy.yaml`.
7. The XRD, the Composition, then the sample XR.

The RBAC manager stays off because it binds every provider to a role with all
verbs on Secrets in every namespace. So nothing adds rights by itself: a new
XRD, provider or CRD needs a rule written by hand. The chart still gives
Crossplane's own ServiceAccount every Secret, `impersonate` on any
ServiceAccount and write access to Deployments and webhooks, so treat it as
cluster-admin.

## CRD-intrinsic dry-runs

The XRD, the Composition and the sample XR dry-run with the documented `no matches for kind` error
before Crossplane and the XRD exist. That is expected and the same precedent
as every other CRD-backed manifest in the guide (operator/, argocd/,
multicluster/, raw-manifests/{51,70,83}-, etc.).
