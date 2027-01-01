# Shipping software into a cluster you do not run

> A customer installs your product in their own cluster. The cluster has no
> internet, they upgrade when it suits them, and you get no access to it.
> This chapter builds what the vendor has to ship for that: a bundle, a
> preflight, stated sizes, an upgrade that survives a skipped version and a
> support bundle.

**Estimated time:** ~40 min read, ~20 min hands-on (the lab is scripted)

**Tier:** A, kind. The lab creates two small clusters of its own, one after
the other. Run it only against machines and clusters you own.

**Prerequisites:**

- [07.01](01-packaging-helm.md): charts, hooks, digests, rollback and stuck
  releases
- [07.08](08-image-builds-and-registry-operations.md): images and registries
- [05.02](../05-security/02-pod-security.md): the `restricted` level
- [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md):
  signing with cosign
- Docker, `curl`, `jq`, and a few GB of free disk
- Go 1.26 or newer for "Rebuild it" only; the lab brings its own

**You'll know after this:**

- build one file that carries a release to a site with no internet, and
  prove the image list in it is complete
- check a customer's cluster before the install and report every problem at
  once
- split what needs a cluster administrator from what an installer may do
- state what each size needs, and keep the statement true
- survive a customer who skips a version
- collect a support bundle that does not carry their passwords out

<!-- tags: self-hosted, air-gap, offline-install, helm, preflight, support-bundle, upgrades, redaction, rbac, devsecops -->

## Why this exists

Running your own service, you fix a bad release by deploying again. You read
the logs, you look at the database and you know which version is live. Ship
the same program into a customer's cluster and all of that goes away. A
person you have never met runs the install. Their cluster differs from yours
in ways nobody wrote down. When it fails, you get an email with a screenshot.

Some customers ask for exactly this. Pydantic's account of offering a
self-hosted edition names strict data residency, their own encryption keys,
internal identity providers, local audit trails and "no call home" behavior
as the usual reasons ([Bruno Espino, 2026][pyd]). The same account says the
hard part was not the build but "the ongoing support surface", because every
gap in setup, documentation, upgrades or troubleshooting becomes a call.

This chapter is for the vendor, the team that has to ship and then support
that install. It owns the whole job from that side. It does not teach Helm
again ([07.01](01-packaging-helm.md) has the values schema, signing, mirroring
by digest and stuck releases), registries and builds
([07.08](08-image-builds-and-registry-operations.md)), or pipeline signing
([15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md),
[18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md)).

## Mental model

Treat the release as a parcel that has to work when it arrives, with nobody
from your side in the room. Four things travel in one direction and one thing
travels back.

- **The bundle** goes in: the chart, every image it can pull, the size files,
  the objects an administrator applies, and a signed list of checksums.
- **The preflight** runs on arrival, before anything is changed, and says
  what is wrong with the room.
- **The install** runs with the rights the customer is willing to give, which
  are fewer than yours.
- **The upgrade** arrives later than you expect, and from an older version
  than you expect.
- **The support bundle** comes back. It is all you will see, and the customer
  must be willing to send it.

Each of these is a promise that you can test before you release. The image
list can be compared with what the chart renders. The stated minimum of a size
can be added up. A setting the program reads can be looked up in the chart.
The support bundle can be searched for a password that you planted. A promise
with no test is one the customer tests for you.

### Who runs it decides what you must build

The three common shapes differ in who can act and who can see. This table is
reasoned from the constraints above. None of it was run here.

| | Self-hosted | Vendor-run in the customer's account | One tenant in the vendor's account |
|---|---|---|---|
| Who holds the keys | Customer | Shared: customer owns the account, vendor gets a role in it | Vendor |
| Who upgrades | Customer, when they choose | Vendor, in agreed windows | Vendor |
| Who is called at night | Customer first, then the vendor | Vendor | Vendor |
| What the vendor can see | What the customer sends | What the role allows | Everything |

The rest of the chapter is the first column, the hardest one: you can neither
act nor see.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A bundle is changed on the way | Signed checksum list, checked offline with a key received separately (shown) | [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) |
| A bundle carries an old image with known holes | Rebuild and rescan each release (not run here) | [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) |
| An installer holds too many rights | One namespaced Role; cluster objects applied by an administrator | [05.01](../05-security/01-authn-authz-rbac.md) |
| Secrets leave in a support bundle | A fixed list, dropped values, redaction and a marker test (shown) | [05.04](../05-security/04-secrets-and-cluster-hardening.md) |
| A vendor account reaches every customer | Do not build one: the customer's install needs no route back to you | [18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md) |

The second row deserves a plain statement. A bundle freezes its images on the
day it is built, and a customer who upgrades late runs them for as long as
they like. A signature proves who built the bundle. It says nothing about
whether what is in it is still safe.

## Diagrams

How a release reaches a customer, and what comes back.

```mermaid
flowchart LR
    ci["Release checks"] --> bundle["bundle.tar"]
    bundle --> carry["Carried in by hand"]
    carry --> verify["verify.sh"]
    verify --> reg["Customer registry"]
    reg --> pre["preflight"]
    pre --> inst["helm install"]
    inst --> support["Support bundle"]
    support -->|customer reads it, then sends it| vendor["Vendor"]
```

The upgrade that skips a version, and the two ways out.

```mermaid
flowchart TD
    v10["Database at 1.0"] --> q{"What does 1.2 carry?"}
    q -->|only its own change| bad["Data lost"]
    q -->|a check| stop["Refuses, names 1.1"]
    q -->|all earlier changes| ok["Data kept"]
```

## Hands-on: ship the Bookstore into a cluster with no internet

**Run it with its script.** The blocks below show what
[labs/07-10.sh](../examples/security-lab/labs/07-10.sh) runs, so do not paste
them as they stand. From the repository root:

```bash
bash full-guide/examples/security-lab/labs/07-10.sh
```

The product is the Bookstore chart of [07.01](01-packaging-helm.md), used as a
dependency of a small chart that adds schema migrations, a smoke test and an
optional `reports` worker. The only change to the Bookstore chart is an
optional `orders.extraEnv`. The program and the product are in
[`examples/ship-to-customer/`][src], with two commands, `preflight` and
`collect`. The chart templates, the release scripts and the kind
configuration are long, so they are shown here in part or not at all. The
module and the lab script hold them in full. The one manifest you apply with
`kubectl`, the administrator's, is shown whole in step 5.

The lab creates the kind clusters `p07-10-customer` and `p07-10-vendor` and
two registry containers, and deletes them when it exits. It refuses to run if
any of them already exist, or against a remote Docker engine. Both clusters
turn off etcd's fsync to start quickly, which you must never do to a cluster
you keep. Functions such as `verify_on_node`, `helm_install`, `preflight_run`,
`money` and `to` are defined in the script.

### Lab header

- **Kubernetes 1.37.0** on kind 0.33.0, `kubectl` 1.37.2, Pod Security
  `restricted` as the cluster-wide default.
- **Helm 3.22.1**, **ORAS 1.5.0**, **cosign 3.1.7**, **Go 1.26.12**,
  staticcheck 2026.1, client-go 0.37.2. Helm 4 was not used.
- A `registry:3` container plays the customer's registry, over plain HTTP.

The output blocks come from the [recorded transcript][transcript] of one
[run][run] on a GitHub-hosted runner with 4 vCPU and about 16 GiB of memory.
The job took 18 minutes 2 seconds. The lab made its own clusters, so the
transcript's header line about the workflow's cluster ("0 nodes", no version)
is blank: the versions above are the ones the script pins. A line `# ...`
marks lines left out. The lab cuts long lines, so some end in the middle of a
word. IP addresses are masked as `x.x.x.x`.

The memory the containers used, first with the customer's cluster up:

<!-- gate: output -->
```text
p07-10-vendor-registry 15.06MiB / 15.61GiB
p07-10-registry 27.82MiB / 15.61GiB
p07-10-customer-control-plane 935MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=62
full avg10=0.00 avg60=0.00 avg300=0.00 total=59
```

and later with the vendor's rehearsal cluster up:

<!-- gate: output -->
```text
p07-10-vendor-control-plane 693.4MiB / 15.61GiB
p07-10-vendor-registry 15.16MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=84
full avg10=0.00 avg60=0.00 avg300=0.00 total=80
```

The two clusters were never up together. The first three numbers of each line
after `some` and `full` are memory pressure averages, all zero.

**What the checks found while the lab was built.** The settings check of step 2
found that the `orders` program reads `LOG_LEVEL` and the Bookstore chart never
set it. The chart now has an optional `extraEnv` for it. The dry run of step 6
needs the volumes that a StatefulSet's controller adds from its claim
templates, so preflight adds them before it asks.

### Step 1: the tools

Every tool is downloaded at a pinned release and checked against the SHA-256
its project publishes. A download that does not match stops the run.

<!-- gate: output -->
```text
sha256 aee6151561422756... ok: kind-linux-amd64
sha256 c04487523e7aa7d1... ok: kubectl
sha256 896cf63684a42a72... ok: helm-v3.22.1-linux-amd64.tar.gz
sha256 a3f9600ede822fa0... ok: oras_1.5.0_linux_amd64.tar.gz
sha256 51c91de4d1a42872... ok: cosign-linux-amd64
sha256 625e6b3f71708766... ok: go1.26.12.linux-amd64.tar.gz
# ...
kind v0.33.0
v3.22.1+gd6c1a0e
Version:        1.5.0
go1.26.12
```

### Step 2: the checks that run before a release exists

Three mistakes reach a customer most easily because they are invisible on the
vendor's machine: an image that is only there because the internet is there, a
size claim that was true last year, and a setting that exists in the program
but not in the chart. Each gets a test that renders the real chart with
`helm template`. CI runs them, and a release that fails one must not be
built.

<!-- gate: output -->
```text
$ (cd "$SHIP" && gofmt -l . && go vet ./... && go run "$STATICCHECK" ./...) && echo "gofmt, vet and staticcheck: clean"
gofmt, vet and staticcheck: clean
# ...
$ (cd "$SHIP" && go test -race -count=1 ./... 2>&1) | tee "$work/test.log"
?       bookstore.example/ship-to-customer/cmd/collect  [no test files]
?       bookstore.example/ship-to-customer/cmd/preflight    [no test files]
ok      bookstore.example/ship-to-customer/internal/collect 1.728s
ok      bookstore.example/ship-to-customer/internal/preflight   1.691s
ok      bookstore.example/ship-to-customer/internal/release 2.219s
# ...
check: every test passes with the race detector: ok
```

The second test prints what each size renders to and which settings each
program reads:

<!-- gate: output -->
```text
$ (cd "$SHIP" && go test -count=1 -v -run 'Minimum|Setting' ./internal/release/ | grep -E 'size |reads ')
    release_test.go:122: size small  renders to cpu=800m memory=1408Mi
    release_test.go:122: size medium renders to cpu=2275m memory=2784Mi
    release_test.go:122: size large  renders to cpu=7650m memory=7744Mi
    release_test.go:148: catalog         reads DB_DSN LOG_LEVEL PORT REDIS_ADDR
    release_test.go:148: orders          reads AMQP_URL DB_DSN LOG_LEVEL PORT
    release_test.go:148: payments-worker reads AMQP_URL LOG_LEVEL PORT
```

A size is a values file that states its own minimum:

```yaml
# sizes/small.yaml
size:
  name: small
  minimum: { cpu: "800m", memory: "1408Mi" }
bookstore:
  catalog: { replicaCount: 1 }
  storefront: { replicaCount: 1 }
  orders: { replicaCount: 1 }
  paymentsWorker: { replicaCount: 1 }
```

The minimum is not the sum of one copy of everything. It counts every replica,
one extra Pod per Deployment for a rolling update, and the largest Job running
beside them. The test adds that up from the render, with the optional worker
on, and fails if the stated figure differs in either direction. Without the
test, a new sidecar changes what the product needs and the documentation keeps
the old number.

The image list is the file `images.txt`, one line per image: a name, a source
and the chart values that must point at the copy. Writing it by hand goes
wrong in a predictable way. Here the line for `busybox`, which only the smoke
test hook uses, is missing on purpose:

<!-- gate: output -->
```text
$ (cd "$SHIP" && IMAGES_FILE="$work/hand-images.txt" go test -count=1 -run ImageList ./internal/release/) | tee "$work/hand.log"
--- FAIL: TestImageListMatchesEveryRender (0.27s)
    release_test.go:70: the chart renders busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 and the list does not have it
FAIL
FAIL    bookstore.example/ship-to-customer/internal/release 0.279s
FAIL

check: the hand-written list fails the release: ok
```

The test renders every supported set of values, that is each of the three
sizes with the optional part off and on, and takes the images of both init
containers and containers. It fails on an image that is rendered and not
listed, and also on one listed and never rendered, which would be dead weight
in every bundle. "Supported" matters: a value that you let customers set but
never render in this test is a value that can pull an image you did not ship.

The settings check reads the program's Go source for the names it passes to
`os.Getenv`, `os.LookupEnv` or its `env` helper, and looks for each in the
rendered Deployment, through `env` and through a referenced ConfigMap. With
the fix removed:

<!-- gate: output -->
```text
--- FAIL: TestChartSetsEverySettingTheProgramReads (0.05s)
    release_test.go:145: orders reads LOG_LEVEL and the chart does not set it
FAIL
FAIL    bookstore.example/ship-to-customer/internal/release 0.055s
FAIL

check: the missing setting fails the release: ok
```

The check has a limit you should know: a name built at run time is not found.
That is a rule for the program, not a gap to live with. Read settings by
literal name.

Step 7 installs the bundle built from the hand-written list, to show what the
customer would have seen if this test had not existed.

### Step 3: a cluster with no route out

The customer's cluster is a kind cluster whose node loses its default route
after it starts. Before:

<!-- gate: output -->
```text
default via x.x.x.x dev eth0 
x.x.x.x dev vethf9804c8c scope host
x.x.x.x dev vethb713ec5d scope host
x.x.x.x dev veth5793b5c7 scope host
x.x.x.x/16 dev eth0 proto kernel scope link src x.x.x.x 
```

The command that removes the routes, then counts what is left:

```bash
$ docker exec $NODE sh -c 'ip route del default; ip -6 route del default 2>/dev/null; ip route show default | wc -l'
```

<!-- gate: output -->
```text
0
```

A deliberate attempt to pull from a public registry, from the node itself,
fails on the name lookup:

<!-- gate: output -->
```text
Head \"https://registry-1.docker.io/v2/library/busybox/manifests/sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028\": dial tcp: lookup registry-1.docker.io on x.x.x.x:53: server misbehaving"

check: the node cannot pull from a public registry: ok
```

The API server stays reachable from where you run `kubectl`, which is what a
customer's operator has too:

<!-- gate: output -->
```text
$ kubectl get nodes
NAME                            STATUS   ROLES           AGE   VERSION
p07-10-customer-control-plane   Ready    control-plane   25s   v1.37.0

check: the API server is still reachable: ok
```

Test your offline claim this way before you make it. "It works offline"
usually means "it works on a laptop that has every image cached".

### Step 4: one file, carried in and checked with no network

`release.sh` packages the chart with its dependency and this release's
migrations. `bundle.sh` then copies each image of the list into one OCI image
layout with `oras cp --to-oci-layout`, writes `images.lock`, checksums every
file and signs the checksum list with `cosign sign-blob`. The result is one
tar file. This one was built from the hand-written list:

<!-- gate: output -->
```text
348 MiB dist/hand.tar
./
./SHA256SUMS
./SHA256SUMS.sigstore.json
./admin/
./admin/cluster-admin.yaml
./chart.tgz
./images.lock
./images/
./images/index.json
./images/ingest/
./images/oci-layout
./sizes/
./sizes/large.yaml
./sizes/medium.yaml
./sizes/small.yaml
```

The image layout's blobs are filtered out of that listing. `bundle.sh` copies
one platform of each image. That changes the digest: a multi-platform image is
named by the digest of its index, and one platform of it has a digest of its
own. So the digests to install by are the ones in `images.lock`, not the ones
your source file pins. `oras cp` documents the flags ([oras cp][oras]).

On the customer's side, `verify.sh` runs before anything from the bundle is
used. It needs the vendor's public key, which the customer received earlier by
another route. A key that arrives inside the bundle proves nothing. The
script checks, in order:

1. the signature over `SHA256SUMS`. The lab signs without a transparency log
   entry, so the check is told not to expect one;
2. every file against `SHA256SUMS`, and that no file is present but unlisted;
3. that every blob of the image layout hashes to its name, and every digest in
   `images.lock` is there.

<!-- gate: output -->
```text
$ verify_on_node
signature: SHA256SUMS is signed with the vendor's key
files: 86 match, none unlisted
images: 7 digests present, 78 blobs hash to their names

check: the bundle verifies on a node with no route out: ok
```

The lab runs the check on the node that has no route out, so it cannot have
reached for anything. The flags it uses to sign and verify without the log
(`--use-signing-config=false`, `--tlog-upload=false`,
`--insecure-ignore-tlog=true`) are reported as
deprecated by cosign 3.1.7. The replacements it names are `--rekor-threshold=0`
for the verify flag, and for the sign flag a `--signing-config` file that lists
no log service. If you do publish to a log, ship its trusted root to the
customer and verify with `--trusted-root`. Check
[the current verification docs][cosign] before you copy any of this.

The bundle is not enough by itself. `verify.sh` and `cosign` go with the public
key by the separate route, because a verifier inside the bundle proves nothing.
The customer also needs `load.sh`, `oras`, `helm`, `preflight` and `collect`.
Put those in the bundle, under `SHA256SUMS`, or list them as prerequisites. The
lab copies `verify.sh` and `cosign` to the node and runs the rest from the
host, so a customer with only the bundle was not run.

### Step 4b to 4d: a changed bundle

A deliberate change: one byte appended to the chart.

<!-- gate: output -->
```text
signature: SHA256SUMS is signed with the vendor's key
REFUSED: a file differs from SHA256SUMS: ./chart.tgz: FAILED

check: a changed file is refused: ok
```

A checksum list alone would stop only an accident. Someone who can change the
chart can change the list beside it. So the lab does that too, deliberately:

<!-- gate: output -->
```text
REFUSED: the signature does not match SHA256SUMS

check: a rewritten checksum list is refused: ok
```

The second refusal is the signature. The first was only the checksum.

A file added beside the listed ones changes neither the list nor its
signature. The lab adds one to `admin/`, which an administrator might apply as
a whole directory, and gives it a name that starts like the list's own:

<!-- gate: output -->
```text
$ docker exec $NODE cp /root/p07-10/bundle/admin/cluster-admin.yaml /root/p07-10/bundle/admin/SHA256SUMS-extra.yaml; verify_on_node
signature: SHA256SUMS is signed with the vendor's key
REFUSED: a file that SHA256SUMS does not list: ./admin/SHA256SUMS-extra.yaml

check: an added file is refused: ok
```

The script leaves out only the list and its signature, by their exact paths.

### Step 4e: load the customer's registry

`load.sh` copies every image of the verified layout into the customer's
registry and writes a values file that points each chart key at it, by digest:

<!-- gate: output -->
```text
catalog sha256:2b2fc126fe57...
storefront sha256:d70e9454a8e9...
orders sha256:22a3f4692c00...
payments-worker sha256:91735c823d0d...
postgres sha256:b95b87e93ceb...
redis sha256:a7aad8255419...
rabbitmq sha256:9cfb7e92ae7d...
  catalog: { image: { repository: p07-10-registry:5000/bookstore/catalog, digest: "sha256:2b2fc126fe576ca1bb16
  redis: { image: { repository: p07-10-registry:5000/bookstore/redis, digest: "sha256:a7aad82554197a54c653388b
```

The command cut the last two lines at 110 columns. The
lab's registry speaks plain HTTP and takes anyone. A real one needs TLS and a
login, and that was not run here.

### Step 5: what needs an administrator, and what the installer may do

A customer will not hand an install script `cluster-admin`, and they are right.
Find out what truly needs cluster scope, put that in a file they can read in
two minutes, and make everything else work with a namespaced Role. For this
product the cluster-scoped pieces are the namespace, three PriorityClasses, and
read access to nodes and StorageClasses for preflight. This is the whole file,
[`admin/cluster-admin.yaml`][admin]:

```yaml
# What needs a cluster administrator. The customer reads it, applies it once,
# and the installer never gets more than the Role below.
apiVersion: v1
kind: Namespace
metadata:
  name: p07-10-shop
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: { name: bookstore-data }
value: 1000000
description: Bookstore stateful data tier
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: { name: bookstore-critical }
value: 100000
description: Bookstore user-facing services
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: { name: bookstore-batch }
value: 1000
preemptionPolicy: Never
description: Bookstore deferrable batch
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: installer, namespace: p07-10-shop }
automountServiceAccountToken: false
---
# Whoever may create a Deployment here may already run a Pod that reads this
# namespace's Secrets, so create on pods adds no power. It is for the dry run.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: installer, namespace: p07-10-shop }
rules:
  - apiGroups: [""]
    resources: [configmaps, secrets, services, serviceaccounts]
    verbs: [create, get, list, watch, patch, update, delete]
  - apiGroups: [""]
    resources: [pods]
    verbs: [create, get, list, watch]
  - apiGroups: [""]
    resources: [pods/log, events, persistentvolumeclaims, resourcequotas]
    verbs: [get, list, watch]
  - apiGroups: [apps]
    resources: [deployments, statefulsets]
    verbs: [create, get, list, watch, patch, update, delete]
  - apiGroups: [apps]
    resources: [replicasets]
    verbs: [get, list, watch]
  - apiGroups: [batch]
    resources: [jobs, cronjobs]
    verbs: [create, get, list, watch, patch, update, delete]
  - apiGroups: [networking.k8s.io]
    resources: [networkpolicies]
    verbs: [create, get, list, watch, patch, update, delete]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: installer, namespace: p07-10-shop }
subjects: [{ kind: ServiceAccount, name: installer, namespace: p07-10-shop }]
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: installer }
---
# Read-only, cluster-wide, for preflight and the support bundle. No Pods, no
# Secrets, nothing of other namespaces.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: p07-10-installer-read }
rules:
  - apiGroups: [""]
    resources: [nodes]
    verbs: [get, list]
  - apiGroups: [storage.k8s.io]
    resources: [storageclasses]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: p07-10-installer-read }
subjects: [{ kind: ServiceAccount, name: installer, namespace: p07-10-shop }]
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p07-10-installer-read }
```

Be honest with the customer about what this Role is. The installer can read
every Secret of the namespace, and permission to create workloads there would
give that anyway ([RBAC good practices][rbacgp]). The boundary that matters is
the namespace: one product, one namespace, nothing else of theirs in it.

<!-- gate: output -->
```text
$ kubectl apply -f carried/admin/cluster-admin.yaml
namespace/p07-10-shop created
priorityclass.scheduling.k8s.io/bookstore-data created
priorityclass.scheduling.k8s.io/bookstore-critical created
priorityclass.scheduling.k8s.io/bookstore-batch created
serviceaccount/installer created
role.rbac.authorization.k8s.io/installer created
rolebinding.rbac.authorization.k8s.io/installer created
clusterrole.rbac.authorization.k8s.io/p07-10-installer-read created
clusterrolebinding.rbac.authorization.k8s.io/p07-10-installer-read created
# ...
```

The administrator then issues a token for the `installer` ServiceAccount, here
for two hours, and everything after this runs with a kubeconfig that holds
only that. What it may do:

<!-- gate: output -->
```text
create deployments                 yes
create clusterrolebindings         no
create namespaces                  no
create priorityclasses             no
list secrets -n kube-system        no
```

A deliberate attempt to install with the chart's PriorityClasses turned on,
which are cluster-scoped:

<!-- gate: output -->
```text
Unable to continue with install: could not get information about the resource PriorityClass "bookstore-batch" in namespace "": priorityclasses.scheduling.k8s.io "bookstore-batch" is forbidden: User "system:serviceaccount:p07-10-shop:installer" cann
releases: 0
```

Helm refused before creating anything. The message names the resource and the
account, which is what the customer's administrator needs. That the product
installs at all with this Role is proven in step 7b.

### Step 6: preflight, which changes nothing

An install that fails half way leaves a customer with a mess and you with a
guess. `preflight` runs first, with the installer's own kubeconfig, and asks
six questions:

| Check | How it asks |
|---|---|
| `version` | Server version against the supported range, 1.35 to 1.37 |
| `storageclass` | Does every volume claim get a class: a default, or the one it names? |
| `room` | Stated minimum against node allocatable and remaining quota |
| `rights` | A SelfSubjectAccessReview per verb and rendered kind, plus what Helm's wait reads |
| `registry` | Is every digest of `images.lock` in the registry? |
| `admission` | A server dry run of the Pod of every workload |

Three design points carry the weight. It runs **every** check after one fails,
because a customer who is told one problem a day stops answering. A check that
could not run is a **failure**, never a pass. And it takes the kinds
from the rendered manifest, so a new kind in the chart cannot slip past a
hand-written list: a kind preflight does not know fails the check. To the
rights for those kinds it adds what Helm needs to store its release and to
wait for it: Secrets, the ReplicaSets of each Deployment and a watch on hook
Jobs.

The dry run is the part a checklist cannot replace. With `dryRun=All` the
request goes through every stage except storage, including admission, so Pod
Security, quota, policies and webhooks answer for the real Pod. Dry-run
requests need the same authorization as real ones ([API concepts][dryrun]),
which is why the Role lets the installer create Pods. A webhook must declare
that it has no side effects, or has none on a dry run.

The lab makes three problems as the administrator: the default StorageClass
loses its mark, a quota allows 512Mi of requests, and the installer's Role
loses the rule for Jobs and CronJobs. One run, with a before and after listing
of the namespace:

<!-- gate: output -->
```text
$ kubectl annotate storageclass standard storageclass.kubernetes.io/is-default-class=false --overwrite
kubectl -n $NS create quota team-budget --hard=requests.memory=512Mi
kubectl -n $NS patch role installer --type=json -p '[{"op":"remove","path":"/rules/5"}]'
storageclass.storage.k8s.io/standard annotated
resourcequota/team-budget created
role.rbac.authorization.k8s.io/installer patched
```

<!-- gate: output -->
```text
PASS version       server v1.37.0, supported 1.35 to 1.37
FAIL storageclass  no default StorageClass, so the database volume would stay Pending
     to do:        mark one StorageClass default, or set bookstore.postgres.persistence.storageClassName
FAIL room          need cpu=800m memory=1408Mi; quota team-budget has 512Mi requests.memory left
     to do:        raise the quota or add nodes, or choose a smaller size
FAIL rights        the installer may not cronjobs: create,get,list,patch,update,delete; jobs: create,get,list,patch,update,delete,watch
     to do:        ask a cluster administrator to add these to the installer's Role
PASS registry      the registry has all 7 images by digest
PASS admission     admission accepts the Pods of all 12 workloads (server dry run)
exit=1
objects in the namespace: unchanged

check: one run reports all three: ok
```

Each failure has a line that says what to do. The registry and admission
checks pass and say so, which tells the customer what they need not look at.

Note what `admission` did not catch: the quota of 512Mi is there, yet each Pod
on its own fits inside it. A dry run asks about one Pod. Only `room` asks
about all of them together.

The administrator fixes the three, and the same command is clean:

<!-- gate: output -->
```text
storageclass.storage.k8s.io/standard annotated
resourcequota "team-budget" deleted from p07-10-shop namespace
role.rbac.authorization.k8s.io/installer configured
clusterrole.rbac.authorization.k8s.io/p07-10-installer-read unchanged
```

<!-- gate: output -->
```text
PASS version       server v1.37.0, supported 1.35 to 1.37
PASS storageclass  default StorageClass standard
PASS room          need cpu=800m memory=1408Mi, and the nodes and quotas have it
PASS rights        the installer has the rights for 11 resource types in p07-10-shop
PASS registry      the registry has all 7 images by digest
PASS admission     admission accepts the Pods of all 12 workloads (server dry run)

check: the clean cluster passes every check: ok
```

Asked for the `large` size, the same cluster is too small:

<!-- gate: output -->
```text
FAIL room          need cpu=7650m memory=7744Mi; schedulable nodes allocate cpu=4 memory=16366600Ki
     to do:        raise the quota or add nodes, or choose a smaller size
```

Preflight has limits, and the customer should read them. `room` does not see
what other namespaces already use, because listing every Pod of a cluster is
more right than an installer should have. It adds the nodes together, so it
does not notice a Pod that is too large for every single node. `registry` asks
from the operator's machine, so it does not prove that a node can reach the
registry. It sends no login, and says so when a registry asks for one. A pass
means "nothing found", not "this will work". `room` is written for a first
install. On a cluster that already runs the product, the quota's used figure
includes the product, so the check can fail an upgrade that would fit.

### Step 7: the install that hangs

Now the deliberate failure from step 2: install the bundle built from the
hand-written list, as the customer would.

<!-- gate: output -->
```text
$ time helm_install carried/chart.tgz --wait --timeout 5m
Release "shop" does not exist. Installing it now.
Error: failed post-install: 1 error occurred:
    * job product-smoke failed: DeadlineExceeded



real    2m20.261s
user    0m0.555s
sys 0m0.128s
```

Preflight passed this bundle. It checked that the seven digests it was told
about were in the registry, and they were. The install still failed, more than
two minutes later, in a hook:

<!-- gate: output -->
```text
product-smoke-dpsd8: Failed to pull image "busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028": failed to pull and unpack image "docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b
NAME            STATUS   COMPLETIONS   DURATION   AGE
product-smoke   Failed   0/1           101s       101s
shop failed

check: the install failed on the missing image: ok
```

The node is asking Docker Hub for `busybox`, and there is no Docker Hub. The
message at the customer is "DeadlineExceeded" on a job called
`product-smoke`, which says nothing about images. This is why the list is a
release check and not a review item. Hooks are the usual place to miss,
together with init containers and optional parts, because none of them shows
up in `kubectl get pods` of a healthy install. Helm waits for a hook Job and
fails the release when it fails ([chart hooks][hooks]).

### Step 7b: the complete list, the same installer

The lab uninstalls the release and deletes the volume claim, which for a real
customer is their data and their decision. Then it builds a new bundle from
the list the release check accepts:

<!-- gate: output -->
```text
images: 8 digests present, 81 blobs hash to their names
```

<!-- gate: output -->
```text
NAME: shop
NAMESPACE: p07-10-shop
STATUS: deployed
REVISION: 1

real    0m38.772s
user    0m0.579s
sys 0m0.136s
```

Every Pod runs from the customer's registry, by digest:

<!-- gate: output -->
```text
NAME                               PHASE     IMAGE
catalog-6ddbc867cc-2knch           Running   p07-10-registry:5000/bookstore/catalog@sha256:2b2fc126fe57...
orders-c9b9956bd-8lmgs             Running   p07-10-registry:5000/bookstore/orders@sha256:22a3f4692c00...
payments-worker-68c475f475-zxl6z   Running   p07-10-registry:5000/bookstore/payments-worker@sha256:91735c823d0d...
postgres-0                         Running   p07-10-registry:5000/bookstore/postgres@sha256:b95b87e93ceb...
rabbitmq-7f5d5f96-7mms9            Running   p07-10-registry:5000/bookstore/rabbitmq@sha256:9cfb7e92ae7d...
redis-746489644-6dpjt              Running   p07-10-registry:5000/bookstore/redis@sha256:a7aad8255419...
reports-65c9b9b895-ls9lm           Running   p07-10-registry:5000/bookstore/postgres@sha256:b95b87e93ceb...
storefront-8697547dbc-rpr6n        Running   p07-10-registry:5000/bookstore/storefront@sha256:d70e9454a8e9...

check: the release is deployed: ok
check: every image comes from the customer's registry: ok
```

The same installer, the same Role, no route out. The lab now inserts 1000 rows
of invoices, which the `reports` worker counts. Step 10 inserts the same rows
into a fresh database on the vendor's own cluster.

### Step 8: the support bundle that leaks

When something breaks, you ask for "the logs and the YAML". The obvious
script, [`simple-collect.sh`][simple], runs `kubectl describe`, `kubectl logs`,
`kubectl get -o yaml` and `kubectl get secret -o yaml`. Do not ship it. To see
where a password goes, the lab set the database password to a marker,
`p0710-MARKER-password-7f3a`, and added the optional `reports` worker, which
has two real and common mistakes on purpose: its connection string, password
included, is a literal environment value, and it prints that string when it
starts.

A plain search of the unpacked dump finds it in three files, and one more copy
in base64:

<!-- gate: output -->
```text
./describe.txt:2
./logs/reports-65c9b9b895-ls9lm.log:1
./objects.yaml:2
in base64: 1
```

A search that also decodes base64 and gzip finds more:

<!-- gate: output -->
```text
  1 in dump/logs/reports-65c9b9b895-ls9lm.log
  2 in dump/describe.txt
  2 in dump/objects.yaml
  4 in dump/secrets.yaml
marker found 9 times
```

That is nine copies in a file the customer was about to email. Four places
hold the password:

1. **An environment variable**, which `describe` and `get -o yaml` print.
2. **A log line**, which the program wrote.
3. **The credentials Secret itself**, in base64, because the script runs
   `kubectl get secret -o yaml`. That is the one copy the base64 search found.
4. **Helm's release record**, a Secret.

The fourth is the one people miss. Helm stores each release in a Secret in the
release's namespace, including the values ([storage backends][helmsec]). It is
compressed and base64 encoded by Helm, and Kubernetes encodes it again, so a
text search finds nothing:

<!-- gate: output -->
```text
plain grep: 0
after gunzip: 3 times
```

A team that tests its bundle with `grep` passes this and ships the password.

### Step 8c: a collector that takes a fixed list

[`collect`][collect] inverts the rule. Nothing is collected by default, so a
new kind of object in the product is not sent until someone adds it. It writes
versions, nodes, StorageClasses, events, Pod states, quotas, claims,
NetworkPolicies, logs and the workload specs (CronJobs included), and then:

- **drops values**: Secrets and ConfigMaps appear by name and key only, Helm
  releases by name, revision and status, and workload specs lose commands,
  arguments, probe and hook commands and probe headers, annotations and literal
  `env` values;
- **redacts**: it reads the namespace's Secrets to learn their sensitive
  values, then removes each, plain and in base64, from every file, plus the
  password in any `scheme://user:password@host` and after `password=`,
  `token:` and the like;
- **redacts before it cuts**, so that truncating a log cannot leave half a
  secret that no longer matches;
- **caps** each log (the last 200 lines, at most 64 KiB) and the bundle (4
  MiB), and writes the small files first, so the cap costs logs and not events;
- **writes an index** the customer reads before sending.

The same search over its output:

<!-- gate: output -->
```text
wrote 21 files, 13366 bytes compressed
marker found 0 times

check: no marker in support.tar.gz: ok
```

<!-- gate: output -->
```text
# Support bundle: read this before you send it

Taken from one namespace. No Secret value, ConfigMap value, command line,
probe header or literal environment value is written. Text that matched a
known secret or a password pattern reads REDACTED. Redaction by pattern can
miss things: open the logs.

| file | bytes | redactions |
|---|---|---|
| version.txt | 8 | 0 |
| nodes.txt | 151 | 0 |
| storageclasses.txt | 56 | 0 |
| events.txt | 21566 | 0 |
| secrets.txt | 129 | 0 |
| helm-releases.txt | 40 | 0 |
| configmaps.txt | 169 | 0 |
| quotas.txt | 0 | 0 |
| volumeclaims.txt | 28 | 0 |
| workloads.yaml | 16866 | 0 |
| networkpolicies.yaml | 4149 | 0 |
| pods.txt | 633 | 0 |
| logs/catalog-6ddbc867cc-2knch_catalog.log | 1103 | 0 |
| logs/orders-c9b9956bd-8lmgs_orders.log | 965 | 0 |
| logs/payments-worker-68c475f475-zxl6z_payments-worker.log | 386 | 0 |
| logs/postgres-0_postgres.log | 3615 | 0 |
| logs/rabbitmq-7f5d5f96-7mms9_rabbitmq.log | 21803 | 0 |
| logs/redis-746489644-6dpjt_redis.log | 488 | 0 |
| logs/reports-65c9b9b895-ls9lm_reports.log | 502 | 1 |
| logs/storefront-8697547dbc-rpr6n_storefront.log | 675 | 0 |
```

The one redaction is the `reports` log line. Here it is, with the entry for
the Helm release and the workload spec:

<!-- gate: output -->
```text
reports: connecting to postgresql://bookstore:REDACTED@<postgres>/bookstore
release=shop revision=1 status=deployed
- env:
  - name: REPORT_DSN
    value: (dropped)
```

The marker count of zero is also a unit test over fake objects and logs. It
plants a second marker that is in no Secret, so that the redactor cannot hide
a mistake in the dropping. It covers the places listed above, and a change
that lets one of those through fails the build. Keep that test. Redaction by
pattern only knows the shapes it was told, and the index says so: the program
cannot promise that a log holds nothing private, such as a customer name your
program logs on every request. The better fix is in the product: do not log
secrets and do not put them in literal environment values.

Note that `collect` reads Secrets to remove them. A customer may refuse that
right to a support tool. `collect` then stops and writes nothing, because
patterns alone would miss too much.

### Step 9: diagnose from the bundle alone

The lab breaks the install three ways. After each, it takes a bundle and
searches it for the marker, and you may use nothing but the bundle.

**Break 1**, a deliberate quota of 600Mi and a deleted `orders` Pod:

<!-- gate: output -->
```text
resourcequota/team-budget created
pod "orders-c9b9956bd-8lmgs" deleted from p07-10-shop namespace
# ...
check: no marker in break1.tar.gz: ok
```

The customer says "orders is gone". Start with `pods.txt`: there is no
`orders` Pod at all, so there is no log to read and nothing that crashed. A
Pod that was never created is explained by its owner, so search `events.txt`
for the ReplicaSet:

<!-- gate: output -->
```text
orders pods listed: 0
Warning FailedCreate ReplicaSet/orders-c9b9956bd x1: Error creating: pods "orders-c9b9956bd-2vgmw" is forbidden: exceeded quota: team-budget, requested: requests.memory=64Mi, used: requests.memory=800Mi, limited: requests.memory=600Mi
team-budget requests.memory used=736Mi hard=600Mi

check: the bundle names the quota: ok
```

The event names the quota, what the Pod asked for and what was already used.
`quotas.txt` confirms the limit. The answer to send back is two lines: raise
`team-budget` to hold the size you installed, or remove it. It shows why
events, quotas and Pod states belong in the bundle even when every log is
empty. (The `used` figures differ because the event records the moment of the
refusal and the quota file a later one.)

**Break 2** and **break 3** are yours. Each is a different fault; say what is
wrong and what the customer should do, from the files named.

*Break 2.* One Pod is not Ready. Read `pods.txt`, then that Pod's log.

<details markdown="1">
<summary>Show answer</summary>

<!-- gate: output -->
```text
check: no marker in break2.tar.gz: ok
# ...
reports-65c9b9b895-ls9lm phase=Running Ready=False(ContainersNotReady: containers with unready status: [reports]) ContainersReady=False(ContainersNotReady: containers with unready status: [reports])
  reports ready=false restarts=0 running
psql: error: connection to server at "postgres.p07-10-shop.svc.cluster.local" (x.x.x.x), port 5432 failed: FATAL:  password authentication failed for user "bookstore"
reports: query failed
# ...
```

`reports` is running and not Ready, with no restarts. Its log shows PostgreSQL
refusing the password for `bookstore`. The database's password and the one the
product was installed with no longer match: someone changed it in the database
only (that is what the lab did). The customer sets one to the other. The
bundle showed all of this and not the password.

</details>

*Break 3.* A new `orders` Pod does not start. Read `pods.txt` and
`events.txt`.

<details markdown="1">
<summary>Show answer</summary>

<!-- gate: output -->
```text
check: no marker in break3.tar.gz: ok
# ...
  orders ready=false restarts=0 waiting=ErrImagePull rpc error: code = NotFound desc = failed to pull and unpack image "p07-10-registry:5000/bookstore/orders@sha256:0000000000000000000000000000000000000000000000000000000000000000"
Normal BackOff Pod/orders-6d754445bb-xpnwt x2: Back-off pulling image "p07-10-registry:5000/bookstore/orders@sha256:0000000000000000000000000000000000000000000000000000000000000000"
Warning Failed Pod/orders-6d754445bb-xpnwt x2: Error: ErrImagePull

check: the bundle shows the image the registry does not have: ok
```

The Pod is waiting on `ErrImagePull`: the registry has no manifest with that
digest (the lab set a digest of all zeros). The customer loads the bundle's
images again, or rolls the Deployment back to the digest in `images.lock`. The
older Pod keeps serving during a rolling update, so the customer may not have
noticed.

</details>

### Step 10: the upgrade that skips a version

Customers upgrade late and in jumps. Release 1.0 stores invoice amounts in
currency units. Release 1.1 adds `amount_cents` and fills it from the old
column. Release 1.2 drops the old column. Each change is correct when the
releases are applied in order, which is the expand and contract pattern of
[15.07](../15-day-to-day-production-ops/07-rollback-playbook.md). The vendor's
own cluster rehearses the jump on 1000 rows first:

<!-- gate: output -->
```text
columns: id, customer, amount
rows=1000 sum(amount)=48015.00
schema changes: 001-invoices
```

The migration hook records each applied file in a `schema_migrations` table
and applies each missing one in a transaction with its record, so a failure
leaves no half step.

**10b, deliberate: a 1.2 package without 1.1's change.** It carries two files,
the first release's schema (001) and its own change (003). The migration of 003
begins with `ADD COLUMN IF NOT EXISTS amount_cents`, which a fresh
install needs, and that line is what makes the damage silent: on a 1.0
database the column appears, full of zeros, and the next line drops `amount`.

```sql
ALTER TABLE invoices ADD COLUMN IF NOT EXISTS amount_cents bigint NOT NULL DEFAULT 0;
ALTER TABLE invoices DROP COLUMN IF EXISTS amount;
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 2
columns: id, customer, amount_cents
rows=1000 sum(amount_cents)=0
schema changes: 001-invoices 003-drop-amount

check: the amounts are gone and Helm says deployed: ok
```

Helm reports `deployed`. Every row is there. Every amount is zero. No probe, no
hook and no log line says anything is wrong.

**10c: what a rollback brings back.** The chart goes back to 1.0:

<!-- gate: output -->
```text
Rollback was a success! Happy Helming!
columns: id, customer, amount_cents
rows=1000 sum(amount_cents)=0
schema changes: 001-invoices 003-drop-amount

check: rollback does not bring the column back: ok
```

Helm rolls back Kubernetes objects. It does not roll back a database, and
PostgreSQL has no supported way to get a dropped column's data back
([ALTER TABLE][pgalter]). The only way back is a restore
([08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md)),
which loses whatever was written since the backup. Say in the release notes
which releases cannot be rolled back.

**10d, fix A: refuse, and name the version to stop at.** The 1.2 package
carries the same two files and a `pre-upgrade` hook that looks for change
`002`. A database that already has `003` is past the step, for example after a
fresh install of 1.2, so the hook lets that one through too. A pre-upgrade hook
runs before Helm changes anything. The heart of it:

```sh
have=$(psql -v ON_ERROR_STOP=1 -Atc \
  "SELECT count(*) FROM schema_migrations
   WHERE id LIKE '002-%' OR id LIKE '003-%'")
if [ "$have" = 0 ]; then
  echo "upgrade refused: this database has no schema change 002."
  exit 1
fi
```

On a fresh 1.0 database:

<!-- gate: output -->
```text
Error: UPGRADE FAILED: pre-upgrade hooks failed: 1 error occurred:
upgrade refused: this database has no schema change 002.
Upgrade to release 1.1.0 first, then to 1.2.0. Nothing was changed.
```

Helm records a failed revision, and the data is as it was:

<!-- gate: output -->
```text
1 bookstore-product-1.0.0 deployed
2 bookstore-product-1.2.0 failed
columns: id, customer, amount
rows=1000 sum(amount)=48015.00
schema changes: 001-invoices

check: the refused upgrade changed no data: ok
```

Doing what the message says works:

<!-- gate: output -->
```text
STATUS: deployed
STATUS: deployed
columns: id, customer, amount_cents
rows=1000 sum(amount_cents)=4801500
schema changes: 001-invoices 002-amount-cents 003-drop-amount

check: through 1.1 the amounts survive: ok
```

A gate must also let its own release through. Here 1.2 is installed on an empty
database, which never records `002`, and then upgraded with the same package:

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 1
STATUS: deployed
REVISION: 2
schema changes: 001-invoices 003-drop-amount

check: a fresh install of 1.2 can be upgraded: ok
```

The gate runs on upgrade only. A customer who uninstalls keeps the volume
claim, and an install over it skips the hook. So the migration Job makes the
same test before it applies anything, when `schema_migrations` holds rows but
neither `002` nor `003`. A 1.0 database, uninstalled, then installed with the
gated 1.2 package:

<!-- gate: output -->
```text
Error: failed post-install: 1 error occurred:
NOTICE:  relation "schema_migrations" already exists, skipping
install refused: this database has no schema change 002.
Upgrade to release 1.1.0 first, then to 1.2.0. No schema change was applied.
```

<!-- gate: output -->
```text
1 bookstore-product-1.2.0 failed
columns: id, customer, amount
rows=1000 sum(amount)=48015.00
schema changes: 001-invoices
```

A post-install hook runs after the new Pods are applied, so this refusal
protects the data, not the running version. Going on to 1.1 from that failed
release was not run. The test also refuses the retry of a fresh 1.2 install that stopped between
`001` and `003`. That database holds no customer rows, so delete the claim and
install again.

**10e, fix B: every release carries all earlier changes in order.** The 1.2
package holds the files of 1.0, 1.1 and 1.2, and the hook applies whichever are
missing:

<!-- gate: output -->
```text
STATUS: deployed
columns: id, customer, amount_cents
rows=1000 sum(amount_cents)=4801500
schema changes: 001-invoices 002-amount-cents 003-drop-amount

check: straight from 1.0 the amounts survive: ok
```

Which to choose:

| Fix | Use it when | It costs |
|---|---|---|
| Carry every change | Each change is quick SQL that is safe to run back to back | A release keeps every old migration for as long as you support an upgrade from before it |
| Refuse and name the stop | A change needs the new code to run for a while, such as a long backfill, before the next one is safe | The customer upgrades twice |

GitLab publishes "required upgrade stops" for the second reason: versions you
must pass through, finishing their background migrations, before going on
([upgrade paths][gitlab]). Whichever you choose, rehearse every supported
starting version against data, and check the rows, not the exit code. Step 10b
exited with success.

### Cited, not run

- [Zarf][zarf] 1.2.0, a tool that builds and deploys packages for air-gapped
  environments. It has a command that looks for a chart's images
  ([find-images][findimg]). Compare its answer with your own render test.
- [Troubleshoot][tshoot] 0.135.2, which defines preflight checks and support
  bundles in YAML. Its [redactors][redact] run by default and you can add your
  own. Use it or your own program; the fixed list, the marker test and the
  index are the parts that matter.
- The three delivery models in the table under Mental model are reasoned, not
  run.
- A customer registry with TLS and a login. The lab's is plain HTTP.
- Scanning the images of a bundle for known vulnerabilities.
- Helm 4. The lab used Helm 3.22.1.
- Any Kubernetes version other than 1.37.0, although the product states 1.35
  to 1.37.
- The macOS arm64 path of the lab script.
- The collector's log of a container's previous run: no container restarted.

## Living with a product you cannot see

Three policies decide how much the rest of this costs you. None of them was
run. They are judgements, and you should make yours on purpose.

**No phoning home by default.** An install that calls you needs a route out
that the customer said it does not have, sends them data to review, and gives
your servers a path into their risk register. Customers who choose to host the
software often list "no call home" among their constraints ([Pydantic][pyd]).
If you offer usage reporting, make it off until they turn it on, show what it
would send, and make the product identical without it.

**A licence check must never stop a running product.** A check that calls out
fails in a cluster with no route out. A check that stops the product when a
date passes turns a late renewal or a wrong clock into the customer's outage,
and the support call into a dispute. Warn in the interface and the log, refuse
new things if the contract needs it (an upgrade is a natural place), and keep
serving what already runs.

**Say how many versions you support, and for how long.** Every supported
version is a starting point for an upgrade that you must rehearse, and an image
set that you must patch. A short window keeps that cheap; customers who upgrade
once a year need a long one. Choose a number, publish it, and name the oldest
version that may upgrade straight to the newest. Your range of Kubernetes
versions is the same kind of promise. Upstream patches each minor release for
about a year ([Kubernetes releases][rel]), and newer ones keep arriving:
1.38.0 came out on 2026-12-16, and this chapter's product, stating 1.35 to
1.37, refuses it until someone tests it. The skew rules for the cluster itself
are in
[19.07][c1907].

## How it works under the hood

**Digests and layouts.** An OCI image layout is a directory with an index and a
set of blobs, each named by the SHA-256 of its content. Checking that every
blob hashes to its name checks every layer of every image, with no registry.
Copying into a registry keeps the digest, so the manifest a node pulls is the
one you signed a checksum for.

**What the signature covers.** cosign signs one file, `SHA256SUMS`. That file
names every other file in the bundle, so one signature covers all of them. The
"none unlisted" check closes the gap of a file added beside the listed ones.

**Why the list is rendered and not parsed.** A template can build an image name
from several values, include it only when a flag is set, or put it in a hook.
Only `helm template` with those values says what would be pulled. Helm is not
supposed to contact the API server during `template`, so a chart that uses
`lookup` or depends on `.Capabilities` can render differently at the customer
([functions and pipelines][helmfn], [built-in objects][helmobj]). Render with
the capabilities you support, and keep `lookup` out of anything that decides an
image.

**SelfSubjectAccessReview.** It asks the API server whether the caller may do
one verb on one resource, with whatever authorization the cluster uses, and
changes nothing. `kubectl auth can-i` uses the same API
([checking API access][ssar]).

**The default StorageClass.** It is an annotation,
`storageclass.kubernetes.io/is-default-class: "true"`. Without a default, a
claim that names no class stays with none until one exists
([storage classes][sc]), and a StatefulSet's Pod stays `Pending` with it.

**Hooks and rollback.** Hook resources are not tracked as part of the release
([chart hooks][hooks]). That is why the chart sets a delete policy on its hook
Jobs, and why a rollback cannot be trusted to undo what a hook did.

## Production notes

> **In production:** Build the bundle in CI, once, from the commit you tag.
> Never rebuild a released version: a customer's checksum must mean one thing.

> **In production:** Keep the signing key where only the release job can use
> it, and plan how customers get a new public key before you need to.

> **In production:** Rescan the images of every supported release, not only the
> newest, and tell customers when one of them needs an upgrade.

> **In production:** Ship the preflight and the collector as one static binary
> each, and run both in your own CI against a broken cluster. A tool you only
> run when a customer is angry will not work then.

> **In production:** Agree how a support bundle is sent, who at your company may
> open it and when it is deleted. It still describes the customer's systems.

## Quick Reference

Placeholders, not captured output.

```bash
# Vendor: run the release checks, then build
go test ./internal/release/
cosign sign-blob --key <KEY> --signing-config <NO-LOG.json> \
  --bundle SHA256SUMS.sigstore.json SHA256SUMS

# Customer: check before use, with verify.sh and a key received separately.
# It checks the signature, every checksum, unlisted files and image blobs.
bash verify.sh <BUNDLE_DIR> <VENDOR.PUB>

# Installer, with the namespaced kubeconfig
preflight -kubeconfig <K> -namespace <NS> -manifest rendered.yaml \
  -size sizes/small.yaml -registry <URL> -images images.lock
collect -kubeconfig <K> -namespace <NS> -out support.tar.gz
```

`<NO-LOG.json>` is a signing config with no log service, made once with
`cosign signing-config create --out <NO-LOG.json>`.

Release checklist:

- [ ] The image list equals what every supported set of values renders.
- [ ] Each size's stated minimum equals what it renders to.
- [ ] Every setting the program reads is set by the chart.
- [ ] The bundle installs in a cluster with no route out.
- [ ] The install works with the namespaced Role and no more.
- [ ] Preflight on a broken cluster reports every problem in one run.
- [ ] Every supported starting version upgrades with its data intact, or is
      refused with the version to stop at.
- [ ] A planted secret appears zero times in the support bundle.
- [ ] The release notes say what cannot be rolled back.

## Test your understanding

1. Your install works in CI and hangs at a customer with no internet. The chart
   has not changed its Deployments. Where do you look, and what test would have
   found it?

    <details><summary>Show answer</summary>

    At images that no running Pod shows: hooks, init containers, optional
    parts. A test that renders every supported set of values and compares the
    images with the bundle's list.

    </details>

2. A customer's bundle passes `sha256sum -c`. Why is that not enough, and what
   must they already have for the next check to mean something?

    <details><summary>Show answer</summary>

    Whoever changed a file can rewrite the checksum list. The signature over
    the list must be checked with the vendor's public key, received earlier by
    another route than the bundle.

    </details>

3. A customer refuses to give the installer `cluster-admin`. What do you ask
   for, and what can that account still read?

    <details><summary>Show answer</summary>

    A file of cluster objects an administrator applies once, and a Role in one
    namespace (plus read on nodes and StorageClasses for preflight). It can
    still read every Secret of that namespace, so keep nothing else there.

    </details>

4. Preflight passes the admission check, yet the Pods cannot all be created.
   How?

    <details><summary>Show answer</summary>

    A dry run judges one Pod against the quota as it is now. All of them
    together may not fit. That is the room check's job, and it does not see
    other namespaces' use of the nodes.

    </details>

5. Your support collector's test greps the bundle for the planted password and
   finds nothing. Name one place it can still be.

    <details><summary>Show answer</summary>

    Anything encoded: a base64 value, or Helm's release Secret, which is also
    gzip compressed. Decode before you search, or do not collect it.

    </details>

6. A customer on 1.0 wants 1.2, and 1.1 held a backfill that takes hours. What
   should 1.2 do, and what can you promise about rollback?

    <details><summary>Show answer</summary>

    Refuse before changing anything and name 1.1 as the stop. After 1.2 has
    dropped the old column, a chart rollback does not bring the data back; only
    a restore does.

    </details>

## Rebuild it

Preflight passed the bundle that then hung in step 7, because it asked only
whether the listed images were in the registry. Add a check named `images` that
fails when the release renders an image whose repository and digest are not one
of the bundle's. The registry host is not compared, because preflight is given
the address as seen from the operator's machine. Acceptance checks, in
[`rebuild_test.go`][rbtest]:

- an image of the bundle, by digest, passes;
- an image from a public registry fails;
- the right repository with another digest fails;
- a tag instead of a digest fails;
- the init containers are checked too, and the other preflight tests still
  pass.

Work on a copy of the module. This runs on your machine, so you need Go 1.26 or
newer. From the repository root:

```bash
cp -R full-guide/examples/ship-to-customer ~/rebuild-07-10
bash full-guide/examples/ship-to-customer/rebuild/check.sh ~/rebuild-07-10
```

The second line fails until your check exists. The sealed answer is a patch,
base64 encoded in [`rebuild/answer/`][answer] so that you do not read it by
accident. To try it on your copy:

```bash
cat full-guide/examples/ship-to-customer/rebuild/answer/*.b64 | base64 -d |
  patch -p1 -d ~/rebuild-07-10
```

The answer was checked on a development machine and not in the recorded run,
so there is no output block for it.

## Further reading

- [Some customers can't use your cloud. Now what?][pyd]: one vendor's account
  of sizing presets, a release audit against the chart and support load.
- [Helm chart hooks][hooks]: order, waiting and what a release does not track.
- [Kubernetes API concepts, dry run][dryrun].
- [Zarf][zarf] and [Troubleshoot][tshoot]: tools for parts of this job.
- [GitLab upgrade paths][gitlab]: how a long-lived self-hosted product
  publishes its required stops.

[c1907]: ../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md
[pyd]: https://pydantic.dev/articles/some-customers-cant-use-your-cloud
[src]: ../examples/ship-to-customer/README.md
[transcript]: ../examples/security-lab/evidence/07-10.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53216304877
[admin]: ../examples/ship-to-customer/admin/cluster-admin.yaml
[simple]: ../examples/ship-to-customer/simple-collect.sh
[collect]: ../examples/ship-to-customer/internal/collect/collect.go
[rbtest]: ../examples/ship-to-customer/internal/preflight/rebuild_test.go
[answer]: ../examples/ship-to-customer/rebuild/answer/images.patch.b64
[oras]: https://oras.land/docs/commands/oras_cp/
[cosign]: https://docs.sigstore.dev/cosign/verifying/verify/
[rbacgp]: https://kubernetes.io/docs/concepts/security/rbac-good-practices/
[dryrun]: https://kubernetes.io/docs/reference/using-api/api-concepts/#dry-run
[hooks]: https://helm.sh/docs/topics/charts_hooks/
[helmsec]: https://helm.sh/docs/topics/advanced/
[helmfn]: https://helm.sh/docs/chart_template_guide/functions_and_pipelines/
[helmobj]: https://helm.sh/docs/chart_template_guide/builtin_objects/
[ssar]: https://kubernetes.io/docs/reference/access-authn-authz/authorization/#checking-api-access
[sc]: https://kubernetes.io/docs/concepts/storage/storage-classes/
[pgalter]: https://www.postgresql.org/docs/16/sql-altertable.html
[gitlab]: https://docs.gitlab.com/update/upgrade_paths/
[rel]: https://kubernetes.io/releases/
[zarf]: https://docs.zarf.dev/
[findimg]: https://docs.zarf.dev/commands/zarf_dev_find-images/
[tshoot]: https://troubleshoot.sh/docs/
[redact]: https://troubleshoot.sh/docs/redact/redactors/
