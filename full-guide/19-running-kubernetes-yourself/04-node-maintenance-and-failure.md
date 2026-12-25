# Node maintenance, failure and replacement

> The eviction API called directly, a lost node that holds a CSI volume and
> the out-of-service taint that releases it, kured taking a lock around a
> harmless reboot command, a node replaced with a fresh identity, and graceful
> shutdown read from the kubelet. Every step is run on a kind cluster you can
> break.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted, and
the recorded runner job took about 11 minutes)

**Prerequisites:** [08.03, the troubleshooting playbook][c-08-03] (read its
NotReady runbook first) · [06.05, reliability and disruptions][c-06-05]
(PodDisruptionBudget design and the drain recipe) · [08.01, cluster
lifecycle][c-08-01] (the refused drain) · [01.05, StatefulSets][c-01-05] ·
[03.06, the storage side of a volume stuck on a lost
node][c-03-06]

**You'll know after this:**

- say whether a drain can proceed, and which object answers that question
- call the eviction API directly and read its 201, its 429 and the 429's body
- say what `kubectl drain --disable-eviction` skips, and what that cost in the
  lab
- explain why a StatefulSet Pod stays Terminating on a node that is down
- recover that Pod with the out-of-service taint, and say why the taint must
  follow a check that the node is off
- read a VolumeAttachment left behind, and name the flag that turns off the
  six-minute force detach
- trace one kured node from a pending reboot to the next node's turn
- replace a node and list what goes with the Node object and what does not
- read the kubelet's graceful shutdown settings, and say why kind cannot test
  them

<!-- tags: nodes, maintenance, eviction, statefulset, volumeattachment, kured,
graceful-shutdown, node-replacement, csi -->

## Why this exists

The guide's two nearest chapters each cover half of the problem.
[08.03][c-08-03] stops at the choice between waiting for a NotReady node and
deleting it. [06.05][c-06-05] covers how many Pods a budget lets go at once,
and how to drain a node politely. Neither covers a node lost while it holds a
StatefulSet volume. Neither covers a fleet that reboots one node at a time.
This chapter does not repeat what they teach, and it links to them where it
leans on them.

Those two cases are where data gets hurt. A Pod on a dead node cannot be
removed by its kubelet, so its StatefulSet cannot start a replacement under
the same name. The volume stays attached to a node that no longer answers.
Someone then has to decide whether it is safe to take the volume back, and the
Kubernetes docs say that deciding wrong can corrupt data.

The lab shows the sequence. It stopped the container that runs a worker node.
The node went NotReady 37 seconds after the stop returned. The StatefulSet Pod on it was
Terminating at 59 seconds, and the StatefulSet showed 0 of 1
ready. The VolumeAttachment was still there, and it stayed after the
out-of-service taint was applied. The replacement Pod was created within 19
seconds of the taint, and it then sat Pending because its volume belongs to
the node that is gone.

This chapter treats a node as an object with an identity and a lifecycle.
Planned work asks the API for permission. Unplanned failure leaves the cluster
waiting until an operator says the node is gone. Replacement brings a new
machine into the same role. Each step has a control, and each control has a
bypass that a flag or a permission can open. The threats below name those
bypasses.

What is run and what is only cited is stated at the top of the lab and again
in [Cited, not run](#cited-not-run). In short: the eviction API, the drain
flag, the lost node, the taint, the replacement and a kured lock with a
harmless reboot command are run. A real reboot, a real graceful shutdown, the
six-minute timer and a partitioned node are cited.

## Mental model

There are three events. Each one has a different decider.

- **Planned.** You drain a node or let kured reboot it. The API asks for each
  Pod to be evicted, and a PodDisruptionBudget can say no. The decider is the
  budget, and the answer comes back from the API.
- **Unplanned.** The node stops answering. Its kubelet can no longer confirm
  that its Pods have stopped, so they cannot be removed in the normal way.
  After the node is confirmed down, an operator declares it gone with the
  `node.kubernetes.io/out-of-service` taint. The decider is the operator, and
  the taint is the declaration.
- **Replacement.** The Node object is the identity the cluster knows. The
  kubelet on a new machine can join, but it becomes a new Node with a new UID,
  a new Lease and its own certificate request. Labels and taints that an
  administrator put on the old Node do not carry over. The decider is the
  administrator who deletes the old object and labels the new one.

The three events meet at the Node object. A drain leaves it in place. A taint
forces Pods out of it. A replacement removes it and makes a new one.

Graceful node shutdown is a fourth case that sits between planned and
unplanned. When the operating system shuts a node down, the kubelet can hold a
systemd inhibitor lock and stop Pods first. It is configured, not called, and
kind cannot show it, so the chapter reads it from the kubelet and says so.

## Threats and controls

Each row is a way the node work can quietly stop being safe. The last column
says where the threat is written down or where the topic goes deeper, so you
can check it.

| Threat | Control | Deeper |
|---|---|---|
| `--disable-eviction` or a force delete skips the budget. In the lab, a drain with `--disable-eviction` deleted the Pods of a Deployment whose budget allowed none, and the budget then showed 0 healthy Pods against a `minAvailable` of 2. | Use eviction, which the budget can refuse. Treat `--disable-eviction` as a last resort with a written reason. Do not force delete a budgeted Pod to get past a drain. | [kubectl drain][drain] describes the flag as bypassing PodDisruptionBudgets. The lab result is step 6. Budget design is in [06.05][c-06-05]. |
| The out-of-service taint makes the controllers detach volumes and force delete Pods at once. The docs require the node to be shut down or powered off first. A node that still runs can still write to its volume, so tainting it risks two writers and data corruption. | Check the node is off before you taint it, from outside the cluster. Remove the taint once the node is recovered or replaced. | [Non-graceful node shutdown][node-shutdown]. The lab did not test a partitioned node. |
| Anyone who can patch Nodes can add the out-of-service taint, and so force delete Pods and detach volumes. This is reasoning from the docs, not a lab result. | Grant node `patch` only to the roles that run maintenance. Audit changes to node taints. | [Non-graceful node shutdown][node-shutdown] describes the taint's effect. RBAC is in [05.01][c-05-01]. |
| kured runs `privileged: true` with `hostPID: true` and a `hostPath` mount of `/var/run`, and its reboot command runs as root in the host's mount namespace through `nsenter`. A compromised kured reaches the host. | A namespace labelled `privileged` for exactly that, with a registry entry, a digest-pinned image, a ClusterRole of four rules and a node affinity that keeps it off the control plane. Step 21 prints what `restricted` refuses. | [kured 1.23.0 release manifest][kured-manifest], [the reboot command][kured-command], [05.02][c-05-02] and [05.09][c-05-09]. |
| Six minutes after a Pod deletion stalls on an unhealthy node, Kubernetes force detaches its volumes. The docs say this can violate the CSI spec and corrupt data. | Set `--disable-force-detach-on-timeout` on kube-controller-manager (default `false`). With it set, a node failure is recovered through the taint. | [Non-graceful node shutdown][node-shutdown] and the [kube-controller-manager reference][kcm]. Not run. |
| A bootstrap token is a credential that joins a machine to the cluster. | The lab creates it with `--ttl 15m` and never prints it, so the transcript shows `<redacted>`. | Step 17 and the script. |

The six minutes are fixed in the 1.37 controller. There is no flag to change
them, so the flag above is the only switch you have.

## Diagrams

### Diagram A: the three node events and who decides

The flowchart follows one node through each event. The diamond in each lane is
the point where someone other than the node decides.

```mermaid
flowchart LR
    subgraph P["Planned: drain or reboot"]
        p1["Eviction request per Pod"] --> p2{"PodDisruptionBudget allows it?"}
        p2 -->|"yes"| p3["Pod evicted within its grace period"]
        p2 -->|"no, 429"| p4["Retry later; the budget decides"]
    end
    subgraph U["Unplanned: node stops answering"]
        u1["Node goes NotReady"] --> u2["Pods stay Terminating, volumes stay attached"]
        u2 --> u3{"Operator confirms the node is down?"}
        u3 -->|"no"| u4["Wait for the node or repair it"]
        u3 -->|"yes"| u5["Taint node.kubernetes.io/out-of-service"]
        u5 --> u6["Pods force deleted, volumes detached"]
    end
    subgraph R["Replacement: the Node object is the identity"]
        r1["Administrator deletes the Node object"] --> r2["New machine joins with a new UID and Lease"]
        r2 --> r3["Old labels and taints are gone"]
        r3 --> r4{"Administrator labels the new Node?"}
        r4 -->|"yes"| r5["Pods selecting the label land on it"]
        r4 -->|"no"| r6["Pods stay Pending"]
    end
```

### Diagram B: what a kured node goes through

kured checks for a reboot sentinel on a timer. Its lock is an annotation on
the kured DaemonSet, so only one node reboots at a time. The sequence below
shows one node's turn and the handover to the next.

```mermaid
sequenceDiagram
    participant S as Sentinel file on the node
    participant K as kured Pod
    participant L as Lock annotation on the DaemonSet
    participant A as API server
    participant H as Host mount namespace
    S->>K: reboot-required file found on a tick
    K->>L: try to take the lock
    alt lock held by another node
        K->>K: wait for the next tick
    else lock taken
        K->>A: cordon and drain the node
        K->>H: run the reboot command through nsenter
        K->>K: log Waiting for reboot
        H-->>K: node restarts and kured starts again
        K->>A: uncordon the node and release the lock
        K->>L: the lock passes to the next node
    end
```

## Planned maintenance: the eviction API, a drain and a reboot

Planned maintenance takes a node out of service on purpose: a kernel update
that needs a reboot, a hardware swap, or a kubelet upgrade. Three tools do
this, and each does a different amount of work. The eviction API removes one
Pod and asks its PodDisruptionBudget first. `kubectl drain` calls the eviction
API for every Pod on a node. kured, a DaemonSet, runs that drain for you when
a reboot is needed, one node at a time.

A graceful node shutdown is different. Nobody calls it. It is what the kubelet
does when the host shuts down under it, and it is covered near the end of this
section.

The budget itself is covered in [06.05][c-06-05], and the cluster-level steps
of an upgrade are in [08.01][c-08-01]. This section does not repeat either.

### The eviction API, called directly

An eviction is a `policy/v1` `Eviction` object. You POST it to the Pod's
eviction subresource, at `/api/v1/namespaces/NS/pods/NAME/eviction`. The
Kubernetes docs call it a policy-controlled DELETE: it respects the
PodDisruptionBudgets that select the Pod, and it honours the Pod's
`terminationGracePeriodSeconds`. A Pod with no budget is always allowed.

The [eviction API page][evict] lists three answers:

- `200 OK`: the eviction is allowed.
- `429 Too Many Requests`: the budget has no disruption left to give. The
  same code is used when the API server is rate limiting.
- `500`: the Pod is misconfigured, for example when two PodDisruptionBudgets
  select it.

The lab's Deployment had three Pods and a budget with `minAvailable: 2`, so it
allowed one disruption. Lab step 4 sent two evictions in a row, straight at
the API, through a small helper that wraps the POST.

The first eviction got `HTTP 201`, with a Status body whose `code` was 201. So
the 1.37 API server answered 201 for an allowed eviction, where the page says
200. Both are success. Write client code that accepts any 2xx as allowed and
does not compare the code to 200 exactly.

The second eviction got `HTTP 429`. Its Status body had `reason:
TooManyRequests`, the message "Cannot evict pod as it would violate the pod's
disruption budget.", and a cause with `reason: DisruptionBudget` and the
message "The disruption budget web needs 2 healthy pods and has 2 currently".
The budget's `ALLOWED DISRUPTIONS` column read 0 after the first eviction.

A `429` does not always clear. It can persist if the replacement Pods never
become Ready, since the budget counts healthy Pods. The eviction page gives
two ways out of a stuck eviction: pause the operation, or delete the Pod
directly instead of evicting it. The second one skips the budget, which is the
trade-off the next subsection is about.

### When a drain will not finish, and --disable-eviction

`kubectl drain` evicts each Pod on the node through the same API. When the
budget has nothing to give, the drain waits and retries until its timeout. Lab
step 5 drained the worker that held the Deployment's Pods, with
`--timeout=20s`. The budget allowed one disruption again once the Pod evicted
in step 4 had been replaced, so the drain's first eviction was accepted. The
drain then waited for that Pod to terminate and gave up, because the Pod's
30-second grace period outlasts the 20-second timeout. The other two evictions
were refused by the budget until the timeout, and reported `global timeout
reached: 20s`. The replacement Pod could not start, because the drain had
cordoned the only node the Deployment may use. The budget therefore stayed at
no disruptions allowed into step 6.

The drain has a flag for the case where waiting is not an option. The
[kubectl drain reference][drain] describes `--disable-eviction` like this:
"Force drain to use delete, even if eviction is supported. This will bypass
checking PodDisruptionBudgets, use with caution."

Lab step 6 used the flag on the same worker. Before it ran, the budget showed
`MIN-AVAILABLE` 2, `HEALTHY` 2 and `ALLOWED` 0. The drain ended with
`node/p19-04-nodes-worker2 drained`. Three seconds later the budget showed
`HEALTHY` 0, and all three Pods of the Deployment were `Pending` with no node.
The budget was not asked, and the drain did not stop to check it.

Two rules follow from that. First, `--disable-eviction` is a last resort for a
drain that is stuck, and it is a decision about availability. Decide on the
outage before you run it, not after the timeout. Second, the two paths need
different permissions. Eviction is a `create` on the `pods/eviction`
subresource. Deleting Pods needs `delete` on `pods`. kured's ClusterRole
carries both. Give each identity only the one it needs, and keep the delete
path with the people who can already run a drain.

### kured: a sentinel, a lock, a drain and a reboot

kured runs on each node and reboots it when the node asks for a reboot. It
does not decide that a reboot is needed. Something else on the node writes a
file, and kured acts on it. The steps, in order:

1. The sentinel. A file at `/var/run/reboot-required` means the node needs a
   reboot. kured checks for it on each `--period`, which defaults to 1h0m0s.
   `--reboot-sentinel-command` replaces the file check with a command.
2. The lock. kured stores the lock as the annotation
   `weave.works/kured-node-lock` on its own DaemonSet, not on a Node. The
   annotation holds the name of the node that holds the lock. `--concurrency`
   defaults to 1, so one node at a time takes it.
3. The cordon and the drain. The node holding the lock is cordoned and
   drained. `--drain-timeout` sets how long the drain may run. Its default,
   0, means no limit.
4. The reboot. kured runs `--reboot-command`. Its default is
   `/bin/systemctl reboot`. With `--reboot-method` at its default, `command`,
   kured runs the command through `/usr/bin/nsenter -m/proc/1/ns/mnt --`, so
   it enters the host's mount namespace and runs there. The command string is
   split with shlex. The other value for `--reboot-method` is `signal`.
5. The wait. When the command returns, kured logs `Waiting for reboot` and
   keeps logging it. It does not notice the node come back. A restart of the
   kured Pod is what moves it on.
6. The release. When a kured that holds the lock starts, it uncordons its
   node, unless the lock records that the node was already cordoned when the
   lock was taken, and then releases the lock. Its first check after a start
   waits a random delay of up to one minute.

The docs are the place to check each flag. The
[configuration reference][kured-cfg] lists `--reboot-sentinel`,
`--lock-release-delay`, `--ds-name` and `--ds-namespace` with their defaults.
`--force-reboot` reboots a node even if its drain fails or times out, so read
its entry before you set it. `--annotate-nodes` puts two kured annotations on
a node while it reboots, and the lab turned it on.

`--lock-ttl` defaults to 0, which disables it. With a TTL set, another node
can take over a lock that a killed node still holds. Without it, a lock held
by a node that died stays until someone removes it. The
[operation page][kured-op] describes the manual unlock, which removes the
annotation from the DaemonSet.

The command is a good way to test a setup before a real reboot. Set it to
something harmless and nothing reboots, but kured still takes the lock, drains
the node and sees the sentinel. The lab did this. Its command was
`rm -f /var/run/reboot-required; date -u > /var/run/p19-04-fake-reboot`, run
through the nsenter prefix above. It cleared the sentinel and wrote a
timestamp into a file on the host. The lab also set `--period=10s`, so it did
not wait an hour for each check.

Lab step 22 raised the sentinel on two workers at once. The DaemonSet's lock
annotation named worker3, which was cordoned, and its Pods moved to worker2.
Step 23 pulled the kured logs. Among them were `Draining node
p19-04-nodes-worker3`, `Reboot required`, `Triggering reboot for node
p19-04-nodes-worker3` and `Waiting for reboot` from the worker3 kured, and
`Lock already held: p19-04-nodes-worker3` from the worker2 kured. Step 24
restarted the worker3 kured by deleting its Pod, the way a real reboot would.
The node was back after 43 seconds. Step 25 showed the lock pass to worker2,
which drained and took its turn. The lock annotation was empty when the run
ended.

The lab ran kured 1.23.0, published on 2026-06-30. Its [installation
page][kured-install] lists the expected Kubernetes versions as 1.35.x, 1.36.x
and 1.37.x, and the lab ran it on Kubernetes 1.37.0. The lab's manifest is
the release's [kured-1.23.0-combined.yaml][kured-manifest], changed as
follows. The objects move to their own namespace. The control-plane
toleration becomes a node affinity. The image is pinned by digest. The Pod
gets a `seccompProfile` and resource limits. The reboot command and the check
period are replaced. The release file has the SHA-256
`8572f7f2118ae7c943e9a3624f2385162ff9ec4e49283b65fd0c091714a2c662`. Check the
digest of any copy you download before you apply it.

kured needs privilege, and this is the one place in this chapter where a
namespace is not `restricted`. The release manifest sets `hostPID: true`, runs
the container with `privileged: true`, and mounts a `hostPath` of `/var/run`
at `/sentinel`. The lowest Pod Security level it runs under is `privileged`.
The namespace needs that enforce label. Lab step 21 shows the admission
warning for `restricted:latest` that the DaemonSet does not meet. It lists the
host namespaces, the privileged container, the missing
`allowPrivilegeEscalation: false`, the capabilities that are not dropped, the
`hostPath` volume and the missing `runAsNonRoot: true`. Those are the fields
the [baseline][baseline] requires, and this DaemonSet does not carry them, so
the exception is real.

Record the exception in the registry, with its reason, this chapter and an
expiry within 12 months. How the registry works is in [05.09][c-05-09]. Keep
the privilege in the kured namespace and out of the workloads it reboots.

The RBAC in the same manifest is also broad. Its ClusterRole lets kured get
and patch Nodes, list, get and delete Pods, get DaemonSets, and create
`pods/eviction`. That means kured can evict Pods on any node in the cluster,
not only the one it is draining. Its Role lets it update its own DaemonSet,
which is where the lock lives. Read the manifest before you apply it, and
treat the kured ServiceAccount as a privileged identity.

### Graceful node shutdown

A graceful node shutdown is the kubelet's response to the host going down. It
takes a systemd inhibitor lock, so systemd waits for the kubelet to stop Pods
before it powers the node off. The docs say the feature "depends on systemd
since it takes advantage of systemd inhibitor locks". It needs two kubelet
settings, and both default to zero, which leaves the feature inactive:

- `shutdownGracePeriod`: the total time for the shutdown.
- `shutdownGracePeriodCriticalPods`: the part of that time kept for critical
  Pods. Regular Pods get the rest.

Both must be non-zero. With `shutdownGracePeriod: 30s` and
`shutdownGracePeriodCriticalPods: 10s`, regular Pods get 20 seconds and
critical Pods get 10. The [node shutdown page][node-shutdown] and the
[kubelet configuration reference][kubelet-api] give these fields. The kubelet
configuration file and its drop-in directory are in [19.01][c-19-01].

The feature gate `GracefulNodeShutdown` is Beta and on by default since 1.21,
as the [feature gates reference][feature-gates] lists it. The gate turns the
feature on, but the two settings above still have to be non-zero before
anything happens.

`shutdownGracePeriodByPodPriority` splits the time by Pod priority instead of
by the critical flag. Its gate, `GracefulNodeShutdownBasedOnPodPriority`, is
Beta since 1.24 and on by default. The docs give this fragment as an example
of what the settings could look like. Choose your own values from your
workloads, not from it.

```yaml
# Fragment of a KubeletConfiguration, from the node shutdown page. Not a
# manifest, and not run in the lab.
shutdownGracePeriodByPodPriority:
  - priority: 100000
    shutdownGracePeriodSeconds: 10
  - priority: 10000
    shutdownGracePeriodSeconds: 180
  - priority: 1000
    shutdownGracePeriodSeconds: 120
  - priority: 0
    shutdownGracePeriodSeconds: 60
```

While the shutdown runs, the node's Ready condition is False with the reason
`node is shutting down`, and the scheduler honours it and places no new Pods
there. Pods the kubelet evicts show as Terminated, with the message "Pod was
terminated in response to imminent node shutdown."

One caution from the docs matters for uptime and for security alike. On
Debian, unattended-upgrades sets a logind maximum delay of 30 seconds. A
`shutdownGracePeriod` longer than that fails to take its lock unless the file
that sets the delay is linked to `/dev/null`, as the docs describe. Read that
section before you set the values on a Debian node, or the settings will do
nothing on the node you care about.

The lab checked the kubelet's own view. Lab step 26 read the settings from the
kubelet's `/configz` endpoint through the API server proxy, and both showed
`0s`. Lab step 27 then set `shutdownGracePeriod: 30s` and
`shutdownGracePeriodCriticalPods: 10s` on a kind worker and restarted its
kubelet. The `/configz` endpoint showed the new values. The kubelet logged
`Creating node shutdown manager`, then `Failed to start node shutdown manager`
with the error `dial unix /var/run/dbus/system_bus_socket: connect: no such
file or directory`. The node stayed Ready.

A kind node has no D-Bus socket, so it cannot take an inhibitor lock, and this
lab cannot show a graceful shutdown. What it shows is the settings reaching
the kubelet and the failure that follows when the kubelet has no logind to
talk to. On a real node, check the same two things: the settings in `/configz`,
and a kubelet log that reaches `Creating node shutdown manager` without the
`Failed to start` line.

### NodeLifecycleConditions

NodeLifecycleConditions report that a Node is in a lifecycle event: a drain,
a planned maintenance window, or a graceful shutdown. The feature is Alpha
since Kubernetes 1.37 and off by default. It defines five well-known condition
types: `DrainInProgress`, `Drained`, `MaintenancePlanned`,
`MaintenanceInProgress` and `GracefulNodeShutdownInProgress`. An administrator
or a controller the administrator authorises writes them. Core workload
controllers do not change their behaviour based on these conditions, so
setting one does not drain the node or hold back a Pod. The [node lifecycle
conditions reference][nlc] and the [v1.37 release blog][nlc-blog] describe
them. Not run in this lab.

## An unplanned loss: a node that stops answering

A worker can stop without asking first. Its power fails, its network is cut,
or its kernel hangs. From the control plane each of these looks the same: the
kubelet stops reporting, and the node's Lease stops being renewed. Nothing on
the node is drained, and nothing on it is told to stop.

The timeline from the first silence to the Pods on the node going Terminating
is in [08.03][c-08-03-runbook], under "A NotReady node: the runbook". That
runbook also covers the `tolerationSeconds: 20` the lab gives its workload
Pods. This section does not repeat that timeline. It picks up where the
runbook stops: the StatefulSet Pod, the volume it holds, and the steps that
release both safely.

The lab makes the loss with `docker stop` on the worker that holds `db-0`, a
StatefulSet Pod with a volume from a CSI driver. To the control plane that
silence is the same as a dead machine.

### What the control plane does, and what it will not

Most Pods on a silent node are evicted once their `tolerationSeconds` run out,
and their controllers start replacements elsewhere. A StatefulSet Pod does not
follow that path. It has a stable name and, usually, a volume that belongs to
that one Pod. The StatefulSet creates a replacement only when the old Pod is
gone, because two Pods with one name and one volume would break the guarantee
the StatefulSet exists to give ([01.05][c-01-05]).

The kubelet is the component that would confirm the containers have stopped.
On a lost node it cannot answer, so the Pod stays in `Terminating` and the
StatefulSet makes no replacement. The Kubernetes docs on force deleting a
StatefulSet Pod say that force deletion "has the potential to violate" the
at-most-one guarantee. They also list the three ways a Pod on an unreachable
node leaves: the Node object is deleted, the kubelet answers again, or someone
force deletes the Pod ([force delete a StatefulSet Pod][force-delete]).

None of the three happens on its own. The control plane will not make that
call for you, and that is the right default for a database. The rest of this
section covers the operator's choices: when to tell the cluster the node is
gone, and what each choice costs. Lab steps 11 and 12 show the stuck Pod.

### The out-of-service taint

The out-of-service taint is the operator's signal that a node is down and
will not come back as it was. Its key is `node.kubernetes.io/out-of-service`,
and its effect is `NoExecute` or `NoSchedule`. The [labels, annotations and
taints reference][taints] shows `node.kubernetes.io/out-of-service:NoExecute`.
The lab used the value `nodeshutdown` as well. The value is a convention from
the design work ([KEP 2268][kep-2268]), and no controller reads it. The attach-detach reconciler
tests that the key exists and nothing else, as of v1.37.0
([reconciler.go][reconciler]).

The feature behind the taint is non-graceful node shutdown. It has been Stable
since 1.28. The gate for the volume part, `NodeOutOfServiceVolumeDetach`, was
Alpha in 1.24, Beta in 1.26, and was removed in 1.32 ([removed feature
gates][gates-removed]).

With the taint on, Pods without a matching toleration are forcefully deleted,
and volume detach starts at once instead of after the timeout described
below. The docs describe this in two phases. In the lab the replacement
`db-0` was created within 19 seconds of the taint (step 13). Its attachment
stayed until a manual step, described below.

The taint is also the step that can corrupt data. It tells the cluster the
node is off. If the node is only cut off from the control plane, its kubelet
may still be running the container and writing to the volume. Then two writers
exist at once: the Pod on the lost node, and the replacement the cluster
starts from the same volume. Before you add the taint, verify that the node is
shut down or powered off and not restarting. Remove the taint afterwards. The
docs put the stakes plainly: "Deviation from the steps documented above can
result in data corruption" ([non-graceful node shutdown][node-shutdown]).

What proves that a node is off depends on where it runs. In the lab it is
`docker inspect` on the node's container, which answers `exited`. On a cloud
VM it is the provider's console or API. On a bare-metal machine it is the
baseboard management controller. The lab did not test the partitioned case,
because `docker stop` really stops the node.

### Force detach on timeout, and the flag that turns it off

The taint is one of two ways the cluster releases a volume from a node it
cannot reach. The other runs on a timer. The attach-detach controller gives a
Pod deletion six minutes to succeed. The [node shutdown page][node-shutdown]
describes the rule this way:

> In any situation where a pod deletion has not succeeded for 6 minutes,
> kubernetes will force detach volumes being unmounted if the node is
> unhealthy at that instant.

The docs add that a workload still running on the node that uses a
force-detached volume violates the CSI specification, and the volume might
encounter data corruption.

The six minutes is a constant in the controller. In
[attach_detach_controller.go at v1.37.0][adc], the default timer config sets
`ReconcilerMaxWaitForUnmountDuration` to `6 * time.Minute`. As of 1.37,
2026-12-12, no flag changes that value.

The flag that turns the timer off is `--disable-force-detach-on-timeout` on
`kube-controller-manager`. Its default is `false`, so the timer runs. The flag
arrived in v1.30.0 with [commit 13dddca6a][flag-commit] of 2024-02-22. It is a
flag, not a feature gate. Its help text reads:

> Prevent force detaching volumes based on maximum unmount time and node
> status. If this flag is set to true, the non-graceful node shutdown feature
> must be used to recover from node failure.

The help text links to a docs page that returns 404 as of 1.37, 2026-12-12.
Cite the [node shutdown page][node-shutdown] for the behaviour instead.

The trade is plain. With the flag set to `true`, the cluster never force
detaches on its own, so a dead node keeps its volumes until an operator acts.
The taint above is then the only recovery path. Set the flag on purpose, and
only with a runbook that uses the taint. The lab did not wait out the six
minutes. Step 12 shows that the controller manager's static Pod manifest sets
no attach-detach flag, so the default applies.

### The VolumeAttachment, and the attacher it needs

Attaching a CSI volume to a node is a step separate from mounting it, and the
cluster records it as a `VolumeAttachment` object. Whether that object is
created depends on the driver. The CSIDriver field `attachRequired` decides
it, and it defaults to `true`. When the field is `true`, the attach-detach
controller creates a `VolumeAttachment` and waits for an external attacher to
act on it. The API reference says: "If the value is specified to false, the
attach operation will be skipped. Otherwise the attach operation will be
called." The field is immutable ([CSIDriver reference][csidriver]).

The lab read the field on its hostpath driver in step 7, and it came back
`attachRequired=true`. The driver's Kubernetes 1.35 deployment sets no
`attachRequired`, so the value is `true` ([deploy tree at v1.19.0][hp-deploy]).

The attacher sidecar puts a finalizer on the `VolumeAttachment`, here
`external-attacher/hostpath-csi-k8s-io`. The finalizer stays until
`ControllerUnpublishVolume` succeeds. The CSI spec sets the order: it "MUST be
called after all `NodeUnstageVolume` and `NodeUnpublishVolume` on the volume
are called and succeed" ([CSI spec][csi-spec]). A node that is gone cannot run
its node steps, so the attachment waits on a controller call that may never
succeed.

The hostpath plugin has a switch for this. `--enable-attach`, default `false`,
turns on the controller publish and unpublish calls. Without it, the attacher
marks the `VolumeAttachment` attached with no finalizer, which is what the
lab's first run showed, and the object vanished when the taint was added. With
it on, `ControllerUnpublishVolume` answers NotFound when the node ID in the
request is not the plugin's own node
([controllerserver.go at v1.19.0][hp-server]). That is why the lab's
attachment stayed after the taint, and why the attacher kept logging the
error (step 13b). A driver that detaches through a cloud API would not behave
this way, so treat that part as a property of this node-local test driver, not
of Kubernetes.

The lab released the attachment by hand, in step 13c, by removing the
finalizer. This is safe only when the volume and its node are gone for good.
It skips the driver's unpublish call. Do it only after you have shown that
nothing still uses the volume and that the node is off for good. The lab could
do it because its hostpath volume was a directory on a node it had already
stopped for good. The storage side of attach and detach is in
[chapter 03.06][c-03-06].

### Replacing a node: what goes with the Node object

The cluster treats the Node object as the node. It is removed only when
someone deletes it. The docs say: "You, or a controller, must explicitly
delete the Node object" ([Nodes][nodes-docs]).

Deleting it is the step that lets the cluster forget the old machine. Some
state goes with it, and some stays behind.

Its Lease goes. Each node has a Lease in `kube-node-lease`, owned by the Node
object. Once the Node is deleted, the Lease is garbage collected. After the
lab's delete (step 16), the Lease list shows only the two live nodes.

Its labels and taints do not come back. The lab's replacement is a new Node
with a new UID, a new Lease and a new certificate request. It has none of the
labels or taints an administrator added to the old one. A Deployment that
selects the old pool label stays Pending until someone labels the new Node.
The out-of-service taint is gone with the old object, and nothing puts it
back.

Its certificate signing requests stay. The old node's requests are still
listed after the Node is gone. The cluster collects them later: approved,
denied and failed requests after 1 hour, pending requests after 24 hours, and
all of them when the certificate expires ([certificate signing
requests][csr-docs]).

The new machine joins with a bootstrap token. The kubelet uses that token for
TLS bootstrap, which means it submits a certificate signing request for its
own client certificate. That request is the new entry in the list.

The lab's replacement is a kind node, and kind's node is a container. The lab
starts a node container with kind's cluster label, so `kind delete cluster`
still removes it. It then runs `kubeadm join` inside the container, with a
join command from `kubeadm token create --print-join-command`. The node image
is the 1.37.0 kind image, `kindest/node:v1.37.0`, pinned by digest.

On a real machine the outline is the same. Install the kubelet, join with a
fresh token, and then label and taint the Node again. How the machine is
provisioned is a separate question. Chapter [10.08][c-10-08] covers
self-managed and bare-metal nodes. Machines as objects, replaced through
Cluster API, are in chapter [19.08][c-19-08]. On a managed
platform the node pool can replace the machine for you. That is described
under [Auto-repair on managed platforms][c-08-03-autorepair] in 08.03.

The lab's volume shows the last trap. The provisioner's topology gate gives
the hostpath PersistentVolume a node affinity to the lost node, so the
replacement Pod stays Pending: the scheduler reports that one node did not
match the volume's node affinity (step 14). A local volume pinned to the lost
node cannot follow its Pod, which is why stateful replacement needs storage
that can move.

## Hands-on: a lost node and a replaced node on a kind cluster

**Run it with its script.** The blocks below show what
[labs/19-04.sh](../examples/security-lab/labs/19-04.sh) runs, so do not paste
them as they stand.

This lab drains a worker, loses a worker, replaces it, reboots two workers
under a lock and reads the shutdown settings. It runs on a kind cluster of
three nodes and quotes a recorded transcript. Part 1 shows the eviction API
directly, with a PodDisruptionBudget that allows one disruption. Parts 2 and 3
stop a worker that holds a StatefulSet Pod with a volume, then delete the Node
object and join a new one. Part 4 runs kured. Part 5 reads the graceful
shutdown settings.

### Lab header

- **Tier.** A, partly run. The lab runs on a kind cluster. A real reboot and a
  real shutdown are cited, not run (see [Cited, not run](#cited-not-run)).
  Run it only against clusters you own. It creates its own cluster, so none of
  yours is touched.
- **Run it.** From the repository root, `bash
  full-guide/examples/security-lab/labs/19-04.sh`. The script defines `run`
  and `each` (print a command, then run it), `evict`, `csrs`, `finish` and
  `footprint`. It sets `CP`, `W1`, `W2` and `W3` to the control-plane and
  worker container names, and `H1` and `O1` to the first and the other kured
  node. The chapter uses them as the script does.
- **Versions.** kind v0.33.0, kubectl v1.37.2. Kubernetes v1.37.0, from the
  node image `kindest/node:v1.37.0` pinned by digest in the script
  (`sha256:a1ed56cf...`). kured 1.23.0. csi-driver-host-path v1.19.0, with the
  plugin at v1.18.0, the node driver registrar at v2.18.0, the attacher at
  v4.13.0 and the provisioner at v6.4.0. busybox 1.36, by digest. The script
  pins every third-party image by digest and keeps the tag in a comment.
- **Downloads.** Step 1 downloads kind and kubectl at pinned releases and
  checks each file's SHA-256 against the pin and against the checksum file the
  project publishes beside the release.
- **Where it was recorded.** The transcript header reads "Runner recording".
  The [GitHub Actions run][run] used a GitHub-hosted runner with 4 vCPU and
  about 15 GiB of memory, on Ubuntu 26.04.1 LTS with Docker 29.4.2. The lab is
  marked heavy, so the harness sends it to a runner and not to the lab host.
  The cluster is named `p19-04-nodes`, and no cloud account is used. The
  script ran four times. Runs 1 and 2 changed it, run 3 was clean, and run 4
  re-recorded run 3's script under the file name this chapter has. The script
  was edited once after run 4, only to write the two namespace names
  `p19-04-csi` and `p19-04-kured` literally and to split the `csi.yaml`
  heredoc in two. Nothing that runs changed, but the committed script is not
  byte-identical to the one recorded.
- **Memory.** The node containers used about 0.9 GiB. Two samples were taken:
  568, 190 and 145 MiB at step 9 (903 MiB in all), and 609, 165 and 157 MiB at
  step 28 (931 MiB in all). These are two samples, not a continuous peak. The
  pressure line read `some avg10=0.00` both times. At most three node
  containers ran at once, because the lost worker is removed before its
  replacement starts. The figure covers the node containers only, so check what
  your host has free for Docker as well.
- **Script and transcript.** [labs/19-04.sh][script] (758 lines) and
  [evidence/19-04.txt][transcript] (453 lines).
- **Touches.** One kind cluster and one extra node container. Namespaces
  `p19-04-evict`, `p19-04-db` and `p19-04-replace` run at `restricted`, with a
  default-deny NetworkPolicy. `p19-04-csi` and `p19-04-kured` run at
  `privileged`, each labelled for exactly that and each with an entry in the
  [exceptions registry][c-05-09]. The two privileged namespaces carry no
  NetworkPolicy. Their Pods call the API server, and a default-deny egress
  would need an allow to it, which this lab does not write. Add one before
  using either component outside a lab. The script deletes the cluster and the extra
  container when it exits.
- **Remote engine.** The script refuses to run when `DOCKER_HOST` is set or the
  Docker context points at a remote engine. The node faults are `docker stop`
  and `docker exec` on the machine that runs kind, so a remote engine would
  fault the wrong machine.
- **What a kind node is.** A kind node is a container that shares the host
  kernel. It has no real power-off, no systemd inhibitor lock and no reboot.
  When the lab stops a node, it stops a container. The steps show how
  Kubernetes reacts. They do not show a machine losing power.
- **etcd.** The control plane's etcd runs with `unsafe-no-fsync`, because the
  cluster is disposable and the lab host's disk is slow. Never copy that
  setting to a cluster whose data you need.
- **What did not work the first time.** Four things.
  - hostpath does not advertise attach by default, so the first run's
    VolumeAttachment had no finalizer and vanished the moment the taint was
    added. The lab now starts the plugin with `--enable-attach`.
  - With attach on, the VolumeAttachment stays after the taint, because the
    replacement plugin answers NotFound to the detach request. Step 13c removes
    the finalizer by hand and labels it deliberate. See the [driver
    source][hp-server].
  - The first `evict` helper glued the 201 and 429 bodies together, and a Pod
    table showed `Running` for a Terminating Pod because it printed
    `status.phase`. Both are fixed.
  - Applying the two privileged namespaces prints a PodSecurity warning that
    lists what `restricted` would refuse. The warning stays in the transcript
    on purpose, as evidence of what the exception costs.

The transcript header also prints "a kind cluster of 0 nodes, Kubernetes" with
no version and no runtime. The recording harness writes those fields, not the
script, and they are blank here. Read the versions from the list above.

### Set-up: the tools and the cluster

Step 1 checks the kind and kubectl binaries against their published SHA-256
sums. The script prints one line for each. Both sums match the pins.

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

Confirm the versions you installed.

```bash
kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

Step 2 creates the cluster from the script's kind config: one control plane
and two workers. The config also mounts the guide's PodSecurity admission
configuration into the control plane, so `restricted` is the cluster default,
and it sets `unsafe-no-fsync` on etcd. The script reports the cluster ready
after 47 seconds.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```
Creating cluster "p19-04-nodes" ...
Set kubectl context to "kind-p19-04-nodes"
```

Check that all three nodes are Ready.

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                         STATUS   ROLES           AGE   VERSION
p19-04-nodes-control-plane   Ready    control-plane   27s   v1.37.0
p19-04-nodes-worker          Ready    <none>          13s   v1.37.0
p19-04-nodes-worker2         Ready    <none>          13s   v1.37.0
```

### Part 1: the eviction API

An Eviction is "like performing a policy-controlled DELETE". It respects
PodDisruptionBudgets and `terminationGracePeriodSeconds` ([API-initiated
eviction][evict]). [06.05][c-06-05] makes this call with `kubectl create --raw`
and shows only the one-line refusal. This part adds the HTTP status codes, the
full Status bodies and `--disable-eviction`. It calls the eviction endpoint
directly, so you can see each answer.

Step 3 starts three Pods of one Deployment on `p19-04-nodes-worker2`, with a
PodDisruptionBudget that has `minAvailable: 2`. Before the apply, the script
creates the namespace with its Pod Security labels and a default-deny
NetworkPolicy. The Pods only sleep and nothing talks to them, so no allow rule
is needed.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-04-evict
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-04-evict
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

<!-- gate: output -->
```
namespace/p19-04-evict created
networkpolicy.networking.k8s.io/default-deny created
```

The script writes `web.yaml` from a shell function, in flow style. This is the
same manifest in block style. It carries the [baseline][baseline]. Busybox
declares no user, so the lab runs it as the numeric user `nobody`, 65534, and
the Pod pins a node with `nodeSelector` so the budget and the drain meet on
one worker.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p19-04-evict
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p19-04-evict
spec:
  replicas: 3
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      nodeSelector:
        kubernetes.io/hostname: p19-04-nodes-worker2
      containers:
        - name: app
          # busybox 1.36
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["sh", "-c", "sleep 8; touch /tmp/ready; sleep 3600"]
          readinessProbe:
            exec:
              command: ["cat", "/tmp/ready"]
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 8Mi
            limits:
              memory: 16Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: web
  namespace: p19-04-evict
spec:
  minAvailable: 2
  selector:
    matchLabels:
      app: web
```

A Pod becomes Ready 8 seconds after it starts, so the rollout takes a few
seconds. The lab reuses this one Deployment shape for every workload it
starts. Later steps change only the name, the replica count and the one
scheduling field, and they say which.

```bash
kubectl apply -f web.yaml
```

<!-- gate: output -->
```
serviceaccount/web created
deployment.apps/web created
poddisruptionbudget.policy/web created
```

Wait for the rollout, then read the budget.

```bash
kubectl -n p19-04-evict rollout status deploy/web --timeout=180s
```

<!-- gate: output -->
```
Waiting for deployment "web" rollout to finish: 0 of 3 updated replicas are available...
Waiting for deployment "web" rollout to finish: 1 of 3 updated replicas are available...
Waiting for deployment "web" rollout to finish: 2 of 3 updated replicas are available...
deployment "web" successfully rolled out
```

```bash
kubectl -n p19-04-evict get pdb web
```

<!-- gate: output -->
```
NAME   MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
web    2               N/A               1                     12s
```

With three healthy Pods and `minAvailable: 2`, the budget allows one
disruption. Step 4 asks for two evictions in a row. The helper `evict` sends
each one to the eviction endpoint through `kubectl proxy`, which uses your
kubeconfig, so no token goes on a command line. It prints the HTTP status and
the response body. `P1` and `P2` are the names of two of the Deployment's
Pods, set after the helper.

```bash
kubectl proxy --port=0 >proxy.log 2>&1 &
until grep -q 'Starting to serve' proxy.log; do sleep 0.2; done
PROXY=$(sed -n 's/.*Starting to serve on //p' proxy.log | head -1)
evict() {
  printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$2" "$1" >evict.json
  local code
  code=$(curl -s -o evict.out -w '%{http_code}' -H 'Content-Type: application/json' -X POST "http://$PROXY/api/v1/namespaces/$1/pods/$2/eviction" -d @evict.json)
  echo "HTTP $code"; cat evict.out; echo
}
P1=$(kubectl -n p19-04-evict get pods -l app=web -o jsonpath='{.items[0].metadata.name}')
P2=$(kubectl -n p19-04-evict get pods -l app=web -o jsonpath='{.items[1].metadata.name}')
```

The first one is allowed. The second one is refused, because the budget has
nothing left to give.

```bash
evict p19-04-evict "$P1"
```

<!-- gate: output -->
```
HTTP 201
{
  "kind": "Status",
  "apiVersion": "v1",
  "metadata": {},
  "status": "Success",
  "code": 201
}
```

```bash
evict p19-04-evict "$P2"
```

<!-- gate: output -->
```
HTTP 429
{
  "kind": "Status",
  "apiVersion": "v1",
  "metadata": {},
  "status": "Failure",
  "message": "Cannot evict pod as it would violate the pod's disruption budget.",
  "reason": "TooManyRequests",
  "details": {
    "causes": [
      {
        "reason": "DisruptionBudget",
        "message": "The disruption budget web needs 2 healthy pods and has 2 currently"
      }
    ]
  },
  "code": 429
}
```

The body names the refusal in `reason: TooManyRequests`, and the cause in
`details.causes[0].reason: DisruptionBudget`. The server answered the allowed
eviction with 201. The [eviction docs][evict] list 200 OK for an allowed
eviction. Read the status code from the response, not from the table.

Read the budget again. It now allows nothing.

```bash
kubectl -n p19-04-evict get pdb web
```

<!-- gate: output -->
```
NAME   MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
web    2               N/A               0                     15s
```

**Step 5 (deliberate).** Now drain `p19-04-nodes-worker2` through eviction.
The Pod evicted in step 4 has been replaced and is Ready, so the budget allows
one disruption again. The drain evicts one Pod and then waits for it to
terminate. The Pod's 30-second grace period outlasts `--timeout=20s`, so the
drain gives up. The last three lines show the failures. The first is the
termination wait. The other two are evictions the budget refused until the
timeout. The `grep` removes the per-Pod "evicting" lines.

```bash
kubectl drain p19-04-nodes-worker2 --ignore-daemonsets --delete-emptydir-data --timeout=20s 2>&1 | grep -v '^evicting pod' | tail -3
```

<!-- gate: output -->
```
error when waiting for pod "web-64c9484fbc-4qtvp" in namespace "p19-04-evict" to terminate: context deadline exceeded
error when evicting pods/"web-64c9484fbc-z6xmd" -n "p19-04-evict": global timeout reached: 20s
error when evicting pods/"web-64c9484fbc-hdspj" -n "p19-04-evict": global timeout reached: 20s
```

This is the behaviour you want. The budget held the workload at two healthy
Pods, and the drain could not take the node away from it. The replacement for
the evicted Pod cannot start, because the drain cordoned the only node the
Deployment may use. That is why the budget reads two healthy and none allowed
in step 6. The refused drain
is shown in [08.01][c-08-01] and the budget is designed in [06.05][c-06-05],
so this chapter does not explain the refusal again.

**Step 6 (deliberate).** `kubectl drain --disable-eviction` makes drain use
delete for every Pod. The [kubectl drain reference][drain] says it "will
bypass checking PodDisruptionBudgets, use with caution". Do not use it on a
workload you need to keep available. The transcript shows why. First, read the
budget.

```bash
kubectl -n p19-04-evict get pdb web -o custom-columns=NAME:.metadata.name,MIN-AVAILABLE:.spec.minAvailable,HEALTHY:.status.currentHealthy,ALLOWED:.status.disruptionsAllowed
```

<!-- gate: output -->
```
NAME   MIN-AVAILABLE   HEALTHY   ALLOWED
web    2               2         0
```

Now drain with `--disable-eviction`.

```bash
kubectl drain p19-04-nodes-worker2 --ignore-daemonsets --delete-emptydir-data --disable-eviction --timeout=60s 2>&1 | tail -2
```

<!-- gate: output -->
```
pod/web-64c9484fbc-z6xmd deleted
node/p19-04-nodes-worker2 drained
```

Read the budget again after a short wait.

```bash
sleep 3; kubectl -n p19-04-evict get pdb web -o custom-columns=NAME:.metadata.name,MIN-AVAILABLE:.spec.minAvailable,HEALTHY:.status.currentHealthy,ALLOWED:.status.disruptionsAllowed
```

<!-- gate: output -->
```
NAME   MIN-AVAILABLE   HEALTHY   ALLOWED
web    2               0         0
```

HEALTHY went from 2 to 0. The budget was not asked, so it had no say. Check
where the Deployment's Pods are now.

```bash
kubectl -n p19-04-evict get pods -l app=web -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
NAME                   PHASE     NODE
web-64c9484fbc-gvw4d   Pending   <none>
web-64c9484fbc-ls2fj   Pending   <none>
web-64c9484fbc-nfk9v   Pending   <none>
```

The Pods are Pending with no node. The drain cordoned `p19-04-nodes-worker2`,
and the Deployment pins its Pods to that node, so nothing can schedule them.
With eviction, the budget refused the second disruption and kept two Pods
running. With `--disable-eviction`, drain deleted the Pods on the node without
asking the budget, and HEALTHY fell from 2 to 0. The script then uncordons the
node and deletes the namespace, which the transcript does not show.

### Part 2: a worker lost with a CSI volume

Part 1 drained a worker on purpose, and the eviction API refused a Pod whenever
the budget had no disruption left. This part does not drain. The worker stops
and answers nothing. The database Pod writes to a volume from the Container
Storage Interface (CSI), and that volume is attached to the worker that is
about to fail.

The CSI specification says the detach call, `ControllerUnpublishVolume`, "MUST
be called after all `NodeUnstageVolume` and `NodeUnpublishVolume` on the
volume are called and succeed" ([CSI spec][csi-spec]). Keep that order in
mind. This part shows what happens when the worker that must make those calls
is gone.

The lab uses csi-driver-host-path, a sample driver from the kubernetes-csi
project ([deployment][hp-deploy]). Its volumes are host directories, so its
Pods need `hostPath` volumes and a privileged container.

**Step 7: install the plugin into its own namespace.** The lab cordons the
second worker for the install, so the plugin lands on the first, and uncordons
it afterwards. The plugin is applied from `csi.yaml`, which the script writes.
The full manifest, about 110 lines, is in `labs/19-04.sh` from the line
`cat >csi.yaml` to the `YAML` line that closes it, and this chapter shows only
the parts that matter to it. It is not a copy of an upstream file. It is
adapted from the csi-driver-host-path v1.19.0 tree `deploy/kubernetes-1.35/hostpath`
([deployment][hp-deploy]). The lab's version runs one replica, adds
`--enable-attach`, drops upstream's livenessprobe and resizer sidecars, and
makes the three remaining sidecars non-privileged (`runAsUser: 0`, no
privilege escalation, all capabilities dropped). Upstream sets every sidecar
`privileged: true`, with a comment that non-privileged sidecars cannot reach
the socket. In the lab the sidecars run as root, and the transcript shows
them reaching the socket and the driver registering. Only the plugin container
is privileged. It has the namespace labelled `privileged`, the driver's RBAC, the
CSIDriver, a StorageClass, and one StatefulSet that holds the plugin and the
attacher, provisioner and registrar sidecars. The first object matters most,
because a third-party install labels its namespace before anything runs in it.
The plugin bind-mounts under `/var/lib/kubelet` with `Bidirectional`
propagation, which needs a privileged container, so only `enforce` is lowered:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-04-csi
  labels:
    # Privileged, for exactly this: the plugin bind-mounts under
    # /var/lib/kubelet with Bidirectional propagation. The exception is in
    # security/namespace-exceptions.yaml.
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
```

The namespace sets no `audit` or `warn` label, so both come from the cluster
default of `restricted`, and the apply prints what `restricted` would refuse.
Two more lines of the manifest matter to this chapter.
The plugin starts with `--enable-attach`, so that the attacher puts a finalizer
on each VolumeAttachment, and the provisioner starts with
`--feature-gates=Topology=true`, so that each volume gets a node affinity.

The namespace `p19-04-csi` carries no NetworkPolicy. Its Pods call the API
server, and a default-deny egress would need an allow to it, which this lab
does not write. Add one before using this component outside a lab.

```yaml
# Fragment of csi.yaml: the plugin container's arguments. Not a manifest.
args: ["--drivername=hostpath.csi.k8s.io", "--v=4", "--enable-attach",
       "--endpoint=$(CSI_ENDPOINT)", "--nodeid=$(KUBE_NODE_NAME)"]
```

```bash
kubectl apply -f csi.yaml
kubectl -n p19-04-csi rollout status sts/csi-hostpathplugin --timeout=240s
kubectl -n p19-04-csi get pod csi-hostpathplugin-0 -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,NODE:.spec.nodeName
kubectl get csidriver hostpath.csi.k8s.io -o jsonpath='attachRequired={.spec.attachRequired}{"\n"}'
kubectl get csinode -o custom-columns=NODE:.metadata.name,DRIVERS:.spec.drivers[*].name
```

<!-- gate: output -->
```
namespace/p19-04-csi created
serviceaccount/csi-hostpathplugin created
clusterrole.rbac.authorization.k8s.io/p19-04-csi-hostpathplugin created
clusterrolebinding.rbac.authorization.k8s.io/p19-04-csi-hostpathplugin created
role.rbac.authorization.k8s.io/csi-hostpathplugin created
rolebinding.rbac.authorization.k8s.io/csi-hostpathplugin created
csidriver.storage.k8s.io/hostpath.csi.k8s.io created
storageclass.storage.k8s.io/p19-04-hostpath created
# ...
statefulset.apps/csi-hostpathplugin created
# ...
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
# ...
NAME                   READY                 NODE
csi-hostpathplugin-0   true,true,true,true   p19-04-nodes-worker
# ...
attachRequired=true
# ...
NODE                         DRIVERS
p19-04-nodes-control-plane   <none>
p19-04-nodes-worker          hostpath.csi.k8s.io
p19-04-nodes-worker2         <none>
```

The warning on the apply is cut from the block above. It is the apply's record
of what the `restricted` level would refuse: privileged containers, privilege
escalation, capabilities that are not dropped, `hostPath` volumes, containers
that may run as root, and `runAsUser=0` on three containers. The plugin's
manifest sets these. The Pods start, so the namespace does not enforce
`restricted`. The exception goes in the registry with a reason and an expiry
date you can act on.

CSINode shows the driver on the first worker only. The CSIDriver says
`attachRequired=true`, so the attach-detach controller creates a
VolumeAttachment for each volume and waits for the external attacher. The
field cannot be changed after install ([CSIDriver reference][csidriver]).

**Step 8: a database Pod with a 64Mi volume, and the attachment that holds
it.** The database is the StatefulSet `db`, with one Pod, `db-0`. Its volume
comes from the `p19-04-hostpath` storage class that step 7 created. The
script creates the namespace `p19-04-db` the way it created `p19-04-evict`,
then writes `db.yaml`. The Pod's two tolerations shorten the wait that
[08.03][c-08-03-runbook] explains, so `db-0` reaches Terminating soon after
its node is lost. The manifest carries the baseline, with `fsGroup` because
the volume needs it.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-04-db
  namespace: p19-04-db
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
  namespace: p19-04-db
spec:
  serviceName: db
  replicas: 1
  selector:
    matchLabels:
      app: db
  template:
    metadata:
      labels:
        app: db
    spec:
      serviceAccountName: p19-04-db
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      # Shorter than the 300 second default, so the Pod reaches Terminating
      # soon after its node is lost.
      tolerations:
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          # busybox 1.36
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["sh", "-c", "echo started $(hostname) >> /data/boot.log; while true; do sleep 30; done"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 8Mi
            limits:
              memory: 16Mi
          volumeMounts:
            - name: data
              mountPath: /data
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: p19-04-hostpath
        resources:
          requests:
            storage: 64Mi
```

```bash
kubectl apply -f db.yaml
kubectl -n p19-04-db rollout status sts/db --timeout=180s
kubectl -n p19-04-db get pod db-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl get pv -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,NODE-AFFINITY:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]
kubectl get volumeattachment -o custom-columns=ATTACHER:.spec.attacher,NODE:.spec.nodeName,ATTACHED:.status.attached,FINALIZERS:.metadata.finalizers
kubectl -n p19-04-db exec db-0 -- cat /data/boot.log
```

<!-- gate: output -->
```
serviceaccount/p19-04-db created
statefulset.apps/db created
# ...
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
# ...
NAME   STATUS    NODE
db-0   Running   p19-04-nodes-worker
# ...
NAME                                       CLASS             NODE-AFFINITY
pvc-37908624-1ac8-459c-ad2c-24dc228dc7fc   p19-04-hostpath   p19-04-nodes-worker
# ...
ATTACHER              NODE                  ATTACHED   FINALIZERS
hostpath.csi.k8s.io   p19-04-nodes-worker   true       [external-attacher/hostpath-csi-k8s-io]
# ...
started db-0
```

The PersistentVolume's node affinity names `p19-04-nodes-worker`. The lab's
provisioner runs with the Topology feature gate on, and that gives the volume
the affinity. A Pod that uses the volume can run only on the node the affinity
names. Step 14 shows the scheduler enforcing it.

The VolumeAttachment's finalizer, `external-attacher/hostpath-csi-k8s-io`,
keeps the object until the external attacher has finished the detach and
removed its own finalizer. In step 12 the object is still there because
nothing has asked for it to go: the Pod still exists on the unreachable node.
The finalizer matters from step 13, once the taint sets a deletionTimestamp.

**Step 9: the footprint, with the plugin and the database running.** The
`# ...` line in the block marks the break between the two commands' output.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster=p19-04-nodes)
cat /proc/pressure/memory
```

<!-- gate: output -->
```
NAME                         MEM USAGE / LIMIT     CPU %
p19-04-nodes-worker2         145.2MiB / 15.33GiB   12.87%
p19-04-nodes-control-plane   567.9MiB / 15.33GiB   7.74%
p19-04-nodes-worker          190.3MiB / 15.33GiB   1.69%
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=18
full avg10=0.00 avg60=0.00 avg300=0.00 total=14
```

The three node containers sum to 903.4 MiB (145.2 + 567.9 + 190.3), about 0.88
GiB. The pressure file is a Linux host file, so it is not on macOS.

**Step 10: mark the worker the way an administrator does.** The label names
the worker's pool. The taint says it is under maintenance. `PreferNoSchedule`
is a soft preference, so the scheduler avoids the worker without refusing it.
Part 3 uses both marks to show what a replacement Node does not inherit.

```bash
kubectl label node p19-04-nodes-worker p19-04/pool=blue
kubectl taint node p19-04-nodes-worker p19-04/maintenance=soon:PreferNoSchedule
```

<!-- gate: output -->
```
node/p19-04-nodes-worker labeled
# ...
node/p19-04-nodes-worker tainted
```

**Step 11 (deliberate): stop the worker that holds db-0 and the plugin.**
`docker stop` stands in for a machine that dies. `$W1` is the worker's name.
After the stop, the script polls the Node's Ready state and the Pod, and
prints a row whenever either changes, with the seconds since the stop.

```bash
docker stop "$W1"
```

<!-- gate: output -->
```
p19-04-nodes-worker
# ...
[  0s] Ready
db-0 1/1 Running
[ 37s] NotReady
db-0 1/1 Running
[ 59s] NotReady
db-0 1/1 Terminating
the Pod reached Terminating 69 seconds after the stop
```

The Node turned NotReady at 37 seconds. The polling rows count from the moment
`docker stop` returned. The row that first shows `Terminating` is stamped 59
seconds. The script's own line says 69 seconds, because it starts its timer
before `docker stop` runs, so it includes the time the stop took. Treat the
times as rough. NotReady does not mean the machine has stopped. It means the
control plane has stopped hearing from the kubelet, and the cluster cannot yet
tell a dead worker from a silent one.

**Step 12: twenty seconds on.** The Pod is Terminating, the StatefulSet makes
no replacement, and the attachment is still there. `$CP` is the control-plane
container.

```bash
kubectl get node "$W1"
kubectl -n p19-04-db get pod db-0
kubectl -n p19-04-db get pod db-0 -o jsonpath='deletionTimestamp={.metadata.deletionTimestamp} node={.spec.nodeName}{"\n"}'
kubectl -n p19-04-db get sts db
kubectl get volumeattachment -o custom-columns=NODE:.spec.nodeName,ATTACHED:.status.attached,DELETION:.metadata.deletionTimestamp,FINALIZERS:.metadata.finalizers
docker exec "$CP" grep -E -e '- --(controllers|node-monitor|attach-detach|disable-force-detach)' /etc/kubernetes/manifests/kube-controller-manager.yaml || echo "no attach/detach flag is set, so the defaults apply (6 minutes before a force detach)"
```

<!-- gate: output -->
```
NAME                  STATUS     ROLES    AGE     VERSION
p19-04-nodes-worker   NotReady   <none>   3m16s   v1.37.0
NAME   READY   STATUS        RESTARTS   AGE
db-0   1/1     Terminating   0          99s
deletionTimestamp=2026-12-12T02:58:19Z node=p19-04-nodes-worker
NAME   READY   AGE
db     0/1     99s
NODE                  ATTACHED   DELETION   FINALIZERS
p19-04-nodes-worker   true       <none>     [external-attacher/hostpath-csi-k8s-io]
    - --controllers=*,bootstrapsigner,tokencleaner
```

The Pod has a `deletionTimestamp`, so the API accepted the delete. The kubelet
on a stopped machine cannot confirm it, so the Pod stays Terminating. The
StatefulSet shows `0/1` and waits, because the old Pod still holds its name.
The VolumeAttachment is still attached. The docs describe this state for
StatefulSet Pods on a shutdown node ([node shutdown][node-shutdown]).

The `grep` matched the controllers flag only, so the `echo` did not run. The
controller manager sets no attach-detach flag, so the default applies: once a
Pod deletion has not succeeded for 6 minutes, Kubernetes force detaches the
volume if the node is unhealthy at that instant. The docs warn that this can
violate the CSI spec and corrupt data. The 6 minute wait has no flag in 1.37
([kube-controller-manager reference][kcm]). The flag
`--disable-force-detach-on-timeout` turns the force detach off, and it arrived
in v1.30.0 ([commit][flag-commit]). The lab did not wait the six minutes.

**Step 13: the out-of-service taint, after checking the node is down.** The
docs say to verify the node is shut down or powered off, not restarting,
before tainting it, and to remove the taint afterwards. Any other order can
corrupt data ([node shutdown][node-shutdown]). The lab checks the container
first. Then a sampler prints the Pod, the VolumeAttachment's node, deletion
timestamp and finalizers, and the plugin Pod, whenever one of them changes,
with the seconds since the taint.

```bash
docker inspect -f '{{.State.Status}}' "$W1"
kubectl taint node "$W1" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
```

<!-- gate: output -->
```
exited
# ...
node/p19-04-nodes-worker tainted
# ...
[  0s] db-0 1/1 Terminating
p19-04-nodes-worker   <none>   [external-attacher/hostpath-csi-k8s-io]
csi-hostpathplugin-0 4/4 Terminating
[ 19s] db-0 0/1 Pending
p19-04-nodes-worker   2026-12-12T02:58:54Z   [external-attacher/hostpath-csi-k8s-io]
csi-hostpathplugin-0 0/4 ContainerCreating
[ 25s] db-0 0/1 Pending
p19-04-nodes-worker   2026-12-12T02:58:54Z   [external-attacher/hostpath-csi-k8s-io]
csi-hostpathplugin-0 4/4 Running
the attachment was still there 61 seconds after the taint
```

The container says `exited`. That check is the point of the step. The key
`node.kubernetes.io/out-of-service` is what the controllers look for. The
value `nodeshutdown` is a convention from the KEP and the blog posts
([KEP 2268][kep-2268]).

The rows show three changes. A new `db-0` Pod was created, and it is Pending
by 19 seconds. The plugin Pod was replaced and is Running again by 25
seconds. The VolumeAttachment got a deletion timestamp, but the script's last
line says it was still there 61 seconds after the taint. Pods without a
toleration are force deleted, and volume detach runs at once, in two phases
([node shutdown][node-shutdown]).

**Step 13b: the attachment is still there.** The plugin now runs on the second
worker, and its attacher is asked to detach from a node the driver does not
know.

```bash
kubectl -n p19-04-csi logs csi-hostpathplugin-0 -c csi-attacher --tail=-1 | grep -m1 -E 'does not match to expected Node ID' | cut -c1-300
```

<!-- gate: output -->
```
I1212 02:58:58.024938       1 csi_handler.go:246] "Error processing" VolumeAttachment="csi-3240fa76c319de1a9a32aef2cdcb601ee60af060664f954fdd9983130b8de02c" err="failed to detach: rpc error: code = NotFound desc = Node ID p19-04-nodes-worker does not match to expected Node ID p19-04-nodes-worker2"
```

The driver answers `NotFound`. With attach enabled, its
`ControllerUnpublishVolume` answers `NotFound` for a node ID that is not its
own ([driver source][hp-server]). That is why the VolumeAttachment stays. A
driver that detaches through a cloud API would not do this, so this is a
property of the lab's node-local driver, not of Kubernetes.

**Step 13c (deliberate): remove the finalizer by hand.** This is safe here,
and only here, because the volume's worker and the Pod that used the volume
are both gone. The step still skips the driver's answer, and the lab did not
check that nothing else can write to the disk. In a real cluster, bring the
node back, or let the driver finish the detach in the order the CSI spec sets
([CSI spec][csi-spec]).

```bash
kubectl get volumeattachment -o name | xargs -r -I{} kubectl patch {} --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl get volumeattachment
```

<!-- gate: output -->
```
volumeattachment.storage.k8s.io/csi-3240fa76c319de1a9a32aef2cdcb601ee60af060664f954fdd9983130b8de02c patched
# ...
No resources found
```

The lab did not test the two-writers case. It did not show that the stopped
worker could still write to the volume, and it did not show that it could not.
The step shows the order of events and the docs' warning, nothing more.

**Step 14: where the replacement Pod stands, and why.**

```bash
kubectl -n p19-04-db get pod db-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n p19-04-db get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message | tail -1
kubectl -n p19-04-csi get pod csi-hostpathplugin-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
NAME   STATUS    NODE
db-0   Pending   <none>
0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 2 node(s) had untolerated taint(s). preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.
NAME                   STATUS    NODE
csi-hostpathplugin-0   Running   p19-04-nodes-worker2
```

The scheduler counts three nodes. One fails the volume's affinity, which is the
second worker. Two carry taints the Pod does not tolerate, and one of them is
the stopped worker. The StatefulSet created the replacement, and the scheduler
will not place it, because the volume is pinned to a worker that is gone. The
plugin now runs on the second worker, but it answers only for the node it
knows.

The lab stops this part with `db-0` Pending. The transcript does not show the
database recovering, and this chapter does not make that decision.

### Part 3: the worker replaced

The old Node object still carries the old worker's state: its label, its
taints and its Lease. Replacing the worker means deleting that object and
joining a new Node. The new Node here is `p19-04-nodes-worker3`, with a new
UID. The lab records the old UID first, so the new object can be checked
against it. The lab runs Kubernetes 1.37.0, and the kind release that
defaults to it is v0.33.0 ([kind release][kind-release]).

**Step 15: the old worker before it goes.** Record the Node's UID, labels,
taints and Lease, and the CertificateSigningRequests its kubelet made. The
Lease lives in `kube-node-lease`, and its owner reference points at the Node.
The helper `csrs` counts the requests by the user that made them and by their
condition. It replaces the random bootstrap token id with `<id>`, so the
output holds no credential.

```bash
csrs() { kubectl get csr --no-headers -o custom-columns=REQUESTOR:.spec.username,CONDITION:.status.conditions[*].type | sed 's/system:bootstrap:[a-z0-9]*/system:bootstrap:<id>/' | sort | uniq -c; }
```

```bash
kubectl get node "$W1" -o jsonpath='uid={.metadata.uid}{"\n"}label p19-04/pool={.metadata.labels.p19-04/pool}{"\n"}taints: {.spec.taints[*].key}{"\n"}'
kubectl -n kube-node-lease get lease "$W1" -o jsonpath='owner={.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}{"\n"}'
csrs
```

<!-- gate: output -->
```
uid=e3e6149e-4158-49df-a6c1-ae0211bd998e
label p19-04/pool=blue
taints: node.kubernetes.io/out-of-service p19-04/maintenance node.kubernetes.io/unreachable node.kubernetes.io/unreachable
owner=Node/p19-04-nodes-worker
      2 system:bootstrap:<id>                  Approved
      1 system:node:p19-04-nodes-control-plane   Approved
```

The Node carries the step 10 label, the step 10 maintenance taint and the
step 13 out-of-service taint, plus two `unreachable` taints. Its Lease is owned
by the Node, which matters in the next step.

**Step 16: delete the Node object, then the container.** The Node object stays
until you, or a controller, delete it ([Nodes][nodes-docs]). The container has
been stopped since step 11, so `docker rm -f` removes only that.

```bash
kubectl delete node "$W1"
docker rm -f "$W1"
kubectl get nodes
kubectl -n kube-node-lease get lease
csrs
```

<!-- gate: output -->
```
node "p19-04-nodes-worker" deleted
# ...
p19-04-nodes-worker
# ...
NAME                         STATUS   ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready    control-plane   4m41s   v1.37.0
p19-04-nodes-worker2         Ready    <none>          4m27s   v1.37.0
NAME                         HOLDER                       AGE
p19-04-nodes-control-plane   p19-04-nodes-control-plane   4m39s
p19-04-nodes-worker2         p19-04-nodes-worker2         4m17s
      2 system:bootstrap:<id>                  Approved
      1 system:node:p19-04-nodes-control-plane   Approved
```

The Lease went with the Node. The old worker's CertificateSigningRequest did
not: the `csrs` count is the same as before. Kubernetes removes approved,
denied and failed requests after one hour, and pending ones after 24 hours
([CSR docs][csr-docs]). Do not count on the request leaving with the Node.

**Step 17: a new worker, joined the way kind joins one.** kind has no command
to add a node. The lab starts a node container with kind's cluster label, so
`kind delete cluster` still finds it, then runs `kubeadm join` inside it. The
join command comes from the control plane, with `kubeadm token create --ttl
15m --print-join-command`. The token expires in 15 minutes, and the script
prints placeholders for the token and the hash, because a join token is a
credential. Do not print a real one into a document or a log.

```bash
# Abbreviated echo of what the script ran; the runnable commands are in
# labs/19-04.sh, step 17.
docker run -d --privileged --name p19-04-nodes-worker3 --hostname p19-04-nodes-worker3 --network kind --label io.x-k8s.kind.cluster=p19-04-nodes ... kindest/node:v1.37.0@sha256:a1ed56cf...
docker exec p19-04-nodes-worker3 kubeadm join <control-plane>:6443 --token <redacted> --discovery-token-ca-cert-hash <hash> --ignore-preflight-errors=all
```

The `...` stands for flags the lab sets, and the digest is shortened. The full
line is in the script. Do not copy `--ignore-preflight-errors=all` onto a real
host. It skips the checks that stop a join to a host that is not ready.

<!-- gate: output -->
```
This node has joined the cluster:
```

**Step 18: the new Node has a new identity and none of the old marks.** `$W3`
is `p19-04-nodes-worker3`.

```bash
kubectl get nodes
kubectl get node "$W3" -o jsonpath='label p19-04/pool={.metadata.labels.p19-04/pool}{"\n"}taints: {.spec.taints[*].key}{"\n"}'
kubectl -n kube-node-lease get lease
csrs
```

<!-- gate: output -->
```
NAME                         STATUS   ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready    control-plane   4m59s   v1.37.0
p19-04-nodes-worker2         Ready    <none>          4m45s   v1.37.0
p19-04-nodes-worker3         Ready    <none>          14s     v1.37.0
label p19-04/pool=
taints: 
NAME                         HOLDER                       AGE
p19-04-nodes-control-plane   p19-04-nodes-control-plane   4m57s
p19-04-nodes-worker2         p19-04-nodes-worker2         4m35s
p19-04-nodes-worker3         p19-04-nodes-worker3         4s
      3 system:bootstrap:<id>                  Approved
      1 system:node:p19-04-nodes-control-plane   Approved
# ...
check: the new Node has a different UID: ok
```

The new Node has no `p19-04/pool` label and no taints. It has its own Lease,
and one more bootstrap CSR than before. The script compared the two UIDs and
printed only the check, so the transcript holds no UID for the new Node.
Nothing copies the label or the taints across, so the administrator must put
the mark back, as step 20 shows.

**Step 19 (deliberate): a Deployment that selects the old label stays
Pending.** The probe Deployment is the shape of `web` with one replica and
`nodeSelector: {p19-04/pool: blue}`, in namespace `p19-04-replace`. The new
worker lacks the label. The lab applies it on purpose.

```bash
kubectl -n p19-04-replace get pod -l app=probe -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
kubectl -n p19-04-replace get events --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message | tail -1
```

<!-- gate: output -->
```
NAME                     STATUS    NODE
probe-54ccd77b97-fb5nk   Pending   <none>
0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 node(s) didn't match Pod's node affinity/selector. preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.
```

The three nodes are the control plane, the second worker and the new worker.
The control plane has a taint the Pod does not tolerate. The two workers lack
the label, so the Pod waits.

**Step 20: the administrator's step, again.** Label the new worker, and the
Pod lands on it.

```bash
kubectl label node p19-04-nodes-worker3 p19-04/pool=blue
kubectl -n p19-04-replace get pod -l app=probe -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
node/p19-04-nodes-worker3 labeled
# ...
NAME                     STATUS    NODE
probe-54ccd77b97-fb5nk   Running   p19-04-nodes-worker3
```

It is the same Pod that was Pending in step 19. The label was the only thing
the scheduler was waiting for.

### Part 4: kured with a harmless reboot command

Part 4 (steps 21 to 25) runs [kured][kured-op], the DaemonSet that reboots
nodes one at a time. A node that needs a reboot writes the sentinel file.
kured takes a lock, drains the node, runs the reboot and releases the lock.
The lab swaps the reboot for a command that only writes a marker file, so you
can watch each step without restarting a node.

kured needs the host's PID namespace, a privileged container and a `hostPath`
mount. The `restricted` level refuses all three, so its namespace is labelled
`privileged` for enforce. Nothing else in the cluster is lowered, and the
namespace keeps the cluster default of `restricted` for audit and warn:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-04-kured
  labels:
    # Privileged, for exactly this: privileged: true and hostPID: true, to run
    # the reboot command in the host mount namespace, and a hostPath for the
    # sentinel. The exception is in security/namespace-exceptions.yaml.
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
```

The first apply therefore prints what `restricted` would refuse:

<!-- gate: output -->
```
namespace/p19-04-kured created
serviceaccount/kured created
clusterrole.rbac.authorization.k8s.io/p19-04-kured created
clusterrolebinding.rbac.authorization.k8s.io/p19-04-kured created
role.rbac.authorization.k8s.io/kured created
rolebinding.rbac.authorization.k8s.io/kured created
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostPID=true), privileged (container "kured" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "kured" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "kured" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "sentinel" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "kured" must set securityContext.runAsNonRoot=true)
daemonset.apps/kured created
```

The warning lists six fields: `hostPID`, `privileged`,
`allowPrivilegeEscalation`, `capabilities`, `hostPath` and `runAsNonRoot`. The
Pods are admitted, because only enforce is lowered, and the warning is the
record of what the exception costs.

The script writes `kured.yaml` from the kured 1.23.0 release manifest, changed
as described in the kured section above. The namespace `p19-04-kured` carries
no NetworkPolicy. Its Pods call the API server, and a default-deny egress would
need an allow to it, which this lab does not write. Add one before using this
component outside a lab. The ClusterRole has four rules, and
a node affinity keeps the DaemonSet off the control plane, so the privileged
Pod runs only on the two workers. The parts of the DaemonSet that set it apart
from a restricted Pod are the host PID namespace, the container's
`securityContext`, the node affinity and the `hostPath` volume. The rest of
`kured.yaml` is in `labs/19-04.sh`, from the line `cat >kured.yaml` to the
`YAML` line that closes it, and this chapter does not reproduce it:

```yaml
# Fragment of kured.yaml: the DaemonSet's Pod spec, privilege and placement.
# Not a manifest.
hostPID: true
securityContext: {seccompProfile: {type: RuntimeDefault}}
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: node-role.kubernetes.io/control-plane
              operator: DoesNotExist
volumes: [{name: sentinel, hostPath: {path: /var/run, type: Directory}}]
containers:
  - name: kured
    securityContext: {privileged: true, readOnlyRootFilesystem: true}
```

The one part you change to make a harmless test is the container's command:

```yaml
# Fragment of kured.yaml: the kured container's command. Not a manifest.
command:
  - /usr/bin/kured
  - --ds-namespace=p19-04-kured
  - --period=10s
  - --annotate-nodes=true
  - --reboot-sentinel=/sentinel/reboot-required
  - --reboot-command=/bin/sh -c "rm -f /var/run/reboot-required; date -u > /var/run/p19-04-fake-reboot"
```

The DaemonSet mounts the host's `/var/run` at `/sentinel`, so kured reads the
sentinel at `/sentinel/reboot-required`. kured runs the reboot command in the
host's mount namespace through `nsenter`, where the same file is
`/var/run/reboot-required`. The command deletes the sentinel, which is what a
reboot would leave behind, and writes a date to a marker file. Nothing
restarts.

The lab also starts a Deployment `spread` of two Pods in `p19-04-replace`. It
has the shape of `web`, with no `nodeSelector` and this one scheduling field,
so the Pods spread over the two workers when they can:

```yaml
# Fragment of the spread Deployment's Pod spec, beside the baseline. Not a
# manifest.
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        app: spread
```

`ScheduleAnyway` makes the spread a preference. It lets both Pods land on one
worker while the other is cordoned, and the outputs below show that.

Apply kured and wait for the rollouts:

```bash
kubectl apply -f kured.yaml
kubectl -n p19-04-kured rollout status ds/kured --timeout=180s
kubectl -n p19-04-replace rollout status deploy/spread --timeout=120s
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

The first apply is the one that printed the warning. The rollouts print:

<!-- gate: output -->
```
Waiting for daemon set "kured" rollout to finish: 0 of 2 updated pods are available...
daemon set "kured" successfully rolled out
```

<!-- gate: output -->
```
Waiting for deployment "spread" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "spread" rollout to finish: 1 of 2 updated replicas are available...
deployment "spread" successfully rolled out
# ...
NAME                      STATUS    NODE
spread-6fb8b57845-9v8rn   Running   p19-04-nodes-worker3
spread-6fb8b57845-v66tt   Running   p19-04-nodes-worker2
```

Step 22 raises the sentinel on both workers at once. `W2` and `W3` are the two
worker containers, which the script sets:

```bash
docker exec "$W2" touch /var/run/reboot-required
docker exec "$W3" touch /var/run/reboot-required
```

The script then names the first lock holder. Its name is stored in `H1`, and
the other node is `O1`:

<!-- gate: output -->
```
first lock holder: p19-04-nodes-worker3
```

Read the lock, the nodes, the holder's annotations and marker, and the Pods:

```bash
kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl get nodes
kubectl get node "$H1" -o jsonpath='{.metadata.annotations}{"\n"}'
docker exec "$H1" sh -c 'cat /var/run/p19-04-fake-reboot; ls /var/run/reboot-required'
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
{"nodeID":"p19-04-nodes-worker3","metadata":{"unschedulable":false},"created":"2026-12-12T03:01:41.59877995Z","TTL":0}
NAME                         STATUS                     ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready                      control-plane   7m7s    v1.37.0
p19-04-nodes-worker2         Ready                      <none>          6m53s   v1.37.0
p19-04-nodes-worker3         Ready,SchedulingDisabled   <none>          2m22s   v1.37.0
{"node.alpha.kubernetes.io/ttl":"0","volumes.kubernetes.io/controller-managed-attach-detach":"true","weave.works/kured-most-recent-reboot-needed":"2026-12-12T03:01:41Z","weave.works/kured-reboot-in-progress":"2026-12-12T03:01:41Z"}
Sat Dec 12 03:02:12 UTC 2026
ls: cannot access '/var/run/reboot-required': No such file or directory
NAME                      STATUS    NODE
spread-6fb8b57845-ftsbg   Running   p19-04-nodes-worker2
spread-6fb8b57845-v66tt   Running   p19-04-nodes-worker2
```

The lock is one node ID with `TTL` 0, so the lock never expires on its own.
It also records `"unschedulable":false`, which is how a restarted kured knows
the node was schedulable when it took the lock. The holder is cordoned and
carries `weave.works/kured-reboot-in-progress`, which `--annotate-nodes` adds.
The marker file exists and the sentinel is gone. The Pod that was on the
holder has moved to the other worker, and both `spread` Pods now run there.

Step 23 reads what each kured logged. `sed` strips the timestamps and `sort
-u` drops the repeats:

```bash
kubectl -n p19-04-kured logs -l name=kured --prefix --tail=-1 | grep -E 'Reboot required|Lock already held|Triggering reboot|Invoking command|Waiting for reboot|Draining' | sed 's/time="[^"]*" //' | sort -u | cut -c1-230
```

<!-- gate: output -->
```
[pod/kured-mpqw2/kured] level=info msg="Draining node p19-04-nodes-worker3"
[pod/kured-mpqw2/kured] level=info msg="Invoking command: [/usr/bin/nsenter -m/proc/1/ns/mnt -- /bin/sh -c rm -f /var/run/reboot-required; date -u > /var/run/p19-04-fake-reboot]"
[pod/kured-mpqw2/kured] level=info msg="Reboot required"
[pod/kured-mpqw2/kured] level=info msg="Triggering reboot for node p19-04-nodes-worker3"
[pod/kured-mpqw2/kured] level=info msg="Waiting for reboot"
[pod/kured-x298x/kured] level=info msg="Reboot required"
[pod/kured-x298x/kured] level=warning msg="Lock already held: p19-04-nodes-worker3"
```

The holder drains its node, runs the command and then waits for a reboot that
never comes. The other kured sees the sentinel, finds the lock held and waits.

Step 24 plays the reboot. The helper `finish` deletes kured's Pod on a node,
as a real reboot would, then waits until the node is schedulable and no longer
holds the lock. The new Pod uncordons the node and releases the lock.

```bash
finish() { # NODE: delete kured's Pod on NODE; wait until NODE is schedulable and no longer holds the lock
  kubectl -n p19-04-kured delete pod -l name=kured --field-selector spec.nodeName="$1" --wait=false
  wait_until 150 sh -c "[ \"\$(kubectl get node $1 -o jsonpath='{.spec.unschedulable}')\" != true ] && ! kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\\.works/kured-node-lock}' | grep -q $1"
}
```

```bash
finish "$H1"
kubectl get nodes
```

<!-- gate: output -->
```
pod "kured-mpqw2" deleted from p19-04-kured namespace
NAME                         STATUS   ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready    control-plane   7m50s   v1.37.0
p19-04-nodes-worker2         Ready    <none>          7m36s   v1.37.0
p19-04-nodes-worker3         Ready    <none>          3m5s    v1.37.0
```

In this run the first node was back after 43 seconds. kured's first check
after a start waits a random delay of up to one minute, so the time differs
from run to run: 50, 72 and 43 seconds in three runs.

Step 25 shows the lock passing on. Read the lock and the nodes, call `finish`
for the second node, and check the lock and the Pods again:

```bash
kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl get nodes
finish "$O1"
kubectl get nodes
kubectl -n p19-04-kured get ds kured -o jsonpath='lock={.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'
kubectl -n p19-04-replace get pods -l app=spread -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
{"nodeID":"p19-04-nodes-worker2","metadata":{"unschedulable":false},"created":"2026-12-12T03:03:02.350477485Z","TTL":0}
NAME                         STATUS                     ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready                      control-plane   8m29s   v1.37.0
p19-04-nodes-worker2         Ready,SchedulingDisabled   <none>          8m15s   v1.37.0
p19-04-nodes-worker3         Ready                      <none>          3m44s   v1.37.0
pod "kured-x298x" deleted from p19-04-kured namespace
NAME                         STATUS   ROLES           AGE     VERSION
p19-04-nodes-control-plane   Ready    control-plane   9m34s   v1.37.0
p19-04-nodes-worker2         Ready    <none>          9m20s   v1.37.0
p19-04-nodes-worker3         Ready    <none>          4m49s   v1.37.0
lock=
NAME                      STATUS    NODE
spread-6fb8b57845-dm2j9   Running   p19-04-nodes-worker3
spread-6fb8b57845-mmmn7   Running   p19-04-nodes-worker3
```

The lock moved to worker2, which drained and took its turn, then was released.
Both Pods now run on worker3. This proves the lock, the drain and the
sentinel. It does not prove a reboot. The command is a stand-in, and no
kernel, kubelet or container runtime restarted. A real reboot restarts all
three, and the node is NotReady while it does.

### Part 5: graceful shutdown settings on a kind node

Part 5 (steps 26 and 27) reads the kubelet's shutdown settings. Graceful node
shutdown delays a node's shutdown so Pods can stop. It depends on systemd
inhibitor locks. Both `shutdownGracePeriod` and
`shutdownGracePeriodCriticalPods` default to `0s`, which turns the feature
off. See the [node shutdown page][node-shutdown] and [19.01][c-19-01] for
where the kubelet reads them.

Step 26 asks the kubelet on worker2 for its running configuration through the
API server proxy:

```bash
kubectl get --raw "/api/v1/nodes/$W2/proxy/configz" | tr ',' '\n' | grep -E 'shutdownGracePeriod'
```

<!-- gate: output -->
```
"shutdownGracePeriod":"0s"
"shutdownGracePeriodCriticalPods":"0s"
```

Step 27 is deliberate. It appends both settings to the kubelet configuration
on worker3 and restarts the kubelet. A kind node has no D-Bus system bus, so
the kubelet cannot start the shutdown manager. Then three reads follow: the
node, the settings and the kubelet log.

```bash
docker exec "$W3" sh -c "printf 'shutdownGracePeriod: 30s\nshutdownGracePeriodCriticalPods: 10s\n' >> /var/lib/kubelet/config.yaml && systemctl restart kubelet"
```

```bash
kubectl get node "$W3"
kubectl get --raw "/api/v1/nodes/$W3/proxy/configz" | tr ',' '\n' | grep -E 'shutdownGracePeriod'
docker exec "$W3" journalctl -u kubelet --no-pager | grep -E -m2 'Creating node shutdown manager|Failed to start node shutdown manager' | sed 's/^.*\] "/"/' | cut -c1-200
```

<!-- gate: output -->
```
NAME                   STATUS   ROLES    AGE    VERSION
p19-04-nodes-worker3   Ready    <none>   5m4s   v1.37.0
"shutdownGracePeriod":"30s"
"shutdownGracePeriodCriticalPods":"10s"
"Creating node shutdown manager" shutdownGracePeriodRequested="30s" shutdownGracePeriodCriticalPods="10s" shutdownGracePeriodByPodPriority=[{"Priority":0,"ShutdownGracePeriodSeconds":20},{"Priority":2
"Failed to start node shutdown manager" err="dial unix /var/run/dbus/system_bus_socket: connect: no such file or directory"
```

The endpoint now shows the new values. The kubelet logs the start, then the
failure. The `cut -c1-200` shortens the first log line, and what remains shows
that the kubelet turned the two settings into a by-priority list whose first
phase, for priority 0, is 20 seconds: the 30 seconds minus the 10 kept for
critical Pods. The node stays `Ready`. The settings are accepted, but the
shutdown manager never starts, so the node gets no delay at shutdown. A kind
node cannot show a working graceful shutdown.

On a real systemd host, the same `/configz` read shows the configured values,
and `systemd-inhibit --list` lists the inhibitor locks systemd holds. Neither
check was run for this chapter. Read them as a procedure, and run them on a
host you own before you rely on the setting.

### Footprint and cleanup

Step 9, earlier in this chapter, read the footprint with the plugin and the
database running: 903.4 MiB across three node containers. Step 28 read it
again with kured running, and worker3 in place of the first worker. Both reads
use the same command, which filters `docker stats` by kind's cluster label.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster=p19-04-nodes)
cat /proc/pressure/memory
```

<!-- gate: output -->
```
NAME                         MEM USAGE / LIMIT     CPU %
p19-04-nodes-worker3         165.2MiB / 15.33GiB   7.93%
p19-04-nodes-worker2         156.5MiB / 15.33GiB   0.78%
p19-04-nodes-control-plane   608.8MiB / 15.33GiB   6.44%
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=212
full avg10=0.00 avg60=0.00 avg300=0.00 total=88
```

The memory column sums to 930.5 MiB at step 28 (165.2 + 156.5 + 608.8), about
0.91 GiB, against 903.4 MiB, about 0.88 GiB, at step 9. These are single
`docker stats --no-stream` snapshots, not peaks. The pressure totals are
running counters, so compare the change between two reads rather than the raw
values. The `some avg10` figure was 0.00 at both steps.

The joined worker, worker3, appears in the second table because the lab starts
its node container with kind's cluster label. The script deletes the cluster
when it finishes, and `kind delete cluster` removes the containers that carry
that label. The script also removes worker3 by name.

## Runbook: symptom, first command, next step

A node misbehaves, and the API shows only part of it. Find the row that
matches what you see, run the first command, and follow the next step from its
answer. The commands are the ones the lab ran. Where a command uses a lab name
such as `p19-04-evict`, put your own name in its place. `W1` holds the name of
the node in question.

| Symptom | First command | Next step |
|---|---|---|
| A drain stops on HTTP 429 for an eviction | `kubectl -n p19-04-evict get pdb web` | ALLOWED is 0. A replacement Pod is not Ready yet. Wait, or fix that Pod. Do not reach for `--disable-eviction`. See [06.05][c-06-05]. |
| An eviction answers HTTP 500 | `kubectl -n p19-04-evict get pdb web` | The API reports a misconfiguration, such as two PDBs on one Pod ([eviction page][evict]). Keep one PDB per Pod. Not run in the lab. |
| A node is NotReady and a StatefulSet Pod is Terminating | `kubectl get node "$W1"` | Confirm the machine is off or fenced, outside the cluster. Only then set the out-of-service taint. |
| Multi-Attach error, or ContainerCreating after a Pod moves | `kubectl get volumeattachment -o custom-columns=ATTACHER:.spec.attacher,NODE:.spec.nodeName,ATTACHED:.status.attached,FINALIZERS:.metadata.finalizers` | A VolumeAttachment on the old node still says attached. Check that node first. |
| A VolumeAttachment has a deletionTimestamp and does not go | `kubectl -n p19-04-csi logs csi-hostpathplugin-0 -c csi-attacher --tail=-1` | Read the attacher's log. Remove a finalizer by hand only when the volume and its node are both gone. |
| kured holds the lock and no node reboots | `kubectl -n p19-04-kured get ds kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}{"\n"}'` | Read the kured logs for "Lock already held". A dead holder keeps the lock until `--lock-ttl` expires or the annotation is removed. |
| The rejoined Node has none of the old labels or taints | `kubectl get nodes` | Expected. Label the new Node the way the old one was labelled, and move that into the join automation. |
| A Pod is Pending: "didn't match PersistentVolume's node affinity" | `kubectl -n p19-04-db get pod db-0 -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName` | The volume is pinned to the node that is gone. [Chapter 03.06][c-03-06] covers the volume side. |
| The old Node object is listed after its machine is gone | `kubectl get nodes` | Delete the Node object once the machine is confirmed gone. Its Lease goes with it. |
| Graceful shutdown does nothing on a node | `kubectl get --raw "/api/v1/nodes/$W2/proxy/configz" \| tr ',' '\n' \| grep -E 'shutdownGracePeriod'` | 0s on both settings means the feature is off. Set both, then read the kubelet log. |

The eviction answers are in step 4: 201 for the allowed one and 429 with its
body for the refused one. The eviction docs list `200 OK` for an allowed
eviction. Do not write a script that checks for one exact code. Treat any 2xx
as allowed and 429 as "try again later". The `causes` list in the 429 body
names the budget that refused.

## How it works under the hood

Several components decide what happens to a dead node's Pods and volumes. They
act one after another, and the gaps between them explain most of the delays
in the runbook.

The node lifecycle controller watches each Node's Ready condition and its
Lease. When a node stops reporting, it adds the
`node.kubernetes.io/unreachable` taint with the `NoExecute` effect. The taint
manager then evicts each Pod that does not tolerate that taint. A Pod with a
`tolerationSeconds` stays for that many seconds. In the lab, `db-0` had 20,
the Node was NotReady 37 seconds after `docker stop`, and the Pod was
Terminating at 59 seconds by the polling and at 69 by the script's own count
(lab step 11). [08.03][c-08-03-runbook] has the timeline.

A StatefulSet cannot rely on that eviction. The kubelet on a dead node cannot
confirm that the Pod stopped, so the Pod stays in Terminating. The StatefulSet
keeps "at most one" Pod per ordinal, so it creates no replacement until the
old Pod is gone. The lab showed `db-0` Terminating with the StatefulSet at
0/1. Nothing replaced it.

The out-of-service taint, `node.kubernetes.io/out-of-service`, is the
operator's answer to that gap. The docs say Pods on such a node are
"forcefully deleted", and volume detach operations "will happen immediately",
in two phases. The controllers act on the key. The attach-detach reconciler
checks only that the key exists, so the value `nodeshutdown` in the lab is a
convention, not a requirement.

The attach-detach reconciler has a timer of its own. If a Pod deletion has not
succeeded for six minutes, it force-detaches a volume whose node is unhealthy
at that instant. The constant is `ReconcilerMaxWaitForUnmountDuration` in the
controller's default timers. Kubernetes 1.37 has no flag for it. The flag
`--disable-force-detach-on-timeout` turns the force detach off, and the docs
then require the non-graceful shutdown path for recovery.

Detach for a CSI volume goes through an external process. The attach-detach
controller creates a VolumeAttachment, and the CSIDriver's `attachRequired`
says whether the attacher runs at all. The external attacher adds a finalizer,
`external-attacher/hostpath-csi-k8s-io` in the lab, and the object stays until
that attacher removes it. The CSI spec says `ControllerUnpublishVolume` "MUST
be called after all `NodeUnstageVolume` and `NodeUnpublishVolume` on the
volume are called and succeed." The lab's driver answered NotFound to a detach
for a node it did not own. The attacher logged that error, and the attachment
stayed for 61 seconds after the taint, until the finalizer was removed by
hand.

kured is a loop that runs one Pod per node. When the node's sentinel file
exists, that kured tries to take a lock on its DaemonSet. Only one kured holds
the lock at a time, so only one node drains and reboots. kured runs the reboot
command through `nsenter` in the host's mount namespace. After the command
returns, it logs "Waiting for reboot" and loops until the Pod restarts. A
kured that holds the lock on start uncordons its node, unless the lock records
that the node was already cordoned, and then releases the lock.

The kubelet's shutdown manager handles a clean stop. It uses systemd inhibitor
locks to hold the shutdown open for `shutdownGracePeriod`, and it keeps the
last `shutdownGracePeriodCriticalPods` of that time for critical Pods. Both
settings default to 0, which turns the feature off. The manager needs the
D-Bus system bus, and the lab's kind node has none.

These mechanisms do not replace each other. Graceful shutdown covers a node
that stops cleanly. The out-of-service taint covers a node that is gone.
kured covers a planned reboot. The runbook lists them in that order of use.

## Production notes

> **In production:** fence the node before you taint it. Fencing means the
> machine is off for certain. Power it off through the provider's API or the
> baseboard management controller (BMC), then confirm the state from outside
> the cluster. The docs warn that a deviation from their steps can result in
> data corruption. The lab checked the container with `docker inspect`. On a
> real host, the provider's console or the BMC is the check.

> **In production:** a managed node pool often repairs an unhealthy node by
> itself. Find that setting before you taint anything by hand. The NotReady
> runbook in [08.03][c-08-03-runbook] gives the order of checks. Auto-repair
> and a manual taint should not act on the same node at once.

> **In production:** do not delete a Node object for a machine that may come
> back, unless you know why it went away. Deleting it removes its Lease, its
> labels and its taints, and the kubelet that returns registers as a new Node.

> **In production:** set a kured window, or reboots can happen at any hour.
> `--reboot-days`, `--start-time`, `--end-time` and `--time-zone` set it. Their
> defaults are every day, from `0:00` to `23:59:59`, in `UTC`. Source: the
> [kured configuration][kured-cfg] page. Not run in the lab.

> **In production:** `--blocking-pod-selector` takes a label selector, and
> kured does not reboot a node while a Pod that matches it runs there. Use it
> for a workload that must not restart in the middle of a write.
> `--prometheus-url` names the Prometheus that kured queries for active
> alerts before it reboots, and `--alert-filter-regexp` ignores alerts by name.
> Source: the same page. Not run in the lab.

> **In production:** `--drain-timeout` sets how long a drain may run. The
> default, 0, means no limit, so set a value that fits your slowest PDB.
> `--concurrency` sets how many nodes reboot at once. It defaults to 1, and it
> should stay there until you have a reason to change it. `--force-reboot`
> reboots a node even if its drain fails or times out, so leave it off unless
> you have checked what a forced reboot does to the Pods still on the node.

> **In production:** Flatcar and Talos replace the whole OS image through an
> A/B pair and a reboot, instead of patching packages. The reboot still has to
> be drained and coordinated, so the planned-maintenance section applies. See
> [10.08][c-10-08].

> **In production:** pick a patch cadence and write the rollback down before
> the first patch. Try the rollback on one node of the pool first, and keep
> the previous image until the new one has run for a full window.

> **In production:** every stateful workload gets a PodDisruptionBudget before
> its first drain. A PDB that allows no disruption makes the drain wait, which
> is the point, but someone must own the wait. In the lab, `--disable-eviction`
> (step 6) skipped the budget. All three Deployment Pods were deleted, and the
> PDB then reported 0 healthy Pods.

## Cited, not run

The lab did not run these six things. Each has a source. Run each one on
hardware you own before you rely on it.

1. **A real reboot driven by kured, and a real graceful shutdown with a
   systemd inhibitor lock.** kind has no systemd inhibitor, and the lab showed
   the kubelet failing to start its shutdown manager because it has no D-Bus
   socket. Running them needs a VM. Sources: the [node shutdown
   page][node-shutdown] and the [kured documentation][kured-docs].
2. **The six-minute force detach, and `--disable-force-detach-on-timeout` as a
   live test.** The lab ran the out-of-service taint path and did not wait for
   the timer. The flag exists in the 1.37 kube-controller-manager reference and
   arrived in v1.30.0. Sources: the [node shutdown page][node-shutdown] and the
   [kube-controller-manager reference][kcm].
3. **The two-writers case.** A node that is only partitioned, and still
   running, when the out-of-service taint is added. The lab stops the node
   with `docker stop`, so it cannot show the corruption risk. Sources: the
   [node shutdown page][node-shutdown] and [force delete a StatefulSet
   Pod][force-delete].
4. **kured's other controls.** Maintenance windows (`--reboot-days`,
   `--start-time`, `--end-time`), Prometheus alert blocking,
   `--blocking-pod-selector`, notifications, `--lock-ttl` taking over a dead
   holder, and `--reboot-method=signal`. Sources: the [configuration
   reference][kured-cfg] and the [operation guide][kured-op].
5. **NodeLifecycleConditions.** Alpha since 1.37 and off by default, so the lab
   did not enable it. Sources: the [node lifecycle conditions
   reference][nlc] and the [release blog][nlc-blog].
6. **A real CSI driver that detaches through a cloud API, and node replacement
   through Cluster API, a managed node group or an image rotation.** No cloud
   accounts were used. Sources: the driver's and the provider's docs and
   [10.08][c-10-08]. Node replacement through Cluster API, on the Docker
   provider, is run in [19.08][c-19-08] (steps 12 and 13).

## Quick Reference

These are secure forms only. Where a command is from its source and was not
run in this lab, the line says so.

Raw eviction through the API. `kubectl proxy` uses your kubeconfig, so no
token goes on the command line. The object and the POST come from the
[eviction page][evict]. The lab ran the same call with its `evict` helper and
`kubectl proxy --port=0`, after it waited for the proxy to print
`Starting to serve`. This exact `curl` line was not run.

```bash
printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"quux","namespace":"default"}}' > eviction.json
kubectl proxy --port=8001 &
sleep 2   # wait until it prints 'Starting to serve'
curl -s -w '\nHTTP %{http_code}\n' -H 'Content-Type: application/json' -X POST http://127.0.0.1:8001/api/v1/namespaces/default/pods/quux/eviction -d @eviction.json
```

The first line writes the whole Eviction object, which is the file the `curl`
sends. Replace `quux` and `default` with your Pod and its namespace.

A drain goes through eviction, with a timeout so it cannot wait for ever.
Budget design and the full recipe are in [06.05][c-06-05]. The lab ran this
line, and it evicted one Pod and was refused for the rest:

```bash
kubectl drain NODE --ignore-daemonsets --delete-emptydir-data --timeout=20s
```

The out-of-service taint, added only after the node is confirmed off or
fenced. The lab ran this line:

```bash
kubectl taint node "$W1" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
```

Its removal, once the node is back. The node-shutdown page says the operator
removes the taint. This is standard kubectl taint syntax, and it was not run
here:

```bash
kubectl taint node "$W1" node.kubernetes.io/out-of-service-
```

The VolumeAttachment check. The lab ran this line:

```bash
kubectl get volumeattachment -o custom-columns=ATTACHER:.spec.attacher,NODE:.spec.nodeName,ATTACHED:.status.attached,FINALIZERS:.metadata.finalizers
```

The kured flags this chapter recommends, from the [kured configuration
page][kured-cfg]. The lab set its own reboot command, `--period`,
`--reboot-sentinel`, `--ds-namespace` and `--annotate-nodes`, and did not set
these:

- `--reboot-days` (default every day), `--start-time` (`0:00`), `--end-time`
  (`23:59:59`), `--time-zone` (`UTC`).
- `--blocking-pod-selector`, a label selector. `--prometheus-url`, the
  Prometheus that kured queries for active alerts.
- `--drain-timeout` (default `0`, no limit), `--concurrency` (default `1`).
- `--lock-ttl` (default `0`, disabled): how long a lock annotation lasts.
- `--force-reboot`: reboot even when the drain fails. Leave it off.

The node replacement sequence:

1. Drain the node with eviction, and wait until the PDBs allow it.
2. Confirm the machine is off or fenced, outside the cluster.
3. Set the out-of-service taint only if the node cannot come back.
4. Delete the Node object. Its Lease goes with it.
5. Start the new machine and join it with a short-lived token.
6. Label and taint the new Node as the old one was, so selectors match.
7. Check that the Pods land on the new Node and the volumes attach.

The checklist:

- Every stateful workload on the node has a PDB that allows the drain.
- The kured window is set, or your provider's maintenance window is.
- The node is fenced before the taint, and the taint is removed afterwards.
- Only the maintenance role can patch Nodes.
- The kured namespace is registered as an exception, and nothing else runs
  in it.
- The rollback is written down, and it has been tried on one node.

## Test your understanding

1. The API answers an allowed eviction with `201`, but the docs say `200`.
   What should a script check, and what does a `429` mean?

    <details>
    <summary>Answer</summary>

    Treat any 2xx as allowed. The lab's 1.37 server answered `201`. A `429` means
    the eviction is not allowed right now, because the PDB has no disruption left,
    or because of API rate limiting. Retry later, and read the `causes` list to
    see which budget refused it. Do not turn a `429` into a forced delete.

    </details>

2. A replacement StatefulSet Pod stays Pending after the old node is replaced.
   Why does a new Node not fix it?

    <details>
    <summary>Answer</summary>

    The PersistentVolume carries a node affinity that names the old node, and the
    scheduler places the Pod only where that affinity matches. The lab's event
    read "didn't match PersistentVolume's node affinity". A new Node does not
    change the PV. The fix is in the storage design, which [chapter 03.06][c-03-06]
    covers.

    </details>

3. Which component must finish before a VolumeAttachment goes away, and how
   does it say so?

    <details>
    <summary>Answer</summary>

    The external attacher for the driver the VolumeAttachment names. It adds its
    own finalizer, `external-attacher/hostpath-csi-k8s-io` in the lab, and the
    object stays until that attacher removes it. Removing the finalizer by hand
    skips the attacher's work, so do it only when the volume and its node are both
    gone.

    </details>

4. (Security.) Who may add the out-of-service taint, and what does it allow?

    <details>
    <summary>Answer</summary>

    Anyone who can patch Node objects can add it. Keep that permission with the
    maintenance role and out of general operator roles. The taint lets the
    controllers force delete Pods without a toleration and detach their volumes
    immediately. The docs warn that doing this to a node that is still running can
    corrupt data. Fence first, and record who added the taint.

    </details>

5. A kured Pod that holds the lock restarts. What happens to the lock?

    <details>
    <summary>Answer</summary>

    The lock is an annotation on the kured DaemonSet. A kured that holds it
    uncordons its own node on start, unless the lock records that the node was
    already cordoned, and then releases the lock. In the lab, the lock passed to
    the other node once the Pod was deleted (step 25). If the holder died without
    releasing, the annotation stays until `--lock-ttl` expires or someone removes
    it.

    </details>

6. (Security.) kured needs host namespaces and privilege. What Pod Security
   level does its namespace take, and what must the registry say?

    <details>
    <summary>Answer</summary>

    The release manifest sets `hostPID: true`, `privileged: true` and a `hostPath`
    mount, so the namespace must be labelled `privileged`. The `restricted` level
    refuses all three, as the admission warning in lab step 21 shows. The
    namespace needs an entry in `security/namespace-exceptions.yaml` with its
    reason, its chapter and an expiry within 12 months. Keep that exception to the
    kured namespace.

    </details>

7. What can the lab not show about graceful shutdown, and why?

    <details>
    <summary>Answer</summary>

    It cannot show the shutdown taking effect. The kind node has no D-Bus system
    socket, so the kubelet's shutdown manager failed to start (step 27), and the
    node stayed Ready. The lab could read the settings from `/configz`, but it
    could not show systemd holding the shutdown open or Pods finishing inside
    their grace period. Run it on a systemd node with D-Bus to see those.

    </details>

8. The lab removed a VolumeAttachment's finalizer by hand. Why was that safe
   there, and what would make it unsafe elsewhere?

    <details>
    <summary>Answer</summary>

    The volume was a directory on a node the lab had already stopped for good, and
    the Pod that used it was gone. Nothing could still write to it. Removing the
    finalizer skips the driver's unpublish call, so on a real cluster it is safe
    only after you have shown that the node is off and nothing uses the volume.
    Otherwise two nodes may write to one volume.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.14, Application
  Considerations**: designing applications to survive disruption, which
  [06.05][c-06-05] cites for budgets and graceful termination.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Stateful Service***: the identity
  and storage requirements behind the "at most one" Pod, which [01.05][c-01-05]
  cites.
- Official: [Node shutdown][node-shutdown], for graceful and non-graceful
  shutdown, the out-of-service taint and the six-minute force detach.
- Official: [API-initiated eviction][evict], for the Eviction object and its
  answers.
- Official: [Force delete a StatefulSet Pod][force-delete], for why the "at
  most one" rule makes a forced delete risky.
- The [kured documentation][kured-docs], with its [configuration][kured-cfg]
  and [operation][kured-op] pages.
- [KEP 2268, non-graceful node shutdown][kep-2268], the design behind the
  out-of-service taint, and the [Kubernetes 1.28 post on its GA][ga-blog].
- The [Container Storage Interface specification][csi-spec], for
  `ControllerUnpublishVolume`.
- [csi-driver-host-path][hp-repo], the test driver the lab used.
- [Node lifecycle conditions][nlc].

[c-08-03]: ../08-day-2-operations/03-troubleshooting-playbook.md
[c-08-03-runbook]: ../08-day-2-operations/03-troubleshooting-playbook.md#a-notready-node-the-runbook
[c-08-03-autorepair]: ../08-day-2-operations/03-troubleshooting-playbook.md#auto-repair-on-managed-platforms
[c-06-05]: ../06-production-readiness/05-reliability-and-disruptions.md
[c-08-01]: ../08-day-2-operations/01-cluster-lifecycle.md
[c-01-05]: ../01-core-workloads/05-statefulsets.md
[c-03-06]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md
[c-05-01]: ../05-security/01-authn-authz-rbac.md
[c-05-02]: ../05-security/02-pod-security.md
[c-05-09]: ../05-security/09-running-security-on-a-platform-team.md
[c-10-08]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md
[c-19-01]: 01-kubelet-configuration-and-eviction.md
[c-19-08]: 08-cluster-api-and-clusterclass.md
[baseline]: ../01-core-workloads/01-pods.md#baseline
[script]: ../examples/security-lab/labs/19-04.sh
[transcript]: ../examples/security-lab/evidence/19-04.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48921966517
[evict]: https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/
[drain]: https://kubernetes.io/docs/reference/kubectl/generated/kubectl_drain/
[node-shutdown]: https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/
[force-delete]: https://kubernetes.io/docs/tasks/run-application/force-delete-stateful-set-pod/
[taints]: https://kubernetes.io/docs/reference/labels-annotations-taints/#node-kubernetes-io-out-of-service
[gates-removed]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates-removed/
[feature-gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[kubelet-api]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/
[kcm]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[csidriver]: https://kubernetes.io/docs/reference/kubernetes-api/config-and-storage-resources/csi-driver-v1/
[nodes-docs]: https://kubernetes.io/docs/concepts/architecture/nodes/
[csr-docs]: https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/
[nlc]: https://kubernetes.io/docs/reference/node/node-lifecycle-conditions/
[nlc-blog]: https://kubernetes.io/blog/2026/09/09/kubernetes-v1-37-node-lifecycle-conditions/
[ga-blog]: https://kubernetes.io/blog/2023/08/16/kubernetes-1-28-non-graceful-node-shutdown-ga/
[kep-2268]: https://www.kubernetes.dev/resources/keps/2268/
[reconciler]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/volume/attachdetach/reconciler/reconciler.go
[adc]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/volume/attachdetach/attach_detach_controller.go
[flag-commit]: https://github.com/kubernetes/kubernetes/commit/13dddca6a2c11a72e804f8ae65787a86be84b05a
[csi-spec]: https://github.com/container-storage-interface/spec/blob/master/spec.md
[hp-repo]: https://github.com/kubernetes-csi/csi-driver-host-path
[hp-deploy]: https://github.com/kubernetes-csi/csi-driver-host-path/tree/v1.19.0/deploy/kubernetes-1.35/hostpath
[hp-server]: https://github.com/kubernetes-csi/csi-driver-host-path/blob/v1.19.0/pkg/hostpath/controllerserver.go
[kind-release]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[kured-docs]: https://kured.dev/docs/
[kured-cfg]: https://kured.dev/docs/configuration/
[kured-op]: https://kured.dev/docs/operation/
[kured-install]: https://kured.dev/docs/installation/
[kured-manifest]: https://github.com/kubereboot/kured/releases/download/1.23.0/kured-1.23.0-combined.yaml
[kured-command]: https://github.com/kubereboot/kured/blob/1.23.0/pkg/reboot/command.go
