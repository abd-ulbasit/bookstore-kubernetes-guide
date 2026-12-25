# The Bookstore Guide: Kubernetes from Zero to Production

Learn Kubernetes by building, shipping, securing and running one small online
bookstore, from your first container to a platform in three regions. You need
a command line, Git and Docker, no Kubernetes knowledge and no cloud account.

<div class="start-here" markdown>

[Start with chapter 1: Why Kubernetes](00-foundations/01-why-kubernetes.md)

</div>

## Or choose a goal

<a id="how-to-use-this-guide"></a>Each goal is an ordered list of chapters.

<div class="grid cards goals" markdown>

-   **[Get a first app running](appendix/E-learning-paths.md#path-1)**

    Deploy an app, reach it from outside, keep its data, and find out why it
    breaks.

    <!-- size:first-app -->14 chapters, about 20 hours<!-- /size -->

-   **[Run it safely in production](appendix/E-learning-paths.md#path-2)**

    The full course, Parts 00 to 09: secure, observe, scale, deliver and
    recover the app.

    <!-- size:production -->72 chapters, about 100 hours<!-- /size -->

-   **[Build and run a platform](appendix/E-learning-paths.md#path-3)**

    For engineers who run clusters for other teams: policy, delivery, day-2
    work, nodes and GPUs. Assumes Parts 00 to 03. Its last fifteen chapters
    also need six earlier chapters of Part 12.

    <!-- size:platform -->64 chapters, about 95 hours<!-- /size -->

-   **[Serve ML and LLM workloads](appendix/G-mastery-path.md#s9-the-gpu-inference-platform)**

    From GPUs and queues to an LLM service with its own scaling, routing and
    budget. No GPU needed. Before it, read the first <!-- size:before-models -->86 chapters<!-- /size -->
    of the [mastery path](appendix/G-mastery-path.md), its stages S0 to S8.

    <!-- size:models -->28 chapters, about 50 hours<!-- /size -->

-   **[Practise fixing broken clusters](appendix/G-mastery-path.md#s4-the-node-broken-on-purpose)**

    Learn how [nodes](appendix/G-mastery-path.md#s4-the-node-broken-on-purpose)
    and the [control plane](appendix/G-mastery-path.md#s5-the-control-plane-broken-on-purpose)
    fail, then repair clusters against the clock. Before it, read the first <!-- size:before-repair -->34 chapters<!-- /size -->
    of the [mastery path](appendix/G-mastery-path.md), its stages S0 to S3.

    <!-- size:repair -->11 chapters, about 15 hours<!-- /size -->, then [<!-- size:scenarios -->14 of the 46 broken clusters, about 4 hours<!-- /size -->](appendix/G-mastery-path.md#the-troubleshooting-gauntlet)

</div>

The hours add up the times that the chapters give. Reading every line and
running every lab takes longer: the full course in production is then <!-- size:upper-production -->about 465 hours<!-- /size -->.
[The longer figure for each goal](how-to-use.md#how-the-hours-are-counted).

## What you can do after each Part

<a id="table-of-contents"></a>All <!-- size:guide -->199 chapters<!-- /size --> are in
the [table of contents](contents.md).

### Basics

- <a id="part-00-foundations"></a>**[00 Foundations](contents.md#part-00-foundations)**:
  say what a container, a node and the control plane do, and run a cluster
  on your machine.
- <a id="part-01-core-workloads"></a>**[01 Core workloads](contents.md#part-01-core-workloads)**:
  run an app with health checks and resource limits, and roll out a new
  version.
- <a id="part-02-networking"></a>**[02 Networking](contents.md#part-02-networking)**:
  connect services, open them to users, and block the traffic that should
  not flow.
- <a id="part-03-config-and-storage"></a>**[03 Config and storage](contents.md#part-03-config-and-storage)**:
  keep settings, passwords and data outside the image, and recover from
  storage failures.
- <a id="part-04-scheduling"></a>**[04 Scheduling](contents.md#part-04-scheduling)**:
  decide which node a Pod runs on, and what happens when there is no room.

### Production

- <a id="part-05-security"></a>**[05 Security](contents.md#part-05-security)**:
  attack a weak cluster, then close each hole with access rights, Pod
  hardening, signed images and policy.
- <a id="part-06-production-readiness"></a>**[06 Production readiness](contents.md#part-06-production-readiness)**:
  watch an app through metrics, logs and traces, scale it, and alert on its
  service level.
- <a id="part-07-delivery"></a>**[07 Delivery](contents.md#part-07-delivery)**:
  package an app with Helm or Kustomize and deploy it from Git with Argo CD
  or Flux.
- <a id="part-08-day-2-operations"></a>**[08 Day-2 operations](contents.md#part-08-day-2-operations)**:
  upgrade a cluster, restore a backup, trace a failure to its cause, and
  share a cluster between teams.
- <a id="part-09-capstone"></a>**[09 Capstone](contents.md#part-09-capstone)**:
  stand the whole Bookstore up from nothing: delivered from Git, observed,
  scaled and hardened.
- <a id="part-15-day-to-day-production-operations"></a>**[15 Day-to-day production operations](contents.md#part-15-day-to-day-production-operations)**:
  take a change from pull request to production, roll it back, and handle an
  incident.
- <a id="part-18-devsecops-in-practice"></a>**[18 DevSecOps in practice](contents.md#part-18-devsecops-in-practice)**:
  decide which finding to fix first, defend the pipeline itself, and write
  and test detections.

### Platform

- <a id="part-11-advanced-production-patterns"></a>**[11 Advanced production patterns](contents.md#part-11-advanced-production-patterns)**:
  write webhooks and operators, run a service mesh and several clusters, and
  break things on purpose.
- <a id="part-13-grand-capstone-bookstore-platform-v2"></a>**[13 Grand capstone: Bookstore Platform v2](contents.md#part-13-grand-capstone-bookstore-platform-v2)**:
  design a platform for many tenants in three regions, with sign-in,
  payments, search and a cost per tenant.
- <a id="part-19-running-kubernetes-yourself"></a>**[19 Running Kubernetes yourself](contents.md#part-19-running-kubernetes-yourself)**:
  work below the API: the kubelet, etcd, control-plane failures and kubeadm
  upgrades.
- <a id="part-20-services-behind-the-platform"></a>**[20 Services behind the platform](contents.md#part-20-services-behind-the-platform)**:
  write, query, speed up and review the Go services that the platform runs.

### Cloud

- <a id="part-10-cloud-managed-kubernetes"></a>**[10 Cloud and managed Kubernetes](contents.md#part-10-cloud-and-managed-kubernetes)**:
  set up a managed cluster with Terraform: identity, networking, storage and
  cost.
- <a id="part-14-eks-in-production-a-z"></a>**[14 EKS in production](contents.md#part-14-eks-in-production-a-z)**:
  plan an EKS estate: state, upgrades, cost limits, backups and a second
  region.
- <a id="parts-16-and-17-outlines"></a>**[16 GKE in production](contents.md#parts-16-and-17-outlines)**: an outline, with no chapters yet.

### ML and LLM

- <a id="part-12-kubernetes-for-machine-learning"></a>**[12 Kubernetes for machine learning](contents.md#part-12-kubernetes-for-machine-learning)**:
  share GPUs between teams, train and serve models, and plan, release and
  meter an LLM service.
- **[17 The ML platform on GKE](contents.md#parts-16-and-17-outlines)**: an outline, with no chapters yet.

## More about the guide

- <a id="how-chapters-are-structured"></a><a id="callout-legend"></a><a id="prerequisites"></a><a id="running-the-examples-locally"></a><a id="reading-this-guide-as-a-rendered-site"></a>**[How to use this guide](how-to-use.md)**: what a chapter holds, what you need on your machine, how to run the examples, and how to find things on the site.
- **[Start any lab, and check it](examples/labs/README.md)**: begin a lab in
  the middle of the guide with one command, and check its result with another.
  Many chapters of Parts 00 to 06, 08 and 09 have these commands so far.
- <a id="the-bookstore-application"></a><a id="target-architecture"></a><a id="how-the-app-evolves-the-narrative"></a><a id="example-app-manifests"></a>**[The Bookstore application](the-bookstore.md)**: the services, the architecture and how the app grows, and [its manifests](contents.md#example-app-and-manifests).
- <a id="what-this-guide-is"></a><a id="who-its-for"></a>**[About this guide](about.md)**: what it is, who it is for, and how to report a mistake.
- <a id="appendix"></a>**[The appendices](contents.md#appendix)**: a [kubectl cheatsheet](appendix/A-kubectl-cheatsheet.md), a [glossary](appendix/B-glossary.md), [learning paths](appendix/E-learning-paths.md) and the [mastery path](appendix/G-mastery-path.md) through every chapter.
