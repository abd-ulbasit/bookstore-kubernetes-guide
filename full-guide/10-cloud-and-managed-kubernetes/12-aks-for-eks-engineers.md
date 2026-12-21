# AKS for engineers who know EKS

> AKS runs the Kubernetes API you already know. Four areas behave
> differently: the network, sign-in, the nodes and the policy engine. This
> chapter is taught from Microsoft's documentation. It maps EKS to AKS, then
> covers Azure CNI Overlay with Cilium, Entra ID with Azure RBAC and local
> accounts off, node pools and upgrade channels, Azure Policy and Application
> Gateway for Containers. The lab validates and tests one azurerm root
> offline, and it touches no AKS cluster.

**Estimated time:** ~30 min read · ~10 min hands-on (the script took 26
seconds on a runner, the 216M provider download included)

**Prerequisites:** [10.01][p01] managed Kubernetes model · [10.02][p02]
provisioning and IaC · [10.03][p03] cloud identity · [10.04][p04] cloud
networking · [10.06][p06] node autoscaling · [10.07 Part 3][p07] the mock
provider · [05.07][p05] admission and policy as code · [02.05][p0205] Gateway
API · [02.06][p0206] network policies

**You'll know after this:**

- name the four areas where AKS differs from EKS, and the Azure default for
  each
- check a cluster for kubenet, enabled local accounts, a public API server
  and node pools with no OS upgrade channel
- write an Azure RBAC role assignment for a user, and say why the Writer
  role can read Secrets
- explain why a passing mock test is not proof that Azure will accept a plan
- read the address plan of an overlay cluster and count its nodes

<!-- tags: cloud, aks, azure, terraform, terraform-test, azure-cni-overlay, cilium, entra-id, azure-rbac, workload-identity, node-auto-provisioning, azure-policy, gateway-api -->

## Why this exists

This chapter is documentation-taught. No AKS cluster was created for it, and
none was created for the rest of Part 10 ([10.01][p01] says so near its start).
Every AKS behaviour it states is cited from Microsoft Learn, each page was
checked on 2026-12-21, and the page's own updated date is given where the
claim leans on it. The lab is offline. It touches no AKS and creates no
cluster of any kind. It runs Terraform plans against a mock provider and scans
the result with Trivy, and whatever the lab cannot show is listed under "Cited,
not run".

AKS was left out of the first plan for Part 10 on purpose. This is the
smaller chapter that serves an engineer who already knows EKS and joins a team
that runs AKS. It does not reteach Kubernetes. It covers what changes when the
same API runs on Azure, and it leans on the Part 10 chapters for the shared
material.

Several AKS defaults need a check before a cluster takes traffic. The
threats table below lists them, with the control for each.

## Mental model

The Kubernetes objects are the same. Pods, Deployments, RBAC rules,
NetworkPolicies and admission webhooks behave as they do elsewhere. Four
things move.

- **The network.** Overlay is the default. If you do not pass a network
  plugin, AKS uses Azure CNI Overlay. Only nodes take subnet addresses, and
  pods take a private range of their own ([Azure CNI Overlay][cni], updated
  2026-08-07).
- **The sign-in.** Microsoft Entra ID signs people in where EKS uses IAM.
  Azure RBAC decides what a signed-in user may do in the cluster. Local
  accounts are a second path, and you must turn them off ([local
  accounts][local], updated 2026-04-23).
- **The nodes.** Nodes come from Virtual Machine Scale Set pools, or from
  node auto-provisioning (NAP), which is based on Karpenter ([NAP][nap],
  updated 2026-12-14). A NAP cluster cannot change its outbound type after
  creation.
- **The policy.** Azure Policy for Kubernetes runs Gatekeeper for you, as an
  add-on. A second Gatekeeper that you install yourself is not supported
  ([Azure Policy for Kubernetes][policy], updated 2026-08-28).

Each move is a question to answer on the cluster in front of you. Do not
assume the EKS setting carried over.

## Threats and controls

Only threats specific to AKS are listed. The general Kubernetes controls are
in Part 05. The dates in brackets are the Microsoft Learn page's own updated
dates.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Kubenet retires on 2028-03-31 ([configure kubenet](https://learn.microsoft.com/en-us/azure/aks/configure-kubenet), 2026-07-31) | Move each cluster to Azure CNI Overlay before that date. Check the network plugin on every cluster now | [10.04](04-cloud-networking-and-load-balancing.md), and the IP plan in chapter 10.10 <!-- link-later: 10.10 --> |
| Unaudited local admin credential ([local accounts](https://learn.microsoft.com/en-us/azure/aks/local-accounts), 2026-04-23) | Disable local accounts. The `--admin` path stays open even with Entra integration, so give admin access through an Entra admin group | [10.03](03-cloud-identity.md) |
| Azure Kubernetes Service RBAC Writer can read Secrets ([manage Azure RBAC](https://learn.microsoft.com/en-us/azure/aks/manage-azure-rbac), 2026-08-18) | Grant Reader by default. Reader cannot see Secrets. Writer can read them and run Pods as any ServiceAccount in the namespace, so grant Writer only where it is needed | [05.01](../05-security/01-authn-authz-rbac.md) |
| Public API server whose traffic goes through the outbound type ([egress outbound type](https://learn.microsoft.com/en-us/azure/aks/egress-outboundtype), 2026-10-08) | Use a private cluster, or API server VNet integration. In a non-private cluster AKS routes API server traffic through the outbound type | [10.04](04-cloud-networking-and-load-balancing.md) |
| Unmanaged egress ([egress outbound type](https://learn.microsoft.com/en-us/azure/aks/egress-outboundtype), 2026-10-08) | Choose the outbound type on purpose. New clusters on an AKS-managed VNet get private subnets with no default outbound access, from 2026-03-31. With a user-defined route, AKS builds no egress path, so you add a 0.0.0.0/0 route to a gateway you run | [14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md) for the EKS side |
| Unpatched nodes ([node OS upgrades](https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-node-os-image), 2026-11-18) | Set a node OS upgrade channel for each pool, and check its maintenance window. NodeImage is the default for new Standard clusters since API 2023-06-01, and it is disruptive | [10.06](06-node-autoscaling-cost-multicloud.md) |
| Azure Policy sync delay and an unsupported second Gatekeeper ([Azure Policy for Kubernetes](https://learn.microsoft.com/en-us/azure/governance/policy/concepts/policy-for-kubernetes), 2026-08-28) | Use only the add-on's Gatekeeper. The add-on syncs assignments every 15 minutes, so a policy change can take that long to reach the cluster. Test after the sync | [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A federated credential shared by workloads that need different Azure access | One user-assigned identity and one federated credential per workload, naming that workload's ServiceAccount. Do not reuse an identity across namespaces | [10.03](03-cloud-identity.md), section 2d |
| A mock that passes what Azure refuses | A mock run checks what the provider checks at plan time. Azure's own refusals come at apply time, so a passing mock test is not proof that Azure will accept the plan | [10.07 Part 3](07-iac-scanning-and-cloud-iam-guardrails.md#part-3-terraform-test-with-a-mock-provider) |

## Diagrams

### Diagram A: the address plan of an overlay cluster

Read the plan from the VNet down. The node subnet takes one address per node,
and Azure reserves the first four addresses and the last one of the 256. The
pod range is a separate private CIDR, and each node takes one /24 from it.
Each node runs up to 250 pods. Pod traffic that leaves the cluster is NATed
to the node's address.

```mermaid
flowchart TB
  vnet["VNet: the address space you choose"]
  subnet["Node subnet: a /24<br/>251 usable addresses"]
  nodes["Nodes: one subnet address each"]
  pods["Pod CIDR, default 10.244.0.0/16<br/>one /24 per node"]
  svc["Service CIDR, smaller than /12<br/>ClusterIP addresses"]
  nat["Pod traffic leaving the cluster<br/>NATed to the node IP"]
  vnet --> subnet
  subnet --> nodes
  pods -. "one /24 per node" .-> nodes
  nodes --> nat
  svc --- pods
```

Count nodes from the subnet and the pod CIDR, not from the pods. A /16 pod
CIDR holds 256 node /24s, so it has room for 256 nodes. Overlay supports up
to 5,000 nodes per cluster.

### Diagram B: who may call the Kubernetes API

Three checks decide a call. The user signs in to Entra ID through kubelogin.
The API server checks the Azure RBAC role assignment for that user. The call
then reaches the Kubernetes object. The Entra tenant must be the
subscription's tenant, and a role assignment can take up to 5 minutes to
apply.

The local admin credential path is drawn dashed and greyed out. Once local
accounts are disabled, that path does not exist.

```mermaid
flowchart LR
  user["Entra user"]
  kl["kubelogin<br/>gets an Entra token"]
  api["API server"]
  rbac["Azure role assignment<br/>AKS RBAC Writer, at the scope you assign"]
  obj["Kubernetes object<br/>Pods, Secrets, Roles"]
  local["local admin credential (--admin)"]
  user --> kl --> api --> rbac --> obj
  local -. "disabled" .-> api
  classDef crossed fill:#eee,stroke:#999,stroke-dasharray: 5 5
  class local crossed
```

## The map: EKS to AKS

Most of what you know from EKS has an AKS counterpart. The names differ, and
some defaults differ more. The table pairs each EKS piece with its AKS piece,
says what changes, and points to the chapter that teaches it.

| EKS | AKS | What changes | Taught in |
|---|---|---|---|
| Managed control plane and shared responsibility | Managed control plane | Both providers run the control plane. Your review covers the cluster settings you set. | [10.01](01-managed-kubernetes-model.md) |
| VPC CNI | Azure CNI Overlay | Pods take addresses from a private CIDR, not from the subnet. Overlay is the default when no plugin flag is given. | [10.04](04-cloud-networking-and-load-balancing.md) |
| Managed node groups, Fargate, Auto Mode | System and user node pools, NAP, AKS Automatic | System pools host the add-ons, and a taint can keep apps off them. User pools run your workloads and can have zero nodes. Map by the job each one does, not by name. | [10.01](01-managed-kubernetes-model.md), [10.06](06-node-autoscaling-cost-multicloud.md) |
| IRSA and EKS Pod Identity | Entra Workload ID | Pods get Entra tokens through a federated credential on a ServiceAccount. The OIDC issuer is on by default in azurerm 5.0. | [10.03](03-cloud-identity.md), section 2d |
| Access entries | Entra groups plus Azure RBAC | Cluster access comes from Entra identity and Azure role assignments. Local accounts are on by default. Turn them off with `local_account_disabled`. | [10.02](02-provisioning-and-iac.md) |
| Karpenter | NAP (node auto-provisioning) | NAP is built on Karpenter and the AKS Karpenter provider. It uses NodePool, AKSNodeClass and NodeClaim objects. | [10.06](06-node-autoscaling-cost-multicloud.md) |
| AWS Load Balancer Controller | Application Gateway for Containers | The ALB controller runs in the cluster. It needs a delegated subnet and a user-assigned identity, and it implements Gateway API and Ingress. | [10.04](04-cloud-networking-and-load-balancing.md) |
| Cluster lifecycle and upgrades | Auto-upgrade channels, node OS channels, maintenance windows | Upgrades are set per cluster. Auto-upgrade is off until you pick a channel. | [14.02](../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md) |
| SCPs and guardrails | Azure Policy and Deployment Safeguards | Azure Policy assigns rules at Azure scopes. The add-on enforces them inside the cluster as Gatekeeper constraints. | [10.07](07-iac-scanning-and-cloud-iam-guardrails.md), [05.07](../05-security/07-admission-control-and-policy-as-code.md) |

The networking and identity rows change a design the most. The next sections
take networking first. Identity is in [10.03](03-cloud-identity.md) and
[10.02](02-provisioning-and-iac.md), and the policy rows return in
[05.07](../05-security/07-admission-control-and-policy-as-code.md).

## Networking

The pod network on AKS is a choice you make when you create the cluster. One
of the choices is being retired, and the lab's root does not offer it. Read
this section before you pick a plugin for a new cluster.

### Azure CNI Overlay

Azure CNI Overlay gives pods addresses from a private CIDR that is separate
from the node subnet. Only the nodes take addresses from your subnet. The
[Overlay page][overlay] sets the rules:

- **Subnet addresses.** Only nodes take IPs from the subnet. Each node gets a
  fixed /24 from the pod CIDR, and that cannot be changed later.
- **Scale.** Up to 250 pods per node and up to 5,000 nodes per cluster.
- **Egress.** Pod traffic that leaves the cluster is NATed to the node IP.
- **Reuse.** The same pod CIDR can be used on several independent clusters in
  one VNet.
- **No overlap.** The pod CIDR must not overlap the node subnet or any
  connected network, such as peering, ExpressRoute or VPN.
- **Expansion.** On Linux-only clusters the pod CIDR can be expanded to a
  contiguous superset.
- **Service CIDR.** It must be smaller than /12.
- **NSGs.** NSG rules still apply to pod traffic, which is not encapsulated.
  Node CIDR to node CIDR, and node CIDR to pod CIDR, must be allowed.
- **Defaults.** The default pod CIDR is 10.244.0.0/16. If you give no
  `--network-plugin` flag, AKS uses Overlay. The [Azure CNI page][azure-cni]
  notes that `--network-plugin azure` without a mode keeps the older
  node-subnet mode, for compatibility.

A /24 node subnet has 256 addresses. Azure reserves five of them, the first
four and the last, so 251 are usable. The address arithmetic section below
works through the numbers.

### Cilium as data plane and policy engine

Azure CNI Powered by Cilium uses an eBPF data plane with Cilium network policy
built in. You do not add a separate policy engine. The [Cilium page][cilium]
offers three IPAM options: overlay, pod subnet and node subnet (legacy).

Azure's own network policy manager (NPM) is on its way out. It is unsupported
on Windows from 2026-09-30 and on Linux from 2028-09-30. On overlay clusters
the page recommends Azure CNI Powered by Cilium. The other supported options
are the Azure iptables data plane with Calico, or with Azure NPM.

Cilium has a minimum version for each Kubernetes version. The page's table
says that 1.36 needs Cilium 1.19.6. The table has no row for 1.37, so check
the page before you plan a 1.37 cluster.

In the azurerm provider, `network_data_plane = "cilium"` needs overlay or a
pod subnet. `network_policy = "cilium"` needs that data plane. AKS Automatic
uses overlay powered by Cilium by default.

For the policy side of this, see
[02.06](../02-networking/06-network-policies.md). For Cilium on EKS, see
[14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md).

### kubenet retires on 31 March 2028

kubenet is the older AKS pod network. It retires on 31 March 2028. Azure's
[kubenet page][kubenet] (updated 2026-07-31) says to move to Azure CNI
Overlay before then.

kubenet pods get their routes from route tables and UDRs that you manage. That
design caps a cluster at 400 nodes, which is the UDR route limit. It also has
no Azure network policy and no Windows node pools. Each node gets a /24 from
the default pod CIDR, 10.244.0.0/16.

The issue that tracks the retirement is [Azure/AKS#4859][aks4859], opened on
2025-03-12. It recommends Azure CNI Overlay with the Cilium data plane.

The Terraform root this chapter builds has no kubenet path. You will not see a
kubenet cluster in the lab. If you run kubenet today, plan the move now, and
check the 400-node limit before the cluster grows past it.

### Egress

On AKS, the `outboundType` setting decides how pods reach the internet. The
[egress page][egress] (updated 2026-10-08) lists these values:

- **loadBalancer.** The default. Outbound traffic goes through the cluster's
  load balancer.
- **managedNATGateway.** For AKS-managed VNets. From API version 2026-06-01 it
  defaults to a StandardV2 NAT gateway where one is available. A Standard to
  StandardV2 migration is one-way.
- **userAssignedNATGateway.** For VNets you bring. You supply the NAT gateway.
- **userDefinedRouting.** You bring the route. AKS builds no egress path, so
  the subnet's route table needs a 0.0.0.0/0 route to a gateway or NVA.
- **none.** Only for network isolated clusters.
- **block.** In preview.

Default outbound access for VMs ended on 2026-03-31. New clusters on an
AKS-managed VNet put their subnets in private subnets, so outbound traffic
must come from one of the outbound types above or from a route you add.

Clusters on Node Auto-Provisioning (NAP) cannot change the outbound type after
creation. Choose it before you create the cluster.

The root in this chapter brings its own subnet. It allows `loadBalancer`,
`userAssignedNATGateway` and `userDefinedRouting`. `managedNATGateway` is not
on that list. The EKS side of egress is in
[14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md).

### The address arithmetic

The numbers below come from the lab's steps 7 to 8b, which use
`terraform console` as a calculator on pure expressions. Nothing is planned.
The lab script runs each command in a scratch directory named `calc` and
installs Terraform at a pinned release in its first step, so the blocks show
the recorded output. [Part 4 of the hands-on](#part-4-the-address-arithmetic)
names the steps.

#### How many nodes a pod CIDR holds

When every node takes one /24 from the pod CIDR, the prefix length of the pod
CIDR sets the node count. A /24 holds one node, and each step up in size
doubles the count. The lab's expression is `pow(2, 24 - p)`.

```bash
(cd calc && echo '{ for p in [24, 22, 20, 18, 16, 14, 12, 11] : "/${p}" => pow(2, 24 - p) }' | terraform console)
```

<!-- gate: output -->

```
{
  "/11" = 8192
  "/12" = 4096
  "/14" = 1024
  "/16" = 256
  "/18" = 64
  "/20" = 16
  "/22" = 4
  "/24" = 1
}
```

The /16 row shows 256 nodes. The /11 row shows 8192, which is above the
5,000-node limit for Overlay. A /11 pod CIDR holds more nodes than the cluster
can use.

#### Usable addresses in a node subnet

The lab computes `pow(2, 32 - p) - 5` for each node subnet prefix. The five
addresses are the ones Azure reserves.

```bash
(cd calc && echo '{ for p in [28, 27, 26, 24, 23, 22] : "/${p}" => pow(2, 32 - p) - 5 }' | terraform console)
```

<!-- gate: output -->

```
{
  "/22" = 1019
  "/23" = 507
  "/24" = 251
  "/26" = 59
  "/27" = 27
  "/28" = 11
}
```

A /24 node subnet has 251 usable addresses, which matches the Overlay page.

The legacy node-subnet model takes its pod addresses from the same subnet, so
the subnet sets the node limit. The lab's sum takes one address for each node
and 30 for its pods. Run it for a /24 with this command.

```bash
(cd calc && echo 'floor((pow(2, 32 - 24) - 5) / (30 + 1))' | terraform console)
```

<!-- gate: output -->

```
8
```

A /24 holds 8 nodes at 30 pods each under that model.

#### The DNS service address

The root sets the cluster DNS address from the service CIDR. You give the
service range, and the root derives the DNS address, so the two cannot
disagree. The lab calls `cidrhost(service, 10)`, which returns the tenth
address in the range.

```bash
(cd calc && echo 'cidrhost("10.96.0.0/16", 10)' | terraform console)
```

<!-- gate: output -->

```
"10.96.0.10"
```

The service CIDR has to be smaller than /12, and 10.96.0.0/16 is. The
`dns_service_ip` argument must be set together with `service_cidr`.

The IP plan script in chapter 10.10 <!-- link-later: 10.10 --> turns this
arithmetic into a plan for a real set of ranges. The EKS side of the same
arithmetic is in [10.04](04-cloud-networking-and-load-balancing.md).

## Identity and access

AKS makes two decisions for every request. The first is who may get a
cluster credential. The second is what that credential may do. Each one has
a default that you should change before the cluster takes real traffic.

### Entra ID with Azure RBAC, local accounts off

Local accounts are on by default. The `--admin` option is a path to the local
admin credential, and it stays a non-auditable path even when the cluster
uses Entra ID. Turning Entra ID on is not enough by itself. You also have to
turn local accounts off ([local accounts][local]).

The root's cluster resource sets both. This fragment is copied from
`main.tf`:

```hcl
  local_account_disabled            = true
  role_based_access_control_enabled = true
  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.current.tenant_id
  }
```

Members of an Entra admin group can still get non-admin credentials. If you
disable local accounts on a cluster that already has them, rotate the cluster
certificates afterwards, as the same page describes.

With `azure_rbac_enabled`, Kubernetes checks use Azure role assignments. AKS
has four built-in roles ([Azure RBAC][rbac]):

- **Azure Kubernetes Service RBAC Reader.** It cannot see Secrets.
- **Azure Kubernetes Service RBAC Writer.** It can read Secrets, and it can
  run Pods as any ServiceAccount in the namespace. For that namespace, treat
  it as close to admin.
- **Azure Kubernetes Service RBAC Admin.**
- **Azure Kubernetes Service RBAC Cluster Admin.**

Grant a role with an `azurerm_role_assignment` at the cluster's scope. The
root grants the Cluster Admin role to one Entra group, and its
`cluster_admin_group_id` variable refuses a value that is not a GUID:

```hcl
resource "azurerm_role_assignment" "cluster_admin" {
  scope                = azurerm_kubernetes_cluster.this.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = var.cluster_admin_group_id
}
```

Role assignments take up to 5 minutes to propagate, so wait before you test a
new grant. The Entra tenant must be the same tenant as the subscription's. On
EKS the same job belongs to access entries, which [10.02][p02] covers.

Keep a way back in. If you lock yourself out, the break-glass path is to
re-enable local accounts, fix the access, and disable them again
([enabling Entra ID authentication][entra]). Write that sequence down before
you need it.

The root's tests check these settings before anything is applied. The
hands-on [Part 2](#part-2-nine-plans-against-a-mock-provider) runs nine plans
in memory and lists the assertions. They say that local accounts must be
disabled, that Azure RBAC must be on, that the OIDC issuer and Workload ID
must both be on, and that the API server must be private by default. Read that
list as the contract for the cluster's secure settings.

### Workload ID

A pod gets an Azure identity through Entra Workload ID. The pod's
ServiceAccount is the subject of a federated credential, and that credential
trusts the cluster's OIDC issuer. [10.03][p03] section 2d explains the
mechanism and walks through the `az` commands, so this section shows only the
Terraform.

The cluster needs the OIDC issuer and Workload ID on. The issuer defaults to
on in azurerm 5.0. Workload ID defaults to off, so set it explicitly.

```hcl
  oidc_issuer_enabled       = true
  workload_identity_enabled = true
```

The federated credential names one ServiceAccount through its `subject`. The
subject has the form `system:serviceaccount:<namespace>:<name>`, so it names
one namespace and one ServiceAccount.

The root's `workload.tf` holds the credential. The variables default to the
namespace `bookstore` and the ServiceAccount `catalog-sa`:

```hcl
resource "azurerm_federated_identity_credential" "catalog" {
  name                      = "catalog-fed"
  user_assigned_identity_id = azurerm_user_assigned_identity.catalog.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject                   = "system:serviceaccount:${var.workload_namespace}:${var.workload_service_account}"
}
```

In azurerm 5.0 the credential lost `parent_id` and `resource_group_name`.
`user_assigned_identity_id` replaces `parent_id` ([5.0 upgrade
guide][upg5]). The provider's AKS Workload Identity guide at v5.16.0 still
shows `parent_id`, so follow the upgrade guide for the 5.x form ([provider
guide][wigd]).

## Nodes and upgrades

### System and user pools

A cluster needs at least one system pool. AKS labels a system pool with
`kubernetes.azure.com/mode: system`, and the pool runs the add-ons that keep
the cluster working. A system pool needs at least two nodes, and three are
recommended. Each VM must have at least 4 vCPU and 4 GB of memory
([system pools][pools]).

The taint `CriticalAddonsOnly=true:NoSchedule` keeps application pods off a
system pool. User pools run your workloads. A user pool can have zero nodes.

The root uses Standard_D4ds_v5, which has 4 vCPU and 16 GiB of memory ([VM
size][vm]). Its system pool never runs fewer than three nodes, spread over
three zones, and it has a surge of 33 percent. Surge is the extra capacity AKS
adds while it replaces nodes in the pool. The provider needs
`temporary_name_for_rotation` because changing some properties cycles the
default pool.

```hcl
  default_node_pool {
    name                         = "system"
    vm_size                      = var.system_vm_size
    vnet_subnet_id               = azurerm_subnet.nodes.id
    zones                        = var.zones
    auto_scaling_enabled         = true
    min_count                    = 3
    max_count                    = var.system_max_count
    only_critical_addons_enabled = true
    temporary_name_for_rotation  = "systmp"
    upgrade_settings {
      max_surge = "33%"
    }
  }
```

The `only_critical_addons_enabled` argument adds the taint. The test
assertion "the system pool must carry the CriticalAddonsOnly taint" checks
it, and the assertion "the second pool must be a user pool" checks the pool
after it. The root's second pool, `user`, has `mode = "User"` and two nodes at
the least.

### Node auto-provisioning and AKS Automatic

Node auto-provisioning (NAP) is Karpenter, managed by AKS. It works from
NodePool and AKSNodeClass resources. [Chapter 10.06][c06] covers the scaling
model. The [NAP page][nap] lists the limits: no Windows pools, no service
principals, the cluster cannot be stopped, and the outbound type is fixed at
creation. The only preview item on that page is dual-stack with NAP.

NAP reached general availability on 2025-07-17 ([announcement][nap-ga]). That
link is a mirror of the Azure Updates feed, not the feed itself.

In azurerm 5.0 the `node_provisioning_profile` block is required. Its `mode`
defaults to `Manual`, which keeps NAP off. Set it to `Auto` to turn NAP on.
The root keeps NAP off unless its `node_auto_provisioning` variable asks for
it. The provider's `default_node_pools` argument takes `Auto` or `None`, and the
root sets it together with `mode`.

```hcl
  node_provisioning_profile {
    mode               = var.node_auto_provisioning ? "Auto" : "Manual"
    default_node_pools = var.node_auto_provisioning ? "Auto" : "None"
  }
```

AKS Automatic is a cluster mode that sets most of this for you. It
preconfigures managed system pools, NAP, Azure RBAC, Cilium overlay
networking, managed NAT gateway egress, deployment safeguards, a stable
upgrade channel at N-1, and the NodeImage node OS channel ([AKS
Automatic][auto]). It reached general availability on 2025-09-16
([announcement][auto-ga]), again a mirror of the Azure Updates feed.

Use the Terraform in this section when a reviewer must read each setting in
code. Use AKS Automatic when you want the Microsoft defaults as written.

### Upgrade channels, node OS channels and maintenance

The cluster upgrade channel decides how the control plane moves to new
versions ([auto-upgrade][auto-up]). The values are `none` (the default when
the argument is omitted), `patch`, `stable` and `rapid`. `stable` runs at N-1
minor with the latest patch. The older `node-image` value is legacy. The root
refuses it, and the test named "refuse_legacy_node_image_channel" checks that
refusal.

```hcl
  automatic_upgrade_channel = var.upgrade_channel == "none" ? null : var.upgrade_channel
  node_os_upgrade_channel   = var.node_os_upgrade_channel
```

The root's variables default to `patch` and `NodeImage`. Its validations
accept `none`, `patch`, `stable` or `rapid` for the cluster channel and refuse
`node-image`. For the node OS channel they accept `NodeImage` or
`SecurityPatch`, so nodes keep receiving patches.

The node OS channel decides how node images move. The values are `None`,
`Unmanaged`, `SecurityPatch` and `NodeImage`. For new Standard clusters on API
version 2023-06-01 and later, the default is `NodeImage`. It ships a weekly
VHD, it is disruptive, and it follows the maintenance windows and the surge
settings ([node OS channels][nodeos]).

Maintenance windows control when AKS may make those changes. Three
configurations exist: `default`, `aksManagedAutoUpgradeSchedule` and
`aksManagedNodeOSUpgradeSchedule`. Microsoft recommends the two `aksManaged`
ones ([planned maintenance][pm]). In azurerm the windows are set with
`maintenance_window_auto_upgrade` and `maintenance_window_node_os`, and each
window lasts between 4 and 24 hours.

From 2027-06-01, a cluster still on an unsupported version gets a
platform-initiated upgrade after a 60-day grace period
([auto-upgrade][auto-up]). Do not wait for that date to move a cluster.

The supported versions are listed on the [supported versions
page][versions]:

| Kubernetes | Milestone                                 |
|------------|-------------------------------------------|
| 1.36       | GA June 2026                              |
| 1.37       | GA October 2026, end of life October 2027 |
| 1.38       | Preview November 2026, GA February 2027   |

For the EKS side of the same lifecycle, see [14.02][c1402].

## Policy and edge

This section covers the policy and edge pieces you will meet first on AKS:
Azure Policy, Deployment Safeguards, Application Gateway for Containers and
the app routing add-on. Some of what follows depends on dates, so check the
page dates before you plan around it.

### Azure Policy for AKS is Gatekeeper v3

Azure Policy for Kubernetes extends Gatekeeper v3, the OPA admission webhook,
into the cluster. You write the rule as an Azure Policy definition. The add-on
turns each definition into a constraint template and a constraint in the
cluster. A few policies become mutation templates instead, because they change
a request rather than refuse it.

The add-on keeps the cluster in step with Azure. It syncs policy assignments
every 15 minutes and runs a full scan every 15 minutes. Compliance reports
hold the violations of the last 45 minutes, so read them as a recent view,
not a history.

Gatekeeper installed outside the add-on is not supported. Do not install your
own copy beside it. The [Azure Policy for Kubernetes page][policy] (updated
2026-08-28) recommends excluding three namespaces from policy: `kube-system`,
`gatekeeper-system` and `azure-arc`.

When a request breaks an assigned policy, the API server refuses it and the
error carries the policy's name. The example on the
[use Azure Policy page][r-usepolicy] is a privileged container, refused with
a message that starts `[denied by azurepolicy-container-no-privilege-...]` and
ends `Privileged container is not allowed`.

If you have written Gatekeeper rules before, the idea carries over. A rule
reads the request, and it denies the request with a reason. The Gatekeeper
section of [05.07][gk0507] covers the Rego side of that. Azure Policy adds the
assignment, the compliance report and the scan on top. The lab in this chapter
cannot show a denial, because it needs a cluster with the add-on. The denial
is listed under "Cited, not run".

### Deployment Safeguards

Deployment Safeguards are a set of workload checks that AKS applies through
Azure Policy. They come in two modes, Warn and Enforce. The
[deployment safeguards page][r-safeguards] (updated 2026-10-20) sets the rules
for each tier:

- An AKS Automatic cluster enforces by default. It cannot move cluster-wide
  to Warn.
- On a Standard cluster, the safeguards are optional.

Plan a rollout with that in mind. On an Automatic cluster you cannot switch the
whole cluster to Warn to see what would break. Test your workloads against the
rules before you apply them, and fix what fails. The baseline in
[01.01][baseline] is the starting point for the workload fields.

### Application Gateway for Containers

Application Gateway for Containers, called AGC here, is the Azure service that
carries traffic into a cluster for Gateway API and Ingress resources. Its
controller, the ALB Controller, runs inside the cluster. The service needs two
things from Azure before it can serve traffic: a delegated subnet, and a
user-assigned managed identity. The [AGC overview][r-agc] (updated
2026-12-16) covers both.

The older product is Application Gateway Ingress Controller, AGIC, which
[10.04](04-cloud-networking-and-load-balancing.md) names as the AKS ingress.
The AGC overview calls AGC a separate Application Gateway offering built for
Kubernetes, with a control plane and data plane shaped by learnings from AGIC.
Treat AGC as the newer design, and read the AGIC notes in 10.04 with that in
mind.

The AGC overview lists the Gateway API implementation as v1.6. Each resource
has its own limits:

| Resource | What AGC supports |
|---|---|
| GatewayClass | The class name used in the how-to is `azure-alb-external`. |
| Gateway | HTTP and HTTPS listeners, on ports 80 and 443 only. |
| HTTPRoute | HTTP routing. |
| GRPCRoute | gRPC routing. |
| ReferenceGrant | The `v1alpha1` version. |
| Ingress | Also supported, next to the Gateway API resources. |

Listeners on any other port are outside what AGC supports, so check the ports
when you port a Gateway from another cluster. The [SSL offloading
how-to][agcssl] shows the full flow with the `azure-alb-external` class. The
Gateway API resources themselves are taught in
[02.05](../02-networking/05-gateway-api.md).

### The app routing add-on and ingress-nginx's retirement

Upstream ingress-nginx has been retired. Its maintenance ended in March 2026.
The app routing add-on still ships NGINX resources, and Microsoft supports
critical security patches for them through November 2026. The [app routing
page][r-app] (updated 2026-10-27) names Gateway API as the stated long-term
standard.

That November date has passed as of 2026-12-21, the day the pages were
checked, and the page's last update is earlier than the date. Read the page
again before you rely on the NGINX resources. If you still run them, move the
routes to Gateway API one Gateway at a time, which is safer than a single
cut-over.

The app routing add-on also has a Gateway API variant. It deploys an Istio
control plane for Gateway API resources only, under the GatewayClass
`approuting-istio`. The [Gateway API variant page][r-appgw] (updated 2026-12-01)
says it cannot run at the same time as the Istio add-on. Pick one of the two
on a cluster.

New Automatic clusters from AKS 1.36 default to the Gateway API variant. The
[AKS Automatic overview][auto] lists it as the default there, where managed
NGINX was the default before.
If you run an Automatic cluster, you may not need to choose at all. Check the
GatewayClass on the cluster before you write a single route against it.

## Hands-on with the Bookstore

This lab checks the Terraform root that this chapter builds, in
[examples/aks/terraform](../examples/aks/terraform/README.md). It does not
deploy the Bookstore. The lab used no cluster, Pod, namespace or image. The
tests run against a mock azurerm provider, which never asks Azure, so the lab
needs no Azure account. The steps below are copied from the recorded
transcript of the lab script,
[examples/security-lab/labs/10-12.sh](../examples/security-lab/labs/10-12.sh).

### Lab header

Tier A, cluster none. The transcript header has a line that reads `Tier A: a
kind cluster of 0 nodes`. The harness writes that text for every lab, so it is
fixed text and does not describe this run. This lab used no cluster, Pod,
namespace or image.

The run was recorded on a GitHub-hosted runner: Ubuntu 26.04.1 LTS, 4 vCPU and
about 16 GiB of memory. The run is [attempt 1 of run 50839460325][actionsrun].
It is the second run of the script. The first run passed in full. The second
added step 2b and the elapsed-time line.

The tools and versions in the run:

- Terraform 1.17.3 (step 0).
- The azurerm provider 5.16.0, pinned in the lock file. The lock file holds
  hashes for linux_amd64, linux_arm64 and darwin_arm64. This was the latest
  azurerm release on 2026-12-21 ([v5.16.0][azrelease], published 2026-12-03).
- Trivy 0.76.1. The check bundle is fetched at run time and is not pinned.
- Step 0 checks both downloads against their published SHA-256 before anything
  runs.

Some things failed on the first local iterations on a Mac. Those runs are not
in the transcript. Four things came out of them:

- The azurerm 5 provider no longer accepts `parent_id` or
  `resource_group_name` on `azurerm_federated_identity_credential`. The [5.0
  upgrade guide][upg5] says so, but the provider's own [AKS Workload Identity
  guide][wigd] still shows `parent_id`. The upgrade guide names
  `user_assigned_identity_id` as the replacement.
- The mock's random `tenant_id` failed the provider's UUID check. The fix is a
  `mock_data` block for `azurerm_client_config` that sets a UUID. Part 3 shows
  the failure.
- A /26 node subnet did not trip the size check. A /27 did. Part 4 gives the
  usable counts.
- Trivy reported AZU-0041 as CRITICAL for a public API server by default, so
  the root defaults to a private cluster.

### Part 1: the root validates, from a lock file

Step 0 installs Terraform and Trivy at pinned releases and checks each
download against its published SHA-256. Steps 1 and 2 list the root's files
and initialise the provider from the lock file. `-lockfile=readonly` makes
init refuse a provider whose hash differs from the lock file.

<!-- gate: output -->

```
verified tf.zip sha256 c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
verified trivy.tgz sha256 c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
```

```bash
terraform version | head -1; trivy --version | head -1
```

<!-- gate: output -->

```
Terraform v1.17.3
Version: 0.76.1
```

```bash
(cd root && ls -1 *.tf tests/*.tftest.hcl && grep -E 'version|constraints' .terraform.lock.hcl)
```

<!-- gate: output -->

```
main.tf
outputs.tf
tests/aks.tftest.hcl
variables.tf
versions.tf
workload.tf
  version     = "5.16.0"
  constraints = "5.16.0"
```

```bash
(cd root && terraform init -backend=false -input=false -lockfile=readonly 2>&1 | tee "$work/init.log" | grep -E 'Installing|Installed|Terraform has been successfully')
```

<!-- gate: output -->

```
- Installing hashicorp/azurerm v5.16.0...
- Installed hashicorp/azurerm v5.16.0 (signed by HashiCorp)
Terraform has been successfully initialized!
```

```bash
(cd root && terraform fmt -check -recursive; echo "fmt exit=$?"; terraform validate)
```

<!-- gate: output -->

```
fmt exit=0
Success! The configuration is valid.


check ok: terraform validate passes on the root
```

Step 2b is deliberate. The lab runs init in a copy whose lock file records
hashes that do not match the provider. Init refuses it.

```bash
(cd badlock && terraform init -backend=false -input=false -lockfile=readonly 2>&1 | grep -E '^Error|checksums previously'; echo "init exit=${PIPESTATUS[0]}")
```

<!-- gate: output -->

```
Error: Failed to install provider
Error while installing hashicorp/azurerm v5.16.0: the current package for
checksums previously recorded in the dependency lock file; for more
init exit=1

check ok: init refuses a provider that does not match the lock file
```

### Part 2: nine plans against a mock provider

`terraform test` runs nine plans in memory against a mock azurerm provider.
Five of the plans are inputs the root must refuse. A validation block in the
root does the refusing, and each of those five runs passes when the refusal
happens. The other four plan valid inputs and must pass.

```bash
(cd root && terraform test 2>&1 | tee "$work/test.log")
```

<!-- gate: output -->

```
tests/aks.tftest.hcl... in progress
  run "secure_defaults"... pass
  run "nat_gateway_egress"... pass
  run "node_auto_provisioning_on"... pass
  run "refuse_legacy_node_image_channel"... pass
  run "refuse_a_pod_range_too_small"... pass
  run "refuse_a_node_subnet_too_small"... pass
  run "refuse_a_public_api_server_with_no_allow_list"... pass
  run "refuse_user_defined_routing_without_a_route_table"... pass
  run "public_api_server_with_an_allow_list"... pass
tests/aks.tftest.hcl... tearing down
tests/aks.tftest.hcl... pass

Success! 9 passed, 0 failed.

check ok: terraform test: 9 passed, 0 failed
```

Step 4 reads the assertions from the test file as a list. Each message says
what the root must keep true, and some say why.

```bash
(cd root && grep -E '^\s+error_message' tests/aks.tftest.hcl | sed 's/^ *error_message = //' | head -12)
```

<!-- gate: output -->

```
"local accounts must be disabled: the admin kubeconfig is a credential nobody audits"
"Azure RBAC for Kubernetes authorisation must be on"
"the OIDC issuer and Workload ID must both be on"
"the network plugin must be Azure CNI in overlay mode, never kubenet"
"the Cilium data plane must enforce network policy"
"the API server must be private by default"
"both upgrade channels must be set"
"the system pool must carry the CriticalAddonsOnly taint"
"the second pool must be a user pool"
"node auto-provisioning must be off unless asked for"
"the federated credential must trust exactly one ServiceAccount"
"a /16 pod range holds 256 node blocks of /24"
```

### Part 3: a planted regression, and what a mock cannot invent

Both steps in this part are deliberate. Step 5 copies the root and plants a
regression: local accounts go back on and the overlay is dropped. The diff
shows the two edits. The tests fail on two assertions, and the failure
messages name both.

```bash
diff -u root/main.tf planted/main.tf | grep -E '^[-+] '
```

<!-- gate: output -->

```
-  local_account_disabled            = true
+  local_account_disabled            = false
-    network_plugin_mode = "overlay"
+    network_plugin_mode = null
```

```bash
(cd planted && terraform test 2>&1 | tee "$work/planted.log" | grep -E '^  run |^Failure|^local accounts must|^the network plugin must|^tests/')
```

<!-- gate: output -->

```
tests/aks.tftest.hcl... in progress
  run "secure_defaults"... fail
local accounts must be disabled: the admin kubeconfig is a credential nobody
the network plugin must be Azure CNI in overlay mode, never kubenet
  run "nat_gateway_egress"... pass
  run "node_auto_provisioning_on"... pass
  run "refuse_legacy_node_image_channel"... pass
  run "refuse_a_pod_range_too_small"... pass
  run "refuse_a_node_subnet_too_small"... pass
  run "refuse_a_public_api_server_with_no_allow_list"... pass
  run "refuse_user_defined_routing_without_a_route_table"... pass
  run "public_api_server_with_an_allow_list"... pass
tests/aks.tftest.hcl... tearing down
tests/aks.tftest.hcl... fail
Failure! 8 passed, 1 failed.

check ok: the planted regression fails terraform test

check ok: the planted regression fails the overlay assertion too
```

Step 6 is also deliberate. It runs the same tests on a copy with no
`mock_data` block for the client config. The provider rejects the mock's
`tenant_id` as not a UUID, and the `secure_defaults` run fails there.

```bash
(cd nomock && grep -c mock_data tests/aks.tftest.hcl; terraform test 2>&1 | tee "$work/nomock.log" | grep -E '^  run "secure_defaults"|^Error: expected' | head -3)
```

<!-- gate: output -->

```
0
  run "secure_defaults"... fail
Error: expected "azure_active_directory_role_based_access_control.0.tenant_id" to be a valid UUID, got hooj35wp
Error: expected "azure_active_directory_role_based_access_control.0.tenant_id" to be an empty string: got hooj35wp

check ok: an unset mock value fails the provider's own UUID validation
```

A mock never asks Azure. It returns the values the test gives it, so a test
can only check values the test itself supplies. The `mock_data` block is where
those values come from. The UUID check belongs to the provider, not to this
chapter.

### Part 4: the address arithmetic

Steps 7 to 8b run the address arithmetic behind the overlay checks. They use
`terraform console` as a calculator, so no resource is planned. The recorded
output is shown once, in [the address arithmetic](#the-address-arithmetic)
under Networking, so it is not repeated here. The three steps are:

- Step 7 counts the nodes a pod CIDR holds when each node takes one /24. The
  last assertion in Part 2 says a /16 pod range holds 256 node blocks, and the
  /16 line of the step 7 output agrees.
- Step 8 counts the usable addresses in a node subnet, `pow(2, 32 - p) - 5`,
  and divides a /24's 251 by 31 for the legacy node-subnet model. The lab
  header noted that a /26 did not trip the size check and a /27 did. The
  counts show why: a /26 has 59 usable addresses, a /27 has 27, and the root's
  largest plan is 35 nodes (5 system, 20 user and 10 for upgrade headroom).
- Step 8b derives the DNS service address with `cidrhost` at index 10.

For the reserved addresses see the [Azure CNI Overlay concepts
page][overlay].

### Part 5: Trivy, a weak copy and the fixes

Trivy checks the root's configuration at the same severities as the repository
gate. Step 9 lists the findings the scanner reports for the root. Step 10 runs
the gate itself, at HIGH and CRITICAL, with exit 1 on a finding.

```bash
list_findings root
```

<!-- gate: output -->

```
AZU-0067 LOW Ensure AKS cluster has disk encryption set ID configured
```

```bash
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs '**/.terraform' root | grep terraform; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->

```
│ .       │ terraform │         0         │
│ main.tf │ terraform │         0         │
exit=0

check ok: trivy reports nothing at HIGH or CRITICAL on the root
```

The root is clean at HIGH and CRITICAL. One LOW finding is left, AZU-0067, for
a disk encryption set ID. The root does not set one and creates no disk
encryption set, so Trivy reports it. The gate runs at HIGH and CRITICAL, so
this LOW finding does not stop the build. It is a known gap, not a fix this
chapter makes.

Step 11 is deliberate. The lab builds a weak copy of the root. Its diff
removes the Cilium network policy and the Azure Monitor agent block, and it
flips one variable default from true to false. The copy ends up with a public
API server, no network policy and no Azure Monitor agent.

```bash
diff -u root/main.tf weak/main.tf | grep -E '^[-+] ' ; diff -u root/variables.tf weak/variables.tf | grep -E '^[-+] '
```

<!-- gate: output -->

```
-    network_policy      = "cilium"
-  oms_agent {
-    log_analytics_workspace_id      = azurerm_log_analytics_workspace.this.id
-    msi_auth_for_monitoring_enabled = true
-  }
-  default     = true
+  default     = false
```

`terraform validate` passes the weak copy, because it cannot judge a policy
choice. Trivy and the tests can. Trivy reports five findings on the copy, and
the test stops on a variable validation error:

```bash
(cd weak && terraform validate)
```

<!-- gate: output -->

```
Success! The configuration is valid.
```

```bash
list_findings weak
```

<!-- gate: output -->

```
AZU-0040 MEDIUM Ensure AKS logging to Azure Monitoring is Configured
AZU-0041 CRITICAL Ensure AKS has an API Server Authorized IP Ranges enabled
AZU-0043 HIGH Ensure AKS cluster has Network Policy configured
AZU-0065 MEDIUM Ensure AKS cluster has private cluster enabled
AZU-0067 LOW Ensure AKS cluster has disk encryption set ID configured
```

```bash
(cd weak && terraform test 2>&1 | grep -E '^  run "secure_defaults"|^Error: Invalid value|^A public API server|^private_cluster|^Failure')
```

<!-- gate: output -->

```
  run "secure_defaults"... fail
Error: Invalid value for variable
A public API server needs api_authorized_ip_ranges; otherwise set
private_cluster_enabled.
Failure! 0 passed, 1 failed, 8 skipped.

check ok: terraform validate accepts the weak copy

check ok: trivy fails the weak copy at HIGH or CRITICAL

check ok: terraform test fails the weak copy
```

- AZU-0040, MEDIUM: logging to Azure Monitor is not configured.
- AZU-0041, CRITICAL: the API server has no authorized IP ranges.
- AZU-0043, HIGH: no network policy is configured.
- AZU-0065, MEDIUM: the cluster is not private.
- AZU-0067, LOW: no disk encryption set ID is configured.

The fixes are the ones the root already has: Cilium network policy, the Azure
Monitor agent block, and a private API server by default. Step 3's run for a
public API server with no allow list is the test that refuses the copy's
exposure through a validation block.

### Cleanup

The script removes its temporary directory when it finishes. It creates
nothing else: no Azure resource, no cluster and no file in the repository.

Step 13 measures the footprint on the runner. The largest process peaked at
189 MiB under `terraform test` and at 194 MiB under Trivy. The provider cache
took 216M on disk. The memory pressure file reads total=1 on both its some and
full lines. The script ran in 26 seconds.

```bash
(cd root && peak terraform test)
```

<!-- gate: output -->

```
peak resident set of the largest process: 189 MiB
```

```bash
(cd root && peak trivy config --quiet --skip-dirs '**/.terraform' .)
```

<!-- gate: output -->

```
peak resident set of the largest process: 194 MiB
```

```bash
du -sh "$TF_PLUGIN_CACHE_DIR" | cut -f1
```

<!-- gate: output -->

```
216M
```

```bash
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
```

<!-- gate: output -->

```
some avg10=0.00 avg60=0.00 avg300=0.00 total=1
full avg10=0.00 avg60=0.00 avg300=0.00 total=1

elapsed: 26 seconds
checks failed: 0
```

## Cited, not run

The lab runs Terraform against a mock provider and never calls Azure. Some
claims in this chapter therefore rest on Microsoft's documentation alone: no
AKS behaviour here was run, and the output blocks show only the root, its
tests, Trivy and the address arithmetic. Each item below names its source and
says "Not run", so you can tell it apart from the captured output in the other
sections.

1. Creating the cluster with `terraform apply` on the root module. The lab
   stops at a mock plan. Source: [azurerm kubernetes_cluster][r-kc].
   Not run: it needs an Azure subscription.
2. Signing in with kubelogin and an Azure RBAC role assignment taking effect,
   which can take up to 5 minutes. Source: [Azure RBAC for Kubernetes][r-rbac]
   and [Entra ID authentication][r-entra]. Not run.
3. The Workload ID token exchange at pod start. Chapter 10.03 covers it, and
   the root sets the cluster-side fields. Source: [the provider's AKS Workload
   Identity guide][r-wi]. Not run.
4. The Azure CNI Overlay data path, NAT to the node IP, 250 pods per node and
   5,000 nodes per cluster. Source: [Azure CNI Overlay][r-overlay]. Not run.
5. Cilium on AKS, its enforcement and its minimum versions. Source:
   [Azure CNI Powered by Cilium][r-cilium]. Not run.
6. Egress through each outbound type, including NAT gateway. Source:
   [Outbound types in AKS][r-egress]. Not run.
7. Node auto-provisioning and AKS Automatic. Source: [Node auto-provisioning
   in AKS][r-nap] and [AKS Automatic][r-auto]. Not run.
8. Auto-upgrade channels, node OS upgrade channels and maintenance windows.
   Source: [Automatic upgrades][r-upg], [Node OS image upgrades][r-nodeos] and
   [Planned maintenance][r-maint]. Not run.
9. The Azure Policy add-on and Deployment Safeguards enforcing a deny. Source:
   [Azure Policy for Kubernetes][r-policy], [Use Azure Policy][r-usepolicy]
   and [Deployment Safeguards][r-safeguards]. Not run.
10. Application Gateway for Containers and app routing with Gateway API.
    Source: [Application Gateway for Containers][r-agc], [App routing][r-app]
    and [App routing with Gateway API][r-appgw]. Not run.
11. A real `terraform plan` against Azure. The mock never asks the Azure
    Resource Manager API, so a passing plan says nothing about what Azure
    would accept. Source: [Terraform test][r-tf]. Not run.

## How it works under the hood

The lab shows none of the Azure side. The notes below come from the
documentation, and they describe what happens when the same root is applied to
a real subscription.

When the azurerm provider applies the root, it calls the Azure Resource
Manager API to create the cluster. The AKS resource provider also creates a
second resource group, the node resource group, which holds the VMs, Virtual
Machine Scale Sets and storage of the cluster. By default each node pool uses
a Virtual Machine Scale Set to manage its VMs ([core concepts][core], updated
2026-10-20). Scaling a pool and upgrading its nodes therefore act on that
pool's scale set.

The network path depends on the plugin. With Azure CNI Overlay, only the nodes
take addresses from the subnet. Pods take addresses from a private pod CIDR,
and each node gets one /24 from that CIDR, fixed for the node. Pod traffic
is not encapsulated. It is not wrapped in a tunnel header on the way between
nodes. The NSG rules still see pod traffic, so the node CIDR to node CIDR rule
and the node CIDR to pod CIDR rule must both allow it. When a pod sends
traffic out of the cluster, AKS NATs that traffic to the node's IP address.

Kubenet works differently. It routes pod traffic with route tables and user
defined routes. It has a 400 node limit and needs a route table on the
subnet. That is one reason the migration in the production notes is
worth planning now.

The Terraform test step has two inputs. First, `terraform test` loads the real
azurerm provider schema. The argument names, types and validation blocks in
the root are the provider's own, so a mistyped argument fails here and not
at apply. Second, a mock provider fills in the values the real provider would
only learn from Azure. A mock returns generated strings for those values.
The provider checks `tenant_id` as a UUID, so the mock's random string fails
until a `mock_data` block for `azurerm_client_config` supplies a UUID. The
test file needs that block, and the lab shows the failure it prevents.

The mock does not change the plan logic. The test checks the planned values,
the variable validation blocks and the assertions in the test file. It cannot
check what the Azure API would do with those values. That gap is item 11 in the
list above.

## Production notes

### Size the node subnet and pod CIDR for upgrades

Size both for the peak node count plus the surge nodes an upgrade adds, not
for the steady state. The default node pool needs `upgrade_settings` with
`max_surge` set. Each surge node takes a node address from the subnet. Under
overlay it also takes a /24 from the pod CIDR. The root's
`upgrade_headroom_nodes` variable holds the number of extra nodes, 10 by
default, and the validations on `node_subnet_cidr` and `pod_cidr` check the
plan against the largest node count plus that headroom. Read their messages
before you change the counts.

A /24 node subnet has 251 usable addresses, because Azure reserves five in
each subnet. A /16 pod CIDR holds 256 /24 blocks, so it gives one block to
each of at most 256 nodes. The lab's steps 7 and 8 count these numbers.

### Keep the system pool at three nodes

A system pool needs at least two nodes, and three is the recommended count.
Each node needs at least 4 vCPU and 4 GB of memory, and the pool needs at
least 30 pods per node. A Standard_D4ds_v5 node has 4 vCPU and 16 GiB, so it
meets that floor. The root sets `only_critical_addons_enabled`, which adds the
`CriticalAddonsOnly=true:NoSchedule` taint, so application pods stay off the
system nodes. Source: [Use system node pools][r-sys].

### Dates to re-check

Several items in this chapter change on a fixed date. Check each one again
before you rely on it.

- 31 March 2028: kubenet retires. Move to Azure CNI Overlay before then.
- November 2026: Microsoft's security patch support for the NGINX resources
  of the app routing add-on ran through this month. That window has ended, so
  check the app routing page before you depend on NGINX. The Gateway API is
  the stated long-term path.
- 1 June 2027: Azure starts platform-initiated upgrades for clusters left on
  an unsupported Kubernetes version, after a 60-day grace period.
- 30 September 2028: Azure NPM is no longer supported on Linux. It was
  unsupported on Windows from 30 September 2026.

### Pin azurerm and commit the lock file

Pin the azurerm provider to an exact version. The latest release on the day
this section was checked is v5.16.0. Commit `.terraform.lock.hcl` next to the
root. The init step in the Quick Reference uses `-lockfile=readonly`, so a
provider whose hash has changed is refused, not silently replaced.

### Read the upgrade guide before a major version

The provider docs warn that preview APIs can be deprecated, so a preview
feature can disappear between releases. Read the upgrade guide before you move
to a new major version. Version 5.0 is a concrete example. It removed
`parent_id` from `azurerm_federated_identity_credential`, but the provider's
own AKS Workload Identity guide at v5.16.0 still shows `parent_id`. Copy from
the upgrade guide, not from the example. Source: [5.0 upgrade guide][r-up5].

### Keep state separate

Give each cluster its own state, and keep that state out of the repository.
Chapter [14.01][p1401] covers remote state for production use.

## Quick Reference

### Secure argument set

This fragment shows the argument set for the secure shape of the cluster. It
is not the whole resource: it leaves out the required blocks for the node
identity and the node pool sizes, which depend on your subscription. Replace
each `var.` with your own value.

```hcl
resource "azurerm_kubernetes_cluster" "this" {
  name                      = var.name
  location                  = var.location
  resource_group_name       = var.resource_group_name
  dns_prefix                = var.name
  sku_tier                  = "Standard"
  private_cluster_enabled   = true
  local_account_disabled    = true
  oidc_issuer_enabled       = true
  workload_identity_enabled = true
  azure_policy_enabled      = true
  automatic_upgrade_channel = "patch"
  node_os_upgrade_channel   = "NodeImage"

  azure_active_directory_role_based_access_control {
    azure_rbac_enabled     = true
    tenant_id              = var.tenant_id
    admin_group_object_ids = var.admin_group_object_ids
  }

  default_node_pool {
    name                         = "system"
    vm_size                      = var.system_vm_size
    vnet_subnet_id               = var.node_subnet_id
    auto_scaling_enabled         = true
    min_count                    = 3
    max_count                    = var.system_max_count
    only_critical_addons_enabled = true
    temporary_name_for_rotation  = "systemtmp"

    upgrade_settings {
      max_surge = var.max_surge
    }
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    pod_cidr            = var.pod_cidr
    service_cidr        = var.service_cidr
    dns_service_ip      = var.dns_service_ip
    outbound_type       = "loadBalancer" # or userAssignedNATGateway, userDefinedRouting
  }
}
```

### Commands

Run these from the directory that holds the root module, the one in
`full-guide/examples/aks/terraform`. They are the commands the lab runs, with
`.` where the lab names its copy of the root.

```bash
terraform init -backend=false -input=false -lockfile=readonly
terraform fmt -check -recursive
terraform validate
terraform test
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs '**/.terraform' .
```

The Trivy line exits 1 on any HIGH or CRITICAL finding. Run it in the same
pipeline as `terraform test`, and fail the build on a non-zero exit.

### Checklist

1. `local_account_disabled = true`, so Entra ID is the only sign-in path.
2. `azure_rbac_enabled = true` with the Entra tenant and admin groups set.
3. `private_cluster_enabled = true` on the API server.
4. Overlay with the Cilium data plane and Cilium network policy.
5. `sku_tier = "Standard"` and an automatic upgrade channel set.
6. `node_os_upgrade_channel` set, and a maintenance window for it.
7. `azure_policy_enabled = true`, with no second Gatekeeper install.
8. A system pool of three nodes with `only_critical_addons_enabled`.
9. The azurerm version pinned, and `.terraform.lock.hcl` committed.
10. `terraform test` and the Trivy HIGH and CRITICAL gate both green.

## Test your understanding

1. The cluster will run 300 nodes, and the pod CIDR is a /16 with 256
   blocks. Does it fit, and what do you change?

   **Answer.** It does not fit. Under overlay each node takes one /24, so a
   /16 gives at most 256 nodes, and 300 nodes need more blocks before the
   surge nodes are counted. Choose a larger pod CIDR at creation, such as a
   /15 with 512 blocks, and count the surge nodes too. Each node's /24 is fixed,
   so size the pod CIDR when you create the cluster.

2. Security: what does disabling local accounts leave open, and what do you do
   on a cluster that already exists?

   **Answer.** Local accounts are on by default, and `--admin` stays as a path
   that is not auditable, even with Entra ID integration. Disabling them
   removes that path. What remains is Entra ID sign-in, and members of the
   Entra admin group can still get non-admin credentials. So the admin group
   is the control to review. On an existing cluster, rotate the cluster
   certificates after you disable local accounts.

3. Security: why is Azure Kubernetes Service RBAC Writer not a read-only role
   for Secrets?

   **Answer.** The Reader role cannot see Secrets, but Writer can read them.
   Writer can also run Pods as any ServiceAccount in the namespace. So a
   Writer assignment gives Secret read access and the identities of the
   namespace's ServiceAccounts, not only the ability to change workloads.
   Grant it only where the namespace needs it.

4. What is the kubenet date, and what is the move?

   **Answer.** Kubenet retires on 31 March 2028. Move to Azure CNI Overlay
   before then. The Azure issue for the retirement recommends overlay with
   the Cilium data plane. Kubenet also has a 400 node limit and no Azure
   network policy, so the move is also a capacity and policy change.

5. Why not install your own Gatekeeper beside the add-on?

   **Answer.** The Azure Policy add-on extends Gatekeeper v3, and the
   Azure documentation says a Gatekeeper installed outside the add-on is not
   supported. Use the add-on's policy assignments and exclusions instead.

6. What does a passing mock test prove, and what does it not prove?

   **Answer.** It proves that the root's arguments match the real provider
   schema, that the variable validation and the test assertions hold for the
   planned values, and that the secure settings are in the plan. It does not
   prove that Azure accepts the plan, that an RBAC role assignment has
   propagated, that the network path works, or that a workload behaves as
   planned. The mock never calls the Azure API, so only a real plan and a real
   apply can show those.

## Further reading

- Microsoft Learn, AKS: [Azure CNI Overlay][r-overlay],
  [kubenet][r-kubenet], [Azure RBAC for Kubernetes][r-rbac],
  [Local accounts][r-local], [Supported Kubernetes versions][r-versions]
- azurerm provider: [kubernetes_cluster resource][r-kc],
  [kubernetes_cluster_node_pool resource][r-pool],
  [5.0 upgrade guide][r-up5],
  [AKS Workload Identity guide][r-wi]
- Terraform test and mock provider: [Terraform test][r-tf], the same page
  that chapter 10.07 cites for `mock_provider`
- Trivy Azure checks: [AZU-0041 API server authorized IP ranges][r-avd41],
  and its neighbours in the same series at [avd.aquasec.com][r-avd]
- In this guide: [10.03](03-cloud-identity.md) for Workload Identity,
  [10.07](07-iac-scanning-and-cloud-iam-guardrails.md) for IaC scanning, and
  [14.01][p1401] for state. The sibling chapter for GKE is 10.11
  <!-- link-later: 10.11 -->.

[p01]: 01-managed-kubernetes-model.md
[p02]: 02-provisioning-and-iac.md
[p03]: 03-cloud-identity.md
[p04]: 04-cloud-networking-and-load-balancing.md
[p06]: 06-node-autoscaling-cost-multicloud.md
[p07]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-3-terraform-test-with-a-mock-provider
[p05]: ../05-security/07-admission-control-and-policy-as-code.md
[p0205]: ../02-networking/05-gateway-api.md
[p0206]: ../02-networking/06-network-policies.md
[cni]: https://learn.microsoft.com/en-us/azure/aks/azure-cni-overlay
[policy]: https://learn.microsoft.com/en-us/azure/governance/policy/concepts/policy-for-kubernetes
[local]: https://learn.microsoft.com/en-us/azure/aks/local-accounts
[nap]: https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning
[overlay]: https://learn.microsoft.com/en-us/azure/aks/concepts-network-azure-cni-overlay
[azure-cni]: https://learn.microsoft.com/en-us/azure/aks/azure-cni-overlay
[cilium]: https://learn.microsoft.com/en-us/azure/aks/azure-cni-powered-by-cilium
[rbac]: https://learn.microsoft.com/en-us/azure/aks/manage-azure-rbac
[entra]: https://learn.microsoft.com/en-us/azure/aks/enable-authentication-microsoft-entra-id
[upg5]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/guides/5.0-upgrade-guide.html.markdown
[wigd]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/guides/aks_workload_identity.html.markdown
[pools]: https://learn.microsoft.com/en-us/azure/aks/use-system-pools
[vm]: https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/ddsv5-series
[c06]: 06-node-autoscaling-cost-multicloud.md
[nap-ga]: https://mc.merill.net/message/AZ498247
[auto]: https://learn.microsoft.com/en-us/azure/aks/intro-aks-automatic
[auto-ga]: https://mc.merill.net/message/AZ503235
[auto-up]: https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-cluster
[nodeos]: https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-node-os-image
[pm]: https://learn.microsoft.com/en-us/azure/aks/planned-maintenance
[versions]: https://learn.microsoft.com/en-us/azure/aks/supported-kubernetes-versions
[c1402]: ../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md
[r-kc]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/r/kubernetes_cluster.html.markdown
[r-pool]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/r/kubernetes_cluster_node_pool.html.markdown
[r-up5]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/guides/5.0-upgrade-guide.html.markdown
[r-wi]: https://github.com/hashicorp/terraform-provider-azurerm/blob/v5.16.0/website/docs/guides/aks_workload_identity.html.markdown
[r-rbac]: https://learn.microsoft.com/en-us/azure/aks/manage-azure-rbac
[r-entra]: https://learn.microsoft.com/en-us/azure/aks/enable-authentication-microsoft-entra-id
[r-local]: https://learn.microsoft.com/en-us/azure/aks/local-accounts
[r-overlay]: https://learn.microsoft.com/en-us/azure/aks/concepts-network-azure-cni-overlay
[r-kubenet]: https://learn.microsoft.com/en-us/azure/aks/configure-kubenet
[r-cilium]: https://learn.microsoft.com/en-us/azure/aks/azure-cni-powered-by-cilium
[r-egress]: https://learn.microsoft.com/en-us/azure/aks/egress-outboundtype
[r-nap]: https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning
[r-auto]: https://learn.microsoft.com/en-us/azure/aks/intro-aks-automatic
[r-upg]: https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-cluster
[r-nodeos]: https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-node-os-image
[r-maint]: https://learn.microsoft.com/en-us/azure/aks/planned-maintenance
[r-policy]: https://learn.microsoft.com/en-us/azure/governance/policy/concepts/policy-for-kubernetes
[r-usepolicy]: https://learn.microsoft.com/en-us/azure/aks/use-azure-policy
[r-safeguards]: https://learn.microsoft.com/en-us/azure/aks/deployment-safeguards
[r-agc]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/overview
[r-app]: https://learn.microsoft.com/en-us/azure/aks/app-routing
[r-appgw]: https://learn.microsoft.com/en-us/azure/aks/app-routing-gateway-api
[r-sys]: https://learn.microsoft.com/en-us/azure/aks/use-system-pools
[r-versions]: https://learn.microsoft.com/en-us/azure/aks/supported-kubernetes-versions
[r-tf]: https://developer.hashicorp.com/terraform/language/tests
[r-avd]: https://avd.aquasec.com/
[r-avd41]: https://avd.aquasec.com/misconfig/azu-0041
[kubenet]: https://learn.microsoft.com/en-us/azure/aks/configure-kubenet
[aks4859]: https://github.com/Azure/AKS/issues/4859
[egress]: https://learn.microsoft.com/en-us/azure/aks/egress-outboundtype
[gk0507]: ../05-security/07-admission-control-and-policy-as-code.md#gatekeeper-the-same-rule-in-rego-side-by-side
[baseline]: ../01-core-workloads/01-pods.md#baseline
[agcssl]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/how-to-ssl-offloading-gateway-api
[core]: https://learn.microsoft.com/en-us/azure/aks/core-aks-concepts
[actionsrun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50839460325
[azrelease]: https://github.com/hashicorp/terraform-provider-azurerm/releases/tag/v5.16.0
[p1401]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
