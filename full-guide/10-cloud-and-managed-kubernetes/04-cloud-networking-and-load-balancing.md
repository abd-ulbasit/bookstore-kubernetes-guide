# 04: Cloud networking and load balancing

> What changes about [Part 02](../02-networking/01-networking-model.md) on a
> real cloud: the **cloud CNI landscape** (AWS **VPC CNI** = a real VPC IP per
> Pod, **ENI/IP density limits** and **prefix delegation**; GKE/AKS CNIs;
> **Cilium** as a cloud CNI: the eBPF depth), Pod/Service **CIDRs and IP
> exhaustion**, **private clusters / egress** (NAT, private endpoints); cloud
> **L4/L7 load balancing**: the **AWS Load Balancer Controller**
> (`Service type=LoadBalancer`→NLB, Ingress→ALB, `IngressClass`/annotations),
> GKE **GCLB / container-native (NEG)**, AKS **LB / AGIC**;
> `Service` annotations vs **Gateway API** on cloud; **ExternalDNS**; and
> **which managed CNIs actually enforce NetworkPolicy**: applied by exposing
> the Bookstore `storefront` through a cloud LB + an ExternalDNS hostname,
> conceptually mapped onto the existing
> [`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml) /
> [`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml).

**Estimated time:** ~60 min read · ~110 min hands-on

**Prerequisites:** [Part 02 ch.01](../02-networking/01-networking-model.md): networking model this chapter maps onto cloud CNIs · [Part 02 ch.05](../02-networking/05-gateway-api.md): Gateway API contrasted with cloud LB annotations · [Part 02 ch.07](../02-networking/07-service-data-path.md): the health-check node port, probed by hand · [ch.03](03-cloud-identity.md): workload identity for the controllers

**You'll know after this:**

- compare AWS VPC CNI / Cilium / GKE / AKS CNIs and their NetworkPolicy support
- diagnose Pod-IP exhaustion and apply prefix delegation as the fix
- wire AWS Load Balancer Controller for NLB (L4) and ALB (L7) traffic
- restrict the API server endpoint and each load balancer to the networks that
  need them
- configure ExternalDNS to keep DNS records in sync with Service/Ingress changes
- choose between cloud-LB annotations and Gateway API for a given exposure
- read a load balancer's address, status fields and health view on kind, and
  name each provider's cross-zone default and what it costs

<!-- tags: cloud, networking, cilium, vpc-cni, eks, aks -->

## Why this exists

[Part 02](../02-networking/01-networking-model.md) built the Bookstore's whole
network on kind: a flat Pod LAN, ClusterIP Services, a Traefik controller
behind `kind`'s port-map, NetworkPolicy enforced by kindnet. Every
one of those pieces *changes shape* on EKS/GKE/AKS, and the changes are
exactly where cloud networking incidents come from:

1. **`type: LoadBalancer` does nothing on a stock kind cluster, and the wrong
   thing on a misconfigured cloud.**
   [Part 02 ch.02](../02-networking/02-services.md) noted a `LoadBalancer`
   Service stays `<pending>` with no cloud. [Step 4a][step-4a] adds an
   emulated load balancer to kind with cloud-provider-kind. On a cloud
   it provisions a *real, billed* load balancer, and one per Service unless
   you front them with an Ingress/Gateway ([Part 02 ch.04](../02-networking/04-ingress.md)).
   Getting the *type*, the *scheme* and the *source ranges* right is the
   difference between an internal NLB and an accidental public database.
2. **Pod IPs come from the VPC now, and you can run out.** kind's Pod CIDR is
   imaginary. AWS's **VPC CNI** gives every Pod a **real routable VPC IP** out
   of your subnets, so subnet sizing, ENI limits, and **IP exhaustion** are
   suddenly a hard scaling ceiling the Bookstore never hit on kind. The range
   arithmetic is worked in
   [02.02 step 6c](../02-networking/02-services.md#step-6c-the-address-plan).
3. **NetworkPolicy can be a silent no-op, again, but for cloud reasons.**
   [Part 02 ch.06](../02-networking/06-network-policies.md) hammered "the CNI
   must enforce policy or it does nothing". On managed clusters the *default*
   CNI may not enforce: enforcement is a separate switch, so
   `60-networkpolicy.yaml` applies cleanly and protects nothing until the right
   dataplane or add-on is on.
4. **The control plane is reachable from the internet unless you close it.**
   EKS creates a public API endpoint by default, AKS gives the API server a
   public IP by default, and a GKE control plane accepts any external address
   until authorised networks are set. The API server is the most powerful door
   in the cluster, so its exposure is the first decision, not the last.

This chapter is the cloud refraction of Part 02: the same Services/Ingress/
Gateway/NetworkPolicy objects (**unchanged**: that is the point), wired into
the cloud's VPC, CNI, and load balancers. The reference is *Production
Kubernetes* (Pod Networking / Service Routing).

> **Nothing in this chapter runs on AWS or AKS.** Their load balancer, DNS and
> CNI behaviour is cited from each provider's documentation (checked
> 2026-10-31, links under Further reading), not run. The cross-zone and Azure
> load balancer notes are cited the same way, checked 2026-12-21 (the GKE
> Service parameters page again on 2026-12-22). The GKE
> notes say what was run on GKE 1.37.1-gke.1552000 (2026-11-04). What also
> runs is on kind lab clusters: the dry-runs that show the Bookstore objects are
> unchanged, one Service that shows what a cloud controller is asked to build,
> and [step 4a][step-4a], where cloud-provider-kind gives a Service on kind an
> address. Placeholders only: no account IDs, certificate ARNs or public
> addresses.

## Mental model

**On a cloud the Kubernetes network objects don't change; they become
*instructions to a controller that programs cloud infrastructure*. The CNI
puts Pods in your VPC; a load-balancer controller turns Service/Ingress into a
real cloud LB; ExternalDNS turns the LB's address into a DNS name.**

- **The CNI is now a VPC integration, not an overlay.** kind's kindnet is a
  toy. On EKS the **Amazon VPC CNI** assigns each Pod a **real secondary IP on
  an ENI** in your subnet. Pods are first-class VPC citizens (great for
  security-group/routing integration, but **Pod density per node is bounded by
  ENI×IP limits**, and **subnet IPs are a finite, shareable pool**). GKE's
  default CNI is VPC-native too (alias IP ranges), and so are the AKS node-subnet and
  pod-subnet modes of Azure CNI (the AKS default, Overlay, is not: see [10.12](12-aks-for-eks-engineers.md)). **Cilium**
  (eBPF) is the high-performance, policy-rich choice across all three:
  kube-proxy-free, identity-aware, with FQDN policy.
- **A Service/Ingress is a *request for cloud infrastructure*.** `Service
  type=LoadBalancer` → the cloud LB controller provisions an **L4 LB** (AWS
  **NLB**, GCP/Azure L4 LB) pointing at the Service. An **Ingress** ([Part 02
  ch.04](../02-networking/04-ingress.md)) → an **L7 LB** (AWS **ALB**, GCP
  **GCLB**, Azure **App Gateway via AGIC**); *or* an in-cluster controller
  (Traefik, in this guide) fronted by an L4 LB. The object is desired state; the
  **controller reconciles real cloud LBs**: the [Part 02
  ch.04](../02-networking/04-ingress.md) reconcile loop, with the cloud as the
  dataplane.
- **Annotations are the cloud-specific tuning surface (and the lock-in).**
  Internal-vs-internet, TLS cert (ACM/Google-managed/Key Vault), health-check
  path, target-type (instance vs **IP/`ip-target`** = direct-to-Pod), idle
  timeout: all **provider-specific annotations** on the Service/Ingress. This
  is exactly the [Part 02 ch.04](../02-networking/04-ingress.md)→[ch.05](../02-networking/05-gateway-api.md)
  portability problem; **Gateway API** ([Part 02 ch.05](../02-networking/05-gateway-api.md))
  is the typed, portable alternative, with managed implementations (GKE
  Gateway, AWS Gateway API / VPC Lattice).
- **ExternalDNS closes the last gap.** A cloud LB gets a generated address
  (`a1b2…elb.amazonaws.com`). **ExternalDNS** watches Services/Ingresses and
  writes the **DNS records** (Route 53 / Cloud DNS / Azure DNS) so
  `bookstore.your-org.com` resolves to the LB; declaratively, no manual DNS.
- **Private clusters and egress are a deliberate posture.** Production
  clusters often have **private nodes/endpoint** (no public node IPs); Pods
  reach the internet via a **NAT gateway**, and the apiserver via a **private
  endpoint**. Egress is then a designed path (NAT + tight NetworkPolicy
  `ipBlock`: [Part 02 ch.06](../02-networking/06-network-policies.md)), not an
  open default.

The trap to hold onto: **the Bookstore's `40-services.yaml`/`50-ingress.yaml`/
`51-gateway.yaml`/`60-networkpolicy.yaml` do not change**; what changes is the
*controller* that interprets them and the *cloud infra* it builds. Confusing
"the object" with "the cloud thing the controller built from it" is the source
of most cloud-networking confusion (and orphaned-LB bills).

## Threats and controls

| Threat | Control in this chapter | Goes deeper |
|---|---|---|
| The API server answers the whole internet | A private endpoint, or a public endpoint limited to authorised networks (Hands-on step 1) | Who may act once connected: [ch.03](03-cloud-identity.md), [05.01](../05-security/01-authn-authz-rbac.md) |
| A `type: LoadBalancer` Service exposes an internal workload | An internal scheme chosen on purpose, and source ranges on any public one (Hands-on step 3) | The Pod-level rules behind it: [Part 02 ch.06](../02-networking/06-network-policies.md) |
| Nodes with public IPs are reachable directly | Private nodes, with egress through NAT (Mental model) | Egress rules: [Part 02 ch.06](../02-networking/06-network-policies.md) |
| A load balancer emulator on a lab host reaches the Docker daemon and publishes an unauthenticated admin port on every host interface | Run it only on a machine you own that nothing else can reach, or block inbound traffic to the ephemeral port range with a host firewall. Use a kind cluster that is deleted afterwards, with no other kind cluster present, and stop the tool when done (step 4a) | [Docker security][docker-security] |
| A NetworkPolicy is accepted but never enforced | Turn on the enforcer and prove a denied connection is refused (How it works) | [Part 02 ch.06](../02-networking/06-network-policies.md) |

Only threats specific to cloud exposure are listed. The baseline for the
workloads behind these Services is in
[01.01](../01-core-workloads/01-pods.md#baseline).

## Diagrams

### Diagram A: internet → cloud LB → controller → Service → Pod (Mermaid)

The north-south path on a managed cluster. The Bookstore objects are
unchanged; the cloud LB + DNS are what the controllers add.

```mermaid
flowchart TB
    usr(["Browser<br/>https://bookstore.your-org.com"])
    dns["Cloud DNS (Route53/Cloud DNS/Azure DNS)<br/>record written by ExternalDNS"]

    subgraph cloud["Cloud VPC (your account)"]
        lb["Cloud Load Balancer<br/>ALB (Ingress) / NLB (Service type=LB)<br/>provisioned by the LB CONTROLLER<br/>from the unchanged Bookstore object<br/>scheme is a choice: internal or internet-facing"]
        subgraph k8s["Managed Kubernetes cluster"]
            ctrl["AWS LB Controller / GKE / AGIC<br/>(watches Ingress/Service,<br/>programs the cloud LB)"]
            subgraph ns["bookstore namespace (unchanged manifests)"]
                ingobj["Ingress 50- / Gateway 51-<br/>(DATA — same file as Part 02)"]
                ssf["Service: storefront :80"]
                psf["storefront Pods :8080<br/>(VPC CNI: real VPC IP per Pod)"]
                scat["Service: catalog :80"]
                pcat["catalog Pods :8080"]
            end
        end
    end

    usr -->|resolve| dns --> usr
    usr -->|HTTPS| lb
    ingobj -.->|"watched: controller programs the LB"| ctrl
    ctrl --> lb
    lb -->|"/  -> storefront (target-type ip = direct to Pod)"| ssf --> psf
    lb -->|"/api/books -> catalog"| scat --> pcat
```

### Diagram B: LB type → annotation/controller table (ASCII)

```
 WHAT KUBERNETES OBJECT -> WHAT CLOUD LB -> VIA WHICH CONTROLLER ────────────

  K8s object             AWS                 GCP (GKE)          Azure (AKS)
  ─────────────────────────────────────────────────────────────────────────
  Service type=          NLB (L4)            L4 LB              L4 LB (Standard
   LoadBalancer           via AWS LB Ctrl     (built-in)         LB) (built-in)
  Ingress (L7)           ALB                 GCLB (External/    App Gateway via
                          via AWS LB Ctrl     Internal Ingress)  AGIC, AGC, OR
                          (IngressClass=alb)  (built-in Ingress) Traefik+LB
  in-cluster controller  Traefik             Traefik            Traefik
   (Part 02 ch.04)        + an NLB in front   + an L4 LB         + an L4 LB
  Gateway API            AWS Gateway API     GKE Gateway        Istio/Envoy/
   (Part 02 ch.05)        (VPC Lattice) /     (GCLB, native)     Cilium Gateway
                          Envoy/Cilium GW
  ─────────────────────────────────────────────────────────────────────────
  KEY ANNOTATIONS (provider-specific = lock-in; Gateway API = portable):
   internal      :  AWS  aws-load-balancer-scheme: "internal" (also the default)
                    AKS  service.beta.kubernetes.io/azure-load-balancer-internal:"true"
   direct-to-Pod :  AWS  alb.ingress.kubernetes.io/target-type: ip (Ingress)
                    AWS  aws-load-balancer-nlb-target-type: ip (Service)
                    GKE  NEG (container-native) | AKS  cloud-provider-azure annotations
   TLS cert      :  AWS ACM ARN | GKE ManagedCertificate | AKS Key Vault/AGIC
   DNS name      :  external-dns.alpha.kubernetes.io/hostname (ExternalDNS, all)
  KEY SPEC FIELD (a Service spec field, not an annotation):
   internal      :  GKE  spec.loadBalancerClass:
                         networking.gke.io/l4-regional-internal

  RULE: type=LoadBalancer = ONE cloud LB + bill PER Service. Front many
        Services with ONE Ingress/Gateway (Part 02 ch.04/05) to share an LB,
        TLS, and a hostname — exactly why the Bookstore uses 50-/51-.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter edits **none** of
[`40-services.yaml`](../examples/bookstore/raw-manifests/40-services.yaml),
[`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml),
[`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml), or
[`60-networkpolicy.yaml`](../examples/bookstore/raw-manifests/60-networkpolicy.yaml).
Cloud settings go in overlays. The overlays are **illustrative** and need a
cloud account to run. The kind steps, the GKE notes and [step 4a][step-4a]
were run. Step 4a is a second recording: kind with cloud-provider-kind, made
with `examples/security-lab/labs/10-04-lb.sh` on a GitHub-hosted runner, and
the header of
[`evidence/10-04.txt`](../examples/security-lab/evidence/10-04.txt) gives the
run URL. It is tier A, and the script refuses to start while another kind
cluster exists.

**Cited, not run** (checked 2026-12-21). The sources are in Further reading.

- Gateway API on cloud-provider-kind. The lab switches it off with
  `--gateway-channel disabled`, so no CRDs are installed
  ([README][cpk-readme]).
- Cross-zone behaviour on AWS, GCP and Azure. Kind nodes are not zones, and
  cloud-provider-kind has no cross-zone setting
  ([cross-zone section][cross-zone]).
- Azure Standard Load Balancer annotations and health probes, and the
  Application Gateway for Containers annotations. There is no Azure account.
- What AWS, GCP and Azure load balancers do when every backend is unhealthy.
  Step 4a gives only the lab's fail-closed result.
- Per-GB inter-zone prices for AWS and Azure. The pages read did not state
  them, so the chapter quotes none.
- Whether Application Gateway for Containers spreads across zones by default.
  Its overview lists only "availability zone resiliency".

The manifests here are Services, Ingress and NetworkPolicy objects with no pod
template, so the workload baseline
([01.01](../01-core-workloads/01-pods.md#baseline)) has nothing to attach to.
Overlays are fragments that a Kustomize patch or Helm value merges into the
canonical object. The one complete manifest the reader applies is the
`storefront-lb` Service in step 3.

### 1. Set who can reach the API server

The API server endpoint belongs to the cluster, not to a Service, so it is set
first. Each cloud offers two controls: a **private endpoint**, reachable only
from the VPC or a connected network, and a list of **authorised networks** for
the public endpoint. The settings below are cited, not run.

- **EKS.** New clusters have the public endpoint on and the private endpoint
  off ([EKS endpoint access][eks-endpoint]). Turn the public endpoint off for
  a cluster that CI and operators reach over a connected network. If you keep
  it, the public access CIDRs restrict it. They do not touch the private
  endpoint. EKS recommends enabling the private endpoint too, or including the
  addresses that nodes use to reach the public one. The cluster security group
  guards the private endpoint.
- **GKE.** `--enable-private-nodes` gives nodes no external IP addresses.
  `--enable-private-endpoint` turns off the external endpoint. Without
  `--enable-master-authorized-networks` and `--master-authorized-networks`, the
  control plane accepts any external address. Private nodes need Cloud NAT for
  outbound internet access ([GKE private clusters][gke-private]).
- **AKS.** `--enable-private-cluster` puts the API server behind a private
  endpoint in the cluster's virtual network
  ([AKS private clusters][aks-private]).
  Authorised IP ranges limit only the public API server, so they do not apply
  to a private cluster. They need the Standard load balancer, allow up to 200
  ranges, and take up to two minutes to take effect
  ([AKS authorised ranges][aks-ip-ranges]).

Before you tighten any of these, confirm that your CI runners and admin
networks are on the list, or you lock yourself out. A sketch of the AKS
restriction, with a placeholder for your admin range:

```sh
# AKS, cited and not run: limit the public API server to one network.
# Set RESOURCE_GROUP and CLUSTER_NAME to the values of your cluster, and
# ADMIN_CIDR to your admin range, before you run it.
az aks update \
  --resource-group $RESOURCE_GROUP \
  --name $CLUSTER_NAME \
  --api-server-authorized-ip-ranges $ADMIN_CIDR
```

### 2. Install the cloud LB controller + ExternalDNS (Helm, pinned)

Per the guide's hard rule: **add-ons via Helm with a pinned chart version,
never `kubectl apply -f .../releases/latest/download/<PINNED-FILE>.yaml`**
(that 404s the moment a newer release ships; the same rule Part 06/07/08 used
for KEDA, kube-prometheus-stack, Velero):

Each add-on gets a namespace of its own, labelled `restricted`, the strictest
Pod Security level. Neither goes into `kube-system`, the namespace the
cluster's own components use. The LB controller chart leaves its
`securityContext` capabilities commented out and sets no seccomp profile, so
the flags below set both. They also pin the image by digest. The ExternalDNS
chart's defaults already meet `restricted`, so its install needs only the
namespace label and the digest pin. Both digests are the multi-arch index
digests that the registries returned for the pinned tags on 2026-10-31.

```sh
# Chart versions are the current releases from `helm show chart`, checked
# 2026-10-31. Run `helm show chart` again before you copy them.
# Set CLUSTER_NAME, AWS_REGION and VPC_ID to the values of your cluster first.

kubectl create namespace aws-load-balancer-controller
kubectl label namespace aws-load-balancer-controller \
  pod-security.kubernetes.io/enforce=restricted

# AWS Load Balancer Controller (lead path). It needs an IRSA role (ch.03) so
# the controller Pod can call ELB APIs with NO static key. The role's trust
# policy must name this namespace and ServiceAccount in its `sub` condition:
# system:serviceaccount:aws-load-balancer-controller:aws-load-balancer-controller
helm repo add eks https://aws.github.io/eks-charts && helm repo update
helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n aws-load-balancer-controller --version 3.6.2 \
  --set clusterName=$CLUSTER_NAME \
  --set region=$AWS_REGION \
  --set vpcId=$VPC_ID \
  --set image.tag="v3.6.2@sha256:fd51f0ec82f8d357837aa57fdfaa4fca7137b75f25a09b421d95c425c9dc2d94" \
  --set podSecurityContext.seccompProfile.type=RuntimeDefault \
  --set 'securityContext.capabilities.drop[0]=ALL' \
  --set securityContext.runAsUser=65532 \
  --set resources.requests.cpu=100m \
  --set resources.requests.memory=128Mi \
  --set resources.limits.memory=128Mi \
  --set serviceAccount.create=true \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=arn:aws:iam::123456789012:role/aws-lb-controller
# (the role's policy is AWS's published least-priv LB-controller policy; the
#  SA→role trust is IRSA from ch.03, so there are zero static keys.)

kubectl create namespace external-dns
kubectl label namespace external-dns pod-security.kubernetes.io/enforce=restricted

# ExternalDNS (writes Route53 records from Ingress/Service hosts), also IRSA:
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ && helm repo update
# txtOwnerId names this instance in a TXT "registry" record. It is mandatory
# when more than one ExternalDNS shares a zone, and it lets policy=sync delete
# only the records this instance created. The chart requires policy and gives
# it no default, so it is set explicitly.
helm install external-dns external-dns/external-dns -n external-dns --version 1.23.0 \
  --set provider=aws \
  --set "domainFilters[0]=your-org.com" \
  --set policy=sync \
  --set "txtOwnerId=$CLUSTER_NAME" \
  --set image.tag="v0.23.0@sha256:1854499e2b08cee47c40a08e356bff20dcb192dbcfde8378fc3f900f12cad5a3" \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=arn:aws:iam::123456789012:role/external-dns
```

`region` and `vpcId` are set because the controller otherwise reads them from
the instance metadata service. ch.03 sets the node's hop limit to 1, and a Pod
adds a network hop beyond the node, so a Pod's metadata request does not
return. The AWS installation page says the controller needs a hop limit of 2 or
higher for that introspection, or the region and VPC passed as flags
([AWS LB Controller installation][aws-lb-install]). This chapter passes the
flags and keeps ch.03's hop limit of 1, so the node stays closed. Pass
`vpcTags` in place of `vpcId` if your VPC is found by tags; the chart lists the
two as alternatives.

GKE/AKS equivalents: GKE's Ingress and Gateway controllers are built in (no
controller to install; annotate the object, and enable the Gateway API as
step 4 shows); AKS uses the **App Gateway Ingress Controller (AGIC)** add-on,
Application Gateway for Containers
([How it works](#how-it-works-under-the-hood)), or an in-cluster controller
such as Traefik. ExternalDNS takes
`provider=google` or `provider=azure`, but the auth differs on GKE. The IRSA
annotation above does not carry over. On GKE, grant `roles/dns.admin` to the
`principal://` Workload Identity member for the ExternalDNS Kubernetes service
account, or use static credentials
([ExternalDNS GKE tutorial][external-dns-gke], checked 2026-11-04). The GKE
path is cited, not run, because it needs a Cloud DNS zone.

### 3. The Bookstore objects, unedited, with cloud overlays

The Bookstore's edge is already
[`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml) (or
[`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml)) from
[Part 02 ch.04](../02-networking/04-ingress.md)/[ch.05](../02-networking/05-gateway-api.md).
On cloud it needs **only added annotations + a cloud `IngressClass`**: shown
as an *illustrative overlay*, **canonical files unedited** (this is what a
prod Kustomize overlay patch or a Helm value would inject):

```yaml
# illustrative overlay fragment: a Kustomize patch or a Helm value merges it
# into the EXISTING Ingress from 50-ingress.yaml. The base file is not edited.
# The fragment has no kind of its own, so nothing applies it alone.
metadata:
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing   # a choice: the default is internal
    alb.ingress.kubernetes.io/target-type: ip           # direct to Pod (VPC CNI)
    alb.ingress.kubernetes.io/certificate-arn: arn:aws:acm:us-east-1:123456789012:certificate/abcd
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS":443}]'
    # IPv4 defaults to 0.0.0.0/0, and dualstack to both ranges. Set them on purpose.
    alb.ingress.kubernetes.io/inbound-cidrs: '0.0.0.0/0,::/0'
    # The base paths are Prefix paths, which the controller reads as they are.
    # The services serve /books and /orders, and the base file leaves the strip
    # of /api to a Traefik Middleware that this controller does not read. A
    # url-rewrite transform strips the /api/<svc> prefix instead. The name
    # after "transforms." is the backing Service's name.
    alb.ingress.kubernetes.io/transforms.catalog: '[{"type":"url-rewrite","urlRewriteConfig":{"rewrites":[{"regex":"^/api/books(/|$)(.*)$","replace":"/$2"}]}}]'
    alb.ingress.kubernetes.io/transforms.orders: '[{"type":"url-rewrite","urlRewriteConfig":{"rewrites":[{"regex":"^/api/orders(/|$)(.*)$","replace":"/$2"}]}}]'
    external-dns.alpha.kubernetes.io/hostname: bookstore.your-org.com   # ExternalDNS
spec:
  ingressClassName: alb                  # the cloud controller, not traefik
  # spec.tls is removed: ACM terminates TLS, and the bookstore-tls Secret belongs
  # to Traefik.
  rules:
    - host: bookstore.your-org.com       # the host ExternalDNS publishes
      # http paths: the same Prefix paths as 50-ingress.yaml
```

```sh
# Cited, not run: needs a cloud account. Applying the overlay makes the
# controller provision an ALB, and ExternalDNS writes bookstore.your-org.com
# to point at it.
kubectl get ingress bookstore -n bookstore     # ADDRESS = the ALB DNS name
kubectl describe ingress bookstore -n bookstore  # events: ALB provisioned/programmed
# ExternalDNS log shows the Route53 upsert; then:
curl https://bookstore.your-org.com/api/books   # internet -> ALB (transform strips the prefix) -> catalog
```

Two changes make the base Ingress work on the ALB. The host becomes the DNS
name ExternalDNS publishes, because the ALB matches the Ingress host and
`bookstore.localdev.me` is a kind name. The `/api/<svc>` strip moves from
Traefik's Middleware into a `transforms` annotation per backend. The paths stay
as they are, because they are `Prefix` paths and need no regex setting. The AWS
page gives the `url-rewrite` shape with a `$1` capture reference
([AWS LB Controller Ingress annotations][aws-lb-ing]). The `$2` form above has
the same shape, but this chapter has not run it on an ALB, so check it in the
cloud before you rely on it.

For a pure L4 exposure of just `storefront` (no L7 routing), the Service
`type: LoadBalancer` form is the alternative. It gets one cloud load balancer
and one bill per Service, which is why the Bookstore prefers the shared
Ingress above. The manifest below is complete, and it is the one manifest in
this chapter that you apply. On AWS it is internal on purpose. A public NLB
is one changed annotation away, and that change is a decision you make, not a
default. Save it as `storefront-lb.yaml`.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: storefront-lb
  namespace: bookstore
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal
    service.beta.kubernetes.io/aws-load-balancer-target-group-attributes: preserve_client_ip.enabled=true
    service.beta.kubernetes.io/load-balancer-source-ranges: 10.0.0.0/16
spec:
  type: LoadBalancer
  loadBalancerSourceRanges:
    - 10.0.0.0/16                       # the clients allowed through: replace
  allocateLoadBalancerNodePorts: false  # the NLB targets Pod IPs directly
  selector:
    app: storefront                     # same selector as 40-services.yaml
  ports:
    - name: http
      port: 80
      targetPort: http                  # -> container's named port 8080
```

- `aws-load-balancer-type: external` hands the Service to the AWS Load Balancer
  Controller instead of the in-tree provider. Do not add it to a Service that
  already exists ([AWS Service annotations][aws-lb-svc]).
- `aws-load-balancer-scheme: internal` keeps the NLB private. The controller
  defaults to internal too, so the line records the decision. Internet-facing
  would expose every port in `spec.ports` to the internet, filtered only by the
  source ranges.
- GKE ignores the `aws-*` annotations. Without `spec.loadBalancerClass` or a
  GKE internal annotation, the Service gets a public EXTERNAL-IP, so the
  `internal` wording in this section is AWS-only. Observed on GKE
  1.37.1-gke.1552000 (2026-11-04): the manifest above had an EXTERNAL-IP by
  the check at 67 seconds after apply, behind a regional external forwarding
  rule. For an internal load balancer on GKE, set `spec.loadBalancerClass` to
  `networking.gke.io/l4-regional-internal`. A separate test Service with that
  class got an internal address and an internal forwarding rule. Google
  documents that class for GKE 1.33.1-gke.1779000 and later with subsetting
  on, which GKE 1.36 and later enables, and a
  `networking.gke.io/load-balancer-type: "Internal"` annotation for all
  versions ([GKE Service parameters][gke-lb-params], checked 2026-11-04).
- `loadBalancerSourceRanges` is the Kubernetes field for the client CIDRs
  allowed through, and the AWS annotation sets the same control. The AWS
  Service annotations page says that annotation "will be ignored in case
  preserve client IP is not enabled", and that preservation is disabled by
  default for IP targets ([AWS Service annotations][aws-lb-svc]). The manifest
  therefore turns preservation on with
  `aws-load-balancer-target-group-attributes`. With it on, the Pods see client
  addresses inside the VPC, and the NetworkPolicy overlay below admits them. The
  range is enforced by the controller on AWS, which is cited here and not run.
  On AKS the check runs before traffic is rewritten, so the rule sees the client
  address ([AKS network policies][aks-netpol]). On GKE the range is a firewall
  rule. The run on GKE 1.37.1-gke.1552000 (2026-11-04) showed a request from
  outside the range getting no response. The `10.0.0.0/16` in this manifest is
  an AWS placeholder, so replace it with your real client range.
- `allocateLoadBalancerNodePorts: false` stops Kubernetes from opening a
  NodePort on every node for each Service port. By default it does. Turn it
  off only when the load balancer sends traffic straight to Pods, as
  `target-type: ip` does ([Kubernetes Services][k8s-svc]).

The output below was captured on the lab cluster, a kind cluster with a
different name, in a throwaway namespace of its own. The commands
here use `bookstore`. A stock kind cluster has no cloud controller, so nothing
provisions a load balancer. The run shows that the API stores the source range
and the missing NodePort, and that the Service stays `<pending>` on a stock kind
cluster. [Step 4a][step-4a] runs the same Service with cloud-provider-kind.

```sh
kubectl apply -f storefront-lb.yaml
kubectl get svc storefront-lb -n bookstore -o wide
kubectl get svc storefront-lb -n bookstore -o jsonpath='{.spec.loadBalancerSourceRanges}{"\n"}{.spec.allocateLoadBalancerNodePorts}{"\n"}'
```

<!-- gate: output -->
```
NAME            TYPE           CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE   SELECTOR
storefront-lb   LoadBalancer   10.96.163.11   <pending>     80/TCP    3s    app=storefront
```

<!-- gate: output -->
```
["10.0.0.0/16"]
false
```

Run on GKE 1.37.1-gke.1552000 (2026-11-04): the jsonpath output matched the
block above and the Service had no NodePort. Its EXTERNAL-IP was still
`<pending>` at 7 seconds and set by the check at 67 seconds, where a stock
kind cluster leaves it `<pending>`.

On AWS, with IP targets, the load balancer's traffic reaches the Pods from VPC
addresses, not from the `traefik` namespace. Without an overlay, the canonical
policy drops it once the CNI enforces policy, and the targets fail their health
checks. The fragment below replaces `spec.ingress` of
`allow-ingress-to-http-tiers` in
[`60-networkpolicy.yaml`](../examples/bookstore/raw-manifests/60-networkpolicy.yaml).
That policy has one ingress rule, so the fragment supplies the whole list and
repeats the `traefik` entry. The ALB in IP mode needs the same `ipBlock`.
The `ipBlock` admits every address in the VPC CIDR, which includes other
workloads in the VPC, so narrow it to the load balancers' subnets for
production.

```yaml
# illustrative overlay fragment: replaces spec.ingress of allow-ingress-to-http-tiers
# in 60-networkpolicy.yaml. It has no kind of its own.
spec:
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: traefik
        - ipBlock:
            cidr: 10.0.0.0/16              # the VPC CIDR; narrow it to the LB subnets
      ports:
        - { protocol: TCP, port: 8080 }
```

On GKE, with the default `externalTrafficPolicy: Cluster`, the health checks of
the load balancer that this Service creates probe port 10256 on the nodes from
Google probe ranges, so Pod NetworkPolicy does not gate them. Observed on GKE
1.37.1-gke.1552000 (2026-11-04): both backends were HEALTHY before any
NetworkPolicy existed, and they stayed HEALTHY with this overlay applied.

On GKE, `10.0.0.0/16` is an AWS placeholder. With the default
`externalTrafficPolicy: Cluster`, a Pod sees the node that first received the
traffic as the source, so substitute the real node subnet. With `Local`, the
Pod sees the client address ([GKE network policy][gke-netpol], checked
2026-11-04). The Pod and Service ranges are separate from the node subnet.
Observed on GKE 1.37.1-gke.1552000 (2026-11-04): that CIDR matched none of the
test cluster's node, Pod or Service ranges. Run on GKE 1.37.1-gke.1552000
(2026-11-04): a client Pod was refused by this overlay alone (the request timed
out), and it was served once an explicit allow for that Pod was added.

### 4. Prove the Bookstore objects are unchanged (RUNNABLE on kind now)

The deliverable of the whole guide: the network objects are portable; only
the cloud wiring is added. Verify the canonical files are pure GA Kubernetes
that dry-run cleanly with no cloud:

```sh
# from the repo root (full-guide/) — RUNNABLE on kind, no cloud account:
kubectl apply --dry-run=client -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply --dry-run=client -f examples/bookstore/raw-manifests/50-ingress.yaml
kubectl apply --dry-run=client -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
#   all: "<OBJ> created (dry run)" — built-in kinds, no cloud-provider fields
#   in the canonical files. The cloud annotations/IngressClass in step 3 are an
#   OVERLAY (a prod Kustomize patch / Helm value), never baked into the base.
# (51-gateway.yaml is CRD-backed — `no matches for kind "Gateway"` until the
#  Gateway API CRDs are installed: the intrinsic behaviour Part 02 ch.05
#  already documents; the schema is correct.)
```

Run on GKE 1.37.1-gke.1552000 (2026-11-04), the 40, 50 and 60 dry-runs printed
6, 1 and 11 `created (dry run)` lines, with no errors.

`51-gateway.yaml` needs the Gateway API on GKE. It was off on the test
cluster: `kubectl get gatewayclass` returned `the server doesn't have a
resource type "gatewayclass"`. Turn it on with the command below. The command
changes cluster state, so put it in your IaC rather than running it by hand.

```sh
gcloud container clusters update CLUSTER --gateway-api=standard
```

Observed on GKE 1.37.1-gke.1552000 (2026-11-04): after that update the
`gke-l7-*` GatewayClasses appeared on a later check, not within the first
minute. A dry run of `51-gateway.yaml` then printed `created (dry run)` for the
`gatewayclass`, `gateway` and `httproute` objects.

> **Lineage / honest scope.** `storefront` is exposed via the **existing**
> [`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml) (or
> the Gateway-API [`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml)):
> *no app change, no Service-type change, no edit to those files*; cloud
> behaviour is added via annotations in a prod overlay. The ALB/Route53
> provisioning is cited, not run. The proof that the objects are unchanged is
> the kind dry-run above. On a real cluster, also keep
> [Part 02 ch.06](../02-networking/06-network-policies.md)'s
> `60-networkpolicy.yaml` in force, and first confirm the cloud CNI enforces
> it (see How it works).

### 4a. A load balancer on kind: what cloud-provider-kind adds (RUN)

**Tier A.** This runs on its own kind cluster, with
[cloud-provider-kind][cpk-readme] v0.12.0 beside it. Upstream calls the
project "still in very alpha state, bugs are expected". The lab pins the
release and checks its SHA-256 against the published file before the binary
runs. What it shows is the Kubernetes Service contract: the address, the
status fields, the finalizer, the health view and the backend list. It does
not show how a provider's load balancer behaves. That part of the chapter is
cited, not run.

**Run it with its script.** The blocks of step 4a show what
[labs/10-04-lb.sh](../examples/security-lab/labs/10-04-lb.sh) runs, so do not
paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-04-lb.sh`.
The script holds the manifests of this part
(`kind.yaml`, `app.yaml`, `lb-demo.yaml` and `lb-classed.yaml`), so they are
not repeated here. `app.yaml` labels its namespace `restricted`, runs one
`storefront` Pod pinned to the worker under the baseline, and adds a
default-deny ingress policy with one allow for the Pod port, and the step 3
`storefront-lb` Service. The kind config sets etcd to `unsafe-no-fsync` to
save time. That is acceptable for a cluster that is deleted at the end, and
for no other. The script needs a Linux host with Docker. It refuses to run
when any kind cluster exists. The recording labels its parts 4a to 4l, and
this section says "part 4g" when it points at one.

```sh
kind version; kubectl version --client | head -1; cloud-provider-kind version
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
cloud-provider-kind 0.12.0
```

**What the tool needs.** It talks to the Docker daemon, which runs as root,
and Docker says only trusted users should control that daemon ([Docker
security][docker-security]). For each `LoadBalancer` Service it starts one
`--privileged` Envoy container on the kind Docker network, with
`restart=on-failure`. Envoy's admin port, 10000, takes plain `curl` requests
with no credentials, and the lab uses it below to read the backend list and to
reset counters. It also takes other writes, such as a request to quit. The
tool does not keep that port on the kind network. In v0.12.0 its `server.go`
starts each container with `--publish=10000/tcp` and `--publish-all`, on Linux
too. Docker binds those to a random host port on all interfaces, so another
machine on your network can reach the admin API unless a host firewall blocks
it. Part 4d prints the binding with `docker port`. The tool also serves every
kind cluster on the engine, not only the one you name. Run it on a machine you
own that no other host can reach, which a laptop on a shared network is not.
If you cannot be sure, block inbound traffic to the ephemeral port range with
a host firewall. Stop the tool when you finish. The proxy image is Envoy v1.33.2, published 2025-03-26. Envoy's last 1.33
release is v1.33.14 (2025-12-10), and upstream backports security fixes only
for versions released in the last 12 months ([Envoy release
policy][envoy-releases-md]), so treat the proxy as unpatched. The latest
Envoy was v1.40.2 (2026-10-27). All of this was checked on 2026-12-22. The
tool picks the image, not the lab, and the cluster is disposable. The flags
below turn Gateway
API off, so the tool installs no CRDs, and turn the default Ingress off, so it
handles Services only.

For a bare-metal way to give a Service an address, with MetalLB in layer 2
and with BGP, see [10.08](08-self-managed-and-bare-metal.md).
cloud-provider-kind emulates a cloud load balancer with a proxy container.

**Before the controller.** The script applies `app.yaml` with no controller
running. The Service stays `<pending>`, as step 3 showed, and no finalizer is
set.

```sh
kubectl apply -f app.yaml
kubectl -n p10-04-lb-app get svc storefront-lb -o wide
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='{.status}{"\n"}{.metadata.finalizers}{"\n"}'
```

<!-- gate: output -->
```
NAME            TYPE           CLUSTER-IP    EXTERNAL-IP   PORT(S)   AGE   SELECTOR
storefront-lb   LoadBalancer   10.96.7.237   <pending>     80/TCP    7s    app=storefront
```

<!-- gate: output -->
```
{"loadBalancer":{}}
```

**With the controller.** The controller starts, and the same Service gets an
address on the kind subnet (the Service was 8 seconds old at this check).
Its status carries `ip`, `ipMode` and the port list. `ipMode` is `VIP` by
default, and this controller writes `Proxy`. With `VIP`, traffic is delivered
to the node with the destination set to the load balancer's IP and port. With
`Proxy`, the destination is the node's IP and node port, or the Pod's IP and
port, and service implementations may use that to adjust routing
([Service load balancer IP mode][k8s-lb-ipmode]). This emulator is a proxy,
so it writes `Proxy`. The field is stable in
Kubernetes 1.32 ([KEP-1860][kep-1860]). The cleanup finalizer keeps the
Service in the API until the controller has removed its container. The events
show the two steps, `docker inspect` shows the privilege from the previous
paragraph, and `docker port` shows the published admin port.

```sh
cloud-provider-kind --gateway-channel disabled --enable-default-ingress=false > cpk.log 2>&1 &
kubectl -n p10-04-lb-app get svc storefront-lb -o wide
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='{.status}{"\n"}{.metadata.finalizers}{"\n"}'
kubectl -n p10-04-lb-app get events --field-selector involvedObject.name=storefront-lb -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers
docker ps --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb --format '{{.Names}}  {{.Image}}  {{.Status}}'
docker inspect --format 'privileged={{.HostConfig.Privileged}} restart={{.HostConfig.RestartPolicy.Name}} address={{(index .NetworkSettings.Networks "kind").IPAddress}}' $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
docker port $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
```

<!-- gate: output -->
```
NAME            TYPE           CLUSTER-IP    EXTERNAL-IP   PORT(S)   AGE   SELECTOR
storefront-lb   LoadBalancer   10.96.7.237   172.18.0.4    80/TCP    8s    app=storefront
```

<!-- gate: output -->
```
{"loadBalancer":{"ingress":[{"ip":"172.18.0.4","ipMode":"Proxy","ports":[{"port":80,"protocol":"TCP"}]}]}}
["service.kubernetes.io/load-balancer-cleanup"]
```

<!-- gate: output -->
```
EnsuringLoadBalancer   Ensuring load balancer
EnsuredLoadBalancer    Ensured load balancer
```

<!-- gate: output -->
```
kindccm-dc70a5060d73  envoyproxy/envoy:v1.33.2  Up Less than a second
```

<!-- gate: output -->
```
privileged=true restart=on-failure address=172.18.0.4
```

<!-- gate: output -->
```
10000/tcp -> 0.0.0.0:32768
10000/tcp -> [::]:32768
```

That last output is the exposure named under "What the tool needs". Envoy's
admin port is bound on `0.0.0.0` and `[::]`, so it is open to the host's
network, not only to the kind network. The host port is chosen by Docker and
changes on each run.

**The chapter's manifest, on kind, on purpose (part 4e).** Step 3's
`storefront-lb` has AWS annotations and `allocateLoadBalancerNodePorts:
false`. Kind runs no AWS controller, so the annotations do nothing, and the
Service gets an address anyway. The source range `10.0.0.0/16` is enforced,
and a client outside it is reset. The tool enforces the range with a
source-prefix match on the Envoy listener (`proxy.go` in v0.12.0), so a
client outside the range matches no filter chain. This step fails on
purpose. Both attempts end in the same reset, so the recording does not
separate the two causes. The first rests on `proxy.go`, the second on the
empty node port (Envoy lists the backend as `worker:0`). Widening the
range to the kind subnet does not help, because the Service has no node port
for Envoy to send to. Envoy still lists the worker as healthy, since its
check goes to the kube-proxy health port, 10256, and not to the traffic port.
A health check that passes says nothing about the traffic path.

```sh
kubectl -n p10-04-lb-app get svc storefront-lb -o jsonpath='ranges={.spec.loadBalancerSourceRanges} nodePort={.spec.ports[0].nodePort}{"\n"}'
curl -sS -m 5 -o /dev/null "http://$LB1/hostname"; echo "curl exit $?"
kubectl -n p10-04-lb-app patch svc storefront-lb --type merge -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"$subnet\"]}}"
curl -sS -m 5 -o /dev/null "http://$LB1/hostname"; echo "curl exit $?"
curl -s -m 5 "http://$LB1:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
```

Here `$LB1` is the `storefront-lb` address, `$subnet` is the kind network's
subnet, `$gw_ip` is the test client's address on that network, and `$cp_ip`
and `$wk_ip` are the two node addresses, which the `sed` replaces by name.

<!-- gate: output -->
```
ranges=["10.0.0.0/16"] nodePort=
```

<!-- gate: output -->
```
curl: (56) Recv failure: Connection reset by peer
curl exit 56
```

<!-- gate: output -->
```
service/storefront-lb patched
```

<!-- gate: output -->
```
curl: (56) Recv failure: Connection reset by peer
curl exit 56
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::worker:0::health_flags::healthy
```

**Cluster against Local, as the load balancer sees it (parts 4f and 4g).**
The lab adds a second Service, `lb-demo`, which has node ports. Kind labels
the control plane `node.kubernetes.io/exclude-from-external-load-balancers`
([labels and taints][k8s-exclude]), so Envoy starts with one backend. Removing
the label, as the cloud-provider-kind README describes, adds the control
plane. The lab then sends 20 requests under `Cluster` and counts them per
node. Both nodes are healthy, and the split is 10 and 10. The tool configures
Envoy with a random choice (`lb_policy: RANDOM` in `proxy.go`, v0.12.0), so
another run can give 11 and 9. The point is that both nodes receive
connections. `$LB2` is the
`lb-demo` address, and `$CP` is the control-plane node's name.

```sh
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
kubectl label node "$CP" node.kubernetes.io/exclude-from-external-load-balancers-
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
curl -s -m 5 -X POST "http://$LB2:10000/reset_counters"; for i in $(seq 20); do curl -s -m 5 -o /dev/null "http://$LB2/hostname"; done
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::cx_total::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::worker:32310::health_flags::healthy
```

<!-- gate: output -->
```
node/p10-04-lb-control-plane unlabeled
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::control-plane:32310::health_flags::healthy
cluster_IPv4_80_TCP::worker:32310::health_flags::healthy
```

<!-- gate: output -->
```
OK
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::control-plane:32310::cx_total::10
cluster_IPv4_80_TCP::worker:32310::cx_total::10
```

Under `Local`, the health-check node port comes from the Service. The control
plane has no `storefront` Pod, so that port answers 503 and Envoy marks the
node failed. The worker answers 200, and all 20 requests go to the worker.
[Part 02 ch.07](../02-networking/07-service-data-path.md) probes the node
port by hand and shows the 503 and the 200. This step shows the load
balancer's view of the same check. The source IP trade-off is in
[Part 02 ch.02](../02-networking/02-services.md), and neither is repeated
here.

```sh
kubectl -n p10-04-lb-app patch svc lb-demo --type merge -p '{"spec":{"externalTrafficPolicy":"Local"}}'
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
curl -s -m 5 -X POST "http://$LB2:10000/reset_counters"; for i in $(seq 20); do curl -s -m 5 -o /dev/null "http://$LB2/hostname"; done
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::cx_total::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
```

<!-- gate: output -->
```
service/lb-demo patched
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::control-plane:32310::health_flags::/failed_active_hc
cluster_IPv4_80_TCP::worker:32310::health_flags::healthy
```

<!-- gate: output -->
```
OK
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::control-plane:32310::cx_total::0
cluster_IPv4_80_TCP::worker:32310::cx_total::20
```

**What a provider does differently.** In this run the Pod sees the load
balancer's address, not the client's. The script reads the Pod's view of the
client through the Service, after the switch to `Local`. AWS can keep the
client address with `preserve_client_ip.enabled`, as step 3 explains. This
emulator does not.

```sh
curl -s -m 5 "http://$LB2/clientip" | cut -d: -f1 | sed "s/^$LB2\$/the load balancer address ($LB2)/;s/^$gw_ip\$/the client address ($gw_ip)/"
```

<!-- gate: output -->
```
the load balancer address (172.18.0.5)
```

With no healthy node, the request fails. Part 4h scales the Deployment to
zero on purpose, both nodes fail their health checks, and the request is
reset. This load balancer fails closed. AWS NLB and ALB fail open when every
target is unhealthy ([AWS NLB checks][aws-nlb-hc],
[AWS ALB checks][aws-alb-hc]). GCP Application Load Balancers return 503, and
the classic one returns 502 ([health check concepts][gcp-hc]). Azure Standard
Load Balancer sends no new flows to a pool whose probes are all down
([Azure probes][azure-probe]). Those three are cited, not run.

```sh
kubectl -n p10-04-lb-app scale deployment storefront --replicas=0
curl -s -m 5 "http://$LB2:10000/clusters" | grep '::health_flags::' | sed "s/$cp_ip/control-plane/;s/$wk_ip/worker/"
curl -sS -m 5 -o /dev/null "http://$LB2/hostname"; echo "curl exit $?"
kubectl -n p10-04-lb-app scale deployment storefront --replicas=1
curl -sS -m 5 "http://$LB2/hostname" | sed 's/-[a-z0-9]*-[a-z0-9]*$/-<hash>-<id>/'; echo
```

<!-- gate: output -->
```
deployment.apps/storefront scaled
```

<!-- gate: output -->
```
cluster_IPv4_80_TCP::control-plane:32310::health_flags::/failed_active_hc
cluster_IPv4_80_TCP::worker:32310::health_flags::/failed_active_hc
```

<!-- gate: output -->
```
curl: (56) Recv failure: Connection reset by peer
curl exit 56
```

<!-- gate: output -->
```
deployment.apps/storefront scaled
```

<!-- gate: output -->
```
storefront-<hash>-<id>
```

**A class the controller does not own (part 4i).** `lb-classed` sets
`spec.loadBalancerClass: example.com/internal-vip`. A default load balancer
implementation ignores a Service whose class it does not own
([loadBalancerClass][k8s-lb-class]). The Service stays `<pending>` with no
finalizer, and the count of load balancer containers stays at two, one for
each of the other two Services. The same field takes GKE's
`networking.gke.io/l4-regional-internal` class in step 3.

```sh
kubectl apply -f lb-classed.yaml
kubectl -n p10-04-lb-app get svc lb-classed
kubectl -n p10-04-lb-app get svc lb-classed -o jsonpath='class={.spec.loadBalancerClass} finalizers={.metadata.finalizers}{"\n"}'
echo "load balancer containers: $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb | wc -l)"
```

<!-- gate: output -->
```
service/lb-classed created
```

<!-- gate: output -->
```
NAME         TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
lb-classed   LoadBalancer   10.96.168.195   <pending>     80:31873/TCP   15s
```

<!-- gate: output -->
```
class=example.com/internal-vip finalizers=
```

<!-- gate: output -->
```
load balancer containers: 2
```

**The footprint, and the finalizer (parts 4j and 4k).** Each load balancer is
one small container, about 14 MiB here, beside the control plane node at
528 MiB and the worker at 135 MiB. The memory pressure `some avg10` read
0.00. Deleting the Services waits on the
finalizer until the containers are gone. Part 4l then deletes the kind
cluster, and it is not quoted.

```sh
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster=p10-04-lb) $(docker ps -q --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb)
cat /proc/pressure/memory
kubectl -n p10-04-lb-app delete svc storefront-lb lb-demo lb-classed --wait=true
echo "load balancer containers left: $(docker ps -aq --filter label=io.x-k8s.cloud-provider-kind.cluster=p10-04-lb | wc -l)"
```

<!-- gate: output -->
```
NAME                      MEM USAGE / LIMIT     CPU %
p10-04-lb-control-plane   528.4MiB / 15.33GiB   5.99%
p10-04-lb-worker          135.1MiB / 15.33GiB   1.89%
kindccm-6ba1e6c43a74      14.03MiB / 15.33GiB   0.18%
kindccm-dc70a5060d73      13.88MiB / 15.33GiB   0.16%
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=56
full avg10=0.00 avg60=0.00 avg300=0.00 total=52
```

<!-- gate: output -->
```
service "storefront-lb" deleted from p10-04-lb-app namespace
service "lb-demo" deleted from p10-04-lb-app namespace
service "lb-classed" deleted from p10-04-lb-app namespace
```

<!-- gate: output -->
```
load balancer containers left: 0
```

## How it works under the hood

- **The Amazon VPC CNI: a real VPC IP per Pod, with a hard density ceiling.**
  The VPC CNI attaches **Elastic Network Interfaces (ENIs)** to the node and
  assigns each Pod a **secondary private IP from your subnet**. Pods are
  routable VPC endpoints (security groups, VPC flow logs, direct routing all
  "just work"), but **max Pods per node = (ENIs × IPs-per-ENI) − overhead**,
  an instance-type-bound limit, and **every Pod consumes a real subnet IP**.
  Two scaling failures follow: a node hits its ENI/IP cap (Pods `Pending` for
  *no schedulable IP*, not no CPU) and the **subnet runs out of IPs**
  cluster-wide. **Prefix delegation** (assign /28 prefixes to ENIs instead of
  single IPs) raises per-node density dramatically and is the standard fix;
  large or secondary CIDRs address subnet exhaustion. None of this exists on
  kind; it is a genuinely new cloud scaling dimension. GKE (alias IP ranges)
  and Azure CNI in node-subnet or pod-subnet mode are VPC-native with analogous
  CIDR-planning concerns (Azure CNI Overlay is not; see [10.12](12-aks-for-eks-engineers.md)); GKE
  Dataplane V2 / Azure CNI Powered by Cilium use eBPF.
- **Cilium as a cloud CNI (the eBPF depth).** Cilium replaces iptables-based
  Pod networking and (optionally) **kube-proxy** ([Part 02
  ch.02](../02-networking/02-services.md)) with **eBPF** programs in the
  kernel datapath: Service load-balancing, NetworkPolicy, and observability
  (Hubble) without per-Service iptables chains: lower latency at scale and
  **identity-aware** enforcement (policy by Kubernetes identity, plus
  **L7/FQDN** policy beyond NetworkPolicy's L3/L4, the limit [Part 02
  ch.06](../02-networking/06-network-policies.md) called out). It runs on
  EKS/GKE/AKS (and is the engine under GKE Dataplane V2 / Azure CNI Powered by
  Cilium). It is the high-performance, policy-rich option when the default CNI
  is insufficient; pinned-Helm-installed like any add-on.
- **The AWS Load Balancer Controller, mechanically.** It watches **Ingress**
  (and `Service type=LoadBalancer`) objects and reconciles real AWS LBs:
  Ingress (`ingressClassName: alb`) → an **ALB** (L7: host/path → target
  groups), `Service type=LoadBalancer` → an **NLB** (L4). **`target-type:
  ip`** registers **Pod IPs directly** in the target group (possible
  *because* the VPC CNI gives Pods VPC IPs), bypassing the node/NodePort hop,
  so the LB load-balances straight to Pods (the cloud analogue of
  Traefik proxying to endpoints,
  [Part 02 ch.04](../02-networking/04-ingress.md)).
  `target-type: instance` uses NodePorts instead. Health checks, TLS (an
  **ACM** cert ARN: no in-cluster TLS Secret needed), scheme
  (internet-facing/internal), and timeouts are all **annotations** on the
  object: the [Part 02 ch.04](../02-networking/04-ingress.md) "annotation
  string-soup, controller-specific" problem, at cloud scale, and the strongest
  argument for **Gateway API** ([Part 02 ch.05](../02-networking/05-gateway-api.md)).
- **Security groups are the second layer.** The AWS Load Balancer Controller
  creates a security group for each load balancer unless you name one. The
  `inbound-cidrs` annotation (Ingress) and the source-range annotation (Service)
  limit who may reach it. Naming your own groups with
  `alb.ingress.kubernetes.io/security-groups` or
  `service.beta.kubernetes.io/aws-load-balancer-security-groups` makes
  `manage-backend-security-group-rules` default to false, so set it to true
  explicitly if the controller should keep the backend rules current. Once you
  name security groups, `inbound-cidrs` is ignored. The EKS cluster security
  group is a third, separate control, and it guards the private endpoint from
  step 1 ([AWS Ingress annotations][aws-lb-ing]).
- **GKE container-native LB (NEG) and AKS AGIC.** GKE's built-in Ingress
  programs **Google Cloud Load Balancing**; **container-native load
  balancing** via **Network Endpoint Groups (NEGs)** registers **Pod
  endpoints directly** in the LB backend (GKE's equivalent of `target-type:
  ip`: better health-checking and traffic distribution than the old
  NodePort path). AKS uses the **App Gateway Ingress Controller (AGIC)** to
  drive an Azure Application Gateway from Ingress objects, or Application
  Gateway for Containers (the next bullet), or an in-cluster controller such
  as Traefik behind an Azure L4 LB. Same pattern
  everywhere: a controller turns the **unchanged** Ingress object into the
  cloud's L7 LB; only the `IngressClass`/annotations differ.
- **Azure Standard Load Balancer and Application Gateway for Containers
  (cited, not run).** cloud-provider-azure reads these Service annotations
  for a Standard Load Balancer:
  `service.beta.kubernetes.io/azure-load-balancer-internal`,
  `service.beta.kubernetes.io/azure-pip-name`,
  `service.beta.kubernetes.io/azure-load-balancer-health-probe-protocol` and
  `service.beta.kubernetes.io/azure-load-balancer-health-probe-request-path`
  ([cloud-provider-azure][cpa-lb]). The page documents
  `service.beta.kubernetes.io/azure-load-balancer-mode` for the Basic SKU
  only, so it is left out of that list. The health probe depends on
  `externalTrafficPolicy`. For `Local` it is HTTP on `/healthz` at the node
  health port. For `Cluster` it is by default a TCP probe on each Service's
  own node port. Since v1.28.5 the cloud provider can share one probe of
  kube-proxy (port 10256, path `/healthz`) across all `Cluster` Services.
  That is opt-in. It needs `clusterServiceLoadBalancerHealthProbeMode:
  "shared"` in the cloud provider configuration, and the default,
  `servicenodeport`, is one probe per Service. Whether an AKS user can change
  that setting was not checked. When every probe fails, the load balancer
  sends no new flows, and established TCP flows continue when the pool has
  more than one back-end instance ([custom probes][azure-probe]).
  **Application Gateway for Containers (AGC)** is configured by the ALB
  Controller from Ingress and Gateway API objects. It is not the AGIC add-on,
  and its annotations differ. An AGC Ingress uses
  `ingressClassName: azure-alb-external`. A managed deployment names the
  gateway with `alb.networking.azure.io/alb-name` and
  `alb.networking.azure.io/alb-namespace`. A bring-your-own deployment uses
  `alb.networking.azure.io/alb-id` and `alb.networking.azure.io/alb-frontend`
  ([AGC Ingress][agc-ingress], [AGC overview][agc-overview]). The Gateway API
  form uses `gatewayClassName: azure-alb-external` ([AGC Gateway
  API][agc-gateway]). The fragment below is illustrative. It has no kind and
  nothing applies it.

```yaml
# illustrative fragment: the annotations of an AGC Ingress, managed deployment
metadata:
  annotations:
    alb.networking.azure.io/alb-name: <your ALB name>
    alb.networking.azure.io/alb-namespace: <your ALB namespace>
spec:
  ingressClassName: azure-alb-external
```

- **`Service` annotations vs Gateway API on cloud.** Every cloud LB knob is a
  provider-specific annotation: non-portable, unvalidated strings ([Part 02
  ch.04](../02-networking/04-ingress.md)). **Gateway API** ([Part 02
  ch.05](../02-networking/05-gateway-api.md)) expresses the same routing as
  typed, validated, portable spec fields, with managed implementations: **GKE
  Gateway** (GCLB), **AWS Gateway API controller** (VPC Lattice), and
  Envoy/Cilium/Istio Gateways. The Bookstore ships both
  [`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml) and
  [`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml)
  precisely so the cloud edge can be the portable one: the app-facing
  Gateway/HTTPRoute objects don't change between clouds; only the
  `GatewayClass`/`controllerName` does.
- **A NetworkPolicy is only as real as its enforcer.** The API accepts the
  object either way. On EKS, the VPC CNI enforces standard and admin network
  policies from version 1.21.0. A third-party engine such as Calico or Cilium
  also works, but it must not manage the same policies as the VPC CNI
  ([EKS network policies][eks-vpc-cni-netpol]). On GKE Standard, enforcement is
  two settings, the NetworkPolicy add-on and enforcement on the nodes, and the
  add-on alone enforces nothing. Dataplane V2 enforces with no separate switch
  ([GKE network policy][gke-netpol]). On AKS, `--network-policy` chooses the
  engine (azure, calico or cilium), at creation or later with `az aks update`.
  Azure's own Linux policy manager retires on 2028-09-30, and AKS recommends
  Cilium for new clusters ([AKS network policies][aks-netpol]). Confirm the
  enforcer, then prove that a denied connection is refused, as taught in
  [Part 02 ch.06](../02-networking/06-network-policies.md). Source-IP rewriting
  can also stop a policy from matching traffic that arrives through a
  LoadBalancer Service, so filter that traffic with
  `spec.loadBalancerSourceRanges`, which runs before the rewrite.
- **ExternalDNS, mechanically.** A controller that watches Ingresses/Services
  carrying a hostname (the `external-dns.alpha.kubernetes.io/hostname`
  annotation, or the Ingress `host`) and reconciles **DNS records** in the
  cloud DNS provider (Route 53 / Cloud DNS / Azure DNS) to point at the LB's
  address: the [Part 00 ch.06](../00-foundations/06-declarative-api-model.md)
  reconcile loop applied to DNS. It uses **IRSA/Workload Identity**
  ([ch.03](03-cloud-identity.md)) for DNS-write permission: **no static
  cloud key**, same federation as everything else in this Part. Ownership is
  tracked via a **TXT "registry" record** keyed by **`--txt-owner-id`**: each
  managed A/CNAME gets a companion TXT record stamped with that owner id, so
  an ExternalDNS instance only mutates/deletes records *it* created, which is
  what makes `policy=sync` (prune stale records) safe and multi-instance /
  multi-cluster sharing a zone correct (the default owner id is `default`, so
  instances that keep it can delete each other's records).
- **Private clusters and the egress path.** A *private* cluster has nodes with
  **no public IPs** and a **private API endpoint**. Pod→internet egress goes
  through a **NAT gateway** (a billed, throughput-bounded resource); the
  apiserver is reached over the private endpoint or a bastion. This makes
  egress a **designed, least-privilege path**: a default-deny egress
  NetworkPolicy ([Part 02 ch.06](../02-networking/06-network-policies.md)) plus
  tight `ipBlock` allows (and DNS egress, the Part 02 ch.06 gotcha), and it
  is where the [ch.03](03-cloud-identity.md) "block the node metadata
  endpoint" rule and FQDN-aware Cilium policy pay off.

### Cross-zone load balancing and what it costs (cited, not run)

Nothing in this section ran. The lab cannot show a zone: kind nodes are not
zones, and cloud-provider-kind has no cross-zone setting. The provider pages
below were checked on 2026-12-21.

The Kubernetes API does not say how a cloud load balancer checks its backends,
so each provider decides ([Kubernetes Services][k8s-svc]). The Kubernetes side
is what [step 4a][step-4a] showed. With `externalTrafficPolicy: Local` the
health check answers per node, and the exclude label removes a node from the
backend list. Zone preference inside the cluster is the field
`trafficDistribution: PreferSameZone`, taught in
[Part 02 ch.02](../02-networking/02-services.md#step-6i-trafficdistribution-the-hints-and-where-requests-land).
On GKE the same field also turns on zonal affinity for an internal
LoadBalancer Service, as the table shows. The in-cluster test is not repeated
here.

| Load balancer | Default | Knob | What is metered |
|---|---|---|---|
| [AWS NLB][aws-nlb-cz] | Off | `load_balancing.cross_zone.enabled` | EC2 data transfer when on |
| [AWS NLB][aws-nlb-attr] zone routing of client DNS | Not stated on the page read | `dns_record.client_routing_policy`: `availability_zone_affinity` (100 percent zonal affinity), `partial_availability_zone_affinity` (85 percent) or `any_availability_zone` (0 percent) | Not stated on the pages read |
| [AWS ALB][aws-elb-how] | On at the load balancer | Off per target group | Not stated on the pages read |
| Cloud Load Balancing internal passthrough, [zonal affinity][gcp-zonal], a backend service you manage | Ignores zones (`ZONAL_AFFINITY_DISABLED`) | `ZONAL_AFFINITY_STAY_WITHIN_ZONE` or `ZONAL_AFFINITY_SPILL_CROSS_ZONE` on the backend service | Inter-zone transfer |
| GKE internal LoadBalancer Service, [zonal affinity][gke-lb-params] | Not stated on the page read | `spec.trafficDistribution: PreferSameZone` on the Service. It needs GKE subsetting. GKE sets `ZONAL_AFFINITY_SPILL_CROSS_ZONE` with spillover ratio 0.0 on the backend service it manages | Not stated on the pages read |
| GKE external, [weighted][gke-svc-lb] | Off | `networking.gke.io/weighted-load-balancing: pods-per-node` | Not stated on the pages read |
| [Azure Standard LB][azure-lb-az] | Zone-redundant front end sends to healthy back ends in any zone | None on the page read | Not stated on the pages read |

The `dns_record.client_routing_policy` row is AWS's counterpart to the GCP
zonal affinity rows. It is cited from the NLB page, not run. Three notes on
the table. On AWS, the controller sets the NLB attribute from a
Service annotation (a fragment, applied to your own Service):

```yaml
# illustrative fragment: no kind of its own, merged into a Service
metadata:
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-attributes: load_balancing.cross_zone.enabled=true
```

The Cloud Load Balancing row is the plain setting, for a backend service you
own. GKE manages the backend service of a GKE internal LoadBalancer Service
and sets `ZONAL_AFFINITY_SPILL_CROSS_ZONE` with a spillover ratio of 0.0, so
ask for zonal affinity through the Service, not the backend service. The
switch is `spec.trafficDistribution: PreferSameZone`, the field of
[02.02 step 6i](../02-networking/02-services.md#step-6i-trafficdistribution-the-hints-and-where-requests-land).
It needs GKE subsetting, which is on by default from GKE 1.36. The page lists
it as Preview from GKE 1.33.3-gke.1392000 and generally available from GKE 1.36
([GKE Service parameters][gke-lb-params]). Weighted load
balancing needs `externalTrafficPolicy: Local`, GKE 1.31.0-gke.1506000 or
later, and a backend-service-based external passthrough load balancer, which
GKE 1.37 and later creates by default ([GKE LoadBalancer
Services][gke-svc-lb]). On Azure, the page says a zone-redundant front end
sends traffic to healthy back ends "without regard for which availability zone
contains the back-end instance" ([Azure availability zones][azure-lb-az]).

**The cost.** AWS meters inter-AZ traffic in a Region as
`DataTransfer-Regional-Bytes`, charged in both directions for each resource
([AWS data transfer][aws-cur]). Turning NLB cross-zone on adds EC2 data
transfer charges ([AWS target groups][aws-tg-cz]). The dollar figures are in
[14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md). Google
lists USD 0.01 per GiB between zones of a region in one VPC network, and
prices data transfer to GKE in the same region as VM-to-VM traffic
([network pricing][gcp-net-price]). Azure's bandwidth page lists data transfer
within the same Availability Zone as free and shows no inter-zone row
([Azure bandwidth][azure-bw]). This chapter quotes no AWS or Azure per-GB
rate for inter-zone traffic, because the pages read for it did not state one.

**The failure side.** With cross-zone off, each load balancer node sends only
to targets in its own zone, so a zone with few Pods gives each of them a
larger share. Question 8 works AWS's own example. Cross-zone off at the load
balancer does not stop the second hop inside the cluster. With
`externalTrafficPolicy: Cluster`, kube-proxy can forward a connection to a Pod
in another zone, and that hop is a separate cross-zone charge. `Local` sends
only to node-local endpoints ([Kubernetes virtual IPs][k8s-vips]), and an AWS
NLB with IP targets sends straight to the Pod IP, with no extra hop through
the worker nodes ([AWS Load Balancer Controller][aws-lb-svc]). See
[02.02](../02-networking/02-services.md) for the hop and the SNAT. This
chapter did not run it. When a zone has no healthy
target, an NLB removes that zone's address from DNS ([AWS NLB health
checks][aws-nlb-hc]). For zone design in a managed cluster, see
[10.01](01-managed-kubernetes-model.md).

Not checked: whether AGC spreads across zones by default (its overview lists
only "availability zone resiliency"), and whether a GKE zone-redundant
external passthrough load balancer charges for inter-zone traffic beyond the
VM-to-VM row. The GKE health check and backend policy objects are in
[10.11](11-gke-for-eks-engineers.md).

## Production notes

> **In production: `type: LoadBalancer` is one billed cloud LB per Service:
> front many Services with one Ingress/Gateway.** A `LoadBalancer` Service per
> microservice is N cloud LBs, N IPs, N bills, no shared TLS or hostname
> routing, exactly why the Bookstore uses a single
> [`50-ingress.yaml`](../examples/bookstore/raw-manifests/50-ingress.yaml)/
> [`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml)
> edge ([Part 02 ch.04](../02-networking/04-ingress.md)). Reserve
> `type: LoadBalancer` for a deliberate single L4 entrypoint; delete the
> Service **before** the cluster or the LB+IP **orphans and keeps billing**
> ([ch.02](02-provisioning-and-iac.md) teardown).

> **In production: plan VPC CIDRs and Pod density before you scale.** With the
> AWS VPC CNI, **every Pod is a subnet IP** and **Pods/node is ENI-bounded**;
> subnet exhaustion and per-node IP caps are hard scaling ceilings that show
> up as `Pending` Pods with *no IP* (not no CPU). Enable **prefix
> delegation**, size subnets generously, and account for the Bookstore's
> autoscaled/Karpenter-provisioned Pods
> ([ch.06](06-node-autoscaling-cost-multicloud.md)) in the IP plan. GKE/AKS:
> size alias-IP/CNI ranges the same way. The sizing arithmetic, and a check
> that two ranges do not overlap, is in
> [02.02 step 6c](../02-networking/02-services.md#step-6c-the-address-plan).

> **In production: prove the enforcer in CI.** The enforcement settings for
> each cloud are under How it works. Add a test that a forbidden connection is
> refused, and run it on every cluster change. A cluster that looks segmented
> but is not is worse than a known-open one
> ([Part 02 ch.06](../02-networking/06-network-policies.md)).

> **In production: prefer direct-to-Pod LB targeting (IP target-type / NEG).**
> `target-type: ip` (AWS) and container-native LB / **NEGs** (GKE) register
> Pod IPs directly in the cloud LB: better health-checking, even traffic
> distribution, and one fewer hop than NodePort `instance` targeting. It is
> available *because* cloud CNIs give Pods routable VPC IPs; use it for the
> Bookstore edge, and pair with PDBs ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md))
> so LB target draining is graceful during rollouts/upgrades.

> **In production: standardise the edge on Gateway API to escape annotation
> lock-in.** Cloud LB behaviour via provider annotations is non-portable,
> unvalidated string-soup ([Part 02 ch.04](../02-networking/04-ingress.md)).
> **Gateway API** ([Part 02 ch.05](../02-networking/05-gateway-api.md)) with a
> managed implementation (GKE Gateway, AWS Gateway API, Envoy/Cilium) makes
> the app-facing routing portable across clouds and gates on `Programmed`/
> `ResolvedRefs` conditions: the Bookstore already ships
> [`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml) for
> exactly this.

> **In production: use ExternalDNS and cloud-managed certs, not manual DNS/
> TLS.** Manual DNS records and hand-cut certs ([Part 02
> ch.04](../02-networking/04-ingress.md): "don't `openssl` by hand") are
> outage generators. ExternalDNS reconciles DNS from the Ingress/Service;
> ACM/Google-managed-cert/Key-Vault provide auto-renewing TLS at the cloud LB.
> Both use **workload identity** ([ch.03](03-cloud-identity.md)); no static
> cloud key for DNS/cert permissions.

> **In production: make egress a designed path on private clusters.** Private
> nodes + a NAT gateway + a default-deny egress NetworkPolicy with tight
> `ipBlock`/FQDN allows (and the mandatory DNS-egress allow: [Part 02
> ch.06](../02-networking/06-network-policies.md)) turns egress from an open
> default into a least-privilege, exfiltration-resistant boundary. Combine
> with the [ch.03](03-cloud-identity.md) metadata-endpoint block.

## Quick Reference

```sh
# Add-ons via Helm, PINNED (never releases/latest/download/<PINNED>.yaml).
# Each add-on has its own namespace labelled restricted. Step 2 has the full flags.
# Set CLUSTER_NAME, AWS_REGION and VPC_ID to the values of your cluster first.
kubectl create namespace aws-load-balancer-controller
kubectl label namespace aws-load-balancer-controller pod-security.kubernetes.io/enforce=restricted
helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n aws-load-balancer-controller --version 3.6.2 --set clusterName=$CLUSTER_NAME \
  --set region=$AWS_REGION --set vpcId=$VPC_ID \
  --set image.tag="v3.6.2@sha256:fd51f0ec82f8d357837aa57fdfaa4fca7137b75f25a09b421d95c425c9dc2d94" \
  --set podSecurityContext.seccompProfile.type=RuntimeDefault \
  --set 'securityContext.capabilities.drop[0]=ALL' --set securityContext.runAsUser=65532 ...   # IRSA SA (ch.03)
kubectl create namespace external-dns
kubectl label namespace external-dns pod-security.kubernetes.io/enforce=restricted
helm install external-dns external-dns/external-dns -n external-dns --version 1.23.0 \
  --set provider=aws --set "domainFilters[0]=your-org.com" --set policy=sync \
  --set "txtOwnerId=$CLUSTER_NAME" \
  --set image.tag="v0.23.0@sha256:1854499e2b08cee47c40a08e356bff20dcb192dbcfde8378fc3f900f12cad5a3" ...

# Inspect the cloud edge (managed cluster):
kubectl get ingress -n <NS>                 # ADDRESS = the cloud LB DNS name
kubectl describe ingress <ING> -n <NS>      # events: LB provisioned/programmed
kubectl get svc -n <NS> -o wide             # EXTERNAL-IP = LB; NodePort shows unless disabled
kubectl get nodes -L topology.kubernetes.io/zone   # LB targets AZ-spread?

# A load balancer on kind (step 4a). Read a Service's status and finalizer:
kubectl -n <NS> get svc <SVC> -o jsonpath='{.status}{"\n"}{.metadata.finalizers}{"\n"}'
# kind only: let the control plane take load balancer traffic (lab use):
kubectl label node <CONTROL-PLANE-NODE> node.kubernetes.io/exclude-from-external-load-balancers-
# kind only: the pinned controller, Services only (no Gateway API CRDs):
cloud-provider-kind --gateway-channel disabled --enable-default-ingress=false
# kind only: what the emulated load balancer thinks of each backend:
curl -s -m 5 "http://<LB-IP>:10000/clusters" | grep '::health_flags::'

# Cross-zone and Azure probes, cited and not run (cross-zone section):
#   AWS NLB cross-zone, a Service annotation, off by default:
#   service.beta.kubernetes.io/aws-load-balancer-attributes: load_balancing.cross_zone.enabled=true
#   GKE internal LB Service: spec.trafficDistribution: PreferSameZone (needs GKE subsetting).
#   Azure Standard LB probe settings, as Service annotations:
#   service.beta.kubernetes.io/azure-load-balancer-health-probe-protocol
#   service.beta.kubernetes.io/azure-load-balancer-health-probe-request-path

# Is an enforcer running? A running agent is not proof: prove a denied
# connection instead (Part 02 ch.06).
kubectl get pods -n kube-system | grep -Ei 'aws-node|calico|cilium|azure-cni'
# GKE Dataplane V2: the grep above prints nothing there. Its enforcer is the
# anetd DaemonSet, which this selector lists. Observed on GKE
# 1.37.1-gke.1552000 (2026-11-04).
kubectl get pods -n kube-system -l k8s-app=cilium

# Prove the Bookstore network objects are UNCHANGED (RUNNABLE on kind):
kubectl apply --dry-run=client -f examples/bookstore/raw-manifests/50-ingress.yaml
```

Minimal cloud-edge overlay fragment (annotations and a host patch on the base
Ingress, with no kind; step 3 adds the transforms):

```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/scheme: internal              # internet-facing only on purpose
    alb.ingress.kubernetes.io/target-type: ip               # direct-to-Pod
    alb.ingress.kubernetes.io/certificate-arn: <ACM-ARN>    # cloud-managed TLS
    external-dns.alpha.kubernetes.io/hostname: <HOST>       # ExternalDNS
spec:
  ingressClassName: alb                    # the CLOUD controller (not Traefik)
  rules:
    - host: <HOST>                 # the host patch; paths as in 50-ingress.yaml
```

Checklist:

- [ ] API server **private**, or public with **authorised networks**; nodes
      private with NAT egress (Hands-on step 1)
- [ ] Load balancers **internal by default** on AWS (on GKE, set
      `spec.loadBalancerClass`); internet-facing and source ranges set on
      purpose; `allocateLoadBalancerNodePorts: false` where the LB targets Pods
- [ ] Edge is a **shared Ingress/Gateway**, not N `type: LoadBalancer`
      Services; the LB is **deleted before the cluster** (no orphan bill)
- [ ] LB controller + ExternalDNS installed via **pinned Helm**, using
      **workload identity** ([ch.03](03-cloud-identity.md)); no static key
- [ ] **VPC CIDRs / Pod density planned** (prefix delegation; subnet sizing):
      no `Pending`-for-no-IP at scale
- [ ] **Load balancer traffic admitted:** a `60-` overlay `ipBlock` for the LB
      subnets (on GKE, the node subnet), because LB traffic matches no
      namespace selector
- [ ] Managed CNI **actually enforces** `60-networkpolicy.yaml` (VPC CNI
      1.21.0 or later, Dataplane V2, or an AKS `--network-policy` engine),
      proven by a refused connection in CI
      ([Part 02 ch.06](../02-networking/06-network-policies.md))
- [ ] **Cross-zone** chosen on purpose for each load balancer type, with the
      data transfer cost known ([cross-zone section][cross-zone])
- [ ] **Direct-to-Pod** LB targeting (IP target-type / NEG) + PDBs for graceful
      target draining ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md))
- [ ] Edge standardised on **Gateway API** for portability where possible
      ([Part 02 ch.05](../02-networking/05-gateway-api.md)); cloud-managed TLS
- [ ] Private cluster: NAT egress + **default-deny egress + tight ipBlock/FQDN**
      + DNS-egress allow + metadata-endpoint block ([ch.03](03-cloud-identity.md))
- [ ] Bookstore `40-/50-/51-/60-` files **unchanged** (cloud config is an
      overlay), verified by the kind dry-run

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why does AWS VPC CNI assign one VPC IP per Pod, and what's the operational consequence?**
    <details><summary>Show answer</summary>

    Each Pod gets a real, routable VPC IP allocated from the ENI/secondary-IP pool attached to its node. The benefit is native VPC routing: no overlay, no encapsulation, security groups can match Pods directly. The consequence is **IP exhaustion**: m5.large nodes only support a fixed number of secondary IPs per ENI, so a node has a hard Pod-IP cap regardless of CPU/memory. The fix is **prefix delegation**: each ENI slot holds an IPv4 /28 block of 16 addresses instead of one.

    </details>

2. **Your `Service type=LoadBalancer` provisioned an ELB Classic, but you wanted an NLB with Pod-IP targets (not node-IP). What changes?**
    <details><summary>Show answer</summary>

    You need (a) the AWS Load Balancer Controller to reconcile the Service. On current versions its mutating webhook sets the load balancer class for new Services, and the controller docs warn against adding the type annotation to an existing one. (b) The annotations `service.beta.kubernetes.io/aws-load-balancer-type: external` and `aws-load-balancer-nlb-target-type: ip`. (c) A deliberate `aws-load-balancer-scheme`. The controller defaults to `internal`, so set `internet-facing` only when the NLB should be public. The `ip` target type registers Pod IPs directly, which skips the node-port hop.

    </details>

3. **You apply `NetworkPolicy` to deny ingress to `catalog`, but traffic from `storefront` still works on GKE. What is happening?**
    <details><summary>Show answer</summary>

    Enforcement is a separate setting. On GKE Standard the NetworkPolicy add-on and enforcement on the nodes must both be on, and enabling only the add-on enforces nothing. The fix is to enable Dataplane V2, which enforces with no separate switch, or to turn on both settings. The lesson: `kubectl apply` accepting the object says nothing about enforcement, so prove it with a connection that must be refused. On AKS the same check applies, because the engine is set with `--network-policy`.

    </details>

4. **Hands-on: install ExternalDNS in dry-run mode against your hosted zone, deploy a `Service type=LoadBalancer` with an `external-dns.alpha.kubernetes.io/hostname` annotation, and watch the controller logs. Now delete the Service. What DNS record state do you see?**
    <details><summary>What you should see</summary>

    ExternalDNS reconciles a Route53 A/ALIAS record pointing at the LB's DNS name when the Service is created. When the Service is deleted, `--policy=sync` removes the record. The chart requires `policy` and gives it no default, so the choice is explicit. With `--policy=upsert-only`, the record stays and needs a manual cleanup. The pattern matters because orphaned DNS records pointing at recycled LBs is a classic phishing/hijack vector: make sure your DNS lifecycle matches your Service lifecycle.

    </details>

5. **When would you choose Gateway API over the AWS Load Balancer Controller's `Ingress` annotations?**
    <details><summary>Show answer</summary>

    Gateway API gives you a portable, cloud-neutral abstraction for north-south traffic (works on EKS, GKE, AKS, on-prem with NGINX/Envoy/Istio) and separates concerns: cluster operator owns `GatewayClass`/`Gateway`, app team owns `HTTPRoute`. The ALB annotation soup is AWS-specific and bleeds infrastructure concerns into app YAML. Choose Gateway API when portability or role separation matters; stick with annotations when you need an ALB-specific feature (e.g. WAF integration, Cognito auth) that Gateway API does not yet abstract. See [Part 02 ch.05](../02-networking/05-gateway-api.md).

    </details>

6. **Your EKS cluster has the public endpoint on, with the public access CIDRs set to your office range. CI runners outside that range time out on `kubectl`. A colleague proposes turning on private endpoint access and leaving the rest alone. Will that fix CI, and what is the safer fix?**
    <details><summary>Show answer</summary>

    No. The private endpoint answers only from inside the VPC or a connected network, so runners on the internet still cannot reach it. The public access CIDRs change only the public endpoint, so the choice is to add the runners' egress range, which widens exposure, or to run CI inside the VPC or a connected network and turn public access off. The safer fix is the second: then nothing outside the VPC can reach the API.

    </details>

7. **A `Local` Service on kind with cloud-provider-kind: one node answers
   `200` on the health-check node port and the other answers `503`. Which node
   gets the traffic, and what address does the Pod see as the client?**
    <details><summary>Show answer</summary>

    Only the node that answers `200` gets connections. In step 4a, the
    recording sent all 20 requests to the worker and none to the control plane,
    which Envoy had marked `failed_active_hc`. The Pod saw the load balancer's
    address, not the client's, because this emulator is a proxy. The load
    balancer decides by the health check, not by where the client is. Source IP
    is in [Part 02 ch.02](../02-networking/02-services.md), and the probe by
    hand is in [Part 02 ch.07](../02-networking/07-service-data-path.md).

    </details>

8. **Your NLB has cross-zone off, with 2 targets in one zone and 8 in
   another, and DNS sends each zone's load balancer node half of the clients.
   What share of the traffic does each target get, and what does turning
   cross-zone on cost?**
    <details><summary>Show answer</summary>

    With cross-zone off, each node sends only to targets in its own zone. Each
    of the 2 targets gets 25 percent and each of the 8 gets 6.25 percent. With
    it on, each of the 10 targets gets 10 percent. The cost is that EC2 data
    transfer charges apply ([AWS target groups][aws-tg-cz]). The shares are
    AWS's own example ([how Elastic Load Balancing works][aws-elb-how]), with
    round-robin DNS. This chapter did not run it, because kind nodes are not
    zones.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.5: Pod Networking** (the CNI,
  IPAM, and policy enforcement in production) and **ch.6: Service Routing**
  (edge routing, cloud LB integration, ingress controllers at production
  scale).
- **Lukša, _Kubernetes in Action_ 2e, ch.11–12** (Services and Ingress: the
  portable objects the cloud controllers reconcile into real LBs).
- Official: AWS Load Balancer Controller
  <https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/>,
  Amazon VPC CNI
  <https://docs.aws.amazon.com/eks/latest/userguide/managing-vpc-cni.html>,
  GKE container-native load balancing
  <https://cloud.google.com/kubernetes-engine/docs/concepts/container-native-load-balancing>,
  AKS networking
  <https://learn.microsoft.com/en-us/azure/aks/concepts-network>, ExternalDNS
  <https://kubernetes-sigs.github.io/external-dns/>, and Cilium
  <https://docs.cilium.io/>.
- Bare-metal Service addresses, with MetalLB in layer 2 and with BGP:
  [10.08](08-self-managed-and-bare-metal.md).
- Cited for the cloud behaviour in this chapter, checked 2026-10-31:
  [EKS cluster endpoint access][eks-endpoint],
  [EKS network policies with the VPC CNI][eks-vpc-cni-netpol],
  [GKE private clusters][gke-private],
  [GKE internal load balancing][gke-internal-lb],
  [GKE network policy][gke-netpol],
  [AKS private clusters][aks-private],
  [AKS authorised IP ranges][aks-ip-ranges],
  [AKS internal load balancers][aks-internal],
  [AKS standard load balancer][aks-lb-standard],
  [AKS network policies][aks-netpol],
  [AWS Load Balancer Controller Service annotations][aws-lb-svc],
  [AWS Load Balancer Controller Ingress annotations][aws-lb-ing],
  [ExternalDNS flags][external-dns-flags],
  [Kubernetes Services][k8s-svc], and
  [creating an external load balancer][k8s-lb-svc].
- Cited for the GKE notes, checked 2026-11-04:
  [ExternalDNS GKE tutorial][external-dns-gke],
  [GKE LoadBalancer Service parameters][gke-lb-params], and
  [GKE network policy][gke-netpol].
- Cited for the cross-zone and Azure notes, and for step 4a, checked
  2026-12-21:
  [cloud-provider-kind v0.12.0][cpk-readme],
  [Docker daemon security][docker-security],
  [AWS how Elastic Load Balancing works][aws-elb-how],
  [AWS NLB cross-zone][aws-nlb-cz],
  [AWS NLB attributes][aws-nlb-attr],
  [AWS Load Balancer Controller Service annotations][aws-lb-svc],
  [GKE LoadBalancer Service parameters][gke-lb-params] (read again 2026-12-22),
  [Envoy releases][envoy-releases] and
  [Envoy release policy][envoy-releases-md] (both checked 2026-12-22),
  [Kubernetes Service load balancer IP mode][k8s-lb-ipmode],
  [AWS target group attributes][aws-tg-cz],
  [AWS NLB health checks][aws-nlb-hc],
  [AWS ALB health checks][aws-alb-hc],
  [AWS data transfer charges][aws-cur],
  [GKE zonal affinity][gcp-zonal],
  [GKE LoadBalancer Services][gke-svc-lb],
  [Google Cloud network pricing][gcp-net-price],
  [Google Cloud health check concepts][gcp-hc],
  [Azure Standard LB availability zones][azure-lb-az],
  [Azure custom probes][azure-probe],
  [Azure bandwidth pricing][azure-bw],
  [cloud-provider-azure load balancer][cpa-lb],
  [AGC overview][agc-overview],
  [AGC Ingress][agc-ingress],
  [AGC Gateway API][agc-gateway],
  [Kubernetes virtual IPs][k8s-vips],
  [Kubernetes Services][k8s-svc],
  [KEP-1860][kep-1860], and
  [labels and taints][k8s-exclude].

[eks-endpoint]: https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html
[eks-vpc-cni-netpol]: https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html
[gke-private]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/private-clusters
[gke-internal-lb]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/internal-load-balancing
[gke-netpol]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy
[gke-lb-params]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/service-load-balancer-parameters
[aks-private]: https://learn.microsoft.com/en-us/azure/aks/private-clusters
[aks-ip-ranges]: https://learn.microsoft.com/en-us/azure/aks/api-server-authorized-ip-ranges
[aks-internal]: https://learn.microsoft.com/en-us/azure/aks/internal-lb
[aks-lb-standard]: https://learn.microsoft.com/en-us/azure/aks/load-balancer-standard
[aks-netpol]: https://learn.microsoft.com/en-us/azure/aks/use-network-policies
[aws-lb-svc]: https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/service/annotations/
[aws-lb-ing]: https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/
[aws-lb-install]: https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/installation/
[external-dns-flags]: https://kubernetes-sigs.github.io/external-dns/latest/docs/flags/
[external-dns-gke]: https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/gke/
[k8s-svc]: https://kubernetes.io/docs/concepts/services-networking/service/
[k8s-lb-svc]: https://kubernetes.io/docs/tasks/access-application-cluster/create-external-load-balancer/
[step-4a]: #4a-a-load-balancer-on-kind-what-cloud-provider-kind-adds-run
[cross-zone]: #cross-zone-load-balancing-and-what-it-costs-cited-not-run
[cpk-readme]: https://github.com/kubernetes-sigs/cloud-provider-kind/blob/v0.12.0/README.md
[docker-security]: https://docs.docker.com/engine/security/
[kep-1860]: https://www.kubernetes.dev/resources/keps/1860/
[k8s-lb-class]: https://kubernetes.io/docs/concepts/services-networking/service/#load-balancer-class
[k8s-vips]: https://kubernetes.io/docs/reference/networking/virtual-ips/
[k8s-exclude]: https://kubernetes.io/docs/reference/labels-annotations-taints/#node-kubernetes-io-exclude-from-external-load-balancers
[aws-nlb-cz]: https://docs.aws.amazon.com/elasticloadbalancing/latest/network/network-load-balancers.html#cross-zone-load-balancing
[aws-nlb-attr]: https://docs.aws.amazon.com/elasticloadbalancing/latest/network/network-load-balancers.html#load-balancer-attributes
[envoy-releases]: https://github.com/envoyproxy/envoy/releases
[envoy-releases-md]: https://github.com/envoyproxy/envoy/blob/main/RELEASES.md
[k8s-lb-ipmode]: https://kubernetes.io/docs/concepts/services-networking/service/#load-balancer-ip-mode
[aws-elb-how]: https://docs.aws.amazon.com/elasticloadbalancing/latest/userguide/how-elastic-load-balancing-works.html#cross-zone-load-balancing
[aws-tg-cz]: https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html#target-group-cross-zone
[aws-cur]: https://docs.aws.amazon.com/cur/latest/userguide/cur-data-transfers-charges.html
[aws-nlb-hc]: https://docs.aws.amazon.com/elasticloadbalancing/latest/network/target-group-health-checks.html
[aws-alb-hc]: https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html
[gcp-zonal]: https://docs.cloud.google.com/load-balancing/docs/internal/zonal-affinity
[gke-svc-lb]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/service-load-balancer
[gcp-net-price]: https://cloud.google.com/vpc/network-pricing
[gcp-hc]: https://docs.cloud.google.com/load-balancing/docs/health-check-concepts
[azure-lb-az]: https://learn.microsoft.com/en-us/azure/load-balancer/load-balancer-standard-availability-zones
[azure-probe]: https://learn.microsoft.com/en-us/azure/load-balancer/load-balancer-custom-probe-overview
[azure-bw]: https://azure.microsoft.com/en-us/pricing/details/bandwidth/
[cpa-lb]: https://cloud-provider-azure.sigs.k8s.io/topics/loadbalancer/
[agc-overview]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/overview
[agc-ingress]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/how-to-ssl-offloading-ingress-api
[agc-gateway]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/how-to-ssl-offloading-gateway-api
