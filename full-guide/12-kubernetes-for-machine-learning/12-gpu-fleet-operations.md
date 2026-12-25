# GPU fleet operations: node health, multi-NIC Pods and all-reduce

> A GPU node can fail while every CPU signal says it is healthy. This chapter
> finds the faults that take a GPU out of service, takes the node out of
> scheduling before the next Pod lands on it, and attaches distributed
> training to a second network, then shows what a NetworkPolicy does not
> cover there. The lab runs on kind with no GPU: the exporter is a stub and
> the kernel log is a file, and the chapter says so wherever it matters.

**Estimated time:** about 50 min read, about 45 min hands-on (the recorded
lab run took about 25 min)

**Tier:** A, a kind cluster that the lab script creates and deletes. No GPU
is needed or used. Run it only on a machine you own.

**Prerequisites:**

- [12.02][p12-02], GPUs as extended resources
- [12.04][p12-04], distributed training and all-reduce
- [08.03][p08-03],
  node-problem-detector and the troubleshooting method
- [06.08][c0608],
  alert rules and `promtool test rules`
- [05.02][p05-02], the baseline's fields

**You'll know after this:**

- name the Xid codes that take a GPU out of service, and the three that must
  not page anyone
- find an Xid line in the kernel log with `NVRM: Xid` and say what a fatal
  one means for the node
- follow a fault from the GPU to a node condition, a taint, a drain and a
  ticket, and say which step clears it
- write alert rules in dcgm-exporter's metric names and prove them with
  `promtool test rules`, without a GPU
- explain why a namespace gets the `privileged` level for one component
  only, and what the `restricted` namespaces still enforce
- say why a Kubernetes NetworkPolicy does not cover a Multus secondary
  network
- run an all-reduce over a secondary interface and check which interface
  carried the bytes
- use `restartPolicyRules` to restart a container in place on an exit code
  the workload documents

<!-- tags: gpu, nvidia, xid, dcgm, node-problem-detector, multus, macvlan, nccl, all-reduce, node-health, remediation, pod-security -->

## Why this exists

A CPU node that fails usually stops answering. The kubelet stops reporting,
the node controller marks the node NotReady, and its Pods are evicted after a
delay. A GPU node can break in a different way. The kernel is up, the kubelet
is up, and the Pods still run, while the GPU underneath has lost its PCI link
or its memory has gone bad. The next job placed on that node can fail in ways
that look like a bug in the training code. A GPU node is a failure domain that
a CPU node is not, and the controls for it have to watch the GPU itself.

The NVIDIA driver reports GPU faults as Xid errors. Each Xid is a number with
a short description. The driver writes them to the kernel log buffer. On a
Linux host that is the journal, or `/var/log/messages` or `/var/log/syslog`.
Search for `NVRM: Xid` to find them. NVIDIA's guide shows the line format and
explains how to work with the codes ([working with Xid errors][xid-work]).
The [Xid catalog][xid] says what each code means and what to do about it.

Read the catalog entry for a code before you act on it. The right action
depends on the code. These are the codes that the alert rules and the
remediation care about.

- **Xid 79.** The GPU has fallen off the bus. The catalog says to contact your
  support organization. The GPU is out of service until someone repairs it.
  This is the fatal case the lab uses for its demonstration.
- **Xid 48.** A double-bit ECC error. The memory has an error that the
  hardware could not correct.
- **Xid 63 and 64.** A row-remapping event (63) and a row-remapping failure
  (64). The catalog asks for a GPU reset, at the next opportunity for 63.
- **Xid 74.** An NVLink error. It matters on nodes where GPUs talk over NVLink.
- **Xid 94 and 95.** A contained memory error (94) and an uncontained one
  (95). For 95 the catalog says to reset the GPU before restarting
  applications. For 94 it asks for an application restart and a GPU reset
  when convenient, so the lab's monitor records 94 as an Event and not as a
  fatal condition.

Three codes are usually not the hardware's fault. Xid 13 is a graphics engine
exception and Xid 31 is a GPU memory page fault. Both are most often a bug in
the job. Xid 43 says the GPU stopped processing, and the GPU itself is healthy.
A page for any of them sends an on-call engineer to a node that needs no
repair. The alert rule is therefore an allowlist of the codes that take a node
out of service: 79, 48, 64, 95, 119 and 120. Codes 13, 31 and 43 never page,
and neither does 63, which the catalog handles with a reset at the next
opportunity. The cost of an allowlist is that a code nobody listed does not
page either, so check the list against the catalog when the driver changes.
The alert test file checks the four codes the rule leaves out: its case
expects no alert at any of the four evaluation times.

Thermal throttling is a second kind of fault. A GPU that runs hot lowers its
clocks, and the work on it slows. A log full of Xid lines will not show that.
The rule GPUTemperatureHigh fires when `DCGM_FI_DEV_GPU_TEMP_CELSIUS` is above
85 for ten minutes. The ten minutes keep a short spike from paging anyone.

Some faults do not show up as Xid lines at all. A GPU can drop out of the
DCGM exporter's series. A series that disappears looks like no problem to a
dashboard that only plots what is present. The GPUMissingFromExporter alert
reports a GPU that vanishes from the series against its node, and a node whose
series have all vanished. GPUExporterAbsent covers the cluster-wide case:
nodes advertise GPUs and no node reports a series.

The scheduler does not see any of this on its own. A GPU is an extended
resource, and it stays advertised on the Node until something changes that. A
node that has lost a GPU can still advertise it to the scheduler. Something has
to take the node out of scheduling, and that something has to act on the
signals above.

This chapter covers three jobs for a GPU fleet. The first is node health:
finding a faulty GPU from its kernel log and its metrics, and taking the node
out of scheduling before another Pod is placed on it. The second is a second
network for multi-node training traffic, attached to Pods with Multus. The
third is the all-reduce, the collective that each training step depends on,
and a check that it runs over the network you meant it to use.
A short aside covers a fourth, smaller job: a container that restarts itself in
place on an exit code the workload documents.

The lab runs all of it on kind. The lab worker advertises two GPUs it does not
have (step 7), the DCGM exporter is a stub (step 8), and the kernel log is a
file that the lab writes into (step 13). A fault in the lab is a line written
into a file, and a repair is a script. The steps are named in this chapter by
number, so that you can check each claim against the captured run in the lab's
evidence file.

## Mental model

A GPU fault moves through five stages. Each stage leaves a record that the
next one reads.

1. **Signal.** The GPU raises an Xid. The driver writes it to the kernel log,
   and the DCGM exporter exposes the last Xid as the gauge
   `DCGM_FI_DEV_XID_ERROR`. That value stays set after the fault: it holds
   the last Xid, and a newer Xid replaces it. Whether it also resets when the
   driver reloads is not in the exporter's documentation, so check that on
   your driver. An alert that reads it says the GPU "had" an Xid, not that it
   "has" one.
2. **Node condition.** The node problem detector (NPD) reads the kernel log.
   A permanent problem becomes a Node Condition, and a temporary problem
   becomes an Event. NPD reports both through the Kubernetes API
   ([NPD README][npd-readme]).
   In the lab, an application Xid (31) writes an Event and the condition stays
   False (step 15). A fatal Xid (79) turns the condition True (step 16).
3. **Taint and drain.** The remediation step taints the node and drains it.
   The lab's taint has the `NoSchedule` effect, and the drain cordons the
   node first. `kubectl drain` evicts through the eviction API and respects
   PodDisruptionBudgets ([safely drain a node][drain]). A `NoExecute` taint
   would evict the Pods that do not tolerate it without a drain
   ([taints and tolerations][taint]), and the lab does not use one. Step 18
   runs one pass of this: taint, drain, ticket.
4. **Ticket.** The same pass opens a ticket, so the fault has an owner before
   anyone looks at the node. The alert on the DCGM series carries the same
   runbook: cordon the node, drain it and open a ticket. How those alerts are
   routed, inhibited and tested is the subject of [Part 06 ch.08][c0608].
5. **Repair.** A person or a job repairs the GPU, with a driver reload or a
   reboot, and checks it with `nvidia-smi` or `dcgmi diag`. Only then does
   the node return. In the lab the repair is an emptied log and a restarted
   NPD (step 20). The condition lives in the NPD process, and a restart
   rebuilds it from the last few minutes of the log. So clearing the
   condition is a verification step, and it is not a side effect of
   restarting NPD.

The remediation step in the lab is a stand-in script, not a controller. One
pass of it runs when you call it (step 18). It reads the fault, taints and
drains the node, and opens a ticket.
[11.19](../11-advanced-production-patterns/19-a-node-repair-controller.md)
builds the controller: it watches the condition, limits how many nodes are out
and decides when one may return.

NVIDIA publishes an open controller for this job,
[NVSentinel](https://github.com/NVIDIA/NVSentinel) (Apache 2.0, checked
2026-12-23, v1.37.0). Its README says it detects GPU, NIC and system faults,
cordons and drains the node, and repairs it with a GPU reset or a reboot. By
default it only monitors health. It needs Kubernetes 1.34 or later, the NVIDIA
GPU Operator with standalone DCGM, cert-manager and a database. This chapter
did not install or run it.

The cost of the drain shows up in capacity. The lab has no second GPU node.
When the GPU Pods are drained off the one that has a fault, nothing takes
their place, and they stay Pending (step 19). That is the capacity lesson: a
node health control makes a fault visible, but it does not create a second
node to run the work on.

## Threats and controls

The table lists only the threats that come from GPU fleet operations. The
baseline in [Part 05 ch.02][p05-02] applies to every workload in this chapter,
and the chapter does not repeat its fields.

| Threat | Control | Where it goes deeper |
|---|---|---|
| A GPU with a fatal fault keeps taking new Pods | NPD sets a node condition from the kernel log. The remediation taints the node, cordons it and drains it | [Part 08 ch.03][p08-03], where `labs/08-03-nodes.sh` installs NPD |
| A non-fatal app fault pages on-call for a node that needs no repair | The alert rule is an allowlist that leaves Xid 13, 31, 43 and 63 out. The rule test fails if any of them pages | [Part 06 ch.08][c0608], for routing, inhibition and rule tests |
| A GPU drops out of the exporter's series and nobody is told | GPUMissingFromExporter reports the gap against the node, including a node whose series are all gone (in a whole-cluster outage it fires per node). GPUExporterAbsent says that no node reports a series | [Part 06 ch.08][c0608] |
| NPD reads the kernel log through a hostPath, which the baseline forbids | NPD runs in its own namespace labelled `privileged`, for NPD alone. The exception is recorded in `security/namespace-exceptions.yaml` with its reason, its chapter and an expiry | [Part 05 ch.02][p05-02] for the baseline, [Part 05 ch.09][p05-09] for the registry and its expiry |
| The Multus DaemonSet is privileged, uses hostNetwork and mounts hostPath | Multus gets its own namespace labelled `privileged`, for Multus alone. The manifest is read before it is applied (step 23) | [Part 05 ch.02][p05-02], [Part 05 ch.09][p05-09] |
| The remediation identity can do more than taint and drain | The RBAC is least privilege. Step 17 tests what the identity is not allowed to do | [Part 05 ch.01][p05-01] |
| Traffic on the secondary network is not covered by any NetworkPolicy | A Kubernetes NetworkPolicy does not cover a Multus secondary network. Step 29 shows a default-deny policy in the namespace leaving net1 open. MultiNetworkPolicy is a separate API, with separate enforcers | [Multus CNI][multus-repo] and [multi-networkpolicy][mnp] |
| The stub DCGM exporter is scraped by any Pod in the cluster | The stub is reachable only from Pods carrying the scraper label. Step 10 is the deliberate denial: the same scrape from a Pod without the label | [Part 06 ch.08][c0608], for scraping and alerting |

Pod Security Standards at the baseline level forbid hostPath volumes. The field
`spec.volumes[*].hostPath` must be undefined ([Pod Security Standards][pss]).
NPD needs a hostPath to read a log on the node, and Multus mounts the host's
root and its CNI directories. Neither fits the baseline. The level that allows
hostPath is `privileged`, so each of the two components gets a namespace
labelled `privileged`, and no other workload does. The lab makes four
namespaces: two stay `restricted`, and the other two are each labelled for one
component (step 6). Each exception is a line in
`security/namespace-exceptions.yaml`, with the namespace, the level, the
reason, the upstream project, the chapter and an expiry date. The registry
rule and its check are in [Part 05 ch.09][p05-09].

Step 12 checks the same NPD DaemonSet against a `restricted` namespace, on
purpose, to show why NPD cannot run there and needs a namespace of its own.
Step 13 then runs NPD with its custom monitor in the `privileged` namespace.

Every namespace in the lab starts with a default-deny ingress policy (step 6),
and the allows come with the workloads that need them, as the baseline says.

The NetworkPolicy row needs more than a line. A Kubernetes NetworkPolicy
selects Pods and governs traffic on the Pod network, which is the interface
called eth0. A Multus interface is a second interface on the same Pod, and the
NetworkPolicy API does not name it. The MultiNetworkPolicy project says so: a
net-attach-def is a custom resource, and it does not support NetworkPolicies.
MultiNetworkPolicy exists for that case. It is a separate API with its own
enforcers, and its project describes it as not yet stable
([multi-networkpolicy][mnp]). A namespace-wide default-deny therefore protects
eth0 and leaves net1 open. Step 29 shows exactly that. Any control for the
secondary network has to be a control you add on purpose.

The Multus manifest needs the same reading. The thick DaemonSet is privileged,
uses hostNetwork, requests and limits 100m CPU and 50Mi memory in its main
container, and mounts the host's `/` as `/hostroot`, along with, among
others, `/run`, `/etc/cni/net.d`, `/opt/cni/bin`, `/var/lib/kubelet` and
`/run/netns` (nine hostPath volumes in all). Its
default namespace is kube-system, which the lab does not use: step 23 reads
the manifest and applies it in its own namespace. The file is the [v4.3.2
thick manifest][multus-yml].

The stub exporter is the last control in the table. A scrape of the GPU
metrics shows which GPUs a node has and how hot they run, so the stub accepts
a scrape only from Pods carrying the scraper label. Step 9 is the allowed
scrape. Step 10 is the same scrape from a Pod without the label, and it is the
deliberate denial. Both are needed as evidence, because a control that fails
open looks the same as one that works until someone checks.

The remediation identity is the last row. Its job is to taint nodes and open
tickets. It should not be able to delete nodes, read Secrets or create Pods.
Step 17 tests what the identity is not allowed to do, and prints the answers
from the API server. A control that is never checked by a denied request is
only a claim.

## Diagrams

The first diagram shows how a fault moves from the GPU to a ticket and back.
The kernel log and the DCGM exporter are two signals. NPD turns the kernel log
into a node condition. The alert turns the DCGM series into a page with a
runbook. The stand-in remediation reads the condition, taints and drains, and
both paths end in a ticket. A verified repair comes before the node returns.
In the lab, an emptied log and a restarted NPD stand in for it, and the
condition clears with them.

```mermaid
flowchart LR
  K["Kernel log<br/>NVRM: Xid"] --> NPD["NPD system log monitor"]
  NPD --> C["Node condition<br/>True on a fatal Xid"]
  DCGM["DCGM exporter<br/>DCGM_FI_DEV_XID_ERROR"] --> AL["Alert GPUXidFatal<br/>runbook: cordon, drain, ticket"]
  C --> TD["Remediation stand-in<br/>taint, cordon, drain"]
  TD --> TK["Ticket"]
  AL --> TK
  TK --> RP["Repair, then verify:<br/>driver reload or reboot, nvidia-smi"]
  RP --> K
  RP --> C2["Condition clears when NPD<br/>re-reads a clean log"]
  %% order: K RP
```

Training traffic does not have to share the Pod network. An all-reduce moves
data between the ranks on every step ([12.04][p12-04]), in bulk, while the Pod
network's eth0 also carries the Pod's Service and DNS traffic and passes
through the cluster CNI's datapath and policy. A second interface lets the
collective use a path of its own, and on real clusters that path is often a
fabric the cluster CNI does not drive, such as InfiniBand or RoCE. NCCL has
settings to choose between such transports and plain sockets, among them
`NCCL_IB_DISABLE` and `NCCL_SOCKET_IFNAME` ([NCCL environment
variables][nccl-env]). The lab has no such fabric. Its second interface is a
macvlan on the worker's own eth0, so it shows how a Pod gets and uses a second
interface, and it does not show what a fast fabric buys.

The second diagram shows two rank Pods on the same worker. Each Pod has an
eth0 interface on the cluster's Pod network and a net1 interface, a macvlan
child of the worker's eth0. A macvlan interface functions like a switch
connected to the host interface, so both net1 interfaces reach each other
through it. The all-reduce in step 27 runs over net1. Step 28 sets
`GLOO_SOCKET_IFNAME=eth0`, and the same all-reduce moves to the Pod network.
The gloo interface variable selects the interface for the socket traffic, as
the NCCL variable `NCCL_SOCKET_IFNAME` does for NCCL
([PyTorch distributed docs][torch-dist]).

```mermaid
flowchart LR
  subgraph W ["Worker node"]
    HNIC["Worker eth0"]
    SW["macvlan, master eth0"]
    subgraph P0 ["Pod, rank 0"]
      E0["eth0, Pod network"]
      N0["net1, macvlan"]
    end
    subgraph P1 ["Pod, rank 1"]
      E1["eth0, Pod network"]
      N1["net1, macvlan"]
    end
  end
  CNI["Default CNI, Pod network"]
  E0 --> CNI
  E1 --> CNI
  N0 --> SW
  N1 --> SW
  SW --> HNIC
```

The kind node image does not ship the macvlan binary. It ships `host-local`,
`loopback`, `portmap` and `ptp` only, so the lab installs the CNI plugin on the
worker first (step 22) and attaches net1 with a NetworkAttachmentDefinition
(step 24). The macvlan plugin's own description is short: it functions like a
switch that is already connected to the host interface. Its `master` key
defaults to the default-route interface, and its `mode` defaults to bridge
([macvlan plugin][macvlan]). The lab names `eth0` as the master anyway
(step 24).

Step 26 starts the two rank Pods, each with eth0 and net1. Step 27 runs the
all-reduce over net1, with the transmit counters of rank 0 read before and
after. The counter that moves is the evidence that the bytes used the
secondary interface. Step 28 repeats the run with `GLOO_SOCKET_IFNAME=eth0`,
and the traffic moves to the Pod network. Step 29 is the NetworkPolicy check:
a default-deny policy that is in force in the namespace does not cover net1.
Those three steps together are the test for multi-NIC traffic. Without the
counter check, an all-reduce that quietly ran on eth0 would look like a
success.

Distributed training itself, with its job shape, gang scheduling and
checkpoints, is the subject of [Part 12 ch.04][p12-04]. The GPU device model
that the Pods request is covered in [Part 12 ch.02][p12-02]. Device taints,
which can mark a single device as unhealthy for the scheduler without a node
taint, are the subject of
[12.11](11-dynamic-resource-allocation.md). In Kubernetes 1.37, the DRA device taint features
are Stable ([feature gates][gates]). This chapter uses the node taint, which
needs no DRA feature gate, and leaves device-level taints to that chapter.

## GPU health signals and alert rules

A GPU fault shows up in two places. The first is the kernel log. When the
NVIDIA driver hits a fault, it writes an Xid error to the kernel log buffer.
On Linux you find it in the journal, or in `/var/log/messages` or
`/var/log/syslog`, with `grep 'NVRM: Xid'`. The second place is DCGM, NVIDIA's
data center GPU manager. The dcgm-exporter reads DCGM and serves the values as
Prometheus metrics on port 9400, at `/metrics`.

Xid codes differ in how much they matter. Code 79 means the GPU has fallen off
the bus, and the node needs repair. Codes 13 and 31 are usually application
faults. Code 43 means the GPU stopped processing, and the GPU itself is
healthy. The [Xid catalog][xid] lists the rest.

The metric names changed in dcgm-exporter 4.9.0, and older write-ups still use
the old ones. These are the names the current default counters use:

- `DCGM_FI_DEV_XID_ERROR`, a gauge that holds the last Xid code. Before 4.9.0
  the name was `DCGM_FI_DEV_XID_ERRORS`.
- `DCGM_FI_DEV_GPU_TEMP_CELSIUS`, the GPU temperature. Before 4.9.0 the name
  was `DCGM_FI_DEV_GPU_TEMP`.
- `DCGM_FI_DEV_GPU_UTIL_RATIO`, utilisation as a ratio from 0 to 1. It replaced
  the percent counter `DCGM_FI_DEV_GPU_UTIL`.
- `DCGM_FI_DEV_FB_USED_BYTES` and `DCGM_FI_DEV_BOARD_POWER_WATTS`. They
  replaced `DCGM_FI_DEV_FB_USED` (MiB) and `DCGM_FI_DEV_POWER_USAGE`.

[12.02][p12-02] and [13.10][c1310] use the same current names. An older
write-up or dashboard that still says `DCGM_FI_DEV_GPU_UTIL` was written for an
exporter before 4.9.0.

The ECC counters are opt-in. `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL` is commented out
in the shipped default counters file, in 4.8.4 and in 4.10.0. A real exporter
serves it only after you enable it. The stub in lab Part 2 serves it, so the
rule can be tested.

The GPU Operator release v26.7.3 is the newest as of 2026-12-12, and its chart
pins a 4.9 exporter. That exporter emits the 4.9 names. The 4.10.0 exporter
moves its probes to a separate health listener, at `/healthz` and `/readyz`,
and `/health` is removed. Read the [4.10.0 release notes][rel410] and review
the renames before you move an existing exporter to 4.10.0.

Part 2 uses a stub: a Pod that serves the same names from a ConfigMap. You
do not need a GPU to test a rule against it, and you can change one value in
the ConfigMap to inject a fault.

The rules file in the lab has five alerts. It is
[`gpu-alerts.rules.yml`][rules], shown here in full. It is a Prometheus rules
file, not a Kubernetes manifest, so it carries no baseline. The comments are
the file's own.

```yaml
# GPU health alerts in the terms of dcgm-exporter 4.9.0 and later (metric names
# of its 4.10.0 default counters file, plus the opt-in ECC counters). Checked with
# `promtool check rules` and unit-tested in gpu-alerts.test.yaml. Routing,
# inhibition and the rule tests' place in CI belong to the platform alerting
# chapter (06.08); these rules only name severities.
#
# Two things about the inputs. DCGM_FI_DEV_XID_ERROR holds the value of the LAST
# Xid the GPU raised, so it stays set after the fault until the driver reloads
# or another Xid replaces it; the alert says "had", and the remediation loop
# acts once. (The reset is an inference; the exporter's help text says only
# "last XID error encountered". Check it on your driver.) The GPU-missing rule
# joins the exporter's series to kube-state-metrics' count of GPUs the node
# advertises (kube_node_status_capacity{resource="nvidia_com_gpu"}), and the
# exporter's `hostname` label must equal the node name (the stub's does).
groups:
  - name: gpu-health
    rules:
      - alert: GPUXidFatal
        # An allowlist: the codes the lab treats as taking a node out of
        # service (79 off the bus, 48 double-bit ECC, 64 row-remap failure,
        # 95 uncontained memory error, 119 and 120 GSP errors). Any other code
        # does not page: 13 and 31 are usually an application fault, 43 leaves
        # the GPU healthy and 63 asks for a reset at the next opportunity
        # (NVIDIA's Xid catalog). The same set is the NPD monitor's permanent
        # rules in the lab.
        expr: |
          (DCGM_FI_DEV_XID_ERROR == 79) or (DCGM_FI_DEV_XID_ERROR == 48)
          or (DCGM_FI_DEV_XID_ERROR == 64) or (DCGM_FI_DEV_XID_ERROR == 95)
          or (DCGM_FI_DEV_XID_ERROR == 119) or (DCGM_FI_DEV_XID_ERROR == 120)
        for: 1m
        labels:
          severity: critical
        annotations:
          summary: GPU {{ $labels.gpu }} on {{ $labels.hostname }} raised Xid {{ $value }}.
          runbook: Cordon the node, drain it and open a ticket; Xid 79 means the GPU fell off the bus.
      - alert: GPUDoubleBitECC
        expr: increase(DCGM_FI_DEV_ECC_DBE_VOL_TOTAL[15m]) > 0
        labels:
          severity: critical
        annotations:
          summary: GPU {{ $labels.gpu }} on {{ $labels.hostname }} counted an uncorrectable (double-bit) ECC error.
          runbook: Reset the GPU or replace the node; do not wait for a second one.
      - alert: GPUTemperatureHigh
        # 85 C is this example's threshold. The GPU's own slowdown temperature
        # (nvidia-smi -q -d TEMPERATURE) is the number to use.
        expr: DCGM_FI_DEV_GPU_TEMP_CELSIUS > 85
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: GPU {{ $labels.gpu }} on {{ $labels.hostname }} has been above 85 C for 10 minutes.
          runbook: Check airflow and the node's fans; a throttled GPU trains slower, then faults.
      - alert: GPUMissingFromExporter
        # Two branches. The first catches a node that reports fewer series than
        # the GPUs it advertises. The second catches a node that reports none
        # at all, which the first cannot see (a comparison needs a series on
        # both sides). It does not check that other nodes report: in a
        # whole-cluster outage it fires once per GPU node, alongside
        # GPUExporterAbsent.
        expr: |
          (
            max by (node) (kube_node_status_capacity{resource="nvidia_com_gpu"})
              > on (node)
            count by (node) (label_replace(DCGM_FI_DEV_GPU_TEMP_CELSIUS, "node", "$1", "hostname", "(.*)"))
          )
          or
          (
            max by (node) (kube_node_status_capacity{resource="nvidia_com_gpu"} > 0)
              unless on (node)
            count by (node) (label_replace(DCGM_FI_DEV_GPU_TEMP_CELSIUS, "node", "$1", "hostname", "(.*)"))
          )
        for: 5m
        labels:
          severity: critical
        annotations:
          summary: Node {{ $labels.node }} advertises more GPUs than the exporter reports series for.
          runbook: A GPU that fell off the bus disappears from the exporter, and so does a node whose exporter Pod died; compare nvidia-smi -L with the kubelet's count and check the exporter Pod on the node.
      - alert: GPUExporterAbsent
        expr: count(kube_node_status_capacity{resource="nvidia_com_gpu"} > 0) > 0 and absent(DCGM_FI_DEV_GPU_TEMP_CELSIUS)
        for: 10m
        labels:
          severity: critical
        annotations:
          summary: Nodes advertise GPUs and no DCGM series arrives at all.
          runbook: The exporter DaemonSet or the scrape is down; every other GPU alert is blind until it is back.
```

Here is what each alert does:

- `GPUXidFatal` keeps a series whose last Xid is 79, 48, 64, 95, 119 or 120,
  the codes the NPD monitor in lab Part 3 treats as fatal. It is an allowlist,
  so Xid 13, 31, 43 and 63 do not page, and neither does a code nobody listed,
  such as 74 (an NVLink error, which the triage table handles by hand). The
  alert fires once the series has held for one minute.
- `GPUDoubleBitECC` fires when the counter rises in a 15 minute window. It has
  no `for:`, so it fires on the first increase.
- `GPUTemperatureHigh` fires after ten minutes above 85 C. The comment in the
  file says the real threshold is the GPU's own slowdown temperature.
- `GPUMissingFromExporter` compares the GPUs a node advertises with the series
  the exporter reports for that node. It fires after five minutes of mismatch.
  The expression has two branches. The first compares the counts. The second
  catches a node with no series at all, which the first cannot see, because a
  comparison needs a series on both sides. The second branch does not check
  that other nodes report, so in a whole-cluster outage it fires once per GPU
  node, alongside `GPUExporterAbsent`. The test file has a case for each, and
  the case for `GPUExporterAbsent` asserts that the node alert fires with it.
- `GPUExporterAbsent` fires when nodes advertise GPUs and no node reports a
  temperature series, and it has held for ten minutes. It is cluster-wide, and
  it is the one alert that says the exporter is gone everywhere. One node's
  silent exporter is the job of `GPUMissingFromExporter`.

Routing, inhibition and the promtool workflow for alerts like these are in
[06.08][c0608]. This chapter does not repeat them.

## Triage by symptom

Use the table when a signal fires. Each row names the signal and the action to
take first. The Xid rows follow the [NVIDIA Xid catalog][xid]. The rows are a
first look, not a full runbook. The alert rule pages only on 79, 48, 64, 95,
119 and 120, so the other Xid rows are for the engineer who finds the line
in the log or in an NPD Event. The fault the lab walks through is the Xid 79
row, and its path is steps 16 to 20 of the hands-on.

| Signal | What it usually means | Action |
|---|---|---|
| Xid 13 or 31 in the kernel log | A graphics engine exception or a GPU memory page fault, usually from the application | Look at the application first: restart it, then check its CUDA use and inputs, as the catalog says |
| Xid 43 ("GPU stopped processing") | The catalog marks the GPU as healthy and asks for no action while the job runs | No drain for this alone. Report it to your platform owner if it repeats |
| Xid 48 (double-bit ECC error) | Memory on the GPU has an error the hardware could not correct | Drain the node, then follow the catalog's recovery action, usually a GPU reset. Contact support for a DRAM error |
| Xid 63 (row-remapping event) | The driver remapped a memory row | Reset the GPU at the next opportunity. No job needs to be killed for it |
| Xid 64 (row-remapping failure) | The driver could not remap the row | Drain the node, reset the GPU and contact support |
| Xid 74 (NVLink error) | An error on an NVLink | Decode it as the catalog says, and check NVLink health with the DCGM health watch `n` before multi-GPU jobs land on the node |
| Xid 79 (GPU fell off the bus) | The GPU is no longer reachable on the PCIe bus | Drain the node and open a hardware ticket |
| Xid 95 (uncontained memory error) | A memory error the GPU could not contain | Reset the GPU before restarting applications |
| Temperature alert (`DCGM_FI_DEV_GPU_TEMP_CELSIUS` over your threshold) | Cooling is not keeping up, or the GPU is throttling | Check the node's cooling, and the DCGM thermal watch (`t`) |
| GPU missing from the series (other GPUs on the node still report) | The exporter, the driver or PCIe, for that one GPU | Check the exporter's view of that GPU, `nvidia-smi` on the node, and the PCIe watch (`p`) |
| No series from a GPU node | The exporter is down or not scraped | Check the dcgm-exporter Pod on that node, then `curl --fail http://localhost:9400/metrics` through a port-forward. `GPUMissingFromExporter` fires for every GPU node with no series, whether or not other nodes report, and `GPUExporterAbsent` fires when none reports |

The DCGM health flags (`n`, `t`, `p`) are the watches from DCGM's health
module, documented in the [DCGM health monitoring guide][dcgm-watch].
The temperature series name is the one dcgm-exporter 4.9.0 and later emit.

## Hands-on: a GPU fleet on a laptop

**Run it with its script.** The blocks below show what
[labs/12-12.sh](../examples/security-lab/labs/12-12.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-12.sh`.

The lab has five parts. Part 1 checks the alert rules with promtool and seven
unit tests, and needs no cluster. Part 2 builds a kind cluster with one
control-plane node and one worker. The worker claims two GPUs it does not
have, and a stub exporter reports on them. Part 3 turns a fake Xid line into
a node condition, a taint, a drain and a ticket, and back. Part 4 restarts a
container in place on an exit code. Part 5 attaches a second network with
Multus and runs an all-reduce over it. Nothing in the lab touches a GPU.

### Lab header

**Tier:** A, kind on your own machine. No GPU, no cloud account and no cost.
Run it only on a machine you own.

**What ran:** `labs/12-12.sh`, 32 steps in the five parts above (the steps are
numbered 1 to 31, with a step 10b). The tools are pinned and checked against
their published SHA-256 files:

- kind v0.33.0, with the node image `kindest/node:v1.37.0` (Kubernetes
  v1.37.0), and kubectl v1.37.2
- promtool 3.16.0, the same pin as [06.08][c0608]. Prometheus 3.17.0 is newer,
  released 2026-12-11, and the lab keeps 3.16.0 so both chapters share one pin
- CNI reference plugins v1.10.0 and Multus v4.3.2
- node-problem-detector v1.37.0, and Python 3.12 with torch 2.15.0 (CPU)

**Recorded on:** the lab host, which has 4 vCPU, about 7 GiB of memory and
Docker 29.8.2. The recording is a local harness run, `run-12-12-20261215231126`,
not a GitHub Actions runner. Its transcript is [`evidence/12-12.txt`][evid],
the script is [`labs/12-12.sh`][labs], and you run the script from the
repository root.

**Footprint:** at step 30, with everything running, the control-plane node
used 741.6 MiB and the worker used 387.4 MiB (step 30 shows the full reading).

**Cleanup:** the script deletes the cluster `p12-12-gpu`, removes the image
`p12-12/gloo:dev` and deletes its temporary work directory.

**What is a stand-in.** The stub exporter serves made-up DCGM-style series.
The worker's two GPUs are a status patch. The kernel log is a file the lab
writes into, and the remediation controller and the repair are scripts.
Everything the lab proves about GPUs is therefore about the wiring around
them: names, rules, conditions, taints and traffic paths. "Cited, not run"
lists what needs a real GPU.

**Two settings that are lab-only.** The cluster runs etcd with
`unsafe-no-fsync`, which trades crash safety for speed, so do not copy it to a
cluster that holds data. The script refuses a remote Docker engine (a
`DOCKER_HOST`, or a Docker context that points elsewhere), because it runs
`docker exec` and `docker cp` on the node containers.

**How the steps read.** The script writes its manifests and helper files into
a temporary work directory and prints each command as it runs it, so the
command blocks below are the script's own. They use these variables: `$W` is
the worker node `p12-12-gpu-worker`; `$GPU`, `$NET`, `$NPDNS` and `$MULTUS` are
the namespaces `p12-12-gpu`, `p12-12-net`, `p12-12-npd` and `p12-12-multus`;
`$CLUSTER` is `p12-12-gpu`; `$AS` is the remediation identity; `$EX` is the
example directory `examples/bookstore/ml/gpu-health`. A few helpers, `cond`
for the node condition and `xid` for writing a fake log line, are shell
functions in the script, and the chapter shows what they do where they first
appear. The script holds the manifests that are long and the same in every
run, and the chapter says so at the start of each part. The ones that teach
something are shown in full.

**What did not work the first time.** The script went through nine runs.

- Run 3: `kind create` failed on the lab host and the script's `grep` hid the
  error. Run 4 showed a kubeadm init failure. Run 5 created the cluster
  without any change, so the cause of the failure is not known. Step 5 now
  prints the error lines when the success line is missing.
- Run 5: the node-problem-detector DaemonSet was not available within 180 s on
  the host, because of a slow image pull. It had passed on a GitHub Actions
  runner in run 2. The script now waits 420 s and prints Pod diagnostics if
  the DaemonSet is still not ready.
- Run 6: the Multus rollout printed `error: timed out waiting for the
  condition` at its 240 s limit. The Pods came up afterwards and every later
  step passed.
- Run 7: the Multus wait was already 480 s and the rollout finished, but the
  rank Pods were still Pending at their 240 s wait on a loaded host, so steps
  26 to 29 failed (three checks). Run 9 raised the rank wait to 480 s too.
- Run 8: after the alert rules, the default-deny policies and the ticket text
  were changed, step 5 failed on the lab host while another lab was running:
  `kubeadm init` stopped with `unable to create ClusterRoleBinding: client
  rate limiter Wait returned an error`, the same family of failure as runs 3
  and 4. The script exited at its context check.
- Run 9, the recording kept here: both waits (the Multus rollout and the rank
  Pods) are 480 s, and all eight checks pass. The rollout did not time out.

That leaves a known flake. On a loaded host the cluster can fail to come up
(step 5), and the Multus rollout (step 23) and the rank Pods (step 26) can
take longer than their waits, which are 480 s in the shipped script. A reader
on a small machine may need to rerun, or to raise those waits. When a run
fails on a wait and not on an assertion, look at host load first.

### Part 1: the alert rules, proven without a GPU or a cluster

Part 1 runs promtool on the rules file and on a test file with seven unit
tests. Each test feeds recorded series into the rules and checks which alerts
fire, and when.

#### Step 1: the tools

The script downloads kind, kubectl, promtool and the CNI plugins. It
checks each file against the SHA-256 pinned in the script, and requires that
the release's published checksum file lists the same hash. The pins come from
the releases for [kind v0.33.0][kind], [kubectl v1.37.2][kubectl],
[promtool v3.16.0][promtool] and [CNI plugins v1.10.0][cni].

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
promtool 3.16.0: sha256 68727009472a2c02... matches the pin and the published file
CNI plugins v1.10.0: sha256 ce8603d6a1bd448e... matches the pin and the published file
```

```bash
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
promtool, version 3.16.0
```

#### Step 2: promtool checks the rules

The check reads the rules file and counts the rules. It finds the five
alerts from the file above.

```bash
promtool check rules gpu-alerts.rules.yml
```

<!-- gate: output -->
```text
Checking gpu-alerts.rules.yml
  SUCCESS: 5 rules found

```

#### Step 3: the seven unit tests

The first command lists the test names, and the second runs the tests. The
test file is [`gpu-alerts.test.yaml`][tests].

```bash
grep -E '^  - name:' gpu-alerts.test.yaml | cut -c1-110
promtool test rules gpu-alerts.test.yaml
```

<!-- gate: output -->
```text
  - name: a fatal Xid on one GPU fires once it has held for a minute
  - name: Xid 13, 31 and 43 are application faults and 63 is a deferred reset, so none page
  - name: one double-bit ECC error fires, and resolves after the window
  - name: a GPU above 85 C fires only after ten minutes
  - name: a GPU that drops out of the exporter's series is reported against the node
  - name: no series at all on nodes that advertise GPUs is its own alert
  - name: a node whose series are all gone is reported while another node still reports
Processing test file: gpu-alerts.test.yaml
  SUCCESS


check: the seven unit tests pass: ok
```

Each test pins one behaviour of the rules. The first one checks that
`GPUXidFatal` waits its minute. The second checks that the application
faults 13, 31 and 43 and the deferred reset 63 never reach the pager. The
third checks that one double-bit ECC error fires, then resolves once the 15
minute window passes. The fourth checks the ten-minute hold on heat. The last
three check the alerts for a GPU that goes missing: one GPU on a node, a whole
node with no series while another node still reports, and no series from any
node.

#### Step 4: deliberate: a test that expects Xid 31 to page

A test file that cannot fail proves nothing, so this step runs a test with a
wrong expectation and checks that it fails the run. The test is
`wrong.test.yaml`, which the script writes. It feeds the rules an Xid of 31
and expects `GPUXidFatal` to fire, against the rule's own design:

```yaml
rule_files:
  - gpu-alerts.rules.yml
tests:
  - name: wrong on purpose, Xid 31 does not page
    interval: 1m
    input_series:
      - series: 'DCGM_FI_DEV_XID_ERROR{gpu="0",hostname="gpu-a"}'
        values: '31x10'
    alert_rule_test:
      - eval_time: 5m
        alertname: GPUXidFatal
        exp_alerts:
          - exp_labels: {severity: critical, gpu: "0", hostname: gpu-a}
```

The exit status is 1, and the lab expects that.

```bash
promtool test rules wrong.test.yaml 2>&1 | head -n 8; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
Processing test file: wrong.test.yaml
  FAILED:
    name: wrong on purpose, Xid 31 does not page,
    alertname: GPUXidFatal, time: 5m, 
        exp:[
            0:
              Labels:{alertname="GPUXidFatal", gpu="0", hostname="gpu-a", severity="critical"}
              Annotations:{}
exit=1
```

### Part 2: a stub DCGM exporter in a restricted namespace

Part 2 builds the cluster and runs the stub. The cluster has one control-plane
node and one worker. The stub runs unchanged in a restricted namespace.

The script writes four manifests in this part, and each is shown where it is
used: the kind config in step 5, the Namespaces and their default-deny
policy in step 6, the throwaway `scraper` Pod in step 9, and the GPU
workload in step 11. A Pod that differs from a shown template only in name,
label or command (`stranger`) is written by the script, in the function
`scraper` of `labs/12-12.sh`; the chapter shows the difference. The stub is a
file in the repository, [`dcgm-exporter-stub.yaml`][stub], and step 8 applies
it as it is.

#### Step 5: kind create, with etcd's fsync off

The script creates the cluster `p12-12-gpu` from `kind.yaml`. The cluster
uses the guide's Pod Security admission configuration, which makes `restricted`
the default for every namespace, and sets etcd's `unsafe-no-fsync` flag. The
file is below. `WORKDIR` stands for the script's temporary work directory,
where it copied the admission configuration. The control-plane node mounts
that file and points the API server at it. Both nodes use the node image
pinned by digest.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p12-12-gpu
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: WORKDIR/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
  - role: worker
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
```

The create command prints the error lines when the cluster does not report
success, so a failure does not stay hidden.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s > kind-create.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind-create.log; grep -q 'Set kubectl context' kind-create.log || grep -iE '✗|error|fail|timed out|unhealthy' kind-create.log | cut -c1-240 | head -n 12
```

<!-- gate: output -->
```text
Creating cluster "p12-12-gpu" ...
Set kubectl context to "kind-p12-12-gpu"
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                       STATUS   ROLES           AGE   VERSION
p12-12-gpu-control-plane   Ready    control-plane   76s   v1.37.0
p12-12-gpu-worker          Ready    <none>          64s   v1.37.0
```

#### Step 6: four namespaces, each with a default-deny policy

Two stay restricted, and two are privileged for one component each. Each
privileged namespace holds one component that the restricted level does not
allow. The [Pod Security Standards][pss] forbid `hostPath` volumes at the
Baseline level, and `restricted` keeps that rule.

- `p12-12-gpu` is restricted. It holds the stub and the GPU workload.
- `p12-12-net` is restricted, as the GPU namespace is. It holds no privileged
  component.
- `p12-12-npd` is privileged for node-problem-detector. The detector reads a
  log file on the node, which needs a host path.
- `p12-12-multus` is privileged for Multus. Its DaemonSet is privileged, uses
  `hostNetwork` and mounts host paths.

The script writes all four from one template. A restricted one is
`p12-12-gpu`, and `p12-12-net` is the same with its own name:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-12-gpu
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

These are the two privileged ones. Only `enforce` is relaxed. `audit` and
`warn` stay at `restricted`, so every apply into them still prints what the
restricted level would have said. Both privileged levels are recorded in
`security/namespace-exceptions.yaml`, with a reason and an expiry.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-12-npd
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-12-multus
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

```bash
kubectl apply -f namespaces.yaml
kubectl get ns "$GPU" "$NET" "$NPDNS" "$MULTUS" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
namespace/p12-12-gpu created
namespace/p12-12-net created
namespace/p12-12-npd created
namespace/p12-12-multus created
```

<!-- gate: output -->
```text
NAME            STATUS   AGE   ENFORCE
p12-12-gpu      Active   0s    restricted
p12-12-net      Active   0s    restricted
p12-12-npd      Active   0s    privileged
p12-12-multus   Active   0s    privileged
```

Each namespace also gets a default-deny ingress policy, so no Pod accepts
traffic that a later policy has not allowed. The script writes the same policy
into all four namespaces. This is the one for `p12-12-gpu`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p12-12-gpu}
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

```bash
kubectl apply -f default-deny.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/default-deny-ingress created
```

One line per namespace, four in all.

The allows come with the workloads that need them: the stub's own policy in
step 8, and a policy for the two ranks in step 26. The privileged namespaces
have no ingress to allow, because NPD serves nothing and the Multus DaemonSet
uses the host network, which a NetworkPolicy does not select.

#### Step 7: the worker advertises two GPUs it does not have

Kubernetes treats a GPU as an extended resource. A node advertises one by a
status patch on `/status/capacity/<domain>~1<name>`, and nothing checks that
the hardware is there. This step patches two GPUs onto the worker, then sets
the label that nodes with a GPU carry.

```bash
kubectl patch node "$W" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' >/dev/null
kubectl label node "$W" nvidia.com/gpu.present=true
```

<!-- gate: output -->
```text
node/p12-12-gpu-worker labeled
```

```bash
kubectl get node "$W" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'
```

<!-- gate: output -->
```text
2
```

The patch follows the [extended resource guide][ext]. The
`nvidia.com/gpu.present` label is the one the
[GPU Operator's upgrade page][gpuop] selects on. The label here is set by
hand, because the cluster has no GPU Operator.

#### Step 8: the DCGM exporter stub, unchanged, in a restricted namespace

The stub is the file linked above, and the step applies it as written. It has
its own ServiceAccount with no token mounted, a ConfigMap of metrics, a
DaemonSet that selects nodes labelled `nvidia.com/gpu.present`, a Service and
a NetworkPolicy that adds the one allow the default-deny policy of step 6
leaves out. Its image is pinned by digest and it carries the baseline, so
it runs in a `restricted` namespace without a warning. The NetworkPolicy lets
only Pods labelled `app.kubernetes.io/component: metrics-scraper` reach port
9400, which step 10 tests.

```bash
kubectl -n "$GPU" apply -f "$EX/dcgm-exporter-stub.yaml"
kubectl -n "$GPU" rollout status daemonset/dcgm-exporter-stub --timeout=240s
kubectl -n "$GPU" get pods -l app.kubernetes.io/name=dcgm-exporter-stub -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
serviceaccount/dcgm-exporter-stub created
configmap/dcgm-exporter-stub created
daemonset.apps/dcgm-exporter-stub created
service/dcgm-exporter created
networkpolicy.networking.k8s.io/dcgm-exporter-stub created
```

<!-- gate: output -->
```text
Waiting for daemon set "dcgm-exporter-stub" rollout to finish: 0 of 1 updated pods are available...
daemon set "dcgm-exporter-stub" successfully rolled out
```

<!-- gate: output -->
```text
NAME                       STATUS    NODE
dcgm-exporter-stub-dvhdd   Running   p12-12-gpu-worker
```

The rollout waits up to 240 s. On a loaded host that wait can time out, and
the Pods then come up after it. That is a known flake on a loaded host, not a
bug in the stub. If the wait times out, check the host load before you change
the manifest.

#### Step 9: scrape the stub, lint the exposition, check the rule names

The script creates a Pod named `scraper` with the scraper label. It is the
trainer's shape from step 11, a busybox container that sleeps, with the
baseline in full:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: scraper
  namespace: p12-12-gpu
  labels:
    app.kubernetes.io/component: metrics-scraper
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      # busybox 1.36, pinned by digest
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

The first command scrapes the stub from that Pod and counts the DCGM series.

```bash
kubectl -n "$GPU" exec scraper -- wget -qO- -T 5 http://dcgm-exporter:9400/metrics > scrape.txt; grep -c '^DCGM_' scrape.txt
```

<!-- gate: output -->
```text
16
```

The next command shows the XID and temperature series, with the labels cut
down to the GPU index and the hostname.

```bash
grep -E '^DCGM_FI_DEV_(XID_ERROR|GPU_TEMP_CELSIUS)\{' scrape.txt | sed -E 's/\{gpu="([0-9])".*hostname="([^"]*)"\}/{gpu="\1",hostname="\2"}/'
```

<!-- gate: output -->
```text
DCGM_FI_DEV_GPU_TEMP_CELSIUS{gpu="0",hostname="p12-12-gpu-worker"} 54
DCGM_FI_DEV_GPU_TEMP_CELSIUS{gpu="1",hostname="p12-12-gpu-worker"} 61
DCGM_FI_DEV_XID_ERROR{gpu="0",hostname="p12-12-gpu-worker"} 0
DCGM_FI_DEV_XID_ERROR{gpu="1",hostname="p12-12-gpu-worker"} 0
```

The lint runs promtool's metric check on the exposition.

```bash
promtool check metrics < scrape.txt 2>&1 | sed -E 's/^[A-Za-z_]+ //' | sort | uniq -c
```

<!-- gate: output -->
```text
      2 counter metrics should have "_total" suffix
     16 label names should be written in 'snake_case' not 'camelCase'
```

The lint prints naming warnings, not errors: two counters without a
lower-case `_total` suffix, and 16 label names that are not snake_case. The
stub copies the exporter's own names, so the warnings stay in the output as
the tool printed them.

The last check reads every `DCGM_` name in the rules file and confirms that
the stub serves it.

```bash
for m in $(grep -o 'DCGM_[A-Z_]*' gpu-alerts.rules.yml | sort -u); do grep -q "^$m{" scrape.txt && echo "served: $m" || echo "NOT served: $m"; done
```

<!-- gate: output -->
```text
served: DCGM_FI_DEV_ECC_DBE_VOL_TOTAL
served: DCGM_FI_DEV_GPU_TEMP_CELSIUS
served: DCGM_FI_DEV_XID_ERROR
```

The stub serves the ECC counter as well, even though the shipped default
counters file leaves it opt-in. The stub is a test double, so the rule has
something to match. A real exporter needs that counter enabled first.

#### Step 10: deliberate: the same scrape from a Pod without the scraper label

The script creates a Pod named `stranger`. It is the `scraper` above with
the name `stranger` and the label value `other` in place of `metrics-scraper`,
so it has no scraper label. Its request to the stub times out under the
NetworkPolicy that step 8 applies.

```bash
kubectl -n "$GPU" exec stranger -- wget -qO- -T 5 http://dcgm-exporter:9400/metrics 2>&1 | head -n 2; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
wget: download timed out
command terminated with exit code 1
exit=1
```

#### Step 10b: a fault through the stub

This step edits the stub's ConfigMap and sets the Xid of GPU 1 to 79, the code
for a GPU that has fallen off the bus. The next scrape carries the fault. The
command rewrites the metrics file in the ConfigMap with a short Python
one-liner and replaces the object.

```bash
kubectl -n "$GPU" get configmap dcgm-exporter-stub -o json | python3 -c 'import json,re,sys; d=json.load(sys.stdin); d["data"]["metrics.txt"]=re.sub(r"(DCGM_FI_DEV_XID_ERROR\{gpu=\"1\"[^\n]*\}) 0", r"\1 79", d["data"]["metrics.txt"]); json.dump(d, sys.stdout)' | kubectl replace -f -
```

<!-- gate: output -->
```text
configmap/dcgm-exporter-stub replaced

the scrape carried Xid 79 after about 40 seconds (the kubelet refreshes mounted ConfigMaps on its sync period)

check: the stub served the fault: ok
```

The kubelet refreshes a mounted ConfigMap on its sync period, so the new
value reaches the stub's files after a delay. The lab measured about 40
seconds.

#### Step 11: the GPU workload

The script applies a Deployment named `trainer` with two Pods. Each asks for
one GPU, in `limits`, which is the field an extended resource uses (the
request then defaults to the same value). Both fit on the one worker, because
the worker advertises two. The container is `sleep`: the Deployment stands in
for a training job, and it carries the baseline in full.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: trainer
  namespace: p12-12-gpu
spec:
  replicas: 2
  selector:
    matchLabels: {app: trainer}
  template:
    metadata:
      labels: {app: trainer}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # busybox 1.36, pinned by digest
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi, nvidia.com/gpu: 1}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

```bash
kubectl apply -f trainer.yaml
kubectl -n "$GPU" rollout status deployment/trainer --timeout=120s
kubectl -n "$GPU" get pods -l app=trainer -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl describe node "$W" | grep -E '^ +nvidia.com/gpu( |:)' | tr -s ' '
```

<!-- gate: output -->
```text
deployment.apps/trainer created
Waiting for deployment "trainer" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "trainer" rollout to finish: 1 of 2 updated replicas are available...
deployment "trainer" successfully rolled out
```

<!-- gate: output -->
```text
NAME                       STATUS    NODE
trainer-74588df65b-78jsk   Running   p12-12-gpu-worker
trainer-74588df65b-rq9cq   Running   p12-12-gpu-worker
```

<!-- gate: output -->
```text
 nvidia.com/gpu: 2
 nvidia.com/gpu: 2
 nvidia.com/gpu 2 2
```

The describe output shows the worker's capacity and allocatable counts, and
the allocated total of 2. The scheduler counts the GPUs the worker advertises,
not the ones it has, so the lab can place both Pods on the one worker.

### Part 3: node health, from a log line to a drained node

A GPU that fails rarely reports itself as a Kubernetes problem. The driver
writes an Xid message to the kernel log, the GPU stops answering, and the
Pods on that node keep asking for it. This part turns one log line into a
node condition, a taint, a drain and a ticket, and then back again. It is
steps 12 to 20 of the lab.

The detector is node-problem-detector (NPD). [08.03][p08-03-npd] installs it
with its default kernel monitor, which reads `/dev/kmsg`, and explains what NPD
reports: a permanent problem becomes a node condition, which stays until
something clears it, and a temporary problem becomes an Event on the Node
([NPD README][npd-readme]). NPD only reports. It does not taint, cordon or
repair a node, so something else has to act on what it reports. This part
adds a monitor of its own and the loop that acts.

The system log monitor is started with `--config.system-log-monitor`, which
takes one or more config file paths. Each file starts its own monitor. The
config names a plugin, here `filelog`, and the `logPath` to read, then lists
its `rules`. Each rule has a `type` of `temporary` or `permanent`, a `reason`
and a `pattern` that matches the log line. A permanent rule also names the
condition it sets, and each condition is declared once in `conditions` with
the state it starts in.

The lab's monitor reads a file on the worker, `/var/log/gpu-fake/kern.log`,
not the kernel log itself, and the lines have the same shape as kernel Xid
lines. Its rules treat Xid 13, 31 and 43 as temporary, which makes an Event, and
94 as a temporary rule of its own (`GPUContainedMemoryXid`), because the
catalog asks for an application restart and a GPU reset when convenient. They
treat 79, 48, 95, 64, 119 and 120 as permanent, which sets the `GPUFatalXid`
condition, with a reason for each group (`XidGPUOffBus`, `XidMemoryError`,
`XidRowRemapFailure` and `XidGSPError`). These are the same six codes the
`GPUXidFatal` alert pages on. The lab tests 79 and 31. It does not write the
others.

The manifests of this part are shown where they are used: the NPD manifest
here in full, the remediation RBAC in step 17, the ticket (a ConfigMap that
the script's last command creates) in step 18, and the Pods of lab Part 4 in
step 21.

#### Step 12 (deliberate): the DaemonSet against a restricted namespace

The NPD manifest, `npd.yaml`, holds a ServiceAccount, a ClusterRoleBinding to
the built-in `system:node-problem-detector` ClusterRole, the monitor's
ConfigMap and the DaemonSet. The script writes it with the namespace as a
variable, and this is the file with the namespace filled in. The image is the
v1.37.0 release pinned by digest, and the image runs as root by default, so
the DaemonSet sets a numeric non-root user, a read-only root filesystem and
no capabilities. It reads the log through one read-only `hostPath` volume, and
it tolerates the `gpu.example.com/unhealthy` taint, so that its Pod can come
back on the node after the taint is set (step 20).

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: node-problem-detector
  namespace: p12-12-npd
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p12-12-npd
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:node-problem-detector
subjects:
  - kind: ServiceAccount
    name: node-problem-detector
    namespace: p12-12-npd
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: gpu-xid-monitor
  namespace: p12-12-npd
data:
  gpu-xid-monitor.json: |
    {
      "plugin": "filelog",
      "pluginConfig": {
        "timestamp": "^.{15}",
        "message": "kernel: \\[.*\\] (.*)",
        "timestampFormat": "Jan _2 15:04:05"
      },
      "logPath": "/var/log/gpu-fake/kern.log",
      "lookback": "5m",
      "bufferSize": 10,
      "source": "gpu-xid-monitor",
      "conditions": [
        {"type": "GPUFatalXid", "reason": "NoFatalXid", "message": "no fatal Xid in the kernel log"}
      ],
      "rules": [
        {"type": "temporary", "reason": "GPUApplicationXid", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): (13|31|43),.*"},
        {"type": "temporary", "reason": "GPUContainedMemoryXid", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): 94,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGPUOffBus", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): 79,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidMemoryError", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): (48|95),.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidRowRemapFailure", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): 64,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGSPError", "pattern": "NVRM: Xid \\((PCI:)?[0-9a-fA-F:.]+\\): (119|120),.*"}
      ]
    }
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-problem-detector
  namespace: p12-12-npd
spec:
  selector:
    matchLabels: {app: node-problem-detector}
  template:
    metadata:
      labels: {app: node-problem-detector}
    spec:
      serviceAccountName: node-problem-detector
      automountServiceAccountToken: true # NPD writes conditions and Events
      nodeSelector:
        nvidia.com/gpu.present: "true"
      tolerations:
        - {key: gpu.example.com/unhealthy, operator: Exists, effect: NoSchedule}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: node-problem-detector
          # registry.k8s.io node-problem-detector v1.37.0, pinned by digest
          image: registry.k8s.io/node-problem-detector/node-problem-detector@sha256:a222c1bc31efe64a5698e8ba4ac7acf7f09f065eb2fbfb5c436488439decd69a
          args: ["--logtostderr", "--config.system-log-monitor=/custom/gpu-xid-monitor.json"]
          env:
            - name: NODE_NAME
              valueFrom: {fieldRef: {fieldPath: spec.nodeName}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 96Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: monitor, mountPath: /custom, readOnly: true}
            - {name: gpulog, mountPath: /var/log/gpu-fake, readOnly: true}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: monitor
          configMap: {name: gpu-xid-monitor}
        - name: gpulog
          hostPath: {path: /var/log/gpu-fake, type: Directory}
```

Before the real apply, the lab asks the API server what a restricted
namespace would say. It dry-runs the same file with the namespace changed to
the restricted GPU namespace, and keeps only the warnings.

```bash
sed "s/namespace: $NPDNS/namespace: $GPU/" npd.yaml | kubectl apply --dry-run=server -f - 2>&1 | grep 'would violate' | cut -c1-200
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "gpulog" uses restricted volume type "hostPath")
```

The warning is the point of the step, and it names one thing only: the
`hostPath` volume. Everything else in the DaemonSet already meets the
baseline. The Pod Security Standards forbid `hostPath` at the Baseline level,
so the restricted level does too ([Pod Security Standards][pss]). For a
workload resource such as a DaemonSet the API server only warns, and the Pods
it makes would be refused.

So NPD runs in its own privileged namespace. The privileged level is the
lowest one that allows the `hostPath` volume, and the namespace holds that one
component. The exception is a line in `security/namespace-exceptions.yaml`
with its reason and its expiry, and [05.09][p05-09] describes the registry.

#### Step 13: the fake kernel log, then NPD in the privileged namespace

The lab makes an empty log file on the worker, and then applies the manifest
from step 12 in the privileged namespace. A kind node is a container, so the
script reaches into it with `docker exec`:

```bash
docker exec "$W" sh -c 'mkdir -p /var/log/gpu-fake && : > /var/log/gpu-fake/kern.log && chmod 755 /var/log/gpu-fake && chmod 644 /var/log/gpu-fake/kern.log'
```

```bash
kubectl apply -f npd.yaml
kubectl -n "$NPDNS" rollout status daemonset/node-problem-detector --timeout=420s
kubectl -n "$NPDNS" get pod -l app=node-problem-detector -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
```

<!-- gate: output -->
```text
serviceaccount/node-problem-detector created
clusterrolebinding.rbac.authorization.k8s.io/p12-12-npd created
configmap/gpu-xid-monitor created
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "gpulog" uses restricted volume type "hostPath")
daemonset.apps/node-problem-detector created
Waiting for daemon set "node-problem-detector" rollout to finish: 0 of 1 updated pods are available...
daemon set "node-problem-detector" successfully rolled out
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}
```

The same warning from step 12 appears on apply, because the namespace's `warn`
mode is still `restricted`. It is a warning, not a rejection: `enforce` is
`privileged` here, so the DaemonSet's Pod is admitted. The last line is the
container's security context read back from the running Pod. The container
holds none of the privilege the namespace allows: `allowPrivilegeEscalation:
false` stops a process gaining more privilege than its parent, `drop: ["ALL"]`
removes every Linux capability, and `readOnlyRootFilesystem: true` stops
writes to the image's filesystem. The namespace's level is for the volume
alone.

NPD has its own ServiceAccount and the built-in ClusterRole it needs. Step 17
gives the remediation script a separate identity, so that the detector, which
only reports, cannot taint a node.

#### Step 14: the condition NPD starts with

`cond` is a shell function in the lab script, not a kubectl command. It prints
the worker's `GPUFatalXid` condition from the Node's `status.conditions`:

```bash
cond() { kubectl get node "$W" -o jsonpath='{range .status.conditions[?(@.type=="GPUFatalXid")]}{.type}={.status} reason={.reason}{"\n"}  message: {.message}{"\n"}{end}'; }
cond
```

<!-- gate: output -->
```text
GPUFatalXid=False reason=NoFatalXid
  message: no fatal Xid in the kernel log
```

The condition starts False. The monitor has seen no fatal line yet.

#### Step 15: an application Xid (31) becomes an Event

The lab writes an application-level fault into the fake log: Xid 31, a GPU
memory page fault. The catalog lists 31 as usually an application fault, so
the GPU itself is not the first suspect. NPD reports temporary problems as
Events, so the line becomes an Event and not a condition. The script's `xid`
function writes one line in the kernel's shape to the file in the worker, with
a timestamp from `date`:

```bash
xid() { printf '%s gpu-worker kernel: [ 4242.123456] %s\n' "$(date -u '+%b %e %H:%M:%S')" "$1" | docker exec -i "$W" sh -c 'cat >> /var/log/gpu-fake/kern.log'; }
xid "NVRM: Xid (PCI:0000:86:00): 31, pid=4242, name=python, Ch 00000008, MMU Fault"
```

Then the Events and the condition are read back:

```bash
kubectl get events -A --field-selector reason=GPUApplicationXid -o custom-columns=REASON:.reason,SOURCE:.source.component,KIND:.involvedObject.kind,MESSAGE:.message
```

<!-- gate: output -->
```text
REASON              SOURCE            KIND   MESSAGE
GPUApplicationXid   gpu-xid-monitor   Node   NVRM: Xid (PCI:0000:86:00): 31, pid=4242, name=python, Ch 00000008, MMU Fault
```

<!-- gate: output -->
```text
GPUFatalXid=False reason=NoFatalXid
  message: no fatal Xid in the kernel log
```

The Event carries the Xid text and the process name, which is what you need
to start on the application. The condition did not change.

#### Step 16: a fatal Xid (79) is written: the condition turns True

This is the deliberate fault for the rest of the part. The lab writes Xid
79, which the catalog describes as the GPU having fallen off the bus, to the
fake log with the same `xid` function, waits for the condition to turn, and
reads the log and the condition back.

```bash
xid "NVRM: Xid (PCI:0000:86:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus."
```

```bash
docker exec "$W" cat /var/log/gpu-fake/kern.log
cond
kubectl get nodes
```

<!-- gate: output -->
```text
Dec 15 18:22:49 gpu-worker kernel: [ 4242.123456] NVRM: Xid (PCI:0000:86:00): 31, pid=4242, name=python, Ch 00000008, MMU Fault
Dec 15 18:22:52 gpu-worker kernel: [ 4242.123456] NVRM: Xid (PCI:0000:86:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus.
```

<!-- gate: output -->
```text
GPUFatalXid=True reason=XidGPUOffBus
  message: NVRM: Xid (PCI:0000:86:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus.
```

<!-- gate: output -->
```text
NAME                       STATUS   ROLES           AGE     VERSION
p12-12-gpu-control-plane   Ready    control-plane   5m34s   v1.37.0
p12-12-gpu-worker          Ready    <none>          5m22s   v1.37.0
```

The last output is the lesson of this step. The condition says the GPU is
gone, and the node is still `Ready`, because the kubelet reports readiness and
knows nothing of the GPU. Without NPD and something that reads its condition,
the scheduler would go on placing GPU Pods here. The monitor's pattern list
also matches the Xid 119 (GSP RPC timeout) and 120 (GSP error) lines. The lab
does not write those, or 48, 64, 94 or 95, one by one.

The lab writes a file, not the kernel log. So this step proves the matching
and the condition. It does not prove the path from the driver to the kernel
log. On a real node the Xid line is in the kernel log buffer: the journal, or
`/var/log/messages` or `/var/log/syslog`, where you grep for `NVRM: Xid`.

#### Step 17: the remediation controller is a stand-in: its permissions first

The remediation controller in this part is a stand-in: a shell script named
`remediate.sh` (step 18);
[11.19](../11-advanced-production-patterns/19-a-node-repair-controller.md)
builds a real one. It runs as a ServiceAccount named
`remediator`, and `$AS` holds that identity in the form `--as` takes. The
lab never runs a Pod as it, so the ServiceAccount mounts no token.

The RBAC is the least that one pass needs. The ClusterRole is cluster-wide
because nodes are cluster-scoped and an eviction can be for a Pod in any
namespace. The tickets are ConfigMaps, so their Role is namespaced:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: remediator
  namespace: p12-12-gpu
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p12-12-remediator
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, patch]}
  - {apiGroups: [""], resources: [pods], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [apps], resources: [daemonsets], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p12-12-remediator
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p12-12-remediator
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: p12-12-gpu}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: remediator-tickets
  namespace: p12-12-gpu
rules:
  - {apiGroups: [""], resources: [configmaps], verbs: [create, get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: remediator-tickets
  namespace: p12-12-gpu
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: remediator-tickets
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: p12-12-gpu}
```

RBAC cannot narrow `patch` on nodes to the taints field, so this identity can
patch any node field. That is a limit of the stand-in, and a real controller
would add an admission policy or a narrower design. Before the script runs,
the lab asks the API server whether the identity may do five things, three of
which it must be refused:

```bash
printf 'patch nodes: ';            kubectl auth can-i patch nodes --as="$AS"
printf 'evict a Pod: ';            kubectl auth can-i create pods --subresource=eviction -n "$GPU" --as="$AS"
printf 'delete nodes: ';           kubectl auth can-i delete nodes --as="$AS"
printf 'read Secrets: ';           kubectl auth can-i get secrets -n "$GPU" --as="$AS"
printf 'create Pods: ';            kubectl auth can-i create pods -n "$GPU" --as="$AS"
```

<!-- gate: output -->
```text
patch nodes: Warning: resource 'nodes' is not namespace scoped

yes
evict a Pod: yes
delete nodes: Warning: resource 'nodes' is not namespace scoped

no
read Secrets: no
create Pods: no
```

The identity may patch nodes and create evictions, which is what a taint and
a drain need. It may not delete nodes, read Secrets or create Pods, so a
stolen token for this identity cannot read credentials or start a workload. The
`not namespace scoped` warning only says that nodes are cluster-scoped. This
is the deliberate part of the step: three of the five answers are `no`.

#### Step 18: one pass of the remediation script: taint, drain, ticket

One pass of `remediate.sh` runs against the worker. It reads the condition,
taints the node with `gpu.example.com/unhealthy`, drains it, and opens a
ticket. The ticket is a ConfigMap in the GPU namespace. It stands in for a
real ticketing system. Every `kubectl` call in the script runs `--as` the
remediator, so the RBAC above is what the script really has:

```bash
NODE=$1; K="kubectl --as=$AS"
state=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].status}')
[ "$state" = True ] || { echo "$NODE: GPUFatalXid is $state; nothing to do"; exit 0; }
reason=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].reason}')
echo "$NODE: GPUFatalXid is True ($reason)"
$K taint node "$NODE" "gpu.example.com/unhealthy=$reason:NoSchedule" --overwrite
$K drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=120s
case "$reason" in
  XidGPUOffBus)       action="GPU fell off the bus: replace or reset, then uncordon" ;;
  XidMemoryError)     action="GPU memory error: follow the Xid catalog (usually a GPU reset), then uncordon" ;;
  XidRowRemapFailure) action="row remap failed: reset the GPU and contact support, then uncordon" ;;
  XidGSPError)        action="GSP error: reset the GPU as the Xid catalog says, then uncordon" ;;
  *)                  action="read the Xid catalog entry for this reason, repair or reset, then uncordon" ;;
esac
$K -n "$GPU" create configmap "ticket-$NODE" --from-literal=node="$NODE" --from-literal=reason="$reason" --from-literal=action="$action"
```

The ticket's action follows the reason, because each group of codes has a
different repair in the catalog. The lab only exercises the first branch, for
Xid 79.

The lab runs it once:

```bash
AS=$AS GPU=$GPU bash remediate.sh "$W"
```

<!-- gate: output -->
```text
p12-12-gpu-worker: GPUFatalXid is True (XidGPUOffBus)
node/p12-12-gpu-worker modified
node/p12-12-gpu-worker cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/kindnet-7vl66, kube-system/kube-proxy-55zlz, p12-12-gpu/dcgm-exporter-stub-dvhdd, p12-12-npd/node-problem-detector-qwl9p
evicting pod p12-12-gpu/trainer-74588df65b-rq9cq
evicting pod p12-12-gpu/trainer-74588df65b-78jsk
pod/trainer-74588df65b-78jsk evicted
pod/trainer-74588df65b-rq9cq evicted
node/p12-12-gpu-worker drained
configmap/ticket-p12-12-gpu-worker created
```

The first line of output reports the condition the script found. It then
cordons and drains the node. Drain evicts Pods through the eviction API, so
it respects PodDisruptionBudgets ([safely drain a node][drain]). The warning
line is `--ignore-daemonsets` at work: DaemonSet Pods belong on the node, so
the network Pods, the DCGM stub and NPD itself stay where they are. The lab
has no PodDisruptionBudget, and a real GPU workload should have one.

The lab checks the taint and the ticket:

```bash
kubectl get node "$W" -o jsonpath='{.spec.taints}{"\n"}'
kubectl -n "$GPU" get configmap "ticket-$W" -o jsonpath='{.data}{"\n"}'
```

<!-- gate: output -->
```text
[{"effect":"NoSchedule","key":"gpu.example.com/unhealthy","value":"XidGPUOffBus"},{"effect":"NoSchedule","key":"node.kubernetes.io/unschedulable","timeAdded":"2026-12-15T18:22:57Z"}]
{"action":"GPU fell off the bus: replace or reset, then uncordon","node":"p12-12-gpu-worker","reason":"XidGPUOffBus"}
```

There are two taints. The custom one, `gpu.example.com/unhealthy`, carries
the reason as its value. The second is the built-in
`node.kubernetes.io/unschedulable`, which the cordon adds. Both have the
`NoSchedule` effect, so they stop new Pods from landing on the node. They do
not remove Pods that are already running. The drain did that job. A
`NoExecute` taint would evict Pods that do not tolerate it
([taints and tolerations][taint]). The custom taint also outlives a careless
`kubectl uncordon`: the node stays closed to GPU Pods until someone removes the
taint on purpose, and step 20 does.

The ticket names the action a person must take: for Xid 79, replace or reset
the GPU, then uncordon. The script does not do that work. It only records it.

#### Step 19: the drained GPU Pods go Pending: the capacity lesson

The trainer Pods were evicted, and they have nowhere to go. Check where they
are:

```bash
kubectl -n "$GPU" get pods -l app=trainer
kubectl -n "$GPU" get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message --no-headers | sort -u | head -n 1 | cut -c1-230
kubectl -n "$GPU" get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
NAME                       READY   STATUS    RESTARTS   AGE
trainer-74588df65b-jwks2   0/1     Pending   0          10s
trainer-74588df65b-qh9zg   0/1     Pending   0          10s
```

<!-- gate: output -->
```text
0/2 nodes are available: 1 node(s) had untolerated taint(s), 1 node(s) were unschedulable. preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

<!-- gate: output -->
```text
NAME                       STATUS    NODE
dcgm-exporter-stub-dvhdd   Running   p12-12-gpu-worker
trainer-74588df65b-jwks2   Pending   <none>
trainer-74588df65b-qh9zg   Pending   <none>
```

The scheduler says `0/2 nodes are available: 1 node(s) had untolerated
taint(s), 1 node(s) were unschedulable`. The two nodes are the control plane,
which carries its own taint, and the worker, which is now tainted and
cordoned. There is no second GPU node.

This is the capacity lesson. With one GPU node, draining it leaves the
workload with nowhere to run. A real fleet needs spare GPU nodes, or a
fault shrinks it to zero until the repair is done. Plan the spare before the
first fault, not after. The DCGM stub Pod is still Running, because the drain
ignores DaemonSet Pods.

#### Step 20: the repair is a stand-in too

The repair is also a stand-in. The lab empties the fake log, restarts NPD,
then removes the taint and uncordons the node. Emptying a file does not repair
a GPU, and a restart does not either. What the step shows is where the
condition lives. NPD holds it in its own process, not on the Node. When the
process starts, it sets every condition it declares to `False`, then rebuilds
the state from the part of the log inside the monitor's `lookback`, which is
five minutes here ([NPD v1.37.0 source][npd-logmon]; the lookback is applied
by [`GetStartTime`][npd-start]). An empty `lookback` replays nothing, and the
window never reaches back past the node's boot. So the condition reads
`True` right after the log is emptied, because the running process has not
looked again, and reads `False` after the restart. First the log is emptied:

```bash
docker exec "$W" sh -c ': > /var/log/gpu-fake/kern.log'
```

Then the lab checks the condition, restarts NPD, checks again, and reopens the
node:

```bash
cond | head -n 1
kubectl -n "$NPDNS" delete pod -l app=node-problem-detector --wait=true
cond | head -n 1
kubectl taint node "$W" gpu.example.com/unhealthy- ; kubectl uncordon "$W"
kubectl -n "$GPU" get pods -l app=trainer
```

<!-- gate: output -->
```text
GPUFatalXid=True reason=XidGPUOffBus
```

<!-- gate: output -->
```text
pod "node-problem-detector-qwl9p" deleted from p12-12-npd namespace
```

<!-- gate: output -->
```text
GPUFatalXid=False reason=NoFatalXid
```

<!-- gate: output -->
```text
node/p12-12-gpu-worker untainted
node/p12-12-gpu-worker uncordoned
```

<!-- gate: output -->
```text
NAME                       READY   STATUS    RESTARTS   AGE
trainer-74588df65b-jwks2   1/1     Running   0          49s
trainer-74588df65b-qh9zg   1/1     Running   0          49s
```

<!-- gate: output -->
```text
check: both GPU Pods are Running again: ok
```

The first check reads True, and the check after the NPD restart reads False.
The trailing `-` on the taint key removes it. The DaemonSet recreates the NPD
Pod, and the two trainer Pods are Running again.

Do not copy the order of this step to a real node. A restart of NPD more than
five minutes after a fatal Xid also reads `False`, whatever state the GPU is
in: an out-of-memory kill at the 96Mi limit, a rolling upgrade or a reboot of
the node does the same. The lab does not run that case, and the source above
is the reason to expect it. For a permanent fault, either set a `lookback`
long enough to cover the repair window, or treat the taint and the ticket as
the record, and remove the taint only after the repair is verified with a
driver reload or a reboot and a check with `nvidia-smi` or `dcgmi diag`.

The feature gate NodeLifecycleConditions is Alpha in v1.37 and off by
default. This lab does not use it. See the
[feature gates reference][gates].

### Part 4: restartPolicyRules, a retriable exit code

Part 3 handled a fault from outside the container. Part 4 handles a fault the
container itself reports, through its exit code. The application chooses the
code, and the Pod spec says what the kubelet does with it. The Pods that differ
from a shown template only in name or command (`rr-fatal`) are written by the
script, in the function `rpod` of `labs/12-12.sh`; the chapter shows the
difference.

`restartPolicyRules` is Beta since v1.35, and it is on by default under the
`ContainerRestartRules` feature gate. Each rule has an action and a
condition. The only condition that exists is `exitCodes`, with an operator
of `In` or `NotIn`. Rules are checked in order, and the first match applies.
If none matches, the container's `restartPolicy` applies. When you set
`restartPolicyRules`, you must also set the container's `restartPolicy`.

The `Restart` action restarts the same container in place. The
`RestartAllContainers` action is an in-place Pod restart. It is Beta since
v1.36, under `RestartAllContainersOnContainerExits`, which depends
on `ContainerRestartRules` and `NodeDeclaredFeatures`. This part uses only
`Restart`. The [Pod lifecycle page][lifecycle] has the rules in full, and the
[feature gates reference][gates] has the gate versions.

The shape is the container-level fields below. The script writes two Pods
from one template that differ only in the command, and the first is shown in
full. `rr-retriable` touches a marker file on its first run and exits 42, and
on the rerun it finds the marker and exits 0. `rr-fatal` is the same Pod with
the name `rr-fatal` and the command `["sh", "-c", "echo fatal; exit 1"]`.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: rr-retriable
  namespace: p12-12-gpu
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      # busybox 1.36, pinned by digest
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sh", "-c", "if [ -e /tmp/seen ]; then echo second run; exit 0; fi; touch /tmp/seen; echo first run; exit 42"]
      restartPolicy: Never
      restartPolicyRules:
        - action: Restart
          exitCodes: {operator: In, values: [42]}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

The container's `restartPolicy` is `Never`, so the default is to stay down,
and the one rule says: on exit code 42, restart in place. The `/tmp` marker
survives the restart because the restart reuses the Pod's `emptyDir`.

#### Step 21: exit 42 restarts the container in place; exit 1 does not

The lab applies both Pods and waits for them to finish. `rr-retriable` exits
with code 42, which its rule lists as retriable. `rr-fatal` exits with code 1,
which no rule lists. Each Pod's status shows the phase and the restart count.
The first exit code and the log come from `rr-retriable`.

```bash
for p in rr-retriable rr-fatal; do kubectl -n "$GPU" get pod $p -o jsonpath='{.metadata.name} phase={.status.phase} restarts={.status.containerStatuses[0].restartCount}{"\n"}'; done
kubectl -n "$GPU" get pod rr-retriable -o jsonpath='first exit code: {.status.containerStatuses[0].lastState.terminated.exitCode}{"\n"}'
kubectl -n "$GPU" logs rr-retriable
```

<!-- gate: output -->
```text
rr-retriable phase=Succeeded restarts=1
rr-fatal phase=Failed restarts=0
first exit code: 42
second run
```

Exit 42 is a code the application uses to say "try again". The kubelet
restarts the container in place, with the same Pod, the same node and the
same name. The log shows the second run. The Pod ends in `Succeeded` with one
restart.

Exit 1 is not on the list, so the container's `restartPolicy` decides. The
Pod ends in `Failed` with no restart. That is the behaviour you want for a
real error, because a loop that restarts a broken process hides the fault.

### Part 5: a second interface, and traffic that leaves the Pod network

Until this part, the lab's Pods have had one interface, `eth0`, on the Pod
network. Multus adds extra interfaces to a Pod, next to the one the cluster's
CNI plugin makes. This part uses that to give two Pods a second interface on a
network of their own. It then runs an all-reduce between them, with gloo on
CPU, over that interface and over the Pod network, and counts the bytes on
each. Last, it shows that a default-deny NetworkPolicy does not cover the
second interface. The Pods that differ from a shown template only in name,
label or command (`rank1`, `target`, `intruder`) are written by the script, in
the function `pod` of `labs/12-12.sh`; the chapter shows the
difference.

The one manifest this part reads and does not reproduce is Multus's, which is
the project's own file (step 23). The NetworkAttachmentDefinition, the image
sources, `rank0`, the rank policy and the deltas of the two probe Pods of step
29 are shown in full.

#### Step 22: the macvlan binary on the worker

The worker is a kind node, which is a container. Its image,
`kindest/node:v1.37.0`, ships only four CNI plugins in `/opt/cni/bin`:
host-local, loopback, portmap and ptp. Check that on the worker:

```bash
docker exec "$W" ls /opt/cni/bin | tr '\n' ' '; echo
```

<!-- gate: output -->
```text
host-local loopback portmap ptp 
```

The macvlan plugin is not in that list, so the lab installs it. In step 1 the
script took the macvlan binary out of the CNI reference plugins v1.10.0
release, the tarball for the node's architecture, after checking the tarball
against its pinned SHA-256 (`ce8603d6a1bd448e...` for linux-amd64, published in
the [release][cni]). It copies the binary into the worker with `docker cp`
and makes it executable. A kind node is not a place to install things in
production. It is a way to give the lab a plugin without building an image.

```bash
docker cp bin/macvlan "$W":/opt/cni/bin/macvlan && docker exec "$W" chmod 755 /opt/cni/bin/macvlan
docker exec "$W" ls /opt/cni/bin | tr '\n' ' '; echo
```

The same listing after the copy shows `macvlan` in place:

<!-- gate: output -->
```text
host-local loopback macvlan portmap ptp 
```

#### Step 23: read the Multus manifest before you apply it

Multus ships a thin plugin and a thick one. The thick plugin runs a
multus-daemon next to a shim, so it uses more resources. Upstream recommends
the thick plugin in most environments and the thin one for resource-constrained
ones ([Multus v4.3.2 README][multus-thick], [release][multus-rel]). The lab
uses the thick plugin. The how-to for attaching networks is in the [Multus
how-to][multus-howto].

The manifest is the project's own file, `multus-daemonset-thick.yml` at the
v4.3.2 tag ([the file][multus-yml]). It is long, so the chapter does not
repeat it. The lab downloads it, checks its SHA-256 against the pin
`5e25393b382931836b48a77a085c536b133d545dc2a1254702442ea4c0f2ed73`, and stops
if the file has changed. This is the part of the chapter that matters for
security: read what a privileged DaemonSet asks for before it runs.

<!-- gate: output -->
```text
multus-daemonset-thick.yml v4.3.2: sha256 5e25393b38293183... matches the pin
```

Then it searches the file for the fields that decide what the DaemonSet can do
and for the host paths it mounts:

```bash
grep -nE 'privileged|hostNetwork|hostPID|image:|memory:' multus.yml
grep -nE -B1 'path: (/|/run|/etc/cni/net.d|/opt/cni/bin)$' multus.yml | grep -E 'path:|name:' | tr -s ' '
```

<!-- gate: output -->
```text
157:      hostNetwork: true
158:      hostPID: true
168:          image: ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick
173:              memory: "50Mi"
176:              memory: "50Mi"
178:            privileged: true
215:          image: ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick
225:              memory: "15Mi"
227:            privileged: true
237: path: /etc/cni/net.d
240: path: /opt/cni/bin
243: path: /
252: path: /run
```

Read that output before you apply the file. The DaemonSet uses the host's
network and PID namespaces. Its init container `install-multus-binary` and its
container `kube-multus` are both privileged. It mounts the host's `/` (as
`/hostroot`), and among others `/run`, `/etc/cni/net.d`, `/opt/cni/bin`,
`/var/lib/kubelet` and `/run/netns`. It has nine hostPath volumes in all; the
rest include `/var/lib/cni/multus`, `/run/k8s.cni.cncf.io` and
`/etc/cni/multus/net.d`. The grep above shows four of the paths. Its
ClusterRole grants access to the `k8s.cni.cncf.io` resources with every verb,
to pods (get, list, update and watch) and pods/status, to resourceclaims and
resourceslices in `resource.k8s.io` (get and list), and to events (create,
patch and update). The pod template also tolerates every `NoSchedule` and
`NoExecute` taint (`operator: Exists`), so the lab's
`gpu.example.com/unhealthy` taint does not keep Multus off a drained node. A
container that mounts the host's root and runs privileged can do anything the
node can do, so this is the reason the namespace is `privileged` and holds
nothing else.

The image in both containers is
`ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick`, a moving tag. The
lab replaces it with the `v4.3.2-thick` image pinned by digest,
`sha256:109b885d8752fe7a7bc3b2371750bfad6789b8b8e2d0b0820b337386ba9b93c9`
(`$MULTUS_IMAGE`), and moves the namespace from `kube-system` to its own
`p12-12-multus`, which the registry records for this one component. The edited
copy is `multus-lab.yml`:

```bash
sed -e "s#namespace: kube-system#namespace: $MULTUS#" -e "s#image: ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick#image: $MULTUS_IMAGE#" multus.yml > multus-lab.yml
```

Then the lab applies it, waits for the DaemonSet with a `480s` timeout, and
lists the worker's CNI configuration directory:

```bash
kubectl apply -f multus-lab.yml | cut -c1-170
kubectl -n "$MULTUS" rollout status daemonset/kube-multus-ds --timeout=480s
docker exec "$W" ls /etc/cni/net.d
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true), privileged (containers "install-multus-binary", "kube-multus" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (containers "install-multus-binary", "kube-multus" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers "install-multus-binary", "kube-multus" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volumes "cni", "cnibin", "hostroot", "host-run", "host-var-lib-cni-multus", "host-var-lib-kubelet", "host-run-k8s-cni-cncf-io", "host-run-netns", "multus-conf-dir" use restricted volume type "hostPath"), runAsNonRoot != true (pod or containers "install-multus-binary", "kube-multus" must set securityContext.runAsNonRoot=true), seccompProfile (pod or containers "install-multus-binary", "kube-multus" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
customresourcedefinition.apiextensions.k8s.io/network-attachment-definitions.k8s.cni.cncf.io created
clusterrole.rbac.authorization.k8s.io/multus created
clusterrolebinding.rbac.authorization.k8s.io/multus created
serviceaccount/multus created
configmap/multus-daemon-config created
daemonset.apps/kube-multus-ds created
Waiting for daemon set "kube-multus-ds" rollout to finish: 0 of 2 updated pods are available...
Waiting for daemon set "kube-multus-ds" rollout to finish: 1 of 2 updated pods are available...
daemon set "kube-multus-ds" successfully rolled out
00-multus.conf
10-kindnet.conflist
```

The warning is the cost of the `privileged` label: it lists each `restricted`
rule the DaemonSet breaks, and the lab keeps `warn` at `restricted` so that it
is printed on every apply. The warning goes to standard error, so the
`cut -c1-170` in the command, which trims the other lines, does not shorten it.

The rollout finished inside its wait in this recording, and the worker's CNI
directory now holds `00-multus.conf`, the configuration Multus installs, next
to the kindnet file. An earlier recording of this lab, with a
240 s wait, printed `error: timed out waiting for the condition` here and the
Pods came up afterwards. Another earlier run on the same host left the rank
Pods Pending at 240 s, and steps 26 to 29 failed. Those runs differed in host
load, and the manifest did not change between them. If your rollout times out,
check the host's load before you change the manifest, and raise the wait only
after that.

#### Step 24: a NetworkAttachmentDefinition for the shared network

A NetworkAttachmentDefinition is a namespaced object that names a secondary
network and holds its CNI configuration. The lab's object is `train-net`, in
the restricted namespace `p12-12-net`. Its CNI config names these choices:

- The plugin is `macvlan`, the binary installed in step 22.
- The `master` is the worker's `eth0`. Without a `master` key the plugin uses
  the interface of the default route.
- The mode is `bridge`, which is the plugin's default.
- The `ipam` block is required by the macvlan plugin. The lab uses
  `host-local` with the subnet `10.77.0.0/24` and the range 10.77.0.10 to
  10.77.0.50.

The keys are documented in the [macvlan plugin reference][macvlan].

```yaml
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: train-net
  namespace: p12-12-net
spec:
  config: |
    {"cniVersion": "1.0.0", "type": "macvlan", "master": "eth0", "mode": "bridge",
     "ipam": {"type": "host-local", "subnet": "10.77.0.0/24", "rangeStart": "10.77.0.10", "rangeEnd": "10.77.0.50"}}
```

```bash
kubectl apply -f nad.yaml
kubectl -n "$NET" get network-attachment-definitions
```

<!-- gate: output -->
```text
networkattachmentdefinition.k8s.cni.cncf.io/train-net created
NAME        AGE
train-net   0s
```

A NetworkAttachmentDefinition is not a workload, so the baseline's fields do
not apply to it. It does decide what addresses a Pod gets on a shared segment,
so treat it like any other network configuration and review it. A Pod asks for
the network with the annotation `k8s.v1.cni.cncf.io/networks`. The value
is the name of the NetworkAttachmentDefinition, and `namespace/name` and
`name@ifname` are other forms. Multus creates the extra interface and names it
`net1` by default, then writes what it did on the Pod
([how-to][multus-howto]).

#### Step 25: the all-reduce image

The lab builds the image in the script. The base is `python:3.12-slim`, pinned
by digest. Torch comes from a CPU wheel, `torch 2.15.0+cpu`, which pip
installs from requirements that pin every wheel by hash
([`12-12-requirements.txt`][reqs]). The torch wheel is 209,530,490 bytes, and
the CPU wheels are published on the [PyTorch wheel index][torch-whl]. The
image runs as the numeric user 65532.

```dockerfile
FROM python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \
 && python -c "import torch, torch.distributed as d; print('torch', torch.__version__, 'gloo', d.is_gloo_available())"
COPY allreduce.py /app/allreduce.py
USER 65532:65532
```

The job is `allreduce.py`. Each rank fills a 64 MiB tensor of float32 values
with its rank plus one, sums it across the ranks with `all_reduce`, checks the
sum, then runs 20 more all-reduces and times them. Rank 0 prints the result
and the interface variable it ran with. The ranks meet at rank 0's Pod
address on port 29500:

```python
import os, resource, time, torch, torch.distributed as dist
rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
dist.init_process_group("gloo", init_method=f"tcp://{os.environ['MASTER_ADDR']}:29500", rank=rank, world_size=world)
x = torch.full((16 * 1024 * 1024,), float(rank + 1))   # 64 MiB of float32
dist.all_reduce(x)                                       # sum over the ranks
ok = bool(torch.all(x == sum(range(1, world + 1))).item())
t0 = time.time()
for _ in range(20):
    dist.all_reduce(x)
dt = time.time() - t0
if rank == 0:
    print(f"sum ok={ok} ranks={world} GLOO_SOCKET_IFNAME={os.environ.get('GLOO_SOCKET_IFNAME', '(unset)')} 20 x 64 MiB in {dt:.1f}s")
print(f"rank {rank} peak RSS {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024} MiB")
dist.destroy_process_group()
```

On a first build, the Dockerfile's last check prints a line that names the
torch version and says gloo is available (`torch 2.15.0+cpu gloo True`). In
this recording the lab host's build cache already held every layer, so that
line did not print, and only the image size shows. Then the lab loads the
image into the worker:

```bash
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$GLOO" --format '{{.Size}} bytes'
kind load docker-image "$GLOO" --name "$CLUSTER" --nodes "$W" >/dev/null 2>&1
```

<!-- gate: output -->
```text
1403962803 bytes
```

The image is about 1.4 GB. The load command prints nothing. The check that it
worked is step 26: the rank Pods start from the image. Gloo is the
collective backend that runs on CPU. [12.04][p12-04] explains the all-reduce
itself, and a GPU job would use NCCL here.

#### Step 26: two Pods on one worker, each with eth0 and net1

First the namespace gets the allow that its default-deny policy (step 6)
leaves out. The two ranks must reach each other on the rendezvous port and on
the ports gloo picks for its data connections, so the policy admits ingress
to the rank Pods from the rank Pods, on any port. Nothing else may reach them:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: p12-12-net}
spec:
  podSelector:
    matchExpressions: [{key: app, operator: In, values: [rank0, rank1]}]
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchExpressions: [{key: app, operator: In, values: [rank0, rank1]}]
```

```bash
kubectl apply -f allow-ranks.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-ranks created
```

Then the lab runs two Pods, `rank0` and `rank1`, on the same worker. Each
carries the annotation `k8s.v1.cni.cncf.io/networks: train-net`, so each gets
`eth0` from the Pod network and `net1` from `train-net`. The Pods carry the
baseline in full. This is `rank0`, and `rank1` is the same with another name:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: rank0
  namespace: p12-12-net
  labels: {app: rank0}
  annotations:
    k8s.v1.cni.cncf.io/networks: train-net
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 2
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: p12-12/gloo:dev # built by step 25 and loaded into the worker
      command: ["sleep", "3600"]
      env: [{name: HOME, value: /tmp}, {name: PYTHONDONTWRITEBYTECODE, value: "1"}]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 50m, memory: 128Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

The image is the guide's own, built locally, so it carries a tag and no
digest. The Pod only sleeps. The lab starts the all-reduce in it by hand in
steps 27 and 28. The lab waits for both Pods to be Ready (up to 480 s, the
second wait that can run out on a loaded host), and then reads their state.
The first command lists the Pods, the second reads the
`k8s.v1.cni.cncf.io/network-status` annotation that Multus writes, with each
interface, its network and its addresses, and the third lists the interfaces
inside `rank0`:

```bash
kubectl -n "$NET" get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n "$NET" get pod rank0 -o jsonpath='{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}' | python3 -c 'import json,sys; [print(n["interface"], n["name"], n["ips"]) for n in json.load(sys.stdin)]'
kubectl -n "$NET" exec rank0 -- sh -c 'ls /sys/class/net | tr "\n" " "; echo; cat /sys/class/net/net1/address'
```

<!-- gate: output -->
```text
NAME    STATUS    NODE
rank0   Running   p12-12-gpu-worker
rank1   Running   p12-12-gpu-worker
eth0 kindnet ['10.244.1.13']
net1 p12-12-net/train-net ['10.77.0.10']
eth0 lo net1 
```

`eth0` has the Pod network's address, and `net1` has an address from the
macvlan range the NetworkAttachmentDefinition set. The third command also
prints the MAC address of `net1`, which the chapter leaves out of the output.

#### Step 27: the all-reduce over net1

The lab starts the job, `/app/allreduce.py`, in both ranks at once with
`kubectl exec`, and reads rank 0's transmit counters on both interfaces before
and after. `RANK`, `WORLD_SIZE` and `MASTER_ADDR` (rank 0's Pod address on the
Pod network) come in as environment variables. The variable
`GLOO_SOCKET_IFNAME` tells gloo which interface to use for its traffic. The
lab sets it to `net1`. These are the script's two helpers:

```bash
ctr() { kubectl -n "$NET" exec rank0 -- cat /sys/class/net/$1/statistics/tx_bytes; }
allreduce() { # allreduce IFACE: both ranks at once
  kubectl -n "$NET" exec rank1 -- env RANK=1 WORLD_SIZE=2 MASTER_ADDR="$M0" GLOO_SOCKET_IFNAME=$1 python /app/allreduce.py 2>&1 | grep -E 'peak RSS' &
  kubectl -n "$NET" exec rank0 -- env RANK=0 WORLD_SIZE=2 MASTER_ADDR="$M0" GLOO_SOCKET_IFNAME=$1 python /app/allreduce.py 2>&1 | grep -E 'sum ok|peak RSS' &
  wait
}
```

The recording prints the command as `GLOO_SOCKET_IFNAME=net1 python
/app/allreduce.py (two ranks)`, then the output:

<!-- gate: output -->
```text
rank 1 peak RSS 298 MiB
sum ok=True ranks=2 GLOO_SOCKET_IFNAME=net1 20 x 64 MiB in 2.2s
rank 0 peak RSS 299 MiB
net1 tx_bytes: 784 -> 1411347446 (+1345 MiB)
eth0 tx_bytes: 656 -> 2026 (+1 KiB)

check: the data crossed net1 (more than 400 MiB): ok
check: eth0 carried only the rendezvous (under 1 MiB): ok
```

The sum is correct on both ranks. Rank 0 sent about 1345 MiB over `net1` and
about 1 KiB over `eth0`. That is the size of 21 all-reduces of a 64 MiB tensor
(the one that checks the sum and the 20 timed ones), 1344 MiB, so each
all-reduce put about one tensor's worth of bytes on the wire from rank 0. The
1 KiB on `eth0` is the rendezvous, which uses rank 0's Pod address. Each rank
peaked at about 298 or 299 MiB of resident memory. The variable is documented
in the
[PyTorch distributed docs][torch-dist]. A comma-separated list is used
round-robin, and every process must list the same number of interfaces.

#### Step 28: the same all-reduce over the Pod network

The lab runs the same job with the variable set to `eth0`. The helper is the
same, and the counters are read the same way:

```bash
allreduce eth0
```

<!-- gate: output -->
```text
sum ok=True ranks=2 GLOO_SOCKET_IFNAME=eth0 20 x 64 MiB in 1.6s
rank 0 peak RSS 299 MiB
rank 1 peak RSS 298 MiB
net1 tx_bytes: +0 KiB
eth0 tx_bytes: +1345 MiB

check: the data crossed eth0 this time: ok
```

The same bytes now leave through `eth0`. The counter on `net1` did not move in
this run. The traffic path is set by one environment variable, and the
counters show which path it took. Anything you audit has to read the counters
for every interface the Pod has, not only `eth0`. The times, 2.2 s and 1.6 s,
come from one run on a laptop with both Pods on one worker, and the chapter
draws no conclusion from the difference: this is a test of which path the
bytes took, not of how fast either path is.

#### Step 29 (deliberate): a NetworkPolicy does not cover net1

The namespace already has its policies, and they have been in force since
before the first all-reduce: the default-deny ingress policy of step 6, which
selects every Pod and allows no ingress, and the `allow-ranks` policy of step
26, which admits only the two ranks. The all-reduce in step 28 ran over `eth0`
under them, so they let the ranks through. This step checks that they also
stop a stranger. The lab lists them:

```bash
kubectl -n "$NET" get networkpolicy
```

<!-- gate: output -->
```text
NAME                   POD-SELECTOR           AGE
allow-ranks            app in (rank0,rank1)   58s
default-deny-ingress   <none>                 15m
```

Then the lab starts two more Pods, built from the `rank0` template of step 26
with these differences and nothing else. Both carry the `train-net`
annotation, so both have a `net1`, and neither matches `allow-ranks`.

```yaml
# target: labels {app: target}
    - name: app
      image: p12-12/gloo:dev # the all-reduce image, so Python is there
      command: ["python", "-m", "http.server", "8080", "-d", "/tmp"]
# intruder: labels {app: intruder}
    - name: app
      # busybox 1.36, pinned by digest
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sleep", "3600"]
```

`target` runs Python as a web server on port 8080 (`-d /tmp` serves its
`emptyDir`), so it listens on both of its interfaces. `intruder` sleeps. The
intruder has no reason to talk to the target and no rule allows it, so it tries
each of the target's addresses in turn. This is a deliberate request that
should be refused:

```bash
echo "over eth0 (the Pod network, covered by the policy):"
kubectl -n "$NET" exec intruder -- wget -qO- -T 4 "http://$T_ETH:8080/" 2>&1 | head -n 2; echo "exit=${PIPESTATUS[0]}"
echo "over net1 (the macvlan network, not covered):"
kubectl -n "$NET" exec intruder -- wget -qO- -T 4 "http://$T_NET1:8080/" 2>&1 | head -n 3 | cut -c1-70; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
over eth0 (the Pod network, covered by the policy):
wget: download timed out
command terminated with exit code 1
exit=1
over net1 (the macvlan network, not covered):
<!DOCTYPE HTML>
<html lang="en">
<head>
exit=0

check: the policy stops the intruder on eth0: ok
check: the intruder still reaches the target on net1: ok
```

The timeout on `eth0` is the policy working: the intruder matches no allow, and
the default-deny policy drops it. The request over `net1` succeeds,
and that is the finding: the two checks are `the policy stops the intruder on
eth0` and `the intruder still reaches the target on net1`, and both passed.

The NetworkPolicy API selects traffic on the Pod network. A
NetworkAttachmentDefinition is a custom resource, and the MultiNetworkPolicy
project says that `net-attach-def does not support Network Policies because
net-attach-def is CRD`. MultiNetworkPolicy is a separate API with its own
enforcers, and the project describes it as actively developing and not stable
([multi-networkpolicy][mnp]). The lab does not run it.

So a secondary network needs its own controls. Decide what may use it, attach
it only to the Pods that need it, and block the rest with a mechanism that
enforces on that network, not with a Pod-network policy that never sees it.
Macvlan in bridge mode on one worker was enough here for two Pods on the same
parent interface to reach each other.

#### Step 30: the footprint

With both node containers and every Pod running, the lab reads the memory use
of the two kind nodes and the host's memory pressure:

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
```

<!-- gate: output -->
```text
p12-12-gpu-control-plane 741.6MiB / 7.134GiB
p12-12-gpu-worker 387.4MiB / 7.134GiB
some avg10=0.14 avg60=0.33 avg300=0.19 total=1492401884
full avg10=0.08 avg60=0.27 avg300=0.17 total=1039756406
```

The control-plane node used 741.6 MiB and the worker 387.4 MiB. The pressure
lines are the host's, read from `/proc/pressure/memory`, with `some avg60=0.33
avg300=0.19`. In run 7, with a third lab on the host, the same step read 845.3
MiB and 405.9 MiB for the two nodes, and its `some` line read `avg300=7.35`.
Treat these as one host's numbers: your figures will depend on what else the
machine is running. The all-reduce image adds about 1.4 GB of disk.

#### Step 31: cleanup

The script's exit trap deletes the kind cluster, removes the all-reduce image
and deletes the work directory. The last line it prints is the count of failed
checks:

<!-- gate: output -->
```text
checks failed: 0
```

Three things to keep from Part 5. A second interface is a second path into and
out of the Pod, and Kubernetes NetworkPolicy does not see it. A privileged
DaemonSet is a privileged namespace, so keep it in its own namespace and give
it nothing else. A moving image tag is not a version, so pin the digest before
you apply the file.

## How it works under the hood

Six mechanisms sit under this chapter. Each one is easy to trust without
knowing how it works, and each one fails quietly when it is misread. The
sections below follow a GPU fault in the order it travels: from the kernel
log, to a Node condition, to the scheduler, to the exporter's metric, and
then to the second network the training traffic uses.

### From a log line to a condition or an Event

Node Problem Detector (NPD) runs on each node and watches a log. The system
log monitor reads the kernel log through the `kmsg` plugin, or a file through
`filelog`. The pinned image, v1.37.0, ships its own monitor configs under
`/config`, and the lab's rules follow the same shape. The
[NPD README][npd-readme]
says what it reports: permanent problems as Node Conditions, and temporary
problems as Events.

Each entry in `rules[]` has a `pattern`. That is a regular expression, and NPD
tests it against every new log line. What happens on a match depends on the
rule's `type`:

- A `temporary` rule records an Event on the Node. The Event is a record, and
  no state on the Node changes. An application fault belongs here: the GPU is
  still usable, and the Event tells you something happened.
- A `permanent` rule sets its `condition` on the Node to True, with the reason
  and message from the rule. A fatal Xid, one that takes the GPU out of
  service, belongs here.

Each condition is declared once in `conditions[]`, with its type, reason and
message. The scheduler does not read conditions. Your automation does. A
controller, or a person, watches `GPUFatalXid` and decides what to do next.
The remediation stand-in in step 18 works that way.

Step 20 shows a part that is easy to miss. The condition is not stored in the
log, and it is not stored on the Node either. It lives in the NPD process. At
start, `initializeStatus()` sets every declared condition to `False`, whatever
the Node shows at that moment, and the monitor then replays the log lines
inside `lookback` (five minutes in the lab) and sets the conditions those lines
match. The initial `False` is in [`log_monitor.go`][npd-logmon]. The window is
computed by [`GetStartTime`][npd-start] in `pkg/util/helpers.go`, as the later
of the boot time and now minus `lookback`, and the file watcher drops older
lines; an empty `lookback` replays nothing. In the lab the condition read True
right after the log was emptied, because the process had not looked again, and
read False after the restart.

Two things follow. A fix to the GPU alone leaves the condition True until NPD
reads the log again. And a restart clears the condition without any repair, once
the fault is older than `lookback`. So do not use "the condition cleared" as the
signal to uncordon. Clearing is the outcome of a repair you have verified with
a driver reload or a reboot and a check with `nvidia-smi` or `dcgmi diag`, and
the taint and the ticket stay as the record until then.

### Extended resources: the scheduler counts, it does not know GPUs

Kubernetes treats `nvidia.com/gpu` as a name and nothing more. A Node
advertises an extended resource under `status.capacity`. The kube-scheduler
subtracts each Pod's request from that count. It does not know what a GPU is,
which driver it needs, or whether the device is healthy. The name and the
count are the whole contract.

The [extended resource page][ext] describes the advertise step. It is a PATCH
to `/status/capacity/<domain>~1<name>` on the Node's status subresource. For
`nvidia.com/gpu` the path is `/status/capacity/nvidia.com~1gpu`.

Something has to publish that count. In most clusters it is the device plugin.
Clusters that use DRA publish devices through ResourceSlices instead, which
chapter [12.11](11-dynamic-resource-allocation.md) covers. The lab advertises its two
GPUs with a plain status patch. That is the same write a plugin makes, but
nothing sits behind the number. A device plugin can report a device as
unhealthy, and a hand-made patch cannot. So the count can say two while the
fault is still on the node, and in the lab it does. The health path (NPD, then
the remediation controller) has to act on the fault, because the count will
not.

Pods ask for the count under `resources`. Set the limit for an extended
resource, as the lab's `trainer` Deployment does. When a limit is set and the
request is not, the request takes the same value.

### Why the Xid metric holds the last value

The DCGM exporter's `DCGM_FI_DEV_XID_ERROR` is a gauge. Its help text in the
4.10.0 default counters is "Value of the last XID error encountered". A gauge
keeps its last value. The exporter does not zero it when the fault passes.
After one Xid, the metric reports that code until a newer Xid replaces it.
Whether it also resets when the driver reloads is not documented, so check it
on your driver.

Version matters for the name. Release 4.9.0 renamed the metric from
`DCGM_FI_DEV_XID_ERRORS` to `DCGM_FI_DEV_XID_ERROR`, so a rule written for one
name matches nothing on the other. The
[4.9.0 release][rel490] says the default metrics were renamed and some units
changed; the default counters files at tags [4.8.4][ctr484] and
[4.9.0][ctr490] show which names.

Because the gauge keeps its last value, a rule that pages on any non-zero
value would page for ever after one application fault. There are two ways to
filter. A denylist drops the codes you know are harmless, one `!=` per code,
and pages on everything else, so a code you never heard of pages. The lab's
rule is the other way, an allowlist. It names the codes that take a node out of
service with `==`, joined by `or`, and pages on nothing else. The comment at
the top of the lab's `gpu-alerts.rules.yml` lists the set next to the
expression.

The choice has a cost either way, and the lab states it. A denylist would page
on Xid 63, a row-remapping event that the catalog says to handle with a reset
at the next opportunity and no job kill, and on any code that is not an
outage. The allowlist does not page on 63, 74 or a code added in a later driver,
so the list needs a review against the [Xid catalog][xid] when the driver
changes. The codes on the list are the ones the catalog marks as hardware or
driver faults: 79 (the GPU has fallen off the bus), 48 (a double-bit ECC
error), 64 (a row-remapping failure), 95 (an uncontained memory error) and 119
and 120 (GSP errors). Codes 13 (a graphics engine exception) and 31 (a GPU
memory page fault) are usually application faults, and code 43 ("GPU stopped
processing") means the GPU is healthy.

The design has a gap you should know about. The gauge holds one value. If a
fatal Xid is followed by an application fault, the 13 replaces the 79, and
the rule stays quiet while the GPU is still off the bus. NPD reads the kernel
log, not the gauge, so the permanent condition still records the fatal line.
Treat the condition as the record for a fatal Xid while NPD runs, and the
taint and the ticket as the record after that, and the gauge as a view.
The exporter also has opt-in counters that do not have this gap:
`DCGM_EXP_XID_ERRORS_COUNT`, grouped by the `xid` label over a window, and
`DCGM_EXP_XID_ERRORS_TOTAL`. Both are commented out in the shipped counter
file, so you turn them on yourself.

### DCGM health watches

DCGM, NVIDIA's data center GPU manager, can watch a GPU's health in the
background. `dcgmi health --set` turns watches on. Each watch carries a flag:
`p` for PCIe, `m` for memory, `i` for InfoROM, `t` for thermal and power, and
`n` for NVLink. `--fetch` and `--check` read the results back.

Passive watches sample on their own. The default sampling interval is 30
seconds, and the default retention is 600 seconds
([`dcgmi health` reference][dcgm-health]). A passive watch reads only
what the driver already reports. An active test is a different kind of check.
`dcgmi diag` runs a test on the GPU, so it is not a passive read. The
[DCGM health monitoring guide][dcgm-watch] covers the watches, and the
[`dcgmi diag` reference][dcgm-diag] covers the active tests. The lab ran none of
it, because it has no GPU.

### Multus: a meta-plugin with an optional daemon

Multus is a CNI meta-plugin. The runtime calls Multus for each Pod, and Multus
calls the delegate CNI, macvlan in this lab, to create each extra interface.
It then writes the result onto the Pod as the annotation
`k8s.v1.cni.cncf.io/network-status`. That annotation lists each attachment's
name, interface and IPs. The lab checked it to confirm the second interface.

Which networks a Pod gets comes from its annotation,
`k8s.v1.cni.cncf.io/networks`. The value names one or more
NetworkAttachmentDefinitions. Extra interfaces are named `net1`, `net2` and so
on by default. The
[how-to guide][multus-howto]
has the full syntax.

Multus comes in two forms. The thick plugin is a `multus-daemon` that runs on
every node as a DaemonSet, plus a shim binary that the runtime calls. The shim
hands each call to the daemon, which does the work. The thin plugin has no
daemon. Upstream recommends thick in most environments and thin where
resources are tight. The lab uses thick, pinned at v4.3.2 by digest. That
DaemonSet runs privileged and on the host network, and it mounts the host's
root filesystem.

### macvlan and bridge mode

macvlan gives a child interface its own MAC address on a parent interface. In
this lab the parent is the worker's NIC. The
[macvlan plugin page][macvlan]
describes it as a switch already connected to the host interface. It has four
modes: bridge (the default), private, vepa and passthru. The lab uses bridge.

In bridge mode, children on the same parent reach each other without leaving
the host, as ports on one switch would, which matches the plugin's own
description. The lab shows it: the two Pods on one worker ran an all-reduce
over `net1` (step 27), and the intruder reached the target over `net1`
(step 29).

A parent-to-child path may behave differently. Linux macvlan is generally
described as isolating a parent interface from its own children, so a process
on the host may be unable to reach a Pod's `net1` address. The macvlan plugin
page does not say so, and the lab did not test that path, so treat it as a
warning to test, not as a measured result. If your node agents or probes need
to reach a Pod over a secondary network, test that path on your nodes first.
The plugin page does carry one note for laptops: most wireless cards cannot be
enslaved by macvlan. The lab's master is the kind node's own `eth0`, which is a
container interface, so it does not meet that limit.

The kind node image ships only `host-local`, `loopback`, `portmap` and `ptp`
in `/opt/cni/bin`, as measured on the lab host. The macvlan binary therefore
has to be installed on the node before any Pod can use it.

## Production notes

> **In production:** driver and GPU Operator upgrades run as canary waves. The
> upgrade controller is enabled by default. For drivers that the operator runs
> as containers, the policy lives in the NVIDIADriver resource's
> `spec.upgradePolicy`, with `spec.version` and a `spec.nodeSelector`. Create
> one NVIDIADriver per node pool, so each pool has its own selector and its
> own pace. With a ClusterPolicy, the policy is `spec.driver.upgradePolicy`
> instead. The page's status commands list GPU nodes with
> `kubectl get node -l nvidia.com/gpu.present`; which nodes are upgraded is set
> by the NVIDIADriver `spec.nodeSelector` or the ClusterPolicy driver nodes.
> The fields to set are `autoUpgrade`, `maxParallelUpgrades` (default 1),
> `maxUnavailable` (default 25%), `waitForCompletion`, `podDeletion`
> (NVIDIADriver) or `gpuPodDeletion` (ClusterPolicy), and `drain`. Drain is
> off by default. A node labelled `nvidia.com/gpu-driver-upgrade.skip=true` is
> left alone, and a driver installed on the host is not managed at all. The
> node label `nvidia.com/gpu-driver-upgrade-state` shows where each node is in
> the wave. This is from the [GPU driver upgrades page][gpuop], and the lab
> ran none of it.

Start with one pool, the canary, and let it finish and settle before you widen
the selector to the next. Work out how many nodes `maxUnavailable` lets out at
once for the pool's size, and check that the workload still has the capacity it
needs with that many gone. The lab's capacity lesson (step 19) is the same
arithmetic with one node.

> **In production:** pin the exporter and the rules together. The GPU Operator
> v26.7.3 release, the newest as of 2026-12-12, pins dcgm-exporter
> `4.7.0-4.9.0-distroless`, so it emits the 4.9 metric names. Version 4.10.0 of
> the exporter is newer. Its release notes list metric renames and health
> listener changes: probes move to `/healthz` and `/readyz`, and `/health` is
> removed. Read those notes before you move a fleet off 4.9, and use a GPU
> Operator release that supports 4.10.0 before you override the exporter image.
> Then move the exporter and the alert rules in one change, so the names in the
> rules always match the names the exporter serves. A renamed metric does not
> make the rule fail. It makes the rule match nothing, and the alert never
> fires. Check the names in your rules against a live scrape after each bump,
> as step 9 does against the stub.

> **In production:** keep spare GPU capacity and a drain budget. In the lab,
> the drain in step 18 evicted both trainer Pods, and in step 19 they went
> Pending, because the cluster had no second GPU node to take them. A fleet
> with no spare capacity cannot drain a node without an outage. Keep spare GPU
> nodes in each pool, or accept the wait and say so in the runbook. Protect
> the workload with a PodDisruptionBudget: `kubectl drain` evicts through the
> eviction API, so it respects that budget. Alert routing and inhibition, which
> decide who gets paged when a GPU fails, belong to [06.08][c0608].

> **In production:** a cloud may repair GPU nodes on its own. Managed node
> pools on some clouds can replace a node that the provider's health check
> marks unhealthy, so your NPD taint and the cloud's repair can act on the same
> node at the same time. Check your provider's documentation, decide which of
> the two owns each class of fault, and write it in the runbook. The cloud's own
> health feed can also report faults that NPD cannot see from inside the node.

> **In production:** RDMA fabrics need real secondary networks. NCCL has
> settings for InfiniBand and RoCE transports and for GPUDirect RDMA
> (`NCCL_IB_DISABLE`, `NCCL_NET_GDR_LEVEL`, [NCCL environment
> variables][nccl-env]), and those transports need an RDMA-capable NIC that
> the Pod can reach. The lab's macvlan interface is an ordinary Ethernet
> interface for TCP sockets, which is all gloo needs. It is a stand-in to
> learn how a Pod gets a second interface. Follow your NIC vendor's Kubernetes
> guide for the device itself.

> **In production:** the Multus thick plugin costs memory and CPU on every node.
> The `kube-multus` container requests and limits 100m CPU and 50Mi memory,
> and the init container requests 10m and 15Mi. The Pods run privileged on
> the host network and mount the host's root. That is the price of the
> daemon, and upstream recommends the thick plugin in most environments. On
> small nodes, or where the host runs many agents, measure the thin plugin
> before you choose. Whichever you choose, pin the image by digest and read the
> DaemonSet's host mounts before you apply it, as step 23 does.

> **In production:** NetworkPolicy does not cover a secondary network. In the
> lab, the namespace's default-deny policy stopped the intruder on `eth0`
> and not on `net1` (step 29). Treat every Pod that can attach the network as
> able to reach every address on it. Keep the network to the Pods that need
> it, put training on a segment of its own, and use a separate enforcer for
> traffic on it. MultiNetworkPolicy is one such enforcer, and its project
> describes it as not yet stable, so test it before you rely on it
> ([multi-networkpolicy][mnp]).

## Cited, not run

Each item below comes from an upstream source and was not run in the lab. Each
says why.

- **Real GPU hardware and a real dcgm-exporter.** Sources: the
  [dcgm-exporter metrics reference][dcgm-metrics] and the
  [dcgm-exporter releases][dcgm-rel] (4.10.0 is the newest as of 2026-12-12).
  Why not run: the lab has no GPU, so there is no driver to measure and no
  exporter reading one. The lab used a stub that serves DCGM-style series for
  two fake GPUs. The metric names come from the exporter's default counters
  file, and no value in the lab is a real reading.
- **Real Xid lines from the kernel log and the NVIDIA driver.** Source: the
  [Xid catalog][xid] and [working with Xid errors][xid-work]. Why not run: the
  lab writes a fake line to a file on the worker, not to the kernel log, so the
  path from the driver to the log is not tested.
- **NCCL_DEBUG output and NCCL transports.** Source: the [NCCL environment
  variables][nccl-env]. The levels are `VERSION` (prints the NCCL version at
  start), `WARN` (error messages when a call returns an error), `ATTN`
  (informational notices on top of `WARN`, since NCCL 2.32), `INFO` (debug
  information) and `TRACE` (replayable trace information on every call).
  `NCCL_DEBUG_SUBSYS` filters the `INFO` output by subsystem, and its default
  is `INIT,BOOTSTRAP,ENV`. `NCCL_SOCKET_IFNAME` filters the interfaces NCCL
  uses, which is the setting that corresponds to the lab's
  `GLOO_SOCKET_IFNAME`. Why not run: NCCL needs NVIDIA GPUs, so the lab ran
  gloo on CPU. The chapter shows no NCCL output because none was captured, and
  annotated sample output is not included, because the docs cited here carry
  none. What they do say is where to look: `NCCL_DEBUG=INFO` with
  `NCCL_DEBUG_SUBSYS=NET` limits the log to the network subsystem, and the
  transports are named `IB` (generic IB verbs) and `Socket` (TCP/IP sockets) on
  Linux, so the lines to read first on a real run say which of the two NCCL
  chose and which interface it bound. Confirm the exact wording on your NCCL
  version.
- **DRA ComputeDomain for multi-node NVLink.** Source: the
  [k8s-dra-driver-gpu project][dra-gpu], its
  [ComputeDomain concept page][compute-domain] and NVIDIA's
  [multi-node NVLink on Kubernetes][nvlink-blog] post. A ComputeDomain is a
  custom resource that sets up a group of nodes for multi-node NVLink through
  IMEX. The controller creates a DaemonSet per domain that runs `nvidia-imex`
  and a ResourceClaimTemplate per channel, and the kubelet plugin injects the
  IMEX channel devices into the Pod. Why not run: it needs a GB200 NVL72 or an
  H100 NVLink system with IMEX. For DRA in general, see
  [12.11](11-dynamic-resource-allocation.md).
- **GPU Operator driver upgrades and canary waves.** Source: the [GPU driver
  upgrades page][gpuop]. Why not run: the upgrade controller needs GPU nodes
  with a containerised driver (the page's status commands list them with
  `kubectl get node -l nvidia.com/gpu.present`; the NVIDIADriver
  `spec.nodeSelector` or the ClusterPolicy driver nodes choose which are
  upgraded), and the lab has neither. A canary wave also needs a second pool to
  widen to.
- **InfiniBand, RoCE and GPUDirect RDMA.** Source: the
  [NCCL environment variables][nccl-env] (`NCCL_IB_DISABLE`,
  `NCCL_NET_GDR_LEVEL`). Why not run: the lab has no RDMA hardware.
- **MultiNetworkPolicy enforcement for net1.** Source: the
  [multi-networkpolicy project][mnp]. Why not run: the lab installed no
  enforcer, so no MultiNetworkPolicy behaviour was observed. The lab shows only
  that a Kubernetes NetworkPolicy does not cover the macvlan network.
- **DCGM health checks and `dcgmi diag`.** Source: the
  [DCGM health monitoring guide][dcgm-watch] and the
  [`dcgmi diag` reference][dcgm-diag]. Why not run: passive watches read GPU
  counters and `dcgmi diag` runs tests on the GPU, and neither exists without
  a GPU.

## Quick Reference

The variables are the lab's: `$GPU` and `$NET` are the namespaces of the GPU
workload and of the secondary network, `$W` is the worker node, and `$AS` is
the remediation identity, `system:serviceaccount:p12-12-gpu:remediator`.

**Alert rules.** Lint the rules, then run their unit tests, before the rules
ship. promtool v3.16.0 is the pin shared with [06.08][c0608]
([release page][promtool]):

```bash
promtool check rules gpu-alerts.rules.yml
promtool test rules gpu-alerts.test.yaml
```

Check that every `DCGM_` name a rule uses is served by the exporter you run,
after each exporter upgrade (step 9 does this against the stub):

```bash
for m in $(grep -o 'DCGM_[A-Z_]*' gpu-alerts.rules.yml | sort -u); do grep -q "^$m{" scrape.txt && echo "served: $m" || echo "NOT served: $m"; done
```

**Names that changed in dcgm-exporter 4.9.0.** A rule with an old name matches
nothing. Each pair below comes from diffing `etc/default-counters.csv` at tags
[4.8.4][ctr484] and [4.9.0][ctr490]:

| Before 4.9.0 | From 4.9.0 |
|---|---|
| `DCGM_FI_DEV_XID_ERRORS` | `DCGM_FI_DEV_XID_ERROR` |
| `DCGM_FI_DEV_GPU_TEMP` | `DCGM_FI_DEV_GPU_TEMP_CELSIUS` |
| `DCGM_FI_DEV_GPU_UTIL` (percent) | `DCGM_FI_DEV_GPU_UTIL_RATIO` (0 to 1) |
| `DCGM_FI_DEV_FB_USED` (MiB) | `DCGM_FI_DEV_FB_USED_BYTES` |
| `DCGM_FI_DEV_POWER_USAGE` | `DCGM_FI_DEV_BOARD_POWER_WATTS` |

The ECC counters, such as `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL`, are opt-in in the
default counters file, so enable them before a rule depends on them.

**Read the node's health.** The condition, then the taints:

```bash
kubectl get node "$W" -o jsonpath='{range .status.conditions[?(@.type=="GPUFatalXid")]}{.type}={.status} reason={.reason}{"\n"}{end}'
kubectl get node "$W" -o jsonpath='{.spec.taints}{"\n"}'
```

**Check what the remediation identity may do.** Run each with `--as` before
you grant anything more. Patching nodes and creating evictions must answer
`yes`, and the other three must answer `no`:

```bash
kubectl auth can-i patch nodes --as="$AS"
kubectl auth can-i create pods --subresource=eviction -n "$GPU" --as="$AS"
kubectl auth can-i delete nodes --as="$AS"
kubectl auth can-i get secrets -n "$GPU" --as="$AS"
kubectl auth can-i create pods -n "$GPU" --as="$AS"
```

**Take a node out, and bring it back.** Taint, drain, ticket; then, after the
repair is verified (`nvidia-smi` or `dcgmi diag` on the node), remove the
taint and uncordon:

```bash
kubectl taint node "$W" gpu.example.com/unhealthy=XidGPUOffBus:NoSchedule --overwrite
kubectl drain "$W" --ignore-daemonsets --delete-emptydir-data --timeout=120s
kubectl taint node "$W" gpu.example.com/unhealthy- ; kubectl uncordon "$W"
```

**Restart a container in place on an exit code.** These are the container-level
fields. The rest of the Pod is the baseline, and the complete Pod is in lab
Part 4. Set the container's `restartPolicy` as well, or the rules are refused:

```yaml
      containers:
        - name: app
          restartPolicy: Never
          restartPolicyRules:
            - action: Restart
              exitCodes: {operator: In, values: [42]}
```

**Attach a second network.** The annotation goes on the Pod, and the
NetworkAttachmentDefinition is in step 24. Then read what Multus recorded:

```yaml
metadata:
  annotations:
    k8s.v1.cni.cncf.io/networks: train-net
```

```bash
kubectl -n "$NET" get pod rank0 -o jsonpath='{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}'
```

**Check which interface carried the bytes.** Set the same interface in every
rank, run the job, and compare the transmit counters of every interface before
and after:

```bash
kubectl -n "$NET" exec rank0 -- cat /sys/class/net/net1/statistics/tx_bytes
kubectl -n "$NET" exec rank0 -- cat /sys/class/net/eth0/statistics/tx_bytes
```

Checklist, for the GPU health section of a platform's runbook:

- Alert rules pass `promtool check rules` and `promtool test rules` in CI
  before they ship.
- Every metric name a rule uses is served by the exporter in use. Check it
  against a live scrape after each exporter upgrade.
- A fatal Xid, one on the rule's allowlist, pages. An application Xid does
  not page, and its test says so. A code nobody listed does not page either,
  so review the list against the catalog when the driver changes.
- A node returns to service after a verified repair, not because the NPD
  condition cleared. A restart of NPD can clear it with the fault still there.
- The NPD namespace is the only non-restricted namespace for that component,
  and its exception has a registry entry with an expiry date.
- The remediation identity passes the `auth can-i` checks above, and nothing
  more.
- A drained GPU workload has somewhere to go, or the gap is accepted in
  writing.
- Only the Pods that need the secondary network attach it, and something other
  than a Pod-network NetworkPolicy controls who can reach it.
- Every rank sets the same interface variable, and the interface counters
  show the data on the path you meant.
- `restartPolicyRules` match only exit codes that the workload documents.

## Test your understanding

1. Why does NPD run in a namespace labelled `privileged` when the stub
   exporter and the trainer do not, and what does its registry entry hold?

    <details><summary>Show answer</summary>

    NPD reads its log through a `hostPath` volume, and the Pod Security
    Standards forbid that volume type in the Baseline and `restricted` levels.
    The lab's server dry run says so: `restricted volume types (volume
    "gpulog" uses restricted volume type "hostPath")`. The lab gives NPD its own
    namespace, with `enforce` at `privileged` and `audit` and `warn` still at
    `restricted`, so the DaemonSet's one exception is the volume. The container
    itself runs as a numeric non-root user, drops all capabilities, sets
    `allowPrivilegeEscalation` to false and has a read-only root filesystem.
    The entry in `security/namespace-exceptions.yaml` holds the namespace, the
    level, the reason, the upstream source, the chapter and an expiry no more
    than 12 months out ([05.09][p05-09]). The registry gate fails an entry that
    is past its date or no longer used, so the exception is renewed or removed
    on purpose.

    </details>

2. Why does a default-deny NetworkPolicy not protect `net1`, and what could?

    <details><summary>Show answer</summary>

    A NetworkPolicy selects traffic on the Pod network, and a Multus secondary
    network is outside that model: the NetworkAttachmentDefinition is a custom
    resource, and the MultiNetworkPolicy project says that it does not support
    Network Policies. The lab shows it. The intruder timed out on `eth0` and
    reached the target on `net1` with an HTTP response. What could protect `net1`
    is control at the network it sits on: a segment that holds only the ranks,
    attaching `net1` only to the Pods that need it, and an enforcer that works on
    that network. MultiNetworkPolicy is one, and its project describes it as not
    yet stable, so test your enforcer before you rely on it.

    </details>

3. Why must Xid 31 not page, while Xid 79 must?

    <details><summary>Show answer</summary>

    Xid 31 is a GPU memory page fault, which the NVIDIA catalog marks as
    usually an application fault. The lab wrote it and got an Event, and the
    condition stayed `False`. Xid 79 means the GPU has fallen off the bus, so the
    node cannot run GPU work and the Pods on it must move. The rule is an
    allowlist of such codes, so 31 stays quiet because it is not on the list,
    and so does a code nobody listed. A page means a person
    must act now. A page for an application fault sends the on-call engineer to a
    node that needs no repair, and teaches them to doubt the next page. The rule
    test in step 4 checks the other side: a test that expects Xid 31 to page
    fails, which is the proof that the rule does not page for it.

    </details>

4. Why do the drained Pods go Pending, and what should you buy or reserve?

    <details><summary>Show answer</summary>

    The cluster has one GPU node. The worker carries the `NoSchedule` taint and
    is unschedulable, so the scheduler reports `0/2 nodes are available: 1
    node(s) had untolerated taint(s), 1 node(s) were unschedulable.` Nothing
    else can take the work. Keep spare GPU capacity in each pool, sized to what
    the training needs, or accept that a repair is also an outage and write that
    in the runbook.

    </details>

5. Why does `GLOO_SOCKET_IFNAME` matter, and what do the counters prove that
   the sum check does not?

    <details><summary>Show answer</summary>

    `GLOO_SOCKET_IFNAME` tells gloo which interface to use for its socket
    traffic. The lab ran the same all-reduce twice. With `net1`, rank 0's
    transmit counter grew by 1345 MiB on `net1` and about 1 KiB on `eth0`. With
    `eth0`, the same job moved 1345 MiB on `eth0` and nothing on `net1`. The
    counters prove which path carried the data. The check that the sum is
    correct proves only that the arithmetic worked, and it passes on either
    interface. The PyTorch documentation also says that every process must list
    the same number of interfaces when you give a list.

    </details>

6. Which names changed in dcgm-exporter 4.9.0, and what happens to a rule
   that uses an old name?

    <details><summary>Show answer</summary>

    The default metrics were renamed. `DCGM_FI_DEV_XID_ERRORS` became
    `DCGM_FI_DEV_XID_ERROR`, and `DCGM_FI_DEV_GPU_TEMP` became
    `DCGM_FI_DEV_GPU_TEMP_CELSIUS`. Some units changed too:
    `DCGM_FI_DEV_GPU_UTIL` (percent) is now `DCGM_FI_DEV_GPU_UTIL_RATIO`
    (0 to 1), and `DCGM_FI_DEV_FB_USED` (MiB) is now
    `DCGM_FI_DEV_FB_USED_BYTES`. A rule that uses an old name matches no series.
    The query returns an empty result, the alert never fires, and no error is
    printed. That is the silence. A rule that keeps an old unit is silent in
    another way: it compares a 0 to 1 ratio against a percent threshold. Two
    guards are in the lab: `GPUExporterAbsent`, which fires when nodes advertise
    GPUs and no temperature series arrives at all, and the check in step 9 that
    every name a rule uses is served by the exporter.

    </details>

7. What can `restartPolicyRules` express, and what can it not express?

    <details><summary>Show answer</summary>

    `restartPolicyRules` can match an exit code with `In` or `NotIn`, and act
    with `Restart`, or with `RestartAllContainers` when its feature gate is on.
    Rules are evaluated in order, the first match applies, and the container's
    `restartPolicy` applies when none matches. The only condition is `exitCodes`,
    so it cannot match on log text, a metric, a node condition or an Xid. In the
    lab, exit 42 restarted the container in place (`restarts=1`) and exit 1 did
    not (`restarts=0`). That proves the exit code decides the restart, and
    nothing else. It does not repair a GPU: the taint, the drain and the repair
    stay with the node-level remediation.

    </details>

8. Why can the remediation ServiceAccount patch nodes but not read Secrets,
   and what can it still do that you might not want?

    <details><summary>Show answer</summary>

    The identity needs the verbs a taint and a drain use. Patching nodes lets it
    set a taint, and creating an eviction lets it drain a Pod. The checks return
    `no` for deleting nodes, reading Secrets and creating Pods, so a stolen
    token for it cannot read credentials or start new workloads. The `auth
    can-i` checks are the proof, because reading a Role is not enough when a
    bound ClusterRole can grant more than its name suggests. What it can still do
    is patch any field of any node and evict Pods in any namespace, because RBAC
    cannot narrow `patch` to the taints field. That is a limit of the stand-in.

    </details>

### Answers

Each answer is in the fold-out under its question.

## Further reading

- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Murphy (eds.), Site
  Reliability Engineering: How Google Runs Production Systems, O'Reilly, 2016.
  Chapter 6, "Monitoring Distributed Systems", on alerting on what a person
  must act on, which is the reason Xid 13, 31 and 43 do not page here.
- [Kubernetes: extended resources on nodes][ext], for advertising
  `nvidia.com/gpu` and other extended resources.
- [node-problem-detector][npd-readme], for the system log monitor and the Node
  condition model.
- [NVIDIA: Xid errors][xid-work] and the [Xid catalog][xid], for what each code
  means for the GPU.
- [dcgm-exporter releases][dcgm-rel], including the 4.9.0 notes for the metric
  renames and the 4.10.0 notes for the health listener.
- [multus-cni][multus-repo], for NetworkAttachmentDefinitions and the
  network-status annotation.
- [NCCL environment variables][nccl-env], for the interface and transport
  settings a GPU job uses where this lab used gloo.

Chapters in this guide:

- [08.03][p08-03], the troubleshooting playbook, where NPD is installed with
  its default kernel monitor.
- [06.08][c0608], platform alerting and Prometheus at scale.
- [12.02][p12-02], GPUs and accelerators.
- [12.04][p12-04], distributed training.
- [05.09][p05-09], running security on a platform team, for the exception
  registry.

[c0608]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[c1310]: ../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md
[cni]: https://github.com/containernetworking/plugins/releases/tag/v1.10.0
[compute-domain]: https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/concepts/compute-domains/
[dcgm-diag]: https://docs.nvidia.com/datacenter/dcgm/latest/reference/command-line-reference/dcgmi/dcgmi-diag.html
[dcgm-health]: https://docs.nvidia.com/datacenter/dcgm/latest/reference/command-line-reference/dcgmi/dcgmi-health.html
[dcgm-metrics]: https://docs.nvidia.com/datacenter/dcgm/latest/reference/dcgm-exporter-metrics.html
[dcgm-rel]: https://github.com/NVIDIA/dcgm-exporter/releases
[dcgm-watch]: https://docs.nvidia.com/datacenter/dcgm/latest/learn/modules/health-monitoring.html
[dra-gpu]: https://github.com/NVIDIA/k8s-dra-driver-gpu
[drain]: https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
[evid]: ../examples/security-lab/evidence/12-12.txt
[ext]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[gpuop]: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/26.7/gpu-driver-upgrades.html
[kind]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[kubectl]: https://github.com/kubernetes/kubernetes/releases/tag/v1.37.2
[labs]: ../examples/security-lab/labs/12-12.sh
[lifecycle]: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/
[macvlan]: https://www.cni.dev/plugins/current/main/macvlan/
[mnp]: https://github.com/k8snetworkplumbingwg/multi-networkpolicy
[multus-howto]: https://github.com/k8snetworkplumbingwg/multus-cni/blob/v4.3.2/docs/how-to-use.md
[multus-thick]: https://github.com/k8snetworkplumbingwg/multus-cni/blob/v4.3.2/README.md#thin-plugin-vs-thick-plugin
[multus-rel]: https://github.com/k8snetworkplumbingwg/multus-cni/releases/tag/v4.3.2
[multus-repo]: https://github.com/k8snetworkplumbingwg/multus-cni
[multus-yml]: https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/v4.3.2/deployments/multus-daemonset-thick.yml
[nccl-env]: https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html
[npd-logmon]: https://github.com/kubernetes/node-problem-detector/blob/v1.37.0/pkg/systemlogmonitor/log_monitor.go
[npd-start]: https://github.com/kubernetes/node-problem-detector/blob/v1.37.0/pkg/util/helpers.go
[npd-readme]: https://github.com/kubernetes/node-problem-detector#problem-daemon
[nvlink-blog]: https://developer.nvidia.com/blog/enabling-multi-node-nvlink-on-kubernetes-for-gb200-and-beyond/
[p05-01]: ../05-security/01-authn-authz-rbac.md
[p05-02]: ../05-security/02-pod-security.md
[p05-09]: ../05-security/09-running-security-on-a-platform-team.md
[p08-03]: ../08-day-2-operations/03-troubleshooting-playbook.md
[p08-03-npd]: ../08-day-2-operations/03-troubleshooting-playbook.md#problems-the-kubelet-does-not-report-node-problem-detector
[p12-02]: 02-gpus-and-accelerators.md
[p12-04]: 04-distributed-training.md
[promtool]: https://github.com/prometheus/prometheus/releases/tag/v3.16.0
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[rel410]: https://github.com/NVIDIA/dcgm-exporter/releases/tag/4.10.0
[ctr484]: https://raw.githubusercontent.com/NVIDIA/dcgm-exporter/4.8.4/etc/default-counters.csv
[ctr490]: https://raw.githubusercontent.com/NVIDIA/dcgm-exporter/4.9.0/etc/default-counters.csv
[rel490]: https://github.com/NVIDIA/dcgm-exporter/releases/tag/4.9.0
[reqs]: ../examples/security-lab/labs/12-12-requirements.txt
[rules]: ../examples/bookstore/ml/gpu-health/gpu-alerts.rules.yml
[stub]: ../examples/bookstore/ml/gpu-health/dcgm-exporter-stub.yaml
[taint]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
[tests]: ../examples/bookstore/ml/gpu-health/gpu-alerts.test.yaml
[torch-dist]: https://docs.pytorch.org/docs/stable/distributed.html
[torch-whl]: https://download.pytorch.org/whl/cpu/torch/
[xid]: https://docs.nvidia.com/deploy/xid-errors/analyzing-xid-catalog.html
[xid-work]: https://docs.nvidia.com/deploy/xid-errors/working-with-xid-errors.html
