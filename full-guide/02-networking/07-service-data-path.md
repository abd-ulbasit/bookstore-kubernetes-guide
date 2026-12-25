# The Service data path: kube-proxy, nftables, conntrack and packets

> A Service IP is a virtual address. The packets that reach a backend were
> rewritten by rules that kube-proxy compiled from API objects, and the
> kernel remembers that rewrite for each flow. This chapter reads those rules
> in iptables and nftables mode, the EndpointSlice conditions that feed them,
> the traffic policies and conntrack, and follows one request in a packet
> capture. It then makes and fixes an MTU black hole, removes kube-proxy with
> Cilium, and checks the host afterwards.

**Estimated time:** about 45 min read, about 30 min hands-on. The lab is
scripted and took about 7 minutes of runner wall time (run 6).

**Prerequisites:** [02.02 Services](02-services.md) (a Service and its types),
[02.01 The networking model](01-networking-model.md) (the Pod network and the
MTU note), [00.05 Node components](../00-foundations/05-node-components.md)
(kube-proxy on a node), [02.06 Network policies](06-network-policies.md)
(default deny) and
[00.07 Local cluster setup](../00-foundations/07-local-cluster-setup.md) (the
kind cluster and its restricted default). The baseline that every workload
carries is in [01.01 Pods](../01-core-workloads/01-pods.md). No new tool is
needed beyond Docker, kind, kubectl and Helm, but the whole script needs a
Linux host with `bpftool` installed and root through `sudo -n` (no password
prompt). Part B uses them to list eBPF programs, and the script checks all of
them before it makes any cluster, so on macOS or without them it stops at once
with exit status 2, even though part A needs neither.

**You'll know after this:**

- follow a ClusterIP, a NodePort and a LoadBalancer through the iptables
  chains, and find the same Service in nftables
- read an EndpointSlice's `ready`, `serving` and `terminating` conditions and
  say what kube-proxy does with each
- say which node a Local traffic policy needs an endpoint on, and what source
  IP the backend sees
- read a conntrack entry, and say what exhaustion looks like without causing
  it
- capture one request across a DNAT, and find a path-MTU black hole with
  `ping -M do`
- say what Cilium's BPF maps replace, and what to check on the host after you
  delete that cluster

<!-- tags: networking, services, kube-proxy, iptables, nftables, conntrack, endpointslices, tcpdump, mtu, cilium, ebpf, ipvs -->

## Why this exists

[02.02](02-services.md) explains what a Service is and how kube-proxy turns
it into rules. It says that kube-proxy writes rules, and that conntrack pins
a flow to the backend it picked. What it does not do is show those rules on a
node. When a Service is "down", the reader has the API objects in front of
them and no view of what the node will do with the next packet. That gap is
where the guessing starts.

This chapter closes the gap from the node side. The lab builds three clusters,
reads the rules and the conntrack entries they produce, and then changes one
input at a time. The incidents it reads from the node are these:

- A Service with `externalTrafficPolicy: Local` on a node that has no
  endpoint. The packets are dropped, the request times out, and the Service
  object does not say which nodes have no endpoint (step 7a).
- A terminating Pod that still receives traffic while it shuts down. Drains
  and disruption budgets are covered in [06.05][ch-06-05].
- A UDP flow that stays pinned to a Pod that is going away, until kube-proxy
  clears its conntrack entry (step 8).
- A full conntrack table. New flows fail on that node, for every workload
  on it, not only for the app that reported the fault.
- Large responses that hang while small ones work. This is a path MTU
  problem. The guide's note on overlay MTU is in the
  [production notes of 02.01](01-networking-model.md#production-notes).

Each incident maps to a step of the lab. The step numbers used in this chapter
are the lab transcript's, so the Hands-on section can be checked against the
evidence file.

## Mental model

There are three tables, and each has a different owner.

- **The API objects.** Services and EndpointSlices, written by people and by
  controllers. kube-proxy reads them. They say which addresses and ports
  exist, and which Pods are ready. The [EndpointSlice][es-page] is the source
  of truth for kube-proxy.
- **kube-proxy's compiled rules.** kube-proxy turns the API into kernel rules.
  In iptables mode they are chains in the `nat` table. In nftables mode they
  are one nftables table with maps. The rules are the kernel's view of the
  API at kube-proxy's last sync, and they are not stored in the API.
- **The conntrack table.** The kernel's record of each flow on the node. Once
  a flow has a backend, conntrack keeps the choice, along with the reverse
  rewrite for the reply.

The rewrite happens once. The first packet of a flow matches a rule, and the
rule picks a backend. The kernel then rewrites the destination (DNAT) and
records the flow in conntrack. Later packets of that flow match the conntrack
entry and skip the rules. This is why a rule change does not move an open
flow. It is also why a flow can keep going to a backend that a new flow would
no longer pick. The [kernel conntrack sysctls][ct-sysctl] set the timeouts
that decide how long an entry lives.

kube-proxy is not in the data path. It writes the rules and gets out of the
way. The packets are handled by the kernel, so when you debug a packet you
look at the rules and the flow record, not at the kube-proxy process.

The mode decides the shape of the rules. The [virtual IPs
page][virtual-ips-page] lists the Linux modes as iptables, ipvs and nftables.
The [kube-proxy modes section of 02.02][02-02-modes] compares them. Three
points matter for this chapter:

- With no mode set, kube-proxy uses the recommended default. In Kubernetes
  1.37 that is iptables, and a future version will change it to nftables. Set
  `mode` explicitly so an upgrade does not change the data path under you.
- In iptables mode, the rules for a Service are chains named `KUBE-SVC-` and
  `KUBE-SEP-` followed by a hash. The lab walks that path in step 4. The
  suffix is a hash, so the lab reads each name from a rule instead of typing
  it.
- The nftables backend became GA in Kubernetes 1.33 and needs kernel 5.13 or
  later. In nftables mode a Service without session affinity and with two or
  more endpoints has one rule in its chain: a map lookup that picks a backend
  at random. There are no per-endpoint chains for it, and the chain names look
  like `service-<hash>-NS/NAME/PROTO/PORT`. A single endpoint gets a plain
  `dnat to IP:PORT` with no map, and `sessionAffinity: ClientIP` makes
  kube-proxy write per-endpoint chains (`endpoint-<hash>-...`) and an affinity
  set. The lab shows the first case in steps 14 and 15 and did not run session
  affinity (see the source in [proxier.go][nft-proxier]).

The ipvs backend is deprecated as of Kubernetes 1.35, and the [ipvs removal
post][ipvs-post] says SIG Network plans to remove it in Kubernetes 1.40. The
reference page still gives 1.43 for full removal, so check the release you run
before you plan an upgrade.

Cilium replaces the rules. In a kube-proxy-free install, Cilium keeps
load-balancing state in BPF maps and rewrites the address at `connect()`, in
the socket load balancer. The Pod connects to the backend directly, so no
packet is ever addressed to the Service IP. Steps 20 to 22 of the lab show
this. The [kube-proxy-free docs][cilium-kpr] describe the install, and the EKS
side of the same idea is in
[14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md). The CNI
choices that sit under all of this are in
[02.01](01-networking-model.md#plugin-landscape-overlay-vs-routed-vs-ebpf).

Three clusters appear in the lab, one at a time. Steps 11 and 17 delete the
first two before the next one starts, and step 24 deletes the third.

```
+---------------------+ +---------------------+ +---------------------+
| p02-07-i            | | p02-07-n            | | p02-07-c            |
| kube-proxy iptables | | kube-proxy nftables | | Cilium, no kube-    |
| steps 2 to 11       | | steps 12 to 17      | | proxy, steps 19-24  |
| rules: nat chains   | | rules: one table    | | rules: BPF maps     |
+---------------------+ +---------------------+ +---------------------+
          \_______________ the same host kernel ______________/
```

## Threats and controls

The threats here belong to the data path, not to one application. Each one is
a way the traffic quietly stops doing what the API says it does.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| SNAT hides the client's source IP from the backend | `externalTrafficPolicy: Local` keeps the source IP and sends only to local endpoints (lab step 7) | [Source IP tutorial][source-ip-tutorial] |
| A debug capture needs NET_RAW, and the restricted level refuses it | Capture beside the Pod, not inside its restricted spec. The refusal is shown on purpose (step 9a). Pod Security Standards covers ephemeral containers too. The netshoot probe Pod is in [02.03](03-dns-and-discovery.md#0-start-the-probe-pod) | [Pod Security Standards][pss] |
| Unready or terminating endpoints still get traffic | Unready Pods stay out of the rules (step 6a). A terminating Pod keeps serving while it shuts down, and kube-proxy stops sending to it (steps 6b and 6c) | [EndpointSlice conditions][es-conditions] |
| conntrack exhaustion drops new flows | Read `nf_conntrack_count` against `nf_conntrack_max` (read-only in step 8). The limit and the hash table are kernel-global, while the count and the "table full" drop are per network namespace, so on kind a flood in one node would hit that node's own new flows and use memory and hash chains that all nodes share | [nf_conntrack sysctls][ct-sysctl]. This chapter reads the counters and does not build an alert on table fill |
| A Service IP is assumed to sidestep NetworkPolicy | Write the policy against the Pod's port, not the Service's, and test it. The lab shows only the allowed side: `allow-web` names the Pod ports 8080 and 8081 while the Services listen on 80 and 8081, and it admitted every request the lab sent (step 3). The denied case, a policy that names only port 80 and blocks the same call, was not run | [02.06](06-network-policies.md) |
| ipvs removal on upgrade | Set `mode` explicitly, and move ipvs clusters to nftables on Kubernetes 1.36 or later with kernel 5.13 or later | [ipvs removal post, 2026-11-16][ipvs-post] |
| eBPF programs on a shared kernel outlive the cluster that loaded them | Check the host after the delete (step 24). Step 23 shows the Cilium programs while the cluster exists | [Cilium on kind][cilium-kind-trouble] |

Rows 1 to 3 are about what a client or a debugger sees of the traffic. Rows 4
to 7 are about the node itself: its table of flows, what policy does to the
rewritten packet, its upgrade path, and what Cilium leaves on the kernel after
the cluster is gone.

## Diagrams

### One packet, three entry points

The three numbers mark where you look. The API objects are the first place,
the compiled rules are the second, and the conntrack entry is the third. A
Service has three entry points: a client Pod that calls the ClusterIP, an
outside client that calls a NodePort, and a client that calls the
LoadBalancer address. All three end at the same choice of endpoint.

```mermaid
flowchart LR
  client["client Pod<br/>dst: ClusterIP and port"] --> rule
  nodeport["outside client<br/>dst: node IP and NodePort"] --> rule
  lb["client of the LoadBalancer<br/>dst: external address and port"] --> rule
  subgraph node["node kernel"]
    rule["2 rule: pick a backend<br/>iptables chain or nftables map"]
    rule --> dnat["DNAT: dst becomes<br/>backend IP and port"]
    dnat --> ct[("3 conntrack: flow record<br/>the reply path reverses DNAT")]
  end
  ct --> backend["backend Pod"]
  api["1 API objects<br/>Service and EndpointSlice"] -. "compiled by kube-proxy" .-> rule
  later["later packets"] -. "match conntrack, skip the rule" .-> ct
```

### An EndpointSlice change reaches kube-proxy

This is the path for a Pod that goes unready or starts terminating. Existing
flows and new flows get different treatment, and the UDP cleanup is the part
that catches stale entries.

```mermaid
sequenceDiagram
  participant C as EndpointSlice controller
  participant API as API server
  participant KP as kube-proxy
  participant K as node kernel
  participant F as conntrack entries
  C->>API: update the EndpointSlice
  API-->>KP: watch event for the Service
  KP->>K: rewrite the rules for the Service
  Note over K: new flows use the new rules
  K->>F: existing entries are kept
  KP->>F: UDP entries for a removed endpoint are deleted
```

kube-proxy deletes the UDP entries of an endpoint that is removed or
replaced, when the endpoint is no longer serving. The rule today is in
[`cleanup.go`][cleanup-go], and [PR 106163][pr-106163] (2021) is its history.
Other flows age out on their own timeouts.

## Hands-on: the Service data path on three clusters

**Run it with its script.** The blocks below show what
[labs/02-07.sh](../examples/security-lab/labs/02-07.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/02-07.sh`.
It needs a Linux host and makes its own clusters. To do steps by hand
instead, start at step 3 as **Start here directly** below says.

This section builds three kind clusters, one at a time. Each one differs in
one setting: kube-proxy in iptables mode, kube-proxy in nftables mode, and no
kube-proxy at all, with Cilium doing the Service work in its place. Each step
prints the output the lab captured, so you can compare your run with it.

The step numbers in the headings are the step numbers of the lab script and of
its transcript, so a heading here matches a `## step` line in the evidence
file. A step with a letter, such as 6a, is a part of the step before it.

**Start here directly.** From the repository root, `make lab-start CH=02.07`
makes the first of the three clusters, `p02-07-i`, for the steps by hand, and you
begin at step 3 ([how it works](../examples/labs/README.md)). The script
`02-07.sh` makes all three itself and does not need it.

### Lab header

- **Tier A, a runner recording.** The transcript header says "Runner
  recording": GitHub Actions run 48888202256 on Ubuntu 26.04.1 LTS, kernel
  7.0.0-1020-azure, 4 vCPU, about 16 GiB of memory, Docker 29.4.2. The lab
  host, a small Linux machine, was running two other labs, so the harness
  sent this one to a runner. It ran about 7 minutes. Run 6 is the recording,
  and five runs came before it. The script then changed after two reviews: a
  pre-flight check, the kind pin and a safer cleanup after the first, and the
  MTU restore of step 10g after the second. It ran once to the end after each:
  on the lab host, and then on a runner (GitHub Actions run 48914436177). Both
  runs had the same steps, the same eight lines of Cilium programs in step 23
  and zeros in step 24, and in the second, step 10g restored 1500 through
  `mtu $MTU0`. Their Pod names, addresses and timings differ from run 6, so
  every quoted block stays from run 6, and this chapter still makes no claim
  about how the lab behaves on a smaller machine.
- **Script and transcript.**
  [`labs/02-07.sh`](../examples/security-lab/labs/02-07.sh) runs every step
  below. Its recorded output is
  [`evidence/02-07.txt`](../examples/security-lab/evidence/02-07.txt).
- **Versions.** kind v0.33.0; node image `kindest/node:v1.37.0` pinned by
  digest (`sha256:a1ed56cf...`, the digest in the
  [kind v0.33.0 release notes][kind-release]); kubectl v1.37.2; Helm v3.22.1;
  Cilium chart 1.20.5; agnhost 2.56 at `sha256:352a0503...`; netshoot v0.16 at
  `sha256:b09d9b21...`. The script downloads each tool at a pinned release and
  checks it against a published SHA-256, as step 1 shows. A kind that the
  host already has is used only if `kind version` reports v0.33.0. Otherwise
  the downloaded, verified one runs.
- **The clusters are the script's own.** The header's "kind cluster of 0
  nodes" describes the workflow's idle cluster. Every step ran on `p02-07-i`
  (one control plane and one worker, kube-proxy in iptables mode), then
  `p02-07-n` (the same, in nftables mode) and then `p02-07-c` (one node, no
  kube-proxy, Cilium), each deleted before the next. Before it makes
  anything, the script refuses to run if a cluster named `p02-07-i`,
  `p02-07-n` or `p02-07-c` already exists. It checks that the kubectl context
  starts with `kind-`, and on exit it deletes only the clusters it created. It
  uses a kubeadm patch that gives etcd `unsafe-no-fsync`, because the clusters
  are disposable and the host disk is slow, and it keeps
  the restricted-default PodSecurity configuration of
  [00.07](../00-foundations/07-local-cluster-setup.md).
- **Run it only against a machine you own.** A kind node is a container on the
  machine that runs kind, and all nodes share its kernel. The script writes no
  host sysctl and never fills the conntrack table. Its one network fault, a
  lower MTU and a dropped ICMP type, sits inside one node's network namespace,
  and step 10 removes it. The capture containers join a node's namespace with
  `docker run --net container:NODE`. One of them runs `--privileged`, because
  `nsenter` needs `setns`. That is a container on the Docker host, not a
  cluster workload.
- **Variables in the commands.** `$WK` and `$CP` are the worker and
  control-plane node containers of the current cluster, `$WKIP` and `$CPIP`
  their addresses on the `kind` Docker network, `$CIP` and `$UIP` the
  ClusterIPs of the `web` and `web-udp` Services, and `$NETSHOOT` the netshoot
  image with its digest. `$PROBE` is the name of the `probe-cp` Pod, `$PPID_`
  and `$VETH` are that Pod's sandbox PID and its veth on the node, `$BIG` is a
  6000-character string, and `$CID` is the Cilium node container's ID. `$SVC`,
  `$EXT` and `$LB` hold chain names that the commands read from the rules. The
  script keeps its own kubeconfig file, so the lab never touches yours.
- **Where the files come from.** The script writes every file it applies. The
  steps below show them in full: the kind configuration in step 2, and
  `app.yaml` and `web-broken.yaml` in steps 3 and 6a.
- **Measured memory.** From `docker stats --no-stream` of the node containers
  after the workloads ran: the iptables cluster's two nodes used 658.7 MiB and
  233.6 MiB, and the nftables cluster's used 598.2 MiB and 239.5 MiB. The
  Cilium cluster's one node used 1.024 GiB: the agent 246 MB, the operator
  48 MB, the API server 316 MB and etcd 45 MB (from `crictl stats`). The
  memory pressure line `some avg10` was 0.00 on the 16 GiB runner, so it says
  nothing about a smaller machine, and no laptop figure is claimed here.
- **Cilium and Kubernetes versions.** Cilium publishes the Kubernetes versions
  it tests for each release. For chart 1.20.5 the list that [12.10][ch-12-10]
  recorded runs from 1.33 to 1.36, and this lab runs Kubernetes 1.37.0. That
  is an observation, not a support statement. See the [Cilium compatibility
  page][cilium-compat].
- **What did not work the first time** (five runs), and what the script does
  now:
  - The "not ready" backend's probe path answered 200, because agnhost answers
    any path, so the Pod was ready. The probe now calls
    `/echo?msg=no&code=503`.
  - `tcpdump` needed `-Z root` plus the SETUID and SETGID capabilities, and
    `nsenter` into a Pod's namespace needed a privileged container.
  - A ping to a Pod was blocked by the default-deny policy, because
    NetworkPolicy has no ICMP rule. A ping across a veth also reported a limit
    4 bytes above the MTU. The script therefore pings the control-plane node
    from a worker Pod, where the DF check is exact.
  - `nft list chains` is not a command, and `nft` takes chain names unquoted.
  - In Kubernetes 1.37 the nftables endpoints are not separate chains, which
    step 15 shows.
  - `kubectl debug` output was cut by `head`, which hid the refusal.
  - A Pod listing ran while coredns was still starting.
  - The nftables chain still showed two endpoints, because the check ran
    before kube-proxy had synced. The script now sleeps 4 seconds first.
  - The first metrics grep matched nothing, because the metric names carry an
    `ip_family` label.

### Step 1: the tools

The script downloads each tool at a pinned release and checks the download
against a published SHA-256 before it uses it, and it stops if a check fails.
Four checks print a result. The Cilium line compares the chart with the
digest in the Helm repository index, because the chart has no checksum file.
The node image is pinned by digest in the kind configuration (step 2).

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
cilium chart 1.20.5: sha256 0c7592eb75179ecf... matches the pin and the digest in the repository index
```

Check the versions of the three command-line tools:

```bash
kind version; helm version --short; kubectl version --client | head -1
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
v3.22.1+gd6c1a0e
Client Version: v1.37.2
```

### Step 2: the iptables cluster

The script writes one kind configuration per cluster with a function. This is
the file for `p02-07-i`. `<repo>` stands for your checkout of the guide.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p02-07-i
networking:
  kubeProxyMode: "iptables"
  disableDefaultCNI: false
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml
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

Read it from the top. `networking.kubeProxyMode` is the setting that this
chapter turns, and `disableDefaultCNI` stays `false` here so that kindnet
provides the Pod network. The node image is pinned by digest. The
`extraMounts` entry puts the cluster's Pod Security admission file inside the
control-plane node, and the `apiServer` part of the kubeadm patch points the
API server's `admission-control-config-file` at it. That is how the restricted
default of [00.07](../00-foundations/07-local-cluster-setup.md) applies to
every namespace that carries no label of its own. The `etcd` part sets
`unsafe-no-fsync`, which is fine for a cluster that lives for a few minutes
and unsafe for any other. The worker entry gives the cluster its second node.

The other two configurations differ in a few lines. `p02-07-n` sets
`kubeProxyMode: "nftables"`. `p02-07-c` sets `kubeProxyMode: "none"` and
`disableDefaultCNI: true`, and has no worker entry. The kind options are
described in the [kind configuration guide][kind-config].

Create the iptables cluster:

```bash
kind create cluster --config kind-p02-07-i.yaml
```

<!-- gate: output -->
```
Creating cluster "p02-07-i" ...
Set kubectl context to "kind-p02-07-i"
kubectl context: kind-p02-07-i
  node/p02-07-i-control-plane condition met
  node/p02-07-i-worker condition met
```

Check the nodes and their internal addresses:

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,INTERNAL-IP:.status.addresses[0].address
```

<!-- gate: output -->
```
NAME                     VERSION   INTERNAL-IP
p02-07-i-control-plane   v1.37.0   172.18.0.2
p02-07-i-worker          v1.37.0   172.18.0.3
```

Read the kube-proxy configuration. The conntrack block shows `maxPerCore: 0`.
kind writes that value, so kube-proxy leaves the kernel's conntrack limit
alone. The lab reads `nf_conntrack_count` and `nf_conntrack_max` and changes
neither.

```bash
kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | awk '/^conntrack:/{p=1} /^[a-zA-Z]/ && !/^conntrack:/{p=0} p || /^mode:|^metricsBindAddress:/'
```

<!-- gate: output -->
```
conntrack:
  maxPerCore: 0
  min: null
  tcpBeLiberal: false
  tcpCloseWaitTimeout: null
  tcpEstablishedTimeout: null
  udpStreamTimeout: 0s
  udpTimeout: 0s
metricsBindAddress: ""
mode: iptables
```

Ask the worker's kube-proxy which mode it runs, and check its log line:

```bash
docker exec $WK curl -s localhost:10249/proxyMode; echo
```

<!-- gate: output -->
```
iptables
```

```bash
kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 | grep -m2 -E 'Using iptables|iptables'  | sed -E 's/^[IWE][0-9]{4} [0-9:.]+ +[0-9]+ //'
```

<!-- gate: output -->
```
server_linux.go:144] "Using iptables Proxier"
proxier.go:231] "Setting route_localnet=1 to allow node-ports on localhost; to change this either disable iptables.localhostNodePorts (--iptables-localhost-nodeports) or set nodePortAddresses (--nodeport-addresses) to filter loopback addresses" ipFamily="IPv4"
```

The second line is kube-proxy's own note about NodePorts on localhost. It
matters in step 16a, where the nftables cluster behaves differently.

### Step 3: the workloads, the Services and the policy

The script writes one file, `app.yaml`, and applies it to every cluster. The
five blocks below are its parts, in order. Join them with `---` lines to make
the file. Every workload carries the baseline of
[01.01](../01-core-workloads/01-pods.md), which that chapter explains field by
field. The `web` Pods run agnhost's `netexec` server. The images are pinned by
digest, with the tag in a comment.

The namespace carries the three restricted Pod Security labels (enforce, audit
and warn). The two ServiceAccounts, `web` and `probe`, do not mount a token,
because nothing here calls the API.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p02-07-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: p02-07-app}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: probe, namespace: p02-07-app}
automountServiceAccountToken: false
```

The `web` Deployment has three replicas. Each one serves HTTP on port 8080 and
UDP on port 8081. The flag `--delay-shutdown=15` makes agnhost wait 15 seconds
after SIGTERM before it exits, and `terminationGracePeriodSeconds: 30` leaves
room for that wait, so a Pod that is shutting down stays visible as
terminating long enough to read. The readiness probe calls `/healthz` every 2
seconds.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: p02-07-app}
spec:
  replicas: 3
  selector:
    matchLabels: {app: web, track: stable}
  template:
    metadata:
      labels: {app: web, track: stable}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294
          args: ["netexec", "--http-port=8080", "--udp-port=8081", "--delay-shutdown=15"]
          ports:
            - {name: http, containerPort: 8080, protocol: TCP}
            - {name: udp, containerPort: 8081, protocol: UDP}
          readinessProbe:
            httpGet: {path: "/healthz", port: http}
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

Two client Deployments run netshoot and sleep. `probe-cp` is pinned to the
control-plane node, with a toleration for that node's taint, and `probe-wk`
has no placement, so it lands on the worker. Both set the sysctl
`net.ipv4.ping_group_range`. It is on the safe list of the
[Pod Security Standards][pss], so the `restricted` level admits it, and it
lets an unprivileged process in the Pod send an ICMP echo. That is how `ping`
works in step 10 without `NET_RAW`.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: probe-cp, namespace: p02-07-app}
spec:
  replicas: 1
  selector:
    matchLabels: {app: probe-cp}
  template:
    metadata:
      labels: {app: probe-cp}
    spec:
      serviceAccountName: probe
      automountServiceAccountToken: false
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
        sysctls:
          - {name: net.ipv4.ping_group_range, value: "0 65535"}
      containers:
        - name: probe
          # nicolaka/netshoot:v0.16
          image: nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70
          command: ["sleep", "86400"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: probe-wk, namespace: p02-07-app}
spec:
  replicas: 1
  selector:
    matchLabels: {app: probe-wk}
  template:
    metadata:
      labels: {app: probe-wk}
    spec:
      serviceAccountName: probe
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
        sysctls:
          - {name: net.ipv4.ping_group_range, value: "0 65535"}
      containers:
        - name: probe
          # nicolaka/netshoot:v0.16
          image: nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70
          command: ["sleep", "86400"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

Five Services select the `web` Pods. `web` is the plain ClusterIP. `web-udp`
exposes the UDP port. `web-np` is a NodePort on 30080. `web-lb` is a
LoadBalancer with `externalTrafficPolicy: Local`, NodePort 30081 and
`healthCheckNodePort` 30082. `web-local` has `internalTrafficPolicy: Local`.

```yaml
apiVersion: v1
kind: Service
metadata: {name: web, namespace: p02-07-app}
spec:
  selector: {app: web}
  ports:
    - {name: http, port: 80, targetPort: http}
---
apiVersion: v1
kind: Service
metadata: {name: web-udp, namespace: p02-07-app}
spec:
  selector: {app: web}
  ports:
    - {name: udp, port: 8081, targetPort: udp, protocol: UDP}
---
apiVersion: v1
kind: Service
metadata: {name: web-np, namespace: p02-07-app}
spec:
  selector: {app: web}
  type: NodePort
  ports:
    - {name: http, port: 80, targetPort: http, nodePort: 30080}
---
apiVersion: v1
kind: Service
metadata: {name: web-lb, namespace: p02-07-app}
spec:
  selector: {app: web}
  type: LoadBalancer
  externalTrafficPolicy: Local
  healthCheckNodePort: 30082
  ports:
    - {name: http, port: 80, targetPort: http, nodePort: 30081}
---
apiVersion: v1
kind: Service
metadata: {name: web-local, namespace: p02-07-app}
spec:
  selector: {app: web}
  internalTrafficPolicy: Local
  ports:
    - {name: http, port: 80, targetPort: http}
```

The last block is the policy. `default-deny-ingress` selects every Pod and
allows no ingress. `allow-web` then admits the Pod ports 8080 and 8081 from
any source. It allows any source on purpose: NodePort and LoadBalancer
clients are outside the cluster, and the probes sit on two nodes, so the rules
should not depend on which node a client runs on. The Service ports are 80 and
8081, but the policy names the Pod ports, because that is what a NetworkPolicy
selects. Egress policy is the subject of [02.06](06-network-policies.md). The
default-deny policy only takes effect because kind's default CNI enforces
NetworkPolicy.

```yaml
---
# Default deny for ingress, then one explicit allow: the web ports from any
# source, because NodePort and LoadBalancer clients are outside the cluster.
# Egress policy is 02.06's subject and is not needed to read the data path.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p02-07-app}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-web, namespace: p02-07-app}
spec:
  podSelector:
    matchLabels: {app: web}
  policyTypes: [Ingress]
  ingress:
    - ports:
        - {protocol: TCP, port: 8080}
        - {protocol: UDP, port: 8081}
```

Apply the file and wait for the Pods:

```bash
kubectl apply -f app.yaml | sed -E 's/ (created|configured)$//' | sort | tr '\n' ' '; echo
kubectl -n p02-07-app wait --for=condition=Available deploy --all --timeout=600s
```

<!-- gate: output -->
```
deployment.apps/probe-cp deployment.apps/probe-wk deployment.apps/web namespace/p02-07-app networkpolicy.networking.k8s.io/allow-web networkpolicy.networking.k8s.io/default-deny-ingress service/web service/web-lb service/web-local service/web-np service/web-udp serviceaccount/probe serviceaccount/web 
```

The three `web` replicas land on the worker, next to `probe-wk`. `probe-cp`
runs on the control plane.

```bash
kubectl -n p02-07-app get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,NODE:.spec.nodeName,IP:.status.podIP
```

<!-- gate: output -->
```
NAME                        READY   NODE                     IP
probe-cp-5ff4b6dc5f-kl5f7   true    p02-07-i-control-plane   10.244.0.5
probe-wk-754457f65b-srhhl   true    p02-07-i-worker          10.244.1.5
web-56cbdc45ff-2wrvg        true    p02-07-i-worker          10.244.1.2
web-56cbdc45ff-7fqqw        true    p02-07-i-worker          10.244.1.4
web-56cbdc45ff-ttwgd        true    p02-07-i-worker          10.244.1.3
```

The commands from here on use the variables of the lab header. The script sets
them as it goes. To follow by hand, set them in your shell:

```bash
NETSHOOT=nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70   # v0.16
WK=p02-07-i-worker
CP=p02-07-i-control-plane
WKIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $WK)
CPIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $CP)
CIP=$(kubectl -n p02-07-app get svc web -o jsonpath='{.spec.clusterIP}')
UIP=$(kubectl -n p02-07-app get svc web-udp -o jsonpath='{.spec.clusterIP}')
PROBE=$(kubectl -n p02-07-app get pod -l app=probe-cp -o jsonpath='{.items[0].metadata.name}')
BIG=$(head -c 6000 /dev/zero | tr '\0' x)
```

kind has no load-balancer controller, so `web-lb` never gets an external
address on its own. The script sets one by hand through the status
subresource. The address is from the documentation range 192.0.2.0/24. On a
cloud cluster, the cloud's controller writes this field.

```bash
kubectl -n p02-07-app patch svc web-lb --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"192.0.2.10"}]}}}'
```

<!-- gate: output -->
```
service/web-lb patched
```

Check the Services and the traffic policies that the rules will use:

```bash
kubectl -n p02-07-app get svc -o custom-columns=NAME:.metadata.name,TYPE:.spec.type,CLUSTER-IP:.spec.clusterIP,PORT:.spec.ports[0].port,NODEPORT:.spec.ports[0].nodePort,EXTERNAL:.status.loadBalancer.ingress[0].ip,EXT-POLICY:.spec.externalTrafficPolicy,INT-POLICY:.spec.internalTrafficPolicy
```

<!-- gate: output -->
```
NAME        TYPE           CLUSTER-IP      PORT   NODEPORT   EXTERNAL     EXT-POLICY   INT-POLICY
web         ClusterIP      10.96.209.246   80     <none>     <none>       <none>       Cluster
web-lb      LoadBalancer   10.96.7.242     80     30081      192.0.2.10   Local        Cluster
web-local   ClusterIP      10.96.54.224    80     <none>     <none>       <none>       Local
web-np      NodePort       10.96.38.151    80     30080      <none>       Cluster      Cluster
web-udp     ClusterIP      10.96.153.212   8081   <none>     <none>       <none>       Cluster
```

The Services now exist, and the policy is in place. The next steps follow
one request through the iptables rules that kube-proxy wrote for them.

### Steps 4 and 5: a ClusterIP, a NodePort and a LoadBalancer in iptables

These steps follow one ClusterIP from the built-in nat chains to a Pod, and
then look at a NodePort and a LoadBalancer Service that sit in the same table.
The lab reads the rules with `iptables-save` on the worker, so every line
below is what that node held when the lab ran.

#### Step 4: a ClusterIP

Start at the three built-in chains that kube-proxy hooks into:

```bash
docker exec $WK iptables-save -t nat | grep -E '^-A (PREROUTING|OUTPUT|POSTROUTING) .*-j KUBE-'
```

<!-- gate: output -->
```
-A PREROUTING -m comment --comment "kubernetes service portals" -j KUBE-SERVICES
-A OUTPUT -m comment --comment "kubernetes service portals" -j KUBE-SERVICES
-A POSTROUTING -m comment --comment "kubernetes postrouting rules" -j KUBE-POSTROUTING
```

PREROUTING and OUTPUT both jump to KUBE-SERVICES, the chain that matches
Service addresses. POSTROUTING jumps to KUBE-POSTROUTING, which the lab does
not print.

Next, find the rule for the ClusterIP of the `web` Service. The variables
`LINE` and `SVC` carry the chain name into the commands that follow:

```bash
LINE=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SERVICES .*p02-07-app/web:http cluster IP'); echo "$LINE"
SVC=${LINE##* }
```

<!-- gate: output -->
```
-A KUBE-SERVICES -d 10.96.209.246/32 -p tcp -m comment --comment "p02-07-app/web:http cluster IP" -m tcp --dport 80 -j KUBE-SVC-WE75AUHRZ3H2V2OB
```

The rule matches the ClusterIP on TCP port 80 and jumps to the chain named in
the last field. `${LINE##* }` keeps only that last space-separated word.

Now print the chain. The `sed` removes the comment text so each rule fits on
one line:

```bash
docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | sed 's/ -m comment --comment "[^"]*"//'
```

<!-- gate: output -->
```
-A KUBE-SVC-WE75AUHRZ3H2V2OB ! -s 10.244.0.0/16 -d 10.96.209.246/32 -p tcp -m tcp --dport 80 -j KUBE-MARK-MASQ
-A KUBE-SVC-WE75AUHRZ3H2V2OB -m statistic --mode random --probability 0.33333333349 -j KUBE-SEP-EL6HIUYTUELB53FV
-A KUBE-SVC-WE75AUHRZ3H2V2OB -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-KLICUOV2KW3LCIKW
-A KUBE-SVC-WE75AUHRZ3H2V2OB -j KUBE-SEP-2D4YO4SHQJDMERBU
```

The first rule marks traffic that does not come from the Pod network
(10.244.0.0/16) with KUBE-MARK-MASQ. The lab does not print KUBE-POSTROUTING,
so this section does not show the masquerade itself.

The three backend rules pick one endpoint each with `statistic`. The first
rule has probability 0.33333333349. The second has probability 0.5, and it
applies to the traffic that the first rule left. That is a half of two thirds,
which is a third of the total. The last rule has no condition and takes what
remains. Read this way, each backend gets one third. This is the lab's reading
of the numbers. The upstream page says only that the proxy selects a backend
at random, so the even split is arithmetic on these values and not a promise
the docs make. The [virtual IPs page][virtual-ips-iptables] describes the
iptables mode.

Each KUBE-SEP chain holds one backend. This loop prints the three of them:

```bash
for sep in $(docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | grep -o 'KUBE-SEP-[A-Z0-9]*'); do docker exec $WK iptables-save -t nat | grep -E "^-A $sep " | sed 's/ -m comment --comment "[^"]*"//'; done
```

<!-- gate: output -->
```
-A KUBE-SEP-EL6HIUYTUELB53FV -s 10.244.1.2/32 -j KUBE-MARK-MASQ
-A KUBE-SEP-EL6HIUYTUELB53FV -p tcp -m tcp -j DNAT --to-destination 10.244.1.2:8080
-A KUBE-SEP-KLICUOV2KW3LCIKW -s 10.244.1.3/32 -j KUBE-MARK-MASQ
-A KUBE-SEP-KLICUOV2KW3LCIKW -p tcp -m tcp -j DNAT --to-destination 10.244.1.3:8080
-A KUBE-SEP-2D4YO4SHQJDMERBU -s 10.244.1.4/32 -j KUBE-MARK-MASQ
-A KUBE-SEP-2D4YO4SHQJDMERBU -p tcp -m tcp -j DNAT --to-destination 10.244.1.4:8080
```

Each chain has two rules. The first marks traffic whose source is the
backend's own address. That is the hairpin case, where a Pod calls a Service
that picks the same Pod. The second rule uses DNAT to rewrite the destination
to the Pod's address and port 8080.

Send 30 requests from a client Pod and count which backend answered:

```bash
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
```

<!-- gate: output -->
```
      9 web-56cbdc45ff-2wrvg
      9 web-56cbdc45ff-7fqqw
     12 web-56cbdc45ff-ttwgd
```

The split is not exact. The random choices gave 9, 9 and 12, not 10 each. The
rules pick at random, so a short run can be uneven.

#### Step 5: a NodePort and a LoadBalancer

The NodePort has its own rules in the KUBE-NODEPORTS chain:

```bash
docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-NODEPORTS .*web-np'
```

<!-- gate: output -->
```
-A KUBE-NODEPORTS -d 127.0.0.0/8 -p tcp -m comment --comment "p02-07-app/web-np:http" -m tcp --dport 30080 -m nfacct --nfacct-name  localhost_nps_accepted_pkts -j KUBE-EXT-ZERVG2ARB2YTQFUU
-A KUBE-NODEPORTS -p tcp -m comment --comment "p02-07-app/web-np:http" -m tcp --dport 30080 -j KUBE-EXT-ZERVG2ARB2YTQFUU
```

The first rule matches port 30080 when the destination is on loopback
(127.0.0.0/8). It also counts those packets with a named nfacct counter. The
second rule is the general case for the same port. Both jump to the same
KUBE-EXT chain. The `EXT` variable carries its name:

```bash
EXT=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-NODEPORTS .*web-np' | grep -o 'KUBE-EXT-[A-Z0-9]*' | head -1)
docker exec $WK iptables-save -t nat | grep -E "^-A $EXT " | sed 's/ -m comment --comment "[^"]*"//'
```

<!-- gate: output -->
```
-A KUBE-EXT-ZERVG2ARB2YTQFUU -j KUBE-MARK-MASQ
-A KUBE-EXT-ZERVG2ARB2YTQFUU -j KUBE-SVC-ZERVG2ARB2YTQFUU
```

With the Cluster traffic policy, the KUBE-EXT chain marks the packet and then
sends it to the KUBE-SVC chain. From there the choice of backend is the same
as for the ClusterIP. The [source IP tutorial][source-ip-tutorial] shows what
the client address looks like under this policy.

The LoadBalancer Service gets a rule in KUBE-SERVICES too. The same pattern
applies: `LB` carries the name of its chain.

```bash
LINE=$(docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SERVICES .*web-lb:http loadbalancer IP'); echo "$LINE"
LB=${LINE##* }
```

<!-- gate: output -->
```
-A KUBE-SERVICES -d 192.0.2.10/32 -p tcp -m comment --comment "p02-07-app/web-lb:http loadbalancer IP" -m tcp --dport 80 -j KUBE-EXT-XKZU43Y7RLP4MC5G
```

Print the chain the LoadBalancer address jumps to, and the first three rules
of the KUBE-SVL chain:

```bash
docker exec $WK iptables-save -t nat | grep -E "^-A $LB " | sed 's/ -m comment --comment "[^"]*"//'
docker exec $WK iptables-save -t nat | grep -E '^-A KUBE-SVL-' | sed 's/ -m comment --comment "[^"]*"//' | head -3
```

<!-- gate: output -->
```
-A KUBE-EXT-XKZU43Y7RLP4MC5G -s 10.244.0.0/16 -j KUBE-SVC-XKZU43Y7RLP4MC5G
-A KUBE-EXT-XKZU43Y7RLP4MC5G -m addrtype --src-type LOCAL -j KUBE-MARK-MASQ
-A KUBE-EXT-XKZU43Y7RLP4MC5G -m addrtype --src-type LOCAL -j KUBE-SVC-XKZU43Y7RLP4MC5G
-A KUBE-EXT-XKZU43Y7RLP4MC5G -j KUBE-SVL-XKZU43Y7RLP4MC5G
-A KUBE-SVL-XKZU43Y7RLP4MC5G -m statistic --mode random --probability 0.33333333349 -j KUBE-SEP-LYQ5O6P4XPWJAX57
-A KUBE-SVL-XKZU43Y7RLP4MC5G -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-5PDEB65PS6JSMSPT
-A KUBE-SVL-XKZU43Y7RLP4MC5G -j KUBE-SEP-F5KNWUGOM4EIPZOV
```

Traffic from the Pod network goes to the KUBE-SVC chain. Traffic that
originates on the node is marked and also sent to KUBE-SVC. Everything else
goes to KUBE-SVL, the chain for the Local policy. That chain has its own three
rules, with the same shape as the ClusterIP chain. The lab does not print the
KUBE-SEP chains they jump to.

A Pod inside the cluster can call the LoadBalancer address:

```bash
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 3 http://192.0.2.10/hostname; echo
```

<!-- gate: output -->
```
web-56cbdc45ff-7fqqw
```

The NodePort answers on loopback too. The next command runs curl in a
container that shares the worker's network namespace (`--net container:$WK`):

```bash
docker run --rm --net container:$WK $NETSHOOT curl -s -m 3 http://127.0.0.1:30080/hostname; echo " exit=$?"
```

<!-- gate: output -->
```
web-56cbdc45ff-2wrvg exit=0
```

The request reached the NodePort on 127.0.0.1 because the first KUBE-NODEPORTS
rule covers 127.0.0.0/8, and because kube-proxy set `route_localnet=1` (the
log line in step 2). The same holds for any process in the node's network
namespace, not only for traffic from another machine. Treat a NodePort as
reachable from the node itself when you set its firewall rules.

nftables mode does not do this by default, and step 16a shows the difference.
Its NodePorts answer on the node's primary addresses, which is the
`--nodeport-addresses primary` default. A NodePort on localhost needs the
alpha feature gate `KubeProxyNFTablesLocalhostNodePorts`, which since
Kubernetes 1.37 is off by default, and `--nodeport-addresses` set to
`primary,localhost` instead of the default `primary`. The [migration
section][virtual-ips-migrating] of the virtual IPs page has the details, and
names the metric `iptables_localhost_nodeports_accepted_packets_total` as the
way to check whether anything depends on localhost NodePorts: a value above 0
means some client has connected through the loopback address.

### Step 6: EndpointSlices, their conditions, and what kube-proxy programs

kube-proxy builds its rules from EndpointSlices. The older Endpoints object is
deprecated, and [02.02][02-02-slices] covers it. The control plane splits a
Service's backends into slices of at most 100 endpoints by default. The
`--max-endpoints-per-slice` flag on kube-controller-manager raises that to at
most 1000, per the [EndpointSlices page][es-page]. The lab did not change that
flag and did not run a Service with more than one slice, so those two figures
come from the docs and not from a run.

Read the slice that belongs to the `web` Service:

```bash
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=NAME:.metadata.name,MANAGED-BY:.metadata.labels.endpointslice\.kubernetes\.io/managed-by,TYPE:.addressType,PORT:.ports[0].port,READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
```

<!-- gate: output -->
```
NAME        MANAGED-BY                        TYPE   PORT   READY            SERVING          TERMINATING
web-jzdkx   endpointslice-controller.k8s.io   IPv4   8080   true,true,true   true,true,true   false,false,false
```

The MANAGED-BY column names the controller that wrote the slice. The
endpointslice-controller is the one the control plane runs. TYPE is the
address family, and PORT is the port the backend listens on, 8080. Each of the
other columns lists one value per endpoint, in the same order as the
endpoints. The three conditions come from the [conditions
section][es-conditions] of the page:

- `serving` is the Pod's Ready condition.
- `terminating` is set when the Pod has a deletion timestamp.
- `ready` is serving and not terminating.

This slice has three endpoints, and all three are ready, serving and not
terminating.

#### Step 6a (deliberate): a Pod that fails its readiness probe

This step applies a Deployment on purpose, to show a Pod that is in the slice
and not in the rules. `web-broken.yaml` is the `web` Deployment with one
replica, the label `track: broken`, and a readiness probe that always returns
503, so its one Pod never becomes ready:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: web-broken, namespace: p02-07-app}
spec:
  replicas: 1
  selector:
    matchLabels: {app: web, track: broken}
  template:
    metadata:
      labels: {app: web, track: broken}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294
          args: ["netexec", "--http-port=8080", "--udp-port=8081", "--delay-shutdown=15"]
          ports:
            - {name: http, containerPort: 8080, protocol: TCP}
            - {name: udp, containerPort: 8081, protocol: UDP}
          readinessProbe:
            httpGet: {path: "/echo?msg=no&code=503", port: http}
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

Apply it and read the slice and the chain:

```bash
kubectl apply -f web-broken.yaml; sleep 12
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=ENDPOINTS:.endpoints[*].addresses[0],READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
echo "backends in the KUBE-SVC chain: $(docker exec $WK iptables-save -t nat | grep -cE "^-A $SVC .*-j KUBE-SEP")"
```

<!-- gate: output -->
```
deployment.apps/web-broken created
ENDPOINTS                                     READY                  SERVING                TERMINATING
10.244.1.2,10.244.1.3,10.244.1.4,10.244.1.6   true,true,true,false   true,true,true,false   false,false,false,false
backends in the KUBE-SVC chain: 3
```

The slice now has four endpoints. The fourth one has ready, serving and
terminating all set to false, so it is listed but not serving. kube-proxy
leaves it out of the rules. The KUBE-SVC chain holds three backends, not four.
Readiness decides the rules, and the slice keeps the Pod so that it can be
added back when it becomes ready.

#### Step 6b: scale down by one

Scale the Deployment to two replicas. Then look at the slice and the chain
three seconds later:

```bash
kubectl -n p02-07-app scale deploy/web --replicas=2; sleep 3
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
docker exec $WK iptables-save -t nat | grep -E "^-A $SVC " | grep -v 'MARK-MASQ' | sed 's/ -m comment --comment "[^"]*"//'
```

<!-- gate: output -->
```
deployment.apps/web scaled
READY                   SERVING                TERMINATING
false,true,true,false   true,true,true,false   true,false,false,false
-A KUBE-SVC-WE75AUHRZ3H2V2OB -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-KLICUOV2KW3LCIKW
-A KUBE-SVC-WE75AUHRZ3H2V2OB -j KUBE-SEP-2D4YO4SHQJDMERBU
```

The first endpoint is the Pod that is leaving. Its ready value is false, its
serving value is true and its terminating value is true. It still serves, but
it is no longer ready. The chain has dropped it. Two backend rules remain: one
with probability 0.50000000000, and an unconditional last rule. Each of the
two remaining Pods gets half of the traffic. The `grep -v` removes the
MARK-MASQ rule so that only the backend rules show.

The lab sampled at 3 seconds. Twenty seconds later it sampled again:

```bash
sleep 20
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
```

<!-- gate: output -->
```
READY             SERVING           TERMINATING
true,true,false   true,true,false   false,false,false
```

Two endpoints remain, both ready. The leaving Pod is gone. This run does not
time the window more closely than that.

The rule kube-proxy follows is in the [EndpointSlices
conditions][es-conditions] docs. Proxies normally ignore terminating
endpoints. They may use serving and terminating endpoints only when every
endpoint is terminating. The [virtual IPs page][virtual-ips-terminating] says
the same for the Local traffic policy. That behaviour sits behind the
`ProxyTerminatingEndpoints` gate, stable since Kubernetes 1.28.

#### Step 6c: a rolling restart, sampled every 2 seconds

The command below reaches the clean state first. It scales back to three
replicas, waits for the rollout, and deletes the broken Deployment. Then it
restarts `web` and samples the slice every 2 seconds for 24 seconds:

```bash
kubectl -n p02-07-app scale deploy/web --replicas=3 >/dev/null
kubectl -n p02-07-app rollout status deploy/web --timeout=120s >/dev/null
kubectl -n p02-07-app delete deploy/web-broken >/dev/null
kubectl -n p02-07-app wait --for=delete pod -l track=broken --timeout=90s >/dev/null
kubectl -n p02-07-app rollout restart deploy/web >/dev/null
for i in $(seq 1 12); do
  printf 't=%02ds ' $((i*2))
  kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}/{.conditions.serving}/{.conditions.terminating}{"\n"}{end}' | sort | uniq -c | awk '{printf "%s x ready/serving/terminating=%s   ", $1, $2}'
  echo
  sleep 2
done
kubectl -n p02-07-app rollout status deploy/web --timeout=120s
```

<!-- gate: output -->
```
t=02s 3 x ready/serving/terminating=true/true/false   
t=04s 1 x ready/serving/terminating=false/false/false   1 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=06s 1 x ready/serving/terminating=false/false/false   2 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=08s 3 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=10s 3 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=12s 3 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=14s 3 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=16s 3 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=18s 2 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=20s 2 x ready/serving/terminating=false/true/true   3 x ready/serving/terminating=true/true/false   
t=22s 3 x ready/serving/terminating=true/true/false   
t=24s 3 x ready/serving/terminating=true/true/false   
deployment "web" successfully rolled out
```

Read the lines in order. At t=02s the slice holds the three original Pods, all
ready. From t=04s on, the new Pods join while the old ones leave. An old Pod
shows false/true/true: not ready, still serving, terminating. A new Pod shows
false/false/false until its readiness check passes, and then true/true/false.
At t=08s through t=16s the slice holds six endpoints, three terminating and
three ready. At t=18s and t=20s two old Pods remain. By t=22s only the three
new Pods are listed.

The count of ready endpoints stays at three on every line. The old Pods are
still serving while they terminate, and kube-proxy does not send to them while
ready endpoints exist. The docs state the rule as: proxies normally ignore
terminating endpoints. The [EndpointSlices page][es-conditions] gives the same
rule.

A node drain uses the same signals. The recipe for draining a node is in
[06.05][ch-06-05]. It is not repeated here.

#### Step 6d: kube-proxy sync metrics

kube-proxy exposes counters for each time it programs the rules. The lab read
them from the metrics port 10249 on the worker node:

```bash
docker exec $WK curl -s localhost:10249/metrics | grep -E '^kubeproxy_sync[a-z_]*_(sum|count)[ {]|^kubeproxy_sync_proxy_rules_endpoint_changes_total ' | cut -c1-110
```

<!-- gate: output -->
```
kubeproxy_sync_full_proxy_rules_duration_seconds_sum{ip_family="IPv4"} 0.077282366
kubeproxy_sync_full_proxy_rules_duration_seconds_count{ip_family="IPv4"} 1
kubeproxy_sync_full_proxy_rules_duration_seconds_sum{ip_family="IPv6"} 0.068344643
kubeproxy_sync_full_proxy_rules_duration_seconds_count{ip_family="IPv6"} 1
kubeproxy_sync_partial_proxy_rules_duration_seconds_sum{ip_family="IPv4"} 0.8425557829999999
kubeproxy_sync_partial_proxy_rules_duration_seconds_count{ip_family="IPv4"} 29
kubeproxy_sync_proxy_rules_duration_seconds_sum{ip_family="IPv4"} 0.9197289630000003
kubeproxy_sync_proxy_rules_duration_seconds_count{ip_family="IPv4"} 30
kubeproxy_sync_proxy_rules_duration_seconds_sum{ip_family="IPv6"} 0.068339245
kubeproxy_sync_proxy_rules_duration_seconds_count{ip_family="IPv6"} 1
kubeproxy_sync_proxy_rules_endpoint_changes_total 136
```

The IPv4 counts show one full sync and 29 partial syncs. Together they make
the 30 syncs of `kubeproxy_sync_proxy_rules_duration_seconds`. The IPv6 family
has one full sync. The endpoint-changes counter is 136 for this run. The sums
are totals in seconds. The lab sets no latency target and does not judge these
numbers against one.

### Step 7: traffic policies and the source IP the backend sees

A NodePort opens the same port on every node. What the backend sees as the
client address depends on the Service's `externalTrafficPolicy`. This step
calls the NodePort from a container on the kind network, first with the
default `Cluster` policy and then with `Local`. The commands use the shell
variables from the earlier steps: `$WKIP` and `$CPIP` hold the worker and
control-plane node addresses on the kind network, and `$NETSHOOT` is the
netshoot image.

```bash
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$WKIP:30080/clientip; echo
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$CPIP:30080/clientip; echo
```

<!-- gate: output -->
```
10.244.1.1:16181
172.18.0.2:62395
```

Both replies show an address that is not the client container's own. The first
is the worker's gateway on the Pod network, `10.244.1.1`. The second is the
control-plane node's address on the kind network, `172.18.0.2`. With the
`Cluster` policy, kube-proxy rewrites the source address (SNAT) on the way in,
so the backend never sees the client. The [source IP
tutorial][source-ip-tutorial] explains why the policy does this.

Next, switch the Service to `Local` and call the worker again. The `sleep 3`
gives kube-proxy time to program the new rules. The `iptables-save` line
prints the `KUBE-EXT` chain for the `web-np` Service, with the comment
stripped so that each rule fits on one line.

```bash
kubectl -n p02-07-app patch svc web-np -p '{"spec":{"externalTrafficPolicy":"Local"}}'; sleep 3
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$WKIP:30080/clientip; echo
docker exec $WK iptables-save -t nat | grep -E "^-A $EXT " | sed 's/ -m comment --comment "[^"]*"//'
```

<!-- gate: output -->
```
service/web-np patched
172.18.0.4:46016
-A KUBE-EXT-ZERVG2ARB2YTQFUU -s 10.244.0.0/16 -j KUBE-SVC-ZERVG2ARB2YTQFUU
-A KUBE-EXT-ZERVG2ARB2YTQFUU -m addrtype --src-type LOCAL -j KUBE-MARK-MASQ
-A KUBE-EXT-ZERVG2ARB2YTQFUU -m addrtype --src-type LOCAL -j KUBE-SVC-ZERVG2ARB2YTQFUU
-A KUBE-EXT-ZERVG2ARB2YTQFUU -j KUBE-SVL-ZERVG2ARB2YTQFUU
```

The worker now answers from a local endpoint, and the backend sees
`172.18.0.4`. The two nodes are 172.18.0.2 and 172.18.0.3, so this is the
client container's own address on the kind network, and it will differ on
yours. The source address survives because the request is not rewritten on
its way to the Pod.

The last rule of the chain now sends traffic to `KUBE-SVL`, the chain for
the `Local` path. The first rule still sends sources in `10.244.0.0/16` to
the `Cluster` chain, `KUBE-SVC`. Traffic that matches no earlier rule falls
through to `KUBE-SVL`.

#### Step 7a (deliberate): a node with no endpoint

The control-plane node has no endpoint for `web-np` under `Local`, so it drops
the request. This failure is deliberate. The request times out, and curl exits
with 28, its timeout code.

```bash
docker run --rm --network kind $NETSHOOT curl -s -m 5 http://$CPIP:30080/clientip; echo "exit=$?"
```

<!-- gate: output -->
```
exit=28
```

The `web-lb` Service is a LoadBalancer with a `healthCheckNodePort` of 30082.
kube-proxy answers on that port with 200 only when the node has a local
endpoint for the Service, and a load balancer that probes the port sends
traffic only to nodes that answer 200. The
[external traffic policy section][lb-health-check] describes the check. This
lab has no load balancer, so it makes the request by hand. The worker has three
local endpoints and answers 200. The control plane has none and answers 503,
so a load balancer would stop sending it traffic.

```bash
docker run --rm --network kind $NETSHOOT curl -s -m 5 -w ' HTTP %{http_code}\n' http://$WKIP:30082/healthz
docker run --rm --network kind $NETSHOOT curl -s -m 5 -w ' HTTP %{http_code}\n' http://$CPIP:30082/healthz
```

<!-- gate: output -->
```
{
    "service": {
        "namespace": "p02-07-app",
        "name": "web-lb"
    },
    "localEndpoints": 3,
    "serviceProxyHealthy": true
} HTTP 200
{
    "service": {
        "namespace": "p02-07-app",
        "name": "web-lb"
    },
    "localEndpoints": 0,
    "serviceProxyHealthy": true
} HTTP 503
```

#### Step 7b: internalTrafficPolicy Local

`externalTrafficPolicy` covers traffic from outside the cluster.
`internalTrafficPolicy` covers traffic from inside it. With
`internalTrafficPolicy: Local`, a Pod's request to the Service goes only to
endpoints on the Pod's own node. The [service traffic policy
page][traffic-policy-page] has the details. The `web-local` Service uses it. A
Pod on the worker, which has endpoints, gets an answer.

```bash
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 5 http://web-local/hostname; echo
```

<!-- gate: output -->
```
web-55758f8598-s8v4c
```

#### Step 7c (deliberate): a Pod on a node with no endpoint

The same Service called from a Pod on the control plane fails. The request
stays on that node, and the node has no endpoint. This failure is deliberate.

```bash
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 http://web-local/hostname; echo "exit=$?"
```

<!-- gate: output -->
```
command terminated with exit code 28
exit=28
```

`spec.trafficDistribution` is a preference for where a Service's traffic goes,
such as the same zone or the same node. This lab does not run it.
[02.02 step 6i](02-services.md#step-6i-trafficdistribution-the-hints-and-where-requests-land)
does: the EndpointSlice hints and where 60 requests from each client land.
Kubernetes 1.37 accepts `PreferSameZone`, `PreferSameNode` and `PreferClose`,
and `PreferClose` is a deprecated alias. The
[Service page][traffic-distribution] describes the field.

### Step 8: conntrack for a TCP flow and a UDP flow

Netfilter tracks every flow in a kernel table called conntrack. kube-proxy's
translation from a ClusterIP to a Pod address is recorded there too, so the
table is the place to see which Pod answered a given flow. The kernel records
each connection twice, once for each direction. The [nf_conntrack sysctl
page][ct-sysctl] documents the table and its timers.

The first flow is TCP. The probe Pod calls the `web` Service, and then the
lab reads the entry for that ClusterIP.

```bash
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w '%{http_code}\n' http://web/hostname
docker exec $CP conntrack -L -p tcp -d $CIP 2>&1 | head -3
```

<!-- gate: output -->
```
200
conntrack v1.4.8 (conntrack-tools): 1 flow entries have been shown.
tcp      6 119 TIME_WAIT src=10.244.0.5 dst=10.96.209.246 sport=58782 dport=80 src=10.244.1.8 dst=10.244.0.5 sport=8080 dport=58782 [ASSURED] mark=0 use=1
```

The entry has two tuples, one for each direction. The left tuple is the
original direction: the probe Pod, `10.244.0.5`, calls the ClusterIP,
`10.96.209.246`, on port 80. The right tuple is the reply as the backend sends
it: from the backend Pod, `10.244.1.8`, on port 8080, which is the address the
kernel rewrote. Conntrack rewrites that source back to the ClusterIP before
the client sees the reply. The state is `TIME_WAIT`, because the connection
has closed and the kernel keeps the entry for a while. `[ASSURED]` means the
kernel has seen traffic in both directions.

The second flow is UDP. The lab pins the source port to 40000 with
`nc -p 40000`, so every datagram in this test shares one flow. The first
datagram goes to the `web-udp` Service, and the lab reads the entry.

```bash
VICTIM=$(kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo hostname | nc -u -w1 -p 40000 web-udp 8081')
echo "answered by: $VICTIM"
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
```

<!-- gate: output -->
```
answered by: web-55758f8598-v5tdn
conntrack v1.4.8 (conntrack-tools): 1 flow entries have been shown.
udp      17 28 src=10.244.0.5 dst=10.96.153.212 sport=40000 dport=8081 src=10.244.1.10 dst=10.244.0.5 sport=8081 dport=40000 mark=0 use=1
```

The reply tuple names the Pod that answered, `10.244.1.10`. The entry's
timer shows 28 seconds left. Next, the lab deletes the Pod that answered
and reads the entry again after eight seconds.

```bash
kubectl -n p02-07-app delete pod $VICTIM --wait=false; sleep 8
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
```

<!-- gate: output -->
```
pod "web-55758f8598-v5tdn" deleted from p02-07-app namespace
conntrack v1.4.8 (conntrack-tools): 1 flow entries have been shown.
udp      17 20 src=10.244.0.5 dst=10.96.153.212 sport=40000 dport=8081 src=10.244.1.10 dst=10.244.0.5 sport=8081 dport=40000 mark=0 use=1
```

The entry is still there with 20 seconds left, and it still names the Pod
that was deleted. That Pod is terminating but still serving: the lab starts
the web Pods with `--delay-shutdown=15`, so the Pod object exists for 15
seconds after the delete, and kube-proxy keeps a pinned flow that points at a
serving endpoint. The lab then waits for the Pod object to be gone, and sends
the next datagram from the same source port.

```bash
kubectl -n p02-07-app wait --for=delete pod/$VICTIM --timeout=60s; sleep 2
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo hostname | nc -u -w1 -p 40000 web-udp 8081'; echo
docker exec $CP conntrack -L -p udp -d $UIP 2>&1 | head -3
```

<!-- gate: output -->
```
pod/web-55758f8598-v5tdn condition met
conntrack v1.4.8 (conntrack-tools): 0 flow entries have been shown.
web-55758f8598-s8v4c
conntrack v1.4.8 (conntrack-tools): 1 flow entries have been shown.
udp      17 28 src=10.244.0.5 dst=10.96.153.212 sport=40000 dport=8081 src=10.244.1.8 dst=10.244.0.5 sport=8081 dport=40000 mark=0 use=1
```

The old entry was gone at the next check. The check before the wait showed 20
seconds left, and the kernel's default UDP timeout is 30 seconds (see the
sysctl page), so the entry probably still had time on its timer. That is an
inference from the elapsed time, which the transcript does not record: the
shutdown delay is 15 seconds, and the lab did not time the wait. The deletion
comes from kube-proxy. In v1.37.0, `CleanStaleEntries` in
[`pkg/proxy/conntrack/cleanup.go`][cleanup-go] deletes a UDP entry whose reply
source is not a serving endpoint of the Service, and a comment in that file
says the terminating status is deliberately not taken into account. That
matches the transcript: the entry stayed while the Pod was terminating but
still serving, and it went after the Pod object was gone and the endpoint had
left the slice. [PR 106163][pr-106163], merged on 2021-11-08, is the history:
it made the first version of this detection consider endpoint readiness. Without
the cleanup, datagrams from that source port would keep going to an address
with no Pod behind it until the timer ran out. The next datagram from port
40000 reached the other Pod, `web-55758f8598-s8v4c`, and a new entry was made
for it.

#### Reading the table, not filling it

The lab did not fill the table. It read the count, the limit and the kernel's
counters, which are cheap to read:

```bash
docker exec $CP sh -c 'echo "entries in this netns: $(cat /proc/sys/net/netfilter/nf_conntrack_count)   table limit: $(cat /proc/sys/net/netfilter/nf_conntrack_max)"; conntrack -C'
docker exec $CP conntrack -S | head -2
```

<!-- gate: output -->
```
entries in this netns: 349   table limit: 262144
349
```

<!-- gate: output -->
```
cpu=0       found=0 invalid=0 insert=0 insert_failed=0 drop=0 early_drop=0 error=0 search_restart=0 clash_resolve=1 chaintoolong=0 
cpu=1       found=0 invalid=0 insert=0 insert_failed=0 drop=0 early_drop=0 error=0 search_restart=0 clash_resolve=2 chaintoolong=0 
```

`nf_conntrack_count` is the number of entries in use, and `nf_conntrack_max`
is the limit. `conntrack -C` prints the same count. `conntrack -S` prints one
line per CPU. The conntrack(8) manual does not define the columns, so these
readings come from the kernel's own source,
[`nf_conntrack_core.c`][ct-source], as it stood on 2026-12-12. Check the
source of your kernel's version before you build an alert on one of them.

- `insert_failed`: the kernel tried to add an entry and could not. In the
  source that happens when an equal entry is already in the table and the
  clash cannot be resolved (two packets of the same new flow racing), or when
  the entry is already dying. A rising value is therefore not always a full
  table. Kernels differ on one case: in the tree as it stood on 2026-12-12, a
  too-long hash chain increments only `chaintoolong`, while the v6.12, v6.18
  and v7.0 sources also increment `insert_failed` there. Read the source of
  your kernel's version.
- `chaintoolong`: an insert found a hash chain longer than the kernel's limit.
- `early_drop`: entries the kernel evicted to make room when the table is at
  `nf_conntrack_max`.
- `drop`: packets that conntrack could not handle, which includes a failed
  allocation when the table is full.
- `clash_resolve`: clashes of the insert race that the kernel resolved without
  dropping the packet. It reads 1 and 2 on the two CPUs above, and that is not
  a fault.

Read them as counters: a value that stays at zero is healthy, and a value that
climbs during a load test is the signal. When the table is full, the kernel
logs `nf_conntrack: table full, dropping packet`, and the source above shows
the line (`__nf_conntrack_alloc` in `nf_conntrack_core.c`). In a network
namespace other than the host's, which is where a kind node's table lives, the
line reads `nf_conntrack: table full in netns N, dropping packet`. The [NVIDIA knowledge base article][nvidia-table-full] has sample
log lines for it. This lab did not produce that line, and the text above comes
from those sources, not from a run of this lab.

The `conntrack` block of the kube-proxy configuration controls the table
that kube-proxy manages. These are the fields, from the
[KubeProxyConfiguration reference][kube-proxy-config]:

- `maxPerCore`: the maximum NAT connections tracked per CPU core; `0` leaves
  the limit as it is and ignores `min`.
- `min`: the minimum number of conntrack records to allocate, whatever
  `maxPerCore` gives; set `maxPerCore` to `0` to leave the limit alone.
- `tcpEstablishedTimeout`: how long an idle TCP connection stays in the table;
  it must be greater than 0 to take effect.
- `tcpCloseWaitTimeout`: how long an idle entry in `CLOSE_WAIT` stays in the
  table; it must be greater than 0 to take effect.
- `tcpBeLiberal`: when true, out-of-window TCP sequence numbers are not marked
  `INVALID`.
- `udpTimeout`: how long an idle UDP entry in the `UNREPLIED` state stays in
  the table; it must be greater than 0 to take effect.
- `udpStreamTimeout`: how long an idle UDP entry in the `ASSURED` state stays
  in the table; it must be greater than 0 to take effect.

In this lab kind writes `conntrack.maxPerCore: 0` into the kube-proxy
ConfigMap, so kube-proxy leaves the table limit as the kernel set it.

Why kind cannot show exhaustion safely: exhausting the table means sending
enough new flows to reach the limit, and then the drops are the result. On
kind every node is a container that shares the host's kernel. The limit,
`nf_conntrack_max`, and the hash table are kernel-global: a node's copy of the
sysctl is read-only (mode 0444 outside the initial namespace in
[`nf_conntrack_standalone.c`][ct-standalone]), so the lab could not lower it
for one node, and the memory and the hash chains are shared. The count and the
drop are per network namespace: in `nf_conntrack_core.c`,
`__nf_conntrack_alloc` increments the count of the packet's own namespace and
compares it with the global limit, and `early_drop` evicts entries of that
namespace only. A flood inside one node would therefore drop that node's own
new flows, while using hash and memory that the other nodes and the host
share. The lab reads the count and the counters, and it never fills the table.

A public account of a cluster-wide DNS outage is the [Zalando
post-mortem][zalando-postmortem] from January 2019. Its cause was CoreDNS Pods
that ran out of memory, not conntrack. Its lessons-learned section does list
"Linux kernel races in the conntrack handling" among the DNS problems the team
learned about while it investigated. It is useful for what it says about blast
radius, and it is not a worked example of a full conntrack table.


### Step 9: a capture beside a restricted Pod

The `probe-cp` Pod runs under the `restricted` Pod Security level, from the
namespace label. A container that holds `NET_RAW` is refused at that level, so
`tcpdump` cannot run inside the Pod's own spec. The steps below capture one
request three times, at three points, and show where the DNAT happens.

The first thing to try is the obvious one: a debug container with the
network profile. The lab does it on purpose, to show the refusal.

#### Step 9a (deliberate): a network debug container is refused

```bash
kubectl -n p02-07-app debug $PROBE --image=$NETSHOOT --profile=netadmin --target=probe -- sleep 60 2>&1 | cut -c1-420
```

<!-- gate: output -->
```
Targeting container "probe". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
Defaulting debug container name to debugger-flcz2.
Warning: Non-root user is configured for the entire target Pod, and some capabilities granted by debug profile may not work. Please consider using "--custom" with a custom profile that specifies "securityContext.runAsUser: 0".
Error from server (Forbidden): pods "probe-cp-5ff4b6dc5f-kl5f7" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "debugger-flcz2" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger-flcz2" must set securityContext.capabilities.drop=["ALL"]; container "debugger-flcz2" must not include "NET_ADMIN", "NET_RAW" in secu
```

The script cuts the Forbidden line at 420 columns, so the last words are
missing. The refusal is the point. The `netadmin` profile adds NET_ADMIN and,
per the profile, NET_RAW. The `restricted` level allows a container to drop
ALL capabilities and add back only NET_BIND_SERVICE, and it applies the same
rule to ephemeral containers. See the [Pod Security Standards][pss] and the
[debugging profiles][debugging-profiles] in the Kubernetes docs.

So the capture moves beside the Pod, onto the node. That is a more privileged
place, so decide two things before any incident: which identity runs the
capture, and on which node it runs. The sanctioned way to get a privileged
shell on a node is `kubectl debug node/NAME` with a debugging profile. The
[node debugging page][kubectl-node-debug] describes it. This chapter cites
that path and does not run it. The steps below run a capture container on the
node with `docker run`, because the lab nodes are kind containers.

The capture image is `nicolaka/netshoot:v0.16`, pinned by digest to
`sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70`.
[netshoot][netshoot] ships `tcpdump` and other network tools.

#### Step 9b: find the Pod's network namespace and its veth on the node

The script finds the Pod's sandbox PID with `crictl` on the node, and the veth
by matching the Pod's `iflink` to an interface index on the node. These lines
run before step 9 prints anything, so the transcript does not show them:

```bash
SB=$(docker exec $CP crictl pods --name "$PROBE" -q)
PPID_=$(docker exec $CP crictl inspectp --output go-template --template '{{.info.pid}}' "$SB")
IFL=$(kubectl -n p02-07-app exec "$PROBE" -- cat /sys/class/net/eth0/iflink)
VETH=$(docker exec $CP ip -o link | awk -F': ' -v n="$IFL" '$1==n{print $2}' | cut -d@ -f1)
```

The step then prints the three values:

```bash
echo "pid of the Pod's sandbox on the node: $PPID_"
kubectl -n p02-07-app exec deploy/probe-cp -- sh -c 'echo "eth0 in the Pod: index $(cat /sys/class/net/eth0/ifindex), peer index $(cat /sys/class/net/eth0/iflink), mtu $(cat /sys/class/net/eth0/mtu)"'
echo "the peer on the node: $VETH"
```

<!-- gate: output -->
```
pid of the Pod's sandbox on the node: 1644
eth0 in the Pod: index 2, peer index 6, mtu 1500
the peer on the node: veth1ce13955
```

The Pod's `eth0` has index 2, and its `iflink` is 6. The node-side end of
that pair is the interface whose index is 6, which the run names
`veth1ce13955`. The Pod's `eth0` reports MTU 1500 at this point.

#### Step 9c: one request to a ClusterIP, seen inside the Pod

The capture container shares the node's PID and network namespaces. That lets
`nsenter -t` enter the Pod's sandbox namespace and run `tcpdump` there. It
runs `--privileged`, so its use belongs in the decision above.

```bash
docker run --rm --privileged --pid container:$CP --net container:$CP $NETSHOOT nsenter -t $PPID_ -n tcpdump -Z root -nn -l -i eth0 -c 6 'tcp port 80' > cap-ns.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-ns.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-ns.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
```

<!-- gate: output -->
```
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
IP 10.244.0.5.35374 > 10.96.209.246.80: Flags [S], seq 992271802, win 64240, options [mss 1460,sackOK,TS val 3
IP 10.96.209.246.80 > 10.244.0.5.35374: Flags [S.], seq 838125152, ack 992271803, win 65160, options [mss 1460
IP 10.244.0.5.35374 > 10.96.209.246.80: Flags [.], ack 1, win 63, options [nop,nop,TS val 3493871756 ecr 16543
IP 10.244.0.5.35374 > 10.96.209.246.80: Flags [P.], seq 1:76, ack 1, win 63, options [nop,nop,TS val 349387175
IP 10.96.209.246.80 > 10.244.0.5.35374: Flags [.], ack 76, win 64, options [nop,nop,TS val 165430121 ecr 34938
IP 10.96.209.246.80 > 10.244.0.5.35374: Flags [P.], seq 1:138, ack 76, win 64, options [nop,nop,TS val 1654301
```

Inside the Pod, the request is addressed to the ClusterIP, port 80. The
replies come back from the same ClusterIP, so the Pod never sees the backend.
The script strips the timestamps and cuts each line at 110 columns.

#### Step 9d: the same request on the Pod's veth, still to the ClusterIP

The captures on the veth and on `eth0` do not need `--privileged`. The
container drops all capabilities and adds back `NET_RAW`. `tcpdump -Z root`
also needs `SETUID` and `SETGID`, so those two are added back as well. Run 1
failed with `Couldn't change to 'root' uid=0 gid=0` until they were in place.

```bash
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i $VETH -c 6 'tcp port 80' > cap-veth.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-veth.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-veth.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
```

<!-- gate: output -->
```
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
IP 10.244.0.5.36596 > 10.96.209.246.80: Flags [S], seq 2303811901, win 64240, options [mss 1460,sackOK,TS val 
IP 10.96.209.246.80 > 10.244.0.5.36596: Flags [S.], seq 2077652731, ack 2303811902, win 65160, options [mss 14
IP 10.244.0.5.36596 > 10.96.209.246.80: Flags [.], ack 1, win 63, options [nop,nop,TS val 2275577068 ecr 32587
IP 10.244.0.5.36596 > 10.96.209.246.80: Flags [P.], seq 1:76, ack 1, win 63, options [nop,nop,TS val 227557706
IP 10.96.209.246.80 > 10.244.0.5.36596: Flags [.], ack 76, win 64, options [nop,nop,TS val 3258750142 ecr 2275
IP 10.96.209.246.80 > 10.244.0.5.36596: Flags [P.], seq 1:138, ack 76, win 64, options [nop,nop,TS val 3258750
```

On the veth the request is still addressed to the ClusterIP. Nothing has
rewritten it yet.

#### Step 9e: the same request on the node's `eth0`, after the DNAT

```bash
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i eth0 -c 6 'tcp port 8080' > cap-eth0.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-eth0.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-eth0.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-110
```

<!-- gate: output -->
```
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
IP 10.244.0.5.36600 > 10.244.1.8.8080: Flags [S], seq 2284825891, win 64240, options [mss 1460,sackOK,TS val 1
IP 10.244.1.8.8080 > 10.244.0.5.36600: Flags [S.], seq 1609487282, ack 2284825892, win 65160, options [mss 146
IP 10.244.0.5.36600 > 10.244.1.8.8080: Flags [.], ack 1, win 63, options [nop,nop,TS val 1293478090 ecr 328669
IP 10.244.0.5.36600 > 10.244.1.8.8080: Flags [P.], seq 1:76, ack 1, win 63, options [nop,nop,TS val 1293478090
IP 10.244.1.8.8080 > 10.244.0.5.36600: Flags [.], ack 76, win 64, options [nop,nop,TS val 3286698192 ecr 12934
IP 10.244.1.8.8080 > 10.244.0.5.36600: Flags [P.], seq 1:138, ack 76, win 64, options [nop,nop,TS val 32866981
```

On the node's `eth0` the destination is the backend Pod's IP on port 8080.
The source is still the probe Pod's IP, so the node did not rewrite it. The
Pod CIDR is not masqueraded on this path.

The three views of the same request, one per capture point:

| Capture point | Destination seen | Source seen | Step |
|---|---|---|---|
| Inside the Pod's network namespace | ClusterIP, port 80 | Pod IP | 9c |
| The Pod's veth on the node | ClusterIP, port 80 | Pod IP | 9d |
| The node's `eth0` | backend Pod IP, port 8080 | Pod IP, unchanged | 9e |

The table gives the order. The destination is rewritten after the veth and
before `eth0`, and the source is not rewritten at all. The DNAT that kube-proxy
programs runs in that gap. Steps 4 and 5 showed the rules, and this step shows
where they act on the packet.

### Step 10: an MTU black hole on one node, found and fixed

MTU is the largest packet a link carries. Path MTU discovery (PMTUD) lets a
sender find the smallest MTU along its path. A router that cannot forward a
packet with the Don't Fragment bit set sends back an ICMP "fragmentation
needed" message, and the sender shrinks its segments.
[RFC 1191][rfc-1191] defines this.

When that ICMP message never arrives, the sender keeps resending large packets
that are dropped. [RFC 2923][rfc-2923] calls this
the PMTUD black hole. Small packets still pass, so the connection looks
healthy for small requests and stalls on large ones. The lab makes that
failure on purpose, then fixes it three ways.

First, the baseline. Both requests work.

```bash
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'small %{http_code}, %{size_download} bytes\n' http://web/hostname
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
```

<!-- gate: output -->
```
small 200, 20 bytes
large 200, 6000 bytes
```

#### Step 10a (deliberate): a lower MTU and a dropped ICMP type

The Pod still sends at 1500 (step 9b). The `eth0` of the worker drops to 1400,
and an OUTPUT rule drops the fragmentation-needed messages the worker would
send back.

```bash
docker exec $WK ip link set dev eth0 mtu 1400
docker exec $WK iptables -A OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
docker exec $WK ip -br link show eth0 | awk '{print $1, $2}'; docker exec $WK cat /sys/class/net/eth0/mtu
```

<!-- gate: output -->
```
eth0@if7 UP
1400
```

#### Step 10b: small requests work and large ones hang

```bash
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'small %{http_code}, %{size_download} bytes\n' http://web/hostname
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"; echo "exit=$?"
```

<!-- gate: output -->
```
small 200, 20 bytes
large 000, 0 bytes
command terminated with exit code 28
exit=28
```

The large request runs out of its `-m 5` time limit and returns exit code 28.
This is the black hole. Nothing in the response says why.

#### Step 10c: find the size that fits, with DF set

Ping the control-plane node from a Pod on the worker. `-M do` sets the Don't
Fragment bit, and the payload size is varied. An ICMP echo adds 8 bytes of
header and the IP header adds 20, so a payload of 1372 bytes makes a 1400-byte
packet.

```bash
for s in 1472 1400 1372 1373; do printf 'payload %s: ' $s; kubectl -n p02-07-app exec deploy/probe-wk -- ping -M do -c 1 -W 2 -s $s $CPIP 2>&1 | grep -E 'received|bytes from' | tr '\n' ' '; echo; done
```

<!-- gate: output -->
```
payload 1472: 1 packets transmitted, 0 received, 100% packet loss, time 0ms 
payload 1400: 1 packets transmitted, 0 received, 100% packet loss, time 0ms 
payload 1372: 1380 bytes from 172.18.0.2: icmp_seq=1 ttl=63 time=0.378 ms 1 packets transmitted, 1 received, 0% packet loss, time 0ms 
payload 1373: 1 packets transmitted, 0 received, 100% packet loss, time 0ms 
```

The 1372-byte payload is answered and 1373 is lost, so the path MTU is 1400.
The 1472 and 1400 probes are lost because their packets are larger than 1400
bytes with DF set.

#### Step 10d: the large segments are sent again and again

The capture runs on the worker, filtered to TCP segments from the server port
8080 that are larger than 1400 bytes.

```bash
docker run --rm --net container:$WK --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i any -c 4 "tcp src port 8080 and greater 1400" > cap-mtu.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-mtu.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 4 -o /dev/null "http://web/echo?msg=$BIG"
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-mtu.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-120
```

<!-- gate: output -->
```
command terminated with exit code 28
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
vetha227e118 In  IP 10.244.1.9.8080 > 10.244.0.5.50922: Flags [P.], seq 2217404436:2217408532, ack 2288306493, win 75, o
vetha227e118 In  IP 10.244.1.9.8080 > 10.244.0.5.50922: Flags [P.], seq 4096:6138, ack 1, win 75, options [nop,nop,TS va
vetha227e118 In  IP 10.244.1.9.8080 > 10.244.0.5.50922: Flags [.], seq 0:1448, ack 1, win 75, options [nop,nop,TS val 16
vetha227e118 In  IP 10.244.1.9.8080 > 10.244.0.5.50922: Flags [.], seq 0:1448, ack 1, win 75, options [nop,nop,TS val 16
```

The filter keeps only segments from port 8080 that are longer than 1400 bytes.
All four captured lines are on the backend Pod's veth, in direction `In`: the
packets arrive at the node from the Pod, and the capture stops after four, so
it does not show what happens to them next. The last two lines are the same
segment, `seq 0:1448`, sent twice, and both carry `ack 1`. The server keeps
re-sending a large segment that the client never acknowledges. This is the
signature to look for: a repeated segment with no progress in the ack number.

#### Step 10e: fix 1, clamp the MSS in the SYN

The first fix leaves the MTU alone. It rewrites the MSS option in SYN packets
that pass through the worker's FORWARD chain, so the server sizes its segments
to fit the clamp. 1360 is the path MTU of 1400 minus 40 bytes for the IPv4 and
TCP headers. The large request works again, and removing the rule brings the
hang back.

```bash
docker exec $WK iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
docker exec $WK iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 4 -o /dev/null -w 'large, clamp removed %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
```

<!-- gate: output -->
```
large 200, 6000 bytes
large, clamp removed 000, 0 bytes
command terminated with exit code 28
```

A clamp is a workaround, not a fix. It covers TCP only, and only traffic that
crosses this node's forwarding path. UDP, and any other protocol that sends
large DF packets, is still exposed to the black hole.

#### Step 10f: fix 2, let the ICMP through

Removing the ICMP drop lets PMTUD work as RFC 1191 intends. The fragmentation
needed message reaches the server, which learns the smaller path MTU and
resends smaller segments. The `eth0` stays at 1400 in this step.

```bash
docker exec $WK iptables -D OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 8 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
```

<!-- gate: output -->
```
large 200, 6000 bytes
```

This fix depends on the ICMP messages getting through every hop. Dropping
them is what turned the MTU mismatch into a black hole, so the ICMP drop is
the thing to avoid, not a tool to reach for.

#### Step 10g: fix 3, the real one: the same MTU on both ends

With the MTU equal on both ends, no router on the path has to send a
fragmentation-needed message, and the large request works without the other
two fixes.

```bash
docker exec $WK ip link set dev eth0 mtu 1500
docker exec $WK cat /sys/class/net/eth0/mtu
kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"
```

<!-- gate: output -->
```
1500
large 200, 6000 bytes
```

By this step the clamp from 10e is gone and the ICMP drop from 10a is removed.
The MTU change is the only fix left in place.

The recording restored 1500, which was the worker's MTU before step 10a. The
script now reads that value into `MTU0` before step 10a and runs
`ip link set dev eth0 mtu $MTU0` here, so a Docker network whose MTU is not
1500 gets its own value back instead of a mismatch. The block above is the
run 6 form, with the same output.

The script then reads the memory of the two node containers and the host's
memory pressure. The 658.7 MiB and 233.6 MiB are the figures quoted in the lab
header, and the pressure lines are from the 16 GiB runner:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p02-07-')
cat /proc/pressure/memory
```

<!-- gate: output -->
```
NAME                     MEM USAGE / LIMIT
p02-07-i-control-plane   658.7MiB / 15.61GiB
p02-07-i-worker          233.6MiB / 15.61GiB
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=180
full avg10=0.00 avg60=0.00 avg300=0.00 total=110
```

#### Outside the lab

The lab has no overlay. Its CNI, kindnet, routes Pod traffic between nodes
([02.01](01-networking-model.md#plugin-landscape-overlay-vs-routed-vs-ebpf)),
so nothing shrinks the MTU on the path except the fault the script made. In a
real cluster the usual cause is encapsulation. Calico documents that its
overlay modes, VXLAN and IP-in-IP, lower the maximum inner packet size. See
[Calico's guide to choosing a networking mode][calico-modes]. Cilium's tuning
page says that Cilium "will automatically detect the MTU of the underlying
network devices". See the [Cilium tuning page][cilium-mtu]. The guide's one note on overlay MTU is in the
[production notes of 02.01](01-networking-model.md#production-notes). The
overlay case is cited here and not run.

The working rule is the one the lab shows. When small requests succeed and
large ones stall, check the MTU on every hop with a DF ping, look for repeated
segments with no ack progress in a capture, and fix the MTU mismatch before
reaching for an MSS clamp.

**Check your work.** From the repository root, `make lab-check CH=02.07` tells
you which points of this lab are done and which are not yet.
Run it before step 11, which deletes the cluster.

#### Step 11: delete the cluster

The script deletes `p02-07-i` before the next cluster starts:

```bash
kind delete cluster --name p02-07-i 2>&1 | grep -E 'Deleted|Deleting'
```

<!-- gate: output -->
```
Deleting cluster "p02-07-i" ...
Deleted nodes: ["p02-07-i-control-plane" "p02-07-i-worker"]
```

### Steps 12 to 17: the same Services in nftables

These steps rebuild the cluster as `p02-07-n`, with kube-proxy in nftables
mode, and read the same Services again.

#### Step 12: the nftables cluster

The kind config sets `networking.kubeProxyMode` to `nftables`. kind also
accepts `iptables` and `ipvs` (see [the ipvs deprecation](#the-ipvs-timeline-reconciled)),
and `none` to disable kube-proxy ([kind configuration][kind-config]). Set the
mode explicitly. Kubernetes 1.37 still defaults to iptables, and a future
version will change the default ([proxy modes][proxy-modes]).

```bash
kind create cluster --config kind-p02-07-n.yaml
```

<!-- gate: output -->
```text
Creating cluster "p02-07-n" ...
Set kubectl context to "kind-p02-07-n"
kubectl context: kind-p02-07-n
  node/p02-07-n-control-plane condition met
  node/p02-07-n-worker condition met
```

Ask the worker's kube-proxy which mode it runs in. `$WK` holds the worker
node's container name, as in the iptables steps.

```bash
docker exec $WK curl -s localhost:10249/proxyMode; echo
```

<!-- gate: output -->
```text
nftables
```

#### Step 13: the same namespace and Services

Apply the same `app.yaml` and list the Pods:

```bash
kubectl apply -f app.yaml | sed -E 's/ (created|configured)$//' | sort | tr '\n' ' '; echo
```

<!-- gate: output -->
```text
deployment.apps/probe-cp deployment.apps/probe-wk deployment.apps/web namespace/p02-07-app networkpolicy.networking.k8s.io/allow-web networkpolicy.networking.k8s.io/default-deny-ingress service/web service/web-lb service/web-local service/web-np service/web-udp serviceaccount/probe serviceaccount/web 
```

```bash
kubectl -n p02-07-app get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,NODE:.spec.nodeName,IP:.status.podIP
```

<!-- gate: output -->
```text
NAME                        READY   NODE                     IP
probe-cp-5ff4b6dc5f-h7m9z   true    p02-07-n-control-plane   10.244.0.5
probe-wk-754457f65b-td98g   true    p02-07-n-worker          10.244.1.5
web-56cbdc45ff-7j7zp        true    p02-07-n-worker          10.244.1.4
web-56cbdc45ff-tfdb6        true    p02-07-n-worker          10.244.1.3
web-56cbdc45ff-x2lt8        true    p02-07-n-worker          10.244.1.2
```

Then give the LoadBalancer Service an ingress address. kind has no cloud load
balancer, so the patch sets the status by hand. 192.0.2.10 is from the
documentation range.

```bash
kubectl -n p02-07-app patch svc web-lb --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"192.0.2.10"}]}}}'
```

<!-- gate: output -->
```text
service/web-lb patched
```

#### Step 14: iptables sees none of it

Check what iptables sees. The answer is nothing for Services. The rules are in
one nftables table per family.

```bash
echo "KUBE-SVC chains in iptables-save: $(docker exec $WK iptables-save | grep -c KUBE-SVC)"
docker exec $WK nft list tables
echo "lines in nft list table ip kube-proxy: $(docker exec $WK nft list table ip kube-proxy | wc -l)"
```

<!-- gate: output -->
```text
KUBE-SVC chains in iptables-save: 0
table ip nat
table ip6 mangle
table ip mangle
table ip filter
table ip6 nat
table ip6 filter
table ip kube-proxy
table ip6 kube-proxy
table inet kindnet-network-policies
lines in nft list table ip kube-proxy: 193
```

The node has no `KUBE-SVC` chain. kube-proxy writes to `ip kube-proxy` and
`ip6 kube-proxy`. The `inet kindnet-network-policies` table belongs to
kindnet, the default CNI, which enforces NetworkPolicy in this cluster. A node
can have several writers to nftables, and each one keeps its own table.

Now list the objects inside the `ip kube-proxy` table. The `sed` rewrites only
the hashes of `service-` and `endpoint-` names to `<hash>`, so those names
group by Service. The `external-` and `local-` names keep their hashes.

```bash
docker exec $WK nft list table ip kube-proxy | grep -E '^\s+(chain|map|set) ' | sed -E 's/(service|endpoint)-[0-9A-Z]{8}-/\1-<hash>-/' | sort | uniq -c | sort -rn
```

<!-- gate: output -->
```text
      1     set nodeport-ips {
      1     set hairpin-connections {
      1     set cluster-ips {
      1     map service-nodeports {
      1     map service-ips {
      1     map no-endpoint-services {
      1     map no-endpoint-nodeports {
      1     map firewall-ips {
      1     chain services {
# ...
      1     chain service-<hash>-p02-07-app/web/tcp/http {
      1     chain service-<hash>-p02-07-app/web-udp/udp/udp {
# ...
      1     chain external-SE53YIO6-p02-07-app/web-np/tcp/http {
      1     chain external-API6TZJY-p02-07-app/web-lb/tcp/http {
      1     chain cluster-ips-check {
```

The sets are `cluster-ips`, `nodeport-ips` and `hairpin-connections`. The
maps are `service-ips`, `service-nodeports`, `no-endpoint-services`,
`no-endpoint-nodeports` and `firewall-ips`. The chains are `services`, one
`service-<hash>-NAMESPACE/NAME/PROTO/PORT` chain per Service port, and
`external-...` and `local-...` chains for NodePort and LoadBalancer traffic.
The listing also has `masquerading`, `reject-chain`, the `filter-*` chains
and the `nat-*` chains.

#### Step 15: a ClusterIP in nftables

The `services` chain is where a packet enters. Read it first.

```bash
docker exec $WK nft list chain ip kube-proxy services
```

<!-- gate: output -->
```text
table ip kube-proxy {
    chain services {
        ip daddr @cluster-ips ip saddr != 10.244.0.0/16 meta mark set meta mark | 0x00004000 comment "masquerade clusterIP traffic from outside cluster"
        ip daddr . meta l4proto . th dport vmap @service-ips
        ip daddr @nodeport-ips meta l4proto . th dport vmap @service-nodeports
    }
}
```

The first rule marks ClusterIP traffic that comes from outside the Pod network,
so that it is masqueraded. The next two rules are verdict maps. The first is
keyed on destination address, protocol and port, so one map lookup picks the
Service. The second does the same for NodePort addresses.

The ClusterIP is one element in `service-ips`. Its verdict jumps to the
Service's chain.

```bash
docker exec $WK nft list map ip kube-proxy service-ips | grep -E 'type|comment|web/tcp|web-np/tcp'
SVC=$(docker exec $WK nft list table ip kube-proxy | grep -o 'service-[0-9A-Z]*-p02-07-app/web/tcp/http' | head -1)
echo "chain: $SVC"
```

<!-- gate: output -->
```text
        type ipv4_addr . inet_proto . inet_service : verdict
        comment "ClusterIP, ExternalIP and LoadBalancer IP traffic"
                 10.96.120.92 . tcp . 80 : goto service-E7XP4ERO-p02-07-app/web/tcp/http,
                 10.96.73.205 . tcp . 80 : goto service-SE53YIO6-p02-07-app/web-np/tcp/http,
chain: service-E7XP4ERO-p02-07-app/web/tcp/http
```

The Service's chain holds one rule. Its endpoint choice is a `numgen random`
index into a map of Pod IP and port pairs.

```bash
docker exec $WK nft list chain ip kube-proxy $SVC
```

<!-- gate: output -->
```text
table ip kube-proxy {
    chain service-E7XP4ERO-p02-07-app/web/tcp/http {
        meta l4proto tcp dnat ip to numgen random mod 3 map { 0 : 10.244.1.2 . 8080, 1 : 10.244.1.3 . 8080, 2 : 10.244.1.4 . 8080 }
    }
}
```

This layout is the lab's observation for Kubernetes 1.37.0, not an upstream
statement. In this run kube-proxy wrote the endpoint choice as one map inside
the Service rule, with no chain per endpoint. Treat it as what this version
did, not as a contract.

Scale the Deployment down to two replicas, then back to three. The script
waits 4 seconds after each change so that kube-proxy has time to reprogram the
rules.

```bash
kubectl -n p02-07-app scale deploy/web --replicas=2 >/dev/null; sleep 4
docker exec $WK nft list chain ip kube-proxy $SVC
kubectl -n p02-07-app scale deploy/web --replicas=3 >/dev/null; kubectl -n p02-07-app rollout status deploy/web --timeout=120s >/dev/null; sleep 4
docker exec $WK nft list chain ip kube-proxy $SVC
```

<!-- gate: output -->
```text
table ip kube-proxy {
    chain service-E7XP4ERO-p02-07-app/web/tcp/http {
        meta l4proto tcp dnat ip to numgen random mod 2 map { 0 : 10.244.1.3 . 8080, 1 : 10.244.1.4 . 8080 }
    }
}
table ip kube-proxy {
    chain service-E7XP4ERO-p02-07-app/web/tcp/http {
        meta l4proto tcp dnat ip to numgen random mod 3 map { 0 : 10.244.1.3 . 8080, 1 : 10.244.1.4 . 8080, 2 : 10.244.1.6 . 8080 }
    }
}
```

At two replicas the modulus is 2, and the map lists two Pods. At three it is 3
again, with the new Pod in the map. The rule changed, and the Service chain
kept its name.

Send 30 requests from a client Pod and count the answers.

```bash
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
```

<!-- gate: output -->
```text
      8 web-56cbdc45ff-7j7zp
     11 web-56cbdc45ff-p4tc5
     11 web-56cbdc45ff-tfdb6
```

All three Pods answer, so the random choice reaches each endpoint.

#### Step 16: NodePort and LoadBalancer in nftables

The NodePort and LoadBalancer entries are in the other two maps. The
`service-nodeports` map sends TCP 30080 and 30081 to their `external-...`
chains.

```bash
docker exec $WK nft list map ip kube-proxy service-nodeports
```

<!-- gate: output -->
```text
table ip kube-proxy {
    map service-nodeports {
        type inet_proto . inet_service : verdict
        comment "NodePort traffic"
        elements = { tcp . 30080 : goto external-SE53YIO6-p02-07-app/web-np/tcp/http,
                 tcp . 30081 : goto external-API6TZJY-p02-07-app/web-lb/tcp/http }
    }
}
```

The LoadBalancer ingress address is in `service-ips`, with the same lookup as
the ClusterIP. A client Pod that calls the address reaches a backend.

```bash
docker exec $WK nft list map ip kube-proxy service-ips | grep -E '192.0.2.10'
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 3 http://192.0.2.10/hostname; echo
```

<!-- gate: output -->
```text
                 192.0.2.10 . tcp . 80 : goto external-API6TZJY-p02-07-app/web-lb/tcp/http,
web-56cbdc45ff-p4tc5
```

#### Step 16a (deliberate): a NodePort on the loopback address

This check is deliberate, and its first request fails on purpose. It tries the
NodePort on the loopback address of the node, from inside the node's network
namespace. The second request uses the node's address on the kind network and
succeeds.

```bash
docker run --rm --net container:$WK $NETSHOOT curl -s -m 3 http://127.0.0.1:30080/hostname; echo "exit=$?"
docker run --rm --network kind $NETSHOOT curl -s -m 3 http://$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' $WK):30080/hostname; echo
```

<!-- gate: output -->
```text
exit=7
web-56cbdc45ff-p4tc5
```

Exit status 7 is curl's code for a failed connection, so nothing listens on
127.0.0.1:30080. nftables mode answers NodePorts only on the node's primary
addresses by default (`--nodeport-addresses primary`). NodePorts on localhost
need the alpha feature gate `KubeProxyNFTablesLocalhostNodePorts`, added in
1.37 and off by default, and `--nodeport-addresses` set to
`primary,localhost`. The gate alone is not enough. Upstream names the metric
`iptables_localhost_nodeports_accepted_packets_total` as the check for a
dependency on localhost NodePorts. In iptables mode the same request answered
(step 5).

The script reads the memory of this cluster's nodes and the host's memory
pressure before it deletes it. These are the figures in the lab header, from
the 16 GiB runner:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p02-07-')
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                     MEM USAGE / LIMIT
p02-07-n-worker          239.5MiB / 15.61GiB
p02-07-n-control-plane   598.2MiB / 15.61GiB
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=1156
full avg10=0.00 avg60=0.00 avg300=0.00 total=911
```

#### Step 17: delete the cluster

The script deletes `p02-07-n` before the next cluster starts.

```bash
kind delete cluster --name p02-07-n 2>&1 | grep -E 'Deleted|Deleting'
```

<!-- gate: output -->
```text
Deleting cluster "p02-07-n" ...
Deleted nodes: ["p02-07-n-worker" "p02-07-n-control-plane"]
```

#### The two modes compared

Here is what changes between the two modes. The three NodePort and conntrack
rows restate the migration notes. The last row is what the lab measured.

| Topic | iptables mode | nftables mode |
|---|---|---|
| Default in Kubernetes 1.37 | Yes | No. A future version will change the default to nftables. |
| Kernel | Not stated in these sources | 5.13 or later |
| Backend choice | Random by default | Random by default |
| Rule lookup | Rules are scanned in order, O(n) | Near-constant lookup ([2025 blog][nftables-blog]) |
| Sync cost | Tuned with `iptables.minSyncPeriod` and `syncPeriod` | Handles changes faster. The gap shows at tens of thousands of Services. |
| NodePort addresses | All local IP addresses by default | Primary addresses by default |
| Firewall-compatibility accept rules | Adds rules that accept inbound traffic on each NodePort | None added for NodePorts |
| Conntrack reset-bug workaround (kernel before 6.1) | Installs the workaround | None installed. Watch `iptables_ct_state_invalid_dropped_packets_total`, and use `--conntrack-tcp-be-liberal` if needed. |
| Lab, this run | `KUBE-SVC` chains, one per Service (step 4) | 0 `KUBE-SVC` chains in `iptables-save`, 193 lines in one `ip kube-proxy` table |

The table cites the [migration notes][virtual-ips-migrating] and the [nftables
blog post][nftables-blog].

The IPVS mode is deprecated since Kubernetes 1.35. The [Kubernetes blog post
of 2026-11-16][ipvs-post] says SIG Network plans to remove it in 1.40. The
[proxy modes page][virtual-ips-ipvs] still says it is disabled by default from
v1.40 and removed in v1.43. The post recommends nftables for IPVS users on
Kubernetes 1.36 or later with kernel 5.13 or later, and iptables otherwise.
The switch is `mode: ipvs` to `mode: nftables` in the kube-proxy ConfigMap,
then a restart of the kube-proxy Pods. The subsection [The IPVS timeline,
reconciled](#the-ipvs-timeline-reconciled) below reconciles the two dates.

### Steps 19 to 22: the same Service without kube-proxy, on Cilium

Run step 18 first: it checks the host before this cluster exists, and it
counts nonzero once Cilium is installed. It is under "Steps 18, 23 and 24"
further down.

#### Step 19: the cluster and the Cilium install

This cluster, `p02-07-c`, has one node, no default CNI and no kube-proxy. Its
kind config sets `networking.disableDefaultCNI` and `networking.kubeProxyMode`
to `none` ([kind configuration][kind-config]). Without a CNI the node stays
NotReady, and no kube-proxy Pod starts.

```bash
kind create cluster --config kind-p02-07-c.yaml
```

<!-- gate: output -->
```text
Creating cluster "p02-07-c" ...
Set kubectl context to "kind-p02-07-c"
kubectl context: kind-p02-07-c
```

```bash
kubectl get nodes
echo "kube-proxy Pods: $(kubectl -n kube-system get pods -l k8s-app=kube-proxy --no-headers 2>/dev/null | wc -l)"
```

<!-- gate: output -->
```text
NAME                     STATUS     ROLES           AGE   VERSION
p02-07-c-control-plane   NotReady   control-plane   3s    v1.37.0
kube-proxy Pods: 0
```

The install follows the kind install in [12.10][ch-12-10], which covers the
chart, its digest check and the kind setup. Read that chapter for those steps.
This chapter changes only these values:

- `kubeProxyReplacement=true`, so the agent does the Service work that
  kube-proxy did.
- `k8sServiceHost` set to the control-plane container name, and
  `k8sServicePort=6443`, so the agent reaches the API server directly. The
  Cilium docs describe these two values for kube-proxy-free installs
  ([kube-proxy-free][cilium-kpr]).
- `hubble.enabled=false` and `envoy.enabled=false`. Hubble is off, and the
  cilium-envoy DaemonSet is not created.
- `operator.replicas=1`, for a one-node cluster.
- `ipam.mode=kubernetes`.
- `image.pullPolicy=IfNotPresent`.

Render the chart first and list the images it pins. `$CP` is the control-plane
container name.

```bash
helm template cilium cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set k8sServiceHost=$CP --set k8sServicePort=6443 --set ipam.mode=kubernetes | grep -o 'image: "[^"]*"' | sed 's/@sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/@sha256:\1.../' | sort -u
```

<!-- gate: output -->
```text
image: "quay.io/cilium/cilium:v1.20.5@sha256:aa72499f075a..."
image: "quay.io/cilium/operator-generic:v1.20.5@sha256:c6e7de6665aa..."
```

The render has two images, the agent and the operator, both pinned by digest.
There is no cilium-envoy image, because envoy is off.

```bash
helm install cilium cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=$CP --set k8sServicePort=6443 --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 2>&1 | head -3
```

<!-- gate: output -->
```text
NAME: cilium
LAST DEPLOYED: Fri Dec 11 22:27:16 2026
NAMESPACE: kube-system
```

Cilium runs in `kube-system`, as in [12.10][ch-12-10]. The cluster's Pod
Security default exempts that namespace
([00.07](../00-foundations/07-local-cluster-setup.md)), so this chapter adds
no privileged namespace and no entry to the exceptions registry.

That exemption is what lets the agent run, and the chart shows why. Rendered
with the values above, the chart sets `privileged: true` once, on the init
container `mount-bpf-fs`, which mounts the BPF filesystem. The agent container
is not privileged, but its Pod uses `hostNetwork`, an Unconfined seccomp
profile, and adds capabilities such as `NET_ADMIN` and `SYS_ADMIN`. None of
that would pass `restricted`. This check is not in the transcript, so you can
repeat it with the same render command as above:

```bash
helm template cilium cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set k8sServiceHost=$CP --set k8sServicePort=6443 --set ipam.mode=kubernetes | grep -n 'privileged: true\|hostNetwork\|NET_ADMIN'
```

Wait for the agent, the operator, the node and CoreDNS.

```bash
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl -n kube-system get pods --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
Waiting for daemon set spec update to be observed...
Waiting for daemon set "cilium" rollout to finish: 0 out of 1 new pods have been updated...
Waiting for daemon set "cilium" rollout to finish: 0 of 1 updated pods are available...
daemon set "cilium" successfully rolled out
deployment "cilium-operator" successfully rolled out
node/p02-07-c-control-plane condition met
Waiting for deployment "coredns" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "coredns" rollout to finish: 1 of 2 updated replicas are available...
deployment "coredns" successfully rolled out
cilium-kzn76 1/1 Running
cilium-operator-5fd6558c7b-5zjq7 1/1 Running
coredns-559f6c778d-mpnlt 1/1 Running
coredns-559f6c778d-q22wt 1/1 Running
etcd-p02-07-c-control-plane 1/1 Running
kube-apiserver-p02-07-c-control-plane 1/1 Running
kube-controller-manager-p02-07-c-control-plane 1/1 Running
kube-scheduler-p02-07-c-control-plane 1/1 Running
```

The last eight lines are the Pod list. The one cilium Pod and the operator
are running, and the node is Ready.

#### Step 20: the agent runs in kube-proxy replacement mode

Check the agent. `--brief` prints one word when the agent is healthy.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'KubeProxyReplacement|Hubble|Cilium:'
```

<!-- gate: output -->
```text
OK
KubeProxyReplacement:    True   [eth0    172.18.0.2 fc00:f853:ccd:e793::2 fe80::4cc2:84ff:fe77:c2f1 (Direct Routing)]
Cilium:                  Ok   1.20.5 (v1.20.5-15012141)
Hubble:                  Disabled        Metrics: Disabled
```

`KubeProxyReplacement` is `True`, so the agent serves Services in place of
kube-proxy. Hubble is disabled. The Cilium kind page requires the node to use
its own cgroup namespace, so that socket load balancing works. Compare the host
and the node.

```bash
echo "host cgroup namespace:  $(readlink /proc/self/ns/cgroup)"
echo "node cgroup namespace:  $(docker exec $CP readlink /proc/self/ns/cgroup)"
```

<!-- gate: output -->
```text
host cgroup namespace:  cgroup:[4026531835]
node cgroup namespace:  cgroup:[4026532315]
```

The numbers differ, so the node has its own cgroup namespace.

#### Step 21: the same Services, now served from BPF maps

Apply the same `app.yaml`:

```bash
kubectl apply -f app.yaml | sed -E 's/ (created|configured)$//' | sort | tr '\n' ' '; echo
```

<!-- gate: output -->
```text
deployment.apps/probe-cp deployment.apps/probe-wk deployment.apps/web namespace/p02-07-app networkpolicy.networking.k8s.io/allow-web networkpolicy.networking.k8s.io/default-deny-ingress service/web service/web-lb service/web-local service/web-np service/web-udp serviceaccount/probe serviceaccount/web 
```

```bash
kubectl -n p02-07-app get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,NODE:.spec.nodeName,IP:.status.podIP
```

<!-- gate: output -->
```text
NAME                        READY   NODE                     IP
probe-cp-5ff4b6dc5f-t7966   true    p02-07-c-control-plane   10.244.0.252
probe-wk-754457f65b-kcts7   true    p02-07-c-control-plane   10.244.0.21
web-56cbdc45ff-4n4g6        true    p02-07-c-control-plane   10.244.0.22
web-56cbdc45ff-dvt92        true    p02-07-c-control-plane   10.244.0.30
web-56cbdc45ff-mwpmg        true    p02-07-c-control-plane   10.244.0.213
```

Then patch the LoadBalancer status as before, and send the same 30 requests.

```bash
kubectl -n p02-07-app patch svc web-lb --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"192.0.2.10"}]}}}'
```

<!-- gate: output -->
```text
service/web-lb patched
```

```bash
kubectl -n p02-07-app exec deploy/probe-wk -- sh -c 'for i in $(seq 1 30); do curl -s -m 3 http://web/hostname; echo; done' | sort | uniq -c
```

<!-- gate: output -->
```text
      8 web-56cbdc45ff-4n4g6
     13 web-56cbdc45ff-dvt92
      9 web-56cbdc45ff-mwpmg
```

All five Pods are on this one node, and the requests still reach all three
backends. The path is different from the nftables cluster, though. The next
commands show where the Service lives.

The agent holds the ClusterIP as a Service with its backends. `$CIP` is the
ClusterIP of the `web` Service.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | grep -A2 " $CIP:80/TCP"
```

<!-- gate: output -->
```text
5    10.96.51.240:80/TCP      ClusterIP      1 => 10.244.0.22:8080/TCP (active)    
                                             2 => 10.244.0.30:8080/TCP (active)    
                                             3 => 10.244.0.213:8080/TCP (active)   
```

The same Service appears as load-balancer entries in BPF maps. The header
names the columns: the service address, then the backend address with its
`REVNAT_ID` and its `SLOT`. The number in parentheses after the service
address is the slot. Slot 0 is the `[ClusterIP, non-routable]` row, and each
backend has its own slot. The first number after a backend address is the
reverse NAT ID that maps a reply back to the Service address. It is 5 for
every row of this Service.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list | grep -E "^SERVICE ADDRESS|$CIP:80/TCP" | head -6
```

<!-- gate: output -->
```text
SERVICE ADDRESS              BACKEND ADDRESS (REVNAT_ID) (SLOT)
10.96.51.240:80/TCP (2)      10.244.0.30:8080/TCP (5) (2)                                      
10.96.51.240:80/TCP (0)      0.0.0.0:0 (5) (0) [ClusterIP, non-routable]                       
10.96.51.240:80/TCP (1)      10.244.0.22:8080/TCP (5) (1)                                      
10.96.51.240:80/TCP (3)      10.244.0.213:8080/TCP (5) (3)                                     
```

The NodePort entries use the same format. The `30081` entry is marked
`Local, two-scopes`, because its traffic policy is `Local`. The grep also
matches the LoadBalancer address `192.0.2.10`, but those rows sort after the
NodePort rows, and `head -8` cuts them off, so this run does not show them.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list | grep -E "30080|30081|192.0.2.10" | sort | head -8
```

<!-- gate: output -->
```text
0.0.0.0:30080/TCP (0)        0.0.0.0:0 (7) (0) [NodePort, non-routable]                        
0.0.0.0:30080/TCP (1)        10.244.0.22:8080/TCP (7) (1)                                      
0.0.0.0:30080/TCP (2)        10.244.0.30:8080/TCP (7) (2)                                      
0.0.0.0:30080/TCP (3)        10.244.0.213:8080/TCP (7) (3)                                     
0.0.0.0:30081/TCP (0)        0.0.0.0:0 (10) (0) [NodePort, Local, two-scopes, non-routable]    
0.0.0.0:30081/TCP (1)        10.244.0.22:8080/TCP (10) (1)                                     
0.0.0.0:30081/TCP (2)        10.244.0.30:8080/TCP (10) (2)                                     
0.0.0.0:30081/TCP (3)        10.244.0.213:8080/TCP (10) (3)                                    
```

The `--backends` view lists each backend once, by ID and protocol. The same
backend IP can appear under both TCP and UDP.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list --backends | head -5
```

<!-- gate: output -->
```text
ID   BACKEND ADDRESS (REVNAT_ID) (SLOT)
10   TCP://10.244.0.22    
3    TCP://10.244.0.216   
11   UDP://10.244.0.22    
5    UDP://10.244.0.216   
```

#### Step 21b: no packet is addressed to the ClusterIP

This step checks where the connection goes. The capture runs in the
node's network namespace, with the filter `tcp port 8080 or host $CIP`. The
filter catches any packet to the backend port, and any packet to the ClusterIP.

```bash
docker run --rm --net container:$CP --cap-drop ALL --cap-add NET_RAW --cap-add SETUID --cap-add SETGID $NETSHOOT tcpdump -Z root -nn -l -i any -c 3 "tcp port 8080 or host $CIP" > cap-cilium.txt 2>&1 &
for i in $(seq 1 40); do grep -q listening cap-cilium.txt && break; sleep 0.5; done
kubectl -n p02-07-app exec deploy/probe-wk -- curl -s -m 5 -o /dev/null http://web/hostname
wait
grep -v -E 'listening|packets? (captured|received|dropped)|dropped by kernel|dropped privs|romiscuous' cap-cilium.txt | sed -E 's/^[0-9:.]+ //' | cut -c1-120
```

<!-- gate: output -->
```text
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
lxc9312e6d90fff In  IP 10.244.0.21.56316 > 10.244.0.22.8080: Flags [S], seq 2454273077, win 64860, options [mss 1410,sac
lxc3bb33ea3e461 Out IP 10.244.0.21.56316 > 10.244.0.22.8080: Flags [S], seq 2454273077, win 64860, options [mss 1410,sac
lxc3bb33ea3e461 In  IP 10.244.0.22.8080 > 10.244.0.21.56316: Flags [S.], seq 313063971, ack 2454273078, win 64308, optio
```

The capture shows the client Pod connecting straight to the backend Pod IP on
port 8080. No packet carries the ClusterIP. Socket load balancing rewrites the
destination when the process calls `connect()`, so the packets already carry
the backend address. The ClusterIP capture in step 9c shows the other case,
where the Pod sends to the ClusterIP and the packets carry that address until
the node rewrites them.

#### Step 22: no kube-proxy rules on the node

Check that the node has no kube-proxy at all.

```bash
echo "KUBE-SVC chains in iptables-save: $(docker exec $CP iptables-save | grep -c KUBE-SVC)"
echo "kube-proxy table in nft:          $(docker exec $CP nft list tables | grep -c kube-proxy)"
docker exec $CP crictl ps -q --name kube-proxy | wc -l
```

<!-- gate: output -->
```text
KUBE-SVC chains in iptables-save: 0
kube-proxy table in nft:          0
0
```

No `KUBE-SVC` chain, no kube-proxy nftables table, and no kube-proxy container.
Cilium does the Service work alone.

The node's memory cost is the next check. The first command shows the node
container. The second shows memory pressure, which stays at zero over each
window.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p02-07-')
```

<!-- gate: output -->
```text
NAME                     MEM USAGE / LIMIT
p02-07-c-control-plane   1.024GiB / 15.61GiB
```

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=1158
full avg10=0.00 avg60=0.00 avg300=0.00 total=913
```

The node uses 1.024GiB of the 15.61GiB limit. To see what that memory is
spent on, list the containers that matter here.

```bash
docker exec $CP crictl stats --output table 2>/dev/null | awk 'NR==1 || /cilium|etcd|apiserver|coredns/' | cut -c1-110
```

<!-- gate: output -->
```text
CONTAINER           NAME                      CPU %               MEM                 DISK             
365ce0644b5b9       cilium-agent              1.52                246.2MB             167.9kB             41  
3dc56134509dd       cilium-operator           0.35                47.53MB             90.11kB             25  
43ecca15c7b2b       kube-apiserver            2.43                315.7MB             61.44kB             17  
6ab9cc6cd65c1       etcd                      1.63                45.34MB             28.67kB             10  
aeab0517b0340       coredns                   0.09                11.9MB              45.06kB             13  
d60e80f7dfbe2       coredns                   0.10                11.82MB             45.06kB             13  
```

The Cilium agent uses 246.2MB, which is less than the API server's 315.7MB on
the same node.

### Steps 18, 23 and 24: what the host keeps after Cilium is gone

Cilium attaches eBPF programs to cgroups and creates network devices. Those
live in the host kernel, and nodes share that kernel. So the check counts them
on the host before the cluster exists (step 18), while it runs (step 23), and
after the cluster is deleted (step 24). The `bpftool` commands need root, so
they use `sudo -n`, which fails without a prompt when root is not available.
Each count hides that failure: with `2>/dev/null | grep -c`, a missing
`bpftool` or a `sudo` that wants a password prints 0, the same as a clean
host. So the script checks `sudo -n bpftool cgroup tree` before it makes any
cluster, and stops with exit status 2 if it fails.

#### Step 18: before the cluster

Before the cluster, the host has no Cilium programs and no Cilium devices.

```bash
echo "Cilium socket programs attached to a cgroup on the host: $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_')"
echo "Cilium network devices on the host: $(ip -br link | grep -cE 'cilium|lxc')"
```

<!-- gate: output -->
```text
Cilium socket programs attached to a cgroup on the host: 0
Cilium network devices on the host: 0
```

#### Step 23: while the cluster runs

While the cluster runs, the node's cgroup carries at least these eight Cilium
socket programs. The command prints only the eight lines after the cgroup's
path line (`grep -A8`), so eight is the size of that window, not a count of
everything attached.

```bash
sudo -n bpftool cgroup tree 2>/dev/null | grep -A8 "docker-$CID" | grep -E 'cil_' | awk '{print $2, $NF}' | sort | uniq -c
```

<!-- gate: output -->
```text
      1 cgroup_inet4_connect cil_sock4_connect
      1 cgroup_inet4_getpeername cil_sock4_getpeername
      1 cgroup_inet4_post_bind cil_sock4_post_bind
      1 cgroup_inet6_connect cil_sock6_connect
      1 cgroup_inet6_getpeername cil_sock6_getpeername
      1 cgroup_inet6_post_bind cil_sock6_post_bind
      1 cgroup_inet_sock_release cil_sock_release
      1 cgroup_udp4_sendmsg cil_sock4_sendmsg
```

These are the socket hooks for `connect4` and `connect6`, `getpeername4` and
`getpeername6`, `post_bind4` and `post_bind6`, `sock_release`, and `sendmsg4`.
The script sets `CID=$(docker inspect -f '{{.Id}}' $CP)` just before step 23:
the full 64-character ID of the node container, which the cgroup path
`docker-<id>.scope` carries. The [bpftool cgroup page][bpftool-cgroup] documents the tree output.
The zeros in step 24 mean something only because step 23 printed Cilium
programs: the same kind of `bpftool cgroup tree` read, run the same way, saw
them while the cluster existed, and the step 24 counts have no `-A8` window.

#### Step 24: delete the cluster, then check again

After the delete, the checks look at the same places again.

```bash
kind delete cluster --name p02-07-c 2>&1 | grep -E 'Deleted|Deleting'
```

<!-- gate: output -->
```text
Deleting cluster "p02-07-c" ...
Deleted nodes: ["p02-07-c-control-plane"]
```

```bash
echo "programs under the old node's cgroup:                 $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c "docker-$CID")"
echo "Cilium socket programs attached on the host:          $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_')"
echo "Cilium network devices on the host:                   $(ip -br link | grep -cE 'cilium|lxc')"
echo "node containers left:                                 $(docker ps -a --format '{{.Names}}' | grep -c '^p02-07-')"
```

<!-- gate: output -->
```text
programs under the old node's cgroup:                 0
Cilium socket programs attached on the host:          0
Cilium network devices on the host:                   0
node containers left:                                 0
```

```bash
for c in p02-07-i p02-07-n p02-07-c; do kind get clusters 2>/dev/null | grep -x $c; done; echo "clusters of this lab left: $(kind get clusters 2>/dev/null | grep -c '^p02-07-')"
```

<!-- gate: output -->
```text
clusters of this lab left: 0
```

Every count is back to zero: no programs under the old node's cgroup, no
Cilium programs on the host, no Cilium devices, no node containers, and no
clusters from this lab.

Stale programs matter. Kind nodes share the host kernel. The [Cilium kind
page][cilium-kind-trouble] warns that leftover eBPF programs can send
API-server requests to a control-plane container that no longer exists.
Overlapping programs on the parent cgroup can crash the agent. Recreating the
cluster detaches them. So the rule for this chapter is simple: recreate a
cluster, and never reuse one that ran Cilium.

These checks show a clean delete in this run on the lab runner. They do not
show what happens after a crash that leaves the node's cgroup behind. The Cilium
kind page covers that recovery. This chapter cites it and does not run it.

## Cited, not run

The lab did not run these. Each bullet says why, and names the source the
chapter relies on.

- **Conntrack table exhaustion.** Not run, because the limit
  (`nf_conntrack_max`) is global and cannot be lowered per node, so reaching
  it means a very large flood, and that flood competes for the hash chains and
  the memory that every kind node and the host share. The count and the drop
  are per network namespace, so a full table would hit the flooded node's own
  new flows. Sources: the kernel's [nf_conntrack sysctl
  page][ct-sysctl], the [NVIDIA knowledge base article][nvidia-table-full] on
  the `table full, dropping packet` log line, and the kernel source cited in
  step 8
  (`__nf_conntrack_alloc` and `early_drop` in `nf_conntrack_core.c`).
- **The IPVS backend and `ipvsadm`.** Not run. The backend is deprecated, and
  the lab covers the two modes that remain. Sources: the [ipvs removal
  post][ipvs-post] and the [proxy-mode-ipvs section][virtual-ips-ipvs].
  Neither mentions `ipvsadm` output, so none is shown.
- **A NodePort on localhost in nftables mode.** Step 16a shows that it is
  refused by default. Turning it on takes the alpha gate
  `KubeProxyNFTablesLocalhostNodePorts` and `--nodeport-addresses` set to
  `primary,localhost`. Neither was run. Source: the
  [migration section][virtual-ips-migrating].
- **Terminating endpoints on a node that has only terminating endpoints.** The
  `ProxyTerminatingEndpoints` behaviour, stable since 1.28, was not run. The
  lab's rollout kept ready endpoints throughout. Source:
  [traffic to terminating endpoints][virtual-ips-terminating].
- **`trafficDistribution` with `PreferSameNode` or `PreferSameZone`.**
  Not run in this lab. Run in
  [02.02 step 6i](02-services.md#step-6i-trafficdistribution-the-hints-and-where-requests-land).
  Source: the [Service page][traffic-distribution].
- **Overlay MTU (VXLAN, Geneve, WireGuard) and the CNI MTU settings.** Not
  run, because kindnet is routed and the lab has no overlay. Sources:
  [Calico's networking guide][calico-modes] and the
  [Cilium tuning page][cilium-mtu]. The guide's own note is in the
  [production notes of 02.01](01-networking-model.md#production-notes).
- **Calico and flannel installs.** Not run, so the CNI table is sourced from
  documentation. Sources: the [Calico eBPF page][calico-ebpf], the [flannel
  README][flannel-readme] and the [GKE Dataplane V2 page][gke-dpv2].
- **Hubble.** The lab turned it off. Source: the Cilium
  [kube-proxy-free page][cilium-kpr].
- **A real load-balancer controller and a cloud load balancer's health
  checks.** The lab wrote the status of `web-lb` by hand, with the
  documentation address 192.0.2.10. Source: the [external traffic
  policy section][lb-health-check] of the virtual IPs page. The cloud side is
  in [14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md).
- **Cilium outside its tested Kubernetes versions.** The lab ran Cilium 1.20.5
  on Kubernetes 1.37.0, which is an observation and not support. Source: the
  [compatibility page][cilium-compat].
- **Detaching stale BPF programs by hand.** The lab shows only the clean
  deletion. After a crash that leaves the cgroup behind, see the
  [kind troubleshooting section][cilium-kind-trouble] and the
  [bpftool-cgroup manual][bpftool-cgroup].
- **`kubectl debug node/` as the sanctioned privileged capture path.** Not
  run. The captures in step 9 use `docker run` against the kind node
  containers. Source: the [node debugging task][kubectl-node-debug].
- **The lab on the lab host itself.** Every run overflowed to a GitHub-hosted
  runner, because the host held two other labs. No number from a small host is
  claimed anywhere in this chapter.

## How it works under the hood

kube-proxy is a controller, not a packet forwarder. It programs rules that
the kernel runs. Each node runs one kube-proxy Pod, and each one programs its
own node. The kernel does the per-packet work, so a ClusterIP has no
userspace proxy in its path.

### What kube-proxy does on each sync

kube-proxy watches Services and EndpointSlices. EndpointSlices are its source
of truth, so a Pod that becomes ready or starts terminating shows up there
first. When something changes, kube-proxy recomputes the rules for the
affected Services, writes them in the form its mode uses, and applies them to
the node.

It also syncs on a timer, and two settings bound that timer. In iptables mode,
`iptables.minSyncPeriod` (the docs use 1s as an example) sets the shortest gap
between syncs, and `iptables.syncPeriod` (the docs use 30s) sets how often a
full resync happens. The docs say the default minSyncPeriod of 1s works for
most clusters. Both are in the [virtual IPs page][virtual-ips-tuning].

kube-proxy reports on its own work at its metrics port, 10249 on the worker.
Step 6d read the counters for full and partial syncs. The full-sync counter is
`kubeproxy_sync_full_proxy_rules_duration_seconds` and the partial one is
`kubeproxy_sync_partial_proxy_rules_duration_seconds`. After the endpoint
churn of step 6, the IPv4 counts were one full sync and 29 partial syncs. The
same port serves `/proxyMode`, which step 1 used to confirm the mode that
kube-proxy runs.

The health endpoints are on a different port. The proxy's own health check is
on port 10256 by default, and `/livez` is the recommended liveness path. A
Local Service also gets its own `healthCheckNodePort`, which a load balancer
probes to learn whether this node has a local endpoint (step 7a). See the
[external traffic policy section][lb-health-check].

### One rewrite per flow

The NAT table is consulted for the first packet of a connection. Later packets
of that connection match the conntrack entry that the first packet created,
so they skip the rules. In iptables mode, the first packet to a ClusterIP and
port goes through a chain of jumps:

1. A jump from PREROUTING, OUTPUT or POSTROUTING lands in `KUBE-SERVICES`.
2. `KUBE-SERVICES` jumps to a `KUBE-SVC-<hash>` chain for the Service.
3. The `KUBE-SVC` chain picks one endpoint at random and jumps to its
   `KUBE-SEP-<hash>` chain.
4. The `KUBE-SEP` chain DNATs the packet to the endpoint's Pod IP and port.

Step 4 showed that structure. The first rule of a `KUBE-SVC` chain matches a
packet whose source is outside the Pod CIDR and jumps to `KUBE-MARK-MASQ`.
That target marks the packet so that a later rule masquerades it. A client
inside the Pod CIDR is not marked, so the backend sees the Pod's own IP. In
nftables mode the first rule of the `services` chain does the same job: it
sets the mark `0x00004000` on ClusterIP traffic from outside the Pod CIDR
(step 15).

Conntrack records the DNAT for the flow. A reply from the backend matches
that entry, and conntrack rewrites the source back to the Service address, so
the client never sees the Pod IP. That is the reverse NAT. The result is one
rule evaluation per flow, not one per packet.

In nftables mode the shape is different. For a Service without session
affinity that has two or more endpoints, the Service chain does the DNAT with
one rule and a map, and there are no per-endpoint chains. The lab's dump showed
a rule of the form `meta l4proto tcp dnat ip to numgen random mod N map`, and
the chain names carry the Service's namespace, name, protocol and port. Two
cases differ, from the v1.37.0 source of [`proxier.go`][nft-proxier]: a
Service with one endpoint gets a plain `dnat to IP:PORT` rule with no map
(`writeServiceToEndpointDNATs`), and a Service with `sessionAffinity: ClientIP`
gets per-endpoint chains named `endpoint-<hash>-...`, an affinity set and a
`numgen` vmap of `goto` verdicts (`writeServiceToEndpointJumps`). The lab did
not run session affinity. The per-flow behaviour is the same: the first packet
is translated, and conntrack carries the rest.

### Why random, and not smarter

kube-proxy picks a backend at random, and the iptables and nftables modes do
the same by default. The two modes encode that choice differently: iptables as
a chain of `statistic` rules with a probability each (step 4), nftables as
a `numgen random` index into a map (step 15). The ipvs removal post explains
why a smarter choice does not help: IPVS schedulers other than random do not
help in kube-proxy, because the kube-proxy Pods on different nodes do not share
scheduler state. See the [post][ipvs-post].

The cost of the iptables mode grows with the number of Services. The rules are
scanned in order, so lookups are linear. The [nftables blog post of
2025-02-28][nftables-blog] explains the difference from the nftables lookup,
which stays close to constant. The difference shows at tens of thousands of
Services, not at the size most clusters run.

### The IPVS timeline, reconciled

Two sources give different dates for the IPVS removal, so this subsection
states both, with the date of each.

- The nftables backend was introduced in Kubernetes 1.29 and became GA in
  1.33. The [ipvs removal post][ipvs-post] gives both dates.
- The ipvs backend was deprecated as of Kubernetes 1.35. The docs page and the
  post agree on this.
- The post, dated 2026-11-16 and written by Dan Winship, says SIG Network
  plans to remove ipvs in Kubernetes 1.40.
- The kube-proxy docs page, checked on 2026-12-12, still says ipvs is disabled
  by default from v1.40, behind the `KubeProxyIPVS` feature gate, and fully
  removed in v1.43.

The post is the newer statement, and it comes from the people who plan the
removal. The docs page and the KEP agree with each other, and
[02.02](02-services.md) and [00.05](../00-foundations/05-node-components.md)
follow them: default off from v1.40, removed in v1.43. This chapter gives both
dates and plans around the earlier one, because both sources agree that ipvs
stops being usable by default in v1.40. The page was not updated for the
post's date on 2026-12-12. Check the [virtual IPs page][virtual-ips-ipvs]
again before you plan a date, because the page may change.

### Migrating off ipvs

The post's advice is to move to nftables when the cluster runs Kubernetes 1.36
or later and the kernel is 5.13 or later. Otherwise, move to iptables. The
performance and scaling fixes that landed in nftables from 1.33 were not
backported before 1.36, which is why the version matters.

The switch itself is small. In a cluster deployed with kubeadm, change
`mode: ipvs` to `mode: nftables` in the kube-proxy ConfigMap in `kube-system`,
then restart the kube-proxy Pods so they pick it up. If the ConfigMap sets
other ipvs-specific options, change those to their nftables equivalents too.
Three things change with the mode:

- NodePorts answer only on the node's primary addresses by default. Any client
  that reached a NodePort on another address must change.
- kube-proxy adds no firewall-compatibility accept rules for NodePorts.
- A NodePort on localhost needs the alpha feature gate and
  `--nodeport-addresses` set to `primary,localhost`, covered in
  [Cited, not run](#cited-not-run).

The [kube-proxy configuration reference][kube-proxy-config] lists the fields.
The post gives the reasons for the removal: the kernel IPVS API is a poor
match for the Services API, the backend never covered every edge case, and it
still falls back to iptables for part of its work. That last point matters
because Red Hat plans to remove the iptables API from RHEL, which would take
the ipvs backend away from Kubernetes users there too.

### Socket load balancing and BPF maps

Cilium replaces kube-proxy with BPF programs and maps. In the lab, the same
Services were served from those maps (step 21), and no kube-proxy rules were on
the node (step 22). The load-balancing state is in the maps, and you read it
with `cilium-dbg bpf lb list`. Its flags show each part: `--frontends` for the
Service addresses, `--backends` for the endpoints, and `--revnat` for the
reverse-NAT entries that map a reply back to the Service address.

With socket load balancing, the program runs when the Pod calls `connect()`.
It rewrites the destination to a backend address before any packet is built.
So no packet on the wire is addressed to the ClusterIP. Step 21b checked this
with a capture on the node.

The programs attach to cgroups, and cgroups belong to the kernel. On a host
that runs several nodes, such as kind, every node container shares the host
kernel. A program attached on a parent cgroup reaches all of them. Stale
programs can route API-server requests to a node container that no longer
exists, and overlapping programs on the parent cgroup can crash the agent.
Socket load balancing needs cgroup v2. Check the programs with
`bpftool cgroup tree`, which lists the BPF programs attached to each cgroup
(steps 18, 23 and 24).

### Choosing a CNI

The four CNIs below each take a different route to Services and to policy.
The table lists what the docs say. It does not rank them. Only kindnet and
Cilium ran in the lab.

| CNI | What it provides | Services and policy |
|---|---|---|
| kindnet | The default CNI of kind. It routes Pod traffic between nodes and uses no tunnel ([02.01](01-networking-model.md#plugin-landscape-overlay-vs-routed-vs-ebpf)). | kube-proxy handles Services, in the mode the kind config sets. It enforces NetworkPolicy, which the default-deny policy in [02.06](06-network-policies.md) relies on. |
| Cilium | An eBPF dataplane. GKE Dataplane V2 is built on Cilium, and the legacy GKE dataplane uses Calico. | `kubeProxyReplacement=true` replaces kube-proxy. Helm defaults the value to false, and `true` makes the agent stop if the kernel lacks support. |
| Calico | A VXLAN or IP-in-IP overlay, or BGP without an overlay. An overlay lowers the maximum inner packet size. | kube-proxy handles Services unless the optional eBPF dataplane replaces it. |
| flannel | Layer-3 connectivity between nodes, with VXLAN and other backends. | `flanneld` does not enforce NetworkPolicy. The Helm chart's `netpol.enabled` turns on the SIG network policy controller. A third-party controller also works. |

Sources, in the order of the rows:

- kind: [kind configuration][kind-config]
  for `kubeProxyMode`. The kindnet NetworkPolicy point comes from the lab's
  cluster setup in [00.07](../00-foundations/07-local-cluster-setup.md).
- Cilium: [kube-proxy-free install][cilium-kpr]
  and the [GKE Dataplane V2 page][gke-dpv2].
- Calico: [networking guide][calico-modes]
  and the [eBPF data plane page][calico-ebpf].
- flannel: [flannel README][flannel-readme].

## Production notes

> **In production:** set the kube-proxy `mode` explicitly. With no mode set,
> kube-proxy uses the recommended default, which is iptables in Kubernetes
> 1.37. A future version changes that default to nftables, so a cluster that
> relies on the default changes its data path on upgrade. Set it in the
> ConfigMap and record it with the cluster.

> **In production:** nftables mode needs kernel 5.13 or later. It also changes
> where NodePorts answer: only on the node's primary addresses by default.
> Test every NodePort client on the new mode before you switch, and do not
> assume that a NodePort on localhost still works.

> **In production:** a load balancer in front of a Local Service should probe
> that Service's `healthCheckNodePort`. The check returns 200 only when the node
> has a local endpoint, so a balancer that probes it stops sending traffic to
> nodes with none. The proxy's own health port, 10256 by default, serves
> `/healthz`, a readiness check that returns 503 while the node is being
> deleted. Use `/livez` for liveness.

> **In production:** conntrack is a finite table, and a full table drops new
> flows. Size it with `conntrack.maxPerCore` and `min` in the
> KubeProxyConfiguration. A `maxPerCore` of 0 leaves the kernel limit alone
> and ignores `min`. Alert on `nf_conntrack_count` against `nf_conntrack_max`,
> and on the `insert_failed` and `drop` counters that `conntrack -S` reports.
> A rising `insert_failed` with a count far below the limit is not a full
> table (step 8). The kernel log line `nf_conntrack: table full, dropping
> packet` means the table has already dropped packets, so the alert must fire
> before it. In a non-initial network namespace, which is where a container's
> or a kind node's table lives, the line reads `nf_conntrack: table full in
> netns N, dropping packet`. The count and the drop are per namespace, and the
> limit is global.

> **In production:** a Local traffic policy drops traffic on any node that has
> no local endpoint. Spread the Pods across the nodes that receive traffic,
> for example with topology spread constraints, before you set
> `externalTrafficPolicy: Local` or `internalTrafficPolicy: Local`. Scheduling
> constraints are in [04.02](../04-scheduling/02-affinity-taints-topology.md).

> **In production:** an overlay lowers the usable payload. If the Pod MTU is not
> lowered to match, small requests work and large ones hang, and a ping at a
> small size still succeeds. Step 10 made exactly that failure. Set the Pod MTU
> to match the overlay, find the working size with `ping -M do`, and clamp the
> TCP MSS at the node only as a stop-gap. The guide's note on overlays is in the
> [production notes of 02.01](01-networking-model.md#production-notes).

> **In production:** do not debug a Cilium cluster with `iptables-save`. With
> kube-proxy replaced, no `KUBE-SVC` rules exist, so that count is zero and
> proves nothing about the Services. The Cilium docs say so in the
> [kube-proxy-free page][cilium-kpr],
> and the upstream Service debugging page says that the later steps do not
> apply to a cluster without kube-proxy. Use `cilium-dbg bpf lb list` instead.

> **In production:** decide who may hold `NET_RAW`. A debug container that
> asks for it is refused in a namespace at `restricted`, which allows only
> `NET_BIND_SERVICE` to be added back. The `kubectl debug --profile=netadmin`
> profile adds `NET_ADMIN` and `NET_RAW`, so it is refused there too (step
> 9a). If a team needs captures, give the capture work its own namespace at
> the lowest level that allows it, and record that namespace in the exceptions
> registry with a reason and an expiry, as [05.02][ch-05-02-exceptions]
> describes, instead of loosening the namespace of the workload. For a capture
> on a node, `kubectl debug node/NAME` with a profile is the sanctioned path,
> and it needs node access, which is a decision to make before an incident.

> **In production:** kind nodes share the host kernel, and a Cilium socket
> load balancer can leave programs on the host after the cluster is gone. Delete
> the cluster, then check the host for Cilium programs and devices before you
> create another. If any remain, recreate the cluster rather than reusing it.

## Quick Reference

Read-only commands. `$WK` is the node's container name, and `$CP` is the
control-plane node's container name.

Check the kube-proxy mode:

```bash
docker exec $WK curl -s localhost:10249/proxyMode; echo
```

List the NAT rules that jump into the Service chains:

```bash
docker exec $WK iptables-save -t nat | grep -E '^-A (PREROUTING|OUTPUT|POSTROUTING) .*-j KUBE-'
```

Count the `KUBE-SVC` chains. Use this to confirm that a cluster without
kube-proxy has none:

```bash
echo "KUBE-SVC chains in iptables-save: $(docker exec $WK iptables-save | grep -c KUBE-SVC)"
```

Read the nftables Service chain and the Service address map. The first command
dumps the chain, and the second dumps the map with a filter:

```bash
docker exec $WK nft list chain ip kube-proxy services
docker exec $WK nft list map ip kube-proxy service-ips | grep -E 'type|comment|web/tcp|web-np/tcp'
```

Read the endpoint conditions for a Service:

```bash
kubectl -n p02-07-app get endpointslice -l kubernetes.io/service-name=web -o 'custom-columns=NAME:.metadata.name,MANAGED-BY:.metadata.labels.endpointslice\.kubernetes\.io/managed-by,TYPE:.addressType,PORT:.ports[0].port,READY:.endpoints[*].conditions.ready,SERVING:.endpoints[*].conditions.serving,TERMINATING:.endpoints[*].conditions.terminating'
```

Read the conntrack counters for the node, and the first lines of the stats:

```bash
docker exec $CP conntrack -S | head -2
```

Read the load-balancing state in Cilium's kube-proxy replacement:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list | grep -E "^SERVICE ADDRESS|$CIP:80/TCP" | head -6
```

Count the Cilium socket programs on the host:

```bash
echo "Cilium socket programs attached to a cgroup on the host: $(sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_')"
```

A Service that uses a Local traffic policy. The Service has no pod fields, so
the baseline does not apply to it. It has no secret or privilege to set:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: catalog
  namespace: bookstore
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local
  selector:
    app: catalog
  ports:
    - name: http
      port: 80
      targetPort: 8080
      protocol: TCP
```

Kubernetes allocates `healthCheckNodePort` for a Local LoadBalancer Service
when you leave it out, as the [source IP tutorial][source-ip-tutorial] shows,
so the manifest does not name one. Read the value from the Service after it is
created, and point the load balancer's health check at it.

A kind config fragment that sets the kube-proxy mode. Merge it into your
existing `Cluster` config; it is not a complete file on its own:

```yaml
networking:
  kubeProxyMode: nftables
```

Five checks, in order, before you blame the data path:

1. Confirm the mode on the node, with `proxyMode` on port 10249.
2. Read the EndpointSlice conditions for the Service.
3. Read the rules for the Service from the mode you set, not from another one.
4. Read the conntrack counters, and the insert and drop counters.
5. Measure the path MTU with DF set before you change the overlay.

## Test your understanding

1. **A ClusterIP packet from a Pod goes through which chains, and what makes
   the endpoint choice random?**
    <details><summary>Show answer</summary>

    In iptables mode the first packet goes through `KUBE-SERVICES`, then a
    `KUBE-SVC-<hash>` chain for the Service, then a `KUBE-SEP-<hash>` chain for
    the chosen endpoint, which DNATs it to the Pod IP and port. The `KUBE-SVC`
    chain picks the endpoint at random, with `statistic` rules whose
    probabilities are one third, then one half, then the unconditional last
    rule (step 4). Each node's kube-proxy makes its own choice, because the
    kube-proxy Pods on different nodes do not share state. Conntrack holds the
    result, so later packets of the flow skip the rules.

    </details>

2. **An endpoint shows `ready=false`, `serving=true`, `terminating=true`. When
   may kube-proxy use it?**
    <details><summary>Show answer</summary>

    `ready` is a shortcut for serving and not terminating, so this endpoint is
    not ready because it is terminating. kube-proxy normally ignores terminating
    endpoints. It may use a serving and terminating endpoint only when no
    ready endpoint exists. With a Local traffic policy and only terminating
    local endpoints, kube-proxy uses them, so a node can drain its traffic. The
    condition is set by the EndpointSlice, and kube-proxy reads it there.

    </details>

3. **A Local NodePort returns nothing on one node and 200 on another. What
   happened?**
    <details><summary>Show answer</summary>

    With `externalTrafficPolicy: Local`, the node that gets the request must
    have a ready endpoint of its own. If it has none, the packets are dropped,
    which is why the request returns nothing. The other node has a local
    endpoint, so it answers 200. The lab ran this deliberately (step 7a). The
    health check port of the Service answered 503 on the node with no endpoint
    and 200 on the other, and that is what a load balancer reads to stop
    sending traffic to the empty node. The fix is to spread the endpoints
    across the nodes that receive traffic, not to switch the policy to `Cluster`
    without knowing why you need the client IP.

    </details>

4. **`insert_failed` rises on a node, and a teammate wants to fill the table
   on kind to reproduce it. What does `insert_failed` tell you, what do you
   read next, and why not do it on kind?**
    <details><summary>Show answer</summary>

    `insert_failed` counts inserts into the table that failed. In the kernel
    source that is an equal entry already present that the kernel cannot
    resolve, because of a race, or an entry that is already dying, so a full
    table is only one possible cause. A too-long hash chain counts under
    `chaintoolong`, and on some kernel versions under `insert_failed` as well.
    Read `nf_conntrack_count` against `nf_conntrack_max`, then `drop` and
    `early_drop` in `conntrack -S`, and the kernel log for `table full`. Do not
    reproduce it on kind. The limit is global and cannot be lowered per node,
    and a flood competes for the hash and memory that all nodes share, so it
    is a large and risky test. The count and the drops are per network
    namespace, so the flooded node would lose its own new flows. The lab read
    the counters in step 8 and left the table alone.

    </details>

5. **Small requests work and large ones hang. Which two commands do you run,
   and which three fixes do you apply, in what order?**
    <details><summary>Show answer</summary>

    Run the small and large requests with a timeout, then run a DF ping sweep to
    find the largest payload that gets a reply. In the lab the small request
    returned 200 and the large one timed out:

    ```bash
    kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'small %{http_code}, %{size_download} bytes\n' http://web/hostname
    kubectl -n p02-07-app exec deploy/probe-cp -- curl -s -m 5 -o /dev/null -w 'large %{http_code}, %{size_download} bytes\n' "http://web/echo?msg=$BIG"; echo "exit=$?"
    ```

    <!-- gate: output -->
    ```text
    small 200, 20 bytes
    large 000, 0 bytes
    command terminated with exit code 28
    exit=28
    ```

    The DF sweep uses `ping -M do` at several sizes. The payloads 1472, 1400
    and 1373 got no reply, and 1372 did. The 1372 line is left out here only to
    keep the answer short. Step 10c shows it in full.

    ```bash
    for s in 1472 1400 1372 1373; do printf 'payload %s: ' $s; kubectl -n p02-07-app exec deploy/probe-wk -- ping -M do -c 1 -W 2 -s $s $CPIP 2>&1 | grep -E 'received|bytes from' | tr '\n' ' '; echo; done
    ```

    <!-- gate: output -->
    ```text
    payload 1472: 1 packets transmitted, 0 received, 100% packet loss, time 0ms
    payload 1400: 1 packets transmitted, 0 received, 100% packet loss, time 0ms
    # ...
    payload 1373: 1 packets transmitted, 0 received, 100% packet loss, time 0ms
    ```

    The fixes, in order of preference. First, make the MTU the same on both
    ends of the path, which is step 10g. Second, let the ICMP "fragmentation
    needed" messages through, so the server learns the path MTU and resends
    smaller segments (step 10f). Third, clamp the MSS of the SYN, which is a
    stop-gap that covers only TCP crossing the node that has the rule (step
    10e). All three worked in the lab. The order is this chapter's judgement,
    not an upstream ranking.

    </details>

6. **Security: why does `restricted` refuse a tcpdump ephemeral container, and
   what is the least-privilege capture path?**
    <details><summary>Show answer</summary>

    `restricted` requires the container to drop ALL capabilities, and it allows
    only `NET_BIND_SERVICE` to be added back. It also requires
    `allowPrivilegeEscalation: false`. A tcpdump debug container needs `NET_RAW`,
    and the debug profile the lab tried adds network privileges, so the API
    refuses the container. The refusal is the control working, not a bug.

    The least-privilege path runs the capture beside the Pod, in the same
    network namespace, from the node. The lab did this with a capture container
    that drops ALL and adds back only what tcpdump needs. It added `NET_RAW`
    with `SETUID` and `SETGID`, so the capture never runs with a broad profile.
    If the team needs a capture Pod in a namespace, record that namespace as an
    exception with a reason and an expiry, as [05.02][ch-05-02-exceptions]
    describes.

    </details>

7. **You deleted a Cilium kind cluster. What do you check on the host?**
    <details><summary>Show answer</summary>

    Check that no Cilium socket programs remain on the host cgroups, that no
    Cilium network devices remain, and that no node containers remain. The lab
    ran these checks after deleting the cluster. All four counts were zero:

    <!-- gate: output -->
    ```text
    programs under the old node's cgroup:                 0
    Cilium socket programs attached on the host:          0
    Cilium network devices on the host:                   0
    node containers left:                                 0
    ```

    The socket-program check matters most, because a stale program can route
    API-server requests to a container that no longer exists. If a count is not
    zero, do not start the next cluster on this host until you know why. The
    Cilium docs say that recreating the cluster and reinstalling detaches stale
    programs.

    </details>

8. **Optional. Which IPVS removal source is newer, and what does it say?**
    <details><summary>Show answer</summary>

    The ipvs removal post, dated 2026-11-16, is the newer statement. It says SIG
    Network plans to remove ipvs in Kubernetes 1.40. The kube-proxy docs page,
    checked on 2026-12-12, still says disabled by default from v1.40 and removed
    in v1.43. Plan around the post's date, and recheck the docs page before you
    commit to a date.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.6: "Service Routing", for
  kube-proxy dataplanes and routing at production scale.
- Lukša, _Kubernetes in Action_ 2e, ch.11: "Exposing Pods with Services".
- Official: <https://kubernetes.io/docs/reference/networking/virtual-ips/>
  (kube-proxy modes and their settings),
  <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>
  (EndpointSlices),
  <https://kubernetes.io/docs/concepts/services-networking/service-traffic-policy/>
  (traffic policies),
  <https://kubernetes.io/docs/tasks/debug/debug-application/debug-service/>
  (Service debugging),
  <https://kubernetes.io/docs/concepts/security/pod-security-standards/>
  (restricted).
- IPVS removal: <https://kubernetes.io/blog/2026/11/16/ipvs-removal/>, and the
  nftables mode post:
  <https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/>.
- kind: <https://kind.sigs.k8s.io/docs/user/configuration/>.
- Cilium: <https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/>
  and <https://docs.cilium.io/en/stable/installation/kind/>.
- Path MTU: <https://www.rfc-editor.org/rfc/rfc1191> and
  <https://www.rfc-editor.org/rfc/rfc2923>.
- Conntrack: <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>,
  and the kernel source that Step 8 reads:
  <https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/net/netfilter/nf_conntrack_core.c>.

<!-- Link definitions -->

[02-02-modes]: 02-services.md#kube-proxy-modes-iptables-vs-nftables-vs-ebpf
[02-02-slices]: 02-services.md#endpoints-vs-endpointslices-why-slices
[ch-12-10]: ../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md
[ch-06-05]: ../06-production-readiness/05-reliability-and-disruptions.md
[ch-05-02-exceptions]: ../05-security/02-pod-security.md#pod-security-levels-modes-and-exceptions
[es-page]: https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/
[ct-sysctl]: https://docs.kernel.org/networking/nf_conntrack-sysctl.html
[virtual-ips-page]: https://kubernetes.io/docs/reference/networking/virtual-ips/
[ipvs-post]: https://kubernetes.io/blog/2026/11/16/ipvs-removal/
[cilium-kpr]: https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/
[source-ip-tutorial]: https://kubernetes.io/docs/tutorials/services/source-ip/
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[es-conditions]: https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/#conditions
[cilium-kind-trouble]: https://docs.cilium.io/en/stable/installation/kind/#troubleshooting
[pr-106163]: https://github.com/kubernetes/kubernetes/pull/106163
[cleanup-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/proxy/conntrack/cleanup.go
[nft-proxier]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/proxy/nftables/proxier.go
[ct-standalone]: https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/net/netfilter/nf_conntrack_standalone.c
[kind-release]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[cilium-compat]: https://docs.cilium.io/en/stable/network/kubernetes/compatibility/
[kind-config]: https://kind.sigs.k8s.io/docs/user/configuration/
[virtual-ips-iptables]: https://kubernetes.io/docs/reference/networking/virtual-ips/#proxy-mode-iptables
[virtual-ips-migrating]: https://kubernetes.io/docs/reference/networking/virtual-ips/#migrating-from-iptables-mode-to-nftables
[virtual-ips-terminating]: https://kubernetes.io/docs/reference/networking/virtual-ips/#traffic-to-terminating-endpoints
[lb-health-check]: https://kubernetes.io/docs/reference/networking/virtual-ips/#external-traffic-policy
[traffic-policy-page]: https://kubernetes.io/docs/concepts/services-networking/service-traffic-policy/
[traffic-distribution]: https://kubernetes.io/docs/concepts/services-networking/service/#traffic-distribution
[ct-source]: https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/net/netfilter/nf_conntrack_core.c
[nvidia-table-full]: https://docs.nvidia.com/networking-ethernet-software/knowledge-base/Configuration-and-Usage/Administration/hostname-kernel-nf-conntrack-table-full-dropping-packet-error
[kube-proxy-config]: https://kubernetes.io/docs/reference/config-api/kube-proxy-config.v1alpha1/
[zalando-postmortem]: https://github.com/zalando-incubator/kubernetes-on-aws/blob/dev/docs/postmortems/jan-2019-dns-outage.md
[debugging-profiles]: https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/#debugging-profiles
[kubectl-node-debug]: https://kubernetes.io/docs/tasks/debug/debug-cluster/kubectl-node-debug/
[netshoot]: https://github.com/nicolaka/netshoot
[rfc-1191]: https://www.rfc-editor.org/rfc/rfc1191
[rfc-2923]: https://www.rfc-editor.org/rfc/rfc2923
[calico-modes]: https://docs.tigera.io/calico/latest/networking/determine-best-networking
[cilium-mtu]: https://docs.cilium.io/en/stable/operations/performance/tuning/#mtu
[proxy-modes]: https://kubernetes.io/docs/reference/networking/virtual-ips/#proxy-modes
[nftables-blog]: https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/
[virtual-ips-ipvs]: https://kubernetes.io/docs/reference/networking/virtual-ips/#proxy-mode-ipvs
[bpftool-cgroup]: https://manpages.debian.org/bookworm/bpftool/bpftool-cgroup.8.en.html
[calico-ebpf]: https://docs.tigera.io/calico/latest/operations/ebpf/enabling-ebpf
[flannel-readme]: https://raw.githubusercontent.com/flannel-io/flannel/master/README.md
[gke-dpv2]: https://cloud.google.com/kubernetes-engine/docs/concepts/dataplane-v2
[virtual-ips-tuning]: https://kubernetes.io/docs/reference/networking/virtual-ips/#optimizing-iptables-mode-performance
