# Clusters as objects: Cluster API and ClusterClass

> Chapter 19.07 upgraded one cluster by hand, one kubeadm command at a time.
> Cluster API keeps the same steps as objects that a controller applies,
> retries and checks. This chapter builds a management cluster, lets it
> create a workload cluster, upgrades that cluster with one edit, and shows
> where the sensitive parts of the setup sit.

**Estimated time:** ~40 min read · ~25 min hands-on (the lab is scripted).
The recorded runner job took about 10 minutes, set-up included, on a
GitHub-hosted runner.

**Prerequisites:**

- [19.07][c1907]: the manual kubeadm upgrade this chapter turns into objects.
  Its skew policy applies here unchanged.
- [19.04][c1904]: node maintenance and failure, the drain and replace steps
  that a MachineDeployment performs for you.
- [10.02][c1002]: provisioning and infrastructure as code, with the Cluster
  API object table and diagram.
- [08.01][c0801]: the cluster lifecycle, including the Cluster API bullet.
- [10.08][c1008]: self-managed and bare-metal clusters, the reason a
  management cluster is the most sensitive one you run.
- [05.02][c0502]: the `restricted` Pod Security level that the workload
  cluster's default enforces.

**You'll know after this:**

- name the four provider types and the objects each one reconciles
- say which cluster holds the CA keys and kubeconfig Secrets, and why that
  cluster needs the most protection
- read a `Cluster` whose `spec.topology` drives the control plane and the
  workers
- explain what one change to `spec.topology.version` does, in order
- name the controls that protect the management cluster and the Docker
  socket it can reach
- say why a MachineHealthCheck without a brake can remove the whole fleet

<!-- tags: security, kubernetes, cluster-api, clusterclass, lifecycle,
     docker, capi, upgrades, pod-security -->

## Why this exists

Chapter 19.07 upgraded a kubeadm cluster by hand. You swapped the kubeadm
binary, checked the control plane, ran `kubeadm upgrade apply`, then moved
each node in turn. Chapter 19.04 did the same for a node that had to be
drained and replaced. Those steps are correct, and they are also a list you
run in order every time. A fleet of twenty clusters means twenty lists. A
worker that fails at 3 a.m. means one more list, run by whoever is on call.

Cluster API turns the list into objects. You declare the cluster you want:
its Kubernetes version, how many control plane and worker Machines it has,
and what each Machine looks like. Controllers compare that declaration with
what exists, make the change, and keep trying until the two agree. An
upgrade becomes an edit to one field. A replaced node becomes a Machine that
a controller deletes and creates again, with a retry if the first attempt
fails halfway.

This chapter does not repeat the object list from
[08.01][c0801], and it does not repeat the provisioning table from
[10.02][c1002]. Read those for the shape of the objects and the cloud
options. What follows covers the parts that run on this lab and the parts
that carry risk when you run Cluster API yourself.

## Mental model

Cluster API is a set of controllers that run inside a Kubernetes cluster,
and it manages other Kubernetes clusters. The cluster that runs the
controllers is the management cluster. The clusters it creates are workload
clusters. A workload cluster has no controllers of its own for this job. Its
machines are objects in the management cluster, and their state is reported
back there.

Three rules follow from that split:

- **The management cluster holds the keys.** It holds the objects, and it
  also holds every workload cluster's CA private key and its kubeconfig, as
  Secrets. Losing control of the management cluster means losing control of
  every cluster it built.
- **The workload cluster is what gets built.** Its control plane and workers
  are Machines. Their containers, VMs or bare-metal hosts are the
  infrastructure the provider creates.
- **Desired state is the only input.** You change the Cluster or its class.
  You do not change the Machines by hand, because the controllers own them
  and replace them to match the declaration.

### The management cluster and the workload cluster

The lab builds a management cluster on one kind node. It runs Kubernetes
v1.37.0, and its image is pinned by digest. Cluster API runs in that cluster
as several Deployments in their own namespaces. The workload cluster in the
lab is one control plane Machine and one worker Machine. Each Machine is a
Docker container on the same host, and the Docker provider also starts a load
balancer container in front of the control plane.

This chapter pins Cluster API v1.15.1, the latest stable release, published
on 2026-12-17. The API is v1beta2. v1beta1 has been deprecated since v1.11 and
stops being served in v1.16, due in April 2027, so write v1beta2 objects.

Cluster API v1.15.1 supports management clusters on Kubernetes v1.34.x to
v1.38.x and workload clusters on v1.32.x to v1.38.x. The management cluster
can therefore be newer than the workload it builds. The lab uses v1.37.0 for
the management node and v1.36.4 for the workload cluster, then moves the
workload to v1.37.0. Sources: [the versions page][versions] and the
[v1.15.1 release notes][rel1151].

The sensitivity is the point of the split. The management cluster is the
most sensitive cluster you run. Anyone who can read its Secrets can read
every workload cluster's CA key and admin kubeconfig. Anyone who can create
a `Cluster` in it can ask for new Machines, and the Docker provider runs
those Machines on a host that has a Docker socket. The threats table below
lists the controls, and [10.08][c1008] covers the self-managed and
bare-metal side of the same boundary.

### The provider types and the objects

Cluster API is split into four kinds of provider. Each one is a controller
with its own Deployment and its own CRDs.

- **Core.** The `cluster-api-controller` reconciles the generic objects:
  `Cluster`, `Machine`, `MachineSet`, `MachineDeployment` and
  `MachineHealthCheck`. It does not know which cloud or hypervisor is under
  the Machines.
- **Bootstrap.** The `kubeadm-bootstrap-controller` turns a Machine into
  the cloud-init style data that joins it to the cluster.
- **Control plane.** The `kubeadm-control-plane-controller` manages a
  `KubeadmControlPlane`. It creates control plane Machines, keeps the etcd
  members in step, and runs the rolling upgrade of the control plane.
- **Infrastructure.** The provider for one platform. It creates the real
  machine or container behind a Machine, and the load balancer in front of
  the control plane. For Docker, the object kinds are `DevCluster`,
  `DevMachine` and their templates.

The objects that the controllers reconcile are the ones in the lab:

- `Cluster` ties together one control plane and its workers, and carries the
  topology.
- `KubeadmControlPlane` describes the control plane Machines.
- `MachineDeployment` describes a set of worker Machines, and creates
  `MachineSet` objects for each revision of them.
- `MachineSet` keeps a number of `Machine` objects running.
- `Machine` is one node. Its infrastructure object, here a `DevMachine`, is
  the container or host that backs it.
- `MachineHealthCheck` decides when a Machine is unhealthy, and remediates
  it by deleting it so that the owning set creates a new one.

The [Cluster API concepts page][concepts] gives the full list and what each
object owns. The Docker provider is marked as development only in v1.15. The
[quick start][quickstart] says so. Use it to learn the objects on a laptop,
not to run production clusters.

### ClusterClass and the managed topology

Writing every object for every cluster does not scale. ClusterClass solves
that. A `ClusterClass` is a template of the whole cluster: the infrastructure
template, the control plane template, the bootstrap template for each worker
class, and the health checks. A `Cluster` then refers to the class and fills
in its own values.

The `Cluster` fills in its values under `spec.topology`. This fragment shows
the fields the lab uses. It is not a full object, so it has no `kind:` line,
and it is not applied as written. The full `Cluster` appears in the Hands-on.

```yaml
spec:
  topology:
    classRef:
      name: p19-08-class
    version: v1.36.4
    controlPlane:
      replicas: 1
    workers:
      machineDeployments:
        - class: default-worker
          name: md-0
          replicas: 1
    variables:
      - name: podSecurityStandard
        value: {enforce: restricted, audit: restricted, warn: restricted}
```

`spec.topology` is the one place you change the cluster's shape. The
controller reads it, renders the class's templates, and writes the
`KubeadmControlPlane`, the `MachineDeployment` and the infrastructure objects
for you. Editing those objects directly is overridden at the next
reconcile. The gate that enables this is `ClusterTopology`. It has been Beta
since v1.15 and is on by default. Before v1.15 it had to be switched on. The
[feature gates page][gates] lists the gate and the Alpha features that sit
next to it, such as `ClusterClassInlineTemplates`, which this chapter does
not use.

`variables` carry the values the class needs. A variable the class declares
as required must be set, or the server refuses the `Cluster`. The class can
also limit the values with a schema, such as an `enum`. The lab uses both to
make the workload cluster's Pod Security default a required choice, and to
bound the choice to `baseline` and `restricted`.

## Threats and controls

Each row is specific to Cluster API. The general rules for images, RBAC and
Pod Security are in the chapters the last column names.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| The management cluster is the most sensitive cluster, and it holds every workload cluster's CA key and admin kubeconfig as Secrets | Limit access to the management cluster's Secrets to the few people who run it. Treat `clusterctl move --to-directory` as a key export: it writes every Secret as a plain YAML file, the CA key included. Keep the directory under the same access rules as the Secret. | [10.08][c1008]; the lab's move step |
| The Docker provider mounts the host's Docker socket, and the socket is root on the host | Run the Docker provider only on a lab host. The provider's `capd-manager` runs privileged with a `hostPath` to the socket. The lab's class does not mount the socket into workload nodes, even though the upstream quick-start class does. | [Pod Security][c0502]; the class's `extraMounts` |
| Unpinned manifests and images: a floating tag can change the controllers under you | Download each release asset, check it against its published SHA-256, and pin each image by digest through clusterctl's `images:` block. The release manifest serves `capd-manager` from a staging registry, `gcr.io/k8s-staging-cluster-api`, so pin that image by digest as well. | [supply chain][c0503] |
| A workload cluster starts without a Pod Security default, or with a weak one | Make `podSecurityStandard` a required variable in the class and limit each field to `baseline` or `restricted` with an `enum`. A `Cluster` that omits the variable is refused, and so is one that asks for `privileged`. The workload API server then applies the level the class allows to every namespace that has no label. | [Pod Security][c0502]; the `restricted` baseline in [01.01][c0101] |
| A workload cluster's admin kubeconfig Secret authenticates as `kubernetes-admin` in `system:masters` | Do not hand the admin kubeconfig to any workload. Give each workload its own identity with the RBAC it needs. The lab gives the autoscaler a ServiceAccount token and a ClusterRole in the workload cluster, and shows what that identity cannot do (step 14). | [authn and RBAC][c0501] |
| The cluster-autoscaler, with the `clusterapi` provider, is a controller with write access to MachineDeployments | A namespaced Role is not enough for the provider: it needs cluster-wide reads on some kinds. Scope the grant to the kinds it uses, give it a Pod identity of its own in the management cluster, and a ServiceAccount token, not the admin kubeconfig, in the workload cluster. | [autoscaling triage][c0404] |
| A MachineHealthCheck with no brake can delete the whole fleet at once | Set `remediation.triggerIf.unhealthyLessThanOrEqualTo` below 100 percent, for a set of several Machines. The default is 100 percent, so with no setting the check remediates every unhealthy Machine. | [healthchecking][hc] |
| One edit to a shared ClusterClass rolls Machines in every Cluster that uses it | Prefer a new, versioned ClusterClass and rebase one Cluster at a time, so the change reaches the fleet in steps. Edit a class in place only when you want every Cluster to move now. Cited, not run. | [change a ClusterClass][change-cc] |
| A v1beta1 manifest that works today stops being served | Write v1beta2 objects. v1beta1 is deprecated from v1.11 and is not served from v1.16 (April 2027). | [19.07][c1907] for the same audit on Kubernetes APIs |

## Diagrams

### Diagram A: a management cluster and the workload cluster it builds

The chart shows the lab on one host. The management node runs the four
controllers and cert-manager. The Docker engine runs the workload Machines
and their load balancer as containers beside it.

```mermaid
flowchart TB
    subgraph host["Lab host: Docker engine"]
        subgraph mgmt["Management node (kind, v1.37.0)"]
            core["cluster-api-controller<br/>core"]
            boot["kubeadm bootstrap<br/>controller"]
            cp["kubeadm control plane<br/>controller"]
            capd["capd-manager<br/>infrastructure, privileged"]
            cm["cert-manager"]
            objs[("Cluster, KubeadmControlPlane,<br/>MachineDeployment, Machine,<br/>DevMachine, MachineHealthCheck")]
        end
        subgraph wl["Workload cluster (v1.36.4)"]
            cpm["control plane Machine<br/>container"]
            wm["worker Machine<br/>container"]
        end
        lb["load balancer container<br/>in front of the control plane"]
    end
    core --> objs
    boot --> objs
    cp --> objs
    capd --> objs
    cm -. "webhook certificates" .-> core
    capd -- "creates and deletes" --> cpm
    capd -- "creates and deletes" --> wm
    capd -- "creates" --> lb
    lb --> cpm
```

The arrows go from a controller to the objects it reconciles. The dotted
line from cert-manager shows its job: it issues the certificates for the
controllers' webhooks, not for the workload cluster. The workload cluster's
CA keys are in Secrets in the management cluster, and the chart leaves them
out to keep it short.

### Diagram B: what one edit of spec.topology.version changes

One change to `spec.topology.version`, from v1.36.4 to v1.37.0, does the work
in the order below. The control plane moves first. Cluster API does not
upgrade workers ahead of the control plane, and the
[upgrade guide][upgrades] describes that order.

```mermaid
flowchart TD
    A["1. Edit spec.topology.version"] --> B["2. Topology controller patches<br/>the KubeadmControlPlane; the<br/>MachineDeployment follows once the<br/>control plane is on the new version"]
    B --> C["3. KCP surges a new control plane<br/>Machine (maxSurge 1)"]
    C --> D["4. New Machine Running; old one deleted"]
    D --> E["5. MachineDeployment replaces its worker<br/>(lab sets maxSurge 0)"]
    E --> F["6. New worker Machine Running<br/>Cluster at v1.37.0"]
```

Steps 1 and 2 are one edit to the `Cluster`. Steps 3 and 4 are the control
plane roll. Steps 5 and 6 are the worker roll, which starts only after the
control plane is on the new version. The `maxSurge` values are the rollout
settings the class carries. A surge of 1 on a one-replica control plane
means a second control plane Machine exists for a while, so the cluster
briefly runs two of them. A surge of 0 on the worker means the old worker
goes first, and the workload loses that capacity until its replacement is
Ready.

The steps and their order come from the lifecycle guide. The skew rules that
say which versions may sit together are the same as the manual upgrade in
[19.07][c1907], so this chapter does not restate them.

## Hands-on: a workload cluster from a ClusterClass

**Run it with its script.** The blocks below show what
[labs/19-08.sh](../examples/security-lab/labs/19-08.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/19-08.sh`.

In this lab you run a management cluster with Cluster API and the Docker
provider. From one ClusterClass it creates a workload cluster. The class is
the template: it names the control plane, the workers and the Pod Security
default that every cluster made from it inherits, within limits the class
sets. The Docker provider is for development only, as the
[quick start][quickstart] says. The steps below cover the parts that carry
security: the one namespace that needs privilege, two Clusters the class
refuses, a privileged Pod that the workload cluster refuses, and an
autoscaler that gets an identity of its own.

Some manifests are not shown in full, and the script
[labs/19-08.sh][labs-19-08-sh] holds them. The ClusterClass and its five
templates are about 120 lines of YAML, so step 5 shows the ClusterClass as a
skeleton fragment and the templates by their output; the script writes them as
`class.yaml`, and the lab applies that file. `kindnet.yaml` (step 8) is cut
from the node image by one command, which the step shows.
`cluster-no-variable.yaml` and `cluster-privileged.yaml` (step 6) are the
Cluster with one change each. `privileged-pod.yaml` (step 9) is a Pod that is
refused, so the step shows only the one field that matters. Every other
manifest the lab applies is shown in full where it is used: the Cluster in
step 6, the autoscaler's identity and the autoscaler in step 14 and the demo
workload in step 16.

### Lab header

- **Tier A.** kind runs on your machine. The harness gave this lab no cluster
  (`cluster=none`), so the script makes its own management cluster,
  `p19-08-mgmt`. The transcript header's "kind cluster of 0 nodes" line is
  generic and does not describe this lab.
- **Versions.** Cluster API and clusterctl v1.15.1, cert-manager v1.21.3, kind
  v0.33.0, kubectl v1.37.2, management node v1.37.0, workload node v1.36.4
  (the upgrade step later in the lab moves it to v1.37.0) and
  cluster-autoscaler v1.37.0.
- **Recorded on** a GitHub-hosted runner: Ubuntu 26.04.1, 4 vCPU, 16 GiB,
  Docker 29.4.2. The run is [50450818884][50450818884].
- **Files.** The script is [labs/19-08.sh][labs-19-08-sh]. Its recorded output
  is [evidence/19-08.txt][evidence-19-08-txt].
- **Memory.** The lab's containers peaked at 2,354 MiB, about 2.3 GiB, across
  five containers during the version bump, when the control plane surges a
  second Machine. With both clusters up they peaked at 1,827 MiB, and memory
  pressure (PSI) stayed at `some avg10=0.00`. The script header asks for about
  4.6 GiB of free memory. That figure is twice the measured peak, taken as
  headroom for the host. The script does not check it.
- **Cleanup.** The script removes everything it names `p19-08-` when it exits.
- **Safety.** A kind node and a Cluster API Docker machine are containers that
  share your kernel. The management cluster mounts the Docker socket, so it
  can start containers on the host. Run this lab only on a machine you own,
  with a local engine. The script refuses a remote `DOCKER_HOST` or a remote
  Docker context.
- **What did not work the first time.** Six problems came up while the lab
  was built and reviewed. Each one is fixed in the script, and each explains
  why a step looks the way it does.
  - A variable declared `required: false` rendered `<no value>` in the
    generated admission file, and the workload kube-apiserver crash-looped.
    This came from a local prototype, not the recorded run. The class now
    marks the variable required, which is why step 6 refuses a Cluster that
    omits it.
  - A required variable was not enough. Its three fields were plain strings,
    so a Cluster could still ask for `privileged`. The class now limits each
    field with an `enum`, and step 6 shows that refusal as well.
  - The first version of the lab gave the autoscaler the workload cluster's
    admin kubeconfig, which broke the chapter's own rule. It now gets a
    ServiceAccount token and a ClusterRole of its own (step 14).
  - The autoscaler's Role, limited to the Cluster's namespace, was too narrow.
    Its machinepools informer lists cluster-wide, so the list was forbidden,
    and with the Docker provider it also needed `devmachinetemplates` and
    `selfsubjectaccessreviews`. This also came from the local prototype.
  - `clusterctl move --to-directory` needs the directory to exist. This
    failed in an earlier attempt, which is not recorded here.
  - A Cluster applied before its ClusterClass had reconciled stayed Pending
    for seven minutes, and the server-side dry run of the refused Cluster was
    admitted with a warning instead of refused (a cancelled attempt that is
    not recorded here).
    The script now applies the templates first and waits for the class to
    show `VARIABLES READY True`.

### Step 1: Tools at pinned releases, checked against published SHA-256

The script downloads each binary and manifest from its GitHub release and
checks it against the SHA-256 digest that GitHub publishes for that asset. The
release publishes no checksums file, so the digests are the ones GitHub shows
for each asset on the release page. They are written into the script. The
helpers `fetch` and `provider_file` are defined in `labs/19-08.sh`. Each file
prints a
`verified` line with the first twelve characters of its digest. The first line
also runs the binary, so you see its version at the same time. A file that
fails its check is deleted, and the script stops before `clusterctl init` can
read it.

```bash
fetch "https://github.com/kubernetes-sigs/cluster-api/releases/download/v1.15.1/clusterctl-linux-amd64" "861c8f60bf400fe1a809ea055cbeff8684d842675df43146d540b15cf4c8591b" bin/clusterctl && chmod +x bin/clusterctl && clusterctl version -o short
```

<!-- gate: output -->
```
verified clusterctl sha256:861c8f60bf40
v1.15.1
```

```bash
provider_file cluster-api core-components.yaml 5e071a7813d8243614c34ff5d060d95b844edc20703b356696d175350c488966
```

<!-- gate: output -->
```
verified core-components.yaml sha256:5e071a7813d8
```

```bash
provider_file bootstrap-kubeadm bootstrap-components.yaml 5a8fc5d650ade99232f05e8613652dd3c49880328e86bcd4c986dd8196487d3d
```

<!-- gate: output -->
```
verified bootstrap-components.yaml sha256:5a8fc5d650ad
```

```bash
provider_file control-plane-kubeadm control-plane-components.yaml 9967f212812a55d444c3109e7ab44bb8649c06dc77236ba061c59840e74d09b1
```

<!-- gate: output -->
```
verified control-plane-components.yaml sha256:9967f212812a
```

```bash
provider_file infrastructure-docker infrastructure-components-development.yaml 2db37d8180d3fb7943576af4c44b0350c3cb09ec5bc5aaf4288f1112801facc2
```

<!-- gate: output -->
```
verified infrastructure-components-development.yaml sha256:2db37d8180d3
```

The four providers share one `metadata.yaml`, so the script checks it once for
each provider.

```bash
for p in cluster-api bootstrap-kubeadm control-plane-kubeadm infrastructure-docker; do provider_file $p metadata.yaml 82a36f78f0e16b547b23de41e2bceb0e8349de5188ec9eb5f7780b5d8cb5177d; done | sort | uniq -c
```

<!-- gate: output -->
```
      4 verified metadata.yaml sha256:82a36f78f0e1
```

```bash
fetch https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74 overrides/cert-manager/v1.21.3/cert-manager.yaml
```

<!-- gate: output -->
```
verified cert-manager.yaml sha256:c04a51295add
```

Then check the versions of the other tools on the machine.

```bash
kind version; kubectl version --client | head -1; docker version --format 'Docker engine {{.Server.Version}}'; jq --version
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
Docker engine 29.4.2
jq-1.8.1
```

### Steps 2 and 3: The management cluster, and clusterctl init

The management cluster is one kind node. Its config mounts the host's Docker
socket, because the Docker provider creates the workload nodes through that
socket. It also sets etcd's `unsafe-no-fsync` flag. That flag skips fsync, so
etcd can report a write as done before the data reaches the disk. This makes
the lab faster, and it makes a crash lose data. It is for the lab only. Never
set it on a cluster that keeps anything. The grep below shows the two settings
in the config the script writes as `mgmt-kind.yaml`.

```bash
grep -n -B1 -A1 'docker.sock\|unsafe-no-fsync' mgmt-kind.yaml
```

<!-- gate: output -->
```
11-      # The Docker provider's controller drives the host's Docker engine through this socket.
12:      - hostPath: /var/run/docker.sock
13:        containerPath: /var/run/docker.sock
14-    kubeadmConfigPatches:
--
20-            extraArgs:
21:              - name: unsafe-no-fsync
22-                value: "true"
```

Create the cluster with the config, then wait for it to be ready. The
command keeps the last three lines of kind's output.

```bash
kind create cluster --config mgmt-kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | grep -v '^ *$' | tail -3
```

<!-- gate: output -->
```
You can now use your cluster with:
kubectl cluster-info --context kind-p19-08-mgmt --kubeconfig /tmp/tmp.dMfUhdrqvy/mgmt.kubeconfig
Thanks for using kind! 😊
```

The script sets its own kubeconfig, so it never touches your default one. The
path above is the runner's temporary file.

Next, install the providers. The `clusterctl.yaml` config does three things.
Its `overridesFolder` points clusterctl at the verified files from step 1, so
it installs those files and not whatever the provider repositories serve now.
Its `cert-manager` block names the verified cert-manager file. Its `images`
block pins each provider image to a tag and a digest, which the output of step
4 shows. The configuration keys are in the [clusterctl configuration
reference][clusterctl-configuration].

The digests in the `images` block are what pins each image. The script's
`clusterctl.yaml` has one entry per provider and one per cert-manager image;
this fragment shows the shape, with one provider and one cert-manager entry.
`<tmp>` stands for the script's temporary directory. A `tag` that ends in
`@sha256:...` makes clusterctl write `registry/name:tag@sha256:...` into the
manifest. The load balancer image that CAPD runs in front of the control plane
is pinned the same way, by digest, through `loadBalancer.imageTag` in the
class's `DevClusterTemplate` (step 5).

```yaml
overridesFolder: <tmp>/overrides
cert-manager:
  url: <tmp>/overrides/cert-manager/v1.21.3/cert-manager.yaml
  version: v1.21.3
images:
  infrastructure-docker:
    tag: v1.15.1@sha256:936ff90df1907450aa9be1e402177e1de88f0b9203eba72ae5b63efb515bf749
  cert-manager/cert-manager-controller:
    tag: v1.21.3@sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
```

```bash
clusterctl init --config clusterctl.yaml --core cluster-api:v1.15.1 --bootstrap kubeadm:v1.15.1 --control-plane kubeadm:v1.15.1 --infrastructure docker:v1.15.1 --wait-providers
```

<!-- gate: output -->
```
Fetching providers
Using override="core-components.yaml" provider="cluster-api" version="v1.15.1"
Using override="bootstrap-components.yaml" provider="bootstrap-kubeadm" version="v1.15.1"
Using override="control-plane-components.yaml" provider="control-plane-kubeadm" version="v1.15.1"
Using override="infrastructure-components-development.yaml" provider="infrastructure-docker" version="v1.15.1"
Using override="cert-manager.yaml" provider="cert-manager" version="v1.21.3"
Installing cert-manager version="v1.21.3"
Waiting for cert-manager to be available...
Installing provider="cluster-api" version="v1.15.1" targetNamespace="capi-system"
Installing provider="bootstrap-kubeadm" version="v1.15.1" targetNamespace="capi-kubeadm-bootstrap-system"
Installing provider="control-plane-kubeadm" version="v1.15.1" targetNamespace="capi-kubeadm-control-plane-system"
Installing provider="infrastructure-docker" version="v1.15.1" targetNamespace="capd-system"
Waiting for providers to be available...

Your management cluster has been initialized successfully!

You can now create your first workload cluster by running the following:

  clusterctl generate cluster [name] --kubernetes-version [version] | kubectl apply -f -
```

### Step 4: What init installed, and the one privileged namespace

Init created one namespace per provider, plus one for cert-manager. Only one
of them needs privilege. `capd-system` arrives from the provider manifest with
its `enforce` label set to `privileged`. The Docker provider's controller,
`capd-manager`, runs privileged and mounts the Docker socket as a host path,
so its namespace has to allow that. The other namespaces carry no `enforce`
label as they arrive, so they admit under the cluster default, which is
`restricted`. The
lab's kind config sets that default, as [00.07][c0007] explains.

```bash
kubectl get ns -L pod-security.kubernetes.io/enforce | grep -E '^(NAME|cert-manager|capi|capd)'
```

<!-- gate: output -->
```
NAME                                STATUS   AGE   ENFORCE
capd-system                         Active   6s    privileged
capi-kubeadm-bootstrap-system       Active   8s
capi-kubeadm-control-plane-system   Active   7s
capi-system                         Active   9s
cert-manager                        Active   20s
```

The exception should stay as narrow as it can. The label below sets `enforce`
to `privileged` and leaves `audit` and `warn` at `restricted`. Any Pod in that
namespace that breaks `restricted` is still reported. The exception is also
one entry in the registry, `security/namespace-exceptions.yaml`, under
`capd-system`, and that entry names this chapter.

```bash
kubectl label ns capd-system pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite
```

<!-- gate: output -->
```
namespace/capd-system labeled
```

The other four namespaces admit their Pods under the cluster default only. The
default is the last line of defence, so give each namespace its own labels
too, at the lowest level that works. These four run unprivileged, so they get
`restricted` for `enforce`, `audit` and `warn`. Their Pods already run under
that default, so the labels change nothing today. They keep the level if the
cluster default is ever relaxed:

```bash
kubectl label ns capi-system capi-kubeadm-bootstrap-system capi-kubeadm-control-plane-system cert-manager pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite
```

<!-- gate: output -->
```
namespace/capi-system labeled
namespace/capi-kubeadm-bootstrap-system labeled
namespace/capi-kubeadm-control-plane-system labeled
namespace/cert-manager labeled
```

Read the labels back. Only `capd-system` enforces `privileged`, and all five
namespaces audit and warn at `restricted`:

```bash
kubectl get ns -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/audit,pod-security.kubernetes.io/warn | grep -E '^(NAME|cert-manager|capi|capd)'
```

<!-- gate: output -->
```
NAME                                STATUS   AGE   ENFORCE      AUDIT        WARN
capd-system                         Active   6s    privileged   restricted   restricted
capi-kubeadm-bootstrap-system       Active   8s    restricted   restricted   restricted
capi-kubeadm-control-plane-system   Active   7s    restricted   restricted   restricted
capi-system                         Active   9s    restricted   restricted   restricted
cert-manager                        Active   20s   restricted   restricted   restricted
```

The next command lists each Pod's images. The `sed` at the end shortens each
digest to twelve characters, so every line reads as
`registry/name:tag@sha256`. Pinning the digest is what keeps the image that
runs the same as the one that was verified.

```bash
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.spec.containers[*].image}{"\n"}{end}' | grep -E '^(cert-manager|capi|capd)' | sed -E 's#sha256:([0-9a-f]{12})[0-9a-f]*#sha256:\1...#'
```

<!-- gate: output -->
```
capd-system gcr.io/k8s-staging-cluster-api/capd-manager:v1.15.1@sha256:936ff90df190...
capi-kubeadm-bootstrap-system registry.k8s.io/cluster-api/kubeadm-bootstrap-controller:v1.15.1@sha256:1fc575e7c4fe...
capi-kubeadm-control-plane-system registry.k8s.io/cluster-api/kubeadm-control-plane-controller:v1.15.1@sha256:84959598f053...
capi-system registry.k8s.io/cluster-api/cluster-api-controller:v1.15.1@sha256:ce29836df2f1...
cert-manager quay.io/jetstack/cert-manager-controller:v1.21.3@sha256:9f4f96a33c77...
cert-manager quay.io/jetstack/cert-manager-cainjector:v1.21.3@sha256:083d0e906f8e...
cert-manager quay.io/jetstack/cert-manager-webhook:v1.21.3@sha256:055ac8e9de6a...
```

Init installs 24 CRDs whose API group ends in `cluster.x-k8s.io`. The count
includes the provider groups, such as `bootstrap.cluster.x-k8s.io` and
`infrastructure.cluster.x-k8s.io`. Eight of them are in the core group,
`cluster.x-k8s.io` itself, and the second command counts those. The third
lists their names. The section uses six of the eight. The lab creates no
`machinedrainrules` and no `machinepools`.

```bash
kubectl get crd -o name | grep -c 'cluster.x-k8s.io'
```

<!-- gate: output -->
```
24
```

```bash
kubectl get crd -o name | grep -cE '/[a-z]+\.cluster\.x-k8s\.io$'
```

<!-- gate: output -->
```
8
```

```bash
kubectl api-resources --api-group=cluster.x-k8s.io --no-headers | awk '{print $1}' | tr '\n' ' '; echo
```

<!-- gate: output -->
```
clusterclasses clusters machinedeployments machinedrainrules machinehealthchecks machinepools machines machinesets 
```

### Step 5: The ClusterClass and its templates

The workload cluster gets its own namespace. Label it `restricted` at all
three modes, so every Pod in it is held to the guide's baseline.

```bash
kubectl create namespace p19-08-clusters
```

<!-- gate: output -->
```
namespace/p19-08-clusters created
```

```bash
kubectl label namespace p19-08-clusters pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

<!-- gate: output -->
```
namespace/p19-08-clusters labeled
```

The class is one ClusterClass plus the five templates it refers to: a
DevClusterTemplate, a KubeadmControlPlaneTemplate, two DevMachineTemplates
(one for the control plane, one for the workers) and a KubeadmConfigTemplate
for the workers. The class declares the `podSecurityStandard` variable as
required, and limits each of its three fields to `baseline` or `restricted`
with an `enum`. A patch writes that variable's value into
`/etc/kubernetes/kube-apiserver-admission-pss.yaml` on the control plane. The
workload API server's default level therefore comes from the class: whoever
writes a Cluster has to choose a level, and can choose only one the class
allows. The class also sets a health check, which a later step uses to
replace a broken worker.

The templates and the class are long, so this chapter shows the class as a
skeleton and the templates by their output. This is a fragment, with no
`kind:` line, and it is not applied as written. It keeps the fields the text
above names: the template references, the class's health check, the required
variable and the patch that writes the admission file. The full objects are
in [labs/19-08.sh][labs-19-08-sh], in the `class.yaml` heredoc.

```yaml
spec:
  controlPlane:
    templateRef: {kind: KubeadmControlPlaneTemplate, name: p19-08-control-plane}
    machineInfrastructure:
      templateRef: {kind: DevMachineTemplate, name: p19-08-control-plane}
    healthCheck:
      checks:
        unhealthyNodeConditions:
          - {type: Ready, status: Unknown, timeoutSeconds: 300}
          - {type: Ready, status: "False", timeoutSeconds: 300}
  infrastructure:
    templateRef: {kind: DevClusterTemplate, name: p19-08-cluster}
  workers:
    machineDeployments:
      - class: default-worker
        # bootstrap, infrastructure and healthCheck, as above
  variables:
    - name: podSecurityStandard
      required: true   # a Cluster without it is refused (step 6)
      schema:
        openAPIV3Schema:
          type: object
          properties:
            # a value other than these two is refused (step 6)
            enforce: {type: string, enum: [baseline, restricted], default: restricted}
            audit: {type: string, enum: [baseline, restricted], default: restricted}
            warn: {type: string, enum: [baseline, restricted], default: restricted}
  patches:
    - name: podSecurityStandard
      # writes /etc/kubernetes/kube-apiserver-admission-pss.yaml on the
      # control plane and points the API server at it. The file sets the
      # three defaults from the variable, and one exemption:
      #   exemptions: {usernames: [], runtimeClasses: [], namespaces: [kube-system]}
```

Apply the templates first and the class last. Wait until the class reports
`VARIABLES READY True` before you create a Cluster. The admission webhook
warns when a Cluster refers to a class that has not reconciled ("this
ClusterClass hasn't been successfully reconciled"), and an earlier attempt,
which is not recorded here, left such a Cluster Pending for seven minutes.

```bash
kubectl apply -f class.yaml
```

<!-- gate: output -->
```
devclustertemplate.infrastructure.cluster.x-k8s.io/p19-08-cluster created
kubeadmcontrolplanetemplate.controlplane.cluster.x-k8s.io/p19-08-control-plane created
devmachinetemplate.infrastructure.cluster.x-k8s.io/p19-08-control-plane created
devmachinetemplate.infrastructure.cluster.x-k8s.io/p19-08-worker created
kubeadmconfigtemplate.bootstrap.cluster.x-k8s.io/p19-08-worker created
clusterclass.cluster.x-k8s.io/p19-08-class created
```

```bash
kubectl -n p19-08-clusters get clusterclass,kubeadmcontrolplanetemplate,devclustertemplate,devmachinetemplate,kubeadmconfigtemplate
```

<!-- gate: output -->
```
NAME                                         VARIABLES READY   AGE
clusterclass.cluster.x-k8s.io/p19-08-class   True              3s

NAME                                                                             CLUSTERCLASS   AGE
kubeadmcontrolplanetemplate.controlplane.cluster.x-k8s.io/p19-08-control-plane   p19-08-class   3s

NAME                                                                AGE
devclustertemplate.infrastructure.cluster.x-k8s.io/p19-08-cluster   3s

NAME                                                                      AGE
devmachinetemplate.infrastructure.cluster.x-k8s.io/p19-08-control-plane   3s
devmachinetemplate.infrastructure.cluster.x-k8s.io/p19-08-worker          3s

NAME                                                             CLUSTERCLASS   CLUSTER   AGE
kubeadmconfigtemplate.bootstrap.cluster.x-k8s.io/p19-08-worker   p19-08-class             3s
```

### Step 6: A Cluster, and two Clusters the class refuses

The lab has three Cluster manifests. The one that works is `cluster.yaml`. It
asks for Kubernetes v1.36.4, one control plane Machine and one worker, and it
sets the `podSecurityStandard` variable that the class requires. The
topology is the whole of the cluster's shape: there is no infrastructure
detail in it, because the class holds that.

```yaml
apiVersion: cluster.x-k8s.io/v1beta2
kind: Cluster
metadata:
  name: p19-08-wl
  namespace: p19-08-clusters
spec:
  clusterNetwork:
    services:
      cidrBlocks: ["10.128.0.0/12"]
    pods:
      cidrBlocks: ["192.168.0.0/16"]
    serviceDomain: cluster.local
  topology:
    classRef:
      name: p19-08-class
    version: v1.36.4
    variables:
      - name: podSecurityStandard
        value: {enforce: restricted, audit: restricted, warn: restricted}
    controlPlane:
      replicas: 1
    workers:
      machineDeployments:
        - class: default-worker
          name: md-0
          replicas: 1
```

The second manifest, `cluster-no-variable.yaml`, is the same Cluster without
the `variables` block. The third, `cluster-privileged.yaml`, is the same
Cluster with `enforce: privileged` in the variable. Both are deliberate
actions in this step. The server's dry run refuses each, so nothing is
created. The first is refused because the variable is required. The second
sets the variable, so only the `enum` can refuse it.

```bash
kubectl apply --dry-run=server -f cluster-no-variable.yaml
kubectl apply --dry-run=server -f cluster-privileged.yaml
```

<!-- gate: output -->
```
The Cluster "p19-08-wl" is invalid: spec.topology.variables: Required value: required variable "podSecurityStandard" must be set
# ...
The Cluster "p19-08-wl" is invalid: spec.topology.variables[podSecurityStandard].value.enforce: Unsupported value: "{\"audit\":\"restricted\",\"enforce\":\"privileged\",\"warn\":\"restricted\"}": supported values: "baseline", "restricted"
```

A Cluster author can now choose `baseline` or `restricted`, and cannot weaken
the default below `baseline`.

Now apply the Cluster that sets the variable. The control plane was available
81 seconds after the apply.

```bash
kubectl apply -f cluster.yaml
```

<!-- gate: output -->
```
cluster.cluster.x-k8s.io/p19-08-wl created

control plane available after 81s
```

`clusterctl describe` shows the tree the class built: one DevCluster, one
KubeadmControlPlane with its Machine, and one MachineDeployment with its
Machine. The Machines are still NotReady at this point, because the cluster
has no CNI yet (step 8).

```bash
clusterctl describe cluster p19-08-wl -n p19-08-clusters | cut -c1-140 | sed 's/ *$//'
```

<!-- gate: output -->
```
NAME                                                                     REPLICAS AVAILABLE READY UP TO DATE STATUS REASON        SINCE MESS
Cluster p19-08-clusters/p19-08-wl, v1.36.4                               2/2      0         0     2          False  NotAvailable  79s   * Wo
│                                                                                                                                         *
│
├─DevCluster p19-08-clusters/p19-08-wl-mdsb9                                                                 True   Ready         73s
├─KubeadmControlPlane p19-08-clusters/p19-08-wl-dsj4l, v1.36.4           1/1      0         0     1          True   Available     1s
│ └─Machine p19-08-clusters/p19-08-wl-dsj4l-zrftm, v1.36.4               1        0         0     1          False  NotReady      2s    * No
│                                                                                                                                         *
│
└─Workers
  └─MachineDeployment p19-08-clusters/p19-08-wl-md-0-qj89c, v1.36.4      1/1      0         0     1          False  NotAvailable  76s   0 av
    │                                                                                                                                   is 1
    └─Machine p19-08-clusters/p19-08-wl-md-0-qj89c-p8gpp-lfdbc, v1.36.4  1        0         0     1          False  NotReady      59s   * In
                                                                                                                                          *
                                                                                                                                          *
                                                                                                                                          *
                                                                                                                                          *
                                                                                                                                        * No
```

```bash
kubectl -n p19-08-clusters get cluster,kubeadmcontrolplane,machinedeployment,machineset,machine
```

<!-- gate: output -->
```
NAME                                 CLUSTERCLASS   AVAILABLE   CP DESIRED   CP AVAILABLE   CP UP-TO-DATE   W DESIRED   W AVAILABLE   W UP-TO-DATE   PHASE         AGE   VERSION
cluster.cluster.x-k8s.io/p19-08-wl   p19-08-class   False       1            0              1               1           0             1              Provisioned   81s   v1.36.4

NAME                                                                CLUSTER     AVAILABLE   DESIRED   CURRENT   READY   AVAILABLE   UP-TO-DATE   INITIALIZED   AGE   VERSION
kubeadmcontrolplane.controlplane.cluster.x-k8s.io/p19-08-wl-dsj4l   p19-08-wl   True        1         1         0       0           1            true          81s   v1.36.4

NAME                                                      CLUSTER     AVAILABLE   DESIRED   CURRENT   READY   AVAILABLE   UP-TO-DATE   PHASE     AGE   VERSION
machinedeployment.cluster.x-k8s.io/p19-08-wl-md-0-qj89c   p19-08-wl   False       1         1         0       0           1            Running   81s   v1.36.4

NAME                                                     CLUSTER     DESIRED   CURRENT   READY   AVAILABLE   UP-TO-DATE   AGE   VERSION
machineset.cluster.x-k8s.io/p19-08-wl-md-0-qj89c-p8gpp   p19-08-wl   1         1         0       0           1            79s   v1.36.4

NAME                                                        CLUSTER     NODE NAME               FAILURE DOMAIN   READY   AVAILABLE   UP-TO-DATE   PHASE          AGE   VERSION
machine.cluster.x-k8s.io/p19-08-wl-dsj4l-zrftm              p19-08-wl   p19-08-wl-dsj4l-zrftm                    False   False       True         Running        70s   v1.36.4
machine.cluster.x-k8s.io/p19-08-wl-md-0-qj89c-p8gpp-lfdbc   p19-08-wl                                            False   False       True         Provisioning   60s   v1.36.4
```

```bash
kubectl -n p19-08-clusters get devcluster,devmachine
```

<!-- gate: output -->
```
NAME                                                         CLUSTER     AGE
devcluster.infrastructure.cluster.x-k8s.io/p19-08-wl-mdsb9   p19-08-wl   81s

NAME                                                                          CLUSTER     FAILURE DOMAIN   PROVISIONED   AGE
devmachine.infrastructure.cluster.x-k8s.io/p19-08-wl-dsj4l-zrftm              p19-08-wl                    true          70s
devmachine.infrastructure.cluster.x-k8s.io/p19-08-wl-md-0-qj89c-p8gpp-lfdbc   p19-08-wl                                  60s
```

Each workload node is a `kindest/node:v1.36.4` container. The load balancer
runs the `kindest/haproxy` image that CAPD uses by default. The worker's
Machine was still Provisioning when the lab ran this command, so only the
control plane's container exists yet. The `sed` replaces each Machine name with
`<machine>`.

```bash
docker ps --format '{{.Image}} {{.Names}}' | grep -E 'p19-08-wl' | sed -E 's#@sha256:([0-9a-f]{12})[0-9a-f]*#@sha256:\1...#; s#p19-08-wl-(md-0-)?[a-z0-9]{5}(-[a-z0-9]{5})+#<machine>#'
```

<!-- gate: output -->
```
kindest/node:v1.36.4 <machine>
kindest/haproxy:v20230606-42a2262b p19-08-wl-lb
```

### Steps 7 and 8: The kubeconfig from its Secret, and a CNI

Cluster API keeps the kubeconfig in a Secret on the management cluster, next
to the CA keys, the etcd and proxy keys and the service-account keys. Each of
these Secrets has the type `cluster.x-k8s.io/secret`.

```bash
kubectl -n p19-08-clusters get secrets -o custom-columns=NAME:.metadata.name,TYPE:.type | grep -E '^(NAME|p19-08-wl-(kubeconfig|ca|etcd|sa|proxy) )'
```

<!-- gate: output -->
```
NAME                               TYPE
p19-08-wl-ca                       cluster.x-k8s.io/secret
p19-08-wl-etcd                     cluster.x-k8s.io/secret
p19-08-wl-kubeconfig               cluster.x-k8s.io/secret
p19-08-wl-proxy                    cluster.x-k8s.io/secret
p19-08-wl-sa                       cluster.x-k8s.io/secret
```

Write the kubeconfig out with `clusterctl`. The file is an admin credential,
so the subshell sets the umask first and the file is created private, as it is
for the `move` in step 19. The script defines `wk` as kubectl pointed at this
file, and the commands below use `wk` as the transcript does.

```bash
(umask 077; clusterctl get kubeconfig p19-08-wl -n p19-08-clusters > wl.kubeconfig)
```

```bash
kubectl --kubeconfig wl.kubeconfig config view --minify -o jsonpath='{.clusters[0].cluster.server}{"\n"}'
```

<!-- gate: output -->
```
https://<ip>:6443
```

```bash
wk get nodes
```

<!-- gate: output -->
```
NAME                               STATUS     ROLES           AGE   VERSION
p19-08-wl-dsj4l-zrftm              NotReady   control-plane   49s   v1.36.4
p19-08-wl-md-0-qj89c-p8gpp-lfdbc   NotReady   <none>          1s    v1.36.4
```

Check who the kubeconfig authenticates as. The answer is the cluster admin,
which is what `clusterctl get kubeconfig` returns. Treat this file as the
cluster's admin credential, for the lab's operator. It is not a credential for
a workload, and step 14 shows what a workload gets instead.

```bash
wk auth whoami
```

<!-- gate: output -->
```
ATTRIBUTE                                           VALUE
Username                                            kubernetes-admin
Groups                                              [system:masters system:authenticated]
# ...
```

Both nodes are NotReady, because no CNI is installed. The quick start applies
Calico, which this lab does not run. The lab uses kindnet instead. Every kind
node image carries its CNI manifest at `/kind/manifests/default-cni.yaml`, and
the script applies that file, with the cluster's Pod CIDR filled in. `CP` is
the name of the control plane Machine, which is also the name of its
container.

```bash
CP=$(kubectl -n p19-08-clusters get machines -l cluster.x-k8s.io/control-plane -o jsonpath='{.items[0].metadata.name}')
docker exec "$CP" cat /kind/manifests/default-cni.yaml | sed 's#{{ .PodSubnet }}#192.168.0.0/16#' >kindnet.yaml
```

The grep shows what the DaemonSet asks for. It
uses host networking, it asks for `NET_RAW` and `NET_ADMIN`, and it is not
privileged. It runs in `kube-system`, which the class's admission
configuration exempts from the `restricted` default (the `exemptions` list in
the patch of step 5). That exemption is why a DaemonSet that asks for two
capabilities and host networking can run there at all. The image is a tag,
`kindnetd:v20260820-69b56db7`, with no digest. It is not pulled: the node image
carries it, and the node image is pinned by digest, so the node image's digest
is this image's pin.

```bash
grep -nE 'image:|hostNetwork|privileged|add:' kindnet.yaml
```

<!-- gate: output -->
```
75:      hostNetwork: true
84:        image: docker.io/kindest/kindnetd:v20260820-69b56db7
112:          privileged: false
114:            add: ["NET_RAW", "NET_ADMIN"]
```

```bash
wk apply -f kindnet.yaml
```

<!-- gate: output -->
```
clusterrole.rbac.authorization.k8s.io/kindnet created
clusterrolebinding.rbac.authorization.k8s.io/kindnet created
serviceaccount/kindnet created
daemonset.apps/kindnet created
```

```bash
wk get nodes
```

<!-- gate: output -->
```
NAME                               STATUS   ROLES           AGE   VERSION
p19-08-wl-dsj4l-zrftm              Ready    control-plane   95s   v1.36.4
p19-08-wl-md-0-qj89c-p8gpp-lfdbc   Ready    <none>          47s   v1.36.4
```

```bash
wk -n kube-system get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{5}( |$)/-xxxxx\1/' | sort
```

<!-- gate: output -->
```
coredns-589f44dc88-xxxxx 1/1 Running
coredns-589f44dc88-xxxxx 1/1 Running
etcd-p19-08-wl-dsj4l-xxxxx 1/1 Running
kindnet-xxxxx 1/1 Running
kindnet-xxxxx 1/1 Running
kube-apiserver-p19-08-wl-dsj4l-xxxxx 1/1 Running
kube-controller-manager-p19-08-wl-dsj4l-xxxxx 1/1 Running
kube-proxy-xxxxx 1/1 Running
kube-proxy-xxxxx 1/1 Running
kube-scheduler-p19-08-wl-dsj4l-xxxxx 1/1 Running
```

The [quick start][quickstart] has a Docker Desktop note: use `kind get
kubeconfig` in place of `clusterctl get kubeconfig`. The load balancer's
address is a Docker network address, and on Docker Desktop or Colima it is not
routable from the host. The script checks `/readyz` through the Secret's
kubeconfig and falls back to `kind get kubeconfig` when that fails. The
recorded run did not need the fallback, so the output above is from the
`clusterctl` path only and the fallback is cited, not run.

### Step 9: Deliberate: a privileged Pod refused by the class's default

This step is deliberate. The class sets the workload cluster's Pod Security
default to `restricted`, and this Pod asks for privilege. The API server
refuses it, and it names each rule the Pod breaks.

```bash
wk apply -f privileged-pod.yaml
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "privileged-pod.yaml": pods "privileged-demo" is forbidden: violates PodSecurity "restricted:latest": privileged (container "app" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The error lists five rules, starting with `privileged`. The fragment shows
that field. The Pod is never created, so the manifest is not shown in full.

```yaml
spec:
  containers:
    - name: app
      securityContext:
        privileged: true
```

The refusal comes from the workload cluster's API server, which applies the
class's default. The management cluster is not involved. No Cluster can make
the default weaker than `baseline` (step 6 showed the refusal of
`privileged`), and `baseline` also refuses a privileged Pod. A namespace in the
workload cluster can still carry its own labels, as any namespace can.

### Step 10: Memory with both clusters up

With the management cluster and the workload cluster up, four containers are
running. Check what they use and whether the host is short of memory.

```bash
footprint
```

<!-- gate: output -->
```
NAME                               MEM USAGE / LIMIT     CPU %
p19-08-wl-md-0-qj89c-p8gpp-lfdbc   114.3MiB / 15.61GiB   1.29%
p19-08-wl-dsj4l-zrftm              493.3MiB / 15.61GiB   9.85%
p19-08-wl-lb                       15.85MiB / 15.61GiB   0.14%
p19-08-mgmt-control-plane          1.174GiB / 15.61GiB   12.96%
total: 1827 MiB in 4 containers
some avg10=0.00 avg60=0.00 avg300=0.00 total=2
full avg10=0.00 avg60=0.00 avg300=0.00 total=2
```

The four containers add up to 1,827 MiB in this reading. The `workload-up`
peak in step 20 is also 1,827 MiB. That peak is the highest value that a
background sampler recorded in the same phase, from `docker stats` readings a
few seconds apart. Read both as "about 1.8 GiB". The `some` line is the share of time
at least one task waited for memory, and `full` is the share of time all of
them waited. Both are 0.00 here, so the host was not under memory pressure
with two clusters running.

### Step 11: A version bump by editing one field

[Chapter 19.07][c1907] upgraded a cluster by hand, one kubeadm command at a
time, and you kept the order in your head. With Cluster API the same upgrade
is one edit to the Cluster. The patch below changes two fields. It sets
`spec.topology.version` to `v1.37.0`. It also sets the worker rollout to
`maxSurge: 0` and `maxUnavailable: 1`, which tells the MachineDeployment to
remove a worker before it creates the replacement.

```bash
kubectl -n p19-08-clusters patch cluster p19-08-wl --type json -p '[{"op":"replace","path":"/spec/topology/version","value":"v1.37.0"},{"op":"add","path":"/spec/topology/workers/machineDeployments/0/rollout","value":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":0,"maxUnavailable":1}}}}]'
```

<!-- gate: output -->
```
cluster.cluster.x-k8s.io/p19-08-wl patched
```

Why one edit is enough is a matter of the order the upgrade has to follow.
The Cluster API upgrade guide sets three rules: the control plane is upgraded
before the workers, the control plane moves through its minor versions in
sequence, and the workers may run a version older than the control plane as
long as they stay within the Kubernetes version skew policy
([upgrade guide][upgrades], [version skew policy][skew]). The class holds the
order, so the controllers carry it out. You change the version and the class
does the rest. [Chapter 19.07][c1907] has the manual kubeadm steps that this
replaces.

The lab sampled the Machines every few seconds after the patch. The helpers
`timeline`, `machine_snap`, `machines_ok`, `machine_replaced`, `scale_snap`,
`burst_done` and `nodes_ready_wait` are shell functions defined in `labs/19-08.sh`, and the
commands that call them run only inside that script. To follow along by hand,
run `kubectl -n p19-08-clusters get machines --watch` instead. The
`timeline` helper printed one line per sample, with the
name, version and phase of each Machine that existed at that moment, until
both Machines were Running at v1.37.0. The command and its output, verbatim:

```bash
timeline machine_snap 1500 'machines_ok 2 v1.37.0'
```

<!-- gate: output -->
```
+0s dsj4l-zrftm v1.36.4 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+4s dsj4l-zdsqp v1.37.0 Pending | dsj4l-zrftm v1.36.4 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+8s dsj4l-zdsqp v1.37.0 Provisioning | dsj4l-zrftm v1.36.4 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+17s dsj4l-zdsqp v1.37.0 Provisioned | dsj4l-zrftm v1.36.4 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+38s dsj4l-zdsqp v1.37.0 Running | dsj4l-zrftm v1.36.4 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+46s dsj4l-zdsqp v1.37.0 Running | dsj4l-zrftm v1.36.4 Deleting | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+71s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Running
+75s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-p8gpp-lfdbc v1.36.4 Deleting
+100s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-qpc99 v1.37.0 Pending
+104s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-qpc99 v1.37.0 Provisioning
+117s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-qpc99 v1.37.0 Running
done after 117s
```

Read the timeline in order.

- **Control plane, at +4 s.** A second control plane Machine, `dsj4l-zdsqp`,
  appears as Pending at once, at v1.37.0. The control plane has one replica.
  The KubeadmControlPlane's `maxSurge` defaults to 1, so the controller
  creates the new Machine before it removes the old one. The field accepts
  only 1 or 0. The lab ran with the default, 1. It did not run with 0, so
  the timeline says nothing about that setting.
- **Control plane, old Machine out.** The new control plane Machine reached
  Running at +38 s. The old one, `dsj4l-zrftm`, went to Deleting at +46 s.
  The control plane was never without a Machine in this sample.
- **Worker, the gap.** The worker roll started after the control plane roll:
  the old control plane Machine was gone from the sample at +71 s, and the old
  worker, `md-0-qj89c-p8gpp-lfdbc`, went to Deleting at +75 s. With
  `maxSurge: 0` the MachineDeployment removes the old worker before it has a
  replacement. The replacement was first listed at +100 s and reached Running at
  +117 s. The time with no Ready worker was not measured: the old Machine and
  its Node were still present for part of the span from +75 s to +100 s, and
  the lab did not sample Node readiness during the roll. This lab has one
  worker, so any Pod scheduled on that worker lost its node for some of those
  seconds. The lab did not sample Pods, so the outage is what the rollout
  settings imply. It is not a measured result.

The lab then read the objects back. The Machines first:

```bash
kubectl -n p19-08-clusters get machines
```

<!-- gate: output -->
```
NAME                               CLUSTER     NODE NAME                          FAILURE DOMAIN   READY   AVAILABLE   UP-TO-DATE   PHASE     AGE     VERSION
p19-08-wl-dsj4l-zdsqp              p19-08-wl   p19-08-wl-dsj4l-zdsqp                               True    True        True         Running   2m36s   v1.37.0
p19-08-wl-md-0-qj89c-bf4gw-qpc99   p19-08-wl   p19-08-wl-md-0-qj89c-bf4gw-qpc99                    True    True        True         Running   60s     v1.37.0
```

The KubeadmControlPlane next. Its `spec.version` is the version the control
plane is moving to, and `status.upToDateReplicas` counts the Machines already
on it:

```bash
kubectl -n p19-08-clusters get kubeadmcontrolplane -o custom-columns=NAME:.metadata.name,VERSION:.spec.version,REPLICAS:.status.replicas,UPDATED:.status.upToDateReplicas,MAXSURGE:.spec.rollout.strategy.rollingUpdate.maxSurge
```

<!-- gate: output -->
```
NAME              VERSION   REPLICAS   UPDATED   MAXSURGE
p19-08-wl-dsj4l   v1.37.0   1          1         1
```

Then the MachineDeployment, with the rollout settings the patch added:

```bash
kubectl -n p19-08-clusters get machinedeployment -o custom-columns=NAME:.metadata.name,VERSION:.spec.template.spec.version,MAXSURGE:.spec.rollout.strategy.rollingUpdate.maxSurge,MAXUNAVAILABLE:.spec.rollout.strategy.rollingUpdate.maxUnavailable
```

<!-- gate: output -->
```
NAME                   VERSION   MAXSURGE   MAXUNAVAILABLE
p19-08-wl-md-0-qj89c   v1.37.0   0          1
```

And the nodes of the workload cluster. `wk` is the lab's wrapper around
`kubectl` with the workload cluster's kubeconfig (`labs/19-08.sh`, line 85):

```bash
wk get nodes
```

<!-- gate: output -->
```
NAME                               STATUS   ROLES           AGE    VERSION
p19-08-wl-dsj4l-zdsqp              Ready    control-plane   2m3s   v1.37.0
p19-08-wl-md-0-qj89c-bf4gw-qpc99   Ready    <none>          43s    v1.37.0
```

Both Nodes report `v1.37.0` and `Ready`. This is the end state of the upgrade.
The script waits until both Nodes are Ready before it runs this command, with
a helper, `nodes_ready_wait`, that polls `wk get nodes` every five seconds for
up to five minutes. On your own cluster, run the command until both Nodes are
Ready.

The version choice is set by the images, not by the upgrade. Docker Hub has
`kindest/node` tags for v1.36.4 and v1.37.0. It has no tag for v1.37.1 to
v1.37.4 or for v1.36.5 (checked 2026-12-18). So the lab moves from v1.36.4 to
v1.37.0. Chapter 19.07 installs the binaries directly and can go on to
v1.37.4, which has no kindest/node image to run in a container.

One detail to keep for real clusters. A KubeadmControlPlane upgrade does not
upgrade CoreDNS unless its `dns.imageTag` is set. The upgrade guide documents
this ([upgrade guide][upgrades]). The lab does not run that case, so treat
the CoreDNS rule as cited, not observed.

### Step 12: The MachineHealthChecks the class made

The class creates the health checks as well. A MachineHealthCheck (MHC) is
the object that decides when a Machine counts as unhealthy and what happens
then. Each control plane and each MachineDeployment in the class gets one.
List them:

```bash
kubectl -n p19-08-clusters get machinehealthcheck
```

<!-- gate: output -->
```
NAME                   CLUSTER     REPLICAS   HEALTHY   AGE
p19-08-wl-dsj4l        p19-08-wl   1          1         5m1s
p19-08-wl-md-0-qj89c   p19-08-wl   1          1         5m1s
```

There are two: one for the control plane, `p19-08-wl-dsj4l`, and one for the
worker set `md-0`. Both show one healthy Machine.
The class created both checks with its own timeouts.
The control plane check uses 300 seconds for `Ready=Unknown` and
`Ready=False`, and the lab leaves it alone. The worker check is where the lab
shortens the wait.

The `checks` block says how long a Node may stay in a bad condition before
its Machine is unhealthy. The lab sets 60 seconds on the worker set. It does
this with an override in the Cluster's topology, not by editing the MHC. The
MHC created by the class is owned by the class, and a direct edit to it is
overwritten on the next reconcile. The Cluster's `healthCheck` under the
worker set is the field to change
([health checking][hc]):

```bash
kubectl -n p19-08-clusters patch cluster p19-08-wl --type json -p '[{"op":"add","path":"/spec/topology/workers/machineDeployments/0/healthCheck","value":{"checks":{"unhealthyNodeConditions":[{"type":"Ready","status":"Unknown","timeoutSeconds":60},{"type":"Ready","status":"False","timeoutSeconds":60}]}}}]'
```

<!-- gate: output -->
```
cluster.cluster.x-k8s.io/p19-08-wl patched
```

Read the result back. This command prints each MHC's name, its selector and
the timeouts it now enforces. The `sed` at the end drops the cluster name
prefix so the names fit on one line:

```bash
kubectl -n p19-08-clusters get machinehealthcheck -o json | jq -r '.items[] | .metadata.name + " " + (.spec.selector.matchLabels | tostring) + " " + (.spec.checks.unhealthyNodeConditions | map(.type + "=" + .status + " for " + (.timeoutSeconds | tostring) + "s") | join(", "))' | sed -E 's/^p19-08-wl-//'
```

<!-- gate: output -->
```
dsj4l {"cluster.x-k8s.io/control-plane":"","topology.cluster.x-k8s.io/owned":""} Ready=Unknown for 300s, Ready=False for 300s
md-0-qj89c {"topology.cluster.x-k8s.io/deployment-name":"md-0","topology.cluster.x-k8s.io/owned":""} Ready=Unknown for 60s, Ready=False for 60s
```

The control plane check still says 300 seconds. The worker check now says 60
seconds for both conditions. The override changed the conditions in place,
so the MHC keeps its name and its selector.

The rule that makes this work is the ClusterClass rule. With a ClusterClass,
the MHC belongs to the class. The class author sets the defaults, and the
Cluster can override them per worker set or turn one off. A direct edit to
the MHC is overwritten, so the override lives on the Cluster
([health checking][hc]).

### Step 13: Stop the worker's container, and the Machine is replaced

Stopping the worker's container stands in for an infrastructure failure. The
Machine is a container here. On a real cluster the failure would show up as
Node conditions, which is what the MHC watches. The lab stops the container
and then waits to see what the MHC does. The first command stores the name of
the worker Machine, which is also the name of its container. The suffix is
random, so it differs on every run. The second command stops that container:

```bash
OLD=$(kubectl -n p19-08-clusters get machines -o name | grep -- -md-0- | cut -d/ -f2)
docker stop "$OLD"
```

<!-- gate: output -->
```
p19-08-wl-md-0-qj89c-bf4gw-qpc99
```

The Docker infrastructure provider does not restart the container. The local
prototype showed that the DevMachine stays Exited until remediation removes
it. The lab did not restart it either. So the only way back is the
replacement that the MHC starts.

The lab sampled the Machines again, until the stopped one was gone and the
replacement was Running:

```bash
timeline machine_snap 900 machine_replaced
```

<!-- gate: output -->
```
+0s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-qpc99 v1.37.0 Running
+112s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-qpc99 v1.37.0 Deleting
+116s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-vmbzw v1.37.0 Pending
+120s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-vmbzw v1.37.0 Provisioning
+132s dsj4l-zdsqp v1.37.0 Running | md-0-qj89c-bf4gw-vmbzw v1.37.0 Running
done after 132s
```

Read it in order. At +0 s the container is stopped and the Machine still
shows Running, because nothing has noticed yet. The MHC waits out the 60
second timeout on the bad Node conditions. The Machine is then marked
unhealthy and deleted, and it is in Deleting at +112 s. The transcript does
not separate the time spent waiting for the Node's Ready condition to change
from the timeout itself, so read the 112 seconds as the whole path to
deletion. About half of it is the 60 second timeout. The rest is the Node
going Unknown, plus the MHC's requeue and the 4 second sampling. Before the
timeout count can start, kube-controller-manager has to set the stopped Node's
Ready condition to Unknown, which it does after its
`node-monitor-grace-period`. The default is 40 seconds. That is cited, not
measured here, so expect roughly that grace plus the timeout plus the requeue
and the sampling interval, and tune the right knob. The replacement,
`md-0-qj89c-bf4gw-vmbzw`, appears at +116 s, Provisioning at +120 s, and
Running at +132 s. Its Node is the new one.

The event that records the decision is `MachineMarkedUnhealthy`. Read the
events for the reason:

```bash
kubectl -n p19-08-clusters get events --field-selector reason=MachineMarkedUnhealthy -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | cut -c1-170
```

<!-- gate: output -->
```
REASON                   OBJECT                             MESSAGE
MachineMarkedUnhealthy   p19-08-wl-md-0-qj89c-bf4gw-qpc99   Machine p19-08-clusters/p19-08-wl-md-0-qj89c-bf4gw-qpc99 has been marked as unhealthy by p19-08-clusters/p19-0
```

The message is cut at 170 columns by the command. The event names the
Machine that was marked, and the MHC that marked it is named in the cut part.
Check the full message with `kubectl get events` if you need the MHC name.

The Machine list now shows the replacement and not the stopped Machine:

```bash
kubectl -n p19-08-clusters get machines
```

<!-- gate: output -->
```
NAME                               CLUSTER     NODE NAME                          FAILURE DOMAIN   READY   AVAILABLE   UP-TO-DATE   PHASE     AGE     VERSION
p19-08-wl-dsj4l-zdsqp              p19-08-wl   p19-08-wl-dsj4l-zdsqp                               True    True        True         Running   5m40s   v1.37.0
p19-08-wl-md-0-qj89c-bf4gw-vmbzw   p19-08-wl   p19-08-wl-md-0-qj89c-bf4gw-vmbzw                    True    True        True         Running   59s     v1.37.0
```

And the nodes:

```bash
wk get nodes
```

<!-- gate: output -->
```
NAME                               STATUS   ROLES           AGE    VERSION
p19-08-wl-dsj4l-zdsqp              Ready    control-plane   5m7s   v1.37.0
p19-08-wl-md-0-qj89c-bf4gw-vmbzw   Ready    <none>          43s    v1.37.0
```

The script waited until both Nodes were Ready before this command, so the
table is the end state: the replacement Node is Ready at `v1.37.0`.
The replacement is a new Machine with a new container and a new Node, not the
old one brought back. The remediation deletes the unhealthy Machine and lets
the MachineDeployment create another. That is the whole remedy. Nothing
restarts the stopped container, and nothing repairs the node it ran on.

Remediation has limits. The lab does not run any of these cases. The MHC
documentation describes them, and you should know them before you rely on
the MHC in a real cluster ([health checking][hc]):

- **Ownership.** Only Machines owned by a MachineSet, a MachineDeployment or
  a KubeadmControlPlane are remediated. A Machine with no owner is ignored.
- **Control plane.** After the cluster is initialized, a control plane Machine
  is remediated only when the control plane has at least two Machines and
  etcd keeps its quorum. A single-replica control plane is not remediated
  once it is initialized. Before initialization the check can replace it.
- **Brake.** `remediation.triggerIf.unhealthyLessThanOrEqualTo` defaults to
  100 percent, so the brake is off by default: remediation runs even when
  every Machine is unhealthy. Set a lower limit when a bad change could take
  the whole set down at once. With one worker, as in this lab, any limit below
  100 percent stops its replacement, because one of one is 100 percent
  unhealthy. The brake only makes sense for a set of several Machines.
- **Opt-outs.** The annotation `cluster.x-k8s.io/skip-remediation` stops
  remediation for the Machine it is set on. The annotation
  `cluster.x-k8s.io/paused` also stops remediation, and so does a paused
  Cluster.

The MHC acts only on the Node conditions its checks name, here `Ready`
`Unknown` and `False`. [Chapter 08.03][c0803] covers the Node Problem
Detector, which reports node problems but does not repair them, and it names
Cluster API's MachineHealthCheck next to it. For a Node you replace by hand,
[chapter 19.04][c1904] covers node maintenance and failure.

### Steps 14 and 15: cluster-autoscaler, run in the management cluster

The autoscaler is the first component in this chapter that acts on Cluster API
objects. It runs in the management cluster, in a namespace of its own. It
reads and changes MachineDeployments and Machines there, with the Pod's own
ServiceAccount. It also reads Nodes and Pods from the workload cluster, and
that needs a credential for the workload cluster.

The tempting credential is the admin kubeconfig from step 7. It authenticates
as `kubernetes-admin` in `system:masters`, so a Pod that held it would own the
workload cluster, every Secret in it included. The threats table says not to,
so the lab does not. It first gives the autoscaler an identity of its own in
the workload cluster: a ServiceAccount, a ClusterRole with the reads and
writes the autoscaler needs there, and a token. The ClusterRole is the
`cluster-autoscaler-workload` role of the clusterapi provider's example
manifest ([`examples/deployment.yaml` at tag `cluster-autoscaler-1.37.0`][ca-example]),
without its rules for ConfigMaps and Leases, which the two flags
`--leader-elect=false` and `--write-status-configmap=false` below switch off.
The rules are the example's own, so the role does not update Pod status and
does not patch Jobs. It has no rule for Secrets or for RBAC objects. The
operator applies it with the admin kubeconfig, once.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: cluster-autoscaler-lab, namespace: kube-system}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-08-cluster-autoscaler-workload}
rules:
  - apiGroups: [""]
    resources: [namespaces, persistentvolumeclaims, persistentvolumes, pods, replicationcontrollers, services]
    verbs: [get, list, watch]
  - apiGroups: [""]
    resources: [nodes]
    verbs: [get, list, update, watch]
  - apiGroups: [""]
    resources: [pods/eviction]
    verbs: [create]
  - apiGroups: [policy]
    resources: [poddisruptionbudgets]
    verbs: [list, watch]
  - apiGroups: [storage.k8s.io]
    resources: [csinodes, storageclasses, csidrivers, csistoragecapacities, volumeattachments]
    verbs: [get, list, watch]
  - apiGroups: [batch]
    resources: [jobs]
    verbs: [list, watch]
  - apiGroups: [apps]
    resources: [daemonsets, replicasets, statefulsets]
    verbs: [list, watch]
  - apiGroups: [""]
    resources: [events]
    verbs: [create, patch]
  - apiGroups: [resource.k8s.io]
    resources: [resourceslices, deviceclasses, resourceclaims]
    verbs: [watch, list, get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-08-cluster-autoscaler-workload}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p19-08-cluster-autoscaler-workload}
subjects: [{kind: ServiceAccount, name: cluster-autoscaler-lab, namespace: kube-system}]
```

The Pod will need the workload cluster's server address and CA certificate,
and the Secret that Cluster API keeps for the Cluster holds both. Write that
kubeconfig to a file of its own, `wl-secret.kubeconfig`, and keep it apart from
`wl.kubeconfig` of step 7. `wl.kubeconfig` can be the `kind get kubeconfig`
fallback, whose address is the host's and not the Docker-network address that
the autoscaler Pod needs. The file holds the admin credential, so the umask
makes it private, and the lab reads only the address and the CA from it:

```bash
(umask 077; clusterctl get kubeconfig p19-08-wl -n p19-08-clusters > wl-secret.kubeconfig)
```

The command prints nothing. Apply the ServiceAccount and the role to the
workload cluster:

```bash
wk apply -f autoscaler-workload.yaml
```

<!-- gate: output -->
```
serviceaccount/cluster-autoscaler-lab created
clusterrole.rbac.authorization.k8s.io/p19-08-cluster-autoscaler-workload created
clusterrolebinding.rbac.authorization.k8s.io/p19-08-cluster-autoscaler-workload created
```

Next, build a kubeconfig around a token for that ServiceAccount. The token
lasts two hours. The server address and the CA certificate come from the
Secret's kubeconfig, because the Pod reaches the load balancer by its Docker
address, and the admin credential in that file is not copied. The umask makes
both files private.

```bash
(umask 077; wk -n kube-system create token cluster-autoscaler-lab --duration=2h >as.token)
SERVER=$(kubectl --kubeconfig wl-secret.kubeconfig config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl --kubeconfig wl-secret.kubeconfig config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >ca.crt
(umask 077; kubectl --kubeconfig as.kubeconfig config set-cluster workload --server "$SERVER" --certificate-authority ca.crt --embed-certs)
```

<!-- gate: output -->
```
Cluster "workload" set.
```

```bash
kubectl --kubeconfig as.kubeconfig config set-credentials autoscaler --token "$(cat as.token)"
kubectl --kubeconfig as.kubeconfig config set-context workload --cluster workload --user autoscaler
kubectl --kubeconfig as.kubeconfig config use-context workload
```

<!-- gate: output -->
```
User "autoscaler" set.
# ...
Context "workload" created.
# ...
Switched to context "workload".
```

Check what the new identity is, and what it can and cannot do:

```bash
kubectl --kubeconfig as.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
```

<!-- gate: output -->
```
system:serviceaccount:kube-system:cluster-autoscaler-lab
```

```bash
kubectl --kubeconfig as.kubeconfig auth can-i list nodes
```

<!-- gate: output -->
```
Warning: resource 'nodes' is not namespace scoped

yes
```

```bash
kubectl --kubeconfig as.kubeconfig auth can-i get secrets --all-namespaces
```

<!-- gate: output -->
```
no
```

```bash
kubectl --kubeconfig as.kubeconfig auth can-i create clusterrolebindings
```

<!-- gate: output -->
```
Warning: resource 'clusterrolebindings' is not namespace scoped in group 'rbac.authorization.k8s.io'

no
```

The identity reads nodes, and it cannot read Secrets or change RBAC. A leak of
this kubeconfig costs far less than a leak of the admin one. The token expires
on its own after two hours, and a longer lived autoscaler needs a way to
renew it, which the lab does not build.

Now the autoscaler's own namespace in the management cluster. Its Pod carries
the baseline from [01.01][c0101-baseline], with the resource requests and
memory limit that [01.03][c0103] explains. The image is pinned by digest, with
the tag in a comment. Create the namespace and label it `restricted`, as every
workload namespace in this guide is labelled:

```bash
kubectl create namespace p19-08-autoscaler
```

<!-- gate: output -->
```
namespace/p19-08-autoscaler created
```

```bash
kubectl label namespace p19-08-autoscaler pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

<!-- gate: output -->
```
namespace/p19-08-autoscaler labeled
```

The kubeconfig goes into a Secret that the Pod mounts:

```bash
kubectl -n p19-08-autoscaler create secret generic workload-kubeconfig --from-file=kubeconfig=as.kubeconfig
```

<!-- gate: output -->
```
secret/workload-kubeconfig created
```

The manifest below holds everything the autoscaler needs in the management
cluster: its own ServiceAccount, the ClusterRole and binding, a NetworkPolicy,
and the Deployment. The ClusterRole follows the autoscaler's
[README][ref3]
and its example manifest, and the notes after the block cover what the lab
adds.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: cluster-autoscaler
  namespace: p19-08-autoscaler
---
# A ClusterRole, not a Role in p19-08-clusters: the autoscaler lists these
# kinds across the whole cluster. The templates and the access review are for
# scale from zero, which the Dev provider asks for even when it is not used.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p19-08-cluster-autoscaler
rules:
  - apiGroups: [cluster.x-k8s.io]
    resources:
      - machinedeployments
      - machinedeployments/scale
      - machines
      - machinesets
      - machinepools
    verbs: [get, list, watch, update, patch]
  - apiGroups: [infrastructure.cluster.x-k8s.io]
    resources: [devmachinetemplates]
    verbs: [get, list, watch]
  - apiGroups: [authorization.k8s.io]
    resources: [selfsubjectaccessreviews]
    verbs: [create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p19-08-cluster-autoscaler
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p19-08-cluster-autoscaler
subjects:
  - kind: ServiceAccount
    name: cluster-autoscaler
    namespace: p19-08-autoscaler
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress-allow-api-egress
  namespace: p19-08-autoscaler
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  egress:
    - ports:
        - protocol: TCP
          port: 443
        - protocol: TCP
          port: 6443
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cluster-autoscaler
  namespace: p19-08-autoscaler
  labels:
    app: cluster-autoscaler
spec:
  replicas: 1
  selector:
    matchLabels:
      app: cluster-autoscaler
  template:
    metadata:
      labels:
        app: cluster-autoscaler
    spec:
      serviceAccountName: cluster-autoscaler
      automountServiceAccountToken: true # dedicated ServiceAccount; it calls the management API
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: cluster-autoscaler
          image: registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0@sha256:bad6629616b9544dc5e358ee030f6d1d4047192e484d2e15bffb0c9fcd90b949 # registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0
          command: [/cluster-autoscaler]
          args:
            - --cloud-provider=clusterapi
            - --kubeconfig=/etc/workload/kubeconfig
            - --clusterapi-cloud-config-authoritative
            - --node-group-auto-discovery=clusterapi:namespace=p19-08-clusters,clusterName=p19-08-wl
            - --leader-elect=false
            - --write-status-configmap=false
            - --scan-interval=10s
            - --scale-down-delay-after-add=1m
            - --scale-down-unneeded-time=1m
            - --v=2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 128Mi
            limits:
              memory: 384Mi
          volumeMounts:
            - name: workload-kubeconfig
              mountPath: /etc/workload
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: workload-kubeconfig
          secret:
            secretName: workload-kubeconfig
        - name: tmp
          emptyDir: {}
```

The requests and the memory limit in this manifest are starting values for the
lab, not measured figures. Size them from the autoscaler's own usage, as
[01.03][c0103] describes. The `automountServiceAccountToken: true` line is the
one place the baseline allows it: this ServiceAccount belongs to the
autoscaler alone, and the autoscaler has to call the management cluster's API.

The NetworkPolicy allows no ingress at all, and egress only on 443 and 6443.
There is no DNS rule, because the kubeconfig names the workload API server by
address. The `devmachinetemplates` and `selfsubjectaccessreviews` rules are
the scale-from-zero opt-in in the README. The lab needs them for the Dev
provider even though it does not run scale from zero. A Role limited to the
Cluster's namespace is not enough: the machinepools informer lists
cluster-wide, so the lab's first attempt with a namespaced Role (a local
prototype) was refused.

Apply the manifest:

```bash
kubectl apply -f autoscaler.yaml
```

<!-- gate: output -->
```
serviceaccount/cluster-autoscaler created
clusterrole.rbac.authorization.k8s.io/p19-08-cluster-autoscaler created
clusterrolebinding.rbac.authorization.k8s.io/p19-08-cluster-autoscaler created
networkpolicy.networking.k8s.io/default-deny-ingress-allow-api-egress created
deployment.apps/cluster-autoscaler created
```

The flags do the following.

- `--cloud-provider=clusterapi` selects the Cluster API provider.
- `--kubeconfig` points at the workload cluster, with the token kubeconfig
  built above. It is the cluster whose Nodes and Pods the autoscaler reads.
  The management objects come from the Pod's own ServiceAccount.
- `--clusterapi-cloud-config-authoritative` is the setting the README gives for
  an autoscaler that runs in a management cluster with a separate workload
  cluster.
- `--node-group-auto-discovery` finds the node groups in one namespace and one
  Cluster. Here it is the MachineDeployment of `p19-08-wl`, and nothing else.
- `--scale-down-unneeded-time=1m` and `--scale-down-delay-after-add=1m` are
  lab-sized. The upstream defaults are 10m for both, as [04.04][c0404] lists.
  Short values let a scale-down happen inside the lab's run.
  `--scan-interval=10s` is the default, set out loud so the timings below can
  be read against it.
- `--leader-elect=false` turns leader election off, which is fine for one
  replica. `--write-status-configmap=false` stops it writing its status
  ConfigMap into the workload cluster, which is why the identity above has no
  ConfigMap rule. `--v=2` makes the log say what the scale-up and scale-down
  decisions were.

The Pod reaches the workload API server through the load balancer's address on
the Docker network, which is why the kubeconfig uses the Secret's address. The
[RBAC documentation][ref4] covers the roles that make a scoped credential
like this one possible.

Step 15 gives the worker count to the autoscaler. The Cluster's topology sets
the replica count of each MachineDeployment, and the autoscaler cannot change
a count that the topology keeps setting. So the lab removes `replicas` from
the topology and puts the minimum and maximum on the MachineDeployment as
annotations. The
[autoscaling guide][ref5]
describes the annotations. With ClusterClass, they belong under
`machineDeployments[].metadata.annotations`, as this patch does.

```bash
kubectl -n p19-08-clusters patch cluster p19-08-wl --type json -p '[{"op":"remove","path":"/spec/topology/workers/machineDeployments/0/replicas"},{"op":"add","path":"/spec/topology/workers/machineDeployments/0/metadata","value":{"annotations":{"cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size":"1","cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size":"2"}}}]'
```

<!-- gate: output -->
```
cluster.cluster.x-k8s.io/p19-08-wl patched
```

The script ran the next command after this patch, and it can run any time
after `kubectl apply`. It checks that the autoscaler Deployment rolled out:

```bash
kubectl -n p19-08-autoscaler rollout status deployment/cluster-autoscaler --timeout=300s
```

<!-- gate: output -->
```
Waiting for deployment "cluster-autoscaler" rollout to finish: 0 of 1 updated replicas are available...
deployment "cluster-autoscaler" successfully rolled out
```

Read the MachineDeployment back, then the autoscaler's first log lines:

```bash
kubectl -n p19-08-clusters get machinedeployment -o json | jq -r '.items[] | "replicas=\(.spec.replicas) min=\(.metadata.annotations["cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size"]) max=\(.metadata.annotations["cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size"])"'
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'node group|clusterapi' | head -4 | cut -c1-200
```

<!-- gate: output -->
```
replicas=1 min=1 max=2
```

<!-- gate: output -->
```
I1219 05:58:10.251637       1 cloud_provider_builder.go:31] Building clusterapi cloud provider.
I1219 05:58:10.259932       1 clusterapi_controller.go:468] Using version "v1beta2" for API group "cluster.x-k8s.io"
I1219 05:58:10.260917       1 clusterapi_controller.go:586] Resource "machines" available
I1219 05:58:10.260929       1 clusterapi_controller.go:586] Resource "machines/status" available
```

The log line `Using version "v1beta2" for API group "cluster.x-k8s.io"` confirms
which API version the autoscaler reads. The MachineDeployment starts at one
replica, inside the range of one to two.

### Steps 16 to 18: A Pending Pod, a Machine, and back

This is the guide's one cluster-autoscaler run on real nodes, with the
`clusterapi` provider. [Chapter 06.06][c0606] runs the Cluster Autoscaler
against fake nodes from the kwok provider. The worker has 4000m
of allocatable CPU. The Deployment below asks for 2400m per Pod, which is 60
percent of that. Two Pods of that size cannot both fit on one worker, so the
second Pod has to wait for a second Node.

The manifest creates the demo namespace, a default-deny NetworkPolicy, and the
Deployment. It carries the baseline. The image is the pause image pinned by
digest, and the tag is in the comment. It does nothing and writes nowhere, so
it has no `emptyDir`, and the Pods only need to be scheduled and run. The
script computes the CPU request as 60 percent of the worker's allocatable CPU
(4000m on the runner), and the manifest shows the result, 2400m.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-08-demo
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-08-demo
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: burst
  namespace: p19-08-demo
spec:
  replicas: 2
  selector:
    matchLabels:
      app: burst
  template:
    metadata:
      labels:
        app: burst
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: registry.k8s.io/pause:3.10@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # registry.k8s.io/pause:3.10; it writes nowhere, so no emptyDir
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 2400m
              memory: 16Mi
            limits:
              memory: 32Mi
```

Apply it to the workload cluster. `wk` is the lab's helper that runs kubectl
against the workload cluster:

```bash
wk apply -f burst.yaml
```

<!-- gate: output -->
```
namespace/p19-08-demo created
networkpolicy.networking.k8s.io/default-deny created
deployment.apps/burst created
```

While the second Pod waits, the lab tries a move. A cluster that is still
provisioning a Machine cannot be moved, and `clusterctl` says so. The refusal
is the point of this step: the move is safe only once the cluster is stable.
The script made an empty directory called `refused` first, because the command
fails if its target directory does not exist. The command is otherwise the one
that step 19 runs for real.

```bash
clusterctl move --namespace p19-08-clusters --to-directory refused --config clusterctl.yaml
```

<!-- gate: output -->
```
Moving to directory...
Discovering Cluster API objects
Error: failed to get object graph: failed to check for provisioned infrastructure: cannot start the move operation while "/, Kind=" p19-08-clusters/p19-08-wl-md-0-qj89c-bf4gw-lqn79 is still provisioning the node
```

The timeline helper samples the Machines, Nodes and Pods over time until the
burst is done. It is a lab helper from the script, not a kubectl command. Its
clock starts when the Deployment is applied, so the times below include the
autoscaler noticing the Pending Pod and the creation of the new Machine. The
first sample is at +16 s because the script first waited for the third Machine
to exist and tried the move above:

```bash
timeline scale_snap 900 burst_done
```

<!-- gate: output -->
```
+16s md.replicas=2 machines=3 nodes=2 pods= 1 Pending, 1 Running,
+34s md.replicas=2 machines=3 nodes=3 pods= 1 Pending, 1 Running,
+77s md.replicas=2 machines=3 nodes=3 pods= 2 Running,
done after 77s
```

The MachineDeployment had already gone from one replica to two, and the third
Machine existed, at the first sample (+16 s). The third Node was listed by the
+34 s sample. Both Pods were Running at +77 s, counted from the apply of the
Deployment. That is the whole path: detection, the new Machine, its Node
joining, and the Pod starting. It is one run on one runner.

Which Pod landed on which Node:

```bash
wk -n p19-08-demo get pods -o wide --no-headers | awk '{print $1, $3, $7}' | sed -E 's/-[a-z0-9]{5,10}-[a-z0-9]{5}/-<hash>/'
```

<!-- gate: output -->
```
burst-<hash> Running p19-08-wl-md-0-qj89c-bf4gw-lqn79
burst-<hash> Running p19-08-wl-md-0-qj89c-bf4gw-vmbzw
```

The events show why the Pods waited:

```bash
wk -n p19-08-demo get events -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'TriggeredScaleUp|FailedScheduling' | sort -u | cut -c1-200
```

<!-- gate: output -->
```
FailedScheduling       0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 1 No preemption victims found for incoming pod, 1 Preemptio
FailedScheduling       0/3 nodes are available: 1 Insufficient cpu, 2 node(s) had untolerated taint(s). preemption: 0/3 nodes are available: 1 No preemption victims found for incoming pod, 2 Preemptio
TriggeredScaleUp       pod triggered scale-up: [{MachineDeployment/p19-08-clusters/p19-08-wl-md-0-qj89c 1->2 (max: 2)}]
```

The `FailedScheduling` events with `Insufficient cpu` are the signal the
autoscaler acts on: one node had no room for the second Pod. Nodes with an
untolerated taint are nodes the Pods cannot use at all, such as the control
plane. The transcript does not say which node carried which taint, so read the
two `FailedScheduling` lines as the Pod being tried again while the cluster
changed from two nodes to three. The `TriggeredScaleUp` event names the
MachineDeployment and the change, `1->2`, capped by the maximum of 2.

The autoscaler's own log records the decision:

```bash
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'scale-up|scale up' | head -3 | cut -c1-220
```

<!-- gate: output -->
```
I1219 05:58:42.841927       1 orchestrator.go:168] "Final scale-up plan" iterationId="5db3b4eb-2" scaleUpInfos="[{MachineDeployment/p19-08-clusters/p19-08-wl-md-0-qj89c 1->2 (max: 2)}]"
I1219 05:58:42.841964       1 executor.go:148] "Scale-up: setting group size" iterationId="5db3b4eb-2" nodeGroupId="MachineDeployment/p19-08-clusters/p19-08-wl-md-0-qj89c" size=2
I1219 05:58:44.041711       1 trigger.go:142] Autoscaler loop triggered immediately after a scale up
```

Step 18 removes the load and watches the way back. Deleting the Deployment
leaves both workers empty, and the autoscaler removes one of them, down to the
minimum of one, once it has been unneeded for the one-minute setting:

```bash
wk -n p19-08-demo delete deployment burst
```

<!-- gate: output -->
```
deployment.apps "burst" deleted from p19-08-demo namespace
```

```bash
timeline scale_snap 900 'kubectl -n p19-08-clusters get machinedeployment -o jsonpath="{.items[0].spec.replicas}" | grep -qx 1 && machines_ok 2 v1.37.0'
```

<!-- gate: output -->
```
+1s md.replicas=2 machines=3 nodes=3 pods= 2 Completed,
+5s md.replicas=2 machines=3 nodes=3 pods=
+87s md.replicas=1 machines=3 nodes=3 pods=
+91s md.replicas=1 machines=2 nodes=2 pods=
done after 91s
```

```bash
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'scale-down|scale down|removing' | head -3 | cut -c1-220
```

<!-- gate: output -->
```
I1219 06:01:06.710323       1 klogx.go:87] Considering node p19-08-wl-md-0-qj89c-bf4gw-vmbzw for standard scale down
I1219 06:01:06.716075       1 actuator.go:176] "Scale-down: removing empty node" iterationId="5db3b4eb-16" node="p19-08-wl-md-0-qj89c-bf4gw-vmbzw"
I1219 06:01:06.716605       1 actuator.go:307] "Scale-down: waiting before trying to delete nodes" iterationId="5db3b4eb-16" delay="5s"
```

The MachineDeployment is back to one replica at +87 s, and the Machine
of the removed Node is gone at +91 s. The autoscaler removed
`md-0-qj89c-bf4gw-vmbzw`, and `md-0-qj89c-bf4gw-lqn79` stayed. The log line `Scale-down: removing empty node` is
the decision. Read this step next to the autoscaling triage table in
[04.04, section 14][c0404]. The cluster-autoscaler column of that table names
the Pod event, the node group size and the unneeded time. Here the Pod event
was `TriggeredScaleUp` and not `NotTriggerScaleUp`, because the node group
could grow (`max: 2`). The unneeded time was the lab's 1m against a default
of 10m. This is the guide's one cluster-autoscaler run on real nodes, and it
is one small cluster, not a model of how a fleet behaves. The KWOK paragraph
in the same 04.04 section explains why fake nodes and an autoscaler that
manages real nodes never share a cluster. Scale from zero was not run here.

### Step 19: clusterctl move to a directory

`clusterctl move` moves the Cluster API objects of a workload cluster to
another management cluster. With `--to-directory` it writes the same objects
to files instead. The lab uses that form on the stable cluster, after the
provisioning Machine from step 17 has finished. The subshell sets the umask
first, so every file is created private:

```bash
(umask 077; mkdir moved; clusterctl move --namespace p19-08-clusters --to-directory moved --config clusterctl.yaml)
```

<!-- gate: output -->
```
Moving to directory...
Discovering Cluster API objects
Starting move of Cluster API objects Clusters=1
Moving Cluster API objects ClusterClasses=1
Saving files to moved
```

The move wrote one file per object. Count the files, then count them by kind:

```bash
ls moved | wc -l
```

<!-- gate: output -->
```
29
```

```bash
ls moved | cut -d_ -f1 | sort | uniq -c | sort -rn
```

<!-- gate: output -->
```
      7 Secret
      4 DevMachineTemplate
      2 MachineHealthCheck
      2 Machine
      2 KubeadmConfigTemplate
      2 KubeadmConfig
      2 DevMachine
      1 MachineSet
      1 MachineDeployment
      1 KubeadmControlPlaneTemplate
      1 KubeadmControlPlane
      1 DevClusterTemplate
      1 DevCluster
      1 ClusterClass
      1 Cluster
```

The seven Secrets are the ones the cluster owns, and one of them is the
cluster's certificate authority. Check the file mode of the CA Secret, and
confirm that its private key is in the file:

```bash
ls -l moved/Secret_p19-08-clusters_p19-08-wl-ca.yaml | cut -c1-10
grep -c 'tls.key' moved/Secret_p19-08-clusters_p19-08-wl-ca.yaml
```

<!-- gate: output -->
```
-rw-------
```

<!-- gate: output -->
```
1
```

The move paused the Cluster while it ran and unpaused it afterwards. Confirm
that the pause flag is clear:

```bash
kubectl -n p19-08-clusters get cluster p19-08-wl -o jsonpath='spec.paused={.spec.paused}{"\n"}'
```

<!-- gate: output -->
```
spec.paused=
```

The directory is a secret. It holds the CA private key and the kubeconfig in
plain YAML, so treat it like the Secrets it contains. Keep it in a directory
that only you can read, and delete it when you are done with it.

The file form is not a backup. The
[move documentation][ref8]
says the move is not a backup tool. The status subresource is never restored,
and the source Cluster is paused while the move runs. `--to-directory` and
`--from-directory` replace the backup and restore commands that
clusterctl once had, and they carry the same limits.

Moving a cluster between two management clusters follows the same command with
`--to-kubeconfig`. The target management cluster needs its providers installed
first, at the same or a newer version. The source Cluster is paused, and the
move waits for the block-move annotations to clear. The lab does not run that
move. A second management cluster is not part of this chapter's run, so the
steps are cited, not run.

### Step 20: The footprint of the whole run

The footprint is the memory and CPU each container uses, sampled at the end of
the run. The peaks are the highest value of each phase, sampled through the
whole run. The lab runs the phases in this order: start, init, workload-up,
version-bump, mhc, autoscaler, scale-up, scale-down, move and end. A phase
appears in the peaks only if the sampler took at least one reading in it. The
move phase was too short for that in this run, so it has no row.

```bash
footprint
```

<!-- gate: output -->
```
NAME                               MEM USAGE / LIMIT     CPU %
p19-08-wl-md-0-qj89c-bf4gw-lqn79   119.8MiB / 15.61GiB   1.27%
p19-08-wl-dsj4l-zdsqp              569.8MiB / 15.61GiB   9.90%
p19-08-wl-lb                       30.59MiB / 15.61GiB   0.24%
p19-08-mgmt-control-plane          1.299GiB / 15.61GiB   17.45%
total: 2049 MiB in 4 containers
some avg10=0.00 avg60=0.00 avg300=0.00 total=116
full avg10=0.00 avg60=0.00 avg300=0.00 total=83
```

The phase peaks, from the same run:

```bash
peaks
```

<!-- gate: output -->
```
start         peak   451 MiB in 1 containers, memory pressure some avg10 max 0.00
init          peak  1103 MiB in 1 containers, memory pressure some avg10 max 0.00
workload-up   peak  1827 MiB in 4 containers, memory pressure some avg10 max 0.00
version-bump  peak  2354 MiB in 5 containers, memory pressure some avg10 max 0.00
mhc           peak  1940 MiB in 4 containers, memory pressure some avg10 max 0.00
autoscaler    peak  1988 MiB in 4 containers, memory pressure some avg10 max 0.00
scale-up      peak  2147 MiB in 5 containers, memory pressure some avg10 max 0.00
scale-down    peak  2156 MiB in 5 containers, memory pressure some avg10 max 0.00
end           peak  2049 MiB in 4 containers, memory pressure some avg10 max 0.00
whole run     peak  2354 MiB
```

The whole run peaked at 2,354 MiB, about 2.3 GiB, during the version bump.
That phase had five containers, because the upgrade surged a second control
plane Machine beside the first. The autoscaler's second worker also made five
containers, and the scale-up and scale-down phases peaked at 2,147 and 2,156
MiB. About 2.3 GiB is the measured figure. The script header asks for about
4.6 GiB of free memory, which is twice that peak, as headroom for the host.
Nothing in the script checks it.

The footprint counts containers, not Pods. Each Node in this lab is a
container, so the four rows are the management node, the workload control
plane, the workload worker and the load balancer. The Pods of the demo
workload do not appear, because they run inside the worker's container.

The PSI lines are the pressure stall information for memory. Every
`some avg10` in both outputs is 0.00. The lab did not run short of memory at
any phase, so the peaks are the cost of the run, not a sign of a stall.

### Step 21: Clean up

Delete the workload cluster. Its Machines and their containers go with it:

```bash
kubectl -n p19-08-clusters delete cluster p19-08-wl --wait=true --timeout=300s
docker ps -a --format '{{.Names}}' | grep -c '^p19-08-wl'
docker ps --format '{{.Names}}'
```

<!-- gate: output -->
```
cluster.cluster.x-k8s.io "p19-08-wl" deleted from p19-08-clusters namespace
```

<!-- gate: output -->
```
0
```

<!-- gate: output -->
```
p19-08-mgmt-control-plane
```

Only the management cluster's container is left. The script then deletes the
kind cluster itself. The images that were pulled during the run stay in the
Docker cache, so the next run starts faster.

## Bare metal and the other providers

Cluster API does not need a cloud. A provider only has to create a Machine
from a machine template and report back when that Machine is ready. Every
provider that does this drives the same objects this chapter uses: Cluster,
KubeadmControlPlane, MachineDeployment, Machine and MachineHealthCheck.

Bare metal changes who supplies the machine. A cloud API hands out a VM in
seconds. On bare metal, a server has to be inventoried, imaged and powered on
before it can join. The provider does that work, and the objects you write
stay the same. You still apply a Cluster, and you still scale a
MachineDeployment. Only the Machine's infrastructure object changes.

The lab in this chapter used one provider, Docker (CAPD), so no bare-metal
provider ran in the recorded run. This section is reading, from the sources
named in each item.

### Metal3, Tinkerbell and Sidero

Their status differs, so check each project page before you choose one.

- **Metal3** is a CNCF project at the Incubating maturity level, since
  2025-08-14 ([project page][cncf-metal3]). Its Cluster API provider is CAPM3.
  The latest release is v1.14.4, published 2026-12-17
  ([releases][capm3-rel]). A provider release pairs with a Cluster API
  minor: CAPM3 v1.14.4 builds against Cluster API v1.14.5, and a v1.15 release of
  CAPM3 was still a release candidate on 2026-12-18, so it does not pair with
  the v1.15.1 this chapter pins.
- **Tinkerbell** is a CNCF Sandbox project, accepted on 2020-11-10
  ([project page][cncf-tinkerbell]). Its Cluster API provider is CAPT, and
  the latest release, v0.7.0, was published on 2026-04-27
  ([releases][capt-rel]).
- **Sidero Metal** is a provider whose README says Sidero Labs is no longer
  actively developing it. The README points to Omni's bare-metal
  infrastructure provider. Support comes from the community unless a contract
  covers it. Its README's compatibility table stops at the v1beta1 contract,
  which Cluster API stops serving in v1.16. The latest release is v0.6.15, published 2026-09-22
  ([repository][sidero]).

The Talos providers, CABPT and CACPPT, moved to community maintenance on
2026-08-19 ([announcement][talos-capi]). [10.08][c1008] has the section
[Cluster API on bare metal][c1008-bm] for that change, and this chapter does
not repeat it.

### The distributions table lives in 10.08

The choice of Kubernetes distribution for a bare-metal node, whether k3s,
k0s, RKE2 or Talos, is compared in [Distributions: what each one
changes][c1008-dist].

## Cited, not run

The recorded run used one provider, one runner and one workload cluster. The
items below are features that this chapter names but does not run. Each one
has its source.

- **Moving a workload cluster to a second management cluster.**
  `clusterctl move --to-kubeconfig` pauses the source Cluster, needs the
  target providers at the same or a newer version, and does not restore
  status. A second management cluster does not fit beside the first on a
  laptop. The lab ran only `--to-directory`, and the refusal while a Machine
  provisions. Source: [the move reference][ref8].
- **Remediating a control plane Machine.** After the cluster is initialized,
  a KubeadmControlPlane Machine is remediated only when at least two control
  plane Machines exist and etcd quorum is kept. Before initialization the
  check can replace a single Machine. Source: [health checking][hc].
- **Rolling the control plane with `maxSurge: 0`.** The KubeadmControlPlane
  field accepts the absolute number 1 or 0, and defaults to 1. The lab rolled
  the default. Source: [`control-plane-components.yaml`][kcp-crd] of v1.15.1.
- **CoreDNS in a control plane roll.** KubeadmControlPlane does not upgrade
  CoreDNS unless `dns.imageTag` is set. Source: [the upgrade guide][upgrades].
- **Scale from zero.** The autoscaler's clusterapi provider makes it an
  opt-in through the infrastructure provider, with extra RBAC. The lab granted
  that RBAC because the Dev provider asked for it, and did not scale from
  zero. Source: [the provider README][ref3].
- **Calico as the CNI.** The quick start applies Calico. The lab used the
  CNI that the node image already carries. Source: [the quick
  start][quickstart].
- **A VM-backed infrastructure provider.** A provider that builds its Machines
  from virtual machines. The lab ran the Docker provider only. Source: [the
  quick start][quickstart], which lists the providers.
- **In-place updates and worker version pinning.** Both are Alpha. Their gates
  are `InPlaceUpdates` and `ClusterTopologyWorkerVersionPinning`. Source:
  [the feature gates page][gates].
- **The macOS and Colima kubeconfig fallback.** The script falls back to
  `kind get kubeconfig` when the Secret's address is not reachable. It is
  written in the script and was exercised only in a local prototype, not in
  the recording. Source: [the quick start][quickstart].
- **Bare-metal providers.** Metal3, Tinkerbell and Sidero, above, with their
  sources.
- **Changing a ClusterClass.** An in-place edit reaches every Cluster that
  uses the class, and rotating a template or rebasing one Cluster at a time
  limits the blast radius. The lab changed no class after it created the
  Cluster. Source: [the page on changing a ClusterClass][change-cc].
- **Upgrading the providers.** `clusterctl upgrade plan` and `clusterctl
  upgrade apply` move the installed providers, and upgrade cert-manager when
  needed. They do not upgrade Cluster API objects. Source: [the upgrade
  reference][ref9].

## How it works under the hood

Four mechanisms explain most of what the lab showed. Each one ends with the
step where you can see it.

**The topology controller.** A ClusterClass holds templates and patches. The
Cluster holds the topology: its version, its control plane, its workers and
its variables. The controller renders the class patches for each Cluster,
using the built-in variables, and writes the result into the objects the
Cluster owns. [The operating guide][operate] describes the fields.

A change to the class reaches every Cluster that uses it. The
[page on changing a ClusterClass][change-cc] names two strategies. One is a
new ClusterClass with the change in it, and a rebase of the Clusters one at a
time, which works like a canary. The other is an in-place edit, which "is
immediately propagated to all the Clusters already using the modified
ClusterClass". A change to a machine template's spec rolls the Machines of
every Cluster that picks it up, and the page's recommended way to change a
template is rotation: create a new template and point the class at it. This
chapter did not run a class change.

The class has to reconcile before a Cluster can use it. Step 5 applied the
templates and then the class, and the class reported `VARIABLES READY True`
after three seconds. In an earlier attempt, which is not recorded here, the
Cluster was applied before its class had reconciled. It stayed Pending for the
seven minutes the script waited, and the server-side dry run of the refused
Cluster was admitted with the warning "this ClusterClass hasn't been
successfully reconciled". The class also checks its variables when a Cluster
uses it, which is the refusal in step 6.

**How CAPD builds a Machine.** CAPD is the Docker infrastructure provider. It
is for development only, as the quick start says. For each DevMachine, it runs
a container from a `kindest/node` image. The image comes from CAPD's own table
of node images for kind v0.33, and each entry is pinned by digest. For a
version that is not in the table, CAPD uses `kindest/node` with that version
as the tag. kubeadm runs inside the container and does the work the bootstrap
provider asks for ([the image table][mapper]). The Cluster also got a load
balancer container from `kindest/haproxy`, in front of the control plane
(step 6). The workload kubeconfig is a Secret in the Cluster's namespace,
next to the CA Secrets (step 7). Read it with `clusterctl get kubeconfig`
rather than copying a Secret by hand.

**How a MachineHealthCheck decides.** A MachineHealthCheck selects Machines
and compares each Machine's Node with the unhealthy conditions in its checks.
A condition such as `Ready` set to `Unknown` or `False` has to last for the
timeout in the check before the Machine counts as unhealthy. The class sets
these checks for you, and the Cluster's topology can override them. In the
lab, the worker's topology override set a 60-second timeout (step 12).

Three rules limit what the check touches. Only Machines owned by a MachineSet,
a MachineDeployment or a KubeadmControlPlane are remediated, so a bare Machine
is left alone. The annotations `cluster.x-k8s.io/skip-remediation` and
`cluster.x-k8s.io/paused` stop remediation, and so does a paused Cluster. The
short-circuit is `remediation.triggerIf` with `unhealthyLessThanOrEqualTo`: it
stops remediation when too many Machines are unhealthy at once, and its
default is 100 percent, which never stops it ([health checking][hc]).

Step 13 stopped the worker's container. The Machine was marked unhealthy and
deleted at about +112 seconds. Its replacement was Running at +132 seconds.
The time before the Node's Ready condition changed was not measured. CAPD does
not restart a stopped container, so the DevMachine stays Exited until
remediation replaces it.

**How the autoscaler maps a node to a Machine.** The clusterapi provider in
cluster-autoscaler reads its node groups from the MachineDeployments, and the
min and max annotations on the MachineDeployment set the range. Given a Node,
it finds the Machine whose provider ID matches the Node's `spec.providerID`
([the provider source][ca-controller]). That is how a Node that is empty, or
a Pod that cannot fit, ends in a change to one MachineDeployment. Scale-up and
scale-down both go through the MachineDeployment's `replicas`.

For that reason the topology must not set `replicas` on a worker that the
autoscaler manages. A value in the topology is the number the Cluster asks
for, and the topology controller would write it back over the autoscaler's
changes ([autoscaling guide][ref5]). Step 15 removed the value and added the
annotations. The MachineDeployment then stayed at one replica, which is its
minimum. Steps 16 to 18 show both directions: one to two in 77 seconds, counted from
the apply of the Deployment, so it includes the autoscaler's detection and the
creation of the Machine, and back to one in 87 seconds, with
`--scale-down-unneeded-time` at 1m.

## Production notes

> **In production:** Run the management cluster highly available, and back
> it up on its own schedule. The lab's management cluster was one kind node,
> which is neither. `clusterctl move` is not a backup, and its limits are in
> [the move reference][ref8]. The backup approach for a cluster is in
> [08.02][c0802]. Step 19 wrote the objects to a directory, and that output is
> not a backup either.

> **In production:** Upgrade the providers and cert-manager with
> `clusterctl upgrade`, and keep the management cluster inside the supported
> window. v1.15.1 supports management clusters on Kubernetes v1.34.x to
> v1.38.x ([versions page][versions]). cert-manager v1.21.3 is the version
> clusterctl v1.15 installs by default ([init reference][ref10]). The lab did
> not run an upgrade of the providers.

> **In production:** Use a real infrastructure provider. The quick start says
> CAPD is for development only. The upstream ClusterClass quick start also
> mounts the host's Docker socket into every workload Machine. The lab's class
> drops that mount.

> **In production:** Give the autoscaler scoped credentials. The upstream
> example ClusterRole covers the MachineDeployments, the Machines and
> MachinePools across the cluster. A Role in the Cluster's namespace was not
> enough in the lab: the machinepools informer lists cluster-wide, and it was
> forbidden. Grant what the autoscaler's log asks for, and read the forbidden
> lines in its log before you widen anything. The workload credential is the
> larger risk: the lab used a ServiceAccount token that expires after two
> hours, and a production autoscaler needs a way to renew it, or a longer
> lived credential that you rotate.

> **In production:** Set `unhealthyLessThanOrEqualTo` to a value below 100
> percent. With the default, nothing stops remediation, even when most of a
> pool is unhealthy at once. Choose a limit that fits how many Machines you
> can lose together.

> **In production:** Keep the Cluster objects in Git, and let GitOps apply
> them, as [07.04][c0704] describes. A change to a class or a version is then
> a reviewed commit, not an edit in the cluster.

> **In production:** Move to v1beta2 before v1.16, which is due in April 2027.
> v1beta1 has been deprecated since v1.11, and it stops being served in v1.16.
> Find the manifests and tools that still use it now. Source: [the versions
> page][versions].

## Quick Reference

These are the commands the lab runs for this chapter. The script is
[labs/19-08.sh][labs-19-08-sh]. The patch below shows only the version change.
The lab's patch also set the worker rollout (step 11).

| Task | Command | Lab step |
|---|---|---|
| Install pinned providers | `clusterctl init`, each provider at v1.15.1 | 3 |
| Describe a cluster and its objects | `clusterctl describe cluster` | 6 |
| Fetch a workload kubeconfig | `clusterctl get kubeconfig` | 7 |
| Change the Kubernetes version | a JSON patch on `spec.topology.version` | 11 |
| List the health checks | `kubectl get machinehealthcheck` | 12 |
| Move the objects to a directory | `clusterctl move --to-directory` | 19 |

```bash
clusterctl init --config clusterctl.yaml --core cluster-api:v1.15.1 --bootstrap kubeadm:v1.15.1 --control-plane kubeadm:v1.15.1 --infrastructure docker:v1.15.1 --wait-providers
clusterctl describe cluster p19-08-wl -n p19-08-clusters
(umask 077; clusterctl get kubeconfig p19-08-wl -n p19-08-clusters > wl.kubeconfig)
kubectl -n p19-08-clusters patch cluster p19-08-wl --type json -p '[{"op":"replace","path":"/spec/topology/version","value":"v1.37.0"}]'
kubectl -n p19-08-clusters get machinehealthcheck
(umask 077; mkdir moved; clusterctl move --namespace p19-08-clusters --to-directory moved --config clusterctl.yaml)
```

The `get kubeconfig` line writes an admin credential to `wl.kubeconfig`. The
umask makes the file private. Treat it as a secret, and delete it when you
are done. The `move
--to-directory` line writes every object the cluster owns to `moved`, Secrets
and the CA key included. The umask keeps the files private, and question 2
below covers what to do with the directory.

### A Cluster skeleton

This is a fragment of a `Cluster`, with no `kind:` line. Fill in the names
your ClusterClass uses. The class must declare the `podSecurityStandard`
variable as required with an `enum`, and the Cluster must set it. Leave
`replicas` out of the worker entry when an autoscaler owns the count.

```yaml
spec:
  topology:
    classRef:
      name: <ClusterClass name>
    version: v1.37.0
    variables:
      - name: podSecurityStandard
        value: {enforce: restricted, audit: restricted, warn: restricted}
    controlPlane:
      replicas: 1
    workers:
      machineDeployments:
        - class: <worker class name>
          name: md-0
          # replicas: left out when cluster-autoscaler owns the count
          rollout:
            strategy:
              type: RollingUpdate
              rollingUpdate:
                maxSurge: 0        # the old worker goes first
                maxUnavailable: 1  # with one worker, capacity is lost during the swap;
                                   # use a surge of 1 where memory allows
```

### Autoscaler annotations

The cluster-autoscaler reads its bounds from two annotations on the
MachineDeployment. With ClusterClass, put them under
`workers.machineDeployments[].metadata.annotations`:

```yaml
metadata:
  annotations:
    cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size: "1"
    cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size: "2"
```

### Checklist

- **Pin.** Name every provider version in `clusterctl init`, and pin each
  image by digest in the `images` section of `clusterctl.yaml`. The
  [configuration reference][clusterctl-configuration] has the override syntax.
- **Verify.** Before you run a downloaded `clusterctl` or manifest, check
  its SHA-256 against the digest that GitHub publishes for the release. The
  [v1.15.1 release page][rel1151] lists the assets.
- **Label.** Give every namespace its Pod Security labels, at the lowest
  level that works. The provider manifest labels `capd-system` as
  `privileged`, and no other namespace should carry that label. The lab
  relabels `capd-system` to keep `audit` and `warn` at `restricted`, and labels
  the other four namespaces that `clusterctl init` creates `restricted` for
  all three modes (step 4).
- **Scope.** Give each identity the narrowest scope it needs. Give the
  autoscaler a ClusterRole in the management cluster for the Cluster API kinds
  it uses, and a ServiceAccount token with a ClusterRole of its own in the
  workload cluster. Never hand it the admin kubeconfig (step 14).

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **Why is `capd-system` the only privileged namespace in this lab, and what
   does the Docker socket give?**
    <details><summary>Show answer</summary>

    The Docker provider's controller, `capd-manager`, creates the containers
    that act as nodes. It runs privileged and mounts `/var/run/docker.sock`
    from the host as a `hostPath`. The other three provider Deployments carry
    a restricted-compatible securityContext (`runAsNonRoot`, drop `ALL`,
    `seccompProfile` `RuntimeDefault`), so they admit under the cluster
    default. The socket is the part to worry about. Whoever can send requests
    to the Docker daemon can start a container with any mount and any
    privilege, which is root on the host. That is why the namespace is
    privileged, why its `audit` and `warn` labels stay at `restricted`, and why
    the Docker provider is for development only.

    </details>

2. **What does `move --to-directory` leave on disk, and who may read it?**
    <details><summary>Show answer</summary>

    One YAML file per object. Seven of them were Secrets in the recorded run,
    and the CA Secret's file holds `tls.key`. The lab ran the command under
    `umask 077`, and the CA file's mode was `-rw-------`. Anyone who can read
    those files can take the cluster's CA key and its credentials, so only the
    owner of the directory should be able to. Keep it off shared storage and
    out of backups you do not control, and delete it once you are done.

    </details>

3. **Why is the admin kubeconfig more than the autoscaler needs, and what
   did the lab give it instead?**
    <details><summary>Show answer</summary>

    The kubeconfig from `clusterctl get kubeconfig` authenticates as
    `kubernetes-admin` in the group `system:masters`, which is full access to
    the workload cluster, every Secret and every RBAC object included. The
    autoscaler reads Pods and Nodes there, and the changes it makes go to the
    management cluster through its own ServiceAccount. The lab gave it a
    ServiceAccount token in the workload cluster, with a ClusterRole that has
    no rule for Secrets or RBAC. `auth can-i` showed that it can list nodes
    and cannot get Secrets or create ClusterRoleBindings.

    </details>

4. **Why does the control plane roll before the workers?**
    <details><summary>Show answer</summary>

    Cluster API upgrades the control plane first, so the API server is at the
    new version before any kubelet is. The Kubernetes version skew policy does
    not allow a kubelet to be newer than the API server it talks to. In the
    lab, the control plane took a new Machine first, and the old one was
    deleted only after the new one was Running. [19.07][c1907] covers the skew
    rules in full.

    </details>

5. **What does `maxSurge: 0` cost on a cluster with one worker?**
    <details><summary>Show answer</summary>

    With `maxSurge: 0` and `maxUnavailable: 1`, the one worker is deleted
    before its replacement is created, so the cluster has no worker for the
    time the swap takes. In the recorded run the old worker went to Deleting at
    +75 s and the replacement was first listed at +100 s. The time with no Ready
    worker was not measured. Pods that need a worker wait for the
    replacement. The default surge of 1 creates the new Machine first and
    keeps capacity, at the price of one more Machine's memory for a while.

    </details>

6. **Why must the topology's `replicas` be unset when an autoscaler is in
   use?**
    <details><summary>Show answer</summary>

    With ClusterClass the Cluster's topology is the single point of control
    for the cluster. A fixed replica count there competes with the count the
    autoscaler sets on the MachineDeployment. Leave the field out and put the
    min and max annotations under `metadata.annotations` of the worker entry.
    The MachineDeployment's replicas then start inside that range, and the
    autoscaler owns the count from there.

    </details>

7. **What can a MachineHealthCheck not remediate?**
    <details><summary>Show answer</summary>

    Only Machines owned by a MachineSet, a MachineDeployment or a
    KubeadmControlPlane are remediated, so a bare Machine is left alone. After
    the cluster is initialized, a control plane Machine is remediated only when
    at least two control plane Machines exist and etcd quorum stays. A single
    replica is not remediated then, though before initialization the check can
    replace it. A paused Cluster, or a Machine with
    the `cluster.x-k8s.io/skip-remediation` annotation, is not remediated
    either. A MachineHealthCheck also does not repair the cause. It deletes
    the Machine and the owning set creates a new one.

    </details>

8. **Why was a namespaced Role not enough for the autoscaler?**
    <details><summary>Show answer</summary>

    The provider's README suggests a Role in the Cluster's namespace. In the
    lab's local prototype, the autoscaler's machinepools informer listed
    across all namespaces, so a namespaced Role left it forbidden. The
    upstream example manifest uses a ClusterRole. With the Docker provider the
    autoscaler also needed `devmachinetemplates` and `selfsubjectaccessreviews`,
    which the README describes for scale from zero.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.2: Deployment Models. It covers
  the lifecycle posture of a production cluster. The guide's [reading
  list][further-reading] pairs it with [08.01][c0801].
- [The Cluster API Book][capi-book], the project's main documentation, for
  every concept in this chapter.
- [The Cluster API quick start][quickstart], the Docker setup the lab follows.
- [Operating a ClusterClass-based cluster][operate], for the topology fields
  used above.
- [Cluster autoscaling][ref5], for the annotations and the topology rules.
- [The Cluster API provider for cluster-autoscaler][ref3], for the flags and
  the RBAC.
- [Health checking][hc] and [upgrading a cluster][upgrades], for the two Day 2
  operations the lab ran.

[c0101]: ../01-core-workloads/01-pods.md
[c0101-baseline]: ../01-core-workloads/01-pods.md#baseline
[c0103]: ../01-core-workloads/03-resources-and-qos.md
[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0404]: ../04-scheduling/04-scheduler-configuration-and-scale-testing.md#14-autoscaling-triage
[c0501]: ../05-security/01-authn-authz-rbac.md
[c0502]: ../05-security/02-pod-security.md
[c0503]: ../05-security/03-supply-chain.md
[c0606]: ../06-production-readiness/06-capacity-and-cost.md#the-full-loop-with-the-cluster-autoscaler
[c0704]: ../07-delivery/04-gitops-argocd.md
[c0801]: ../08-day-2-operations/01-cluster-lifecycle.md
[c0802]: ../08-day-2-operations/02-backup-and-dr.md
[c0803]: ../08-day-2-operations/03-troubleshooting-playbook.md
[c1002]: ../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md
[c1008]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md
[c1008-bm]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md#cluster-api-on-bare-metal
[c1008-dist]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md#distributions-what-each-one-changes
[c1904]: 04-node-maintenance-and-failure.md
[c1907]: 07-upgrades-certificates-and-version-skew.md
[further-reading]: ../appendix/D-further-reading.md
[labs-19-08-sh]: ../examples/security-lab/labs/19-08.sh
[evidence-19-08-txt]: ../examples/security-lab/evidence/19-08.txt
[50450818884]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50450818884
[capi-book]: https://cluster-api.sigs.k8s.io/
[concepts]: https://cluster-api.sigs.k8s.io/user/concepts
[quickstart]: https://cluster-api.sigs.k8s.io/user/quick-start
[versions]: https://cluster-api.sigs.k8s.io/reference/versions.html
[rel1151]: https://github.com/kubernetes-sigs/cluster-api/releases/tag/v1.15.1
[gates]: https://cluster-api.sigs.k8s.io/reference/feature-gates.html
[hc]: https://cluster-api.sigs.k8s.io/user/guide/lifecycle/healthchecking.html
[upgrades]: https://cluster-api.sigs.k8s.io/user/guide/lifecycle/upgrades.html
[operate]: https://cluster-api.sigs.k8s.io/user/guide/configuration/cluster-class/operate-cluster.html
[change-cc]: https://cluster-api.sigs.k8s.io/user/guide/configuration/cluster-class/change-clusterclass.html
[clusterctl-configuration]: https://cluster-api.sigs.k8s.io/reference/clusterctl/configuration.html
[kcp-crd]: https://github.com/kubernetes-sigs/cluster-api/releases/download/v1.15.1/control-plane-components.yaml
[mapper]: https://github.com/kubernetes-sigs/cluster-api/blob/v1.15.1/test/infrastructure/kind/mapper.go
[skew]: https://kubernetes.io/releases/version-skew-policy/
[ref3]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.37.0/cluster-autoscaler/cloudprovider/clusterapi/README.md
[ca-controller]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.37.0/cluster-autoscaler/cloudprovider/clusterapi/clusterapi_controller.go
[ca-example]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.37.0/cluster-autoscaler/cloudprovider/clusterapi/examples/deployment.yaml
[ref4]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[ref5]: https://cluster-api.sigs.k8s.io/user/guide/lifecycle/autoscaling.html
[ref8]: https://cluster-api.sigs.k8s.io/reference/clusterctl/commands/move.html
[ref9]: https://cluster-api.sigs.k8s.io/reference/clusterctl/commands/upgrade.html
[ref10]: https://cluster-api.sigs.k8s.io/reference/clusterctl/commands/init.html#cert-manager
[cncf-metal3]: https://www.cncf.io/projects/metal3/
[capm3-rel]: https://github.com/metal3-io/cluster-api-provider-metal3/releases
[cncf-tinkerbell]: https://www.cncf.io/projects/tinkerbell/
[capt-rel]: https://github.com/tinkerbell/cluster-api-provider-tinkerbell/releases
[sidero]: https://github.com/siderolabs/sidero
[talos-capi]: https://siderolabs.com/blog/talos-linux-capi-community-maintenance/
