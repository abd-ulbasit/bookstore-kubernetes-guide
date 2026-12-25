# 03: DNS and service discovery

> How a name like `postgres.bookstore.svc.cluster.local` becomes an IP:
> CoreDNS and its Corefile, the A/AAAA/SRV records for Services and headless
> Pods, the `pod-ip.ns.pod` form, DNSPolicy, and the `ndots:5` +
> search-domain latency pitfall (and the FQDN / `dnsConfig` fixes), applied by
> wiring the Bookstore tiers to each other by DNS name.

**Estimated time:** ~25 min read · ~30 min hands-on, plus the operations lab in [Operating CoreDNS, run](#operating-coredns-run)

**Prerequisites:** [Part 02 ch.02](02-services.md): Services that DNS names point at

**You'll know after this:**

- trace how `service.ns.svc.cluster.local` resolves through CoreDNS
- read a Corefile and the records served for Services and headless Pods
- set `dnsPolicy` (`ClusterFirst`, `ClusterFirstWithHostNet`, `None`)
  appropriately
- diagnose and fix the `ndots:5` + search-domain DNS-latency pitfall
- configure `dnsConfig` for FQDN lookups and custom resolvers
- say what a lookup reveals to any Pod, and why a resolved name grants no
  connection
- run and read stub zones, the loop plugin, CPA and NodeLocal DNSCache

<!-- tags: networking, dns, coredns, service-discovery, dnspolicy, autoscaling, nodelocal, corefile -->

## Why this exists

[ch.02](02-services.md) gave the Bookstore stable virtual IPs. But nothing
should hardcode a `ClusterIP` either; it's assigned at Service creation and
differs per cluster/namespace. What `catalog` actually needs in its config is
**`postgres.bookstore.svc.cluster.local`**, resolved at runtime to whatever the
current ClusterIP is. That resolution, turning **names into IPs inside the
cluster**, is **cluster DNS**, and it is the final piece that makes service
discovery *usable* (not just *possible*).

It is also where a notorious, silent performance problem lives: the
`ndots:5`-plus-search-domain behavior that turns one DNS lookup into **several
failed lookups** before the right one: three for the in-cluster search domains,
and one more for each search domain the host adds. It stays invisible until
it's your p99. This
chapter completes the [Service Discovery](#further-reading) pattern: ch.02 was
the *mechanism* (VIP+endpoints), this is the *naming* over it.

## Mental model

Cluster DNS is **an in-cluster phone book that updates itself**.

- Every Service automatically gets a **name → ClusterIP** entry the moment it
  exists. No registration code; the DNS server *watches the API* and keeps the
  records current as Services come and go.
- The phone book is **CoreDNS**: itself just Pods + a Service
  (`kube-dns` in `kube-system`). The kubelet injects its address into **every**
  Pod's `/etc/resolv.conf`, so every container resolves cluster names with zero
  app config.
- Names are **hierarchical**: short within a namespace (`postgres`), fully
  qualified across (`postgres.bookstore.svc.cluster.local`). A **search list**
  in `resolv.conf` auto-expands short names: convenient, but the source of the
  `ndots` latency trap below.

So "service discovery" in Kubernetes is mostly: **name your Service, then use
its DNS name**. The system does the registration and keeps it live; your only
real decision is *short vs. fully-qualified name* (and that decision has a
performance edge).

The phone book answers anyone who asks. CoreDNS has no per-caller policy, so a
Pod in any namespace that asks for `postgres.bookstore.svc.cluster.local` gets
the ClusterIP. A lookup tells a caller where a name points. Whether a Pod may
connect is a separate decision, made by NetworkPolicy
([ch.06](06-network-policies.md)).

## Threats and controls

Cluster DNS is shared, and it answers every Pod without a permission check.
Each row is a threat specific to name lookup, with the control this chapter
teaches and the chapter that decides the rest.

| Threat | Control in this chapter | Deeper |
|---|---|---|
| Any Pod resolves any Service name in any namespace, and an SRV query lists its named ports. | Treat a Service name as visible to the whole cluster: no secrets or internal detail in names. A lookup is not access. | [ch.06](06-network-policies.md) decides who may connect |
| NXDOMAIN and an answer differ, so a caller can test names one at a time and map the cluster. | Step 4 shows the oracle. Egress rules (ch.06) can deny port 53 for a Pod, which stops the lookup itself, on a CNI that enforces them. | [ch.06](06-network-policies.md) |
| A Pod sets `dnsPolicy: None` and its own `dnsConfig.nameservers`, so its lookups go to a resolver the manifest chooses. | Reader Pods keep `ClusterFirst`. The `dnsConfig` here sets only `ndots`. The one exception is the deliberate loop Pod of step 6d, which uses `dnsPolicy: None` in a namespace of its own. The admission rule is not taught here. | [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| Write access to the `coredns` ConfigMap in `kube-system` changes DNS for every Pod. | The operations section edits it on a kind cluster you own and puts it back. On a real cluster, restrict who can write it. | [05.01](../05-security/01-authn-authz-rbac.md) |
| One CoreDNS Deployment answers for every Pod. A crash or a flood of queries stops name lookups cluster-wide. | HA and headroom in the production notes. Egress rules must still allow it. | [ch.06](06-network-policies.md) |

## Diagrams

### Pod → CoreDNS resolution path, with search-domain expansion (Mermaid)

```mermaid
sequenceDiagram
    autonumber
    participant APP as catalog Pod -- libc resolver
    participant RC as /etc/resolv.conf<br/>ndots 5 plus search list
    participant CD as CoreDNS Pods -- kube-dns Service
    participant API as kube-apiserver -- watches Services/EndpointSlices

    Note over CD,API: CoreDNS watches Services and EndpointSlices here
    Note over APP,RC: app dials postgres -- 0 dots, below ndots 5
    APP->>RC: getaddrinfo postgres
    RC->>CD: query postgres.bookstore.svc.cluster.local -- search 1
    CD->>CD: kubernetes plugin -- known Service? YES
    CD-->>APP: A 10.96.0.42 -- catalog gets it on the FIRST try OK

    Note over APP,RC: app dials catalog.bookstore -- 1 dot, still below ndots 5
    APP->>RC: getaddrinfo catalog.bookstore
    RC->>CD: catalog.bookstore.bookstore.svc.cluster.local -- search 1, NXDOMAIN fail
    RC->>CD: catalog.bookstore.svc.cluster.local -- search 2, A record OK

    Note over APP,RC: PITFALL -- external api.stripe.com -- 2 dots, below ndots 5
    APP->>RC: getaddrinfo api.stripe.com
    RC->>CD: api.stripe.com.bookstore.svc.cluster.local -- NXDOMAIN fail
    RC->>CD: api.stripe.com.svc.cluster.local -- NXDOMAIN fail
    RC->>CD: api.stripe.com.cluster.local -- NXDOMAIN fail
    RC->>CD: api.stripe.com -- absolute, FINALLY, forwarded upstream OK
    Note over APP,CD: 3 wasted round-trips. Fix -- trailing dot<br/>api.stripe.com. or tune dnsConfig, see below
```

### Record naming scheme (ASCII)

```
 FORM                                                    RESOLVES TO
 ───────────────────────────────────────────────────────────────────────────
 <SVC>.<NS>.svc.cluster.local            A/AAAA          Service ClusterIP
   catalog.bookstore.svc.cluster.local           → 10.96.x.x (load-balanced)

 <SVC>.<NS>.svc.cluster.local            SRV             port+target per named port
   _http._tcp.catalog.bookstore.svc.cluster.local

 headless <SVC>.<NS>.svc.cluster.local   A (multi)       ALL Ready Pod IPs (no VIP)
   postgres.bookstore.svc.cluster.local          → 10.244.* , 10.244.* , ...

 <POD>.<SVC>.<NS>.svc.cluster.local      A   (StatefulSet stable per-Pod name)
   postgres-0.postgres.bookstore.svc.cluster.local → that ordinal's Pod IP

 <POD-IPV4-DASHES>.<NS>.pod.cluster.local A  (any Pod, by IP, rarely used)
   10-244-2-9.bookstore.pod.cluster.local        → 10.244.2.9

 SHORT names (resolv.conf `search` auto-appends, SAME namespace):
   postgres            → postgres.bookstore.svc.cluster.local
   catalog.bookstore   → catalog.bookstore.svc.cluster.local   (cross-ns: add the ns)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the `bookstore` namespace, the catalog/storefront/orders Deployments, the
redis/rabbitmq scaffolding, the Services from
[ch.02](02-services.md) (`40-services.yaml`), and the postgres StatefulSet
([Part 01 ch.05](../01-core-workloads/05-statefulsets.md),
`20-postgres-statefulset.yaml`). The one manifest this chapter adds is a probe
Pod that asks the questions from inside the cluster. DNS records are created
*automatically* for the Services you already applied; this chapter shows the
names the Bookstore will be configured with (the actual `DB_DSN`/`REDIS_ADDR`
wiring lands as Secret-backed env in
[Part 03 ch.02](../03-config-and-storage/02-secrets.md)).

**Start here directly.** From the repository root, `make lab-start CH=02.03`
brings a local kind cluster to step 0
([how it works](../examples/labs/README.md)).

The output blocks were captured on the lab cluster in a namespace named
`p02-bookstore`, a copy of `bookstore` with only the name changed, so the output
carries that name. The lab transcript is
`full-guide/examples/security-lab/evidence/02-03.txt`. The search line of the
probe's `resolv.conf` also lists the lab host's own search domains; those are
redacted there. On your cluster the line ends with whatever your host adds.

The steps in [Operating CoreDNS, run](#operating-coredns-run) were recorded
later, by
[labs/02-03-coredns.sh](../examples/security-lab/labs/02-03-coredns.sh), as a
second recording in the same transcript. They ran on a GitHub-hosted runner
and not on the lab host, because the lab host was full when each start was
tried. They use their own namespaces, `p02-03-probe`, `p02-03-corp` and
`p02-03-loop`, so the `p02-bookstore` names above do not apply to them. The
header of that recording says which version, host and workflow run produced
it.

### 0. Start the probe Pod

The probe runs the netshoot toolbox, which has `nslookup`, `dig` and `getent`,
and sleeps so that you can `exec` into it. netshoot declares root in its image
config, so the Pod runs as UID 65532. The DNS tools need no root. The other
fields are the baseline from [01.01](../01-core-workloads/01-pods.md#baseline).
The image is pinned by digest, with its tag in a comment. The probe has its own
ServiceAccount, so it does not run as `default`, and it mounts no token.

Save this as `dns-probe.yaml`. It names no namespace, because step 2 applies it
to a second one:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dns-probe
  labels:
    app.kubernetes.io/part-of: bookstore
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: dns-probe
  labels:
    app.kubernetes.io/name: dns-probe
    app.kubernetes.io/part-of: bookstore
spec:
  serviceAccountName: dns-probe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      # nicolaka/netshoot:v0.16
      image: nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70
      command: ["sleep", "infinity"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          memory: 128Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -n bookstore -f dns-probe.yaml
kubectl -n bookstore wait --for=condition=Ready pod/dns-probe --timeout=300s
```

<!-- gate: output -->
```text
pod/dns-probe created
# ...
pod/dns-probe condition met
```

### 1. Every Service already has a record

The catalog Service implies catalog's DB target is the **headless postgres**
name and storefront's API target is the **catalog** name, with no code and no
registration. Ask the probe for them. `catalog` and `orders` are distroless and
have no `nslookup`, so do not exec into them. Each name ends with a dot, so the
resolver asks for exactly that name:

```sh
kubectl -n bookstore exec dns-probe -- nslookup catalog.bookstore.svc.cluster.local.
kubectl -n bookstore exec dns-probe -- nslookup postgres.bookstore.svc.cluster.local.
kubectl -n bookstore exec dns-probe -- nslookup postgres-0.postgres.bookstore.svc.cluster.local.
kubectl -n bookstore exec dns-probe -- nslookup -type=SRV _http._tcp.catalog.bookstore.svc.cluster.local.
```

<!-- gate: output -->
```text
Name:	catalog.p02-bookstore.svc.cluster.local
Address: 10.96.185.51
# ...
Name:	postgres.p02-bookstore.svc.cluster.local
Address: 10.244.0.167
# ...
Name:	postgres-0.postgres.p02-bookstore.svc.cluster.local
Address: 10.244.0.167
# ...
_http._tcp.catalog.p02-bookstore.svc.cluster.local	service = 0 100 80 catalog.p02-bookstore.svc.cluster.local.
```

`catalog` returns one ClusterIP, and kube-proxy spreads connections over the
Ready Pods behind it. The headless `postgres` returns the Ready Pod IPs
directly, with no virtual IP. `postgres-0.postgres` returns that ordinal's Pod
alone. The SRV answer names port 80 and its target, so a caller learns the
port from DNS.

Without the dot, a name with fewer than five dots goes through the search list
first (step 3). That list ends with the search domains of your host. This lab
also ran on a CI machine whose DNS proxy sends an empty reply for a cluster name
under the host's domain. The lookup stopped at that reply:
`nslookup catalog.bookstore.svc.cluster.local` reported `No answer`, and `curl`
in an Alpine image could not resolve the name. With the dot, `nslookup` found it
there too.

### 2. Short names, the search list and a second namespace

A short name works because the search list in `resolv.conf` completes it with
the caller's own namespace. Read the search list, then ask for the same short
name from a second namespace, `dns-other`. Save this as `dns-other.yaml`. It
carries the same `restricted` labels as `00-namespace.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: dns-other
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

Apply it, then apply the file from step 0 again with `-n dns-other` in place of
`-n bookstore`. The probe and its ServiceAccount are created in that namespace.

```sh
kubectl apply -f dns-other.yaml
kubectl apply -n dns-other -f dns-probe.yaml
kubectl -n dns-other wait --for=condition=Ready pod/dns-probe --timeout=300s
kubectl -n bookstore exec dns-probe -- cat /etc/resolv.conf
kubectl -n bookstore exec dns-probe -- nslookup catalog
kubectl -n dns-other exec dns-probe -- nslookup catalog
kubectl -n dns-other exec dns-probe -- nslookup catalog.bookstore
```

<!-- gate: output -->
```text
search p02-bookstore.svc.cluster.local svc.cluster.local cluster.local <host search domains redacted>
nameserver 10.96.0.10
options ndots:5
# ...
Name:	catalog.p02-bookstore.svc.cluster.local
Address: 10.96.185.51
# ...
;; Got SERVFAIL reply from 10.96.0.10
# ...
** server can't find catalog: SERVFAIL
# ...
command terminated with exit code 1
# ...
Name:	catalog.p02-bookstore.svc.cluster.local
Address: 10.96.185.51
```

Inside `bookstore`, `catalog` expands to
`catalog.bookstore.svc.cluster.local`. From the other namespace the same short
name finds no Service. The search list there does not reach `bookstore`, so
CoreDNS does not own the name, and its `forward` plugin sends it to the node's
resolver. On the lab host that resolver answered SERVFAIL, and `kubectl exec`
exited 1. Your host may answer NXDOMAIN or nothing instead. This failure is
deliberate: it shows that a short name is scoped to its caller's namespace.
The namespace-qualified form works from anywhere.

### 3. See (and avoid) the ndots pitfall

```sh
kubectl -n bookstore exec dns-probe -- dig +search +showsearch api.github.com
kubectl -n bookstore exec dns-probe -- dig +noall +answer +stats api.github.com.
```

<!-- gate: output -->
```text
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 64694
# ...
;api.github.com.p02-bookstore.svc.cluster.local.	IN A
# ...
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 13206
# ...
;api.github.com.svc.cluster.local. IN	A
# ...
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 51825
# ...
;api.github.com.cluster.local.	IN	A
# ...
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 31443
# ...
;api.github.com.<redacted-domain>. IN	A
# ...
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 31542
# ...
;api.github.com.<redacted-domain>.		IN	A
# ...
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 14219
# ...
;api.github.com.			IN	A
```

`api.github.com` has two dots, below the `ndots:5` threshold, so the resolver
tries each search domain before it tries the name as written. `+showsearch`
prints every attempt: three cluster search domains, then one domain the lab host
adds, and only then the name as written. A host with no extra search domain
leaves three failed lookups. The trailing dot marks the name absolute, so the
resolver skips the search list. The second command asks for the absolute name
and gets its answer directly.

### 4. What a lookup reveals to another namespace

DNS answers a Pod in any namespace, and it does not check whether that Pod
should know. Run these from the other namespace. The last name is made up on
purpose, and its NXDOMAIN is part of the result.

```sh
kubectl -n dns-other exec dns-probe -- nslookup catalog.bookstore.svc.cluster.local.
kubectl -n dns-other exec dns-probe -- nslookup -type=SRV _http._tcp.catalog.bookstore.svc.cluster.local.
kubectl -n dns-other exec dns-probe -- nslookup billing-admin.bookstore.svc.cluster.local.
```

<!-- gate: output -->
```text
Name:	catalog.p02-bookstore.svc.cluster.local
Address: 10.96.185.51
# ...
_http._tcp.catalog.p02-bookstore.svc.cluster.local	service = 0 100 80 catalog.p02-bookstore.svc.cluster.local.
# ...
** server can't find billing-admin.p02-bookstore.svc.cluster.local: NXDOMAIN
# ...
command terminated with exit code 1
```

The other namespace received the ClusterIP and the port, and nothing refused
it. The `billing-admin` lookup came back NXDOMAIN, so a caller that tries a list
of guessed names learns which Services exist from the answers alone. A Pod that
can reach CoreDNS can always ask. Egress rules in
[ch.06](06-network-policies.md) can stop that Pod from reaching port 53 at all,
on a CNI that enforces them.

**Check your work.** From the repository root, `make lab-check CH=02.03` tells
you which points of this lab are done and which are not yet. Run it before
step 5, which removes the probes.

### 5. Clean up

```sh
kubectl -n bookstore delete pod dns-probe
kubectl delete namespace dns-other
```

The Bookstore namespace and its Services stay, because later chapters use them.


## Operating CoreDNS, run

**Run it with its script.** The blocks below show what
[labs/02-03-coredns.sh](../examples/security-lab/labs/02-03-coredns.sh) runs,
so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/02-03-coredns.sh`.
It needs a `kind-` context on a cluster you own.

This is a tier A lab: a kind cluster of one node, Kubernetes v1.37.0, with
kube-proxy in iptables mode and CoreDNS v1.14.6. Run it only against a
cluster you own. The script is
[labs/02-03-coredns.sh](../examples/security-lab/labs/02-03-coredns.sh), and
the recorded output is in
[evidence/02-03.txt](../examples/security-lab/evidence/02-03.txt). The steps
are 6a to 6i, the letters the transcript uses. The script writes each
manifest below to a scratch directory, which the commands call `$work`, and
it sets `$CORP_IP`, `$NODE` and the other shell variables the commands use.
To follow one step by hand, take the variables it uses from
the script, save its manifest to a file and apply it into the namespace the
step names.

Every Pod here carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline), and this section does not
explain it again. The probe is the Pod from [step 0](#0-start-the-probe-pod),
applied to a namespace of its own.

The lab changes `kube-system`, and step 6i checks that each change is undone.
It edits the `coredns` ConfigMap and the replica count. It adds the
`kube-dns-autoscaler` ConfigMap and Deployment with their RBAC, and the
`node-local-dns` DaemonSet with its Services and ConfigMap. NodeLocal also
adds a `nodelocaldns` interface on the node. The lab creates three
namespaces, `p02-03-probe`, `p02-03-corp` and `p02-03-loop`, each labelled
`restricted`.

One finding from writing the lab bears on the restricted profile. The CoreDNS
binary carries a file capability. A container that drops every capability
cannot start it, and the runtime fails with
`exec /coredns: operation not permitted`. The Deployment that kubeadm
installs adds `NET_BIND_SERVICE` back for this reason. The CoreDNS Pods in
this section drop `ALL` and add that one capability, which is the only one
the restricted profile lets a container add (see
[Pod Security Standards][pss]). The error came from a container run while the
lab was written, not from a recorded step, so no output block below shows it.

The Kubernetes page [Customizing DNS Service][dns-custom] covers the stub
zone and the other Corefile edits in this section. The link is not repeated
for each step.

### 6a. The cluster and the probe

Before anything changes, the lab reads the CoreDNS Deployment and the
kube-proxy mode:

```bash
kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas} replicas, image {.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep -E '^mode:'
```

<!-- gate: output -->
```text
2 replicas, image registry.k8s.io/coredns/coredns:v1.14.6
mode: iptables
```

The cluster runs two CoreDNS replicas on v1.14.6, and kube-proxy uses
iptables. The mode matters in step 6f. Next the lab makes one namespace per
part, labels each with the three `restricted` Pod Security labels, and gives
each a `lab` ServiceAccount that does not mount a token:

```bash
for ns in p02-03-probe p02-03-corp p02-03-loop; do
  kubectl create namespace $ns
  kubectl label namespace $ns pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
  kubectl -n $ns create serviceaccount lab
  kubectl -n $ns patch serviceaccount lab -p '{"automountServiceAccountToken":false}'
done
```

<!-- gate: output -->
```text
namespace/p02-03-probe created
namespace/p02-03-probe labeled
serviceaccount/lab created
serviceaccount/lab patched
namespace/p02-03-corp created
namespace/p02-03-corp labeled
serviceaccount/lab created
serviceaccount/lab patched
namespace/p02-03-loop created
namespace/p02-03-loop labeled
serviceaccount/lab created
serviceaccount/lab patched
```

The probe is the manifest of step 0 with the ServiceAccount `lab`. It starts
in its namespace and the lab waits for Ready:

```bash
kubectl apply -n p02-03-probe -f "$work/probe.yaml"
kubectl -n p02-03-probe wait --for=condition=Ready pod/dns-probe --timeout=300s
```

<!-- gate: output -->
```text
pod/dns-probe created
pod/dns-probe condition met
```

### 6b. A stub zone: corp.internal on a second server

A stub zone is a server block in the cluster Corefile that sends one zone
to a different DNS server. Everything else keeps its usual path. This is how
a cluster answers for a corporate domain such as `corp.internal`, which lives
on a server the cluster does not run. The second server here is the
`corp-dns` Pod behind a Service of the same name. It runs CoreDNS with the
`file` plugin and a zone file for `corp.internal`.

The `forward` plugin takes an IP address. It does not take a name. The
Kubernetes page cited above says CoreDNS does not support FQDNs for stub
domains or nameservers, so the lab reads the Service's ClusterIP and uses
that.

The `corp-dns` ConfigMap holds a Corefile and a zone file with a TTL of 30
seconds. The Pod and Service complete the server. The server listens on port
5353, so the Service maps port 53 to it. The Pod still adds
`NET_BIND_SERVICE`, because the binary needs it to start, as the start of
this section says.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: corp-dns
data:
  Corefile: |
    corp.internal:5353 {
        errors
        ready
        file /etc/coredns/db.corp.internal
    }
  db.corp.internal: |
    $ORIGIN corp.internal.
    $TTL 30
    @      IN SOA ns.corp.internal. hostmaster.corp.internal. 1 7200 3600 1209600 30
           IN NS  ns.corp.internal.
    ns     IN A   10.255.0.53
    ledger IN A   10.20.30.40
    vault  IN A   10.20.30.41
---
apiVersion: v1
kind: Pod
metadata:
  name: corp-dns
  labels:
    app.kubernetes.io/name: corp-dns
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: coredns
      # registry.k8s.io/coredns/coredns:v1.14.6
      image: registry.k8s.io/coredns/coredns@sha256:900f9c109f7a33545d3c811516e8376df9019147b750f5ce3e254468769176ea
      args: ["-conf", "/etc/coredns/Corefile"]
      ports:
        - {name: dns, containerPort: 5353, protocol: UDP}
        - {name: dns-tcp, containerPort: 5353, protocol: TCP}
      readinessProbe:
        httpGet: {path: /ready, port: 8181}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
          add: ["NET_BIND_SERVICE"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: zone, mountPath: /etc/coredns, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: zone
      configMap:
        name: corp-dns
    - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: corp-dns
spec:
  selector:
    app.kubernetes.io/name: corp-dns
  ports:
    - {name: dns, port: 53, protocol: UDP, targetPort: 5353}
    - {name: dns-tcp, port: 53, protocol: TCP, targetPort: 5353}
```

Apply the manifest, wait for the Pod, and read the Service IP:

```bash
kubectl apply -n p02-03-corp -f "$work/corp.yaml"
kubectl -n p02-03-corp wait --for=condition=Ready pod/corp-dns --timeout=180s
kubectl -n p02-03-corp get svc corp-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
```

<!-- gate: output -->
```text
configmap/corp-dns created
pod/corp-dns created
service/corp-dns created
pod/corp-dns condition met
10.96.39.198
```

Before the cluster's CoreDNS knows the zone, the query goes upstream and
comes back with no answer. This runner's upstream answered NOERROR with no
records. Another host may answer NXDOMAIN or SERVFAIL, as in step 2:

```bash
kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments ledger.corp.internal. | grep -E 'status:|ANSWER:'
```

<!-- gate: output -->
```text
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 37547
;; flags: qr rd; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 1
```

The lab appends the stub block to the cluster Corefile with a merge patch.
The new Corefile is in a file, and `jq --rawfile` turns it into the patch:

```bash
kubectl -n kube-system patch cm coredns --type merge -p "$(jq -n --rawfile c "$work/Corefile.stub" '{data:{Corefile:$c}}')"
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | tail -5
```

<!-- gate: output -->
```text
configmap/coredns patched
corp.internal:53 {
    errors
    cache 30
    forward . 10.96.39.198
}
```

The `reload` plugin in the default Corefile picks the change up on its own.
The Kubernetes page says to allow two minutes. Each CoreDNS Pod reloads its
own copy, so the script polls every Pod until it answers. Then it asks for
two names in the zone, for a name that is not in the zone file, and for a
cluster name, to check that the old path still works:

```bash
kubectl -n p02-03-probe exec dns-probe -- dig +noall +answer ledger.corp.internal. vault.corp.internal.
kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments nosuch.corp.internal. | grep -E 'status:|flags:'
kubectl -n p02-03-probe exec dns-probe -- dig +short kubernetes.default.svc.cluster.local.
```

<!-- gate: output -->
```text
ledger.corp.internal.   19  IN  A   10.20.30.40
vault.corp.internal.    30  IN  A   10.20.30.41
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 64192
;; flags: qr aa rd; QUERY: 1, ANSWER: 0, AUTHORITY: 1, ADDITIONAL: 1
; EDNS: version: 0, flags:; udp: 1232
10.96.0.1
```

The `aa` flag on the NXDOMAIN means the answer came from a server that is
authoritative for `corp.internal`. That is `corp-dns`, not the cluster
CoreDNS, which only forwarded the query. The cluster name still resolves.

### 6c. The cache plugin and its counters

The stub block has its own `cache 30`, which keeps answers for their TTL and
keeps denials too. The cluster's own block turns caching off for
`cluster.local`, so these counters are for the stub zone only. The metrics
on port 9153 count hits and requests per zone. This read sums the counters
for `corp.internal` across every CoreDNS Pod:

```bash
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  kubectl -n p02-03-probe exec dns-probe -- curl -s "http://$ip:9153/metrics"
done | awk '/^coredns_cache_(hits|requests)_total/ && /corp.internal/ {k=$1; gsub(/,view=""/,"",k); n[k]+=$2} END {for (k in n) print k, n[k]}' | sort
```

<!-- gate: output -->
```text
coredns_cache_hits_total{server="dns://:53",type="success",zones="corp.internal."} 6
coredns_cache_requests_total{server="dns://:53",zones="corp.internal."} 10
```

The lab then sends 20 lookups for an existing name and 10 for a missing one,
and reads the counters again:

```bash
for i in $(seq 20); do kubectl -n p02-03-probe exec dns-probe -- dig +short ledger.corp.internal.; done | sort | uniq -c
for i in $(seq 10); do kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments nosuch.corp.internal. | grep -c NXDOMAIN; done | sort | uniq -c
```

<!-- gate: output -->
```text
     20 10.20.30.40
     10 1
```

<!-- gate: output -->
```text
coredns_cache_hits_total{server="dns://:53",type="denial",zones="corp.internal."} 9
coredns_cache_hits_total{server="dns://:53",type="success",zones="corp.internal."} 26
coredns_cache_requests_total{server="dns://:53",zones="corp.internal."} 40
```

The success hits went from 6 to 26, so all 20 lookups of the existing name
came from a cache. Nine of the 10 lookups of the missing name were denial
hits, which leaves one miss. That a missing name is cached at all is the
negative caching of the [Corefile section](#coredns-and-the-corefile), here
inside the stub zone. The filter keeps only `corp.internal`, so the numbers
leave out the rest of the cluster.

The metric `coredns_cache_misses_total` is deprecated upstream, so derive
misses from the other two counters: requests minus hits. Here that is 40
minus 35 (26 success and 9 denial), which is 5. Before the 20 and 10
lookups, the same arithmetic gives 10 minus 6, or 4.

To see a hit on one Pod, ask the same Pod twice and watch the TTL:

```bash
IP=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
kubectl -n p02-03-probe exec dns-probe -- dig @$IP +noall +answer ledger.corp.internal.
sleep 5
kubectl -n p02-03-probe exec dns-probe -- dig @$IP +noall +answer ledger.corp.internal.
```

<!-- gate: output -->
```text
ledger.corp.internal.   15  IN  A   10.20.30.40
ledger.corp.internal.   10  IN  A   10.20.30.40
```

The second answer has a TTL five seconds lower, which is the five seconds
the lab slept. The Pod answers from memory and counts the TTL down.

### 6d. A forward loop (deliberate), caught by the loop plugin

This failure is on purpose, and it runs in a namespace of its own, so it does
not touch the stub zone. The Pod's Corefile forwards the root zone to
`/etc/resolv.conf`. The Pod sets `dnsPolicy: None` with the single
nameserver `127.0.0.1`, so that file names the Pod's own loopback address
and a forwarded query comes back to CoreDNS. The Pod stands in for a node
whose resolv.conf names `127.0.0.53`, the stub that systemd-resolved
listens on. That address is also loopback inside a Pod.

The `loop` plugin is built for this. It sends a random HINFO query to itself.
If it sees that probe more than twice, it halts the process. It runs once at
start-up and probes the first zone of the server block only. It retries the
probe for up to 30 seconds so that CoreDNS has time to start, and once a probe
has been sent it disables itself. It finds only loops that exist at start-up,
and only for HINFO queries. The default kubeadm Corefile lists `loop`, as the
[Corefile](#coredns-and-the-corefile) below shows, so a cluster built that way
already runs the check.

The Pod's ConfigMap and Pod:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: loopy
data:
  Corefile: |
    .:53 {
        errors
        forward . /etc/resolv.conf
        loop
    }
---
apiVersion: v1
kind: Pod
metadata:
  name: loopy
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  # The Pod's resolv.conf names only 127.0.0.1, as a node's does when
  # systemd-resolved is its cache. The Corefile forwards to that file.
  dnsPolicy: None
  dnsConfig:
    nameservers: ["127.0.0.1"]
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: coredns
      # registry.k8s.io/coredns/coredns:v1.14.6
      image: registry.k8s.io/coredns/coredns@sha256:900f9c109f7a33545d3c811516e8376df9019147b750f5ce3e254468769176ea
      args: ["-conf", "/etc/coredns/Corefile"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
          add: ["NET_BIND_SERVICE"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: conf, mountPath: /etc/coredns, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: conf
      configMap:
        name: loopy
    - {name: tmp, emptyDir: {}}
```

Apply it and read its state once it has restarted twice:

```bash
kubectl apply -n p02-03-loop -f "$work/loopy.yaml"
kubectl -n p02-03-loop get pod loopy
kubectl -n p02-03-loop logs loopy --tail=4
kubectl -n p02-03-loop get pod loopy -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} exit {.status.containerStatuses[0].lastState.terminated.exitCode}{"\n"}'
```

<!-- gate: output -->
```text
NAME    READY   STATUS   RESTARTS      AGE
loopy   0/1     Error    2 (17s ago)   21s
.:53
CoreDNS-1.14.6
linux/amd64, go1.26.5, 424d125
[FATAL] plugin/loop: Loop (127.0.0.1:58305 -> :53) detected for zone ".", see https://coredns.io/plugins/loop#troubleshooting. Query: "HINFO 3180376898078273541.3483316724418979556."
Error exit 1
```

The Pod is in `Error` with two restarts and exit code 1. The log line names
the plugin, the zone and the probe query. The port and the query number
differ on each run. The fix is to forward to a server that is not this one.
The lab replaces the forward target with the `corp-dns` Service IP:

```bash
kubectl -n p02-03-loop delete pod loopy --wait=true
sed "s#forward . /etc/resolv.conf#forward . $CORP_IP#" "$work/loopy.yaml" | kubectl apply -n p02-03-loop -f -
kubectl -n p02-03-loop wait --for=condition=Ready pod/loopy --timeout=120s
kubectl -n p02-03-loop get pod loopy
kubectl -n p02-03-probe exec dns-probe -- dig +short @$(kubectl -n p02-03-loop get pod loopy -o jsonpath='{.status.podIP}') ledger.corp.internal.
```

<!-- gate: output -->
```text
pod "loopy" deleted from p02-03-loop namespace
configmap/loopy configured
pod/loopy created
pod/loopy condition met
```

<!-- gate: output -->
```text
NAME    READY   STATUS    RESTARTS   AGE
loopy   1/1     Running   0          41s
10.20.30.40
```

The lab waits 40 seconds before this read, so that a failure after start-up
would show as a restart. The Pod is Ready with no restarts and answers the stub zone. On a
real node, a forward to `/etc/resolv.conf` is fine only when that file names
a real upstream. If it names `127.0.0.53`, point the kubelet's `resolvConf`
setting at the real file, or forward to an explicit upstream address.

### 6e. Cluster-proportional-autoscaler scaling CoreDNS

The cluster proportional autoscaler (CPA) sets a replica count from the size of
the cluster. Its linear mode uses this formula:

```text
replicas = max(ceil(cores / coresPerReplica), ceil(nodes / nodesPerReplica))
```

The result is clamped between `min` and `max`. With `preventSinglePointFailure`
set to true, it keeps at least two replicas when the cluster has more than one
node. The formula counts cores and nodes. It does not count queries, so CPA
does not react to a burst of lookups. The parameters live in a ConfigMap.
CPA re-reads it every poll period (10 seconds by default), so a change takes
effect without a restart. See the
Kubernetes page [Autoscale the DNS Service in a Cluster][fr-cpa] for the
formula and the `ladder` mode.

The CPA Pod and its RBAC run in `kube-system`, because CPA scales a target in
its own namespace. The RBAC is narrower than the Kubernetes page's version:
the Role names the `coredns` Deployment's scale subresource only, and grants
nothing on ReplicaSets or ReplicationControllers. The ServiceAccount mounts
its token, because this one calls the API. The image is
`cluster-proportional-autoscaler:1.8.4`, the version the Kubernetes page
uses. Newer releases exist and were not tried.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
automountServiceAccountToken: true # this one calls the API
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p02-03-kube-dns-autoscaler
rules:
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p02-03-kube-dns-autoscaler
subjects:
  - {kind: ServiceAccount, name: kube-dns-autoscaler, namespace: kube-system}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p02-03-kube-dns-autoscaler
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
rules:
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    resourceNames: ["coredns"]
    verbs: ["get", "update"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
subjects:
  - {kind: ServiceAccount, name: kube-dns-autoscaler, namespace: kube-system}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: kube-dns-autoscaler
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
spec:
  replicas: 1
  selector:
    matchLabels:
      k8s-app: kube-dns-autoscaler
  template:
    metadata:
      labels:
        k8s-app: kube-dns-autoscaler
    spec:
      serviceAccountName: kube-dns-autoscaler
      automountServiceAccountToken: true
      priorityClassName: system-cluster-critical
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: autoscaler
          # registry.k8s.io/cpa/cluster-proportional-autoscaler:1.8.4
          image: registry.k8s.io/cpa/cluster-proportional-autoscaler@sha256:fd636b33485c7826fb20ef0688a83ee0910317dbb6c0c6f3ad14661c1db25def
          command:
            - /cluster-proportional-autoscaler
            - --namespace=kube-system
            - --configmap=kube-dns-autoscaler
            - --target=deployment/coredns
            - --default-params={"linear":{"coresPerReplica":256,"nodesPerReplica":16,"preventSinglePointFailure":true,"includeUnschedulableNodes":true}}
            - --logtostderr=true
            - --v=2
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
      volumes:
        - {name: tmp, emptyDir: {}}
```

The lab first reads the nodes and the CoreDNS Deployment, then applies CPA and
waits for its rollout:

```bash
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} cpu={.status.capacity.cpu}{"\n"}{end}'
kubectl -n kube-system get deploy coredns
kubectl apply -f "$work/cpa.yaml"
kubectl -n kube-system rollout status deploy/kube-dns-autoscaler --timeout=180s
```

<!-- gate: output -->
```text
bookstore-control-plane cpu=4
NAME      READY   UP-TO-DATE   AVAILABLE   AGE
coredns   2/2     2            2           2m51s
# ...
deployment "kube-dns-autoscaler" successfully rolled out
```

With the documented default parameters, one node with four cores gives one
replica. The lab reads the parameters and the replica count:

```bash
kubectl -n kube-system get cm kube-dns-autoscaler -o jsonpath='{.data.linear}{"\n"}'
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas}{"\n"}'
```

<!-- gate: output -->
```text
{"coresPerReplica":256,"includeUnschedulableNodes":true,"nodesPerReplica":16,"preventSinglePointFailure":true}
coredns replicas: 1
```

So the defaults shrink the DNS of a one-node cluster from two replicas to
one. That follows from the formula, and it is a reason to set your own
parameters on a small cluster. The lab sets a minimum of two and a maximum of
three, with one core and one node per replica:

```bash
kubectl -n kube-system patch cm kube-dns-autoscaler --type merge -p '{"data":{"linear":"{\"coresPerReplica\":1,\"nodesPerReplica\":1,\"min\":2,\"max\":3,\"preventSinglePointFailure\":true}"}}'
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas} desired, {.status.readyReplicas} ready{"\n"}'
kubectl -n kube-system logs deploy/kube-dns-autoscaler --tail=4
```

<!-- gate: output -->
```text
configmap/kube-dns-autoscaler patched
```

<!-- gate: output -->
```text
coredns replicas: 3 desired, 3 ready
I1211 22:51:32.978929       1 linear_controller.go:61] Params from apiserver: 
{"coresPerReplica":1,"nodesPerReplica":1,"min":2,"max":3,"preventSinglePointFailure":true}
I1211 22:51:32.980071       1 k8sclient.go:272] Cluster status: SchedulableNodes[1], SchedulableCores[4]
I1211 22:51:32.980084       1 k8sclient.go:273] Replicas are not as expected : updating replicas from 1 to 3
```

The log lines show the formula at work. CPA read one schedulable node with
four cores. Four cores at one core per replica is four replicas, which is
above the maximum, so it applied three.

CPA and a HorizontalPodAutoscaler both write the replica count, so give a
target one of them, not both.

### 6f. NodeLocal DNSCache

NodeLocal DNSCache runs a DNS cache on every node. Pods reach it on a
link-local address, so their queries skip the DNAT rules and the connection
tracking that a Service IP needs. The connection from the cache to CoreDNS can
be upgraded to TCP. It is stable since Kubernetes v1.18. In iptables mode it
listens on both the link-local address and the kube-dns ClusterIP, so the
kubelet's `--cluster-dns` setting stays as it is. In IPVS mode it listens only
on the link-local address and the kubelet setting must change. The
[kube-proxy modes](02-services.md#kube-proxy-modes-iptables-vs-nftables-vs-ebpf)
in ch.02 give the dates for IPVS, which is deprecated. The upstream page
describes only the iptables and ipvs modes, and this lab ran in iptables mode.
NodeLocal in nftables mode is not documented there and was not run, so test it
before you move a cluster that uses it.

The privilege matters here. The lab ran on the cluster that
`examples/security-lab/kind/cluster-restricted-default.yaml` builds. The
manifest runs as root with
`hostNetwork: true`, the `NET_ADMIN` capability and a `hostPath` mount of
`/run/xtables.lock`. The restricted profile allows none of these, so the
DaemonSet cannot run in a restricted namespace. It stays in `kube-system`,
the namespace that cluster config exempts from the Pod Security defaults
(on a plain `make kind-up` cluster it is unlabelled, and so privileged by
default), because
the `kube-dns-upstream` Service must select the CoreDNS Pods there and a
Service selects only in its own namespace. While it stays there, it needs no
namespace label and no new exception. If you move it to a namespace of your
own, that namespace needs the `privileged` label and an entry in
`security/namespace-exceptions.yaml` (every field the file header lists:
namespace, level, reason, upstream, chapter and an expiry within 12 months).

The manifest is not shown as a block here, because it cannot meet the
restricted profile. The lab downloads the file at the Kubernetes v1.37.0 tag
and checks its SHA-256 before it applies anything from that file. The command
below prints the check. A separate silent test in the script stops the lab
with exit status 3 on a mismatch, because the pipeline's own status is `sed`'s.
On macOS, use `shasum -a 256 -c` where the command has `sha256sum -c`:

```bash
curl -fsSL -o "$work/nodelocaldns.yaml" "$NLD_URL" && echo "$NLD_SHA  $work/nodelocaldns.yaml" | sha256sum -c - 2>&1 | sed "s#$work/##"
```

<!-- gate: output -->
```text
nodelocaldns.yaml: OK
```

The pin is the hash the lab computed for that file on 2026-12-12,
`4e648f5d7e87dacdb72427ec60fa68461d7ef51debcf0e519146c42ff3afadb8`. The
lab fills in the link-local address, the cluster domain and the kube-dns
Service IP, swaps the image for one pinned by digest, and applies the result.
The `grep` shows the two lines that matter:

```bash
coredns=$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')
sed -e "s/__PILLAR__LOCAL__DNS__/169.254.20.10/g" -e "s/__PILLAR__DNS__DOMAIN__/cluster.local/g" \
    -e "s/__PILLAR__DNS__SERVER__/$coredns/g" \
    -e "s#registry.k8s.io/dns/k8s-dns-node-cache:1.26.8#$NODECACHE#" \
    "$work/nodelocaldns.yaml" > "$work/nodelocaldns.local.yaml"
grep -E 'image:|-localip' "$work/nodelocaldns.local.yaml"
kubectl apply -f "$work/nodelocaldns.local.yaml"
kubectl -n kube-system rollout status ds/node-local-dns --timeout=240s
```

<!-- gate: output -->
```text
        image: registry.k8s.io/dns/k8s-dns-node-cache@sha256:bc6e64e2c85956af2fcc0aa720086410d41b4f31f378c9a92646fecc85cd4739
        args: [ "-localip", "169.254.20.10,10.96.0.10", "-conf", "/etc/Corefile", "-upstreamsvc", "kube-dns-upstream" ]
serviceaccount/node-local-dns created
service/kube-dns-upstream created
configmap/node-local-dns created
daemonset.apps/node-local-dns created
service/node-local-dns created
Waiting for daemon set "node-local-dns" rollout to finish: 0 of 1 updated pods are available...
daemon set "node-local-dns" successfully rolled out
```

The image is pinned by digest, and `-localip` lists both the link-local
address and the kube-dns ClusterIP. The DaemonSet is ready, and the node has
a `nodelocaldns` interface with both addresses. The interface is a dummy
device that only holds the addresses the node cache binds, so `DOWN` is
normal:

```bash
kubectl -n kube-system get ds node-local-dns
docker exec "$NODE" ip -4 -br addr show dev nodelocaldns
```

<!-- gate: output -->
```text
NAME             DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR   AGE
node-local-dns   1         1         1       1            1           <none>          2s
nodelocaldns     DOWN           169.254.20.10/32 10.96.0.10/32 
```

The NOTRACK rules come from the cache's first sync, which can take up to a
minute after the Pod starts. The lab waits for them before it counts
anything. Each rule skips connection tracking for DNS to one of the two
addresses, over UDP and TCP:

```bash
docker exec "$NODE" iptables-save -t raw | grep NOTRACK | head -4
```

<!-- gate: output -->
```text
-A PREROUTING -d 10.96.0.10/32 -p udp -m udp --dport 53 -m comment --comment "NodeLocal DNS Cache: skip conntrack" -j NOTRACK
-A PREROUTING -d 10.96.0.10/32 -p tcp -m tcp --dport 53 -m comment --comment "NodeLocal DNS Cache: skip conntrack" -j NOTRACK
-A PREROUTING -d 169.254.20.10/32 -p udp -m udp --dport 53 -m comment --comment "NodeLocal DNS Cache: skip conntrack" -j NOTRACK
-A PREROUTING -d 169.254.20.10/32 -p tcp -m tcp --dport 53 -m comment --comment "NodeLocal DNS Cache: skip conntrack" -j NOTRACK
```

A query to the link-local address answers, and a query through the ClusterIP
is answered by the node's own cache Pod:

```bash
kubectl -n p02-03-probe exec dns-probe -- dig @169.254.20.10 +noall +answer kubernetes.default.svc.cluster.local.
kubectl -n p02-03-probe exec dns-probe -- dig +short +identify kubernetes.default.svc.cluster.local.
```

<!-- gate: output -->
```text
kubernetes.default.svc.cluster.local. 30 IN A   10.96.0.1
10.96.0.1 from server 10.96.0.10 in 0 ms.
```

The lab reads the cache counters on the node-local Pod, sends 20 lookups
through the Pod's ordinary resolver, and reads the counters again:

```bash
kubectl -n p02-03-probe exec dns-probe -- curl -s http://169.254.20.10:9253/metrics | grep -E '^coredns_cache_(hits|requests)_total.*cluster.local' | sed 's/,view=""//'
for i in $(seq 20); do kubectl -n p02-03-probe exec dns-probe -- dig +short kubernetes.default.svc.cluster.local.; done | sort | uniq -c
kubectl -n p02-03-probe exec dns-probe -- curl -s http://169.254.20.10:9253/metrics | grep -E '^coredns_cache_(hits|requests)_total.*cluster.local' | sed 's/,view=""//'
```

<!-- gate: output -->
```text
coredns_cache_hits_total{server="dns://10.96.0.10:53",type="success",zones="cluster.local."} 1
coredns_cache_requests_total{server="dns://10.96.0.10:53",zones="cluster.local."} 1
coredns_cache_requests_total{server="dns://169.254.20.10:53",zones="cluster.local."} 2
     20 10.96.0.1
coredns_cache_hits_total{server="dns://10.96.0.10:53",type="success",zones="cluster.local."} 21
coredns_cache_requests_total{server="dns://10.96.0.10:53",zones="cluster.local."} 21
coredns_cache_requests_total{server="dns://169.254.20.10:53",zones="cluster.local."} 2
```

The hit counter for the ClusterIP server moved from 1 to 21, and the
link-local server stayed at 2 requests. The 20 lookups went through the
Pod's ordinary resolver, which still points at the ClusterIP, and the
node-local Pod answered them. That is the iptables-mode behaviour the
Kubernetes page describes: the Pods listen on both addresses.

A stub zone is not inherited. The node-local Corefile is its own file in its
own ConfigMap, and the Kubernetes page says to edit it for stub domains. The
lab appends a `corp.internal` block, restarts the DaemonSet, and checks the
stub zone through the link-local address:

```bash
kubectl -n kube-system get cm node-local-dns -o jsonpath='{.data.Corefile}' > "$work/nld.Corefile"
printf '\ncorp.internal:53 {\n    errors\n    cache 30\n    reload\n    loop\n    bind 169.254.20.10 %s\n    forward . %s\n    prometheus :9253\n}\n' \
  "$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')" "$CORP_IP" >> "$work/nld.Corefile"
kubectl -n kube-system patch cm node-local-dns --type merge -p "$(jq -n --rawfile c "$work/nld.Corefile" '{data:{Corefile:$c}}')"
kubectl -n kube-system rollout restart ds/node-local-dns
kubectl -n kube-system rollout status ds/node-local-dns --timeout=240s
kubectl -n p02-03-probe exec dns-probe -- dig @169.254.20.10 +noall +answer ledger.corp.internal.
```

<!-- gate: output -->
```text
configmap/node-local-dns patched
daemonset.apps/node-local-dns restarted
Waiting for daemon set "node-local-dns" rollout to finish: 0 out of 1 new pods have been updated...
Waiting for daemon set "node-local-dns" rollout to finish: 0 of 1 updated pods are available...
daemon set "node-local-dns" successfully rolled out
```

<!-- gate: output -->
```text
ledger.corp.internal.   30  IN  A   10.20.30.40
```

Without that block, a lookup for `corp.internal` would reach the node cache
and match its catch-all `.:53` block, which forwards to the node's own
upstream resolvers and not to `corp-dns`. This section did not run that
case, because the result depends on the host's resolver. The stub zone has
to be in the node cache's Corefile as well as the cluster's.

Before you enable NodeLocal DNSCache on real nodes, know how it fails. The
[Kubernetes page][fr-nld] says that if a `node-local-dns` container uses
more memory than is available, because of the node or because of a resource
limit, the container can be OOMKilled. A killed container does not remove the
packet filtering rules it added at startup, and those rules still send DNS
queries to a local Pod that is not running. The DaemonSet restarts the
container, but DNS on that node is down until it does. There is one cache per
node and no second one to fall back to. The v1.37.0 manifest sets a memory
request of 5Mi and no limit. So:

- Set a memory limit from the peak usage you measure, not from the request.
  The page says a full cache of the default 10000 entries uses about 30 MB for
  each server block, and each block you add, such as a stub zone, can fill its
  own cache.
- Set `max_concurrent` in the `forward` plugin to cap concurrent queries,
  because each extra query goroutine needs memory.
- Expect a short DNS gap on a node each time the container dies. The page
  documents that for a kill. A DaemonSet restart, like the lab's `rollout
  restart` above, also replaces the container, so plan for a gap there too,
  although this section did not measure one. The manifest's update strategy
  replaces at most 10% of nodes at a time.

Two more facts come from the [NodeLocal README][nld-readme] at the v1.37.0
tag, and the lab ran neither. First, on a cluster with a default-deny egress
policy, the DNS destination can be the node-local Pod or the link-local
address and not a CoreDNS Pod. The README ("Network policy and DNS
connectivity") says that a namespace-selector rule for DNS egress might not be
enough, because the `node-local-dns` Pods run with `hostNetwork: true`. It
gives an `ipBlock` rule for the cluster DNS IP as a `/32`, port 53 over TCP
and UDP. The namespace-selector allow that this guide teaches for CoreDNS (see
[ch.06](06-network-policies.md)) may therefore not match. The failure depends
on the CNI, so test the policy on your CNI before you enable NodeLocal.
Second, the README ("Negative caching") says the node cache's `cluster.local`
block keeps denials for 5 seconds, the minimum. That is the node cache's own
figure, apart from the cluster Corefile's `disable denial` described in
[the Corefile section](#coredns-and-the-corefile), so a Service created just
after a failed lookup can stay unresolved for up to 5 seconds on that node.

### 6g. The conntrack race and 5 second timeouts

The lab does not force this race. It is a timing race, and a run may not hit
it. This part explains the mechanism from the sources and shows the counter
to watch.

Linux connection tracking has a race for UDP DNS. A resolver sends the A and
AAAA queries back to back from one socket. When NAT rules give the two packets
different translations, the kernel can drop one of them while it inserts the
second entry. The lost query is not retried until the resolver's timeout runs
out. The kernel commit
[6a757c07e51f][commit-6a75]
(2020-02-03) describes this as a costly delay during name resolution.
Commit
[8af79d3edb5f][commit-8af7]
(2024-09-18) notes that threaded resolvers can trigger the same case without
nfqueue involvement.

The glibc resolver waits 5 seconds by default, which is where the 5 second
timeout comes from (the `timeout` option in
[resolv.conf(5)][resolv-conf]). Several fixes exist:

- The kernel's clash handling. By commit ancestry in `torvalds/linux`, the
  first fix, [6a757c07e51f][commit-6a75], is in v5.6 and not in v5.5. The
  commit that stops it deleting clash entries on reply,
  [c46172147ebb][commit-c461], is in v5.9 and not in v5.8. The threaded
  resolver case, [8af79d3edb5f][commit-8af7], is in v6.12 and not in v6.11.
  On a kernel older than 5.6, UDP DNS through DNAT may still be exposed to
  the race, unless your distribution backported the fixes, because commit
  ancestry says nothing about stable-branch or distribution backports. The `uname -r` below prints the kernel of the node that recorded this
  section, 7.0.0-1020-azure, which is newer than all three. Compare your own
  against them.
- The glibc option `single-request-reopen`, which makes the resolver open a
  new socket for the second query. It has been in glibc since 2.9. In a Pod,
  set it with one `dnsConfig.options` entry, `- name: single-request-reopen`.
- TCP to the upstream. TCP entries leave the table when the connection closes,
  while UDP entries wait for their timeout, which defaults to 30 seconds.
- NodeLocal DNSCache, which skips connection tracking for the Pod-to-cache
  leg and can upgrade the cache-to-CoreDNS leg to TCP (see
  [6f](#6f-nodelocal-dnscache), and the
  [Kubernetes page][fr-nld]).

Read the counter on the node. The `insert_failed` field counts insertions that
the kernel dropped:

```bash
uname -r
docker exec "$NODE" conntrack -S | sed -E 's/.*insert_failed=([0-9]+).*/\1/' | awk '{s+=$1} END {print "insert_failed since boot, all CPUs: " s}'
kubectl -n p02-03-probe exec dns-probe -- cat /etc/resolv.conf | sed -E 's/^search .*/search <the Pod search list>/'
```

<!-- gate: output -->
```text
7.0.0-1020-azure
insert_failed since boot, all CPUs: 0
search <the Pod search list>
nameserver 10.96.0.10
options ndots:5
```

The count is 0, so this run did not trigger the race. That is not evidence
that the race is absent, and the lab makes no claim about it. On a node you
run, a count that is non-zero and growing, together with lookups that take
five seconds, is the signature to look for. The Pod's `resolv.conf` shows
what a Pod uses by default: the ClusterIP as its only nameserver, and
`ndots:5`.

### 6h and 6i. Footprint and put-back

The footprint below is from the GitHub-hosted runner that recorded the
transcript, not from the lab host or a laptop. The lab host was full when
each start was tried, so the run overflowed to a runner. The cluster ran one
node container:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                      CPU %     MEM USAGE / LIMIT
bookstore-control-plane   11.01%    740MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=4
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

The memory pressure averages stayed at 0.00. The number is one
runner's, so it is not a figure for a laptop or a lab host. The estimate for
a laptop stays at about 1.3 GiB until a lab-host run measures it.

Step 6i checks that each change is gone:

```bash
kubectl get ns | grep -c p02-03
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas}{"\n"}'
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | grep -c corp.internal
kubectl -n kube-system get ds,deploy -o name | grep -c -E 'node-local-dns|kube-dns-autoscaler'
docker exec "$NODE" ip -4 -br addr show dev nodelocaldns 2>&1 | tail -1
```

<!-- gate: output -->
```text
0
coredns replicas: 2
0
0
Device "nodelocaldns" does not exist.
```

No namespace is left, CoreDNS is back to two replicas, the Corefile has no
stub zone, no NodeLocal or autoscaler object remains, and the interface is
gone.

### Cited, not run

The items below are part of this section's scope, and the lab did not run
or measure them. Each names the source the section relies on instead.

- **The conntrack race.** It is read and explained, not forced. The sources
  are the kernel commits [6a757c07e51f][commit-6a75],
  [c46172147ebb][commit-c461] and [8af79d3edb5f][commit-8af7],
  [resolv.conf(5)][resolv-conf] and the [NodeLocal DNSCache page][fr-nld].
  The `insert_failed` counter read 0, which shows only that this run did not
  trigger the race.
- **NodeLocal DNSCache without a stub-zone block.** The failure is described
  in 6f and not run, because the result depends on the host's upstream
  resolver. The source is the [NodeLocal DNSCache page][fr-nld].
- **NodeLocal DNSCache with a default-deny egress policy.** The README's
  `ipBlock` rule is cited in 6f and not run. The source is the
  [NodeLocal README][nld-readme].
- **NodeLocal DNSCache in nftables mode.** The upstream page documents only
  iptables and ipvs, and the lab ran iptables. Test it before a move.
- **A footprint on the lab host.** Step 6h is a runner's number. The estimate
  of about 1.3 GiB for a laptop was not replaced by a measurement.
- **The effect of `ndots:5` under load, `autopath` and the `hosts` plugin.**
  The section does not cover them. Step 3 above is the chapter's only
  measurement of `ndots:5`.
- **Newer images.** The autoscaler is pinned at 1.8.4, the version the
  Kubernetes page uses, and the node cache at 1.26.8, the version in the
  v1.37.0 manifest. Newer releases of both exist, and the lab did not try
  them.

[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[dns-custom]: https://kubernetes.io/docs/tasks/administer-cluster/dns-custom-nameservers/
[commit-6a75]: https://github.com/torvalds/linux/commit/6a757c07e51f80ac34325fcd558490d2d1439e1b
[commit-8af7]: https://github.com/torvalds/linux/commit/8af79d3edb5fd2dce35ea0a71595b6d4f9962350
[resolv-conf]: https://man7.org/linux/man-pages/man5/resolv.conf.5.html
[commit-c461]: https://github.com/torvalds/linux/commit/c46172147ebbeb70094db48d76ab7945d96c638b

## How it works under the hood

### CoreDNS and the Corefile

Cluster DNS is **CoreDNS**: a Deployment of CoreDNS Pods fronted by the
`kube-system` Service **`kube-dns`** (the name is historical). It is a normal
workload the control plane manages, not a core binary
([Part 00 ch.03](../00-foundations/03-architecture-overview.md)).

CoreDNS is configured by a **Corefile** (a ConfigMap, `coredns` in
`kube-system`), an ordered plugin chain. The Corefile on the lab cluster, read
with `kubectl`:

<!-- gate: output -->
```text
.:53 {
    errors
    health {
       lameduck 5s
    }
    ready
    kubernetes cluster.local in-addr.arpa ip6.arpa {
       pods insecure
       fallthrough in-addr.arpa ip6.arpa
       ttl 30
    }
    prometheus :9153
    forward . /etc/resolv.conf {
       max_concurrent 1000
    }
    cache 30 {
       disable success cluster.local
       disable denial cluster.local
    }
    loop
    reload
    loadbalance
}
```

The **`kubernetes` plugin** is the heart: it **watches the API** for Services
and EndpointSlices and answers `*.cluster.local` from live cluster state
(no zone files, no registration). `forward` sends everything else (e.g. `api.github.com`) to upstream DNS.
`cache 30` also keeps a denial (NXDOMAIN) for up to 30 seconds, which is why a
typo or a not-yet-created Service can keep failing after the fix. The lab
Corefile narrows this for `cluster.local`: `disable success` and `disable
denial` skip caching for that zone, so a denial there is not kept for the TTL.
Check your own Corefile before you rely on either behaviour.

### The records CoreDNS serves

- **Service A/AAAA:** `my-svc.my-ns.svc.cluster.local` → the Service
  **ClusterIP**.
- **Service SRV:** `_<PORT-NAME>._<PROTO>.my-svc.my-ns.svc.cluster.local` →
  port + target (per **named** port: another reason the Bookstore names its
  ports).
- **Headless Service A:** `clusterIP: None` → **multiple A records**, one per
  **Ready** backing Pod IP (no VIP). The client picks/round-robins; this is the
  StatefulSet discovery mechanism
  ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)).
- **StatefulSet per-Pod:** with a headless governing Service,
  `<POD>.<SVC>.<NS>.svc.cluster.local` → that **ordinal's** Pod
  (`postgres-0.postgres.bookstore…`). Stable across reschedule.
- **Pod by IP:** `<IPV4-WITH-DASHES>.<NS>.pod.cluster.local` →
  `10-244-2-9.bookstore.pod.cluster.local` = `10.244.2.9`. Rarely needed
  directly; used by some controllers/headless flows.

### resolv.conf, search domains, and the `ndots:5` trap

The kubelet writes each Pod's `/etc/resolv.conf` (per **DNSPolicy** below).
The probe's file reads, captured in `p02-bookstore`:

<!-- gate: output -->
```text
search p02-bookstore.svc.cluster.local svc.cluster.local cluster.local <host search domains redacted>
nameserver 10.96.0.10
options ndots:5
```

`ndots:5` means: **if the queried name has fewer than 5 dots, try the `search`
domains *first*** (treat it as relative) before trying it as absolute. Short
in-cluster names (`catalog`, 0 dots) therefore resolve on the **first** search
entry: great. But an external name like `api.github.com` (2 dots, still
`< 5`) gets the search list appended **first**:
`api.github.com.bookstore.svc.cluster.local` (NXDOMAIN) →
`api.github.com.svc.cluster.local` (NXDOMAIN) →
`api.github.com.cluster.local` (NXDOMAIN) → `api.github.com` (finally). That's
**3 wasted round-trips per lookup** on a host that adds no search domain, one
more for each domain the host adds (×2 for A and AAAA). That is a real and
*silent* latency/QPS tax on any Pod making external calls.

Fixes (in order of preference):

1. **Trailing dot**: `api.github.com.` is **absolute**: the resolver skips the
   search list entirely. One query. (Use FQDNs-with-dot for external endpoints
   in latency-sensitive code.)
2. **Per-Pod `dnsConfig`**: override options for that workload:
   ```yaml
   spec:
     dnsConfig:
       options:
         - { name: ndots, value: "1" }   # a name with 1+ dots is tried as written first
   ```
   Lowers wasted lookups for Pods that mostly call external/long names.
3. **Use FQDNs internally too** (the Bookstore convention): fewer surprises
   and namespace-independent.

### DNSPolicy

`spec.dnsPolicy` controls what resolver config a Pod gets:

- **`ClusterFirst`** (default): cluster DNS first; non-cluster names forwarded
  upstream by CoreDNS. What every Bookstore Pod uses.
- **`ClusterFirstWithHostNet`**: `ClusterFirst` semantics for
  `hostNetwork: true` Pods (which would otherwise inherit the node's resolver
  and lose cluster DNS).
- **`Default`**: inherit the **node's** `/etc/resolv.conf` (no cluster DNS).
- **`None`**: use **only** what you specify in `dnsConfig` (full control).

`None` with `dnsConfig.nameservers` is the rogue-resolver threat in the table.
Such a manifest sends that Pod's lookups to a server the manifest names. The
only Pod here that sets it is the loop Pod of
[6d](#6d-a-forward-loop-deliberate-caught-by-the-loop-plugin), which names
`127.0.0.1` on purpose. This chapter does not decide whether a cluster
admits such a Pod. That admission rule belongs to 05.07, and the field
reference is in the
[Kubernetes DNS documentation](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/).

### Cross-namespace and FQDN

A short name only resolves within the **caller's** namespace (the search list
is the caller's). Cross-namespace **must** qualify: `catalog.bookstore` (search
appends `svc.cluster.local`) or the full
`catalog.bookstore.svc.cluster.local`. There is **no implicit cross-namespace
short name**. The search list is a naming convenience, not an access control:
DNS resolving a name is not being allowed to *connect* to it
([ch.06](06-network-policies.md)).

## Production notes

> **In production:** **CoreDNS is critical-path for nearly every request.**
> Give it **HA** (≥2 replicas, anti-affinity across nodes/zones,
> [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)), a PDB
> ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)),
> and resource headroom. When CoreDNS is degraded, *everything* looks "slow or
> flaky" with no obvious culprit: DNS is the first thing to check in a
> cluster-wide brownout.

> **In production:** NodeLocal DNSCache has no second copy per node. If its
> container is OOMKilled, the packet filtering rules stay and DNS on that node
> is down until the container restarts ([6f](#6f-nodelocal-dnscache)). Set a
> memory limit from the peak you measure, set `max_concurrent` on `forward`,
> and expect a brief DNS gap on a node whenever the container or DaemonSet
> restarts.

> **In production:** the **`ndots:5` tax is real at scale.** Services doing
> many external calls (payment gateways, S3, third-party APIs) multiply every
> request by failed search-list lookups. Mitigate with **FQDN-with-trailing-dot**
> for external hosts, per-workload **`dnsConfig` `ndots:1`**, and consider
> **NodeLocal DNSCache** ([6f](#6f-nodelocal-dnscache)), a per-node DNS cache
> that takes load off CoreDNS and skips connection tracking for the
> Pod-to-cache leg. For the conntrack race behind slow UDP lookups, see
> [6g](#6g-the-conntrack-race-and-5-second-timeouts).

> **In production:** let a rule size CoreDNS, not a fixed count. The
> autoscaler in [6e](#6e-cluster-proportional-autoscaler-scaling-coredns)
> follows the nodes and cores in the cluster, not the query rate, so a
> small cluster under heavy lookups can still be short of DNS capacity.
> Set its parameters yourself on a small cluster: the defaults gave one
> replica on the lab's one-node cluster. Put every stub zone in both the
> cluster Corefile and NodeLocal's Corefile
> ([6b](#6b-a-stub-zone-corpinternal-on-a-second-server),
> [6f](#6f-nodelocal-dnscache)), and keep `loop` in every Corefile you
> write ([6d](#6d-a-forward-loop-deliberate-caught-by-the-loop-plugin)),
> knowing that it catches only loops present at start-up.

> **In production:** **negative caching bites where the Corefile allows it.** A
> Service referenced before it exists (an ordering bug, a typo) can have its
> NXDOMAIN cached for the `cache` TTL, and the client keeps failing after the
> fix. The lab Corefile turns denial caching off for `cluster.local`. A plain
> `cache 30` does cache denials. Check the Corefile, apply dependencies in order
> ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)), and keep `cache`
> TTLs short.

> **In production:** prefer **FQDNs (and the headless name, not Pod IPs)** in
> all config. Short names break when a workload moves namespace; Pod IPs are
> ephemeral ([ch.01](01-networking-model.md)). The Bookstore standard,
> `<SVC>.<NS>.svc.cluster.local`, is namespace-explicit and portable across
> overlays/Kustomize ([Part 07 ch.02](../07-delivery/02-packaging-kustomize.md)).

> **In production:** scope DNS for **multi-tenancy**. Resolving a name across
> namespaces is allowed even when *connecting* is not: enforce reachability
> with **NetworkPolicy** ([ch.06](06-network-policies.md)), and remember that a
> default-deny egress policy **must explicitly allow DNS** or every name lookup
> in the namespace fails (taught hands-on in ch.06).

## Quick Reference

```sh
kubectl -n kube-system get deploy,svc,cm -l k8s-app=kube-dns   # CoreDNS + Corefile cm
kubectl -n kube-system get configmap coredns -o yaml           # the Corefile
kubectl -n kube-system logs -l k8s-app=kube-dns                # resolution errors
# from the probe of step 0 (a restricted-shaped Pod); never exec a distroless app Pod:
kubectl -n <NS> exec dns-probe -- nslookup <SVC>.<NS>.svc.cluster.local
kubectl -n <NS> exec dns-probe -- nslookup -type=SRV _http._tcp.<SVC>.<NS>.svc.cluster.local
kubectl -n <NS> exec dns-probe -- dig +search +showsearch <NAME>   # the search-list expansion
kubectl -n <NS> exec dns-probe -- curl -s http://<POD_IP>:9153/metrics | grep coredns_cache_   # stub-zone cache counters
kubectl -n kube-system get cm kube-dns-autoscaler -o jsonpath='{.data.linear}'   # CPA parameters
kubectl -n kube-system get ds node-local-dns                                     # NodeLocal DNSCache
kubectl -n <NS> exec dns-probe -- dig @169.254.20.10 <NAME>                      # ask the node cache
kubectl -n <LOOP_NS> logs <POD> --tail=4                                         # look for [FATAL] plugin/loop
```

DNS naming + tuning skeleton:

```
Service     :  <SVC>.<NS>.svc.cluster.local            (A → ClusterIP)
Headless    :  <SVC>.<NS>.svc.cluster.local            (A → each Ready Pod IP)
StatefulSet :  <POD>.<SVC>.<NS>.svc.cluster.local      (A → that ordinal)
Cross-ns    :  always qualify (≥ <SVC>.<NS>); no implicit short name
External    :  use a TRAILING DOT "host.example.com."  (skip search list)
```
```yaml
spec:
  dnsPolicy: ClusterFirst          # default; ClusterFirstWithHostNet if hostNetwork
  dnsConfig:
    options: [ { name: ndots, value: "1" } ]   # cut search-list waste
```

Checklist:

- [ ] Config uses **FQDN** Service names, not ClusterIPs or Pod IPs
- [ ] CoreDNS HA: ≥2 replicas, anti-affinity, PDB, resource headroom
- [ ] External hostnames use a trailing dot (or `dnsConfig ndots:1`)
- [ ] NodeLocal DNSCache considered for scale and tail latency
  ([6f](#6f-nodelocal-dnscache)); if used, a memory limit from measured peak,
  `max_concurrent` set, and a short DNS gap per node accepted on restarts
- [ ] CoreDNS sized by CPA or a rule; stub zones also in NodeLocal's
  Corefile; `loop` kept
- [ ] Cross-namespace calls fully qualified (short names are caller-ns only)
- [ ] Negative-cache aware (create dependencies before referrers; sane TTLs)
- [ ] default-deny egress (ch.06) explicitly allows DNS (UDP/TCP 53)

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Walk through why `ndots:5` in `resolv.conf` turns a lookup of `api.stripe.com` into four queries. What's the cheapest fix in application code?**
    <details><summary>Show answer</summary>

    `api.stripe.com` has 2 dots, fewer than 5, so the resolver tries it as *relative* first, appending each search domain: `.bookstore.svc.cluster.local`, `.svc.cluster.local`, `.cluster.local` (all NXDOMAIN), then finally as absolute `api.stripe.com`. That's 4 queries (8 with AAAA). Cheapest fix: write the hostname with a trailing dot (`api.stripe.com.`): that signals "absolute", skipping the search list entirely (see §Diagrams, ndots PITFALL).

    </details>

2. **A teammate creates a Service and a Pod that uses it. The Pod's first lookup returns NXDOMAIN, and it keeps failing after the Service exists. What is cached, where, and for how long? What pattern avoids it?**
    <details><summary>Show answer</summary>

    The NXDOMAIN is a denial, and CoreDNS's `cache` plugin keeps denials when the Corefile allows it. A plain `cache 30` keeps one for up to 30 seconds. The lab Corefile disables denial caching for `cluster.local`, so there the failure clears at once. Another cluster may keep it for the full TTL. The pattern is to create dependencies before the workloads that resolve them ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)), and to keep `cache` TTLs short (see Production notes, negative caching).

    </details>

3. **A Pod in namespace `default` resolves `postgres.bookstore.svc.cluster.local` to a ClusterIP. Can it connect to the database? What did the lookup reveal, and which control decides the connection?**
    <details><summary>Show answer</summary>

    Not by DNS alone. The lookup returned the ClusterIP, and an SRV query returns the port. It revealed that the Service exists and where it points. Whether the connection succeeds is decided by the NetworkPolicy in force ([ch.06](06-network-policies.md)) and by the database's own authentication. With no policy in place, nothing in the cluster stops that connection. With a default-deny policy that does not allow it, the connection fails even though the name resolved.

    </details>

4. **You apply a default-deny egress NetworkPolicy in `bookstore` and immediately every Pod's DNS breaks. Why, and what's the missing rule?**
    <details><summary>Show answer</summary>

    Default-deny egress blocks UDP/53 (and TCP/53) to CoreDNS in `kube-system`, so every name lookup fails. The policy must explicitly allow DNS egress: `to: namespaceSelector: { kubernetes.io/metadata.name: kube-system }`, `ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]`. This is the single most common gotcha when introducing default-deny: DNS is invisible until it isn't (see §Production notes, "default-deny egress explicitly allows DNS").

    </details>

5. **Hands-on extension: from the probe, run `dig +search +showsearch api.github.com`, then `dig +noall +answer +stats api.github.com.`. Count the attempts. Which search domains came from the cluster, and which from your host? What does this prove about the trailing dot in latency-sensitive code?**
    <details><summary>What you should see</summary>

    Cluster domains come first (`bookstore`, `svc`, `cluster.local`), then any domain your host adds, then the name as written. Each failed attempt is a round-trip, and A and AAAA double them. The absolute form skips the search list entirely, so high-QPS clients that call external hosts should write the trailing dot. The lab run showed one more domain from the host than a bare cluster would (see the hands-on step 3 output).

    </details>

6. **A CoreDNS Pod goes to CrashLoopBackOff right after you add `forward . /etc/resolv.conf` to its Corefile, on a node whose resolv.conf names `127.0.0.53`. What does the log say, and what are the two fixes?**
    <details><summary>Show answer</summary>

    The `loop` plugin found its own probe. The log has a `[FATAL] plugin/loop` line that names the zone, and the Pod exits with code 1. The fixes are to point the kubelet's `resolvConf` setting at the real resolv.conf, or to forward to an explicit upstream address. See [6d](#6d-a-forward-loop-deliberate-caught-by-the-loop-plugin).

    </details>

7. **You add a stub zone for `corp.internal` to the cluster Corefile and install NodeLocal DNSCache. Lookups of `corp.internal` fail for Pods on that node. Why, and where is the fix?**
    <details><summary>Show answer</summary>

    NodeLocal runs its own Corefile in its own ConfigMap, and the stub zone in the cluster Corefile is not inherited. The lookup reaches the node cache, which has no zone for `corp.internal` and sends it to its catch-all block, which forwards to the node's upstream resolvers, so the name is answered by whatever those resolvers say. Add the same stub block to the `node-local-dns` ConfigMap and restart the DaemonSet. See [6f](#6f-nodelocal-dnscache).

    </details>

8. **NodeLocal DNSCache needs `hostNetwork`, `NET_ADMIN` and a host path, and the CoreDNS binary needs a file capability. How does each fit the restricted profile, and what does the guide do about it?**
    <details><summary>Show answer</summary>

    The restricted profile allows none of `hostNetwork`, `NET_ADMIN` or a host path, so NodeLocal cannot run in a restricted namespace. It stays in `kube-system`, which the lab cluster config exempts, and needs no namespace label or registry entry there. If you move it, that namespace needs the `privileged` label and an entry in the namespace exceptions registry. CoreDNS stays restricted: it drops `ALL` and adds back `NET_BIND_SERVICE`, the one capability the restricted profile lets a container add, so that its binary can start. See [6f](#6f-nodelocal-dnscache) and the start of [Operating CoreDNS, run](#operating-coredns-run).

    </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.11: "Exposing Pods with Services"**:
  the DNS records for Services/headless Services and how discovery works.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.13: _Service Discovery_**:
  DNS- vs. API-based discovery and when each applies.
- Official: <https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/>
  ("DNS for Services and Pods") and the CoreDNS docs
  <https://coredns.io/plugins/kubernetes/> (the `kubernetes` plugin).
- Kubernetes: [Customizing DNS Service][fr-dns-custom]
  (stub domains and the Corefile edits).
- Kubernetes: [Autoscale the DNS Service in a Cluster][fr-cpa]
  (CPA and the linear formula).
- Kubernetes: [Using NodeLocal DNSCache in Kubernetes Clusters][fr-nld].
- CoreDNS: [loop plugin](https://coredns.io/plugins/loop/) and
  [cache plugin](https://coredns.io/plugins/cache/).
- [cluster-proportional-autoscaler README][fr-cpa-readme].

[fr-dns-custom]: https://kubernetes.io/docs/tasks/administer-cluster/dns-custom-nameservers/
[fr-cpa]: https://kubernetes.io/docs/tasks/administer-cluster/dns-horizontal-autoscaling/
[fr-nld]: https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/
[nld-readme]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/cluster/addons/dns/nodelocaldns/README.md
[fr-cpa-readme]: https://github.com/kubernetes-sigs/cluster-proportional-autoscaler/blob/master/README.md
