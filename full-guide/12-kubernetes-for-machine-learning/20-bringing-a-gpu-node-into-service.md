# Bringing a GPU node into service: drivers, toolkit, acceptance and sharing

> A new or repaired GPU node takes no work until a gate passes it. This
> chapter builds that gate on a CPU stand-in, and names the controls that
> keep it honest on hardware the lab does not have.

**Estimated time:** ~35 min read · ~15 min hands-on (the lab is scripted;
the runner job took about 5 minutes)

**Prerequisites:**

- [12.02][c12-02]: the GPU stack's host access and the sharing table
- [12.11][c12-11]: the fake device plugin this chapter reuses
- [12.12][c12-12]: the failure loop, with its condition and its taint
- [12.16][c12-16]: Kueue queues, which this chapter uses without teaching
- [05.02][c05-02]: Pod Security and the baseline's fields

**You'll know after this:**

- read an image's `NVIDIA_REQUIRE_CUDA` against a node's driver, and say
  which clauses are ORed and which are ANDed
- say which toolkit versions CVE-2024-0132 and CVE-2025-23266 touch, what
  CDI mode changes, and where each number comes from
- run the loop of an unvalidated taint, a validation Job and a pass or fail
  decision
- compute busbw from algbw with the all-reduce factor, and say why the
  gate uses four ranks
- read the sharing config and the resource names it advertises, and say
  which mode isolates workloads
- turn fractional GPUs into a cost per tenant

<!-- tags: gpu, nvidia, drivers, cuda, container-toolkit, cve, acceptance,
kueue, mig, time-slicing, platform -->

This chapter runs on a CPU stand-in. The image configs it reads are real:
crane fetches them from the `nvidia/cuda` index by digest, and no layer is
pulled. The acceptance gate runs gloo on CPU with a threshold set for this
lab, so its number is not a GPU fleet figure. The sharing part uses a fake
device plugin that advertises resource names and shares nothing. Driver
behaviour, toolkit CVE exploitation, MIG and MPS behaviour, and every real
acceptance number are cited, not run.

## Why this exists

A new or repaired node arrives with three things the cluster did not choose.

The first is an image that sets `NVIDIA_VISIBLE_DEVICES=all`. The
`nvidia/cuda` base images set that by default, and they carry no `User`, so
they run as root ([Docker Hub][hub-cuda]).

The second is a privileged hook on every container start. On the affected
toolkit releases, a `createContainer` hook runs `nvidia-ctk` as a privileged
host process, and it inherits environment variables from the image
([Wiz][wiz]).

The third is a scheduler. A Ready node with free capacity gets Pods at once,
unless something stops it. Until the node is validated, something has to.

The scope is split across chapters. [12.02][c12-02] owns host access and the
sharing table. [12.12][c12-12] owns the failure loop, where a node gets the
taint `gpu.example.com/unhealthy` and the condition `GPUFatalXid`.
[19.04][c19-04] owns replacing hardware. This chapter owns the stretch from a
new or repaired node to a node that takes work. It touches no GPU.

## Mental model

A GPU node moves through a lifecycle. Each state has one owner. Two states,
burn-in and validated, are new in this chapter.

- **Provisioning.** The driver, the toolkit and the CDI spec are in place.
  Owner: the platform team, following
  [12.02][c12-02].
- **Burn-in.** The validation Job runs on the node while it carries the
  unvalidated taint. Owner: this chapter. New here.
- **Validated.** The gated run met its threshold. The controller removes the
  taint and sets a label. Owner: the controller. New here.
- **In service.** The node takes work through a Kueue flavor that selects its
  label. Owner: the scheduler and the queues.
- **Suspect.** A failure signal arrives, such as the `GPUFatalXid` condition.
  Owner: [12.12][c12-12].
- **Drained.** The node is cordoned and kept clear of new work. Owner:
  [12.12][c12-12].
- **Repair or RMA.** Hardware is swapped or sent back. Owner:
  [19.04][c19-04].
- **Burn-in again.** A repaired node returns unvalidated, and the gate runs
  again. Owner: this chapter.

Two rules make the gate hold. The first is the taint. A `NoSchedule` taint
keeps new Pods without a matching toleration off the node, and it does not
evict Pods already running. `NoExecute` evicts
([Kubernetes][taints]).
The gate relies on that difference.

The second rule is the door. A Kueue ResourceFlavor lists the toleration in
`spec.tolerations`, and Kueue copies it into the Workload Pod templates
([Kueue][kueue-flavor]). Only the
validation queue's flavor carries that toleration. Every other flavor leaves
the node alone.

What burn-in measures on a real node is set out in the references, not run
here. DCGM diagnostics run at levels 1 to 4, and the NCCL busbw figure is
compared with the hardware peak
([DCGM][dcgm], [nccl-tests][nccl]).
The lab's gloo run stands in for that step.

## Threats and controls

Three published toolkit CVEs bear on the gate: CVE-2024-0132, its bypass
CVE-2025-23359, and CVE-2025-23266, called NVIDIAScape, which is the hook
case. [The toolkit section](#the-toolkit-is-an-escape-path) lists the
affected and fixed versions with their sources. The operator pinned in
[12.02][c12-02] is v26.7.2, which ships toolkit v1.20.1, above every fixed
version ([values.yaml][values]). The NVIDIA bulletins returned HTTP 403 to an
automated client, so the numbers come from NVIDIA's CNA records, NVD and the
operator's security page.

| Threat | Control | Where it is checked |
|---|---|---|
| Toolkit hook escape: an image sets `LD_PRELOAD`, and a privileged `createContainer` hook loads it (CVE-2025-23266) | Toolkit at 1.17.8 or later. The inventory is compared with the three CVEs | Lab step 4; [NVD][nvd-23266] |
| Image with `NVIDIA_VISIBLE_DEVICES=all` asks for every GPU on the node | Generated CDI specs set the variable to `void`, which blocks device injection through it. GPUs come from the request | Cited, not run; the lab's step 16 check passes vacuously on kind. [CDI support][cdi] |
| New node takes production work as soon as it is Ready | The unvalidated taint, and one Kueue flavor with the toleration as the only door | Lab steps 10, 11 and 14; [taints][taints] |
| A Pod adds the unvalidated toleration itself | An admission policy refuses the toleration on any Pod that Kueue does not admit. Cited, not run in this lab | [ValidatingAdmissionPolicy][vap] |
| Over-privileged acceptance identity | RBAC cannot narrow patch on nodes to taints ([12.12][c12-12]). Give the controller its own identity, bound to no workload | Lab step 12 |
| Time-slicing has no isolation | Share time-sliced replicas only among workloads of one trust domain. The device plugin README says "if one workload crashes, they all do" | [device plugin README][dp] |
| Quota counts names, not capacity | Ten replicas on eight GPUs advertise 80 `nvidia.com/gpu`. Count the names the config advertises, and recheck after each sharing change | Lab step 20; [ClusterQueue][kueue-cq] |

Time-slicing and MPS are different things, and the sharing row above covers
only the first. MPS is experimental from device plugin v0.15.0, and it is not
supported on devices with MIG enabled
([device plugin README][dp]).
MIG is a hardware partition, and its behaviour is cited, not run.

## Diagrams

The lifecycle as a state diagram. Each transition names the evidence that
moves a node on.

```mermaid
stateDiagram-v2
    [*] --> Provisioning
    Provisioning --> BurnIn: drivers, toolkit and CDI in place
    BurnIn --> Validated: gated run meets threshold
    BurnIn --> Drained: run misses threshold, cordon and Event
    Validated --> InService: flavor admits the node
    InService --> Suspect: GPUFatalXid condition
    Suspect --> Drained: taint gpu.example.com/unhealthy
    Drained --> RepairOrRMA: hardware swapped or returned
    RepairOrRMA --> BurnIn: repaired node returns unvalidated
```

The gate as a flowchart. Step 14 is the first run, with no threshold. It
records the busbw of this node, a stand-in for the fleet baseline of its node
class.

```mermaid
flowchart TD
    A["Node joins with the unvalidated taint"] --> B["Plugin DaemonSet tolerates the taint"]
    B --> C["Kueue flavor with the toleration: validation queue only"]
    C --> D["Validation Job: four ranks, gloo on CPU"]
    D --> E{"Gated run meets threshold?"}
    E -- yes --> F["Controller removes the taint, sets the label"]
    E -- no --> G["Node cordoned, Event recorded"]
    F --> H["Flavors that select the label admit work"]
    G --> I["Repair path: 19.04"]
```

The `NVIDIA_REQUIRE_CUDA` grammar. The values below are placeholders, not a
real string. The shape matches the `nvidia/cuda` configs, which the lab reads
by digest ([Docker Hub][hub-cuda]).

```text
NVIDIA_REQUIRE_CUDA="cuda>=X.Y brand=B,driver>=N,driver<M brand=C,driver>=P"
                     \_______/ \________________________/ \_______________/
                     clause 1  clause 2                   clause 3

  space between clauses  = OR   (any one clause may hold)
  comma inside a clause  = AND  (every constraint in it must hold)
  separate NVIDIA_REQUIRE_* variables = AND with each other
```

The rule that matters at run time is stated by NVIDIA: "If the version of the
NVIDIA driver is insufficient to run this version of CUDA, the container does
not start" ([container toolkit][tk-env]).
A failed string stops the container before its process runs, so a node that
cannot match its image's constraints fails loudly at the first start.

## Driver delivery and what a kernel update does

The GPU driver is a kernel module, so it is built for one kernel at a time.
A kernel update reaches the driver on every GPU node. How much work that is
depends on how the driver is delivered. There are three ways, and the table
says what each one does when the kernel changes.

| Delivery | Where the module comes from | What a kernel update does |
|---|---|---|
| Operator driver container, compiled | The operator's driver container builds the module at start, against the headers of the running kernel | Every node rebuilds the module for the new kernel. A build that cannot find the kernel's headers or packages fails. |
| Precompiled image | An image named `<branch>-<kernel>-<os>`, used with `driver.usePrecompiled=true` | The node needs an image for the new kernel. It needs no kernel headers and no compiler, so there is no compile burst on the node. |
| Host driver | The node OS installs the driver, and the chart runs with `driver.enabled=false` | The kernel update and the driver rebuild are your node-OS process. |

Precompiled images exist only for the kernels NVIDIA builds. NVIDIA builds the
`aws`, `azure`, `azure-fde`, `generic`, `nvidia` and `oracle` variants. An
example image name is `525-5.15.0-69-generic-ubuntu22.04`. For any other
variant you build the image and host it yourself. Precompiled images do not
support vGPU or GPUDirect Storage, so check those needs before you choose
them. The [precompiled drivers page][precompiled] has the full list.

A compiling driver container needs the headers and packages for the running
kernel. On a kernel that the packages no longer cover, the container fails
with `Could not resolve Linux kernel version`. The operator's page on outdated
kernels gives a workaround that adds an archived package repository. Read it
before you decide that an old kernel can stay in the fleet. [Outdated
kernels][outdated] has the details.

The chart pinned in [the GPU chapter][c12-02] is GPU Operator v26.7.2. Its chart
values set the driver to 595.91.07, the toolkit to v1.20.1, `cdi.enabled` to
true and `driver.usePrecompiled` to false. The default is therefore the
compiled driver container, and the pinned toolkit is above every fixed version
in the CVE table below. [The v26.7.2 values file][values] has the defaults.
Operator v26.7.3, released 2026-11-17, ships toolkit v1.20.2. The newest
toolkit is v1.20.3, released 2026-12-14. Read the values file of the release
you install, because the defaults change between releases.

When the driver is installed on the node OS instead, set `driver.enabled=false`.
That moves the kernel update and the driver rebuild into your node-OS process.
The [GPU chapter][c12-02] covers that process, so this section does not repeat
it.

Fleet upgrades of the driver and the toolkit are gated on the version matrix,
which the next section builds. They roll out in canary waves, as
[the fleet operations chapter][c12-12] describes.

## CUDA compatibility and the version matrix

A CUDA application needs a driver that is new enough for its CUDA version.
NVIDIA's minor-version compatibility rules set the driver range for each major
version. For Linux, the ranges are these.

| CUDA major | Driver range |
|---|---|
| 13.x | 580 or newer |
| 12.x | 525 or newer, and below 580 |
| 11.x | 450 or newer, and below 525 |

For 12.x, the page says that newer drivers are still supported through
backward compatibility. Applications that compile device code to PTX do not
work on older drivers, so a PTX build is tied to the driver range it was built
for. [The minor-version page][mcompat] has the rules.

The forward compatibility package is named `cuda-compat-<major>-<minor>`. The
page says it applies to NVIDIA Data Center GPUs, select NGC Server Ready RTX
SKUs and Jetson boards. It "only provides the libraries, and does not configure
the system to find such libraries". A workload that uses it has to set
`LD_LIBRARY_PATH` itself. The page carries a branch support matrix, so check
your driver branch there before you rely on the package. [The forward
compatibility page][fwd] has the details.

The minimum Linux driver for each CUDA release that the matrix uses comes from
the CUDA release notes, Table 4.

| CUDA release | Minimum Linux driver |
|---|---|
| 12.2 Update 2 | 535.104.05 |
| 12.4 Update 1 | 550.54.15 |
| 12.8 Update 1 | 570.124.06 |
| 12.9 Update 1 | 575.57.08 |

The image says what the driver must provide in its `NVIDIA_REQUIRE_*`
variables. Inside one variable, space-separated constraints are ORed and
comma-separated constraints are ANDed. Separate `NVIDIA_REQUIRE_*` variables
are ANDed with each other. The constraints are `cuda`, `driver`, `arch` and
`brand`. The page on specialized container configuration says: "If the version
of the NVIDIA driver is insufficient to run this version of CUDA, the container
does not start." [The container toolkit page][tk-env] has the grammar.

The lab read the configs of three `nvidia/cuda` images with `crane` v0.22.1,
by index digest, without pulling a layer (step 2). Each image sets
`NVIDIA_VISIBLE_DEVICES=all` and has no `User`, so it runs as root. Each has a
long `NVIDIA_REQUIRE_CUDA` list: 31 clauses for 12.4.1, and 61 for 12.9.1 and
13.5.1. Those clauses are what the matrix checks. One clause pair, from the
12.9.1 image, shows the shape:

<!-- gate: output -->
```text
  NVIDIA_REQUIRE_CUDA: 61 clauses; first cuda>=12.9; second brand=unknown,driver>=535,driver<536
```

The first clause, `cuda>=12.9`, is the native one: the driver supports that CUDA
release itself. The clauses after it are brand and driver-branch alternatives
for older driver branches. The lab's matrix labels a pass through the first
clause `native` and a pass through any later clause `branch`.

The matrix script takes the image configs and a node inventory. For each node
and image, it prints a pass as `native` or `branch`, and `BLOCKED` for a pair
that fails. The inventory in this lab is made up. The driver and its CUDA
version follow the CUDA release notes, and the rest is an input. Run it on the
inventory you hold, not on this one.

```bash
python3 matrix.py images cfg inventory.csv; echo "exit=$?"
```

Step 3 holds the whole table. Four rows carry the finding:

<!-- gate: output -->
```text
node     driver      cuda  brand    image 12.4.1  image 12.9.1  image 13.5.1 
gpu-a    535.104.05  12.2  tesla    branch        branch        branch       
gpu-b    550.54.15   12.4  tesla    native        branch        BLOCKED      
gpu-c    570.124.06  12.8  tesla    native        branch        BLOCKED      
# ...
dev-e    535.104.05  12.2  geforce  branch        BLOCKED       BLOCKED      
```

The run found three things. The first node, `gpu-a`, on driver 535, passes the
13.5.1 image only through a branch clause. `gpu-b` (550) and `gpu-c` (570) are
BLOCKED for 13.5.1. The GeForce node, `dev-e`, is BLOCKED for both 12.9.1 and
13.5.1. The check lines the lab wrote say the same thing.

The check has a limit, and the lab shows it. The constraint cannot tell
whether an image carries the compatibility libraries or the real GPU brand.
The lab pulled no layer, so it saw only the config. Before you trust a pass
that comes through a branch clause, look at the image's layers.

The script has six unit tests, and all six pass (step 3). Step 5 is a
deliberate break: a copy of the script that ANDs the clauses instead of ORing
them. The same tests run against that mutant, and two of them fail, the
branch-clause test and the native-first-clause test. A test suite that could
not tell the ORed matrix from the ANDed one would let a wrong matrix ship.

The upgrade gate runs the same script on the inventory that the upgrade would
produce. If the script exits 1, the wave stops. The lab's runs of both modes
exited 1, because the inventory held a BLOCKED pair and exposed nodes. That
exit code is the signal the gate stops on.

## The toolkit is an escape path

The container toolkit takes part in starting every GPU container. Some of its
hooks run as privileged host processes while a container starts. A bug in one
of those hooks is a bug on the node, not only in the container that set it off.
The CVEs below all sit in that path.

The NVIDIA security bulletins for these CVEs returned HTTP 403 to the lab's
automated client, so the lab did not read them. The numbers in this section
come from NVIDIA's CNA records, the NVD entries, the GPU Operator security page,
the GitLab advisory database and a Wiz write-up. Read the bulletins themselves
before you act on any number here.

| CVE | Affected | Fixed | CDI mode | Source |
|---|---|---|---|---|
| CVE-2024-0132, TOCTOU race (CWE-367) | Toolkit 1.16.1 and earlier; operator 24.6.1 and earlier | Toolkit 1.16.2; operator 24.6.2 | Not affected | [NVD][nvd-0132], [CNA][cna-0132], [operator page][op-sec] |
| CVE-2025-23359, bypass of the CVE-2024-0132 fix | Toolkit 1.17.3 and earlier; operator 24.9.1 and earlier | Toolkit 1.17.4; operator 24.9.2 | Not affected | [CNA][cna-23359], [operator page][op-sec] |
| CVE-2025-23266, NVIDIAScape (CWE-426) | Toolkit 1.17.7 and earlier; operator 25.3.0 and earlier | Toolkit 1.17.8; operator 25.3.1 | Toolkit: only before 1.17.5 | [CNA][cna-23266], [GitLab][gitlab-23266], [Wiz][wiz] |

For CVE-2024-0132, the NVD text says the issue "does not impact use cases where
CDI is used". For CVE-2025-23359, the CNA record says the same. CVE-2024-0132
has a CVSS v3.1 score of 9.0 from NVIDIA as CNA and 8.3 from NIST.
CVE-2025-23266 has a CVSS v3.1 score of 9.0.

The CNA record for CVE-2025-23266 says the toolkit is affected in CDI mode only
before 1.17.5. It says the operator is affected up to and including 25.3.0,
with the qualifier "CDI mode only for versions prior to 25.3.0". The Wiz
write-up says the operator is affected "through 25.3.1". This chapter follows
the CNA record.

The mechanism is in the `enable-cuda-compat` hook. A createContainer hook
inherits the environment variables of the image. An image can therefore set
`LD_PRELOAD` to a library inside itself, and that library loads into
`nvidia-ctk`, which runs as a privileged host process. The hook's working
directory is the container's root filesystem. [The Wiz write-up][wiz] describes
the chain in full.

Two switches turn the hook off. For the legacy runtime, set
`features.disable-cuda-compat-lib-hook = true` in
`/etc/nvidia-container-toolkit/config.toml`. For the GPU Operator, add
`disable-cuda-compat-lib-hook` to `NVIDIA_CONTAINER_TOOLKIT_OPT_IN_FEATURES`
through Helm. Toolkit v1.17.5 brought the hook back as a dedicated
`enable-cuda-compat` hook, and the flag turns that hook off. The
[v1.17.5 release notes][rel-1175] describe it.

Step 4 checks the lab's inventory against the three CVEs. The check reads the
toolkit version and mode of each node and lists the CVEs that apply:

```bash
python3 matrix.py toolkit inventory.csv; echo "exit=$?"
```

<!-- gate: output -->
```text
gpu-a    toolkit 1.16.1  legacy EXPOSED CVE-2024-0132 CVE-2025-23359 CVE-2025-23266
gpu-b    toolkit 1.17.4  cdi    EXPOSED CVE-2025-23266
gpu-c    toolkit 1.17.7  legacy EXPOSED CVE-2025-23266
# ...
```

Node `gpu-a` runs 1.16.1 in legacy mode and is exposed to all three CVEs. Node
`gpu-b` runs 1.17.4 in CDI mode, which is before 1.17.5, so it is exposed to
CVE-2025-23266. Node `gpu-c` runs 1.17.7 in legacy mode and is exposed to the
same CVE. The two nodes on 1.20.1, left out of the excerpt, have no listed CVE
that applies.

CDI, the Container Device Interface, is the toolkit's device specification
mode. Generate the spec with
`nvidia-ctk cdi generate`, and point it at the path the runtime reads. Since
v1.18.0 the `nvidia-cdi-refresh` systemd service regenerates the spec when the
toolkit or the driver is installed or upgraded, and at reboot. The service does
not handle a driver removal or a MIG reconfiguration. After either one, restart
it by hand with `systemctl restart nvidia-cdi-refresh.service`. Generated
specs set `NVIDIA_VISIBLE_DEVICES` to `void`, which blocks device injection
through that variable. [The CDI support page][cdi] has the full behavior.

Step 16 checks that a Pod with no GPU request sees no GPU device. The lab
counts the `nvidia` entries in `/dev` from inside a Pod that asked for no GPU:

```bash
kubectl -n "$NSA" exec nogpu -- sh -c 'ls /dev | grep -c nvidia || true'
```

The count was 0. The lab cluster runs on kind, and kind has no GPU, so the count
proves nothing on this cluster. The check means something only on a real GPU
node, where a Pod with no GPU request should show no `/dev/nvidia*` entries. Run
it on a node with a GPU before you call the isolation proven.

On a production node, the container runtime may already be installed. In that
case set `toolkit.enabled=false`, the same way `driver.enabled=false` is set
for a pre-installed driver. The operator's namespace runs privileged, with
`hostPID` and `hostIPC`, so only cluster administrators should reach it. Its
Pod Security label is `enforce=privileged`. The [GPU Operator security
page][gpu-sec] says the same about the privileges. [Pod security and container
escape][c05-02] covers the `restricted` level that every other namespace keeps.

## Acceptance: an unvalidated node takes no production work

A GPU node that has joined the cluster is not yet ready for work. It is
ready when a validation run has passed on it. Until that run passes, the node
carries a taint that keeps ordinary Pods away:

- key `gpu.example.com/unvalidated`, value `true`, effect `NoSchedule`

The lab sets the taint when the node joins, through
`nodeRegistration.taints` in the kubeadm `JoinConfiguration` (step 7). On a
cloud, the node group's taints do the same job. The effect is the part that
matters. `NoSchedule` keeps new Pods that have no matching toleration off the
node. It does not evict a Pod that is already running on it. `NoExecute`
does. The [taints and tolerations page][taints] describes the effects.

The device plugin's DaemonSet tolerates this taint, because the plugin has to
run on the node before the node can be checked. Nothing else tolerates it,
except the Pods that Kueue admits through the validation flavor (below). Step 10
is a deliberate check of that. A plain Pod with no toleration stays Pending, and
the scheduler's message names the cause: `2 node(s) had untolerated taint(s)`.
The count is 2 because the control plane has its own taint. The Pod stays
Pending until the node has been validated and the taint has been removed.

### What the gate runs

The gate has two parts. The first is a device check, and the controller
stand-in runs it. The node's allocatable `nvidia.com/gpu` must equal the value
of its label `gpu.example.com/expected-gpus`. In the lab the device plugin is
a stand-in, so the check confirms what the stand-in advertises. It does not
confirm a real GPU.

The second part is four ranks of an all-reduce, run with gloo. The four ranks
run in two Pods, with two processes in each Pod. A headless Service and a
NetworkPolicy let the ranks reach each other, and nothing else (step 13).

Four ranks is a choice, and the reason is the bus bandwidth formula. nccl-tests
reports the algorithm bandwidth, `algbw`, which is the size of the buffer
divided by the time. For an all-reduce it derives the bus bandwidth as
`busbw = algbw x 2(n-1)/n`, where `n` is the number of ranks
([nccl-tests performance notes][nccl]). At two ranks the factor is 1, so
`busbw` just equals `algbw` and the second number adds nothing. At four ranks
the factor is 1.5, so the formula is exercised and the two numbers differ.
A real single-node gate runs the test across all of the GPUs in the node.

The sweep stops at 64 MiB. [12.12][c12-12] measured a 64 MiB all-reduce
against the memory of a rank, at about 300 MiB per rank (its steps 25 to 28).
The gated run in step 15 of this lab recorded 303 MiB for each rank.

The gate reads `busbw` at 64 MiB and compares it with a threshold. Step 14
runs with no threshold, so it only records this node's number, 1.597 GB/s.
That number stands in for the fleet's baseline for the node class. The pass
threshold is half of it, 0.798 GB/s. The deliberately failing threshold is
four times it, 6.388 GB/s. The lab picks these fractions. Nothing in the
upstream tools sets them, and a fleet picks its own fraction from its own
measured baseline.

The gloo number is measured on the CPU. It says nothing about a GPU fabric,
so this gate does not claim to test one. The check proves that the ranks
start, that the all-reduce sums correctly and that the bus bandwidth clears
the threshold. A real gate would measure the GPU interconnect.

### The controller stand-in

The gate's last action is the acceptance script, `accept-node.sh`. It stands
in for a controller: a Node Health Check rule, a Cluster API remediation or
your own operator. It reads the Job's result, and it never parses a number
from the logs. The gate line it prints is for a person.

```bash
#!/usr/bin/env bash
# STAND-IN for the acceptance controller: one pass for one node.
# Pass: remove the unvalidated taint and label the node with the date.
# Fail: cordon the node and record an Event, which is the ticket.
#   accept-node.sh NODE JOB
NODE=$1 JOB=$2; NS=p12-20-val
K="kubectl --as=system:serviceaccount:$NS:acceptance"
want=$($K get node "$NODE" \
  -o jsonpath='{.metadata.labels.gpu\.example\.com/expected-gpus}')
have=$($K get node "$NODE" \
  -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')
for i in $(seq 1 120); do
  st=$($K -n $NS get job "$JOB" \
    -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
  case "$st" in *Complete*|*Failed*) break ;; esac; sleep 5
done
gate=$($K -n $NS logs -l "job-name=$JOB" --tail=-1 --prefix=false \
  2>/dev/null | grep '^gate:' | head -n 1)
reason=""
[ "$have" = "$want" ] || reason="device check: the node advertises $have GPUs, the inventory says $want"
case "$st" in *Complete*) ;;
  *) reason="${reason:+$reason; }${gate:-no gate line: the Job ended $st}" ;;
esac
if [ -z "$reason" ]; then
  $K taint node "$NODE" "gpu.example.com/unvalidated-"
  $K label node "$NODE" "gpu.example.com/validated-on=$(date -u +%F)" --overwrite
  echo "$NODE: validated ($gate)"
else
  $K cordon "$NODE"
  uid=$($K get node "$NODE" -o jsonpath='{.metadata.uid}')
  $K create -f - <<EOF
apiVersion: v1
kind: Event
metadata: {generateName: acceptance-, namespace: default}
involvedObject: {apiVersion: v1, kind: Node, name: $NODE, uid: $uid}
type: Warning
reason: AcceptanceFailed
message: "$reason"
source: {component: accept-node}
EOF
  echo "$NODE: cordoned ($reason)"
fi
```

The listing breaks some long lines with backslashes for the page, and its logic
is the script's. The node passes only if the device check agrees and the Job
completed. Anything else cordons the node and creates an Event with the reason
`AcceptanceFailed` in the `default` namespace. The Event names the Node and its
UID, and it carries the gate line. The Event is the ticket. Someone reads it,
decides what to repair, and clears the node when the repair is done.

The script runs as its own ServiceAccount, `acceptance`, through `--as`. The
RBAC is a ClusterRole that allows `get`, `list` and `patch` on nodes and
`create` on events, plus a Role in the validation namespace that reads Jobs,
Pods and Pod logs (step 12). The lab asks the API server what the
ServiceAccount may do, from outside. It can patch nodes, which is what the
taint, the label and the cordon need. It cannot delete a node, and it cannot
create Pods. RBAC cannot narrow `patch` on nodes to the taints field, as
[12.12][c12-12] notes, so the identity can still change any node field. That
is why it is a dedicated identity, bound to no workload, and not a shared one.

What the stand-in does not do is watch. It makes one pass for one node and
keeps no state. A production controller watches nodes, starts the validation
Job itself, and survives a restart (see the production notes).

This chapter's node states sit beside the states in [12.12][c12-12]. That
chapter's taint is `gpu.example.com/unhealthy` and its condition is
`GPUFatalXid`. It deals with a node that fails in service. An unvalidated node
is a different case. It has not yet earned production work. A node that was
unhealthy and has been repaired goes back to unvalidated, as step 22 shows,
and it earns work again only through a passing run.

Step 15 runs the pass case, where the gated Job measured 1.607 GB/s against
the 0.798 GB/s threshold. Step 22 runs the fail case on the repaired node,
with the threshold at four times the baseline. The same Job ran in all three
cases. Only the threshold differs, and the controller reads only the Job's
result.

### Admitted through Kueue

The validation Job does not use the production queue. It uses its own
ClusterQueue, `p12-20-validation`, with a quota of 2 GPUs. The queue's
ResourceFlavor has `spec.tolerations`, and that list carries the toleration
for the unvalidated taint. Kueue adds the flavor's tolerations to the Pod
templates of the workloads it admits, so only Pods admitted through this
queue can land on the node ([ResourceFlavor concepts][kueue-flavor]). Step 14
shows it: the baseline Job is admitted by `p12-20-validation`, and both of
its Pods report that they tolerate the taint.

Sharing the validation queue with production is a choice with costs on both
sides. A separate quota never starves production, because production's quota
is not touched by a validation run. The price is that the validation quota
cannot borrow from production when production is idle, and a validation Job
can wait for its two slots. Putting validation inside production's quota
removes both costs, but a validation run can then take GPUs that production
needs, and production can starve while the run holds them.

Fair sharing between queues is the subject of [12.16][c12-16]. This chapter
adds only the flavor and the quota, and it does not change how the queues
share.

### The real suite, cited

The lab's gate is the device check and the gloo sweep above. A production node
needs more than that. NVIDIA's DCGM diagnostic, `dcgmi diag`, runs in four
levels, and each level adds tests to the one before it
([DCGM diagnostics][dcgm]):

- `dcgmi diag -r 1` runs `software`. The page describes level 1 as a
  readiness metric.
- Level 2 adds `pcie`, `memory` and `memory_bandwidth`. The page describes it
  as an epilogue that runs after a failure.
- Level 3 adds `diagnostic`, `targeted_stress`, `targeted_power`,
  `nvbandwidth` and `nccl_tests`.
- Level 4 adds `memtest` and `pulse`. The page describes levels 3 and 4 as
  post-mortems for an administrator.

The DCGM page says that exit code 226 means the run succeeded and reported an
error. A script that checks the exit status has to treat 226 as a failed
diagnostic, and not as a crash of the tool.

The level 3 list names `nccl_tests` and `nvbandwidth`, and both exist as
separate tools. nccl-tests' `all_reduce_perf` reports `algbw` and `busbw` the
way this gate does, and the page says `busbw` can be compared with the
hardware peak "independently of the number of ranks used". The gloo sweep
uses the same arithmetic, but it runs on the CPU and has no GPU fabric behind
it. nvbandwidth v1.0.0 times memcpy patterns between the host and the device,
and between devices, with copy engines or with SM kernels. `-l` lists the
testcases, and `-t NAME` runs one ([nvbandwidth v1.0.0 README][nvbw]).

A thermal soak belongs in a full acceptance run as well. This guide cites no
thermal-soak tool, so it names the step and gives no numbers for it. A reader
who adds a soak should take its duration and threshold from the vendor's own
documentation, and record them.

[12.12][c12-12] also names `dcgmi diag`, as an active test next to the passive
health watches. The lab in this chapter does not run `dcgmi diag`, so a node
that passes this gate has not passed the suite.

## Sharing, configured and accounted

A GPU node can offer more than one Pod a share of a card. This section covers
how the node says what it offers, how a queue counts those offers, how to size
a partition for a model, what the usage costs, and what a layout change
involves. The comparison of sharing modes, with MIG, MPS and time-slicing side
by side, is in [12.02][c12-02], with a comparison of DRA against sharing, and
DRA's partitions are in [12.11][c12-11].
This section adds the node's configuration and its accounting, and does not
repeat them.

Three parts have to agree. The device plugin decides what the node advertises.
Kueue decides who may take which name. The accounting reads the Pods that hold
each name. The lab below stands in for a node with three A100-40GB cards. Its
advertisements are faked, so no card is really split.

### The names a node advertises

The device plugin reads a config. The sharing block at version `v1` takes these
fields:

- `renameByDefault`: when `true`, a shared resource is advertised as
  `<resource-name>.shared`. When `false`, it keeps its own name, so
  `nvidia.com/gpu` stays `nvidia.com/gpu` and a Pod that requests one GPU can
  be given a replica.
- `failRequestsGreaterThanOne`: when `true`, a request for more than one of a
  shared resource fails. The device plugin's README recommends `true`. The
  default is `false`.
- `resources`: a list of `name` and `replicas`. Replicas multiply the count.
  Ten replicas on eight GPUs advertise 80 `nvidia.com/gpu`.

Time-slicing is documented in the device plugin's README ([README][dp]).
The sliceable resources are `nvidia.com/gpu` and, under the mixed MIG strategy,
the MIG names. Time-slicing does not isolate the workloads that share a card:

> nothing special is done to isolate workloads that are granted replicas from
> the same underlying GPU... if one workload crashes, they all do

MPS is the other sharing mode, and it has limits of its own. The same README
covers it. As of v0.15.0 of the device plugin, MPS support is
experimental. It is not supported on a device with MIG enabled, and it is
mutually exclusive with time-slicing.

MIG is set by a strategy with three values: `none`, `single` and `mixed`. The
default is `none`. Under `single`, every MIG device is advertised as
`nvidia.com/gpu`, and every GPU on the node must use the same profile. Under
`mixed`, each MIG device is advertised under its profile name,
`nvidia.com/mig-<n>g.<m>gb`. The operator's MIG page explains both
([GPU Operator MIG][op-mig]). The operator's MIG manager applies a layout
that a node label selects, `nvidia.com/mig.config`.

On an A100 with 40 GB, the profiles and the number of instances one card can
hold are these
([NVIDIA's profile list][mig-profiles]):

| Profile | Nominal memory | Instances per card |
|---|---|---|
| 1g.5gb | 5 GB | 7 |
| 1g.10gb | 10 GB | 4 |
| 2g.10gb | 10 GB | 3 |
| 3g.20gb | 20 GB | 2 |
| 4g.20gb | 20 GB | 1 |
| 7g.40gb | 40 GB | 1 |

The lab node uses the mixed strategy on three cards. Card 0 is whole, and it is
time-sliced into four replicas. Card 1 is seven 1g.5gb instances, the most the
profile allows. Card 2 is two 3g.20gb instances. The lab writes these names into
the node's status with a patch to the capacity and allocatable fields. The
Kubernetes page on extended resources describes that patch
([extended resources on a node][extended-node]).
Step 17 holds the config and the layout. The config is the device plugin's
real schema:

```yaml
version: v1
sharing:
  timeSlicing:
    renameByDefault: false
    failRequestsGreaterThanOne: true
    resources:
      - name: nvidia.com/gpu
        replicas: 4
```

This fragment is not a manifest. It is the file the device plugin reads. It sets
`renameByDefault: false`, so card 0 keeps the name
`nvidia.com/gpu`, and four replicas of it are advertised. A Pod that asks for
one GPU takes one replica. The advertisement is the fake plugin's, and it
shows the names the config would produce. The fake plugin reads no such file:
the lab starts it with a count, and step 18 shows what the node then reports.

### Quotas over the names

A quota is written over the names the node advertises, so each quota must match
a name that exists. Two ResourceFlavors carry the node labels that a Pod needs.
`p12-20-timesliced` matches the node label `gpu.example.com/sharing` set to
`time-slicing`. `p12-20-mig-mixed` matches `gpu.example.com/mig-strategy` set to
`mixed`. A flavor's `nodeLabels` become the `nodeSelector` of every Pod admitted
with that flavor. The step 20 output below shows those selectors.

A flavor belongs to at most one resource group
([Kueue ClusterQueue](https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/)).
So each resource that a flavor covers gets its own resource group, and the
queue has one group per resource. Each tenant gets one ClusterQueue. The lab
has two, `p12-20-team-a` and `p12-20-team-b`. Step 19 also creates two
LocalQueues named `shared`, one for each tenant namespace. Flavor and
resource rules are in [Kueue's ResourceFlavor page][kueue-flavor].
Fair sharing and preemption across these queues are in
[12.16][c12-16]. This section adds only the flavors and the
quotas.

Step 19 applies the flavors, the two ClusterQueues, the LocalQueues and seven
Jobs, and shows each manifest. Team a's queue covers `nvidia.com/gpu` and
`nvidia.com/mig-1g.5gb`. Team b's queue covers those two and
`nvidia.com/mig-3g.20gb`.

Step 20 shows who was admitted. The quotas count names, so a Job that asks for
a name its queue does not cover is not admitted. The lab sends two Jobs down
that path on purpose: `a-extra` and `a-mig3`.

The two refusals work differently:

- `a-extra` waits. Its message says there is not enough unused quota for
  `nvidia.com/gpu` in the time-sliced flavor, and that one more is needed. It
  is queued, not rejected. The lab did not wait for a replica to free up.
- `a-mig3` is not admitted. Team a's queue does not cover
  `nvidia.com/mig-3g.20gb`, so the message says the resource is unavailable
  in the ClusterQueue. The
  Kueue page does not say what happens to a workload that asks for a resource
  its queue does not cover. The lab observed this message. It is not
  documented behaviour.

The practical rule is that a queue counts what the node advertises. A tenant
with a quota for `nvidia.com/gpu` does not get MIG instances, and a tenant with
a quota for one MIG name does not get another.

### Sizing a partition, and charging for it

A partition is sized from the model. The lab uses Qwen2.5-7B-Instruct, with
7,615,616,512 parameters, 28 layers, 4 KV heads and a head dim of 128. The
KV cache costs 57,344 bytes per token. That is 2 (keys and values) times 28
layers, times 4 heads, times 128 dimensions, times 2 bytes. The arithmetic is
in [12.13][c12-13]. Step 6 runs two rows:
FP8 weights at one byte per parameter, and BF16 weights at two bytes per
parameter. Both rows count 8,192 tokens at 57,344 bytes per token, and both add
a 10 percent margin.

For FP8, the model needs 8.28 GiB. The 1g.5gb profile is too small, so the
smallest profile that fits is 1g.10gb. For BF16, the model needs 16.08 GiB, and
the smallest profile is 3g.20gb.

Two cautions apply. The size in a profile name is nominal. Read the usable
memory on the real card with `nvidia-smi` before you trust a row. The 10
percent margin is a lab choice, and you can set a different one for your
workload.

Charging for the usage is also a lab choice. The lab prices a card-hour at a
placeholder of 1.00 USD. That figure is not NVIDIA's price and not a rule. A
replica counts as one quarter of a card. A MIG instance counts as its slices
over seven of a card, so a 3g.20gb instance is 3/7 of a card. Step 21 runs a
script over the running Pods and prices each tenant's share. It reads team a
at 1.071 USD/h, team b at 1.536 USD/h and the platform at 0.393 USD/h, out of
a node total of 3.000 USD/h.

The platform line holds what no tenant uses: the idle replicas and slices, and
the 1/7 of a card that two 3g.20gb instances leave unusable. The three lines add
up to the node total. This reading is a snapshot of the
running Pods. To charge for time, integrate the same reading over the hours it
covers, as [12.08][c12-08] shows. That chapter also
covers the node status patch and an OpenCost check on a GPU that does not
exist, which is the setup the lab stands in for here.

### Changing a layout

A layout change needs a free GPU. The lab cordons the node, drains it, changes
the advertised names, and uncordons it (step 18). The MIG manager does the
same thing on a real node. The plugin's apply prints a PodSecurity warning,
because the plugin needs a host path and runs as root. That is why step 8 of
the lab gives the plugin its own privileged namespace. The other namespaces
stay restricted.

After the uncordon, the allocatable counts are the ones the scheduler and
Kueue see: four shared GPUs, seven 1g.5gb instances and two 3g.20gb
instances. The quota
names from the previous subsection must match these, or the queues stop
admitting the new names.

A changed layout is a changed node. It goes back through validation, the same
path as a new node earlier in this chapter. The lab runs that in step 22. The
real MIG manager has its own rules, and each one is cited:

- It first stops the GPU Pods, including the device plugin, GPU feature
  discovery and the DCGM exporter. It also requires that no user workloads run
  on the GPUs it configures
  ([GPU Operator MIG][op-mig]).
- On Ampere, enabling MIG mode resets the GPU, and the change waits while a
  client uses the GPU. Hopper and later need no reset
  ([getting started with MIG][mig-start]). The A100 is an Ampere card.
- The MIG devices that were created do not persist across reboots, so the
  layout has to be applied again. MIG mode itself persists on Ampere, and on
  Hopper and later it does not.
- The CDI spec does not follow a MIG change by itself. The refresh service
  handles toolkit and driver installs and reboots, but a MIG reconfiguration
  needs a manual refresh of the spec
  ([CDI support][cdi]).
- The MIG manager applies layouts with mig-parted. The latest release at the
  time of checking is v0.15.2
  ([mig-parted releases][migparted]).

## Hands-on: a GPU node on a laptop

Part A reads the images, the driver matrix and the toolkit versions as data,
with no cluster at all. Part B builds a two-node kind cluster in which the
worker joins tainted as unvalidated, shows that only the validation queue can
reach it, and runs the gate. Part C shares the node. Part D sends a repaired
node back through the gate. No step touches a GPU.

The script is [labs/12-20.sh][lab-script] and its recording is
[evidence/12-20.txt][lab-evidence]. Every output block below is checked
against the recording, and a line that reads `# ...` marks lines left out. A
recorded exception applies, as in 06.06 and [12.16][c12-16]: the kind cluster
config, the fake plugin's DaemonSet, the torch image and the sweep source stay
in the script, and the chapter says where. Every other manifest the lab
applies is shown here.

The commands below use the script's variables. `W` is the worker node,
`p12-20-node-worker`. `NSV` is the validation namespace, `p12-20-val`, and
`NSA` and `NSB` are the team namespaces, `p12-20-team-a` and `p12-20-team-b`.

### Lab header

**Lab tier:** A (kind). Part A needs no cluster. **Recording:** a runner
recording, not the lab host: [run 49835455938][run-url], run 3 of 3.

- The recording header reads "0 nodes" because the runner job gave the script
  no cluster. The script builds its own.
- kind v0.33.0, kubectl v1.37.2, helm v3.22.1 and crane v0.22.1, each
  checked against the project's published SHA-256 (step 1). The crane
  checksum comes from the release's `checksums.txt`.
- Node image `kindest/node:v1.37.0`, pinned by digest
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`.
- Kueue v0.21.1. The Helm chart is checked against its pinned SHA-256,
  `10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b`, and the
  manager image is pinned by its index digest, tag `v0.21.1` then
  `@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb`.
- Torch 2.15.0+cpu with the gloo backend, from the hash-pinned requirements
  of [12.12][c12-12] (step 7 prints the check). The fake device plugin is the
  one of [12.11][c12-11], built from `examples/security-lab/fake-device-plugin`.
  `python:3.12-slim` and `busybox:1.36` are pinned by digest.
- Three `nvidia/cuda` images, read by index digest in step 2:
  `12.4.1-base-ubuntu22.04` at
  `sha256:0f6bfcbf267e65123bcc2287e2153dedfc0f24772fb5ce84afe16ac4b2fada95`,
  `12.9.1-base-ubuntu24.04` at
  `sha256:29e5e3425e2e0f5a4e97c9fb4695ba4887cd78210a43cf94c3bcafc6ab01c5e6`
  and `13.5.1-base-ubuntu24.04` at
  `sha256:57861610a87ffeb3848e414cf2ca3acf4c634298fce6af15ddaca0fae3420a43`.
- Cost: nothing. No cloud account is used. The script refuses a remote Docker
  engine, so every container runs on your machine.
- Isolation: every namespace is `p12-20-*`. The plugin namespace,
  `p12-20-plugin`, is `privileged`, because the fake plugin runs as root and
  mounts the kubelet's device-plugins directory from the host. It has a
  registry entry in `security/namespace-exceptions.yaml` with an expiry of
  2027-11-30. The Kueue namespace has no default-deny NetworkPolicy, as in
  [12.16][c12-16], because the controller needs the API server and the
  webhooks. Cleanup: the script deletes the cluster and both images when it
  exits.
- One lab-only setting: etcd runs with `unsafe-no-fsync`, because the cluster
  is disposable. A crash can lose the latest writes. Never copy that setting
  to a cluster that keeps state.
- Memory, measured at step 23: sampled every few seconds during the
  validation Jobs, the control plane container peaked at 767.0 MiB and the
  worker at 878.2 MiB. If the two peaks coincided, that is 1,645.2 MiB, or
  about 1.6 GiB. The plan's estimate was 2.6 GiB, so the measurement is
  lower. The sampled maxima can miss the true peak: the control plane read
  787.2 MiB at the end, above its sampled peak.
- Not measured: the lab ran on a 16 GiB runner, never on a 7 GiB laptop with
  about 4.4 GiB free. A laptop's budget is the node containers' peak, about
  1.6 GiB, plus Docker and the image build, which were not measured.

The recording is run 3 of 3, and every check in it passed. What did not work
on the way:

- Run 1 stopped. Kueue went into `CrashLoopBackOff` with
  `dial tcp 10.96.0.1:443: i/o timeout`, because the default-deny
  NetworkPolicy in its namespace blocked its calls to the API server. The
  Kueue namespace now has no policy.
- Run 2: `kubectl drain` refused to run with `cannot delete Pods that declare
  no controller`, because two bare Pods were still terminating. The script now
  deletes them with `--now` and waits. Run 2 also printed the Job's first
  condition, `Suspended`, where the failure was meant. The script now reads
  the condition whose status is `True`.
- The worker is tainted by kubeadm's join configuration. Kueue is pinned to
  the control plane, with a toleration and a node selector in the chart
  values, because the worker is tainted and the control plane keeps its own
  taint.

### Part A: images, drivers and toolkit versions, read as data

Part A needs no cluster. It reads three `nvidia/cuda` image configs by
digest, runs a version matrix against a made-up inventory of nodes, and fits
a model to a MIG profile. Nothing in Part A pulls an image layer.

#### Step 1: the tools, checked against a SHA-256

The script checks each tool against its pinned SHA-256 and against the
checksum the project publishes. It prints one line per tool:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
crane v0.22.1: sha256 0ab7a1d6932a213a... matches the pin and the published file
kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin
```

Then check the versions the tools report:

```bash
kind version; kubectl version --client | head -1; helm version --short; crane version
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
0.22.1
```

#### Step 2: crane reads three image configs, by digest

`crane config` reads an image's config through its index digest, so no layer
is downloaded. The script saves each config as JSON, and `show.py` prints the
fields that matter for a GPU node:

```bash
python3 show.py cfg/*.json
```

<!-- gate: output -->
```text
12.4.1-base-ubuntu22.04
  CUDA_VERSION=12.4.1 NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=compute,utility User=(root)
  NVIDIA_REQUIRE_CUDA: 31 clauses; first cuda>=12.4; second brand=tesla,driver>=470,driver<471
12.9.1-base-ubuntu24.04
  CUDA_VERSION=12.9.1 NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=compute,utility User=(root)
  NVIDIA_REQUIRE_CUDA: 61 clauses; first cuda>=12.9; second brand=unknown,driver>=535,driver<536
13.5.1-base-ubuntu24.04
  CUDA_VERSION=13.5.1 NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=compute,utility User=(root)
  NVIDIA_REQUIRE_CUDA: 61 clauses; first cuda>=13.5; second brand=unknown,driver>=535,driver<536
```

Two things stand out. All three images set `NVIDIA_VISIBLE_DEVICES=all`. The
toolkit docs describe `all` as the default value in the base CUDA images, and
it asks for every GPU on the node ([container toolkit, specialized Docker
features][tk-env]). None of the three sets a `User`, so each runs as root
unless the Pod says otherwise.

`NVIDIA_REQUIRE_CUDA` is a list of driver constraints. Space-separated
clauses are ORed and comma-separated terms are ANDed. The matrix script in
step 3 depends on that grammar.

#### Step 3: the version matrix and its tests

The matrix script takes the image configs and an inventory of nodes. The
inventory in the lab is made up. Its driver and CUDA pairs follow Table 4 of
the [CUDA release notes][cuda-rn], which gives the minimum driver for each
toolkit release. The other fields are inputs. The core is one function. It
walks the clauses in order and returns `native` for the first, `branch` for a
later one, and `BLOCKED` when none holds:

```python
def check(req, node):
    """('native' | 'branch' | 'BLOCKED') for an NVIDIA_REQUIRE_CUDA value."""
    for i, clause in enumerate(req.split()):
        if all(term(t, node) for t in clause.split(",")):
            return "native" if i == 0 else "branch"
    return "BLOCKED"
```

The `all` over the comma-separated terms is the AND, and the loop over the
space-separated clauses is the OR. The script also has a `term` function that
reads one constraint, such as `driver>=535`, and raises an error on a term it
cannot read, because a silent pass on an unknown constraint would be the wrong
failure. The tests check the grammar from step 2: a branch clause is an OR,
terms in one clause are an AND, the native clause comes first, versions
compare as numbers, an unreadable term is an error, and the CVE rules hold.

```bash
python3 -m unittest -v test_matrix 2>&1 | tail -n 12
```

<!-- gate: output -->
```text
test_branch_clause_is_an_or (test_matrix.T.test_branch_clause_is_an_or) ... ok
test_cve_rules (test_matrix.T.test_cve_rules) ... ok
test_native_first_clause (test_matrix.T.test_native_first_clause) ... ok
test_terms_in_a_clause_are_an_and (test_matrix.T.test_terms_in_a_clause_are_an_and) ... ok
test_unreadable_term_is_an_error (test_matrix.T.test_unreadable_term_is_an_error) ... ok
test_versions_compare_as_numbers (test_matrix.T.test_versions_compare_as_numbers) ... ok

----------------------------------------------------------------------
Ran 6 tests in 0.000s

OK
```

Now run the matrix over the inventory:

```bash
python3 matrix.py images cfg inventory.csv; echo "exit=$?"
```

<!-- gate: output -->
```text
node     driver      cuda  brand    image 12.4.1  image 12.9.1  image 13.5.1 
gpu-a    535.104.05  12.2  tesla    branch        branch        branch       
gpu-b    550.54.15   12.4  tesla    native        branch        BLOCKED      
gpu-c    570.124.06  12.8  tesla    native        branch        BLOCKED      
gpu-d    575.57.08   12.9  tesla    native        native        BLOCKED      
dev-e    535.104.05  12.2  geforce  branch        BLOCKED       BLOCKED      
exit=1
```

The script exits 1 because at least one pair is blocked. The script's own
checks, which the lab runs next, confirm the two rules the table shows:

<!-- gate: output -->
```text
check: gpu-a (branch 535) passes the 13.5.1 image through a branch clause and gpu-b (branch 550) is blocked: ok
check: the GeForce node is blocked for the 12.9.1 and 13.5.1 images: ok
```

#### Step 4: toolkit versions against the three CVEs

The second mode of the script reads the toolkit version and mode of each node
and compares them with the three container toolkit CVEs. The rule for each
CVE is a small function:

```python
def exposed(cve, tk, mode):
    v = ver(tk)
    if cve == "CVE-2024-0132":
        return v <= ver("1.16.1") and mode != "cdi"
    if cve == "CVE-2025-23359":
        return v <= ver("1.17.3") and mode != "cdi"
    if cve == "CVE-2025-23266":
        return v <= ver("1.17.7") and (mode != "cdi" or v < ver("1.17.5"))
    raise ValueError(cve)
```

The ranges come from the CNA records and the operator security page, which
[the toolkit section](#the-toolkit-is-an-escape-path) lists with their
sources. The first two CVEs do not touch CDI mode. The third touches CDI mode
only before 1.17.5.

```bash
python3 matrix.py toolkit inventory.csv; echo "exit=$?"
```

<!-- gate: output -->
```text
gpu-a    toolkit 1.16.1  legacy EXPOSED CVE-2024-0132 CVE-2025-23359 CVE-2025-23266
gpu-b    toolkit 1.17.4  cdi    EXPOSED CVE-2025-23266
gpu-c    toolkit 1.17.7  legacy EXPOSED CVE-2025-23266
gpu-d    toolkit 1.20.1  legacy no listed CVE applies
dev-e    toolkit 1.20.1  cdi    no listed CVE applies
exit=1
```

That is why `gpu-a`, at 1.16.1 in legacy mode, shows three CVEs. It is why
`gpu-b`, in CDI mode at 1.17.4, and `gpu-c`, at 1.17.7, are exposed to the
third. The two nodes at 1.20.1 are above every fixed version listed here.

#### Step 5 (deliberate): a matrix that ANDs the clauses fails its tests

This step is deliberate. The `mutant/` copy of the matrix script joins the
clauses with AND where the grammar says OR. Its tests should fail, and they
do:

```bash
(cd mutant && python3 -m unittest test_matrix 2>&1 | grep -E '^(FAIL|Ran|FAILED|OK)')
```

<!-- gate: output -->
```text
FAIL: test_branch_clause_is_an_or (test_matrix.T.test_branch_clause_is_an_or)
FAIL: test_native_first_clause (test_matrix.T.test_native_first_clause)
Ran 6 tests in 0.001s
FAILED (failures=2)
```

Two of the six tests catch the mutant.

#### Step 6: the smallest MIG profile that holds a model

[12.13][c12-13] works out how much memory a model and its KV cache need. The
script `fit.py` does the same sum for a 7.6B parameter model and picks the
smallest MIG profile that fits, with a 10% margin. It runs once with one byte
per parameter and once with two, and prints only the first line of the second
run:

```bash
python3 fit.py --params 7615616512 --bytes-per-param 1 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192
python3 fit.py --params 7615616512 --bytes-per-param 2 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192 | head -n 1
```

<!-- gate: output -->
```text
needs 8.28 GiB with a 10% margin -> smallest profile: 1g.10gb
  1g.5gb    5 GB too small
  1g.10gb  10 GB fits
  2g.10gb  10 GB fits
  3g.20gb  20 GB fits
  4g.20gb  20 GB fits
  7g.40gb  40 GB fits
needs 16.08 GiB with a 10% margin -> smallest profile: 3g.20gb
```

The smallest profile moves from `1g.10gb` to `3g.20gb` when the bytes per
parameter go from one to two. The profiles are the A100-SXM4-40GB profiles in
the [MIG user guide][mig-profiles].

### Part B: a node that joins unvalidated

Part B builds one control plane and one worker. The worker joins with the
taint `gpu.example.com/unvalidated=true:NoSchedule` and, once it is up, the
label `gpu.example.com/expected-gpus=3`. Steps 7 to 9 are script-only for the
cluster config, the fake plugin's DaemonSet and the torch image. They are
the recipes of [12.11][c12-11] and [12.12][c12-12] with the changes named
here. The chapter shows their output, and the manifests that carry this
chapter's lesson.

#### Step 7: build the images and create the cluster (script-only)

The script builds the fake device plugin and the torch image, then creates
the kind cluster. The image builds print:

```bash
docker build -q -t "$FAKE" "$SRC" >/dev/null && echo "built $FAKE"
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
```

<!-- gate: output -->
```text
built p12-20/fakegpu:lab
torch 2.15.0+cpu gloo True
```

The worker's entry in the kind config is the fragment that matters. The kubeadm
join configuration puts the taint on the node at registration, before any Pod
can land on it. The control plane's entry in the config mounts the Pod Security
admission file that [00.07][c00-07] builds its cluster from, and sets the etcd
option named in the header.

```yaml
  - role: worker
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: JoinConfiguration
        nodeRegistration:
          taints:
            - {key: gpu.example.com/unvalidated, value: "true", effect: NoSchedule}
```

The script then labels the worker with `gpu.example.com/expected-gpus=3`,
the inventory's count that the gate's device check reads. The cluster
was ready after 46 seconds. The node list, and the worker's taint and
label, read:

<!-- gate: output -->
```text
kubectl context: kind-p12-20-node
the cluster was ready after 46 seconds
```

```bash
kubectl get nodes
kubectl get node "$W" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}'
kubectl get node "$W" --show-labels | tr ',' '\n' | grep expected-gpus
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE   VERSION
p12-20-node-control-plane   Ready    control-plane   38s   v1.37.0
p12-20-node-worker          Ready    <none>          23s   v1.37.0
gpu.example.com/unvalidated=true:NoSchedule
gpu.example.com/expected-gpus=3
```

#### Step 8: five namespaces (script-only)

The script applies `namespaces.yaml`. The validation namespace and the two
team namespaces are `restricted` and each get a ServiceAccount named `lab`
with no token mounted, and a default-deny NetworkPolicy. This is
`p12-20-val`. The script applies the same three objects to `p12-20-team-a`
and `p12-20-team-b`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-20-val
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: p12-20-val}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-20-val}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

The Kueue namespace is `restricted` as well and has neither the
ServiceAccount nor the policy. The plugin namespace is the exception. It
enforces `privileged` and warns and audits at `restricted`, and it has the
ServiceAccount and the policy:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-20-plugin
  labels: {pod-security.kubernetes.io/enforce: privileged, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
```

<!-- gate: output -->
```text
namespace/p12-20-val created
serviceaccount/lab created
networkpolicy.networking.k8s.io/default-deny created
# ...
namespace/p12-20-kueue created
namespace/p12-20-plugin created
serviceaccount/lab created
networkpolicy.networking.k8s.io/default-deny created
```

#### Step 9: the fake plugin advertises three GPUs (script-only)

The script applies `plugin.yaml`, which runs the fake device plugin as a
DaemonSet on the worker. The DaemonSet tolerates the unvalidated taint, and
nothing else in the cluster does. It has to run on the node before the node
can be checked. The apply prints a PodSecurity warning for the plugin's Pod.
The warning names the `restricted` profile, which the plugin cannot meet,
because it runs as root and mounts a host directory. That is the reason the
namespace is a registered exception.

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "device-plugins" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
daemonset.apps/fake-gpu created
```

Check that the worker advertises three GPUs:

```bash
kubectl get node "$W" -o jsonpath='capacity {.status.capacity.nvidia\.com/gpu}, allocatable {.status.allocatable.nvidia\.com/gpu}{"\n"}'
```

<!-- gate: output -->
```text
capacity 3, allocatable 3
```

The count is an extended resource on the Node's status, and an extended
resource must be advertised in integer amounts
([extended resources on a node][extended-node]).

#### Step 10 (deliberate): a Pod with no toleration stays Pending

This step is deliberate. The script creates a plain Pod in `p12-20-team-a`
with no toleration. It asks for one `nvidia.com/gpu` and carries the baseline
of [01.01][c01-01]:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: plain, namespace: p12-20-team-a}
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "ls /dev | grep -c nvidia; env | grep FAKE_GPU; sleep 3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, nvidia.com/gpu: 1}}
```

The Pod stays Pending, and the scheduler's event says why:

```bash
kubectl -n "$NSA" get pod plain
kubectl -n "$NSA" get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}' | cut -c1-210; echo
```

<!-- gate: output -->
```text
NAME    READY   STATUS    RESTARTS   AGE
plain   0/1     Pending   0          0s
0/2 nodes are available: 2 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The taint has effect `NoSchedule`, so the scheduler leaves the Pod Pending.
The effect does not evict Pods that already run on the node. The
[taints and tolerations page][taints] describes the effects.

#### Step 11: Kueue, and a flavor that carries the toleration

The script installs Kueue with Helm into `p12-20-kueue`, a namespace that
enforces `restricted`, and the controller starts under it. The chart values
carry this chapter's two changes. The controller runs on the control plane,
because the worker is tainted. And the queues meter only GPUs, so cpu and memory
stay out of the quota, which the baseline's requests and limits would otherwise
count:

```yaml
controllerManager:
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  manager:
    image:
      tag: v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job"]}
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
```

Helm reports the release, and the script waits until the Kueue webhooks
answer a server-side dry run:

<!-- gate: output -->
```text
NAME: kueue
NAMESPACE: p12-20-kueue
STATUS: deployed
REVISION: 1
the Kueue webhooks answer
```

The validation queue is three objects. A ResourceFlavor carries the
toleration. A ClusterQueue covers that flavor with a quota of 2 GPUs and
admits only the validation namespace. A LocalQueue in the validation
namespace points at it. Only a Workload that goes through the LocalQueue can
reach the unvalidated node, because only its Pods get the toleration.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-unvalidated}
spec:
  tolerations: [{key: gpu.example.com/unvalidated, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-validation}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-20-val}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-unvalidated, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: validation, namespace: p12-20-val}
spec: {clusterQueue: p12-20-validation}
```

<!-- gate: output -->
```text
resourceflavor.kueue.x-k8s.io/p12-20-unvalidated created
clusterqueue.kueue.x-k8s.io/p12-20-validation created
localqueue.kueue.x-k8s.io/validation created
```

The Kueue flavor model is in the [ResourceFlavor docs][kueue-flavor] and the
[ClusterQueue docs][kueue-cq]. Kueue adds the flavor's `spec.tolerations` to
the Pods of a workload. For taint-based selection the page says Kueue does
not add tolerations for the flavor's taints, so the toleration has to be
written on the flavor itself, as it is here.

#### Step 12: the acceptance identity

Acceptance is the step where a run that meets its threshold lifts the taint.
The script `accept-node.sh`, in the section on the controller stand-in,
stands in for a controller that does that. It gets a ServiceAccount named
`acceptance`, a ClusterRole that reads and patches nodes and creates events,
and a Role in the validation namespace that reads Jobs, Pods and Pod logs.
The ServiceAccount mounts no token, because the script uses it through
`--as`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: acceptance, namespace: p12-20-val}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-20-acceptance}
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, patch]}
  - {apiGroups: [""], resources: [events], verbs: [create]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-20-acceptance}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-20-acceptance}
subjects: [{kind: ServiceAccount, name: acceptance, namespace: p12-20-val}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: acceptance, namespace: p12-20-val}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods, pods/log], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: acceptance, namespace: p12-20-val}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: acceptance}
subjects: [{kind: ServiceAccount, name: acceptance, namespace: p12-20-val}]
```

Then the script asks the API server three questions as that ServiceAccount:

```bash
kubectl apply -f accept-rbac.yaml
kubectl auth can-i patch nodes --as=system:serviceaccount:$NSV:acceptance 2>/dev/null
kubectl auth can-i delete nodes --as=system:serviceaccount:$NSV:acceptance 2>/dev/null
kubectl auth can-i create pods -n $NSV --as=system:serviceaccount:$NSV:acceptance
```

<!-- gate: output -->
```text
serviceaccount/acceptance created
clusterrole.rbac.authorization.k8s.io/p12-20-acceptance created
clusterrolebinding.rbac.authorization.k8s.io/p12-20-acceptance created
role.rbac.authorization.k8s.io/acceptance created
rolebinding.rbac.authorization.k8s.io/acceptance created
yes
no
no
```

The identity can patch the node, which is the write that lifts the taint,
sets the label and cordons. It cannot delete the node, and it cannot create
Pods. Scope is the reason to give the controller its own identity instead of
cluster-admin.

### Part B, continued: the gate

Steps 13 to 16 finish Part B. Step 13 builds the validation Job and the
network around it. Step 14 measures the node with no threshold, so the run
records the node's own baseline. Step 15 runs the gated check and the
controller stand-in. Step 16 confirms that the node takes ordinary work.

#### Step 13: the validation Job, its Service and its policy

A headless Service gives the Pods stable DNS names. The `allow-ranks`
NetworkPolicy lets the ranks reach each other, and nothing else reach them.
Egress goes to the ranks and to DNS in `kube-system`. The ranks rendezvous
on port 29500, and the Service publishes addresses before the Pods are Ready,
so rank 0's name resolves while the other rank starts. Neither object is a
workload, so the baseline does not apply to them.

```yaml
apiVersion: v1
kind: Service
metadata: {name: val, namespace: p12-20-val}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: val}
  ports: [{name: rendezvous, port: 29500}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: p12-20-val}
spec:
  podSelector: {matchLabels: {app: val}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: val}}}]
  egress:
    - to: [{podSelector: {matchLabels: {app: val}}}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
```

The Job is a workload, so it carries the baseline in full. This is the first
run, `val-baseline`, with no threshold (`MIN_BUSBW` is `"0"`). The gated run
and the failing run use the same Job. Only the name, `MASTER_ADDR` and
`MIN_BUSBW` change.

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: val-baseline
  namespace: p12-20-val
  labels: {kueue.x-k8s.io/queue-name: validation}
spec:
  suspend: true
  completionMode: Indexed
  completions: 2
  parallelism: 2
  backoffLimit: 0
  template:
    metadata:
      labels: {app: val}
    spec:
      subdomain: val
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ranks
          image: p12-20/gloo:dev
          imagePullPolicy: Never
          command: ["sh", "/app/rank.sh"]
          env:
            - {name: HOME, value: /tmp}
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: WORLD_SIZE, value: "4"}
            - {name: MASTER_ADDR, value: "val-baseline-0.val"}
            - {name: GLOO_SOCKET_IFNAME, value: eth0}
            - {name: MIN_BUSBW, value: "0"}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1Gi, nvidia.com/gpu: 1}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

Read it field by field. The Job is `suspend: true` and carries the Kueue queue
label, so Kueue admits it through the `validation` queue and unsuspends it.
The Job runs in Indexed mode, so each Pod gets an index, and `subdomain: val`
puts its name under the headless Service. Pod 0 is `val-baseline-0.val`, and
every rank reads that address from `MASTER_ADDR`. `WORLD_SIZE` is 4, because
`rank.sh` starts two ranks in each Pod, numbered from the Pod's index, and
there are two Pods. `GLOO_SOCKET_IFNAME` names the interface the ranks use.
Each Pod asks for one `nvidia.com/gpu`, which the quota of 2 allows for both.
The Pod has no toleration of its own: the flavor adds it at admission. The
image is built by step 7 and loaded into the worker, so its pull policy is
`Never`. It runs as 65532, which the build sets with `USER`. The baseline
explains the other fields in [01.01][c01-01]. The memory request and limit
are the lab's choice. Each rank peaked at 303 MiB resident (step 15), so two in
a Pod stay under the 768 MiB request. The sweep is a script in the
image, and the lines that matter are these:

```python
factor = 2 * (world - 1) / world        # the nccl-tests all-reduce factor
for mib in (1, 4, 16, 64):              # the sweep stops at 64 MiB
    ...                                 # warm up, then time five all-reduces
    alg = mib * 1048576 / dt / 1e9
    bus = alg * factor
...
ok = bool((x == float(world) ** 7).all())   # seven all-reduces of ones
passed = ok and bus >= min_bus
```

The all-reduce must sum correctly (`ok`), and the busbw at 64 MiB must reach
`MIN_BUSBW`. If rank 0 fails either, it exits 1 and the Job fails.

```bash
kubectl apply -f val-net.yaml
```

<!-- gate: output -->
```text
service/val created
networkpolicy.networking.k8s.io/allow-ranks created
```

#### Step 14: a baseline run with no threshold

The sweep runs four message sizes, 1, 4, 16 and 64 MiB. The gate reads the
64 MiB row. This run has no threshold, so it records what the node can do.
The first two commands show the Kueue path: the Workload is admitted by
`p12-20-validation`, and both Pods tolerate the taint. The third prints the
sweep and the gate line.

```bash
kubectl -n "$NSV" get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:.status.admission.clusterQueue
kubectl -n "$NSV" get pods -l app=val -o jsonpath='{range .items[*]}{.spec.nodeName}{" tolerates "}{.spec.tolerations[?(@.key=="gpu.example.com/unvalidated")].key}{"\n"}{end}'
kubectl -n "$NSV" logs -l job-name=val-baseline --tail=-1 --prefix=false | grep -E '^(size|gate)'
```

<!-- gate: output -->
```text
NAME                     QUEUE        ADMITTED
job-val-baseline-2f6f3   validation   p12-20-validation
p12-20-node-worker tolerates gpu.example.com/unvalidated
p12-20-node-worker tolerates gpu.example.com/unvalidated
size   1 MiB  time      2.8 ms  algbw  0.378 GB/s  busbw  0.566 GB/s
size   4 MiB  time      5.3 ms  algbw  0.792 GB/s  busbw  1.188 GB/s
size  16 MiB  time     16.6 ms  algbw  1.012 GB/s  busbw  1.518 GB/s
size  64 MiB  time     63.0 ms  algbw  1.064 GB/s  busbw  1.597 GB/s
gate: ranks=4 sum_ok=True busbw_64MiB=1.597 GB/s min=0.000 GB/s -> pass
```

Check the factor against a row. At 64 MiB, algbw is 1.064 GB/s, and 1.064
times 1.5 is 1.596. The table reads 1.597 because the script multiplies
unrounded numbers. The script then derives the two thresholds from the
baseline:

<!-- gate: output -->
```text
baseline busbw 1.597 GB/s; the pass threshold is half of it (0.798) and the failing threshold is four times it (6.388)
```

Step 15 sets the minimum to the pass threshold, 0.798 GB/s. Step 22 sets it
to the failing one, 6.388 GB/s.

#### Step 15: the gated run passes, and the node is untainted

The gated run is the same Job with `MIN_BUSBW` at 0.798. The controller
stand-in reads the Job's result, checks that the node's allocatable GPUs equal
its `expected-gpus` label, and then removes the taint and adds the
`validated-on` label. The `sort` puts the gate line first, then the rank
memory lines, then the sweep rows.

```bash
kubectl -n "$NSV" logs -l job-name=val-gate --tail=-1 --prefix=false | grep -E '^(size|gate|rank)' | sort
bash accept-node.sh "$W" val-gate
kubectl get node "$W" -o jsonpath='taints: {.spec.taints}{"\n"}validated-on: {.metadata.labels.gpu\.example\.com/validated-on}{"\n"}'
```

<!-- gate: output -->
```text
gate: ranks=4 sum_ok=True busbw_64MiB=1.607 GB/s min=0.798 GB/s -> pass
rank 0 peak RSS 303 MiB
rank 1 peak RSS 303 MiB
rank 2 peak RSS 303 MiB
rank 3 peak RSS 303 MiB
size   1 MiB  time      3.5 ms  algbw  0.302 GB/s  busbw  0.453 GB/s
size   4 MiB  time      4.7 ms  algbw  0.884 GB/s  busbw  1.326 GB/s
size  16 MiB  time     17.3 ms  algbw  0.971 GB/s  busbw  1.456 GB/s
size  64 MiB  time     62.6 ms  algbw  1.071 GB/s  busbw  1.607 GB/s
node/p12-20-node-worker untainted
node/p12-20-node-worker labeled
p12-20-node-worker: validated (gate: ranks=4 sum_ok=True busbw_64MiB=1.607 GB/s min=0.798 GB/s -> pass)
taints: 
validated-on: 2026-12-16
```

The run passed at 1.607 GB/s, above the 0.798 GB/s minimum. The node has no
taint left and carries `validated-on: 2026-12-16`. The script then prints two
checks:

<!-- gate: output -->
```text
check: the validation Job passed: ok
check: the node has no unvalidated taint left: ok
```

#### Step 16: the node takes work

The plain Pod from step 10 was held off the node until now, and it schedules
here. A second Pod, `nogpu`, asks for no GPU. It has the same baseline as
`plain`, no GPU limit and a plain sleep:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: nogpu, namespace: p12-20-team-a}
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "sleep 3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
```

The check counts the `nvidia` entries in `/dev` inside it:

```bash
kubectl -n "$NSA" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
kubectl -n "$NSA" logs plain
kubectl -n "$NSA" exec nogpu -- sh -c 'ls /dev | grep -c nvidia || true'
```

<!-- gate: output -->
```text
NAME    NODE                 PHASE
nogpu   p12-20-node-worker   Running
plain   p12-20-node-worker   Running
0
FAKE_GPU_VISIBLE_DEVICES=gpu-2
0
```

Both Pods run on the node. The log of `plain` is its own two commands. The
first `0` is the count of `nvidia` entries in its `/dev`, and the line after
it is the variable the fake plugin sets for the device it handed out. The last
`0` is the count in the `nogpu` Pod. Even `plain`, which holds a GPU, sees
none. The fake plugin creates no device node, and kind has no GPU. So the
zero for `nogpu` proves nothing here. The script says so itself: "on this node
the second count is 0 because there is no GPU at all; the check means
something only on a real GPU node". Run the same check on a GPU node before
you rely on it.

### Part C: sharing

Part C changes how the node advertises its GPUs. Steps 17 and 18 change the
layout, and steps 19 to 21 put the new names under quota and price them. The
node is stood in for by three A100-40GB cards, one of them time-sliced and two
of them split with MIG.

#### Step 17: the sharing config and the layout

The config uses the device plugin's real schema. It time-slices
`nvidia.com/gpu` into four replicas, and it sets `failRequestsGreaterThanOne`
to true. The README recommends that setting, but it is false by default
([device plugin README][dp]). The fake plugin advertises what this config
would advertise on a real node.

```bash
cat cfg/time-slicing.yaml cfg/layout.txt
```

<!-- gate: output -->
```text
version: v1
sharing:
  timeSlicing:
    renameByDefault: false
    failRequestsGreaterThanOne: true
    resources:
      - name: nvidia.com/gpu
        replicas: 4
the node is stood in for as three A100-40GB cards, migStrategy: mixed
  GPU 0   whole, time-sliced by the config above      -> nvidia.com/gpu          1 x 4 replicas = 4
  GPU 1   MIG, seven 1g.5gb instances (documented max) -> nvidia.com/mig-1g.5gb   7
  GPU 2   MIG, two 3g.20gb instances (documented max)  -> nvidia.com/mig-3g.20gb  2
```

The layout gives four `nvidia.com/gpu` from GPU 0, seven
`nvidia.com/mig-1g.5gb` from GPU 1 and two `nvidia.com/mig-3g.20gb` from
GPU 2. Under the mixed strategy, MIG devices appear under their profile names,
as the [operator MIG page][op-mig] describes.

#### Step 18: a layout change needs a free GPU

Changing the layout changes what the node advertises, so the node must be
empty first. The script cordons and drains the node, applies the DaemonSet
with `-count=4`, and uncordons it. The MIG manager does the same on a real
node. The operator page says it "first stops all GPU pods, including device
plugin, GPU feature discovery, and DCGM exporter".

```bash
kubectl cordon "$W"
kubectl drain "$W" --ignore-daemonsets --delete-emptydir-data --timeout=120s 2>&1 | tail -n 2
kubectl apply -f plugin-sliced.yaml
```

<!-- gate: output -->
```text
node/p12-20-node-worker cordoned
# ...
node/p12-20-node-worker drained
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "device-plugins" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
daemonset.apps/fake-gpu configured
```

The warning is the restricted check on the plugin's Pod. It mounts a
`hostPath` and runs as root. Step 8 made its namespace the privileged one, so
the apply prints what the plugin would fail under `restricted`.

The plugin now advertises four `nvidia.com/gpu`. The MIG names come from a
node status patch, which the script runs quietly, between the apply and the
uncordon. The patch writes both capacity and allocatable. It also labels the
node with the sharing mode that the Kueue flavors select, and moves the
`expected-gpus` label to 4, because the inventory follows the layout:

```bash
kubectl patch node "$W" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/capacity/nvidia.com~1mig-3g.20gb","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-3g.20gb","value":"2"}]'
kubectl label node "$W" gpu.example.com/sharing=time-slicing gpu.example.com/mig-strategy=mixed gpu.example.com/expected-gpus=4 --overwrite
```

The `~1` in each path is the escape for the slash in `nvidia.com/...` ([extended
resources on a node][extended-node]). The script patches allocatable as well as
capacity, and it did so before any run showed whether capacity alone would have
been enough. A real plugin advertises through the kubelet and needs no patch.

```bash
kubectl uncordon "$W"
kubectl get node "$W" -o json | python3 -c 'import json,sys; a=json.load(sys.stdin)["status"]["allocatable"]; [print(k, a[k]) for k in sorted(a) if k.startswith("nvidia.com")]'
```

<!-- gate: output -->
```text
node/p12-20-node-worker uncordoned
nvidia.com/gpu 4
nvidia.com/mig-1g.5gb 7
nvidia.com/mig-3g.20gb 2
```

The allocatable counts match the layout in step 17. The script draws the
consequence: "a changed layout is a changed node: it goes back through
validation (the lifecycle in the chapter), which this lab does in step 22".

#### Step 19: queues and tenant Jobs

Each advertised name gets a Kueue flavor, and each team gets its own
ClusterQueue. The flavor `p12-20-timesliced` selects the node label that
marks time-slicing, and `p12-20-mig-mixed` the label that marks the mixed
strategy. A flavor belongs to one resource group, so each queue has one group
per resource. Team a's queue covers `nvidia.com/gpu` and
`nvidia.com/mig-1g.5gb`. Team b's queue covers those two and
`nvidia.com/mig-3g.20gb`. Each team has a LocalQueue named `shared` in its
namespace.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-timesliced}
spec: {nodeLabels: {gpu.example.com/sharing: time-slicing}}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-mig-mixed}
spec: {nodeLabels: {gpu.example.com/mig-strategy: mixed}}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-team-a}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-20-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-timesliced, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
    - coveredResources: [nvidia.com/mig-1g.5gb]
      flavors: [{name: p12-20-mig-mixed, resources: [{name: nvidia.com/mig-1g.5gb, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-team-b}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-20-team-b}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-timesliced, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
    - coveredResources: [nvidia.com/mig-1g.5gb, nvidia.com/mig-3g.20gb]
      flavors: [{name: p12-20-mig-mixed, resources: [{name: nvidia.com/mig-1g.5gb, nominalQuota: 3}, {name: nvidia.com/mig-3g.20gb, nominalQuota: 2}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: shared, namespace: p12-20-team-a}
spec: {clusterQueue: p12-20-team-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: shared, namespace: p12-20-team-b}
spec: {clusterQueue: p12-20-team-b}
```

The seven tenant Jobs come from one template. This is `a-sliced`, which asks
for two time-sliced GPUs. It carries the baseline, and the table after it
lists what differs in the other six:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: a-sliced
  namespace: p12-20-team-a
  labels: {kueue.x-k8s.io/queue-name: shared}
spec:
  suspend: true
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
          command: ["sh", "-c", "trap 'exit 0' TERM; sleep 3600 & wait"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, "nvidia.com/gpu": 2}}
```

| Job | Namespace | Resource in the limit | Count |
|---|---|---|---|
| a-sliced | p12-20-team-a | `nvidia.com/gpu` | 2 |
| a-extra | p12-20-team-a | `nvidia.com/gpu` | 1 |
| a-mig1 | p12-20-team-a | `nvidia.com/mig-1g.5gb` | 4 |
| a-mig3 | p12-20-team-a | `nvidia.com/mig-3g.20gb` | 1 |
| b-sliced | p12-20-team-b | `nvidia.com/gpu` | 1 |
| b-mig1 | p12-20-team-b | `nvidia.com/mig-1g.5gb` | 3 |
| b-mig3 | p12-20-team-b | `nvidia.com/mig-3g.20gb` | 2 |

Only the name, the namespace, the resource and the count change. The seven
Jobs reuse the `lab` ServiceAccount and the baseline of their namespace.

```bash
kubectl apply -f sharing-queues.yaml
kubectl apply -f tenant-jobs.yaml
```

<!-- gate: output -->
```text
resourceflavor.kueue.x-k8s.io/p12-20-timesliced created
resourceflavor.kueue.x-k8s.io/p12-20-mig-mixed created
clusterqueue.kueue.x-k8s.io/p12-20-team-a created
clusterqueue.kueue.x-k8s.io/p12-20-team-b created
localqueue.kueue.x-k8s.io/shared created
localqueue.kueue.x-k8s.io/shared created
job.batch/a-sliced created
job.batch/a-extra created
job.batch/a-mig1 created
job.batch/a-mig3 created
job.batch/b-sliced created
job.batch/b-mig1 created
job.batch/b-mig3 created
```

The Kueue pages for the fields are [ResourceFlavor][kueue-flavor] and
[ClusterQueue][kueue-cq]. The fair sharing and preemption that sit on top of
these quotas are in [12.16][c12-16]. This chapter adds flavors and quotas
only.

#### Step 20 (deliberate): who was admitted

The first command lists the workloads and the ClusterQueue that admitted each
one. Two Jobs stay pending on purpose. `a-extra` asks for more
`nvidia.com/gpu` than its flavor has left. `a-mig3` asks for a MIG name that
team a's ClusterQueue does not cover. The next two commands print the
message of each, and the last lists the running Pods with the node selector
that their flavor added.

```bash
kubectl get workloads -A -o custom-columns=NS:.metadata.namespace,JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.admission.clusterQueue
kubectl -n "$NSA" get workload -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="a-mig3")]}{.status.conditions[0].message}{"\n"}{end}' | cut -c1-200
kubectl -n "$NSA" get workload -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="a-extra")]}{.status.conditions[0].message}{"\n"}{end}' | cut -c1-200
kubectl get pods -A -l job-name --field-selector status.phase=Running -o custom-columns=NS:.metadata.namespace,POD:.metadata.generateName,SELECTOR:.spec.nodeSelector
```

<!-- gate: output -->
```text
NS              JOB            ADMITTED
p12-20-team-a   a-extra        <none>
p12-20-team-a   a-mig1         p12-20-team-a
p12-20-team-a   a-mig3         <none>
p12-20-team-a   a-sliced       p12-20-team-a
p12-20-team-b   b-mig1         p12-20-team-b
p12-20-team-b   b-mig3         p12-20-team-b
p12-20-team-b   b-sliced       p12-20-team-b
p12-20-val      val-baseline   p12-20-validation
p12-20-val      val-gate       p12-20-validation
couldn't assign flavors to pod set main: resource nvidia.com/mig-3g.20gb unavailable in ClusterQueue
couldn't assign flavors to pod set main: insufficient unused quota for nvidia.com/gpu in flavor p12-20-timesliced, 1 more needed
NS              POD         SELECTOR
p12-20-team-a   a-mig1-     map[gpu.example.com/mig-strategy:mixed]
p12-20-team-a   a-sliced-   map[gpu.example.com/sharing:time-slicing]
p12-20-team-b   b-mig1-     map[gpu.example.com/mig-strategy:mixed]
p12-20-team-b   b-mig3-     map[gpu.example.com/mig-strategy:mixed]
p12-20-team-b   b-sliced-   map[gpu.example.com/sharing:time-slicing]
```

Team a's `a-sliced` took both of its time-sliced GPUs, so `a-extra` waits for
one more. Team b's queue covers `nvidia.com/mig-3g.20gb`, so `b-mig3` is
admitted, and team a's does not, so `a-mig3` is not. The selectors in the last
table are the flavors' `nodeLabels`, which became each Pod's `nodeSelector`.

#### Step 21: fractional GPUs as a cost per tenant

The chargeback script reads the running Pods and prices each limit at a rate
stated on the command line, 1.00 USD per card per hour. A time-sliced replica
costs the card divided by the replica count. A MIG instance costs the card
times its compute slices over seven. That is the lab's policy and not
NVIDIA's. The core of the script is the share table and the sum:

```python
price, cards, replicas = float(sys.argv[1]), 3, 4
share = {"nvidia.com/gpu": 1 / replicas,
         "nvidia.com/mig-1g.5gb": 1 / 7, "nvidia.com/mig-3g.20gb": 3 / 7}
# for each Running Pod, for each limit in `share`:
#     cost = price * share[name] * int(qty), added to the Pod's namespace
# the platform's line is price * cards - everything that tenants hold
```

```bash
kubectl get pods -A -l job-name -o json | python3 chargeback.py 1.00
```

<!-- gate: output -->
```text
p12-20-team-a      1.071 USD/h
p12-20-team-b      1.536 USD/h
platform           0.393 USD/h  (idle replicas and slices, and the 1/7 the two 3g.20gb instances leave unusable)
node total         3.000 USD/h  (3 cards at 1.00)
```

Team a costs 1.071 USD/h: two replicas at a quarter of a card and four
`1g.5gb` at a seventh. Team b costs 1.536 USD/h: one replica, three `1g.5gb`
and two `3g.20gb` at three sevenths each. The platform carries 0.393 USD/h:
the one idle replica, a quarter of a card, and the 1/7 of the third card that
two `3g.20gb` instances leave unusable. The three lines
add up to the node's three cards at the stated rate. The price is an input you
set. It is not a cloud rate.

### Part D: a repaired node returns to burn-in

#### Step 22: the repaired node is unvalidated again

A repaired node goes back to the state it had before Part B. The step
re-taints the node and removes its `validated-on` label:

```bash
kubectl taint node "$W" gpu.example.com/unvalidated=true:NoSchedule --overwrite
kubectl label node "$W" gpu.example.com/validated-on-
```

<!-- gate: output -->
```text
node/p12-20-node-worker modified
node/p12-20-node-worker unlabeled
```

The script then deletes the tenant Jobs and runs the same validation Job
with a minimum of 6.388 GB/s, the failing threshold from step 14. The run
cannot pass. It measured 1.565 GB/s, so the gate reports `FAIL`. The Job's
true conditions are `FailureTarget` and `Failed`. `accept-node.sh` then
cordons the node and creates the Event:

```bash
kubectl -n "$NSV" logs -l job-name=val-fail --tail=-1 --prefix=false | grep -E '^gate'
kubectl -n "$NSV" get job val-fail -o jsonpath='{.status.conditions[?(@.status=="True")].type}{"\n"}'
bash accept-node.sh "$W" val-fail
kubectl get node "$W" -o jsonpath='unschedulable={.spec.unschedulable}{"\n"}'
kubectl get events --field-selector involvedObject.name="$W",reason=AcceptanceFailed -o custom-columns=TYPE:.type,REASON:.reason,MESSAGE:.message
```

<!-- gate: output -->
```text
gate: ranks=4 sum_ok=True busbw_64MiB=1.565 GB/s min=6.388 GB/s -> FAIL
FailureTarget Failed
node/p12-20-node-worker cordoned
event/acceptance-nbg85 created
p12-20-node-worker: cordoned (gate: ranks=4 sum_ok=True busbw_64MiB=1.565 GB/s min=6.388 GB/s -> FAIL)
unschedulable=true
TYPE      REASON             MESSAGE
Warning   AcceptanceFailed   gate: ranks=4 sum_ok=True busbw_64MiB=1.565 GB/s min=6.388 GB/s -> FAIL
```

The controller reads only the Job's result. The gate line carries the numbers
for a person, and the Job's status carries the decision. The baseline run, the
gated run and this run use the same Job, and only the threshold differs. The
script then prints three checks:

<!-- gate: output -->
```text
check: the failing run cordoned the node: ok
check: an Event records the failure: ok
check: the acceptance identity cannot delete the node: ok
```

#### Step 23: the footprint

The footprint is the memory of the two kind node containers at their peak
during the validation Jobs. The script samples `docker stats` every four
seconds while the ranks run, and `peak.py` reads the samples. The two maxima
may fall at different moments, so their sum is an upper bound on the peak of
the two together, as far as the samples saw it.

```bash
python3 peak.py mem.samples
```

<!-- gate: output -->
```text
peak p12-20-node-control-plane: 767.0 MiB
peak p12-20-node-worker: 878.2 MiB
peak of the two nodes added: 1645.2 MiB (maxima may fall at different moments)
```

The second part reads the containers now, and the host's memory pressure:

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CP" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
```

<!-- gate: output -->
```text
p12-20-node-control-plane 787.2MiB / 15.61GiB
p12-20-node-worker 221.8MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=4474
full avg10=0.00 avg60=0.00 avg300=0.00 total=4054
```

The two nodes added 1,645.2 MiB at their sampled peaks. At the end the
control plane held 787.2 MiB, above its sampled peak of 767.0 MiB, so the
sampling missed the true maximum. The worker held 221.8 MiB, on a host that
reports 15.61 GiB. The pressure averages read 0.00.

### What the lab showed

- **The gate on a threshold.** The sweep measured a baseline of 1.597 GB/s,
  set the pass line at 0.798 GB/s and passed a run at 1.607 GB/s. A run at
  1.565 GB/s against 6.388 GB/s failed, cordoned the node and wrote an Event
  (steps 14, 15 and 22). It did not show what a real GPU delivers or a real
  acceptance suite. The ranks ran gloo on CPU on a fake device plugin.
- **The taint.** A plain Pod stayed Pending while the taint stood, and it
  scheduled after the untaint (steps 10 and 16). The `nogpu` Pod saw no
  `nvidia` entries under `/dev`, which means nothing on a node with no GPU.
- **Versions as data.** The matrix blocked the images and nodes it should,
  and its tests fail on a mutant (steps 3 to 5). It read image configs only
  and started no container, so it did not show that an image runs on a driver.
- **Sharing and quota.** The node advertised four `nvidia.com/gpu`, seven
  `1g.5gb` and two `3g.20gb`, and Kueue admitted the Jobs whose names their
  queue covered and refused the two that were not (steps 18 to 20). It did not
  show isolation between replicas or partitions, because the plugin advertises
  names and shares nothing. Fair sharing and preemption are in [12.16][c12-16].
- **Cost and footprint.** The chargeback split 3.000 USD/h at a price the
  command states, and the footprint peaked at 1,645.2 MiB across two kind
  nodes (steps 21 and 23). It did not show real utilisation, the price of a
  real card or the footprint of a GPU node's driver and plugin.

## Cited, not run

The lab did not run the items below. Each has its source, so you can read the
details there, and each says why it was not run.

- **Exploiting CVE-2024-0132 and CVE-2025-23266.** This needs a vulnerable
  toolkit on a GPU host, and the lab publishes no exploit. Sources: the
  [NVD entry for CVE-2025-23266][nvd-23266], the
  [CNA record for CVE-2024-0132][cna-0132] and the
  [Wiz write-up][wiz]. NVIDIA's own bulletins, [a_id 5582][nv-5582] and
  [a_id 5659][nv-5659], answered 403 to automated fetch and were not read.
  The numbers come from NVIDIA's CNA records, NVD, the operator security
  page and release dates from GitHub. The fixed versions for CVE-2025-23266
  (toolkit 1.17.8, operator 25.3.1) come from the GitLab advisory database
  and Wiz, not from NVIDIA's bulletin.
- **A Pod with no GPU request seeing no `/dev/nvidia*` on a real GPU node.**
  The lab's count is 0 on kind only because there is no GPU, so the check
  passes vacuously. It needs a GPU node. Sources: the toolkit's
  [`NVIDIA_VISIBLE_DEVICES` semantics][tk-env] and its [CDI page][cdi].
- **Driver delivery and a kernel update.** The operator's driver container,
  precompiled driver images and a host-installed driver all need GPU nodes and
  a kernel to update. Sources: [precompiled drivers][precompiled] and
  [outdated kernels][outdated].
- **CUDA minor-version and forward compatibility at run time.** The lab
  evaluates `NVIDIA_REQUIRE_CUDA` against an inventory, starts no container
  and pulls no layer. Sources: [minor-version compatibility][mcompat] and
  [forward compatibility][fwd].
- **CDI mode on a host.** `nvidia-ctk cdi generate`, the `nvidia-cdi-refresh`
  service and a manual refresh after a MIG change need a host with the
  toolkit. Source: the toolkit's [CDI page][cdi].
- **The real acceptance suite.** `dcgmi diag` levels 1 to 4, nccl-tests
  `all_reduce_perf` against line rate, nvbandwidth and a thermal soak need
  GPUs. The lab's gloo busbw on CPU is not a GPU number. Sources: [DCGM
  diagnostics][dcgm], [nccl-tests PERFORMANCE.md][nccl] and the
  [nvbandwidth v1.0.0 README][nvbw]. This guide cites no thermal-soak tool.
- **Time-slicing and MPS behaviour on a real GPU.** Time-slicing has no memory
  or fault isolation, and MPS is experimental since v0.15.0 and not on MIG
  devices. The fake plugin advertises names and shares nothing. Source: the
  [device plugin README at v0.20.2][dp].
- **MIG partitions on hardware.** `single` against `mixed` on real cards, and
  the MIG manager's and mig-parted's reconfiguration, which stops GPU Pods,
  needs no user workloads, resets the GPU on Ampere and does not persist
  across reboots. The lab only drains a node, changes the advertised names and
  uncordons it. Sources: the operator's [MIG page][op-mig], the MIG user
  guide's [getting started][mig-start] and its
  [supported profiles][mig-profiles].
- **GPU Operator driver canary waves.** [12.12][c12-12] cites them and ran
  none, and neither does this lab. Source: the operator's
  [driver upgrades page][gpu-upg], as cited there.
- **A control that stops a Pod adding the unvalidated toleration itself.** The
  lab shows only that a Pod without the toleration stays Pending. A
  ValidatingAdmissionPolicy is the control, and it was not written or run.
  Source: the [ValidatingAdmissionPolicy reference][vap].
- **The lab on a 7 GiB host.** It ran only on a 16 GiB runner. A reader's
  memory budget is the sampled node-container peaks, about 1.6 GiB, plus
  Docker and the image build, which were not measured.

## How it works under the hood

A GPU Pod reaches a device through four layers. Each layer decides something
the layer above relies on, and each one has its own trust boundary. This
section follows the path from the image to the scheduler.

**The toolkit hooks run on the host.** When the runtime creates a container,
the NVIDIA Container Toolkit runs its createContainer hooks on the node, as
host processes, and they inherit the environment the image declares. That is
the mechanism behind CVE-2025-23266 (NVIDIAScape), which [the toolkit
section](#the-toolkit-is-an-escape-path) walks through with its affected
ranges. NVD gives it a CVSS v3.1 base score of 9.0 ([NVD][nvd-23266];
[Wiz write-up][wiz]).

**The runtime checks `NVIDIA_REQUIRE_*` before the start.** The runtime reads
the `NVIDIA_REQUIRE_*` variables before the process starts. Space-separated
constraints are ORed, comma-separated constraints are ANDed, and separate
variables are ANDed with each other. The constraints are `cuda`, `driver`,
`arch` and `brand`. If the driver cannot run the CUDA version the image asks
for, the container does not start. `NVIDIA_DISABLE_REQUIRE` turns these checks
off. The [container toolkit's specialized Docker page][tk-env] gives the full
grammar. The three `nvidia/cuda` configs the lab read (step 2) show what a base
image carries: `NVIDIA_VISIBLE_DEVICES=all`, root, and a long list. The
12.4.1 list has 31 clauses, and the 12.9.1 and 13.5.1 lists have 61 each.

**The device manager counts devices as integers.** The kubelet's device
manager takes a plugin's devices as integer counts and advertises them on the
Node as extended resources. [12.11][c12-11] covers the device manager and the
plugin API in full. Here the point is the count. The fake plugin in the lab
advertises three GPUs, and the node reports `capacity 3, allocatable 3`.

**A status patch adds names with no plugin.** An extended resource can also
be added by a JSON patch to the Node's `status` subresource. The key is
written with `~1` for the slash, and the amount must be an integer. The
[extended resource page][extended-node] does not say whether the kubelet
overwrites a manual entry, and the lab did not test it. Treat a patched name
as state that a controller owns and rechecks, because nothing in the plugin
path keeps it true.

**Kueue admits against flavors and quotas.** A ResourceFlavor carries
`nodeLabels` and `tolerations`. At admission, Kueue adds the flavor's
tolerations and node labels to the Pod templates of the workload
([ResourceFlavor docs][kueue-flavor]). A ClusterQueue counts only the
resources it covers ([ClusterQueue docs][kueue-cq]). The lab shows the effect.
In step 20, `a-extra` and `a-mig3` were not admitted, because the queue has
no quota left for one name and does not cover the other. `b-mig3` was
admitted to the team-b queue. CPU and memory are kept out of the GPU quota
with `excludeResourcePrefixes`, as [12.16][c12-16] does.

**Acceptance sits between the plugin and the queue.** A node is held back by
a taint with the `NoSchedule` effect. It keeps new Pods without a matching
toleration off the node, and it does not evict Pods that already run there.
Only the validation flavor adds the toleration, so only the acceptance Job
can reach the node until the node passes. The order is: the plugin
advertises, the taint holds the node, the validation Job measures it, and a
controller removes the taint only on a pass.

## Production notes

Pin the toolkit and the GPU Operator, and reread the CVE table at every
release. [12.02][c12-02] pins GPU Operator v26.7.2, whose chart carries toolkit
v1.20.1. That is above 1.17.8, the fixed version for CVE-2025-23266. The
chart values are the source for that pair ([values file][values]). A newer
release has its own chart values, so check them again on each bump.

> **In production:** Recheck the CVE table on every operator and toolkit
> bump. Read the affected ranges for legacy mode and CDI mode separately,
> and do not assume a newer number is fixed.

Roll a toolkit or operator change in canary waves, one node group at a time.
[12.12][c12-12] covers the wave plan and the stop rules. The version matrix
gates the wave: run it on the inventory the upgrade would produce, and stop
on exit 1.

> **In production:** Canary a toolkit change on one node class first. A bad
> hook or a bad flag shows up on the canary before it reaches the fleet.

The operator namespace is an administrator's namespace. The operands run
privileged, with `hostPID` and `hostIPC`, as the [operator security
page][gpu-sec] states. Its Pod Security label is `enforce=privileged`.

> **In production:** Keep the operator namespace admin-only. A Pod that
> reaches it can act as a privileged process on the host. Set
> `toolkit.enabled=false` where the node image already carries the runtime,
> and `driver.enabled=false` where it carries the driver.

Set `failRequestsGreaterThanOne` to true, and set `renameByDefault` to true when
you share GPUs. With `renameByDefault` true, a shared replica is advertised as
`nvidia.com/gpu.shared`, so it draws its quota from that name and not from the
whole-card name. The lab's sharing config sets `renameByDefault: false` so that
the lab could show the cost of it: a time-sliced replica counts against the same
name as a whole card. [12.16][c12-16] covers the sharing rules.

> **In production:** Use `renameByDefault: true`. Shared replicas then have
> their own name, their own quota and their own review. Give untrusted
> tenants an exclusive GPU or a MIG partition, because time-slicing has no
> memory or fault isolation.

A MIG layout change is a drain and a re-validation, not a label edit. The
MIG manager stops every GPU Pod on the node, including the device plugin, and
it requires that no user workload runs on the GPUs it configures. After the
change, the node runs the acceptance Job again before it takes work.

> **In production:** Drain the node, change the layout, and run the
> acceptance Job before you uncordon it. Do not let a tenant Pod start on a
> half-set layout.

Replace a node that fails burn-in twice. One failure can be a fault that a
rerun clears, and a second failure on the same node is the signal to stop
rerunning it. The number two is this guide's rule of thumb, not a vendor's.
[19.04][c19-04] covers the node replacement path.

> **In production:** Count burn-in failures per node. The second failure is
> the trigger to replace the node, not another rerun.

Build the baseline from known-good nodes of the same SKU. The lab records
the first run on the node itself and sets its thresholds from that run: a
pass at half the baseline busbw and a failure at four times the baseline. In
a fleet, take the baseline from several known-good nodes of the same GPU
model and driver, and set the thresholds once for that class.

> **In production:** Never use a suspect node as its own baseline. A node
> that is slow from the start passes its own threshold.

The lab's controller is a stand-in. A production controller must keep state
across restarts: the node under test, the run it started, and the taint it
owns. A stand-in that forgets this state can lose track of a run that is half
done.

> **In production:** Store the controller's state. A restarted controller
> must find the run in progress and resume or fail it, not start over
> blindly.

Stop production Pods from adding the validation toleration. A Pod that
carries `gpu.example.com/unvalidated` can land on an unvalidated node without
going through the queue. Use admission control to refuse that toleration from
every Pod that is not an acceptance Job. The [ValidatingAdmissionPolicy
reference][vap] describes the rule type, and [05.07][c05-07] covers policy
as code in depth. The lab does not write this rule.

> **In production:** Admit the toleration only for the acceptance
> ServiceAccount and its namespace.

## Quick Reference

### Commands

```bash
# Read an image's config by index digest, with no layer pulled
crane config --platform linux/amd64 "nvidia/cuda@<index-digest>"

# Which node can start which image, and which toolkit is exposed
python3 matrix.py images cfg inventory.csv
python3 matrix.py toolkit inventory.csv

# Hold a new or repaired node until it is validated
kubectl taint node "$NODE" gpu.example.com/unvalidated=true:NoSchedule

# Read a validation run, and what Kueue admitted
kubectl -n "$NSV" logs -l job-name="$JOB" --tail=-1 --prefix=false | grep -E '^(size|gate)'
kubectl get workloads -A

# Find the acceptance failures on one node
kubectl get events --field-selector involvedObject.name="$NODE",reason=AcceptanceFailed
```

These two run on a GPU host, and the lab ran neither:

```bash
nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.yaml
dcgmi diag -r 1
```

`nvidia-cdi-refresh` regenerates the CDI spec when the toolkit or the driver
changes, and at boot. After a MIG reconfiguration, restart it by hand with
`systemctl restart nvidia-cdi-refresh.service` ([CDI support][cdi]). An exit
code of 226 from `dcgmi diag` means the run succeeded and reported an error,
so read the output and not only the code ([DCGM diagnostics][dcgm]).

### The sharing config

The device plugin's config for shared GPUs, in the form to run in production.
It is a fragment of the plugin's own file, not a Kubernetes manifest:

```yaml
version: v1
sharing:
  timeSlicing:
    renameByDefault: true
    failRequestsGreaterThanOne: true
    resources:
      - name: nvidia.com/gpu
        replicas: 4
```

### Checklist

- The toolkit and operator versions are pinned, and above the fixed versions
  in the CVE table.
- The matrix reports no BLOCKED pair for the images the node will run.
- The node carries the `expected-gpus` label and joins with the unvalidated
  taint.
- The ranks gate ran against a baseline from known-good nodes, and the
  controller removed the taint and set the date label only after a pass.
- A failed run left the node cordoned, with an Event as the ticket.
- The sharing config sets `renameByDefault` and `failRequestsGreaterThanOne`
  to true.
- The operator namespace is `enforce=privileged` and holds no tenant Pods.
- After a MIG layout change, the drain ran first and the gate ran again.

## Test your understanding

1. **Security.** Which toolkit versions does CVE-2025-23266 expose in legacy
   mode, and which in CDI mode? Name the one change that closes it without
   an upgrade.

<details>
<summary>Answer</summary>

Legacy mode is exposed up to and including 1.17.7. CDI mode is exposed only
before 1.17.5. The change that closes it without an upgrade is
`features.disable-cuda-compat-lib-hook = true` in
`/etc/nvidia-container-toolkit/config.toml`, which the Wiz write-up gives for
the legacy runtime. For the GPU Operator, add `disable-cuda-compat-lib-hook`
to `NVIDIA_CONTAINER_TOOLKIT_OPT_IN_FEATURES` through Helm. The fix itself is
toolkit 1.17.8 and operator 25.3.1.

</details>

2. **Security.** Why is an image with `NVIDIA_VISIBLE_DEVICES=all` a risk,
   and which two settings change that?

<details>
<summary>Answer</summary>

The base CUDA images set `all` by default, and where the runtime reads that
variable it asks for every GPU on the node, whatever the Pod requested. Two
settings change it. The first is CDI mode, which is the operator's
`cdi.enabled` and has been true by default since GPU Operator 25.10.0. The
specs it generates set `NVIDIA_VISIBLE_DEVICES` to `void`, which blocks device
injection through the variable. The second is that, with `cdi.enabled` true,
the operator no longer makes the `nvidia` runtime class the default handler,
so only Pods that ask for GPUs go through it. The lab could not show either,
because kind has no GPU (step 16).

</details>

3. **Security.** Why does the validation flavor carry the toleration, and why
   does the lab not stop a Pod from adding that toleration itself?

<details>
<summary>Answer</summary>

Kueue adds a flavor's tolerations to the Pods it admits, so only Pods admitted
through the validation queue reach the unvalidated node. Other queues do not
add it. The lab does not stop a Pod from writing the toleration into its own
spec, because it has no admission rule for that. A production cluster closes
the gap with a ValidatingAdmissionPolicy, which this lab names and does not
run.

</details>

4. For an all-reduce, busbw is algbw times 2(n-1)/n. What is the factor at
   n=2, and at n=4? Why does the lab use four ranks?

<details>
<summary>Answer</summary>

At n=2 the factor is 1.0, so busbw equals algbw and the second number adds
nothing. At n=4 it is 1.5. The factor corrects for the rank count, so busbw
can be compared with the hardware peak at any n, and algbw cannot. A real
single-node gate runs across all of the node's GPUs.

</details>

5. A clause list has space-separated and comma-separated parts. How does the
   runtime decide whether `NVIDIA_REQUIRE_CUDA` passes?

<details>
<summary>Answer</summary>

Space-separated clauses are ORed, so the list passes when the driver matches
any one of them. Inside one clause, comma-separated terms are ANDed, so every
term in that clause must hold. A separate `NVIDIA_REQUIRE_*` variable is ANDed
with the others. In the lab, `gpu-a` on driver 535 passes the 13.5.1 image
only through a brand and branch clause, and `gpu-b` on 550 has no clause that
holds.

</details>

6. The quota counts names. What does `renameByDefault: false` do to a Pod that
   requests one `nvidia.com/gpu` on a time-sliced node?

<details>
<summary>Answer</summary>

The replicas keep the name `nvidia.com/gpu`, so a request for 1 gets one
replica and not a card, and it draws from the same quota as a whole card. With
`renameByDefault: true`, the replicas are `nvidia.com/gpu.shared`, and that
name has its own quota.

</details>

7. Why does a MIG layout change need a drain first?

<details>
<summary>Answer</summary>

The MIG manager stops every GPU Pod on the node, including the device plugin,
and it requires that no user workload runs on the GPUs it configures. On
Ampere, enabling MIG mode also resets the GPU, and it stays pending while a
client uses the GPU. So the node is drained first, and validated again after.

</details>

8. The lab's chargeback names a stranded 1/7. What is it?

<details>
<summary>Answer</summary>

On the A100-40GB, a `3g.20gb` instance uses 3 of the card's 7 compute slices,
so two of them use 6. The remaining slice is not part of either instance. The
chargeback puts it under the platform line as unusable capacity, together with
the idle replicas.

</details>

## Further reading

- NVIDIA: the GPU Operator's [security page][gpu-sec], its [MIG page][op-mig],
  its [precompiled drivers][precompiled] and [getting started][op-start]
  pages. The container toolkit's [specialized Docker][tk-env] and
  [CDI support][cdi] pages.
- CUDA: [minor-version compatibility][mcompat] and
  [forward compatibility][fwd]. The device plugin [README][dp]. The
  [MIG user guide][mig-start]. [DCGM diagnostics][dcgm], the
  [nccl-tests performance notes][nccl] and the [nvbandwidth README][nvbw].
- Kubernetes and Kueue: [taints and tolerations][taints], [extended resources
  on a node][extended-node], [ResourceFlavor][kueue-flavor] and
  [ClusterQueue][kueue-cq].
- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Operator* (ch.28)** and
  ***Predictable Demands* (ch.2)**: operators that manage node-level
  infrastructure, as the GPU Operator does, and why declaring exact resource
  demands matters for a device that is counted in integers.

[c00-07]: ../00-foundations/07-local-cluster-setup.md
[c01-01]: ../01-core-workloads/01-pods.md#baseline
[c05-02]: ../05-security/02-pod-security.md
[c05-07]: ../05-security/07-admission-control-and-policy-as-code.md
[c12-02]: 02-gpus-and-accelerators.md
[c12-08]: 08-ml-platform-cost-and-mlops.md
[c12-11]: 11-dynamic-resource-allocation.md
[c12-12]: 12-gpu-fleet-operations.md
[c12-13]: 13-operating-an-inference-engine.md
[c12-16]: 16-sharing-a-gpu-fleet.md
[c19-04]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md
[cdi]: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/cdi-support.html
[cna-0132]: https://cveawg.mitre.org/api/cve/CVE-2024-0132
[cna-23266]: https://cveawg.mitre.org/api/cve/CVE-2025-23266
[cna-23359]: https://cveawg.mitre.org/api/cve/CVE-2025-23359
[cuda-rn]: https://docs.nvidia.com/cuda/cuda-toolkit-release-notes/index.html
[dcgm]: https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html
[dp]: https://github.com/NVIDIA/k8s-device-plugin/blob/v0.20.2/README.md
[extended-node]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[fwd]: https://docs.nvidia.com/deploy/cuda-compatibility/forward-compatibility.html
[gitlab-23266]: https://advisories.gitlab.com/golang/github.com/nvidia/nvidia-container-toolkit/CVE-2025-23266/
[gpu-sec]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/security.html
[gpu-upg]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-driver-upgrades.html
[hub-cuda]: https://hub.docker.com/r/nvidia/cuda
[kueue-cq]: https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/
[kueue-flavor]: https://kueue.sigs.k8s.io/docs/concepts/resource_flavor/
[lab-evidence]: ../examples/security-lab/evidence/12-20.txt
[lab-script]: ../examples/security-lab/labs/12-20.sh
[mcompat]: https://docs.nvidia.com/deploy/cuda-compatibility/minor-version-compatibility.html
[mig-profiles]: https://docs.nvidia.com/datacenter/tesla/mig-user-guide/supported-mig-profiles.html
[mig-start]: https://docs.nvidia.com/datacenter/tesla/mig-user-guide/getting-started-with-mig.html
[migparted]: https://github.com/NVIDIA/mig-parted/releases
[nccl]: https://github.com/NVIDIA/nccl-tests/blob/master/doc/PERFORMANCE.md
[nv-5582]: https://nvidia.custhelp.com/app/answers/detail/a_id/5582
[nv-5659]: https://nvidia.custhelp.com/app/answers/detail/a_id/5659
[nvbw]: https://github.com/NVIDIA/nvbandwidth/blob/v1.0.0/README.md
[nvd-0132]: https://nvd.nist.gov/vuln/detail/CVE-2024-0132
[nvd-23266]: https://nvd.nist.gov/vuln/detail/CVE-2025-23266
[op-mig]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-operator-mig.html
[op-sec]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/25.3/security.html
[op-start]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html
[outdated]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/install-gpu-operator-outdated-kernels.html
[precompiled]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/precompiled-drivers.html
[rel-1175]: https://github.com/NVIDIA/nvidia-container-toolkit/releases/tag/v1.17.5
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49835455938
[taints]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
[tk-env]: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html
[values]: https://raw.githubusercontent.com/NVIDIA/gpu-operator/v26.7.2/deployments/gpu-operator/values.yaml
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[wiz]: https://www.wiz.io/blog/nvidia-ai-vulnerability-cve-2025-23266-nvidiascape
