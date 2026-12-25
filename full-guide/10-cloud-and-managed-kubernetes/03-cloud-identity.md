# 03: Cloud identity for workloads

> The workload-to-cloud-IAM problem (a Pod needs to call S3, GCS or Blob
> Storage with **no static keys**), solved by **OIDC federation**: the
> projected, audience-bound ServiceAccount token of [Part 05
> ch.01](../05-security/01-authn-authz-rbac.md) exchanged for *scoped,
> short-lived* cloud credentials. The four mechanisms are **EKS IRSA**,
> **EKS Pod Identity**, **GKE Workload Identity** and **Microsoft Entra
> Workload ID** on AKS. The chapter covers per-workload scoping, token
> projection and rotation, the metadata service a Pod can use to take the
> node's identity, and the pitfalls (trust conditions, audience, node versus
> Pod identity). It applies them by giving the Bookstore `catalog`
> ServiceAccount read access to a cloud bucket with **zero** stored secrets.
> It then turns to the same federation for a CI job, GitHub Actions to GCP
> and Azure, and reads the tokens on both sides.

**Estimated time:** ~60 min read · ~100 min hands-on

**Prerequisites:** [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): projected SA tokens this chapter exchanges for cloud creds · [Part 10 ch.01](01-managed-kubernetes-model.md): managed-cluster OIDC issuer the federation depends on · [Part 07 ch.03](../07-delivery/03-cicd-pipeline.md): the Actions workflow whose token this chapter federates

**You'll know after this:**

- explain OIDC federation between a Kubernetes SA and a cloud IAM role
- configure EKS IRSA and EKS Pod Identity, and name the trust object each one
  needs
- compare IRSA, EKS Pod Identity, GKE Workload Identity and Microsoft Entra
  Workload ID
- debug the audience and trust-condition mismatch class of identity failures
- close the metadata-service path that lets a Pod take the node's role
- scope a workload's cloud permissions to least privilege per SA
- configure GitHub Actions federation to GCP and Azure with an ID-pinned
  condition
- read the claims of a CI token and of a cluster token and say what each lets a
  cloud pin

<!-- tags: cloud, security, irsa, eks, gke, aks, github-actions, oidc -->

## Why this exists

[Part 05 ch.01](../05-security/01-authn-authz-rbac.md) ended on a sentence this
chapter cashes in: *"the projected, audience-bound SA token is exchanged for a
cloud credential, so the bound-token mechanics are not academic, they are how
Pods get cloud access without static keys."* Now the Bookstore is on a managed
cluster ([ch.01](01-managed-kubernetes-model.md)–[ch.02](02-provisioning-and-iac.md)),
a real cloud need appears: say `catalog` must read book-cover images from an S3/
GCS/Azure bucket, or `orders` must write receipts there. How does that Pod
authenticate to the cloud?

The wrong answers are the reasons this chapter exists:

1. **A static access key in a Secret.** An `AWS_ACCESS_KEY_ID` /
   `GOOGLE_APPLICATION_CREDENTIALS` JSON / Azure client secret baked into a
   Kubernetes Secret. It is base64, not encryption ([Part 03
   ch.02](../03-config-and-storage/02-secrets.md)); it **never expires**; it
   leaks via `helm get values`, a repo commit, a compromised Pod, an over-broad
   `get secrets` ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)); and
   rotating it across every workload is a project. A long-lived cloud key in a
   cluster is the single highest-value thing an attacker can steal.
2. **The node's identity.** Giving the *node's* instance role the S3
   permission "works", but now **every Pod on that node** (storefront,
   payments-worker, a compromised sidecar, a noisy neighbour in another
   namespace) inherits it. That is the [Part 05
   ch.01](../05-security/01-authn-authz-rbac.md) `default`-ServiceAccount
   anti-pattern, at cloud-IAM scale: an ambient, shared, over-broad identity
   nobody scoped.

The right answer is **OIDC workload identity federation**: the cluster is an
**OIDC identity provider**, each Pod gets a **projected, audience-scoped,
short-lived SA token** (the *exact* mechanism from [Part 05
ch.01](../05-security/01-authn-authz-rbac.md)), and the cloud is configured to
**trust that issuer** and exchange the token for **temporary, least-privilege
credentials scoped to that one ServiceAccount**. No static key exists anywhere;
the credential rotates; the scope is per-workload. This is the [Access
Control](#further-reading) pattern extended across the cluster/cloud trust
boundary. The reference is *Production Kubernetes* (Identity).

> **Run on GKE 1.37.1-gke.1552000 (2026-11-04) for part of 2c.** The 2c
> callout says which steps ran. The GKE metadata and NetworkPolicy
> observations later in the chapter come from the same lab cluster. Other
> cloud behaviour is cited upstream, not run. Each source in [Further
> reading](#further-reading) has its URL and the date it was checked,
> 2026-10-31 unless marked. The Kubernetes-side objects
> were applied, or dry-run, on a kind cluster at the `restricted` Pod Security
> level, and the output shown here was captured there. That lab cluster has a
> different name from the one this chapter prints, and the lab used its own
> namespace; the commands below print `bookstore`, and the lab transcript
> records both substitutions. Placeholders only: `123456789012`, `your-org`
> and `$CLUSTER_NAME`.

> **Run on a GitHub-hosted runner (2026-12-21) for 2e to 2h.** The script
> [`labs/10-03-ci-federation.sh`][lab-script] ran on an `ubuntu-latest`
> runner (4 vCPU, about 15 GiB of memory) on a one-node kind cluster: kind
> v0.33.0, Kubernetes v1.37.0, kubectl v1.37.2 and jq 1.8.1
> ([run 50908704740][run-lab]). It exited 0. etcd fsync was on and there
> was no registry cache. The step numbers 2e to 2h are the script's, and
> its transcript is `evidence/10-03.txt`. The claims of a real GitHub token
> come from a dispatch-only workflow,
> [`lab-10-03-runner-side.yml`][wf-10-03] ([run 50837259499][run-wf]), whose
> output is appended to the same transcript. The GCP and Azure trust objects
> in 2e are cited, not applied, and no cloud was called. What did not work
> first: the first dispatch of the workflow printed nothing, because the
> `::add-mask::` command went into the decode pipe and jq failed on it. No
> token reached the log. The fix sends the mask to the step's own stdout,
> and the recorded run is from after it.

## Mental model

**The cluster signs a short-lived "this is ServiceAccount X in namespace Y"
JWT; the cloud is told to trust that signer and hand back temporary
credentials scoped to exactly X/Y. No shared, no static, no node-wide.**

- **The cluster is an OIDC provider.** On EKS and AKS the cluster exposes an
  **OIDC issuer URL** with a public JWKS. On GKE the cluster is registered as
  an identity provider in a **workload identity pool**
  (`PROJECT.svc.id.goog`). Enable it before workloads need it (see
  [ch.02](02-provisioning-and-iac.md): `eksctl … withOIDC`,
  `--enable-oidc-issuer` and `--workload-pool`). The kubelet projects a
  **ServiceAccount token** into the Pod that is *signed by the cluster*,
  *time-limited*, *bound to the Pod*, and *audience-scoped*: the bound/
  projected token of [Part 05 ch.01](../05-security/01-authn-authz-rbac.md),
  now with the cloud's STS as the audience.
- **The cloud trusts that issuer for specific subjects.** You register the
  cluster's OIDC issuer as a federated identity provider in the cloud IAM (on
  GKE the workload pool plays that role) and
  write a **trust/condition** that says: *a token from this issuer whose
  `sub` claim is `system:serviceaccount:bookstore:catalog-sa` (and whose
  `aud` is the cloud STS) may assume **this** IAM role*. The
  `sub`/`aud`/`iss` triple is the entire security boundary for a cluster's
  token; a CI job's token needs more claims pinned (2e). Get any of the
  three wrong and it fails closed, which is the most common pitfall.
- **The exchange yields temporary, scoped credentials.** The cloud SDK in the
  Pod reads the projected token off disk, asks the cloud token service for
  credentials, and gets back **short-lived credentials for that one role**
  with **that role's least-privilege policy** (for example `s3:GetObject` on
  the objects under `covers/` in `your-org-book-covers`). They expire and the
  SDK refreshes them. No key is ever stored.
- **It is per-ServiceAccount, therefore per-workload.** Because the boundary
  is the SA's `sub` claim, **`catalog-sa` and `orders-sa` get different cloud
  roles** with different policies: the [Part 05
  ch.01](../05-security/01-authn-authz-rbac.md) "one identity per workload,
  least privilege" rule, extended to cloud IAM. A compromised `catalog` Pod
  can do *only* what `catalog`'s role allows, and nothing `orders` can.
- **Four flavours, one idea.** **EKS IRSA** (an IAM OIDC provider for the
  cluster, an IAM role whose trust policy names the `sub` and `aud`, and the
  `eks.amazonaws.com/role-arn` annotation on the ServiceAccount, which a
  webhook acts on). **EKS Pod Identity** (an agent on each node plus a
  `PodIdentityAssociation` that maps a namespace and ServiceAccount to a role;
  no OIDC provider and no annotation). **GKE Workload Identity** (a Kubernetes
  ServiceAccount bound to a Google service account through an IAM policy and
  the `iam.gke.io/gcp-service-account` annotation; GKE now recommends
  Workload Identity Federation for GKE, which grants roles to the ServiceAccount
  principal instead). **Microsoft Entra Workload ID on AKS** (the cluster's
  OIDC issuer, a federated credential on a managed identity, the
  `azure.workload.identity/client-id` annotation on the ServiceAccount and a
  pod label). Same federation, four configuration surfaces.

The trap to hold onto: **the credential lives in the *token exchange*, not in
the cluster.** There is nothing to rotate, nothing to leak, nothing to put in
a Secret. If you find yourself creating a Secret with a cloud key on a managed
cluster, you have skipped this entire chapter.

## Threats and controls

The threats below are specific to cloud identity. The fields that every Pod
carries are explained once, in the
[baseline](../01-core-workloads/01-pods.md#baseline).

| Threat | Control in this chapter | Goes deeper |
|---|---|---|
| A long-lived cloud key in a Secret, environment variable or file is copied and reused | Federation: no key is stored; credentials come from a projected token and expire | Token lifetimes and projection: [05.01](../05-security/01-authn-authz-rbac.md) |
| A Pod takes the node's cloud role through the instance metadata service | Per-ServiceAccount roles; IMDSv2 with hop limit 1 on AWS; Workload Identity Federation for GKE, not metadata concealment (its flag is deprecated); on AWS, a NetworkPolicy egress rule that leaves the metadata address out | The NetworkPolicy block: [02.06](../02-networking/06-network-policies.md) |
| A token from another ServiceAccount, namespace or audience is accepted | Exact `sub`, `aud` and issuer conditions on every trust object | Mental model and How it works, below |
| A workflow from another repository, a branch nobody reviewed or a recycled repository name obtains a cloud credential | Federated trust pinned to the numeric repository and owner IDs and to a ref or environment; migrate name-based conditions before GitHub's immutable subject reaches the repository | Hands-on 2e and 2f, below |
| A cloud role grants wildcard actions or resources | One action on one resource per role; trust and policy changes reviewed like RBAC | Review of cloud permissions: [05.09](../05-security/09-running-security-on-a-platform-team.md) |
| A removed workload keeps cloud access after its manifests are gone | Delete the trust object: role trust, association, binding or federated credential | Audit of who assumed which role: [05.08](../05-security/08-audit-detection-and-incident-response.md) |

## Diagrams

### Diagram A: Pod → projected SA token → cloud STS → scoped creds (Mermaid)

The runtime exchange. Nothing static is stored; the token is minted per-Pod
and traded for short-lived, role-scoped credentials.

```mermaid
sequenceDiagram
    participant K as kubelet
    participant P as catalog Pod<br/>(SA: catalog-sa)
    participant SDK as Cloud SDK<br/>(in the container)
    participant STS as Cloud STS<br/>(AWS/GCP/Azure token service)
    participant OIDC as Cluster OIDC issuer<br/>(public JWKS)
    participant OBJ as Object store<br/>(S3/GCS/Blob bucket)

    Note over K,P: SA annotated with the cloud role — admission webhook<br/>projects an audience-bound token into the Pod
    K->>P: project SA JWT (aud=cloud STS, sub=system:serviceaccount:bookstore:catalog-sa,<br/>short TTL, auto-rotated) at /var/run/secrets/.../token
    P->>SDK: app calls e.g. s3:GetObject (no keys configured)
    SDK->>SDK: read projected token off disk
    SDK->>STS: AssumeRoleWithWebIdentity / token-exchange (presents the JWT)
    STS->>OIDC: validate signature via JWKS, check iss + aud + sub
    OIDC-->>STS: token valid (signed by this trusted cluster)
    STS-->>SDK: TEMPORARY creds for the SCOPED role (expire ~1h, auto-refresh)
    SDK->>OBJ: GetObject with the temporary creds
    OBJ-->>SDK: object bytes (only what the role's least-priv policy allows)
    Note over STS,OBJ: No static key anywhere. Scope = catalog-sa's role ONLY —<br/>orders-sa would get a DIFFERENT role.
```

### Diagram B: IRSA vs Pod Identity vs GKE WI vs Entra WI (ASCII)

```
 SAME FEDERATION, FOUR CONFIG SURFACES ───────────────────────────────────────

  aspect         EKS IRSA          EKS Pod Identity  GKE WI             Entra WI
  ────────────────────────────────────────────────────────────────────────────────
  cluster side   OIDC provider     EKS Pod Identity  workload pool      OIDC issuer
   prerequisite   registered in     Agent (add-on)    (--workload-pool)  (--enable-
                  IAM (withOIDC)    on the cluster                       oidc-issuer)
  trust object   IAM role trust    IAM role trust    IAM policy on the  Entra federated
                  (sub and aud      for pods.eks...  GSA, or a direct   credential
                  conditions)       plus an           principal grant    (issuer, subject)
                                    association
  SA annotation  eks.amazonaws.    none: the         iam.gke.io/gcp-    azure.workload.
                 com/role-arn      association is    service-account    identity/client-id
                                    API-side
  pod opt-in     webhook (auto)    EKS adds env      KSA binding plus   pod label
                                   (auto)            a nodeSelector on  azure.workload.
                                                     Standard only      identity/use
  credential     STS Assume-       agent serves      GKE metadata       Entra token
   path          RoleWithWebId...  creds at a link-  server answers     exchange
                                   local address
  scope unit     per ServiceAcct   per association   per KSA           per federated
   (= per SA)                                                          credential
  best when      existing IRSA;    new setups; many  GKE-native;        AKS-native;
                 fine-grained      clusters/accounts; GSA reuse or      Entra-centric
                 OIDC control      less bookkeeping   direct grants
  ────────────────────────────────────────────────────────────────────────────────
  ALL FOUR: the cluster mints a short-lived ServiceAccount token, and the cloud
  trades it for credentials that last a short time and cover one ServiceAccount.
  NONE stores a static key. The anti-pattern all four replace: a static key in
  a Secret, or the NODE's role.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds **no canonical manifests**. It shows the SA *annotation* each
provider needs and the IAM/role side, as overlays on the existing
`catalog-sa`/`orders-sa` from
[`05-serviceaccounts-rbac.yaml`](../examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml)
(Part 05 ch.01). It does **not** edit that canonical file. The goal: give
`catalog` read access to a cloud bucket with **zero static keys**.

> **Cloud steps in 2a, 2b, 2d and 2e are cited, not run.** The IAM role,
> policy, association, binding and pool commands in those parts are the
> provider's documented forms. They need an account you own, so read them
> rather than running them against anything shared. The Kubernetes steps
> are the ones the lab ran; their output is shown. In 2e, what ran is the
> local test of two conditions on made-up payloads. 2f to 2h ran for real,
> with no cloud.

### 1. The problem, made concrete

`catalog` currently has no cloud access and **no static key**. That is the
clean starting state to preserve while adding cloud access:

```sh
# from the repo root (full-guide/): bring catalog up (any cluster; kind ok):
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
# catalog-sa has automountServiceAccountToken:false and NO cloud annotation yet.
kubectl get sa catalog-sa -n bookstore -o yaml | \
  grep -E 'eks.amazonaws.com|iam.gke.io|azure.workload' || \
  echo "no cloud annotations yet"
# There is NO Secret with a cloud key anywhere in the app — verify (stays true):
kubectl get secrets -n bookstore        # db-credentials (DEMO) only; NO cloud key
```

The `automountServiceAccountToken: false` line is a baseline field: it stops
the kubelet mounting the default API token. The
[baseline](../01-core-workloads/01-pods.md#baseline-service-account) explains
it. Whether the IRSA webhook still adds its projected token with this
setting is checked on your cluster at 2a. Step 3 checks only the stored
fields of a Pod with that token shape, with a dry run. It does not test the
webhook.

The objective: add bucket read for `catalog` **without** ever introducing a
cloud key into that list.

### 2a. EKS: IRSA (OIDC provider, role trust and SA annotation)

The cluster's OIDC provider has to exist before the role can trust it.
[ch.02](02-provisioning-and-iac.md) creates it with `iam.withOIDC: true`, and
`eksctl utils associate-iam-oidc-provider` adds it to a cluster that lacks one.
Create an IAM
role whose **trust policy** federates the cluster issuer for *exactly*
`catalog-sa`, attach a least-privilege bucket policy, then annotate the SA:

```sh
# (illustrative — your account 123456789012, region us-east-1, $CLUSTER_NAME)
OIDC=$(aws eks describe-cluster --name $CLUSTER_NAME \
  --query 'cluster.identity.oidc.issuer' --output text | sed 's~https://~~')

# Trust policy: ONLY catalog-sa in ns bookstore, ONLY the STS audience.
cat > trust.json <<EOF
{ "Version": "2012-10-17", "Statement": [{
  "Effect": "Allow",
  "Principal": { "Federated": "arn:aws:iam::123456789012:oidc-provider/$OIDC" },
  "Action": "sts:AssumeRoleWithWebIdentity",
  "Condition": { "StringEquals": {
    "$OIDC:aud": "sts.amazonaws.com",
    "$OIDC:sub": "system:serviceaccount:bookstore:catalog-sa" } } }] }
EOF
aws iam create-role --role-name bookstore-catalog-s3 \
  --assume-role-policy-document file://trust.json
# Least-privilege: READ ONLY, ONE bucket prefix (not s3:* , not all buckets):
aws iam put-role-policy --role-name bookstore-catalog-s3 \
  --policy-name read-covers --policy-document '{"Version":"2012-10-17",
   "Statement":[{"Effect":"Allow","Action":["s3:GetObject"],
   "Resource":"arn:aws:s3:::your-org-book-covers/covers/*"}]}'
```

The only Kubernetes-side change is the annotation. The manifest below is the
canonical `catalog-sa` with that annotation added. It is complete, so applying
it keeps `automountServiceAccountToken: false`. Save it as
`catalog-sa-irsa.yaml`, and apply it in place of the canonical ServiceAccount.
The canonical file is not edited.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog-sa
  namespace: bookstore
  labels:
    app: catalog
    app.kubernetes.io/part-of: bookstore
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/bookstore-catalog-s3
automountServiceAccountToken: false
```

```sh
kubectl apply -f catalog-sa-irsa.yaml
# The catalog container runs as UID and GID 65532, so it needs fsGroup to read
# the token file that the webhook projects (the note below explains).
kubectl patch deployment catalog -n bookstore --type merge \
  -p '{"spec":{"template":{"spec":{"securityContext":{"fsGroup":65532}}}}}'
kubectl rollout restart deployment/catalog -n bookstore   # new Pods get the token
# The app code is UNCHANGED, and there is STILL no key in any Secret.
```

The IRSA webhook README says that a non-root container needs `fsGroup` set in
its `securityContext` to reach the token file (cited, checked 2026-10-31). The
canonical `catalog` Deployment runs as 65532 with no `fsGroup`, so the patch
adds one. The value matches the `runAsGroup` of 65532 that the probe in step 3
sets. [01.01](../01-core-workloads/01-pods.md#baseline-fsgroup) explains when a
volume needs `fsGroup`, and a projected token volume is one such case.

The IRSA webhook adds a projected token and the variables the AWS SDKs read
for web identity, to Pods that use an annotated ServiceAccount. The IRSA pages
checked for this chapter do not say how the webhook behaves when
`automountServiceAccountToken` is `false`, so the chapter does not assume it
works either way. Keep the setting, restart the Pods, and confirm on your EKS
cluster that a catalog Pod has the web identity variables and a token file. If
it does not, the setting needs a reviewed exception, not a silent change.

The catalog Pods also need egress to STS and S3. The Bookstore's default-deny
egress blocks that path, so add the rule in the NetworkPolicy section below
before you rely on the role.

### 2b. EKS: Pod Identity (an association, no annotation)

Pod Identity removes the OIDC provider and the annotation. Its role trust names
`pods.eks.amazonaws.com` and the actions `sts:AssumeRole` and `sts:TagSession`,
so the role from 2a cannot be reused as it is. Create a second role for it:

```sh
cat > pod-identity-trust.json <<EOF
{ "Version": "2012-10-17", "Statement": [{
  "Sid": "AllowEksAuthToAssumeRoleForPodIdentity",
  "Effect": "Allow",
  "Principal": { "Service": "pods.eks.amazonaws.com" },
  "Action": ["sts:AssumeRole", "sts:TagSession"] }] }
EOF
aws iam create-role --role-name bookstore-catalog-s3-podid \
  --assume-role-policy-document file://pod-identity-trust.json
aws iam put-role-policy --role-name bookstore-catalog-s3-podid \
  --policy-name read-covers --policy-document '{"Version":"2012-10-17",
   "Statement":[{"Effect":"Allow","Action":["s3:GetObject"],
   "Resource":"arn:aws:s3:::your-org-book-covers/covers/*"}]}'

# The agent runs on every node, in kube-system. The node role must allow
# eks-auth:AssumeRoleForPodIdentity; the AWS managed policy
# AmazonEKSWorkerNodePolicy grants it.
aws eks create-addon --cluster-name $CLUSTER_NAME --addon-name eks-pod-identity-agent
aws eks create-pod-identity-association --cluster-name $CLUSTER_NAME \
  --namespace bookstore --service-account catalog-sa \
  --role-arn arn:aws:iam::123456789012:role/bookstore-catalog-s3-podid
```

No SA annotation and no OIDC-provider trust are needed. The Pod keeps
`serviceAccountName: catalog-sa`, and the association matches on namespace and
ServiceAccount. The association lives in the AWS API, not in a Kubernetes
object. EKS adds two variables to the Pod: `AWS_CONTAINER_CREDENTIALS_FULL_URI`,
which points at the agent at `http://169.254.170.23/v1/credentials`, and
`AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`, which names a projected token with
the audience `pods.eks.amazonaws.com` and a 24-hour expiry. The agent trades
that token for credentials through the EKS Auth API (cited in Further reading).

### 2c. GKE: Workload Identity (KSA bound to a Google service account)

GKE now recommends Workload Identity Federation for GKE, which grants roles to
the ServiceAccount principal directly and needs no Google service account. The
commands below use the Google service account method, which GKE still
documents. The annotation belongs to that method.

> **Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: the service account
> creation, the `roles/iam.workloadIdentityUser` binding and the annotation
> ran on a Standard cluster, with a lab service account name and namespace.
> The bucket grant was not run, and Autopilot was not tested.

```sh
PROJECT=$(gcloud config get-value project)
# Bind the Kubernetes SA to a Google service account (GSA) with bucket read:
gcloud iam service-accounts create bookstore-catalog
gcloud storage buckets add-iam-policy-binding gs://your-org-book-covers \
  --member="serviceAccount:bookstore-catalog@$PROJECT.iam.gserviceaccount.com" \
  --role="roles/storage.objectViewer"          # a predefined read-only role on this bucket
gcloud iam service-accounts add-iam-policy-binding \
  bookstore-catalog@$PROJECT.iam.gserviceaccount.com \
  --role roles/iam.workloadIdentityUser \
  --member "serviceAccount:$PROJECT.svc.id.goog[bookstore/catalog-sa]"
kubectl annotate sa catalog-sa -n bookstore \
  iam.gke.io/gcp-service-account=bookstore-catalog@$PROJECT.iam.gserviceaccount.com
```

Both the IAM binding and the annotation are required for this method. The
member name `PROJECT.svc.id.goog[NS/KSA]` names the cluster's workload identity
pool and the one ServiceAccount inside it. `roles/storage.objectViewer` is a
predefined role, not one action: it also lets the account list the bucket's
objects.

Google says IAM policy changes typically take 2 minutes to take effect and
can take 7 minutes or longer (cited, checked 2026-11-04). If the Pod's first
Google API call fails with a 401 or 403 right after this step, wait and retry
before debugging. In the lab, the first probe, run soon after the binding, got
401 and 403 responses, and a re-run shortly afterwards succeeded. Propagation
is the likely cause, but the lab did not isolate it.

On a Standard cluster the Pod should also carry a node selector, so that the
scheduler places it on a node pool with Workload Identity enabled. Google's
how-to asks for this on Standard clusters (cited). Add it under the catalog
Deployment's pod template, and skip it on Autopilot, which rejects it (cited):

```yaml
# Fragment of the catalog Deployment. Standard clusters only.
spec:
  template:
    spec:
      nodeSelector:
        iam.gke.io/gke-metadata-server-enabled: "true"
```

The lab cluster had one node pool, with Workload Identity enabled, so its probe
Pods landed there without the selector. A cluster with mixed node pools was not
tested.

### 2d. Microsoft Entra Workload ID on AKS (a federated credential)

Microsoft's current name for this feature is **Microsoft Entra Workload ID**.
On AKS Standard, workload identity and the OIDC issuer must be enabled on the
cluster before Pods can use it ([ch.02](02-provisioning-and-iac.md) covers
cluster creation).

```sh
# RG and CLUSTER_NAME are the resource group and name of your cluster.
ISSUER=$(az aks show -g $RG -n $CLUSTER_NAME --query oidcIssuerProfile.issuerUrl -o tsv)
az identity create -g $RG -n bookstore-catalog
CID=$(az identity show -g $RG -n bookstore-catalog --query clientId -o tsv)
# Federate the cluster issuer for EXACTLY catalog-sa:
az identity federated-credential create --identity-name bookstore-catalog -g $RG \
  --name catalog-fed --issuer "$ISSUER" \
  --subject system:serviceaccount:bookstore:catalog-sa \
  --audience api://AzureADTokenExchange
# Grant the identity 'Storage Blob Data Reader' on the one container (least privilege).
kubectl annotate sa catalog-sa -n bookstore azure.workload.identity/client-id=$CID
```

The Pod template also needs this label. Without it the webhook does not
project the token into the Pod:

```yaml
metadata:
  labels:
    azure.workload.identity/use: "true"
```

Restart the Pods after you change the annotation.

### 2e. CI to GCP and Azure: a GitHub Actions job as the workload

The same federation runs the other way. Here the workload is a GitHub
Actions job. Its issuer is `https://token.actions.githubusercontent.com`,
and a cloud can trust that issuer and exchange the job's token for a
short-lived credential. A job gets a token only when it asks for one, with
`permissions: id-token: write`
([14.07][sub-by-trigger] shows which `sub` each trigger produces). What the
token can reach is decided by the trust condition on the cloud side.

A cloud key kept in a repository secret is the same wrong answer as a key
in a Kubernetes Secret: it never expires, and whoever can read the secret
can use it. The pipeline that holds the token is in
[Part 07 ch.03](../07-delivery/03-cicd-pipeline.md), and application
pipelines are in
[15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md).
GitHub to AWS stays in
[14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md).
Who may run a job is in
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md),
and the pipeline as a target is in
[18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md).

GitHub's guides for [Google Cloud][gh-oidc-gcp] and [Azure][gh-oidc-azure]
say that a workflow "must define at least one condition" so that untrusted
repositories cannot request tokens. They also recommend environment
protection rules when a job uses an environment. The configuration below
comes from those pages and from the providers' own pages. None of it was
run, and no cloud account was used.

On Google Cloud, a workload identity pool holds a provider for GitHub. The
provider maps token claims to attributes, and an attribute condition
restricts which tokens the pool accepts at all. A grant then lets one
repository's principal use a service account. Google warns that name fields
such as `repository` and `repository_owner` carry a squatting risk and says
to use the numeric `*_id` fields, so the condition below pins the owner ID,
the repository ID and the ref. (Google's own examples use `repository_owner`
and `ref`; this condition is composed from its advice.) The token's claims
are strings, so the IDs are quoted. GitHub's API returns both IDs:

```sh
gh api repos/OWNER/REPO --jq '.id, .owner.id'   # repository ID, owner ID
```

The provider and the grant:

```sh
# Cited, not run. Placeholders: POOL_ID, PROVIDER_ID, OWNER_ID, REPO_ID,
# SA_EMAIL, PROJECT_NUMBER.
# Google's own page shows --issuer-uri with a trailing slash. GitHub's guide
# for Google Cloud gives the issuer without one, and so does the token's
# `iss` claim (2g shows the discovery document's issuer). This block uses the
# no-slash form. Whether Google also accepts the slash form was not tested
# here. Microsoft Entra, below, wants the issuer to equal `iss` exactly.
gcloud iam workload-identity-pools create POOL_ID --location="global"
gcloud iam workload-identity-pools providers create-oidc PROVIDER_ID \
  --location="global" --workload-identity-pool="POOL_ID" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.repository_owner_id=assertion.repository_owner_id,attribute.ref=assertion.ref" \
  --attribute-condition="assertion.repository_owner_id == 'OWNER_ID' && assertion.repository_id == 'REPO_ID' && assertion.ref == 'refs/heads/main'"
# Let the one repository's principal act as a service account.
gcloud iam service-accounts add-iam-policy-binding SA_EMAIL \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/POOL_ID/attribute.repository_id/REPO_ID"
```

The mapping must set `google.subject`, and Google's page gives 127
characters as the maximum length of that attribute. GitHub's immutable `sub`
is longer than the old one by two `@` signs plus the digits of both IDs (20
characters for this guide's repository, whose IDs have 8 and 10 digits), and
a long owner, repository, branch or environment name can push it
past the limit. The page does not say what happens then. The grant above
does not use `sub`, it uses `attribute.repository_id`, but the mapping still
sets `google.subject` from `sub`. Count the characters of the subject your
token carries. If it is too long, map `google.subject` to a shorter
expression. The page does this for Azure DevOps, with
`assertion.sub.split('/sc/')[1]`. It gives no such expression for GitHub, so
write and test your own.

The member uses the project number, not the project ID. Google also lets
you grant roles straight to the federated principal, which it recommends
(with some API limits); the service account route above is the other one
it documents. In the job, `google-github-actions/auth` takes
`workload_identity_provider`, the provider's full resource name, and
`service_account`.

On Azure, the trust is a federated identity credential on an app
registration or on a user-assigned managed identity. Its body names the
issuer, the subject and the audience. This one uses the name-based subject
of GitHub's default format. The issuer has no trailing slash, because Entra
compares it with the token's `iss` claim exactly:

```json
{
  "name": "catalog-main",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:OWNER/REPO:ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}
```

```sh
# Cited, not run. APP_ID is the app registration's application ID.
az ad app federated-credential create --id APP_ID --parameters credential.json
```

The subject must match exactly, and wildcards are not supported in any
property. A branch, an environment and pull requests each have their own
subject shape, so each needs its own credential. Issuer and subject must be
unique on the app, and an app or identity holds at most 20 federated
credentials. A wrong subject is still created without an error, and the
exchange then fails. `azure/login` takes the client, tenant and
subscription IDs.

Flexible federated identity credentials are a preview. They match an
expression instead of one exact subject, with `*` and `?` wildcards in
`matches`. The Azure CLI does not support them yet, so Microsoft's page
creates them with `az rest`. For GitHub the expression must match `sub` and
at least one of `repository_id` and `repository_owner_id`, and the two ID
claims take only `eq`. When the expression is set, `subject` must be null.

The job side is a short fragment:

```yaml
# Cited shape, not run. Pin each action to a commit SHA.
jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write   # the OIDC token request only
    steps:
      - uses: google-github-actions/auth@PINNED_SHA
        with:
          workload_identity_provider: projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/POOL_ID/providers/PROVIDER_ID
          service_account: SA_EMAIL
```

**What the condition matches.** The trust condition is the boundary, and it
matches strings in the token. GitHub's change to the `sub` claim shows why
names are the weak choice. If a repository or organisation name is
recycled, a new owner can mint tokens with the same subject and reach cloud
resources that still trust the original identity. A GitHub changelog entry
of 2026-04-23, edited on 2026-06-10 to change the separator to `@`, adds
the numeric owner and repository IDs to the subject:

- Old format: `repo:octocat/my-repo:ref:refs/heads/main`
- New format: `repo:octocat@123456/my-repo@456789:ref:refs/heads/main`

([14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md)
already notes the change and shows the AWS trust form.) A repository
created after 2026-07-15 gets the new format, and so does a repository
renamed or transferred after that date. An existing repository keeps the
old format until its owner opts in, in the OIDC settings or with
`use_immutable_subject` in the REST API. This applies to github.com, not to
GitHub Enterprise Server, and the IDs cannot be removed from the `repo`
segment even with customised claims. The changelog says that "a new preview
endpoint" shows the prefix under the new format, but it names no endpoint.

**Run it with its script.** The blocks of this local test, and those of the
cluster side in 2f, 2g and 2h, show what
[labs/10-03-ci-federation.sh](../examples/security-lab/labs/10-03-ci-federation.sh)
runs, so do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-03-ci-federation.sh`. It needs
a kubectl context on a kind cluster, and it refuses to start if the namespace
`p10-03-federation` exists.

The lab tried two conditions on four made-up payloads. The payloads have
the shape of GitHub's token and use the example names and IDs of GitHub's
documentation: owner `octo-org` (123456) and repository `octo-repo`
(456789). The script writes them as `legacy.json` (the old subject),
`recycled.json` (the same subject with other IDs), `feature.json` (a
feature branch) and `immutable.json` (the new subject). The conditions are
two shell functions from the script, shown below: the name condition
allows any `sub` that starts with `repo:octo-org/octo-repo:`, and the ID
condition allows a token whose `repository_id`, `repository_owner_id` and
`ref` are the expected ones. Bash and jq evaluate them, so this shows what
each condition says about each subject. It does not show how Google's or
Microsoft's engine behaves.

```sh
cond_name() { case "$(jq -r .sub "$1")" in 'repo:octo-org/octo-repo:'*) echo allow ;; *) echo deny ;; esac; }
cond_ids() { jq -r 'if .repository_id == "456789" and .repository_owner_id == "123456" and .ref == "refs/heads/main" then "allow" else "deny" end' "$1"; }
```

The four payloads, by subject and repository ID:

```sh
for f in legacy recycled feature immutable; do jq -r '[input_filename, .sub, .repository_id] | join("  ")' $f.json; done
```

<!-- gate: output -->
```
legacy.json  repo:octo-org/octo-repo:ref:refs/heads/main  456789
recycled.json  repo:octo-org/octo-repo:ref:refs/heads/main  999001
feature.json  repo:octo-org/octo-repo:ref:refs/heads/feature  456789
immutable.json  repo:octo-org@123456/octo-repo@456789:ref:refs/heads/main  456789
```

Each payload against each condition. The name condition is the deliberate
failure of this step:

```sh
for f in legacy recycled feature immutable; do printf '%-10s name condition: %-5s id condition: %s\n' $f "$(cond_name $f.json)" "$(cond_ids $f.json)"; done
```

<!-- gate: output -->
```
legacy     name condition: allow id condition: allow
recycled   name condition: allow id condition: deny
feature    name condition: allow id condition: deny
immutable  name condition: deny  id condition: allow
```

Read it row by row. The name condition allows the old subject. It also
allows the recycled name, which is a different repository, and a feature
branch, which is wider than intended. It denies the immutable subject, so a
condition written on names stops matching once the repository is on the new
format. The ID condition allows the old and the immutable token, which are
the same repository on `main`, and refuses the recycled name and the
feature branch.

**Pin more than the repository.** The IDs say which repository the job runs
in. They do not say which job. A `ref` pin is only as strong as the rules on
that branch, because whoever can push to `main` gets a token with that ref.
A job that names an `environment` waits for that environment's protection
rules, such as required reviewers, before it starts, so pinning
`environment` ties the cloud role to that gate. When a job calls a reusable
workflow, `job_workflow_ref` is the path of that reusable workflow, while
`workflow_ref` names the caller's. Pinning `job_workflow_ref` limits the
role to one reviewed workflow file. On Google Cloud, map each claim you
condition on, as Google's page says, and then use it:

```sh
# Cited, not run. A variant of the provider above that pins the
# environment and the workflow file in place of the ref.
  --attribute-mapping="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.repository_owner_id=assertion.repository_owner_id,attribute.environment=assertion.environment,attribute.job_workflow_ref=assertion.job_workflow_ref" \
  --attribute-condition="assertion.repository_owner_id == 'OWNER_ID' && assertion.repository_id == 'REPO_ID' && assertion.environment == 'production' && assertion.job_workflow_ref == 'OWNER/REPO/.github/workflows/deploy.yml@refs/heads/main'"
```

On Azure, a job that names an environment has the subject shape
`repo:OWNER/REPO:environment:production`, and the immutable form is
`repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:production`. A flexible
credential can also match `job_workflow_ref`, which Microsoft's page lists
for GitHub.

Before a repository opts in, ask GitHub what it reports. Step 3 of the
runner-side workflow in 2f makes this call with the job's own token. The
workflow's log prints the `Authorization` header as `***`, so the transcript
has it that way; the command below is the workflow's line with the variable
in place. To run it yourself, first set `GH_TOKEN` to a GitHub token and
`GH_REPO` to your `owner/name`:

```sh
curl -sS --max-time 30 -H "Authorization: Bearer $GH_TOKEN" -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$GH_REPO/actions/oidc/customization/sub" | jq -S .
```

<!-- gate: output -->
```
{
  "sub_claim_prefix": "repo:abd-ulbasit/bookstore-kubernetes-guide",
  "use_default": true,
  "use_immutable_subject": false
}
```

This guide's repository reports the old prefix, and `use_immutable_subject`
is `false`. It was created before 2026-07-15 and has not opted in, so its
tokens carry the old subject. The call returns `sub_claim_prefix`. Neither
the changelog nor the REST page names the preview endpoint, and the lab did
not find or call one, so do not read this call as a preview of the new
format.

The account also owns repositories created after 2026-07-15, which GitHub
puts on the new format, so the same GET shows a real prefix. This one was
run by hand with the GitHub CLI against `pgoverlay`, a public repository of
the account created on 2026-07-27. It is a separate recording, not a runner
step, and the transcript says so:

```sh
gh api repos/abd-ulbasit/pgoverlay --jq .created_at
```

<!-- gate: output -->
```
2026-07-27T22:09:05Z
```

```sh
gh api repos/abd-ulbasit/pgoverlay/actions/oidc/customization/sub | jq -S .
```

<!-- gate: output -->
```
{
  "sub_claim_prefix": "repo:abd-ulbasit@90849025/pgoverlay@1314314903",
  "use_default": true,
  "use_immutable_subject": true
}
```

`use_immutable_subject` is `true`, and the prefix carries the owner ID and
the repository ID after each name, in the shape of the four-payload table.
A token from a job in this repository has a `sub` that starts with this
prefix. The lab ran no workflow there and minted no token, so this is the
prefix GitHub reports and not a decoded token, and the four payloads above
stay synthetic.

Migrate in this order. Add the new credential or condition beside the old
one, opt the repository in, validate a run, then delete the old one. Never
delete first. On Azure, the second credential is the same body with the
subject of Microsoft's immutable-subject page, so it sits beside the first
one until the run is validated:

```json
{
  "name": "catalog-main-immutable",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}
```

On Google Cloud, write the condition on the numeric IDs before the opt-in,
as in the block above. An ID condition gives the same answer in both
formats, as the table shows.

### 2f. Claims read twice: a runner's token and a cluster's token

Both federations pass the same test. The cloud checks the token's signature
against the issuer's published keys, and it checks the audience and the
subject against what it was set up to trust. A
CI token carries more claims a condition can pin than a cluster token does.
The lab decoded one token from each side with the same jq filter, which
splits the token at its dots and reads the middle part, the payload. The
payload is only base64url, not encrypted, so anyone who holds a token can
read it. The cloud checks the signature.

**The runner side.** A job on a GitHub-hosted runner asks GitHub for a token
for the Azure audience. The workflow is
[`lab-10-03-runner-side.yml`][wf-10-03], and the recorded run is
[run 50837259499][run-wf]. It runs on `workflow_dispatch` only. The
workflow's own permissions are empty, and its one job holds
`id-token: write` and `contents: read`. The job starts with
`step-security/harden-runner`, pinned by commit SHA, and calls no cloud.
It masks the token as soon as it has it, keeps it in a shell variable and
prints only the decoded payload. This is its `claims` function, wrapped for
the page:

```sh
claims() {
  local tok
  tok=$(curl -sS --fail --max-time 30 \
    -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}${1:+&audience=$1}" | jq -r .value) || return 1
  [ -n "$tok" ] || return 1
  echo "::add-mask::$tok" >&3
  printf '%s' "$tok" | jq -R 'split(".")[1] | gsub("-";"+") | gsub("_";"/") | @base64d | fromjson'
}
```

The job gets `ACTIONS_ID_TOKEN_REQUEST_URL` and
`ACTIONS_ID_TOKEN_REQUEST_TOKEN` because it holds `id-token: write`, and the
request appends `&audience=` to ask for a custom audience. File descriptor 3
is the step's own stdout, where the runner reads the mask command. Here is
the payload for the Azure audience, without the `jti` claim:

```sh
claims 'api://AzureADTokenExchange' | jq -S 'del(.jti)'
```

<!-- gate: output -->
```
{
  "actor": "abd-ulbasit",
# ...
  "aud": "api://AzureADTokenExchange",
  "base_ref": "",
# ...
  "event_name": "workflow_dispatch",
  "exp": 1797868128,
  "head_ref": "",
  "iat": 1797867828,
  "iss": "https://token.actions.githubusercontent.com",
  "job_workflow_ref": "abd-ulbasit/bookstore-kubernetes-guide/.github/workflows/lab-10-03-runner-side.yml@refs/heads/main",
  "job_workflow_sha": "bd559863b35acbbb9ffced2e2e4e19d725b5607c",
  "nbf": 1797867528,
  "ref": "refs/heads/main",
  "ref_protected": "true",
  "ref_type": "branch",
  "repository": "abd-ulbasit/bookstore-kubernetes-guide",
# ...
  "repository_owner": "abd-ulbasit",
# ...
  "repository_visibility": "public",
  "run_attempt": "1",
# ...
  "runner_environment": "github-hosted",
  "sha": "bd559863b35acbbb9ffced2e2e4e19d725b5607c",
  "sub": "repo:abd-ulbasit/bookstore-kubernetes-guide:ref:refs/heads/main",
  "workflow": "lab-10-03-runner-side",
  "workflow_ref": "abd-ulbasit/bookstore-kubernetes-guide/.github/workflows/lab-10-03-runner-side.yml@refs/heads/main",
  "workflow_sha": "bd559863b35acbbb9ffced2e2e4e19d725b5607c"
}
```

The lines marked `# ...` are numeric account, repository and run IDs, left
out of the page. They include `repository_id` and `repository_owner_id`,
the two claims 2e pins. Two more things to read in the payload. `exp` minus
`iat` is 300 seconds, so this token is valid for five minutes after it was
issued. And `sub` is the old format, as the check in 2e predicted.

The second request asks for no audience. The default `aud` is the owner's
URL, not the cloud's audience, so a job has to ask for the audience the
cloud names:

```sh
claims '' | jq -S '{iss, aud, sub}'
```

<!-- gate: output -->
```
{
  "aud": "https://github.com/abd-ulbasit",
  "iss": "https://token.actions.githubusercontent.com",
  "sub": "repo:abd-ulbasit/bookstore-kubernetes-guide:ref:refs/heads/main"
}
```

**The cluster side.** The lab's cluster is a one-node kind cluster. Its
`token-probe` Pod has a projected ServiceAccount token for the same
audience, with the minimum lifetime. The Namespace, ServiceAccount,
default-deny NetworkPolicy and Pod are written by
[`labs/10-03-ci-federation.sh`][lab-script] as `ns.yaml`, `sa.yaml` and
`probe.yaml`, and this part shows their output only. The Pod carries the
baseline of [01.01](../01-core-workloads/01-pods.md#baseline), with a size
cap on its one emptyDir, and turns the
default API token off, so the volume below is its only token:

```yaml
# Fragment of the lab's Pod spec.
volumes:
  - name: federation
    projected:
      sources:
        - serviceAccountToken:
            audience: api://AzureADTokenExchange # the Azure guide's audience
            expirationSeconds: 600 # the minimum
            path: token
```

The commands apply the objects and read the token out of the Pod. `NS` is
`p10-03-federation`:

```sh
kubectl apply -f ns.yaml
kubectl apply -f sa.yaml
kubectl apply -f probe.yaml
kubectl wait --for=condition=Ready pod/token-probe -n $NS --timeout=240s
kubectl exec -n $NS token-probe -- cat /var/run/secrets/lab/token > token.jwt
```

<!-- gate: output -->
```
namespace/p10-03-federation created
# ...
serviceaccount/token-probe-sa created
# ...
networkpolicy.networking.k8s.io/default-deny created
pod/token-probe created
# ...
pod/token-probe condition met
```

`decode` is the same jq filter that `claims` uses:

```sh
declare -f decode | sed 's/ *$//'
```

<!-- gate: output -->
```
decode ()
{
    jq -R 'split(".")[1] | gsub("-";"+") | gsub("_";"/") | @base64d | fromjson' "$1"
}
```

The payload, without `jti`:

```sh
decode token.jwt | jq -S 'del(.jti)'
```

<!-- gate: output -->
```
{
  "aud": [
    "api://AzureADTokenExchange"
  ],
  "exp": 1797891595,
  "iat": 1797890995,
  "iss": "https://kubernetes.default.svc.cluster.local",
  "kubernetes.io": {
    "namespace": "p10-03-federation",
    "node": {
      "name": "bookstore-control-plane",
      "uid": "c003ca5d-76fe-4cf3-92b5-1df2ac5fc652"
    },
    "pod": {
      "name": "token-probe",
      "uid": "72a73d43-ff26-4994-8610-108917d8cbb8"
    },
    "serviceaccount": {
      "name": "token-probe-sa",
      "uid": "fd349523-e1eb-4b9a-9d28-f37b6ca883d1"
    }
  },
  "nbf": 1797890995,
  "sub": "system:serviceaccount:p10-03-federation:token-probe-sa"
}
```

The `kubernetes.io` object names the namespace, the node, the Pod and the
ServiceAccount, each with a UID. Kubernetes documents the node and Pod
entries of a Pod-bound token as stable since v1.32, and the minimum
`expirationSeconds` of 600 (both cited in Further reading). The three claims
a cloud reads, and the lifetime:

```sh
decode token.jwt | jq -S '{iss, aud, sub, lifetime_seconds: (.exp - .iat)}'
```

<!-- gate: output -->
```
{
  "aud": [
    "api://AzureADTokenExchange"
  ],
  "iss": "https://kubernetes.default.svc.cluster.local",
  "lifetime_seconds": 600,
  "sub": "system:serviceaccount:p10-03-federation:token-probe-sa"
}
```

The two tokens side by side:

| Field | GitHub job token | Cluster ServiceAccount token |
|---|---|---|
| Issuer (`iss`) | `https://token.actions.githubusercontent.com` | `https://kubernetes.default.svc.cluster.local` |
| `aud` | A string; the owner's URL unless the job asks for another | A list, here one value; the API server's identifier unless the volume names another |
| `sub` | `repo:OWNER/REPO:ref:refs/heads/main` (old format) | `system:serviceaccount:NAMESPACE:NAME` |
| Lifetime | 300 s from `iat` to `exp` | 600 s, the minimum |
| Claims to pin | `repository_id`, `repository_owner_id`, `ref`, `job_workflow_ref`, `runner_environment`, and `environment` when the job has one | `sub` (it is built from names; the ServiceAccount UID is a separate claim) |
| Other claims | The discovery document lists 36 (2g) | `kubernetes.io`: namespace, node, Pod and ServiceAccount, with UIDs |
| Signing | RS256 | RS256 |

The lab deleted the ServiceAccount and created it again with the same name.
This is the cluster's version of a recycled name:

```sh
kubectl create token token-probe-sa -n $NS --audience api://AzureADTokenExchange > before.jwt
kubectl delete serviceaccount token-probe-sa -n $NS
kubectl apply -f sa.yaml
kubectl create token token-probe-sa -n $NS --audience api://AzureADTokenExchange > after.jwt
for f in before after; do decode $f.jwt | jq -c '{sub, serviceaccount_uid: .["kubernetes.io"].serviceaccount.uid}'; done
```

<!-- gate: output -->
```
serviceaccount "token-probe-sa" deleted from p10-03-federation namespace
# ...
serviceaccount/token-probe-sa created
# ...
{"sub":"system:serviceaccount:p10-03-federation:token-probe-sa","serviceaccount_uid":"fd349523-e1eb-4b9a-9d28-f37b6ca883d1"}
{"sub":"system:serviceaccount:p10-03-federation:token-probe-sa","serviceaccount_uid":"e6f47b94-01d8-4211-b422-d3532cff739b"}
```

The `sub` is the same and the UID is new. A trust that matches `sub` alone
cannot tell the old ServiceAccount from the new one. Who may create
ServiceAccounts in a namespace decides who can reuse a name, so
[05.01](../05-security/01-authn-authz-rbac.md) on RBAC applies. The
conditions in 2a to 2d also match names, so the same gap applies to them.

### 2g. The discovery documents a cloud reads

A cloud finds the signing keys through the issuer's discovery document at
`/.well-known/openid-configuration`. The cluster's document:

```sh
kubectl get --raw /.well-known/openid-configuration | jq -S '{issuer, id_token_signing_alg_values_supported, subject_types_supported, jwks_uri_present: has("jwks_uri")}'
```

<!-- gate: output -->
```
{
  "id_token_signing_alg_values_supported": [
    "RS256"
  ],
  "issuer": "https://kubernetes.default.svc.cluster.local",
  "jwks_uri_present": true,
  "subject_types_supported": [
    "public"
  ]
}
```

GitHub's document, fetched with `curl`:

```sh
curl -sS --fail --max-time 30 https://token.actions.githubusercontent.com/.well-known/openid-configuration | jq -S '{issuer, id_token_signing_alg_values_supported, subject_types_supported, jwks_uri_present: has("jwks_uri"), claims_supported: (.claims_supported | length)}'
```

<!-- gate: output -->
```
{
  "claims_supported": 36,
  "id_token_signing_alg_values_supported": [
    "RS256"
  ],
  "issuer": "https://token.actions.githubusercontent.com",
  "jwks_uri_present": true,
  "subject_types_supported": [
    "public",
    "pairwise"
  ]
}
```

Both documents sign with RS256, and both name a `jwks_uri`. GitHub's lists
36 claims, and a trust condition should name only the few it needs. The
cluster's issuer is `https://kubernetes.default.svc.cluster.local`, a name
that resolves only inside the cluster. A cloud cannot fetch its document, so
the lab's kind cluster could not federate to a cloud without publishing its
issuer. The lab did not try that. The managed clusters of
[ch.01](01-managed-kubernetes-model.md) publish theirs.

### 2h. The footprint of the lab

The lab's kind node container used 533.7 MiB of the 15.61 GiB the runner
reports, with the probe Pod running:

```sh
ids=$(docker ps -q --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}"); [ -n "$ids" ] && docker stats --no-stream --format 'node container: {{.Name}} {{.MemUsage}} memory, {{.CPUPerc}} cpu' $ids
```

The filter names this one cluster, so a machine with several kind clusters
does not print the others. `ctx` is the script's `kubectl config
current-context`, here `kind-bookstore`.

<!-- gate: output -->
```
node container: bookstore-control-plane 533.7MiB / 15.61GiB memory, 9.32% cpu
```

Memory pressure read zero over the 10, 60 and 300 second averages:

```sh
cat /proc/pressure/memory 2>/dev/null || true
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=17
full avg10=0.00 avg60=0.00 avg300=0.00 total=3
```

The script deletes the `p10-03-federation` namespace when it exits. If you
create the objects by hand, delete the namespace yourself.

**Cited, not run.** No cloud account was used for 2e to 2h. These were
documented, not applied:

- The GCP workload identity pool and provider, the `principalSet` binding
  and `google-github-actions/auth`:
  <https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines>
  and
  <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-google-cloud-platform>
- Azure federated credentials, `azure/login` and flexible federated
  credentials with `az rest`:
  <https://learn.microsoft.com/en-us/entra/workload-id/workload-identity-federation-create-trust>,
  <https://learn.microsoft.com/en-us/entra/workload-id/workload-identities-flexible-federated-identity-credentials>
  and
  <https://learn.microsoft.com/en-us/entra/workload-id/workload-identities-github-immutable-subjects>
- Opting a repository into immutable subjects (`PUT` on
  `.../actions/oidc/customization/sub`). It would change a real repository
  setting: <https://docs.github.com/en/rest/actions/oidc>
- A decoded GitHub token in the immutable format. The lab ran no workflow
  in a repository that is on it, so 2e uses synthetic payloads built from
  GitHub's documented example
  (<https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens/>).
  2e also shows the prefix GitHub reports for one repository that is on it,
  read by hand.
- The changelog's preview endpoint. Only the existing GET and its
  `sub_claim_prefix` ran.
- Google's and Microsoft's evaluation of a claim condition. 2e evaluates
  the conditions with bash and jq.

### 3. Prove the scope holds

The boundary is the SA's `sub` claim, so `orders` cannot use `catalog`'s access
and the reverse holds too. The three checks below are read-only or dry runs:
nothing is created in a cloud, and the probe Pod is never run.

**The stored shape.** The IRSA webhook adds a projected ServiceAccount token to
the catalog Pod. The Pod below stands in for that shape: the projected token
with the STS audience, the default API token switched off, and the baseline in
full. Save it as `catalog-cloud-probe.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: catalog-cloud-probe
  namespace: bookstore
  labels:
    app: catalog
spec:
  serviceAccountName: catalog-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: catalog
      image: bookstore/catalog:dev
      imagePullPolicy: IfNotPresent
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          cpu: 250m
          memory: 128Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: aws-iam-token
          mountPath: /var/run/secrets/aws
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: aws-iam-token
      projected:
        sources:
          - serviceAccountToken:
              audience: sts.amazonaws.com
              expirationSeconds: 3600
              path: token
```

A server-side dry run sends the Pod through the API server's admission, under
the namespace's `restricted` label, and prints the stored fields. Nothing is
created or run:

```sh
kubectl apply --dry-run=server -f catalog-cloud-probe.yaml \
  -o jsonpath='{.spec.automountServiceAccountToken}{"\n"}{range .spec.volumes[*]}{.name}{" "}{.projected.sources[0].serviceAccountToken.audience}{"\n"}{end}'
```

<!-- gate: output -->
```
false
tmp
aws-iam-token sts.amazonaws.com
```

The stored Pod has no default token volume, and it has the projected token
with the STS audience. The probe also sets `fsGroup`, as 2a explains. The dry
run does not show a token file inside a running container. That needs a Pod
that runs on your cluster, and the lab did not run one.

**The deliberate failure.** Save a copy as `catalog-hostnet-probe.yaml`, with
`name: catalog-hostnet-probe` and `hostNetwork: true` added under `spec:`.
This step shows a refusal on purpose. The API server rejects the copy:

```sh
kubectl apply --dry-run=server -f - < catalog-hostnet-probe.yaml
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "STDIN": pods "catalog-hostnet-probe" is forbidden: violates PodSecurity "restricted:latest": host namespaces (hostNetwork=true)
```

A Pod on the host network shares the node's network namespace. The IRSA guide
notes that such Pods always have IMDS access, although the SDKs use IRSA
credentials when IRSA is enabled (checked 2026-10-31, cited in Further
reading). The Pod Security Standards forbid host namespaces at the baseline
level, and the restricted level builds on the baseline (checked 2026-10-31,
cited). That is why the namespace label in the baseline matters: it refuses
the Pod that would skip the metadata controls below.

**The other ServiceAccount.** `orders-sa` has no cloud annotation, association
or binding, so its Pods get no cloud identity from this chapter:

```sh
kubectl get sa orders-sa -n bookstore -o name; \
  kubectl get sa orders-sa -n bookstore -o yaml | \
  grep -c -E 'role-arn|gcp-service-account|client-id' || true
```

<!-- gate: output -->
```
serviceaccount/orders-sa
0
```

The first command fails if `orders-sa` does not exist. Step 1 applied the
ServiceAccounts, so it does. A count of `0` then means none of the three
ServiceAccount annotations is set. A
Pod Identity association is not stored in the cluster, so check those in the
EKS console or with the AWS CLI for the cluster. A compromised `catalog` Pod can
use only `catalog`'s role, which allows `s3:GetObject` on one bucket prefix:
not write, not delete, not other buckets, not `orders`' scope. This is the same
property as `kubectl auth can-i --list --as=...:catalog-sa` in
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md), extended across the
cloud trust boundary.

> **Lineage note.** This builds directly on
> [`05-serviceaccounts-rbac.yaml`](../examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml)
> ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)). The SAs already
> exist and are already one-per-workload. Cloud identity is one annotation (or
> an API-side association) on top, with the canonical file unedited. The
> in-cluster RBAC of Part 05 ch.01 (what a SA may do *to the Kubernetes API*)
> and cloud identity (what it may do *to the cloud*) are orthogonal layers on
> the same ServiceAccount, and both are least-privilege and per-workload.

## The metadata service is the thief's shortcut

A cloud's instance metadata service hands out the node's credentials to any
process that can reach it. Workload identity does not close that path by
itself. This section closes it on AWS and GKE. The NetworkPolicy block is
taught in [02.06](../02-networking/06-network-policies.md).

### The node role is the last link in the chain

An EKS Pod with an IRSA or Pod Identity association uses those credentials
first. A Pod without one falls through the SDK's credential chain to the node's
instance profile. The EKS best practices guide says Pods can inherit that role
unless access to instance metadata is blocked (cited). The node role is then
the credential a compromised Pod steals, unless the path is closed.

### AWS: IMDSv2 and the hop limit

Require IMDSv2, so that a request without a session token is refused. Set the
hop limit to 1, so that the session-token response cannot cross the extra hop
a Pod's network adds (cited in Further reading):

```sh
# <instance-id> is the EC2 instance ID of the node, such as i-0abc.
aws ec2 modify-instance-metadata-options --instance-id <instance-id> \
  --http-tokens required --http-put-response-hop-limit 1
```

Before you lower the hop limit, move the Pods that still read the node role onto
their own identity. The EKS best practices guide warns that blocking instance
metadata stops Pods that do not use IRSA or Pod Identity from inheriting the
node role (checked 2026-10-31, cited). The EBS CSI driver and the AWS Load
Balancer Controller are the usual cases. [ch.05](05-cloud-storage-and-data.md)
and [ch.04](04-cloud-networking-and-load-balancing.md) give each one an IRSA
role, so their AWS calls no longer depend on the node role. Then put the same
settings in the launch template for managed node groups, so that new nodes
match. Do not turn instance metadata off: node components rely on it (cited).
The eksctl and CloudFormation node templates set the hop limit to 2, so that
Pods can reach IMDS through the extra hop (cited). A node built from those
templates stays open to Pods until you change this. The eksctl config in
[ch.02](02-provisioning-and-iac.md) sets `disablePodIMDS: true` for this
reason, and its Terraform module writes the hop limit of 1 out. Requiring IMDSv2
also means that IMDSv1 requests fail, so check that your agents use IMDSv2
first (cited).

### GKE: the metadata server and concealment

On a node pool where GKE enables its metadata server, that server intercepts
Pod requests to metadata endpoints, so a Pod reaches it rather than the Compute
Engine one (cited). Metadata concealment hides `kube-env`, which holds kubelet
credentials, and the node's instance identity token (cited). Check the mode of
each node pool first:

```sh
# <POOL-NAME> is a name from gcloud container node-pools list, and
# <LOCATION> is the region or zone of the cluster.
gcloud container node-pools describe <POOL-NAME> \
  --cluster $CLUSTER_NAME --location <LOCATION> \
  --format='yaml(config.workloadMetadataConfig)'
```

The lab's pool printed `mode: GKE_METADATA`. On that pool, Pods did not get the
node's service account. A Pod on the default ServiceAccount got a 404 when it
asked for the node account's email, and the metadata server named the
cluster's workload pool, `PROJECT.svc.id.goog`, as its identity.

On a pool that serves the Compute Engine metadata server (`GCE_METADATA`), the
node's service account credentials stay exposed to workloads, and concealment
does not change that (cited). The lab did not test a `GCE_METADATA` pool, so
that is not checked here.

The GKE page marks `--workload-metadata=SECURE` as deprecated. SECURE is
beta-only: `gcloud beta container node-pools create` takes it (cited), and
`gcloud container node-pools create` (gcloud 575.0.1) accepts only
`GCE_METADATA` or `GKE_METADATA`. Do not use it on the GA track.

Two things follow. Keep the node service account to what the node needs; GKE's
own logging and monitoring agents still use it (cited). And move Pods to
Workload Identity Federation for GKE, which replaces the need for concealment
(cited).

### NetworkPolicy: the metadata address as an egress decision

A NetworkPolicy can stop a Pod reaching the metadata address, but only on a
cluster whose network plugin enforces policy. The Kubernetes docs say a
NetworkPolicy with no enforcing controller has no effect (cited). A
NetworkPolicy has no deny rule: policies only add allowed flows, and a namespace
that has a default-deny egress policy reaches a destination only if a rule
allows it ([02.06](../02-networking/06-network-policies.md)). The catalog Pods
are in that position. Rule 7 of the Bookstore's `60-networkpolicy.yaml` allows
them egress to PostgreSQL, Redis and RabbitMQ, and rule 2 allows DNS. The STS
and S3 calls are blocked until a rule allows them. Add these rules to the
catalog egress, owned by [02.06](../02-networking/06-network-policies.md):

```yaml
# A fragment, not a manifest: rules to add to the catalog egress.
- to:
    - ipBlock:
        cidr: 0.0.0.0/0
        except:
          - 169.254.169.254/32   # the instance metadata address stays out
  ports:
    - { protocol: TCP, port: 443 }   # STS and S3
- to:
    - ipBlock:
        cidr: 169.254.170.23/32   # the EKS Pod Identity agent (AWS only)
  ports:
    - { protocol: TCP, port: 80 }
# GKE Dataplane V2 only. There, the GKE metadata server that Workload
# Identity uses answers at 169.254.169.254, port 80. Add this rule on such a
# cluster, and never on EKS, where that address is IMDS.
- to:
    - ipBlock:
        cidr: 169.254.169.254/32
  ports:
    - { protocol: TCP, port: 80 }
```

The 443 rule is broad because a NetworkPolicy matches IP blocks, not DNS
names, and the STS and S3 addresses are not fixed. The VPC endpoints in
[14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) narrow
it. The metadata address stays excluded in the first rule. The EKS Pod Identity
agent listens on `169.254.170.23`, not on the metadata address, so the second
rule reaches it on port 80 (cited, checked 2026-10-31). That rule is AWS only
and does nothing on GKE.

The GKE rule opens the metadata address on purpose. On a Dataplane V2 cluster,
the metadata server that Workload Identity uses sits at `169.254.169.254`, the
address the first rule leaves out, so without the GKE rule that path times out.
Google's network policy page asks for egress to that address on ports 80 and
8080 there, and to `169.254.169.252/32` on ports 988 and 987 on other clusters
from GKE 1.21.0-gke.1000 (cited, checked 2026-11-04). The lab did not test the
other-cluster rule, and its metadata call used only port 80. In the lab, a
probe Pod that ran as `catalog-sa`, with a DNS rule and the first two rules
applied, timed out on the metadata call. The same call returned the service
account email once the GKE rule was added. The lab cluster ran Dataplane V2
(`ADVANCED_DATAPATH`), which enforced the policy.

## How it works under the hood

- **The projected token is the [Part 05 ch.01](../05-security/01-authn-authz-rbac.md)
  bound token, re-aimed at the cloud.** The kubelet uses the **TokenRequest**
  API to mint a ServiceAccount JWT that is **audience-scoped** (the cloud
  STS) and **bound to the Pod**. The token stops working against the API when
  the Pod or its ServiceAccount is deleted (cited). It is mounted at a
  projected-volume path. The cloud SDK's default credential chain looks there
  through the variables the cloud sets: the AWS web identity variables, the
  Google external-account file, and for Entra `AZURE_FEDERATED_TOKEN_FILE`,
  which Microsoft asks applications to read rather than hard-code (cited). The
  kubelet refreshes the file before it expires (cited), so the app code does
  not change: the SDK does the exchange transparently. GKE is the exception,
  with or without a Google service account: the SDK reads no token file, and
  asks the GKE metadata server instead. In the lab, that server answered Pods
  with `automountServiceAccountToken: false`, including one with no Google
  service account annotation. The projected-token route applies to IRSA, Pod
  Identity, Entra and the Workload Identity Federation external-account
  setups.
- **The trust is `iss` + `aud` + `sub`, and it fails closed.** The cloud checks
  the JWT's signature against the cluster's public keys, fetched from the
  registered OIDC issuer. It then checks that `aud` is the expected audience
  and that `sub` equals `system:serviceaccount:<NS>:<SA>`. A wrong namespace, a
  misspelt ServiceAccount, a missing OIDC provider or the wrong audience makes
  the exchange fail. The STS API documents `InvalidIdentityToken` for a token
  it cannot validate, and `IDPRejectedClaim` for a claim the identity provider
  rejected (checked 2026-10-31, cited). A missing OIDC provider, or an audience
  that the provider's client ID list does not contain, also gives
  `InvalidIdentityToken`, so the provider's settings in IAM are the place to
  look for those. A `sub` or `aud` condition in the role's trust policy that
  does not match gives a different error: AccessDenied, with a message that
  names the action (`sts:AssumeRoleWithWebIdentity`) and not the condition.
  Compare the trust policy's conditions with the token's claims, and read the
  CloudTrail event for the call. A trust condition that does not match is a
  refused assume-role call, not a weaker credential. When a Pod reports that it
  has no identity, check the trust object first. That triple is the boundary
  for a cluster's token. A CI job's token carries more claims to pin (2e).
- **Credentials leave an audit trail that names the ServiceAccount.** An
  `AssumeRoleWithWebIdentity` call can write a CloudTrail entry that includes
  the token's subject, so the trail shows which ServiceAccount assumed the role
  (cited). Use the trail for review. The audit practice itself is
  [05.08](../05-security/08-audit-detection-and-incident-response.md).
- **Why this beats a static key, structurally.** A static key is a *bearer
  secret*: possession is access, forever, from anywhere. A federated credential
  is *minted on demand from an identity the cluster vouches for, scoped to one
  SA*, and it expires. The default session for `AssumeRoleWithWebIdentity` lasts
  one hour (cited), up to the role's maximum. There is **no secret at rest**
  (nothing to encrypt, leak, commit, or rotate), the **blast radius is one
  workload's role**, and **revocation is quick** (delete the trust,
  association, binding or credential; there is no key to hunt down). This is
  why [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md)'s
  "no long-lived secrets" principle holds here by architecture, not by policy.
- **The node's role is a second, shared identity.** The node's instance role is
  also an IAM principal. Its path to Pods is closed by the metadata section
  above. Keep the node role to what the node components need: the kubelet's
  bootstrap permissions and the CNI's networking permissions, which the AWS
  managed worker node policies cover (cited). Controllers such as the EBS CSI
  driver and the Load Balancer Controller take their own IRSA or Pod Identity
  roles, and no workload's permissions go on the node role.
- **IRSA vs Pod Identity, mechanically.** IRSA: an IAM **OIDC provider** per
  cluster, a per-role **trust policy** with `sub`/`aud` conditions, and a
  webhook that acts on the ServiceAccount's `role-arn` annotation. Pod
  Identity: an agent on each node, reached at the link-local address EKS puts
  in the Pod's environment, and an API-side **PodIdentityAssociation** (SA to
  role). The role trust names `pods.eks.amazonaws.com`, and the Pod gets its own
  projected token for that audience (cited). Pod Identity needs no OIDC provider
  and no annotation, which removes bookkeeping at scale (cited). **GKE WI** uses
  an IAM binding: `roles/iam.workloadIdentityUser` on the Google service account
  for the member `PROJECT.svc.id.goog[NS/KSA]`, and Workload Identity Federation
  grants roles to the principal directly (cited). **Entra WI** uses a federated
  credential keyed on the issuer and the subject, with the token audience
  `api://AzureADTokenExchange` (cited). Four surfaces, the same federation
  underneath.
- **Scope is per-SA, which is *why* one-SA-per-workload (Part 05 ch.01) pays
  off here.** Because the trust matches the `sub` claim, the unit of cloud
  authorization is the ServiceAccount. The Bookstore already has `catalog-sa`,
  `orders-sa`, `storefront-sa` and so on, one per workload ([Part 05
  ch.01](../05-security/01-authn-authz-rbac.md)). Cloud least-privilege is
  therefore nearly free: annotate only the SAs that need cloud, each with its
  own minimal role. The AWS guide recommends one IAM role per application for
  the same reason (cited). A shared SA would force a shared, over-broad cloud
  role, which is the reason that anti-pattern was rejected in Part 05.
- **Revocation is deleting the trust object.** Revoke a workload's access by
  deleting its IAM role trust, its Pod Identity association, its GKE binding or
  its federated credential. Credentials already issued stay valid until they
  expire, so a revocation takes effect for new sessions at once and for old ones
  within the session length. Audit the trust objects, not a key inventory.

## Production notes

> **In production: pick one identity model per platform.** Mixing IRSA, Pod
> Identity and Workload Identity Federation across clusters adds an audit and
> debugging tax. The AWS guide makes the same point about one role per
> application (cited above). Choose a model, document it, and apply it to every
> cluster in the same way.

## Quick Reference

```sh
# EKS IRSA — OIDC provider exists (ch.02 withOIDC); role trust + SA annotation:
aws eks describe-cluster --name $CLUSTER_NAME --query cluster.identity.oidc.issuer
kubectl annotate sa <SA> -n <NS> eks.amazonaws.com/role-arn=arn:aws:iam::<ACCT>:role/<R>
# EKS Pod Identity — agent add-on + an association (no annotation):
aws eks create-addon --cluster-name $CLUSTER_NAME --addon-name eks-pod-identity-agent
aws eks create-pod-identity-association --cluster-name $CLUSTER_NAME \
  --namespace <NS> --service-account <SA> --role-arn arn:aws:iam::<ACCT>:role/<R>
# GKE Workload Identity (GSA method): the IAM binding, then the annotation
gcloud iam service-accounts add-iam-policy-binding \
  <GSA>@<PROJ>.iam.gserviceaccount.com \
  --role roles/iam.workloadIdentityUser \
  --member "serviceAccount:<PROJ>.svc.id.goog[<NS>/<KSA>]"
kubectl annotate sa <SA> -n <NS> iam.gke.io/gcp-service-account=<GSA>@<PROJ>.iam.gserviceaccount.com
# Microsoft Entra Workload ID on AKS:
az identity federated-credential create --identity-name <ID> -g $RG --name <N> \
  --issuer "$ISSUER" --subject system:serviceaccount:<NS>:<SA> --audience api://AzureADTokenExchange
kubectl annotate sa <SA> -n <NS> azure.workload.identity/client-id=<CLIENT-ID>

# Metadata path (AWS): IMDSv2 only, hop limit 1
aws ec2 modify-instance-metadata-options --instance-id <instance-id> \
  --http-tokens required --http-put-response-hop-limit 1

# Verify NO static cloud key exists (it should never):
kubectl get secrets -n <NS>          # there must be NO cloud-key Secret
```

The only Kubernetes-side artifact is an annotated ServiceAccount, with the
baseline's automount line kept. One provider's annotation per ServiceAccount:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog-sa
  namespace: bookstore
  annotations:
    # One cloud annotation per ServiceAccount, for the provider in use.
    # EKS Pod Identity needs none: its association is API-side.
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/bookstore-catalog-s3
    # iam.gke.io/gcp-service-account: bookstore-catalog@your-org.iam.gserviceaccount.com
    # azure.workload.identity/client-id: your-entra-client-id
automountServiceAccountToken: false
```

The IAM role, Google service account or identity carries a least-privilege
policy: the narrowest read action or role, on the narrowest resource the
provider allows. Trust is scoped to `system:serviceaccount:<NS>:<APP>-sa`.
No key is stored anywhere.

For a CI job, the trust pins numeric IDs and a ref. Cited, not run (the full
commands and the credential body are in 2e):

```sh
# GCP provider, in `providers create-oidc`:
--attribute-condition="assertion.repository_owner_id == '<OWNER_ID>' && assertion.repository_id == '<REPO_ID>' && assertion.ref == 'refs/heads/main'"
# Azure, one federated credential per subject:
az ad app federated-credential create --id <APP_ID> --parameters credential.json
```

Checklist:

- [ ] **No static cloud key** anywhere (no Secret, no env, no file): workload
      identity only
- [ ] Trust, association or binding scoped to the **exact**
      `system:serviceaccount:<NS>:<SA>` and the **exact** audience
- [ ] The role, GSA or identity policy is **least-privilege** (the narrowest
      read action or role, on the narrowest resource), not `*`
- [ ] **One SA per workload** ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md));
      annotate only those that need cloud
- [ ] Cluster identity enabled before any workload needs it
      ([ch.02](02-provisioning-and-iac.md)): the OIDC issuer for IRSA and
      Entra, and the workload pool (`PROJECT.svc.id.goog`) for GKE. Pod
      Identity needs neither. For IRSA the webhook fires after a Pod restart,
      and the automount setting is confirmed on your cluster
- [ ] Entra Pods carry the `azure.workload.identity/use` label; Pod Identity
      associations exist in the AWS API
- [ ] **AWS:** IMDSv2 required and hop limit 1 on the node template and the
      running nodes; the node role is minimal
- [ ] **GKE:** Workload Identity Federation for GKE. The metadata concealment
      flag is deprecated.
- [ ] Egress rules leave `169.254.169.254` out on EKS. On GKE Dataplane V2, the
      metadata server at that address must stay reachable on TCP 80. Use an
      enforcing CNI ([02.06](../02-networking/06-network-policies.md))
- [ ] `restricted` refuses host networking (the refusal in Hands-on step 3)
- [ ] Revocation tested = delete the trust object (no key inventory to chase)
- [ ] CI trust pinned to `repository_id` and the owner ID, plus a ref or
      environment, never a name glob alone
- [ ] A workflow job asks for `id-token: write` only where it federates
- [ ] Before a repository opts into immutable subjects, add the new
      credential beside the old one and delete the old one after
      validation

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Explain in two sentences why IRSA is "zero stored secrets": what replaces the AWS access key that lived in a Secret before?**
    <details><summary>Show answer</summary>

    The Pod's projected ServiceAccount token (a short-lived, OIDC-signed JWT with the audience `sts.amazonaws.com`) is exchanged at runtime via `sts:AssumeRoleWithWebIdentity` for temporary AWS credentials scoped to the IAM role named by the SA annotation. No static key ever exists: the projected token is refreshed, and STS issues short-lived sessions, one hour by default. The trust relationship is set up once per cluster (the OIDC provider) and once per workload (the role trust policy), then it is keyless.

    </details>

2. **The `catalog` Pod has a web identity token file and the variables the SDK reads, but its calls fail with an error from STS. What three things do you check?**
    <details><summary>Show answer</summary>

    (1) Does the trust policy's `sub` condition equal `system:serviceaccount:bookstore:catalog-sa`? A namespace or ServiceAccount typo is the most common cause. (2) Does the `aud` condition equal `sts.amazonaws.com`, the audience the token carries? (3) Is the OIDC provider registered in IAM for this cluster's issuer URL? A cluster recreated without re-registering the issuer fails here. Each one is a denied assume-role call, which is the safe failure: the Pod gets no credentials rather than a broader ones. The AccessDenied message does not name the condition, so compare each one with the token's claims.

    </details>

3. **You are migrating from IRSA to EKS Pod Identity. Which guarantees do you keep, and which mechanics change?**
    <details><summary>Show answer</summary>

    Kept: per-workload least privilege, no static keys, short-lived credentials, and a boundary per ServiceAccount. Changed: the role needs a new trust for `pods.eks.amazonaws.com`, so the OIDC trust from IRSA is not reused. The association moves to the EKS API and the annotation goes. The node role must allow `eks-auth:AssumeRoleForPodIdentity`. The Pod's variables change: `AWS_CONTAINER_CREDENTIALS_FULL_URI` points at the agent, and the Pod gets a projected token for the Pod Identity audience. Application code is unchanged in both models.

    </details>

4. **Hands-on, against an AWS account you own: create the IRSA role from 2a, annotate the SA, and check that `aws s3 ls` works from a Pod. Then change the `aud` condition in the trust policy to `wrong-audience`. What do you see?**
    <details><summary>What you should see</summary>

    The Pod still has a token file, and the token is still issued. STS refuses the assume-role call, because the trust condition on `aud` no longer matches the token. The SDK reports AccessDenied for `sts:AssumeRoleWithWebIdentity`, and that message does not name the failed condition. Compare the trust policy's conditions with the token's claims, and read the CloudTrail event for the call. The lesson: the audience is part of the trust contract, not a free string.

    </details>

5. **GKE binds a Google service account to a Kubernetes ServiceAccount with an IAM policy. Why is the Pod-side code simpler than IRSA's?**
    <details><summary>Show answer</summary>

    With GKE's Google service account method, the SDK asks the GKE metadata server for a token, and the server answers with credentials for the bound identity. With IRSA, the SDK exchanges the projected token itself with STS. Both rest on the same federation idea: the member `PROJECT.svc.id.goog[NS/KSA]` names the cluster's workload identity pool. The difference is who performs the exchange. Workload Identity Federation for GKE goes further and grants the role to the ServiceAccount principal, with no Google service account.

    </details>

6. **A Pod has no IRSA or Pod Identity association, on an EKS node with hop limit 2 and IMDSv1 allowed. What can it reach, and which two settings close it?**
    <details><summary>Show answer</summary>

    It can request the node's instance-profile credentials from IMDS. The Pod falls through the SDK's credential chain to the node role, and the hop limit of 2 lets its requests reach IMDS (cited in Further reading). Require IMDSv2 (`--http-tokens required`) and set the hop limit to 1 (`--http-put-response-hop-limit 1`). Either setting alone leaves a path open. The hop limit applies only to the IMDSv2 token (PUT) response, so with IMDSv1 still allowed a Pod's plain GET is answered whatever the hop limit. With IMDSv2 required but hop limit 2, a Pod can still fetch a session token. A Pod on the host network still reaches IMDS, so the `restricted` refusal in Hands-on step 3 has to stay in place.

    </details>

7. **A trust condition `repo:octo-org/octo-repo:*` matched a job's token
   yesterday and stops matching today, with no change to the workflow. Why,
   and what should the condition match instead?**
    <details><summary>Show answer</summary>

    The repository now has the immutable subject, so its `sub` begins with
    `repo:octo-org@123456/octo-repo@456789:`, and the name glob does not match
    that string. The lab's immutable payload was denied by the name condition
    for this reason (2e). The same glob also allowed a recycled name, so the
    name was never a safe boundary. Match the numeric IDs instead:
    `repository_id` and `repository_owner_id`, plus a ref or environment. On
    Azure, the flexible form matches `sub` and `repository_id` in one
    expression, and Microsoft's immutable-subjects page gives an example.

    </details>

8. **A ServiceAccount is deleted and created again with the same name. What
   changes in its token, and what does a trust that matches only `sub`
   miss?**
    <details><summary>Show answer</summary>

    The `sub` stays `system:serviceaccount:<NS>:<NAME>`. The
    `kubernetes.io.serviceaccount.uid` claim changes, as the lab's before and
    after tokens show (2f). A trust that matches `sub` alone accepts both
    ServiceAccounts, so it cannot tell a reused name from the original. Limit
    who may create ServiceAccounts in the namespace
    ([05.01](../05-security/01-authn-authz-rbac.md)). A stronger trust would
    have to match a claim that changes on recreation. The lab did not test
    one.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.10: Identity** (workload
  identity, token mechanics, and bridging Kubernetes identity to cloud IAM in
  production, the production framing for this whole chapter) and **ch.7:
  Secret Management** (why a static cloud key in a Secret is the wrong model).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.26: Access Control** (the
  authentication/authorization model and least-privilege identity as a
  pattern, extended here across the cloud trust boundary).
- Checked 2026-10-31 unless marked. Cloud behaviour cited, not run, except
  where the text names a lab run.
  - EKS IAM roles for service accounts (IRSA)
    <https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html>
  - EKS Pod Identity: association
    <https://docs.aws.amazon.com/eks/latest/userguide/pod-id-association.html>,
    how it works
    <https://docs.aws.amazon.com/eks/latest/userguide/pod-id-how-it-works.html>,
    and the agent add-on
    <https://docs.aws.amazon.com/eks/latest/userguide/pod-id-agent-setup.html>
  - EKS best practices, identity and access management
    <https://docs.aws.amazon.com/eks/latest/best-practices/identity-and-access-management.html>
    (instance profile restriction, hop limit, automount)
  - EC2 instance metadata options
    <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html>
  - STS AssumeRoleWithWebIdentity
    <https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRoleWithWebIdentity.html>
  - GKE Workload Identity (checked 2026-11-04)
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/workload-identity>
    and its concepts
    <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity>
  - GKE metadata concealment (checked 2026-11-04)
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/protecting-cluster-metadata>
  - GKE network policy, metadata server egress (checked 2026-11-04)
    <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy>
  - Google Cloud IAM, access change propagation (checked 2026-11-04)
    <https://docs.cloud.google.com/iam/docs/access-change-propagation>
  - Microsoft Entra Workload ID on AKS
    <https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview>
  - Kubernetes ServiceAccounts and token projection
    <https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/>
  - Kubernetes NetworkPolicy
    <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
  - Kubernetes Pod Security Standards
    <https://kubernetes.io/docs/concepts/security/pod-security-standards/>
- Checked 2026-12-21 (sources for 2e to 2h):
  - GitHub changelog, immutable subject claims for Actions OIDC tokens,
    dated 2026-04-23 and edited 2026-06-10 (checked 2026-12-21)
    <https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens/>
  - GitHub, OIDC reference for Actions (checked 2026-12-21)
    <https://docs.github.com/en/actions/reference/security/oidc>
  - GitHub REST API, Actions OIDC customisation (checked 2026-12-21)
    <https://docs.github.com/en/rest/actions/oidc>
  - GitHub, OIDC in Google Cloud (checked 2026-12-21)
    <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-google-cloud-platform>
  - GitHub, OIDC in Azure (checked 2026-12-21)
    <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-azure>
  - Google Cloud, workload identity federation with deployment pipelines
    (checked 2026-12-21)
    <https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines>
  - Microsoft Entra, create a federated identity credential trust
    (checked 2026-12-21)
    <https://learn.microsoft.com/en-us/entra/workload-id/workload-identity-federation-create-trust>
  - Microsoft Entra, GitHub immutable subjects (checked 2026-12-21)
    <https://learn.microsoft.com/en-us/entra/workload-id/workload-identities-github-immutable-subjects>
  - Microsoft Entra, flexible federated identity credentials, preview
    (checked 2026-12-21)
    <https://learn.microsoft.com/en-us/entra/workload-id/workload-identities-flexible-federated-identity-credentials>
  - Kubernetes, service accounts admin: token claims (checked 2026-12-21)
    <https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/>
  - Kubernetes, projected volumes (checked 2026-12-21)
    <https://kubernetes.io/docs/concepts/storage/projected-volumes/>

[lab-script]: ../examples/security-lab/labs/10-03-ci-federation.sh
[sub-by-trigger]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md#mental-model
[gh-oidc-gcp]: https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-google-cloud-platform
[gh-oidc-azure]: https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-azure
[wf-10-03]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/bd559863b35acbbb9ffced2e2e4e19d725b5607c/.github/workflows/lab-10-03-runner-side.yml
[run-lab]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50908704740
[run-wf]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50837259499
