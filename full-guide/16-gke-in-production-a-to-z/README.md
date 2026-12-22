# Part 16: GKE in production, A to Z

The GCP counterpart to [Part 14 (EKS)](../14-eks-in-production-a-to-z/), which
is 17 chapters and about 109,000 words.

> **This Part is parked.** It holds a plan and no chapters. The rule below
> allows no chapter before its lab has run against a real GKE cluster, and
> labs L2 to L4 have not run. A chapter written from documentation instead
> would be the unexecuted text that rule exists to prevent, so none is
> written here.
>
> What a GKE-first reader needs and can get without a cluster is taught
> elsewhere, from Google's documentation and labelled as such:
> [10.11 GKE operations for engineers who know EKS][c1011] maps each of the
> 17 rows below to the chapter that covers it now, and says what was run,
> what is cited and what waits for this Part ([the table][c1011-rows]).
> [10.12 AKS for engineers who know EKS][c1012] does the same for Azure.
> Both have offline labs, and neither replaces this Part: the rule below
> stands.

## The rule for this Part, which is different from every other Part

> **No chapter in Part 16 is written before its lab has been run against a
> real cluster, and every command in it is pasted from a terminal that
> executed it.**

Parts 00 to 15 were researched and drafted, then reviewed. That produced a
good artifact and it produced one specific weakness: nothing in it was
executed. Part 16 inverts the order. The lab comes first, the chapter is the
write-up, and anything that could not be run does not get claimed.

Practically this means Part 16 grows one chapter per lab session and is
**incomplete on purpose** until the labs are done. A short Part that was
executed is worth more than a long one that was not, and the difference is
checkable by anyone who reads the commands.

Each chapter carries a header stating what was run, when, on what cluster
version, and what it cost:

```
**Executed:** YYYY-MM-DD · GKE 1.37.x REGULAR · asia-south1-a · 2 x e2-standard-2 spot
**Session cost:** $X.XX over 2h14m (from the billing export, not an estimate)
**What did not work first time:**
```

That last line is the one that makes the Part worth reading.

Record the version the cluster actually ran. Since 2026-10-26 the
Regular channel creates new clusters on 1.36.4-gke.2046003 by default;
1.37.1-gke.1552000 is available in Regular, but a cluster only gets it
if the Terraform asks for that version.

## Infrastructure

[`examples/gke/terraform/`](../examples/gke/terraform/): a zonal GKE Standard
cluster, spot nodes, Workload Identity on, `deletion_protection = false` so
teardown actually works, and an optional budget alert. `make up`, `make
status`, `make down`.

**Applied, verified and destroyed on 2026-09-03** in `asia-south1-a`, using
`hashicorp/google v6.50.0` and Terraform 1.14.8. The create request and
response in the audit log (checked 2026-11-04) carry no master version, so
this page does not state one. Nine of ten checks passed on the first run and
both failures were defects in this repo, now fixed. See
[`examples/gke/README.md`](../examples/gke/README.md) for what broke.

## Chapter plan, mapped to Part 14

Fifteen chapters have an EKS counterpart (04 and 10 partly). Two have none,
03 and 14. The four in bold, 03, 04, 10 and 14, are the parts of GKE that are
genuinely different, and they are where what you know about Kubernetes stops
being portable.

| # | Chapter | Part 14 counterpart | The GCP-specific thing |
|---|---|---|---|
| 01 | Terraform state on GCS | 01 | GCS backend, object versioning, state locking |
| 02 | Cluster lifecycle and release channels | 02 | RAPID/REGULAR/STABLE/EXTENDED, maintenance windows, surge upgrades |
| 03 | **Autopilot vs Standard** | none | The scale-to-zero-when-idle behaviour, and what Autopilot forbids |
| 04 | **Workload Identity** | 03 (partly) | The IRSA equivalent, and why the node SA should stay bare |
| 05 | Storage: PD CSI and StorageClasses | 04 | pd-balanced vs pd-ssd, regional PD, volume expansion |
| 06 | Cloud Logging and Monitoring cost | 05 | Per-GiB ingestion, and why SYSTEM_COMPONENTS is the default here |
| 07 | Cost guardrails | 06 | Budgets alert but never cap. Spot preemption. The free-tier credit |
| 08 | Infrastructure CI/CD and drift | 07 | Same shape, GCS backend |
| 09 | Private clusters, Cloud NAT, egress | 08 | Private Google Access, and where egress actually bills |
| 10 | **Dataplane V2 (eBPF)** | 15 (partly; Cilium on EKS) | GKE ships Cilium as the managed dataplane. Network policy logging |
| 11 | Arm nodes: Axion / T2A | 09 (Graviton) | Multi-arch images, taints and tolerations |
| 12 | GitOps bootstrap on a fresh cluster | 10 | Argo CD, same as EKS |
| 13 | Supply chain: Artifact Registry, Binary Authorization | 12 | Attestations, and the admission path |
| 14 | **Gateway API on GKE** | none (EKS uses Ingress) | GKE ships Gateway API natively. This is where Ingress is going |
| 15 | Backup for GKE vs Velero | 14 | The managed service against the portable tool |
| 16 | Security posture and runtime | 13 | Workload vulnerability scanning, the posture dashboard |
| 17 | Multi-cluster and DR | 11, 17 | Fleets, Multi Cluster Ingress, Config Sync |

**Chapters 03, 04, 10 and 14 first.** They are the most GKE-specific and
overlap least with what a single-node local cluster already teaches.

## What this Part buys that a local cluster cannot

A local kind or k3s cluster is single-node and has no cloud control plane.
Everything below needs more than one node or a cloud control plane:

- Cordon, drain, and watch pods reschedule somewhere real
- A node genuinely disappearing (spot preemption, 30 seconds notice)
- Zone topology, anti-affinity that can actually be satisfied
- A managed control plane you do not own and cannot SSH into
- Cloud IAM meeting Kubernetes RBAC, which is where most real cluster access
  bugs live
- A bill, which is its own lesson

## The lab order

Four sessions before the chapters get written, roughly three hours each, each
ending in `make down` and a project verified empty.

**L1 is done.** Executed 2026-09-03: apply, verify with `verify.sh`, destroy,
confirm nothing left. Nine of ten checks passed and both failures were defects
in this repo, now fixed. See
[`examples/gke/README.md`](../examples/gke/README.md) for what broke.

| Session | What | The thing it teaches that a single-node local cluster cannot |
|---|---|---|
| **L2** | Deploy the bookstore. Cordon a node, drain it, watch pods reschedule under real load | Drain and reschedule with traffic on it. L1's smoke test had no load |
| **L3** | Workload Identity end to end: bind a KSA to a GSA, read a GCS bucket with no key on disk | Cloud IAM meeting Kubernetes RBAC, where most real cluster-access bugs live |
| **L4** | Delete a spot node under a running workload, or wait for a real preemption | A node genuinely disappearing. A local node never leaves |

Then [Part 17](../17-ml-platform-on-gke/) picks up with the GPU labs, which
need the same cluster plus the node pool in
[`gpu.tf`](../examples/gke/terraform/gpu.tf).

[c1011]: ../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md
[c1011-rows]: ../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md#part-16s-17-rows-and-where-each-is-covered
[c1012]: ../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md
