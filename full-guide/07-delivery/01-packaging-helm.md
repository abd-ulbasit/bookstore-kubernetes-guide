# 01: Packaging with Helm

> Why a raw `kubectl apply -f` directory does not scale to multiple
> environments and release lifecycles; **Helm 3** architecture (no Tiller; the
> release stored in an in-cluster Secret; revisions/history/rollback); chart
> anatomy (`Chart.yaml`, `values.yaml`, `templates/`, `_helpers.tpl`,
> `NOTES.txt`, `charts/`, `crds/`); Go templating + Sprig +
> `include`/`tpl`/`required`/`default`/`toYaml`; values precedence &
> `values.schema.json`; hooks and the migration-Job-as-hook pattern; library
> vs application charts and dependency management: applied by packaging the
> **entire** cumulative Bookstore (Parts 00–06) as one real chart that renders
> the same app as `raw-manifests/`, restricted-PSA and all.

**Estimated time:** ~60 min read · ~150 min hands-on

**Prerequisites:** [Part 00 ch.06](../00-foundations/06-declarative-api-model.md): the declarative manifests Helm renders · [Part 03 ch.01](../03-config-and-storage/01-configmaps.md): values as the input layer over manifests · [Part 05 ch.02](../05-security/02-pod-security.md): `restricted` PSA invariants Helm must preserve

**You'll know after this:**

- explain Helm 3 (no Tiller; releases stored as in-cluster Secrets) and
  revision/rollback semantics
- lay out a chart with `Chart.yaml`, `values.yaml`, `templates/`, `_helpers.tpl`
  and `NOTES.txt`
- write Go templating with Sprig, `include`, `tpl`, `required`, `default` and
  `toYaml`
- use Helm hooks for the migration-Job pattern and decide library vs application
  charts
- render the 49-object Bookstore as a Helm chart, and keep its values from
  weakening the baseline
- run a chart test, a helm-unittest suite and `ct`, and name what breaks moving
  to Helm 4
- clear a release stuck in `pending-upgrade` after a killed upgrade

<!-- tags: helm, platform-engineering, gitops, ci-cd -->

## Why this exists

By the end of Part 06 the Bookstore is **~29 raw manifests** in
[`examples/bookstore/raw-manifests/`](../examples/bookstore/raw-manifests/),
applied with an ordered pile of `kubectl apply -f` commands. That worked while
we were *teaching* one primitive per chapter. It does not survive contact with
**delivery**, where four pressures appear at once:

1. **Many environments, one app.** dev wants 1 replica and debug logging;
   staging wants prod's shape at half scale; prod wants 4 replicas, real
   registry images, and the demo Secret *gone*. With raw YAML you either keep
   N copies of every file (they drift within a week) or hand-`sed` them (the
   "templating with `sed`" anti-pattern: quoting bugs, no validation, no
   record of what you actually applied).
2. **A release is a unit, not 29 files.** "Roll the whole app back to what we
   ran before the 14:00 deploy" has no answer when the truth is "whatever
   sequence of `kubectl apply` someone ran". You need an atomic, versioned,
   *named* release with history.
3. **Ordering and lifecycle.** The schema migration must run **after** Postgres
   exists, **every** deploy, idempotently. `kubectl apply -f .` has no
   "do this, wait, then that": we faked it with manual `kubectl wait`.
4. **Discoverability.** "What can I tune without editing manifests?" has no
   answer in raw YAML. A consumer must read every file.

**Helm** is the package manager that addresses all four: a **chart** is a
parameterised, versioned bundle; `helm install` renders it with your
**values** and records the result as a **release** with **revisions** you can
`helm history`/`helm rollback`; **hooks** give lifecycle ordering; `values.yaml`
+ `values.schema.json` are the documented, validated tuning surface. This
chapter packages the *exact same Bookstore* (every restricted
`securityContext`, the Part 04 scheduling layer, the byte-identical
`catalog`/`orders` `DB_DSN`, the PSA-`restricted` namespace) as
[`examples/bookstore/helm/bookstore/`](../examples/bookstore/helm/bookstore/),
and proves the rendered output is logically equivalent to the raw manifests.
[ch.02](02-packaging-kustomize.md) does the same with Kustomize and contrasts
the two. [ch.04](04-gitops-argocd.md) has Argo CD reconcile the ch.02 overlays
from Git. Argo CD can also take this chart as an Application source, but this
guide does not wire that up.

## Mental model

**Helm is a templating + release-management layer that sits *beside*
`kubectl`, not inside the cluster.**

- **Chart** = a directory of **templates** (Go-templated Kubernetes YAML) +
  **`values.yaml`** (the defaults) + **`Chart.yaml`** (metadata/version). It is
  inert text until rendered.
- **`helm install <NAME> <CHART> -f my-values.yaml`** = *render the templates
  with (chart defaults ← `-f` files ← `--set` flags), then `apply` the
  resulting objects to the API server, then store the rendered manifest +
  the values + a revision number as a **release**.*
- **The release lives in the cluster as a Secret** (type
  `helm.sh/release.v1`, base64+gzip), in the release's namespace. There is
  **no server-side component**: Helm 3 deleted Tiller (the Helm 2 in-cluster
  daemon that was a notorious cluster-admin backdoor). `helm` is a *client*;
  the cluster just sees normal `kubectl`-style API calls plus that one
  bookkeeping Secret.
- **Every `helm upgrade` makes a new revision.** `helm history` lists them;
  `helm rollback <NAME> <REV>` re-applies an old revision's manifest. This is
  the atomic "the whole app, as a unit" that raw `kubectl` lacked.
- **Templating is Go `text/template` + the Sprig function library**, with
  Helm's own helpers (`include`, `required`, `tpl`, `.Files`, `.Release`,
  `.Capabilities`). `_helpers.tpl` holds **named templates** so repeated YAML
  (labels, the restricted `securityContext`, the DSN) is written **once** and
  cannot drift: that is the single most important idea for keeping this chart
  faithful to `raw-manifests/`.

The trap to keep in view (covered in *When Helm hurts*): templating is just
string substitution, so a chart *can* become unreadable conditionals: "YAML
with extra steps". The discipline is: parameterise what genuinely varies,
keep the invariant security/scheduling model in helpers, and never let a value
toggle make the app *insecure by default*.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| A value switches off a baseline field, such as `allowPrivilegeEscalation: true` or a writable root filesystem | `values.schema.json` fixes the baseline fields of every `securityProfiles` entry, so the render refuses the value | [05.02](../05-security/02-pod-security.md) for the fields; [07.02](02-packaging-kustomize.md) for overlays |
| A password in a values file or in the release record | Prod sets `dbCredentials.create: false`; the Secret comes from outside the chart | [03.02](../03-config-and-storage/02-secrets.md) |
| A default credential in the production path, such as a stock login in a connection Secret | The chart holds no KEDA connection string and renders no Secret for it; `keda.enabled=true` without `keda.connectionSecretName` fails the render | [03.02](../03-config-and-storage/02-secrets.md), [11.05](../11-advanced-production-patterns/05-secrets-at-scale.md) |
| A chart or image other than the one you reviewed | Pin the chart by digest, check a signature when the publisher makes one, render and scan before install | [05.03](../05-security/03-supply-chain.md); [07.03](03-cicd-pipeline.md) for signing in CI |

## Diagrams

### `helm install` flow: chart + values → render → release Secret → API → revision (Mermaid)

This chart's actual lifecycle: it has **no** pre-install hook (only the
`db-migrate` post-install/post-upgrade hook), so the flow is render → apply
the normal objects → run post-* hooks → write the release Secret. (If a chart
*did* declare a pre-install hook, Helm would apply it between render and the
normal objects, waiting for it first; the dashed node below shows where that
would slot in for a chart that has one; this chart skips it.)

```mermaid
flowchart TD
    chart["Chart on disk<br/>templates/ + values.yaml<br/>+ Chart.yaml + _helpers.tpl"]
    vals["User values<br/>-f values-prod.yaml<br/>--set image.tag=1.0.0"]
    merge["Merge values<br/>chart defaults &lt; -f files &lt; --set<br/>(values.schema.json validated)"]
    render["Render Go templates + Sprig<br/>include/tpl/required/default<br/>→ one multi-doc YAML stream"]
    prehook["(only if a chart has them)<br/>pre-install hooks fire here<br/>— this chart has NONE"]
    apply["Apply all normal release objects<br/>(incl. postgres StatefulSet)<br/>to kube-apiserver<br/>(admission incl. PodSecurity)"]
    hookpost["Then post-install/post-upgrade hooks<br/>(db-migrate Job) — AFTER all normal<br/>objects, by lifecycle event; Helm waits"]
    rel["Write release Secret<br/>helm.sh/release.v1<br/>(manifest+values, revision N)"]
    hist["helm history / status<br/>helm rollback N-1<br/>re-applies revision N-1"]

    chart --> merge
    vals --> merge
    merge --> render
    render -. "(none in this chart)" .-> prehook
    render --> apply --> hookpost --> rel --> hist
```

### Chart directory tree (ASCII)

```
 examples/bookstore/helm/bookstore/
 ├── Chart.yaml              apiVersion v2, type application, version/appVersion,
 │                           kubeVersion ">=1.30.0-0" (no dependencies — see below)
 ├── values.yaml             ALL defaults; reproduces raw-manifests exactly
 ├── values.schema.json      JSON Schema: toggles, image blocks, securityProfiles
 ├── values-dev.yaml         per-env overrides (1 replica, debug, no HPA/PDB)
 ├── values-staging.yaml     prod shape, half scale, SM/PR on
 ├── values-prod.yaml        4 replicas, registry images, demo Secret OFF
 ├── .helmignore             package-time excludes
 ├── README.md               values table + the CRD-toggle prereqs
 └── templates/
     ├── _helpers.tpl        named templates: labels, the restricted SC per
     │                       image, the SINGLE DB_DSN, ingress-XOR-gateway guard
     ├── 00-namespace.yaml   ns + PSA restricted labels + ResourceQuota/LimitRange
     ├── 05-serviceaccounts-rbac.yaml   8 SAs (automount:false) + catalog Role
     ├── 10..14, 19          catalog/storefront/redis/rabbitmq/orders/pay-worker
     ├── 20-postgres-statefulset.yaml   headless Svc + StatefulSet + VCT
     ├── 21-db-migrate-job.yaml         Job as a post-install/upgrade HOOK
     ├── 22-cleanup-cronjob.yaml        CronJob (normal release object)
     ├── 30-catalog-canary.yaml         toggle (XOR catalog)
     ├── 35-priorityclasses.yaml        cluster-scoped, resource-policy: keep
     ├── 40-services.yaml / 50-ingress.yaml / 51-gateway.yaml (ingress XOR gw)
     ├── 60-networkpolicy.yaml          all 10 policies
     ├── 70/80/81/83/18      CRD-backed: kyverno/SM/PR/KEDA/snapshot (toggles OFF)
     ├── 82-hpa-catalog.yaml / 84-pdb.yaml   built-in (toggles ON)
     └── NOTES.txt           post-install guidance + the demo-Secret warning
 (crds/ — Helm's special CRD dir — is intentionally NOT used here; see
  "How it works under the hood" for why the CRD objects are toggled instead.)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** All `helm`
and `kubectl` commands below are run from there; chart paths are relative to
it. This chapter does **not** modify `raw-manifests/`; it introduces the
parallel [`examples/bookstore/helm/bookstore/`](../examples/bookstore/helm/bookstore/)
chart and operates it.

We will: (0) install Helm + a clean kind cluster + the four images; (1) `helm
lint`/`template` and read the render; (2) create a PSA-labelled namespace and
`helm install` into it; (3) inspect the release
(`list`/`status`/`get manifest`/`history`); (4) a values override + `helm
upgrade` + `helm rollback`; (4a) recover a release stuck in pending-upgrade
after a killed upgrade; (5) prove restricted admission with a server
dry-run; (6) toggle a CRD-backed extra and see the honest "needs an operator"
behaviour; (7) a library chart, chart tests, helm-unittest, `ct` and Helm 4
beside Helm 3.

Subsections 1c to 1f are a second script, `labs/07-01-verify.sh`, which you
can run from any directory. It needs no cluster and never calls `kubectl`.
Its output there is from one recorded run on the lab host (a 4-core Linux
laptop with about 7 GiB of memory, Ubuntu 26.04.1 LTS, Docker 29.8.2), driven
by a local harness and not a GitHub Actions runner, on 2026-12-12, in
transcript steps 2d to 2n. The run exited 0.

The tools are Helm v3.22.1, cosign v3.1.4, trivy 0.76.1, yq v4.54.3 and oras
1.4.0. The script downloads each at its pinned release and accepts the file
only when its SHA-256 matches both the pin and the release's published
checksum. To follow by hand you need those tools at those versions, plus
`gpg`, `jq`, `curl` and Docker. The charts and images come from quay.io and
ghcr.io, and the tools from their release pages, all read on 2026-12-12. If a
publisher moves a tag, the success line in 1c stops printing. No namespace is
created or labelled, no exception is registered, and nothing is applied: the
render goes to a file. The script writes the name `p07-01-cert-manager` into
the render as the release namespace, and the commands here use
`cert-manager`. No output in 1c to 1f depends on that difference.

Some things did not work at first, and the script now handles them:

- `cosign copy` is deprecated, so the script copies with oras.
- `helm pull --verify` fails on a digest reference (see 1f).
- Helm needs `--plain-http` for the local registry.
- On a dry run on a Mac, a registry on port 5000 answered 403, so the script
  uses 5001. The cause was not investigated.
- A first reading of cosign alone made Argo CD look unsigned. The provenance
  route shows it is signed (1b and 1c).

Subsections 7 to 7e are a third script, `labs/07-01-helm4.sh`, tier A, which
you can run from any directory against a kind cluster you own. It is a
separate recording from the one above: it ran on a GitHub-hosted runner, not
the lab host, on 2026-12-18, and the runner job succeeded. The script runs
with `set +e`, so its exit status alone proves little: the transcript shows
every step passing except the ones marked as deliberate failures. Its output is
transcript steps 13a to 13i. Its tools are Helm v3.22.2, Helm v4.3.3,
helm-unittest 1.3.0 and `ct` v3.15.0, each checked against its published SHA-256. It needs a kind
cluster, `kubectl`, `jq`, `git`, `curl`, `tar` and Docker. It labels its two
namespaces `restricted` and deletes them. The node used 609.5 MiB in that
run. What failed first in that script is listed in 7.

Subsection 4a is a fourth script, `labs/07-01-teach.sh`, which you can run
from any directory against a kind cluster you own, on Linux x86_64 or macOS
arm64. It refuses any other kubectl context. It needs `kubectl`, `jq`, `curl`,
`tar`, `pgrep` and Docker (Docker only to read the node's memory at the end).
It creates two namespaces labelled `restricted`, with a default-deny ingress
policy, and removes all of it at the end. It runs with `set +e`, so read each
step. Its output is transcript steps 14a to 14j. It ran on a GitHub-hosted
runner, not the lab host, on 2026-12-22 UTC, and the script exited 0. The node
used 655 MiB.

**Start here directly.** From the repository root, `make lab-start CH=07.01`
brings a local kind cluster to step 1, with the cluster and the four images of
step 0 ready ([how it works](../examples/labs/README.md)). You still need
Helm, which step 0 installs.

### 0. Prerequisites: Helm, a fresh cluster, the images (self-bootstrapping)

`helm` is a single static binary; install it once
([helm.sh/docs/intro/install](https://helm.sh/docs/intro/install/)):

```sh
# Linux, amd64. This guide installs Helm v3.22.2. On macOS use shasum -a 256 -c.
curl -fsSLO https://get.helm.sh/helm-v3.22.2-linux-amd64.tar.gz
curl -fsSLO https://get.helm.sh/helm-v3.22.2-linux-amd64.tar.gz.sha256sum
sha256sum -c helm-v3.22.2-linux-amd64.tar.gz.sha256sum
tar -xzf helm-v3.22.2-linux-amd64.tar.gz linux-amd64/helm
sudo install -m 0755 linux-amd64/helm /usr/local/bin/helm
#  or: go install helm.sh/helm/v3/cmd/helm@v3.22.2
helm version
```

> **Which Helm?** The block above installs **Helm v3.22.2**, the patch release
> of the last Helm 3 minor line (v3.22.x). v3.22.2 and Helm v4.3.3 are
> security releases, both published on 2026-12-06, with seven advisories
> between them
> ([security release post](https://helm.sh/blog/security-release-v4.3.3-v3.22.2)).
> Six of them affect Helm 3.22.1 and Helm 4.3.2 and earlier: memory
> exhaustion from large downloads, a `values.schema.json` `$ref` that fetches
> URLs, `helm dependency build --verify` accepting a dependency with no
> provenance file, and `--username` and `--password` sent to every registry a
> chart's dependencies name. The seventh, a content-cache poisoning, affects
> Helm 4.3.2 and earlier only. Install 3.22.2 or 4.3.3, not an older release.
> The commands in 1 to 6 and the transcript steps for them were recorded on
> Helm 3.22.1, before the advisories, and so was `labs/07-01-verify.sh`, which
> still accepts only 3.22.1; to replay it, put a 3.22.1 binary in a scratch
> directory first. Steps 13a to 13i ran Helm 3.22.2 and Helm 4.3.3. Helm 3 gets
> security fixes only until **February 10, 2027**, and no Helm 3 release of any
> kind after that date
> ([Helm 3 end of life](https://helm.sh/blog/helm-v3-end-of-life), June 2,
> 2026). Plan the move to Helm 4 before then. Subsection
> [7e](#7e-what-breaks-and-what-does-not) lists what changes on Helm 4: a
> shell post-renderer becomes a plugin, `--atomic` becomes
> `--rollback-on-failure`, and an upgrade keeps its apply method.

A clean local cluster + the four Bookstore images loaded (the same
self-bootstrap as every prior chapter; the chart pulls `postgres:16`,
`redis:7`, `rabbitmq:3.13-management` from the registry; only the four
`bookstore/*:dev` images are `kind load`ed):

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
kubectl cluster-info

# Build + load the four app images (full instructions: examples/bookstore/app/README.md)
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done
```

> **Self-bootstrapping note.** After any `kind delete && kind create` you must
> re-`kind load` the four images and re-run the namespace and `helm install`
> steps below. A fresh cluster has neither. Unlike the raw-manifests chapters, there is **no
> `kubectl apply` chain to replay**: a single `helm install` creates the
> namespace (PSA-labelled), every object, and runs the migration hook. That
> consolidation is the point of this chapter.

### 1. Lint and render: read what Helm will apply

`helm lint` checks chart structure/templates without a cluster:

```sh
helm lint examples/bookstore/helm/bookstore
```

<!-- gate: output -->
```text
==> Linting examples/bookstore/helm/bookstore
[INFO] Chart.yaml: icon is recommended
# ...
1 chart(s) linted, 0 chart(s) failed
```

`0 chart(s) failed`. The single `[INFO]` is cosmetic (a chart `icon:` URL is
recommended for chart-repo UIs; irrelevant for a guide chart); INFO is not a
failure or even a warning.

`helm template` renders the chart locally (no cluster, no release) so you can
**read exactly what would be applied**, the habit that keeps templating
honest:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore | less
```

Sanity-check it against the API server **without applying** (client dry-run):

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  | kubectl apply --dry-run=client -f - 2>&1 | grep -c "created (dry run)"
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  | kubectl apply --dry-run=client -f - 2>&1 | grep -c "no matches for kind"
```

On an empty cluster all 49 objects report `created (dry run)`. The lab cluster
already held the three `bookstore-*` PriorityClasses from an earlier run, so
its count was 46 and those three reported `configured (dry run)`. Its count of
`no matches for kind` was 0. The lab output in this chapter came from a cluster
with a different name, and the transcript records that substitution.

That zero is by design: every CRD-backed object (ServiceMonitor,
PrometheusRule, KEDA `ScaledObject`, Gateway, Kyverno `ClusterPolicy`,
VolumeSnapshot) is behind a value toggle that defaults **off** where the CRD
is not built into Kubernetes, so a plain render is 100% built-in API kinds.

### 1a. Values the schema refuses

Helm merges the chart's values, then each `-f` file, then each `--set`, so any
of them can change a field. The chart's `values.schema.json` fixes the baseline
fields in every `securityProfiles` entry: `runAsNonRoot: true`, `runAsUser` of
at least 1, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`,
`capabilities.drop` containing `ALL`, and the `RuntimeDefault` seccomp profile.
It also refuses any field it does not list, so `privileged` and
`capabilities.add` are refused. It pins the namespace's Pod Security level to
`restricted` and keeps the NetworkPolicy on. Helm validates the values before
it renders, so a refused value stops the command and nothing is produced:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set securityProfiles.goService.container.allowPrivilegeEscalation=true 2>&1 | tail -n 3
```

<!-- gate: output -->
```text
bookstore:
- at '/securityProfiles/goService/container/allowPrivilegeEscalation': value must be false
```

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set securityProfiles.goService.container.privileged=true | head -n 3
```

<!-- gate: output -->
```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
bookstore:
- at '/securityProfiles/goService/container': additional properties 'privileged' not allowed
```

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set 'securityProfiles.goService.container.capabilities.add[0]=SYS_ADMIN' | head -n 3
```

<!-- gate: output -->
```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
bookstore:
- at '/securityProfiles/goService/container/capabilities/add': maxItems: got 1, want 0
```

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.psa.enforce=privileged | head -n 3
```

<!-- gate: output -->
```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
bookstore:
- at '/namespace/psa/enforce': value must be 'restricted'
```

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set networkPolicy.enabled=false | head -n 3
```

<!-- gate: output -->
```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
bookstore:
- at '/networkPolicy/enabled': value must be true
```

The schema is not a complete policy. The Kyverno action is `Audit` on purpose
(see the toggles below), so the schema does not pin it.

`readOnlyRootFilesystem=false` and `runAsUser=0` fail the same way. A workload
that needs a writable path gets an `emptyDir` mounted at that path, as the
baseline's `/tmp` mount does, not a looser profile.

### 1b. Pin a chart you did not write, and check it first

A third-party chart is someone else's code running with your cluster rights:
its templates decide what gets applied, and its hooks run Jobs during install.
Pin the exact artifact, check its signature if the publisher makes one, and
read the render before you install. The example here is the Argo CD chart,
which [07.04](04-gitops-argocd.md) installs.

Read the version and the digest that the registry serves for it:

```sh
helm show chart oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6 | grep -E '^(version|appVersion):'
```

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
appVersion: v3.5.6
version: 10.11.6
```

From now on, name the chart by that digest, as in
`oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f4...`. A digest cannot be
moved the way a tag can, so the artifact you reviewed is the one that installs. Helm accepts the digest form in `helm show` and
`helm template`.

Check for a cosign signature. On the day of the captured run, cosign found
none for this digest under the publisher's GitHub Actions identity:

```sh
cosign verify --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp 'https://github.com/argoproj/argo-helm/.*' \
  ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
```

<!-- gate: output -->
```text
Error: no signatures found
error during command execution: no signatures found
```

A missing cosign signature is a fact to record, and it is true only of the
cosign route. Argo CD is signed another way: the publisher signs a Helm
provenance file, and `helm pull --verify` checks it. That route is in
[1c](#1c-check-the-signature-by-the-route-the-publisher-uses). Call a chart
unsigned only after both routes come back empty. Until then, the digest pin
and the render review are the checks you have. The regular expression in the
example accepts a signature from any workflow and any ref under the
publisher's repository, so it is a first look and not a check. When a
publisher does sign with cosign, pin the full identity with
`--certificate-identity` and the workflow and ref that the publisher's own
documentation names. This guide does not state a cosign identity for Argo CD,
because the cosign route found none to read it from.

Render the chart to a file, count its objects and scan the render. Helm
renders with the chart's default values here; a real install uses your values.

```sh
mkdir -p review
helm template argo-cd oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6 \
  -n argocd > review/argo-cd.yaml
grep -c "^kind:" review/argo-cd.yaml
trivy config --quiet --severity HIGH,CRITICAL review | grep -E "^(Total|Failures|review/)|Tests:"
```

<!-- gate: output -->
```text
59
```

<!-- gate: output -->
```text
Tests: 47 (SUCCESSES: 35, FAILURES: 12)
Failures: 12 (HIGH: 7, CRITICAL: 5)
```

Twelve checks fail at HIGH or CRITICAL on the defaults. A scan is a review
queue, not a verdict: for each failure, fix it in values, record an exception
with its reason and an expiry, or do not install. Hooks are rendered too, so
search the render for `helm.sh/hook` before you install. `helm template` runs
no workload, but `helm install` will run every hook it finds.

### 1c. Check the signature by the route the publisher uses

Transcript steps 2e to 2h give the outputs in this subsection, from the lab's
recorded run. Run 1c to 1f in one empty scratch directory: each step reads
files that an earlier one wrote, and 1e scans every file in `review`.

A chart can be signed one of two ways, both, or neither. The first way is
Helm provenance. The publisher packages the chart with `helm package --sign`,
which writes a `.prov` file next to the archive. The file holds the chart's
`Chart.yaml` and the SHA-256 of the archive, and an OpenPGP signature covers
the whole file. `helm pull --verify` and `helm verify` check it. The second
way is cosign, which signs the OCI artifact in the registry. The two routes
are separate. A cosign search that finds nothing says nothing about the
provenance file, and a failed provenance check says nothing about cosign.

Argo CD is the chart this chapter installs, and its publisher signs the first
way. The argo-helm README gives the fingerprint of its key. Fetch the key,
dearmor it, and compare the key's fingerprint with the one the README prints.
The key file is ASCII-armored. The Helm page says Helm reads armored keyrings
from 4.3.0 on, and this guide uses Helm 3.22, so the key is dearmored
first. The same fingerprint is also in each chart's `artifacthub.io/signKey`
annotation, which is a second place to compare against.

```sh
curl -fsSL -o argo-pgp-keys.asc https://argoproj.github.io/argo-helm/pgp_keys.asc && gpg --dearmor < argo-pgp-keys.asc > argo.gpg
got=$(gpg --show-keys --with-colons argo.gpg | awk -F: '$1=="fpr" {print $10; exit}')
echo "key fingerprint: $got"
[ "$got" = 2B8F22F57260EFA67BE1C5824B11F800CD9D2252 ] && echo "matches the fingerprint in the argo-helm README" || echo "DOES NOT MATCH the README"
```

<!-- gate: output -->
```text
key fingerprint: 2B8F22F57260EFA67BE1C5824B11F800CD9D2252
matches the fingerprint in the argo-helm README
```

Now pull the chart with verification. The digest in the output is the one
1b printed. The `sed` cuts the signer's e-mail address out of Helm's "Signed
by" line.

```sh
mkdir argo && helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6 --verify --keyring argo.gpg -d argo | sed 's/ <[^>]*>//'
```

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
Signed by: Argo Helm maintainers
Using Key With Fingerprint: 2B8F22F57260EFA67BE1C5824B11F800CD9D2252
Chart Hash Verified: sha256:d8f096d87513b41ff754053a7f9604c943bf29c15436a79226fd51595ea67d05
```

A pass means that the publisher's key signed the provenance file, and that
file vouches for this chart's `Chart.yaml` and the hash of this archive. It
does not mean the chart is safe. The templates still run with your cluster
rights, and the images are separate artifacts. The fingerprint comparison
guards against a swapped key file. The key file and the README both come from
the publisher, so it does not show that the publisher is who you think it is.

Grafana's chart is the foil. Its publisher signs nothing on either route
this chapter checks.
Pull it with the same flags, then ask cosign:

```sh
mkdir grafana && helm pull oci://ghcr.io/grafana/helm-charts/grafana --version 10.5.15 --verify --keyring argo.gpg -d grafana
cosign tree ghcr.io/grafana/helm-charts/grafana:10.5.15
```

<!-- gate: output -->
```text
Pulled: ghcr.io/grafana/helm-charts/grafana:10.5.15
Digest: sha256:3d75dc3173c3fb07eaa8853283f38558c7c27259f7ed00cf8c096173667426a1
Error: failed to fetch provenance "oci://ghcr.io/grafana/helm-charts/grafana:10.5.15.prov"
```

<!-- gate: output -->
```text
📦 Supply Chain Security Related artifacts for an image: ghcr.io/grafana/helm-charts/grafana:10.5.15
No Supply Chain Security Related Artifacts found for image ghcr.io/grafana/helm-charts/grafana:10.5.15,
 start creating one with simply running$ cosign sign <img>
```

On 2026-12-12 this chart is unsigned by both routes. It has no provenance
file, and cosign finds no signature, attestation or SBOM. For this chart the
digest pin and the render review are the only checks. Write that in the
review record in those words, so the next reader knows that no signature
existed on either route this chapter checks.

cert-manager is the chart that signs, and it is the worked example for the
rest of this section. It publishes its keyring on the code-signing page, and
the file name carries the fingerprint of that key. The publisher publishes no
hash for the keyring or for its cosign key, so the lab records the SHA-256 it
saw at first fetch and checks against that. Fetch both files, check their
hashes, and compare the keyring's fingerprint with the one in the file name:

```sh
curl -fsSL -o cm.gpg https://cert-manager.io/public-keys/cert-manager-keyring-2021-09-20-1020CF3C033D4F35BAE1C19E1226061C665DF13E.gpg && curl -fsSL -o cm.pem https://cert-manager.io/public-keys/cert-manager-pubkey-2021-09-20.pem
echo "3c150100c94f127dc92acbc5d71dc6417cd87b726fc542ea5e15e8f98653284c  cm.gpg" | sha256sum -c -
echo "62151ffda7bb5350367480750ff1cb75d53f0f83baca524044e5274aa83b63a6  cm.pem" | sha256sum -c -
got=$(gpg --show-keys --with-colons cm.gpg | awk -F: '$1=="fpr" {print $10; exit}')
[ "$got" = 1020CF3C033D4F35BAE1C19E1226061C665DF13E ] && echo "keyring fingerprint $got matches the one in the file name on the code-signing page"
```

<!-- gate: output -->
```text
cm.gpg: OK
cm.pem: OK
keyring fingerprint 1020CF3C033D4F35BAE1C19E1226061C665DF13E matches the one in the file name on the code-signing page
```

Now pull the chart with verification, against the keyring:

```sh
mkdir cm && helm pull oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 --verify --keyring cm.gpg -d cm | sed 's/ <[^>]*>//'
ls cm
```

<!-- gate: output -->
```text
Pulled: quay.io/jetstack/charts/cert-manager:v1.21.3
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Pulled: quay.io/jetstack/charts/cert-manager:v1.21.3
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Signed by: cert-manager Maintainers
Using Key With Fingerprint: 1020CF3C033D4F35BAE1C19E1226061C665DF13E
Chart Hash Verified: sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
cert-manager-v1.21.3.tgz
cert-manager-v1.21.3.tgz.prov
```

The line `Chart Hash Verified` is the hash of the archive that the key
signed. It has to match the content the registry serves, and a tag can be
moved. So the next commands ask two questions: does the tag still serve the
digest this review recorded, and does the file on disk verify on its own?

```sh
verified=$(helm pull oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 --verify --keyring cm.gpg -d cm 2>&1 | awk '/^Chart Hash Verified/ {print $4}')
tag_digest=$(helm pull oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 -d cm 2>&1 | awk '/^Digest:/ {print $2; exit}')
echo "hash the signature covers: $verified"
echo "digest the tag serves now: $tag_digest"
[ "$tag_digest" = sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 ] && echo "the tag still serves the digest this review recorded"
helm verify --keyring cm.gpg cm/cert-manager-v1.21.3.tgz | sed 's/ <[^>]*>//'
```

<!-- gate: output -->
```text
hash the signature covers: sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
digest the tag serves now: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
the tag still serves the digest this review recorded
```

<!-- gate: output -->
```text
Signed by: cert-manager Maintainers
Using Key With Fingerprint: 1020CF3C033D4F35BAE1C19E1226061C665DF13E
Chart Hash Verified: sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
```

`helm verify` checks a local archive against its `.prov` file. `helm pull
--verify` does the same check after the download. Either one passes here.

The next step is deliberate. Change one value in a copy of the chart, repack
it, and check the copy against the original provenance file. The check should
fail. The failure shows that the signature is tied to the exact archive, and
that the check is not an empty ritual.

```sh
mkdir -p tamper/src tamper/out && tar -xzf cm/cert-manager-v1.21.3.tgz -C tamper/src
sed 's#^imageRegistry: .*#imageRegistry: registry.invalid#' tamper/src/cert-manager/values.yaml > tamper/values.new && mv tamper/values.new tamper/src/cert-manager/values.yaml
helm package tamper/src/cert-manager -d tamper/out | sed 's#saved it to: .*/#saved it to: <tmp>/#'
cp cm/cert-manager-v1.21.3.tgz.prov tamper/out/
helm verify --keyring cm.gpg tamper/out/cert-manager-v1.21.3.tgz
```

<!-- gate: output -->
```text
Successfully packaged chart and saved it to: <tmp>/cert-manager-v1.21.3.tgz
Error: sha256 sum does not match for cert-manager-v1.21.3.tgz: "sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17" != "sha256:64df3bf2486846929744f4dad97939143617a1695c01f650461a91b981f340a0"
```

The provenance route is one way. cert-manager's code-signing page also
documents cosign, for the images. The chart artifact carries a cosign
signature from the same key, which the recorded run verified. That is an
observation from the run, not a promise in the publisher's documentation, so
treat it as a check that may change. The command takes the publisher's key
rather than a workflow identity:

```sh
echo "chart  $(cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --key cm.pem quay.io/jetstack/charts/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"')"
: > image-digests.txt
for img in cert-manager-controller cert-manager-webhook cert-manager-cainjector cert-manager-acmesolver cert-manager-startupapicheck; do
  d=$(cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --key cm.pem quay.io/jetstack/$img:v1.21.3 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"')
  echo "$img $d" | tee -a image-digests.txt
done
```

<!-- gate: output -->
```text
chart  sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
cert-manager-controller sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
cert-manager-webhook sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
cert-manager-cainjector sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
cert-manager-acmesolver sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7
cert-manager-startupapicheck sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1
```

The keyless form from 1b fails on this chart. It asks for a certificate on
the signature, and this signature is key-based and carries none. So the
identity to pin here is the key, not a workflow:

```sh
cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity-regexp 'https://github.com/cert-manager/.*' quay.io/jetstack/charts/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
```

<!-- gate: output -->
```text
Flag --signature-digest-algorithm has been deprecated, please use --bundle, which already includes the digest algorithm
WARNING: Skipping tlog verification is an insecure practice that lacks transparency and auditability verification for the signature.
Error: no matching signatures: no certificate found on signature
error during command execution: no matching signatures: no certificate found on signature
```

Two flags in those commands need a word. `--signature-digest-algorithm sha512`
is what the publisher's page gives, and cosign 3.1.4 marks it deprecated in
favour of `--bundle`. Following the page as written prints that warning.
`--insecure-ignore-tlog` is the publisher's own instruction too. It skips the
transparency-log check, so the signature has no log entry to check against
and the key is the only evidence. The five image digests from the cosign
loop are the ones a verified signature covers. 1f pins its values file to
them.

What a chart signature does not cover: the images, which are separate
artifacts with their own signatures; the values you pass; and what the
templates do once rendered. The render in 1d reads the templates. The scan in
1e is a second look at the same render.

### 1d. Read what the render creates, before the scan does

Transcript step 2i gives the outputs in this subsection, from the render of
the chart's default values with `crds.enabled=true`.

The 1b render only counted objects. Here the render is written to a file,
turned into JSON with `yq`, and read with `jq`. Each command answers one
question. The first counts kinds.

```sh
mkdir -p review
helm template cert-manager cm/cert-manager-v1.21.3.tgz -n cert-manager --set crds.enabled=true > review/cert-manager.yaml
yq -o=json -I=0 '.' review/cert-manager.yaml > cert-manager.json
jq -r 'select(.kind) | .kind' cert-manager.json | sort | uniq -c | sort -rn
```

<!-- gate: output -->
```text
     13 ClusterRole
     10 ClusterRoleBinding
      6 CustomResourceDefinition
      4 ServiceAccount
      4 RoleBinding
      4 Role
      3 Service
      3 Deployment
      1 ValidatingWebhookConfiguration
      1 MutatingWebhookConfiguration
      1 Job
```

Thirty-one of the 50 objects are cluster-scoped: 13 ClusterRoles, 10
ClusterRoleBindings, 6 CustomResourceDefinitions and 2 webhook configurations.
The other 19 are namespaced. Here "namespaced" means the template set
`metadata.namespace`. That is a reading of this chart, not an API discovery,
because no cluster was used.

```sh
jq -r 'select(.kind) | if .metadata.namespace then "namespaced" else "cluster-scoped" end' cert-manager.json | sort | uniq -c
jq -r 'select(.kind and (.metadata.namespace | not)) | .kind' cert-manager.json | sort -u | paste -sd' ' -
```

<!-- gate: output -->
```text
     31 cluster-scoped
     19 namespaced
```

<!-- gate: output -->
```text
ClusterRole ClusterRoleBinding CustomResourceDefinition MutatingWebhookConfiguration ValidatingWebhookConfiguration
```

The next command lists every object that the template put in a namespace
other than the release's.

```sh
jq -r --arg ns cert-manager 'select(.metadata.namespace != null and .metadata.namespace != $ns) | .kind + " " + .metadata.name + " in " + .metadata.namespace' cert-manager.json
```

<!-- gate: output -->
```text
Role cert-manager-cainjector:leaderelection in kube-system
Role cert-manager:leaderelection in kube-system
RoleBinding cert-manager-cainjector:leaderelection in kube-system
RoleBinding cert-manager:leaderelection in kube-system
```

Two Roles and two RoleBindings land in `kube-system` whatever `-n` says. A
restricted label on the release namespace does not reach them, so check
them as their own objects.

Next, RBAC. This lists the ClusterRoles that reach Secrets, with their verbs,
and then counts the rules that use a wildcard.

```sh
jq -r 'select(.kind == "ClusterRole") | select(any(.rules[]; (.resources // []) | index("secrets"))) | .metadata.name + ": " + ([.rules[] | select((.resources // []) | index("secrets")) | .verbs | join(",")] | join(" | "))' cert-manager.json
jq -s '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(((.verbs // []) | index("*")) or ((.resources // []) | index("*")))] | length' cert-manager.json
```

<!-- gate: output -->
```text
cert-manager-cainjector: get,list,watch
cert-manager-controller-issuers: get,list,watch,create,update,delete
cert-manager-controller-clusterissuers: get,list,watch,create,update,delete
cert-manager-controller-certificates: get,list,watch,create,update,delete,patch
cert-manager-controller-orders: get,list,watch
cert-manager-controller-challenges: get,list,watch | get,list,watch
0
```

Six ClusterRoles reach Secrets across the whole cluster. None uses a `*` verb
or a `*` resource, and the wildcard count is 0. That is a narrower result
than "no Secret access", and the verbs are the thing to read.

Two webhook configurations come next, and then the hook.

```sh
jq -r 'select(.kind | test("WebhookConfiguration")) | [.kind, .metadata.name, (.webhooks | length | tostring) + " webhook(s)", "failurePolicy=" + .webhooks[0].failurePolicy] | join(" ")' cert-manager.json
jq -r 'select(.metadata.annotations["helm.sh/hook"]) | [.kind, .metadata.name, .metadata.annotations["helm.sh/hook"]] | join(" ")' cert-manager.json
```

<!-- gate: output -->
```text
MutatingWebhookConfiguration cert-manager-webhook 1 webhook(s) failurePolicy=Fail
ValidatingWebhookConfiguration cert-manager-webhook 1 webhook(s) failurePolicy=Fail
```

<!-- gate: output -->
```text
ServiceAccount cert-manager-startupapicheck post-install
Role cert-manager-startupapicheck:create-cert post-install
RoleBinding cert-manager-startupapicheck:create-cert post-install
Job cert-manager-startupapicheck post-install
```

Both webhook configurations use `failurePolicy=Fail`. While the webhook is
down, creating the objects it matches fails. That is an availability decision
for the team that runs the cluster, not a vulnerability. The hook is a Job,
with its own ServiceAccount, Role and RoleBinding. `helm install` runs it.
`helm template` only renders it, which is why 1b says to search the render
for hooks.

Last, the images. The `grep` pattern matches `quay.io` references wherever
they appear, not only after `image:`.

```sh
grep -oE 'quay\.io/[^" ]+' review/cert-manager.yaml | sort | uniq -c
grep -c '@sha256:' review/cert-manager.yaml
```

<!-- gate: output -->
```text
      1 quay.io/jetstack/cert-manager-acmesolver:v1.21.3
      1 quay.io/jetstack/cert-manager-cainjector:v1.21.3
      1 quay.io/jetstack/cert-manager-controller:v1.21.3
      1 quay.io/jetstack/cert-manager-startupapicheck:v1.21.3
      1 quay.io/jetstack/cert-manager-webhook:v1.21.3
0
```

Five image references, all by tag, none by digest. The `acmesolver` image
appears only in a container argument, so a `grep image:` would miss it. This
pattern does not.

The last check is the security baseline in
[01.01](../01-core-workloads/01-pods.md#baseline), against the three
Deployments:

```sh
jq -r 'select(.kind == "Deployment") | .metadata.name as $n | .spec.template.spec as $p | $p.containers[] | [$n, "runAsNonRoot=" + ($p.securityContext.runAsNonRoot | tostring), "seccomp=" + ($p.securityContext.seccompProfile.type // "none"), "allowPrivilegeEscalation=" + (.securityContext.allowPrivilegeEscalation | tostring), "readOnlyRootFilesystem=" + (.securityContext.readOnlyRootFilesystem | tostring), "drop=" + ((.securityContext.capabilities.drop // []) | join(",")), "resources=" + (if (.resources // {}) == {} then "none" else "set" end)] | join(" ")' cert-manager.json
```

<!-- gate: output -->
```text
cert-manager-cainjector runAsNonRoot=true seccomp=RuntimeDefault allowPrivilegeEscalation=false readOnlyRootFilesystem=true drop=ALL resources=none
cert-manager runAsNonRoot=true seccomp=RuntimeDefault allowPrivilegeEscalation=false readOnlyRootFilesystem=true drop=ALL resources=none
cert-manager-webhook runAsNonRoot=true seccomp=RuntimeDefault allowPrivilegeEscalation=false readOnlyRootFilesystem=true drop=ALL resources=none
```

| Baseline field | Chart (all three Deployments) |
| --- | --- |
| `runAsNonRoot: true` | Set |
| `seccompProfile: RuntimeDefault` | Set |
| `allowPrivilegeEscalation: false` | Set |
| `readOnlyRootFilesystem: true` | Set |
| `capabilities: drop: ["ALL"]` | Set |
| `resources` (requests and a memory limit) | Not set (`resources=none`) |

The chart meets most of the baseline out of the box. It sets no resources, so
the values file has to add them. Set them from the workload's measured use,
as [01.03](../01-core-workloads/03-resources-and-qos.md) explains, and not
from numbers copied out of a chart. This check did not cover
`automountServiceAccountToken` or the `/tmp` mount. Check both in the values
before you install.

### 1e. Scan the render, and read the findings

Transcript step 2j gives the outputs in this subsection. The scan uses the
same tool as 1b, `trivy config`, on the render from 1d.

```sh
trivy config --quiet --severity HIGH,CRITICAL review | grep -E "Tests:|Failures:"
trivy config --quiet --severity HIGH,CRITICAL --format json review | jq -r '.Results[]?.Misconfigurations[]? | .ID + " " + .Severity + " " + .Title' | sort | uniq -c
trivy config --quiet --include-non-failures --format json review | jq -r '[.Results[]?.Misconfigurations[]? | select(.ID | IN("KSV-0012","KSV-0014","KSV-0001","KSV-0003","KSV-0030"))] | group_by(.ID) | map(.[0].ID + " " + (map(.Status) | group_by(.) | map(.[0] + "=" + (length | tostring)) | join(" "))) | .[]'
```

<!-- gate: output -->
```text
Tests: 44 (SUCCESSES: 34, FAILURES: 10)
Failures: 10 (HIGH: 2, CRITICAL: 8)
```

<!-- gate: output -->
```text
      7 KSV-0041 CRITICAL Manage secrets
      2 KSV-0056 HIGH Manage Kubernetes networking
      1 KSV-0114 CRITICAL Manage webhookconfigurations
```

<!-- gate: output -->
```text
KSV-0001 PASS=1
KSV-0003 PASS=1
KSV-0012 PASS=1
KSV-0014 PASS=1
KSV-0030 PASS=1
```

The summary says 44 checks ran and 10 failed: 2 at HIGH and 8 at CRITICAL.
The second command counts the IDs behind the failures. Seven are KSV-0041
(manage secrets), two are KSV-0056 (networking) and one is KSV-0114 (webhook
configurations). All ten are RBAC or webhook findings. The third command
reads the five core checks that the guide relies on, and each one passes.

Read the findings by what produced them. The workload hardening is the
publisher's, and it passes. The findings sit in RBAC and in webhook
configurations, and they follow from what a certificate controller does: it
has to read and write Secrets, and it has to register webhooks. The run did
not try any values to remove them, so test your own values before you count
on that. Expect to decide on these findings and not to fix them in a values
file.

The decision has three options. Accept a finding with a reason and an
expiry, recorded in the guide's `.trivyignore.yaml` registry. Scope the access
down by other means. Or do not install. This subsection records no
exception, because nothing is installed. The RBAC side is covered in
[05.01](../05-security/01-authn-authz-rbac.md). Compare the Argo CD scan in
1b, which failed 12 checks (7 HIGH, 5 CRITICAL): the numbers differ and the
procedure is the same.

### 1f. Mirror the chart and pin everything by digest

Transcript steps 2k to 2n give the outputs in this subsection. Nothing here
touches a cluster. The only container is one local registry.

Start the registry in a container, bound to loopback. The lab pins
`registry:3` by the digest that lab 05.03 uses. It runs read-only, with all
capabilities dropped, no privilege gain, and a non-root user. Port 5000
answered 403 on a dry run, so the lab uses 5001, as lab 05.03 does. The cause
was not investigated.

```sh
docker rm -f p07-01-registry >/dev/null 2>&1
docker pull -q 'registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3' >/dev/null
docker run -d --name p07-01-registry --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 --tmpfs /var/lib/registry:rw,uid=65532,gid=65532,size=256m -p 127.0.0.1:5001:5000 'registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3' >/dev/null && echo "registry started"
curl -sS -o /dev/null -w 'registry answers /v2/ with HTTP %{http_code}\n' http://localhost:5001/v2/
```

<!-- gate: output -->
```text
registry started
```

<!-- gate: output -->
```text
registry answers /v2/ with HTTP 200
```

The script does not start the registry blindly. Before it downloads anything
it stops with an error if something already answers on `localhost:5001`,
because the wait loop would succeed against any registry there and the lab
would then push a tampered chart into it. It also stops if the container is not
running after `docker run`. To use a registry you already run, set
`LAB_REGISTRY_RUNNING=1`. By hand, check first that nothing answers:

```sh
curl -s -o /dev/null -m 3 http://localhost:5001/v2/ && echo "port 5001 is taken"
```

A line `port 5001 is taken` means to stop the other registry or pick another
port. No line means the port is free.

This is a lab registry: plain HTTP on loopback. It has no TLS, no
authentication, no retention policy and no garbage collection. A team mirror
needs all four, and this section does not show them.

Now copy the chart by digest, and copy its `.sig` tag too. The legacy cosign
signature is stored under a tag next to the image, so a copy without that tag
has the chart and not its cosign signature. `cosign copy` is deprecated in
cosign 3.1.4, which names `oras copy` as the replacement, so the lab uses
oras.

```sh
oras cp --no-tty --to-plain-http quay.io/jetstack/charts/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 localhost:5001/mirror/cert-manager:v1.21.3 | tail -n 1
oras cp --no-tty --to-plain-http quay.io/jetstack/charts/cert-manager:sha256-e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240.sig localhost:5001/mirror/cert-manager:sha256-e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240.sig | tail -n 1
```

<!-- gate: output -->
```text
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Digest: sha256:18900685597037ed7cebf912a9bdc9f49bfdd663bcce7408af36310d8f599131
```

Check that the mirror tag serves the upstream digest, and that the copied
signature tag is there:

```sh
echo "mirror tag v1.21.3 serves $(oras resolve --plain-http localhost:5001/mirror/cert-manager:v1.21.3)"
[ "$(oras resolve --plain-http localhost:5001/mirror/cert-manager:v1.21.3)" = sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 ] && echo "same digest as upstream"
oras repo tags --plain-http localhost:5001/mirror/cert-manager
```

<!-- gate: output -->
```text
mirror tag v1.21.3 serves sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
same digest as upstream
sha256-e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240.sig
v1.21.3
```

The signatures travel with the copy. Verify the mirror digest with the
publisher's key, and verify the mirror tag with the keyring:

```sh
cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --key cm.pem localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"'
mkdir mirror-pull && helm pull oci://localhost:5001/mirror/cert-manager --version v1.21.3 --plain-http --verify --keyring cm.gpg -d mirror-pull | sed 's/ <[^>]*>//'
```

<!-- gate: output -->
```text
sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
```

<!-- gate: output -->
```text
Pulled: localhost:5001/mirror/cert-manager:v1.21.3
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Pulled: localhost:5001/mirror/cert-manager:v1.21.3
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Signed by: cert-manager Maintainers
Using Key With Fingerprint: 1020CF3C033D4F35BAE1C19E1226061C665DF13E
Chart Hash Verified: sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
```

There is another way to fill a mirror. `helm push` uploads the archive again,
and it builds a new manifest. The digest is then not upstream's, so a cosign
signature made for the upstream digest does not apply to the new one. The
Helm registries page says a `.prov` file next to the archive is uploaded
with it, and the lab checks that. The `cm/` directory from 1c holds the
archive and its `.prov` file side by side, so `helm push` has both to upload.
Choose one way per mirror, and record which digest your lock file means.

```sh
helm push --plain-http cm/cert-manager-v1.21.3.tgz oci://localhost:5001/pushed
```

<!-- gate: output -->
```text
Pushed: localhost:5001/pushed/cert-manager:v1.21.3
Digest: sha256:4c5ba7dce46d8472ec3c3b414bdf96f02811ea7a72b33e334292a803b45576c7
```

List the layers of the pushed manifest, then pull it with `--verify` and the
keyring. Without the `.prov` layer the pull would have no provenance file to
verify against:

```sh
oras manifest fetch --plain-http localhost:5001/pushed/cert-manager:v1.21.3 | jq -r '.layers[] | .mediaType + " " + .digest'
mkdir pushed-pull && helm pull oci://localhost:5001/pushed/cert-manager --version v1.21.3 --plain-http --verify --keyring cm.gpg -d pushed-pull 2>&1 | sed 's/ <[^>]*>//'
```

<!-- gate: output -->
```text
application/vnd.cncf.helm.chart.provenance.v1.prov sha256:92c767331c38926678a4951a9444da3f04c8e4845aa74504072846ba1984e89c
application/vnd.cncf.helm.chart.content.v1.tar+gzip sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
```

<!-- gate: output -->
```text
Pulled: localhost:5001/pushed/cert-manager:v1.21.3
Digest: sha256:4c5ba7dce46d8472ec3c3b414bdf96f02811ea7a72b33e334292a803b45576c7
Pulled: localhost:5001/pushed/cert-manager:v1.21.3
Digest: sha256:4c5ba7dce46d8472ec3c3b414bdf96f02811ea7a72b33e334292a803b45576c7
Signed by: cert-manager Maintainers
Using Key With Fingerprint: 1020CF3C033D4F35BAE1C19E1226061C665DF13E
Chart Hash Verified: sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
```

The provenance layer survived the push, and its `.prov` content is the same
layer digest that the mirror listing further down this section shows. The
chart hash the key signed is unchanged, so `helm pull --verify` passes against
`pushed/` by tag. The manifest digest is the new one. A cosign signature for
the upstream manifest digest does not cover it, but the Helm provenance route
does. That is one run with one chart and one Helm version: repeat the layer
check for your own charts.

Now pin. The values file below holds the five image digests from the cosign
loop in 1c. It is a values fragment, not a manifest, so it has no `kind:`
line. Write it as shown:

```yaml
image:
  digest: sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
webhook:
  image:
    digest: sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
cainjector:
  image:
    digest: sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
acmesolver:
  image:
    digest: sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7
startupapicheck:
  image:
    digest: sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1
```

Render from the mirror digest, with that file:

```sh
helm template cert-manager oci://localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 --plain-http -n cert-manager --set crds.enabled=true -f values-pinned.yaml > review/pinned.yaml
grep -c '^kind:' review/pinned.yaml
grep -oE 'quay\.io/[^" ]+' review/pinned.yaml | sort | uniq -c | sed -E 's/(@sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
grep -c '@sha256:' review/pinned.yaml
```

<!-- gate: output -->
```text
Pulled: localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
50
      1 quay.io/jetstack/cert-manager-acmesolver@sha256:c8c1225bb2fe...
      1 quay.io/jetstack/cert-manager-cainjector@sha256:083d0e906f8e...
      1 quay.io/jetstack/cert-manager-controller@sha256:9f4f96a33c77...
      1 quay.io/jetstack/cert-manager-startupapicheck@sha256:1c519d4afca1...
      1 quay.io/jetstack/cert-manager-webhook@sha256:055ac8e9de6a...
5
```

The render has 50 objects, the same as the first render. Each of the five
images now reads `repo:v1.21.3@sha256:...`. The chart renders the tag and the
digest together, and only the digest is used to pull. Compare the two renders
to see what pinning changed:

```sh
echo "lines that differ from the first render: $(diff review/cert-manager.yaml review/pinned.yaml | grep -c '^>')"
echo "of those, not about an image: $(diff review/cert-manager.yaml review/pinned.yaml | grep '^>' | grep -vc 'image')"
```

<!-- gate: output -->
```text
lines that differ from the first render: 5
of those, not about an image: 0
```

Pinning changed five lines, all of them image lines, and nothing else.

One limit must be stated plainly. `helm pull --verify` does not work on a
digest reference. Helm names the downloaded file after the reference, and the
provenance file records `cert-manager-v1.21.3.tgz`, so the lookup fails. The
`sed` in this command cuts the file name out of the error, because the name
contains an `@` that reads like an e-mail address.

```sh
mkdir by-digest && helm pull oci://localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 --plain-http --verify --keyring cm.gpg -d by-digest 2>&1 | grep '^Error' | sed -E 's/(named ").*(")/\1<file named after the digest reference>\2/'
```

<!-- gate: output -->
```text
Error: provenance does not contain a SHA for a file named "<file named after the digest reference>"
```

The way round it is to verify by tag once, record the digest, and from then
on use the digest only. Then check that the file pulled by digest has the
SHA-256 that the verified signature covers, and that the manifest's content
layer carries the same value:

```sh
helm pull oci://localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 --plain-http -d by-digest >/dev/null 2>&1
echo "sha256 of the file pulled by digest: $(sha256sum by-digest/*.tgz | cut -d' ' -f1)"
echo "hash the verified signature covers:  9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17"
oras manifest fetch --plain-http localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 | jq -r '.layers[] | .mediaType + " " + .digest'
```

<!-- gate: output -->
```text
sha256 of the file pulled by digest: 9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
hash the verified signature covers:  9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
application/vnd.cncf.helm.chart.provenance.v1.prov sha256:92c767331c38926678a4951a9444da3f04c8e4845aa74504072846ba1984e89c
application/vnd.cncf.helm.chart.content.v1.tar+gzip sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
```

The file's SHA-256 and the content layer both match the hash that the
tag-level check verified. The digest pull has the same bytes that the
signature covers.

Last, the deliberate action. Someone with push rights overwrites the mirror's
tag with the repacked chart from 1c. Do this only in a lab registry.

```sh
# deliberate action: push the repacked chart from 1c over the tag the mirror serves
helm push --plain-http tamper/out/cert-manager-v1.21.3.tgz oci://localhost:5001/mirror
echo "the tag now serves $(oras resolve --plain-http localhost:5001/mirror/cert-manager:v1.21.3)"
echo "images in a render from the tag:    $(helm template cert-manager oci://localhost:5001/mirror/cert-manager --version v1.21.3 --plain-http -n cert-manager --set crds.enabled=true 2>/dev/null | grep -c 'registry.invalid')  point at registry.invalid"
echo "images in a render from the digest: $(helm template cert-manager oci://localhost:5001/mirror/cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240 --plain-http -n cert-manager --set crds.enabled=true 2>/dev/null | grep -c 'registry.invalid')  point at registry.invalid"
mkdir retag-pull && helm pull oci://localhost:5001/mirror/cert-manager --version v1.21.3 --plain-http --verify --keyring cm.gpg -d retag-pull 2>&1 | grep '^Error'
```

<!-- gate: output -->
```text
Pushed: localhost:5001/mirror/cert-manager:v1.21.3
Digest: sha256:a093d5654b5a83ae3c1f6cc2980999617997c9e96333790cce790fde68651dde
the tag now serves sha256:a093d5654b5a83ae3c1f6cc2980999617997c9e96333790cce790fde68651dde
```

<!-- gate: output -->
```text
images in a render from the tag:    5  point at registry.invalid
images in a render from the digest: 0  point at registry.invalid
```

<!-- gate: output -->
```text
Error: sha256 sum does not match for cert-manager-v1.21.3.tgz: "sha256:9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17" != "sha256:64df3bf2486846929744f4dad97939143617a1695c01f650461a91b981f340a0"
```

The tag now serves a new digest. A render from the tag points all five images
at `registry.invalid`, and a render from the digest points none. A pull by tag
with `--verify` fails on the hash check, so it does not return the wrong chart
silently. A tag in a registry you can write to is a pointer that someone can
move. The digest is the review record. A digest pin also does not pick up
security updates, so repeat the review for each bump. The mirror is not a
substitute for that review.

Clean up the registry:

```sh
docker rm -f p07-01-registry
```

<!-- gate: output -->
```text
p07-01-registry
```

The lab's script also removes its scratch directory on exit. Your review
directory is yours to keep.

What this does not show. The mirror does not make the chart safe. The images
were not mirrored: they stay pinned by digest at quay.io. And nothing was
installed, so no cluster runs this chart.

**Cited, not run.** The lab did not execute the items below. Each one names
the source that this subsection relies on instead.

- **Signing a chart of your own with `helm package --sign`.** The lab checks
  other publishers' signatures only. See Helm, Provenance and Integrity:
  <https://helm.sh/docs/topics/provenance/>.
- **A mirror with TLS and authentication.** The lab registry is plain HTTP on
  loopback. See the Distribution page on deploying a registry:
  <https://distribution.github.io/distribution/about/deploying/>.
- **Copying the five images into the mirror.** Their signatures were checked
  at quay.io in 1c, and the values file pins them there. See cert-manager,
  Signature Verification:
  <https://cert-manager.io/docs/installation/code-signing/>.
- **Installing the chart.** No cluster was used. See cert-manager's Helm
  install page: <https://cert-manager.io/docs/installation/helm/>.

### 2. Create the namespace, then install the release

The chart renders a `Namespace` object, so `helm template` shows the whole app
(49 objects). `helm install` cannot use that object. Helm stores its release
record in the release namespace before it applies anything, so the namespace
must already exist, and `--create-namespace` then collides with the chart's own
`Namespace` (Helm reports `namespaces "bookstore" already exists`). Create the
namespace yourself with the Pod Security labels, and install with
`namespace.create=false`. The ResourceQuota and LimitRange are rendered either
way. Installing into a namespace that does not exist fails with
`namespaces "bookstore" not found`, for the same reason.

```sh
kubectl create namespace bookstore
kubectl label namespace bookstore \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm install bookstore examples/bookstore/helm/bookstore \
  -n bookstore --set namespace.create=false --wait
```

Every later `helm upgrade` in this chapter repeats
`--set namespace.create=false`. A value that is not passed falls back to the chart default, which is `true`,
and the upgrade would then try to create the Namespace again.

`--wait` holds the command until the normal objects are Ready and the
post-install `db-migrate` hook Job has completed, so the inspections below see
a finished migration. Without `--wait` the command returns at once and the hook
Job may still be running. Helm then prints the rendered `NOTES.txt`: what was
created, how to reach it, the CRD-toggle reminders and the demo-Secret warning.

The captured runs in sections 2 to 6 used the namespace `p07-finish-helm` on a
shared lab cluster, and a values file that points the three hostnames the chart
builds from `bookstore` at that namespace. Where your run shows `bookstore`, the
capture shows `p07-finish-helm`. Those runs came before the broker URL moved
into the `db-credentials` Secret. The third hostname was the payments-worker's
`paymentsWorker.amqpUrl`, a value the chart no longer has: the URL now names the
Service without a namespace, so the chart builds two hostnames from `bookstore`,
and the `helm get values` capture below still lists the retired value. The top
of the install output:

<!-- gate: output -->
```text
NAME: bookstore
# ...
NAMESPACE: p07-finish-helm
STATUS: deployed
REVISION: 1
```

Watch it converge:

```sh
kubectl get pods -n bookstore
```

<!-- gate: output -->
```text
NAME                               READY   STATUS    RESTARTS   AGE
catalog-65b9c66f6d-2dbhn           1/1     Running   0          4m19s
catalog-65b9c66f6d-9sg97           1/1     Running   0          4m19s
catalog-65b9c66f6d-t9v6c           1/1     Running   0          4m19s
orders-7f4d49848c-n6tzm            1/1     Running   0          4m19s
orders-7f4d49848c-rdxsm            1/1     Running   0          4m19s
payments-worker-84bdc645d5-qfrrc   1/1     Running   0          4m19s
postgres-0                         1/1     Running   0          4m18s
rabbitmq-5d4d4759f4-zb8w4          1/1     Running   0          4m19s
redis-7886bf6bbb-tnwnl             1/1     Running   0          4m19s
storefront-5d4785446f-dz5rr        1/1     Running   0          4m19s
storefront-5d4785446f-n2wzt        1/1     Running   0          4m19s
```

All eleven pods are `Running`, so admission accepted every workload under
`enforce: restricted`. Confirm the labels that did the enforcing:

```sh
kubectl get ns bookstore -o jsonpath='{.metadata.labels}' | tr ',' '\n' | grep pod-security
```

<!-- gate: output -->
```text
"pod-security.kubernetes.io/audit":"restricted"
"pod-security.kubernetes.io/enforce":"restricted"
"pod-security.kubernetes.io/warn":"restricted"}
```

The migration Job is the post-install hook. Ask for it:

```sh
kubectl get job db-migrate -n bookstore
```

<!-- gate: output -->
```text
Error from server (NotFound): jobs.batch "db-migrate" not found
```

It is gone on purpose. The Job's `helm.sh/hook-delete-policy` includes
`hook-succeeded`, so Helm deletes a hook Job once it completes and keeps only a
failed one for debugging. A missing Job after a good install is the expected
result. Its events show that it ran, and the database holds the tables it
created (`cut` only narrows the event lines):

```sh
kubectl get events -n bookstore --field-selector involvedObject.name=db-migrate | cut -c1-90
```

<!-- gate: output -->
```text
LAST SEEN   TYPE     REASON             OBJECT           MESSAGE
14s         Normal   SuccessfulCreate   job/db-migrate   Created pod: db-migrate-l9rtd
1s          Normal   Completed          job/db-migrate   Job completed
```

```sh
kubectl exec -n bookstore postgres-0 -- psql -U bookstore -d bookstore -c '\dt'
```

<!-- gate: output -->
```text
          List of relations
 Schema |  Name  | Type  |   Owner   
--------+--------+-------+-----------
 public | books  | table | bookstore
 public | orders | table | bookstore
(2 rows)
```

### 3. Inspect the release (the thing raw `kubectl` never gave us)

```sh
helm list -n bookstore
```

<!-- gate: output -->
```text
NAME        NAMESPACE       REVISION    UPDATED                                 STATUS      CHART           APP VERSION
bookstore   p07-finish-helm 1           2026-10-31 10:51:47.804924 +0500 PKT    deployed    bookstore-0.1.1 dev        
```

```sh
helm status bookstore -n bookstore | head -n 6
```

<!-- gate: output -->
```text
NAME: bookstore
LAST DEPLOYED: Sat Oct 31 10:51:47 2026
NAMESPACE: p07-finish-helm
STATUS: deployed
REVISION: 1
TEST SUITE: None
```

`helm status` goes on to print the rendered notes. `helm get manifest` returns
the exact YAML that was applied. Count its objects:

```sh
helm get manifest bookstore -n bookstore | grep -c "^kind:"
```

<!-- gate: output -->
```text
44
```

That is 44, not the 49 of `helm template`. This install left out the Namespace
(`namespace.create=false`) and the three PriorityClasses
(`priorityClasses.create=false`, because the shared lab cluster already had
them), and Helm keeps a hook Job out of the release manifest. On a fresh
cluster, where `priorityClasses.create` stays `true`, the count is 47.

`helm get values` returns only the values you supplied, not the chart defaults.
Here that is `namespace.create=false` and the lab's substitutions:

```sh
helm get values bookstore -n bookstore
```

<!-- gate: output -->
```text
USER-SUPPLIED VALUES:
catalogConfig:
  data:
    REDIS_ADDR: redis:6379
database:
  host: postgres
namespace:
  create: false
  name: p07-finish-helm
paymentsWorker:
  amqpUrl: amqp://guest:guest@rabbitmq:5672/
priorityClasses:
  create: false
```

```sh
helm history bookstore -n bookstore
```

<!-- gate: output -->
```text
REVISION    UPDATED                     STATUS      CHART           APP VERSION DESCRIPTION     
1           Sat Oct 31 10:51:47 2026    deployed    bookstore-0.1.1 dev         Install complete
```

`helm get manifest` reads the release **Secret**, not the cluster. The release
is stored in-cluster, with no Tiller, as one Secret per revision:

```sh
kubectl get secret -n bookstore -l owner=helm
```

<!-- gate: output -->
```text
NAME                              TYPE                 DATA   AGE
sh.helm.release.v1.bookstore.v1   helm.sh/release.v1   1      4m22s
```

#### Secrets in values and in the release record

The release record holds the rendered manifest and the values you supplied.
Whoever can read Secrets in that namespace can read both. The chart writes the
demo database Secret with `stringData`, so the password is in clear text in
the render. The value is the demo one that the chart ships in `values.yaml`:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore | grep "POSTGRES_PASSWORD:"
```

<!-- gate: output -->
```text
  POSTGRES_PASSWORD: "devpassword"
```

Decode the live release record and count that password in it. The count prints,
the password does not:

```sh
kubectl get secret sh.helm.release.v1.bookstore.v1 -n bookstore -o jsonpath="{.data.release}" \
  | base64 -d | base64 -d | gunzip | grep -o "devpassword" | wc -l
```

<!-- gate: output -->
```text
       2
```

It is there twice: a dry run of the install, as JSON, puts one copy in the
stored manifest and one in the chart's default values, which the record carries
too. `helm get values` prints only the values you supplied, so with the defaults
it shows no password. `--all` prints every computed value, password included.
Count the password in each:

```sh
helm get values bookstore -n bookstore --all | grep -c "POSTGRES_PASSWORD"
helm get values bookstore -n bookstore | grep -c "POSTGRES_PASSWORD"
```

<!-- gate: output -->
```text
1
```

<!-- gate: output -->
```text
0
```

Prod turns the demo Secret off:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  -f examples/bookstore/helm/bookstore/values-prod.yaml | grep -c "^kind: Secret"
```

<!-- gate: output -->
```text
0
```

`db-credentials` is gone in prod (`dbCredentials.create: false`). The KEDA
scaler's connection Secret is not rendered in any values file: the chart holds
no AMQP URL for the scaler and no default to fall back to. The one
`rabbitmq-conn` in the prod render is the TriggerAuthentication naming a Secret
that the operator creates, and the chart refuses to render KEDA without that
name (section 6):

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  -f examples/bookstore/helm/bookstore/values-prod.yaml | grep -c "name: rabbitmq-conn"
```

<!-- gate: output -->
```text
1
```

The payments-worker's `AMQP_URL` used to be a plain `guest:guest` string in
every render, prod included: the stock login of this guide's in-cluster
RabbitMQ. It is gone. The broker has no `guest` user now. Its login, and the
`AMQP_URL` that orders and payments-worker read, sit in the same
`db-credentials` Secret as the database login, and the workloads name that
Secret with `secretKeyRef`. Prod does not render the Secret, so the prod render
holds no broker URL at all. Count the stock login and any AMQP URL in it. The
captures in this part come from a second run of these render checks, made after
the change:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  -f examples/bookstore/helm/bookstore/values-prod.yaml | grep -c "guest:guest"
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  -f examples/bookstore/helm/bookstore/values-prod.yaml | grep -c "amqp://"
```

<!-- gate: output -->
```text
0
```

<!-- gate: output -->
```text
0
```

A zero count means something only if the check can find the string. The default
render is the control: it carries the demo Secret, and the URL is in it.

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore | grep -c "amqp://"
```

<!-- gate: output -->
```text
1
```

That one URL, with the demo broker password in it, is the same in-the-clear
demo value as the database password above, and it is why prod turns the demo
Secret off. The Secret that prod needs from the operator now has six keys. The
chart's README lists them.

### 4. Override values, upgrade, roll back

The chart ships per-environment value files. Preview the `dev` override against
the live release using only built-in tooling. `helm get manifest` returns
objects in Helm's apply order and `helm template` writes them in file order, so
a line diff shows large blocks as moved when nothing changed. Compare the kinds
instead. The lab's own values file went last so that it won over
`values-dev.yaml`:

```sh
S=$(mktemp -d)
helm get manifest bookstore -n bookstore > "$S/cur.yaml"
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.create=false -f examples/bookstore/helm/bookstore/values-dev.yaml > "$S/new.yaml"
diff <(grep '^kind:' "$S/cur.yaml" | sort | uniq -c) <(grep '^kind:' "$S/new.yaml" | sort | uniq -c)
rm -rf "$S"
```

<!-- gate: output -->
```text
4d3
<    1 kind: HorizontalPodAutoscaler
5a5
>    1 kind: Job
8d7
<    3 kind: PodDisruptionBudget
```

Dev drops the HPA and the three PodDisruptionBudgets. The `Job` line is only the
hook: `helm template` prints it and the live release manifest does not.

> For a semantic diff of everything else, use the **`helm-diff`** plugin
> (`helm plugin install https://github.com/databus23/helm-diff --version v3.15.15`).
> The plugin runs with your kubeconfig rights, so pin it like a chart:
>
> ```sh
> helm diff upgrade bookstore examples/bookstore/helm/bookstore -n bookstore --set namespace.create=false -f …/values-dev.yaml
> ```
>
> It compares the *live release* to the *proposed* release and reports only
> real changes. This guide did not run the plugin.

Apply it as **revision 2**, then change one value via `--set` as **revision
3** (precedence: `--set` beats `-f` beats chart defaults):

```sh
helm upgrade bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.create=false -f examples/bookstore/helm/bookstore/values-dev.yaml --wait
helm upgrade bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.create=false -f examples/bookstore/helm/bookstore/values-dev.yaml \
  --set catalog.image.tag=dev --set catalogConfig.data.LOG_LEVEL=warn --wait
```

The second upgrade printed:

<!-- gate: output -->
```text
Release "bookstore" has been upgraded. Happy Helming!
NAME: bookstore
LAST DEPLOYED: Sat Oct 31 10:57:18 2026
NAMESPACE: p07-finish-helm
STATUS: deployed
REVISION: 3
```

```sh
helm history bookstore -n bookstore
kubectl get deploy catalog -n bookstore
```

<!-- gate: output -->
```text
REVISION    UPDATED                     STATUS      CHART           APP VERSION DESCRIPTION     
1           Sat Oct 31 10:51:47 2026    superseded  bookstore-0.1.1 dev         Install complete
2           Sat Oct 31 10:56:27 2026    superseded  bookstore-0.1.1 dev         Upgrade complete
3           Sat Oct 31 10:57:18 2026    deployed    bookstore-0.1.1 dev         Upgrade complete
```

<!-- gate: output -->
```text
NAME      READY   UP-TO-DATE   AVAILABLE   AGE
catalog   1/1     1            1           5m51s
```

Three revisions, and the dev override took: catalog runs one replica. The
migration Job re-runs on **every** upgrade, because it is a
`post-install,post-upgrade` hook, and it is idempotent (`CREATE TABLE IF NOT
EXISTS`). Each run leaves a pair of events, and the Job itself is deleted again
when it succeeds. Here are the install and the two upgrades:

```sh
kubectl get events -n bookstore --field-selector involvedObject.name=db-migrate | cut -c1-90
```

<!-- gate: output -->
```text
LAST SEEN   TYPE     REASON             OBJECT           MESSAGE
105s        Normal   SuccessfulCreate   job/db-migrate   Created pod: db-migrate-l9rtd
92s         Normal   Completed          job/db-migrate   Job completed
36s         Normal   SuccessfulCreate   job/db-migrate   Created pod: db-migrate-pxb5h
23s         Normal   Completed          job/db-migrate   Job completed
11s         Normal   SuccessfulCreate   job/db-migrate   Created pod: db-migrate-6cfpg
1s          Normal   Completed          job/db-migrate   Job completed
```

An earlier attempt of this same upgrade, on a heavily loaded lab host, failed:
the hook Job passed its 120 second `activeDeadlineSeconds`, and Helm recorded
the revision as `failed`. Running the command again succeeded. The transcript
header records it. That is the case `--atomic` covers
(`--rollback-on-failure` on Helm 4, see
[7e](#7e-what-breaks-and-what-does-not)): it rolls a failed upgrade back for
you. The [Helm 4.3.3 reference](https://helm.sh/docs/helm/helm_upgrade/)
documents only the new flag name.

Roll the **whole app** back to revision 1 (the original full-scale install),
the atomic unit raw `kubectl` could not give us:

```sh
helm rollback bookstore 1 -n bookstore --wait
helm history bookstore -n bookstore
kubectl get deploy catalog -n bookstore
```

<!-- gate: output -->
```text
Rollback was a success! Happy Helming!
```

<!-- gate: output -->
```text
REVISION    UPDATED                     STATUS      CHART           APP VERSION DESCRIPTION     
1           Sat Oct 31 10:51:47 2026    superseded  bookstore-0.1.1 dev         Install complete
2           Sat Oct 31 10:56:27 2026    superseded  bookstore-0.1.1 dev         Upgrade complete
3           Sat Oct 31 10:57:18 2026    superseded  bookstore-0.1.1 dev         Upgrade complete
4           Sat Oct 31 10:57:41 2026    deployed    bookstore-0.1.1 dev         Rollback to 1   
```

<!-- gate: output -->
```text
NAME      READY   UP-TO-DATE   AVAILABLE   AGE
catalog   3/3     3            3           8m52s
```

Revision 4 is the rollback, and catalog is back to three replicas. The rollback
does not rewind history: it re-applies revision 1's stored manifest as a new
revision.

### 4a. A release stuck in pending-upgrade

**Run it with its script.** The blocks of 4a show what
[labs/07-01-teach.sh](../examples/security-lab/labs/07-01-teach.sh) runs, so do
not paste them as they stand.

Helm records the new revision as `pending-upgrade`, with the description
`Preparing upgrade`, before it applies anything (`upgrade.go`, further
reading). Only the running helm process moves that status on. If that process
is killed, nothing does, and every later `helm upgrade` is refused until the
release is repaired. A rollback does not change the dead revision. It stays
`pending-upgrade` in the history, and the release works again (14d).

The script `labs/07-01-teach.sh` reproduces this on Helm 3.22.2 and Helm
4.3.3, with one small chart, `web`, in two namespaces: `p07-01-stuck3` for
Helm 3 and `p07-01-stuck4` for Helm 4. Every kill in it is deliberate. The run
is [run
51177786104](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51177786104),
and the commands below use `$N3` for `p07-01-stuck3` and `$N4` for
`p07-01-stuck4`.

The blocks below are excerpts from that script, which downloads both Helm
releases into `./bin` and writes the chart to `charts/web` in a scratch
directory. They are not shown in full here: the script holds the chart (a
ServiceAccount, a two-replica Deployment with the baseline, and a ConfigMap
that only `flags.enabled=true` renders), the two namespaces and their
default-deny policy.

#### Reproduce it

Start an upgrade whose probe points at a closed port, so `--wait` cannot
finish. Start a second upgrade while the first is still running. Then kill
the first one with SIGKILL. A killed CI runner or an out-of-memory kill does
the same to helm (transcript step 14b). Before it goes on, the script waits
until `web-flags` exists and the new Pod is there, so that the kill lands
after the apply. Each later kill waits for its objects the same way.

```sh
# deliberate: the probe points at a closed port, so --wait cannot finish
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > upgrade3.log 2>&1 &
HPID=$!
# wait until web-flags exists and the new Pod is Running, then:
pgrep -f 'bin/helm3 upgrade' | wc -l | tr -d ' '
./bin/helm3 status web -n $N3 | grep -E '^(STATUS|REVISION|DESCRIPTION):'
# deliberate: a second upgrade while the first is still running
./bin/helm3 upgrade web charts/web -n $N3 --set note=second
echo "exit status $?"
```

<!-- gate: output -->
```text
1
STATUS: pending-upgrade
REVISION: 2
Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
exit status 1
```

The second upgrade is refused while the first one runs. Now the kill:

```sh
# deliberate: SIGKILL, what a killed CI runner or an OOM kill does to helm
kill -9 $HPID
wait $HPID 2>/dev/null
echo "exit status $?"
```

<!-- gate: output -->
```text
exit status 137
```

Exit status 137 is what a process killed by SIGKILL reports. Helm gets no
chance to clean up. The release stays `pending-upgrade`, and the next upgrade
is refused. A live upgrade looks the same from outside, which is why the
diagnosis starts with a process check.

#### Diagnose it

Before you change anything, check that no helm process is still running, on
the machine that ran the upgrade and in the CI job. Neither Helm 3 nor Helm 4
checks for a pending status in `rollback` (the further reading lists the 3.22.2
`rollback.go`), so by the source a rollback can run while a live upgrade holds
the release. The lab did not run that case. Then read what the cluster has
(transcript step 14c):

```sh
pgrep -f 'bin/helm3 upgrade' || echo 'no helm3 upgrade process is running'
./bin/helm3 list -n $N3
./bin/helm3 list -n $N3 --pending
./bin/helm3 status web -n $N3 | grep -E '^(STATUS|REVISION|DESCRIPTION):'
./bin/helm3 history web -n $N3
```

<!-- gate: output -->
```text
no helm3 upgrade process is running
```

Plain `list` hides the release in Helm 3. It shows only the header:

<!-- gate: output -->
```text
NAME    NAMESPACE   REVISION    UPDATED STATUS  CHART   APP VERSION
```

With `--pending` it shows the release:

<!-- gate: output -->
```text
NAME    NAMESPACE       REVISION    UPDATED                                 STATUS          CHART       APP VERSION
web     p07-01-stuck3   2           2026-12-22 21:46:42.982472838 +0000 UTC pending-upgrade web-0.1.0   2.68.0     
```

Revision 2 is `pending-upgrade` with the description `Preparing upgrade`.
Revision 1 is still the last `deployed` one.

<!-- gate: output -->
```text
STATUS: pending-upgrade
REVISION: 2
REVISION    UPDATED                     STATUS          CHART       APP VERSION DESCRIPTION      
1           Tue Dec 22 21:46:37 2026    deployed        web-0.1.0   2.68.0      Install complete 
2           Tue Dec 22 21:46:42 2026    pending-upgrade web-0.1.0   2.68.0      Preparing upgrade
```

The release Secrets carry the same status in a label. This listing is from
step 14e, on Helm 4. The Secrets also have a `modifiedAt` label. Do not read
it as the age of a record: in step 14c, revision 2 carries a `modifiedAt` of
21:46:41 UTC, earlier than its own `UPDATED` time of 21:46:42. Revision 2
inherited that label from revision 1: the upgrade copies the previous
revision's labels, and creating the Secret sets only `createdAt`.

```sh
kubectl get secret -n $N4 -l owner=helm -L status,version
```

<!-- gate: output -->
```text
NAME                        TYPE                 DATA   AGE   STATUS            VERSION
sh.helm.release.v1.web.v1   helm.sh/release.v1   1      15s   deployed          1
sh.helm.release.v1.web.v2   helm.sh/release.v1   1      2s    pending-upgrade   2
```

Next, the Pods and the ConfigMap:

```sh
kubectl get pods -n $N3
kubectl get configmap web-flags -n $N3
```

<!-- gate: output -->
```text
NAME                   READY   STATUS    RESTARTS   AGE
web-5564c7cb58-j7spr   1/1     Running   0          8s
web-5564c7cb58-l94t5   1/1     Running   0          8s
web-6dc8f7d6b-drgvz    0/1     Running   0          2s
NAME        DATA   AGE
web-flags   1      2s
```

The two Pods from revision 1 are Ready. The new Pod is `0/1`, because its probe
never succeeds. The ConfigMap `web-flags` exists, because revision 2 sets
`flags.enabled=true`. Fixing the values does not help while the record says
pending. The next upgrade is still refused:

```sh
# deliberate: the next upgrade, with the mistake removed, is still refused
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=8080
echo "exit status $?"
```

<!-- gate: output -->
```text
Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
exit status 1
```

#### Fix it: roll back, then upgrade

Read the history and pick the last `deployed` revision. Here it is revision 1.
Pass that number to `rollback`. Do not leave the number out. With no revision,
Helm rolls back to the one before the current revision (current minus one),
and that one need not be the last deployed one (see the `helm_rollback`
reference in the further reading). Add `--wait` so the command returns when
the Pods are ready again (transcript step 14d):

```sh
./bin/helm3 rollback web 1 -n $N3 --wait --timeout 3m
./bin/helm3 history web -n $N3
kubectl get secret -n $N3 -l owner=helm -L status,version
```

<!-- gate: output -->
```text
Rollback was a success! Happy Helming!
REVISION    UPDATED                     STATUS          CHART       APP VERSION DESCRIPTION      
1           Tue Dec 22 21:46:37 2026    superseded      web-0.1.0   2.68.0      Install complete 
2           Tue Dec 22 21:46:42 2026    pending-upgrade web-0.1.0   2.68.0      Preparing upgrade
3           Tue Dec 22 21:46:45 2026    deployed        web-0.1.0   2.68.0      Rollback to 1    
NAME                        TYPE                 DATA   AGE   STATUS            VERSION
sh.helm.release.v1.web.v1   helm.sh/release.v1   1      10s   superseded        1
sh.helm.release.v1.web.v2   helm.sh/release.v1   1      4s    pending-upgrade   2
sh.helm.release.v1.web.v3   helm.sh/release.v1   1      2s    deployed          3
```

Revision 3 is the rollback and is now `deployed`. Revision 2 stays
`pending-upgrade` in the history, because a rollback supersedes only the
`deployed` revisions. The rollback also removed `web-flags`, because revision 1
has no flags. A rollback compares the newest revision's manifest with the
target's, and removes what only the newest one has (`rollback.go`):

```sh
kubectl get pods -n $N3
kubectl get configmap web-flags -n $N3
```

<!-- gate: output -->
```text
NAME                   READY   STATUS    RESTARTS   AGE
web-5564c7cb58-j7spr   1/1     Running   0          13s
web-5564c7cb58-l94t5   1/1     Running   0          13s
Error from server (NotFound): configmaps "web-flags" not found
```

The next upgrade is no longer refused, and becomes revision 4:

```sh
./bin/helm3 upgrade web charts/web -n $N3 --set note=fixed --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
```

<!-- gate: output -->
```text
Release "web" has been upgraded. Happy Helming!
STATUS: deployed
REVISION: 4
```

#### Helm 3 and Helm 4

The same fault and the same fix work on Helm 4 (transcript step 14e). The
commands are the same. What you see differs:

| | Helm 3.22.2 | Helm 4.3.3 |
|---|---|---|
| Refused upgrade | `another operation (install/upgrade/rollback) is in progress` | Same text |
| `helm list`, no flags | Hides the pending release (14c) | Shows it (14e) |
| `helm status` | No `DESCRIPTION` line without `--show-desc` (14c) | `DESCRIPTION: Preparing upgrade` (14e) |
| Pending releases in `list` | `--pending` or `-a` | No `-a` flag; all statuses shown by default |
| Recovery | `rollback web 1 --wait`, then upgrade | Same commands, same result (14e) |
| SIGTERM | `Release web has been cancelled.` | Adds `level=WARN msg="upgrade failed" name=web error="context canceled"` (14f) |

#### Cancelled is not killed

A cancelled upgrade is a different case. Helm catches SIGINT and SIGTERM,
cancels the upgrade, and records it as `failed`. The lab ran this on both
versions, with SIGTERM in place of SIGKILL (transcript step 14f). The output
here is Helm 3's, where `v` is 3 and `ns` is `p07-01-stuck3`:

```sh
# deliberate: the same broken upgrade, to be cancelled politely
./bin/helm$v upgrade web charts/web -n $ns --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > term$v.log 2>&1 &
HPID=$!
# wait until web-flags exists and the new Pod is Running, then:
kill -TERM $HPID
wait $HPID 2>/dev/null
echo "exit status $?"
cat term$v.log
./bin/helm$v history web -n $ns | tail -n 2
```

<!-- gate: output -->
```text
exit status 1
Release web has been cancelled.
Error: UPGRADE FAILED: context canceled
4           Tue Dec 22 21:46:50 2026    deployed        web-0.1.0   2.68.0      Upgrade complete                      
5           Tue Dec 22 21:47:00 2026    failed          web-0.1.0   2.68.0      Upgrade "web" failed: context canceled
```

The next upgrade works without a rollback:

```sh
./bin/helm$v upgrade web charts/web -n $ns --set note=after-term --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
```

<!-- gate: output -->
```text
Release "web" has been upgraded. Happy Helming!
STATUS: deployed
REVISION: 6
```

But the object that the cancelled revision added is still there after that
upgrade. The current manifest has no ConfigMap, so the count from
`helm get manifest` is zero. When the latest revision is not `deployed`, Helm
compares against the last deployed one, so the next upgrade does not remove
the object (`upgrade.go`, further reading). Both versions did this. Delete it
by hand:

```sh
kubectl get configmap web-flags -n $ns
./bin/helm$v get manifest web -n $ns | grep -c 'kind: ConfigMap'
kubectl delete configmap web-flags -n $ns --ignore-not-found
```

<!-- gate: output -->
```text
NAME        DATA   AGE
web-flags   1      6s
0
configmap "web-flags" deleted from p07-01-stuck3 namespace
```

`--cleanup-on-fail` does not help here: on a cancel, Helm passes it an empty
list of created objects (`upgrade.go`, `handleContext`). Rolling back to the
last deployed revision before the next upgrade removes the object, because
rollback compares against the failed revision (`rollback.go`). The lab ran
neither.

SIGKILL cannot be caught, blocked or ignored (`signal(7)`, further reading).
A killed process cannot run its own cleanup. That includes `--atomic`
(`--rollback-on-failure` on Helm 4), which is a rollback that the helm process
runs itself after a failure. After SIGKILL it cannot run. This is an inference
from the signal rules. The lab did not test `--atomic` against a kill.

A cancelled CI job can end either way. GitHub Actions sends SIGINT to the
step's entry process ([workflow
cancellation](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-cancellation)).
For a `run` step the entry process is the shell (`bash`), not helm, so helm is
not signalled unless it is the entry process, for example when the step ends
with `exec helm upgrade ...` (same page; the lab did not run it). If the entry
process has not exited after 7.5 seconds, the runner sends SIGTERM and waits
2.5 seconds more. Then the runner kills the process tree. That page does not
name the signal for that kill. If helm is still running at that point, the
release can stay `pending-upgrade`. The lab did not run the CI path.

#### A first install that is killed

A first install has no earlier revision to return to. The lab killed one with
SIGKILL (transcript step 14g). Helm 3 only was run for this case:

```sh
# deliberate: kill the first install of a release
./bin/helm3 install first charts/web -n $N3 --set probePort=9999 --wait --timeout 10m > first.log 2>&1 &
HPID=$!
# wait until both Pods of "first" are Running, then:
kill -9 $HPID
wait $HPID 2>/dev/null
./bin/helm3 status first -n $N3 | grep -E '^(STATUS|REVISION):'
./bin/helm3 upgrade --install first charts/web -n $N3
echo "exit status $?"
./bin/helm3 rollback first -n $N3
echo "exit status $?"
```

<!-- gate: output -->
```text
STATUS: pending-install
REVISION: 1
Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
exit status 1
Error: release has no 0 version
exit status 1
```

`upgrade --install` is refused, and `rollback` has no revision to go back to.
The lab removed the release with `helm uninstall`:

```sh
./bin/helm3 uninstall first -n $N3 --wait
```

<!-- gate: output -->
```text
release "first" uninstalled
```

The lab did not check what the killed install left in the namespace. Check
that by hand before you reinstall.

#### Last resort: delete the release Secret

Deleting the release Secret removes Helm's record of the killed revision. It
does not remove the objects that revision applied. Use this only when rollback
cannot work. The label selector in the command matches every `pending-upgrade`
revision, including the old one from earlier (v2 and v7 here), so take the
number from `helm status`, which reports the newest revision (transcript step
14h):

```sh
# deliberate: stick the release again
./bin/helm3 upgrade web charts/web -n $N3 --set probePort=9999 --set flags.enabled=true --wait --timeout 10m > upgrade3.log 2>&1 &
HPID=$!
# wait until web-flags exists and the new Pod is Running, then:
kill -9 $HPID
wait $HPID 2>/dev/null
# the label alone also matches the older dead revision, so take the newest one
kubectl get secret -n $N3 -l owner=helm,name=web,status=pending-upgrade -o name
REV=$(./bin/helm3 status web -n $N3 -o json | jq .version)
PENDING=secret/sh.helm.release.v1.web.v$REV
echo "$PENDING"
# deliberate: remove Helm's record of the killed upgrade, not its objects
kubectl delete -n $N3 $PENDING
./bin/helm3 upgrade web charts/web -n $N3 --set note=after-delete --wait --timeout 3m | grep -E '^(Release|STATUS|REVISION)'
kubectl get configmap web-flags -n $N3
./bin/helm3 get manifest web -n $N3 | grep -c 'kind: ConfigMap'
# the object no release knows about has to be removed by hand
kubectl delete configmap web-flags -n $N3
```

<!-- gate: output -->
```text
secret/sh.helm.release.v1.web.v2
secret/sh.helm.release.v1.web.v7
secret/sh.helm.release.v1.web.v7
```

<!-- gate: output -->
```text
secret "sh.helm.release.v1.web.v7" deleted from p07-01-stuck3 namespace
Release "web" has been upgraded. Happy Helming!
STATUS: deployed
REVISION: 7
```

<!-- gate: output -->
```text
NAME        DATA   AGE
web-flags   1      4s
0
```

<!-- gate: output -->
```text
configmap "web-flags" deleted from p07-01-stuck3 namespace
```

The release came back at revision 7, but `web-flags` was still there. The
manifest of revision 7 has no ConfigMap, so Helm no longer tracks the object.
The rollback in the fix section removed it, because Helm still had the record
of the revision that added it. Deleting a release Secret needs RBAC rights on
Secrets in that namespace, so treat that access as access to the release
history. The lab ran this on Helm 3 only.

#### Cited, not run (4a)

The lab did not run the items below. Each one names what the text relies on.

- **`helm rollback` while an upgrade is still running.** `rollback.go` has no
  pending-status check.
- **`--atomic` or `--rollback-on-failure` with a killed process.** An
  inference from `signal(7)` and from `upgrade.go`, where the helm process
  runs that rollback itself.
- **SIGINT, and a cancelled CI job.** Helm's upgrade command catches SIGINT as
  it does SIGTERM. The CI steps come from [GitHub, workflow
  cancellation](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-cancellation).
- **`--cleanup-on-fail` on a cancelled upgrade.** `upgrade.go`,
  `handleContext`, passes an empty list of created objects.
- **A rollback after a cancelled upgrade.** `rollback.go` compares the target
  with the newest revision, here the `failed` one.
- **A release stuck in `pending-rollback`.** Helm counts it as a pending
  status, like the other two
  ([`status.go`](https://github.com/helm/helm/blob/v3.22.2/pkg/release/status.go)).
- **A kill during a `pre-upgrade` hook.** The lab killed an upgrade only while
  `--wait` was waiting on a Pod.
- **The killed first install and the Secret deletion on Helm 4.** Only Helm 3
  was run.

### 5. Prove restricted admission with a server-side dry-run

A client dry-run does not run admission. A **server** dry-run does, including
**Pod Security Admission**. This is the same proof technique Part 05 ch.02 and
Part 06 used; here it certifies the *rendered chart*:

```sh
# Throwaway namespace that ENFORCES restricted (don't reuse the release's ns):
kubectl create namespace bs-verify
kubectl label namespace bs-verify \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/enforce-version=latest \
  pod-security.kubernetes.io/warn=restricted

# Render WITHOUT the chart's own Namespace (we want to test admission into the
# labelled throwaway ns), then server dry-run into it:
S=$(mktemp -d)
helm template bookstore examples/bookstore/helm/bookstore -n bs-verify \
  --set namespace.create=false --set namespace.name=bs-verify \
  | kubectl apply --dry-run=server -n bs-verify -f - > "$S/dry.txt" 2>&1
echo "$(grep -c 'created (server dry run)' "$S/dry.txt") created, $(grep -ci warning "$S/dry.txt") warnings"
rm -rf "$S"
```

<!-- gate: output -->
```text
45 created, 0 warnings
```

No object was refused and no PodSecurity warning was printed. The lab's values
file also skipped the three PriorityClasses that its cluster already had, so it
counted 45. On a cluster without them the same render is 48 objects. On your
cluster the release of step 2 made those three PriorityClasses, so expect
`45 created, 3 warnings`: kubectl reports the three as `configured`, and warns
once for each that it has no `last-applied-configuration` annotation. None of
the three is a PodSecurity warning. Each
Deployment, StatefulSet, Job and CronJob is admitted under `enforce:
restricted` because `_helpers.tpl` renders the per-image restricted
`securityContext` from Part 05 ch.02 (Go services UID 65532 and a read-only
root FS; storefront UID 101; postgres and rabbitmq UID 999 with `fsGroup`, a
read-only root FS and emptyDir mounts for the paths they write outside the
data volume; redis UID 999 with a read-only root FS). Section 1a's schema pins
the fields that these contexts set.

Now a deliberate violation, to see the same namespace refuse a workload. A Pod
that asks for `privileged` is sent to it as a server dry run, so nothing is
created:

```sh
kubectl run bad --image=busybox -n bs-verify --dry-run=server --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"bad","image":"busybox","securityContext":{"privileged":true}}]}}' 2>&1 | head -1
```

<!-- gate: output -->
```text
Error from server (Forbidden): pods "bad" is forbidden: violates PodSecurity "restricted:latest": privileged (container "bad" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "bad" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "bad" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "bad" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "bad" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

```sh
kubectl delete namespace bs-verify         # leave the cluster as you found it
```

### 6. Toggle a CRD-backed extra, and be honest about operators

The observability/scaling extras are CRD-backed, so they default **off**.
KEDA also needs a credential. The scaler reads the queue length over AMQP, so it
needs the broker URL. The chart renders no Secret for it and carries no default.
You create the Secret in the release namespace, with the key `host`, and name it
in `keda.connectionSecretName`. Turn KEDA on without a name first. This step is
a deliberate failure:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set keda.enabled=true 2>&1 | head -n 1
```

<!-- gate: output -->
```text
Error: execution error at (bookstore/templates/83-keda-scaledobject.yaml:19:19): keda.enabled=true needs keda.connectionSecretName: the name of an existing Secret, created by the operator, whose key `host` holds the RabbitMQ AMQP URL. The chart renders no connection Secret and carries no default credential.
```

The render stops at `required` in `templates/83-keda-scaledobject.yaml`, and the
message names the value and says what to create. `values-prod.yaml` enables KEDA
and names `rabbitmq-conn`, so a production render that lost that name would stop
the same way, not fall back to a stock login.

Create the Secret. The value below is a throwaway that `openssl` generates and
nothing prints. It is enough for a render and a dry run. A scaler that connects
needs a broker login that can read the queue. The broker has no `guest` user,
and the login that orders and payments-worker share is not one to hand to a
scaler.
[06.04](../06-production-readiness/04-autoscaling.md) creates a `keda-scaler`
user with read on the `orders` queue and nothing else. Pipe the value in, so it
never sits on a command line:

```sh
AMQP_URL="amqp://demo:$(openssl rand -hex 12)@rabbitmq:5672/"
printf "%s" "$AMQP_URL" | kubectl create secret generic rabbitmq-conn \
  -n bookstore --from-file=host=/dev/stdin
kubectl get secret rabbitmq-conn -n bookstore
```

<!-- gate: output -->
```text
secret/rabbitmq-conn created
# ...
NAME            TYPE     DATA   AGE
rabbitmq-conn   Opaque   1      0s
```

Name it, turn the ServiceMonitor on too, and render:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set serviceMonitor.enabled=true --set keda.enabled=true \
  --set keda.connectionSecretName=rabbitmq-conn \
  | kubectl apply --dry-run=client -f - 2>&1 | grep -E 'ScaledObject|TriggerAuth|ServiceMonitor' | tail
```

If KEDA and the Prometheus Operator are **not** installed you see this, and the
lab cluster has neither:

<!-- gate: output -->
```text
resource mapping not found for name: "payments-worker" namespace: "p07-finish-helm" from "STDIN": no matches for kind "ScaledObject" in version "keda.sh/v1alpha1"
resource mapping not found for name: "catalog" namespace: "p07-finish-helm" from "STDIN": no matches for kind "ServiceMonitor" in version "monitoring.coreos.com/v1"
resource mapping not found for name: "payments-worker" namespace: "p07-finish-helm" from "STDIN": no matches for kind "ServiceMonitor" in version "monitoring.coreos.com/v1"
resource mapping not found for name: "rabbitmq-trigger-auth" namespace: "p07-finish-helm" from "STDIN": no matches for kind "TriggerAuthentication" in version "keda.sh/v1alpha1"
```

That is **expected and correct**, identical to the intrinsic behaviour the raw
manifests
([`83-keda-scaledobject.yaml`](../examples/bookstore/raw-manifests/83-keda-scaledobject.yaml),
`80-`, `51-`, `70-`, `18-`) already documented: the *templated object is
schema-correct*, but the **CRD must exist first**.

The object count stays honest about the Secret. The default render is 49 and
did not move. KEDA on adds the TriggerAuthentication and the ScaledObject, so
51. The chart used to add a third object here, the Secret, and no longer does.
The prod render is 53: the 49, less the database Secret that prod turns off,
plus the two ServiceMonitors, the PrometheusRule and the two KEDA objects:

```sh
helm template bookstore examples/bookstore/helm/bookstore -n bookstore | grep -c "^kind:"
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set keda.enabled=true --set keda.connectionSecretName=rabbitmq-conn | grep -c "^kind:"
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  -f examples/bookstore/helm/bookstore/values-prod.yaml | grep -c "^kind:"
```

<!-- gate: output -->
```text
49
# ...
51
# ...
53
```

The three Kustomize overlays are unaffected: none of them lists the `keda`
component. Install the operator with **Helm** (never a
`releases/latest/download/<PINNED-FILE>.yaml` URL, which 404s when a new
release ships), then the same toggle applies cleanly. This guide installs the
KEDA chart from its HTTP repository, so it pins the tarball by the SHA-256 in
the repository index. Create and label the namespace first, as section 2 does
for `bookstore`, so the install does not leave it unlabelled. The `restricted`
label is what the render check in [ch.05](05-progressive-delivery.md) uses for
the other third-party charts, and the three KEDA Deployments set the
restricted fields in their render. The lab did not run these steps, because
they install an operator and its CRDs on a shared cluster. They are cited from
the KEDA chart's repository index, not captured:

```sh
kubectl create namespace keda
kubectl label namespace keda pod-security.kubernetes.io/enforce=restricted
curl -fsSLO https://kedacore.github.io/charts/keda-2.21.0.tgz
echo "a7da56bf41a33dad9d2fc82a6fdecee552fff947d80bf1e1dbcf4db0f9e26dee  keda-2.21.0.tgz" | shasum -a 256 -c -
helm install keda ./keda-2.21.0.tgz -n keda --wait
helm upgrade bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.create=false --set keda.enabled=true \
  --set keda.connectionSecretName=rabbitmq-conn --wait
kubectl get scaledobject,hpa -n bookstore     # KEDA created the managed HPA
```

The same pattern holds for `serviceMonitor.enabled`/`prometheusRule.enabled`
(needs `kube-prometheus-stack`, and the `release` label must match its
selector, defaulted correctly), `gateway.enabled` (Gateway API CRDs + a
controller; mutually exclusive with `ingress.enabled`: the chart **fails the
render** if both are set), `kyverno.enabled` (Kyverno; the policy is
deliberately **Audit**, never Enforce; Enforce would reject the guide's own
`:dev` images), and `snapshot.enabled` (the external-snapshotter CRDs + a
snapshot-capable CSI driver). The chart README tabulates every toggle and its
prerequisite.

**Check your work.** From the repository root, `make lab-check CH=07.01` tells
you which points of this lab are done and which are not yet. It reads steps 2
to 4, so run it before the clean-up below, which removes the release and the
cluster.

Clean up:

```sh
helm uninstall bookstore -n bookstore
# PriorityClasses + the (opt-in) StorageClass survive — annotated
# helm.sh/resource-policy: keep — so a parallel release/workload still
# referencing them is not broken.
#
# The namespace stays, because you created it. So does the postgres PVC
# `data-postgres-0`: a StatefulSet's volume claims are not release objects, so
# Helm does not delete them. Delete the namespace yourself when the data is
# no longer needed.
kind delete cluster --name bookstore
```

### 7. Helm 4 beside Helm 3

**Run it with its script.** The blocks of 7 to 7e show what
[labs/07-01-helm4.sh](../examples/security-lab/labs/07-01-helm4.sh) runs, so do
not paste them as they stand.

The latest Helm 4 release is v4.3.3, published 2026-12-06, together with
Helm 3.22.2. Both are security releases for seven advisories, and the lab runs
them, not the releases before them
([security release post](https://helm.sh/blog/security-release-v4.3.3-v3.22.2);
the box in 0 lists what they fix). Helm 3 gets security fixes only until
February 10, 2027 ([Helm 3 end of life](https://helm.sh/blog/helm-v3-end-of-life)). Helm 4 is
"expected to be compatible with the majority of existing Helm 3 charts,
releases, and workflows", but it is "a major version with backward
incompatible changes including to the flags and output of the Helm CLI and
to the SDK" ([Helm 4.0.0](https://github.com/helm/helm/releases/tag/v4.0.0)).
Subsections 7 to 7e run both versions on one kind cluster, with one small
chart, and show which parts change. They also add a library chart, chart
tests, helm-unittest and `ct`, the tools that keep a chart honest in CI.

The third script is
[`labs/07-01-helm4.sh`](../examples/security-lab/labs/07-01-helm4.sh). Run
it from any directory. It is tier A: it needs a kind cluster that you own,
with that cluster as the current `kubectl` context, and it refuses any other
context or a remote Docker engine. The clean-up above deleted the Bookstore
cluster, so create a new one from the config that
[00.07](../00-foundations/07-local-cluster-setup.md) uses,
`examples/security-lab/kind/cluster-restricted-default.yaml`, which makes
`restricted` the default for Pod Security. The script creates two
namespaces, `p07-01-hello` and `p07-01-ct`, labels both `restricted`, puts a
default-deny ingress NetworkPolicy in each, and removes them at the end. If
either namespace already exists, it stops with exit status 2 before it changes
anything, because it would delete a namespace that is not its own.

It downloads four tools at pinned releases. Each download is accepted only
when its SHA-256 matches both the pin and the release's published checksum:
Helm v3.22.2, Helm v4.3.3, helm-unittest 1.3.0 and chart-testing (ct)
v3.15.0. Each Helm is called by its own path, `./bin/helm3` and
`./bin/helm4`, so nothing depends on which `helm` is installed. ct is the
exception. It runs the first `helm` on its `PATH`, and the script puts Helm 4
there.

The charts are written by the script, and the one image is agnhost 2.68.0,
pinned by digest. The manifests are long, so this part shows output and
fragments, and the script holds every manifest. The Deployment carries the
whole baseline: the Pod and container `securityContext` come from the
`baseline` library chart of 7a, it runs as its own ServiceAccount with no
mounted token, `/tmp` is an `emptyDir`, the resources are set, and the image
is a digest. The chart test Pod of 7b has the same `securityContext`, the
same ServiceAccount, no token, resources and a digest. It needs no `/tmp`,
because it writes no file.

The recorded run used a GitHub-hosted runner, not the lab host, because the
lab host is retired. The runner had Ubuntu 26.04.1 LTS, kernel
7.0.0-1024-azure, 4 vCPU, about 16 GiB of memory and Docker 29.4.2. The
cluster was one kind v0.33.0 node on Kubernetes v1.37.0. The runner job
succeeded, and the transcript shows every step passing except the ones marked
as deliberate failures. The script runs with `set +e`, so "exit 0" would prove
nothing by itself. The run is
[run 50330795213](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50330795213),
and its output is transcript steps 13a to 13i. The harness ran the script
from a temporary commit of the same branch.

Step 13a checks the tools and the namespaces. The script sets `$NS` to
`p07-01-hello` and `$CTNS` to `p07-01-ct`.

<!-- gate: output -->
```text
sha256 ok: helm-v3.22.2-linux-amd64.tar.gz  ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
sha256 ok: helm-v4.3.3-linux-amd64.tar.gz  6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656
sha256 ok: unittest.tgz  086174ce86e866266a70d1144764a8eac7dc04b9825141df09df0900773b040a
sha256 ok: ct.tgz  467561730f25fe09d5e6cd09a3e1f6aa759871c657a57602947c716d9be2c583
```

```sh
./bin/helm3 version --short
./bin/helm4 version --short
./bin/ct version 2>&1 | head -n 1
helm version --short   # the helm that ct finds on its PATH
kubectl version -o json | jq -r '"kubectl " + .clientVersion.gitVersion + ", Kubernetes " + .serverVersion.gitVersion'
kubectl config current-context | sed 's/^kind-.*/a kind- context/'
```

<!-- gate: output -->
```text
v3.22.2+g408a021
v4.3.3+gcd79a89
Version:     v3.15.0
v4.3.3+gcd79a89
kubectl v1.37.2, Kubernetes v1.37.0
a kind- context
```

The helm that ct finds is the fourth line of that output, Helm 4.3.3.

```sh
kubectl get namespace $NS $CTNS -L pod-security.kubernetes.io/enforce
kubectl get networkpolicy -n $NS
```

<!-- gate: output -->
```text
NAME           STATUS   AGE   ENFORCE
p07-01-hello   Active   0s    restricted
p07-01-ct      Active   0s    restricted
NAME                   POD-SELECTOR   AGE
default-deny-ingress   <none>         0s
```

#### What failed first

Earlier runs of the script, all on runners, found these. The script now
handles each one.

- The chart's `.helmignore` first listed `tests/`, which also hid
  `templates/tests/`. `helm install` then printed `TEST SUITE: None`. The
  entry is now `/tests/`, so it matches only the unit tests at the chart root.
- The first chart test failed, and the log of that failure was not
  captured. The runs show only `Phase: Failed` and the Helm error. The most
  likely cause is that the Pod ran before the NetworkPolicy allow for it was
  programmed. 02.06 waits for the same thing. The Helm docs also warn that a
  test straight after an install can fail falsely while Pods become active.
  The test now tries six times, and with that change it passed in every run
  that followed. That is an inference from the retries, not a measurement.
- An upgrade with no flags kept the old `--set`, so a repair needs
  `--reset-values` (7b, 7e).
- The helm-unittest platform archive names an install hook it does not
  contain (7c).
- `ct` needs a git repository with a remote, and it needs its YAML and
  `Chart.yaml` schema checks switched off here, because they need `yamale`
  and `yamllint` (7d).

Step 13h measures the footprint at the end of the run. The node container
used 609.5 MiB, and the namespace held four Pods. The memory pressure
averages read 0.00. Seven earlier runs read between 600 and 626 MiB for the
node. The lab was not run on a reader-sized host, so this is a runner recording
and not a promise about your machine.

```sh
kubectl get pods -n $NS -o json | jq -r '.items | length | "pods in the lab namespace: \(.)"'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' $(docker ps --filter label=io.x-k8s.kind.role --format '{{.Names}}')
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
```

<!-- gate: output -->
```text
pods in the lab namespace: 4
bookstore-control-plane: 609.5MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=424
full avg10=0.00 avg60=0.00 avg300=0.00 total=7
```

### 7a. A library chart consumed by an application chart

A `type: library` chart ships named templates and no objects, so Helm
refuses to install it. The lab's `baseline` chart is one. It holds the labels,
the restricted `securityContext` and a readiness probe, written once. An
application chart takes it through `dependencies:` with a `file://`
repository. `helm dependency update` copies the library into `charts/` and
writes a `Chart.lock` that records its version and digest. The concept is in
[Application vs library charts](#how-it-works-under-the-hood). This
subsection shows it run and does not repeat it.

This is the shape of the two `securityContext` templates in the library,
and the line in the Deployment that uses one:

```text
{{- define "baseline.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
seccompProfile:
  type: RuntimeDefault
{{- end }}
{{- define "baseline.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}
```

```text
      securityContext:
        {{- include "baseline.podSecurityContext" . | nindent 8 }}
```

Step 13b runs the refusal and the vendoring, then compares the two renders.

```sh
grep -E '^(name|type):' charts/baseline/Chart.yaml
./bin/helm4 install nope charts/baseline -n $NS
```

<!-- gate: output -->
```text
name: baseline
type: library
Error: INSTALLATION FAILED: library charts are not installable
```

```sh
./bin/helm4 dependency update charts/hello
grep -v '^generated:' charts/hello/Chart.lock
```

<!-- gate: output -->
```text
Saving 1 charts
Deleting outdated charts
dependencies:
- name: baseline
  repository: file://../baseline
  version: 0.1.0
digest: sha256:0955ee52efeb9ed089f1e80a11e9893495fc240b6e4068cafbfc538c82c721c4
```

```sh
./bin/helm4 lint charts/hello
./bin/helm3 template hello charts/hello -n $NS > render3.yaml
./bin/helm4 template hello charts/hello -n $NS > render4.yaml
cmp render3.yaml render4.yaml
diff render3.yaml render4.yaml | grep -c '^>'
diff -B render3.yaml render4.yaml && echo "the same $(grep -c '^kind:' render4.yaml) objects, apart from empty lines"
```

<!-- gate: output -->
```text
==> Linting charts/hello
[INFO] Chart.yaml: icon is recommended

1 chart(s) linted, 0 chart(s) failed
render3.yaml render4.yaml differ: byte 489, line 20
4
the same 5 objects, apart from empty lines
```

The two renders differ in four lines, and the difference is empty lines.
Helm 4.3.3 leaves an empty line between rendered documents (four empty
lines for five documents), and Helm 3.22.2 does not. The lab observed this,
and no Helm page documents it. It matters for a CI step that compares renders
byte for byte and for snapshot files. Compare with `diff -B`, which ignores
empty lines, and check the difference on your own charts before you rely on a
byte comparison.

Aliases, `global` values and an umbrella chart stay conceptual here. This
subsection does not run them.

### 7b. Chart tests: a pass and a fail

A chart test is a Pod under `templates/tests/` with the annotation
`helm.sh/hook: test`. `helm test RELEASE` runs it, and the container's exit
code decides the result
([Helm chart tests](https://helm.sh/docs/topics/chart_tests/)). The test in
this chart is a Pod with the same baseline as the app. It connects to the
Service by name and tries six times. Each failed attempt prints a
`TIMEOUT` line, from agnhost's `connect` command.

```text
  annotations:
    "helm.sh/hook": test
    "helm.sh/hook-delete-policy": before-hook-creation
```

```text
      args:
        - |
          for i in 1 2 3 4 5 6; do
            /agnhost connect {{ .Release.Name }}:{{ .Values.service.port }} --timeout=3s && exit 0
            sleep 2
          done
          exit 1
```

`helm install --wait` waits for the Pods to become Ready. It does not run
the test, so a release can pass `--wait` and still fail its test. The
sequence below runs the passing test, then a deliberate failure, then the
repair.

```sh
./bin/helm4 install hello charts/hello -n $NS --wait --timeout 3m | grep -E '^(STATUS|TEST SUITE)'
./bin/helm4 test hello -n $NS | grep -E '^(STATUS|TEST SUITE|Phase)'
```

<!-- gate: output -->
```text
STATUS: deployed
STATUS: deployed
TEST SUITE:     hello-test-connection
Phase:          Succeeded
```

The next upgrade is the **deliberate action**. It sends the Service's
traffic to port 9090, where nothing listens. The Pod stays Running and Ready,
so `--wait` still passes.

```sh
./bin/helm4 upgrade hello charts/hello -n $NS --wait --timeout 3m --set service.targetPort=9090 | grep -E '^(STATUS|REVISION)'
kubectl get pods -n $NS -l app.kubernetes.io/name=hello
kubectl get endpointslices -n $NS -l kubernetes.io/service-name=hello -o jsonpath='the Service now sends to port {.items[0].ports[0].port}{"\n"}'
./bin/helm4 test hello -n $NS --logs 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|REVISION|DESCRIPTION|Last Started|Last Completed)'
echo "helm test exit status: ${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 2
NAME                     READY   STATUS    RESTARTS   AGE
hello-755f444757-p6pwf   1/1     Running   0          10s
the Service now sends to port 9090
STATUS: deployed
TEST SUITE:     hello-test-connection
Phase:          Failed

POD LOGS: hello-test-connection (connect)
TIMEOUT
TIMEOUT
TIMEOUT
TIMEOUT
TIMEOUT
TIMEOUT

Error: resource Pod/p07-01-hello/hello-test-connection not ready. status: Failed, message: pod hello-test-connection failed
helm test exit status: 1
```

The repair uses `--reset-values`. An upgrade without `--set` keeps the last
`--set` (7e), so the bad port would stay. `--reset-values` returns the
release to the chart's values.

```sh
./bin/helm4 upgrade hello charts/hello -n $NS --wait --timeout 3m --reset-values | grep -E '^(STATUS|REVISION)'
./bin/helm4 test hello -n $NS | grep -E '^(STATUS|TEST SUITE|Phase)'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 3
STATUS: deployed
TEST SUITE:     hello-test-connection
Phase:          Succeeded
```

Read the failure by its word. `TIMEOUT` means the client waited and nothing
answered. `REFUSED` is what the command prints when something answers and
says no, and this lab did not produce it. Here the namespace has a
default-deny ingress policy, and the chart's own policy allows only port
8080. A packet to port 9090 is dropped, so the client times out instead of
getting a reset. The recording shows the `TIMEOUT` lines. It did not capture
the drop itself, so the policy is a reading of the chart and not a
measurement. A pass from `helm install --wait` says nothing about the
Service's port. Only the test found it.

### 7c. helm-unittest

helm-unittest runs YAML suites against the chart's render, with no cluster. A
suite lives in the chart's `tests/` directory as a `*_test.yaml` file, and
`helm unittest <chart-dir>` runs it
([helm-unittest](https://github.com/helm-unittest/helm-unittest)). A test
sets values, renders a template and asserts on a path, with assertions such
as `equal`, `isKind`, `matchRegex`, `failedTemplate` and `not`. The
[assertion docs](https://github.com/helm-unittest/helm-unittest/blob/main/DOCUMENT.md)
list them. The chart's suite has five tests: the restricted fields of the
Deployment, the digest pin, the labels from the library, and two negative
cases. A suite that only passes shows little, so the negative cases prove the
chart refuses what it should. This is a fragment of the suite:

```yaml
tests:
  - it: pins the image by digest
    asserts:
      - matchRegex:
          path: "spec.template.spec.containers[0].image"
          pattern: '@sha256:[a-f0-9]{64}$'
  - it: refuses a tag where a digest belongs
    set: {image.digest: latest}
    asserts:
      - failedTemplate: {errorPattern: digest}
  - it: refuses zero replicas
    set: {replicaCount: 0}
    asserts:
      - failedTemplate: {errorPattern: replicaCount}
```

The last two tests are the by-hand schema refusals of
[1a](#1a-values-the-schema-refuses), written as assertions that run in CI.

The lab installs the plugin from the unpacked directory, as a Helm 4 plugin.
Helm 4 records a local directory as a `local dev` install and skips the
provenance check. The upstream README documents three routes: the git
repository, which on Helm 4 needs `--verify=false` because GPG verification
through webhooks is not supported there; an OCI download; and an HTTP
download of the release archive. For the last two the README says that on
Helm 4 the archive download can be GPG-verified once `public-key.asc` is
imported into the gpg keyring, and it gives the import commands
([helm-unittest](https://github.com/helm-unittest/helm-unittest)). The lab ran
none of the three. It used the platform archive, whose SHA-256 was checked
first (13a), because that archive's own `plugin.yaml` uses the older format
and names an install hook, `install-binary.sh`, that the archive does not
contain. So the lab writes a Helm 4 `cli/v1` manifest that points at the
archive's binary. A guide that teaches provenance should install the plugin by
a verified route in CI: use the OCI or HTTP route with the key imported.

Step 13f installs the plugin, then runs the suite.

```sh
cat unittest/plugin.yaml
./bin/helm4 plugin install unittest
./bin/helm4 plugin list
```

<!-- gate: output -->
```text
apiVersion: v1
type: cli/v1
name: unittest
version: 1.3.0
runtime: subprocess
runtimeConfig:
  platformCommand:
    - command: ${HELM_PLUGIN_DIR}/untt-linux-amd64
Installing plugin from local directory (development mode)
Installed plugin: unittest
NAME        VERSION TYPE            APIVERSION  PROVENANCE  SOURCE 
annotate    0.1.0   postrenderer/v1 v1          local dev   unknown
unittest    1.3.0   cli/v1          v1          local dev   unknown
```

The `annotate` row comes from the plugin that 7e installs. In the script it
is installed before this step.

```sh
./bin/helm4 unittest charts/hello
```

<!-- gate: output -->
```text
### Chart [ hello ] charts/hello

 PASS  the Deployment keeps the baseline    charts/hello/tests/deployment_test.yaml

Charts:      1 passed, 1 total
Test Suites: 1 passed, 1 total
Tests:       5 passed, 5 total
Snapshot:    0 passed, 0 total
Time:        5.996241ms
```

The **deliberate failure** is a second suite that expects two replicas from
a chart that renders one. The suite fails and the command exits 1, so a CI
job that runs it stops.

```sh
./bin/helm4 unittest -f 'tests/zz_deliberate_test.yaml' charts/hello
echo "exit status: $?"
```

<!-- gate: output -->
```text
### Chart [ hello ] charts/hello

 FAIL  deliberate failure   charts/hello/tests/zz_deliberate_test.yaml
    - expects two replicas

        - asserts[0] `equal` fail
            Template:   hello/templates/deployment.yaml
            DocumentIndex:  0
            ValuesIndex:    0
            Path:   spec.replicas
            Expected to equal:
                2
            Actual:
                1
# ...
Charts:      1 failed, 0 passed, 1 total
Test Suites: 1 failed, 0 passed, 1 total
Tests:       1 failed, 0 passed, 1 total
Snapshot:    0 passed, 0 total
# ...
Error: plugin "unittest" exited with error
exit status: 1
```

### 7d. ct: the version check, lint and install

chart-testing (`ct`) runs two checks on the charts that changed. `ct lint`
checks that the chart version went up against the target branch, which
defaults to `main`, and runs `helm lint`. `ct install` installs each chart
into a namespace you name, runs its chart tests and uninstalls it
([ct lint](https://github.com/helm/chart-testing/blob/main/doc/ct_lint.md)).
Because it compares with a branch, `ct` needs a git repository. The script
makes a scratch one, with the chart committed on `main` and a change on a
second branch, and gives it a remote that points at itself.

The lab's `ct.yaml` is below. `ct` can also validate `Chart.yaml` against a
schema and lint the YAML, but those checks need `yamale` and `yamllint`,
which the lab does not install, so they are off. All three are on by default
([ct lint](https://github.com/helm/chart-testing/blob/main/doc/ct_lint.md)),
so do not copy those lines into a CI configuration.

```yaml
chart-dirs: [charts]
target-branch: main
validate-chart-schema: false
validate-yaml: false
validate-maintainers: false
check-version-increment: true
```

`ct` calls the first `helm` on its `PATH`. The script puts Helm 4.3.3 first,
and step 13a printed that first `helm` as 4.3.3. The lab did not print the
command line that `ct` ran, so that `ct` drove Helm 4 is a reading of the
`PATH`, not a recording. The ct v3.15.0 release notes do not claim
Helm 4 support. They list a bump of the Helm 3 library and a fix for
`--release-name`
([ct notes](https://github.com/helm/chart-testing/releases/tag/v3.15.0)).
The run worked, but the notes do not back it, so pin `ct` and check it
against Helm 4 each time you upgrade either tool.

Step 13g runs the version check first with the chart changed and its version
not, which is the **deliberate failure**. Then it bumps the version to 0.1.1,
and runs lint and the install.

```sh
(cd ctrepo && ../bin/ct lint --config ct.yaml 2>&1 | grep -v '^$' | tail -n 8)
```

<!-- gate: output -->
```text
Checking chart "hello => (version: \"0.1.0\", path: \"charts/hello\")" for a version bump...
Old chart version: 0.1.0
New chart version: 0.1.0
------------------------------------------------------------------------------------------------------------------------
 ✖︎ hello => (version: "0.1.0", path: "charts/hello") > chart version not ok. Needs a version bump! 
------------------------------------------------------------------------------------------------------------------------
Error: failed linting charts: failed processing charts
failed linting charts: failed processing charts
```

After the bump, the same command passes.

<!-- gate: output -->
```text
Chart version ok.
==> Linting charts/hello
[INFO] Chart.yaml: icon is recommended
1 chart(s) linted, 0 chart(s) failed
------------------------------------------------------------------------------------------------------------------------
 ✔︎ hello => (version: "0.1.1", path: "charts/hello")
------------------------------------------------------------------------------------------------------------------------
All charts linted successfully
```

```sh
(cd ctrepo && ../bin/ct install --config ct.yaml --charts charts/hello --namespace $CTNS --helm-extra-args '--timeout 3m' 2>&1 | grep -E '^(Installing|TEST SUITE|Phase|release |All charts)| ✔')
```

<!-- gate: output -->
```text
Installing charts...
Installing chart "hello => (version: \"0.1.1\", path: \"charts/hello\")"...
TEST SUITE:     hello-23tqpo62yu-test-connection
Phase:          Succeeded
release "hello-23tqpo62yu" uninstalled
 ✔︎ hello => (version: "0.1.1", path: "charts/hello")
All charts installed successfully
```

The release name ends in a suffix that changes on every run. The install
runs the chart test from 7b, so a broken Service fails the job.

In CI, a job runs the same two commands against the pull request. The
workflow around them is not run in the lab. It needs a runner with `ct` and
Helm on the `PATH`, a kind cluster for the second command, and a checkout
with enough history for `ct` to compare with the target branch. Treat it as
cited, not run (see the end of 7e).

```sh
ct lint --config ct.yaml
ct install --config ct.yaml --charts charts/hello --namespace $CTNS
```

### 7e. What breaks and what does not

Most items below are changes that the lab ran, and each one is labelled with
its step. The flag renames other than `--atomic` are cited.

**Post-renderers are plugins on Helm 4.** Helm 3 runs a post-renderer script
directly. Helm 4 takes the name of a post-renderer plugin
([Helm overview](https://helm.sh/docs/overview/)). Step 13e runs the same
script on both versions. The script adds one annotation to the Deployment:

```sh
#!/bin/sh
# Reads the rendered manifests on stdin, adds one annotation to the Deployment, writes them to stdout.
awk '/^kind: Deployment$/ {d=1} d && /^metadata:$/ {print; print "  annotations:"; print "    p07-01/post-rendered: \"shell script\""; d=0; next} {print}'
```

```sh
./bin/helm3 template hello charts/hello -n $NS --post-renderer ./postrender.sh | grep -B1 'post-rendered'
```

<!-- gate: output -->
```text
  annotations:
    p07-01/post-rendered: "shell script"
```

The next command is the **deliberate failure**: the same flag and the same
script on Helm 4.

```sh
./bin/helm4 template hello charts/hello -n $NS --post-renderer ./postrender.sh
echo "exit status: $?"
```

<!-- gate: output -->
```text
Error: invalid argument "./postrender.sh" for "--post-renderer" flag: plugin: {Name:./postrender.sh Type:postrenderer/v1} not found
exit status: 1
```

The fix is a plugin: a directory with a Helm 4 `plugin.yaml` and the script.
The lab's `annotate` plugin declares `apiVersion: v1` and
`type: postrenderer/v1`, and its script is the one above with the word
"plugin" in the annotation. From Helm 4 every plugin carries an
`apiVersion`, and legacy Helm 3 plugins still work until Helm 5
([plugin overview](https://helm.sh/docs/plugins/overview)). A plugin
installed from a local directory is a `local dev` install, which skips the
provenance check
([post-renderer plugin tutorial](https://helm.sh/docs/plugins/developer/tutorial-postrenderer-plugin)).
A plugin installed from a tarball is verified by default, so a local
directory is the weaker check
([`helm plugin install`](https://helm.sh/docs/helm/helm_plugin_install)).

```sh
cat plugin-src/annotate/plugin.yaml
./bin/helm4 plugin install plugin-src/annotate
./bin/helm4 plugin list
./bin/helm4 template hello charts/hello -n $NS --post-renderer annotate | grep -B1 'post-rendered'
```

<!-- gate: output -->
```text
apiVersion: v1
type: postrenderer/v1
name: annotate
version: 0.1.0
runtime: subprocess
runtimeConfig:
  platformCommand:
    - command: ${HELM_PLUGIN_DIR}/annotate.sh
Installing plugin from local directory (development mode)
Installed plugin: annotate
NAME        VERSION TYPE            APIVERSION  PROVENANCE  SOURCE 
annotate    0.1.0   postrenderer/v1 v1          local dev   unknown
  annotations:
    p07-01/post-rendered: "plugin"
```

**A Helm 4 plugin breaks Helm 3's start-up.** The plugin now sits in the
plugin directory under `HELM_DATA_HOME`, which the script sets for both
Helm versions. Helm 3 still ran, but it printed an error before its version
line. The `sed` replaces the script's scratch directory, held in `$work`,
with `WORK`.

```sh
./bin/helm3 version --short 2>&1 | sed "s|$work|WORK|g"
```

<!-- gate: output -->
```text
failed to load plugins: failed to load plugin at "WORK/h-data/plugins/annotate/plugin.yaml": error unmarshaling JSON: while decoding JSON: json: unknown field "apiVersion"
v3.22.2+g408a021
```

If one CI image carries both versions, give each its own `HELM_DATA_HOME`.
The lab did not test a split. That advice follows from the error above.

**New installs use server-side apply, and upgrades keep their method.** Step
13d installs `legacy` with Helm 3 and upgrades it with Helm 4. The `hello`
release was installed by Helm 4. Then it compares the field managers
([Helm overview](https://helm.sh/docs/overview/)).

```sh
./bin/helm3 install legacy charts/hello -n $NS --wait --timeout 3m | grep -E '^(STATUS|REVISION)'
./bin/helm4 upgrade legacy charts/hello -n $NS --wait --timeout 3m --set replicaCount=2 | grep -E '^(STATUS|REVISION)'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 1
STATUS: deployed
REVISION: 2
```

The loop reads the field managers on both releases.

```sh
for r in hello legacy; do
  kubectl get deployment $r -n $NS --show-managed-fields -o json | jq -r --arg r "$r" '.metadata.managedFields[] | select(.manager | test("helm|kubectl")) | $r + ": manager=" + .manager + " operation=" + .operation'
done
```

<!-- gate: output -->
```text
hello: manager=helm operation=Apply
legacy: manager=helm operation=Update
```

The Helm 4 upgrade kept client-side apply, so `legacy` still reads `Update`.
An upgrade with `--server-side=true` switches it to `Apply`.

```sh
./bin/helm4 upgrade legacy charts/hello -n $NS --wait --timeout 3m --server-side=true 2>&1 | grep -E '^(STATUS|REVISION|Error)'
kubectl get deployment legacy -n $NS --show-managed-fields -o json | jq -r '.metadata.managedFields[] | select(.manager | test("helm|kubectl")) | "legacy: manager=" + .manager + " operation=" + .operation'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 3
legacy: manager=helm operation=Apply
```

[00.06](../00-foundations/06-declarative-api-model.md#server-side-apply-run)
teaches field managers, conflicts and `--force-conflicts`, and this chapter
does not repeat them. The Helm facts are these. `helm upgrade --server-side`
takes `true`, `false` or `auto`, and `auto`, the default, follows the previous
release's method
([helm upgrade reference](https://helm.sh/docs/helm/helm_upgrade/)).
`--force-conflicts` makes Helm force changes against a conflict
([helm install reference](https://helm.sh/docs/helm/helm_install)). The lab
did not create a conflict, so it recorded only the apply method and the
manager. A plain `kubectl get` hides these fields, and the loop above adds
`--show-managed-fields` to show them.

**Two flag names change.** Step 13d runs the old `--atomic` name, then the
new one, and lists the releases with Helm 3 first.

```sh
./bin/helm3 list -n $NS
./bin/helm4 upgrade hello charts/hello -n $NS --atomic --timeout 3m 2>&1 | grep -E '^(Flag|STATUS)'
./bin/helm4 upgrade hello charts/hello -n $NS --rollback-on-failure --timeout 3m 2>&1 | grep -E '^(Flag|STATUS)'
```

<!-- gate: output -->
```text
NAME    NAMESPACE       REVISION    UPDATED                                 STATUS      CHART       APP VERSION
hello   p07-01-hello    3           2026-12-18 15:51:15.610481029 +0000 UTC deployed    hello-0.1.0 2.68.0     
legacy  p07-01-hello    3           2026-12-18 15:51:20.666784813 +0000 UTC deployed    hello-0.1.0 2.68.0     
Flag --atomic has been deprecated, use --rollback-on-failure instead
STATUS: deployed
STATUS: deployed
```

`--atomic` still runs, with a warning, and `--rollback-on-failure` is the
Helm 4 name. The overview says `--force` is now `--force-replace`. The
`helm install` reference says `--wait` takes `watcher`, `hookOnly` or
`legacy`, with `hookOnly` as the default when the flag is omitted, and that
`--dry-run` takes `client` or `server`
([helm install reference](https://helm.sh/docs/helm/helm_install)). The lab
ran only the `--atomic` rename.

**Helm 3 upgraded and rolled back a release that Helm 4 wrote.** Step 13d
also runs this the other way round from `legacy`. `hello` was installed by
Helm 4 with server-side apply. The lab upgrades it with Helm 3, changing only
the Service port, then rolls it back with Helm 3 and reads the history.

```sh
./bin/helm3 upgrade hello charts/hello -n $NS --wait --timeout 3m --set service.port=8081 | grep -E '^(STATUS|REVISION)'
kubectl get service hello -n $NS -o jsonpath='Service port after the Helm 3 upgrade: {.spec.ports[0].port}{"\n"}'
./bin/helm3 rollback hello -n $NS --wait --timeout 3m
kubectl get service hello -n $NS -o jsonpath='Service port after the Helm 3 rollback: {.spec.ports[0].port}{"\n"}'
./bin/helm3 history hello -n $NS -o json | jq -r '.[-3:][] | "revision \(.revision): \(.status), \(.description)"'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 6
Service port after the Helm 3 upgrade: 8081
Rollback was a success! Happy Helming!
Service port after the Helm 3 rollback: 8080
revision 5: superseded, Upgrade complete
revision 6: superseded, Upgrade complete
revision 7: deployed, Rollback to 5
```

This is one release on one cluster, and the change was a Service port. It
does not show a rollback of a Deployment change, or of a release that Helm 4
upgraded with `--server-side=true`. Run the same steps on a copy of your own
release before you count on Helm 3 as the way back.

**An upgrade with no values keeps the old values.** This is not new in
Helm 4. An upgrade with no `--set` or `-f` keeps the last release's values,
on both versions. An earlier check with `helm get values` on each version
showed it, but that check is not in the recorded transcript. The transcript
shows the repair from 7b: `--reset-values` returns the release to the
chart's own values.

#### Cited, not run

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **An umbrella chart, `alias`, `global` values and a working
  `condition` or `tags` in `Chart.yaml`.** Only a library chart and one
  consumer, with its `Chart.lock`, are shown. The concept stays in the
  paragraph under "How it works". Source:
  [Helm, Charts](https://helm.sh/docs/topics/charts/).
- **helm-diff.** Named only, not run, and not checked against Helm 4.
  Source: [helm-diff](https://github.com/databus23/helm-diff).
- **`helm registry login`, `--post-renderer-args` and two `helm template`
  flags.** On Helm 4, `helm registry login` takes a domain name only. A
  post-renderer plugin takes its arguments from `--post-renderer-args`.
  `helm template --hide-notes` and `--render-subchart-notes` have no effect
  and go in Helm 5. Sources: [Helm overview](https://helm.sh/docs/overview/)
  and [`helm install`](https://helm.sh/docs/helm/helm_install).
- **`ci/*-values.yaml` in `ct`.** A chart may hold values files named
  `*-values.yaml` in a `ci` directory, and `ct lint` lints the chart once for
  each. The lab chart has none. Source:
  [ct lint](https://github.com/helm/chart-testing/blob/main/doc/ct_lint.md).
- **A `ct` workflow in CI, `ct lint --all` and several charts at once.** `ct`
  ran on one chart in a scratch git repository, with its YAML and
  `Chart.yaml` schema checks off. Source:
  [ct lint](https://github.com/helm/chart-testing/blob/main/doc/ct_lint.md).
- **Helm 4 status waiting, Wasm plugins, charts v3, install by OCI digest and
  multi-document values.** The timing of `--wait=watcher` against `legacy` was
  not compared. `HELM_EXPERIMENTAL_CHART_V3` was not set. Sources:
  [Helm overview](https://helm.sh/docs/overview/) and
  [`helm install`](https://helm.sh/docs/helm/helm_install).
- **`--force-conflicts` and `--take-ownership` under server-side apply.** Only
  the apply method and the field manager were recorded. Source:
  [`helm install`](https://helm.sh/docs/helm/helm_install).
- **helm-unittest installed by its documented routes.** The git route needs
  `--verify=false` on Helm 4. The OCI and HTTP archive routes can be
  GPG-verified on Helm 4 once `public-key.asc` is imported into the gpg
  keyring. The lab ran none of them: it installs the SHA-256-checked platform
  archive from a local directory instead. Source:
  [helm-unittest](https://github.com/helm-unittest/helm-unittest).
- **A reader-sized host.** The lab ran on a runner only. The footprint was
  measured there: 609.5 MiB for the node container in the recorded run, and
  four small Pods.

## How it works under the hood

**The render pipeline.** `helm install/upgrade/template` (1) loads the chart
and coalesces values (chart `values.yaml` is the base; each `-f` file is
deep-merged over it left-to-right; each `--set` is applied last, so
**`--set` > `-f` > chart defaults**); (2) validates the merged values against
`values.schema.json` if present (the install **aborts** on a schema violation,
a real guardrail, e.g. our schema rejects a bogus `image.pullPolicy`); (3)
executes every file in `templates/` as a Go `text/template` with the Sprig
function library and Helm's built-in objects (`.Values`, `.Release`,
`.Chart`, `.Capabilities`, `.Files`, `.Template`); (4) strips empties, sorts
objects into a **known apply order** (namespaces and CRDs first, then RBAC,
then the rest, so a single stream applies without "namespace not found"
races), and (5) for `install`/`upgrade` sends them to the API server, where
**normal admission still runs**: schema validation, and crucially **Pod
Security Admission**, which is why a restricted-noncompliant chart would be
rejected here exactly as a raw manifest would.

**Templating internals that matter for this chart.** Go templates are pure
string substitution, so structure is enforced by convention:

- **`include` vs `template`.** `template` is a statement (cannot be piped);
  `include "name" .` is a *function* whose output can be piped: the standard
  is `{{ include "bookstore.labels" (dict ...) | nindent 4 }}`. `nindent`
  newline-prefixes then indents, so a helper can emit a block at any depth.
  This chart's `_helpers.tpl` uses `include` everywhere for exactly this.
- **The "single source of truth" helpers.** `bookstore.dbDsn` renders the
  libpq DSN string **once**; both `catalog` and `orders` pull it via
  `bookstore.dbEnv`, so the rendered `DB_DSN` is **byte-identical** across the
  two (verified: same md5, and equal to the raw-manifests string). Likewise
  `bookstore.podSecurityContext`/`containerSecurityContext` `toYaml` the exact
  per-image restricted block from `values.securityProfiles`, so the chart's
  restricted posture *cannot* drift from Part 05 ch.02; change it once,
  every workload changes. This is the mechanism that makes "the chart equals
  the app" true rather than aspirational.
- **`required` / `default` / `tpl`.** `required "msg" .Values.x` aborts the
  render if a value is missing (use it for values with no safe default, such
  as the name of the KEDA connection Secret);
  `default "v" .Values.x` supplies a fallback; `tpl "{{ .Values.y }}" .`
  renders a *string value* as a template (for user-supplied templated
  strings). `toYaml` serialises a value sub-tree (used for `resources`,
  `nodeSelector`, etc. so arbitrary overrides pass through).
- **`fail` for invariants.** `bookstore.validateEdge` calls `fail` if
  `ingress.enabled` **and** `gateway.enabled` are both true (they would bind
  the same host/paths via two data planes: the raw-manifests 50-/51- XOR), or
  if `catalog`+`canary` are both on (both define `app: catalog` Pods + a
  `catalog` Service). The render stops with a clear message *before* anything
  is applied; a values mistake becomes a fast, local error.

**The release object.** A release is a Secret named
`sh.helm.release.v1.<NAME>.v<REV>`, type `helm.sh/release.v1`, holding a
base64'd, gzip'd JSON blob: the rendered manifest, the user values, the chart
metadata, and status. `helm upgrade` writes a *new* Secret (revision N+1) and
computes a three-way strategic merge patch (old manifest, new manifest, live
state) so it only changes what differs and does not stomp controller-written
fields. `helm rollback N` re-applies revision N's stored manifest and records
it as a new revision (it never rewinds history). `helm uninstall` deletes the
release's objects and Secrets, except resources annotated
`helm.sh/resource-policy: keep` (the PriorityClasses and the opt-in
StorageClass here, because they are cluster-scoped and may be referenced by
another release/workload; deleting a referenced PriorityClass/StorageClass
would break future Pod admission or PVC binding). **The namespace is not a
release object in practice.** The chart renders a `Namespace`
(`namespace.create=true`, the default, so `helm template` shows all 49
objects), but `helm install` cannot use it. Helm stores the release record in
the namespace before it applies anything, so the namespace must already exist,
and then the chart's own object conflicts with it. Installs therefore set
`namespace.create=false` and provide the labelled namespace themselves.
`helm uninstall` then removes only the release's objects; the namespace and its
PVCs stay.

**Hooks and the migration-Job-as-hook pattern.** A normal release object is
created/updated with the release. A **hook** is an object annotated
`helm.sh/hook: <EVENT>` that Helm applies at a lifecycle point, *outside* the
normal apply, waiting for it before continuing. The Bookstore's `db-migrate`
Job is `helm.sh/hook: post-install,post-upgrade` with
`helm.sh/hook-weight: "5"` and
`helm.sh/hook-delete-policy: before-hook-creation,hook-succeeded`. Mechanics:

- **What sequences the migration is the *event*, not the weight.** Helm
  applies *all* normal release objects (including the postgres StatefulSet),
  and only then runs `post-install`/`post-upgrade` hooks; that lifecycle
  ordering is automatic for any post-\* hook and is the ordering raw
  `kubectl apply -f .` could not express. **`hook-weight` does NOT order a
  hook against normal resources**; non-hook objects do not participate in
  hook-weight at all. `hook-weight` only orders hooks **relative to other
  hooks of the same event** (ascending). With a single post-\* hook here, the
  value `"5"` is behaviorally irrelevant; it is kept as a sane anchor so
  that, e.g., a future *pre-migration check* hook at weight `"1"` would run
  before this migration at weight `"5"`. (The Job *also* `pg_isready`-waits
  in-container: hooks guarantee hook *ordering*, not target *readiness*, so
  the app-level wait stays.)
- **`before-hook-creation`** deletes the previous run's Job immediately before
  recreating it. A Job's pod template is immutable; without this, the second
  `helm upgrade` would try to *patch* an existing `db-migrate` Job and fail.
  `hook-succeeded` then GCs a successful Job (a failed one is kept for
  debugging: pair with the Job's own `ttlSecondsAfterFinished`).
- Other hook events: `pre-install`, `pre-/post-upgrade`, `pre-/post-delete`,
  `post-rollback`, and `test` (run by `helm test`). `pre-install` suits "the
  DB must be migrated *before* the app starts" when the app cannot tolerate an
  old schema; this app's services degrade gracefully and the migration is
  idempotent, so `post-*` (after Postgres exists, no separate pre-DB needed)
  is the simpler correct choice and is what we use.

**Application vs library charts; dependencies.** `Chart.yaml`
`type: application` installs into a cluster; `type: library` ships only
`_*.tpl` helpers for *other* charts to `include` (no installable objects):
the right tool if several first-party charts must share the exact restricted
`securityContext` helper. Subcharts are declared under `Chart.yaml`
`dependencies:` (name/version/repository, optional `condition:` to toggle and
`tags:` to group); `helm dependency update` vendors them into `charts/`, and
parent `values.yaml` keys named after a subchart override its values. A
"real" chart for stock Postgres/Redis/RabbitMQ would typically pull the
**Bitnami** subcharts. **This guide deliberately does not.** Bitnami's charts
are excellent but hide the StatefulSet, the per-image UID/`fsGroup`, and the
scheduling layer behind *their* values API, which would defeat the entire
point of Parts 04–05 (you would no longer see *why* postgres runs as UID 999
with `fsGroup`, a read-only root filesystem and emptyDir mounts for the paths it
writes). So the chart ships **in-house
templates** for those three; subchart dependency mechanics are taught here
conceptually, apart from a library chart and its lockfile, which
[7a](#7a-a-library-chart-consumed-by-an-application-chart) runs. Alias,
`global` values and umbrella charts stay conceptual. Helm also has a special
**`crds/`** directory (plain YAML, installed once before templates, never
upgraded/deleted by Helm). This chart intentionally uses **value toggles**
for CRD-backed *instances* instead,
because the CRDs belong to external operators (Prometheus Operator, KEDA,
Gateway API, Kyverno, external-snapshotter) installed via *their* charts: a
chart should not ship someone else's CRDs, and the toggles make a vanilla
install succeed while keeping each object schema-correct when enabled.

**Chart testing.** `helm lint` (structure, template parse, schema), `helm
template` (render + read), `kubectl apply --dry-run=client/server` (built-in
schema / full admission incl. PSA), and `helm test` (run `helm.sh/hook: test`
objects against a live release; [7b](#7b-chart-tests-a-pass-and-a-fail) runs
one). For CI at scale: `ct` (chart-testing: lint-and-install on a kind
cluster, [7d](#7d-ct-the-version-check-lint-and-install)), `helm-unittest`
(assert rendered values, [7c](#7c-helm-unittest)), and `helm-diff` (preview an
upgrade's three-way diff before applying; named here, not run).

## Production notes

> **In production: version the chart with SemVer, separately from the app.**
> `Chart.yaml` `version` is the *packaging* version (bump on any
> template/values change); `appVersion` tracks the *application* image. CI
> should enforce `version` increments (chart-testing's
> `check-version-increment`). Consumers pin a chart version exactly as they
> pin an image tag.

> **In production: test the chart in CI, not by hand.** Run `ct lint` and
> `ct install` on a kind cluster for each changed chart
> ([7d](#7d-ct-the-version-check-lint-and-install)), run `helm unittest` over
> the render ([7c](#7c-helm-unittest)), and run the chart tests against the
> live release ([7b](#7b-chart-tests-a-pass-and-a-fail)). A passing
> `helm install --wait` does not prove the release works. In CI, install
> `yamale` and `yamllint` (or use a chart-testing image or action that carries
> them) and delete the three `validate-*: false` lines of the lab's `ct.yaml`,
> or `ct lint` checks less than it does by default.

> **Helm 3 to Helm 4 migration check list.** Work through these before you
> move a pipeline. An item links to the subsection that shows it, or says that
> the lab did not run it.
>
> 1. Pin both versions and call each by its path, `helm3` and `helm4`, in CI
>    ([7](#7-helm-4-beside-helm-3)). Pin Helm 4.3.3 or Helm 3.22.2, or a later
>    release: both fix seven advisories ([security release
>    post](https://helm.sh/blog/security-release-v4.3.3-v3.22.2)). Rotate
>    registry credentials that you passed with `--username` and `--password`
>    to a registry you do not control, and clear the Helm 4 content cache with
>    `rm -Ir "$(helm env HELM_CONTENT_CACHE)"`, because an upgrade does not
>    check old cache entries (the post's instructions, not run).
> 2. Replace shell post-renderers with post-renderer plugins, and pass their
>    arguments with `--post-renderer-args`
>    ([7e](#7e-what-breaks-and-what-does-not); the arguments flag is cited,
>    not run).
> 3. Rename `--atomic` to `--rollback-on-failure` and `--force` to
>    `--force-replace` in every pipeline.
> 4. Re-test every rollout that uses `--wait`. On Helm 4, `--wait` alone is
>    the `watcher` strategy, and leaving it out means `hookOnly`. The lab did
>    not time the strategies against each other.
> 5. Decide the apply method per release. New installs use server-side apply.
>    Upgrades keep the release's method unless you pass `--server-side`
>    ([7e](#7e-what-breaks-and-what-does-not)).
> 6. Check field managers, and decide on `--force-conflicts`, before a
>    server-side upgrade.
> 7. Give each Helm its own `HELM_DATA_HOME` when both share an image.
> 8. Compare renders with `diff -B`, which ignores empty lines
>    ([7a](#7a-a-library-chart-consumed-by-an-application-chart)).
> 9. Check that every plugin and chart tool in the pipeline works with
>    Helm 4: `ct` and helm-unittest
>    ([7c](#7c-helm-unittest), [7d](#7d-ct-the-version-check-lint-and-install)),
>    and helm-diff, which the lab did not run.
> 10. Remove `--hide-notes` and `--render-subchart-notes` from `helm template`
>     calls. They do nothing, and Helm 5 removes them (cited, not run).
> 11. Log in to an OCI registry with the domain name only, as in
>     `helm registry login registry.example.com`, not a URL. A pipeline that
>     publishes charts with `helm push` meets this first (cited, not run).
> 12. Test your rollback path. In the lab, Helm 3 upgraded and rolled back a
>     release that Helm 4 had installed, with a Service change
>     ([7e](#7e-what-breaks-and-what-does-not)). The lab did not run a
>     rollback after a Helm 4 Deployment upgrade. Try it on a copy.
> 13. Check the cluster's Kubernetes version against the Helm 4 skew table.
>     Helm 4.3.x covers Kubernetes 1.34 to 1.37
>     ([version skew](https://helm.sh/docs/topics/version_skew/)). Find out
>     which Helm your GitOps controller and infrastructure-as-code tooling
>     embed, and read that version from its own release notes: this lab did
>     not check any of them.
> 14. Set a date. Helm 3 security fixes end on February 10, 2027
>     ([Helm 3 end of life](https://helm.sh/blog/helm-v3-end-of-life)).

> **In production: publish charts to an OCI registry, signed.** `helm package`
> then `helm push bookstore-0.1.1.tgz oci://<REGISTRY>/charts` (Helm 3 OCI
> support is GA); install with `helm install … oci://…/bookstore --version 0.1.1`.
> Sign with `helm package --sign` (a provenance `.prov` file) and
> verify with `helm verify`/`--verify` (check which route the publisher uses,
> see [1c](#1c-check-the-signature-by-the-route-the-publisher-uses)), or use
> Cosign on the OCI artifact
> (Part 05 ch.03's supply-chain story applies to charts, not just images). A
> classic HTTP `index.yaml` repo (GitHub Pages + `chart-releaser`) still
> works; OCI is the modern default.

> **In production: NEVER put real secrets in `values.yaml`.** The
> `db-credentials` Secret this chart renders is **demo-only**; a Secret is
> base64, not encryption (the same warning as Part 03 ch.02 / Part 05 ch.04).
> Set `dbCredentials.create=false` (as `values-prod.yaml` does), name the KEDA
> connection Secret in `keda.connectionSecretName`, and have
> **External Secrets Operator / Sealed Secrets / Vault** provide both Secrets
> out of band. The chart renders neither in prod, and it refuses to render KEDA
> without the name. Enable encryption-at-rest on the apiserver. For
> values files that *do* contain sensitive config, use `helm secrets`
> (SOPS-backed) so the file is encrypted in Git and decrypted only at
> install. Secrets in `values.yaml` also end up in the release record, and
> `helm get values --all` prints them. The hands-on section shows both.

> **In production: GitOps renders the chart; humans rarely run `helm install`.**
> Argo CD / Flux watch a Git repo, render this chart with
> environment value files, and reconcile, so the cluster state always equals
> Git, `helm rollback` becomes a Git revert, and drift is auto-corrected.
> That is [ch.04](04-gitops-argocd.md); the chart here is built to be rendered
> by a controller (no `--set` of secrets, deterministic output; verified: two
> renders by the same Helm are byte-identical, no `randAlphaNum`/`now` in
> templates, which is mandatory or every reconcile shows false drift; Helm 3
> and Helm 4 differ by empty lines, see
> [7a](#7a-a-library-chart-consumed-by-an-application-chart)).

> **In production: prefer `helm upgrade --install --atomic --wait --timeout`.**
> On Helm 4 the flag is `--rollback-on-failure`; `--atomic` still runs there
> with a deprecation warning ([7e](#7e-what-breaks-and-what-does-not)).
> `--install` makes it idempotent (first run installs);
> `--atomic` (`--rollback-on-failure` on Helm 4) auto-rolls-back a failure that
> helm itself sees, so a bad deploy does not leave a half-applied release. A
> killed helm process cannot run that rollback (inference, not tested), and the
> release then stays `pending-upgrade`. See
> [4a](#4a-a-release-stuck-in-pending-upgrade).
> `--wait`/`--timeout` gate on readiness. Add
> `--cleanup-on-fail` to remove objects an upgrade created when it fails on its
> own (not when it is cancelled). Preview with `helm diff upgrade` first.

> **In production: umbrella charts compose a system; libraries share
> invariants.** A parent ("umbrella") chart with this app + its operators as
> dependencies can stand up an environment in one release. A `type: library`
> chart holding the restricted-`securityContext` helper lets multiple
> first-party charts inherit the *exact* same hardened defaults; the scalable
> version of this chart's `_helpers.tpl` discipline.

> **In production: beware "template soup".** Every conditional is debugging
> surface and a place a value can make the app insecure by default. Keep the
> security/scheduling invariants in helpers (not per-call `--set`), give every
> value a safe default, validate with `values.schema.json`, and when a chart
> becomes mostly conditionals reach for **Kustomize overlays**
> ([ch.02](02-packaging-kustomize.md)): patch-the-base, no templating
> language, which is often the better fit for "same app, few env deltas".

## Quick Reference

```sh
# Lint / render / dry-run (no cluster needed for the first two)
helm lint   examples/bookstore/helm/bookstore
helm template bookstore examples/bookstore/helm/bookstore -n bookstore | less
helm template bookstore examples/bookstore/helm/bookstore -n bookstore \
  | kubectl apply --dry-run=server -f -            # full admission incl. PSA

# Install / inspect / upgrade / roll back
kubectl create namespace bookstore     # then label it, as in section 2
helm install  bookstore examples/bookstore/helm/bookstore -n bookstore --set namespace.create=false
helm list -n bookstore ; helm status bookstore -n bookstore
helm get manifest bookstore -n bookstore ; helm history bookstore -n bookstore
helm upgrade  bookstore examples/bookstore/helm/bookstore -n bookstore \
  --set namespace.create=false -f examples/bookstore/helm/bookstore/values-prod.yaml \
  --atomic --wait          # --rollback-on-failure on Helm 4
helm rollback bookstore 1 -n bookstore --wait
helm uninstall bookstore -n bookstore

# Stuck in pending-upgrade (4a): first, is a helm process still running?
pgrep -f 'helm.* upgrade'
helm list -n NAMESPACE --pending      # Helm 3 hides pending releases by default
helm history RELEASE -n NAMESPACE
kubectl get secret -n NAMESPACE -l owner=helm -L status,version
helm rollback RELEASE <LAST_DEPLOYED_REV> -n NAMESPACE --wait

# Package / publish (OCI)
helm package examples/bookstore/helm/bookstore --version 0.1.1
helm push bookstore-0.1.1.tgz oci://<REGISTRY>/charts

# Verify, read, mirror and pin a chart you did not write (no cluster needed).
# --verify does not work with a digest reference: verify by tag, pin by digest.
helm pull oci://<REGISTRY>/<CHART> --version <V> --verify --keyring <KEY>.gpg
cosign verify --key <KEY>.pem <REGISTRY>/<IMAGE>@sha256:<DIGEST>
helm template <NAME> <CHART>-<V>.tgz -n <NS> > review/<CHART>.yaml
trivy config --quiet --severity HIGH,CRITICAL review
oras cp <REGISTRY>/<CHART>@sha256:<DIGEST> <MIRROR>/<CHART>:<V>
helm template <NAME> oci://<MIRROR>/<CHART>@sha256:<DIGEST> \
  -f values-pinned.yaml

# Test and lint in CI (7b to 7d)
helm test RELEASE -n NAMESPACE --logs
helm unittest CHART
ct lint --config ct.yaml
ct install --config ct.yaml --charts CHART --namespace NAMESPACE
# Helm 4 (7e): a plugin name, not a path
helm plugin install DIR
helm template RELEASE CHART --post-renderer NAME
helm upgrade RELEASE CHART --rollback-on-failure --wait
helm upgrade RELEASE CHART --server-side=auto
helm upgrade RELEASE CHART --reset-values
```

Minimal `values.yaml` skeleton (the shape; full documented set in the chart):

```yaml
namespace: { create: true, name: bookstore, psa: { enforce: restricted } }
catalog:                              # one block per workload
  enabled: true
  replicaCount: 3
  image: { repository: bookstore/catalog, tag: dev, pullPolicy: IfNotPresent }
  resources: { requests: {cpu: 50m, memory: 64Mi}, limits: {cpu: 250m, memory: 128Mi} }
securityProfiles:                     # the restricted SC per image (helpers use this)
  goService: { pod: {runAsNonRoot: true, runAsUser: 65532, ...}, container: {...} }
dbCredentials: { create: true, secretName: db-credentials, ... }   # DEMO-ONLY
ingress:  { enabled: true,  className: traefik, host: bookstore.localdev.me }
gateway:  { enabled: false }          # XOR ingress (render fails if both on)
hpa: { enabled: true }                # built-in autoscaling/v2 → default ON
keda: { enabled: false, connectionSecretName: "" }   # CRD → OFF; ON needs your Secret's name
serviceMonitor: { enabled: false }    # CRD → default OFF
migrationJob: { enabled: true }       # DB schema as a post-install/upgrade HOOK
priorityClasses: { create: true }     # cluster-scoped, kept on uninstall
```

Checklist:

- [ ] `helm lint` clean; `helm template | kubectl apply --dry-run=server -f -`
      admitted (incl. **PodSecurity**) into a `restricted` namespace
- [ ] CRD-backed objects behind toggles defaulting **off**; vanilla
      `helm install` has **zero** `no matches for kind`
- [ ] Render is **deterministic** (no `now`/`randAlphaNum`), required for GitOps
- [ ] Repeated YAML (labels, restricted SC, the DSN) lives in `_helpers.tpl`,
      not copy-pasted; mutually-exclusive toggles `fail` the render
- [ ] No secrets in `values.yaml`/release Secret in prod (External Secrets /
      SOPS); `dbCredentials.create=false`; the KEDA connection Secret is named
      in `keda.connectionSecretName`, never rendered by the chart
- [ ] `Chart.yaml` SemVer bumped on chart changes; chart signed & pushed to
      OCI; consumers pin the version
- [ ] `helm upgrade --install --atomic --wait`
      (`--rollback-on-failure` on Helm 4); rollback path tested
- [ ] `values.schema.json` fixes the baseline fields of every `securityProfiles`
      entry; `--set` of a weaker value fails the render
- [ ] Third-party charts are pinned by digest, checked for a signature by the
      route the publisher uses (provenance, cosign, or both), rendered and
      scanned before install; hooks read in the render; a chart with no
      signature on either route is recorded as unsigned
- [ ] Secrets stay out of values and out of the release record in prod, and
      `helm get values --all` is treated as secret-bearing output
- [ ] Chart tests (`helm test`), a helm-unittest suite and `ct` run in CI on
      every chart change ([7b](#7b-chart-tests-a-pass-and-a-fail) to
      [7d](#7d-ct-the-version-check-lint-and-install))
- [ ] A Helm 4 plan: post-renderers are plugins, `--atomic` and `--force` are
      renamed, each Helm has its own `HELM_DATA_HOME`, and the apply method is
      decided per release ([7e](#7e-what-breaks-and-what-does-not))
- [ ] A killed pipeline leaves a release at `pending-upgrade`. The runbook
      checks that no helm process runs, rolls back to the last deployed
      revision, then upgrades. Nobody deletes release Secrets first
      ([4a](#4a-a-release-stuck-in-pending-upgrade))

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **A team migrating from Helm 2 to Helm 3 asks "where does Tiller run in Helm 3?" What's the one-sentence answer, and why was the change so important?**
    <details><summary>Show answer</summary>

    It doesn't. Helm 3 deleted Tiller. The Helm 2 model put a cluster-admin daemon (Tiller) in the cluster so the client could delegate apply rights to it; in Helm 3, `helm` is a *client only*, it talks to the API server with your own credentials, and the release is stored as an in-cluster Secret. This removed a notorious cluster-admin backdoor and made Helm RBAC-correct: you can only `helm install` what your own `kubectl` could.

    </details>

2. **You `helm upgrade` and the rollout fails. You run `helm history bookstore` and see revision 4 is `failed`, revision 3 is `deployed`. What does `helm rollback bookstore 3` actually do at the API level?**
    <details><summary>Show answer</summary>

    It reads the manifest stored in the **revision 3 Secret** (`helm.sh/release.v1` in the release's namespace) and re-applies those objects to the API server, same as if you had run `kubectl apply -f <revision-3-rendered>.yaml`. A new revision (5) is created that records the rollback. The cluster state is restored by *replaying* a stored manifest; nothing magical, just a saved YAML and apply.

    </details>

3. **A chart uses `{{ now }}` in a label. Argo CD reports `OutOfSync` every reconcile. Explain.**
    <details><summary>Show answer</summary>

    `now` is non-deterministic: every `helm template` call produces a different label value, so Argo's "desired vs live" diff always sees a difference and tries to sync. GitOps requires **deterministic rendering**: identical inputs → identical output, every time. Drop `now`, `randAlphaNum`, `uuidv4` from templates; rely on `.Release.Revision` for things you legitimately need to vary across upgrades.

    </details>

4. **Hands-on extension: see the release Secret. Install the Bookstore chart, then `kubectl get secret -n bookstore -l owner=helm`. Look at the type and decode one. What's in there?**
    <details><summary>What you should see</summary>

    One Secret of type `helm.sh/release.v1` per revision (`sh.helm.release.v1.bookstore.v1`, ...). `kubectl get secret sh.helm.release.v1.bookstore.v1 -o jsonpath='{.data.release}' | base64 -d | base64 -d | gunzip` reveals the full rendered manifest + values + chart files. That single base64+gzip blob is the entirety of Helm's "state": no Tiller, no server-side controller, just one bookkeeping Secret per revision.

    </details>

5. **A reviewer says "this chart should be Kustomize instead: too many `{{ if }}` blocks." When is that the right call, and when isn't it?**
    <details><summary>Show answer</summary>

    When the deltas across environments are small and concrete (a replica count, an image tag, a host name) and the chart's templating is mostly "render the same YAML conditionally", Kustomize's patch-the-base model is cleaner, more transparent, and GitOps-native. When the chart is **distributed** (consumed by other teams or sold/published), templating with a documented `values.schema.json` is the more discoverable interface. Many real systems use **both**: a Helm chart for the app, Kustomize post-render for the environment patch. See [ch.02](02-packaging-kustomize.md)'s Helm vs Kustomize closer.

    </details>

6. **A teammate adds `--set securityProfiles.goService.container.allowPrivilegeEscalation=true` to get a sidecar past a startup error. What happens, and what should they do instead?**
    <details><summary>Show answer</summary>

    The render stops before anything is applied: the schema says `value must be false` at that path. The schema covers every `securityProfiles` entry and refuses any field it does not list, so `privileged`, `capabilities.add`, a Pod Security level other than `restricted` and `networkPolicy.enabled=false` are refused too. Values outside those fields, such as the Kyverno action, are not pinned, so a values file can still change them. The right fix is in the workload's image or its command, or a reviewed change to the schema that every profile would also have to satisfy. A flag on the install command is not that review.

    </details>

7. **Prod enables KEDA, and the render fails with "keda.enabled=true needs keda.connectionSecretName". A teammate proposes a default of `amqp://<USER>:<PASSWORD>@...` so the render passes. Why is the failure the better behaviour, and what do you do?**
    <details><summary>Show answer</summary>

    A default is a credential the chart ships to every environment that forgets to
    override it, and a Secret the chart renders puts the value in Git, in the
    render and in the release record, where anyone who can read Secrets in the
    namespace can read it. A failed render stops that at review time. Create the
    Secret out of band (External Secrets Operator, Sealed Secrets, Vault, or
    `kubectl create secret` for a lab), with the AMQP URL under the key `host`,
    and name it in `keda.connectionSecretName`. The chart then only references it.

    </details>

8. **`cosign verify` finds no signature on a chart your team wants. Is it
   unsigned?**
    <details><summary>Show answer</summary>

    Not yet known. cosign checks only the cosign route. Check the provenance
    route with `helm pull --verify`, as Argo CD's chart shows in 1c. Only when
    both routes come back empty, as Grafana's did, is the chart unsigned. Then
    the digest pin and the render review are the checks you have.

    </details>

9. **`helm pull --verify` passes for a chart. Name two things it does not
   tell you.**
    <details><summary>Show answer</summary>

    It does not tell you that the images the chart names are the publisher's.
    Each image has its own signature, which 1c checks with cosign. It also does
    not tell you that the templates are safe. Reading the render (1d) and
    scanning it (1e) are the checks for that. A pass also rests on the key. A
    fingerprint printed in a second place guards against a swapped key file,
    but both places belong to the publisher.

    </details>

10. **Someone with push rights overwrites the tag in your mirror. Which of
    your three references still gives the reviewed chart: the tag, the
    digest, or the tag with `--verify`?**
    <details><summary>Show answer</summary>

    The digest, pulled without `--verify`, since `--verify` does not work on a
    digest reference (see 1f). The tag now returns the wrong chart. The tag
    with `--verify` fails with a hash mismatch rather than returning it. You
    can see this in the last step of 1f.

    </details>

11. **A shell post-renderer works on Helm 3 and fails on Helm 4. What is the
    error, and what is the fix?**
    <details><summary>Show answer</summary>

    Helm 4 reports `invalid argument "./postrender.sh" for "--post-renderer"
    flag: plugin: ... not found` and exits 1. The flag takes a plugin name
    now, not a path. The fix is a plugin directory with a Helm 4 `plugin.yaml`
    (`apiVersion: v1`, `type: postrenderer/v1`), installed with
    `helm plugin install` and named in `--post-renderer` (7e). A plugin
    installed from a local directory skips the provenance check, so for a
    plugin that you share, install a tarball and let Helm verify it.

    </details>

12. **A chart test fails, but `helm install --wait` passed on the same
    release. What does that tell you? What would `TIMEOUT` say, compared
    with `REFUSED`, about a NetworkPolicy?**
    <details><summary>Show answer</summary>

    `--wait` checks only that the Pods are Ready. The test reaches the Service,
    so a wrong port can pass one check and fail the other. `TIMEOUT` means
    nothing answered, which fits a packet that a policy dropped. `REFUSED`
    means something answered and said no, which fits a port with no policy in
    the way and nothing listening. In step 13c the namespace allowed only port
    8080, the Service sent to 9090, and the client timed out (7b).

    </details>

13. **Your CI job was cancelled, and every later deploy says `another
    operation (install/upgrade/rollback) is in progress`. What do you check
    and run, and why not delete the release Secret?**
    <details><summary>Show answer</summary>

    Check that no helm process is still running, on the runner or the machine
    that ran it. Read `helm history` and find the last `deployed` revision.
    Roll back to that number with `--wait`, then upgrade again. Deleting the
    Secret removes Helm's record, but the objects the killed upgrade added stay
    in the namespace, and nothing tracks them. In the lab, the rollback removed
    the `web-flags` ConfigMap that the killed upgrade had added (4a).

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.11: Building Platform
  Services** (packaging and exposing applications as consumable, versioned
  platform services; where Helm fits in an internal developer platform and
  its operational trade-offs).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Configuration Template* (ch.22)**
  (templating a manifest from parameters as a pattern, the conceptual core of
  what Helm automates; the rationale for parameterise-the-variant,
  fix-the-invariant).
- Official: Helm docs, <https://helm.sh/docs/> (charts:
  <https://helm.sh/docs/topics/charts/>; hooks:
  <https://helm.sh/docs/topics/charts_hooks/>; values/best practices:
  <https://helm.sh/docs/chart_best_practices/values/>), and the Kubernetes
  reference on the objects this chart renders:
  <https://kubernetes.io/docs/concepts/workloads/>.
- Helm, Provenance and Integrity: <https://helm.sh/docs/topics/provenance/>
  (the page is not yet updated for Helm 4; the guide uses Helm 3.22).
- Helm, Registries (OCI, digests, and pushing the `.prov` layer):
  <https://helm.sh/docs/topics/registries/>.
- cert-manager, Signature Verification:
  <https://cert-manager.io/docs/installation/code-signing/>.
- argo-helm README, section "Verifying Chart Provenance":
  <https://github.com/argoproj/argo-helm/blob/main/README.md>.
- cosign `verify` reference (v3.1.4):
  <https://github.com/sigstore/cosign/blob/v3.1.4/doc/cosign_verify.md>.
- ORAS, for copying artifacts between registries:
  <https://github.com/oras-project/oras>.
- Trivy, misconfiguration scanning:
  <https://trivy.dev/latest/docs/scanner/misconfiguration/>.
- Helm, chart tests: <https://helm.sh/docs/topics/chart_tests/>.
- Helm, library charts: <https://helm.sh/docs/topics/library_charts/>.
- Helm, plugins overview: <https://helm.sh/docs/plugins/overview>, and the
  post-renderer plugin tutorial:
  <https://helm.sh/docs/plugins/developer/tutorial-postrenderer-plugin>.
- Helm, `helm install` reference (v4.3.3):
  <https://helm.sh/docs/helm/helm_install>.
- Helm 4 overview: <https://helm.sh/docs/overview/>.
- helm-unittest: <https://github.com/helm-unittest/helm-unittest>.
- chart-testing: <https://github.com/helm/chart-testing>.
- Helm, `helm rollback` (revision 0 and the previous revision):
  <https://helm.sh/docs/helm/helm_rollback/>.
- Helm, `helm list` (state filters and `--pending`):
  <https://helm.sh/docs/helm/helm_list/>.
- Helm source, `pkg/action/upgrade.go` at v3.22.2 (the pending check):
  <https://github.com/helm/helm/blob/v3.22.2/pkg/action/upgrade.go>.
- Helm source, `pkg/action/rollback.go` at v3.22.2 (no pending check):
  <https://github.com/helm/helm/blob/v3.22.2/pkg/action/rollback.go>.
- Linux man-pages, `signal(7)` (SIGKILL cannot be caught or ignored):
  <https://man7.org/linux/man-pages/man7/signal.7.html>.
