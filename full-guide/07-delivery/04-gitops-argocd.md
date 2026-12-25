# 04: GitOps with Argo CD

> **GitOps** makes Git the single source of truth: the desired state is a
> commit, an in-cluster agent pulls it, diffs it against live and reconciles.
> **Argo CD** is that agent, and it is the most privileged thing in the
> cluster. It writes every object a project allows and it holds the keys to
> every repository it reads. This chapter fences it: an AppProject for each
> trust level, Argo RBAC mapped from SSO groups, no admin password, read-only
> repository credentials, a signature check on the commits it reads, a manual
> gate on production and a root Application the tenant cannot write to. It
> reconciles the Bookstore's Kustomize overlays
> from [ch.02](02-packaging-kustomize.md), which [ch.03](03-cicd-pipeline.md)
> promotes by digest, and recovers by `git revert`.

**Estimated time:** ~30 min read · ~90 min hands-on

**Prerequisites:** [Part 07 ch.02](02-packaging-kustomize.md): the overlays Argo will reconcile · [Part 07 ch.03](03-cicd-pipeline.md): CI commits the digests Argo deploys · [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): RBAC, which Argo's own RBAC follows · [Part 01 ch.01](../01-core-workloads/01-pods.md#baseline): the baseline the chart's pods are checked against

**You'll know after this:**

- explain why the GitOps controller is a privileged system and fence it with
  AppProjects
- install Argo CD from a pinned chart with the local admin disabled and SSO in
  front
- write Argo RBAC so developers can sync dev and staging but not production
- keep production behind a manual sync and say why auto-sync is a blast radius
- recover by `git revert`, and say what a Git-only rollback cannot undo
- make Argo CD refuse a commit that no trusted GnuPG key signed, and say which
  signatures it cannot read
- diagnose a failed sync from the Application status, and say when a revert
  syncs by itself

<!-- tags: gitops, argo-cd, platform-engineering, ci-cd, drift, security -->

## Why this exists

[ch.01](01-packaging-helm.md) and [ch.02](02-packaging-kustomize.md) packaged
the Bookstore. [ch.03](03-cicd-pipeline.md) built a pipeline whose last act is
a commit: `kustomize edit set image …@sha256:<DIGEST>` into the prod overlay,
not a `kubectl apply`. This chapter is the other half of that seam, the
controller that turns the commit into running Pods.

The alternative is **push-based CD**, where CI holds a kubeconfig and runs
`kubectl apply` or `helm upgrade`. It has four problems, and the last one is
the security one:

1. **The cluster's truth is unknowable.** "What is running, and does it match
   what we intended?" has no answer when the truth is "whatever sequence of
   applies some pipeline ran".
2. **Drift is silent.** Someone runs `kubectl edit` at 2am to stop an incident
   and never reverts it. The next deploy may or may not overwrite it.
3. **CI holds production's keys.** A long-lived, broadly scoped kubeconfig in
   a CI secret can do anything to production, on every run.
4. **Rollback is improvised.** "Put it back to before the 14:00 deploy" means
   rebuilding an apply history nobody recorded.

**GitOps** inverts the direction. The desired state is declarative and lives
in Git, and an agent inside the cluster pulls it. CI holds no cluster
credential. The price is that the agent holds the credential instead, so the
agent becomes the target. This chapter is where that is secured.

## Mental model

**GitOps = a control loop whose desired state is a Git commit and whose
controller runs inside the cluster.**

- **Declarative.** The whole Bookstore is data (the Kustomize overlays), not a
  sequence of commands. "What should run" is a file, not a runbook.
- **Versioned.** That data lives in Git. Every change is a commit: reviewable,
  attributable, revertible. The deployed version is a Git SHA.
- **Pulled, not pushed.** An in-cluster agent reads Git and applies it.
  Nothing outside the cluster needs apply rights.
- **Continuously reconciled.** The agent fetches Git, renders it, diffs
  desired against live and syncs when they differ. Every few minutes and on a
  webhook. With `selfHeal` on, a manual `kubectl edit` is reverted too.
- **Git is the only write path.** Deploy is a commit. Rollback is `git revert`.
  Promotion is a commit that moves a digest. Disaster recovery is pointing a
  fresh Argo CD at the same Git.

**The controller is privileged, and that is the security model.** The chart's
application controller holds a ClusterRole with `*` on `*`, which is
cluster-admin in all but name. The API server holds a role that can get,
patch and delete any resource. Argo RBAC decides who may ask the controller to
do something. The AppProject decides what Git may ask it to write. Those two
fences are what this chapter builds, because the default install has neither.

The trap to keep in view: GitOps makes **Git the production control plane**,
so a plaintext Secret committed to Git is a plaintext Secret in your control
plane forever, because Git history is immutable too. The rule is **never
plaintext secrets in Git**: use Sealed Secrets, SOPS or External Secrets.
[Part 03 ch.02](../03-config-and-storage/02-secrets.md) gave the first warning
about demo Secrets, and GitOps makes it permanent.

## Threats and controls

Argo CD sits between Git and the cluster, so each threat below is a way one of
those two sides can be abused. The Pod-level baseline of the chart's own
components is [01.01](../01-core-workloads/01-pods.md#baseline).

| Threat | Control taught here | Goes deeper |
|---|---|---|
| The controller writes whatever Git asks, and its own RBAC allows any object | AppProjects fence what Git can ask for: destinations, kind allow-lists, no Argo kinds in the tenant project | admission, [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A user syncs production, or edits a project they do not own | Argo RBAC by project, action and object, mapped from SSO groups, with no default access | [05.01](../05-security/01-authn-authz-rbac.md) |
| A standing admin password on the most privileged UI in the cluster | `admin.enabled: false`, so SSO is the only way in | [05.01](../05-security/01-authn-authz-rbac.md) |
| A repository credential that can push, or that reaches every repo | Read-only deploy key or GitHub App per repo; the credential is a Secret in the Argo namespace, so reading that namespace reads every repository credential | [03.02](../03-config-and-storage/02-secrets.md) |
| A merged commit reaches production with no human in the loop | Prod has no `automated` block; a platform role runs `argocd app sync` | [07.03](03-cicd-pipeline.md) |
| A commit from a stolen account or a bad merge reaches the controller | The AppProject requires a GnuPG signature from a trusted key before Argo CD renders; keys live in `argocd-gpg-keys-cm`; `strict` mode reads the history too | [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md) |
| A commit under the tenant's path rewrites its own project | The root and the project objects belong to a `platform` project; the tenant project holds no Argo kinds | this chapter |
| A plaintext Secret in Git becomes permanent | Never plaintext in Git; SOPS, Sealed Secrets or External Secrets | [15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) |
| Auto-sync fights the HPA, or erases an incident mitigation | `ignoreDifferences` on replicas; a mitigation becomes a commit | [07.05](05-progressive-delivery.md) |

This chapter secures the controller and its fences. It does not secure the
workloads the controller renders. [07.03](03-cicd-pipeline.md) checks their
manifests in CI, and admission (05.07) enforces them at the API server.

## Diagrams

### The GitOps reconcile loop and its trust boundaries (Mermaid)

```mermaid
flowchart LR
    git[("Git repo<br/>kustomize/overlays/{dev,staging,prod}<br/>(desired state = a commit)")]
    ci["CI (ch.03)<br/>commits a signed digest<br/>(no cluster credential)"]

    subgraph argocd["argocd namespace (privileged)"]
      repo["repo-server<br/>git fetch +<br/>kustomize build → manifests"]
      ctrl["application-controller<br/>diff desired vs live<br/>→ sync → health"]
      api["api-server<br/>API / UI / CLI / RBAC"]
      redis["redis<br/>(cache)"]
    end

    subgraph bs["bookstore namespace (PSA restricted)"]
      live["live objects<br/>Deployments/Services/…<br/>+ PSA admission"]
    end

    ci -->|git push| git
    git -->|"poll + webhook"| repo
    repo -->|rendered desired state| ctrl
    ctrl -->|"observe live"| live
    ctrl -->|"diff ≠ 0 → sync, inside the bookstore AppProject"| live
    live -. "manual kubectl edit (drift)" .-> ctrl
    ctrl -->|"selfHeal: revert to Git"| live
    api --- ctrl
    api --- redis
    %% icon: api server
```

### The App-of-Apps tree with two projects (ASCII)

```
 PLATFORM owns the root. TENANT owns the children.
   kubectl apply -n argocd -f argocd/00-appproject.yaml      (both projects)
   kubectl apply -n argocd -f argocd/01-app-of-apps.yaml     (the one bootstrap)
        │
   Application: bookstore-root     project: platform (may create Applications)
        │   source.path = argocd/apps/   ← the trust anchor: protect this path
        ├── Application: bookstore-dev      project: bookstore  automated
        ├── Application: bookstore-staging  project: bookstore  automated
        └── Application: bookstore-prod     project: bookstore  MANUAL sync
                                              ▲
                                              └─ a reviewed promotion, then a
                                                 platform role runs the sync

   The bookstore project may create the Bookstore's workload kinds in the
   bookstore namespace. It may not create Application or AppProject objects.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repository root (`full-guide/`).** The
chapter adds the [`examples/bookstore/argocd/`](../examples/bookstore/argocd/)
tree and operates it. It does not change the Kustomize tree: Argo CD consumes
[ch.02](02-packaging-kustomize.md)'s overlays unchanged.

> **What the captured run covers.** The
> [transcript](../examples/security-lab/evidence/07-04.txt) is the record.
> It came from a lab cluster with another name, and it used another namespace
> name, both recorded in its header. The first install attempt failed on a
> pre-install Job, and the lab identity was refused and then unreachable for a
> while. On retry the install succeeded, and the RBAC, admin and AppProject
> checks ran against it. Where a step below says **not run**, the lab did not
> reach it, and the claim rests on the cited upstream documentation.
>
> Section 6a is a second recording, appended to the same transcript as
> transcript steps 10a to 10l. The script
> [`07-04-gpg.sh`](../examples/security-lab/labs/07-04-gpg.sh) ran on a
> GitHub Actions runner ([run][gpg-run]), on a kind cluster with its own
> Argo CD and Git server, and it exited 0 with all 13 of its checks passed.
> It used Helm v3.22.1, where steps 1 to 11 used Helm v4.1.4. The Argo CD CLI
> and UI key commands, and gitsign, were not run, and step 6a lists them as
> cited, not run.
>
> **Section 7a is a third recording.** It is appended to the same transcript
> as steps 11a to 11j. The script
> [`07-04-teach.sh`](../examples/security-lab/labs/07-04-teach.sh) ran as a
> [GitHub Actions run][sync-run] on a kind cluster, with 17 checks, and
> every check passed. It used Helm v3.22.1. The Argo CD CLI was not run, so
> no `argocd app` command in section 7a was run. Its node
> container used 1.062 GiB of a 15.61 GiB limit, and its memory pressure
> reading was zero (11j).

**Start here directly.** From the repository root, `make lab-start CH=07.04`
brings a local kind cluster to step 1
([how it works](../examples/labs/README.md)). You need Helm
([07.01](01-packaging-helm.md) installs it).

### 1. Pin the chart and install with the secure values

Pin the chart by version and read it before you install it. The version is the
one the lab rendered, and its application version is `v3.5.6`:

```sh
helm show chart oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6 \
  2>&1 | grep -E "^(name|version|appVersion|description|kubeVersion):"
```

<!-- gate: output -->

```text
appVersion: v3.5.6
description: A Helm chart for Argo CD, a declarative, GitOps continuous delivery tool
kubeVersion: '>=1.25.0-0'
name: argo-cd
version: 10.11.6
```

The values set the controls the chart exposes. Save them as
`argocd-values.yaml`:

```yaml
configs:
  cm:
    url: https://argocd.example.com        # replace with your Argo CD URL
    admin.enabled: false                   # no local admin account
    oidc.config: |
      name: SSO
      issuer: https://sso.example.com      # your OIDC provider
      clientID: argocd
      requestedScopes: ["openid", "profile", "email", "groups"]
  rbac:
    policy.default: ""                     # no access unless a group maps to a role
    policy.csv: |
      p, role:bookstore-viewer, applications, get, bookstore/*, allow
      p, role:bookstore-syncer, applications, get, bookstore/*, allow
      p, role:bookstore-syncer, applications, sync, bookstore/bookstore-dev, allow
      p, role:bookstore-syncer, applications, sync, bookstore/bookstore-staging, allow
      p, role:platform-admin, applications, *, */*, allow
      g, bookstore-developers, role:bookstore-viewer
      g, bookstore-developers, role:bookstore-syncer
      g, bookstore-platform, role:platform-admin
    scopes: "[groups]"
dex:
  enabled: false                           # OIDC direct, no bundled Dex
notifications:
  enabled: false
applicationSet:
  replicas: 0                              # no ApplicationSets in this chapter
repoServer:
  automountServiceAccountToken: false      # reads Git and renders; no API calls
redis:
  automountServiceAccountToken: false
```

Each line answers a threat from the table. `admin.enabled: false` removes the
built-in account. `policy.default: ""` means a user with no matching group gets
nothing. `dex` and `notifications` are off, so there are fewer components to
secure. The ApplicationSet controller runs no pods, because nothing here uses
one. The repo-server and redis do not need the API token, so the chart does not
mount it. The chart's pods set the container fields of the baseline:
`runAsNonRoot`, `seccompProfile: RuntimeDefault`, `capabilities.drop: ALL`,
`allowPrivilegeEscalation: false` and `readOnlyRootFilesystem`. Redis sets its
pod-level fields too.

Create the namespace and label it first. Label it at the strictest level the
components work under, and `restricted` is the target:

```sh
kubectl create namespace argocd
kubectl label namespace argocd \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm install argocd oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6 \
  -n argocd -f argocd-values.yaml --wait
```

The captured run installed by version 10.11.6, and the digest in the output
below is the one Helm pulled for that version. The command above names that
digest directly, so the artifact you install is the one you reviewed in the
section 1b check of [ch.01](01-packaging-helm.md).

The captured output in this chapter came from Helm v4.1.4, the client the lab
had. [Chapter 01](01-packaging-helm.md) uses Helm v3.22.1. The commands are the
same, but the two versions word some errors differently, so expect Helm 4
wording in the output below.

The first attempt failed. The pre-install Job timed out, and the captured
error is below. The Job's pod was admitted under `restricted`, so the namespace
label did not block it. Its container then crashed on a TLS timeout to the API
service, which is a cluster problem and not a chart problem.

<!-- gate: output -->

```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
Error: INSTALLATION FAILED: failed pre-install: resource Job/p07-04-argocd/argocd-redis-secret-init not ready. status: InProgress, message: Job in progress
context deadline exceeded
```

The second attempt installed cleanly. The four Argo components were running:

<!-- gate: output -->

```text
NAME                                  READY   STATUS    RESTARTS        AGE
argocd-application-controller-0       1/1     Running   0               5m12s
argocd-redis-598cc56dc4-4q76k         1/1     Running   0               5m12s
argocd-repo-server-59b65b86b9-68wlf   1/1     Running   0               5m12s
argocd-server-7b4c5bdf58-b426h        1/1     Running   1 (3m20s ago)   5m12s
```

The captured install named the chart by version, and the helm pull printed
the digest that version resolved to, so a reader can compare it with the
registry. The server restarted once during the install. Read its logs if that happens
to you, rather than treating a restart as normal.

### 2. Read the blast radius before you trust the controller

The render shows what the controller may write. This needs no cluster:

```sh
helm template argocd oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6 \
  -n argocd -f argocd-values.yaml \
  | sed -n '/^kind: ClusterRole$/,/^---$/p' | sed -n '/^rules:/,$p' | head -10
```

<!-- gate: output -->

```text
rules:
  - apiGroups:
    - '*'
    resources:
    - '*'
    verbs:
    - '*'
  - nonResourceURLs:
    - '*'
    verbs:
```

That is the controller's ClusterRole with every verb on every resource. The
AppProject below does not change it. The AppProject limits what Git may ask
the controller to write, while this rule limits what a compromised controller
can do. The chart can narrow it through `controller.clusterRoleRules`, and
this chapter leaves that value at its default. A narrower rule set must cover
every kind the three overlays reconcile, and a set that is too narrow stops
the reconcile loop. The lab did not test a narrower set. The wildcard is
therefore an accepted risk for this lab install only, for the reason just
given, until 2027-04-30, when the install is reviewed again. It is not
accepted for production.

The API server's role is also wide. Its own rules include a wildcard on
resources, with `get`, `patch` and `delete`:

```sh
helm template argocd oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6 \
  -n argocd -f argocd-values.yaml \
  | awk 'BEGIN{RS="\n---\n"} /\nkind: ClusterRole\n/ && /name: argocd-server\n/' \
  | sed -n '/^rules:/,$p' | head -24
```

<!-- gate: output -->

```text
rules:
  - apiGroups:
      - '*'
    resources:
      - '*'
    verbs:
      - delete  # supports deletion a live object in UI
      - get     # supports viewing live object manifest in UI
      - patch   # supports `argocd app patch`
```

The comments in the chart explain why: the UI reads and edits live objects.
That is also why the Argo namespace is the most sensitive namespace in the
cluster, and why a reader should treat its Secrets as cluster-admin material.

### 3. SSO in front, and Argo RBAC behind it

With `admin.enabled: false`, the only way in is the SSO provider. The
`oidc.config` block names an issuer and asks for the `groups` scope, so the
token carries group membership. `scopes: "[groups]"` tells Argo RBAC to read
that claim. The mapping is the part you own:

- `bookstore-developers` gets `bookstore-viewer` and `bookstore-syncer`. A
  syncer can sync `bookstore-dev` and `bookstore-staging` and nothing else.
- `bookstore-platform` gets `platform-admin`, the only role that can sync
  `bookstore-prod`.

Argo RBAC object format is `<project>/<application>`, so the `bookstore/*`
rules cover every Application in the project. The policy format and the
`policy.default` behaviour are in the upstream RBAC reference
(<https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/>).

Test the mapping without a login. Argo CD can evaluate its own policy:

```sh
kubectl -n argocd exec deploy/argocd-server -- \
  argocd admin settings rbac can role:bookstore-syncer sync applications bookstore/bookstore-prod \
  --namespace argocd
kubectl -n argocd exec deploy/argocd-server -- \
  argocd admin settings rbac can role:bookstore-syncer sync applications bookstore/bookstore-dev \
  --namespace argocd
kubectl -n argocd exec deploy/argocd-server -- \
  argocd admin settings rbac can role:bookstore-viewer sync applications bookstore/bookstore-dev \
  --namespace argocd
```

The command prints `Yes` or `No`, and a denial exits with status 1.
`--namespace argocd` tells it where to read the policy; without it, or a
`--policy-file`, it prints its help and no answer. The lab
ran the production check, the dev check, and a viewer asking to sync dev. The
syncer is denied production and allowed dev. The viewer is denied the sync:

<!-- gate: output -->

```text
No
```

<!-- gate: output -->

```text
Yes
```

<!-- gate: output -->

```text
No
```

On the initial admin secret. Setting `admin.enabled: false` removes the built-in
account from use. The lab checked both the flag and the secret:

```sh
kubectl -n argocd get configmap argocd-cm -o jsonpath='{.data.admin\.enabled}{"\n"}'
kubectl -n argocd get secret argocd-initial-admin-secret
```

<!-- gate: output -->

```text
false
```

<!-- gate: output -->

```text
Error from server (NotFound): secrets "argocd-initial-admin-secret" not found
```

The chart did not create the password secret, so there is no initial password
to find. Upstream describes the admin account and its disablement in
<https://argo-cd.readthedocs.io/en/stable/operator-manual/user-management/>.

### 4. Apply the two AppProjects

The file
[`argocd/00-appproject.yaml`](../examples/bookstore/argocd/00-appproject.yaml)
holds two AppProjects, and the platform team owns it. Nothing syncs it.

```sh
kubectl apply -n argocd -f examples/bookstore/argocd/00-appproject.yaml
kubectl get appprojects -n argocd
```

The lab applied both projects, with the namespace changed to its own, and then
listed them. The `default` project is the one Argo CD creates on install:

<!-- gate: output -->

```text
Warning: metadata.finalizers: "resources-finalizer.argocd.argoproj.io": prefer a domain-qualified finalizer name including a path (/) to avoid accidental conflicts with other finalizer writers
appproject.argoproj.io/platform created
appproject.argoproj.io/bookstore created
```

<!-- gate: output -->

```text
NAME        AGE
bookstore   1s
default     2m32s
platform    1s
```

The **`bookstore`** project is the tenant. Three choices make it a fence:

- **Destinations are one namespace.** Only `bookstore` on the in-cluster API
  accepts a workload.
- **Cluster-scoped kinds are two.** `Namespace` and `PriorityClass`, the two
  kinds the base ships. Argo CD refuses any other cluster-scoped kind, so a
  tenant cannot create a CRD or a ClusterRole. A kind cannot name an object,
  though: a commit can still name a second Namespace. Name-level control is
  admission's job, in 05.07.
- **Namespaced kinds are an allow-list.** The allow-list lists the sixteen
  kinds the three overlays render, and no Argo kind. A tenant commit cannot
  create an `Application` or an `AppProject`, and that is what stops a
  tenant from rewriting its own fence.
  The Argo Rollouts kinds (`Rollout`, `AnalysisTemplate`) are not in this list,
  and [ch.05](05-progressive-delivery.md) says what adding them would widen.

The **`platform`** project holds the root Application and nothing else. It
may create Application objects in `argocd`, and it allows no cluster-scoped
kind. Only the root creates Applications. The tenant can never do that.

The fence is real only if Argo CD refuses an Application outside it. The
projects page sets the rule: a destination is valid only when an allow rule
permits it and no deny rule rejects it
(<https://argo-cd.readthedocs.io/en/stable/user-guide/projects/>). A child
Application that names a namespace outside `bookstore` is therefore refused.
The platform project lets the root manage Application objects in `argocd` and
nothing else. The reader should prove the first case with the deliberate
failure below. It is a probe Application that targets `kube-system`. Apply it,
then check that its status reports a destination error and that nothing is
synced:

```yaml
# Deliberate failure: the destination is outside the bookstore project.
# repoURL is the placeholder that the project file allows, so only the
# destination is refused. If you replace your-org, replace it in both files.
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: probe-kube-system
  namespace: argocd
spec:
  project: bookstore
  source:
    repoURL: https://github.com/your-org/bookstore.git   # PLACEHOLDER
    targetRevision: main
    path: examples/bookstore/kustomize/overlays/dev
  destination:
    server: https://kubernetes.default.svc
    namespace: kube-system
```

Save it as `probe-application.yaml`, apply it and read its status. If the
status is still empty, run the last command again after a few seconds:

```sh
kubectl apply -f probe-application.yaml
kubectl -n argocd wait application/probe-kube-system \
  --for=jsonpath='{.status.sync.status}'=Unknown --timeout=120s
kubectl -n argocd get application probe-kube-system -o jsonpath='{.status.conditions}{"\n"}'
```

The lab applied a probe Application with the same project and destination
namespace. Its file was not kept, and its repository was the one the project
allows, so only the destination was out of scope. Argo CD refused it at
validation, before any sync:

<!-- gate: output -->

```text
[{"lastTransitionTime":"2026-10-31T03:21:39Z","message":"application destination server 'https://kubernetes.default.svc' and namespace 'kube-system' do not match any of the allowed destinations in project 'bookstore'","type":"InvalidSpecError"}]
```

The status reads `InvalidSpecError`, and the probe's sync status stayed
`Unknown`. The lab removed the probe afterwards. Step 9 removes yours.

> **Not run.** The kind-level refusal, a ClusterRole or a CRD that the project
> does not allow, needs a Git source with that object in it. The first
> recording had none, and neither later recording tested it, so the check is
> still to do. The destination refusal above is what ran.

### 5. Production is a reviewed promotion followed by a sync

The development and staging Applications sync automatically. Production has
no `automated` block. Argo CD still shows the drift, and a platform role runs
the sync after reading the diff:

```sh
grep -n automated examples/bookstore/argocd/apps/*.yaml
```

<!-- gate: output -->

```text
examples/bookstore/argocd/apps/bookstore-dev.yaml:42:    automated:
examples/bookstore/argocd/apps/bookstore-prod.yaml:7:# reviews the diff and syncs prod (no automated sync; see syncPolicy below).
examples/bookstore/argocd/apps/bookstore-prod.yaml:40:  # NO `automated` block, on purpose. Argo CD shows the drift and waits. A
examples/bookstore/argocd/apps/bookstore-staging.yaml:35:    automated:
```

The output is the whole check. Production shows no `automated:` key. The two
comment lines match the word but not the key. The gate that protects prod is
the commit review plus the sync role, and it is not an automation flag.

Why this matters: with `automated`, a commit that reaches the branch is a
deploy within minutes. The branch then becomes the production approval, and a
compromised `main` ships. Upstream describes automated sync, prune and
self-heal in <https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>.
Without an `automated` block, Argo CD syncs only when someone asks it to, and
production keeps that behaviour.

Two properties of the manifest go with it. Production keeps the catalog HPA,
so `ignoreDifferences` on `/spec/replicas` stops Argo from fighting the
autoscaler. And `PruneLast=true` deletes old objects only after the new
revision is healthy.

### 6. Repository credentials: read-only, one per repo

Argo CD reads Git with a credential it stores as a Secret in its own
namespace. Three rules follow.

- **Read-only.** A deploy key with read access, or a GitHub App with
  `contents: read`. A token that can push turns the controller's read path
  into a write path.
- **One per repository.** A credential that reaches every repository lets one
  leak read everything. Scope it to the one repo that the project allows.
- **Not an admin's password.** Whoever can read the Argo namespace's Secrets
  holds every repository credential in it, so that namespace gets the
  strictest RBAC in the cluster.

Add a repository with a read-only credential and the project's `sourceRepos`
list. The first recording added no repository, so this step is **not run**.
The step 6a recording served a repository with no credential at all, so it
does not test one either. Step 6a adds the other control on the Git side: a
check on what the controller accepts from the repository.

### 6a. Refuse commits the project does not trust: GnuPG signatures

**Run it with its script.** The blocks of 6a show what
[labs/07-04-gpg.sh](../examples/security-lab/labs/07-04-gpg.sh) runs, so do not
paste them as they stand.

A commit is the production control plane. Whatever is on the tracked branch
is what the controller renders and applies, so the commit is where a change
is approved or refused. Step 6 sets the Git credential to read-only. That
stops a write through the controller, but it does not stop a malicious commit
that someone merged, or a stolen maintainer account that merges one. A signature
ties a commit to a key the platform chose to trust, and Argo CD can check
that before it renders anything.

Argo CD 3.5 verifies GnuPG signatures on the commits it reads. The older
form is `signatureKeys` on the AppProject. The upstream
[GnuPG page][si-gpg] marks it as deprecated and says it will be removed with
the next major version. This section teaches `signatureKeys` first, because
it is the simpler form, and ends on its replacement, `sourceIntegrity`, which
is the form to use.

This part is a separate recording. It ran on a GitHub Actions runner, on a
kind cluster (tier A), with its own Argo CD and its own Git server in
namespaces named `p07-04-gpg-*`. It does not depend on steps 1 to 9, which
ran on another host. The script is
[`07-04-gpg.sh`](../examples/security-lab/labs/07-04-gpg.sh), the
[run][gpg-run] is linked in the lab header above, and its steps are numbered
10a to 10l in the [transcript](../examples/security-lab/evidence/07-04.txt).
In this chapter, a number with a letter, such as 10h, is always a transcript
step. A plain number is a section.
Run the script only against a kind cluster you own. It refuses any other
context, installs Argo CD, and removes the Argo CD definitions at the end.

#### What Argo CD checks, and what it cannot read

The control has four parts. Each is a separate setting, and each can be set
wrong without the others noticing.

- **The keyring.** Public keys live in the ConfigMap `argocd-gpg-keys-cm`.
  The entry name is the key ID, and the value is the ASCII-armored public
  key. Once a key is imported, Argo CD trusts it. The docs say there is no
  complex trust model, and the imported keys do not need to be signed
  ([GnuPG page][si-gpg]).
- **The project allow list.** The AppProject names the key IDs it accepts, as
  `signatureKeys: [{keyID: <KEYID>}]`. A key in the keyring but not in the
  project is refused. The keyring and the project are two gates.
- **The check.** The repo-server asks Git for the signature status of each
  commit the policy covers (`%G?` and `%GK` from `git rev-list`), against a
  GnuPG keyring at `/app/config/gpg/keys`. For an annotated tag it also runs
  `git verify-tag --raw`. It then compares the key ID with the project's
  list. In head mode it covers only the commit the target revision points
  to, and commits below it are not read ([GnuPG page][si-gpg], and
  [`client.go`][git-client] for the calls).
- **What it cannot read.** The method is GnuPG only. Git can also sign with
  SSH keys (`gpg.format=ssh`, verified against a `gpg.ssh.allowedSignersFile`)
  or with X.509 certificates ([git-config][git-config]). [gitsign][gitsign] is
  the X.509 signer: it sets `gpg.x509.program gitsign` and `gpg.format x509`,
  and gets its certificates from Sigstore. Argo CD 3.5.6 documents GnuPG as
  the only method, and it has no setting for an SSH allowed-signers file or an
  X.509 trust root. So an SSH-signed or gitsign-signed commit cannot satisfy
  the policy. That last step is an inference from the GnuPG-only method,
  because the docs do not say it in those words. Transcript step 10h tests the
  SSH case. gitsign is cited and not run, because it needs a Sigstore
  identity.

Three more limits come from the same docs, and each is cited, not run:
verification covers Git sources only, not Helm or OCI sources; with source
integrity enforced, `argocd app sync --local` no longer works; and
signature verification is not supported for ApplicationSets that use the git
generator with a templated `project` ([source integrity page][si]).

#### Make the keys and a repository that mixes signed and unsigned commits

The lab makes two throwaway GnuPG keys, `p07-04 lab signer` and
`p07-04 lab other`, and one SSH key. All are made on the spot and never
leave the run. Do not use a person's key in a lab. Point GnuPG and Git at
scratch locations first, so the lab never touches your own keyring or Git
configuration:

```sh
work=$(mktemp -d) && cd "$work"
export GNUPGHOME=$(mktemp -d /tmp/p0704gpg.XXXXXX)
chmod 700 "$GNUPGHOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p07-04 lab signer' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p07-04 lab other' rsa3072 sign never 2>/dev/null; echo "exit=$?"
gpg --list-keys --keyid-format long --with-colons 2>/dev/null | awk -F: '/^pub/ {k=$5} /^uid/ {print k, $10}'
ssh-keygen -q -t ed25519 -N '' -C p07-04-lab -f "$work/sshkey"
```

The key IDs change on every run. These are the ones the recorded run made.
The rest of this section writes `<KEYID>` where a manifest needs the signer's
ID, and the recorded IDs where it quotes output:

<!-- gate: output -->

```text
exit=0
# ...
exit=0
# ...
D6574CBB3740A11A p07-04 lab signer
25C6C56BF861A3B5 p07-04 lab other
```

Now the history. The first commit is signed by the signer. The second is not
signed. The third is signed with the SSH key. The fourth is signed by the
other key. Each commit changes one ConfigMap value, so the live ConfigMap
says which commit Argo CD applied:

```sh
SIGNER=$(gpg --list-keys --with-colons 'p07-04 lab signer' | awk -F: '/^pub/ {print $5}')
OTHER=$(gpg --list-keys --with-colons 'p07-04 lab other' | awk -F: '/^pub/ {print $5}')
echo "lab ssh-ed25519 $(cut -d' ' -f2 "$work/sshkey.pub")" > "$work/allowed_signers"
mkdir -p repo/app && cd repo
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
git log --format='%h %G? %s'
git -c gpg.ssh.allowedSignersFile="$work/allowed_signers" log -1 --format='git itself reads the SSH signature on %h: %G?' "$C3"
cd "$work"
```

The `%G?` letter is Git's own verdict: `G` is a good signature and `N` is no
signature. Git cannot read the SSH signature without an allowed-signers
file, and says so. With the file, Git reports `G` for the same commit. The
SSH signature is valid. Argo CD has no way to check it, as transcript step
10h shows below.

<!-- gate: output -->

```text
ecf3af6 G release v4, signed by the other key
error: gpg.ssh.allowedSignersFile needs to be configured and exist for ssh signature verification
da40009 N release v3, signed with an SSH key
ef1a01c N release v2, unsigned
a6d8f32 G release v1, signed by the trusted key
```

<!-- gate: output -->

```text
git itself reads the SSH signature on da40009: G
```

#### Serve the repository from a Pod, and install Argo CD

The lab needs a Git server that the repo-server can read and that nothing
can push to. It runs `git daemon` in a Pod in namespace `p07-04-gpg-git`,
from the Argo CD image, which already carries Git. By default the daemon
enables only the `upload-pack` service, so clients can fetch and cannot push
([git-daemon][git-daemon]). The lab copies the repository into the Pod with
`tar` over `kubectl exec`. A default-deny NetworkPolicy then admits only the
repo-server, on port 9418.

Label the namespaces first. All three are `restricted`: the Argo CD
namespace, the Git namespace, and a third one, `p07-04-gpg-app`, which holds
the deployed ConfigMap and a probe Pod:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-04-gpg-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-04-gpg-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-04-gpg-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The Git server carries the
[baseline](../01-core-workloads/01-pods.md#baseline): no ServiceAccount
token, a numeric non-root user (999, which the Argo CD image declares), the
`RuntimeDefault` seccomp profile, a read-only root filesystem, dropped
capabilities, a memory limit and a writable `/tmp` from an `emptyDir`.
`--export-all` serves every repository under `--base-path`, and `HOME` points
at `/tmp` because the root filesystem is read-only. The image is the same
digest the chart installs below (tag `v3.5.6`):

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: gitd
  namespace: p07-04-gpg-git
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gitd
  namespace: p07-04-gpg-git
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
          image: quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335  # v3.5.6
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
  namespace: p07-04-gpg-git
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
  namespace: p07-04-gpg-git
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-repo-server
  namespace: p07-04-gpg-git
spec:
  podSelector:
    matchLabels:
      app: gitd
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p07-04-gpg-argocd
          podSelector:
            matchLabels:
              app.kubernetes.io/name: argocd-repo-server
      ports:
        - protocol: TCP
          port: 9418
```

Save the namespaces as `namespaces.yaml` and the Git server as `gitd.yaml`.
Apply them, then publish the first commit. `publish` pushes the commit to a
bare repository on the machine and copies that repository into the Pod. The
Git server never receives a push:

```sh
git init -q --bare -b main srv/bookstore.git
publish() {
  git -C repo push -q ../srv/bookstore.git "$1":refs/heads/main || return 1
  tar -C srv -cf - bookstore.git |
    kubectl -n p07-04-gpg-git exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/bookstore.git && tar -xf - -C /srv/git'
}
kubectl apply -f namespaces.yaml
kubectl get ns p07-04-gpg-argocd p07-04-gpg-git p07-04-gpg-app -L pod-security.kubernetes.io/enforce
kubectl apply -f gitd.yaml
kubectl -n p07-04-gpg-git rollout status deploy/gitd --timeout=240s
publish "$C1"
kubectl -n p07-04-gpg-git exec deploy/gitd -- git --git-dir=/srv/git/bookstore.git log --format='%h %s'
kubectl -n p07-04-gpg-git get networkpolicy
```

<!-- gate: output -->

```text
NAME                STATUS   AGE   ENFORCE
p07-04-gpg-argocd   Active   0s    restricted
p07-04-gpg-git      Active   0s    restricted
p07-04-gpg-app      Active   0s    restricted
# ...
a6d8f32 release v1, signed by the trusted key
# ...
NAME                POD-SELECTOR   AGE
allow-repo-server   app=gitd       5s
default-deny        <none>         5s
```

Now Argo CD. The values file pins both images by digest, turns on the
chart's default-deny ingress NetworkPolicy for its own namespace, turns the
dex and notifications components off, keeps the admin account off, and sets
resource limits. The API server runs zero replicas, because nothing here uses
the UI. The repo-server and redis do not mount a ServiceAccount token. The
controller is the one component that calls the Kubernetes API, so it keeps
its token:

```yaml
global:
  image:
    tag: "v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335"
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
    tag: "8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"
  resources:
    requests: {cpu: 20m, memory: 32Mi}
    limits: {memory: 128Mi}
redisSecretInit:
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
```

Save it as `argo-values.yaml`. The chart is the same one step 1 pinned. Pull
it by version and check that the digest matches step 1, then install from
the file you pulled:

```sh
ARGO_CHART=10.11.6
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$ARGO_CHART" -d charts 2>&1 | tee pull.out | tail -2
grep -q "Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6" pull.out || exit 1
helm install argocd charts/argo-cd-10.11.6.tgz -n p07-04-gpg-argocd -f argo-values.yaml --wait --timeout 8m
```

<!-- gate: output -->

```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
```

The `grep` line stops the step before the install if the digest differs.
The lab script does the same: it pulls, compares the digest, exits with
status 2 unless the pull reports the pinned digest, and only then installs
from the pulled file.

Two images run in the install, both pinned by digest, and the
default-deny setting creates five NetworkPolicies in the Argo namespace:

```sh
kubectl -n p07-04-gpg-argocd get pods -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}' | sort -u
kubectl -n p07-04-gpg-argocd get networkpolicy -o name
```

<!-- gate: output -->

```text
docker.io/library/redis:8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763
quay.io/argoproj/argocd:v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335
# ...
networkpolicy.networking.k8s.io/argocd-application-controller
networkpolicy.networking.k8s.io/argocd-default-deny
networkpolicy.networking.k8s.io/argocd-redis
networkpolicy.networking.k8s.io/argocd-repo-server
networkpolicy.networking.k8s.io/argocd-server
```

The lab's `baseline_table` helper (a `kubectl` and `jq` one-liner in the
script) reads the baseline fields of every running container from the API
server. Its output for the two namespaces follows. The controller is the one
Pod with a mounted ServiceAccount token, because it calls the API. The
helper strips the generated hash from each Pod name:

<!-- gate: output -->

```text
POD                              CONTAINER               NONROOT  ROOTFS-RO  ALLOW-PRIVESC  DROP  SECCOMP         SA-TOKEN  MEM-LIMIT
argocd-application-controller-0  application-controller  true     true       false          ALL   RuntimeDefault  true      768Mi
argocd-redis                     redis                   true     true       false          ALL   RuntimeDefault  false     128Mi
argocd-repo-server               repo-server             true     true       false          ALL   RuntimeDefault  false     512Mi
```

<!-- gate: output -->

```text
POD   CONTAINER  NONROOT  ROOTFS-RO  ALLOW-PRIVESC  DROP  SECCOMP         SA-TOKEN  MEM-LIMIT
gitd  gitd       true     true       false          ALL   RuntimeDefault  false     128Mi
```

Next, check the allow rule from both sides. The repo-server reads the
repository over `git://`, which the rule permits. A probe Pod in the third
namespace runs the same `git ls-remote` under `timeout 10`, and the
default-deny policy should drop it:

```sh
GIT_URL="git://gitd.p07-04-gpg-git.svc.cluster.local/bookstore.git"
kubectl -n p07-04-gpg-argocd exec deploy/argocd-repo-server -c repo-server -- git ls-remote "$GIT_URL" | awk '{print substr($1,1,7), $2}'
```

<!-- gate: output -->

```text
a6d8f32 HEAD
a6d8f32 refs/heads/main
```

The probe is a Pod with the same baseline:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe
  namespace: p07-04-gpg-app
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: p07-04-gpg-app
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
      image: quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335  # v3.5.6
      command: ["timeout", "10", "git", "ls-remote", "git://gitd.p07-04-gpg-git.svc.cluster.local/bookstore.git"]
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
```

Apply it as `probe.yaml` and wait until the Pod ends. `timeout` exits with
status 124 when it kills the command:

```sh
kubectl apply -f probe.yaml
kubectl -n p07-04-gpg-app get pod probe -o jsonpath='{.status.phase}{" exit="}{.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
kubectl -n p07-04-gpg-app logs probe
```

<!-- gate: output -->

```text
Failed exit=124
```

The `logs` command printed nothing, so the probe ended by the timeout and not
with an error from the server. That is consistent with the policy dropping
it: one reader, the repo-server, and no other Pod. The run had no control
probe from an allowed Pod in the same namespace, so another cause of the
timeout, such as DNS, is not ruled out. The repo-server reads the same URL
from its own namespace, which is the other half of the check.

#### Add the key, name it in the project, and sync a signed commit

Export each public key with `gpg --armor --export <KEYID>` and put it in the
keyring ConfigMap. The ConfigMap entry name is the key ID and its value is
the armored key. The chart's `configs.gpg.keys` value takes the same map, and
its comment tells you to export keys with `gpg --export --armor`. The lab
patches the live ConfigMap instead. It builds a merge patch with `jq`, then
patches both keys in, the signer and the other key:

```sh
jq -n --arg a "$SIGNER" --arg ak "$(gpg --armor --export "$SIGNER")" \
      --arg b "$OTHER" --arg bk "$(gpg --armor --export "$OTHER")" \
      '{data: {($a): $ak, ($b): $bk}}' > gpg-keys-patch.json
kubectl -n p07-04-gpg-argocd patch configmap argocd-gpg-keys-cm --type merge --patch-file gpg-keys-patch.json
kubectl -n p07-04-gpg-argocd get configmap argocd-gpg-keys-cm -o json | jq -r '.data | keys[]' | wc -l
```

<!-- gate: output -->

```text
configmap/argocd-gpg-keys-cm patched
# ...
2
```

The docs say a key "may take a while" to propagate. The lab polls the
repo-server's keyring, which is at `/app/config/gpg/keys`, until it holds
both keys. In the recorded run the step took about 53 seconds (the
elapsed counter went from 41 s to 94 s across it). The listing reads the
keyring in the repo-server Pod:

```sh
kubectl -n p07-04-gpg-argocd exec deploy/argocd-repo-server -c repo-server -- sh -c "GNUPGHOME=/app/config/gpg/keys gpg --list-keys --keyid-format long $SIGNER $OTHER 2>/dev/null" | grep -E '^(pub|uid)'
```

<!-- gate: output -->

```text
pub   rsa3072/25C6C56BF861A3B5 2026-12-11 [SC]
uid                 [ultimate] p07-04 lab other
pub   rsa3072/D6574CBB3740A11A 2026-12-11 [SC]
uid                 [ultimate] p07-04 lab signer
```

The same two steps from the Argo CD CLI are shown below. They were not run
in the lab. They are cited from the CLI reference for
[`argocd gpg add`][cli-gpg-add] and
[`argocd proj add-signature-key`][cli-proj-sig], and the second is marked
deprecated there, as the form it sets is:

```sh
# Cited, not run. Neither command was executed in the lab.
argocd gpg add --from <file>
argocd proj add-signature-key <PROJECT> <KEYID>
```

Now the AppProject and the Application. The project allows one repository
pattern, one destination, no cluster-scoped kind and one namespaced kind
(ConfigMap), and trusts one key. Write the signer's key ID where `<KEYID>`
is. The Application `release` tracks the `main` branch of the Git server and
deploys the `app` directory to the third namespace:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p07-04-gpg
  namespace: p07-04-gpg-argocd
spec:
  description: Lab project, commits must be signed by one key
  sourceRepos:
    - "git://gitd.p07-04-gpg-git.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p07-04-gpg-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ConfigMap
  signatureKeys:
    - keyID: "<KEYID>"
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: release
  namespace: p07-04-gpg-argocd
spec:
  project: p07-04-gpg
  source:
    repoURL: git://gitd.p07-04-gpg-git.svc.cluster.local/bookstore.git
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: p07-04-gpg-app
```

Save it as `argo-app.yaml` and apply it. The lab uses three small helpers
to keep the steps short, and they are defined below. `look` sets the
annotation `argocd.argoproj.io/refresh=hard`, which asks Argo CD to compare
again, and waits until the status names the commit it was given, whether the
comparison passed or was refused.
`sync_now` starts a sync the way `argocd app sync` does, by setting the
operation on the Application, and waits for it to end. `show` prints the sync
status, the health, the short revision and the conditions of the Application,
then the live ConfigMap version. `show` is the one to read closely, because
the refusals appear in its `conditions` field:

```sh
APP='kubectl -n p07-04-gpg-argocd get application release -o json'
look() {
  local i t0
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n p07-04-gpg-argocd annotate application release argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 40); do
    if $APP | jq -e --arg c "$1" --arg t "$t0" '((.status.reconciledAt // "") >= $t) and ((.status.sync.revision // "") == $c or ((.status.conditions // []) | map((.message // "") | contains($c)) | any))' >/dev/null 2>&1; then
      echo "compared after about $((i * 3)) s"; return 0
    fi
    sleep 3
  done
  echo "not compared in 120 s"
  return 1
}
sync_now() {
  local t0 i ph
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n p07-04-gpg-argocd patch application release --type merge -p '{"operation":{"sync":{}}}' >/dev/null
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
kubectl apply -f argo-app.yaml
kubectl -n p07-04-gpg-argocd get appproject p07-04-gpg -o jsonpath='{.spec.signatureKeys}{"\n"}'
look "$C1"
show
sync_now
show
```

<!-- gate: output -->

```text
appproject.argoproj.io/p07-04-gpg created
application.argoproj.io/release created
# ...
[{"keyID":"D6574CBB3740A11A"}]
```

The first `show` has no sync yet: the Application is `OutOfSync` and
`Missing`, and the ConfigMap does not exist. After `sync_now` the signed
commit is applied. Argo CD ran its check on a commit signed by the trusted
key, found no problem, and rendered it:

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Missing","revision":"a6d8f32","conditions":[]}
ConfigMap release version: none
# ...
{"phase":"Succeeded","message":"successfully synced (all tasks run)"}
# ...
{"sync":"Synced","health":"Healthy","revision":"a6d8f32","conditions":[]}
ConfigMap release version: v1
```

#### Deliberate: three commits Argo CD refuses

The next three steps are deliberate failures. Each one publishes a commit
that breaks the policy, and Argo CD refuses it. The Application's status
carries a `ComparisonError` condition. That is Argo CD's condition type for a
failed comparison in general ([types.go][comparison-error]), so the type
alone says only that the comparison failed. The message holds the reason.
An explicit sync ends in phase `Error` with the same text. The live
ConfigMap keeps its last good value, and the sync status reads `OutOfSync`
while health stays `Healthy`: what runs is untouched, and the new revision is
held back.

For each step the lab runs `publish "$Cn"` and then `look`, `show`,
`sync_now` and `show`. The blocks below keep the first status line, the
phase of the sync, and the ConfigMap line of the last `show`.

**Deliberate: the second commit, `release v2`, is unsigned.** Argo CD
reports `unsigned` with an empty key ID:

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","revision":"ef1a01c","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision ef1a01cc13926682a7f5b8fc07f9c085436098b4 by 'lab <lab>': unsigned (key_id=)"}]}
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision ef1a01cc13926682a7f5b8fc07f9c085436098b4 by 'lab <lab>': unsigned (key_id=)"}
# ...
ConfigMap release version: v1
```

**Deliberate: the third commit, `release v3`, is signed with an SSH key.**
The SSH signature is valid, and Git can verify it with an allowed-signers
file, as above. Argo CD reads only GnuPG, so it reports the same text as for
an unsigned commit. The message does not mention SSH.
Anyone who signs commits with SSH keys must know this before turning the
policy on, because every commit they push is refused:

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","revision":"da40009","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision da400099047b0cf91728dc9f979e2cfb26113c60 by 'lab <lab>': unsigned (key_id=)"}]}
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision da400099047b0cf91728dc9f979e2cfb26113c60 by 'lab <lab>': unsigned (key_id=)"}
# ...
ConfigMap release version: v1
```

**Deliberate: the fourth commit, `release v4`, is signed by the other key.**
That key is in the keyring and the signature is good, but the project does
not list it. Argo CD reports a different reason and names the key:

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","revision":"ecf3af6","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision ecf3af69d80704adb5b245e5281e977435787a4a by 'lab <lab>': signed with unallowed key (key_id=25C6C56BF861A3B5)"}]}
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision ecf3af69d80704adb5b245e5281e977435787a4a by 'lab <lab>': signed with unallowed key (key_id=25C6C56BF861A3B5)"}
# ...
ConfigMap release version: v1
```

Two things follow. The keyring and the project are two gates: adding a key
to `argocd-gpg-keys-cm` does not let that key sign for every project. And
the refusal appears as a condition on the Application, so an alert that
watches only sync status and health shows `OutOfSync` and `Healthy` and says
nothing about why. Read the condition message when you want the reason.

#### Head mode checks one commit; strict mode checks all of them

Now a fifth commit, `release v5`, signed by the trusted key, goes on top of
the three bad ones. Argo CD in head mode checks only the commit the branch
points to. That commit is good, so it syncs, and the content of the unsigned
and wrongly signed commits goes live with it:

```sh
cd repo
sed -i 's/"v4"/"v5"/' app/configmap.yaml
git commit -q -a -S -m 'release v5, signed by the trusted key' && C5=$(git rev-parse HEAD)
cd "$work"
publish "$C5"
look "$C5"
show
sync_now
show
```

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","revision":"5aff247","conditions":[]}
ConfigMap release version: v1
# ...
{"phase":"Succeeded","message":"successfully synced (all tasks run)"}
# ...
{"sync":"Synced","health":"Healthy","revision":"5aff247","conditions":[]}
ConfigMap release version: v5
```

The ConfigMap now says `v5`. The history under it is the one from the start,
with three commits Argo CD refused when each one was the head:

```sh
git -C repo log --format='%h %G? %s'
```

<!-- gate: output -->

```text
5aff247 G release v5, signed by the trusted key
ecf3af6 G release v4, signed by the other key
error: gpg.ssh.allowedSignersFile needs to be configured and exist for ssh signature verification
da40009 N release v3, signed with an SSH key
ef1a01c N release v2, unsigned
a6d8f32 G release v1, signed by the trusted key
```

This is what `signatureKeys` does, and the docs say the legacy form is all
head mode. A control that checks only the head is only as good as the rule
that every merge to the branch is signed. A signed commit on top does not
vouch for what lies below it. Signed merges, enforced by a ruleset on the
branch that requires signed commits, are the other half of the control, and
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md)
covers them.

Source integrity has a `strict` mode that checks the target revision and
every ancestor. The lab converts the project. It removes `signatureKeys`,
which cannot be used together with `sourceIntegrity`, and adds a policy for
the repository with the GnuPG method in `strict` mode and the same trusted
key. Write the signer's key ID where `<KEYID>` is, and save the patch as
`strict-patch.json`:

```json
{"spec":{"signatureKeys":null,"sourceIntegrity":{"git":{"policies":[{"repos":[{"url":"git://gitd.p07-04-gpg-git.svc.cluster.local/*"}],"gpg":{"mode":"strict","keys":["<KEYID>"]}}]}}}}
```

The lab also adds a sixth commit, `release v6`, signed by the trusted key, so
Argo CD has a new revision to compare. Its head is good. Its history is not:

```sh
cd repo
sed -i 's/"v5"/"v6"/' app/configmap.yaml
git commit -q -a -S -m 'release v6, signed by the trusted key' && C6=$(git rev-parse HEAD)
cd "$work"
publish "$C6"
kubectl -n p07-04-gpg-argocd patch appproject p07-04-gpg --type merge --patch-file strict-patch.json
kubectl -n p07-04-gpg-argocd get appproject p07-04-gpg -o json | jq -c '.spec | {signatureKeys, mode: .sourceIntegrity.git.policies[0].gpg.mode}'
look "$C6"
show
sync_now
show
```

<!-- gate: output -->

```text
appproject.argoproj.io/p07-04-gpg patched
# ...
{"signatureKeys":null,"mode":"strict"}
```

Argo CD refuses the signed head because of the history. The message lists the
three bad ancestors, one `GIT/GPG:` line each, in one long JSON string, and
the ConfigMap stays at `v5`. The 3.5.6 [source code][si-src] reports at
most 10 problem commits, so a long bad history does not list in full:

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","revision":"938dea9","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision ecf3af69d80704adb5b245e5281e977435787a4a by 'lab <lab>': signed with unallowed key (key_id=25C6C56BF861A3B5)\nGIT/GPG: Failed verifying revision da400099047b0cf91728dc9f979e2cfb26113c60 by 'lab <lab>': unsigned (key_id=)\nGIT/GPG: Failed verifying revision ef1a01cc13926682a7f5b8fc07f9c085436098b4 by 'lab <lab>': unsigned (key_id=)"}]}
ConfigMap release version: v5
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision ecf3af69d80704adb5b245e5281e977435787a4a by 'lab <lab>': signed with unallowed key (key_id=25C6C56BF861A3B5)\nGIT/GPG: Failed verifying revision da400099047b0cf91728dc9f979e2cfb26113c60 by 'lab <lab>': unsigned (key_id=)\nGIT/GPG: Failed verifying revision ef1a01cc13926682a7f5b8fc07f9c085436098b4 by 'lab <lab>': unsigned (key_id=)"}
# ...
ConfigMap release version: v5
```

The forms compare as follows. The `signatureKeys` row is head mode and is
deprecated. The two `sourceIntegrity` rows are the supported form. The head
row for `sourceIntegrity` was not run:

| Form | Mode | What it checks | Transcript step |
|---|---|---|---|
| `signatureKeys` | head (deprecated) | the branch head commit | 10f to 10j |
| `sourceIntegrity` | head | the same single commit | not run |
| `sourceIntegrity` | strict | the target and every ancestor | 10k |

An old unsigned history does not have to be rewritten. The way out is a
signed seal commit, made like this:

```sh
git commit --signoff --gpg-sign --trailer="Argocd-gpg-seal: <justification>"
```

The seal states that a person reviewed everything below it. Verification in
`strict` mode stops at the most recent seal on each branch, so the history
below it is not read ([GnuPG page][si-gpg]). Chapter 18.09 runs a seal
commit in its own lab. This section does not repeat it.

The lab's last step (transcript step 10l) removes everything it made, in the
order of step 9 and with the same reason for it: the chart keeps its custom
resource definitions when you uninstall it. A lab helper, `wait_gone`, polls
until no namespace named `p07-04-gpg-*` is left. Then the lab counts what
remains:

```sh
kubectl -n p07-04-gpg-argocd delete application release --wait=false
helm uninstall argocd -n p07-04-gpg-argocd --wait --timeout 3m
kubectl delete ns p07-04-gpg-argocd p07-04-gpg-git p07-04-gpg-app --wait=false
kubectl get crd -o name | grep 'argoproj\.io' | xargs kubectl delete --wait=false
wait_gone
echo "argoproj CRDs left: $(kubectl get crd -o name | grep -c 'argoproj\.io')"
echo "ClusterRoles left from the chart: $(kubectl get clusterrole -o name | grep -c argocd)"
```

The run found no namespace, no definition and no chart ClusterRole left:

<!-- gate: output -->

```text
p07-04-gpg namespaces left: 0
# ...
argoproj CRDs left: 0
# ...
ClusterRoles left from the chart: 0
```

#### Cited, not run

> **Not run.** The lab did not execute these, and each rests on the cited
> upstream source.
>
> - The `argocd gpg add` and `argocd proj add-signature-key` commands, and
>   the UI form of the key import ([CLI reference][cli-gpg-add]).
> - The chart value `configs.gpg.keys` as the way to load keys at install
>   time. It is documented in the chart's values, and the lab patched the
>   live ConfigMap instead.
> - A gitsign-signed commit. gitsign needs a Sigstore identity, so the claim
>   that Argo CD 3.5.6 cannot read it rests on the GnuPG-only method
>   ([gitsign][gitsign]) and on the inference stated above.
> - `sourceIntegrity` in `head` mode, and `none` mode.
> - A seal commit under `strict` mode. This lab did not make one.
>   [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md)
>   runs it.
> - Signed merges on the Git host: the branch ruleset that makes the
>   "every merge is signed" rule true.

### 7. Drift and rollback: a commit is the only fix

With `selfHeal` on, a manual `kubectl edit` is reverted at the next
reconciliation, because Git is the truth. That is the feature. With
`selfHeal` off, a hand edit made with `kubectl patch` was still there 30 s
later (11i). It was reverted only after `selfHeal` was turned on. The cost of
the feature is that an incident mitigation done by hand disappears quietly.
The rule is to write the mitigation into Git as a commit, then let the loop
deploy it.

Rollback is `git revert`. The revert is a new commit, the loop reconciles it,
and the repository and the cluster never disagree. Argo keeps its own history
of synced revisions, and `argocd app rollback` can go back to one, but only
with automated sync off. With automated sync on, rollback cannot be performed
([automated sync][auto-sync]). The durable record is still Git, so prefer the
revert.

> **Not run.** The revert and self-heal were measured: the revert in 7a, and
> drift in 11i, where the hand edit stayed with `selfHeal` off and was
> reverted with it on. `argocd app rollback` was not run. Its mechanism is
> upstream behaviour, and it is cited above.

### 7a. Deliberate: a sync that fails

**Run it with its script.** The blocks of 7a show what
[labs/07-04-teach.sh](../examples/security-lab/labs/07-04-teach.sh) runs, so do
not paste them as they stand.

This recording fails a sync on purpose, fixes it with `git revert`, and times
each way the fix reaches the cluster. The steps are 11a to 11j in the
[transcript](../examples/security-lab/evidence/07-04.txt).

The Application syncs automatically with `prune`. It has no `selfHeal` and no
`retry` block, and it deploys into a namespace labelled `restricted`. The next
commit moves the ConfigMap from v1 to v2 and adds a Pod named `smoke` with no
`securityContext` (11a, 11b).

Read an Application with three commands: its status, its last operation and
the result for each resource. They are the `jq` forms that the lab script's
`show` and `results` helpers run. `wants` is the commit Argo CD last compared
against, and `operationRevision` is the commit the last operation synced:

```sh
kubectl -n argocd get application <app> -o json | jq -c \
  '{sync: .status.sync.status, health: .status.health.status,
    wants: .status.sync.revision[0:7]}'
kubectl -n argocd get application <app> -o json | jq -c \
  '.status.operationState | {phase,
    operationRevision: (.syncResult.revision // .operation.sync.revision)[0:7],
    retryCount, message}'
kubectl -n argocd get application <app> -o json | jq -r \
  '.status.operationState.syncResult.resources[]?
   | "\(.kind)/\(.name) \(.status // "-"): \(.message // "")"'
```

The sync was partly applied. Right after that commit, the status was
`OutOfSync` and `Healthy`, and the operation was `Running` with a retry count
of one. Its message ends `Retrying attempt #1 at 9:56PM.` and names the
PodSecurity refusal. The ConfigMap already said v2. The results list each
resource on its own line, and `Pod/smoke` is marked `SyncFailed`. `SyncFailed`
is the result of one resource, while the operation is `Running` and later
`Failed`. The dry run before apply is client-side
([`sync_context.go`][sync-context]), so the admission check refused the Pod
only at apply time, after other objects had gone in. Health stayed `Healthy`,
because health is a separate signal from sync.

<!-- gate: output -->

```text
{"sync":"OutOfSync","health":"Healthy","wants":"f473d36"}
# ...
ConfigMap release version: v2
```

<!-- gate: output -->

```text
ConfigMap/release Synced: configmap/release configured
Pod/smoke SyncFailed: pods "smoke" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "smoke" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "smoke" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "smoke" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "smoke" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

Automated sync does not retry the same commit forever. The default retry
limit is 5 ([`appcontroller.go`][app-ctrl]). With the default backoff of 5 s,
factor 2 and a 3 minute cap ([`application_defaults.go`][app-defaults]), the
controller waits 10, 20, 40, 80 and 160 s, because it computes each wait from
the retry count after incrementing it. That is 310 s, which matches the
measurement (11c, 11d). The time in the `Retrying attempt #N at ...` message
is computed before the increment, so it is earlier than the real retry. The
lab cut the long message to its two ends:

```sh
kubectl -n argocd get application <app> -o json | jq -r \
  '.status.operationState.message | .[0:60] + " [...] " + .[-60:]'
```

<!-- gate: output -->

```text
one or more synchronization tasks completed unsuccessfully,  [...] .type to "RuntimeDefault" or "Localhost") (retried 5 times).
```

The operation ended `Failed`, with `(retried 5 times).` at the end of its
message, and the `SyncError` condition named the commit that failed. Automated
sync does not try that commit again ([automated sync][auto-sync]). The fix is
`git revert`. The table shows how long the cluster took to reach the revert:

| Application state at the revert | Revert synced after | Step |
| ------------------------------- | ------------------- | ---- |
| Automated, retries finished     | 2 s                 | 11c  |
| Automated, still retrying       | 310 s               | 11d  |
| Automated, `retry.refresh: true`| 21 s                | 11e  |
| Manual policy                   | Not until a sync    | 11f  |

With the retries finished, neither `selfHeal` nor a manual sync was needed.
While the old operation was still retrying, the revert waited for it. `wants`
pointed at the revert, and `operationRevision` still named the bad commit
(11d). With `retry.refresh: true` (11e), the next retry takes the newest
commit. Set `limit` with it. A `retry` block replaces the default one, so
`retry: {refresh: true}` alone has a limit of 0 and never retries
([`appcontroller.go`][app-ctrl]). The lab patched
`{"limit":5,"refresh":true}`. With a manual policy (11f), the bad commit ended
`Failed` at once, with no retry, and the app stayed `OutOfSync` after the
revert until a manual sync ran. The lab started that sync by patching the
Application with `{"operation":{"sync":{}}}`, not with `argocd app sync`.
That Application had no retry block. `argocd app sync` and the UI copy
`spec.syncPolicy.retry` into a manual sync
([`application.go`][app-server]), so `bookstore-prod`, which sets `limit: 5`,
would retry a failed manual sync. The lab did not run that case; its patch on
`.operation` does not copy the block.

The two timings depend on when the revert lands. 11d reverted after retry 1
was scheduled, 11e after retry 2. With `refresh: true` the revert waits only
for the next retry, which was about 20 s away here and can be 160 s with the
default backoff.

The shipped dev and staging Applications set `refresh: true` with their
`limit: 5`. `bookstore-prod` leaves it off, so that a retry of a reviewed sync
cannot pick up a newer commit that nobody reviewed. To stop a retrying
operation now, terminate it with `argocd app terminate-op <app>`
([`terminate-op`][term-op]). While it runs, the API server refuses a new sync
([`argo.go`][argo-util]). The lab did not run `terminate-op`.

The lab forced a hard refresh after each publish, with the
`argocd.argoproj.io/refresh=hard` annotation. Without one, the Application
waits for the next poll, which by default is every 120 s plus up to 60 s of
jitter ([automated sync][auto-sync]). The lab did not measure that wait.

Two traps follow a revert. A Service with port 70000 is refused by the API
server. After its revert the app showed `Synced` with no new sync, because the
Service had never been created. `operationState` still said `Failed`, because
that was the last operation. Compare `operationRevision` with `wants` to tell
them apart (11g). The second trap is a ConfigMap whose manifest puts a field
named `datta` where `data` belongs. It synced as `Succeeded`, with no data.
The policy was manual by then, because 11f turned automated sync off, and
only a sync with `prune` removed the ConfigMap (11g).

```sh
kubectl -n p07-04-sync-app get cm typo -o json | jq -c '{data}'
```

<!-- gate: output -->

```text
{"data":null}
```

Not every refusal is a `SyncFailed`. In 11h a Deployment breaks the
`restricted` rules, and the sync still ends `Succeeded`. The Application shows
`Degraded` health, and the refusal sits in the Deployment's `ReplicaFailure`
condition. The lab set `progressDeadlineSeconds: 30` on that Deployment, and
health turned `Degraded` 29 s after the sync ended. The Kubernetes default is
600 s. Until the deadline passes, health reads `Progressing`, so read the
`ReplicaFailure` condition rather than waiting for `Degraded`:

```sh
kubectl -n p07-04-sync-app get deploy web -o json | jq -r '.status.conditions[] | select(.type == "ReplicaFailure") | .message' | cut -c1-200
```

<!-- gate: output -->

```text
pods "web-69c9556c7d-wnrvz" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "web" must set securityContext.allowPrivilegeEscalation=false), unrestr
```

<!-- gate: output -->

```text
{"sync":"Synced","health":"Degraded","wants":"178bb70"}
{"phase":"Succeeded","operationRevision":"178bb70","retryCount":null,"message":"successfully synced (all tasks run)"}
```

The admission rules are in [01.01](../01-core-workloads/01-pods.md#baseline)
and [05.02](../05-security/02-pod-security.md), so this section does not
repeat them. Drift is measured in 11i, and section 7 reports it.

> **Not run.** The lab did not execute these.
>
> - The `argocd` CLI (`app get`, `app sync`, `app terminate-op`,
>   `app rollback`). The lab used
>   `kubectl`. That rollback is unavailable with automated sync rests on the
>   [automated sync][auto-sync] page.
> - A commit picked up without the forced refresh. The polling interval is the
>   documented one.
> - An explanation for why the misspelled ConfigMap field was accepted.

### 8. Sync waves and hooks: the migration runs before the app

[ch.01](01-packaging-helm.md)'s chart ran the schema migration as a Helm hook.
Argo CD orders a sync with waves and hooks, set as annotations on the object:

```yaml
metadata:
  annotations:
    argocd.argoproj.io/hook: PreSync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
    # or order ordinary objects with a wave; lower runs first:
    # argocd.argoproj.io/sync-wave: "-1"
```

A `PreSync` Job runs to completion before the objects in the same sync. The
base applies its migration Job as an ordinary object, and the migration is
idempotent, so this is not required for correctness. It is the idiomatic way
to guarantee the order under Argo CD. This fragment is not applied, so it has
no `kind:`.

**Check your work.** From the repository root, `make lab-check CH=07.04` tells
you which points of this lab are done and which are not yet. It covers steps 1
to 4, so run it before step 9, which removes what it reads.

### 9. Clean up what the install left

The chart installs the CRDs first. Delete the Applications and the two
AppProjects while the controller still runs, because it has to clear their
finalizers. Then remove the install, the CRDs it left and the namespace.
Deleting the CRDs deletes every Application in the cluster, so run this only on
a cluster where Argo CD is yours alone.

```sh
kubectl delete -n argocd applications.argoproj.io --all --timeout=120s
kubectl delete -n argocd -f examples/bookstore/argocd/00-appproject.yaml --timeout=120s
helm uninstall argocd -n argocd
kubectl delete crd applications.argoproj.io appprojects.argoproj.io applicationsets.argoproj.io
kubectl delete namespace argocd
```

Keep that order. Once the controller is gone, an object with the Argo finalizer
never clears, and the CRD and namespace deletes hang. The lab hit exactly
that. It removed the
finalizer with `kubectl patch ... --type merge -p '{"metadata":{"finalizers":null}}'`,
on its own objects only, and then the deletes finished.

## How it works under the hood

- **The components and their jobs.** The **api-server** serves the API, UI
  and CLI, and enforces Argo's RBAC. The **repo-server** clones Git and renders
  the source, which for the Bookstore is `kustomize build` (the
  [ch.02](02-packaging-kustomize.md) pipeline), or `helm template` for a Helm
  source. The **application-controller** is the reconcile loop: it compares
  rendered desired state with live, computes a diff, syncs when they differ,
  and reports sync status and health. **redis** caches rendered manifests.
  **dex** is optional SSO, and this chapter turns it off in favour of OIDC
  direct.
- **The reconcile loop.** Every few minutes, and on a webhook, the controller
  fetches the target revision, renders it, and compares it with live. It
  compares structured objects and ignores fields the server defaults. It
  applies a difference when `syncPolicy.automated` is set. `selfHeal: true`
  also re-applies when live drifts, which is what reverts a manual edit, and
  `prune: true` deletes live objects that Git no longer declares.
- **Why a deterministic source matters.** [ch.02](02-packaging-kustomize.md)
  built the overlays to render deterministically, with the default RootOnly
  loader and a vendored base. A non-deterministic render would diff against
  itself every loop, which is permanent false `OutOfSync`. A source that needs
  loader flags would fail in the repo-server as it fails in `kubectl apply -k`.
- **`Application` versus `AppProject`.** An **Application** is one
  source-to-destination reconciliation unit. An **AppProject** is the trust
  boundary a set of Applications runs inside: allowed repositories,
  destinations, cluster and namespaced kinds, and project roles. The
  controller refuses any Application that strays outside its project.
- **Why an allow-list, not a deny-list.** A deny-list fails open: any kind
  that is not on it is allowed, including the next kind a CRD adds. An
  allow-list fails closed, so a new kind stays refused until someone lists it.
  The cost is maintenance. An overlay change that adds a kind is also an
  AppProject change, and the sixteen kinds above are the set the three
  overlays render today.
- **Why the root belongs to its own project.** The root syncs a directory of
  Application manifests. Whoever can commit to that directory chooses every
  child's project and source. If the tenant project could create Applications,
  a tenant commit could create one in project `default`, which allows
  everything. The `platform` project is the only one that creates Applications,
  and the protection of `argocd/apps/` is the trust anchor. In the same repo as
  the tenant, use CODEOWNERS and a ruleset that requires platform review. In
  production, move that path to a repository the tenant cannot write to.
- **ApplicationSet.** An ApplicationSet is a controller that turns a generator
  into many Applications. It is another write path that creates Application
  objects, so it needs the same project fence. This chapter sets its replicas
  to zero, since nothing uses it.
- **Sync waves and hooks.** Argo orders a sync by wave (ascending) and by the
  PreSync, Sync and PostSync phases. This is the Argo form of
  [ch.01](01-packaging-helm.md)'s migration hook.
- **Health and status.** Sync status ("does live equal Git?") and health ("is
  what runs OK?") are separate, and both are surfaced. A Deployment is Healthy
  when its rollout completes.
- **Signature verification.** The repo-server holds a GnuPG keyring at
  `/app/config/gpg/keys`, which Argo CD rebuilds from `argocd-gpg-keys-cm`
  on each restart. When a project requires signatures, the repo-server reads
  the signature status of each covered commit from Git (`git rev-list` with
  `%G?` and `%GK`, and `verify-tag --raw` for an annotated tag) and compares
  the key ID with the policy ([`client.go`][git-client]). A refused revision
  is not applied, and the refusal lands on the Application as a
  `ComparisonError` condition that names the commit and the reason. A key
  patched into the ConfigMap reached the keyring about 53 seconds later in
  transcript step 10e, and the docs say it may take a while.

## Production notes

> **In production: never commit plaintext Secrets.** The prod overlay deletes
> the demo `db-credentials`. A Secret of the same name is supplied out of band
> by Sealed Secrets, SOPS or External Secrets Operator. Plaintext in Git is
> plaintext in the control plane for as long as the history exists.

> **In production: separate the config repo from the app repo.** CI commits
> digests to the config repo without touching code. Production config then
> needs its own approval path, and the root's path lives where the tenant
> cannot write.

> **In production: SSO and groups, not accounts.** Map every group to a role,
> keep `policy.default` empty, and run the `argocd admin settings rbac can`
> checks in step 3 in CI, so a policy edit that loosens access fails the
> build.

> **In production: multi-cluster and progressive sync.** One Argo CD can manage
> many clusters. An ApplicationSet with a cluster generator and a progressive
> sync strategy rolls a change cluster by cluster, which is the fleet-level
> analogue of [ch.05](05-progressive-delivery.md)'s canary.

> **In production: disaster recovery is "re-point Argo at Git".** Recovering a
> lost cluster is: create a cluster, install Argo CD from the pinned chart,
> apply the two AppProjects and the root, and wait. Git is the source of truth.
> Stateful data, such as the postgres volume, still needs its own backup
> ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).

> **In production: sign at merge, and verify the head and the history.** Let
> the merge path sign commits with a key the platform controls, and keep the
> allow list to those keys and nothing else. The Argo CD docs show GitHub's
> web-flow signing key, `4AEE18F83AFDEB23`, as their example of a key to
> import. Once the history is clean, use `sourceIntegrity` in `strict` mode
> with a seal commit, and not `signatureKeys`, which checks only the head and
> is deprecated. Keep the private signing key out of the cluster: the keyring
> needs only the public half. The lab key was throwaway, and this chapter does
> not show how to store a real one.

## Quick Reference

```sh
# Pin and install Argo CD, with the local admin disabled
helm show chart oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6
kubectl create namespace argocd
kubectl label namespace argocd pod-security.kubernetes.io/enforce=restricted
helm install argocd oci://ghcr.io/argoproj/argo-helm/argo-cd@sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6 \
  -n argocd -f argocd-values.yaml --wait

# Fence, then bootstrap (platform applies both; no tenant credential)
kubectl apply -n argocd -f examples/bookstore/argocd/00-appproject.yaml
kubectl apply -n argocd -f examples/bookstore/argocd/01-app-of-apps.yaml

# Operate
argocd app list
argocd app diff bookstore-prod                # desired (Git) vs live
argocd app sync bookstore-prod                # a platform role, after review
argocd app terminate-op bookstore-prod        # stop an operation that is still retrying
kubectl -n argocd exec deploy/argocd-server -- \
  argocd admin settings rbac can role:bookstore-syncer sync applications bookstore/bookstore-prod \
  --namespace argocd
argocd app history bookstore-dev              # rollback = git revert, not this
kubectl -n argocd get application <app> -o json | jq -c '.status.operationState | {phase, retryCount, message}'
git revert --no-edit <sha>                    # the fix: a new commit that the loop syncs

# Verify signatures before sync (GnuPG, strict mode)
gpg --armor --export <KEYID>                  # the public key for the keyring
kubectl -n argocd patch configmap argocd-gpg-keys-cm --type merge \
  --patch-file gpg-keys-patch.json            # entry name = key ID
# AppProject: sourceIntegrity.git.policies[].gpg.mode: strict, keys: [<KEYID>]
```

The production Application's `spec`: a project, a source, and no `automated`
block. The full object is in
[`apps/bookstore-prod.yaml`](../examples/bookstore/argocd/apps/bookstore-prod.yaml).

```yaml
spec:
  project: bookstore                              # the tenant fence
  source:
    repoURL: https://github.com/your-org/bookstore.git
    targetRevision: main
    path: examples/bookstore/kustomize/overlays/prod
  destination: { server: https://kubernetes.default.svc, namespace: bookstore }
  syncPolicy:
    syncOptions: [ CreateNamespace=false, PruneLast=true ]   # no automated
  ignoreDifferences:                              # the HPA owns replicas
    - { group: apps, kind: Deployment, name: catalog, jsonPointers: [ /spec/replicas ] }
```

Checklist:

- [ ] The chart is pinned by digest, and the install is labelled `restricted`
      and confirmed on a live cluster.
- [ ] `admin.enabled: false`, SSO on, `policy.default` empty, groups mapped to
      roles.
- [ ] The controller's ClusterRole is wide. Section 2 records it as an accepted
      risk for the lab install only, with its expiry.
- [ ] Two AppProjects: the tenant holds no Argo kinds and an allow-list of
      namespaced kinds; the platform owns the root.
- [ ] The root's path is protected by review, and the tenant cannot write to it.
- [ ] Prod has no `automated` block; dev and staging do.
- [ ] Repository credentials are read-only and scoped to one repository.
- [ ] No plaintext Secret in Git.
- [ ] The project verifies signatures in `strict` mode from a seal commit,
      with the trusted keys in `argocd-gpg-keys-cm`.
- [ ] Automated apps that retry set `retry.limit` and `retry.refresh: true`
      together, so a revert is not held behind the retries.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **A developer on the `bookstore-developers` group can sync dev. Name the three policy lines that let that happen, and say which line stops them syncing prod.**
    <details><summary>Show answer</summary>

    The three lines are the grant `g, bookstore-developers, role:bookstore-syncer`, the read line `p, role:bookstore-syncer, applications, get, bookstore/*, allow` that lets the group see the Applications, and the dev sync line `p, role:bookstore-syncer, applications, sync, bookstore/bookstore-dev, allow`. No line permits a sync of prod: prod is not in any sync line for that role. The absence is the control: `policy.default` is empty, so an action with no matching line is denied.

    </details>

2. **An operator runs `kubectl edit deployment catalog -n bookstore` at 2am to stop an incident. Dev has `selfHeal: true`. What happens at the next reconcile, and why is that both good and a risk?**
    <details><summary>Show answer</summary>

    The controller sees live differ from Git and reverts the edit. The good part is that the cluster stays the way Git says. The risk is that the mitigation disappears without a record, in the middle of an incident. The fix is to commit the mitigation first, then let the loop deploy it. Upstream describes self-heal in the auto-sync page.

    </details>

3. **The HPA on catalog sets `spec.replicas` to 5, and Git says 3. Without `ignoreDifferences`, what happens?**
    <details><summary>Show answer</summary>

    Argo and the autoscaler fight. Argo resets the count to 3, the HPA sees load and sets it back to 5, and the loop never settles. `ignoreDifferences` on `/spec/replicas` hands that one field to the HPA and leaves the rest of the object under Git.

    </details>

4. **A tenant commits an Application manifest into `argocd/apps/` that names project `default` and a repo of the tenant's choice. Why does the tenant project not stop it, and what does?**
    <details><summary>Show answer</summary>

    The `bookstore` project forbids creating Application objects, but the root syncs `argocd/apps/` from the `platform` project, which may create them. The root is the one that creates the child. The only control is who can commit to that path: CODEOWNERS and a ruleset that requires platform review, or a separate repo the tenant cannot write to. A deny-list in the tenant project cannot close this, which is why the project is an allow-list.

    </details>

5. **Argo's own ClusterRole grants `*` on `*`. Does the AppProject fence reduce that? Say what each fence limits.**
    <details><summary>Show answer</summary>

    No. The AppProject limits what Git may ask the controller to write: destinations, cluster and namespaced kinds, and which Argo kinds a tenant can create. The ClusterRole limits what a compromised controller can do, and it stays wide here. Narrowing it through `controller.clusterRoleRules` is a separate control, with its own test. Section 2 records the accepted risk and its expiry.

    </details>

6. **A commit signed with your SSH signing key is pushed to the branch Argo
   CD tracks, and the project requires a signature. What does Argo CD do, and
   why?**
    <details><summary>Show answer</summary>

    It refuses the commit and reports `unsigned (key_id=)` on the Application,
    as transcript step 10h did, and a sync of it ends in phase `Error`. Argo CD
    verifies only GnuPG signatures against its keyring. The 3.5.6 docs list
    GnuPG as the only method, and there is no setting for an SSH
    allowed-signers file, so the SSH signature does not count, however valid it
    is. Git itself verifies it once it has that file, as the lab showed.

    </details>

7. **The head of the branch is signed by a trusted key. The three commits
   before it are not. Does `signatureKeys` sync it? Does `strict` mode? What
   fixes the history without rewriting it?**
    <details><summary>Show answer</summary>

    `signatureKeys` is head mode, so it syncs the head and the unsigned content
    goes live, as transcript step 10j showed. `strict` mode refuses it and
    names the three bad ancestors, as transcript step 10k showed. A signed seal
    commit with an `Argocd-gpg-seal` trailer fixes the history without a
    rewrite, because verification stops at the most recent seal. Chapter 18.09
    runs one.

    </details>

8. **You reverted a bad commit while its sync was still retrying. The app is not on the fix. Why, and what shortens the wait?**
    <details><summary>Show answer</summary>

    The operation that is running still targets the bad commit, and its retries
    keep that revision. The revert waits for the operation to end. In the lab,
    with the default retry policy, the revert synced 310 s after it was
    published (11d). Setting `retry.refresh: true`, together with a `limit`,
    lets the next retry take the newest commit, and the revert then synced in
    21 s (11e). That revert landed after retry 2, about 20 s before the next
    one; later in the sequence the wait can be 160 s. `argocd app terminate-op`
    stops the running operation at once; the lab did not run it.

    </details>

9. **A sync shows `Succeeded`, but no Pod runs. Where do you look?**
    <details><summary>Show answer</summary>

    Look at health and at the Deployment, not at the sync phase. `Succeeded`
    only means the objects were applied. In 11h the Application was `Degraded`,
    and the Deployment's `ReplicaFailure` condition held the PodSecurity
    refusal. Check that condition first, then the namespace's Pod Security
    labels, which [05.02](../05-security/02-pod-security.md) covers.

    </details>

## Further reading

- **_Argo CD Up & Running_ (O'Reilly).** The primary reference for the App,
  Project and sync model, RBAC, and App-of-Apps and ApplicationSet at scale.
- **Rosso et al., _Production Kubernetes_, ch.11, Building Platform Services.**
  GitOps as the delivery interface of an internal platform.
- Argo CD docs: <https://argo-cd.readthedocs.io/en/stable/>. The sections used
  here are declarative setup
  (<https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/>),
  RBAC (<https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/>), user
  management (<https://argo-cd.readthedocs.io/en/stable/operator-manual/user-management/>),
  projects (<https://argo-cd.readthedocs.io/en/stable/user-guide/projects/>),
  auto-sync (<https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>)
  and sync waves (<https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/>).
- The GitOps principles from the CNCF OpenGitOps project: <https://opengitops.dev/>.
- Argo CD, Source Integrity Verification, the `sourceIntegrity` field that
  step 6a ends on:
  <https://argo-cd.readthedocs.io/en/stable/user-guide/source-integrity/>.
- Argo CD, Git GnuPG verification, the method, the modes and the seal commit:
  <https://argo-cd.readthedocs.io/en/stable/user-guide/source-integrity-git-gpg/>.
- git-config, the `gpg.*` settings, including `gpg.format`:
  <https://git-scm.com/docs/git-config>. git-daemon, which serves
  `upload-pack` only by default: <https://git-scm.com/docs/git-daemon>.
- gitsign, the X.509 signer that Argo CD does not read:
  <https://github.com/sigstore/gitsign>.
- Kubernetes, Pod Security Admission, the admission check that refused the
  `smoke` Pod in section 7a:
  <https://kubernetes.io/docs/concepts/security/pod-security-admission/>.

[si]: https://argo-cd.readthedocs.io/en/stable/user-guide/source-integrity/
[si-gpg]: https://argo-cd.readthedocs.io/en/stable/user-guide/source-integrity-git-gpg/
[git-config]: https://git-scm.com/docs/git-config
[git-client]: https://github.com/argoproj/argo-cd/blob/v3.5.6/util/git/client.go
[si-src]: https://github.com/argoproj/argo-cd/blob/v3.5.6/util/sourceintegrity/source_integrity.go
[git-daemon]: https://git-scm.com/docs/git-daemon
[gitsign]: https://github.com/sigstore/gitsign
[cli-gpg-add]: https://argo-cd.readthedocs.io/en/stable/user-guide/commands/argocd_gpg_add/
[cli-proj-sig]: https://argo-cd.readthedocs.io/en/stable/user-guide/commands/argocd_proj_add-signature-key/
[comparison-error]: https://github.com/argoproj/argo-cd/blob/v3.5.6/pkg/apis/application/v1alpha1/types.go
[gpg-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48877651891
[sync-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51179712676
[auto-sync]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/auto_sync.md
[sync-context]: https://github.com/argoproj/argo-cd/blob/v3.5.6/gitops-engine/pkg/sync/sync_context.go
[app-ctrl]: https://github.com/argoproj/argo-cd/blob/v3.5.6/controller/appcontroller.go
[app-defaults]: https://github.com/argoproj/argo-cd/blob/v3.5.6/pkg/apis/application/v1alpha1/application_defaults.go
[app-server]: https://github.com/argoproj/argo-cd/blob/v3.5.6/server/application/application.go
[argo-util]: https://github.com/argoproj/argo-cd/blob/v3.5.6/util/argo/argo.go
[term-op]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/commands/argocd_app_terminate-op.md
