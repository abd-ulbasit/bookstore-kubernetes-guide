# Appendix F: Concept map, tag index, and reading paths

> 199 chapters is a lot. **This appendix is the index.** It exists so a reader
> standing in front of the table of contents doesn't drown.

There are three different ways to navigate the guide and this appendix exposes
all three:

1. **By concept**: Section 2 is a single Mermaid concept map of "X builds on Y"
   relationships across the guide. If you've learned **X**, the arrows tell you
   what **Y** (and **Z**, and **W**) the rest of the guide says you can attack
   next.
2. **By tag**: Section 3 is an alphabetical tag index. Each chapter carries a
   `<!-- tags: ... -->` HTML comment near its top; this index turns those tags
   inside out so you can ask "show me every chapter about `argo-cd`" or
   "everything tagged `cost`" and get an ordered chapter list.
3. **By goal**: Section 4 is eight topic-driven reading paths. Each is an
   ordered, opinionated chapter list with a one-line "why this chapter, why
   here" plus an estimated time-to-complete and a one-sentence outcome
   statement at the end.

These three lenses **complement** [Appendix E: Learning paths](E-learning-paths.md),
which gives the role-based arcs. Appendix E is the high-level "which arc do I
follow?"; Appendix F is the fine-grained "for *this specific topic*, in *this
order*, here are the chapters."

A few practical notes before the rest of the appendix:

- **Tags are the source of truth.** Every chapter that participates in the
  index has a single HTML comment in its header block of the form
  `<!-- tags: tag1, tag2, tag3 -->`. The tag list in Section 3 is generated
  *from* those comments: adding a new tag to a chapter is the entire workflow.
- **The concept map is curated, not generated.** Section 2's diagram is hand-
  drawn. It shows the load-bearing edges only, not every possible
  cross-reference. The goal is "what to learn next", not "every
  link that exists." A complete machine-readable cross-reference would be the
  full text of the guide.
- **Reading paths are opinionated.** Section 4 lists eight paths. Each is *one*
  reasonable order through a slice of the guide, not the only one. If a path
  says "skip chapters X and Y", that's a deliberate scoping decision for the
  named outcome, not a claim that X and Y are unimportant.
- **Single-chapter tags are intentionally omitted from Section 3.** A tag that
  appears in only one chapter (like `coredns`, `metallb`, `meilisearch`,
  `traefik`) provides zero indexing value; it just points back to that
  one chapter, which the reader can already find through the tag's broader
  parent (`networking`, `bookstore-v2`).
  Section 3 lists the 183 tags that span 2+ chapters; the 497 single-chapter
  tags remain in the chapter headers for future search/grouping but don't
  clutter the human-readable index.

If you only have time to read one section of this appendix, read **Section 4:
Reading paths**, find the path closest to your goal, and follow it. Sections 2
and 3 are tools for when a path doesn't quite fit and you need to assemble a
custom route.

---

## Section 2: The big-picture concept map

The diagram below shows the major architectural relationships in the guide.
Each node is a *concept* (not a chapter) and each edge means "X builds on Y" or
"Y is the next stop after X". Nodes are clustered by Part to make it easier to
trace which part of the guide owns each step.

The map is deliberately incomplete: only the load-bearing edges are drawn.
For example, almost everything in Parts 10-15 implicitly depends on Pods and
Services from Parts 01-02, but only the *new* concepts that a later part
introduces get their own edges. The rule is "if you don't know **X**, the
chapter introducing **Y** will be hard," and the arrow points from X to Y.

The Part 00 node marked 00.08 is
[Security foundations](../00-foundations/08-security-foundations.md).

```mermaid
graph LR
    %% Part 00 — foundations
    subgraph p00["Part 00 - Foundations"]
        containers["Containers / OCI images"]
        api["Declarative API model"]
        controlplane["Control plane / etcd"]
        nodeplane["Node plane / kubelet / containerd"]
        threat["Threat model / trust boundaries (00.08)"]
    end

    %% Part 01 — workloads
    subgraph p01["Part 01 - Core workloads"]
        pod["Pods"]
        probes["Probes + lifecycle"]
        qos["Requests/limits + QoS"]
        rs["ReplicaSets / Deployments"]
        sts["StatefulSets"]
        ds["DaemonSets"]
        jobs["Jobs / CronJobs"]
        rollout["Rolling / blue-green / canary"]
    end

    %% Part 02 — networking
    subgraph p02["Part 02 - Networking"]
        svc["Services"]
        dns["DNS / service discovery"]
        ing["Ingress"]
        gw["Gateway API"]
        netpol["NetworkPolicies"]
    end

    %% Part 03 — config + storage
    subgraph p03["Part 03 - Config + storage"]
        cm["ConfigMaps"]
        sec["Secrets"]
        vol["Volumes"]
        pvc["PV / PVC / StorageClass"]
        statefuldata["Stateful data + operators"]
    end

    %% Part 04 — scheduling
    subgraph p04["Part 04 - Scheduling"]
        sched["Scheduler basics"]
        affinity["Affinity / taints / topology"]
        prio["Priority + preemption"]
    end

    %% Part 05 — security
    subgraph p05["Part 05 - Security"]
        attacker["Attacker view and goals (05.00)"]
        rbac["Authn, authz and RBAC (05.01)"]
        psa["Pod Security Admission, escape, user namespaces (05.02)"]
        supply["Supply chain, SBOM, signing (05.03)"]
        secrets["Secrets at rest and KMS (05.04)"]
        sandbox["Kernel isolation (05.05)"]
        hard["Control plane and node hardening, CIS (05.06)"]
        admit["Admission control and policy as code (05.07)"]
        detect["Audit logs and runtime detection (05.08)"]
        vuln["Running security on a platform team (05.09)"]
        capstone["Capstone: attack and harden the bookstore (05.10)"]
    end

    %% Part 06 — production readiness
    subgraph p06["Part 06 - Production readiness"]
        metrics["Metrics + Prometheus"]
        logs["Logs"]
        traces["Tracing / OTel"]
        autoscale["HPA / VPA / cluster-autoscaler"]
        pdb["PDB / disruption budgets"]
    end

    %% Part 07 — delivery
    subgraph p07["Part 07 - Delivery"]
        helm["Helm"]
        kust["Kustomize"]
        cicd["CI/CD pipeline"]
        argocd["Argo CD / GitOps"]
        progdel["Argo Rollouts / progressive delivery"]
    end

    %% Part 08 — day-2
    subgraph p08["Part 08 - Day-2 ops"]
        lifecycle["Cluster lifecycle"]
        backup["Backup / Velero"]
        tshoot["Troubleshooting playbook"]
        tenancy["Multi-tenancy / namespaces"]
        operators["Operators / CRDs"]
    end

    %% Part 09 — bookstore v1
    subgraph p09["Part 09 - Bookstore v1"]
        bookv1["End-to-end bookstore (v1)"]
    end

    %% Part 10 — cloud K8s
    subgraph p10["Part 10 - Cloud K8s"]
        managed["Managed K8s (EKS / GKE / AKS)"]
        iac["Terraform / IaC"]
        wkid["Workload identity / IRSA"]
        cloudnet["Cloud LB / CNI"]
        karp["Karpenter / cluster-autoscaler"]
    end

    %% Part 11 — advanced patterns
    subgraph p11["Part 11 - Advanced patterns"]
        admission["Admission webhooks"]
        opdev["Operator development"]
        apf["API Priority and Fairness"]
        mesh["Service mesh / Istio"]
        secretscale["Vault + ESO at scale"]
        fleet["Multi-cluster / fleet"]
        chaos["Chaos engineering"]
        hacp["HA control plane / etcd"]
        platfeng["Platform engineering"]
    end

    %% Part 12 — ML
    subgraph p12["Part 12 - ML on K8s"]
        gpus["GPUs / MIG / accelerators"]
        kueue["Kueue / gang scheduling"]
        dist["Distributed training"]
        kserve["KServe / model serving"]
        mlpipe["ML pipelines / Argo Workflows"]
    end

    %% Part 13 — bookstore v2
    subgraph p13["Part 13 - Bookstore platform v2"]
        cross["Crossplane tenancy"]
        cnpg["CNPG multi-region"]
        keycloak["Keycloak / Istio JWT"]
        kafka["Kafka + Debezium"]
        coraza["Coraza WAF + edge"]
        opencost["OpenCost per-tenant"]
        backstage["Backstage IDP"]
        runbook["Day-2 runbook + DR drill"]
    end

    %% Part 14 — EKS production
    subgraph p14["Part 14 - EKS A-to-Z"]
        tfstate["Terraform state in prod"]
        ekslife["EKS cluster lifecycle"]
        addons["EKS addon management"]
        graviton["ARM / Graviton"]
        cilium["Cilium / eBPF on EKS"]
        velero["Velero on EKS"]
        crossdr["Cross-region DR"]
    end

    %% Part 15 — daily ops
    subgraph p15["Part 15 - Day-to-day ops"]
        prtoprod["PR-to-prod lifecycle"]
        appcicd["App CI/CD"]
        cosign["Cosign / provenance"]
        promote["Multi-env promotion"]
        vault["Vault + ESO + rotation"]
        rollback["Rollback playbook"]
        flags["Feature flags"]
        hotfix["Hotfix + breakglass"]
        oncall["Incident response + on-call"]
        d2d["Day-to-day ops"]
        d90["First 90 days"]
    end

    %% Part 20: services behind the platform
    subgraph p20["Part 20 - Services behind the platform"]
        gosvc["Go service limits and shutdown (20.01)"]
        writes["Idempotency and isolation (20.02)"]
        queries["Query plans and vacuum (20.03)"]
        streams["gRPC streams and client certificates (20.04)"]
        perf["Measured performance work (20.05)"]
        review["Changing and reviewing code (20.06)"]
        consume["Consumer-side pipeline operations (20.07)"]
    end

    %% Foundations -> core
    containers --> pod
    api --> pod
    controlplane --> api
    nodeplane --> pod

    %% Core workloads chain
    pod --> probes
    probes --> qos
    qos --> rs
    rs --> rollout
    pod --> sts
    pod --> ds
    pod --> jobs

    %% Workloads -> networking
    rs --> svc
    svc --> dns
    svc --> ing
    ing --> gw
    svc --> netpol

    %% Config + storage
    pod --> cm
    cm --> sec
    pod --> vol
    vol --> pvc
    pvc --> statefuldata
    sts --> statefuldata

    %% Scheduling
    pod --> sched
    sched --> affinity
    sched --> prio
    ds --> affinity

    %% Security
    threat --> attacker
    api --> rbac
    attacker --> rbac
    attacker --> psa
    pod --> psa
    psa --> sandbox
    nodeplane --> sandbox
    psa --> admit
    cicd --> supply
    supply --> vuln
    sec --> secrets
    controlplane --> hard
    hard --> detect
    detect --> capstone
    vuln --> capstone

    %% Production readiness
    pod --> metrics
    pod --> logs
    pod --> traces
    rs --> autoscale
    rs --> pdb

    %% Delivery chain
    rs --> helm
    rs --> kust
    helm --> cicd
    kust --> cicd
    cicd --> argocd
    argocd --> progdel
    rollout --> progdel

    %% Day-2 ops
    statefuldata --> backup
    metrics --> tshoot
    logs --> tshoot
    rbac --> tenancy
    tenancy --> operators

    %% Bookstore v1 = integration point of Parts 00-08
    rs --> bookv1
    svc --> bookv1
    ing --> bookv1
    cm --> bookv1
    metrics --> bookv1
    argocd --> bookv1

    %% Cloud
    bookv1 --> managed
    managed --> iac
    managed --> wkid
    managed --> cloudnet
    autoscale --> karp

    %% Advanced patterns
    operators --> opdev
    rbac --> admission
    admit --> admission
    sec --> secretscale
    secretscale --> vault
    managed --> fleet
    fleet --> argocd
    metrics --> chaos
    controlplane --> hacp
    platfeng --> backstage

    %% ML
    bookv1 --> gpus
    sched --> kueue
    gpus --> dist
    statefuldata --> dist
    rs --> kserve
    autoscale --> kserve
    argocd --> mlpipe

    %% Bookstore v2 (platform capstone)
    platfeng --> cross
    fleet --> cnpg
    statefuldata --> cnpg
    wkid --> keycloak
    mesh --> keycloak
    kserve --> kafka
    statefuldata --> kafka
    ing --> coraza
    mesh --> coraza
    metrics --> opencost
    platfeng --> backstage
    chaos --> runbook

    %% EKS A-to-Z
    iac --> tfstate
    managed --> ekslife
    ekslife --> addons
    karp --> graviton
    cloudnet --> cilium
    backup --> velero
    cnpg --> crossdr

    %% Day-to-day ops
    argocd --> prtoprod
    progdel --> prtoprod
    cicd --> appcicd
    supply --> cosign
    kust --> promote
    argocd --> promote
    progdel --> rollback
    progdel --> flags
    rollback --> hotfix
    tshoot --> oncall
    detect --> oncall
    runbook --> oncall
    crossdr --> oncall
    oncall --> d2d
    d2d --> d90

    %% Services behind the platform
    opdev --> gosvc
    probes --> gosvc
    traces --> gosvc
    gosvc --> writes
    psa --> queries
    svc --> streams
    probes --> streams
    traces --> perf
    psa --> perf
    opdev --> review
    kafka --> consume
    autoscale --> consume
    gosvc --> consume
    writes --> consume
    %% icon: hard control-plane
```

How to read the map: pick a node you already know, follow the outgoing arrows.
That's your shortlist for "what to learn next." If you want a curated *ordering*
of those nodes, jump to Section 4.

---

## Section 3: Alphabetical tag index

Every chapter that participates in this index carries a
`<!-- tags: tag1, tag2, ... -->` HTML comment near its title. The list below is
the inverse map: for each multi-chapter tag, the chapters that carry it,
sorted alphabetically.

Tags are shown grouped by first letter for navigation. The number in
parentheses after each tag is the count of chapters that carry it. Single-
chapter tags are omitted (497 of them); they remain in chapter headers for
future tooling but don't help indexing.

#### A

**`admission`** (5) - [05.07 - Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) · [05.09 - Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [05.10 - Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md)

**`aks`** (6): [10.01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [10.04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md)

**`allocatable`** (2): [04.01: The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) · [19.01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md)

**`api-design`** (2): [11.15: 15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) · [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](../20-services-behind-the-platform/02-writes-that-stay-correct.md)

**`api-server`** (2): [00.03: Architecture overview](../00-foundations/03-architecture-overview.md) · [00.04: Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md)

**`app-cicd`** (3): [15.02: Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) · [15.03: Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) · [15.08: Feature flags and dark launches](../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md)

**`argo-cd`** (5): [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [11.06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) · [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) · [15.04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`argo-rollouts`** (4): [06.07: SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) · [07.05: Progressive delivery](../07-delivery/05-progressive-delivery.md) · [15.06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) · [15.07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md)

**`argo-workflows`** (2): [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) · [13.08, Real ML loop: training -> registry -> serving -> drift -> retrain](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)

**`audit`** (3) - [05.08 - Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) · [14.05 - Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md)

**`autoscaling`** (8): [02.03: DNS and service discovery](../02-networking/03-dns-and-discovery.md) · [06.04: Autoscaling](../06-production-readiness/04-autoscaling.md) · [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) · [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.14: Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) · [12.23: Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue](../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md) · [15.11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md)

#### B

**`backstage`** (2): [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) · [13.11, Developer portal: Backstage scaffolder + software catalog + tech docs](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md)

**`backup`** (5): [08.02: Backup and disaster recovery](../08-day-2-operations/02-backup-and-dr.md) · [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [08.07: Database recovery with CloudNativePG](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) · [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) · [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)

**`batch`** (4): [01.07: Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) · [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) · [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md)

**`bookstore-v2`** (12): [13.01, Bookstore 2.0: from toy to platform](../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md) · [13.02: Tenancy model and onboarding via Crossplane](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md) · [13.03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md) · [13.04, Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) · [13.05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) · [13.06: Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md) · [13.07, Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) · [13.08, Real ML loop: training -> registry -> serving -> drift -> retrain](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md) · [13.09, Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) · [13.10, Cost: OpenCost per-tenant, per-cluster, per-region](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) · [13.11, Developer portal: Backstage scaffolder + software catalog + tech docs](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) · [13.12, Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)

**`buildkit`** (2): [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) · [18.10: Secrets practice: the developer side and leak response](../18-devsecops-practice/10-secrets-practice-and-leak-response.md)

#### C

**`canary`** (3): [01.08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md) · [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`capacity-planning`** (2): [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md)

**`capstone`** (4) - [05.10 - Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [09.01 - Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) · [13.01 - Bookstore 2.0: from toy to platform](../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md) · [13.12 - Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)

**`certificates`** (2): [19.05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md) · [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md)

**`ci-cd`** (16): [05.03: Supply chain security](../05-security/03-supply-chain.md) · [07.01: Packaging with Helm](../07-delivery/01-packaging-helm.md) · [07.02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) · [07.03: CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [07.05: Progressive delivery](../07-delivery/05-progressive-delivery.md) · [10.13: An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) · [14.12: Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) · [14.16: Developer experience for Kubernetes teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) · [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) · [15.02: Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) · [15.03: Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) · [15.09: Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) · [18.08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`cilium`** (6): [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md) · [10.04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) · [14.15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md)

**`cis-benchmark`** (2): [05.09: Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md)

**`client-go`** (2): [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md)

**`cloud`** (24): [08.01: Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) · [10.01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [10.04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) · [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) · [10.10: Cloud foundations under the cluster: accounts, access, addresses and private paths](../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) · [14.01: Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) · [14.02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) · [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) · [14.04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) · [14.05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) · [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) · [14.08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) · [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) · [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) · [14.11, Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) · [14.12: Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) · [14.13: Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) · [14.15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) · [14.16: Developer experience for Kubernetes teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md)

**`cluster-api`** (2): [10.08: Self-managed and bare metal](../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

**`cni`** (2): [02.01: The networking model](../02-networking/01-networking-model.md) · [19.03: The Pod start path, the container runtime and node debugging](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md)

**`cnpg`** (3): [03.05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [08.05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) · [13.03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md)

**`compliance`** (2): [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md)

**`containerd`** (2): [00.05: Node components](../00-foundations/05-node-components.md) · [19.03: The Pod start path, the container runtime and node debugging](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md)

**`containers`** (2): [00.02: Containers and images](../00-foundations/02-containers-and-images.md) · [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md)

**`control-plane`** (5) - [00.03 - Architecture overview](../00-foundations/03-architecture-overview.md) · [00.04 - Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [19.05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md) · [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)

**`controller-runtime`** (4): [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) · [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md)

**`controllers`** (2): [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md)

**`core-objects`** (14): [00.01: Why Kubernetes](../00-foundations/01-why-kubernetes.md) · [01.01: Pods](../01-core-workloads/01-pods.md) · [01.02: Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) · [01.03: Resources and QoS](../01-core-workloads/03-resources-and-qos.md) · [01.04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) · [01.05: StatefulSets](../01-core-workloads/05-statefulsets.md) · [01.06: DaemonSets](../01-core-workloads/06-daemonsets.md) · [01.07: Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) · [01.08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md) · [03.01: ConfigMaps](../03-config-and-storage/01-configmaps.md) · [05.01: Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) · [05.02: Pod security](../05-security/02-pod-security.md) · [06.05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) · [08.05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md)

**`cosign`** (2): [14.12: Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) · [15.03: Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md)

**`cost`** (11): [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) · [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [13.10, Cost: OpenCost per-tenant, per-cluster, per-region](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) · [14.05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) · [14.08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) · [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) · [14.11, Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md)

**`crds`** (2): [11.02: Operator development](../11-advanced-production-patterns/02-operator-development.md) · [11.13: A CRD API that lasts: validation, versions and storage migration](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md)

**`credentials`** (2): [03.05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [18.08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md)

**`crossplane`** (4): [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) · [11.15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [13.02: Tenancy model and onboarding via Crossplane](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md)

**`csi`** (5): [03.04: Persistent storage](../03-config-and-storage/04-persistent-storage.md) · [03.06: CSI in practice: snapshots, clones, expansion and storage failures](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) · [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [11.11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md) · [19.04: Node maintenance, failure and replacement](../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md)

**`cvss`** (2): [18.01: Threat modelling as a method](../18-devsecops-practice/01-threat-modelling-as-a-method.md) · [18.04: Vulnerability management at scale](../18-devsecops-practice/04-vulnerability-management-at-scale.md)

#### D

**`day-2`** (48) - [05.00 - The attacker's view](../05-security/00-the-attackers-view.md) · [05.01 - Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) · [05.02 - Pod security](../05-security/02-pod-security.md) · [05.03 - Supply chain security](../05-security/03-supply-chain.md) · [05.04 - Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [06.01 - Observability: metrics](../06-production-readiness/01-observability-metrics.md) · [06.02 - Logging](../06-production-readiness/02-logging.md) · [06.03 - Tracing](../06-production-readiness/03-tracing.md) · [06.04 - Autoscaling](../06-production-readiness/04-autoscaling.md) · [06.05 - Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) · [06.06 - Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [08.01 - Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) · [08.02 - Backup and disaster recovery](../08-day-2-operations/02-backup-and-dr.md) · [08.03 - Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) · [08.04 - Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) · [08.05 - Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) · [09.01 - Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) · [10.01 - The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [10.02 - Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [10.05 - Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [10.06 - Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) · [11.01 - Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) · [11.02 - Operator development](../11-advanced-production-patterns/02-operator-development.md) · [11.03 - API Priority and Fairness](../11-advanced-production-patterns/03-api-priority-and-fairness.md) · [11.07 - Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) · [11.08 - HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) · [11.09 - Performance and scalability](../11-advanced-production-patterns/09-performance-and-scalability.md) · [11.13: A CRD API that lasts: validation, versions and storage migration](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md) · [13.03 - Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md) · [13.12 - Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) · [14.01 - Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) · [14.02 - EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) · [14.04 - Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) · [14.05 - Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.06 - Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) · [14.13 - Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) · [14.14 - Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) · [14.17 - Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) · [15.01 - The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) · [15.05 - Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) · [15.06 - Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) · [15.07 - Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md) · [15.08 - Feature flags and dark launches](../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md) · [15.09 - Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) · [15.10 - Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) · [15.11 - Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md) · [15.12 - Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md)

**`dcgm`** (2): [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md)

**`debezium`** (2): [13.05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) · [13.06: Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md)

**`deployments`** (2): [01.04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) · [01.08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md)

**`devsecops`** (21) - [05.09 - Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [06.08: Platform alerting and Prometheus at scale](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) · [07.03 - CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.13: An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) · [18.01: Threat modelling as a method](../18-devsecops-practice/01-threat-modelling-as-a-method.md) · [18.02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md) · [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md) · [18.04: Vulnerability management at scale](../18-devsecops-practice/04-vulnerability-management-at-scale.md) · [18.06: Application security for platform engineers](../18-devsecops-practice/06-application-security-for-platform-engineers.md) · [18.07: API security and DAST beyond the baseline](../18-devsecops-practice/07-api-security-and-dast.md) · [18.08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md) · [18.10: Secrets practice: the developer side and leak response](../18-devsecops-practice/10-secrets-practice-and-leak-response.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md) · [18.12: Detection engineering and response drills](../18-devsecops-practice/12-detection-engineering-and-response-drills.md) · [20.03: PostgreSQL for the person who writes the queries](../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md) · [20.06: Changing and reviewing code you did not write](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md) · [20.07: Running a message pipeline from the consumer side](../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md)

**`dr`** (9): [08.02: Backup and disaster recovery](../08-day-2-operations/02-backup-and-dr.md) · [11.06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) · [11.08: HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) · [13.03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md) · [13.12, Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) · [14.11, Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) · [14.14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) · [14.17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) · [15.07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md)

**`dra`** (2): [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md)

**`drain`** (2): [04.03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) · [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md)

**`drift`** (5): [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [08.01: Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) · [10.13: An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md)

#### E

**`ebs-csi`** (2): [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [14.04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md)

**`egress`** (3): [02.06: Network policies](../02-networking/06-network-policies.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md)

**`eks`** (16): [10.01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [10.04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) · [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [14.02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) · [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) · [14.04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) · [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) · [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) · [14.11, Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) · [14.14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) · [14.15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) · [14.16: Developer experience for Kubernetes teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) · [15.02: Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md)

**`endpointslices`** (2): [02.02: Services](../02-networking/02-services.md) · [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md)

**`envtest`** (2): [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md)

**`eso`** (2) - [11.05 - Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) · [15.05 - Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md)

**`etcd`** (7) - [00.03 - Architecture overview](../00-foundations/03-architecture-overview.md) · [00.04 - Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [11.16: Partitions, pauses and fencing: testing a distributed system on kind](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md) · [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) · [19.05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md) · [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)

**`eviction`** (4): [04.03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) · [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md) · [19.01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md) · [19.04: Node maintenance, failure and replacement](../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md)

**`exceptions`** (5) - [00.08 - Security foundations](../00-foundations/08-security-foundations.md) · [01.06 - DaemonSets](../01-core-workloads/06-daemonsets.md) · [05.09 - Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [18.02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md) · [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md)

#### F

**`falco`** (4) - [05.08 - Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [14.13 - Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) · [18.12: Detection engineering and response drills](../18-devsecops-practice/12-detection-engineering-and-response-drills.md)

**`finops`** (13): [06.04: Autoscaling](../06-production-readiness/04-autoscaling.md) · [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) · [13.10, Cost: OpenCost per-tenant, per-cluster, per-region](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) · [14.01: Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) · [14.05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) · [14.08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) · [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) · [14.17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) · [15.11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md)

**`foundations`** (15) - [00.01 - Why Kubernetes](../00-foundations/01-why-kubernetes.md) · [00.02 - Containers and images](../00-foundations/02-containers-and-images.md) · [00.03 - Architecture overview](../00-foundations/03-architecture-overview.md) · [00.04 - Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) · [00.05 - Node components](../00-foundations/05-node-components.md) · [00.06 - The declarative API model](../00-foundations/06-declarative-api-model.md) · [00.07 - Local cluster setup](../00-foundations/07-local-cluster-setup.md) · [00.08 - Security foundations](../00-foundations/08-security-foundations.md) · [05.00 - The attacker's view](../05-security/00-the-attackers-view.md) · [05.01 - Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) · [08.01 - Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) · [10.01 - The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [11.08 - HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) · [12.01 - Why ML on Kubernetes](../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md) · [14.01 - Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md)

#### G

**`gatekeeper`** (2): [05.07: Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md)

**`gateway-api`** (7): [02.05: Gateway API](../02-networking/05-gateway-api.md) · [02.08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) · [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`github-actions`** (3): [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [18.08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`gitops`** (21): [07.01: Packaging with Helm](../07-delivery/01-packaging-helm.md) · [07.02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) · [07.03: CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [07.05: Progressive delivery](../07-delivery/05-progressive-delivery.md) · [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md) · [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) · [09.01: Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) · [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [11.06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) · [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) · [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) · [13.11, Developer portal: Backstage scaffolder + software catalog + tech docs](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) · [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) · [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) · [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) · [15.02: Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) · [15.04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md) · [15.06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) · [15.08: Feature flags and dark launches](../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`gke`** (4): [10.01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) · [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md)

**`go`** (5): [04.05: A scheduler plugin in Go, and native gangs](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) · [20.01: A Go service that survives production](../20-services-behind-the-platform/01-a-go-service-that-survives-production.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md) · [20.06: Changing and reviewing code you did not write](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md)

**`gpu`** (13): [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md) · [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) · [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) · [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) · [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md)

**`graceful-shutdown`** (3): [01.02: Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) · [19.04: Node maintenance, failure and replacement](../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md) · [20.01: A Go service that survives production](../20-services-behind-the-platform/01-a-go-service-that-survives-production.md)

**`grpc`** (2): [02.08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) · [20.04: A streaming service with gRPC and client certificates](../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md)

**`gvisor`** (2): [05.05: Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](../05-security/05-kernel-isolation.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md)

#### H

**`ha`** (2): [00.04: Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) · [04.02: Affinity, taints, and topology](../04-scheduling/02-affinity-taints-topology.md)

**`helm`** (2): [07.01: Packaging with Helm](../07-delivery/01-packaging-helm.md) · [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md)

#### I

**`iam`** (2): [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.10: Cloud foundations under the cluster: accounts, access, addresses and private paths](../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md)

**`idempotency`** (3): [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](../20-services-behind-the-platform/02-writes-that-stay-correct.md) · [20.07: Running a message pipeline from the consumer side](../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md)

**`incident-response`** (4) - [05.08 - Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [15.09 - Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) · [15.10 - Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) · [18.12: Detection engineering and response drills](../18-devsecops-practice/12-detection-engineering-and-response-drills.md)

**`inference`** (8): [11.15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.14: Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) · [12.15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`ingress`** (2): [02.04: Ingress](../02-networking/04-ingress.md) · [06.05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md)

**`irsa`** (3): [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [13.04, Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) · [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md)

**`istio`** (4): [11.04: Service mesh](../11-advanced-production-patterns/04-service-mesh.md) · [11.12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md) · [13.04, Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) · [13.07, Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md)

#### J

**`jobset`** (2): [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md)

#### K

**`k6`** (2): [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md)

**`kafka`** (3): [13.05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) · [13.06: Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md) · [20.07: Running a message pipeline from the consumer side](../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md)

**`karpenter`** (2): [04.04: Configuring the scheduler and testing scale with fake nodes](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) · [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md)

**`kind`** (3): [00.07: Local cluster setup](../00-foundations/07-local-cluster-setup.md) · [03.06: CSI in practice: snapshots, clones, expansion and storage failures](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) · [11.16: Partitions, pauses and fencing: testing a distributed system on kind](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md)

**`kserve`** (2): [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [13.08, Real ML loop: training -> registry -> serving -> drift -> retrain](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)

**`kube-bench`** (2): [05.06: Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md)

**`kube-proxy`** (3): [00.05: Node components](../00-foundations/05-node-components.md) · [02.02: Services](../02-networking/02-services.md) · [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md)

**`kubeadm`** (2): [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md) · [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md)

**`kubelet`** (6) - [00.05 - Node components](../00-foundations/05-node-components.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) · [19.01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md) · [19.02: cgroups v2, CPU throttling and pressure stall information](../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md) · [19.05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md)

**`kubernetes`** (2): [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

**`kueue`** (7): [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) · [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md) · [12.21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) · [12.23: Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue](../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md) · [12.25: Placing and feeding large training jobs: topology-aware gangs and data](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md)

**`kustomize`** (2): [07.02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) · [15.04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md)

**`kv-cache`** (3): [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md)

**`kwok`** (3): [04.04: Configuring the scheduler and testing scale with fake nodes](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) · [04.05: A scheduler plugin in Go, and native gangs](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md) · [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md)

**`kyverno`** (3): [05.07: Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) · [18.02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md) · [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md)

#### L

**`l7`** (2): [02.04: Ingress](../02-networking/04-ingress.md) · [02.05: Gateway API](../02-networking/05-gateway-api.md)

**`latency`** (2): [06.03: 03: Tracing](../06-production-readiness/03-tracing.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md)

**`leader-election`** (2): [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [11.16: Partitions, pauses and fencing: testing a distributed system on kind](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md)

**`lifecycle`** (3): [01.02: Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) · [18.02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

**`llm`** (4): [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) · [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`llm-serving`** (5): [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md)

**`load-testing`** (3): [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md)

#### M

**`mental-model`** (3): [00.01: Why Kubernetes](../00-foundations/01-why-kubernetes.md) · [12.01: Why ML on Kubernetes](../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md) · [13.01, Bookstore 2.0: from toy to platform](../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md)

**`mig`** (3): [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md)

**`ml`** (16): [12.01: Why ML on Kubernetes](../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md) · [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) · [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) · [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) · [12.25: Placing and feeding large training jobs: topology-aware gangs and data](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md) · [13.08, Real ML loop: training -> registry -> serving -> drift -> retrain](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)

**`mlops`** (3): [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [13.08: Real ML loop: training -> registry -> serving -> drift -> retrain](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)

**`multi-cluster`** (4): [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) · [11.06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) · [13.03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md)

**`multi-region`** (4): [13.03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md) · [13.10: Cost: OpenCost per-tenant, per-cluster, per-region](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) · [14.11: Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) · [14.17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md)

**`multi-tenancy`** (12): [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md) · [08.04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) · [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) · [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) · [13.02: Tenancy model and onboarding via Crossplane](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md) · [13.04: Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) · [13.05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) · [13.07: Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) · [13.09: Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) · [13.10: Cost: OpenCost per-tenant, per-cluster, per-region](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) · [13.11: Developer portal: Backstage scaffolder + software catalog + tech docs](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md)

**`multus`** (2): [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md)

#### N

**`nccl`** (2): [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md)

**`network-policy`** (3): [05.10: Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [11.16: Partitions, pauses and fencing: testing a distributed system on kind](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md)

**`networking`** (14) - [02.01 - The networking model](../02-networking/01-networking-model.md) · [02.02 - Services](../02-networking/02-services.md) · [02.03 - DNS and service discovery](../02-networking/03-dns-and-discovery.md) · [02.04 - Ingress](../02-networking/04-ingress.md) · [02.05 - Gateway API](../02-networking/05-gateway-api.md) · [02.06 - Network policies](../02-networking/06-network-policies.md) · [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md) · [02.08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) · [05.00 - The attacker's view](../05-security/00-the-attackers-view.md) · [10.04 - Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) · [11.04 - Service mesh](../11-advanced-production-patterns/04-service-mesh.md) · [13.07 - Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) · [14.08 - VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) · [14.15 - Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md)

**`networkpolicy`** (6): [05.08: Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [08.07: Database recovery with CloudNativePG](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`node-health`** (2): [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md) · [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md)

**`nvidia`** (2): [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md)

#### O

**`observability`** (21): [06.01: Observability: metrics](../06-production-readiness/01-observability-metrics.md) · [06.02: Logging](../06-production-readiness/02-logging.md) · [06.03: Tracing](../06-production-readiness/03-tracing.md) · [06.04: Autoscaling](../06-production-readiness/04-autoscaling.md) · [06.05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) · [06.08: Platform alerting and Prometheus at scale](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) · [07.05: Progressive delivery](../07-delivery/05-progressive-delivery.md) · [08.03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) · [09.01: Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) · [11.03: API Priority and Fairness](../11-advanced-production-patterns/03-api-priority-and-fairness.md) · [11.07: Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) · [11.08: HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) · [11.09: Performance and scalability](../11-advanced-production-patterns/09-performance-and-scalability.md) · [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) · [13.09: Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) · [14.05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) · [15.06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) · [15.08: Feature flags and dark launches](../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md)

**`oci`** (2): [00.02: Containers and images](../00-foundations/02-containers-and-images.md) · [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md)

**`oidc`** (3): [05.06: Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [13.04: Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md)

**`on-call`** (3): [15.10: Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) · [15.11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md) · [15.12: Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md)

**`oom`** (2): [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [19.01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md)

**`opentelemetry`** (4): [06.02: Logging](../06-production-readiness/02-logging.md) · [06.03: Tracing](../06-production-readiness/03-tracing.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) · [13.09: Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md)

**`operators`** (4): [03.05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [11.02: Operator development](../11-advanced-production-patterns/02-operator-development.md) · [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md)

#### P

**`pagination`** (2): [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](../20-services-behind-the-platform/02-writes-that-stay-correct.md) · [20.03: PostgreSQL for the person who writes the queries](../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md)

**`pki`** (2): [11.12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md) · [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md)

**`platform`** (5): [05.09: Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [07.09: CI engines on Kubernetes: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) · [10.08: Self-managed and bare metal](../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) · [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md)

**`platform-engineering`** (31): [07.01: Packaging with Helm](../07-delivery/01-packaging-helm.md) · [07.02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) · [07.03: CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [08.04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) · [08.05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) · [11.01: Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) · [11.02: Operator development](../11-advanced-production-patterns/02-operator-development.md) · [11.03: API Priority and Fairness](../11-advanced-production-patterns/03-api-priority-and-fairness.md) · [11.04: Service mesh](../11-advanced-production-patterns/04-service-mesh.md) · [11.05: Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) · [11.06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) · [11.07: Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) · [11.08: HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) · [11.09: Performance and scalability](../11-advanced-production-patterns/09-performance-and-scalability.md) · [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) · [11.13: A CRD API that lasts: validation, versions and storage migration](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md) · [11.15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) · [12.08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) · [13.01: Bookstore 2.0: from toy to platform](../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md) · [13.02: Tenancy model and onboarding via Crossplane](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md) · [13.11: Developer portal: Backstage scaffolder + software catalog + tech docs](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) · [14.02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) · [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) · [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) · [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) · [14.16: Developer experience for Kubernetes teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) · [14.17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) · [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) · [15.11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md) · [15.12: Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md)

**`pod-security`** (7) - [01.01 - Pods](../01-core-workloads/01-pods.md) · [01.06 - DaemonSets](../01-core-workloads/06-daemonsets.md) · [05.10 - Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [07.09: CI engines on Kubernetes: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) · [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

**`postgresql`** (3): [08.07: 07: Database recovery with CloudNativePG](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) · [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](../20-services-behind-the-platform/02-writes-that-stay-correct.md) · [20.03: PostgreSQL for the person who writes the queries](../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md)

**`postmortem`** (5): [08.03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) · [13.12: Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) · [15.10: Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) · [15.12: Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md) · [18.02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md)

**`pr-workflow`** (3): [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) · [15.04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md) · [15.12: Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md)

**`preemption`** (2): [04.03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md)

**`profiling`** (2): [06.03: 03: Tracing](../06-production-readiness/03-tracing.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md)

**`progressive-delivery`** (2): [01.08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md) · [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md)

**`projected-volumes`** (2): [03.01: ConfigMaps](../03-config-and-storage/01-configmaps.md) · [03.03: Volumes](../03-config-and-storage/03-volumes.md)

**`prometheus`** (7): [06.01: Observability: metrics](../06-production-readiness/01-observability-metrics.md) · [06.07: SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) · [06.08: Platform alerting and Prometheus at scale](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) · [13.09: Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) · [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md)

**`promtool`** (2): [06.07: SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md)

**`psa-restricted`** (3): [05.02: Pod security](../05-security/02-pod-security.md) · [11.01: Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) · [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md)

**`python`** (3): [08.08: Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) · [20.05: Make it faster and prove it](../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md) · [20.06: Changing and reviewing code you did not write](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md)

#### R

**`rate-limiting`** (3): [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [13.07: Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md)

**`rbac`** (11) - [03.01 - ConfigMaps](../03-config-and-storage/01-configmaps.md) · [03.02 - Secrets](../03-config-and-storage/02-secrets.md) · [03.05 - Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [05.00 - The attacker's view](../05-security/00-the-attackers-view.md) · [05.01 - Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) · [05.10 - Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) · [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [08.08: Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) · [10.13 - An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [19.02: cgroups v2, CPU throttling and pressure stall information](../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md)

**`reliability`** (2): [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md) · [20.07: Running a message pipeline from the consumer side](../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md)

**`remediation`** (2): [11.19: A node repair controller](../11-advanced-production-patterns/19-a-node-repair-controller.md) · [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md)

**`restore`** (2): [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)

**`rollback`** (2): [01.04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) · [15.07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md)

**`rolling-update`** (2): [01.04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) · [01.08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md)

**`rollout`** (3): [06.05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) · [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`runtimeclass`** (2): [05.05: Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](../05-security/05-kernel-isolation.md) · [19.01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md)

#### S

**`scheduler`** (4): [00.04: Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) · [04.01: The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) · [04.04: Configuring the scheduler and testing scale with fake nodes](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) · [04.05: A scheduler plugin in Go, and native gangs](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md)

**`scheduling`** (6): [04.01: The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) · [04.02: Affinity, taints, and topology](../04-scheduling/02-affinity-taints-topology.md) · [04.03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) · [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) · [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md)

**`scp`** (2): [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.10: Cloud foundations under the cluster: accounts, access, addresses and private paths](../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md)

**`secrets`** (6) - [03.02 - Secrets](../03-config-and-storage/02-secrets.md) · [05.04 - Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) · [10.13 - An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [11.11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md) · [18.10: Secrets practice: the developer side and leak response](../18-devsecops-practice/10-secrets-practice-and-leak-response.md) · [19.06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)

**`secrets-rotation`** (3) - [05.04 - Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) · [11.05 - Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) · [15.05 - Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md)

**`security`** (68) - [00.08 - Security foundations](../00-foundations/08-security-foundations.md) · [01.01 - Pods](../01-core-workloads/01-pods.md) · [01.07 - Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) · [02.06 - Network policies](../02-networking/06-network-policies.md) · [02.08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) · [03.02 - Secrets](../03-config-and-storage/02-secrets.md) · [04.04: Configuring the scheduler and testing scale with fake nodes](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) · [04.05: A scheduler plugin in Go, and native gangs](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md) · [05.00 - The attacker's view](../05-security/00-the-attackers-view.md) · [05.01 - Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) · [05.02 - Pod security](../05-security/02-pod-security.md) · [05.03 - Supply chain security](../05-security/03-supply-chain.md) · [05.04 - Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) · [05.05 - Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](../05-security/05-kernel-isolation.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [05.07 - Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) · [05.08 - Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [05.09 - Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [05.10 - Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) · [06.02 - Logging](../06-production-readiness/02-logging.md) · [06.03 - Tracing](../06-production-readiness/03-tracing.md) · [07.03 - CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [07.04 - GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) · [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md) · [08.04 - Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) · [09.01 - Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) · [10.03 - Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.13 - An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [11.01 - Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) · [11.04 - Service mesh](../11-advanced-production-patterns/04-service-mesh.md) · [11.05 - Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) · [11.11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md) · [11.12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md) · [12.06 - Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) · [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) · [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) · [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) · [12.22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) · [12.27 - A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md) · [13.04 - Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) · [13.06 - Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md) · [13.07 - Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) · [14.05 - Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) · [14.12 - Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) · [14.13 - Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) · [15.03 - Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) · [15.05 - Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) · [15.09 - Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) · [18.04: Vulnerability management at scale](../18-devsecops-practice/04-vulnerability-management-at-scale.md) · [18.05: Dependency attacks and update automation](../18-devsecops-practice/05-dependency-attacks-and-update-automation.md) · [18.06: Application security for platform engineers](../18-devsecops-practice/06-application-security-for-platform-engineers.md) · [18.07: API security and DAST beyond the baseline](../18-devsecops-practice/07-api-security-and-dast.md) · [18.08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md) · [18.12: Detection engineering and response drills](../18-devsecops-practice/12-detection-engineering-and-response-drills.md) · [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md) · [20.02: Writes that stay correct: API contracts, idempotency keys, isolation and lost updates](../20-services-behind-the-platform/02-writes-that-stay-correct.md) · [20.04: A streaming service with gRPC and client certificates](../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md) · [20.06: Changing and reviewing code you did not write](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md)

**`server-side-apply`** (3): [08.08: Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) · [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md)

**`services`** (2): [02.02: Services](../02-networking/02-services.md) · [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md)

**`slo`** (8): [06.01: Observability: metrics](../06-production-readiness/01-observability-metrics.md) · [06.05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) · [06.07: SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) · [11.07: Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) · [11.09: Performance and scalability](../11-advanced-production-patterns/09-performance-and-scalability.md) · [13.09: Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) · [13.12: Day-2: runbook + on-call playbook + DR drill + chaos game-day](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) · [15.06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md)

**`sops`** (2): [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md) · [11.11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md)

**`spiffe`** (2): [11.12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md) · [20.04: A streaming service with gRPC and client certificates](../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md)

**`ssdf`** (2): [18.03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md) · [18.11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md)

**`stateful`** (8): [01.05: StatefulSets](../01-core-workloads/05-statefulsets.md) · [03.05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [08.02: Backup and disaster recovery](../08-day-2-operations/02-backup-and-dr.md) · [08.05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) · [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) · [13.05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) · [13.06: Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md)

**`storage`** (7): [03.03: Volumes](../03-config-and-storage/03-volumes.md) · [03.04: Persistent storage](../03-config-and-storage/04-persistent-storage.md) · [03.05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) · [03.06: CSI in practice: snapshots, clones, expansion and storage failures](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) · [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) · [14.04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) · [14.14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md)

**`streaming`** (3): [02.08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) · [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) · [20.04: A streaming service with gRPC and client certificates](../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md)

**`stride`** (2): [00.08: Security foundations](../00-foundations/08-security-foundations.md) · [18.01: Threat modelling as a method](../18-devsecops-practice/01-threat-modelling-as-a-method.md)

**`supply-chain`** (10) - [05.03 - Supply chain security](../05-security/03-supply-chain.md) · [05.06 - Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) · [07.03 - CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) · [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) · [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) · [14.12 - Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) · [15.02 - Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) · [15.03 - Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) · [18.05: Dependency attacks and update automation](../18-devsecops-practice/05-dependency-attacks-and-update-automation.md) · [20.06: Changing and reviewing code you did not write](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md)

#### T

**`tcpdump`** (2): [02.07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md) · [19.03: The Pod start path, the container runtime and node debugging](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md)

**`terraform`** (10): [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.09: Terraform modules, the alternatives and node images, offline](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) · [10.13: An infrastructure repository run by a team](../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md) · [14.01: Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) · [14.02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) · [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) · [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) · [18.09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md)

**`terraform-test`** (3): [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md) · [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md)

**`testing`** (3): [10.09: Terraform modules, the alternatives and node images, offline](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md) · [11.14: Controller engineering: correctness, testing and client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) · [20.01: A Go service that survives production](../20-services-behind-the-platform/01-a-go-service-that-survives-production.md)

**`threat-model`** (2): [00.08: Security foundations](../00-foundations/08-security-foundations.md) · [18.01: Threat modelling as a method](../18-devsecops-practice/01-threat-modelling-as-a-method.md)

**`training`** (3): [12.21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) · [12.24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) · [12.25: Placing and feeding large training jobs: topology-aware gangs and data](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md)

**`trivy`** (3): [05.08: Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) · [10.07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md)

**`troubleshooting`** (3): [04.01: The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) · [08.03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) · [19.05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md)

#### U

**`upgrades`** (3): [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) · [19.07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md) · [19.08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md)

#### V

**`validating-admission-policy`** (2): [05.07: Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) · [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md)

**`vault`** (3): [11.05: Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) · [11.11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md) · [15.05: Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md)

**`velero`** (4): [08.02: Backup and disaster recovery](../08-day-2-operations/02-backup-and-dr.md) · [08.06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [14.14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) · [15.07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md)

**`vllm`** (4): [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) · [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) · [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) · [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md)

**`vulnerability-management`** (2): [05.09: Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) · [18.04: Vulnerability management at scale](../18-devsecops-practice/04-vulnerability-management-at-scale.md)

---


#### W

**`workload-identity`** (2): [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) · [11.12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md)

## Section 4: Topic-driven reading paths

Each path below is an ordered chapter list focused on one goal. The "why"
column is the load-bearing reason for that chapter's place in the path; if you
already know that material, skim and move on. The estimated time assumes a
working developer with general programming experience reading carefully and
trying the examples, not just reading prose.

These paths overlap. A chapter that appears in three different paths gets a
different reason in each. Read what's relevant to the path you're on.

### Path 1: Zero to Kubernetes (5-day intensive, ~25 hours)

The minimum coherent path that gets a working developer to "I can deploy and
operate a real app on Kubernetes." Covers Parts 00-04 only; deliberately
defers security depth, delivery, and day-2.

| # | Chapter | Why here |
|---|---|---|
| 1 | [00.01: Why Kubernetes](../00-foundations/01-why-kubernetes.md) | The problem K8s solves; declarative vs imperative |
| 2 | [00.02: Containers and images](../00-foundations/02-containers-and-images.md) | The unit underneath everything |
| 3 | [00.03: Architecture overview](../00-foundations/03-architecture-overview.md) | The components you'll be talking to |
| 4 | [00.06: The declarative API model](../00-foundations/06-declarative-api-model.md) | Spec/status; the one mental model |
| 5 | [00.07: Local cluster setup](../00-foundations/07-local-cluster-setup.md) | kind cluster + kubectl basics |
| 6 | [00.08 Security foundations](../00-foundations/08-security-foundations.md) | The threats the baseline answers, and why every manifest carries it |
| 7 | [01.01 - Pods](../01-core-workloads/01-pods.md) | The unit you actually run |
| 8 | [01.02 - Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) | Probes - without them, nothing is production-real |
| 9 | [01.03 - Resources and QoS](../01-core-workloads/03-resources-and-qos.md) | Requests/limits keep noisy neighbors off you |
| 10 | [01.04 - ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) | Self-healing + rolling updates + rollback |
| 11 | [01.07 - Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) | Batch and scheduled work |
| 12 | [02.01 - The networking model](../02-networking/01-networking-model.md) | IP-per-pod and where it comes from |
| 13 | [02.02 - Services](../02-networking/02-services.md) | Stable in-cluster endpoints |
| 14 | [02.03 - DNS and service discovery](../02-networking/03-dns-and-discovery.md) | How service names actually resolve |
| 15 | [02.04 - Ingress](../02-networking/04-ingress.md) | Reach the app from outside |
| 16 | [03.01 - ConfigMaps](../03-config-and-storage/01-configmaps.md) | Externalize configuration |
| 17 | [03.02 - Secrets](../03-config-and-storage/02-secrets.md) | Externalize credentials (with caveats) |
| 18 | [03.03 - Volumes](../03-config-and-storage/03-volumes.md) | Ephemeral data, downward API |
| 19 | [03.04 - Persistent storage](../03-config-and-storage/04-persistent-storage.md) | PV/PVC/StorageClass - surviving pod death |
| 20 | [04.01 - The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) | Why your pod landed where it did |

**You'll be ready to:** deploy a multi-pod web app with persistent storage, expose it over HTTPS, and reason about why it's healthy or broken.

### Path 2: GitOps end-to-end (~18 hours)

How code reaches production via Git. Covers packaging, the build side (image
builds and CI engines), the GitOps loop, Flux as the second engine, previews
and fleet upgrade waves, multi-environment promotion, progressive delivery, and
the cloud-bootstrap variant.

| # | Chapter | Why here |
|---|---|---|
| 1 | [07.01: Packaging with Helm](../07-delivery/01-packaging-helm.md) | Templated charts, the most common packaging |
| 2 | [07.02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) | Overlay-based packaging; pairs naturally with GitOps |
| 3 | [07.03: CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) | The build/test/push side of the pipeline |
| 4 | [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) | The build side of the pipeline with no Docker daemon: rootless builders, the registry cache and digests that survive a mirror
| 5 | [07.09: CI engines on Kubernetes: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) | The same pipeline in two other engines, with agents as Pods held by the namespace and the ServiceAccount
| 6 | [07.04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) | Argo CD pulls from Git, reconciles against cluster |
| 7 | [07.05: Progressive delivery](../07-delivery/05-progressive-delivery.md) | Argo Rollouts: canary, blue-green, analysis |
| 8 | [07.06: Flux in practice](../07-delivery/06-flux-in-practice.md) | The second pull engine: signed OCI artifacts, a HelmRelease that rolls back, tenant lockdown |
| 9 | [07.07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) | One ApplicationSet gives each pull request a fenced preview, then rolls a change through waves (the second part uses 11.06's cluster registration) |
| 10 | [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) | The chicken-and-egg of bootstrapping Argo itself |
| 11 | [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) | Where the GitOps loop fits in the daily PR cycle |
| 12 | [15.04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md) | Promoting one artifact across dev/staging/prod |
| 13 | [15.06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) | Production-grade canaries with SLO-driven analysis |
| 14 | [15.07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md) | When the canary fails: undo via Git |
| 15 | [13.11: Backstage developer portal](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) | Self-service GitOps for an internal team |

**You'll be ready to:** wire an app from `git push` to production with progressive rollout, automatic SLO-based rollback, and zero kubectl on the human side.

### Path 3: Cost optimization (~10 hours)

Where money leaks in a Kubernetes platform and how to plug each leak. Reading
roughly cheapest-fix-first to hardest-fix-last.

| # | Chapter | Why here |
|---|---|---|
| 1 | [06.06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) | The model: requests vs usage vs allocatable |
| 2 | [06.04: Autoscaling](../06-production-readiness/04-autoscaling.md) | HPA/VPA: right-sizing pods, not nodes |
| 3 | [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) | Karpenter vs cluster-autoscaler, spot, multi-cloud |
| 4 | [14.05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) | The observability bill is bigger than you think |
| 5 | [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) | ResourceQuotas, budget alerts, policy |
| 6 | [14.08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) | NAT and cross-AZ are silent line items |
| 7 | [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) | 20-40% off node bill, with caveats |
| 8 | [14.11: Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) | Multi-region doubles much of the bill; here's how |
| 9 | [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) | GPU bin-packing, MIG, time-slicing |
| 10 | [12.08: ML platform, cost, and MLOps](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) | ML-specific cost lever: training vs serving |
| 11 | [13.10: OpenCost per-tenant FinOps](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) | The chargeback / showback story |

**You'll be ready to:** know where every dollar in your K8s bill goes and have the levers to push at least three of them.

### Path 4 - Security top-to-bottom (estimate pending)

From the attacker's first foothold to a cluster that detects and contains
it. Part 05 carries the path; the last rows show where each control runs in
production.

| # | Chapter | Why here |
|---|---|---|
| 1 | [00.08 Security foundations](../00-foundations/08-security-foundations.md) | The bookstore threat model, STRIDE, and the trust boundaries to defend |
| 2 | [05.00 The attacker's view](../05-security/00-the-attackers-view.md) | Recon from a compromised Pod and from the network |
| 3 | [05.01 Authentication, authorization, RBAC](../05-security/01-authn-authz-rbac.md) | Who can do what, and the escalation paths that break least privilege |
| 4 | [05.02 Pod security](../05-security/02-pod-security.md) | Restricted Pod Security Admission, container escape, user namespaces |
| 5 | [05.03 Supply chain security](../05-security/03-supply-chain.md) | Pinned images, SBOMs, static analysis of manifests |
| 6 | [05.04 Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) | Encryption at rest, KMS, and why files beat environment variables |
| 7 | [02.06 Network policies](../02-networking/06-network-policies.md) | Default-deny, egress control, and the metadata endpoint |
| 8 | [05.05 Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](../05-security/05-kernel-isolation.md) | What a container may ask the kernel to do, and sandboxed runtimes |
| 9 | [05.06 Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) | kube-bench, CIS checks, binary verification, upgrades |
| 10 | [05.07 Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) | ValidatingAdmissionPolicy first, then Kyverno and Gatekeeper |
| 11 | [05.08 Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) | Falco and Tetragon, then responding to a compromised workload |
| 12 | [05.09 Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) | Vulnerability management, exceptions with an expiry, control mapping |
| 13 | [05.10 Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) | Attack, harden, re-attack, and keep the evidence |
| 14 | [11.01 Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) | The production webhook that enforces what 05.07 teaches |
| 15 | [11.04 Service mesh](../11-advanced-production-patterns/04-service-mesh.md) | Service-to-service mTLS and workload identity |
| 16 | [13.04 Real auth: Keycloak + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) | End-user OIDC and workload identity together |
| 17 | [14.12 Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) | Cosign signing and a verification webhook |
| 18 | [14.13 Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) | Falco and eBPF runtime detection on EKS |
| 19 | [15.05 Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) | Rotation as a day-2 routine |

**You'll be ready to:** explain how identity, pod isolation, supply chain, kernel confinement, admission policy and detection compose, and show each control working on a lab cluster.

### Path 5: Machine learning on Kubernetes (~53 hours)

The full ML-on-K8s arc. Read in order; later chapters assume the earlier ones.

| # | Chapter | Why here |
|---|---|---|
| 1 | [12.01: Why ML on Kubernetes](../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md) | The case (and the limits) of K8s for ML |
| 2 | [04.02: Affinity, taints, and topology](../04-scheduling/02-affinity-taints-topology.md) | Required for GPU scheduling |
| 3 | [12.02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) | Device plugin, MIG, time-slicing |
| 4 | [12.03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) | Kueue, JobSet, why default scheduler doesn't fit ML |
| 5 | [12.04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) | Training-operator, PyTorch/TF jobs |
| 6 | [12.05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) | JupyterHub, idle-shutdown, multi-tenancy |
| 7 | [12.06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) | KServe, auto-scaling for inference |
| 8 | [12.07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) | Argo Workflows, Kubeflow Pipelines |
| 9 | [12.08: ML platform, cost, and MLOps](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) | The full MLOps loop on K8s |
| 10 | [12.09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) | Scan, sign and verify a model; a gateway and egress control around vLLM |
| 11 | [12.10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) | Sandbox, egress and audit records around an agent that acts on text |
| 12 | [12.11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) | Device plugin versus DRA, and what a node driver is trusted to do |
| 13 | [12.12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) | Catch a GPU fault, take the node out of scheduling, add a second NIC |
| 14 | [12.13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) | vLLM slots, cache and `/metrics`; load tests that do not lie |
| 15 | [12.14: Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) | Scale on the queue, not CPU; time each phase of a cold start |
| 16 | [12.15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) | Queue- and cache-aware picker; one model across several Pods |
| 17 | [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) | Lend and reclaim quota across teams; send a Job to a second cluster |
| 18 | [12.17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) | What fits, which split runs on your cards, which memory failed |
| 19 | [12.18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) | Gated rollouts, LoRA adapters and per-tenant token budgets at the gateway |
| 20 | [12.19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) | From knee, SLO and forecast to replicas, GPUs, nodes and a bill |
| 21 | [12.20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md) | A gate a new or repaired GPU node must pass before it takes work |
| 22 | [12.21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) | JobSet restarts, a checkpoint that commits by rename, the Young and Daly interval, and training goodput
| 23 | [12.22: Collectives, parallelism and the GPU fabric](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) | The all-reduce arithmetic, what each parallelism shards and sends, MFU, and the Pod that asks for an RDMA device
| 24 | [12.23: Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue](../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md) | Ray inside a Kueue quota, a preempted RayJob, and a Serve application that survives a head kill
| 25 | [12.24: Observing training and GPU efficiency](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) | Step time per rank tells a slow node, a slow network, a starved loader and a hang apart; alert on idle GPUs
| 26 | [12.25: Placing and feeding large training jobs](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md) | Topology-aware gangs in Kueue, and a data path that keeps the GPUs fed
| 27 | [12.26: An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) | The gateway between tenants and model servers: streams, clocks, fairness, budgets |
| 28 | [12.27: A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md) | A quality gate and a traffic gate around one model release, in a controller that can be killed after any write |
| 29 | [14.09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) | Cost lever specific to large inference fleets |
| 30 | [13.08: Real ML loop on bookstore-v2](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md) | The end-to-end capstone: train→registry→serve→drift→retrain |

**You'll be ready to:** stand up a Kubeflow-style ML platform on K8s (train,
serve, monitor drift, and re-train) and explain to a finance team where the
money goes. You'll also be able to secure and run an LLM inference service
(engine metrics, autoscaling, routing, gated rollouts, token budgets), plan
its fleet, bring a GPU node into service and say what a gateway in front of
a model must get right. You'll also be able to keep a
training run alive through failures, read its step time and idle GPUs, and
place its gangs by topology.

### Path 6: Day-2 operations (~16 hours)

What an SRE or on-call engineer does once the platform is built. Reading is
chronological: from "cluster exists" through "it caught fire at 3am."

| # | Chapter | Why here |
|---|---|---|
| 1 | [08.01: Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) | Cluster upgrades, drain, node lifecycle |
| 2 | [08.02: Backup and DR](../08-day-2-operations/02-backup-and-dr.md) | Velero, restore drills, RPO/RTO |
| 3 | [08.03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) | The structured debugging approach |
| 4 | [08.04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) | Quota, isolation, the noisy-neighbor problem |
| 5 | [08.05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) | Operating *operators*, not just writing them |
| 6 | [08.08: Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) | The scripts you write for yourself on call: a dry run, a retry that respects rate limits, a Role with two verbs
| 7 | [11.07: Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) | Practiced failure beats unpracticed |
| 8 | [11.16: Partitions, pauses and fencing](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md) | Cut a quorum member off, pause a lease holder, and fence the stale write
| 9 | [13.12: Day-2 runbook + on-call + DR drill](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) | The bookstore-v2 runbook (concrete worked example) |
| 10 | [14.14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) | Cloud-specific Velero (S3 + EBS snapshots) |
| 11 | [14.17: Cross-region DR + 90-day runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) | The big-picture DR + production-readiness checklist |
| 12 | [15.09: Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) | When normal GitOps is too slow |
| 13 | [15.10: Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) | PagerDuty, severity, the IC role |
| 14 | [15.11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md) | The non-incident steady-state |
| 15 | [15.12: Capstone: the first 90 days](../15-day-to-day-production-ops/12-capstone-first-90-days.md) | The 90-day plan to inherit a running platform |

08.08 lists [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
for the hash-pinned client install and the Go 409 retry. 11.16 builds on 11.14
and on [11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md),
the three-member etcd and its quorum. This path lists neither, so read the
11.14 section for 08.08 and read 11.08 and 11.14 before 11.16.

**You'll be ready to:** be on-call for a production K8s platform, run a DR drill quarterly, and write postmortems that nobody hates.

### Path 7: Cloud (AWS) specifically (~22 hours)

The full EKS-and-AWS arc. Part 14 is AWS-specific top to bottom. Rows 21 and
22 (10.11 GKE, 10.12 AKS) are optional and not AWS.

10.09 lists [10.07](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md)
Parts 2 and 3 for tflint and the mock provider. This path does not list 10.07,
so read those two parts before 10.09.

| # | Chapter | Why here |
|---|---|---|
| 1 | [10.01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) | What "managed" actually means; cross-cloud baseline |
| 2 | [10.02: Provisioning and infrastructure-as-code](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) | Provider CLIs vs Terraform vs Cluster API trade-offs; remote state; node-group upgrades; teardown; state split, module pins and plan cost at scale |
| 3 | [10.09: Terraform modules, the alternatives and node images, offline](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md) | Publish and test a module with no cloud account; the same tests under OpenTofu, and the same bucket and role in AWS CDK and Pulumi; the node image under it
| 4 | [10.03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) | IRSA / Workload Identity / AAD-pod-identity |
| 5 | [10.04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) | NLB vs ALB; VPC-CNI; Cilium on cloud |
| 6 | [10.05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) | EBS vs EFS vs S3 + CSI drivers |
| 7 | [10.06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) | Karpenter on EKS specifically |
| 8 | [14.01: Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) | The state-management story for IaC at scale |
| 9 | [14.02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) | EKS upgrade choreography (control plane + nodes) |
| 10 | [14.03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) | The matrix of EKS add-ons and how to version them |
| 11 | [14.04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) | Per-AZ EBS gotchas, gp3 sizing |
| 12 | [14.07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) | Atlantis-style TF + drift alerts |
| 13 | [14.08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) | NAT is expensive; private endpoints aren't free |
| 14 | [14.10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) | Argo bootstrap pattern |
| 15 | [14.11: Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) | What multi-region actually costs and breaks |
| 16 | [14.13: Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) | Falco + GuardDuty + the runtime story |
| 17 | [14.15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) | Cilium chaining or replacing VPC-CNI |
| 18 | [14.16: Developer experience for K8s teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) | What "good DX" on EKS looks like |
| 19 | [14.17: Cross-region DR + 90-day runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) | The full AWS production-readiness checklist |
| 20 | [10.10: Cloud foundations under the cluster](../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md) | The account layout, cross-account roles, address plans and private paths that sit under the clusters; builds on 14.17's account baseline
| 21 | [10.11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md) | Optional, for a second cloud: Autopilot, release channels and Gateway on GKE, mapped from EKS
| 22 | [10.12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) | Optional, for a second cloud: Azure CNI Overlay, Entra ID with Azure RBAC and node pools on AKS, mapped from EKS

**You'll be ready to:** run a multi-region EKS platform end-to-end (Terraform → cluster → workloads → cost guardrails → DR) and explain every AWS line item on the bill.

### Path 8: Platform engineering for an internal team (~21 hours)

What "the platform team" actually builds for application teams. The
golden-path / IDP story.

| # | Chapter | Why here |
|---|---|---|
| 1 | [08.04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) | The isolation primitive your platform leans on |
| 2 | [11.01: Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) | Policy is how you make defaults stick |
| 3 | [11.02: Operator development](../11-advanced-production-patterns/02-operator-development.md) | When CRDs beat YAML templates |
| 4 | [11.13: A CRD API that lasts](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md) | Validate, version and migrate the API your platform's users depend on |
| 5 | [11.14: Controller engineering and testing](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) | Keep the controller behind that API correct, tested and upgradable |
| 6 | [11.10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) | The framing chapter for the platform API chapters that follow: golden paths, paved roads |
| 7 | [11.15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) | One request that expands to seven objects, built as a Crossplane composition and as a kro graph (its LocalQueue comes from 12.16) |
| 8 | [11.17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) | When the platform API fronts a cloud resource: the ID in status first, an idempotency key, adoption and drift
| 9 | [11.18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) | When the platform runs a database for teams: one safe membership step at a time
| 10 | [13.02: Tenancy and Crossplane onboarding](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md) | Self-service tenant provisioning via Crossplane |
| 11 | [10.09: Terraform modules, the alternatives and node images, offline](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md) | A module other teams consume: versioned by tag, tested without a cloud, and what a consumer sees when an output changes
| 12 | [13.11: Backstage developer portal](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) | The UI on top of the platform |
| 13 | [14.06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) | Quotas and budget alerts are platform features |
| 14 | [14.16: Developer experience for K8s teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) | What "good DX" looks like; Skaffold/Tilt/Telepresence |
| 15 | [07.08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) | The build service a platform offers: in-cluster builders, each in a namespace at the Pod Security level it needs
| 16 | [07.09: CI engines on Kubernetes: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) | The CI engine as a workload to run: agents as Pods, and the controller as a target
| 17 | [15.01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) | The user-visible interface of the platform |
| 18 | [15.12: Capstone: the first 90 days](../15-day-to-day-production-ops/12-capstone-first-90-days.md) | What "platform success" looks like 90 days in |

10.09 lists 10.07 Parts 2 and 3 for tflint and the mock provider, and
[10.02](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) for
module layout and state. This path lists neither, so read them before 10.09.
11.18 lists [11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md)
for quorum, learners and the member commands by hand, so read 11.08 before
11.18. 11.17 lists [08.05](../08-day-2-operations/05-operators-and-crds.md)
for finalizers and deletion, so read 08.05 before 11.17.

**You'll be ready to:** define a golden path for an internal application team (onboarding, paved-road deploy, observability defaults, cost visibility) and ship it as a product, not a side-project.

---

## Section 5: How to extend this appendix

This appendix is currently **maintained by hand**, but the heavy lifting (the
tag index in Section 3) is mechanical. The intent is to migrate Section 3 to a
small generator script in a future phase.

### Adding a tag to a new chapter

Each chapter file has an HTML comment block near the top with structured
metadata, including a `tags:` line. The pattern is:

```markdown
# 14.18 — Some new chapter title

<!-- chapter: 14.18 -->
<!-- part: 14-eks-in-production-a-to-z -->
<!-- tags: cloud, eks, day-2, your-new-tag -->
<!-- estimated_reading_minutes: 45 -->
<!-- prerequisites: 14.10, 14.17 -->
```

Rules:

- One `tags:` comment per chapter.
- Tags are comma-separated, lowercase, hyphen-not-underscore (`secrets-rotation`, not `secrets_rotation`).
- Prefer reusing an existing tag from the list in Section 3 to keep the index dense. A new singleton tag is acceptable for genuinely novel material, but if a broader tag would also apply, add both.
- Tags are *descriptive*, not aspirational; a chapter with one paragraph on Argo CD should not be tagged `argo-cd`.

### Regenerating the tag index (manual recipe)

Until a generator script exists, the tag index in Section 3 is regenerated by:

1. Walk every `full-guide/**/*.md` file.
2. Extract the `<!-- tags: ... -->` comment.
3. Build a `tag -> [chapter, chapter, ...]` map.
4. For each tag with **≥ 2 chapters**, emit a bullet line in the
   `**\`tag\`** (N): [PP.CC: Title]` + `(<chapter-path>) · ...` format.
5. Group bullets by first letter; sort within each group alphabetically.

A 30-line Python script can do this. When CI gates the appendix (a future
phase), the script would run pre-merge and fail the build on stale content.

### Adding a new reading path

A path in Section 4 has four parts:

1. **Name**: `### Path N: <one-line goal>`
2. **Intro**: 1-2 sentences setting the audience and scoping decision.
3. **Ordered chapter table**: `| # | Chapter | Why here |` with a one-line
   reason per chapter (load-bearing reason, not "because it exists").
4. **Outcome line**: exactly one sentence beginning "You'll be ready to:".

Keep paths *opinionated*. A path that lists 50 chapters with no scoping
decisions has no value over the table of contents.

### Updating the concept map

The Mermaid diagram in Section 2 should be edited when:

- A new Part adds genuinely new concepts (not just chapter-level additions).
- An edge becomes wrong (a chapter is rewritten and a "builds on" relationship reverses).
- The map grows past ~50 nodes, at which point split into per-Part submaps.

Do **not** try to make the map exhaustive. The diagram earns its place by
being legible; cross-references that aren't load-bearing belong in chapter
text, not in the map.
