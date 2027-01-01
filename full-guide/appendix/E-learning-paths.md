# Appendix E: Learning paths

> Ordered ways through **this guide**. Every link is a real chapter in this
> repository; the guide is standalone, so these map *its* chapters; they do not
> assume any other notes. Four paths: a one-week **Fast track**, the full
> **Zero-to-production** arc, a **Platform/SRE/ops** track, and a track for
> **Go services, controllers and an LLM platform**. The security route is
> Appendix F, Path 4. Each path lists ordered chapter links, a one-line "why
> this order", and what it honestly **skips**. The first three end at the same
> finish line: the
> [end-to-end Bookstore](../09-end-to-end-bookstore/01-bookstore-end-to-end.md)
> (the right finish for Parts 00 - 09; readers continuing into the
> **production-reality** material then cross into the
> [Bookstore Platform v2 grand capstone](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)
> after Parts 10 - 12).

These are the short paths. For the long, ordered route through every chapter,
with checkpoints, hours and a troubleshooting gauntlet, read
[Appendix G: the mastery path](G-mastery-path.md).

Reference material: no nine-section anatomy. Keep [Appendix A:
cheatsheet](A-kubectl-cheatsheet.md) and [Appendix B: glossary](B-glossary.md)
open while you work through any path.

---

<a id="path-1"></a>

## Path 1, Fast track (~1 week): deploy & operate an app

The minimum coherent path to *deploy a real app and keep it running*. It
deliberately skips internals depth, scheduling theory, the full security/
delivery arc, and day-2: you can deploy and debug, not yet harden or
GitOps-deliver. It is <!-- size:first-app -->14 chapters, about 20 hours<!-- /size -->
([how they are counted](../how-to-use.md#how-the-hours-are-counted)).

| # | Chapter | Why here |
|---|---|---|
| 1 | [00.01 Why Kubernetes](../00-foundations/01-why-kubernetes.md) | The problem it solves; declarative vs imperative |
| 2 | [00.03 Architecture overview](../00-foundations/03-architecture-overview.md) | The parts you'll talk to (skip 04/05 deep dives for now) |
| 3 | [00.06 The declarative API model](../00-foundations/06-declarative-api-model.md) | The one mental model everything else is a variation of |
| 4 | [00.07 Local cluster setup](../00-foundations/07-local-cluster-setup.md) | A real local cluster + the everyday `kubectl` verbs |
| 5 | [01.01 Pods](../01-core-workloads/01-pods.md) | The unit you actually run |
| 6 | [01.02 Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) | Probes: without these nothing is production-real |
| 7 | [01.04 ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) | Self-healing, rolling updates, rollback |
| 8 | [02.02 Services](../02-networking/02-services.md) | Stable in-cluster endpoints |
| 9 | [02.04 Ingress](../02-networking/04-ingress.md) | Reach the app from outside |
| 10 | [03.01 ConfigMaps](../03-config-and-storage/01-configmaps.md) | Externalize config |
| 11 | [03.02 Secrets](../03-config-and-storage/02-secrets.md) | Credentials (and why base64 ≠ encryption) |
| 12 | [03.04 Persistent storage](../03-config-and-storage/04-persistent-storage.md) | The app's database needs durable storage |
| 13 | [08.03 Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) | When it breaks: the method + `kubectl debug` |
| 14 | [09.01 Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) | Stand the whole thing up (skim the GitOps/DR sections) |

**Why this order:** model → real cluster → run a workload → expose it →
configure it → persist data → debug it → see it whole. **Skips (be honest):**
control-plane/node internals, StatefulSets/DaemonSets/Jobs depth, scheduling,
the full security hardening, observability/autoscaling, Helm/Kustomize/GitOps,
and most of day-2 (troubleshooting is included; cluster
upgrades/backup-DR/multi-tenancy/operators are skipped). Do the full arc
(Path 2) before running anything you care about in production.

---

<a id="path-2"></a>

## Path 2: Zero-to-production (the full arc)

Parts 00→09 in order. This is how the guide is meant to be read: the Bookstore
manifests are cumulative, each chapter adds one field/primitive to the *same*
app. Nothing is skipped. The hours add up the times that the chapters give;
reading every line and running every lab takes longer
([how they are counted](../how-to-use.md#how-the-hours-are-counted)).

| Part | Chapters | Hours | Why this order |
|---|---|---|---|
| **00 Foundations** | [01](../00-foundations/01-why-kubernetes.md) · [02](../00-foundations/02-containers-and-images.md) · [03](../00-foundations/03-architecture-overview.md) · [04](../00-foundations/04-control-plane-deep-dive.md) · [05](../00-foundations/05-node-components.md) · [06](../00-foundations/06-declarative-api-model.md) · [07](../00-foundations/07-local-cluster-setup.md) · [08](../00-foundations/08-security-foundations.md) | <!-- size:part-00 -->5<!-- /size --> | Containers → architecture → internals → the declarative model → a real cluster, before any workload |
| **01 Core Workloads** | [01](../01-core-workloads/01-pods.md) · [02](../01-core-workloads/02-health-and-lifecycle.md) · [03](../01-core-workloads/03-resources-and-qos.md) · [04](../01-core-workloads/04-replicasets-and-deployments.md) · [05](../01-core-workloads/05-statefulsets.md) · [06](../01-core-workloads/06-daemonsets.md) · [07](../01-core-workloads/07-jobs-and-cronjobs.md) · [08](../01-core-workloads/08-deployment-strategies.md) | <!-- size:part-01 -->8<!-- /size --> | Pod → health → resources → controllers; stateful/daemon/batch; how to roll changes |
| **02 Networking** | [01](../02-networking/01-networking-model.md) · [02](../02-networking/02-services.md) · [03](../02-networking/03-dns-and-discovery.md) · [04](../02-networking/04-ingress.md) · [05](../02-networking/05-gateway-api.md) · [06](../02-networking/06-network-policies.md) · [07](../02-networking/07-service-data-path.md) · [08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) | <!-- size:part-02 -->8<!-- /size --> | Model → Services → DNS → edge (Ingress/Gateway) → segmentation → the Service data path → gRPC and streams at the gateway |
| **03 Config & Storage** | [01](../03-config-and-storage/01-configmaps.md) · [02](../03-config-and-storage/02-secrets.md) · [03](../03-config-and-storage/03-volumes.md) · [04](../03-config-and-storage/04-persistent-storage.md) · [05](../03-config-and-storage/05-stateful-data-patterns.md) · [06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) | <!-- size:part-03 -->7<!-- /size --> | Config → secrets → volumes → PV/PVC → operating stateful data |
| **04 Scheduling** | [01](../04-scheduling/01-scheduler-and-nodes.md) · [02](../04-scheduling/02-affinity-taints-topology.md) · [03](../04-scheduling/03-priority-and-preemption.md) · [04](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) · [05](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md) | <!-- size:part-04 -->6<!-- /size --> | How placement is decided → steering it → priority/preemption → configuring the scheduler and testing scale → a plugin in Go and native gangs |
| **05 Security** | [05.00](../05-security/00-the-attackers-view.md) · [01](../05-security/01-authn-authz-rbac.md) · [02](../05-security/02-pod-security.md) · [03](../05-security/03-supply-chain.md) · [04](../05-security/04-secrets-and-cluster-hardening.md) · [05.05](../05-security/05-kernel-isolation.md) · [05.06](../05-security/06-control-plane-and-node-hardening.md) · [05.07](../05-security/07-admission-control-and-policy-as-code.md) · [05.08](../05-security/08-audit-detection-and-incident-response.md) · [05.09](../05-security/09-running-security-on-a-platform-team.md) · [05.10](../05-security/10-capstone-attack-and-harden-the-bookstore.md) | <!-- size:part-05 -->17<!-- /size --> | Attacker view → identity/RBAC → pod hardening (PSA) → supply chain → secrets → runtime isolation → cluster hardening → admission → detection → vulnerability management → capstone |
| **06 Production Readiness** | [01](../06-production-readiness/01-observability-metrics.md) · [02](../06-production-readiness/02-logging.md) · [03](../06-production-readiness/03-tracing.md) · [04](../06-production-readiness/04-autoscaling.md) · [05](../06-production-readiness/05-reliability-and-disruptions.md) · [06](../06-production-readiness/06-capacity-and-cost.md) · [07](../06-production-readiness/07-slos-and-error-budgets.md) · [08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) | <!-- size:part-06 -->13<!-- /size --> | See it (metrics/logs/traces) → scale it → keep it reliable → afford it → hold it to an SLO → alert on the platform |
| **07 Delivery** | [01](../07-delivery/01-packaging-helm.md) · [02](../07-delivery/02-packaging-kustomize.md) · [03](../07-delivery/03-cicd-pipeline.md) · [04](../07-delivery/04-gitops-argocd.md) · [05](../07-delivery/05-progressive-delivery.md) · [06](../07-delivery/06-flux-in-practice.md) · [07](../07-delivery/07-preview-environments-and-upgrade-waves.md) · [08](../07-delivery/08-image-builds-and-registry-operations.md) · [09](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) · [10](../07-delivery/10-shipping-software-into-a-cluster-you-do-not-run.md) | <!-- size:part-07 -->19<!-- /size --> | Package (Helm/Kustomize) → CI/CD → GitOps → progressive delivery → Flux as the second GitOps engine → previews per pull request and fleet upgrade waves → image builds and a registry in the cluster → Jenkins and GitLab CI → shipping into a cluster you do not run |
| **08 Day-2 Operations** | [01](../08-day-2-operations/01-cluster-lifecycle.md) · [02](../08-day-2-operations/02-backup-and-dr.md) · [03](../08-day-2-operations/03-troubleshooting-playbook.md) · [04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) · [05](../08-day-2-operations/05-operators-and-crds.md) · [06](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) · [07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) · [08](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) | <!-- size:part-08 -->14<!-- /size --> | Lifecycle/upgrades → backup/DR → troubleshooting → multi-tenancy → operators → restore drills → database recovery → scripts that are safe to run |
| **09 Capstone** | [01](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) | <!-- size:part-09 -->5<!-- /size --> | Compose every part: GitOps up, observed, autoscaled, hardened, DR-drilled |

**Why this order:** it is the dependency order of the system itself; you cannot
secure or deliver a workload you cannot yet run, observe, or place. **Skips:**
nothing from Parts 00 to 09. The whole path is <!-- size:production -->73 chapters, about 105 hours<!-- /size -->, less if you skip the under-the-hood and
`In production:` sections; those are the production-relevant parts, so don't
skip them if you're going to production. 04.05 lists
[05.01](../05-security/01-authn-authz-rbac.md) and
[05.07](../05-security/07-admission-control-and-policy-as-code.md) as
prerequisites, and enough Go to read a table test, so take it after
Part 05. 07.07 lists
[11.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) as a
prerequisite, for the cluster generator and a hand-written cluster Secret.
This path reaches 07.07 before Part 11, so read 11.06 first for 07.07's second
part, or take 07.07 after Part 11. 08.08 lists
[11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
for the hash-pinned client install and the Go 409 retry. This path reaches
08.08 before Part 11 as well, so read that section of 11.14 first, or take
08.08 after Part 11.

---

<a id="path-3"></a>

## Path 3 - Platform / SRE / Ops track (Parts 04 to 08, 19, 12.11 to 12.25)

For engineers who already run apps and need the *operate-at-scale* skills:
scheduling, security posture, observability, delivery automation, and day-2.
Assumes Parts 00–03 fluency (skim them; do not skip
[00.06](../00-foundations/06-declarative-api-model.md): SSA/GitOps
hangs off it). The three chapters from Parts 02 and 03 that the table lists,
02.07, 02.08 and 03.06, are the operate-side ones: how a Service reaches a
Pod, what a gateway does to streams and retries, and the storage failures.
The last fifteen chapters before the finish, 12.11 to 12.25, are for a
platform team that runs GPU nodes, inference and training. They are
operate-side too, and they assume six chapters of Part 12 that this track
does not list:
[12.02](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md),
[12.03](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md),
[12.04](../12-kubernetes-for-machine-learning/04-distributed-training.md),
[12.06](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md),
[12.08](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md)
and
[12.09](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md).
Read those first, or skip the fifteen. The track is <!-- size:platform -->64 chapters, about 95 hours<!-- /size -->
([how they are counted](../how-to-use.md#how-the-hours-are-counted)).

| # | Chapter | Why here |
|---|---|---|
| 1 | [00.04 Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) | You operate these components; know them cold |
| 2 | [00.05 Node components](../00-foundations/05-node-components.md) | kubelet/CRI/CNI: where node incidents live |
| 3 | [02.07 The Service data path](../02-networking/07-service-data-path.md) | kube-proxy, nftables and conntrack: where a Service incident lives |
| 4 | [02.08 gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) | What a gateway does to long streams, and how retries multiply load |
| 5 | [03.06 CSI in practice](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) | Snapshots, clones, expansion and the storage failures you get paged for |
| 6 | [04.01 Scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) | Placement is a platform lever |
| 7 | [04.02 Affinity, taints, topology](../04-scheduling/02-affinity-taints-topology.md) | Spread, isolation, node pools |
| 8 | [04.03 Priority and preemption](../04-scheduling/03-priority-and-preemption.md) | Capacity contention policy |
| 9 | [04.04 Scheduler configuration and scale testing](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) | A second scheduler profile, and scale tested with fake nodes |
| 10 | [05.01 Authn, authz, RBAC](../05-security/01-authn-authz-rbac.md) | Least-privilege is platform table stakes |
| 11 | [05.02 Pod security](../05-security/02-pod-security.md) | PSA `restricted` as the cluster floor |
| 12 | [05.04 Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) | Encryption at rest and KMS |
| 13 | [05.06 Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) | CIS benchmarks on the nodes you run |
| 14 | [05.07 Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) | Policy as code, enforced for every team |
| 15 | [05.08 Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) | What the platform records and alerts on |
| 16 | [06.01 Observability: metrics](../06-production-readiness/01-observability-metrics.md) | You cannot operate what you cannot see |
| 17 | [06.02 Logging](../06-production-readiness/02-logging.md) | Centralized logs |
| 18 | [06.03 Tracing](../06-production-readiness/03-tracing.md) | Cross-service latency/failure |
| 19 | [06.04 Autoscaling](../06-production-readiness/04-autoscaling.md) | HPA/VPA/KEDA/Cluster Autoscaler |
| 20 | [06.05 Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) | PDBs, SLOs, disruption budgets |
| 21 | [06.06 Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) | Right-sizing, bin-packing, FinOps |
| 22 | [06.07 SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) | Turn reliability into a number you can alert on and plan with |
| 23 | [06.08 Platform alerting and Prometheus at scale](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) | The alert baseline a cluster needs, and Prometheus under a bad release |
| 24 | [07.01 Packaging with Helm](../07-delivery/01-packaging-helm.md) | The platform's release unit |
| 25 | [07.02 Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) | Env overlays without a DSL |
| 26 | [07.03 CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) | Build→scan→push→deploy |
| 27 | [07.04 GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) | The cluster *is* the repo |
| 28 | [07.05 Progressive delivery](../07-delivery/05-progressive-delivery.md) | Metric-gated rollouts |
| 29 | [07.06 Flux in practice](../07-delivery/06-flux-in-practice.md) | The second GitOps engine: signed OCI artifacts, a HelmRelease that rolls back, and tenant lockdown |
| 30 | [07.07 Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) | A preview per pull request, and a change rolled through fleet waves that a canary can hold |
| 31 | [07.08 Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) | Rootless builders against the Pod Security levels, the registry cache, multi-arch builds, and a registry you can mirror and collect garbage from |
| 32 | [07.09 CI engines: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) | Agents as Pods: the namespace and the ServiceAccount, not the engine, decide what a build may do |
| 33 | [08.01 Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) | Upgrades, version skew, node maintenance |
| 34 | [08.02 Backup and DR](../08-day-2-operations/02-backup-and-dr.md) | etcd/PV backup, a rehearsed restore |
| 35 | [08.03 Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) | The incident method + distroless debug |
| 36 | [08.04 Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) | Many teams, one cluster |
| 37 | [08.05 Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) | Automating stateful day-2 |
| 38 | [08.06 Restore drills and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) | A restore you have rehearsed, and a cluster you can move |
| 39 | [08.07 Database recovery with CloudNativePG](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) | Point-in-time recovery, switchover and failover for Postgres |
| 40 | [08.08 Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) | The small scripts operators run every week, made safe to run twice: dry run, retries, a field manager and a narrow Role |
| 41 | [19.01 Kubelet configuration and eviction](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md) | The node under the API: its configuration, reservations and eviction |
| 42 | [19.02 cgroups, throttling and pressure](../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md) | Where a CPU limit becomes latency, and how to see pressure |
| 43 | [19.03 The Pod start path and node debugging](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md) | Every step a Pod takes to start, and the tools for a node you can reach |
| 44 | [19.04 Node maintenance, failure and replacement](../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md) | Drain, a dead node, a reboot with a lock, a replaced node |
| 45 | [19.05 Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md) | If you run the control plane: triage when `kubectl` does not answer |
| 46 | [19.06 etcd backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md) | If you run the control plane: the state you cannot lose |
| 47 | [19.07 Upgrades you run](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md) | If you run the control plane: kubeadm, certificates, skew, removed APIs |
| 48 | [19.08 Clusters as objects](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md) | Cluster API and ClusterClass: a version bump by one edit, and a stopped worker replaced through objects |
| 49 | [12.11 Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) | What the kubelet does with a device registration, and what a node driver is trusted to do |
| 50 | [12.12 GPU fleet operations](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) | Find a faulty GPU node, take it out of scheduling, and attach a second network |
| 51 | [12.13 Operating an inference engine](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) | An engine's metrics under load, and a load test that is not the outage |
| 52 | [12.14 Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) | Scale on the queue, scale to zero, and time a cold start by phase |
| 53 | [12.15 Inference routing and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) | Routing by queue and cache, the picker's failure mode, and a model that spans Pods |
| 54 | [12.16 Sharing a GPU fleet](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) | Cohorts, fair sharing, admission checks and a second cluster |
| 55 | [12.17 Serving a model on several GPUs](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) | What fits on each card, which splits a set of cards can run, and which memory failed when a replica dies |
| 56 | [12.18 Releasing and metering an LLM service](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) | A gated rollout, adapters pinned by digest, and a token budget per tenant |
| 57 | [12.19 Planning an LLM serving fleet](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) | From a knee, an SLO and a forecast to replicas, GPUs, regions and a bill |
| 58 | [12.20 Bringing a GPU node into service](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md) | A node takes no work until a gate passes it, and shared GPUs are accounted |
| 59 | [12.21 Training that survives failure](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) | What a failure restarts and what it costs, a checkpoint a torn save cannot corrupt, and the Young and Daly interval |
| 60 | [12.22 Collectives, parallelism and the GPU fabric](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) | The bytes a collective sends, memory by ZeRO stage and MFU, and the Pod Security level a fabric Pod needs |
| 61 | [12.23 Ray on Kubernetes](../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md) | The Ray autoscaler inside a Kueue quota, a RayJob preempted, and a job API closed with a NetworkPolicy |
| 62 | [12.24 Observing training and GPU efficiency](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) | Step time per rank, a slow node told from a hang, and what a GPU utilisation figure measures |
| 63 | [12.25 Placing and feeding large training jobs](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md) | A gang placed by topology, hot swap after a lost node, and a data path that keeps the GPUs fed |
| 64 | [09.01 Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) | The whole platform exercised: GitOps + observe + scale + harden + DR |

**Why this order:** internals and the Service path → storage failures →
placement → security floor → observability, SLOs and alerting →
scale/reliability/cost → delivery automation, with image builds and CI
engines → day-2, restores and safe scripts → the layer under the API →
clusters as objects → GPU nodes and inference → training on the fleet →
compose it all.
**Skips (be honest):** application-author depth (multi-container patterns,
Jobs/CronJobs detail, app config ergonomics). That is Path 1; this track
assumes you can already write a workload and focuses on running fleets of them.
It also skips most of the model side of Part 12 (training basics, notebooks,
pipelines and MLOps) apart from the six chapters named above, which the last
fifteen assume. 07.07 assumes
[11.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md)'s
cluster registration, which this track does not list. Read 11.06 first or skip
07.07. 08.08 assumes
[11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)'s
hash-pinned client install and Go 409 retry, which this track does not list
either. Read that section of 11.14 first. 19.08 also assumes
[10.02](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md), for the
Cluster API object table, and
[10.08](../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md),
for why a management cluster is the most sensitive cluster you run. This track
lists neither, so read them first, or use 19.08's own explanations.
Part 10 and the rest of Part 11 are not in this track. The cloud side is
[Appendix F, Path 7](F-concept-map.md#path-7-cloud-aws-specifically-22-hours),
which includes
[10.09](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md)
to
[10.12](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md). The
operate-side Part 11 reading on partitions and fencing is
[11.16](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md),
and on controllers it is
[11.17](../11-advanced-production-patterns/17-controllers-for-external-systems.md)
and
[11.18](../11-advanced-production-patterns/18-a-stateful-operator.md). They
are in Appendix F, Paths 6 and 8.

**Going down a layer.** Items 41 to 48 are [Part
19](../19-running-kubernetes-yourself/README.md), which works on the kubelet,
cgroups, the container runtime, node maintenance, control-plane failures, etcd
restores and upgrades, on kind nodes, and then Cluster API. The Part's
overview says the nodes are yours on a managed service too, so 19.01 to 19.04
apply there. 19.05 to 19.07 are for a control plane you run yourself. 19.08
turns the node replacement of 19.04 and the upgrade of 19.07 into objects; its
lab uses the Docker provider, which is for development only. Read them after
the day-2 chapters and before the end-to-end Bookstore.

**GPU nodes and inference.** Items 49 to 58 are chapters 11 to 20 of Part 12.
Read them after Part 19, the layer under the API, because 12.11 is about what
the kubelet does with a device registration. Read 12.17 before 12.19, which
uses its tensor-parallel rule and its calculator. Their labs use no GPU, and
each chapter says what it only cites. Take them if your platform runs GPUs.

**Training on the fleet.** Items 59 to 63 are chapters 21 to 25 of Part 12.
Read them in this order, after 12.20: 12.22 uses the all-reduce gate of 12.20,
12.24 uses the goodput of 12.21 and the MFU of 12.22, and 12.25 uses the
checkpoint sizes of 12.21 and the parallelism strategies of 12.22. Their labs
use no GPU either, and each chapter says what it only cites. 12.21 also lists
[01.07](../01-core-workloads/07-jobs-and-cronjobs.md) for podFailurePolicy,
which is the Jobs detail this track otherwise skips, so read that section
first. 12.23 also lists
[02.06](../02-networking/06-network-policies.md), and 12.21 and 12.25 list
[03.04](../03-config-and-storage/04-persistent-storage.md). This track
assumes you have read those in Parts 02 and 03.

---

<a id="path-4"></a>

## Path 4: Go services, controllers and an LLM platform

For a reader who writes Go services and controllers and runs an LLM serving
platform on the cluster. Assumes Parts 00 to 07. The track is <!-- size:llm-platform -->21 chapters, about 35 hours<!-- /size -->
([how they are counted](../how-to-use.md#how-the-hours-are-counted)).

| # | Chapter | Why here |
|---|---|---|
| 1 | [02.08 gRPC streaming and gateway resilience](../02-networking/08-grpc-streaming-and-gateway-resilience.md) | Deadlines, long streams and retries, which the services below assume |
| 2 | [08.05 Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) | The operator pattern from the side of the one who uses it |
| 3 | [11.01 Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) | The webhook plumbing that the operator chapter reuses |
| 4 | [11.02 Operator development](../11-advanced-production-patterns/02-operator-development.md) | Write a controller, with the Go basics if you need them |
| 5 | [20.01 A Go service that survives production](../20-services-behind-the-platform/01-a-go-service-that-survives-production.md) | Timeouts, admission of requests and shutdown |
| 6 | [20.02 Writes that stay correct](../20-services-behind-the-platform/02-writes-that-stay-correct.md) | Idempotency keys and concurrent writes |
| 7 | [11.13 CRD validation, versions and storage migration](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md) | An API that can change after people use it |
| 8 | [11.14 Controller engineering and testing](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) | Reconcile correctness, and tests without a cluster |
| 9 | [11.17 Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) | Calls that fail half way, and deletion that cleans up |
| 10 | [04.05 A scheduler plugin in Go, and native gangs](../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md) | Placement in your own code |
| 11 | [12.06 Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) | The serving objects the rest of the track builds on |
| 12 | [12.09 Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) | vLLM under `restricted`, and model files by digest |
| 13 | [12.13 Operating an inference engine](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) | The metrics of the engine, and where it saturates |
| 14 | [12.14 Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) | Scale on the queue, and time a cold start |
| 15 | [12.15 Inference routing and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) | Routing by queue and cache, and a model that spans Pods |
| 16 | [19.01 Kubelet configuration and eviction](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md) | `OOMKilled` against `Evicted`, which the next chapter uses |
| 17 | [12.17 Serving a model on several GPUs](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) | What fits on a card, and which memory ran out |
| 18 | [12.18 Releasing and metering an LLM service](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) | A gated rollout and a token budget per tenant |
| 19 | [12.19 Planning an LLM serving fleet](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) | From a knee and a forecast to replicas, GPUs and a bill |
| 20 | [12.26 An LLM gateway in Go](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md) | Streaming, budgets and shared slots, written by you |
| 21 | [12.27 A model release controller](../12-kubernetes-for-machine-learning/27-a-model-release-controller.md) | The release of 12.18 as a controller |

**Why this order:** each chapter comes after the listed ones that its
prerequisites name: the operator before the service that borrows its Go basics,
the controllers before the release controller, and the serving chapters before
the gateway.
**Skips (be honest):** most of the model side of Part 12, GPU node operations
and training
([12.10](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md)
to 12.12, 12.16 and 12.20 to 12.25), the rest of Parts 11, 19 and 20, and
Part 13. Some listed chapters name prerequisites from after Part 07 that the
table leaves out:
[11.04](../11-advanced-production-patterns/04-service-mesh.md) (for 02.08),
[12.02](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) (for 12.17),
[12.04](../12-kubernetes-for-machine-learning/04-distributed-training.md) (for 12.06),
[12.07](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) (for 12.09),
[12.08](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) and
[12.16](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) (for 12.19), and
[11.19](../11-advanced-production-patterns/19-a-node-repair-controller.md) (for 12.27).
Read the part a chapter names when you reach it.

---

## Choosing a path

```text
 Just need to deploy something soon ............ Path 1 (Fast track)
 Learning Kubernetes properly, end to end ...... Path 2 (Zero-to-production) ← the default
 Platform/SRE building & operating clusters ... Path 3 (Platform/SRE/ops)
 Go services, controllers and an LLM platform .. Path 4 (Go and LLM)
 Securing workloads or delivery pipelines ...... Appendix F, Path 4 (Security)
```

Paths 1 to 3 finish at the **[end-to-end Bookstore](../09-end-to-end-bookstore/01-bookstore-end-to-end.md)**:
the Bookstore stood up from zero with GitOps, observed, autoscaled, hardened,
and DR-drilled. If you can do that end-to-end and explain *why* each step is
there, the path worked. Path 4 ends at 12.27, a controller that releases a
model. Readers who then take **Parts 10 - 12** (cloud /
advanced production / ML) close on the **[Bookstore Platform v2 grand
capstone](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)**:
the production reality: N tenants across three regions with the day-2 runbook,
on-call playbook, DR drill, and chaos game-day that turn the platform's
capabilities into a working system.

---

See also: [Appendix A: kubectl cheatsheet](A-kubectl-cheatsheet.md) ·
[Appendix B: Glossary](B-glossary.md) ·
[Appendix C: YAML & API conventions](C-yaml-and-api-conventions.md) ·
[Appendix D: Further reading](D-further-reading.md) (the book chapters behind
each Part, and the CNCF-landscape pointer).
