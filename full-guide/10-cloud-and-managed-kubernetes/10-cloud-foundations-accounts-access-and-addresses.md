# Cloud foundations under the cluster: accounts, access, addresses and private paths

> Four decisions are made before the first cluster exists: where the account
> boundaries sit, how access crosses them, which address ranges the cluster
> gets, and which paths stay private. Each one is hard to change later. This
> chapter makes them on paper and shows what a cheap emulator can and cannot
> check.

**Estimated time:** ~60 min read · ~10 min hands-on (the script ran in 69
seconds on a runner, plus the image pulls)

**Tier:** A, with no cluster and no cloud account. The lab needs a local
Docker engine, Python 3, curl, and network access to Docker Hub and GitHub. It
needs no cloud account. Run it only on a machine you own.

**Prerequisites:** [Part 10 ch.03][c10-03] (identity inside one account) ·
[Part 10 ch.04][c10-04] (cluster networking) · [Part 10 ch.07][c10-07] (the
SCP design and IAM evaluation order) · [Part 14 ch.17][c14-17] (the account
baseline) · [Part 02 ch.02][c02-02] (the address plan for Pods and Services)

**You'll know after this:**

- name the four decisions that are hard to undo, and what each one locks in
- place clusters, data, logs and the network hub in an organisation, and say
  what an SCP and an RCP each limit
- say what pins a target role's trust to one Pod Identity role, and what the
  trust does when a call does not match
- read an access-denied message that crosses accounts, and name where to look
  first
- work out how many Pods a node holds from the VPC CNI formula, and where a
  plan runs out of addresses at 10, 100 and 1000 nodes
- say which network can resolve a private cluster's name, and which cannot
- say what an emulator run proves about an access rule, and what it does not

<!-- tags: cloud, accounts, organizations, scp, rcp, pod-identity,
     cross-account, iam, ip-planning, private-endpoints, transit, emulator -->

## Why this exists

The earlier cluster chapters start from a running cluster and ask what runs in
it. A real cluster sits inside a larger structure: accounts, subscriptions or
projects, the roles that let a workload cross from one into another, the
address ranges every peering network must avoid, and the paths that reach the
API server and the data stores without the public internet.

Those choices come first and are expensive to change. Moving a cluster to a
new address range means rebuilding it. Moving a workload into a new account
means new roles, new trust and new copies of its data.

Ownership is split so each topic has one home. [Part 10 ch.03][c10-03] covers
identity inside one account. [Part 10 ch.04][c10-04] covers cluster
networking. [Part 14 ch.08][c14-08] covers endpoints and egress. The account
baseline is per account, as its [README][baseline-readme] says. This chapter
sits above one account and below the cluster. It covers how accounts relate,
how access crosses between them, and which addresses and private paths the
cluster is given. [Part 14 ch.17][c14-17] defers the multi-account layer, and
this is where it is taken up.

The worked example is AWS, because the lab runs there. Azure and Google Cloud
appear where their model differs, and their claims come from their own
documentation.

## Mental model

This chapter has no cloud account behind it. Its claims come from three
sources, and the text names the one each claim rests on:

- the providers' documentation, linked at each claim
- one emulator, moto, run locally in the security lab
- arithmetic, worked out in the text so you can check it

Four decisions come before the first cluster. Each is cheap now and costly
later.

1. **Account boundaries.** Which accounts, subscriptions or projects hold
   which workloads and data. A boundary limits the blast radius of a
   compromise, and policy inherited down the hierarchy decides what applies by
   default. [Landing zones](#landing-zones-accounts-projects-and-subscriptions)
   takes this one.
2. **How access crosses them.** Which role in which account a workload may
   assume, and what the target role trusts. Every cross-account path is a
   decision someone must be able to read later.
   [Cross-account access](#cross-account-access-for-clusters) builds the path,
   and [AccessDenied triage](#accessdenied-triage-across-accounts) reads what
   it says when it fails.
3. **Address ranges.** The Pod, Service and node ranges. They must leave room
   for growth and must not overlap any network that peers with the cluster.
   [Address plans](#address-plans-for-three-cluster-sizes) does the sums.
4. **Which paths stay private.** Whether the API server, the registry and the
   data stores are reached over private addresses, and which network can
   resolve their names. [Private paths](#private-paths-and-multi-vpc-design)
   gives the decision table.

The habit that goes with them is to know what an emulator proves. An emulator
runs the API calls. It does not necessarily run the provider's full policy
evaluation, so a passing run shows the calls work, not that the access rule is
right. The [moto IAM page][moto-iam] says its authentication is opt-in and
"very basic", and that by default moto "will never perform any authentication
at all".

## Threats and controls

These threats belong to the foundations, not to one workload. Each row names
the control and where the detail lives.

| Threat | Control | Goes deeper |
|---|---|---|
| A target role trusts a whole account | Pin `aws:PrincipalARN` to the Pod Identity role and the session tags | [Cross-account access](#eks-pod-identity-target-roles) |
| A changed association keeps old credentials | Recreate the Pods; plan for the 59-minute cache | [Cache](#cache-and-first-hop) |
| A cross-account access entry over-grants | Only `STANDARD` crosses accounts; scope its access policy | [Access entries](#eks-access-entries-for-a-principal-in-another-account) |
| An SCP is read as covering resources or as granting | SCPs limit principals, RCPs limit resources, neither grants | [AWS landing zone](#aws-organizations-ous-scps-and-rcps), [10.07][c10-07] |
| A denial is read from the wrong side | Read the policy type in the message, then both accounts | [Triage](#accessdenied-triage-across-accounts) |
| Pod ranges run out or overlap a peer | Compute the per-node block and plan from the peak | [Address plans](#address-plans-for-three-cluster-sizes), [02.02][c02-02] |
| A private cluster's name resolves nowhere, or publicly | Link the private zone to each network that resolves it | [Private paths](#private-cluster-endpoints-and-the-dns-they-need), [10.04][c10-04] |
| Transit attachments reach each other | Give each attachment group its own route table | [Decision table](#one-decision-table), [14.08][c14-08] |
| An emulator run is taken as proof | Say what it skips; prove the rule in a real account | [Hands-on](#part-2-the-pod-identity-chain-and-the-calls-aws-would-deny) |

The SCP row needs one clarification. An SCP never grants access, and it does
not affect the management account. Resource limits belong in resource control
policies, which apply to member accounts and not to the management account
either ([SCP page][scp-docs], [RCP page][rcp]).

The emulator row needs more. In the lab, moto accepted a chained call that
asked for a 12-hour session and returned credentials, although AWS fails that
call. It also returned credentials for an external ID that no trust policy
allows. Treat those results as gaps in the emulator, not as access rules.

The cluster chapters that follow assume the account and address decisions made
here: [10.09](09-terraform-modules-and-node-images.md),
[10.11](11-gke-for-eks-engineers.md) and [10.12](12-aks-for-eks-engineers.md).
The habit that keeps rows like these current is in [Part 05 ch.09][c05-09].

## Diagrams

### Diagram A: where clusters sit in an organisation

The tree is the lab's organisation. The management account is the root. Its
OUs hold the security accounts, the shared network and the workloads, and the
workloads split into Prod and NonProd.

```mermaid
flowchart TD
  root["Management account (organization root)"]
  root --> sec["OU: Security"]
  root --> infra["OU: Infrastructure"]
  root --> wl["OU: Workloads"]
  sec --> la["log-archive"]
  infra --> sn["shared-network"]
  wl --> prod["OU: Prod"]
  wl --> np["OU: NonProd"]
  prod --> peks["prod-eks"]
  prod --> pdata["prod-data"]
  np --> deks["dev-eks"]
```

The shape is the lab's, not a rule for every company. Control Tower creates
the Security OU. The workload split is a choice. The clusters and their data
sit in the workload accounts, logs go to log-archive, and the network is owned
by shared-network.

### Diagram B: the Pod Identity chain across two accounts

The chain is the one the lab runs. The workload is the catalog pod in the
bookstore namespace, under the catalog ServiceAccount. The Pod Identity role
is in the cluster account, and the target role is in the data account. This
is a different diagram from [10.07's Diagram B][diagram-b-07], which draws the
order AWS evaluates policy in.

```mermaid
sequenceDiagram
  participant Pod as catalog pod
  participant Agent as Pod Identity agent
  participant PIR as Pod Identity role (cluster account)
  participant TR as Target role (data account)
  Pod->>Agent: request credentials for ServiceAccount catalog
  Agent->>PIR: AssumeRole and TagSession with session tags
  Note over Agent,PIR: session tags: cluster, namespace,<br/>ServiceAccount
  PIR-->>Agent: session credentials (cluster account)
  Agent->>TR: AssumeRole, chained, tags carried, one hour
  Note over TR: trust pins the tags and names PIR
  TR-->>Agent: session credentials (data account)
  Agent-->>Pod: credentials, cached for 59 minutes
```

Read the diagram as two trust checks. The first is the association, which
binds the Pod Identity role to the bookstore namespace and the catalog
ServiceAccount. The second is the target role's trust, which accepts the call
only when the tags match the cluster, the namespace and the ServiceAccount,
and the caller is the Pod Identity role. A change to the association reaches a
Pod only after the 59-minute cache expires or the Pod is recreated.

The chained call asks for one hour, the most a chain allows. A longer request
would fail. The session tags follow the chain, so the data account can read
them in its own trust policy and logs.

## Landing zones: accounts, projects and subscriptions

This chapter covers accounts, access, addresses and private paths. This
section covers the account layer that holds all of them. Each cloud has a
container for one workload's resources: an AWS account, a GCP project or
an Azure subscription. Above the containers sits a grouping layer: an AWS
organisational unit (OU), a GCP folder or an Azure management group.

The containers are the blast-radius boundary. A stolen key or a bad
Terraform apply stays inside the container it touches. Billing and IAM roles
are also set per container, so the layout decides who can change what, and
how far a mistake reaches. The AWS guidance on account structure says the
same about cost: costs are incurred at the account level, so activity and cost
can be tied to each account ([account structure][ct-structure]).

The grouping layer is where the rules live. A preventive rule on a group
reaches every container in it, including containers created later, so
nobody has to add the rule to each new account by hand. Each cloud states
the rule differently. The sections below take them in turn, and the last
one lists the tools that build the layout.

### AWS: Organizations, OUs, SCPs and RCPs

An AWS organisation holds accounts under one management account. It must
have all features enabled, because service control policies (SCPs) and
resource control policies (RCPs) are available only then. Step 2 of the
lab creates it with the `ALL` feature set and turns on both policy types.

The two policy types cap what accounts can do, from different sides:

- An SCP caps the IAM users and roles of member accounts. It applies to
  the root user of each member account too.
- An RCP caps the resources of member accounts. It also applies to access
  from principals outside the organisation. The [RCP page][rcp] gives the
  case: a bucket in account A with a bucket policy that lets a user in
  account B read it. An RCP on account A limits that read.

Neither policy grants anything. Both only remove permissions. The access a
principal gets is the overlap of the SCP, the RCP, the identity-based
policy and the resource-based policy. The order AWS checks them in is in
[10.07, IAM evaluation order][iam-order], and [10.07's Diagram
B][diagram-b-07] draws it. The rules for writing an SCP are in [10.07, SCP
design][scp-design], including the `FullAWSAccess` default that you must not
remove without a replacement. This section does not repeat them. It adds the
RCP half.

Both policy types leave some things alone:

- Neither one affects the management account. A rule cannot restrict it,
  so keep it free of workloads and keep its own access tight.
- Neither one affects service-linked roles. These are roles that AWS
  services use to act for you. An SCP or an RCP cannot narrow them.
- An RCP covers only a fixed list of services. The [RCP page][rcp] has the
  list. It includes AWS STS, Amazon S3, AWS KMS, Amazon SQS, AWS Secrets
  Manager, Amazon ECR and Amazon DynamoDB. A service missing from the list
  is not restricted by an RCP, so check the list before you rely on one.

AWS strongly recommends not attaching an RCP at the root of the organisation
before it is tested. Start on one test account, move it up to an OU and widen
it, and watch CloudTrail for `AccessDenied` errors during each move. The SCP
page gives the same advice for SCPs.

The lab's tree has five OUs and five member accounts, with the management
account at the root ([Diagram A][diagram-a] and step 4 of the lab):

- The management account. It holds billing and the organisation itself.
  Nothing runs there.
- `Security`, with the `log-archive` account. The design goal is that a
  credential taken from a workload account cannot erase the logs, because
  it has no rights in the archive.
- `Infrastructure`, with the `shared-network` account. In a real
  organisation it would own the transit hub, the shared DNS zones and the
  egress path, so routes change in one place and the workload accounts attach
  to the hub. The lab creates the account and puts nothing in it.
- `Workloads`, split into `Prod` and `NonProd`. `Prod` holds `prod-eks` for
  the cluster and `prod-data` for the data it reads. `NonProd` holds
  `dev-eks`. A rule on `Workloads` reaches all three accounts. A rule on
  `Prod` reaches the two production accounts only.

The split does three jobs. Blast radius: a compromised `dev-eks` credential
has no rights in `prod-data`, because access between accounts needs a role
that the target trusts. Cost: each account carries its own bill, so
non-production spend is separate from production. Rules: an SCP that confines
Workloads to two Regions, and an RCP that keeps S3 inside the organisation,
are each attached once to an OU and reach every account under it. Steps 2 to 5
of the lab build this tree and attach those two policies. Their output is in
[Part 1 of the hands-on lab](#part-1-the-organisation-tree) and is not
repeated here.

A team with one product in one region may need only `Prod` and `NonProd`.
A team with regulated data may add an OU for it. Each OU should answer one
question: which rules should reach every account in this group?

### GCP: organisation, folders, projects and organisation policies

Google Cloud has three levels: the organisation, optional folders and
projects. Every resource except the organisation has exactly one parent.
The [resource hierarchy page][gcp-hier] says the attachment points for
organisation policies "flow down the hierarchy." The [hierarchy evaluation
page][gcp-eval] adds three rules that matter in practice:

- A policy set on a resource is inherited by its descendants that have no
  policy of their own for the constraint.
- A resource with its own policy set supersedes the policy its parents set.
  A folder rule is a default, not a fixed ceiling.
- Setting `inheritFromParent` to `true` on the child merges the parent's
  policy into the child's. Without it, the child's policy replaces the
  parent's.

For list constraints the evaluation page says that deny values "always take
precedence during policy reconciliation", which is the merge. Merging happens
only when the child policy sets `inheritFromParent: true`. Otherwise the
child's policy replaces the parent's, and a child allow overrides a folder
deny. Managed constraints are not merged at all. To make a folder deny stick,
set the constraint at the organisation or the folder, and audit the child
policies that omit `inheritFromParent`. Read the effective policy before you
grant an exception lower down.

The layout follows the AWS tree: production projects in a production
folder, non-production projects in a non-production folder. Shared
networking goes in a project of its own, attached to the workload projects
with [Shared VPC][shared-vpc], so one team owns the subnets, routes and
firewall rules.

The enterprise foundations blueprint is published as the
[terraform-example-foundation][gcp-blueprint] repository, and the
[security foundations page][gcp-security] links to it. The repository's
README gives the order of the stages. Read it before you apply the code to
an organisation.

### Azure: management groups, subscriptions and Policy

Azure has management groups above subscriptions. A new subscription lands
under the tenant root group by default and is moved to the group that fits it.
Azure Policy assigned to a group reaches every subscription below it, and the
[management groups page][azure-mg] describes the groups as the way to
"aggregate policy and initiative assignments via Azure Policy." The [landing
zone page][azure-lz] says each subscription inherits the policies applied to
the hierarchy above it. Role assignments can be made at group scope too, which
is why the advice below keeps them off the groups that hold workloads.

The Cloud Adoption Framework splits the design in two. A platform landing
zone holds the shared foundation: the management group hierarchy and the
central resources, such as networking, identity, monitoring and security.
A workload landing zone holds one workload's subscriptions. The [Azure
landing zone page][azure-lz] says "most organizations should have only one
platform landing zone per Microsoft Entra tenant." Plan for one platform
and many workload landing zones, not one platform per team.

The management groups page shows the reference hierarchy. It sits under an
intermediate root group that the organisation prefixes, directly below the
tenant root:

- `Platform`, with `Management`, `Connectivity`, `Identity` and `Security`
  below it. `Connectivity` holds the networking resources, such as the
  hubs, the firewall and the private DNS zones.
- `Landing zones`, with `Online`, `Corp` and `Local` below it. `Corp` is for
  workloads that need connectivity to the corporate network through the
  hub. `Online` is for workloads that need direct internet access or no
  virtual network. `Local` is for Azure Local clusters.
- `Sandboxes`, for testing and exploration, isolated from the corporate and
  online groups.
- `Decommissioned`, for cancelled landing zones. Azure deletes what is
  moved there after 30 to 60 days.

The page recommends a flat tree, "ideally with no more than three to four
levels." A tree can go six levels deep, not counting the tenant root or the
subscription level, but the page gives overhead and complexity as the reason
to stay flat. Two more points change how clusters are laid out. Do not
create management groups for production, testing and development. Separate
those environments into subscriptions inside one group instead. And do not
give workload teams RBAC at a management group. Grant them rights on their own
subscription or resource group. The page allows platform teams group-level
RBAC, provided privileged identity management controls it.

### Where clusters sit

The default is one cluster per environment, each in its own container. The
table maps the same roles onto the three layouts above. Each cell names the
container that holds the role. The AWS column is the lab's tree. The GCP and
Azure cells are this chapter's mapping of the two layouts, not names a
provider requires.

| Role | AWS | GCP | Azure |
|---|---|---|---|
| Management | root account | org admin | tenant root |
| Log archive | Security OU | Security folder | Management sub |
| Network hub | Infrastructure OU | Networking folder | Connectivity sub |
| Prod cluster | Prod OU | prod folder | Corp, prod sub |
| Prod data | Prod OU | prod folder | Corp, data sub |
| Non-prod cluster | NonProd OU | nonprod folder | Corp, dev sub |
| Shared services | Infrastructure OU | shared folder | Platform sub |

The table is a pattern, not a rule for every organisation:

- Keep workloads out of the management account, the org admin project and
  the tenant root.
- The network hub is one container that owns the routes, DNS and egress.
  Workload containers attach to it.
- Put the data in its own container when a team other than the platform
  team owns it, or when more than one cluster reads it. The cluster's role
  then reaches the data through a cross-account role.
  [Cross-account access](#cross-account-access-for-clusters) covers that
  path.
- Shared services, such as a registry or CI runners, sit in their own
  container. Putting them in production would make production depend on a
  tool that the non-production teams also change.

Keep one cluster per environment until a reason appears that the container
split cannot answer. Typical reasons are a data set that must stay in one
jurisdiction, a customer whose on-call must be separate, or a workload that
needs its own quotas. A second cluster in a second container adds an
account or project to patch, monitor and baseline, so each one must earn
its place.

Chapter [14.17][c14-17] covers the account baseline, and the baseline is
applied once per account, not once per cluster, as the
[baseline README][baseline-readme] says. Every container in the tree needs its
own run of the baseline. A second cluster in an account that already has one
adds no baseline run. Chapter 14.17 defers the multi-account layer. This
section covers the layer above its account baseline.

### Landing zone tooling, cited

The tools below build most of the layout above. None of them ran in this
chapter's lab, which used a local stand-in for AWS. They are cited so that
you know they exist and where to read more.

- AWS Control Tower is AWS's managed landing zone. It sets up a Security OU
  with a Log Archive account and an Audit account, and offers to create one
  more OU, which the guidance's example calls the Sandbox OU. You provision
  every other OU and member account yourself. The [account structure
  guidance][ct-structure] describes the layout, and gives the test for a new
  OU: whether a set of controls should apply to that group of accounts.
- AWS Control Tower Account Factory is a console feature. The guidance says
  it "functions as a UI for an AWS Service Catalog product and provisions
  custom accounts by using CloudFormation."
- Account Factory for Terraform (AFT) is a Terraform module that provisions
  accounts as code. The [AFT getting-started page][aft] recommends a
  separate OU for the AFT management account. Keep that account out of the
  workload OUs.
- The GCP [terraform-example-foundation][gcp-blueprint] repository is the
  reference Terraform for the enterprise foundations blueprint. Read its
  README for the stages.
- Azure landing zone accelerators come in two forms. The [implementation
  options page][azure-impl] describes an infrastructure-as-code accelerator
  that uses Bicep or Terraform, built on Azure Verified Modules, and a
  portal accelerator for teams without infrastructure-as-code experience.
  The page recommends the infrastructure-as-code route.

The tools differ in who owns the code. Control Tower and Account Factory
run as a managed service. AFT runs as Terraform, and you keep the state
file. The GCP and Azure accelerators produce code that your team owns.
Choose the tool that matches the team that will run it.


## Cross-account access for clusters

A cluster often has to reach a bucket, a queue or a key in another account.
Two decisions make that work. The first is who may call the cluster API from
outside its account: access entries decide that. The second is how a Pod gets
credentials for a role in another account: Pod Identity or IRSA decides that.
Each needs two sides to agree. The account that owns the role writes a trust
naming the caller, and the account that uses the role writes the permission
to assume it.

Name exact principals in each grant. A trust that names a whole account is
a wider grant than most teams mean to make.

### EKS access entries for a principal in another account

An access entry lets an IAM principal call the cluster API. Its type decides
where that principal may live:

- `STANDARD` accepts a principal from the cluster's account or from another
  account.
- Every other type, among them `EC2`, `EC2_LINUX`, `EC2_WINDOWS`,
  `FARGATE_LINUX` and `HYBRID_LINUX`, accepts only a principal in the
  cluster's own account.

The type cannot be changed after the entry is created, and neither can the
principal. To change either one, delete the entry and create a new one. Access
entries do not support service-linked roles.

Retire an entry together with its principal. A role recreated with the same
ARN gets a new role ID, and an entry made for the old role does not work for
the new one. When you retire a role, delete its access entry in the same
change. When you need the name again, create a new entry for the new role.

Give each entry an access policy scoped to one namespace, or bind its
Kubernetes group to a Role in one namespace, rather than granting the whole
cluster. The page sets out the types and their rules:
[creating access entries][aws-access-entries].

### EKS Pod Identity target roles

A Pod Identity association can name two roles. The Pod Identity role must be
in the cluster's account, because the association passes it with PassRole.
The target role is the role the workload uses, and it can sit in any account.

The agent assumes the Pod Identity role first, then chains into the target
role. The target role's trust decides whether the second hop succeeds.

The lab builds both roles across two accounts and plays the chain, in
[Part 2 of the hands-on lab][lab-part-2], steps 8 to 13. This section
explains what each step relies on.

The transcript masks the account IDs that moto generates and shows the
cluster account as `PROD-EKS` and the data account as `PROD-DATA`. In the JSON
below those names stand where the 12-digit IDs of your own accounts go.

#### The target role's trust

The target role lives in the data account. Its trust does the work. This is
the document the lab saves as `target-trust.json`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "AWS": "arn:aws:iam::PROD-EKS:root" },
      "Action": ["sts:AssumeRole", "sts:TagSession"],
      "Condition": {
        "StringEquals": {
          "aws:RequestTag/eks-cluster-arn": "arn:aws:eks:us-east-1:PROD-EKS:cluster/prod-eks",
          "aws:RequestTag/kubernetes-namespace": "bookstore",
          "aws:RequestTag/kubernetes-service-account": "catalog"
        },
        "ArnEquals": {
          "aws:PrincipalARN": "arn:aws:iam::PROD-EKS:role/bookstore-catalog-pod-identity"
        }
      }
    }
  ]
}
```

The principal names the cluster account, but `:root` is only the outer gate.
`ArnEquals` pins the caller to the one Pod Identity role by ARN, so another
role in that account fails. Without that condition, any principal in the
cluster account that holds `sts:AssumeRole` on the target could try the call.
The `StringEquals` keys pin the cluster, the namespace and the ServiceAccount
through the session tags the agent sends. The role also needs
`sts:TagSession`, because the tags ride on the session. The
[target role page][aws-pod-target] gives the same keys and the same two
actions.

The Pod Identity role in the cluster account has its own, smaller trust. It
names the service principal `pods.eks.amazonaws.com` with `sts:AssumeRole` and
`sts:TagSession`, and both actions are required. The association, not that
trust, binds the role to a namespace and a ServiceAccount. The trust can
narrow the role further with conditions on `aws:RequestTag` keys
([Pod Identity role trust][aws-pod-role]). Its permission policy lets it
assume the target role and pass the tags on, and nothing wider. Both
documents are in step 8 of the lab.

#### Session tags and the chain

Pod Identity can send six session tags: `eks-cluster-arn`,
`eks-cluster-name`, `kubernetes-namespace`, `kubernetes-service-account`,
`kubernetes-pod-name` and `kubernetes-pod-uid`. They are on by default, and
all six are transitive, so they reach the second hop and the data account
can read them in its own trust and logs. A permission policy reads one as
`${aws:PrincipalTag/KEY}`. A tag set by the assume request wins over a tag
on the role when the two conflict. The tags can be turned off, for example
when they make the request too large. The page lists them:
[Pod Identity session tags][aws-pod-abac].

The lab plays the agent with the AWS CLI and sends four of the six, the ones
the trust above pins plus the cluster name. Step 9 runs the two hops and
prints the identity after the chain, which is the target role in the data
account.

#### Calls the trust should refuse

Steps 10 and 11 of the lab are labelled DELIBERATE. Step 10 sends the wrong
namespace tag, `payments` where the trust pins `bookstore`. Step 11 skips the
Pod Identity role and calls from the cluster account's admin session with no
tags. That fails the `aws:PrincipalARN` condition and the three tag
conditions together. In AWS the trust is the control that stops both calls.
The lab runs them against moto, and moto accepts both. The [moto IAM
page][moto-iam] says authentication is opt-in and "very basic", and that by
default moto "will never perform any authentication at all". The emulator
shows the chain, not the refusal. Test the trust against a real account
before you rely on it.

#### The session length

A chained session lasts at most one hour. Step 12 asks for 12 hours on the
second hop. AWS refuses that, and moto grants it. AWS documents that a chained
`DurationSeconds` above one hour fails ([role chaining][aws-chain]). Request
one hour or less on any chained hop.

#### The external ID with session tags off

With session tags disabled, the agent sets `sts:ExternalId` to
`region/account/cluster-name/namespace/service-account-name`, and the trust
must still allow `sts:TagSession`. Step 13 builds a target role that pins that
external ID, then calls it with a wrong value. moto accepts the wrong value.
In AWS the trust must pin the exact external ID the agent sends. A session
policy is the other option in this variant. It can be set only when session
tags are disabled, and it applies to the target role
([target role setup][aws-pod-target]).

#### Cache and first hop

The agent caches credentials for 59 minutes when the association has a target
role, and for 6 hours when it has only the Pod Identity role. Changing an
association does not reset the cache. Recreate the Pods after a change, or the
old credentials keep working until the cache expires.

### IRSA into another account

IRSA gives a ServiceAccount a role through an OIDC provider and an annotation.
The basics, and the web-identity denial when the trust does not match, are in
[the cloud identity chapter][c10-03]. This section covers only the
cross-account case. The EKS guide gives two ways to do it:
[cross-account access][aws-xacct].

Option 1 registers the cluster's OIDC issuer in account B. The ServiceAccount's
annotation names the role in account B, and the workload needs no second
profile. This is the one complete ServiceAccount manifest in the chapter:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: bookstore
  labels:
    app: catalog
    app.kubernetes.io/part-of: bookstore
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/bookstore-catalog-s3
automountServiceAccountToken: false
```

Replace the account ID in the annotation with account B's. The role's trust in
account B must name account A's OIDC issuer and the ServiceAccount's subject.
The chapter on IRSA keeps the field false on its ServiceAccount, and this one
does the same.

Option 2 keeps the provider in account A and chains a second AssumeRole. The
workload assumes a role in account A through IRSA, then assumes the role in
account B. Two rules keep it narrow:

- Account B's role trusts account A's specific role ARN, not the account root
  `:root` on its own.
- Account A's role has `sts:AssumeRole` on account B's role, and nothing wider.

The app uses two CLI profiles, one per hop. The second hop is a chained call,
so the one-hour cap applies.

Pick option 1 when account B can own the provider for account A's cluster,
because it has one hop and no second profile. Pick option 2 when account A
must keep the provider, or when account B cannot register it. Option 2 costs
one more trust to review and a one-hour session.

### The same job on GCP and Azure

On each cloud, a workload in one account or project uses an identity that
another party owns, and the owner decides who may.

| Job | AWS | GCP | Azure |
|---|---|---|---|
| Act as an identity in another account | Chained AssumeRole from the Pod Identity role | Impersonate the target service account; `roles/iam.serviceAccountTokenCreator` holds the permission | User-assigned managed identity, used from another subscription |
| Attach the identity to a resource elsewhere | The association names the Pod Identity role, in the cluster's account | Constraint `iam.disableCrossProjectServiceAccountUsage` controls it | Identity and managed resources can be in different subscriptions |
| Grant access on the target | The target role's trust and permissions | An IAM role on the target resource or project | A role assignment at the target scope |

On Google Cloud, impersonating a service account needs the
`iam.serviceAccounts.getAccessToken` permission, and the
[impersonation page][gcp-impersonate] names the Service Account Token Creator
role as one that holds it. The constraint
`iam.disableCrossProjectServiceAccountUsage` governs attaching a service
account to a resource in another project. The [restrict service accounts
page][gcp-restrict] says that allowing cross-project use makes IAM add a
project lien, which stops the project being deleted. The [constraint
reference][gcp-constraints] lists the constraint among those with a
Google-managed default that restricts operations, so the restriction is on
until you change it.

On Azure, the page this chapter read is the Azure Automation page on
user-assigned managed identities. Its prerequisites say the identity and the
target resources the runbook manages with it can be in different
subscriptions. Access is not implied by where the identity lives. It takes a
role assignment on the target resource, and the page advises least privilege
([user-assigned identity][azure-uami]). The page is about Automation, so the
table's Azure cells describe that case and not every Azure service. Community
answers on attaching an identity across a tenant are not cited, because the
official page does not say that.

The lab's steps 8 to 13 show the AWS side with moto. Step 9 runs the chain.
Steps 10, 11 and 13 are calls the trust should refuse, and moto accepts them.
Step 12 asks for a 12-hour chained session, which AWS refuses and moto grants.

## AccessDenied triage across accounts

Every AWS request is checked in the same order. The
[IAM evaluation order][iam-order] section and [10.07's Diagram B][diagram-b-07]
set that order out. This section does not repeat it. Read those first. What
changes across accounts is who holds each policy.

When a principal in one account calls a resource in another, two sides
must both allow the call. The caller's identity policy has to allow the
action. The target side has to allow it too: the role's trust policy for
`sts:AssumeRole`, or the resource policy on a bucket, key or queue.

Service control policies (SCPs) and resource control policies (RCPs) sit
above both sides, and they belong to different owners. An SCP is attached
in the organisation and limits the identities of member accounts. An RCP
is attached in the organisation too, but it limits the resources of member
accounts. The RCP applies to the resource owner's account even when the
caller is outside the organisation. RCPs never grant access, and they do
not apply to the management account or to service-linked roles
([RCP effects on permissions][rcp]).

### What the message says now

The forms below come from [Troubleshoot access denied error
messages][troubleshoot], read on 2026-12-21. Most messages have two lines: the
principal and the action, then a clause that says which kind of policy denied.

```text
User: <principal ARN> is not authorized to perform: <action>
<clause>
```

The clause takes one of two shapes. An explicit deny names the policy type,
and an implicit deny says no policy of that type allows the action:

```text
with an explicit deny in a service control policy: <policy ARN>
with an explicit deny in a service control policy
because no service control policy allows the <action> action
with an explicit deny in a resource control policy
because no role trust policy allows the sts:AssumeRole action
with an explicit deny in the role trust policy
```

The same two shapes appear for a VPC endpoint policy, a permissions
boundary, a session policy, a resource-based policy and an identity-based
policy. The page gives an example for each. For a resource-based policy the
clause reads `with an explicit deny in a resource-based policy`, and for an
identity-based policy it reads `with an explicit deny in an identity-based
policy`.

Four rules from the page change how you read a message:

- If several policy types deny the request, the message names only one of
  them. A message that names an SCP can hide a second deny on an RCP or a
  boundary.
- If the message names a policy type and gives no ARN, search every policy
  of that type for a `Deny` on the action.
- Some services do not use this format. Their messages can say something
  else, so do not expect the clause to be there.
- An implicit trust denial names the action, `sts:AssumeRole`. It does not
  name the condition key that failed. The page says to review each condition
  carefully, and a failed tag condition shows up only as the missing allow.

### Five worked denials

Each denial below is a reading of the docs and the lab steps. None was run
against AWS, so none of the messages is a capture. They are the page's forms
with placeholders filled in. The lab makes the calls behind denials 1, 3 and
5 on purpose, and moto accepted them all, because the [moto IAM page][moto-iam]
says authorisation is opt-in and "very basic" and says nothing about trust
policies. Denials 1, 2, 4 and 5 cross an account boundary. Denial 3 does not.

#### Denial 1: the wrong namespace tag

**Who called.** The Pod Identity role session in the cluster account, chaining
into the target role `bookstore-data-reader` in the data account. The
session carries the Pod Identity session tags, including
`kubernetes-namespace`.

**What the message names.** The action `sts:AssumeRole` and the implicit
trust clause. It does not name `aws:RequestTag/kubernetes-namespace`.

```text
User: <Pod Identity role session ARN> is not authorized to perform: sts:AssumeRole
because no role trust policy allows the sts:AssumeRole action
```

This is the page's form for a role trust policy with no matching allow. The
page does not show a failed condition. A statement whose condition fails is
not a matching allow, so this is the form to expect, but it was not captured.
The principal in your error text may print as an assumed-role ARN. The clause
is the part to match on.

**First two places to look.**

1. The target role's trust policy. The `Condition` block pins the namespace,
   service account and cluster. [The trust shown earlier][target-trust] is the
   document, and step 8 of the lab reads the same condition back.
2. The session tags on the call. With session tags on, which is the
   default, Pod Identity sends `kubernetes-namespace` on every session. If the
   value differs from the pinned one, the trust statement does not match. The
   [target role page][aws-pod-target] gives the trust statement that uses
   these keys.

**The CloudTrail event.** An `AssumeRole` error event. Read `errorCode`,
`errorMessage` and `userIdentity.arn`, which names the Pod Identity role
session. See the field list below.

#### Denial 2: the Pod Identity role cannot assume the target

**Who called.** The same Pod Identity role session. This time the target
role's trust is fine, but the caller's own policy does not allow the call
to `sts:AssumeRole` on the target ARN. The deny comes from the caller's
account, so the cause is on the caller's side.

**What the message names.** The action `sts:AssumeRole` and an implicit
identity-based clause.

```text
User: <Pod Identity role session ARN> is not authorized to perform: sts:AssumeRole
because no identity-based policy allows the sts:AssumeRole action
```

**First two places to look.**

1. The inline policy on the Pod Identity role. Step 8 attaches it with
   `put-role-policy`. Check that its `Action` includes `sts:AssumeRole` and
   that its `Resource` is the target role's ARN and no other.
2. The permissions boundary on the Pod Identity role, if one is set. A
   boundary that does not allow the action denies it even when the identity
   policy allows it. The
   [IAM troubleshooting page][troubleshoot]
   lists it as a separate check.

**The CloudTrail event.** An `AssumeRole` error event in the cluster
account, the account of the caller. `userIdentity.type` is `AssumedRole`,
and `userIdentity.arn` is the Pod Identity role's session.

#### Denial 3: the region guard on a member account

**Who called.** An administrator session in the `dev-eks` account, reached
through `OrganizationAccountAccessRole`. The call is `ec2 describe-vpcs`
in `us-east-1`, a Region the Workloads SCP does not allow. Step 6 of the lab
makes that call on purpose, and moto answers with the VPC's CIDR block. That
answer is a success, so do not read it as an allowed call. moto stores the SCP
and evaluates nothing.

**What the message names.** The action and the SCP. The region guard is a
`Deny` with a Region condition, so the explicit clause applies. If the
policy were only an allow list, the implicit clause would appear instead.

```text
User: arn:aws:sts::DEV-EKS:assumed-role/OrganizationAccountAccessRole/admin-dev is not authorized to perform: ec2:DescribeVpcs
with an explicit deny in a service control policy: <policy ARN>
```

**First two places to look.**

1. The SCPs attached to the account's organisational unit and to the root.
   Step 5 of the lab lists them with `list-policies-for-target`. For the
   Workloads OU it prints `FullAWSAccess` and `approved-regions`.
2. The guard's own statement. Read its `Condition` for the Region key and
   check whether the call's Region is on the allowed list.

**The CloudTrail event.** A `DescribeVpcs` error event. The call is a read,
so `readOnly` is `true`. The `userIdentity` is the administrator session, and
`errorCode` is the field to check first.

#### Denial 4: an RCP on the data account

**Who called.** A principal outside the organisation, reading an object in a
bucket in the data account. The RCP in step 5 is attached to the production
OU. It denies S3 to principals that are not part of the organisation. The
RCP never grants, so the caller also needs an allow from its own identity
policy and from the bucket policy, as the
[IAM troubleshooting page][troubleshoot]
states for cross-account calls.

**What the message names.** The action, the resource and the RCP clause.
This form is the page's RCP example:

```text
User: <principal ARN outside the organisation> is not authorized to perform: s3:GetObject
on resource: <bucket object ARN>
with an explicit deny in a resource control policy: <policy ARN>
```

**First two places to look.**

1. The RCPs on the data account's organisational unit. Step 5 of the lab
   lists them with `list-policies-for-target` and the RCP filter. For the Prod
   OU it prints `RCPFullAWSAccess` and `s3-org-perimeter`.
2. The bucket's resource policy and the caller's identity policy. An RCP
   that denies an outside principal can look like a bucket policy fault, so
   check the bucket policy before you change the RCP.

**The CloudTrail event.** Look in the data account's trail first.
Both accounts can receive an event for one cross-account call, tied together
by `sharedEventID`, and `userIdentity.accountId` is the outside account. The
record contents page says `recipientAccountId` can differ from `accountId` in
cross-account calls ([record contents][cloudtrail-record-contents]).
Object-level S3 calls appear only when the trail records them, so check the
trail's settings before you search for the event.

#### Denial 5: a chained call that asks for twelve hours

**Who called.** The Pod Identity role session, chaining into the target role
and asking for `--duration-seconds 43200`. Step 12 of the lab makes that
deliberate request, and moto granted a lifetime of about 12 hours where AWS
does not. The [IAM role terms page][aws-chain] says a chained session is
limited to one hour, and that an `AssumeRole` call that chains and asks for
more than one hour fails. The lab did not capture AWS's failure text, so this
section does not quote it.

**What the message names.** Not captured. Do not expect `AccessDenied`. This
is a duration failure, not a policy decision, so the message may name a
parameter instead of a policy type.

**First two places to look.**

1. The `DurationSeconds` value on the call, and whether the caller is itself
   a role session. A chained call is the case that the one-hour limit covers.
2. The target role's maximum session duration. A role can allow more than one
   hour when it is not chained, but the chain limit still caps it at one hour.
   The
   [role terms page][aws-chain]
   has the limit.

**The CloudTrail event.** The failed `AssumeRole` error event. Read
`errorCode` and `errorMessage` as the event gives them. Do not assume the
code is `AccessDenied`.

### CloudTrail fields to read

Read the event in this order. Each field below comes from the
[CloudTrail userIdentity element][cloudtrail-useridentity-element]
or the [CloudTrail record contents][cloudtrail-record-contents] page, both
read on 2026-12-21.

- `errorCode` and `errorMessage`. They are present only when the request
  returns an error. The record contents page says some services put them at
  the top level and others inside `responseElements`, so check both places
  for a service you have not used before.
- `userIdentity.type`. For a role session this is `AssumedRole`.
- `userIdentity.arn`. For a role session it has the form
  `arn:aws:sts::<account>:assumed-role/<role>/<session>`. The session name is
  the last part, and the page says `principalId` carries it too.
- `userIdentity.sessionContext.sessionIssuer`. It names the role that issued
  the session, with `type` set to `Role`. For a chained call, this is the
  role the caller assumed, so read it against the chain you expect.
- `userIdentity.sessionContext.attributes`. `creationDate` shows when the
  credentials were issued, and `mfaAuthenticated` shows whether MFA was used.
- `sourceIdentity`. The page places it in `sessionContext` on service API
  events, when an administrator has set source identity. It is not confirmed
  here for denied events, so check a denied event before you rely on it.
- `recipientAccountId`. In a cross-account call it can differ from
  `accountId`, so check which account's trail you are reading.

The access entry session name reaches CloudTrail in one case. When an access
entry's username includes `{{SessionName}}`, the session name the role was
assumed with is passed to the cluster and appears in CloudTrail logs. The
[access entries page][aws-access-entries] says the username needs a colon
before `{{SessionName}}`, and it describes the session name reaching
CloudTrail through that placeholder. Check the username first when a session
name is missing from the events.

To triage a denial, start from the message. Name the principal and the
action, then the clause. Open the first two places for that clause. Then
read the CloudTrail event for the `errorCode`, the principal and the
session issuer. Record the policy ARN in the message, because the message
names one policy type only.


## Address plans for three cluster sizes

Every cluster takes addresses for three things: the nodes, the Pods and the
Services. The Pods use up the most. If the Pod range is wrong, the cluster
runs out at a node count you planned for, and you find out in production. This
section does the sums for three sizes before you build anything. The formulas
come from each provider's own documentation.

The model is one line. Pod addresses needed = nodes x Pods per node. For each
provider the question is how many addresses one node takes from the Pod range,
and how large a range holds the nodes you expect.

The ranges used in the worked plan are lab inputs. They are not defaults of
any provider. Set your own from your node count and your Pod density.

### The three designs

**GKE Standard, VPC-native.** GKE gives each node a block of the Pod range.
The block is sized from the node's maximum Pods, and it holds at least twice
as many addresses as that maximum. The [flexible Pod CIDR page][gke-flex]
gives this table:

| Max Pods per node | Per-node Pod block |
|-------------------|--------------------|
| 8                 | /28                |
| 9-16              | /27                |
| 17-32             | /26                |
| 33-64             | /25                |
| 65-128            | /24                |
| 129-256           | /23                |
| 257-512           | /22                |

The default is 110 Pods per node, which gives each node a /24. If you leave
out the Pod range when you create the cluster, GKE picks a random /14 for Pods
and a /20 for Services. A Services range that you manage yourself has a
minimum of /28. The [alias IP concept page][gke-alias] and the
[alias IP how-to][gke-alias-howto] give these defaults.

**AKS, Azure CNI Overlay.** Nodes take addresses from the subnet. Pods take
addresses from a private CIDR that you give when you create the cluster. Each
node gets a fixed /24 from that CIDR. You cannot make it larger or smaller. A
node runs up to 250 Pods, and the setting accepts from 10 to 250. A cluster
takes up to 5,000 nodes. The docs say these two limits are independent and
must not be multiplied together. The [overlay page][aks-overlay] also gives
these rules:

- The Pod CIDR must not overlap the node subnet or any network that is
  directly connected to the cluster, such as a peer, ExpressRoute or VPN.
- Traffic that leaves the Pod CIDR is source-NATed to the node IP. An
  endpoint outside the cluster cannot reach a Pod directly.
- The same Pod CIDR can be reused on independent clusters in one virtual
  network.
- On Linux-only clusters the Pod CIDR can be expanded to a larger contiguous
  superset.
- The Service CIDR must be smaller than /12.
- kubenet is not supported from 2028-03-31.

**AWS VPC CNI, default mode.** Each Pod takes a secondary IPv4 address from an
ENI attached to the node. The most Pods a node can run follows from its
instance type's ENI limits:

    max Pods = ENIs x (IPv4 addresses per ENI - 1) + 2

The "minus 1" is the first address on each ENI, which the CNI does not give to
Pods. The "plus 2" is for Pods that use host networking. Both come from the
header of the [table][aws-cni-table] that the lab pins. Chapter [10.04][c10-04]
introduces the per-node ceiling and prefix delegation in outline. This section
uses the exact form of the formula and only the arithmetic.

The AWS table of max Pods per instance type is kept in the CNI repository.
This section pins it to commit `83507011cff98fa6f24441343e3dc2632d9f87a4`,
whose file has the SHA-256 `a8bc4192...85cf` (abbreviated here; the lab holds
the full value). The ENI
limits come from the [EC2 general purpose instance page][aws-gp].

| Instance type | ENIs | IPv4 per ENI | Max Pods (formula) |
|---------------|------|--------------|--------------------|
| m5.large      | 3    | 10           | 29                 |
| m5.xlarge     | 4    | 15           | 58                 |
| m5.2xlarge    | 4    | 15           | 58                 |
| m5.4xlarge    | 8    | 30           | 234                |

The lab fetches the table at that commit and checks its hash before it uses
the file, and stops on a mismatch. Step 14 runs the check, and its output is in
[Part 3 of the hands-on lab](#part-3-the-ip-plan).

Three more AWS facts shape the plan.

AWS reserves five addresses in every subnet: the first four and the last one.
A /20 subnet therefore has 4,091 usable addresses. The
[subnet sizing page][aws-subnet] gives the rule.

Prefix delegation changes the unit. The node gets /28 prefixes, which are 16
addresses each, instead of single secondary IPs. The
[prefix mode page][aws-prefix] says it needs VPC CNI 1.9.0 or later, and
you turn it on with `ENABLE_PREFIX_DELEGATION`. Three things go wrong with it
in practice:

- A prefix needs a contiguous /28 block in the subnet. A fragmented subnet
  fails with `InsufficientCidrBlocks`. The fix is a subnet CIDR reservation,
  which holds a range back from other use.
- `WARM_PREFIX_TARGET` defaults to 1. It sets how many spare prefixes the
  node keeps ready. `WARM_IP_TARGET` and `MINIMUM_IP_TARGET` override it when
  set, and a `WARM_IP_TARGET` below 16 stops the CNI holding a whole spare
  prefix ([prefix mode page][aws-prefix]). The lab models the default.
- A node with prefixes runs up to 110 Pods by default. You can change that.
  With several instance types in one node group, the lowest value applies to
  all of them. The [increase IP addresses page][aws-increase] gives this
  default.

### Reading the plan

Lab step 15 runs the plan for 10, 100 and 1000 nodes. It first checks the
formula against the pinned table, and all four instance types match.
[Part 3 of the hands-on lab](#part-3-the-ip-plan) shows the full output. Here
is what it says.

The per-node counts for AWS (33, 49, 32, 54, 81, 52, 114 and 129 addresses)
come from the lab's own model, not from the provider docs. The model is two
rules in the script:

- Secondary IPs: one address for each Pod, plus one primary address for each
  ENI the node must attach to hold that many Pods. A node attaches
  `ceil(Pods / (IPv4 per ENI - 1))` ENIs.
- Prefixes: `ceil(Pods / 16) + 1` prefixes of 16 addresses, where the extra
  one is the default `WARM_PREFIX_TARGET`, plus one primary address for each
  ENI the prefixes occupy. Pods per node are capped at the kubelet's 110.

Treat the counts as the lab's inputs and set your own from your node type. The
GKE and AKS rows use the provider block sizes directly.

**Small: 10 nodes x 30 Pods = 300 Pods.** Every design fits. Three /20 subnets
hold 371 nodes at 33 addresses a node.

**Medium: 100 nodes x 50 Pods = 5,000 Pods.** Every design still fits, but the
cost differs. AKS gives each node a /24, so 100 nodes use 25,600 addresses for
5,000 Pods. On m5.xlarge, prefix delegation takes 81 addresses a node where
secondary IPs take 54. Three /20 subnets hold 151 nodes with prefixes and 227
without.

**Large: 1000 nodes x 110 Pods = 110,000 Pods.** This is where the plan
breaks.

- GKE: each node takes a /24 of 256 addresses. A /16 holds 256 nodes. One
  /14 holds 1,000 of them.
- AKS: the same arithmetic. A /16 holds 256 nodes. A single /14 would hold
  the 1000 nodes too. For 5,000 nodes you need a /11 for the Pod CIDR.
- AWS, secondary IPs on m5.xlarge: the instance cannot run 110 Pods at all,
  because its cap is 58.
- AWS, prefixes on m5.xlarge: each node takes 129 addresses. Three /20
  subnets hold 12,273 usable addresses in total (3 x 4,091). That runs out
  at 95 nodes. About 131,072 addresses would hold the 1000 nodes, which is
  two /16 subnets. A subnet cannot be larger than /16, so no single /15
  can be created. Each Availability Zone's subnet also runs out on its own:
  a node's ENIs sit in the node's own subnet, so a full zone stops new
  nodes there while the other zones still have room.
- AWS, secondary IPs on m5.4xlarge: each node takes 114 addresses. The same
  three subnets run out at 107 nodes.

The default GKE Pod range, a /14, holds 1,024 nodes at a /24 each.

Lesson: prefix delegation raises the Pods a node can run. At the default warm
target, in this model, it does not save addresses. A node with prefixes takes
more addresses from the subnet than one with secondary IPs, in the lab's count
above, because it holds whole /28 blocks and keeps one spare. Lowering
`WARM_IP_TARGET` can trim that spare, at the cost of slower Pod starts when a
new prefix is needed. If you need more Pods per node,
plan the subnets for the larger count. Do not expect prefixes to make a small
subnet last longer.

Plan the Pod range from the peak node count and the Pod density you expect,
not from today's node count.

**Service and node ranges.** The lab sizes the Pod ranges, and the VPC
subnets for the VPC CNI. It does not compute the Service range or the node
subnet for any size, so these figures are cited and not run. On GKE, the
default Services range is a /20, which is 4,096 addresses, and a Services
range that you manage yourself can be as small as /28, which is 16. On AKS,
the Service CIDR must be smaller than /12. With Azure CNI Overlay the nodes
take addresses from the subnet, one for each node, and Azure reserves five
addresses in every subnet, so a /24 node subnet holds 251 usable addresses
([Azure Virtual Network FAQ][azure-vnet-faq]). Count your ClusterIP and
LoadBalancer Services against the Service range, and your peak node count,
with room for upgrade surge, against the node subnet. The sources are the
[GKE alias IP page][gke-alias] and the [AKS overlay page][aks-overlay].

### Custom networking, cited

Custom networking lets Pods take their addresses from a different range than
the nodes. On EKS you do this in four steps.

1. Add a secondary IPv4 CIDR to the VPC. AWS suggests 100.64.0.0/10. It is
   less likely to clash with the RFC 1918 space you already use.
2. Create the subnets in that CIDR, and an `ENIConfig` object for each one.
3. Turn the feature on with `AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG=true`.
4. Set `ENI_CONFIG_LABEL_DEF`. It names the node label that selects which
   `ENIConfig` a node uses. The CNI default is `k8s.amazonaws.com/eniConfig`,
   as the [VPC CNI README][aws-cni-readme] says. With one secondary subnet
   per Availability Zone, AWS recommends `topology.kubernetes.io/zone` and
   naming each `ENIConfig` after its zone.

With custom networking the primary ENI is not used for Pods, so the cap drops
to (ENIs - 1) x (IPv4 addresses per ENI - 1) + 2. The best-practices page
works this through on an m5.large and notes that prefix assignment is the
suggested way to win the density back. On m5.xlarge, with 4 ENIs and 15
addresses each, the cap falls from 4 x 14 + 2 = 58 to 3 x 14 + 2 = 44 (our
arithmetic from that formula and the table above). A secondary CIDR as the
fix for the "RUNS OUT" rows therefore costs Pods per node. See [the
best-practices page][aws-custom], section "Calculate max Pods per node".

Only new nodes switch over. Existing nodes keep their Pod addresses until you
replace them. Read the
[custom networking best practice][aws-custom] before you change a running
cluster. The kind version of the address plan, with the same arithmetic on a
small cluster, is step 6c of chapter [02.02](../02-networking/02-services.md).

## Private paths and multi-VPC design

An address plan tells you whether two networks can route to each other. This
part decides who can reach the API, how a service is reached from another
network, and how the networks join. Nothing in this part was run in the lab.
Each claim comes from the cited provider page. VPC endpoints for AWS services,
and what they cost, are in [Part 14 ch.08][c14-08].

### Private cluster endpoints and the DNS they need

**EKS** has three endpoint modes. Public only is the default. Public and
private is the second. Private only is the third, and in that mode all API
traffic must come from the cluster's VPC or a connected network. The
[cluster endpoint page][eks-endpoint] sets out the three modes and the
private-only rule. Nodes need the private endpoint to register with the
control plane, which the [private clusters page][eks-private] says.

A cluster with no outbound internet access needs a private path for its
credentials too. Pod Identity needs the `com.amazonaws.<region>.eks-auth`
endpoint, and IRSA needs an STS endpoint, plus `oidc-eks` to set it up from
inside the VPC. The chained `AssumeRole` call in this chapter is an STS call.
The [private clusters page][eks-private] lists them.

The EKS interface endpoint is a PrivateLink endpoint for the EKS API, the AWS
service API that manages clusters. It is not a path to the Kubernetes API, and
you cannot make a cluster reachable only through it. The
[interface endpoints page][eks-endpoints] covers this. For private DNS on an
interface endpoint, the VPC needs `enableDnsHostnames` and `enableDnsSupport`
both set.

**GKE** offers an internal endpoint only. The
[private cluster concepts page][gke-private] calls it "the most secure option
when using IP-based endpoints". The DNS-based endpoint is reachable from
networks that can reach Google Cloud APIs. Clients with no public internet
access can reach the DNS-based endpoint through Private Service Connect or
Cloud NAT. Private nodes have internal IPs only, and the control plane talks to them
over internal IPs only.

**AKS** private clusters use Azure Private Link. The API server gets an RFC
1918 address. A private endpoint in the subnet of the first node pool reaches
it. AKS creates a private DNS zone named `privatelink.<region>.azmk8s.io` in
the node resource group, with an A record for the API server. That zone is
linked only to the node VNet. A hub, or any other VNet that needs the name,
has two ways to get it. Link the zone to that VNet. Or run the forwarder or an
Azure DNS Private Resolver in a VNet that is linked to the zone, and point the
other networks at it. The forwarder targets 168.63.129.16, which resolves a
private zone only for a linked VNet, so an unlinked hub forwarding to it gets
nothing back. Deleting the private
endpoint breaks the cluster. The
[private clusters page][aks-private] covers the rest.

Two AKS options change the DNS and the identity you need:

- `--private-dns-zone` takes `system`, `none`, or the ID of a zone you own.
  A custom zone needs a user-assigned identity with the Private DNS Zone
  Contributor and Network Contributor roles.
- `--disable-public-fqdn` removes the public name. Without it, a public name
  can still exist next to the private one.

Azure private endpoints for other services use the same pattern. The service
name only resolves to the private address if a private DNS zone for that
service is linked to the VNet. For Blob storage the zone is
`privatelink.blob.core.windows.net`. The
[private endpoint overview][azure-pe] describes the mechanism.

**GCP Private Service Connect** works from the consumer side. The consumer
reserves an internal IP in its own subnet, in the region of the producer's
service attachment, and creates a forwarding rule to it. Endpoints are
regional unless global access is on. The connection status is ACCEPTED or
PENDING. It works with Shared VPC, where the address sits in the service
project and the subnet sits in the host project. The
[PSC services page][gcp-psc] has the steps.

### One decision table

Pick a row by what you need. Each cell is from the sources linked in the text
above. The DNS column lists what the path needs to resolve. The last column is
what the path does not do, which is where most surprises come from.

| Need | AWS | GCP | Azure | DNS each needs | What it does not do |
|------|-----|-----|-------|----------------|---------------------|
| Reach a provider API privately | Interface endpoint. For EKS, the EKS API endpoint. | Private Service Connect endpoint for the service | Private endpoint for the resource | AWS: enableDnsHostnames and enableDnsSupport on the VPC. GCP: for a published service, the Service Directory DNS zone described in the next row. Azure: a private DNS zone for the service, linked to the VNet. | An EKS interface endpoint is not the Kubernetes API. A PSC endpoint is regional unless global access is on. A service endpoint creates no private IP. |
| Expose your own service to another network | VPC endpoint service (PrivateLink) | Private Service Connect service attachment | Private Link service | AWS: one private DNS name per endpoint service, proved with a TXT record, and the consumer's interface endpoint creates a private hosted zone with a CNAME to the endpoint. GCP: when the producer's service has a DNS domain, entries are created automatically in a Service Directory DNS zone. With no domain, no DNS changes are made. Azure: a private DNS zone for the consuming side, as for any private endpoint. | AWS: needs no internet gateway, NAT device, public IP, Direct Connect or VPN. Azure: needs no peering between the two networks. |
| Private cluster endpoint | Private-only or public-and-private endpoint | Internal endpoint only, or the DNS-based endpoint | Private cluster with a private endpoint in the first node pool's subnet | AWS: the VPC DNS settings above. GKE: the endpoint name, reachable where Google Cloud APIs are. AKS: `privatelink.<region>.azmk8s.io`, linked to the node VNet and to any other VNet that resolves it. | EKS private-only still needs nodes that reach the private endpoint. AKS keeps a public name unless you use `--disable-public-fqdn`. |
| Hub and spoke: join several networks | Transit Gateway; each attachment is associated with one route table, so isolate groups with separate route tables | Shared VPC for one organisation. Network Connectivity Center for a hub with any-to-any spokes. | Hub VNet with peered spokes, or Virtual WAN | AWS: each VPC needs static routes to the gateway. Azure: a link or forwarder for each private zone a spoke uses. GCP: no source for the DNS of Shared VPC or Network Connectivity Center was used here (see Cited, not run). | TGW does not isolate attachments by default. Shared VPC does not cross organisations. NCC does not exchange routes outside its import and export filters. Azure peering is non-transitive, so spoke-to-spoke traffic needs a UDR through a firewall or NVA, Virtual Network Manager connected groups, or Virtual WAN. |

The rows need a few more facts, all from the cited pages.

- AWS PrivateLink: you can create your own VPC endpoint service and make it
  available to other AWS customers, and the consumer needs no internet
  gateway, NAT device, public IP, Direct Connect connection or Site-to-Site
  VPN to reach it. The [PrivateLink page][aws-privatelink] says so.
  For DNS, an endpoint service can have one private DNS name. The provider
  proves it owns the domain with a TXT record. When a consumer creates an
  interface endpoint, AWS creates a private hosted zone in the consumer's VPC
  with a CNAME from that name to the endpoint. The [DNS names
  page][aws-pl-dns] says so.
- GCP Private Service Connect, DNS: the consumer needs the Service Directory
  and Cloud DNS APIs enabled. When the published service has a DNS domain
  (the page's example form is `REGION.p.DOMAIN`), a Service Directory DNS
  zone is created and DNS entries for the endpoint are created automatically.
  If the service has no domain, no DNS changes are made. The [PSC services
  page][gcp-psc] says so.

- Transit Gateway: each attachment is associated with exactly one route
  table. A transit gateway comes with a default route table that is both
  the default association and the default propagation route table, so with
  the defaults every attachment learns the routes of the others. Isolation
  needs custom route tables. The
  [Transit Gateway page][aws-tgw] and the [how transit gateways
  work page][aws-tgw-works] set this out. For the EKS view, see
  [Part 14 ch.08][c14-08].
- GCP Shared VPC: one host project holds the shared network, and each
  service project attaches to one host project. Host and service projects
  must be in the same organisation. The
  [Shared VPC page][gcp-shared] gives the model.
- GCP Network Connectivity Center: a global hub with spokes. With VPC and
  hybrid spokes on a hub you get any-to-any connectivity. Import and export
  filters still decide which routes are exchanged. The
  [NCC overview][gcp-ncc] has the detail.
- Azure hub-spoke: the hub hosts shared services such as a firewall, a
  gateway, Bastion and DNS. Spokes peer to the hub. Peering is non-transitive,
  so the three options in the table are the ways spoke-to-spoke traffic can
  work. Virtual WAN is the Microsoft-managed hub. The
  [hub-spoke architecture page][azure-hubspoke] covers each option.

Nothing in this table or in the private-path text was run in the lab. Every
row comes from the cited page. The only lab steps that touch this part are
14, which checks the AWS table's hash, and 15, which does the address
arithmetic above. Both are in [Part 3 of the hands-on
lab](#part-3-the-ip-plan).


## Hands-on: an organisation, a chain and an IP plan, in an emulator

This lab runs on a laptop-sized emulator. It builds an AWS organisation with
five accounts, a service control policy (SCP) and a resource control policy
(RCP), then plays the Pod Identity chain from the cluster account into a data
account. It ends with the address plan for three cluster sizes.

The emulator is moto. It is useful for the shape of the work: which account
holds which role, which trust condition names which ServiceAccount, and how
many addresses a plan needs. It is not useful for proving that AWS would allow
or deny a call. Each part below says where the emulator stops and where the
AWS documentation takes over. The lab is scripted, so you can run it yourself
from [labs/10-10.sh][lab-script]. The output this section quotes is in
[evidence/10-10.txt][lab-evidence].

**Run it with its script.** The blocks below show what
[labs/10-10.sh](../examples/security-lab/labs/10-10.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-10.sh`. It needs a local
Docker engine.

### Lab header

- **Tier A, no cluster.** The recording's header says "a kind cluster of 0
  nodes". That wording is the recording harness's template. This lab creates
  no cluster, and nothing in it runs Kubernetes.
- **Nothing reaches a cloud.** Every AWS call goes to moto on a private Docker
  network. No account, credential or endpoint outside the runner is used. The
  only network traffic besides the two image pulls is the download of the
  max-Pods table from GitHub, which the script checks by hash.
- **Versions.** moto 5.2.7, with the image digest
  `sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219`.
  The AWS CLI 2.44.5 runs in a container, with the image digest
  `sha256:ac9e777bb646806860458cb4f10d89301e3208f3c0e8d44dc20fc47af12d0835`.
  The IP plan uses Python's standard `ipaddress` module. Docker is 29.4.2.
  The host is Ubuntu 26.04.1.
- **Where it ran.** A GitHub-hosted runner with 4 vCPU and about 15 GiB of
  memory. The run is [run 50851918577][lab-run], at commit
  `a6d1a3f6583298aa4854ad33942ecf25fae007c6`.
- **Size.** 16 steps in 69 seconds.

A rerun on a loaded laptop stalled and was stopped. That run is not evidence,
and the numbers in this section come only from the runner.

The lab hardens its own containers. Each one runs read-only, as user 65534,
with all capabilities dropped and `no-new-privileges` set. Each has a memory
limit, sits on a private network and publishes no port. Image references are
pinned by digest. The script refuses a remote Docker engine. It checks the
SHA-256 of the ENI table it reads and stops if the hash does not match.

The lab masks the account IDs that moto generates. Each account appears by
its name, and the credentials are never printed. The evidence gate rejects a
12-digit account ID inside an ARN, so the transcript shows names such as
`PROD-EKS` where moto would return a number.

Three things did not work the first time, and each one changed the lab.

- The AWS CLI rejects a session name or an external ID shorter than two
  characters. It does so before it makes any call. A one-character name is
  therefore not a test of the emulator. It is a client-side error.
- The first recorded run exited 0, but its leak check found one thing: the
  fake e-mail address in a printed command. The script now builds the address
  from a variable. The second run found none of them. The lab script was edited after
  review (the step 11 text and the VPC rows of step 15), so the third run is
  the one quoted here.
- `describe-effective-policy` is not implemented in moto. It answers HTTP 500.
  The lab keeps that call on purpose, as step 7, so you can see what the
  emulator does not do.

### Part 1: the organisation tree

Part 1 is steps 1 to 7. It starts moto, creates the organisation and its
policy types, and builds the tree. Then it attaches an SCP and an RCP and asks
two questions that moto cannot answer.

**Step 1: start moto, read-only, non-root, no capabilities, 512 MiB, on a
private network.** The first command starts the emulator. The second checks the
AWS CLI image. The third reads the container's settings back from Docker, to
confirm the hardening took effect.

```bash
docker run -d --name "$MOTO_C" --network "$NET" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 --memory 512m --pids-limit 256 "$MOTO_IMG" >/dev/null && echo started
```

<!-- gate: output -->
```text
started
```

```bash
docker run --rm --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 -e HOME=/tmp --entrypoint aws "$AWSCLI" --version | cut -d' ' -f1
```

<!-- gate: output -->
```text
aws-cli/2.44.5
```

```bash
docker inspect --format 'read-only root: {{.HostConfig.ReadonlyRootfs}}, user: {{.Config.User}}, memory limit: {{.HostConfig.Memory}} bytes' "$MOTO_C"
```

<!-- gate: output -->
```text
read-only root: true, user: 65534:65534, memory limit: 536870912 bytes
```

The memory limit is 536870912 bytes, which is 512 MiB.

**Step 2: create the organisation with all features, and turn on the SCP and
RCP policy types.** An organisation with the `ALL` feature set can use
policies. Each policy type is off until it is enabled on the root.

```bash
aws organizations create-organization --feature-set ALL --query 'Organization.[FeatureSet,MasterAccountEmail]' --output text
ROOT=$(aws organizations list-roots --query 'Roots[0].Id' --output text)
aws organizations enable-policy-type --root-id "$ROOT" --policy-type SERVICE_CONTROL_POLICY --query 'Root.PolicyTypes[].[Type,Status]' --output text
aws organizations enable-policy-type --root-id "$ROOT" --policy-type RESOURCE_CONTROL_POLICY --query 'Root.PolicyTypes[].[Type,Status]' --output text
```

<!-- gate: output -->
```text
ALL EMAIL
```

<!-- gate: output -->
```text
SERVICE_CONTROL_POLICY  ENABLED
```

<!-- gate: output -->
```text
SERVICE_CONTROL_POLICY  ENABLED
RESOURCE_CONTROL_POLICY ENABLED
```

Each `enable-policy-type` call prints the policy types it reports on the root.
The second call therefore repeats the SCP line above its own RCP line.

**Step 3: five OUs and five member accounts.** moto creates each account at
once. The script first creates the OUs and, after the accounts exist, moves
each account into its OU. The script runs those calls without printing them,
so the transcript does not record them. They are these, with `$ROOT` the root
ID:

```text
aws organizations create-organizational-unit --parent-id "$ROOT" --name Security
aws organizations create-organizational-unit --parent-id "$ROOT" --name Infrastructure
aws organizations create-organizational-unit --parent-id "$ROOT" --name Workloads
aws organizations create-organizational-unit --parent-id "$OU_WORK" --name Prod
aws organizations create-organizational-unit --parent-id "$OU_WORK" --name NonProd
aws organizations move-account --account-id "$LOGS" --source-parent-id "$ROOT" --destination-parent-id "$OU_SEC"
```

The other four `move-account` calls follow the same form. Step 4 reads the
result back.

The account calls are printed. Each address is built from a variable,
`MAIL_DOMAIN`, so the script does not print a real address. The first run
did print one, and the leak check flagged it. See the first-attempt notes in
the lab header.

```bash
for name in log-archive shared-network prod-eks prod-data dev-eks; do
  aws organizations create-account --account-name "$name" --email "${name}@${MAIL_DOMAIN}" --query 'CreateAccountStatus.[AccountName,State,AccountId]' --output text
done
```

<!-- gate: output -->
```text
log-archive SUCCEEDED   ACCOUNT-ID
shared-network  SUCCEEDED   ACCOUNT-ID
prod-eks    SUCCEEDED   ACCOUNT-ID
prod-data   SUCCEEDED   ACCOUNT-ID
dev-eks SUCCEEDED   ACCOUNT-ID
```

The `ACCOUNT-ID` column is the masked form. The uneven spacing is the output
of the command, copied as it was printed.

**Step 4: the tree, read back from moto.** The script prints the organisation
it built, so you can check it against the plan.

```bash
echo "root"; tree "$ROOT" "  "
```

<!-- gate: output -->
```text
root
  account master
  ou Security
    account log-archive
  ou Infrastructure
    account shared-network
  ou Workloads
    ou Prod
      account prod-eks
      account prod-data
    ou NonProd
      account dev-eks
```

The `tree` helper is part of the lab script. It walks the organisation from
the root, so the output shows what moto stored, not what a policy would allow.

**Step 5: an SCP that confines Workloads to two Regions, and an RCP that keeps
S3 inside the organisation.** The script writes two policy documents,
`scp-regions.json` and `rcp-perimeter.json`, then creates each policy,
attaches the SCP to the Workloads OU and the RCP to the Prod OU, and lists
what each target carries. This is the SCP:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyOutsideApprovedRegions",
      "Effect": "Deny",
      "NotAction": ["iam:*", "sts:*", "organizations:*", "route53:*", "support:*"],
      "Resource": "*",
      "Condition": {
        "StringNotEquals": {
          "aws:RequestedRegion": ["eu-west-1", "eu-central-1"]
        }
      }
    }
  ]
}
```

It denies every action except the listed global services when the request is
for a Region outside the two. `NotAction` is what keeps IAM, STS and the rest
working from anywhere. The exempt list is shortened for the lab. Start from
AWS's published [region-deny example][scp-region], which lists many more global
services. This is the RCP, where `<ORGANIZATION-ID>` stands for
the identifier moto generated for the lab's organisation:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyS3OutsideTheOrganisation",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": "*",
      "Condition": {
        "StringNotEqualsIfExists": {
          "aws:PrincipalOrgID": "<ORGANIZATION-ID>"
        },
        "BoolIfExists": { "aws:PrincipalIsAWSService": "false" }
      }
    }
  ]
}
```

It denies every S3 action on the resources of the accounts below the Prod OU
to a principal that is not in the organisation, unless the caller is an AWS
service. `IfExists` makes a request with no such key count as a mismatch, so
it is denied too. It limits the resource side, which is the half an SCP cannot
reach.

```bash
SCP=$(aws organizations create-policy --name approved-regions --description "Workloads stay in eu-west-1 and eu-central-1" --type SERVICE_CONTROL_POLICY --content "$(cat scp-regions.json)" --query 'Policy.PolicySummary.Id' --output text)
RCP=$(aws organizations create-policy --name s3-org-perimeter --description "S3 only for principals of this organisation" --type RESOURCE_CONTROL_POLICY --content "$(cat rcp-perimeter.json)" --query 'Policy.PolicySummary.Id' --output text)
aws organizations attach-policy --policy-id "$SCP" --target-id "$OU_WORK"
aws organizations attach-policy --policy-id "$RCP" --target-id "$OU_PROD"
aws organizations list-policies-for-target --target-id "$OU_WORK" --filter SERVICE_CONTROL_POLICY --query 'Policies[].Name' --output text
aws organizations list-policies-for-target --target-id "$OU_PROD" --filter RESOURCE_CONTROL_POLICY --query 'Policies[].Name' --output text
```

<!-- gate: output -->
```text
FullAWSAccess   approved-regions
```

<!-- gate: output -->
```text
RCPFullAWSAccess    s3-org-perimeter
```

Each list shows two policies. `FullAWSAccess` is the SCP that AWS attaches by
default, and the list keeps it beside the lab's own SCP. In AWS, removing
`FullAWSAccess` with no replacement makes every action fail, so the lab leaves
it in place. `RCPFullAWSAccess` is the default RCP, shown beside the lab's
RCP. The lab does not test what happens without it.

An SCP never grants a permission. It only limits what the accounts under it
can do. An RCP limits access to resources in member accounts, and it applies
to principals outside the organisation too. Neither one affects the
management account. For the rules, see the [SCP page][scp-docs] and the
[RCP page][rcp].

**Step 6: DELIBERATE: a call the SCP forbids.** The script first reads the
caller's identity, then makes a call that the Region SCP should deny. The
caller is the admin role of the `dev-eks` account, which sits in NonProd, and
NonProd is under Workloads.

```bash
aws sts get-caller-identity --query Arn --output text
aws ec2 describe-vpcs --region us-east-1 --query 'Vpcs[].CidrBlock' --output text
```

<!-- gate: output -->
```text
arn:aws:sts::DEV-EKS:assumed-role/OrganizationAccountAccessRole/admin-dev
```

<!-- gate: output -->
```text
172.31.0.0/16
```

In AWS, this call would be refused. The SCP denies the Region, and the error
names the policy type. The access-denied guide gives the form of the message,
ending in "with an explicit deny in a service control policy", followed by
the policy's ARN. See the
[access-denied troubleshooting page][troubleshoot].

moto answers with the VPC's CIDR block. It stores the SCP and evaluates
nothing, so the SCP has no effect on the answer. The lab shows this on
purpose, so the gap is visible in the transcript. moto's organisations page
lists the calls it supports and does not describe any evaluation. Its IAM
page says that authentication and authorisation are opt-in, off by default and
"very basic". It says nothing about trust policies, SCPs or Organizations
policies. This lab never turned that on.

**Step 7: DELIBERATE: ask moto for the effective policy.** An effective-policy
call would show the combined result of the SCPs for one account. moto has not
implemented it. The script keeps the call anyway, and it prints only the error
line.

```bash
aws organizations describe-effective-policy --policy-type SERVICE_CONTROL_POLICY --target-id "$PROD_EKS" 2>&1 | grep -m1 ERROR | sed 's/: <!doctype.*//'
```

<!-- gate: output -->
```text
aws: [ERROR]: An error occurred (500) when calling the DescribeEffectivePolicy operation (reached max retries: 2)
```

The HTTP 500 is the emulator's answer to an unimplemented call. It says
nothing about AWS. Use the AWS documentation for what the effective policy
would show. The emulator cannot tell you.

### Part 2: the Pod Identity chain, and the calls AWS would deny

Part 2 is steps 8 to 13. It builds a Pod Identity role in the cluster account
and a target role in the data account. Then it plays the chain that the EKS
Pod Identity agent would play for a pod, and it makes four calls that AWS
would refuse.

The chain has two roles, and that is the first thing to get right. The Pod
Identity role lives in the cluster's account. The target role can live in any
account, and it is the role the pod actually uses. The agent assumes the first
role and then chains into the second. The [target role page][aws-pod-target]
sets out this layout.

The steps use these variables. `PROD_EKS` and `PROD_DATA` are the account IDs
moto generated for the two accounts. The helper functions `assume`, `tree`,
`lifetime` and `acct_id` are in the script, and `assume` takes an admin session
in a member account through `OrganizationAccountAccessRole`.

```bash
CLUSTER_ARN="arn:aws:eks:us-east-1:$PROD_EKS:cluster/prod-eks"
POD_ROLE="arn:aws:iam::$PROD_EKS:role/bookstore-catalog-pod-identity"
TARGET_ROLE="arn:aws:iam::$PROD_DATA:role/bookstore-data-reader"
TAGS=("Key=eks-cluster-arn,Value=$CLUSTER_ARN" "Key=eks-cluster-name,Value=prod-eks" "Key=kubernetes-namespace,Value=bookstore" "Key=kubernetes-service-account,Value=catalog")
TRANSITIVE=(--transitive-tag-keys eks-cluster-arn eks-cluster-name kubernetes-namespace kubernetes-service-account)
WRONG_TAGS=("Key=eks-cluster-arn,Value=$CLUSTER_ARN" "Key=kubernetes-namespace,Value=payments" "Key=kubernetes-service-account,Value=catalog")
```

**Step 8: the Pod Identity role in the cluster account, and the target role in
the data account.** The script runs as the cluster account's admin, creates
the Pod Identity role, and attaches a permission to assume the target role.
Then it switches to the data account's admin and creates the target role. Its
trust policy pins the role to the Pod Identity role and to the `bookstore`
namespace and the `catalog` ServiceAccount. The target role's trust is the
document in [The target role's trust][target-trust]. The other two documents
are these. `pod-trust.json` lets the EKS Pod Identity service assume
the role and tag the session. `pod-permissions.json` lets that role assume the
target role and pass the session tags on:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Service": "pods.eks.amazonaws.com" },
      "Action": ["sts:AssumeRole", "sts:TagSession"]
    }
  ]
}
```

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["sts:AssumeRole", "sts:TagSession"],
      "Resource": "arn:aws:iam::PROD-DATA:role/bookstore-data-reader"
    }
  ]
}
```

The commands below run in two admin sessions. The script runs `assume` to move
from the cluster account's admin to the data account's admin after the
`put-role-policy` line.

```bash
aws sts get-caller-identity --query Arn --output text
aws iam create-role --role-name bookstore-catalog-pod-identity --assume-role-policy-document "$(cat pod-trust.json)" --query 'Role.Arn' --output text
aws iam put-role-policy --role-name bookstore-catalog-pod-identity --policy-name assume-the-data-role --policy-document "$(cat pod-permissions.json)"
aws sts get-caller-identity --query Arn --output text
aws iam create-role --role-name bookstore-data-reader --assume-role-policy-document "$(cat target-trust.json)" --query 'Role.Arn' --output text
aws iam get-role --role-name bookstore-data-reader --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition' --output json
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-EKS:assumed-role/OrganizationAccountAccessRole/admin-eks
```

<!-- gate: output -->
```text
arn:aws:iam::PROD-EKS:role/bookstore-catalog-pod-identity
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/OrganizationAccountAccessRole/admin-data
```

<!-- gate: output -->
```text
arn:aws:iam::PROD-DATA:role/bookstore-data-reader
```

<!-- gate: output -->
```text
{
    "StringEquals": {
        "aws:RequestTag/eks-cluster-arn": "arn:aws:eks:us-east-1:PROD-EKS:cluster/prod-eks",
        "aws:RequestTag/kubernetes-namespace": "bookstore",
        "aws:RequestTag/kubernetes-service-account": "catalog"
    },
    "ArnEquals": {
        "aws:PrincipalARN": "arn:aws:iam::PROD-EKS:role/bookstore-catalog-pod-identity"
    }
}
```

The `put-role-policy` call prints nothing, so it has no output block. The
condition read back from the target role has two parts. `StringEquals` checks
three session tags: the cluster ARN, the namespace and the ServiceAccount.
`ArnEquals` checks that the caller is the Pod Identity role. The [Pod Identity
role page][aws-pod-role] and the [session tags page][aws-pod-abac] cover both.

**Step 9: the chain.** The agent assumes the Pod Identity role with four of
its session tags. Then it assumes the target role with the same tags. The
script prints the tags first, so you can see exactly what it sends. The
script starts from an `admin-eks` session in the cluster account. Its
`assume` helper exports each new session's access key, secret key and token
between the lines, which the block does not show. That is why the last line
prints the target role, and why a pasted block prints something else.

```bash
printf '%s\n' "${TAGS[@]}"
aws sts assume-role --role-arn "$POD_ROLE" --role-session-name catalog-pod --tags "${TAGS[@]}" "${TRANSITIVE[@]}" --query 'AssumedRoleUser.Arn' --output text
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name catalog-hop --duration-seconds 3600 --tags "${TAGS[@]}" --query 'AssumedRoleUser.Arn' --output text
aws sts get-caller-identity --query Arn --output text
```

<!-- gate: output -->
```text
Key=eks-cluster-arn,Value=arn:aws:eks:us-east-1:PROD-EKS:cluster/prod-eks
Key=eks-cluster-name,Value=prod-eks
Key=kubernetes-namespace,Value=bookstore
Key=kubernetes-service-account,Value=catalog
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-EKS:assumed-role/bookstore-catalog-pod-identity/catalog-pod
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/bookstore-data-reader/catalog-hop
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/bookstore-data-reader/catalog-hop
```

The last line is the caller identity after the chain. It is the target role,
in the data account, under the session name `catalog-hop`. The first hop's
session is named `catalog-pod`.

The script sends four of the six tags that Pod Identity can send, and marks
them transitive so they reach the second hop. [Session tags and the
chain](#session-tags-and-the-chain) lists all six.

The `--duration-seconds 3600` on the second hop is the one-hour limit a role
chain imposes. The lab keeps the chain within that limit on purpose. Step 12
breaks it on purpose too.

**Step 10: DELIBERATE: the same chain with the wrong namespace tag.** The
script sends `payments` where the trust policy pins `bookstore`. moto issues
credentials anyway.

The script first assumes `admin-eks` in the cluster account, then the Pod
Identity role as the session `other-pod` with the wrong tags. The call below
runs in that `other-pod` session. The script's `assume` helper exports the
access key, secret key and session token between the lines, which the block
does not show.

```bash
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name wrong-namespace --tags "${WRONG_TAGS[@]}" --query 'AssumedRoleUser.Arn' --output text
echo "${WRONG_TAGS[1]}"
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/bookstore-data-reader/wrong-namespace
```

<!-- gate: output -->
```text
Key=kubernetes-namespace,Value=payments
```

AWS would refuse this call. The `StringEquals` condition on
`aws:RequestTag/kubernetes-namespace` does not match, so the trust policy
allows nothing. The [IAM troubleshooting page][troubleshoot] gives the message
form for a trust policy with no allow: "because no role trust policy allows the
sts:AssumeRole action". The lab cannot show that message, because moto does
not evaluate trust policies.

**Step 11: DELIBERATE: skip the Pod Identity role.** The call goes straight
from the cluster account's admin session (`prod-eks`, session name
`admin-eks`) to the target role, without the Pod Identity role in between. It
also sends no session tags. The trust policy pins the Pod Identity role in
`aws:PrincipalARN` and three tags in `aws:RequestTag/*`. moto accepts the call.

```bash
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name from-admin --query 'AssumedRoleUser.Arn' --output text
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/bookstore-data-reader/from-admin
```

AWS would refuse this call. The caller is not the pinned Pod Identity role,
so the `ArnEquals` condition on `aws:PrincipalARN` fails. The call also
carries none of the pinned session tags, so the three `aws:RequestTag/*`
conditions fail too. The step therefore shows moto ignoring the whole trust
policy, not the `ArnEquals` condition alone. The point of the step is that the
trust policy is what binds the role to the pod. The ServiceAccount annotation
and the association alone do not.

**Step 12: DELIBERATE: a chained call that asks for 12 hours.** The script asks
for a 43200-second session and reads back the expiry. The `lifetime` helper in
the script turns that expiry into the line below. The call runs in a
`catalog-pod` session of the Pod Identity role, assumed with the tags above.

```bash
EXP=$(aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name long-hop --duration-seconds 43200 --tags "${TAGS[@]}" --query 'Credentials.Expiration' --output text)
lifetime "$EXP"
```

<!-- gate: output -->
```text
granted lifetime: about 12.0 hours
```

moto grants the 12 hours. AWS would fail the call. The IAM terms page says
that a role chain limits the session to one hour, whatever the role's maximum
session duration. It also says that when you chain and give a
`DurationSeconds` above one hour, "the operation fails". See the
[IAM role terms page][aws-chain].
The emulator's answer is a gap in the emulator, not a model of AWS.

**Step 13: DELIBERATE: the external-ID variant.** This variant turns session
tags off. With tags off, Pod Identity sets `sts:ExternalId` on the role
assumption to a value built from the region, the account, the cluster name,
the namespace and the ServiceAccount name. The lab builds a second target
role, `bookstore-data-reader-extid`, whose trust pins an external ID of that
shape, and it calls with a different value. The role's trust, saved as
`extid-trust.json`, has one statement for each action:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "AWS": "arn:aws:iam::PROD-EKS:root" },
      "Action": "sts:AssumeRole",
      "Condition": {
        "StringEquals": {
          "sts:ExternalId": "us-east-1/PROD-EKS/prod-eks/bookstore/catalog"
        },
        "ArnEquals": {
          "aws:PrincipalARN": "arn:aws:iam::PROD-EKS:role/bookstore-catalog-pod-identity"
        }
      }
    },
    {
      "Effect": "Allow",
      "Principal": { "AWS": "arn:aws:iam::PROD-EKS:root" },
      "Action": "sts:TagSession"
    }
  ]
}
```


The call runs in a `catalog-pod` session of the Pod Identity role, assumed
without tags, from an `admin-eks` session. The `assume` helper exports its
credentials between the lines, as before.

```bash
aws sts assume-role --role-arn "arn:aws:iam::$PROD_DATA:role/bookstore-data-reader-extid" --role-session-name wrong-extid --external-id not-the-pinned-value --query 'AssumedRoleUser.Arn' --output text
```

<!-- gate: output -->
```text
arn:aws:sts::PROD-DATA:assumed-role/bookstore-data-reader-extid/wrong-extid
```

AWS would refuse this as well. A trust policy that requires one external ID
does not allow a call that presents another. The denial comes from the role
trust policy, as in step 10. The [Pod Identity session tags page][aws-pod-abac]
describes the external ID that Pod Identity sets when tags are off. The
emulator accepts the call.

**What AWS does instead, and what the lab cannot show.** Steps 10, 11 and 13
would be refused by AWS. Step 12 would fail at the duration. In each case the
emulator gave credentials, and AWS would not. The lab cannot show these
things.

- **The real agent.** The chain above is played with the AWS CLI. The EKS
  Pod Identity agent does the same two hops for a real pod. The lab does not
  run a cluster, so it cannot show the agent's side of the call.
- **The 59-minute cache.** When a Pod Identity association uses a target role,
  the agent caches the credentials for 59 minutes. Changing the association
  does not reset that cache, so the pod must be recreated, or it must wait.
  The [target role page][aws-pod-target] gives the figure.
- **The first hop.** The Pod Identity role trusts only
  `pods.eks.amazonaws.com`, so in AWS an admin session could not assume it.
  moto allows it, so the chain played with the CLI is not a chain AWS would
  accept from these callers.
- **The message text.** The lab shows that moto issued credentials. It does
  not show AWS's exact denial text, and this section does not quote it.

### Part 3: the IP plan

Part 3 is steps 14 and 15. It checks the AWS max-Pods table, then works out
how much address space three cluster sizes need under four plans.

**Step 14: fetch AWS's max-Pods table at a pinned commit, and check its
SHA-256 before use.** The table is the [eni-max-pods.txt file][aws-cni-table]
at a fixed commit. The script checks the hash before it reads the file, so a
changed file stops the run.

```bash
echo "$ENI_SHA256  eni-max-pods.txt" | "${SHA256[@]}" -c -
```

<!-- gate: output -->
```text
eni-max-pods.txt: OK
```

**Step 15: the plan, for 10, 100 and 1000 nodes.** The script first checks its
formula against the pinned table. The formula is
`ENIs x (IPv4 per ENI - 1) + 2`.
Then it prints a plan for each size, with the address space each plan needs.

```bash
python3 -I ipplan.py eni-max-pods.txt
```

<!-- gate: output -->
```text
formula check against the pinned table
  m5.large    3 ENIs x (10 - 1) + 2 =  29  table says  29  match
  m5.xlarge   4 ENIs x (15 - 1) + 2 =  58  table says  58  match
  m5.2xlarge  4 ENIs x (15 - 1) + 2 =  58  table says  58  match
  m5.4xlarge  8 ENIs x (30 - 1) + 2 = 234  table says 234  match

small: 10 nodes x 30 Pods per node = 300 Pods
  GKE alias range                      per node   /26 = 64 | needs     640 | /16 holds 1024 nodes: fits
  AKS CNI Overlay                      per node  /24 = 256 | needs    2560 | /16 holds 256 nodes: fits
  VPC CNI, secondary IPs, m5.xlarge    per node         33 | needs     330 | 3 x /20 holds 371 nodes: fits
  VPC CNI, prefixes, m5.xlarge         per node         49 | needs     490 | 3 x /20 holds 250 nodes: fits
  VPC CNI, secondary IPs, m5.4xlarge   per node         32 | needs     320 | 3 x /20 holds 383 nodes: fits

medium: 100 nodes x 50 Pods per node = 5000 Pods
  GKE alias range                      per node  /25 = 128 | needs   12800 | /16 holds 512 nodes: fits
  AKS CNI Overlay                      per node  /24 = 256 | needs   25600 | /16 holds 256 nodes: fits
  VPC CNI, secondary IPs, m5.xlarge    per node         54 | needs    5400 | 3 x /20 holds 227 nodes: fits
  VPC CNI, prefixes, m5.xlarge         per node         81 | needs    8100 | 3 x /20 holds 151 nodes: fits
  VPC CNI, secondary IPs, m5.4xlarge   per node         52 | needs    5200 | 3 x /20 holds 236 nodes: fits

large: 1000 nodes x 110 Pods per node = 110000 Pods
  GKE alias range                      per node  /24 = 256 | needs  256000 | /16 holds 256 nodes: RUNS OUT (one block of /14 would hold it)
  AKS CNI Overlay                      per node  /24 = 256 | needs  256000 | /16 holds 256 nodes: RUNS OUT (one block of /14 would hold it)
  VPC CNI, secondary IPs, m5.xlarge    cannot run: 110 Pods per node is over the 58 that m5.xlarge allows
  VPC CNI, prefixes, m5.xlarge         per node        129 | needs  129000 | 3 x /20 holds 95 nodes: RUNS OUT (131072 addresses in all: 2 subnets of /16 at most)
  VPC CNI, secondary IPs, m5.4xlarge   per node        114 | needs  114000 | 3 x /20 holds 107 nodes: RUNS OUT (131072 addresses in all: 2 subnets of /16 at most)

GKE default Pod range /14: 1024 nodes at /24 per node
AKS: 5000 nodes need a Pod CIDR of /11
```

In the VPC CNI rows, the text in brackets is a total. A VPC subnet cannot be
larger than /16, so 131,072 addresses means two /16 subnets, not one /15. Each
Availability Zone's subnet also runs out on its own.

Read the four `match` lines first. They show that the script's formula agrees
with the table at the pinned commit. Only then are the plans worth reading.

The three sizes show where each plan breaks. At 10 nodes every plan fits. At
100 nodes every plan still fits, and the prefix plan on m5.xlarge holds 151
nodes. At 1000 nodes, every plan except the secondary-IP plan on m5.xlarge
runs out of room, and that plan cannot run at all, because 110 Pods per node
is more than the 58 that an m5.xlarge allows.

Three caveats apply to the table.

- The GKE rows assume you set max Pods per node to 30 and 50 for the small
  and medium sizes. At the default of 110, each node takes a /24 at every
  size.
- The per-node figure is the address block the node gets. It is not the Pod
  limit. A GKE Standard node gets a /24 by default, which is 256 addresses,
  but the default maximum is 110 Pods per node. The
  [GKE alias IP page][gke-alias-howto]
  gives the default /14 Pod range. The
  [flexible Pod CIDR page][gke-flex]
  gives the per-node table.
- AKS CNI Overlay allows up to 250 Pods per node, and up to 5,000 nodes per
  cluster. The two limits are independent and must not be multiplied. The
  lab's 256-address block per node is the /24 the overlay gives each node.
  The
  [overlay page][aks-overlay]
  sets out the limits.

For the VPC CNI rows, the formula and the limits come from the pinned table,
and the subnet rules come from the
[subnet sizing page][aws-subnet].
That page reserves the first four and the last IPv4 address of every subnet.

### Footprint and cleanup

**Step 16: the footprint, with the lab still running.** The script reads the
memory samples and asks Docker for the live stats of the emulator. It also
reads the image sizes and the host's memory pressure.

```bash
python3 -I peak.py mem.log
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}\t{{.PIDs}}' "$MOTO_C"
docker image inspect --format '{{.Size}} bytes on disk' "$MOTO_IMG" "$AWSCLI"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
```

<!-- gate: output -->
```text
moto memory: 16 samples, peak 175.8 MiB, last 175.8 MiB
```

<!-- gate: output -->
```text
NAME          MEM USAGE / LIMIT   CPU %     PIDS
p10-10-moto   175.9MiB / 512MiB   0.01%     1
```

<!-- gate: output -->
```text
106811827 bytes on disk
147345992 bytes on disk
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=4
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

The memory sampler took 16 samples, about one every 4 seconds: a 2-second
pause plus the time `docker stats` takes. Its peak was
175.8 MiB against a 512 MiB limit. The two images are 106,811,827 bytes and
147,345,992 bytes on disk. Both memory pressure figures are zero for the
averages shown. Use these numbers to check the budget on your own runner.
The peak is well under the 512 MiB limit.

The script then ends. Its last line says that the containers and the network
are removed on exit, so nothing is left running after the lab.

<!-- gate: output -->
```text
## done after 69 seconds: the containers and the network are removed on exit
```

## Cited, not run

The lab did not run these. Each one is a claim this chapter relies on, and the
emulator or the lab's design cannot check it. Read the source before you rely
on the result.

- **The real EKS Pod Identity agent, an association with a target role, and
  the 59-minute cache.** The chain was played with the AWS CLI against moto,
  not with the agent. See [Assign a target role to an EKS Pod Identity
  association][aws-pod-target].
- **Session tags and the external ID that Pod Identity sets.** Steps 9 and 13
  depend on these defaults. See [Pod Identity session tags][aws-pod-abac] and
  [the Pod Identity role][aws-pod-role].
- **An access entry for a principal in another account.** Only the `STANDARD`
  type may name one. See [creating access entries][aws-access-entries].
- **IRSA into another account, both options.** See [cross-account access with
  IRSA][aws-xacct].
- **Real SCP and RCP evaluation, and the AccessDenied message text.** Steps 6,
  10, 11 and 13 would produce access-denied errors in AWS, and moto evaluates
  no policy. The forms of the messages are in [Access denied
  troubleshooting][troubleshoot]. See the [SCP page][scp-docs] and the [RCP
  page][rcp].
- **The one-hour cap on chained sessions.** Step 12 depends on it. See [IAM
  roles terms and concepts][aws-chain].
- **The CloudTrail fields of a denied call.** The triage section reads them
  from the [userIdentity element][cloudtrail-useridentity-element]. Whether
  `sourceIdentity` appears on a denied event was not confirmed.
- **Control Tower, Account Factory and Account Factory for Terraform; the GCP
  enterprise foundations blueprint; Azure landing zones and their
  accelerators.** None was run. See [AFT getting started][aft], the [security
  foundations blueprint][gcp-security] and the [Azure landing zone
  page][azure-lz].
- **GCP organisation policies and cross-project service account
  impersonation; Azure management groups, Policy and managed identities
  across subscriptions.** See [restrict service accounts][gcp-restrict] and
  [management groups][azure-mg].
- **The effective-policy call.** Step 7 is an unimplemented call in moto. See
  [moto's Organizations page][moto-orgs].
- **moto's authorisation.** moto's authorisation is opt-in and "very basic".
  It does not check trust policies. See [moto's IAM page][moto-iam].
- **Real address exhaustion on a cluster.** The lab does arithmetic only, so
  no Pod went `Pending` and no `InsufficientCidrBlocks` error was produced. See
  [prefix mode on Linux][aws-prefix].
- **ENIConfig custom networking with a secondary CIDR.** See [custom
  networking][aws-custom], including its lower per-node Pod cap.
- **Pod IP sizing on each provider.** Step 15 uses the pinned VPC CNI table,
  the GKE per-node table and the AKS overlay limits. See the [GKE flexible Pod
  CIDR page][gke-flex], the [GKE alias IP page][gke-alias-howto] and the [AKS
  CNI Overlay page][aks-overlay].
- **Service ranges and node subnets.** Step 15 sizes the Pod ranges only.
  The GKE Services range, the AKS Service CIDR and the node subnets are
  cited, not computed. See the [GKE alias IP page][gke-alias], the [AKS CNI
  Overlay page][aks-overlay] and the [Azure Virtual Network
  FAQ][azure-vnet-faq].
- **Subnet reservations.** The five reserved addresses per subnet come from
  the [subnet sizing page][aws-subnet]. The lab does not create a subnet.
- **Private cluster endpoints and their DNS on EKS, GKE and AKS; PrivateLink,
  Private Service Connect and Azure Private Link.** The EKS modes are on
  [the cluster endpoint page][eks-endpoint], and the DNS of an endpoint
  service is on [the PrivateLink DNS names page][aws-pl-dns]. See [EKS private
  clusters][eks-private], [GKE private clusters][gke-private], [AKS private
  clusters][aks-private], [Private Service Connect][gcp-psc] and [Azure private
  endpoints][azure-pe].
- **Transit Gateway, GCP Shared VPC, Network Connectivity Center and Azure
  hub-and-spoke.** No source on the DNS that Shared VPC or Network
  Connectivity Center needs was used, so the decision table says so. See [Transit Gateway][aws-tgw], [Shared VPC][gcp-shared],
  [Network Connectivity Center][gcp-ncc] and [hub-spoke][azure-hubspoke].

For the identity side of the chain, see [Cloud identity][c10-03]. For the
address and endpoint side, see [Cloud networking][c10-04]. For the RBAC that
binds a ServiceAccount inside the cluster, see [the RBAC chapter][c05-01].

## How it works under the hood

This section covers three things: what happens on the AWS side when a Pod
asks for credentials, why the address plan is shaped the way it is, and what
the local emulator can and cannot show you. Read it before the production
notes, which assume these mechanics.

### How a role chain is evaluated

Pod Identity makes two AssumeRole calls and reads two trust policies. The
Pod Identity agent on the node makes the first call. It assumes the Pod
Identity role, which lives in the cluster's account. That role's trust policy
names the Pod Identity service principal, `pods.eks.amazonaws.com`, and allows
`sts:AssumeRole` and `sts:TagSession`. Both actions are needed, because the
session tags ride on every session.

The agent makes the second call with the first session's credentials. It
assumes the target role, which can live in any account. The target role's
trust policy checks the cluster, namespace and ServiceAccount with
`aws:RequestTag/eks-cluster-arn`, `aws:RequestTag/kubernetes-namespace` and
`aws:RequestTag/kubernetes-service-account`, as the [target role
page][aws-pod-target] shows. The same trust policy also uses `ArnEquals` on
`aws:PrincipalARN`, set to the Pod Identity role's ARN. The Pod Identity
session tags are transitive, so they reach the cross-account call and every
later session in the chain. A permissions policy can read one as
`${aws:PrincipalTag/KEY}`. When a tag in the assume request conflicts with a
tag on the role, the request's tag wins ([session tags][aws-pod-abac]).

So there are two trust policies with two different jobs. The Pod Identity
role's trust says which service may use the role at all. The association, not
the trust, binds that role to one namespace and one ServiceAccount. The target
role's trust says which Pod Identity role may come in, and which tags it must
present. A target trust that names only the account root, with no `ArnEquals`,
lets any principal in that account that holds `sts:AssumeRole` on the target
try the call. Test question 1 asks you why the condition matters.

Two timing rules follow from the chain. A Pod Identity role used alone caches
its credentials for up to six hours. With a target role the cache is 59
minutes. Changing an association does not reset the cache, so after a change
you recreate the Pods or wait for the cache to expire. The chain also has a
ceiling. A chained session lasts at most one hour, whatever the role's maximum
session duration is. If a call in the chain asks for a `DurationSeconds`
above one hour, AWS fails the call.

IRSA reaches another account in two ways: a second account trusts the
cluster's OIDC provider directly, or a chained AssumeRole runs through a
role in the cluster's account. This chapter builds the chain with Pod Identity
because the association keeps the binding to the namespace and ServiceAccount
in one place, and the chain is the same whichever account the target lives in.

### What an emulator proves

The lab uses moto 5.2.7 to stand in for the organisation, the accounts and the
role calls. moto answers with the shape of the AWS API. It does not decide
whether a request is allowed. Its IAM documentation says that authentication
and authorisation are opt-in, and that by default moto never performs any
authentication at all. Its Organizations support covers the calls the lab
makes, such as `create_organization`, `create_policy`, `attach_policy` and
`enable_policy_type`. It does not implement `describe_effective_policy`, and
step 7 shows the HTTP 500 it answers instead.

The chain steps show the gap. Step 10 sends the wrong namespace tag, and moto
still issues credentials. Step 11 skips the Pod Identity role altogether, and
moto accepts the admin session. Step 13 sends a wrong external ID, and moto
accepts that too. Step 12 asks a chained call for 12 hours. AWS caps a chained
session at one hour and fails the call, and moto 5.2.7 returned credentials for
the same request.

Use moto for structure. It shows you which calls exist, what a response
carries and how the output reads, and whether a command runs at all. Never
use it to test a policy. A trust policy is proved against real IAM, in a test
account, by a call that succeeds or fails for the right reason. When a call is
denied, AWS names the policy type that refused it. Read that name before you
change anything.

The emulator is cheap to keep running. Step 16 measured it with the lab still
up: a peak of 175.8 MiB against a 512 MiB limit, images of 106,811,827 and
147,345,992 bytes on disk, and memory pressure at 0.00 over 10, 60 and 300
seconds. The output is in [Footprint and cleanup](#footprint-and-cleanup).

### Where addresses go

Pod addresses come from one of two places. In an overlay design, Pods draw
from a private range that is not part of the node subnet. Each node gets a
fixed block from that range, and only the nodes take addresses from the
subnet. AKS CNI Overlay works this way. You give the Pod CIDR when you create
the cluster, and each node is assigned a /24 from it. That /24 is fixed. It
cannot be grown or shrunk later. A node holds 256 addresses whether it runs
ten Pods or 250.

In a flat design, Pods take addresses from the network itself. The VPC CNI
attaches secondary addresses to the node's network interfaces, and those
addresses come from the subnet. A VPC-native GKE cluster takes Pod addresses
from a secondary IPv4 range of the subnet, and each node receives an alias
block from that range. Here the Pod address is one of the network's own
addresses.

Either way, the block is the unit you plan. The GKE Standard table sizes each
node's block from its maximum Pods: 17 to 32 Pods gets a /26, 33 to 64 gets
a /25, and 65 to 128 gets a /24, which covers the default of 110. The fixed
block is where the waste comes from when density is low. The lab's plan step
runs three sizes. At medium size, 100 nodes at 50 Pods each make 5,000 Pods.
The AKS overlay reserves a /24 per node, which is 25,600 addresses for those
5,000 Pods. The GKE alias design needs 12,800 addresses at the same density,
because its block is a /25. The VPC rows need between 5,200 and 8,100
addresses, sized against three /20 subnets. [Part 3 of the
lab](#part-3-the-ip-plan) prints all three sizes.

The plan also counts how many whole nodes a range holds. For the VPC rows it
takes the range size, subtracts the five addresses AWS reserves in each
subnet, divides by the addresses each node needs, and rounds down. The first
four and the last address of every subnet are reserved, so five addresses come
off each subnet. For the Pod ranges with no subnet to subtract from, the
division alone gives the answer. A /16 holds 65,536 addresses, so it holds 256
nodes at a /24 each. That is why a /16 is too small for 1,000 nodes at 110
Pods, which test question 4 works through.

## Production notes

> **In production:** Run one organisation for the whole company, with the
> accounts grouped into OUs. Each organisation adds its own management
> account, its own break-glass path and its own policy set. An SCP or RCP
> cannot reach across two organisations, so a split means every control is
> written twice.

> **In production:** Keep one break-glass path that no SCP can cut off. SCPs
> do not affect the management account, so a bad SCP cannot lock out its
> principals ([SCP page][scp-docs]). Keep that path small, watched, and used
> by few people. Do not put workloads in the management account.

> **In production:** Roll an RCP out the way you roll out an SCP, and see
> [10.07 SCP design][scp-design] for that half. Two points are new here.
> Disabling a policy type detaches every policy of that type, so do not
> disable the SCP or RCP type on a live organisation to "reset" it. And test an
> RCP against the resource calls, since it restricts access by principals from
> outside the organisation. AWS says to review CloudTrail for Access Denied
> errors as you move a policy up ([RCP page][rcp]).

> **In production:** Keep one range table for the whole organisation. List
> every VPC and VNet range, every Pod range and every cluster in one file that
> people read before they allocate. An overlap breaks peering and transit.
> AKS requires that the overlay Pod CIDR not overlap the cluster subnet or any
> directly connected network, such as a peered VNet or a VPN.

> **In production:** Plan a way into every private cluster that does not need
> the public endpoint. An EKS private-only endpoint accepts API traffic only
> from the cluster's VPC or a connected network, and nodes need the private
> endpoint to register. The EKS interface endpoint is for the EKS API, not the
> Kubernetes API, so it does not replace the endpoint setting. A GKE
> cluster's DNS-based endpoint can be reached from clients with no public
> internet access through Private Service Connect or Cloud NAT. The internal IP
> endpoint is reached from the VPC or a connected network. An AKS private cluster uses a private endpoint in the
> node subnet and a private DNS zone. That zone is linked only to the nodes'
> VNet, so a hub network needs its own link, or a forwarder or Private
> Resolver in a VNet that is linked to the zone. Deleting the
> private endpoint breaks the cluster, so guard it the way you guard the
> cluster.

> **In production:** Alarm on the address space, not only on the nodes. Watch
> the free addresses left in each subnet and the share of each Pod range in
> use. A cluster that runs out of addresses fails when it scales, not when it
> is built, so the alarm is what gives you time to add a range. GKE's
> [network analyzer insight][gke-ip-util] is a starting point on Google Cloud.
> It flags a cluster whose Pod range use goes above 80%.

> **In production:** Recreate the Pods after a Pod Identity association
> change. The 59-minute cache is not reset when you edit the association, so
> Pods keep the old credentials until the cache expires or they are recreated.
> Make the association change and the Pod recreation one change, and check the
> Pods' identity afterwards.

> **In production:** Delete a cross-account access entry together with the
> principal it names. An access entry's principal cannot be changed after
> creation, and a principal recreated with the same ARN does not work, because
> its role ID differs. Retire the entry and its principal as one change, then
> create a new entry for any new principal. Only the `STANDARD` type may name a
> principal in another account, so a cross-account entry is always a
> `STANDARD` one.

## Quick Reference

Target role trust, the part that carries the security. Add `Effect` and
`Principal` as the AWS page shows for your setup:

```json
"Action": ["sts:AssumeRole", "sts:TagSession"],
"Condition": {
  "ArnEquals": {
    "aws:PrincipalARN":
      "arn:aws:iam::<cluster-account-id>:role/<pod-identity-role>"
  },
  "StringEquals": {
    "aws:RequestTag/eks-cluster-arn": "<cluster-arn>",
    "aws:RequestTag/kubernetes-namespace": "<namespace>",
    "aws:RequestTag/kubernetes-service-account": "<service-account>"
  }
}
```

The two formulas:

- Max Pods on a VPC CNI node: ENIs x (IPv4 per ENI - 1) + 2.
- Whole nodes a VPC subnet range holds: (range addresses - 5 per subnet) /
  addresses per node, rounded down. For a Pod range with no subnet, skip
  the 5.

The decision table:

| Need | Use | Why |
|------|-----|-----|
| Role in own account | Pod Identity, one role | Cache up to 6 hours |
| Role in another account | Pod Identity, target role | Cache 59 minutes |
| Cross-account access | `STANDARD` access entry | Others stay in-account |
| Private-only cluster | Private-only endpoint | Nodes need it to join |

The checklist:

- [ ] The target role's trust pins `aws:PrincipalARN` to the Pod Identity
  role, and does not rest on the account root alone.
- [ ] The target role's trust requires `sts:TagSession` and checks the
  cluster, namespace and ServiceAccount request tags.
- [ ] The Pod Identity role's trust names only `pods.eks.amazonaws.com`.
- [ ] Each cross-account access entry is `STANDARD`, and its principal is
  recorded with it.
- [ ] Each SCP or RCP was tried on a test OU before it reached production,
  and break-glass lives in the management account.
- [ ] Each cluster has a tested way in that does not need the public
  endpoint, and the address space is in one range table with an alarm.

## Test your understanding

**1. The target role's trust names the account root as principal, with an
`ArnEquals` condition on the Pod Identity role. What does the condition do,
and what changes without it?**

<details markdown="1">
<summary>Answer</summary>

`aws:PrincipalARN` pins the caller to the one Pod Identity role the agent
uses for this chain. Without it, any principal in the cluster's account that
held `sts:AssumeRole` on the target role could try the call, including roles
and users the Pod Identity association was never meant to bind. The tag
conditions would still apply to such a caller, but the tags are a second
check, not a replacement for naming the caller. The namespace and
ServiceAccount binding still comes from the association.

</details>

**2. Which access entry types may name a principal in another account?**

<details markdown="1">
<summary>Answer</summary>

Only `STANDARD`. For every other type, the principal's ARN must be in the
cluster's account. The type cannot be changed after creation, so pick it when
you create the entry.

</details>

**3. A Pod Identity role used alone caches for six hours. With a target role
the cache is 59 minutes. What happens if a chained call asks for more than an
hour, and what does editing the association do to a running Pod?**

<details markdown="1">
<summary>Answer</summary>

A chained session is capped at one hour, whatever the role's maximum session
duration is. If a call in the chain sets `DurationSeconds` above one hour, AWS
fails the call, so you cannot get a longer credential by asking for it. Editing
the association does not reset the cache, so a running Pod keeps its old
credentials until the 59 minutes pass or the Pod is recreated.

</details>

**4. You have 1,000 nodes at 110 Pods each. Which designs run out in a /16,
and why does prefix delegation not help?**

<details markdown="1">
<summary>Answer</summary>

The GKE alias design and the AKS overlay both run out. At 110 Pods a node
takes a /24, which is 256 addresses, so a /16 holds 256 nodes. Those 1,000
nodes need 256,000 addresses, which is one /14 (262,144 addresses). The
VPC CNI rows do not use a /16 in the plan. They are sized in three /20
subnets. The m5.xlarge secondary-IP design cannot run at 110 Pods at all,
because that instance allows 58. Prefix delegation does not fix this. It
changes the unit of allocation to /28 blocks, and the plan charges 129
addresses per node for the prefix design. That is more than the 110 Pods,
so the three /20 subnets hold 95 nodes. The fix is a larger range, not a
different allocation mode.

</details>

**5. You read "with an explicit deny in a resource control policy". Whose
account, whose policy, and what do you read first?**

<details markdown="1">
<summary>Answer</summary>

The account is the one that owns the resource being called, not the caller's
account. The policy is the RCP attached to that account or to an OU above
it. RCPs never grant, so the deny comes from a policy on the resource side.
Read the resource ARN in the message first, because it names the owning
account. Then read the RCPs that apply to that account, starting with the one
whose ARN the message gives, if it gives one. Do not start by editing the
caller's role, because an explicit deny is not overridden by any allow on the
caller side. The message names only one policy type, so a second deny of
another type can still be there.

</details>

**6. Why do moto steps 10 to 13 not prove that a trust policy works?**

<details markdown="1">
<summary>Answer</summary>

moto does not evaluate the trust policy by default. Step 10 issued credentials
for the wrong namespace tag, step 11 accepted an admin session without the Pod
Identity role, step 13 accepted a wrong external ID, and step 12 accepted a
chained duration AWS refuses. Each step shows that moto answers the call. None
shows that the policy would refuse the call. Proof needs a real IAM check in a
test account, where a denial names the policy that caused it.

</details>

**7. A private AKS cluster is reachable from its own VNet but a hub VNet
cannot resolve the API server's name. Why, and what are the fixes?**

<details markdown="1">
<summary>Answer</summary>

AKS creates the private DNS zone in the node resource group and links it only
to the VNet of the nodes. A hub or any other VNet that needs the name needs
a way in: link the zone to the hub, or run the forwarder or Azure DNS Private
Resolver in a VNet that is linked to the zone and point the other networks at
it. A forwarder in an unlinked VNet gets nothing back, because 168.63.129.16
resolves a private zone only for a linked VNet. Deleting the private
endpoint breaks the cluster, so do not treat it as a fix.

</details>

## Further reading

- [Pod Identity target roles][aws-pod-target]
- [Pod Identity session tags][aws-pod-abac]
- [Pod Identity role trust][aws-pod-role]
- [Cross-account access with IRSA][aws-xacct]
- [Access entries][aws-access-entries]
- [Access-denied messages][troubleshoot]
- [Service control policies][scp-docs]
- [Resource control policies][rcp]
- [Account structure for a Control Tower landing zone][ct-structure]
- [Account Factory for Terraform][aft]
- [Google Cloud resource hierarchy][gcp-hier]
- [Azure management groups][azure-mg]
- [EKS cluster endpoint access][eks-endpoint]
- [EKS private clusters][eks-private]
- [VPC subnet sizing][aws-subnet]
- [Prefix delegation on Linux][aws-prefix]
- [VPC CNI maximum Pods table, pinned commit][aws-cni-table]
- [VPC CNI README][aws-cni-readme]
- [How transit gateways work][aws-tgw-works]
- [GKE alias IP ranges][gke-alias]
- [GKE flexible Pod CIDR][gke-flex]
- [GKE private clusters][gke-private]
- [AKS CNI Overlay][aks-overlay]
- [Azure Virtual Network FAQ][azure-vnet-faq]
- [AKS private clusters][aks-private]
- [moto IAM][moto-iam]
- [moto Organizations][moto-orgs]

[aft]: https://docs.aws.amazon.com/controltower/latest/userguide/aft-getting-started.html
[aks-overlay]: https://learn.microsoft.com/en-us/azure/aks/concepts-network-azure-cni-overlay
[azure-vnet-faq]: https://learn.microsoft.com/en-us/azure/virtual-network/virtual-networks-faq
[aks-private]: https://learn.microsoft.com/en-us/azure/aks/private-clusters
[aws-access-entries]: https://docs.aws.amazon.com/eks/latest/userguide/creating-access-entries.html
[aws-chain]: https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_terms-and-concepts.html
[aws-cni-readme]: https://github.com/aws/amazon-vpc-cni-k8s/blob/master/README.md
[aws-cni-table]: https://github.com/aws/amazon-vpc-cni-k8s/blob/83507011cff98fa6f24441343e3dc2632d9f87a4/misc/eni-max-pods.txt
[aws-custom]: https://docs.aws.amazon.com/eks/latest/best-practices/custom-networking.html
[aws-gp]: https://docs.aws.amazon.com/ec2/latest/instancetypes/gp.html
[aws-increase]: https://docs.aws.amazon.com/eks/latest/userguide/cni-increase-ip-addresses.html
[aws-pod-abac]: https://docs.aws.amazon.com/eks/latest/userguide/pod-id-abac.html
[aws-pod-role]: https://docs.aws.amazon.com/eks/latest/userguide/pod-id-role.html
[aws-pod-target]: https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html
[aws-prefix]: https://docs.aws.amazon.com/eks/latest/best-practices/prefix-mode-linux.html
[aws-pl-dns]: https://docs.aws.amazon.com/vpc/latest/privatelink/manage-dns-names.html
[aws-privatelink]: https://docs.aws.amazon.com/vpc/latest/privatelink/what-is-privatelink.html
[aws-subnet]: https://docs.aws.amazon.com/vpc/latest/userguide/subnet-sizing.html
[aws-tgw]: https://docs.aws.amazon.com/vpc/latest/tgw/what-is-transit-gateway.html
[aws-tgw-works]: https://docs.aws.amazon.com/vpc/latest/tgw/how-transit-gateways-work.html
[aws-xacct]: https://docs.aws.amazon.com/eks/latest/userguide/cross-account-access.html
[azure-hubspoke]: https://learn.microsoft.com/en-us/azure/architecture/networking/architecture/hub-spoke
[azure-impl]: https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ready/landing-zone/implementation-options
[azure-lz]: https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ready/landing-zone/
[azure-mg]: https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ready/landing-zone/design-area/resource-org-management-groups
[azure-pe]: https://learn.microsoft.com/en-us/azure/private-link/private-endpoint-overview
[azure-uami]: https://learn.microsoft.com/en-us/azure/automation/add-user-assigned-identity
[baseline-readme]: ../examples/bookstore-platform/terraform-account-baseline/README.md
[c02-02]: ../02-networking/02-services.md#step-6c-the-address-plan
[c05-01]: ../05-security/01-authn-authz-rbac.md
[c05-09]: ../05-security/09-running-security-on-a-platform-team.md
[c10-03]: 03-cloud-identity.md
[c10-04]: 04-cloud-networking-and-load-balancing.md
[c10-07]: 07-iac-scanning-and-cloud-iam-guardrails.md
[c14-08]: ../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md
[c14-17]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[cloudtrail-record-contents]: https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-event-reference-record-contents.html
[cloudtrail-useridentity-element]: https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-event-reference-user-identity.html
[ct-structure]: https://docs.aws.amazon.com/prescriptive-guidance/latest/designing-control-tower-landing-zone/account-structure.html
[diagram-b-07]: 07-iac-scanning-and-cloud-iam-guardrails.md#diagram-b-iam-evaluation-in-the-order-aws-checks
[eks-endpoint]: https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html
[eks-endpoints]: https://docs.aws.amazon.com/eks/latest/userguide/vpc-interface-endpoints.html
[eks-private]: https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html
[gcp-blueprint]: https://github.com/terraform-google-modules/terraform-example-foundation
[gcp-constraints]: https://docs.cloud.google.com/resource-manager/docs/organization-policy/org-policy-constraints
[gcp-eval]: https://docs.cloud.google.com/organization-policy/hierarchy-evaluation
[gcp-hier]: https://docs.cloud.google.com/resource-manager/docs/cloud-platform-resource-hierarchy
[gcp-impersonate]: https://docs.cloud.google.com/iam/docs/impersonating-service-accounts
[gcp-ncc]: https://docs.cloud.google.com/network-connectivity/docs/network-connectivity-center/concepts/overview
[gcp-psc]: https://docs.cloud.google.com/vpc/docs/configure-private-service-connect-services
[gcp-restrict]: https://docs.cloud.google.com/organization-policy/restrict-service-accounts
[gcp-security]: https://docs.cloud.google.com/architecture/blueprints/security-foundations
[gcp-shared]: https://docs.cloud.google.com/vpc/docs/shared-vpc
[gke-alias]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/alias-ips
[gke-alias-howto]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/alias-ips
[gke-flex]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/flexible-pod-cidr
[gke-ip-util]: https://docs.cloud.google.com/network-intelligence-center/docs/network-analyzer/insights/kubernetes-engine/gke-ip-utilization
[gke-private]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/private-cluster-concept
[iam-order]: 07-iac-scanning-and-cloud-iam-guardrails.md#iam-evaluation-order
[diagram-a]: #diagram-a-where-clusters-sit-in-an-organisation
[lab-part-2]: #part-2-the-pod-identity-chain-and-the-calls-aws-would-deny
[target-trust]: #the-target-roles-trust
[lab-evidence]: ../examples/security-lab/evidence/10-10.txt
[lab-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50851918577
[lab-script]: ../examples/security-lab/labs/10-10.sh
[moto-iam]: https://docs.getmoto.org/en/latest/docs/iam.html
[moto-orgs]: https://docs.getmoto.org/en/latest/docs/services/organizations.html
[rcp]: https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_rcps.html
[scp-design]: 07-iac-scanning-and-cloud-iam-guardrails.md#scp-design
[scp-region]: https://github.com/aws-samples/service-control-policy-examples/blob/main/Region-controls/Deny-access-to-AWS-based-on-the-requested-AWS-region.json
[scp-docs]: https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html
[shared-vpc]: https://docs.cloud.google.com/vpc/docs/shared-vpc
[troubleshoot]: https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot_access-denied.html
