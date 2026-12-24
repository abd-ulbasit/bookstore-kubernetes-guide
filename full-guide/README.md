# The Bookstore Guide: Kubernetes from Zero to Production

A standalone, hands-on Kubernetes guide that takes you **from zero to
production** by progressively building, deploying, scaling, securing, observing,
and operating **one realistic microservices application, "Bookstore"**,
across the entire arc. Concepts compound instead of resetting per topic: every
chapter's hands-on section advances the *same* app.

---

## What this guide is

- **Zero-to-production, and deep.** It assumes **no prior Kubernetes
  knowledge** but does not stay shallow: internals are explained
  ("how it works under the hood"), not just "what to type". Containers are
  taught from first principles in Part 00.
- **One worked example throughout.** Every primitive is introduced because the
  Bookstore needs it next, then applied to it immediately.
- **Security-first.** Every workload carries the hardened baseline from its
  first manifest (Part 01 ch.01 explains each field), the namespaces enforce
  Pod Security `restricted`, and every chapter has a Threats and controls
  table. A control is shown working, for example a request that is denied, or
  it is labelled as cited and not run.
- **Locally reproducible, free.** Every hands-on step runs on a local
  **kind** cluster, the one cluster the guide verifies, with only open-source
  tooling. Each chapter also has explicit `> **In production:**` notes on how
  it differs on managed cloud (EKS/GKE/AKS).
- **Diagrams everywhere.** Mermaid for architecture/flow/lifecycle, ASCII for
  quick inline structure.
- **Cited, never copied.** Each chapter ends with a specific citation into the
  reference library plus the official docs URL.

## Who it's for

Anyone comfortable with the command line and basic Linux/HTTP who wants a
single, coherent path from "what is a container?" to "I can run, deliver, and
operate a multi-service app in production".

> **This guide is standalone.** It is intentionally **not linked to any other
> `.md` files** in this repository (those are separate advanced/internals
> notes). Everything you need is inside `full-guide/`.

---

## The Bookstore application

A small but realistic e-commerce system. The source and Dockerfiles are real
and the images actually build: see
[`examples/bookstore/app/`](examples/bookstore/app/README.md). It is kept
intentionally tiny so the focus stays on Kubernetes, not app code.

| Service | Type | Role |
|---|---|---|
| `storefront` | Stateless web UI (nginx static) | Browser UI calling catalog/orders |
| `catalog` | Stateless Go REST API | Book listing; reads Postgres, caches in Redis |
| `orders` | Stateless Go REST API | Place orders; writes Postgres, publishes to RabbitMQ |
| `payments-worker` | Go background consumer | Consumes RabbitMQ, processes payments |
| `postgres` | Stateful DB | Upstream `postgres` image |
| `redis` | Cache | Upstream `redis` image |
| `rabbitmq` | Message queue | Upstream `rabbitmq` image |

### Target architecture

```mermaid
flowchart TB
    user([User / Browser])

    subgraph cluster["Kubernetes cluster"]
        subgraph edge["Edge"]
            ing["Ingress / Gateway<br/>(TLS termination)"]
        end

        subgraph app["Bookstore namespace"]
            sf["storefront<br/>(nginx, Deployment)"]
            cat["catalog<br/>(Go API, Deployment + HPA)"]
            ord["orders<br/>(Go API, Deployment)"]
            pw["payments-worker<br/>(Go consumer, Deployment/KEDA)"]
        end

        subgraph data["Stateful backends"]
            pg[("postgres<br/>StatefulSet + PVC")]
            rd[("redis<br/>cache")]
            mq[["rabbitmq<br/>queue"]]
        end
    end

    user -->|HTTPS| ing
    ing -->|/| sf
    ing -->|/api/books| cat
    ing -->|/api/orders| ord
    cat -->|read| pg
    cat -->|cache| rd
    ord -->|write| pg
    ord -->|publish order event| mq
    mq -->|consume| pw
```

### How the app evolves (the narrative)

1. `catalog` as a single bare **Pod** (Part 01).
2. `catalog` + `storefront` as **Deployments**; **Services** wire them.
3. Config & DB credentials externalized to **ConfigMap/Secret**.
4. **Postgres** as a **StatefulSet** with persistent storage; schema applied by
   a migration **Job**.
5. `redis` cache and `rabbitmq` + `orders` + `payments-worker` added (async path).
6. **Ingress/Gateway** with TLS exposes storefront + APIs.
7. **Scheduling, autoscaling, observability, security** progressively applied.
8. **Packaged** (Helm + Kustomize overlays) and **delivered via Argo CD** with
   a canary rollout.
9. **Capstone:** the full system stood up from zero with GitOps, observed,
   autoscaled, hardened, with a DR runbook.

---

## How chapters are structured

Every chapter follows the same ten-section anatomy, in order:

1. **Title + one-line summary**
2. **Why this exists**: the problem it solves (motivation before mechanism)
3. **Mental model**: a one-paragraph intuition
4. **Threats and controls**: a table of the threats specific to the subject, the control the chapter teaches, and where the topic goes deeper
5. **Diagram(s)**: Mermaid for flow/architecture/lifecycle, ASCII for inline structure
6. **Hands-on with the Bookstore**: runnable, copy-pasteable, builds on the previous chapter
7. **How it works under the hood**: internals depth, not just usage
8. **Production notes**: HA, cloud differences, pitfalls/anti-patterns (`> **In production:**` callouts)
9. **Quick Reference**: key `kubectl` commands + a minimal manifest skeleton + a short checklist
10. **Further reading**: a specific book citation + the official docs URL

A **Test your understanding** section, with at least one question on the
chapter's security dimension, sits before Further reading.

### Callout legend

> **In production:** Throughout the guide, a block quote that begins with
> **`In production:`** flags how something differs in a real production / managed
> cloud environment versus the local kind setup: HA topology, cloud
> provider behavior, scale considerations, and anti-patterns to avoid. When you
> are only learning locally you can skip these; when you go to production, they
> are the important part.

---

## Prerequisites

- Comfort with a Unix-like command line and basic Linux/HTTP concepts.
- **Docker** (or another OCI runtime): kind runs the cluster in containers.
- **kubectl**: the Kubernetes CLI (install in [Part 00 ch.07](00-foundations/07-local-cluster-setup.md)).
- **kind** for the local cluster.
- ~4 GB RAM free for the local cluster + Bookstore.
- (Optional, used in later parts) `helm`, `kustomize` (built into recent
  `kubectl`), and the `argocd` CLI, each installed in the chapter that needs it.

No cloud account is required for any hands-on.

---

## Running the examples locally

Install kind. Part 00 ch.07 also installs kubectl with a checksum check:

```sh
# kind (Kubernetes IN Docker); v0.33.0 defaults to Kubernetes v1.37.0
go install sigs.k8s.io/kind@v0.33.0
#   or: brew install kind, then check that `kind version` says v0.33.0
```

Create a cluster:

```sh
kind create cluster --name bookstore

kubectl cluster-info
kubectl get nodes
```

Build and load the Bookstore images (full instructions in
[`examples/bookstore/app/README.md`](examples/bookstore/app/README.md)):

```sh
cd examples/bookstore/app
docker build -t bookstore/catalog:dev         ./catalog
docker build -t bookstore/orders:dev          ./orders
docker build -t bookstore/payments-worker:dev ./payments-worker
docker build -t bookstore/storefront:dev      ./storefront

kind load docker-image bookstore/catalog:dev --name bookstore   # repeat per image
```

Tear down when done:

```sh
kind delete cluster --name bookstore
```

---

## Reading this guide as a rendered site

This guide is authored as plain Markdown: that is the source of truth, and
the GitHub repository tree is the canonical reading experience. The same
content is also published as a rendered **MkDocs Material** site:

- **Live site:** <https://k8s-guide.basit.engineer/>
  (the URL is set in `mkdocs.yml` at the project root; every push to `main`
  rebuilds and redeploys the site via the `.github/workflows/docs.yml`
  workflow).
- **Local preview:** from the project root (one level above `full-guide/`)

  ```sh
  pip install -r requirements.txt
  make serve              # http://127.0.0.1:8000, needs Node 24 for the diagrams
  # or one-shot build:
  make build              # writes a static site/ tree
  ```

  Python 3.10+ is recommended. The rendered site adds full-text search,
  light/dark mode, code-copy buttons, tabbed blocks, and admonitions: all
  powered by the Material theme plus the `awesome-pages` and
  `git-revision-date-localized` plugins pinned in `requirements.txt`.

  The diagrams are Mermaid blocks in the Markdown, which GitHub shows as they
  are. On the site each one is a drawing, made by `make diagrams` before the
  build (`make serve` and `make build` run it), with a text version, and with
  buttons to enlarge it and to walk through a sequence step by step.

The site is a **rendered view** of the Markdown under `full-guide/`. Anything
you read on the site can also be read directly in this directory: chapter
files, code samples in `examples/`, runbooks and templates all live as
plain files in the repository. If something looks off on the site, the
Markdown source is authoritative.

---

## Table of contents

> Chapter files are authored across the build phases; the structure and paths
> below are final and stable. The example app under
> [`examples/bookstore/`](examples/bookstore/) grows cumulatively with the
> chapters.

### Part 00: Foundations

> Chapters 04 and 05 stay at the level of what the control plane and the node
> components do. [Part 19](19-running-kubernetes-yourself/README.md) opens them
> on kind nodes; read it after Part 08.

- [01: Why Kubernetes](00-foundations/01-why-kubernetes.md)
- [02: Containers and images](00-foundations/02-containers-and-images.md)
- [03: Architecture overview](00-foundations/03-architecture-overview.md)
- [04: Control plane deep dive](00-foundations/04-control-plane-deep-dive.md)
- [05: Node components](00-foundations/05-node-components.md)
- [06: The declarative API model](00-foundations/06-declarative-api-model.md)
- [07: Local cluster setup](00-foundations/07-local-cluster-setup.md)
- [08 - Security foundations](00-foundations/08-security-foundations.md)

### Part 01: Core Workloads
- [01: Pods](01-core-workloads/01-pods.md)
- [02: Health and lifecycle](01-core-workloads/02-health-and-lifecycle.md)
- [03: Resources and QoS](01-core-workloads/03-resources-and-qos.md)
- [04: ReplicaSets and Deployments](01-core-workloads/04-replicasets-and-deployments.md)
- [05: StatefulSets](01-core-workloads/05-statefulsets.md)
- [06: DaemonSets](01-core-workloads/06-daemonsets.md)
- [07: Jobs and CronJobs](01-core-workloads/07-jobs-and-cronjobs.md)
- [08: Deployment strategies](01-core-workloads/08-deployment-strategies.md)

### Part 02: Networking
- [01: The networking model](02-networking/01-networking-model.md)
- [02: Services](02-networking/02-services.md)
- [03: DNS and service discovery](02-networking/03-dns-and-discovery.md)
- [04: Ingress](02-networking/04-ingress.md)
- [05: Gateway API](02-networking/05-gateway-api.md)
- [06: Network policies](02-networking/06-network-policies.md)
- [07: The Service data path: kube-proxy, nftables, conntrack and packets](02-networking/07-service-data-path.md)
- [08: gRPC, streaming and a retry storm at the gateway](02-networking/08-grpc-streaming-and-gateway-resilience.md)

### Part 03: Config and Storage
- [01: ConfigMaps](03-config-and-storage/01-configmaps.md)
- [02: Secrets](03-config-and-storage/02-secrets.md)
- [03: Volumes](03-config-and-storage/03-volumes.md)
- [04: Persistent storage](03-config-and-storage/04-persistent-storage.md)
- [05: Stateful data patterns](03-config-and-storage/05-stateful-data-patterns.md)
- [06: CSI in practice: snapshots, clones, expansion and storage failures](03-config-and-storage/06-csi-snapshots-and-storage-failures.md)

### Part 04: Scheduling
- [01: The scheduler and nodes](04-scheduling/01-scheduler-and-nodes.md)
- [02: Affinity, taints, and topology](04-scheduling/02-affinity-taints-topology.md)
- [03: Priority and preemption](04-scheduling/03-priority-and-preemption.md)
- [04: Configuring the scheduler and testing scale with fake nodes](04-scheduling/04-scheduler-configuration-and-scale-testing.md)
- [05: A scheduler plugin in Go, and native gangs](04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md): a plugin that keeps whole GPU nodes free, measured against configuration alone, the queueing hint that stops a Pod waiting five minutes, a second scheduler with its own role, and built-in gang scheduling with PodGroups

### Part 05: Security
- [00 - The attacker's view](05-security/00-the-attackers-view.md)
- [01: Authentication, authorization, RBAC](05-security/01-authn-authz-rbac.md)
- [02 - Pod security and container escape](05-security/02-pod-security.md)
- [03: Supply chain security](05-security/03-supply-chain.md)
- [04 - Secrets at rest and in use](05-security/04-secrets-and-cluster-hardening.md)
- [05 - Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](05-security/05-kernel-isolation.md)
- [06 - Control plane and node hardening](05-security/06-control-plane-and-node-hardening.md)
- [07 - Admission control and policy as code](05-security/07-admission-control-and-policy-as-code.md)
- [08 - Audit logs, runtime detection and incident response](05-security/08-audit-detection-and-incident-response.md)
- [09 - Running security on a platform team](05-security/09-running-security-on-a-platform-team.md)
- [10 - Capstone: attack and harden the bookstore](05-security/10-capstone-attack-and-harden-the-bookstore.md)

### Part 06: Production Readiness
- [01: Observability: metrics](06-production-readiness/01-observability-metrics.md)
- [02: Logging](06-production-readiness/02-logging.md)
- [03: Tracing](06-production-readiness/03-tracing.md)
- [04: Autoscaling](06-production-readiness/04-autoscaling.md)
- [05: Reliability and disruptions](06-production-readiness/05-reliability-and-disruptions.md)
- [06: Capacity and cost](06-production-readiness/06-capacity-and-cost.md)
- [07: SLOs and error budgets](06-production-readiness/07-slos-and-error-budgets.md)
- [08: Platform alerting and Prometheus at scale](06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md)

### Part 07: Delivery
- [01: Packaging with Helm](07-delivery/01-packaging-helm.md)
- [02: Packaging with Kustomize](07-delivery/02-packaging-kustomize.md)
- [03: CI/CD pipeline](07-delivery/03-cicd-pipeline.md)
- [04: GitOps with Argo CD](07-delivery/04-gitops-argocd.md)
- [05: Progressive delivery](07-delivery/05-progressive-delivery.md)
- [06: Flux in practice](07-delivery/06-flux-in-practice.md)
- [07: Preview environments and fleet upgrade waves](07-delivery/07-preview-environments-and-upgrade-waves.md)
- [08: Image builds and registry operations inside the cluster](07-delivery/08-image-builds-and-registry-operations.md)
- [09: CI engines on Kubernetes: Jenkins and GitLab CI](07-delivery/09-ci-engines-jenkins-and-gitlab.md)

### Part 08: Day-2 Operations

> [Part 19](19-running-kubernetes-yourself/README.md) goes down a layer from
> these chapters: node maintenance, control-plane failure drills, etcd restores,
> upgrades you run, and clusters as Cluster API objects.

- [01: Cluster lifecycle](08-day-2-operations/01-cluster-lifecycle.md)
- [02: Backup and disaster recovery](08-day-2-operations/02-backup-and-dr.md)
- [03: Troubleshooting playbook](08-day-2-operations/03-troubleshooting-playbook.md)
- [04: Multi-tenancy and namespaces](08-day-2-operations/04-multi-tenancy-and-namespaces.md)
- [05: Operators and CRDs](08-day-2-operations/05-operators-and-crds.md)
- [06: Restore drills: Velero, data movement and cluster migration](08-day-2-operations/06-restore-drills-and-cluster-migration.md)
- [07: Database recovery with CloudNativePG](08-day-2-operations/07-database-recovery-with-cloudnativepg.md)
- [08: Automation scripts that are safe to run](08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md)

### Part 09: Capstone
- [01: Bookstore end-to-end](09-end-to-end-bookstore/01-bookstore-end-to-end.md)

### Part 10: Cloud & Managed Kubernetes

> *What changes when the kind cluster is an **EKS / GKE / AKS** cluster instead.*
> For readers running the Bookstore on a real cloud provider: the shared-
> responsibility split, cloud identity for workloads, cloud CNI/storage/load-
> balancing, and node autoscaling/cost: every concept anchored back to its
> Part 00–09 origin.

- [01: The managed Kubernetes model](10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md):
  what you actually buy with EKS/GKE/AKS, the shared-responsibility split,
  control-plane SLAs, and the managed compute modes (Standard, Auto Mode,
  Autopilot, Automatic and the rest) compared on who patches nodes, billing
  and what they refuse.
- [02: Provisioning and infrastructure-as-code](10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md): `eksctl`/`gcloud`/`az` CLIs vs **Terraform** (remote state, modules) vs **Crossplane**; choosing between them; then Terraform at scale: state split by blast radius, pinned module refs, and what a plan costs.
- [03: Cloud identity for workloads](10-cloud-and-managed-kubernetes/03-cloud-identity.md):
  **IRSA / Workload Identity / Azure AD Workload Identity** via OIDC
  federation, no static keys in Pods; then a GitHub Actions job as the
  workload (GCP and Azure cited, not run), a trust condition tried on four
  token payloads, and a CI token's claims read beside a cluster token's.
- [04: Cloud networking and load balancing](10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md):
  cloud CNIs (VPC-CNI / GKE CNI / Azure CNI / Cilium), CIDR planning, cloud
  LBs and AWS LBC; then a `LoadBalancer` on kind with cloud-provider-kind, and
  cross-zone load balancing and its cost (cited, not run).
- [05: Cloud storage and data](10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md):
  cloud CSI drivers (EBS / PD / Azure Disk; EFS / Filestore / Azure Files),
  snapshots, cloud-managed databases; then a Pod's connection to one: the
  token or proxy it is handed, a connection budget, a pooler, password
  rotation, a killed primary, and `verify-full` TLS.
- [06: Node autoscaling, cost & multi-cloud](10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md):
  **Cluster Autoscaler vs Karpenter** (NodePool, EC2NodeClass, consolidation),
  spot/preemptible, multi-AZ/region, OpenCost; then a FOCUS 1.0 bill read in
  DuckDB, and quotas told apart from API throttling (cited, not run).
- [07: IaC scanning and cloud IAM guardrails](10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md): two free scanners read one weak Terraform fixture, a plan-time test and a guardrail over the plan JSON catch what they miss, the order in which AWS evaluates IAM policy, and the provider security services for EKS, GKE and AKS side by side.
- [08: Self-managed and bare metal](10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md): what a cloud does that a rack does not: a **MetalLB** address for a Service of type LoadBalancer, replicated storage, and a node OS that someone patches, with Talos Linux run as containers. Then BGP routes per Service from MetalLB to an FRR router (ECMP against one next hop, a wrong AS number, a node lost), a **kube-vip** address for the control plane, and k3s set against kubeadm.
- [09: Terraform modules, the alternatives and node images](10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md):
  a module versioned by a git tag and tested with `terraform test` on a mock
  provider and under OpenTofu, an apply against an emulator, the same bucket
  and role in AWS CDK and Pulumi, and a node image baked with its user-data
  validated and its playbook run twice. No cloud account.
- [10: Cloud foundations under the cluster: accounts, access, addresses and private paths](10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md):
  the four decisions made before the first cluster exists: account boundaries
  (SCPs and RCPs), cross-account access and the denials it produces, the
  address plan for 10, 100 and 1000 nodes, and which paths stay private.
  Worked on paper and in an emulator, with no cloud account.
- [11: GKE operations for engineers who know EKS](10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md): Autopilot against Standard, release channels and maintenance windows, Dataplane V2 and Hubble, Gateway API policy objects against Envoy Gateway, and Cloud Logging cost. Run offline: a `terraform test` suite against a mock provider and an Autopilot-style admission policy on kind; GKE itself is cited, not run.
- [12: AKS for engineers who know EKS](10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md): the four places AKS differs from EKS (identity and access, networking, upgrades, policy and edge) read from Microsoft's documentation, plus an offline azurerm Terraform root checked with `terraform test` on a mock provider and Trivy.
- [13: An infrastructure repository run by a team](10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md): plan and apply identities for Terraform on kind, and the flow broken and recovered: a stale plan, two applies, a killed apply, a hand edit, lost state, a destroyed volume and a plan file that holds a password. The GitHub side is cited, not run.

### Part 11: Advanced Production Patterns

> *The depth tier: for teams running Kubernetes at scale.*
> Building (not just consuming) operators; the admission and APF protections
> the apiserver gives itself; service mesh, secrets-at-scale, multi-cluster
> fleets, chaos engineering, HA control plane / etcd ops, performance & scale,
> and platform engineering; then, in 11.16 to 11.19, testing a distributed
> system on kind, controllers for external systems, a stateful operator and
> a node repair controller.

- [01: Admission webhooks](11-advanced-production-patterns/01-admission-webhooks.md): the mutating / validating webhook pipeline, when (and when not) to use Kyverno / ValidatingAdmissionPolicy / a custom webhook.
- [02: Operator development](11-advanced-production-patterns/02-operator-development.md): **Kubebuilder / controller-runtime** building a real `BookstoreTenant` CRD; finalizers, conversion webhooks, status conditions, envtest; preceded by the Go a controller is written in, run with no cluster.
- [03: API Priority and Fairness](11-advanced-production-patterns/03-api-priority-and-fairness.md): protecting the apiserver: **FlowSchema** + **PriorityLevelConfiguration**, distinguisher methods, the queue model.
- [04: Service mesh](11-advanced-production-patterns/04-service-mesh.md): Istio (sidecar + **ambient/waypoint**), Linkerd, **SPIFFE/SPIRE**, mTLS-by-default, L7 traffic management on the Bookstore.
- [05: Secrets at scale](11-advanced-production-patterns/05-secrets-at-scale.md): **External Secrets Operator** + **Vault** (and CSI Secrets Store driver), rotation, dynamic secrets.
- [06: Multi-cluster and fleet](11-advanced-production-patterns/06-multi-cluster-and-fleet.md): when one cluster stops being enough; **Argo CD ApplicationSet**, Karmada, Cluster API, and a **Cilium ClusterMesh** run on two kind clusters with a global Service that fails over and a policy that names the cluster; then two cells behind an Envoy router, one cell stopped, a tenant moved.
- [07: Chaos engineering](11-advanced-production-patterns/07-chaos-engineering.md): the chaos loop (hypothesis → blast radius → inject → observe → learn), **Chaos Mesh** experiments against the Bookstore.
- [08: HA control plane and etcd](11-advanced-production-patterns/08-ha-control-plane-and-etcd.md):
  stacked vs external etcd, raft quorum, defrag, backup/restore depth, and
  etcd's Raft metrics read while one member's traffic is delayed.
- [09: Performance and scalability](11-advanced-production-patterns/09-performance-and-scalability.md): control-plane latency budgets, watch cache, kube-proxy modes, eBPF dataplane (Cilium), Pod-startup latency.
- [10: Platform engineering](11-advanced-production-patterns/10-platform-engineering.md): Internal Developer Platforms, **Crossplane** (XRD/Composition/claim), **Backstage**, golden paths; the DORA metrics read from Git and the cluster, an adoption ratio from Kyverno policy reports, the CNCF maturity model, and platform as a product.
- [11: Secret delivery patterns](11-advanced-production-patterns/11-secret-delivery-patterns.md): four ways one Bookstore secret reaches a Pod, **SOPS**, **Sealed Secrets**, the **CSI** driver and **Transit**, and what each one leaves behind on the way.
- [12: PKI and workload identity](11-advanced-production-patterns/12-pki-and-workload-identity.md): a CA hierarchy, **cert-manager** and trust-manager, ACME against Pebble, a `PodCertificateRequest` signer, **SPIFFE/SPIRE**, an **istio-csr** SVID in Istio ambient, and a non-human identity inventory.
- [13: A CRD API that lasts](11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md): CEL rules and the cost budget, ratcheting a tighter schema under live objects, a second version with conversion `None`, `status.storedVersions` and a **StorageVersionMigration**, and how to drop an old version without leaving an object unreadable.
- [14: Controller engineering and testing](11-advanced-production-patterns/14-controller-engineering-and-testing.md):
  what a controller does after months on a cluster: a lagging cache, **leader
  election** with Leases (and what `LeaseDuration`, `RenewDeadline` and
  `RetryPeriod` each trade), **envtest**, **Chainsaw** and **kubeconform**, an
  upgrade over existing objects, and a client-go and Python tool with
  server-side apply.
- [15: The platform API: compositions, kro and self-service inference](11-advanced-production-patterns/15-platform-api-compositions-and-kro.md): one self-service `InferenceEndpoint` built twice, as a **Crossplane** v2 composition and as a **kro** graph, with revisions, a **Usage** guard, an offline render check, and **Score** with a security patch.
- [16: Partitions, pauses and fencing: testing a distributed system on kind](11-advanced-production-patterns/16-partitions-pauses-and-fencing.md):
  one etcd member cut off, a leader paused past its lease, a recorded history
  run through a linearizability checker, and the fencing token that makes the
  pause harmless.
- [17: Controllers for external systems](11-advanced-production-patterns/17-controllers-for-external-systems.md): a **CloudBucket** controller against a fake cloud API, the external ID written before anything else, an idempotency key, adoption by owner tag, finalizers with a deletion policy, and backoff under 429 and 500, with envtest tests and fault steps on kind.
- [18: A stateful operator: membership, quorum and upgrades](11-advanced-production-patterns/18-a-stateful-operator.md):
  an operator for a three-member etcd that changes membership one learner at a
  time behind a health gate, replaces a member whose volume is gone, upgrades
  with the leader last, and resumes after it is killed mid-scale-up.
- [19: A node repair controller](11-advanced-production-patterns/19-a-node-repair-controller.md): a node condition turned into a taint, an eviction, a repair request, an acceptance Job and a return, with a hold time, a fleet limit and a breaker, and each rule broken once on kind and KWOK. The repair service is a fake and no GPU is involved.

### Part 12: Kubernetes for Machine Learning

> *Running ML on the same Kubernetes the Bookstore runs on.* The ML workload
> taxonomy mapped to primitives the guide already built, GPUs and accelerators,
> gang scheduling, distributed training, notebooks, online serving (KServe),
> pipelines (Argo Workflows / Kubeflow Pipelines), and the cost/MLOps capstone,
> then, in 12.11 to 12.16, DRA and the device plugin API, GPU fleet operations,
> running an inference engine, inference autoscaling and routing, and sharing
> a fleet with Kueue, and in 12.17 to 12.20, serving across several GPUs,
> releasing and metering an LLM service, planning a serving fleet, and bringing
> a GPU node into service, and in 12.21 to 12.25, training that survives
> failure, collectives and the GPU fabric, Ray, observing training, and placing
> and feeding large training jobs, and in 12.26 and 12.27, an LLM gateway and a model
> release controller, both written in Go.
> Every chapter runs CPU-only on kind. The GPU path is cited from upstream and
> marked not run, and the GPU Operator's privileged namespace is a registered
> exception ([12.02](12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md)).

- [01: Why ML on Kubernetes](12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md): the ML workload taxonomy (notebooks / training / tuning / batch inference / serving / pipelines) → Kubernetes primitives, and why Kubernetes is the right substrate.
- [02: GPUs and accelerators](12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md): the device-plugin model, **NVIDIA GPU Operator** (driver / toolkit / device plugin / DCGM / NFD/GFD), MIG, MPS, time-slicing.
- [03: Batch and gang scheduling](12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md): why default Job scheduling deadlocks distributed ML; **JobSet**, **Kueue** (ResourceFlavor / ClusterQueue / LocalQueue / Workload), **Volcano**, and a tested `submit` and `why` pair that stamps a queued JobSet and says why it waits.
- [04: Distributed training](12-kubernetes-for-machine-learning/04-distributed-training.md): **Kubeflow Training Operator** (PyTorchJob / TFJob / MPIJob / PaddleJob), **KubeRay** (RayCluster / RayJob / Ray Train), rendezvous + allreduce.
- [05: Notebooks and interactive ML](12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md): **JupyterHub on Kubernetes** (z2jh) with per-user PVC-backed singleuser servers and `profileList`.
- [06: Model serving and inference](12-kubernetes-for-machine-learning/06-model-serving-and-inference.md): **KServe** (`InferenceService` / `ServingRuntime`, serverless via Knative or `RawDeployment`), Seldon Core, **Triton**, model canary / A-B / shadow.
- [07: ML pipelines and workflows](12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md): **Argo Workflows** (`Workflow` / `WorkflowTemplate` / `CronWorkflow`), **Argo Events**, Kubeflow Pipelines, Katib (HPO).
- [08: ML platform, cost, and MLOps capstone](12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md): the MLOps maturity ladder (L0–L3), per-tenant cost with OpenCost, MLflow tracking/registry, drift detection, the full assembled stack.
- [09: Securing LLM serving and the model supply chain](12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md): a model file treated as code until shown otherwise, a runtime whose API key does not cover every route, a per-tenant cost a request cap does not bound, and the outbound path of a model's callers.
- [10: Securing agents and MCP servers](12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md): an agent as its own identity: audience-bound tokens, a per-tool allow list, a credential broker, **Cilium** egress by name, a **gVisor** Pod per task, human approval, a description pin and an audit join, tested by a CI injection suite.
- [11: Dynamic Resource Allocation in depth and the device plugin API](12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md): the device plugin API from the inside, a fake plugin on kind, **DRA** (`ResourceSlice` / `DeviceClass` / `ResourceClaim`), and what a node driver is trusted to do.
- [12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md): a stub **DCGM** exporter and Xid errors, node-problem-detector, taking a faulty node out of scheduling, **Multus** and an all-reduce over a second network, and what a NetworkPolicy does not cover there.
- [13: Operating an inference engine: vLLM, its metrics and load tests](12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md): **vLLM** as a service, the `/metrics` series that show a queue building, the knee, and load tests that do not become the outage.
- [14: Autoscaling and cold start for inference](12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md): a scale target sized from the knee, **KEDA** on a queue, scale to zero, and a cold start timed phase by phase, with image volumes for weights.
- [15: Inference routing under load and multi-host serving](12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md): the Gateway API Inference Extension endpoint picker on an `InferencePool`, `FailOpen` and `FailClose`, and **LeaderWorkerSet** for a model that needs several Pods.
- [16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md): cohorts that lend idle quota, reclaim and preemption, fair sharing, a `ProvisioningRequest` admission check, and **MultiKueue** across two clusters.
- [17: Serving a model on several GPUs: memory, parallelism and OOM triage](12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md): what fits on one card, which **tensor-parallel** and **pipeline-parallel** splits a set of cards can run, what the interconnect costs, and how to tell an OOMKilled container, a CUDA out-of-memory error and a KV cache that cannot be allocated apart.
- [18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md): a weighted split between two `InferencePool`s with a gate on the engine's own metrics, a mirror, **LoRA** adapters pinned by digest, tokens-per-minute limits per tenant with **Agent Router** (formerly Envoy AI Gateway), and what a leaving client does to a stream.
- [19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md): a knee, an SLO and a forecast turned into replicas, GPUs, nodes, regions and a bill, with cost per million tokens against an API price, start-up time, an engine comparison, and when prefill/decode disaggregation pays.
- [20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md): the **NVIDIA Container Toolkit** CVEs, a driver, toolkit and CUDA version matrix, an unvalidated taint with an all-reduce gate, and **time-slicing**, **MPS** and **MIG** under Kueue.
- [21: Training that survives failure: restarts, checkpoints and training goodput](12-kubernetes-for-machine-learning/21-training-that-survives-failure.md):
  what a failure restarts and what that costs, evictions that spend the
  restart budget and ones that do not, Kueue preemption, a checkpoint commit
  protocol a torn save cannot corrupt, and the Young and Daly interval.
- [22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md):
  the bytes a ring all-reduce sends, which collective each parallelism
  strategy calls, memory per parameter by ZeRO stage and MFU, the Pod Security
  level that `IPC_LOCK` or `hostNetwork` needs, and what `hostNetwork` and a
  Multus network leave outside NetworkPolicy.
- [23: Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue](12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md):
  the **Ray** autoscaler inside a Kueue quota, a RayJob preempted, Ray Train
  resumed after a killed worker, a Serve application kept answering through a
  head kill, and the job API closed with a NetworkPolicy and a token. CPU
  only.
- [24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md):
  step time per rank, telling a slow node, a slow network, a starved loader
  and a hang apart, alerts tested with `promtool`, and what a GPU utilisation
  figure measures and the allocated-but-idle rule.
- [25: Placing and feeding large training jobs: topology-aware gangs and data](12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md):
  a gang placed by rack or block with Kueue topology, an admission policy for
  who may require a topology, hot swap after a lost node, and a data path fed
  from an object store with a hash on every shard.
- [26: An LLM gateway in Go](12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md):
  the program between tenants and model servers, written by hand: token streams,
  clocks and write deadlines, fairness, budgets and EndpointSlices.
- [27: A model release controller](12-kubernetes-for-machine-learning/27-a-model-release-controller.md):
  a new model file passes a quality gate and a traffic gate before it serves,
  in a controller that is killed, fed a damaged file and overruled by a person.

### Part 13: Grand Capstone: Bookstore Platform v2

> *The full production e-commerce platform.* Where Part 09's end-to-end
> Bookstore is the **right teaching artifact** for everything Parts 00 - 12
> establish, Part 13 is the **production reality**: N tenants, three regions
> active-active, real OIDC + IRSA + mesh JWT, search via CDC, payments via
> Kafka + outbox + saga, an edge with Gateway API + WAF, a closed ML loop,
> three-pillar observability, OpenCost FinOps, Backstage as the developer
> portal, and a runbook + on-call + DR + chaos discipline. Built as a sibling
> example tree at [`examples/bookstore-platform/`](examples/bookstore-platform/)
> so the v1 Bookstore at [`examples/bookstore/`](examples/bookstore/) stays
> byte-identical and the two can be read side by side.

- [01: Bookstore 2.0: from toy to platform](13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md): what makes a production e-commerce platform on Kubernetes different from v1 across seven dimensions (tenancy / region / identity / delivery / data / ML / day-2), and the reading order for the eleven chapters that follow.
- [02: Tenancy and Crossplane onboarding](13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md): a bookstore owner is a tenant; onboarding is a Crossplane `BookstoreTenant` Composition apply (namespace + Kueue queue + S3 bucket + RDS read-replica + Backstage catalog entry).
- [03: Multi-region active-active](13-grand-capstone-bookstore-platform/03-multi-region-active-active.md): three regions, Argo CD `ApplicationSet` propagation, CloudNativePG cross-region `ReplicaCluster` streaming replicas, latency-based DNS failover, a real DR drill.
- [04: Real auth: Keycloak OIDC + IRSA + Istio JWT](13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md): replace v1's shared HMAC JWT with Keycloak; humans use OIDC code+PKCE, workloads use IRSA, the mesh validates JWTs via Istio `RequestAuthentication` + `AuthorizationPolicy`.
- [05: Search and product discovery](13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md): **Meilisearch** on Kubernetes, Postgres → search index via **Debezium** CDC through Strimzi `KafkaConnect`/`KafkaConnector`, per-tenant index isolation.
- [06: Payments and event sourcing](13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md):
  Stripe sandbox + the **outbox pattern** + Kafka via **Strimzi** + idempotent
  `payments-worker` + saga compensation + signed webhook verification, then
  what `acks`, `min.insync.replicas` and a replayed consumer group do, run on
  three Strimzi brokers.
- [07: Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md):
  **Gateway API** at the edge, **Coraza** WAF (ModSecurity-compatible **OWASP
  CRS**), per-tenant rate limiting via Envoy's local rate limiter, then the
  local limiter set against a global one run on Envoy Gateway with Redis.
- [08: Real ML loop: training → registry → serving → drift → retrain](13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md): **MLflow** tracking + Model Registry; KServe serving with model canary; **Alibi-Detect** drift; Argo Events drift-triggered retrain: the full MLOps loop, closed.
- [09: Observability: OpenTelemetry + Loki + Prometheus + Grafana](13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md): end-to-end **OTel** through the v2 app via the **OpenTelemetry Collector** (OTLP) → **Grafana Tempo** for traces + **Grafana Loki** for logs + Prometheus for metrics, per-tenant Grafana dashboards, Alertmanager routed by tenant / region / severity; traces sampled by outcome on a Collector gateway tier.
- [10: Cost: OpenCost per-tenant, per-cluster, per-region](13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md): **OpenCost** install + per-tenant labels + showback dashboards + budget alerts + the **FinOps Foundation** Inform → Optimize → Operate framework.
- [11: Backstage developer portal](13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md): **Backstage** as the developer's entry point: the Scaffolder template for golden-path service creation, the Software Catalog seeded from Argo CD + Crossplane, TechDocs from the platform repo, plugins surfacing CD + dashboards + on-call.
- [12: Day-2: runbook + on-call + DR drill + chaos game-day](13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md): the page an on-call engineer opens at 3am; the monthly DR drill (RTO / RPO); the quarterly chaos game-day; the blameless postmortem template: the operational story that turns capabilities into a working system.

### Part 14: EKS in Production: A-Z

> Operational discipline that turns the cloud-deployed platform into a
> maintainable production system. The chapters take real EKS-ops concerns
> (state hygiene, version lifecycle, addon discipline, storage, logging cost,
> cost guardrails, CI/CD, networking economics, ARM/Graviton, GitOps bootstrap,
> multi-region, supply chain, runtime defense, backup/restore, Cilium/eBPF,
> developer experience) and turn each into a working chapter + concrete
> Terraform artifacts. Closes with the cross-region DR + AWS account baseline
> + 90-day production-readiness runbook capstone.

- [01: Production-grade Terraform state](14-eks-in-production-a-to-z/01-terraform-state-in-production.md): why local Terraform state is a one-laptop fiction, the S3 backend with `use_lockfile = true` (Terraform 1.10+ native locking, no DynamoDB), `bootstrap-state.sh`, the four `terraform state` commands, and the blast-radius rule that decides how many state files you actually want.
- [02: EKS cluster lifecycle](14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md): the 14-month standard-support window, the 12-month extended-support window with its $0.50/cluster-hour surcharge, and the three-plane upgrade dance (control plane → managed addons → node pools); the in-place version bump runbook, deprecated-API hunting with `kubent`, and blue-green clusters for multi-version skips.
- [03: EKS add-on management discipline](14-eks-in-production-a-to-z/03-eks-addon-management.md): every EKS cluster needs four cluster-critical addons (vpc-cni, kube-proxy, CoreDNS, EBS-CSI) to boot at all; EKS-managed vs self-managed, the `before_compute = true` first-boot CNI race fix, IRSA wiring, and the `resolve_conflicts_on_update` policy for upgrades.
- [04: Storage classes & EBS in production](14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md): replace the default gp2 StorageClass with gp3 (20% cheaper, tunable IOPS / throughput, no burst-credit footgun); EBS encryption-at-rest, snapshot lifecycle, the AZ-local reality of EBS, and the `WaitForFirstConsumer` binding mode that keeps Pods + volumes in the same AZ.
- [05: Logging & metrics cost discipline](14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md): CloudWatch Logs at $0.50/GB ingested + $0.03/GB-month stored is how a chatty controller turns into the canonical "the cluster cost more than the app" incident; retention caps, cardinality control, Loki-vs-CloudWatch trade-offs, the three cost levers (sample, scrub, retain).
- [06: Cost guardrails](14-eks-in-production-a-to-z/06-cost-guardrails.md): three tiers of cost visibility (AWS Budgets for after-the-fact alarms, Cost Explorer for post-mortem analysis, OpenCost for inside-the-cluster per-tenant breakdown) plus the CI-side guardrail (`infracost diff` on every PR) that catches a 50-NAT-gateway plan before it merges.
- [07: Infrastructure CI/CD + drift detection](14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md): plan-on-PR, apply-on-merge via GitHub Actions with OIDC trust (no long-lived AWS keys), the production CI/CD shape every EKS Terraform tree should reach in its first month; nightly `terraform plan -detailed-exitcode` drift checks + the "someone changed it in the console" reconciliation runbook.
- [08: VPC endpoints & egress economics](14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md): NAT gateways cost $0.045/hr plus $0.045/GB processed; gateway endpoints for S3 + DynamoDB are free and skip NAT entirely; interface endpoints for ECR/STS/EC2/CloudWatch-Logs/KMS pay for themselves at ~50 GB/month of pulled data.
- [09: ARM/Graviton on EKS](14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md): Graviton (AWS's ARM EC2 line) is ~20% cheaper than the equivalent x86 instance with the same SLA, with one disciplinary requirement: every container image you run must be multi-arch (or arm64-only); the Terraform NodePool move + Docker buildx multi-platform path.
- [10: GitOps bootstrap on a fresh EKS cluster](14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md): Argo CD has a chicken-and-egg problem: it reconciles the cluster from Git, but Argo CD itself must first exist; Terraform installs Argo CD as a one-shot bootstrap, then Argo CD takes over via a single root App-of-Apps Application.
- [11: Multi-region active-active: cloud reality](14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md): Part 13 ch.03 walked the shape on kind; this chapter is the cloud reality: real Route 53 latency-based routing, real Global Accelerator (when it beats DNS), real CNPG cross-region streaming over Transit Gateway, real failover drills with measurable RTO/RPO, and the cross-region data path.
- [12: Supply chain security in production](14-eks-in-production-a-to-z/12-supply-chain-security.md): the cloud-deployed path of Part 05 ch.03's four-stage trust chain: AWS ECR enhanced scanning, `syft` for SBOM-as-build-artifact, cosign keyless signing in GitHub Actions (OIDC → Fulcio → Rekor: no long-lived keys), and Kyverno `ClusterPolicy.verifyImages` at admission.
- [13: Runtime defense & container security](14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md): admission stops bad images, PSA stops bad Pod specs, signing proves provenance: none can see what happens inside a running container; Falco + Tetragon for syscall-level rules, GuardDuty for EKS Protection for AWS-side anomalies, and the alerting glue (SNS → PagerDuty → human).
- [14: Backup and restore with Velero](14-eks-in-production-a-to-z/14-backup-and-restore-velero.md): etcd snapshots, EBS snapshots, RDS PITR, S3 versioning: none of them restore a deleted ConfigMap, a mangled Helm release, or a Namespace someone wiped while testing the GitOps reconciler; Velero snapshots API objects + their PVs to S3 on schedule, with selective and cross-cluster restore.
- [15: Cilium / eBPF on EKS](14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md): VPC-CNI is solid but has a ceiling (L3/L4-only NetworkPolicy, kube-proxy iptables/IPVS scaling, no flow-level Pod-identity observability); Cilium native routing + Hubble flow visibility + L7-aware NetworkPolicy + kube-proxy replacement on EKS, with the migration runbook.
- [16: Developer experience for Kubernetes teams](14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md): a platform whose inner loop is `git push` → wait 8 minutes → check logs → debug → repeat is a platform with a velocity tax; Telepresence + Mirrord + Skaffold + Tilt + Devcontainers as the EKS-flavoured developer-loop toolkit.
- [17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md): the capstone, synthesising chapters 14.01–14.16 into a structured 90-day onboarding runbook for a team taking over an EKS production platform, with cross-region DR, AWS account baseline (AWS Config conformance pack, IAM Access Analyzer, GuardDuty multi-account), and weekly checkpoints.

### Part 15: Day-to-Day Production Operations

> The full operational lifecycle: a change moves from developer's branch
> through PR, CI/CD, signing, multi-environment promotion, progressive
> delivery, secrets, rollback, feature flags, hotfix, incident response, and
> day-to-day ops. Closes with the 90-day capstone for a team taking over a
> production platform.

- [01: The PR-to-production lifecycle](15-day-to-day-production-ops/01-pr-to-production-lifecycle.md): the mental model of the full ops loop Part 15 is built around; the loop's eight stages (commit → PR → CI → review/merge → GitOps repo update → Argo CD reconcile → progressive rollout → SLO gate → done) and the load-bearing rule it enforces: every change to production is a Git commit; nothing else.
- [02: Application CI/CD pipelines](15-day-to-day-production-ops/02-application-cicd-pipelines.md):
  the application-side pipeline for the Bookstore Platform via GitHub Actions;
  build caching (Go modules + Docker buildx GHA cache), fail-fast, branch
  protection rules, the "CI ate my repo" untrusted-PR-with-secrets footgun,
  GitHub Actions OIDC trust for ECR push (no static AWS keys, ever), then a
  shared composite action, concurrency groups and release notes tied to the
  image digests.
- [03: Image signing and provenance in CI](15-day-to-day-production-ops/03-image-signing-and-provenance.md): the CI-side of supply-chain trust: cosign keyless via GitHub Actions OIDC, SBOM via syft bound to the image digest with `cosign attest`, SLSA provenance, the Kyverno `ClusterPolicy` matching OIDC identity (issuer + subject regexp), and the honest audit → enforce migration path.
- [04: Multi-environment promotion](15-day-to-day-production-ops/04-multi-environment-promotion.md): the dev → staging → prod pipeline as Git mechanics, not a CI/CD product feature: one Argo CD `ApplicationSet` over the Cluster generator, three Kustomize overlays that differ ONLY in image-tag + secret-source + scale, promotion = a Git PR that bumps `images[].newTag`, environment parity as a hard invariant.
- [05: Production secrets: Vault + ESO + rotation](15-day-to-day-production-ops/05-production-secrets-vault-eso.md): a real HA Vault provisioned by Phase 15-R Terraform with KMS auto-unseal, the three-step bootstrap (unseal → init Kubernetes auth method → bind first policy), the multi-tenant `ClusterSecretStore` + per-tenant `ExternalSecret` pattern, Vault token leasing and rotation cadence, dynamic Postgres credentials.
- [06: Progressive delivery in production](15-day-to-day-production-ops/06-progressive-delivery-in-production.md): an Argo Rollouts canary in production, gated by an `AnalysisTemplate` querying real Prometheus SLO metrics (success-rate, p99 latency, saturation), auto-promote on green / auto-rollback on red, blue-green for stateful workloads, the SLO-gate handoff between Rollouts and Grafana.
- [07: Rollback playbook](15-day-to-day-production-ops/07-rollback-playbook.md): the three rollback layers every production platform needs: code (Argo CD / Argo Rollouts / Helm), data (Postgres PITR / S3 versioning / Velero), config (Argo CD Application git-revert), with the decision tree that picks the right layer per symptom, and the forward-compatible-schema footgun, plus a run lab on a live Postgres table: index locks, `lock_timeout`, defaults, `NOT NULL` via `CHECK`, batched backfill, and a migration Job.
- [08: Feature flags and dark launches](15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md): decoupling deploy from release: a binary ships dark (new code in production, disabled by a flag), then a targeted flag flip rolls the feature to a cohort, then wider, then 100%; the four flag use-cases (dark launch / canary by cohort / A-B / kill switch); Flagsmith vs LaunchDarkly vs Unleash vs OpenFeature.
- [09: Hotfix workflow and breakglass](15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md): the emergency lane when normal CI/CD is too slow to mitigate a P0: branch-protection bypass via repo admin, CI fast-path that keeps `scan` but skips slow integration suites, a breakglass IAM role with 1-hour TTL + every action audited to CloudTrail, and the post-incident cleanup.
- [10: Incident response & on-call](15-day-to-day-production-ops/10-incident-response-and-on-call.md): the full lifecycle (detect → triage → resolve → learn), each phase with its operationalising artefact (Alertmanager → PagerDuty, severity matrix, runbook + IC discipline, blameless postmortem); the three production traps: alerts without runbooks, services without owners, and the "we'll write the postmortem next week" trap.
- [11: Day-to-day production operations](15-day-to-day-production-ops/11-day-to-day-production-ops.md): the weekly / monthly / quarterly cadence that turns "we ship code" into "we own production": cost reviews every Monday, capacity reviews bi-weekly Friday, on-call reviews weekly, postmortem reviews monthly; scaling decisions, the 90-day check-in, and three production traps; plus guarded auto-remediation started by an alert (dry-run, rate limit, kill switch, one-run approval, audit record), and toil counted from the alert history.
- [12: Capstone: the first 90 days running production](15-day-to-day-production-ops/12-capstone-first-90-days.md): synthesising chapters 15.01–15.11 into a structured 90-day plan for a team taking over a production Bookstore Platform v2: weeks 1–4 (orient + on-call shadowing), weeks 5–8 (own the change discipline), weeks 9–12 (own production), with explicit checkpoints, deliverables, and the readiness scorecard.

### Appendix
- [A: kubectl cheatsheet](appendix/A-kubectl-cheatsheet.md)
- [B: Glossary](appendix/B-glossary.md)
- [C: YAML and API conventions](appendix/C-yaml-and-api-conventions.md)
- [D: Further reading](appendix/D-further-reading.md)
- [E: Learning paths](appendix/E-learning-paths.md)
- [F - Concept map, tag index, and reading paths](appendix/F-concept-map.md)
- [G: The mastery path](appendix/G-mastery-path.md)

### Parts 16 and 17: outlines

These two Parts hold a plan and no chapters. They are parked on purpose, and
each keeps its own rule: no chapter is written before its lab has run, on a
real GKE cluster for Part 16 and on a GPU on GKE for Part 17. Part 16's labs
L2 to L4 and Part 17's labs G1 to G8 have not run, and a chapter written from
documentation would be the unexecuted text that rule exists to prevent.

The same subjects are taught elsewhere, and each chapter says what it ran and
what it only cites:

- GKE and AKS for engineers who know EKS: [10.11][c1011] and [10.12][c1012],
  taught from the providers' documentation with offline labs.
- The ML platform without a GPU: Part 12, from [12.11][c1211] to [12.27][c1227],
  on kind, CPU runners and simulators, with every GPU path cited and marked
  not run.

- [Part 16: GKE in production, A to Z](16-gke-in-production-a-to-z/README.md)
- [Part 17: Running the ML platform on GKE](17-ml-platform-on-gke/README.md)

[c1011]: 10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md
[c1012]: 10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md
[c1211]: 12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md
[c1225]: 12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md
[c1227]: 12-kubernetes-for-machine-learning/27-a-model-release-controller.md

### Part 18: DevSecOps in practice

> *The practice and programme layer around the controls Part 05 teaches.*
> Threat modelling as a method, the lifecycle and operating model, maturity
> and metrics, vulnerability management, dependency and pipeline attacks,
> application and API security, runners and repository governance, secrets
> practice, posture as code, and detection engineering. Labs run on kind and
> on GitHub Actions runners, with nothing on a cloud account, and each lab
> runs before its chapter is written.

- [Part 18 overview](18-devsecops-practice/README.md): how the Part relates to Part 05 and 07.03, and the rule that insecure-on-purpose labs run only in a lab-owned namespace.
- [01: Threat modelling as a method](18-devsecops-practice/01-threat-modelling-as-a-method.md): data flow diagrams, STRIDE, attack trees and risk scoring, then a model of a new service built from a blank page and kept current as code.
- [02: The DevSecOps lifecycle and operating model](18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md): which control sits at each stage, defence in depth on one threat, guardrail versus gate, champions, and exceptions with an approver.
- [03: Maturity, drivers and metrics](18-devsecops-practice/03-maturity-drivers-and-metrics.md): a maturity scorecard of the Bookstore platform, why regulation is asking now, and the few metrics worth tracking.
- [04: Vulnerability management at scale](18-devsecops-practice/04-vulnerability-management-at-scale.md): ranking findings by exploit likelihood and exposure, remediation windows enforced in a pipeline, and a rescan of what is already published.
- [05: Dependency attacks and update automation](18-devsecops-practice/05-dependency-attacks-and-update-automation.md): typosquatting, dependency confusion and install-script malware, then automated updates with a policy for what merges unattended.
- [06: Application security for platform engineers](18-devsecops-practice/06-application-security-for-platform-engineers.md): vulnerability classes reproduced, fixed and rescanned, SSRF as a path to the kube-API, and a static analysis gate that blocks only new findings.
- [07: API security and DAST beyond the baseline](18-devsecops-practice/07-api-security-and-dast.md): broken object-level authorisation and token flaws attacked and fixed on a lab-only service, plus authenticated scans and fuzzing in CI.
- [08: The pipeline as a target](18-devsecops-practice/08-the-pipeline-as-a-target.md): the CI/CD risk list mapped to the controls already in place, poisoned pipeline execution exploited and fixed, and runner egress blocked.
- [09: Runners and repository governance on Kubernetes](18-devsecops-practice/09-runners-and-repository-governance.md): ephemeral runners on a cluster, why a Docker socket breaks isolation, and organisation and repository policy kept as code.
- [10: Secrets practice: the developer side and leak response](18-devsecops-practice/10-secrets-practice-and-leak-response.md): push protection and history sweeps, a leak runbook that revokes first, and build-time secrets that stay out of image layers.
- [11: Posture and compliance as code](18-devsecops-practice/11-posture-and-compliance-as-code.md):
  benchmark scans as a CI gate, policy reports kept as evidence, a recurring
  evidence bundle mapped to a control framework, and a cardholder-data
  environment scoped with labels and a segmentation matrix.
- [12: Detection engineering and response drills](18-devsecops-practice/12-detection-engineering-and-response-drills.md): a runtime rule written from scratch and unit tested, detections mapped to attacker techniques, and a timed game day that measures detection and response.

### Part 19: Running Kubernetes yourself

> *The layer under the API.* The kubelet and its configuration, cgroups,
> containerd, static Pods, etcd and kubeadm, each worked on a node of a kind
> cluster the lab creates and deletes. Read it after Part 08: the number only
> says it was added last. All eight chapters are written, and each runs its lab
> before it is written.

- [Part 19 overview](19-running-kubernetes-yourself/README.md): what the Part is for, the rules its labs follow, and the eight chapters in reading order.
- [19.01: Kubelet configuration, eviction and node resource managers](19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md)
- [19.02: cgroups v2, CPU throttling and pressure stall information](19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md)
- [19.03: The Pod start path, the container runtime and node debugging](19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md)
- [19.04: Node maintenance, failure and replacement](19-running-kubernetes-yourself/04-node-maintenance-and-failure.md)
- [19.05: Control-plane failure drills](19-running-kubernetes-yourself/05-control-plane-failure-drills.md)
- [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)
- [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md)
- [19.08: Clusters as objects: Cluster API and ClusterClass](19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

### Part 20: Services behind the platform

> *The code the platform runs.* Parts 00 to 19 run services. This one writes
> them, queries them, speeds them up and reviews them. Read it any time after
> Part 06: the number only says it was added last. Each of its seven chapters
> runs its lab before it is written.

- [Part 20 overview](20-services-behind-the-platform/README.md): what the Part is for, the rules its chapters follow, and the seven chapters in reading order.
- [20.01: A Go service that survives production: deadlines, pools, load limits, shutdown and its own traces](20-services-behind-the-platform/01-a-go-service-that-survives-production.md)
- [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](20-services-behind-the-platform/02-writes-that-stay-correct.md)
- [20.03: PostgreSQL for the person who writes the queries: plans, indexes, statistics and vacuum](20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md)
- [20.04: A streaming service with gRPC and client certificates](20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md)
- [20.05: Make it faster and prove it](20-services-behind-the-platform/05-make-it-faster-and-prove-it.md)
- [20.06: Changing and reviewing code you did not write](20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md)
- [20.07: Running a message pipeline from the consumer side](20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md)

### Example app & manifests
- [`examples/bookstore/app/`](examples/bookstore/app/README.md): service source + Dockerfiles
- `examples/bookstore/raw-manifests/`: plain YAML, layered by the early/mid chapters
- `examples/bookstore/helm/bookstore/`: Helm chart (Part 07)
- `examples/bookstore/kustomize/`: base + dev/staging/prod overlays (Part 07)
- `examples/bookstore/argocd/`: Argo CD Application / App-of-Apps (Part 07)
- `examples/bookstore/operators/`: CloudNativePG `Cluster` for the Postgres operator path (Part 08 ch.05)
- `examples/bookstore/cloud/`: cloud-only manifests (e.g. Karpenter `NodePool` / `EC2NodeClass`) (Part 10)
- `examples/bookstore/operator/`: a real Kubebuilder operator for the `BookstoreTenant` CRD (Part 11 ch.02)
- `examples/bookstore/mesh/`: Istio mTLS / canary `HTTPRoute` / `VirtualService` / ambient-mode enrollment (Part 11 ch.04)
- `examples/bookstore/secrets/`: External Secrets Operator + Vault wiring (Part 11 ch.05)
- `examples/bookstore/multicluster/`: Argo CD `ApplicationSet` + Karmada `PropagationPolicy` (Part 11 ch.06)
- `examples/bookstore/chaos/`: Chaos Mesh experiments + a Workflow game day (Part 11 ch.07)
- `examples/bookstore/platform/`: Crossplane Composition/XRD/claim, Backstage template, HA `kind` config (Part 11 ch.10)
- `examples/bookstore/ml/`: GPU jobs, training, notebooks, serving (KServe), pipelines (Part 12)
- [`examples/bookstore-platform/`](examples/bookstore-platform/): the **v2 platform** sibling tree (tenancy / regions / auth / search / payments / edge / ML / observability / cost / Backstage / runbooks) for Part 13; the v1 `examples/bookstore/` tree above stays byte-identical for Parts 00 - 12

---

## How to use this guide

Read the parts in order: each builds on the last, and the Bookstore manifests
are cumulative. If you only have a week, or you have a role in mind,
[appendix E](appendix/E-learning-paths.md) gives ordered fast-track and
platform paths. For the long, ordered route through every chapter, with
checkpoints, hours and a troubleshooting gauntlet to practise on, read
[appendix G](appendix/G-mastery-path.md). Keep
[appendix A](appendix/A-kubectl-cheatsheet.md) and
[appendix B](appendix/B-glossary.md) open as you work.
