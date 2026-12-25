# Control-plane failure drills

> A method for "the API is down or wrong", with four faults run on kind.

**Estimated time:** ~40 min read · ~25 min hands-on (the lab is scripted and
runs for 10 minutes; the longest part is waiting for a certificate to expire)

**Prerequisites:** [00.04][c0004] for the control plane in depth, [00.07][c0007]
for the kind cluster the lab builds, [08.03][c0803] for the troubleshooting
playbook, and [11.08][c1108] for etcd and the highly available control plane.

**You'll know after this:**

- point a symptom at one control-plane component from kubectl output
- check that component from the node when the API server does not answer
- read an etcd `NOSPACE` alarm and recover from it
- tell an expired client certificate from an authorization failure
- say what running Pods do while the API server is gone

<!-- tags: control-plane, troubleshooting, etcd, certificates, kubelet -->

## Why this exists

When the API server stops answering, the tools you normally use stop with it.
kubectl cannot show you the cluster, so the first question changes. It is no
longer "what is my workload doing". It is "which part of the control plane has
stopped, and can I see it from somewhere else". Guessing at that answer costs
the first hour of an incident.

[08.03][c0803] covers workload and worker faults. Its runbook step 5, "when it
is not a stopped kubelet", stays on the node. This chapter picks up when the
suspect is the control plane itself. For a node that reports NotReady, read
[08.03, A NotReady node: the runbook][c0803-notready] first. This chapter does
not repeat it.

This chapter runs four faults on a kind cluster:

1. a typo in the kube-apiserver static Pod manifest
2. the scheduler and then the controller manager manifests moved out of the
   manifests directory
3. etcd history written until etcd raises the `NOSPACE` alarm
4. a client certificate that expires

[11.08][c1108] narrates the `NOSPACE` recovery but does not run it. This
chapter runs it, so you can see each step return what the text says it
returns.

Each fault is injected on purpose, diagnosed from the outside in, and
repaired. The lab is scripted, and each step's output is recorded, so you can
compare your own run with the one in the chapter.

## Mental model

Four facts carry the rest of the chapter.

- **The API server is the only door.** kubectl, the scheduler, the controller
  manager and every kubelet reach the cluster state through it. Nothing else
  reads or writes that state for them.
- **The scheduler and the controller manager are clients.** They watch the
  API and write back to it. When one stops, it stops quietly. kubectl output
  does not say it is down. The symptom is work that never happens: a Pod that
  stays Pending, or a ReplicaSet that never appears.
- **etcd is the state.** Every object the API server stores lives in etcd. The
  API server serves many reads from its watch cache, so reads can keep working
  while writes fail ([11.08][c1108] describes the cache). When etcd cannot
  take writes, the API server cannot accept changes, even if it still answers
  reads.
- **The kubelet runs static Pods without the rest.** It reads manifests from
  its `staticPodPath` and keeps those Pods running. The API server does not
  have to be up for that. The kubelet creates a mirror Pod on the API server
  for each static Pod, so the API server can show it, but the API server does
  not schedule it or supervise it.

Running Pods keep running when the API is gone. The kubelet keeps the Pods it
manages alive. What stops is change: no new Pods, no rescheduling, no scaling,
and no reaction to a failed node until the API comes back.

The useful question during an outage is therefore not "is the cluster down".
It is "which of the API server, the scheduler, the controller manager and
etcd has stopped, and what evidence can I collect from where I stand".

## Threats and controls

The threats here belong to the control plane itself. Each one lets someone
reach or break the cluster without using the normal path.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Write access to `/etc/kubernetes/manifests` is control of the control plane. Static Pods are managed by the kubelet without the API server observing them | Limit who can write on the node. The API server holds only a mirror Pod, so editing the file is not an API write | [05.06][c0506], [Pods, section Static Pods][static-pods] |
| A leaked client certificate cannot be revoked. "Kubernetes 1.37 does not support certificate revocation. Any certificate that is issued remains valid until it expires" | Request a short lifetime with `expirationSeconds` on the CSR. The minimum is 600 | [Authentication][authn], [CSR][csr] |
| Anyone who can create objects can fill etcd and make the cluster read-only | Set `--quota-backend-bytes` on purpose and alert on the database size. `count/configmaps` and other object-count quotas bound how many objects exist, not how often one changes. API priority and fairness limits the request rate | [08.04][c0804], [11.03][c1103], [Resource quotas][quotas] |
| Debug endpoints are access paths. `nodes/proxy` `get` reaches kubelet APIs that can run commands in any container on the node | Grant `get` on `/statusz` and `/flagz` only. Never grant `nodes/proxy` to a debugging identity | [05.06][c0506], [System logs][system-logs] |
| A drill runs on the wrong cluster | The script uses a kubeconfig file of its own, refuses to run if a kind cluster of its name exists, and stops unless the context starts with `kind-` | [00.07][c0007] |

The threats in this table are specific to the control plane. Workload threats
are covered in the Part 05 chapters linked above.

## Diagrams

### Diagram A: where to look when the API does not answer

Start at the top. The first question is whether kubectl gets any answer at
all, even an error from the server. The left side of the tree reads kubectl
output. The right side works from the node, where the API server is not
needed.

```mermaid
flowchart TD
    A["Cluster misbehaves"] --> B{"Does kubectl get any answer?"}
    B -->|"Yes"| C{"What does the answer show?"}
    C -->|"Pending with no events"| D["Scheduler: Lease, its Pod"]
    C -->|"No ReplicaSet or frozen status"| E["Controller manager: Lease"]
    C -->|"Writes fail, reads work"| F["etcd alarm: check for NOSPACE"]
    C -->|"One identity Unauthorized"| G["That identity's certificate"]
    B -->|"No"| H["On the node: crictl ps -a"]
    H --> I{"Did the container exit?"}
    I -->|"Yes"| J["crictl logs on that container"]
    I -->|"No"| K["Kubelet journal, manifest"]
```

Read each branch as a question with one answer. A Pending Pod with no events
points at the scheduler. No ReplicaSet, or a status that never changes, points
at the controller manager. Writes that fail while reads still work point at an
etcd alarm. One identity that gets Unauthorized, while others work, points at
that identity's certificate. An identity that gets `Forbidden` was
authenticated, and its Role or RoleBinding is the place to look.

When kubectl gets no answer, the node is the next place to look. `crictl ps -a`
lists the containers the runtime knows about, including the ones that exited.
If the container exited, its logs are the first place to read. If the container
is still running, or never started, read the kubelet journal and the manifest
the kubelet was given.

The runbook table later in this chapter follows the same branches. Use the
table during an incident and the tree when you are learning the method.

## Reading the control plane when kubectl may not answer

When the API server is down, `kubectl` has nothing to ask. This section
covers the other places a control plane tells you what it is doing: the
manifest files that define it, the node's container runtime and kubelet
logs, the health ports each component serves, the Leases that record who
leads, and the z-pages that show a running component's flags. Every output
block is copied from the lab run captured for this chapter.

When kubectl answers, start with the API, because it holds the most
information. When it does not, start on the node, because the node still
answers. Read the flags and the logs last, once you know what you are looking
for.

The commands use three shell variables. `CP` is the container name of the
control-plane node, `WK` is the worker's, and `TOKEN` is a bearer token for
a ServiceAccount that may read `/statusz` and `/flagz` on the scheduler. The
z-pages part below shows how the lab grants that.

### Static Pods: the control plane is files

On a kubeadm cluster, the control plane is not a set of Deployments. It is a
set of files on the control-plane node. The kubelet reads a directory, and
each Pod manifest in it becomes a static Pod that the kubelet runs and
restarts on its own. The kubelet does not need the API server to start one.

The directory comes from `staticPodPath` in the kubelet's config file. The
kubelet scans that directory again and again, and `fileCheckFrequency`
sets how often. Its default is 20 seconds, per the
[kubelet configuration reference][kubelet-config]. The
[static Pod task][static-pod] says the kubelet scans the directory
periodically. A file added to the directory starts a Pod
within that window, and a file removed from it stops one.

kind nodes are kubeadm nodes, and they follow the same pattern: a kind
control-plane node has static Pod manifests. The lab's has four of them, for
etcd, kube-apiserver, kube-controller-manager and kube-scheduler. Step 2 of
the lab lists them and prints the path the kubelet is configured to scan.

```bash
docker exec "$CP" ls /etc/kubernetes/manifests
```

<!-- gate: output -->
```
etcd.yaml
kube-apiserver.yaml
kube-controller-manager.yaml
kube-scheduler.yaml
```

The kubelet's config names the directory it scans.

```bash
docker exec "$CP" grep staticPodPath /var/lib/kubelet/config.yaml
```

<!-- gate: output -->
```
staticPodPath: /etc/kubernetes/manifests
```

So `staticPodPath` is `/etc/kubernetes/manifests`. Any file you put there
becomes a running control-plane component, and any file you move out of it
stops one. That is the whole mechanism behind the drills in this chapter.

The lab also checks the etcd manifest for its flags. Two of them matter here:
the backend quota, and a flag that turns off fsync. The grep below is the
step 2 check, and the captured output shows both lines.

```bash
docker exec "$CP" cat /etc/kubernetes/manifests/etcd.yaml | grep -n 'quota-backend-bytes\|unsafe-no-fsync'
```

<!-- gate: output -->
```
34:    - --unsafe-no-fsync=true
35:    - --quota-backend-bytes=33554432
```

`33554432` bytes is 32 MiB, the quota the lab names in its step 2 heading.
`--unsafe-no-fsync=true` turns off fsync for etcd's writes, and the flag name
says why it is unsafe: a crash can lose data that etcd had acknowledged. It
is a lab choice, and you should not copy it into a cluster you care about.

The kubelet also creates a mirror Pod on the API server for each static Pod.
The mirror is an API object, so you can see it only while the API answers.
The kubelet, not the API server, decides whether the container runs. When the
API is down, the mirror is unreadable, but the containers keep running, and
the kubelet keeps restarting them.

### From the node: crictl, the kubelet journal and the health ports

With the API down, the node tools still answer. `crictl` talks to the
container runtime over its socket, and `journalctl` reads the kubelet's
journal. Neither needs the API server. The [crictl task][crictl] lists the
subcommands. The lab runs each one inside the control-plane container with
`docker exec`, because a kind node is a container. In production you reach the
node over SSH, or through a console or a bastion. `kubectl debug node` is not
an option for the outage in fault 1, because it creates a Pod through the API
server, and the API server is what is down. It works only while the API still
answers, as in faults 2 and 3. Chapter
[19.03](03-pod-start-path-and-node-debugging.md) covers
node access.

On a real kubeadm node, run `crictl` as root. It also needs the runtime's
socket, which you give it with `--runtime-endpoint
unix:///run/containerd/containerd.sock` or with a line in `/etc/crictl.yaml`.
The kind node image is already set up, so the lab passes no flag.

On a healthy control-plane node, `crictl ps` lists the four control-plane
containers, all `Running`. The lab prints this right after the cluster is up.

```bash
docker exec "$CP" crictl ps --name 'kube-apiserver|kube-scheduler|kube-controller-manager|etcd'
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED             STATE               NAME                      ATTEMPT             POD ID              POD                                                   NAMESPACE
1e895b59128fa       270fbeb697171       28 seconds ago      Running             etcd                      0                   8eaa71bb24e53       etcd-p19-05-drills-control-plane                      kube-system
0b44e754de4dd       bec5f0e1e2eeb       28 seconds ago      Running             kube-apiserver            0                   db9ab11fcf999       kube-apiserver-p19-05-drills-control-plane            kube-system
06c85db68d804       364b3c3d9ec19       28 seconds ago      Running             kube-controller-manager   0                   9d1fe8f9955e6       kube-controller-manager-p19-05-drills-control-plane   kube-system
10b76f069d0a1       1fabf80a1273a       28 seconds ago      Running             kube-scheduler            0                   66f748652bdb9       kube-scheduler-p19-05-drills-control-plane            kube-system
```

Three more node commands matter when a component has stopped. Fault 1 below
runs all three and quotes what they print.

- `crictl ps -a` also lists containers that have exited. Without `-a`, a
  crash-looping kube-apiserver looks as if it was never there.
- `crictl logs CONTAINER_ID` prints what an exited container wrote before it
  stopped. A flag the binary does not know shows up here.
- `journalctl -u kubelet` is the kubelet's own account of the Pod: the start,
  the exit and the back-off before the next start.

The health ports are the next check. Each component serves a health endpoint
on its own port, and the node can reach it without `kubectl`. Step 5 of the
lab probes all five from inside the control-plane container and prints the
HTTP status code. In a healthy cluster every line reads 200.

```bash
for probe in "apiserver https://127.0.0.1:6443/livez" "scheduler https://127.0.0.1:10259/livez" "controller-manager https://127.0.0.1:10257/healthz" "etcd http://127.0.0.1:2381/health" "kubelet http://127.0.0.1:10248/healthz"; do
  set -- $probe; printf '%-20s %s\n' "$1" "$(docker exec "$CP" curl -sk -o /dev/null -w '%{http_code}' "$2")"
done
```

<!-- gate: output -->
```
apiserver            200
scheduler            200
controller-manager   200
etcd                 200
kubelet              200
```

Each probe uses the path the component serves for health. The API server
uses `/livez` on 6443. The scheduler uses `/livez` on its secure port,
10259. The controller manager uses `/healthz` on 10257. etcd serves
`/health` on 2381, over plain HTTP in this lab. The kubelet uses `/healthz`
on 10248, also over plain HTTP.

Read the status code and nothing else. The
[health checks page][health] says machines should rely on the HTTP status
code, and that `/healthz` on the API server has been deprecated since v1.16.
Use `/livez` and `/readyz` there. The same page says `?verbose` is for people,
and that `?exclude=etcd` drops a check from the output. The lab did not run
the `?exclude` form.

The scheduler lets three health paths through without authorization. Its
[kube-scheduler reference][scheduler] says `--authorization-always-allow-paths`
defaults to `/healthz`, `/readyz` and `/livez`. That is why the probe above
needs no token for port 10259, and why `/statusz` and `/flagz` on the same
port do.

When nothing answers on a port, `curl` prints `000`. That is not a status
code the component chose. It means no HTTP response at all, and it is the
first sign to read on the node. Fault 1 shows the API server's port printing
it.

### From the API: /livez, /readyz and the Leases

When the API answers, it can tell you more than the node can. The readiness
endpoint with `?verbose` lists every check and its result. The lab prints
the last four lines of it.

```bash
kubectl get --raw '/readyz?verbose' | tail -n 4
```

<!-- gate: output -->
```
[+]poststarthook/apiservice-openapi-controller ok
[+]poststarthook/apiservice-openapiv3-controller ok
[+]shutdown ok
readyz check passed
```

The `[+]` prefix marks a check that passed. Scripts should use the status
code of `/readyz`, not parse these lines. The format is for people.

Leases are the second place to look. The kube-scheduler and the
kube-controller-manager each run more than one copy for availability, and
only one copy acts at a time. The copies elect a leader by holding a Lease
object in `kube-system`. The [Leases page][leases] describes the mechanism.
The lab lists both Leases like this.

```bash
kubectl -n kube-system get lease kube-scheduler kube-controller-manager
```

<!-- gate: output -->
```
NAME                      HOLDER                                                             AGE
kube-scheduler            p19-05-drills-control-plane_e87e308a-28de-4234-b309-087ecabf4486   25s
kube-controller-manager   p19-05-drills-control-plane_26e07b61-f3cb-4462-80ce-7d2a8552d196   25s
```

The `HOLDER` column names the copy that holds the lock. The holder renews the
Lease on a schedule, and the renewal moves the `renewTime` field forward.
When a holder stops, `renewTime` stops moving. Once the lease duration has
passed without a renewal, another copy may take the Lease over. Faults 2a and
2b read `renewTime` before and after a component stops, so the claim is
checked there.

How fast a replacement takes over depends on how the old holder stopped. The
kube-scheduler releases its Lease when it is stopped cleanly: it empties
`holderIdentity` and stamps `renewTime` at that moment, so a waiting copy does
not have to wait out the lease duration. The source sets `ReleaseOnCancel: true`
for the scheduler's election ([`options.go`][sched-opts]), and
[KEP-5366][kep-5366] notes that the scheduler already behaves this way. The
kube-controller-manager does not do this in 1.37. Its gate,
`ControllerManagerReleaseLeaderElectionLockOnExit`, is Alpha and off by
default ([feature gates][gates]). A holder that crashed, and a stopped
controller manager, leave a Lease that a fresh process must see unrenewed for
the whole 15 second lease duration before it takes over. Faults 2a and 2b show
both cases.

The scheduler's defaults are a lease duration of 15 seconds, a renew deadline
of 10 seconds and a retry period of 2 seconds. The
[kube-scheduler reference][scheduler] gives them, and step 6 of the lab prints
the values from the scheduler's own `/flagz`, shown in the z-pages section
below. If `renewTime` stays put for longer than the 15 second lease
duration, the holder has probably stopped renewing. Unless the old holder
released the Lease, the next copy can take it only after it has expired.

A stopped holder does not mean the component is gone. The copy may be up but
blocked, or its process may have died. The Lease tells you who should be
leading. The health ports and the node's logs tell you why they are not.

### z-pages: /statusz and /flagz

The z-pages show a running component's identity and its flags, in a form a
person can read at a glance. `ComponentStatusz` and `ComponentFlagz` are beta
in 1.37, and both gates are on by default there. The
[feature gates page][gates] gives the state, and the
[z-pages page][zpages] describes both pages. The KEP for `/flagz` lists Stable
in 1.37 as a milestone, per [KEP-4828][kep]. That is a plan in the KEP, not
what 1.37 ships, so this chapter says beta.

The structured form is JSON, and you ask for it with an `Accept` header such
as `application/json;v=v1beta1;g=config.k8s.io;as=Statusz`. The z-pages page
documents it. The lab did not run that request, so the output here is only
the plain text.

The plain text is for people. The z-pages page says it has no formatting
guarantees, and the lab shows why. The separator between a field name and its
value changed from run to run on the same component version, and the two
`/flagz` outputs below show it within one run. Do not parse these pages with a
script. Read the field names and values by eye.

```bash
kubectl get --raw /statusz
```

<!-- gate: output -->
```
apiserver statusz
Warning: This endpoint is not meant to be machine parseable, has no formatting compatibility guarantees and is for debugging purposes only.

Started:  Fri Dec 11 23:11:01 UTC 2026
Up:  0 hr 00 min 32 sec
Go version:  go1.26.6
Binary version:  1.37.0
Emulation version:  1.37
Paths:  /flagz /healthz /livez /metrics /readyz /statusz /version
```

The API server's `/flagz` lists its flags. The `grep` below picks out two
lines that matter in this drill: the privileged flag and the etcd endpoint
the API server dials.

```bash
kubectl get --raw /flagz | grep -i 'etcd-servers\|allow-privileged'
```

<!-- gate: output -->
```
allow-privileged:true
etcd-servers:[https://127.0.0.1:2379]
etcd-servers-overrides:[]
```

The scheduler serves `/statusz` and `/flagz` on its secure port, 10259, and
both need an authorized identity. In the lab's first run, the API server's
kubelet-client certificate (`kube-apiserver-kubelet-client`) got `403
forbidden` for them, so the lab now makes a ServiceAccount that may only `get`
those two paths. The 403 is not in the committed transcript, so the chapter
shows no output for it. The grant is small, and it carries no access to Pods,
Secrets or `nodes/proxy`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-05-zpages
  namespace: p19-05-drills
automountServiceAccountToken: false   # the token below is requested by hand
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p19-05-zpages
rules:
  - nonResourceURLs: ["/statusz", "/flagz"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p19-05-zpages
subjects:
  - kind: ServiceAccount
    name: p19-05-zpages
    namespace: p19-05-drills
roleRef:
  kind: ClusterRole
  name: p19-05-zpages
  apiGroup: rbac.authorization.k8s.io
```

The lab applies that, then asks for a token that lasts ten minutes:

```bash
TOKEN=$(kubectl -n "$NS" create token p19-05-zpages --duration=10m)
```

The lab sends the token with `curl` from inside the control-plane container.

```bash
docker exec "$CP" curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10259/statusz
```

The `-k` skips verification of the scheduler's self-signed serving
certificate. It is acceptable only on the node's loopback. Never send a token
this way across a network.

<!-- gate: output -->
```
kube-scheduler statusz
Warning: This endpoint is not meant to be machine parseable, has no formatting compatibility guarantees and is for debugging purposes only.

Started:  Fri Dec 11 23:11:01 UTC 2026
Up:  0 hr 00 min 33 sec
Go version:  go1.26.6
Binary version:  1.37.0
Emulation version:  1.37
Paths:  /configz /flagz /healthz /livez /metrics /readyz
```

The scheduler's `/flagz` gives the Lease settings you read in the previous
section. The grep below keeps the `leader-elect` lines.

```bash
docker exec "$CP" curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10259/flagz | grep -i 'leader-elect'
```

<!-- gate: output -->
```
leader-elect true
leader-elect-lease-duration 15s
leader-elect-renew-deadline 10s
leader-elect-resource-lock leases
leader-elect-resource-name kube-scheduler
leader-elect-resource-namespace kube-system
leader-elect-retry-period 2s
```

These lines are `name value`, with a space. The API server's `/flagz` above
used `name:value` in this run. In the previous run it was the other way round,
so the separator is not stable. Read the name and the value, and do not split
on a fixed character.

The z-pages do not show the effective config of every component. The
z-pages page says `/flagz` shows the command line flags and their defaults.
For the kubelet, the effective configuration can differ from its flags, so
read `/configz` instead. The next section does that through the API.

### NodeLogQuery, and why it does not help when the API is down

NodeLogQuery lets you read a node's system logs through the API server,
without a shell on the node. The
[system logs page][system-logs] describes it. The feature is Stable since
1.36, and its gate is locked on there. The query goes to the kubelet on the
node. While the API answers, the query returns the kubelet's log.

The feature needs a kubelet setting, `enableSystemLogQuery`. The
[kubelet configuration reference][kubelet-config] gives its default as
`false`. The system logs page words the defaults differently. The lab did not
test the default. It turns the setting on in its kind config, which the
set-up below shows, and reads the value back from the kubelet's `/configz`.

```bash
kubectl get --raw "/api/v1/nodes/$WK/proxy/configz" | grep -o '"enableSystemLog[A-Za-z]*":[a-z]*'
```

<!-- gate: output -->
```
"enableSystemLogHandler":true
"enableSystemLogQuery":true
```

Both settings must be on. The kubelet reference says `enableSystemLogQuery`
needs the handler on too, and it has security implications. Turn it on only
on a node where you need it.

With the setting on, a query for the worker's kubelet log works while the API
answers. The lab asks for the last two lines and cuts each to 150 columns:

```bash
kubectl get --raw "/api/v1/nodes/$WK/proxy/logs/?query=kubelet&tailLines=2" | cut -c1-150
```

<!-- gate: output -->
```
Dec 11 23:11:32.679954 p19-05-drills-worker kubelet[244]: I1211 23:11:32.679929     244 server.go:177] "Pod update broadcasted" podUID="7ee54553-7f29-
Dec 11 23:11:32.686146 p19-05-drills-worker kubelet[244]: I1211 23:11:32.685402     244 pod_startup_latency_tracker.go:144] "Observed pod startup dura
```

The query runs from the API server to the kubelet, so the API server is the
first hop. When the API server is down, the query fails before it reaches the
node. Fault 1 below runs the same query with the API server's container
exited, and it fails. The node tools in the previous part are what is left.

Log access is a privilege, and it is wider than it looks. Permission to
`nodes/proxy`, even `get`, also reaches the kubelet's powerful APIs, including
command execution in any container on that node. Grant it only with that
in mind. [Chapter 05.06][ch0506] covers the risk.

## Hands-on: four faults on a kind control plane

**Run it with its script.** The blocks below show what
[labs/19-05.sh](../examples/security-lab/labs/19-05.sh) runs, so do not paste
them as they stand.

This part breaks a control plane on purpose and repairs it. The lab builds a
kind cluster of its own, so it touches no cluster you already have. Each fault
is a deliberate action, labelled as one, and each is followed by what the node
and the API show. Run it only on a machine you own.

The lab script is [labs/19-05.sh][lab-script] and its recorded transcript is
[evidence/19-05.txt][lab-evidence]. Every command and output block below is
copied from that transcript, and a line left out is marked `# ...`. The
transcript has a heading for each of the lab's 19 steps, and this chapter
names a step by that number. To run the lab, start at the root of a checkout
and run `bash full-guide/examples/security-lab/labs/19-05.sh`. It needs
openssl, curl and a local Docker engine, not a remote Docker context, because
its kind config bind-mounts a host path. The script refuses to run when
`DOCKER_HOST` is set or the Docker context points at a remote engine. It downloads kind and kubectl into a
temporary directory, and it deletes its cluster and that directory when it
exits.

### Lab header

- **Tier A.** One kind cluster on one machine, with no cloud account.
- **Versions.** kind v0.33.0. Node image `kindest/node` v1.37.0, pinned by
  digest (`sha256:a1ed56cf...`, the full digest is in the script). kubectl
  v1.37.2. etcd 3.7.0, which the endpoint status in fault 3 prints. busybox
  pinned by digest (`sha256:73aaf090...`, tag 1.36).
- **Where it ran.** On a GitHub Actions runner with 4 vCPU and about 16 GiB of
  memory (Ubuntu 26.04.1 LTS, Docker 29.4.2), through the repository's
  `lab-on-runner.yml` workflow. The lab host was full on every run, so the
  workflow sent each run to a runner. The transcript is run 5 of 5, at
  [this workflow run][runner-run].
- **Result.** The script exited 0 and printed `checks failed: 0`. The leak
  check on the transcript found nothing. The lab ran for 10 minutes, and the
  longest part of that is the wait for the certificate to expire.
- **Footprint.** The two kind nodes used about 0.8 GiB between them. The last
  part of the hands-on shows the numbers.
- **Cleanup.** The cluster is `p19-05-drills`. The script refuses to run if a
  kind cluster of that name exists, and it deletes the cluster at the end and
  when it fails.

The transcript's own header says it is a runner recording, and its tier line
says the run used "a kind cluster of 0 nodes":

<!-- gate: output -->
```text
# Runner recording for 19-running-kubernetes-yourself/05-control-plane-failure-drills.md.
# ...
# Tier A: a kind cluster of 0 nodes, Kubernetes  (kind v0.33.0,
```

That line is not a mistake in the lab. The script builds its own cluster, so
the workflow had no cluster of its own to count, and its fields for the
Kubernetes version and the node runtime are empty. The versions that ran are
the ones in the list above and in the `kubectl get nodes` output below.

Two settings in this cluster suit a disposable lab and nothing else. etcd runs
with `--unsafe-no-fsync=true` because the lab host's disk is slow, and with a
32 MiB `--quota-backend-bytes`, so that fault 3 takes seconds. Never copy
`unsafe-no-fsync` to a cluster whose data you need. It lets a crash lose
writes that etcd had acknowledged.

**What did not work the first time.**

- Two attempts to create the cluster by hand on the busy lab host, with a
  16 MiB quota, failed in `kubeadm init` with `could not bootstrap the admin
  user ... context deadline exceeded`. The lab did not separate the quota from
  the load on the host. A 32 MiB quota worked in all five recorded runs.
- In the first scripted run, the scheduler's `/statusz` answered 403 for the
  API server's kubelet-client certificate (`kube-apiserver-kubelet-client`).
  The lab now uses a ServiceAccount that may only `get` `/statusz` and
  `/flagz`.
- The docs show `/flagz` as `name=value`. In this transcript the API server
  prints `name:value` and the scheduler prints a space. In run 4 it was the
  other way round. The separator in `/statusz` also changed from run to run,
  so this chapter quotes only what the transcript holds.
- The first wait for fault 1 returned early, because the old API server
  container takes its grace period to stop. The script now waits for the new
  container to have exited. Commands that ran together in one block printed
  their output interleaved, so each command now runs on its own.

### Set-up: a cluster, a workload and a certificate that will expire

**Step 1: the tools.** The script checks the kind and kubectl binaries against
the SHA-256 files each project publishes next to its release, and it stops on a
mismatch. The transcript prints the result for each file:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

The versions it ran:

```bash
kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

**Step 2: the cluster.** The script writes a kind config and creates one
control plane and one worker. The config also mounts the repository's Pod
Security admission file, so `restricted` is the cluster's default. Two parts of
it matter for the drills. Both are fragments of kind's `kubeadmConfigPatches`,
so they show no `kind:` line. The first sets two etcd flags through kubeadm:

```yaml
etcd:
  local:
    extraArgs:
      # Lab cluster only: the disk is slow and the cluster is disposable.
      - name: unsafe-no-fsync
        value: "true"
      - name: quota-backend-bytes
        value: "33554432"
```

The second makes the kubelets answer the node log query:

```yaml
enableSystemLogQuery: true
```

The command that creates the cluster, with its output filtered to two lines:

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p19-05-drills" ...
Set kubectl context to "kind-p19-05-drills"
```

The script then stops unless the context starts with `kind-`. In this run the
cluster was ready 48 seconds after `kind create`:

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                          STATUS   ROLES           AGE   VERSION
p19-05-drills-control-plane   Ready    control-plane   26s   v1.37.0
p19-05-drills-worker          Ready    <none>          12s   v1.37.0
```

Step 2 also prints the manifests directory, the kubelet's `staticPodPath`, the
two etcd flags and the four control-plane containers. The first part of this
chapter quotes all four outputs.

**Step 3: the workload.** The script makes a namespace that enforces
`restricted`, a ServiceAccount, a default-deny NetworkPolicy and one
Deployment called `web`. It carries the baseline in full. [01.01][c0101]
explains each field, so this chapter does not. [02.06][c0206] covers the
NetworkPolicy. The workload has no allow rule because it only sleeps.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-05-drills
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-05-app
  namespace: p19-05-drills
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-05-drills
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p19-05-drills
spec:
  replicas: 1
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      serviceAccountName: p19-05-app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

The script applies this file and waits for the rollout:

```bash
kubectl apply -f workload.yaml
kubectl -n "$NS" rollout status deployment/web --timeout=180s
```

<!-- gate: output -->
```text
namespace/p19-05-drills created
serviceaccount/p19-05-app created
networkpolicy.networking.k8s.io/default-deny created
deployment.apps/web created
# ...
Waiting for deployment "web" rollout to finish: 0 of 1 updated replicas are available...
deployment "web" successfully rolled out
```

**Step 4: the certificate.** This step comes early because the certificate
takes ten minutes to expire, and fault 4 has to wait for that. The lab issues a
client certificate for a user called `p19-05-alice` and gives it the shortest
life a CSR can ask for. With `spec.expirationSeconds` set, the built-in signer
issues a certificate that lives that many seconds, and the minimum valid value
is 600. The built-in signers use the smaller of that value and the cluster's
signing duration, as the [CSR reference][csr] says. The fields the lab sets
look like this:

```yaml
spec:
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 600   # the minimum the API accepts is 600
  request: <base64 PEM of the CSR>
  usages: [client auth]
```

The user gets a Role that lets her read Pods in the lab namespace, and nothing
else:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pod-reader
  namespace: p19-05-drills
rules:
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: alice-pod-reader
  namespace: p19-05-drills
subjects:
  - kind: User
    name: p19-05-alice
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: pod-reader
  apiGroup: rbac.authorization.k8s.io
```

```bash
kubectl apply -f rbac.yaml
```

<!-- gate: output -->
```text
role.rbac.authorization.k8s.io/pod-reader created
rolebinding.rbac.authorization.k8s.io/alice-pod-reader created
```

The script submits the CSR and approves it. The lab approves its own request,
which is a decision for a person or a policy on a real cluster. The CSR shows a
ten-minute duration and the `Approved,Issued` condition:

```bash
csr_for p19-05-alice
issue p19-05-alice
kubectl get csr p19-05-alice
```

<!-- gate: output -->
```text
certificatesigningrequest.certificates.k8s.io/p19-05-alice created
# ...
certificatesigningrequest.certificates.k8s.io/p19-05-alice approved
# ...
NAME           AGE   SIGNERNAME                            REQUESTOR          REQUESTEDDURATION   CONDITION
p19-05-alice   1s    kubernetes.io/kube-apiserver-client   kubernetes-admin   10m                 Approved,Issued
```

`csr_for` and `issue` are helpers in the script. `csr_for` submits the request
for the key in `alice.key`, and `issue` approves it and writes `alice.crt` and
a kubeconfig. In this run `notAfter` is 23:21:32 GMT, so the certificate was
issued at 23:11:32 GMT, and `notBefore` is five minutes before that:

```bash
openssl x509 -in alice.crt -noout -subject -startdate -enddate
```

<!-- gate: output -->
```text
subject=CN=p19-05-alice
notBefore=Dec 11 23:06:32 2026 GMT
notAfter=Dec 11 23:21:32 2026 GMT
```

The kubeconfig works, and the API server confirms the identity it sees:

```bash
kubectl --kubeconfig alice.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig alice.kubeconfig get pods
```

<!-- gate: output -->
```text
p19-05-alice
# ...
NAME                  READY   STATUS    RESTARTS   AGE
web-8d69c594d-z2h8z   1/1     Running   0          2s
```

Kubernetes 1.37 does not support certificate revocation. A certificate that
was issued stays valid until `notAfter`, as the
[authentication reference][authn] says. If this key leaked, the ten-minute life
would be what limits the damage. Fault 4 shows the end of that life.

### Reading the healthy cluster

Steps 5 and 6 read the healthy control plane before any fault: the health
ports, the Leases, the z-pages and the node log query. Their output is in the
first part of this chapter, under "Reading the control plane when kubectl may
not answer". Each fault below compares what it sees with those readings, so
read them first if you skipped them.

### Fault 1: a typo in the API server manifest

This is a deliberate action. The script changes one flag name in the
kube-apiserver static Pod manifest. The flag `--allow-privileged` becomes
`--allow-priviliged`, with a missing letter. Before the edit the script copies
the manifest to `/root/kube-apiserver.yaml.orig` inside the node, so the fix
can be checked against it. The `sed` edit is:

```bash
docker exec "$CP" sed -i 's/--allow-privileged=true/--allow-priviliged=true/' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec "$CP" grep -n 'allow-priv' /etc/kubernetes/manifests/kube-apiserver.yaml
```

<!-- gate: output -->
```text
16:    - --allow-priviliged=true
```

The kubelet sees the file change and replaces the container. The old API
server container takes its termination grace period to stop, so the API keeps
answering for a while after the edit. The script waits until the API has
stopped answering and the new container has exited. That took 43 seconds here,
and 37, 41 and 41 seconds in three earlier runs. The `kubectl` call that
follows is the first sign of the fault:

```bash
wait_until 180 typo_effect; echo "the API was down, and the new container had exited, $((SECONDS-FAULT_AT)) seconds after the edit"
kubectl get nodes --request-timeout=5s
```

<!-- gate: output -->
```text
the API was down, and the new container had exited, 43 seconds after the edit
# ...
context deadline exceeded - error from a previous attempt: EOF
```

The tail of that error varies. The third run ended in `read: connection reset
by peer`. Either way `kubectl` cannot reach the API, so the next step asks the
node.

With the API down, the node shows four things. First, `crictl ps -a` lists the
kube-apiserver container as `Exited`. ATTEMPT 1 means the kubelet had already
started it a second time:

```bash
docker exec "$CP" crictl ps -a --name kube-apiserver
```

<!-- gate: output -->
```text
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                                          NAMESPACE
3581aa519618a       bec5f0e1e2eeb       4 seconds ago       Exited              kube-apiserver      1                   c0bff0fb39219       kube-apiserver-p19-05-drills-control-plane   kube-system
```

Second, the container's logs name the bad flag. A flag the API server does not
know makes it exit at once, so the first line of the log is the answer:

```bash
docker exec "$CP" crictl logs "$(docker exec "$CP" crictl ps -a --name kube-apiserver -q | head -1)" 2>&1 | head -n 2
```

<!-- gate: output -->
```text
Error: unknown flag: --allow-priviliged
```

Third, the kubelet journal says the container is in `CrashLoopBackOff`. The
kubelet keeps restarting the failing container and waits between restarts:

```bash
docker exec "$CP" journalctl -u kubelet --no-pager --since '-3min' | grep -i 'kube-apiserver' | grep -o 'StartContainer.*CrashLoopBackOff: [^,]*' | tail -n 1 | tr -d '\\' | cut -c1-200
```

<!-- gate: output -->
```text
StartContainer" for "kube-apiserver" with CrashLoopBackOff: "back-off 10s restarting failed container=kube-apiserver pod=kube-apiserver-p19-05-drills-control-plane_kube-system(d719fab1ff681c4d19887a12
```

Fourth, the API port on the node answers nothing. The status code `000` means
that `curl` got no HTTP response at all:

```bash
docker exec "$CP" curl -sk -o /dev/null -w 'apiserver port 6443: %{http_code}\n' https://127.0.0.1:6443/livez
```

<!-- gate: output -->
```text
apiserver port 6443: 000
```

The node log query also needs the API, so it fails too. The error is the
same kind as the `kubectl` error above:

```bash
kubectl get --raw "/api/v1/nodes/$WK/proxy/logs/?query=kubelet&tailLines=2" --request-timeout=5s
```

<!-- gate: output -->
```text
Unable to connect to the server: EOF
```

The control plane is down, but the workload is not. The worker's kubelet
keeps the `app` container of the `web` Pod running. A running workload does
not show the outage. It only shows that nothing can change it now:

```bash
docker exec "$WK" crictl ps --name app
```

<!-- gate: output -->
```text
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                   NAMESPACE
36f114aa2a37d       b116e15507444       50 seconds ago      Running             app                 0                   662f6d3f99500       web-8d69c594d-z2h8z   p19-05-drills
```

The readings point to one cause, and it is in the manifest. The log names the
flag, and the journal names the restart loop. Check the manifest next.

**The fix.** The script reverses the typo. It then checks the manifest against
the copy it saved before the fault, and times how long the API takes to answer
again:

```bash
docker exec "$CP" sed -i 's/--allow-priviliged=true/--allow-privileged=true/' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec "$CP" diff /root/kube-apiserver.yaml.orig /etc/kubernetes/manifests/kube-apiserver.yaml && echo "the manifest matches the saved copy"
wait_until 240 kubectl get --raw /readyz --request-timeout=3s; echo "the API answered again $((SECONDS-FIX_AT)) seconds after the fix"
kubectl get --raw /readyz
```

<!-- gate: output -->
```text
the manifest matches the saved copy
# ...
the API answered again 17 seconds after the fix
# ...
ok
check: both nodes are Ready again: ok
```

The API server came back 17 seconds after the fix. The five runs gave 31, 14,
18, 16 and 17 seconds, so expect about 15 to 30 seconds. The kubelet picked up
the corrected file and started a new container, and the script's check
confirmed that both nodes were `Ready` again. Two points carry over to a real
cluster. Keep a copy of every control-plane manifest before you edit it,
because the copy is what proves the fix is the reverse of the typo. And read
the container's log before the manifest, because the log names the exact flag
the component rejects.

### Fault 2a: the scheduler's manifest moved out

Fault 2 stops a control-plane component by moving its static Pod manifest out
of the directory the kubelet watches. Fault 2a takes the scheduler away, and
fault 2b, after it, takes the controller manager. The API server stays up
through both, so `kubectl` keeps working, and the signs are in what does not
happen. The kubelet removes a static Pod when its file disappears from the
directory, as the [static Pod page][static-pod] describes.

Before the fault, read the scheduler's Lease twice, to see what a healthy
holder looks like. The scheduler's `renewTime` should move. Right after fault
1 it may not yet, because the scheduler needs a moment to renew once the API
answers again, so the lab first waits until it does. `lease_line` and
`lease_moves` are small helpers in the script. `lease_line` prints the clock
and the Lease's last renewal. `lease_moves` reads `renewTime` twice, 3 seconds
apart, and succeeds if the two differ.

```bash
lease_line() { date -u +'now:        %FT%TZ'; kubectl -n kube-system get lease "$1" -o jsonpath='renewTime:  {.spec.renewTime}{"\n"}'; }
lease_moves() { local a b; a=$(kubectl -n kube-system get lease "$1" -o jsonpath='{.spec.renewTime}'); sleep 3; b=$(kubectl -n kube-system get lease "$1" -o jsonpath='{.spec.renewTime}'); [ -n "$b" ] && [ "$a" != "$b" ]; }
```

```bash
wait_until 120 lease_moves kube-scheduler; echo "the scheduler Lease is being renewed"
lease_line kube-scheduler
sleep 6
lease_line kube-scheduler
```

<!-- gate: output -->
```
the scheduler Lease is being renewed
# ...
now:        2026-12-11T23:13:38Z
renewTime:  2026-12-11T23:13:37.948050Z
# ...
now:        2026-12-11T23:13:44Z
renewTime:  2026-12-11T23:13:43.957342Z
```

The two readings are 6 seconds apart, and `renewTime` moved by 6.01 seconds.
Each `renewTime` is within a second of the clock beside it. The holder renews
every 2 seconds, the retry period, so a running scheduler keeps this Lease
within a few seconds of the clock.

Fault 2a, deliberate: move the scheduler manifest out of the directory, then
wait until its container is gone.

```bash
docker exec "$CP" mv /etc/kubernetes/manifests/kube-scheduler.yaml /root/kube-scheduler.yaml
wait_until 120 sh -c '[ -z "$(docker exec "$CP" crictl ps --name kube-scheduler -q)" ]'; echo "the scheduler container is gone"
```

<!-- gate: output -->
```
the scheduler container is gone
```

The lab builds its test objects with a helper, `mkpod`, that prints a complete
Pod or Deployment with the baseline. Here is the Pod it prints for
`pending-demo`. The lab applies it, then waits 20 seconds before it looks:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: pending-demo
  namespace: p19-05-drills
  labels: {app: pending-demo}
spec:
  serviceAccountName: p19-05-app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 8Mi}
        limits: {memory: 16Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

```bash
mkpod Pod pending-demo > pending-demo.yaml
kubectl apply -f pending-demo.yaml
```

<!-- gate: output -->
```
pod/pending-demo created
```

Now look at the Pod. It is Pending, and it has no node.

```bash
kubectl -n "$NS" get pod pending-demo -o wide
```

<!-- gate: output -->
```
NAME           READY   STATUS    RESTARTS   AGE   IP       NODE     NOMINATED NODE   READINESS GATES
pending-demo   0/1     Pending   0          21s   <none>   <none>   <none>           <none>
```

Next, read its events. With the scheduler away, there are none.

```bash
kubectl -n "$NS" describe pod pending-demo | sed -n '/^Events:/,$p'
```

<!-- gate: output -->
```
Events:          <none>
```

Then check whether the scheduler's mirror Pod still exists in `kube-system`.
The kubelet creates a mirror Pod on the API server for each static Pod, so a
running scheduler has one.

```bash
kubectl -n kube-system get pods -l component=kube-scheduler
```

<!-- gate: output -->
```
No resources found in kube-system namespace.
```

The container is gone and so is the mirror Pod. Last, compare the time now
with the scheduler's Lease.

```bash
lease_line kube-scheduler
```

<!-- gate: output -->
```
now:        2026-12-11T23:14:05Z
renewTime:  2026-12-11T23:13:44.826747Z
```

The last `renewTime`, 23:13:44, came less than a second after the previous
reading, and it is about 20 seconds behind the clock. Its 23:13:44.8 is off
the 2 second rhythm of the two readings before the fault. This off-rhythm
write is the scheduler's release on a clean stop; the lab did not read
`holderIdentity` to confirm it. An empty holder is the stronger sign, so read
it too: `kubectl -n kube-system get lease kube-scheduler -o
jsonpath='{.spec.holderIdentity}'`. The kube-scheduler and kube-controller-manager use Leases to
elect one active instance, as the [Leases page][leases] explains, and the
[kube-scheduler reference][scheduler] gives the default lease duration as 15 s
(`--leader-elect-lease-duration`). A `renewTime` that has not moved for longer
than that, after it moved every 2 seconds, means the holder stopped renewing.
Compare it with the clock, as the lab does, and with an earlier reading of the
same Lease, because a single reading cannot tell a stopped holder from one
that is slow to renew.

So the scheduler's absence shows in three places. The Pod stays Pending. Its
events list is empty, and no `kube-scheduler` Pod is listed in `kube-system`.
The Lease falls behind. The events list is the one to watch first, because an
empty list means the scheduler has not looked at the Pod at all.

Fault 2a, the fix: put the manifest back.

```bash
docker exec "$CP" mv /root/kube-scheduler.yaml /etc/kubernetes/manifests/kube-scheduler.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/pending-demo --timeout=180s; echo "the Pod was Running $((SECONDS-FIX_AT)) seconds after the fix"
```

<!-- gate: output -->
```
pod/pending-demo condition met
the Pod was Running 1 seconds after the fix
```

The events now show the scheduler at work.

```bash
kubectl -n "$NS" describe pod pending-demo | sed -n '/^Events:/,$p' | head -n 4
```

<!-- gate: output -->
```
Events:
  Type    Reason     Age   From               Message
  ----    ------     ----  ----               -------
  Normal  Scheduled  0s    default-scheduler  Successfully assigned p19-05-drills/pending-demo to p19-05-drills-worker
```

The Pod was Running 1 second after the fix in this run. The four earlier runs
gave 19, 38, 26 and 20 seconds. Two delays can add up. The kubelet has to
notice the file again, and it rescans every 20 s by default. The new scheduler
then has to take the Lease. The old scheduler released it when it was stopped
cleanly, so the new one can take it at once. If the old holder had crashed
instead, the new one would have to see the Lease unrenewed for the full 15 s
lease duration first. The lab did not read the holder in the earlier runs, so
it did not measure which delay made them slow. Use the Pod's state, not a
stopwatch, to decide when the component is back.

The contrast comes next. Once the scheduler is back, a Pod that no node fits
gets a different signal. `stuck-demo.yaml` is the same Pod as `pending-demo`,
with the same baseline, plus one line under `spec` that no node can satisfy:

```yaml
spec:
  nodeSelector: {p19-05: none}   # no node has this label
```

```bash
kubectl apply -f stuck-demo.yaml
```

<!-- gate: output -->
```
pod/stuck-demo created
```

```bash
wait_until 60 sh -c 'kubectl -n "$NS" describe pod stuck-demo | grep -q FailedScheduling'
kubectl -n "$NS" describe pod stuck-demo | sed -n '/^Events:/,$p' | cut -c1-170
```

<!-- gate: output -->
```
Events:
  Type     Reason            Age   From               Message
  ----     ------            ----  ----               -------
  Warning  FailedScheduling  0s    default-scheduler  0/2 nodes are available: 1 node(s) didn't match Pod's node affinity/selector, 1 node(s) had untolerated taint(s). pr
```

Clean up the Pod, then compare the two states.

```bash
kubectl -n "$NS" delete pod stuck-demo --grace-period=1
```

<!-- gate: output -->
```
pod "stuck-demo" deleted from p19-05-drills namespace
```

With the scheduler away, a Pending Pod has no events at all. With the
scheduler back, a Pod that no node fits gets a `FailedScheduling` event that
says why.
If you see an empty events list, the scheduler is not running, so check the
Lease next. Pods that were already running are not touched by this fault. The
scheduler places new Pods. It does not stop the ones that exist.

### Fault 2b: the controller manager's manifest moved out

Fault 2b is deliberate too. As in fault 2a, first read the controller
manager's Lease twice while it runs:

```bash
wait_until 120 lease_moves kube-controller-manager; echo "the controller manager Lease is being renewed"
lease_line kube-controller-manager
sleep 6
lease_line kube-controller-manager
```

<!-- gate: output -->
```
the controller manager Lease is being renewed
# ...
now:        2026-12-11T23:14:09Z
renewTime:  2026-12-11T23:14:08.038433Z
# ...
now:        2026-12-11T23:14:15Z
renewTime:  2026-12-11T23:14:14.045484Z
```

Then move the controller manager's manifest out of the directory and wait
until its container is gone. Delete the `web` Pod, and create a new
Deployment.

```bash
docker exec "$CP" mv /etc/kubernetes/manifests/kube-controller-manager.yaml /root/kube-controller-manager.yaml
wait_until 120 sh -c '[ -z "$(docker exec "$CP" crictl ps --name kube-controller-manager -q)" ]'; echo "the controller manager container is gone"
```

<!-- gate: output -->
```
the controller manager container is gone
```

```bash
kubectl -n "$NS" delete pod -l app=web --grace-period=1 --wait=false
```

<!-- gate: output -->
```
pod "web-8d69c594d-z2h8z" deleted from p19-05-drills namespace
```

The `mkpod` call below writes the Deployment `cm-demo`. It is the `web`
Deployment from the set-up under another name and label, with the same
baseline in its Pod template.

```bash
mkpod Deployment cm-demo > cm-demo.yaml
kubectl apply -f cm-demo.yaml
```

<!-- gate: output -->
```
deployment.apps/cm-demo created
```

The Deployment and ReplicaSet controllers run inside the
kube-controller-manager. Its [reference page][kcm] lists `deployment-controller`
and `replicaset-controller` among the controllers that `--controllers` enables.
With the controller manager gone, the API server still accepts the new
Deployment, but nothing turns the Deployment into a ReplicaSet and then Pods.

```bash
kubectl -n "$NS" get deployments,replicasets
```

<!-- gate: output -->
```
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/cm-demo   0/1     0            0           25s
deployment.apps/web       1/1     1            1           3m10s

NAME                            DESIRED   CURRENT   READY   AGE
replicaset.apps/web-8d69c594d   1         1         1       3m10s
```

The `cm-demo` Deployment shows `0/1` with no ReplicaSet of its own. Only the
web ReplicaSet is listed. The web Deployment still says `1/1`, but its Pod was
deleted and nothing has replaced it. Check the Pods to confirm.

```bash
kubectl -n "$NS" get pods
```

<!-- gate: output -->
```
NAME           READY   STATUS    RESTARTS   AGE
pending-demo   1/1     Running   0          57s
```

The web Pod is not in the list. The `1/1` on the web Deployment is stale. It
is the last status the controller wrote, and no controller is updating it now.
The Lease shows the same thing as in fault 2a:

```bash
lease_line kube-controller-manager
```

<!-- gate: output -->
```
now:        2026-12-11T23:14:41Z
renewTime:  2026-12-11T23:14:14.045484Z
```

The `renewTime` is the one from the second reading before the fault, 27
seconds behind the clock. Unlike the scheduler's, it did not move once more as
the component stopped, because the controller manager does not release its
Lease on exit in 1.37 (the gate is Alpha and off). That is also why the
Deployment took 18 seconds to come back after the fix, where the scheduler's Pod
took 1: the new process had to see the Lease unrenewed for the lease duration
first. The lab did not read the holder, so this is the documented behavior, not
a measurement. The only Pod listed is `pending-demo` from fault 2a. It
was already running, and running Pods do not need the controller manager.

Fault 2b, the fix: put the manifest back, then wait for the Deployment.

```bash
docker exec "$CP" mv /root/kube-controller-manager.yaml /etc/kubernetes/manifests/kube-controller-manager.yaml
kubectl -n "$NS" rollout status deployment/cm-demo --timeout=180s; echo "the Deployment was available $((SECONDS-FIX_AT)) seconds after the fix"
```

<!-- gate: output -->
```
Waiting for deployment spec update to be observed...
Waiting for deployment spec update to be observed...
Waiting for deployment "cm-demo" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "cm-demo" rollout to finish: 0 of 1 updated replicas are available...
deployment "cm-demo" successfully rolled out
the Deployment was available 18 seconds after the fix
```

The web Deployment has its own rollout check, which passes too.

```bash
kubectl -n "$NS" rollout status deployment/web --timeout=180s
```

<!-- gate: output -->
```
deployment "web" successfully rolled out
```

```bash
kubectl -n "$NS" get deployments,replicasets
```

<!-- gate: output -->
```
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/cm-demo   1/1     1            1           43s
deployment.apps/web       1/1     1            1           3m28s

NAME                                 DESIRED   CURRENT   READY   AGE
replicaset.apps/cm-demo-7d64d669db   1         1         1       0s
replicaset.apps/web-8d69c594d        1         1         1       3m28s
```

The Deployment was available 18 seconds after the fix. The new ReplicaSet,
`cm-demo-7d64d669db`, appeared as soon as the controller manager was back.

### What each component's absence looks like

Both faults leave the API server up, so `kubectl` keeps working. That is why
the signs below matter more than any error message.

| Component | What stops | What keeps working | First evidence |
|---|---|---|---|
| kube-scheduler | Placing new Pods on nodes. A new Pod stays `Pending` with no events. | The API server, `kubectl apply` and `get`, and Pods already running. | A Pending Pod with `Events: <none>` and no `kube-scheduler` Pod in `kube-system` (step 10). Then the Lease: a `renewTime` that moved every 2 seconds and then stopped. |
| kube-controller-manager | Deployment and ReplicaSet reconciliation. A new Deployment gets no ReplicaSet, and a deleted Pod is not replaced. | The API server, the scheduler and Pods already running. | A Deployment at `0/1` with no ReplicaSet of its own, and a `web` Deployment still at `1/1` with no Pod (step 12). Then the Lease, which stopped moving and was 27 seconds behind the clock. |

Both components elect their leader through a Lease in `kube-system`, and the
lab read both Leases while the component ran and after its manifest was moved.
A Lease is evidence only as a change. One reading cannot show that a holder
has stopped, so read it twice, a few seconds apart, as the lab does.

The controller manager runs more than the two controllers shown here. Its
`--controllers` list in the [reference page][kcm] also holds
`node-lifecycle-controller` and `certificatesigningrequest-signing-controller`.
The lab did not test what stops with them, so they are not in the table.
Treat that as untested.

A worker kubelet that stops is a different fault, with its own signs on the
worker node. [Chapter 08.03][c0803-notready] covers it, and this chapter does
not repeat it.

Use the table as the first page of the runbook. The first evidence column is
the check to run, and the "what stops" column tells you which work is at risk
while the component is down.

### Fault 3: etcd out of space

etcd keeps every object the API server stores. For each key it keeps old
values until compaction removes them, so a key that changes often grows the
database even when the live data stays small. etcd also has a storage quota.
When the database passes the quota, etcd raises a NOSPACE alarm for the whole
cluster and refuses writes. Reads and deletes still work.

The threat is a writer that does not stop: a controller in a loop, a job that
patches one object on every run, or a client with a bug. Such a writer can
fill the quota faster than anyone reads the alerts. This fault is deliberate.
The lab fills the quota with its own updates, so each symptom shows in order.

etcd's default storage limit is 2 GiB, and its default maximum request size is
1.5 MiB ([etcd limits][etcd-limits]). The lab sets the quota to 32 MiB, so the
fault takes seconds. Do not copy that value into a real cluster.

The API server compacts the keyspace every 5 minutes by default
(`--etcd-compaction-interval`), so the lab's fill, which takes about 5 seconds,
outruns compaction on purpose. A real cluster usually reaches NOSPACE through
large live data, or through compaction that is not running. Compaction frees
space only logically. The database file keeps its size, so DB SIZE can stay
above IN USE until a defrag, which is why the table below shows both.
[11.08][c1108] section 5 explains compaction, defrag and the alarm.

The lab runs etcdctl through a helper named `ectl`, defined in
[the lab script][lab-script]. It runs `docker exec` into the kind
control-plane node container, then `crictl exec` into the etcd container,
where the image ships `etcdctl`. The endpoint and the three etcd client
certificate flags are required, because etcd accepts only clients with a
certificate. This is the function, with `ETCD` the ID of the etcd container:

```bash
ETCD=$(docker exec "$CP" crictl ps --name '^etcd$' -q | head -n 1)
ectl() { docker exec "$CP" crictl exec "$ETCD" etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key --command-timeout=60s "$@"; }
```

On a kubeadm node, the same command runs on the node with `crictl exec` as
root. Because the API server still answers during a `NOSPACE` outage, you can
also run it through `kubectl exec` into the etcd static Pod's mirror Pod.
The lab does that once, in the next section.

The database starts at 2.1 MB against a quota that etcdctl prints as 34 MB.
That is the lab's 33554432 bytes (32 MiB) in decimal units. The ConfigMap the
fault updates is created first:

```bash
ectl endpoint status -w table
kubectl -n "$NS" create configmap bloat --from-literal=blob=start
```

<!-- gate: output -->
```text
┌────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬───────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬────────┬──────────────────────────┬───────────────────┐
│        ENDPOINT        │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │ ERRORS │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼───────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼────────┼──────────────────────────┼───────────────────┤
│ https://127.0.0.1:2379 │ 23da9c3f2594532a │   3.7.0 │           3.7.0 │  2.1 MB │ 2.1 MB │                    0% │ 34 MB │      true │      false │         2 │       1009 │               1009 │        │                          │             false │
└────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴───────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴────────┴──────────────────────────┴───────────────────┘
```

<!-- gate: output -->
```text
configmap/bloat created
```

The lab's `bloat` function patches that ConfigMap with a new random value on
each call: 650,000 random bytes, base64-encoded. Each update keeps the old
value as history, so the database grows while the live data stays one value.
The lab calls it up to 120 times, until the API server returns an error:

```bash
bloat   # in a loop of up to 120 updates, until the API server returns an error
```

<!-- gate: output -->
```text
update 33 failed: Error from server: etcdserver: mvcc: database space exceeded
32 updates succeeded in 5 seconds
```

The error text comes from etcd, so it points at etcd and not at the workload.
The first 32 updates took 5 seconds, and the 33rd failed.

**What NOSPACE looks like.** The alarm list names the alarm and the member
that raised it:

```bash
ectl alarm list
```

<!-- gate: output -->
```text
memberID:2583549131277751082 alarm:NOSPACE
```

The same question through the API server needs no shell on the node, only the
etcd Pod's mirror Pod. `etcd-$CP` is the mirror Pod's name, and this is the
full command with the flags etcd needs:

```bash
kubectl -n kube-system exec "etcd-$CP" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key alarm list
```

<!-- gate: output -->
```text
memberID:2583549131277751082 alarm:NOSPACE
```

The status table now carries the alarm in its ERRORS column. The wide row is
the one to read:

```bash
ectl endpoint status -w table
```

<!-- gate: output -->
```text
┌────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬───────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬─────────────────────────────────────────────┬──────────────────────────┬───────────────────┐
│        ENDPOINT        │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │                   ERRORS                    │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼───────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼─────────────────────────────────────────────┼──────────────────────────┼───────────────────┤
│ https://127.0.0.1:2379 │ 23da9c3f2594532a │   3.7.0 │           3.7.0 │   34 MB │  30 MB │                   13% │ 34 MB │      true │      false │         2 │       1055 │               1055 │ memberID:2583549131277751082  alarm:NOSPACE │                          │             false │
└────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴───────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴─────────────────────────────────────────────┴──────────────────────────┴───────────────────┘
```

Reads still work, and a create does not:

```bash
kubectl -n "$NS" get configmap bloat -o name
kubectl -n "$NS" create configmap another --from-literal=k=v
```

<!-- gate: output -->
```text
configmap/bloat
```

<!-- gate: output -->
```text
error: failed to create configmap: etcdserver: mvcc: database space exceeded
```

The API server's readiness check still passes, and its etcd checks say ok:

```bash
kubectl get --raw '/readyz?verbose' | grep -i etcd
```

<!-- gate: output -->
```text
[+]etcd ok
[+]etcd-readiness ok
```

etcd's own health endpoint reports the alarm:

```bash
docker exec "$CP" curl -s http://127.0.0.1:2381/health; echo
```

<!-- gate: output -->
```text
{"health":"false","reason":"ALARM NOSPACE"}
```

The readiness check reports the API server's view of etcd. The health endpoint
reports etcd itself. A dashboard that watches only `/readyz` would miss this
fault. The [health checks page][health] says `?verbose` is for people and that
machines should rely on the HTTP status code.

Deleting the object does not clear the alarm. The lab deletes the ConfigMap and
tries the create again:

```bash
kubectl -n "$NS" delete configmap bloat
kubectl -n "$NS" create configmap another --from-literal=k=v
```

<!-- gate: output -->
```text
configmap "bloat" deleted from p19-05-drills namespace
```

<!-- gate: output -->
```text
error: failed to create configmap: etcdserver: mvcc: database space exceeded
```

**Compact, defrag, then disarm.** The etcd maintenance guide says that a
member over its quota puts the cluster in a mode that accepts only reads and
deletes. Its example recovers in this order: compact, defragment, then
`etcdctl alarm disarm` ([etcd maintenance][etcd-maint]). The compaction takes
the current revision from the JSON endpoint status:

```bash
REV=$(ectl endpoint status -w json | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2); echo "current revision: $REV"
ectl compact "$REV"
```

<!-- gate: output -->
```text
current revision: 964
```

<!-- gate: output -->
```text
compacted revision 964
```

```bash
ectl defrag
```

<!-- gate: output -->
```text
Finished defragmenting etcd member[https://127.0.0.1:2379]. took 12.800486ms
```

Defrag took 12.800486 ms. The database is now 660 kB, with 651 kB in use, and
the alarm is still set:

```bash
ectl endpoint status -w table
ectl alarm list
kubectl -n "$NS" create configmap another --from-literal=k=v
```

<!-- gate: output -->
```text
┌────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬───────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬─────────────────────────────────────────────┬──────────────────────────┬───────────────────┐
│        ENDPOINT        │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │                   ERRORS                    │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼───────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼─────────────────────────────────────────────┼──────────────────────────┼───────────────────┤
│ https://127.0.0.1:2379 │ 23da9c3f2594532a │   3.7.0 │           3.7.0 │  660 kB │ 651 kB │                    2% │ 34 MB │      true │      false │         2 │       1061 │               1061 │ memberID:2583549131277751082  alarm:NOSPACE │                          │             false │
└────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴───────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴─────────────────────────────────────────────┴──────────────────────────┴───────────────────┘
```

<!-- gate: output -->
```text
memberID:2583549131277751082 alarm:NOSPACE
```

<!-- gate: output -->
```text
error: failed to create configmap: etcdserver: mvcc: database space exceeded
```

Compaction and defrag free the space, and etcd keeps refusing writes until the
alarm is disarmed, which is easy to miss. The disarm prints the alarm it
cleared. The `alarm list` that follows prints nothing, so no alarm is set:

```bash
ectl alarm disarm
```

<!-- gate: output -->
```text
memberID:2583549131277751082 alarm:NOSPACE
```

```bash
ectl alarm list
```

The write then succeeds, and the lab records the time since the disarm and
the API server restart count, so a restart cannot be mistaken for the fix:

```bash
kubectl -n "$NS" create configmap another --from-literal=k=v; echo "a write succeeded $((SECONDS-FIX_AT)) seconds after the disarm"
kubectl -n "$NS" delete configmap another
echo "API server restarts: $RESTARTS_BEFORE before the fault, $(restarts) after the disarm"
```

<!-- gate: output -->
```text
configmap/another created
a write succeeded 1 seconds after the disarm
```

<!-- gate: output -->
```text
configmap "another" deleted from p19-05-drills namespace
```

<!-- gate: output -->
```text
API server restarts: 0 before the fault, 0 after the disarm
```

The write succeeded 1 second after the disarm, and the restart count did not
change. No API server restart was needed. The alarm lived in etcd, and the
disarm cleared it.

For a real cluster, set the quota on purpose and watch the database size, not
only the object count. A count quota such as `count/configmaps` in a
ResourceQuota ([resource quotas][quotas]) limits how many ConfigMaps a
namespace holds. It counts objects, not updates, so it does not bound the
growth this fault caused. The lab did not test a count quota, so treat that as
reasoning, not a result.

[11.08][c1108] narrates this recovery for a cluster with several members and
does not run it. This fault ran it on one member. A defrag on a live member
blocks that member from reading and writing while it rebuilds, as the etcd
maintenance page warns, and 11.08 owns the order for a real cluster.

### Fault 4: a client certificate that expires

A client certificate is a credential, and the API server checks it on every
request, including its validity window and key usage. Kubernetes 1.37 does
not support certificate revocation, so a certificate stays valid until it
expires ([authentication][authn]). Lifetime is therefore the control you have
over a leaked key.

This fault is deliberate. First, for contrast, the kubeadm certificates. The
grep keeps only the lines that matter:

```bash
docker exec "$CP" kubeadm certs check-expiration 2>&1 | grep -E '^(CERTIFICATE +EXPIRES|admin.conf|apiserver )' | cut -c1-72
```

<!-- gate: output -->
```text
CERTIFICATE                EXPIRES                  RESIDUAL TIME   CERT
admin.conf                 Dec 11, 2027 23:11 UTC   364d            ca
apiserver                  Dec 11, 2027 23:11 UTC   364d            ca
```

kubeadm client certificates expire after one year ([kubeadm certificate
management][kubeadm-certs]). Alice's certificate has a lifetime set by its
CSR, which the lab asked for as ten minutes. Its end date:

```bash
openssl x509 -in alice.crt -noout -enddate
```

<!-- gate: output -->
```text
notAfter=Dec 11 23:21:32 2026 GMT
```

The lab polls `kubectl --kubeconfig alice.kubeconfig get pods` every two
seconds until it fails. The certificate was 213 seconds old when the wait
began, so the wait was about 386 seconds. The script prints:

<!-- gate: output -->
```text
waiting for the certificate to expire; it was issued 213 seconds ago
the first refusal came 599 seconds after the certificate was issued
```

Both alice commands now fail. So does the identity check, which asks the server
which identity the credential maps to:

```bash
kubectl --kubeconfig alice.kubeconfig get pods
kubectl --kubeconfig alice.kubeconfig auth whoami
```

<!-- gate: output -->
```text
error: You must be logged in to the server (Unauthorized)
```

<!-- gate: output -->
```text
error: You must be logged in to the server (Unauthorized)
```

The admin credential still works. The lab reads from the same namespace to
show that the cluster is fine and only alice's credential is out of date:

```bash
kubectl -n "$NS" get pods -o name | head -n 1
```

<!-- gate: output -->
```text
pod/cm-demo-7d64d669db-b5756
```

**The fix: a new CSR for the same key.** The fix does not reuse the old
certificate. The lab keeps alice's private key, creates a new
CertificateSigningRequest for that key, approves it, and builds a new
kubeconfig from the result:

```bash
csr_for p19-05-alice-2
issue p19-05-alice-2
```

<!-- gate: output -->
```text
certificatesigningrequest.certificates.k8s.io/p19-05-alice-2 created
```

<!-- gate: output -->
```text
certificatesigningrequest.certificates.k8s.io/p19-05-alice-2 approved
```

`csr_for` submits the request. `issue` approves it with
`kubectl certificate approve` and writes the signed certificate to
`alice.crt`. The lab approves its own request. On a real cluster the approval
is the decision to trust the request, and the lifetime is part of what the
approver reads, with the subject and the usages.

The CSR list shows each request's lifetime in REQUESTEDDURATION. The node and
bootstrap rows are skipped:

```bash
kubectl get csr
```

<!-- gate: output -->
```text
NAME             AGE   SIGNERNAME                                    REQUESTOR                                 REQUESTEDDURATION   CONDITION
# ...
p19-05-alice     10m   kubernetes.io/kube-apiserver-client           kubernetes-admin                          10m                 Approved,Issued
p19-05-alice-2   1s    kubernetes.io/kube-apiserver-client           kubernetes-admin                          10m                 Approved,Issued
```

```bash
kubectl --kubeconfig alice.kubeconfig get pods -o name; echo "alice was back $((SECONDS-FIX_AT)) seconds after the request"
```

<!-- gate: output -->
```text
pod/cm-demo-7d64d669db-b5756
pod/pending-demo
pod/web-8d69c594d-76fbl
alice was back 1 seconds after the request
```

**A valid certificate is not permission.** The new certificate works for the
Pods alice may read. Ask for something her Role does not grant, and the answer
is a different error:

```bash
kubectl --kubeconfig alice.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig alice.kubeconfig get secrets
```

<!-- gate: output -->
```text
p19-05-alice
# ...
Error from server (Forbidden): secrets is forbidden: User "p19-05-alice" cannot list resource "secrets" in API group "" in the namespace "p19-05-drills"
```

Read the two errors together. `Unauthorized` is HTTP 401: the API server could
not authenticate the request, because the certificate expired, or was signed
by a CA it does not trust, or is not a certificate at all. `Forbidden` is HTTP
403: the server knew who alice was, and RBAC did not allow the request. The
[access control page][controlling-access] states both: a request that cannot
be authenticated is rejected with 401, and a request that every authorization
module denies gets 403. The fix differs. For 401, issue a new credential. For
403, change the Role or RoleBinding, and do not touch the certificate. The lab
produced the 401 by expiry only. It did not try an unknown CA.

**What the lifetime buys, and what it costs.** A leaked certificate works
until its end date, and 1.37 has no way to revoke it. The signer enforces the
lifetime. kube-controller-manager's `--cluster-signing-duration` defaults to
`8760h`, one year ([kube-controller-manager][kcm]). A CSR can ask for less
with `spec.expirationSeconds`, and the built-in signers use the smaller of the
two values ([CSR reference][csr]). In the lab, on a cluster with the default
signing duration, a request for 600 seconds got ten minutes. The field has a
minimum of 600 seconds, so ten minutes is the shortest certificate a CSR can
request.

The cost is renewal: a new CSR, an approval and a new kubeconfig. The lab did
that in about a second. A team with many clients needs an automated path, and
the approval must remain a decision by a person or a policy. The 401
message gives no hint of the cause, so check the certificate's end date with
`openssl x509 -noout -enddate` before you check the server.

### Footprint and cleanup

The drill runs two kind nodes, one control plane and one worker. The lab reads
their memory with Docker once the faults are over. This run was on a 16 GiB
runner, and Docker shows the limit as 15.61GiB. The two nodes used 643.6 MiB
and 142.5 MiB, about 0.8 GiB together. That fits inside the 2 GiB of free
memory the [Part README][part19] names for the smaller labs. The reading is
one sample taken at the end, not a peak.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$WK"
```

<!-- gate: output -->
```
NAME                          MEM USAGE / LIMIT     CPU %
p19-05-drills-control-plane   643.6MiB / 15.61GiB   6.55%
p19-05-drills-worker          142.5MiB / 15.61GiB   1.81%
```

Memory pressure read zero when the drill finished. The kernel's pressure file
shows `avg10=0.00` on both its `some` line and its `full` line.

```bash
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=143
full avg10=0.00 avg60=0.00 avg300=0.00 total=138
```

The lab then prints its own summary. These lines come from the script's checks
and its clock, not from a command above: the API answered, every
control-plane manifest was back, and no check failed.

<!-- gate: output -->
```
check: the API answers: ok
check: every control-plane manifest is back: ok
checks failed: 0
the lab ran for 10 minutes
```

Cleanup is one command. Deleting the kind cluster removes both nodes, and the
script runs it on exit even when a check fails, so a broken drill does not stay
up.

```bash
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```
Deleting cluster "p19-05-drills" ...
Deleted nodes: ["p19-05-drills-control-plane" "p19-05-drills-worker"]
```

## Runbook: symptom, first command, likely component

When the control plane misbehaves, start from what you see. Run the first
command, then go to the component it points at. Commands marked "on the node"
run on the control-plane node, where the static Pod manifests and the
certificates are. The others run with `kubectl`. The last column names the
lab steps that drilled the row.

| Symptom | First command | Likely component | Fix | Lab steps |
|---|---|---|---|---|
| `kubectl` refuses or times out | On the node: `curl -sk https://127.0.0.1:6443/livez` and `crictl ps -a --name kube-apiserver` | The API server: its static Pod manifest, its flags, its certificates, and etcd behind it | Read `crictl logs` for the exited container, then fix what it names in the manifest. A bad serving certificate or a failed etcd behind the API server was not drilled | 7 to 9 |
| Pending with no events | `kubectl -n kube-system get pods -l component=kube-scheduler`, then the Lease twice, a few seconds apart: `kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.renewTime}'`, and `{.spec.holderIdentity}` (empty means a clean stop). Also `kubectl -n NS get pod POD -o jsonpath='{.spec.schedulerName}'`: a name other than `default-scheduler` that no scheduler serves leaves a Pod Pending with no events and no control-plane fault | The scheduler | Put the scheduler manifest back in the manifests directory | 10 and 11 |
| A Deployment with no ReplicaSet, or a frozen status | The same two reads for `kube-controller-manager`, and on the node `crictl ps` | The controller manager | Put the controller manager manifest back in the manifests directory | 12 and 13 |
| Writes fail with `mvcc: database space exceeded`, reads work | `kubectl -n kube-system exec etcd-NODE -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key alarm list`, with NODE the control-plane node's name | etcd: the NOSPACE alarm on the space quota | Compact, defrag, then `alarm disarm`, each with the same etcdctl flags | 14 to 16 |
| One identity gets `Unauthorized` (401), the others work | `openssl x509 -in <client certificate> -noout -enddate` | That identity's client certificate, not the control plane | Send a new CSR for the same key, approve it, and write a new kubeconfig | 17 and 18 |
| One identity gets `Forbidden` (403), the others work | `kubectl --kubeconfig <its kubeconfig> auth whoami`, to confirm the identity is accepted | Authorization: the identity's Role or RoleBinding, not the control plane | Change the Role or the RoleBinding. Do not touch the certificate | 18 |
| A node is `NotReady` | See the linked runbook | The kubelet or the node itself | Follow the [08.03 NotReady runbook][c0803-notready] | Not drilled here |

When more than one row fires, recover in this order. It is the order of
dependence that this chapter's drills follow, and it is not an upstream rule.
Check each layer before you move to the next one.

1. The kubelet and the runtime on the control-plane node. They run the static
   Pods, so nothing below starts without them. The lab did not stop this
   kubelet.
2. etcd. It holds the state. Nothing above it can write until etcd accepts
   writes again.
3. The API server. The scheduler, the controller manager and the kubelets all
   read and write through it.
4. The controller manager and the scheduler. Both are clients of the API
   server, and both need their Leases.
5. The worker kubelets. Each one reports its node through the API server.
   [08.03][c0803-notready] covers a node that is NotReady.

**Reading the API server row.** When `kubectl` fails, the node is the place
left to look. Check the process with `crictl ps -a`, which also lists
containers that have exited. `crictl logs` shows what an exited container
printed before it stopped. Then check the health endpoint. Machines should read
the HTTP status code. Add `?verbose` when a person is reading, and
`?exclude=etcd` to leave the etcd check out. `/healthz` is deprecated since
v1.16, so use `/livez` and `/readyz` ([health checks][health]).

**Reading the scheduler and controller manager rows.** A Lease names its
holder and records the last renewal. Read `renewTime` twice, a few seconds
apart, because one reading cannot show that a holder stopped. A `renewTime`
that keeps moving means the holder is alive. One that stopped moving means the
holder has stopped renewing, and once the lease duration passes with no
renewal, another instance can take the Lease, unless the holder released it
on a clean stop, as the scheduler does (`holderIdentity` is then empty) and
the controller manager does not in 1.37. Both components default to a 15
s lease duration. The lab read both Leases moving, and then not moving after
the manifest was moved, in steps 10 and 12. The Lease is the evidence, and the
component's log is the explanation.

**Pending with no events and `schedulerName`.** A Pod whose `spec.schedulerName`
names a scheduler that does not exist stays Pending with an empty event list,
because no scheduler ever looks at it. That is a common cause and needs no
control-plane fault. The lab did not rule it out, since its Pod used the
default scheduler.

**Reading the etcd row.** The `alarm list` command prints the alarm and the
member that raised it. The API server must answer for the `kubectl exec` form,
which it does in a NOSPACE outage. If it does not, run the same `etcdctl`
command from the node with `crictl exec`, as the lab's `ectl` does. The drill
sets a 32 MiB quota. The default etcd storage limit is 2 GiB, and the default
largest request is 1.5 MiB ([etcd limits][etcd-limits]).

**Reading the client certificate rows.** `Unauthorized` is HTTP 401: the
server could not authenticate the request. `Forbidden` is HTTP 403: it
authenticated the identity and then denied the request, as the [access control
page][controlling-access] says. `openssl x509 -noout -enddate` prints the
`notAfter` of the certificate, and that date answers the 401 row. To see which
identity a request used, run `kubectl auth whoami` with the same kubeconfig,
as long as the certificate is still valid. kubeadm client certificates last
one year, and `kubeadm certs check-expiration` lists them ([kubeadm
certificates][kubeadm-certs]). A CSR can ask for a shorter life with
`spec.expirationSeconds`, and the minimum valid value is 600, which is ten
minutes ([CSR reference][csr]). Kubernetes 1.37 does not support revocation,
so the fix is a new certificate ([authentication][authn]).

## How it works under the hood

**Static Pods and mirror Pods.** The kubelet reads a directory of manifests,
named by its `staticPodPath` setting. It creates a static Pod for each YAML or
JSON file it finds there and deletes the Pod when the file goes away. It
rescans the directory every `fileCheckFrequency`, which is 20s by default
([kubelet config reference][kubelet-config]). The kubelet keeps the static Pod
running on its node and restarts it if the container exits. The API server does
not run it. It holds a mirror Pod that the kubelet creates for each static Pod
([static Pods][static-pod]). That is why most fixes in the runbook are a file
on the node, not an API call. On the lab's kind nodes the directory is
`/etc/kubernetes/manifests`, as step 2 printed.

**Why `/readyz` passes while writes fail.** A NOSPACE alarm puts etcd in a
mode that accepts only reads and deletes ([etcd maintenance][etcd-maint]). In
the lab, `/readyz?verbose` kept showing `[+]etcd ok` and
`[+]etcd-readiness ok`, a create failed with `mvcc: database space exceeded`,
and etcd's own `/health` on port 2381 said `ALARM NOSPACE`. The lab did not read
the code behind the two checks, so it cannot say what they request, and it
does not guess. What the lab shows is the result: a green `/readyz` does not
mean writes work, and the alarm list is the thing to read.

**Leader election with Leases.** The scheduler and the controller manager can
each run as several replicas, but only one is active at a time. The active one
holds a Lease in `kube-system` and renews it, and `renewTime` is the last time
it did, which is why the runbook compares it with now. The scheduler's defaults
are a 15 s lease duration, a 10 s renew deadline and a 2 s retry period
([kube-scheduler reference][scheduler]). The controller manager's lease
duration defaults to 15 s ([kube-controller-manager reference][kcm]). Unless the
old holder released the Lease, a standby takes over only after the lease has
gone unrenewed for the lease duration. The scheduler releases its Lease on a
clean stop, and the controller manager does not in 1.37. The
[Leases page][leases] describes both uses of Leases.

**Defrag in this drill.** After compact, defrag and disarm, the first write
worked with no API server restart, and the defrag itself took 12.800486 ms. That
speed comes from a small database on an idle single-member cluster. It
says nothing about a live one. The etcd maintenance page warns that
defragmenting a live member blocks it from reading and writing data while it
rebuilds, and that the request applies to one member only. The order and timing
for a production control plane are in [11.08][c1108].

## Production notes

> **In production:** on a managed control plane (EKS, GKE, AKS) you do not
> normally have a shell on the control-plane nodes, so the manifests and etcd
> are not yours to edit, and faults 1 to 3 would be the provider's to repair.
> This chapter used no cloud and read no provider documentation, so check
> yours. What you keep is fault 4, the certificates you issue to your own
> clients, and the Leases you can read through the API.

> **In production:** a highly available control plane keeps answering when
> one of its members fails. [11.08][c1108] section 8 narrates losing one of
> three control-plane nodes with quorum holding. The drills in this chapter
> break one component on a single control plane, so they cover a different
> failure.

> **In production:** kubeadm issues control-plane client certificates with
> one-year validity by default. `kubeadm upgrade` renews them, as
> [08.01][c0801] explains, so a cluster left un-upgraded past that date has
> expired certificates. Read the dates with `kubeadm certs check-expiration`,
> and see the [kubeadm certificates][kubeadm-certs] page. In the lab's run the
> API server certificate showed an expiry of Dec 11, 2027, with 364d of
> residual time.

> **In production:** alert on certificate expiry and on etcd's database size.
> [11.08][c1108] section 2 names the database size as the number to alert on.
> The lab read both values by hand and set no alert.

> **In production:** when the API server is down, `kubectl debug node` cannot
> help, because it creates a Pod through the API server. Use it only while the
> API still answers, as in the scheduler and controller manager faults. Chapter
> [19.03](03-pod-start-path-and-node-debugging.md) covers `kubectl debug node`
> and the node toolkit. The lab used `docker exec` because a
> kind node is a container.

## Cited, not run

The lab ran one control plane and one worker, with a single etcd member and a
32 MiB quota. The items below were cited from the upstream docs or from other
chapters. None of them was run here, and no scripted step was dropped: all 19
steps ran in the final run.

- **Structured JSON from `/statusz` and `/flagz`.** The [z-pages][zpages] page
  documents a JSON form that needs an `Accept` header such as
  `application/json;v=v1beta1;g=config.k8s.io;as=Statusz`. The lab read the
  plain text form only.
- **Control-plane tracing.** Out of scope for this chapter.
- **A stopped worker kubelet.** Not repeated. [08.03][c0803-notready] has the
  NotReady runbook.
- **A multi-member etcd NOSPACE, and the defrag order across members.**
  [11.08][c1108] narrates it, and its section 5 owns the order across
  members. The etcd [maintenance page][etcd-maint] is the source.
- **Expiry of the API server's own serving certificate or etcd's, and
  `kubeadm certs renew`.** The lab ran only `kubeadm certs check-expiration`,
  which showed 364d. The [kubeadm certificates][kubeadm-certs] page documents
  renewal.
- **Scheduler or controller manager failover across several control planes,
  and coordinated leader election.** The [Leases page][leases] describes the
  mechanism, and [11.08][c1108] section 6 covers the Lease.
- **What else stops while the controller manager is down.** The lab showed the
  Deployment and ReplicaSet effect only. Node lifecycle and CSR signing run in
  the same process, per the `--controllers` list in the
  [reference page][kcm], and were not tested.
- **A full filesystem, as opposed to the etcd quota.** The etcd
  [limits page][etcd-limits] is the source for the default storage limit.
- **`kubectl debug node` as production node access.** `kubectl debug node`
  needs a working API server. Chapter
  [19.03](03-pod-start-path-and-node-debugging.md) covers
  it and the node toolkit.
- **Managed control planes (EKS, GKE, AKS).** Cited only. The lab used no
  cloud.
- **The kubelet's default for the node log query.** The system logs page and
  the kubelet configuration reference word it differently. The lab sets
  `enableSystemLogQuery` itself and reads both options back from `/configz`,
  where both were `true`. It did not test the default.

## Quick Reference

Secure forms only. Run the node commands on the node, over SSH or a console.
`kubectl debug node` works only while the API server answers, so it is no help
in fault 1. The lab wraps the commands in `docker exec "$CP"` because kind runs
each control-plane node as a container. The lab needs a Docker engine on the
machine you run it from, not a remote Docker context, because its kind config
bind-mounts a host path. On a kubeadm
node, run the same commands in a root shell on the node, without the `docker
exec` wrapper, and give `crictl` its socket with `--runtime-endpoint
unix:///run/containerd/containerd.sock` unless `/etc/crictl.yaml` sets it. The
unwrapped log command is the last line below.

### Node-side commands

```bash
docker exec "$CP" crictl ps -a --name kube-apiserver
docker exec "$CP" crictl logs "$(docker exec "$CP" crictl ps -a --name kube-apiserver -q | head -1)" 2>&1 | head -n 2
docker exec "$CP" journalctl -u kubelet --no-pager --since '-3min' | grep -i 'kube-apiserver' | grep -o 'StartContainer.*CrashLoopBackOff: [^,]*' | tail -n 1 | tr -d '\\' | cut -c1-200
# on a kubeadm node, as root, without the docker exec wrapper:
crictl logs $(crictl ps -a --name kube-apiserver -q | head -1) 2>&1 | head -n 2
```

### Health and Leases

The API server's readiness, with its checks listed, and the two component
Leases. Read a Lease twice, a few seconds apart. A Lease whose `renewTime`
does not move, and falls behind `now`, means its holder has stopped renewing.

```bash
kubectl get --raw '/readyz?verbose' | tail -n 4
kubectl -n kube-system get lease kube-scheduler kube-controller-manager
date -u +'now:        %FT%TZ'; kubectl -n kube-system get lease kube-scheduler -o jsonpath='renewTime:  {.spec.renewTime}{"\n"}'
sleep 6
date -u +'now:        %FT%TZ'; kubectl -n kube-system get lease kube-scheduler -o jsonpath='renewTime:  {.spec.renewTime}{"\n"}'
```

The scheduler's defaults are a 15 s lease duration, a 10 s renew deadline and
a 2 s retry period ([kube-scheduler reference][sched-ref]).

### etcd recovery order

Check the alarm, reclaim the space, clear the alarm, then check a write. The
`ectl` below runs `etcdctl` in the etcd container through the API server, with
the endpoint and the three etcd certificate flags that etcd requires. The
lab ran the `alarm list` form of it, in step 15. The lab's own `ectl` goes
through `crictl exec` on the node instead, which also works when the API does
not answer. NODE is the control-plane node's name. For `defrag` on a large
database, add `--command-timeout=60s`, as the lab does.

```bash
ectl() { kubectl -n kube-system exec "etcd-$NODE" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key "$@"; }
ectl alarm list
ectl endpoint status -w table
REV=$(ectl endpoint status -w json | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2); echo "current revision: $REV"
ectl compact "$REV"
ectl defrag
ectl endpoint status -w table
ectl alarm list
ectl alarm disarm
ectl alarm list
```

Then make one write and confirm it lands. The [etcd maintenance][etcd-maint]
page documents the same order.

### A CSR with expirationSeconds

The lab's `csr_for` helper builds this request, as a
`CertificateSigningRequest` object in `certificates.k8s.io/v1` (the
[lab script][lab-script] has the full manifest). It sets four fields under
`spec`:

- `request`: the base64 of your PEM CSR, with the newlines removed.
- `signerName`: `kubernetes.io/kube-apiserver-client`.
- `expirationSeconds`: `600`, which is the minimum, so the certificate lives
  ten minutes.
- `usages`: `client auth`.

Approve it only after you have read the subject and the usages.

### Checklist

- [ ] Move a static Pod manifest out of the kubelet's directory only into a
  place the kubelet does not scan, and write down where it went.
- [ ] After an edit, `crictl ps -a` shows the component running, not Exited.
- [ ] Read the first error line in `crictl logs` before you change anything
  else.
- [ ] `/readyz` passing does not prove writes work. Check `etcdctl alarm list`.
- [ ] The scheduler and controller manager Leases have a `renewTime` that
  moves between two readings.
- [ ] Client certificates are short-lived, and each CSR's subject and usages
  were read before approval.
- [ ] A 401 means authentication failed, so look at the credential. A 403
  means RBAC denied an identity that was accepted, so look at its Role.
- [ ] Every `nodes/proxy` grant has a reason on record. A `get` on it is
  still powerful.
- [ ] Only root on the control-plane node can write the static Pod directory.
- [ ] Expiry dates from `kubeadm certs check-expiration` feed an alert.

## Test your understanding

> Try each question before you open its answer. The attempt is the exercise;
> the answer is the check.

1. **After the typo, which two node commands name the problem, and what does
   kubectl say?**
    <details><summary>Show answer</summary>

    `crictl ps -a --name kube-apiserver` shows the kube-apiserver container in
    the state `Exited`. `crictl logs` names the problem: `Error: unknown flag:
    --allow-priviliged`. The kubelet journal shows `CrashLoopBackOff`, but it
    does not name the flag. In the lab run, kubectl printed `context deadline
    exceeded - error from a previous attempt: EOF`. The tail of that message
    varies between runs, so match on the first part.

    </details>

2. **A Pod is `Pending` with `Events: <none>`. Another is `Pending` with a
   `FailedScheduling` event. What does each one tell you?**
    <details><summary>Show answer</summary>

    With `Events: <none>` nothing has tried to place the Pod, so there is no
    event to show. In the lab the scheduler's mirror Pod had gone (`No
    resources found in kube-system namespace.`). Its Lease `renewTime` moved
    with the clock between two readings 6 seconds apart before the fault, and it
    was about 20 seconds behind the clock after it. The control plane is the
    place to look.

    `FailedScheduling` means the scheduler ran and no node fit. The message
    gives the reason. The lab's read: `0/2 nodes are available: 1 node(s)
    didn't match Pod's node affinity/selector, 1 node(s) had untolerated
    taint(s).` The fix is in the Pod spec or the nodes, not the control plane.

    </details>

3. **Why does a NOSPACE etcd still pass `/readyz`, what is the recovery order,
   and why is disarm last?**
    <details><summary>Show answer</summary>

    During the alarm the lab's `/readyz?verbose` still showed `[+]etcd ok` and
    `[+]etcd-readiness ok`, while a create failed with `database space
    exceeded`. etcd's own `/health` said `{"health":"false","reason":"ALARM
    NOSPACE"}`. So a passing `/readyz` does not show that writes work. Check
    the alarm list and make a write.

    The order is compact to the current revision, defragment, check the size,
    then `alarm disarm`, then a write. The etcd maintenance page uses that
    order. In the lab the alarm stayed armed after the compact and the defrag,
    and creates kept failing until the disarm, so the disarm is the step that
    turns writes back on. The page does not say what happens if you disarm
    before you free space, and the lab did not try it.

    </details>

4. **Security: why does a ten-minute client certificate limit a leak, and why
   can the project not simply revoke it in 1.37?**
    <details><summary>Show answer</summary>

    The CSR minimum for `expirationSeconds` is 600, so a leaked key and
    certificate work for at most ten minutes after issue. The lab's certificate
    ran from `notBefore=Dec 11 23:06:32 2026 GMT` to `notAfter=Dec 11 23:21:32
    2026 GMT`. Lifetime is the cutoff you control.

    Kubernetes 1.37 does not support certificate revocation. An issued
    certificate stays valid until it expires, so the only fast cutoff is a
    short lifetime. Deleting the RoleBinding would remove the identity's
    permissions, but the certificate would still authenticate until it expires.
    The lab did not test that, which follows from authentication and
    authorization being separate steps.

    </details>

5. **Why does `nodes/proxy` get need care, and why is NodeLogQuery no help
   when the API is down?**
    <details><summary>Show answer</summary>

    A `get` on `nodes/proxy` also authorizes the kubelet's powerful APIs, and
    the system-logs page says that includes command execution in any container
    on the node. Grant it only with a reason on record.

    NodeLogQuery is reached through the API server, on the path
    `/api/v1/nodes/NODE/proxy/logs/`. When the API is down, the request has no
    route. In the lab it failed with `Unable to connect to the server: EOF`. It
    also needs `enableSystemLogQuery: true` in the kubelet config, which the
    kubelet configuration reference gives as `false` by default (the lab did
    not test the default). The lab's `/configz` showed it `true`.

    </details>

6. **Security: who can take over the control plane by writing one file, and
   why does Pod Security not stop it?**
    <details><summary>Show answer</summary>

    Anyone who can write into the kubelet's `staticPodPath` on a control-plane
    node. In practice that means root on that node. The kubelet rescans the
    directory every 20 seconds by default, and it starts what it finds there
    without an API request. The API server holds only a mirror Pod.

    The API server does not observe a static Pod, and the kubelet runs the file
    whether or not an admission check sees the mirror Pod afterwards. The lab
    did not test what Pod Security does with a mirror Pod. Protect the directory
    and the node. [05.02][c0502] covers the Pod Security levels for Pods
    created through the API.

    </details>

7. **Alice's old certificate gets `Unauthorized`. Her new one gets
   `Forbidden` on Secrets. What does each error tell you?**
    <details><summary>Show answer</summary>

    `Unauthorized` is HTTP 401: the API server could not authenticate the
    request. In the lab the cause was the expired certificate, and a new
    certificate fixed it. `Forbidden` is HTTP 403: the server knew who alice
    was, as `kubectl auth whoami` printed, and RBAC did not allow `list` on
    `secrets`. Her Role grants only `get` and `list` on Pods, so the fix for a
    403 is a Role or RoleBinding, and a new certificate would change nothing.
    The [access control page][controlling-access] states the two status codes.

    </details>

## Further reading

- [kubeadm certificates][kubeadm-certs]: expiry, `check-expiration` and
  renewal for kubeadm's certificates.
- [Certificate signing requests][csr]: `expirationSeconds` and its ten-minute
  minimum.
- [Authentication][authn]: client certificates, and why 1.37 has no
  revocation.
- [Controlling access][controlling-access]: which stage returns 401 and which
  returns 403.
- [System logs][syslogs]: NodeLogQuery, and the `nodes/proxy` warning.
- [Static Pods][static]: staticPodPath and mirror Pods.
- [Health checks][health]: `livez`, `readyz` and the `verbose` flag.
- [Leases][leases]: node heartbeats and leader election.
- [z-pages][zpages]: `/statusz` and `/flagz`.
- [etcd maintenance][etcd-maint]: compaction, defragmentation and alarms.
- [KEP-4827][kep-4827] and [KEP-4828][kep-4828]: the enhancement proposals
  behind the component z-pages.
- Rosso, Lander, Brand and Harris, *Production Kubernetes* (O'Reilly),
  chapter 9, Observability. The chapter 08.03 cites for the operations method.

[c0004]: ../00-foundations/04-control-plane-deep-dive.md
[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0101]: ../01-core-workloads/01-pods.md#baseline
[c0206]: ../02-networking/06-network-policies.md
[c0502]: ../05-security/02-pod-security.md
[c0506]: ../05-security/06-control-plane-and-node-hardening.md
[c0801]: ../08-day-2-operations/01-cluster-lifecycle.md
[c0803]: ../08-day-2-operations/03-troubleshooting-playbook.md
[c0803-notready]: ../08-day-2-operations/03-troubleshooting-playbook.md#a-notready-node-the-runbook
[c0804]: ../08-day-2-operations/04-multi-tenancy-and-namespaces.md
[c1103]: ../11-advanced-production-patterns/03-api-priority-and-fairness.md
[c1108]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[ch0506]: ../05-security/06-control-plane-and-node-hardening.md
[lab-evidence]: ../examples/security-lab/evidence/19-05.txt
[lab-script]: ../examples/security-lab/labs/19-05.sh
[part19]: README.md
[authn]: https://kubernetes.io/docs/reference/access-authn-authz/authentication/
[crictl]: https://kubernetes.io/docs/tasks/debug/debug-cluster/crictl/
[controlling-access]: https://kubernetes.io/docs/concepts/security/controlling-access/
[csr]: https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/
[etcd-limits]: https://etcd.io/docs/v3.6/dev-guide/limit/
[etcd-maint]: https://etcd.io/docs/v3.7/op-guide/maintenance/
[gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[health]: https://kubernetes.io/docs/reference/using-api/health-checks/
[sched-opts]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/cmd/kube-scheduler/app/options/options.go#L381
[kep-5366]: https://github.com/kubernetes/enhancements/tree/master/keps/sig-api-machinery/5366-graceful-leader-transition
[kcm]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[kep]: https://www.kubernetes.dev/resources/keps/4828/
[kep-4827]: https://www.kubernetes.dev/resources/keps/4827/
[kep-4828]: https://www.kubernetes.dev/resources/keps/4828/
[kubeadm-certs]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/
[kubelet-config]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/
[leases]: https://kubernetes.io/docs/concepts/architecture/leases/
[quotas]: https://kubernetes.io/docs/concepts/policy/resource-quotas/
[runner-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48895433925
[sched-ref]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-scheduler/
[scheduler]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-scheduler/
[static]: https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/
[static-pod]: https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/
[static-pods]: https://kubernetes.io/docs/concepts/workloads/pods/#static-pods
[syslogs]: https://kubernetes.io/docs/concepts/cluster-administration/system-logs/
[system-logs]: https://kubernetes.io/docs/concepts/cluster-administration/system-logs/
[zpages]: https://kubernetes.io/docs/reference/instrumentation/zpages/
