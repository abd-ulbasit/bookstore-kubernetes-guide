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
- say which toolkit versions the CVEs in the table touch, what CDI mode
  changes, and where each number comes from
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
The first is an image that sets `NVIDIA_VISIBLE_DEVICES=all`: the
`nvidia/cuda` base images do, and they carry no `User`, so they run as root
([Docker Hub][hub-cuda]). The second is a privileged hook on every container
start. On the affected toolkit releases, a `createContainer` hook runs
`nvidia-ctk` as a privileged host process, and it inherits environment
variables from the image ([Wiz][wiz]). The third is a scheduler. A Ready node
with free capacity gets Pods at once, unless something stops it.

[12.02][c12-02] owns host access and the sharing table, [12.12][c12-12] owns
the failure loop (the taint `gpu.example.com/unhealthy` and the condition
`GPUFatalXid`), and [19.04][c19-04] owns replacing hardware. This chapter owns
the stretch from a new or repaired node to a node that takes work. It touches
no GPU.

## Mental model

A GPU node moves through a lifecycle, and each state has one owner. The
platform team owns provisioning ([12.02][c12-02]). This chapter owns burn-in,
and burn-in again for a repaired node. The controller owns validated. The
scheduler and the queues own in service, where the ordinary flavors, which
select the labels of the node's sharing and MIG layout, admit work. A failure
signal such as the `GPUFatalXid` condition moves the node to suspect and
drained, and [12.12][c12-12] and [19.04][c19-04] own that path and the repair.

```mermaid
stateDiagram-v2
    [*] --> Provisioning
    Provisioning --> BurnIn: drivers, toolkit and CDI in place
    BurnIn --> Validated: gated run meets threshold
    BurnIn --> Drained: run misses threshold, cordon and Event
    Validated --> InService: taint removed, flavors admit the node
    InService --> Suspect: GPUFatalXid condition
    Suspect --> Drained: taint gpu.example.com/unhealthy
    Drained --> RepairOrRMA: hardware swapped or returned
    RepairOrRMA --> BurnIn: repaired node returns unvalidated
```

The `validated-on` label is a record for people and tooling. The taint is
what admits work. A Kueue flavor matches `nodeLabels` exactly, so a date
could not be selected anyway. If a flavor should require validation, the
controller must also set a fixed-value label such as
`gpu.example.com/validated=true`.

Two rules make the gate hold. The first is the taint: `NoSchedule` keeps new
Pods without a matching toleration off the node and does not evict Pods
already running, where `NoExecute` evicts ([Kubernetes][taints]). The second
is the door. A Kueue ResourceFlavor lists the toleration in `spec.tolerations`
and Kueue copies it into the Workload Pod templates ([Kueue][kueue-flavor]).
Only the validation queue's flavor carries it, and every other flavor leaves
the node alone.

The toleration only permits a Pod to land on a tainted node. It does not send
the Pod there. The lab has one GPU node, so the validation Job has nowhere
else to go. In a fleet the validation flavor, or the Job, must also select the
node under test, for example with `nodeLabels` on a label the controller sets
when the node joins (`gpu.example.com/validation-target: "true"`) or with
`kubernetes.io/hostname`. Without it the Job can land on any in-service GPU
node with a free `nvidia.com/gpu`, and use production GPUs that its own quota
never counts. The lab cannot show this. What burn-in measures on a real node
is cited, not run: DCGM diagnostics run at levels 1 to 4, and the NCCL busbw
figure is compared with the hardware peak ([DCGM][dcgm], [nccl-tests][nccl]).

## Threats and controls

The toolkit CVEs below bear on the gate. They are a selection, not a complete
list: CVE-2024-0132, its bypass CVE-2025-23359, CVE-2025-23266, called
NVIDIAScape, which is the hook case, its companion CVE-2025-23267, and
CVE-2026-24260, a race published in June 2026. [The toolkit
section](#the-toolkit-is-an-escape-path) lists the versions and sources. The
operator pinned in [12.02][c12-02] is v26.7.2, which ships toolkit v1.20.1,
above every fixed version ([values.yaml][values]).

| Threat | Control | Where it is checked |
|---|---|---|
| Toolkit hook escape: an image sets `LD_PRELOAD`, and a privileged `createContainer` hook loads it (CVE-2025-23266) | Toolkit at 1.19.1 or later. 1.17.8 closes only CVE-2025-23266 and CVE-2025-23267, and CVE-2026-24260 stays open until 1.19.1. The inventory is compared with the five CVEs of the table | Lab step 4; [NVD][nvd-23266] |
| Image with `NVIDIA_VISIBLE_DEVICES=all` asks for every GPU on the node | Generated CDI specs set the variable to `void`. With `accept-nvidia-visible-devices-as-volume-mounts` true (the default is false), `void` stops the runtime adding devices through volume-mount requests. Whether an image's `all` reaches a Pod that asked for no GPU depends on which runtime handles it. GPUs should come from the request | Cited, not run; the lab's step 16 check passes vacuously on kind. [CDI support][cdi] |
| New node takes production work as soon as it is Ready | The unvalidated taint, and one Kueue flavor with the toleration as the only door | Lab steps 10, 11 and 14; [taints][taints] |
| A Pod adds the unvalidated toleration itself | An admission policy refuses the toleration on any Pod that Kueue does not admit. Cited, not run in this lab | [ValidatingAdmissionPolicy][vap] |
| A validation Job lands on a production node | The validation flavor or Job also selects the node under test. Cited, not run: the lab has one GPU node | [ResourceFlavor][kueue-flavor] |
| Over-privileged acceptance identity | RBAC cannot narrow patch on nodes to taints ([12.12][c12-12]). Give the controller its own identity, bound to no workload | Lab step 12 |
| Time-slicing has no isolation | Share time-sliced replicas only among workloads of one trust domain. The device plugin README says "if one workload crashes, they all do" | [device plugin README][dp] |
| Quota counts names, not capacity | Ten replicas on eight GPUs advertise 80 `nvidia.com/gpu`. Count the names the config advertises, and recheck after each sharing change | Lab step 20; [ClusterQueue][kueue-cq] |

Time-slicing and MPS are different things, and the sharing row above covers
only the first. MPS is experimental from device plugin v0.15.0, and it is not
supported on devices with MIG enabled ([device plugin README][dp]). MIG is a
hardware partition, and its behaviour is cited, not run.

## Diagrams

The gate as a flowchart. Step 14 is the first run, with no threshold. It
records the busbw of this node, a stand-in for the fleet baseline.

```mermaid
flowchart TD
    A["Node joins with the unvalidated taint"] --> B["Plugin DaemonSet tolerates the taint"]
    B --> C["Kueue flavor with the toleration: validation queue only"]
    C --> D["Validation Job: four ranks, gloo on CPU"]
    D --> E{"Gated run meets threshold?"}
    E -- yes --> F["Controller removes the taint, sets the label"]
    E -- no --> G["Node cordoned, Event recorded"]
    F --> H["Taint gone: ordinary flavors admit work"]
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

A container whose image constraints the driver cannot meet does not start:
"If the version of the NVIDIA driver is insufficient to run this version of
CUDA, the container does not start" ([container toolkit][tk-env]). A node
that cannot match its image fails loudly at the first start.

## Driver delivery and what a kernel update does

The GPU driver is a kernel module built for one kernel at a time, so a kernel
update reaches every GPU node, and the work depends on how the driver is
delivered. With the operator's compiled driver container, every node rebuilds
the module against the headers of the new kernel, and a build that cannot find
them fails with `Could not resolve Linux kernel version` (see [outdated
kernels][outdated]). With a precompiled image (`driver.usePrecompiled=true`,
named `<branch>-<kernel>-<os>`) the node needs an image for the new kernel
and no compiler. NVIDIA builds those only for the `aws`, `azure`,
`azure-fde`, `generic`, `nvidia` and `oracle` variants, and they do not
support vGPU or GPUDirect Storage ([precompiled drivers][precompiled]). With a
host driver (`driver.enabled=false`) the kernel update and the rebuild are
your node-OS process.

The chart pinned in [12.02][c12-02] is GPU Operator v26.7.2, which sets the
driver to 595.91.07, the toolkit to v1.20.1, `cdi.enabled` to true and
`driver.usePrecompiled` to false ([values file][values]). Operator v26.7.3
(2026-11-17) ships toolkit v1.20.2, and the newest toolkit is v1.20.3
(2026-12-14). CDI specs generated by toolkit v1.20.2 stop Pods with
`hostUsers: false` from starting. Toolkit v1.20.3 fixes it, and a spec you
generated by hand with v1.20.2 must be regenerated after the upgrade ([CDI
support][cdi], [v1.20.3 release notes][rel-1203]). Read the values file of the
release you install, because the defaults change. Upgrades are gated on the
matrix below and roll out in canary waves ([12.12][c12-12]).

## CUDA compatibility and the version matrix

A CUDA application needs a driver that is new enough for its CUDA version.
NVIDIA's minor-version compatibility rules set the driver range for each
major version on Linux:

| CUDA major | Driver range |
|---|---|
| 13.x | 580 or newer |
| 12.x | 525 or newer, and below 580 |
| 11.x | 450 or newer, and below 525 |

Applications that compile device code to PTX do not work on older drivers
([minor-version page][mcompat]). The forward compatibility package,
`cuda-compat-<major>-<minor>`, applies to NVIDIA Data Center GPUs, select NGC
Server Ready RTX SKUs and Jetson boards, and a workload that uses it sets
`LD_LIBRARY_PATH` itself ([forward compatibility][fwd]).

The image says what the driver must provide in its `NVIDIA_REQUIRE_*`
variables, with the grammar in the diagram above. Step 2 reads the configs of
three `nvidia/cuda` images with `crane` v0.22.1, by index digest, without
pulling a layer. Each sets `NVIDIA_VISIBLE_DEVICES=all`, has no `User`, and
carries a long `NVIDIA_REQUIRE_CUDA` list: 31 clauses for 12.4.1, and 61 for
12.9.1 and 13.5.1. The first clause, such as `cuda>=12.9`, is the native one:
the driver supports that CUDA release itself. The clauses after it are brand
and driver-branch alternatives for older branches. The lab's matrix script
labels a pass through the first clause `native`, a pass through a later one
`branch`, and a pair that fails `BLOCKED`. Step 3 runs it over a made-up
inventory, with driver and CUDA pairs from Table 4 of the CUDA
[release notes][cuda-rn], and finds three things. `gpu-a`, on driver 535,
passes the 13.5.1 image only through a branch clause. `gpu-b` (550) and
`gpu-c` (570) are BLOCKED for 13.5.1. The GeForce node `dev-e` is BLOCKED for
both 12.9.1 and 13.5.1. Run the script on the inventory you hold, not on this
one.

The check has a limit. A constraint cannot tell whether an image carries the
compatibility libraries or the real GPU brand, and the lab saw only configs,
so look at the image's layers before you trust a `branch` pass. The script has
seven unit tests, and step 5 breaks a copy of it on purpose by ANDing the
clauses, which two tests catch. The upgrade gate runs the script on the
inventory the upgrade would produce, and a wave stops on exit code 1.

## The toolkit is an escape path

The container toolkit takes part in starting every GPU container. Some of its
hooks run as privileged host processes while a container starts, so a bug in
one of them is a bug on the node, not only in the container that set it off.
The CVEs below all sit in that path.

NVIDIA publishes its security bulletins in the [product-security
repository][nv-repo] on GitHub, and the ranges below are the ones in
[a_id 5582][nv-5582], [a_id 5659][nv-5659] and [a_id 5850][nv-5850]. The lab
did not run any exploit, and the CVE list is a selection. Read the current
bulletins before you act on any number.

| CVE | Affected | Fixed | CDI mode | Source |
|---|---|---|---|---|
| CVE-2024-0132, TOCTOU race (CWE-367) | Toolkit 1.16.1 and earlier; operator 24.6.1 and earlier | Toolkit 1.16.2; operator 24.6.2 | Not affected | [Bulletin 5582][nv-5582], [NVD][nvd-0132], [operator page][op-sec] |
| CVE-2025-23359, bypass of the CVE-2024-0132 fix | Toolkit 1.17.3 and earlier; operator 24.9.1 and earlier | Toolkit 1.17.4; operator 24.9.2 | Not affected | [CNA][cna-23359], [operator page][op-sec] |
| CVE-2025-23266, NVIDIAScape (CWE-426) | Toolkit 1.17.7 and earlier; operator 25.3.1 and earlier; device plugin 0.17.2 and earlier; MIG Manager 0.12.1 and earlier | Toolkit 1.17.8; operator 25.3.2; device plugin 0.17.3; MIG Manager 0.12.2 | Toolkit: only before 1.17.5. Operator: only before 25.3.1. Device plugin: only with `device-list-strategy` of `cdi-annotations` or `cdi-cri`. MIG Manager: only with CDI | [Bulletin 5659][nv-5659], [Wiz][wiz] |
| CVE-2025-23267, `update-ldcache` hook link following (CWE-59) | The same products and versions as CVE-2025-23266 | The same fixed versions | The same limits | [Bulletin 5659][nv-5659] |
| CVE-2026-24260, TOCTOU race (CWE-367) | Toolkit 1.19.0 and earlier; operator 26.3.1 and earlier | Toolkit 1.19.1; operator 26.3.2 | The bulletin lists no CDI exemption | [Bulletin 5850][nv-5850], [NVD][nvd-24260] |

The bulletin for CVE-2024-0132 says it "does not impact use cases where CDI is
used", and the CNA record for CVE-2025-23359 says the same. Bulletin 5659
limits CVE-2025-23266 and CVE-2025-23267 in CDI mode to toolkits before
1.17.5 and operators before 25.3.1. Bulletin 5850 gives CVE-2026-24260 no CDI
exemption, so treat every mode as affected. Its CVSS 3.1 score is 8.5, and the
impact is code execution, privilege escalation and data tampering. Toolkit
1.17.8 is therefore not the end of the list: a node on 1.17.8 through 1.19.0
has the 2025 fixes and is still exposed to CVE-2026-24260.

Bulletin 5659 adds a note on the runtime. CVE-2025-23266 does not affect
systems that use `crun` as the low-level runtime, and on those systems toolkit
1.17.7 is enough for CVE-2025-23267. On any other runtime, 1.17.8 is the
version that closes both.

The mechanism is in the `enable-cuda-compat` hook. A createContainer hook
inherits the image's environment, so an image can set `LD_PRELOAD` to a
library inside itself, and that library loads into `nvidia-ctk`, a privileged
host process ([Wiz][wiz]).

Two switches turn the hook off. For the legacy runtime, set
`features.disable-cuda-compat-lib-hook = true` in
`/etc/nvidia-container-toolkit/config.toml`. For the GPU Operator, add
`disable-cuda-compat-lib-hook` to `NVIDIA_CONTAINER_TOOLKIT_OPT_IN_FEATURES`
through Helm. Toolkit v1.17.5 brought CUDA forward compatibility back as the
dedicated `enable-cuda-compat` hook, and the flag turns that hook off
([v1.17.5 release notes][rel-1175]).

The switch closes CVE-2025-23266 only. It does not touch the `update-ldcache`
hook of CVE-2025-23267, so only the upgrade to 1.17.8 closes both.

The workaround has a cost. Disabling the hook also removes the toolkit's CUDA
forward-compatibility support, so a matrix result that passes only through a
`branch` clause on a forward-compatibility image stops being true on that node
until the toolkit is upgraded. And since 1.17.4 the toolkit does not mount the
image's own `/usr/local/cuda/compat` by default (the fix for CVE-2025-23359,
per its [CNA record][cna-23359]). The opt-in is
`allow-cuda-compat-libs-from-container`, and the record warns that it removes
the protection. After you change either setting, check by running a container
that needs the compat libraries, and do not rely on reading the config.

Step 4 checks the lab's inventory against the five CVEs. `gpu-a`, on 1.16.1
in legacy mode, is exposed to all five. `gpu-b`, in CDI mode on 1.17.4, and
`gpu-c`, on 1.17.7, are exposed to the last three. `gpu-d`, in CDI mode on
1.18.2, is exposed to CVE-2026-24260 only, and a gate that stopped at 1.17.8
would pass it. `dev-e`, on 1.20.1, has no listed CVE that applies.

CDI, the Container Device Interface, is the toolkit's device specification
mode. Since v1.18.0 the `nvidia-cdi-refresh` service regenerates the spec when
the toolkit or the driver is installed or upgraded, and at reboot, but not
after a driver removal or a MIG reconfiguration: restart it with `systemctl
restart nvidia-cdi-refresh.service` then. Generated specs set
`NVIDIA_VISIBLE_DEVICES` to `void`. When
`accept-nvidia-visible-devices-as-volume-mounts` is true, which is not the
default, `void` stops the runtime adding devices through volume-mount
requests ([CDI support][cdi]). Whether an image's `all` reaches a Pod that
asked for no GPU depends on which runtime handles the Pod, and the lab cannot
show it. Step 16 counts the `nvidia` entries in `/dev`
from inside a Pod that asked for no GPU. The count is 0, but kind has no GPU,
so it proves nothing here.

Where the node image already carries the container runtime, set
`toolkit.enabled=false`, as `driver.enabled=false` is set for a pre-installed
driver. The operator's namespace runs privileged, with `hostPID` and
`hostIPC`, so only cluster administrators should reach it
([security page][gpu-sec]). [Pod security and container escape][c05-02]
covers the `restricted` level that every other namespace keeps.

## Acceptance: an unvalidated node takes no production work

A GPU node that has joined the cluster is not ready for work until a
validation run has passed on it. Until then it carries a taint, key
`gpu.example.com/unvalidated`, value `true`, effect `NoSchedule`. The lab sets
it at join time through `nodeRegistration.taints` in the kubeadm
`JoinConfiguration` (step 7), and on a cloud the node group's taints do the
same job. `NoSchedule` keeps new Pods without a matching toleration off the
node and does not evict a Pod already running on it
([taints and tolerations][taints]).

The device plugin's DaemonSet tolerates the taint, because the plugin has to
run before the node can be checked. None of the lab's own workloads tolerates
it except that DaemonSet and the validation Pods that Kueue admits. The
cluster's CNI and kube-proxy DaemonSets tolerate every taint, which is why
the tainted worker is Ready. On a real fleet, give the CNI, the log agent,
node-exporter and the DCGM exporter a toleration for
`gpu.example.com/unvalidated` too, or burn-in runs blind. Step 10 is a
deliberate check that a plain Pod with no toleration stays Pending.

### What the gate runs

The gate has two parts. The first is a device check: the node's allocatable
`nvidia.com/gpu` must equal its label `gpu.example.com/expected-gpus`. In the
lab this confirms what the stand-in advertises, not a real GPU. The second is
four ranks of an all-reduce with gloo, in two Pods of two processes each
(step 13). Four ranks is a choice. nccl-tests reports `algbw`, the buffer
size divided by the time, and derives `busbw = algbw x 2(n-1)/n` for an
all-reduce, where `n` is the number of ranks ([nccl-tests notes][nccl]). At
two ranks the factor is 1 and the second number adds nothing. At four it is
1.5.

The gate reads `busbw` at 64 MiB, the tensor size [12.12][c12-12] used (its
peak RSS was about 300 MiB per rank). Step 14 runs with no threshold and
records this node's number, 1.692 GB/s, as a stand-in for the fleet baseline
of its node class. The pass threshold is half of it, 0.846 GB/s, and the
deliberately failing one is four times it, 6.768 GB/s. The lab picks these
fractions. Nothing upstream sets them, and a fleet picks its own from measured
baselines. The gloo number says nothing about a GPU fabric: the check proves
only that the ranks start, that the all-reduce sums correctly and that the bus
bandwidth clears the threshold.

### The controller stand-in

The gate's last action is the acceptance script, `accept-node.sh`. It stands
in for a controller: a Node Health Check rule, a Cluster API remediation,
[NVSentinel](https://github.com/NVIDIA/NVSentinel) (see
[12.12](12-gpu-fleet-operations.md); not run here) or the controller of
[11.19](../11-advanced-production-patterns/19-a-node-repair-controller.md). It
reads the Job's result, and it never parses a number from the logs. The gate
line it prints is for a person.

```bash
#!/usr/bin/env bash
# STAND-IN for the acceptance controller: one pass for one node.
#   accept-node.sh NODE JOB
NODE=$1 JOB=$2; NS=p12-20-val
K="kubectl --as=system:serviceaccount:$NS:acceptance"
want=$($K get node "$NODE" \
  -o jsonpath='{.metadata.labels.gpu\.example\.com/expected-gpus}')
have=$($K get node "$NODE" \
  -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')
# ... wait up to ten minutes for the Job to end, then read its gate line
reason=""
[ "$have" = "$want" ] || reason="device check: the node advertises $have GPUs, the inventory says $want"
case "$st" in *Complete*) ;;
  *) reason="${reason:+$reason; }${gate:-no gate line: the Job ended $st}" ;;
esac
if [ -z "$reason" ]; then      # pass: lift the taint, record the date
  $K taint node "$NODE" "gpu.example.com/unvalidated-"
  $K label node "$NODE" "gpu.example.com/validated-on=$(date -u +%F)" --overwrite
  echo "$NODE: validated ($gate)"
else                           # fail: cordon, and record an Event as the ticket
  $K cordon "$NODE"
  # ... create an Event, reason AcceptanceFailed, in the default namespace,
  #     naming the Node, its UID and the reason
  echo "$NODE: cordoned ($reason)"
fi
```

The listing breaks long lines with backslashes and elides two blocks, and the
rest is the script's. The node passes only if the device check agrees and the
Job completed. Anything else cordons the node and creates an Event with the
reason `AcceptanceFailed` in the `default` namespace, where a Node's Events
live. The Event is the ticket: someone reads it, decides what to repair, and
clears the node.

The script runs as its own ServiceAccount, `acceptance`, through `--as`. It
can get, list and patch nodes and create events, and read Jobs, Pods and Pod
logs in the validation namespace (step 12). It cannot delete a node or create
Pods. RBAC cannot narrow `patch` on nodes to the taints field, as
[12.12][c12-12] notes, so the identity can still change any node field. That
is why it is dedicated, and bound to no workload. The stand-in does not check
that the Job's Pods ran on `NODE` (`spec.nodeName`). A production controller
must, because a pass on another node validates nothing.
[11.19](../11-advanced-production-patterns/19-a-node-repair-controller.md)
builds a controller that keeps state and starts the Job itself. A repaired node
goes back to unvalidated (step 22), and the stand-in reads only the Job's result
in all three cases.

### Admitted through Kueue

The validation Job uses its own ClusterQueue, `p12-20-validation`, with a
quota of 2 GPUs. Its ResourceFlavor carries the toleration in
`spec.tolerations`, and Kueue adds it to the Pod templates of the workloads it
admits, so only Pods admitted through this queue can land on the node
([ResourceFlavor concepts][kueue-flavor]). Step 14 shows it.

A separate validation quota never starves production through the quota. The
price is that it cannot borrow from production when production is idle, and a
Job can wait for its two slots. That holds only if the Job is also pinned to
the node under test: with the toleration and no selector it can land on a
production node and use a GPU that production's quota counts and the
validation quota does not. Putting validation inside production's quota
removes the borrowing cost, but a validation run can then take GPUs that
production needs. Fair sharing between queues is [12.16][c12-16].

### The real suite, cited

A production node needs more than this gate. NVIDIA's `dcgmi diag` runs in
four levels, each adding tests to the one before: level 1 `software`, level 2
`pcie` and memory tests, level 3 `diagnostic`, `targeted_stress`,
`targeted_power`, `nvbandwidth` and `nccl_tests`, level 4 `memtest` and
`pulse` ([DCGM diagnostics][dcgm]). Exit code 226 means the run succeeded and
reported an error, so treat it as a failed diagnostic and not as a crash.
nccl-tests' `all_reduce_perf` reports `algbw` and `busbw` as this gate does,
and `busbw` can be compared with the hardware peak "independently of the
number of ranks used". nvbandwidth times memcpy patterns between host and
device ([README][nvbw]). A thermal soak belongs in a full run too, but this
guide cites no tool for it. The lab runs none of these, so a node that passes
this gate has not passed the suite.

## Sharing, configured and accounted

A GPU node can offer more than one Pod a share of a card. The comparison of
sharing modes is in [12.02][c12-02], and DRA's partitions are in
[12.11][c12-11]. Three parts have to agree: the device plugin decides what
the node advertises, Kueue decides who may take which name, and the
accounting reads the Pods that hold each name. The lab stands in for a node
with three A100-40GB cards. Its advertisements are faked, so no card is
really split.

### The names a node advertises

The device plugin reads a config. The sharing block at version `v1` takes
these fields ([README][dp]):

- `renameByDefault`: when `true`, a shared resource is advertised as
  `<resource-name>.shared`. When `false`, it keeps its own name, so a Pod that
  requests one `nvidia.com/gpu` can be given a replica.
- `failRequestsGreaterThanOne`: when `true`, a request for more than one of a
  shared resource fails. The README recommends `true`; the default is
  `false`.
- `resources`: a list of `name` and `replicas`. Ten replicas on eight GPUs
  advertise 80 `nvidia.com/gpu`.

Time-slicing does not isolate the workloads that share a card:

> nothing special is done to isolate workloads that are granted replicas from
> the same underlying GPU... if one workload crashes, they all do

MPS is experimental from v0.15.0, unsupported on a device with MIG enabled,
and mutually exclusive with time-slicing. MIG has a strategy with three
values, `none` (the default), `single` and `mixed`. Under `single`, every MIG
device is advertised as `nvidia.com/gpu`, and every GPU on the node must use
the same profile. Under `mixed`, each is advertised under its profile name,
`nvidia.com/mig-<n>g.<m>gb` ([GPU Operator MIG][op-mig]). An A100-40GB holds
at most seven 1g.5gb or two 3g.20gb instances ([profile list][mig-profiles]).

The lab node uses the mixed strategy on three cards. Card 0 is whole and
time-sliced into four replicas, card 1 is seven 1g.5gb instances, and card 2
is two 3g.20gb instances. The lab writes the MIG names into the node's status
with a patch to capacity and allocatable ([extended resources on a
node][extended-node]). Step 17 prints the config, which is the plugin's real
schema, and the quick reference shows the production form. It time-slices
`nvidia.com/gpu` into four replicas with `renameByDefault: false` and
`failRequestsGreaterThanOne: true`.

The fake plugin reads no such file. The lab starts it with a count, and it
enforces neither setting. In particular it does not enforce
`failRequestsGreaterThanOne`: with the real plugin this config would reject a
container that asks for two shared GPUs, such as the lab's `a-sliced` Job in
step 19. Use one replica per container.

### Quotas over the names

A quota is written over the names the node advertises, so each quota must
match a name that exists. Two ResourceFlavors carry the node labels that a Pod
needs. `p12-20-timesliced` matches the node label `gpu.example.com/sharing`
set to `time-slicing`, and `p12-20-mig-mixed` matches
`gpu.example.com/mig-strategy` set to `mixed`. A flavor's `nodeLabels` become
the `nodeSelector` of every Pod admitted with that flavor.

A flavor can sit in only one resource group, and every flavor in a group must
cover the group's resources ([Kueue ClusterQueue][kueue-cq]). The
time-sliced names and the MIG names need different flavors (different
`nodeLabels`), so they go in separate groups. The two MIG names share one
flavor, so team b puts them in one group. Each tenant gets one ClusterQueue
and one LocalQueue named `shared` in its namespace. Team a's queue covers
`nvidia.com/gpu` and `nvidia.com/mig-1g.5gb`. Team b's covers those two and
`nvidia.com/mig-3g.20gb`. Fair sharing and preemption across these queues
are in [12.16][c12-16].

Step 20 shows who was admitted. The quotas count names, so a Job that asks
for a name its queue does not cover is not admitted. `a-extra` waits: there is
not enough unused quota for `nvidia.com/gpu` in the time-sliced flavor, and it
needs one more. `a-mig3` is not admitted: team a's queue does not cover
`nvidia.com/mig-3g.20gb`, so the message says the resource is unavailable in
the ClusterQueue. The Kueue page does not say what happens to a workload that
asks for an uncovered resource, so that message is observed, not documented
behaviour.

### Sizing a partition, and charging for it

A partition is sized from the model. The lab uses Qwen2.5-7B-Instruct, with
7,615,616,512 parameters, 28 layers, 4 KV heads and a head dim of 128, so the
KV cache costs 57,344 bytes per token ([12.13][c12-13]). Step 6 counts 8,192
tokens, adds a 10 percent margin and picks the smallest profile: FP8 weights
need 8.28 GiB and fit 1g.10gb, and BF16 weights need 16.08 GiB and fit
3g.20gb. The size in a profile name is nominal, so read the usable memory
with `nvidia-smi` on the real card.

Step 21 prices the running Pods at a placeholder of 1.00 USD per card-hour,
which is not NVIDIA's price. A replica counts as a quarter of a card and a
MIG instance as its slices over seven. It reads team a at 1.071 USD/h, team b
at 1.536 USD/h and the platform at 0.393 USD/h, out of 3.000 USD/h. The
platform line holds what no tenant uses: the idle replicas and slices, and the
1/7 of a card that two 3g.20gb instances leave unusable. This is a snapshot.
To charge for time, integrate it over the hours it covers, as [12.08][c12-08]
shows.

### Changing a layout

A layout change needs a free GPU. The lab cordons the node, drains it,
changes the advertised names and uncordons it (step 18). A changed layout is
a changed node, so it goes back through validation, which step 22 runs. The
real MIG manager has its own rules ([GPU Operator MIG][op-mig]):

- It stops the operator's own GPU operands first (the device plugin, GPU
  feature discovery and the DCGM exporter) and requires that no user
  workloads run on the GPUs it configures. It does not drain tenant
  workloads, so you cordon and drain first, as the lab does.
- On Ampere, enabling MIG mode resets the GPU, and the change waits while a
  client uses it. Hopper and later need no reset
  ([getting started with MIG][mig-start]).
- MIG devices do not persist across reboots, so the layout is applied again.
  MIG mode persists on Ampere and not on Hopper and later. The CDI spec does
  not follow a MIG change either, so refresh it by hand ([CDI][cdi]).
- It applies layouts with mig-parted, latest at the time of checking v0.15.2
  ([releases][migparted]).

## Hands-on: a GPU node on a laptop

**Run it with its script.** The blocks below show what
[labs/12-20.sh](../examples/security-lab/labs/12-20.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-20.sh`.

Part A reads the images, the driver matrix and the toolkit versions as data,
with no cluster. Part B builds a two-node kind cluster in which the worker
joins tainted as unvalidated, shows that only the validation queue can reach
it, and runs the gate. Part C shares the node. Part D sends a repaired node
back through the gate. No step touches a GPU.

The script is [labs/12-20.sh][lab-script] and its recording is
[evidence/12-20.txt][lab-evidence]. Every output block below is checked
against the recording, and a line that reads `# ...` marks lines left out. A
recorded exception applies, as in 06.06 and [12.16][c12-16]: the kind cluster
config, the namespaces, the fake plugin's DaemonSet, the torch image, the
sweep source, the rank script, the Service and NetworkPolicy of step 13 and
the tenant Jobs of step 19 stay in the script, and the chapter says where.
Every other manifest the lab applies is shown here, and a `# ...` comment in
a block names what it leaves out.

The commands use the script's variables. `W` is the worker node,
`p12-20-node-worker`. `NSV` is the validation namespace, `p12-20-val`, and
`NSA` and `NSB` are `p12-20-team-a` and `p12-20-team-b`.

### Lab header

**Lab tier:** A (kind). Part A needs no cluster. **Recording:** a runner
recording, not the lab host: [run 49870111372][run-url], the fifth full run.

- The recording header reads "0 nodes" because the script builds its own
  cluster.
- kind v0.33.0, kubectl v1.37.2, helm v3.22.1 and crane v0.22.1, each checked
  against the project's published SHA-256 (step 1). Node image
  `kindest/node:v1.37.0` and Kueue v0.21.1 (chart and manager image) are
  pinned by digest in the script, as are `python:3.12-slim`, `busybox:1.36`
  and the three `nvidia/cuda` images of step 2.
- Torch 2.15.0+cpu with gloo, from the hash-pinned requirements of
  [12.12][c12-12], and the fake device plugin of [12.11][c12-11]. Cost:
  nothing. No cloud account is used, and the script refuses a remote Docker
  engine.
- Isolation: every namespace is `p12-20-*`, except one Event the controller
  writes into `default`, where a Node's Events live. The plugin namespace,
  `p12-20-plugin`, is `privileged`, because the fake plugin runs as root and
  mounts the kubelet's device-plugins directory. It has a registry entry in
  `security/namespace-exceptions.yaml` that expires 2027-11-30. The Kueue
  namespace has no default-deny NetworkPolicy, as in [12.16][c12-16], because
  the controller needs the API server and the webhooks. The script deletes the
  cluster and both images when it exits.
- One lab-only setting: etcd runs with `unsafe-no-fsync`, because the cluster
  is disposable. A crash can lose the latest writes. Never copy that setting
  to a cluster that keeps state.
- Memory, measured at step 23: the node containers peaked at 1,305.4 MiB
  together, about 1.3 GiB. The lab ran on a 16 GiB runner, never on a 7 GiB
  laptop with about 4.4 GiB free, and Docker and the image build were not
  measured.

What did not work on the way: run 1 stopped because the default-deny policy in
the Kueue namespace blocked its calls to the API server (`dial tcp
10.96.0.1:443: i/o timeout`), so that namespace now has none. Run 2 failed
`kubectl drain` on two terminating bare Pods and printed the Job's first
condition, `Suspended`, where the failure was meant, so the script now deletes
the Pods with `--now` and reads the condition whose status is `True`. Run 3
passed every check. This recording is a fifth run, after the second review
added two CVEs to the toolkit check.

### Part A: images, drivers and toolkit versions, read as data

Part A pulls no image layer and needs no cluster.

#### Step 1: the tools, checked against a SHA-256

The script checks each tool against its pinned SHA-256 and against the
checksum the project publishes, and prints one line per tool:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
crane v0.22.1: sha256 0ab7a1d6932a213a... matches the pin and the published file
kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin
```

#### Step 2: crane reads three image configs, by digest

`crane config` reads an image's config through its index digest, so no layer
is downloaded. `show.py` prints the fields that matter for a GPU node:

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

All three images set `NVIDIA_VISIBLE_DEVICES=all`, the base-image default,
which asks for every GPU on the node ([specialized Docker features][tk-env]).
None sets a `User`, so each runs as root unless the Pod says otherwise.

#### Step 3: the version matrix and its tests

The matrix script takes the image configs and an inventory of nodes. The
inventory is made up, with driver and CUDA pairs that follow Table 4 of the
[CUDA release notes][cuda-rn]. One function does the work: it walks the
clauses of `NVIDIA_REQUIRE_CUDA` in order, `all()` over the comma-separated
terms of a clause is the AND, and the loop over clauses is the OR. It returns
`native` for the first clause, `branch` for a later one and `BLOCKED` when
none holds. A `term` that it cannot read raises an error, because a silent
pass on an unknown constraint would be the wrong failure. The seven tests cover
the grammar, the native clause coming first, numeric version comparison, the
unreadable term and the CVE rules.

```bash
python3 -m unittest -v test_matrix 2>&1 | tail -n 12
```

<!-- gate: output -->
```text
test_branch_clause_is_an_or (test_matrix.T.test_branch_clause_is_an_or) ... ok
# ...
Ran 7 tests in 0.000s

OK
```

Run the matrix over the inventory:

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

The script exits 1 because a pair is blocked, and its own checks confirm the
two rules the table shows:

<!-- gate: output -->
```text
check: gpu-a (branch 535) passes the 13.5.1 image through a branch clause and gpu-b (branch 550) is blocked: ok
check: the GeForce node is blocked for the 12.9.1 and 13.5.1 images: ok
```

#### Step 4: toolkit versions against the five CVEs

The second mode reads the toolkit version and mode of each node and compares
them with the five CVEs, using the ranges from [the toolkit
section](#the-toolkit-is-an-escape-path). The rule for CVE-2025-23266, for
example, is `v <= 1.17.7 and (mode != "cdi" or v < 1.17.5)`, and the rule for
CVE-2026-24260 is `v <= 1.19.0` in any mode.

```bash
python3 matrix.py toolkit inventory.csv; echo "exit=$?"
```

<!-- gate: output -->
```text
gpu-a    toolkit 1.16.1  legacy EXPOSED CVE-2024-0132 CVE-2025-23359 CVE-2025-23266 CVE-2025-23267 CVE-2026-24260
gpu-b    toolkit 1.17.4  cdi    EXPOSED CVE-2025-23266 CVE-2025-23267 CVE-2026-24260
gpu-c    toolkit 1.17.7  legacy EXPOSED CVE-2025-23266 CVE-2025-23267 CVE-2026-24260
gpu-d    toolkit 1.18.2  cdi    EXPOSED CVE-2026-24260
dev-e    toolkit 1.20.1  cdi    no listed CVE applies
exit=1
```

#### Step 5 (deliberate): a matrix that ANDs the clauses fails its tests

The `mutant/` copy of the matrix script joins the clauses with AND where the
grammar says OR. One `sed` builds it:

```bash
sed 's/if all(term(t, node) for t in clause.split(","))/if all(term(t, node) for t in req.replace(" ", ",").split(","))/' matrix.py > mutant/matrix.py
cp test_matrix.py mutant/
(cd mutant && python3 -m unittest test_matrix 2>&1 | grep -E '^(FAIL|Ran|FAILED|OK)')
```

<!-- gate: output -->
```text
FAIL: test_branch_clause_is_an_or (test_matrix.T.test_branch_clause_is_an_or)
FAIL: test_native_first_clause (test_matrix.T.test_native_first_clause)
Ran 7 tests in 0.001s
FAILED (failures=2)
```

#### Step 6: the smallest MIG profile that holds a model

`fit.py` does the memory sum of [12.13][c12-13] for a 7.6B parameter model
and picks the smallest MIG profile that fits, with a 10% margin. It runs with
one byte per parameter and with two, and prints only the first line of the
second run:

```bash
python3 fit.py --params 7615616512 --bytes-per-param 1 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192
python3 fit.py --params 7615616512 --bytes-per-param 2 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192 | head -n 1
```

<!-- gate: output -->
```text
needs 8.28 GiB with a 10% margin -> smallest profile: 1g.10gb
  1g.5gb    5 GB too small
  1g.10gb  10 GB fits
# ...
needs 16.08 GiB with a 10% margin -> smallest profile: 3g.20gb
```

The profiles are the A100-SXM4-40GB ones in the [MIG user guide][mig-profiles].

### Part B: a node that joins unvalidated

Part B builds one control plane and one worker, which joins with the taint
`gpu.example.com/unvalidated=true:NoSchedule`. Steps 7 to 9 are script-only
and follow [12.11][c12-11] and [12.12][c12-12].

#### Step 7: build the images and create the cluster (script-only)

The script builds the fake device plugin and the torch image, then creates
the kind cluster:

<!-- gate: output -->
```text
built p12-20/fakegpu:lab
torch 2.15.0+cpu gloo True
```

The rest of the kind config follows [00.07][c00-07]. The worker's entry is the
fragment that matters: the kubeadm join configuration puts the taint on the
node at registration, before any Pod can land on it.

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

The worker is then labeled `gpu.example.com/expected-gpus=3`:

```bash
kubectl get nodes
kubectl get node "$W" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}'
kubectl get node "$W" --show-labels | tr ',' '\n' | grep expected-gpus
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE   VERSION
p12-20-node-control-plane   Ready    control-plane   37s   v1.37.0
p12-20-node-worker          Ready    <none>          23s   v1.37.0
gpu.example.com/unvalidated=true:NoSchedule
gpu.example.com/expected-gpus=3
```

#### Step 8: five namespaces (script-only)

The script applies `namespaces.yaml`. The validation, team and Kueue
namespaces enforce `restricted`. The validation and team namespaces each get a
ServiceAccount named `lab` with no token mounted and a default-deny
NetworkPolicy. The plugin namespace is the exception:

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

The fake device plugin runs as a DaemonSet on the worker, and it tolerates the
unvalidated taint because it has to run before the node can be checked. The
apply warns that the Pod fails `restricted`, because it runs as root and
mounts a host directory, which is why its namespace is a registered
exception.

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "device-plugins" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
daemonset.apps/fake-gpu created
```

The worker advertises the three GPUs as an extended resource, which must be
an integer amount ([extended resources on a node][extended-node]):

```bash
kubectl get node "$W" -o jsonpath='capacity {.status.capacity.nvidia\.com/gpu}, allocatable {.status.allocatable.nvidia\.com/gpu}{"\n"}'
```

<!-- gate: output -->
```text
capacity 3, allocatable 3
```

#### Step 10 (deliberate): a Pod with no toleration stays Pending

The script creates a plain Pod in `p12-20-team-a` with no toleration. It asks
for one `nvidia.com/gpu` and carries the baseline of [01.01][c01-01]:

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

The Pod stays Pending, and the scheduler's event says why. The taint has
effect `NoSchedule`.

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

#### Step 11: Kueue, and a flavor that carries the toleration

The script installs Kueue with Helm into `p12-20-kueue`, a namespace that
enforces `restricted`. The chart values carry this chapter's two changes. The
controller runs on the control plane, because the worker is tainted. And the
queues meter only GPUs, so cpu and memory stay out of the quota:

```yaml
controllerManager:
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
managerConfig:
  controllerManagerConfigYaml: |-
    # ... the rest of the Configuration is the chart's, with the manager image pinned by digest
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
```

The install is `helm upgrade --install kueue kueue-0.21.1.tgz -n p12-20-kueue
--wait --timeout 5m -f values.yaml`, with the chart file checked against its
pinned SHA-256 first. The script then waits until the Kueue webhooks answer a
server-side dry run:

<!-- gate: output -->
```text
NAME: kueue
NAMESPACE: p12-20-kueue
STATUS: deployed
REVISION: 1
the Kueue webhooks answer
```

The validation queue is three objects: a ResourceFlavor with the toleration,
a ClusterQueue that covers it with a quota of 2 GPUs for the validation
namespace, and a LocalQueue. The flavor has no `nodeLabels`, so nothing pins
the Job to the node under test. The lab has one GPU node, and a fleet needs
the selector described under the mental model.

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

The [ResourceFlavor docs][kueue-flavor] say Kueue does not add tolerations for
the flavor's taints, so the toleration is written on the flavor itself, as
here. The quota fields are in the [ClusterQueue docs][kueue-cq].

#### Step 12: the acceptance identity

The `accept-node.sh` script gets a ServiceAccount named `acceptance`, with no
token mounted because the script uses it through `--as`, a ClusterRole for
nodes and events, and a Role that reads Jobs, Pods and Pod logs, with a
ClusterRoleBinding and a RoleBinding to bind each of them:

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

The identity can patch the node, which lifts the taint, sets the label and
cordons. It cannot delete the node or create Pods.

### Part B, continued: the gate

#### Step 13: the validation Job, its Service and its policy

A headless Service gives the Pods stable DNS names, and the `allow-ranks`
NetworkPolicy lets the ranks reach each other, DNS in `kube-system` and
nothing else. The ranks rendezvous on port 29500, and the Service publishes
addresses before the Pods are Ready, so rank 0's name resolves while the other
rank starts. Both objects stay in the script, as `val-net.yaml`.

```bash
kubectl apply -f val-net.yaml
```

<!-- gate: output -->
```text
service/val created
networkpolicy.networking.k8s.io/allow-ranks created
```

The Job carries the baseline in full. This is the first run, `val-baseline`,
with no threshold (`MIN_BUSBW` is `"0"`). The gated and failing runs use the
same Job, and only the name, `MASTER_ADDR` and `MIN_BUSBW` change.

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

The Job is `suspend: true` with the Kueue queue label, so Kueue admits it
through the `validation` queue and unsuspends it. The Indexed mode and
`subdomain: val` put Pod 0 at `val-baseline-0.val`, which every rank reads
from `MASTER_ADDR`. `WORLD_SIZE` is 4, because `rank.sh` starts two ranks in
each of the two Pods. Each Pod asks for one `nvidia.com/gpu`, which the quota
of 2 allows for both, and has no toleration of its own, since the flavor adds
it. The image comes from step 7, so its pull policy is `Never`. The sweep
source stays in the script. It multiplies each `algbw` by the factor
`2 * (world - 1) / world`, checks that seven all-reduces of ones sum to
`world ** 7`, and exits 1 on rank 0 if the sum is wrong or the 64 MiB `busbw`
is below `MIN_BUSBW`.

#### Step 14: a baseline run with no threshold

The sweep runs 1, 4, 16 and 64 MiB, and the gate reads the 64 MiB row. This
run has no threshold, so it records what the node can do. The first two
commands show the Kueue path.

```bash
kubectl -n "$NSV" get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:.status.admission.clusterQueue
kubectl -n "$NSV" get pods -l app=val -o jsonpath='{range .items[*]}{.spec.nodeName}{" tolerates "}{.spec.tolerations[?(@.key=="gpu.example.com/unvalidated")].key}{"\n"}{end}'
kubectl -n "$NSV" logs -l job-name=val-baseline --tail=-1 --prefix=false | grep -E '^(size|gate)'
```

<!-- gate: output -->
```text
NAME                     QUEUE        ADMITTED
job-val-baseline-df3fe   validation   p12-20-validation
p12-20-node-worker tolerates gpu.example.com/unvalidated
p12-20-node-worker tolerates gpu.example.com/unvalidated
# ...
size  64 MiB  time     59.5 ms  algbw  1.128 GB/s  busbw  1.692 GB/s
gate: ranks=4 sum_ok=True busbw_64MiB=1.692 GB/s min=0.000 GB/s -> pass
```

At 64 MiB, algbw is 1.128 GB/s, and 1.128 times 1.5 is 1.692, the busbw
column. The script then derives the two thresholds from the baseline:

<!-- gate: output -->
```text
baseline busbw 1.692 GB/s; the pass threshold is half of it (0.846) and the failing threshold is four times it (6.768)
```

Step 15 sets the minimum to the pass threshold, 0.846 GB/s. Step 22 sets it
to the failing one, 6.768 GB/s.

#### Step 15: the gated run passes, and the node is untainted

The gated run is the same Job with `MIN_BUSBW` at 0.846. The controller reads
the Job's result, checks the device count, then removes the taint and adds the
`validated-on` label. The `sort` puts the gate line first.

```bash
kubectl -n "$NSV" logs -l job-name=val-gate --tail=-1 --prefix=false | grep -E '^(size|gate|rank)' | sort
bash accept-node.sh "$W" val-gate
kubectl get node "$W" -o jsonpath='taints: {.spec.taints}{"\n"}validated-on: {.metadata.labels.gpu\.example\.com/validated-on}{"\n"}'
```

<!-- gate: output -->
```text
gate: ranks=4 sum_ok=True busbw_64MiB=1.595 GB/s min=0.846 GB/s -> pass
rank 0 peak RSS 303 MiB
rank 1 peak RSS 303 MiB
rank 2 peak RSS 303 MiB
rank 3 peak RSS 303 MiB
# ...
size  64 MiB  time     63.1 ms  algbw  1.063 GB/s  busbw  1.595 GB/s
node/p12-20-node-worker untainted
node/p12-20-node-worker labeled
p12-20-node-worker: validated (gate: ranks=4 sum_ok=True busbw_64MiB=1.595 GB/s min=0.846 GB/s -> pass)
taints: 
validated-on: 2026-12-16
```

The run passed at 1.595 GB/s, and the node has no taint left. The script then
prints two checks:

<!-- gate: output -->
```text
check: the validation Job passed: ok
check: the node has no unvalidated taint left: ok
```

#### Step 16: the node takes work

The plain Pod from step 10 was held off the node until now, and it schedules
here. A second Pod, `nogpu`, carries the same baseline as `plain` with no GPU
limit and a plain sleep. The check counts the `nvidia` entries in `/dev`
inside each. The `nogpu` manifest:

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

The check:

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
FAKE_GPU_VISIBLE_DEVICES=gpu-1
0
```

Both Pods run on the node. The log of `plain` is the count of `nvidia`
entries in its `/dev`, then the variable the fake plugin sets for the device
it handed out, and the last `0` is the count in `nogpu`. Kind has no GPU, so
the zeros prove nothing here. Run the same check on a GPU node.

### Part C: sharing

#### Step 17: the sharing config and the layout

The config is the one shown earlier, and the fake plugin advertises what it
would advertise on a real node. It does not enforce
`failRequestsGreaterThanOne`, so the lab does not meet the rejection that the
real plugin would give the `a-sliced` Job of step 19.

```bash
cat cfg/time-slicing.yaml cfg/layout.txt
```

<!-- gate: output -->
```text
# ...
        replicas: 4
the node is stood in for as three A100-40GB cards, migStrategy: mixed
  GPU 0   whole, time-sliced by the config above      -> nvidia.com/gpu          1 x 4 replicas = 4
  GPU 1   MIG, seven 1g.5gb instances (documented max) -> nvidia.com/mig-1g.5gb   7
  GPU 2   MIG, two 3g.20gb instances (documented max)  -> nvidia.com/mig-3g.20gb  2
```

#### Step 18: a layout change needs a free GPU

The node must be empty before the layout changes. The script cordons and
drains it, applies the DaemonSet with `-count=4`, and uncordons it. On a real
node the MIG manager stops the operator's own GPU operands (the device plugin,
GPU feature discovery and the DCGM exporter) but does not drain tenant Pods,
so you cordon and drain first, as here.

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

The plugin now advertises four `nvidia.com/gpu`. The MIG names come from a
node status patch that the script runs between the apply and the uncordon. It
writes capacity and allocatable, labels the node with the modes the Kueue
flavors select, and moves `expected-gpus` to 4:

```bash
kubectl patch node "$W" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/capacity/nvidia.com~1mig-3g.20gb","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-3g.20gb","value":"2"}]'
kubectl label node "$W" gpu.example.com/sharing=time-slicing gpu.example.com/mig-strategy=mixed gpu.example.com/expected-gpus=4 --overwrite
```

The `~1` in each path escapes the slash. A real plugin needs no patch.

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

#### Step 19: queues and tenant Jobs

The flavors and queues are the ones described under "Quotas over the names":
`p12-20-timesliced` and `p12-20-mig-mixed` select the node labels of
step 18, the time-sliced and MIG names sit in separate resource groups, and
team b's two MIG names share one group because they share a flavor.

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

The seven tenant Jobs are `batch/v1` Jobs with the Kueue queue label
`shared`, `suspend: true` and the baseline of the `plain` Pod in step 10, with
the limit from this table. `a-sliced` asks for two time-sliced GPUs. With the
real plugin and `failRequestsGreaterThanOne: true` that request would be
rejected, and the fake plugin does not enforce the setting, so use one replica
per container on a real node. The Jobs stay in the script.

| Job | Namespace | Resource in the limit | Count |
|---|---|---|---|
| a-sliced | p12-20-team-a | `nvidia.com/gpu` | 2 |
| a-extra | p12-20-team-a | `nvidia.com/gpu` | 1 |
| a-mig1 | p12-20-team-a | `nvidia.com/mig-1g.5gb` | 4 |
| a-mig3 | p12-20-team-a | `nvidia.com/mig-3g.20gb` | 1 |
| b-sliced | p12-20-team-b | `nvidia.com/gpu` | 1 |
| b-mig1 | p12-20-team-b | `nvidia.com/mig-1g.5gb` | 3 |
| b-mig3 | p12-20-team-b | `nvidia.com/mig-3g.20gb` | 2 |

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

#### Step 20 (deliberate): who was admitted

Two Jobs stay pending on purpose. `a-extra` asks for more `nvidia.com/gpu`
than its flavor has left, and `a-mig3` asks for a MIG name that team a's
ClusterQueue does not cover. The commands list which ClusterQueue admitted
each workload, print the two messages, and list the running Pods with the
node selector their flavor added.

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

Team a's `a-sliced` took both of its time-sliced GPUs, so `a-extra` waits.
Team b's queue covers `nvidia.com/mig-3g.20gb`, so `b-mig3` is admitted, and
team a's does not, so `a-mig3` is not. The selectors are the flavors'
`nodeLabels`, which became each Pod's `nodeSelector`.

#### Step 21: fractional GPUs as a cost per tenant

The chargeback script reads the running Pods and prices each limit at a rate
stated on the command line, 1.00 USD per card per hour. A time-sliced replica
costs the card divided by the replica count, and a MIG instance costs the
card times its compute slices over seven. That is the lab's policy and not
NVIDIA's. The platform's line is the node total minus what tenants hold.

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
the one idle replica and the 1/7 of the third card that two `3g.20gb`
instances leave unusable. The three lines add up to the node's three cards at
the stated rate. The price is an input you set, not a cloud rate.

### Part D: a repaired node returns to burn-in

#### Step 22 (deliberate): a repaired node returns to burn-in and fails the gate

A repaired node goes back to unvalidated. The step re-taints the node and
removes its `validated-on` label:

```bash
kubectl taint node "$W" gpu.example.com/unvalidated=true:NoSchedule --overwrite
kubectl label node "$W" gpu.example.com/validated-on-
```

<!-- gate: output -->
```text
node/p12-20-node-worker modified
node/p12-20-node-worker unlabeled
```

This step is deliberate. The script deletes the tenant Jobs and runs the same
Job with a minimum of 6.768 GB/s, the failing threshold from step 14. It
measured 1.339 GB/s, so the gate reports `FAIL` and the Job's true conditions
are `FailureTarget` and `Failed`. `accept-node.sh` then cordons the node and
creates the Event:

```bash
kubectl -n "$NSV" logs -l job-name=val-fail --tail=-1 --prefix=false | grep -E '^gate'
kubectl -n "$NSV" get job val-fail -o jsonpath='{.status.conditions[?(@.status=="True")].type}{"\n"}'
bash accept-node.sh "$W" val-fail
kubectl get node "$W" -o jsonpath='unschedulable={.spec.unschedulable}{"\n"}'
kubectl get events --field-selector involvedObject.name="$W",reason=AcceptanceFailed -o custom-columns=TYPE:.type,REASON:.reason,MESSAGE:.message
```

<!-- gate: output -->
```text
gate: ranks=4 sum_ok=True busbw_64MiB=1.339 GB/s min=6.768 GB/s -> FAIL
FailureTarget Failed
node/p12-20-node-worker cordoned
event/acceptance-l4mqj created
p12-20-node-worker: cordoned (gate: ranks=4 sum_ok=True busbw_64MiB=1.339 GB/s min=6.768 GB/s -> FAIL)
unschedulable=true
TYPE      REASON             MESSAGE
Warning   AcceptanceFailed   gate: ranks=4 sum_ok=True busbw_64MiB=1.339 GB/s min=6.768 GB/s -> FAIL
```

The gate line carries the numbers for a person, and the Job's status carries
the decision. The script then prints three checks:

<!-- gate: output -->
```text
check: the failing run cordoned the node: ok
check: an Event records the failure: ok
check: the acceptance identity cannot delete the node: ok
```

#### Step 23: the footprint

The script samples `docker stats` of the two kind node containers every four
seconds during the baseline and gated runs (steps 14 and 15), and `peak.py`
reads the samples. The two maxima
may fall at different moments, so their sum bounds the peak of the two
together, as far as the samples saw it.

```bash
python3 peak.py mem.samples
```

<!-- gate: output -->
```text
peak p12-20-node-control-plane: 805.2 MiB
peak p12-20-node-worker: 500.2 MiB
peak of the two nodes added: 1305.4 MiB (maxima may fall at different moments)
```

The second part reads the containers now, and the host's memory pressure:

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CP" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
```

<!-- gate: output -->
```text
p12-20-node-control-plane 793.3MiB / 15.61GiB
p12-20-node-worker 221.3MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=6278
full avg10=0.00 avg60=0.00 avg300=0.00 total=6052
```

At the end the control plane held 793.3 MiB, below its sampled peak of
805.2 MiB. The sampling window stopped when step 15 ended, so that reading
comes after the sharing steps and falls outside it. The failing run of step
22 and the tenant Jobs were not sampled. The pressure averages read 0.00.

### What the lab showed

- **The gate on a threshold.** A baseline of 1.692 GB/s set the pass line at
  0.846 GB/s, a run at 1.595 GB/s passed, and a run at 1.339 GB/s against
  6.768 GB/s failed, cordoned the node and wrote an Event (steps 14, 15 and
  22). It did not show what a real GPU delivers, because the ranks ran gloo on
  CPU against a fake plugin. - **The taint, the matrix and the quotas.** A
  plain Pod stayed Pending until the untaint. The matrix blocked the right
  pairs and its tests fail on a mutant. Kueue admitted the Jobs whose names
  their queue covered and refused two. None of it showed isolation between
  replicas or a real driver. - **Cost and footprint.** The chargeback split
  3.000 USD/h at a stated price, and the node containers peaked at 1,305.4 MiB
  in the sampled window (steps 21 and 23).

## Cited, not run

Each item below needs hardware or a host the lab does not have.

- **Exploiting the toolkit CVEs.** The lab publishes no exploit. Sources: the
  [NVD entry][nvd-23266], the [CNA record][cna-0132] and the [Wiz
  write-up][wiz]. The version ranges are from NVIDIA's bulletins [a_id
  5582][nv-5582], [a_id 5659][nv-5659] and [a_id 5850][nv-5850], read in the
  [product-security repository][nv-repo]. The Wiz write-up gives the same
  operator range as bulletin 5659, through 25.3.1.
- **A Pod with no GPU request seeing no `/dev/nvidia*` on a real node,**
  and driver delivery, CUDA compatibility at run time and CDI mode on a host.
  Sources: [`NVIDIA_VISIBLE_DEVICES`][tk-env], [CDI][cdi],
  [precompiled drivers][precompiled], [outdated kernels][outdated],
  [minor-version][mcompat] and [forward][fwd] compatibility.
- **The real acceptance suite:** `dcgmi diag`, nccl-tests against line rate,
  nvbandwidth and a thermal soak ([DCGM][dcgm], [nccl-tests][nccl],
  [nvbandwidth][nvbw]).
- **Time-slicing, MPS and MIG on hardware,** including the MIG manager and
  mig-parted ([device plugin README][dp], [MIG page][op-mig],
  [MIG user guide][mig-start]). Driver canary waves are cited in
  [12.12][c12-12] and not run ([driver upgrades][gpu-upg]).
- **An admission policy against the unvalidated toleration, and a validation
  flavor that selects the node under test.** Neither was written or run
  ([ValidatingAdmissionPolicy][vap]).
- **The lab on a 7 GiB host.** It ran only on a 16 GiB runner.

## How it works under the hood

**The device manager counts devices as integers.** The kubelet's device
manager takes a plugin's devices as integer counts and advertises them on the
Node as extended resources ([12.11][c12-11] covers the plugin API). The fake
plugin advertises three GPUs, and the node reports `capacity 3, allocatable
3`.

**A status patch adds names with no plugin.** An extended resource can also
be added by a JSON patch to the Node's `status` subresource, with `~1` for the
slash and an integer amount. The [extended resource page][extended-node] does
not say whether the kubelet overwrites a manual entry, and the lab did not
test it. Treat a patched name as state that a controller owns and rechecks.

## Production notes

Pin the toolkit and the GPU Operator, and reread the CVE table at every
release. [12.02][c12-02] pins operator v26.7.2, whose chart carries toolkit
v1.20.1, above 1.19.1, the fix for the newest CVE in the table ([values
file][values]).

> **In production:** Recheck the CVE table on every operator and toolkit bump,
> and read the legacy and CDI ranges separately. Do not take 1.17.8 as the
> floor: it closes the 2025 pair, and CVE-2026-24260 needs 1.19.1. Canary a
> toolkit change on one node class first, and gate the wave on the version
> matrix. Keep the operator namespace admin-only ([operator security
> page][gpu-sec]), and set `toolkit.enabled=false` or `driver.enabled=false`
> where the node image already carries them.

Set `failRequestsGreaterThanOne` to true, and `renameByDefault` to true when
you share GPUs. A shared replica is then advertised as `nvidia.com/gpu.shared`
and draws its own quota. The lab sets `renameByDefault: false` to show the
cost: a replica counts against the same name as a whole card ([device plugin
README][dp]).

> **In production:** Give untrusted tenants an exclusive GPU or a MIG
> partition, because time-slicing has no memory or fault isolation. After a
> MIG layout change, drain the node and run the acceptance Job before you
> uncordon it. The MIG manager does not drain tenant Pods.

The toleration lets the validation Job onto the node, and only a selector
keeps it off the other nodes. The burn-in taint also keeps the node's own
agents off, so the CNI, node-exporter, the DCGM exporter and the log agent
need the toleration, or burn-in runs blind. Other Pods must not add the
toleration themselves ([05.07][c05-07]).

> **In production:** Select the node under test in the validation flavor,
> tolerate the taint in the node's own agents, and admit the toleration only
> for the acceptance ServiceAccount and its namespace.

Replace a node that fails burn-in twice. One failure can be a fault a rerun
clears, and the second is the signal to stop rerunning. Two is this guide's
rule of thumb, not a vendor's ([19.04][c19-04]). Take the baseline from
known-good nodes of the same SKU and driver, never from the suspect node,
which passes its own threshold if it was slow from the start. A production
controller also stores its state across restarts.

> **In production:** Count burn-in failures per node, and replace on the
> second.

## Quick Reference

### Commands

```bash
# Read an image's config by index digest, with no layer pulled
crane config --platform linux/amd64 "nvidia/cuda@<index-digest>"
# Which node can start which image, and which toolkit is exposed
python3 matrix.py images cfg inventory.csv; python3 matrix.py toolkit inventory.csv
# Hold a new or repaired node until it is validated
kubectl taint node "$NODE" gpu.example.com/unvalidated=true:NoSchedule
# Find the acceptance failures on one node
kubectl get events --field-selector involvedObject.name="$NODE",reason=AcceptanceFailed
```

Two commands run on a GPU host, and the lab ran neither: `nvidia-ctk cdi
generate --output=/var/run/cdi/nvidia.yaml` and `dcgmi diag -r 1`. After a MIG
reconfiguration, restart `nvidia-cdi-refresh.service` by hand ([CDI
support][cdi]). Exit code 226 from `dcgmi diag` means the run succeeded and
reported an error ([DCGM diagnostics][dcgm]).

### The sharing config

The plugin's config for shared GPUs, in the form to run in production (a
fragment of its own file, not a manifest):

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
  in the CVE table (toolkit 1.19.1, operator 26.3.2 for the newest row).
- The matrix reports no BLOCKED pair for the images the node will run.
- The node carries the `expected-gpus` label and joins with the unvalidated
  taint, and the validation flavor selects the node under test.
- The ranks gate ran against a baseline from known-good nodes, the controller
  removed the taint only after a pass, and a failed run left the node cordoned
  with an Event as the ticket.
- The sharing config sets `renameByDefault` and `failRequestsGreaterThanOne`
  to true.
- After a MIG layout change, the drain ran first and the gate ran again.

## Test your understanding

1. **Security.** Which toolkit versions does CVE-2025-23266 expose in legacy
   mode, and which in CDI mode? What does the switch that closes it without an
   upgrade cost, and what does it leave open?

    <details>
    <summary>Answer</summary>

    Legacy mode is exposed up to and including 1.17.7, and CDI mode only before
    1.17.5. The switch is `features.disable-cuda-compat-lib-hook = true`, or
    `disable-cuda-compat-lib-hook` in the operator's opt-in features. It also
    removes the toolkit's CUDA forward-compatibility support, so a matrix pass
    that rests on a `branch` clause stops being true on that node. It closes
    CVE-2025-23266 only: CVE-2025-23267, in the `update-ldcache` hook, has the
    same affected range and stays open. The upgrade to toolkit 1.17.8 closes
    both, and CVE-2026-24260 needs 1.19.1.

    </details>

2. **Security.** Why is an image with `NVIDIA_VISIBLE_DEVICES=all` a risk,
   and what changes that?

    <details>
    <summary>Answer</summary>

    The base CUDA images set `all`, and where the runtime reads that variable it
    asks for every GPU on the node, whatever the Pod requested. CDI mode (the
    operator's `cdi.enabled`, true by default since GPU Operator 25.10.0) sets
    the variable to `void` in the specs it generates. When
    `accept-nvidia-visible-devices-as-volume-mounts` is true (the default is
    false), `void` stops the runtime adding devices through volume-mount
    requests. Whether an image's `all` reaches a Pod with no GPU request depends
    on which runtime handles it. The lab could not show this, because kind has no
    GPU (step 16).

    </details>

3. **Security.** Why does the validation flavor carry the toleration, and what
   else must it carry in a fleet?

    <details>
    <summary>Answer</summary>

    Kueue adds a flavor's tolerations to the Pods it admits, so only Pods admitted
    through the validation queue reach the unvalidated node. The toleration only
    permits, so the flavor or the Job must also select the node under test, or
    the Job can land on any in-service GPU node with a free GPU. A Pod can also
    write the toleration into its own spec, which a ValidatingAdmissionPolicy
    closes. The lab runs neither control.

    </details>

4. The quota counts names. What does `renameByDefault: false` do to a Pod that
   requests one `nvidia.com/gpu` on a time-sliced node, and why does a MIG
   layout change need a drain first?

    <details>
    <summary>Answer</summary>

    The replicas keep the name `nvidia.com/gpu`, so a request for 1 gets one
    replica and draws from the same quota as a whole card. With `true` the name is
    `nvidia.com/gpu.shared`, with its own quota. A layout change needs a drain
    because the MIG manager stops the operator's GPU operands and needs the GPUs
    free of user workloads, and it does not drain tenant Pods for you. On Ampere,
    enabling MIG mode also waits while a client uses the GPU.

    </details>

## Further reading

- NVIDIA: the GPU Operator's [security page][gpu-sec], [MIG page][op-mig] and
  [precompiled drivers][precompiled]. The container toolkit's [specialized
  Docker][tk-env] and [CDI support][cdi] pages. [DCGM diagnostics][dcgm], the
  [nccl-tests notes][nccl] and the [MIG user guide][mig-start].
- Kubernetes and Kueue: [taints][taints], [extended resources on a
  node][extended-node], [ResourceFlavor][kueue-flavor] and
  [ClusterQueue][kueue-cq].
- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Operator* (ch.28)** and
  ***Predictable Demands* (ch.2)**: operators that manage node-level
  infrastructure, and why exact resource demands matter for a device that is
  counted in integers.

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
[cna-23359]: https://cveawg.mitre.org/api/cve/CVE-2025-23359
[cuda-rn]: https://docs.nvidia.com/cuda/cuda-toolkit-release-notes/index.html
[dcgm]: https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html
[dp]: https://github.com/NVIDIA/k8s-device-plugin/blob/v0.20.2/README.md
[extended-node]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[fwd]: https://docs.nvidia.com/deploy/cuda-compatibility/forward-compatibility.html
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
[nv-5582]: https://github.com/NVIDIA/product-security/blob/main/2024/5582/5582.md
[nv-5659]: https://github.com/NVIDIA/product-security/blob/main/2025/5659/5659.md
[nv-5850]: https://github.com/NVIDIA/product-security/blob/main/2026/5850/5850.md
[nv-repo]: https://github.com/NVIDIA/product-security
[nvbw]: https://github.com/NVIDIA/nvbandwidth/blob/v1.0.0/README.md
[nvd-0132]: https://nvd.nist.gov/vuln/detail/CVE-2024-0132
[nvd-23266]: https://nvd.nist.gov/vuln/detail/CVE-2025-23266
[nvd-24260]: https://nvd.nist.gov/vuln/detail/CVE-2026-24260
[op-mig]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-operator-mig.html
[op-sec]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/25.3/security.html
[outdated]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/install-gpu-operator-outdated-kernels.html
[precompiled]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/precompiled-drivers.html
[rel-1175]: https://github.com/NVIDIA/nvidia-container-toolkit/releases/tag/v1.17.5
[rel-1203]: https://github.com/NVIDIA/nvidia-container-toolkit/releases/tag/v1.20.3
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49870111372
[taints]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
[tk-env]: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html
[values]: https://raw.githubusercontent.com/NVIDIA/gpu-operator/v26.7.2/deployments/gpu-operator/values.yaml
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[wiz]: https://www.wiz.io/blog/nvidia-ai-vulnerability-cve-2025-23266-nvidiascape
