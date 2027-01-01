# An LLM gateway in Go

> An LLM gateway sits between several tenants and a few model servers. It
> decides who is served, in what order and for how long, and it passes a stream
> of tokens through without holding it back. This chapter builds that program in
> Go, breaks it one fix at a time and measures what each fix prevents.

**Estimated time:** ~45 min read, ~20 min hands-on (the lab is scripted; the
runner job took 20 min)

**Tier:** A (kind). Run it only against clusters you own.

**Prerequisites:**

- [12.06](06-model-serving-and-inference.md): serving a model on Kubernetes
- [12.15][c1215] and [12.18][c1218]: endpoint picking and token budgets done by
  an off-the-shelf gateway
- [Chapter 20.01][c2001]: server timeouts, admission and shutdown in Go
- [02.08][c0208]: server-sent events and retry budgets
- [05.02][c0502]: the fields of the `restricted` level
- [00.07][c0007]: the lab's kind cluster
- a local Docker engine, `curl`, `jq`, `openssl` and `tar`

**You'll know after this:**

- pass a token stream through a Go server without buffering it
- make a model server stop when the client goes away, and measure that it did
- say why a stream needs three clocks and a deadline on each write
- refuse work with 429 or 503, and share slots between tenants by token cost
- reserve a token budget before the call and settle it afterwards
- follow model Pods through EndpointSlices with a client-go informer
- account for each request without putting prompt text in logs or traces

<!-- tags: go, llm, gateway, streaming, sse, backpressure, fairness, token-budget, client-go, endpointslice, opentelemetry, security -->

## Why this exists

A request to a language model is unlike most requests a Go service proxies. It
runs for seconds or minutes, and it returns its answer in small pieces. It
occupies a slot on an expensive server for the whole time, and its cost is not
known until it ends. Two requests from two tenants can differ by a factor of a
thousand in work.

Each of those properties breaks a habit that is harmless elsewhere. A logging
wrapper around the response writer holds tokens back until a buffer fills, or
until a short answer is over. One timeout is either too short for a long
answer or too long to notice a dead model. A client that stops reading keeps a
model slot. A budget that is checked before the call and charged after it lets
any number of parallel requests through.

Much of this can be bought. [12.15][c1215] installs an endpoint picker behind a
gateway and [12.18][c1218] enforces token budgets with Envoy AI Gateway. This
chapter writes the program in the middle by hand, so that you can say what such
a product must get right, and so that you can review or build one. It does not
repeat [02.08][c0208] on retries, breakers and deadlines across several hops,
or [20.01][c2001] on server timeouts, admission and shutdown. [12.28][c1228]
builds an application that calls a model, with documents of its own.

One thing is out of scope. When a model Pod dies after part of an answer has
reached the client, this gateway reports a cut answer. It does not continue the
answer on another Pod.

## Mental model

The gateway holds two connections per request and copies from one to the other.

```text
client  <---- connection A ----  gateway  <---- connection B ----  model
        pieces go down                    pieces come up
```

Every rule in this chapter is about one of the two connections or about the
decision to open B at all.

- **Before B.** Who is calling, is the request within limits, can the tenant
  pay for it, and is there a free slot? A refusal here costs almost nothing.
- **While both are open.** Each piece must reach the client when it arrives.
  If A goes away, B must be closed, because closing B is how the model server
  learns to stop. A clock watches B, and a deadline watches each write to A.
- **After both close.** The request leaves one record: tenant, model, tokens,
  times and the reason it ended. The budget is corrected to the real count.

The order of the checks is fixed in the code: the key, the body, the budget,
then the queue. A tenant with no budget never takes a queue place, and
a caller with no key learns nothing about either.

A **slot** is one request that the gateway has sent to the model servers and
not finished. The number of slots limits the work the model servers hold at
once. Everything beyond it waits in the gateway, where the order can still be
chosen. A model server's own queue knows nothing about your tenants.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A caller claims to be another tenant | The tenant comes only from a verified key; client headers are not forwarded | [12.09][c1209] |
| A leaked gateway Secret yields working keys | Store SHA-256 hashes, compare in constant time | Step 2 here |
| A huge body or `max_tokens` eats memory or a slot | Cap the body and `max_tokens`; forward only listed fields | [12.09][c1209] |
| A slow reader or a gone client holds a slot | Write deadline per piece; cancel the upstream call | [20.01][c2001] |
| One tenant starves the others or spends without limit | Queue per tenant by token cost; reserve, then settle | [12.18][c1218] |
| A client goes round the gateway to the model | NetworkPolicy admits only the gateway | [02.06][c0206] |
| The gateway's token reads more than it needs | A Role with `list` and `watch` on EndpointSlices | [05.01][c0501] |
| Prompts end up in logs and traces | Records hold counts and times, never text | [12.09][c1209] |

The lab serves plain HTTP inside the cluster, so the API key crosses the cluster
network unencrypted. A real deployment terminates TLS in front of the gateway or
in it. That is not built here.

## Diagrams

The path of one request, with the reason each exit is taken.

```text
  request
    |
    v
  key known? ------------ no --> 401
    |
  body and fields ok? --- no --> 400 or 413
    |
  budget left? ---------- no --> 429, Retry-After: end of the window
    |
  slot, or queue place --- tenant's queue full --> 429
    |                  \-- gateway's queue full, or waited too long --> 503
    v
  pick a ready model Pod -- none --> 503
    |
    v
  stream: three clocks on B, a deadline on each write to A
    |
    v
  one usage record, one span, budget settled, slot released
```

Where the model addresses come from.

```text
  Service "model" --selector--> Pods
        |
  control plane writes EndpointSlices (one or more)
        |
        v
  informer in the gateway: list, then watch
        |
        v
  map: slice name -> slice --Pick()--> one ready address
```

## The program

The module is [`examples/llm-gateway/`][src]. It uses the standard library,
client-go and the Prometheus and OpenTelemetry libraries. It has 1,564 lines of
Go outside the tests, so read it in parts, starting with the path of a request.

| File | Lines | What it holds |
|---|---|---|
| [`proxy.go`][fproxy] | 364 | The request's path, the clocks, the writes |
| [`scheduler.go`][fsched] | 175 | Slots and the queue per tenant |
| [`endpoints.go`][fend] | 165 | The informer and the choice of a Pod |
| [`telemetry.go`][ftel] | 91 | Metrics, the usage line, the span |
| [`sse.go`][fsse] | 81 | The reader of server-sent events |
| [`request.go`][freq] | 74 | What a request may ask for |
| [`config.go`][fcfg] | 62 | Every limit, with its default |
| [`budget.go`][fbud] | 59 | Reserve and settle |
| [`auth.go`][fauth] | 57 | Key to tenant |
| [`cmd/gateway`][fmain] | 175 | Flags from the environment, server, shutdown |
| [`cmd/load`][fload] | 261 | The lab's client |

`Config` has one field that no production program would have. `Broken` names
fixes to leave out: `hide-flush`, `detached-context`, `one-clock`,
`no-write-deadline`, `fifo` and `check-then-charge`. The lab sets it through the
`BROKEN` variable, so that each fix is measured against its absence on the same
cluster with the same binary.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/12-26.sh](../examples/security-lab/labs/12-26.sh) runs, so do not paste
them as they stand.

The lab gives the Bookstore an assistant's back end: two model servers and the
gateway in front of them. The model servers are
[llm-d-inference-sim][sim] v1.1.0, which keeps time and counts tokens. There is
no GPU and no model, and the model name is `bookstore-sim`.

The lab is one script, [`12-26.sh`][script]. From the repository root, with a
kind cluster from [00.07][c0007] as the current context:

```bash
bash full-guide/examples/security-lab/labs/12-26.sh
```

It creates the namespaces `p12-26-models`, `p12-26-gateway` and `p12-26-client`,
builds two images with your local Docker engine, loads them into the cluster and
removes all of it when it ends. `LAB_KEEP=1` keeps the namespaces. It refuses a
remote Docker engine.

The command blocks below are what the script prints as it runs them. `gateway`,
`client`, `metrics`, `usage_log`, `model_metric` and `in_go` are shell functions
defined in the script, so read them there.

- `gateway NAME=VALUE ...` applies the gateway's Deployment with exactly those
  settings and restarts it, so budgets and counters start at zero.
- `client` runs the load program inside the client Pod. `one` sends a request,
  `many` sends several at once, `loop` repeats for a while and `stall` reads
  badly on purpose.
- `usage_log` prints the gateway's own record of the last requests.

The load client tells the simulator to ignore the end of its text
(`ignore_eos`), so an answer has exactly [`max_tokens` pieces][simds].

The output blocks come from the [recorded transcript][transcript] of one
[run][run] on a GitHub-hosted runner with 4 vCPU and about 16 GiB of memory. A
line `# ...` marks lines left out. Compare timings only within that run.

### Lab header

- **Kubernetes 1.37.0** on kind v0.33.0, one node, `kubectl` v1.37.2, both
  tools checked against their published SHA-256.
- **Go 1.26.12**, staticcheck 2026.2.2, client-go v0.37.2.
- **llm-d-inference-sim v1.1.0**, two replicas: first token after 300 ms, then
  one every 50 ms, up to 8 sequences at once.
- **Images:** two static binaries `FROM scratch`, run as UID 65532.

**What did not work the first time.** In rehearsals, a missing `---` between two
YAML documents let the client's NetworkPolicy overwrite the model namespace's
allow rule, and every dial from the gateway to a model timed out. The gateway
also could not send its error event once the whole-answer clock had fired,
because the deadline on the write had passed with it. A test now fails without
that fix.

### The manifests

The script writes these. They are shown here in full, with the namespace names
filled in. The three namespaces are alike: `restricted` on all three Pod
Security modes and a default-deny policy.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-26-models
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-26-models}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-26-gateway
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-26-gateway}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-26-client
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-26-client}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

The model servers run with no ServiceAccount token, and their policy admits one
caller: a Pod labelled `app: llm-gateway` in the gateway's namespace. The
selectors sit in one `from` entry, so both must match.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: model, namespace: p12-26-models}
spec:
  replicas: 2
  selector: {matchLabels: {app: model}}
  strategy:
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  template:
    metadata: {labels: {app: model}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: sim
          # v1.1.0
          image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
          args: [--model, bookstore-sim, --mode, random, --port, "8000",
                 --max-num-seqs, "8", --max-model-len, "16384",
                 --time-to-first-token, 300ms, --inter-token-latency, 50ms]
          ports: [{name: http, containerPort: 8000}]
          readinessProbe:
            httpGet: {path: /health, port: http}
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: model, namespace: p12-26-models}
spec:
  selector: {app: model}
  ports: [{name: http, port: 8000, targetPort: http}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: from-the-gateway, namespace: p12-26-models}
spec:
  podSelector: {matchLabels: {app: model}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p12-26-gateway}
          podSelector: {matchLabels: {app: llm-gateway}}
      ports: [{port: 8000}]
```

The gateway is the one workload that calls the API, so it has its own
ServiceAccount, and only its Pod mounts a token. The Role lives in the models
namespace and the subject in the gateway's.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: llm-gateway, namespace: p12-26-gateway}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: llm-gateway, namespace: p12-26-models}
rules:
  - apiGroups: [discovery.k8s.io]
    resources: [endpointslices]
    verbs: [list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: llm-gateway, namespace: p12-26-models}
subjects:
  - {kind: ServiceAccount, name: llm-gateway, namespace: p12-26-gateway}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: llm-gateway
---
apiVersion: v1
kind: Service
metadata: {name: llm-gateway, namespace: p12-26-gateway}
spec:
  selector: {app: llm-gateway}
  ports:
    - {name: http, port: 8080}
    - {name: metrics, port: 9090}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: llm-gateway, namespace: p12-26-gateway}
spec:
  podSelector: {matchLabels: {app: llm-gateway}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p12-26-client}
      ports: [{port: 8080}, {port: 9090}]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p12-26-models}
          podSelector: {matchLabels: {app: model}}
      ports: [{port: 8000}]
    # The API server, for the EndpointSlice watch. It is not a Pod, so there
    # is no selector for it; on kind it listens on 6443.
    - ports: [{port: 6443}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: llm-gateway, namespace: p12-26-gateway}
spec:
  replicas: 1
  selector: {matchLabels: {app: llm-gateway}}
  # Recreate only so that the lab never measures an old configuration.
  strategy: {type: Recreate}
  template:
    metadata: {labels: {app: llm-gateway}}
    spec:
      serviceAccountName: llm-gateway
      automountServiceAccountToken: true # it watches EndpointSlices
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: gateway
          image: p12-26/gateway:lab
          imagePullPolicy: Never
          ports:
            - {name: http, containerPort: 8080}
            - {name: metrics, containerPort: 9090}
          env:
            - {name: MODEL_NAMESPACE, value: p12-26-models}
            - {name: MODEL_SERVICE, value: model}
            - {name: KEYS_FILE, value: /keys/keys.json}
            - {name: OTEL_SERVICE_NAME, value: llm-gateway}
          readinessProbe:
            httpGet: {path: /healthz, port: metrics}
            periodSeconds: 1
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: keys, mountPath: /keys, readOnly: true}]
      volumes: [{name: keys, secret: {secretName: llm-gateway-keys}}]
```

Two limits of these policies. The rule for port 6443 has no `to`, so it allows
that port to any destination; narrow it to your API server's address where you
can. And the client namespace may read port 9090, where the metrics name every
tenant. In production only the scraper should reach it
([NetworkPolicy][netpol]).

The client Pod may resolve names and reach the gateway, and nothing else. The
gateway itself needs no DNS: it finds the API server through the environment the
kubelet sets, and the model Pods by address.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: load, namespace: p12-26-client}
spec:
  podSelector: {matchLabels: {app: load}}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p12-26-gateway}
      ports: [{port: 8080}, {port: 9090}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: load, namespace: p12-26-client}
spec:
  replicas: 1
  selector: {matchLabels: {app: load}}
  template:
    metadata: {labels: {app: load}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: load
          image: p12-26/load:lab
          imagePullPolicy: Never
          args: [idle]
          envFrom: [{secretRef: {name: load-keys}}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 16Mi}
            limits: {memory: 128Mi}
```

The script makes two random keys. The Secret `llm-gateway-keys` holds only their
SHA-256 hashes, and `load-keys` holds the keys for the client.

### Step 1: the tests

The Go toolchain runs in a container that receives the module on standard input.

```bash
in_go "go version && go vet ./... && echo 'vet: clean' && go run honnef.co/go/tools/cmd/staticcheck@$STATICCHECK ./... && echo 'staticcheck: clean'" 2>&1 | grep -v '^go: downloading'
```

<!-- gate: output -->
```text
go version go1.26.12 linux/amd64
vet: clean
staticcheck: clean
```

```bash
in_go "go test -race -count=1 ./..." 2>&1 | grep -v '^go: downloading'
```

<!-- gate: output -->
```text
?       bookstore.example/llm-gateway/cmd/gateway   [no test files]
?       bookstore.example/llm-gateway/cmd/load  [no test files]
ok      bookstore.example/llm-gateway/internal/gateway  2.507s
```

```bash
in_go "go test -run='^\$' -fuzz=FuzzEvents -fuzztime=20s -parallel=2 ./internal/gateway" 2>&1 | grep -v '^go: downloading' | tail -n 3
```

<!-- gate: output -->
```text
fuzz: elapsed: 20s, execs: 68254 (2810/sec), new interesting: 79 (total: 81)
PASS
ok      bookstore.example/llm-gateway/internal/gateway  20.356s
```

The clocks and queues are tested inside [`testing/synctest`][synctest], where
time is virtual and advances only when every goroutine is blocked. A test of a
one-minute limit takes no minute, and it can assert an exact duration. The price
is that nothing may touch a real socket, so the model server is a
`RoundTripper` and the client a `ResponseWriter`. A table and a short fuzz run
cover the event reader, which must never grow without bound or forward half an
event. Each name in `Broken` has a test that shows the difference it makes, so
removing a fix fails the build.

### Step 2: identity and reach

The tenant comes from the key and from nothing else. `Keys.Tenant` hashes the
bearer token and compares it with every stored hash in
[constant time][subtle], so the time taken says nothing about how close a guess
was. A plain SHA-256 is enough only because the keys are long random strings; a
password would need a slow hash.

The request body is parsed into an allow list. The fields kept are `model`,
`messages`, `temperature`, `top_p`, `stop` and `ignore_eos`, plus a capped
`max_tokens` that the gateway sets itself. Anything else is dropped. A deny list
would have to know every field that multiplies the work, such as `n` or
`max_completion_tokens`, in every engine version. A client that sends only
`max_completion_tokens` therefore gets the cap, and reserves the cap; a
production gateway would map that field to `max_tokens` or refuse it.

The gateway also adds `stream_options.include_usage`, without which the stream
ends with no token counts.

Cap `max_tokens` at 64 and send three requests: a good key, a guessed one, and
a good key with a forged `X-Tenant-ID` header.

```bash
gateway MAX_TOKENS=64
```

```bash
client one -max 5
client one -max 5 -key guessed-key
client one -max 5 -tenant chat -forge batch
usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=306 total_ms=507 pieces=5 end=done usage_in=9 usage_out=5
status=401 first_piece_ms=0 total_ms=4 pieces=0 end=refused retry_after="" body={"error":{"message":"unknown API key"}}
status=200 first_piece_ms=306 total_ms=507 pieces=5 end=done usage_in=9 usage_out=5
{"tenant":"chat","tokens_in":9,"tokens_out":5,"estimated":false,"first_token_ms":302,"total_ms":503,"end":"complete"}
```

The second request got 401. The third was served and billed to `chat`, although
it claimed `batch`. The gateway builds a new request for the model server and
copies none of the client's headers, so a header cannot claim anything there
either. It also starts a new trace and ignores the caller's `traceparent` and
`tracestate`. A unit test holds that; the lab client sends neither header.

```bash
client one -max 100000                 # the gateway's cap is 64 here
client one -words 20000                # a 100 kB prompt; the limit is 64 KiB
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=3469 pieces=64 end=done usage_in=9 usage_out=64
status=413 first_piece_ms=0 total_ms=4 pieces=0 end=refused retry_after="" body={"error":{"message":"cannot read the body"}}
```

The first answer stopped at 64 pieces although the client asked for 100000. The
second body is 100 kB, over the 64 KiB limit, and was refused with 413 before it
was parsed.

Now go round the gateway. This step is deliberate.

```bash
client get http://model.p12-26-models:8000/health; echo "exit=$?"
```

<!-- gate: output -->
```text
error: Get "http://model.p12-26-models:8000/health": context deadline exceeded
command terminated with exit code 1
exit=1
```

The call timed out. Two policies stand in its way here: the client's egress
rule and the models' ingress rule. This one call cannot tell you which of them
refused.

Last, what the gateway's own token may do:

```bash
for verb in "list endpointslices.discovery.k8s.io" "watch endpointslices.discovery.k8s.io" "get pods" "get secrets"; do
  echo "$verb: $(kubectl auth can-i $verb -n p12-26-models --as=system:serviceaccount:p12-26-gateway:llm-gateway)"
done
```

<!-- gate: output -->
```text
list endpointslices.discovery.k8s.io: yes
watch endpointslices.discovery.k8s.io: yes
get pods: no
get secrets: no
```

It can list and watch EndpointSlices in one namespace. It cannot read a Pod or a
Secret, so a bug that leaks the token leaks a list of addresses.

### Step 3: pass the stream through

A model server answers with [server-sent events][sse]: lines that start with
`data:`, each event ended by a blank line. Go's server buffers what a handler
writes. `http.NewResponseController(w).Flush()` pushes it out, and since Go 1.20
the same [`ResponseController`][rc] also sets deadlines
([release notes][go120]).
It finds these methods on a wrapped writer through an `Unwrap` method.

**Predict:** an access-log middleware wraps the writer in a struct that has only
the three methods of `http.ResponseWriter`. When does the first token of a
12-token answer reach the client?

```bash
gateway
```

```bash
client one -max 12; usage_log
client one -max 200; usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=859 pieces=12 end=done usage_in=9 usage_out=12
{"tenant":"chat","tokens_in":9,"tokens_out":12,"estimated":false,"first_token_ms":301,"total_ms":855,"end":"complete"}
status=200 first_piece_ms=305 total_ms=10302 pieces=200 end=done usage_in=9 usage_out=200
{"tenant":"chat","tokens_in":9,"tokens_out":200,"estimated":false,"first_token_ms":301,"total_ms":10299,"end":"complete"}
```

With the fix, the first piece arrived after 305 ms, which is the simulator's
300 ms plus a few. Now deliberately hide `Flush`:

```bash
gateway BROKEN=hide-flush
```

```bash
client one -max 12; usage_log
client one -max 200; usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=858 total_ms=858 pieces=12 end=done usage_in=9 usage_out=12
{"tenant":"chat","tokens_in":9,"tokens_out":12,"estimated":false,"first_token_ms":301,"total_ms":854,"end":"complete"}
status=200 first_piece_ms=2063 total_ms=10300 pieces=200 end=done usage_in=9 usage_out=200
{"tenant":"chat","tokens_in":9,"tokens_out":200,"estimated":false,"first_token_ms":302,"total_ms":10296,"end":"complete"}
```

The 12-token answer arrived all at once, at 858 ms. The 200-token answer started
at 2063 ms, after about 36 pieces, or 8 KiB. Go's server sends its first 4 KiB
after about 19 pieces, but that write ends inside a chunk, and Go's HTTP client
waits for the rest of the chunk, which comes with the next 4 KiB. Total times
did not change. The same wrapper hides `SetWriteDeadline`, so the protection of
step 6 is gone as well.

Look at the second and fourth lines of the output. The gateway's own
`first_token_ms` stayed at about 300. It measures when the piece arrived from
the model, so **this fault is invisible in the gateway's metrics**. Measure the
first token at a client, or with a probe that behaves like one.

The fix in [`proxy.go`][fproxy] is small: the status wrapper has an `Unwrap`
method, and every write is followed by a flush whose error is checked.

```go
type statusWriter struct {
	http.ResponseWriter
	code int
}

func (s *statusWriter) Unwrap() http.ResponseWriter { return s.ResponseWriter }
```

Would `httputil.ReverseProxy` have done this for free? Its
[source][rpsrc] flushes at once when the response is `text/event-stream` or has
no known length. It does so through the same `ResponseController` and ignores
the error, so an opaque wrapper silently turns a stream into a buffered answer
there too. The test `TestReverseProxyNeedsUnwrapToo` shows both cases. The
gateway does not use `ReverseProxy` because it must read each event for the
token counts, run clocks between events and build the upstream request anew.

### Step 4: the client leaves

A streamed answer costs GPU time for as long as the model generates it. In Go
the chain is short: the server cancels the request's context when the client's
connection goes, the upstream request is made with that context, and cancelling
it closes connection B. The simulator
[aborts a streamed request][simmet] at its first failed write. A real engine
must be checked for this, streamed and not streamed.

The broken variant makes the upstream call with `context.WithoutCancel`, as
code does when someone wants the usage report to arrive even if the client has
gone. **Predict** what the models do one second after a client leaves a
200-token answer.

```bash
gateway
```

```bash
before=$(model_metric vllm:generation_tokens_total)
client one -max 200 -leave 1s          # 200 tokens take about 10 s
sleep 1
echo "1 s after the client left: running on the models=$(model_metric vllm:num_requests_running)"
metrics '^gateway_inflight_requests '
sleep 12
echo "tokens the models finished for that request: $(( $(model_metric vllm:generation_tokens_total) - before ))"
metrics '^gateway_orphaned_pieces_total '
usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=1000 pieces=14 end=client_left 
1 s after the client left: running on the models=0
gateway_inflight_requests 0
tokens the models finished for that request: 0
gateway_orphaned_pieces_total 0
{"tenant":"chat","tokens_in":5,"tokens_out":14,"estimated":true,"first_token_ms":301,"total_ms":997,"end":"client_gone"}
```

One second after the client left, nothing ran on the models and no slot was
held. Read the fourth line with care: the simulator does not add an aborted
request to `vllm:generation_tokens_total`, so 0 means that no request was run to
its end, not that no token was made. The record shows 14 pieces, the estimate
flag, and `client_gone`.

Now deliberately detach the context.

```bash
gateway BROKEN=detached-context
```

```bash
before=$(model_metric vllm:generation_tokens_total)
client one -max 200 -leave 1s          # 200 tokens take about 10 s
sleep 1
echo "1 s after the client left: running on the models=$(model_metric vllm:num_requests_running)"
metrics '^gateway_inflight_requests '
sleep 12
echo "tokens the models finished for that request: $(( $(model_metric vllm:generation_tokens_total) - before ))"
metrics '^gateway_orphaned_pieces_total '
usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=1000 pieces=14 end=client_left 
1 s after the client left: running on the models=1
gateway_inflight_requests 1
tokens the models finished for that request: 200
gateway_orphaned_pieces_total 184
{"tenant":"chat","tokens_in":9,"tokens_out":200,"estimated":false,"first_token_ms":301,"total_ms":10296,"end":"client_gone"}
```

The client got the same 14 pieces. The model server went on to produce all 200
tokens, the slot stayed taken, and the gateway read another 184 pieces for
nobody.

The detached call bought one thing: exact token counts. The fixed gateway loses
them, because the usage report comes at the end of the stream. It charges the
estimated prompt and one token for each piece it saw, and marks the record
`estimated`. An engine need not send one token per piece, so treat that number
as a floor to reconcile, not as a bill.

### Step 5: three clocks

An answer has three durations that fail differently. The wait for the first
token includes the model server's queue and the reading of the prompt. The gap
between tokens is short and steady while the model is alive. The whole answer
can run for minutes.

One timeout cannot serve all three. Set it long enough for a long answer and a
dead model holds a slot for that long. Set it short enough to notice a dead
model and it cuts good answers. So the gateway has a timer for the first piece,
a second that is stopped while an event is handled and started again while it
waits for the next, and a third for the whole call. Each cancels the upstream
request with its own cause, and `context.Cause` tells the record which one
fired. The gap timer does not run while the gateway writes to the client, so a
slow reader is not mistaken for a stalled model. The gateway counts only
`delta.content` as a piece; a model that streams reasoning in another field needs
that field counted too, or the first-token clock cuts it while it works.

A healthy answer of 10 seconds under a 2 s first-token clock and a 1 s gap
clock:

```bash
gateway TTFT_TIMEOUT=2s IDLE_TIMEOUT=1s TOTAL_TIMEOUT=60s
```

```bash
client one -max 200; usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=10299 pieces=200 end=done usage_in=9 usage_out=200
{"tenant":"chat","tokens_in":9,"tokens_out":200,"estimated":false,"first_token_ms":302,"total_ms":10295,"end":"complete"}
```

Now deliberately use one clock for everything, at 5 s:

```bash
gateway BROKEN=one-clock TOTAL_TIMEOUT=5s
```

```bash
client one -max 200; usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=306 total_ms=5005 pieces=94 end=error_event {"error":{"type":"total_timeout"}}
{"tenant":"chat","tokens_in":5,"tokens_out":94,"estimated":true,"first_token_ms":301,"total_ms":5001,"end":"total_timeout"}
```

The answer was cut at 94 of 200 pieces. The status was already 200, so the only
place left to say why is the stream itself: the gateway sends an error event
and no `[DONE]`. **A client must treat a stream without `[DONE]` as cut.**

To see the other clocks fire, set each below what the simulator does.

```bash
gateway TTFT_TIMEOUT=100ms
```

```bash
client one -max 20; usage_log
```

<!-- gate: output -->
```text
status=504 first_piece_ms=0 total_ms=104 pieces=0 end=refused retry_after="" body={"error":{"message":"first_token_timeout"}}
{"tenant":"chat","tokens_in":5,"tokens_out":0,"estimated":true,"first_token_ms":0,"total_ms":101,"end":"first_token_timeout"}
```

```bash
gateway IDLE_TIMEOUT=20ms
```

```bash
client one -max 20; usage_log
```

<!-- gate: output -->
```text
status=200 first_piece_ms=306 total_ms=326 pieces=1 end=error_event {"error":{"type":"idle_timeout"}}
{"tenant":"chat","tokens_in":5,"tokens_out":1,"estimated":true,"first_token_ms":302,"total_ms":322,"end":"idle_timeout"}
```

Before the first byte a clock gives a real status, 504. After it, only the
event. Both requests were charged their prompt estimate, and the second its one
piece, because the model server did that work.

### Step 6: a client that stops reading

A client that stops reading does not disconnect. TCP fills the buffers on the
way, then the next `Write` blocks, and a handler that is blocked in `Write`
reads nothing from the model and releases nothing. No context is cancelled.

The server's `WriteTimeout` is the wrong tool: it covers the whole response, so
it would cut every long answer ([20.01][c2001] step 3). The gateway instead sets
a deadline before each write with `SetWriteDeadline`. It also caps the kernel's
send buffer: it asks for 32 KiB, and Linux reserves twice that, for its own
overhead. Left alone, Linux can grow the buffer to megabytes and hide a stopped
reader until the whole answer is in memory.

The lab gives the gateway **one** slot, starts a client that reads 64 bytes of a
60 s answer and stops, and 30 seconds later asks for a short answer as another
tenant. The write deadline is 2 s.

```bash
gateway SLOTS=1 WRITE_TIMEOUT=2s
```

```bash
client stall -max 1200 -hold 40s > stall.txt 2>&1 &     # a 60 s answer
sleep 30
metrics '^gateway_inflight_requests '
echo "running on the models=$(model_metric vllm:num_requests_running)"
client one -max 5 -tenant batch                         # the gateway has one slot
wait
cat stall.txt; rm stall.txt
usage_log 2
```

<!-- gate: output -->
```text
gateway_inflight_requests 0
running on the models=0
status=200 first_piece_ms=305 total_ms=506 pieces=5 end=done usage_in=9 usage_out=5
held 40s, read 64 bytes while holding and 47490 after, answer complete=false
{"tenant":"chat","tokens_in":5,"tokens_out":204,"estimated":true,"first_token_ms":302,"total_ms":12497,"end":"client_slow"}
{"tenant":"batch","tokens_in":9,"tokens_out":5,"estimated":false,"first_token_ms":301,"total_ms":502,"end":"complete"}
```

The write failed, the slot was free and the model idle when checked, and the
other tenant waited for nothing. The record ends `client_slow`. It did not end
2 s after the client stopped: the buffers had to fill first, and the request ran
12.5 s.

Now deliberately remove the deadline, and run the same commands.

```bash
gateway SLOTS=1 BROKEN=no-write-deadline
```

<!-- gate: output -->
```text
gateway_inflight_requests 1
running on the models=1
status=200 first_piece_ms=30525 total_ms=30726 pieces=5 end=done usage_in=9 usage_out=5
held 40s, read 64 bytes while holding and 277686 after, answer complete=true
{"tenant":"chat","tokens_in":9,"tokens_out":1200,"estimated":false,"first_token_ms":301,"total_ms":60532,"end":"complete"}
{"tenant":"batch","tokens_in":9,"tokens_out":5,"estimated":false,"first_token_ms":303,"total_ms":30722,"end":"complete"}
```

The stalled client held the only slot for the full 60 s. The other tenant's
five tokens took 30.7 s. After its 40 s the client read the rest and got a
complete answer, which is why the record looks healthy.

The deadline has a cost. A reader that does read, at 2000 bytes a second:

```bash
gateway SLOTS=1 WRITE_TIMEOUT=2s
```

```bash
client stall -max 1200 -hold 40s -rate 2000
usage_log
```

<!-- gate: output -->
```text
held 40s, read 76083 bytes while holding and 0 after, answer complete=false
{"tenant":"chat","tokens_in":5,"tokens_out":328,"estimated":true,"first_token_ms":301,"total_ms":18727,"end":"client_slow"}
```

It was cut too. A write returns only when the kernel has room, so a deadline per
write also sets a lowest reading speed, which depends on the buffers on the way.
This run does not measure where that speed is. Choose `WRITE_TIMEOUT` with your
slowest real client in mind, and watch how many records end `client_slow`.

### Step 7: limits, 429 and 503

Slots bound the work sent to the model servers. A queue bounds the work that
waits, and it must be short, because a request that waits longer than the client
will is wasted. The gateway has two bounds on the queue, and they mean different
things to a caller.

| Answer | Meaning | `Retry-After` |
|---|---|---|
| [429][r429] | **Your** queue is full, or your budget is used up | 1 s, or the end of the budget window |
| [503][r503] | **The gateway** is full, no slot came in time, or no model server is ready | 5 s (1 s with no model server) |

A client that gets 429 should slow down. One that gets 503 did nothing wrong,
and a load balancer may try elsewhere. Both carry `Retry-After`
([RFC 9110][r503]).

Two slots, two waiting requests per tenant, three in total. `batch` sends 8
requests and then `chat` sends 4.

```bash
gateway SLOTS=2 QUEUE_LEN=2 MAX_WAITING=3
```

```bash
client many -tenant batch -n 8 -max 100 > batch.txt &
sleep 1
client many -tenant chat -n 4 -max 100
wait
cat batch.txt; rm batch.txt
```

<!-- gate: output -->
```text
tenant=chat sent=4 wall_ms=14830 served=1 queue_wait_ms: median=9549 max=9549
  1 x 200_done
  3 x 503_refused retry_after="5" body={"error":{"message":"the gateway has too many requests waiting"}}
tenant=batch sent=8 wall_ms=10559 served=4 queue_wait_ms: median=5278 max=5279
  4 x 200_done
  4 x 429_refused retry_after="1" body={"error":{"message":"this tenant has too many requests waiting"}}
```

`batch` got two slots and two queue places, and its other four got 429. That
left one place of three for `chat`: one request waited 9.5 s and was served, and
three got 503.

### Step 8: fairness by tokens

With one queue, first come, first served, a tenant that sends many long requests
decides how long everyone else waits. A queue per tenant served in turn is not
enough either, because one turn can mean 10 tokens or 1000.

The scheduler uses **deficit round robin**. Each tenant has a counter, its
deficit. A visit adds a quantum of 256 tokens to it, and the tenant's oldest
request runs once the deficit covers its estimated cost. The cost is then
taken from the deficit. A tenant that sends long requests is therefore served
less often. The estimate is the prompt (about four characters to a token) plus
`max_tokens`, the most the model can produce. When the request ends, the
difference between the estimate and the real usage goes back to the deficit.
An idle tenant keeps its debt and loses its credit, so it cannot save up
turns.

```go
head := s.queues[name][0]
if !s.fifo && s.deficit[name] < head.cost {
	s.deficit[name] += quantum
	s.ring = append(s.ring[1:], name) // next tenant's turn
	continue
}
```

**Predict:** `batch` queues 12 answers of 5 s, and a second later `chat` sends 8
of 0.8 s. Two slots. First with one queue, which is deliberate:

```bash
gateway SLOTS=2 BROKEN=fifo
```

```bash
client many -tenant batch -n 12 -max 100 > batch.txt &     # 12 answers of 5 s
sleep 1
client many -tenant chat -n 8 -max 10                      # 8 answers of 0.8 s
wait
cat batch.txt; rm batch.txt
```

<!-- gate: output -->
```text
tenant=chat sent=8 wall_ms=33668 served=8 queue_wait_ms: median=32154 max=32908
  8 x 200_done
tenant=batch sent=12 wall_ms=31658 served=12 queue_wait_ms: median=15826 max=26375
  12 x 200_done
```

Then with a queue per tenant:

```bash
gateway SLOTS=2
```

```bash
client many -tenant batch -n 12 -max 100 > batch.txt &     # 12 answers of 5 s
sleep 1
client many -tenant chat -n 8 -max 10                      # 8 answers of 0.8 s
wait
cat batch.txt; rm batch.txt
```

<!-- gate: output -->
```text
tenant=chat sent=8 wall_ms=12569 served=8 queue_wait_ms: median=11055 max=11809
  8 x 200_done
tenant=batch sent=12 wall_ms=34674 served=12 queue_wait_ms: median=18840 max=29389
  12 x 200_done
```

| Median wait for a slot | One queue | Queue per tenant |
|---|---|---|
| `chat` (8 short) | 32.2 s | 11.1 s |
| `batch` (12 long) | 15.8 s | 18.8 s |

`chat` waited a third as long, and `batch` paid about 3 s more at the median.
The wait did not go to zero. A slot in use is never taken back, and a quantum of
256 lets `batch` run two requests of about 105 tokens in one turn. A smaller
quantum would interleave more finely; that was not tried.

### Step 9: the budget

A tokens-per-window budget has one trap. The cost is known only afterwards. The
obvious code checks that the tenant has budget left, calls the model, then adds
the cost. Twenty requests that arrive together all read the same "used" before
any of them adds to it.

The gateway **reserves** the estimate under a lock before the call and
**settles** it afterwards: it replaces the estimate with the real count, which
is zero for a request that never reached a model and the partial count for one
that was cut. Settling happens in a `defer`, so no return path skips it.

With a budget of 350 tokens, each request reserves about 105: 100 of
`max_tokens` and the prompt.

```bash
gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m
```

```bash
client many -n 20 -max 100
```

<!-- gate: output -->
```text
tenant=chat sent=20 wall_ms=5290 served=3 queue_wait_ms: median=0 max=0
  3 x 200_done
  17 x 429_refused retry_after="58" body={"error":{"message":"token budget used up"}}
```

Three fit. The other 17 were refused, with a `Retry-After` that points at the
end of the window. Now the deliberate version that checks, calls and charges:

```bash
gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m BROKEN=check-then-charge
```

```bash
client many -n 20 -max 100
```

<!-- gate: output -->
```text
tenant=chat sent=20 wall_ms=10645 served=20 queue_wait_ms: median=0 max=0
  20 x 200_done
```

All 20 passed. At 9 prompt tokens and 100 answer tokens each, that is about
2,180 tokens against a budget of 350.

**Now the honest limit.** The counter is a map in one process. Run two replicas
with the fixed code. The script sets `REPLICAS=2` before this call; `gateway`
does not print it.

```bash
gateway SLOTS=32 BUDGET=350 BUDGET_WINDOW=10m
```

```bash
client many -n 30 -max 100
```

<!-- gate: output -->
```text
tenant=chat sent=30 wall_ms=5311 served=6 queue_wait_ms: median=0 max=0
  6 x 200_done
  24 x 429_refused retry_after="32" body={"error":{"message":"token budget used up"}}
```

Six passed, three on each replica. The budget is per replica, and so are the
slots and the queues: two replicas allow twice the number of each. A budget
that must hold across replicas needs a shared store that reserves atomically.
[20.02][c2002] shows how to take from a counter atomically in a database, and
[12.18][c1218] a shared counter behind a gateway product. Neither is built
into this program. For an example of reserve and settle against a shared Redis
store, see [forgepoint pull request 22][forge22] (merged): one Redis script
takes the prompt estimate plus the output limit from the team's bucket before
the provider is called, and settling returns what was not used or charges the
extra.

### Step 10: endpoints and a rollout

The gateway does not send requests to the Service's address. It keeps the set of
ready Pods itself, so that it chooses the Pod for each request, records its name
and can avoid one. The set comes from [EndpointSlices][eps], an API that has
been stable since Kubernetes 1.21.

[`endpoints.go`][fend] does it with a client-go informer set up by hand. It has
four parts.

- **List and watch.** A `ListWatch` with the label selector
  `kubernetes.io/service-name=model`. client-go 0.37 first asks for the current
  objects as a stream on a watch (`sendInitialEvents=true`, the WatchList
  feature, see [streaming lists][stream]) and then stays on that watch. It falls
  back to a plain list where the server cannot do that, so the Role grants both
  `list` and `watch`.
- **Store.** A map from slice name to slice. One Service can have several
  slices; by default a slice holds up to 100 endpoints ([docs][eps]). The set
  is joined, sorted and stripped of duplicates when it is read.
- **Which endpoints.** `ready` means serving and not terminating. A terminating
  endpoint gets no new request, unless nothing is ready and it still reports
  `serving`; then it beats an error, which is also what kube-proxy does
  ([KEP-1669][k1669]; the conditions are from [KEP-1672][k1672]).
- **The tombstone.** If an object was deleted while the watch was down, the
  delete handler gets a [`DeletedFinalStateUnknown`][tomb] instead of the
  object. A handler that only type-asserts the slice ignores it and keeps dead
  addresses for ever.

`Watch` returns only after the first list is stored, so a ready Pod has seen the
whole list. The list can still be empty, and then requests get 503. A
[controller-runtime cache][crcache] does the list, watch, store and sync wait
for you. Writing them once shows what you are relying on.

```bash
gateway SLOTS=8
```

```bash
kubectl get endpointslices -n p12-26-models -l kubernetes.io/service-name=model -o json | jq -r '.items[].endpoints[] | "\(.targetRef.name) ready=\(.conditions.ready) serving=\(.conditions.serving) terminating=\(.conditions.terminating)"'
```

<!-- gate: output -->
```text
model-85bd4c855-nc2h8 ready=true serving=true terminating=false
model-85bd4c855-grnlx ready=true serving=true terminating=false
```

Now restart the model Deployment while four workers send requests in a loop.

```bash
client loop -for 40s -workers 4 -max 40 > loop.txt &       # 2.3 s answers
sleep 5
kubectl rollout restart deployment/model -n p12-26-models
kubectl rollout status deployment/model -n p12-26-models --timeout=180s | tail -n 1
wait
cat loop.txt; rm loop.txt
metrics '^gateway_requests_total'
kubectl get endpointslices -n p12-26-models -l kubernetes.io/service-name=model -o json | jq -r '.items[].endpoints[] | "\(.targetRef.name) ready=\(.conditions.ready)"'
```

<!-- gate: output -->
```text
deployment.apps/model restarted
deployment "model" successfully rolled out
requests=68 outcomes={"200_done":68}
gateway_requests_total{end="complete",model="bookstore-sim",tenant="chat"} 68
model-5df9b59698-ns5dg ready=true
model-5df9b59698-rpv72 ready=true
```

All 68 requests completed, and the set now holds two new Pods. Three things made
that likely: `maxUnavailable: 0`, a readiness probe, and a gateway that stops
choosing a Pod as soon as its slice says so. The answers were 2.3 s long. This
run says nothing about an answer that outlasts the Pod's grace period, or a
server that exits at once on SIGTERM. [12.15][c1215] measures rolling model
servers under traffic.

### Step 11: record and trace

While the process lives, one request that gets a slot leaves one usage line, one
span and a change to a fixed set of metric series. None holds the prompt or the answer: logs and traces
are read by more people than the data is.

```bash
gateway
```

```bash
client one -words 6 -max 20
sleep 7                                   # spans are exported in batches
kubectl logs -n p12-26-gateway deploy/llm-gateway | grep '"msg":"usage"' | tail -n 1
kubectl logs -n p12-26-gateway deploy/llm-gateway | jq -c 'select(.SpanContext != null) | {Name, TraceID: .SpanContext.TraceID, Status: .Status.Code, Attributes: (.Attributes | add)}' | tail -n 1
echo "lines with the prompt in them: $(kubectl logs -n p12-26-gateway deploy/llm-gateway | grep -c 'book book')"
metrics '^gateway_(requests|tokens|refused)_total'
```

<!-- gate: output -->
```text
status=200 first_piece_ms=305 total_ms=1259 pieces=20 end=done usage_in=11 usage_out=20
{"time":"2026-12-24T10:00:24.048195767Z","level":"INFO","msg":"usage","tenant":"chat","model":"bookstore-sim","backend":"model-5df9b59698-rpv72","tokens_in":11,"tokens_out":20,"estimated":false,"queued_ms":0,"first_token_ms":301,"total_ms":1256,"end":"complete","trace_id":"13047fbc03cce4ac0a115784333f5182"}
{"Name":"chat bookstore-sim","TraceID":"13047fbc03cce4ac0a115784333f5182","Status":"Unset","Attributes":{"gen_ai.operation.name":"chat","gen_ai.provider.name":"vllm","gen_ai.request.model":"bookstore-sim","gen_ai.usage.input_tokens":11,"gen_ai.usage.output_tokens":20,"gateway.tenant":"chat","gateway.end":"complete","gen_ai.response.time_to_first_chunk":0.301891292}}
lines with the prompt in them: 0
gateway_requests_total{end="complete",model="bookstore-sim",tenant="chat"} 1
gateway_tokens_total{direction="input",model="bookstore-sim",tenant="chat"} 11
gateway_tokens_total{direction="output",model="bookstore-sim",tenant="chat"} 20
```

- **The record** has the tenant, model, backend Pod, tokens in and out, whether
  they are estimates, queue time, first-token time, total time, the end reason
  and the trace ID. It names the Pod, not its address.
- **The prompt** was "book" six times, and no log line contains it. The
  reservation had estimated 8 prompt tokens; the server counted 11.
- **The span** takes its name (the operation and the model) and its `gen_ai.*`
  attribute names from the OpenTelemetry GenAI conventions. It does not set
  `gen_ai.request.stream` or `error.type`, which they require for a streaming
  call and for a failed one. Those conventions
  moved to their own repository, whose release [v0.1.0][genai] has status
  **Development**. Expect names to change. The lab prints spans with the stdout
  exporter; a real deployment sends them with OTLP.
- **The labels** come from the key file, the model list and a list of constants.
  A model name that is not in the list is refused, so a caller cannot create
  series.

Requests refused before a slot appear in `gateway_refused_total` and the access
log, not as a usage line. A client that leaves while still queued is counted in
neither.

### Step 12: rebuild it

This step is described under [Rebuild it](#rebuild-it).

### Step 13: what it used

```bash
gateway SLOTS=8
```

```bash
client many -n 32 -max 100
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(kind get nodes --name "$(kubectl config current-context | sed 's/^kind-//')")
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```text
tenant=chat sent=32 wall_ms=21252 served=32 queue_wait_ms: median=10592 max=15910
  32 x 200_done
NAME                      MEM USAGE / LIMIT     CPU %
bookstore-control-plane   693.1MiB / 15.61GiB   11.94%
some avg10=0.00 avg60=0.00 avg300=0.00 total=121
full avg10=0.00 avg60=0.00 avg300=0.00 total=79
```

The whole node used 693.1 MiB after the run, and the kernel reported no memory
pressure. These are numbers from one runner with simulators, not a size for your
gateway.

To clean up after a run with `LAB_KEEP=1`, delete the three namespaces.

```bash
kubectl delete ns p12-26-models p12-26-gateway p12-26-client
```

## Rebuild it

A model Pod that is being replaced can refuse a connection or answer 503 before
it sends a byte. As shipped, the client gets 502. Add **one retry on another
Pod**, in [`proxy.go`][fproxy]. Acceptance checks:

- a refused connection or a 5xx answer before the first byte is tried once on a
  different model server
- nothing is retried after the first byte has reached the client
- at most one retry per request
- a retry budget: one retry for each ten requests, with a burst of ten

A clock that ran out is not a reason to retry, because the model may still be
working on the request. The budget matters when every server fails: without it a
retry per request doubles the load on servers that are already in trouble
([02.08][c0208]).

The checks are in [`rebuild_test.go`][rtest], behind a build tag, and
[`check.sh`][check] runs them and then all the other tests. Work on a copy, with
Go 1.26 installed:

```bash
cp -r full-guide/examples/llm-gateway ~/rebuild-12-26
bash ~/rebuild-12-26/rebuild/check.sh
```

In the recorded run the checks failed on the program as shipped:

```bash
in_go "bash rebuild/check.sh" 2>&1 | grep -v '^go: downloading' | grep -E '^(--- FAIL|FAIL|ok|rebuild)|_test.go' | head -n 12
```

<!-- gate: output -->
```text
--- FAIL: TestRetryBeforeTheFirstByte (0.00s)
    rebuild_test.go:73: refuse: status 502, "{\"error\":{\"message\":\"upstream_error\"}}\n"
    rebuild_test.go:76: refuse: calls [model-2:8000], want two different model servers
--- FAIL: TestRetryOnlyOnce (0.00s)
    rebuild_test.go:97: calls 1, status 502
--- FAIL: TestRetryBudget (0.01s)
    rebuild_test.go:112: 200 requests made 200 calls, want between 215 and 231
FAIL
FAIL    bookstore.example/llm-gateway/internal/gateway  0.021s
FAIL
```

The check that nothing is retried after the first byte passes already, because
nothing is retried at all. It is there to catch your change.

A sealed answer is base64 encoded under `rebuild/answer/`, so that you do not
read it by accident. The script applies it to a copy:

```bash
in_go "base64 -d rebuild/answer/retry.patch.b64 | git apply && bash rebuild/check.sh" 2>&1 | grep -v '^go: downloading' | tail -n 4
```

<!-- gate: output -->
```text
ok      bookstore.example/llm-gateway/internal/gateway  0.021s
ok      bookstore.example/llm-gateway/internal/gateway  0.737s
rebuild: PASS
```

`LAB_ONLY=12` runs this step alone, with no cluster work. The retry was checked
by these tests only; it was not deployed to the cluster.

## Cited, not run

The lab did not show the following. Where there is a source, it is linked.

- **A real engine or a GPU.** The [simulator][simmet] says nothing about real
  token timing, batching or how an engine behaves when a request is aborted.
- **Several EndpointSlices for one Service:** unit test only. The control plane
  splits above [100 endpoints by default][eps].
- **The tombstone after a missed delete:** unit test only
  ([client-go][tomb]).
- **The fall back to serving, terminating endpoints** when none is ready: unit
  test only ([KEP-1669][k1669]).
- **A model that goes silent before or during an answer:** unit test under
  `synctest`. The lab fired the clocks by setting them below the simulator's
  timing.
- **A budget shared across replicas:** not built. See [20.02][c2002] and
  [12.18][c1218].
- **The retry on another Pod:** the rebuild tests only.
- **OTLP export of spans:** the lab used the stdout exporter.
- **The script on macOS, or against a cluster you already use for other work:**
  recorded on a Linux runner only.
- **Continuing an answer on another Pod** after bytes were sent: out of scope.

## How it works under the hood

**Where bytes wait.** Between the model and the reader there are several
buffers: the event reader's, the HTTP server's, the kernel's send buffer on the
gateway, the network, and the client's receive buffer. Flushing empties the
server's buffer into the kernel. It does not make the client read. That is why
step 3 is about flushing and step 6 about deadlines.

**How cancellation travels.** The server cancels the request context when the
connection closes, and also when a write fails. The gateway therefore decides
`client_slow` or `client_gone` from the write's error, not from the context:
a deadline error means the reader was too slow. The upstream context is a child
made with `context.WithCancelCause`, so a clock can cancel it with a reason.

**Deadlines on a write.** Each write's deadline is now plus `WriteTimeout`,
never later than the request's arrival plus `TOTAL_TIMEOUT` plus one second. A
timer can cancel a context but cannot interrupt a blocked `Write`, so the cap is
what ends a stalled write at the total limit. The spare second lets the gateway
still say why. One consequence, read from the code and not measured: the cap
counts from arrival, while the total timer counts from the call to the model, so
a request that queued for long has less time to be written than the timer
allows.

**An event is forwarded whole.** The reader collects lines up to the blank
line, with a 64 KiB bound, and passes the lines on unchanged, with LF line
ends. An event cut off before its blank line is dropped, because half an event
would corrupt the stream. JSON it cannot parse is passed through for the
client to judge.

**The slot race.** A request can time out in the queue at the moment a slot is
granted to it. `acquire` checks `granted` under the lock and hands the slot on,
so it is not lost, and gives the tenant back the cost of the turn.

**Shutdown.** On SIGTERM the server stops accepting and gives streams 25 s to
finish, inside a grace period of 30 s. An answer longer than that is cut. The
process then exits, so a stream cut this way leaves no usage line and no span. A
gateway that bills would cancel the remaining requests and wait for their
handlers before exiting; this one does not.
[20.01][c2001] covers the order.

## Production notes

- **Terminate TLS** for clients, and consider it to the model servers.
- **Keys are read once at start.** Rotating one needs a restart, or a watch on
  the file, which is not built.
- **Decide what is shared.** With `n` replicas the slots, queues and budgets are
  multiplied by `n`. Either divide the settings, or move the budget to a store.
- **Size the clocks from your own traffic.** Take the first-token clock from the
  tail of first-token time under load, the gap clock from the longest healthy
  pause, and the total from the largest `max_tokens` you allow.
- **Watch the end reasons.** `gateway_requests_total` by `end` separates model
  trouble (`first_token_timeout`, `idle_timeout`, `upstream_error`) from client
  behaviour (`client_gone`, `client_slow`).
- **Reconcile estimated records** with the model server's own counters before
  you bill from them ([12.18][c1218]).
- **Remove `Broken`.** It exists so that the lab can measure; a switch that
  turns a protection off does not belong in a production build. Drop
  `ignore_eos` from the allow list too; only the simulator needs it, and it lets
  any caller force an answer to run to `max_tokens`.
- **Endpoint choice is round robin here.** It ignores queue depth and prefix
  cache. [12.15][c1215] shows what a picker adds.

## Quick Reference

The gateway's settings and their defaults. The lab overrides some of them.

| Variable | Default | Limits |
|---|---|---|
| `SLOTS` | 4 | Requests at the model servers at once |
| `QUEUE_LEN` | 32 | Waiting requests per tenant, then 429 |
| `MAX_WAITING` | 64 | Waiting requests in total, then 503 |
| `QUEUE_WAIT` | 60s | Longest wait for a slot, then 503 |
| `TTFT_TIMEOUT` | 10s | Call to first piece |
| `IDLE_TIMEOUT` | 5s | One piece to the next |
| `TOTAL_TIMEOUT` | 5m | The whole answer |
| `WRITE_TIMEOUT` | 5s | One write to the client |
| `MAX_TOKENS` | 4096 | Cap and default of `max_tokens` |
| `BUDGET` | 1000000 | Tokens per tenant per window, per replica |
| `BUDGET_WINDOW` | 1m | The window |
| `MODELS` | `bookstore-sim` | Models a client may name |

The body limit is 64 KiB and is not a variable.

```bash
# vet, race detector and tests of the module
cd full-guide/examples/llm-gateway
go vet ./... && go test -race ./...

# the gateway's account of requests, and its series
kubectl logs -n <ns> deploy/llm-gateway | grep '"msg":"usage"'
kubectl port-forward -n <ns> deploy/llm-gateway 9090:9090
curl -s localhost:9090/metrics | grep '^gateway_'

# the least the gateway needs, checked
kubectl auth can-i watch endpointslices.discovery.k8s.io -n <models-ns> \
  --as=system:serviceaccount:<ns>:llm-gateway
```

Checklist:

- [ ] The tenant comes from a verified credential, never from a client header.
- [ ] Every wrapper of `http.ResponseWriter` has `Unwrap`, and first-token time
      is measured at a client.
- [ ] The upstream call is cancelled when the client goes.
- [ ] First token, gap and total each have a clock; each write has a deadline.
- [ ] Queues are bounded, and 429 and 503 carry `Retry-After`.
- [ ] Budget is reserved before the call and settled on every path.
- [ ] Only the gateway can reach the model servers.
- [ ] No prompt or answer text in logs, traces or metric labels.

## Test your understanding

1. Your dashboard shows a first-token time of 300 ms and users say the answer
   appears all at once after several seconds. Name two places to look.

    <details><summary>Show answer</summary>

    A wrapper around the response writer without `Unwrap`, in the gateway or in
    middleware; and any proxy between the client and the gateway that buffers.
    The gateway's own first-token number is taken before its write.

    </details>

2. A colleague detaches the upstream context so that usage is always exact. What
   does this cost, and what would you do instead?

    <details><summary>Show answer</summary>

    The model generates the rest of every abandoned answer and the slot stays
    taken: in the lab the model produced all 200 tokens, and the gateway read 184
    of the pieces after the client had gone. Charge the estimate,
    mark it, and reconcile with the model server's counters.

    </details>

3. Why is the gap clock stopped while the gateway writes to the client?

    <details><summary>Show answer</summary>

    Otherwise a slow reader would look like a stalled model. The write deadline
    covers the reader.

    </details>

4. A caller sends `X-Tenant-ID: batch` with the `chat` key. Who is charged, and
   what reaches the model server? What would change if the gateway copied the
   client's headers upstream?

    <details><summary>Show answer</summary>

    `chat` is charged, and no client header reaches the model server. With copied
    headers, anything behind the gateway that trusts that header could be told
    the wrong tenant.

    </details>

5. You scale the gateway from two replicas to six. What happens to the budget,
   and to the pressure on the model servers?

    <details><summary>Show answer</summary>

    Each tenant may use three times as many tokens per window, and the models may
    receive three times as many requests at once, unless you divide the settings
    or share them.

    </details>

6. An access policy lets every Pod in the gateway's namespace reach the models.
   What does that break?

    <details><summary>Show answer</summary>

    Any Pod there can call a model with no key, no budget and no record. The
    policy selects both the namespace and the gateway's label.

    </details>

## Further reading

- Martin Kleppmann, _Designing Data-Intensive Applications_, 1st edition,
  chapter 8, "The Trouble with Distributed Systems": why a timeout is a guess.
- [Server-sent events][sse]: the stream format.
- [`net/http.ResponseController`][rc] and [`testing/synctest`][synctest].
- [EndpointSlices][eps]: conditions and how slices are split.
- [OpenTelemetry GenAI conventions, v0.1.0][genai].
- [Simulator configuration][simcfg] and [metrics][simmet].

[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0206]: ../02-networking/06-network-policies.md
[c0208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[c0501]: ../05-security/01-authn-authz-rbac.md
[c0502]: ../05-security/02-pod-security.md
[c1209]: 09-securing-llm-serving-and-model-supply-chain.md
[c1215]: 15-inference-routing-and-multi-host-serving.md
[c1218]: 18-releasing-and-metering-an-llm-service.md
[c2001]: ../20-services-behind-the-platform/01-a-go-service-that-survives-production.md
[c2002]: ../20-services-behind-the-platform/02-writes-that-stay-correct.md
[src]: ../examples/llm-gateway/
[fproxy]: ../examples/llm-gateway/internal/gateway/proxy.go
[fsched]: ../examples/llm-gateway/internal/gateway/scheduler.go
[fend]: ../examples/llm-gateway/internal/gateway/endpoints.go
[ftel]: ../examples/llm-gateway/internal/gateway/telemetry.go
[fsse]: ../examples/llm-gateway/internal/gateway/sse.go
[freq]: ../examples/llm-gateway/internal/gateway/request.go
[fcfg]: ../examples/llm-gateway/internal/gateway/config.go
[fbud]: ../examples/llm-gateway/internal/gateway/budget.go
[fauth]: ../examples/llm-gateway/internal/gateway/auth.go
[fmain]: ../examples/llm-gateway/cmd/gateway/main.go
[fload]: ../examples/llm-gateway/cmd/load/main.go
[rtest]: ../examples/llm-gateway/internal/gateway/rebuild_test.go
[check]: ../examples/llm-gateway/rebuild/check.sh
[script]: ../examples/security-lab/labs/12-26.sh
[transcript]: ../examples/security-lab/evidence/12-26.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51558013782
[sim]: https://github.com/llm-d/llm-d-inference-sim/releases/tag/v1.1.0
[simds]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/pkg/dataset/dataset.go
[simmet]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md
[simcfg]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[synctest]: https://pkg.go.dev/testing/synctest
[subtle]: https://pkg.go.dev/crypto/subtle#ConstantTimeCompare
[sse]: https://html.spec.whatwg.org/multipage/server-sent-events.html
[rc]: https://pkg.go.dev/net/http#ResponseController
[go120]: https://go.dev/doc/go1.20
[forge22]: https://github.com/abd-ulbasit/forgepoint/pull/22
[rpsrc]: https://go.dev/src/net/http/httputil/reverseproxy.go
[r429]: https://www.rfc-editor.org/rfc/rfc6585#section-4
[r503]: https://www.rfc-editor.org/rfc/rfc9110#section-10.2.3
[stream]: https://kubernetes.io/docs/reference/using-api/api-concepts/#streaming-lists
[eps]: https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/
[k1669]: https://www.k8s.dev/resources/keps/1669/
[k1672]: https://www.k8s.dev/resources/keps/1672/
[tomb]: https://pkg.go.dev/k8s.io/client-go/tools/cache#DeletedFinalStateUnknown
[crcache]: https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/cache
[genai]: https://github.com/open-telemetry/semantic-conventions-genai/releases/tag/v0.1.0
[c1228]: 28-a-retrieval-service-with-an-evaluation-gate.md
