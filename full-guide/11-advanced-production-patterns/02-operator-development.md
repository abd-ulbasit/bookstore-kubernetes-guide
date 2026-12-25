# 02: Operator development

> [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) *consumed* an
> operator (CloudNativePG's `Cluster`); this chapter **builds one** with
> **Kubebuilder**, a real `BookstoreTenant` CRD
> (`bookstore.example.com`, `v1alpha1` spoke + `v1beta1` hub for the conversion
> story, cluster-scoped) whose controller reconciles a minimal
> **restricted-PSA** slice (Namespace + Deployment + Service + ConfigMap) into
> a per-tenant namespace: the full Kubebuilder layout (`PROJECT`, `api/`,
> `internal/controller/`, `config/`, `Makefile`), `make manifests generate`,
> the **reconcile loop** (level-triggered, idempotent, owner references for GC,
> `CreateOrUpdate`), **finalizers** (clean state GC can't), **status
> conditions + `.status.observedGeneration` + Events**, the
> **v1alpha1→v1beta1 conversion webhook** (hub/spoke), **envtest** unit tests,
> RBAC markers, and packaging (Helm/OLM overview), real controller-runtime Go
> in [`examples/bookstore/operator/`](../examples/bookstore/operator/README.md),
> `go vet`-clean and passing its envtest suite, explicitly **contrasted** with
> "consuming an operator" so this deepens [Part 08
> ch.05](../08-day-2-operations/05-operators-and-crds.md) rather than repeating
> it.

**Estimated time:** ~90 min read · half-day hands-on

**Lab tier:** A (kind). Run the lab only against a cluster you own. The Go
steps before step 0 need no cluster (Go 1.26 or newer).

**Prerequisites:** [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md): consumer-side operator pattern this chapter deepens to producer side · [Part 11 ch.01](01-admission-webhooks.md): webhook plumbing reused for the conversion webhook · Go 1.26 or newer, and [the Go section](#before-step-0-the-go-a-controller-is-written-in) if you do not read Go yet

**You'll know after this:**

- lay out a Kubebuilder project (PROJECT, api/, internal/controller/, config/)
- write a level-triggered, idempotent reconcile loop with owner references
- use finalizers + status conditions + observedGeneration + Events correctly
- build a v1alpha1→v1beta1 conversion webhook (hub/spoke)
- write envtest unit tests against an embedded apiserver
- read and write the Go a controller uses: errors, interfaces, contexts,
  goroutines, a table test and the race detector

<!-- tags: platform-engineering, operators, crds, day-2 -->

## Why this exists

[Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) made the
operator pattern concrete from the **consumer** side: install CloudNativePG via
its chart, `kubectl apply` a `Cluster`, watch its controller do the DBA job. It
ended on a deliberately deferred thread:

> *"build a CRD/operator only when buying genuinely doesn't fit … the pattern
> (CRD + controller-runtime reconcile loop) is also how **you** encode **your**
> org's operational knowledge (a "TenantEnvironment" CRD)… treat your
> controller as production software."*

This chapter is that thread, executed. It is the **producer** side of the exact
same pattern, and the contrast is the point; stated up front so the two
chapters do not blur:

| | [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md): *consume* | **This chapter: *build*** |
|---|---|---|
| Artifact | someone else's CRD + controller (CNPG) | **your** CRD + controller (`BookstoreTenant`) |
| You write | a `Cluster` CR (YAML) | the **Go reconcile loop**, CRD schema, conversion, RBAC |
| Effort/risk | install + operate a mature operator | author + test + version + operate software you own |
| The lesson | build-vs-buy → **buy** failover/PITR | build-vs-buy → **build** only your *own* domain logic |

You build an operator when **no mature operator encodes your domain**: here, a
soft-multi-tenancy primitive: "give a tenant their own isolated, hardened slice
of the platform" (the [Part 08
ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
namespace+quota+RBAC stack, but **as a single declarative `kubectl apply`**
with a controller that keeps it true and cleans it up). That is org-specific;
nobody ships it. Build-vs-buy still **strongly favours buy** for the hard
stateful systems ([Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md)); this chapter is the
*other* case, done with the same rigor a service gets. The reference is
*Kubernetes Patterns* ch.27 (Controller) + ch.28 (Operator), and the Kubebuilder
book.

## Mental model

**Kubebuilder scaffolds the [Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md) machinery for *your*
type: a CRD (the new API noun), a controller-runtime *manager* hosting your
reconcile loop, and the wiring (scheme, RBAC, webhooks, manifests). You fill in
exactly one function, `Reconcile`, plus the API types; the framework does
watches, caching, work-queues, leader election, and the webhook server.**

- **CRD = your API type; controller = the loop that makes it true**; identical
  to [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md). What is
  *new* here: **you author the OpenAPI schema** (Go structs + `kubebuilder`
  markers → `make manifests`), **you write `Reconcile`**, and **you own the
  versioning**.
- **`Reconcile(ctx, req)` is the whole controller.** controller-runtime hands
  you a `NamespacedName` (namespace empty for this cluster-scoped CR); you
  `Get` the CR, drive the world toward `.spec`
  (idempotently, via `CreateOrUpdate`), write `.status`, and return
  `(Result, error)`. A returned error → exponential-backoff requeue;
  `Result{RequeueAfter: d}` → time-based requeue. The loop is **level-triggered**
  (always reconciles the *current* desired state from the informer cache, so a
  missed/duplicate event is harmless) and **must be idempotent** (reconciling
  an already-correct CR is a no-op).
- **Owner references = automatic GC; finalizers = the cleanup GC can't do.**
  Stamp each child with `SetControllerReference(cr, child, scheme)` and deleting
  the CR cascades to the children (the apiserver's GC, the [Part 00
  ch.06](../00-foundations/06-declarative-api-model.md) `ownerReferences`). A
  **finalizer** is a string on `.metadata.finalizers` that *blocks* actual
  deletion (the apiserver only sets `deletionTimestamp`) until your controller
  does pre-delete work GC cannot express, such as releasing an external
  resource or a billing record, then removes the finalizer. Owner scope
  matters: a namespaced owner can only own objects in its own namespace, while
  a cluster-scoped owner can own cluster-scoped objects and namespaced ones in
  any namespace. `BookstoreTenant` is cluster-scoped for that reason, since it
  owns a Namespace and the objects inside it.
- **`.status` is observed state, and `observedGeneration` is the freshness
  bit.** The controller writes `.status` (via the **status subresource**, so it
  never fights a user editing `.spec`): `Conditions` (`Ready`/`Degraded` via
  `meta.SetStatusCondition`), a coarse `phase`, and
  `.status.observedGeneration = .metadata.generation` so a client can tell
  "the controller has processed *this* spec" from a stale status. **Events**
  (`Recorder.Eventf(obj, related, type, reason, action, note)`, the
  `events.k8s.io` recorder) narrate *why* for `kubectl describe`.
- **Multiple API versions need conversion; hub-and-spoke makes it O(N).**
  Ship `v1alpha1` and `v1beta1`? Pick one **hub** (the storage version;
  here **`v1beta1`**); every other version is a **spoke** implementing
  `ConvertTo`/`ConvertFrom` *the hub*. The apiserver calls the operator's
  `/convert` endpoint on any read/write of a non-storage version and routes
  everything *through* the hub, so N versions need **N−1** conversions, not
  N². This mirrors the built-in API lifecycle from [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md).

The trap to keep in view (the [Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md) warning, from the
*inside*): **an operator you build is production software you now run**: a
Deployment with RBAC, a CRD with a version/conversion story, leader election,
bounded reconcile, tested idempotency. Kubebuilder removes the boilerplate, not
the responsibility. This chapter's operator is *deliberately tiny* (the
reconciled workload is a public `pause` image; the *machinery* is the lesson,
not the payload) precisely so the production-grade scaffolding is visible
without a distracting domain.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| E8: the controller's own RBAC grant is wider than its reconcile loop, so a compromised operator acts anywhere the grant reaches | Markers grant only the verbs the loop calls, and the generated role is read before it ships ([RBAC](#3-rbac-the-markers-the-role-and-a-wide-marker)) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) for RBAC; the namespace scope left over is [05.07](../05-security/07-admission-control-and-policy-as-code.md) |

The webhook threats (T5, E7, EP9) belong to [11.01](01-admission-webhooks.md).
The tenant Pod the operator emits holds the
[01.01 baseline](../01-core-workloads/01-pods.md#baseline).

## Diagrams

### Diagram A, the reconcile loop: watch → queue → reconcile(diff→act) → status (Mermaid)

```mermaid
flowchart TB
    subgraph api["kube-apiserver (serves BookstoreTenant like a built-in)"]
      crd["CustomResourceDefinition<br/>bookstore.example.com<br/>v1alpha1 (spoke) + v1beta1 (hub/storage)<br/>OpenAPI schema + status subresource"]
      cr[("BookstoreTenant/acme (cluster-scoped)<br/>.spec = desired (tenantName, replicas, tier)<br/>.status = observed (operator writes)")]
      conv["/convert webhook<br/>v1alpha1 &lt;-&gt; v1beta1 hub"]
      crd --> cr
      cr -. non-storage version r/w .-> conv
    end

    subgraph mgr["controller-runtime manager (bookstore-operator-system ns)"]
      inf["informer + cache<br/>(SharedIndexInformer, one watch)"]
      wq["work-queue<br/>(rate-limited, dedup'd keys)"]
      rec["Reconcile(ctx, req):<br/>Get CR -> if deleting: finalize -><br/>ensure finalizer -> CreateOrUpdate children<br/>-> write .status (conditions, observedGeneration)<br/>(level-triggered, idempotent)"]
      le["leader election (Lease)<br/>1 active replica"]
      inf --> wq --> rec
      rec -->|"observe + Status().Update"| cr
      cr -->|"watch event -> enqueue key"| inf
      le -.-> rec
    end

    subgraph world["bookstore-tenant-acme namespace (PSA restricted, operator-created, ownerRef -> CR)"]
      cm["ConfigMap tenant-config<br/>(ownerRef -> CR; GC'd on delete)"]
      svc["Service tenant"]
      dep["Deployment tenant<br/>(restricted SC: runAsNonRoot,<br/>UID 65535, drop ALL, RO root FS)"]
    end
    rec -->|"act: CreateOrUpdate + ownerRef"| world
    world -->|"Owns(): child change -> enqueue owner"| inf
```

### Diagram B: Kubebuilder project tree (ASCII)

```
 examples/bookstore/operator/  (Kubebuilder Go layout v4) ──────────────────
 ├── PROJECT                 project metadata (domain, group, versions, webhooks)
 ├── Makefile                manifests / generate / vet / test / docker-build / deploy
 │                           (pins controller-gen, kustomize, setup-envtest)
 ├── Dockerfile              distroless static nonroot  (== app/catalog pattern)
 ├── go.mod / go.sum         controller-runtime v0.25 + k8s.io v0.37 (K8s v1.37)
 ├── cmd/
 │   └── main.go             manager: scheme + controller + webhooks + leader-elect
 ├── api/
 │   ├── v1alpha1/           SPOKE
 │   │   ├── bookstoretenant_types.go        (size: s|m|l)
 │   │   ├── bookstoretenant_conversion.go   ConvertTo/From the v1beta1 hub
 │   │   ├── groupversion_info.go
 │   │   └── zz_generated.deepcopy.go        (make generate)
 │   └── v1beta1/            HUB + STORAGE
 │       ├── bookstoretenant_types.go        (tier: small|medium|large) + Hub()
 │       ├── groupversion_info.go
 │       └── zz_generated.deepcopy.go
 ├── internal/
 │   ├── controller/
 │   │   ├── bookstoretenant_controller.go   THE RECONCILE LOOP (+ finalizer,
 │   │   │                                   ownerRefs, CreateOrUpdate, status)
 │   │   ├── suite_test.go                   envtest harness (real apiserver+etcd)
 │   │   └── bookstoretenant_controller_test.go   behavioural tests
 │   └── webhook/v1/         (ch.01) mutating + validating Pod webhooks
 └── config/
     ├── crd/                the CRD (scope: Cluster, v1beta1 storage); patches/ add
     │                       the conversion webhook and CA injection
     ├── rbac/               ClusterRole from markers, leader-election Role, bindings, SA
     ├── manager/            restricted-compliant manager Deployment + own ns
     ├── webhook/            (ch.01) Mutating/ValidatingWebhookConfiguration
     ├── certmanager/        serving cert (cert-manager) for the webhooks
     ├── apf/                (ch.03) FlowSchema + PriorityLevelConfiguration
     ├── samples/            sample CR (v1beta1 + v1alpha1)
     └── default/            kustomize overlay (make deploy)

  ON DISK: this whole tree is NEW and PURELY ADDITIVE — it touches no
  canonical Bookstore manifest, no Helm chart, no Kustomize overlay, and no
  operators/cnpg-* file (Part 08 ch.05 is left exactly as it was).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter authors the **new**
[`examples/bookstore/operator/`](../examples/bookstore/operator/README.md) tree
(shared with [ch.01](01-admission-webhooks.md)/[ch.03](03-api-priority-and-fairness.md)).
It does **not** modify any canonical Bookstore manifest, Helm chart, Kustomize
overlay, the `operators/cnpg-*` files, or any other `examples/bookstore/**`
file: purely additive, the Gateway-vs-Ingress / CloudNativePG precedent.

We will: (0a to 0f) the Go a controller is written in, with no cluster; then
(0) read the Kubebuilder layout and how it was scaffolded; (1) the API types
and `make manifests generate`; (2) build, **vet** and **envtest** the
controller (no cluster); (3) read the RBAC the markers generate, and what a
wide marker would grant; (4) install it on a kind cluster and watch a
`BookstoreTenant` reconcile, self-heal and finalize; (5) the v1alpha1→v1beta1
**conversion webhook** in action; (6) the CRD-intrinsic dry-run note; (7)
packaging.

### Before step 0: the Go a controller is written in

Before step 0 you read Go, not Kubernetes. This section covers the parts of Go
that the operator is written in: errors, interfaces, contexts, goroutines,
tests and the race detector. If you already read Go, skim it. Step 2 and the
finalizer path use the same ideas, and the rest of the chapter assumes you can
follow a `Reconcile` function.

You need Go 1.26 or newer. The operator's `go.mod` declares `go 1.26.0`, and
the repository's devcontainer pins `go 1.26.12`. The `go` line in a `go.mod`
is a minimum. With the default `GOTOOLCHAIN=auto`, an older `go` command
downloads the toolchain that line asks for ([toolchain docs][go-toolchain]).
The lab script sets `GOTOOLCHAIN=local` instead, so the `go` on your PATH is
the one that runs. If that `go` is missing or older than 1.26, the script
downloads the pinned 1.26.12 release and checks its SHA-256 first. That path
did not run on the recording, which is listed under "Cited, not run" below.

**Run it with its script.** The blocks of steps 0a to 0f show what
[labs/11-02-go.sh](../examples/security-lab/labs/11-02-go.sh) runs, so do not
paste them as they stand. The lab uses no cluster. Run it from `full-guide/`,
or from anywhere in a checkout of the guide:

```sh
bash examples/security-lab/labs/11-02-go.sh
```

It never calls `kubectl`, `kind` or `docker`. The recorded run's header says
"a kind cluster of 0 nodes". That is the job's own wording for a run that had
no cluster, so no cluster was made. The first step prints the Go version:

```sh
go version
```

<!-- gate: output -->
```text
go version go1.26.12 linux/amd64
```

The script writes its Go files into a scratch directory with heredocs and
deletes the directory on exit. This section quotes the parts that matter. To
follow by hand, copy the files out of the script into an empty directory, and
set `OP` first, from `full-guide/`. The commands below use it for the
operator's module:

```sh
OP=$PWD/examples/bookstore/operator
```

The script sets `GOPATH` and `GOCACHE` to folders of its own. By hand, set
them to the ones your `go` uses before the footprint command below:

```sh
export GOPATH="$(go env GOPATH)" GOCACHE="$(go env GOCACHE)"
```

The lab ends with its footprint. Both commands are in the script, and the
output of the run is below.

```sh
echo "Go module cache: $(du -sk "$GOPATH" | awk '{printf "%d MiB", $1/1024}'), build cache: $(du -sk "$GOCACHE" | awk '{printf "%d MiB", $1/1024}')"
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
```

<!-- gate: output -->
```text
Go module cache: 36 MiB, build cache: 120 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=4
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

The module cache held 36 MiB and the build cache 120 MiB. No Pod or container
was started. The memory pressure file shows a total stall of 4 microseconds,
so the host was not under memory pressure.

#### 0a. A module

A Go program lives in a module, a directory with a `go.mod` file. The file
names the module's path and the Go version it needs. The lab makes a new
module and sets its `go` line:

```sh
go mod init example.invalid/p11-02-go && go mod edit -go=1.26 && cat go.mod
```

<!-- gate: output -->
```text
go: creating new go.mod: module example.invalid/p11-02-go
module example.invalid/p11-02-go

go 1.26
```

Since Go 1.21 the `go` line is a mandatory minimum. A `go 1.26` line means
the module needs Go 1.26 or newer, and older toolchains refuse to use it
([go.dev/ref/mod][go-mod]). The `toolchain` line is only a suggestion. It
names the toolchain the main module prefers, and it has an effect only for
the module you build, not for its dependencies.

`go.sum` holds the expected hashes of the modules that go.mod requires, and a
download that does not match one is a security error. The lab prints a line
that depends on that check in 0f.
[18.05](../18-devsecops-practice/05-dependency-attacks-and-update-automation.md)
teaches `go.sum`, the checksum database and `GONOSUMDB`. To read the versions the
operator uses, run `go list -m` in its module:

```sh
(cd "$OP" && go list -m -f '{{.Path}} {{.Version}}' k8s.io/client-go sigs.k8s.io/controller-runtime)
```

<!-- gate: output -->
```text
k8s.io/client-go v0.37.2
sigs.k8s.io/controller-runtime v0.25.2
```

These are the versions the operator pins, and the rest of the chapter uses
them. A `replace` directive points a module at other contents, and `go work`
joins several modules in one build. The lab uses neither, and both are cited
under "Cited, not run".

#### 0b. Errors, an interface and a table test

`reconcile.go` is a small copy of the first lines of the operator's
`Reconcile`. The lab prints the whole file with `cat`. The code below leaves
out the package line and the imports.

```go
// ErrNotFound plays the part of a NotFound API error: a sentinel value.
var ErrNotFound = errors.New("not found")

// Getter is declared here, by the code that uses it, and has one method. The
// real reconciler embeds client.Client, which is an interface too, so a unit
// test could pass it a client from controller-runtime's client/fake package.
type Getter interface {
    Get(ctx context.Context, name string) (string, error)
}

// TenantError adds the tenant's name and still unwraps to its cause.
type TenantError struct {
    Tenant string
    Err    error
}

func (e *TenantError) Error() string { return "tenant " + e.Tenant + ": " + e.Err.Error() }
func (e *TenantError) Unwrap() error { return e.Err }

// IgnoreNotFound is client.IgnoreNotFound: a deleted object is not an error.
func IgnoreNotFound(err error) error {
    if errors.Is(err, ErrNotFound) {
        return nil
    }
    return err
}

// Reconcile is the first lines of the operator's Reconcile, in miniature.
func Reconcile(ctx context.Context, g Getter, name string) error {
    if _, err := g.Get(ctx, name); IgnoreNotFound(err) != nil {
        return &TenantError{Tenant: name, Err: fmt.Errorf("get: %w", err)}
    }
    return nil
}
```

Four ideas are in that code.

- **A sentinel error.** `ErrNotFound` is one value, made once with
  `errors.New`. Code compares against the value, never against the text.
- **Wrapping.** `fmt.Errorf("get: %w", err)` keeps `err` inside the new error.
  `errors.Is` looks through the chain, so the caller still finds
  `ErrNotFound`. It matches by equality or by an `Is` method
  ([pkg.go.dev/errors][go-errors]).
- **A type with `Unwrap`.** `*TenantError` adds the tenant's name and returns
  its cause from `Unwrap`. The type is `*TenantError`, a pointer, because its
  methods have pointer receivers (`func (e *TenantError)`), so only the
  pointer has `Error` and `Unwrap`. So `errors.Is` sees through it. In the test,
  `errors.AsType[*TenantError]` asks for the type and returns the value with a
  `bool`. It is the generic form of `errors.As`, new in Go 1.26
  ([go.dev/doc/go1.26][go126]).
- **An interface where it is used.** `Getter` is declared in the file that
  needs it, not in the package that implements it. The test hands `Reconcile`
  a fake that has one method. The real reconciler embeds `client.Client`,
  which is an interface too, so a unit test could pass it
  `fake.NewClientBuilder()` from
  [`sigs.k8s.io/controller-runtime/pkg/client/fake`][cr-fake]. This guide's
  tests use envtest instead, in step 2.

The test is `reconcile_test.go`, again without its package line and imports:

```go
type fakeGetter struct{ err error }

func (f fakeGetter) Get(context.Context, string) (string, error) { return "Ready", f.err }

func TestReconcile(t *testing.T) {
    errBoom := errors.New("backend down")
    tests := []struct {
        name   string
        getErr error
        want   error // nil means Reconcile returns nil; else it must wrap want
    }{
        {"found", nil, nil},
        {"deleted is ignored", fmt.Errorf("fake: %w", ErrNotFound), nil},
        {"backend down", errBoom, errBoom},
        {"cancelled", context.Canceled, context.Canceled},
    }
    for _, tc := range tests {
        t.Run(tc.name, func(t *testing.T) {
            err := Reconcile(t.Context(), fakeGetter{tc.getErr}, "acme")
            if tc.want == nil {
                if err != nil {
                    t.Fatalf("Reconcile() = %v, want nil", err)
                }
                return
            }
            if !errors.Is(err, tc.want) {
                t.Fatalf("Reconcile() = %v, want it to wrap %v", err, tc.want)
            }
            if te, ok := errors.AsType[*TenantError](err); !ok || te.Tenant != "acme" {
                t.Fatalf("no *TenantError for acme in %v", err)
            }
        })
    }
}
```

The table has one row per case, and each row has a name. `t.Run` makes every
row a subtest, so a failure names its row. Since Go 1.22 each loop iteration
has its own `tc`, so the closure captures the current row, and no copy of
`tc` is needed ([go.dev/doc/go1.22][go122]). `t.Context()`, new in Go 1.24,
returns a context that is cancelled when the test ends, before its cleanup
functions run ([go.dev/doc/go1.24][go124]).

The same shapes are in step 2. Its `Reconcile` returns
`client.IgnoreNotFound(err)` after the `Get`, which turns a deleted object
into no error. The real function is printed in 0f. In the operator's
`bookstoretenant_controller.go`, the finalizer path wraps its error with
`fmt.Errorf("finalize: %w", err)`, the same `%w` wrap as `get: %w` above. The
skeleton in the Quick Reference shows it too.

Run the test:

```sh
go test -v -run TestReconcile ./...
```

<!-- gate: output -->
```text
=== RUN   TestReconcile
=== RUN   TestReconcile/found
=== RUN   TestReconcile/deleted_is_ignored
=== RUN   TestReconcile/backend_down
=== RUN   TestReconcile/cancelled
--- PASS: TestReconcile (0.00s)
    --- PASS: TestReconcile/found (0.00s)
    --- PASS: TestReconcile/deleted_is_ignored (0.00s)
    --- PASS: TestReconcile/backend_down (0.00s)
    --- PASS: TestReconcile/cancelled (0.00s)
PASS
ok      example.invalid/p11-02-go   0.003s
```

All four subtests pass. Their names print with underscores in place of
spaces.

#### 0c. A failing row names itself

This failure is a deliberate action. The lab's `bad_test.go` has two rows
that matter here. The first row passes one value, `errBoom`, as the error and
as the expectation. The second row makes two separate errors with the same
text, `backend down`. The test uses `errBoom` and not `ErrNotFound` on
purpose: `Reconcile` ignores `ErrNotFound` and returns nil, and the test only
calls `errors.Is` when the error is not nil, so a row with `ErrNotFound` would
pass without comparing anything. The `sed` command prints the declaration and
the two rows:

```sh
sed -n '/errBoom :=/p;/same value/,/new value/p' bad_test.go
```

<!-- gate: output -->
```text
    errBoom := errors.New("backend down")
        {"same value", errBoom, errBoom},
        {"same text, new value", errors.New("backend down"), errors.New("backend down")},
```

Then the lab runs the test. The first row passes, because `errors.Is` finds
the same value. Only the second row fails:

```sh
go test -run TestSameTextOtherValue ./...
```

<!-- gate: output -->
```text
--- FAIL: TestSameTextOtherValue (0.00s)
    --- FAIL: TestSameTextOtherValue/same_text,_new_value (0.00s)
        bad_test.go:22: Reconcile() = tenant acme: get: backend down, want it to wrap backend down
FAIL
FAIL    example.invalid/p11-02-go   0.003s
FAIL
[exit 1]
```

`errors.New` makes a new value on every call, and `errors.Is` compares values.
The two `backend down` errors print the same text, but they are different
values, so `errors.Is` is false. The failure line names the row,
`same_text,_new_value`, where the spaces in the row name became underscores.
It also prints both messages, and they read the same, so the text alone does
not show why the check failed. The `[exit 1]` line marks the non-zero exit.
The lab script still exits 0, because the failure is expected. The rule is to
compare with a sentinel value or match a type with `errors.AsType`, and never
to compare the text.

#### 0d. Contexts, goroutines and channels

A controller runs several goroutines: the workers that reconcile, a timer for
resync, and the informers that feed the queue. Each one has to stop when the
manager shuts down. The Go pattern for that is to pass a `context.Context` and
select on `ctx.Done()`. The operator's `cmd/main.go` follows it: it starts the
manager with `mgr.Start(ctrl.SetupSignalHandler())`, and the argument to
`Start` is a context. The lab's `worker.go` has two functions in miniature.

`Resync` is a periodic resync. A ticker fires every `period`, and the loop
returns when the context is cancelled:

```go
// Resync calls fn every period until ctx is cancelled: a controller's resync.
func Resync(ctx context.Context, period time.Duration, fn func(context.Context)) error {
    t := time.NewTicker(period)
    defer t.Stop()
    for {
        select {
        case <-ctx.Done():
            return ctx.Err()
        case <-t.C:
            fn(ctx)
        }
    }
}
```

`Pool` is a fixed number of workers. Its `n` goroutines take keys from a
channel until the channel closes or the context is cancelled. This is the
shape of `MaxConcurrentReconciles`, the number of reconciles that run at once.
That field defaults to 1 in controller-runtime v0.25.2
([controller.Options][cr-options]).

```go
// Pool is MaxConcurrentReconciles in miniature: n goroutines take keys from a
// channel (standing in for the work queue) until it closes or ctx is
// cancelled.
func Pool(ctx context.Context, keys <-chan string, n int, handle func(context.Context, string) error) error {
    var (
        mu   sync.Mutex
        errs []error
        wg   sync.WaitGroup
    )
    for range n {
        wg.Go(func() {
            for {
                select {
                case <-ctx.Done():
                    return
                case k, ok := <-keys:
                    if !ok {
                        return
                    }
                    if err := handle(ctx, k); err != nil {
                        mu.Lock()
                        errs = append(errs, fmt.Errorf("%s: %w", k, err))
                        mu.Unlock()
                    }
                }
            }
        })
    }
    wg.Wait()
    return errors.Join(append(errs, ctx.Err())...) // Join drops nil values
}
```

A channel is not the controller-runtime work queue, and `Pool` shows only the
worker lifecycle: `n` goroutines, a context and `errors.Join`. The real queue
keeps one entry for a key that is added several times before it is taken, and
it does not hand a key to a second worker between `Get` and `Done`, so a
reconciler needs no lock per object even when `MaxConcurrentReconciles` is
above 1 ([workqueue][cg-queue-pkg]). `Pool` has neither guarantee. If the same
key is sent twice, two workers can run it at the same time.

`sync.WaitGroup.Go`, new in Go 1.25, starts a goroutine and counts it, so
`wg.Wait` needs no separate `Add` and `Done` ([go.dev/doc/go1.25][go125]). The
mutex guards `errs`, which the workers share. `errors.Join` returns one error
that wraps the list and drops the nil values, so the last line returns nil
when nothing failed and `ctx.Err()` is nil.

Three rules for contexts apply here ([pkg.go.dev/context][go-context]). The
context is the first parameter. It is never stored in a struct. A cancel
function from `WithCancel` must be called, or the child context lives until
its parent is cancelled.

The tests use `testing/synctest`, generally available since Go 1.25
([pkg.go.dev/testing/synctest][go-synctest]). `synctest.Test` runs its
function in a bubble with a fake clock. The clock moves forward only when
every goroutine in the bubble is durably blocked. So the 35 seconds in the
resync test pass on the fake clock, and the test reports `0.00s`. The test
expects 3 ticks, at 10, 20 and 30 seconds:

```go
func TestResyncStopsOnCancel(t *testing.T) {
    synctest.Test(t, func(t *testing.T) { // time.Sleep below runs on a fake clock
        ctx, cancel := context.WithCancel(context.Background())
        ticks, done := 0, make(chan error)
        go func() { done <- Resync(ctx, 10*time.Second, func(context.Context) { ticks++ }) }()
        time.Sleep(35 * time.Second)
        cancel()
        if err := <-done; !errors.Is(err, context.Canceled) {
            t.Fatalf("Resync() = %v, want context.Canceled", err)
        }
        if ticks != 3 {
            t.Fatalf("ticks = %d, want 3 (at 10s, 20s, 30s)", ticks)
        }
    })
}
```

`synctest.Wait` blocks until the other goroutines in the bubble are durably
blocked. In the pool test it waits until the three workers wait on the empty
channel, and then the test cancels:

```go
func TestPoolStopsOnCancel(t *testing.T) {
    synctest.Test(t, func(t *testing.T) {
        ctx, cancel := context.WithCancel(context.Background())
        done := make(chan error)
        go func() {
            done <- Pool(ctx, make(chan string), 3, func(context.Context, string) error { return nil })
        }()
        synctest.Wait() // all three workers now wait on the empty queue
        cancel()
        if err := <-done; !errors.Is(err, context.Canceled) {
            t.Fatalf("Pool() = %v, want context.Canceled", err)
        }
    })
}
```

The file also has `TestPoolCollectsErrors`, which feeds six keys to three
workers and expects the one error from key `c`. The run below also runs
`go vet`, which since Go 1.25 checks for a misplaced `WaitGroup.Add` call.

```sh
go vet ./... && go test -race -v -run 'Resync|Pool' ./...
```

<!-- gate: output -->
```text
=== RUN   TestResyncStopsOnCancel
--- PASS: TestResyncStopsOnCancel (0.00s)
=== RUN   TestPoolCollectsErrors
--- PASS: TestPoolCollectsErrors (0.00s)
=== RUN   TestPoolStopsOnCancel
--- PASS: TestPoolStopsOnCancel (0.00s)
PASS
ok      example.invalid/p11-02-go   1.015s
```

Two things are not shown here. Signal handling is in
[01.02](../01-core-workloads/02-health-and-lifecycle.md), which shows the
catalog app logging its `SIGTERM` handler firing. The handler itself is
`signal.Notify` in [`catalog/main.go`][catalog-main] in the Bookstore app.
`context.WithCancelCause` and `context.AfterFunc` are listed in
[pkg.go.dev/context][go-context], and this lab does not use them.

#### 0e. The race detector

This failure is a deliberate action too. `racy_test.go` starts four
goroutines. Each adds one to a shared `int` 100000 times, with no lock:

```go
func TestRacyCount(t *testing.T) {
    var n int
    var wg sync.WaitGroup
    for range 4 {
        wg.Go(func() {
            for range 100000 {
                n++
            }
        })
    }
    wg.Wait()
}
```

A plain run passes. The test has no assertion, so the wrong count is never
checked:

```sh
go test -run TestRacyCount ./...
```

<!-- gate: output -->
```text
ok      example.invalid/p11-02-go   0.005s
```

The same test under the race detector. The `grep` keeps the report's header
lines, and the `sed` replaces addresses and goroutine numbers, so the output
reads the same on every run:

```sh
(set -o pipefail; go test -race -run TestRacyCount ./... 2>&1 |
  grep -E 'WARNING: DATA RACE|^(Write|Read|Previous write) at|race detected|^--- FAIL|^FAIL' |
  sed -E 's/0x[0-9a-f]+/0xADDR/g; s/goroutine [0-9]+/goroutine N/')
```

<!-- gate: output -->
```text
WARNING: DATA RACE
Read at 0xADDR by goroutine N:
Previous write at 0xADDR by goroutine N:
WARNING: DATA RACE
Write at 0xADDR by goroutine N:
Previous write at 0xADDR by goroutine N:
--- FAIL: TestRacyCount (0.01s)
    testing.go:1712: race detected during execution of test
FAIL
FAIL    example.invalid/p11-02-go   0.018s
FAIL
[exit 1]
```

The detector reports two accesses to the same address from different
goroutines, and the test fails with `race detected during execution of test`.
The `[exit 1]` line marks the non-zero exit.

The fix is an atomic counter. The lab rewrites the file with `sed -i.bak` (portable to macOS): `var n
int` becomes `var n atomic.Int64`, `n++` becomes `n.Add(1)`, and the
`sync/atomic` import is added. Then it prints the two changed lines and runs
the race test again:

```sh
sed -n '/var n/p;/n.Add/p' racy_test.go
go test -race -run TestRacyCount ./...
```

<!-- gate: output -->
```text
    var n atomic.Int64
                n.Add(1)
ok      example.invalid/p11-02-go   1.097s
```

The race run after the fix ends with `ok`. The race detector needs cgo. Off
macOS it also needs a C compiler, and the runner had one. The detector costs 5
to 10 times the memory and 2 to 20 times the time of a plain run
([go.dev/doc/articles/race_detector][go-race]). Run it in CI on the unit
tests, not in the controller image. [15.02][ch-cicd] has the pipeline that
runs it. The goroutine leak profile was experimental in Go 1.26
(`GOEXPERIMENT=goroutineleakprofile`) and is generally available in Go 1.27,
where that GOEXPERIMENT is deleted. This section does not use it
([go.dev/doc/go1.26][go126], [go.dev/doc/go1.27][go127]).

#### 0f. Reading client-go and controller-runtime

`go mod download` fetches the modules at the versions go.mod requires, and
checks each download against the hash in `go.sum`. The
`echo` after it runs only when the download succeeded, so the line below means
the `go` command accepted the hashes. After that, `go doc` reads their
declarations and comments from the module cache, with no clone:

```sh
(cd "$OP" && go mod download k8s.io/client-go sigs.k8s.io/controller-runtime && echo downloaded, checked against go.sum)
```

<!-- gate: output -->
```text
downloaded, checked against go.sum
```

The first lookup is the reconciler's contract:

```sh
(cd "$OP" && go doc sigs.k8s.io/controller-runtime/pkg/reconcile TypedReconciler | grep -v '^    ')
```

<!-- gate: output -->
```text
package reconcile // import "sigs.k8s.io/controller-runtime/pkg/reconcile"

type TypedReconciler[request comparable] interface {
    // Reconcile performs a full reconciliation for the object referred to by the Request.
    //
    // If the returned error is non-nil, the Result is ignored and the request will be
    // requeued using exponential backoff. The only exception is if the error is a
    // TerminalError in which case no requeuing happens.
    //
    // If the error is nil and the returned Result has a non-zero result.RequeueAfter, the request
    // will be requeued after the specified duration.
    //
    // If the error is nil and result.RequeueAfter is zero and result.Requeue is true, the request
    // will be requeued using exponential backoff.
    Reconcile(context.Context, request) (Result, error)
}
```

The comment says that a non-nil error requeues the request with exponential
backoff, and that `RequeueAfter` requeues it after the duration.
`reconcile.Reconciler` is an alias for `TypedReconciler[Request]`
([pkg.go.dev/reconcile][cr-reconciler]). The square brackets in
`TypedReconciler[request comparable]` are a type parameter with a constraint:
`request` stands for any type whose values can be compared with `==`, and
`TypedReconciler[Request]` fills it in with the concrete `Request` type. The
alias gives that filled-in form a short name. The same reading applies to
`TypedInterface[T comparable]` below. When a controller behaves oddly,
read this comment before a blog post.

The second lookup is the function from 0b, with `-src` to print its body:

```sh
(cd "$OP" && go doc -src sigs.k8s.io/controller-runtime/pkg/client IgnoreNotFound)
```

<!-- gate: output -->
```text
package client // import "sigs.k8s.io/controller-runtime/pkg/client"

// IgnoreNotFound returns nil on NotFound errors.
// All other values that are not NotFound errors or nil are returned unmodified.
func IgnoreNotFound(err error) error {
    if apierrors.IsNotFound(err) {
        return nil
    }
    return err
}
```

The body is short. It returns nil for a NotFound error and passes every other
error through ([pkg.go.dev/client][cr-ignore]).

The third lookup is the queue that the manager gives a controller:

```sh
(cd "$OP" && go doc k8s.io/client-go/util/workqueue TypedInterface)
```

<!-- gate: output -->
```text
package workqueue // import "k8s.io/client-go/util/workqueue"

type TypedInterface[T comparable] interface {
    Add(item T)
    Len() int
    Get() (item T, shutdown bool)
    Done(item T)
    ShutDown()
    ShutDownWithDrain()
    ShuttingDown() bool
}
```

`Add` puts an item in the queue, `Get` takes one out, and `Done` marks it
finished. `Done` is there for a reason. Between `Get` and `Done` the queue
does not hand the same item to another worker, and an `Add` of that item in
the meantime makes it run again after `Done`. An item added several times
before a `Get` is processed once. That is the guarantee that lets a reconciler
run with `MaxConcurrentReconciles` above 1. `ShutDown` stops the queue
([pkg.go.dev/workqueue][cg-queue]; the guarantees are in the [package
comment][cg-queue-pkg]). This is the work queue in Diagram A.

The last lookup is the cache behind the watch:

```sh
(cd "$OP" && go doc k8s.io/client-go/tools/cache SharedIndexInformer | head -6)
```

<!-- gate: output -->
```text
package cache // import "k8s.io/client-go/tools/cache"

type SharedIndexInformer interface {
    SharedInformer
    AddIndexers(indexers Indexers) error
    GetIndexer() Indexer
```

The `head -6` cuts the output at the sixth line, so the interface is shown
only in part ([pkg.go.dev/cache][cg-informer]). [Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md) walks through the
informer's parts in prose. This section only shows where to read them.

The Go in this section is the Go the controller is written in. Step 2's
`Reconcile` uses the error handling from 0b, and the finalizer path wraps its
errors with `%w` the same way. The context and worker idioms in 0d are the
same idea as the manager's shutdown, which cancels a context. Run the unit
tests with `-race` in CI, as in 0e.

#### Cited, not run

The lab did not run the items below. Each one says what the chapter relies on
instead.

- **The script's pinned-Go download and SHA-256 check.** The runner already
  had go1.26.12, so the recording does not show this path. The script ran
  this path once, locally on a Mac, and that run was not recorded. The
  checksums come from the JSON feed at [go.dev/dl][go-dl].
- **pprof on your own controller.** `PprofBindAddress` in controller-runtime's
  [manager.Options][cr-pprof] serves pprof, and an empty value or `0` disables
  it. The operator's `cmd/main.go` sets none. The profiles in
  [11.09](09-performance-and-scalability.md) are of the API server, not of a
  controller.
- **The goroutine leak profile.** The [Go 1.26 release notes][go126] list it
  as experimental behind `GOEXPERIMENT=goroutineleakprofile`. The [Go 1.27
  release notes][go127] say it is generally available and that the
  GOEXPERIMENT is deleted. The lab did not use it.
- **`replace` and `go work`.** The one-line descriptions in 0a come from the
  [module reference][go-mod]. The lab used neither.
- **Cross-compiling and static builds.** The lab did not set `GOOS` or
  `GOARCH`. The operator's own Dockerfile builds with `CGO_ENABLED=0`, and
  step 2 shows the image build.
- **Structured logging with `slog` and `logr`, and hand-written client-go
  clientsets or informers.** This section does not cover them, and makes no
  claim about them.
- **A cluster.** None was used, by design. The footprint is the cache sizes
  and memory pressure above, with no Pod, registry cache or image pull.

[go-toolchain]: https://go.dev/doc/toolchain
[go-mod]: https://go.dev/ref/mod
[go-dl]: https://go.dev/dl/?mode=json
[go-errors]: https://pkg.go.dev/errors
[go-context]: https://pkg.go.dev/context
[go-synctest]: https://pkg.go.dev/testing/synctest
[go-race]: https://go.dev/doc/articles/race_detector
[go122]: https://go.dev/doc/go1.22
[go124]: https://go.dev/doc/go1.24
[go125]: https://go.dev/doc/go1.25
[go126]: https://go.dev/doc/go1.26
[go127]: https://go.dev/doc/go1.27
[cr-options]: https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/controller#Options
[cg-queue-pkg]: https://pkg.go.dev/k8s.io/client-go@v0.37.2/util/workqueue
[ch-cicd]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[catalog-main]: ../examples/bookstore/app/catalog/main.go
[cr-fake]: https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/client/fake
[cr-pprof]: https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/manager#Options
[cr-reconciler]: https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/reconcile#TypedReconciler
[cr-ignore]: https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/client#IgnoreNotFound
[cg-queue]: https://pkg.go.dev/k8s.io/client-go@v0.37.2/util/workqueue#TypedInterface
[cg-informer]: https://pkg.go.dev/k8s.io/client-go@v0.37.2/tools/cache#SharedIndexInformer

### 0. The Kubebuilder project (how it is laid out and scaffolded)

Kubebuilder is the SDK that scaffolds and wires a controller-runtime project.
The canonical scaffold (recorded in
[`PROJECT`](../examples/bookstore/operator/PROJECT)) is:

```sh
# (reference — the tree is already in the repo; this is HOW it is generated)
kubebuilder init --domain example.com --repo github.com/bookstore/operator
kubebuilder create api --group bookstore --version v1alpha1 --kind BookstoreTenant --resource --controller
kubebuilder create api --group bookstore --version v1beta1  --kind BookstoreTenant --resource           # 2nd version
kubebuilder create webhook --group bookstore --version v1alpha1 --kind BookstoreTenant --conversion --spoke v1alpha1   # conversion (hub=v1beta1)
kubebuilder create webhook --group core --version v1 --kind Pod --defaulting --programmatic-validation  # ch.01 Pod webhooks
```

The resulting layout is Diagram B. The two pieces *you* own are `api/` (the
types + conversion) and `internal/controller/` (the loop); everything else
(`cmd/main.go` wiring, `config/`, `Makefile`) is scaffold you tune. This guide
ships the tree pre-written (real, `go vet`+`docker build` clean) so it is
reviewable without running the generator.

### 1. The API types + `make manifests generate`

[`api/v1beta1/bookstoretenant_types.go`](../examples/bookstore/operator/api/v1beta1/bookstoretenant_types.go)
is the **hub/storage** version; `kubebuilder` markers drive both the CRD schema
and code-gen:

```go
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status                 // the status SUBRESOURCE
// +kubebuilder:resource:scope=Cluster,shortName=btn
// +kubebuilder:storageversion                      // v1beta1 = etcd storage version
type BookstoreTenant struct { ... Spec ...; Status ... }

func (*BookstoreTenant) Hub() {}                    // marks v1beta1 the conversion HUB
```

`spec.tenantName` (`+kubebuilder:validation:Pattern=...`),
`spec.replicas` (`Minimum=0 Maximum=5 default=1`: bounded so a tenant CR can't
request an unbounded workload), `spec.tier` (`Enum=small;medium;large`).
[`api/v1alpha1`](../examples/bookstore/operator/api/v1alpha1/bookstoretenant_types.go)
is the **spoke**: same shape but `size: s|m|l` (renamed+remapped vs `tier`) so
the conversion has real work.

**`scope=Cluster` is deliberate.** The controller creates a cluster-scoped
tenant Namespace and namespaced children inside it, and Kubernetes only lets a
*cluster-scoped* owner own both ([Owners and
Dependents](https://kubernetes.io/docs/concepts/overview/working-with-objects/owners-dependents/)).
A namespaced `BookstoreTenant` cannot own the Namespace, nor children in a
namespace other than its own, so every reconcile would fail with
`cross-namespace owner references are disallowed`. Scope is a property of the
whole CRD (both versions), is **immutable** once the CRD is established, and
means tenants are created with cluster-level RBAC, which fits an object that
provisions a Namespace.

`make manifests generate` runs `controller-gen` to (re)produce the CRD/RBAC/
webhook YAML from the markers and the `zz_generated.deepcopy.go`:

```sh
cd examples/bookstore/operator
make manifests generate    # fetches PINNED controller-gen into ./bin, regenerates
                           #   config/crd/bookstore.example.com_bookstoretenants.yaml,
                           #   config/rbac/role.yaml, api/*/zz_generated.deepcopy.go
git status --porcelain config/ api/   # (should be unchanged — committed == generated)
cd ../../..
```

> **The committed CRD, RBAC role and deepcopy files are controller-gen output,
> so `make manifests generate` leaves them unchanged, and `go vet` runs on a
> machine without `controller-gen`.** The webhook manifests in `config/webhook/`
> are not generated: controller-gen cannot write their `namespaceSelector`,
> timeouts or cert-manager annotation, so the Makefile does not run it. The
> CRD's conversion stanza and CA injection live in `config/crd/patches/`, which
> kustomize applies after generation, so regenerating the schema keeps them.

### 2. Build, vet, and envtest the controller (no cluster needed)

The controller is real controller-runtime Go, built distroless exactly like
[`app/catalog`](../examples/bookstore/app/catalog/Dockerfile):

```sh
cd examples/bookstore/operator
go vet ./...                                   # passes clean
docker build -t bookstore/operator:dev .       # distroless static nonroot, base images pinned by digest
```

[`internal/controller/bookstoretenant_controller.go`](../examples/bookstore/operator/internal/controller/bookstoretenant_controller.go)
is the loop. Its shape (read the file alongside this):

```go
func (r *BookstoreTenantReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
    var tenant bookstorev1beta1.BookstoreTenant
    if err := r.Get(ctx, req.NamespacedName, &tenant); err != nil {
        return ctrl.Result{}, client.IgnoreNotFound(err)          // CR gone -> its Namespace + children GC'd; done
    }
    if !tenant.DeletionTimestamp.IsZero() {                        // being deleted:
        if controllerutil.ContainsFinalizer(&tenant, tenantFinalizer) {
            if err := r.finalizeTenant(ctx, &tenant); err != nil { return ctrl.Result{}, err }
            controllerutil.RemoveFinalizer(&tenant, tenantFinalizer)
            return ctrl.Result{}, r.Update(ctx, &tenant)           // release the object
        }
        return ctrl.Result{}, nil
    }
    if !controllerutil.ContainsFinalizer(&tenant, tenantFinalizer) {
        controllerutil.AddFinalizer(&tenant, tenantFinalizer)      // register BEFORE creating children
        return ctrl.Result{}, r.Update(ctx, &tenant)               // its watch event re-enqueues
    }
    // ACT: Namespace, then its children, each via CreateOrUpdate (idempotent)
    // + SetControllerReference (GC)
    nsName := "bookstore-tenant-" + tenant.Spec.TenantName
    // ... reconcileNamespace / ConfigMap / Service / Deployment (restricted SC) ...
    // STATUS — observed state back
    tenant.Status.ObservedGeneration = tenant.Generation
    meta.SetStatusCondition(&tenant.Status.Conditions, metav1.Condition{
        Type: "Ready", Status: metav1.ConditionTrue,
        ObservedGeneration: tenant.Generation, Reason: "Reconciled", Message: "...",
    })
    return ctrl.Result{}, r.Status().Update(ctx, &tenant)
}
```

The reconciled children are **restricted-PSA-compliant** (the Deployment sets
`runAsNonRoot`, UID 65535, `allowPrivilegeEscalation: false`, `drop: ["ALL"]`,
seccomp `RuntimeDefault`, read-only root FS) so they admit into the
`restricted` tenant namespace the controller itself labels; the [Part 05
ch.02](../05-security/02-pod-security.md) posture, now *emitted by your
controller* (exactly what [Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md) noted CNPG does for its
Postgres pods: here you write that code). RBAC is **least-privilege**, derived
from `+kubebuilder:rbac` markers on the reconciler (only the child kinds + the
CR/status/finalizers/events: no secrets, no wildcard).

**envtest** runs the controller against a *real* apiserver+etcd (no kubelets,
so no Pods actually run), far more faithful than a fake client:

```sh
make test     # wraps: setup-envtest (PINNED) downloads apiserver+etcd;
              #   KUBEBUILDER_ASSETS=... go test ./... -coverprofile cover.out
```

The author's run fetched the 1.37.0 envtest binaries with `setup-envtest` and
ran the suite without a skip. Its verbose output ends like this. Run it in the
same directory, after `make test` has put `setup-envtest` in `bin/`:

```sh
KUBEBUILDER_ASSETS="$(bin/setup-envtest use 1.37.0 --bin-dir "$PWD/bin" -p path)" \
  go test -count=1 -v ./internal/controller/ | grep -a -E '^(=== RUN|--- |PASS|FAIL|ok)'
```

<!-- gate: output -->
```text
=== RUN   TestControllers
--- PASS: TestControllers (6.93s)
PASS
# ...
```

[`bookstoretenant_controller_test.go`](../examples/bookstore/operator/internal/controller/bookstoretenant_controller_test.go)
asserts the load-bearing properties: a CR produces an **owner-referenced**
tenant Namespace and an **owner-referenced, restricted** child Deployment
(envtest runs no garbage collector, so it checks the `ownerReferences`, not
the cascade); the loop is **idempotent** (a second reconcile changes nothing,
child `generation` unchanged); `.status` carries `observedGeneration` + a
`Ready` condition.

> **envtest needs its binaries; absent them the suite *skips*, it does not
> fail.** `make test` provisions them via the pinned `setup-envtest`. On a
> machine with only the Go toolchain, `go vet ./...` (always run, always green)
> and `go test ./...` (suite skips with a clear message: see
> [`suite_test.go`](../examples/bookstore/operator/internal/controller/suite_test.go))
> are the reproducible checks; the chapter is honest that the *behavioural*
> assertions need the envtest control plane.

### 3. RBAC: the markers, the role and a wide marker

The markers are the operator's permissions, so a reviewer should read them
first. Each `+kubebuilder:rbac` line becomes rules in
`config/rbac/role.yaml`, and the operator holds exactly those rules. Each verb
is there because the reconcile path calls it:

- **Reads** come from the informer cache, which lists and watches every kind
  it caches. The CR and its child kinds get `get`, `list` and `watch`.
- **Writes** go through `CreateOrUpdate`, which calls `Update`. So `create` and
  `update` are granted, and `patch` is not.
- **Deletes** are not granted. The operator never deletes anything. The
  garbage collector removes the tenant Namespace and its children when the CR
  goes, using its own rights.
- **The finalizer** write needs `update` on `bookstoretenants/finalizers`. The
  `OwnerReferencesPermissionEnforcement` admission plugin checks that verb
  before it accepts a `blockOwnerDeletion` owner reference, so a cluster that
  enables the plugin needs it for the owner references this operator writes.
  The admission controllers reference describes the plugin:
  <https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/>.

Regenerate the role from the markers and read it:

```sh
cd examples/bookstore/operator
make manifests
cat config/rbac/role.yaml
```

<!-- gate: output -->
```text
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bookstore-operator-manager-role
rules:
- apiGroups:
  - ""
  resources:
  - configmaps
  - namespaces
  - services
  verbs:
  - create
  - get
  - list
  - update
  - watch
- apiGroups:
  - apps
  resources:
  - deployments
  verbs:
  - create
  - get
  - list
  - update
  - watch
- apiGroups:
  - bookstore.example.com
  resources:
  - bookstoretenants
  verbs:
  - get
  - list
  - update
  - watch
- apiGroups:
  - bookstore.example.com
  resources:
  - bookstoretenants/finalizers
  - bookstoretenants/status
  verbs:
  - update
- apiGroups:
  - events.k8s.io
  resources:
  - events
  verbs:
  - create
  - patch
```

Now replace the reconciler's markers with one that asks for everything. Do this
in a scratch copy, not in the tree. The marker to append is:

```go
// +kubebuilder:rbac:groups=*,resources=*,verbs=*
```

Run these commands from the repository root. They copy the operator's Go
sources into a scratch directory, delete the reconciler's RBAC markers in that
copy, append the wide marker, and run `controller-gen` on the copy only:

```sh
OP=$PWD/examples/bookstore/operator
rm -rf wide && mkdir -p wide/out
cp -R "$OP/api" "$OP/internal" "$OP/cmd" "$OP/hack" "$OP/go.mod" "$OP/go.sum" wide/
sed -i.bak '/+kubebuilder:rbac/d' wide/internal/controller/bookstoretenant_controller.go
printf '\n// +kubebuilder:rbac:groups=*,resources=*,verbs=*\n' >> wide/internal/controller/bookstoretenant_controller.go
cd wide && "$OP/bin/controller-gen" rbac:roleName=bookstore-operator-manager-role paths="./api/..." paths="./internal/..." output:rbac:artifacts:config=out && cat out/role.yaml
```

Regenerating the copy gives this ClusterRole. Then run `cd ..` to leave the
scratch directory:

<!-- gate: output -->
```text
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bookstore-operator-manager-role
rules:
- apiGroups:
  - '*'
  resources:
  - '*'
  verbs:
  - '*'
```

That one line grants every verb on every kind in every API group, Secrets and
RoleBindings included. The RBAC escalation check stops a principal from
creating or updating a binding to a role that holds permissions the principal
does not, unless the principal has the `bind` verb on that role
([RBAC: restrictions on role binding creation or update](https://kubernetes.io/docs/reference/access-authn-authz/rbac/#restrictions-on-role-binding-creation-or-update)).
A principal that holds `*` on `*` holds every permission, so the check passes
for any role, `cluster-admin` included. By that rule, the operator can bind any
subject to `cluster-admin`. This chapter does not run that escalation.

Narrow verbs do not narrow where a grant applies, though. A ClusterRole applies
in every namespace. Even the markers above leave a compromised operator able to
create a Deployment in `kube-system`. The lab checks three questions as the
operator's ServiceAccount:

```sh
kubectl auth can-i delete namespaces --as=system:serviceaccount:bookstore-operator-system:bookstore-operator-controller-manager
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:bookstore-operator-system:bookstore-operator-controller-manager
kubectl auth can-i create deployments -n kube-system --as=system:serviceaccount:bookstore-operator-system:bookstore-operator-controller-manager
```

<!-- gate: output -->
```text
Warning: resource 'namespaces' is not namespace scoped
no
# ...
no
# ...
yes
```

Two more checks cover the `update` verb, which the printed role also grants on
Namespaces and ConfigMaps. An operator that can update a Namespace can remove
the Pod Security labels from it, which switches off the restricted floor from
[11.01](01-admission-webhooks.md) for that namespace. An operator that can
update a ConfigMap in `kube-system` can change configuration that cluster
components read, such as kube-proxy's.

```sh
kubectl auth can-i update namespaces --as=system:serviceaccount:bookstore-operator-system:bookstore-operator-controller-manager
kubectl auth can-i update configmaps -n kube-system --as=system:serviceaccount:bookstore-operator-system:bookstore-operator-controller-manager
```

<!-- gate: output -->

```text
Warning: resource 'namespaces' is not namespace scoped
yes
```

<!-- gate: output -->

```text
yes
```

The third answer is the residual grant to act on. The reconciler writes only
into namespaces it created, because their names are built from
`spec.tenantName`, but RBAC does not say so. Two controls would narrow it. A
namespaced Role and RoleBinding per tenant would replace the cluster-wide
Deployment and ConfigMap grants, at the cost of letting the operator create
RoleBindings, which is its own escalation path. A ValidatingAdmissionPolicy
could refuse the operator's writes outside `bookstore-tenant-*` names. Policy as
code is the subject of
[05.07](../05-security/07-admission-control-and-policy-as-code.md). This chapter
keeps
the ClusterRole, because the reconciler must create the cluster-scoped
Namespace it owns, and no namespaced grant can do that.

### 4. Install it on a cluster: reconcile, self-heal, finalize

```sh
kind create cluster --name bookstore
cd examples/bookstore/operator
docker build -t bookstore/operator:dev .
cd ../../..
kind load docker-image bookstore/operator:dev --name bookstore

# Install the CRD, then deploy the operator: manager, RBAC, leader election and
# the webhook configurations. config/default also holds cert-manager objects,
# so cert-manager must be installed first (11.01 step 2).
make -C examples/bookstore/operator install         # kustomize build config/crd | kubectl apply
kubectl apply -k examples/bookstore/operator/config/default
kubectl -n bookstore-operator-system rollout status deploy/bookstore-operator-controller-manager

# Create a tenant (the sample). The CR is inert data until the controller acts.
kubectl apply -f examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml
kubectl get bookstoretenant acme -o wide
#   NAME   TENANT   PHASE   NAMESPACE                AGE
#   acme   acme     Ready   bookstore-tenant-acme    10s
kubectl get ns bookstore-tenant-acme --show-labels    # pod-security.kubernetes.io/enforce=restricted
kubectl get deploy,svc,cm -n bookstore-tenant-acme     # the reconciled, restricted slice
kubectl get ns bookstore-tenant-acme -o jsonpath='{.metadata.ownerReferences[0].kind}'               # BookstoreTenant
kubectl get deploy tenant -n bookstore-tenant-acme -o jsonpath='{.metadata.ownerReferences[0].kind}'   # BookstoreTenant
```

`config/default` also applies the operator's own Deployment. It is an ordinary
workload and carries the baseline, with the one exception the baseline allows:
it keeps its ServiceAccount token, because it calls the API, and it has a
dedicated ServiceAccount
([01.01](../01-core-workloads/01-pods.md#baseline-service-account)).
Its webhook Secret is the only volume, mounted read-only:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bookstore-operator-controller-manager
  namespace: bookstore-operator-system
  labels:
    app.kubernetes.io/name: bookstore-operator
    control-plane: controller-manager
spec:
  replicas: 1
  selector:
    matchLabels:
      control-plane: controller-manager
  template:
    metadata:
      labels:
        control-plane: controller-manager
    spec:
      serviceAccountName: bookstore-operator-controller-manager
      # The manager calls the API, so it needs its token. It has its own
      # ServiceAccount, which is the condition for keeping the token mounted.
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: manager
          image: bookstore/operator:dev
          imagePullPolicy: IfNotPresent
          args:
            - --leader-elect
            - --health-probe-bind-address=:8081
          ports:
            - name: webhook
              containerPort: 9443
              protocol: TCP
          livenessProbe:
            httpGet: { path: /healthz, port: 8081 }
            initialDelaySeconds: 15
            periodSeconds: 20
          readinessProbe:
            httpGet: { path: /readyz, port: 8081 }
            initialDelaySeconds: 5
            periodSeconds: 10
          resources:
            requests: { cpu: 10m, memory: 64Mi }
            limits: { cpu: 200m, memory: 128Mi }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            capabilities:
              drop: ["ALL"]
            seccompProfile:
              type: RuntimeDefault
          volumeMounts:
            - name: webhook-certs
              mountPath: /tmp/k8s-webhook-server/serving-certs
              readOnly: true
      volumes:
        # cert-manager (or the documented self-signed flow) provides this
        # Secret; the controller-runtime webhook server reads its TLS cert from
        # the default path /tmp/k8s-webhook-server/serving-certs.
        - name: webhook-certs
          secret:
            secretName: bookstore-operator-webhook-cert
            optional: true
      terminationGracePeriodSeconds: 10
```

> **Shared clusters.** The webhook configurations intercept Pod creation in
> every namespace that their selectors do not exclude. Apply them only to a
> cluster you own.
>
> **No cert-manager? Use the self-signed flow in
> [11.01](01-admission-webhooks.md) for the same objects.** The lab cluster had
> no cert-manager. Its run created a self-signed serving certificate, stored it
> in the webhook Secret, put its CA in the CRD's `caBundle`, and applied the
> Service from `config/webhook/manifests.yaml` by itself. It did not apply the
> webhook configurations, for the shared-cluster reason above. Its transcript
> is `full-guide/examples/security-lab/evidence/11-02.txt`.
>
> The Go steps 0a to 0f were recorded later by
> [`labs/11-02-go.sh`](../examples/security-lab/labs/11-02-go.sh) on a
> GitHub-hosted runner with no cluster, in [this
> run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50318637849).
> They are the last section of the same transcript.

> **Installed an earlier, namespaced revision of this CRD?** `spec.scope` is
> immutable, so `make install` over it fails. Delete the old CRD first
> (`kubectl delete crd bookstoretenants.bookstore.example.com`, which deletes
> every `BookstoreTenant`), then install; see the [operator
> README](../examples/bookstore/operator/README.md).

**Check the reconcile.** The CR reports `Ready`, and its namespace carries
the `restricted` label and an owner reference to the CR:

```sh
kubectl get bookstoretenant acme -o jsonpath='{.status.phase}'; echo
```

<!-- gate: output -->
```text
Ready
```

```sh
kubectl get ns bookstore-tenant-acme -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}'; echo
```

<!-- gate: output -->
```text
restricted
```

```sh
kubectl get ns bookstore-tenant-acme -o jsonpath='{.metadata.ownerReferences[0].kind}'; echo
```

<!-- gate: output -->
```text
BookstoreTenant
```

```sh
kubectl get deploy,svc,cm -n bookstore-tenant-acme -o name
```

<!-- gate: output -->
```text
deployment.apps/tenant
service/tenant
configmap/kube-root-ca.crt
configmap/tenant-config
```

The tenant Deployment carries the baseline. Its Pod takes no ServiceAccount
token, and it runs as UID 65535, the UID the pause image declares. Its owner
reference points at the CR:

```sh
kubectl get deploy tenant -n bookstore-tenant-acme -o jsonpath='{.metadata.ownerReferences[0].kind} {.spec.template.spec.automountServiceAccountToken} {.spec.template.spec.securityContext.runAsUser}'; echo
```

<!-- gate: output -->
```text
BookstoreTenant false 65535
```

**Generation and status.** `observedGeneration` equals `generation` once the
controller has processed the current spec:

```sh
kubectl get bookstoretenant acme -o jsonpath='{.metadata.generation} {.status.observedGeneration}'; echo
```

<!-- gate: output -->
```text
1 1
```

The Events narrate the same reconcile for `kubectl describe`. A cluster-scoped
object's events live in the `default` namespace, so filter them by name there:

```sh
kubectl get events -n default --field-selector involvedObject.name=acme -o custom-columns=REASON:.reason,TYPE:.type
```

<!-- gate: output -->
```text
REASON       TYPE
Reconciled   Normal
```

**Self-healing (level-triggered).** Delete a child. The `Owns()` watch
re-enqueues the CR, and the loop recreates the child. No special repair path
runs; the loop closes the gap
([Part 00 ch.06](../00-foundations/06-declarative-api-model.md)):

```sh
kubectl delete deploy tenant -n bookstore-tenant-acme
for i in $(seq 1 60); do kubectl get deploy tenant -n bookstore-tenant-acme >/dev/null 2>&1 && break; sleep 2; done
kubectl get deploy tenant -n bookstore-tenant-acme -o name
```

<!-- gate: output -->
```text
deployment.apps/tenant
```

**Bump the spec.** Editing `.spec` moves `generation` to 2. The status catches
up once the controller has reconciled the change:

```sh
kubectl patch bookstoretenant acme --type=merge -p '{"spec":{"replicas":3}}'
for i in $(seq 1 60); do [ "$(kubectl get bookstoretenant acme -o jsonpath='{.status.observedGeneration}')" = 2 ] && break; sleep 2; done
kubectl get bookstoretenant acme -o jsonpath='{.metadata.generation} {.status.observedGeneration}'; echo
```

<!-- gate: output -->
```text
2 2
```

```sh
kubectl get deploy tenant -n bookstore-tenant-acme -o jsonpath='{.spec.replicas}'; echo
```

<!-- gate: output -->
```text
3
```

**Delete: the finalizer holds the CR, then garbage collection takes the
namespace.** Scaling the controller to zero first stops the finalizer from
running, so the deletion stays pending. Do this only on a cluster you own. A
CR whose controller is gone stays `Terminating` until the controller returns.

```sh
kubectl -n bookstore-operator-system scale deploy/bookstore-operator-controller-manager --replicas=0
kubectl delete bookstoretenant acme --wait=false
kubectl get bookstoretenant acme -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'; echo
```

<!-- gate: output -->
```text
2026-10-31T05:32:17Z ["bookstore.example.com/tenant-finalizer"]
```

The CR is still there, and so are the children it owns, because the garbage
collector waits for the CR to go:

```sh
kubectl get deploy,cm -n bookstore-tenant-acme -o name
```

<!-- gate: output -->
```text
deployment.apps/tenant
configmap/kube-root-ca.crt
configmap/tenant-config
```

Scale the controller back up. It runs `finalizeTenant`, removes the finalizer,
and the garbage collector deletes the Namespace and everything in it:

```sh
kubectl -n bookstore-operator-system scale deploy/bookstore-operator-controller-manager --replicas=1
kubectl -n bookstore-operator-system rollout status deploy/bookstore-operator-controller-manager --timeout=300s
kubectl wait --for=delete bookstoretenant/acme --timeout=240s
kubectl wait --for=delete namespace/bookstore-tenant-acme --timeout=300s
```

<!-- gate: output -->
```text
deployment "bookstore-operator-controller-manager" successfully rolled out
```

The controller logs the finalizer run as `finalizing tenant` and then records a
`Finalized` event. Once the namespace is gone, `kubectl get ns
bookstore-tenant-acme` returns NotFound.


### 5. The conversion webhook: v1alpha1 ⇄ v1beta1 hub

> **Prerequisite: `/convert` must be served, over TLS the apiserver trusts.**
> `conversion.strategy: Webhook` makes the apiserver call the operator's
> `/convert` for every read or write of a non-storage version. Two things must
> hold. The manager registers the route, through the webhook builder call in
> `cmd/main.go`, and logs `Conversion webhook enabled` at startup. And the
> CRD's `caBundle` must trust the serving certificate. With cert-manager, the
> `cert-manager.io/inject-ca-from` annotation in `config/crd/patches/` fills it
> in. Without cert-manager, the self-signed flow in
> [11.01](01-admission-webhooks.md) sets it by hand.

```sh
kubectl -n bookstore-operator-system logs deploy/bookstore-operator-controller-manager --tail=300 | grep -E 'Conversion webhook'
```

On the lab, that grep returned one line, `Conversion webhook enabled`, for
the `v1beta1` kind. The manager logs it at startup, so a missing route shows
up here before any conversion is tried.

The CRD declares `conversion.strategy: Webhook` with `v1beta1` as storage;
[`api/v1alpha1/bookstoretenant_conversion.go`](../examples/bookstore/operator/api/v1alpha1/bookstoretenant_conversion.go)
implements the spoke side (`ConvertTo`/`ConvertFrom` map `size`⇄`tier`). Apply
the **same tenant in the old `v1alpha1` shape** and read it back. The apiserver
stores it as `v1beta1` and returns whichever version you ask for, through the
operator's `/convert` endpoint:

```sh
kubectl apply -f - <<'EOF'
apiVersion: bookstore.example.com/v1alpha1
kind: BookstoreTenant
metadata: { name: acme-legacy }
spec: { tenantName: acme-legacy, replicas: 2, size: m }     # v1alpha1: size=m
EOF
kubectl get bookstoretenant.v1beta1.bookstore.example.com acme-legacy -o jsonpath='{.spec.tier}'; echo
```

<!-- gate: output -->
```text
medium
```

```sh
kubectl get bookstoretenant.v1alpha1.bookstore.example.com acme-legacy -o jsonpath='{.spec.size}'; echo
kubectl get bookstoretenant.v1alpha1.bookstore.example.com acme-legacy -o jsonpath='{.spec.replicas}'; echo
kubectl delete bookstoretenant acme-legacy
```

<!-- gate: output -->
```text
m
```

<!-- gate: output -->
```text
2
```

That round-trip *is* the hub-and-spoke contract: one storage shape, N−1 spoke
conversions, the apiserver routing everything through the hub, the
controller-internals analog of the built-in API deprecation path ([Part 08
ch.01](../08-day-2-operations/01-cluster-lifecycle.md)).

### 6. The CRD-intrinsic dry-run (documented, like every prior CRD object)

`BookstoreTenant` is a CRD from *this* operator. On a cluster **without** the
CRD installed, a client dry-run of the sample fails. The lab run recorded this
with the CRD absent:

```sh
kubectl apply --dry-run=client -f examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml
```

<!-- gate: output -->
```text
resource mapping not found for name: "acme" namespace: "" from "full-guide/examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml": no matches for kind "BookstoreTenant" in version "bookstore.example.com/v1beta1"
ensure CRDs are installed first
resource mapping not found for name: "acme-legacy" namespace: "" from "full-guide/examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml": no matches for kind "BookstoreTenant" in version "bookstore.example.com/v1alpha1"
ensure CRDs are installed first
```

That is **expected and correct**; the *exact* precedent of
[`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml),
`51-gateway.yaml`, `70-kyverno-policy.yaml`, the `argocd/` tree,
[`operators/cnpg-cluster.yaml`](../examples/bookstore/operators/cnpg-cluster.yaml),
and [`cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml).
The CRD itself is built-in `apiextensions.k8s.io/v1` and dry-runs/*applies*
clean; the sample CR and the webhook configs carry this **CRD/webhook-intrinsic**
note in their headers (and [ch.01](01-admission-webhooks.md) for the webhook
side). After `make install`, the sample applies and the controller reconciles
it.


### 7. Packaging the operator

The deployable unit = CRD + RBAC + the manager Deployment + (webhooks +
cert). Two common distributions:

```sh
# A) Kustomize (built-in; what this repo ships) — make deploy renders config/default
kubectl apply -k examples/bookstore/operator/config/default

# B) Helm chart — wrap the same objects so consumers pin a chart version and
#    tune via values (the Part 07 ch.01 packaging discipline, applied to an
#    operator). `kubebuilder edit --plugins=helm/v1-alpha` scaffolds it.
# C) OLM bundle — for OperatorHub / fleet lifecycle: a ClusterServiceVersion +
#    the CRD, managed by Operator Lifecycle Manager (Part 08 ch.05's "operator
#    for your operators"). Right when you SHIP an operator to many clusters.
```

Clean up:

```sh
kubectl delete -f examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml --ignore-not-found
kubectl delete -k examples/bookstore/operator/config/default --ignore-not-found
make -C examples/bookstore/operator uninstall          # remove the CRD
kind delete cluster --name bookstore
```

## How it works under the hood

- **Kubebuilder = controller-runtime + code-gen + scaffold.** `kubebuilder` is
  not a runtime; it scaffolds a **controller-runtime** project and runs
  **`controller-gen`** (markers → CRD/RBAC/webhook YAML + deepcopy). At runtime
  the **manager** (`ctrl.NewManager`) owns the shared client/cache, the
  leader-election `Lease`, the webhook server, and the metrics/health servers;
  each controller registers via `SetupWithManager` (`For` its CRD, `Owns` its
  children). This is the *exact* informer→work-queue→`Reconcile` machinery
  [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) described;
  Kubebuilder just generates the wiring so you write only `Reconcile` + types.
- **`CreateOrUpdate` is how the loop stays idempotent + self-healing.**
  `controllerutil.CreateOrUpdate(ctx, client, obj, mutateFn)` GETs the object,
  runs `mutateFn` to set the desired fields, and CREATEs or PATCHes only if it
  differs. Reconciling an already-correct tenant touches nothing (the test
  asserts the child `generation` is unchanged on a second pass); a drifted or
  deleted child is repaired on the next pass; "heal" is not a special path,
  it's the same diff-and-converge ([Part 00
  ch.06](../00-foundations/06-declarative-api-model.md)).
- **Owner references vs finalizers: two different cleanups.**
  `SetControllerReference(cr, child, scheme)` writes an `ownerReference`
  (`controller: true`) so the apiserver's **garbage collector** deletes the
  child when the CR is deleted: automatic, but only for *Kubernetes objects
  the CR owns*, and only where **owner scope allows it**: a namespaced CR can
  own objects in its own namespace only (not a cluster-scoped Namespace, not
  another namespace), while a **cluster-scoped** CR can own both. That is why
  `BookstoreTenant` is cluster-scoped: the controller sets the reference on
  the tenant **Namespace** and on the ConfigMap/Service/Deployment inside it,
  so deleting the CR GC's the Namespace and everything in it. A **finalizer**
  blocks the CR's actual deletion (apiserver sets `deletionTimestamp`, GC
  waits) so the controller can do cleanup GC *can't*: external systems,
  ordered teardown. It **must be idempotent** (it can run more than once) and
  **must be removed** or the object is stuck `Terminating` forever (a classic
  operator bug). **This chapter's reference operator has no state outside the
  cluster, so its `finalizeTenant` only emits an Event**: it is the place where
  such teardown would go, and an operator with nothing to tear down should
  drop the finalizer (see the Production note below).
- **The status subresource keeps spec and status from fighting.**
  `+kubebuilder:subresource:status` makes `.status` a separate endpoint with
  its own RBAC; `r.Status().Update()` writes only status and does **not** bump
  `.metadata.generation` (only `.spec` changes do). So
  `.status.observedGeneration = .metadata.generation` is a reliable "the
  controller has reconciled *this* spec" signal: the basis of `kubectl wait
  --for=condition=Ready` and of GitOps health ([Part 07
  ch.04](../07-delivery/04-gitops-argocd.md)) on a custom resource.
  `meta.SetStatusCondition` maintains the standard `[]metav1.Condition`
  (transitions `lastTransitionTime` only on actual change); `Events` are the
  human-facing *why*.
- **Conversion is hub-and-spoke, served by the operator.** The CRD's
  `conversion.strategy: Webhook` points the apiserver at the operator's
  `/convert` (TLS, same cert machinery as [ch.01](01-admission-webhooks.md)).
  Registering **both** API versions on the manager's scheme, with the v1beta1
  `Hub()` and the v1alpha1 `ConvertTo`/`ConvertFrom`, gives controller-runtime
  the conversions: it converts spoke→hub→spoke automatically, so adding
  `v1`/`v2` later is N−1 more conversion funcs, not N². The scheme alone does
  not serve anything. A webhook builder for the hub registers the `/convert`
  route (`ctrl.NewWebhookManagedBy(mgr, &BookstoreTenant{}).Complete()` in
  `cmd/main.go`). Without that call the apiserver's conversion request gets a
  404, and every read or write of `v1alpha1` fails. The **storage version**
  (`+kubebuilder:storageversion`) is what etcd holds and what a `status`
  controller writes: picking it deliberately (and migrating it carefully) is
  the same discipline as a built-in API graduating
  alpha→beta→GA ([Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md)).
- **Leader election makes the controller HA, and normally only one replica
  works at a time.** The manager acquires a `coordination.k8s.io` `Lease`;
  with `--leader-elect` and ≥2 replicas normally one is active, the rest stand
  by and take over on lease loss: the *same* mechanism the built-in
  controller-manager uses ([Part 00
  ch.04](../00-foundations/04-control-plane-deep-dive.md)), now for your
  controller. The Lease does not fence a paused holder, so two replicas can
  briefly both act ([Part 11
  ch.08](08-ha-control-plane-and-etcd.md), section 6). Reconcile must
  therefore be idempotent, tolerate being interrupted and resumed, and make
  its writes conditional on `resourceVersion` (level-triggered + idempotent
  makes most of that free).

## Production notes

> **In production: build an operator only when buying genuinely doesn't fit,
> and then run it like a service.** [Part 08
> ch.05](../08-day-2-operations/05-operators-and-crds.md)'s build-vs-buy stands:
> for hard stateful systems, **buy** a mature operator (years of encoded
> failure handling). Build for *your* org-specific domain (this chapter's
> tenant primitive), and then apply the same rigor any production service
> gets: **leader election** for HA, **bounded reconcile** (small
> `RequeueAfter`, rate-limited work-queue, never an unbounded hot loop: see
> [ch.03](03-api-priority-and-fairness.md)), **tested idempotency** (envtest),
> **least-privilege RBAC** (section 3 shows the markers and what a wide one
> grants), and a versioned API.

> **In production: version the CRD deliberately and never break stored
> objects.** Add fields **optional with defaults**; never remove/repurpose a
> served field without a conversion. Graduate alpha→beta→GA like a built-in
> ([Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md)): a
> conversion **webhook** + a chosen **storage version** + (at scale) a
> `StorageVersionMigration` so old etcd objects are rewritten before you stop
> serving their version. A breaking CRD change is a cluster-wide data
> migration, not a code edit.

> **In production: finalizers are correctness-critical and a top operator
> footgun.** This reference operator's `finalizeTenant` only emits an Event,
> because owner-reference GC already covers everything it creates: the
> cluster-scoped `BookstoreTenant` owns the tenant **Namespace** and the
> objects inside it. A finalizer earns its place only for state GC cannot
> reach (an external system, a billing record, a cloud IAM user); with none,
> drop it, since it makes every CR deletion wait on your controller being up.
> A finalizer that errors forever, or that the controller forgets to remove,
> leaves every CR stuck `Terminating`, and GC only removes the tenant
> Namespace once the CR is actually gone, so it **stays too**. Make
> finalizer logic **idempotent**, **time-bounded**, and **fail-loud** (status
> `Degraded` + Event), have an operational escape (documented manual finalizer
> removal) for when the external system it cleans up is itself down, and
> **test the delete path in envtest**, not just the create path (envtest runs
> no garbage collector, so assert the `ownerReferences` GC acts on).

> **In production: package and distribute it like any platform component.**
> Ship CRDs separately from the controller (CRDs are cluster-scoped, shared,
> and upgrade independently; the [Part 07
> ch.01](../07-delivery/01-packaging-helm.md) `crds/` discipline), pin the
> operator's chart/bundle version, run it in its **own namespace** with
> monitoring on **the operator itself** (reconcile errors, work-queue depth,
> reconcile latency), and use **OLM** when you ship to many clusters. Operator
> upgrade ≠ the managed thing's upgrade: sequence and test both (the [Part 08
> ch.05](../08-day-2-operations/05-operators-and-crds.md) rule, now for *your*
> operator).

> **In production (managed: EKS/GKE/AKS):** your operator runs on worker nodes
> like any workload, but its CRDs are **cluster-scoped global state** on a
> control plane you don't fully own: coordinate CRD installs/upgrades with the
> platform team, watch apiserver **APF** ([ch.03](03-api-priority-and-fairness.md))
> so a busy controller doesn't trip the managed apiserver's limits, and prefer
> the conversion webhook (the managed apiserver calls it) over no-conversion
> multi-version CRDs.

## Quick Reference

```sh
# Scaffold (reference) / regenerate manifests + deepcopy
kubebuilder init --domain example.com --repo github.com/bookstore/operator
kubebuilder create api --group bookstore --version v1beta1 --kind BookstoreTenant --resource --controller
make -C examples/bookstore/operator manifests generate   # controller-gen (pinned)

# Build / vet / test (no cluster: vet always; envtest skips if assets absent)
cd examples/bookstore/operator && go vet ./... && docker build -t bookstore/operator:dev .
make test                                                # envtest (real apiserver+etcd)

# Install CRD, deploy operator, drive a tenant
make -C examples/bookstore/operator install              # kustomize build config/crd | kubectl apply
kubectl apply -k examples/bookstore/operator/config/default
kubectl apply -f examples/bookstore/operator/config/samples/bookstore_v1beta1_bookstoretenant.yaml
kubectl get bookstoretenant -o wide                      # PHASE / NAMESPACE (cluster-scoped: no -n)
kubectl get bookstoretenant acme -o jsonpath='{.metadata.generation} {.status.observedGeneration}'
kubectl describe bookstoretenant acme                    # conditions + Events (the "why")
kubectl explain bookstoretenant.spec --api-version=bookstore.example.com/v1beta1   # your CRD's schema

# Go, no cluster (in a Go module; the last line runs from full-guide/)
go vet ./... && go test -race -v ./...
go mod download sigs.k8s.io/controller-runtime
go doc -src sigs.k8s.io/controller-runtime/pkg/client IgnoreNotFound
bash examples/security-lab/labs/11-02-go.sh
```

Minimal controller skeleton (the shape; full file in `internal/controller/`):

```go
func (r *R) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
    var cr v1beta1.BookstoreTenant
    if err := r.Get(ctx, req.NamespacedName, &cr); err != nil {
        return ctrl.Result{}, client.IgnoreNotFound(err)            // gone -> children GC'd
    }
    if !cr.DeletionTimestamp.IsZero() {                              // finalizer path
        if controllerutil.ContainsFinalizer(&cr, fin) {
            // finalizeTenant(ctx, &cr) does cleanup GC CAN'T: external state
            // only (the Namespace and children are owner-referenced, so GC
            // deletes them). Wrap errors with %w (consistent with the loop).
            if err := r.finalizeTenant(ctx, &cr); err != nil { return ctrl.Result{}, fmt.Errorf("finalize: %w", err) }
            controllerutil.RemoveFinalizer(&cr, fin)
            if err := r.Update(ctx, &cr); err != nil { return ctrl.Result{}, fmt.Errorf("remove finalizer: %w", err) }
        }
        return ctrl.Result{}, nil
    }
    if !controllerutil.ContainsFinalizer(&cr, fin) {
        controllerutil.AddFinalizer(&cr, fin)
        if err := r.Update(ctx, &cr); err != nil { return ctrl.Result{}, fmt.Errorf("add finalizer: %w", err) }
        return ctrl.Result{}, nil                                    // the Update re-enqueues it
    }
    // CreateOrUpdate children + SetControllerReference (ownerRef -> GC); restricted SC
    cr.Status.ObservedGeneration = cr.Generation
    meta.SetStatusCondition(&cr.Status.Conditions, metav1.Condition{Type: "Ready", Status: metav1.ConditionTrue, ObservedGeneration: cr.Generation, Reason: "Reconciled"})
    return ctrl.Result{}, r.Status().Update(ctx, &cr)
}
func (r *R) SetupWithManager(m ctrl.Manager) error {
    return ctrl.NewControllerManagedBy(m).For(&v1beta1.BookstoreTenant{}).
        Owns(&appsv1.Deployment{}).Owns(&corev1.Service{}).Owns(&corev1.ConfigMap{}).Complete(r)
}
```

Checklist:

- [ ] **Contrast clear:** [Part 08
      ch.05](../08-day-2-operations/05-operators-and-crds.md) *consumes* a
      mature operator; you *build* one only for your **own** domain logic
- [ ] `Reconcile` is **level-triggered + idempotent** (`CreateOrUpdate`); a
      second pass and a missed event are both no-ops (envtest asserts it)
- [ ] The tenant Namespace and its children carry **owner references** (GC,
      which needs a **cluster-scoped** owner here); a **finalizer** does the
      cleanup GC can't, is **idempotent**, and is always **removed**
- [ ] `.status` via the **subresource**: `Conditions` +
      **`observedGeneration` == `generation`** + **Events** for the "why"
- [ ] Multi-version CRD: one **hub/storage** version + **conversion webhook**;
      add fields optional-with-defaults; never break stored objects
- [ ] **Least-privilege RBAC** from `+kubebuilder:rbac` markers (reviewed);
      manager + reconciled workload **restricted-PSA-compliant**; own namespace
- [ ] **HA** via leader election; bounded reconcile (rate-limited queue, no hot
      loop: [ch.03](03-api-priority-and-fairness.md)); CRD shipped/versioned
      separately ([Part 07 ch.01](../07-delivery/01-packaging-helm.md))

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why must a reconcile loop be idempotent and level-triggered rather than edge-triggered?**
    <details><summary>Show answer</summary>

    The reconciler may be invoked multiple times for the same object (re-queue on error, periodic resync, restart) and may miss intermediate events (the controller was down, the watch dropped). Level-triggered means each Reconcile call looks at the current observed state and the desired state and converges; it does not depend on knowing *what changed*. Idempotent means re-running Reconcile with the same input produces the same effect (no duplicates, no extra resource creation, no flapping). Edge-triggered + non-idempotent loops produce ghost resources, race conditions, and incidents that vanish on restart.

    </details>

2. **You delete a `BookstoreTenant` and the namespace stays around. What probably happened, and how do finalizers fix it?**
    <details><summary>Show answer</summary>

    The namespace probably has no owner reference the garbage collector can follow. If the controller never set one, nothing cascades. If the `BookstoreTenant` CRD is *namespaced*, the controller cannot set a valid one: a namespaced owner cannot own a cluster-scoped Namespace, so the reference is rejected or ignored. The fix is a **cluster-scoped** `BookstoreTenant` whose controller calls `SetControllerReference` on the Namespace; when the tenant is deleted, the garbage collector then cascade-deletes the namespace and everything in it. Finalizers cover what the GC cannot reach: if your controller created external state (an S3 bucket, a cloud DNS record, a database), you need a *finalizer*. The finalizer is a string on the object's `metadata.finalizers`; the API marks the object `DeletionTimestamp` and blocks actual deletion until your controller has cleaned up the external state and removed its finalizer string. Without finalizers, the K8s GC deletes the resource but the external state leaks.

    </details>

3. **You added a new field `spec.replicas` to `v1beta1`. Existing `v1alpha1` objects in etcd don't have it. What conversion behavior do you need to guarantee, and what breaks if you don't?**
    <details><summary>Show answer</summary>

    The conversion webhook (or `apiextensions.x-kubernetes.io/conversion` strategy) must produce a `v1beta1` object with a sensible default (e.g. `replicas: 1`) when reading a `v1alpha1` object. Conversely, when reading a `v1beta1` object back through the `v1alpha1` API, the new field is dropped; and on next write through `v1alpha1`, you must not zero-out the field. The hub/spoke model with one *storage* version + N served versions and bidirectional conversion is the canonical pattern. If you skip this and bump the storage version directly, old controllers that still GET `v1alpha1` will silently corrupt state.

    </details>

4. **Your operator's reconciler hot-loops: `apiserver_request_total{verb="UPDATE",resource="bookstoretenants"}` shows 200/sec. What three things do you check?**
    <details><summary>Show answer</summary>

    (1) Are you writing back to the same object you're watching? Every Update triggers a new event which retriggers Reconcile; you need to compare desired vs current and only write if different. (2) Is `observedGeneration` being set correctly so you can detect "I already reconciled generation N"? (3) Is the rate-limited workqueue actually rate-limiting, or are you returning `RequeueAfter` with a tiny delay on every pass? `RequeueAfter` resets the backoff, and a returned error keeps it ([controller.go](https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.2/pkg/internal/controller/controller.go)). `Result.Requeue` is deprecated in controller-runtime v0.25.2 ("Use `RequeueAfter` instead", [reconcile.Result](https://pkg.go.dev/sigs.k8s.io/controller-runtime@v0.25.2/pkg/reconcile#Result)), so do not reach for it. Fix: idempotent CreateOrUpdate with diff-and-patch, `observedGeneration == generation` guard, and never requeue without backoff. Also worth ensuring this hot loop hasn't tripped APF: see [ch.03](03-api-priority-and-fairness.md).

    </details>

5. **Hands-on: write a minimal `BookstoreTenant` CRD + controller that creates a Namespace named `tenant-<spec.name>`. Apply two `BookstoreTenant` CRs simultaneously. Now delete one. What guarantees do owner references give you?**
    <details><summary>What you should see</summary>

    With a **cluster-scoped** CRD, the Namespace's `ownerReferences` points at the BookstoreTenant CR. When the CR is deleted, the K8s garbage collector cascades the deletion to the Namespace, and from there to everything in the namespace (RoleBindings, Deployments, Services). If `ownerReferences` was missing, the Namespace becomes an orphan that must be deleted by name. Owner references give you cascade-delete for free *within the cluster*. External state still needs finalizers.

    </details>

6. **A teammate changes one marker to `verbs=*` so the operator "never fails
   with forbidden". What does the generated ClusterRole now grant, and which
   verbs does the reconcile path need?**
    <details><summary>Show answer</summary>

    The ClusterRole grants every verb on the resources in that marker. If the
    marker names `namespaces`, the operator can now delete any Namespace in the
    cluster, and the operator never needs to delete one, because the garbage
    collector does that with its own rights. The reconcile path needs `get`,
    `list` and `watch` (the cache), `create` and `update` on the children, and
    `update` on the status and finalizers subresources. A forbidden error is
    the RBAC working: it names the missing verb, and the fix is that verb, not a
    wildcard. Check the grant with
    `kubectl auth can-i ... --as=system:serviceaccount:<ns>:<sa>` and read
    `config/rbac/role.yaml` after each marker change.

    </details>

7. **Your table test fails on a row whose two errors print the same text. Why,
   and what do you change?**
    <details><summary>Show answer</summary>

    `errors.New` makes a new value on every call, and `errors.Is` compares
    values, so two errors with the same text are not `Is` each other. The test
    output prints the same text twice and nothing shows the difference. Step 0c
    shows the failure. Compare with a sentinel value, or match a type with
    `errors.AsType`, and never compare the text.

    </details>

8. **A worker loop `for { select { case <-ticker.C: ... } }` never stops when
   the manager shuts down. What is missing, and how would you test it without
   waiting?**
    <details><summary>Show answer</summary>

    It has no `case <-ctx.Done():`, so nothing tells the loop to return. Add
    that case and return `ctx.Err()`, and call `defer ticker.Stop()`. To test
    it, run the loop inside `synctest.Test`. The fake clock covers the wait,
    and `synctest.Wait` blocks until the goroutines are blocked, so the test
    can cancel at the right moment. Step 0d shows the pattern.

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Controller* (ch.27) and
  *Operator* (ch.28)**: the reconcile loop (level-triggered, idempotent) and
  CRD + controller = operational knowledge as software, read from the
  *producer* side here (Part 08 ch.05 read it from the consumer side).
- **Rosso et al., _Production Kubernetes_, ch.11, "Building Platform
  Services"**: operators as the building blocks of an internal platform, the
  build-vs-buy boundary, versioning, and operating an operator you ship.
- Official: the **Kubebuilder Book**
  <https://book.kubebuilder.io/> (project layout, markers, webhooks, envtest),
  CustomResourceDefinitions / versions & conversion
  <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/>,
  and the operator pattern
  <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/>, and the
  admission controllers reference, which describes
  `OwnerReferencesPermissionEnforcement`
  <https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/>.
- **Go references for the steps before step 0**: the [Go module
  reference](https://go.dev/ref/mod) for the `go` and `toolchain` lines and
  `go.sum`, the [errors](https://pkg.go.dev/errors) and
  [context](https://pkg.go.dev/context) packages, the [race
  detector](https://go.dev/doc/articles/race_detector) article, and the
  [testing/synctest](https://pkg.go.dev/testing/synctest) package.
