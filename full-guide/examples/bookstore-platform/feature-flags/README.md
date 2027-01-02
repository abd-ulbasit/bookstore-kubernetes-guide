# Bookstore Platform: feature flags

Self-hosted **Flagsmith** install + sample flag configs + Go SDK
integration patterns for the Bookstore Platform services. Introduced
in [Part 15 ch.08](../../../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md);
this directory is the reference implementation.

## Files

| File | What it is | When to touch |
|------|------------|---------------|
| [`flagsmith-helm-values.yaml`](flagsmith-helm-values.yaml) | Helm values for `flagsmith/flagsmith` (chart 0.85.0) | Updating the install (chart bumps; PSA changes; resources) |
| [`flagsmith-namespace.yaml`](flagsmith-namespace.yaml) | The `flagsmith` namespace, LimitRange, ServiceAccounts and NetworkPolicies | Changing the namespace policy |
| [`sample-flag-config.json`](sample-flag-config.json) | Six representative flags + four segments | Adding a new flag in IaC: commit the export here |
| [`catalog-go-sdk-integration.md`](catalog-go-sdk-integration.md) | How catalog (Go) consumes flags via OpenFeature + Flagsmith / LaunchDarkly | Onboarding a new service to feature flags |
| [`README.md`](README.md) | This file | Adding a new artifact to the directory |

## Decisions baked in

- **Self-hosted Flagsmith** is the default (data residency for EU
  tenants; no per-MAU pricing at platform scale). **LaunchDarkly**
  is the documented alternative for teams that explicitly choose
  SaaS to skip operational load. **Unleash** is mentioned as a
  Flagsmith-equivalent with the same trade-offs.
- **OpenFeature SDK** in every Go service. Vendor lock-in is avoided
  via the OpenFeature `Provider` abstraction; the Bookstore code
  never imports a vendor SDK directly.
- **A default on every flag call.** With local evaluation (below) a failed
  refresh leaves the last definition in place, so the default is for a Pod
  that has none. Kill switches default to "feature enabled": that keeps the
  product up and can undo a kill
  ([Part 15 ch.08](../../../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md),
  step 4).
- **Flag lifecycle: 30-day stale-flag policy.** Every flag has an
  owner + an `expected_removal_date`. Flags past their date show up
  in a weekly report; un-removed flags become tech-debt tickets.

## Install and wiring (not run)

> **Not run.** These steps target the Bookstore Platform's cloud cluster. They
> were not run for this guide, and nothing here was applied to a cluster. Output
> marked illustrative is not captured output. The values file was rendered with
> `helm template` and scanned with Trivy. The namespace file passed a
> client-side dry run. Run the commands from `full-guide/`, against a cluster
> you own. The chapter's captured lab uses flagd instead:
> [Part 15 ch.08](../../../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md).

### How Flagsmith evaluates (not run)

The Flagsmith SDKs have two modes:

- **Remote evaluation** calls the Flagsmith API for every flag check. It is
  simple, and every check is a network round trip.
- **Local evaluation** fetches the environment definition (all flags, segments
  and rules) and evaluates in your process. The Go client fetches it every 60
  seconds by default, and a failed refresh leaves the last definition in
  place. A change, including a kill switch, takes up to about one interval.

### 0. Prerequisites: Flagsmith chart, Vault secrets, the Go service

```sh
# The platform-base path has installed (Part 15 ch.05):
#  - Vault + ESO
#  - CNPG (Flagsmith's Postgres lives here)
#  - kube-prometheus-stack
kubectl -n external-secrets get pods
kubectl -n cnpg-system get pods
kubectl -n monitoring get pods

# The Flagsmith Helm values are at:
ls examples/bookstore-platform/feature-flags/flagsmith-helm-values.yaml
```

### 1. Install Flagsmith

The namespace file creates the restricted namespace, the LimitRange, the
ServiceAccounts and the NetworkPolicies. The ExternalSecret then puts the
database URL and the Django key into that namespace. The values file pins
the chart version and the image digests.

```sh
helm repo add flagsmith https://flagsmith.github.io/flagsmith-charts/
helm repo update

# Namespace, LimitRange, ServiceAccounts and NetworkPolicies.
kubectl apply -f examples/bookstore-platform/feature-flags/flagsmith-namespace.yaml

# Provision the Postgres database (Bookstore Platform pattern: a
# `Database` CR on the platform's CNPG cluster). The owner role must
# already exist among the cluster's managed roles.
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata: { name: flagsmith, namespace: cnpg-system }
spec:
  cluster: { name: bookstore-platform-cnpg-shared }
  name: flagsmith
  owner: flagsmith
EOF

# The flagsmith namespace reads Vault through its own namespaced store, never
# a ClusterSecretStore (15.05). Create the vault-server-ca ConfigMap in this
# namespace first, as 15.05 step 3 does. The policy is in
# feature-flags/vault-flagsmith-read.hcl, and the platform admin writes it with
# the stdin pattern from 15.05 step 2.
kubectl apply -f - <<'EOF'
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: { name: vault-flagsmith, namespace: flagsmith }
spec:
  provider:
    vault:
      server: "https://vault-active.vault.svc.cluster.local:8200"
      path: "secret"
      version: "v2"
      caProvider: { type: ConfigMap, name: vault-server-ca, key: ca.crt }
      auth:
        kubernetes:
          mountPath: kubernetes
          role: flagsmith
          serviceAccountRef:
            name: flagsmith-api
            audiences: [https://vault.bookstore-platform.example.com]
EOF

# ExternalSecret: the database URL and the Django secret key from Vault.
kubectl apply -f - <<'EOF'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: flagsmith-api-secrets, namespace: flagsmith }
spec:
  refreshInterval: 1h
  secretStoreRef: { name: vault-flagsmith, kind: SecretStore }
  target: { name: flagsmith-api-secrets, creationPolicy: Owner }
  data:
    - secretKey: DATABASE_URL
      remoteRef: { key: feature-flags/flagsmith/database, property: url }
    - secretKey: django-secret-key
      remoteRef: { key: feature-flags/flagsmith/django, property: secret_key }
EOF

helm upgrade --install flagsmith flagsmith/flagsmith \
  --version 0.85.0 \
  --namespace flagsmith \
  --values examples/bookstore-platform/feature-flags/flagsmith-helm-values.yaml \
  --wait
kubectl -n flagsmith get pods
```

### 2. Create the flags

Port-forward the Flagsmith frontend, then sign in with an operator account
from your password manager. Create the project and environment, and create
the flags from `sample-flag-config.json`. The UI, Flagsmith's Terraform
provider and the Admin API can all do this. The Flagsmith docs on updating
flags list the API calls.

```sh
kubectl -n flagsmith port-forward svc/flagsmith-frontend 8080:8080
# Open http://localhost:8080 and create the flags. Stop the
# port-forward when done.
```

Keep `sample-flag-config.json` in git. Changes to the live flags go through
a PR that updates it, so the export always matches the environment.

### 3. Wire the catalog Go service via OpenFeature

The integration code is in
`examples/bookstore-platform/feature-flags/catalog-go-sdk-integration.md`.
Add the modules to the catalog service. The provider module is
`providers/flagsmith`, and its Go package is in the `pkg` directory below it:

```sh
cd examples/bookstore-platform/app/catalog
go get github.com/open-feature/go-sdk
go get github.com/open-feature/go-sdk-contrib/providers/flagsmith
go get github.com/Flagsmith/flagsmith-go-client/v3
```

The server-side environment key reaches the catalog through an ExternalSecret
from a namespaced SecretStore in the catalog namespace. That store logs in
with the `bookstore-platform-catalog-flagsmith` Vault role, bound to the
`catalog` ServiceAccount, and the role's policy reads one path, shown in
`feature-flags/vault-catalog-flagsmith-read.hcl`. Egress to Flagsmith is one
allow in `feature-flags/catalog-flagsmith-egress.yaml`, added to the
namespace's default-deny egress from 15.06. This is the same explicit-allow
pattern as 02.06.

```sh
kubectl apply -f - <<'EOF'
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: { name: vault-catalog-flagsmith, namespace: bookstore-platform-catalog }
spec:
  provider:
    vault:
      server: "https://vault-active.vault.svc.cluster.local:8200"
      path: "secret"
      version: "v2"
      caProvider: { type: ConfigMap, name: vault-server-ca, key: ca.crt }
      auth:
        kubernetes:
          mountPath: kubernetes
          role: bookstore-platform-catalog-flagsmith
          serviceAccountRef:
            name: catalog
            audiences: [https://vault.bookstore-platform.example.com]
EOF

kubectl apply -f - <<'EOF'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: flagsmith-sdk, namespace: bookstore-platform-catalog }
spec:
  refreshInterval: 1h
  secretStoreRef: { name: vault-catalog-flagsmith, kind: SecretStore }
  target: { name: flagsmith-sdk, creationPolicy: Owner }
  data:
    - secretKey: FLAGSMITH_ENV_KEY
      remoteRef: { key: bookstore-platform/catalog/flagsmith-sdk, property: server_side_environment_key }
EOF
```

The catalog is a Rollout that Argo CD manages ([15.06][c1506]), so the wiring
goes into its container spec through a pull request. `kubectl set env` changes
the live object, which self-heal reverts, and the audit trail shows no review.
Add these entries to the existing `env` list of the catalog Rollout:

[c1506]: ../../../15-day-to-day-production-ops/06-progressive-delivery-in-production.md

```yaml
# In the catalog Rollout's containers[0].env (15.06), changed by pull request.
env:
  - name: FEATURE_FLAG_PROVIDER
    value: flagsmith
  - name: FLAGSMITH_API_URL
    value: http://flagsmith-api.flagsmith.svc:8000/api/v1/
  - name: FLAGSMITH_ENV_KEY
    valueFrom:
      secretKeyRef:
        name: flagsmith-sdk
        key: FLAGSMITH_ENV_KEY
```

### 4. Exercise the kill switch: `kill_switch_checkout`

The flag defaults to ON, so checkout works. Suppose the payment provider has
an outage. Set `kill_switch_checkout` to disabled in the Flagsmith UI, post
the flip to `#bookstore-platform-status` with the incident ID, and wait one
refresh interval (60 seconds by default). Then check the route (illustrative
output, not captured):

```sh
curl -si -X POST https://api.bookstore-platform.example.com/v1/checkout \
  -H "x-user-id: bob@external.example.com" \
  -d '{...cart...}' | head -1
# HTTP/2 503   (illustrative)
```

When the provider recovers, set the flag back to enabled and post that flip
the same way. No deploy and no PR are involved.

## How the four flag use-cases map to files

| Use case | Sample flag | Note |
|----------|-------------|------|
| **Dark launch** | `catalog_v2_search_engine` | Deploy code dark; flip segments → 100% |
| **Migration canary** | `checkout_stripe_payment_intents_v2024_11` | 10% → 50% → 100% rollout |
| **A/B test** | `recommendations_ab_test_model_v3` | 33/33/33 split; time-boxed |
| **Kill switch** | `kill_switch_checkout`, `kill_switch_recommendations` | Delay not measured with Flagsmith |
| **Config flag** | `catalog_per_tenant_pagination_size` | Per-tenant value override |

## Where the secrets live

The Flagsmith **server-side environment keys** (per-env, per-provider)
are stored in **Vault** under
`feature-flags/flagsmith/<env>` on the KV v2 mount (ExternalSecret keys omit `data/`) and `kv/data/feature-flags/
launchdarkly/<env>`. The Bookstore Go services pull them via
ExternalSecrets ([Part 15 ch.05](../../../15-day-to-day-production-ops/05-production-secrets-vault-eso.md)).

## Pinning + upgrades

- **Chart version**: pin `--version 0.85.0`. Floating versions cause
  silent drift.
- **Image tags**: pinned by digest in `flagsmith-helm-values.yaml`
  (2.286.0). Re-pin both images when the chart's appVersion moves.
- **Upgrade order**: dev → staging → prod with > 1h soak each. A
  Flagsmith API change has bitten teams that upgraded prod first.

## Related runbooks

- [`../runbooks/runbook-api-latency-p99.md`](../runbooks/runbook-api-latency-p99.md):
  when a catalog regression is suspected, the Flagsmith kill switch
  changes less than a rollback; it is faster only if flag delivery is (not
  measured with Flagsmith).
- [`../rollback/code-rollback-rollouts.md`](../rollback/code-rollback-rollouts.md):
  when a dark-launched code path regresses, the FIRST mitigation is the
  flag flip (it changes the least); the SECOND is Rollout abort.

## See also

- [Part 15 ch.08: feature flags & dark launches](../../../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md): chapter.
- [OpenFeature docs](https://openfeature.dev/): the SDK abstraction.
- [Flagsmith docs](https://docs.flagsmith.com/): the self-hosted
  platform.
