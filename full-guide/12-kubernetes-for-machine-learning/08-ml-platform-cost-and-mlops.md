# 08: ML platform, cost, and MLOps capstone

> The Part 12 capstone: the **MLOps maturity ladder** (L0 manual notebook ->
> L1 CI/CD for ML code -> L2 CI/CD for ML pipelines -> L3 continuous training
> + monitoring); the **full ML platform stack on Kubernetes** assembled from
> the pieces the guide built: compute ([ch.02](02-gpus-and-accelerators.md)
> GPUs + [ch.03](03-batch-and-gang-scheduling.md) Kueue + [Part 10
> ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md)
> Karpenter), data (PVCs from [Part 03](../03-config-and-storage/05-stateful-data-patterns.md) +
> object storage + cloud identity from [Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)),
> training ([ch.04](04-distributed-training.md) Training Operator + Ray),
> notebooks ([ch.05](05-notebooks-and-interactive.md) JupyterHub), serving
> ([ch.06](06-model-serving-and-inference.md) KServe), orchestration
> ([ch.07](07-ml-pipelines-and-workflows.md) Argo Workflows), tracking
> (MLflow / KFP metadata), registry (MLflow Registry / KFP Model Registry /
> OCI), monitoring (Prometheus from
> [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md));
> **cost & FinOps for ML** (GPU $/hr economics with on-demand vs spot vs
> MIG slice; **GPU sharing strategies as cost levers**: time-slicing /
> MPS / MIG, recapping [ch.02](02-gpus-and-accelerators.md);
> right-sizing training jobs with VPA; **spot for training, on-demand for
> inference**; the
> [`examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml)
> cross-ref; scale-to-zero for inference via KEDA + Knative recap;
> idle-singleuser-Jupyter culling from [ch.05](05-notebooks-and-interactive.md);
> **OpenCost / Kubecost** for per-tenant + per-pipeline-run unit
> economics: pinned Helm in their own ns); **Kubeflow-the-distribution
> vs the a-la-carte stack** the guide built piece by piece (Argo
> Workflows + KServe + MLflow + Karpenter + Kueue): a fair tradeoff;
> **the internal developer platform for ML** (Backstage scaffolder that
> is meant to create a new ML project namespace + Kueue queue + Argo WorkflowTemplate
> scaffold: cross-ref to [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md)
> and [`examples/bookstore/platform/`](../examples/bookstore/platform/));
> the **capstone exercise** end-to-end on kind (not run); an honest **"what we did
> not build"** list (DVC/LakeFS, Feast/Tecton, Alibi-Explain, FedML, mesh
> for inference, multi-cluster training), closing Part 12 and the through-
> line of the whole guide.

**Estimated time:** ~60 min read · half-day hands-on
**Prerequisites:** [Part 12 ch.02-07](02-gpus-and-accelerators.md): all Part 12 capabilities this capstone assembles · [Part 10 ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md): Karpenter + spot economics underneath ML cost · [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md): IDP shape the ML platform plugs into
**You'll know after this:** • place a team on the MLOps maturity ladder (L0 → L3) and name the next rung · • assemble the full ML stack (compute + data + train + notebook + serve + orchestrate + track + register + monitor) on K8s · • model GPU $/hr economics with on-demand vs spot vs MIG slice + sharing levers · • compare Kubeflow-the-distribution vs the a-la-carte stack this part built · • design a Backstage software-template for a new ML project (namespace + queue + WorkflowTemplate) · • cap GPU spend, job count and tracker access with the controls this chapter adds · • compute a cost per million tokens from sourced inputs, and say which input a script must refuse to guess · • read per-namespace GPU cost in OpenCost on a made-up GPU, and say which input it ignores

<!-- tags: ml, mlops, cost, finops, platform-engineering, gpu -->

## Why this exists

The seven prior chapters of Part 12 built the **parts** of an ML platform
on Kubernetes: a GPU/accelerator story, batch/queue/gang scheduling,
distributed training, notebooks, serving, and pipelines. Each one ships
with a working slice of the Bookstore recommendations thread.
Individually they are correct. Together, without a deliberate **platform
view**, they are seven CRDs and four namespaces a developer must wire
together every time they want to train a new model. That is exactly the
mistake [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md)
named for application teams: **N teams x same heavy lifting = N
inconsistent, partly-secure, partly-expensive results**.

This chapter is the **capstone** that productises Part 12 into one
platform shape and ties it to *every part the guide built*. It does
three jobs at once:

1. **It states the MLOps maturity ladder honestly.** Most teams are
   somewhere between L0 ("notebooks in a private repo, models trained
   on a laptop, deployed by SSHing into a VM") and L2 ("CI runs the
   training pipeline; the model lands in a registry; the inference
   service redeploys on a tag"). The ladder is not aspirational; it is
   a *diagnostic*. Each rung names what is automated and what is
   monitored; you climb when the failure pattern on this rung demands
   the *next* rung.
2. **It frames cost as a first-class concern, with concrete levers.** ML
   on Kubernetes is the **most expensive workload most clusters will
   ever run**: GPUs billed by the hour, idle notebooks left running, retrain
   jobs that nobody remembered to schedule, inference that should be
   scale-to-zero. Each lever has a chapter behind it; this one
   *assembles* them into a FinOps story and points at OpenCost/Kubecost
   for the visibility layer.
3. **It closes the loop honestly.** The Bookstore now has every
   chapter's slice. The capstone exercise puts them in one
   end-to-end sequence for kind (not run), and then names, with deliberate honesty,
   the **things this guide did not build** (data versioning, feature
   stores, explainability platforms, federated learning, ML-aware
   service mesh, multi-cluster training topologies). The point is not
   to ship everything; it is to be honest about what is in and what is
   out.

The references are **Rosso et al., _Production Kubernetes_, ch.13
"Capacity Planning"** for the cost framing, **Google Cloud's MLOps
maturity article** for the ladder, and the official **Argo Workflows /
KServe / MLflow** docs.

## Mental model

**An ML platform on Kubernetes = (compute + data + training + notebooks
+ serving + orchestration + tracking + registry + monitoring), each
piece a thin layer the guide already built, **glued by GitOps**, **with
explicit cost levers and a clear maturity ladder**.**

- **The MLOps maturity ladder is the diagnostic.** **L0**, *manual*:
  notebooks, hand-trained models, copy-pasted to prod. **L1**, *CI/CD for
  ML code*: the training script is in Git, CI builds an image
  ([Part 07 ch.03](../07-delivery/03-cicd-pipeline.md)), a training Job
  runs in a cluster, but humans still trigger the training and the
  promotion. **L2**, *CI/CD for ML pipelines*: training is one step in
  an Argo Workflow ([ch.07](07-ml-pipelines-and-workflows.md));
  registration is automated; promotion is a GitOps commit. **L3**,
  *continuous training + monitoring*: a `CronWorkflow` retrains on a
  schedule (or an Argo Events trigger on new data), evaluation gates the
  promotion, monitoring detects drift and feeds a *retrain* signal. The
  ladder is *cumulative*: L3 needs every rung beneath it.
- **The platform stack is layered: data -> compute -> training/
  notebooks/serving -> orchestration -> tracking/registry -> monitoring
  -> GitOps wiring everything.** Each layer is **one thin operator (or
  Deployment) the guide already taught**. The platform team's job is to
  install all of them with **consistent pinning, namespacing, PSA, and
  RBAC posture**, and to expose a *small set of namespace primitives*
  ("an ML team gets a `bookstore-ml`-shaped namespace with a Kueue
  queue, a Workflow SA, and a Kserve InferenceService template")
  through an internal developer platform ([Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md))
  so each team does not learn the whole stack.
- **Cost on Kubernetes-for-ML has *six concrete levers*.** (1)
  **Accelerator strategy**: time-slicing / MPS / MIG
  ([ch.02](02-gpus-and-accelerators.md)) decide how many workloads
  share one physical GPU. (2) **Spot for training**: training Jobs are
  bounded-time + checkpoint-restartable -> spot instances are the right
  fit, at the provider's spot discount. (3) **On-demand for inference**:
  a serving Pod
  evicted mid-request is a user-visible incident. (4) **Right-sizing
  training Pods** with VPA recommendations
  ([Part 06 ch.04](../06-production-readiness/04-autoscaling.md))
  catches the "we asked for 4 GPUs and used one" pattern. (5)
  **Scale-to-zero for inference** ([ch.06](06-model-serving-and-inference.md)
  with KServe+Knative, or KEDA with `minReplicaCount: 0`) is free
  money for spiky endpoints. (6) **Idle-singleuser-Jupyter culling**
  ([ch.05](05-notebooks-and-interactive.md)) prevents the most common
  ML cost line item: forgotten GPU notebooks, which bill for every hour they
  stay up. Visibility
  ties them together: **OpenCost** (open source; Kubecost is the commercial
  superset) attributes cost per namespace, per workload, per pipeline
  run (Argo Workflows annotations).
- **Build-vs-buy: Kubeflow-the-distribution vs the a-la-carte stack
  the guide built.** **Kubeflow** ships a batteries-included ML
  platform (Pipelines + Notebooks + Training Operator + KServe +
  Katib + Metadata + Dashboard) with one install. The a-la-carte
  stack (Argo Workflows + KServe + MLflow + Karpenter + Kueue +
  JupyterHub) ships each piece independently. **Trade-off**: Kubeflow
  is *less glue, more opinion, heavier operate burden, single
  vendor-distro upgrade story*; a-la-carte is *more glue, more
  flexibility, each piece on its own release cadence, more
  best-of-breed*. The honest rule: **adopt Kubeflow when you want one
  shipped platform and accept its choices; adopt the a-la-carte stack
  when you want per-component swap-out and you have a platform team
  that can integrate.** The guide deliberately taught a-la-carte
  because each piece composes back into the existing
  Kubernetes-as-the-platform thesis; Kubeflow is correctly the right
  answer for many teams.
- **The internal developer platform for ML is the same paved-road
  pattern as [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md),
  with ML knobs.** A Backstage scaffolder template "Create a new ML
  project" is meant to *produce* the standard ML-team artifacts: a
  PSA-`restricted` namespace, a Kueue `LocalQueue`, an Argo Workflows
  `WorkflowTemplate` scaffold (train/eval/register/promote, the
  [ch.07](07-ml-pipelines-and-workflows.md) shape), a KServe
  `InferenceService` scaffold, a per-team `ResourceQuota` ([Part 08
  ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)).
  The Backstage `Template` has the same shape as the existing one in
  [`examples/bookstore/platform/backstage-template.yaml`](../examples/bookstore/platform/backstage-template.yaml),
  and the guide does **not** modify that file. The ML template is a second
  file beside it, [`ml-project-template.yaml`](../examples/bookstore/ml/platform/ml-project-template.yaml).
  Its skeleton directory is not in the tree and no Backstage ran it (section
  5 says what that means).
- **GitOps wires everything.** [Part 07 ch.04](../07-delivery/04-gitops-argocd.md)'s
  Argo CD reconciles the cluster from Git. For ML that means: every
  ML CRD is a manifest in Git, including the `WorkflowTemplate`, the
  `InferenceService`, the `ClusterQueue`, the `Karpenter NodePool`,
  the `JupyterHub` Helm release. Promotion = a PR that bumps
  `storageUri` or `image`. Rollback = `git revert`. The platform team
  edits one Git repo; the cluster catches up. **There is no second
  control plane for ML**.

This **builds on**: [Part 06 ch.04](../06-production-readiness/04-autoscaling.md)
(HPA/VPA/KEDA for inference scale-to-zero), [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)
(general cost) deepened with ML specifics; [Part 07
ch.04](../07-delivery/04-gitops-argocd.md) + [05](../07-delivery/05-progressive-delivery.md)
(GitOps + progressive delivery); [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
(quotas / multi-tenancy applied per ML team); [Part 10
ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md)
(Karpenter spot pools for training); [Part 11
ch.10](../11-advanced-production-patterns/10-platform-engineering.md)
(IDP / Backstage / Crossplane: the *paved-road* pattern). It does
**not** re-teach any of them.

## Threats and controls

Only threats specific to shared spend and a shared model store appear here.
The Pod baseline comes from [the baseline](../01-core-workloads/01-pods.md#baseline),
the namespace labels from [Part 05 ch.02](../05-security/02-pod-security.md),
and the one registered exception, the GPU stack, from [ch.02](02-gpus-and-accelerators.md).

| Threat | Control taught here | Deeper |
|---|---|---|
| A loop, a retry storm or a stuck run holds GPUs for hours, or leaves a backlog of Jobs | A job count cap in the team namespace (section 2), `backoffLimit` and `activeDeadlineSeconds` on every GPU Job. The GPU ceiling is the quota from [ch.03](03-batch-and-gang-scheduling.md), set from the team's budget | [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md), [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) |
| Anyone who reaches the tracker can register, overwrite or promote a model | Tracker authentication on (`--app-name basic-auth`), an admin password from a Secret, ClusterIP only, and a default-deny ingress policy that admits only the `bookstore-ml` namespace | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md); mTLS in [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md) |
| The tracker's bundled database and object store ship with their own defaults | Neither is deployed. The backing database and the artifact bucket are external, and their URIs and keys live only in a Secret | [Part 03 ch.02](../03-config-and-storage/02-secrets.md) |
| Cost data shows spend and cluster shape to anyone who can reach OpenCost's API | ClusterIP only, the MCP server and UI off, and an exporter whose ClusterRole grants get, list and watch and nothing else | [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) |
| A price or a throughput typed from memory into a cost model | The cost script has no defaults and refuses a missing input. Its output repeats each input it was given, and the text beside it names each source (section 1a) | [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) |
| A scaffolder with cluster credentials can create anything its form asks for | The scaffolder holds no cluster credentials. It writes to Git and Argo CD applies. The team name is pattern-checked before any step runs | [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md), [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) |
| A run's lineage points at an image tag someone re-pushed | The model's SHA-256 is recorded with the run (ch.07). The images are named by tag in this tree, and recording their digests from the Pod's `imageID` is the production step | [Part 05 ch.03](../05-security/03-supply-chain.md) |

## Diagrams

### The full ML platform stack on Kubernetes: what the guide built, layer by layer (Mermaid)

```mermaid
flowchart TB
    subgraph G["Git (single source of truth) - Part 07 ch.04"]
      manifests["WorkflowTemplate / InferenceService /<br/>ClusterQueue / Karpenter NodePool /<br/>JupyterHub values / Helm releases"]
    end
    subgraph A["Argo CD (in-cluster, reconciles from Git)"]
      cd["Argo CD"]
    end
    subgraph C["Compute - Part 10 ch.06 + Part 12 ch.02-03"]
      karp["Karpenter NodePool<br/>(GPU spot for training)"]
      kueue["Kueue ClusterQueue / LocalQueue<br/>(quota, fair-share, gang admit)"]
      gpu["NVIDIA GPU Operator<br/>(device plugin, time-slicing/MPS/MIG)"]
    end
    subgraph D["Data - Part 03 + Part 10 ch.03/05"]
      pvc["PVCs"]
      obj["Object storage<br/>(s3 / gs / oci)"]
      iam["IRSA / Workload Identity"]
    end
    subgraph T["Training + Notebooks - Part 12 ch.04-05"]
      jhub["JupyterHub<br/>(PSA-restricted)"]
      kfop["Training Operator<br/>(PyTorchJob)"]
      ray["KubeRay (RayJob)"]
    end
    subgraph S["Serving - Part 12 ch.06"]
      ksrv["KServe InferenceService<br/>(canary / A-B / shadow)"]
      kn["Knative Serving<br/>(scale-to-zero)"]
    end
    subgraph O["Orchestration - Part 12 ch.07"]
      argo["Argo Workflows<br/>WorkflowTemplate + CronWorkflow"]
      events["Argo Events<br/>EventSource + Sensor"]
    end
    subgraph M["Tracking + Registry + Monitoring"]
      mlflow["MLflow Tracking + Registry<br/>(or KFP Model Registry)"]
      prom["Prometheus + Grafana<br/>Part 06 ch.01"]
      cost["OpenCost / Kubecost<br/>(per-ns, per-workflow)"]
    end

    manifests --> cd
    cd --> C
    cd --> T
    cd --> S
    cd --> O
    cd --> M

    karp --> kueue --> gpu
    D --> T
    T --> mlflow
    T --> S
    O --> T
    O --> mlflow
    O --> S
    S --> prom
    T --> prom
    prom --> cost
```

### MLOps maturity ladder L0 -> L3, with what each rung adds (ASCII)

```
 MLOps MATURITY LADDER
 ────────────────────────────────────────────────────────────────────────────
 L0  MANUAL                  Notebooks in private repos. Models trained on a
                              laptop. Deployed by SSH or "send the file". No
                              tests, no monitoring, no rollback path.
                              -- diagnostic: "what's the model in prod?" is
                                 answered by a person, not a system.

 L1  CI/CD for ML CODE       Training script is in Git. CI (Part 07 ch.03)
                              builds an image, pushes a digest, opens a PR.
                              A human kicks off a training Job. Promotion is
                              a manual kubectl apply or an InferenceService
                              storageUri edit.
                              -- diagnostic: "I can rebuild yesterday's image"
                                 yes; "I can rebuild yesterday's MODEL" no.

 L2  CI/CD for ML PIPELINES  The training/eval/register/promote loop is an
                              Argo WorkflowTemplate (Part 12 ch.07). CI opens
                              a PR that bumps a model URI; Argo CD applies;
                              KServe shifts traffic via canaryTrafficPercent.
                              Lineage = (dataset URI + image SHA + hparams)
                              recorded per run.
                              -- diagnostic: "promote a new model" is a PR,
                                 not a ticket.

 L3  CONTINUOUS TRAINING +   CronWorkflow retrains nightly OR Argo Events on
     MONITORING               new data triggers a retrain. Eval step gates
                              on offline metric AND a quality SLO from
                              monitoring (drift detection on prediction
                              distribution / feature staleness). Failed eval
                              => Workflow fails; no promotion. Monitoring
                              feeds back into the retrain trigger.
                              -- diagnostic: a quality regression auto-rolls-
                                 back via Argo CD revert + KServe revision.

 Where does the Bookstore sit?  At L2 with the recommender-workflow.yaml
 ────────────────────────────  + recommender-cronworkflow.yaml. L3 needs a
                                drift detector + a quality SLO + an Argo
                                Events trigger from monitoring -- left as
                                a forward-looking exercise (and one piece
                                of the honest "not built" list below).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** All
prereqs are the namespaces and images from earlier Part 12 chapters; this
chapter installs the *cost* and *tracking* slices and adds the spend caps,
then walks the
capstone exercise that composes every piece together.

### Lab header

**Lab tier:** A (kind). Sections 1a and 1b come from a script,
[`labs/12-08-cost.sh`][lab-script], and its recording is steps 13a to 13j of
[evidence/12-08.txt][lab-evidence]. It ran on the lab host, a 4-core laptop
with about 7 GiB of memory, with the local harness that mirrors the
repository's runner job. No cloud account was used. The script exited 0.

- Steps 0 to 5 of the same transcript are the dry-run path for sections 1 and
  2: no chart installed and no Pod started. Section 1b is the run that
  installs OpenCost.
- Steps 12 to 14e are section 3's tracker. They ran on a GitHub Actions
  runner (kind, linux/amd64) on 2026-12-23, on MLflow 3.18.2, through
  [`labs/12-08-mlflow-runner.sh`](../examples/security-lab/labs/12-08-mlflow-runner.sh),
  which builds the images, loads them into the cluster and runs
  [`labs/12-08-mlflow.sh`](../examples/security-lab/labs/12-08-mlflow.sh).
- Cluster: one kind node, Kubernetes v1.37.0, containerd 2.3.4, built from
  `cluster-restricted-default.yaml`. kubectl v1.37.2, Helm v3.22.1, Python
  3.14.4 and jq 1.8.1. Steps 0 to 5 ran with Helm v4.1.4 and steps 13a to 13j
  with Helm v3.22.1, so a reader who runs both parts with one Helm may see
  small differences, such as in `--wait`. The chart is `opencost/opencost` 2.5.33, which ships
  OpenCost 1.121.3. Prometheus is v3.16.0 and kube-state-metrics v2.21.0.
  Every image is pinned by digest in the script, and the chart by the SHA-256
  of its archive. The harness supplies the tools, and the script does not pin
  them.
- No GPU and no cloud account. The node advertises two `nvidia.com/gpu` that
  do not exist, and the DCGM exporter is a stub with fixed, made-up values.
  Nothing in 1b measures a card.
- The lab's namespaces are `p12-08-prom`, `p12-08-opencost`,
  `p12-08-team-a` and `p12-08-team-b`, all `restricted`. The OpenCost
  manifests of section 1 are applied with `opencost` and `prometheus-system`
  replaced by the first two names.
- A recorded exception, as in [12.16](16-sharing-a-gpu-fleet.md): the
  Prometheus and kube-state-metrics manifests stay in the script, which holds
  them with the baseline and a default-deny policy. The GPU Pod, the second
  values file and the scrape job the lab adds are shown below. The stub
  exporter is a file in the tree, linked in 1b.
- Cost: nothing. The footprint, measured before cleanup, is in 1b. It is the
  footprint on a 7 GiB host that another lab may have shared during the run,
  so it is a size and not a limit.

What did not work on the way. On the lab host the first run did not roll
Prometheus out within 240 seconds and the queries after it printed nothing;
the cause was not established, and the script now waits 420 seconds. On a
runner, asking OpenCost three minutes after its start returned a window that
ended before it began (`minutes -0.2116` for each team), so the script waits
360 seconds. The recording is a later run on the lab host. Earlier runs are
not in the transcript, so nothing from them is quoted.

### 1. Cost visibility: OpenCost, installed with hardened values

The visibility layer goes first. Without it, every later cost lever is
guesswork. **OpenCost** is an open-source cost-allocation project, and
**Kubecost** is a commercial product built on the same model. This chapter
installs OpenCost.

The chart is pinned to `2.5.33`, which ships OpenCost `1.121.3`. Both were
read from the chart repository with `helm show chart`, and the exporter
image's digest was checked against the registry. The chart's defaults also
run a UI and an MCP server this chapter does not need, so the values turn
both off. The chart's own NetworkPolicy allows egress only to Prometheus,
which would cut the exporter off from the API server it reads. The values
turn that policy off, and the namespace gets the policy below instead.

The exporter runs as UID 1001, the UID its image declares, with a read-only
root filesystem and `/tmp` on an emptyDir. It reads the API, so its
ServiceAccount token stays mounted. The chart creates that ServiceAccount for
OpenCost alone, and it is the one place this chapter turns the token on.

Save the namespace as `opencost-namespace.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: opencost
  labels:
    app.kubernetes.io/part-of: platform-cost
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

Save the policies as `opencost-netpol.yaml`. The default-deny policy comes
first, as in [02.06](../02-networking/06-network-policies.md). The second admits
Prometheus to the metrics port and lets the exporter reach the API server
and Prometheus. The API address is a placeholder that the apply step fills
in from the cluster's `kubernetes` endpoint:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: opencost
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: opencost-api-and-prometheus
  namespace: opencost
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: opencost
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: prometheus-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 9003
  egress:
    # DNS, so the exporter can resolve the Prometheus Service name.
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - ipBlock:
            cidr: 192.0.2.10/32   # replaced with the API server address at apply time
      ports:
        - protocol: TCP
          port: 6443
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: prometheus-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 9090
```

Save the values as `opencost-values.yaml`. Each key is a hardening setting,
and the comments say which default it replaces:

```yaml
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1001
  runAsGroup: 1001
  seccompProfile:
    type: RuntimeDefault
extraVolumes:
  - name: tmp
    emptyDir: {}
networkPolicies:
  enabled: false        # the chart's policy would block the API server
opencost:
  mcp:
    enabled: false      # default on; this chapter does not use it
  updateCaTrust:
    enabled: false      # default off; it would run a root container
  ui:
    enabled: false      # default on; the API on 9003 is all this chapter uses
  exporter:
    extraVolumeMounts:
      - name: tmp
        mountPath: /tmp
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
```

```sh
kubectl apply -f opencost-namespace.yaml
APISERVER_IP=$(kubectl get endpoints kubernetes -n default \
  -o jsonpath='{.subsets[0].addresses[0].ip}')
sed "s#192.0.2.10/32#${APISERVER_IP}/32#" opencost-netpol.yaml \
  | kubectl apply -f -
helm repo add opencost https://opencost.github.io/opencost-helm-chart
helm install opencost opencost/opencost --version 2.5.33 \
  -n opencost -f opencost-values.yaml --wait
```

Before the install, the lab rendered the chart with these values and sent the
result to the server as a dry run. The server accepted all five objects under
`restricted`, and the exporter's image is pinned by the digest the registry
returned:

```sh
helm template opencost opencost/opencost --version 2.5.33 \
  -n opencost -f opencost-values.yaml | kubectl apply --dry-run=server -f -
```

<!-- gate: output -->
```
serviceaccount/opencost created (server dry run)
clusterrole.rbac.authorization.k8s.io/opencost created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/opencost created (server dry run)
service/opencost created (server dry run)
deployment.apps/opencost created (server dry run)
```

<!-- gate: output -->
```
image: ghcr.io/opencost/opencost:1.121.3@sha256:4cdd173253e5abba048dfe2cfa968707a5b59d774157d5356940d0d923a6c281
```

The allocation numbers come from Prometheus, which the values point at as
`prometheus-server` in `prometheus-system`. This chapter does not install a
production one. Section 1b installs a small one for the lab's made-up GPU.

```sh
# OpenCost reads kube-state-metrics + cAdvisor + node prices to compute
# allocation per namespace / workload / label. Browse:
kubectl port-forward -n opencost svc/opencost 9003:9003 &
# http://localhost:9003/allocation?aggregate=namespace
```

> **Tag ML pipeline runs for per-pipeline cost attribution.** Argo
> Workflows lets you set Pod labels via `WorkflowTemplate.metadata.labels`
> + `podMetadata.labels`. Add `ml.bookstore/workflow={{workflow.name}}`
> and OpenCost will attribute the run's compute (including any GPU
> minutes) to that label. The result: "the nightly retrain costs $X.YY
> per run" as a query, not a guess.

The six concrete levers, mapped to manifests already in the guide:

| Lever | Where it lives | What it saves |
|---|---|---|
| **Accelerator sharing**: time-slice / MPS / **MIG** | [ch.02](02-gpus-and-accelerators.md) GPU Operator config | 1 GPU serves many small jobs/models; MIG = isolated slices on A100/H100 |
| **Spot for training** | [Part 10 ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) + [`../examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml) (GPU NodePool tagged spot) | The provider's spot discount; safe because training jobs checkpoint and a `podFailurePolicy` keeps an eviction from using up `backoffLimit` (see *How it works*) |
| **On-demand for inference** | A second NodePool, non-spot, taint-/tolerated by `InferenceService` Pods | predictability >> price for user-facing requests |
| **Right-size training Pods** | `VerticalPodAutoscaler` in `recommendation` mode on training Pods ([Part 06 ch.04](../06-production-readiness/04-autoscaling.md)) | catches "asked for 4 GPUs, used 1" + "asked for 32Gi, peaked at 8Gi" |
| **Scale-to-zero for inference** | KServe + Knative ([ch.06](06-model-serving-and-inference.md)) or KEDA `minReplicaCount: 0` | spiky endpoints cost zero when idle |
| **Idle-Jupyter culling** | z2jh `cull.timeout` ([ch.05](05-notebooks-and-interactive.md)) | a forgotten GPU notebook is a single line item bigger than every CI runner combined |

> **GPU $/hr honesty.** Concrete numbers age fast; the shape does not.
> On any cloud right now: **spot** is a deep discount on **on-demand**;
> **MIG slices** (1g/2g/3g/7g of an A100/H100) cost a *fraction* of the
> whole GPU; **time-sliced** sharing is *free* but adds latency
> contention. The cost-aware design is **MIG for inference of small
> models**, **spot whole-GPU for training**, **on-demand whole-GPU for
> latency-critical inference**. Specific prices: read your cloud's
> page on the day; do not bake numbers into a guide.

#### 1a. Cost per million tokens, from inputs you can cite

An hourly GPU price says what the server costs. It does not say what a request
costs. Two more numbers get you there: how many tokens the server produces per
second at full load, and what share of that capacity the traffic uses. The
formula is arithmetic, not a source:

```text
cost per million tokens =
    (price per GPU-hour x GPUs) / (tokens per second x utilisation x 3600)
    x 1,000,000
```

The note above says not to bake prices into a guide, so the script takes every
input as an argument. It has no defaults and exits with an error when one is
missing or cannot be right, because a price or a throughput typed from memory
looks as plausible as a sourced one. Its output repeats each input, so a
reader can see what went in. Save it as `cost_per_mtok.py`:

```python
#!/usr/bin/env python3
"""Cost per million output tokens from a GPU price, a throughput and a utilisation."""
import argparse, sys

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--label", required=True, help="what is being priced")
p.add_argument("--usd-per-gpu-hour", type=float, required=True, help="price of one GPU for one hour")
p.add_argument("--gpus", type=int, required=True, help="GPUs the model server holds")
p.add_argument("--tokens-per-second", type=float, required=True, help="output tokens per second at full load")
p.add_argument("--utilisation", type=float, required=True, help="share of that throughput the traffic uses, above 0 and at most 1")
a = p.parse_args()
if not 0 < a.utilisation <= 1:
    sys.exit("utilisation must be above 0 and at most 1")
if a.tokens_per_second <= 0 or a.gpus < 1 or a.usd_per_gpu_hour < 0:
    sys.exit("tokens per second must be above 0, GPUs at least 1 and the price not negative")
usd_per_hour = a.usd_per_gpu_hour * a.gpus
tokens_per_hour = a.tokens_per_second * a.utilisation * 3600
print(f"{a.label}: {a.usd_per_gpu_hour} USD x {a.gpus} GPU = {usd_per_hour:.2f} USD/h; "
      f"{a.tokens_per_second:,.2f} tok/s x {a.utilisation:g} = {tokens_per_hour:,.0f} tok/h; "
      f"{usd_per_hour / tokens_per_hour * 1e6:.4f} USD per million tokens")
```

The lab read its inputs on 2026-12-15 and the script prints them as comments
above its results:

- **Price.** 4.79 USD per GPU-hour, the on-demand price in the 2x tab of the
  Lambda pricing page for H100 SXM 80 GB (<https://lambda.com/pricing>). The
  page shows no effective date, so read it as a dated reading. The 1x tab
  lists 4.89, so the one-GPU rows below are about 2 percent under that
  instance's price.
- **Throughput, 8B model.** 14,991.62 output tokens per second for Llama 3.1
  8B in FP8 on one H100 (tensor parallel size 1), with 1000 input and 1000
  output tokens. It comes from the NVIDIA TensorRT-LLM performance overview
  (<https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html>).
- **Throughput, 70B model.** 4,181.06 output tokens per second for Llama 3.3
  70B in FP8 on two H100s (tensor parallel size 2), the same lengths, the
  same page. The page names the metric Total Output Throughput, and the
  figure is read here as the total across both GPUs.

Utilisation is in none of those sources. It is a what-if input, and nothing
here claims a measured value for it. Set `GPU_PRICE=4.79` and run both models
at four utilisation levels:

```sh
for u in 1 0.5 0.25 0.1; do
  python3 -I cost_per_mtok.py --label "8B FP8, 1 GPU, utilisation $u" --usd-per-gpu-hour "$GPU_PRICE" --gpus 1 --tokens-per-second 14991.62 --utilisation "$u"
done
for u in 1 0.5 0.25 0.1; do
  python3 -I cost_per_mtok.py --label "70B FP8, 2 GPU, utilisation $u" --usd-per-gpu-hour "$GPU_PRICE" --gpus 2 --tokens-per-second 4181.06 --utilisation "$u"
done
```

`-I` runs Python in isolated mode, so the script does not import a module that
happens to sit in the directory you run it from. The first loop printed this:

<!-- gate: output -->
```
8B FP8, 1 GPU, utilisation 1: 4.79 USD x 1 GPU = 4.79 USD/h; 14,991.62 tok/s x 1 = 53,969,832 tok/h; 0.0888 USD per million tokens
8B FP8, 1 GPU, utilisation 0.5: 4.79 USD x 1 GPU = 4.79 USD/h; 14,991.62 tok/s x 0.5 = 26,984,916 tok/h; 0.1775 USD per million tokens
8B FP8, 1 GPU, utilisation 0.25: 4.79 USD x 1 GPU = 4.79 USD/h; 14,991.62 tok/s x 0.25 = 13,492,458 tok/h; 0.3550 USD per million tokens
8B FP8, 1 GPU, utilisation 0.1: 4.79 USD x 1 GPU = 4.79 USD/h; 14,991.62 tok/s x 0.1 = 5,396,983 tok/h; 0.8875 USD per million tokens
```

The second loop printed this:

<!-- gate: output -->
```
70B FP8, 2 GPU, utilisation 1: 4.79 USD x 2 GPU = 9.58 USD/h; 4,181.06 tok/s x 1 = 15,051,816 tok/h; 0.6365 USD per million tokens
70B FP8, 2 GPU, utilisation 0.5: 4.79 USD x 2 GPU = 9.58 USD/h; 4,181.06 tok/s x 0.5 = 7,525,908 tok/h; 1.2729 USD per million tokens
70B FP8, 2 GPU, utilisation 0.25: 4.79 USD x 2 GPU = 9.58 USD/h; 4,181.06 tok/s x 0.25 = 3,762,954 tok/h; 2.5459 USD per million tokens
70B FP8, 2 GPU, utilisation 0.1: 4.79 USD x 2 GPU = 9.58 USD/h; 4,181.06 tok/s x 0.1 = 1,505,182 tok/h; 6.3647 USD per million tokens
```

Two things in the tables are worth reading slowly.

- The price is the same in every row, yet the 8B model's cost moves by a
  factor of ten. At full load it is 0.0888 USD per million tokens, and at 10
  percent utilisation it is 0.8875 USD. An idle card costs what a busy one
  does, so the cost per token is mostly a question of how busy the card is.
- The 70B model costs 0.6365 USD per million tokens at full load, about seven
  times the 8B model's 0.0888. It holds two GPUs, so the hourly cost doubles,
  and it produces about 28 percent as many tokens per second. The model's
  size decides the cost more than the price per hour does.

What the tables do not say:

- The throughputs are maximum-load numbers. The NVIDIA page measures with a
  client that sends requests at an infinite rate, so each is an upper bound
  for that model on that setup. Traffic below that load produces fewer tokens
  per second, which is what the utilisation input stands in for.
- The figures are per output token for one request shape, 1000 input and 1000
  output tokens. Prefill time for the 1000 input tokens is already inside the
  tokens-per-second figure, so do not add an input cost on top. A prompt that
  is longer or shorter relative to the output gives a different tokens per
  second, so read the table row for your shape or measure your own.
- Nothing sets a latency target. A cheap token that arrives after the user has
  left is not a saving.
- Both models are FP8 weights, so both rows are already the quantised case.
  The tables do not show what quantising saved.
- The NVIDIA page was last updated on 15 September 2025, from the
  TensorRT-LLM 1.1.0rc5 docs build, and the page says its tables were collected
  for the v0.21 benchmarks. The price page has no date. These are dated
  references. No throughput from this guide's own engine is used. To replace
  NVIDIA's reference throughput with your own, read the measured output tokens
  per second from `vllm:generation_tokens_total`, as
  [12.13](13-operating-an-inference-engine.md#the-metrics-an-operator-reads)
  does for its engine.

When the cost per million tokens is too high, there are three levers, and each
one is a row of the tables, so you can test it with the same script before you
buy anything:

- **Share the GPU.** More traffic on the same card raises utilisation. Moving
  from 10 percent to 50 percent takes the 8B model from 0.8875 to 0.1775 USD.
  The sharing options are in [ch.02](02-gpus-and-accelerators.md).
- **Use a smaller or a quantised model.** At full load the 8B row costs about
  a seventh of the 70B row, and it holds one GPU instead of two. Check that
  the smaller model is good enough before you read the saving.
- **Buy a different SKU.** A new SKU brings a new price and a new throughput,
  and the script needs both for the same model. A lower price alone moves only
  the top of the formula.

OpenCost 1.121.0 has its own version of this. It added
`llm_cost_per_million_tokens` and `llm_total_hourly_cost`, which it derives
from the token counters of a vLLM engine (the
[release post](https://www.cncf.io/blog/2026/08/05/opencost-1-121-0/) and the
[inference cost note](https://opencost.io/blog/opencost-llmd-inference-cost/)).
Its metric is a blended cost per million tokens, with separate input and
output cost labels and a basis label that says whether the cost comes from
usage or from allocation. It is not the same quantity as this script's
figure, which is per output token for one request shape. This lab ran no
engine, so those two metrics are cited, not run (see *Cited, not run*).
[13.10](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md)
has the per-tenant view with one $/GPU-hour line. This part adds the per-token
view.

The last check in the lab is a deliberate action: leave out one input. The
script has to refuse, not guess:

```sh
python3 -I cost_per_mtok.py --label "no throughput" --usd-per-gpu-hour "$GPU_PRICE" --gpus 1 --utilisation 0.5; echo "exit code: $?"
```

<!-- gate: output -->
```
usage: cost_per_mtok.py [-h] --label LABEL --usd-per-gpu-hour USD_PER_GPU_HOUR
                        --gpus GPUS --tokens-per-second TOKENS_PER_SECOND
                        --utilisation UTILISATION
cost_per_mtok.py: error: the following arguments are required: --tokens-per-second
exit code: 2
```

It printed no cost. A number that cannot be traced should not reach a
dashboard.

#### 1b. OpenCost on a made-up GPU: per-namespace GPU cost

Section 1 installed OpenCost on a cluster with no GPU, so it had no GPU to
charge for. This part gives the lab's kind node a GPU that does not exist,
puts two teams on it, and reads what OpenCost charges each of them. Every
number below belongs to the stand-in, not to a card. The lab is
[`12-08-cost.sh`][lab-script]. Run it from `full-guide/`, against a kind
cluster you can throw away (it refuses any other context):

```sh
bash examples/security-lab/labs/12-08-cost.sh
```

The variables in the commands below (`NODE`, `PROM`, `OC`, `TA`, `TB`) are set
by the script. The Prometheus and kube-state-metrics manifests are script-only,
as the lab header says. The lab's Prometheus does not verify the kubelet
certificate, which is self-signed on kind. Everything else the lab applies is
shown here.

**The node gets a GPU it does not have.** The lab labels the node and patches
two fields of its status, so that the scheduler sees the extended resource
`nvidia.com/gpu`. Kubernetes documents the mechanism in the task
[Advertise extended resources for a Node](https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/):
the patch goes to the `status` subresource, `/` in the resource name is
written `~1`, and the value must be an integer. No device plugin runs and
nothing runs on a GPU. The scheduler counts the integer, and that is enough
here.

```sh
kubectl label node "$NODE" nvidia.com/gpu.present=true
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1gpu","value":"2"}]' | head -1
kubectl get node "$NODE" -o jsonpath='capacity {.status.capacity.nvidia\.com/gpu}, allocatable {.status.allocatable.nvidia\.com/gpu}{"\n"}'
```

<!-- gate: output -->
```
node/lab-12-08-cost-control-plane labeled
node/lab-12-08-cost-control-plane patched
capacity 2, allocatable 2
```

The script removes both at the end, in step 13j.

**Two teams hold one GPU each.** The script creates four namespaces, each
labelled `restricted`, and one Pod per team. This is `gpu-a`, in
`p12-08-team-a`. It carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline) and requests one GPU. An
extended resource needs a limit equal to its request. The image is
`python:3.12-slim`, pinned by digest, and it only sleeps. `gpu-b` is the same
Pod named `gpu-b` in `p12-08-team-b`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: gpu-a
  namespace: p12-08-team-a
  labels:
    app.kubernetes.io/name: gpu-a
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: server
      # python:3.12-slim
      image: python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
      command: ["python", "-B", "-c", "import time; time.sleep(86400)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
          nvidia.com/gpu: "1"
        limits:
          memory: 32Mi
          nvidia.com/gpu: "1"
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The script writes the Pod in YAML flow style from one shell function, with
the same fields. It creates the namespaces and the two Pods:

```sh
for ns in "$PROM" "$OC" "$TA" "$TB"; do
  kubectl create namespace "$ns" && kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
done
kubectl apply -f gpu-pods.yaml
kubectl wait pod/gpu-a -n "$TA" --for=condition=Ready --timeout=120s
kubectl wait pod/gpu-b -n "$TB" --for=condition=Ready --timeout=120s
```

<!-- gate: output -->
```
namespace/p12-08-prom created
namespace/p12-08-opencost created
namespace/p12-08-team-a created
namespace/p12-08-team-b created
pod/gpu-a created
pod/gpu-b created
pod/gpu-a condition met
pod/gpu-b condition met
```

The next step is a deliberate action. A third Pod, `gpu-b2`, asks team B for a
second GPU. The node advertises two and both are taken, so it has to wait:

```sh
kubectl apply -f gpu-b2.yaml
sleep 8
kubectl get pod gpu-b2 -n "$TB" -o jsonpath='{.status.phase}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | sed 's/^\(.\{0,200\}\).*/\1/'
```

<!-- gate: output -->
```
pod/gpu-b2 created
Pending: 0/1 nodes are available: 1 Insufficient nvidia.com/gpu. preemption: 0/1 nodes are available: 1 No preemption victims found for incoming pod.
```

**A stub exporter and Prometheus.** The DCGM exporter is the stub from
[12.12](12-gpu-fleet-operations.md), kept in the tree as
[`dcgm-exporter-stub.yaml`](../examples/bookstore/ml/gpu-health/dcgm-exporter-stub.yaml)
and applied unchanged. Its values are fixed and made up, it exports no series
that names a Pod, and it has no `DCGM_FI_PROF_GR_ENGINE_ACTIVE`. That decides
what OpenCost can show, and the end of this part comes back to it. Its
NetworkPolicy admits ingress only from Pods in its own namespace that carry
`app.kubernetes.io/component=metrics-scraper`, so the lab's Prometheus carries
that label. Prometheus and kube-state-metrics run under default-deny with
explicit allows, as in
[06.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md),
which explains how such a stack works. This part needs two things from it:
the stub's scrape job, and the per-Pod request metric that kube-state-metrics
exports. The helper `pq` sends a PromQL query to the lab's Prometheus through a
port-forward and prints what a jq filter selects (the lab's version also has a
default filter). Three queries show the stack is up:

```sh
kubectl -n "$PROM" port-forward svc/prometheus-server 19091:80 &
pq() { curl -sS --get http://127.0.0.1:19091/api/v1/query --data-urlencode "query=$1" | jq -r "$2"; }
pq 'count by (job) (up == 1)' '.data.result[] | "\(.metric.job) up: \(.value[1])"' | sort
pq 'DCGM_FI_DEV_GPU_UTIL_RATIO' '.data.result[] | "gpu \(.metric.gpu) on \(.metric.hostname): \(.value[1])"'
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu"}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1]) \(.metric.resource) on node \"\(.metric.node // "none")\""' | sort
```

<!-- gate: output -->
```
cadvisor up: 1
dcgm-exporter up: 1
kube-state-metrics up: 1
gpu 0 on lab-12-08-cost-control-plane: 0.92
gpu 1 on lab-12-08-cost-control-plane: 0.35
p12-08-team-a/gpu-a requests 1 nvidia_com_gpu on node "lab-12-08-cost-control-plane"
p12-08-team-b/gpu-b2 requests 1 nvidia_com_gpu on node "none"
p12-08-team-b/gpu-b requests 1 nvidia_com_gpu on node "lab-12-08-cost-control-plane"
```

The two `DCGM_FI_DEV_GPU_UTIL_RATIO` values are the stub's, not a GPU's. The
Pending Pod's request is exported with no node, which the lab's filter prints
as `none`.

**OpenCost, with the GPU price.** The install repeats section 1's chart and
values and adds a second values file. It points OpenCost at the lab's
Prometheus and turns on custom pricing, with the GPU at the 4.79 USD of
section 1a. CPU and RAM keep OpenCost's on-prem defaults
([on-prem pricing](https://opencost.io/docs/configuration/on-prem)). The
policies are section 1's, with the two names replaced. Save the second file as
`opencost-lab-values.yaml`:

```yaml
opencost:
  prometheus:
    internal:
      serviceName: prometheus-server
      namespaceName: p12-08-prom
      port: 80
  customPricing:
    enabled: true
    provider: custom
    costModel:
      description: p12-08 lab, GPU price from the Lambda page, CPU and RAM from the OpenCost on-prem defaults
      CPU: 0.031611
      spotCPU: 0.006655
      RAM: 0.004237
      spotRAM: 0.000892
      GPU: 4.79
      storage: 0.00005479452
```

The lab pulls the chart, checks the SHA-256 of the archive against the digest
in the chart repository's index, and installs from the file. The install
command differs from section 1's by the second `-f`, and the namespace is
`$OC`, which holds `p12-08-opencost` in the lab:

```sh
helm pull opencost/opencost --version 2.5.33
echo 'b5f9599dd8952fd0421632a035a3e2d8f01ea9583140043760eaeeaabe5f610f  opencost-2.5.33.tgz' | sha256sum -c - || { echo 'checksum mismatch, nothing was installed' >&2; exit 1; }
kubectl apply -f opencost-netpol.yaml
helm install opencost ./opencost-2.5.33.tgz -n "$OC" -f opencost-values.yaml -f opencost-lab-values.yaml --wait --timeout 5m | grep -E '^(NAME|STATUS|REVISION):'
kubectl rollout status deployment/opencost -n "$OC" --timeout=300s
kubectl get deployment opencost -n "$OC" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

<!-- gate: output -->
```
opencost-2.5.33.tgz: OK
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/opencost-api-and-prometheus created
NAME: opencost
STATUS: deployed
REVISION: 1
Waiting for deployment "opencost" rollout to finish: 0 of 1 updated replicas are available...
deployment "opencost" successfully rolled out
ghcr.io/opencost/opencost:1.121.3@sha256:4cdd173253e5abba048dfe2cfa968707a5b59d774157d5356940d0d923a6c281
```

**The allocation.** OpenCost answers for a window of time and needs minutes
of samples first, so the script waits 360 seconds. It then asks for the
last 30 minutes, grouped by namespace, through a port-forward to the API on
9003, and prints the GPU fields of each team next to the metrics it was built
from:

```sh
kubectl -n "$OC" port-forward svc/opencost 19003:9003 &
OCQ='http://127.0.0.1:19003/allocation?window=30m&aggregate=namespace&accumulate=true'
pq 'node_gpu_count' '.data.result[] | "node_gpu_count \(.value[1])"'
pq 'node_gpu_hourly_cost' '.data.result[] | "node_gpu_hourly_cost \(.value[1])"'
pq 'kube_pod_container_resource_requests{resource="nvidia_com_gpu", node!=""}' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) requests \(.value[1])"' | sort
curl -sS "$OCQ" | jq -r '.data[0] | to_entries[] | select(.key | startswith("p12-08-team")) | .key as $ns | .value | "\($ns): gpuCount \(.gpuCount), minutes \(.minutes), gpuHours \(.gpuHours), gpuCost \(.gpuCost), gpuCost / gpuHours \(.gpuCost / .gpuHours | . * 100 | round / 100), usage \(.gpuAllocation.gpuUsageAverage), efficiency \(.gpuEfficiency)"' | sort
```

<!-- gate: output -->
```
node_gpu_count 2
node_gpu_hourly_cost 4.79
p12-08-team-a/gpu-a requests 1
p12-08-team-b/gpu-b requests 1
p12-08-team-a: gpuCount 1, minutes 3.90357, gpuHours 0.06506, gpuCost 0.31164, gpuCost / gpuHours 4.79, usage null, efficiency 0
p12-08-team-b: gpuCount 1, minutes 3.90357, gpuHours 0.06506, gpuCost 0.31164, gpuCost / gpuHours 4.79, usage null, efficiency 0
```

Read it in three parts.

- **Cost follows the request, not the use.** Each team has one GPU, one count
  and the same cost. Dividing `gpuCost` by `gpuHours` gives 4.79, the price
  that was set. In the v1.121.3 code the GPU hours of an allocation are the
  request times the hours it covers, and the code comment calls that the full
  reserved GPU allocation (`pkg/costmodel/allocation_helpers.go`, lines 927 to
  929). The cost is those hours times the node's GPU price (line 1929). The
  file is at
  <https://github.com/opencost/opencost/blob/v1.121.3/pkg/costmodel/allocation_helpers.go>.
  The request side reads `kube_pod_container_resource_requests` for
  `nvidia_com_gpu`, in `modules/prometheus-source/pkg/prom/metricsquerier.go`
  of the same tag.
- **A Pending Pod is not charged.** Team B asked for two GPUs and holds one.
  Only `gpu-b` appears in the last `requests` line, and team B is charged for
  one GPU. The query that OpenCost uses keeps only series that have a node,
  and the Pending Pod has none.
- **The usage fields are empty.** `usage null` and `efficiency 0` come from
  the input, not from a fault. The next part says why.

The times show when OpenCost starts to count:

```sh
kubectl get pod gpu-a -n "$TA" -o jsonpath='gpu-a started {.status.startTime}{"\n"}'
curl -sS "$OCQ" | jq -r '.data[0]["p12-08-team-a"] | "OpenCost counts gpu-a from \(.start) to \(.end)"'
pq 'min_over_time(timestamp(node_gpu_hourly_cost)[1h:15s])' '"first node_gpu_hourly_cost sample at \(.data.result[0].value[1] | tonumber | todate)"'
```

<!-- gate: output -->
```
gpu-a started 2026-12-15T19:31:12Z
OpenCost counts gpu-a from 2026-12-15T19:35:00Z to 2026-12-15T19:38:54Z
first node_gpu_hourly_cost sample at 2026-12-15T19:32:47Z
```

The Pod had run for about seven and a half minutes, and OpenCost counted
about 4 of them (the `minutes 3.90357` above). Counting began at the five-minute
mark after OpenCost's first node-cost sample. The same thing happened in the
four recordings that printed the first sample, but the lab did not establish
why.
So the safe reading is narrow: OpenCost counts a Pod for the time it has all
its inputs for, and it makes no promise about when that starts.

**Usage is empty because the stub carries no Pod.** OpenCost reads usage from
a series named `DCGM_FI_PROF_GR_ENGINE_ACTIVE` that has `namespace`, `pod` and
`container` labels (`DecodeGPUsUsageAvgResult` in `core/pkg/source/decoders.go`
at the same tag). The OpenCost code also notes that without the DCGM
exporter's usage metrics the GPU efficiency is always zero
(`core/pkg/opencost/allocation.go`, the comment above `GPUEfficiency`). The
stub has neither the metric nor the labels, so usage is null and efficiency is
0. The cost is still charged, because it needs only the request.

To see the fields fill in, the lab then adds a second scrape job, as a
stand-in for what a real exporter does itself. It renames the stub's
utilisation series and attaches a Pod to each GPU, GPU 0 to `gpu-a` and GPU 1
to `gpu-b`. The mapping is the lab's. It is not a real exporter's output, and
the values are still the stub's. The end of the lab's `prometheus.yml` shows
it, and the script reloads Prometheus after it:

```sh
tail -12 prometheus.yml
kubectl create configmap prometheus-config -n "$PROM" --from-file=prometheus.yml --dry-run=client -o yaml | kubectl apply -f -
for i in $(seq 1 30); do kubectl exec -n "$PROM" deploy/prometheus-server -- grep -q dcgm-exporter-mapped /etc/prometheus/prometheus.yml 2>/dev/null && break; sleep 5; done
kubectl exec -n "$PROM" deploy/prometheus-server -- kill -HUP 1
```

<!-- gate: output -->
```
  - job_name: dcgm-exporter
    static_configs: [{targets: ['dcgm-exporter:9400']}]
  - job_name: dcgm-exporter-mapped
    static_configs: [{targets: ['dcgm-exporter:9400']}]
    metric_relabel_configs:
      - {source_labels: [__name__], regex: DCGM_FI_DEV_GPU_UTIL_RATIO, action: keep}
      - {source_labels: [__name__], regex: DCGM_FI_DEV_GPU_UTIL_RATIO, target_label: __name__, replacement: DCGM_FI_PROF_GR_ENGINE_ACTIVE}
      - {source_labels: [gpu], regex: "0", target_label: namespace, replacement: p12-08-team-a}
      - {source_labels: [gpu], regex: "0", target_label: pod, replacement: gpu-a}
      - {source_labels: [gpu], regex: "1", target_label: namespace, replacement: p12-08-team-b}
      - {source_labels: [gpu], regex: "1", target_label: pod, replacement: gpu-b}
      - {target_label: container, replacement: server}
configmap/prometheus-config configured
```

After the script waits 150 seconds, the series has its labels and OpenCost
fills in the usage fields:

```sh
pq 'DCGM_FI_PROF_GR_ENGINE_ACTIVE' '.data.result[] | "\(.metric.namespace)/\(.metric.pod) \(.metric.container): \(.value[1])"' | sort
curl -sS "$OCQ" | jq -r '.data[0] | to_entries[] | select(.key | startswith("p12-08-team")) | .key as $ns | .value | "\($ns): minutes \(.minutes), gpuHours \(.gpuHours), gpuCost \(.gpuCost), usage \(.gpuAllocation.gpuUsageAverage), request \(.gpuAllocation.gpuRequestAverage), efficiency \(.gpuEfficiency)"' | sort
```

<!-- gate: output -->
```
p12-08-team-a/gpu-a server: 0.92
p12-08-team-b/gpu-b server: 0.35
p12-08-team-a: minutes 5, gpuHours 0.08333, gpuCost 0.39917, usage 0.92, request 1, efficiency 0.92
p12-08-team-b: minutes 5, gpuHours 0.08333, gpuCost 0.39917, usage 0.35, request 1, efficiency 0.35
```

The efficiency values, 0.92 and 0.35, are the stub's made-up numbers, so they
show that the wiring works and nothing about a workload. The cost lines show
the same point as before: both teams are charged the same for one GPU each,
so the GPU that is 35 percent busy costs as much as the one that is 92
percent busy. That gap is what a per-namespace report is for. It tells the
team that holds the idle GPU. A real dcgm-exporter adds the three labels
itself, with its Kubernetes pod mapping. This lab did not run that path (see
*Cited, not run*).

One more thing a reader on a current exporter must know. dcgm-exporter 4.9.0
renamed the profiling series to `DCGM_FI_PROF_GR_ENGINE_UTIL_RATIO`. Its 4.8.4
default counters file has `DCGM_FI_PROF_GR_ENGINE_ACTIVE`, and the file of
4.9.0 and of 4.10.0 has only the new name. OpenCost v1.121.3 and v1.121.5 still
query the old one. So on a current exporter next to those versions, the usage
fields stay empty and efficiency stays 0, with every label right. The
device-info query reads `DCGM_FI_DEV_DEC_UTIL`, which 4.9.0 renamed to
`DCGM_FI_DEV_DEC_UTIL_RATIO`, so the GPU model and device details can be
empty too (not run). One way out
is a relabel rule that renames the series, like the lab's. Another is a custom
counters file. The 4.9.0 notes say a field's new name and its old aliases
select the same field, but not which series name the exporter then prints, so
that one is unchecked. No exporter-side fix was run here. The lab's rename
acts on a stub (see *Cited, not run*).

**The footprint.** Before cleanup, the script measures what the stack uses.
The four namespaces held 138 MiB of Pod working set together (49, 81, 4 and
4), and the node's container used 795 MiB, on a host with 7 GiB. The last two
lines are the memory pressure of that host. The `avg` values are the share of
the last 10, 60 and 300 seconds in which tasks stalled on memory, and `total`
is the stall time in microseconds since the host booted, so it says nothing
about this run:

```sh
pq 'sum by (namespace) (container_memory_working_set_bytes{namespace=~"p12-08-.*", container!=""}) / 1048576' '.data.result[] | "\(.metric.namespace) \(.value[1] | tonumber | floor) MiB"' | sort
docker stats --no-stream --format '{{.Name}} cpu {{.CPUPerc}} memory {{.MemUsage}}' "$(kubectl config current-context | sed 's/^kind-//')-control-plane"
cat /proc/pressure/memory
```

<!-- gate: output -->
```
p12-08-opencost 49 MiB
p12-08-prom 81 MiB
p12-08-team-a 4 MiB
p12-08-team-b 4 MiB
lab-12-08-cost-control-plane cpu 20.19% memory 795.2MiB / 7.134GiB
some avg10=0.00 avg60=0.00 avg300=0.11 total=1495095797
full avg10=0.00 avg60=0.00 avg300=0.07 total=1041944001
```

That is a size for the stack on a 7 GiB host. It is not a sizing rule for a
host that already runs other work. Step 13j then deletes the release, the four
namespaces, the two ClusterRoles and their bindings, and the node patch.

#### 1c. Buying the capacity

The price in 1a depends on how the capacity is bought. None of these was run.
[12.16](16-sharing-a-gpu-fleet.md#where-the-gpus-come-from) has the sources in
a table and says where Kueue fits.

- **Reserved capacity** gets "our lowest prices" on request at Lambda
  (<https://lambda.com/pricing>). EC2 Capacity Blocks for ML reserve GPU
  instances for a future date, with a start up to 8 weeks ahead, and a block
  cannot be cancelled
  ([EC2 guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html);
  the [12.16](16-sharing-a-gpu-fleet.md#where-the-gpus-come-from) table has the
  row). It changes the price per GPU-hour.
- **Flex-start** on GKE gives a discount of up to 53 percent for work that can
  wait ([GKE concept](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dws)).
  It changes the price per GPU-hour.
- **Spot** Compute Engine VMs cost up to 91 percent less and can be preempted
  at any time ([GPU pricing](https://cloud.google.com/compute/gpus-pricing)).
  It changes the price too, and adds an eviction risk that no table here
  shows. [How it works under the hood](#how-it-works-under-the-hood) has the
  retry rule.
- **SkyPilot** is one interface over Kubernetes clusters, Slurm clusters,
  clouds and on-prem machines, and a service's replicas can span regions,
  clouds, clusters and pricing models, on-demand and spot
  ([overview](https://docs.skypilot.ai/en/latest/overview.html)). It changes
  where the price comes from, not the formula of 1a.

### 2. Cap the spend: a job count, a run deadline and retries

The GPU ceiling from [ch.03](03-batch-and-gang-scheduling.md) bounds how many
GPUs a namespace may hold at once. It does not bound two other things: how
many runs a loop leaves queued, and how long one run may hold its GPUs. A job
count cap bounds the first. The run caps below bound the second.

The count cap is a ResourceQuota on Job objects. Queued and running Jobs both
count against it, so a suspended Job takes a place in it. Save as
`ml-job-cap.yaml`:

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: ml-job-cap
  namespace: bookstore-ml
spec:
  hard:
    count/jobs.batch: "2"   # small on purpose, so the cap shows on kind
```

The probe is one complete Job. It is suspended, so no Pod starts and no GPU
is claimed on a node. It carries the baseline, with the UID the guide's own
training image declares (65532) and the ServiceAccount that
[ch.04](04-distributed-training.md) creates for training. Save as
`cap-probe.yaml`:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: cap-probe
  namespace: bookstore-ml
spec:
  suspend: true         # no Pod starts; Kueue suspends queued Jobs the same way
  backoffLimit: 1
  activeDeadlineSeconds: 21600
  template:
    spec:
      serviceAccountName: recommender-train
      automountServiceAccountToken: false
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: train
          image: bookstore/recommender-train:dev   # built by ch.04
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 500m
              memory: 1Gi
              nvidia.com/gpu: "1"
            limits:
              memory: 1Gi
              nvidia.com/gpu: "1"
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Apply the quota, then two probes. The third probe is over the cap, so the
server refuses it. That refusal is a deliberate action, and the dry run stores
nothing:

```sh
kubectl apply -f ml-job-cap.yaml
kubectl apply -f cap-probe.yaml
sed 's/name: cap-probe$/name: cap-probe-2/' cap-probe.yaml | kubectl apply -f -
# Deliberate denial: a third Job over the cap, sent as a server dry run.
sed 's/name: cap-probe$/name: cap-probe-3/' cap-probe.yaml > cap-probe-3.yaml
kubectl apply --dry-run=server -f cap-probe-3.yaml
```

<!-- gate: output -->
```
job.batch/cap-probe created
# ...
job.batch/cap-probe-2 created
# ...
Error from server (Forbidden): error when creating "cap-probe-3.yaml": jobs.batch "cap-probe-3" is forbidden: exceeded quota: ml-job-cap, requested: count/jobs.batch=1, used: count/jobs.batch=2, limited: count/jobs.batch=2
```

The quota now reads two of two, so the cap, not the node, refused the third:

```sh
kubectl get resourcequota ml-job-cap -n bookstore-ml
```

<!-- gate: output -->
```
NAME         REQUEST                 LIMIT   AGE
ml-job-cap   count/jobs.batch: 2/2           1s
```

The two run caps go on every GPU Job, including the one from ch.04. Both are
fields under `spec`:

- `backoffLimit` is the number of retries before the Job is marked failed.
  Each retry asks for GPUs again, so a retry storm multiplies the bill. Keep
  it low. On spot capacity an eviction uses a retry too, unless a
  `podFailurePolicy` ignores it. An ignored eviction is not counted, so the
  deadline below is then the only bound on those retries (see [How it works
  under the hood](#how-it-works-under-the-hood)).
- `activeDeadlineSeconds` is a wall-clock limit that starts when the Job runs.
  When it passes, the Job's Pods are stopped and the Job fails. The value above
  is an example of six hours, not a recommendation. Set it from the longest run
  the budget allows.

```yaml
# Fields to add under spec: of the GPU Job in ch.04. A fragment, so no kind:
spec:
  backoffLimit: 1
  activeDeadlineSeconds: 21600
```

These caps bound the backlog and the run length. The GPU ceiling bounds the
GPUs, and the OpenCost query in section 1 shows spend per namespace, which is
how you check that the ceiling was set from the budget and not from a guess.

### 3. The tracking and registry: MLflow with authentication

The register step in [ch.07](07-ml-pipelines-and-workflows.md) writes a
ConfigMap. That is enough to run the pipeline on kind. It is not a shared
registry, and a shared registry is where the threat sits: whoever can write to
it can promote a model. So this section is about who can write.

The chart is not the install. Bitnami's MLflow chart (5.1.17, app 3.3.2) names
the image `docker.io/bitnami/mlflow:3.3.2-debian-12-r0`, and that tag does not
resolve on the registry as of this run, so the chart cannot start as shipped.
Its default Service type is `LoadBalancer`, and its defaults deploy a
PostgreSQL and a MinIO, which this guide does not run. This section builds the
tracker's own image instead, from the MLflow release on PyPI.

The first version of this section built on the upstream `ghcr.io/mlflow/mlflow`
image at 3.3.2 and added three packages. The CI image scan of that build
reported 83 alerts, 8 of them critical, in the Python packages the image
carried (pillow 11.3.0, urllib3 2.5.0, pyasn1 0.6.1, starlette 0.47.3, sqlparse
0.5.3, setuptools 65.5.1 and pip 23.0.1, besides MLflow 3.3.2 itself, on Python
3.10). A guide that teaches image scanning should not ship an image like that,
so the image in
[`examples/bookstore/ml/tracking/`](../examples/bookstore/ml/tracking/Dockerfile)
is built another way:

- It starts from `python:3.14-slim`, pinned by digest, and installs MLflow
  3.18.2 into a virtual environment in a builder stage. 3.18.2 was the newest
  3.18 patch on 2026-12-23
  ([release history](https://pypi.org/project/mlflow/#history); 3.19.0 was two
  days old). It stays on Python 3.14. MLflow 3.18.2 allows
  [pyarrow 26](https://pypi.org/pypi/mlflow/3.18.2/json), which has wheels for
  3.15, so pyarrow no longer rules 3.15 out, but the image was not built on it.
- [`requirements.txt`](../examples/bookstore/ml/tracking/requirements.txt) pins
  all 96 packages: the three direct choices (`mlflow[auth]`, `psycopg2-binary`
  for the external PostgreSQL store and `boto3` for an `s3://` artifact store)
  and everything they pull in. The list was resolved on 2026-12-23 and every
  pin is a wheel, so the build needs no compiler.
- The runtime stage copies the virtual environment in and removes pip, because
  nothing in a running tracker installs a package and pip's vendored libraries
  only add findings. The image has no setuptools and no wheel package either.
  It runs as UID 65532, and the Deployment sets the same UID itself.

Scan the image you build, because the answer changes from day to day. Step
14a of the lab scanned this one with `trivy image` v0.76.1:

<!-- gate: output -->
```text
python 3.14.11
96 packages
mlflow 3.18.2
mlflow-skinny 3.18.2
mlflow-tracing 3.18.2
pyarrow 26.0.1
pillow 13.0.0
uvicorn 0.58.0
# ...
trivy 0.76.1
database updated 2026-12-22
     53 os-pkgs HIGH
OS HIGH: 53 findings, 21 packages, 16 advisories, 0 with a fixed version, status affected fix_deferred
7 of those packages are marked Essential
```

There is nothing at `CRITICAL` and nothing in the Python packages at `HIGH`.
All 53 `HIGH` findings are in 21 Debian packages of the base image, for 16
advisories, and none has a fixed version: Debian lists them as affected or as
fix deferred, so there is no newer package to install. On 2026-10-31 the same
check found 44, in 17 packages, and the guide's training and serving images,
built on `python:3.12-slim`, reported the same 44.
These findings are not accepted. The repository's CI image scan keeps them in
its run artifact and leaves them out of the Security tab, because no version
fixes them. They are not listed in `.trivyignore.yaml`: that file records
accepted findings from the file scan, the CI image scan does not read it, and
an entry that matches no file finding fails the registry check.
Rebuild on a newer base when Debian ships fixes, and scan again.

The image has one finding below `HIGH` that the repository does accept:
[CVE-2026-137940](https://osv.dev/vulnerability/GHSA-rr9w-vmjp-9cg9) in
`pillow` 13.0.0, which had no fixed release on 2026-12-23.
[18.04](../18-devsecops-practice/04-vulnerability-management-at-scale.md)
records the audit of the requirements file before and after this MLflow
version.

A tracker that already runs 3.17.2 on an external database needs one more step.
The
[3.18.0 release notes](https://github.com/mlflow/mlflow/releases/tag/v3.18.0)
say to back up the SQL store, stop the servers and other writers, run
`mlflow db upgrade <database-url>` with the new version, and only then start
it. The lab started with empty stores and ran no upgrade.

```sh
docker build -t bookstore/mlflow-auth:dev examples/bookstore/ml/tracking
kind load docker-image bookstore/mlflow-auth:dev --name bookstore   # lab cluster only
```

Basic authentication is built into MLflow and turns on with
`--app-name basic-auth`. The server refuses to start unless two things are set,
and the chapter sets both:

- `MLFLOW_FLASK_SERVER_SECRET_KEY`, the key that signs the server's session
  state. It comes from the Secret.
- `admin_password` in the `basic_auth.ini` file. The `basic_auth.ini` that the
  3.18.2 release ships says the admin user is created from that setting or from
  the `MLFLOW_AUTH_ADMIN_PASSWORD` variable, and that the server will not start
  with neither. This chapter uses the file, which the Secret mounts, so the
  password stays out of the Pod's environment. MLflow 3.3.2 read only the file.
  The lab did not try the variable.

**Three settings differ from a 3.3.2 deployment.** A wrong one shows up as a
refused request or a dead Pod, and not as a warning at build time, so run the
lab's checks again whenever you move MLflow.

- **No server option.** `mlflow server` starts uvicorn unless a server option is
  given. In 3.3.2 the basic-auth app was a Flask app, uvicorn called it as ASGI
  and every request returned `500`, so the chapter passed `--gunicorn-opts`
  ([mlflow/mlflow#17324](https://github.com/mlflow/mlflow/issues/17324) has the
  cause and that workaround). On 3.18.2 the lab served the same app under the
  default uvicorn and got `401` without a login and `200` with one, with no
  server option (step 12). The old option now stops the server when it comes
  with `--allowed-hosts`. Without that argument it still starts gunicorn, with a
  `FutureWarning`, and the Service name is then refused with `403` (step 14c,
  at a 4 GiB limit). So the manifest drops it.
- **`--allowed-hosts`.** 3.18.2 checks the `Host` header of every request except
  `/health` and `/version`, and answers `403 Invalid Host header` before it
  looks at the login. The default list is localhost and the private address
  ranges, and a Service name is neither. Without the argument, every search
  request the lab sent got that `403`, with a login or without one (step 14b).
  The manifest names the Service in the two forms a Pod would use. The check
  protects against DNS rebinding and is not access control: the NetworkPolicy
  and the login are.
- **Server jobs off.** 3.18.2 also starts a job runner beside the workers unless
  `MLFLOW_SERVER_ENABLE_JOB_EXECUTION` is `false`. With the runner on and two
  workers, the Pod was `OOMKilled` at a 1 GiB limit. The tracker here serves run
  logging and the registry, which need no jobs, so the manifest turns them off
  and keeps a 1 GiB limit.

The lab ran each case on the shipped Deployment with one thing changed. One
case changed two: gunicorn without `--allowed-hosts` had a 4 GiB memory limit,
because at 1 GiB the request command was killed with exit code 137 in two of
three earlier runs, and those runs did not record why. The requests went from
inside the tracker's own Pod with the Service name as the
`Host` header, so they did not cross the default-deny NetworkPolicy of the
check namespace. With the arguments as shipped:

<!-- gate: output -->
```text
search, Service Host, no login: HTTP 401
search, Service Host, admin login: HTTP 200
search, other Host, admin login: HTTP 403
/health, other Host: HTTP 200
/version, other Host: HTTP 401
```

`/version` with another `Host` got `401`: it passed the `Host` check and was
stopped by the missing login. Without `--allowed-hosts`:

<!-- gate: output -->
```text
search, Service Host, no login: HTTP 403
search, Service Host, admin login: HTTP 403
search, other Host, admin login: HTTP 403
```

With `--gunicorn-opts` next to `--allowed-hosts`, the container exited and was
restarted, and its log said why (step 14c):

<!-- gate: output -->
```text
restarts 2, last termination: Error, waiting: 
Error: Security middleware parameters (--allowed-hosts, 
--cors-allowed-origins, --disable-security-middleware) are only supported 
with the default uvicorn server. They cannot be used with --gunicorn-opts or 
--waitress-opts. To use security features, run without specifying a server 
option (uses uvicorn by default) or explicitly use --uvicorn-opts.
```

The job runner, after two idle minutes (step 14d). The working set is the
container's memory use less its inactive file cache:

<!-- gate: output -->
```text
jobs on, 4 GiB limit: working set 2393 MiB; restarts 0, last termination: , waiting: 
jobs off, 1 GiB limit: working set 672 MiB; restarts 0, last termination: , waiting: 
# ...
jobs on, 1 GiB limit: restarts 4, last termination: OOMKilled, waiting: 
```

The config's default permission is `READ` for every user, so the config sets
`NO_PERMISSIONS`. Its `database_uri` defaults to SQLite in the working
directory, which a read-only root filesystem does not allow, so the config
points it at an external database. The `basic_auth.ini` file and the basic HTTP
auth page in the MLflow repository are the sources for these keys.

The manifests are in
[`examples/bookstore/ml/tracking/mlflow.yaml`](../examples/bookstore/ml/tracking/mlflow.yaml).
They run the tracker as a restricted Pod with no token, a read-only root
filesystem and all capabilities dropped. Ingress is denied by default and
allowed only from the `bookstore-ml` namespace, selected by its name. The
`part-of` label is not used for this, because other namespaces in the guide
carry the same label. Egress is denied by default too, and the policy allows
DNS, then PostgreSQL on 5432 and HTTPS on 443 to any address. Those two port
rules are open until they are narrowed to the database and bucket addresses
with `ipBlock` rules, which is a production step.

The Secret holds three values, none of them in Git: the config file, the
tracking store URI, and the Flask key. The admin password is generated into the
config file and never printed. Apply the manifest first, since it creates the
namespace, and then the Secret:

```sh
kubectl apply -f examples/bookstore/ml/tracking/mlflow.yaml
umask 077
printf '[mlflow]\ndefault_permission = NO_PERMISSIONS\ndatabase_uri = %s\nadmin_username = admin\nadmin_password = %s\n' \
  "$AUTH_DB_URI" "$(openssl rand -base64 24)" > basic_auth.ini
printf '%s' "$TRACKING_DB_URI" > backend-store-uri
kubectl create secret generic mlflow-auth -n mlflow \
  --from-file=basic_auth.ini=./basic_auth.ini \
  --from-file=backend-store-uri=./backend-store-uri \
  --from-literal=flask-secret-key="$(openssl rand -hex 32)"
rm basic_auth.ini backend-store-uri
```

`AUTH_DB_URI` is the URI of the authentication store and `TRACKING_DB_URI` the
URI of the tracking store, both set in the shell from your secret store and
never written into the repository. Give each store its own database or
schema. Do not count on the server to catch a shared one. An earlier check of
this chapter, outside the cluster and on an earlier release, saw the worker
fail to boot when both pointed at one SQLite file. On 3.18.2 the lab did the
same in the cluster, and the server started and answered the login (step 14e).

The lab had no PostgreSQL. It kept each store in its own SQLite file on an
`emptyDir` volume, which the manifest marks as a lab-only mount. The lab ran
the same manifest with namespaces of its own standing in for `bookstore-ml`,
the one namespace the allow policy admits, and for a namespace outside the
allow-list. Captured lines keep the lab's names: the policy line ends in the
name that stands in for `bookstore-ml`, and the tracker's namespace ends in
`mlflow`. The capture below is step 12 of the lab, recorded on the 3.18.2 image.
It printed the same lines on 3.17.2.
The Deployment rolled out under the restricted settings. A request from the
allowed namespace without credentials got `401`, and the same request with the
generated admin login got `200` and the one experiment that a new store holds,
`Default`. The same request with a `Host` header outside `--allowed-hosts` got
`403`. A request from the other namespace timed out, which is what a dropped
packet looks like. [02.06](../02-networking/06-network-policies.md)
shows that kind's default CNI, kindnet, has enforced NetworkPolicy since kind
v0.24.0, and the tracker answered the allowed namespace from the same Service,
so the timeout is the policy and not a broken tracker. The lab also created a
Secret holding the same generated admin login in the allowed namespace, for the
caller Pod to read. A real pipeline gets its own user with only the permissions
it needs, not the admin. The generated values are never printed.

<!-- gate: output -->
```text
$ kubectl create namespace p12-cve-ml (stands in for bookstore-ml) and p12-cve-store (outside the allow-list)
namespace/p12-cve-ml created
namespace/p12-cve-store created
$ python: write the manifest with the lab namespace names (the Namespace object, the policy's namespace, the allowed namespace and the Service host names in --allowed-hosts)
wrote 7 documents
$ kubectl apply -f mlflow.yaml (the namespace, the policies, the Service and the Deployment)
namespace/p12-cve-mlflow created
serviceaccount/mlflow created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-p12-cve-ml created
networkpolicy.networking.k8s.io/allow-tracker-egress created
service/mlflow created
deployment.apps/mlflow created
$ kubectl create secret generic mlflow-auth -n p12-cve-mlflow (basic_auth.ini, backend-store-uri and the Flask key, generated; none printed)
secret/mlflow-auth created
$ kubectl create secret generic mlflow-client -n p12-cve-ml (the admin login the caller uses; generated, not printed)
secret/mlflow-client created
$ kubectl rollout status deployment/mlflow -n p12-cve-mlflow --timeout=300s
Waiting for deployment "mlflow" rollout to finish: 0 of 1 updated replicas are available...
deployment "mlflow" successfully rolled out
$ kubectl apply -f caller.yaml (in p12-cve-ml)
pod/caller created
pod/caller condition met
$ kubectl exec -i -n p12-cve-ml caller -- python -I - < probe.py
experiments/search without credentials: HTTP 401
experiments/search with the admin login: HTTP 200 experiments: ['Default']
experiments/search with another Host header: HTTP 403 Invalid Host header - possible DNS rebinding attack detected
$ kubectl apply -f stranger.yaml (in p12-cve-store)
pod/stranger created
pod/stranger condition met
$ kubectl exec -i -n p12-cve-store stranger -- python -I - < probe.py
experiments/search without credentials: failed: TimeoutError timed out
$ kubectl logs deployment/mlflow -n p12-cve-mlflow (the access lines for the search requests: request and status; time and client address cut)
"GET /api/2.0/mlflow/experiments/search?max_results=10 HTTP/1.1" 401
"GET /api/2.0/mlflow/experiments/search?max_results=10 HTTP/1.1" 200
"GET /api/2.0/mlflow/experiments/search?max_results=10 HTTP/1.1" 403
```

The access log in the last lines lists the three requests that reached the
tracker, with their status: `401`, `200` and `403`. It names no user, so unlike
the 3.3.2 log it cannot tell you who logged in, and a failed login looks like a
missing one. The request from the other namespace never reached the tracker and
has no line: it shows only as the timeout at the client. Watch for failed logins
at the client or at a proxy in front of the tracker, and count the `401` lines
here. Two things are still open. The artifact bucket
needs its own identity, which
[Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)
covers. That identity is the only reason to turn the ServiceAccount token on,
and it would apply to this ServiceAccount alone. And the PostgreSQL and bucket
egress rules stay open to any address until they are narrowed, as noted above.

The pipeline reaches this tracker with its own credential. Promotion stays a
Git commit, as [ch.07](07-ml-pipelines-and-workflows.md) describes.

To wire the Bookstore pipeline to MLflow: replace the `register` step's
`kubectl create configmap` with an MLflow `log_model` / `log_artifact`
call from a small Python helper (one container image swap; no DAG
change). The chapter calls this out **without** mutating the existing
`ml/pipeline/recommender-workflow.yaml`: the swap is a deliberate next
step that the platform team would land as a separate PR.

### 4. The capstone exercise: the Bookstore ML platform end-to-end on kind (not run)

**Not run.** There is no recorded run of this sequence, and the lab header
above covers sections 1 to 3 only. The steps put the pieces from the
chapters in one order against a kind cluster. Treat them as a plan to try,
not as a tested result.

```sh
# A. Cluster + namespace (the cluster from Part 00 ch.07)
kind create cluster --name bookstore \
  --image kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5  # if not already up
kubectl create namespace bookstore-ml
kubectl label namespace bookstore-ml \
  app.kubernetes.io/part-of=bookstore-ml \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/enforce-version=latest \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite

# B. The Bookstore app (dev overlay -> 45 objects; staging -> 49; prod -> 48).
kubectl apply -k examples/bookstore/kustomize/overlays/dev

# C. Batch scheduling layer (ch.03): run its install commands first, which
#    pin both charts and set the queue-label control in kueue-values.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-resourceflavor.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-clusterqueue.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-localqueue.yaml

# D. Training image + Job (ch.04)
docker build -t bookstore/recommender-train:dev examples/bookstore/ml/train
kind load docker-image bookstore/recommender-train:dev
kubectl apply -f examples/bookstore/ml/train/recommender-train-job.yaml
kubectl wait --for=condition=complete job/recommender-train \
  -n bookstore-ml --timeout=300s

# E. Serving image + Deployment (ch.06 -- kind path, no KServe)
docker build -t bookstore/recommender-serve:dev examples/bookstore/ml/serve
kind load docker-image bookstore/recommender-serve:dev
kubectl apply -f examples/bookstore/ml/serve/recommender-security.yaml
kubectl create secret generic recommender-caller-token -n bookstore-ml \
  --from-literal=token="$(openssl rand -hex 32)"
kubectl apply -f examples/bookstore/ml/serve/recommender-deployment.yaml
kubectl apply -f examples/bookstore/ml/serve/recommender-service.yaml
kubectl rollout status deploy/recommender -n bookstore-ml --timeout=120s

# F. The pipeline (ch.07): its namespaces first, then the pinned charts with
#    their values files, then the pipeline and its step egress
kubectl apply -f examples/bookstore/ml/pipeline/namespaces.yaml
helm repo add argo https://argoproj.github.io/argo-helm
helm install argo-workflows argo/argo-workflows --version 2.0.15 \
  -n argo -f examples/bookstore/ml/pipeline/argo-workflows-values.yaml --wait
kubectl apply -f examples/bookstore/ml/pipeline/recommender-workflow.yaml
kubectl apply -f examples/bookstore/ml/pipeline/workflow-egress.yaml
kubectl apply -f examples/bookstore/ml/pipeline/recommender-cronworkflow.yaml
argo submit --from workflowtemplate/recommender-pipeline -n bookstore-ml --watch

# G. The end-to-end check: the caller sends the token the predictor checks
kubectl port-forward -n bookstore-ml svc/recommender 8080:8080 &
TOKEN=$(kubectl get secret recommender-caller-token -n bookstore-ml \
  -o jsonpath='{.data.token}' | base64 -d)
curl -s -H "Authorization: Bearer $TOKEN" "http://localhost:8080/recommend?book_id=1&k=3"
#   {"book_id":1,"k":3,"recommendations":[...]}
# Inspect the registry stamp the pipeline wrote:
kubectl get configmap -n bookstore-ml \
  -l app.kubernetes.io/component=recommender-model-registry
```

That sequence is the design of the **L2 Bookstore ML platform** on kind,
with a step for each layer the guide built. Add **cost visibility** by installing
OpenCost (step 1 of this chapter); add **scale-to-zero serving** by
installing KServe + Knative ([ch.06](06-model-serving-and-inference.md))
and switching to `recommender-inferenceservice.yaml`; add **GitOps** by
installing Argo CD ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md))
and pointing it at the manifests in Git; add **event-driven retraining**
by installing Argo Events ([ch.07](07-ml-pipelines-and-workflows.md)) and
applying the EventSource + Sensor. Each addition is one pinned-Helm
install and one set of manifests; no migration.

> **In real life everything above is a `git push`.** The platform team
> commits the manifests; Argo CD reconciles the cluster; Argo Workflows
> reconciles the pipeline runs; Karpenter reconciles the nodes; KServe
> reconciles the model traffic split. **All the Argos of the guide
> finally collaborate.** In the design of section 5, a new ML team requests a
> `bookstore-ml`-shaped namespace via the Backstage scaffolder ([Part 11
> ch.10](../11-advanced-production-patterns/10-platform-engineering.md));
> the scaffolder publishes a repository; the loop closes by itself.

### 5. The IDP touch-point: a Backstage template for "create a new ML project"

The existing
[`examples/bookstore/platform/backstage-template.yaml`](../examples/bookstore/platform/backstage-template.yaml)
([Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md))
is a Backstage scaffolder for "an app environment": namespace + RBAC +
Quota + NetworkPolicy. The parallel **ML** template is a second file,
[`examples/bookstore/ml/platform/ml-project-template.yaml`](../examples/bookstore/ml/platform/ml-project-template.yaml).
It takes three parameters (`team`, with a pattern; `size`; `gpuCeiling`) and
has three steps: `fetch:template`, `publish:github` and `catalog:register`.
The `fetch:template` step renders `./skeleton`, which is meant to hold an
**ML namespace** (`<TEAM>-ml`, PSA `enforce: restricted`), a **Kueue
`LocalQueue`** pointing at a shared `ClusterQueue` ([ch.03](03-batch-and-gang-scheduling.md)),
a starter **`WorkflowTemplate`** scaffold (train/eval/register/promote: the
[ch.07](07-ml-pipelines-and-workflows.md) shape), a starter
**`InferenceService`** scaffold ([ch.06](06-model-serving-and-inference.md))
and a per-team `ResourceQuota` ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)).

What is built and what is not. The template file exists and the Quick
Reference shows its parameter schema. The `skeleton` directory it points at is
not in the tree, and no Backstage instance has run the template. So the
artifacts above are the design the template is for, not output anyone has
produced. When the skeleton exists, a new ML team self-services the *whole
stack* in minutes, bounded by the platform's guardrails.

The scaffolder is where a developer's form input reaches the platform first,
so it gets the least privilege. In the design this section describes, it
holds a GitHub token that can create a repository and no cluster credentials.
Argo CD applies what lands in Git ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)).
The `team` parameter has a pattern because it becomes a namespace name, a
queue name and a repository name in one step. A value with a `/` or a `&` in
it fails the form before any step runs. The `gpuCeiling` parameter becomes the
`requests.nvidia.com/gpu` quota from [ch.03](03-batch-and-gang-scheduling.md).
An earlier draft asked for GPU hours, which a ResourceQuota cannot enforce, so
the template takes the one number a quota can hold.

The guide does not mutate the existing
`examples/bookstore/platform/backstage-template.yaml`. The ML template sits
beside it with exactly the same `scaffolder.backstage.io/v1beta3` shape, and a
platform team still has to write its skeleton before the template can run.

### Cited, not run

The lab did not run these. Each rests on the source named.

- **OpenCost's `llm_cost_per_million_tokens` and `llm_total_hourly_cost`**,
  added in OpenCost 1.121.0. They are computed from a vLLM engine's token
  counters, and the lab had no engine. Sources: the
  [release post](https://www.cncf.io/blog/2026/08/05/opencost-1-121-0/) and
  the [inference cost note](https://opencost.io/blog/opencost-llmd-inference-cost/).
- **The throughput inputs of 1a.** They are NVIDIA's H100 maximum-load
  numbers from the
  [TensorRT-LLM performance overview](https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html),
  not measured here. No CPU tokens-per-second figure is used. Measure your own
  from `vllm:generation_tokens_total`, as
  [12.13](13-operating-an-inference-engine.md#the-metrics-an-operator-reads)
  does for its engine.
- **A real dcgm-exporter and its Pod mapping on a real GPU.** The stub's
  values are made up. The usage series and its labels are read from the
  OpenCost v1.121.3 source, in
  `modules/prometheus-source/pkg/prom/metricsquerier.go` and
  `core/pkg/source/decoders.go`, at
  <https://github.com/opencost/opencost/tree/v1.121.3>. The rename of the
  profiling series in 4.9.0 is read from the
  [4.9.0 release notes](https://github.com/NVIDIA/dcgm-exporter/releases/tag/4.9.0)
  and from the default counters files at tags
  [4.8.4](https://github.com/NVIDIA/dcgm-exporter/blob/4.8.4/etc/default-counters.csv)
  and [4.9.0](https://github.com/NVIDIA/dcgm-exporter/blob/4.9.0/etc/default-counters.csv).
  OpenCost v1.121.5 still queries the old name. No exporter-side fix was run.
- **Reserved capacity, GKE flex-start, EC2 Capacity Blocks, Spot and
  SkyPilot.** No cloud or cloud account was used. Sources:
  [Capacity Blocks](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html),
  [flex-start](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dws),
  [Spot pricing](https://cloud.google.com/compute/gpus-pricing) and the
  [SkyPilot overview](https://docs.skypilot.ai/en/latest/overview.html).
- **A real spot eviction against a Job with a `podFailurePolicy`.** The
  chapter's claim rests on the Kubernetes docs: the
  [Job pod failure policy](https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-failure-policy)
  and the
  [Pod disruption conditions](https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions).
  The drain case, which sets the same condition, is run in
  [01.07 section 4d](../01-core-workloads/07-jobs-and-cronjobs.md#4d-a-drain-does-not-use-up-the-budget).
- **The JobSet restart budget under spot evictions.** That a failed child Job
  counts toward `failurePolicy.maxRestarts`, and that a `failurePolicy` rule
  matches only on a Job failure reason or message, are read from
  [`jobset_types.go`](https://github.com/kubernetes-sigs/jobset/blob/main/api/jobset/v1alpha2/jobset_types.go)
  (`FailurePolicyRule`, `onJobFailureReasons` and `onJobFailureMessagePatterns`).
  That a `podFailurePolicy` in the replicated job's Job template keeps the
  child Job alive is the Job rule applied to that template, and is also
  unrun. No JobSet was evicted.
- **The MLflow database upgrade** from 3.17.2 to 3.18.2 on an existing store,
  and MLflow 3.18.2 against PostgreSQL or an `s3://` artifact store. The first
  rests on the
  [3.18.0 release notes](https://github.com/mlflow/mlflow/releases/tag/v3.18.0).
- **The Backstage template.** There is no Backstage instance in the lab and
  no `skeleton` directory in the tree, so nobody has run
  [`ml-project-template.yaml`](../examples/bookstore/ml/platform/ml-project-template.yaml).

## How it works under the hood

- **The platform layers reconcile independently.** Each operator
  (Karpenter, Kueue, JobSet, Argo Workflows, Argo Events, KServe,
  cert-manager, Knative, JupyterHub, MLflow, OpenCost) is a controller
  watching its own CRDs in its own namespace. **None of them know about
  each other**; they meet at the `bookstore-ml` namespace where their
  CRDs land. That decoupling is *the platform property*: replacing
  Karpenter with the cluster-autoscaler doesn't touch Argo Workflows;
  replacing MLflow with W&B doesn't touch KServe.
- **Cost attribution = labels + node prices.** OpenCost computes
  *allocation* per workload by joining (1) the Pod's resource requests /
  usage (via kube-state-metrics + cAdvisor) with (2) the node's price
  (a `costmodel` configured per cloud / on-prem). Per-namespace, per-
  workload, per-label cost is just an aggregation. Adding
  `ml.bookstore/workflow=<WF>` to workflow Pods makes per-pipeline-run
  cost queryable.
- **Spot for training is safe when the retry rules are set.** A spot eviction
  is a Pod failure, and by default every Pod failure counts against
  `backoffLimit` ([ch.04](04-distributed-training.md)). A Job evicted three
  times fails with `backoffLimit: 2`, though no code of its own went wrong. A
  `podFailurePolicy` rule with action `Ignore` on the `DisruptionTarget`
  condition keeps the eviction out of the count and starts a replacement. The
  Pod template needs `restartPolicy: Never` for it. An ignored eviction is not
  counted at all, so `backoffLimit` no longer bounds those retries: keep
  `activeDeadlineSeconds` on every Job with an `Ignore` rule. Part 01 runs the
  rule with a drain in
  [01.07, section 4d](../01-core-workloads/07-jobs-and-cronjobs.md#4d-a-drain-does-not-use-up-the-budget).
  This chapter did not run a spot eviction against a Job (see *Cited, not
  run*).

  Whether an interruption carries `DisruptionTarget` depends on the path, and
  the condition's reason says which. The
  [Pod disruption conditions](https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions)
  list these: `EvictionByEvictionAPI` for a drain or a Karpenter eviction (the
  case 01.07 runs), `TerminationByKubelet` for a graceful node shutdown,
  `DeletionByTaintManager` for a `NoExecute` taint the Pod does not tolerate,
  and `DeletionByPodGC` for a Pod bound to a Node that no longer exists. An
  abrupt spot reclaim on a node without graceful node shutdown sets the
  condition only through the taint or the Pod garbage collection path, once
  the Node is tainted or gone. After a real interruption, check
  `kubectl get pod POD -o jsonpath='{.status.conditions}'` before you trust
  the rule. AWS's two-minute notice is best effort (see
  [12.16](16-sharing-a-gpu-fleet.md#where-the-gpus-come-from)).

  A JobSet restarts the whole set under `failurePolicy.maxRestarts`, and its
  `successPolicy` only decides when the set counts as succeeded. The trap runs
  through the child Job. An eviction fails a child Job once its own
  `backoffLimit` is spent, and that is often 0 in JobSet examples. That Job
  failure is what counts toward `maxRestarts`. A `failurePolicy` rule sees only
  a Job failure reason or message, so it cannot tell an eviction from a bug,
  and `RestartJobSetAndIgnoreMaxRestarts` aimed at a whole reason such as
  `BackoffLimitExceeded` would uncap real bugs too. The fix is the same
  `podFailurePolicy` rule with action `Ignore` on `DisruptionTarget`, placed in
  the replicated job's Job template, so the child Job does not fail at all
  (`FailurePolicyRule` is in the API in *Further reading*, and this too was not
  run).

  KubeRay and PyTorchJob restart from a checkpoint
  ([12.21](21-training-that-survives-failure.md) runs the failure drills). A
  spot node going away mid-train is then a retry, not a lost run, *provided* the
  training code checkpoints and the retry budget is not spent. Karpenter
  NodePool `disruption.budgets`, `consolidationPolicy: WhenEmpty` and a
  `karpenter.sh/do-not-disrupt: "true"` annotation on the serving Pods (which
  live on a separate, on-demand NodePool) keep the policy correct: training
  spot, serving on-demand.
- **Scale-to-zero is *only* free when cold-start fits the SLO.** A
  Knative cold-start = (Pod schedule) + (container start) + (model load).
  For a small CPU recommender it is short; for a large language model it is
  often too long for user-facing traffic. **Pick by
  SLO**: scale-to-zero for *spiky internal* or *async* inference; warm
  pool (`min-scale: 1` or higher) for *user-facing low-latency*.
- **MIG vs time-slice vs MPS: the cost framing.** [ch.02](02-gpus-and-accelerators.md)
  named them as **isolation models**; this chapter names them as
  **cost levers**. MIG (NVIDIA A100/H100): **isolated slices** of one
  GPU, near-linear price scaling: buy one A100, sell *seven* tenants
  a 1g slice. Time-slicing (any GPU): **shared concurrent**: every
  tenant's kernels interleave, *no isolation*, *no per-tenant memory
  cap*, max throughput per dollar but unpredictable latency. MPS:
  **multi-process service**, the better-behaved time-slicing variant.
  The cost-aware mix: **MIG for production serving of small models +
  shared-memory bounds**, **time-slicing for dev/notebook GPU
  exploration**, **whole-GPU for training**.
- **The Kubeflow distribution vs a-la-carte trade-off, concretely.**
  Kubeflow installs Pipelines + Notebooks + KServe + Katib + Training
  Operator + Metadata + a Dashboard as one operator-of-operators
  ("Kubeflow Manifests" / Kubeflow Operator). Upgrades are coordinated.
  Removing a component is a fork. The a-la-carte stack the guide built
  is each piece *separately*: Argo Workflows for pipelines (ch.07),
  KServe for serving (ch.06), MLflow or KFP-standalone for tracking,
  JupyterHub for notebooks (ch.05), Katib (or skip it) for HPO. Each
  upgrades independently. Each can be swapped. The integration is
  GitOps + a small set of cross-namespace CRDs. **Most platform teams
  end up with a-la-carte after Kubeflow** because the latter's "all or
  nothing" matters less and less as each component becomes excellent
  on its own; smaller teams often *start* with
  Kubeflow exactly because the glue is hard. Either is correct;
  document the choice.
- **The IDP for ML is Backstage scaffolder + Crossplane Composition.**
  [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md)'s
  pattern applies unchanged: a Backstage `Template` (`scaffolder.backstage.io/v1beta3`)
  for "create an ML project" (the repository holds its parameter schema and
  steps in [`ml-project-template.yaml`](../examples/bookstore/ml/platform/ml-project-template.yaml),
  without the skeleton). The template as written has three steps: it
  renders a skeleton into a new repository, publishes it, and registers it in
  the catalog, and Argo CD applies what the repository holds (section 5). A
  Crossplane `BookstoreEnvironment`-style XR and a Composition behind the form
  are the alternative: the Composition would expand into the namespace +
  Kueue queue + Argo Workflow scaffold + InferenceService scaffold + Quota +
  NetworkPolicy + Argo CD `Application`. Neither the ML XR and Composition nor
  the skeleton exists in the tree. Either way the developer fills in three
  fields (team name, namespace size, GPU ceiling); the road builds the rest.
- **GitOps for ML works the same as for apps, with one wrinkle.** The
  *model artifact* itself is **not in Git**; it is too big, and Git's
  semantics are wrong for a binary blob. The model's *storage URI* and
  *version tag* are in Git
  ([`recommender-inferenceservice.yaml`](../examples/bookstore/ml/serve/recommender-inferenceservice.yaml)'s
  `storageUri`). Promotion = a PR that bumps the URI; rollback = revert
  the PR (and let KServe shift back). The model registry is the
  intermediate (model + version + metadata), the InferenceService is
  the *pointer in Git*, and Argo CD applies the pointer.

## Production notes

> **In production:** **map your team to the maturity ladder honestly,
> *then climb the next rung*.** Skipping rungs causes most of the
> "Kubernetes-for-ML failures" you read about: L0 -> L3 in one quarter is
> a recipe for an ML platform with no rollback story. Climb one rung at
> a time, each justified by a *specific* pain on the rung below.

> **In production:** **make cost visible *before* you make it optimal**.
> Install **OpenCost** (or Kubecost) in its own namespace via pinned
> Helm; tag workflow Pods, training Pods, and InferenceService Pods
> with team/project/pipeline labels; build a *report*; *then* turn the
> levers. Without visibility, "optimisation" is folklore.

> **In production:** **training on spot, serving on on-demand** is the
> default split: a separate Karpenter `NodePool` per workload class
> (see [Part 10 ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md)
> and [`examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml)).
> Tolerate spot taints from training Pods; do **not** tolerate them
> from serving Pods. Karpenter `consolidation` lets training pools
> shrink to zero when no jobs are queued.

> **In production:** **scale-to-zero serving is only free when the
> cold-start fits the SLO.** Profile the cold start, set `min-scale`
> deliberately, and document the trade. A warm pool of 1 Pod on a
> spiky endpoint can be cheaper than a many-second cold-start cost in
> *user-visible latency* you cannot put on the bill.

> **In production:** **a model registry is not optional past L1.**
> "Which model is in prod?" must be a query, not an investigation.
> Pick **MLflow** (smaller, open), **KFP Model Registry** (Kubeflow-
> native), or an **OCI artifact registry** with a tag convention. The
> ConfigMap proxy in this guide is the *kind-runnable shape*; it is
> not the *production answer*.

> **In production:** **lineage is a Workflow parameter problem, not a
> tooling problem.** Pin training images to a digest (`@sha256:...`);
> record the dataset URI, image SHA, and hyperparameters as Workflow
> parameters; promote the *score* and *URI* into the registry. **Where
> you stop, the audit and the rollback story stops.**

> **In production:** **Kubeflow vs a-la-carte is a *team-size and
> platform-team* decision, not a technology one.** Both ship correct ML
> on Kubernetes. A small team with no platform engineers: Kubeflow.
> A platform team operating shared infra for many ML teams: a-la-carte
> (the stack the guide taught), more flexible, more components to
> upgrade. **Decide, document, do not switch every six months**.

> **In production:** **the IDP for ML is a thin layer over the same
> guardrails as every other team's IDP** ([Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md)).
> Resist the temptation to build a separate "ML platform team" with a
> separate paved road; the *workloads* are different, the *platform
> primitives* are the same.

> **In production:** **PSA-`restricted` on every workload Pod the
> platform produces. The one registered exception is the GPU stack's namespace
> ([ch.02](02-gpus-and-accelerators.md)), and it runs no workload Pods.** The biggest "ML pod won't start"
> incidents the guide foreshadows in [ch.01](01-why-ml-on-kubernetes.md),
> [ch.02](02-gpus-and-accelerators.md), [ch.05](05-notebooks-and-interactive.md)
> are PSA violations from upstream CUDA/Jupyter base images. The
> platform's job is to bake the restricted SC into the *template* a
> developer copies, so a new ML project starts compliant by default.

> **In production:** the platform-design backlog is its own discipline,
> not a 3am SRE checklist. (a) **IDP for ML**: a Backstage template (or
> Crossplane XR) produces "an ML project" with the same guardrails as
> every other team. The guide ships the template file
> ([`ml-project-template.yaml`](../examples/bookstore/ml/platform/ml-project-template.yaml)),
> not its skeleton, and no Backstage instance has run it. (b) **Kubeflow vs
> a-la-carte decision** is documented; the team isn't accidentally running
> both. (c) **The "what we did not build" list** is the team's prioritised
> backlog, not a surprise. Each is a quarterly review item, not an oncall
> runbook.

## What we did not build

Honest list: each line is **one thing a production ML platform may
need that this guide did not include**, with a one-line pointer to
where it fits.

- **Data versioning (DVC, LakeFS, Pachyderm).** Versioning a *dataset*
  the way Git versions code. Fits before [ch.04](04-distributed-training.md)
  (dataset URI is the train input); the pipeline records the URI but
  cannot *re-fetch a prior dataset version* unless DVC/LakeFS owns it.
- **Feature stores (Feast, Tecton, Hopsworks).** Online + offline feature
  registries with consistency between training and serving. Fits between
  the dataset and [ch.04](04-distributed-training.md)/[ch.06](06-model-serving-and-inference.md);
  the Bookstore's tiny recommender does not need one; most real
  recommendations / fraud / pricing systems do.
- **Model explainability (Alibi-Explain, SHAP, LIME, Captum).**
  Per-prediction explanations: "why did the model say what it said?".
  Fits as a KServe `explainer` ([ch.06](06-model-serving-and-inference.md)),
  or as a sidecar; out of scope here.
- **Federated / decentralised training (Flower, FedML).** Training across
  organisations without centralising data. A different topology from
  [ch.04](04-distributed-training.md); usually a separate platform.
- **ML-aware service mesh for inference.** Token-/request-aware
  routing, multi-model packing, batched calls: sometimes overlays
  KServe via Istio/Linkerd ([Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md))
  or vLLM/TGI; not built here.
- **Multi-cluster training topologies.** Sharding workers across
  clusters (heterogeneous accelerators, geographic spread). Argo
  Workflows + ApplicationSet ([Part 11 ch.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md))
  can express this; the Bookstore's tiny recommender does not need it.
- **Real drift detection.** Population-Stability-Index / KS-test /
  embedding-distance over predictions; Evidently / Alibi-Detect as
  Kubernetes-runnable choices. Fits as a step in the pipeline (an
  extra `monitor` step that fails the run when drift exceeds a
  threshold) or as a separate Kubernetes Job a Sensor reads. Forward-
  pointed in the maturity ladder above as the L3 trigger.
- **The full Kubeflow distribution as a comparison install.** Mentioned;
  not installed. The honest tradeoff is documented; install it if you
  want the batteries-included alternative to compare with the a-la-
  carte stack the guide taught.
- **Real DCGM with the Kubernetes pod mapping, on a real GPU.** Section 1b
  maps a stub's series to Pods with a Prometheus relabel job. A real
  dcgm-exporter adds those labels itself, and this chapter did not test that
  path on a GPU node. From 4.9.0 the usage series has a new name that OpenCost
  v1.121.3 does not query (see 1b).
- **OpenCost's inference metrics (`llm_cost_per_million_tokens`).** OpenCost
  1.121.0 computes them from a vLLM engine's token counters. This chapter ran
  no engine. [12.13](13-operating-an-inference-engine.md) is the chapter for the engine.

This is **not** "stuff we forgot"; it is **stuff with deliberate scope
boundaries**. Each line is a real next chapter for the platform team
that picks up where this guide ends.

## Closing the loop: the through-line of the guide

The guide started with a Pod that ran the Bookstore's `catalog`. It
added a Deployment, a Service, an Ingress, a StatefulSet, a Job, a
ConfigMap, a Secret. It hardened them with PSA, RBAC, NetworkPolicy. It
packaged them with Helm and Kustomize. It delivered them with Argo CD.
It scaled them with HPA + KEDA + Karpenter. It ran them across regions
and clusters. It built a paved road that produced more of them on
demand. Each Part added one capability; each Part deepened the same
posture; the Bookstore got more ambitious without the operating model
changing.

Part 12 added a *new shape of workload* on top of all of it: training
Pods, serving Pods, pipeline Pods, notebook Pods, and showed that **the
posture does not change**. PSA still applies. RBAC still applies. Quotas
still apply. GitOps still applies. The Argo CD that reconciles the
Bookstore reconciles the WorkflowTemplate. The Karpenter that scales the
app's NodePool scales the training NodePool. The OpenCost that attributes
the app's cost attributes the model's. **Kubernetes did not become an
ML platform; the ML platform became a Kubernetes workload.**

That is the through-line: one platform, one posture, many workloads.

## Quick Reference

```sh
# Cost visibility: namespace, policies, hardened values, pinned chart (section 1)
kubectl apply -f opencost-namespace.yaml
APISERVER_IP=$(kubectl get endpoints kubernetes -n default \
  -o jsonpath='{.subsets[0].addresses[0].ip}')
sed "s#192.0.2.10/32#${APISERVER_IP}/32#" opencost-netpol.yaml \
  | kubectl apply -f -
helm repo add opencost https://opencost.github.io/opencost-helm-chart
helm install opencost opencost/opencost --version 2.5.33 \
  -n opencost -f opencost-values.yaml --wait

# Spend caps (section 2): the job count, then the probes
kubectl apply -f ml-job-cap.yaml
kubectl apply -f cap-probe.yaml

# Tracker with authentication (section 3): the image, the manifests, then the secret
docker build -t bookstore/mlflow-auth:dev examples/bookstore/ml/tracking
kubectl apply -f examples/bookstore/ml/tracking/mlflow.yaml
umask 077
printf '[mlflow]\ndefault_permission = NO_PERMISSIONS\ndatabase_uri = %s\nadmin_username = admin\nadmin_password = %s\n' \
  "$AUTH_DB_URI" "$(openssl rand -base64 24)" > basic_auth.ini
printf '%s' "$TRACKING_DB_URI" > backend-store-uri
kubectl create secret generic mlflow-auth -n mlflow \
  --from-file=basic_auth.ini=./basic_auth.ini \
  --from-file=backend-store-uri=./backend-store-uri \
  --from-literal=flask-secret-key="$(openssl rand -hex 32)"
rm basic_auth.ini backend-store-uri

# Re-summon the full capstone (every prior chapter's slice, in order). Name the
# files: the batch directory also holds Helm values and deliberate-denial probes.
kubectl apply -k examples/bookstore/kustomize/overlays/dev
kubectl apply -f examples/bookstore/ml/batch/kueue-resourceflavor.yaml  # ch.03
kubectl apply -f examples/bookstore/ml/batch/kueue-clusterqueue.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-localqueue.yaml
kubectl apply -f examples/bookstore/ml/train/recommender-train-job.yaml  # ch.04
kubectl wait --for=condition=complete job/recommender-train -n bookstore-ml --timeout=300s
kubectl apply -f examples/bookstore/ml/serve/recommender-security.yaml   # ch.06
kubectl create secret generic recommender-caller-token -n bookstore-ml \
  --from-literal=token="$(openssl rand -hex 32)"
kubectl apply -f examples/bookstore/ml/serve/recommender-deployment.yaml
kubectl apply -f examples/bookstore/ml/serve/recommender-service.yaml
kubectl apply -f examples/bookstore/ml/pipeline/recommender-workflow.yaml  # ch.07
kubectl apply -f examples/bookstore/ml/pipeline/workflow-egress.yaml
argo submit --from workflowtemplate/recommender-pipeline -n bookstore-ml --watch

# Verify, with the caller token
kubectl port-forward -n bookstore-ml svc/recommender 8080:8080 &
TOKEN=$(kubectl get secret recommender-caller-token -n bookstore-ml \
  -o jsonpath='{.data.token}' | base64 -d)
curl -s -H "Authorization: Bearer $TOKEN" "http://localhost:8080/recommend?book_id=1&k=3"
kubectl get configmap -n bookstore-ml \
  -l app.kubernetes.io/component=recommender-model-registry
```

```sh
# Cost per million tokens and OpenCost on a made-up GPU (sections 1a and 1b)
python3 -I cost_per_mtok.py --label "8B FP8, 1 GPU, utilisation 0.25" \
  --usd-per-gpu-hour "$GPU_PRICE" --gpus 1 --tokens-per-second 14991.62 \
  --utilisation 0.25
kubectl label node "$NODE" nvidia.com/gpu.present=true
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1gpu","value":"2"}]'
helm install opencost opencost/opencost --version 2.5.33 -n "$OC" \
  -f opencost-values.yaml -f opencost-lab-values.yaml --wait --timeout 5m
curl -sS 'http://127.0.0.1:19003/allocation?window=30m&aggregate=namespace&accumulate=true'
```

```yaml
# Spot Jobs: an eviction does not use up backoffLimit (a fragment of a Job spec;
# the Pod template needs restartPolicy: Never)
spec:
  backoffLimit: 2
  activeDeadlineSeconds: 21600   # required: ignored evictions are not counted
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions:
          - type: DisruptionTarget
```

The parameter schema of an ML project (a Backstage scaffolder `Template`,
the IDP touch-point parallel to `examples/bookstore/platform/backstage-template.yaml`):

```yaml
# The parameter schema of the ML project template. The full template, with
# its steps, is examples/bookstore/ml/platform/ml-project-template.yaml.
parameters:
  - title: Team
    required: [team, size, gpuCeiling]
    properties:
      team:
        title: Team name
        type: string
        maxLength: 30
        pattern: '^[a-z][a-z0-9-]{1,28}[a-z0-9]$'
      size:
        title: Namespace size
        type: string
        enum: ["xs", "s", "m", "l"]
        default: "s"
      gpuCeiling:
        title: GPUs the team may hold at once
        type: integer
        minimum: 0
        maximum: 8        # example cap; set it from the cluster's GPU count
        default: 2
```

Checklist:

- [ ] **MLOps maturity rung known**: team is at LX; the next pain points the LX+1 rung
- [ ] **Cost visibility installed** (OpenCost or Kubecost); workflow + training + serving Pods labelled for attribution
- [ ] **Spot for training, on-demand for inference** (separate Karpenter NodePools / tolerations / `karpenter.sh/do-not-disrupt` on serving)
- [ ] **Scale-to-zero for inference** chosen deliberately per endpoint SLO (cold-start budget understood)
- [ ] **A model registry** is in use (MLflow / KFP / OCI), *not* a ConfigMap in prod
- [ ] **Lineage** = dataset URI + image SHA + hyperparameters recorded per pipeline run
- [ ] **GitOps wires it all**: pipeline manifests, serving manifests, NodePools, Helm releases all in Git, reconciled by Argo CD
- [ ] **Spend capped**: a GPU ceiling from ch.03, a job count cap, `backoffLimit` and `activeDeadlineSeconds` on every GPU Job, and on spot Jobs a `podFailurePolicy` that ignores `DisruptionTarget`, always paired with `activeDeadlineSeconds`
- [ ] **Tracker authenticated**: `--app-name basic-auth`, admin password from a Secret, ClusterIP only, default-deny ingress
- [ ] **Scaffolder holds no cluster credentials**, and the team name is pattern-checked before any step runs

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Synthesise the Part 12 stack: name the chapter that owns each layer (compute / data / training / notebooks / serving / orchestration / cost) and what each layer depends on.**
   <details><summary>Show answer</summary>

   Compute = [ch.02 GPUs](02-gpus-and-accelerators.md) + [Part 10 ch.06 Karpenter](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) + [ch.03 Kueue](03-batch-and-gang-scheduling.md). Data = PVCs ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)) + object store via [Part 10 ch.03 IRSA](../10-cloud-and-managed-kubernetes/03-cloud-identity.md). Training = [ch.04 PyTorchJob/Ray](04-distributed-training.md) on top of [ch.03 Kueue](03-batch-and-gang-scheduling.md) on top of [ch.02 GPUs](02-gpus-and-accelerators.md). Notebooks = [ch.05 JupyterHub](05-notebooks-and-interactive.md). Serving = [ch.06 KServe](06-model-serving-and-inference.md). Orchestration = [ch.07 Argo Workflows + Events](07-ml-pipelines-and-workflows.md). Cost/tracking = this chapter + OpenCost. Each layer assumes the one below: KServe assumes GPUs, Workflows assumes Kueue for batch admission, Karpenter feeds all of them. The platform is the composition, not any individual piece.

   </details>

2. **Your team is at MLOps L1 (CI/CD for ML code, manual training, manual serving). Walk through what L2 (CI/CD for ML pipelines) actually requires you to add.**
   <details><summary>Show answer</summary>

   (1) A pipeline DSL/runtime: Argo Workflows or KFP, so pipelines are versioned code, not "run this notebook." (2) A model registry that pipelines publish to (MLflow Registry) and that serving reads from, so models are decoupled from training runs. (3) Lineage as data: every pipeline run records dataset + code SHA + hyperparameters + metrics. (4) Pipeline manifests in Git, reconciled by Argo CD. (5) Triggers (CronWorkflow, Argo Events) so retraining is not manual. (6) A promotion gate: "model X scored ≥ baseline" → tag it `production` in the registry → Argo CD picks it up. L2 is the rung where ML stops being "Bob runs a notebook" and becomes a system the team operates collectively.

   </details>

3. **Your ML platform's monthly bill keeps growing. Walk through the cost-attribution attack: where do you point OpenCost, what labels do you need, and what's the answer to "what did the recommendations team cost last month?"**
   <details><summary>Show answer</summary>

   Install OpenCost in its own namespace with cloud-bill integration. Every ML namespace gets a label `team=recommendations` (or `tenant=acme-books`). Every Pod inherits the namespace label, plus per-pipeline-run labels (`pipeline.argoproj.io/run-name`) that OpenCost can group by. Per-resource: training Pods on spot show lower $/hr than serving Pods on on-demand. The answer flows: tenant -> namespace -> Pods -> GPU/CPU/memory/PVC -> $ per resource × hours -> total. The dashboard answers "team recommendations spent N last month, of which G was GPU training, S was serving and B was notebooks," with every figure read from OpenCost and none estimated. Without labels seeded by the platform (Crossplane onboarding, see [Part 13 ch.10](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md)), the bill is opaque.

   </details>

4. **Why "spot for training, on-demand for inference": what would go wrong if you reversed it?**
   <details><summary>Show answer</summary>

   Training is a long-running batch workload that can checkpoint and resume; a spot interruption costs you a few minutes of recompute. Inference is request-response with an SLO; a spot interruption mid-request causes errors, and cold-start of a new pod takes 5-30s during which SLO is breached. Spot for inference: when AWS reclaims a serving node, you fail open requests and your error budget burns. On-demand for training: you're paying 3-4x more for stability you don't need (the trainer doesn't care if it gets evicted; the checkpointer handles it, provided the Job's `podFailurePolicy` ignores the eviction, see the how-it-works note). Reversed = worst-of-both: more cost AND worse availability. Use Karpenter `NodePool`s with capacity-type taints to enforce this split.

   </details>

5. **You've installed MLflow Registry as the canonical model store. A new model has `accuracy: 0.91` (baseline is 0.88). What's the promotion path from "saved in MLflow" to "serving traffic in production"?**
   <details><summary>Show answer</summary>

   (1) **Eval gate**: the training pipeline's eval step compares to the baseline and only registers the model if it passes; if not, the run fails. (2) **Stage tag**: MLflow tags the new model `staging`. (3) **PR**: a bot opens a PR in the GitOps repo updating the KServe `InferenceService.spec.predictor.model.storageUri` from `models/v1` to `models/v2`. (4) **Human review** + auto-tests (smoke prediction on a fixed input). (5) **Merge** -> Argo CD syncs -> KServe rolls out v2 with `canaryTrafficPercent: 5`. (6) **SLO gate**: AnalysisTemplate watches latency + acceptance rate; if green, ramps to 100%; if red, rolls back. (7) **Promote** in MLflow: tag the model `production`. The promotion path is human-gated + SLO-gated + GitOps-traced; every step is an audit record.

   </details>

6. **Reflection: what is the *honest* L3 (continuous training + monitoring) capability that this guide does NOT yet give you, and what would you need to add?**
   <details><summary>Show answer</summary>

   The guide covers: pipelines, registry, serving, lineage, cost. L3 also needs (a) **drift detection** in production: input drift, prediction drift, label drift (the [Part 13 ch.08](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md) Alibi-Detect step closes this); (b) **automatic retraining** triggered by drift OR by SLO breach; (c) **feature store**, Feast or similar, so training and serving use the same feature transformations (otherwise training-serving skew silently degrades the model); (d) **A/B test infrastructure** that ties model version to business KPI (not just ML metrics). The full L3 is a multi-quarter platform investment; the guide gets you to L2 cleanly and lays the L3 bricks.

   </details>

7. **Reflection: name one thing about ML on Kubernetes that genuinely changed the way you think about Kubernetes itself, after Part 12.**
   <details><summary>Show answer</summary>

   Open-ended. Common honest answers: "GPUs as a countable resource showed me that schedulers don't have to be about CPU: extended resources extend cleanly." "Gang scheduling forced me to realize that some workloads need to be 100% admitted or 0%, and that quota-based admission is its own scheduler." "Long-running training with checkpointing taught me that durable state matters even for batch work." "Cost visibility per tenant via labels: once I saw it for ML I wanted it everywhere." "The MLOps loop is the same idea as GitOps but for models: desired state + reconcile applied to a different artifact." The point: ML pushes Kubernetes into corners (GPUs, gangs, long jobs, model artifacts) that crystallize patterns useful far beyond ML.

   </details>

8. **Security: a teammate proposes putting the MLflow admin password in a
   values file, so the chart picks it up on install. Why is that refused, and
   what does this chapter use instead?**
   <details><summary>Show answer</summary>

   A values file is committed to Git, so the password would stay in the
   repository's history for as long as the history exists, and anyone with read
   access could see it. This chapter generates the password with `openssl rand`
   into a Secret, never prints it, and the Deployment reads it through a
   `secretKeyRef`. The config file holds no admin password. Its database URI
   lives in the same Secret. A check is that `git log -p` finds no password and
   that the Pod gets the value from its environment, not from a file in Git.

   </details>

9. **At 25 percent utilisation, what does a million tokens cost for the 8B
   model on one GPU at 4.79 USD an hour, and what does halving the price do?**
   <details><summary>Show answer</summary>

   0.3550 USD per million tokens, the result for utilisation 0.25 in section
   1a. Halving the price halves the cost, to about 0.1775 USD, because the
   price is the top of the formula and nothing else changes. That is also the
   limit of the answer: the 14,991.62 tokens per second are a maximum-load
   figure from NVIDIA's page, and the 25 percent is a what-if, so the result
   is a dated estimate and not a measurement. The script refuses to run
   without any of its inputs, which is how a typed-from-memory number gets
   caught.

   </details>

10. **OpenCost shows `efficiency 0` for a GPU Pod while a DCGM exporter runs.
    Why, and what must the exporter's series carry?**
    <details><summary>Show answer</summary>

    OpenCost reads usage from a series named `DCGM_FI_PROF_GR_ENGINE_ACTIVE`
    that carries `namespace`, `pod` and `container` labels. The stub in 1b
    exports neither the metric nor the labels, so usage is null and
    efficiency is 0. The cost is still charged, because OpenCost's GPU cost
    follows the request: the GPU count times the hours times the price. A
    real dcgm-exporter adds the labels itself through its Kubernetes pod
    mapping. In the lab, a second scrape job mapped the stub's values to the
    two Pods, and the fields filled in with the stub's made-up 0.92 and 0.35.

    A current exporter has a second cause. dcgm-exporter 4.9.0 and later names
    the series `DCGM_FI_PROF_GR_ENGINE_UTIL_RATIO`, and OpenCost v1.121.3
    still queries the old name, so usage stays empty with the labels right. The
    device-info query has the same problem with `DCGM_FI_DEV_DEC_UTIL`, which
    4.9.0 renamed to `DCGM_FI_DEV_DEC_UTIL_RATIO` (not run). A
    relabel rule that renames the series fixes it, as in the lab. That fix was
    not run on a real exporter.

    </details>

11. **Security and cost: a spot Job with `backoffLimit: 2` lost three Pods to
    evictions and failed. Why, and what is the fix?**
    <details><summary>Show answer</summary>

    Each eviction is a Pod failure, and with no `podFailurePolicy` every Pod
    failure counts against `backoffLimit`. Three failures exceed a limit of 2.
    The fix is a `podFailurePolicy` rule with action `Ignore` on the
    `DisruptionTarget` condition, with `restartPolicy: Never` in the Pod
    template. Check that your interruption path sets the condition: a drain
    does, and an abrupt spot reclaim does only once the taint or the Pod
    garbage collection path runs. Evictions then do not use up the budget, and a failure that
    carries no such condition still counts, so a Pod that keeps exceeding its
    own limits still ends the Job. An ignored eviction is not counted, so
    `backoffLimit` no longer bounds the retries, and `activeDeadlineSeconds`
    must stay on the Job. The rule is taught with a drain in
    [01.07 section 4d](../01-core-workloads/07-jobs-and-cronjobs.md#4d-a-drain-does-not-use-up-the-budget).

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.13 "Capacity Planning"**:
  the production basis for the FinOps story (right-sizing, requests vs
  limits, scheduler vs autoscaler interaction), applied here to GPU-
  scarce ML workloads.
- **Rosso et al., _Production Kubernetes_, ch.11 "Building Platform
  Services"** and **ch.16 "Platform Abstractions"**: the production
  basis for the IDP-for-ML thesis (parallel to [Part 11 ch.10](../11-advanced-production-patterns/10-platform-engineering.md)
  for apps).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Capacity Planning***:
  the same patterns the guide opened with, applied to ML's scarce-
  accelerator world.
- **Google Cloud, "MLOps: Continuous delivery and automation pipelines
  in machine learning"** <https://cloud.google.com/architecture/mlops-continuous-delivery-and-automation-pipelines-in-machine-learning>
  (the canonical write-up of the L0/L1/L2 maturity ladder).
- **Microsoft, "MLOps maturity model"**
  <https://learn.microsoft.com/azure/architecture/ai-ml/guide/mlops-maturity-model>
  (the Azure variant, finer-grained: Levels 0-4).
- Kubernetes: **ResourceQuota** <https://kubernetes.io/docs/concepts/policy/resource-quotas/>;
  **Jobs** (`suspend`, `backoffLimit`, `activeDeadlineSeconds`)
  <https://kubernetes.io/docs/concepts/workloads/controllers/job/>;
  **Pod Security Standards** <https://kubernetes.io/docs/concepts/security/pod-security-standards/>.
- **MLflow basic authentication**: the basic HTTP auth page in the MLflow
  repository, <https://github.com/mlflow/mlflow/blob/master/docs/docs/self-hosting/security/basic-http-auth.mdx>,
  and the page as of the 3.3.2 release this chapter first used,
  <https://github.com/mlflow/mlflow/blob/v3.3.2/docs/docs/classic-ml/auth/index.mdx>.
  The uvicorn and Flask mismatch that 3.3.2 had is in
  <https://github.com/mlflow/mlflow/issues/17324>. The `--allowed-hosts` and
  `--disable-security-middleware` options are in `mlflow server --help` of the
  3.18.2 release. The advisories that moved the chapter off 3.17.2:
  [CVE-2026-53995](https://osv.dev/vulnerability/GHSA-wqmh-qccw-pqwf), a path
  traversal in the file store, and
  [CVE-2026-150441](https://osv.dev/vulnerability/GHSA-28fh-3wp4-rx6v), an
  authorization bypass through a trace tag, both fixed in 3.18.0.
- **Karpenter disruption** (the `karpenter.sh/do-not-disrupt` annotation and
  NodePool budgets) <https://karpenter.sh/docs/concepts/disruption/>.
- **OpenCost on-prem pricing and metrics**: the configuration page
  <https://opencost.io/docs/configuration/on-prem> and the metrics page
  <https://opencost.io/docs/integrations/metrics> (`node_gpu_hourly_cost`,
  `node_gpu_count` and `container_gpu_allocation`).
- **OpenCost 1.121.0 inference cost**: the release post
  <https://www.cncf.io/blog/2026/08/05/opencost-1-121-0/> and the inference
  cost note <https://opencost.io/blog/opencost-llmd-inference-cost/>.
- **NVIDIA TensorRT-LLM performance overview**, the source of the throughputs
  in section 1a, last updated September 2025
  <https://nvidia.github.io/TensorRT-LLM/performance/perf-overview.html>.
  **Lambda pricing**, read on the day you need a price because the page has
  no date <https://lambda.com/pricing>.
- **Kubernetes Jobs, pod failure policy**
  <https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-failure-policy>
  and **Pod disruption conditions**
  <https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions>:
  the rule that keeps a spot eviction out of `backoffLimit`.
- **Buying GPU capacity**: EC2 Capacity Blocks for ML
  <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html>,
  GKE flex-start <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dws>
  and the SkyPilot overview <https://docs.skypilot.ai/en/latest/overview.html>.
- **JobSet API** (v1alpha2), with `successPolicy` and `failurePolicy`
  <https://github.com/kubernetes-sigs/jobset/blob/main/api/jobset/v1alpha2/jobset_types.go>.
- Official: **Argo Workflows** <https://argo-workflows.readthedocs.io/>;
  **KServe** <https://kserve.github.io/website/>; **MLflow**
  <https://mlflow.org/docs/latest/>; **OpenCost**
  <https://www.opencost.io/docs/>; **Karpenter**
  <https://karpenter.sh/docs/>; **Backstage**
  <https://backstage.io/docs/>.

[lab-script]: ../examples/security-lab/labs/12-08-cost.sh
[lab-evidence]: ../examples/security-lab/evidence/12-08.txt
