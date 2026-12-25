# 01: The managed Kubernetes model

> What you actually buy with **EKS / GKE / AKS**: the **shared-responsibility
> split** (the provider owns, runs, scales, backs up, and *SLAs* the control
> plane + etcd; **you** own nodes, workloads, networking wiring, cloud-IAM
> mapping, in-cluster security, and the app SLOs), how managed
> control-plane **versioning / auto-upgrade / skew** differs from the
> self-managed flow of [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md),
> the **managed-vs-self-managed** (kubeadm / Cluster API) decision,
> **regions/AZs** and zonal-vs-regional control planes + node spread, and the
> **cost shape** (a flat control-plane fee vs the node bill): applied by
> placing each Bookstore tier on a managed cluster and naming which failures
> the provider absorbs versus which stay yours.

**Estimated time:** ~60 min read · ~60 min hands-on

**Prerequisites:** [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md): cluster lifecycle baseline this chapter contrasts with · [Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md): control-plane components the provider now hides

**You'll know after this:**

- articulate the EKS/GKE/AKS shared-responsibility split in concrete terms
- compare managed control-plane upgrade flow against the self-managed kubeadm
  flow
- choose between managed and self-managed (kubeadm / Cluster API) for a given
  workload
- size a zonal vs regional control plane against an AZ-failure scenario
- read a cloud bill and separate control-plane fee from node spend
- choose a managed compute mode and say which Pods it refuses and how you leave
  it

<!-- tags: cloud, eks, gke, aks, foundations, day-2 -->

## Why this exists

Every chapter so far ran on **kind**: one machine, one container "cluster",
*you* are the entire control plane and the entire data plane. [Part 08
ch.01](../08-day-2-operations/01-cluster-lifecycle.md) already drew the line:
provisioning is a spectrum of *"who runs the control plane"*, and at the far
end the **managed** providers hide it entirely. This Part is where the guide
crosses that line and goes deep on the real thing: the Bookstore on a cloud
cluster.

The first thing that breaks when you move off kind is not a manifest; it is
an **assumption about ownership**. On kind you patch the apiserver, you snapshot
etcd ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)), you choose
the CNI. On EKS/GKE/AKS you do *none* of that, and trying to is the first
mistake (there is no apiserver Pod to `kubectl get`, no etcd endpoint, no
`/etc/kubernetes/pki`). But the inverse mistake is worse: assuming "managed"
means "the provider handles reliability". It does not. The provider SLAs the
**control plane's availability**; the moment a Bookstore Pod is `CrashLooping`,
a NetworkPolicy is silently a no-op, a zonal disk pins `postgres-0` to a dead
AZ, or you over-provisioned nodes into a five-figure bill; that is **entirely
yours**, and no SLA covers it.

So this chapter exists to draw the **shared-responsibility boundary** precisely,
before any provisioning ([ch.02](02-provisioning-and-iac.md)), identity
([ch.03](03-cloud-identity.md)), networking ([ch.04](04-cloud-networking-and-load-balancing.md)),
storage ([ch.05](05-cloud-storage-and-data.md)), or cost/autoscaling
([ch.06](06-node-autoscaling-cost-multicloud.md)) work, because every one of
those chapters is an instance of "this side of the line is the provider's,
that side is yours, and confusing them is the production incident". The
reference is *Production Kubernetes* (Deployment Models / A Path to
Production).

> **Almost nothing in this Part runs on a cloud.** A managed control plane
> cannot run in a kind cluster. A few GKE checks were run on a live cluster
> (GKE 1.37.1-gke.1552000, 2026-11-04): read-only kubectl and gcloud commands,
> and an audit-log probe that used a throwaway namespace and Secret, deleted
> afterwards. No EKS or AKS cluster was created for this Part, and the rest of
> the provider behaviour is **cited, not run**: each claim links to the
> provider's own documentation, checked on 2026-10-31. The compute-modes
> section under How it works under the hood was written on 2026-12-21 from
> provider pages only. No Auto Mode, Fargate, Autopilot or Automatic cluster
> was created, and the 2026-11-04 GKE run was a Standard cluster. Cloud
> commands are **illustrative** and are for clusters you own. Wherever a piece
> can still be shown locally (the boundary reasoning, the Bookstore manifests
> that are unchanged on cloud, a client dry-run) it is. No output is ever
> faked.

## Mental model

**A managed Kubernetes cluster is a cleaved machine: the provider operates the
half above the API, you operate the half below it, and the API server is the
seam.**

- **The provider owns and *SLAs* the control plane.** kube-apiserver,
  kube-controller-manager, kube-scheduler, and **etcd** (with its backups,
  encryption at rest, and HA) run in the provider's account, invisible to you.
  You get an **API endpoint** and an uptime SLA. EKS, and AKS on a paid tier
  with zones, both commit **99.95%** for that endpoint. Read the exact SLA:
  it covers the API endpoint, **not** your workloads. You cannot SSH the
  control plane, cannot `etcdctl` it, and cannot change apiserver flags. AKS
  states that customers cannot alter its managed components.
- **You own everything that runs your app.** Worker **nodes** (their OS image/
  AMI, kubelet version, autoscaling, patching cadence; even "managed node
  groups" are *your* EC2/Compute instances on *your* bill), every **workload**,
  the **networking wiring** (VPC/subnets, the CNI choice where offered,
  Services/Ingress/NetworkPolicy), the **cloud-IAM ↔ Kubernetes-identity**
  mapping ([ch.03](03-cloud-identity.md)), **in-cluster security** (RBAC, PSA,
  policy; Part 05 is unchanged on cloud), and the **application SLOs**.
- **Versioning becomes a negotiation, not a command.** [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md)'s rule still holds:
  apiserver first, never skip a minor, kubelet within n-3, the deprecated-API
  audit is *still yours*. What changes: you no longer run `kubeadm upgrade
  apply`; you **request** a control-plane upgrade (the provider performs the
  apiserver→cm/sched→etcd dance behind its SLA) and then **you** roll the node
  pools. The provider also imposes a **supported-version window** (a minor
  gets 12 to 14 months of standard support: AKS 12, EKS and GKE 14; a paid
  extended support or LTS option stretches that to about 24 to 26 months) and
  **maintenance windows**; drift onto an end-of-support minor and you get a
  *forced* upgrade.
- **Region / AZ topology is now a first-class design input.** A cloud region
  is several **Availability Zones** (independent failure domains). Who sets
  the control plane's zone spread depends on the provider: EKS runs it across
  three AZs, AKS on the Standard tier spreads it across zones where the region
  has them, and GKE lets you choose a **zonal** cluster (one zone, so an outage
  there can take the API with it) or a **regional** one (control plane
  replicated across zones). **Your nodes** must *also* be spread across AZs (a
  node pool per AZ, or a multi-AZ pool) or a single-AZ failure takes the
  Bookstore down regardless of how HA the control plane is.
- **The cost shape inverts.** kind is free. A managed cluster is **a flat
  control-plane fee per cluster**. EKS publishes **$0.10 per cluster-hour**,
  about $73 a month at 730 hours; the other providers set their own rates, and
  GKE Autopilot bills Pod resources rather than nodes (check each pricing
  page). On top of that come **the node bill** (the large, variable part),
  data egress, load balancers ([ch.04](04-cloud-networking-and-load-balancing.md)),
  and disks ([ch.05](05-cloud-storage-and-data.md)). The control-plane fee is
  the *small, predictable* number; **nodes are where the money is and where
  [ch.06](06-node-autoscaling-cost-multicloud.md)/[Part 06
  ch.06](../06-production-readiness/06-capacity-and-cost.md) FinOps applies**.

The trap to hold onto: **"managed" removes the *control-plane* toil, not the
*operational* responsibility.** Every Part 00–09 discipline (probes, PDBs,
NetworkPolicy, RBAC, right-sizing, backups of *your data*) is exactly as much
your job on EKS as on kind; the provider just stopped you from also having to
babysit etcd.

## Threats and controls

| Threat | Control this chapter teaches | Goes deeper |
|---|---|---|
| Misreading who secures a layer, so a gap has no owner | The split per provider in [Who secures what](#who-secures-what) | RBAC: [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| An API endpoint open to the internet by default | Check the endpoint access setting on day one, since EKS starts public, and a GKE cluster with a public endpoint and no authorised networks is the same trap | [10.04](04-cloud-networking-and-load-balancing.md) |
| Secrets read with no record of who read them | Know what the provider encrypts, and turn on the logs that are yours | KMS: [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md); audit: [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md) |
| An out-of-support minor that the provider upgrades for you | Track each end-of-support date and upgrade on your own schedule | [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) |

## Who secures what

Each provider draws the line in its own documentation. The matrix gives the
default for each area, and the notes under it name the provider page behind
each row. Checked 2026-10-31, and the GKE audit-logging cell 2026-11-04.
The Node OS row is the default for node groups, node pools and Standard
clusters. On EKS Auto Mode, GKE Autopilot and AKS Automatic the provider
patches and replaces the nodes, so read the Node OS note below the matrix.

```
 AREA                     EKS            GKE                     AKS
 Control plane and etcd   provider       provider                provider
 Audit logs               you, opt in    writes only by default  shared
 Node OS and patching     you            shared                  shared
 Kubernetes upgrades      shared         shared                  shared
 RBAC and IAM mapping     you            you                     you
 Workload security        you            you                     you
 Secrets management       you            you                     you
```

- **Control plane.** EKS runs and secures the control plane, including its
  nodes and etcd. GKE hardens and patches it. AKS maintains and operates all
  of its Kubernetes components, etcd included.
- **Audit logs.** EKS sends control plane logs to CloudWatch only for the log
  types you enable, and they are off by default. GKE's Admin Activity logs for
  the API server are always on, and they record the changes you make to
  Kubernetes resources. Reads are not recorded by default, so a Secret `get`
  leaves no entry, because Data Access logs are off until you enable them. See
  the *Enable audit logging* section of
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/audit-logging>.
  AKS shares platform monitoring with you: you enable the diagnostic
  settings.
- **Control-plane trust.** The provider can see your objects, so know what it
  can reach. EKS says no person can access the plaintext keys that protect
  etcd. GKE audit-logs the SSH sessions of its Site Reliability Engineers.
  Those logs sit in Google's internal audit infrastructure, available for
  forensics and security response, and the docs do not say customers can read
  them. AKS support cannot sign in to your agent nodes without your
  permission, and its cluster role is granted only under an active ticket,
  with just-in-time access.
- **Node OS.** On EKS managed node groups AWS builds patched AMIs and you
  deploy them. Self-managed nodes are entirely yours. GKE hardens and patches
  the node OS and expects Standard node pools to stay on automatic upgrades.
  AKS publishes node images weekly and expects them applied within 90 days.
  That is the default for node groups, node pools and Standard clusters, as
  the matrix row shows. On EKS Auto Mode, GKE Autopilot and AKS Automatic the
  provider creates and replaces the nodes and patches them on its own
  schedule, within the disruption settings you set. See "Managed compute
  modes, decided" under How it works under the hood.
- **Upgrades.** Shared on all three. You trigger or schedule them, and each
  provider upgrades a version that has run out of support (see
  [How it works](#how-it-works-under-the-hood)).
- **Secrets.** EKS encrypts all Kubernetes API data with envelope encryption
  by default from 1.28, under an AWS-owned key unless you bring your own. GKE
  encrypts cluster state at the file-system layer by default. Application-layer
  secrets encryption is opt-in on GKE: you turn it on with a Cloud KMS key
  through `--database-encryption-key`, and which objects it covers depends on
  the cluster's key-value store. On AKS, secrets management is yours.
- **Workload security.** Yours on every provider. AKS lists RBAC, Pod security
  and secrets management as customer areas. GKE leaves RBAC and IAM policy,
  container images and data with you. EKS leaves node and container
  configuration and platform IAM with you.

## Diagrams

### Diagram A: the shared-responsibility boundary (Mermaid)

The seam is the API server. Everything in the provider box you cannot see or
touch and it is SLA'd; everything in your box is your job exactly as in Parts
00–09.

```mermaid
flowchart TB
    subgraph provider["PROVIDER owns + operates + SLAs (you cannot see/touch this)"]
        api["kube-apiserver<br/>(the API endpoint + its uptime SLA)"]
        cm["kube-controller-manager"]
        sch["kube-scheduler"]
        etcd[("etcd<br/>+ provider backups (not yours to restore)<br/>+ encryption at rest, HA across zones")]
        cpupg["control-plane patching/upgrade<br/>(apiserver-first, behind the SLA)"]
    end

    subgraph you["YOU own + operate (exactly as in Parts 00-09)"]
        nodes["worker nodes / node pools<br/>(AMI/OS image, kubelet version,<br/>node autoscaling, patching: yours<br/>except on Auto Mode, Autopilot, Automatic)<br/>YOUR bill"]
        wl["workloads<br/>(Deployments/StatefulSets, probes,<br/>PDBs, right-sizing, app SLOs)"]
        net["networking wiring<br/>(VPC/subnets, CNI choice,<br/>Service/Ingress/NetworkPolicy)"]
        iam["cloud-IAM <-> K8s identity mapping<br/>(IRSA or EKS Pod Identity, GKE Workload<br/>Identity, Microsoft Entra Workload ID; ch.03)"]
        sec["in-cluster security<br/>(RBAC, PSA, policy — Part 05)"]
        data["YOUR data backups<br/>(Postgres PVC — Velero/snapshots,<br/>Part 08 ch.02)"]
    end

    kubectl(["kubectl / GitOps / CI"]) -->|"requests over the API endpoint"| api
    api -. "the SEAM: provider side above, your side below" .- nodes
    cpupg -. "you REQUEST an upgrade;<br/>provider performs CP part,<br/>then YOU roll node pools<br/>(not on Auto Mode, Autopilot, Automatic)" .-> nodes
    nodes --> wl
    net --> wl
    iam --> wl
    sec --> wl
    wl --> data
```

### Diagram B: managed vs self-managed decision matrix (ASCII)

```
 WHO RUNS THE CONTROL PLANE? — pick by who must own etcd/upgrades ───────────

  dimension              MANAGED (EKS/GKE/AKS)     SELF-MANAGED (kubeadm /
                                                    Cluster API)
  ─────────────────────────────────────────────────────────────────────────
  control plane + etcd   provider's job + SLA       YOURS (run, patch, back
                         (you can't etcdctl it)      up, HA, cert-rotate it)
  control-plane upgrade  request it; provider does  YOU: kubeadm upgrade
                         apiserver->cm/sched->etcd   apply (Part 08 ch.01)
  node pools/upgrades    yours (surge/rolling),     yours (drain/uncordon)
                         except Auto Mode,
                         Autopilot, Automatic**
  deprecated-API audit   YOURS (always)             YOURS (always)
  CNI / dataplane        provider default OR your   fully your choice
                         choice (ch.04)
  cost                   flat CP fee + nodes        nodes only (no CP fee)
                                                     — but you pay in OPS toil
  version freedom        provider-supported window  any version you can run
                         (12-14 mo standard/minor,  (you own EOL risk)
                         24-26 mo w/ paid extended
                         or LTS; then forced upgrade)
  air-gapped / on-prem   no (cloud only)*           yes (kubeadm/CAPI on prem)
  team to run it         small (no CP on-call)      a real cluster-ops team

  CHOOSE MANAGED when: you run on a cloud, want etcd/CP off your on-call,
    and accept the version window + CP fee. (The default for ~all cloud
    Kubernetes — Bookstore targets this.)
  CHOOSE SELF-MANAGED when: on-prem/air-gapped, need a version/flag the
    provider won't allow, or fleet-of-clusters via Cluster API (ch.02).
  * provider "on-prem" editions (EKS Anywhere / GKE on-prem(Anthos) / AKS
    Arc/hybrid) blur this — out of scope here; the model still applies.
  ** those three modes create, patch and replace the nodes for you; see
     "Managed compute modes, decided" below.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds **no manifests**; it is the conceptual map for the Part. The
Bookstore manifests do **not change** to run on a managed cluster (that is the
point of standardising on portable Kubernetes APIs); what changes is *which
side of the boundary* each operational concern lives on. This Hands-on is
**illustrative** (provisioning a managed cluster is
[ch.02](02-provisioning-and-iac.md) and needs an account of your own); the
parts that *are* runnable locally are marked.

### 1. Where each Bookstore tier lands on a managed cluster (runnable: the reasoning)

The Bookstore's seven tiers map onto the boundary like this. Nothing here is a
manifest edit; it is the placement decision you make per tier:

```
 TIER (Bookstore)        WHERE IT RUNS          PROVIDER ABSORBS    YOU OWN
 ─────────────────────────────────────────────────────────────────────────────
 storefront (web)        your node pool         CP reachability     pods, HPA,
 catalog   (Go API)      (stateless, spot-OK    (apiserver up so     PDB, the
 orders    (Go API)       — ch.06); spread      kubectl/controllers  Ingress/LB
 payments-worker          across AZs            keep working)        wiring,
                                                                     app SLOs
 ─────────────────────────────────────────────────────────────────────────────
 postgres (StatefulSet)  your node pool +       CP reachability     the DATA
                         a CLOUD block disk      ONLY. NOT your      backup
                         (EBS/PD/AzDisk, ch.05)  Postgres data,      (Velero/
                         — ZONAL: pins the Pod   NOT the PVC bytes,  snapshot,
                         to one AZ               NOT a DROP TABLE    Part 08
                                                                     ch.02)
 redis / rabbitmq        your node pool         CP reachability     these are
 (in-cluster here)                              (if in-cluster)      yours
 ─────────────────────────────────────────────────────────────────────────────
 etcd / apiserver /      PROVIDER's account     ALL of it (run,     nothing —
 scheduler / cm           (you never see it)     patch, HA, back     you can't
                                                  up, SLA)            even see it
```

The decisive subtlety: **`postgres-0`'s data is your responsibility even
though the cluster is "managed".** A managed control plane means a provider
restores *etcd* after a control-plane failure; it does **not** mean your
Bookstore catalogue rows come back. [Part 08
ch.02](../08-day-2-operations/02-backup-and-dr.md) already proved this with the
three-layers model; on a managed cluster Layer 1 (etcd) becomes the provider's
and Layers 2 (Git) + 3 (the Postgres PVC, via Velero/CSI snapshot) stay
**yours**, which is *exactly* the DR posture the Bookstore standardised on.

### 2. Which failures the provider absorbs vs which are yours (the table that matters)

```
 FAILURE                                   WHO HANDLES IT
 ─────────────────────────────────────────────────────────────────────────────
 an etcd member dies                       PROVIDER (you never know)
 apiserver instance crashes                PROVIDER (LB'd; SLA covers it)
 control-plane minor upgrade               PROVIDER performs it — but YOU
                                            choose WHEN + roll the node pools
 a worker node dies                        YOU (cluster autoscaler / the
                                            scheduler reschedule — ch.06; the
                                            provider only supplies the VM;
                                            on Auto Mode, Autopilot and
                                            Automatic the provider also
                                            replaces the node)
 a Bookstore Pod CrashLoops                YOU (probes/rollback — Part 01)
 a NetworkPolicy is a silent no-op         YOU (CNI must enforce — ch.04 /
                                            Part 02 ch.06)
 zonal disk pins postgres-0 to a dead AZ   YOU (topology + restore — ch.05 /
                                            Part 08 ch.02)
 a DROP TABLE / logical data corruption    YOU (Velero/PITR — Part 08 ch.02;
                                            the SLA never covers your data)
 you over-provisioned nodes -> huge bill   YOU (right-sizing/FinOps — ch.06 /
                                            Part 06 ch.06)
 the whole REGION goes down                shared: provider runs the CP
                                            multi-AZ, but a multi-REGION app
                                            is YOUR architecture (ch.06)
```

> **Honest cloud-account note.** Standing up the managed cluster these tiers
> run on is [ch.02](02-provisioning-and-iac.md) (`eksctl`/`gcloud`/`az`/
> Terraform/Cluster API) and requires a real account; deploying the Bookstore
> onto it is shown there with the established registry-image caveat. What is
> **runnable now, on kind**: every Bookstore manifest is *unchanged* for
> managed clusters (only GA APIs, proven by the [Part 08
> ch.01](../08-day-2-operations/01-cluster-lifecycle.md) deprecated-API audit),
> so `kubectl apply -k examples/bookstore/kustomize/overlays/dev` on kind is a
> faithful rehearsal of the *workload* half of the boundary; only the
> *provider* half (etcd, the CP upgrade, the cloud LB/disk) is what a cloud
> account adds.

## How it works under the hood

- **The three managed offerings, structurally.** **Amazon EKS** runs the
  control plane in an AWS-owned account across three AZs, exposed as an API
  endpoint that is public by default on new clusters (private access and
  public CIDR limits are options). Compute is one of five modes:
  *self-managed* nodes, *managed node groups*, *Fargate* (serverless Pods),
  *EKS Auto Mode* (AWS creates, patches and replaces the instances), or
  *Karpenter* if you install it. DaemonSets run in every mode except
  Fargate, which has none. **Google GKE** has two modes: **Standard**, with
  optional node pool auto-creation, where you manage node pools; and
  **Autopilot**, where Google manages the nodes too. You declare Pods, billed
  per Pod resource, and the boundary shifts further toward the provider, but
  the *app SLO is still yours*. A Standard cluster can run chosen workloads
  in Autopilot mode through a compute class. Both modes pay the same
  per-cluster management fee, and both run DaemonSets, though Autopilot
  refuses privileged ones without a partner allowlist. **Azure AKS** runs a
  managed control plane (free tier or an SLA-backed paid tier). Nodes are VM
  Scale Set node pools on Standard, node auto-provisioning on Standard, or
  **AKS Automatic**, where AKS manages the node pools. All of them run
  DaemonSets, and Automatic enforces baseline Pod Security on them. In all
  three the **control plane is the provider's and the API server is the
  seam**. The node modes, the DaemonSet and privileged Pod rules, the fee
  model and the default CNI are *below* the seam, and are the subject of
  [ch.02](02-provisioning-and-iac.md)–[ch.06](06-node-autoscaling-cost-multicloud.md).
  The per-mode rules are in "Managed compute modes, decided", at the end of
  this section.
- **Why you cannot `etcdctl` a managed cluster.** etcd lives in the provider's
  account, and you get no etcd endpoint to use, as [Part 08
  ch.02](../08-day-2-operations/02-backup-and-dr.md) describes. The provider
  keeps its own etcd backups for its recovery, and you cannot restore your
  cluster from them: AKS documents automated etcd backups every 30 minutes
  that customers cannot access. The consequence is *not* a limitation
  to work around; it is *why* the Bookstore's DR is Git (declarative) +
  Velero (data): that posture is identical on self-managed and managed, so the
  app does not care who runs etcd.
- **Managed control-plane versioning and the skew policy.** The [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md) version-skew rules are
  *upstream policy* and apply unchanged: the apiserver is the reference,
  controller-manager/scheduler within n-1, **kubelet within n-3 and never
  ahead**, kubectl ±1. The mechanical difference on managed: the provider
  upgrades the control plane (apiserver→cm/sched→etcd) as one SLA'd operation
  you *trigger* (a console click / `eksctl upgrade cluster` / `gcloud
  container clusters upgrade` / `az aks upgrade`), then **you** upgrade each
  **node pool** (except on EKS Auto Mode, GKE Autopilot and AKS Automatic,
  where the provider replaces the nodes): a *surge or rolling* replacement (new-version nodes added,
  old ones cordoned/drained honoring **PDBs**, [Part 06
  ch.05](../06-production-readiness/05-reliability-and-disruptions.md), then
  deleted). GKE **release channels** (rapid/regular/stable/extended; Extended
  takes only newer patches within the minor during standard support) and AKS
  auto-upgrade channels can upgrade the control plane *and* nodes
  automatically. EKS managed node groups are not upgraded when the control
  plane is, so the node step stays yours. Opt in deliberately, and keep
  manifests on **GA APIs** so an auto-upgrade is a non-event (the property the
  Bookstore already has).
- **The supported-version window is a hard constraint, not advice.** EKS gives
  a minor 14 months of standard support and then 12 months of extended
  support. Extended support is on by default and billed per cluster-hour.
  When the last window closes, EKS upgrades the control plane on its own
  schedule, at any time, with no notice before the update. GKE gives at least
  14 months of standard support and up to 24 with its Extended channel, which
  carries an extra per-cluster fee. AKS gives 12 months of community support,
  and LTS adds a year on the Premium tier, which you must opt into. From
  1 June 2027, AKS upgrades a cluster that stays on an unsupported version
  after a 60-day grace period (AKS supported versions, checked 2026-10-31,
  cited). It
  notifies you first, but that upgrade ignores your maintenance window, does
  not stop for deprecated APIs, and can override a PDB that blocks a node
  drain. GKE has forced upgrades too. A cluster outside the Extended channel
  is eventually upgraded to the next supported minor before standard support
  ends, though not while it uses deprecated APIs, and a maintenance exclusion
  can defer it. At the end of standard support GKE upgrades the cluster
  anyway, and only an emergency exclusion can delay that, by up to 90 days.
  GKE also gradually auto-upgrades nodes on a version past end of support,
  whether or not auto-upgrade is enabled.
  [GKE versioning](https://docs.cloud.google.com/kubernetes-engine/versioning).
  A cluster you "never touch" can therefore *still* move, which is why
  the
  [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) deprecated-API
  audit (`pluto`/`kubent`, `apiserver_requested_deprecated_apis`) is *more*
  important on managed, not less. The Bookstore is deliberately clean here
  (only `apps/v1`, `batch/v1`, `networking.k8s.io/v1`, `policy/v1`,
  `autoscaling/v2`, `rbac.authorization.k8s.io/v1`, `scheduling.k8s.io/v1`,
  plus documented CRD groups), so a forced minor bump is a non-event.
- **Zonal vs regional control plane, and node spread, are *separate*
  decisions.** A multi-AZ control plane (the usual production choice: EKS
  always; GKE *regional* clusters; AKS on the Standard tier where the region
  has zones) survives a single-AZ outage *for the API*. It does **nothing** for
  your workloads unless your **node pools are also AZ-spread** and your stateful
  Pods tolerate the zonal-disk pin ([ch.05](05-cloud-storage-and-data.md)).
  The Bookstore's existing `topologySpreadConstraints` and
  `podAntiAffinity` ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md))
  are exactly the workload-side mechanism that makes multi-AZ *nodes*
  actually deliver HA; they were written for kind's single node "preferred",
  and on a real multi-AZ cluster a `topologyKey:
  topology.kubernetes.io/zone` constraint makes them bite (the existing
  manifests already carry the hostname-spread; zone-spread is the cloud
  refinement).
- **The cost shape, mechanically.** Control-plane fee = a flat hourly charge
  per cluster. EKS publishes $0.10 per cluster-hour. AKS's **Free tier** has no
  cluster fee and no financially backed uptime SLA; the Standard and Premium
  tiers carry the SLA, and their rates are on AKS's pricing page. GKE charges
  the same $0.10 per cluster-hour management fee in Standard and Autopilot,
  whatever the cluster size or topology, and Autopilot adds Pod-resource
  billing on top. The GKE free tier gives $74.40 of monthly credit per billing
  account, which equals one free Autopilot or zonal Standard cluster a month,
  so one zonal cluster's fee can net to zero on the bill. That is the credit
  at work, not a missing charge.
  **Nodes** = standard
  VM pricing × node count × time: the dominant, variable cost, and the one
  the cluster autoscaler/Karpenter and right-sizing
  ([ch.06](06-node-autoscaling-cost-multicloud.md), [Part 06
  ch.06](../06-production-readiness/06-capacity-and-cost.md)) actually move.
  Plus **data egress** (cross-AZ and internet traffic: a real, often
  surprising line item), **load balancers** ([ch.04](04-cloud-networking-and-load-balancing.md)),
  and **EBS/PD/Azure-Disk volumes** ([ch.05](05-cloud-storage-and-data.md)).
  The lesson: optimising the CP fee is pointless; optimising nodes is where
  FinOps lives.

### Managed compute modes, decided

Cited, not run; checked 2026-12-21. The provider pages are in Further
reading.

Below the API seam each provider offers a ladder of compute choices, from
"you run the VMs" to "you declare Pods". Each mode answers four questions:
who owns the node, what a Pod may ask of it, what the bill counts, and how
you leave. The two rules that break most workloads first are DaemonSets and
privileged Pods, so they get their own part below.

Nothing in this section ran. The callout near the top of this chapter says
that a few GKE checks ran on 2026-11-04, and the GKE note in
[ch.03](03-cloud-identity.md) says that run was on a Standard cluster and
that Autopilot was not tested. No EKS or AKS cluster was created, and no
Auto Mode, Fargate, Autopilot or Automatic cluster was created for this
section.

The autoscalers are covered in [ch.06](06-node-autoscaling-cost-multicloud.md)
and are not repeated here: Cluster Autoscaler, Karpenter, GKE node
auto-provisioning and AKS node auto-provisioning. This section adds the node
ownership and Pod admission side. EKS Auto Mode and the node provisioning in
AKS Automatic are both Karpenter-based.

GKE operations for engineers who know EKS are in
[10.11](11-gke-for-eks-engineers.md). AKS operations for engineers who know EKS
are in [10.12](12-aks-for-eks-engineers.md).

What was not checked, and so is not claimed:

- **Prices.** No per-instance Auto Mode rate, no Autopilot rate and no AKS
  Automatic rate was read. The Azure pricing page showed placeholder values
  for Automatic when it was read. The tables name the billing unit and
  nothing more.
- **Autopilot back to Standard.** The migration page describes a move to a
  new cluster. No in-place conversion either way is described on the pages
  read, and whether a documented path other than a new cluster exists for
  Autopilot to Standard was not established.
- **AKS Automatic system namespaces.** Deployment Safeguards says you can
  exclude namespaces. Whether hostPath or privileged Pods are blocked in the
  system namespaces was not established.
- **Auto Mode and privileged Pods.** No AWS page read says in so many words
  that Auto Mode supports privileged Pods. The tables say "not blocked by
  the mode", which is what the security overview says about `securityContext`
  and host mounts.

#### The modes, provider by provider

Sources for each table are in Further reading, under "Compute modes".

**Amazon EKS**

Who owns the node, GPUs and billing:

| Mode | Who patches nodes | GPUs | Billing unit |
|---|---|---|---|
| Managed node groups | AWS builds the patched AMI, you roll it | Yes, in a GPU node group | EC2, EBS and cluster hours; no group fee |
| Self-managed nodes | You | Yes | EC2 prices |
| Fargate | AWS patches Pods and may evict them | Not available | Per Pod vCPU and memory, per second |
| Auto Mode | AWS creates, patches and replaces nodes; 21-day maximum life, which a PDB cannot extend | Yes; drivers and plugins included | EC2 plus an Auto Mode charge |
| Karpenter you install | You, through the AMI and NodePool | Yes; you deploy the device plugin | EC2 you own |

Pod rules, upgrades and the way out:

| Mode | DaemonSets | Privileged Pods | Upgrade control | Way out |
|---|---|---|---|---|
| Managed node groups | Yes | Your Pod Security level decides | You start the update; PDBs respected | Migrate to Auto Mode |
| Self-managed nodes | Yes | Your Pod Security level decides | You, with the self-managed update steps | Not stated on the pages read |
| Fargate | None; use a sidecar | Not supported | AWS; Pods can be deleted | Migrate to Auto Mode |
| Auto Mode | Yes | Not blocked by the mode; SELinux and read-only root still apply | Auto Mode; respects PDBs and NodePool budgets until the 21-day maximum node life, then disrupts the node regardless | Disabling is destructive |
| Karpenter you install | Yes; sizing counts them | Your Pod Security level decides | NodePool disruption settings you set | Migrate to Auto Mode; AWS suggests running one of the two |

**Google GKE**

Who owns the node, GPUs and billing:

| Mode | Who patches nodes | GPUs | Billing unit |
|---|---|---|---|
| Standard | Shared, as in the matrix above | Yes; driver automatic from 1.30.1-gke.1156000 | Compute Engine instances and the cluster fee |
| Standard with node pool auto-creation | GKE creates and manages the pools | Yes; driver automatic from 1.32.2-gke.1297000 | Compute Engine instances and the cluster fee |
| Autopilot | Google | Yes, listed types; driver automatic | Pod resource requests; node-based for specific hardware |

Pod rules, upgrades and the way out:

| Mode | DaemonSets | Privileged Pods | Upgrade control | Way out |
|---|---|---|---|---|
| Standard | Yes | Allowed for Standard workloads | Auto-upgrade on by default | A new Autopilot cluster, or a compute class for chosen workloads |
| Standard with node pool auto-creation | Yes | Allowed for Standard workloads | Auto-upgrade on by default | Not stated on the pages read |
| Autopilot | Yes, non-privileged and within requests | Refused, unless a partner allowlist covers it, from 1.32.2-gke.1652000 | Release channel, default Regular | A new Standard cluster; no in-place conversion described |

**Azure AKS**

Who owns the node, GPUs and billing:

| Mode | Who patches nodes | GPUs | Billing unit |
|---|---|---|---|
| Node pools on VM Scale Sets (Standard) | You run the system pools; node image upgrades manual by default | AKS-managed GPU pool, or your device plugin | VMs, plus the tier fee on a paid tier |
| Node auto-provisioning on Standard | NAP rolls nodes to new images automatically by default; you gate it with a node OS maintenance window, PDBs and Karpenter disruption budgets | N-series NodePool; managed GPU in the AKSNodeClass | VMs |
| Automatic | AKS; NodeImage channel, cluster on the stable channel at N-1 | Yes, as on Standard | VMs and the Standard tier; managed system pool VMs not billed to you |

Pod rules, upgrades and the way out:

| Mode | DaemonSets | Privileged Pods | Upgrade control | Way out |
|---|---|---|---|---|
| Node pools on VM Scale Sets (Standard) | Yes; no AKS limit found | Allowed by default; Pod Security default is Privileged | You, with optional channels | To Automatic: preview, with a long requirements table |
| Node auto-provisioning on Standard | Yes; no AKS limit found | Allowed by default, as on Standard | Node Kubernetes version follows the control plane | Back to Manual needs the autoprovisioned nodes removed first |
| Automatic | Yes, also on system nodes | Rejected by baseline Pod Security in Enforce, unless the namespace is excluded | Maintenance window; deprecated API use stops an upgrade | To Standard: supported, with a self-managed system pool |

Microsoft announced Automatic as generally available in September 2025.
Standard to Automatic migration is in preview. The Automatic limits page says
migration from the base SKU is not supported, while the migration page says it
is supported in preview, so check both pages before you plan a move.

#### DaemonSets and privileged Pods

A DaemonSet runs one Pod on every node. That makes it the usual shape for a
runtime detector, a log agent, or a storage or network agent, and the mode
decides whether it may run at all.

Fargate has no DaemonSets. AWS says: "Daemonsets aren't supported on Fargate.
If your application requires a daemon, reconfigure that daemon to run as a
sidecar container in your Pods." Every other mode in the tables above allows
a DaemonSet, bounded by that mode's Pod rules.

The Bookstore's runtime detector shows the trade. Chapter
[05.08](../05-security/08-audit-detection-and-incident-response.md) says: "The
DaemonSet still mounts host paths, and the lab does not test a lower Pod
Security level for it, so Falco's namespace is labelled `privileged`." The
cases below are a reading of the cited rules for that DaemonSet. Nothing was
run in any of these modes.

- **Fargate:** cannot run it. With no DaemonSets, a node-level probe has no
  place to run.
- **Autopilot:** privileged containers are refused unless a partner allowlist
  covers the workload, and host paths are read-only and limited to
  `/var/log`. The partner page lists many security vendors, among them
  Sysdig, CrowdStrike Falcon and Wiz Runtime Sensor, and does not name Falco.
  Partners publish allowlists for their own workloads, and the page says a
  partner workload that does not match an installed allowlist is rejected.
  Check whether any partner allowlist, such as Sysdig's, matches the Falco
  image and Pod spec you run. If none does, Autopilot rejects the privileged
  DaemonSet.
- **Automatic:** the DaemonSet runs on system and user nodes, but baseline
  Pod Security in Enforce rejects privileged containers and host paths unless
  the namespace is excluded. The `privileged` label on Falco's namespace
  does not cover that. The namespace would also need an exclusion from the
  safeguard, which is a second exception to record. Both points are a
  reading of the pages, not something that ran.
- **Auto Mode:** not blocked by the mode. The Pod may ask for privilege and
  host paths, but SELinux and the read-only root file system still bound it.

Pod rules beyond the DaemonSet decide more for the Bookstore than the node
does:

- **Fargate:** AWS says "You can't mount Amazon EBS volumes to Fargate Pods",
  and the EBS CSI node DaemonSet "can only run on Amazon EC2 instances".
  Pods cannot specify `HostPort` or `HostNetwork`, and they run only in
  private subnets. Source:
  <https://docs.aws.amazon.com/eks/latest/userguide/fargate.html>.
- **Autopilot:** no `hostNetwork`, "because GKE manages your nodes". Source:
  <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security>.
- **Auto Mode:** the IMDSv2 hop limit is fixed at 1 and cannot be changed, so
  a Pod that needs the instance metadata service must use `hostNetwork: true`.
  Auto Mode runs Linux containers only, with no Windows or Ubuntu
  functionality. Sources: the Auto Mode security overview and instance pages
  listed in Further reading.

Node access follows the same line. Auto Mode nodes take no SSH or SSM, and
you cannot install software on them. Autopilot blocks SSH to nodes. Node
debugging on Auto Mode goes through Kubernetes: the NodeDiagnostic resource
or a debug container. Auto Mode repairs nodes on its own, and repair deletes
Pods with a minimal grace period and bypasses PodDisruptionBudgets, as
[08.03](../08-day-2-operations/03-troubleshooting-playbook.md) describes.
Node replacement overrides them as well, with a delay: a PDB cannot hold a
node past 21 days, and the built-in NodePools expire nodes at 14 days.

Automatic does more than Pod Security. In Enforce mode, Deployment Safeguards
also deny containers without liveness and readiness probes, deny the `latest`
image tag, and deny in-tree storage classes, so only CSI ones pass. They
mutate Pods as well: containers with no CPU or memory set get 500m CPU and
2048Mi memory, values below 100m or 100Mi are raised to those minimums, and
anti-affinity and topology spread are added when a workload has neither. These
rules apply to every Bookstore workload, not only the privileged DaemonSet.
The policies run through Gatekeeper, which the page says fails
open, so they are not a hard guarantee. This is a reading of
<https://learn.microsoft.com/en-us/azure/aks/deployment-safeguards>, and it
was not run.

#### Choosing a mode, and leaving it

Six questions decide most of the choice. Each one points to a mode and not to
a recommendation from this guide.

- **Does a DaemonSet need privileges or host paths?** Fargate cannot run one,
  Autopilot needs a partner allowlist, and Automatic needs an excluded
  namespace. Node groups, self-managed nodes, Standard, Karpenter and Auto
  Mode allow it, within Pod Security
  ([Part 05 ch.02](../05-security/02-pod-security.md)).
- **Do you want the nodes off your on-call?** Auto Mode, Autopilot and
  Automatic create, patch and replace nodes for you. Google marks Autopilot
  "recommended" on its mode-choice page, and Microsoft calls Automatic "the
  recommended default" for most production workloads. Those are the
  providers' words.
- **What does the bill count?** Autopilot (general-purpose Pods) and Fargate
  bill what each Pod requests, so requests are the cost lever. The other modes
  bill VMs (Auto Mode adds a per-instance charge on top of EC2), so node count
  and size are the lever.
  [Ch.06](06-node-autoscaling-cost-multicloud.md) covers that lever in depth.
- **Do you need GPUs?** Fargate has none. Auto Mode ships the drivers and
  plugins. GKE installs drivers on GPU nodes. AKS offers a managed GPU pool
  or your device plugin. Karpenter and self-managed nodes need your device
  plugin DaemonSet.
- **What stateful tier do you run?** Storage is in
  [ch.05](05-cloud-storage-and-data.md). Auto Mode and the EBS add-on use
  different CSI provisioners, and PVCs made with one cannot be mounted by the
  other. Check that before a mode change. Fargate cannot mount EBS volumes, so
  a PVC-backed `postgres-0` cannot run there.
- **How do you leave?** The line for each mode is below.

Exit, for the four modes that take the nodes from you:

- **EKS Auto Mode:** disabling is destructive. EKS terminates the instances
  Auto Mode runs and deletes the load balancers it runs, and it keeps the EBS
  volumes. The compute, block storage and load balancing settings change in
  the same request. The StorageClass and load balancer class do not port.
- **GKE Autopilot:** no in-place conversion is described on the pages read.
  The documented move is a new cluster. The preflight check,
  `gcloud container clusters check-autopilot-compatibility`, reads an
  existing cluster before the move.
- **AKS Automatic:** with managed system node pools (the default on every
  new Automatic cluster), to Standard is supported. Add a self-managed system
  node pool, then change the cluster to the base SKU.
- **Fargate:** to Auto Mode is a supported migration. A Fargate Pod has no
  node to leave.

For the Bookstore: the stateless tiers should fit any mode, and right-sizing
is the lever
([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)).
`postgres-0` stays zone-bound, and its volume decides the mode more than the
node does ([ch.05](05-cloud-storage-and-data.md)). Falco is the one workload
here that forces the question, because it needs host access. The guide's own
GKE steps ran on Standard, so the Autopilot path is untested here.

## Production notes

> **In production: read the SLA; it covers the API endpoint, not your app.**
> The provider's 99.95% (or similar) is **control-plane reachability**: that
> `kubectl`/controllers can talk to the API. Your *application* availability is
> the sum of *your* probes, PDBs, replica counts, AZ spread, and the data
> tier's resilience: entirely your SLO to define and meet. Treat the managed
> SLA as "etcd and the apiserver are someone else's pager", not "my service is
> now reliable".

> **In production: a managed control plane is not a managed *application*.**
> Every Part 00–09 discipline still applies, unchanged: probes
> ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)), PDBs
> ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)),
> NetworkPolicy with an enforcing CNI ([Part 02 ch.06](../02-networking/06-network-policies.md)),
> least-privilege RBAC + PSA (Part 05), right-sized requests
> ([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)), and
> backups of *your* data ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).
> "We're on EKS" is not a reliability strategy.

> **In production: plan the upgrade cadence; the version window is shorter
> than you think.** A minor leaves standard provider support in 12 to 14
> months (later only if you pay for extended support or LTS), and a provider
> may upgrade a cluster that stays out of support. EKS does so when its window
> closes, on its own schedule; AKS does so from 1 June 2027; GKE upgrades a
> cluster outside the Extended channel before standard support ends, and nodes
> on an unsupported version. Run the
> [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) deprecated-API
> audit on a schedule, keep manifests/charts/GitOps on GA APIs (the Bookstore
> does), stagger control-plane then node-pool upgrades within a maintenance
> window, and adopt a release channel deliberately rather than discovering an
> auto-upgrade in production.

> **In production: design for AZ failure explicitly; regional CP is not
> enough.** Use a **regional/multi-AZ control plane** *and* spread node pools
> across AZs *and* give stateful Pods (Bookstore Postgres) a topology that
> survives one AZ dying ([ch.05](05-cloud-storage-and-data.md): a zonal disk
> pins the Pod to its AZ; reschedule blocks until that AZ recovers or you
> restore elsewhere). The Bookstore's
> `topologySpreadConstraints`/`podAntiAffinity`
> ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)) are the
> workload half of this: refine the topology key to
> `topology.kubernetes.io/zone` on a real multi-AZ cluster.

> **In production: the node bill, not the cluster fee, is the cost lever.**
> The control-plane fee is a small fixed line; nodes (× count × time), egress,
> LBs, and disks are the variable spend. Apply
> [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)
> right-sizing and [ch.06](06-node-autoscaling-cost-multicloud.md)
> node-autoscaler + spot strategy there. Cost-allocate per namespace/workload
> (OpenCost / the providers' cost tooling) so the Bookstore's spend is owned,
> not discovered.

> **In production: avoid lock-in where it is free, accept it where it pays.**
> The portable layer (Kubernetes API, Helm/Kustomize, GitOps, the Bookstore
> manifests) costs nothing to keep portable, and does not change between
> clouds. The *non-portable* layer (cloud LB annotations, IAM mapping, CSI
> driver, CNI specifics: [ch.03](03-cloud-identity.md)–[ch.06](06-node-autoscaling-cost-multicloud.md))
> is where you deliberately spend lock-in for managed value. Know which is
> which ([ch.06](06-node-autoscaling-cost-multicloud.md) tabulates it).

## Quick Reference

```sh
# What am I connected to? (works on ANY cluster incl. managed)
kubectl cluster-info                               # the API endpoint
kubectl version                                    # Server = the managed apiserver minor
# A skew warning means kubectl is more than one minor from the server; install
# a kubectl within +/-1 of the cluster minor.
kubectl get nodes -o wide                          # YOUR nodes (kubelet ver, AZ via label)
kubectl get nodes -L topology.kubernetes.io/zone   # node AZ spread (yours to ensure)

# Lab values for the commands below. GKE_VERSION is picked from the
# get-server-config output, which lists the versions GKE offers.
export CLUSTER_NAME=bookstore-lab LOCATION=asia-south1-a
# RG is the resource group of your AKS cluster.

# Provider control-plane ops you TRIGGER (provider performs CP; you roll nodes, except on Auto Mode, Autopilot, Automatic):
# One minor per step (Part 08 ch.01); here 1.36 -> 1.37. eksctl only plans
# until --approve is given:
eksctl upgrade cluster --name $CLUSTER_NAME --version 1.37 --approve  # AWS EKS
# List the versions GKE offers, then pick one for $GKE_VERSION:
gcloud container get-server-config --location $LOCATION
gcloud container clusters upgrade $CLUSTER_NAME --master \
  --cluster-version $GKE_VERSION --location $LOCATION  # Google GKE (CP)
az aks upgrade -g $RG -n $CLUSTER_NAME --kubernetes-version 1.37  # Azure AKS
# then upgrade each NODE POOL (surge/rolling, honors PDBs) — provider-specific (ch.02)

# GKE API endpoint: null or false means no authorised networks are set
gcloud container clusters describe $CLUSTER_NAME --location $LOCATION \
  --format=json | jq .masterAuthorizedNetworksConfig.enabled

# The audit that is STILL yours on managed (Part 08 ch.01):
kubectl api-versions | sort
# pluto detect-files -d examples/bookstore/ ; kubent     # before any (forced) upgrade

# Compute modes: cited, not run. None of these ran for this chapter.
# EKS: Auto Mode nodes carry compute-type=auto (the label its examples select)
kubectl get nodes -L eks.amazonaws.com/compute-type
# AKS: the SKU of the cluster, Automatic or Base
az aks show -g $RG -n $CLUSTER_NAME --query "sku" --output table
# GKE: preflight for a move from Standard to Autopilot. On 1.31.6-gke.1027000
# and later, turn on compatibility auditing first:
gcloud container clusters update $CLUSTER_NAME --location=$LOCATION \
  --enable-autopilot-compatibility-auditing
gcloud container clusters check-autopilot-compatibility $CLUSTER_NAME --location=$LOCATION
```

There is **no manifest skeleton** for this chapter: the deliverable is the
boundary, not an object. The minimal artifact is the responsibility split
itself:

```
PROVIDER (SLA'd):  apiserver · controller-manager · scheduler · etcd (+backup,
                   HA, encryption, cert-rotation, CP patch/upgrade execution)
YOU (Parts 00-09): nodes · workloads · networking wiring · cloud-IAM mapping ·
                   in-cluster security · app SLOs · YOUR data backups · cost
SEAM:              the API server. Confusing the two sides = the incident.
```

Checklist:

- [ ] Know **exactly** what the provider SLA covers (API endpoint uptime) vs
      not (your workloads, your data, your SLOs)
- [ ] Control plane is **regional/multi-AZ**; node pools **AZ-spread**;
      stateful Pods have an AZ-survivable topology ([ch.05](05-cloud-storage-and-data.md))
- [ ] Upgrade cadence planned within the **supported-version window**;
      deprecated-API audit on a schedule ([Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md));
      release channel chosen deliberately
- [ ] Every Part 00–09 discipline still applied (probes/PDB/NetworkPolicy/
      RBAC/PSA/right-sizing/**your-data backups**): "managed" did not remove them
- [ ] DR is **Git (declarative) + Velero (data)**; etcd is the provider's
      ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
- [ ] Control-plane audit logs are on and readable by you (EKS: opt in per log
      type; GKE: Admin Activity is always on and records writes, Data Access is
      off so Secret reads are not logged; AKS: enable diagnostic settings)
- [ ] API endpoint reviewed: EKS clusters start public, so restrict it (private
      endpoint or public CIDR limits;
      [10.04](04-cloud-networking-and-load-balancing.md)). On GKE, run the
      authorised-networks check in Quick Reference and, if it prints null or
      false on a public endpoint, restrict the endpoint with master authorised
      networks or a private endpoint.
- [ ] Cost owned at the **node** layer (not the CP fee); spend allocated per
      workload ([ch.06](06-node-autoscaling-cost-multicloud.md))
- [ ] Lock-in is deliberate: portable layer kept portable, non-portable layer
      a conscious trade ([ch.06](06-node-autoscaling-cost-multicloud.md))
- [ ] Compute mode chosen on purpose: DaemonSets and privileged Pods checked
      against that mode, and the way out written down before the cluster is
      created ("Managed compute modes, decided", under How it works)

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Your EKS control plane spans three Availability Zones. What failure modes does that absorb, and what does it leave to you?**
    <details><summary>Show answer</summary>

    AWS runs the API server, controller manager, scheduler, and etcd across three AZs and commits to 99.95% uptime for the API endpoint, so an AZ outage does not take the control plane down. What stays yours: nodes pinned to a single AZ (workloads die when that AZ dies), zonal EBS volumes that pin a StatefulSet Pod to its AZ, and the application SLOs. The provider absorbs control-plane HA; you still own node and data AZ-spread.

    </details>

2. **The provider just auto-upgraded the control plane from 1.36 to 1.37
   overnight. Your nodes are still on 1.36, and a manifest in Git still uses
   `autoscaling/v2beta2`. What do you check and in what order?**
    <details><summary>Show answer</summary>

    First, `kubectl version` to confirm the skew (server 1.37, nodes 1.36 is
    supported: a 1.37 apiserver accepts kubelets 1.34 to 1.37, and a kubelet
    may never be newer). Second, run `pluto detect-files` or `kubent` against
    your manifests/cluster: `autoscaling/v2beta2` was removed in 1.26, so the
    next sync or `kubectl apply` of that manifest fails until it moves to
    `autoscaling/v2`. Third, plan a node-pool surge upgrade to align kubelet
    with the new minor before the skew widens further. The control plane
    upgrade is the provider's; the deprecated-API audit and node roll are
    yours.

    </details>

3. **Your GKE cluster is zonal, and its zone goes down. What stops working, what keeps running, and what would a regional cluster change?**
    <details><summary>Show answer</summary>

    A zonal control plane lives in that one zone, so the API endpoint goes with it. `kubectl` fails, and nothing new is scheduled until the zone recovers. Pods on nodes in the other zones keep running, because they do not need the API to keep serving. A regional cluster replicates its control plane across zones, so the API survives the loss. It does nothing for your Pods unless your node pools also span zones and your stateful Pods can survive a zone loss ([ch.05](05-cloud-storage-and-data.md)). EKS has no zonal option to compare with, since its control plane always spans three AZs. See the GKE regional clusters page in Further reading.

    </details>

4. **A teammate says "we're on managed EKS, so we don't need Velero." How do you respond?**
    <details><summary>Show answer</summary>

    The provider keeps etcd backups (the cluster's control state) for its own recovery, and you cannot restore your cluster from them. AKS, for example, documents automated etcd backups every 30 minutes that customers cannot access. The provider does not back up your PersistentVolumes, your data inside Postgres or MySQL, or secrets you keep in an external store. Velero covers the data side: PVCs, snapshots, and namespace-scoped resources. Managed EKS plus Velero is the actual DR posture; managed alone gives you a working control plane with empty disks. See [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md).

    </details>

5. **You inherit a managed cluster and the cloud bill shows $0.10/hour for the CP and $4,800/month in node costs. The CTO asks "why is the cloud bill so high, isn't managed Kubernetes supposed to be cheap?" Frame the answer.**
    <details><summary>Show answer</summary>

    The control-plane fee is the small, flat, predictable line item. EKS publishes $0.10 per cluster-hour, about $73 a month, and the other providers charge their own per-cluster rates. The node bill is the real spend and lives entirely on the customer's side of the seam: instance types chosen, count, AZ-spread, on-demand vs spot, idle capacity from over-sized requests, and headroom for HPA bursts. Managed kubernetes did not change node economics; it only removed the operational burden of running the control plane. [ch.06](06-node-autoscaling-cost-multicloud.md) drills into the node-tier cost levers.

    </details>

6. **A teammate says: "The provider encrypts etcd, so our Secrets are safe in the cluster." What is true, and what stays yours?**
    <details><summary>Show answer</summary>

    Partly true. By default the provider encrypts the cluster's data at rest:
    EKS envelope-encrypts all Kubernetes API data from 1.28 with an AWS-owned
    key unless you bring your own, and GKE encrypts etcd at the file-system
    layer. That protects the storage. It does not limit who can read through the
    API. Anyone your RBAC lets `get` a Secret reads its plaintext, so scoping
    RBAC ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)) is yours.
    Choosing a customer-managed key and its policy is yours too. On GKE, that is
    application-layer secrets encryption with a Cloud KMS key, set with
    `--database-encryption-key`
    ([Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md)).
    Whether you can later show who read a Secret depends on audit logs, and the
    defaults differ: EKS control plane logs are off until you enable them, GKE
    Admin Activity logs are always on but do not record reads, so GKE does not
    log Secret reads unless Data Access logs are enabled, and AKS needs
    diagnostic settings.

    </details>

7. **You move the Bookstore's Falco DaemonSet from node groups to Fargate, or,
   on another provider, to Autopilot. What happens in each case, and what do
   you check first?**
    <details><summary>Show answer</summary>

    On Fargate the DaemonSet cannot run at all, because Fargate has no
    DaemonSets. The only option is a sidecar, and a sidecar sees one Pod, not
    the node. On Autopilot, privileged containers are refused unless the
    vendor has an allowlist, and host paths are read-only and limited to
    `/var/log`. Before either move, check the exception on Falco's namespace
    (the `privileged` label that
    [05.08](../05-security/08-audit-detection-and-incident-response.md)
    records), and check whether a partner allowlist, such as Sysdig's, matches
    the Falco image and Pod spec you run. Falco is not on the partner list; if
    no allowlist matches, Autopilot rejects the privileged DaemonSet.
    This is a reading of the providers' pages, not a run.

    </details>

8. **You enabled EKS Auto Mode on a cluster that uses the EBS CSI add-on.
   A year later you want out. What happens
   when you disable it?**
    <details><summary>Show answer</summary>

    Disabling is destructive. EKS terminates the instances Auto Mode runs and
    deletes the load balancers it runs. It does not delete the EBS volumes Auto
    Mode provisioned, and compute, block storage and load balancing must all be
    disabled in the same request. Volumes made with the add-on and with Auto
    Mode use different provisioners, so a PVC made with one cannot be mounted
    by the other, so the PVCs Auto Mode made need re-creating before the EBS
    add-on can mount them.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.2: Deployment Models**
  (managed vs self-managed, who operates the control plane, the operational
  posture of a production cluster) and **ch.1: A Path to Production** (the
  maturity framing for which responsibilities you are actually taking on).
- **Lukša, _Kubernetes in Action_ 2e, ch.3** (how the control plane is
  composed: the structural basis for *why* the API server is the seam and
  what the provider is actually running for you).
- Provider sources, checked 2026-10-31 (cited, not run):
  - EKS: security and shared responsibility
    <https://docs.aws.amazon.com/eks/latest/userguide/security.html>; control
    plane across three AZs
    <https://docs.aws.amazon.com/eks/latest/best-practices/reliability.html>;
    control plane logs
    <https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html>;
    envelope encryption
    <https://docs.aws.amazon.com/eks/latest/userguide/envelope-encryption.html>;
    version lifecycle
    <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html>;
    endpoint access
    <https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html>;
    SLA <https://aws.amazon.com/eks/sla/>; pricing
    <https://aws.amazon.com/eks/pricing/>.
  - GKE: shared responsibility
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/shared-responsibility>;
    control plane security
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/control-plane-security>;
    audit logging
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/audit-logging>;
    application-layer secrets encryption
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/encrypting-secrets>;
    regional clusters
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/regional-clusters>;
    versioning <https://docs.cloud.google.com/kubernetes-engine/versioning>;
    pricing <https://cloud.google.com/kubernetes-engine/pricing>.
  - AKS: support policies
    <https://learn.microsoft.com/en-us/azure/aks/support-policies>; supported
    versions
    <https://learn.microsoft.com/en-us/azure/aks/supported-kubernetes-versions>;
    long-term support <https://learn.microsoft.com/en-us/azure/aks/long-term-support>;
    pricing tiers and SLA
    <https://learn.microsoft.com/en-us/azure/aks/free-standard-pricing-tiers>.
  - Upstream: the version skew policy
    <https://kubernetes.io/releases/version-skew-policy/>, and the deprecation
    guide <https://kubernetes.io/docs/reference/using-api/deprecation-guide/>.
- Overviews: EKS <https://docs.aws.amazon.com/eks/latest/userguide/what-is-eks.html>,
  GKE <https://cloud.google.com/kubernetes-engine/docs/concepts/kubernetes-engine-overview>,
  AKS <https://learn.microsoft.com/en-us/azure/aks/what-is-aks>.
- Compute modes, provider sources, checked 2026-12-21 (cited, not run):
  - EKS: Auto Mode
    <https://docs.aws.amazon.com/eks/latest/userguide/automode.html>;
    Auto Mode instances
    <https://docs.aws.amazon.com/eks/latest/userguide/automode-learn-instances.html>;
    accelerated instances
    <https://docs.aws.amazon.com/eks/latest/userguide/auto-accelerated.html>;
    disable Auto Mode
    <https://docs.aws.amazon.com/eks/latest/userguide/auto-disable.html>;
    migrate to Auto Mode
    <https://docs.aws.amazon.com/eks/latest/userguide/migrate-auto.html>;
    managed node groups
    <https://docs.aws.amazon.com/eks/latest/userguide/managed-node-groups.html>;
    self-managed nodes
    <https://docs.aws.amazon.com/eks/latest/userguide/worker.html>;
    Fargate
    <https://docs.aws.amazon.com/eks/latest/userguide/fargate.html>;
    Auto Mode data plane
    <https://docs.aws.amazon.com/whitepapers/latest/security-overview-amazon-eks-auto-mode/eks-auto-mode-data-plane.html>;
    Auto Mode workloads
    <https://docs.aws.amazon.com/whitepapers/latest/security-overview-amazon-eks-auto-mode/workloads.html>;
    pricing <https://aws.amazon.com/eks/pricing/>;
    Karpenter scheduling
    <https://karpenter.sh/docs/concepts/scheduling/>.
  - GKE: choosing a mode
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/choose-cluster-mode>;
    Autopilot overview
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-overview>;
    Autopilot security
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security>;
    Autopilot resource requests
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-resource-requests>;
    Autopilot partners
    <https://docs.cloud.google.com/kubernetes-engine/docs/resources/autopilot-partners>;
    node auto-provisioning
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-auto-provisioning>;
    Autopilot GPUs
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/autopilot-gpus>;
    migrating between modes
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/prepare-migrate-cluster-mode>;
    pricing <https://cloud.google.com/kubernetes-engine/pricing>.
  - AKS: Automatic
    <https://learn.microsoft.com/en-us/azure/aks/intro-aks-automatic>;
    Automatic system node pools
    <https://learn.microsoft.com/en-us/azure/aks/automatic/aks-automatic-managed-system-node-pools-about>;
    Standard to Automatic migration
    <https://learn.microsoft.com/en-us/azure/aks/automatic/aks-automatic-sku-migration>;
    deployment safeguards
    <https://learn.microsoft.com/en-us/azure/aks/deployment-safeguards>;
    node auto-provisioning
    <https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning>;
    node auto-provisioning node pools
    <https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning-node-pools>;
    node auto-provisioning image updates
    <https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning-upgrade-image>;
    NVIDIA GPUs
    <https://learn.microsoft.com/en-us/azure/aks/use-nvidia-gpu>;
    GPU best practices
    <https://learn.microsoft.com/en-us/azure/aks/best-practices-gpu>;
    pricing tiers
    <https://learn.microsoft.com/en-us/azure/aks/free-standard-pricing-tiers>;
    the general availability post
    <https://techcommunity.microsoft.com/blog/linuxandopensourceblog/aks-automatic-with-azure-linux/4454284>.
