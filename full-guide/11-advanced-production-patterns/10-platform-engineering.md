# 10: Platform engineering

> The internal-developer-platform thesis: dev teams want a **paved road**, not
> raw Kubernetes: platform engineering = productise the cluster (**self-service
> + guardrails**); "platform as a product" / Team Topologies; the **golden
> path**. **Crossplane** as the control-plane-for-infra (`Provider` /
> `ProviderConfig` / **CompositeResourceDefinition (XRD)** / **Composition** /
> **Claim**, and the v2 namespaced-XR model that supersedes the Claim term;
> reconcile-to-target via the Kubernetes API; ties [Part 10](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md)
> cloud-identity + the operator pattern [ch.02](02-operator-development.md));
> **Backstage** (software catalog, **scaffolder / software templates**,
> TechDocs, plugins); **Score** / portable workload spec; the
> self-service-with-guardrails stack = everything the guide already built made
> consumable: PSA-restricted (Part 05) + RBAC (Part 05) + ResourceQuota/
> LimitRange (Part 01/08) + NetworkPolicy (Part 02) + policy (Part 05 ch.07
> Kyverno / [ch.01](01-admission-webhooks.md)) + GitOps (Part 07) +
> ApplicationSet ([ch.06](06-multi-cluster-and-fleet.md)) + the BookstoreTenant
> operator ([ch.02](02-operator-development.md)), assembled into a "request a
> Bookstore environment" golden path; metrics that matter (DORA / adoption /
> cognitive load); build-vs-buy (Backstage vs commercial IDPs) & "don't build a
> platform nobody asked for"; applied by installing **Crossplane** (pinned
> Helm, own ns) and shipping a tiny **XRD + Composition + Claim** that
> provisions a **guarded namespace** (RBAC + Quota + NetworkPolicy + PSA
> labels): the paved-road primitive for a Bookstore tenant, plus the
> conceptual Backstage software-template flow, in the new
> [`examples/bookstore/platform/`](../examples/bookstore/platform/) tree.
>
> A closing section, [Measuring the road with the DORA
> metrics](#measuring-the-road-with-the-dora-metrics), computes the four DORA
> delivery metrics from Git history and from an Argo CD Application's revision
> history and health.

**Estimated time:** ~60 min read · half-day hands-on
**Prerequisites:** [Part 11 ch.02](02-operator-development.md): operator pattern Crossplane composes with · [Part 11 ch.06](06-multi-cluster-and-fleet.md): ApplicationSet delivery for the paved road · [Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md): Kyverno guardrails inside the paved road
**You'll know after this:** • articulate the "platform as a product" thesis and the golden-path mental model · • author a Crossplane XRD + Composition + Claim that provisions a guarded namespace · • compare Crossplane / Backstage / Score and where each fits the IDP stack · • measure platform success via DORA / adoption / cognitive-load metrics · • decide build-vs-buy between Backstage and commercial IDPs · • compute the four DORA metrics from Git, and from an Argo CD Application's history and health

**Tier A (kind).** The hands-on runs on a disposable kind cluster that you
own. Step 1 installs cluster-scoped controllers, so do not run it on a shared
cluster. The closing DORA section installs Argo CD, with its own
cluster-scoped CRDs and roles, so the same rule holds there.

<!-- tags: platform-engineering, crossplane, backstage, gitops, multi-tenancy -->

## Why this exists

Every prior part built a *capability*: [Part 05](../05-security/02-pod-security.md)
hardened workloads (PSA, RBAC, policy); [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)/[Part
08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) bounded
them (Quota/LimitRange); [Part 02 ch.06](../02-networking/06-network-policies.md)
isolated them (NetworkPolicy); [Part 07](../07-delivery/04-gitops-argocd.md)
delivered them (GitOps); [ch.02](02-operator-development.md) encoded an
org-specific tenant primitive (the `BookstoreTenant` operator);
[ch.06](06-multi-cluster-and-fleet.md) fanned them across a fleet
(ApplicationSet). [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
even ended on the thread: *"namespace + quota + RBAC + NetworkPolicy as a
single declarative thing a tenant can request: that is the platform-
engineering chapter."* This is that chapter, and it is the **synthesis** of the
whole guide: not a new capability, but the *productisation* of every capability
already built.

Platform engineering exists because of a specific, recurring organisational
failure:

1. **Every team re-solves the same Kubernetes.** Without a paved road, each
   product team independently learns PSA, writes RBAC, sets quotas, authors
   NetworkPolicies, wires GitOps, and gets some of it subtly wrong: N teams ×
   the same undifferentiated heavy lifting, N inconsistent (and N
   inconsistently-secure) results. The platform's job is to do it **once,
   correctly, as a self-service product**.
2. **"Raw Kubernetes" is the wrong interface for a product developer.** A
   developer shipping the next Bookstore service should not have to know
   `securityContext`, `ResourceQuota`, `NetworkPolicy`, `Application`, and the
   conversion-webhook story to get an environment. The platform's job is to
   offer a *higher-level interface* ("give me a Bookstore environment") that
   *expands into* all of that, hardened, behind the scenes.
3. **Central ticket-ops doesn't scale; ungoverned self-service is chaos.** A
   platform team that manually provisions every namespace is a bottleneck; a
   free-for-all where anyone can create anything is a security and cost
   incident. Platform engineering is the synthesis: **self-service** (no ticket)
   **with guardrails** (the request can only produce a hardened, bounded,
   policy-compliant result, the [Part 05](../05-security/02-pod-security.md)/[Part
   08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) stack,
   enforced *by construction*).
4. **Platforms built without users.** The opposite failure: a platform team
   builds an elaborate IDP nobody asked for, on assumptions never validated,
   and adoption is zero. "Platform as a product" means **a product**: with
   users, a backlog, adoption metrics, and the discipline to *not* build what
   no team needs.

This chapter is the capstone of Part 11: the **paved road** assembled from
parts the guide already shipped: Crossplane to expose infra/environments as
a custom Kubernetes API, the guardrail stack as what those APIs *produce*,
Backstage as the developer-facing catalog/scaffolder, GitOps as the delivery
spine, with the honest counterweight that *most teams should buy or stay
simple, and a platform nobody asked for is waste*. The reference is *Production
Kubernetes* ch.11 (Building Platform Services) & ch.16 (Platform Abstractions),
*Kubernetes Patterns* ch.27–28 (Controller/Operator), and the Crossplane /
Backstage docs.

## Mental model

**A platform is a product whose interface is a small set of high-level,
self-service APIs ("a Bookstore environment", "a database"), each of which
*expands* (by a controller you configure, not code per request) into the
hardened, bounded, isolated, GitOps-delivered stack the guide already built.
The developer sees the road; the guardrails are the road's construction, not a
gate they negotiate.**

- **Paved road = self-service × guardrails, productised.** The two are *not* in
  tension when the guardrails are *what the self-service API produces*. "Request
  a Bookstore tenant" can *only* yield a namespace that is PSA-`restricted`
  ([Part 05 ch.02](../05-security/02-pod-security.md)), RBAC-scoped ([Part 05
  ch.01](../05-security/01-authn-authz-rbac.md)), Quota/LimitRange-bounded
  ([Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)/[Part 08
  ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)),
  NetworkPolicy-isolated ([Part 02
  ch.06](../02-networking/06-network-policies.md)), policy-checked ([Part 05
  ch.03](../05-security/03-supply-chain.md)/[ch.01](01-admission-webhooks.md)),
  and GitOps-reconciled ([Part 07
  ch.04](../07-delivery/04-gitops-argocd.md)), because the platform *defines
  the expansion*. Guardrails by construction, not by review.
- **Crossplane = a control plane for infra/environments, expressed as your own
  Kubernetes API.** It is the operator pattern ([ch.02](02-operator-development.md))
  generalised to *anything*: a **`Provider`** + **`ProviderConfig`** teach the
  cluster to manage external resources (a cloud, or, via
  *provider-kubernetes*, *in-cluster* objects, tying [Part 10
  ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)'s cloud
  identity); a **`CompositeResourceDefinition` (XRD)** declares a *new
  high-level API* (e.g. `BookstoreEnvironment`); a **`Composition`** is the
  *recipe* that one XRD instance expands into (the guarded-namespace stack); the
  developer creates an **instance of the XRD** (historically a separate
  **`Claim`**; in **Crossplane v2** the XR is itself namespaced and you create
  it directly: the Claim term is legacy, [How it works](#how-it-works-under-the-hood)),
  and Crossplane **continuously reconciles** the real objects to it.
- **Backstage = the developer's front door (catalog + scaffolder + docs).** The
  **software catalog** is the inventory of everything ("which services exist,
  who owns them"); the **scaffolder / software templates** turn "I want a new
  Bookstore service" into a *parameterised* action that **scaffolds a repo +
  the golden-path manifests (the XRD claim, the Argo `Application`) and opens a
  PR**: the developer fills a form, the platform's template materialises the
  paved road; **TechDocs** keeps docs next to code; **plugins** surface CI/CD,
  cost, k8s state in one pane.
- **Score (and the portable-spec idea).** A developer writes a workload **once**
  in a platform-agnostic spec; the platform *translates* it to the concrete
  target (Kubernetes manifests, a Compose file). It is the same "high-level
  intent → platform expands it" principle as Crossplane/Backstage, applied to
  the *workload* rather than the *environment*.
- **The platform IS the guide's stack, assembled.** Nothing here is a new
  primitive: PSA + RBAC + Quota/LimitRange + NetworkPolicy + Kyverno/webhooks +
  GitOps + ApplicationSet + the `BookstoreTenant` operator, each built in an
  earlier Part, composed into one self-service request. Platform engineering
  is *integration and productisation discipline*, not new Kubernetes.
- **A platform is a product: measure it, and don't build what nobody asked
  for.** Success is **adoption** (are teams using the road?), **DORA**
  (deployment frequency, change lead time, change fail rate, failed deployment
  recovery time: does the road make delivery better?), and **cognitive load**
  (Team Topologies: does it *reduce*
  what a product team must know?). The dominant failure is a platform built on
  unvalidated assumptions: build-vs-buy is real (Backstage and commercial IDPs
  are heavy), and the right amount of platform is often **less** than a
  platform team wants to build.

The trap to keep in view: **a platform that adds a layer without removing
cognitive load is negative value; it is one more thing to learn on top of
Kubernetes, not instead of it.** The paved road only pays off if the high-level
API genuinely hides the guardrail stack (the developer does *not* now also
debug Crossplane Compositions and Backstage templates). Build the *narrowest*
golden path real teams asked for, buy/stay-simple where you can, and treat
adoption as the only proof it worked: exactly the [ch.02](02-operator-development.md)
"build only your own domain logic, and run it like a product" discipline,
scaled to the whole developer interface.

## Threats and controls

The golden path is itself a control, so its threats are about the identity that
does the writing and about the request a developer can make. Most of the
guardrails it expands into are inherited from earlier parts, and this chapter
does not repeat them. The tenant namespaces follow
[01.01](../01-core-workloads/01-pods.md#baseline),
[05.02](../05-security/02-pod-security.md) and
[02.06](../02-networking/06-network-policies.md), through the Composition.
Crossplane's own pods run under the chart's restricted values, and the provider
and function pods run under the runtime config in step 1. The namespaces that
hold those controllers get no default-deny NetworkPolicy in this chapter. The
controllers reach the API server and the package registry, and a default-deny
policy for them needs egress allows that this chapter does not work out. That
gap is named here, not hidden.

| Threat | Control in this chapter | Deeper |
|---|---|---|
| E10: the provider's ServiceAccount holds more rights than the recipe needs, so a compromised provider, or a bad change to the recipe, reaches objects in every namespace | RBAC named to the kinds the recipe writes, the `bind` verb on the built-in `view` ClusterRole and nothing else, no `cluster-admin` binding, and Crossplane's RBAC manager turned off. By default the manager binds the provider to whatever its package asks for, which for provider-kubernetes includes Secrets in every namespace. A requester Role limited to the request namespace | Step 4 checks the boundary; [05.01](../05-security/01-authn-authz-rbac.md) for RBAC; [05.07](../05-security/07-admission-control-and-policy-as-code.md) for the admission policy that pins names and label changes |
| The Git server in the DORA lab has no authentication, so anyone who reaches its port reads the repository, and a writer could change what Argo CD deploys | `git daemon` serves reads only: its receive-pack service is off by default, so nothing pushes over the network. A default-deny NetworkPolicy and one allow from the repository server limit who connects, and an AppProject limits the Application to that source, one namespace and two kinds. The recording exercised the allow paths (Argo CD reached the Git Pod, DNS and the API server with default-deny in force) and not the deny paths. The server is a stand-in, and a real Git host authenticates | The DORA section; [07.04](../07-delivery/04-gitops-argocd.md) for the GitOps trust boundary |
| A request names a tenant that is another tenant's namespace | The XRD's CEL rule requires `spec.tenant` to equal the request's name. All requests share one namespace, so names are unique there. Not exercised in this revision: the rule is in the schema the API server checks on create | Step 2 shows the rule; the residual is under the table |

RBAC cannot restrict `create` or `update` to a name pattern, and namespaces are
cluster-scoped. So the provider keeps cluster-wide `create`, `update`, `patch`
and `delete` on namespaces, and cluster-wide writes on its ResourceQuota,
LimitRange, NetworkPolicy and RoleBinding kinds. That residual is named here,
not hidden. The update and patch verbs carry the larger risk. A compromised
provider, or a bad edit to the recipe, could relabel any namespace, for example
set `pod-security.kubernetes.io/enforce=privileged` on `bookstore` or
`kube-system`. Cluster-wide patch and delete on NetworkPolicy and RoleBinding
can also remove a default-deny policy or a tenant's access. The recipe bounds
only what it creates: the `bookstore-tenant-` prefix is fixed in the
Composition. Nothing in the recipe bounds an update to a namespace that already
exists. The admission policy that must close this, denying changes to
`pod-security.kubernetes.io/*` labels by the provider's ServiceAccount, belongs
with policy as code in
[05.07](../05-security/07-admission-control-and-policy-as-code.md).

Requests share the `platform-tenants` namespace and one group, and the tenant
name is free text. The CEL rule ties `spec.tenant` to the request's name, so a
request in that namespace cannot target another tenant's namespace. A second
request namespace, with its own role, would need the same rule to hold across
namespaces, and this chapter grants only one. The recipe does not set
`managementPolicies` on its Objects, so the Crossplane default applies to them,
and this chapter does not narrow it.

## Diagrams

### Diagram A: the paved road, developer → Backstage template → Git → GitOps/Crossplane → guarded cluster (Mermaid)

```mermaid
flowchart TB
    dev["developer<br/>(wants: 'a Bookstore environment')<br/>— fills a FORM, not YAML"]

    subgraph bs["Backstage (the front door — illustrative portal)"]
      cat["software catalog<br/>(what exists, who owns it)"]
      tmpl["software TEMPLATE / scaffolder<br/>params -> scaffold repo +<br/>golden-path manifests"]
      docs["TechDocs<br/>(docs next to code)"]
    end

    git[("Git repo (the ONLY write path — Part 07 ch.04)<br/>scaffolded: the XRD claim +<br/>Argo Application + service skeleton")]

    subgraph del["delivery / control plane (own namespaces)"]
      argo["Argo CD / ApplicationSet<br/>(reconciles Git — Part 07 ch.04 / ch.06)"]
      xp["Crossplane<br/>XRD + Composition + Provider<br/>(operator pattern, ch.02, generalised)"]
    end

    subgraph guarded["GUARDED tenant namespace (the road's CONSTRUCTION)"]
      ns["Namespace<br/>pod-security.kubernetes.io/enforce=restricted (Part 05 ch.02)"]
      rbac["RBAC Role/Binding<br/>least-privilege (Part 05 ch.01)"]
      rq["ResourceQuota + LimitRange<br/>bounded (Part 01 ch.03 / Part 08 ch.04)"]
      np["NetworkPolicy<br/>default-deny isolation (Part 02 ch.06)"]
    end

    dev --> tmpl
    tmpl -->|"open PR (scaffold)"| git
    cat -. "registers the new component" .-> dev
    git -->|"poll/webhook + sync"| argo
    argo -->|"applies the XRD CLAIM (XR)<br/>+ golden-path objects from Git"| xp
    argo -->|"apply golden-path objects"| guarded
    xp -->|"watches its OWN CRs in-cluster;<br/>Composition expands -> provisions"| ns
    xp --> rbac
    xp --> rq
    xp --> np
    note["Crossplane watches its CRs IN-CLUSTER — it does NOT read Git. Argo CD is<br/>the only thing that applies the XR (from Git); Crossplane then reconciles<br/>it. The developer sees ONE high-level API ('Bookstore environment') that<br/>can ONLY expand into the hardened/bounded/isolated stack the guide already<br/>built (Parts 01-08) — guardrails BY CONSTRUCTION. Crossplane + Backstage +<br/>GitOps are the PRODUCTISATION; the stack is unchanged."]
    xp -.-> note
```

### Diagram B: platform capability stack, guardrails ↔ self-service, mapped to the Part that built each (ASCII)

```
 THE PAVED ROAD = the guide's stack, PRODUCTISED (nothing new — assembled) ──

  SELF-SERVICE FACE (what the developer touches)
   Backstage software template / catalog ......... this chapter (illustrative)
   ONE high-level API: "a Bookstore environment" .. XRD claim (this chapter)
        |  expands (Crossplane Composition; operator pattern = ch.02) into:
        v
  GUARDRAILS BY CONSTRUCTION (what the request can ONLY produce)
   ┌──────────────────────────────────────────────────────────────────────┐
   │ PSA enforce=restricted ............... Part 05 ch.02 (pod security)   │
   │ RBAC Role/RoleBinding (least-priv) ... Part 05 ch.01 (authn/authz)    │
   │ ResourceQuota + LimitRange ........... Part 01 ch.03 / Part 08 ch.04  │
   │ NetworkPolicy (default-deny) ......... Part 02 ch.06 (segmentation)   │
   │ Policy (Kyverno / adm. webhook) ...... Part 05 ch.07 / ch.01          │
   │ BookstoreTenant operator (optional) .. ch.02 (org tenant primitive)   │
   └──────────────────────────────────────────────────────────────────────┘
        |  delivered & kept-true by:
        v
  DELIVERY SPINE
   GitOps (the only write path) .......... Part 07 ch.04 (Argo CD)
   ApplicationSet (fan-out to a fleet) ... ch.06 (multi-cluster)
        |  provisioned/reconciled by:
        v
  CONTROL PLANE FOR INFRA/ENVIRONMENTS
   Crossplane Provider/ProviderConfig .... this chapter (+ Part 10 ch.03
     XRD / Composition / Claim(=v2 XR)        cloud identity for cloud infra)

  MEASURE IT (it's a PRODUCT, not a project):
   adoption (teams ON the road?) · DORA (deploy freq / change lead time /
   change fail rate / failed deployment recovery time) · cognitive load
   (Team Topologies: did it REDUCE what a product team must know?).
   Build-vs-buy is real; a platform nobody asked for = 0.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** The steps
add the platform's own artefacts,
[`crossplane-xrd.yaml`](../examples/bookstore/platform/crossplane-xrd.yaml),
[`crossplane-composition.yaml`](../examples/bookstore/platform/crossplane-composition.yaml),
[`bookstore-env-claim.yaml`](../examples/bookstore/platform/bookstore-env-claim.yaml)
and the Backstage carrier
[`backstage-template.yaml`](../examples/bookstore/platform/backstage-template.yaml).
They change no canonical Bookstore manifest, chart, overlay, operator or
`argocd/`, `operators/` or `multicluster/` tree.

**Tier A (kind).** Run these steps only against a disposable kind cluster that
you own. Step 1 installs cluster-scoped controllers and CRDs, and step 4 adds a
ClusterRole and a binding. Do not run them against a shared cluster.

> **What this revision ran, and what it did not.** The lab ran on a kind
> cluster, Kubernetes v1.37.0, with kubectl v1.37.2 and Helm v4.1.4. The
> captured blocks are real output: the restricted dry run of the chart, the
> Crossplane install, the provider and the function reaching Healthy, and the
> provider's rights checked by impersonation. The first install ran with
> Crossplane's RBAC manager on, and the captured check shows what that grants.
> The XRD and the Composition applied. The XRD never reported status conditions
> and the claim never reconciled in the window, because the shared lab's
> apiserver was restarting. So the tenant namespace, quota, RoleBinding and
> NetworkPolicy are described from the Composition, and are not shown running.
> The Backstage portal is illustrative and was not run. The output came from a
> lab cluster with a different name from the one these commands use.

> **About the DORA section.** "Measuring the road with the DORA metrics" was
> recorded later and separately from steps 0 to 7, and only its steps 7a to 7l
> come from that run. The script
> `full-guide/examples/security-lab/labs/11-10-dora.sh` ran on the lab host,
> through the local harness that mirrors the generic job of
> `lab-on-runner.yml`. It used a kind cluster of one node that the harness
> built, Kubernetes v1.37.0, kubectl v1.37.2, Helm v3.22.1 and Argo CD v3.5.6 from
> chart 10.11.6. The earlier steps ran with Helm v4.1.4. The script exited 0
> and every check in it passed. The section needs no Crossplane. It is tier A,
> so run it only against a cluster you own. The transcript is
> `full-guide/examples/security-lab/evidence/11-10.txt`. Dates and times in
> steps 7a and 7b are fixed. In steps 7e to 7k, hashes and times differ on
> every run, and the numbers in 7i to 7k are this run's.
>
> Six earlier runs led up to it, five on the lab host and one on a runner. Two
> attempts failed before the script started, because kind could not create the
> cluster (`kubeadm init` failed). The next run passed, the one after it failed
> a check, and the fifth passed. The failed check led to a change of the
> failure rule, which 7i tells. A review then changed the script, which now
> refuses to install the chart unless its digest matches the pin, and the
> recording was made again. A second review found that the program stopped with
> an error when a failed deployment never recovered, so the script now prints
> `not recovered` in that case, the median lead time prints with two decimals,
> and the recording was made once more, on the lab host.

### 0. Prerequisites: a cluster (the golden path provisions INTO it)

A kind cluster is enough. The golden path provisions objects in the cluster
through provider-kubernetes, so no cloud account is needed for the namespace
primitive. Provisioning cloud infrastructure would add a cloud `Provider` and a
cloud identity from [Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md),
which this chapter does not run. The Bookstore app need not be running. To
deploy a tenant into the provisioned namespace afterwards, bring it up with the
[Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) step 0 chain:

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
kubectl cluster-info
```

### 1. Install Crossplane at the restricted level

Crossplane runs controller pods, so it gets its own namespace, and the label
goes on before the install. The chart's pods run as non-root, but its container
security values default to no `capabilities.drop`, so `restricted` refuses
them. Two values maps, `securityContextCrossplane` and
`securityContextRBACManager`, take a free-form container `securityContext`, and
the commands below set them. First check the chart against the label with a
dry run. It renders the chart and sends it to the API server, which creates
nothing:

```sh
kubectl create namespace crossplane-probe
kubectl label namespace crossplane-probe \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm repo add crossplane-stable https://charts.crossplane.io/stable
helm repo update crossplane-stable
helm template crossplane crossplane-stable/crossplane --version 2.4.3 \
  --namespace crossplane-probe \
  --set-json 'podSecurityContextCrossplane={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'podSecurityContextRBACManager={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'securityContextCrossplane={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
  --set-json 'securityContextRBACManager={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
  | kubectl apply --dry-run=server -f - 2>&1 | grep -E '^Warning|^deployment|^Error'
kubectl delete namespace crossplane-probe
```

<!-- gate: output -->

```text
deployment.apps/crossplane created (server dry run)
deployment.apps/crossplane-rbac-manager created (server dry run)
```

The dry run prints no `Warning` line, so the namespace takes `restricted` at
enforce, audit and warn, and the registry needs no exception for it. The probe
renders the RBAC manager, which the chart enables by default. The install below
turns it off, for the reason in the next paragraph.

Crossplane's RBAC manager gives each provider the rights its package asks for.
For provider-kubernetes, that request includes Secrets, ConfigMaps, events and
leases in every namespace. The first lab install ran with the manager on, and
the rights check in step 4 answered `yes` to `get secrets -A` for the
provider. The install below turns the manager off, so the only binding for the
provider is the one this chapter writes:

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: crossplane-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
EOF
helm install crossplane crossplane-stable/crossplane \
  --namespace crossplane-system --version 2.4.3 --wait \
  --set rbacManager.deploy=false \
  --set-json 'podSecurityContextCrossplane={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'podSecurityContextRBACManager={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'securityContextCrossplane={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
  --set-json 'securityContextRBACManager={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
```

Crossplane creates the provider and the function pods itself. A
`DeploymentRuntimeConfig` gives them the baseline. The container name
`package-runtime` is the runtime container Crossplane gives each package.
`runAsUser` is set to a number because the function image's user is named
`nonroot`, and the kubelet cannot verify a user name as non-root. The UID 65532
is the one the chart's own pods run as. The volume gives `/tmp` a writable
path, as in [01.01's baseline](../01-core-workloads/01-pods.md#baseline).
`serviceAccountTemplate` fixes the provider's ServiceAccount name. Without it,
each new provider revision gets a new ServiceAccount, and a bump of the pinned
version would leave the binding in step 1 pointing at the old one.

```sh
kubectl apply -f - <<'EOF'
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata:
  name: bookstore-paved-road
spec:
  serviceAccountTemplate:
    metadata:
      name: bookstore-paved-road
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: package-runtime
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              volumeMounts:
                - name: tmp
                  mountPath: /tmp
          volumes:
            - name: tmp
              emptyDir: {}
EOF
```

The Provider and the Function take no pod template of their own. They
run under the runtime config above, and the step waits for both to be
Healthy.

```sh
kubectl apply -f - <<'EOF'
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-kubernetes
spec:
  # v1.4.1 is the newest release of the provider's repository at the time of
  # writing. Pin it, and bump it on purpose.
  package: xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:v1.4.1
  runtimeConfigRef:
    name: bookstore-paved-road
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-patch-and-transform
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform:v0.11.2
  runtimeConfigRef:
    name: bookstore-paved-road
EOF
kubectl wait --for=condition=Healthy provider/provider-kubernetes --timeout=300s
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout=300s
```

<!-- gate: output -->

```text
provider.pkg.crossplane.io/provider-kubernetes condition met
# ...
function.pkg.crossplane.io/function-patch-and-transform condition met
```

The order matters. The Function and the Provider must be Healthy before the
Composition in step 2 is applied, or its pipeline never runs and the request
never reconciles.

The provider's ServiceAccount needs rights on the objects the recipe writes,
and on Crossplane's own managed-resource kinds. The provider-kubernetes README
shows an in-cluster setup that binds the provider to `cluster-admin`. This
chapter does not take that step. One ClusterRole names the kinds the recipe
writes, the managed-resource kinds, and the `bind` verb on the built-in `view`
ClusterRole. It has no Secrets:

```sh
kubectl apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bookstore-paved-road
rules:
  # Namespaces are cluster-scoped, so these verbs apply to every namespace.
  # RBAC cannot restrict create by name, so the name check is a policy
  # (05.07 names the gap).
  - apiGroups: [""]
    resources: ["namespaces", "resourcequotas", "limitranges"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["networkpolicies"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["rolebindings"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  # `bind` on one named ClusterRole: the provider may bind `view` in a tenant
  # namespace without holding every permission `view` grants.
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterroles"]
    resourceNames: ["view"]
    verbs: ["bind"]
  # Crossplane's own managed resources: the Object kinds and their
  # ProviderConfig usage records. No Secrets and no ConfigMaps here.
  - apiGroups: ["kubernetes.m.crossplane.io", "kubernetes.crossplane.io"]
    resources:
      - objects
      - objects/status
      - observedobjectcollections
      - observedobjectcollections/status
      - providerconfigs
      - providerconfigs/status
      - providerconfigusages
      - providerconfigusages/status
    verbs: ["get", "list", "watch", "update", "patch", "create"]
  - apiGroups: ["kubernetes.m.crossplane.io", "kubernetes.crossplane.io"]
    resources: ["*/finalizers"]
    verbs: ["update"]
  # Read-only: the provider checks each kind's scope before it watches it.
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get", "list", "watch"]
EOF
kubectl create clusterrolebinding bookstore-paved-road \
  --clusterrole=bookstore-paved-road \
  --serviceaccount=crossplane-system:bookstore-paved-road
```

Step 4 checks what this binding allows.

### 2. The API and the recipe: the XRD and the Composition

Before Crossplane is installed, the API server has no such kinds, and the
dry run fails. These are the captured results, from the lab, before step 1:

```sh
kubectl apply --dry-run=server -f examples/bookstore/platform/crossplane-xrd.yaml
kubectl apply --dry-run=server -f examples/bookstore/platform/crossplane-composition.yaml
kubectl apply --dry-run=server -f examples/bookstore/platform/bookstore-env-claim.yaml
```

<!-- gate: output -->

```text
error: resource mapping not found for name: "bookstoreenvironments.platform.bookstore.example.com" namespace: "" from "examples/bookstore/platform/crossplane-xrd.yaml": no matches for kind "CompositeResourceDefinition" in version "apiextensions.crossplane.io/v2"
ensure CRDs are installed first
```

<!-- gate: output -->

```text
error: resource mapping not found for name: "bookstore-guarded-namespace" namespace: "" from "examples/bookstore/platform/crossplane-composition.yaml": no matches for kind "Composition" in version "apiextensions.crossplane.io/v1"
ensure CRDs are installed first
```

<!-- gate: output -->

```text
error: resource mapping not found for name: "acme" namespace: "platform-tenants" from "examples/bookstore/platform/bookstore-env-claim.yaml": no matches for kind "BookstoreEnvironment" in version "platform.bookstore.example.com/v1alpha1"
ensure CRDs are installed first
```

That is the expected result, and it is the same as for any CRD-backed object in
this guide. After step 1 the dry run succeeds, and the XRD becomes a served API.
Crossplane creates the CRD from the XRD asynchronously, so the reader waits for
the CRD to exist before waiting for it to be Established:

```sh
kubectl apply -f examples/bookstore/platform/crossplane-xrd.yaml
until kubectl get crd bookstoreenvironments.platform.bookstore.example.com \
  >/dev/null 2>&1; do sleep 2; done
kubectl wait --for=condition=Established \
  crd/bookstoreenvironments.platform.bookstore.example.com --timeout=120s
kubectl apply -f examples/bookstore/platform/crossplane-composition.yaml
```

In the lab run, the XRD had not reported any status condition within the
window. The composite controller could not start its watch while the apiserver
restarted, so the Composition was applied but did not run. The rest of this
step describes what the Composition does. It is not shown running in this
revision.

The XRD in [`crossplane-xrd.yaml`](../examples/bookstore/platform/crossplane-xrd.yaml)
declares the API `BookstoreEnvironment`, in the Crossplane v2 model. Its scope
defaults to `Namespaced`, so the developer creates the request directly in a
namespace. The schema has one field, `tenant`. A CEL rule on the schema
requires `spec.tenant` to equal the request's name, so the tenant name and the
request name cannot diverge. Nothing about securityContext, RBAC, quota or
NetworkPolicy is in the request.

The Composition is the recipe. It turns one `BookstoreEnvironment` into five
objects, each wrapped in a namespaced `kubernetes.m.crossplane.io` Object in the
request namespace:

- a Namespace labelled `restricted` at enforce, audit and warn,
- a RoleBinding that gives the tenant group the built-in `view` ClusterRole,
- a ResourceQuota and a LimitRange,
- a default-deny NetworkPolicy.

A namespaced composite resource can compose only into its own namespace, so the
namespaced Object is the one that fits. The cluster-scoped
`kubernetes.crossplane.io` Object is the older form, and this chapter does not
use it. The recipe binds `view` instead of writing a Role of its own. A provider
that creates a Role must already hold every permission the Role grants, or the
API server refuses the create. `view` is read-only and carries no Secrets, and
step 4 checks both.

### 3. The request namespace and the requester's rights

Claims live in a request namespace. This one is labelled `restricted` because it
runs no pods. The ProviderConfig tells the namespaced Objects to use the
provider's own identity, so no credentials are stored. The Role lets one group
create and manage claims here, and nothing else. The claim itself is applied in
step 4, after the checks.

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: platform-tenants
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: kubernetes.m.crossplane.io/v1alpha1
kind: ProviderConfig
metadata:
  name: default
  namespace: platform-tenants
spec:
  credentials:
    source: InjectedIdentity
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bookstore-environment-requester
  namespace: platform-tenants
rules:
  - apiGroups: ["platform.bookstore.example.com"]
    resources: ["bookstoreenvironments"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bookstore-environment-requester
  namespace: platform-tenants
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: bookstore-environment-requester
subjects:
  - kind: Group
    apiGroup: rbac.authorization.k8s.io
    # placeholder: map this to the requesting team's group in your IdP
    name: bookstore-platform-requesters
EOF
```

### 4. Prove what the provider and the requester can do

These checks ask the API server about permissions, so they create nothing. Run
them after step 1, against the real provider ServiceAccount, and before the
claim is applied. Set `PROVIDER` first:

```sh
PROVIDER="system:serviceaccount:crossplane-system:bookstore-paved-road"
kubectl auth can-i create namespaces --as="$PROVIDER"
kubectl auth can-i delete namespaces --as="$PROVIDER"
kubectl auth can-i get secrets -A --as="$PROVIDER"
kubectl auth can-i create clusterrolebindings --as="$PROVIDER"
kubectl auth can-i create roles -A --as="$PROVIDER"
kubectl auth can-i create deployments -A --as="$PROVIDER"
kubectl auth can-i create rolebindings -A --as="$PROVIDER"
kubectl auth can-i bind clusterrole/view --as="$PROVIDER"
kubectl auth can-i bind clusterrole/cluster-admin --as="$PROVIDER"
```

<!-- gate: output -->

```text
Warning: resource 'namespaces' is not namespace scoped
yes
# ...
Warning: resource 'namespaces' is not namespace scoped
yes
# ...
no
# ...
Warning: resource 'clusterrolebindings' is not namespace scoped in group 'rbac.authorization.k8s.io'
no
# ...
no
# ...
no
# ...
yes
# ...
Warning: resource 'clusterroles' is not namespace scoped in group 'rbac.authorization.k8s.io'
yes
# ...
Warning: resource 'clusterroles' is not namespace scoped in group 'rbac.authorization.k8s.io'
no
```

The warnings are part of the output. `kubectl auth can-i` prints them for
cluster-scoped kinds, and they do not change the answer. The `get secrets -A` answer is the one that changed. On the first
install, with the RBAC manager on, it answered `yes`. The manager's grant gave
the provider Secrets in every namespace. After the manager was turned off and
the ClusterRole above was applied, it answers `no`.

The provider may create and delete namespaces, and may write RoleBindings. It
may bind `view`, and it may not bind `cluster-admin`. It cannot read Secrets
anywhere, and it cannot create ClusterRoleBindings, Roles or Deployments.

Next, the requester check. `kubectl auth can-i` maps the resource name through
the server's discovery. When the server does not serve the kind yet, it prints
a warning, drops the group, and answers about a different resource, so its `no`
is for the wrong reason. The lab run showed this for `bookstoreenvironments`
before the XRD existed. A SubjectAccessReview asks the server the same question
with the group and the resource given, so its answer is right either way. The
first answer should be `true`, for a claim in the request namespace, and the
other two `false`, for the `default` namespace and for a Secret:

```sh
echo '{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"tenant-dev","groups":["bookstore-platform-requesters"],"resourceAttributes":{"namespace":"platform-tenants","verb":"create","group":"platform.bookstore.example.com","resource":"bookstoreenvironments"}}}' | kubectl create -o jsonpath='{.status.allowed}{"\n"}' -f -
echo '{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"tenant-dev","groups":["bookstore-platform-requesters"],"resourceAttributes":{"namespace":"default","verb":"create","group":"platform.bookstore.example.com","resource":"bookstoreenvironments"}}}' | kubectl create -o jsonpath='{.status.allowed}{"\n"}' -f -
echo '{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"tenant-dev","groups":["bookstore-platform-requesters"],"resourceAttributes":{"namespace":"platform-tenants","verb":"get","resource":"secrets"}}}' | kubectl create -o jsonpath='{.status.allowed}{"\n"}' -f -
```

<!-- gate: output -->

```text
true
false
false
```

Only now apply the claim. The Composition creates the tenant namespace from the
claim's name, so the tenant checks need the reconciled namespace:

```sh
kubectl apply -f examples/bookstore/platform/bookstore-env-claim.yaml
kubectl get bookstoreenvironment acme -n platform-tenants
```

Expected output, illustrative and not captured in this revision. Once the
claim reconciles, the status shows:

```text
NAME    SYNCED   READY
acme    True     True
```

Crossplane then creates the five objects, and the tenant namespace appears with
`pod-security.kubernetes.io/enforce=restricted` on it. The objects are owned by
the claim, so deleting the claim deletes them.

Once the namespace exists, a developer in the tenant's group can read its pods
and cannot read its Secrets or create workloads. These answer `yes` only when
the Composition's RoleBinding exists in `bookstore-tenant-acme`, so run them
after the claim reconciles. Expected, illustrative and not captured here:
`yes`, `no`, `no`, `no`.

```sh
kubectl auth can-i get pods -n bookstore-tenant-acme --as=tenant-dev --as-group=bookstore-tenant-acme
kubectl auth can-i get secrets -n bookstore-tenant-acme --as=tenant-dev --as-group=bookstore-tenant-acme
kubectl auth can-i create deployments -n bookstore-tenant-acme --as=tenant-dev --as-group=bookstore-tenant-acme
kubectl auth can-i get pods -n default --as=tenant-dev --as-group=bookstore-tenant-acme
```

### 5. Backstage: the developer's front door (illustrative)

Backstage turns "I want a new Bookstore service on the golden path" into a
form. [`backstage-template.yaml`](../examples/bookstore/platform/backstage-template.yaml)
is a real Backstage `Template` (`scaffolder.backstage.io/v1beta3`) with a
`catalog-info` sketch. It declares form parameters and steps that fetch a
skeleton, render the golden-path manifests (the `BookstoreEnvironment` claim
and an Argo `Application`), and open a pull request. Delivery then runs through
the same GitOps path as [Part 07 ch.04](../07-delivery/04-gitops-argocd.md).
The template is a Backstage catalog object, not a Kubernetes object, so it is
checked as YAML only and never applied:

```sh
python3 -c 'import yaml; list(yaml.safe_load_all(open("examples/bookstore/platform/backstage-template.yaml"))); print("backstage-template.yaml: valid YAML (Backstage Template, not a k8s object)")'
```

The full portal is a Node app with a database, auth and plugins, and it is
heavy. Its value here is the template and catalog model, so this chapter does
not install it. The portal chart is `backstage/backstage`, version 2.10.2,
checked with `helm show chart`. A real install belongs in a namespace labelled
`restricted` first, with the chart's security values set.

The conceptual flow, end to end: the developer picks the "Bookstore service
(golden path)" template and fills in `name` and `owner`. Backstage scaffolds a
repository with the service skeleton, the `BookstoreEnvironment` claim and the
Argo `Application`, and opens a pull request. The merge is reconciled by Argo
CD, Crossplane provisions the guarded namespace, and the new component appears
in the catalog. Backstage never applies anything to the cluster. It commits to
Git, and Git is still the only write path.

### 6. Where the operator and ApplicationSet plug into the same road

The golden path composes with what earlier chapters built, on the same road:

- The `BookstoreTenant` operator ([ch.02](02-operator-development.md)) can be
  the Composition's output. Instead of writing RBAC and quota objects directly,
  the recipe creates one `BookstoreTenant` and lets that operator reconcile the
  slice. The operator is the org-specific logic, and Crossplane is the
  composition and API layer.
- ApplicationSet ([ch.06](06-multi-cluster-and-fleet.md)) delivers the
  scaffolded repository to every fleet cluster from one object. The
  scaffolder's pull request lands in Git, and the ApplicationSet reconciles it
  per cluster.
- Policy is the backstop. Even if a hand-written object tried to create a
  non-restricted workload in a tenant namespace, Pod Security admission would
  refuse it ([Part 05 ch.02](../05-security/02-pod-security.md)). A
  ValidatingAdmissionPolicy that pins the namespace names the provider may
  create is the control this chapter leaves for
  [05.07](../05-security/07-admission-control-and-policy-as-code.md). It closes
  the gap that step 4 shows.

### 7. Clean up

Delete the claim first, so Crossplane removes the composed objects and the
tenant namespace, then remove the platform objects and the packages. The CRDs
that Crossplane installed stay after `helm uninstall`, so delete them too:

```sh
kubectl delete -f examples/bookstore/platform/bookstore-env-claim.yaml --ignore-not-found
kubectl delete -f examples/bookstore/platform/crossplane-composition.yaml --ignore-not-found
kubectl delete -f examples/bookstore/platform/crossplane-xrd.yaml --ignore-not-found
kubectl delete namespace platform-tenants --ignore-not-found
kubectl delete clusterrolebinding bookstore-paved-road --ignore-not-found
kubectl delete clusterrole bookstore-paved-road --ignore-not-found
kubectl delete function function-patch-and-transform --ignore-not-found
kubectl delete provider provider-kubernetes --ignore-not-found
kubectl delete deploymentruntimeconfig bookstore-paved-road --ignore-not-found
helm uninstall crossplane -n crossplane-system
kubectl delete namespace crossplane-system --ignore-not-found
kubectl get crd -o name | grep 'crossplane.io' | xargs kubectl delete
kind delete cluster --name bookstore        # also removes everything above
```

## Measuring the road with the DORA metrics

The mental model says a platform is a product, and a product is measured. The
delivery half of that measurement is the DORA metrics, and a platform that
runs Git and Argo CD already holds the data for four of them: commit dates and
tags in Git, and the deployment history and health of an Argo CD Application.
This section computes the four numbers from those records with `git`,
`kubectl`, `jq` and `awk`, and nothing else.

The section stands alone. It makes its own namespaces, `p11-10-git`,
`p11-10-argocd` and `p11-10-app`, all at `restricted`, and it cleans up after
itself. It does not need Crossplane, which step 7 above has already removed.
The recorded script labels its steps 7a to 7l, because it extends the
chapter's step 7, and the headings below carry those labels so that the table
in 7j can point at them.

**Tier A (kind).** Argo CD installs cluster-scoped CRDs, ClusterRoles and
ClusterRoleBindings. Run this only against a disposable kind cluster that you
own. Step 7 ended by deleting the `bookstore` cluster, so create one first.
The recording used a cluster built as in
[00.07](../00-foundations/07-local-cluster-setup.md), from
`examples/security-lab/kind/cluster-restricted-default.yaml`, whose default
CNI enforces NetworkPolicy. The script makes its own working directory, so
you can start it from any directory; the recording started it from the
repository root. From `full-guide/`:

```sh
bash examples/security-lab/labs/11-10-dora.sh
```

The script needs `kubectl`, `helm`, `git`, `jq` and `awk`. It works in a
temporary directory, refuses to start unless the kubectl context starts with
`kind-`, and refuses to start when the cluster already has Argo CD CRDs or a
namespace that starts with `p11-10`, so remove the Argo CD of
[07.04](../07-delivery/04-gitops-argocd.md) first. The blocks below are its
steps in order, with the files it writes. The only network traffic is the pull
of the pinned chart and images.

### What the four metrics are, and what the platform already holds

The four definitions below are quoted from the metrics guide at
<https://dora.dev/guides/dora-metrics/>, and the change fail rate wording also
appears on <https://dora.dev/guides/dora-metrics-four-keys/>. Each one is
followed by the record that feeds it in this lab.

- **Change lead time**: "The amount of time it takes for a change to go from
  committed to version control to deployed in production." Git gives the
  commit time. Argo CD gives the deployment time, as `deployedAt` in
  `status.history`.
- **Deployment frequency**: "The number of deployments over a given period or
  the time between deployments." Git gives it through deployment tags. Argo CD
  gives it through one history entry per deployment.
- **Failed deployment recovery time**: "The time it takes to recover from a
  deployment that fails and requires immediate intervention." It needs the
  health of the service over time, so the lab samples the health itself.
- **Change fail rate**: "The ratio of deployments that require immediate
  intervention following a deployment", likely resulting in a rollback or a
  hotfix. It needs the health after each deployment, counted against all
  deployments.

The names have changed over the years, so a number quoted from an older report
may mean something else. The history page at
<https://dora.dev/insights/dora-metrics-history/> gives this sequence:

- 2014: three metrics. Change fail rate was measured too, but did not
  correlate with the other three, so the definition left it out.
- 2015: four metrics in two groups. Throughput was deployment frequency and
  lead time. Stability was MTTR and change fail rate.
- 2023: "time to restore service", the long form of MTTR, was renamed and
  redefined as failed deployment recovery time. It covers only failures that a
  change to production caused, not external failures such as a data center
  outage.
- 2024: deployment rework rate was added. The metrics guide defines it as "the
  ratio of deployments that are unplanned but happen as a result of an
  incident in production". The model became five metrics in two factors,
  throughput (change lead time, deployment frequency, failed deployment
  recovery time) and instability (change fail rate, deployment rework rate).

The history page uses "change fail rate" in its 2024 list and "change failure
rate" in its prose, and it does not date a rename between them, so this
chapter does not either. It does not call the older "lead time for changes" a
rename of "change lead time" either. The URL of the four keys page keeps the
old name, but the page describes the five-metric model too. This chapter uses
the names from the metrics guide.

The lab computes the four metrics that its records can feed. It does not
compute deployment rework rate, which needs a record of which deployments were
unplanned. Security measures such as time to detect and time to fix a
vulnerability are a separate set, and they do not replace these four.
[18.03](../18-devsecops-practice/03-maturity-drivers-and-metrics.md#mttd-and-mttr-next-to-the-dora-metrics)
puts them next to the DORA metrics, and the lab does not compute them.

### Lab steps 7a and 7b: lead time and frequency from Git alone

Git stores two dates on every commit, an author date and a committer date.
`GIT_AUTHOR_DATE` and `GIT_COMMITTER_DATE` set them, in the forms `@<unix>
<tz>`, RFC 2822 or ISO 8601 (<https://git-scm.com/docs/git-commit>). The lab
uses that to build a small history with fixed dates, so steps 7a and 7b give
the same numbers on every run. An annotated tag records its own date, the
tagger date, and the lab uses one tag for each deployment. After the last
commit the script runs the log below and returns to its working directory:

```sh
mkdir hist && cd hist || exit 1
git init -q -b main .
git config user.name lab && git config user.email lab@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
commit_at() { # commit_at 'DATE' MESSAGE
  echo "$2" >> changes.txt
  git add changes.txt
  GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1" git commit -q -m "$2"
}
deploy_at() { GIT_COMMITTER_DATE="$1" git tag -a "$2" -m "deploy $2"; }
commit_at '2026-11-02 09:00:00 +0000' 'catalog: add ISBN lookup'
commit_at '2026-11-02 15:30:00 +0000' 'catalog: validate ISBN length'
commit_at '2026-11-03 11:00:00 +0000' 'orders: reject empty carts'
deploy_at '2026-11-04 10:00:00 +0000' deploy-1
commit_at '2026-11-05 09:30:00 +0000' 'orders: add order total'
commit_at '2026-11-06 14:00:00 +0000' 'catalog: cache author list'
deploy_at '2026-11-06 16:00:00 +0000' deploy-2
commit_at '2026-11-09 10:15:00 +0000' 'orders: send confirmation'
commit_at '2026-11-09 13:45:00 +0000' 'catalog: paginate search'
commit_at '2026-11-10 09:00:00 +0000' 'orders: fix rounding'
deploy_at '2026-11-10 15:00:00 +0000' deploy-3
commit_at '2026-11-12 11:00:00 +0000' 'catalog: fix author sort'
deploy_at '2026-11-13 09:30:00 +0000' deploy-4
commit_at '2026-11-15 10:00:00 +0000' 'orders: add gift wrap'
commit_at '2026-11-15 16:00:00 +0000' 'catalog: add cover images'
```

The history has 11 commits and four tags. The log shows the committer date of
each commit, with the tags decorated:

```sh
git log --format='%h %cd%d  %s' --date=format:'%m-%d %H:%M' --decorate-refs='refs/tags/*'
```

<!-- gate: output -->
```text
750ef3d 11-15 16:00  catalog: add cover images
40931e2 11-15 10:00  orders: add gift wrap
d296c2d 11-12 11:00 (tag: deploy-4)  catalog: fix author sort
a314f4f 11-10 09:00 (tag: deploy-3)  orders: fix rounding
390e955 11-09 13:45  catalog: paginate search
c915588 11-09 10:15  orders: send confirmation
ebeafe8 11-06 14:00 (tag: deploy-2)  catalog: cache author list
1302414 11-05 09:30  orders: add order total
c0c0465 11-03 11:00 (tag: deploy-1)  orders: reject empty carts
08270d0 11-02 15:30  catalog: validate ISBN length
ab21e7d 11-02 09:00  catalog: add ISBN lookup
```

The script `leadtime.sh` walks the `deploy-*` tags in date order. For each tag
it takes the commits since the previous tag, and prints the seconds from each
commit's committer date to the tag's date. It then prints the median and the
mean of those lead times, and the deployment frequency over the span of the
history. `creatordate` is the tagger date for an annotated tag and the
committer date for a lightweight one, which makes it safe on a mix of both
(<https://git-scm.com/docs/git-for-each-ref>). Save it as `leadtime.sh` beside
the `hist` directory. The script runs it with the history as its working
directory:

```sh
prev=""
git for-each-ref --sort=creatordate --format='%(refname:short) %(creatordate:unix)' 'refs/tags/deploy-*' |
while read -r tag t; do
  range=$tag; [ -n "$prev" ] && range="$prev..$tag"
  git log --format='%h %ct' "$range" | awk -v tag="$tag" -v t="$t" '{ print tag, $1, t - $2 }'
  prev=$tag
done > "$1"
sort -k3 -n "$1" | awk '{ a[NR] = $3; s += $3 }
  END { m = (NR % 2) ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2
        printf "commits shipped: %d\nchange lead time, median: %.2f h\nchange lead time, mean:   %.2f h\n", NR, m / 3600, s / NR / 3600 }'
first=$(git log --reverse --format=%ct | head -1); last=$(git log -1 --format=%ct)
days=$(( (last - first + 86399) / 86400 ))
git for-each-ref 'refs/tags/deploy-*' --format='%(refname:short)' | awk -v days="$days" '
  { n++ } END { printf "deployment frequency: %d deployments in %d days (%.1f a week)\n", n, days, n / days * 7 }'
```

```sh
(cd hist && sh ../leadtime.sh ../leads.txt | tee ../git-metrics.txt)
```

<!-- gate: output -->
```text
commits shipped: 9
change lead time, median: 25.25 h
change lead time, mean:   25.50 h
deployment frequency: 4 deployments in 14 days (2.0 a week)
```

Nine of the 11 commits shipped. The two after `deploy-4` are in no deployment
yet, so they have no lead time. The median is the middle of the nine values in
`leads.txt`, one line for each shipped commit, with the tag, the commit and
the seconds between them:

```sh
cat leads.txt
```

<!-- gate: output -->
```text
deploy-1 c0c0465 82800
deploy-1 08270d0 153000
deploy-1 ab21e7d 176400
deploy-2 ebeafe8 7200
deploy-2 1302414 109800
deploy-3 a314f4f 21600
deploy-3 390e955 90900
deploy-3 c915588 103500
deploy-4 d296c2d 81000
```

Deployment frequency is the number of tags over the span from the first commit
to the last, rounded up to whole days: four deployments in 14 days, which is
2.0 a week. The median lead time is 25.25 hours: the fifth of the nine sorted values
in `leads.txt`, 90900 seconds.

Two cautions come with these numbers. The lead time starts at the committer
date, and a rebase gives the rebased commits a new committer date, the current
time, unless `--committer-date-is-author-date` is used
(<https://git-scm.com/docs/git-rebase>). A team that rebases before it merges
will read a shorter lead time than it has. And a tag is only as true as the
process that makes it: a tag marks that someone, or a script, said "deployed".
It does not show that production took the change.

Git also cannot see what happened after the deployment. It does not record
whether the service stayed healthy, whether anyone rolled back, or how long
recovery took. The next steps read those from the cluster.

### Lab steps 7c and 7d: a Git server and Argo CD inside the cluster

Argo CD needs a Git repository to read. The lab serves one from inside the
cluster with `git daemon`, so no Git host or registry account is involved. The
daemon speaks the `git://` protocol. Its upload-pack service, which sends the
repository to a reader, is enabled by default. Its receive-pack service, which
accepts a push, is disabled by default, because the protocol has no
authentication (<https://git-scm.com/docs/git-daemon>). The lab keeps that
default, so nothing can push over the network. The commits are made by
`kubectl exec` into the Pod, which pushes to the repository on its own disk.
The daemon is a stand-in for a Git host. A real host authenticates its users.

First the namespaces, each labelled `restricted` before anything runs in it:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The Git server is a Pod of the Argo CD image, which already carries `git`, so
no further image is pulled. It carries the
[baseline](../01-core-workloads/01-pods.md#baseline): no ServiceAccount token,
a non-root user, the default seccomp profile, no privilege escalation, a
read-only root filesystem and no capabilities. Git needs somewhere to write,
so `HOME` is `/tmp`, and `/tmp` and the repository directory `/srv/git` are
`emptyDir` volumes. The repository therefore lives only as long as the Pod.
The file also holds three NetworkPolicies. In `p11-10-git`, one denies all
ingress and egress and one allows port 9418 from the Argo CD repository
server. In `p11-10-app`, one denies all traffic, because the Deployment there
needs none. Save this as `git.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: git
  namespace: p11-10-git
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: git
  namespace: p11-10-git
  labels:
    app: git
spec:
  serviceAccountName: git
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: git
      image: quay.io/argoproj/argocd:v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335
      command: ["sh", "-c"]
      args:
        - |
          git init -q --bare -b main /srv/git/app.git
          exec git daemon --reuseaddr --export-all --base-path=/srv/git --listen=0.0.0.0 --port=9418
      env:
        - name: HOME
          value: /tmp
      ports:
        - containerPort: 9418
      readinessProbe:
        tcpSocket:
          port: 9418
        periodSeconds: 2
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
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
metadata:
  name: git
  namespace: p11-10-git
spec:
  selector:
    app: git
  ports:
    - port: 9418
      targetPort: 9418
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-git
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-repo-server
  namespace: p11-10-git
spec:
  podSelector:
    matchLabels:
      app: git
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-10-argocd
          podSelector:
            matchLabels:
              app.kubernetes.io/name: argocd-repo-server
      ports:
        - port: 9418
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

```sh
kubectl apply -f ns.yaml
kubectl apply -f git.yaml
kubectl -n p11-10-git wait --for=condition=Ready pod/git --timeout=180s
kubectl -n p11-10-git exec git -- git --version
```

<!-- gate: output -->
```text
namespace/p11-10-git created
namespace/p11-10-argocd created
namespace/p11-10-app created
serviceaccount/git created
pod/git created
service/git created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-repo-server created
networkpolicy.networking.k8s.io/default-deny created
pod/git condition met
git version 2.53.0
```

Argo CD comes from the same pinned Helm chart as
[07.04](../07-delivery/04-gitops-argocd.md), version 10.11.6, whose
application version is v3.5.6. The pin is deliberate and not the newest: the
latest Argo CD release on 2026-12-11 was v3.6.6, and this lab, like 07.04,
stays on v3.5.6. The script pulls the chart by version and refuses to
install it unless the pulled chart has the pinned digest:

```sh
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$ARGO_CHART" -d charts 2>&1 | tee pull.out | tail -2
grep -q "Digest: $ARGO_CHART_DIGEST" pull.out && echo "chart digest matches the pin" || { echo "chart digest differs from the pin, so nothing is installed"; exit 1; }
```

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
chart digest matches the pin
```

To keep Argo CD small, the lab installs only what a sync needs. Argo CD Core
is the headless install: it has no API server, no OIDC and no notification
controller, and it keeps the application controller and Redis, because the
controller uses Redis as a cache
(<https://argo-cd.readthedocs.io/en/stable/operator-manual/core/>). The lab's
values give the same shape on the pinned chart. They turn off the API server,
Dex, notifications and the ApplicationSet controller, which leaves the
application controller, the repository server and Redis, each with a memory
limit. The images are pinned by digest, with the tag in the value. Save the
values as `argo-values.yaml`:

```yaml
global:
  image:
    tag: "v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335"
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
    requests: {cpu: 50m, memory: 128Mi}
    limits: {memory: 384Mi}
repoServer:
  automountServiceAccountToken: false
  resources:
    requests: {cpu: 25m, memory: 64Mi}
    limits: {memory: 256Mi}
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: "8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"
  resources:
    requests: {cpu: 10m, memory: 16Mi}
    limits: {memory: 64Mi}
```

The namespace gets the same default-deny as the Git namespace, and two allows.
Pods in the namespace may talk to each other. The namespace may reach DNS in
`kube-system`, the Git Pod on port 9418 and the API server on port 6443. On
kind the API server is not a Pod that a selector can match, so its rule is an
`ipBlock`, and the script reads the address from the cluster's `kubernetes`
endpoint slice in the `default` namespace (`$APISERVER_IP` below), and stops
if it finds none. The first two policies are:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-10-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: same-namespace
  namespace: p11-10-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector: {}
  egress:
    - to:
        - podSelector: {}
```

and this is the third, `allow-dns-git-apiserver`, which has the same
`apiVersion`, `kind` and `metadata` shape in the same namespace, written as a
fragment because its last address is the one the script fills in:

```yaml
# allow-dns-git-apiserver, in namespace p11-10-argocd (a fragment)
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {port: 53, protocol: UDP}
        - {port: 53, protocol: TCP}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-10-git
          podSelector:
            matchLabels:
              app: git
      ports:
        - {port: 9418, protocol: TCP}
    - to:
        - ipBlock:
            cidr: $APISERVER_IP/32
      ports:
        - {port: 6443, protocol: TCP}
```

Apply the policies, install the chart, and read the Pods:

```sh
kubectl apply -f argo-policy.yaml
helm install argocd "charts/argo-cd-$ARGO_CHART.tgz" -n p11-10-argocd -f argo-values.yaml --wait --timeout 8m | head -3
kubectl -n p11-10-argocd get pods
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/same-namespace created
networkpolicy.networking.k8s.io/allow-dns-git-apiserver created
NAME: argocd
LAST DEPLOYED: Sat Dec 12 04:00:44 2026
NAMESPACE: p11-10-argocd
NAME                                  READY   STATUS      RESTARTS   AGE
argocd-application-controller-0       1/1     Running     0          23s
argocd-redis-dc95ddbf8-zph88          1/1     Running     0          24s
argocd-redis-secret-init-j52t9        0/1     Completed   0          29s
argocd-repo-server-7b77ccfd55-6bfw5   1/1     Running     0          24s
```

Three Argo CD Pods run: the application controller, Redis and the repository
server. The fourth Pod is the job that creates Redis's secret, and it has
completed. [07.04](../07-delivery/04-gitops-argocd.md) explains the GitOps
model, so this section does not.

### Lab steps 7e to 7h: two good revisions, a bad one and a rollback

Argo CD reads the repository through an Application. An AppProject limits that
Application to the `git://` source, one destination namespace and two kinds of
object, a ServiceAccount and a Deployment, and no cluster-scoped kinds. The
Application has automated sync with pruning. Save this as `argo-app.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p11-10
  namespace: p11-10-argocd
spec:
  description: DORA lab project
  sourceRepos:
    - "git://git.p11-10-git.svc.cluster.local/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p11-10-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ServiceAccount
    - group: apps
      kind: Deployment
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: catalog
  namespace: p11-10-argocd
spec:
  project: p11-10
  source:
    repoURL: git://git.p11-10-git.svc.cluster.local/app.git
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: p11-10-app
  syncPolicy:
    automated:
      prune: true
```

The Deployment that the repository carries is the Bookstore catalog's
stand-in, at the baseline. The script writes three versions of it. Version 1
and version 2 differ only in the `VERSION` variable. Version 3 sets `VERSION`
too, and it is the deliberate failure: its command is only `exec sleep 3600`,
so it never creates the file that the readiness probe reads, and its Pod never
becomes ready. `progressDeadlineSeconds` is 20, so the stall is reported after
20 seconds and not after the default 600. The script's `manifest` function
writes version 1 like this:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog
spec:
  replicas: 1
  progressDeadlineSeconds: 20
  selector:
    matchLabels:
      app: catalog
  template:
    metadata:
      labels:
        app: catalog
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sh", "-c", "touch /tmp/ready; exec sleep 3600"]
          env:
            - name: VERSION
              value: "v1"
          readinessProbe:
            exec:
              command: ["cat", "/tmp/ready"]
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

The script commits each version by `kubectl exec` into the Git Pod, which
clones the bare repository, writes `app/catalog.yaml`, commits and pushes
back to the repository's path. Two helpers do the waiting and the recording.
`settle` asks Argo CD to compare again, with the hard refresh annotation
`argocd.argoproj.io/refresh: hard`, so the lab does not wait for the poll.
Argo CD polls every 120 seconds with up to 60 seconds of jitter, a worst case
of three minutes
(<https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>). It then
waits until `status.history` ends at the commit and the health is the one
expected, and prints one line of JSON. The health log is a background loop
that stands in for a monitoring system. It writes the Application's health,
once every two seconds, with the time in epoch seconds. `$work` is the
script's temporary directory:

```sh
NS_GIT=p11-10-git NS_ARGO=p11-10-argocd NS_APP=p11-10-app
APP="kubectl -n $NS_ARGO get application catalog -o json"
# settle COMMIT EXPECTED: ask Argo CD to compare again (a hard refresh, so the lab
# does not wait for the 3 minute poll), wait until status.history ends at COMMIT,
# then until the health is the one expected. A rollout that should succeed is
# also waited for in the Deployment itself, so a stale Healthy cannot pass.
settle() {
  local i
  kubectl -n "$NS_ARGO" annotate application catalog argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 60); do
    $APP | jq -e --arg c "$1" '(.status.history // [])[-1].revision == $c' >/dev/null 2>&1 && break
    sleep 2
  done
  [ "$2" = Healthy ] && kubectl -n "$NS_APP" rollout status deploy/catalog --timeout=90s >/dev/null 2>&1
  for i in $(seq 1 60); do
    [ "$($APP | jq -r '.status.health.status')" = "$2" ] && break
    sleep 2
  done
  $APP | jq -c --arg c "$1" '{revision: .status.history[-1].revision[0:7], deployedAt: .status.history[-1].deployedAt, sync: .status.sync.status, health: .status.health.status, history_entries: (.status.history | length)}'
}
# A health log, the way a monitoring system would keep one: the Application's
# health, sampled every 2 seconds with the time in epoch seconds.
( while :; do
    echo "$(date -u +%s) $(kubectl -n "$NS_ARGO" get application catalog -o jsonpath='{.status.health.status}' 2>/dev/null)"
    sleep 2
  done ) > "$work/health.log" 2>/dev/null &
HEALTH_PID=$!
```

Revision 1 is the first sync. The lab applies the project and the Application,
reads back the source and the sync policy, and waits for Healthy:

```sh
kubectl apply -f argo-app.yaml
kubectl -n p11-10-argocd get application catalog -o jsonpath='{.spec.source.repoURL}{"\n"}{.spec.syncPolicy}{"\n"}'
```

<!-- gate: output -->
```text
appproject.argoproj.io/p11-10 created
application.argoproj.io/catalog created
git://git.p11-10-git.svc.cluster.local/app.git
{"automated":{"prune":true}}
```

```sh
settle "$C1" Healthy
```

<!-- gate: output -->
```text
{"revision":"dc8807e","deployedAt":"2026-12-11T23:01:20Z","sync":"Synced","health":"Healthy","history_entries":1}
```

Revision 2 is a good change, and it also becomes Healthy:

```sh
settle "$C2" Healthy
```

<!-- gate: output -->
```text
{"revision":"3766ee7","deployedAt":"2026-12-11T23:01:24Z","sync":"Synced","health":"Healthy","history_entries":2}
```

Revision 3 is a **deliberate failure**. Its Pod never becomes ready, so the
Deployment stalls and Argo CD reports the health as Degraded:

```sh
settle "$C3" Degraded
```

<!-- gate: output -->
```text
{"revision":"b1b29c1","deployedAt":"2026-12-11T23:01:27Z","sync":"Synced","health":"Degraded","history_entries":3}
```

The lab then waits two more seconds, so that the health log is sure to hold a
Degraded sample before the revert in the next step is pushed.

Then the lab reads the Deployment, its `Progressing` condition, and the sync
status and health of the Application:

```sh
kubectl -n p11-10-app get deploy,pods
kubectl -n p11-10-app get deploy catalog -o json | jq -c '.status.conditions[] | select(.type == "Progressing") | {type, status, reason}'
kubectl -n p11-10-argocd get application catalog -o json | jq -c '{sync: .status.sync.status, health: .status.health.status, message: .status.health.message}'
```

<!-- gate: output -->
```text
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/catalog   1/1     1            1           30s

NAME                           READY   STATUS        RESTARTS   AGE
pod/catalog-58c585b7cb-7bwcc   1/1     Running       0          26s
pod/catalog-597d6697c7-t5q7p   1/1     Terminating   0          30s
pod/catalog-6d6c6f66f5-kzg5k   0/1     Running       0          23s
{"type":"Progressing","status":"False","reason":"ProgressDeadlineExceeded"}
{"sync":"Synced","health":"Degraded","message":null}
```

The Application is `Synced`: Git and the cluster agree on revision 3. Only the
health is wrong. The `message` is `null` because `status.health.message` is
deprecated in Argo CD v3.5.6 ("this field is not used"), so the reason is not
there. It is on the Deployment's `Progressing` condition, printed on the line
above. The Pod of revision 2 is still `Running` and ready, the Pod
of revision 1 is terminating, and the Pod of revision 3 is `0/1`. The
Deployment's `Progressing` condition is `False` with the reason
`ProgressDeadlineExceeded`. By default `.spec.progressDeadlineSeconds` is 600
seconds, and the lab sets 20. Kubernetes "takes no action on a stalled
Deployment other than to report a status condition", so something above the
Deployment has to decide what happens next
(<https://kubernetes.io/docs/concepts/workloads/controllers/deployment/>).

The rollback is a commit. The Application has automated sync on, and Argo CD
does not roll back such an Application with its own command
(<https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>). Reverting
revision 3 in Git keeps Git the only write path, and it leaves the bad release
and its undoing side by side in one history. It also makes the rollback a
deployment of its own, which the metrics have to count. The script reverts the
latest commit inside the Git Pod, in the clone it used for the commits, and
pushes it back to the bare repository:

```sh
kubectl -n p11-10-git exec git -- sh -ec '
  cd /tmp/w && git pull -q origin main 2>/dev/null
  git revert --no-edit HEAD >/dev/null
  git push -q origin HEAD:main 2>&1
  git rev-parse HEAD'
```

The history on the Git server now shows the bad release and its revert:

```sh
kubectl -n p11-10-git exec git -- git --git-dir=/srv/git/app.git log --format='%h %s'
```

<!-- gate: output -->
```text
56c4dbb Revert "release v3"
b1b29c1 release v3
3766ee7 release v2
dc8807e release v1
```

Argo CD syncs the revert, and the Application is Healthy at revision
`56c4dbb`:

```sh
settle "$C4" Healthy
```

<!-- gate: output -->
```text
{"revision":"56c4dbb","deployedAt":"2026-12-11T23:01:52Z","sync":"Synced","health":"Healthy","history_entries":4}
```

### Lab steps 7i and 7j: the numbers, with kubectl and jq

The Application's `status.history` has one entry for each of these four syncs.
An entry holds an `id`, the `revision`, `deployStartedAt`, the time the sync
started, and `deployedAt`, the time the sync completed. The script saves the
Application as `app.json` and reads the entries with jq:

```sh
jq -r '.status.history[] | [.id, .revision[0:7], .deployStartedAt, .deployedAt] | @tsv' app.json
```

<!-- gate: output -->
```text
0   dc8807e 2026-12-11T23:01:20Z    2026-12-11T23:01:20Z
1   3766ee7 2026-12-11T23:01:23Z    2026-12-11T23:01:24Z
2   b1b29c1 2026-12-11T23:01:26Z    2026-12-11T23:01:27Z
3   56c4dbb 2026-12-11T23:01:52Z    2026-12-11T23:01:52Z
```

The status has a `health.lastTransitionTime` field, but it holds only the time
of the latest health change. Argo CD sets it to the current time whenever the
health status differs from the one before (`persistAppStatus` in the v3.5.6
`controller/appcontroller.go`) and keeps no earlier value. After the rollback
it shows when the Application turned Healthy, and the time that it turned
Degraded is gone. So the lab samples the health itself and keeps a log. Read
while the Application is still Degraded, the field gives the start of the
failure, and a platform that polls it often enough can log each change. The
`jq` program `dora.jq` joins three inputs: the history, the health log, and a
file of commit times that the script reads from the Git server with `git log
--format='%H %ct'`:

```sh
cat dora.jq
```

<!-- gate: output -->
```text
def hms: if . == null then "n/a" else floor as $s | if $s < 60 then "\($s) s" else "\($s / 60 | floor) min \($s % 60) s" end end;
def median: sort | if length % 2 == 1 then .[length / 2 | floor] else (.[length / 2 - 1] + .[length / 2]) / 2 end;
($health | split("\n") | map(select(length > 0) | split(" ") | {t: (.[0] | tonumber), s: .[1]})) as $samples
| ($commits | split("\n") | map(select(length > 0) | split(" ") | {(.[0]): (.[1] | tonumber)}) | add) as $ct
| [.status.history[] | {id, revision, rev: .revision[0:7], deployedAt, at: (.deployedAt | fromdateiso8601)}] as $d
| [range(1; $samples | length) as $k
   | select($samples[$k].s == "Degraded" and $samples[$k - 1].s != "Degraded")
   | $samples[$k].t] as $turned
| [range(0; $d | length) as $i
   | $d[$i] as $x
   | (if $i + 1 < ($d | length) then $d[$i + 1].at else 9999999999 end) as $end
   | ([$turned[] | select(. >= $x.at and . < $end)][0]) as $dg
   | $x + {lead: (if $ct[$x.revision] then $x.at - $ct[$x.revision] else null end),
           degraded: ($dg != null),
           recovery: (if $dg then (([$samples[] | select(.t > $dg and .s == "Healthy")][0].t) as $r | if $r then $r - $x.at else null end) else null end)}
   | . + {failed: .degraded}] as $rows
| ($rows | map(select(.failed))) as $bad
| {rows: $rows,
   deployments: ($rows | length),
   span: ($rows[-1].at - $rows[0].at),
   failed: ($bad | map(.rev)),
   change_fail_rate: (($bad | length) * 100 / ($rows | length)),
   recovery: ($bad | map(.recovery)),
   lead_median: ($rows | map(.lead | select(. != null)) | median)}
| . + {summary: [
    "deployments:                 \(.deployments) in \(.span | hms)",
    "failed deployments:          \(.failed | length) (\(.failed | join(", ")))",
    "change fail rate:            \(.failed | length) / \(.deployments) = \(.change_fail_rate)%",
    "failed deployment recovery:  \(.recovery | map(if . == null then "not recovered" else hms end) | join(", "))",
    "change lead time, median:    \(.lead_median | hms)"]}
```

The program holds the rules, and they are choices, so they are worth stating:

- A deployment is **failed** when the health turns Degraded in the window that
  runs from its `deployedAt` to the next deployment's. A Degraded state
  carried over from an earlier deployment is not a turn.
- **Recovery time** runs from the failed deployment's `deployedAt` to the
  first Healthy sample after the turn.
- **Lead time** runs from the commit time on the Git server to `deployedAt`.
- **Change fail rate** is the failed deployments over all deployments,
  including the rollback.

Run it on the three inputs, then print one row for each deployment and the
summary:

```sh
jq --rawfile health health.log --rawfile commits commits.txt -f dora.jq app.json > dora.json
jq -r '.rows[] | [.id, .rev, .deployedAt, (if .degraded then "turned Degraded" else "never Degraded" end), (if .lead == null then "no commit time" else "\(.lead) s" end)] | @tsv' dora.json
jq -r '.summary[]' dora.json
```

<!-- gate: output -->
```text
0   dc8807e 2026-12-11T23:01:20Z    never Degraded  3 s
1   3766ee7 2026-12-11T23:01:24Z    never Degraded  1 s
2   b1b29c1 2026-12-11T23:01:27Z    turned Degraded 1 s
3   56c4dbb 2026-12-11T23:01:52Z    never Degraded  2 s
deployments:                 4 in 32 s
failed deployments:          1 (b1b29c1)
change fail rate:            1 / 4 = 25%
failed deployment recovery:  26 s
change lead time, median:    1 s
```

Four deployments, one failure, so the change fail rate is 1 / 4 = 25%. The
failed deployment was `b1b29c1`, revision 3, and the service was back 26
seconds after its `deployedAt`. A failed deployment that has not recovered by
the end of the health log has no later Healthy sample. The program then gives
that deployment a `null` recovery and prints `not recovered`, and a commit with
no commit time gets a `null` lead time that the median leaves out, so a
revert that fails too does not stop the program.

**What did not work first.** The first rule was different: a deployment
counted as failed when the last health sample inside its window was not
Healthy. One run of the lab passed with it, and the next run failed its check,
because the commits came within seconds of each other and the good revision 2
was still `Progressing` when revision 3 arrived. It counted two failures and a
50% fail rate. A good deployment was counted as failed because the next change
arrived before its health had settled. The rule above looks for the moment the
health turns Degraded instead, and that fixed it. The earlier runs are not in
the committed transcript.

The health log is sampled every two seconds, so the recovery time is only as
exact as that interval. A real platform keeps health as a time series in its
monitoring system, and reads the same turns from it.

The script then prints the four numbers in one table, with the Git-only
figures from 7b beside the figures from Argo CD. It takes the Git figures from
`git-metrics.txt` and the Argo CD figures from `dora.json`:

```sh
gl=$(sed -n 's/^change lead time, median: *//p' git-metrics.txt)
gf=$(sed -n 's/^deployment frequency: //p' git-metrics.txt)
al=$(jq -r '.lead_median | if . == null then "n/a" else "\(floor) s" end' dora.json)
af=$(jq -r '"\(.deployments) in \(.span) s"' dora.json)
cf=$(jq -r '"\(.failed | length) / \(.deployments) = \(.change_fail_rate)%"' dora.json)
rc=$(jq -r '.recovery | map(if . == null then "not recovered" else "\(.) s" end) | join(", ")' dora.json)
{
  printf '%-34s %-38s %s\n' 'metric' 'Git alone (step 7b)' 'Argo CD history and health (step 7i)'
  printf '%-34s %-38s %s\n' 'deployment frequency' "$gf" "$af"
  printf '%-34s %-38s %s\n' 'change lead time (median)' "$gl" "$al"
  printf '%-34s %-38s %s\n' 'change fail rate' 'not in Git' "$cf"
  printf '%-34s %-38s %s\n' 'failed deployment recovery time' 'not in Git' "$rc"
}
```

It prints:

<!-- gate: output -->
```text
metric                             Git alone (step 7b)                    Argo CD history and health (step 7i)
deployment frequency               4 deployments in 14 days (2.0 a week)  4 in 32 s
change lead time (median)          25.25 h                                1 s
change fail rate                   not in Git                             1 / 4 = 25%
failed deployment recovery time    not in Git                             26 s

(the lab commits and syncs within seconds, so its lead time on the right is pipeline latency, not review and waiting time)
(the fifth DORA metric, deployment rework rate, and the security measures of 18.03 are not computed here)
```

The right-hand lead time is 1 s because the lab commits and syncs within
seconds. That is pipeline latency, and it says nothing about review and
waiting time, which is where the 25.25 hours of the Git-only column come from.
The frequency and recovery figures come from a 32-second run, so they show the
arithmetic and not how a team performs.

What the numbers do and do not measure. A Degraded health is a stand-in for
"requires immediate intervention", and it is not the same thing. A hotfix that
never turns the health Degraded would not count as a failure here. The revert
is a deployment and enters the history and the count. The lab does not
compute deployment rework rate. The history is also not a record of every
attempt. In Argo CD v3.5.6, `controller/sync.go` calls `persistRevisionHistory`
only when the operation is not a dry run, syncs the whole Application (no
`syncOp.Resources`) and ended in a successful phase. So `status.history` holds
only syncs that succeeded. A sync that fails, such as a rejected manifest or a
failed hook, leaves no entry, and the failure rule above cannot see it. The
change fail rate read from the history counts only deployments that succeeded
and then turned the health Degraded. A real platform also reads
`status.operationState`, which holds the operation, its phase and its
message (the errors, typically), and a platform should export it.

### Lab steps 7k and 7l: what it costs, and clean up

Argo CD's memory is the cost of this measurement. The script reads each
running container's `memory.current` from its cgroup, then the limits from the
Pod specs:

```sh
for p in $(kubectl -n p11-10-argocd get pods --field-selector=status.phase=Running -o name); do
  b=$(kubectl -n p11-10-argocd exec "$p" -- cat /sys/fs/cgroup/memory.current)
  echo "$p $((b / 1048576)) MiB"
done
kubectl -n p11-10-argocd get pods --field-selector=status.phase=Running -o json |
  jq -r '.items[] | .metadata.name as $n | .spec.containers[] | "\($n) limit \(.resources.limits.memory)"'
```

<!-- gate: output -->
```text
pod/argocd-application-controller-0 202 MiB
pod/argocd-redis-dc95ddbf8-zph88 6 MiB
Defaulted container "repo-server" out of: repo-server, copyutil (init)
pod/argocd-repo-server-7b77ccfd55-6bfw5 42 MiB
argocd-application-controller-0 limit 384Mi
argocd-redis-dc95ddbf8-zph88 limit 64Mi
argocd-repo-server-7b77ccfd55-6bfw5 limit 256Mi
```

This is one reading, taken with one Application. The controller used 202 MiB
of its 384Mi limit, Redis 6 MiB of 64Mi and the repository server 42 MiB of
256Mi. The script took each figure once, so use them as a starting point for
sizing, not as a result.

Clean up deletes the Application, the release, the namespaces and the CRDs.
Helm keeps the three CRDs when it uninstalls a chart, because of their
resource policy, so the script deletes them itself:

```sh
kubectl -n p11-10-argocd delete application catalog --wait=false
helm uninstall argocd -n p11-10-argocd --wait --timeout 3m
kubectl delete ns p11-10-git p11-10-argocd p11-10-app --wait=true --timeout=3m
kubectl get crd -o name | grep 'argoproj\.io' | xargs kubectl delete --wait=true --timeout=2m
```

<!-- gate: output -->
```text
application.argoproj.io "catalog" deleted from p11-10-argocd namespace
These resources were kept due to the resource policy:
[CustomResourceDefinition] applications.argoproj.io
[CustomResourceDefinition] applicationsets.argoproj.io
[CustomResourceDefinition] appprojects.argoproj.io

release "argocd" uninstalled
namespace "p11-10-git" deleted
namespace "p11-10-argocd" deleted
namespace "p11-10-app" deleted
customresourcedefinition.apiextensions.k8s.io "applications.argoproj.io" deleted
customresourcedefinition.apiextensions.k8s.io "applicationsets.argoproj.io" deleted
customresourcedefinition.apiextensions.k8s.io "appprojects.argoproj.io" deleted
```

Then it counts what is left:

```sh
echo "p11-10 namespaces left: $(kubectl get ns -o name | grep -c p11-10)"
echo "argoproj.io CRDs left: $(kubectl get crd -o name | grep -c 'argoproj\.io')"
echo "ClusterRoles left from the chart: $(kubectl get clusterrole -o name | grep -c argocd)"
```

<!-- gate: output -->
```text
p11-10 namespaces left: 0
argoproj.io CRDs left: 0
ClusterRoles left from the chart: 0
```

All three counts are zero. The script exits 0 only when every check in it
passed, and it did.

What this section does not cover: deployment rework rate, which is named and
not measured; reading the same numbers from Prometheus or from Argo CD's own
metrics; a hotfix that does not degrade health; failed sync
operations, which `status.history` does not record (see above) and which this
lab does not provoke; and Argo CD v3.6.x, since the lab pins v3.5.6.

## How it works under the hood

- **Crossplane is the operator pattern ([ch.02](02-operator-development.md))
  generalised into a composition engine.** A **`Provider`** is a packaged
  controller (an OCI package via `pkg.crossplane.io`) that teaches the cluster
  to manage a class of resources: a cloud's, or *in-cluster* objects
  (provider-kubernetes); a **`ProviderConfig`** supplies its credentials/
  identity (here `InjectedIdentity` = the provider's own ServiceAccount, the
  in-cluster analog of [Part 10
  ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)'s workload
  identity). A **`CompositeResourceDefinition` (XRD)** *creates a new CRD* (a
  new high-level API the apiserver then serves like any built-in: that is why
  the claim dry-runs `no matches` until the XRD is installed). A
  **`Composition`** is the reconcile *recipe*: given one XR, a pipeline of
  **functions** (the current model: `function-patch-and-transform` etc.)
  renders the set of managed/provider resources and Crossplane's controllers
  drive the world to match, **continuously** (level-triggered, idempotent, the
  *identical* loop semantics as [ch.02](02-operator-development.md)/[Part 00
  ch.06](../00-foundations/06-declarative-api-model.md), which is why a deleted
  child is healed back).
- **XR vs Claim, and why v2 changes the term.** In Crossplane **v1**, an XRD
  defaulted to *cluster-scoped* (`scope: LegacyCluster`) and you defined
  **`claimNames`**: a developer created a *namespaced* **Claim** which Crossplane
  bound to a cluster-scoped **Composite Resource (XR)**: Claim = the
  namespaced developer handle, XR = the cluster-scoped real thing. In
  **Crossplane v2** (`apiextensions.crossplane.io/v2`) the XR is itself
  **`scope: Namespaced`** and you create it **directly** in a namespace: the
  separate Claim is **legacy** (still supported via `scope: LegacyCluster` +
  `claimNames` for back-compat). This guide teaches the **v2 namespaced-XR
  model** (current, better isolation, simpler) and names the legacy Claim so
  the term, and older clusters/tutorials, make sense. Either way the
  developer-facing object is a small, namespaced, RBAC-scopable API; the
  guardrail expansion is identical.
- **Guardrails by construction = the Composition is the only producer.** The
  developer's RBAC lets them create a `BookstoreEnvironment` (2 fields) and
  *nothing else* in that path; only Crossplane's provider ServiceAccount (the
  ClusterRole in step 1, scoped to the kinds the recipe emits, plus `bind`
  on `view`, see [Part 05 ch.01](../05-security/01-authn-authz-rbac.md)) can
  create the namespace/RBAC/quota/NetworkPolicy. So a tenant *cannot* produce an
  un-restricted, unbounded, un-isolated environment, not because a reviewer
  caught it, but because the only path from their API to real objects is the
  Composition, which always emits the hardened stack. This is the structural
  difference between "guardrails as policy you might violate" and "guardrails as
  the construction itself"; PSA/Kyverno ([Part 05 ch.02](../05-security/02-pod-security.md)/[Part
  05 ch.03](../05-security/03-supply-chain.md)) then sit *behind* it as the
  admission backstop: defense in depth.
- **Backstage is a catalog + a templating/scaffolding engine, not a control
  plane.** The **catalog** ingests `catalog-info.yaml` entities (Component/
  System/API/Resource/Group) into a graph: the inventory and ownership map. A
  **`Template`** (`scaffolder.backstage.io`) declares input **parameters** (a
  JSON-schema form) and ordered **steps** (`fetch:template` a skeleton →
  `publish:github`/open a PR → `catalog:register`). Crucially Backstage does
  **not** apply anything to the cluster; its scaffolder **commits to Git**, and
  **GitOps** ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)) +
  **Crossplane** do the actual provisioning. So Backstage is the *front door
  and inventory*; the *write path is still Git*; the *expansion* is still
  Crossplane/Argo: clean separation, each layer doing one job.
- **Score / portable spec is intent-translation, same principle one layer
  down.** A developer writes a single `score.yaml` (containers, resources,
  dependencies, platform-agnostic); a platform implementation (`score-compose`,
  `score-k8s`) *translates* it to the concrete target (a Compose file, or
  Kubernetes manifests fed into *this* golden path). It is the Crossplane idea
  (high-level intent → controller expands it) applied to the **workload**
  rather than the **environment**, and it composes: Score for the *what*, the
  XRD/Composition for the *where it runs*, GitOps for *how it ships*.
- **"Platform as a product" is an operating model, and it has failure modes.**
  Team Topologies frames the platform team as a **platform team** offering a
  product to **stream-aligned** (product) teams; the product's job is to
  **reduce their cognitive load**. The measurable signals are **adoption** (a
  golden path nobody walks is dead weight), **DORA** (does the road improve
  deployment frequency, change lead time, change fail rate, or failed
  deployment recovery time? The last was called MTTR until 2023, and a fifth
  metric, deployment rework rate, was added in 2024; the [DORA
  section](#measuring-the-road-with-the-dora-metrics) has the sources), and
  explicitly **cognitive load** (did the abstraction *remove* Kubernetes
  detail, or *add* Crossplane+Backstage detail on top?). The dominant
  anti-pattern, an elaborate IDP built on unvalidated assumptions, is why
  build-vs-buy is real (Backstage and commercial IDPs are months of work to
  operate) and why the right answer is frequently *less platform*, bought or
  kept simple, validated against real team demand: the
  [ch.02](02-operator-development.md) "build only your own domain, run it like
  a product, don't build what nobody asked for" rule, scaled to the entire
  developer interface.

## Production notes

> **In production: the golden path must make guardrails the *construction*, not
> a gate, and keep a policy backstop.** The whole value is that a self-service
> request can *only* yield the hardened/bounded/isolated stack ([Part 05](../05-security/02-pod-security.md)/[Part
> 01 ch.03](../01-core-workloads/03-resources-and-qos.md)/[Part 02
> ch.06](../02-networking/06-network-policies.md)/[Part 08
> ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)), enforced
> by the Composition being the *only* producer (least-privilege provider RBAC),
> with **PSA + Kyverno/VAP** ([Part 05 ch.02](../05-security/02-pod-security.md)/[Part
> 05 ch.03](../05-security/03-supply-chain.md)/[ch.01](01-admission-webhooks.md))
> as the admission backstop behind it. Guardrails a developer can negotiate
> around are not guardrails; defense in depth (constructed *and* enforced) is.

> **In production: deliver the platform through GitOps; Crossplane/Backstage do
> not bypass it.** Backstage's scaffolder **commits to Git**; Argo CD/
> ApplicationSet ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)/[ch.06](06-multi-cluster-and-fleet.md))
> reconcile; Crossplane provisions from declared state. Nothing in the platform
> should hold cluster credentials or `kubectl apply` out of band: the platform
> *inherits* the [Part 07 ch.04](../07-delivery/04-gitops-argocd.md) trust
> boundary (Git is the only write path), and Crossplane's providers must use
> scoped identity ([Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)),
> never broad static credentials. Run Crossplane/Backstage **in their own
> namespaces**, pinned (chart + provider versions), monitored like any
> production component ([ch.02](02-operator-development.md)).

> **In production: operate Crossplane Compositions like the production software
> they are.** An XRD is a **cluster-wide API contract** and a Composition is
> reconcile logic teams depend on; version XRDs deliberately (additive,
> defaulted fields; never break a served version: the [ch.02](02-operator-development.md)
> CRD-versioning discipline applies *identically*), test Compositions
> (`crossplane composition render`, piped into `crossplane resource validate`,
> in CI), pin every Provider
> package, scope provider RBAC to exactly what the recipe emits, and roll
> Composition changes progressively (a bad Composition is a fleet-wide blast
> radius: the same care as a bad operator [ch.02](02-operator-development.md)
> or a bad ApplicationSet [ch.06](06-multi-cluster-and-fleet.md)).

> **In production: it is a product; measure adoption/DORA/cognitive load, and
> don't build what nobody asked for.** Track **adoption** (teams actually on
> the golden path), **DORA** (deployment frequency, change lead time, change
> fail rate, failed deployment recovery time: does the road *improve*
> delivery?), and **cognitive load** (did the
> abstraction remove Kubernetes detail or add platform detail?). Start with the
> **narrowest** path real teams requested; **buy** (a commercial IDP) or
> **stay simple** (GitOps + a couple of golden-path templates, *no* full
> Backstage) when that beats building; a Backstage portal is months to operate.
> A platform with no users is the most expensive way to add cognitive load.

> **In production: keep the delivery numbers outside the controller, and read
> lead time from Git.** `status.history` keeps only as many revisions as
> `revisionHistoryLimit` allows. An Application with no `revisionHistoryLimit`
> keeps its last 10 entries (`RevisionHistoryLimit = 10` in
> `pkg/apis/application/v1alpha1/application_defaults.go` at v3.5.6, and the
> list is cut with `Trunc` on every append), and zero stores no history. A
> team that deploys more than 10 times between two reads loses records without
> a warning, so read the history at least as often as ten deployments take.
> The history holds only syncs that succeeded (`controller/sync.go`), so a
> change fail rate taken from it misses a sync that failed outright; read
> `status.operationState` too. Argo CD keeps no health transitions to read:
> `status.health.lastTransitionTime` holds only the latest one, and the start
> of a failure is overwritten once the Application is Healthy again. So export
> the history and a sampled health log to the monitoring system you own, on a
> schedule, and take lead time from Git commit dates, not from the sync time.
> The history is also what a rollback reads, so keep the limit above the
> number of rollbacks you may need.

> **In production (managed, EKS/GKE/AKS):** providers ship platform building
> blocks: **EKS Blueprints / GKE (Config Controller is hosted
> Config Connector) / AKS + Azure Service Operator**, plus managed Argo/fleet
> ([ch.06](06-multi-cluster-and-fleet.md)) and managed databases ([Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)). The **golden-path model
> is portable** (an XRD/Composition + a Backstage template + GitOps); the
> *infra provider*, *fleet/identity mechanism*, and *managed data tier* are
> provider-specific. Prefer the provider's hosted control-plane/identity
> primitives over self-operating Crossplane where they fit, and reserve a
> self-built platform for the org-specific abstractions ([ch.02](02-operator-development.md))
> no provider ships.

## Quick Reference

```sh
# Crossplane: its own namespace, at the restricted level (no registry entry)
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: crossplane-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
EOF
helm repo add crossplane-stable https://charts.crossplane.io/stable && helm repo update
helm install crossplane crossplane-stable/crossplane -n crossplane-system \
  --version 2.4.3 --wait --set rbacManager.deploy=false \
  --set-json 'podSecurityContextCrossplane={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'podSecurityContextRBACManager={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'securityContextCrossplane={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
  --set-json 'securityContextRBACManager={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
# Step 1 also applies the DeploymentRuntimeConfig, the Provider and the Function.
# Wait for both packages before anything else:
kubectl wait --for=condition=Healthy provider/provider-kubernetes --timeout=300s
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout=300s

# The golden path, in this order: XRD -> Composition -> request namespace ->
# claim. The Function and Provider must be Healthy before the Composition.
kubectl apply -f examples/bookstore/platform/crossplane-xrd.yaml
kubectl apply -f examples/bookstore/platform/crossplane-composition.yaml
kubectl apply -f examples/bookstore/platform/bookstore-env-claim.yaml
kubectl get bookstoreenvironment -n platform-tenants           # SYNCED / READY
kubectl get rolebinding,resourcequota,limitrange,networkpolicy \
  -n bookstore-tenant-acme

# Provider rights, checked without changing anything
PROVIDER="system:serviceaccount:crossplane-system:bookstore-paved-road"
kubectl auth can-i bind clusterrole/cluster-admin --as="$PROVIDER"   # no
kubectl auth can-i get secrets -A --as="$PROVIDER"                  # no

# Backstage: the Template is the lesson; the portal is not installed here

# DORA from data the platform already has (the section "Measuring the road")
# Lead time and frequency from Git: one annotated tag for each deployment
git for-each-ref --sort=creatordate --format='%(refname:short) %(creatordate:unix)' 'refs/tags/deploy-*'
# Deployment times from the Argo CD Application
kubectl -n p11-10-argocd get application catalog -o json |
  jq -r '.status.history[] | [.id, .revision[0:7], .deployedAt] | @tsv'
# Compare again now instead of waiting for the poll
kubectl -n p11-10-argocd annotate application catalog argocd.argoproj.io/refresh=hard --overwrite
# Roll back an automated-sync Application with a commit, not a command
git revert --no-edit <bad-commit> && git push
# Sample the health for recovery time; lastTransitionTime keeps only the last
echo "$(date -u +%s) $(kubectl -n p11-10-argocd get application catalog -o jsonpath='{.status.health.status}')"   # repeat every few seconds
# A sync that failed is not in status.history; its phase is in status.operationState
kubectl -n p11-10-argocd get application catalog -o jsonpath='{.status.operationState.phase}'
```

Minimal skeletons are not repeated here. The full manifests are in the steps
above and in [`examples/bookstore/platform/`](../examples/bookstore/platform/).

Checklist:

- [ ] Golden path = **self-service API** (XRD claim) whose **only** expansion
      is the guide's hardened, bounded and isolated stack: guardrails **by
      construction**, with admission as the backstop
- [ ] Crossplane in its own namespace at the **restricted** level, with the
      chart's container and pod values set, and no registry exception
- [ ] Provider and function pods under a DeploymentRuntimeConfig that carries
      the baseline and fixes the provider's ServiceAccount name
- [ ] Crossplane's RBAC manager off (`rbacManager.deploy=false`), so the
      provider holds only the binding this chapter writes
- [ ] Provider rights: only the kinds the recipe writes and Crossplane's own
      managed-resource kinds, `bind` on `view` alone, no Secrets, no
      `cluster-admin` binding; checked with `kubectl auth can-i --as`
- [ ] Requester rights limited to the request namespace
- [ ] Composed objects are **namespaced** `kubernetes.m.crossplane.io` Objects
      in the XR's namespace; pinned chart and provider versions
- [ ] Delivered via **GitOps** ([Part 07
      ch.04](../07-delivery/04-gitops-argocd.md)/[ch.06](06-multi-cluster-and-fleet.md));
      composes with the **`BookstoreTenant` operator**
      ([ch.02](02-operator-development.md)) and **ApplicationSet**
- [ ] XRD/Composition versioned and tested like production software: additive
      schema, `crossplane composition render` in CI, progressive rollout
      ([ch.02](02-operator-development.md) discipline)
- [ ] It is a **product**: measure **adoption / DORA / cognitive load**; build
      the **narrowest** path real teams asked for
- [ ] The four DORA numbers come from Git dates, deployment records and a
      health log that you can reproduce, under the current names. The fifth
      metric, deployment rework rate, is named and not measured
- [ ] Every Crossplane CR carries the documented **CRD-intrinsic dry-run**
      note; the Backstage `Template` is a YAML-valid **non-k8s carrier**

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **What is the difference between Crossplane and a Terraform module that provisions the same RDS instance?**
   <details><summary>Show answer</summary>

   Terraform is *imperative-from-plan*: you run `terraform apply` and the engine reconciles once. Crossplane is *continuous reconciliation*: the `Provider` controller watches the cloud resource and drifts it back if someone changes it via the console, like a Deployment controller for cloud infra. Crossplane also stores the desired state as Kubernetes objects, so RBAC, GitOps, and the same controller patterns apply uniformly. Terraform wins for bootstrapping the cluster (you need *something* to make the cluster before Crossplane can run). Crossplane wins for day-2 self-service inside the cluster.

   </details>

2. **A developer needs an S3 bucket. The platform team built a `BookstoreTenant` XRD that creates a namespace + RBAC + Postgres + quota, but no S3 bucket. How does the developer get a bucket, and what's the trade-off in extending the XRD vs adding a separate `Bucket` claim?**
   <details><summary>Show answer</summary>

   Two options: (a) **Extend the XRD** to include an optional `spec.buckets[]` field. Composition adds an S3 `Bucket` Composite Resource per declared bucket. Pros: single declarative tenant manifest. Cons: every change to the XRD requires versioned migration, more coupling. (b) **Add a separate XRD `BookstoreBucket`**: developers create both objects independently. Pros: smaller blast radius per change, easier to evolve. Cons: developers must compose them themselves. The platform-engineering discipline: extend the XRD when the resource is *always* needed; add a separate claim when it's optional. The Backstage scaffolder template can render both shapes from one developer-facing form.

   </details>

3. **The "platform as a product" framing means measuring adoption. What three metrics would you track?**
   <details><summary>Show answer</summary>

   (1) **Adoption**: number of teams/services using the golden path vs going
   around it (e.g. `kubectl apply -f` vs Backstage scaffolder;
   `BookstoreTenant` count). (2) **DORA**: deployment frequency, change lead
   time, change fail rate, and failed deployment recovery time (formerly MTTR,
   renamed in 2023). Does the platform make these better than self-managed
   teams? (3) **Cognitive load**: developer survey + support-ticket volume per
   service-team: is the platform reducing the burden of running Kubernetes, or
   has it just moved the burden? A platform that nobody adopts is failing
   regardless of how clever the architecture is.

   </details>

4. **Hands-on: write a Crossplane XRD `BookstoreTenant` with one field `spec.tier: free|premium`. Author a Composition that creates Namespace + ResourceQuota where `premium` gets 4 CPU and `free` gets 1 CPU. Apply two tenants, one of each tier. What does drift detection look like if you `kubectl edit` the ResourceQuota directly?**
   <details><summary>What you should see</summary>

   Crossplane reconciles the ResourceQuota back to what the Composition declared; your `kubectl edit` change is reverted within seconds. The reconciler reads the XR's `spec.tier`, renders the desired ResourceQuota, and patches the live object back. This is "infrastructure has a controller now"; drift is rejected without a CI bot. The only way to change the quota is to change the tier (or the Composition logic), which is what the platform team intended.

   </details>

5. **When is platform engineering the wrong choice for an organisation?**
   <details><summary>Show answer</summary>

   When (a) the engineering org is small enough that one cluster + a shared README is cheaper than building and maintaining XRDs + Backstage; (b) the workloads are too heterogeneous for a golden path to be useful (every service is bespoke); (c) the platform team can't sustain investment: a half-built platform is worse than no platform because it adds an abstraction that breaks. The signal that platform engineering is *right*: multiple service teams asking for the same thing repeatedly (Postgres + bucket + namespace + RBAC), with enough scale that one-off provisioning is the constraint. Don't build a platform nobody asked for.

   </details>

6. **The recipe cannot make a namespace outside the `bookstore-tenant-` prefix,
   because the Composition adds the prefix. What can still create one, and which
   control closes that gap?**
   <details><summary>Show answer</summary>

   A hand-written object, or a later edit to the Composition, can. The
   provider's ServiceAccount may create any namespace, and RBAC cannot restrict
   `create` to a name pattern, so the prefix is only a convention in the recipe.
   A ValidatingAdmissionPolicy that matches requests from that ServiceAccount and
   allows only names with the prefix closes it. It belongs with policy as code,
   in [05.07](../05-security/07-admission-control-and-policy-as-code.md).

   </details>

7. **Argo CD shows the Application `Healthy` and `Synced` after a bad release
   was reverted. What does the revert change in the four numbers, and which
   number did the Degraded period feed?**
   <details><summary>Show answer</summary>

   The revert is a deployment of its own. It adds an entry to
   `status.history`, so it counts in deployment frequency and in the
   denominator of the change fail rate, and its lead time runs from the revert
   commit to its own `deployedAt`. The bad release is the failure, so it is
   the numerator: in the lab, 1 failed of 4 deployments is 25%, and without
   the revert it would be 1 of 3. The Degraded period feeds failed deployment
   recovery time, which runs from the bad release's `deployedAt` to the first
   Healthy sample, 26 seconds in the lab. A revert that itself failed would be
   another failed deployment.

   </details>

8. **Why can failed deployment recovery time not be read from
   `status.health.lastTransitionTime`, and what does the lab do instead?**
   <details><summary>Show answer</summary>

   The field holds only the time of the latest health change. After the
   rollback it shows when the Application turned Healthy, and the time that
   it turned Degraded has been overwritten. The lab samples the Application's
   health every two seconds, writes one line for each sample, and finds the
   sample where the health turned Degraded and the first Healthy one after
   it. The recovery time is only as exact as the sampling interval. A real
   platform would keep the health as a time series in its monitoring system.

   </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.11, "Building Platform Services"
  & ch.16, "Platform Abstractions"**: the internal-platform thesis, the
  build-vs-buy boundary, golden paths, and abstractions over raw Kubernetes:
  the backbone of this chapter (paired with ch.12 "Multitenancy" for the
  guardrail/isolation framing the paved road productises).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Controller* (ch.27) & *Operator*
  (ch.28)**: the reconcile-loop pattern Crossplane generalises into a
  composition control plane: read here as "operational knowledge as a
  *composable, self-service API*", the producer-side discipline from
  [ch.02](02-operator-development.md) scaled to the platform.
- Official: Crossplane docs <https://docs.crossplane.io/> (Composite Resource
  Definitions, Compositions, Providers; the v2 namespaced-XR model and the
  legacy Claim), provider-kubernetes
  <https://github.com/crossplane-contrib/provider-kubernetes>, Backstage
  <https://backstage.io/docs/overview/what-is-backstage> (software catalog &
  the scaffolder/software templates), and Score <https://docs.score.dev/>;
  Team Topologies / "platform as a product"
  <https://teamtopologies.com/>.
- Crossplane v2.4 docs: composite resource definitions (the namespaced
  scope and what a namespaced composite may compose), the command
  reference (`crossplane composition render`, `crossplane resource
  validate`), and runtime configs for provider and function pods:
  <https://docs.crossplane.io/latest/composition/composite-resource-definitions/>,
  <https://docs.crossplane.io/latest/cli/command-reference/>.
- provider-kubernetes README, including the in-cluster RBAC step this
  chapter does not copy: <https://github.com/crossplane-contrib/provider-kubernetes>.
- Kubernetes RBAC: escalation prevention, the `bind` verb, and why
  `create` cannot be limited by resource name:
  <https://kubernetes.io/docs/reference/access-authn-authz/rbac/>.
- dora.dev, the metrics guide: <https://dora.dev/guides/dora-metrics/>. The
  five metrics, their definitions and their two factors. The four keys page,
  <https://dora.dev/guides/dora-metrics-four-keys/>, keeps the old name in its
  URL and describes the same five, and the history page,
  <https://dora.dev/insights/dora-metrics-history/>, gives the changes from
  2014 to 2024 that the DORA section lists.
- Argo CD: Core, the headless install the lab's values follow,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/core/>; and
  automated sync, with its polling interval and why a rollback command is
  refused, <https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>.
- Kubernetes, Deployments: the progress deadline and the
  `ProgressDeadlineExceeded` condition,
  <https://kubernetes.io/docs/concepts/workloads/controllers/deployment/>.
- In this guide: the security measures that sit beside the DORA metrics are in
  [18.03](../18-devsecops-practice/03-maturity-drivers-and-metrics.md#mttd-and-mttr-next-to-the-dora-metrics),
  and the GitOps model the lab uses is in
  [07.04](../07-delivery/04-gitops-argocd.md).
