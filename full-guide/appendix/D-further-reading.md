# Appendix D: Further reading

> A topic → resource map: for each Part of this guide, the most relevant
> chapter(s) from the reference library plus 1–3 curated official-docs links.
> The book chapters here are the ones each guide chapter cites. This guide is
> **standalone**. These are for going *deeper* on what a chapter already
> taught, not prerequisites.

This is a reference (no nine-section anatomy). Each chapter of the guide also
ends with its own specific citation + official URL; this appendix is the
consolidated, by-Part view.

## The library

These six books are the library the guide cites by chapter number. A few
chapters also cite one book outside it, and the Part tables below name those
where they appear:

| Short | Book |
|---|---|
| **L** | Lukša, *Kubernetes in Action*, 2nd Edition (Manning) |
| **P** | Poulton, *The Kubernetes Book* |
| **KP** | Ibryam & Huß, *Kubernetes Patterns*, 2nd Edition (O'Reilly) |
| **R** | Rosso, Lander, Brand & Harris, *Production Kubernetes* (O'Reilly) |
| **A** | *Argo CD Up & Running* (O'Reilly) |
| **D** | Davis, *Bootstrapping Microservices* (Manning) |

> A note on Lukša 2e: the MEAP "brief contents" ends at ch.17. Where the guide
> needs material beyond that (securing the API server / RBAC, securing Pods,
> GitOps, extending Kubernetes), the citation is at **topic granularity**
> ("Lukša 2e, securing-the-API-server material") and a sibling book
> (*Production Kubernetes* / *Kubernetes Patterns*) is the primary: exactly as
> recorded below.

---

## Part 00: Foundations

Why Kubernetes, containers/images, architecture, control plane, node
components, the declarative API model, local cluster setup.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Why Kubernetes](../00-foundations/01-why-kubernetes.md) | P ch.1; L ch.1 | KP ch.1 (Introduction) |
| [02: Containers and images](../00-foundations/02-containers-and-images.md) | P ch.3; L ch.2 (Understanding containers) | KP ch.30 (Image Builder) |
| [03: Architecture overview](../00-foundations/03-architecture-overview.md) | P ch.2; L ch.3 (Deploying your first application) | R ch.1 (A Path to Production) |
| [04: Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) | L ch.3 + securing-the-API-server material; R ch.1 | official docs (below) |
| [05: Node components](../00-foundations/05-node-components.md) | L ch.2, ch.3 | R ch.3 (Container Runtime) |
| [06: The declarative API model](../00-foundations/06-declarative-api-model.md) | L ch.4 (Introducing Kubernetes API objects) | KP ch.3 (Declarative Deployment) |
| [07: Local cluster setup](../00-foundations/07-local-cluster-setup.md) | P ch.3; L ch.3 | official docs (below) |
| [08: Security foundations](../00-foundations/08-security-foundations.md) | NIST SP 800-190 (below) | Kubernetes security checklist (below) |

Official docs:
- Kubernetes components & architecture: <https://kubernetes.io/docs/concepts/overview/components/>
- Working with objects (spec/status, labels, selectors): <https://kubernetes.io/docs/concepts/overview/working-with-objects/>
- Install tools; kind <https://kind.sigs.k8s.io/docs/user/quick-start/>, kubectl <https://kubernetes.io/docs/tasks/tools/>
- kubectl ergonomics (appendix A, section 9):
  - kuberc (beta from 1.34; stable in 1.38 as `kubectl.config.k8s.io/v1`, with `v1alpha1` and `v1beta1` deprecated; the allowlist takes `command`, and `v1` drops the old `name`): <https://kubernetes.io/docs/reference/kubectl/kuberc/>
  - KYAML, KEP-5295: <https://github.com/kubernetes/enhancements/blob/master/keps/sig-cli/5295-kyaml/README.md> · Kubernetes 1.37 release post: <https://kubernetes.io/blog/2026/08/26/kubernetes-v1-37-release/>
  - kubectl plugins: <https://kubernetes.io/docs/tasks/extend-kubectl/kubectl-plugins/>
  - krew: <https://github.com/kubernetes-sigs/krew> · <https://krew.sigs.k8s.io/docs/user-guide/installing-plugins/>
  - Plugin repositories: <https://github.com/ahmetb/kubectl-tree> · <https://github.com/itaysk/kubectl-neat> · <https://github.com/stern/stern> · <https://github.com/ahmetb/kubectx> · <https://github.com/yashbhutwala/kubectl-df-pv> · <https://github.com/aquasecurity/kubectl-who-can> · <https://github.com/robscott/kube-capacity>
- Container security: NIST SP 800-190 <https://csrc.nist.gov/pubs/sp/800/190/final> · Kubernetes security checklist <https://kubernetes.io/docs/concepts/security/security-checklist/>

---

## Part 01: Core Workloads

Pods, health/lifecycle, resources/QoS, ReplicaSets/Deployments, StatefulSets,
DaemonSets, Jobs/CronJobs, deployment strategies.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Pods](../01-core-workloads/01-pods.md) | L ch.5 (Running workloads in Pods) | KP ch.15/16/17/18 (Init/Sidecar/Adapter/Ambassador) |
| [02: Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) | L ch.6 (Managing the Pod lifecycle) | KP ch.4 (Health Probe), ch.5 (Managed Lifecycle) |
| [03: Resources and QoS](../01-core-workloads/03-resources-and-qos.md) | L (resource-management material); official docs | KP ch.2 (Predictable Demands) |
| [04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) | L ch.13 (ReplicaSets), ch.14 (Deployments) | KP ch.3 (Declarative Deployment) |
| [05: StatefulSets](../01-core-workloads/05-statefulsets.md) | L ch.15 (Deploying stateful workloads with StatefulSets) | KP ch.12 (Stateful Service) |
| [06: DaemonSets](../01-core-workloads/06-daemonsets.md) | L ch.16 (Deploying node agents and daemons with DaemonSets) | KP ch.9 (Daemon Service) |
| [07: Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) | L ch.17 (Running finite workloads with Jobs and CronJobs) | KP ch.7 (Batch Job), ch.8 (Periodic Job) |
| [08: Deployment strategies](../01-core-workloads/08-deployment-strategies.md) | KP ch.3 (Declarative Deployment) | R ch.14 (Application Considerations); L ch.14 |

Official docs:
- Workloads overview: <https://kubernetes.io/docs/concepts/workloads/>
- Configure liveness/readiness/startup probes: <https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/>
- Resource management for Pods/Containers: <https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/>
- Security context for Pods and containers: <https://kubernetes.io/docs/tasks/configure-pod-container/security-context/>

---

## Part 02: Networking

The networking model, Services, DNS/discovery, Ingress, Gateway API, network
policies, the Service data path, and gRPC and streaming at the gateway.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: The networking model](../02-networking/01-networking-model.md) | R ch.5 (Pod Networking) | L ch.11; official docs (CNI) |
| [02: Services](../02-networking/02-services.md) | L ch.11 (Exposing Pods with Services) | R ch.6 (Service Routing); KP ch.13 (Service Discovery) |
| [03: DNS and service discovery](../02-networking/03-dns-and-discovery.md) | L ch.11 | KP ch.13 (Service Discovery); official docs (CoreDNS) |
| [04: Ingress](../02-networking/04-ingress.md) | L ch.12 (Exposing Services with Ingress) | R ch.6 (Service Routing) |
| [05: Gateway API](../02-networking/05-gateway-api.md) | official docs (Gateway API: primary) | R ch.6 (Service Routing) |
| [06: Network policies](../02-networking/06-network-policies.md) | KP ch.24 (Network Segmentation) | R ch.5 (Pod Networking); L ch.11 |
| [07: The Service data path: kube-proxy, nftables, conntrack and packets](../02-networking/07-service-data-path.md) | R ch.6 (Service Routing) | L ch.11 (Exposing Pods with Services); official docs (virtual IPs, EndpointSlices, the kube-proxy nftables mode) |
| [08: gRPC, streaming and a retry storm at the gateway](../02-networking/08-grpc-streaming-and-gateway-resilience.md) | Google SRE Book ch.22 (Addressing Cascading Failures) | official docs (Envoy Gateway, Gateway API GRPCRoute, gRPC, server-sent events); gRPC deadlines and retry guides; AWS Builders' Library on timeouts, retries and backoff with jitter; Google SRE Book, Handling Overload |

Official docs:
- Services, Ingress & networking: <https://kubernetes.io/docs/concepts/services-networking/>
- Gateway API: <https://gateway-api.sigs.k8s.io/>
- Network Policies: <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
- kube-proxy and the Service data path: virtual IPs and kube-proxy modes <https://kubernetes.io/docs/reference/networking/virtual-ips/> · EndpointSlices <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/> · the nftables mode post <https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/> · the IPVS removal post <https://kubernetes.io/blog/2026/11/16/ipvs-removal/> · conntrack sysctls <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>
- gRPC, streams and retries at the gateway: Envoy Gateway <https://gateway.envoyproxy.io/docs/> · Gateway API GRPCRoute <https://gateway-api.sigs.k8s.io/reference/api-types/grpcroute/> · gRPC <https://grpc.io/docs/> · HTML Living Standard, server-sent events <https://html.spec.whatwg.org/multipage/server-sent-events.html> · SRE Book ch.22 <https://sre.google/sre-book/addressing-cascading-failures/>
- Address plan, dual-stack and traffic distribution: dual-stack <https://kubernetes.io/docs/concepts/services-networking/dual-stack/> · extend Service IP ranges <https://kubernetes.io/docs/tasks/network/extend-service-ip-ranges/> · reconfigure the default Service IP ranges <https://kubernetes.io/docs/tasks/network/reconfigure-default-service-ip-ranges/> · traffic distribution <https://kubernetes.io/docs/reference/networking/virtual-ips/#traffic-distribution> · Topology Aware Routing <https://kubernetes.io/docs/concepts/services-networking/topology-aware-routing/>
- Retries and deadlines: gRPC deadlines <https://grpc.io/docs/guides/deadlines/> · gRPC retry <https://grpc.io/docs/guides/retry/> · AWS Builders' Library, timeouts, retries and backoff with jitter <https://builder.aws.com/content/3EumjoZascWd1oZiEgL8ORlv3qE/timeouts-retries-and-backoff-with-jitter> · Google SRE Book, Handling Overload <https://sre.google/sre-book/handling-overload/>

---

## Part 03: Config and Storage

ConfigMaps, Secrets, volumes, persistent storage, stateful data patterns, CSI
snapshots, clones and storage failures.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: ConfigMaps](../03-config-and-storage/01-configmaps.md) | L ch.9 (Configuration via ConfigMaps, Secrets, and the Downward API) | KP ch.20 (Configuration Resource), ch.19 (EnvVar Configuration) |
| [02: Secrets](../03-config-and-storage/02-secrets.md) | L ch.9 | R ch.7 (Secret Management); KP ch.25 (Secure Configuration) |
| [03: Volumes](../03-config-and-storage/03-volumes.md) | L ch.7 (Attaching storage volumes to Pods) | KP ch.20 (Configuration Resource) |
| [04: Persistent storage](../03-config-and-storage/04-persistent-storage.md) | L ch.8 (Persisting data in PersistentVolumes) | R ch.4 (Container Storage) |
| [05: Stateful data patterns](../03-config-and-storage/05-stateful-data-patterns.md) | KP ch.12 (Stateful Service) | R ch.4 (Container Storage); R ch.16 (Platform Abstractions) |
| [06: CSI in practice: snapshots, clones, expansion and storage failures](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) | official docs (volume snapshots, persistent volumes, volume PVC datasource) | official docs (CSIDriver and CSINode objects); external-snapshotter docs |

Official docs:
- ConfigMaps: <https://kubernetes.io/docs/concepts/configuration/configmap/> · Secrets: <https://kubernetes.io/docs/concepts/configuration/secret/>
- Secrets good practices: <https://kubernetes.io/docs/concepts/security/secrets-good-practices/>
- Storage (volumes, PV/PVC, StorageClass, CSI): <https://kubernetes.io/docs/concepts/storage/>
- Volume snapshots: <https://kubernetes.io/docs/concepts/storage/volume-snapshots/>
- Volume PVC datasource (clones): <https://kubernetes.io/docs/concepts/storage/volume-pvc-datasource/> · CSIDriver object <https://kubernetes-csi.github.io/docs/csi-driver-object.html> · CSINode object <https://kubernetes-csi.github.io/docs/csi-node-object.html> · external-snapshotter <https://github.com/kubernetes-csi/external-snapshotter/blob/v8.7.1/README.md>

---

## Part 04: Scheduling

The scheduler & nodes, affinity/taints/topology, priority & preemption,
scheduler configuration and scale testing with fake nodes.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: The scheduler and nodes](../04-scheduling/01-scheduler-and-nodes.md) | KP ch.6 (Automated Placement) | L (scheduling material); official docs (kube-scheduler) |
| [02: Affinity, taints, topology](../04-scheduling/02-affinity-taints-topology.md) | KP ch.6 (Automated Placement) | official docs (assign Pods to nodes, topology spread) |
| [03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) | KP ch.6 (Automated Placement) | official docs (Pod priority & preemption) |
| [04: Configuring the scheduler and testing scale with fake nodes](../04-scheduling/04-scheduler-configuration-and-scale-testing.md) | KP ch.6 (Automated Placement) | official docs (scheduler configuration, scheduler performance tuning); KWOK, descheduler and Karpenter docs |

Official docs:
- Scheduling, preemption & eviction: <https://kubernetes.io/docs/concepts/scheduling-eviction/>
- Assigning Pods to nodes (affinity, taints/tolerations, topology spread): <https://kubernetes.io/docs/concepts/scheduling-eviction/assign-pod-node/>
- Pod priority & preemption: <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/>
- Scheduler configuration: <https://kubernetes.io/docs/reference/scheduling/config/> · Scheduler performance tuning: <https://kubernetes.io/docs/concepts/scheduling-eviction/scheduler-perf-tuning/>
- KWOK: <https://kwok.sigs.k8s.io/> · descheduler: <https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/README.md> · Karpenter KWOK provider: <https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/README.md> · Cluster Autoscaler FAQ: <https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md>

---

## Part 05: Security

AuthN/AuthZ/RBAC, pod security and user namespaces, supply chain, secrets at
rest, seccomp/AppArmor/SELinux, cluster hardening, admission policy, audit
and runtime detection, and vulnerability management.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [00: The attacker's view](../05-security/00-the-attackers-view.md) | MITRE ATT&CK for Containers (below) | Microsoft Threat Matrix for Kubernetes; OWASP Kubernetes Top Ten (below) |
| [01: Authn, authz, RBAC](../05-security/01-authn-authz-rbac.md) | KP ch.26 (Access Control) | R ch.10 (Identity); L securing-the-API-server material |
| [02: Pod security](../05-security/02-pod-security.md) | KP ch.23 (Process Containment) | R ch.8 (Admission Control); official docs (Pod Security Standards) |
| [03: Supply chain](../05-security/03-supply-chain.md) | R ch.15 (Software Supply Chain) | KP ch.30 (Image Builder); official docs (Kyverno/Cosign) |
| [04 - Secrets at rest and in use](../05-security/04-secrets-and-cluster-hardening.md) | R ch.7 (Secret Management) | KP ch.25 (Secure Configuration) |
| [05: Kernel isolation: seccomp, AppArmor, SELinux, sandboxed runtimes](../05-security/05-kernel-isolation.md) | KP ch.23 (Process Containment) | seccomp and AppArmor docs (below) |
| [06: Control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md) | L securing-the-API-server material | CIS Kubernetes Benchmark (below) |
| [07: Admission control and policy as code](../05-security/07-admission-control-and-policy-as-code.md) | R ch.8 (Admission Control) | Kyverno docs (below) |
| [08: Audit logs, runtime detection and incident response](../05-security/08-audit-detection-and-incident-response.md) | R ch.9 (Observability) | auditing, Falco and Tetragon docs (below) |
| [09: Running security on a platform team](../05-security/09-running-security-on-a-platform-team.md) | R ch.15 (Software Supply Chain) | OWASP Kubernetes Top Ten; CISA alert on the NSA and CISA guide; NIST SP 800-190 (all below) |
| [10: Capstone: attack and harden the bookstore](../05-security/10-capstone-attack-and-harden-the-bookstore.md) | none; it draws on the Part 05 chapters above | none |

Official docs:
- Authentication & authorization (RBAC): <https://kubernetes.io/docs/reference/access-authn-authz/rbac/>
- Pod Security Standards & Admission: <https://kubernetes.io/docs/concepts/security/pod-security-standards/>
- Cloud Native security & supply chain: <https://kubernetes.io/docs/concepts/security/> · Sigstore/Cosign <https://docs.sigstore.dev/> · Kyverno <https://kyverno.io/docs/>
- Pod Security Admission and user namespaces: <https://kubernetes.io/docs/concepts/security/pod-security-admission/> · <https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/>
- Security checklist: <https://kubernetes.io/docs/concepts/security/security-checklist/> · seccomp <https://kubernetes.io/docs/tutorials/security/seccomp/> · AppArmor <https://kubernetes.io/docs/tutorials/security/apparmor/> · auditing <https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/>
- Runtime detection: Falco <https://falco.org/docs/> · Tetragon <https://tetragon.io/docs/overview/>
- Hardening: CIS Kubernetes Benchmark <https://www.cisecurity.org/benchmark/kubernetes> · CISA alert on the NSA and CISA Kubernetes Hardening Guide <https://www.cisa.gov/news-events/alerts/2022/03/15/updated-kubernetes-hardening-guide> · NIST SP 800-190 <https://csrc.nist.gov/pubs/sp/800/190/final>
- Threat models: OWASP Kubernetes Top Ten <https://owasp.org/www-project-kubernetes-top-ten/> · MITRE ATT&CK for Containers <https://attack.mitre.org/matrices/enterprise/containers/> · Microsoft Threat Matrix for Kubernetes <https://microsoft.github.io/Threat-Matrix-for-Kubernetes/>
- Supply chain levels: SLSA v1.0 <https://slsa.dev/spec/v1.0/>

---

## Part 06: Production Readiness

Metrics, logging, tracing, autoscaling, reliability & disruptions, capacity &
cost, SLOs and error budgets, platform alerting and Prometheus at scale.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Observability: metrics](../06-production-readiness/01-observability-metrics.md) | R ch.9 (Observability) | official docs (Prometheus); Prometheus remote write tuning and specification |
| [02: Logging](../06-production-readiness/02-logging.md) | R ch.9 (Observability) | official docs (logging architecture) |
| [03: Tracing](../06-production-readiness/03-tracing.md) | R ch.9 (Observability) | official docs (OpenTelemetry) |
| [04: Autoscaling](../06-production-readiness/04-autoscaling.md) | KP ch.29 (Elastic Scale) | R ch.13 (Autoscaling); official docs (HPA/KEDA) |
| [05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) | R ch.14 (Application Considerations) | KP ch.10 (Singleton Service); official docs (PDB) |
| [06: Capacity and cost](../06-production-readiness/06-capacity-and-cost.md) | R ch.13 (Autoscaling) + R ch.12 (Multitenancy) | KP ch.2 (Predictable Demands); OpenCost docs; Little 1961; Kingman 1961; Bristol and Zukerman on queues; Dean and Barroso, The Tail at Scale; gRPC and Envoy request hedging |
| [07: SLOs and error budgets](../06-production-readiness/07-slos-and-error-budgets.md) | SRE Workbook, Implementing SLOs | SRE Workbook, Alerting on SLOs and Error Budget Policy; Sloth and OpenSLO docs |
| [08: Platform alerting and Prometheus at scale](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md) | SRE Workbook ch.5 (Alerting on SLOs); official docs (Prometheus alerting rules) | kubernetes-mixin and etcd mixin docs; blackbox_exporter docs |

Official docs:
- Metrics & the metrics-server: <https://kubernetes.io/docs/tasks/debug/debug-cluster/resource-metrics-pipeline/> · Prometheus <https://prometheus.io/docs/> · OpenTelemetry <https://opentelemetry.io/docs/>
- Logging architecture: <https://kubernetes.io/docs/concepts/cluster-administration/logging/>
- HPA: <https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/> · PodDisruptionBudget: <https://kubernetes.io/docs/concepts/workloads/pods/disruptions/> · KEDA <https://keda.sh/docs/>
- SLOs: SRE Workbook, Implementing SLOs <https://sre.google/workbook/implementing-slos/> · Alerting on SLOs <https://sre.google/workbook/alerting-on-slos/> · Error budget policy <https://sre.google/workbook/error-budget-policy/> · Sloth <https://sloth.dev/> · OpenSLO <https://openslo.com/>
- Alerting and Prometheus at scale: alerting rules <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/> · unit testing for rules <https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/> · Prometheus storage <https://prometheus.io/docs/prometheus/latest/storage/> · kubernetes-mixin <https://github.com/kubernetes-sigs/kubernetes-mixin> · etcd mixin <https://github.com/etcd-io/etcd/tree/v3.7.4/contrib/mixin> · blackbox_exporter <https://github.com/prometheus/blackbox_exporter>
- Remote write: tuning <https://prometheus.io/docs/practices/remote_write/> · specification 1.0 <https://prometheus.io/docs/specs/prw/remote_write_spec/>

---

## Part 07: Delivery

Helm, Kustomize, CI/CD, GitOps with Argo CD, progressive delivery, Flux,
previews and upgrade waves with an ApplicationSet, image builds and registry
operations inside the cluster, and CI engines (Jenkins and GitLab CI) on
Kubernetes.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Packaging with Helm](../07-delivery/01-packaging-helm.md) | R ch.11 (Building Platform Services) | official docs (Helm) |
| [02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) | R ch.11 (Building Platform Services) | official docs (Kustomize) |
| [03: CI/CD pipeline](../07-delivery/03-cicd-pipeline.md) | D (CI/CD pipeline shape) | R ch.15 (Software Supply Chain) |
| [04: GitOps with Argo CD](../07-delivery/04-gitops-argocd.md) | A ch.1–10 (the whole book: primary) | R ch.11 (Building Platform Services) |
| [05: Progressive delivery](../07-delivery/05-progressive-delivery.md) | R ch.14 (Application Considerations) | A ch.5 (Synchronizing Applications); official docs (Argo Rollouts) |
| [06: Flux in practice](../07-delivery/06-flux-in-practice.md) | R ch.11 (Building Platform Services) | official docs (Flux: OCIRepository, Kustomization, HelmRelease, multitenancy, SOPS, image update) |
| [07: Preview environments and fleet upgrade waves](../07-delivery/07-preview-environments-and-upgrade-waves.md) | R ch.11 (Building Platform Services) | official docs (Argo CD: progressive syncs, the pull request generator, declarative setup) |
| [08: Image builds and registry operations inside the cluster](../07-delivery/08-image-builds-and-registry-operations.md) | KP ch.30 (Image Builder) | official docs (BuildKit rootless mode, buildah rootless tutorial, ko, skopeo copy, crane, registry garbage collection) |
| [09: CI engines on Kubernetes: Jenkins and GitLab CI](../07-delivery/09-ci-engines-jenkins-and-gitlab.md) | Rice, *Container Security* (O'Reilly) | official docs (Jenkins Kubernetes plugin and Helm chart, Jenkins Configuration as Code, GitLab Runner Kubernetes executor, gitlab-ci-local) |

> *Argo CD Up & Running* chapter anchors: ch.1 Introduction · ch.2 Installing ·
> ch.3 Core Concepts (App/Project/sync) · ch.4 Managing Applications · ch.5
> Synchronizing Applications · ch.6 Access Control/RBAC & Projects · ch.9
> declarative install · ch.10 Applications at Scale (App-of-Apps,
> ApplicationSet) · ch.12 Integrating CI · ch.13 Operationalizing. The guide
> cites Argo CD at book + topic granularity, which is unambiguous.

Official docs:
- Helm: <https://helm.sh/docs/> (charts, hooks, best practices)
- Kustomize: <https://kubectl.docs.kubernetes.io/references/kustomize/> · <https://kustomize.io>
- Argo CD: <https://argo-cd.readthedocs.io/> · Argo Rollouts: <https://argo-rollouts.readthedocs.io/>
- Flux: <https://fluxcd.io/flux/> · multitenancy <https://fluxcd.io/flux/installation/configuration/multitenancy/> · image update <https://fluxcd.io/flux/guides/image-update/>
- Argo CD ApplicationSet, for previews and waves: progressive syncs <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Progressive-Syncs/> · pull request generator <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Pull-Request/> · declarative setup <https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/>
- Image builds and registries: BuildKit rootless mode <https://github.com/moby/buildkit/blob/v0.35.2/docs/rootless.md> · buildah rootless tutorial <https://github.com/containers/buildah/blob/v1.46.1/docs/tutorials/05-openshift-rootless-build.md> · ko configuration <https://ko.build/configuration/> · skopeo copy <https://github.com/containers/skopeo/blob/v1.25.1/docs/skopeo-copy.1.md> · crane <https://github.com/google/go-containerregistry/blob/v0.22.1/cmd/crane/doc/crane.md> · registry garbage collection <https://distribution.github.io/distribution/about/garbage-collection/> · multi-platform builds <https://docs.docker.com/build/building/multi-platform/>
- CI engines: Jenkins Kubernetes plugin <https://github.com/jenkinsci/kubernetes-plugin/blob/master/README.md> · Jenkins Helm chart values <https://github.com/jenkinsci/helm-charts/blob/main/charts/jenkins/values.yaml> · Jenkins Configuration as Code <https://www.jenkins.io/projects/jcasc/> · GitLab Runner Kubernetes executor <https://docs.gitlab.com/runner/executors/kubernetes/> · gitlab-ci-local <https://github.com/firecow/gitlab-ci-local/blob/4.79.1/README.md>

---

## Part 08: Day-2 Operations

Cluster lifecycle, backup & DR, troubleshooting, multi-tenancy, operators &
CRDs, restore drills and cluster migration, database recovery with
CloudNativePG, and automation scripts that are safe to run.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) | R ch.2 (Deployment Models) | official docs (version skew, upgrades) |
| [02: Backup and DR](../08-day-2-operations/02-backup-and-dr.md) | R ch.4 (Container Storage) + R ch.2 (Deployment Models) | official docs (etcd backup, Velero) |
| [03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) | **R ch.9 (Observability)**: co-primary, the operations/method perspective the chapter actually uses (observe→isolate→hypothesize→test→fix; alert→runbook), with L (debugging material across ch.5/6/11) for Pod-status/Events/probes mechanics | official docs (debug Pods/Services) |
| [04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) | R ch.12 (Multitenancy) | KP ch.26 (Access Control) |
| [05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) | KP ch.27 (Controller) + ch.28 (Operator) | R ch.11 (Building Platform Services); official docs (CRD/operator) |
| [06: Restore drills: Velero, data movement and cluster migration](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) | R ch.4 (Container Storage) + R ch.2 (Deployment Models) | L ch.8 (Persisting data in PersistentVolumes); Velero v1.19 and pv-migrate docs |
| [07: Database recovery with CloudNativePG](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md) | official docs (CloudNativePG: backup, recovery, failover) | Barman Cloud plugin docs; CloudNativePG connection pooling and major upgrades; PgBouncer usage |
| [08: Automation scripts that are safe to run](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md) | official docs (GNU bash manual: the set and shopt builtins; Kubernetes server-side apply and API concepts) | bats-core docs; shellcheck wiki; boto3 retries guide; moto docs; kubernetes Python client |

Official docs:
- Cluster administration & upgrades, version skew: <https://kubernetes.io/docs/setup/release/version-skew-policy/>
- Backing up etcd: <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/> · Velero <https://velero.io/docs/>
- Debug running Pods (ephemeral containers / `kubectl debug`): <https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/>
- Extend Kubernetes / CRDs & operators: <https://kubernetes.io/docs/concepts/extend-kubernetes/>
- Velero v1.19: CSI snapshot data movement <https://velero.io/docs/v1.19/csi-snapshot-data-movement/> · migration <https://velero.io/docs/v1.19/migration-case/> · restore reference <https://velero.io/docs/v1.19/restore-reference/> · pv-migrate security model <https://github.com/utkuozdemir/pv-migrate/blob/v3.9.0/docs/security-model.md>
- CloudNativePG 1.31: backup <https://cloudnative-pg.io/docs/1.31/backup/> · recovery <https://cloudnative-pg.io/docs/1.31/recovery/> · failover <https://cloudnative-pg.io/docs/1.31/failover/> · connection pooling <https://cloudnative-pg.io/docs/1.31/connection_pooling/> · major upgrades <https://cloudnative-pg.io/docs/1.31/postgres_upgrades/> · Barman Cloud plugin <https://github.com/cloudnative-pg/plugin-barman-cloud> · PgBouncer usage <https://www.pgbouncer.org/usage.html>
- Automation scripts: bash `set` builtin <https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html> · `shopt` builtin <https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html> · server-side apply <https://kubernetes.io/docs/reference/using-api/server-side-apply/> · API concepts <https://kubernetes.io/docs/reference/using-api/api-concepts/> · CronJobs <https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/> · bats-core <https://bats-core.readthedocs.io/en/stable/writing-tests.html> · boto3 retries <https://docs.aws.amazon.com/boto3/latest/guide/retries.html> · moto <https://docs.getmoto.org/en/latest/docs/getting_started.html>

---

## Part 09: Capstone

The whole system, end to end.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) | R ch.1 (A Path to Production) | A (whole book); a recap of all parts |

Official docs:
- Production environment checklist: <https://kubernetes.io/docs/setup/production-environment/>
- Configuration & cluster-administration best practices: <https://kubernetes.io/docs/concepts/configuration/overview/>

---

## Part 10: Cloud & Managed Kubernetes

The shared-responsibility model, IaC for managed clusters, cloud identity for
workloads, cloud CNI / load balancing / storage, node autoscaling / cost /
multi-cloud, IaC scanning and cloud IAM guardrails, self-managed and bare
metal clusters, Terraform modules and node images, cloud foundations (accounts,
access, addresses and private paths), and GKE and AKS for engineers who know
EKS.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: The managed Kubernetes model](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) | R ch.2 (Deployment Models) | KP ch.1; provider docs (below) |
| [02: Provisioning and IaC](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md) | R ch.2 (Deployment Models) | provider CLI docs; Terraform docs |
| [03: Cloud identity for workloads](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) | R ch.10 (Identity) | KP ch.26 (Access Control); provider pod-identity docs; GitHub OIDC guides for Google Cloud and Azure |
| [04: Cloud networking and load balancing](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) | R ch.5 (Pod Networking) + R ch.6 (Service Routing) | provider CNI docs; Cilium docs |
| [05: Cloud storage and data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md) | R ch.4 (Container Storage) | provider CSI docs |
| [06: Node autoscaling, cost & multi-cloud](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) | R ch.13 (Autoscaling) + R ch.2 (Deployment Models) | KP ch.29 (Elastic Scale); Karpenter docs; OpenCost docs; FOCUS specification and sample data; DuckDB installation and CSV pages |
| [07: IaC scanning and cloud IAM guardrails](../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md) | Brikman, *Terraform: Up and Running* 3e (state, modules, plan and apply) | official docs (Terraform tests, sensitive data); AWS IAM policy evaluation logic; Checkov and tflint docs |
| [08: Self-managed and bare metal](../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md) | R ch.2 (Deployment Models) | MetalLB, kube-vip, Talos, Longhorn and Rook docs; kubeadm HA guide; FRR BGP and k3s docs |
| [09: Terraform modules, the alternatives and node images, offline](../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md) | Brikman, *Terraform: Up and Running* 3e (state, modules, plan and apply) | official docs (Terraform module structure, module sources and mocking in tests; OpenTofu state encryption; AWS CDK synth; Pulumi state and backends; Packer, cloud-init and Ansible) |
| [10: Cloud foundations under the cluster: accounts, access, addresses and private paths](../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md) | official docs (AWS Organizations SCPs and RCPs, Google Cloud resource hierarchy, Azure management groups) | EKS Pod Identity target roles and access entries; EKS, GKE and AKS private cluster pages; VPC CNI docs |
| [11: GKE operations for engineers who know EKS](../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md) | Brikman, *Terraform: Up and Running* 3e (state, modules, plan and apply) | official docs (GKE Autopilot overview and security, Terraform tests and mocking, Cilium Gateway API and Hubble, ValidatingAdmissionPolicy) |
| [12: AKS for engineers who know EKS](../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md) | official docs (Microsoft Learn AKS: Azure CNI Overlay, Azure RBAC for Kubernetes, local accounts) | azurerm provider docs (kubernetes_cluster, 5.0 upgrade guide, AKS Workload Identity guide); Terraform test; Trivy Azure checks |

Official docs:
- EKS: <https://docs.aws.amazon.com/eks/> · GKE: <https://cloud.google.com/kubernetes-engine/docs> · AKS: <https://learn.microsoft.com/azure/aks/>
- IRSA: <https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html> · EKS Pod Identity: <https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html> · GKE Workload Identity: <https://cloud.google.com/kubernetes-engine/docs/concepts/workload-identity> · Azure AD Workload Identity: <https://azure.github.io/azure-workload-identity/docs/>
- AWS VPC CNI: <https://github.com/aws/amazon-vpc-cni-k8s> · AWS Load Balancer Controller: <https://kubernetes-sigs.github.io/aws-load-balancer-controller/> · GKE Dataplane V2: <https://cloud.google.com/kubernetes-engine/docs/concepts/dataplane-v2> · Azure CNI Overlay: <https://learn.microsoft.com/azure/aks/azure-cni-overlay>
- EBS CSI: <https://github.com/kubernetes-sigs/aws-ebs-csi-driver> · GCE PD CSI: <https://github.com/kubernetes-sigs/gcp-compute-persistent-disk-csi-driver> · Azure Disk CSI: <https://github.com/kubernetes-sigs/azuredisk-csi-driver>
- Karpenter: <https://karpenter.sh/docs/> · Cluster Autoscaler: <https://kubernetes.io/docs/concepts/cluster-administration/cluster-autoscaling/> · OpenCost: <https://www.opencost.io/docs/>
- Terraform: <https://developer.hashicorp.com/terraform/docs> · `eksctl`: <https://eksctl.io/> · Crossplane: <https://docs.crossplane.io/>
- Terraform tests: <https://developer.hashicorp.com/terraform/language/tests> · Managing sensitive data <https://developer.hashicorp.com/terraform/language/manage-sensitive-data> · AWS policy evaluation logic <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html> · permissions boundaries <https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html> · Checkov CLI reference <https://www.checkov.io/2.Basics/CLI%20Command%20Reference.html> · tflint plugins <https://github.com/terraform-linters/tflint/blob/master/docs/user-guide/plugins.md>
- Self-managed clusters: MetalLB <https://metallb.universe.tf/> · Cilium L2 announcements <https://docs.cilium.io/en/stable/network/l2-announcements/> · kube-vip <https://kube-vip.io/docs/> · Talos Linux <https://docs.siderolabs.com/talos/v1.14/> · Longhorn <https://longhorn.io/docs/1.13.0/> · Rook <https://rook.io/docs/rook/latest-release/> · kubeadm HA <https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/>
- BGP, kube-vip and k3s: MetalLB BGP concepts <https://metallb.io/concepts/bgp/> · FRR BGP <https://docs.frrouting.org/en/latest/bgp.html> · kube-vip static Pod <https://kube-vip.io/docs/installation/static/> · kubeadm HA considerations <https://github.com/kubernetes/kubeadm/blob/main/docs/ha-considerations.md> · k3s datastore <https://docs.k3s.io/datastore> · Cilium BGP control plane <https://docs.cilium.io/en/stable/network/bgp-control-plane/bgp-control-plane/>
- Terraform modules and node images: module structure <https://developer.hashicorp.com/terraform/language/modules/develop/structure> · module sources <https://developer.hashicorp.com/terraform/language/modules/sources> · mocking in tests <https://developer.hashicorp.com/terraform/language/tests/mocking> · OpenTofu state encryption <https://opentofu.org/docs/language/state/encryption/> · CDK synth <https://docs.aws.amazon.com/cdk/v2/guide/ref-cli-cmd-synth.html> · Pulumi state and backends <https://www.pulumi.com/docs/iac/concepts/state-and-backends/> · Packer Docker builder <https://developer.hashicorp.com/packer/integrations/hashicorp/docker/latest/components/builder/docker> · cloud-init first boot <https://docs.cloud-init.io/en/latest/explanation/first_boot.html> · Ansible `raw` <https://docs.ansible.com/projects/ansible/latest/collections/ansible/builtin/raw_module.html>
- Cloud foundations: SCPs <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html> · RCPs <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_rcps.html> · Google Cloud resource hierarchy <https://docs.cloud.google.com/resource-manager/docs/cloud-platform-resource-hierarchy> · Azure management groups <https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ready/landing-zone/design-area/resource-org-management-groups> · Pod Identity target roles <https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html> · EKS endpoint access <https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html> · EKS private clusters <https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html> · AKS private clusters <https://learn.microsoft.com/en-us/azure/aks/private-clusters>
- GKE and AKS for EKS engineers: Autopilot overview <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-overview> · Autopilot security <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security> · node pool upgrade strategies <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-pool-upgrade-strategies> · Cilium Gateway API (v1.20) <https://docs.cilium.io/en/v1.20/network/servicemesh/gateway-api/gateway-api/> · AKS Azure CNI Overlay <https://learn.microsoft.com/en-us/azure/aks/concepts-network-azure-cni-overlay> · Azure RBAC for AKS <https://learn.microsoft.com/en-us/azure/aks/manage-azure-rbac> · AKS local accounts <https://learn.microsoft.com/en-us/azure/aks/local-accounts> · azurerm 5.0 upgrade guide <https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/guides/5.0-upgrade-guide.html.markdown>
- CI to cloud federation and cost data: GitHub OIDC in Google Cloud <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-google-cloud-platform> · GitHub OIDC in Azure <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-azure> · FOCUS specification <https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS_Spec/releases> · FOCUS sample data <https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS-Sample-Data> · DuckDB <https://duckdb.org/docs/2.0/installation.html>

Standout articles:
- Karpenter consolidation deep-dive: <https://aws.amazon.com/blogs/containers/optimizing-your-kubernetes-compute-costs-with-karpenter-consolidation/>
- "Kubernetes Networking on AWS" (the canonical VPC-CNI / IP-density walkthrough): <https://aws.amazon.com/blogs/containers/amazon-vpc-cni-increases-pods-per-node-limits/>
- Pod Security Admission graduated to stable (PSA context): <https://kubernetes.io/blog/2022/08/25/pod-security-admission-stable/>. For cloud pod identity, see the provider docs above.

---

## Part 11: Advanced Production Patterns

Admission webhooks, operator development (build, not consume), APF, service
mesh, secrets at scale, multi-cluster fleets, chaos engineering, HA control
plane / etcd ops, performance & scalability, platform engineering, secret
delivery patterns, PKI and workload identity, a CRD API that lasts, controller
engineering and testing, the platform API with compositions and kro, partitions,
pauses and fencing, controllers for external systems, and a stateful operator.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Admission webhooks](../11-advanced-production-patterns/01-admission-webhooks.md) | R ch.8 (Admission Control) | KP ch.25 (Secure Configuration); official docs (webhooks, VAP) |
| [02: Operator development](../11-advanced-production-patterns/02-operator-development.md) | KP ch.27 (Controller) + KP ch.28 (Operator) | R ch.11 (Building Platform Services); Kubebuilder Book |
| [03: API Priority and Fairness](../11-advanced-production-patterns/03-api-priority-and-fairness.md) | official docs (APF) | R ch.1 (Path to Production) (control-plane context) |
| [04: Service mesh](../11-advanced-production-patterns/04-service-mesh.md) | R ch.6 (Service Routing) + R ch.10 (Identity) | KP ch.13 (Service Discovery); Istio / Linkerd / SPIFFE docs |
| [05: Secrets at scale](../11-advanced-production-patterns/05-secrets-at-scale.md) | R ch.7 (Secret Management) | KP ch.25 (Secure Configuration); ESO + Vault docs |
| [06: Multi-cluster and fleet](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) | R ch.2 (Deployment Models) + R ch.12 (Multitenancy) | A ch.10 (Applications at Scale: App-of-Apps, ApplicationSet); Cilium ClusterMesh docs; AWS cell-based architecture guidance and the shuffle sharding article |
| [07: Chaos engineering](../11-advanced-production-patterns/07-chaos-engineering.md) | R ch.14 (Application Considerations) | KP ch.10 (Singleton Service); Chaos Mesh docs |
| [08: HA control plane and etcd](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) | R ch.2 (Deployment Models) | official docs (etcd, kubeadm HA); etcd metrics; tc-netem manual |
| [09: Performance and scalability](../11-advanced-production-patterns/09-performance-and-scalability.md) | R ch.9 (Observability) | KP ch.6 (Automated Placement); Cilium / kube-proxy docs |
| [10: Platform engineering](../11-advanced-production-patterns/10-platform-engineering.md) | R ch.11 (Building Platform Services) | KP ch.28 (Operator); Crossplane / Backstage docs |
| [11: Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit](../11-advanced-production-patterns/11-secret-delivery-patterns.md) | R ch.7 (Secret Management) | KP ch.25 (Secure Configuration); SOPS, Sealed Secrets, Secrets Store CSI and Vault Transit docs |
| [12: PKI and workload identity: cert-manager, SPIFFE and SPIRE](../11-advanced-production-patterns/12-pki-and-workload-identity.md) | official docs (cert-manager, SPIRE) | X509-SVID and JWT-SVID standards; PodCertificateRequest reference; OWASP Non-Human Identities Top 10 |
| [13: A CRD API that lasts: validation, versions and storage migration](../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md) | official docs (CustomResourceDefinitions, CRD versioning, storage version migration) | R ch.11 (Building Platform Services); KEP-4008 and KEP-4192; Kubernetes API conventions |
| [14: Controller engineering and testing](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) | Kubebuilder Book; controller-runtime | official docs and READMEs (Chainsaw, kubeconform, setup-envtest, client-go); Kubernetes blog on controller staleness; client-go leaderelection; Lease API reference; Kleppmann, "How to do distributed locking" |
| [15: The platform API: compositions, kro and self-service inference](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md) | KP ch.27 (Controller) + KP ch.28 (Operator) | Crossplane, kro and Score docs; CNCF Platforms White Paper |
| [16: Partitions, pauses and fencing: testing a distributed system on kind](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md) | Kleppmann, *Designing Data-Intensive Applications* (the trouble with distributed systems; consistency) | Jepsen analysis of etcd 3.4.3; Kleppmann, "How to do distributed locking"; Porcupine; etcd API guarantees; Chaos Mesh network chaos docs |
| [17: Controllers for external systems](../11-advanced-production-patterns/17-controllers-for-external-systems.md) | Kubebuilder Book; controller-runtime | official docs (finalizers, API conventions; ACK, Config Connector, Azure Service Operator and Crossplane managed resources); Idempotency-Key header draft; RFC 9110 |
| [18: A stateful operator: membership, quorum and upgrades](../11-advanced-production-patterns/18-a-stateful-operator.md) | Kleppmann, *Designing Data-Intensive Applications* 1e ch.9 (Consistency and Consensus); etcd runtime reconfiguration and learner design | Hausenblas and Schimanski, *Programming Kubernetes* (the controller chapters); etcd upgrade 3.6 to 3.7 and FAQ; Kubernetes PodDisruptionBudget task page |

Official docs:
- Admission control: <https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/> · Dynamic admission webhooks: <https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/> · ValidatingAdmissionPolicy: <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>
- Kubebuilder Book: <https://book.kubebuilder.io/> · controller-runtime: <https://pkg.go.dev/sigs.k8s.io/controller-runtime> · Operator SDK: <https://sdk.operatorframework.io/docs/>
- API Priority and Fairness: <https://kubernetes.io/docs/concepts/cluster-administration/flow-control/>
- Istio: <https://istio.io/latest/docs/> · Istio Ambient: <https://istio.io/latest/docs/ambient/> · Linkerd: <https://linkerd.io/2/overview/> · SPIFFE/SPIRE: <https://spiffe.io/docs/>
- External Secrets Operator: <https://external-secrets.io/latest/> · Vault on Kubernetes: <https://developer.hashicorp.com/vault/docs/platform/k8s> · CSI Secrets Store driver: <https://secrets-store-csi-driver.sigs.k8s.io/>
- Argo CD ApplicationSet: <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/> · Karmada: <https://karmada.io/docs/> · Cluster API: <https://cluster-api.sigs.k8s.io/>
- Cilium ClusterMesh (v1.20): setup <https://docs.cilium.io/en/v1.20/network/clustermesh/setup/index.html> · global services <https://docs.cilium.io/en/v1.20/network/clustermesh/global-services/> · affinity <https://docs.cilium.io/en/v1.20/network/clustermesh/affinity/> · policy <https://docs.cilium.io/en/v1.20/network/clustermesh/policy/> · MCS API <https://docs.cilium.io/en/v1.20/network/clustermesh/mcsapi/> · KEP-1645 <https://github.com/kubernetes/enhancements/blob/master/keps/sig-multicluster/1645-multi-cluster-services-api/README.md>
- Chaos Mesh: <https://chaos-mesh.org/docs/> · Litmus: <https://docs.litmuschaos.io/> · Principles of Chaos Engineering: <https://principlesofchaos.org/>
- etcd operations: <https://etcd.io/docs/latest/op-guide/> · etcd backup/restore: <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/>
- Cilium: <https://docs.cilium.io/> · kube-proxy IPVS: <https://kubernetes.io/docs/reference/networking/virtual-ips/> · API server scalability: <https://kubernetes.io/docs/setup/best-practices/cluster-large/>
- CRDs: <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/> · CRD versioning <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/> · storage version migration <https://kubernetes.io/docs/tasks/manage-kubernetes-objects/storage-version-migration/>
- Controller testing: Chainsaw <https://kyverno.github.io/chainsaw/latest/> · kubeconform <https://github.com/yannh/kubeconform/blob/v0.8.0/Readme.md> · setup-envtest <https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/tools/setup-envtest/README.md> · client-go <https://github.com/kubernetes/client-go>
- Platform APIs: Crossplane compositions <https://docs.crossplane.io/latest/composition/compositions/> · kro <https://github.com/kubernetes-sigs/kro> · Score <https://docs.score.dev/> · CNCF Platforms White Paper <https://tag-app-delivery.cncf.io/whitepapers/platforms/>
- Crossplane: <https://docs.crossplane.io/> · Backstage: <https://backstage.io/docs/overview/what-is-backstage> · Team Topologies: <https://teamtopologies.com/>
- SOPS: <https://github.com/getsops/sops> · age <https://github.com/FiloSottile/age/blob/main/README.md> · Sealed Secrets <https://github.com/bitnami/sealed-secrets/blob/main/README.md> · Encryption at rest <https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/> · Secrets Store CSI sync <https://secrets-store-csi-driver.sigs.k8s.io/topics/sync-as-kubernetes-secret> · Vault Transit <https://developer.hashicorp.com/vault/docs/secrets/transit>
- cert-manager: <https://cert-manager.io/docs/> · SPIRE concepts <https://spiffe.io/docs/latest/spire-about/spire-concepts/> · X509-SVID <https://github.com/spiffe/spiffe/blob/main/standards/X509-SVID.md> · JWT-SVID <https://github.com/spiffe/spiffe/blob/main/standards/JWT-SVID.md> · PodCertificateRequest v1 <https://kubernetes.io/docs/reference/kubernetes-api/certificates/pod-certificate-request-v1/> · OWASP Non-Human Identities Top 10 <https://owasp.github.io/www-project-non-human-identities-top-10/2025/top-10-2025>
- Partitions, pauses and fencing: Jepsen on etcd 3.4.3 <https://jepsen.io/analyses/etcd-3.4.3> · Kleppmann on distributed locking <https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html> · Porcupine <https://github.com/anishathalye/porcupine> · etcd API guarantees <https://etcd.io/docs/v3.6/learning/api_guarantees/> · Chaos Mesh network chaos <https://chaos-mesh.org/docs/simulate-network-chaos-on-kubernetes/>
- Controllers for external systems: finalizers <https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/> · API conventions <https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md> · ACK deletion policy <https://aws-controllers-k8s.github.io/community/docs/user-docs/deletion-policy/> · Config Connector <https://docs.cloud.google.com/config-connector/docs/how-to/managing-deleting-resources> · Azure Service Operator adoption <https://azure.github.io/azure-service-operator/guide/adoption> · Crossplane managed resources <https://docs.crossplane.io/latest/managed-resources/managed-resources/> · Idempotency-Key draft <https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/>
- A stateful operator: etcd runtime reconfiguration <https://etcd.io/docs/v3.6/op-guide/runtime-configuration/> · learner design <https://etcd.io/docs/v3.6/learning/design-learner/> · upgrade 3.6 to 3.7 <https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/> · etcd FAQ <https://etcd.io/docs/v3.6/faq/> · configure a PodDisruptionBudget <https://kubernetes.io/docs/tasks/run-application/configure-pdb/>
- Cells, leases and etcd latency: AWS cell-based architecture <https://docs.aws.amazon.com/wellarchitected/latest/reducing-scope-of-impact-with-cell-based-architecture/what-is-a-cell-based-architecture.html> · shuffle sharding <https://builder.aws.com/content/3F06NpJ8YeoIGP8VHTw4n81pFn8/workload-isolation-using-shuffle-sharding> · client-go leaderelection <https://github.com/kubernetes/client-go/blob/v0.37.2/tools/leaderelection/leaderelection.go> · Lease API <https://kubernetes.io/docs/reference/kubernetes-api/cluster-resources/lease-v1/> · tc-netem <https://man7.org/linux/man-pages/man8/tc-netem.8.html>

Standout articles:
- "The Operator Pattern" original CoreOS post: <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/> (the official write-up)
- Istio ambient announcement / architecture overview: <https://istio.io/latest/blog/2022/introducing-ambient-mesh/>
- Manuel Pais on Internal Developer Platforms / Team Topologies - <https://teamtopologies.com/key-concepts>
- "Principles of Chaos Engineering": <https://principlesofchaos.org/>
- Kelsey Hightower, "Kubernetes The Hard Way" (for control-plane internals you can map onto HA): <https://github.com/kelseyhightower/kubernetes-the-hard-way>

---

## Part 12: Kubernetes for Machine Learning

ML workload taxonomy, GPUs and accelerators, batch / gang scheduling,
distributed training, notebooks, model serving (KServe), pipelines (Argo
Workflows / Kubeflow Pipelines), ML platform / cost / MLOps capstone, securing
LLM serving and the model supply chain, securing agents and MCP servers,
Dynamic Resource Allocation and the device plugin API, GPU fleet operations,
operating an inference engine, inference autoscaling and cold start, inference
routing and multi-host serving, sharing a GPU fleet, serving a model on
several GPUs, releasing and metering an LLM service, planning a serving fleet,
bringing a GPU node into service, training that survives failure, collectives
and the GPU fabric, Ray on Kubernetes, observing training and GPU efficiency,
and placing and feeding large training jobs.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Why ML on Kubernetes](../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md) | KP ch.7 (Batch Job) + ch.29 (Elastic Scale) | R ch.11 (Building Platform Services); official docs (workloads) |
| [02: GPUs and accelerators](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) | official docs (device plugins, scheduling GPUs) | NVIDIA GPU Operator docs; KP ch.6 (Automated Placement) |
| [03: Batch and gang scheduling](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md) | KP ch.7 (Batch Job) + KP ch.6 (Automated Placement) | Kueue docs; JobSet docs; Volcano docs |
| [04: Distributed training](../12-kubernetes-for-machine-learning/04-distributed-training.md) | KP ch.7 (Batch Job) | Kubeflow Training Operator docs; KubeRay / Ray Train docs |
| [05: Notebooks and interactive ML](../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md) | R ch.4 (Container Storage) (PVC-backed dev envs) | JupyterHub z2jh docs; Kubeflow Notebooks |
| [06: Model serving and inference](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md) | R ch.14 (Application Considerations) + KP ch.29 (Elastic Scale) | KServe docs; Seldon Core docs; Triton docs |
| [07: ML pipelines and workflows](../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md) | A (workflow patterns from Argo) | Argo Workflows / Argo Events docs; Kubeflow Pipelines docs |
| [08: ML platform, cost, and MLOps capstone](../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md) | R ch.11 (Building Platform Services) + R ch.12 (Multitenancy) | KP ch.28 (Operator); MLflow docs; OpenCost docs |
| [09: Securing LLM serving and the model supply chain](../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md) | OWASP LLM02, LLM03 and LLM10; R ch.12 (Multitenancy) | vLLM security guide; Sigstore model-transparency; picklescan and ModelScan docs |
| [10: Securing agents and MCP servers](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) | MCP specification, revision 2026-07-28 (authorization, transports) | OWASP LLM06 Excessive Agency and Top 10 for Agentic Applications; Cilium DNS-based policy docs |
| [11: Dynamic Resource Allocation in depth and the device plugin API](../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md) | official docs (device plugins, dynamic resource allocation) | Kubernetes v1.37 DRA updates post; DRA device taints docs; kubelet device manager source at v1.37.0 |
| [12: GPU fleet operations: node health, multi-NIC Pods and all-reduce](../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md) | Google SRE Book ch.6 (Monitoring Distributed Systems) | node-problem-detector docs; NVIDIA Xid error docs; dcgm-exporter releases; multus-cni docs; NCCL environment variables |
| [13: Operating an inference engine: vLLM, its metrics and load tests](../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md) | SRE Workbook, Alerting on SLOs | PagedAttention paper (arXiv 2309.06180); vLLM metrics design document; llm-d inference simulator docs; k6 thresholds |
| [14: Autoscaling and cold start for inference](../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md) | official docs (Horizontal Pod Autoscaling, image volumes, startup probes) | KEDA ScaledObject and scaling jobs docs; prometheus-adapter; Spegel, Dragonfly and Fluid docs; Knative scale to zero |
| [15: Inference routing under load and multi-host serving](../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md) | R ch.12 (Multitenancy) + KP ch.12 (Stateful Service) | Gateway API Inference Extension docs; llm-d-router operations guide; LeaderWorkerSet docs; vLLM parallelism and scaling docs |
| [16: Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue](../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md) | KP ch.2 (Predictable Demands) | Kueue docs (ClusterQueue, preemption, fair sharing, ProvisioningRequest, MultiKueue); Kubernetes PodGroup API docs |
| [17: Serving a model on several GPUs: memory, parallelism and OOM triage](../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md) | Google SRE Book ch.12 (Effective Troubleshooting) | Megatron-LM paper (arXiv 1909.08053); PTD-P paper (arXiv 2104.04473); vLLM parallelism and scaling docs; JAX Scaling Book, All About Transformer Inference; Llama 3 paper (arXiv 2407.21783); NVIDIA MIG user guide |
| [18: Releasing and metering an LLM service: gated rollouts, adapters and token budgets](../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md) | SRE Workbook ch.16 (Canarying Releases) | Gateway API HTTP request mirroring guide; Agent Router (formerly Envoy AI Gateway) usage-based rate limiting docs; llm-d inference simulator configuration; Kubernetes Pod termination docs |
| [19: Planning an LLM serving fleet: capacity, cost, start-up, engines and disaggregation](../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md) | Harchol-Balter, Performance Modeling and Design of Computer Systems (Little's law) | vLLM v0.35.0 release notes; llm-d inference simulator; LMCache, NIXL and Mooncake docs; KServe local model cache docs; Azure Retail Prices API; NVIDIA TensorRT-LLM performance overview |
| [20: Bringing a GPU node into service: drivers, toolkit, acceptance and sharing](../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md) | KP ch.28 (Operator) + KP ch.2 (Predictable Demands) | NVIDIA GPU Operator security, MIG and precompiled driver pages; NVIDIA Container Toolkit CDI support and specialized Docker pages; DCGM diagnostics docs; nccl-tests notes; Kubernetes taints and extended resources docs; Kueue ResourceFlavor and ClusterQueue docs |
| [21: Training that survives failure: restarts, checkpoints and training goodput](../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md) | Young (1974) and Daly (2006) on the checkpoint interval | ZeRO paper (arXiv 1910.02054); Llama 3 paper (arXiv 2407.21783); JobSet failure policy; Kubeflow Trainer docs; Kueue TrainJob page; PyTorch elastic and distributed checkpoint docs |
| [22: Collectives, parallelism and the GPU fabric: the arithmetic and the Pod](../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md) | Megatron-LM PTD-P paper (arXiv 2104.04473) | ZeRO paper; PaLM paper (arXiv 2204.02311); Llama 3 paper; nccl-tests PERFORMANCE.md; NCCL environment variables; Google SRE Book ch.12 (Effective Troubleshooting) |
| [23: Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue](../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md) | Moritz et al., "Ray: A Distributed Framework for Emerging AI Applications" (OSDI 2018) | KubeRay v1.8.0 release notes and API reference; Kueue docs (RayJob, RayCluster, RayService); Ray token authentication; Ray Train fault tolerance; GCS fault tolerance on KubeRay |
| [24: Observing training and GPU efficiency: step time, stragglers, hangs and idle GPUs](../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md) | Google SRE Book ch.6 (Monitoring Distributed Systems) | Prometheus rule unit testing; PyTorch distributed and Flight Recorder tutorial; DCGM field IDs; PaLM paper; tc-netem manual |
| [25: Placing and feeding large training jobs: topology-aware gangs and data](../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md) | Kueue docs (Topology Aware Scheduling); KEP 2724 | EKS ML workload topology; GKE topology-aware scheduling; NVIDIA Topograph; PyTorch DataLoader; MLPerf Storage |

Official docs:
- Scheduling GPUs / device plugins: <https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/> · <https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/> · <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/>
- DRA and the device manager: how DRA works <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/how-dra-works/> · DRA API <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/> · device taints <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/device-taints/> · feature gates <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/> · Kubernetes v1.37 DRA updates <https://kubernetes.io/blog/2026/09/03/kubernetes-v1-37-dra-updates/>
- GPU fleet operations: node-problem-detector <https://github.com/kubernetes/node-problem-detector#problem-daemon> · extended resources on nodes <https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/> · NVIDIA Xid errors <https://docs.nvidia.com/deploy/xid-errors/working-with-xid-errors.html> · Xid catalog <https://docs.nvidia.com/deploy/xid-errors/analyzing-xid-catalog.html> · dcgm-exporter releases <https://github.com/NVIDIA/dcgm-exporter/releases> · multus-cni <https://github.com/k8snetworkplumbingwg/multus-cni> · NCCL environment variables <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- Inference engines: PagedAttention <https://arxiv.org/abs/2309.06180> · vLLM v0.35.0 metrics design <https://github.com/vllm-project/vllm/blob/v0.35.0/docs/design/metrics.md> · llm-d inference simulator <https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md> · k6 thresholds <https://grafana.com/docs/k6/latest/using-k6/thresholds/> · vLLM parallelism and scaling <https://docs.vllm.ai/en/latest/serving/parallelism_scaling/>
- Inference autoscaling: Horizontal Pod Autoscaling <https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/> · image volumes <https://kubernetes.io/docs/tasks/configure-pod-container/image-volumes/> · startup probes <https://kubernetes.io/docs/concepts/configuration/liveness-readiness-startup-probes/> · KEDA ScaledObject <https://keda.sh/docs/2.21/reference/scaledobject-spec/> · scaling jobs <https://keda.sh/docs/2.21/concepts/scaling-jobs/> · prometheus-adapter <https://github.com/kubernetes-sigs/prometheus-adapter> · Spegel <https://spegel.dev/docs/overview/> · Dragonfly <https://d7y.io/docs/> · Fluid <https://fluid-cloudnative.github.io/> · KEDA HTTP add-on <https://github.com/kedacore/http-add-on> · Knative scale to zero <https://knative.dev/docs/serving/autoscaling/scale-to-zero/>
- Inference routing and multi-host serving: Gateway API Inference Extension <https://gateway-api-inference-extension.sigs.k8s.io/> · llm-d-router operations guide <https://github.com/llm-d/llm-d-router/blob/v1.1.0/docs/operations.md> · LeaderWorkerSet <https://lws.sigs.k8s.io/docs/>
- Sharing a GPU fleet: Kueue ClusterQueue <https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/> · preemption <https://kueue.sigs.k8s.io/docs/concepts/preemption/> · fair sharing <https://kueue.sigs.k8s.io/docs/concepts/fair_sharing/> · admission fair sharing <https://kueue.sigs.k8s.io/docs/concepts/admission_fair_sharing/> · ProvisioningRequest <https://kueue.sigs.k8s.io/docs/concepts/admission_check/provisioning_request/> · MultiKueue <https://kueue.sigs.k8s.io/docs/concepts/multikueue/> · PodGroup API <https://kubernetes.io/docs/concepts/workloads/podgroup-api/> · workload-aware scheduling in 1.37 <https://kubernetes.io/blog/2026/09/08/kubernetes-v1-37-advancing-workload-aware-scheduling/>
- Serving a model on several GPUs: Megatron-LM <https://arxiv.org/abs/1909.08053> · PTD-P <https://arxiv.org/abs/2104.04473> · vLLM parallelism and scaling <https://github.com/vllm-project/vllm/blob/v0.35.0/docs/serving/parallelism_scaling.md> · vLLM optimization <https://github.com/vllm-project/vllm/blob/v0.35.0/docs/configuration/optimization.md> · JAX Scaling Book <https://jax-ml.github.io/scaling-book/inference> · Llama 3 paper <https://arxiv.org/abs/2407.21783> · supported MIG profiles <https://docs.nvidia.com/datacenter/tesla/mig-user-guide/supported-mig-profiles.html> · assign memory resources <https://kubernetes.io/docs/tasks/configure-pod-container/assign-memory-resource/> · Pod Security Standards <https://kubernetes.io/docs/concepts/security/pod-security-standards/>
- Releasing and metering an LLM service: Gateway API request mirroring <https://gateway-api.sigs.k8s.io/guides/http-request-mirroring/> · Agent Router (formerly Envoy AI Gateway) usage-based rate limiting <https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/usage-based-ratelimiting.md> · llm-d inference simulator configuration <https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md> · Pod termination <https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/> · Canarying Releases <https://sre.google/workbook/canarying-releases/>
- Planning an LLM serving fleet: vLLM v0.35.0 release notes <https://github.com/vllm-project/vllm/releases/tag/v0.35.0> · llm-d inference simulator <https://github.com/llm-d/llm-d-inference-sim> · LMCache <https://github.com/LMCache/LMCache> · NIXL <https://github.com/ai-dynamo/nixl> · Mooncake <https://github.com/kvcache-ai/Mooncake> · KServe local model cache <https://github.com/kserve/website/blob/main/docs/model-serving/generative-inference/modelcache/localmodel.md> · Azure Retail Prices API <https://prices.azure.com/api/retail/prices> · TensorRT-LLM performance overview <https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html>
- Bringing a GPU node into service: GPU Operator security <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/security.html> · GPU Operator MIG <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-operator-mig.html> · precompiled drivers <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/precompiled-drivers.html> · Container Toolkit CDI support <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/cdi-support.html> · specialized Docker <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html> · DCGM diagnostics <https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html> · nccl-tests notes <https://github.com/NVIDIA/nccl-tests/blob/master/doc/PERFORMANCE.md> · MIG getting started <https://docs.nvidia.com/datacenter/tesla/mig-user-guide/getting-started-with-mig.html> · taints <https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/> · extended resources on a node <https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/> · Kueue ResourceFlavor <https://kueue.sigs.k8s.io/docs/concepts/resource_flavor/>
- NVIDIA GPU Operator: <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/> · Node Feature Discovery: <https://kubernetes-sigs.github.io/node-feature-discovery/stable/get-started/> · DCGM Exporter: <https://github.com/NVIDIA/dcgm-exporter>
- Kueue: <https://kueue.sigs.k8s.io/docs/> · JobSet: <https://jobset.sigs.k8s.io/docs/> · Volcano: <https://volcano.sh/en/docs/>
- Kubeflow: <https://www.kubeflow.org/docs/> · Kubeflow Training Operator: <https://www.kubeflow.org/docs/components/training/> · Katib: <https://www.kubeflow.org/docs/components/katib/> · Kubeflow Notebooks: <https://www.kubeflow.org/docs/components/notebooks/> · Kubeflow Pipelines: <https://www.kubeflow.org/docs/components/pipelines/>
- Ray: <https://docs.ray.io/> · KubeRay: <https://docs.ray.io/en/latest/cluster/kubernetes/index.html>
- JupyterHub Zero-to-JupyterHub: <https://z2jh.jupyter.org/en/stable/> · KubeSpawner: <https://jupyterhub-kubespawner.readthedocs.io/>
- KServe - <https://kserve.github.io/website/> · Seldon Core - <https://github.com/SeldonIO/seldon-core> · NVIDIA Triton - <https://docs.nvidia.com/deeplearning/triton-inference-server/user-guide/docs/>
- Argo Workflows: <https://argo-workflows.readthedocs.io/> · Argo Events: <https://argoproj.github.io/argo-events/> · Tekton Pipelines: <https://tekton.dev/docs/pipelines/>
- MLflow - <https://mlflow.org/docs/latest/> · OpenCost - <https://www.opencost.io/docs/> · Alibi-Detect - <https://github.com/SeldonIO/alibi-detect> · Evidently - <https://docs.evidentlyai.com/>
- OWASP LLM02 <https://genai.owasp.org/llmrisk/llm022025-sensitive-information-disclosure/> · LLM03 <https://genai.owasp.org/llmrisk/llm032025-supply-chain/> · LLM10 <https://genai.owasp.org/llmrisk/llm102025-unbounded-consumption/> · vLLM security guide <https://docs.vllm.ai/en/latest/usage/security/> · Sigstore model-transparency <https://github.com/sigstore/model-transparency> · OpenSSF model signing spec <https://github.com/ossf/model-signing-spec> · ProtectAI ModelScan <https://github.com/protectai/modelscan>
- MCP specification, authorization: <https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization> · OWASP LLM06 Excessive Agency <https://genai.owasp.org/llmrisk/llm062025-excessive-agency/> · OWASP Top 10 for Agentic Applications 2026 <https://genai.owasp.org/top-10-for-agentic-applications-2026/> · Cilium layer 3 policy <https://docs.cilium.io/en/stable/security/policy/layer3/>
- Training that survives failure: JobSet failure policy <https://jobset.sigs.k8s.io/docs/tasks/failure_policy/> · Kubeflow Trainer <https://trainer.kubeflow.org/en/latest/> · Kueue TrainJobs <https://kueue.sigs.k8s.io/docs/tasks/run/trainjobs/> · PyTorch elastic <https://docs.pytorch.org/docs/2.15/elastic/run.html> · distributed checkpoint <https://docs.pytorch.org/docs/2.15/distributed.checkpoint.html> · ZeRO <https://arxiv.org/abs/1910.02054> · Llama 3 <https://arxiv.org/abs/2407.21783>
- Collectives and the GPU fabric: PTD-P <https://arxiv.org/abs/2104.04473> · PaLM <https://arxiv.org/abs/2204.02311> · nccl-tests PERFORMANCE.md <https://raw.githubusercontent.com/NVIDIA/nccl-tests/master/doc/PERFORMANCE.md> · NCCL environment variables <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- Ray on Kubernetes: Ray paper <https://arxiv.org/abs/1712.05889> · KubeRay v1.8.0 <https://github.com/ray-project/kuberay/releases/tag/v1.8.0> · KubeRay API reference <https://docs.ray.io/en/latest/cluster/kubernetes/references/api.html> · Kueue RayJobs <https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/tasks/run/rayjobs.md> · Ray token authentication <https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/ray-security/token-auth.md> · Ray Train fault tolerance <https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/train/user-guides/fault-tolerance.md> · GCS fault tolerance <https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/gcs-ft.md>
- Observing training: Prometheus rule unit tests <https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/> · PyTorch distributed <https://docs.pytorch.org/docs/2.15/distributed.html> · Flight Recorder tutorial <https://docs.pytorch.org/tutorials/unstable/flight_recorder_tutorial.html> · DCGM field IDs <https://docs.nvidia.com/datacenter/dcgm/latest/dcgm-api/dcgm-api-field-ids.html> · tc-netem <https://man7.org/linux/man-pages/man8/tc-netem.8.html>
- Placing and feeding training jobs: Kueue Topology Aware Scheduling <https://kueue.sigs.k8s.io/docs/concepts/topology_aware_scheduling/> · KEP 2724 <https://github.com/kubernetes-sigs/kueue/tree/v0.21.1/keps/2724-topology-aware-scheduling> · EKS ML workload topology <https://docs.aws.amazon.com/eks/latest/userguide/ml-workload-topology.html> · GKE TAS <https://docs.cloud.google.com/ai-hypercomputer/docs/workloads/schedule-gke-workloads-tas> · NVIDIA Topograph <https://docs.nvidia.com/topograph/reference/node-labels-and-annotations> · PyTorch DataLoader <https://docs.pytorch.org/docs/2.15/data.html> · MLPerf Storage <https://docs.nvidia.com/aistore/blog/mlperf-storage-v3.md>

Standout articles:
- "MLOps: Continuous delivery and automation pipelines in machine learning" (Google Cloud: the L0/L1/L2 maturity model): <https://cloud.google.com/architecture/mlops-continuous-delivery-and-automation-pipelines-in-machine-learning>
- KServe canary rollouts: <https://kserve.github.io/website/latest/modelserving/v1beta1/rollout/canary/>
- Kubeflow Pipelines artifact + metadata model: <https://www.kubeflow.org/docs/components/pipelines/concepts/metadata/>
- Argo Workflows artifacts (input / output, S3 / GCS / PVC): <https://argo-workflows.readthedocs.io/en/latest/walk-through/artifacts/>
- NVIDIA, "Best Practices for GPU-accelerated Kubernetes": <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/overview.html>

---

## Part 13: Grand Capstone: Bookstore Platform v2

The production e-commerce platform: tenancy + multi-region, Keycloak + IRSA +
mesh JWT, CDC-driven search, Kafka outbox payments, edge WAF + rate limiting,
the closed ML loop, three-pillar OTel observability, OpenCost FinOps,
Backstage as the developer portal, and the day-2 runbook / on-call / DR / chaos
discipline.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Bookstore 2.0: from toy to platform](../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md) | R ch.1 (A Path to Production) + R ch.11 (Building Platform Services) | KP ch.28 (Operator); Google SRE Book ch.1 (Introduction) |
| [02: Tenancy and Crossplane onboarding](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md) | R ch.12 (Multitenancy) + R ch.11 (Building Platform Services) | KP ch.28 (Operator); Crossplane docs |
| [03: Multi-region active-active](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md) | R ch.2 (Deployment Models) | A ch.10 (Applications at Scale); CloudNativePG docs; Google SRE Book ch.21 (Handling Overload) |
| [04: Real auth: Keycloak OIDC + IRSA + Istio JWT](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) | R ch.10 (Identity) | KP ch.26 (Access Control); Keycloak docs; Istio security docs |
| [05: Search and product discovery](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) | KP ch.13 (Service Discovery) + KP ch.12 (Stateful Service) | Debezium docs; Strimzi docs; Meilisearch docs |
| [06: Payments and event sourcing](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md) | KP ch.12 (Stateful Service) + D (microservices event flow) | Strimzi docs; Debezium outbox-pattern article (below); Stripe webhooks docs; Apache Kafka 4.3.2 design (message delivery semantics) and producer configs |
| [07: Edge: Istio Gateway + Coraza WAF + rate limiting](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) | R ch.6 (Service Routing) + R ch.8 (Admission Control) (policy posture) | Istio Gateway API docs; Coraza docs; OWASP CRS docs; Envoy Gateway local and global rate limit tasks |
| [08: Real ML loop](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md) | R ch.14 (Application Considerations) (canary) + KP ch.29 (Elastic Scale) | KServe canary docs; MLflow Registry docs; Alibi-Detect docs |
| [09: Observability: OTel + Tempo + Loki + Prometheus + Grafana](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) | R ch.9 (Observability) | Google SRE Book ch.6 (Monitoring Distributed Systems); OpenTelemetry / Tempo / Loki docs |
| [10: Cost: OpenCost per-tenant FinOps](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md) | R ch.12 (Multitenancy) + R ch.13 (Autoscaling) | KP ch.2 (Predictable Demands); OpenCost docs; FinOps Foundation framework |
| [11: Backstage developer portal](../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md) | R ch.11 (Building Platform Services) | KP ch.28 (Operator); Backstage docs; Team Topologies |
| [12: Day-2: runbook + on-call + DR + chaos](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md) | Google SRE Book ch.11 (Being On-Call) + ch.14 (Managing Incidents) + ch.15 (Postmortem Culture) | R ch.14 (Application Considerations); Chaos Mesh docs |

Official docs:
- Keycloak: <https://www.keycloak.org/documentation> · Keycloak realms / clients: <https://www.keycloak.org/docs/latest/server_admin/> · Keycloak Operator (Kubernetes): <https://www.keycloak.org/operator/installation>
- Crossplane - <https://docs.crossplane.io/> · Compositions / XRDs - <https://docs.crossplane.io/latest/composition/> · Crossplane v2 (composition functions) - <https://docs.crossplane.io/latest/>
- CloudNativePG: <https://cloudnative-pg.io/docs/> · `ReplicaCluster` (cross-region): <https://cloudnative-pg.io/documentation/current/replica_cluster/>
- Strimzi: <https://strimzi.io/docs/operators/latest/overview> · `KafkaConnect` / `KafkaConnector`: <https://strimzi.io/docs/operators/latest/configuring#assembly-deployment-configuration-kafka-connect-str>
- Debezium: <https://debezium.io/documentation/reference/stable/> · Postgres connector: <https://debezium.io/documentation/reference/stable/connectors/postgresql.html>
- Meilisearch: <https://www.meilisearch.com/docs> · Meilisearch on Kubernetes: <https://github.com/meilisearch/meilisearch-kubernetes>
- Istio Gateway API: <https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/> · `RequestAuthentication` / `AuthorizationPolicy`: <https://istio.io/latest/docs/tasks/security/authentication/authn-policy/> · <https://istio.io/latest/docs/tasks/security/authorization/>
- Coraza WAF: <https://coraza.io/docs/> · Istio + Coraza Wasm plugin: <https://github.com/corazawaf/coraza-proxy-wasm>
- OWASP Core Rule Set: <https://coreruleset.org/docs/> · OWASP ModSecurity CRS GitHub: <https://github.com/coreruleset/coreruleset>
- MLflow: <https://mlflow.org/docs/latest/> · Model Registry: <https://mlflow.org/docs/latest/model-registry.html>
- KServe: <https://kserve.github.io/website/> · KServe canary rollouts: <https://kserve.github.io/website/latest/modelserving/v1beta1/rollout/canary/>
- Alibi-Detect - <https://github.com/SeldonIO/alibi-detect> · Evidently - <https://docs.evidentlyai.com/>
- OpenTelemetry: <https://opentelemetry.io/docs/> · OTel Collector: <https://opentelemetry.io/docs/collector/> · OTLP: <https://opentelemetry.io/docs/specs/otlp/>
- Grafana Tempo: <https://grafana.com/docs/tempo/latest/> · Grafana Loki: <https://grafana.com/docs/loki/latest/> · Grafana variables: <https://grafana.com/docs/grafana/latest/dashboards/variables/>
- Prometheus Alertmanager (inhibition / routing): <https://prometheus.io/docs/alerting/latest/alertmanager/>
- OpenCost: <https://www.opencost.io/docs/> · OpenCost on Kubernetes: <https://www.opencost.io/docs/installation/install>
- FinOps Foundation framework: <https://www.finops.org/framework/> · FinOps Foundation maturity model: <https://www.finops.org/framework/maturity-model/>
- Backstage: <https://backstage.io/docs/overview/what-is-backstage> · Software Catalog: <https://backstage.io/docs/features/software-catalog/> · Scaffolder: <https://backstage.io/docs/features/software-templates/> · TechDocs: <https://backstage.io/docs/features/techdocs/techdocs-overview>
- Chaos Mesh: <https://chaos-mesh.org/docs/> · Litmus: <https://docs.litmuschaos.io/>
- Stripe sandbox + webhooks: <https://stripe.com/docs/webhooks> · webhook signature verification: <https://stripe.com/docs/webhooks/signatures>
- Kafka and Envoy rate limits: Kafka 4.3.2 design <https://raw.githubusercontent.com/apache/kafka/4.3.2/docs/design/design.md> · producer configs <https://raw.githubusercontent.com/apache/kafka/4.3.2/clients/src/main/java/org/apache/kafka/clients/producer/ProducerConfig.java> · Envoy Gateway global rate limit <https://gateway.envoyproxy.io/docs/tasks/traffic/global-rate-limit/> · local rate limit <https://gateway.envoyproxy.io/docs/tasks/traffic/local-rate-limit/>

Standout articles:
- Google SRE Book: ch.11 "Being On-Call", ch.14 "Managing Incidents", ch.15 "Postmortem Culture: Learning from Failure": <https://sre.google/sre-book/being-on-call/> · <https://sre.google/sre-book/managing-incidents/> · <https://sre.google/sre-book/postmortem-culture/>
- FinOps Foundation: the FinOps framework + maturity model: <https://www.finops.org/framework/>
- Spotify's Backstage adoption story - <https://backstage.spotify.com/blog/> (and the canonical "Spotify Engineering Culture" backstage posts at <https://engineering.atspotify.com/>)
- Debezium outbox-pattern canonical post: <https://debezium.io/blog/2019/02/19/reliable-microservices-data-exchange-with-the-outbox-pattern/>
- Google Cloud Architecture Center - multi-region active-active patterns - <https://cloud.google.com/architecture/disaster-recovery>
- Istio ambient + Coraza WAF - <https://istio.io/latest/blog/> (browse for the WAF + ambient announcements)

---

## Part 14: EKS in Production: A-Z

Terraform state hygiene, EKS version lifecycle, add-on discipline, storage,
log cost, cost guardrails, infrastructure CI/CD + drift, VPC endpoints,
Graviton, GitOps bootstrap, multi-region cloud reality, supply chain in CI,
runtime defense, Velero, Cilium/eBPF, developer experience, and the cross-
region DR + AWS account baseline + 90-day production-readiness runbook
capstone.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Production-grade Terraform state](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md) | R ch.1 (A Path to Production); HashiCorp Terraform S3 backend docs (below) | KP ch.28 (Operator); the canonical "Terraform 1.10 `use_lockfile`" blog (below) |
| [02: EKS cluster lifecycle](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) | R ch.15 (Cluster Operations); AWS EKS Kubernetes Release Calendar (below) | L ch.3; KP ch.3 (Declarative Deployment) |
| [03: EKS add-on management discipline](../14-eks-in-production-a-to-z/03-eks-addon-management.md) | R ch.5 (Pod Networking) + R ch.4 (Container Storage); AWS EKS Add-ons docs (below) | L ch.11; Karpenter-shaped material in R ch.13 (Autoscaling) |
| [04: Storage classes & EBS in production](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md) | R ch.4 (Container Storage); AWS EBS gp2 → gp3 migration blog (below) | L ch.8; KP ch.12 (Stateful Service) |
| [05: Logging & metrics cost discipline](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) | R ch.9 (Observability); AWS CloudWatch pricing (below) | KP ch.2 (Predictable Demands) |
| [06: Cost guardrails](../14-eks-in-production-a-to-z/06-cost-guardrails.md) | R ch.13 (Autoscaling); FinOps Foundation framework + AWS Budgets docs (below) | KP ch.2 (Predictable Demands); OpenCost docs |
| [07: Infrastructure CI/CD + drift detection](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) | R ch.1 (A Path to Production); GitHub Actions OIDC docs + Atlantis docs (below) | D (CI shape); driftctl docs |
| [08: VPC endpoints & egress economics](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) | R ch.5 (Pod Networking); AWS VPC endpoints docs (below) | official AWS PrivateLink docs |
| [09: ARM/Graviton on EKS](../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md) | R ch.13 (Autoscaling); AWS Graviton docs + Docker buildx multi-platform docs (below) | KP ch.2 (Predictable Demands) |
| [10: GitOps bootstrap on a fresh EKS cluster](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md) | A ch.10 (Applications at Scale); Argo CD App-of-Apps blog (below) | A ch.7 (Sync, Diff, Hooks, Waves) |
| [11: Multi-region active-active: cloud reality](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md) | R ch.2 (Deployment Models); AWS Route 53 LBR + Global Accelerator + CloudNativePG `ReplicaCluster` docs (below) | Google SRE Book ch.21 (Handling Overload); Google Cloud multi-region active-active blog |
| [12: Supply chain security in production](../14-eks-in-production-a-to-z/12-supply-chain-security.md) | R ch.8 (Admission Control); Sigstore + cosign + syft + SLSA framework docs (below) | KP ch.25 (Secure Configuration); AWS ECR enhanced scanning docs; Kyverno verifyImages docs |
| [13: Runtime defense & container security](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) | R ch.8 (Admission Control); Falco + Tetragon + AWS GuardDuty for EKS docs (below) | KP ch.26 (Access Control); Google SRE Book ch.20 (Load Balancing) (alert routing analogues) |
| [14: Backup and restore with Velero](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) | R ch.15 (Cluster Operations); Velero docs (below) | L ch.8 (Persistent Volumes); CloudNativePG backup docs |
| [15: Cilium / eBPF on EKS](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) | R ch.5 (Pod Networking); Cilium + Hubble docs (below) | KP ch.24 (Network Segmentation); L ch.11 |
| [16: Developer experience for Kubernetes teams](../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md) | R ch.11 (Building Platform Services); Telepresence + Mirrord + Skaffold + Tilt + Devcontainer docs (below) | KP ch.30 (Image Builder); Spotify Backstage adoption case study (below) |
| [17: Cross-region DR + AWS account baseline + 90-day production-readiness runbook](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md) | Google SRE Book ch.32 "The Evolving SRE Engagement Model"; AWS Config conformance pack + IAM Access Analyzer docs (below) | R ch.1 (A Path to Production); R ch.15 (Cluster Operations) |

Official docs:
- HashiCorp Terraform S3 backend (state + `use_lockfile`): <https://developer.hashicorp.com/terraform/language/settings/backends/s3>
- AWS EKS Kubernetes Release Calendar: <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html> · EKS standard + extended support: <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions-extended.html>
- AWS EKS Add-ons: <https://docs.aws.amazon.com/eks/latest/userguide/eks-add-ons.html> · `resolve_conflicts_on_update` / `_on_create` reference: <https://docs.aws.amazon.com/eks/latest/APIReference/API_UpdateAddon.html>
- AWS EBS gp2 → gp3 migration: <https://aws.amazon.com/blogs/storage/migrate-your-amazon-ebs-volumes-from-gp2-to-gp3-and-save-up-to-20-on-costs/> · gp3 docs: <https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html#gp3-ebs-volume-type>
- AWS CloudWatch pricing: <https://aws.amazon.com/cloudwatch/pricing/> · CloudWatch Logs retention: <https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/SettingLogRetention.html>
- AWS Budgets: <https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html> · Budgets actions: <https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-controls.html>
- FinOps Foundation framework: <https://www.finops.org/framework/> · FinOps maturity model: <https://www.finops.org/framework/maturity-model/>
- infracost: <https://www.infracost.io/docs/> · infracost GitHub Action: <https://github.com/infracost/actions>
- GitHub Actions OIDC for AWS: <https://docs.github.com/en/actions/deployment/security-hardening-your-deployments/configuring-openid-connect-in-amazon-web-services> · `aws-actions/configure-aws-credentials`: <https://github.com/aws-actions/configure-aws-credentials>
- Atlantis (Terraform CI): <https://www.runatlantis.io/docs/> · Atlantis on GitHub: <https://github.com/runatlantis/atlantis>
- driftctl: <https://docs.driftctl.com/> · driftctl on GitHub: <https://github.com/snyk/driftctl>
- AWS VPC endpoints: <https://docs.aws.amazon.com/vpc/latest/privatelink/concepts.html> · Gateway vs Interface endpoints: <https://docs.aws.amazon.com/vpc/latest/privatelink/vpce-gateway.html> · Interface endpoint pricing: <https://aws.amazon.com/privatelink/pricing/>
- AWS Graviton (arm64 EC2): <https://aws.amazon.com/ec2/graviton/> · Graviton Ready software: <https://aws.amazon.com/ec2/graviton/getting-started/>
- Docker buildx multi-platform: <https://docs.docker.com/build/building/multi-platform/> · `docker buildx --platform` reference: <https://docs.docker.com/reference/cli/docker/buildx/build/>
- Argo CD App-of-Apps pattern: <https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/> · App-of-Apps canonical blog: <https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/>
- AWS Route 53 latency-based routing: <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-policy.html#routing-policy-latency> · AWS Global Accelerator: <https://docs.aws.amazon.com/global-accelerator/latest/dg/what-is-global-accelerator.html>
- CloudNativePG cross-region `ReplicaCluster`: <https://cloudnative-pg.io/documentation/current/replica_cluster/>
- Sigstore - <https://docs.sigstore.dev/> · cosign - <https://docs.sigstore.dev/cosign/> · cosign keyless - <https://docs.sigstore.dev/cosign/signing/overview/>
- syft (SBOM): <https://github.com/anchore/syft> · grype (CVE scanner): <https://github.com/anchore/grype>
- SLSA framework: <https://slsa.dev/spec/v1.0/> · SLSA build levels: <https://slsa.dev/spec/v1.0/levels>
- AWS ECR scanning (basic + enhanced): <https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-scanning.html> · enhanced scanning with Inspector: <https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-scanning-enhanced.html>
- Kyverno `verifyImages` - <https://kyverno.io/docs/policy-types/cluster-policy/verify-images/> · Kyverno policy library - <https://kyverno.io/policies/>
- Falco - <https://falco.org/docs/> · Falco setup and the modern eBPF driver - <https://falco.org/docs/setup/>
- Tetragon: <https://tetragon.io/docs/overview/> · Tetragon `TracingPolicy` CRD: <https://tetragon.io/docs/concepts/tracing-policy/>
- AWS GuardDuty for EKS (Audit + Runtime): <https://docs.aws.amazon.com/guardduty/latest/ug/kubernetes-protection.html> · Runtime Monitoring: <https://docs.aws.amazon.com/guardduty/latest/ug/runtime-monitoring.html>
- Velero: <https://velero.io/docs/main/> · Velero on AWS (BSL + VSL + Kopia): <https://velero.io/docs/main/csi/> · Velero schedule: <https://velero.io/docs/main/api-types/schedule/>
- Cilium - <https://docs.cilium.io/en/stable/> · Cilium Helm install - <https://docs.cilium.io/en/stable/installation/k8s-install-helm/> · Hubble observability - <https://docs.cilium.io/en/stable/observability/hubble/>
- Telepresence: <https://www.telepresence.io/docs/latest/quick-start/> · personal intercepts: <https://www.telepresence.io/docs/latest/concepts/intercepts/>
- Mirrord: <https://mirrord.dev/docs/overview/introduction/> · Mirrord mirror + steal modes: <https://mirrord.dev/docs/reference/configuration/#feature-network-incoming>
- Skaffold: <https://skaffold.dev/docs/> · Skaffold sync mode: <https://skaffold.dev/docs/filesync/>
- Tilt: <https://docs.tilt.dev/> · Tiltfile reference: <https://docs.tilt.dev/api.html>
- Devcontainer spec: <https://containers.dev/> · `devcontainer.json` reference: <https://containers.dev/implementors/json_reference/>
- AWS Config conformance packs: <https://docs.aws.amazon.com/config/latest/developerguide/conformance-packs.html>
- IAM Access Analyzer: <https://docs.aws.amazon.com/IAM/latest/UserGuide/what-is-access-analyzer.html>

Standout articles:
- Google SRE Book, ch.32 "The Evolving SRE Engagement Model": <https://sre.google/sre-book/evolving-sre-engagement-model/>
- "Terraform 1.10: native S3 state locking with `use_lockfile`" (HashiCorp release notes): <https://github.com/hashicorp/terraform/releases/tag/v1.10.0> · S3 backend doc note: <https://developer.hashicorp.com/terraform/language/settings/backends/s3#s3-bucket-permissions>
- Spotify's Backstage adoption story (developer-experience case study) - <https://backstage.spotify.com/blog/> · <https://engineering.atspotify.com/>
- "From kubectl to Atlantis: GitOps for Terraform" (Atlantis blog): <https://www.runatlantis.io/blog/>
- "Cilium on EKS in production" (Isovalent blog): <https://isovalent.com/blog/>

---

## Part 15: Day-to-Day Production Operations

The application-side production loop: PR-to-production lifecycle, application
CI/CD, image signing + provenance, multi-environment promotion, production
Vault + ESO secrets, progressive delivery, rollback layer matrix, feature
flags + dark launches, hotfix + breakglass, incident response + on-call,
day-to-day ops cadence, and the first-90-days capstone for a team taking over
production.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: The PR-to-production lifecycle](../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md) | D (microservices delivery shape); R ch.1 (A Path to Production) | A ch.10 (Applications at Scale); Google SRE Book ch.7 (The Evolution of Automation) |
| [02: Application CI/CD pipelines](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) | D (CI/CD shape); GitHub Actions OIDC docs (below) | R ch.1 (A Path to Production); Atlantis docs |
| [03: Image signing and provenance in CI](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) | R ch.8 (Admission Control); Sigstore + cosign docs + SLSA framework (below) | KP ch.25 (Secure Configuration); Kyverno verifyImages docs |
| [04: Multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md) | A ch.7 (Sync, Diff, Hooks, Waves) + A ch.8 (Apps + ApplicationSets); Argo CD `ApplicationSet` docs (below) | R ch.1 (A Path to Production) |
| [05: Production secrets: Vault + ESO + rotation](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) | R ch.7 (Secret Management); HashiCorp Vault + External Secrets Operator docs (below) | KP ch.25 (Secure Configuration); KP ch.20 (Configuration Resource) |
| [06: Progressive delivery in production](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) | A ch.10 (Applications at Scale); Argo Rollouts `AnalysisTemplate` + canary docs (below) | R ch.14 (Application Considerations); Google SRE Book ch.27 (Reliable Product Launches at Scale) |
| [07: Rollback playbook](../15-day-to-day-production-ops/07-rollback-playbook.md) | R ch.15 (Cluster Operations); Velero restore + Postgres PITR (CNPG) + AWS S3 versioning docs (below) | KP ch.3 (Declarative Deployment); A ch.7 (Sync, Diff, Hooks, Waves); PostgreSQL 16 CREATE INDEX, ALTER TABLE and explicit locking; pgroll |
| [08: Feature flags and dark launches](../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md) | R ch.14 (Application Considerations); OpenFeature + Flagsmith / LaunchDarkly / Unleash docs (below) | D (microservices feature toggle shape); Charity Majors "test in production" canon (below) |
| [09: Hotfix workflow and breakglass](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md) | Google SRE Book ch.14 (Managing Incidents); AWS CloudTrail + IAM breakglass docs (below) | R ch.15 (Cluster Operations); R ch.7 (Secret Management) (post-incident rotation) |
| [10: Incident response & on-call](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) | Google SRE Book ch.11 (Being On-Call) + ch.14 (Managing Incidents) + ch.15 (Postmortem Culture); PagerDuty + Incident.io / FireHydrant / Rootly docs (below) | Camille Fournier, *The Manager's Path* (on-call as a team practice) (below) |
| [11: Day-to-day production operations](../15-day-to-day-production-ops/11-day-to-day-production-ops.md) | Google SRE Book ch.16 (Tracking Outages) + ch.17 (Testing for Reliability); AWS Well-Architected Operational Excellence pillar (below) | KP ch.2 (Predictable Demands); R ch.13 (Autoscaling) |
| [12, Capstone: the first 90 days running production](../15-day-to-day-production-ops/12-capstone-first-90-days.md) | Google SRE Book ch.1 (Introduction) + ch.32 (The Evolving SRE Engagement Model); Camille Fournier, *The Manager's Path* (below) | R ch.1 (A Path to Production) |

Official docs:
- HashiCorp Vault: <https://developer.hashicorp.com/vault/docs> · Vault Kubernetes auth method: <https://developer.hashicorp.com/vault/docs/auth/kubernetes> · Vault dynamic database secrets: <https://developer.hashicorp.com/vault/docs/secrets/databases>
- External Secrets Operator: <https://external-secrets.io/latest/> · `ClusterSecretStore` / `SecretStore`: <https://external-secrets.io/latest/api/clustersecretstore/> · `ExternalSecret` CRD: <https://external-secrets.io/latest/api/externalsecret/>
- Argo CD `ApplicationSet`: <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/> · Cluster generator: <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Cluster/>
- Argo Rollouts: <https://argoproj.github.io/argo-rollouts/> · `AnalysisTemplate`: <https://argoproj.github.io/argo-rollouts/features/analysis/> · canary strategy: <https://argoproj.github.io/argo-rollouts/features/canary/> · blue-green strategy: <https://argoproj.github.io/argo-rollouts/features/bluegreen/>
- OpenFeature: <https://openfeature.dev/docs/reference/intro> · OpenFeature spec: <https://openfeature.dev/specification/>
- Flagsmith: <https://docs.flagsmith.com/> · LaunchDarkly: <https://docs.launchdarkly.com/> · Unleash: <https://docs.getunleash.io/>
- PagerDuty support - <https://support.pagerduty.com/> · PagerDuty Events API - <https://developer.pagerduty.com/docs/events-api-v2/overview/>
- Incident.io: <https://incident.io/docs> · FireHydrant: <https://docs.firehydrant.com/> · Rootly: <https://rootly.com/docs>
- Atlassian Statuspage - <https://support.atlassian.com/statuspage/> · Incident management handbook - <https://www.atlassian.com/incident-management/handbook>
- Velero restore: <https://velero.io/docs/main/restore-reference/> · selective restore: <https://velero.io/docs/main/resource-filtering/>
- Postgres point-in-time recovery (CloudNativePG): <https://cloudnative-pg.io/documentation/current/recovery/> · backup config: <https://cloudnative-pg.io/documentation/current/backup/>
- AWS S3 versioning: <https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html> · S3 Batch Operations restore: <https://docs.aws.amazon.com/AmazonS3/latest/userguide/batch-ops.html>
- AWS CloudTrail (audit-log immutability): <https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-log-file-integrity-validation.html> · CloudTrail log file integrity validation: <https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-log-file-integrity-validation-enabling.html>
- AWS Well-Architected Framework, Operational Excellence pillar: <https://docs.aws.amazon.com/wellarchitected/latest/operational-excellence-pillar/welcome.html>
- Prometheus Alertmanager inhibition + routing: <https://prometheus.io/docs/alerting/latest/alertmanager/#inhibition>
- Online schema migrations: PostgreSQL 16 CREATE INDEX <https://www.postgresql.org/docs/16/sql-createindex.html> · ALTER TABLE <https://www.postgresql.org/docs/16/sql-altertable.html> · explicit locking <https://www.postgresql.org/docs/16/explicit-locking.html> · pgroll <https://github.com/xataio/pgroll>

Standout articles:
- Google SRE Book, ch.11 "Being On-Call", ch.14 "Managing Incidents", ch.15 "Postmortem Culture: Learning from Failure": <https://sre.google/sre-book/being-on-call/> · <https://sre.google/sre-book/managing-incidents/> · <https://sre.google/sre-book/postmortem-culture/>
- Charity Majors - "Test in production" canon - <https://charity.wtf/> · "I test in prod" - <https://increment.com/testing/i-test-in-production/>
- Camille Fournier, *The Manager's Path* (O'Reilly): the canonical reference on on-call as a team practice, tech-lead transitions, and incident postmortem culture: <https://www.oreilly.com/library/view/the-managers-path/9781491973882/>
- Incident.io blog on postmortem practice: <https://incident.io/blog/>

---

## Part 18: DevSecOps in practice

Threat modelling, the lifecycle and operating model, maturity and metrics,
vulnerability management, dependency and pipeline attacks, application and API
security, runners and repository governance, secrets practice, posture as code,
and detection engineering. Part 18 leans on standards, specifications and
tool documentation more than on the library, so its primary sources are those,
and the books it cites are named in the table. Each chapter ends with its own
full list.

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Threat modelling as a method](../18-devsecops-practice/01-threat-modelling-as-a-method.md) | Threat Modeling Manifesto; OWASP Threat Modeling Cheat Sheet (below) | Shostack, *Threat Modeling: Designing for Security*; Schneier, "Attack Trees"; FIRST CVSS v4.0 specification |
| [02: The DevSecOps lifecycle and operating model](../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md) | NIST SP 800-207; NIST NCCoE DevSecOps reference model (below) | Skelton and Pais, *Team Topologies*; Google SRE Book ch.15; OWASP Security Champions |
| [03: Maturity, drivers and metrics](../18-devsecops-practice/03-maturity-drivers-and-metrics.md) | DSOMM; OWASP SAMM 2.0; NIST SP 800-218 (below) | DORA metrics guide; EU Cyber Resilience Act reporting |
| [04: Vulnerability management at scale](../18-devsecops-practice/04-vulnerability-management-at-scale.md) | FIRST EPSS; CISA KEV catalog (below) | CISA BOD 26-04; OSV schema; Dependency-Track and DefectDojo docs; Hughes and Robinson, *Effective Vulnerability Management* |
| [05: Dependency attacks and update automation](../18-devsecops-practice/05-dependency-attacks-and-update-automation.md) | R ch.15 (Software Supply Chain); Go modules reference (below) | Renovate and Dependabot docs; OpenSSF Scorecard; Spracklen et al., "We Have a Package for You!" |
| [06: Application security for platform engineers](../18-devsecops-practice/06-application-security-for-platform-engineers.md) | OWASP Top 10:2025; Semgrep docs (below) | OWASP cheat sheets for SQL injection and SSRF; SARIF 2.1.0 |
| [07: API security and DAST beyond the baseline](../18-devsecops-practice/07-api-security-and-dast.md) | OWASP API Security Top 10 2023; RFC 8725 (below) | ZAP Automation Framework; Nuclei and Schemathesis docs |
| [08: The pipeline as a target](../18-devsecops-practice/08-the-pipeline-as-a-target.md) | OWASP Top 10 CI/CD Security Risks; GitHub secure-use guidance (below) | GitHub Security Lab, "Preventing pwn requests"; zizmor and actionlint docs |
| [09: Runners and repository governance on Kubernetes](../18-devsecops-practice/09-runners-and-repository-governance.md) | GitHub docs on ARC runner scale sets (below) | GitHub REST API for Actions permissions and repository rules; Docker engine security |
| [10: Secrets practice: the developer side and leak response](../18-devsecops-practice/10-secrets-practice-and-leak-response.md) | R ch.7 (Secret Management); GitHub push protection docs (below) | KP ch.25 (Secure Configuration); gitleaks and git-filter-repo docs; CWE-798 |
| [11: Posture and compliance as code](../18-devsecops-practice/11-posture-and-compliance-as-code.md) | kube-bench docs; NIST SP 800-218 (below) | Kubescape, Trivy and Prowler Kubernetes docs; AICPA Trust Services Criteria; PCI SSC scoping and segmentation guidance; SAQ D v4.0 |
| [12: Detection engineering and response drills](../18-devsecops-practice/12-detection-engineering-and-response-drills.md) | Falco docs; MITRE ATT&CK for Containers (below) | Falco Talon and Tetragon docs; Stratus Red Team; NIST SP 800-61 Rev. 3 |

Official docs and standards:
- Threat modelling: Threat Modeling Manifesto <https://www.threatmodelingmanifesto.org/> · OWASP Threat Modeling Cheat Sheet <https://cheatsheetseries.owasp.org/cheatsheets/Threat_Modeling_Cheat_Sheet.html> · pytm <https://github.com/OWASP/pytm>
- Operating model: NIST SP 800-207, Zero Trust Architecture <https://csrc.nist.gov/pubs/sp/800/207/final> · NIST NCCoE DevSecOps notional reference model <https://pages.nist.gov/nccoe-devsecops/example-implementation-1-2/notational-reference-model.html> · OWASP Security Champions <https://owasp.github.io/www-project-security-culture/stable/4-Security_Champions>
- Maturity and frameworks: DSOMM <https://github.com/devsecopsmaturitymodel/DevSecOps-MaturityModel> · OWASP SAMM 2.0 <https://owaspsamm.org/model/> · NIST SP 800-218, SSDF <https://csrc.nist.gov/pubs/sp/800/218/final> · DORA metrics <https://dora.dev/guides/dora-metrics/>
- Vulnerability ranking: FIRST EPSS <https://www.first.org/epss/> · FIRST CVSS v4.0 <https://www.first.org/cvss/v4-0/specification-document> · CISA Known Exploited Vulnerabilities <https://www.cisa.gov/known-exploited-vulnerabilities> · OSV schema <https://ossf.github.io/osv-schema/>
- Dependencies: Go modules reference <https://go.dev/ref/mod> · pip secure installs <https://pip.pypa.io/en/stable/topics/secure-installs/> · Renovate <https://docs.renovatebot.com/configuration-options/> · OpenSSF Scorecard <https://github.com/ossf/scorecard>
- Application and API security: OWASP Top 10:2025 <https://top10.owasp.org/2025> · OWASP API Security Top 10 2023 <https://api-security.owasp.org/editions/2023/en/0x11-t10> · RFC 8725, JWT best current practices <https://www.rfc-editor.org/rfc/rfc8725.html> · ZAP Automation Framework <https://www.zaproxy.org/docs/automate/automation-framework/> · Semgrep <https://docs.semgrep.dev/cli-reference>
- Pipelines and runners: OWASP Top 10 CI/CD Security Risks <https://owasp.org/www-project-top-10-ci-cd-security-risks/> · Secure use of GitHub Actions <https://docs.github.com/en/actions/reference/security/secure-use> · ARC runner scale sets <https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/deploy-runner-scale-sets> · zizmor <https://docs.zizmor.sh/audits/>
- Secrets: GitHub push protection <https://docs.github.com/en/code-security/secret-scanning/introduction/about-push-protection> · Docker build secrets <https://docs.docker.com/build/building/secrets/> · git-filter-repo <https://github.com/newren/git-filter-repo/blob/v2.47.0/Documentation/git-filter-repo.txt>
- Posture: kube-bench <https://github.com/aquasecurity/kube-bench/blob/main/docs/running.md> · Kubescape <https://kubescape.io/docs/scanning/> · Trivy Kubernetes target <https://trivy.dev/docs/latest/target/kubernetes/>
- Detection: Falco <https://falco.org/docs/> · Falco Talon <https://falco-talon.github.io/docs/> · Tetragon <https://tetragon.io/docs/> · MITRE ATT&CK, Containers <https://attack.mitre.org/matrices/enterprise/containers/> · NIST SP 800-61 Rev. 3 <https://csrc.nist.gov/pubs/sp/800/61/r3/final>
- Cardholder-data scoping: PCI SSC scoping and segmentation guidance <https://listings.pcisecuritystandards.org/documents/Guidance-PCI-DSS-Scoping-and-Segmentation_v1.pdf> · SAQ D v4.0 <https://listings.pcisecuritystandards.org/documents/PCI-DSS-v4-0-SAQ-D-Service-Provider.pdf>

---

## Part 19: Running Kubernetes yourself

The kubelet, cgroups, the container runtime, node maintenance, control-plane
failures, etcd backup and restore, upgrades you run, and clusters as Cluster
API objects, worked on kind nodes. Part 19 cites the Kubernetes reference
pages, the kernel documentation and the etcd and containerd projects more than
the library, so its primary sources are those, and the books it cites are
named in the table. Each chapter ends with its own full list. Start with the
[Part 19 overview](../19-running-kubernetes-yourself/README.md).

| Guide chapter | Primary | Secondary |
|---|---|---|
| [01: Kubelet configuration, eviction and node resource managers](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md) | official docs (KubeletConfiguration reference, node-pressure eviction) | L (resource-management material); KP ch.2 (Predictable Demands); official docs (reserving compute resources, CPU management policies) |
| [02: cgroups v2, CPU throttling and pressure stall information](../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md) | kernel docs (cgroup v2, CFS bandwidth control, PSI) | official docs (Kubernetes on cgroups, Pod QoS, swap memory management); Go 1.25 release notes, the `runtime` package and the Go GC guide |
| [03: The Pod start path, the container runtime and node debugging](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md) | official docs (Pod lifecycle, images, debugging a running Pod, crictl) | containerd registry docs; OCI runtime spec; CNI specification; Kubernetes process ID limiting and the kubelet configuration file |
| [04: Node maintenance, failure and replacement](../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md) | official docs (node shutdown, API-initiated eviction) | R ch.14 (Application Considerations); KP ch.12 (Stateful Service); kured docs |
| [05: Control-plane failure drills](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md) | official docs (kubeadm certificates, health checks, etcd maintenance) | R ch.9 (Observability); component z-pages (KEP-4827, KEP-4828) |
| [06: etcd and control-plane state: keyspace, backup, restore and rebuild](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md) | R ch.2 (Deployment Models); official docs (operating etcd clusters, etcd recovery) | official docs (encrypting data at rest); age README; etcd hardware recommendations and FAQ; fio HOWTO |
| [07: Upgrades you run: kubeadm, certificates, skew and removed APIs](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md) | R ch.2 (Deployment Models); official docs (version skew policy, upgrading kubeadm clusters) | official docs (compatibility version, deprecated API migration guide); pluto and kube-no-trouble |
| [08: Clusters as objects: Cluster API and ClusterClass](../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md) | R ch.2 (Deployment Models); official docs (The Cluster API Book, quick start) | official docs (operating a ClusterClass-based cluster, cluster autoscaling, health checking, upgrading a cluster) |

Official docs:
- Kubelet and node resources: <https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/> · <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/> · <https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/> · <https://kubernetes.io/docs/tasks/administer-cluster/cpu-management-policies/>
- cgroups and pressure: <https://docs.kernel.org/admin-guide/cgroup-v2.html> · <https://docs.kernel.org/scheduler/sched-bwc.html> · <https://docs.kernel.org/accounting/psi.html>
- The Pod start path and node debugging: <https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/> · <https://kubernetes.io/docs/tasks/debug/debug-cluster/crictl/> · <https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/>
- Node maintenance: node shutdown <https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/> · API-initiated eviction <https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/> · kured <https://kured.dev/docs/>
- Control plane and etcd: kubeadm certificates <https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/> · health checks <https://kubernetes.io/docs/reference/using-api/health-checks/> · operating etcd clusters <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/> · etcd recovery <https://etcd.io/docs/v3.7/op-guide/recovery/>
- Upgrades: version skew policy <https://kubernetes.io/releases/version-skew-policy/> · upgrading kubeadm clusters <https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/> · compatibility version <https://kubernetes.io/docs/concepts/cluster-administration/compatibility-version/> · deprecated API migration guide <https://kubernetes.io/docs/reference/using-api/deprecation-guide/> · pluto <https://github.com/FairwindsOps/pluto> · kube-no-trouble <https://github.com/doitintl/kube-no-trouble>
- Cluster API: the book <https://cluster-api.sigs.k8s.io/> · quick start <https://cluster-api.sigs.k8s.io/user/quick-start> · operating a ClusterClass-based cluster <https://cluster-api.sigs.k8s.io/user/guide/configuration/cluster-class/operate-cluster.html> · cluster autoscaling <https://cluster-api.sigs.k8s.io/user/guide/lifecycle/autoscaling.html> · health checking <https://cluster-api.sigs.k8s.io/user/guide/lifecycle/healthchecking.html> · upgrading a cluster <https://cluster-api.sigs.k8s.io/user/guide/lifecycle/upgrades.html>
- Go runtime, PID limits and the etcd disk test: Go 1.25 release notes <https://go.dev/doc/go1.25> · `runtime` package <https://pkg.go.dev/runtime> · Go GC guide <https://go.dev/doc/gc-guide> · cgroup v2 <https://docs.kernel.org/admin-guide/cgroup-v2.html> · etcd hardware <https://etcd.io/docs/v3.7/op-guide/hardware/> · etcd FAQ <https://etcd.io/docs/v3.7/faq/> · fio HOWTO <https://github.com/axboe/fio/blob/master/HOWTO.rst>

---

## How to go deeper (a path through the library)

1. **Get the model first.** Read **Lukša 2e ch.1–9** alongside Parts 00–03 of
   this guide; it is the deepest "how it works" within MEAP scope and tracks
   the guide's foundations/workloads/config arc almost chapter-for-chapter.
   *Poulton* is the gentler on-ramp if Part 00 feels fast.
2. **Add the "why" lens.** Read **Kubernetes Patterns 2e** by *pattern* as each
   one appears (Health Probe → Part 01 ch.02; Automated Placement → Part 04;
   Process Containment / Access Control → Part 05; Controller/Operator → Part 08
   ch.05). It explains the design rationale the guide applies.
3. **Go to production.** Read **Production Kubernetes** for Parts 05–08:
   security hardening, observability, delivery, day-2, multitenancy, supply
   chain. It is the guide's primary source for the production arc.
4. **Delivery & GitOps.** Read **Argo CD Up & Running** end-to-end for Part 07
   ch.04 (it is effectively the sole reference there) and *Bootstrapping
   Microservices* for the CI/CD pipeline shape (Part 07 ch.03).
5. **Then breadth: the CNCF landscape.** The cloud-native ecosystem is far
   wider than this guide (service mesh, eBPF, policy, cost, FinOps, platform
   engineering). Use the **CNCF Cloud Native Landscape**
   (<https://landscape.cncf.io/>) and the CNCF site
   (<https://www.cncf.io/>) to see where each tool the guide uses
   (Prometheus, OpenTelemetry, Argo, Helm, Kustomize, Kyverno, KEDA, Cilium,
   CloudNativePG, …) sits, and what graduated/incubating alternatives exist.
---

See also: [Appendix E: Learning paths](E-learning-paths.md) for ordered study
routes through the guide, and each chapter's own "Further reading" section for
the precise per-chapter citation and official URL.
