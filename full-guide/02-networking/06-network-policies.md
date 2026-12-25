# 06: Network policies

> The cluster is **default-allow**: any Pod can reach any Pod. NetworkPolicy
> flips that to **default-deny** then **whitelists** only needed flows:
> ingress/egress, `podSelector`/`namespaceSelector`/`ipBlock`, the
> additive/whitelist model, the DNS-egress gotcha, and the **CNI-must-enforce**
> caveat, which a denied request proves on your cluster. Applied, it locks
> the Bookstore namespace down to exactly its required edges.

**Estimated time:** ~15 min read · ~90 min hands-on

**Prerequisites:** [Part 02 ch.01](01-networking-model.md): the default-allow fabric being locked down · [Part 02 ch.02](02-services.md): the flows you must whitelist

**You'll know after this:**

- explain default-allow and how NetworkPolicy flips it to default-deny
- write rules using `podSelector`, `namespaceSelector`, and `ipBlock`
- configure egress rules that include DNS without breaking name resolution
- know that NetworkPolicy is enforced only if the CNI supports it
- lock the Bookstore namespace down to its exact required edges
- say which layer decides when a ClusterNetworkPolicy and a NetworkPolicy
  disagree

<!-- tags: networking, security, network-policies, default-deny, egress -->

## Why this exists

Every Bookstore tier now talks to the others by Service name
([ch.02](02-services.md)/[ch.03](03-dns-and-discovery.md)) and is reachable
from outside ([ch.04](04-ingress.md)/[ch.05](05-gateway-api.md)). But the
networking model ([ch.01](01-networking-model.md)) is a **flat, open LAN**: by
default `storefront` can talk straight to `postgres`, a compromised
`payments-worker` can reach *anything*, and a pod in another namespace can hit
your database. Nothing in the app *needs* most of these paths: they are pure
**blast radius**.

**NetworkPolicy** is the Kubernetes-native firewall: select Pods by label and
declare *exactly* who may connect to them (ingress) and where they may connect
*to* (egress). Applied well it turns the open LAN into **least-privilege
segmentation**: a containment boundary so one popped Pod can't pivot through
the cluster. This is the [Network Segmentation](#further-reading) pattern, and
it is the security capstone of Part 02.

## Mental model

NetworkPolicy is **a whitelist that switches on the moment you write one**.

- With **no** policy selecting a Pod: that Pod is **wide open** (allow-all, both
  directions): the Kubernetes default.
- The instant **any** policy selects a Pod **for a direction** (Ingress or
  Egress), that Pod becomes **default-deny for that direction**, and **only**
  the `from`/`to` rules across **all** policies selecting it are allowed.
  Policies are **purely additive**: NetworkPolicy has no "deny" rule, only the union of
  allows; you restrict by *adding allows to a deny baseline*, never by writing
  denies.
- It is **stateful** (reply traffic for an allowed connection is automatically
  allowed: you don't allow the return path) but **direction-scoped**: allowing
  A→B *ingress on B* is **not** enough if A also has a **default-deny egress**;
  then A's egress to B must be allowed **too** (both ends).

And the load-bearing caveat: **NetworkPolicy is enforced by the CNI, not by
Kubernetes.** The API server stores the object and nothing more. A CNI that
does not implement policy leaves the rules in place and enforces none of
them, which is worse than knowing the cluster is open. kind's default CNI,
**kindnet**, enforces policy, so the lab needs no CNI swap. Only a denied
request proves enforcement on your cluster (step 0 explains why).

## Threats and controls

| Threat | Control in this chapter | Goes deeper |
|---|---|---|
| A compromised Pod reaches any other Pod (lateral movement) | Default deny in both directions, then one allow per real edge, on both ends | [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) for namespaces shared by tenants |
| A workload calls the cloud metadata endpoint and takes its credentials | `ipBlock` with an `except` for `169.254.169.254/32` (step 6) | [Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) |
| Data leaves through open egress | Egress limited to named peers and ports; no `0.0.0.0/0` without a port and an `except` (step 6) | [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md) for L7 rules |
| Data leaves inside DNS queries | Not blocked here. The DNS allow (step 2) pins lookups to `kube-dns`, which forwards them upstream | A DNS-aware control, outside this chapter |
| A policy that enforces nothing: the CNI ignores it, or the engine fails open | A denied request after every change; the engine's start line is a start check only (step 0) | [Part 10 ch.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) for managed CNIs |
| A namespace owner's allow opens a path the platform team needs closed, and NetworkPolicy has no deny | An Admin-tier ClusterNetworkPolicy Deny, which no NetworkPolicy allow lifts (steps 6b and 6c) | [Cluster policy above and below the namespace](#cluster-policy-above-and-below-the-namespace) |
| The agent that enforces cluster-scoped policy is privileged and fails open | Pinned and checksummed install, a finished rollout, and a denied request as the proof (steps 6a and 6b) | [Cluster policy above and below the namespace](#cluster-policy-above-and-below-the-namespace) |

## Diagrams

### Allowed vs. denied after default-deny + targeted allows (Mermaid)

```mermaid
flowchart TB
    ext(["Browser"])
    ic["ingress controller<br/>(its namespace)"]
    dns["kube-dns / CoreDNS<br/>(ns kube-system)"]

    subgraph bk["bookstore namespace — default-deny ingress+egress"]
        sf["storefront"]
        cat["catalog"]
        ord["orders"]
        pg[("postgres")]
        mq[["rabbitmq"]]
        rd[("redis")]
    end

    ext --> ic
    ic -->|"ALLOW :8080 (rule 3)"| sf
    ic -->|"ALLOW :8080 (rule 3)"| cat
    ic -->|"ALLOW :8080 (rule 3)"| ord
    sf  -->|"ALLOW :8080 (rule 4)"| cat
    sf  -->|"ALLOW :8080 (rule 4)"| ord
    cat -->|"ALLOW :5432 (rules 5+7)"| pg
    ord -->|"ALLOW :5672 (rules 6+7)"| mq
    sf  -.->|"DENIED (no rule): UI must not hit the DB"| pg
    cat -->|"ALLOW :6379 (rules 5+7)"| rd
    ord -.->|"DENIED (no rule): no orders→redis path"| rd
    bk  ===>|"ALLOW UDP/TCP 53 to kube-dns (rule 2 — MANDATORY)"| dns

    note["Default-deny EGRESS also blocks DNS. Without the DNS-egress allow,<br/>every Service-name lookup fails and the whole app breaks."]
    dns -.-> note
```

### Policy matrix: who → who (ASCII)

```
 SOURCE \ DEST   storefront  catalog  orders  postgres  rabbitmq  redis  kube-dns  ext-LB
 ─────────────────────────────────────────────────────────────────────────────────────
 ingress ctrl        ✔(8080)  ✔(8080)  ✔(8080)    ·         ·       ·       ·        —
 storefront            —      ✔(8080)  ✔(8080)    ✗         ✗       ✗     ✔(53)      ✗
 catalog               ✗        —        ✗     ✔(5432)      ✗     ✔(6379)  ✔(53)      ✗
 orders                ✗        ✗        —        ✗      ✔(5672)    ✗     ✔(53)      ✗
 (every bookstore Pod) ·        ·        ·        ·         ·       ·     ✔(53)      ✗
 ─────────────────────────────────────────────────────────────────────────────────────
   ✔ = explicitly allowed (rule #)   ✗ = denied by default-deny (no allow)
   · = not applicable / not part of the app's required edges
   redis takes inbound traffic only from catalog (rule 5), and catalog's
   egress to it is rule 7.
   The storefront row carries traffic only if you enable the /api/ proxy in
   app/storefront/nginx.conf, which ships commented out.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the `bookstore` namespace and the workloads it segments:
`10-catalog-deploy.yaml`, `11-storefront-deploy.yaml`, `14-orders-deploy.yaml`,
`13-rabbitmq.yaml`, `12-redis.yaml`, and the postgres StatefulSet
`20-postgres-statefulset.yaml`
([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)). Also apply
`05-serviceaccounts-rbac.yaml`, `15-catalog-config.yaml`,
`16-db-credentials.yaml` and `40-services.yaml`. Step 3 sends one request
through the controller, so it needs an edge stack from
[ch.04](04-ingress.md) (Traefik, the Ingress from its step 6 and the TLS
Secret) or from [ch.05](05-gateway-api.md). The policy admits the `traefik`
namespace, where both stacks run Traefik.

**Start here directly.** From the repository root, `make lab-start CH=02.06`
brings a local kind cluster to step 0, with Traefik and the Ingress in place
([how it works](../examples/labs/README.md)).

The steps run in order. Each one changes one thing and repeats the same
request, so every result is a policy decision. The captured output comes from
lab copies of the namespaces called `p02-finish-np` and `p02-finish-traefik`;
in your cluster they are `bookstore` and `traefik`.

Steps 6a to 6h, after step 6, are a separate series about cluster-scoped
policy. [`02-06-admin.sh`](../examples/security-lab/labs/02-06-admin.sh) runs
them on tier A, a kind cluster that you own, and they need an out-of-tree
CRD, at the alpha version `v1alpha2`. The Bookstore steps 0 to 6 do not need
it. The [transcript](../examples/security-lab/evidence/02-06.txt) holds a
second recording at its end. It was made later, on a GitHub Actions runner,
through the generic job of the `lab-on-runner.yml` workflow, in [run
50907820241](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50907820241).
It used kind v0.33.0, Kubernetes v1.37.0 and kubectl v1.37.2.

The recording is the eighth run, and the first on a runner. The first three
runs failed while kind started, because the API server or the controller
manager did not come up while the lab host was busy with other labs. The
fourth and fifth exited 0 but ran earlier versions of the script. The sixth
came after the script added the Accept control in step 6e, and the seventh
after a change that sends every command through `kubectl`. The eighth followed
the change that makes each `kubectl apply` in step 6a wait for the check of its
file. It exited 0.

### 0. Check that the cluster's CNI enforces policy

kind has enforced NetworkPolicy since v0.24.0. Its default CNI, **kindnet**,
runs the policy engine from the
[kube-network-policies](https://github.com/kubernetes-sigs/kube-network-policies)
project, so a default `kind create cluster` needs no CNI swap. Check the engine,
and the DNS Pods that the DNS rule in step 2 selects:

```sh
kubectl -n kube-system get daemonset kindnet
kubectl -n kube-system logs ds/kindnet | grep "Policy engine is ready"
kubectl -n kube-system get pods -l k8s-app=kube-dns
```

<!-- gate: output -->
```text
NAME      DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
kindnet   1         1         1       1            1           kubernetes.io/os=linux   11h
```

<!-- gate: output -->
```text
I1030 14:30:08.306411       1 controller.go:185] "Policy engine is ready."
```

<!-- gate: output -->
```text
NAME                       READY   STATUS    RESTARTS   AGE
coredns-559f6c778d-77g29   1/1     Running   0          11h
coredns-559f6c778d-xmmqq   1/1     Running   0          11h
```

The log line is necessary, not sufficient. kindnetd starts the policy
controller in a goroutine and only logs its error if the controller fails, so
kindnetd can keep running with no rules programmed. The packet hook also runs
with `FailOpen: true`, so a packet the engine cannot evaluate is accepted. The
source is kindnet's `cmd/kindnetd/main.go` and kube-network-policies'
`pkg/dataplane/controller.go`, on upstream main. A cluster can look healthy and
enforce nothing, so trust a denied request, not a log line. Step 2 is that test.

A cluster on another CNI needs its own check. Plain Flannel does not enforce
policy, and a managed cluster needs its provider's policy setting turned on.
[Part 10 ch.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md)
compares the managed CNIs.

### 1. Start a probe, and take the request with no policy

The probe is a Pod you can `kubectl exec` into. It uses the `curlimages/curl`
image pinned by digest, the `storefront-sa` ServiceAccount with its token mount
off, and the baseline. Its `app: storefront` label is what the policies select,
so the probe stands in for the storefront. Exec into the probe, never into
`catalog` or `orders`: those images are distroless and have no shell.

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: bookstore
  labels:
    app: storefront                 # the label the policies select
spec:
  serviceAccountName: storefront-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100                  # curl_user, the UID the image declares
    runAsGroup: 101                 # curl_group
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
EOF
kubectl wait --for=condition=Ready pod/probe -n bookstore --timeout=90s
CATALOG_IP=$(kubectl get pod -n bookstore -l app=catalog -o jsonpath='{.items[0].status.podIP}')
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://$CATALOG_IP:8080/healthz
```

<!-- gate: output -->
```text
pod/probe created
```

<!-- gate: output -->
```text
pod/probe condition met
```

<!-- gate: output -->
```text
{"status":"ok"}
```

The steps call catalog by its Pod IP, not its Service name. Catalog's readiness
check reads Postgres and Redis, so once a policy cuts one of those paths the
Service loses its endpoints, and a refused connection would not show which
policy did it. A Pod IP answers whether or not the Pod is Ready. Step 4 uses
the name, to test DNS.

### 2. Default deny, with DNS allowed, then the same request

Apply the two objects every application namespace starts with: a default deny
for both directions, and the DNS allow. DNS stays open here so that a denied
connection fails at the connection, not at name lookup.

```sh
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-all, namespace: bookstore }
spec:
  podSelector: {}                       # {} = EVERY Pod in the namespace
  policyTypes: ["Ingress", "Egress"]    # no rules below = deny BOTH directions
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-dns-egress, namespace: bookstore }
spec:
  podSelector: {}                       # every Pod needs to resolve names
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }
          podSelector:        { matchLabels: { k8s-app: kube-dns } }
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
EOF
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://$CATALOG_IP:8080/healthz
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-all created
networkpolicy.networking.k8s.io/allow-dns-egress created
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
command terminated with exit code 28
```

The same Pod, with the same label and the same request, now times out. Only
the policy changed, and no allow exists yet. Keep this denied request in CI as
well, so that a later change which quietly removes a policy fails the build.

### 3. The Bookstore's allows, then the same request

Apply the file. It holds eleven policies: the default deny, the DNS allow, and
one allow for each edge on both ends, including the data tier that catalog's
readiness check needs.

```sh
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-all configured
networkpolicy.networking.k8s.io/allow-dns-egress configured
networkpolicy.networking.k8s.io/allow-ingress-to-http-tiers created
networkpolicy.networking.k8s.io/allow-storefront-to-apis created
networkpolicy.networking.k8s.io/allow-data-tier-ingress created
networkpolicy.networking.k8s.io/allow-orders-to-rabbitmq created
networkpolicy.networking.k8s.io/allow-backend-egress created
networkpolicy.networking.k8s.io/allow-storefront-egress created
networkpolicy.networking.k8s.io/allow-payments-worker-egress created
networkpolicy.networking.k8s.io/allow-monitoring-scrape created
```

The rules, in order:

- **rule 3** `allow-ingress-to-http-tiers`: the `traefik` namespace, where the
  controller from ch.04 and ch.05 runs, to storefront, catalog and orders on
  `:8080`.
- **rule 4** `allow-storefront-to-apis`: storefront to catalog and orders on
  `:8080`, the ingress side of that edge. It carries traffic only if you enable
  the server-side `/api/` proxy in `app/storefront/nginx.conf`, which ships
  commented out; the guide keeps it to show that a connection needs both ends.
- **rule 5** `allow-data-tier-ingress`: one policy that selects both data
  pods. Its first rule admits catalog, orders, `db-migrate` and `cleanup` to
  postgres on `:5432`. Its second admits catalog alone to redis on `:6379`.
  Each rule names its port, so a source reaches only the data pod that
  listens there.
- **rule 6** `allow-orders-to-rabbitmq`: the ingress side of orders to the
  broker.
- **rule 7** `allow-backend-egress`: the egress side for catalog, orders,
  `db-migrate` and `cleanup`, to postgres, redis and rabbitmq. It grants a
  superset on purpose, because each destination decides who it admits (rules 5
  and 6): orders may send to redis here, and redis refuses it. Rules 5 and 6
  alone still fail.
- **rule 8** `allow-storefront-egress`: the egress side of storefront to catalog
  and orders. Like rule 4, it carries traffic only if you enable the server-side
  `/api/` proxy in `app/storefront/nginx.conf`, which ships commented out.

Rules 9 to 11 come from later Parts (the payments worker, the monitoring
scrape, and the egress of trace spans). They follow the same pattern. The output
above was recorded before rule 11, `allow-span-egress`, was added.

Catalog's readiness check pings Redis (`REDIS_ADDR` in
`15-catalog-config.yaml`), so rule 5's redis rule and the redis egress of rule
7 are what keep catalog Ready once the default deny is in force. Check the
request, and the Ready state of catalog:

```sh
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://$CATALOG_IP:8080/healthz
kubectl get pods -n bookstore -l app=catalog
```

<!-- gate: output -->
```text
{"status":"ok"}
```

<!-- gate: output -->
```text
NAME                       READY   STATUS    RESTARTS   AGE
catalog-5469f6cfbf-5m5kq   1/1     Running   0          88s
catalog-5469f6cfbf-kp7s8   1/1     Running   0          88s
catalog-5469f6cfbf-vw2zb   1/1     Running   0          88s
```

The request passes once both ends of the edge are allowed. Next, remove only the
source side, `allow-storefront-egress`, and repeat the request. Catalog still
has its ingress rule, so the destination is fine and the connection still fails.
That is the both-ends rule in action.

```sh
kubectl delete networkpolicy allow-storefront-egress -n bookstore
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://$CATALOG_IP:8080/healthz
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "allow-storefront-egress" deleted from p02-finish-np namespace
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
command terminated with exit code 28
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-all unchanged
networkpolicy.networking.k8s.io/allow-dns-egress unchanged
networkpolicy.networking.k8s.io/allow-ingress-to-http-tiers unchanged
networkpolicy.networking.k8s.io/allow-storefront-to-apis unchanged
networkpolicy.networking.k8s.io/allow-data-tier-ingress unchanged
networkpolicy.networking.k8s.io/allow-orders-to-rabbitmq unchanged
networkpolicy.networking.k8s.io/allow-backend-egress unchanged
networkpolicy.networking.k8s.io/allow-storefront-egress created
networkpolicy.networking.k8s.io/allow-payments-worker-egress unchanged
networkpolicy.networking.k8s.io/allow-monitoring-scrape unchanged
```

The controller reaches the same tiers from its own namespace, through rule 3.
If you applied an edge stack from [ch.04](04-ingress.md) or
[ch.05](05-gateway-api.md), send one request through it. Port-forward the
controller's Service, then call the Bookstore's host:

```sh
kubectl port-forward -n traefik svc/traefik 8443:443 &
PF=$!
sleep 2
curl -sS --cacert tls.crt --resolve bookstore.localdev.me:8443:127.0.0.1 \
  https://bookstore.localdev.me:8443/api/books -w "\nHTTP %{http_code}\n"
kill $PF
```

<!-- gate: output -->
```text
[]
HTTP 200
```

The list is empty on a fresh database. `HTTP 200` shows that the controller
reached a catalog Pod through rule 3, after the restore above.

### 4. The DNS gotcha, demonstrated

Remove the DNS allow and call catalog by name. The name no longer resolves, so
no connection is attempted. Restore the allow afterwards.

```sh
kubectl delete networkpolicy allow-dns-egress -n bookstore
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://catalog.bookstore.svc.cluster.local/healthz
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "allow-dns-egress" deleted from p02-finish-np namespace
```

<!-- gate: output -->
```text
curl: (28) Resolving timed out after 5001 milliseconds
command terminated with exit code 28
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-all unchanged
networkpolicy.networking.k8s.io/allow-dns-egress created
networkpolicy.networking.k8s.io/allow-ingress-to-http-tiers unchanged
networkpolicy.networking.k8s.io/allow-storefront-to-apis unchanged
networkpolicy.networking.k8s.io/allow-data-tier-ingress unchanged
networkpolicy.networking.k8s.io/allow-orders-to-rabbitmq unchanged
networkpolicy.networking.k8s.io/allow-backend-egress unchanged
networkpolicy.networking.k8s.io/allow-storefront-egress unchanged
networkpolicy.networking.k8s.io/allow-payments-worker-egress unchanged
networkpolicy.networking.k8s.io/allow-monitoring-scrape unchanged
```

This is the single most common NetworkPolicy outage. With egress denied and no
DNS allow, every Service name fails. The message is "Resolving timed out", which
reads like a slow DNS server, not a policy. Put the DNS allow in place before
the default deny.

### 5. The same request from a workload with no allow

Nothing about the Pod changes except its label, and the policies select Pods by
label. A workload that a teammate relabels can gain or lose access the same
way, so treat a label edit as a firewall change.

```sh
kubectl label pod probe -n bookstore app=intruder --overwrite
kubectl exec -n bookstore probe -- curl -sS --max-time 5 http://$CATALOG_IP:8080/healthz
kubectl label pod probe -n bookstore app=storefront --overwrite
```

<!-- gate: output -->
```text
pod/probe labeled
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
command terminated with exit code 28
```

### 6. Egress to the metadata address: an ipBlock with an except

On a cloud node, `169.254.169.254` serves the instance metadata, which can
include credentials ([Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)).
A workload that calls an external API over HTTPS needs internet egress, but not
that address. An `ipBlock` admits every address in its `cidr` except those in
`except`. Use it for addresses outside the cluster: the upstream docs say Pod
IPs are too ephemeral for it. Never leave `0.0.0.0/0` open without a port and
an `except`, because open egress is an exfiltration path.

None of the Bookstore's workloads calls an external API, so this rule stays out
of `60-networkpolicy.yaml`. The step applies it to the probe alone, through a
scratch label, and deletes it at the end.

```sh
cat > scratch-egress.yaml <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: scratch-https-except-metadata, namespace: bookstore }
spec:
  podSelector:
    matchLabels: { app: scratch-egress }
  policyTypes: ["Egress"]
  egress:
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: ["169.254.169.254/32"]   # cloud instance metadata
      ports: [ { protocol: TCP, port: 443 } ]
EOF
kubectl apply -f scratch-egress.yaml
kubectl label pod probe -n bookstore app=scratch-egress --overwrite
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/scratch-https-except-metadata created
```

<!-- gate: output -->
```text
pod/probe labeled
```

The lab cluster has no metadata service, and a request to `169.254.169.254`
times out with or without the rule, so it proves nothing here. Use the IPv4
gateway of the kind network as a stand-in instead. Nothing listens on its port
443, so a request that the policy allows fails at once, with curl reporting
that it could not connect, while a request the policy drops times out.

```sh
GW=$(docker network inspect kind -f '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' | grep '\.')
echo "$GW"
kubectl exec -n bookstore probe -- curl -sS --max-time 5 https://$GW:443/
```

<!-- gate: output -->
```text
172.18.0.1
```

<!-- gate: output -->
```text
curl: (7) Failed to connect to 172.18.0.1 port 443 after 0 ms: Could not connect to server
command terminated with exit code 7
```

Now put the gateway into the `except` list, with the same manifest. The `sed`
changes only the address, and the rest of the rule is the one above.

```sh
sed "s#169.254.169.254/32#$GW/32#" scratch-egress.yaml | kubectl apply -f -
kubectl exec -n bookstore probe -- curl -sS --max-time 5 https://$GW:443/
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/scratch-https-except-metadata configured
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
command terminated with exit code 28
```

Same request, same Pod, and now the except drops it. On a cloud node, the
request to `169.254.169.254` is the one that matters. The gateway shows that
the except works on this cluster. Delete the scratch rule, restore the Pod's
label, and delete the probe:

```sh
kubectl delete networkpolicy scratch-https-except-metadata -n bookstore
kubectl label pod probe -n bookstore app=storefront --overwrite
kubectl delete pod probe -n bookstore
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "scratch-https-except-metadata" deleted from p02-finish-np namespace
```

<!-- gate: output -->
```text
pod/probe labeled
```

<!-- gate: output -->
```text
pod "probe" deleted from p02-finish-np namespace
```

> **Lineage note.** `60-networkpolicy.yaml` is the Bookstore's segmentation
> layer. Its selectors match the real pod labels from `10-` to `14-`, `19-`
> and `20-` (`app: catalog|storefront|orders|rabbitmq|redis|postgres|payments-worker`).
> Tighter identity (per-ServiceAccount), Pod Security, and admission rules that
> enforce the labels are [Part 05](../05-security/02-pod-security.md).

**Check your work.** From the repository root, `make lab-check CH=02.06` tells
you which points of this lab are done and which are not yet.

### 6a to 6h. Cluster-scoped policy above and below the namespace

**Run it with its script.** The blocks in steps 6a to 6h show what
[labs/02-06-admin.sh](../examples/security-lab/labs/02-06-admin.sh) runs, so
do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/02-06-admin.sh`.
It needs a `kind-` context on a cluster you own.

These steps run the cluster-scoped API described in
[the subsection below](#cluster-policy-above-and-below-the-namespace). They
use three namespaces, `p02-06-web`, `p02-06-client` and `p02-06-other`,
labelled `restricted`, not the Bookstore. Step 6h removes them, the CRD and
the agent. Run the steps only against a kind cluster you own, with kindnet as
its CNI. Step 6a installs a CRD and a privileged agent, so the script refuses
any context that is not `kind-*`, and it refuses to run if the CRD is already
installed.

The commands use GNU `sed -i` and `sha256sum`. The lab has not been run on
macOS.

#### 6a. Install the CRD and the agent, pinned and checked

Upstream publishes no checksum file for the CRD or for the agent manifest. The
script fetches each at a commit hash and checks it against a SHA-256 that its
author computed from a download of that commit. The CRD is from the commit of
the network-policy-api tag v0.2.1. The agent manifest is from the commit of
the kube-network-policies tag v1.1.3. The `&&` after each check means a
manifest is applied only if its hash matches, so a file that does not match
never reaches the cluster.

```sh
work=$(mktemp -d)
```

```sh
curl -fsSL -o "$work/cnp-crd.yaml" https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/2383f0113b952c1573e8f168a5caa073d26c83fc/config/crd/experimental/policy.networking.k8s.io_clusternetworkpolicies.yaml
echo "9bd0852003f65a74bfee3df20b0f102de6a4a57dc4c86c39d1e89588ae214b18  cnp-crd.yaml" | (cd "$work" && sha256sum -c -) &&
kubectl apply -f "$work/cnp-crd.yaml" &&
kubectl wait --for=condition=Established crd/clusternetworkpolicies.policy.networking.k8s.io --timeout=60s
```

<!-- gate: output -->
```text
cnp-crd.yaml: OK
customresourcedefinition.apiextensions.k8s.io/clusternetworkpolicies.policy.networking.k8s.io created
customresourcedefinition.apiextensions.k8s.io/clusternetworkpolicies.policy.networking.k8s.io condition met
```

The CRD carries its bundle version and channel as annotations. Read them, and
the versions it serves:

```sh
kubectl get crd clusternetworkpolicies.policy.networking.k8s.io -o jsonpath='bundle {.metadata.annotations.policy\.networking\.k8s\.io/bundle-version}, channel {.metadata.annotations.policy\.networking\.k8s\.io/channel}{"\n"}{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```text
bundle v0.2.1, channel experimental
v1alpha2 served=true storage=true
```

The agent manifest at the v1.1.3 commit still names the image tag
`v1.1.2-npa-v1alpha2`. The `sed` replaces that tag with the digest of the
v1.1.3 image index, which the lab author read with `docker buildx imagetools
inspect` on 2026-12-11. The Pod then pulls the image by a digest that you can
compare.

```sh
curl -fsSL -o "$work/install-cnp.yaml" https://raw.githubusercontent.com/kubernetes-sigs/kube-network-policies/d3fc697c1acaa0c8872c262ff3e04d8299eac6b3/install-cnp.yaml
echo "2ea55cc84fd7580d71431333056eb6e756ab82b4a69816b15570893cdc54f46e  install-cnp.yaml" | (cd "$work" && sha256sum -c -) &&
sed -i 's#image: registry.k8s.io/networking/kube-network-policies:v1.1.2-npa-v1alpha2#image: registry.k8s.io/networking/kube-network-policies@sha256:42bd8ca4525be013fcb75b6c0e4db57995ffa043595604d930dd5f4f1b44c604#' "$work/install-cnp.yaml" &&
grep 'image:' "$work/install-cnp.yaml" &&
kubectl apply -f "$work/install-cnp.yaml" &&
kubectl -n kube-system rollout status daemonset/kube-network-policies --timeout=180s
```

<!-- gate: output -->
```text
install-cnp.yaml: OK
        image: registry.k8s.io/networking/kube-network-policies@sha256:42bd8ca4525be013fcb75b6c0e4db57995ffa043595604d930dd5f4f1b44c604
clusterrole.rbac.authorization.k8s.io/kube-network-policies created
clusterrolebinding.rbac.authorization.k8s.io/kube-network-policies created
serviceaccount/kube-network-policies created
daemonset.apps/kube-network-policies created
Waiting for daemon set "kube-network-policies" rollout to finish: 0 of 1 updated pods are available...
daemon set "kube-network-policies" successfully rolled out
```

```sh
kubectl -n kube-system get daemonset kindnet kube-network-policies
kubectl get clusternetworkpolicy
```

<!-- gate: output -->
```text
NAME                    DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
kindnet                 1         1         1       1            1           kubernetes.io/os=linux   37s
kube-network-policies   1         1         1       1            1           kubernetes.io/os=linux   2s
No resources found
```

The table shows two enforcers on this cluster. kindnet, the kind CNI, runs the
standard NetworkPolicy evaluator. The new agent adds the cluster-scoped tiers.
Step 6e depends on this. The two use different packet queues, 101 for kindnet
and 89 for the agent (upstream: kind's `kindnetd` source and the agent
manifest).

#### 6b. An Admin Deny that a NetworkPolicy allow cannot lift

After any ClusterNetworkPolicy or NetworkPolicy change, the agent programs the
change a moment after `kubectl` returns. Repeat the request until two in a row
give the result shown, and only then read the result. The script does this: it
retries for up to a minute before it records each request. A request sent at
once after an apply or a delete can show the old result, and that is not a
failure of the policy.

First create the three namespaces, and the Pods and Services in them. Each
namespace enforces `restricted`, and each Pod carries the baseline. `web` and
`legacy` are two busybox web servers in `p02-06-web`. Later steps select `web`
and leave `legacy` unselected. One `client` Pod runs in each of the other two
namespaces.

These namespaces depart from the guide's baseline on one point. They have no
default-deny NetworkPolicy, on purpose: step 6d needs a Pod that no
NetworkPolicy selects, so that the Baseline tier shows.

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-web
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-client
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-other
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: web-sa, namespace: p02-06-web }
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: client-sa, namespace: p02-06-client }
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: client-sa, namespace: p02-06-other }
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: p02-06-web
  labels: { app: web }
spec:
  serviceAccountName: web-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534                # nobody, a UID the image declares
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec  # busybox:1.37
      command: ["sh", "-c", "echo web > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports: [{ containerPort: 8080 }]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Pod
metadata:
  name: legacy
  namespace: p02-06-web
  labels: { app: legacy }
spec:
  serviceAccountName: web-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec  # busybox:1.37
      command: ["sh", "-c", "echo legacy > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports: [{ containerPort: 8080 }]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: { name: web, namespace: p02-06-web }
spec:
  selector: { app: web }
  ports: [{ port: 8080, targetPort: 8080 }]
---
apiVersion: v1
kind: Service
metadata: { name: legacy, namespace: p02-06-web }
spec:
  selector: { app: legacy }
  ports: [{ port: 8080, targetPort: 8080 }]
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p02-06-client
spec:
  serviceAccountName: client-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100                  # curl_user, the UID the image declares
    runAsGroup: 101                 # curl_group
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p02-06-other
spec:
  serviceAccountName: client-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
EOF
kubectl wait --for=condition=Ready pod/web pod/legacy -n p02-06-web --timeout=120s
kubectl wait --for=condition=Ready pod/client -n p02-06-client --timeout=120s
kubectl wait --for=condition=Ready pod/client -n p02-06-other --timeout=120s
```

<!-- gate: output -->
```text
namespace/p02-06-web created
namespace/p02-06-client created
namespace/p02-06-other created
serviceaccount/web-sa created
serviceaccount/client-sa created
serviceaccount/client-sa created
pod/web created
pod/legacy created
service/web created
service/legacy created
pod/client created
pod/client created
pod/web condition met
pod/legacy condition met
pod/client condition met
pod/client condition met
```

The namespace owner's NetworkPolicy allows the lab clients to reach the web Pod
on TCP 8080. Both clients are in namespaces that carry the `lab` label.

```sh
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-lab-clients
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { lab: p02-06-admin }
      ports:
        - { protocol: TCP, port: 8080 }
EOF
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-lab-clients created
# ...
HTTP 200
# ...
HTTP 200
```

Now the cluster admin adds an Admin Deny for the client namespace. The
NetworkPolicy does not change.

```sh
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: deny-client-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: deny-client-namespace
      action: Deny
      from:
        - namespaces:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
      protocols:
        - tcp:
            destinationPort: { number: 8080 }
EOF
kubectl get clusternetworkpolicy
kubectl get networkpolicy -n p02-06-web
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io/deny-client-to-web created
NAME                 TIER    PRIORITY   AGE
deny-client-to-web   Admin   10         1s
NAME                POD-SELECTOR   AGE
allow-lab-clients   app=web        5s
# ...
HTTP 000
command terminated with exit code 28
# ...
HTTP 200
```

The client is dropped even though the NetworkPolicy allows it. The Admin tier
is checked first, and its Deny ends evaluation. The other namespace does not
match the Deny, so the NetworkPolicy allows it. Exit code 28 is a timeout,
the same signature as a NetworkPolicy drop in step 2.

Delete the CNP and repeat the request:

```sh
kubectl delete clusternetworkpolicy deny-client-to-web
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io "deny-client-to-web" deleted
# ...
HTTP 200
```

Deleting the CNP restores the flow. The NetworkPolicy was never changed.

#### 6c. An Admin Pass hands the decision to the namespace owner

This step adds two Admin policies. The Pass at priority 10 matches the client
namespace. The Deny at priority 20 matches every lab namespace. Each policy has
its own priority, because two policies in the same tier with the same priority,
where both could match, have no defined order.

```sh
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: pass-client-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: delegate-client-namespace
      action: Pass
      from:
        - namespaces:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
---
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: deny-lab-to-web
spec:
  tier: Admin
  priority: 20
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: deny-every-lab-namespace
      action: Deny
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io/pass-client-to-web created
clusternetworkpolicy.policy.networking.k8s.io/deny-lab-to-web created
NAME                 TIER    PRIORITY   AGE
deny-lab-to-web      Admin   20         0s
pass-client-to-web   Admin   10         0s
# ...
HTTP 200
# ...
HTTP 000
command terminated with exit code 28
```

The client gets through. The Pass at 10 skipped the Deny at 20, and the
NetworkPolicy allowed the flow. The other namespace matched the Deny at 20.
Next, the namespace owner removes the allow. The policy keeps selecting `web`
for ingress, with an empty rule list.

```sh
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-lab-clients
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress: []
EOF
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-lab-clients configured
# ...
HTTP 000
command terminated with exit code 28
```

The request was dropped. The evidence that the Pass handed the decision on is
the first request above: the client got through the Deny at priority 20, which
only the Pass at priority 10 can explain. That the NetworkPolicy then allowed
nobody is an inference. The agent logged no NetworkPolicy drop (6g), and
kindnet probably made this drop.

#### 6d. A Baseline default-deny that a NetworkPolicy can override

Remove the 6c rules and the NetworkPolicy. Then add a Baseline Deny for the lab
namespaces. The Baseline tier runs after the NetworkPolicy.

```sh
kubectl delete clusternetworkpolicy pass-client-to-web deny-lab-to-web
kubectl delete networkpolicy allow-lab-clients -n p02-06-web
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: baseline-deny-lab-ingress
spec:
  tier: Baseline
  priority: 10
  subject:
    namespaces:
      matchLabels: { lab: p02-06-admin }
  ingress:
    - name: deny-lab-namespaces
      action: Deny
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
kubectl get networkpolicy -n p02-06-web
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io "pass-client-to-web" deleted
clusternetworkpolicy.policy.networking.k8s.io "deny-lab-to-web" deleted
networkpolicy.networking.k8s.io "allow-lab-clients" deleted from p02-06-web namespace
# ...
clusternetworkpolicy.policy.networking.k8s.io/baseline-deny-lab-ingress created
NAME                        TIER       PRIORITY   AGE
baseline-deny-lab-ingress   Baseline   10         0s
No resources found in p02-06-web namespace.
# ...
HTTP 000
command terminated with exit code 28
```

With no NetworkPolicy, the Baseline Deny drops the client. Now a NetworkPolicy
allows the client namespace to reach web.

```sh
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-to-web
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
      ports:
        - { protocol: TCP, port: 8080 }
EOF
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://legacy.p02-06-web.svc:8080/
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-client-to-web created
# ...
HTTP 200
# ...
HTTP 000
command terminated with exit code 28
# ...
HTTP 000
command terminated with exit code 28
```

The NetworkPolicy overrides the Baseline Deny for client to web. Nothing
selects `legacy`, so the Baseline Deny still drops the client to legacy. The
other namespace is still dropped: the NetworkPolicy selects web and allows only
the client namespace.

#### 6e. An Admin Accept ends the evaluation, with a limit on this cluster

Add an Admin Accept for the lab namespaces, on the web namespace. The Baseline
Deny and the NetworkPolicy from 6d are still in place.

```sh
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: accept-lab-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: accept-lab-namespaces
      action: Accept
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
kubectl exec -n p02-06-client client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://legacy.p02-06-web.svc:8080/
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io/accept-lab-to-web created
NAME                        TIER       PRIORITY   AGE
accept-lab-to-web           Admin      10         0s
baseline-deny-lab-ingress   Baseline   10         36s
# ...
HTTP 200
# ...
HTTP 000
command terminated with exit code 28
```

The Accept lets the client reach `legacy` past the Baseline Deny. The other
namespace is still dropped. The NetworkPolicy `allow-client-to-web` is still in
place, and it does not allow the other namespace.

This is a limit of this cluster, not of the API. The API says an Accept ends
evaluation, so the second request should have passed. The likely reason is
that kindnet is a second enforcer, and it knows nothing of the cluster-scoped
API. kindnet logs no verdicts, so the lab cannot show which enforcer dropped
the request. Do not read this request as the API's behavior.

The control is the next request. Delete the NetworkPolicy, and the same Accept
lets the request through.

```sh
kubectl delete networkpolicy allow-client-to-web -n p02-06-web
kubectl exec -n p02-06-other client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' http://web.p02-06-web.svc:8080/
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "allow-client-to-web" deleted from p02-06-web namespace
# ...
HTTP 200
```

A cluster where one agent enforces every tier is the better place to test an
Accept. The lab did not run one (see [Cited, not run](#cited-not-run)).

#### 6f. The order, as the requests showed it

The script writes one row for each recorded request. The columns are the
request, the layer that the policy's design says decides, and the result. The
script checked each result. The `decided by` column is the lab author's
expectation, not a field that the agent prints. If you run the steps by hand,
`$work/table` does not exist, because the script writes it.

```sh
awk -F'|' 'BEGIN { printf "%-56s %-13s %s\n", "request", "decided by", "result" } { printf "%-56s %-13s %s\n", $1, $2, $3 }' "$work/table"
```

<!-- gate: output -->
```text
request                                                  decided by    result
6b client to web: NetworkPolicy allows, no CNP           NetworkPolicy allowed
6b other to web: NetworkPolicy allows, no CNP            NetworkPolicy allowed
6b client to web: NetworkPolicy allows, Admin Deny       Admin tier    denied
6b other to web: NetworkPolicy allows, Deny names client NetworkPolicy allowed
6b client to web: Admin Deny deleted                     NetworkPolicy allowed
6c client to web: Pass at 10, Deny at 20, NP allows      NetworkPolicy allowed
6c other to web: Deny at 20, NP allows                   Admin tier    denied
6c client to web: Pass at 10, NP now allows nobody       NetworkPolicy denied
6d client to web: no NP, Baseline Deny                   Baseline tier denied
6d client to web: NP allows, Baseline Deny               NetworkPolicy allowed
6d client to legacy: no NP selects it, Baseline Deny     Baseline tier denied
6d other to web: NP selects web, allows only client      NetworkPolicy denied
6e client to legacy: Admin Accept, Baseline Deny         Admin tier    allowed
6e other to web: Admin Accept, NP drops it               NetworkPolicy denied
6e other to web: Admin Accept, NP deleted                Admin tier    allowed
```

Read down the table. An Admin Deny beat a NetworkPolicy allow (6b). An Admin
Pass gave the decision to the NetworkPolicy (6c). A NetworkPolicy allow beat a
Baseline Deny, and the Baseline Deny filled the gap where no NetworkPolicy
selected the Pod (6d). An Admin Accept beat a Baseline Deny (6e). The order
that these rows follow is in the [precedence
table](#cluster-policy-above-and-below-the-namespace) in the next section. The
row `6e other to web: Admin Accept, NP drops it` departs from that order, for
the reason given in 6e.

#### 6g. The logs

The agent writes a line for each verdict. The line has the verdict, `srcPod`,
`dstPod`, `direction` and `evaluator` fields. By default it logs denies only
(`--log-verdicts deny`). The `sed` in this command removes the text before
`srcPod`. The `awk` keeps the last deny for each evaluator.

```sh
kubectl -n kube-system logs daemonset/kube-network-policies | grep 'verdict="deny"' | sed 's/.*srcPod=/srcPod=/' | awk '{ last[$NF] = $0 } END { for (e in last) print last[e] }' | sort
```

<!-- gate: output -->
```text
srcPod="p02-06-client/client" dstPod="p02-06-web/legacy" direction="ingress" evaluator="ClusterNetworkPolicyBaseline"
srcPod="p02-06-other/client" dstPod="p02-06-web/web" direction="ingress" evaluator="ClusterNetworkPolicyAdmin"
```

The output has two lines because the pipeline keeps only the last deny for each
evaluator: the Admin tier (6c, other to web) and the Baseline tier (6d, client
to legacy). None of the NetworkPolicy drops (6c, 6d and 6e) has a line here: the agent
logged no verdict from a NetworkPolicy evaluator in the whole run. Those drops
were probably kindnet's, and kindnet logs no verdicts, so the lab cannot show
which enforcer made them. The NetworkPolicy results in the table in 6f are
therefore the lab author's expectation, and the log does not confirm them.
This is the logging gap named under "What NetworkPolicy cannot do", seen on a
cluster.

#### 6h. Clean up

```sh
kubectl delete clusternetworkpolicy --all --wait=true
kubectl delete namespace p02-06-web p02-06-client p02-06-other --wait=true
```

<!-- gate: output -->
```text
clusternetworkpolicy.policy.networking.k8s.io "accept-lab-to-web" deleted
clusternetworkpolicy.policy.networking.k8s.io "baseline-deny-lab-ingress" deleted
namespace "p02-06-web" deleted
namespace "p02-06-client" deleted
namespace "p02-06-other" deleted
```

Remove the agent and the CRD, in that order, and check that nothing is left:

```sh
kubectl delete -f "$work/install-cnp.yaml" --wait=true
kubectl delete -f "$work/cnp-crd.yaml" --wait=true
```

<!-- gate: output -->
```text
clusterrole.rbac.authorization.k8s.io "kube-network-policies" deleted
clusterrolebinding.rbac.authorization.k8s.io "kube-network-policies" deleted
serviceaccount "kube-network-policies" deleted from kube-system namespace
daemonset.apps "kube-network-policies" deleted from kube-system namespace
customresourcedefinition.apiextensions.k8s.io "clusternetworkpolicies.policy.networking.k8s.io" deleted
```

```sh
kubectl get namespace -o name | grep p02-06 || echo 'no p02-06 namespaces'
kubectl get crd -o name | grep policy.networking.k8s.io || echo 'no policy.networking.k8s.io CRDs'
```

<!-- gate: output -->
```text
no p02-06 namespaces
# ...
no policy.networking.k8s.io CRDs
```

## How it works under the hood

### The default-allow problem and the switch

Kubernetes ships **default-allow**: with zero policies, all Pod↔Pod (and
Pod↔external) traffic is permitted ([ch.01](01-networking-model.md)). A
NetworkPolicy is **namespaced** and selects Pods via **`spec.podSelector`**
(`{}` = all Pods in the namespace). **`spec.policyTypes`** declares which
directions this policy governs (`Ingress`, `Egress`, or both). The rule that
makes it all work:

> A Pod is unrestricted in a direction **until some policy selects it for that
> direction**. Then traffic in that direction is **denied unless explicitly
> allowed** by the union of all policies selecting that Pod.

So **`podSelector: {}` + `policyTypes:[Ingress,Egress]` with no rules** = the
**default-deny baseline** for the whole namespace. Every other policy then
*adds* allowed flows on top. There is **no deny rule type** in NetworkPolicy: the model is
strictly "deny by selection, allow by addition" (a whitelist).

### Selectors: pod / namespace / ipBlock

`ingress[].from` and `egress[].to` are lists of **peers**, each one of:

- **`podSelector`**: Pods **in the same namespace** matching labels (e.g.
  `app: storefront`). Same-namespace only unless combined with a
  namespaceSelector.
- **`namespaceSelector`**: all Pods in namespaces matching labels (e.g.
  `kubernetes.io/metadata.name: traefik` , a label auto-set on
  every namespace and immutable, ideal for targeting `kube-system`/
  `traefik`).
- **`namespaceSelector` + `podSelector` in the *same* peer entry**: the
  **intersection**: those Pods *in* those namespaces (how the Bookstore allows
  *the kube-dns Pods in kube-system*, not all of kube-system).
- **`ipBlock`**: a CIDR (with optional `except`) for off-cluster
  endpoints/egress (cloud metadata, an external DB, the internet). The only
  IP-based peer; intra-cluster should be label-based (Pod IPs churn,
  [ch.01](01-networking-model.md)).

> **Subtle trap:** within **one** `from`/`to` element, `namespaceSelector` and
> `podSelector` are **ANDed** (intersection). As **separate list elements**
> they are **ORed** (union). `from: [{namespaceSelector: X}, {podSelector: Y}]`
> ≠ `from: [{namespaceSelector: X, podSelector: Y}]`: a very common
> over-permissive bug.

> **Label discipline is a security control.** A Pod that is missing `app:` or
> carries a stale label silently escapes a policy or matches the wrong one. Keep
> selector and template labels in lockstep
> ([Part 01 ch.04](../01-core-workloads/04-replicasets-and-deployments.md)), and
> let an admission rule reject Pods without the labels your policies select
> ([Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md)).
>
> **Policy and DNS names are different layers.** CoreDNS resolves
> `postgres.bookstore.svc.cluster.local` from any namespace. Only NetworkPolicy
> stops the connection. Pin the DNS allow to the `kube-dns` Pods, as the rule
> does, not to all of `kube-system`. A `namespaceSelector` rule across
> namespaces is the real tenant boundary ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)).

### `ports` and protocols

Each rule may restrict `ports` (`protocol` + `port`, named or numeric; optional
`endPort` for ranges). Omitting `ports` allows **all ports** for that peer.
The Bookstore pins each edge to its real port (`8080`/`5432`/`5672`): least
privilege. Note ports are the **target container port** (e.g. `8080`), not the
Service `port` ([ch.02](02-services.md)): policy enforces on the **Pod**, the
Service VIP is unwrapped before the packet reaches it.

### Why a default-deny EGRESS breaks DNS (and the fix)

The most common self-inflicted outage: add a default-deny that includes
**Egress**, and **DNS stops working**, because resolving any Service name is
an egress packet to **CoreDNS (`kube-dns`) on UDP/TCP 53**, now denied. *Every*
name lookup in the namespace fails; the app looks totally broken with confusing
"name resolution" errors. **You must explicitly allow egress to kube-dns**
(the Bookstore's `allow-dns-egress`, applied to `podSelector: {}` so it covers
*every* Pod). Allow **both UDP and TCP** 53 (large/truncated answers and
some resolvers use TCP). This is mandatory whenever egress is default-denied:
taught here by deleting and restoring it.

### Additive, stateful, direction-scoped

- **Additive:** the effective allow-set for a Pod is the **union** of all
  policies selecting it; you cannot subtract. To "remove" access, remove the
  allow.
- **Stateful:** an allowed connection's **reply traffic is automatically
  permitted** (conntrack): you do **not** add a return-path rule.
- **Direction-scoped (both-ends):** A→B needs **ingress allowed on B** *and*,
  if A is under a default-deny egress, **egress allowed on A** (the Bookstore's
  rule 7 supplies the egress side for catalog→postgres and orders→rabbitmq;
  rule 8 supplies it for storefront→catalog/orders: each paired with its
  destination ingress rule 5/6/4). Forgetting the egress side is a top
  "I allowed it but it still fails" bug.

### Enforcement is the CNI's job

The API server only **stores** NetworkPolicy. Enforcement is the CNI's
dataplane, through iptables, nftables or eBPF. kindnet enforces it through
kube-network-policies, which programs nftables rules. Calico and Cilium enforce
policy too. A CNI with no policy implementation, such as plain Flannel, stores
the objects and enforces nothing. Check the CNI first, and check each policy
that matters with a denied request.

### What NetworkPolicy cannot do

NetworkPolicy matches Pods by label and addresses by CIDR, at layers 3 and 4
only. The upstream docs list what it does not do, and the list includes:

- **Services by name (upstream).** A rule names a label or a CIDR, not a
  Service name. Name rules need a CNI extension, such as Cilium's FQDN
  policies.
- **Anything TLS-related (upstream).** The policy cannot match a certificate.
  Its fields also have no HTTP methods or paths, so it cannot allow
  `GET /healthz` and deny `POST`. That is layer 7, which a mesh or an L7 proxy
  handles ([Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md)).
- **Loopback and node traffic (upstream).** Pods cannot block localhost access
  or access from their resident node. The upstream docs call the behaviour for
  `hostNetwork` Pods undefined. The most common implementation treats their
  traffic as node traffic, which is allowed.
- **Explicit deny (upstream).** Policies only add allows over a deny baseline.
  You cannot write "deny this peer" over an allow. NetworkPolicy alone cannot
  do it, and the cluster-scoped API in the next subsection adds Deny.
- **Logging of blocked connections (upstream).** A dropped packet leaves no
  trace in the NetworkPolicy API. Use the CNI's own logs or flow tooling for
  that.

### Cluster policy above and below the namespace

A NetworkPolicy lives in one namespace and has no deny action, so a cluster
admin cannot use it to drop a flow in every namespace. ClusterNetworkPolicy
(CNP) adds a cluster-scoped layer: an Admin tier that runs before
NetworkPolicy, and a Baseline tier that runs after it. Steps 6a to 6h run it.

The lab pins `v1alpha2`, which is alpha. Upstream's newest version,
`v1beta1` (v0.3.0), is beta. Either way the API is out of tree: the CRDs come
from the kubernetes-sigs/network-policy-api project, and the cluster admin
installs them. Alpha resources can be removed or changed in incompatible ways
([upstream versioning rules](https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/v0.2.1/site-src/versioning.md)).
The state on 2026-12-12, from the project's
[releases](https://github.com/kubernetes-sigs/network-policy-api/releases):

| Resource | Status | Since |
|---|---|---|
| `AdminNetworkPolicy` and `BaselineAdminNetworkPolicy`, `v1alpha1` | no longer actively developed (upstream) | v0.1.0, 2023-05-23 |
| `ClusterNetworkPolicy`, `v1alpha2` | one resource; the `tier` field (Admin or Baseline) replaces the two kinds | v0.2.0, 2026-04-21 |
| `ClusterNetworkPolicy`, `v1beta1` | beta; the storage version, and `v1alpha2` is still served | v0.3.0, 2026-11-06 |
| Lab pin: `v1alpha2`, bundle v0.2.1, experimental channel | a patch release of `v1alpha2` | v0.2.1, 2026-10-30 |
| Lab pin: kube-network-policies v1.1.3, flavor `npa-v1alpha2` | its `go.mod` builds against v0.2.1 | v1.1.3, 2026-11-02 |

The `cnp` short name was removed in v0.3.1 (2026-11-19), so the lab uses the
full name, `clusternetworkpolicy`. The lab does not run `v1beta1`. The agent's
main branch builds against v0.3.1, but kube-network-policies has no release
that does as of 2026-12-11.

The agent is kube-network-policies, the project whose engine kindnet already
runs for NetworkPolicy. Its `npa-v1alpha2` flavor adds the CNP tiers. The
implementations page lists it for ClusterNetworkPolicy, with a conformance
report for an earlier build, v1.1.1-12-g9984dcd, against bundle v0.2.0: 22
standard tests passed and 0 failed
([report](https://github.com/kubernetes-sigs/network-policy-api/blob/main/conformance/reports/v0.2.0/kube-network-policies.yaml)).
The lab did not run that suite. It ran the requests of steps 6b to 6e.

A packet is checked in this order (upstream API overview):

| Order | Layer | Who writes it | Deny | Allow | Pass | Can a namespace owner override it |
|---|---|---|---|---|---|---|
| 1 | CNP, tier Admin (lowest `priority` first) | cluster admin | drops; nothing after it runs | Accept: allows; nothing after it runs | skips the rest of the Admin tier | no |
| 2 | NetworkPolicy | namespace owner | no deny action; unmatched traffic to a selected Pod is dropped | an allow rule matches | not applicable | not applicable: it is the owner's layer |
| 3 | CNP, tier Baseline | cluster admin | drops, if no NetworkPolicy selects the Pod (a selecting NetworkPolicy decides first) | Accept: allows; nothing after it runs | skips the rest of the Baseline tier | yes, with a NetworkPolicy allow |
| 4 | cluster default | not applicable | not applicable | allow | not applicable | not applicable |

The Accept cell in row 1 is upstream's documented behaviour. The lab did not
show it against a NetworkPolicy drop: on this cluster kindnet's own
NetworkPolicy enforcer dropped the request anyway (step 6e).

The actions work like this:

- **Accept** allows the flow and ends evaluation. No later CNP rule or
  NetworkPolicy runs. Step 6e shows what that means on a cluster with a second
  enforcer.
- **Deny** drops the flow and ends evaluation.
- **Pass** skips the rest of the current tier. It does not allow anything.
  At the Admin tier, the NetworkPolicy decides next.

Inside a tier, each policy has a priority from 0 to 1000, set in
`spec.priority`. A lower value wins. Two policies in the same tier with the
same priority, where both could match a flow, have no defined order, so give
each policy its own value.

A CNP has no implicit isolation. A CNP that selects a Pod does not make that
Pod default-deny, unlike a NetworkPolicy. Traffic from a Pod to its own IP is
never subject to CNP.

**Who may write one.** The resource is cluster scoped, so only a role bound
at cluster level can create one. A ClusterRole that grants it names the API
group `policy.networking.k8s.io` and the resource `clusternetworkpolicies`.
Give that role to the platform team. An Admin Deny or Accept overrides every
namespace owner's policy. A broad Admin Deny can also cut traffic that the
cluster needs, such as DNS lookups to CoreDNS and traffic in `kube-system`.
Add an Accept (or a Pass, to leave the decision to the namespace owner) for
those flows at a lower priority value than the Deny. Upstream suggests the
Accept.

**The agent.** Enforcement comes from a privileged, host-network DaemonSet
with `NET_ADMIN` in `kube-system`. The guide's kind config exempts
`kube-system` from Pod Security
([00.07](../00-foundations/07-local-cluster-setup.md)). The agent's
`--fail-open` flag defaults to true, so if the agent stops, traffic is
allowed. Check that its rollout finished before you rely on a CNP, and prove
a CNP with a denied request, as step 6b does.

### Cited, not run

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **Names instead of IPs.** A CNP egress rule can name a domain with a
  `domainNames` peer. In the v0.2.1 CRD the peer is experimental-channel and
  egress only, and it is supported for Accept rules only. To build an
  allowlist, pair the Accept with a lower-precedence egress Deny. A Deny to a
  domain is not supported. kube-network-policies matches the names from a DNS
  cache that is fed by the DNS answers it sees. That claim rests on the
  project's
  [concept page](https://raw.githubusercontent.com/kubernetes-sigs/kube-network-policies/v1.1.3/site/content/docs/concepts/admin-network-policy.md)
  alone: the v0.2.0 conformance report the chapter cites lists only
  `ClusterNetworkPolicyNamedPorts` and `ClusterNetworkPolicyEgressNodePeers` as
  experimental features, so it does not cover `domainNames`.
  Cilium's equivalent is `toFQDNs` with `matchName` or `matchPattern`, plus a
  DNS rule so that Cilium sees the lookups
  ([Cilium DNS docs](https://docs.cilium.io/en/stable/security/dns/)).
  Calico's domain rules are in Calico Enterprise and Calico Cloud, for egress
  allow rules only, the same limit as the CNP field
  ([Tigera docs](https://docs.tigera.io/security/domain-based-policy)).
  Calico Open Source 3.33 has no `domains` field in its NetworkPolicy resource
  (checked 2026-12-12). No egress or domain rule ran in the lab.
- **An Admin Accept on a cluster where one agent enforces every tier.** The
  main-branch implementations page (updated 3 December 2026, read on
  2026-12-12) lists Calico (standard support in v3.32), Kube-OVN
  (experimental) and Cilium (supported starting with Cilium v1.20) for
  ClusterNetworkPolicy
  ([implementations](https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/main/site-src/implementations.md)).
  The lab ran none of them, so step 6e could not show an Accept lifting a
  NetworkPolicy drop.
- **`v1beta1` and the `v1alpha1` kinds.** The lab ran `v1alpha2` only. It
  did not run `AdminNetworkPolicy`, `BaselineAdminNetworkPolicy` or
  `v1beta1`, and it did not test the Pass action at the Baseline tier.
  The sources are the
  [v0.2.0](https://github.com/kubernetes-sigs/network-policy-api/releases/tag/v0.2.0)
  and
  [v0.3.0](https://github.com/kubernetes-sigs/network-policy-api/releases/tag/v0.3.0)
  release notes.

## Quick Reference

```sh
kubectl -n kube-system logs ds/kindnet | grep "Policy engine is ready"  # start check only
kubectl get networkpolicy -n <NS>
kubectl describe networkpolicy <NP> -n <NS>      # parsed rules + selected Pods
# prove a rule with a denied or allowed request from a labelled probe:
kubectl exec -n <NS> probe -- curl -sS --max-time 5 http://<POD-IP>:8080/<PATH>
# exit 28 = timed out: a policy drop, or DNS blocked ("Resolving timed out")
```

Default-deny + DNS skeleton (the mandatory baseline for any namespace):

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-all, namespace: <NS> }
spec:
  podSelector: {}                       # all Pods
  policyTypes: ["Ingress", "Egress"]    # no rules => deny both
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-dns-egress, namespace: <NS> }   # MANDATORY with deny-egress
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }
          podSelector:        { matchLabels: { k8s-app: kube-dns } }
      ports: [ { protocol: UDP, port: 53 }, { protocol: TCP, port: 53 } ]
# then ADD one targeted allow per real edge (ingress on dest; egress on source
# too if egress is default-denied: both ends).
```

Checklist:

- [ ] CNI **actually enforces** NetworkPolicy (kindnet does since kind v0.24.0;
      plain Flannel does not), and a denied request has been seen
- [ ] `default-deny-all` (ingress+egress) is the baseline for the namespace
- [ ] **DNS egress (UDP+TCP 53 to kube-dns) explicitly allowed**, or all breaks
- [ ] Each allow scoped to least privilege (specific peer **and** port)
- [ ] Both ends covered: ingress on dest **and** egress on source (deny-egress)
- [ ] `namespaceSelector`+`podSelector` AND-vs-OR understood (no over-allow)
- [ ] Selectors match real pod labels; label discipline enforced
- [ ] External egress via a tight `ipBlock` with an `except` for the metadata
      address, never blanket `0.0.0.0/0`

Cluster-scoped policy (the lab's `v1alpha2` is alpha, upstream's `v1beta1` is
beta; out of tree, needs the CRD and an agent):

```sh
kubectl get clusternetworkpolicy                 # TIER and PRIORITY columns
kubectl get crd clusternetworkpolicies.policy.networking.k8s.io -o jsonpath='bundle {.metadata.annotations.policy\.networking\.k8s\.io/bundle-version}, channel {.metadata.annotations.policy\.networking\.k8s\.io/channel}{"\n"}{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
kubectl -n kube-system logs daemonset/kube-network-policies   # the agent's verdicts
```

Tier order: Admin, then NetworkPolicy, then Baseline, then the default allow.
Accept allows and ends evaluation. Deny drops and ends evaluation. Pass skips
the rest of the current tier and does not allow. A drop from a CNP and a drop
from a NetworkPolicy both time out, so both show exit 28. The agent's log
names the evaluator for each deny it logs, and a drop by kindnet leaves no
line.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is a `NetworkPolicy` with `podSelector: {}` and `policyTypes: [Ingress, Egress]` (no rules) considered a "default-deny baseline" rather than a no-op?**
    <details><summary>Show answer</summary>

    The selection itself flips the affected Pods from default-allow to default-deny in the listed directions: a Pod is unrestricted in a direction until *some* policy selects it for that direction, then traffic is denied unless a separately added allow rule permits it. Empty rules = no allows = effective deny of everything in that direction. Other policies are then additive whitelist allows on top (see §Mental model and §How it works under the hood).

    </details>

2. **A teammate adds default-deny egress and the entire app stops working. Nothing is "denied" in logs: calls just hang. What single rule is missing and why is this *the* classic gotcha?**
    <details><summary>Show answer</summary>

    `allow-dns-egress`: every Service-name lookup is an egress packet to CoreDNS (`kube-dns` in `kube-system`) on UDP/TCP 53, now blocked. Without name resolution, no connections even start. The classic gotcha because DNS is invisible to most application code. You see HTTP timeouts, not "DNS denied". Always pair default-deny egress with an explicit allow to kube-dns Pods on UDP+TCP 53 (see step 4 of the hands-on, the DNS gotcha).

    </details>

3. **You write `from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]`. A teammate splits these into two list elements. What changes semantically?**
    <details><summary>Show answer</summary>

    Within **one** peer entry, selectors are AND'd (intersection): "kube-dns Pods *in* kube-system". As **two separate list entries** they're OR'd (union): "any Pod in kube-system OR any kube-dns Pod anywhere". The split version is far more permissive, and a classic over-permissive policy bug. The Bookstore deliberately uses the AND form (see §How it works under the hood, "Subtle trap").

    </details>

4. **Your teammate says kind ignores NetworkPolicy, so they want to swap kindnet for Calico before trusting the policies. What do you tell them, and what check proves the policies are enforced?**
    <details><summary>Show answer</summary>

    kind has enforced NetworkPolicy since v0.24.0, through kindnet's kube-network-policies engine, so the swap is unnecessary. The check is a denied request from a labelled probe (step 2). The engine's start line is not enough: kindnetd only logs a failed engine start and keeps running, and its packet hook fails open, so a Running kindnetd can enforce nothing (see step 0 and §How it works under the hood).

    </details>

5. **Hands-on extension: after step 3 of the hands-on, with `60-networkpolicy.yaml` applied, run a probe Pod labeled `app=storefront` and curl `catalog`. Now manually delete only `allow-storefront-egress`. What changes, and what does this prove about both-ends rules?**
    <details><summary>What you should see</summary>

    With the egress allow present, the call succeeds; once removed, it times out, even though `allow-storefront-to-apis` (the *ingress* rule on catalog) is still in place. This proves the both-ends rule: under default-deny egress, the *source* needs an explicit egress allow *and* the destination needs an ingress allow. Drop either side and the connection fails (see §How it works under the hood, "Direction-scoped (both-ends)").

    </details>

6. **A namespace owner's NetworkPolicy allows a flow, and the flow is still dropped. Name two places to look.**
    <details><summary>Show answer</summary>

    First, an Admin-tier ClusterNetworkPolicy with a Deny for that flow. List
    them with `kubectl get clusternetworkpolicy`. Step 6b shows this: the
    NetworkPolicy allowed the client, and the Admin Deny dropped it. Deleting
    the CNP restored the flow, and the NetworkPolicy never changed. Second, the
    other end of the connection. If the source is under a default-deny egress,
    it needs its own egress allow (see "Direction-scoped (both-ends)" above).
    The agent's log (6g) names the evaluator for the denies it logs, which
    separates a CNP drop from the rest.

    </details>

7. **What is the difference between an Admin Pass and an Admin Accept?**
    <details><summary>Show answer</summary>

    A Pass (6c) skips the rest of the Admin tier and hands the decision to the
    NetworkPolicy, which can still drop the flow. In 6c the NetworkPolicy
    allowed nobody, and the Pass did not let the client through. An Accept (6e)
    allows the flow and ends evaluation before the NetworkPolicy. On the lab
    cluster, the Accept let a flow past a Baseline Deny but did not lift a
    NetworkPolicy drop. kindnet, a second enforcer that knows nothing of the
    API, probably made that drop, and the lab cannot show which enforcer did.
    Deleting the NetworkPolicy let the same Accept through.

    </details>

8. **Your cluster's CNI enforces NetworkPolicy, but a ClusterNetworkPolicy you wrote seems to do nothing. How do you find out whether it is enforced?**
    <details><summary>Show answer</summary>

    Like a NetworkPolicy (see "Enforcement is the CNI's job" above), the API
    server only stores a ClusterNetworkPolicy, so the object can exist and do
    nothing. Check that the CRD is served with the bundle and version that you
    expect, with the jsonpath in the Quick Reference. Then check that the agent
    runs and that its rollout finished. Last, test with a request that the CNP
    should drop, from a labelled probe, as in 6b. The request should time out
    with exit 28, and the agent's log should name the Admin or Baseline
    evaluator. If the request that the Deny names still gets through, the CNP
    is not being enforced.

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.24: _Network Segmentation_**:
  the default-deny/whitelist pattern and why segmentation is a core control.
- **Rosso et al., _Production Kubernetes_, ch.5: "Pod Networking"** (policy
  enforcement by the CNI) and **Lukša, _Kubernetes in Action_ 2e, ch.11**
  (securing the Pod network).
- Official: <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
  ("Network Policies") and
  <https://kubernetes.io/docs/tasks/administer-cluster/declare-network-policy/>
  (declaring policy; note the CNI-must-support caveat).
- kind v0.24.0 release, which added network policy support:
  <https://github.com/kubernetes-sigs/kind/releases/tag/v0.24.0>
- kindnet network policies:
  <https://kindnet.sigs.k8s.io/docs/user/network-policies/>
- kube-network-policies, the engine kindnet runs:
  <https://github.com/kubernetes-sigs/kube-network-policies>
- **Network Policy API, the project site and its API overview:**
  <https://network-policy-api.sigs.k8s.io/> and
  <https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/v0.2.1/site-src/api-overview.md>
- **Releases:**
  <https://github.com/kubernetes-sigs/network-policy-api/releases>, and the
  v0.2.0 release note for ANP and BANP becoming ClusterNetworkPolicy:
  <https://github.com/kubernetes-sigs/network-policy-api/releases/tag/v0.2.0>
- **Implementations of ClusterNetworkPolicy:**
  <https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/v0.2.1/site-src/implementations.md>
- **kube-network-policies, the admin-network-policy concept page:**
  <https://raw.githubusercontent.com/kubernetes-sigs/kube-network-policies/v1.1.3/site/content/docs/concepts/admin-network-policy.md>
- **Cilium, DNS and FQDN policies:**
  <https://docs.cilium.io/en/stable/security/dns/>
- **Calico, domain-based policy (Enterprise and Cloud):**
  <https://docs.tigera.io/security/domain-based-policy>
