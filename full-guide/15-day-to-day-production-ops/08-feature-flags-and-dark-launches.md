# 15.08: Feature flags and dark launches

> A **feature flag** separates **deploy** from **release**: the new code runs
> in production switched off, and a change to a flag, not a new image, decides
> who gets it. This chapter runs that on kind with one small service, the
> **OpenFeature** SDK and **flagd**, and breaks it on purpose: a slow flag
> change, a flag service that is down, a bad value, a broken file, a kill
> switch that switches itself back on. It then checks flags in a build and
> removes one in the safe order.

**Estimated time:** ~35 min read · ~35 min hands-on (the lab is scripted)

**Tier:** A (kind). Run it only against clusters you own.

**Prerequisites:** [Part 15 ch.07](./07-rollback-playbook.md): rollback, the
other way to undo a release ·
[Part 15 ch.06](./06-progressive-delivery-in-production.md):
canaries, which flags complement and do not replace ·
[Part 07 ch.05](../07-delivery/05-progressive-delivery.md): progressive
delivery

**You'll know after this:**

- ship code switched off, then turn it on for one tenant or a share of users
  who stay the same
- say how long a flag change takes to arrive, and where that time goes
- predict what users get when the flag service or the flag file is broken
- choose a code default for each flag, a kill switch included
- compare switching a flag off with a rollout undo, from measured times
- fail a build on an ownerless, expired, missing or unused flag, and remove a
  flag in the right order

<!-- tags: feature-flags, day-2, app-cicd, gitops, observability -->

## Why this exists

[Part 15 ch.07](07-rollback-playbook.md) covers the case where deploy and
release are **the same act**: the binary lands, the new behaviour is on, and if
it is bad you roll back. Some changes have to go that way, a security patch for
one. It has three costs:

1. **Every user of the new version meets its bugs** until the old one is back.
   A canary makes the group smaller and does not change which act turns the
   behaviour on.
2. **The launch is tied to the deploy window.** "Ship the code" and "turn the
   feature on" cannot be scheduled apart.
3. **Undoing one change undoes the release.** A rollback takes back everything
   that shipped in the same image.

A flag changes that shape. The code ships **dark**: it is in the image and no
request reaches it. The release is a change to data, made when you choose, and
undone without touching the other changes in the image.

It also adds a part that can fail. On 2025-06-12 Google Cloud had an outage in
which a new code path "did not have appropriate error handling nor was it
feature flag protected" ([incident report][gcp]). The same change had a
"red-button" to turn the path off, and the report's commitments include that
changes to critical binaries be "feature flag protected and disabled by
default". That is the case for flags. The case for care is that the flag system
is now a dependency of every request that asks it something.

## Mental model

**A flag is a runtime question with a default.** The code asks "is this on for
this request?", a provider answers from rules that can change without a deploy,
and if it cannot answer, the code gets the default it passed in. The
OpenFeature specification requires that: an evaluation returns the caller's
default on abnormal execution and does not throw ([spec][ofspec]).

So a broken flag system does not show up as failed requests. It shows up as
**every user silently getting the default**. Most of this chapter follows from
that sentence.

- **Flag or config.** A **config** value is what a program needs in order to
  run: an address, a pool size. It changes with a deploy or a restart. A
  **flag** chooses behaviour while the program runs. Make something a flag if
  you expect to change it in production without a deploy, if it differs per
  tenant or user, or if you want to switch it off in an incident. A database
  hostname is none of those.
- **Four uses.**

    | Use | What the flag does | How long it lives |
    |---|---|---|
    | Dark launch | off, then on for a growing group | until the rollout ends |
    | Canary by cohort | new path for internal, beta or one tenant | one release |
    | A/B experiment | splits users between variants to compare | a set period |
    | Kill switch | on by default, turned off when it hurts | as long as the feature |

- **Targeting.** Per user ("these ids"), per tenant ("everyone in acme") or per
  percentage. A percentage is a **hash** of something stable, so the same user
  gets the same answer on every request and on every replica. Step 2 shows what
  happens when the hashed value is not stable.
- **The default is a decision.** For a new code path it is "off": losing the
  flags must not expose untested code. For a kill switch it is usually "on":
  losing the flags must not switch the product off. For an experiment it is
  the control variant. No default is safe in every failure, and step 4 shows a
  kill switch undone by an outage.
- **Flags are not authorization.** A flag picks between code paths the caller
  may already use. Whether the caller may act stays a server-side check with
  its own tests.
- **Providers.** The code talks to the **OpenFeature** SDK, and a **provider**
  plugs a flag system in behind it. OpenFeature is a CNCF Incubating project
  ([CNCF][cncf]). The cost is that vendor features outside the OpenFeature
  API need the vendor's own SDK.

    | Provider | Who runs it | Where flag data lives |
    |---|---|---|
    | **flagd** | you, one stateless process | a file or another source you give it |
    | **Flagsmith** | you, API, frontend and Postgres | your cluster |
    | **Unleash** | you, server and Postgres | your cluster |
    | **LaunchDarkly** | the vendor | the region the vendor offers you |

    The Bookstore Platform names **Flagsmith**, for data residency and a UI that
    people who do not write YAML can use. This lab uses **flagd** because it
    needs no database and no server beyond one container, which fits a laptop.
    The SDK calls in the code are the same for both. The provider setup, the
    failure behaviour and the delivery delay are not, so measure them again for
    yours.

Flags also **accumulate**. A flag goes from "rolling out" to "on for everyone"
to "should be removed", and tends to stop at the second. Each one left behind
is a branch that must still be read and tested. The rule here: every flag has an
**owner**, a **purpose** and a **removal date**, a build fails when the date has
passed (step 8), and a finished rollout is removed within 30 days.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| Whoever edits flags changes production behaviour | Flags in Git and reviewed; RBAC on one ConfigMap (step 1b); audit log | [05.01][c0501] |
| A flag used as an access check | Authorization stays in server code; flags only pick paths | [05.01][c0501] |
| Personal data sent to a flag system as targeting context | Opaque user id, tenant and request id only | [15.05][c1505] |
| Flag names and rules visible to end users | Evaluate on the server; treat anything sent to a browser as public | |
| Any Pod reads or feeds the flag service | Default-deny NetworkPolicy with named allows | [02.06][c0206] |
| A provider key leaks (hosted or Flagsmith) | ExternalSecret and a secret reference, never a literal | [15.05][c1505] |
| A flag nobody owns keeps a dead branch alive | Owner and removal date, checked by a build (step 8) | [15.09][c1509] |

## Diagrams

### Diagram A: deploy and release (Mermaid)

```mermaid
flowchart TB
    subgraph without["Without flags"]
      d1["Deploy v2"] --> r1["Released to all<br/>deploy is the release"]
    end
    subgraph with["With flags"]
      d2["Deploy v2<br/>flag off, new path dark"] --> t["One tenant"]
      t --> p5["5 percent of users"]
      p5 --> p25["25 percent"]
      p25 --> all["Everyone"]
      all --> rm["Remove the flag"]
    end
```

### Diagram B: how a change reaches a request (Mermaid)

```mermaid
sequenceDiagram
    participant git as Git and CI
    participant api as API server
    participant kubelet as kubelet
    participant flagd as flagd Pod
    participant app as books Pod
    git->>api: apply the flags ConfigMap
    kubelet->>api: next sync of the flagd Pod
    kubelet->>flagd: new file in the volume
    flagd->>app: new rules on the sync stream
    app->>app: next request evaluates them
```

### Diagram C: undoing a bad change (Mermaid)

```mermaid
flowchart TD
    sym["Users see errors"] --> flag{"Is the bad path<br/>behind a flag?"}
    flag -->|"yes"| off["Switch the flag off<br/>then hurry the delivery"]
    flag -->|"no"| rb{"Did a deploy<br/>just land?"}
    rb -->|"yes"| undo["Roll back<br/>see 15.07"]
    rb -->|"no"| inc["Incident process<br/>see 15.10"]
    off --> fix["Fix forward"]
    undo --> fix
```

## Hands-on with the Bookstore Platform

**Run it with its script.** The blocks below show what
[labs/15-08.sh][script] runs, so do not paste them as they stand. From the
repository root, with a kind cluster as your current context:

```bash
bash full-guide/examples/security-lab/labs/15-08.sh
```

It needs `docker`, `kind`, `kubectl`, `jq`, `curl` and `python3`, downloads Go
and `promtool` at pinned releases and checks their SHA-256, builds two local
images, uses the namespace `p15-08-flags` and removes it on exit. It refuses a
remote Docker engine and any context that does not start with `kind-`.
`LAB_ONLY="3 4"` runs the set-up and those steps only.

In the output, `probe` is the lab's client, run inside the cluster
(`kubectl exec deploy/driver -- flags probe`), `k` is
`kubectl -n p15-08-flags`, and `same_for`, `errors_metric`, `ready` and `lint`
are short functions in the script. The blocks come from the
[recorded transcript][transcript] of one [run][run] on a GitHub-hosted runner.
A line `# ...` marks lines left out. Compare times only within that run.

### Lab header

- **Kubernetes v1.37.0** on kind v0.33.0, one node; kubectl v1.37.2.
- **flagd v0.20.0** ([release][flagdrel]), pinned by digest.
- **OpenFeature Go SDK 1.21.0** ([release][sdkrel]) with the **flagd provider
  0.8.2** ([source][prov]).
- **Go 1.26.12**, distroless `static-debian12` runtime; **promtool 3.17.0**.
- Runner: 4 vCPU, about 16 GiB. The lab step took 31 minutes in the recorded
  run. It was not recorded on a laptop or on arm64.

The footprint with the lab deployed:

<!-- gate: output -->
```text
bookstore-control-plane 724.9MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=90
full avg10=0.00 avg60=0.00 avg300=0.00 total=79
```

**What did not work the first time.**

- A Service named `flagd` makes Kubernetes inject
  `FLAGD_PORT=tcp://...` into every Pod of the namespace
  ([service links][svclinks]). flagd reads that variable as its own port and
  exited with `invalid port value for 'port'` ([run][run-links]). The
  manifests set `enableServiceLinks: false`.
- A rollout of the service without a `preStop` pause left 1000 of 1000
  requests unreachable right after `rollout status` returned
  ([run][run-prestop]).

### The program and its manifests

The service is a Go module in [`examples/services/flags/`][src]: a book search
with two engines in one binary. The old one matches the query as one substring.
The new one matches each word in any order, and has a deliberate fault: a query
with a digit in it fails. All flag reads are in [`rollout.go`][rollout]:

```go
// Engine picks the engine for one request. The default is false: a flag that
// cannot be read never exposes the new code.
func (f *Flags) Engine(ctx context.Context, r Request) Engine {
	if f.client.Boolean(ctx, FlagNewEngine, false, r.evaluation()) {
		return New
	}
	return Old
}
```

`SearchEnabled` is the **kill switch**. Its default is `true`. The evaluation
context carries an opaque user id, the tenant and the request id, and nothing
else. A hook counts every evaluation as
`feature_flag_evaluations_total{flag,variant,reason,error_code}`
([`server.go`][server]). The application has to count: with the in-process
provider the evaluation happens inside it, and flagd's own impression metrics
cover only what flagd evaluates ([monitoring][flagdmon]).

The namespace enforces `restricted`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p15-08-flags
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

flagd reads one file from a mounted ConfigMap and serves it on several ports:
8013 (evaluation), 8014 (health and metrics), 8015 (sync) and 8016 (OFREP, the
OpenFeature HTTP protocol).

```yaml
apiVersion: v1
kind: Service
metadata: { name: flagd, namespace: p15-08-flags }
spec:
  selector: { app.kubernetes.io/name: flagd }
  ports:
    - { name: eval, port: 8013 }
    - { name: management, port: 8014 }
    - { name: sync, port: 8015 }
    - { name: ofrep, port: 8016 }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: flagd, namespace: p15-08-flags }
spec:
  replicas: 1
  selector: { matchLabels: { app.kubernetes.io/name: flagd } }
  template:
    metadata:
      labels: { app.kubernetes.io/name: flagd, app.kubernetes.io/part-of: flag-service, role: flagd }
    spec:
      automountServiceAccountToken: false
      # Without this, a Service named flagd gives every Pod in the namespace
      # FLAGD_PORT=tcp://..., and flagd reads FLAGD_PORT as its own port.
      enableServiceLinks: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: flagd
          # flagd v0.20.0
          image: ghcr.io/open-feature/flagd:v0.20.0@sha256:be9182385b650dbfed23502de60c3d6f0081cfa982ec0b25b59e82b13e7bcf61
          args: ["start", "--uri", "file:/etc/flagd/flags.json", "--ofrep-port", "8016"]
          ports: [{ containerPort: 8013 }, { containerPort: 8014 }, { containerPort: 8015 }, { containerPort: 8016 }]
          # Not ready until it has read a flag file it accepts. Step 5 shows why
          # this line matters.
          readinessProbe:
            httpGet: { path: /readyz, port: 8014 }
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 20m, memory: 32Mi }
            limits: { memory: 128Mi }
          volumeMounts:
            - { name: flags, mountPath: /etc/flagd, readOnly: true }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: flags
          configMap: { name: flags }
        - name: tmp
          emptyDir: {}
```

The service starts with the **in-process** resolver: it receives the whole flag
set over the sync stream and evaluates it itself. The other resolver, **rpc**,
asks flagd for each answer ([provider README][provreadme]). Step 4 compares
them. The lab derives the variants from this one manifest by changing its name
and environment.

```yaml
apiVersion: v1
kind: Service
metadata: { name: books, namespace: p15-08-flags }
spec:
  selector: { app.kubernetes.io/name: books }
  ports: [{ port: 8080 }]
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: books, namespace: p15-08-flags }
spec:
  replicas: 1
  selector: { matchLabels: { app.kubernetes.io/name: books } }
  template:
    metadata:
      labels: { app.kubernetes.io/name: books, role: app }
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: app
          image: p15-08/flags:v1 # built by the lab and loaded into kind
          imagePullPolicy: Never
          args: ["serve"]
          # Keep serving while the Service stops sending here.
          lifecycle:
            preStop:
              sleep: { seconds: 3 }
          env:
            - { name: FLAGD_RESOLVER, value: "in-process" }
            - { name: FLAGD_HOST, value: "flagd" }
            - { name: FLAGD_PORT, value: "8015" }
            # more
          ports: [{ containerPort: 8080 }]
          readinessProbe:
            tcpSocket: { port: 8080 }
            periodSeconds: 1
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          resources:
            requests: { cpu: 20m, memory: 32Mi }
            limits: { memory: 128Mi }
          volumeMounts:
            - { name: tmp, mountPath: /tmp }
      volumes:
        - name: tmp
          emptyDir: {}
```

Nothing may talk to anything without a policy. This matters for a flag service:
the sync port hands the whole rule set, tenant names included, to whoever
connects, and this lab configures no TLS or authentication on it. A
NetworkPolicy allows only what it names, and needs a network plugin that
enforces it ([NetworkPolicy][netpol]).

```yaml
# Nothing talks to anything unless a policy below says so.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: p15-08-flags }
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: dns, namespace: p15-08-flags }
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }
          podSelector: { matchLabels: { k8s-app: kube-dns } }
      ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
---
# The service may reach flagd (8013 evaluation, 8015 sync) and nothing else, and
# only the driver may call it.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: app, namespace: p15-08-flags }
spec:
  podSelector: { matchLabels: { role: app } }
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from: [{ podSelector: { matchLabels: { role: driver } } }]
      ports: [{ port: 8080 }]
  egress:
    - to: [{ podSelector: { matchLabels: { role: flagd } } }]
      ports: [{ port: 8013 }, { port: 8015 }]
---
# flagd calls nobody. The driver reads its management (8014) and OFREP (8016) ports.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: flagd, namespace: p15-08-flags }
spec:
  podSelector: { matchLabels: { role: flagd } }
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from: [{ podSelector: { matchLabels: { role: app } } }]
      ports: [{ port: 8013 }, { port: 8015 }]
    - from: [{ podSelector: { matchLabels: { role: driver } } }]
      ports: [{ port: 8014 }, { port: 8016 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: driver, namespace: p15-08-flags }
spec:
  podSelector: { matchLabels: { role: driver } }
  policyTypes: ["Egress"]
  egress:
    - to: [{ podSelector: { matchLabels: { role: app } } }]
      ports: [{ port: 8080 }]
    - to: [{ podSelector: { matchLabels: { role: flagd } } }]
      ports: [{ port: 8014 }, { port: 8016 }]
```

The `driver` Deployment that runs the client is in
[`k8s/driver.yaml`][driver].

### Step 1: ship it switched off

**Prediction:** the new engine is in the binary and no request reaches it.

<!-- gate: output -->
```text
$ cat "$SRC/flags.json"
{
  "$schema": "https://flagd.dev/schema/v0/flags.json",
  "flags": {
    "search-new-engine": {
      "state": "ENABLED",
      "variants": { "on": true, "off": false },
      "defaultVariant": "off",
      "metadata": {
        "owner": "team-search",
        "purpose": "Roll out the indexed search engine in place of the substring scan.",
        "remove_by": "2027-03-31"
      }
    },
    "search-enabled": {
      "state": "ENABLED",
      "variants": { "on": true, "off": false },
      "defaultVariant": "on",
      "metadata": {
        "owner": "team-search",
        "purpose": "Kill switch: turn book search off when it harms the rest of the shop.",
        "remove_by": "2027-12-31"
      }
    }
  }
}

$ probe count -users 1000
users=1000 old=1000

$ probe metrics -url http://books:8080 | grep evaluations
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="STATIC",variant="on"} 1000
feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="STATIC",variant="off"} 1000
```

1,000 users, all on the old engine. The flag's `metadata` is where owner,
purpose and removal date live, and flagd returns it with each evaluation
([flag definitions][flagdef]).

#### Step 1b: who may change a flag

Whoever can write this ConfigMap can change what runs in production, with no
image, no rollout and no admission check on the code. So the right is narrow:

<!-- gate: output -->
```text
$ cat "$K8S/flag-editor-rbac.yaml"
kubectl apply -f "$K8S/flag-editor-rbac.yaml"
apiVersion: v1
kind: ServiceAccount
metadata: { name: flag-editor, namespace: p15-08-flags }
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: flag-editor, namespace: p15-08-flags }
rules:
  # One ConfigMap by name. No create, no list, no other object.
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["flags"]
    verbs: ["get", "update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: flag-editor, namespace: p15-08-flags }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: flag-editor }
subjects: [{ kind: ServiceAccount, name: flag-editor, namespace: p15-08-flags }]
serviceaccount/flag-editor created
role.rbac.authorization.k8s.io/flag-editor created
rolebinding.rbac.authorization.k8s.io/flag-editor created

$ for who in flag-editor default; do printf '%s may patch configmap/flags: ' "$who"; k auth can-i patch configmap/flags --as="system:serviceaccount:$NS:$who"; done
flag-editor may patch configmap/flags: yes
default may patch configmap/flags: no

$ printf 'flag-editor may patch another ConfigMap: '; k auth can-i patch configmap/other --as="system:serviceaccount:$NS:flag-editor"
flag-editor may patch another ConfigMap: no
```

`resourceNames` limits `get`, `update` and `patch` to one object. It cannot
limit `create` ([RBAC][rbac]), so the Role grants none. In production, people
change flags through a **pull request** to the file, a pipeline applies it, and
only the pipeline's identity holds this Role. The API server's audit log
records who changed an object ([audit][audit]). The lab did not configure it.

### Step 2: one tenant, then a percentage

**Prediction:** a tenant rule moves one tenant. A 5 percent rule moves about 500
of 10,000 users, and each stays where it landed.

<!-- gate: output -->
```text
$ jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 1000 -tenant acme
probe count -users 1000 -tenant globex
{"if":[{"==":[{"var":"tenant"},"acme"]},"on","off"]}
users=1000 new=1000
users=1000 old=1000
```

Now 5 percent. `fractional` is flagd's percentage operator
([reference][frac]).

<!-- gate: output -->
```text
$ jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 10000
probe count -users 10000 -list > five.txt; wc -l < five.txt
{"fractional":[["on",5],["off",95]]}
users=10000 old=9474 new=526
526

$ probe same -user user-00035 -n 12
probe same -user user-00000 -n 12
user-00035, 12 requests: new new new new new new new new new new new new
user-00000, 12 requests: old old old old old old old old old old old old
```

526 of 10,000, not 500: it is a hash, not a quota. The user who was in got the
new engine 12 times out of 12, and the user who was out got the old one 12
times.

#### Step 2c: broken on purpose, bucketing by request id

<!-- gate: output -->
```text
$ jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 10000
probe same -user user-00035 -n 100
{"fractional":[{"var":"requestId"},["on",5],["off",95]]}
users=10000 old=9503 new=497
user-00035, 100 requests: old old old old old old old old old old old old old old old new old old old old old old old old old old new old new old old old old new old old old old old old old old old old old old old old old new new old old old old old old old new new old old old old old old old old old old old old old old old old old old new old old old old old old old old old old old old old old old old old old old old new
```

The totals still look right: 497 of 10,000. The same user now flips between
engines. A dashboard of proportions would not show this. Hash something that
stays the same for the person: a user id, or a tenant id if a whole company
must see one behaviour.

#### Step 2d: from 5 to 25 percent

<!-- gate: output -->
```text
$ probe count -users 10000 -list > quarter.txt; wc -l < quarter.txt
printf 'in at 5 percent and not at 25: '; comm -23 five.txt quarter.txt | wc -l
2551
in at 5 percent and not at 25: 0
```

Nobody who had the new engine at 5 percent lost it at 25. With no explicit
expression flagd hashes the flag key with the targeting key (murmur3)
([reference][frac]). That page warns that changing weights moves users between
variants. In this case, where the first-listed variant grew and the order
stayed, nobody who was in moved: measured here, and explained by the ordered
ranges in [`distributeValue`][fracsrc].

#### Step 2e: broken on purpose, the variants swapped

<!-- gate: output -->
```text
$ probe count -users 10000 -list > swapped.txt; wc -l < swapped.txt
printf 'in at 5 percent and still in: '; comm -12 five.txt swapped.txt | wc -l
2450
in at 5 percent and still in: 0
```

Still 25 percent, written as `off` 75 then `on` 25, and **none** of the first
group is left in. The buckets are laid out in the order of the variants. A
reorder in a tidy-up pull request moves users. So can an upgrade: flagd changed
its hashing in v0.18.0, and its documentation says to upgrade flagd and all
providers together ([reference][frac], [changelog][corelog]).

### Step 3: how long a change takes

**Prediction:** up to about two minutes, mostly in the kubelet. Kubernetes
documents that a mounted ConfigMap can lag by the kubelet's sync period plus
its ConfigMap cache time, one minute each by default
([ConfigMap updates][cmupdate]).

<!-- gate: output -->
```text
run 1: file changed in the flagd Pod after 35.4s, SDK had the new rules after 35.4s, first new answer after 35.4s
run 2: file changed in the flagd Pod after 28.9s, SDK had the new rules after 28.9s, first old answer after 28.9s
run 3: file changed in the flagd Pod after 25.7s, SDK had the new rules after 25.8s, first new answer after 25.8s
run 4: file changed in the flagd Pod after 49.7s, SDK had the new rules after 49.7s, first old answer after 49.8s
run 5: file changed in the flagd Pod after 71.8s, SDK had the new rules after 71.8s, first new answer after 71.9s
```

Five runs, 25.8 to 71.9 s from `kubectl apply` to the first changed answer.
The middle two columns show where it goes: the file reaches the flagd Pod after
almost all of that time, and the SDK has the rules within a tenth of a second
of the file. **The delay is the volume refresh.**

The same documentation page says an annotation change on the Pod triggers an
immediate refresh. So right after the apply, annotate the flagd Pod:

<!-- gate: output -->
```text
run 1: file changed in the flagd Pod after 0.4s, SDK had the new rules after 0.4s, first old answer after 0.5s
run 2: file changed in the flagd Pod after 0.3s, SDK had the new rules after 0.3s, first new answer after 0.4s
run 3: file changed in the flagd Pod after 0.4s, SDK had the new rules after 0.4s, first old answer after 0.5s
```

0.4 to 0.5 s in three runs. The annotation needs a right that the flag editor
Role does not have. `patch` on Pods can also change a running Pod's image ([Pod
updates][podupdate]), so give it to the pipeline, in the flag service's own
namespace, and not to every flag editor.

#### Step 3c: broken on purpose, a subPath mount

A second flagd mounts the same file with `subPath`:

<!-- gate: output -->
```text
Git and the ConfigMap are at revision 18.
{"value":true,"key":"search-new-engine","reason":"TARGETING_MATCH","variant":"on","metadata":{"owner":"team-search","purpose":"Roll out the indexed search engine in place of the substring scan.","remove_by":"2027-03-31","revision":"18"}}
{"value":false,"key":"search-new-engine","reason":"STATIC","variant":"off","metadata":{"owner":"team-search","purpose":"Roll out the indexed search engine in place of the substring scan.","remove_by":"2027-03-31","revision":"1"}}
```

The normal flagd is at revision 18. The `subPath` one still serves revision 1,
the file it started with, and it stays healthy while doing it. A `subPath`
ConfigMap mount receives no updates ([ConfigMaps][cm]). Mount the directory.

These times are for a ConfigMap read by one flagd. A GitOps tool adds its own
sync delay before the apply, which was not measured. A provider that polls adds
its polling interval.

### Step 4: the flag service is down

**Prediction:** running Pods keep their last values, and new Pods get the code
defaults. The first half turns out to depend on the resolver.

The flag service is a dependency with its own outages. PostHog's flag
evaluation service failed repeatedly between 21 and 30 October 2025, mostly
from node CPU pressure ([post-mortem][posthog]).

#### Step 4a: down while the service runs

The new engine is on for everyone. `books` is in-process and `books-rpc` uses
the rpc resolver. Scale flagd to zero:

<!-- gate: output -->
```text
$ same_for books books-rpc
k scale deploy/flagd --replicas=0
sleep 20
same_for books books-rpc
books:         user-00001, 6 requests: new new new new new new
books-rpc:     user-00001, 6 requests: new new new new new new
deployment.apps/flagd scaled
books:         user-00001, 6 requests: new new new new new new
books-rpc:     user-00001, 6 requests: old old old old old old

$ probe metrics -url http://books-rpc:8080 | grep evaluations
k logs deploy/books-rpc | grep 'flags:'
k logs deploy/books | grep 'flags:' | tail -3
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="CACHED",variant="on"} 5
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="STATIC",variant="on"} 1
feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="TARGETING_MATCH",variant="on"} 6
feature_flag_evaluations_total{error_code="GENERAL",flag="search-enabled",reason="ERROR",variant=""} 6
feature_flag_evaluations_total{error_code="GENERAL",flag="search-new-engine",reason="ERROR",variant=""} 6
2027/01/01 22:36:15.013286 flags: PROVIDER_ERROR Provider initialization failed: provider initialization deadline exceeded (500ms) []
2027/01/01 22:36:15.535745 flags: PROVIDER_READY  []
2027/01/01 22:36:17.565394 flags: PROVIDER_STALE connection error []
2027/01/01 22:36:27.566327 flags: PROVIDER_ERROR grace period expired []
2027/01/01 22:36:17.566493 flags: PROVIDER_STALE connection error []
2027/01/01 22:36:27.567182 flags: PROVIDER_ERROR provider error []
2027/01/01 22:36:42.568253 flags: PROVIDER_STALE connection error []
```

The metrics and the first four log lines are `books-rpc`; the last three are
`books`. The first log line, the 500 ms `PROVIDER_ERROR`, is from the healthy
start of that Pod, not from this outage: its connection to flagd was ready
half a second later.

`books` did not change. It holds the rules it received: after the disconnect it
reports `STALE`, then `ERROR`, and keeps evaluating them
([in-process service][provinproc]). `books-rpc` fell back to the code default,
**the old engine**, with `reason="ERROR"` for both flags. The rpc resolver
caches only answers whose reason is `STATIC`, and clears that cache when a
10 second grace period after a disconnect ends ([rpc service][provrpc]). The
targeted flag was never cacheable, and the other lost its cache.

#### Step 4b: the program starts while it is down

Three Deployments restart or start now. `books` starts serving at once and
takes the flags when they arrive. `books-startup` **waits for its flags** before
it listens. `books-kill` has the kill switch's default set to `false`.

<!-- gate: output -->
```text
$ k rollout restart deploy/books >/dev/null; ready books books-kill
sleep 25
k get pods -l 'app.kubernetes.io/name in (books,books-startup,books-kill)'
NAME                             READY   STATUS             RESTARTS      AGE
books-5869b8588f-vj2bs           1/1     Running            0             26s
books-kill-6fb8fb95d-xf95k       1/1     Running            0             26s
books-startup-748db464b5-5zqj7   0/1     CrashLoopBackOff   2 (13s ago)   26s

$ k logs deploy/books-startup --previous 2>/dev/null | grep -v '^[{[:space:]]' | tail -3
2027/01/01 22:36:57.183674 flags: PROVIDER_ERROR Provider initialization failed: provider initialization deadline exceeded (500ms) []
2027/01/01 22:36:57.183770 flag provider: failed to initialize default provider "flagd": provider initialization deadline exceeded (500ms)

$ same_for books books-kill
probe metrics -url http://books:8080 | grep evaluations
books:         user-00001, 6 requests: old old old old old old
books-kill:    user-00001, 6 requests: off off off off off off
feature_flag_evaluations_total{error_code="FLAG_NOT_FOUND",flag="search-enabled",reason="ERROR",variant=""} 6
feature_flag_evaluations_total{error_code="FLAG_NOT_FOUND",flag="search-new-engine",reason="ERROR",variant=""} 6
```

- `books-startup` crash-loops: the wait gives up after 500 ms and the program
  exits. **The flag service can now take the product down.** Every restart,
  scale-up and node drain during the outage loses a Pod. How long to wait on a
  dependency is the subject of
  [20.01][c2001].
- `books` serves, on the old engine. Users who had the new one lost it: this
  Pod never received the rules.
- `books-kill` answers `off`. A kill switch whose default is "off" switches
  search off because the **flag** service is down.

The error code in this Pod is `FLAG_NOT_FOUND`, so do not look only for a
"provider down" code.

#### Step 4c: it comes back

<!-- gate: output -->
```text
books answered from the new engine again 2.1s after flagd was scaled up
```

No restart was needed. The provider reconnected on its own.

#### Step 4d: a kill switch, then an outage

Search is now switched **off** by its kill switch, both services agree, and
flagd goes away.

<!-- gate: output -->
```text
$ same_for books books-rpc
k scale deploy/flagd --replicas=0
sleep 25
same_for books books-rpc
k get pods -l app.kubernetes.io/name=flagd
sleep 60
same_for books books-rpc
books:         user-00001, 6 requests: off off off off off off
books-rpc:     user-00001, 6 requests: off off off off off off
deployment.apps/flagd scaled
books:         user-00001, 6 requests: off off off off off off
books-rpc:     user-00001, 6 requests: old old old old old old
No resources found in p15-08-flags namespace.
books:         user-00001, 6 requests: off off off off off off
books-rpc:     user-00001, 6 requests: old old old old old old

$ k logs deploy/books-rpc | grep 'flags:'
probe metrics -url http://books-rpc:8080 | grep 'evaluations.*search-enabled'
2027/01/01 22:37:15.758827 flags: PROVIDER_ERROR Provider initialization failed: provider initialization deadline exceeded (500ms) []
2027/01/01 22:37:16.270739 flags: PROVIDER_READY  []
2027/01/01 22:37:23.993427 flags: PROVIDER_STALE connection error []
2027/01/01 22:37:33.991651 flags: PROVIDER_ERROR grace period expired []
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="CACHED",variant="off"} 6
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="STATIC",variant="off"} 1
feature_flag_evaluations_total{error_code="GENERAL",flag="search-enabled",reason="ERROR",variant=""} 12
```

`books` stayed off. `books-rpc` **switched search back on**: its cached `off`
was cleared, the evaluation failed, and the code default of the kill switch is
`true`. A second fault undid an incident mitigation. No request failed; only
the evaluation error metric and the provider's own log lines record it.

This is not a stable behaviour. In two earlier runs of the same step, the rpc
service still answered from its cached `off` after 25 and 85 seconds and
logged no disconnect (runs [2][run-k2], [3][run-k3]). An earlier version of
the step, on a connection that had already been through one outage, did the
same after 20 seconds ([run][run-k1]). Why the provider sometimes does not
notice was not established. Do not rely on either outcome.

What to take from step 4:

- Prefer **in-process** evaluation when a value must survive an outage.
- Do not make startup wait for flags. Start, serve the defaults and take the
  rules when they arrive.
- An in-process Pod that starts during an outage still has only defaults, so a
  killed feature runs in it. If it must never run again, take it out with a
  release after the switch.
- A default that fails open keeps the product up and can undo a kill. One that
  fails closed does the reverse. Choose per flag, and write down why.
- A new Pod is Ready when its port opens, which can be before its flags arrive,
  even with flagd healthy. Its first requests get the code defaults, so a killed
  feature can run briefly in every rollout. Where that matters, hold readiness
  (not the process) until the first flag set arrives, with a time limit. This
  lab did not measure the window.

### Step 5: bad values and a broken file

**Prediction:** a wrong value gives the default and an error reason. A broken
file is the question.

#### Step 5a and 5b: a wrong type, a missing variant

First the variants become the strings `"yes"` and `"no"`, then a rule returns a
variant named `onn`.

<!-- gate: output -->
```text
$ probe same
errors_metric
user-00001, 12 requests: old old old old old old old old old old old old
feature_flag_evaluations_total{error_code="TYPE_MISMATCH",flag="search-new-engine",reason="ERROR",variant="on"} 12

revert applied; first answer from the new engine after 38.3s
# ...
$ probe same
errors_metric
user-00001, 12 requests: old old old old old old old old old old old old
feature_flag_evaluations_total{error_code="GENERAL",flag="search-new-engine",reason="ERROR",variant=""} 12
feature_flag_evaluations_total{error_code="TYPE_MISMATCH",flag="search-new-engine",reason="ERROR",variant="on"} 389

revert applied; first answer from the new engine after 61.4s
```

Both times every request went to the old engine and succeeded. The only sign is
`reason="ERROR"` with `TYPE_MISMATCH` or `GENERAL`. The 389 in the second block
is the first fault's counter, which only grows, including while its revert was
on the way. The reverts took 38.3 and 61.4 s, because a revert
is one more ConfigMap change.

#### Step 5c: a broken file

<!-- gate: output -->
```text
$ k logs deploy/flagd | grep 'error setting state' | tail -1 | cut -c1-200
probe same
probe metrics -url http://books:8080 | grep -c 'reason="ERROR"'
probe metrics -url http://flagd:8014 | grep -o '^feature_flag_flagd_sync[a-z_]*' | sort -u
k get pods -l app.kubernetes.io/name=flagd
2027-01-01T22:41:55.236Z    error   runtime/runtime.go:141  error setting state: failed to unmarshal JSON string: unexpected EOF    {"component": "runtime"}
user-00001, 12 requests: new new new new new new new new new new new new
0
feature_flag_flagd_sync_client_flag_config_last_received_timestamp_seconds
feature_flag_flagd_sync_client_flag_config_received_total
feature_flag_flagd_sync_server_active_streams
feature_flag_flagd_sync_server_stream_duration_seconds_bucket
feature_flag_flagd_sync_server_stream_duration_seconds_count
feature_flag_flagd_sync_server_stream_duration_seconds_sum
NAME                     READY   STATUS    RESTARTS   AGE
flagd-66f6c98896-7t6j8   1/1     Running   0          2m54s
```

flagd logs one error and **keeps the flags it had**. It rejects a payload it
cannot parse, or one whose `defaultVariant` is not a variant; schema violations
are only warned ([evaluator][flagjson]). So users see nothing, the application
has no error to count, and none of the sync metrics listed is a rejection
counter. The Pod is `Running` and ready. The file in Git and the flags being
served now differ, and the next person to "switch it off" in that file changes
nothing. Parse and check the file before it is applied (step 8), and alert on
the log line.

#### Step 5d and 5e: flagd restarts with the broken file

<!-- gate: output -->
```text
$ k delete pod -l app.kubernetes.io/name=flagd --wait=true
sleep 20
k get pods -l app.kubernetes.io/name=flagd
probe same
pod "flagd-66f6c98896-7t6j8" deleted from p15-08-flags namespace
NAME                     READY   STATUS    RESTARTS   AGE
flagd-66f6c98896-r57vx   0/1     Running   0          22s
user-00001, 12 requests: new new new new new new new new new new new new
```

The new flagd Pod has nothing it accepts, so `/readyz` fails and it stays
`0/1`. The service gets no endpoint for it, and the running `books` Pod keeps
its old rules. Now the same without the readiness probe:

<!-- gate: output -->
```text
$ k patch deploy/flagd --type=json -p '[{"op":"remove","path":"/spec/template/spec/containers/0/readinessProbe"}]'
ready flagd; sleep 20
probe same
errors_metric
deployment.apps/flagd patched
user-00001, 12 requests: old old old old old old old old old old old old
feature_flag_evaluations_total{error_code="FLAG_NOT_FOUND",flag="search-new-engine",reason="ERROR",variant=""} 12

revert applied; first answer from the new engine after 31.4s
```

The empty flagd counted as ready, `books` connected to it and received **no
flags**, and every flag dropped to its code default, here `FLAG_NOT_FOUND`.
Three lines of probe are the difference between "nothing happens" and "every
flag resets". The probe has a price: with one replica, a flagd that cannot load
its file serves nobody, and a Pod that starts then gets defaults (step 4b).

#### Step 5f: the alert

<!-- gate: output -->
```text
$ cat "$SRC/alerts.yaml"
(cd "$SRC" && promtool check rules alerts.yaml && promtool test rules alerts_test.yaml)
groups:
  - name: feature-flags
    rules:
      # A flag that cannot be read gives the code's default without failing any
      # request, so nothing else will say so. A wrong type, a missing variant, a
      # deleted flag and a provider with no flags all end in reason ERROR.
      - alert: FlagEvaluationErrors
        expr: sum by (flag, error_code) (rate(feature_flag_evaluations_total{reason="ERROR"}[5m])) > 0
        for: 2m
        labels:
          severity: ticket
        annotations:
          summary: "{{ $labels.flag }} is answering with the code default ({{ $labels.error_code }})"
Checking alerts.yaml
  SUCCESS: 1 rules found

Processing test file: alerts_test.yaml
  SUCCESS
```

This is the signal for wrong types, missing variants, deleted flags and a
provider with no flags. It is a ticket, not a page: requests are succeeding.
Raise it to a page for a flag where the default itself does harm. It does not
see step 5c. Nor does it see flagd being down while in-process Pods hold old
rules (step 4a): flags are frozen and a kill switch cannot arrive. Alert on
flagd's availability, or export the provider's `STALE` and `ERROR` events as a
metric. Neither was run here. The rule passed `promtool`'s unit test; it was
not seen firing in a live Prometheus.

### Step 6: a fault, then switch off or roll back

**Prediction:** the flag is much faster than a rollback.

Half the users are on the new engine, and some queries contain a number.

<!-- gate: output -->
```text
$ probe load -for 10s
probe metrics -url http://books:8080 | grep -E '^books_search|search-new-engine'
requests=1000 old=494 new=408 new-error=98
books_search_total{engine="new",outcome="error"} 98
books_search_total{engine="new",outcome="ok"} 408
books_search_total{engine="old",outcome="ok"} 494
feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="TARGETING_MATCH",variant="off"} 494
feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="TARGETING_MATCH",variant="on"} 506
```

Errors are labelled by engine, and only `new` has them: 98 of 1,000 requests.
Label your business metrics with the variant that served the request. Without
that label, this is an error rate of about 10 percent with no named cause.

Now turn the flag on for everyone, so that every query with a number fails,
then switch it off and time the last failed request, with 2 replicas. Each line
also gives the last error from the new engine and counts the failures by
outcome:

<!-- gate: output -->
```text
run 1, flag: last failed request 68.0s, last new-error 68.0s; failed: new-error=3204
run 2, flag: last failed request 51.3s, last new-error 51.3s; failed: new-error=2440
run 3, flag: last failed request 58.3s, last new-error 58.3s; failed: new-error=2760
run 4, flag: last failed request 60.3s, last new-error 60.3s; failed: new-error=2863
run 5, flag: last failed request 55.2s, last new-error 55.2s; failed: new-error=2624
# ...
run 1, flag-nudged: last failed request 0.3s, last new-error 0.3s; failed: new-error=100
run 2, flag-nudged: last failed request 0.4s, last new-error 0.4s; failed: new-error=106
run 3, flag-nudged: last failed request 0.3s, last new-error 0.3s; failed: new-error=102
```

Then release the same fault **without** a flag (image v2, the new engine
always) and remove it with `kubectl rollout undo`:

<!-- gate: output -->
```text
run 1, undo: last failed request 2.6s, last new-error 2.6s; failed: new-error=183
run 2, undo: last failed request 2.7s, last new-error 2.7s; failed: new-error=188
run 3, undo: last failed request 7.1s, last new-error 2.0s; failed: new-error=168 unreachable=1
run 4, undo: last failed request 2.6s, last new-error 2.6s; failed: new-error=184
run 5, undo: last failed request 2.6s, last new-error 2.6s; failed: new-error=188
```

| Way back | Runs | Last failed request after the command |
|---|---|---|
| Flag off, ConfigMap only | 5 | 51.3 to 68.0 s |
| Flag off, then annotate the flagd Pod | 3 | 0.3 to 0.4 s |
| `kubectl rollout undo` | 5 | 2.6 to 7.1 s |

The client counts a request that gets no answer within its 5 s timeout as a
failure, `unreachable`. Undo run 3 had one: the new engine's last error came at
2.0 s and the last failure at 7.1 s. Why that request got no answer was not
established. In the other four runs the last failure was at 2.6 to 2.7 s.
An [earlier run][run-early] of this step gave 18 to 73 s for the ConfigMap-only
flag and up to 11 s for the undo, and one annotated flip took 5.3 s. The flag
without the annotation was still slower than every rollback.

**The prediction was wrong.** A flag delivered through a mounted ConfigMap was
slower than a rollback here. The flag was fastest only with the annotation.
The rollback had easy conditions: one node, both images already on it, two
small replicas. With image pulls, slow starts or many replicas it takes longer,
while a flag change restarts none of the application's Pods. Measure both on
your cluster before an incident chooses for you.

What the flag did keep: the other changes in the release stayed, no Pod was
restarted, and in step 6a the half of the users on the old engine were never
touched.

### Step 7: one request, one answer

A request here does two things: find titles, then rank them, 200 ms apart. Both
depend on the engine. One Deployment reads the flag
once. The other runs the same image with `READ_FLAG_TWICE=true` and reads it
at each stage. The flag flips six times during the load.

<!-- gate: output -->
```text
read once:  requests=4500 old=3182 new=1053 new-error=265
read twice: requests=4500 old=3122 new=1005 mixed=108 new-error=265
```

Reading twice served 108 requests **found by one engine and ranked by the
other**, a result neither version of the code was written to produce. With real
data that can be a row written in the new format and read in the old. Read a
flag **once per request**, pass the value down, and pass it in the message if
the work continues in another service. For data whose format depends on a flag,
use the expand and contract order of
[15.07](07-rollback-playbook.md); a flag does not make old rows readable.

### Step 8: flags checked by the build

[`flaglint`][lint] reads the flag file and, with `go/ast`, the Go code. It
finds flag reads by method name and arguments, so a flag key has to be a
constant or a literal. The flags in Git pass:

<!-- gate: output -->
```text
$ lint . flags.json
flaglint: ok
exit=0

$ lint . flags.json -today 2027-06-01
search-new-engine: remove_by 2027-03-31 has passed
exit status 1
exit=1
```

The second command asks what the same files would say on 1 June 2027: one flag
is past its date. Then four broken files:

<!-- gate: output -->
```text
$ lint . "$work/no-owner.json"
search-new-engine: no owner
search-new-engine: no purpose
exit status 1
exit=1

$ lint . "$work/missing.json"
search-enabled: the code reads it and the file lacks it
exit status 1
exit=1

$ lint . "$work/unused.json"
old-banner: no code reads it
exit status 1
exit=1

$ lint . "$work/wrong-type.json"
search-new-engine: variant "off" is not a boolean
search-new-engine: variant "on" is not a boolean
exit status 1
exit=1
```

Run it on every pull request that touches the flags or the code, and on a
schedule, because a date passes without a commit. It reads Go only, and one
module at a time. A flag read by two services needs a check over both.
It does not read targeting rules, so a rule that returns a variant that does not
exist (step 5b) passes it. [`rollout_test.go`][rollouttest] loads the file into
flagd's evaluator and misses the fault too. On `search-new-engine` the one test
that keeps the shipped rule expects `false`, which is also the default the broken
rule leads to, and the other tests replace the rule. On `search-enabled`, one
test in `server_test.go` fails, only because a metrics line it expects is gone.

[`flags_file_test.go`][filetest], added after the recording, is there for this
fault. It evaluates every flag of the shipped file and fails on reason `ERROR`,
for no tenant, `acme` and `globex`, with 100 users each. A rule that fails only
for other tenants or users still passes.

### Step 9: removing a flag

#### Step 9a: broken on purpose, the flag first

The new engine is on for everyone. Delete the flag from the file while the code
still reads it:

<!-- gate: output -->
```text
$ probe count -users 1000
users=1000 new=1000

$ probe count -users 1000
errors_metric
users=1000 old=1000
feature_flag_evaluations_total{error_code="FLAG_NOT_FOUND",flag="search-new-engine",reason="ERROR",variant=""} 1000
```

All 1,000 users went **back to the old engine**. To the code, a deleted flag is
a flag that cannot be read, so it gets the default.

#### Step 9b and 9c: the branch first

So delete the branch from the code:

<!-- gate: output -->
```text
$ diff -u "$SRC/rollout.go" "$work/v2/rollout.go" | tail -n +3
@@ -9,7 +9,6 @@
 // The flag keys. flaglint reads these constants and compares them with
 // flags.json.
 const (
-   FlagNewEngine     = "search-new-engine"
    FlagSearchEnabled = "search-enabled"
 )
 
@@ -37,10 +36,7 @@
 // Engine picks the engine for one request. The default is false: a flag that
 // cannot be read never exposes the new code.
 func (f *Flags) Engine(ctx context.Context, r Request) Engine {
-   if f.client.Boolean(ctx, FlagNewEngine, false, r.evaluation()) {
-       return New
-   }
-   return Old
+   return New
 }
# ...
$ lint "$work/v2" flags.json
search-new-engine: no code reads it
exit status 1
exit=1

$ lint "$work/v2" "$work/retiring.json"
flaglint: ok
exit=0
```

The check fails on a flag that no code reads, and the file still needs it: Pods
of the old version are running and read it. Marking it `"retiring": true` says
so and passes. Then release, wait until no old Pod is left, and delete the flag:

<!-- gate: output -->
```text
$ k set image deploy/books app="$V2" && ready books
probe count -users 1000
deployment.apps/books image updated
users=1000 new=1000

$ probe count -users 1000
probe metrics -url http://books:8080 | grep evaluations
users=1000 new=1000
feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="STATIC",variant="on"} 1000

$ lint "$work/v2" "$work/removed.json"
flaglint: ok
exit=0
```

The new version answers with the new engine and never asks about the removed
flag: only `search-enabled` appears in its counters. The counter reads 1,000,
not 2,000, so the new Pod did not serve one of the two counts. The likely
reason is that the first one still reached the old Pod in its `preStop` pause:
`rollout status` returns before old Pods are gone. Check `kubectl get pods`
yourself before you delete the flag; the lab's `ready` does not. Removal is
therefore three changes in order: code with the flag marked retiring, the
rollout, then the flag. Until the last step you can still roll back to code
that reads it.

## Where Flagsmith fits

The Bookstore Platform's provider is **Flagsmith**, self-hosted, with the same
OpenFeature calls in the code. Its install, Vault and External Secrets wiring,
catalog integration and network rules are in
[`examples/bookstore-platform/feature-flags/`][fsdir]. They target the
platform's cloud cluster and **were not run** for this guide. What carries over
from this chapter, whatever the provider:

- Read the server key from a namespaced `SecretStore`, never a literal, and
  allow egress to the flag API by name.
- Change a GitOps-managed workload's settings by pull request. `kubectl set
  env` is reverted by self-heal and leaves no review.
- Check who may flip a flag and what records it. Flagsmith documents
  role-based access control as a paid-plan feature ([RBAC][fsrbac]) and lists
  audit logs under the Enterprise plan ([self-hosted][fshost]). Without them,
  keep the record yourself: a reviewed pull request or an incident log entry
  with who, when, old value and new value.
- Measure the delivery delay and the outage behaviour of its Go provider. Steps
  3 and 4 show flagd's, and they do not transfer. Flagsmith's SDK can also
  [evaluate locally][fslocal], which changes both.

## How it works under the hood

**One API, many providers.** The program calls an OpenFeature client. A provider
registered at start answers, and **hooks** run around every evaluation, which
is where the metric comes from. While a provider is `NOT_READY` the Go SDK
returns the default with `PROVIDER_NOT_READY` ([client.go][sdkclient]).

**Two flagd resolvers.**

| | in-process (port 8015) | rpc (port 8013) |
|---|---|---|
| Who evaluates | the SDK in your Pod | flagd |
| A request costs | no network call | a call, unless the answer is cached |
| Flagd gone | last rules stay (4a) | uncached answers get the default at once; the cache is cleared after the grace period |
| Who sees the rules | every Pod that syncs | only flagd |

The provider's default is rpc ([README][provreadme]), so set
`FLAGD_RESOLVER` on purpose. In-process spreads the rules to every consumer,
which matters if they name customers.

**Watching the file.** In a Kubernetes Pod flagd watches a file source with
`fsnotify`, and polls it elsewhere ([sync configuration][flagsync]). The
kubelet updates a mounted ConfigMap on its own schedule, which is the delay of
step 3.

**Two flags, one bucket.** An explicit bucketing expression does not include
the flag key ([reference][frac]). Two flags that hash the same explicit value
move the same users together.

## Production notes

> **In production:** treat a flag change as a production change. Review it,
> apply it from a pipeline, and post it in the incident channel when it is a
> mitigation. Keep a short, rehearsed path for the emergency: who may do it,
> which command hurries the delivery, and how to see that it arrived
> ([15.09](09-hotfix-workflow-and-breakglass.md),
> [15.10](10-incident-response-and-on-call.md)).

> **In production:** flags do not replace canaries. A flag tests behaviour on
> the users you choose, on Pods that all run the new image. It does not test
> that image's memory use or startup. Use a canary for the image
> ([15.06](06-progressive-delivery-in-production.md)) and a flag for the
> feature. A model has its own rollout tools
> ([12.27][c1227]).

> **In production:** run more than one flagd replica, spread across nodes, with
> the readiness probe. The lab ran one to make the failures visible.

> **In production we did not build:** a UI for people who do not write pull
> requests, approval rules per flag, TLS on the sync port, flag evaluation in
> traces, analysis for A/B experiments (assignment is here, statistics are
> not), and a bot that opens the removal pull request. `flaglint` only fails
> the build.

## Quick Reference

Placeholders, not captured output.

```sh
# Check the flag file against the code, then apply it (from the pipeline)
go run ./cmd/flaglint -flags flags.json .
kubectl -n <NAMESPACE> create configmap flags --from-file=flags.json \
  --dry-run=client -o yaml | kubectl -n <NAMESPACE> apply -f -

# In an incident: hurry the delivery to the flag service
kubectl -n <NAMESPACE> annotate pod -l <FLAGD_LABEL> \
  flags/nudge="$(date +%s)" --overwrite

# Did flagd reject the file? Its flags stay as they were if so
kubectl -n <NAMESPACE> logs -l <FLAGD_LABEL> --tail=-1 --prefix |
  grep 'error setting state'

# Who may change flags?
kubectl -n <NAMESPACE> auth can-i patch configmap/flags --as=<IDENTITY>

# Test the alert
promtool test rules alerts_test.yaml
```

Checklist:

- [ ] Every flag has an owner, a purpose and a removal date, checked in CI.
- [ ] Each code default was chosen for the outage, and written down.
- [ ] Startup does not wait for the flag service.
- [ ] Where a kill must hold in new Pods, readiness waits for the first flag
      set, with a time limit.
- [ ] The flag is read once per request.
- [ ] Percentages hash a stable id, and nobody reorders variants casually.
- [ ] The flag file is mounted as a directory, never with `subPath`.
- [ ] flagd has a readiness probe, and evaluation errors raise an alert.
- [ ] Only opaque ids go into the evaluation context.
- [ ] No flag decides whether a caller may act.
- [ ] Removal order is branch, rollout, flag.

## Cited, not run

- The Flagsmith install, its Vault and External Secrets wiring, the egress
  policy and the catalog integration: [the folder README][fsdir].
- The API server audit log as the record of who changed the ConfigMap
  ([audit][audit]).
- A refused connection to the sync port. The policies are applied, and no step
  shows a denied Pod; [02.06][c0206] covers testing that.
- Monitoring for a flagd outage or the provider's `STALE` and `ERROR` events.
- The alert firing in a live Prometheus. Only `promtool` checked and tested it.
- Delivery through a GitOps tool. Only `kubectl apply` and `rollout undo` were
  timed.
- Re-bucketing after a flagd or provider upgrade ([changelog][corelog]).
- kubeadm, macOS and arm64: the recording is from an amd64 runner.

## Test your understanding

> Try each before you open the answer.

1. You apply a ConfigMap that switches a broken feature off. Twenty seconds
   later users still see errors. What is happening, and what do you do?

    <details><summary>Show answer</summary>

    The kubelet has not refreshed the volume in the flag service's Pod yet.
    Annotate that Pod to make it sync at once, then check the served revision.
    Rolling back is also a fair choice: measured here, it was faster than an
    unhurried flag change.

    </details>

2. A kill switch defaults to `true`. You turn it off, and an hour later the
   feature runs again although the file still says off. Name two causes from
   this chapter.

    <details><summary>Show answer</summary>

    The flag service was unreachable and the Pods got the code default: rpc
    Pods that cleared their cache, or in-process Pods that started during the
    outage. Or flagd restarted with a file it rejects and no readiness probe,
    so it served no flags.

    </details>

3. Your 5 percent rollout counts correctly, and one customer reports that the
   page changes on every reload. Why?

    <details><summary>Show answer</summary>

    The rule hashes something that differs per request, such as a request id.
    Bucket by the user or tenant id.

    </details>

4. A flag is on for everyone. A teammate deletes it from the file and plans to
   delete the `if` next sprint. What happens?

    <details><summary>Show answer</summary>

    Every request gets the code default, here the old path. Delete the branch,
    roll it out until no old Pod remains, and only then delete the flag.

    </details>

5. A teammate puts the admin "export all customer data" button behind
   `admin-export-enabled`, default `true` so that it survives an outage. What
   is wrong, and where does the check belong?

    <details><summary>Show answer</summary>

    A flag is not authorization. Anyone who can edit the flag file could open
    the export, and the default opens it when the flag service is down. The
    server must check the caller's right to export
    ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)), tested without any
    flag. The flag may change how the button looks.

    </details>

6. Who can change what your production code does without a code review, in the
   lab's design, and how would you find out that they did?

    <details><summary>Show answer</summary>

    Whoever holds write access to the `flags` ConfigMap, which here is the
    `flag-editor` account, plus anyone with wider rights in the namespace or
    cluster. The pull request history covers changes made through Git. A direct
    edit shows only in the API server's audit log, if it is configured.

    </details>

## Further reading

- [OpenFeature flag evaluation specification][ofspec].
- [flagd flag definitions][flagdef] and [fractional operator][frac].
- Pete Hodgson, [Feature Toggles][fowler], on Martin Fowler's site: release,
  experiment, ops and permission toggles.
- [Google SRE Workbook: Canarying Releases][sre].
- [Flagsmith documentation](https://docs.flagsmith.com/),
  [Unleash documentation](https://docs.getunleash.io/) and
  [LaunchDarkly](https://launchdarkly.com/).

[fowler]: https://martinfowler.com/articles/feature-toggles.html
[sre]: https://sre.google/workbook/canarying-releases/
[c1227]: ../12-kubernetes-for-machine-learning/27-a-model-release-controller.md
[c2001]: ../20-services-behind-the-platform/01-a-go-service-that-survives-production.md
[c0206]: ../02-networking/06-network-policies.md
[c0501]: ../05-security/01-authn-authz-rbac.md
[c1505]: 05-production-secrets-vault-eso.md
[c1509]: 09-hotfix-workflow-and-breakglass.md
[script]: ../examples/security-lab/labs/15-08.sh
[transcript]: ../examples/security-lab/evidence/15-08.txt
[src]: ../examples/services/flags/
[rollout]: ../examples/services/flags/rollout.go
[server]: ../examples/services/flags/server.go
[lint]: ../examples/services/flags/cmd/flaglint/main.go
[rollouttest]: ../examples/services/flags/rollout_test.go
[filetest]: ../examples/services/flags/flags_file_test.go
[driver]: ../examples/services/flags/k8s/driver.yaml
[fsdir]: ../examples/bookstore-platform/feature-flags/README.md
[fslocal]: ../examples/bookstore-platform/feature-flags/README.md#how-flagsmith-evaluates-not-run
[run-early]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53194553904
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53208869361
[run-links]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53176213437
[run-prestop]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53178454482
[run-k1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53183784206
[run-k2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53188040971
[run-k3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53192559481
[gcp]: https://status.cloud.google.com/incidents/ow5i3PPK96RduMcb1SsW
[posthog]: https://posthog.com/handbook/company/post-mortems/2025-10-21-feature-flags-recurring-outages.md
[cncf]: https://www.cncf.io/projects/openfeature/
[ofspec]: https://openfeature.dev/specification/sections/flag-evaluation/
[sdkrel]: https://github.com/open-feature/go-sdk/releases/tag/v1.21.0
[sdkclient]: https://github.com/open-feature/go-sdk/blob/v1.21.0/openfeature/client.go
[prov]: https://github.com/open-feature/go-sdk-contrib/tree/providers/flagd/v0.8.2/providers/flagd
[provreadme]: https://github.com/open-feature/go-sdk-contrib/blob/providers/flagd/v0.8.2/providers/flagd/README.md
[provrpc]: https://github.com/open-feature/go-sdk-contrib/blob/providers/flagd/v0.8.2/providers/flagd/pkg/service/rpc/service.go
[provinproc]: https://github.com/open-feature/go-sdk-contrib/blob/providers/flagd/v0.8.2/providers/flagd/pkg/service/in_process/service.go
[flagdrel]: https://github.com/open-feature/flagd/releases/tag/flagd%2Fv0.20.0
[flagsync]: https://github.com/open-feature/flagd/blob/flagd/v0.20.0/docs/reference/sync-configuration.md
[flagjson]: https://github.com/open-feature/flagd/blob/flagd/v0.20.0/core/pkg/evaluator/json.go
[flagdef]: https://github.com/open-feature/flagd/blob/flagd/v0.20.0/docs/reference/flag-definitions.md
[flagdmon]: https://github.com/open-feature/flagd/blob/flagd/v0.20.0/docs/reference/monitoring.md
[corelog]: https://github.com/open-feature/flagd/blob/core/v0.20.0/core/CHANGELOG.md
[frac]: https://flagd.dev/reference/custom-operations/fractional-operation/
[fracsrc]: https://github.com/open-feature/flagd/blob/core/v0.20.0/core/pkg/evaluator/fractional.go
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[cm]: https://kubernetes.io/docs/concepts/configuration/configmap/
[cmupdate]: https://kubernetes.io/docs/tasks/configure-pod-container/configure-pod-configmap/
[rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[audit]: https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/
[svclinks]: https://kubernetes.io/docs/tutorials/services/connect-applications-service/#environment-variables
[podupdate]: https://kubernetes.io/docs/concepts/workloads/pods/#pod-update-and-replacement
[fsrbac]: https://docs.flagsmith.com/system-administration/rbac
[fshost]: https://www.flagsmith.com/self-hosted
