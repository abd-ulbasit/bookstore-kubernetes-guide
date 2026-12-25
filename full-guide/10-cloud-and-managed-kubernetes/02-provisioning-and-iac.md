# 02: Provisioning and infrastructure-as-code

> Standing the *same* managed cluster up three ways and choosing between them:
> the provider CLIs (**`eksctl`** cluster+managed-nodegroup YAML,
> **`gcloud container clusters create`**, **`az aks create`**), **Terraform**
> (cluster + node pool as declarative HCL, **remote state**, modules,
> plan/apply, destroy), and **Cluster API** (clusters *as Kubernetes objects*:
> a **management** cluster reconciling **workload** clusters via
> infrastructure providers, `clusterctl`); managed **node groups/pools** and
> their autoscaling-group wiring, **surge/rolling node upgrades**, reproducible
> **cluster IaC + GitOps-for-clusters**, and **teardown / cost hygiene**; then
> deploying the unchanged Bookstore onto the cluster you provisioned; and
> Terraform at scale: splitting state by blast radius, pinning and promoting
> module versions, and reading what a plan costs.

**Estimated time:** ~45 min read · ~140 min hands-on

**Prerequisites:** [Part 10 ch.01](01-managed-kubernetes-model.md): managed-cluster model this chapter provisions · [Part 07 ch.04](../07-delivery/04-gitops-argocd.md): GitOps pattern extended here to clusters themselves

**You'll know after this:**

- choose between provider CLIs, Terraform, and Cluster API for a given scenario
- author a Terraform module that creates an EKS/GKE/AKS cluster + node pool with
  remote state
- configure managed node-group rolling upgrades safely
- model "clusters as Kubernetes objects" via Cluster API + clusterctl
- tear down a cloud cluster cleanly and confirm nothing is left billing
- split Terraform state by blast radius, pin and promote module versions, and
  read what a plan costs

<!-- tags: cloud, terraform, gitops, day-2, eks, aks -->

## Why this exists

[ch.01](01-managed-kubernetes-model.md) drew the boundary: the provider runs
the control plane, **you own the cluster's existence and its nodes**. "Owning
its existence" raises the question every prior chapter dodged by saying *"a
cluster exists"*: **where did it come from, and can you make an identical one
on demand?** On kind that was `kind create cluster`. On a cloud it is an
infrastructure decision with real failure modes:

1. **The click-ops cluster.** Someone created the prod cluster in the console,
   by hand, eighteen months ago. Nobody can reproduce it; the staging cluster
   drifted from it within a week; "rebuild it in another region for DR" has no
   answer. A cluster you cannot recreate from source is the same anti-pattern
   as the [Part 07 ch.01](../07-delivery/01-packaging-helm.md) "templating with
   `sed`" pile: unversioned, undocumented, un-reviewable infrastructure.
2. **The orphaned bill.** A test cluster, its three node groups, two load
   balancers, and a fistful of EBS volumes outlive the experiment because
   teardown was manual and partial. Cloud Kubernetes makes *creating* spend
   one command and *finding* the spend you forgot a forensic exercise.

The fix is the same idea Parts 06–07 applied to workloads, applied one layer
down to the **cluster itself**: describe it as **code**, version it, review
it, apply it reproducibly, and tear it down by the same code path. This
chapter shows the three mainstream ways to do that for the *same* cluster, the
trade-offs, and how the **unchanged Bookstore** then deploys onto it. The
reference is *Production Kubernetes* (Deployment Models).

> **Scope of this chapter.** No cluster is created on a cloud here. The
> provider and IaC commands are cited to their upstream documentation,
> checked 2026-10-31, and are stated as **cited, not run**, apart from the
> `--workload-pool` expression in step 1 and the lab-cluster checks marked
> (checked 2026-11-04). Those ran against an existing GKE lab cluster
> (**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**). The other facts marked
> (checked 2026-11-04) come from a Docker Hub query, the local `gcloud` help,
> Google's docs or the repo's files, and none of them ran on a cluster. What
> ran locally is named where it appears: the Terraform root module passes
> `terraform fmt`, `terraform init -backend=false` and `terraform validate`,
> and Trivy config scans it. The scale lab in section 2a also ran, on a
> GitHub-hosted runner with no cluster and no cloud account (checked
> 2026-12-18). Run the cloud commands only against clusters you own.
> Placeholders only: `$CLUSTER_NAME`, `your-org`, `123456789012`,
> `us-east-1`, `registry.example.com`.

## Mental model

**Provisioning is "render an infrastructure spec into a cloud control-plane +
node pools", and you choose the renderer on the same axes you chose Helm vs
Kustomize: speed, reproducibility, multi-cloud, and day-2.**

- **Provider CLI (`eksctl` / `gcloud` / `az`)**: the *imperative-with-a-config-file*
  option. Fastest to a cluster, provider-native, a single tool. `eksctl`
  uniquely takes a **declarative cluster YAML** (`ClusterConfig`) so it is
  semi-IaC; `gcloud`/`az` are flag-driven commands (wrap them in scripts for
  repeatability). Best for: a quick cluster, a single cloud, learning.
- **Terraform**: the *declarative, multi-cloud, stateful* option. HCL
  describes the cluster + node pool(s) + VPC + IAM as resources; `terraform
  plan` diffs desired-vs-real; `apply` converges; **state** (in a remote
  backend: S3+DynamoDB / GCS / Azure Blob) is the source of truth; `destroy`
  is exact teardown. **Modules** package a cluster definition for reuse across
  envs/regions. Best for: production, fleets, the same workflow across clouds.
- **Cluster API (CAPI)**: the *Kubernetes-native, reflexive* option. A
  **management cluster** runs controllers that reconcile `Cluster` /
  `MachineDeployment` / `KubeadmControlPlane`-style CRDs into real **workload
  clusters** on an **infrastructure provider** (CAPA for AWS, CAPG for GCP,
  CAPZ for Azure). A cluster becomes *a declarative object you `kubectl
  apply`*, and an upgrade is a field change (the
  [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) idea, made
  literal). Best for: many clusters managed *as Kubernetes*, GitOps-for-clusters.

The unifying picture: an **IaC source** (CLI config / HCL / CAPI CRDs) →
**applied by a tool** → the **cloud provider API** creates a **managed control
plane + node pool(s)** → you point `kubectl` at it → the **portable Bookstore**
deploys on top, *unchanged*. The renderer differs; the cluster, and the app on
it, do not.

The trap: **a node pool is an autoscaling group of *your* VMs.** "Managed node
group" still means EC2/Compute/VMSS instances on your bill, in an
autoscaling group the **cluster autoscaler** ([ch.06](06-node-autoscaling-cost-multicloud.md))
can grow/shrink; provisioning it correctly (size, AZ spread, surge settings)
is your job, not the provider's.

## Threats and controls

| Threat | Control in this chapter | Goes deeper |
|---|---|---|
| Secrets in state. State and plan files hold values in plain text, and `sensitive = true` only hides them from CLI output. | An encrypted, locked backend (`encrypt` and `use_lockfile`) in the root module. Who may read the state bucket is a bucket-policy decision, and a saved plan is handled as a secret. | [14.01](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md), [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| Unpinned providers and modules. A floating version can change the cluster's shape on the next `apply`. | Exact pins in the HCL and a committed `.terraform.lock.hcl` that records the provider hashes. | [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| Drift and unreviewed change. A console edit, or an apply nobody read. | `terraform plan -out` reviewed before `apply`, and a drift check that exits 2 when the plan has changes (step 2). | [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| One shared state for everything. One bad apply, one lock and one read grant cover every environment, and a root that reads another's output with `terraform_remote_state` needs read access to that whole state. | State split by blast radius, one role per root, module sources pinned to a tag, and the state bucket treated as a trust boundary (section 2a). | [14.01](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md), [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| An over-broad provisioning identity. A role that can create or change anything in the account. | No cluster-admin access for the identity that runs Terraform (`enable_cluster_creator_admin_permissions = false`), with named access entries instead (step 2). | [10.03](03-cloud-identity.md), [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) for the pipeline's scoped role |

The public endpoint and the network path to it belong to
[10.04](04-cloud-networking-and-load-balancing.md). The root module below sets
the endpoint private and does not restate that chapter.

## Diagrams

### Diagram A: IaC source → tool → provider API → cluster + node pools (Mermaid)

Three renderers, one outcome. The provider always builds the control plane;
the node pools are the autoscaling-group VMs you own.

```mermaid
flowchart TB
    subgraph src["IaC SOURCE (versioned in Git, reviewed)"]
        cli["eksctl ClusterConfig YAML<br/>(or gcloud/az flags in a script)"]
        tf["Terraform HCL<br/>cluster + node_pool + vpc + iam<br/>(+ remote STATE backend)"]
        capi["Cluster API CRDs<br/>Cluster / MachineDeployment /<br/>KubeadmControlPlane"]
    end
    mgmt["CAPI management cluster<br/>(runs the provider controllers)"]
    papi["Cloud provider API<br/>(AWS / GCP / Azure)"]

    subgraph cluster["MANAGED CLUSTER (the result — identical regardless of renderer)"]
        cp["control plane + etcd<br/>(PROVIDER's — ch.01 boundary)"]
        np1["node pool A (AZ-1)<br/>autoscaling group of YOUR VMs"]
        np2["node pool B (AZ-2)<br/>autoscaling group of YOUR VMs"]
    end
    app["Unchanged Bookstore<br/>kubectl apply -k overlays/{dev|prod}<br/>(only GA APIs — portable)"]

    cli -->|"eksctl create cluster -f / gcloud / az"| papi
    tf  -->|"terraform plan -> apply"| papi
    capi -->|"kubectl apply -> reconciled by"| mgmt --> papi
    papi --> cp
    papi --> np1
    papi --> np2
    cp --> app
    np1 --> app
    np2 --> app
```

### Diagram B: provisioning-tool trade-off (ASCII)

```
 SAME CLUSTER, THREE RENDERERS — pick on speed/repro/multi-cloud/day-2 ──────

  axis              eksctl/gcloud/az      Terraform            Cluster API
  ─────────────────────────────────────────────────────────────────────────
  speed to a        fastest (1 cmd /      medium (write HCL,   slowest (stand
   cluster           1 config file)        plan, apply)         up a mgmt cl.)
  reproducibility   eksctl: good (YAML);  excellent (HCL +     excellent (CRDs
                     gcloud/az: only as    state + plan diff)    in Git, recon-
                     good as your script                         ciled)
  multi-cloud       no (one provider      yes (one workflow,   yes (one API,
   (one workflow)    per tool)             per-cloud provider)   per-cloud infra
                                                                  provider)
  day-2 (upgrade,   provider-native, ok;  declarative, drift   declarative; an
   drift, scale)     state lives in the    detected via plan;    upgrade = edit
                     cloud, not tracked    explicit destroy      a CRD field
  fleet of many     painful (loop the     ok (modules + work-  excellent (it's
   clusters          CLI per cluster)      spaces per cluster)   literally for
                                                                  this)
  who runs it       anyone (a dev)        infra/platform team  a platform team
                                                                  with a mgmt cl.
  teardown          eksctl delete /       terraform destroy    kubectl delete
                     gcloud/az delete      (exact, from state)   cluster <NAME>
  ─────────────────────────────────────────────────────────────────────────
  PICK eksctl/CLI: a quick/learning cluster, one cloud.
  PICK Terraform : production, the same workflow across clouds, a few clusters.
  PICK CAPI      : a FLEET managed as Kubernetes / GitOps-for-clusters.
  ALL THREE produce the same cluster; the UNCHANGED Bookstore runs on any.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds **no workload manifests**. The Bookstore is *unchanged* on a
managed cluster, which is the point of standardising on portable Kubernetes
APIs. The cluster-creation steps are cited, not run, apart from the
`--workload-pool` expression in step 1. Two parts are checked locally: the
Terraform root module and the scale lab in section 2a.

> **Run on GKE 1.37.1-gke.1552000 (2026-11-04):** the `--workload-pool`
> expression in the `gcloud` step below, which expands to
> `<project-id>.svc.id.goog`, the value an existing lab cluster reports as
> its `workloadIdentityConfig.workloadPool`. Three checks marked (checked
> 2026-11-04) also ran against that cluster: `get-credentials` for a zonal
> cluster, the auth plugin entry in the generated kubeconfig, and the dev
> overlay's Ingress (a server dry-run and `kubectl get ingressclass`).

> **Run on a GitHub-hosted runner (2026-12-18):** section 2a, the section after
> step 2, ran [`10-02-scale.sh`](../examples/security-lab/labs/10-02-scale.sh)
> with Terraform 1.14.8. It needed no cluster and no cloud account. Its
> transcript is [`10-02.txt`](../examples/security-lab/evidence/10-02.txt), and
> the transcript header's kind line is generic: the lab made no cluster.

> **Cited, not run.** The `eksctl`, `gcloud`, `az` and `clusterctl`
> behaviour below comes from upstream documentation, checked 2026-10-31.
> The other facts marked (checked 2026-11-04) come from a Docker Hub query,
> the local `gcloud` help, Google's docs or the repo's files, and none of
> them ran on a cluster. Creating a cluster costs money from the first
> minute, so run these steps only in an account you own, with a unique
> cluster name (`$CLUSTER_NAME`), and tear down with step 5.

### 1. Provision the same cluster via the provider CLI

**AWS: `eksctl` with a declarative `ClusterConfig`** (this is semi-IaC: a
versionable YAML, not a pile of flags). Save as `cluster-eks.yaml`:

```yaml
# Cited, not run. Apply with: eksctl create cluster -f cluster-eks.yaml
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: bookstore                 # $CLUSTER_NAME
  region: us-east-1
  version: "1.37"                 # in EKS standard support (checked 2026-10-31)
  tags:
    owner: your-org               # the bill and the orphan sweep find it
vpc:
  clusterEndpoints:
    privateAccess: true           # the API is reachable inside the VPC
    publicAccess: false           # no internet endpoint; the path is 10.04's
availabilityZones: [us-east-1a, us-east-1b, us-east-1c]   # multi-AZ (ch.01)
iam:
  withOIDC: true                  # OIDC provider for IRSA (ch.03); enable before workloads need it
managedNodeGroups:
  - name: ng-stateless
    instanceType: m6i.large
    privateNetworking: true       # nodes in private subnets
    disablePodIMDS: true          # Pods off the host network get no instance metadata (03)
    minSize: 2
    maxSize: 6                    # the autoscaling-group bounds (ch.06)
    desiredCapacity: 3
    availabilityZones: [us-east-1a, us-east-1b, us-east-1c]   # spread the VMs
    volumeSize: 50
    updateConfig:
      maxUnavailablePercentage: 33   # at most a third of nodes out during an
                                     # upgrade; PDBs still gate each eviction
```

```sh
eksctl create cluster -f cluster-eks.yaml
aws eks update-kubeconfig --name $CLUSTER_NAME --region us-east-1
# Run from inside the VPC: the API endpoint is private.
kubectl get nodes -L topology.kubernetes.io/zone
```

**Google, `gcloud` (flag-driven, so wrap it in a script for repeatability):**

```sh
# The commands assume a regional cluster (--region). For a zonal cluster, use
# --zone ZONE in place of --region (see get-credentials below).
# --num-nodes is per zone, so 1 here means 3 nodes in total. --min-nodes and
# --max-nodes are per zone too, so this pool scales between 3 and 9 nodes
# across three zones (checked 2026-11-04).
# --release-channel regular pins the cluster to the Regular channel.
# gcloud also picks Regular when neither a channel nor a version is given
# (checked 2026-11-04).
# Private nodes and a private endpoint give the nodes and the API no public
# IPs (the network design is 04's). Workload Identity is ch.03's.
# Private nodes need outbound access to pull images (checked 2026-11-04):
# add Cloud NAT on the cluster network (see ch.04) or mirror the images,
# otherwise the step 4 pods stay in ImagePullBackOff.
gcloud container clusters create $CLUSTER_NAME \
  --region us-central1 \
  --release-channel regular \
  --num-nodes 1 \
  --machine-type e2-standard-4 \
  --enable-autoscaling --min-nodes 1 --max-nodes 3 \
  --enable-ip-alias \
  --enable-private-nodes \
  --enable-private-endpoint \
  --workload-pool=$(gcloud config get-value project).svc.id.goog
# kubectl needs the GKE auth plugin (checked 2026-11-04). Install it first
# (on apt, `apt-get install google-cloud-cli-gke-gcloud-auth-plugin`):
gcloud components install gke-gcloud-auth-plugin
gcloud container clusters get-credentials $CLUSTER_NAME --region us-central1
# Zonal cluster: use --zone asia-south1-a in place of --region
# (checked 2026-11-04).
# With --enable-private-endpoint, kubectl works only from inside the VPC. For
# access from a laptop, create the cluster with --enable-dns-access and add
# --dns-endpoint to get-credentials (checked 2026-11-04; see the GKE private
# clusters page in Further reading).
```

**Azure, `az aks create`:**

```sh
# Set RG to a resource group name and CLUSTER_NAME to your cluster name.
# List the versions AKS offers in your region, then set AKS_VERSION to one.
az aks get-versions -l eastus -o table
az group create -n $RG -l eastus
# --enable-private-cluster gives the API server a private endpoint. The OIDC
# issuer and the workload identity flag are the Microsoft Entra Workload ID
# switches that ch.03 uses.
az aks create -g $RG -n $CLUSTER_NAME \
  --kubernetes-version "$AKS_VERSION" \
  --node-count 3 --node-vm-size Standard_D4s_v5 \
  --enable-cluster-autoscaler --min-count 2 --max-count 6 \
  --zones 1 2 3 \
  --enable-private-cluster \
  --enable-oidc-issuer --enable-workload-identity
az aks get-credentials -g $RG -n $CLUSTER_NAME
```

### 2. The same cluster as Terraform (declarative, stateful, multi-cloud workflow)

Terraform makes the cluster a reviewable diff with exact teardown. The root
module below is complete. It declares its own variables, pins the Terraform
binary, the AWS provider and the community `terraform-aws-modules/eks` module,
and keeps state in an encrypted, locked S3 backend. Save it as `main.tf` in an
empty directory. Equivalent `google` and `azurerm` roots follow the same shape.

```hcl
terraform {
  # The exact Terraform binary this chapter was checked with.
  required_version = "1.14.8"

  # State holds secrets in plain text, so the backend encrypts it and locks it.
  backend "s3" {
    bucket       = "your-org-tf-state"
    key          = "bookstore/eks.tfstate"
    region       = "us-east-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:us-east-1:123456789012:key/your-state-key-id"
    use_lockfile = true # S3 lock file; DynamoDB locking is deprecated
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.71.0" # exact pin; .terraform.lock.hcl records the hashes
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      owner = var.owner
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "owner" {
  type        = string
  description = "The team accountable for the cluster and its bill"
}

variable "cluster_name" {
  type = string
}

variable "cluster_version" {
  type        = string
  default     = "1.37"
  description = "An EKS minor version in standard support"
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "Private subnets, one or more per Availability Zone"
}

variable "admin_role_arn" {
  type        = string
  description = "The IAM role that administers the cluster, for example an IAM Identity Center admin role"
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.29.0"

  name               = var.cluster_name
  kubernetes_version = var.cluster_version
  vpc_id             = var.vpc_id
  subnet_ids         = var.private_subnet_ids

  # Private API endpoint: the control plane is not reachable from the internet.
  endpoint_public_access = false

  # The identity that runs Terraform gets no cluster-admin access entry.
  # The named admin role below gets access instead.
  enable_cluster_creator_admin_permissions = false

  # Named access: the admin role gets the EKS cluster-admin access policy.
  access_entries = {
    admin = {
      principal_arn = var.admin_role_arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  # Creates the OIDC provider that IAM roles for ServiceAccounts need.
  enable_irsa = true

  eks_managed_node_groups = {
    stateless = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["m6i.large"]
      min_size       = 2
      max_size       = 6
      desired_size   = 3

      update_config = {
        max_unavailable_percentage = 33
      }

      # The module's defaults, written out for review: IMDSv2 is required and
      # the hop limit is 1, so a Pod cannot reach the node role's credentials
      # through instance metadata (03 explains what this blocks).
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }
    }
  }
}

output "cluster_name" {
  value = module.eks.cluster_name
}
```

These checks need no cloud account. This chapter ran them on 2026-10-31 with
Terraform 1.14.8 and Trivy 0.76.1:

```sh
terraform fmt -check                  # formatting is part of review
terraform init -backend=false         # pinned providers and module, no state
terraform validate                    # pure HCL check
trivy config --tf-exclude-downloaded-modules --skip-dirs .terraform \
  --severity HIGH,CRITICAL .
```

`fmt` and `validate` report no problems, and the root module scan is clean.
The `--skip-dirs .terraform` flag matters. After `init`, the downloaded module
ships example Kubernetes manifests under `.terraform/modules/eks/examples`.
Trivy reads those as YAML, so without the flag it reports HIGH findings
(KSV-0014 and KSV-0118) on an example Deployment that the root module does not
contain. Scan the downloaded module separately, skipping only its examples:

```sh
trivy config --skip-dirs .terraform/modules/eks/examples --severity HIGH,CRITICAL .
```

That scan reports one CRITICAL, AWS-0104, on the module's node security group
rule, which allows all egress to `0.0.0.0/0`. The module creates that rule by
default ([AVD-AWS-0104](https://avd.aquasec.com/misconfig/aws-0104)).
Restricting node egress depends on how nodes reach the image registry and AWS
APIs, which is the design in
[14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md). Until
you make that choice, accept the finding on purpose: put it in your exceptions
registry with its reason, its chapter and an expiry within 12 months, and
remove the entry when the egress design is in place.

**This root module is a self-contained illustration, and it is not the
platform tree.** It pins `terraform-aws-modules/eks` at 21.29.0, which takes
the v21 input names (`name`, `kubernetes_version`, `endpoint_public_access`)
and needs AWS provider 6.59 or later, so the root pins provider 6.71.0. The
platform tree of Part 14,
[`examples/bookstore-platform/terraform`](../examples/bookstore-platform/terraform/eks.tf),
pins the module at `~> 20.31` and uses the v20 names (`cluster_name`,
`cluster_version`, `cluster_endpoint_public_access`). It stays on v20 on
purpose. Module 20.37.2 needs a provider below 6.0, and that tree pins the
provider at `~> 5.95` and uses the module's Karpenter sub-module at the same
v20 line. [14.03](../14-eks-in-production-a-to-z/03-eks-addon-management.md)
cites 20.37.2 for its add-on ordering. Moving the tree to v21 changes the
provider major, the input names and the sub-module together, and the check
that counts is a plan against a real account, which this chapter did not run.
So do not copy input names from one to the other.

The cloud steps follow. They are cited, not run:

```sh
terraform init                        # configures the S3 backend
terraform plan -out tf.plan           # the reviewable diff: desired vs real
terraform apply tf.plan               # applies exactly the plan you reviewed
terraform plan -detailed-exitcode -input=false  # scheduled drift check: 0 none, 2 drift, 1 error
aws eks update-kubeconfig --name $CLUSTER_NAME --region us-east-1
```

Four things in the file are the controls. The backend encrypts state with
`encrypt` and locks it with `use_lockfile`. `dynamodb_table` is deprecated, so
the chapter does not use it ([S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3)).
Values in state are stored in plain text whatever the variables say.
`sensitive = true` hides them from CLI output and logs, but Terraform still
writes them to state and plan files ([sensitive data in state](https://developer.hashicorp.com/terraform/language/state/sensitive-data)),
so the bucket and any saved plan need the same access rules. The provider and
module pins are exact, and `terraform init` writes `.terraform.lock.hcl`, which
you commit so every run gets the same provider hashes. The module sets
`endpoint_public_access = false`, so the control plane is reachable only from
inside the VPC. The `kubectl` steps below run from a host there. Without an
access entry the cluster has no Kubernetes admin principal, so those steps fail
with Unauthorized. `admin_role_arn` names the role that gets access.

`terraform plan` is the cluster-level analogue of `helm diff` / `kubectl
--dry-run`: **review the infrastructure change before it happens**. The checks
above run in CI with `terraform init -backend=false`, so the HCL is verified
before anyone can apply it.

### 2a. Terraform at scale: split the state, version the modules, count the plan

Step 2 builds one cluster from one root module. With several environments the
questions change. How many states should there be? How does a module change
reach each environment? What does a plan cost? This step answers them with a
lab that needs no cluster and no cloud account. It builds 90 stand-in services
as Terraform roots and measures them.

**Run it with its script.** The blocks of section 2a show what
[labs/10-02-scale.sh](../examples/security-lab/labs/10-02-scale.sh) runs, so
do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-02-scale.sh`.

#### Lab header

- **Tier:** A, with cluster=none. The lab builds no cluster, no container and
  no cloud account. The script makes one temporary directory and deletes it.
  It uses the network only to download Terraform and two providers. Run it
  only on a machine you own.
- **Script:** [`10-02-scale.sh`][script]. It needs `curl`, `git`, `unzip`,
  `jq` and `python3`. To run it on a GitHub-hosted runner:

  ```sh
  gh workflow run lab-on-runner.yml -f script=10-02-scale -f cluster=none \
    -f chapter=10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md
  ```

- **Versions:** Terraform 1.14.8, the pin of step 2, checked against the
  SHA-256 that HashiCorp publishes beside the release. Providers
  `hashicorp/external` 2.4.2 and `hashicorp/local` 2.9.1, both exact. The
  providers are pinned by version only. The lab does not commit a lock file.
  The newest Terraform release on 2026-12-18 was 1.17.3. The lab keeps the
  chapter's pin, and nothing it shows depends on the version.
- **Where it ran:** a GitHub-hosted runner (Linux amd64, 4 vCPU, about 16 GiB),
  on 2026-12-18, as [run 50325857102][run] (attempt 1). It was the fourth
  harness run. The first two passed and the script was improved between them.
  The third passed, but its recording had one garbled timing line (`real
  1.:00s`), so the lab ran again with no change. The script took about 2
  minutes 15 seconds, exited 0 and reported 0 failed checks.
- **Evidence:** [`evidence/10-02.txt`][evidence]. Its header says "a kind
  cluster of 0 nodes". That line is the generic header: this lab made no
  cluster. The transcript's steps are lettered 2a to 2h, and this chapter
  calls them lab steps, so "lab step 2d" is the transcript's `## step 2d`.
- **Footprint:** a peak of 97 MiB of memory for a plan of all 90 services,
  about 164 MiB of disk in all (about 35 MiB of it the provider cache), and no
  containers. The memory pressure averages were 0.00.
- **What is modelled:** each service is one `terraform_data`, one
  `local_file` and one `data.external`. The `data.external` runs `sleep 0.5`
  to stand in for one provider API read. Read every time in this step as a
  ratio, not as cloud latency. State is local ([local backend][local-backend])
  only because the lab has no account. [14.01][ch-14-01] covers the remote
  backend.

Lab step 2a downloads Terraform, compares the zip with the pin and with
HashiCorp's published `SHA256SUMS`, and stops on a mismatch:

<!-- gate: output -->
```text
terraform 1.14.8: sha256 56a5d12f47cbc1c6... matches the pin and the published file
```

```sh
terraform version; git --version | cut -d' ' -f1-3
```

<!-- gate: output -->
```text
Terraform v1.14.8
on linux_amd64
git version 2.56.1
```

The script has two helpers, used in the blocks below. `bench` runs a command
three times and prints each wall time. `refreshed` counts the objects a plan
read:

```sh
bench() {
  local i; TIMEFORMAT='real %3Rs'
  for i in 1 2 3; do { time "$@" >/dev/null 2>&1; } 2>&1; done
}
refreshed() { terraform plan "$@" 2>&1 | grep -cE 'Refreshing state|Read complete'; }
```

#### Split the state by blast radius

The first estate is one root, `mono`, that calls the service module 90 times
(3 environments of 30). Lab step 2c applies it and counts what the one state
holds:

```sh
cd mono && terraform init | grep -E 'Initializing|Installing|Terraform has been'
terraform apply -auto-approve | grep '^Apply complete'
terraform state list | wc -l | sed 's/^ *//; s/$/ objects in one state/'
echo "state file: $(wc -c < terraform.tfstate | tr -d ' ') bytes"
```

<!-- gate: output -->
```text
# ...
Apply complete! Resources: 181 added, 0 changed, 0 destroyed.
271 objects in one state
state file: 337239 bytes
```

That is 181 managed resources and 90 data sources in one file. Every plan,
apply and lock in `mono` touches it. Lab step 2e builds the same 90 services as
four roots: `shared`, and `dev`, `staging` and `prod`, each with its own state.
Each environment root reads the shared output with
[`terraform_remote_state`][remote-state]. This is an excerpt of what the script
writes for `dev`:

```hcl
data "terraform_remote_state" "shared" {
  backend = "local"
  config  = { path = "../shared/terraform.tfstate" }
}

module "service" {
  source   = "git::file://<work>/registry/service?ref=v1.0.0"
  for_each = toset([for i in range(1, 31) : format("svc%02d", i)])
  name     = "${data.terraform_remote_state.shared.outputs.org}-${each.key}"
  env      = "dev"
  # latency and out_dir omitted
}
```

A no-change plan in `dev` reads 92 objects: its 30 services, three objects per
service, and the one `terraform_data` gate that every root carries, plus the
shared state. Compare 271 in `mono`:

```sh
cd split/dev
echo "objects read per plan in dev: $(refreshed)"
bench terraform plan
terraform plan | grep -E '^(Plan:|No changes)'
```

<!-- gate: output -->
```text
objects read per plan in dev: 92
real 1.932s
real 1.916s
real 1.901s
No changes. Your infrastructure matches the configuration.
```

Splitting also changes who can read what. The `shared` root exposes one
output, `org`, and holds two resources. The consumer's `terraform_remote_state`
reads the producer's state file, not only its output:

```sh
cd split
echo "the shared state exposes: $(jq -c '.outputs | keys' shared/terraform.tfstate); the file holds $(jq '.resources | length' shared/terraform.tfstate) resource(s) and every field of them"
for d in dev staging prod; do echo "$d: $(jq '.resources | length' $d/terraform.tfstate) state entries"; done
```

<!-- gate: output -->
```text
the shared state exposes: ["org"]; the file holds 2 resource(s) and every field of them
dev: 92 state entries
staging: 92 state entries
prod: 92 state entries
```

The Terraform docs say the user of `terraform_remote_state` "must have access
to the entire state snapshot", that only root-level outputs are exposed to
the configuration, and that the data source is the wrong tool when resources
work with data you consider sensitive. For HCP Terraform or Terraform
Enterprise the page recommends the `tfe_outputs` data source
([checked 2026-12-18][remote-state]). Its first recommendation is wider: when
possible, publish the data "explicitly" to "a separate location instead of
accessing it via remote state", which lets you "apply different access
controls for shared information and state snapshots". The page pairs a
resource that publishes with a data source that reads, for example in Amazon
S3 (`aws_s3_object`) or SSM Parameter Store (`aws_ssm_parameter`). A consumer
that reads such a value needs no read access to the producer's state. The
consequence is a security decision, not a style one. A consumer root needs
read access to the producer's state, so the state bucket is part of the
trust boundary. Keep secrets out of the root whose state others read, and give
each consumer read access to that one state only, or publish the few values it
needs to a separate store. The lab reads a local file, and `tfe_outputs`,
published values and a remote backend were not run.

The other cost of one shared state is its lock. In lab step 2f an apply holds
the `mono` lock (the gate resource sleeps 8 seconds), and a second plan in the
same root is refused. This failure is deliberate:

```sh
cd mono && (terraform apply -auto-approve -var gate=1 >/dev/null 2>&1 &)
sleep 4
echo "--- plan in the same root while that apply runs (deliberate: expected to fail)"
terraform plan -var gate=1 2>&1 | grep -E 'Error acquiring|Path:|Operation:|Version:'
echo "--- wait for the lock, then plan"
terraform plan -var gate=1 -lock-timeout=60s | grep -E '^(Plan:|No changes)'
```

<!-- gate: output -->
```text
--- plan in the same root while that apply runs (deliberate: expected to fail)
Error: Error acquiring the state lock
  Path:      terraform.tfstate
  Operation: OperationTypeApply
  Version:   1.14.8
--- wait for the lock, then plan
No changes. Your infrastructure matches the configuration.
```

With `-lock-timeout=60s` the second plan waits for the lock and then reports no
changes. In the split estate the same situation does not arise across roots: a
plan in `prod` runs while `dev` holds its own lock.

Real estates rarely start from nothing: the usual job is to split an existing
monolith state without destroying and recreating anything. The lab builds the
split from scratch and did not run a migration across states, so the routes
below are cited, not run, except `moved` and `import`, which 10.07 ran inside
one state. The Terraform docs describe these routes:

- `terraform state mv` renames or moves an address in state. The page warns
  that by default Terraform reads a renamed or moved resource configuration as
  "a request to delete the old object and create a new object at the new
  address", and that
  in a team nobody should change anything between your configuration edit and
  the `state mv`, or someone can plan a destroy and create. It lists `-state`
  and `-state-out` only as legacy options for local state
  ([state mv][state-mv]).
- A `removed` block with `lifecycle { destroy = false }` drops an object from
  one root's state without destroying it ([removed][removed]).
- An `import` block, with a matching `resource` block, brings an existing
  object into a root's state on `apply`. [10.07][ch-10-07] ran it, steps 8 and
  9 of its Part 5 ([import][import]).
- A `moved` block updates an address inside one configuration without
  destroying the object. [10.07][ch-10-07] ran it, step 7 of its Part 5. The
  refactoring page does not address moving objects between separate states
  ([refactoring][refactoring]).

Whichever route you pick, finish with a plan in both the old and the new root
and expect no changes before anyone applies. [14.01][ch-14-01] has the table
of state commands.

```sh
(cd split/dev && terraform apply -auto-approve -var gate=1 >/dev/null 2>&1 &)
sleep 4
echo "--- apply running in dev; plan in prod:"
cd split/prod && terraform plan | grep -E '^(Plan:|No changes)'
echo "--- wait for dev, then put its gate back (one replaced object):"
cd ../dev && terraform apply -auto-approve -lock-timeout=60s | grep '^Apply complete'
```

<!-- gate: output -->
```text
--- apply running in dev; plan in prod:
No changes. Your infrastructure matches the configuration.
--- wait for dev, then put its gate back (one replaced object):
Apply complete! Resources: 1 added, 0 changed, 1 destroyed.
```

Split on three things, and write the split down in the repository:

- **Rate of change.** Keep what changes weekly apart from what changes twice a
  year, so a plan of the fast root never waits on the slow root's lock.
- **Credentials.** A root with production credentials gets its own state and
  its own role, so a dev run cannot read or lock it.
- **Blast radius.** One bad apply reaches only the objects in its state, so
  keep each state small enough to review.

A split has a cost: a change that crosses roots needs an output, and each
output is a read across a trust boundary. CLI workspaces are not the tool for
this split. The [Terraform docs][workspaces] say they are "not appropriate for
system decomposition or deployments requiring separate credentials and access
controls". Use them for copies of one configuration. [14.01][ch-14-01] compares
workspaces, Terragrunt and separate root modules, and [14.07][ch-14-07] covers
running each root in CI and on a schedule.

#### What a plan costs

Lab step 2d measures a plan in `mono` with nothing to change:

```sh
cd mono
echo "objects read per plan: $(refreshed)"
bench terraform plan
```

<!-- gate: output -->
```text
objects read per plan: 271
real 5.167s
real 5.205s
real 5.190s
```

The plan reads all 271 objects and takes about 5.2 seconds. Now the same plan
with `-refresh=false`, and with `-parallelism=30` (the default is 10):

```sh
cd mono
echo "objects read with -refresh=false (managed resources are skipped, data sources are not): $(refreshed -refresh=false)"
bench terraform plan -refresh=false
echo "with -parallelism=30 (default 10):"
bench terraform plan -parallelism=30
```

<!-- gate: output -->
```text
objects read with -refresh=false (managed resources are skipped, data sources are not): 90
real 5.111s
real 5.059s
real 5.117s
with -parallelism=30 (default 10):
real 2.199s
real 2.215s
real 2.194s
```

`-refresh=false` cut the objects read from 271 to 90, and the time did not
move. The flag skips the 181 managed resources. It does not skip the 90 data
sources. The [plan docs][plan] describe the flag as disabling the
synchronisation of state with remote objects, and the [data source
docs][data-sources] say Terraform queries data sources while it plans. So the
90 `data.external` reads still run. Ten at a time, 90 reads of half a second
take 4.5 of the 5.2 seconds, which accounts for the flat time. The managed
resources here are a `terraform_data` and a `local_file`, which make no API
call, so skipping them saves almost nothing in the lab. With `-parallelism=30`
the same reads run 30 at a time and the plan takes 2.2 seconds. Parallelism
raises the number of concurrent API calls, so raise it with the provider's rate
limit in view.

The `dev` root reads 92 objects and takes 1.9 seconds (lab step 2e). A plan's
time follows the size of its root, so a smaller root is the first lever,
before any flag.

Arithmetic, not run: the [state docs][purpose] say the round trip for each
resource in a large estate is "hundreds of milliseconds". At 0.3 seconds per
read, 181 managed reads at the default parallelism of 10 come to about 5.4
seconds per plan. That is the part `-refresh=false` removes on a real estate,
and the lab does not measure it.

The flag has a price. It makes Terraform ignore changes made outside it, so a
plan with the flag can report no changes while the cloud has drifted. Run the
scheduled drift check without it. The plan docs also advise against `-target`
for routine operations and keep it for "exceptional circumstances only, such as
recovering from mistakes". Audit the `data` blocks of a root before you reach
for either flag.

#### Version the modules

Lab step 2g tags the service module `v1.0.0`, then adds an `owner` label and
tags `v1.1.0`. A git module source pins with `?ref=`, which takes "any value
supported by the git checkout command, such as a branch, SHA-1 hash, or tag".
Without it Terraform uses the default branch of the repository ([module
sources][sources], checked 2026-12-18). The documented form is
`git::https://example.com/vpc.git?ref=v1.2.0`. The lab uses the same form with
a local `git::file://` path.

In the one-root estate the bump is one change for everything. The lab bumps
the ref in a copy of `mono`:

```sh
cp -R mono mono-bump && cd mono-bump && sed -i.bak 's/ref=v1.0.0/ref=v1.1.0/' main.tf && rm main.tf.bak
terraform init | grep -E 'Downloading'
terraform plan -var gate=1 | grep -E '^(Plan:|No changes)'
cd .. && rm -rf mono-bump
```

<!-- gate: output -->
```text
Downloading git::file://<work>/registry/service?ref=v1.1.0 for service...
Plan: 90 to add, 0 to change, 90 to destroy.
```

All 90 services share one state and one configuration, so the ref change
reaches all three environments at once: 90 replacements in one plan. The
split estate has one root per environment, each with its own ref. The lab
moves `dev` first, then reads the source each root recorded in
`.terraform/modules/modules.json`:

```sh
cd split
sed -i.bak 's/ref=v1.0.0/ref=v1.1.0/' dev/main.tf && rm dev/main.tf.bak
(cd dev && terraform init | grep -E 'Downloading|has been')
for e in dev staging prod; do echo "$e: $(jq -r '.Modules[] | select(.Key != "") | .Source' $e/.terraform/modules/modules.json | sed 's#.*registry/service##' | sort -u | tr '\n' ' ')"; done
```

<!-- gate: output -->
```text
Downloading git::file://<work>/registry/service?ref=v1.1.0 for service...
Terraform has been successfully initialized!
dev: ?ref=v1.1.0 
staging: ?ref=v1.0.0 
prod: ?ref=v1.0.0 
```

The plans show the same split:

```sh
cd split
for e in dev staging prod; do echo "$e: $(cd $e && terraform plan | grep -E '^(Plan:|No changes)')"; done
```

<!-- gate: output -->
```text
dev: Plan: 30 to add, 0 to change, 30 to destroy.
staging: No changes. Your infrastructure matches the configuration.
prod: No changes. Your infrastructure matches the configuration.
```

Promotion is then a one-line diff per environment, reviewed on its own:
change `dev` first, apply, watch, then `staging`, then `prod`.

A floating ref changes what a root applies with no change to the root. The
lab copies `prod` with its state, removes `.terraform`, sets `ref=main` and
runs a fresh `init`. This step is deliberate:

```sh
cd split && mkdir floating && cp -R prod/. floating/ && rm -rf floating/.terraform
sed -i.bak 's/ref=v1.0.0/ref=main/' floating/main.tf && rm floating/main.tf.bak
cd floating && terraform init | grep -E 'Downloading|has been'
terraform plan | grep -E '^(Plan:|No changes)'
```

<!-- gate: output -->
```text
Downloading git::file://<work>/registry/service?ref=main for service...
Terraform has been successfully initialized!
Plan: 30 to add, 0 to change, 30 to destroy.
```

The copy of `prod` plans 30 adds and 30 destroys because `main` has moved on
to the `v1.1.0` commit. Its own files did not change. A clean checkout on
another day gives a different answer. Pin a tag, as in `ref=v1.0.0`, never
`ref=main`.

The provider lock file does not cover module sources, so the `ref` is the only
pin on a module. A commit SHA is immutable. A tag is only as safe as the
repository's tag protection, because a tag can be moved or force-pushed. A
floating ref bites on the first clean `init`, which is what every CI run does:
in a directory that is already initialised Terraform does not fetch a branch
again until a fresh `init` or `init -upgrade`. That is why the lab removes
`.terraform` before the step above.

The module block's `version` argument is the registry form of the same pin.
It works only for modules listed in a registry, and a module from a local path
does not support it ([module block][module-block], checked 2026-12-18). The
Quick Reference's `terraform-aws-modules/eks` pin uses it. The lab has no
registry, so the constraint form was not run. The exact-pin rule in
[Production notes](#production-notes) and the update tooling in
[18.05][ch-18-05] apply to both forms.

#### Stacks, Terragrunt and OpenTofu

The lab ran plain roots. The other three options below are cited from
upstream documentation, checked 2026-12-18, and were not run. Terraform 1.6.0
and later are under the Business Source License, with IBM as licensor
([LICENSE][license]).

| Option | Unit of work | Runs on | State | Licence or cost | Here |
|---|---|---|---|---|---|
| Plain roots | a directory with a backend | Terraform 1.14.8 CLI | one per root | BUSL (1.6.0 and later) | run, lab steps 2c to 2g |
| Terraform Stacks | components and deployments | HCP Terraform (per the Stacks page) | isolated per deployment | counts toward resources under management | cited |
| Terragrunt v1.2.4 (2026-12-03) | units and stacks | OpenTofu or Terraform CLI | one generated backend block per unit | MIT | cited |
| OpenTofu v1.13.12 (2026-12-17) | as Terraform | OpenTofu CLI | encrypted at rest on request | MPL-2.0 | cited |

- **Terraform Stacks** are "a powerful configuration layer in HCP Terraform",
  built from components (`.tfcomponent.hcl`, each pointing at a module) and
  deployments (`.tfdeploy.hcl`, each with isolated state). They were announced
  as generally available on 2025-09-25 for all new HCP Terraform plans. The
  Stacks page limits a Stack to 20 deployments, 100 components and 10,000
  resources, and Stacks are not available on legacy team plans
  ([Stacks][stacks], [GA note][stacks-ga], [announcement][hashiconf]). The page
  does not say whether Stacks run outside HCP Terraform, so this chapter does
  not say they cannot.
- **Terragrunt** wraps OpenTofu or Terraform. `run --all` walks a dependency
  graph of units, and for `apply` and `destroy` it adds `-auto-approve` for
  you. `run --all plan` can fail on a dependency that was never applied,
  because its outputs cannot be resolved, unless mock outputs are set.
  Explicit stacks are defined in `terragrunt.stack.hcl`. One `generate
  "backend"` block with `path_relative_to_include()` gives each unit its own
  state key ([run][tg-run], [stacks][tg-stacks], [state backend][tg-backend]).
- **OpenTofu** encrypts state and plan files at rest, with key providers such
  as AWS KMS or OpenBao. It does not protect values from the person who runs
  `tofu`. Its documentation does not name the release that added encryption,
  so this chapter does not either ([state encryption][tofu-enc]).

Which one? [14.01][ch-14-01] gives the rule for Terragrunt. An HCP Terraform
shop that wants one deployment per environment, each with its own state, gets
that shape from Stacks.

Writing a module that others consume, running it under OpenTofu, and reading
the same bucket in Pulumi and AWS CDK are [10.09][ch-10-09]. `terraform test`
with a mock provider is [10.07 Part 3][ch-10-07-p3].

#### Cited, not run

These claims come from upstream documentation, checked 2026-12-18. No lab
step ran them:

- Terraform Stacks. They need an HCP Terraform organisation, and the lab has
  no account.
- Terragrunt `run --all` and `terragrunt.stack.hcl`, and generated backends.
- OpenTofu and its state encryption.
- Registry module `version` constraints and a private registry. The lab has no
  registry.
- `terraform_remote_state` against a remote backend, and `tfe_outputs`. Both
  need an account. The lab reads a local file.
- Atlantis and Spacelift. [14.07][ch-14-07] already covers them.
- Splitting an existing state: `state mv` across two states, a `removed`
  block with `destroy = false`, and the cross-state move as a whole. The lab
  never migrates a state. [10.07][ch-10-07] ran `moved` and `import` blocks
  inside one state.
- Publishing shared values to a separate store, in place of
  `terraform_remote_state`.

[script]: ../examples/security-lab/labs/10-02-scale.sh
[evidence]: ../examples/security-lab/evidence/10-02.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50325857102
[ch-14-01]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[ch-10-07]: 07-iac-scanning-and-cloud-iam-guardrails.md
[ch-10-07-p3]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-3-terraform-test-with-a-mock-provider
[ch-10-09]: 09-terraform-modules-and-node-images.md
[local-backend]: https://developer.hashicorp.com/terraform/language/backend/local
[ch-14-07]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[ch-18-05]: ../18-devsecops-practice/05-dependency-attacks-and-update-automation.md
[remote-state]: https://developer.hashicorp.com/terraform/language/state/remote-state-data
[workspaces]: https://developer.hashicorp.com/terraform/language/state/workspaces
[plan]: https://developer.hashicorp.com/terraform/cli/commands/plan
[data-sources]: https://developer.hashicorp.com/terraform/language/data-sources
[purpose]: https://developer.hashicorp.com/terraform/language/state/purpose
[sources]: https://developer.hashicorp.com/terraform/language/modules/sources
[module-block]: https://developer.hashicorp.com/terraform/language/block/module
[license]: https://raw.githubusercontent.com/hashicorp/terraform/main/LICENSE
[stacks]: https://developer.hashicorp.com/terraform/language/stacks
[stacks-ga]: https://developer.hashicorp.com/terraform/language/stacks/update-GA
[hashiconf]: https://www.hashicorp.com/blog/scale-infrastructure-with-new-terraform-and-packer-features-at-hashiconf-2025
[tg-run]: https://docs.terragrunt.com/reference/cli/commands/run/
[tg-stacks]: https://docs.terragrunt.com/features/stacks/
[tg-backend]: https://docs.terragrunt.com/features/state-backend/
[tofu-enc]: https://opentofu.org/docs/language/state/encryption/
[state-mv]: https://developer.hashicorp.com/terraform/cli/commands/state/mv
[removed]: https://developer.hashicorp.com/terraform/language/block/removed
[import]: https://developer.hashicorp.com/terraform/language/import
[refactoring]: https://developer.hashicorp.com/terraform/language/modules/develop/refactoring

### 3. The same cluster as a Cluster API object (clusters as Kubernetes)

CAPI inverts it: a **management cluster** (often a small kind/managed cluster)
runs controllers; a **workload cluster** is a `kubectl apply`. The
[Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) "an upgrade is
a declarative version bump" becomes literal here.

Cited, not run. The AWS quick start needs the infrastructure provider's
credentials bootstrap, and these variables before it generates a cluster:
`AWS_REGION`, `AWS_SSH_KEY_NAME`, `AWS_CONTROL_PLANE_MACHINE_TYPE` and
`AWS_NODE_MACHINE_TYPE`. See the [Cluster API quick start](https://cluster-api.sigs.k8s.io/user/quick-start),
checked 2026-10-31.

```sh
# On the MANAGEMENT cluster: initialise CAPI and the AWS provider.
clusterctl init --infrastructure aws

# Generate a WORKLOAD cluster manifest, then apply it like any object. The
# version is the quick start's example; pick one your provider supports.
clusterctl generate cluster bookstore \
  --kubernetes-version v1.37.0 \
  --control-plane-machine-count 3 \
  --worker-machine-count 3 > workload-cluster.yaml
kubectl apply -f workload-cluster.yaml      # controllers reconcile -> a real cluster
clusterctl describe cluster bookstore       # watch it converge
clusterctl get kubeconfig bookstore > bookstore.kubeconfig
```

A `Cluster` + `MachineDeployment` + a control-plane object are now Kubernetes
resources; **GitOps-for-clusters** is then Argo CD/Flux
([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)) watching a repo of these
CRDs: the cluster fleet reconciled exactly as the Bookstore is.

### 4. Deploy the unchanged Bookstore onto the provisioned cluster

The point of the whole guide: **the app does not change.** Once `kubectl`
targets the managed cluster (any of the three paths above), the Bookstore
deploys with the *same* manifests Parts 00–09 built:

```sh
# kubectl context now points at the MANAGED cluster (step 1, 2 or 3).
# The prod overlay pins registry.example.com images. Push the Bookstore images
# to your registry first, then point the overlay at them with
# `kustomize edit set image` (see the kustomize README). The dev overlay
# assumes images loaded locally (for example kind load), so it fits a local
# rehearsal. The dev images are not on Docker Hub (checked 2026-11-04), so on
# GKE push them to Artifact Registry and point the dev overlay at them first.
# AR_LOCATION is a region, for example us-central1.
gcloud services enable artifactregistry.googleapis.com
gcloud artifacts repositories create bookstore --repository-format=docker \
  --location=$AR_LOCATION
gcloud auth configure-docker $AR_LOCATION-docker.pkg.dev
AR=$AR_LOCATION-docker.pkg.dev/$(gcloud config get-value project)/bookstore
# Build amd64 images: GKE e2 nodes are x86-64, and an Apple silicon Mac builds
# arm64 by default.
for s in catalog orders payments-worker storefront; do
  docker build --platform linux/amd64 -t $AR/$s:dev examples/bookstore/app/$s
  docker push $AR/$s:dev
done
(cd examples/bookstore/kustomize/overlays/dev && kustomize edit set image \
  bookstore/catalog=$AR/catalog:dev bookstore/orders=$AR/orders:dev \
  bookstore/payments-worker=$AR/payments-worker:dev \
  bookstore/storefront=$AR/storefront:dev)
# That edits the tracked overlays/dev/kustomization.yaml. Restore it after
# teardown (git checkout -- that file) or the kind rehearsal pulls from AR.
kubectl apply -k examples/bookstore/kustomize/overlays/dev
kubectl get pods -n bookstore -w
# A real cluster also needs a StorageClass for postgres (ch.05), a load balancer
# or Ingress for storefront (ch.04), and cloud IAM for any tier that uses a
# bucket (ch.03). The dev Ingress sets ingressClassName: traefik, so it needs
# a Traefik controller. Without one, the server accepts the Ingress (a server
# dry-run, checked 2026-11-04) but nothing routes traffic for it: an Ingress
# does nothing until a controller satisfies it. The workload itself does not
# change.
```

> **Scope.** The dev overlay renders the same Bookstore on any cluster, and the
> repo's `validate-kustomize` target asserts its manifest count. It hard-codes
> the namespace `bookstore` in its manifests, because the database DSN and the
> service DNS names depend on that name. This chapter's own checks did not apply
> it to a shared lab cluster. Rehearse the apply on a local kind cluster. The
> manifests are identical on the managed cluster, and that is the deliverable.

### 5. Teardown and cost hygiene (the step people skip, and regret)

A cloud cluster bills from minute one. Tear it down by the **same code path**
that created it:

```sh
# eksctl: deletes the cluster, node groups, AND the CFN-managed VPC/IAM:
eksctl delete cluster --name $CLUSTER_NAME --region us-east-1
# gcloud / az equivalents. The gcloud lines assume a regional cluster; for a
# zonal one, use --zone ZONE in place of --region.
gcloud container clusters list        # check the cluster is listed first
gcloud container clusters delete $CLUSTER_NAME --region us-central1
az aks delete -g $RG -n $CLUSTER_NAME --yes ; az group delete -n $RG --yes
# Terraform: exact, state-driven teardown (removes EXACTLY what it created):
terraform destroy
# Cluster API: the cluster is an object — deleting it deletes the infra:
kubectl delete cluster bookstore        # CAPI controllers tear down the cloud infra

# THEN sweep the orphans IaC/CLI may NOT remove (the bill that outlives you):
#  • LoadBalancer Services -> cloud LBs (ch.04): `kubectl delete svc` BEFORE
#    deleting the cluster, or the LB and its public IP leak (EIP on AWS,
#    external IP address on GCP).
#  • Retain-policy PVs -> EBS/PD/Azure disks (ch.05) survive on purpose.
#  • Snapshots, NAT gateways, unattached EIPs. Confirm in the cloud console /
#    `aws elbv2 describe-load-balancers` / cost explorer.
#  • GCP sweep: `gcloud compute forwarding-rules list`,
#    `gcloud compute addresses list`, `gcloud compute disks list`,
#    `gcloud compute routers nats list --router ROUTER` (Cloud NAT), and
#    `gcloud container clusters list`.
```

## How it works under the hood

- **`eksctl` is a CloudFormation front-end (and friends are similar).**
  `eksctl create cluster -f` translates the `ClusterConfig` into
  CloudFormation stacks (VPC/subnets, the EKS control plane, each managed node
  group's autoscaling group + launch template, IAM roles, the OIDC provider if
  `withOIDC`). `gcloud`/`az` call the GKE/AKS APIs directly, with ARM
  underneath AKS. The control plane is created in the provider's
  account ([ch.01](01-managed-kubernetes-model.md)); what `eksctl` *manages
  for you* is the **node-group autoscaling group + IAM + VPC**, i.e. the
  "your side of the boundary" plumbing.
- **A managed node group *is* an autoscaling group.** Provider-side, a managed
  node group = an ASG/MIG/VMSS with a launch template (AMI/image, instance
  type, user-data that joins the kubelet to the cluster) and min/max/desired.
  The **cluster autoscaler** ([ch.06](06-node-autoscaling-cost-multicloud.md))
  changes *desired* within min/max when Pods are unschedulable; the provider
  health-replaces failed instances. "Managed" means the provider keeps the
  kubelet/bootstrap correct and offers a one-click AMI/version bump; **the
  VMs and their cost are still yours** ([ch.01](01-managed-kubernetes-model.md)
  boundary).
- **Surge / rolling node upgrades.** Bumping a node group's version does **not**
  mutate running nodes. It does a **replacement**. The group first grows by up
  to twice its Availability Zone count, or by `maxUnavailable` if that is
  larger. Then old nodes are **cordoned and drained** through the eviction API,
  so **PDBs are honored**: a PDB that blocks every eviction fails the upgrade
  with `PodEvictionFailure` unless the update is forced ([Part 06
  ch.05](../06-production-readiness/05-reliability-and-disruptions.md)). The old
  nodes are then terminated. EKS managed node groups have `maxUnavailable` and
  `maxUnavailablePercentage` but no `maxSurge` ([EKS node update
  phases](https://docs.aws.amazon.com/eks/latest/userguide/managed-node-update-behavior.html),
  checked 2026-10-31). This is the [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md) "drain → upgrade
  kubelet → uncordon" loop, automated by the provider, which is why the
  Bookstore's `84-pdb.yaml` is what keeps it available *through* a cluster
  upgrade on cloud, not just on paper.
- **Terraform state is the source of truth, and it must be remote + locked.**
  `terraform apply` reconciles real infra to the HCL and records the result in
  **state**. Local state on a laptop is unshareable and a lost-state =
  lost-cluster-tracking incident; production uses a **remote backend**
  (S3 with a lock file via `use_lockfile`, GCS or Azure Blob) so the team
  shares one state and concurrent applies are serialised. `plan` is the diff
  (desired vs state vs real); `destroy` removes exactly what state records,
  *exact* teardown, unlike a manual click-sweep. **Modules** are
  parameterised cluster definitions (the IaC analogue of a Helm chart /
  Kustomize base) so dev/staging/prod/region clusters are one definition with
  different variables, and one state each (see [section
  2a](#2a-terraform-at-scale-split-the-state-version-the-modules-count-the-plan)).
- **Cluster API: the controller pattern applied to clusters.** CAPI is the
  [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) operator
  idea pointed at infrastructure. A **management cluster** runs the **core**
  controllers (`Cluster`, `Machine`, `MachineDeployment`, `MachineSet`), a
  **bootstrap** provider (Kubeadm: generates node bootstrap data), a
  **control-plane** provider (`KubeadmControlPlane`: manages the CP machines),
  and an **infrastructure** provider (CAPA/CAPG/CAPZ: creates the cloud VMs/
  network). You `kubectl apply` a `Cluster` + `MachineDeployment`; the
  controllers reconcile it into a real **workload cluster**. An upgrade is a
  declarative field change (`version:` on the control-plane object, then the
  `MachineDeployment`) and the controllers perform the rolling
  control-plane-then-nodes replacement: the [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md) sequence, expressed as
  the [Part 00 ch.06](../00-foundations/06-declarative-api-model.md) declarative
  model. Note: CAPI manages *self-managed-style* clusters (it runs the
  Kubeadm control plane on your VMs), distinct from a *provider-managed*
  control plane (EKS/GKE/AKS); some infrastructure providers also offer a
  provider-managed control-plane mode. Check the provider's docs before you
  rely on one.
- **GitOps-for-clusters.** Because a CAPI cluster (or a Terraform plan, or an
  `eksctl` config) is *just versioned text*, the [Part 07
  ch.04](../07-delivery/04-gitops-argocd.md) reconcile loop applies one level
  down: Argo CD/Flux (or HCP Terraform / Atlantis for HCL) watches a repo of
  cluster definitions and reconciles the **fleet**: clusters created,
  upgraded, and torn down by Git history, exactly as the Bookstore is. This is
  the cluster-level form of the guide's recurring control-loop theme.

## Production notes

> **In production: never click-ops a production cluster; it must be
> reproducible from versioned source.** Use `eksctl` *config files* (not bare
> flags), Terraform HCL, or CAPI CRDs, all in Git and code-reviewed like any
> change. The test is brutal and concrete: *"recreate this exact cluster in
> another region for DR"* must be a command, not an archaeology project; the
> same standard [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)
> sets for the app.

> **In production: Terraform state is production-critical infrastructure.**
> Use a **remote, locked, versioned, encrypted** backend (S3 with
> `use_lockfile`, GCS or Azure Blob); never local state for a team (the scale
> lab in section 2a uses it only because it has no account); restrict who can
> `apply`; gate `apply` behind a reviewed `plan` (Atlantis / HCP Terraform /
> a CI plan comment). A corrupted or lost state file detaches
> Terraform from reality. Treat it with the same care as etcd ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).
> The GKE example module at `examples/gke/terraform` keeps local state, so it
> is fit for a single-operator lab only (checked 2026-11-04).

> **In production: size node groups for AZ failure and surge upgrades.** Spread
> node pools across AZs ([ch.01](01-managed-kubernetes-model.md)); set
> `maxUnavailable` (EKS's upgrade setting) so a version bump is a *rolling,
> always-available*
> replacement that respects the Bookstore's `84-pdb.yaml`
> ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md));
> separate pools by workload class (stateless/spot vs the data tier); the
> sizing/spot detail is [ch.06](06-node-autoscaling-cost-multicloud.md).

> **In production: pin every version (tool, provider, module, and Kubernetes).**
> Pin the Terraform/`eksctl`/`clusterctl` binary, the provider/module versions
> (a floating `terraform-aws-modules/eks` can change cluster shape on the next
> `apply`), and the cluster's Kubernetes minor within the
> [ch.01](01-managed-kubernetes-model.md) supported window. Unpinned IaC is the
> infra-layer version of the `:latest` image anti-pattern (Part 05 ch.03).
> A git module source pins with `?ref=` set to a tag, never a branch, and a
> registry module pins with an exact `version`; see [section
> 2a](#2a-terraform-at-scale-split-the-state-version-the-modules-count-the-plan).

> **In production: teardown is part of the lifecycle; automate cost hygiene.**
> Tear down by the same code path (`terraform destroy` / `eksctl delete` /
> `kubectl delete cluster`), then **sweep the orphans IaC does not own**:
> `LoadBalancer` Services leak cloud LBs+IPs if the cluster is deleted before
> the Service ([ch.04](04-cloud-networking-and-load-balancing.md)),
> `Retain`-policy PVs leave disks ([ch.05](05-cloud-storage-and-data.md)),
> plus snapshots/NAT/EIPs. Tag everything with an owner/TTL and run a
> cost-anomaly alert ([ch.06](06-node-autoscaling-cost-multicloud.md) / [Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md)): an orphaned
> cluster is a silent recurring bill.

> **In production: GitOps the clusters, not just the apps.** Manage the cluster
> fleet (CAPI CRDs / Terraform) through the same reconcile loop as the
> Bookstore ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)) so cluster
> creation/upgrade/teardown is auditable Git history with review and rollback:
> the cluster-level form of the guide's control-loop theme.

## Quick Reference

```sh
# Provider CLI (fastest; eksctl config = semi-IaC)
eksctl create cluster -f cluster-eks.yaml          # AWS (declarative YAML)
gcloud container clusters create $CLUSTER_NAME --region <R> \
  --release-channel regular --enable-ip-alias --enable-private-nodes \
  --enable-private-endpoint \
  --workload-pool=$(gcloud config get-value project).svc.id.goog
az aks create -g $RG -n $CLUSTER_NAME --zones 1 2 3 --enable-cluster-autoscaler \
  --enable-private-cluster --enable-oidc-issuer --enable-workload-identity

# Terraform (declarative, stateful, multi-cloud workflow)
terraform fmt -check && terraform init -backend=false && terraform validate
terraform plan -out tf.plan && terraform apply tf.plan
terraform destroy                                  # exact, state-driven teardown
# Terraform at scale (section 2a)
terraform plan -refresh=false     # skips managed resources; data sources still read
terraform plan -parallelism=30    # default 10; more concurrent API calls
terraform plan -lock-timeout=60s  # wait for another run's state lock
# source = "git::https://example.com/vpc.git?ref=v1.2.0"   # a tag, not ref=main
# data "terraform_remote_state": the reader needs the whole state; limit who
# can read it. Resolved module refs: .terraform/modules/modules.json (Source)

# Cluster API (clusters AS Kubernetes objects)
clusterctl init --infrastructure aws
clusterctl generate cluster $CLUSTER_NAME --kubernetes-version v1.37.0 \
  | kubectl apply -f -
clusterctl describe cluster $CLUSTER_NAME ; kubectl delete cluster $CLUSTER_NAME

# Deploy the UNCHANGED Bookstore (identical on any of the above)
kubectl apply -k examples/bookstore/kustomize/overlays/dev
```

Minimal IaC skeletons (the shape, with pins in real use):

```yaml
# eksctl ClusterConfig (versionable)
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata: { name: bookstore, region: us-east-1, version: "1.37" }
vpc: { clusterEndpoints: { privateAccess: true, publicAccess: false } }
iam: { withOIDC: true }                 # for IRSA (ch.03); enable before workloads need it
managedNodeGroups:
  - { name: ng1, instanceType: m6i.large, privateNetworking: true, disablePodIMDS: true, minSize: 2, maxSize: 6, desiredCapacity: 3 }
```

```hcl
# Terraform: the shape only. The complete root module is in step 2.
terraform {
  required_version = "1.14.8"
  backend "s3" {
    bucket       = "your-org-tf-state"
    key          = "bookstore/eks.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

module "eks" {
  source                 = "terraform-aws-modules/eks/aws"
  version                = "21.29.0"
  name                   = var.cluster_name
  kubernetes_version     = var.cluster_version
  endpoint_public_access = false
  enable_irsa            = true
  eks_managed_node_groups = {
    stateless = { ami_type = "AL2023_x86_64_STANDARD", min_size = 2, max_size = 6, desired_size = 3 }
  }
}
```

Checklist:

- [ ] Cluster defined as **versioned, reviewed code** (eksctl config / HCL /
      CAPI CRDs), with **no click-ops** for anything that matters
- [ ] Terraform **state encrypted, locked and limited** to the provisioning
      role; `apply` gated behind a reviewed `plan`
- [ ] Tool, provider/module, and **Kubernetes minor** all **pinned** (within
      the [ch.01](01-managed-kubernetes-model.md) supported window), with
      `.terraform.lock.hcl` committed
- [ ] Terraform state **split by blast radius**, with one role per root, and
      module sources **pinned to a tag** (`?ref=`), never a branch
- [ ] API endpoint **private**, or a CIDR-limited public path you chose and
      recorded ([10.04](04-cloud-networking-and-load-balancing.md))
- [ ] `trivy config` run on the root module; any module finding recorded with
      its reason
- [ ] Node pools **AZ-spread**, `maxUnavailable` set so an upgrade honors
      **PDBs** ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md))
- [ ] OIDC issuer enabled before a workload needs it: `withOIDC` for IRSA,
      `--workload-pool=PROJECT.svc.id.goog` for GKE, `--enable-oidc-issuer`
      for Entra ([ch.03](03-cloud-identity.md)); Pod Identity needs none
- [ ] **Teardown by the same code path** + an orphan sweep (LBs/disks/
      snapshots/EIPs); resources tagged owner/TTL; cost-anomaly alert on
- [ ] The **Bookstore manifests are unchanged** on the provisioned cluster
      (only GA APIs: [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md))

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **When would you choose Cluster API over Terraform for cluster provisioning?**
    <details><summary>Show answer</summary>

    When the number of clusters you operate makes a "cluster as a Kubernetes object reconciled by a controller" model cheaper than running `terraform apply` per cluster. CAPI shines for fleet scenarios: a management cluster that reconciles N workload clusters across providers, GitOps-driven cluster lifecycles, ephemeral CI clusters, because creating a new cluster is just creating a `Cluster` resource. Terraform shines for low-cluster-count, day-1 provisioning where you also need to manage the surrounding VPC/IAM/DNS in the same plan. See [Part 11 ch.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) for the fleet case.

    </details>

2. **`terraform apply` succeeded, but a teammate created a node group via the console afterwards. Now `terraform plan` shows that node group as "to be deleted." What happened and what do you do?**
    <details><summary>Show answer</summary>

    Drift: the console change is real on the cloud side but absent from Terraform state, so the next plan reconciles toward the desired state declared in HCL by deleting the un-declared node group. Options: (a) `terraform import` the node group into state, then add the matching `resource` block in HCL; (b) delete the console-created node group and recreate it via HCL; (c) treat the console action as the incident: write it up, lock the cloud account to "Terraform only" with an IAM policy, and add a drift-detection job. (a) preserves the workloads, (c) prevents the next incident.

    </details>

3. **Hands-on: provision an EKS cluster with `eksctl` (one command), then re-provision the *same* cluster shape with Terraform, in an account you own. Time both end-to-end and compare. Now do `terraform destroy` and `eksctl delete cluster`. Which one leaves orphaned resources?**
    <details><summary>What you should see</summary>

    `eksctl create` is faster to first node-Ready (one CloudFormation stack, opinionated defaults). Terraform forces you to declare every resource (VPC subnets, NAT, route tables, OIDC provider) so it is slower but more explicit. Both `destroy` paths usually leave at least one orphan: an unattached LB created by an in-cluster controller (AWS Load Balancer Controller making an NLB), an unattached EBS volume from a `Retain` reclaim-policy PV, a Route53 record from ExternalDNS, or an EFS access point. The orphan sweep is the production-readiness gate, not the destroy command.

    </details>

4. **A managed node group upgrade with `maxUnavailablePercentage: 33` is stuck: a replacement node never goes Ready, and an old node cannot be drained. What three things do you check?**
    <details><summary>Show answer</summary>

    First, the new node's bootstrap logs (`aws ec2 get-console-output` or the equivalent): is the image pulling, is the kubelet starting, is the node joining? Second, a PDB on the old node's Pods that blocks the drain. The Bookstore's catalog PDB sets `minAvailable: 2`, so with only two ready replicas no eviction is allowed. Third, a stuck PreStop or terminationGracePeriodSeconds set too high causing eviction timeouts. The pattern is "new node won't come up" XOR "old node won't go down": instrument both sides.

    </details>

5. **Security: a teammate says `sensitive = true` keeps a generated database password out of Terraform state. Is that right, and what do you change?**
    <details><summary>Show answer</summary>

    No. `sensitive = true` hides the value from CLI output and logs. Terraform still writes it to the state file and to any saved plan, so anyone who can read those files can recover the password. Change three things: an encrypted, locked backend whose access is limited to the provisioning role; a saved plan handled as a secret; and an ephemeral value (`ephemeral = true` on the variable), which Terraform leaves out of state and plan files. See the [Terraform guidance on sensitive data in state](https://developer.hashicorp.com/terraform/language/state/sensitive-data), checked 2026-10-31.

    </details>

6. **`terraform plan -refresh=false` did not get faster in the lab. Why, and what do you check first?**
    <details><summary>Show answer</summary>

    The flag skips managed resources, not data sources. The 90 data sources
    are still read, and in the lab each one sleeps half a second, so the time
    stays with them. The lab's managed resources make no API call, so skipping
    them saves almost nothing there. Count the objects a plan reads and check
    which of them are `data` blocks before you reach for the flag. The flag
    also ignores changes made outside Terraform, so keep it out of the drift
    check.

    </details>

7. **Security: a consumer root reads the shared root's output with `terraform_remote_state`. What access does it need, and what does that do to the state bucket?**
    <details><summary>Show answer</summary>

    It needs read access to the entire state snapshot, not only to the one
    output, so the producer's state bucket becomes part of the trust boundary.
    Keep secrets out of any root whose state others read, give each consumer
    read access to that one state only, and do not use the data source at all
    when the producer's resources work with data you consider sensitive. The
    docs' first recommendation is to publish the shared values to a separate
    store, such as a parameter store or an object with its own resource and
    data source, so that access to the values and access to the state differ.
    For HCP Terraform or Terraform Enterprise they recommend the `tfe_outputs`
    data source. The lab ran neither. See the
    [`terraform_remote_state` page](https://developer.hashicorp.com/terraform/language/state/remote-state-data),
    checked 2026-12-18.

    </details>

## Further reading

Cited upstream, checked 2026-10-31:

- Terraform S3 backend (`encrypt`, `kms_key_id`, `use_lockfile`, and the
  `dynamodb_table` deprecation): <https://developer.hashicorp.com/terraform/language/backend/s3>
- Terraform sensitive data in state: <https://developer.hashicorp.com/terraform/language/state/sensitive-data>
- EKS Kubernetes version lifecycle: <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html>
- EKS managed node group update phases: <https://docs.aws.amazon.com/eks/latest/userguide/managed-node-update-behavior.html>
- EKS-optimized AMIs (AL2023 is the default from Kubernetes 1.30): <https://docs.aws.amazon.com/eks/latest/userguide/eks-optimized-ami.html>
- eksctl `ClusterConfig` types: <https://github.com/eksctl-io/eksctl/blob/main/pkg/apis/eksctl.io/v1alpha5/types.go>
- terraform-aws-modules/eks, version 21.29.0: <https://registry.terraform.io/modules/terraform-aws-modules/eks/aws/21.29.0>
- GKE regional clusters: <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/creating-a-regional-cluster>
- GKE private clusters: <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/private-clusters>
- AKS private clusters: <https://learn.microsoft.com/en-us/azure/aks/private-clusters>
- AKS Microsoft Entra Workload ID: <https://learn.microsoft.com/en-us/azure/aks/workload-identity-deploy-cluster>
- Cluster API quick start: <https://cluster-api.sigs.k8s.io/user/quick-start>
- Trivy check AWS-0104: <https://avd.aquasec.com/misconfig/aws-0104>

Cited upstream, checked 2026-12-18 (Terraform at scale):

- Terraform plan command (`-refresh=false`, `-parallelism`, `-target`,
  `-lock-timeout`): <https://developer.hashicorp.com/terraform/cli/commands/plan>
- Terraform state purpose: <https://developer.hashicorp.com/terraform/language/state/purpose>
- Terraform data sources: <https://developer.hashicorp.com/terraform/language/data-sources>
- Terraform workspaces: <https://developer.hashicorp.com/terraform/language/state/workspaces>
- terraform_remote_state: <https://developer.hashicorp.com/terraform/language/state/remote-state-data>
- Module block (`version`): <https://developer.hashicorp.com/terraform/language/block/module>
- Module sources (git `?ref=`): <https://developer.hashicorp.com/terraform/language/modules/sources>
- Local backend: <https://developer.hashicorp.com/terraform/language/backend/local>
- Terraform CLI configuration file (provider plugin cache): <https://developer.hashicorp.com/terraform/cli/config/config-file>
- Terraform CLI environment variables (`TF_PLUGIN_CACHE_DIR`,
  `TF_IN_AUTOMATION`, `TF_CLI_ARGS`): <https://developer.hashicorp.com/terraform/cli/config/environment-variables>
- Terraform license: <https://raw.githubusercontent.com/hashicorp/terraform/main/LICENSE>
- Terraform Stacks overview: <https://developer.hashicorp.com/terraform/language/stacks>
- Stacks GA migration note: <https://developer.hashicorp.com/terraform/language/stacks/update-GA>
- HashiConf 2025 announcements (Stacks GA, 2025-09-25): <https://www.hashicorp.com/blog/scale-infrastructure-with-new-terraform-and-packer-features-at-hashiconf-2025>
- Terragrunt docs: <https://docs.terragrunt.com/>
- Terragrunt stacks: <https://docs.terragrunt.com/features/stacks/>
- Terragrunt run command: <https://docs.terragrunt.com/reference/cli/commands/run/>
- Terragrunt state backend: <https://docs.terragrunt.com/features/state-backend/>
- OpenTofu state encryption: <https://opentofu.org/docs/language/state/encryption/>
- HCP Terraform rename (Terraform Cloud, 2024-04-22): <https://developer.hashicorp.com/terraform/cloud-docs>
- external data source (provider 2.4.2): <https://raw.githubusercontent.com/hashicorp/terraform-provider-external/v2.4.2/docs/data-sources/external.md>

Background:

- **Rosso et al., _Production Kubernetes_, ch.2: Deployment Models**
  (provisioning a production cluster, the operational trade-offs of CLI vs IaC
  vs Cluster API, and reproducibility as a production requirement).
- **Lukša, _Kubernetes in Action_ 2e, ch.3** (how a cluster is composed: the
  structural basis for what these tools are actually creating).
- Official: `eksctl` <https://eksctl.io/>, GKE zonal cluster creation (a
  zonal example, unlike the regional steps above; checked 2026-11-04)
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/creating-a-zonal-cluster>,
  AKS cluster creation
  <https://learn.microsoft.com/en-us/azure/aks/learn/quick-kubernetes-deploy-cli>,
  Terraform on Kubernetes/EKS
  <https://registry.terraform.io/modules/terraform-aws-modules/eks/aws/latest>,
  and the Cluster API book <https://cluster-api.sigs.k8s.io/>.
