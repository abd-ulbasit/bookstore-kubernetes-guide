# Appendix G: the mastery path

> A route through the guide for someone who wants to run, debug, extend and
> scale Kubernetes as a platform engineer, a Kubernetes engineer or an SRE,
> with GPU inference as the specialism. It places every one of the guide's 202
> chapters in a stage and says why it sits there. Each stage says what you
> should be able to show when you finish it and gives drills to practise on. A
> troubleshooting gauntlet of 46 faults, with an on-call shift on one of its
> packs, public postmortems and design reviews follow. It is a route to follow,
> and nothing in it is graded.

## How to read this appendix

Production depth comes first. The main route, S0 to S9, is built for the
reader above. S10 holds the electives, which sit outside the main route and
are read as your work needs them. Four role routes, for Kubernetes DevOps,
Kubernetes cloud, distributed-systems work on Kubernetes and Go services on
the platform, draw on the same chapters with a different selection. Keep
[Appendix A](A-kubectl-cheatsheet.md), the kubectl cheatsheet, open from S0
on.

A stage lists its chapters in reading order, each with a line on why it sits
there, and its size at the slower of the guide's two paces ([hours](#hours)).
S10 groups its chapters and gives one line per group. A **checkpoint**
is a short list of things you can show working on your own cluster, each with
the command whose output shows it. It is not a grade. **Drills** are tasks
with a time box and a pass condition that a command checks. S0, S1 and S3 have
chapter drills, which you build from the chapter. The other stages use
gauntlet scenarios, and you know the scenario number before you start. Time
boxes pace you. They are not a score.

When a chapter names a prerequisite from a later stage, read that section then
and come back. This is the only forward-reference rule. The known cases, from
each chapter's Prerequisites block, are: 02.08 needs 11.04; 03.06 needs 05.09;
06.07 needs 07.05; 07.06 needs 05.04; 08.02 needs 07.04; 08.04 needs 15.10;
08.08 needs 11.14; 10.07 needs 14.01, 14.05 and 14.07; 10.10 needs 14.17;
10.11 needs 14.02;
10.13 needs 14.01 and 14.07; 11.03 needs 11.02; 11.05 needs 10.03; 11.06 needs 11.04;
11.07 needs 07.03; 11.08 needs 08.02; 11.09 needs 06.01; 11.15 needs 12.16;
12.04 needs 10.03; 12.08 needs 10.06; 12.10 needs 05.05 and 05.08; 12.26 needs
20.01; 12.27 needs 11.19; 12.28 needs 20.02 and 20.03; 13.09 needs 13.02; 19.02 needs 06.06;
19.03 needs 08.03; 19.04 needs 03.06, 06.05, 08.01 and 08.03; 19.05 needs 08.03; 19.06 needs
05.04 and 08.02; 19.07 needs 08.01; 19.08 needs 10.02 and 10.08. Chapter 00.07 also lists 00.02
and 00.06, which are in S1, as
background for its set-up.

Blind play starts after S9. The `blind` command injects one scenario at random
and prints only its symptom and time box. The harness hides the number from
its output, not from the cluster, so blind play rests on your honour. Run one
heavy lab at a time. The gauntlet installs one pack per cluster for the same
reason.

## The main route

### S0 Set up the lab

Build the cluster every later chapter assumes.

1 chapter, 1,069 lines, 1 lab, about 4.1 hours.

- [00.07 Local cluster setup][c00.07]. Builds the lab every later chapter
  assumes: kind v0.33.0, kubectl v1.37, the restricted-by-default namespace
  and the engine check.

**Set-up notes.** They apply from here on.

- Engine. Use Docker Engine on Linux. On a Mac, use an engine that runs a
  Linux VM, such as Docker Desktop, Colima, Rancher Desktop or a Podman
  machine. Chapter 00.07 says the engine must be running before `kind create
  cluster`, and how to point `DOCKER_HOST` at its socket.
- kind. Install v0.33.0, as 00.07 pins it, with `go install
  sigs.k8s.io/kind@v0.33.0` or Homebrew, then check it with `kind version`.
  The node image is pinned by digest, so every reader gets the same Kubernetes
  v1.37.0 node.
- kubectl. Use a version within one minor release of the node image: 1.36,
  1.37 or 1.38 against a 1.37 node. Chapter 00.07 installs v1.37.2 and checks
  it against the published checksum.
- Helm. The labs use Helm 3.22.x. Chapter 07.01 installs v3.22.2 and also
  tests v4.3.3.
- Memory. The [prerequisites](../how-to-use.md#prerequisites) ask for about
  4 GB of free memory for the cluster and the Bookstore. On a Mac, the engine's VM size is the real ceiling, so set it
  in the engine. Judge memory by pressure, not by `free`: read the node
  containers with `docker stats --no-stream` and `/proc/pressure/memory`, as
  [02.02][c02.02] does in its footprint step. The pressure stall lines are
  taught in 19.02, in S4. Run one heavy lab at a time.
- Shared folders. Some VM-based engines share only your home directory with
  the VM. A file mounted from anywhere else can show up empty, with no error.
  Keep any file that a lab mounts under your home directory.
- Architecture. Apple silicon and other arm64 hosts run arm64 nodes. Scenario
  6 puts an image for the other CPU architecture on a node, so it needs an
  engine whose node cannot run that architecture. If your engine can run it
  through qemu or Rosetta, `inject 6` stops with "scenario 6 is unavailable
  here". Skip that scenario.
- Cloud. No cloud account is needed for S0 to S9.

**Checkpoint.**

- Create the guide's cluster with `kind create cluster --name bookstore
  --config examples/security-lab/kind/cluster-restricted-default.yaml`, run
  from `full-guide/`. Show `kubectl get nodes` with every node Ready, and
  `kubectl version` within one minor version of the server (00.07).
- Show a privileged Pod refused with `violates PodSecurity
  "restricted:latest"` (00.07, step 4).

**Drills.** These are chapter drills: you build the fault yourself from the
chapter.

- Delete the cluster and rebuild it from 00.07 in 15 minutes. Pass when the
  refusal shows again.

### S1 Foundations

The model, the components and the workload objects, read as one piece.

15 chapters, 15,219 lines, 14 labs, about 57.5 hours.

- [00.01 Why Kubernetes][c00.01]. Names the problem Kubernetes solves before
  any command runs.
- [00.02 Containers and images][c00.02]. Containers from first principles, so
  images, namespaces and cgroups later are not magic.
- [00.03 Architecture overview][c00.03]. The component map (API server, etcd,
  scheduler, kubelet) that every troubleshooting stage reuses.
- [00.04 Control plane deep dive][c00.04]. Control plane internals and read
  consistency (resourceVersion, watch cache). S5 and S8 depend on it.
- [00.05 Node components][c00.05]. What the kubelet, the container runtime and
  kube-proxy do on a node, ahead of Part 19 opening them up.
- [00.06 The declarative API model][c00.06]. The declarative model, with
  server-side apply, which the platform tooling in S7 and S8 relies on.
- [00.08 Security foundations][c00.08]. The Bookstore threat model. Every
  later chapter points back to it.
- [01.01 Pods][c01.01]. The hardened Pod baseline that every manifest in the
  guide carries from its first line.
- [01.02 Health and lifecycle][c01.02]. Probes and lifecycle, the cause of
  most rollout and readiness faults in the gauntlet.
- [01.03 Resources and QoS][c01.03]. Requests, limits and QoS. The base for
  eviction and throttling in S4.
- [01.04 ReplicaSets and Deployments][c01.04]. The controller loop in its
  simplest form.
- [01.05 StatefulSets][c01.05]. Needed before storage, backups and the
  stateful operator chapters.
- [01.06 DaemonSets][c01.06]. The shape of node agents, such as device plugins
  and exporters.
- [01.07 Jobs and CronJobs][c01.07]. Jobs with failure semantics. Batch
  training and migrations rest on them.
- [01.08 Deployment strategies][c01.08]. The rollout vocabulary that chapter
  07.05 extends.

**Checkpoint.**

- Read an object's `resourceVersion` and watch it change (00.04).
- Run a container with `readOnlyRootFilesystem` and show the write refused
  (01.01).
- Roll a bad image back with `kubectl rollout undo` and show the old image
  serving (01.04).
- Make a Job ignore a disruption with `podFailurePolicy` (01.07).

**Drills.** These are chapter drills: you build the fault yourself from the
chapter.

- 10 minutes. Roll a Deployment out to an image tag that does not exist. Pass
  when `kubectl rollout status` exits 0 on the previous image.
- 15 minutes. A Job whose Pod exits with a retriable code. Pass when the Job
  completes under a `podFailurePolicy` rule, read from the Job's conditions.

### S2 Networking and storage

How Pods talk, how names resolve, and where state lives.

11 chapters, 14,297 lines, 11 labs, about 51.8 hours.

- [02.01 The networking model][c02.01]. What must talk to what, before any
  plugin.
- [02.02 Services][c02.02]. Services, EndpointSlices and address planning.
- [02.03 DNS and service discovery][c02.03]. DNS, the CoreDNS operations
  material (ndots, loops, NodeLocal). S4 returns to it on a broken node.
- [02.04 Ingress][c02.04]. The first edge path, kept short before Gateway API.
- [02.05 Gateway API][c02.05]. The edge model that 02.08 and 12.15 build on.
- [02.06 Network policies][c02.06]. NetworkPolicy, and a denial you can prove.
  The base for DNS-egress faults.
- [03.01 ConfigMaps][c03.01]. The first configuration object.
- [03.02 Secrets][c03.02]. Secrets handled as sensitive objects from the
  start.
- [03.03 Volumes][c03.03]. Volume types and what a Pod can mount.
- [03.04 Persistent storage][c03.04]. PersistentVolumes and StorageClasses.
  The Pending claim fault starts here.
- [03.05 Stateful data patterns][c03.05]. State that must survive. This
  chapter closes S2.

**Checkpoint.**

- Apply a default-deny NetworkPolicy and show a probe time out, then allow
  exactly one flow (02.06).
- Take a VolumeSnapshot and restore it into a new claim (03.05).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 11, 20 minutes (core pack): In-cluster name lookups fail and
  CoreDNS keeps restarting.
- Scenario 12, 15 minutes (core pack): An app's lookup of an external name
  makes several queries.
- Scenario 13, 10 minutes (core pack): Requests to a Service fail while its
  Pods look healthy.
- Scenario 15, 15 minutes (core pack): Name lookups time out in one namespace.

### S3 Scheduling and the security baseline

Where Pods land, who may do what, and what the cluster refuses by default.

7 chapters, 11,175 lines, 7 labs, about 38.9 hours.

- [04.01 The scheduler and nodes][c04.01]. How the scheduler places a Pod. The
  base for S4, and for Kueue later.
- [04.02 Affinity, taints, and topology][c04.02]. Used again by the GPU node
  pools.
- [04.03 Priority and preemption][c04.03]. The mechanism that fair sharing in
  12.16 sits on.
- [05.01 Authentication, authorization, RBAC][c05.01]. The first security
  control a platform engineer owns.
- [05.02 Pod security and container escape][c05.02]. Why the baseline in 01.01
  looks the way it does.
- [05.03 Supply chain security][c05.03]. Digests, SBOMs and signing. It sits
  here because later chapters name it as a prerequisite.
- [05.07 Admission control and policy as code][c05.07]. Where the webhook
  `failurePolicy` fault is taught.

Optional: read [The attacker's view][c05.00] (05.00), with its reconnaissance
lab, before 05.01. It sits in S10.

**Checkpoint.**

- Prove an identity's rights with `kubectl auth can-i --as` (05.01).
- Show a Pod refused with `violates PodSecurity`, then fix its security
  context until it is admitted (05.02).
- Write a ValidatingAdmissionPolicy and show it refuse an object (05.07).
- Spread replicas with `topologySpreadConstraints` and show the placement
  (04.02).
- Show a high-priority Pod preempt a low-priority one (04.03).

**Drills.** These are chapter drills: you build the fault yourself from the
chapter.

- 15 minutes. Give a ServiceAccount read on Pods in one namespace only. Pass
  when `kubectl auth can-i --as` says yes in that namespace and no in a second
  namespace.
- 15 minutes. A Deployment refused by `restricted`. Pass when its Pods run
  with no change to the namespace labels.

### S4 The node, broken on purpose

Open up the node and break it on purpose.

5 chapters, 16,148 lines, 5 labs, about 51.1 hours.

- [19.01 Kubelet configuration, eviction and node resource managers][c19.01].
  Which Pod is evicted first, and why.
- [19.02 cgroups v2, CPU throttling and pressure stall information][c19.02].
  The 200m busy-loop checkpoint is read from `cpu.stat`.
- [19.03 The Pod start path, the container runtime and node
  debugging][c19.03]. Covers `hosts.toml` and the `exec format error`.
- [19.04 Node maintenance, failure and replacement][c19.04]. Starts where the
  NotReady runbook stops, so read [08.03][c08.03] first. It is in S6.
- [02.07 The Service data path: kube-proxy, nftables, conntrack and
  packets][c02.07]. A broken Service is traced down to the packets.

**Checkpoint.**

- Name which Pod the kubelet evicts first under memory pressure, then prove it
  from the `Evicted` message (19.01).
- Show a 200m limit throttling a busy loop, from `cpu.stat` (19.02).
- Read a connection's conntrack entry with `conntrack -L` (02.07).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 4, 15 minutes (core pack): A node stops reporting.
- Scenario 5, 15 minutes (core pack): A new Pod on the worker never starts.
- Scenario 6, 15 minutes (core pack): A Pod that crash-loops right after it
  starts.
- Scenario 8, 25 minutes (core pack): Pods evicted from the worker, over and
  over.
- Scenario 9, 25 minutes (core pack): A small HTTP service is slow under load.
- Scenario 10, 15 minutes (core pack): A Pod ended Failed: which death was
  it?

### S5 The control plane, broken on purpose

Open up the control plane and break it on purpose.

6 chapters, 14,090 lines, 6 labs, about 46.3 hours.

- [11.08 HA control plane and etcd][c11.08]. Three-container quorum drills,
  NOSPACE and member loss.
- [19.05 Control-plane failure drills][c19.05]. A broken kube-apiserver
  manifest and a scheduler that is down.
- [19.06 etcd and control-plane state: keyspace, backup, restore and
  rebuild][c19.06]. You restore from a snapshot and say what was lost.
- [11.03 API Priority and Fairness][c11.03]. How an overloaded API server
  protects itself.
- [11.09 Performance and scalability][c11.09]. The control-plane numbers
  behind the load drills.
- [19.07 Upgrades you run: kubeadm, certificates, skew and removed
  APIs][c19.07]. Certificate expiry and renewal are taught here, as well as
  version skew and removed APIs.

**Checkpoint.**

- Bring an API server back after a broken static Pod manifest, using only
  node-side tools (19.05).
- Restore etcd from a snapshot and say what was lost (19.06).
- Add and remove an etcd member and keep quorum (11.08).
- Upgrade a control plane with `kubeadm upgrade apply` (19.07).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 1, 15 minutes (core pack): The API server does not answer.
- Scenario 2, 10 minutes (core pack): New Pods stay Pending with no events.
- Scenario 3, 20 minutes (core pack): Writes are refused while reads work.
- Scenario 7, 20 minutes (core pack): A teammate's kubeconfig is refused.

### S6 Production readiness and recovery

Measure production with metrics, logs and traces, then learn the autoscaling,
disruption, capacity and recovery work that depends on them.

19 chapters, 49,329 lines, 19 labs, about 159.9 hours.

- [06.01 Observability: metrics][c06.01]. Prometheus metrics. Every later
  alert and SLO depends on it.
- [06.02 Logging][c06.02]. Logs, the second signal you read in an incident.
- [06.03 Tracing][c06.03]. Traces, with the collector tiers and hop-by-hop
  timing.
- [06.04 Autoscaling][c06.04]. Autoscaling on custom metrics. The HPA
  ScalingActive fault starts here.
- [06.05 Reliability and disruptions][c06.05]. PDBs, drains and zero-downtime
  rollouts: the disruption side of reliability.
- [06.06 Capacity and cost][c06.06]. Load testing and queueing. The sizing
  carries over to GPUs.
- [06.07 SLOs and error budgets][c06.07]. The targets that later alerts aim
  at.
- [11.07 Chaos engineering][c11.07]. Chaos experiments, once you can measure
  steady state.
- [06.08 Platform alerting and Prometheus at scale][c06.08]. Alerting at
  scale, including targets dropped by `sample_limit`.
- [13.09 Observability: OpenTelemetry + Loki + Prometheus + Grafana][c13.09].
  Production observability for the capstone: an HA Prometheus pair and tail
  sampling.
- [03.06 CSI in practice: snapshots, clones, expansion and storage
  failures][c03.06]. Snapshots, clones and expansion, and what a
  VolumeSnapshot that never becomes ready looks like.
- [08.01 Cluster lifecycle][c08.01]. The day-2 frame for upgrades and node
  changes.
- [08.02 Backup and disaster recovery][c08.02]. etcd, Velero and
  database-native backups, with RPO and RTO.
- [08.03 Troubleshooting playbook][c08.03]. The playbook, and the known-good
  state the gauntlet resets to.
- [08.04 Multi-tenancy and namespaces][c08.04]. Namespaces as the tenancy
  boundary, with vCluster and Capsule.
- [08.05 Operators and CRDs][c08.05]. Operators and CRDs, and the finalizer
  faults that leave a namespace Terminating.
- [08.06 Restore drills: Velero, data movement and cluster migration][c08.06].
  Prove a restore with a marker row and time the RTO.
- [08.07 Database recovery with CloudNativePG][c08.07]. Restore to a moment
  before a bad `DELETE`.
- [08.08 Automation scripts that are safe to run][c08.08]. The scripts
  operators run every week. It closes S6.

**Checkpoint.**

- Prove a restore with a marker row and time an RTO (08.06). The check is the
  marker row read back after the restore, and the measured time against the
  target.
- Restore a Postgres cluster to a moment before a bad `DELETE`, with
  `recoveryTarget.targetTime`, and show the row counts (08.07).
- Read an SLO's burn rate from a Prometheus query and say which alert fires
  (06.07).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 14, 10 minutes (core pack): A new Deployment whose Pods never
  become Ready.
- Scenario 16, 15 minutes (core pack): A claim and its Pod stay Pending.
- Scenario 17, 15 minutes (core pack): A namespace delete never finishes.
- Scenario 18, 15 minutes (core pack): A second namespace delete never
  finishes.
- Scenario 20, 30 minutes (core pack): An autoscaler that does not scale.
- Scenario 21, 25 minutes (core pack): A scrape target that goes down after a
  release.
- Scenario 22, 15 minutes (core pack): A node drain that never finishes.
- Scenario 23, 30 minutes (core pack): Errors during a rolling restart.
- Scenario 32, 30 minutes (data pack): WAL archiving fails.
- Scenario 34, 10 minutes (delivery pack): A CI runner Pod that does not
  start.

### S7 Delivery and fleets

Package and deliver changes, roll them out with GitOps and progressive
delivery, and move them across clusters in waves.

12 chapters, 35,178 lines, 12 labs, about 112.5 hours.

- [07.01 Packaging with Helm][c07.01]. Releases, verified charts and the
  rollback vocabulary.
- [07.02 Packaging with Kustomize][c07.02]. Kustomize, the other half of
  declarative packaging.
- [07.03 CI/CD pipeline][c07.03]. CI/CD on GitHub Actions, with the inner
  loop.
- [07.04 GitOps with Argo CD][c07.04]. The GitOps engine that the sync faults
  and the fleet waves build on.
- [07.05 Progressive delivery][c07.05]. Weighted traffic and metric-gated
  rollouts.
- [07.06 Flux in practice][c07.06]. Flux, the second GitOps engine.
- [11.06 Multi-cluster and fleet][c11.06]. The fleet side of S7: several
  clusters run as one estate, with ClusterMesh.
- [07.07 Preview environments and fleet upgrade waves][c07.07]. The delivery
  half of fleet work: preview environments and upgrade waves.
- [07.08 Image builds and registry operations inside the cluster][c07.08].
  Builders as Jobs, caching, ko and copying images by digest.
- [07.09 CI engines on Kubernetes: Jenkins and GitLab CI][c07.09]. Jenkins and
  GitLab CI on Kubernetes, with the agent namespace as the boundary.
- [04.04 Configuring the scheduler and testing scale with fake nodes][c04.04].
  Scheduler configuration and scale tests with fake nodes (KWOK).
- [19.08 Clusters as objects: Cluster API and ClusterClass][c19.08]. The
  provisioning end of fleet work: a cluster as an object.

**Checkpoint.**

- Show an Argo CD Application go `OutOfSync` on a live edit and come back to
  `Synced` (07.04).
- Roll a change across clusters in waves and stop a wave part way through
  (07.07).
- Simulate scale with KWOK fake nodes and show Pending Pods bind to them
  (04.04).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 33, 15 minutes (delivery pack): A Helm release stuck after an
  upgrade.
- Scenario 35, 15 minutes (delivery pack): A Deployment that ignores its
  overlay's replica count.
- Scenario 37, 20 minutes (delivery pack): An Argo CD Application that does
  not sync.

### S8 Extending Kubernetes

Extend the API with webhooks, CRDs and operators, and test the controllers
that run them, including under partitions.

10 chapters, 27,165 lines, 10 labs, about 87.6 hours.

- [11.01 Admission webhooks][c11.01]. Admission webhooks, and when not to
  write one.
- [11.02 Operator development][c11.02]. Operator development in Go for
  platform engineers.
- [11.13 A CRD API that lasts][c11.13]. CEL rules, versions and storage
  migration for a CRD API.
- [11.14 Controller engineering and testing][c11.14]. Caches, leader election,
  envtest and Chainsaw.
- [11.16 Partitions, pauses and fencing: testing a distributed system on
  kind][c11.16]. What a Lease does and does not stop, tested on kind.
- [11.17 Controllers for external systems][c11.17]. Controllers for external
  systems with slow, rate-limited APIs.
- [11.18 A stateful operator: membership, quorum and upgrades][c11.18]. Uses
  the member commands of 11.08. It ends the controller work of this stage.
- [04.05 A scheduler plugin in Go, and native gangs][c04.05]. Extends the
  scheduler itself, after 04.04 in S7 has shown how far configuration goes.
- [11.10 Platform engineering][c11.10]. Golden paths, Backstage and DORA.
  11.15 names it as a prerequisite.
- [11.15 The platform API: compositions, kro and self-service
  inference][c11.15]. Crossplane compositions, kro and self-service inference.
  It closes S8.

**Checkpoint.**

- Write a CRD validation rule with a transition check on `oldSelf` and show it
  refuse an update (11.13).
- Test a controller with a Chainsaw case that runs against a real cluster
  (11.14).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 19, 15 minutes (core pack): Every new Pod in a namespace is
  refused.

### S9 The GPU inference platform

Run GPU inference on Kubernetes, from the device layer and the fleet to
serving, then the training block at the end.

28 chapters, 69,140 lines, 28 labs, about 225.5 hours.

- [12.01 Why ML on Kubernetes][c12.01]. The ML workload types, mapped to
  Kubernetes primitives.
- [12.02 GPUs and accelerators][c12.02]. The GPU Operator, MIG and MPS.
- [12.11 Dynamic Resource Allocation in depth and the device plugin
  API][c12.11]. The device plugin API from inside, with the fake plugin that
  the gauntlet gpu pack reuses.
- [12.03 Batch and gang scheduling][c12.03]. Gang scheduling with JobSet and
  Kueue, the base of every batch chapter after it.
- [12.16 Sharing a GPU fleet: Kueue fair sharing, preemption and
  MultiKueue][c12.16]. Kueue cohorts, preemption and MultiKueue, for sharing
  one fleet between teams.
- [12.04 Distributed training][c12.04]. Distributed training, with Slurm
  literacy.
- [12.12 GPU fleet operations: node health, multi-NIC Pods and
  all-reduce][c12.12]. Node health on a GPU fleet: Xid conditions, cordon and
  drain, multi-NIC all-reduce.
- [12.06 Model serving and inference][c12.06]. Model serving with KServe and
  the inference gateway, which routes a LoRA request to the replica that
  holds the adapter.
- [12.07 ML pipelines and workflows][c12.07]. Eval records the model SHA-256
  that serving checks.
- [12.09 Securing LLM serving and the model supply chain][c12.09]. Placed
  before 12.13, which names it as a prerequisite (vLLM under restricted, and
  its open metrics endpoint). 12.18 needs its provenance checks.
- [02.08 gRPC, streaming and a retry storm at the gateway][c02.08]. Placed
  here for the serving chapters that follow it.
- [12.13 Operating an inference engine: vLLM, its metrics and load
  tests][c12.13]. The base of every serving chapter after it: vLLM metrics,
  the knee and load tests.
- [12.14 Autoscaling and cold start for inference][c12.14]. Scale on queue
  depth and read the HPA condition.
- [12.15 Inference routing under load and multi-host serving][c12.15].
  Inference routing under load: the prefix scorer and per-replica
  prefix-cache counters, and serving one model across several hosts.
- [12.17 Serving a model on several GPUs: memory, parallelism and OOM
  triage][c12.17]. GPU memory per replica, the tensor-parallel rule and three
  OOM failures.
- [12.08 ML platform, cost, and MLOps capstone][c12.08]. Cost per million
  tokens and the MLOps capstone. 12.19 needs it.
- [12.19 Planning an LLM serving fleet: capacity, cost, start-up, engines and
  disaggregation][c12.19]. From the knee, the SLO and a forecast to replicas,
  GPUs and a bill.
- [12.18 Releasing and metering an LLM service: gated rollouts, adapters and
  token budgets][c12.18]. Gated rollouts, adapters and token budgets for an
  LLM service.
- [12.26 An LLM gateway in Go][c12.26]. The program in front of the model
  servers, written by hand. It needs 12.06, 12.15 and 12.18, and 20.01 and
  02.08 for the Go and the streaming.
- [12.27 A model release controller][c12.27]. A quality gate and a traffic
  gate around one model release, in a controller you break. It needs 12.18,
  12.13, 12.09, 11.14 and 11.19.
- [12.10 Securing agents and MCP servers][c12.10]. Follows 12.09, for agents
  and MCP servers.
- [12.20 Bringing a GPU node into service: drivers, toolkit, acceptance and
  sharing][c12.20]. Its busbw gate and base images are reused by 12.22.
- [11.19 A node repair controller][c11.19]. Turns 12.12's node condition and
  12.20's acceptance step into a controller with a hold, a limit and a breaker.
- [12.22 Collectives, parallelism and the GPU fabric: the arithmetic and the
  Pod][c12.22]. The arithmetic of collectives, and the Pod Security price of
  IPC_LOCK and hostNetwork.
- [12.21 Training that survives failure: restarts, checkpoints and training
  goodput][c12.21]. The first chapter of the training block.
- [12.23 Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue][c12.23].
  Ray serves both training and inference, so it closes the block with 12.21
  behind it.
- [12.24 Observing training and GPU efficiency: step time, stragglers, hangs
  and idle GPUs][c12.24]. It needs 12.21 and 12.22. Scenarios 39 and 40 draw
  on it.
- [12.25 Placing and feeding large training jobs: topology-aware gangs and
  data][c12.25]. It needs 12.16, 12.21 and 12.22.

**Checkpoint.**

- Scale an inference Deployment on queue depth and show the HPA's
  `ScalingActive` condition (12.14).
- Route a LoRA request to the replica that holds the adapter, using the
  picker's LoRA affinity scorer (12.06).
- Stop one rank's worker with `kill -STOP` and show the training group restart
  from its last checkpoint (12.21).

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 24, 25 minutes (core pack): Uneven load across gRPC backends.
- Scenario 25, 15 minutes (gpu pack): A queued JobSet creates no Pods.
- Scenario 26, 20 minutes (gpu pack): A Pod waiting on a device claim.
- Scenario 27, 20 minutes (gpu pack): A GPU Pod ends Failed on the GPU node.
- Scenario 28, 25 minutes (gpu pack): GPU trainer Pods stay Pending.
- Scenario 29, 25 minutes (gpu pack): Inference requests slow down under
  steady load.
- Scenario 30, 30 minutes (gpu pack): Repeated prompts stop hitting the cache.
- Scenario 31, 25 minutes (gpu pack): Requests through the inference gateway
  return 500.
- Scenario 39, 25 minutes (training pack): A training job stops advancing (CPU
  stand-in).
- Scenario 40, 20 minutes (training pack): A training job gets slower (CPU
  stand-in).

### S10 Electives

Electives, read as your route or your interest needs them. The DevOps route
takes 07.10, 10.02, 10.07, 10.09, 10.13, 11.12 and
Part 15. The cloud route takes
Part 10 and Part 14. The Go services route takes 05.04, 11.12, 13.06, 15.07,
18.06, 18.07 and Part 20.

88 chapters, 150,456 lines, 63 labs, about 492.9 hours.

Security depth, secrets and identity. Read these when security is your
specialism. 05.00 shows the cluster from the attacker's side.

- [05.00 The attacker's view][c05.00]. Read it first if you want the offence
  first.
- [05.04 Secrets at rest and in use][c05.04]
- [11.05 Secrets at scale][c11.05]. Secrets at scale: External Secrets
  Operator, Vault and the CSI driver.
- [11.11 Secret delivery patterns][c11.11]. SOPS, Sealed Secrets, the CSI
  driver and Transit, side by side.
- [05.05 Kernel isolation: seccomp, AppArmor, SELinux, sandboxed
  runtimes][c05.05]
- [05.06 Control plane and node hardening][c05.06]
- [05.08 Audit logs, runtime detection and incident response][c05.08]
- [05.09 Running security on a platform team][c05.09]
- [05.10 Capstone: attack and harden the bookstore][c05.10]
- [11.04 Service mesh][c11.04]
- [11.12 PKI and workload identity][c11.12]. PKI and workload identity:
  cert-manager, SPIFFE and SPIRE.

One pass over the whole Bookstore.

- [09.01 Bookstore end-to-end][c09.01]. Read it as one pass once the stages
  are done.

Managed and self-managed clusters (Part 10).

- [10.01 The managed Kubernetes model][c10.01]. The managed Kubernetes model,
  and what the provider buys you.
- [10.02 Provisioning and infrastructure-as-code][c10.02]. Provisioning and
  infrastructure as code: Terraform at scale, then the cloud production side.
- [10.03 Cloud identity for workloads][c10.03]
- [10.04 Cloud networking and load balancing][c10.04]
- [10.05 Cloud storage and data][c10.05]
- [10.06 Node autoscaling, cost & multi-cloud][c10.06]
- [10.07 IaC scanning and cloud IAM guardrails][c10.07]
- [10.08 Self-managed and bare metal][c10.08]. Self-managed and bare-metal
  clusters, with BGP and kube-vip.
- [10.09 Terraform modules, the alternatives and node images][c10.09]
- [10.10 Cloud foundations under the cluster: accounts, access, addresses and
  private paths][c10.10]
- [10.11 GKE operations for engineers who know EKS][c10.11]
- [10.12 AKS for engineers who know EKS][c10.12]. AKS for engineers who know
  EKS, from Microsoft documentation and an offline lab.
- [10.13 An infrastructure repository run by a team][c10.13]. Terraform run
  by a team, broken and recovered on kind.

The capstone (Part 13) and notebooks. Read 13.03 and 13.06 on the
distributed-systems route.

- [13.01 Bookstore 2.0: from toy to platform][c13.01]. Bookstore 2.0: the
  starting point for the capstone.
- [13.02 Tenancy and Crossplane onboarding][c13.02]
- [13.03 Multi-region active-active][c13.03]. It is also on the
  distributed-systems route.
- [13.04 Real auth: Keycloak OIDC + IRSA + Istio JWT][c13.04]
- [13.06 Payments and event sourcing][c13.06]
- [13.05 Search and product discovery][c13.05]
- [13.07 Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting][c13.07]
- [13.08 Real ML loop: training → registry → serving → drift →
  retrain][c13.08]
- [13.10 Cost: OpenCost per-tenant, per-cluster, per-region][c13.10]
- [13.11 Backstage developer portal][c13.11]
- [13.12 Day-2: runbook + on-call + DR drill + chaos game-day][c13.12]
- [12.05 Notebooks and interactive ML][c12.05]. Notebooks and interactive ML:
  a tenant surface, off the serving path.
- [12.28 A retrieval service with an evaluation gate][c12.28]. Passages from a
  tenant's documents, a gate on a fixed question set and row-level security. It
  needs 12.26, 12.27, 20.02 and 20.03.

Cloud production readings (Part 14). These have no labs.

- [14.01 Production-grade Terraform state][c14.01]
- [14.02 EKS cluster lifecycle][c14.02]
- [14.03 EKS add-on management discipline][c14.03]
- [14.04 Storage classes & EBS in production][c14.04]
- [14.05 Logging & metrics cost discipline][c14.05]
- [14.06 Cost guardrails][c14.06]
- [14.07 Infrastructure CI/CD + drift detection][c14.07]
- [14.08 VPC endpoints & egress economics][c14.08]
- [14.09 ARM/Graviton on EKS][c14.09]
- [14.10 GitOps bootstrap on a fresh EKS cluster][c14.10]
- [14.11 Multi-region active-active: cloud reality][c14.11]
- [14.12 Supply chain security in production][c14.12]
- [14.13 Runtime defense & container security][c14.13]
- [14.14 Backup and restore with Velero][c14.14]
- [14.15 Cilium / eBPF on EKS][c14.15]
- [14.16 Developer experience for Kubernetes teams][c14.16]
- [14.17 Cross-region DR + AWS account baseline + 90-day production-readiness
  runbook][c14.17]

Production operations (Part 15), from a pull request to the first 90 days.

- [15.01 The PR-to-production lifecycle][c15.01]
- [15.02 Application CI/CD pipelines][c15.02]
- [15.03 Image signing and provenance in CI][c15.03]
- [15.04 Multi-environment promotion][c15.04]
- [15.05 Production secrets: Vault + ESO + rotation][c15.05]
- [15.06 Progressive delivery in production][c15.06]
- [15.07 Rollback playbook][c15.07]
- [15.08 Feature flags and dark launches][c15.08]
- [15.09 Hotfix workflow and breakglass][c15.09]
- [15.10 Incident response & on-call][c15.10]
- [15.11 Day-to-day production operations][c15.11]. Day-to-day production
  operations, with alert-driven remediation.
- [15.12 Capstone: the first 90 days running production][c15.12]

DevSecOps practice (Part 18).

- [18.01 Threat modelling as a method][c18.01]
- [18.02 The DevSecOps lifecycle and operating model][c18.02]
- [18.03 Maturity, drivers and metrics][c18.03]
- [18.04 Vulnerability management at scale][c18.04]
- [18.05 Dependency attacks and update automation][c18.05]
- [18.06 Application security for platform engineers][c18.06]
- [18.07 API security and DAST beyond the baseline][c18.07]
- [18.08 The pipeline as a target][c18.08]
- [18.09 Runners and repository governance on Kubernetes][c18.09]
- [18.10 Secrets practice: the developer side and leak response][c18.10]
- [18.11 Posture and compliance as code][c18.11]
- [18.12 Detection engineering and response drills][c18.12]

Delivery into clusters you do not run. Read it when your software is installed
by someone else.

- [07.10 Shipping software into a cluster you do not run][c07.10]. The offline
  bundle, the preflight, the support bundle and the skipped upgrade.

Services behind the platform (Part 20). Read these when you write the Go
services that run on the cluster, and the queries behind them.

- [20.01 A Go service that survives production][c20.01]. Deadlines, pools,
  load limits and shutdown in one service. Later chapters here build on it.
- [20.02 Writes that stay correct][c20.02]. A request can arrive twice and two
  writers can meet, so idempotency keys and isolation come next.
- [20.03 PostgreSQL for the person who writes the queries][c20.03]. A correct
  query can still be slow: plans, indexes, statistics and vacuum.
- [20.04 A streaming service with gRPC and client certificates][c20.04]. The
  service that holds streams open and knows its callers by certificate.
- [20.05 Make it faster and prove it][c20.05]. A method for finding where the
  time goes, and for showing that a change helped.
- [20.06 Changing and reviewing code you did not write][c20.06]. Much of the
  work is in code that someone else, or an agent, wrote.
- [20.07 Running a message pipeline from the consumer side][c20.07]. The other
  end of a published event: lag, bad messages, replay and shutdown.
- [20.08 A process that takes days][c20.08]. An order that waits for other
  companies: crashes, undo and code changes while runs are open.

**Checkpoint.**

- Run 09.01 end to end.
- Run the Part 13 DR drill and the chaos game day in 13.12.
- Run one detection and response drill from 18.12.

**Drills.** Gauntlet scenarios, played with the number known. Pass for each
when `check N` prints `scenario N: fixed`.

- Scenario 36, 20 minutes (delivery pack): A Terraform plan that reports a
  change nobody wrote.
- Scenario 38, 15 minutes (delivery pack): A cert-manager Certificate that
  never becomes Ready.
- Scenario 41, 25 minutes (app pack): Orders and book lookups are failing.
- Scenario 42, 25 minutes (app pack): Orders are slow and failing.
- Scenario 43, 20 minutes (app pack): Orders are failing.
- Scenario 44, 25 minutes (app pack): Orders stop going through.
- Scenario 45, 25 minutes (app pack): Orders hang and then fail.
- Scenario 46, 25 minutes (app pack): Orders take too long.

## Role routes

Four routes sit beside the main one. Each takes the same chapters with a
different selection, for readers who will do Kubernetes DevOps, Kubernetes
cloud or distributed-systems work on Kubernetes, or who will write Go services
on the platform. A route is a list of chapters
in reading order. Titles and the reason each chapter sits where it does are in
the stages above. The chapters are in reading order, and "A to B" means every
chapter from A to B in the guide, read one after the other. Each route has a
design review in the design reviews part of this appendix. Hours use the same
formula as the main route. A chapter's Prerequisites block can list a chapter
that a route does not take. Each route below ends with the chapters that its
chapters' Prerequisites blocks name and the route omits. When a chapter asks
for one, read that chapter, or the section the block names, as with a forward
reference. The hours below do not include them.

### Kubernetes DevOps

For readers who will build and run delivery: pipelines, GitOps, Helm,
Kustomize, fleet rollouts and the cluster's day-two work. It starts with the
foundation stages, takes the production readiness and recovery stage, and then
the delivery stage with 07.08 and 07.09, and 07.10 from the electives for
software that a customer installs. It also takes 10.09, and adds 10.02
and 10.07, which 10.09 names and which the Terraform scenario of the delivery
pack rests on. 10.13 follows them: the same kind of repository run by a
team. It adds 11.12 because the cert-manager scenario rests on it;
11.12 points at 11.04 and 11.05 for background. 08.08 uses the client patterns
of 11.14: read that section when 08.08 asks. Part 15 has labs in 15.02, 15.07,
15.08, 15.09 and 15.11. The rest of Part 15 is reading. The delivery pack of the
gauntlet belongs to this route.

Chapters: 00.07, 00.01 to 00.06, 00.08 to 02.06, 03.01 to 03.05, 04.01 to
04.03, 05.01 to 05.03, 05.07, 06.01 to 06.07, 11.07, 06.08, 13.09, 03.06,
08.01 to 08.08, 07.01 to 07.06, 11.06, 07.07 to 07.10, 04.04, 19.08, 11.12,
10.02, 10.07, 10.09, 10.13, 15.01 to 15.12.

Prerequisites the route omits: 05.04, 05.08, 05.09, 10.01, 10.03, 10.08, 11.04,
11.05, 11.10, 11.14, 13.02, 13.12, 14.01, 14.05, 14.06, 14.07, 14.10, 14.12,
14.13, 14.14, 14.17, 19.04, 19.06, 19.07.

83 chapters, 157,505 lines, 75 labs, about 525.0 hours. Design review: a
delivery platform for many teams.

### Kubernetes cloud

For readers who will run managed clusters on EKS, GKE and AKS, across
accounts. It takes the foundation stages and the production readiness and
recovery stage (with 08.08), and then all of Part 10 and all of Part 14. Part
14 has no labs, so read it as reading. 10.11 (GKE) and 10.12 (AKS) are written
for engineers who know EKS. GKE depth beyond 10.11 is not on this route,
because Part 16 is an outline with no chapters. 10.08 links 05.09: read that
section when 10.08 asks.

Chapters: 00.07, 00.01 to 00.06, 00.08 to 02.06, 03.01 to 03.05, 04.01 to
04.03, 05.01 to 05.03, 05.07, 06.01 to 06.07, 11.07, 06.08, 13.09, 03.06,
08.01 to 08.08, 10.01 to 10.13, 14.01 to 14.17.

Prerequisites the route omits: 02.07, 05.09, 07.03, 07.04, 07.05, 11.04,
11.10, 11.14, 13.01, 13.02, 13.03, 13.11, 13.12, 15.10, 19.06.

83 chapters, 136,579 lines, 64 labs, about 454.2 hours. Design review: a
multi-account EKS or GKE estate: cluster provisioning, identity and
networking.

### Distributed systems on Kubernetes

For readers who want to know how a replicated service fails under partitions
and pauses, and how to build the controllers that run such a service. It takes
the foundation stages, then the chapters from other stages that the extension
chapters need: 02.06, 05.02, 06.05, 08.05 and 11.07. It then takes the
control-plane failure and etcd chapters, the Part 11 chapters of the extension
stage, and ends with 13.03 and 13.06. 11.16 needs 02.06 and 11.07. 11.17 needs
05.02 and 08.05. 06.05 is on the route for disruption budgets, which 11.18
needs to keep a quorum through a drain. 11.15 uses 12.16, which is not on this
route: read that section when 11.15 asks. 13.06 covers payments and event
sourcing over Kafka, and 13.03 covers multi-region active-active. Each has a
lab on main.

Chapters: 00.07, 00.01 to 00.06, 00.08 to 01.08, 02.06, 05.02, 11.08, 19.05,
19.06, 11.03, 11.09, 19.07, 06.05, 11.07, 08.05, 11.01, 11.02, 11.13, 11.14,
11.16 to 11.18, 11.10, 11.15, 13.03, 13.06.

Prerequisites the route omits: 02.01, 02.02, 02.04, 02.05, 03.05, 04.02,
05.01, 05.03, 05.04, 05.07, 06.01, 07.03, 08.01, 08.02, 08.03, 09.01, 11.05,
11.06, 12.16, 13.02.

38 chapters, 68,097 lines, 37 labs, about 231.6 hours. Design review: a
replicated service's failure behaviour under partitions and pauses.

### Go services on the platform

For readers who write the services and controllers that run on the cluster. It
takes the foundations, then the security, observability and capacity chapters
a service rests on, the data path under gRPC, operators and controllers,
certificates, and the event, schema-change and application security chapters.
It then takes all of Part 20, and ends with 12.26, an LLM gateway in Go, 12.27,
a model release controller, and the serving chapters they need: 12.06, 12.15
and 12.18. 05.01 to 05.04 and
05.07 are there because later chapters on the route name them, 19.02 is there
because 20.05 reads throttling and pressure, and 19.01 because 19.02 names it.
20.03 sends you to 08.07 for running PostgreSQL. 02.08 names 11.04: read that
section when it asks. The app pack of the gauntlet belongs to this route. Its
six scenarios start from an alert and use what 02.08, 06.01 to 06.03, 06.06,
11.12, 15.07, 19.02 and 20.01 to 20.05 teach. The S10 drills list them.

Chapters: 00.07, 00.01 to 00.06, 00.08 to 02.06, 03.01 to 03.05, 04.01 to 04.03,
05.01 to 05.04, 05.07, 06.01 to 06.06, 02.07, 02.08, 08.05, 08.07, 11.01,
11.02, 11.13, 11.14, 11.12, 19.01, 19.02, 13.06, 15.07, 18.06, 18.07, 20.01 to
20.08, 12.06, 12.15, 12.18, 12.26, 12.27.

Prerequisites the route omits: 03.06, 05.09, 07.03, 07.05, 08.02, 08.06,
09.01, 11.04, 11.05, 11.19, 12.04, 12.09, 12.13, 13.04, 14.14, 15.06.

69 chapters, 128,972 lines, 68 labs, about 436.5 hours. Design review: a price
service in front of a shared database.

## Hours

These figures help you plan. They are rough, they are not measured study
times, and they move when a chapter changes length. The method is one line:

```text
hours = lines / 350 + labs
```

Three assumptions sit behind it.

- Reading pace. The formula assumes 350 lines of guide text an hour.
- Labs. It assumes one hour per lab. A lab transcript records the host, the
  tool versions and the commit, but not how long the run took.
- Rough figures. Treat each total as a planning number, not a promise.

This is the slow end. Most chapters also give an estimate of their own, for
reading and a hands-on part, and those add up to far less. The last column has
them. The start page and Appendix E show those for each goal and path, and
[how the hours are counted](../how-to-use.md#how-the-hours-are-counted) sets
both figures side by side.

Lines are the `wc -l` of each chapter file in the repository. A chapter counts
as one lab when it has a transcript in the guide's evidence folder, and as none
otherwise. The counts on this page
were taken on 2027-01-02. A later change to a chapter moves them a little, so
read them as approximate.

| Stage | Chapters | Lines | Labs | Hours | By the chapters' own times |
|---|---|---|---|---|---|
| S0 Set up the lab | 1 | 1,069 | 1 | 4.1 | <!-- size:s0 -->1.2<!-- /size --> |
| S1 Foundations | 15 | 15,219 | 14 | 57.5 | <!-- size:s1 -->12.1<!-- /size --> |
| S2 Networking and storage | 11 | 14,297 | 11 | 51.8 | <!-- size:s2 -->12.9<!-- /size --> |
| S3 Scheduling and the security baseline | 7 | 11,175 | 7 | 38.9 | <!-- size:s3 -->11.5<!-- /size --> |
| S4 The node, broken on purpose | 5 | 16,148 | 5 | 51.1 | <!-- size:s4 -->6.2<!-- /size --> |
| S5 The control plane, broken on purpose | 6 | 14,090 | 6 | 46.3 | <!-- size:s5 -->10.3<!-- /size --> |
| S6 Production readiness and recovery | 19 | 49,329 | 19 | 159.9 | <!-- size:s6 -->36.5<!-- /size --> |
| S7 Delivery and fleets | 12 | 35,178 | 12 | 112.5 | <!-- size:s7 -->24.0<!-- /size --> |
| S8 Extending Kubernetes | 10 | 27,165 | 10 | 87.6 | <!-- size:s8 -->22.5<!-- /size --> |
| S9 The GPU inference platform | 28 | 69,140 | 28 | 225.5 | <!-- size:s9 -->48.5<!-- /size --> |
| S10 Electives | 88 | 150,456 | 63 | 492.9 | <!-- size:s10 -->186.0<!-- /size --> |

The main route, S0 to S9, is 114 chapters, 252,810 lines and 113 labs: about
835.3 hours. The electives, S10, are 88 chapters, 150,456 lines and 63 labs:
about 492.9 hours. The whole guide is 202 chapters, 403,266 lines and 176
labs: about 1,328.2 hours. A column may not add up to the total beside it,
because of rounding.

The role routes, by the same formula:

- Kubernetes DevOps: 83 chapters, 157,505 lines, 75 labs, about 525.0 hours.
- Kubernetes cloud: 83 chapters, 136,579 lines, 64 labs, about 454.2 hours.
- Distributed systems on Kubernetes: 38 chapters, 68,097 lines, 37 labs, about
  231.6 hours.
- Go services on the platform: 69 chapters, 128,972 lines, 68 labs, about
  436.5 hours.

The gauntlet is counted apart. The 44 scenarios of the core, gpu, data,
delivery and app packs have time boxes that add up to 860 minutes, and the two
training scenarios add 45 more. Each of the 6 packs (core, gpu, data,
delivery, training and app) is allowed about 15 minutes to build its cluster,
which is 90 minutes. One [shift](#shift-mode) on the app pack runs for up to
90 minutes more. The estimate is (860 + 45 + 90 + 90) / 60, or about 18.1
hours. It is an estimate of the time boxes, not of how long you will take.
Design reviews are not counted.

## The troubleshooting gauntlet

The gauntlet is a set of broken clusters. The harness builds a small kind
cluster, breaks it in one specific way and shows you the symptom. You find the
fault with the tools this guide teaches, fix it, and ask the harness whether
the cluster is fixed. There are 46 scenarios, numbered 1 to 46. Each one is a
failure that a chapter of the guide teaches, and its answer names that chapter
and section. [Shift mode](#shift-mode) on the app pack is the exception to one
break at a time: it breaks the cluster twice and does not say how or when.

The gauntlet is practice. No score is kept. `check` says only whether the
cluster is fixed, not why. Each scenario has a fair-after stage: the stage you
should have finished before the scenario is fair to play, because by then you
have read every chapter the fault needs. You can try one earlier, but you will
be guessing.

### The packs

A pack is one set of add-ons on one kind cluster. The harness allows one pack
per cluster, so the add-ons of two packs are never installed together.

| Pack | Scenarios | What it covers |
|---|---|---|
| core | 1 to 24 | control plane, nodes, DNS, Services, storage, rollouts |
| gpu | 25 to 31 | GPU queues, device plugins, node health, inference serving |
| data | 32 | database recovery |
| delivery | 33 to 38 | Helm, Kustomize, Terraform, Argo CD, cert-manager |
| training | 39 and 40 | a hung rank and a straggler in a training job |
| app | 41 to 46 | a service and its database, started from an alert |

The gpu and training packs are stand-ins, and no scenario needs a GPU. The gpu
pack uses the fake device plugin of [12.11][c12.11], the DRA example driver,
node-problem-detector reading a fake kernel log, and the llm-d-inference-sim
simulator in place of model servers. The training pack runs a gloo job on the
CPU backend, so there is no NCCL.

### What you need

- A Docker engine on the machine that runs kind. Chapter [00.07][c00.07] sets
  up the engine and the cluster tools.
- Host tools: `docker`, `curl`, `tar`, `awk`, `sed`, `grep`, `python3`,
  `openssl` and `sha256sum` or `shasum`, plus `jq` for the core, gpu and
  training packs. Setup stops at the first missing tool, before it builds
  anything.
- Internet access. Setup downloads kind v0.33.0, kubectl v1.37.2 and helm
  v3.22.2, and checks each file against the SHA-256 value its project
  publishes before it uses the file. Each pack also pulls its own charts and
  images. The data pack installs cert-manager v1.21.3, CloudNativePG 1.31.0,
  the Barman Cloud plugin v0.16.0 and a Garage v2.6.0 object store, the pins
  of [08.07][c08.07]. The training pack installs JobSet 0.13.1 and Prometheus
  v3.16.0 by digest and builds a torch CPU trainer image from the recipe of
  [12.21][c12.21], about 308 MiB.
- The other packs pull pinned versions too. The core pack pulls the
  metrics-server chart 3.14.0 for scenario 20, and checks it against the
  digest that the chart repository publishes. The gpu pack pulls the Kueue
  chart 0.17.0, the JobSet chart 0.11.1 and the DRA example driver chart
  0.5.0. For scenarios 30 and 31 it also pulls Gateway API v1.7.0, the
  inference extension v1.6.2, Istio 1.32.1, and the llm-d router gateway chart
  v1.1.0 with endpoint picker v1.1.0, each checked against a published digest
  or SHA-256. The delivery pack downloads Terraform 1.14.8 into the `bin`
  directory of the state directory, and the Terraform kubernetes provider
  3.6.0, each checked against a SHA-256. That is why the `PATH` line that
  setup prints matters for scenario 36. It also installs Argo CD 3.5.6 from
  chart 10.11.6 and cert-manager v1.21.3.
- The app pack builds its service image on your machine from the Go code of
  the [20.01][c20.01] orders service and the pack's additions, which downloads
  the Go and distroless base images and the Go modules. It pulls PostgreSQL
  16.16, Prometheus v3.17.0 and Alertmanager v0.35.1 by digest. The image
  `gauntlet/app-orders:1` stays in Docker after `teardown`; remove it with
  `docker image rm`. In the two recordings, with three scenarios prepared in
  each, the two node containers together peaked at 1,127 and 1,125 MiB, and
  setup took 148 and 133 seconds on a 4 vCPU runner.

### The harness

Run `g-gauntlet.sh` from `full-guide/examples/security-lab/labs/`. Its
commands:

- `setup PACK [N ...]` builds the pack's kind cluster, named `pg-gauntlet`
  (kubeconfig context `kind-pg-gauntlet`), installs the pack's add-ons and
  prepares the scenarios you list, or every scenario of the pack when you list
  none. It ends by checking that the cluster is known-good, then prints the
  `KUBECONFIG` and `PATH` lines to run in your shell.
- `list [all]` shows the scenarios prepared in this cluster, with their time
  boxes and titles. `list all` shows every scenario of every pack.
- `inject N` breaks scenario N and prints its symptom and time box. `inject`
  and `blind` keep to one scenario at a time. In the app pack the symptom is
  an alert page, and `inject` returns only once the alert is firing.
- `check [N]` tests the injected scenario, or scenario N. It prints one line
  per condition, then `scenario N: fixed` or `scenario N: not fixed`. It never
  changes the fault or its fix. Checks 9, 23, 29, 30 and 31 send load, and
  check 23 restarts the `web` Deployment, so expect traffic and a rollout
  while they run. A check of the app pack takes over a minute, and in some
  scenarios it slows or fails a service for some seconds to test your fix.
- `reset` undoes the injected scenario, whatever state you left it in, and
  checks that the cluster is known-good again. Use it to give up, or before
  the next `inject`.
- `blind` injects a random prepared scenario and prints only its symptom and
  time box, not its number. Run `check` with no number to test it. `check`
  with a number is refused while a blind scenario is injected. In a blind
  round, `check` prints only the verdict, not the condition lines.
- `shift start|note|close|check|end|review` runs [a shift](#shift-mode) on
  the app pack. While one runs, `inject`, `blind` and `check` are refused, and
  `reset` gives the shift up.
- `teardown` deletes the cluster and everything the harness made, including
  its state directory. Run it before you set up a different pack.
- `help` prints the list of commands. It prints no fault and no fix.

A session looks like this:

```bash
bash g-gauntlet.sh setup core 1 2 3
bash g-gauntlet.sh list
bash g-gauntlet.sh inject 2
bash g-gauntlet.sh check 2
bash g-gauntlet.sh reset
bash g-gauntlet.sh teardown
```

The state directory is `~/.local/state/g-gauntlet` unless you set `G_HOME`. It
sits under your home directory because VM-based Docker engines on a Mac share
only that directory with their virtual machine. `G_SEED`, `G_VARIANT` and
`G_SHIFT_MINUTE` are for the recording runs, and you can ignore them. To play
the training pack, tear down any other pack first and run `bash g-gauntlet.sh
setup training 39 40`.

### The rules

1. **Only the gauntlet's cluster.** Every fault goes into `pg-gauntlet`. The
   harness refuses to start if a cluster of that name exists that it did not
   make, or if Docker points at a remote engine. Two scenarios keep their
   state beside the cluster and not in it: the object store of scenario 32 and
   the Terraform state of scenario 36.
2. **One pack per cluster.** Setup refuses a second pack until you tear the
   first one down.
3. **Known-good means one thing.** Reset returns the cluster to the state that
   section 8 of [08.03][c08.03-s8] defines: every workload Running and Ready,
   rollouts complete, and nothing left from the change. On the core pack,
   reset also checks the node files and etcd. On the app pack, reset also
   puts the services, their settings, the certificates and the database
   back, deletes the Jobs in `g-app`, and checks that orders arrive and no
   alert is firing.
4. **Check says whether, not why.** A check tests conditions and does not
   explain them. Read the condition that fails, then find out why it fails.
   `shift check` says less: it never says which cause is left.
5. **Blind play is on your honour.** The harness hides the number from its own
   output, not from the cluster. The namespace is `g-sNN` and every object
   carries the label `gauntlet.example/scenario`, as a person on call would
   see them. The app pack has no namespace for each scenario: all six share
   `g-app` and `g-mon`, and an alert carries no number. Do not look up the
   number. A shift is on your honour too: its schedule is in files in the
   state directory, which you should leave unread.
6. **Try before you read.** The fixes live in the recording scripts,
   `g-gauntlet-<pack>.sh`, and in the answers at the end of this appendix.
   Read either only after you have tried the fault. In the app pack,
   `app-base.sh`, `app-a.sh`, `app-b.sh` and `app/depot/main.go` also give
   answers away, and so do `shift.sh`, the `g-gauntlet-shift*.sh` scripts and
   the transcript `evidence/ap-G.txt`.
7. **Time boxes pace you, they do not score you.** When a box runs out, read
   the answer, keep going, or reset and move on.

### How the answers are hidden

Each scenario shows its symptom as output recorded on a GitHub-hosted runner,
and that output never comes with its answer. The headings carry the title that
`list` prints, which names the symptom and not the fault. The answers sit
together at the end of the appendix, one collapsed block per scenario, and the
summary line of each block names only the scenario number.

### The app pack

All six scenarios break the same small system. The namespace `g-app` holds
PostgreSQL 16, the orders service of [20.01][c20.01] with a few additions, a
stock service that it calls over TLS to reserve each order, and a load
generator whose steady traffic is 60 orders and 30 book reads a second. The
namespace `g-mon` holds Prometheus and Alertmanager. The pack's code, its
alert rules and the unit tests of the rules are in `labs/g-gauntlet/app/`.
Read `app/app_gauntlet.go` as you would the code of a service you are on call
for, and leave the rest of those files until you have tried a fault or played
a shift.

`inject` prints what the person on call gets: each firing alert with its name,
labels, summary, start time and runbook link, read from Alertmanager. The
runbook link leads to [the reading order for a slow
request](#where-does-a-slow-request-spend-its-time). To query the metrics:

```bash
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'ALERTS'
```

Every scenario's `check` in the pack has the same three lines. The service
meets its target under load for 45 seconds: at least 50 orders a second
offered, 99% of orders and of book reads succeed, and the 95th percentile of
orders is under half a second. No alert is firing. The harness's own test says
that the cause is gone. That test reads the program or the database directly,
so a fix unlike the recorded one may be judged not fixed; the fixes in the
recording scripts are the ones known to pass. In the recordings a restart of
every service never passed, and nor did the changes tried that only quietened
the alerts.

The pack was recorded on x86_64 runners and not on an arm64 host. How badly a
fault hurts depends partly on the CPU the services get. On a much faster
machine `inject` may give up after about five minutes without an alert.

### Shift mode

A scenario starts with one fault that you asked for. A shift is closer to being
on call. In up to 90 minutes the app pack's service is broken twice, on a
schedule you are not shown, and one alert fires that needs no action. The
second fault can arrive while you are still working on the first. The six
scenarios are fair after S10, and so is a shift.

It takes two terminals. Set the pack up with every scenario (`setup app`, no
numbers). Terminal one is the pager: it stays in the foreground, makes the
changes when they are due, prints each alert as it fires and resolves, and
writes the timeline. Terminal two is where you work, with the `KUBECONFIG` and
`PATH` lines that the pager prints.

```bash
# terminal one
bash g-gauntlet.sh shift start

# terminal two
bash g-gauntlet.sh shift note "paged, reading the callers first"
bash g-gauntlet.sh shift close ALERT "why it needs no action"
bash g-gauntlet.sh shift check
bash g-gauntlet.sh shift end
bash g-gauntlet.sh shift review FILE
bash g-gauntlet.sh reset
```

The first fault comes within 10 minutes and the second 10 to 30 minutes after
the first page, repaired or not. By about 50 minutes everything has happened,
but nothing tells you so: a `check` that says fixed does not end the shift.
`Ctrl-C` stops the pager only, and `shift start` resumes the same shift. A
change that fell due meanwhile is made then. While the pager is stopped
nothing is recorded: an alert that resolves then is written down when the
pager is back, and one that comes and goes, or fires again, is missed. Until
the shift ends, leave the `shift` and `work` directories of the state
directory unread: they say what was done.

`shift check` takes about two minutes. It wants the service on target, then no
alert firing (one you closed does not count), and only then tests both causes.
If the target or the alerts fail, it says so and stops. After the cause tests
it prints how many of the four conditions hold, not which cause is left. A
check that gets that far disturbs the service for some seconds, so errors or
slow calls right after it can be its own.

These lines are from a recorded shift on a runner, shortened so that a minute
of the schedule lasted 20 seconds. The first page:

<!-- gate: output -->
```text
16:29:08Z  FIRING    BooksErrorRatioHigh  More than 5% of GET /books answers are 5xx
16:29:08Z  FIRING    OrdersLatencyHigh  The 95th percentile of POST /orders is over 500 ms
16:29:08Z  FIRING    OrdersErrorRatioHigh  More than 5% of POST /orders answers are 5xx
```

A note, then a check after one repair:

<!-- gate: output -->
```text
$ g-gauntlet.sh shift note "paged; looking at the callers, then at the logs of orders"
noted
# ...
$ g-gauntlet.sh shift check
watching the service for about two minutes ...
measured over 45s: 60 orders/s offered, 0.650 of orders and 0.953 of book reads ok, p95 of orders 0.96s
not fixed: the service does not meet its target. The causes are not tested until it does.
```

`shift end` ends the shift whether or not it is fixed, so use `check` to test.
It makes the last check, which does not wait for the alert that needs no
action, prints the numbers, names the two scenarios so that you can open their
answers, and writes a report. The first of its numbers:

<!-- gate: output -->
```text
g-gauntlet: the shift has ended: fixed

shift length: 22m 22s
first fault: injected to page 0m 57s
  page to your first note: 0m 23s
  page to no alert firing: not before the second fault
second fault: no new page, an alert was already firing
  injection to your first note: 1m 20s
  injection to no alert firing: 4m 36s
orders that failed over the shift: 33.78% (a 99% target allows 1%; this is 33.8 times that)
# ...
```

Read them with care. A fault need not raise a page of its own, as the second
did not here. "First note" is when you wrote, not when you understood. "No
alert firing" comes some time after a repair, because an alert resolves late.
The failed share covers every order from the start to `shift end`, so quiet
minutes lower it, and it says nothing about a month. Your own checks are in it
too: each one that gets as far as the causes can make orders fail for some
seconds. A last line says what you did about the alert that needed no action.
It counts as repaired only if you changed the source of what set it off; a
change made elsewhere for it is not seen. None of this is a score.

The report is Markdown with the timeline filled in, and ends in a hand-over of
five lines: the state of the service, open risks, what you changed by hand,
what to watch, and the next step. It is written in the state directory, so
copy it before `teardown`. `shift review` checks that no placeholder is left,
that no section is empty, that a severity and a name are given, that each
fault has a cause and an impact with a number, that one action has a person
and a test that would show it works, and that the hand-over is filled in. No
program can judge whether your diagnosis was reasoned or your action is the
right one.

A shift draws its two faults from a list of pairs in
`labs/g-gauntlet/shift.sh`, each played on a runner with both orders of repair.
The list gives answers away, so read it afterwards.

### The scenario table

Each row gives the scenario's pack, its time box in minutes and its fair-after
stage. The titles are the ones `list` prints.

| # | Scenario | Pack | Time box (min) | Fair after |
|---|---|---|---|---|
| 1 | The API server does not answer | core | 15 | S5 |
| 2 | New Pods stay Pending with no events | core | 10 | S5 |
| 3 | Writes are refused while reads work | core | 20 | S5 |
| 4 | A node stops reporting | core | 15 | S4 |
| 5 | A new Pod on the worker never starts | core | 15 | S4 |
| 6 | A Pod that crash-loops right after it starts | core | 15 | S4 |
| 7 | A teammate's kubeconfig is refused | core | 20 | S5 |
| 8 | Pods evicted from the worker, over and over | core | 25 | S4 |
| 9 | A small HTTP service is slow under load | core | 25 | S4 |
| 10 | A Pod ended Failed: which death was it? | core | 15 | S4 |
| 11 | In-cluster name lookups fail and CoreDNS keeps restarting | core | 20 | S2 |
| 12 | An app's lookup of an external name makes several queries | core | 15 | S2 |
| 13 | Requests to a Service fail while its Pods look healthy | core | 10 | S2 |
| 14 | A new Deployment whose Pods never become Ready | core | 10 | S6 |
| 15 | Name lookups time out in one namespace | core | 15 | S2 |
| 16 | A claim and its Pod stay Pending | core | 15 | S6 |
| 17 | A namespace delete never finishes | core | 15 | S6 |
| 18 | A second namespace delete never finishes | core | 15 | S6 |
| 19 | Every new Pod in a namespace is refused | core | 15 | S8 |
| 20 | An autoscaler that does not scale | core | 30 | S6 |
| 21 | A scrape target that goes down after a release | core | 25 | S6 |
| 22 | A node drain that never finishes | core | 15 | S6 |
| 23 | Errors during a rolling restart | core | 30 | S6 |
| 24 | Uneven load across gRPC backends | core | 25 | S9 |
| 25 | A queued JobSet creates no Pods | gpu | 15 | S9 |
| 26 | A Pod waiting on a device claim | gpu | 20 | S9 |
| 27 | A GPU Pod ends Failed on the GPU node | gpu | 20 | S9 |
| 28 | GPU trainer Pods stay Pending | gpu | 25 | S9 |
| 29 | Inference requests slow down under steady load | gpu | 25 | S9 |
| 30 | Repeated prompts stop hitting the cache | gpu | 30 | S9 |
| 31 | Requests through the inference gateway return 500 | gpu | 25 | S9 |
| 32 | WAL archiving fails | data | 30 | S6 |
| 33 | A Helm release stuck after an upgrade | delivery | 15 | S7 |
| 34 | A CI runner Pod that does not start | delivery | 10 | S6 |
| 35 | A Deployment that ignores its overlay's replica count | delivery | 15 | S7 |
| 36 | A Terraform plan that reports a change nobody wrote | delivery | 20 | S10 |
| 37 | An Argo CD Application that does not sync | delivery | 20 | S7 |
| 38 | A cert-manager Certificate that never becomes Ready | delivery | 15 | S10 |
| 39 | A training job stops advancing (CPU stand-in) | training | 25 | S9 |
| 40 | A training job gets slower (CPU stand-in) | training | 20 | S9 |
| 41 | Orders and book lookups are failing | app | 25 | S10 |
| 42 | Orders are slow and failing | app | 25 | S10 |
| 43 | Orders are failing | app | 20 | S10 |
| 44 | Orders stop going through | app | 25 | S10 |
| 45 | Orders hang and then fail | app | 25 | S10 |
| 46 | Orders take too long | app | 25 | S10 |

## Where does a slow request spend its time

A slow or failing request spends its time in one layer, or waiting for the
next one. Start at the caller and move inwards. At each layer, ask how long
the request was there and how much of that was waiting on what comes next. The
first layer whose own share is large is where to look. A layer that only
waits is not the cause.

| Layer | The reading | Taught in |
|---|---|---|
| Client | Its own latency and error rate by route, not the server's. Time one request with `curl -w`. | [20.05, step 2][c20.05-step-2], [06.03, step 10c][c06.03-timing-curl] |
| Gateway | Time spent upstream, and how many upstream requests one client request became. | [02.08, step 16][c02.08-step-16], [06.03][c06.03] |
| Service | Duration and status by route, the error class in the logs, the spans of outgoing calls, CPU throttling, and profiles. | [06.01][c06.01], [06.02][c06.02], [19.02][c19.02], [20.05][c20.05] |
| Pool | Connections in use against the pool's size, and how often a caller waited or gave up. | [20.03, step 13][c20.03-step-13] |
| Database | `pg_stat_activity` for state, wait event and transaction age; `pg_stat_statements` for total time; `EXPLAIN (ANALYZE, BUFFERS)` for one statement. | [20.03, steps 2 to 4][c20.03-step-4], [step 11][c20.03-step-11], [step 13][c20.03-step-13], [15.07][c15.07] |
| Disk | Buffers read against buffers hit in the plan, I/O pressure, and the time each `fsync` takes. | [19.02, step 6b][c19.02-psi], [20.05, step 14][c20.05] |

Three habits make the table work. Compare each reading with what it was before
the alert. Count requests at both ends of a hop, because a layer can be busy
with work nobody asked for. Treat a restart or a larger limit as a test, not a
fix: if the symptom goes and you cannot say what was waiting on what, it can
come back.

The gauntlet's app pack has no gateway, so there the path goes from the load
generator to the orders service. It also collects no traces, and its
PostgreSQL runs with `fsync` off (never do that with data you need), so skip
the span and `fsync` readings there.

## The scenarios

Each scenario below shows the symptom as the harness printed it on a
GitHub-hosted runner, with `# ...` where lines are left out, and never the
fault or the fix. Play one with `bash g-gauntlet.sh setup PACK N`, `inject N`,
your own work, `check N` and `reset`. The answers are at the end of the
appendix, in one collapsed block per scenario.

### Scenario 1: The API server does not answer

Pack: core | Time box: 15 minutes | Fair after: S5

`kubectl` stops answering.

<!-- gate: output -->
```text
kubectl stops answering. The control-plane node is the container pg-gauntlet-control-plane; docker exec is the way into it.
$ kubectl get nodes --request-timeout=5s
context deadline exceeded - error from a previous attempt: EOF

$ docker exec pg-gauntlet-control-plane crictl ps -a --name kube-apiserver
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                                        NAMESPACE
987dbe682d49b       bec5f0e1e2eeb       6 seconds ago       Exited              kube-apiserver      1                   40e1779098cae       kube-apiserver-pg-gauntlet-control-plane   kube-system
```

Run `bash g-gauntlet.sh check 1` when you think it is fixed.

### Scenario 2: New Pods stay Pending with no events

Pack: core | Time box: 10 minutes | Fair after: S5

A new Pod stays Pending and never gets a node.

<!-- gate: output -->
```text
A new Pod in the namespace g-s02 stays Pending.
$ kubectl -n g-s02 get pod demo -o wide
NAME   READY   STATUS    RESTARTS   AGE   IP       NODE     NOMINATED NODE   READINESS GATES
demo   0/1     Pending   0          10s   <none>   <none>   <none>           <none>

$ kubectl -n g-s02 describe pod demo | sed -n '/^Events:/,$p'
Events:          <none>

$ kubectl -n kube-system get pods -l component=kube-scheduler
No resources found in kube-system namespace.
```

Run `bash g-gauntlet.sh check 2` when you think it is fixed.

### Scenario 3: Writes are refused while reads work

Pack: core | Time box: 20 minutes | Fair after: S5

Writes to the cluster fail with a database error. Reads still work.

<!-- gate: output -->
```text
Writes to the cluster fail while reads work.
$ kubectl -n g-s03 create configmap x --from-literal=a=b
error: failed to create configmap: etcdserver: mvcc: database space exceeded

$ kubectl get nodes
NAME                        STATUS   ROLES           AGE     VERSION
pg-gauntlet-control-plane   Ready    control-plane   3m9s    v1.37.0
pg-gauntlet-worker          Ready    <none>          2m55s   v1.37.0

$ kubectl get --raw /readyz; echo
ok
```

Run `bash g-gauntlet.sh check 3` when you think it is fixed.

### Scenario 4: A node stops reporting

Pack: core | Time box: 15 minutes | Fair after: S4

The worker node has stopped reporting and shows NotReady.

<!-- gate: output -->
```text
The worker node has stopped reporting.
$ kubectl get nodes
NAME                        STATUS     ROLES           AGE     VERSION
pg-gauntlet-control-plane   Ready      control-plane   4m3s    v1.37.0
pg-gauntlet-worker          NotReady   <none>          3m49s   v1.37.0

$ kubectl get node pg-gauntlet-worker -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}{"\n"}'
NodeStatusUnknown: Kubelet stopped posting node status.

$ kubectl get node pg-gauntlet-worker -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{"\n"}{end}'
node.kubernetes.io/unreachable:NoSchedule
node.kubernetes.io/unreachable:NoExecute
```

Run `bash g-gauntlet.sh check 4` when you think it is fixed.

### Scenario 5: A new Pod on the worker never starts

Pack: core | Time box: 15 minutes | Fair after: S4

A new Pod on the worker stays in ContainerCreating. The node is Ready.

<!-- gate: output -->
```text
A new Pod on the worker node stays ContainerCreating. The node is Ready.
$ kubectl get nodes
NAME                        STATUS   ROLES           AGE     VERSION
pg-gauntlet-control-plane   Ready    control-plane   4m13s   v1.37.0
pg-gauntlet-worker          Ready    <none>          3m59s   v1.37.0

$ kubectl -n g-s05 get pod demo -o wide
NAME   READY   STATUS              RESTARTS   AGE   IP       NODE                 NOMINATED NODE   READINESS GATES
demo   0/1     ContainerCreating   0          2s    <none>   pg-gauntlet-worker   <none>           <none>

$ kubectl -n g-s05 describe pod demo | sed -n '/^Events:/,$p'
Events:
  Type     Reason                  Age   From               Message
  ----     ------                  ----  ----               -------
  Normal   Scheduled               2s    default-scheduler  Successfully assigned g-s05/demo to pg-gauntlet-worker
  Warning  FailedCreatePodSandBox  2s    kubelet            Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network for sandbox "1300300ca89410f2e3512838792277d7fd6a701650d010185bba911c6de6e714": plugin type="g-missing" failed (add): failed to find plugin "g-missing" in path [/opt/cni/bin]
```

Run `bash g-gauntlet.sh check 5` when you think it is fixed.

### Scenario 6: A Pod that crash-loops right after it starts

Pack: core | Time box: 15 minutes | Fair after: S4

A Pod keeps failing and restarting.

<!-- gate: output -->
```text
A Pod in the namespace g-s06 keeps failing.
$ kubectl -n g-s06 get pod demo
NAME   READY   STATUS   RESTARTS     AGE
demo   0/1     Error    1 (1s ago)   2s

$ kubectl -n g-s06 describe pod demo | sed -n '/^Events:/,$p'
Events:
  Type     Reason     Age              From               Message
  ----     ------     ----             ----               -------
  Normal   Scheduled  2s               default-scheduler  Successfully assigned g-s06/demo to pg-gauntlet-worker
  Normal   Pulled     1s (x2 over 1s)  kubelet            spec.containers{app}: Container image "busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05" already present on machine and can be accessed by the pod
  Normal   Created    1s (x2 over 1s)  kubelet            spec.containers{app}: Container created
  Normal   Started    1s (x2 over 1s)  kubelet            spec.containers{app}: Container started
  Warning  BackOff    0s               kubelet            spec.containers{app}: Back-off restarting failed container app in pod demo_g-s06(4e7d25d8-b0a3-4419-917d-00f23282b248)

$ kubectl -n g-s06 logs demo
exec /bin/sleep: exec format error
```

Run `bash g-gauntlet.sh check 6` when you think it is fixed.

### Scenario 7: A teammate's kubeconfig is refused

Pack: core | Time box: 20 minutes | Fair after: S5

A teammate's kubeconfig no longer works. The admin kubeconfig still does.

<!-- gate: output -->
```text
A teammate's kubeconfig is $(dirname "$KUBECONFIG")/work/07/alice.kubeconfig. It no longer works for her.
$ kubectl --kubeconfig "$(dirname "$KUBECONFIG")/work/07/alice.kubeconfig" get pods -n g-s07
error: You must be logged in to the server (Unauthorized)

$ kubectl get pods -n g-s07
No resources found in g-s07 namespace.
```

Run `bash g-gauntlet.sh check 7` when you think it is fixed.

### Scenario 8: Pods evicted from the worker, over and over

Pack: core | Time box: 25 minutes | Fair after: S4

Pods of the scratch-writer Deployment keep ending Failed, and the worker node
reports a condition.

<!-- gate: output -->
```text
Pods of the scratch-writer Deployment in g-s08 keep ending Failed, and the worker node reports a condition.
$ kubectl -n g-s08 get pods
NAME                             READY   STATUS    RESTARTS   AGE
scratch-writer-b88646665-c8fgv   0/1     Error     0          18s
scratch-writer-b88646665-x5cgz   0/1     Pending   0          0s

$ kubectl -n g-s08 get pods --field-selector=status.phase=Failed -o jsonpath='{range .items[*]}{.status.reason}: {.status.message}{"\n"}{end}'
Evicted: The node was low on resource: ephemeral-storage. Threshold quantity: 84158Mi, available: 85972608Ki. 

$ kubectl describe node pg-gauntlet-worker | grep -E '^Taints:|DiskPressure'
Taints:             node.kubernetes.io/disk-pressure:NoSchedule
  DiskPressure     True    Tue, 22 Dec 2026 07:32:55 +0000   Tue, 22 Dec 2026 07:32:55 +0000   KubeletHasDiskPressure       kubelet has disk pressure
  Normal  NodeHasNoDiskPressure    77s   kubelet          Node pg-gauntlet-worker status is now: NodeHasNoDiskPressure
  Normal  NodeHasNoDiskPressure    34s   kubelet          Node pg-gauntlet-worker status is now: NodeHasNoDiskPressure
  Normal  NodeHasDiskPressure      14s   kubelet          Node pg-gauntlet-worker status is now: NodeHasDiskPressure
```

Run `bash g-gauntlet.sh check 8` when you think it is fixed.

### Scenario 9: A small HTTP service is slow under load

Pack: core | Time box: 25 minutes | Fair after: S4

A small HTTP service is slow under load.

<!-- gate: output -->
```text
A small HTTP service in g-s09 is slow under load. The CGI script of each request burns about 40 ms of CPU.
$ kubectl -n g-s09 get pods -l app=web
NAME                   READY   STATUS    RESTARTS   AGE
web-58d5b46f9c-dgnhk   1/1     Running   0          1s

A load of 25 requests, 0.3 s apart, sent from the worker node to the Pod:
25 requests from the worker node: median 93 ms
```

Run `bash g-gauntlet.sh check 9` when you think it is fixed.

### Scenario 10: A Pod ended Failed: which death was it?

Pack: core | Time box: 15 minutes | Fair after: S4

A Pod in g-s10 has ended Failed. Two variants show two different deaths.

Variant a, a container that exceeds its memory limit:

<!-- gate: output -->
```text
A Pod in the namespace g-s10 has ended Failed.
$ kubectl -n g-s10 get pod
NAME         READY   STATUS      RESTARTS   AGE
report-job   0/1     OOMKilled   0          6s
```

Variant b, an emptyDir that exceeds its sizeLimit:

<!-- gate: output -->
```text
A Pod in the namespace g-s10 has ended Failed.
$ kubectl -n g-s10 get pod
NAME         READY   STATUS   RESTARTS   AGE
report-job   0/1     Error    0          25s
```

Run `bash g-gauntlet.sh check 10` when you think it is fixed.

### Scenario 11: In-cluster name lookups fail and CoreDNS keeps restarting

Pack: core | Time box: 20 minutes | Fair after: S2

Every in-cluster name lookup fails.

<!-- gate: output -->
```text
Every in-cluster name lookup fails.
$ kubectl -n kube-system get pods -l k8s-app=kube-dns
NAME                       READY   STATUS    RESTARTS     AGE
coredns-5d6d9b9855-6kjc5   0/1     Running   1 (2s ago)   2s
coredns-5d6d9b9855-bs2bq   0/1     Running   0            2s

$ g_probe g-s11 probe "$G_BUSYBOX" nslookup kubernetes.default
;; connection timed out; no servers could be reached

nslookup: write to '10.96.0.10': Connection refused
```

Run `bash g-gauntlet.sh check 11` when you think it is fixed.

### Scenario 12: An app's lookup of an external name makes several queries

Pack: core | Time box: 15 minutes | Fair after: S2

An app that calls an external host name makes several DNS queries for each
lookup.

<!-- gate: output -->
```text
An app in g-s12 that calls an external host name makes several DNS queries for each lookup.
$ kubectl -n g-s12 exec deploy/ndots-app -- cat /etc/resolv.conf
search g-s12.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
options ndots:5
# ...
$ kubectl -n g-s12 exec deploy/ndots-app -- dig +search +showsearch +noall +comments +question api.github.com
;; Got answer:
;; WARNING: .local is reserved for Multicast DNS
;; You are currently testing what happens when an mDNS query is leaked to DNS
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 55000
# ...
;; Got answer:
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 26394
;; flags: qr rd; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 1
```

Run `bash g-gauntlet.sh check 12` when you think it is fixed.

### Scenario 13: Requests to a Service fail while its Pods look healthy

Pack: core | Time box: 10 minutes | Fair after: S2

A probe Pod's request to the Service fails, while the Pods look healthy.

<!-- gate: output -->
```text
A probe Pod's request to the Service web in g-s13 fails, while the Pods look healthy.
$ kubectl -n g-s13 get pods
NAME                   READY   STATUS    RESTARTS   AGE
web-6c4b97fc96-8jb8n   1/1     Running   0          1s
web-6c4b97fc96-gk6fc   1/1     Running   0          1s

$ g_probe g-s13 probe "$G_BUSYBOX" wget -q -T 5 -O - http://web.g-s13.svc
wget: download timed out

$ kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web
NAME        ADDRESSTYPE   PORTS     ENDPOINTS   AGE
web-njhxm   IPv4          <unset>   <unset>     9s
```

Run `bash g-gauntlet.sh check 13` when you think it is fixed.

### Scenario 14: A new Deployment whose Pods never become Ready

Pack: core | Time box: 10 minutes | Fair after: S6

Pods stay at 0/1 READY, and the Service has nothing to send traffic to.

<!-- gate: output -->
```text
Pods in g-s14 stay at 0/1 READY, and the Service web has nothing to send traffic to.
$ kubectl -n g-s14 get pods
NAME                   READY   STATUS    RESTARTS   AGE
web-7cd6978c6f-bknnv   0/1     Running   0          2s
web-7cd6978c6f-xsp6j   0/1     Running   0          2s

$ kubectl -n g-s14 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" ready="}{.conditions.ready}{"\n"}{end}'
10.244.1.31 ready=false
10.244.1.32 ready=false

$ kubectl -n g-s14 describe $(kubectl -n g-s14 get pods -l app=web -o name | head -n 1) | sed -n '/^Events:/,$p'
Events:
  Type     Reason     Age              From               Message
  ----     ------     ----             ----               -------
  Normal   Scheduled  2s               default-scheduler  Successfully assigned g-s14/web-7cd6978c6f-bknnv to pg-gauntlet-worker
  Normal   Pulled     2s               kubelet            spec.containers{app}: Container image "busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" already present on machine and can be accessed by the pod
  Normal   Created    2s               kubelet            spec.containers{app}: Container created
  Normal   Started    2s               kubelet            spec.containers{app}: Container started
  Warning  Unhealthy  1s (x2 over 2s)  kubelet            spec.containers{app}: Readiness probe failed: HTTP probe failed with statuscode: 404

$ kubectl -n g-s14 get events --field-selector reason=Unhealthy
LAST SEEN   TYPE      REASON      OBJECT                     MESSAGE
1s          Warning   Unhealthy   pod/web-7cd6978c6f-bknnv   Readiness probe failed: HTTP probe failed with statuscode: 404
1s          Warning   Unhealthy   pod/web-7cd6978c6f-xsp6j   Readiness probe failed: HTTP probe failed with statuscode: 404
```

Run `bash g-gauntlet.sh check 14` when you think it is fixed.

### Scenario 15: Name lookups time out in one namespace

Pack: core | Time box: 15 minutes | Fair after: S2

From the client Pod, name lookups time out, while the web Pods are Ready.

<!-- gate: output -->
```text
From the client Pod of g-s15, name lookups time out, while the web Pods are Ready.
$ kubectl -n g-s15 get pods
NAME                      READY   STATUS    RESTARTS   AGE
client-745c6c4bc8-dz76c   1/1     Running   0          9m38s
web-6c4b97fc96-55pbm      1/1     Running   0          9m45s
web-6c4b97fc96-xg9mr      1/1     Running   0          9m42s

$ kubectl -n g-s15 get endpointslice -l kubernetes.io/service-name=web
NAME        ADDRESSTYPE   PORTS   ENDPOINTS                AGE
web-46d75   IPv4          8080    10.244.1.9,10.244.1.10   10m

$ kubectl -n g-s15 exec deploy/client -- curl -sS -m 5 http://web.g-s15.svc.cluster.local
curl: (28) Resolving timed out after 5000 milliseconds
command terminated with exit code 28

$ kubectl -n g-s15 exec deploy/client -- timeout 12 nslookup web.g-s15.svc.cluster.local
;; connection timed out; no servers could be reached

command terminated with exit code 1
```

Run `bash g-gauntlet.sh check 15` when you think it is fixed.

### Scenario 16: A claim and its Pod stay Pending

Pack: core | Time box: 15 minutes | Fair after: S6

A Pod in `g-s16` is stuck Pending, and the claim it mounts is Pending too.

<!-- gate: output -->
```text
A Pod in the namespace g-s16 is Pending, and so is the claim it mounts.
$ kubectl get pod app -n g-s16
NAME   READY   STATUS    RESTARTS   AGE
app    0/1     Pending   0          0s
# ...
$ kubectl describe pvc data -n g-s16 | sed -n '/^Events:/,$p'
Events:
```

Run `bash g-gauntlet.sh check 16` when you think it is fixed.

### Scenario 17: A namespace delete never finishes

Pack: core | Time box: 15 minutes | Fair after: S6

A namespace, `g-s17-victim`, stays Terminating after a delete.

<!-- gate: output -->
```text
kubectl delete namespace g-s17-victim was run. The namespace is still there.
$ kubectl get namespace g-s17-victim
NAME           STATUS        AGE
g-s17-victim   Terminating   6s
# ...
$ kubectl get apiservice | grep -E 'NAME|False'
# ...
v1alpha1.ghost.example.com        g-s17/ghost-api   False (ServiceNotFound)   6s
```

Run `bash g-gauntlet.sh check 17` when you think it is fixed.

### Scenario 18: A second namespace delete never finishes

Pack: core | Time box: 15 minutes | Fair after: S6

The namespace `g-s18` stays Terminating after its delete. Its conditions name
content and finalizers that remain, and the object that holds them already has
a deletion timestamp.

<!-- gate: output -->
```text
kubectl delete ns g-s18 was run. The namespace is still there.
$ kubectl get namespace g-s18
NAME    STATUS        AGE
g-s18   Terminating   8s
# ...
2026-12-22T04:44:57Z ["gauntlet.example/cleanup"]
```

Run `bash g-gauntlet.sh check 18` when you think it is fixed.

### Scenario 19: Every new Pod in a namespace is refused

Pack: core | Time box: 15 minutes | Fair after: S8

No Pod can be created in `g-s19`. The Deployment `web` has no Pods, and its
ReplicaSet reports that a webhook call failed.

<!-- gate: output -->
```text
A new Deployment in the namespace g-s19 has no Pods.
$ kubectl get deployment web -n g-s19
NAME   READY   UP-TO-DATE   AVAILABLE   AGE
web    0/1     0            0           0s
$ kubectl get pods -n g-s19
No resources found in g-s19 namespace.
$ kubectl get events -n g-s19 --field-selector reason=FailedCreate
LAST SEEN   TYPE      REASON         OBJECT                      MESSAGE
```

Run `bash g-gauntlet.sh check 19` when you think it is fixed.

### Scenario 20: An autoscaler that does not scale

Pack: core | Time box: 30 minutes | Fair after: S6

The HPA `web` in `g-s20` does not scale. Its CPU target reads `<unknown>`, and
`kubectl top nodes` says the Metrics API is not available.

<!-- gate: output -->
```text
The HorizontalPodAutoscaler web in the namespace g-s20 does not scale.
$ kubectl get hpa web -n g-s20
NAME   REFERENCE        TARGETS              MINPODS   MAXPODS   REPLICAS   AGE
web    Deployment/web   cpu: <unknown>/50%   1         3         1          2s
# ...
$ kubectl top nodes
error: Metrics API not available
$ kubectl get apiservice v1beta1.metrics.k8s.io
```

Run `bash g-gauntlet.sh check 20` when you think it is fixed.

### Scenario 21: A scrape target that goes down after a release

Pack: core | Time box: 25 minutes | Fair after: S6

The app's target in the Prometheus of `g-s21` is down, and the app's series
have stopped.

<!-- gate: output -->
```text
job=bookstore health=down lastError=sample limit exceeded
# ...
up{job=bookstore} = 0
# ...
prometheus_target_scrapes_exceeded_sample_limit_total = 1
```

Run `bash g-gauntlet.sh check 21` when you think it is fixed.

### Scenario 22: A node drain that never finishes

Pack: core | Time box: 15 minutes | Fair after: S6

A drain of a worker for maintenance does not finish. It keeps failing to evict
the Pods of `web`, and the worker is left cordoned.

<!-- gate: output -->
```text
Draining the worker for maintenance does not finish.
# ...
$ kubectl get nodes
NAME                        STATUS                     ROLES           AGE   VERSION
pg-gauntlet-control-plane   Ready                      control-plane   87s   v1.37.0
pg-gauntlet-worker          Ready,SchedulingDisabled   <none>          77s   v1.37.0
```

Run `bash g-gauntlet.sh check 22` when you think it is fixed.

### Scenario 23: Errors during a rolling restart

Pack: core | Time box: 30 minutes | Fair after: S6

During a deploy of `web` in `g-s23`, a fraction of a percent of the requests
through the ingress fail. Most requests still succeed.

<!-- gate: output -->
```text
$ kubectl rollout restart deploy/web -n g-s23
deployment.apps/web restarted
$ kubectl rollout status deploy/web -n g-s23 --timeout=180s | tail -n 1
deployment "web" successfully rolled out
# ...
Code  -1 : 8 (0.1 %)
Code 200 : 5969 (99.5 %)
Code 502 : 23 (0.4 %)
All done 6000 calls (plus 8 warmup)
```

Run `bash g-gauntlet.sh check 23` when you think it is fixed.

### Scenario 24: Uneven load across gRPC backends

Pack: core | Time box: 25 minutes | Fair after: S9

A client holds one gRPC channel to the `grpc` Service and makes 300 calls. The
per-Pod count names a single Pod, and the other two replicas get nothing.

<!-- gate: output -->
```text
$ kubectl get pods -n g-s24 -l app=grpc
NAME                   READY   STATUS    RESTARTS   AGE
grpc-d47d4d67b-5czxk   1/1     Running   0          10s
grpc-d47d4d67b-ctztb   1/1     Running   0          10s
grpc-d47d4d67b-ws27z   1/1     Running   0          10s
# ...
grpc-d47d4d67b-5czxk: 300
```

Run `bash g-gauntlet.sh check 24` when you think it is fixed.

### Scenario 25: A queued JobSet creates no Pods

Pack: gpu | Time box: 15 minutes | Fair after: S9

A training JobSet in the queue for g-s25 never starts, although the nodes have
room for it. It has no Pods, and its Kueue Workload shows no reservation.

<!-- gate: output -->
```text
A JobSet submitted to the queue in g-s25 does not start, and the nodes have room.
$ kubectl get jobset -n g-s25
NAME    TERMINALSTATE   RESTARTS   COMPLETED   SUSPENDED   AGE
train                   0                      true        7s

$ kubectl get pods -n g-s25
No resources found in g-s25 namespace.

$ kubectl get workloads.kueue.x-k8s.io -n g-s25
NAME                 QUEUE      RESERVED IN   ADMITTED   FINISHED   AGE
jobset-train-b0651   g-s25-lq                                       7s
```

Run `bash g-gauntlet.sh check 25` when you think it is fixed.

### Scenario 26: A Pod waiting on a device claim

Pack: gpu | Time box: 20 minutes | Fair after: S9

A Pod in g-s26 stays Pending. The scheduler's event says that a claim could
not be allocated, but it does not say why, and the claim the Pod uses is still
pending.

<!-- gate: output -->
```text
A Pod in g-s26 stays Pending.
$ kubectl get pods -n g-s26
NAME      READY   STATUS    RESTARTS   AGE
dra-pod   0/1     Pending   0          3s

$ kubectl get events -n g-s26 --field-selector reason=FailedScheduling -o custom-columns=REASON:.reason,MESSAGE:.message
REASON             MESSAGE
FailedScheduling   0/2 nodes are available: 1 cannot allocate all claims, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.

$ kubectl get resourceclaim -n g-s26
NAME                STATE     AGE
dra-pod-gpu-n45sx   pending   3s
```

Run `bash g-gauntlet.sh check 26` when you think it is fixed.

### Scenario 27: A GPU Pod ends Failed on the GPU node

Pack: gpu | Time box: 20 minutes | Fair after: S9

A GPU Pod pinned to the worker in g-s27 ends Failed with an admission error.
The node still shows four GPUs as capacity, but none as allocatable.

<!-- gate: output -->
```text
A GPU Pod pinned to the worker in g-s27 ends in an error.
$ kubectl get pods -n g-s27
NAME      READY   STATUS                     RESTARTS   AGE
gpu-pod   0/1     UnexpectedAdmissionError   0          0s

$ kubectl get pod gpu-pod -n g-s27 -o jsonpath='{.status.phase}{" "}{.status.reason}{"\n"}{.status.message}{"\n"}'
Failed UnexpectedAdmissionError
Pod was rejected: Allocate failed due to no healthy devices present; cannot allocate unhealthy devices example.com/gpu, which is unexpected

$ kubectl get node pg-gauntlet-worker -o jsonpath='example.com/gpu capacity {.status.capacity.example\.com/gpu}, allocatable {.status.allocatable.example\.com/gpu}{"\n"}'
example.com/gpu capacity 4, allocatable 0
```

Run `bash g-gauntlet.sh check 27` when you think it is fixed.

### Scenario 28: GPU trainer Pods stay Pending

Pack: gpu | Time box: 25 minutes | Fair after: S9

The GPU trainer Pods in g-s28 are Pending. The scheduler says that the GPU
worker is tainted and unschedulable, and the node reads Ready, so a quick look
at the node list does not explain the problem.

<!-- gate: output -->
```text
The GPU trainer Pods in g-s28 are Pending, and the GPU node reads Ready.
$ kubectl get pods -n g-s28
NAME                       READY   STATUS    RESTARTS   AGE
trainer-6f968fd45b-8m6vl   0/1     Pending   0          6s
trainer-6f968fd45b-vjhxf   0/1     Pending   0          7s

$ kubectl get events -n g-s28 --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message --no-headers | sort -u | head -n 1 | cut -c1-230
0/2 nodes are available: 1 node(s) had untolerated taint(s), 1 node(s) were unschedulable. preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.

$ kubectl get nodes
NAME                        STATUS                     ROLES           AGE     VERSION
pg-gauntlet-control-plane   Ready                      control-plane   3m53s   v1.37.0
pg-gauntlet-worker          Ready,SchedulingDisabled   <none>          3m38s   v1.37.0
```

Run `bash g-gauntlet.sh check 28` when you think it is fixed.

### Scenario 29: Inference requests slow down under steady load

Pack: gpu | Time box: 25 minutes | Fair after: S9

Under a steady load of four users, the inference service in g-s29 is much
slower than it was at set-up. The engine has requests waiting, but its KV
cache is almost empty.

<!-- gate: output -->
```text
Under steady load of 4 users, requests to the inference service in g-s29 are much slower than at set-up.
$ kubectl -n g-s29 get pods
NAME                    READY   STATUS    RESTARTS   AGE
load-5994f86b64-jvpw7   1/1     Running   0          9s
sim-b94d9f9b8-zjjbj     1/1     Running   0          10s

$ kubectl -n g-s29 get configmap baseline -o jsonpath='the client p95 measured at set-up: {.data.p95_ms} ms{"\n"}'
the client p95 measured at set-up: 1081 ms

$ kubectl -n g-s29 logs deployment/load --since=20s | awk '$1 == "C" && $2 == "200" {n++; s += $3; if ($3 > m) m = $3} END {printf "last 20 s: %d requests, mean %.2f s, slowest %.2f s\n", n, s / n, m}'
last 20 s: 10 requests, mean 2.83 s, slowest 3.89 s
# ...
vllm:kv_cache_usage_perc{model_name="chat-sim"} 0.046875
vllm:num_requests_running{model_name="chat-sim"} 1
vllm:num_requests_waiting{model_name="chat-sim"} 3
```

Run `bash g-gauntlet.sh check 29` when you think it is fixed.

### Scenario 30: Repeated prompts stop hitting the cache

Pack: gpu | Time box: 30 minutes | Fair after: S9

Repeated system prompts no longer hit the prefix cache. Across the three
simulator replicas in g-s30-pool, the hit ratio is 44 percent, and the check
wants at least 80 percent.

<!-- gate: output -->
```text
Repeated system prompts no longer hit the prefix cache in g-s30-pool: the hit ratio over the prompt script is far below the healthy figure.
# ...
pod/vllm-sim-88dd4bb5b-9w4dn       hits   4480  queries  10441
pod/vllm-sim-88dd4bb5b-h4qwh       hits   2880  queries   4564
pod/vllm-sim-88dd4bb5b-l6kr8       hits   2880  queries   8476
all replicas                       hits  10240  queries  23481  (44%)
```

Run `bash g-gauntlet.sh check 30` when you think it is fixed.

### Scenario 31: Requests through the inference gateway return 500

Pack: gpu | Time box: 25 minutes | Fair after: S9

Every request through the inference gateway returns 500 within milliseconds.
The model server Pods in g-s30-pool are Running and Ready. This scenario uses
the stack from scenario 30.

<!-- gate: output -->
```text
Every request through the inference gateway returns 500 within milliseconds, while the model server Pods are Ready.
$ kubectl -n g-s30-pool get pods -l app=vllm-sim
# ...
NAME                       READY   STATUS    RESTARTS   AGE
vllm-sim-88dd4bb5b-9w4dn   1/1     Running   0          3m8s
vllm-sim-88dd4bb5b-h4qwh   1/1     Running   0          3m10s
vllm-sim-88dd4bb5b-l6kr8   1/1     Running   0          3m9s
500 in 0.007109s
500 in 0.002870s
500 in 0.002610s
```

Run `bash g-gauntlet.sh check 31` when you think it is fixed.

### Scenario 32: WAL archiving fails

Pack: data | Time box: 30 minutes | Fair after: S6

WAL archiving has stopped. The Cluster `db` in `g-s32` archives no WAL, and
its archiver keeps failing.

<!-- gate: output -->
```text
The CloudNativePG Cluster in g-s32 archives no WAL: the archiver keeps failing.
$ kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
ContinuousArchiving=False ContinuousArchivingFailing

$ kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT failed_count, last_failed_time > last_archived_time FROM pg_stat_archiver"
1|t
```


Run `bash g-gauntlet.sh check 32` when you think it is fixed.

### Scenario 33: A Helm release stuck after an upgrade

Pack: delivery | Time box: 15 minutes | Fair after: S7

The release `ci-app` in `g-s33` has new Pods that never become ready, and its
newest revision is `failed`.

<!-- gate: output -->
```text
The new Pods of the release ci-app in g-s33 never become ready.
$ helm history ci-app -n g-s33
REVISION    UPDATED                     STATUS      CHART           APP VERSION DESCRIPTION
1           Tue Dec 22 19:50:18 2026    deployed    ci-app-0.1.0    1.0         Install complete
2           Tue Dec 22 19:50:26 2026    failed      ci-app-0.1.0    1.0         Upgrade "ci-app" failed: context deadline exceeded

$ kubectl -n g-s33 get pods
NAME                      READY   STATUS             RESTARTS   AGE
ci-app-7d545f4558-cm9kn   0/1     ImagePullBackOff   0          40s
ci-app-f54b88c7b-8bcsw    1/1     Running            0          48s
ci-app-f54b88c7b-ttcq4    1/1     Running            0          48s
```


Run `bash g-gauntlet.sh check 33` when you think it is fixed.

### Scenario 34: A CI runner Pod that does not start

Pack: delivery | Time box: 10 minutes | Fair after: S6

A CI runner does not start after a change. The rollout of `ci-runner` in
`g-s34` has stalled with one Pod in ErrImagePull.

<!-- gate: output -->
```text
A new CI runner Pod in g-s34 does not start, and the rollout has stalled.
$ kubectl -n g-s34 get pods
NAME                         READY   STATUS         RESTARTS   AGE
ci-runner-555659699-hfdx4    0/1     ErrImagePull   0          2s
ci-runner-6b6c8d58cb-rk558   1/1     Running        0          57s

$ kubectl -n g-s34 rollout status deploy/ci-runner --timeout=15s; echo "exit code: $?"
Waiting for deployment "ci-runner" rollout to finish: 1 old replicas are pending termination...
error: timed out waiting for the condition
exit code: 1
```


The container never ran, so its logs are empty. The Events carry the error:

<!-- gate: output -->
```text
$ kubectl -n g-s34 describe $(kubectl -n g-s34 get pods --field-selector status.phase=Pending -o name) | sed -n '/^Events:/,$p'
Events:
  Type     Reason     Age               From               Message
  ----     ------     ----              ----               -------
  Normal   Scheduled  17s               default-scheduler  Successfully assigned g-s34/ci-runner-555659699-hfdx4 to pg-gauntlet-worker
  Normal   BackOff    16s               kubelet            spec.containers{runner}: Back-off pulling image "registry.k8s.io/pause:9.99-missing"
  Warning  Failed     16s               kubelet            spec.containers{runner}: Error: ImagePullBackOff
  Normal   Pulling    6s (x2 over 17s)  kubelet            spec.containers{runner}: Pulling image "registry.k8s.io/pause:9.99-missing"
  Warning  Failed     5s (x2 over 17s)  kubelet            spec.containers{runner}: Failed to pull image "registry.k8s.io/pause:9.99-missing": rpc error: code = NotFound desc = failed to pull and unpack image "registry.k8s.io/pause:9.99-missing": failed to resolve reference "registry.k8s.io/pause:9.99-missing": registry.k8s.io/pause:9.99-missing: not found
  Warning  Failed     5s (x2 over 17s)  kubelet            spec.containers{runner}: Error: ErrImagePull
```


Run `bash g-gauntlet.sh check 34` when you think it is fixed.

### Scenario 35: A Deployment that ignores its overlay's replica count

Pack: delivery | Time box: 15 minutes | Fair after: S7

After `kubectl apply -k` on the overlay, the Deployment in `g-s35` still runs
one replica. The overlay asks for three.

<!-- gate: output -->
```text
After kubectl apply -k on the overlay, the Deployment in g-s35 stays at one replica. The files are in work/35 in the directory that holds the kubeconfig.
$ kubectl -n g-s35 get deploy
NAME          READY   UP-TO-DATE   AVAILABLE   AGE
catalog-api   1/1     1            1           1s

$ (cd "$(dirname "$KUBECONFIG")/work/35" && kubectl kustomize overlay | grep replicas); echo "exit code: ${PIPESTATUS[0]}"
  replicas: 1
exit code: 0
```


Run `bash g-gauntlet.sh check 35` when you think it is fixed.

### Scenario 36: A Terraform plan that reports a change nobody wrote

Pack: delivery | Time box: 20 minutes | Fair after: S10

A scheduled Terraform plan exits 2 and shows a label change that nobody wrote
in the code.

<!-- gate: output -->
```text
A scheduled Terraform plan reports a change that nobody wrote. The root is work/36/tf in the directory that holds the kubeconfig.
$ terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" plan -detailed-exitcode -input=false -no-color; echo "exit code: $?"
kubernetes_namespace_v1.managed: Refreshing state... [id=g-s36-managed]
```


<!-- gate: output -->
```text
Terraform will perform the following actions:

  # kubernetes_namespace_v1.managed will be updated in-place
  ~ resource "kubernetes_namespace_v1" "managed" {
        id                               = "g-s36-managed"
        # (1 unchanged attribute hidden)

      ~ metadata {
          ~ generation       = 0 -> (known after apply)
          ~ labels           = {
              ~ "pod-security.kubernetes.io/enforce-version" = "v1.25" -> "latest"
                # (5 unchanged elements hidden)
            }
            name             = "g-s36-managed"
          ~ resource_version = "1038" -> (known after apply)
            # (1 unchanged attribute hidden)
        }
    }

Plan: 0 to add, 1 to change, 0 to destroy.
```


<!-- gate: output -->
```text
exit code: 2
```


Run `bash g-gauntlet.sh check 36` when you think it is fixed.

### Scenario 37: An Argo CD Application that does not sync

Pack: delivery | Time box: 20 minutes | Fair after: S7

Nothing deploys. The Application `g-s37-web` in `g-s37-argocd` does not sync,
and its sync status reads Unknown.

<!-- gate: output -->
```text
Nothing new deploys: the Application g-s37-web in g-s37-argocd does not sync.
$ kubectl -n g-s37-argocd get application g-s37-web
NAME        SYNC STATUS   HEALTH STATUS
g-s37-web   Unknown       Unknown
```

Run `bash g-gauntlet.sh check 37` when you think it is fixed.

### Scenario 38: A cert-manager Certificate that never becomes Ready

Pack: delivery | Time box: 15 minutes | Fair after: S10

A Certificate in `g-s38` stays not Ready, and no Secret appears for it.

<!-- gate: output -->
```text
A Certificate in the namespace g-s38 never becomes Ready.
$ kubectl get certificate -n g-s38
NAME        READY   SECRET      AGE
g-s38-tls   False   g-s38-tls   0s
```


<!-- gate: output -->
```text
$ kubectl get certificaterequest -n g-s38
NAME          APPROVED   DENIED   READY   ISSUER          REQUESTER                                              AGE
g-s38-tls-1   True                False   g-s38-ca-typo   system:serviceaccount:g-s38-certmanager:cert-manager   0s
```


Run `bash g-gauntlet.sh check 38` when you think it is fixed.

### Scenario 39: A training job stops advancing (CPU stand-in)

Pack: training | Time box: 25 minutes | Fair after: S9

A training run has not moved for a while, and its Pods all look healthy.

<!-- gate: output -->
```text
A training job in g-s39 has stopped learning. Its Pods are Running.
$ kubectl get jobset,pods -n g-s39
NAME                           TERMINALSTATE   RESTARTS   COMPLETED   SUSPENDED   STARTTIME   AGE
jobset.jobset.x-k8s.io/train                   0                                              79s
# ...
NAME                       READY   STATUS    RESTARTS   AGE
pod/train-rank-0-0-fcclh   1/1     Running   0          79s
pod/train-rank-1-0-thgmz   1/1     Running   0          79s
# ...
$ kubectl logs -n g-s39 -l jobset.sigs.k8s.io/jobset-name=train --tail=1 --prefix
[pod/train-rank-0-0-fcclh/trainer] t=1797964933.340 rank=0 step=250 loss=1.0082 step_s=0.046
[pod/train-rank-1-0-thgmz/trainer] t=1797964933.340 rank=1 step=250 loss=1.0056 step_s=0.046
# ...
$ kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- http://127.0.0.1:9090/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | .labels.alertname + " " + (.labels.pod // "")'
TrainRankScrapeFailing train-rank-1-0
TrainRankMissing 
TrainNoProgress 
TrainGoodputLow 
```

Run `bash g-gauntlet.sh check 39` when you think it is fixed.

### Scenario 40: A training job gets slower (CPU stand-in)

Pack: training | Time box: 20 minutes | Fair after: S9

Steps are slower than they were at the start. No Pod has restarted.

<!-- gate: output -->
```text
A training job in g-s40 is slower than when it started. Its three Pods are Running and none restarted.
$ kubectl get pods -n g-s40
NAME     READY   STATUS    RESTARTS   AGE
rank-0   1/1     Running   0          106s
rank-1   1/1     Running   0          106s
rank-2   1/1     Running   0          106s
$ kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- 'http://127.0.0.1:9090/api/v1/alerts' | jq -r '.data.alerts[] | select(.state == "firing") | .labels.alertname'
TrainStraggler
$ kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=sum by (rank) (rate(train_steps_total[30s]))' http://127.0.0.1:9090/api/v1/query | jq -r '.data.result | sort_by(.metric.rank)[] | "rank " + .metric.rank + ": " + (.value[1] | tonumber * 100 | round / 100 | tostring) + " steps per second"'
rank 0: 4.8 steps per second
rank 1: 4.76 steps per second
rank 2: 4.8 steps per second
```

Run `bash g-gauntlet.sh check 40` when you think it is fixed.

### Scenario 41: Orders and book lookups are failing

Pack: app | Time box: 25 minutes | Fair after: S10

Orders answer with errors and are slow, and some book lookups fail.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T07:42:18Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 41` when you think it is fixed.

### Scenario 42: Orders are slow and failing

Pack: app | Time box: 25 minutes | Fair after: S10

Orders are slow, and many of them fail.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T07:48:53Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

ALERT    OrdersLatencyHigh
labels   namespace=g-app service=orders severity=page
summary  The 95th percentile of POST /orders is over 500 ms
started  2026-12-24T07:48:53Z
# ...

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 42` when you think it is fixed.

### Scenario 43: Orders are failing

Pack: app | Time box: 20 minutes | Fair after: S10

Orders come back as errors.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T07:55:43Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 43` when you think it is fixed.

### Scenario 44: Orders stop going through

Pack: app | Time box: 25 minutes | Fair after: S10

Orders have stopped going through.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T08:46:43Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

ALERT    OrdersLatencyHigh
labels   namespace=g-app service=orders severity=page
summary  The 95th percentile of POST /orders is over 500 ms
started  2026-12-24T08:46:43Z
# ...

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 44` when you think it is fixed.

### Scenario 45: Orders hang and then fail

Pack: app | Time box: 25 minutes | Fair after: S10

Orders sit for a while and then fail, and book lookups fail with them.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    BooksErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of GET /books answers are 5xx
started  2026-12-24T08:53:33Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T08:53:33Z
# ...

ALERT    OrdersLatencyHigh
labels   namespace=g-app service=orders severity=page
summary  The 95th percentile of POST /orders is over 500 ms
started  2026-12-24T08:53:33Z
# ...

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 45` when you think it is fixed.

### Scenario 46: Orders take too long

Pack: app | Time box: 25 minutes | Fair after: S10

Orders take too long, and many requests fail.

<!-- gate: output -->
```text
You are on call for the orders service, and this arrived:

ALERT    BooksErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of GET /books answers are 5xx
started  2026-12-24T08:59:28Z
runbook  https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/appendix/G-mastery-path.md#where-does-a-slow-request-spend-its-time

ALERT    OrdersErrorRatioHigh
labels   namespace=g-app service=orders severity=page
summary  More than 5% of POST /orders answers are 5xx
started  2026-12-24T08:59:28Z
# ...

ALERT    OrdersLatencyHigh
labels   namespace=g-app service=orders severity=page
summary  The 95th percentile of POST /orders is over 500 ms
started  2026-12-24T08:59:33Z
# ...

The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon.
```

Run `bash g-gauntlet.sh check 46` when you think it is fixed.

## Public postmortems

Each incident below has a public write-up of its own. OpenAI comes first.
The guide cites one of them today, the Zalando DNS outage, in 02.07 (entry
3). No entry is an admission webhook incident or a certificate expiry
incident. No primary source for either could be read, so neither is listed,
rather than cited from a second-hand account.

### 1. OpenAI, 11 December 2024: a telemetry service overloads the control plane

OpenAI deployed a new telemetry service to collect detailed Kubernetes
control-plane metrics. Its configuration made every node in each cluster run
resource-intensive API operations, and that cost grew with the size of the
cluster. The API servers became overwhelmed, and DNS caching made the issue
far less visible. The impact ran from 3:16 PM to 7:38 PM PST on 11 December
2024. Recovery included scaling up the API servers, and the follow-up work
includes break-glass access for engineers.

- Source: [OpenAI status incident][src-01]
- Chapters: [19.05 Control-plane failure drills][c19.05],
  [11.03 API Priority and Fairness][c11.03],
  [11.09 Performance and scalability][c11.09],
  [02.03 DNS and service discovery][c02.03],
  [08.01 Cluster lifecycle][c08.01],
  [07.07 Preview environments and fleet upgrade waves][c07.07]
- Gauntlet: scenario 1, The API server does not answer. The API goes away
  while Pods on the worker keep serving. Scenarios 11 and 12 are the nearest
  on DNS, which the source mentions only as a caching effect.

### 2. Datadog, 8 March 2023: an OS update removes the CNI routing rules

A security patch for systemd reached Ubuntu 22.04 nodes on 7 March 2023, and
it restarted systemd-networkd on nodes that were already running. Since
systemd 248, systemd-networkd flushes IP rules that it does not know about
when it starts, so the rules Cilium had created were deleted. More than 60
percent of instances lost network connectivity between 06:00 and 07:00 UTC on
8 March 2023, across several regions and more than one cloud provider.
Datadog published the impact analysis on 24 May 2023 and the recovery analysis
on 16 June 2023.

- Source: [Datadog impact analysis][src-02]
- Chapters: [19.04 Node maintenance, failure and replacement][c19.04],
  [19.03 The Pod start path, the container runtime and node debugging][c19.03],
  [02.01 The networking model][c02.01],
  [19.07 Upgrades you run: kubeadm, certificates, skew and removed
  APIs][c19.07],
  [08.01 Cluster lifecycle][c08.01]
- Gauntlet: scenario 5, A new Pod on the worker never starts. This is a loose
  echo. Node networking breaks from outside Kubernetes, but the failure here
  is in IP rules and the Pods lost connectivity.

### 3. Zalando, 7 January 2019: total DNS outage from CoreDNS OOM kills

On Monday 7 January 2019, a Node.js client that did not cache lookups, short
connection lifetimes and the ndots 5 search list multiplied the number of DNS
queries. The post counts about ten queries for each external name. CoreDNS
Pods had a 100Mi memory limit, were OOM-killed in the spike and kept being
killed, so cluster DNS failed for over an hour. The post also notes that
vertical autoscaling did not cover CoreDNS. Monitoring ran inside the cluster
and went down with DNS, so the on-call engineer was not paged automatically,
and recovery took longer.

- Source: [Zalando DNS outage post-mortem][src-03]
- Guide: already cited in [02.07][c0207-zalando], where the text says the
  cause was CoreDNS memory, not conntrack.
- Chapters: [02.03 DNS and service discovery][c02.03],
  [02.07 The Service data path: kube-proxy, nftables, conntrack and
  packets][c02.07],
  [06.04 Autoscaling][c06.04],
  [06.08 Platform alerting and Prometheus at scale][c06.08]
- Gauntlet: scenario 12, An app's lookup of an external name makes several
  queries; scenario 10, A Pod ended Failed: which death was it?; scenario 11,
  In-cluster name lookups fail and CoreDNS keeps restarting.

### 4. Zalando, 11 June 2019: a kubelet rate limit breaks builds

An unplanned rescale left one node for the builder Pods. Rapid Pod creation
and deletion on that node made the kubelet several minutes slow to update Pod
statuses, so kube2iam did not get the Pod IP in time. Builder Pods could not
obtain AWS IAM credentials, and builds timed out for almost an hour. The
kubelet's default limit for API server requests was 5 per second. The team
scaled the cluster up by hand, then raised the limit to 50 through a global
cluster configuration.

- Source: [Zalando kubelet QPS post-mortem][src-04]
- Chapters: [19.01 Kubelet configuration, eviction and node resource
  managers][c19.01],
  [11.03 API Priority and Fairness][c11.03],
  [19.04 Node maintenance, failure and replacement][c19.04]
- Gauntlet: scenario 4, A node stops reporting. A loose echo: in this incident
  the kubelet kept running but fell behind, where in the scenario the node
  stops reporting.

### 5. Grafana Labs, 19 July 2019: priority classes cause a preemption cascade

Grafana Labs rolled out four priority classes on 18 July 2019, with medium as
the default for Pods that named none. On 19 July an engineer created a new
Cortex cluster for a large customer with a config that left out the new
priorities, so its Ingesters ran at medium and preempted a production
Ingester. Production Ingesters had no priority set, and each replacement that
the ReplicaSet created preempted another, until every production Ingester had
been preempted. Cortex could then no longer replicate writes, and they failed.
The post gives 26 minutes in its impact section and about 30 in its
introduction.

- Source: [Grafana Labs post-mortem][src-05]
- Chapters: [04.03 Priority and preemption][c04.03],
  [04.01 The scheduler and nodes][c04.01],
  [06.05 Reliability and disruptions][c06.05],
  [06.06 Capacity and cost][c06.06]
- Gauntlet: none. No gauntlet scenario uses PriorityClasses or preemption, so
  chapter 04.03 is the only place the guide teaches this.

### 6. GitLab, 21 June 2021: GKE unable to scale for lack of SSD availability

GCP ran short of SSD disks in the region the team used, so new GKE nodes with
SSD disks could not come online. The cluster autoscaler could not scale the
node pools, and a separate bug stopped it from trying other matching pools.
The team scaled the node pools by hand across all three zones. The issue notes
that workloads ran acceptably on standard disks.

- Source: [GitLab incident issue 4940][src-06]
- Chapters: [06.04 Autoscaling][c06.04],
  [04.04 Configuring the scheduler and testing scale with fake nodes][c04.04],
  [06.06 Capacity and cost][c06.06],
  [10.01 The managed Kubernetes model][c10.01]
- Gauntlet: scenario 25, A queued JobSet creates no Pods. A loose echo: work
  waits for capacity that cannot appear. The issue does not mention the HPA,
  so scenario 20 is not cited.

### 7. InfluxData: generated YAML replaces a production Application

The article does not give the incident date. The InfluxData copy was updated
on 20 October 2023, and the article first appeared in The New Stack. A
continuous delivery system turned jsonnet templates into YAML, and a merged
change named a new Application and AppProject app01-cluster01 where
app02-cluster01 was meant. Code review missed the difference, and because both
objects were in one file, Argo CD applied them in order. The second object
replaced the production Application, and that triggered the deletion of the
production environment. The volumes kept their data under a Retain policy, and
the team rebuilt the Kubernetes objects around them. Full service returned just
under six hours after the merge, and the team reports no data loss.

- Source: [InfluxData post-mortem][src-07]
- Chapters: [07.04 GitOps with Argo CD][c07.04],
  [03.04 Persistent storage][c03.04],
  [08.02 Backup and disaster recovery][c08.02],
  [08.06 Restore drills: Velero, data movement and cluster migration][c08.06]
- Gauntlet: scenario 37, An Argo CD Application that does not sync. A loose
  echo: the same tool, but here the spec was accepted and it overwrote a live
  object.

### 8. Altinity, 17 May 2025: a GKE auto-upgrade breaks kube-proxy and ingress

Altinity's GKE nodes were auto-upgraded to an Ubuntu containerd image. Its
kernel had a regression, which the author links to nf_tables, and kube-proxy
could no longer apply its iptables rules, IPv6 rules in particular. Ingress
traffic fell to zero on several clusters, and ClickHouse services became
unreachable while Pods and nodes looked healthy. The team paused upgrades on
unaffected clusters and changed the load balancer health check to ignore
failed kube-proxy checks, which restored traffic. Affected clusters were then
moved to a COS image, which meant recreating nodes. At the time of writing
GKE had not released a patched Ubuntu image.

- Source: [Altinity post-mortem][src-08]
- Chapters: [02.02 Services][c02.02],
  [02.07 The Service data path: kube-proxy, nftables, conntrack and
  packets][c02.07],
  [08.01 Cluster lifecycle][c08.01],
  [19.07 Upgrades you run: kubeadm, certificates, skew and removed
  APIs][c19.07],
  [07.07 Preview environments and fleet upgrade waves][c07.07]
- Gauntlet: scenario 5, A new Pod on the worker never starts. A loose echo:
  node networking breaks while Pods look healthy. No gauntlet scenario breaks
  kube-proxy rules.

### 9. NRE Labs, 4 December 2018: a liveness probe restarts etcd

NRE Labs was a tech-preview learning platform with no SLA, powered by the
Antidote project and run on a single-master kubeadm cluster that Antidote
builds. The post is a community write-up, not a company's. A liveness probe on
the static etcd Pod, which kubeadm created, failed. The kubelet restarted etcd
about every two minutes, kubectl could not reach the API server, and lesson
activity kept dropping. The author could not reproduce the probe failure and
did not find its underlying reason. Rebuilding the cluster did not resolve the
problem, and the fix removed the liveness probe section from the etcd
manifest.

- Source: [NRE Labs post-mortem][src-09]
- Chapters: [19.05 Control-plane failure drills][c19.05],
  [19.06 etcd and control-plane state: keyspace, backup, restore and
  rebuild][c19.06],
  [11.08 HA control plane and etcd][c11.08]
- Gauntlet: scenario 1, The API server does not answer. A loose echo: a static
  control-plane Pod in a restart loop, caused by a probe here and by something
  else in the scenario.

### 10. Monzo, 27 October 2017: empty Services and a client bug stop discovery

Monzo had expanded its etcd cluster from three nodes to nine two weeks before
the outage, and that caused no downtime at the time. A new current account
service was scaled to zero, but its Kubernetes Service remained with no
endpoints. A bug in Kubernetes and the etcd client caused request timeouts
after the reconfiguration, so linkerd stopped receiving updates about where
services ran. A version mismatch also made linkerd fail to parse the empty
Services. Restarting several hundred linkerd instances made the outage worse,
and the post calls that decision an unfortunate one. Deleting the Services with
no endpoints at 15:31 let linkerd load discovery data, and payments worked
again.

- Source: [Monzo community post-mortem][src-10]
- Chapters: [11.08 HA control plane and etcd][c11.08],
  [02.02 Services][c02.02],
  [11.04 Service mesh][c11.04],
  [19.06 etcd and control-plane state: keyspace, backup, restore and
  rebuild][c19.06]
- Gauntlet: scenario 14, A new Deployment whose Pods never become Ready, and
  scenario 13, Requests to a Service fail while its Pods look healthy. Both
  are the nearest echo: a Service with no endpoints breaks traffic, though the
  cause here is a client and version bug.

## Design reviews and the distributed-systems reading map

This section has two parts. The first is nine design reviews, written the way
a platform team would hold them. The second is a reading map for the
distributed-systems material that lies beyond this guide.

### How to run a design review

If you have not written a design page before,
[How to write a one-page design](#how-to-write-a-one-page-design) shows its
parts and a filled example.

Each review gives you a situation and the numbers you start from. Write a
design of one to two pages in answer. Before you draw anything, write down the
questions you need answered. Some of the numbers you need are not in the
prompt, and the questions show which ones they are. Only open the collapsed
list after your own draft is done.

Every review uses the same rubric:

1. Questions first. Write down what you need to know before you design: load,
   tenants, targets and constraints. Do this before any answer.
2. Failure domains. Name what fails together (a node, a zone, a cluster, a
   region, the control plane, a shared dependency) and what each failure takes
   down.
3. Arithmetic shown. Work out capacity, cost, quorum, RPO and RTO, and
   queueing from the numbers you were given. Keep the units on every figure.
4. Trade-offs named. Say what each choice costs and what you gave up to get
   it.
5. What to measure. Name the signals, SLOs and alerts that show the design is
   working, and the ones that show it is not.
6. How to roll back. Say what you can undo, how fast you can undo it, and what
   you cannot undo.

The appendix does not give a model answer. After each prompt, a collapsed list
shows what a strong review covers. Use it to check your draft, not to replace
your own thinking.

### How to write a one-page design

Write it before you build a service, while changing your mind still costs
nothing. One page is enough when one team builds one service and can undo the
choice by shipping another version. Write an ADR, from the [ADR
template][adr-template], when a decision outlives the design, is costly to
reverse or binds people outside the team: one ADR for each such decision,
linked from the page. To have the page read critically, use [How to run a
design review](#how-to-run-a-design-review).

The page has these parts, in this order:

1. **The problem, with its numbers.** What goes wrong today, how often, and
   at what load. Mark each number as measured, forecast or assumed.
2. **Goals.** What must be true when you finish, written so a command or a
   query can check it.
3. **Non-goals.** What a reader might expect and will not get.
4. **Constraints.** What you cannot change: the database, the clients, the
   limits already in force.
5. **Options.** Two or three that could work, each with what it costs.
6. **Choice.** Which one, and why the costs of the others are worse here.
7. **Failure modes.** For each, what the caller or user sees.
8. **Rollout and undo.** The order of the steps, and how each is reversed.
9. **What will be measured**, and what result would prove the choice wrong.

#### A filled example: reserving stock for an order

This page is for the service of [chapter 20.02][c20.02]. It was written after
that chapter's lab, so its numbers are measurements from the recorded run. In
your own design, many of them would be forecasts.

**Problem.** `POST /orders` takes copies out of stock. A build that reads the
count and then writes it, and ignores the idempotency key, was [given 4,000
orders][dp-proof], 32 at a time, for 10 books of 300 copies each. Every 7th
answer was lost and every 10th request was sent twice at once. It stored 4,126
orders, sold 2,407 units beyond the stock, and left 324 requests holding two
different order ids. It returned no 5xx, so an error rate would not have shown
any of this. The counts move from run to run.

**Goals.**

- No book is sold below zero.
- One purchase, sent any number of times within the key's life, stores one
  order and gets one answer.
- Stock taken, units in order lines and units in the answers that clients hold
  are equal for every book.

**Non-goals.** Payment, delivery of an event to another system, and reads that
are exact across replicas. The service's cache is per process.

**Constraints.** PostgreSQL 16 at its default isolation level, Read Committed.
Callers retry. Tenants share tables. The service has a 5 s deadline for each
request, 3 s for each statement and [a pool of at most 16
connections][dp-lab].

**Options.** Each stores the key in the same transaction as the order. They
differ in how they protect the count. The times are for the same 4,000 orders,
[one run each on one runner][dp-evidence], so they rank nothing closely.

| Option | What it does | Cost seen in the run |
|---|---|---|
| A. Conditional `UPDATE` | The `WHERE` clause holds the stock check | 5 s, no retries, no 5xx. The rule must fit one statement |
| B. Version column | Read, decide, write only if the version is unchanged | 7 s, 2,977 retries, 50 answers with a 5xx |
| C. `SERIALIZABLE` | The database refuses unsafe interleavings | 9 s, 5,383 retries, 226 answers with a 5xx |

**Choice.** A. The rule here concerns one row for each book, so
[one statement can check and change it][dp-buyers]. B and C pay in retries on
exactly the books that sell most. C would be the choice if a rule were read
over rows that another transaction changes (write skew). Two details come with
A. An order for several books takes its row locks in book id order, or two
orders can [deadlock][dp-deadlock]. A `CHECK` keeps stock from going negative
as a backstop, but it does not stop a lost update.

The key is scoped to a tenant and stored with a fingerprint of the request.
Only committed successes are stored. They are meant to be kept for 24 hours;
the service has no job that deletes them yet (rollout step 4).

**Failure modes.** The status codes are those of the [status
contract][dp-contract]; the other rows come from the crash, retention and cache
sections of the chapter:

| What happens | What the caller sees |
|---|---|
| The answer is lost after the commit | The retry with the same key gets 201 and `Idempotent-Replayed: true` |
| The process dies before the commit | No answer. The retry creates the order |
| The database is slow or unreachable | 500 or 503: the outcome is unknown, retry with the same key |
| Too few copies | 409, nothing stored |
| A key is reused for another request | 422 |
| A retry arrives after the key was deleted | A second order. Nothing reports an error |
| Another replica's cache is behind | An old stock count until its entry expires |

**Rollout and undo.** The lab did not run a rollout, so this is a plan.

1. Add the keys table. Add the `CHECK` as [`NOT VALID`, then
   validate][dp-schema], after counting the rows that already break it.
2. Release code that honours a key and still accepts a request without one.
   Count the keyless requests.
3. Require the key only when that count stays at zero, because requiring it is
   a breaking change for a caller.
4. Run a job that deletes keys older than 24 hours. The lab ran the `DELETE`
   by hand and no job.

To undo steps 2 and 3, ship the previous image and leave the new table and
constraint in place. While the old code runs, retries can create duplicates
again, and undoing the code does not remove the duplicate orders.

**Measure.** For each book, on a schedule, compare stock taken with the units
in order lines. Count replays, 422s, retries, 5xx answers, keyless requests and
the age of the oldest key. The third figure in the goals, what clients hold, is
visible only to a test client, so the [load audit][dp-proof] stays in the test
suite.

**This choice is wrong if** any audit finds a difference; if a new rule needs
a read of rows the `UPDATE` does not change; or if waits on the row of one
popular book push requests past the 3 s statement deadline. The last one has
not been measured: the lab recorded no lock wait times.

### Prompt 1: A shared GPU inference platform for many teams

Nine product teams send traffic to models served from one GPU fleet. The fleet
has 64 GPUs of one class, split across two clusters in one region. Each team
wants its own endpoint, its own quota and its own cost report. Some teams need
a 70B-class model. Others need a model small enough for one GPU.

Numbers you start from:

- Peak load is 900 requests per second across all teams. Assume 60 percent of
  it goes to the small model.
- One replica of the 70B-class model uses 2 GPUs and sustains 25 requests per
  second within the latency target. One replica of the small model uses 1 GPU
  and sustains 40 requests per second.
- The interactive target is a time to first token under 1 second at p95, and
  99.9 percent availability over 30 days.
- A new replica takes 6 minutes from scale-up to its first served token.
- Assume a GPU costs 2.50 dollars per hour.

Write the design for tenancy and quota, how a request reaches a replica, and
which signal drives autoscaling and how far it lags behind the load. Say how
you would cut the 6-minute cold start. Say what each team's GPU-hours cost and
how the SLO budget behaves when one cluster is lost. Work out how many
replicas of each model the peak needs with 30 percent headroom, how many GPUs
that takes, and what the fleet costs per day at that load.

Draws on: [12.16: Sharing a GPU fleet: Kueue fair sharing, preemption and
MultiKueue][c12.16], [12.03: Batch and gang scheduling][c12.03], [12.11:
Dynamic Resource Allocation in depth and the device plugin API][c12.11],
[12.06: Model serving and inference][c12.06], [12.15: Inference routing under
load and multi-host serving][c12.15], [12.14: Autoscaling and cold start for
inference][c12.14], [12.19: Planning an LLM serving fleet: capacity, cost,
start-up, engines and disaggregation][c12.19], [12.18: Releasing and metering
an LLM service: gated rollouts, adapters and token budgets][c12.18], [06.07:
SLOs and error budgets][c06.07].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: which models and sizes, the peak split between tenants, the
  latency target and what happens above it, and whether a cluster loss must
  keep the SLO.
- Failure domains: with 32 GPUs in each cluster, a loss of one cluster leaves
  less than the peak needs. A strong review says what is shed, queued or
  routed elsewhere, and does not assume the other cluster absorbs everything.
- Arithmetic: 540 requests per second to the small model with 30 percent
  headroom is 702, which needs 18 replicas and 18 GPUs. 360 requests per
  second to the 70B-class model is 468, which needs 19 replicas and 38 GPUs.
  The fleet needs 56 GPUs at peak, and at 2.50 dollars per GPU-hour that is 56
  x 24 x 2.50 = 3,360 dollars per day.
- Trade-offs: sharing GPUs through quota keeps utilization high but lets one
  tenant's burst delay another. Dedicated pools give isolation and leave GPUs
  idle. The review says which you chose and why.
- Cold start: the review splits the 6 minutes into phases (image pull, weight
  load, engine warm-up, first token) and attacks the largest one first. The
  cold start chapter, [12.14: Autoscaling and cold start for
  inference][c12.14], times each phase separately.
- What to measure: time to first token at p95 per model, queue depth at the
  router, allocated GPUs that sit idle, scale-up lag, and budget burn per
  tenant.
- Rollback: a weighted rollout of a new model version can move traffic back
  quickly. A warmed cache or a preemption that already stopped a job cannot be
  undone.

</details>

### Prompt 2: Operating and upgrading a fleet of clusters

A platform team runs 40 clusters in three regions for product teams. All 40
are on the same minor version of Kubernetes. The team must move all 40 to the
next minor version within one quarter, and no product team may have a planned
outage.

Numbers you start from:

- A wave upgrades at most 4 clusters, and the clusters in one wave run in
  parallel.
- A wave takes 3 hours from drain to passing checks.
- There are two change windows per week.
- Fourteen clusters still run a controller that uses an API version removed in
  the target version.
- Each cluster takes an etcd snapshot before its wave. Assume a snapshot takes
  4 minutes.

Write the wave plan and say how many weeks it takes. Say how you check version
skew between the control plane, the nodes and the tools you run. Say how you
find the removed API uses before a wave starts. Say what you do before each
wave and what a rollback of a wave looks like.

Draws on: [08.01: Cluster lifecycle][c08.01], [07.07: Preview environments and
fleet upgrade waves][c07.07], [19.07: Upgrades you run: kubeadm, certificates,
skew and removed APIs][c19.07], [11.06: Multi-cluster and fleet][c11.06],
[08.06: Restore drills: Velero, data movement and cluster migration][c08.06],
[10.02: Provisioning and infrastructure-as-code][c10.02].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: the Kubernetes version skew policy for each component you
  run, the change freeze dates, and which workloads use the removed API.
- Failure domains: one wave can fail together when the clusters share a bad
  chart, a bad image or one GitOps controller. A region can also go down
  during a wave. The review keeps a wave to one region where it can.
- Arithmetic: 40 clusters in waves of 4 make 10 waves. At two windows per
  week, that is 5 weeks. A strong review adds slack for the 14 clusters that
  need work on removed APIs first. Each snapshot takes 4 minutes. Across 40
  clusters that is 160 minutes if the snapshots run in turn, but inside a wave
  that runs in parallel they add only about 4 minutes.
- Trade-offs: bigger waves finish sooner but widen the blast radius. Smaller
  waves cost more calendar time. The review says where it sits on that line.
- What to measure: failed rollouts per wave, requests to removed API versions
  in the audit log, node Ready times, and error rate per tenant before and
  after each wave.
- Rollback: Kubernetes does not support downgrading a control plane in place,
  so the review plans a restore from the snapshot. It says what a restore
  loses (writes made after the snapshot) and what cannot be undone (objects
  already moved to a new storage version).

</details>

### Prompt 3: Backup and disaster recovery for a stateful platform

A stateful platform holds an orders database of 2 TB, the state of one
production cluster, and receipts in object storage. The business sets an RPO
of 15 minutes and an RTO of 60 minutes for the orders database. The platform
must survive the loss of one availability zone. You must state the plan for
the loss of the region.

Numbers you start from:

- Restoring the orders database from object storage has been measured at 200
  MB/s. Use decimal units: 2 TB is 2,000,000 MB.
- The cluster state is snapshotted every 15 minutes.
- The receipts store holds 40 TB. It is restored after the RTO, not within it.
- The last full restore drill was 14 months ago.

Write the plan for each data set. Say how you meet the RPO and the RTO for the
orders database, and what happens to the RPO when the backup job fails
silently. Say what you test and how often.

Draws on: [19.06: etcd and control-plane state: keyspace, backup, restore and
rebuild][c19.06], [08.02: Backup and disaster recovery][c08.02], [08.06:
Restore drills: Velero, data movement and cluster migration][c08.06], [08.07:
Database recovery with CloudNativePG][c08.07], [13.12: Day-2: runbook +
on-call + DR drill + chaos game-day][c13.12].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: what counts as lost data for the business, which data sets
  sit under the RPO, and whether the region-level target is the same as the
  zone-level one.
- Failure domains: a zone, a region, the object storage account, and the
  backup credentials. If the credentials live in the cluster that failed, the
  backup cannot be restored. The review names that shared dependency.
- Arithmetic: 2,000,000 MB at 200 MB/s takes 10,000 seconds, which is 2 hours
  46 minutes and 40 seconds. That is longer than the 60-minute RTO, so a
  restore from backup alone cannot meet the target. A strong review meets the
  RTO with a standby replica that is promoted, and keeps the backup for the
  cases a replica cannot cover, such as a bad write that replicates to every
  copy.
- The RPO: a backup every 15 minutes means that, in the worst case, the last
  15 minutes of commits are lost, plus any time the upload takes. A replica
  with lower lag gives a smaller RPO at a higher cost.
- Trade-offs: a standby replica costs money all the time and cuts the RTO. A
  cheaper restore path leaves the RTO above target. The review says which risk
  it accepts.
- What to measure: age of the newest good backup, replication lag, and the
  restore time measured in a drill, not in theory.
- Rollback: a restore can be run again. A restore that overwrites newer data
  cannot be undone, so the review keeps the pre-restore state for a set time.

</details>

### Prompt 4: A delivery platform for many teams

Sixty product teams share one delivery platform. The estate has 350 services,
three environments (dev, staging and production) and two production clusters.
The policy says that only signed images from the approved registry run in
production. A rollback to the last good release must finish within 10 minutes.

Numbers you start from:

- A build takes 8 minutes.
- The CI system has 20 concurrent runners.
- At the busiest hour, 30 builds start at once.
- Production deploys about 40 times per day.

Write the design for packaging, promotion across the three environments, and
GitOps tenancy, meaning who may change what. Say how runners and image builds
are run, how the policy gate works, and how a rollback works.

Draws on the delivery chapters 07.01 to 07.09 (starting at [07.01: Packaging
with Helm][c07.01]), the production operations chapters 15.01 to 15.07
(starting at [15.01: The PR-to-production lifecycle][c15.01]), and [05.07:
Admission control and policy as code][c05.07].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: which teams own which namespaces, whether the policy also
  applies to staging, and how many clusters each environment has.
- Failure domains: the Git host, the image registry and the signing keys are
  shared dependencies. If the registry is down, nothing new deploys, but
  running workloads keep running. The review says which of these it can live
  with.
- Arithmetic: 30 builds of 8 minutes on 20 runners. The first 20 finish at
  minute 8, and the last 10 finish at minute 16. The busiest hour therefore
  has a queue of up to 8 minutes for some builds.
- Rollback: a Git revert followed by a sync is quick only if the sync and the
  image pull on the nodes fit inside 10 minutes. The review times both. A
  rollback cannot undo a schema migration that already ran in production, so
  the review plans for migrations that work with the old code.
- Trade-offs: one central promotion path is consistent and slow to change.
  Team-owned pipelines move fast but drift apart. The review says where the
  line sits.
- What to measure: lead time from merge to production, rollback time in a
  drill, failed syncs, and admission rejections by policy rule.

</details>

### Prompt 5: A multi-account EKS estate

A company runs 30 EKS clusters across 12 AWS accounts, one account for each
team and environment. Each cluster needs its own Pod address range and its own
Service range. Some clusters must reach a shared database in one account over
private paths. Workloads need access to AWS APIs without static keys.

Numbers you start from:

- Each cluster's Pod range is a /16, which is 65,536 addresses.
- All ranges must be unique across accounts so that peering works.
- A private /8 block holds 16,777,216 addresses.

Write the design for cluster provisioning across the accounts, for workload
identity, and for networking. Say how you plan the address space and how you
test the design before you trust it.

Draws on: [10.01: The managed Kubernetes model][c10.01], [10.02: Provisioning
and infrastructure-as-code][c10.02], [10.03: Cloud identity for
workloads][c10.03], [10.07: IaC scanning and cloud IAM guardrails][c10.07],
[10.09: Terraform modules, the alternatives and node images][c10.09],
[10.10: Cloud foundations under the cluster: accounts, access, addresses and
private paths][c10.10], [10.11: GKE operations for engineers who know
EKS][c10.11], and Part 14 ([14.01: Production-grade Terraform state][c14.01]
to [14.17: Cross-region DR + AWS account baseline + 90-day
production-readiness runbook][c14.17]).

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: how many accounts and regions, which identity provider the
  workloads use, and whether clusters must reach each other or only a shared
  service.
- Failure domains: an account is the blast radius of a bad IAM change. A
  region is the blast radius of a networking fault. The state bucket and the
  CI role that provisions every account are shared dependencies, and the
  review says how it protects them.
- Arithmetic: 30 Pod ranges of 65,536 addresses is 1,966,080 addresses. One /8
  holds 256 ranges of that size, so 30 clusters fit with room for 226 more.
  The review shows that spare room, which matters when peering starts.
- Trade-offs: one account per team gives a clean blast radius and more
  accounts to manage. Shared accounts are cheaper to run and share more of the
  blast radius. Namespaces are cheaper than clusters but share a control
  plane.
- What to measure: drift between the planned and the real state of each
  account, the count of static credentials (the target is zero), and the cost
  per account.
- Rollback: an apply that deletes a VPC cannot be undone, so the review puts a
  plan review gate in front of every apply. It also states how long it takes
  to rebuild a cluster from code.

</details>

### Prompt 6: A replicated service under partitions and pauses

A replicated order-ledger service runs as three or five replicas. One replica
is the leader, chosen with a Kubernetes Lease. The leader writes to a shared
external store. In load tests, a pause of up to 20 seconds appeared on a busy
node, during garbage collection. Payments depend on the service, so a lost or
duplicated write is a defect.

Numbers you start from:

- The Lease lasts 15 seconds. The leader renews it every 5 seconds.
- A replica can be cut off from the others for up to 30 seconds during a
  partition.
- A quorum of three replicas is two, and a quorum of five is three.

Write what the service promises to its clients: whether a write is
acknowledged only once it is stored, and what a duplicate means for a client.
Say how a stale leader is fenced, and how you test the promise. Say what
happens when a pause and a lease expiry overlap.

Draws on: [11.08: HA control plane and etcd][c11.08], [11.14: Controller
engineering and testing][c11.14], [11.16: Partitions, pauses and fencing:
testing a distributed system on kind][c11.16], [11.17: Controllers for
external systems][c11.17], [11.18: A stateful operator: membership, quorum and
upgrades][c11.18], [06.05: Reliability and disruptions][c06.05], [13.03:
Multi-region active-active][c13.03], [13.06: Payments and event
sourcing][c13.06].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: the cost of a lost write and the cost of a duplicate, and
  what a client needs to read after it writes.
- Failure domains: the node that runs the leader, the Lease store (the API
  server and its etcd), the external store, and the network path between the
  leader and the store.
- Arithmetic: three replicas tolerate one loss (quorum 2), and five tolerate
  two (quorum 3). With a 15-second Lease and a 5-second renewal, a leader
  paused for 20 seconds wakes up after its Lease has expired. Another replica
  may already lead. The leader's own view says it still leads, so only a fence
  on the store can stop its write.
- Trade-offs: a short Lease finds a dead leader sooner but causes more false
  takeovers under load. A long Lease is calmer and slower to fail over. The
  review states its choice with the numbers.
- What to measure: Lease transitions per hour, writes rejected by the fence,
  duplicate or conflicting writes found by reconciliation, and failover time.
- Rollback: a failover cannot be reversed. A stale write that the fence
  rejects is the good case. A write that the store accepted and that later
  proves wrong needs a compensating action, and the review says who runs it.

</details>

### Prompt 7: A multi-tenant training platform

Six research teams share 256 GPUs. The fleet is 32 nodes of 8 GPUs each,
spread over four racks. Jobs need between 8 and 128 GPUs, run for up to three
days, and restart from checkpoints when a node fails. Each team gets a fair
share. A high-priority team must be able to preempt lower-priority jobs within
10 minutes.

Numbers you start from:

- A checkpoint is 400 GB. It is written to shared storage at 5 GB/s in
  aggregate.
- Jobs checkpoint every 30 minutes.
- Across the fleet, a node fails about once every three days.
- A 128-GPU job spans 16 nodes.

Write the design for queues and quotas, for preemption and how a preempted job
resumes, for checkpoints and their cost, for the data path into the GPUs, and
for topology. Say how a node failure reaches the job.

Draws on: [12.03: Batch and gang scheduling][c12.03], [12.16: Sharing a GPU
fleet: Kueue fair sharing, preemption and MultiKueue][c12.16], [12.21:
Training that survives failure: restarts, checkpoints and training
goodput][c12.21], [12.22: Collectives, parallelism and the GPU fabric: the
arithmetic and the Pod][c12.22], [12.23: Ray on Kubernetes: KubeRay, RayJob,
RayService and Kueue][c12.23], [12.24: Observing training and GPU efficiency:
step time, stragglers, hangs and idle GPUs][c12.24], [12.25: Placing and
feeding large training jobs: topology-aware gangs and data][c12.25], [04.03:
Priority and preemption][c04.03].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: how many jobs run at peak, the gang sizes, which jobs may
  be preempted, and what an hour of lost training costs the teams.
- Failure domains: one failed node stops a 128-GPU gang unless the job
  restarts. A rack shares a switch, and a switch failure takes every node in
  it. The checkpoint storage and the scheduler are shared dependencies.
- Arithmetic: 400 GB at 5 GB/s takes 80 seconds per checkpoint. Every 30
  minutes (1,800 seconds), that is 80 / 1,800, about 4.4 percent of wall time
  if training waits for each write. A failure loses, on average, half an
  interval (15 minutes) of work, plus restart time.
- Trade-offs: checkpoints more often cost more write time and less lost work.
  Preemption that is faster wastes more work on the job it stops. The review
  names the balance it chooses.
- Topology: each rack has 8 nodes, so a 16-node gang must span at least two
  racks. The review says which two racks it picks, what it gives up in the
  paths between them, and what the scheduler does when they are busy. [12.25:
  Placing and feeding large training jobs: topology-aware gangs and
  data][c12.25] covers topology-aware gangs.
- What to measure: goodput (productive training time as a share of allocated
  GPU time), step time and stragglers ([12.24: Observing training and GPU
  efficiency: step time, stragglers, hangs and idle GPUs][c12.24]), idle
  allocated GPUs, and queue wait per team.
- Rollback: a checkpoint that overwrote the last good one cannot be restored.
  Keep several checkpoints, and state how many.

</details>

### Prompt 8: A checkpoint service with a degraded mode

A checkpoint service stores the checkpoints of a company-wide estate of
several training platforms, of which the one in prompt 7 is one. When GPU
capacity runs out, jobs wait in the queue and write no new checkpoints.
Running jobs must still be able to write theirs. When the fast storage tier
fills, the service needs a degraded mode that keeps running.

Numbers you start from:

- At peak, 120 jobs are running across all the platforms. Each writes an
  80 GB checkpoint every 30 minutes.
- The fast tier holds 200 TB.
- The service keeps the last three checkpoints of each job.
- The degraded mode should start when the fast tier reaches 80 percent of its
  capacity.

Write the API for writing and reading checkpoints, the way a job finds its
last good checkpoint, and the quota for each team. Say what the degraded mode
keeps, what it drops and who decides when it starts.

Draws on: [12.21: Training that survives failure: restarts, checkpoints and
training goodput][c12.21], [12.16: Sharing a GPU fleet: Kueue fair sharing,
preemption and MultiKueue][c12.16], [12.12: GPU fleet operations: node health,
multi-NIC Pods and all-reduce][c12.12], [03.06: CSI in practice: snapshots,
clones, expansion and storage failures][c03.06], [06.07: SLOs and error
budgets][c06.07].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: which jobs must not lose progress, and how long a restore
  from the slow tier takes.
- Failure domains: the fast tier, the metadata store that maps a job to its
  checkpoints, the scheduler (a preempted job needs its checkpoint to resume),
  and the network path from the nodes to storage.
- Arithmetic: 120 jobs of 80 GB each make 9.6 TB per 30-minute round. Keeping
  the last three checkpoints per job holds 120 x 3 x 80 GB = 28.8 TB, or 14.4
  percent of the fast tier. The 80 percent threshold is 160 TB. Without
  deletion, 9.6 TB per round fills the 160 TB threshold in 17 rounds, about
  8.5 hours, so the review must show that deletion keeps pace.
- Trade-offs: starting degraded early protects the tier but reduces the
  restore points. Starting late keeps more restore points and risks a full
  tier that stops every write.
- What to measure: write latency, fill percent of each tier, the age of the
  newest checkpoint per job, and restores that failed.
- Rollback: a deleted checkpoint cannot be recovered. A checkpoint moved to
  the slow tier must be moved back before the job can use the fast path, and
  the review gives the time that takes.

</details>

### Prompt 9: A price service in front of a shared database

A Go service answers price lookups for a shop and streams price changes to its
partners, who connect with client certificates. Prices live in one PostgreSQL
database that other services share. An import job replaces part of the catalogue
every night, while lookups continue.

Numbers you start from:

- At peak the service takes 2,000 lookups a second. The target is a 99th
  percentile under 200 ms.
- One lookup that reaches the database takes 5 ms on a normal day.
- The database allows 100 connections. Other services and the import need 10.
- The service runs 12 replicas and a rollout may add 3 more.
- 600 partners hold a stream open.
- The nightly import changes 1.8 million prices and has 30 minutes.

Write the design for the lookup path and its limits, the connection budget, the
import and any schema change it needs, the stream and its identities, and the
rollout. Say what a lookup returns when the database is slow, and what a partner
that reads too slowly gets.

Draws on: [20.01: A Go service that survives production][c20.01], [20.02:
Writes that stay correct][c20.02], [20.03: PostgreSQL for the person who writes
the queries][c20.03], [20.04: A streaming service with gRPC and client
certificates][c20.04], [06.06: Capacity and cost][c06.06], [15.07: Rollback
playbook][c15.07].

<details markdown="1">
<summary>What a strong review covers</summary>

- Questions first: how stale a price may be, what a wrong price costs, how the
  lookups spread over the catalogue, and whether a partner may miss a change.
- Failure domains: the one database and everything that shares it, the import
  job, the certificate authority, and all the streams of a replica that stops.
- Arithmetic: 15 Pods share 90 connections, so each gets at most 6. At 5 ms,
  2,000 lookups a second keep 10 connections busy. At 100 ms they would need
  200, more than the 90 there are, so the review says what is refused and how.
  The import writes 1,000 rows a second. If each change goes to every partner,
  that is 600,000 messages a second.
- Trade-offs: a cache spares the database and serves older prices. A larger
  pool hides a slow query for longer and takes connections from other services.
  Sending every change is simple. Sending only what a partner asked for costs
  state in the service.
- What to measure: the 99th percentile at the offered load, time spent waiting
  for a pool connection, refused requests, the lag of the slowest stream, and
  the import's finish time.
- Rollback: the service can be rolled back in minutes. A price already sent to
  a partner cannot be recalled, and a bad import needs the previous values kept
  somewhere.

</details>

## Distributed systems: a reading map beyond the guide

The guide teaches how to run, operate, test and build controllers for
distributed systems on Kubernetes. It shows quorum arithmetic and etcd
membership ([11.08: HA control plane and etcd][c11.08]), leases and leader
election ([11.14: Controller engineering and testing][c11.14]), partitions,
pauses and fencing tested on kind ([11.16: Partitions, pauses and fencing:
testing a distributed system on kind][c11.16]), controllers that drive
external systems ([11.17: Controllers for external systems][c11.17]), a
stateful operator's membership and upgrades ([11.18: A stateful operator:
membership, quorum and upgrades][c11.18]), and active-active and event-sourced
designs ([13.03: Multi-region active-active][c13.03], [13.06: Payments and
event sourcing][c13.06]). It does not teach how to implement a consensus
protocol, how a storage engine is built, how to specify and check a design
formally, or how to write controllers in Rust. A reader who finishes the route
can reason about and test a replicated system on Kubernetes. Building one from
first principles needs the reading below.

Start with Kleppmann's [2016 post on distributed locking][kleppmann]. It
argues that a lock used for correctness needs fencing tokens, which is the
point [11.16: Partitions, pauses and fencing: testing a distributed system on
kind][c11.16] tests on kind. The sections below go further in four directions.

**Consensus.** Read Ongaro and Ousterhout, ["In Search of an Understandable
Consensus Algorithm"][raft] (USENIX ATC 2014), which sets out Raft: leader
election, log replication and membership changes. Then read Lamport's ["Paxos
Made Simple"][paxos] (2001), a short paper that states the same problem from
another angle. Finally, read the [documentation of the etcd Raft
library][etcd-raft]. That library is the consensus core behind etcd, which is
the system this guide operates. It covers only the algorithm: the network
transport and the log storage are left to the user. For the bridge between the
two worlds, read chapter 9, "Consistency and Consensus", of Kleppmann's
Designing Data-Intensive Applications (first edition, 2017), the chapter that
[11.18: A stateful operator: membership, quorum and upgrades][c11.18] cites.

**Storage engines.** Read chapter 3, "Storage and Retrieval", of Designing
Data-Intensive Applications (first edition). The second edition, published in
2026, moves that material to chapter 4. Then read Alex Petrov's Database
Internals (O'Reilly, 2019). Its first part covers storage and its second part
covers distributed systems. For the engine under etcd, read [the bbolt
repository][bbolt]. It describes itself as an embedded key/value database for
Go and uses a B+tree, and [11.08: HA control plane and etcd][c11.08] names it
as etcd's backend.

**Formal methods and testing.** Lamport's [TLA+ site][tla] introduces TLA+, a
language for modeling concurrent and distributed systems. His book [Specifying
Systems][tla-book] (Addison-Wesley, 2002) is the long text on the language and
its tools. Then read the [Jepsen analyses][jepsen], which test real
distributed systems under faults such as network partitions and report what
broke. They use the same kind of fault that [11.16: Partitions, pauses and
fencing: testing a distributed system on kind][c11.16] injects on kind,
applied to systems that people run in production. Read them for the reasoning
in each report, not as a checklist.

**Controllers in Rust.** If you want the controller ideas in another language,
read the [kube-rs documentation][kube-rs]. The project describes itself as a
Rust client for Kubernetes, with a runtime abstraction for controllers and a
derive macro for custom resources. Read [11.14: Controller engineering and
testing][c11.14] first, so that the ideas of a lagging cache, leader election
and controller testing are clear before you see them in Rust.

## Answers to the scenarios

Open an answer only after you have tried the scenario. Each one says what was
wrong, how to find it, the fix, the chapter and section that teach it, and
what `check` tests. Where an answer adds a step that no chapter states, it
says what the step adds and why.

<details markdown="1">
<summary>Scenario 1</summary>

**What was wrong.** One flag name in the kube-apiserver static Pod manifest is
misspelt (`--allow-priviliged`). The API server exits at start, and the
kubelet keeps restarting it.

**How to find it.** Use `docker exec` into the control-plane node's container.
`crictl ps -a --name kube-apiserver` shows the container Exited with a rising
attempt count. `crictl logs` on that container prints `Error: unknown flag:
--allow-priviliged`.

**The fix.** Correct the flag in
`/etc/kubernetes/manifests/kube-apiserver.yaml` on the node. The kubelet
notices the file, so no restart is needed.

**Taught in.** [19.05: Control-plane failure drills, Fault
1][c19.05-fault-1-a-typo-in-the].

**What check tests.** That the manifest holds `--allow-privileged=true`, that
`/readyz` answers `ok` and that both nodes are Ready. It waits up to 90 seconds
for the last two.

</details>

<details markdown="1">
<summary>Scenario 2</summary>

**What was wrong.** The kube-scheduler static Pod manifest was moved out of
`/etc/kubernetes/manifests`. The kubelet removed the scheduler, and the API
server stayed up.

**How to find it.** The test Pod has no node, and its Events list is empty.
`kubectl -n kube-system get pods -l component=kube-scheduler` finds no
scheduler Pod. List the manifest directory on the control-plane node to see
that the file is missing.

**The fix.** Move the manifest back into `/etc/kubernetes/manifests`. The Pod
starts once the scheduler is back.

**Taught in.** [19.05: Control-plane failure drills, Fault
2a][c19.05-fault-2a-the-scheduler].

**What check tests.** That the test Pod becomes Ready, that its describe
output shows a Scheduled event from default-scheduler, and that the
`kube-scheduler` Lease renews.

</details>

<details markdown="1">
<summary>Scenario 3</summary>

**What was wrong.** etcd's database passed its space quota after many large
updates to one object. etcd raised the NOSPACE alarm. Deleting the object does
not clear the alarm.

**How to find it.** The error text says `database space exceeded`. `etcdctl
alarm list` on the etcd member prints `alarm:NOSPACE`. Use the certificate
flags under `/etc/kubernetes/pki/etcd` on each etcdctl call.

**The fix.** Run `etcdctl compact` to the current revision, then `etcdctl
defrag`, then `etcdctl alarm disarm`. The API server does not need a restart.

**Taught in.** [19.05: Control-plane failure drills, Fault
3][c19.05-fault-3-etcd-out-of-sp].

**What check tests.** That a new ConfigMap can be created, and that `etcdctl
alarm list` prints nothing.

</details>

<details markdown="1">
<summary>Scenario 4</summary>

**What was wrong.** The kubelet service on the worker is stopped. Containers
keep running, because containerd is a separate process.

**How to find it.** The worker's Ready condition reason reads
`NodeStatusUnknown`, and the node carries the unreachable taints. On the node,
`systemctl is-active kubelet` prints the state of the service.

**The fix.** Start the kubelet on the worker node with `systemctl start
kubelet`, then check that it is active again.

**Taught in.** [08.03: Troubleshooting playbook, The deliberate step: stop the
kubelet][c08.03-the-deliberate-step-st],
and [the runbook step 4 that starts the kubelet
again][c08.03-runbook-step-4-start-t].

**What check tests.** That the worker is Ready with no unreachable taint, and
that the kubelet unit is active.

</details>

<details markdown="1">
<summary>Scenario 5</summary>

**What was wrong.** A stray file in `/etc/cni/net.d` on the worker sorts
before `10-kindnet.conflist` and names a plugin that is not in `/opt/cni/bin`.
containerd reads only the first file by name, so every new sandbox on that
node fails.

**How to find it.** `kubectl describe pod` shows FailedCreatePodSandBox with
`failed to find plugin ... in path [/opt/cni/bin]`. On the worker, list
`/etc/cni/net.d` and `/opt/cni/bin` and find the config whose plugin is
missing.

**The fix.** Remove the stray config file from the worker. The kubelet retries
the sandbox, and the Pod starts.

**Taught in.** [19.03: The Pod start path, the container runtime and node
debugging, FailedCreatePodSandBox from a broken CNI
file][c19.03-failedcreatepodsandbox].
The chapter notes that containerd's setting `max_conf_num` decides which file
is loaded.

**What check tests.** That the test Pod becomes Ready, and that only
`10-kindnet.conflist` is left in `/etc/cni/net.d`.

</details>

<details markdown="1">
<summary>Scenario 6</summary>

**What was wrong.** The Pod pins the digest of busybox for the architecture
that the node does not run: linux/arm64 on the recorded amd64 runner, and
linux/amd64 on an arm64 host. A pull by digest makes no platform check, so the
image pulls, and the kernel refuses to run the binary.

**How to find it.** The Events show Pulled, Created, Started, then BackOff.
`kubectl logs` prints `exec /bin/sleep: exec format error`. Compare the node's
architecture, read with `kubectl get node NAME -o
jsonpath='{.status.nodeInfo.architecture}'`, against the platform of the
image, read with `docker buildx imagetools inspect IMAGE --format '{{json
.Image}}'`. Without `--format`, the command names no platform for a
single-platform digest.

**The fix.** Give the Pod an image that has a manifest for the node's
platform. Pin the multi-arch index digest, which lists each platform, instead
of one platform's digest. `kubectl set image` does it in the same Pod, and
deleting the Pod and creating it again also works.

**Taught in.** [19.03: The Pod start path, the container runtime and node
debugging, exec format
error][c19.03-exec-format-error-the] shows the failure. [Reading a digest's
architecture, and the fix][c19.03-reading-a-digests-arch], steps 13b to 13d,
reads the platform of a digest and runs the `kubectl set image` fix. Fully
taught.

**What check tests.** That the Pod's image is no longer the wrong one, that the
Pod is Ready, and that its restart count does not grow for 20 seconds. The
count does not have to be 0, so the fix in the same Pod passes.

</details>

<details markdown="1">
<summary>Scenario 7</summary>

**What was wrong.** The user's client certificate is past its end date. The
cluster is healthy. Only that credential has expired.

**How to find it.** The admin kubeconfig works, and the user's returns
`Unauthorized`. `openssl x509 -in CERT -noout -enddate` shows a date in the
past. A 401 means the credential has to be replaced. RBAC changes do not fix
it.

**The fix.** Sign a new certificate for the same key with a
CertificateSigningRequest. Use `signerName`
`kubernetes.io/kube-apiserver-client`, `expirationSeconds` of 600 or more, and
the client auth usage. Approve it with `kubectl certificate approve`, then
write the issued certificate into the kubeconfig. The certificate issued with
600 seconds expires again ten minutes later, so run the check soon after the
fix.

**Taught in.** [19.05: Control-plane failure drills, Fault
4][c19.05-fault-4-a-client-certi],
and [15.09: Hotfix workflow and breakglass, the certificate
form][c15.09-8e-the-certificate-for],
which builds the whole CSR.

**What check tests.** That the user's kubeconfig can list Pods in g-s07, and
that its certificate ends in the future.

</details>

<details markdown="1">
<summary>Scenario 8</summary>

**What was wrong.** A kubelet drop-in sets the eviction threshold for
`nodefs.available` just under the free space the kubelet sees. A 500Mi write
into an emptyDir crosses that threshold. The disk is not full. The threshold
is wrong.

**How to find it.** The Failed Pods' status message reads `Evicted` with a
threshold quantity. `kubectl describe node` shows DiskPressure True and the
disk-pressure taint. The kubelet journal shows `pods ranked for eviction`. The
drop-in directory and the kubelet's configz show the threshold.

**The fix.** Remove the drop-in, or set a sane threshold. Restart the kubelet
and delete the Failed Pods. Freeing disk does not clear this fault, because
the threshold was set from the free space at inject time.

**Taught in.** [19.01: Kubelet configuration, eviction and node resource
managers, Step
8][c19.01-step-8-ephemeral-stora].
The chapter's cleanup removes the drop-in, deletes the Pods and restarts the
kubelet.

**What check tests.** That the injected threshold is gone, that DiskPressure
is False with no taint, and that the writer's Pod has run for 60 seconds with
its 500Mi written. DiskPressure False alone does not pass, because the
pressure clears after each eviction.

</details>

<details markdown="1">
<summary>Scenario 9</summary>

**What was wrong.** The container's CPU limit of 200m is smaller than the
burst each request needs, about 40 ms of CPU. The kernel's CFS quota stops the
container for the rest of each 100 ms period.

**How to find it.** Read `cpu.stat` in the container's cgroup directory.
`nr_throttled` against `nr_periods` shows the share of periods that were
throttled. Above 25 percent of periods is the level that the chapter's
`CPUThrottlingHigh` rule uses, and the check passes below 10 percent. Compare
the median with a run that has no CPU limit.

**The fix.** Size the limit to the burst. A 40 ms burst in each 100 ms period
needs about 400m. Or remove the CPU limit and keep an honest request. Edit the
Pod spec and recreate the Pod.

**Taught in.** [19.02: cgroups v2, CPU throttling and pressure stall
information, reading the throttling
counters][c19.02-reading-the-throttling],
and [the sizing rule in its decision
section][c19.02-a-default-i-would-use].

**What check tests.** That the median of the same 25 requests is within 1.5
times the no-limit baseline, and that `nr_throttled` is below 10 percent of
`nr_periods`.

</details>

<details markdown="1">
<summary>Scenario 10</summary>

**What was wrong.** Variant a: the container allocates more memory than its
64Mi limit, and the kernel kills it. Variant b: an emptyDir with a 30Mi
`sizeLimit` receives a 60 MiB write, and the kubelet evicts the Pod.

**How to find it.** Read two fields, and they tell the deaths apart.
`.status.containerStatuses[0].state.terminated.reason` and `.exitCode` show
`OOMKilled 137` for variant a. `.status.reason` and `.status.message` show
`Evicted`, with the emptyDir message, for variant b.

**The fix.** For OOMKilled, raise the memory limit to the real working set, or
fix the leak. For an Evicted emptyDir, raise the `sizeLimit`, or stop the
writer. Then recreate the Pod. A bare Pod's resources cannot be edited in
place, so get the Pod as YAML, edit it, delete it and apply it again.

**Taught in.** [19.01: Kubelet configuration, eviction and node resource
managers, Step
7][c19.01-step-7-three-ways-to-d],
and [08.03: Troubleshooting playbook,
OOMKilled][c08.03-7-oomkilled-diagnosed],
which says to raise the limit to the working set.

**What check tests.** That the Pod has run and been Ready for 60 seconds with
restart count 0, and has neither the OOMKilled reason nor the Evicted status.

</details>

<details markdown="1">
<summary>Scenario 11</summary>

**What was wrong.** The CoreDNS Pods got a resolv.conf that names a loopback
address, because the Deployment was set to `dnsPolicy: None` with a loopback
nameserver. A forwarded query returns to CoreDNS, and the loop plugin halts
the process. The Corefile is untouched.

**How to find it.** The kube-dns logs end with `[FATAL] plugin/loop: Loop ...
detected for zone "."`. Read the CoreDNS Deployment's `dnsPolicy` and
`dnsConfig` to see where the loopback came from.

**The fix.** Set `dnsPolicy` back to `Default` and remove the `dnsConfig`
nameservers from the Deployment, so resolv.conf is the node's own. Wait for
the rollout to finish. The other route the chapter teaches is an explicit
upstream with `forward . ADDRESS` in the Corefile. The Deployment edit is this
answer's addition, since the chapter does not apply it to CoreDNS.

**Taught in.** [02.03: DNS and service discovery, 6d. A forward loop
(deliberate), caught by the loop
plugin][c02.03-6d-a-forward-loop-deli].
This is a partly taught fix.

**What check tests.** That the rollout finishes with both Pods Ready, that a
probe Pod resolves `kubernetes.default.svc.cluster.local`, and that the logs
show no loop line 30 seconds later.

</details>

<details markdown="1">
<summary>Scenario 12</summary>

**What was wrong.** A name with fewer than five dots, under the default
`ndots:5`, is tried against every search domain first. Each lookup makes
several queries before the one that succeeds.

**How to find it.** `cat /etc/resolv.conf` in the Pod shows `options ndots:5`.
`dig +search +showsearch` against the name shows NXDOMAIN for each search
domain, and NOERROR at the end.

**The fix.** Set `ndots` to 1 in the Pod template's `dnsConfig` with `kubectl
patch deploy`. Or call the name with a trailing dot, so it is absolute.

**Taught in.** [02.03: DNS and service discovery, resolv.conf, search domains,
and the ndots:5
trap][c02.03-resolvconf-search-doma],
which shows both fixes.

**What check tests.** Either fix passes. The check reads the Deployment and
runs `dig` against the effective name. It must show no NXDOMAIN attempt and
end in NOERROR.

</details>

<details markdown="1">
<summary>Scenario 13</summary>

**What was wrong.** The Service's selector asks for `app: Web`, and no Pod has
that label value. The Pods are `app: web`. The Pods are Ready, but the Service
has no endpoints.

**How to find it.** Read both sides. `kubectl get svc web -o
jsonpath='{.spec.selector}'` shows the selector. `kubectl get pods
--show-labels` shows the labels. The EndpointSlice for the Service lists no
endpoints.

**The fix.** Patch the Service's selector to match the Pods, with `kubectl
patch svc web -p` and the `app: web` selector.

**Taught in.** [08.03: Troubleshooting playbook, Diagram
B][c08.03-diagram-b-per-symptom],
which has the "No Endpoints" row, and [02.02: Services, Endpoints vs.
EndpointSlices][c02.02-endpoints-vs-endpoints].
The `kubectl patch svc` form is in [01.08: Deployment strategies, Quick
Reference][c01.08-quick-reference],
where it switches a blue/green selector, not a bug. This is a partly taught
fix.

**What check tests.** That the EndpointSlice has at least two ready endpoints,
and that a probe Pod gets HTTP 200 from the Service.

</details>

<details markdown="1">
<summary>Scenario 14</summary>

**What was wrong.** The readiness probe's HTTP path is one the app does not
serve, so the probe gets a 404. No older Ready Pods are left to keep the
Service alive, so the Service has no ready endpoints.

**How to find it.** `kubectl describe pod` shows the readiness failure with
status code 404. The EndpointSlice lists the addresses with `ready=false`.
Read the probe's path from the Pod spec.

**The fix.** Replace the probe path with the path the app serves, using a JSON
patch on the Deployment. Then wait for `kubectl rollout status`.

**Taught in.** [08.03: Troubleshooting playbook, 6. Induced failure
C][c08.03-6-induced-failure-c-re],
which shows the same diagnosis and a revert patch on the readiness path.
[01.02: Health and lifecycle, Probe handlers and every
parameter][c01.02-probe-handlers-and-eve],
which says a failed readiness probe removes the Pod from the EndpointSlices.
The chapter's own failure keeps old Pods Ready, so this scenario is the case
with no endpoints left. This is a partly taught fix.

**What check tests.** That the EndpointSlice has at least one ready endpoint,
that the rollout finishes, and that a probe Pod gets 200 from the Service.

</details>

<details markdown="1">
<summary>Scenario 15</summary>

**What was wrong.** A default-deny egress NetworkPolicy is in the namespace,
with no rule that allows UDP and TCP 53 to the kube-dns Pods.

**How to find it.** The client's error reads `Resolving timed out`, which
looks like a slow DNS server but is a policy drop. `kubectl get networkpolicy
-n g-s15 -o yaml` shows the egress policy and no DNS allow.

**The fix.** Add a NetworkPolicy in the namespace that allows egress to the
kube-dns Pods (label `k8s-app: kube-dns`) in `kube-system`, on port 53 for
both UDP and TCP.

**Taught in.** [02.06: Network policies, 4. The DNS gotcha,
demonstrated][c02.06-4-the-dns-gotcha-demon],
and [the default-deny egress
section][c02.06-why-a-default-deny-egr],
which has the allow-dns-egress manifest.

**What check tests.** Name resolution only. The check runs `nslookup` for the
Service and expects an address. The deny policy still blocks the client's HTTP
to the web Pods, and this scenario does not ask you to open it.

</details>

<details markdown="1">
<summary>Scenario 16</summary>

**What was wrong.** The claim names the StorageClass `fast-ssd`, and the
cluster has only `standard`. Nothing can provision the volume, so the claim
and the Pod that mounts it stay Pending.

**How to find it.** `kubectl get pvc data -n g-s16` shows `fast-ssd` in the
STORAGECLASS column. `kubectl describe pvc data -n g-s16` shows the event
`ProvisioningFailed` with `storageclass.storage.k8s.io "fast-ssd" not found`.
`kubectl get storageclass` lists the classes that exist.

**The fix.** A claim's `storageClassName` cannot be changed once it is set, so
you have two choices. Create a class named `fast-ssd`, or delete the Pod and the claim and
recreate both with `standard`. The recording creates `fast-ssd` as a copy of
`standard`: provisioner `rancher.io/local-path`, `WaitForFirstConsumer`,
reclaim policy `Delete`.

**Taught in.** [03.06 CSI in practice: snapshots, clones, expansion and
storage
failures][c03.06-12-pending-claims-no-c],
section 12, and its triage table in [Reading a stuck
claim][c03.06-reading-a-stuck-claim].
The chapter shows the event and the fix of creating the class. Its part [A
claim's class cannot be changed][c03.06-a-claims-class-cannot] shows the API
server refusing the edit, then the claim deleted and created again with a class
that exists. [03.04 Persistent
storage][c03.04-how-it-works-under-the]
says binding needs a matching `storageClassName`. Fully taught.

**What check tests.** The claim must be Bound and the Pod must be Ready.
Either fix passes.

</details>

<details markdown="1">
<summary>Scenario 17</summary>

**What was wrong.** An APIService registers `v1alpha1.ghost.example.com`, and
the Service behind it does not exist. Discovery for that group fails, and the
namespace controller will not finish until discovery succeeds.

**How to find it.** The namespace conditions show
`NamespaceDeletionDiscoveryFailure`. `kubectl get apiservice` shows the entry
as `False`, and the Available condition gives the reason, `ServiceNotFound`.

**The fix.** Fix the registration, not the namespace: `kubectl delete apiservice
v1alpha1.ghost.example.com`, or repair its Service if the group should be
served. Do not use the namespace finalize subresource. The namespace goes as
soon as discovery works.

**Taught in.** [08.05 Operators and
CRDs][c08.05-12-an-unavailable-apis],
section 12. It reads the condition with `jq` and gives the same delete
command. Fully taught.

**What check tests.** The namespace is gone, and the APIService is NotFound.

</details>

<details markdown="1">
<summary>Scenario 18</summary>

**What was wrong.** A Widget carries the finalizer `gauntlet.example/cleanup`.
No controller for `gauntlet.example` runs, so nothing removes the finalizer,
and the namespace waits for the Widget.

**How to find it.** Look for what remains: a loop over the namespaced kinds
(`kubectl api-resources --verbs=list --namespaced`) finds the Widget `w1`.
`kubectl get crd` shows the group. `kubectl get deploy,statefulset,daemonset
-A` finds no controller for the group. The Widget's `deletionTimestamp` and
`finalizers` show the key.

**The fix.** When no controller runs and the object's cleanup no longer matters,
clear the finalizer on that one object: `kubectl patch widget w1 -n g-s18
--type=merge -p '{"metadata":{"finalizers":null}}'`. Do not use the namespace
finalize shortcut: it leaves the Widget in storage.

**Taught in.** Partly. [08.05 Operators and
CRDs][c08.05-11-a-finalizer-whose-c],
section 11, clears a finalizer on a ConfigMap, and says its lab did not run a
custom resource whose operator was removed. [11.02 Operator
development][c11.02-4-install-it-on-a-clus],
step 4, shows a custom resource that stays Terminating while its controller is
scaled to zero. The answer adds the custom resource case: confirm that no
controller runs, then clear the key on that one object.

**What check tests.** The namespace is gone, and no Widget is left in any
namespace.

</details>

<details markdown="1">
<summary>Scenario 19</summary>

**What was wrong.** A ValidatingWebhookConfiguration with `failurePolicy:
Fail` covers Pod creation in `g-s19`, and the Service it calls has no backend.
Every Pod create is refused, so the ReplicaSet cannot make its Pods.

**How to find it.** The ReplicaSet's FailedCreate event names the webhook
`vpod.gauntlet.example`. `kubectl get validatingwebhookconfiguration
g-s19-webhook -o jsonpath=...` shows `Fail`, and `kubectl get
service,endpoints -n g-s19` shows no Service behind the call.

**The fix.** Set the failure policy to `Ignore`: `kubectl patch
validatingwebhookconfiguration g-s19-webhook --type=json -p
'[{"op":"replace","path":"/webhooks/0/failurePolicy","value":"Ignore"}]'`. The
recording stops there, because it has no backend to bring back. With a real
backend, restore it and apply the reviewed configuration again.

**Taught in.** [11.01 Admission
webhooks][c11.01-lab-break-the-webhook],
in the lab that breaks the webhook on purpose: the `Ignore` patch, then
restoring the reviewed file. [05.07 Admission control and policy as
code][c05.07-when-the-engine-is-dow]
gives `Ignore` as the least disruptive step. Fully taught.

**What check tests.** A probe Pod can be created in `g-s19`, and the webhook
configuration no longer has `Fail`.

</details>

<details markdown="1">
<summary>Scenario 20</summary>

**What was wrong.** metrics-server runs with its defaults, so it verifies each
kubelet's serving certificate. On kind, those certificates carry no IP
addresses, so verification fails. The resource metrics API then has no
backend, and the HPA has no CPU numbers.

**How to find it.** `kubectl describe hpa web -n g-s20` shows `ScalingActive`
False with `FailedGetResourceMetric`. `kubectl get apiservice
v1beta1.metrics.k8s.io` shows `False (MissingEndpoints)`. The metrics-server
log (`kubectl -n g-s20-metrics logs deploy/metrics-server`) says the
certificate has no IP SANs. Then read the kubelet-serving certificate signing
requests (CSRs).

**The fix.** Do not add `--kubelet-insecure-tls`. On each node, keep a copy of
the kubelet config and add `serverTLSBootstrap: true`, then restart the
kubelet. Inspect each kubelet-serving CSR first: the requestor must be the
node it names, and the names inside must be that node's own. Then approve them
with `kubectl certificate approve`, and wait for the metrics-server rollout.
The recording makes the node change with `docker exec` into each kind node.

**Taught in.** Partly. [06.04
Autoscaling][c06.04-0-prerequisites-self-b],
section 0, has the APIService at MissingEndpoints, the IP SAN log lines, the
`serverTLSBootstrap` change, the CSR inspect-then-approve step and the `grep
-c insecure` check. Its one `ScalingActive False` example, in section 5, is
the custom-metric form (`FailedGetPodsMetric`). For the resource-metric form,
the path from the HPA to the APIService to the metrics-server log is yours to
follow. [06.01 Observability:
metrics][c06.01-1-metrics-server-the-r],
section 1, shows the same APIService state.

**What check tests.** The APIService is True, `kubectl top nodes` prints rows,
the HPA reports `ScalingActive` True, and the metrics-server arguments contain
no `insecure` flag. The fix must not turn verification off.

</details>

<details markdown="1">
<summary>Scenario 21</summary>

**What was wrong.** A release added a label with unbounded values, `user_id`.
One scrape now returns about 4,000 samples against `sample_limit: 500`, so
Prometheus fails the whole scrape and keeps no samples from it.

**How to find it.** The targets API shows `lastError=sample limit exceeded`
for the job. `scrape_samples_scraped` for the job is about 4,003. The
Prometheus ConfigMap holds `sample_limit: 500`. `kubectl set env
deploy/catalog --list` shows `USERS=500`, the change in the release.

**The fix.** Roll the release back: `kubectl set env deploy/catalog USERS-`,
then wait for the rollout. Keep `sample_limit` in place. While the app is
being fixed, the chapter also offers a `metric_relabel_configs` rule that
drops the samples with the label, followed by a Prometheus restart. The
recording does not run that route.

**Taught in.** [06.08 Platform alerting and Prometheus at
scale][c06.08-step-11-sample-limit-a],
step 11, with its substep 11c (roll the release back). The drop rule is in
[step
10][c06.08-step-10-a-relabel-drop].
Fully taught.

**What check tests.** `up` for the job is 1, the samples after relabelling are
at most 500, and the target has no last error. `scrape_samples_scraped` is not
used, because it counts before relabelling.

</details>

<details markdown="1">
<summary>Scenario 22</summary>

**What was wrong.** The PodDisruptionBudget sets `minAvailable` to 3, the
replica count of `web`. No voluntary eviction is allowed, so a drain of the
one worker never finishes.

**How to find it.** The drain prints eviction errors and ends at its timeout.
`kubectl get pdb web -n g-s22` shows ALLOWED DISRUPTIONS 0, and `kubectl get
nodes` shows the worker as `SchedulingDisabled`.

**The fix.** Lower the floor to what one node can lose: `kubectl patch pdb web
-n g-s22 --type merge -p '{"spec":{"minAvailable":2}}'`. Then run `kubectl
uncordon` on the worker if it is still cordoned. Do not use
`--disable-eviction`, which skips the budget.

**Taught in.** [06.05 Reliability and
disruptions][c06.05-3-notice-a-refused-pat],
section 3, shows a budget set to the full replica count that lets no eviction
through, and section 2 reads the budget before an eviction. [19.04 Node
maintenance, failure and
replacement][c19.04-when-a-drain-will-not]
covers drains that will not finish. Fully taught.

**What check tests.** The budget `web` still exists and leaves room to lose a
Pod, it allows a disruption now, the worker is schedulable, and `web` has three
ready replicas. Deleting the budget does not pass. Run `check` before you drain
again. On this one-worker cluster a
drain after the fix evicts a Pod that cannot reschedule, and the budget falls
back to 0.

</details>

<details markdown="1">
<summary>Scenario 23</summary>

**What was wrong.** The Deployment has no readiness probe, no `preStop` hook
and a 2 second termination grace period. New Pods get traffic before they
listen, and old Pods stop before the proxy has dropped them.

**How to find it.** Run one restart under load through the ingress, and read the
status codes that the load Pod logs. Then read the Deployment's
`readinessProbe`, `lifecycle` and `terminationGracePeriodSeconds`.

**The fix.** Add a readiness probe, raise `terminationGracePeriodSeconds` to 30,
add a `preStop` sleep of 5 seconds, and set `maxUnavailable` to 0. Raise the
grace period first, because the API server refuses a sleep that is not shorter
than the grace period. The recording makes the change in one patch after it
shows that refusal.

**Taught in.** [06.05 Reliability and
disruptions][c06.05-7-the-negative-control],
section 7, runs the negative control and each fix one at a time, and section 8
times endpoint propagation. [01.02 Health and
lifecycle][c01.02-lifecycle-hooks]
covers the `preStop` hook.

**What check tests.** The gating part is structural: a readiness probe, a
`preStop` sleep, a grace period longer than the sleep, and a rollout with
every Pod Ready. The traffic count is printed, not gating, because it is noisy
on a small runner.

</details>

<details markdown="1">
<summary>Scenario 24</summary>

**What was wrong.** gRPC runs every call on one HTTP/2 connection. kube-proxy
balances per connection, not per call, and the server never ends its
connections. Every call lands on the Pod that the connection first reached.

**How to find it.** The client's per-Pod tally names one Pod. `kubectl get
pods -n g-s24 -l app=grpc` shows three Running, Ready replicas, so the problem
is not missing Pods. `kubectl get deploy grpc -n g-s24 -o jsonpath=...` shows
that `MAX_AGE_MS` is not set.

**The fix.** Make the server end its connections, so that new ones reach other
Pods: `kubectl set env deploy/grpc -n g-s24 MAX_AGE_MS=5000`, then wait for
the rollout. The other two fixes in 02.08 need more work: a headless Service
with `round_robin` in the client (step 6), or a GRPCRoute on a gateway (step
7). The recording tests only the first.

**Taught in.** [02.08 gRPC, streaming and a retry storm at the
gateway][c02.08-step-5-deliberate-one].
Step 5 shows the failure, and [step
8][c02.08-step-8-maxconnectionag]
sets `MAX_AGE_MS`. Fully taught.

**What check tests.** Over 40 seconds, calls on one channel reach at least two
Pods in 5-second windows.

</details>

<details markdown="1">
<summary>Scenario 25</summary>

**What was wrong.** The ClusterQueue's cpu `nominalQuota` is 0, so the JobSet's
Workload cannot reserve quota for the whole gang. Kueue keeps the gang
suspended, and no Pod is made.

**How to find it.** Read the Workload's QuotaReserved message, then the quota
on the ClusterQueue:

```sh
kubectl get workloads.kueue.x-k8s.io -n g-s25 -o jsonpath='{.items[0].status.conditions[?(@.type=="QuotaReserved")].message}'
kubectl get clusterqueue g-s25-cq -o jsonpath='{range .spec.resourceGroups[0].flavors[0].resources[*]}{.name}{" nominalQuota "}{.nominalQuota}{"\n"}{end}'
```

**The fix.** Set the cpu `nominalQuota` back to 4. Kueue then admits the whole
gang, and its Pods start together. The gang asks for 500m in all, so a smaller
quota of at least 500m also passes `check`.

**Taught in.** [12.03, section 3][ref2] sets the quota to 0, shows the empty
RESERVED IN column and restores it. [12.16, Part 1][ref3] shows the same kind
of QuotaReserved message for a GPU flavor.

**What check tests.** That the ClusterQueue has at least 500m of cpu quota,
that the Workload was admitted, and that the JobSet completes within 240
seconds.

</details>

<details markdown="1">
<summary>Scenario 26</summary>

**What was wrong.** The ResourceClaimTemplate asks for a device with at least
100Gi of memory. Every device in the slices has 80Gi, so no device can match
the claim.

**How to find it.** Work through the checks in [12.02, section 6f][ref4] in
order. The event does not name the cause. Read the claim, then the devices
other claims hold, then the claim's selector against the slices:

```sh
kubectl get resourceclaim -n g-s26
kubectl get resourceclaim -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" holds "}{.status.allocation.devices.results[*].device}{"\n"}{end}'
kubectl get resourceslices -o json
kubectl get resourceclaimtemplate big-gpu -n g-s26 -o jsonpath='{.spec.spec.devices.requests[0].exactly.selectors[0].cel.expression}'
```

**The fix.** Create a new ResourceClaimTemplate whose selector a free device
meets, for example a memory threshold of 80Gi or less. Then delete the Pod and
create it again so that it uses the new template.

**Taught in.** [12.02, section 6f][ref4] builds this fault on one node with
eight devices and gives the order of checks. Its part [Correct the template
and recreate the Pod][c12.02-correct-the-template] shows that neither the
template nor the Pod can be edited in place, then applies a corrected template
and recreates the Pod. The CEL selectors on device attributes are in [12.11,
Step 14][ref6]. Fully taught.

**What check tests.** That a Pod from a claim template is Ready and that its
claim is allocated and reserved.

</details>

<details markdown="1">
<summary>Scenario 27</summary>

**What was wrong.** The fake device plugin's DaemonSet was deleted, so the
kubelet has no healthy devices. The Pod was given `nodeName`, so it skipped
the scheduler and was refused at admission. A Pod that is Failed this way does
not recover on its own.

**How to find it.** Read the Pod's phase, reason and message, then the node's
allocatable count, then the DaemonSets that should be running:

```sh
kubectl get pod gpu-pod -n g-s27 -o json | jq '.status|{phase,reason,message}'
kubectl get node pg-gauntlet-worker -o jsonpath='{.status.allocatable.example\.com/gpu}{"\n"}'
kubectl get daemonsets -A
```

**The fix.** Apply the plugin DaemonSet again and wait for its rollout to
finish. Then delete the Failed Pod and create it again, so that the Pod is
scheduled with its device.

**Taught in.** [12.11, Step 8][ref7] shows the capacity and allocatable split,
the Failed Pod that stays Failed until it is deleted, and the Pending result
for a Pod without `nodeName`. The chapter shows the delete as cleanup, so the
recreate step is implied.

**What check tests.** That allocatable matches the plugin's device count, that
a recreated GPU Pod is Running, and that no Failed Pod is left in `g-s27`.

</details>

<details markdown="1">
<summary>Scenario 28</summary>

**What was wrong.** A fatal Xid 79 line was written to the fake kernel log on
the worker. node-problem-detector set `GPUFatalXid` to True, and the
remediation stand-in tainted the node with `gpu.example.com/unhealthy`,
cordoned it and drained it.

**How to find it.** Read the condition and the taints on the worker. The node
reads Ready, so the condition is the place to look:

```sh
kubectl get node pg-gauntlet-worker -o jsonpath='{range .status.conditions[?(@.type=="GPUFatalXid")]}{.status}{" "}{.reason}{"\n"}{end}'
kubectl get node pg-gauntlet-worker -o jsonpath='{.spec.taints}{"\n"}'
```

**The fix.** In this order: empty `/var/log/gpu-fake/kern.log` on the worker,
delete the node-problem-detector Pod so that it rebuilds the condition, then
`kubectl taint node pg-gauntlet-worker gpu.example.com/unhealthy-` and
`kubectl uncordon pg-gauntlet-worker`.

**Taught in.** [12.12, Step 16][ref8] shows a fatal Xid turning the condition
True while the node stays Ready. [12.12, Step 20][ref9] gives the repair
order.

**What check tests.** That `GPUFatalXid` is False, that the worker has no
unhealthy taint and is schedulable, and that both trainer Pods are Running.

</details>

<details markdown="1">
<summary>Scenario 29</summary>

**What was wrong.** The simulator Deployment runs with `--max-num-seqs=1`.
Every user after the first waits for a slot, while the KV cache stays almost
empty.

**How to find it.** Read the three gauges on the simulator's `/metrics`:
running, waiting and cache usage. Running at the slot limit, waiting above
zero and a near-empty cache mean the batch is full. The cache is not the
problem. Find the flag in the Deployment:

```sh
kubectl -n g-s29 get deployment sim -o yaml | grep max-num-seqs
kubectl -n g-s29 port-forward svc/sim 18291:8000 &
curl -s localhost:18291/metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)\{'
kill %1
```

**The fix.** Set `--max-num-seqs` back to 4 in the Deployment's args and let the
Deployment roll out. Adding replicas on a queue-depth rule is the other lever.

**Taught in.** [12.13, Three causes of queueing][ref10] says to read
`num_requests_running` first: if it sits at the batch limit, the batch is
full. The queue target of two waiting requests per replica is in
[12.14][ref11]. The knee arithmetic (`max-num-seqs` divided by service time)
is in [12.19][ref12]. No chapter edits the flag and measures again. The step
here is a plain Deployment edit.

**What check tests.** That four users for 20 seconds give an average waiting
value below 1, and a client p95 below 1.5 times the set-up baseline.

</details>

<details markdown="1">
<summary>Scenario 30</summary>

**What was wrong.** The endpoint picker's default profile no longer has
`prefix-cache-scorer` at weight 3. Nothing steers a prompt to the replica that
holds its prefix.

**How to find it.** Compare hits and queries per replica, as the symptom did.
Then read the picker's scorer log and the values the chart was installed with.
The scorer log in the recorded fix shows only `queue-scorer` and
`kv-cache-utilization-scorer`:

```sh
kubectl -n g-s30-pool logs deployment/vllm-sim-epp | jq -r 'select(.body == "Calculated score") | .plugin' | sort | uniq -c
helm get values vllm-sim -n g-s30-pool -o yaml | grep -n -E 'type:|pluginRef|weight'
```

**The fix.** Put `prefix-cache-scorer` back with weight 3 under the default
profile in `pluginsCustomConfig`. Then upgrade the router gateway chart with
the edited values file, and wait for the picker's rollout.

**Taught in.** [12.15, Part A2][ref13] runs the prompts with the scorer and
without it. [12.15, the scorer weights][ref14] says where the weight is set
and how to change it.

**What check tests.** That a fresh run of the three-prompt script has at least
80 percent prefix-cache hits over the delta.

</details>

<details markdown="1">
<summary>Scenario 31</summary>

**What was wrong.** The InferencePool's `failureMode` is `FailClose`, and the
gateway applies it. The endpoint picker Deployment is at zero replicas, so the
gateway refuses every request it cannot score.

**How to find it.** Read the status code and the picker first. Then read the
pool's failure mode, and the gateway's own `failure_mode_allow` value. The
pool alone does not settle it, because the gateway may not follow the pool:

```sh
kubectl -n g-s30-pool get deployment vllm-sim-epp
kubectl get svc -n g-s30-pool -l istio.io/inferencepool-name -o jsonpath='{.items[0].metadata.labels.istio\.io/inferencepool-extension-failure-mode}{"\n"}'
kubectl -n g-s30-igw port-forward deployment/gateway-istio 15000:15000 &
sleep 2; curl -s localhost:15000/config_dump | jq -c '[.. | objects | select(has("overrides")) | .overrides | {failure_mode_allow}] | unique'
kill %1
```

**The fix.** Scale the picker back to one replica:

```sh
kubectl scale deployment/vllm-sim-epp -n g-s30-pool --replicas=1
```

Then decide whether `FailOpen` suits the service. Keep `FailClose` when
refusing a request is better than sending it unscored.

**Taught in.** [12.15, Part A3][ref15] scales the picker to zero, reads
`failure_mode_allow` in the gateway, and scales the picker back. The chapter
records that the gateway did not always follow the pool's mode. For that
reason this scenario's inject waits for `failure_mode_allow` to read false
before it reports the fault.

**What check tests.** That three requests through the gateway return 200 and
that the picker has one ready replica.

</details>

<details markdown="1">
<summary>Scenario 32</summary>

**What was wrong.** The object store is a lab container beside the cluster,
not part of it. The fault takes it off the `kind` Docker network, so the
archiver cannot reach it.

**How to find it.** The Cluster condition says the archiver failed. The
archiver counters show the same thing:

```bash
kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason} {.message}{"\n"}{end}'
kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT failed_count, last_failed_time > last_archived_time FROM pg_stat_archiver"
docker network inspect kind -f '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}'
```

The plugin sidecar log gives the reason. Read it with `kubectl -n g-s32 logs
db-1 -c plugin-barman-cloud`. Here it says `Could not connect to the endpoint
URL`, so the store cannot be reached. An `AccessDenied` in the same log means
that the store answers and refuses the request, for example because the key is
wrong.

**The fix.** Connect the store to the `kind` network at the address its
NetworkPolicy allows. Then switch WAL and read the counters again after a
short wait:

```bash
GIP=$(kubectl -n g-s32 get networkpolicy allow-object-store -o jsonpath='{.spec.egress[0].to[0].ipBlock.cidr}' | cut -d/ -f1)
docker network connect --ip "$GIP" kind pg-gauntlet-garage
kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT pg_switch_wal() IS NOT NULL"
```

Connecting it without `--ip` is not enough. The recorded run did that, and
`check` still said not fixed.

**Taught in.** [08.07, step 16b][s9-02], which breaks archiving with `docker
network disconnect` and restores it with `docker network connect --ip`.
[Steps 16c to 16i][c08.07-steps-16c-to-16i] read the sidecar log for the other
cause, a wrong key in the backup Secret, and recover without a restart.

**What check tests.** The object store is on the `kind` network, the last
archive is newer than the last failure, and the Cluster reports
ContinuousArchiving True.

</details>

<details markdown="1">
<summary>Scenario 33</summary>

**What was wrong.** An upgrade to an image tag that does not exist ran with
`--wait` and a short timeout. Helm recorded the revision as failed, and the
new Pods stayed in ErrImagePull.

**How to find it.** The history shows the newest revision failed and the one
before it deployed. The Pods show the pull error:

```bash
helm history ci-app -n g-s33
kubectl -n g-s33 get pods
```

**The fix.** Roll back to the last deployed revision, then upgrade again with
the good tag, using `--atomic` so a failed upgrade rolls itself back. The
chart carries the good tag in its own values:

```bash
helm rollback ci-app 1 -n g-s33 --wait
helm upgrade ci-app "$(dirname "$KUBECONFIG")/work/33/ci-app" \
  -n g-s33 --atomic --timeout 60s
kubectl -n g-s33 rollout status deploy/ci-app --timeout=60s
```

On Helm 4 use `--rollback-on-failure` in place of `--atomic`. Do not roll back
to the failed revision: it carries the bad tag.

**Taught in.** [07.01, section 4][s9-03] shows the failed revision in prose,
the `--atomic` case and a rollback to revision 1 with `--wait`. [Section
4a][c07.01-4a-a-release-stuck] reads `helm history` before it rolls back. Its
fault is a different one: the Helm process was killed, and the newest revision
says `pending-upgrade`, not `failed`.

**What check tests.** The newest revision is deployed, the Deployment finishes
its rollout, and it runs the good image reference.

</details>

<details markdown="1">
<summary>Scenario 34</summary>

**What was wrong.** The runner's image tag does not exist. The Deployment was
set to `registry.k8s.io/pause:9.99-missing`.

**How to find it.** The Pod status shows the pull error. Read the Events, not
the logs, because the container never started:

```bash
kubectl -n g-s34 get pods
kubectl -n g-s34 describe $(kubectl -n g-s34 get pods --field-selector status.phase=Pending -o name)
```

**The fix.** Set the image to a reference you know exists, or undo the rollout.
The recorded run did both. Undoing the rollout also works, and `kubectl` warns
that the Deployment was last applied with `kubectl apply`:

```bash
kubectl -n g-s34 set image deploy/ci-runner runner=GOOD_REF
kubectl -n g-s34 rollout undo deploy/ci-runner
```

**Taught in.** [08.03, section 4][s9-04] breaks the image on purpose, reads
the Events, and reverts with `kubectl set image`. `rollout undo` is not in
that section.

Two other pull failures look like this one in the Events, with a different
cause. [07.08, Mirror for an offline install][s9-05] shows a node that cannot
reach the registry. [07.09, The registry accepts only the builds
namespace][s9-06] shows a registry that answers HTTP 401 to a request with no
credential. This scenario does not inject either one.

**What check tests.** The Deployment no longer names the missing image, the
rollout completes, and no ci-runner container waits on a pull or a start.

</details>

<details markdown="1">
<summary>Scenario 35</summary>

**What was wrong.** The base renamed the Deployment from `catalog` to
`catalog-api`. The overlay's JSON patch still targets `catalog`, so it matches
nothing, and Kustomize does not report that as an error.

**How to find it.** Diff the render with and without the patch, or grep for
the name. The overlay renders `replicas: 1` with exit 0, so the render alone
does not look wrong. Run these from `work/35` in the directory that holds the
kubeconfig:

```bash
diff <(kubectl kustomize base) <(kubectl kustomize overlay)
grep -rn 'name: catalog' base overlay
```

`kubectl diff -k overlay` against the live object shows nothing here, because
the live Deployment already has one replica. Diff two renders instead.

**The fix.** Point the patch at the name the base has. The recorded run rewrote
the overlay with `target: {kind: Deployment, name: catalog-api}` and
`namespace: g-s35`, then applied it. Run these from the same directory:

```bash
kubectl kustomize overlay | grep replicas
kubectl apply -k overlay
kubectl -n g-s35 rollout status deploy/catalog-api --timeout=90s
```

**Taught in.** [07.02, section 9f][s9-07], case 3a: a patch whose target
matches nothing is not an error, and the guide says to diff the render or grep
the field you meant to change.

**What check tests.** The overlay renders `replicas: 3` once, and the live
Deployment `catalog-api` in `g-s35` has three replicas.

</details>

<details markdown="1">
<summary>Scenario 36</summary>

**What was wrong.** Someone ran `kubectl label` to pin the enforce version
label to `v1.25` on a namespace the code manages as `latest`. The namespace
still enforces `restricted`, but against the rules of an old Kubernetes
version, so later tightening of that level would not apply. The live object
and the code now disagree.

**How to find it.** The plan exits 2 and shows the label change. The namespace
shows the live value:

```bash
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" plan \
  -detailed-exitcode -input=false
kubectl get ns g-s36-managed --show-labels
```

**The fix.** Decide who is right. The code says `latest` and is right
here, so apply puts the label back. If the hand edit was right, write it into
the code first, then apply:

```bash
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" apply -input=false
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" plan \
  -detailed-exitcode -input=false
```

The second plan exits 0. Do not edit the code to `v1.25` to match the
cluster. That silences the plan and pins the namespace to an old policy
version, and `check` refuses it.

**Taught in.** Only partly. [10.07, step 9b][c10.07] shows a plan that exits 2,
an apply, and a plan that exits 0, but there the code changed first.
[10.02][c10.02] gives the exit codes for a scheduled drift check: 0 none, 2
drift, 1 error. [14.07][c14.07] weighs roll forward against revert, but its
example is illustrative and was not run. [05.02][c05.02], steps 12f and 12g,
teaches the enforce-version label and why a pinned version changes what
restricted means. The guide does not show a Terraform apply putting back a live
hand edit on kind. That step is this answer's addition. [07.04, section
7][c07.04-7-drift-and-rollback] shows the Argo CD form, where `selfHeal`
reverts a hand edit.

**What check tests.** The plan exits 0, the live label equals the code, and
both say `latest`.

</details>

<details markdown="1">
<summary>Scenario 37</summary>

**What was wrong.** The Application's `spec.destination.namespace` is
`kube-system`. The AppProject `g-s37` allows only `g-s37-apps`, so Argo CD
refuses the Application before it syncs.

**How to find it.** The condition names the namespace and the project. The
sync status stays Unknown, but an unreachable repository gives the same
status, so read the condition:

```bash
kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.status.conditions}{"\n"}'
kubectl -n g-s37-argocd get appproject g-s37 -o jsonpath='{.spec.destinations}{"\n"}'
kubectl -n g-s37-argocd get application g-s37-web -o jsonpath='{.spec.destination}{"\n"}'
```

**The fix.** Point the destination back at the namespace the project allows.
Then ask Argo CD to look now, rather than wait for its next poll, which can
take three minutes:

```bash
kubectl -n g-s37-argocd patch application g-s37-web --type merge -p '{"spec":{"destination":{"namespace":"g-s37-apps"}}}'
kubectl -n g-s37-argocd annotate application g-s37-web argocd.argoproj.io/refresh=normal --overwrite
```

Do not widen the project's destinations. That undoes the tenant fence, and
`check` fails it.

**Taught in.** Partly. [07.04, section 4][s9-11] records the
`InvalidSpecError` message for a `kube-system` destination and says that
destinations are one namespace. [Section 7a][c07.04-7a-a-sync-that-fails] uses
the refresh annotation, with the value `hard`. The guide does not show the
patch, which is this answer's addition. Section 7a also teaches a different
fault: a sync that starts and then fails.

**What check tests.** The Application has no `InvalidSpecError` condition, and
the project still allows only `g-s37-apps`. The sync status prints as
information but does not decide the result.

</details>

<details markdown="1">
<summary>Scenario 38</summary>

**What was wrong.** The Certificate's `issuerRef` names `g-s38-ca-typo`, and no
ClusterIssuer has that name.

**How to find it.** Read the chain: the Certificate, then the
CertificateRequest message, then the ClusterIssuers that exist:

```bash
kubectl get certificate -n g-s38
kubectl get certificaterequest -n g-s38 -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}'
kubectl get clusterissuer
```

**The fix.** Point the issuer at one that exists, then wait for Ready:

```bash
kubectl patch certificate g-s38-tls -n g-s38 --type=merge -p '{"spec":{"issuerRef":{"name":"g-s38-ca"}}}'
kubectl -n g-s38 wait --for=condition=Ready certificate/g-s38-tls --timeout=90s
```

**Taught in.** [11.12, Step 7 and Step 7b][c11.12]. Step 7 breaks the issuer on
purpose and debugs it through the object chain, and Step 7b points the
Certificate at the issuer that exists.

**What check tests.** The Certificate names a ClusterIssuer that exists, the
Certificate is Ready, and the Secret `g-s38-tls` exists.

</details>

<details markdown="1">
<summary>Scenario 39</summary>

**What was wrong.** One rank's worker process is stopped with SIGSTOP. The
other rank waits in a collective, so both Pods stay Running and the step
counters stop.

**How to find it.** `TrainNoProgress` says the job is hung but names no rank.
`TrainRankScrapeFailing` names the stopped rank, because a frozen process stops
answering its scrape.

**The fix.** Three settings:

1. A short process-group timeout: `--pg-timeout 20` on the trainer, in place
   of the 1800 in the manifest. A blocked collective then fails in 20 s.
2. `maxRestarts: 3` in the JobSet's `failurePolicy`, with no rules, so the
   default `RestartJobSet` action applies. Each group restart spends one unit.
   This is not a `RestartJob` rule, which belongs to 12.21's elastic drill.
3. `activeDeadlineSeconds: 1800` on the child Job, as the outer bound. It
   counts from the start of the Job, not from the stall.

Edit `work/39/jobset.yaml`, the manifest the harness wrote beside the
kubeconfig. Delete the JobSet with `--cascade=foreground --wait`, then apply
the file. A group recreated at once can fail against Pods still terminating.

The recording stops rank 1 again after the fix. The group restarts 32 s later,
and the restart count reads 1.

**Taught in.** [12.24, No progress: the hang][c24-hang] explains both alerts.
[12.21, Drill 5: a hung rank][c21-d5] teaches the three settings.

**What check tests.** The process-group timeout is 120 s or less, `maxRestarts`
is at least 1, and the child Jobs have a deadline. Both ranks answer and their
step counters move, and `TrainNoProgress` is not firing.

</details>

<details markdown="1">
<summary>Scenario 40</summary>

**What was wrong.** Rank 1's CPU limit is cut from 1 to 250m while its Pod
runs. The container is resized in place, so the Pod is not replaced and its
restart count stays at 0.

**How to find it.** `TrainStraggler` fires, but the steps per second look the
same on all three ranks, so the rate does not name the slow rank. Compare each
rank's compute time per step with the median instead. The slow rank's ratio is
well above 1.5. Its phase shares show why: it spends most of each step
computing, while the other two spend most of theirs communicating.

```bash
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=job_rank:train_compute_seconds_per_step:ratio' http://localhost:9090/api/v1/query
kubectl get pods -n g-s40 -o custom-columns=NAME:.metadata.name,CPU_LIMIT:.spec.containers[0].resources.limits.cpu
```

**The fix.** Give rank 1 its CPU limit back in place, with the same resize
subresource that cut it. The recording uses:

```bash
kubectl -n g-s40 patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"1"}}}]}}'
```

Moving the rank to another node is not taught in 12.24, so this answer does
not offer it.

**Taught in.** [12.24, A straggler][c24-strag] and [A slow node][c24-slow]
teach the diagnosis. [12.24, Step 10: a slow node][c24-step10] uses the resize
call to cut the limit and restores the limit afterwards, which is the fix.

**What check tests.** No rank's CPU limit is below 1, and a removed limit
counts as passing. All three ranks are Ready and their steps move. The slowest
rank's compute per step is within 1.3 times the median, and `TrainStraggler`
is not firing. The check uses 1.3, below the alert's 1.5, so a ratio that is
only just under the alert line does not count as fixed.

</details>

<details markdown="1">
<summary>Scenario 41</summary>

**What was wrong.** The orders service keeps one database transaction open
across its call to the stock service (`TX_SCOPE` is `order` in the ConfigMap
`orders-config`). Each order in flight holds a pool connection while the
database does nothing for it, so the pool of 8 runs out. The stock service
takes 200 ms to answer in this scenario; that is the setting, not the fault.

**How to find it.** Compare `db_pool_acquired_conns` with
`db_pool_max_conns`: the pool is full. Then ask the database what those
sessions do, with `pg_stat_activity` grouped by `state`. They are `idle in
transaction`, and their last statement is the `INSERT`. The time of one stock
call, from `stock_call_duration_seconds`, is about what each of them waits.

**The fix.** Set `TX_SCOPE` to `insert` and restart the orders
Deployment, so that the reservation is made before the transaction starts. The
price is that a reservation can be left with no order if the insert then
fails. A larger `POOL_SIZE` is not the fix: at 32 the alerts stop, and `check`
still fails, because sessions still sit idle in transaction.

**Taught in.** [20.03, step 13][c20.03-step-13] for a pool that is
full while the database is not busy, and [20.03, step 11][c20.03-step-11] for
reading `idle in transaction` in `pg_stat_activity`. Neither states that a
transaction must not stay open across a call to another service. This answer
adds that step, because the open transaction is what keeps the connection.

**What check tests.** The two common lines, and that, while the stock service
takes 500 ms, no database session is seen idle in a transaction for more than
50 ms.

</details>

<details markdown="1">
<summary>Scenario 42</summary>

**What was wrong.** The retry settings multiply the load on the stock
service: 6 attempts for each reservation, 300 ms for each attempt, and no
retry budget. A call takes 200 ms in this scenario, so it fits inside the
limit while nothing waits. Once calls are slow for a moment, attempts are
given up and followed by others, the extra calls queue for the stock
service's 32 workers, and each call then waits longer than the limit. The
storm feeds itself: it does not end with the slow spell that `inject` makes,
or with a restart of every service.

**How to find it.** The orders log has `stock call failed` with `try` up to 6.
Divide the rate of `stock_calls_total` by the rate of
`stock_reservations_total`: it is about 6 calls for each reservation. The
stock service's `reservations_total` by `result` shows no reservation that
succeeded, only work done for callers that had gone (`nobody_waiting`) and
calls given up in the queue (`abandoned_in_queue`). Its
`reservation_duration_seconds` has a median above the 300 ms allowed. Read the
three `STOCK_` settings in `orders-config`.

**The fix.** Set `STOCK_ATTEMPTS` to 2, `STOCK_TRY_TIMEOUT` to
`800ms` and `STOCK_RETRY_BUDGET` to `0.1`, and restart the orders Deployment.
The retries are the cause: in a rehearsal, 2 attempts and the budget alone,
with the limit left at 300 ms, also passed `check`. A longer timeout alone
ends the alerts, and `check` still fails, because the next slow spell is
multiplied again.

**Taught in.** [02.08, steps 16 and 17][c02.08-step-16] for what
retries add and what a retry budget caps, and [02.08, step
20e][c02.08-step-20e] for how attempts multiply. The chapter sets these at the
gateway; here the same three limits are settings of the service. That a storm
of retries can outlast what started it, and that the time allowed for one
attempt needs room above the time the call normally takes, are what this
answer adds.

**What check tests.** The two common lines, and that, while every call to
the stock service fails for ten seconds, it is called no more than about twice
for each reservation.

</details>

<details markdown="1">
<summary>Scenario 43</summary>

**What was wrong.** The stock service's TLS certificate has expired. The
CA that signed it is still valid and is still the one the orders service
trusts.

**How to find it.** Orders fail at once while book reads succeed. The orders
log has `x509: certificate has expired or is not yet valid`. Decode `tls.crt`
from the Secret `stock-tls` and read it with `openssl x509 -noout -subject
-dates`; do the same for `ca.crt` in the Secret `stock-issuer`.

**The fix.** Make a new key and a signing request, sign it with the
lab CA (its key is in `stock-issuer`, which is a lab convenience) with the
names `stock`, `stock.g-app.svc` and `stock.g-app.svc.cluster.local` as
subject alternative names and `serverAuth` as the usage, put the pair in
`stock-tls`, and restart the stock Deployment, which reads its certificate
only at start. Delete your copies of the two private keys.

**Taught in.** [20.04, steps 6 and 7][c20.04-step-6] for how an
expired certificate is refused, [20.04, step 9][c20.04-step-9] for why a
server that loads its certificate once needs a restart, and [11.12, part
1][c11.12-part-1] for signing with `openssl` and checking with `openssl
verify`. The chapter signs its leaves with `openssl ca`; this answer uses
`openssl x509 -req`, as the same part does for its intermediates.

**What check tests.** The two common lines, and that the stock service's
certificate verifies, with the CA bundle orders mounts and under the name
orders calls, and has a day or more left. Turning verification off, or calling
over plain HTTP, does not pass.

</details>

<details markdown="1">
<summary>Scenario 44</summary>

**What was wrong.** The orders service asks the stock service a second
time when the first answer has not come after 100 ms (`STOCK_HEDGE_AFTER`),
and takes whichever answers first. Nothing receives the other answer, so its
goroutine blocks on the send for good and never gives back its place among the
64 calls allowed (`STOCK_MAX_CALLS`). When the places are gone, no order can
call stock.

**How to find it.** `go_goroutines` for the orders job is in the thousands.
Read the goroutine profile from the running Pod, at
`/debug/pprof/goroutine?debug=1` on port 6060 (the load Pod can fetch it with
`/depot get URL`): almost all of them are at one line of
`(*gauntletStore).try`, and 64 more at another line of it. The rate of
`stock_calls_total` falls to nothing although orders keep arriving: every one
of the 64 places is held by a goroutine that will never finish.

**The fix.** Set `STOCK_HEDGE_AFTER` to `off` and restart the orders
Deployment. In the code the fix would be a channel with room for both answers;
that was not run. Raising `STOCK_MAX_CALLS` quietens the alerts and leaves the
goroutines piling up.

**Taught in.** [20.01, step 3b][c20.01-step-3b] for a goroutine
that sends on a channel nobody receives from, and [06.06, tail amplification
and hedged requests][c06.06-hedge] for what a second request costs. The
chapter finds the leak with a test and the `goroutineleak` profile. Reading
the goroutine profile of a running service is the step this answer adds, and
so is the fix: with no second request there is no answer left without a
receiver.

**What check tests.** The two common lines, and that, after the stock
service has been slow for eight seconds, no goroutine of the orders service's
own code is left blocked on a channel send.

</details>

<details markdown="1">
<summary>Scenario 45</summary>

**What was wrong.** A migration Job adds a column and backfills it row by
row in one transaction. The `ALTER TABLE` takes an `ACCESS EXCLUSIVE` lock on
`orders`, which is held until the backfill commits. Every read and write of
the table waits behind it, and the pool fills with the waiting.

**How to find it.** The orders log has `pool_busy` for orders and for book
reads. In `pg_stat_activity`, the sessions wait on a `Lock` and
`pg_blocking_pids` names one session, `orders-migrate`, with a transaction far
older than any other. `pg_locks` shows its `AccessExclusiveLock`.
`kubectl get jobs` and the ConfigMap `orders-migration` show where it comes
from.

**The fix.** Delete the Job `orders-migrate`, then check that its
session is gone and end it with `pg_terminate_backend` if it is not. Ending
the session alone does not work, because the Job runs again. Then make the
change in steps that hold no lock for long: add the column with a
`lock_timeout`, and fill the old rows in batches that each commit. On a live
system, new rows would be made to fill the column first.

**Taught in.** [15.07, step 5f][c15.07-5f] for what queues behind
an `ALTER TABLE` and for `lock_timeout`, [15.07, step 5h][c15.07-5h] for the
backfill in batches and [15.07, step 5j][c15.07-5j] for a migration as a Job.
[20.03, step 11][c20.03-step-11] shows ending a session.

**What check tests.** The two common lines, and that no session holds or
waits for a lock on `orders` that stops writers, no Job in `g-app` is left
unfinished (a suspended Job counts as unfinished), and the table still has its
history.

</details>

<details markdown="1">
<summary>Scenario 46</summary>

**What was wrong.** The index `orders_book_created_idx` on `orders
(book_id, created_at)` is gone. Before each order the service sums the copies
of the book ordered in the last minute, and without the index that reads a
large part of a table with 2,000,000 rows of history.

**How to find it.** The database log shows that sum taking hundreds of
milliseconds, and it heads `pg_stat_statements` by total time. `EXPLAIN
(ANALYZE, BUFFERS)` on it shows thousands of buffers and many rows removed by
a filter. `\d orders` shows no index on `(book_id, created_at)`.

**The fix.** `CREATE INDEX CONCURRENTLY orders_book_created_idx ON
orders (book_id, created_at)`, which builds without stopping writes. An index
on `book_id` alone ends the alerts, and `check` still fails, because the
lookup still reads every order the book ever had.

**Taught in.** [20.03, steps 2 to 4][c20.03-step-4] for reading a
plan and finding the costly statement, [20.03, step 6][c20.03-step-6] for an
index whose columns follow what the statement filters and sorts on, and
[15.07, steps 5c to 5e][c15.07-5d] for building it on a live table.

**What check tests.** The two common lines, and that the lookup reads fewer
than 1,000 pages while the table still has its history.

</details>

[c00.01]: ../00-foundations/01-why-kubernetes.md
[c00.02]: ../00-foundations/02-containers-and-images.md
[c00.03]: ../00-foundations/03-architecture-overview.md
[c00.04]: ../00-foundations/04-control-plane-deep-dive.md
[c00.05]: ../00-foundations/05-node-components.md
[c00.06]: ../00-foundations/06-declarative-api-model.md
[c00.07]: ../00-foundations/07-local-cluster-setup.md
[c00.08]: ../00-foundations/08-security-foundations.md
[c01.01]: ../01-core-workloads/01-pods.md
[c01.02]: ../01-core-workloads/02-health-and-lifecycle.md
[c01.03]: ../01-core-workloads/03-resources-and-qos.md
[c01.04]: ../01-core-workloads/04-replicasets-and-deployments.md
[c01.05]: ../01-core-workloads/05-statefulsets.md
[c01.06]: ../01-core-workloads/06-daemonsets.md
[c01.07]: ../01-core-workloads/07-jobs-and-cronjobs.md
[c01.08]: ../01-core-workloads/08-deployment-strategies.md
[c02.01]: ../02-networking/01-networking-model.md
[c02.02]: ../02-networking/02-services.md
[c02.03]: ../02-networking/03-dns-and-discovery.md
[c02.04]: ../02-networking/04-ingress.md
[c02.05]: ../02-networking/05-gateway-api.md
[c02.06]: ../02-networking/06-network-policies.md
[c02.07]: ../02-networking/07-service-data-path.md
[c02.08]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[c03.01]: ../03-config-and-storage/01-configmaps.md
[c03.02]: ../03-config-and-storage/02-secrets.md
[c03.03]: ../03-config-and-storage/03-volumes.md
[c03.04]: ../03-config-and-storage/04-persistent-storage.md
[c03.05]: ../03-config-and-storage/05-stateful-data-patterns.md
[c03.06]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md
[c04.01]: ../04-scheduling/01-scheduler-and-nodes.md
[c04.02]: ../04-scheduling/02-affinity-taints-topology.md
[c04.03]: ../04-scheduling/03-priority-and-preemption.md
[c04.04]: ../04-scheduling/04-scheduler-configuration-and-scale-testing.md
[c04.05]: ../04-scheduling/05-a-scheduler-plugin-in-go-and-native-gangs.md
[c05.00]: ../05-security/00-the-attackers-view.md
[c05.01]: ../05-security/01-authn-authz-rbac.md
[c05.02]: ../05-security/02-pod-security.md
[c05.03]: ../05-security/03-supply-chain.md
[c05.04]: ../05-security/04-secrets-and-cluster-hardening.md
[c05.05]: ../05-security/05-kernel-isolation.md
[c05.06]: ../05-security/06-control-plane-and-node-hardening.md
[c05.07]: ../05-security/07-admission-control-and-policy-as-code.md
[c05.08]: ../05-security/08-audit-detection-and-incident-response.md
[c05.09]: ../05-security/09-running-security-on-a-platform-team.md
[c05.10]: ../05-security/10-capstone-attack-and-harden-the-bookstore.md
[c06.01]: ../06-production-readiness/01-observability-metrics.md
[c06.02]: ../06-production-readiness/02-logging.md
[c06.03]: ../06-production-readiness/03-tracing.md
[c06.04]: ../06-production-readiness/04-autoscaling.md
[c06.05]: ../06-production-readiness/05-reliability-and-disruptions.md
[c06.06]: ../06-production-readiness/06-capacity-and-cost.md
[c06.07]: ../06-production-readiness/07-slos-and-error-budgets.md
[c06.08]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[c07.01]: ../07-delivery/01-packaging-helm.md
[c07.02]: ../07-delivery/02-packaging-kustomize.md
[c07.03]: ../07-delivery/03-cicd-pipeline.md
[c07.04]: ../07-delivery/04-gitops-argocd.md
[c07.05]: ../07-delivery/05-progressive-delivery.md
[c07.06]: ../07-delivery/06-flux-in-practice.md
[c07.07]: ../07-delivery/07-preview-environments-and-upgrade-waves.md
[c07.08]: ../07-delivery/08-image-builds-and-registry-operations.md
[c07.09]: ../07-delivery/09-ci-engines-jenkins-and-gitlab.md
[c07.10]: ../07-delivery/10-shipping-software-into-a-cluster-you-do-not-run.md
[c08.01]: ../08-day-2-operations/01-cluster-lifecycle.md
[c08.02]: ../08-day-2-operations/02-backup-and-dr.md
[c08.03]: ../08-day-2-operations/03-troubleshooting-playbook.md
[c08.04]: ../08-day-2-operations/04-multi-tenancy-and-namespaces.md
[c08.05]: ../08-day-2-operations/05-operators-and-crds.md
[c08.06]: ../08-day-2-operations/06-restore-drills-and-cluster-migration.md
[c08.07]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md
[c08.08]: ../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md
[c09.01]: ../09-end-to-end-bookstore/01-bookstore-end-to-end.md
[c10.01]: ../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md
[c10.02]: ../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md
[c10.03]: ../10-cloud-and-managed-kubernetes/03-cloud-identity.md
[c10.04]: ../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md
[c10.05]: ../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md
[c10.06]: ../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md
[c10.07]: ../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md
[c10.08]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md
[c10.09]: ../10-cloud-and-managed-kubernetes/09-terraform-modules-and-node-images.md
[c10.10]: ../10-cloud-and-managed-kubernetes/10-cloud-foundations-accounts-access-and-addresses.md
[c10.11]: ../10-cloud-and-managed-kubernetes/11-gke-for-eks-engineers.md
[c10.12]: ../10-cloud-and-managed-kubernetes/12-aks-for-eks-engineers.md
[c10.13]: ../10-cloud-and-managed-kubernetes/13-an-infrastructure-repository-run-by-a-team.md
[c11.01]: ../11-advanced-production-patterns/01-admission-webhooks.md
[c11.02]: ../11-advanced-production-patterns/02-operator-development.md
[c11.03]: ../11-advanced-production-patterns/03-api-priority-and-fairness.md
[c11.04]: ../11-advanced-production-patterns/04-service-mesh.md
[c11.05]: ../11-advanced-production-patterns/05-secrets-at-scale.md
[c11.06]: ../11-advanced-production-patterns/06-multi-cluster-and-fleet.md
[c11.07]: ../11-advanced-production-patterns/07-chaos-engineering.md
[c11.08]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[c11.09]: ../11-advanced-production-patterns/09-performance-and-scalability.md
[c11.10]: ../11-advanced-production-patterns/10-platform-engineering.md
[c11.11]: ../11-advanced-production-patterns/11-secret-delivery-patterns.md
[c11.12]: ../11-advanced-production-patterns/12-pki-and-workload-identity.md
[c11.13]: ../11-advanced-production-patterns/13-crd-validation-versions-and-storage-migration.md
[c11.14]: ../11-advanced-production-patterns/14-controller-engineering-and-testing.md
[c11.15]: ../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md
[c11.16]: ../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md
[c11.17]: ../11-advanced-production-patterns/17-controllers-for-external-systems.md
[c11.18]: ../11-advanced-production-patterns/18-a-stateful-operator.md
[c11.19]: ../11-advanced-production-patterns/19-a-node-repair-controller.md
[c12.01]: ../12-kubernetes-for-machine-learning/01-why-ml-on-kubernetes.md
[c12.02]: ../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md
[c12.03]: ../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md
[c12.04]: ../12-kubernetes-for-machine-learning/04-distributed-training.md
[c12.05]: ../12-kubernetes-for-machine-learning/05-notebooks-and-interactive.md
[c12.06]: ../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md
[c12.07]: ../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md
[c12.08]: ../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md
[c12.09]: ../12-kubernetes-for-machine-learning/09-securing-llm-serving-and-model-supply-chain.md
[c12.10]: ../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md
[c12.11]: ../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md
[c12.12]: ../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md
[c12.13]: ../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md
[c12.14]: ../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md
[c12.15]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md
[c12.16]: ../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md
[c12.17]: ../12-kubernetes-for-machine-learning/17-serving-a-model-on-several-gpus.md
[c12.18]: ../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md
[c12.19]: ../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md
[c12.20]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md
[c12.21]: ../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md
[c12.22]: ../12-kubernetes-for-machine-learning/22-collectives-parallelism-and-the-gpu-fabric.md
[c12.23]: ../12-kubernetes-for-machine-learning/23-ray-on-kubernetes.md
[c12.24]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md
[c12.25]: ../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md
[c12.26]: ../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md
[c12.27]: ../12-kubernetes-for-machine-learning/27-a-model-release-controller.md
[c12.28]: ../12-kubernetes-for-machine-learning/28-a-retrieval-service-with-an-evaluation-gate.md
[c13.01]: ../13-grand-capstone-bookstore-platform/01-bookstore-2-from-toy-to-platform.md
[c13.02]: ../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md
[c13.03]: ../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md
[c13.04]: ../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md
[c13.05]: ../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md
[c13.06]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[c13.07]: ../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md
[c13.08]: ../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md
[c13.09]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md
[c13.10]: ../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md
[c13.11]: ../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md
[c13.12]: ../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md
[c14.01]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[c14.02]: ../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md
[c14.03]: ../14-eks-in-production-a-to-z/03-eks-addon-management.md
[c14.04]: ../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md
[c14.05]: ../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md
[c14.06]: ../14-eks-in-production-a-to-z/06-cost-guardrails.md
[c14.07]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[c14.08]: ../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md
[c14.09]: ../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md
[c14.10]: ../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md
[c14.11]: ../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md
[c14.12]: ../14-eks-in-production-a-to-z/12-supply-chain-security.md
[c14.13]: ../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md
[c14.14]: ../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md
[c14.15]: ../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md
[c14.16]: ../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md
[c14.17]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[c15.01]: ../15-day-to-day-production-ops/01-pr-to-production-lifecycle.md
[c15.02]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[c15.03]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[c15.04]: ../15-day-to-day-production-ops/04-multi-environment-promotion.md
[c15.05]: ../15-day-to-day-production-ops/05-production-secrets-vault-eso.md
[c15.06]: ../15-day-to-day-production-ops/06-progressive-delivery-in-production.md
[c15.07]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[c15.08]: ../15-day-to-day-production-ops/08-feature-flags-and-dark-launches.md
[c15.09]: ../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md
[c15.10]: ../15-day-to-day-production-ops/10-incident-response-and-on-call.md
[c15.11]: ../15-day-to-day-production-ops/11-day-to-day-production-ops.md
[c15.12]: ../15-day-to-day-production-ops/12-capstone-first-90-days.md
[c18.01]: ../18-devsecops-practice/01-threat-modelling-as-a-method.md
[c18.02]: ../18-devsecops-practice/02-devsecops-lifecycle-and-operating-model.md
[c18.03]: ../18-devsecops-practice/03-maturity-drivers-and-metrics.md
[c18.04]: ../18-devsecops-practice/04-vulnerability-management-at-scale.md
[c18.05]: ../18-devsecops-practice/05-dependency-attacks-and-update-automation.md
[c18.06]: ../18-devsecops-practice/06-application-security-for-platform-engineers.md
[c18.07]: ../18-devsecops-practice/07-api-security-and-dast.md
[c18.08]: ../18-devsecops-practice/08-the-pipeline-as-a-target.md
[c18.09]: ../18-devsecops-practice/09-runners-and-repository-governance.md
[c18.10]: ../18-devsecops-practice/10-secrets-practice-and-leak-response.md
[c18.11]: ../18-devsecops-practice/11-posture-and-compliance-as-code.md
[c18.12]: ../18-devsecops-practice/12-detection-engineering-and-response-drills.md
[c19.01]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md
[c19.02]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[c19.03]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md
[c19.04]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md
[c19.05]: ../19-running-kubernetes-yourself/05-control-plane-failure-drills.md
[c19.06]: ../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md
[c19.07]: ../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md
[c19.08]: ../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md
[c20.01]: ../20-services-behind-the-platform/01-a-go-service-that-survives-production.md
[c20.02]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md
[c20.03]: ../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md
[c20.04]: ../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md
[c20.05]: ../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md
[c20.06]: ../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md
[c20.07]: ../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md
[c20.08]: ../20-services-behind-the-platform/08-a-process-that-takes-days.md
[ref2]: ../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md#3-the-gang-scheduled-2-worker-training-jobset-cpu-on-kind
[ref3]: ../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md#part-1-cohorts-borrowing-and-the-preemption-policies
[ref4]: ../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md#6f-a-claim-that-cannot-be-allocated-stays-pending
[c12.02-correct-the-template]: ../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md#correct-the-template-and-recreate-the-pod
[ref6]: ../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md#step-14-partitionable-devices-and-consumable-capacity
[ref7]: ../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md#step-8-the-plugin-disappears
[ref8]: ../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md#step-16-a-fatal-xid-79-is-written-the-condition-turns-true
[ref9]: ../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md#step-20-the-repair-is-a-stand-in-too
[ref10]: ../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md#three-causes-of-queueing
[ref11]: ../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md#mental-model
[ref12]: ../12-kubernetes-for-machine-learning/19-planning-an-llm-serving-fleet.md#how-it-works-under-the-hood
[ref13]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md#part-a2-the-same-prompts-with-the-scorer-without-it-and-by-service
[ref14]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md#the-scorer-weights-and-what-the-picker-logged
[ref15]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md#part-a3-the-picker-scaled-to-zero-failopen-and-failclose-deliberate
[s9-02]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md#step-16b-archiving-broken-on-purpose
[c08.07-steps-16c-to-16i]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md#steps-16c-to-16i-a-wrong-key-in-the-backup-secret
[s9-03]: ../07-delivery/01-packaging-helm.md#4-override-values-upgrade-roll-back
[c07.01-4a-a-release-stuck]: ../07-delivery/01-packaging-helm.md#4a-a-release-stuck-in-pending-upgrade
[s9-04]: ../08-day-2-operations/03-troubleshooting-playbook.md#4-induced-failure-a-imagepullbackoff-and-its-revert
[s9-05]: ../07-delivery/08-image-builds-and-registry-operations.md#mirror-for-an-offline-install
[s9-06]: ../07-delivery/09-ci-engines-jenkins-and-gitlab.md#the-registry-accepts-only-the-builds-namespace
[s9-07]: ../07-delivery/02-packaging-kustomize.md#9f-failing-builds-and-one-that-does-not-fail-deliberate
[s9-11]: ../07-delivery/04-gitops-argocd.md#4-apply-the-two-appprojects
[c07.04-7-drift-and-rollback]: ../07-delivery/04-gitops-argocd.md#7-drift-and-rollback-a-commit-is-the-only-fix
[c07.04-7a-a-sync-that-fails]: ../07-delivery/04-gitops-argocd.md#7a-deliberate-a-sync-that-fails
[c21-d5]: ../12-kubernetes-for-machine-learning/21-training-that-survives-failure.md#drill-5-a-hung-rank
[c24-hang]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#no-progress-the-hang
[c24-strag]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#a-straggler
[c24-slow]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#a-slow-node
[c24-step10]: ../12-kubernetes-for-machine-learning/24-observing-training-and-gpu-efficiency.md#step-10-a-slow-node
[src-01]: https://status.openai.com/incidents/ctrsv3lwd797
[src-02]: https://www.datadoghq.com/blog/engineering/2023-03-08-deep-dive-into-platform-level-impact/
[src-03]: https://github.com/zalando-incubator/kubernetes-on-aws/blob/dev/docs/postmortems/jan-2019-dns-outage.md
[src-04]: https://github.com/zalando-incubator/kubernetes-on-aws/blob/dev/docs/postmortems/jun-2019-kubelet-qps.md
[src-05]: https://grafana.com/blog/how-a-production-outage-was-caused-using-kubernetes-pod-priorities
[src-06]: https://gitlab.com/gitlab-com/gl-infra/production/-/issues/4940
[src-07]: https://www.influxdata.com/blog/deleting-production-steps-how-fix-it
[src-08]: https://altinity.com/blog/when-a-gke-auto-upgrade-broke-kube-proxy-what-happened-and-how-we-responded
[src-09]: https://oswalt.dev/2018/12/december-4-nre-labs-outage-post-mortem/
[src-10]: https://community.monzo.com/t/resolved-current-account-payments-may-fail-major-outage-27-10-2017/26296/95
[c0207-zalando]: ../02-networking/07-service-data-path.md#reading-the-table-not-filling-it
[raft]: https://www.usenix.org/conference/atc14/technical-sessions/presentation/ongaro
[paxos]: https://www.microsoft.com/en-us/research/publication/paxos-made-simple/
[etcd-raft]: https://pkg.go.dev/go.etcd.io/raft/v3
[bbolt]: https://github.com/etcd-io/bbolt
[tla]: https://lamport.azurewebsites.net/tla/tla.html
[tla-book]: https://lamport.azurewebsites.net/tla/book.html
[jepsen]: https://jepsen.io/analyses
[kube-rs]: https://kube.rs/
[kleppmann]: https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html
[c19.05-fault-1-a-typo-in-the]: ../19-running-kubernetes-yourself/05-control-plane-failure-drills.md#fault-1-a-typo-in-the-api-server-manifest
[c19.05-fault-2a-the-scheduler]: ../19-running-kubernetes-yourself/05-control-plane-failure-drills.md#fault-2a-the-schedulers-manifest-moved-out
[c19.05-fault-3-etcd-out-of-sp]: ../19-running-kubernetes-yourself/05-control-plane-failure-drills.md#fault-3-etcd-out-of-space
[c08.03-the-deliberate-step-st]: ../08-day-2-operations/03-troubleshooting-playbook.md#the-deliberate-step-stop-the-kubelet
[c08.03-runbook-step-4-start-t]: ../08-day-2-operations/03-troubleshooting-playbook.md#runbook-step-4-start-the-kubelet-again
[c19.03-failedcreatepodsandbox]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md#failedcreatepodsandbox-from-a-broken-cni-file-steps-15-and-15b
[c19.03-exec-format-error-the]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md#exec-format-error-the-wrong-architecture-step-13
[c19.03-reading-a-digests-arch]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md#reading-a-digests-architecture-and-the-fix-steps-13b-to-13d
[c19.05-fault-4-a-client-certi]: ../19-running-kubernetes-yourself/05-control-plane-failure-drills.md#fault-4-a-client-certificate-that-expires
[c15.09-8e-the-certificate-for]: ../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md#8e-the-certificate-form
[c19.01-step-8-ephemeral-stora]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md#step-8-ephemeral-storage
[c19.02-reading-the-throttling]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md#reading-the-throttling-counters-the-way-0606-does-step-5b
[c19.02-a-default-i-would-use]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md#a-default-i-would-use-and-when-it-flips
[c19.01-step-7-three-ways-to-d]: ../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md#step-7-three-ways-to-die
[c08.03-7-oomkilled-diagnosed]: ../08-day-2-operations/03-troubleshooting-playbook.md#7-oomkilled-diagnosed-not-induced
[c02.03-6d-a-forward-loop-deli]: ../02-networking/03-dns-and-discovery.md#6d-a-forward-loop-deliberate-caught-by-the-loop-plugin
[c02.03-resolvconf-search-doma]: ../02-networking/03-dns-and-discovery.md#resolvconf-search-domains-and-the-ndots5-trap
[c08.03-diagram-b-per-symptom]: ../08-day-2-operations/03-troubleshooting-playbook.md#diagram-b-per-symptom-quick-table-ascii
[c02.02-endpoints-vs-endpoints]: ../02-networking/02-services.md#endpoints-vs-endpointslices-why-slices
[c01.08-quick-reference]: ../01-core-workloads/08-deployment-strategies.md#quick-reference
[c08.03-6-induced-failure-c-re]: ../08-day-2-operations/03-troubleshooting-playbook.md#6-induced-failure-c-readiness-fails-and-the-endpoints-tell-the-rest
[c01.02-probe-handlers-and-eve]: ../01-core-workloads/02-health-and-lifecycle.md#probe-handlers-and-every-parameter
[c02.06-4-the-dns-gotcha-demon]: ../02-networking/06-network-policies.md#4-the-dns-gotcha-demonstrated
[c02.06-why-a-default-deny-egr]: ../02-networking/06-network-policies.md#why-a-default-deny-egress-breaks-dns-and-the-fix
[c03.06-12-pending-claims-no-c]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md#12-pending-claims-no-class-wrong-topology-no-consumer
[c03.06-a-claims-class-cannot]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md#a-claims-class-cannot-be-changed
[c03.06-reading-a-stuck-claim]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md#reading-a-stuck-claim-a-triage-table
[c03.04-how-it-works-under-the]: ../03-config-and-storage/04-persistent-storage.md#how-it-works-under-the-hood
[c08.05-12-an-unavailable-apis]: ../08-day-2-operations/05-operators-and-crds.md#12-an-unavailable-apiservice-holds-namespace-deletion
[c08.05-11-a-finalizer-whose-c]: ../08-day-2-operations/05-operators-and-crds.md#11-a-finalizer-whose-controller-is-gone
[c11.02-4-install-it-on-a-clus]: ../11-advanced-production-patterns/02-operator-development.md#4-install-it-on-a-cluster-reconcile-self-heal-finalize
[c11.01-lab-break-the-webhook]: ../11-advanced-production-patterns/01-admission-webhooks.md#lab-break-the-webhook-on-purpose
[c05.07-when-the-engine-is-dow]: ../05-security/07-admission-control-and-policy-as-code.md#when-the-engine-is-down-break-glass
[c06.04-0-prerequisites-self-b]: ../06-production-readiness/04-autoscaling.md#0-prerequisites-self-bootstrapping
[c06.01-1-metrics-server-the-r]: ../06-production-readiness/01-observability-metrics.md#1-metrics-server-the-resource-metrics-plane
[c06.08-step-11-sample-limit-a]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md#step-11-sample_limit-as-the-hard-stop
[c06.08-step-10-a-relabel-drop]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md#step-10-a-relabel-drop-while-the-app-is-fixed
[c06.05-3-notice-a-refused-pat]: ../06-production-readiness/05-reliability-and-disruptions.md#3-notice-a-refused-patch
[c19.04-when-a-drain-will-not]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md#planned-maintenance-the-eviction-api-a-drain-and-a-reboot
[c06.05-7-the-negative-control]: ../06-production-readiness/05-reliability-and-disruptions.md#7-the-negative-control-then-four-fixes-one-at-a-time
[c01.02-lifecycle-hooks]: ../01-core-workloads/02-health-and-lifecycle.md#lifecycle-hooks
[c02.08-step-5-deliberate-one]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md#step-5-deliberate-one-channel-against-a-clusterip
[c02.08-step-8-maxconnectionag]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md#step-8-maxconnectionage-and-goaway
[c08.03-s8]: ../08-day-2-operations/03-troubleshooting-playbook.md#8-verify-the-cluster-is-back-to-known-good-the-discipline-check
[adr-template]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/docs/adr/_template.md
[dp-lab]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md#the-program
[dp-proof]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md#the-proof
[dp-evidence]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/full-guide/examples/security-lab/evidence/20-02.txt
[dp-buyers]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md#two-buyers-one-copy
[dp-deadlock]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md#two-orders-two-books-a-deadlock
[dp-contract]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md#the-contract-what-each-status-tells-a-caller
[dp-schema]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5a-to-5l-online-schema-migrations-on-a-live-table-run
[c20.05-step-2]: ../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md#two-clients-two-different-answers-step-2
[c02.08-step-16]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md#step-16-deliberate-three-retries
[c06.03-timing-curl]: ../06-production-readiness/03-tracing.md#timing-curl
[c20.03-step-13]: ../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md#step-13-one-slow-statement-and-a-pool-of-8
[c20.03-step-4]: ../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md#step-4-find-the-costly-statement-by-total-time
[c19.02-psi]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md#pressure-stall-information-files-node-and-kubelet-steps-6b-6c-and-8
[c20.03-step-11]: ../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md#step-11-case-4-dead-rows-behind-an-old-transaction
[c02.08-step-20e]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md#step-20e-deliberate-retries-at-three-layers
[c20.04-step-6]: ../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md#steps-6-and-7-from-server-tls-to-client-certificates
[c20.04-step-9]: ../20-services-behind-the-platform/04-a-streaming-service-with-grpc-and-client-certificates.md#step-9-renew-certificates-without-a-restart
[c11.12-part-1]: ../11-advanced-production-patterns/12-pki-and-workload-identity.md#part-1-an-offline-root-an-intermediate-with-constraints-and-a-crl
[c20.01-step-3b]: ../20-services-behind-the-platform/01-a-go-service-that-survives-production.md#step-3b-a-goroutine-that-can-never-be-woken
[c06.06-hedge]: ../06-production-readiness/06-capacity-and-cost.md#tail-amplification-and-hedged-requests
[c15.07-5f]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5f-an-alter-table-queues-behind-a-reader-and-writers-behind-it
[c15.07-5h]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5h-expand-dual-write-then-a-backfill-in-batches
[c15.07-5j]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5j-migrations-as-a-job-before-the-rollout
[c15.07-5d]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5d-and-5e-concurrently-and-what-it-cannot-do
[c20.03-step-6]: ../20-services-behind-the-platform/03-postgresql-for-the-person-who-writes-the-queries.md#step-6-case-2-a-filter-and-a-sort
