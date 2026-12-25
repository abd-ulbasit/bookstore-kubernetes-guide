# Partitions, pauses and fencing: testing a distributed system on kind

> A system's claims are only as good as a recorded history checked against
> them. This chapter cuts one etcd member off, pauses a leader past its
> lease, and checks what a client could see. It ends with the fence that
> makes the pause harmless.

**Estimated time:** about 50 min read, about 30 min hands-on (the scripted
run took about 6 minutes on the runner)

**Prerequisites:** [Part 11 ch.08](08-ha-control-plane-and-etcd.md), the
three-member etcd, quorum and the reads it already shows (section 6 for the
Lease, section 9a for the minority refusing a linearizable read) ·
[Part 11 ch.14](14-controller-engineering-and-testing.md), leader election
with Leases · [Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md),
the control plane · [Part 02 ch.06](../02-networking/06-network-policies.md),
NetworkPolicy · [Part 11 ch.07](07-chaos-engineering.md), Chaos Mesh ·
[Part 01 ch.01](../01-core-workloads/01-pods.md), the Pod baseline that every
workload here carries.

**You'll know after this:**

- say what a linearizable, a serializable and a stale read let a client
  observe, and which one etcd uses by default
- explain why a Lease expiry is elapsed time on the candidate's own clock
- show that a member cut off from its peers can still answer a status call
  and still refuse a linearizable read
- run a recorded history through a linearizability checker and read its
  verdict
- explain how a paused leader can act after its lease has passed to someone
  else
- add a fencing token that the store checks, and see a stale write refused
- say what a checker that passes everything proves, and how to catch one
- scope a fault tool to a namespace that asked for it, and say what a
  NetworkPolicy did to a connection that was already open

<!-- tags: distributed-systems, etcd, consistency, linearizability, leader-election, fencing, chaos-engineering, network-policy, kind -->

## Why this exists

A distributed system makes claims. Only one replica leads at a time. A value
you read is the current one. Those claims come from consensus and from
leases, and they hold only while the network and the processes behave. When a
member is cut off, or a process stops for a while, the system keeps reporting.
Status commands still print a leader. A paused process wakes up and carries on
as if no time had passed. Most of these failures look like slowness, not like
a broken claim, so they are easy to miss.

The Jepsen analysis of etcd 3.4.3 is a good starting point. It found that
key-value reads, writes and transactions behaved as strict serializable under
partitions, pauses and clock skew. It also found that the optional serializable
read allowed stale reads, as the documentation says it does. Locks were the
surprise. The analysis says that "Multiple processes can hold an etcd lock
concurrently, even in healthy clusters with perfectly synchronized clocks". In
a lock-protected set with two-second lease TTLs, five processes and a pause
every five seconds, Jepsen could reliably lose about 18% of acknowledged
updates. Its lock test found that 1, 2 and 3 s TTLs generally failed to give
mutual exclusion. Its advice is to have the protected resource check a
monotonic fencing token, not to trust the lock alone
([Jepsen, etcd 3.4.3][jepsen-etcd]).

The split-brain paragraph in
[13.03][c13-03]
shows the same shape on a database, where an isolated primary keeps taking
writes after a replacement is promoted. Read it there rather than here.

This chapter builds a small etcd cluster on kind, cuts one member off with a
network fault, pauses a leader for longer than its lease, and records every
client operation as a history. A checker then asks whether the history could
have come from one correct store. Last, it adds a fence, and shows the store
refusing the old holder.

Ownership is split across this part of the guide, so each claim has one home.
[11.07](07-chaos-engineering.md) owns chaos practice: installing and scoping a
fault tool. [11.08](08-ha-control-plane-and-etcd.md) owns quorum and member
drills. [11.14](14-controller-engineering-and-testing.md) owns the mechanics of
leader election with Leases, and links here for the failure side. The side of
reads that belongs to the API server is in
[00.04](../00-foundations/04-control-plane-deep-dive.md), and this chapter
says nothing of it. This chapter owns two things: checking claims against a
recorded history, and fencing. The same failures return in controllers for
external systems ([11.17](17-controllers-for-external-systems.md)) and in a stateful operator
([11.18](18-a-stateful-operator.md)), which build on this chapter.

## Mental model

### Reads, by what a client can observe

The word "consistent" hides what a client can actually see, so this chapter
defines the read modes by their observable results.

- **Linearizable.** A read returns a value that includes every write that
  completed before the read began. A later read never returns an older value.
  etcd reads are linearizable by default. They go through Raft, so a member
  that cannot reach a quorum does not answer them.
- **Sequential.** There is one order of all operations that every client
  agrees on, and it keeps each client's own order. It need not match real
  time, so a read can return a value older than a write that finished earlier
  on another client. The etcd documentation names two read modes,
  linearizable and serializable, and this chapter tests only those two.
- **Serializable, in the etcd sense.** The member answers from its own copy of
  the store. The etcd documentation calls this a member-local read, and says it
  "may access stale data with respect to quorum". Nothing in a serializable
  answer tells the client that a newer write exists on the majority. You ask for
  it with `--consistency=s` on `etcdctl get`.
- **Stale read.** A read that returns a value older than one a client could
  already have seen as committed. A serializable read can be stale. A
  linearizable read cannot be, by definition.

Two more etcd facts matter for the checks later. Key-value operations are
ordered consistently with real time, so a write that finished before another
began is seen first. Watch is different: the etcd documentation says etcd does
not ensure linearizability for watch, so an event stream can lag the store
([API guarantees][etcd-guarantees]). The
read-mode behaviour of the member itself is covered in
[11.08](08-ha-control-plane-and-etcd.md), so it is linked here and not repeated.

### A Lease expiry is elapsed time on the candidate's clock

A Lease records a `holderIdentity`, a `leaseDurationSeconds`, and a
`renewTime`. The Kubernetes API describes the duration as the time candidates
"need to wait to force acquire it", measured against the time of the last
observed renewTime ([Lease reference][lease-ref]).

The key is that the wait is measured from a time the candidate observed. A candidate does not compare
its clock with the holder's clock. It records when it last saw a renewal, on
its own clock, and it considers the lease free once its own elapsed time passes
the duration. Two clocks that disagree do not change that rule, because each
side measures only its own elapsed time.

The client-go library uses the same rule. The lab in this chapter runs the
elector with a 10 s lease, a 7 s renew deadline and a 2 s retry period, so a
drill finishes in under two minutes. The three timings, what each trades and
the checks the library applies to them are in
[11.14, lease timing](14-controller-engineering-and-testing.md#lease-timing-three-numbers-and-what-each-trades). The package comment says plainly what the library does not do: "This implementation does not
guarantee that only one client is acting as a leader (a.k.a. fencing)"
([leaderelection.go, client-go v0.37.2][leaderelection]).

### A pause looks like slowness, and the holder acts on a stale check

A paused process sends nothing and answers nothing. To the rest of the system
it looks like a slow holder, or a dead one. The holder does not know it was
paused. When it wakes, its last check ("I hold the lease") is no longer true,
and it acts on that check anyway. Nothing in the holder's own code path
notices the time that passed.

A pause in this chapter is `SIGSTOP`, sent with `kill -STOP` to the holder's
process on the node. The signal "cannot be caught, blocked, or ignored", so the
process gets no chance to clean up
([signal(7)][signal7]). `SIGCONT`
resumes it, and from its own point of view no time has gone by.

### A fencing token makes the old holder harmless

A fencing token is a number that goes up each time the lease changes hands. The
resource keeps the highest token it has seen and refuses any write that carries
a lower one. The check happens at the resource, not at the lock, so a paused
holder can still send a write, and the write still fails. Kleppmann calls it
"a number that increases", and has the storage service check it against the
highest token it has seen
([How to do distributed locking][kleppmann]).

## Threats and controls

The threats below belong to this subject. Each one is a way a claim about a
replicated store can be false while the cluster still reports healthy.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A serializable read returns a value that a newer write has replaced | Name the read mode in every client call, and check the recorded history for reads that went stale | [11.08](08-ha-control-plane-and-etcd.md) for the read modes; [etcd API guarantees][etcd-guarantees] |
| A minority member still answers status calls and health checks | Treat a status call as local, and use a quorum write or a linearizable read as the health test | [11.08](08-ha-control-plane-and-etcd.md) section 9a; [etcd failure behaviour][etcd-failures] |
| A paused holder acts after its lease has passed to another replica | Check a fencing token at the store, and do not rely on the lease alone | [11.14](14-controller-engineering-and-testing.md), "Leader election with Leases"; [Jepsen, etcd 3.4.3][jepsen-etcd] |
| A checker that passes every history proves nothing | Run the checker on a clean history and on a known-bad one, and trust it only if it tells them apart | [Porcupine][porcupine]; [etcd robustness tests][robustness] |
| etcd runs without TLS or client authentication, so any Pod that can reach it can read or write keys | Mutual TLS on peer and client ports, and default-deny NetworkPolicy with explicit allows | [11.08 section 3](08-ha-control-plane-and-etcd.md#3-who-can-reach-2379-and-what-a-client-without-a-certificate-gets) shows a client without a certificate refused; [etcd transport security][etcd-security]; [11.12](12-pki-and-workload-identity.md); [02.06](../02-networking/06-network-policies.md) |
| A fault tool with node reach is left running with more privilege than the lab needs | Install it in its own namespace, scope it to annotated namespaces, and keep the registry entry | [11.07](07-chaos-engineering.md); [05.02](../05-security/02-pod-security.md) |
| A NetworkPolicy is assumed to cut connections that were already open | Test a new connection and an established one, and state what the policy did to each | [02.06](../02-networking/06-network-policies.md); [NetworkPolicy][k8s-netpol] |

The last row is about what the policy did, not what the documentation promises.
The NetworkPolicy documentation says the effect on an existing connection is
implementation defined, and that the network plugin decides it. The lab checks
this on kind, with one plugin on one version. Its result describes that setup,
not every cluster.

## Diagrams

Three diagrams follow. Diagram A shows how a run is checked. Diagram B shows a
single pause, first without a fence and then with one. Diagram C shows what
each kind of read returns on the member that was cut off.

### Diagram A: a history, a checker and a verdict (Mermaid)

```mermaid
flowchart LR
  subgraph job["hist Job"]
    w["writers<br/>on the majority"]
    r["readers<br/>on the cut member"]
  end
  subgraph cluster["etcd, three members"]
    m0["etcd-0<br/>majority"]
    m2["etcd-2<br/>majority"]
    m1["etcd-1<br/>cut off"]
  end
  w --> m0
  w --> m2
  r --> m1
  job -->|"each operation: call, return, value"| hf["history file"]
  hf --> pc["Porcupine checker<br/>per-key register model"]
  pc --> v{"verdict per key:<br/>linearizable or not"}
```

The job records every operation it makes, with the time it was called and the
time it returned. The writers use the majority, so their operations succeed. The
readers run on the member that was cut off: one reads linearizably and one reads
serializably. The history file is then handed to the checker, which decides each
key separately against a register model with put, get and compare-and-swap.

The checker is only as good as its input. It runs first on a clean history, with
no fault, so that a failure on the faulty run can be put down to the fault.
Porcupine
describes itself as "A fast linearizability checker written in Go"
([Porcupine][porcupine]). It ships no etcd
model, so the model in this lab is written for the register the job uses.

A verdict is per key. One key can be linearizable while another is not. A
history that fails only because of serializable reads passes again once those
reads are removed. That is a useful result, and it tells you which read mode
broke the claim.

### Diagram B: one pause, with and without a fence (Mermaid sequence)

```mermaid
sequenceDiagram
  participant A as Holder A
  participant K as Store
  participant B as Holder B
  A->>K: take the Lease, then renew it
  Note over A: paused (SIGSTOP)
  B->>K: Lease expired on B's clock, take it
  K-->>B: holder is B, leaseTransitions 1
  B->>K: write, token 1
  Note over A: resumed (SIGCONT), still believes it leads
  A->>K: write, token 0, no check
  K-->>A: accepted, so the old write lands
  Note over A,K: the same write, with a fence
  A->>K: write, token 0
  K-->>A: refused, the store holds token 1
```

The first half is the failure. A holds the Lease and renews it. A is paused
long enough that B takes the Lease on B's own clock. B writes. When A wakes,
nothing in A's code path has changed, so A writes too, and the store has no
reason to refuse it.

The second half changes one thing. The store keeps the highest token it has
seen, token 1 from B, and checks each write against it. A's write carries token
0, so the store refuses it. A does not need to notice the pause for the store to
protect the resource. The lab runs both halves on a real cluster, with the
holder stopped for 24 s against a 10 s lease.

### Diagram C: what each read can return on the cut member (ASCII)

```text
  strongest   linearizable read on etcd-1   -> no answer, deadline exceeded
                                               (it needs a quorum)
                    |
  weaker      serializable read on etcd-1   -> the value from before the
                                               write made during the cut
                    |
  reference   linearizable read, majority   -> the value written during the cut
```

Steps 5b and 5c of the lab show the same three reads. Step 5b cuts etcd-1 off
with a network partition, and its health check fails while the other two
members stay healthy. Step 5c writes a new value to the majority, then reads
it back from etcd-1 in both modes. The linearizable read on etcd-1 gets no
answer. The serializable read returns the older value, and the majority returns
the new one.

Read the ladder from the top. The top row is the one a client should prefer
when it needs the current value, and it fails rather than answering wrongly.
The middle row answers, and the answer is quietly out of date. That is the
trade the serializable read makes, and it is why the checker in Diagram A flags
a recorded history that contains those reads.

## Hands-on: the lab

**Run it with its script.** The blocks below show what
[labs/11-16.sh](../examples/security-lab/labs/11-16.sh) runs, so do not paste
them as they stand.

The lab is one script, [`labs/11-16.sh`][lab-script], and its recorded output
is [`evidence/11-16.txt`][lab-evidence]. Every output block below is copied
from that transcript, line for line. A line that was left out is marked with
`# ...`. The commands in bash blocks are the ones the script ran. The script is
the way to run the lab, and the steps below explain what each one checks and
why it is built the way it is. Steps that fail on purpose are labelled
"deliberate".

### Lab header

- **Tier:** A
- **Cluster:** kind v0.33.0 with a Kubernetes v1.37.0 node image pinned by
  digest ([kind v0.33.0 release][kind-0-33]), and the node runtime is containerd
  2.3.4. The image reference is:

  ```text
  kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
  ```

- **Tools on the host:** kubectl v1.37.2, Helm v3.22.1.
- **etcd:** `registry.k8s.io/etcd:3.7.0-0`, digest
  `sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5`.
  kubeadm v1.37.0 sets `DefaultEtcdVersion` to `3.7.0-0`
  ([constants.go][kubeadm-const]).
- **Build image:** `golang:1.26.12-alpine`, pinned by digest. The same
  pinned-builder approach is taken in
  [11.14](14-controller-engineering-and-testing.md).
- **Go libraries:** client-go v0.37.2, the etcd client
  `go.etcd.io/etcd/client/v3` v3.7.0, and Porcupine v1.3.1. Porcupine is MIT
  licensed, published as tags only, and its `go.mod` says `go 1.16`
  ([repository][porcupine]).
- **Chaos Mesh:** 2.8.7, used in step 5 only.
- **Runner:** a GitHub-hosted runner. The recorded run is
  [runs/50898084875][run-url],
  and its transcript header says `Runner recording`. After that run, three
  indirect Go modules in `examples/partition-lab/go.mod` were raised to
  releases that fix published advisories: `golang.org/x/net` v0.64.0,
  `golang.org/x/text` v0.44.0 and `google.golang.org/grpc` v1.83.2. The
  script was run again on a runner with them and exited 0, with the same
  verdicts at each step (the history rejected with the serializable reads and
  accepted without them, the stale writes landing in 6a, both refused in 6b).
  In that rerun the cut member was `etcd-0`, the counts and values differed and
  the image was 74.8 MB in Docker. The transcript and every number in this
  chapter come from the recorded run, not the rerun.
- **Footprint:** the node container peaked at 1,071 MiB of memory. The lab's
  Pods had a working set of 113 MiB, and `/proc/pressure/memory` recorded 261
  microseconds of total stall in `some` and 38 in `full`.
- **How to run it:** from a clone of the repository, on a Linux machine you
  own, with Docker, kind, kubectl, Helm, jq, curl and openssl installed and a
  kubectl context that points at a single-node kind cluster you own, run
  `bash full-guide/examples/security-lab/labs/11-16.sh`. Step 7 reads
  `/proc/pressure/memory`, so it needs a Linux host. The script refuses a
  context that is not a `kind-` context, a remote Docker engine, an
  existing local image named `p11-16-tools:lab`, because it removes that image
  on exit, and a cluster that already has Chaos Mesh (its CRDs, or a release
  named `chaos-mesh`), because step 8 deletes the CRDs. The script reads the
  first node only, so use a cluster with one node. It builds its own
  certificates in a temporary directory, and they go with the lab.
- **Variables:** the commands below use `E`, `A` and `C` for the namespaces
  `p11-16-etcd`, `p11-16-apps` and `p11-16-chaos`, `SVC` for the headless
  Service name `etcd.p11-16-etcd.svc`, `NODE` for the kind node container,
  `TOOLS` for the image `p11-16-tools:lab`, `MIN`, `MAJ1` and `MAJ2` for
  the member that will be cut off and the two that stay, and `H` for the pod
  name of the elector that holds the Lease in step 6. `CL` is the kind cluster
  name without the `kind-` prefix, and `SRC` is `full-guide/examples/partition-lab`
  in your clone. `ec POD ARGS` runs `etcdctl` in the `etcd` container of a
  member through `kubectl exec`, and `st POD` prints that member's status
  line. `lease_line`, `short_logs`, `isolate`, `heal` and `cm_log_counts` are
  functions that the lab script defines, at the step that first uses each. Copy
  them from `labs/11-16.sh` if you run the commands by hand.
- **Script:** `labs/11-16.sh`. **Transcript:** `evidence/11-16.txt`, in the
  same examples directory.
- **Namespaces:** `p11-16-etcd` and `p11-16-apps` run at the `restricted`
  Pod Security level. `p11-16-chaos` is privileged, because the Chaos Mesh
  daemon needs host access. It is its own namespace so that the privilege
  stays out of the other two.
- **Failures:** the steps that fail on purpose are labelled `(deliberate)` in
  the transcript. The list of what did not work the first time is in
  [What did not work the first time](#what-did-not-work-the-first-time).

### Steps 0 and 1: the cluster, the tools, the image

Step 0 checks the versions and the etcd image that the kind node already
holds. The node has etcd by tag, not by digest, so the first Pod that names
the digest pulls the image again. You can see the image with `crictl`, which
runs inside the node container.

```bash
$ kubectl config current-context; kubectl version --client | head -1; kind version; helm version --short; docker version --format 'docker {{.Server.Version}}'
```

<!-- gate: output -->

```
kind-bookstore
Client Version: v1.37.2
kind v0.33.0 go1.26.7 linux/amd64
v3.22.1+gd6c1a0e
docker 29.4.2
```

```bash
$ kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
docker exec $NODE crictl images | grep -E '^(IMAGE|registry.k8s.io/etcd )'
```

<!-- gate: output -->

```
bookstore-control-plane Ready v1.37.0
IMAGE                                           TAG                  IMAGE ID            SIZE
registry.k8s.io/etcd                            3.7.0-0              270fbeb697171       22.3MB
```

Step 1 builds the lab's one image. It holds the client, the checker and the
elector, and it is built in a pinned golang container, so the build does not
depend on the host's Go. The final image is `FROM scratch` and runs as UID
65532. Its Go modules are checked against `go.sum`, and the Dockerfile runs
`go mod verify` as well. The image is 74.6 MB in Docker and 19.1 MB in the
node's image store.

```bash
$ docker build -q -t $TOOLS "$SRC" >/dev/null && docker images $TOOLS --format '{{.Repository}}:{{.Tag}} {{.Size}}'
kind load docker-image $TOOLS --name $CL >/dev/null 2>&1; docker exec $NODE crictl images | grep -E '^(IMAGE|docker.io/library/p11-16-tools) '
```

<!-- gate: output -->

```
p11-16-tools:lab 74.6MB
IMAGE                                           TAG                  IMAGE ID            SIZE
docker.io/library/p11-16-tools                  lab                  35995f9c9fb26       19.1MB
```

### Step 2: three etcd members with mutual TLS

Step 2 starts a three-member etcd cluster in `p11-16-etcd`. The namespace has
the three Pod Security labels set to `restricted`, so a Pod that does not meet
the baseline is refused. Both namespaces start with default-deny
NetworkPolicies, and each allow is added by name.

The members share one server certificate, and the clients use a second
certificate. That is a shortcut for this lab. Each member getting its own
certificate, issued by a process, is covered in
[11.12](12-pki-and-workload-identity.md).

The lab applies the manifests in this order: the namespaces, the two Secrets
that hold the certificates, the NetworkPolicies, then etcd. Every Pod below
carries the baseline from [Part 01 ch.01](../01-core-workloads/01-pods.md), so
this chapter does not explain its fields again.

**The certificates.** The script makes a throwaway CA and two certificates
with `openssl`, valid for two days. The member certificate is valid for the
members' DNS names and for `127.0.0.1`, as a server and as a client. The client
certificate is for clients only:

```bash
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-16-ca" -out ca.crt
for n in member client; do
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $n.key
  openssl req -new -key $n.key -subj "/CN=p11-16-$n" -out $n.csr
done
openssl x509 -req -in member.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -days 2 -sha256 -out member.crt \
  -extfile <(printf 'subjectAltName=DNS:*.%s,DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' $SVC $SVC)
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -days 2 -sha256 -out client.crt -extfile <(printf 'extendedKeyUsage=clientAuth\n')
```

**The namespaces.** Both lab namespaces carry the three Pod Security labels at
`restricted`, so a Pod that does not meet the baseline is not admitted:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-16-etcd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-16-apps
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

**The NetworkPolicies.** Each namespace starts with `default-deny`: an empty
`podSelector` and both policy types, so nothing flows in either direction
until a policy names it. The allows then add back only what the lab needs.
`p11-16-chaos` has no default-deny. It holds only the Chaos Mesh controller and
daemon, which must reach the API server and the node, and the lab does not
test them as a target. A real install would add a policy there as well.

- `allow-dns` lets every Pod in each namespace reach the cluster DNS on port
  53, so the members can resolve each other's names.
- `allow-peers` applies to Pods labelled `etcd-peer=true`. They may exchange
  port 2380 only with other Pods that carry the same label. The StatefulSet
  template sets the label, so the members can talk to each other. Step 4 takes
  the label off one member, which takes that member out of this policy.
- `allow-clients` admits port 2379 on the members only from Pods labelled
  `etcd-client=true` in `p11-16-apps`, and `allow-etcd` is the matching egress
  rule on that side.
- `allow-apiserver` lets the elector Pods reach port 6443 and port 443 at any
  address. The address of the API server differs between clusters, and the
  in-cluster Service reaches it on 443, so these two ports are the narrowest
  rule that works everywhere. It is wider than it should be: in production,
  name the address range.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-16-etcd}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p11-16-etcd}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-peers, namespace: p11-16-etcd}
spec:
  podSelector: {matchLabels: {etcd-peer: "true"}}
  policyTypes: [Ingress, Egress]
  ingress: [{from: [{podSelector: {matchLabels: {etcd-peer: "true"}}}], ports: [{protocol: TCP, port: 2380}]}]
  egress: [{to: [{podSelector: {matchLabels: {etcd-peer: "true"}}}], ports: [{protocol: TCP, port: 2380}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-clients, namespace: p11-16-etcd}
spec:
  podSelector: {matchLabels: {app: etcd}}
  policyTypes: [Ingress]
  ingress: [{from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p11-16-apps}}, podSelector: {matchLabels: {etcd-client: "true"}}}], ports: [{protocol: TCP, port: 2379}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-16-apps}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p11-16-apps}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-etcd, namespace: p11-16-apps}
spec:
  podSelector: {matchLabels: {etcd-client: "true"}}
  policyTypes: [Egress]
  egress: [{to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p11-16-etcd}}, podSelector: {matchLabels: {app: etcd}}}], ports: [{protocol: TCP, port: 2379}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-apiserver, namespace: p11-16-apps}
spec:
  podSelector: {matchLabels: {role: elector}}
  policyTypes: [Egress]
  # The API server is on the node's address, which differs per cluster, and the
  # Service address reaches it on 443; those two ports to any address are the
  # narrowest portable rule here. In production, name the range.
  egress: [{to: [{ipBlock: {cidr: 0.0.0.0/0}}], ports: [{protocol: TCP, port: 6443}, {protocol: TCP, port: 443}]}]
```

**etcd.** The ServiceAccount has no token, because etcd does not call the API.
The Service is headless (`clusterIP: None`), so each member gets a stable DNS
name, and `publishNotReadyAddresses` lets the members find each other before
any of them is ready. The StatefulSet starts all three Pods at once
(`podManagementPolicy: Parallel`).

- `--client-cert-auth` and `--peer-client-cert-auth` make the client port and
  the peer port require a certificate signed by the CA, so mutual TLS covers
  both.
- `$(POD_NAME)` in the arguments is the Pod's own name. Kubernetes expands
  `$(VAR)` in `command` and `args` from the container's environment variables
  ([define arguments][args-doc]), and the variable comes from the downward API.
- The data directory is on an `emptyDir` at `/var/lib/etcd`, because the root
  file system is read-only. `fsGroup: 65532` makes it writable for the Pod's
  user. The data goes with the Pod, which suits a lab.
- The image is pinned by digest, with the tag in a comment, as the baseline
  asks for third-party images.
- The `ETCDCTL_*` variables point `etcdctl` at `https://127.0.0.1:2379` with
  the member certificate, so `kubectl exec` into a member reaches that member
  and no other. The members share one certificate and the clients share
  another. That is a shortcut for a lab. Per-member certificates, issued by a
  process, are in [11.12](12-pki-and-workload-identity.md).

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: etcd, namespace: p11-16-etcd}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: etcd, namespace: p11-16-etcd}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: etcd}
  ports: [{name: client, port: 2379}, {name: peer, port: 2380}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: etcd, namespace: p11-16-etcd}
spec:
  serviceName: etcd
  replicas: 3
  podManagementPolicy: Parallel
  selector: {matchLabels: {app: etcd}}
  template:
    metadata:
      labels: {app: etcd, etcd-peer: "true"}
    spec:
      serviceAccountName: etcd
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: etcd
          image: registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5 # 3.7.0-0
          command: [/usr/local/bin/etcd]
          args:
            - --name=$(POD_NAME)
            - --data-dir=/var/lib/etcd/data
            - --listen-client-urls=https://0.0.0.0:2379
            - --advertise-client-urls=https://$(POD_NAME).etcd.p11-16-etcd.svc:2379
            - --listen-peer-urls=https://0.0.0.0:2380
            - --initial-advertise-peer-urls=https://$(POD_NAME).etcd.p11-16-etcd.svc:2380
            - --initial-cluster=etcd-0=https://etcd-0.etcd.p11-16-etcd.svc:2380,etcd-1=https://etcd-1.etcd.p11-16-etcd.svc:2380,etcd-2=https://etcd-2.etcd.p11-16-etcd.svc:2380
            - --initial-cluster-token=p11-16
            - --client-cert-auth
            - --trusted-ca-file=/pki/ca.crt
            - --cert-file=/pki/tls.crt
            - --key-file=/pki/tls.key
            - --peer-client-cert-auth
            - --peer-trusted-ca-file=/pki/ca.crt
            - --peer-cert-file=/pki/tls.crt
            - --peer-key-file=/pki/tls.key
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: ETCDCTL_ENDPOINTS, value: "https://127.0.0.1:2379"}
            - {name: ETCDCTL_CACERT, value: /pki/ca.crt}
            - {name: ETCDCTL_CERT, value: /pki/tls.crt}
            - {name: ETCDCTL_KEY, value: /pki/tls.key}
          ports: [{name: client, containerPort: 2379}, {name: peer, containerPort: 2380}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: data, mountPath: /var/lib/etcd}
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: etcd-pki, defaultMode: 0440}}
```

The history client runs as a Job in `p11-16-apps`, and the Job needs a
ServiceAccount of its own. It has no token, because the client talks to etcd,
not to the API server. The Job mounts the client certificate read-only, carries
the `etcd-client=true` label that the policies key on, and uses the image that
step 1 loaded, so `imagePullPolicy` is `Never`. Step 3 runs it with the
arguments below. `-seed` writes an initial value to each key first, as recorded
puts, and `-d=8s` runs the workload for eight seconds. The three writer
clients and the two reader clients are given all three members' addresses.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: hist, namespace: p11-16-apps}
automountServiceAccountToken: false
```

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: clean, namespace: p11-16-apps}
spec:
  backoffLimit: 0
  template:
    metadata:
      labels: {app: hist, etcd-client: "true"}
    spec:
      restartPolicy: Never
      serviceAccountName: hist
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: hist
          image: p11-16-tools:lab
          imagePullPolicy: Never
          command: [/hist]
          args:
            - "-write-endpoints=https://etcd-0.etcd.p11-16-etcd.svc:2379,https://etcd-1.etcd.p11-16-etcd.svc:2379,https://etcd-2.etcd.p11-16-etcd.svc:2379"
            - "-read-endpoints=https://etcd-0.etcd.p11-16-etcd.svc:2379,https://etcd-1.etcd.p11-16-etcd.svc:2379,https://etcd-2.etcd.p11-16-etcd.svc:2379"
            - "-writers=3"
            - "-readers=2"
            - "-read-consistency=l"
            - "-seed"
            - "-d=8s"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: client-pki, defaultMode: 0440}}
```

The script applies them with these commands. `yaml_apply` is `kubectl apply -f`
with its output passed through `sed`.

```bash
$ yaml_apply ns.yaml
kubectl -n $E create secret generic etcd-pki --from-file=ca.crt=pki/ca.crt --from-file=tls.crt=pki/member.crt --from-file=tls.key=pki/member.key
kubectl -n $A create secret generic client-pki --from-file=ca.crt=pki/ca.crt --from-file=tls.crt=pki/client.crt --from-file=tls.key=pki/client.key
yaml_apply netpol.yaml
yaml_apply etcd.yaml
kubectl -n $E rollout status statefulset/etcd --timeout=240s
```

<!-- gate: output -->

```
namespace/p11-16-etcd created
namespace/p11-16-apps created
secret/etcd-pki created
secret/client-pki created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/allow-peers created
networkpolicy.networking.k8s.io/allow-clients created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/allow-etcd created
networkpolicy.networking.k8s.io/allow-apiserver created
serviceaccount/etcd created
service/etcd created
statefulset.apps/etcd created
Waiting for 3 pods to be ready...
Waiting for 2 pods to be ready...
Waiting for 1 pods to be ready...
partitioned roll out complete: 3 new pods have been updated...
```

The output lists eight NetworkPolicies, four in each namespace. Each set starts
with `default-deny`, and the allows after it are the only traffic that gets
through.

`ec` runs `etcdctl` inside a member's container, through `kubectl exec`. Step
2 uses it to list the members and to check each member's view of the leader.

```bash
$ ec etcd-0 member list -w json | jq -r '.members[] | "\(.name) learner=\(.isLearner // false) \(.clientURLs[0])"'
for p in etcd-0 etcd-1 etcd-2; do st $p; done
```

<!-- gate: output -->

```
etcd-1 learner=false https://etcd-1.etcd.p11-16-etcd.svc:2379
etcd-2 learner=false https://etcd-2.etcd.p11-16-etcd.svc:2379
etcd-0 learner=false https://etcd-0.etcd.p11-16-etcd.svc:2379
etcd-0: hasLeader=true isLeader=true raftTerm=2
etcd-1: hasLeader=true isLeader=false raftTerm=2
etcd-2: hasLeader=true isLeader=false raftTerm=2

# the minority in this lab will be etcd-1, a follower; the majority is etcd-0 and etcd-2
```

The last line in that output is the lab's note on the plan for later steps.
Step 5 cuts etcd-1 off, so etcd-1 is the minority side and etcd-0 and etcd-2
are the majority.

### Step 3: a clean history, and the checker

Step 3 runs the `clean` Job from step 2, a workload with no faults: three
writer clients that put, compare-and-swap and read, and two reader clients,
all on three keys. Every client is given the addresses of all three members,
and all reads are linearizable. The program records each operation with a call
time and a return time, and prints one JSON line per operation, which the lab
saves as `clean.jsonl`. The fields are `client`, `group`, `kind` (`put`, `get`
or `cas`), `key`, `arg`, `old`, `out`, `ok`, `err`, `mode` (`l` or `s`),
`call` and `return`. The times are wall-clock nanoseconds, and every client
runs in one process, so they share one clock. The first three lines of
`clean.jsonl` look like this.

```bash
$ wc -l < clean.jsonl; head -3 clean.jsonl
```

<!-- gate: output -->

```
556
{"client":0,"group":"seed","kind":"put","key":"/p11-16/hist/k0","arg":"init-0","ok":true,"call":1797887926323544787,"return":1797887927365728907}
{"client":0,"group":"seed","kind":"put","key":"/p11-16/hist/k1","arg":"init-1","ok":true,"call":1797887927365781527,"return":1797887927366563763}
{"client":0,"group":"seed","kind":"put","key":"/p11-16/hist/k2","arg":"init-2","ok":true,"call":1797887927366617354,"return":1797887927367539956}
```

The first three lines have no `err` or `mode` field. A field appears only
when it has a value.

The checker is [Porcupine][porcupine]. It
takes a model and a history, and it answers whether some order of the
operations, which respects the real times, could have produced the results
seen. Porcupine ships no etcd model, so the lab writes a register model for
each key. Its rules are these:

- A `put` sets the key to its argument.
- A `get` must return the value of the latest put that comes before it in
  the order the checker chooses.
- A `cas` (compare-and-swap) succeeds only if its old value is the current
  value. Then it sets the new value.
- A write that returned an error may or may not have taken effect. The
  checker keeps such a write running to the end of the history, so it can
  land at any later point.

The checker runs in its own container. The run gets no network, a read-only
root filesystem, no Linux capabilities, and no privilege escalation, and it
runs as UID 65532.

```bash
$ cat clean.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker; echo exit=$?
```

<!-- gate: output -->

```
history: 556 operations, 0 reads that failed and were left out, 0 reads skipped by -skip-mode
/p11-16/hist/k0: 192 operations: linearizable
/p11-16/hist/k1: 167 operations: linearizable
/p11-16/hist/k2: 197 operations: linearizable
exit=0
```

The clean history has 556 operations, and all three keys are linearizable. The
rest of the chapter asks what changes when a partition is added to the same
workload. The answer depends on which reads the client sends, and the
checker is what shows it.

### Step 4: does a NetworkPolicy cut an established flow?

Step 2 put each etcd member behind default-deny NetworkPolicies. The peer
policy admits port 2380 only from Pods labelled `etcd-peer=true`. That leaves
one question open: what happens to a connection that is already open when the
label goes away?

The NetworkPolicy page leaves the answer to the network plugin. It says that
"it is implementation defined as to whether the change will take effect for
that existing connection or not"
([NetworkPolicy, impact on existing connections][k8s-netpol]).

kind v0.24.0 added NetworkPolicy enforcement through kindnet
([kind v0.24.0 release][kind-0-24]),
and kindnet uses `kube-network-policies` for it. That project's header
comment says it evaluates the first packet of each connection through
NFQUEUE. It also has a `StrictMode` option, whose comment says it
"enforce[s] network policies also on established connections"
([controller.go][knp-controller]).
This lab did not read whether kindnet sets `StrictMode`. So the claim below
is limited to what the lab observed.

The lab needs a Pod of its own to test the policy from. The probe lives in the
etcd namespace and starts with no `etcd-peer` label, so the policies treat it
as an outsider. It is a pinned `busybox` with the baseline, and each check is
a TCP connect with `nc -z`. `MIN` is the first member that is not the leader
(etcd-1 in this run), and `MAJ1` and `MAJ2` are the other two.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: probe, namespace: p11-16-etcd, labels: {app: probe}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
```

**4a (deliberate): a new connection fails until the probe is labelled.** The
probe connects to etcd-0 on the peer port and fails, is labelled
`etcd-peer=true`, and connects again.

```bash
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
kubectl -n $E label pod probe etcd-peer=true >/dev/null && sleep 2
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
```

<!-- gate: output -->
```text
exit=1
exit=0
```

The first exit code is the failure from outside the policy. The second is the
same connection after the label admits the probe. The policy works on new
connections.

**4b: the label comes off etcd-1, and its established peer connections
survive.** The lab writes a value through a majority member, then removes the
label from etcd-1. The `allow-peers` policy no longer selects etcd-1, so only
`default-deny` applies to it. The lab then polls every 3 s, for up to 45 s, for
a linearizable read on etcd-1 to fail, which it would once etcd-1 lost its
peers. The read never failed in that time. A new connection from the probe,
which is still labelled from 4a, to etcd-1 on the peer port fails, and the
read on etcd-1 still returns the value.

```bash
ec $MAJ1 put /p11-16/probe v1
kubectl -n $E label pod $MIN etcd-peer-
# poll up to 45 s for the linearizable read on $MIN to fail (it did not)
kubectl -n $E exec probe -- sh -c "nc -z -w 3 $MIN.$SVC 2380; echo exit=\$?"
st $MIN
ec $MIN get /p11-16/probe --print-value-only --command-timeout=5s
```

<!-- gate: output -->
```text
OK
pod/etcd-1 unlabeled
```

<!-- gate: output -->
```text
exit=1
```

<!-- gate: output -->
```text
etcd-1: hasLeader=true isLeader=false raftTerm=2
v1
```

The new connection fails, and etcd-1 still reads `v1` linearizably. The peer
connections that etcd-1 had opened before the label came off were not cut, at
least not within 45 s. On kind v0.33.0 with kindnet, a policy change did not
close an established flow in this run. The partition in the next step
therefore needs a different tool, and the lab uses Chaos Mesh. The lab does not
say why kindnet behaves this way, and it does not show what another
kube-network-policies version or `StrictMode` would do. The script then puts
the label back and deletes the probe.

### Step 5: Chaos Mesh, the cut, the reads and the verdict

The partition is a NetworkChaos object from Chaos Mesh 2.8.7. The chart is
checked against its pinned digest before it is installed, and the two images
are pinned by digest. Steps 5a to 5f run in order, and step 5g heals the cut.

**5a: the chart, the images and the namespace.** The `chart_fetch` function in
`labs/11-16.sh` pulls the chart and checks the SHA-256 of the tarball against
the digest the repository index publishes and against the pin,
`c963e0f4ed2e30c1c7e236477f1c31fcf988b171991801bbe392546948436d38`. On a
mismatch it removes the file and installs nothing. The check passed in this
run:

<!-- gate: output -->
```text
chaos-mesh-2.8.7.tgz: sha256 c963e0f4ed2e30c1... matches the repository index and the pin
```

The images are pinned by digest too. The controller is
`ghcr.io/chaos-mesh/chaos-mesh:v2.8.7` at
`sha256:b617afa786a654eb6ba3a947a40d9e20db2bae8f17ded71947d5744dceea2ae4`, and
the daemon is `ghcr.io/chaos-mesh/chaos-daemon:v2.8.7` at
`sha256:87d5d2091bc134b857dba1e391b4bd3148a670e05243fe75b2e944cda166a92e`.

Chaos Mesh 2.8.7 was published on 2026-10-28. Newer releases exist: 2.8.8,
2.8.9 and 2.8.10 followed on 2026-11-06, 2026-11-28 and 2026-12-15
([releases][chaos-releases]). The lab keeps
2.8.7 because chapter 11.07 ran that version and its registry entry, so the
images and digests above are the ones already reviewed. A newer version needs
its own pass before it goes in.

The namespace for the controller and the daemon is `p11-16-chaos`. The
daemon needs the host PID namespace, `hostPath` volumes and a privileged
container, so the namespace cannot run at `restricted`. It is labelled
`privileged` for enforce, and `restricted` for audit and warn, so every Pod
in it is still reported against the strictest level:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-16-chaos
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The namespace has its own entry in `security/namespace-exceptions.yaml`, with
its reason, the chapter that uses it and an expiry date, as the chapter 11.07
namespace does. The entry for this lab reads:

```yaml
  - namespace: p11-16-chaos
    level: privileged
    reason: >-
      Chaos Mesh's chaos-daemon sets hostPID, mounts the node's container
      runtime socket, /sys and /lib/modules through hostPath, and runs a
      privileged container, so it can enter a target Pod's network namespace to
      cut it. Baseline forbids all of that. The lab installs the controller in
      cluster scope with enableFilterNamespace, because the namespace-scoped
      install never reconciled a NetworkChaos in the recorded run. The
      controller therefore holds cluster-wide ClusterRoleBindings, and it
      injects only into namespaces annotated chaos-mesh.org/inject=enabled (the
      lab annotates p11-16-etcd only). Audit and warn stay at restricted. The
      11.16 lab script deletes the namespace, the chart and the CRDs at the end.
    upstream: https://github.com/chaos-mesh/chaos-mesh/blob/v2.8.7/helm/chaos-mesh/values.yaml
    chapter: 11-advanced-production-patterns/16-partitions-pauses-and-fencing.md
    expires: 2027-06-30
```

Only the daemon runs privileged. The controller does not, but it does not meet
`restricted` either, and the install output below lists both.

The lab first installs the chart in the namespace-scoped mode that 11.07 used.
Its values file is written by the `cm_values` function. For that mode the
file is:

```yaml
clusterScoped: false
controllerManager:
  targetNamespace: p11-16-etcd
  replicaCount: 1
  image: {tag: "v2.8.7@sha256:b617afa786a654eb6ba3a947a40d9e20db2bae8f17ded71947d5744dceea2ae4"}
  securityContext: {seccompProfile: {type: RuntimeDefault}}
chaosDaemon:
  image: {tag: "v2.8.7@sha256:87d5d2091bc134b857dba1e391b4bd3148a670e05243fe75b2e944cda166a92e"}
  runtime: containerd
  socketPath: /run/containerd/containerd.sock
  privileged: true
dashboard: {create: false}
dnsServer: {create: false}
enableProfiling: false
```

```bash
helm install chaos-mesh chaos-mesh-2.8.7.tgz -n p11-16-chaos -f chaos-values.yaml --wait --timeout 5m
kubectl apply -f partition.yaml; sleep 25
kubectl -n $E get networkchaos cut-$MIN -o jsonpath='{.status}{"\n"}'
cm_log_counts 5
```

The `partition.yaml` in the bash block is the one from step 5b, below. The
helm command redirects its output in the lab, and the lab then removes the
release before the next install. `cm_log_counts N` is a function in the lab.
It reads the controller's log up to N times, 2 s apart, and stops as soon as
a `Starting workers` line for `networkchaos-pipeline` appears. It then prints
how many `Starting EventSource` lines, how many `Starting workers` lines and
how many of those name `networkchaos-pipeline` the log holds. A controller
starts its workers only after leader election, a few seconds after its Pod is
ready, so the function waits for them. That wait lets the same count act as a
control after the second install.

<!-- gate: output -->
```text
{"experiment":{}}
controller log: 87 EventSource lines, 0 workers lines, 0 for networkchaos-pipeline
```

In this mode the controller logs 87 `Starting EventSource` lines and no
`Starting workers` line at all, for any resource. The NetworkChaos status stays
at `{"experiment":{}}`, so nothing is cut. The lab waited 25 s and then polled
for 10 s more, and it did not isolate the cause. The mode is the deliberate
failure in this step, and the next install is the one that works. The same
count after that install is the control: it reads above 0, so the 0 above is
not a log format that the grep cannot match.

The namespace-scoped install in [11.07](07-chaos-engineering.md) is that
chapter's control on how far the controller reaches. This lab found only that,
on 2.8.7 in this cluster, a controller installed that way started no worker
and never reconciled a NetworkChaos. It did not rerun the faults that 11.07
ran. If you followed 11.07, check that your experiment has a status, with
`kubectl get networkchaos -o jsonpath='{.status}'`, before you trust what it
shows. 11.07 did not run its
experiments (see its note on what its lab run covered), so this is the first
recorded run of that install mode.

The second install is the cluster-scoped controller. It injects only into
namespaces that carry an annotation. Its values file is:

```yaml
clusterScoped: true
controllerManager:
  enableFilterNamespace: true
  replicaCount: 1
  image: {tag: "v2.8.7@sha256:b617afa786a654eb6ba3a947a40d9e20db2bae8f17ded71947d5744dceea2ae4"}
  securityContext: {seccompProfile: {type: RuntimeDefault}}
chaosDaemon:
  image: {tag: "v2.8.7@sha256:87d5d2091bc134b857dba1e391b4bd3148a670e05243fe75b2e944cda166a92e"}
  runtime: containerd
  socketPath: /run/containerd/containerd.sock
  privileged: true
dashboard: {create: false}
dnsServer: {create: false}
enableProfiling: false
```

The chart's values file describes `enableFilterNamespace` as: "If enabled,
only pods in the namespace annotated with "chaos-mesh.org/inject": "enabled"
could be injected"
([chart 2.8.7 values][chaos-chart]). The lab then
annotates the etcd namespace and checks the install:

```bash
helm install chaos-mesh chaos-mesh-2.8.7.tgz -n p11-16-chaos -f chaos-values.yaml --wait --timeout 5m | head -3
kubectl annotate namespace p11-16-etcd chaos-mesh.org/inject=enabled
kubectl -n p11-16-chaos get pods -o custom-columns=POD:.metadata.generateName,READY:.status.containerStatuses[0].ready,PRIVILEGED:.spec.containers[0].securityContext.privileged
kubectl get clusterrolebinding -o name | grep chaos-mesh-chaos-controller-manager
cm_log_counts 30
```

The script keeps the first three lines of the helm output. The two `Warning`
lines are the API server's messages for the namespace's warn label, which Helm
prints on stderr, so they are not cut. They are the label at work: the daemon
is reported for `hostPID=true`, `privileged`, three `hostPath` volumes, and the
missing `runAsNonRoot`, `seccompProfile` and capability drops, which is why the
namespace is `privileged` for enforce. The controller is reported for a missing
`allowPrivilegeEscalation=false`, capability drops and `runAsNonRoot`. The chart
sets only its seccomp profile.

<!-- gate: output -->
```text
I1221 21:21:17.443695   24409 warnings.go:107] "Warning: would violate PodSecurity \"restricted:latest\": host namespaces (hostPID=true), privileged (container \"chaos-daemon\" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container \"chaos-daemon\" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container \"chaos-daemon\" must set securityContext.capabilities.drop=[\"ALL\"]; container \"chaos-daemon\" must not include \"SYS_PTRACE\" in securityContext.capabilities.add), restricted volume types (volumes \"socket-path\", \"sys-path\", \"lib-modules\" use restricted volume type \"hostPath\"), runAsNonRoot != true (pod or container \"chaos-daemon\" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container \"chaos-daemon\" must set securityContext.seccompProfile.type to \"RuntimeDefault\" or \"Localhost\")"
I1221 21:21:17.448651   24409 warnings.go:107] "Warning: would violate PodSecurity \"restricted:latest\": allowPrivilegeEscalation != false (container \"chaos-mesh\" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container \"chaos-mesh\" must set securityContext.capabilities.drop=[\"ALL\"]), runAsNonRoot != true (pod or container \"chaos-mesh\" must set securityContext.runAsNonRoot=true)"
NAME: chaos-mesh
LAST DEPLOYED: Mon Dec 21 21:21:16 2026
NAMESPACE: p11-16-chaos
namespace/p11-16-etcd annotated
POD                                    READY   PRIVILEGED
chaos-controller-manager-6584b6b4c8-   true    <none>
chaos-daemon-                          true    true
clusterrolebinding.rbac.authorization.k8s.io/chaos-mesh-chaos-controller-manager-cluster-level
clusterrolebinding.rbac.authorization.k8s.io/chaos-mesh-chaos-controller-manager-target-namespace
controller log: 87 EventSource lines, 46 workers lines, 1 for networkchaos-pipeline
```

The last line is the control for step 5a. In this mode the controller started
46 workers, one of them for `networkchaos-pipeline`, where the
namespace-scoped install started none.

The controller now has two ClusterRoleBindings, one named `cluster-level` and
one named `target-namespace`. That is the cost of cluster scope: the
controller is bound at cluster level, no longer to one namespace. The
annotation filter does not remove those bindings. What it limits, per the
chart's values text above, is which namespaces' Pods can be injected: in this
lab, only `p11-16-etcd` carries the annotation. The lab did not read what the
bindings grant.

**5b (deliberate): cut etcd-1 from the other two members; its health check
fails.** The partition is a NetworkChaos object. It is applied with the
`isolate` function, which runs `kubectl apply -f partition.yaml` in this mode.
The manifest is complete:

```yaml
apiVersion: chaos-mesh.org/v1alpha1
kind: NetworkChaos
metadata: {name: cut-etcd-1, namespace: p11-16-etcd}
spec:
  action: partition
  mode: all
  selector:
    pods: {p11-16-etcd: [etcd-1]}
  direction: both
  target:
    mode: all
    selector:
      pods: {p11-16-etcd: [etcd-0, etcd-2]}
```

`action: partition` cuts the network between the selected Pods and the target
Pods. `mode: all` selects every matching Pod. `direction: both` cuts both
ways, so etcd-1 can neither send to nor receive from the other two. The
`selector` is the source side and `target` is the other side. Client traffic
from `p11-16-apps` is not in the target, so it still reaches etcd-1. The fields
are described in the [Chaos Mesh network chaos page][chaos-network]. The
script writes the manifest from `MIN`, `MAJ1` and `MAJ2`, and `heal` deletes it.

```bash
ec $MAJ1 put /p11-16/probe before
isolate
st $MIN; st $MAJ1
ec $MIN endpoint health --command-timeout=3s
ec $MAJ1 endpoint health --command-timeout=3s
```

<!-- gate: output -->
```text
OK
networkchaos.chaos-mesh.org/cut-etcd-1 created
```

Before it reads anything, the script tries up to 25 times for a linearizable
read on etcd-1 to fail, so the cut has taken effect. Then it prints the status
and the health of both sides:

<!-- gate: output -->
```text
etcd-1: hasLeader=true isLeader=false raftTerm=2
etcd-0: hasLeader=true isLeader=true raftTerm=2
https://127.0.0.1:2379 is unhealthy: failed to commit proposal: context deadline exceeded
Error: unhealthy cluster
command terminated with exit code 1
https://127.0.0.1:2379 is healthy: successfully committed proposal: took = 3.638121ms
```

The health check on etcd-1 fails, because `endpoint health` commits a write
and etcd-1 cannot reach a quorum. The status line for etcd-1 still says
`hasLeader=true`. A status field is not a health check. The lab did not check
why the status still reports a leader. The majority side passes its health
check.

The majority wrote `before` just before the cut. That is the value the
serializable read returns in step 5c.

**5c: a write on the majority, and the reads on etcd-1.** The write goes to
the majority side and succeeds. A linearizable read on etcd-1 fails. A
serializable read on etcd-1 returns the old value. The failure is the
deliberate part of this step.

```bash
ec $MAJ1 put /p11-16/probe after
ec $MAJ1 get /p11-16/probe --print-value-only
ec $MIN get /p11-16/probe --print-value-only --command-timeout=5s
ec $MIN get /p11-16/probe --print-value-only --consistency=s
```

<!-- gate: output -->
```text
OK
after
```

<!-- gate: output -->
```text
Error: context deadline exceeded
command terminated with exit code 1
```

<!-- gate: output -->
```text
before
```

The linearizable read on etcd-1 cannot reach a quorum, so it waits and times
out. The serializable read is answered by etcd-1 from its own state, which is
the older value. The etcd API guarantees page describes the serializable mode
as allowed and "may access stale data with respect to quorum"
([etcd API guarantees][etcd-guarantees]).
[11.08, step 9a][11-08-9a]
shows the same two reads on a member whose peers were stopped. Here the peers
are running and the network between them is cut, and the next steps record
what the clients saw.

The etcd failures page states the same split: "The majority side becomes the
available cluster and the minority side is unavailable"
([etcd failures][etcd-failures]).

**5d: the same cut with a recorded history.** Now the lab records every
operation. Writers run against the majority side, and two readers run against
etcd-1: one reads linearizably and one reads serializably. Each operation is
logged to a JSON Lines file with its group, key and either its output or its
error. The Job is the `clean` Job from step 2 with the name `cut` and different
`args`, which the script writes. Everything else in the manifest is the same.
The `args` of `cut` are:

```yaml
          args:
            - "-write-endpoints=https://etcd-0.etcd.p11-16-etcd.svc:2379,https://etcd-2.etcd.p11-16-etcd.svc:2379"
            - "-read-endpoints=https://etcd-1.etcd.p11-16-etcd.svc:2379"
            - "-writers=3"
            - "-readers=2"
            - "-read-consistency=l,s"
            - "-op-timeout=2s"
            - "-d=10s"
```

The writers use the two majority members, the readers use etcd-1 only,
`-read-consistency=l,s` gives the first reader linearizable reads and the
second serializable reads, `-op-timeout=2s` caps each operation at 2 s, and
`-d=10s` runs it for ten seconds. The reader clients are numbered from 100, so
client 100 is the linearizable reader and client 101 is the serializable one.
The three `jq` queries below count the reads and show the first failure and
the first stale value.

```bash
jq -sc '[.[] | select(.kind == "get")] | group_by(.group) | map({group: .[0].group, reads: length, failed: map(select(.err != null)) | length})[]' cut.jsonl
jq -nc 'first(inputs | select(.group == "reader-l" and .err != null) | {group, key, err})' cut.jsonl
jq -nc 'first(inputs | select(.group == "reader-s") | {group, key, out})' cut.jsonl
```

<!-- gate: output -->
```text
{"group":"reader-l","reads":5,"failed":5}
{"group":"reader-s","reads":89,"failed":0}
{"group":"writer","reads":198,"failed":0}
{"group":"reader-l","key":"/p11-16/hist/k1","err":"context deadline exceeded"}
{"group":"reader-s","key":"/p11-16/hist/k0","out":"w2-132"}
```

All five linearizable reads on etcd-1 failed at the 2 s timeout. All 89
serializable reads on etcd-1 answered. The `writer` line counts the reads made
by the writer clients, 198 of them, and none failed. The first value the
serializable reader returned, for key `k0`, was `w2-132`. Step 5e finds the
same read.

**5e (deliberate): the checker rejects the combined history.** The checker is
a Go program built in step 1 from
[Porcupine][porcupine], a linearizability
checker under the MIT licence. The lab gives it a per-key register model
with put, get and compare-and-swap. The checker gets the clean history from
step 3 followed by the cut history from step 5d, as one file.

```bash
cat clean.jsonl cut.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker; echo exit=$?
```

<!-- gate: output -->
```text
history: 1185 operations, 5 reads that failed and were left out, 0 reads skipped by -skip-mode
/p11-16/hist/k0: 401 operations: NOT linearizable
  the longest valid order places 203 of 401 operations and ends with the register at "w2-7";
  the earliest operations that fit nowhere after it:
  client 101, +183.98s to +183.98s: get() = "w2-132"
  client 2, +183.99s to +183.99s: get() = "w2-7"
  client 2, +184.05s to +184.05s: cas("w2-7" -> "w2-9") = true
  ... and 195 more
/p11-16/hist/k1: 356 operations: NOT linearizable
  the longest valid order places 171 of 356 operations and ends with the register at "w1-2";
  the earliest operations that fit nowhere after it:
  client 101, +183.77s to +183.77s: get() = "w3-132"
  client 2, +183.90s to +183.90s: get() = "w1-2"
  client 3, +183.96s to +183.96s: get() = "w1-2"
  ... and 182 more
/p11-16/hist/k2: 423 operations: NOT linearizable
  the longest valid order places 200 of 423 operations and ends with the register at "w1-1";
  the earliest operations that fit nowhere after it:
  client 101, +183.67s to +183.67s: get() = "w1-140"
  client 3, +183.79s to +183.79s: get() = "w1-1"
  client 3, +183.82s to +183.83s: cas("w1-1" -> "w3-5") = true
  ... and 220 more
exit=1
```

For each key the checker reports the longest valid order it found, then the
earliest operations that fit nowhere after it. Every `+` time is in seconds
from the first operation of the concatenated history, so the cut run starts
about 184 s in: the clean run came first. Read `k0` as an example. The longest
valid order places 203 of the 401 operations and ends with the register at
`w2-7`. The list that follows is where this search got stuck. It is not a proof
of which read was the first stale one, because the checker reports the
operations that the longest order left unplaced, in call order. The first of
them is client 101's read at +183.98 s. Client 101 is the serializable reader,
and the read returned `w2-132`, the value the first serializable read returned
in step 5d. The next is client 2 reading `w2-7` a hundredth of a second later.
The transcript does not show that the majority had already replaced `w2-132`
at that instant. The checker finds no order that respects real time and
explains both reads, and it says the same of `k1` and `k2`. Step 5f rests the
claim: with the 89 serializable reads removed, the history passes.

The verdict has limits. It cannot prove that the history is complete: the
five failed reads were left out, and any operation the client never recorded
is invisible to the checker. It cannot prove that the model is the real
contract. The model is a per-key register with put, get and compare-and-swap.
It does not cover etcd's revisions, leases, transactions or watches. A verdict
of "NOT linearizable" says the recorded history has no valid order under this
model. It does not say which member or which code path is responsible.

One more limit is in how the history was made. The clean and the cut Jobs each
name their written values `w<client>-<n>`, with `n` starting at 0 in each Job,
so values repeat across the two histories (`w2-7` and `w2-132` appear in
both). A linearizability check works best when every written value is unique,
because a repeated value lets the checker explain a read by the wrong write.
That can only make the checker more permissive, so the pass in 5f is weaker
evidence than a unique-value history would give. The failure in 5e is not
weakened by it. A real test makes every written value unique, for example by
adding a run id to the value.

**5f: the same history without the serializable reads.** The checker runs
again on the same history. This time `-skip-mode=s` leaves out the 89
serializable reads from etcd-1.

```bash
cat clean.jsonl cut.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker -skip-mode=s; echo exit=$?
```

<!-- gate: output -->
```text
history: 1185 operations, 5 reads that failed and were left out, 89 reads skipped by -skip-mode
/p11-16/hist/k0: 377 operations: linearizable
/p11-16/hist/k1: 322 operations: linearizable
/p11-16/hist/k2: 392 operations: linearizable
exit=0
```

The same writes and the linearizable reads pass on every key. The stale
serializable reads alone cause the verdict in step 5e. This does not show that
serializable reads are unsafe, only that this client needed the current value
and asked for one that may be old. A serializable read is the right choice for
a client that accepts that trade, and the checker run with `-skip-mode=s` is
how you say so. The run does show what the checker found in the rest of the
history: no violation.

**Step 5 verdict.** During the cut the majority side kept accepting writes,
and the linearizable reads on etcd-1 failed. The serializable reads on etcd-1
returned stale values, and the checker failed the history because of them.

### Step 5g: heal

The cut is removed, and etcd-1 catches up. The `heal` function in the lab is
`kubectl delete -f partition.yaml`, which deletes the NetworkChaos of step 5b.

```bash
heal
st $MIN
ec $MIN get /p11-16/probe --print-value-only --consistency=s
ec $MIN get /p11-16/probe --print-value-only
```

<!-- gate: output -->
```text
networkchaos.chaos-mesh.org "cut-etcd-1" deleted from p11-16-etcd namespace
```

<!-- gate: output -->
```text
etcd-1: hasLeader=true isLeader=false raftTerm=2
after
after
```

After the heal, the serializable read on etcd-1 returns `after`, the value the
majority wrote during the cut. The linearizable read works again and returns
`after` too. The majority wrote `before` just before the cut and `after`
during it. The script waits up to 40 s for etcd-1 to return `after` to a
serializable read before it prints these lines, so the catch-up took some
seconds, and the lab did not time it.


### Step 6: a paused leader

A paused process is not a crashed one. A stopped process keeps its memory,
its sockets and its place in the cluster, and nothing tells the other
replicas that it is gone. The Lease stops changing, and the other replicas
wait for it to expire.

The lab stops the holder with `SIGSTOP`. That signal cannot be caught,
blocked or ignored, and the process shows `T (stopped)` in its status until
`SIGCONT` arrives ([signal(7)][signal7]). To find the process, the script reads
the container ID from the holder Pod's status, then asks the node's runtime
for the PID of that container with
`crictl inspect --output go-template --template '{{.info.pid}}'`. The node is
a kind container, so the lab sends the signal from the host with
`docker exec` into that node.

A real pause does not come from a signal. It comes from a stall on the node or
from a CPU that the kernel throttles. The lab only simulates it. For the
throttling side, read
[19.02][19-02].

**The elector.** The program under test is two replicas of a small Go worker,
`/elector`, in the image from step 1. It uses client-go leader election with a
Lease named `p11-16-elector`. The replica that holds the Lease writes a shared
document in etcd every few seconds. This Deployment is the whole set of
objects it needs. It is a workload that calls the API, so it has a
ServiceAccount of its own, a Role that can `get`, `create` and `update` Leases
in its own namespace and nothing else, and a RoleBinding. The token mount is
on (`automountServiceAccountToken: true`) because the elector calls the API
server, and the comment in the manifest says why. The `role: elector` label is
what `allow-apiserver` selects, and `etcd-client: "true"` is what lets it reach
etcd. The `-fencing` flag is `false` here, and step 6b applies the same
manifest with `true`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: elector, namespace: p11-16-apps}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: elector-lease, namespace: p11-16-apps}
rules: [{apiGroups: [coordination.k8s.io], resources: [leases], verbs: [get, create, update]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: elector-lease, namespace: p11-16-apps}
subjects: [{kind: ServiceAccount, name: elector, namespace: p11-16-apps}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: elector-lease}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: elector, namespace: p11-16-apps}
spec:
  replicas: 2
  selector: {matchLabels: {app: elector}}
  template:
    metadata:
      labels: {app: elector, role: elector, etcd-client: "true"}
    spec:
      serviceAccountName: elector
      automountServiceAccountToken: true # a dedicated ServiceAccount; the elector calls the API
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: elector
          image: p11-16-tools:lab
          imagePullPolicy: Never
          command: [/elector]
          args: ["-namespace=p11-16-apps", "-endpoints=https://etcd-0.etcd.p11-16-etcd.svc:2379,https://etcd-1.etcd.p11-16-etcd.svc:2379,https://etcd-2.etcd.p11-16-etcd.svc:2379", "-fencing=false"]
          env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: client-pki, defaultMode: 0440}}
```

The elector's loop is where the stale check lives. A leader checks that it
still leads, spends six seconds on "work" that stands in for a stall, and then
writes. This is the loop as it is in the source, with the fenced branch left
out (step 6b shows it):

```go
for n := 1; leading.Load() && ctx.Err() == nil; n++ {
	log.Printf("write %d: still the leader, preparing for %s", n, prepare)
	time.Sleep(prepare)
	val := fmt.Sprintf("holder=%s token=%d write=%d", id, token, n)
	ops := []clientv3.Op{clientv3.OpPut(docKey, val), clientv3.OpPut(fmt.Sprintf("%s%s-%03d", logKey, id, n), val)}
	// ...
	if _, err = ec.Txn(ctx).Then(ops...).Commit(); err != nil {
		log.Printf("write %d: error %v", n, err)
	} else {
		log.Printf("write %d: stored %q", n, val)
	}
}
```

`leading` is a flag that the client-go callbacks set: `OnStartedLeading` sets
it and `OnStoppedLeading` clears it, and nothing else does. The document key
is `/p11-16/doc`, and every write also adds a key under `/p11-16/log/`, so the
log shows every write in the order the store applied it. The drill stops the
holder in the gap between the check and the write: the script waits until the
holder's last log line is `preparing`, which means it has passed the check and
not yet written, and stops it then.

The elector's timing flags default to the values the lab uses: a 10 s lease, a
7 s renew deadline and a 2 s retry period. They are valid for client-go (10 is
above 7, and 7 is above 1.2 times 2); the rules are in
[11.14, lease timing](14-controller-engineering-and-testing.md#lease-timing-three-numbers-and-what-each-trades).

### Step 6a: no fencing (deliberate)

This step is deliberate. It shows the failure that step 6b removes, so it
fails on purpose. The elector is not broken. Its own package says it does not
promise a single leader:

> This implementation does not guarantee that only one client is acting as a
> leader (a.k.a. fencing).

([leaderelection.go][leaderelection])

The 24 s pause is longer than the 10 s lease, so the lease expires while the
holder is stopped. Expiry is judged on each candidate's own clock. A candidate
waits for `leaseDurationSeconds` after the last `renewTime` it observed, so
the candidates do not need synchronised wall clocks
([Lease reference][lease-ref]).

Stop the holder and read its state. `lease_line` prints the Lease's holder,
duration and `leaseTransitions`, and `pid` is the holder's PID on the node,
found as described above. The script drops the ReplicaSet hash from Pod names,
so `elector-7d9f8c5b4-q98jt` prints as `elector-q98jt`.

```bash
# the holder is elector-q98jt; its process is PID 8999 on the node
lease_line
docker exec $NODE kill -STOP $pid
docker exec $NODE sh -c "grep State /proc/$pid/status"
sleep 24
lease_line
```

<!-- gate: output -->
```
holder=elector-q98jt leaseDurationSeconds=10 leaseTransitions=0
State:  T (stopped)
holder=elector-wzjp7 leaseDurationSeconds=10 leaseTransitions=1
```

The lease changed hands during the pause. Resume the first holder and read the
elector logs:

```bash
docker exec $NODE kill -CONT $pid
sleep 14
short_logs 'started|claimed|stored|REFUSED|stopped|could not'
```

<!-- gate: output -->
```
21:22:05.682549 elector-q98jt started leading, lease transitions = 0
21:22:11.705443 elector-q98jt write 1: stored "holder=elector-q98jt token=0 write=1"
21:22:26.995016 elector-wzjp7 started leading, lease transitions = 1
21:22:33.007141 elector-wzjp7 write 1: stored "holder=elector-wzjp7 token=1 write=1"
21:22:38.087711 elector-q98jt write 2: stored "holder=elector-q98jt token=0 write=2"
21:22:39.009609 elector-wzjp7 write 2: stored "holder=elector-wzjp7 token=1 write=2"
21:22:44.089098 elector-q98jt write 3: stored "holder=elector-q98jt token=0 write=3"
21:22:45.012493 elector-wzjp7 write 3: stored "holder=elector-wzjp7 token=1 write=3"
21:22:45.086245 elector-q98jt stopped leading
21:22:51.014965 elector-wzjp7 write 4: stored "holder=elector-wzjp7 token=1 write=4"
```

The store keeps the writes in modify order. Read the log and the document key
after the drill:

```bash
ec etcd-0 get /p11-16/log/ --prefix --sort-by=MODIFY --order=ASCEND --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
ec etcd-0 get /p11-16/doc --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
```

<!-- gate: output -->
```
holder=elector-q98jt token=0 write=1
holder=elector-wzjp7 token=1 write=1
holder=elector-q98jt token=0 write=2
holder=elector-wzjp7 token=1 write=2
holder=elector-q98jt token=0 write=3
holder=elector-wzjp7 token=1 write=3
holder=elector-wzjp7 token=1 write=4
holder=elector-wzjp7 token=1 write=4
```

The last line is the document key. It holds the same write 4 as the log.

The lease moved as the drill expects. During the pause, `leaseTransitions`
went from 0 to 1 and `elector-wzjp7` became the holder. When the first holder
woke, it still believed it led, and it wrote twice more. Its write 2 was the
one it was preparing when it was stopped, so it went out right after the process
resumed, with no check in between. Its write 3 followed six seconds later. Both
landed between the new leader's writes. The old holder logged `stopped
leading` about 7 s after it resumed, which is its renew deadline, and that is
one second after write 3 went out. The loop reads `leading` once per write, at
the top, and the callback that clears it had not fired yet when write 3 began
its six seconds of preparing. Nothing in the store checks who holds the lease,
so the store kept every write it received.

### Step 6b: a fencing token

This is the same drill with a fencing token checked by the store. The idea
comes from Martin Kleppmann: the lock hands out a number that increases, and
the storage service refuses any request that carries a smaller number than
the highest it has seen ([How to do distributed locking][kleppmann]). Here the
token comes from the Lease. The elector reads the Lease's `leaseTransitions`
when it starts leading and uses it as its token: 0 for the first holder, then 1
for the new one. The script applies the same Deployment with `-fencing=true`.

A new leader first claims the store with its token. The fence key does not
exist before the first claim, and the etcd API page does not say what a value
compare on a missing key does, so the first claim compares the key's create
revision with 0, which is true only for a key that does not exist. Later claims
compare the stored value and succeed only if it is smaller than the new token.
The token is written as ten digits with leading zeros. The etcd page types a
value as `bytes` and does not state how `<` orders them, so the padding makes a
byte-wise and a numeric comparison agree. The lab only ever claimed 0 and 1.

```go
fence := fmt.Sprintf("%010d", token)
if fencing {
	// The first claim creates the key; later ones must beat the stored token.
	r, err := ec.Txn(ctx).If(clientv3.Compare(clientv3.CreateRevision(fenceKey), "=", 0)).
		Then(clientv3.OpPut(fenceKey, fence)).Commit()
	if err == nil && !r.Succeeded {
		r, err = ec.Txn(ctx).If(clientv3.Compare(clientv3.Value(fenceKey), "<", fence)).
			Then(clientv3.OpPut(fenceKey, fence)).Commit()
	}
	if err != nil || !r.Succeeded {
		log.Printf("could not claim the store with token %s (%v); not writing", fence, err)
		return
	}
	log.Printf("claimed the store with token %s", fence)
}
```

If the claim fails, the holder does not write at all. Each write is then one
transaction. It compares the fence key with the writer's token. If the compare
holds, the transaction puts the document and the log key. If it does not, the
`Else` branch reads the fence key back, and the holder reports the fence it
lost to:

```go
r, err := ec.Txn(ctx).If(clientv3.Compare(clientv3.Value(fenceKey), "=", fence)).Then(ops...).
	Else(clientv3.OpGet(fenceKey)).Commit()
switch {
case err != nil:
	log.Printf("write %d: error %v", n, err)
case r.Succeeded:
	log.Printf("write %d: stored %q", n, val)
default:
	held := "?"
	if kvs := r.Responses[0].GetResponseRange().Kvs; len(kvs) > 0 {
		held = string(kvs[0].Value)
	}
	log.Printf("write %d: REFUSED, the store holds fence %s and this holder's token is %s", n, held, fence)
}
```

The drill is the same as in 6a. The script first deletes the Deployment, the
Lease and the keys under `/p11-16/`, so the fence key and the Lease both start
over.

```bash
# the holder is elector-2hkb6; its process is PID 9506 on the node
lease_line
docker exec $NODE kill -STOP $pid
docker exec $NODE sh -c "grep State /proc/$pid/status"
sleep 24
lease_line
```

<!-- gate: output -->
```
holder=elector-2hkb6 leaseDurationSeconds=10 leaseTransitions=0
State:  T (stopped)
holder=elector-5g9ds leaseDurationSeconds=10 leaseTransitions=1
```

```bash
docker exec $NODE kill -CONT $pid
sleep 14
short_logs 'started|claimed|stored|REFUSED|stopped|could not'
```

<!-- gate: output -->
```
21:22:53.332444 elector-2hkb6 started leading, lease transitions = 0
21:22:53.345394 elector-2hkb6 claimed the store with token 0000000000
21:22:59.346950 elector-2hkb6 write 1: stored "holder=elector-2hkb6 token=0 write=1"
21:23:15.197327 elector-5g9ds started leading, lease transitions = 1
21:23:15.206947 elector-5g9ds claimed the store with token 0000000001
21:23:21.208947 elector-5g9ds write 1: stored "holder=elector-5g9ds token=1 write=1"
21:23:25.786953 elector-2hkb6 write 2: REFUSED, the store holds fence 0000000001 and this holder's token is 0000000000
21:23:27.211576 elector-5g9ds write 2: stored "holder=elector-5g9ds token=1 write=2"
21:23:31.788833 elector-2hkb6 write 3: REFUSED, the store holds fence 0000000001 and this holder's token is 0000000000
21:23:32.784347 elector-2hkb6 stopped leading
21:23:33.213626 elector-5g9ds write 3: stored "holder=elector-5g9ds token=1 write=3"
21:23:39.216740 elector-5g9ds write 4: stored "holder=elector-5g9ds token=1 write=4"
```

```bash
ec etcd-0 get /p11-16/log/ --prefix --sort-by=MODIFY --order=ASCEND --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
ec etcd-0 get /p11-16/doc --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
```

<!-- gate: output -->
```
holder=elector-2hkb6 token=0 write=1
holder=elector-5g9ds token=1 write=1
holder=elector-5g9ds token=1 write=2
holder=elector-5g9ds token=1 write=3
holder=elector-5g9ds token=1 write=4
holder=elector-5g9ds token=1 write=4
```

The first holder claimed token `0000000000` and wrote once before the pause.
The new leader claimed `0000000001`. When the old holder woke, its writes 2 and
3 were refused. Each refusal named the fence the store held and the token the
holder carried. The log keeps the old holder's one write from before the
pause, and after that it holds only the new leader's writes. The old holder
still believed it led, for the same seven seconds as in 6a, and it still went
through its whole loop. The difference is in the store.

The token has limits:

- It is a check in one place. It protects the store that performs the check.
  It does nothing for a side effect the store never sees, such as a call to
  another service or a file written on the node. Each of those needs its own
  check.
- It is only as good as the number behind it. Here the number is
  `leaseTransitions`, which the API server keeps with the Lease, and the
  elector reads it with one `Get` right after it starts leading. A token that
  fails to rise, or that rises out of order, breaks the check. The counter
  belongs to the Lease object: after the script deleted the Lease between the
  two drills, the new Lease started at 0 again, as the `leaseTransitions=0` of
  step 6b shows. By the code above, a holder with token 0 would then be
  refused by a store that still held a higher fence, because a claim must be
  larger than the stored value. That path was not run.
- The token must come from the same record that granted leadership, not from a
  later read. In this elector the `Get` is not atomic with the acquire:
  client-go starts `OnStartedLeading` in a goroutine, and the `Get` runs
  inside it. A holder that is paused between acquiring the Lease and that `Get`
  could read the successor's counter. If the successor has not yet claimed, the
  stale holder would claim the newer token first, the real leader's claim would
  fail because `<` is false, and the real leader would never write. That path
  was not run. A sound version derives the token from the record the acquire
  itself wrote, for example from the leader election object's observed record,
  or from a write that the acquire made.
- How the API server answers a read is outside this chapter.
  [00.04](../00-foundations/04-control-plane-deep-dive.md) covers it.

Kubernetes does not add a fence to the Lease. The elector's own package says
so, and the alpha gate that changes this is cited below, not run.

### Step 7: footprint

This step records what the lab costs on the node. A sampler that the script
starts in step 0 appends one `docker stats` reading of the node container to
`mem.txt` every 5 s, and the first command below takes the maximum. The rest
run once, after the drill, so the elector Pods and the finished Jobs are gone
from the working-set lines.

```bash
awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); if (v+0>m) m=v+0} END{printf "node container memory peak over the run: %.0f MiB\n", m}' mem.txt
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $NODE
docker exec $NODE crictl stats -o json | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-16")) | select(((.memory.workingSetBytes.value // "0") | tonumber) > 0) | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(((.memory.workingSetBytes.value // "0") | tonumber) / 1048576 | floor) MiB"' | sort
docker exec $NODE crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-16")) | ((.memory.workingSetBytes.value // "0") | tonumber)] | "working set of the lab Pods, total: \(add / 1048576 | floor) MiB"'
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
```

<!-- gate: output -->
```
node container memory peak over the run: 1071 MiB
bookstore-control-plane 1.009GiB / 15.61GiB
p11-16-chaos chaos-daemon 12 MiB
p11-16-chaos chaos-mesh 35 MiB
p11-16-etcd etcd 21 MiB
p11-16-etcd etcd 21 MiB
p11-16-etcd etcd 22 MiB
working set of the lab Pods, total: 113 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=261
full avg10=0.00 avg60=0.00 avg300=0.00 total=38
```

The node container peaked at 1,071 MiB over the run, and it ended at 1.009 GiB
of the 15.61 GiB the runner shows for it. The lab's containers held 113 MiB of
working set: three etcd members at 21 to 22 MiB each, the Chaos Mesh
controller (`chaos-mesh`) at 35 MiB and the chaos daemon at 12 MiB. Memory
pressure stalled for a total of 261 microseconds in the `some` line and 38 in
the `full` line.
The totals in `/proc/pressure/memory` are in microseconds. See
[19.02][19-02]
for pressure stall information.

The recorded run was on a runner with Ubuntu 26.04.1, 4 vCPU and about 16 GiB
of memory. The script ran for about 6 minutes, from the `Run the lab` step
in the workflow job log.

### Step 8: clean up

The clean-up removes what the lab made: the Chaos Mesh release, the CRDs it
installed, the three namespaces and the tools image on the Docker host. The
copy that `kind load` put in the node's image store stays there, and it goes
with the cluster when you delete it. The lab refuses to start
on a cluster that already has Chaos Mesh, so the CRDs it deletes here are its
own. `CM_OURS` is set to 1 just before the lab's own `helm install`, and the
CRDs are deleted only when it is set, here and in the exit trap.

```bash
helm -n $C uninstall chaos-mesh --wait | head -1
[ -n "$CM_OURS" ] && kubectl delete $(kubectl get crd -o name | grep chaos-mesh.org) --wait=false | wc -l
kubectl delete ns $E $A $C --wait=false
docker rmi $TOOLS | head -1
```

<!-- gate: output -->
```
release "chaos-mesh" uninstalled
23
namespace "p11-16-etcd" deleted
namespace "p11-16-apps" deleted
namespace "p11-16-chaos" deleted
Untagged: p11-16-tools:lab
```

The `23` is the number of lines `kubectl` printed for the CRDs it deleted, one
per object. The namespace deletes use `--wait=false`, so the command returns
before the namespaces are gone.

### What did not work the first time

The lab took several runs to reach the output above. These are the failures,
in no particular order, and what changed after each. Two later changes came
from review: the refusal to run on a cluster that already has Chaos Mesh, and
the polled controller-log counts that control step 5a.

- A NetworkPolicy did not cut established flows. A new connection to a peer
  port from outside the policy was refused, but the connections opened before
  the policy kept working (step 4). The Kubernetes docs leave this to the
  network plugin
  ([NetworkPolicy][k8s-netpol]).
- Namespace-scoped Chaos Mesh never reconciled the NetworkChaos. The status
  stayed at `{"experiment":{}}`, the controller started no
  `networkchaos-pipeline` worker, and nothing was cut (step 5a). Cluster scope
  with the namespace filter worked. The cause was not isolated.
- The first cut looked healthy for 25 s, because the controller was not
  reconciling. The item above is the reason.
- Stray etcd client log lines were parsed as operations and produced a key with
  no name. The client is now silent, and the checker ignores any line that has
  no kind.
- The first explanation of a failed check listed the wrong operations and the
  wrong time axis. The checker now replays the longest valid order and prints
  the register.
- The CRD clean-up used a wrong `kubectl delete` form in an early run. Step 8 shows
  the form that worked.
- The first count of `networkchaos-pipeline` workers had no control, and the
  same count after the cluster-scoped install also read 0, because the
  workers start only after leader election. The count now polls for them.

### Cited, not run

These claims come from sources. The lab did not run them, and the chapter does
not present them as results.

- **Reproducing the CloudNativePG split-brain.** The Coroot write-up
  ([Nikolay Sivko, 2026-07-29][coroot], CloudNativePG 1.30.0) is read as a
  report. No CloudNativePG cluster was built here.
- **Jepsen's analyses.** None was re-run. The four reports in the last
  section, [etcd 3.4.3][jepsen-etcd] (2020-01-30),
  [Redis-Raft][jepsen-redis] (2020-06-23), [MongoDB 4.2.6][jepsen-mongo]
  (2020-05-15) and [TiDB 2.1.7][jepsen-tidb] (2019-06-12), are read as reports.
- **Fencing by a conditional update.** A write that carries the Lease's
  `resourceVersion` and gets a 409 when it is stale is cited as the alternative
  to the lab's `leaseTransitions` token. The fields are in the
  [Lease reference][lease-ref], and the conflict is in the
  [API concepts][api-concepts] page, as [11.08 section 6][11-08-lease] cites
  it. It was not run.
- **Kubernetes' own mitigation.** The `LeaderElectionRecovery` gate (alpha
  since v1.38) makes a controller manager that cannot renew stop writing, and
  the same [Leases concept page][leases-page] links to coordinated leader
  election. The lab runs Kubernetes 1.37.
- **A real pause.** Only `kill -STOP` is run, which cannot be caught
  ([signal(7)][signal7]). A garbage-collection stall or a throttled container
  is the realistic pause ([Kleppmann][kleppmann]), and throttling is in
  [19.02][19-02].
  No numbers for GC pauses or CFS quotas are given here.
- **Clocks, several hosts and the leader.** The lab cuts a follower on a
  one-node kind cluster, and every history timestamp comes from one host
  clock. Clock skew, a partition across several nodes and cutting the leader
  member were not run. [Jepsen's etcd report][jepsen-etcd] covers clock skew
  and partitions.
- **Why the namespace-scoped Chaos Mesh install does not reconcile.** The
  failure is recorded in step 5a, and the cause was not isolated. The mode is
  described on the [production installation page][chaos-install].
- **Whether kindnet's kube-network-policies runs in `StrictMode`.** The
  [source][knp-controller] says that option enforces policy on established
  connections. Only the behaviour seen in step 4 is claimed.
- **The API server's own read consistency.** It is left to
  [00.04](../00-foundations/04-control-plane-deep-dive.md).

## How it works under the hood

The test in this section has three parts, and each can be wrong in its own
way. A checker decides whether a recorded history could have happened
under a model. etcd's read paths decide what the clients see during a cut.
A Lease decides who may write, and it does so on each holder's own clock.
The sections below take the parts in that order. The last one reads the
published reports, which show what happens when one of the parts is trusted
without a test.

### What Porcupine decides

[Porcupine][porcupine] is a linearizability
checker written in Go. It takes two inputs. The first is an executable model:
an `Init` function that returns the starting state, and a `Step` function
that says whether an operation with a given input and output is allowed in a
state, and what the state becomes afterwards. The second is a history: a list
of operations. Each one records when the client called, when it returned, the
input it sent and the output it got.

The checker searches for one order of the operations that respects real time.
If operation A returned before operation B was called, A must come before B
in that order. Operations whose calls overlap may appear in either order. If
the search finds an order in which every step satisfies the model, the history
is linearizable. If every order fails, the answer is `Illegal`. If the search
does not finish inside the time limit, the answer is unknown, and the lab's
checker, which allows 30 s per key, prints "no verdict" and exits 1.

The lab's checker groups the operations by key and checks each key on its own,
because a register for one key does not depend on another. The history has
three keys, `k0`, `k1` and `k2`. The README's worked model is a read/write
register. Porcupine does not ship an etcd model, so the lab writes a per-key
register model with put, get and compare-and-swap. The README lists etcd among
the projects that use Porcupine, and etcd's own robustness tests inject network
partitions and failpoints and report `Linearization illegal` when a check
fails ([etcd tests/robustness][robustness]).

An operation that returned an error is a problem for the checker, because a
write that errored may or may not have taken effect. The lab gives such a write
a return time after every other operation in the history, so it overlaps
everything that began after it was called. The checker may place it anywhere
from its call onward, including last, where no read can see it, and it can
place it earlier when a later read needs its value. A read that failed says
nothing about the state, so the lab leaves failed reads out. Five linearizable
reads on the cut member hit their 2 s timeout and were left out of the
history.

Step 3 ran the checker on the clean history of 556 operations, and every key
passed. Step 5e ran it on the clean and the cut history together, 1,185
operations, and every key failed. The 89 serializable reads that the cut member
answered from its own state during the cut are the reason the combined history
fails. Step 5f skips them with `-skip-mode=s`, and the same history passes.

`NOT linearizable` is a statement about the recorded history and the model.
It is not a statement that the system is wrong in general. For this run, no
order of the 401 operations on `k0` obeys the register model. Two things can
produce that result. Either the system returned a value that no valid order
allows, or the model or the recording is wrong. A test has to rule out the
second before it blames the first. The model here is small and the lab checked
the clean history first for that reason.

### Why a cut member answers a serializable read

etcd reads are linearizable by default. The
[API guarantees][etcd-guarantees] page says
that clients "can configure a request's consistency mode to serializable,
which may access stale data with respect to quorum".
Linearized requests go through Raft. A serializable range request is
member-local: the member answers from the state it has applied, without asking
the rest of the cluster. The
[API reference][etcd-api] describes the same
split.

The [failure guide][etcd-failures] says what
happens when the cluster splits into a majority and a minority. "The majority
side becomes the available cluster and the minority side is unavailable". "The
leader on the minority side steps down and the majority side elects a new
leader". When the partition clears, the minority recovers from the leader.

The timing defaults come from the
[tuning guide][etcd-tuning]: a heartbeat interval of
100 ms and an election timeout of 1000 ms. The guide adds that election
timeouts must be at least ten times the round-trip time.

On the cut member the lab saw the following. The member still reported a
leader in `endpoint status`. A quorum write through that member failed with
`context deadline exceeded`, and so did a linearizable `get`. A serializable
`get` returned the old value until the partition healed, and then the new one.
The failures page says the leader on the minority side steps down. The cut
member in this run was a follower, and its status still named a leader. This
chapter reports that as an observation from the run and does not offer a cause
for it.

The practical rule follows from the docs. A read is only as current as the
path it takes. Decide per read which consistency you need, and make the test
check the history that the reads produced, not the answer the client
assumed.

### Leases, elapsed time and the gap

A Lease is an object in the `coordination.k8s.io/v1` API. Its fields are
`holderIdentity`, `leaseDurationSeconds`, `leaseTransitions`, `acquireTime`
and `renewTime`
([Lease reference][lease-ref]).
The reference defines `leaseDurationSeconds` as "a duration that candidates
for a lease need to wait to force acquire it. This is measured against the
time of last observed renewTime".

That definition is the key to the mechanism. A candidate does not compare
`renewTime` with its own wall clock to decide that the holder has expired. It
records when it last saw `renewTime` change, and it counts elapsed time from
that moment on its own clock. Two hosts with different clocks each reach their
own verdict from elapsed time, and neither needs the clocks to show the same
time.

The client library sets three timings for the holder: the lease duration, the
renew deadline and the retry period. Chapter 11.14 explains them, what each
trades and the validation rules in
[11.14, lease timing](14-controller-engineering-and-testing.md#lease-timing-three-numbers-and-what-each-trades). The lab uses 10 s,
7 s and 2 s, which pass those rules.

What is new here is what a pause does to them. A short lease replaces a
holder that is only stalled, for example by a long garbage-collection pause, a
CPU throttle or a `SIGSTOP`, if the stall is longer than the lease. The holder
still believes it leads during that time. A running holder that cannot renew in
time stops leading before the lease expires for everyone else. A paused holder
is not running to notice anything. In the drill it logged `stopped leading`
only about 7 s after it resumed, and that is the gap.

The gap is the time between the holder's last good renewal and the moment the
holder notices it has lost the lease. In the drill the holder was stopped for
24 s, with a 10 s lease, and step 6a shows what followed. The Lease moved to
the second replica with `leaseTransitions` at 1. After the resume the old
holder wrote twice more, as writes 2 and 3, and both landed in the store
between the new holder's writes. It logged `stopped leading` about 7 s after it
resumed, which is its renew deadline. Those two writes were stale. This drill
had no fence in the store, so the store accepted them.

Offsets between clocks do not matter, but clocks that run at different rates
do. A candidate whose clock runs fast reaches the lease duration early and can
take over while the holder still believes it has time left. The package
comment says the tolerance is set by `LeaseDuration` and `RenewDeadline`: the
ratio of the two is about the largest ratio of time passed on the fastest node
to time passed on the slowest that the election tolerates. The lab did not
test clock rates.

The lab's history timestamps come from one host clock. A test that runs on
several hosts cannot assume that, and this lab did not run one. The elapsed
time argument above is what makes a multi-host test possible in principle.
The lab does not measure it.

Chapter [11.14](14-controller-engineering-and-testing.md) covers the graceful
handover: the leader releases the Lease when it is cancelled, so the next
candidate does not wait for the lease to expire. This section is the
ungraceful one. The holder does not release anything. The only thing that
ends its leadership is the lease running out, and the only protection against
its late writes is one the store enforces. Kubernetes describes a related
gate, `LeaderElectionRecovery` (alpha since v1.38), in its
[Leases concept page][leases-page]. The lab runs on Kubernetes 1.37, so the
gate is not part of this run, and 11.14 covers it.

The Leases page also says that kube-controller-manager and kube-scheduler use
Leases so that one instance is active. The `leaderelection` package states the
limit outright: "This implementation does not guarantee that only one client is
acting as a leader (a.k.a. fencing)".

### Fencing tokens

Martin Kleppmann's post
["How to do distributed locking"][kleppmann]
(2016-02-08) describes the failure in the drill above. A client can pause, for
example in a long garbage-collection stall, past its lease. It still believes
it holds the lock, and it can still write. The fix he describes is a fencing
token: "a number that increases". Each grant of the lock carries a larger
number, and the storage service keeps the highest number it has seen and
refuses any write with a lower one.

The fence has to be checked by the store. A lock holder that checks its own
lease is not enough, because the holder is the one that is paused. The Jepsen
report on etcd 3.4.3 shows the same thing from another side. Jepsen found that
"Multiple processes can hold an etcd lock concurrently, even in healthy
clusters with perfectly synchronized clocks". With two-second lease TTLs, five
processes and a pause every five seconds, it could reliably lose about 18% of
the acknowledged updates in a lock-protected set, and its lock test found that
1, 2 and 3 s TTLs generally failed to give mutual exclusion. Its advice is to
have the protected resource check a monotonic fencing token
([Jepsen, etcd 3.4.3][jepsen-etcd]).

The lab follows that advice on top of a Lease. The elector writes a token with
its protected write, and the store keeps the largest token it has seen. In the
run, the token matched `leaseTransitions`: 0 for the first holder and 1 for the
second. The fenced drill in step 6b runs the same pause again with the check on,
and the store refused the old holder's writes 2 and 3. The check is the
difference between the two drills, and the rest of the setup is the same.

The Kubernetes API offers another way to refuse a stale writer, which this lab
did not run. A conditional update succeeds only if the object's
`resourceVersion` is still the one the writer read. A writer that paused and
read an older version then fails its update, so it cannot overwrite the new
holder's data. This works when the protected data is itself a Kubernetes
object. A token that the store checks, as in the lab, also works for data
outside the API.

Whichever mechanism you use, the test has to show it working. Pause the holder,
let the lease pass, resume the holder, and check that its late write is
refused. A test that only shows the new holder writing proves nothing about the
old one.

### Reading Jepsen and vendor claims

Every report below is a claim about one version, one configuration and one set
of faults. Read the version first, then the configuration, then the faults.
A phrase such as "by construction" or "guarantees" is a claim about histories,
so ask which history would show it false. For "a lease holder cannot write
after it has lost the lease", that history is one where a paused holder writes
after the new holder has taken over, and step 6a recorded one. The Jepsen etcd
report found histories of that kind for locks.

The reports below each give one finding. Use the links for the details.

- [Jepsen, etcd 3.4.3][jepsen-etcd], 2020-01-30:
  key-value operations stayed strict serializable under faults, the optional
  serializable read was stale as documented, and etcd locks did not give
  mutual exclusion.
- [Jepsen, Redis-Raft 1b3fbf6][jepsen-redis],
  2020-06-23: the report lists 21 issues, among them split brain with lost
  updates, total data loss on failover, and stale reads.
- [Jepsen, MongoDB 4.2.6][jepsen-mongo], 2020-05-15:
  transactions defaulted to a local read concern and a `w:1` write concern,
  which allowed lost writes and dirty reads.
- [Jepsen, TiDB 2.1.7][jepsen-tidb], 2019-06-12: two
  automatic retry mechanisms re-applied conflicting transactions by default,
  which caused read skew and lost updates.

A vendor write-up is a claim too, and it is useful for the same reason. Nikolay
Sivko's
["Reproducing split brain on CloudNativePG"][coroot]
(Coroot, 2026-07-29) tested CloudNativePG 1.30.0 with the primary isolated.
[Chapter 13.03][c13-03-how] summarises the write-up. On defaults, the old
primary kept accepting writes for 177 seconds after the new one was promoted.
The question to ask of it is the one above: which history would show two
primaries writing at once, and did the test record one?

## Production notes

> **In production:** run the checker in CI, on kind, against a system you
> operate. The lab script took about 6 minutes on a 4 vCPU runner (the
> `Run the lab` step of the job log), short enough to run on every change to
> the elector or the store's key layout.

> **In production:** keep fault tooling in its own namespace, off any cluster
> you cannot afford to cut. Chaos Mesh in cluster scope holds cluster-level
> rights, and its daemon is privileged. The `p11-16-chaos` entry in the
> exceptions registry expires 2027-06-30. That entry records a choice. It is
> not a reason to run the tool everywhere.

> **In production:** put a fence in the store for anything a Lease-elected
> controller writes outside the API server. client-go's package comment says:
> "This implementation does not guarantee that only one client is acting as a
> leader (a.k.a. fencing)." The Lease says who holds it. It does not stop a
> paused holder from writing. The store has to refuse the old token.

> **In production:** choose the read consistency for each read, and record
> why. The etcd default is linearizable. A serializable read may return stale
> data with respect to quorum, and the cut member returned exactly that. Keep
> the choice beside the call, with a comment on what a stale answer costs.

> **In production:** alert on `leaseTransitions`, not on the holder's name.
> In this lab the holder name is the Pod name, which changes on every restart.
> The count rises at each change of hands, which is the event you want to see.

> **In production:** do not trust one clean run, and do not read a status
> field as health. The Chaos Mesh controller in step 5a reported no workers,
> and the member cut in step 5b still reported `hasLeader=true`. A field
> shows what a component last believed. A quorum write or a checked history
> shows that the path works.

## Quick Reference

Every command here ran in the recorded lab, and every form is a secure one:
the checker runs with no network, a read-only root file system and no
capabilities, and the fault tool is scoped to an annotated namespace. The
variables and the `ec` and `st` helpers are the ones the lab header lists.
The other helpers (`lease_line`, `short_logs`, `isolate`, `heal`) are defined
in the lab script, at the step that first uses them.

### Check whether a NetworkPolicy reaches a member

```bash
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
kubectl -n $E label pod probe etcd-peer=true && sleep 2
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
```

The first connect fails (`exit=1`) and the second succeeds (`exit=0`). Step 4
shows that this tests new connections only.

### Read from one member, with and without quorum

```bash
ec $MIN get /p11-16/probe --print-value-only --command-timeout=5s   # linearizable
ec $MIN get /p11-16/probe --print-value-only --consistency=s        # serializable
```

On a member cut off from its peers the first fails with `context deadline
exceeded` and the second returns the old value.

### Check member health during a cut

```bash
st $MIN; st $MAJ1
ec $MIN endpoint health --command-timeout=3s
ec $MAJ1 endpoint health --command-timeout=3s
```

A status line can still name a leader. `endpoint health` commits a write, so
it fails on the cut member.

### Scope the fault tool to a namespace and check the controller

```bash
kubectl annotate namespace $E chaos-mesh.org/inject=enabled
kubectl -n $C get pods -o custom-columns=POD:.metadata.generateName,READY:.status.containerStatuses[0].ready,PRIVILEGED:.spec.containers[0].securityContext.privileged
kubectl get clusterrolebinding -o name | grep chaos-mesh-chaos-controller-manager
```

The install uses `clusterScoped: true` with
`controllerManager.enableFilterNamespace: true`, and the values file is in
step 5a.

### A partition

The manifest the lab applied. It is a chaos object, not a Pod, so the Pod
baseline has no fields to set here. The `target` lists the two members that
stay, so the cut is between members and client traffic from the apps namespace
still reaches etcd-1. Heal by deleting the object.

```yaml
apiVersion: chaos-mesh.org/v1alpha1
kind: NetworkChaos
metadata: {name: cut-etcd-1, namespace: p11-16-etcd}
spec:
  action: partition
  mode: all
  selector:
    pods: {p11-16-etcd: [etcd-1]}
  direction: both
  target:
    mode: all
    selector:
      pods: {p11-16-etcd: [etcd-0, etcd-2]}
```

### Record the history and check it

The checker reads the history on standard input. It exits 0 when every key is
linearizable and 1 when one is not. `-skip-mode=s` leaves out the serializable
reads.

```bash
CHECK="docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker"
cat clean.jsonl | $CHECK; echo exit=$?
cat clean.jsonl cut.jsonl | $CHECK; echo exit=$?
cat clean.jsonl cut.jsonl | $CHECK -skip-mode=s; echo exit=$?
```

### Pause the holder and read the Lease

```bash
H=$(kubectl -n $A get lease p11-16-elector -o jsonpath='{.spec.holderIdentity}')
cid=$(kubectl -n $A get pod "$H" -o jsonpath='{.status.containerStatuses[0].containerID}'); cid=${cid#containerd://}
pid=$(docker exec "$NODE" crictl inspect --output go-template --template '{{.info.pid}}' "$cid")
docker exec $NODE kill -STOP $pid
docker exec $NODE sh -c "grep State /proc/$pid/status"
sleep 24                      # longer than the 10 s lease
lease_line
docker exec $NODE kill -CONT $pid
```

### The fenced write

The store holds one fence key. A write goes through only when the fence still
equals the writer's token, and otherwise the transaction reads the fence back.
Step 6b has the claim that raises the fence for a new holder.

```go
r, err := ec.Txn(ctx).If(clientv3.Compare(clientv3.Value(fenceKey), "=", fence)).Then(ops...).
	Else(clientv3.OpGet(fenceKey)).Commit()
```

### Checklist

- [ ] The checker runs in CI on kind, against a system you operate.
- [ ] Each etcd read names its consistency in the code, and the reason is
  written beside it.
- [ ] Fault tooling sits in its own labelled namespace, recorded in the
  exceptions registry with an expiry.
- [ ] Chaos Mesh is cluster scoped only where it must be, with
  `enableFilterNamespace` on and the target namespace annotated.
- [ ] Any write a Lease holder makes outside the API server passes a fence
  check in the store.
- [ ] The leadership alert fires on `leaseTransitions`, not on the holder.
- [ ] One passing run is not evidence, and a status field is not a health check.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. Five linearizable reads on the cut member failed, and the checker left them
   out. The serializable reads on the same member returned values, and the
   checker failed the history. Why does the first kind pass and the second
   kind fail?

    <details><summary>Show answer</summary>

    A failed read returned no value, so it told the checker nothing about the
    register, and the checker reported it as left out. A serializable read
    returned a value, so the checker had to place it in an order. The value,
    for example `w2-132` on `/p11-16/hist/k0`, was one the majority no longer
    held, and the checker found no order that respects real time and explains
    it. Skipping those reads with `-skip-mode=s` makes the same history pass.

    </details>

2. After the pause, the stale holder wrote twice, not once. Why?

    <details><summary>Show answer</summary>

    The elector reads its `leading` flag once per write, before a six-second
    preparation, and the flag clears only when client-go calls
    `OnStoppedLeading`. The holder was stopped mid-preparation, so write 2 went
    out right after the resume with no check. Write 3 began its preparation
    before the flag cleared, about 7 seconds after the resume, which is the
    renew deadline. The unfenced store had no fence to refuse either write.

    </details>

3. Why does `leaseTransitions` work as a fencing token, and what breaks it?

    <details><summary>Show answer</summary>

    It counts the transitions of the Lease between holders, so a newer holder
    carries a higher number, and the store can refuse anything lower. In step 6b
    the store held fence 1 and refused token 0 twice. It breaks when nothing
    checks it: in step 6a the store held no fence and stored the old holder's
    writes. It protects only the store that checks it, not a call to another
    service. The counter also belongs to the Lease object, and a new Lease
    started again at 0 in step 6b.

    </details>

4. Why is the Chaos Mesh namespace privileged, and what did cluster scope plus
   the namespace filter add and cost?

    <details><summary>Show answer</summary>

    The chaos-daemon needs `hostPID`, a `hostPath` mount of the runtime socket,
    `/sys` and `/lib/modules`, and a privileged container, to enter a target
    Pod's namespaces. `restricted` forbids all of these. Cluster scope let the
    controller reconcile NetworkChaos in the target namespace, which the
    namespace-scoped install did not do here. The filter
    (`enableFilterNamespace`, with the `chaos-mesh.org/inject=enabled`
    annotation) limits where faults land. It does not narrow rights: the install
    created two ClusterRoleBindings, so the controller still holds cluster-level
    access.

    </details>

5. A NetworkPolicy has been applied, and an established connection still
   carries traffic. What do the Kubernetes docs say, and what did the lab show?

    <details><summary>Show answer</summary>

    The NetworkPolicy page says the effect on an existing connection is
    implementation defined: the network plugin decides. The lab showed a new
    connection from outside the policy refused (`exit=1`), and the same Pod,
    labelled in, allowed (`exit=0`). After the label came off etcd-1, its
    linearizable read kept working for the 45 seconds the lab polled, which the
    lab read as the established peer connections surviving. So on kind v0.33.0
    with kindnet, the flow was not cut, and the partition needed Chaos Mesh. The
    lab did not read whether kindnet enables its strict mode.

    </details>

6. A vendor says its database avoids split brain by construction. Which
   history do you record?

    <details><summary>Show answer</summary>

    Record what the clients did and saw: each call with its start and end
    times, its outcome and any value returned, from every client. Include the
    reads sent to a cut or lagging member, failed or stale. Then check that
    history against a model of the behaviour you want. A design claim is not
    evidence. Coroot's CloudNativePG report shows the gap: on default settings
    its isolated primary kept accepting writes for 177 seconds after its
    replacement was promoted.

    </details>

## Further reading

- **Jepsen, _etcd 3.4.3_ (2020-01-30)**: strict serializable key-value
  behaviour under partitions and pauses, no mutual exclusion from locks, and
  the advice to check a monotonic fencing token.
  [jepsen.io/analyses/etcd-3.4.3][jepsen-etcd]
- **Jepsen, _Redis-Raft_ (2020-06-23)**: twenty-one issues, among them split
  brain with lost updates, total data loss on failover and stale reads.
  [jepsen.io/analyses/redis-raft-1b3fbf6][jepsen-redis]
- **Jepsen, _MongoDB 4.2.6_ (2020-05-15)**: transactions that did not reliably
  give snapshot isolation, with defaults that allowed lost writes and dirty
  reads.
  [jepsen.io/analyses/mongodb-4.2.6][jepsen-mongo]
- **Jepsen, _TiDB 2.1.7_ (2019-06-12)**: read skew and lost updates from two
  automatic retry mechanisms, gone in testing when the retries were off.
  [jepsen.io/analyses/tidb-2.1.7][jepsen-tidb]
- **Martin Kleppmann, "How to do distributed locking" (2016-02-08)**: a paused
  client can still write, and the fix is a fencing token the storage checks.
  [martin.kleppmann.com][kleppmann]
- **Anish Athalye, Porcupine**: the linearizability checker the lab runs.
  [github.com/anishathalye/porcupine][porcupine]
- **etcd, _API guarantees_**: what a serializable read may return.
  [etcd.io/docs/v3.6/learning/api_guarantees][etcd-guarantees]
- **etcd, _Failures_**: how the minority side behaves during a partition.
  [etcd.io/docs/v3.6/op-guide/failures][etcd-failures]
- **client-go, `leaderelection`**: the fencing comment and the lease timings.
  [leaderelection.go at v0.37.2][leaderelection-gh]
- **Chaos Mesh, _Simulate network chaos on Kubernetes_**: `action: partition`,
  `direction` and `target`.
  [chaos-mesh.org/docs][chaos-network]
- **Kubernetes, _Network Policies_**: how a policy change affects an existing
  connection, the reading behind question 5.
  [kubernetes.io/docs/concepts/services-networking/network-policies][k8s-netpol]
- **Martin Kleppmann, _Designing Data-Intensive Applications_**: the chapters
  on the trouble with distributed systems and on consistency, which set out
  the failure models and read guarantees this chapter tests.

[11-08-lease]: 08-ha-control-plane-and-etcd.md#6-component-leader-election-the-lease
[api-concepts]: https://kubernetes.io/docs/reference/using-api/api-concepts/
[args-doc]: https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/
[c13-03]: ../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md
[c13-03-how]: ../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md#how-it-works-under-the-hood
[chaos-chart]: https://charts.chaos-mesh.org/
[chaos-install]: https://chaos-mesh.org/docs/production-installation-using-helm/
[chaos-network]: https://chaos-mesh.org/docs/simulate-network-chaos-on-kubernetes/
[chaos-releases]: https://github.com/chaos-mesh/chaos-mesh/releases
[coroot]: https://coroot.com/blog/reproducing-split-brain-on-cloudnativepg/
[etcd-api]: https://etcd.io/docs/v3.6/learning/api/
[etcd-failures]: https://etcd.io/docs/v3.6/op-guide/failures/
[etcd-guarantees]: https://etcd.io/docs/v3.6/learning/api_guarantees/
[etcd-security]: https://etcd.io/docs/v3.6/op-guide/security/
[etcd-tuning]: https://etcd.io/docs/v3.6/tuning/
[jepsen-etcd]: https://jepsen.io/analyses/etcd-3.4.3
[jepsen-mongo]: https://jepsen.io/analyses/mongodb-4.2.6
[jepsen-redis]: https://jepsen.io/analyses/redis-raft-1b3fbf6
[jepsen-tidb]: https://jepsen.io/analyses/tidb-2.1.7
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[kind-0-24]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.24.0
[kind-0-33]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[kleppmann]: https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html
[knp-controller]: https://raw.githubusercontent.com/kubernetes-sigs/kube-network-policies/main/pkg/dataplane/controller.go
[kubeadm-const]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/cmd/kubeadm/app/constants/constants.go
[leaderelection]: https://raw.githubusercontent.com/kubernetes/client-go/v0.37.2/tools/leaderelection/leaderelection.go
[leaderelection-gh]: https://github.com/kubernetes/client-go/blob/v0.37.2/tools/leaderelection/leaderelection.go
[lease-ref]: https://kubernetes.io/docs/reference/kubernetes-api/cluster-resources/lease-v1/
[leases-page]: https://kubernetes.io/docs/concepts/architecture/leases/
[porcupine]: https://github.com/anishathalye/porcupine
[robustness]: https://github.com/etcd-io/etcd/tree/main/tests/robustness
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50898084875
[signal7]: https://man7.org/linux/man-pages/man7/signal.7.html
[19-02]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[11-08-9a]: 08-ha-control-plane-and-etcd.md#9a-two-of-three-down-what-fails-and-what-still-answers
[lab-script]: ../examples/security-lab/labs/11-16.sh
[lab-evidence]: ../examples/security-lab/evidence/11-16.txt
