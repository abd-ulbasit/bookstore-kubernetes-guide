# gRPC, streaming and a retry storm at the gateway

> A gRPC client keeps one connection open, a stream lives as long as its
> timers allow, and a retry is a request the backend never asked for. This
> chapter shows how each of those goes wrong at a gateway, and what limits it.

**Estimated time:** one read, then the lab, which runs as a script. The
script took about 14 minutes on the recording run. The second script,
steps 20a to 20h, took about 3 minutes on the recording run.

**Tier:** A, a kind cluster on one machine. Run the lab only against a
cluster you own. It refuses to run against a kubectl context that does not
start with `kind-`. It needs a fresh kind cluster, not the one from
[02.05](05-gateway-api.md). The lab brings its own Gateway API CRDs and
deletes them at the end, and 02.05 leaves v1.7.0 standard CRDs that the
lab's bundle will not replace. The script exits with status 2 if the cluster
already has a Gateway API CRD, the `envoy-gateway-system` namespace or the
`p02-08-app` namespace. The second script, in Part C, exits with status 2 on
the same conditions and for its own namespace, `p02-08-retries`.

**Prerequisites:**

- [02.02 Services](02-services.md): per-connection balancing by kube-proxy.
  Linked here, not repeated.
- [02.04 Ingress](04-ingress.md) and [02.05 Gateway API](05-gateway-api.md):
  the routing background that the gateway in this chapter builds on.
- [02.06 Network policies](06-network-policies.md) and
  [02.07 The service data path](07-service-data-path.md): which Pods may
  connect, and the path a request takes through a Service.
- [06.05 Reliability and disruptions][r0605] covers drains and graceful
  shutdown. Linked here, not repeated.
- [11.04 Service mesh](../11-advanced-production-patterns/04-service-mesh.md)
  covers mesh design. Linked here, not repeated.
- [01.01 Pods](../01-core-workloads/01-pods.md): the baseline every workload
  in this chapter carries.
- [00.07 Local cluster setup](../00-foundations/07-local-cluster-setup.md):
  how to make the kind cluster the lab runs on, and the restricted-default
  Pod Security configuration it uses.

**You'll know after this:**

- say why an L4 Service pins a gRPC client to one Pod, and what an L7 gateway
  changes about that
- find each timer on a stream's path, and set the one that cuts it
- tell a stream that was cut from one that ended, using the stream's own final
  event and not the HTTP status
- count the attempts a retry policy adds, and cap them with a retry budget
- see jitter spread a cohort of retries, and read it as the busiest 100 ms
  window
- pass a deadline down two hops and count the backend work it saves
- name the install checks that keep the gateway from becoming an unpinned,
  privileged addition to the cluster

<!-- tags: networking, grpc, http2, streaming, gateway-api, envoy, retries,
     resilience, security -->

## Why this exists

Most of the services in Part 02 move short requests. gRPC and server-sent
events are different. Each holds one HTTP/2 connection open and sends many
messages on it. That breaks three things the earlier chapters take for granted.

The first is balancing. A Service works at layer 4, so it balances
connections, not requests. kube-proxy picks a backend when the TCP connection
opens. HTTP/2 then carries every RPC of that client on the same connection, so
the client stays on one Pod until the connection ends. The Kubernetes project
wrote about this surprise in
[gRPC load balancing on Kubernetes without tears][k8s-grpc].

The second is streams. A stream is a request seen from the other side. A call
that runs for a minute is a stream that runs for a minute, and every timer on
its path limits how long it can live. Envoy's route request timeout defaults
to 15 seconds, and its stream idle timeout defaults to 5 minutes. Envoy
Gateway changes the second one when a route sets a request timeout (step 10).
So a stream can be cut by a timer nobody remembers setting.

The third is retries. A retry is a request the backend did not ask for. The
SRE book gives the arithmetic: three layers that each retry three times (four
attempts each) can make 64 attempts (4^3) on the database
([Addressing cascading failures][sre]). Steps 20c to 20f of the lab measure
it.

The lab runs Envoy Gateway v1.10.1. The release pairs with Envoy proxy
distroless-v1.40.x, Gateway API v1.6.1 and Kubernetes v1.34 to v1.37, and it
reaches end of life on 2027/05/05
([release matrix][matrix]). Every measured number in the sections below comes from
the recorded lab transcript, and each one is labelled with its step. Defaults
and limits are cited to their source.

This chapter teaches the gateway's side of these three problems. Per-connection
balancing is in [02.02](02-services.md), drains are in
[06.05](../06-production-readiness/05-reliability-and-disruptions.md), and
mesh design is in
[11.04](../11-advanced-production-patterns/04-service-mesh.md).

## Mental model

Four rules cover the rest of the chapter.

- **A connection is balanced once.** An L4 Service chooses a Pod when the
  connection opens. A gateway that reads gRPC routes (GRPCRoute) chooses per
  stream, so one client connection can reach several Pods. The gRPC project
  describes the trade-off in
  [its load balancing guide][grpc-lb]. A proxy spreads one client's streams
  over several backends. Client-side balancing removes the extra hop, but it
  needs a client you trust.
- **Every timer is a stream limit.** The route request timeout, the stream
  idle timeout, the maximum stream duration, the maximum connection duration
  and the Pod's drain all end a stream. Set each one on purpose. A route
  timeout of `0s` turns the request timeout off, and in Envoy Gateway it turns
  the route's idle timer off too (step 10), so set a `streamIdleTimeout` that
  a quiet stream must beat.
- **A stream that stopped is not a stream that finished.** Only the
  application's own final event tells you the work ended. In steps 9, 13 and 14
  every stream that was cut or stopped shows `done_event=False`. What the HTTP
  layer adds depends on the client. This lab's reader raised `IncompleteRead`
  for the chunked bodies that Envoy and a deleted Pod ended without a final
  chunk, and it saw a clean end for the `sse-bye` stream that the server ended
  on purpose after 6 of 30 events. A close-delimited body has no final chunk,
  so any client sees only a closed connection. Do not rely on the transport
  error: check the final event.
- **A retry is extra load, and retries stack.** A retry budget limits the
  retries that run at the same time. It does not limit retries per second.
  In Envoy the budget defaults to 20 percent of active and pending requests,
  with a floor of 3 concurrent retries. A retry set on the HTTPRoute also takes
  precedence over a BackendTrafficPolicy retry from Envoy Gateway v1.3 on, so
  check which one is in force.

The mechanics are in the Envoy docs for
[stream timeouts][envoy-idle] and
[circuit breaking and retry budgets][cb-arch].

## Threats and controls

Each row is a threat this chapter's lab reproduces, or one it cites without
running. The step numbers refer to the lab transcript.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Pinned load: one HTTP/2 connection sends every RPC to one Pod, and an uneven rollout leaves old connections where they were (steps 5, 8) | A GRPCRoute on the gateway balances each call. A server-side maximum connection age makes clients reconnect and balance again | [02.05](05-gateway-api.md) |
| A stream that stopped early and is taken for a finished one: `done_event=False` on every stopped stream, with `http_end=cut (IncompleteRead)` for some and `http_end=clean` for the deliberate `bye` (steps 9, 13, 14) | Explicit route and idle timers, a bye event from the server before it stops, and a client check on the stream's own final event | [06.05](../06-production-readiness/05-reliability-and-disruptions.md) |
| Retry storm: three retries on 5xx turn 400 client requests into 1600 backend requests (step 16) | A retry budget at 20 percent of concurrent requests, which brings it to 488 (step 17) | [Handling overload][sre-overload] |
| Retries at three layers multiply: 27 requests at the backend for one client request (step 20e) | Retry at one layer; where a layer must retry, give it a budget ([step 20f](#step-20f-a-retry-budget-at-every-layer)) | [Handling overload][sre-overload] |
| A request outlives its caller: 10 calls left 30 tries and 150.0 s of backend work (step 20d) | Pass the remaining time on in a header, and stop when it is gone | [gRPC deadlines][grpc-deadlines], [Addressing cascading failures][sre] |
| A bad Pod serves a share of traffic: 168 of the 468 upstream requests went to it (step 18) | Passive health checking ejects a Pod after consecutive 5xx responses; the bad Pod then got 4 of 304 (step 19) | [06.05](../06-production-readiness/05-reliability-and-disruptions.md) |
| Unbounded streams hold gateway resources (steps 9 to 11) | Set the route timeout on purpose, and set a stream idle timeout beside it | [02.05](05-gateway-api.md) |
| Plaintext h2c between gateway and backend (cited, not run) | Declare the protocol with `appProtocol: kubernetes.io/h2c` only where the backend speaks cleartext HTTP/2, and encrypt the hop with BackendTLSPolicy. Not run in this chapter | [Service appProtocol][app-proto] |
| Any Pod in the namespace reaches the backends | A default-deny ingress policy and one allow for the clients and the proxy Pods. A call from a Pod outside the list timed out (step 3) | [02.06](06-network-policies.md) |
| The proxy Pods are a workload with their own gaps: no `readOnlyRootFilesystem` (step 4) | Read the proxy Pod's securityContext, write the exception down, and keep the namespace at `restricted` so a privileged override is refused | [01.01](../01-core-workloads/01-pods.md) |
| Unpinned third-party install (steps 1, 2) | Check the release's `install.yaml` against its published SHA-256, pin the controller and proxy images by digest, and label the namespace `restricted` before the install | [01.01](../01-core-workloads/01-pods.md) |

The install row needs the digests. GitHub publishes the SHA-256 digest of
`install.yaml` for v1.10.1:

`sha256:fee298f4b50aecf1e61a356ca89df7efa12b07e897ed1e1a86f57e9fbe0ffb70`

The controller image `envoyproxy/gateway:v1.10.1` resolves to:

`sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd`

The release's default proxy image is an Envoy distroless-v1.40.2 build, pinned
by digest in the [v1.10.1 API source][proxy-img]. The controller and certgen
Pods in `install.yaml` already run with a restricted-compatible
securityContext, so the namespace admits them at `restricted`.

Chapter [12.06][ch-12-06] covers model serving, which also keeps responses
open, so the same timers matter there. Part 12 returns to long-lived streams
in chapter [12.15][ch-12-15].

## Diagrams

### Where a connection is balanced and where a stream can be cut (Mermaid)

The top path is an L4 Service. The client's one connection goes to one Pod, and
it stays there. The bottom path is a gateway. The client's one connection goes
to the gateway, and the gateway picks a Pod for each stream. The dotted arrows
are the ways a stream ends early.

```mermaid
flowchart LR
    subgraph svcpath["Service path (L4)"]
        c1["gRPC client"] -->|"one connection"| s1["ClusterIP Service"]
        s1 -->|"picked once, at connect"| a1["Pod A"]
        a1 -. "Pod stops: stream cut" .-> c1
    end
    subgraph gwpath["Gateway path (L7, GRPCRoute)"]
        c2["gRPC client"] -->|"one connection"| g2["Gateway proxy"]
        g2 -->|"picked per stream"| a2["Pod A"]
        g2 -->|"picked per stream"| b2["Pod B"]
        g2 -. "route or idle timer, or gateway Pod stops: stream cut" .-> c2
    end
```

On the service path, a Pod that stops ends every stream the client has open on
it. On the gateway path, the gateway can spread the streams, but its own
timers and its own Pod can still end them. Steps 13 and 14 cut streams this
way: the backend Pod and the gateway Pod were both deleted during a stream.

### One failing backend, with and without a budget (ASCII)

The lab sends 400 requests, 40 at a time, to a backend that answers 503 after
100 ms. It counts the requests the backend Pod receives. The diagram shows the
three runs of steps 15 to 17. Part C has the commands and the captured output
for each.

```
   400 client requests, 40 at a time, every one answered 503

   no retries (step 15)
   client --> gateway --> shop-bad     400 backend requests   1.00 per call

   three retries, no budget (step 16)
   client --> gateway --> shop-bad    1600 backend requests   4.00 per call
                                       ^ the backend takes four times the load

   three retries, budget of 20 percent (step 17)
   client --> gateway --> shop-bad     488 backend requests   1.22 per call
                                       ^ the budget caps the extra load
```

A budget does not remove the failure. It limits the extra load while the
backend is failing. Step 19 is the control that takes the bad Pod out of
rotation, by passive health checking.

The three runs differ in one thing: the retry policy and the budget. The client
sees 503 in every run, because the only backend Pod in them fails every
request. Only the count at the backend changes.

## Hands-on: gRPC, streams and a retry storm at the gateway

This section sets up the lab. You install Envoy Gateway into a namespace that
is labelled `restricted` before anything else runs in it. Then you start a
gRPC client, a few backends and an nginx hop behind a Gateway. The later
steps of the lab measure what the gateway does to streams and retries.

Steps 1 to 4 show no failure. The failures the lab hit before its numbers
settled are listed under "What did not work the first time", after step 4.
They are history, not steps you run.

**Start here directly.** From the repository root, `make lab-start CH=02.08`
makes a fresh cluster for this lab, `bookstore-02-08`, and leaves your
`bookstore` cluster alone ([how it works](../examples/labs/README.md)). Then run
the script as below, without the two `kind` commands.

**Run it with its script.** The step blocks below show what
[labs/02-08.sh](../examples/security-lab/labs/02-08.sh) runs, and in the second
half of Part C what
[labs/02-08-retries.sh](../examples/security-lab/labs/02-08-retries.sh) runs,
so do not paste them as they stand. The steps below are its commentary. Make a
fresh kind cluster with the restricted-default configuration of
[00.07](../00-foundations/07-local-cluster-setup.md), and not the cluster from
[02.05](05-gateway-api.md). The cluster config mounts a file by a path
relative to `full-guide/`, so create the cluster from there, and run the
script from the repository root:

```bash
(cd full-guide && kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml)
bash full-guide/examples/security-lab/labs/02-08.sh
kind delete cluster --name bookstore
```

The script needs `docker` with a local engine (it exits with status 2 when
`DOCKER_HOST` or the Docker context points at a remote one), `kubectl`, `curl`
and `python3` on the machine that runs it. It downloads ingress2gateway and
the Envoy Gateway manifest, and the Pods pull their images and Python wheels,
so the machine needs internet access. It deletes what it installed when it
ends, and you delete the kind cluster yourself. The recording ran the lab
host's own harness, which builds the cluster with an etcd that skips fsync
because that disk is slow. That patch is for disposable clusters only.

**Check your work.** To keep the result of the run for a closer look, set
`LAB_KEEP=1`. The script then skips its cleanup, and from the repository root
`make lab-check CH=02.08` tells you which points hold and which do not yet:

```bash
LAB_KEEP=1 bash full-guide/examples/security-lab/labs/02-08.sh
```

### Lab header

This is a Tier A lab: one kind cluster with one node, built from the pinned
versions below. Every output block in this section is copied from the lab's
recorded transcript.

- Kubernetes v1.37.0 on kind v0.33.0. The node image is pinned by digest in
  `examples/security-lab/kind`. The node runtime is containerd 2.3.4.
- kubectl v1.37.2. The transcript header also lists Helm v3.22.1, which this
  lab does not use.
- Envoy Gateway v1.10.1, installed from its `install.yaml` release asset.
- Gateway API v1.6.1 CRDs from the experimental channel, as bundled in
  `install.yaml`.
- The proxy is `docker.io/envoyproxy/envoy:distroless-v1.40.2`, pinned by
  digest:
  `sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded`
- The client and backends run `python:3.13-slim`, pinned by index digest:
  `sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7`
- The HTTP hop runs `nginx/nginx-unprivileged:1.31.11-alpine`, pinned by
  digest:
  `sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55`
- The Python client uses grpcio 1.86.0, installed with pip from hashed wheels.
- ingress2gateway v1.2.0, for the Ingress migration step later in the lab.

The recording ran on the lab host, a 4-core laptop with 7 GiB of memory, not
on a GitHub Actions runner. The script `examples/security-lab/labs/02-08.sh`
took about 14 minutes, and its transcript is
`examples/security-lab/evidence/02-08.txt`. The lab ran eleven times; this
recording is the eleventh. The seventh, on a runner ([run 48952544232][lab-run]),
was the first recording of this chapter. The eighth, on the lab host, replaced
it after the first review. This one replaces the eighth after the second
review: the script now reads each stream byte by byte, prints the securityContext
and grace period of the proxy Pod, shows the NetworkPolicy denying a call, and
waits for the old `grpc` Pods in step 8 to go. The tenth, on the lab host,
was the first with those changes; the eleventh repeats it after two edits that
the repository's checks asked for (a quoted pip argument and two output
phrases), and the numbers below are from the eleventh. Of the ten earlier
runs, four were on the lab host and six on runners, and their transcripts are
not committed.

Steps 20a to 20h come from `labs/02-08-retries.sh`, a second script with its
own namespace, `p02-08-retries`. They were recorded later, on a GitHub-hosted
runner with 4 vCPU and 16 GiB of memory ([run 50839183924][lab-run-retries]).
The kubectl, kind and Kubernetes versions are the ones listed above. etcd ran
with the default fsync: the runner's kind configuration does not set
`unsafe-no-fsync`. There was no registry cache. The whole runner job, with the
cluster build, took about 4 minutes 15 seconds. The script ran three times, and the first run failed one check at
step 20d. The cause is in
[What did not work the first time](#what-did-not-work-the-first-time).

The lab also measured the footprint of the whole run. Three numbers answer
different questions, so read them separately:

- `docker stats` reports 1.49 GiB for the kind node container.
- The working sets of the 23 containers in the cluster add up to about
  1135 MiB.
- The cgroup `memory.peak` is 2751 MiB. That figure includes page cache, so
  it is the peak of everything in the cgroup and not memory the Pods hold.

The `docker stats` figure and the working sets are below the 1.6 GiB that was
planned before the run. The cgroup peak is above it, because it counts page
cache.

The second script measured its own footprint in step 20g, with the same three
numbers:

- `docker stats` reports 1.15 GiB for the kind node container.
- The working sets of the 20 containers add up to about 929 MiB.
- The cgroup `memory.peak` is 2349 MiB. That figure includes page cache.

### Helpers the lab defines

The commands in the steps use a few shell helpers and variables that the
script defines. If you follow the steps by hand, define them in your shell.
These two come first. `k` is kubectl in the lab namespace, and `lg` runs the
lab's load client inside the `lg` Pod, which exists from step 3 on:

```bash
NS=p02-08-app
k() { kubectl -n $NS "$@"; }
lg() { kubectl -n $NS exec deploy/lg -c app -- python -u /code/lg.py "$@"; }
```

Three more come later, where the steps need them: `$GW` after step 4,
`$IPS_DOWN`, `$IPS_ALL` and `$IPS_GOOD` before step 15, and `$REPO` and
`$cname` in steps 21 and 22. Each is shown where it first matters.

### Step 1: the tools and the install manifest

Step 1 pins each tool to a release and checks the download against a
published SHA-256 before it is used. Two files are checked:

- The ingress2gateway v1.2.0 Linux x86_64 tarball. Its SHA-256 is
  `9aaef850521a6b217bc358fc2267429629990dfe624ede601178c73f32ccad6d`, the
  value on its line in the release's
  [checksums.txt][i2g-checksums].
  The release is listed at
  [ingress2gateway v1.2.0][i2g-release].
- The Envoy Gateway v1.10.1 `install.yaml`. Its SHA-256 is
  `fee298f4b50aecf1e61a356ca89df7efa12b07e897ed1e1a86f57e9fbe0ffb70`. That
  is the digest GitHub publishes for the asset in the
  [release API record][eg-release-api].

If either hash differs, the file is not the release this section describes.
Do not apply it. The script compares both hashes and prints one line for
each:

<!-- gate: output -->
```
ingress2gateway v1.2.0: sha256 9aaef850521a6b21... matches the pin and checksums.txt
envoy gateway v1.10.1 install.yaml: sha256 fee298f4b50aecf1... matches the pin and the digest GitHub publishes
```

Check the client tools:

```bash
kubectl version --client | head -1; ingress2gateway version | head -1
```

<!-- gate: output -->
```
Client Version: v1.37.2
ingress2gateway version: 1.2.0
```

### Step 2: Envoy Gateway in a restricted namespace

Label the namespace before you install anything into it. The controller and
the certgen Pods in `install.yaml` carry a restricted-compatible
securityContext: `runAsNonRoot`, `drop: ["ALL"]`,
`readOnlyRootFilesystem`, and the `RuntimeDefault` seccomp profile. So the
namespace can run at `restricted`, the lowest level these components work
under, and no exception is needed. The levels are described in the
[Pod Security Standards][pss].

Save this manifest and apply it with `kubectl apply -f` before step 2's
install:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: envoy-gateway-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

Before the apply, the script pins the controller image of `install.yaml` to
its digest, the one that step 4 shows again for the proxy's
`shutdown-manager`. It runs this line, which the transcript does not echo:

```bash
sed -i.bak 's#image: envoyproxy/gateway:v1.10.1#image: docker.io/envoyproxy/gateway@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd#' install.yaml
```

The first command below counts the lines that pin an Envoy Gateway image by
digest. It finds three. The second applies the file with server-side apply.
The `--force-conflicts` flag lets this apply take over fields that another
field manager set before.

```bash
grep -c 'image: docker.io/envoyproxy/gateway@sha256' install.yaml; kubectl apply --server-side --force-conflicts -f install.yaml 2>&1 | grep -c ' serverside-applied'
```

<!-- gate: output -->
```
3
41
```

The apply reported 41 objects as `serverside-applied`. Next, check that the
controller runs:

```bash
kubectl -n envoy-gateway-system get deploy envoy-gateway
```

<!-- gate: output -->
```
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
envoy-gateway   1/1     1            1           11s
```

Check which Gateway API release the CRDs came from. The bundle version and
the channel are annotations on each CRD:

```bash
kubectl get crd grpcroutes.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io -o custom-columns='NAME:.metadata.name,BUNDLE:.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version,CHANNEL:.metadata.annotations.gateway\.networking\.k8s\.io/channel'
```

<!-- gate: output -->
```
NAME                                   BUNDLE   CHANNEL
grpcroutes.gateway.networking.k8s.io   v1.6.1   experimental
httproutes.gateway.networking.k8s.io   v1.6.1   experimental
```

The bundle is v1.6.1 in the experimental channel. The `install.yaml` bundles
GRPCRoute, HTTPRoute, BackendTLSPolicy and ListenerSet. In v1.6.x the `retry`
field on an HTTPRoute rule exists only in the experimental channel, so the
lab sees it because of that channel. Ask the API server for it:

```bash
kubectl explain httproute.spec.rules.retry --api-version=gateway.networking.k8s.io/v1 | sed -n 1,12p
```

<!-- gate: output -->
```
GROUP:      gateway.networking.k8s.io
KIND:       HTTPRoute
VERSION:    v1

FIELD: retry <Object>


DESCRIPTION:
    Retry defines the configuration for when to retry an HTTP request.
    
    Support: Extended
    

```

HTTPRoute retry (GEP-1731) was Experimental through Gateway API v1.6.x.
Gateway API v1.7.0, released on 2026-10-29, promoted it to the Standard
channel ([v1.7.0 release notes][gwapi-1-7]). Envoy Gateway v1.10.1 bundles
v1.6.1 in the experimental channel, so the lab sees the field only because of
that channel. On a cluster with the v1.7.0 standard CRDs, such as the one
[02.05](05-gateway-api.md) installs, the field is present too. The
[GEP-1731 page][gep-1731] describes it.

The same `install.yaml` ships a ValidatingAdmissionPolicy,
`safe-upgrades.gateway.networking.k8s.io`. Its messages refuse experimental
CRDs on top of standard ones, and refuse bundle versions other than
v0.0.0-dev or v1.5 and later. That is why the lab wants a fresh cluster. The
cleanup step at the end deletes `install.yaml`, which deletes those CRDs and
every Gateway, HTTPRoute and GRPCRoute on the cluster, including objects the
lab did not create. The script's preflight refuses to start where that could
happen.

### Step 3: the namespace, the code and the workloads

The lab namespace is `p02-08-app`. It gets the same three Pod Security labels
at `restricted`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p02-08-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The namespace's ServiceAccount is `demo`. Nothing in the lab uses `default`.
The token is not mounted, both on the ServiceAccount and in each Pod:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: demo
  namespace: p02-08-app
automountServiceAccountToken: false
```

The first NetworkPolicy denies all ingress to every Pod in the namespace. It
has no ingress rules:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p02-08-app
spec:
  podSelector: {}
  policyTypes:
    - Ingress
```

The second NetworkPolicy, `allow-clients-and-gateway`, is the only ingress
allow. It applies to the Pods labelled `role: server`. It admits traffic from
the `lg` and `nginx-hop` Pods, and from Pods labelled
`app.kubernetes.io/name=envoy` in the `envoy-gateway-system` namespace. That
is how the gateway reaches the backends.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-clients-and-gateway
  namespace: p02-08-app
spec:
  podSelector:
    matchLabels:
      role: server
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchExpressions:
              - key: app
                operator: In
                values: [lg, nginx-hop]
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: envoy-gateway-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: envoy
```

The policies only restrict ingress. Egress is not restricted here:
[02.06](06-network-policies.md) covers egress policy, and the Python client
needs PyPI to install its dependencies.

Every workload in the namespace carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline). The image declares no user,
so the lab picks the numeric user and group 65532. Writable paths are
`emptyDir` volumes: `/tmp`, and `/pylib`, where pip puts the installed
packages because the root filesystem is read only. The script builds every
Deployment from one template. This is the `grpc` Deployment it applies, in
full. The `MAX_AGE_MS` variable arrives in step 8:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: grpc
  namespace: p02-08-app
spec:
  replicas: 3
  selector:
    matchLabels:
      app: grpc
  template:
    metadata:
      labels:
        app: grpc
        tier: grpc
        role: server
        app.kubernetes.io/part-of: p02-08
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        - name: pip
          # python:3.13-slim
          image: python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7
          command: [python, -m, pip, install, --disable-pip-version-check,
                    --no-cache-dir, '--only-binary=:all:', --require-hashes,
                    --target, /pylib, -r, /code/requirements.txt]
          env:
            - {name: HOME, value: /tmp}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: pylib, mountPath: /pylib}
            - {name: code, mountPath: /code}
      containers:
        - name: app
          # python:3.13-slim
          image: python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7
          command: [python, -u, /code/srv_grpc.py]
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
            - {name: PYTHONPATH, value: /pylib}
          ports:
            - containerPort: 50051
          readinessProbe:
            tcpSocket:
              port: 50051
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 20m, memory: 48Mi}
            limits: {memory: 192Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: pylib, mountPath: /pylib}
            - {name: code, mountPath: /code}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pylib, emptyDir: {}}
        - {name: code, configMap: {name: code}}
```

The other Deployments differ in the script they run, their replica count, a
few environment variables and, for the `sse-` Pods, a `preStop` hook and a
grace period that steps 13 and 14 describe. This table is what changes. Every
other line is the template above, with `app` and `tier` set to the name unless
the table says otherwise. The one exception is the `srv_http.py` Deployments
(`sse-*` and `shop-*`): they have no `pip` init container, because they use
only the Python standard library (the empty `/pylib` volume and `PYTHONPATH`
stay), and their `containerPort` and readiness probe are on 8080, not 50051.
Only the `grpc` and `lg` Deployments carry the init container:

| Deployment | Replicas | Script | Environment | Other |
|---|---|---|---|---|
| `lg` | 1 | none: runs `sleep infinity` | | `role: client`, no probe, `containerPort` 8080 declared but unused; keeps the `pip` init container |
| `grpc` | 3 | `srv_grpc.py` | `MAX_AGE_MS` from step 8 | port and probe on 50051 |
| `sse-ignore` | 1 | `srv_http.py` | `TERM_MODE=none` | grace period 10 s |
| `sse-exit` | 1 | `srv_http.py` | `TERM_MODE=exit` | |
| `sse-bye` | 1 | `srv_http.py` | `TERM_MODE=bye` | `preStop` sleep 2 s |
| `shop-good` | 2 | `srv_http.py` | `MODE=ok` | `tier: shop` |
| `shop-bad` | 1 | `srv_http.py` | `MODE=fail` | `tier: shop` |

The `nginx-hop` Deployment runs the nginx image as user 101, with the same
container settings. Its config comes from the `code` ConfigMap, as the file
`nginx.conf`. Step 12 shows its server block, and the script has the rest of
the file, which only moves nginx's temporary paths under `/tmp` because the
root filesystem is read only. This is the Deployment in full:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-hop
  namespace: p02-08-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nginx-hop
  template:
    metadata:
      labels:
        app: nginx-hop
        tier: nginx-hop
        role: server
        app.kubernetes.io/part-of: p02-08
    spec:
      serviceAccountName: demo
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          # nginx-unprivileged 1.31.11-alpine
          image: nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55
          args: [nginx, -g, "daemon off;", -c, /code/nginx.conf]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 20m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: code, mountPath: /code}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: code, configMap: {name: code}}
```

The script also makes the Services, in the same namespace. The two that matter
most are `grpc`, which step 5 targets, and `grpc-headless`, which step 6
targets. Both select the `tier: grpc` Pods:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: grpc
  namespace: p02-08-app
spec:
  selector:
    tier: grpc
  ports:
    - name: grpc
      port: 50051
      targetPort: 50051
      appProtocol: kubernetes.io/h2c
---
apiVersion: v1
kind: Service
metadata:
  name: grpc-headless
  namespace: p02-08-app
spec:
  clusterIP: None
  selector:
    tier: grpc
  ports:
    - name: grpc
      port: 50051
      targetPort: 50051
      appProtocol: kubernetes.io/h2c
```

The HTTP Services all have the same shape. This is `down`, which part C
sends to:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: down
  namespace: p02-08-app
spec:
  selector:
    app: shop-bad
  ports:
    - name: http
      port: 8080
      targetPort: 8080
```

The rest differ only in name and selector:

| Service | Selector |
|---|---|
| `sse-ignore`, `sse-exit`, `sse-bye` | `app:` the Service's own name |
| `shop` | `tier: shop` (all three `shop` Pods) |
| `good` | `app: shop-good` (the two good Pods) |
| `nginx-hop` | `app: nginx-hop` |

The Python code is delivered in a ConfigMap named `code`, which the script
creates from a directory with `kubectl create configmap code --from-file`, so
the images stay unmodified. There are three scripts:

- `srv_grpc.py` runs the gRPC servers in the `grpc` Pods.
- `srv_http.py` runs the HTTP backends.
- `lg.py` is the load generator. It runs in the `lg` Pod and makes the gRPC
  calls that the later steps measure.

Dependencies install with `pip install --require-hashes`, so each wheel must
match a pinned SHA-256. grpcio 1.86.0 needs Python 3.10 or newer. Its
`cp313` manylinux x86_64 wheel has SHA-256
`7142c2f150e6196367fc85ad83b5b56c9bdef987bd05eecadf7f112d93e43f76`, and the
release is listed at
[pypi.org/pypi/grpcio/1.86.0][pypi-grpcio]. It
also needs typing-extensions 4.16.0, whose wheel SHA-256 is
`481caa481374e813c1b176ada14e97f1f67a4539ce9cfeb3f350d78d6370c2e8`.

The client image is `python:3.13-slim`, and the hop is
`nginx-unprivileged`. Both are pinned by digest as shown in the lab header.
The `pip` initContainer needs no extra privilege: it writes only to `/pylib`
and `/tmp`.

Check that the workloads are running. `k` is the helper defined above:

```bash
k get pods -o wide --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
grpc-596868d7f4-gpl6c 1/1 Running
grpc-596868d7f4-mxbxp 1/1 Running
grpc-596868d7f4-nf8rr 1/1 Running
lg-85bdc6c49b-fzk82 1/1 Running
nginx-hop-d9d4b7df6-4bg2q 1/1 Running
shop-bad-6ccd84b8b8-mj2jj 1/1 Running
shop-good-7b7f88cc5d-glc56 1/1 Running
shop-good-7b7f88cc5d-tn4x2 1/1 Running
sse-bye-5b6bff9f98-bvnjm 1/1 Running
sse-exit-f6b7d5757-brbx5 1/1 Running
sse-ignore-5bb6c9d789-5rchh 1/1 Running
```

The lab's setup script then checks that every workload is Ready and prints
`check: every workload is Ready: ok`. The three `grpc` Pods are the gRPC
backends. The `shop-good` and `shop-bad` Pods are HTTP backends, and the
`sse-` Pods are the streaming servers that later steps use.

**Deliberate: a call from outside the allow list.** The NetworkPolicy above is
a control, so the lab shows it denying a request. Both commands call the
`/count` path of a `shop-good` Pod on port 8080. The first runs in the `lg`
Pod, which the allow rule names. The second runs in the `sse-bye` Pod, a
server Pod that the rule does not name. The client times out after 3 s:

```bash
SG=$(k get pod -l app=shop-good -o jsonpath='{.items[0].status.podIP}'); lg probe http://$SG:8080/count
SG=$(k get pod -l app=shop-good -o jsonpath='{.items[0].status.podIP}'); k exec deploy/sse-bye -c app -- python /code/lg.py probe http://$SG:8080/count
```

<!-- gate: output -->
```
reached: HTTP 200
# ...
no answer in 3 s: TimeoutError
```

The allowed client got the answer, and the call from the `sse-bye` Pod got
none: a dropped packet shows up as a timeout, not as a refusal. The lab's check
line reads `check: the allowed client reaches the server and the one outside
the allow list gets no answer: ok`. kind's default CNI, kindnet, enforces
NetworkPolicy ([02.06](06-network-policies.md) shows how to check that on your
cluster). The lab proves the ingress side only, and from one Pod outside the
list.

### Step 4: the gateway

This step puts the gateway in front of the backends. There are three
resources, and their settings are what the later steps depend on.

The EnvoyProxy resource sets the proxy's shutdown behaviour and its Service
type:

- `spec.shutdown.drainTimeout: 20s`. The proxy keeps draining open
  connections for up to 20 seconds when it stops.
- `spec.shutdown.minDrainDuration: 5s`. The proxy drains for at least 5
  seconds.
- `spec.provider.kubernetes.envoyService.type: ClusterIP`. The proxy's
  Service is a ClusterIP Service on port 80. No cloud load balancer is
  created, so the lab reaches the gateway from inside the cluster.

The defaults in the
[EnvoyProxy types][eg-envoyproxy]
are a 60 second drain and a 10 second minimum drain. The lab uses shorter
values so that the restart tests in the later steps finish within the run.

The GatewayClass is `p02-08-eg`, and the Gateway is `gw`. The Gateway has one
HTTP listener on port 80 and accepts routes from its own namespace only. The
three objects are gateway configuration, so they have no Pod template:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: p02-08-proxy
  namespace: envoy-gateway-system
spec:
  shutdown:
    drainTimeout: 20s
    minDrainDuration: 5s
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 512Mi}
      envoyService:
        type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: p02-08-eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: p02-08-proxy
    namespace: envoy-gateway-system
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gw
  namespace: p02-08-app
spec:
  gatewayClassName: p02-08-eg
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Same
```

`EnvoyProxy`, and the `BackendTrafficPolicy` that parts B and C use, are
`v1alpha1` extensions of Envoy Gateway. They are not part of Gateway API, and
their fields can change between releases. Pin the Envoy Gateway version and
read the CRD again when you upgrade.

Check that the Gateway is programmed:

```bash
k get gateway gw
```

<!-- gate: output -->
```
NAME   CLASS       ADDRESS        PROGRAMMED   AGE
gw     p02-08-eg   10.96.42.227   True         12s
```

The `PROGRAMMED` column reads `True` once Envoy Gateway has programmed the
Gateway. The address is the ClusterIP of the proxy's Service, and the lab
uses it as `$GW`, so that a slow DNS lookup cannot enter a timing. The script
sets it like this:

```bash
GWSVC=$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
GW=$(kubectl -n envoy-gateway-system get svc $GWSVC -o jsonpath='{.spec.clusterIP}')
```

The proxy listens on plain HTTP on port 80. Envoy Gateway's
[gRPC routing task][eg-grpc-routing] uses the same setup, and clients speak
plaintext HTTP/2 to it.

Next, check which images the proxy Pod runs:

```bash
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{range .items[0].spec.containers[*]}{.name}{"  "}{.image}{"\n"}{end}'
```

<!-- gate: output -->
```
envoy  docker.io/envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded
shutdown-manager  docker.io/envoyproxy/gateway@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd
```

The `envoy` container runs the distroless v1.40.2 image. The
`shutdown-manager` sidecar runs the same controller digest as the install.
Both are pinned by digest, as the baseline requires. The namespace is
labelled `restricted`, so the API server admitted these Pods under that
level. The proxy Pod is the workload this chapter adds, so read the
`securityContext` the controller gave each container, and the Pod's grace
period:

```bash
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='{range .items[0].spec.containers[*]}{.name}{" "}{.securityContext}{"\n"}{end}'
kubectl -n envoy-gateway-system get deploy -l gateway.envoyproxy.io/owning-gateway-name=gw -o jsonpath='terminationGracePeriodSeconds={.items[0].spec.template.spec.terminationGracePeriodSeconds}{"\n"}'
```

<!-- gate: output -->
```
envoy {"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"privileged":false,"runAsGroup":65532,"runAsNonRoot":true,"runAsUser":65532,"seccompProfile":{"type":"RuntimeDefault"}}
shutdown-manager {"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"privileged":false,"runAsGroup":65532,"runAsNonRoot":true,"runAsUser":65532,"seccompProfile":{"type":"RuntimeDefault"}}
# ...
terminationGracePeriodSeconds=320
```

Both containers drop all capabilities, forbid privilege escalation, run as
user and group 65532 and use the `RuntimeDefault` seccomp profile. The
EnvoyProxy above sets no `securityContext`, so these are the controller's own
defaults. Neither container sets `readOnlyRootFilesystem`, so the proxy Pods
deviate from that item of the baseline. The deviation is on purpose. In
v1.10.1 `expectedEnvoySecurityContext` and
`expectedShutdownManagerSecurityContext` in `proxy/resource.go`
([source][eg-proxy-resource]) start from a secure default, set the user and
group to 65532, and then set `ReadOnlyRootFilesystem` to nil. The comments give
the reasons: the Envoy container writes a log file and a Unix socket, and the
shutdown manager writes a file that marks the drain as finished. The source
also gives the shutdown manager a writable `/tmp` volume, so a
`readOnlyRootFilesystem: true` override looks possible; the lab did not try
it. The lab accepts the exception, because the proxy is the component that has
to write there and the other items hold. The source also says that blocking a
privileged override is the job of Pod Security Admission or a policy engine,
not of the controller, which is why the namespace is labelled `restricted`
before the install.

The grace period, 320 s, is the 20 s drain plus 300 s. Step 14 comes back to
it.

The lab's cleanup step deletes the `p02-08-app` namespace, the `p02-08-eg`
GatewayClass and the Envoy Gateway install. The install includes the Gateway
API CRDs, so the cleanup deletes every Gateway API object on the cluster. That
is why the script refuses to start on a cluster that already has them. A kind
node is a container, so removing the cluster removes its nodes with it.

### What did not work the first time

The lab took ten runs to settle, and the eleventh is the recording. Each
failure below is now handled in the script:

- A Service port name built from a wrong shell expansion produced no
  Services. Every gRPC call then timed out.
- A readiness probe was set on the client Pod, which has no listener. The
  Pod never became Ready.
- `kubectl wait --for=condition=Accepted` never matched a route, so each wait
  ran to its 60 second timeout. The run took 19.7 minutes. The script now
  checks `observedGeneration` on the route status instead.
- A sleep of 10 to 16 seconds after a policy showed `Accepted` still measured
  the previous policy, so the script now waits 30 seconds. The actual
  propagation time was not measured.
- The first stream timings were 0.6 to 6 seconds late when the client used a
  DNS name. The cause was not traced. The lab therefore addresses the
  Service's ClusterIP.
- `maxPendingRequests: 0` refused all 40 requests.
- A footprint filter once picked up another lab's cluster.
- With `MaxConnectionAge` at 10 seconds, the client switched connections once
  in 40 seconds. The lab uses 5 seconds.
- In step 8, a run on a runner showed the client on one old Pod for its first
  25 seconds, and the age setting seemed to do nothing. The rollout had been
  reported done, but an old Pod, which ignores SIGTERM for its 30 second grace
  period, was still in the Service for a moment, and the client's one channel
  landed on it. The script now waits until only the three new Pods exist.
  This is the cause the lab judged likely from the counts, not one it traced.
- The first stream reader, which used `readline()`, reported `http_end=clean`
  for streams that Envoy had cut. Python's `http.client` hides the
  `IncompleteRead` of a chunked body inside `readline()`. The reader now reads
  byte by byte, and a cut chunked body shows as
  `http_end=cut (IncompleteRead)` (see Part B).
- The first run of `02-08-retries.sh`, a different script, hung the backend for
  3 s in step 20d, the same as the 3 s per-try timeout of `apid0`. The first
  try of every call was answered just as its timeout fired, so the backend
  started 10 tries, not 30 (`started=10 busy=30.0 s`), and the check for 30
  tries and about 90 s failed. The hang is now 5 s.

### Part A: a gRPC client pinned to one Pod

This part runs a gRPC client against the `grpc` Deployment, three Pods behind
a Service. The client is the lab's small Python script over grpcio, run as
`lg`. Each run prints how many calls each Pod answered. Each step changes one
thing and reads the counts again.

Step 5 shows the failure on purpose. Steps 6, 7 and 8 fix it in three
different places: the client, the gateway and the server. The table at the
end of Step 8 puts the three side by side.

The commands use `k` for kubectl, as the transcript does.

#### Step 5 (deliberate): one channel against a ClusterIP

This step is the failure, shown on purpose. The client opens one channel to
the `grpc` Service's ClusterIP and sends 300 calls on it. Then it opens 300
new channels and sends one call on each.

```bash
lg grpc-one grpc:50051 300
```

<!-- gate: output -->
```
grpc-596868d7f4-nf8rr: 300
```

```bash
lg grpc-many grpc:50051 300
```

<!-- gate: output -->
```
grpc-596868d7f4-gpl6c: 97, grpc-596868d7f4-mxbxp: 105, grpc-596868d7f4-nf8rr: 98
```

All 300 calls on the one channel went to one Pod, `grpc-596868d7f4-nf8rr`.
The lab's check line reads `check: one channel stays on one Pod: ok`.

The 300 new channels spread over the three Pods, with counts of 97, 105 and
98. The spread comes from kube-proxy. It picks a Pod for each new TCP
connection, not for each call, so a channel that stays open keeps its Pod.
[02.02](02-services.md) and [02.07](07-service-data-path.md) cover how
kube-proxy makes that choice, and this section does not repeat it.

A gRPC channel is one HTTP/2 connection, and every call on it uses that
connection. The default load balancing policy in gRPC is `pick_first`. Once
the channel connects, all of its RPCs go to that one address
([load balancing policy][grpc-lb-policy]).
Kubernetes does not balance a long-lived channel. The fixes below change
either the policy or the thing that makes the choice.

#### Step 6: a headless Service and round_robin

The first fix changes the client. It needs a Service that gives DNS the Pod
addresses and no ClusterIP. Check the two Services first:

```bash
k get svc grpc grpc-headless -o custom-columns='NAME:.metadata.name,CLUSTER-IP:.spec.clusterIP'
```

<!-- gate: output -->
```
NAME            CLUSTER-IP
# ...
grpc-headless   None
```

The `grpc-headless` Service sets `clusterIP: None`. The field that makes it
headless is the one below. This is a fragment for reading, not something the
reader applies:

```yaml
# fragment, not applied: the field that makes a Service headless
spec:
  clusterIP: None
```

A headless Service has no cluster IP, and kube-proxy does not handle it.
The platform does no load balancing or proxying for it. DNS returns the
endpoint Pod IPs, and the client chooses among them
([headless Services][headless]).
How the DNS answers are built is in [02.03](03-dns-and-discovery.md).

The client needs a policy that spreads calls across those addresses.
`round_robin` makes a subchannel for each address and sends each RPC to the
next ready one
([load balancing policy][grpc-lb-policy]).
A service config selects it
([service config][grpc-service-config]).
The lab client sends this config:

```json
{"loadBalancingConfig":[{"round_robin":{}}]}
```

The client targets the DNS name of the headless Service, with the `dns:///`
scheme. The trailing `rr` is the lab client's switch for the round_robin
config:

```bash
lg grpc-one dns:///grpc-headless.p02-08-app.svc.cluster.local:50051 300 rr
```

<!-- gate: output -->
```
grpc-596868d7f4-gpl6c: 101, grpc-596868d7f4-mxbxp: 100, grpc-596868d7f4-nf8rr: 99
```

The lab's check line reads `check: round_robin spreads over three Pods: ok`.
The split is close to even, not exact: 101, 100 and 99 on one channel.

The cost is in the client, and in DNS. Every client that talks to this
Service must set the target and the policy, in every language it is written
in. Client-side balancing also removes the extra hop, but it needs a client
you trust to choose well ([gRPC load balancing][grpc-lb]).
A new Pod is seen only after the client resolves DNS again. gRPC waits at
least 30 seconds between resolutions by default
(`grpc.dns_min_time_between_resolutions_ms`, see
[the channel argument keys][channel-args]).
That lag was not measured in this lab. See the list of things not run below.

#### Step 7: a GRPCRoute

The second fix moves the choice to the gateway. The gateway is Envoy Gateway
v1.10.1, installed in an earlier step of the lab. The route is a GRPCRoute on
a plain HTTP listener on port 80. The client sends plaintext HTTP/2 to the
gateway
([Envoy Gateway gRPC routing][eg-grpc-routing]).

The lab sets `appProtocol: kubernetes.io/h2c` on the backend Service port, as
this fragment shows (not something to apply on its own):

```yaml
# fragment, not applied: the Service port the gateway sends to
spec:
  ports:
    - port: 50051
      appProtocol: kubernetes.io/h2c
```

The lab did not run this step without it, so it did not test whether the
route needs it. Envoy Gateway's own GRPCRoute example uses a plain Service
port named `http` with no `appProtocol`
([grpc-routing.yaml at v1.10.1][eg-grpc-example]), and a GRPCRoute backend is
HTTP/2 by definition. The value matters for an HTTPRoute that points at a
backend speaking cleartext HTTP/2, which the "plaintext h2c" row of the threats
table covers. Honouring `appProtocol` is standard from Gateway API v1.2.0, and
`kubernetes.io/h2c` means HTTP/2 over cleartext
([Gateway API v1.2][gw-api-1-2]).
GRPCRoute is GA and in the standard channel since Gateway API v1.1
([GRPCRoute reference][grpcroute-ref]).

The route is this object. It matches one method of one gRPC service and sends
it to the `grpc` Service:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: who
  namespace: p02-08-app
spec:
  parentRefs:
    - name: gw
  rules:
    - matches:
        - method:
            service: demo.Whoami
            method: Who
      backendRefs:
        - name: grpc
          port: 50051
```

The route reports its state in its status. The output pairs the condition
types, `Accepted` and `ResolvedRefs`, with their statuses, and both must be
true:

```bash
k get grpcroute who -o jsonpath='{.status.parents[0].conditions[*].type}={.status.parents[0].conditions[*].status}{"\n"}'
```

<!-- gate: output -->
```
Accepted ResolvedRefs=True True
```

Now one channel, one target, 300 calls. If you run the steps by hand, wait
for the route to report `Accepted` and then about 5 s more, so Envoy has the
route; the script does both. `$GW` is the gateway address from the lab's
earlier steps:

```bash
lg grpc-one $GW:80 300
```

<!-- gate: output -->
```
grpc-596868d7f4-gpl6c: 107, grpc-596868d7f4-mxbxp: 99, grpc-596868d7f4-nf8rr: 94
```

The lab's check line reads
`check: the gateway spreads one channel over three Pods: ok`.
The client keeps its one connection to the gateway. The gateway chooses a
backend for each call, so one channel reaches all three Pods.

The cost is an extra hop. Every call now goes through the gateway, which must
be sized and kept up for all of them. The lab did not measure the latency the
hop adds.

#### Step 8: MaxConnectionAge and GOAWAY

The third fix is on the server. The server ends each connection after an age,
so a client that holds a channel open has to reconnect. A new connection gets
a new Pod choice.

gRPC calls this MAX_CONNECTION_AGE. On expiry the server sends a GOAWAY frame
with the NO_ERROR code and the debug data `max_age`. It lets outstanding RPCs
finish. The age gets +/-10% jitter, and the grace period gets none
([gRPC A9][grpc-a9]).
The channel argument keys are `grpc.max_connection_age_ms` and
`grpc.max_connection_age_grace_ms`. Both are disabled by default
([channel argument keys][channel-args]).

The lab's server reads its age from the `MAX_AGE_MS` environment variable of
the Deployment, and it sets the grace period to 5000 ms. The script sets the
variable and waits for the rollout, which the transcript does not echo:

```bash
k set env deploy/grpc MAX_AGE_MS=5000
k rollout status deploy/grpc --timeout=240s
```

Read the value back:

```bash
k get deploy grpc -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="MAX_AGE_MS")].value}{"\n"}'
```

<!-- gate: output -->
```
5000
```

The client runs for 40 seconds, and the lab reports the calls by Pod in 5
second windows:

```bash
lg grpc-age grpc:50051 40
```

<!-- gate: output -->
```
  0-  5s  grpc-646b7d49fd-5rhgw: 46
  5- 10s  grpc-646b7d49fd-5rhgw: 5, grpc-646b7d49fd-wbhh2: 44
 10- 15s  grpc-646b7d49fd-wbhh2: 50
 15- 20s  grpc-646b7d49fd-wbhh2: 4, grpc-646b7d49fd-zzmb7: 45
 20- 25s  grpc-646b7d49fd-5rhgw: 42, grpc-646b7d49fd-zzmb7: 7
 25- 30s  grpc-646b7d49fd-5rhgw: 49
 30- 35s  grpc-646b7d49fd-5rhgw: 50
 35- 40s  grpc-646b7d49fd-5rhgw: 3, grpc-646b7d49fd-wbhh2: 46
```

The Pod that takes most of the calls in a window changes four times in 40
seconds: after 5 s, 15 s, 20 s and 35 s. It moves from `5rhgw` to `wbhh2`, to
`zzmb7`, back to `5rhgw` and to `wbhh2`. Some windows show a few calls on the
old Pod while the old connection drains. Each change is the client's new
connection landing on a different Pod. A new connection can also land on the
same Pod, because the choice is made again for each connection, so a window
can show no change although the connection was renewed. The client was not
changed. Only the server's age setting was.

The cost is reconnect churn. A connection that lives about 5 seconds is a new
connection every few seconds, with its own setup. Calls in flight at the
GOAWAY still finish, so no call is cut, but the client does more work.
Five seconds is the lab's value for a short test. It is not a production
recommendation.

The three fixes side by side:

| Fix | Where balancing happens | What it needs | What it costs |
|---|---|---|---|
| Headless Service and round_robin (Step 6) | In the client, per RPC, over the Pod IPs DNS returns | A client change: the `dns:///` target and the service config | DNS lag before a new Pod is used; every client changed; a client you must trust |
| GRPCRoute on the gateway (Step 7) | At the gateway, per call | Gateway API v1.1 or later and a GRPCRoute | An extra hop on every call, and the gateway as a shared dependency |
| MaxConnectionAge on the server (Step 8) | At connection time, through kube-proxy, on each new connection | A server setting, here `MAX_AGE_MS` for the lab's server | Reconnect churn: a new connection each age, and in-flight RPCs drained at each GOAWAY |

The three fixes do not stack for free. Step 8 leaves the choice with
kube-proxy, so it balances only by reconnecting. Step 6 and Step 7 choose on
every call, so they need no reconnect.

The lab did not measure the DNS lag after a scale-up, and it did not capture a
GOAWAY frame on the wire. Both are listed under "Cited, not run" at the end of
the chapter, with their sources.

### Part B: server-sent events through the gateway

The steps above moved gRPC calls through the gateway. Part B moves a
server-sent events (SSE) stream through the same gateway. An SSE stream is
one HTTP response that stays open and sends `event:` and `data:` lines as
they happen. It fails in ways a short request does not. The gateway may cut
the stream at a timeout, a proxy may hold the bytes back, and a Pod deleted
in the middle of the stream ends it without warning.

The client is the lab's `lg sse` command. It prints one line per run:
`events` is the number of events received, `arrivals` the second each one
arrived, `done_event` and `bye_event` say whether an `event: done` or an
`event: bye` line came, `http_end` is how the HTTP body ended, and `after` is
the second the client stopped. The client reads the body one byte at a time.
`http_end=clean` means the read reached the end of the body without an error.
`http_end=cut (IncompleteRead)` means Python's `http.client` raised
`IncompleteRead`, which it does for a chunked body that ends without its final
zero-length chunk. A close-delimited body (`raw=1`) has no such chunk, so its
end is always `clean`. The first version of the reader used `readline()`, which
swallows that error and reported `clean` for cut streams too, so another
client or library may report a cut differently from this one.

In steps 9 to 12 the stream server is `sse-bye`. Its query parameters set
the shape: `n` is the number of events and `every` the seconds between them.
`beat=2` adds a heartbeat comment every 2 s, `raw=1` sends a close-delimited
body (no chunking, so the closed connection marks the end), and `xab=no`
adds the header `X-Accel-Buffering: no`. `$GW` is the gateway address the
lab sets up front.

A client that takes the end of the HTTP response for the end of the work
makes the mistake that step 9 shows. The [SSE specification][sse] defines the events and
the comment lines this section relies on.

#### Step 9 (deliberate): a stream longer than the route timeout

The route has no timeout set, so Envoy applies its default, which is 15 s
([HTTP timeouts task][envoy-timeouts]). The `streams` HTTPRoute sends one path
to each of the three stream servers. The script applies it before this step,
waits for the route to report `Accepted`, and then waits 12 s more for Envoy to
receive it. If you apply it by hand, do the same, or the first run can meet the
old configuration:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: streams
  namespace: p02-08-app
spec:
  parentRefs:
    - name: gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /sse-ignore
      backendRefs:
        - name: sse-ignore
          port: 8080
    - matches:
        - path:
            type: PathPrefix
            value: /sse-exit
      backendRefs:
        - name: sse-exit
          port: 8080
    - matches:
        - path:
            type: PathPrefix
            value: /sse-bye
      backendRefs:
        - name: sse-bye
          port: 8080
```

This stream needs 20 s to finish.

```bash
lg sse "http://$GW/sse-bye?n=20&every=1"
```

<!-- gate: output -->
```
events=14 first=1.0s last=14.0s done_event=False bye_event=False http_end=cut (IncompleteRead) after=16.0s
```

The stream stopped at 16.0 s after 14 of its 20 events. The route timeout
cut it. The client saw the end 1.0 s after the 15 s timer, and the lab did not
trace that second. This lab's reader raised `IncompleteRead`, so the chunked
body ended without its final chunk. The lab did not capture the bytes, so it
did not check whether Envoy reset the stream or closed the connection. Another
client may report that end differently. The missing `event: done` is the
signal that does not depend on the client.

The client has to check for an end marker. A client that treats the end of the
HTTP response as the end of the work, or that swallows the read error as
`readline()` does, takes 14 events for the full result. Decide before you ship
what the client does without the marker: retry, resume or report the stream as
incomplete. Step 11 describes the `id` field that a resume uses; the lab did
not test it.

#### Step 10: timeouts.request 0s

The HTTPRoute sets the request timeout per rule, under
`rules[].timeouts.request`. The script adds `0s` to each of the three rules
of the `streams` route, and the route no longer applies the 15 s default to
this stream. This is one rule of the route, with the added field (a fragment,
the other two rules change the same way):

```yaml
# one entry of spec.rules[] of the HTTPRoute named streams (fragment)
- matches:
    - path:
        type: PathPrefix
        value: /sse-bye
  backendRefs:
    - name: sse-bye
      port: 8080
  timeouts:
    request: 0s
```

The script waits for `Accepted`, and then about 12 s for Envoy to receive the
route, after each change to the `streams` route. By hand, do the same, or the
test can still meet the old 15 s timeout. Read the value back from the cluster
before you test:

```bash
k get httproute streams -o jsonpath='{.spec.rules[0].timeouts}{"\n"}'
```

<!-- gate: output -->
```
{"request":"0s"}
```

Run the same 20 s stream again:

```bash
lg sse "http://$GW/sse-bye?n=20&every=1"
```

<!-- gate: output -->
```
events=20 first=1.0s last=20.1s done_event=True bye_event=False http_end=clean after=20.1s
```

All 20 events arrived, and the stream ended with `event: done`. The route
was the only change between step 9 and this run.

Lifting the limit does not remove it. A route with no request timeout holds
a connection for as long as the stream runs. The BackendTrafficPolicy has
fields that bound that: step 11 uses `streamIdleTimeout`, and `timeout.http`
also has `maxStreamDuration`, which sets a ceiling on the whole stream. Pick
the one that matches the stream's real length, and test the cut as this
section does.

Setting `timeouts.request` also changes the idle timer in Envoy Gateway. In
v1.10.1 the function `idleTimeout` in `internal/xds/translator/route.go`
([source][eg-route]) gives a rule that has a request timeout a route idle
timeout of the larger of one hour and that request timeout. When the request
timeout is `0s`, it sets the idle timeout to zero, which disables it. Envoy's
own 5 minute default applies only to a route with no request timeout. So the
route of this step has no idle timer until step 11 adds one, and a rule with
`request: 1m` gets an idle timer of one hour. The lab read this from the
source and did not measure either case. Step 11 measured only the 4 s timer
that a policy sets.

#### Step 11 (deliberate): an idle timeout and heartbeats

A stream can be long and still quiet, and a timeout that counts the gap
between events can cut a healthy stream. The idle timeout is set in a
BackendTrafficPolicy, under `timeout.http.streamIdleTimeout`. The policy
targets the `streams` route:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: stream-idle
  namespace: p02-08-app
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: streams
  timeout:
    http:
      streamIdleTimeout: 4s
```

Envoy's default for `stream_idle_timeout` is 5 minutes (see the
[connection manager reference][envoy-idle]), and the policy's value replaces
whatever idle timer the route would have had. The lab sets 4 s so the cut
shows within seconds. The script applies the policy and waits for it to reach
Envoy, 30 s after the route reports `Accepted`. This stream has a 6 s gap
between its two events and no heartbeat:

```bash
lg sse "http://$GW/sse-bye?n=2&every=6"
```

<!-- gate: output -->
```
events=0 arrivals=[] first=0.0s last=0.0s done_event=False bye_event=False http_end=cut (IncompleteRead) after=5.0s
```

The idle timeout cut the stream before the first event at 6.0 s. The client
saw the end at 5.0 s, 1.0 s after the 4 s timer, and step 9 shows the same 1 s
gap (15 s timer, 16.0 s). The lab did not trace that second. Envoy's
connection manager has a delayed close that defaults to 1 s, which would fit,
but the lab did not test it. The reader raised `IncompleteRead` again, and
`done_event` is `False`. Now the same stream with a heartbeat every 2 s:

```bash
lg sse "http://$GW/sse-bye?n=2&every=6&beat=2"
```

<!-- gate: output -->
```
events=2 arrivals=[6.0, 12.0] first=6.0s last=12.0s done_event=True bye_event=False http_end=clean after=12.0s
```

Both events arrived, at 6.0 s and 12.0 s, and the stream ended with
`event: done`. The heartbeat is an SSE comment, a line that starts with a
colon, sent here as `: ping`. The client ignores it, but it is traffic, and
the gateway resets its idle clock on each event.

The [SSE specification][sse] says a comment sent about every 15 seconds keeps
legacy proxies from dropping an idle connection. Pick the interval from the
shortest idle timeout on your path, not from that figure. The lab used 2 s
against a 4 s timeout.

The `id` field sets the last event ID, and the client sends it back as the
`Last-Event-ID` header on reconnect, so a server that reads that header can
resume. This lab did not test a reconnect, so treat resume as the SSE
design, not as a result from this run.

Security note: an idle timeout limits how long a silent connection holds a
slot. Too short cuts real streams. Too long, or disabled, lets silent
clients hold connections. Set it on purpose for each stream route, and
write down the value and the reason.

#### Step 12 (deliberate): where a buffer can be

Every hop between the client and the server can hold bytes back. The lab
put an nginx hop in front of the backend, at `nginx-hop:8080`. Its whole
configuration is one location that proxies to the `sse-bye` Service:

```nginx
server {
  listen 8080;
  location / {
    proxy_pass http://sse-bye:8080;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
  }
}
```

nginx buffers upstream responses by default, since `proxy_buffering` is on
([nginx proxy module][nginx-proxy]). A response can turn that off with the
header `X-Accel-Buffering: no`, unless the proxy is set to ignore it.

The lab ran four requests. The first three go through nginx, and the third
adds the header. The fourth goes straight to the gateway. `raw=1` makes the
body close-delimited. Without it the body is chunked.

```bash
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1"
```

<!-- gate: output -->
```
events=8 arrivals=[1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0] first=1.0s last=8.0s done_event=True bye_event=False http_end=clean after=8.0s
```

The chunked body arrived one event per second.

```bash
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1&raw=1"
```

<!-- gate: output -->
```
events=8 arrivals=[8.0, 8.0, 8.0, 8.0, 8.0, 8.0, 8.0, 8.0] first=8.0s last=8.0s done_event=True bye_event=False http_end=clean after=8.0s
```

The close-delimited body reached the client all at once, at 8.0 s. nginx
held it until the upstream closed.

```bash
lg sse "http://nginx-hop:8080/sse-bye?n=8&every=1&raw=1&xab=no"
```

<!-- gate: output -->
```
events=8 arrivals=[1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0] first=1.0s last=8.0s done_event=True bye_event=False http_end=clean after=8.0s
```

With `X-Accel-Buffering: no` on the response, nginx passed the same
close-delimited body through, one event a second.

```bash
lg sse "http://$GW/sse-bye?n=8&every=1&raw=1"
```

<!-- gate: output -->
```
events=8 arrivals=[1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0] first=1.0s last=8.0s done_event=True bye_event=False http_end=clean after=8.0s
```

Envoy passed the close-delimited body straight through, with no nginx in
the path.

What the run shows: the default nginx hop held a close-delimited body until
the end, `X-Accel-Buffering: no` released it, and the gateway did not hold
it. What the run does not show: nginx streamed the chunked body (1 s to 8 s)
in this lab, so a chunked upstream was not held in this version. The lab
did not test a chunked body with `proxy_buffering` off, and it did not test
any other proxy. Check each hop on your path with a stream like this one.

The close-delimited case is the one this nginx held. The chapter does not
know why the chunked body streamed here, so do not read the result as nginx
being safe for SSE. Set `X-Accel-Buffering: no` or `proxy_buffering off` on
stream routes, and test your own build.

Security note: a buffering proxy can make a live stream look stalled, and it
can hold data past the point where the client should have seen it. Turn
buffering off for stream routes only, on the response, not in a global
setting.

#### Step 13 (deliberate): the backend Pod is deleted

This step deletes the backend Pod 5 s into a 30 s stream. The lab runs three
kinds of server, one per behavior, and each command deletes its own Pod. The
`streams` route still has `timeouts.request: 0s` from step 10, so the route
timer does not cut these streams. The commands use `k`, so the delete runs in
the lab namespace. The script sends the delete's own output to `/dev/null` and
prints the `lg` output after the delete returns, so a hand run also shows the
`pod ... deleted` line and the shell's job-control lines, which the blocks
below leave out. A plain `kubectl delete pod` with no namespace looks in
your current namespace, deletes nothing, and the stream is never cut. The
`sse-exit` server has a SIGTERM handler that exits at once. The `sse-ignore`
server has no handler and a grace period of 10 s. The `sse-bye` server has a
handler that sends `event: bye`, a 2 s `preStop` sleep and the default grace
period of 30 s.

```bash
# sse-exit: SIGTERM ends the process at once (a handler that calls exit)
lg sse "http://$GW/sse-exit?n=30&every=1" &  sleep 5; k delete pod -l app=sse-exit --wait=false
```

<!-- gate: output -->
```
events=4 arrivals=[1.0, 2.0, 3.0, 4.0] first=1.0s last=4.0s done_event=False bye_event=False http_end=cut (IncompleteRead) after=5.6s
```

The server exited on SIGTERM. The stream ended at 5.6 s with 4 events, no
`event: bye` and no end marker, and the reader raised `IncompleteRead`.

```bash
# sse-ignore: SIGTERM is ignored (a PID 1 with no handler), grace period 10 s
lg sse "http://$GW/sse-ignore?n=30&every=1" &  sleep 5; k delete pod -l app=sse-ignore --wait=false
```

<!-- gate: output -->
```
events=14 first=1.0s last=14.1s done_event=False bye_event=False http_end=cut (IncompleteRead) after=15.7s
```

This server ignored SIGTERM and kept sending until the grace period ended.
The delete came at 5 s and the grace period is 10 s, so the stream ended at
15.7 s with 14 events and no end marker, again with `IncompleteRead`. The
kubelet ended the Pod when the grace period ran out.

```bash
# sse-bye: a 2 s preStop, then SIGTERM; the server sends an event: bye and ends the stream
lg sse "http://$GW/sse-bye?n=30&every=1" &  sleep 5; k delete pod -l app=sse-bye --wait=false
```

<!-- gate: output -->
```
events=6 arrivals=[1.0, 2.0, 3.0, 4.0, 5.0, 6.0] first=1.0s last=6.0s done_event=False bye_event=True http_end=clean after=6.7s
```

This server has a 2 s preStop hook. The hook runs first, then SIGTERM
arrives, and the server sends `event: bye` and ends the stream. The client
got 6 events of 30, `bye_event=True`, `done_event=False`, and the stream ended
at 6.7 s, with `http_end=clean`. This is the only one of the three that tells
the client the stream stopped on purpose. It did not finish: `bye` means the
server stopped it and the client has to resume, with `Last-Event-ID`. Only
`event: done` means the stream is complete.

Only the server that sends `event: bye` gives the client a marker it can act
on. The other two give it only the transport error, which another client may
report differently, and the stream's own silence.

For the stream side of the rule: set `terminationGracePeriodSeconds` to at
least the preStop time plus the longest stream you want to let finish. The
`sse-ignore` run shows the other case. Its 10 s grace period was shorter
than the 30 s stream, so the kubelet ended it while the stream still ran.

This section covers only what the stream sees. The drain recipe for a Pod
that serves traffic, and the triage of a 404, 502, 503 or 504 at the
gateway, are in [06.05 Reliability and disruptions][r0605]: step 9 for the
drain recipe and step 10 for the triage.

#### Step 14 (deliberate): the gateway Pod is deleted

This step deletes the gateway Pod 5 s into a 40 s stream. The gateway's
EnvoyProxy sets the drain: `drainTimeout` is 20 s and `minDrainDuration` is
5 s, under `spec.shutdown` ([EnvoyProxy types][eg-envoyproxy]):

```yaml
# spec of the EnvoyProxy the Gateway uses (fragment)
shutdown:
  drainTimeout: 20s
  minDrainDuration: 5s
```

The defaults are longer, 60 s and 10 s. The lab shortens both so the drain
shows within the run.

```bash
lg sse "http://$GW/sse-bye?n=40&every=1" &  sleep 5; kubectl -n envoy-gateway-system delete pod -l gateway.envoyproxy.io/owning-gateway-name=gw --wait=false
```

<!-- gate: output -->
```
events=25 first=1.0s last=25.1s done_event=False bye_event=False http_end=cut (IncompleteRead) after=25.6s
```

The stream got 25 of its 40 events and ended at 25.6 s. The delete was at
5 s and the drain is 20 s, so 25 s is where the drain window closed. The
stream ended with no `event: bye` and no `event: done`. The backend Pod was
not deleted, so it had no chance to send either one. The reader raised
`IncompleteRead`, as in step 9.

After the delete, the script waits 20 s and then for the replacement proxy
Deployment to be Available (`kubectl -n envoy-gateway-system wait
--for=condition=Available deploy -l gateway.envoyproxy.io/owning-gateway-name=gw
--timeout=120s`), and 5 s more, before Part C starts. By hand, do the same:
Part C sends its first request through that proxy.

Set `drainTimeout` below the Pod's `terminationGracePeriodSeconds`. The
upstream comment on the field says it should be less than that value
([EnvoyProxy types][eg-envoyproxy]). A drain longer than the grace period
gets cut by the kubelet. Envoy Gateway v1.10.1 sets the proxy Pod's
`terminationGracePeriodSeconds` to `drainTimeout` plus 300 s (360 s by
default), and step 4 printed 320 s for this lab's 20 s drain. So the rule only
bites if you override the grace period in the EnvoyProxy `patch`
([provider source][eg-proxy-provider]). A drain much shorter than your longest stream cuts
streams the gateway could have finished. Pick the drain from your longest
stream, then test it as this step does.

#### Not tried

The lab did not run a WebSocket through the gateway, and it did not test a
cloud load balancer's idle timeout, which can sit in front of a managed
gateway. Both can cut a stream on their own clock. Both are listed under
"Cited, not run". Test each on your own path before you rely on the numbers
in this section.

### Part C: a retry storm, counted at the backend

A retry looks like a kindness. At the gateway it is a multiplier: each failed
client request can turn into several upstream requests, and the service that
is already failing takes the extra load. This part measures that with the
backend's own counter, not with the client's view. Per-connection balancing
is covered in [02.02](02-services.md) and [02.07](07-service-data-path.md).

**Method.** The backend counts every request it receives. Each Pod keeps its
own count and serves it at `/count`, so the lab can say which Pod got which
request. `lg load` sends a fixed number of client requests at a fixed
concurrency and prints the statuses the client saw. Each step then reads the
upstream count back from the backends.

The backend answers 503 after a 0.1 s delay on `/down`. In steps 15, 16 and
17 the client sends 400 requests, 40 at a time, to that route. Steps 18 to 20
use three Pods, one of which is bad. The script sets the shell variables in
the commands before step 15. `$GW` is the gateway address from step 4.
`$IPS_DOWN` holds the Pod IP of the one `shop-bad` Pod, `$IPS_ALL` the IPs of
all three `shop` Pods, and `$IPS_GOOD` the IPs of the two `shop-good` Pods.
The client reads each counter from those IPs. The script sets them like this
once the routes below exist:

```bash
IPS_DOWN=$(k get pod -l app=shop-bad -o jsonpath='{.items[*].status.podIP}')
IPS_ALL=$(k get pod -l tier=shop -o jsonpath='{.items[*].status.podIP}')
IPS_GOOD=$(k get pod -l app=shop-good -o jsonpath='{.items[*].status.podIP}')
export IPS_DOWN IPS_ALL IPS_GOOD
```

The ratio in parentheses is upstream requests divided by client requests.

Each path has its own route. The HTTPRoute `down` below sends `/down` to the
`down` Service, which selects the `shop-bad` Pod. The routes `mixed` and
`slow` have the same shape, and are shown after it. `mixed` sends `/mixed` to
the `shop` Service, which selects all three Pods, and `slow` sends `/slow` to
the `good` Service, which selects the two good Pods.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: down
  namespace: p02-08-app
spec:
  parentRefs:
    - name: gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /down
      backendRefs:
        - name: down
          port: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: mixed
  namespace: p02-08-app
spec:
  parentRefs:
    - name: gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /mixed
      backendRefs:
        - name: shop
          port: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: slow
  namespace: p02-08-app
spec:
  parentRefs:
    - name: gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /slow
      backendRefs:
        - name: good
          port: 8080
```

#### Step 15: no retries

Start with the baseline. No policy targets the route, so the gateway should
send each request once.

```bash
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
```

<!-- gate: output -->
```
client requests=400 concurrency=40 statuses={503: 400}
upstream requests=400 (1.00 per client request) by Pod: shop-bad-6ccd84b8b8-mj2jj: 400

check: no retries: one upstream request per client request: ok
```

All 400 requests reached the backend once, and all 400 came back 503. The
later steps compare against this count of 400 upstream requests.

#### Step 16 (deliberate): three retries

This step adds the mistake on purpose, so you can see it in the counter. The
policy retries every 5xx response three times, with a backoff that starts at
25 ms and stops growing at 250 ms. After the apply the script waits for the
policy to be `Accepted` and then 30 s more, because a wait of 10 to 16 s still
measured the previous policy in an earlier run.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: storm
  namespace: p02-08-app
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: down
  retry:
    numRetries: 3
    perRetry:
      backOff:
        baseInterval: 25ms
        maxInterval: 250ms
    retryOn:
      triggers: ["5xx"]
```

`BackendTrafficPolicy` is a `v1alpha1` Envoy Gateway extension, not Gateway
API, so its fields can change between releases. Pin the Envoy Gateway version
and read the CRD again when you upgrade. Each field is part of the retry block
of the `BackendTrafficPolicy` in Envoy Gateway. The [retry task][eg-retry]
shows the block in use, and the
[API reference][eg-api] lists
every field. `numRetries` defaults to 2. The CRD also says: "If not set, retry
will be disabled." Step 15 had no retry block at all, which is why its count
is 400.

Read the policy back from the cluster before you measure it:

```bash
k get backendtrafficpolicy storm -o jsonpath='{.spec.retry}{"\n"}'
```

<!-- gate: output -->
```
{"numRetries":3,"perRetry":{"backOff":{"baseInterval":"25ms","maxInterval":"250ms"}},"retryOn":{"triggers":["5xx"]}}
```

Then run the same load as step 15:

```bash
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
```

<!-- gate: output -->
```
client requests=400 concurrency=40 statuses={503: 400}
upstream requests=1600 (4.00 per client request) by Pod: shop-bad-6ccd84b8b8-mj2jj: 1600

check: three retries made the backend take about four times the load: ok
```

No client got a 200. The backend took 1600 requests for 400 client requests,
which is 4.00x the load of step 15. Every retry went to the same failing
service, so the retries made the outage heavier and did not make it shorter.

Retries also stack. The SRE book's section on cascading failures works through
the arithmetic for retries at several layers, where each layer multiplies the
attempts of the layer above it. Three retrying layers, four attempts each,
reach 4^3 = 64 attempts on the database. Step 20e measures it: 64.00 backend
requests per client request.

The Gateway API has a retry field on `HTTPRoute` too, described in
[GEP-1731][gep-1731]. It was Experimental through v1.6.x and is in the
Standard channel from v1.7.0 ([release notes][gwapi-1-7]). The lab's v1.6.1
CRDs are experimental, so the field is there.
From Envoy Gateway v1.3 on, the core `HTTPRoute` retry takes precedence over
the policy retry, so if you set both, the route's setting is the one that runs.
This chapter sets retries on the policy, because the budget in step 17 lives
there.

#### Step 17: a retry budget

Keep the three retries and add a retry budget. A budget caps how many retries
can run at once, as a share of the traffic. The lab applies the same policy
`storm` again with a `circuitBreaker` block added. This fragment shows the
added block, and the rest of the policy is unchanged:

```yaml
# fragment, added to the spec of the policy storm
spec:
  circuitBreaker:
    retryBudget:
      percent:
        numerator: 20
        denominator: 100
      minRetryConcurrency: 3
```

Envoy's [circuit breaker reference][cb-proto] says that `budget_percent`
defaults to 20 percent of the active requests plus the pending requests, and
that `min_retry_concurrency` defaults to 3, the lowest number of concurrent
retries allowed. The budget limits retries that run at the same time. It
does not limit retries per second. In the Envoy Gateway CRD, `retryBudget` takes
precedence over `maxParallelRetries`. The other circuit breaker fields in this
policy stay at their default of 1024.

Read the circuit breaker back from the cluster:

```bash
k get backendtrafficpolicy storm -o jsonpath='{.spec.circuitBreaker}{"\n"}'
```

<!-- gate: output -->
```
{"maxConnections":1024,"maxParallelRequests":1024,"maxParallelRetries":1024,"maxPendingRequests":1024,"retryBudget":{"minRetryConcurrency":3,"percent":{"denominator":100,"numerator":20}}}
```

Then run the same load again:

```bash
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
```

<!-- gate: output -->
```
client requests=400 concurrency=40 statuses={503: 400}
upstream requests=488 (1.22 per client request) by Pod: shop-bad-6ccd84b8b8-mj2jj: 488

check: the retry budget kept the backend under twice the client load: ok
```

The backend took 488 requests for 400 client requests, 1.22x. That is 88 extra
attempts instead of 1200, and the clients still got 503 on every request. The
budget did not fix the failure. It kept the retries from multiplying the load
on the backend, which is the job it has.

#### Step 18 (deliberate): one bad Pod among three

The backend now has three Pods: two good ones (`shop-good`) and one bad one
(`shop-bad`). The route `mixed` has a policy `storm2` with two retries on 5xx
and no outlier detection. This is the failure the step shows on purpose.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: storm2
  namespace: p02-08-app
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: mixed
  retry:
    numRetries: 2
    retryOn:
      triggers: ["5xx"]
```


```bash
lg load $GW:80 "/mixed" 300 30 $IPS_ALL
```

<!-- gate: output -->
```
client requests=300 concurrency=30 statuses={200: 300}
upstream requests=468 (1.56 per client request) by Pod: shop-bad-6ccd84b8b8-mj2jj: 168, shop-good-7b7f88cc5d-glc56: 153, shop-good-7b7f88cc5d-tn4x2: 147
```

The bad Pod took 168 of the 468 upstream requests, about a third of the
traffic. All 300 client requests returned 200, because a retry landed on a
good Pod. Each retry picks a Pod again, and the bad Pod is one of three, so all
three attempts of one request can reach it and the client then sees a 503. That
did not happen in this run, and an earlier run of this step returned 299 200s
and one 503, so the number of failures varies. The failure was hidden from the
clients, and the price was 56 percent more load: 468 upstream requests for 300
client requests, 1.56x.

Hiding the failure is what makes this case dangerous. The clients look healthy,
or nearly so (an occasional 503 in 300 is easy to miss), so nothing on their
side raises an alarm, and the bad Pod keeps its share of the traffic. Only the counter at
the backend shows it.

#### Step 19: passive health checking

Passive health checking, which Envoy calls outlier detection, watches the real
responses from each endpoint. When an endpoint returns enough 5xx responses in
a row, Envoy ejects it from the set that receives traffic. The
[outlier detection page][outlier] describes the process. The ejection lasts
`baseEjectionTime` multiplied by the number of times that endpoint has been
ejected in a row, so a Pod that keeps failing stays out longer each time.
`maxEjectionPercent` caps how much of the pool can be out at once.

The lab updates the policy `storm2` of step 18, so the `storm` policy of the
retry steps stays as it was. The two retries stay. This fragment shows the
block added to the spec:

```yaml
# fragment, added to the spec of the policy storm2
spec:
  healthCheck:
    passive:
      consecutive5XxErrors: 3
      interval: 1s
      baseEjectionTime: 30s
      maxEjectionPercent: 50
```

The CRD defaults are `consecutive5XxErrors` 5, `baseEjectionTime` 30s (the
same as the lab used), `interval` 3s, `maxEjectionPercent` 10, and
`alwaysEjectOneEndpoint` false. The source comment on `alwaysEjectOneEndpoint` says it decides whether
at least one host is ejected regardless of `maxEjectionPercent`. This lab used
3 errors, 1 s and 50 percent. The lab did not test the default
`maxEjectionPercent` on three Pods, so do not read 50 percent as a
recommendation. Pick the value for your own pool size and check it under
load.

Read the health check back from the cluster:

```bash
k get backendtrafficpolicy storm2 -o jsonpath='{.spec.healthCheck}{"\n"}'
```

<!-- gate: output -->
```
{"passive":{"alwaysEjectOneEndpoint":false,"baseEjectionTime":"30s","consecutive5XxErrors":3,"consecutiveLocalOriginFailures":5,"interval":"1s","maxEjectionPercent":50,"splitExternalLocalOriginErrors":false}}
```

Then run the same mixed load as step 18:

```bash
lg load $GW:80 "/mixed" 300 30 $IPS_ALL
```

<!-- gate: output -->
```
client requests=300 concurrency=30 statuses={200: 300}
upstream requests=305 (1.02 per client request) by Pod: shop-bad-6ccd84b8b8-mj2jj: 5, shop-good-7b7f88cc5d-glc56: 151, shop-good-7b7f88cc5d-tn4x2: 149

check: the bad Pod was ejected after a handful of requests: ok
```

The backend took 304 requests for 300 client requests, 1.01x. The bad Pod got
4, and the two good Pods split the rest at 147 and 153. Passive checks learn
from real responses, so the first few requests still reach the bad Pod. The
ejection needs 3 consecutive 5xx responses. The fourth request was probably
already on its way, with 30 clients at once, but the lab did not trace it.
After that, the retries stop paying for it.

#### Step 20 (deliberate): a circuit breaker limit

A retry budget limits retries. A circuit breaker limits the requests
themselves. Here `maxParallelRequests` caps how many requests can be
outstanding to the cluster at once. The policy `limit` targets the route
`slow`. This step sends more load than the limit allows, on purpose:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: limit
  namespace: p02-08-app
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: slow
  circuitBreaker:
    maxParallelRequests: 10
```

When the cap is reached, Envoy refuses the next request instead of queueing
it. The [circuit breaking page][cb-arch] describes the limit as the maximum
number of requests that can be outstanding to all hosts in a cluster at any
given time. Overflow is counted in `upstream_rq_active_overflow`, and the
router sets `x-envoy-overloaded` on the response.

The lab sends 40 clients at once, and each request takes 1 s:

```bash
lg load $GW:80 "/slow?delay=1" 40 40 $IPS_GOOD
```

<!-- gate: output -->
```
client requests=40 concurrency=40 statuses={503: 30, 200: 10}
upstream requests=10 (0.25 per client request) by Pod: shop-good-7b7f88cc5d-glc56: 4, shop-good-7b7f88cc5d-tn4x2: 6
```

Ten requests were served and 30 were refused with 503 at the gateway. The
backend counted only the 10 it served, so the refused requests never reached a
Pod.

Then the lab changes `maxParallelRequests` to 5 in the same policy, waits for
it to reach Envoy, and runs the same command again:

```bash
lg load $GW:80 "/slow?delay=1" 40 40 $IPS_GOOD
```

<!-- gate: output -->
```
client requests=40 concurrency=40 statuses={503: 35, 200: 5}
upstream requests=5 (0.12 per client request) by Pod: shop-good-7b7f88cc5d-glc56: 4, shop-good-7b7f88cc5d-tn4x2: 1
```

This second run served 5 requests and refused 35. The gateway accepts only as
many requests as the limit allows and refuses the rest at once. Set the limit
from the concurrency your backend can finish, not from the number of clients
you expect. The earlier run with `maxPendingRequests: 0` refused all 40
requests, which is why this lab leaves that field at its default.

Retries hide failures from the client and add load to the backend. The counter
at the backend is the only place that shows both, so check it before and after
you change a retry or a health check, and check it under load, not with a
single request.

### Part C, second half: jitter, deadlines and amplification (steps 20a to 20h)

The first half of Part C counted one layer of retries. This half is a second
script,
[`labs/02-08-retries.sh`](../examples/security-lab/labs/02-08-retries.sh),
that needs a fresh kind cluster of its own. It refuses the same clusters as
the first script and exits with status 2 on the same conditions. It uses the
same Envoy Gateway, v1.10.1. Step 20a checks the install file against its pin
and the digest GitHub publishes before anything is applied, as step 1 does.

**Run it.** The script refuses a cluster that already has a Gateway API CRD.
The first script installs those CRDs and removes them when it ends, so the
cluster of the first script can be used again only after that script has
finished and cleaned up. The simplest course is to delete that cluster and
make a new one. As before, the cluster config mounts a file by a path relative
to `full-guide/`, so create the cluster from there and run the script from the
repository root:

```bash
(cd full-guide && kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml)
bash full-guide/examples/security-lab/labs/02-08-retries.sh
kind delete cluster --name bookstore
```

Step 20b builds the namespace `p02-08-retries`, which is restricted, and a
load client `lg`. It also builds one backend, six second-hop servers (`api1`,
`api3`, `api4`, `apib`, `apid0` and `apid1`) that differ only in their
environment, one Gateway, five HTTPRoutes (`a1`, `g3`, `all3`, `all4` and
`bud`) and four BackendTrafficPolicies. The backend counts the requests it
receives and how long it worked. The three tables below show the routes and
second hops, the second-hop environment and the policies. `$GW` is set as in
step 4, and `lg` now has the commands `herd`, `load`, `deadline` and `stats`.

```bash
k get httproute -o custom-columns='ROUTE:.metadata.name,SECOND_HOP:.spec.rules[0].backendRefs[0].name'
```

<!-- gate: output -->
```
ROUTE   SECOND_HOP
a1      api1
all3    api3
all4    api4
bud     apib
g3      api1
```

```bash
k get deploy -o custom-columns='SERVER:.metadata.name,ATTEMPTS:.spec.template.spec.containers[0].env[?(@.name=="ATTEMPTS")].value,BUDGET:.spec.template.spec.containers[0].env[?(@.name=="BUDGET")].value,PROPAGATE:.spec.template.spec.containers[0].env[?(@.name=="PROPAGATE")].value'
```

<!-- gate: output -->
```
SERVER    ATTEMPTS   BUDGET   PROPAGATE
api1      1          <none>   <none>
api3      3          <none>   <none>
api4      4          <none>   <none>
apib      3          0.1      <none>
apid0     3          <none>   0
apid1     3          <none>   1
backend   <none>     <none>   <none>
lg        <none>     <none>   <none>
```

```bash
k get backendtrafficpolicy -o custom-columns='POLICY:.metadata.name,ROUTE:.spec.targetRefs[0].name,RETRIES:.spec.retry.numRetries,BUDGET%:.spec.circuitBreaker.retryBudget.percent.numerator'
```

<!-- gate: output -->
```
POLICY   ROUTE   RETRIES   BUDGET%
all3     all3    2         <none>
all4     all4    3         <none>
bud      bud     2         20
g3       g3      2         <none>
```

#### Step 20c (deliberate): sixty clients retry in step, then with jitter

The first attempt of each client is one burst by definition, so the lab counts
retries only. Here sixty clients make five attempts each against a backend
that fails every call. The backoff base is 1 s and the cap is 8 s. Full jitter
means a wait drawn uniformly between 0 and min(cap, base x 2^n), where n is 0
for the wait before the first retry, so that wait is drawn from 0 to base.
This is the lab's own scheme, and it differs from Envoy's, described below.
The script's function is one line:

```python
def full_jitter(base, cap, n): return random.uniform(0, min(cap, base * 2 ** n))
```

```bash
lg herd 60 5 1.0 8 nojitter
```

<!-- gate: output -->
```
60 clients, 5 attempts each, backoff base 1 s, cap 8 s, no jitter
backend requests=300, of which retries=240; most retries in any 100 ms window=60, 100 ms buckets with retries=7
busiest 100 ms buckets of retries (seconds after the first retry: retries): 0.0: 60, 6.1: 36, 14.1: 36, 2.1: 33, 2.0: 27, 6.0: 24
```

```bash
lg herd 60 5 1.0 8 jitter
```

<!-- gate: output -->
```
60 clients, 5 attempts each, backoff base 1 s, cap 8 s, full jitter
backend requests=300, of which retries=240; most retries in any 100 ms window=13, 100 ms buckets with retries=86
busiest 100 ms buckets of retries (seconds after the first retry: retries): 0.0: 11, 0.3: 11, 0.9: 11, 0.1: 8, 0.8: 7, 1.0: 7
```

Without jitter the retries stay in step. The busiest 100 ms window holds 60
retries. With full jitter the busiest window holds 13, and the retries reach
86 of the 100 ms buckets instead of 7. The busiest window with jitter was 12
to 16 across the three runs of the script.

Envoy Gateway's own retry backoff is already fully jittered. Envoy draws the
wait before retry N from 0 to (2^N - 1) x base, a different formula from the
lab's. Its default base interval is 25 ms, so the first retry waits
between 0 and 24 ms ([router filter][envoy-router]). Steps 16 and 17 used that
backoff. This step did not read the delays Envoy computed, and it sets its
backoff in the client, not in the proxy.

The limit is that every client makes the same number of attempts here. Jitter
spreads the attempts that happen, and it does not reduce how many there are.
The AWS Architecture Blog reports that with 100 contending clients jitter cut
the call count by more than half ([AWS Architecture Blog][aws-backoff]). This
lab does not measure that. It measures the spike in the busiest window, not
the call count.

#### Step 20d (deliberate): a deadline through two hops

gRPC does not set a deadline by default, so a call with none runs until it
ends ([gRPC deadlines][grpc-deadlines]). In this step the client has a
patience of 1 s, and it sends the time it has left in the `X-Deadline-Ms`
header. Two second hops answer the same calls. `apid0` (`PROPAGATE` 0) ignores
the header and tries three times, with 3 s per try. `apid1` (`PROPAGATE` 1)
gives each try the time left less 100 ms, and it passes the rest on less 50
ms. The backend stops at that time and answers 504. The backend hangs for 5 s,
so without a stop time it works the full 5 s on every try.

The per-try allowance is two lines of the second hop's code:

```python
rem = ddl - time.monotonic() - 0.1               # time left, less a 100 ms reserve
tmo, h = min(per_try, rem), {"X-Deadline-Ms": str(int((min(per_try, rem) - 0.05) * 1000))}
```

If `rem` is 50 ms or less, the hop makes no further try and answers 504.

The budget is arithmetic. The client's 1000 ms, less a 100 ms reserve, leaves
about 900 ms for the first try. The trail below reports `allowed 899 ms`,
which is 900 less the time already used. The backend gets about 849 ms of it,
after the 50 ms that the second hop keeps back.

```bash
lg deadline apid0:8080 "/call?delay=5" 10 1.0
```

<!-- gate: output -->
```
calls=10 client deadline=1.0 s outcomes={'client timeout': 10} slowest=1.0 s
```

```bash
sleep 16
lg stats
```

<!-- gate: output -->
```
backend started=30 busy=150.0 s aborted=0
```

```bash
lg deadline apid1:8080 "/call?delay=5" 1 1.0
```

<!-- gate: output -->
```
calls=1 client deadline=1.0 s outcomes={504: 1} slowest=0.9 s
answer after 0.86 s: {"attempts": 2, "trail": ["attempt 1: allowed 899 ms, got 504 after 851 ms", "attempt 2 not made: no time left"]}
```

```bash
lg deadline apid1:8080 "/call?delay=5" 10 1.0
```

<!-- gate: output -->
```
calls=10 client deadline=1.0 s outcomes={504: 10} slowest=0.9 s
```

```bash
sleep 3
lg stats
```

<!-- gate: output -->
```
backend started=10 busy=8.5 s aborted=10
```

The client sends `X-Deadline-Ms` on every call, to both second hops. The
difference is whether the second hop passes the deadline on. When the second
hop ignored the header (`apid0`), the client saw `client timeout` for all ten
calls, at 1.0 s each. The backend still did the work: 30 tries of 5 s each,
which is 150.0 s for ten calls that nobody waited for. When the second hop
passed the deadline on (`apid1`), the client got a 504 at 0.9 s. The trail of
one call shows that the first try was allowed 899 ms and got a 504 after 851
ms, and that the second try was not made because no time was left. The backend
started 10 tries and worked for 8.5 s, which is ten times about 850 ms. It
abandoned all ten.

The 150.0 s depends partly on this backend, which never checks whether the
caller is still there. That is common for plain HTTP handlers. A gRPC server
is told when the caller's deadline passes and can stop its own work. An
explicit deadline still helps when a hop retries or fans out, because the
next hop needs to know how much time is left.

Three sources frame this. gRPC can pass a deadline on to outgoing calls on its
own, and it does so by default in Java and Go. It sends the time left, not the
clock time, so clock skew does not matter ([gRPC deadlines][grpc-deadlines]).
This lab passes its own header instead. Envoy's route timeout includes all
retries, so backoff counts against it ([router filter][envoy-router]). The SRE
book says that after the deadline the client does not care what work the
server does ([Addressing cascading failures][sre]).

#### Step 20e (deliberate): retries at three layers

Three layers that each make three attempts give 3 x 3 x 3 = 27 requests at the
bottom for one client request. Four attempts at each of three layers give
4 x 4 x 4 = 64, the SRE example of Step 16, here measured. The AWS Builders' Library describes a
five-deep stack with three retries at each layer, which raises the load on the
database 243 times, 3^5 ([Builders' Library][aws-builders]). The lab does not
run five layers. A retry count is one less than the attempts: `numRetries: 2`
is three attempts. By that rule AWS's 243 counts three attempts per layer
(3^5). With three retries, meaning four attempts, the same stack would be
4^5 = 1024.

```bash
for a in 3 4; do echo "$a attempts at each of 3 layers: $a x $a x $a = $((a*a*a)) requests at the bottom for one client request"; done
```

<!-- gate: output -->
```
3 attempts at each of 3 layers: 3 x 3 x 3 = 27 requests at the bottom for one client request
4 attempts at each of 3 layers: 4 x 4 x 4 = 64 requests at the bottom for one client request
```

The lab sends 40 client requests, 20 at a time, to a backend that answers 503
after 0.1 s. Each route adds layers. The table divides the backend's count by
the client requests.

| Route | Client attempts | Gateway numRetries | Second-hop attempts | Backend requests per client request |
|---|---|---|---|---|
| `/a1` | 1 | none | 1 | 1.00 |
| `/a1` | 3 | none | 1 | 3.00 |
| `/g3` | 1 | 2 | 1 | 3.00 |
| `/g3` | 3 | 2 | 1 | 9.00 |
| `/all3` | 3 | 2 | 3 | 27.00 |
| `/all4` | 4 | 3 | 4 | 64.00 |

The two-layer run, `/g3` with three client attempts, makes nine:

```bash
lg load $GW:80 "/g3?delay=0.1&status=503" 40 20 3 0
```

<!-- gate: output -->
```
client requests=40 concurrency=20 attempts per request<=3 client budget=none statuses={502: 40}
backend requests=360 (9.00 per client request)
```

The three-layer run, `/all3`, makes 27:

```bash
lg load $GW:80 "/all3?delay=0.1&status=503" 40 20 3 0
```

<!-- gate: output -->
```
client requests=40 concurrency=20 attempts per request<=3 client budget=none statuses={502: 40}
backend requests=1080 (27.00 per client request)
```

The four-attempt run, `/all4`, makes 64:

```bash
lg load $GW:80 "/all4?delay=0.1&status=503" 40 20 4 0
```

<!-- gate: output -->
```
client requests=40 concurrency=20 attempts per request<=4 client budget=none statuses={502: 40}
backend requests=2560 (64.00 per client request)
```

Each layer multiplies the requests that reach the layer below it. The `/all3`
route looks like this:

```text
client      3 attempts
  |
gateway     3 attempts (numRetries 2)
  |
api3        3 attempts (second hop)
  |
backend     counts every request it receives
```

The rule that follows is to retry at one layer, the one immediately above the
failing one. The SRE book's section on overload gives that rule, and it calls
several layers retrying a combinatorial explosion
([Handling overload][sre-overload]).

#### Step 20f: a retry budget at every layer

A budget limits retries, not attempts. The gateway's budget, from step 17,
counts concurrent retries as a share of the active requests, with a minimum of
three, so it caps how many retries run at once
([circuit breaker reference][cb-proto]). The client and the second hop in this
step use a ratio of retries to requests of 0.1. That ratio is the lab's own
code. The SRE book's per-client budget is also 10 percent
([Handling overload][sre-overload]). gRPC's retry throttling uses a token
count, and it is cited below and not run.

The lab's budget rule is short. Each request deposits 0.1 token, up to 10
saved, and each retry takes 1 token. A retry is allowed only while a whole
token is available (the script also takes a lock, left out here):

```python
def deposit(s): s.tokens = min(10.0, s.tokens + s.ratio)    # once per request
def take(s):                                                # once per retry
    if s.tokens >= 1: s.tokens -= 1; return True
    return False
```

```bash
lg load $GW:80 "/all3?delay=0.1&status=503" 100 20 3 0
```

<!-- gate: output -->
```
client requests=100 concurrency=20 attempts per request<=3 client budget=none statuses={502: 100}
backend requests=2700 (27.00 per client request)
```

```bash
lg load $GW:80 "/bud?delay=0.1&status=503" 100 20 3 0.1
```

<!-- gate: output -->
```
client requests=100 concurrency=20 attempts per request<=3 client budget=0.1 statuses={502: 100}
backend requests=150 (1.50 per client request)
```

Without budgets, 100 client requests make 2700 backend requests, which is
27.00 each. With a budget at the client, at the second hop and at the gateway
on the `bud` route, the same 100 requests make 150, which is 1.50 each. The
ratio was about 1.5 in every run, between 1.47 and 1.55. The run did not
remove the budgets one at a time, so it does not rank them. The run did not
isolate which layer admits the extra requests. The client and second-hop
budgets are ratios of 0.1, so each allows about 10 retries per 100 requests.
The gateway budget is a cap on concurrent retries, not a ratio, so it can admit
more. The SRE book's 1.1 is for one per-client budget and is not a
like-for-like target. Every
client request still got a 502. The budget does not repair the failing
backend. It lowers the load that the failure puts on the backend.

### Part D: migrating 02.04's Ingress, and what the lab used

This part leaves the failure drills. Step 21 converts the Ingress of
[02.04](04-ingress.md) with a migration tool, and step 22 reports the memory
the whole lab used.

#### Step 21: ingress2gateway on 02.04's Ingress

[Chapter 02.04](04-ingress.md) wrote the Bookstore's Ingress for Traefik.
`ingress2gateway` is the Kubernetes SIG tool that reads Ingress objects and
prints Gateway API objects in their place. The lab used v1.2.0, which was
released on 2026-07-07. Get it from the
[project's releases][i2g-release]
and check the tarball against `checksums.txt` before you run it.

Run the conversion from your checkout of this repository. `REPO` is the
checkout's root. The script derives it from its own path, and
`REPO=$(git rev-parse --show-toplevel)` gives the same directory when you run
it inside the checkout:

```bash
ingress2gateway print --no-color --providers traefik --input-file "$REPO/full-guide/examples/bookstore/raw-manifests/50-ingress-traefik.yaml" 2>&1 | grep -v '^$\|generator\|^status\|parents: \[\]'
```

The output is the converted objects and two warnings. The grep in the
command drops blank lines and status noise.

<!-- gate: output -->
```text
┌─ WARN  ────────────────────────────────────────
│  Gateway API does not support configuring URL normalization (RFC 3986, Section 6). Please check if this matters for your use case and consult implementation-specific details.
│  source: STANDARD_EMITTER
└─
┌─ WARN  ────────────────────────────────────────
│  annotation "traefik.ingress.kubernetes.io/router.middlewares" (value: "bookstore-rewrite-api-prefix@kubernetescrd") on ingress bookstore/bookstore is not supported by the Traefik provider and will not be converted. Please review the Gateway API equivalent manually.
│  source: TRAEFIK
└─
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  annotations:
  name: traefik
  namespace: bookstore
spec:
  gatewayClassName: traefik
  listeners:
  - hostname: bookstore.localdev.me
    name: bookstore-localdev-me-http
    port: 80
    protocol: HTTP
  - hostname: bookstore.localdev.me
    name: bookstore-localdev-me-https
    port: 443
    protocol: HTTPS
    tls:
      certificateRefs:
      - group: ""
        kind: Secret
        name: bookstore-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  annotations:
  name: bookstore-bookstore-localdev-me
  namespace: bookstore
spec:
  hostnames:
  - bookstore.localdev.me
  parentRefs:
  - name: traefik
  rules:
  - backendRefs:
    - name: catalog
      port: 80
    matches:
    - path:
        type: PathPrefix
        value: /api/books
  - backendRefs:
    - name: orders
      port: 80
    matches:
    - path:
        type: PathPrefix
        value: /api/orders
  - backendRefs:
    - name: storefront
      port: 80
    matches:
    - path:
        type: PathPrefix
        value: /
```

The tool makes one Gateway named `traefik` in namespace `bookstore`. It has
two listeners for `bookstore.localdev.me`: HTTP on port 80, and HTTPS on
port 443 with its certificate from the Secret `bookstore-tls`. It makes one
HTTPRoute with three `PathPrefix` rules: `/api/books` goes to `catalog`,
`/api/orders` goes to `orders`, and `/` goes to `storefront`.

The second warning is the one to act on. The Traefik middleware in the
annotation is not converted, so the converted objects do not carry it. That
middleware is `bookstore-rewrite-api-prefix`, the piece that strips `/api`
before the request reaches the Service. Check that the converted output has
no rewrite:

```bash
ingress2gateway print --no-color --providers traefik --input-file "$REPO/full-guide/examples/bookstore/raw-manifests/50-ingress-traefik.yaml" 2>/dev/null | grep -c 'URLRewrite\|replacePath'
```

<!-- gate: output -->
```text
0
```

The count is 0. The `/api` prefix strip from 02.04 is lost in the converted
output, so a request for `/api/books` reaches `catalog` with the prefix still
on the path. Add the `URLRewrite` filter by hand, the way
[chapter 02.05](05-gateway-api.md) writes it in the HTTPRoute spec. Read
that chapter's Ingress to Gateway migration section before you apply the
converted objects. Do not apply the tool's output unchanged.

The warning `source: STANDARD_EMITTER` shows that the default emitter ran.
The providers and emitters the tool accepts are listed by
`ingress2gateway print --help`, in the
[project repository][i2g-repo].
The providers are apisix, cilium, gce, ingress-nginx, istio, kong, nginx,
openapi3 and traefik. The emitters are agentgateway, airlock-microgateway,
envoy-gateway, gce, kgateway and standard.

This step is about migration, not about the Ingress itself. ingress-nginx is
retired upstream. [Chapter 02.04](04-ingress.md) records the retirement, and
Gateway API is the target that chapter names.

#### Step 22: what the lab used

A footprint needs more than one number. This step reads four views of the
same run. `docker stats` gives each container's own memory use. `crictl`
inside the node gives the working set of each container that runs there. The
cgroup's `memory.peak` gives the highest use the node container reached, and
it counts page cache. `/proc/pressure/memory` shows how long tasks stalled for
memory, for the whole host.

`cname` is the kind cluster's name, which is the kubectl context without its
`kind-` prefix. The script sets it as `cname=${ctx#kind-}`, where `ctx` is
`kubectl config current-context`. Set it the same way before you run these
commands:

```bash
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker stats --no-stream --format '{{.Name}}  memory {{.MemUsage}}  cpu {{.CPUPerc}}' "$n"; done
```

<!-- gate: output -->
```text
lab-02-08-control-plane  memory 1.492GiB / 7.134GiB  cpu 21.67%
```

```bash
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do printf 'memory.peak of the node container (includes page cache): '; docker exec "$n" cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}'; done
```

<!-- gate: output -->
```text
memory.peak of the node container (includes page cache): 2751 MiB
```

```bash
for n in $(docker ps --filter label=io.x-k8s.kind.cluster=$cname --format '{{.Names}}'); do docker exec "$n" crictl stats 2>/dev/null | awk 'NR>1{v=$4; u=v; gsub(/[0-9.]/,"",u); n=v+0; if(u=="kB")n/=1024; else if(u=="B")n/=1048576; else if(u=="GB")n*=1024; s+=n; c++} END{printf "%d containers, working sets add up to about %.0f MiB\n", c, s}'; done
```

<!-- gate: output -->
```text
23 containers, working sets add up to about 1135 MiB
```

```bash
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory here"
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=1404786682
full avg10=0.00 avg60=0.00 avg300=0.00 total=962414484
```

Read the numbers in this order. The node container's own memory is 1.49 GiB
against a 7.13 GiB limit, which is the host's memory, as `docker stats`
reports it. The 23 containers inside the node add up to about 1094 MiB of
working set. The cgroup peak is 2751 MiB, higher than the working sets,
because it counts page cache as well. Use the working set to size a Pod, and
the peak to see how much the node touched during the run.

The pressure reading needs care. The `avg10`, `avg60` and `avg300` figures
are 0.00, so the host was not stalling for memory when the lab read them. The
`total` figures are counters of the whole host in microseconds since it
booted: 1404786682 is about 23 minutes. The host runs other labs and the
counters were not read before this one, so they say nothing about this run's
stall time. This run does not show whether it stalled for memory.

These figures describe one kind node on a 4 vCPU, 7 GiB lab host. They say
nothing about a machine with less memory. Measure your own run with the same
four views before you size anything from them.

## Cited, not run

These points are not run by the lab. Each one is listed with the source that
states it, so read it as the source states it and not as a result measured
here.

- **HTTPRoute core retry (GEP-1731).** It was Experimental through Gateway API
  v1.6.x, and v1.7.0 (2026-10-29) promoted it to the Standard channel. The lab
  retried with Envoy Gateway's BackendTrafficPolicy and only showed in step 2
  that `kubectl explain httproute.spec.rules.retry` answers on the bundled
  v1.6.1 experimental CRDs. From Envoy Gateway v1.3 the core retry takes
  precedence over the policy, and the lab did not test that. Sources: [the
  v1.7.0 release notes][gwapi-1-7], [GEP-1731][gep-1731] and [the Envoy
  Gateway retry task][eg-retry].
- **Gateway API retry budgets (GEP-3388).** This is a proposal, and the lab
  does not use it. The lab uses Envoy's `retryBudget`, set through
  `circuitBreaker.retryBudget` of the BackendTrafficPolicy. Source:
  [GEP-3388][gep-3388].
- **BackendTLSPolicy and TLS between the gateway and the backend.** The lab
  uses plaintext h2c and HTTP inside the cluster. Mesh mTLS is the subject of
  [11.04](../11-advanced-production-patterns/04-service-mesh.md). Source:
  [Envoy Gateway backend TLS task][eg-backend-tls].
- **A cloud load balancer in front of the gateway, and its idle timeout.** The
  lab uses no cloud account, and the proxy Service is a ClusterIP. Read the
  chosen cloud's load balancer documentation for the idle timeout. Parts 10
  and 14 cover the clouds.
- **WebSocket upgrade and drain through the gateway.** The lab ran SSE only.
  Source: the `kubernetes.io/ws` and `kubernetes.io/wss` values in [Service
  appProtocol][app-proto].
- **Client-side DNS re-resolution after a scale-up.** The lab ran a fixed
  three Pods. The channel argument `grpc.dns_min_time_between_resolutions_ms`
  defaults to 30 seconds. Source: [the channel argument keys][channel-args].
- **A packet capture of the GOAWAY frame.** The lab shows only the effect, a
  busiest Pod that changed four times in 40 seconds. The server also adds plus
  or minus 10 percent of jitter to the age, and step 8 did not measure it.
  Source: [gRPC proposal A9][grpc-a9].
- **Active health checks.** The lab ran passive health checking only, which is
  outlier detection. `healthCheck.active` of the BackendTrafficPolicy was not
  used. Source: [the Envoy Gateway API reference][eg-api].
- **Other ingress2gateway providers and emitters.** Only the Traefik provider
  with the standard emitter ran in step 21. The `envoy-gateway` emitter and
  the `ingress-nginx` provider did not run. Source: `ingress2gateway print
  --help` of v1.2.0 and [the project repository][i2g-repo].
- **ghz as the gRPC load tool.** The lab uses a short Python client over
  grpcio, because it needs the answer of each Pod, which ghz does not tally.
  Source: [ghz][ghz].
- **The default `maxEjectionPercent` of 10 with three Pods.** The lab set 50
  in step 19 and did not test the default. Sources: the BackendTrafficPolicy
  CRD in Envoy Gateway v1.10.1 (default 10) and [Envoy's outlier detection
  page][outlier].
- **Envoy's own retry counters.** The lab counts retries at the backend with
  each Pod's request counter. It did not read
  `envoy_cluster_upstream_rq_retry` or capture packets, so there is no second
  count to compare. Source: [the Envoy Gateway retry task][eg-retry].
- **The retry budget floor.** `min_retry_concurrency` defaults to 3. Step 17
  set the 20 percent budget and did not test the floor. Source: [the circuit
  breaker reference][cb-proto].
- **Repeated ejection.** Envoy multiplies `base_ejection_time` by the number
  of times a host has been ejected in a row, and it skips an ejection above
  `max_ejection_percent`. Step 19 set a 30 s ejection and did not test
  repeats. Source: [Envoy's outlier detection page][outlier].
- **The retry side of the circuit breaker.** Envoy recommends retry budgets
  over the static active-retries limit. Step 20 ran the request limit only.
  Source: [Envoy's circuit breaking page][cb-arch].
- **EnvoyProxy shutdown defaults.** The defaults are `drainTimeout` 60s and
  `minDrainDuration` 10s. Step 14 set 20s and 5s, so the defaults were cited
  and not run. Source: [EnvoyProxy types][eg-envoyproxy].

- **gRPC retry policy and throttling.** The service config holds
  `maxAttempts`, `initialBackoff`, `maxBackoff`, `backoffMultiplier` and
  `retryableStatusCodes`. Its throttling keeps a token count per server: a
  failed RPC takes one token, a success adds `tokenRatio`, and retries pause
  while the count is below half of `maxTokens`. The page says the backoff gets
  plus or minus 20 percent of jitter. The lab did not run it: the client and
  second-hop budgets in step 20f are the lab's own ratio code, and the gateway
  budget counts concurrent retries. Source: [gRPC retry guide][grpc-retry].
- **Automatic deadline propagation and `grpc-timeout`.** Some gRPC
  implementations pass an incoming deadline on to outgoing calls. Go and Java
  do it by default, and C++ must enable it. The remaining time goes on the wire
  as the `grpc-timeout` header. Step 20d passed its deadline in its own
  `X-Deadline-Ms` header and did not run gRPC's. Sources: [gRPC deadlines
  guide][grpc-deadlines] and [the gRPC HTTP/2 protocol][grpc-http2].
- **Equal and Decorrelated jitter, and the AWS SDK retry quota.** The AWS
  Architecture Blog names Full, Equal and Decorrelated jitter. Step 20c ran full
  jitter only. The AWS SDK limits retries locally with a token bucket, added in
  2016. The lab ran neither. Sources: [AWS Architecture Blog][aws-backoff] and
  [Builders' Library][aws-builders].
- **Envoy's own computed backoff.** Envoy retries with a fully jittered
  exponential backoff, a 25 ms base and a default cap of 10 times the base,
  which is 250 ms. Step 20c did not read the delays from the proxy. Sources:
  [router filter][envoy-router] and [the retry types in Envoy Gateway
  v1.10.1][eg-retry-types].
- **Envoy's per-try timeout and `x-envoy-upstream-rq-timeout-ms`.** The route
  timeout includes all retries, and the header sets it per request. The lab set
  no per-try timeout and did not send that header. Its deadline in step 20d is
  its own header. Source: [router filter][envoy-router].
- **The call-count reduction from jitter.** The AWS Architecture Blog reports
  that with 100 contending clients jitter cut the call count by more than half.
  The lab's clients make a fixed number of attempts, so step 20c measures the
  spike in the busiest window and not the count. Source: [AWS Architecture
  Blog][aws-backoff].
- **Five layers of retries.** The AWS Builders' Library gives 3^5 = 243 times
  the load for a five-deep stack with three retries at each layer. That 243
  counts three attempts per layer. Three retries, meaning four attempts,
  would give 4^5 = 1024. The lab measured 27 and 64 with three layers.
  Source: [Builders' Library][aws-builders].

## How it works under the hood

### The connection and the stream at each hop

A gRPC client opens one HTTP/2 connection and sends every call on it as a
separate stream. Many streams share that one TCP connection at the same time.
This is multiplexing, and it is why one channel can carry hundreds of calls
without opening hundreds of sockets.

The multiplexing decides where balancing can happen. A layer 4 balancer
chooses a backend per TCP connection. kube-proxy works this way, so every
stream on one client connection reaches the same Pod. [Chapter
02.07](07-service-data-path.md) shows the kube-proxy data path, and
[chapter 02.02](02-services.md) covers Services. Steps 5 to 7 of the lab run
this path, first through a ClusterIP and then with the balancing moved.

A layer 7 gateway reads each HTTP/2 stream, so it can pick a backend per
request. A GRPCRoute at the gateway does that. On the client side, the gRPC
library can balance too. Its default policy, `pick_first`, sends every RPC to
the first connected address. `round_robin` opens a subchannel to each address
and sends each RPC to the next ready one. The policy is chosen in the service
config, as `{"loadBalancingConfig":[{"round_robin":{}}]}`.
Sources: [the gRPC load balancing policies][grpc-lb-policy] and
[the service config][grpc-service-config].

A server can also end a connection on purpose. With `MAX_CONNECTION_AGE`, the
server sends GOAWAY with NO_ERROR and the debug data `max_age`. It lets
outstanding RPCs finish, then closes. The client opens a new connection, and
the new connection can land on a different Pod. Step 8 sets this on the
servers. The GOAWAY is the signal that starts the grace period, and the
grace period is the time the server waits before it closes the connection
for good.
Source: [gRPC proposal A9][grpc-a9].

At the gateway there are two connections per call. One is the client's
connection to the proxy. The other is the proxy's own connection to each
backend, and the limits in the next subsection apply to that one. A stream
that is open when the proxy shuts down needs the drain to finish it, which is
covered by the EnvoyProxy shutdown below.

### What a retry budget and an outlier detector count

A retry budget and an outlier detector look at the same failures, but they
count different things.

The Envoy cluster has limits: `maxConnections`, `maxParallelRequests`,
`maxParallelRetries` and `maxPendingRequests`, each with a default of 1024 in
Envoy Gateway's API. These limits cover the whole cluster, not one host.
A request past the `maxParallelRequests` limit is counted in
`upstream_rq_active_overflow`, and the router sets `x-envoy-overloaded`.
Envoy Gateway's `retryBudget` takes precedence over `maxParallelRetries`, as
the CRD says.

A retry budget bounds retries that run at the same time. Envoy sets the budget
as a percent of the sum of active requests and active pending requests. The
default percent is 20, and `min_retry_concurrency` defaults to 3. A retry
budget overrides the retry circuit breaker. The budget limits concurrent
retries, not retries per second, so a slow backend can still see a steady
stream of retries that never exceed the budget at any one moment.
Sources: [the circuit breaker reference][cb-proto] and
[Envoy's circuit breaking page][cb-arch].

Retries have their own switch. BackendTrafficPolicy retry is off unless you
set it. When it is set, `numRetries` defaults to 2, and `retryOn` chooses
which failures count. Steps 16 and 17 use `numRetries: 3` on 5xx, then the
same retries inside a budget of 20 percent.
Source: [the Envoy Gateway retry task][eg-retry].

An outlier detector counts failures per endpoint, not per cluster. Its
passive check watches live responses. `consecutive5XxErrors` defaults to 5,
`interval` defaults to 3s, and `baseEjectionTime` defaults to 30s. An
endpoint with that many 5xx responses in a row is ejected for the ejection
time. Envoy's ejection time is `baseEjectionTime` multiplied by the number
of times that endpoint has been ejected in a row, so a repeatedly failing Pod
stays out longer each time. `maxEjectionPercent` defaults to 10 and caps how
much of the pool may be out at once. `alwaysEjectOneEndpoint` defaults to
false. Step 19 sets three consecutive 5xx and a 30 s ejection.
Sources: [the Envoy Gateway API reference][eg-api] and
[Envoy's outlier detection page][outlier].

The two work together but not the same way. A retry budget keeps retries
from piling onto a struggling backend. An outlier detector takes a failing
Pod out of the pool, so the retries and new requests go to the Pods that are
still healthy. Neither one fixes a whole backend that fails everywhere, which
is when the request must fail fast instead.

The BackendTrafficPolicy is an Envoy Gateway extension of Gateway API, at
`v1alpha1`. Envoy Gateway's controller reads it, checks it, and turns it into
Envoy configuration for the proxy. The status condition `Accepted` on the
policy says the controller took it. It does not say the proxy already runs the
new configuration. The proxy receives the configuration after the controller
pushes it, so a test run right after `Accepted` can use the old behaviour. In
the lab a 10 to 16 second sleep after `Accepted` still measured the previous
policy, so the script waits 30 seconds. The lab did not measure the
propagation time. Check the proxy's behaviour, not only the policy status,
before you measure anything.

EnvoyProxy sets how the proxy shuts down. `spec.shutdown` has
`healthCheckFailureDelay` (default 0s), `drainTimeout` (default 60s) and
`minDrainDuration` (default 10s). The `drainTimeout` should be less than the
Pod's `terminationGracePeriodSeconds`, or the kubelet can kill the proxy
before the drain ends. Step 14 uses `drainTimeout` 20s and `minDrainDuration`
5s against a 40 s stream. The field comments in
[envoyproxy_types.go][eg-envoyproxy]
give the exact meaning of each.

The proxy Pod runs a second container, the shutdown-manager. In the lab it
runs the same image digest as the controller, `envoyproxy/gateway:v1.10.1`,
which resolves to
`sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd`.
When you change the drain settings, compare them with the Pod's
`terminationGracePeriodSeconds`, because `drainTimeout` has to fit inside it.
Envoy Gateway v1.10.1 sets that value itself: `expectedTerminationGracePeriodSeconds`
in `proxy/resource_provider.go` ([source][eg-proxy-provider]) returns
`drainTimeout` plus 300 s, or 360 s with the default drain. The lab's 20 s
drain gave 320 s, which step 4 printed. So the rule only bites if you override
the grace period yourself, for example with the `patch` field of
`envoyDeployment`.

## Production notes

Each callout states one rule. Where the lab ran the failure, the step number
in brackets points to the transcript. Where it did not, the callout says so.

> **In production:** set the request timeout on each route from the longest
> stream that route legitimately carries, not from the default. Envoy
> Gateway's default route request timeout is 15 seconds. In step 9 that
> default ended a 20 event stream after 14 events, with `done_event=False`.
> The lab's reader also raised `IncompleteRead`, but another client may not.
> The knob is `timeouts.request` on the HTTPRoute rule, see
> the [HTTP timeouts task][envoy-timeouts]. Set a `streamIdleTimeout` beside
> it. In Envoy Gateway v1.10.1 a route with a request timeout gets an idle
> timeout of at least one hour, and `0s` disables it, so the 5 minute Envoy
> default does not apply ([source][eg-route]).

> **In production:** send a heartbeat often enough to stay under the smallest
> idle timer on the path. The path has more timers than the gateway. A load
> balancer in front of the cluster closes an idle connection on its own
> clock. The SSE specification notes that a comment line sent "every 15
> seconds or so" keeps legacy proxies from dropping the connection. The nginx
> default `proxy_read_timeout` is 60 seconds, and it applies between two
> successive reads. Cloud load balancer idle timeouts are cited here and not
> run in the lab. Read your provider's documentation for the value, and treat
> it as the smallest timer on the path.

> **In production:** give every event an `id:` so the browser sends
> `Last-Event-ID` when it reconnects. Send two named end markers: `event: done`
> when the stream is complete, and `event: bye` when the server stops it on
> purpose, which tells the client to resume with `Last-Event-ID`. Step 13
> shows why. The server that exited without a marker sent neither, and the
> `sse-bye` server's `bye` came after 6 of 30 events, with `done_event=False`.
> A client that takes `bye` for completion accepts 6 of 30 events as the full
> result. An HTTP end, clean or cut, does not prove the stream finished, so
> the client waits for `done`. The
> resume design comes from the SSE specification, and the lab did not test a
> reconnect. Model serving is in [chapter 12.06][ch-12-06], and token streams
> from a model server are in chapter [12.15][ch-12-15].

> **In production:** retry only idempotent calls. Never retry a generation
> that already started, because the retry can start the same work again. Step
> 16 shows the cost of retrying every failure. 400 client requests that all
> returned 503 became 1600 upstream requests.

> **In production:** retry at one layer only. Retries at each layer multiply.
> Three layers that each retry three times (four attempts each) can make 64
> attempts (4^3) on the database. The SRE book makes this point in
> [Beyer et al., *Site Reliability Engineering*, chapter 22][sre].
> Pick the layer that retries, put a budget on it, and let the other layers
> pass errors through. Step 17 shows a budget at work. The same 400 requests
> made 488 upstream requests, not 1600.

> **In production:** add passive health checking, which is outlier detection,
> and set `maxEjectionPercent` on purpose. The default is 10 percent, and one
> Pod of three is a third of the pool. The lab ran three Pods with 50 percent
> in step 19, and the bad Pod took 4 of the 304 upstream requests. The lab
> did not test the default, so run your own pool size under load before you
> rely on it. Ejection limits the harm from one bad Pod. It does not fix that
> Pod, and someone still needs to look at it.

> **In production:** set `MaxConnectionAge` to minutes, not seconds, and keep
> the jitter the gRPC library applies. Step 8 used 5 s so that connection
> rotation was visible within a 40 second run. Every rotation closes a
> connection and opens a new one. The gRPC server connection management
> proposal adds plus or minus 10 percent of jitter to the age, so connections
> do not all expire together. The grace period has no jitter.

> **In production:** a GRPCRoute makes the gateway balance each call, so one
> long-lived channel does not stay on one backend. A service mesh can do the
> same balancing from inside the cluster. See
> [chapter 11.04](../11-advanced-production-patterns/04-service-mesh.md).
> Pick one layer for it, the same as with retries.

> **In production:** treat the gateway as a workload that needs the baseline.
> The lab checked the Envoy Gateway v1.10.1 `install.yaml` against the
> SHA-256 that GitHub publishes for the asset before it applied the file. The
> digest is:
> `sha256:fee298f4b50aecf1e61a356ca89df7efa12b07e897ed1e1a86f57e9fbe0ffb70`
> Pin the images by digest. Label the namespace `restricted` before the
> install, so the controller and certgen Pods are admitted under the restricted
> level. Read the proxy Pods too: step 4 prints their `securityContext`. They
> drop all capabilities, run as user 65532 and use the `RuntimeDefault`
> profile, but they do not set `readOnlyRootFilesystem`, because the Envoy
> Gateway source leaves it unset on purpose
> ([resource.go][eg-proxy-resource]). Write that exception down, or test an
> override, instead of assuming the whole baseline holds. Add a NetworkPolicy for the
> backends that admits only the proxy Pods and the clients, and test that a
> call from outside the list times out, as step 3 does. The lab leaves the `envoy-gateway-system`
> namespace itself without a NetworkPolicy, to keep the lab short: the
> controller and the proxies need allows for the API server and for the
> proxies' connection to the controller, and those depend on your CNI. That is
> a gap in the lab, not a pattern to copy.

> **In production:** `BackendTrafficPolicy`, `EnvoyProxy` and
> `ClientTrafficPolicy` are `v1alpha1` Envoy Gateway extensions, not Gateway
> API. Their fields can change between releases. Pin the Envoy Gateway version
> and read the CRD again when you upgrade.

> **In production:** plaintext HTTP/2 (h2c) is not encrypted. The lab's
> listener on port 80 carries gRPC and SSE in clear text. That is fine for a
> lab and not for a production path. Encrypting the gateway-to-backend hop
> needs a BackendTLSPolicy, and the bundled Gateway API CRDs include that kind.
> It is cited here and not run in the lab. A NetworkPolicy limits who can
> connect. It does not encrypt the traffic.

> **In production:** ingress-nginx is retired. Plan the move to Gateway API as
> a cutover with a rollback path, not as an edit to one file. Chapter
> [02.04](04-ingress.md) covers the retirement, and chapter
> [02.05](05-gateway-api.md) covers the Gateway API objects this chapter uses.

## Quick Reference

### Count upstream requests per Pod

The lab's load client is `lg`. `$GW` is the gateway address, and `$IPS_DOWN`
holds the Pod IPs of the backend. This is the load of steps 15 to 17:

```bash
lg load $GW:80 "/down?delay=0.1" 400 40 $IPS_DOWN
```

The output has two lines. The `upstream requests` line counts what the
backend Pods received and prints it by Pod. Divide the upstream count by the
client count to read the retry multiplier. In the lab it was 1.00 without
retries, 4.00 with three retries (step 16) and 1.22 with a budget (step 17).

### Read the retry policy on the cluster

`k` is kubectl in the transcript. The jsonpath prints the retry block of the
policy named `storm`:

```bash
k get backendtrafficpolicy storm -o jsonpath='{.spec.retry}{"\n"}'
```

The field list for each policy kind is on the cluster with `kubectl explain`.
Run `kubectl explain httproute.spec.rules.retry` to see the retry fields of
the HTTPRoute. The lab's v1.6.1 experimental CRDs have them, and so do the
v1.7.0 standard CRDs.

### Count backend requests per client request across layers

Divide the count at the backend by the client requests. The `lg load`
arguments are the path, the client requests, the concurrency, the client
attempts and the client budget:

```bash
lg load $GW:80 "/bud?delay=0.1&status=503" 100 20 3 0.1
```

The transcript's run prints `backend requests=150 (1.50 per client request)`.
The layers multiply (3 x 3 x 3 = 27 and 4 x 4 x 4 = 64;
[step 20e](#step-20e-deliberate-retries-at-three-layers) measures both). The caller sends the time it has left in
`X-Deadline-Ms`, and each hop passes on less of it.

### Secure manifests

These objects are gateway configuration, not Pods, so the Pod baseline from
[chapter 01.01](../01-core-workloads/01-pods.md) does not apply to them. The
Pods behind the gateway and the gateway Pods carry the baseline. Names are
placeholders. Set `namespace`, the gateway name and the Service names to your
own. The `1m` timeout is a placeholder too. Set it from your longest stream.

The retry, budget and passive health check go in one BackendTrafficPolicy.
Scope `targetRefs` to idempotent routes only.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: storm
  namespace: shop
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: shop
  retry:
    numRetries: 3
    perRetry:
      backOff:
        baseInterval: 25ms
        maxInterval: 250ms
    retryOn:
      triggers:
        - 5xx
  circuitBreaker:
    retryBudget:
      minRetryConcurrency: 3
      percent:
        numerator: 20
        denominator: 100
  healthCheck:
    passive:
      consecutive5XxErrors: 3
      baseEjectionTime: 30s
      interval: 1s
      maxEjectionPercent: 50
```

A GRPCRoute sends each gRPC call through the gateway. Clients connect to the
gateway's port over plaintext HTTP/2 in this lab.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: grpc
  namespace: shop
spec:
  parentRefs:
    - name: shop-gateway
  rules:
    - backendRefs:
        - name: grpc
          port: 50051
```

An HTTPRoute with a per-route request timeout, for the SSE routes. The timeout
replaces the 15 second default for this route only.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: sse
  namespace: shop
spec:
  parentRefs:
    - name: shop-gateway
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /sse
      timeouts:
        request: 1m
      backendRefs:
        - name: sse
          port: 8080
```

With a request timeout set, Envoy Gateway gives the route an idle timeout of
at least one hour. Set the idle timeout on purpose with a BackendTrafficPolicy
on the same route. The `30s` is a placeholder too. Set it from the longest
quiet gap on the stream, and send heartbeats under it.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: sse-idle
  namespace: shop
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: sse
  timeout:
    http:
      streamIdleTimeout: 30s
```

### Checklist

- [ ] Each route has a request timeout set from its longest legitimate stream,
      and a `streamIdleTimeout` beside it.
- [ ] Heartbeats run under the smallest idle timer on the path.
- [ ] Every event has an `id:`, the end marker is sent, and clients wait for it.
- [ ] Retries apply to idempotent calls only, and at one layer only, with
      jitter, inside a budget, and inside the caller's deadline (steps 20c to
      20f).
- [ ] A deadline is passed to the next hop, and a hop stops when it is gone.
- [ ] A retry budget is set. Outlier detection ejects at most
      `maxEjectionPercent` of the pool: set it for your pool size and check it
      under load.
- [ ] `MaxConnectionAge` is in minutes, with the library jitter on.
- [ ] The install file was checked against its published SHA-256.
- [ ] Images are pinned by digest, and the namespace is labelled `restricted`.
- [ ] A NetworkPolicy on the backends admits only the proxy Pods and the
      clients.
- [ ] Gateway-to-backend encryption is decided with BackendTLSPolicy, not
      assumed.
- [ ] The ingress-nginx cutover has a plan and a rollback path.

## Test your understanding

1. **Security.** The NetworkPolicy uses both a `namespaceSelector` and a
   `podSelector` in one `from` entry. Why not one of them alone?

    <details><summary>Show answer</summary>

    Within one `from` entry the two selectors must both match (the
    AND and OR rules are in [02.06's section on selectors][np-selectors] and in
    the [Kubernetes NetworkPolicy documentation][k8s-netpol]). A
    `podSelector` alone matches only Pods in the policy's own namespace. A
    `namespaceSelector` alone admits every Pod in each matching namespace. The
    first `from` entry admits the client Pods in this namespace. The second,
    a `namespaceSelector` and a `podSelector` in one entry, admits only Pods
    labelled `app.kubernetes.io/name=envoy` in `envoy-gateway-system`, which
    is the proxy Pods. Written as two separate entries, the same selectors
    would be an OR and would admit far more.

    </details>

2. **Security.** The lab's gateway-to-backend hop is plaintext h2c. What
   changes if that hop must be encrypted?

    <details><summary>Show answer</summary>

    The hop needs TLS on the backend and a BackendTLSPolicy that tells
    the gateway how to trust the backend's certificate. A NetworkPolicy does not
    encrypt the traffic, so it stays in place but no longer carries the
    confidentiality argument. This chapter cites BackendTLSPolicy and does not
    run it.

    </details>

3. **Streams (steps 9 and 13).** In step 9 the route timeout cut a stream after
   14 of 20 events, and in step 13 the `sse-bye` server stopped one after 6
   of 30. Why does a transport signal not tell the client whether the stream
   finished, and which event does?

    <details><summary>Show answer</summary>

    The transport signal depends on the client and on how the body
    ends. In step 9 and in the `sse-exit` and `sse-ignore` runs of step 13, the
    lab's reader raised `IncompleteRead` (`http_end=cut (IncompleteRead)`), but
    the lab does not know that a curl, Go or Node client would, and a
    close-delimited body shows only a closed connection. In the `sse-bye` run
    the server ended the stream on purpose, so the reader saw
    `http_end=clean` with only 6 of 30 events. Only `event: done` shows that the
    stream completed. `event: bye` (step 13, `sse-bye`: 6 of 30 events,
    `bye_event=True`, `done_event=False`) shows a deliberate stop, so the client
    resumes with `Last-Event-ID`. A client that took `bye` for completion would
    accept 6 of 30 events as the full result.

    </details>

4. **Retry budget arithmetic (steps 16 and 17).** Step 16 makes 1600 upstream
   requests and step 17 makes 488. Where does each number come from?

    <details><summary>Show answer</summary>

    Each of the 400 client requests gets one attempt and three
    retries, so 400 times 4 is 1600. With the budget, the upstream count is 488,
    which is 400 first attempts plus 88 retries. The budget limits concurrent
    retries to 20 percent of active requests, with a minimum of 3, so the
    retries are capped rather than eliminated.

    </details>

5. **One channel (step 5).** One channel sent 300 calls and every call went to
   one Pod. The 300 channels spread across three Pods. Why does one channel
   stay on one Pod?

    <details><summary>Show answer</summary>

    kube-proxy balances connections, not calls. A channel is one
    HTTP/2 connection, and all its RPCs travel over that connection, so they
    land on the Pod the connection reached. Each new channel opens a new
    connection, and each connection can land on a different Pod. The connection
    level is covered in
    [chapter 02.02](02-services.md) and
    [chapter 02.07](07-service-data-path.md).

    </details>

6. **MaxConnectionAge jitter (step 8).** Why does production use jitter on
   the connection age, and why not a fixed 5 s?

    <details><summary>Show answer</summary>

    With a fixed age, every connection opened at the same moment
    expires at the same moment, and every client reconnects together. The
    jitter spreads the expiries across roughly ten percent around the age.
    Five seconds was chosen so the rotation was visible in the lab, and every
    rotation costs a new connection.

    </details>

7. **The 06.05 boundary.** A backend Pod is replaced in the middle of a long
   SSE stream. Which part of that is
   [chapter 06.05](../06-production-readiness/05-reliability-and-disruptions.md)
   and which part is this chapter?

    <details><summary>Show answer</summary>

    Chapter 06.05 covers the Pod's side of the restart: the disruption
    budget, graceful shutdown and the preStop hook. This chapter covers what the
    stream does at the gateway and the client: the end marker, `Last-Event-ID`
    on reconnect, and the request timeout that can cut a stream on its own.

    </details>

8. **Outlier ejection with one bad Pod (step 19).** The bad Pod received 4 of
   the 304 upstream requests, and every client request returned 200. Why 4,
   and why 304?

    <details><summary>Show answer</summary>

    The passive check ejects a Pod after 3 consecutive 5xx responses,
    so the bad Pod is removed after three failures. Retries sent those failed
    requests to healthy Pods, so the clients saw 200 each time. The total is
    300 successful attempts on the two good Pods plus the 4 attempts on the bad
    one. The fourth was probably already in flight when the ejection happened,
    with 30 clients at once, but the lab did not trace it. The lab set
    `maxEjectionPercent` to 50. It did not test the default of 10 percent, so
    the chapter does not say what the default would have done with one Pod of
    three.

    </details>

9. **Why 27 and not 9 (step 20e).** The `/g3` route, with three client
   attempts and `numRetries: 2` at the gateway, gave 9 backend requests for
   each client request. The `/all3` route gave 27. What was added, and what
   would 64 need?

    <details><summary>Show answer</summary>

    The `/all3` route adds a second hop that makes three attempts. It
    is a third layer, so the count is 3 x 3 x 3 = 27. For 64 each of the three
    layers needs four attempts, which is the `/all4` route: client 4, gateway
    `numRetries: 3` and a second hop with 4. `numRetries` counts retries, so the
    attempts are one more.

    </details>

10. **Why 150.0 s of backend work against 8.5 s, when the client saw a failure
    both times (step 20d).** What did passing the deadline on change?

    <details><summary>Show answer</summary>

    The client sent the header to both second hops. The one that
    ignored it (`apid0`) kept three tries going, and the backend had no signal
    that the caller had left. The one that passed the deadline on (`apid1`)
    gave the backend a stop time, and the backend stopped at it. The 8.5 s is
    ten tries of about 850 ms each. The client's timeout ended only its own
    wait.

    </details>

## Further reading

- Betsy Beyer, Chris Jones, Jennifer Petoff and Niall Richard Murphy, eds.,
  *Site Reliability Engineering: How Google Runs Production Systems* (2016),
  chapter 22, ["Addressing Cascading Failures"][sre]
- [Envoy Gateway documentation][eg-docs]
- [Gateway API, GRPCRoute reference][grpcroute-ref]
- [gRPC documentation][grpc-docs]
- [HTML Living Standard, server-sent events][sse]
- [Envoy router filter, retries and backoff][envoy-router]
- [gRPC deadlines guide][grpc-deadlines]
- [gRPC retry guide][grpc-retry]
- Google SRE book, ["Handling Overload"][sre-overload]
- AWS Builders' Library, [Timeouts, retries and backoff with
  jitter][aws-builders]. The older aws.amazon.com address redirects to it.
- AWS Architecture Blog, ["Exponential Backoff And Jitter"][aws-backoff]

[k8s-grpc]: https://kubernetes.io/blog/2018/11/07/grpc-load-balancing-on-kubernetes-without-tears/
[sre]: https://sre.google/sre-book/addressing-cascading-failures/
[matrix]: https://gateway.envoyproxy.io/news/releases/matrix/
[grpc-lb]: https://grpc.io/blog/grpc-load-balancing/
[app-proto]: https://kubernetes.io/docs/concepts/services-networking/service/#application-protocol
[proxy-img]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/shared_types.go
[r0605]: ../06-production-readiness/05-reliability-and-disruptions.md
[sse]: https://html.spec.whatwg.org/multipage/server-sent-events.html
[envoy-timeouts]: https://gateway.envoyproxy.io/docs/tasks/traffic/http-timeouts/
[envoy-idle]: https://www.envoyproxy.io/docs/envoy/latest/api-v3/extensions/filters/network/http_connection_manager/v3/http_connection_manager.proto
[outlier]: https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/outlier
[ch-12-06]: ../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md
[ch-12-15]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md
[cb-arch]: https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/circuit_breaking
[cb-proto]: https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/cluster/v3/circuit_breaker.proto
[channel-args]: https://grpc.github.io/grpc/core/group__grpc__arg__keys.html
[grpc-a9]: https://github.com/grpc/proposal/blob/master/A9-server-side-conn-mgt.md
[eg-proxy-resource]: https://github.com/envoyproxy/gateway/blob/v1.10.1/internal/infrastructure/kubernetes/proxy/resource.go
[eg-proxy-provider]: https://github.com/envoyproxy/gateway/blob/v1.10.1/internal/infrastructure/kubernetes/proxy/resource_provider.go
[np-selectors]: 06-network-policies.md#selectors-pod-namespace-ipblock
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[eg-grpc-routing]: https://gateway.envoyproxy.io/docs/tasks/traffic/grpc-routing/
[eg-grpc-example]: https://github.com/envoyproxy/gateway/blob/v1.10.1/examples/kubernetes/grpc-routing.yaml
[grpc-lb-policy]: https://github.com/grpc/grpc/blob/master/doc/load-balancing.md
[headless]: https://kubernetes.io/docs/concepts/services-networking/service/#headless-services
[grpc-service-config]: https://github.com/grpc/grpc/blob/master/doc/service_config.md
[gw-api-1-2]: https://kubernetes.io/blog/2024/11/21/gateway-api-v1-2/
[grpcroute-ref]: https://gateway-api.sigs.k8s.io/reference/api-types/grpcroute/
[eg-envoyproxy]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/envoyproxy_types.go
[nginx-proxy]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html
[lab-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48952544232
[gep-1731]: https://gateway-api.sigs.k8s.io/geps/gep-1731/
[gwapi-1-7]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0
[eg-route]: https://github.com/envoyproxy/gateway/blob/v1.10.1/internal/xds/translator/route.go
[gep-3388]: https://gateway-api.sigs.k8s.io/geps/gep-3388/
[eg-retry]: https://gateway.envoyproxy.io/docs/tasks/traffic/retry/
[eg-backend-tls]: https://gateway.envoyproxy.io/docs/tasks/security/backend-tls/
[eg-api]: https://gateway.envoyproxy.io/docs/api/extension_types/
[i2g-repo]: https://github.com/kubernetes-sigs/ingress2gateway
[ghz]: https://ghz.sh
[eg-docs]: https://gateway.envoyproxy.io/docs/
[grpc-docs]: https://grpc.io/docs/
[i2g-checksums]: https://github.com/kubernetes-sigs/ingress2gateway/releases/download/v1.2.0/checksums.txt
[i2g-release]: https://github.com/kubernetes-sigs/ingress2gateway/releases/tag/v1.2.0
[eg-release-api]: https://api.github.com/repos/envoyproxy/gateway/releases/tags/v1.10.1
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[pypi-grpcio]: https://pypi.org/pypi/grpcio/1.86.0/json
[envoy-router]: https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/router_filter
[grpc-deadlines]: https://grpc.io/docs/guides/deadlines/
[grpc-retry]: https://grpc.io/docs/guides/retry/
[grpc-http2]: https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-HTTP2.md
[sre-overload]: https://sre.google/sre-book/handling-overload/
[aws-builders]: https://builder.aws.com/content/3EumjoZascWd1oZiEgL8ORlv3qE/timeouts-retries-and-backoff-with-jitter
[aws-backoff]: https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/
[eg-retry-types]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/retry_types.go
[lab-run-retries]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50839183924
