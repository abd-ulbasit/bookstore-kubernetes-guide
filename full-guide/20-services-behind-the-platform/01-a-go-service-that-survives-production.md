# A Go service that survives production

> A Go HTTP service is ready for production when every place a request can
> wait has a limit, and each limit has a named answer for when it is hit. This
> chapter takes the orders service of the Bookstore, names the places where it
> waits without a limit, and repairs them inside one process.

**Estimated time:** about 45 min read, about 30 min hands-on (scripted, about
17 min on the recorded runner)

**Prerequisites:** [Part 11 ch.02][r1]
(steps 0b to 0e, for the Go basics), [Part 01 ch.02][r2],
[Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md),
[Part 06 ch.03](../06-production-readiness/03-tracing.md) and
[Part 05 ch.02](../05-security/02-pod-security.md)

**You'll know after this:**

- list each place in one HTTP handler where a request can wait, and the limit
  on each
- say which status a caller gets when a limit is hit, and what the 201 says
  when the publish failed
- explain why the request body is read before a limiter slot is taken
- write the shutdown order for a service that holds requests, streams and a
  broker connection
- name what the design's limits do not cover, and the lab knobs that must never
  reach production

<!-- tags: go, http, timeouts, overload, graceful-shutdown, tracing, testing -->

## Why this exists

The guide's Bookstore has an orders service. Its source is
[examples/bookstore/app/orders/main.go][r3].
It is a fair first version, and it is worth reading before you change anything.
It already gets two things right.

- It sets `ReadHeaderTimeout` (line 97), so a client that trickles its request
  headers is cut off.
- It shuts down gracefully (lines 119 to 121). On SIGTERM it stops accepting
  connections and gives requests in progress up to 15 seconds to finish.
  Graceful shutdown exists in this file. It is not missing.

It also has gaps that matter in production.

- It has no time limit on reading the request body. The size is capped at 4 KiB
  (line 140), but `ReadHeaderTimeout` covers the headers only, so a slow body
  holds a goroutine for as long as the client keeps sending.
- It has no limit on requests in flight. Every caller gets a handler, and each
  handler that reaches the database waits in line behind the others.
- Its database calls take only the request context. They have no deadline of
  their own, so a stuck query lasts as long as the caller stays connected.
- It opens a new AMQP connection for every request (line 189). Each order pays
  for a TCP connect and an AMQP handshake before it publishes anything.
- A failed publish is logged, and the caller still gets 201 (line 158). The
  caller is told the order was placed, while the event that should follow it was
  never sent.
- Its failure path calls `os.Exit`, which skips the deferred pool close. The
  pool is never closed cleanly on that path.

The file stays unchanged. The lab switches most of these faults back on in the
repaired service, one `BROKEN` value at a time, and runs the original file once,
at shutdown. The repaired module is
[examples/services/orders](../examples/services/orders/). The rest of this
chapter explains its limits, its shutdown order, its telemetry and its tests.

This chapter stays inside one HTTP service. Some topics belong to other
chapters, and this one links to them rather than repeating them.

- Probes and the `preStop` hook are in [Part 01 ch.02][r4].
- Rolling out a new version without dropping traffic is in [Part 06 ch.05][r5].
- The OpenTelemetry Collector, Tempo and profiles are in [Part 06 ch.03][r6].
- Integration tests against a real PostgreSQL and RabbitMQ use Testcontainers.
  That setup is in [Part 15 ch.02][r7].
- The transactional outbox is the way to keep an event when the broker is down.
  It is in [Part 13 ch.06][r8].

## Mental model

Every place a request can wait has a limit, and each limit has a named answer
for when it is hit. A named answer is a status code, a log line and a metric
that you write down before an incident. You do not work it out during one.

A request waits in more places than the handler. It waits to have its headers
read, its body read, a slot in the limiter, a connection from the pool, the
answer to its query, the broker's confirm, and each write to a stream. Each of
those waits needs a bound, and each bound needs an answer.

Breaking this rule produces two kinds of failure.

- A limit with no answer is a timer that fails without a trace. The caller sees
  a hang or a reset connection, and nobody can say why.
- An answer with no limit is never sent. Without a deadline there is no moment
  at which the server decides to refuse, so the caller waits as long as the
  client does.

Go gives you the tools. A `context.Context` carries a deadline, and every call
that takes one stops when the deadline passes. Two details matter here.

- The pgx driver closes a connection when its context is cancelled, by default.
  A query that times out therefore costs the pool one connection, not just time.
- The AMQP publish checks its context only before it sends. A cancelled context
  does not stop a publish that is already on the wire. The order is stored by
  then, so the repaired service runs the publish detached from the caller's
  cancellation, under a time limit of its own. The caller still waits for it.

## Threats and controls

Each row is one way this service can be made to wait, fail or leak. Only threats
specific to this service are listed. Pod-level controls, such as the baseline in
[Part 05 ch.02](../05-security/02-pod-security.md), sit outside this table.

| Threat | Control in this service | Deeper |
|---|---|---|
| Slow body: a client sends one byte a second | Read deadline of 1 s on the body, and a 4 KiB `MaxBytesReader` | [RFC 9110, 408][r9] |
| Slow dependency: a query or pool wait never ends | Per-call deadline (800 ms query), bounded pool wait (200 ms) | [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) |
| Overload: more requests than the database can serve | 8 in flight, 16 queued for up to 100 ms, then 503 with `Retry-After` | [RFC 9110, 503][r11] |
| Cache stampede: 200 callers want one missing book | `singleflight` runs one load per key, with jitter so entries do not expire together | [singleflight][r12] |
| Secrets or input in logs or error text | Errors carry an `errClass`, and clients get generic messages | [Part 06 ch.02][r13] |
| Forged `traceparent` from a public caller | A new root trace, with the caller's trace attached as a link | [W3C Trace Context][r14] |
| Lost work at shutdown | Drain, join the handlers and shared loads, then close the publisher, pool and span exporter | [shutdown order](#shutdown-order) |

Two Go facts shape the controls above.

`http.Server` has `ReadTimeout` and `WriteTimeout`, but they apply to the whole
server. The Go documentation says they do not let handlers decide on a
per-request basis. A stream needs a longer write budget than an order does, so
the service sets deadlines per request with `http.ResponseController`. Its
`SetReadDeadline` covers the whole request, body included. Once that deadline
has passed, it cannot be extended. A slow upload therefore cannot buy more time
by trickling bytes.

The forged `traceparent` row needs a note. The W3C Trace Context specification
says a front gate into a secure network may restart the trace. Continuing any
sampled public request risks overhead attacks, and a forged trace ID can collide
with a real one. So the service starts a new root trace for a public caller and
links the caller's trace to it. The `otelhttp` package offers the same choice
through its public endpoint function.

## A budget for one request

Most limits are values in `defaultConfig`, in
[config.go](../examples/services/orders/config.go). The header timeout (5 s),
the idle timeout (60 s), the header size (16 KiB), the body size (4 KiB) and
the 2 s join are constants in `shutdown.go` and `server.go`, and the grace
period is in the manifest. The table lists the time limits in the order a
request meets them, then the shutdown values.

| Setting | Value | Inside the 3 s | What it bounds |
|---|---|---|---|
| `ReadHeaderTimeout` | 5 s | before it | reading the headers |
| `BodyTimeout` | 1 s | yes | reading the request body |
| `QueueWait` | 100 ms | yes | waiting for a limiter slot |
| `AcquireTimeout` | 200 ms | yes | waiting for a pool connection |
| `QueryTimeout` | 800 ms | yes | one database call |
| `RequestTimeout` | 3 s | ceiling | the whole request |
| `PublishTimeout` | 1 s | no, detached | the broker publish |
| `SettleTimeout` | 500 ms | no, detached | recording how the publish ended |
| `WriteTimeout` | 2 s | per write | one write to a stream |
| `DrainDelay` | 5 s | shutdown | serving after readiness turns false |
| `ShutdownTimeout` | 10 s | shutdown | `Shutdown`, before stragglers are cancelled |
| grace | 30 s | shutdown | the pod's termination grace period |

The sums are what make the table useful.

- The waited steps add to 2.1 s: 1 s for the body, 0.1 s in the queue, 0.2 s
  for a pool connection and 0.8 s for the query. That is under the 3 s request
  timeout, so a request that waits at every step still ends before its ceiling.
- The longest a handler can run is 4.5 s: the 3 s request, then the detached
  1 s publish and 0.5 s status write. The caller waits for all of it. That is
  under the 10 s `ShutdownTimeout`, so a handler still running when shutdown
  starts has room to finish.
- The shutdown steps add to at most 18 s: 5 s of drain, up to 10 s of
  `Shutdown`, up to 2 s to join handlers and shared loads, and, only if a
  request was cancelled, up to 1 s to send its answer. That leaves room in the
  30 s grace period for the closes that follow.

`orders_test.go` holds `TestBudget`, which checks these sums against
`defaultConfig`. A change that pushes one of them past its ceiling fails the
tests, not the production rollout.

Order matters inside `createOrder` in `server.go`. The body is read before a
limiter slot is taken. If the slot came first, a client that sends slowly would
hold one of the 8 slots for up to a second while sending nothing useful. With
the body first, a slow client holds a connection and a goroutine, but no slot.
The slots are kept for requests that have a whole body and are ready to work.

## The shape of the service

The module is [examples/services/orders](../examples/services/orders/). The
handlers are in `server.go`, and the limits are in `config.go`. Read those two
files first.

The request path below shows every limit and the status it produces. Each
status is the answer named for that limit. The 201 at the end is the only
success path.

```mermaid
flowchart TD
    A[Request arrives] --> B{Body read in 1 s?}
    B -- no --> B1[408 Request Timeout]
    B -- yes --> C{Body within 4 KiB?}
    C -- no --> C1[413 Content Too Large]
    C -- yes --> D{Valid JSON?}
    D -- no --> D1[400 Bad Request]
    D -- yes --> E{Slot within 100 ms?}
    E -- no --> E1[503 with Retry-After]
    E -- yes --> F{Pool connection in 200 ms?}
    F -- no --> F1[503 with Retry-After]
    F -- yes --> G{Insert done in 800 ms?}
    G -- no --> G1[503 with Retry-After]
    G -- yes --> H[Publish, at most 1 s]
    H --> J[Record the status, at most 500 ms]
    J --> I[201 Created]
```

The publish and the status write are outside the request's deadline and its
cancellation, so a caller who hangs up does not stop them. They are not outside
the caller's wait: the 201 is sent after them, and its `event` field says how
the publish ended. An event that must not be lost needs the outbox in
[Part 13 ch.06][r16].

### Shutdown order

A pod that gets SIGTERM has to leave the rotation and finish its work, in that
order, inside its grace period. The sequence below is the one the service runs.

```mermaid
sequenceDiagram
    participant K as kubelet
    participant S as service
    participant C as callers
    K->>S: SIGTERM
    S->>S: readiness false
    Note over S,C: 5 s of drain, Connection close on each reply
    S->>C: end open streams
    S->>S: Shutdown, up to 10 s
    S->>S: cancel stragglers at the 10 s mark
    S->>S: join handlers and shared loads, up to 2 s
    S->>C: answers of cancelled requests, up to 1 s
    S->>S: close publisher, then pool, then flush spans
```

Each step has a reason.

1. Readiness turns false first. Kubernetes marks the pod's endpoints at the same
   time the kubelet starts shutdown, so new traffic stops flowing in, though not
   instantly. The [pod termination][r17]
   page describes the timing.
2. For 5 s the service keeps answering. Every reply carries `Connection: close`,
   so clients that hold keep-alive connections move away from this pod. The 5 s
   covers the time the endpoint removal takes to reach them.
3. Open streams are told to end, so each one can finish within the budget
   instead of being cut off mid-answer.
4. `Shutdown` runs with a 10 s budget. It closes the listeners and the idle
   connections, then waits for the active ones. If the budget runs out, it
   returns the context's error.
5. Whatever is still running at 10 s is cancelled. Its connection stays open,
   so the caller can still be told: a cancelled insert answers 503.
6. The service joins the handlers and the shared loads, such as the
   `singleflight` workers, for up to 2 s. Joining means waiting until each has
   returned, so no goroutine is left writing after the process moves on. Only
   then are the remaining connections closed, after up to 1 s for the answers
   of cancelled requests.
7. The publisher closes first, then the pool, then the span exporter flushes.
   Each close comes after the work that uses it.

The unchanged file calls `os.Exit` on its failure path. `os.Exit` runs no
deferred function, so the pool close is skipped. Shutdown code must not end the
process that way. Return the error to `main` and let the deferred closes run.

The lab checks the drain and the streams with a request stuck on a locked
table, and with a 30 second stream stopped after 2 s. Both faults are
deliberate. The stuck request ends at its own query deadline. The cancel at
10 s and the join of handlers are covered by a unit test only. No test covers
the join of shared loads.

### Limits of the design

The design has limits of its own, and the table above does not show them.

- The slot limiter covers `POST /orders` only. `GET /books` has the pool limits
  and its query deadline, but no slot limit of its own. A flood of reads is
  limited only by the pool.
- Streams have their own cap of 100 concurrent streams, separate from the 8
  slots. Each write to a stream has the 2 s `WriteTimeout`.
- The limits live in one process. Eight slots per replica means the fleet
  allows the replica count times eight. Scaling out raises the total.
- `BROKEN` and `DB_WORK` are lab knobs. They exist so the lab can produce its
  deliberate faults. Never set either one in production.

### Telemetry

The service records its own telemetry. The Collector, Tempo and profiles sit
outside it.

- A duration histogram has one series for each route and status. It never has a
  series for a path or an ID, because each new path or ID would create a new
  series.
- A log line about a failure names an `errClass`, never the error's text, which
  can quote a DSN, a URL with a password or row values. The one exception is a
  configuration error, whose message the service writes itself.
- Client errors are generic. A caller never sees what the internal error said.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/20-01.sh](../examples/security-lab/labs/20-01.sh) runs, so do not paste
them as they stand.

This section runs the lab. It breaks the repaired orders service one limit at
a time, and runs the same load against it before and after. The unchanged
Bookstore service appears once, at shutdown. The output blocks are copied from
a recorded run of the lab script. Your figures will differ from run to run.
Compare the lines and the direction of each figure, not the exact values.

### Lab header

**Tier A (kind).** Steps 1 to 10 use Go and two containers on the host.
Steps 11 to 15 use a one-node kind cluster that the script makes. The
cluster is named `p20-01-orders`. It is restricted by default, and its etcd
runs with `unsafe-no-fsync`. That makes it disposable. Use it for this lab
only. Step 15 includes the cleanup.

Run the lab only on a machine whose clusters you own. It is Linux only. It
needs docker, curl, jq, openssl, sha256sum, awk and gcc, and ports 8080,
8081, 55432, 55672 and 3200 free. From the root of the guide repository, run:

```bash
bash full-guide/examples/security-lab/labs/20-01.sh
```

The script downloads Go, kind and kubectl and checks each against a pinned
SHA-256. It removes what it created when it exits; pulled images and the
Docker build cache stay. The recorded run used these versions:

- Go 1.27.5. The release list is at <https://go.dev/doc/devel/release>.
- kind v0.33.0 and kubectl v1.37.2.
- Docker 29.4.2.
- A Kubernetes v1.37.0 node with containerd 2.3.4.
- PostgreSQL 16 and RabbitMQ 3.13.
- Tempo 2.9.0 and the OpenTelemetry Collector 0.167.0.

The run was recorded on a GitHub-hosted runner with 4 vCPU and about 16 GiB
of memory, on Ubuntu 26.04.1. It is [this Actions run][run], and its full
transcript is
[`20-01.txt`](../examples/security-lab/evidence/20-01.txt). The transcript's
header says "a kind cluster of 0 nodes": the workflow made no cluster of its
own, and the script's cluster is the one step 11 prints.

Your shell commands will not match the blocks one for one. The script defines
helpers such as `psql_` and `mq_wait` and variables such as `$U` (the service's
URL), so read [the script](../examples/security-lab/labs/20-01.sh) beside
this section. Write down your guess for each **Predict** line before you read
the result.

**Memory.** These are measured figures, not estimates. No single peak was
taken for the whole run. Each figure is a value observed at the point named.

- Steps 2 to 10, the two containers: PostgreSQL 29 MiB, RabbitMQ 129 MiB.
- The orders service: up to 76 MiB in the broken paused-database run of
  step 6.
- The kind node: 1.07 GiB.
- The Pods: 347 MiB working set at the end of the run.
- Memory pressure: `some` and `full` averages of 0.00.
- Not measured: the Go build and the race-detector tests.

**What did not work the first time.** Three problems showed up before the lab
reached its present form.

The first was the vulnerability gate. `govulncheck` reported GO-2026-7051 in
`golang.org/x/net` v0.63.0. The fix is in v0.64.0, and the lab now pins
v0.64.0. The advisory is at <https://pkg.go.dev/vuln/GO-2026-7051>. It is
about excessive CPU use in IDNA processing, reached through `net/http`
client calls.

The second was the footprint command on the node. The `crictl` command in
step 15 failed on a stat that had no value.

The third was a gap in the evidence. Early rollout recordings showed 503
responses with no reason kept. The lab now logs each limiter refusal at
debug level, so a 503 can be traced to the limit that refused it.

**Steps 1 and 2: setup.** Step 1 checks the tools against their pins. Step 2
builds the service and starts PostgreSQL and RabbitMQ on 127.0.0.1. The
transcript for step 1 starts with the three checksum results. Each one says
the download matches its pin.

<!-- gate: output -->
```
go1.27.5.linux-amd64.tar.gz: sha256 174b28eaedab04ef... matches the pin
kind-linux-amd64: sha256 aee6151561422756... matches the pin
kubectl: sha256 c04487523e7aa7d1... matches the pin
```

Then the versions, as the script reports them:

```bash
go version; kind version; kubectl version --client | head -1; docker version --format 'docker {{.Server.Version}}'; nproc
```

<!-- gate: output -->
```
go version go1.27.5 linux/amd64
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
docker 29.4.2
4
```

The last line is the CPU count the lab sees on the runner. Step 2 lists the
binaries the script built. Each one is a file in `bin`:

```bash
ls bin | tr '\n' ' '; echo
```

<!-- gate: output -->
```
kind kubectl load orders orders-original 
```

The broken and repaired behavior of `orders` is set by environment
variables. Each step below names the variable it sets, and an empty value
means the repaired behavior.

### 1. The tests that hold the limits

The first gate is the test suite. Most limits have a test that fails when the
limit stops working. The timeouts on the request, the publish, the status
write and the shared book load have none, and neither do the stream's write
deadline and stop signal. Nor do reading the body before taking a slot, or the
new root trace. No test covers the stream cap, the header timeout, the idle
timeout, the header size limit or the join of shared book loads. Read the test
names as a list of what is checked:

- `TestLimiter` checks the admission limiter. It runs under
  `testing/synctest`, so the test can wait for goroutines to block without
  real sleeps.
- `TestDecodeOrder` is a table test of the decoder: each row is one input and
  whether it is accepted. `TestConfig` and `TestBudget` check the
  configuration and the time budget.
- `TestSlowBodyIsCutOff` checks the read limit that section 2 depends on, and
  `TestOversizedBodyIsRefused` the 4 KiB cap.
  `TestOverloadIsRefused` checks the refusal that section 6 depends on.
- `TestPublishToASilentBrokerEnds` runs a stub broker that completes the
  handshake and then stops answering.
- `TestBookCacheCoalesces`, `TestJitter` and
  `TestBookCacheFirstCallerGivesUp` check the book cache.
- `TestReadDeadlineDoesNotCancelTheRequest` checks that a handler which has
  read its body is not cancelled when the read deadline's time passes. Section
  2 explains why that matters.
- `TestStatusIsRecordedAfterTheCallerLeaves` checks that the publish and the
  status write survive the caller's cancellation.
- `TestShutdownFinishesRequestsInFlight` and
  `TestShutdownCancelsStragglers` check the shutdown path.
- The store tests, `TestStoreRoundTrip`, `TestStoreQueryDeadline` and
  `TestStorePoolWaitIsBounded`, need a real PostgreSQL. Set
  `TEST_DATABASE_URL` to a PostgreSQL 16 database before you run them.
  [Chapter 15.02][c1502] shows Testcontainers, if you want the test to start
  its own database.

**testing/synctest.** It became generally available in Go 1.25. It was an
experiment in Go 1.24. A test that runs inside a `synctest` bubble has a
fake clock, and the test fails when the bubble deadlocks. The
[Go 1.25 release notes](https://go.dev/doc/go1.25) describe it. The operator
chapter, [11.02][c1102], uses `synctest` as well.

The gate runs the formatter, vet and staticcheck first. Then it runs the
tests under the race detector, and then a fuzz run. The gate's test command
is `go test -race -count=1 -v .` in the orders package. The fuzz run is
`go test -run '^$' -fuzz FuzzDecodeOrder -fuzztime 20s .`. Staticcheck is
pinned at v0.8.2. The `-race` flag turns on the race detector, which
reports a data race when two goroutines touch the same memory without
synchronization.

Here `$STATICCHECK` is `honnef.co/go/tools/cmd/staticcheck@v0.8.2`.

```bash
gofmt -l . ; go vet ./... && echo "gofmt and vet: clean"
go run "$STATICCHECK" ./... && echo "staticcheck: clean"
go test -race -count=1 -v . 2>&1 | grep -E '^(=== RUN   Fuzz|--- |PASS|FAIL|ok)' | sed 's/ ([0-9.]*s)//'
go test -run '^$' -fuzz FuzzDecodeOrder -fuzztime 20s . 2>&1 | tail -3
```

<!-- gate: output -->
```
gofmt and vet: clean
# ...
staticcheck: clean
--- PASS: TestLimiter
--- PASS: TestBookCacheCoalesces
--- PASS: TestJitter
--- PASS: TestBookCacheFirstCallerGivesUp
--- PASS: TestStoreRoundTrip
--- PASS: TestStoreQueryDeadline
--- PASS: TestStorePoolWaitIsBounded
--- SKIP: TestLeakOnPurpose
--- PASS: TestDecodeOrder
--- PASS: TestConfig
--- PASS: TestBudget
--- PASS: TestPublishToASilentBrokerEnds
--- PASS: TestSlowBodyIsCutOff
--- PASS: TestReadDeadlineDoesNotCancelTheRequest
--- PASS: TestOverloadIsRefused
--- PASS: TestStatusIsRecordedAfterTheCallerLeaves
--- PASS: TestShutdownFinishesRequestsInFlight
--- PASS: TestOversizedBodyIsRefused
--- PASS: TestShutdownCancelsStragglers
=== RUN   FuzzDecodeOrder
=== RUN   FuzzDecodeOrder/seed#0
=== RUN   FuzzDecodeOrder/seed#1
=== RUN   FuzzDecodeOrder/seed#2
--- PASS: FuzzDecodeOrder
PASS
ok      github.com/bookstore/services/orders    4.796s
fuzz: elapsed: 21s, execs: 101243 (0/sec), new interesting: 189 (total: 192)
PASS
ok      github.com/bookstore/services/orders    21.067s
```

The `TestLeakOnPurpose` line says SKIP. That test is off in the normal run.
It runs only when `LEAK_ON_PURPOSE=1` is set, and step 3b sets it.

**The fuzz run.** `FuzzDecodeOrder` runs for the time given with `-fuzztime`,
here 20 seconds. The seed inputs run first, which the `seed#` lines show.
Then the fuzzer mutates inputs and keeps the ones that reach new code. In
the recorded run it made 101,243 executions, and it found 189 new
interesting inputs, for a corpus of 192. The count of executions changes
from run to run. Six recordings gave between 87,000 and 146,000 in 20
seconds, so do not read a different number as a failure.

**The vulnerability scan.** The last check in the gate is the module scan.
Its output is short, so the lab shows the last four lines:

```bash
go run "$GOVULNCHECK" ./... 2>&1 | tail -4
```

<!-- gate: output -->
```
# ...
# ...
# ...
No vulnerabilities found.
```

The three skipped lines are module downloads. The scan is clean on the
pinned `golang.org/x/net` v0.64.0. The lab header tells the story of the
finding that moved that pin.

#### Step 3b: a goroutine that can never be woken

The leak check is the piece of section 1 that most readers have not used. Go
1.27 makes the goroutine leak profile generally available. It was an
experiment in Go 1.26. The profile is served from `runtime/pprof` and from
`/debug/pprof/goroutineleak`. The
[Go 1.27 release notes](https://go.dev/doc/go1.27) describe it.

The profile reports goroutines that are blocked on a primitive that no
running goroutine can reach any more. A channel that nothing else holds, and
that no goroutine will ever send on, is the classic case. The leak check is
wired into the tests of the orders package, so the package's tests run under
it.

Step 3b makes a goroutine that sends on a channel nobody will ever receive
from, and then asks the check to report it. The test is in the orders package at
`full-guide/examples/services/orders/leak_test.go`. It is skipped unless
`LEAK_ON_PURPOSE=1` is set. The command is:

```bash
LEAK_ON_PURPOSE=1 go test -count=1 -run TestLeakOnPurpose . 2>&1 | grep -E 'leak|orders\.Test|^FAIL' | sed 's/@ 0x.*//'
```

<!-- gate: output -->
```
leaked goroutines:
goroutineleak profile: total 1
#   0xc9301d    github.com/bookstore/services/orders.TestLeakOnPurpose.func1+0x1d   <repo>/full-guide/examples/services/orders/leak_test.go:36
FAIL    github.com/bookstore/services/orders    0.009s
FAIL
```

The test fails on purpose, and the failure is the evidence. A green run here
would mean the check is blind to this case. The profile names the goroutine
and the line where it blocks, which is line 36 of the test file.

The check has blind spots, and you should know them before you trust a green
run. It does not report a goroutine that waits on the network or on a timer.
It also misses leaks on primitives that are reachable from a global variable,
or from the locals of a goroutine that can still run. A clean profile is one
signal among the others in this section. It does not prove that a service has no
leaks.

### 2. A sender of one byte a second

**Predict.** With 500 such senders and no read limit, how many goroutines does
the server hold after three seconds?

The orders endpoint reads a request body. Without a read limit, the handler
waits for the body for as long as the caller keeps the connection open. A
caller who sends one byte a second holds a goroutine and a connection for
that whole time.

The broken run starts with no read limit. The lab opens 500 slow callers and
counts what the server holds after three seconds:

```bash
BROKEN=no-read-limit orders &
```

<!-- gate: output -->
```
run 1: after 3s goroutines=510 open_connections=501; slow=500 still_open=500 got_408=0 closed_without_408=0 after=5s
run 2: after 3s goroutines=510 open_connections=501; slow=500 still_open=500 got_408=0 closed_without_408=0 after=5s
run 3: after 3s goroutines=510 open_connections=501; slow=500 still_open=500 got_408=0 closed_without_408=0 after=5s
```

In all three runs the server still holds all 500 slow connections after five
seconds. None of them got a 408. None was closed without one. The server has
510 goroutines and 501 open connections.

The repaired run sets a read deadline on each body, one second long:

```bash
BROKEN= orders &
```

<!-- gate: output -->
```
run 1: after 3s goroutines=10 open_connections=1; slow=500 still_open=0 got_408=500 closed_without_408=0 after=5s
run 2: after 3s goroutines=10 open_connections=1; slow=500 still_open=0 got_408=500 closed_without_408=0 after=5s
run 3: after 3s goroutines=10 open_connections=1; slow=500 still_open=0 got_408=500 closed_without_408=0 after=5s
```

Now the same 500 callers each get a 408 Request Timeout. The server closes
each slow connection after its own deadline, and it holds one open connection
and 10 goroutines in every run. The 408 status means the server did not
receive a complete request in time, as
[RFC 9110, section 15.5.9][rfc408]
describes it.

When you read your own run, check two fields. `closed_without_408` should be
0. If it is not, a connection was dropped without telling the caller why.
`still_open` should fall to 0 once the deadline has passed.

**How the deadline is set.** The handler uses `http.ResponseController`,
which Go 1.20 added. The controller's `SetReadDeadline` sets the deadline for
the request the handler is serving. The deadline covers the whole request,
the body included. Once it has passed, it cannot be extended. The
[ResponseController reference][rcread]
states that rule. The body is also capped with `http.MaxBytesReader`, so a
body over the limit stops the read at the cap.

**Why not `Server.ReadTimeout`?** The standard server has a field of that
name. It applies to every request the server handles, and a handler cannot
change it for one route. The
[Server documentation](https://pkg.go.dev/net/http#Server) says the timeouts
do not let handlers make decisions on a per-request basis. The orders
endpoint needs a short limit on a body and a longer limit on a stream. One
server-wide value cannot give it both, but a deadline on the controller can.

**Two traps with the controller.** The first is the response writer. A
handler that wraps the writer, for example to record the status code, must
keep the wrapper able to reach the connection. The wrapper needs an `Unwrap`
method. Without it, `ResponseController` cannot reach the connection, and
`SetReadDeadline` returns `ErrNotSupported`.

The second is what happens when it fires. A deadline that expires while the
body is still being read fails the read, and `net/http` then cancels the
request's context. Once the body has been read to its end, the deadline no
longer applies: a handler that runs past it is not cancelled.
`TestReadDeadlineDoesNotCancelTheRequest` checks this second case. The
deadline bounds the read, and the handler has to bound the rest.

#### Step 4b: what a refused request is told

A refusal should say as little as it can. This step is a deliberate failure.
The first request sends a `book_id` that is a SQL fragment. The second sends
100,000 bytes. Both are refused, and neither response repeats the input or
the error.

```bash
curl -s -w ' %{http_code}\n' -d '{"book_id":"; DROP TABLE orders","qty":1}' $U/orders
```

The second request streams 100,000 spaces as its body. The lab pipes them
into the same `curl` call with `--data-binary @-`. The bytes come from
`head -c 100000 /dev/zero` through `tr '\0' ' '`.

<!-- gate: output -->
```
{"error":"invalid order"}
 400
{"error":"body too large"}
 413
```

The 400 is the decoder refusing the order. The 413 is the body cap refusing
the size. Each response body is a fixed phrase. Neither one echoes the
`book_id`, the request bytes or the decoder's error text. That matters
because a refusal that repeats its input tells an attacker which checks
exist.

### 3. A streamed answer and one WriteTimeout

**Predict.** A server-wide `WriteTimeout` of 3 s, and a stream that takes 5 s.
What does the client see?

Some endpoints answer over time. The orders stream sends 10 lines over 5
seconds. A stream is a long response, so a write limit that applies to the
whole server is the wrong tool for it. The broken run sets the server's
`WriteTimeout` to 3 seconds, with the same curl command used for the
repaired run below:

```bash
BROKEN=global-write-timeout orders &
curl -sN "$U/orders/stream?n=10" >stream.out; echo "curl exit=$? lines=$(wc -l <stream.out) last: $(tail -1 stream.out)"
```

<!-- gate: output -->
```
curl exit=18 lines=6 last: line 6 of 10
```

The server cut the stream at 3 seconds. The client received 6 of the 10
lines. curl exited with status 18, which means the transfer ended before it
was complete. The stream itself was healthy. The server's own limit ended it.

The repaired run moves the write deadline before each write, using the same
controller as section 2. Each line gets its own deadline. A stream can then run
as long as it keeps writing in time:

```bash
BROKEN= orders &
curl -sN "$U/orders/stream?n=10" >stream.out; echo "curl exit=$? lines=$(wc -l <stream.out) last: $(tail -1 stream.out)"
```

<!-- gate: output -->
```
curl exit=0 lines=10 last: line 10 of 10
```

All 10 lines arrive, and curl exits with 0. A deadline per write fits a
stream better than one limit on the whole response. The lab does not test a
client that stops reading. Do not read the result above as a claim about a
stalled reader. [Chapter 12.26][c1226] streams responses and tests a slow
reader.

### 4. A paused database

**Predict.** With no deadline anywhere and the database paused for 10 s, how
many of the orders fail?

Sections 2 and 3 deal with a slow client. This one covers the case where the
server is waiting on something else. The
database is paused for 10 seconds while orders arrive at 200 a second for
8 seconds. Each caller waits up to 30 seconds for an answer.

The lab makes two runs. The first removes every deadline, the pool wait and
the limiter, with `BROKEN=no-deadline,no-admission`:

<!-- gate: output -->
```
run 1: peak goroutines=3224 peak resident=75MiB; sent=1599 201=1599 goodput=200/s p50_ok=6.473s p99_ok=10.258s p99_all=10.258s
run 2: peak goroutines=3224 peak resident=74MiB; sent=1599 201=1599 goodput=200/s p50_ok=6.483s p99_ok=10.263s p99_all=10.263s
run 3: peak goroutines=3224 peak resident=76MiB; sent=1599 201=1599 goodput=200/s p50_ok=6.645s p99_ok=10.413s p99_all=10.413s
```

Every order returns 201 in the end. That is the trap. The requests wait for
the database to come back, and all 1,599 of them succeed after the pause.
While the database is down, the server holds 3224 goroutines and 74 to 76 MiB
resident. The 99th percentile for a successful order is 10.3 to 10.4 seconds.
Every caller has waited through the outage, and the server has held every
waiting request in memory for the whole of it.

The second run keeps the deadlines and the bounded pool wait, and removes the
limiter. It is `BROKEN=no-admission`:

<!-- gate: output -->
```
run 1: peak goroutines=111 peak resident=26MiB; sent=1599 503=1599 goodput=0/s p50_ok=- p99_ok=- p99_all=202ms
run 2: peak goroutines=111 peak resident=26MiB; sent=1599 503=1599 goodput=0/s p50_ok=- p99_ok=- p99_all=202ms
run 3: peak goroutines=111 peak resident=25MiB; sent=1599 503=1599 goodput=0/s p50_ok=- p99_ok=- p99_all=202ms
```

Every order now gets a 503 Service Unavailable. The server holds 111
goroutines and 26 MiB. The 99th percentile for every call is 202 ms.

Say plainly what changed. The deadline does not make orders succeed. The
database is still paused, and every order in this run was refused. The three
time limits together make failure quick and bounded. The 202 ms is the 200 ms
pool wait: most requests never got a connection, so the query deadline applied
to only a few. The lab does not separate the three. A caller with its own
timeout would also bound the pile on the server, but the server cannot rely on
every caller having one.

**The pool wait.** The deadline is one half of the fix. The other half is a
bounded wait for a connection from the pool. The pool is `pgxpool`. Its
`MaxConns` default is the greater of 4 and `runtime.NumCPU()`, as the
[pgxpool source](https://github.com/jackc/pgx/blob/v5.13.0/pgxpool/pool.go)
shows. The orders store sets the value explicitly to 8, so the limit does not
change with the host. A request that cannot get a connection in time gives up
instead of queuing without limit.

**Cancelled connections.** pgx takes all its blocking operations through a
context. By default, cancelling that context sets a deadline on the
connection, and the deadline closes it. The
[pgx documentation](https://github.com/jackc/pgx/blob/v5.13.0/pgconn/doc.go)
describes this. A request whose context ends in the middle of an insert
therefore loses its connection.

**What the caller sees.** The handler's `fail` method classes each error with
`errClass` and picks the status from the class, never from the driver's error
text. A caller therefore does not see the database's error
messages, and the response does not leak the query or the driver's wording.

**A 503 does not prove the order was not written.** A request can time out
after the insert has been sent and before the reply arrives. The row may
exist even though the caller got a 503. From the caller's side, the two cases
look the same. A retry without care can write the order twice. Making a retry
safe is the job of idempotency. [Chapter 20.02][ch2002]
covers it.

**Reading the numbers.** Compare the two runs. The server with no limits
keeps 3224 goroutines alive, and it answers every caller after the outage.
The server with the deadlines and the pool wait keeps 111, and it answers
every caller within about 200 ms with a
refusal. Both are honest about the outage. Only
the second one stays bounded while the outage lasts. If your own run shows
more than a few hundred goroutines during the pause, look for a request path
with no deadline.

### 5. One broker connection, confirmed

**Predict.** 249 orders: how many broker connections does each version open?

The first publisher dialed the broker for every order. Each publish opened a
connection, sent one message and closed it. The publish works, so the cost is
easy to miss until the service is under load. Every order pays for a TCP
connection, the AMQP handshake and a new channel before its message leaves.

The lab sent 50 orders a second for five seconds, three runs each, against
both versions:

<!-- gate: output -->
```
# dial-per-publish
run 1: broker connections opened=249; sent=249 201=249 goodput=50/s p50_ok=6ms p99_ok=9ms p99_all=9ms
run 2: broker connections opened=249; sent=249 201=249 goodput=50/s p50_ok=6ms p99_ok=8ms p99_all=8ms
run 3: broker connections opened=249; sent=249 201=249 goodput=50/s p50_ok=6ms p99_ok=10ms p99_all=10ms
```

The repaired version opens one connection and keeps one confirmed channel:

<!-- gate: output -->
```
# repaired: one connection, publisher confirms
run 1: broker connections opened=1; sent=249 201=249 goodput=50/s p50_ok=3ms p99_ok=5ms p99_all=5ms
run 2: broker connections opened=1; sent=249 201=249 goodput=50/s p50_ok=3ms p99_ok=4ms p99_all=4ms
run 3: broker connections opened=1; sent=249 201=249 goodput=50/s p50_ok=3ms p99_ok=6ms p99_all=6ms
```

The connection count is the result to keep. 249 orders opened 249 connections
with a dial for each publish, and 1 with the channel. The latency figures are
small and they move between runs. Here dial-per-publish had a p99 of 8 to
10 ms and the confirmed channel 4 to 6 ms, but another recording of this lab
had the confirmed channel slower at p99. The two are not the same work: the
repaired version waits for the broker's confirm, and the faulty one does not
ask for it.

**How the publisher works.** The repaired publisher opens its channel lazily,
the first time it is needed, not at start-up. When the connection or the
channel has died, the next publish reconnects. The channel is put into confirm
mode once. In confirm mode each publish waits for the broker to answer, so a
publish that returns no error has been accepted by the broker. Without confirm
mode, a nil error from the client only says the bytes were written. The
[amqp091-go source][amqp-channel] says the same: a publish with no error does
not mean the server received it.

A lock guards the channel. The wait for that lock is a select on the publish's
own context, so it ends at the 1 s publish limit. The HTTP caller leaving does
not end it, because that context is detached.

Connecting needs a guard of its own. The deadline of amqp091-go's dial ends
with the handshake, and opening a channel, declaring the queue and entering
confirm mode take no context. The publisher therefore closes the connection
when the context ends, with `context.AfterFunc`, which unblocks those calls.

A context does not stop everything, though. amqp091-go checks the context
before it sends, but cancelling does not interrupt a publish that is already
in progress, because the I/O is not context-aware. A publish that has started
can still reach the broker after its caller has gone. Treat the confirm as the
answer, not the cancel.

A confirm says the broker took the message, not that a queue holds it. This
publish does not set `mandatory`, so a message with no queue is confirmed and
dropped.

For a persistent message on a durable queue, the broker sends the confirm
after it has written the message to disk. Under load that can take a few
hundred milliseconds. The [RabbitMQ confirms guide][rmq-confirms] describes
the order of those steps. That is why the confirm latency is the number to
watch, not the time the send took.

**When the broker is down.** The harder case is a broker that is not there.
The lab stops the broker container, sends an order, and starts the broker
again. This is a deliberate failure. The commands are:

```bash
LOG_LEVEL=warn orders &
curl -s -d '{"book_id":2,"qty":1}' $U/orders
docker stop p20-01-mq >/dev/null; curl -s -w 'after %{time_total}s\n' -d '{"book_id":2,"qty":1}' $U/orders
psql_ -c "select id, status from orders where book_id = 2 order by id"
docker start p20-01-mq >/dev/null; mq_wait; curl -s -d '{"book_id":2,"qty":1}' $U/orders
echo "broker connections opened since the service started: $(metric amqp_dials_total)"
grep -c "$PW" server.log
grep '"publish order event"' server.log | tail -1 | jq -c 'del(.time)'
```

<!-- gate: output -->
```
{"event":"published","order_id":6302}
{"event":"publish_failed","order_id":6303}
after 0.002518s
6302|published
6303|publish_failed
{"event":"published","order_id":6304}
broker connections opened since the service started: 3
0
{"level":"WARN","msg":"publish order event","order_id":6303,"error_class":"network","trace_id":"2c75572cb76663ce7b7181a4e3994db3"}
```

The first order (6302) is published. With the broker stopped, the second order
(6303) is still stored. The answer comes back in under 3 ms with the event
`publish_failed`, and the row says so too. The order after the restart (6304)
is published. `amqp_dials_total` is 3: it counts attempts to connect, a failed
one included. The password
does not appear in the log (the count is 0). The warning names the error
class, `network`, and not the error text.

That is the right behaviour for the caller and the wrong answer for the event.
The order exists, the caller was told it was accepted, and nothing will send
its event again. The honest answer for stored but not published is an outbox:
the order and its event are written in one transaction, and a separate sender
publishes the rows still marked pending. A crash between the insert and the
publish leaves the row `pending`, and this service does not come back for it.
The outbox is taught in [13.06][ch-1306].

The lab only stops the broker. A unit test covers a broker that goes silent
while the publisher connects. A confirm that times out and a `basic.nack` were
not run.

### 6. Twice the capacity

**Predict.** Callers give up after 1 s. With no limit on the pool wait, what
share of them get an answer at twice the capacity?

The second problem is capacity. The lab gives the service 8 database
connections, and each insert takes 50ms. So the pool can finish at most 160
inserts a second. The lab then offers 320 orders a second, and every caller
waits up to 1 second for an answer. `DB_WORK=50ms` adds the time to each
statement, and publishing is turned off for this step.

At 120 a second, the repaired service has a p99 of 58ms, so the baseline is
healthy:

<!-- gate: output -->
```
at 120 a second, repaired: sent=599 201=599 goodput=120/s p50_ok=51ms p99_ok=58ms p99_all=58ms
```

Three setups were run at 320 a second, three runs each. The ranges below are
the spread across those runs. A dash means the run did not report that count.

| Setup | Goodput | p99 of 201s | 201s | 503s | No answer | Goroutines | Memory |
|---|---|---|---|---|---|---|---|
| No limiter, pool wait bounded only by the 3s deadline | 29-30/s | 981-996ms | 289-296 | - | 2903-2910 | 668 | 41 MiB |
| No limiter, at most 200ms waiting for a pool connection | 160-161/s | 251-252ms | 1598-1607 | 1592-1601 | - | 156-157 | 28 MiB |
| Limiter: 8 in flight, 16 waiting up to 100ms | 159/s | 151-152ms | 1589 | 1610 | - | 60 | 25-26 MiB |

The raw runs, copied from the lab, are below. The first setup:

<!-- gate: output -->
```
# no limiter, the pool wait bounded only by the 3s request deadline
run 1: peak goroutines=668 peak resident=41MiB; sent=3199 201=294 no_answer=2905 goodput=29/s p50_ok=531ms p99_ok=996ms p99_all=1.004s
run 2: peak goroutines=668 peak resident=41MiB; sent=3199 201=296 no_answer=2903 goodput=30/s p50_ok=522ms p99_ok=991ms p99_all=1.004s
run 3: peak goroutines=668 peak resident=41MiB; sent=3199 201=289 no_answer=2910 goodput=29/s p50_ok=528ms p99_ok=981ms p99_all=1.004s
```

The second setup:

<!-- gate: output -->
```
# no limiter, at most 200ms waiting for a pool connection
run 1: peak goroutines=157 peak resident=28MiB; sent=3199 201=1598 503=1601 goodput=160/s p50_ok=243ms p99_ok=252ms p99_all=251ms
run 2: peak goroutines=156 peak resident=28MiB; sent=3199 201=1603 503=1596 goodput=160/s p50_ok=242ms p99_ok=251ms p99_all=251ms
run 3: peak goroutines=157 peak resident=28MiB; sent=3199 201=1607 503=1592 goodput=161/s p50_ok=245ms p99_ok=252ms p99_all=251ms
```

The third setup, with the limiter:

<!-- gate: output -->
```
# limiter: 8 in flight, 16 waiting 100ms, the rest refused at once
run 1: peak goroutines=60 peak resident=25MiB; sent=3199 201=1589 503=1610 goodput=159/s p50_ok=144ms p99_ok=151ms p99_all=151ms
run 2: peak goroutines=60 peak resident=25MiB; sent=3199 201=1589 503=1610 goodput=159/s p50_ok=142ms p99_ok=152ms p99_all=151ms
run 3: peak goroutines=60 peak resident=26MiB; sent=3199 201=1589 503=1610 goodput=159/s p50_ok=141ms p99_ok=152ms p99_all=151ms
```

Bounding the pool wait does most of the work. Once a request waits at most
200ms for a connection, goodput rises to about 160 a second, which is what the
pool can finish, and the excess is refused quickly. Without that bound, most
callers reached their own 1 second timeout and got no answer. The server drops
a request when its caller leaves, but by then the request has spent its second
in the queue, and one that reaches a connection late is cancelled in the middle
of its insert, which also costs the pool that connection.

The limiter adds a lower p99 (151ms against 251ms) and fewer goroutines (60
against 156). It does not add goodput. One earlier recording of this lab had
lower goodput and higher p99 in both of the last two rows, so expect your
figures to move.

The limiter lives in `admission.go`. It allows 8 requests in flight, lets 16
more wait up to 100ms, and refuses the rest at once. A refused request gets
`503 Service Unavailable` with a `Retry-After` header. RFC 9110 defines 503 as
a temporary condition and says the server MAY send `Retry-After`, in [section
15.6.4][rfc9110-503]. The refusal comes without waiting for a database
connection, so the client learns quickly and can try again later instead of
hanging.

### 7. Many callers for one missing book

**Predict.** 200 callers ask for one uncached book at once. How many queries
reach the database, without and with coalescing?

The third problem is many callers asking for the same thing at once. The lab
sends 200 requests for one book that is not in the cache.

Both runs turn off the pool limit with `BROKEN=no-pool-limit`, so that every
query actually runs. With the 200ms pool limit from section 6 in place,
callers could be refused, and the numbers would show the limit and not the
coalescing. The first run also turns off coalescing, so its setting is
`BROKEN=no-coalesce,no-pool-limit`.

Both runs also set `DB_WORK=100ms`, so each query takes at least 100 ms. With
8 connections, 200 queries run in 25 rounds, about 2.5 s.

Without coalescing, all 200 queries run and the p99 is about 2.6 seconds:

<!-- gate: output -->
```
# BROKEN=no-coalesce,no-pool-limit
run 1: queries=200; sent=200 200=200 p50_ok=1.337s p99_ok=2.551s p99_all=2.551s
run 2: queries=200; sent=200 200=200 p50_ok=1.354s p99_ok=2.574s p99_all=2.574s
run 3: queries=200; sent=200 200=200 p50_ok=1.349s p99_ok=2.552s p99_all=2.552s
```

With singleflight, one query runs, every caller gets its result, and the p99
is 125 to 132ms:

<!-- gate: output -->
```
# BROKEN=no-pool-limit
run 1: queries=1; sent=200 200=200 p50_ok=117ms p99_ok=125ms p99_all=125ms
run 2: queries=1; sent=200 200=200 p50_ok=117ms p99_ok=129ms p99_all=129ms
run 3: queries=1; sent=200 200=200 p50_ok=124ms p99_ok=132ms p99_all=132ms
```

The `get` function in `books.go` calls singleflight's `DoChan` for the key.
The query runs once, and each caller gets its own channel, which delivers that
one result. Three details decide whether this is safe.

The first is the context. The shared query must not run on the first caller's
context. If it did, the query would stop when that caller gave up, and every
other waiter would get that cancellation. So the query runs in
`context.WithoutCancel`, which keeps the values and drops the cancellation.
`WithoutCancel` has no deadline of its own, so the query gets its own time
limit. Each caller then selects between the shared result and its own
`ctx.Done()`. A caller can leave early without cancelling the query for the
others.

The second is that errors are shared. Every waiter receives the same value and
the same error from the one execution. The [singleflight
documentation][singleflight] states this. One failed query is one failure for
all of them.

The third is the time to live. It is shortened by a random amount of up to a
fifth. Entries written in the same burst do not all expire in the same second,
so the next burst does not reach the database all at once.

`books_test.go` checks the context trap, that an entry with a 60 s lifetime is
still cached at 47 s and gone at 61 s, and that the jitter stays in range and
varies. The lab measures none of these under load. No test covers the shared
error.

Singleflight merges only the calls that are in flight at the same time. A
caller that arrives after the query has finished starts a new one. The cache
and its time to live still matter. The shared call fixes the burst. It does
not replace the cache.

### 8. Shutdown

**Predict.** A request is stuck on a locked table when SIGTERM arrives. What
does its caller get from each version?

The last problem is shutdown. In this lab the `orders` table is locked, and a
request waits on it. The lock stands in for any request that runs longer than
the service's shutdown limit. It is a deliberate fault. The unchanged
Bookstore service gets SIGTERM first.

<!-- gate: output -->
```
the process exited 15.0s after SIGTERM, status 1
the caller got HTTP 000 after 16.003960s (curl exit 52)
log: graceful shutdown failed: context deadline exceeded
```

The caller got no answer. curl exited with 52, and the HTTP code is 000 after
16.0 seconds. The log says `graceful shutdown failed: context deadline
exceeded`. This section makes no claim about whether that request's row was
written.

The repaired service flips readiness to false, ends the stuck insert at its
time limit, and answers the caller:

<!-- gate: output -->
```
the process exited 5.0s after SIGTERM, status 0
the caller got HTTP 503 after 0.807058s (curl exit 0)
log: shutdown: readiness is now false 
log: insert order timeout
log: shutdown complete 
```

The caller got a 503 after 0.8 seconds. The process exited 5.0 seconds after
SIGTERM with status 0, and the log shows the shutdown from start to end.

The two runs are not identical. The lock is held 22 s for the original and 8 s
for the repaired service, and SIGTERM arrives 1 s and 0.3 s after the request.
The 503 comes from the 800 ms query deadline, which fires during the drain. It
would fire without a shutdown too, so this run shows that the request is
bounded, not that Shutdown waited for it.

Readiness alone is not enough. When a Pod is deleted, Kubernetes marks its
terminating endpoints as not ready, as the [pod termination
guide][pod-termination] describes. The Pod is still running, though, and the
load balancer and kube-proxy need time to see that change. The repaired
shutdown waits a short drain delay after readiness goes false. That delay
covers propagation. The time budget has to fit. Kubernetes gives a Pod 30
seconds by default, counted from the start of termination to SIGKILL. A
`preStop` sleep runs before SIGTERM and counts inside it. Keep the drain delay and the shutdown limit well under the grace
period the Pod actually has. A `preStop` sleep is the other way to get the
same delay. The lifecycle hooks are taught in [01.02][ch-0102], and the drain
and disruption behaviour in [06.05][ch-0605].

The code is in `shutdown.go`, in `serve()`. Two more things matter.

The signal does not cancel requests: `serve()` gives them a base context made
with `context.WithoutCancel`, and cancels it only for stragglers. The last
writes of a request are protected the same way. `announce()` in `server.go`
publishes the event and records its status on a context that the caller's
cancellation cannot end, each step with its own time limit.

`run()` in `main.go` returns instead of calling `os.Exit`. Because it returns,
the deferred closes run. `pool.Close` waits for the connections that are still
held. If the process is still up when the grace period ends, the kubelet sends
SIGKILL. That is the backstop, not the plan.

A stream is the harder case, because the response is still being written when
the signal arrives. The lab streams 60 lines over 30 seconds and sends SIGTERM
after 2 seconds. The naive shutdown cut the stream. The process exited 10.0
seconds after SIGTERM with status 1, and curl exited with 18 after the client
had 25 of the 60 lines:

<!-- gate: output -->
```
# naive-shutdown
the process exited 10.0s after SIGTERM, status 1
curl exit=18 lines=25 last: line 25 of 60
```

The repaired service tells each open stream to end once the drain delay is
over. The client's last line is `server stopping, reconnect`, which tells it
to reconnect. The process exited 5.0 seconds after SIGTERM with status 0, and
the client had 16 lines:

<!-- gate: output -->
```
# repaired: streams are told to end once the drain delay is over
the process exited 5.0s after SIGTERM, status 0
curl exit=0 lines=16 last: server stopping, reconnect
```

Over steps 2 to 10, the two containers used this much memory:

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' p20-01-pg p20-01-mq
```

<!-- gate: output -->
```
p20-01-pg: 29.31MiB / 15.61GiB
p20-01-mq: 128.7MiB / 15.61GiB
```

### Two bugs from public code

**Forgepoint: a terminal write that a cancelled run could not make.** In the
pipeline orchestrator, `settle()` writes a run's final state. On the run's own
context, a cancelled run has a context that is already done, so the database
adapter would reject that write and leave the row RUNNING while the service
reported CANCELLED. The fix runs the write on a context detached from the
cancel, with `context.WithoutCancel`, and gives it a time limit of its own.
The write can finish, and it cannot hang. The code and the comment that names
the bug are at [settle() in pipeline_service_impl.go][forgepoint-settle].

**goqueue: a close that a late send could hit.** `ReplicaManager.Stop` closed
an event channel while goroutines that it had no way to join could still send
on it, and a send on a closed channel panics. The
fix in [commit 2f9b93f][goqueue-commit] never closes the channel. `Stop`
signals the goroutines through a context, and `Stop` itself runs under
`sync.Once`, so a second call does nothing.

Both fixes follow one rule. A cleanup that must still run after cancellation
gets its own context and its own time limit. A channel is closed only by a
party that can prove no sender is left.

### 9. A rollout under load

**Predict.** Two replicas, `maxUnavailable: 0`, and a listener that closes on
SIGTERM. Does a rollout restart lose requests?

A rollout replaces every Pod of a Deployment. The question for a service that
takes writes is what callers see meanwhile. The client sends 100 orders a
second for 40 seconds, which is 3999 requests a run, and the lab restarts the
Deployment during each run. It does three runs with the naive shutdown and
three with the repaired one.

The naive shutdown closes the listener when SIGTERM arrives. The Pod has not
left the Service yet, so requests sent to it get no answer. The lab keeps this
version on purpose, to show the failure.

<!-- gate: output -->
```
# BROKEN=naive-shutdown: the listener closes the moment SIGTERM arrives
run 1: sent=3999 201=3945 503=50 no_answer=4 goodput=99/s p50_ok=2ms p99_ok=224ms p99_all=224ms
  Pod log lines kept: 4004, refusal reasons in them:  50 refused by the limiter/overloaded 
run 2: sent=3999 201=3995 no_answer=4 goodput=100/s p50_ok=2ms p99_ok=7ms p99_all=7ms
  Pod log lines kept: 4001, refusal reasons in them: none
run 3: sent=3999 201=3601 503=398 goodput=90/s p50_ok=2ms p99_ok=14ms p99_all=3.666s
  Pod log lines kept: 4005, refusal reasons in them:  398 refused by the limiter/overloaded
```

Runs 1 and 2 each left 4 requests without an answer, and run 3 left none. Runs
1 and 3 also answered requests with 503: 50 in run 1 and 398 in run 3. The Pod
logs hold the same numbers of refusals, with the message
`refused by the limiter` and the error class `overloaded`, so every one of
those 503s came from the in-flight limiter. The recording does not show why it
was full, so this chapter gives no cause.

The repaired shutdown waits 5 seconds, then calls `Shutdown`. Section 8 says
why the delay is there.

<!-- gate: output -->
```
# repaired: 5s of drain delay, then Shutdown
run 1: sent=3999 201=3999 goodput=100/s p50_ok=2ms p99_ok=8ms p99_all=8ms
  Pod log lines kept: 4008, refusal reasons in them: none
run 2: sent=3999 201=3999 goodput=100/s p50_ok=2ms p99_ok=8ms p99_all=8ms
  Pod log lines kept: 4005, refusal reasons in them: none
run 3: sent=3999 201=3999 goodput=100/s p50_ok=2ms p99_ok=9ms p99_all=9ms
  Pod log lines kept: 4005, refusal reasons in them: none
```

All three repaired runs answered 3999 of 3999 requests with 201. A clean
rollout is not guaranteed, though. An earlier recording of this step had 503
responses in one repaired run, and the reason was not kept. This recording had
none.

### 10. One request, two services, one trace

One order crosses two services: `orders` stores it and publishes an event, and
`orders-consumer` reads the event from RabbitMQ. Both are instrumented in
the same way. `instrument()` in `server.go` starts the handler's span, `do()`
in `store.go` starts one for each SQL call, and `Publish()` in `publish.go`
starts the publish span. The publish puts a `traceparent` into the AMQP
headers, and the consumer starts its span from it. `telemetry.go` sets up the
exporter and adds the `trace_id` to each slog line written with a context.

The public edge does not continue the caller's trace. The lab sends its own
`traceparent` to show that.

```bash
curl -s -H 'traceparent: 00-11111111111111111111111111111111-2222222222222222-01' -d '{"book_id":7,"qty":3}' http://127.0.0.1:8081/orders | tee order.json
```

<!-- gate: output -->
```
{"event":"published","order_id":23539}
```

```bash
kubectl -n p20-01-app logs -l app=orders --tail=-1 | grep "$TID" | jq -c 'del(.time)'
kubectl -n p20-01-app logs -l app=orders-consumer --tail=-1 | grep "$TID" | jq -c 'del(.time)'
```

<!-- gate: output -->
```
{"level":"INFO","msg":"order placed","order_id":23539,"event":"published","trace_id":"0ed7cb5b2e2fb728d4c76dfce3018918"}
{"level":"INFO","msg":"order event received","trace_id":"0ed7cb5b2e2fb728d4c76dfce3018918"}
```

`TID` is the trace ID that the script reads from the "order placed" line. Both
log lines carry the new trace's `trace_id`, not the caller's. The trace
from Tempo has five spans:

<!-- gate: output -->
```
the trace from Tempo (service, span, kind, parent span; links show the caller's trace ID):
orders  POST /orders  SERVER  parent=none  links=1
orders  INSERT orders  CLIENT  parent=POST /orders
orders  publish orders  PRODUCER  parent=POST /orders
orders-consumer  process orders  CONSUMER  parent=publish orders
orders  UPDATE orders  CLIENT  parent=POST /orders
trace ID of these spans is the caller's: no
linked trace ID: 11111111111111111111111111111111
```

The root is the `POST /orders` server span: no parent, one link to the
caller's trace. None of the five spans uses the caller's trace ID.

The link keeps the caller's context without letting the caller choose the
trace.

The consumer span is a child of the publish span, which is a choice. The
OpenTelemetry messaging conventions, still in Development, default to a link
and allow a parent for a single message. A team that wants the default links
the spans instead.

The duration histogram has two labels, the route and the status code.

```bash
curl -s http://127.0.0.1:8081/books/7; curl -s http://127.0.0.1:8081/books/8; curl -s http://127.0.0.1:8081/metrics | grep '^http_request_duration_seconds_count'
```

<!-- gate: output -->
```
{"id":7,"title":"book 7"}
{"id":8,"title":"book 8"}
http_request_duration_seconds_count{code="200",route="GET /books/{id}"} 2
http_request_duration_seconds_count{code="201",route="POST /orders"} 2976
```

`/books/7` and `/books/8` both land in `GET /books/{id}`. A path label would
add a series per book. These are one Pod's counters, so the `POST /orders`
count includes the rollout load that this Pod served.

The services register only the W3C TraceContext propagator, so baggage is
neither read nor passed on. The Bookstore demo under `examples/bookstore`
still emits no spans; chapter
[06.03](../06-production-readiness/03-tracing.md#propagation) describes what
its services would need.

### 11. The manifests and the footprint

This section is partly script-only.
[`20-01.sh`](../examples/security-lab/labs/20-01.sh) holds the manifests for
PostgreSQL, RabbitMQ, Tempo, the Collector, the consumer and the load Jobs,
and they are not shown here. The namespace, the orders ServiceAccount, Service
and Deployment, and the NetworkPolicies that involve them are shown in full.

The script also creates the `ca` ConfigMap (the lab CA's certificate) and the
`db` Secret (with `DB_DSN` and `AMQP_URL`), which the Deployment reads. It
makes the namespace and Service with `kubectl` commands; the manifests below
are their equivalents. The Pod Security level is explained in
chapter [05.02](../05-security/02-pod-security.md).

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p20-01-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: orders, namespace: p20-01-app}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: orders, namespace: p20-01-app}
spec:
  selector: {app: orders}
  ports: [{name: http, port: 8080, targetPort: 8080}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: orders, namespace: p20-01-app}
spec:
  replicas: 2
  strategy:
    rollingUpdate: {maxUnavailable: 0, maxSurge: 1}
  selector: {matchLabels: {app: orders}}
  template:
    metadata: {labels: {app: orders}}
    spec:
      serviceAccountName: orders
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30 # 5s drain, 10s wait, then joins
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: orders
          image: p20-01/orders:dev
          env:
            - name: DB_DSN
              valueFrom: {secretKeyRef: {name: db, key: DB_DSN}}
            - name: AMQP_URL
              valueFrom: {secretKeyRef: {name: db, key: AMQP_URL}}
            - {name: OTEL_SERVICE_NAME, value: orders}
            - {name: LOG_LEVEL, value: debug} # lab only, see the text
            - name: OTEL_EXPORTER_OTLP_ENDPOINT
              value: "https://otel-collector:4318"
            - name: OTEL_EXPORTER_OTLP_CERTIFICATE
              value: /etc/otel/ca.crt
          ports: [{containerPort: 8080}]
          readinessProbe:
            httpGet: {path: /readyz, port: 8080}
            periodSeconds: 2
          livenessProbe:
            httpGet: {path: /healthz, port: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: ca, mountPath: /etc/otel, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: ca
          configMap: {name: ca}
        - name: tmp
          emptyDir: {}
```

The Deployment carries the whole baseline.

The orders service never calls the Kubernetes API, so the token stays
unmounted. `LOG_LEVEL=debug` is for the lab, which counts each refusal's log
line in step 12. Run production quieter.

OTLP uses TLS: the Collector endpoint is `https`, and the Pod trusts the lab
CA. The database, AMQP and the Tempo query do not use TLS, so the
NetworkPolicies limit who can reach them.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p20-01-app}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns, namespace: p20-01-app}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: load-to-orders, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: load}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: orders}}}]
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: orders-from-load, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: orders}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: load}}}]
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: orders-to-postgres, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: orders}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: postgres}}}]
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: postgres-from-orders, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: postgres}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: orders}}}]
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: orders-to-rabbitmq, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: orders}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: rabbitmq}}}]
      ports: [{port: 5672}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: rabbitmq-from-orders, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: rabbitmq}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: orders}}}]
      ports: [{port: 5672}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: orders-to-otel-collector, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: orders}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: otel-collector}}}]
      ports: [{port: 4318}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: otel-collector-from-orders, namespace: p20-01-app}
spec:
  podSelector: {matchLabels: {app: otel-collector}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: orders}}}]
      ports: [{port: 4318}]
```

Default-deny selects every Pod in both directions, so nothing talks until a
policy allows it. Each edge is two objects, an egress rule on the caller and
an ingress rule on the callee. The script writes the same pairs for the
consumer and for the Collector's path to Tempo.

**Step 14: a Pod labelled like the load generator cannot reach the
Collector.** The probe is a Job whose Pod has the `app: load` label. The
policies let that label reach DNS and orders on port 8080 and nothing else, so
the probe cannot reach the Collector. This is a deliberate action:

```bash
kubectl -n p20-01-app logs job/probe
```

<!-- gate: output -->
```
sent=1 no_answer=1 p50_ok=- p99_ok=- p99_all=3.003s
```

The probe got no answer within its 3 seconds, which is what a dropped
connection looks like. The positive
side is step 13: both services' spans reached the Collector, which is allowed.

**Step 15: no password in the logs, then the footprint.** The count of log
lines with the password is 0. The footprint commands are below.

```bash
kubectl -n p20-01-app logs -l 'app in (orders,orders-consumer)' --tail=-1 --prefix | grep -c "$PW"
kubectl -n p20-01-app get pods --no-headers | awk '{print $1, $2, $3, $4}'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' $(kind get nodes --name "$CLUSTER")
docker exec p20-01-orders-control-plane crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"]=="p20-01-app" and .memory.workingSetBytes.value != null) | {n: .attributes.metadata.name, p: .attributes.labels["io.kubernetes.pod.name"], m: (.memory.workingSetBytes.value|tonumber/1048576|floor)}] | (sort_by(.p)[] | "\(.p) \(.m)MiB"), "Pods of the lab: \(map(.m)|add)MiB"'
cat /proc/pressure/memory
```

<!-- gate: output -->
```
0
orders-consumer-5bd886cbc8-k7fht 1/1 Running 0
orders-dbccc6f8-67sm8 1/1 Running 0
orders-dbccc6f8-rrfj2 1/1 Running 0
otel-collector-567c55f9d9-pzh72 1/1 Running 0
postgres-64d98cccfd-kk787 1/1 Running 0
probe-s8dnp 0/1 Completed 0
rabbitmq-56dc5f744c-m4pbz 1/1 Running 0
tempo-5849474b96-d69ps 1/1 Running 0
p20-01-orders-control-plane: 1.07GiB / 15.61GiB
orders-consumer-5bd886cbc8-k7fht 7MiB
orders-dbccc6f8-67sm8 3MiB
orders-dbccc6f8-rrfj2 7MiB
otel-collector-567c55f9d9-pzh72 68MiB
postgres-64d98cccfd-kk787 33MiB
rabbitmq-56dc5f744c-m4pbz 140MiB
tempo-5849474b96-d69ps 89MiB
Pods of the lab: 347MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=20
full avg10=0.00 avg60=0.00 avg300=0.00 total=20
```

The seven running Pods use 347 MiB together. The kind node uses 1.07 GiB of
the 15.61 GiB Docker reports, and memory pressure averages are zero. This is
one run on one hosted runner, not a capacity claim. The orders service itself
peaked at 76 MiB, in step 6 with no deadlines.

The cleanup deletes the kind cluster. The lab took 1015 seconds.

```bash
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; kind get clusters
```

<!-- gate: output -->
```
No kind clusters found.
# ...
lab finished after 1015s
```

## Cited, not run

The lab does not run these. Each names its source.

- A per-write deadline against a reader that stops reading. The lab shows only
  that the stream completes. See [SetWriteDeadline][setwrite].
- The first caller's cancellation and the expiry jitter under load. Unit tests
  in `books_test.go` cover them. The shared error has no test. See
  [singleflight][singleflight].
- A confirm timeout and `basic.nack`. See [RabbitMQ confirms][rmq-confirms].
- amqp091-go sets no write deadline, so a publish can block in the socket write
  while the broker applies TCP flow control.
- A `preStop` sleep in place of the drain delay. See [Pod
  termination][pod-termination], and chapters [01.02][ch-0102] and
  [06.05][ch-0605].
- An outbox for an order that is stored and not published
  ([13.06][ch-1306]), and idempotency keys for a retried POST ([chapter
  20.02][ch2002]). Neither is built here.
- TLS to PostgreSQL and RabbitMQ. Only OTLP uses TLS in the lab. See
  [PostgreSQL SSL](https://www.postgresql.org/docs/16/libpq-ssl.html) and
  [RabbitMQ TLS](https://www.rabbitmq.com/docs/ssl).
- Shutdown of hijacked connections such as WebSockets. See
  [Server.Shutdown](https://pkg.go.dev/net/http#Server.Shutdown).
- The W3C rule that a front gate may restart a trace, and its risks: [Trace
  Context](https://www.w3.org/TR/trace-context/). `otelhttp` offers the same
  choice with [WithPublicEndpointFn][public-endpoint].
- The messaging span conventions, status Development: [messaging
  spans][msg-spans].
- [503](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.4),
  [408](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.9) and
  [Retry-After](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3) in
  RFC 9110.
- The default `MaxConns` in
  [pgxpool](https://github.com/jackc/pgx/blob/v5.13.0/pgxpool/pool.go).

## How it works under the hood

**Shutdown.** `Server.Shutdown` closes the listeners, then idle connections,
then waits for active ones. If its context expires, it returns the context's
error. It does not close or wait for hijacked connections, and it does not
stop running work. The kubelet's SIGKILL ends whatever is left.

**Read deadlines.** A read deadline belongs to the connection, which is why
`TestSlowBodyIsCutOff` uses a real TCP connection and not a recorder.

**The leak profile.** It asks the garbage collector which blocked goroutines
can still be woken. A goroutine blocked on a primitive no live root reaches is
reported. One held by a global or a runnable goroutine looks reachable, so
that leak is missed.

**Open-loop load.** `cmd/load` sends at a set rate, so a slow server shows as
a queue. A closed-loop client waits for each reply and hides it.

## Production notes

- **Size limits.** Set size and time limits from measured latency and request
  sizes, with a margin.
- **Grace period.** It must cover the drain, `Shutdown`, and the joins and
  closes.
- **The in-flight limit and the pool.** Size the limit from the database pool,
  not the CPU count. pgxpool's default `MaxConns` is the greater of 4 or
  `runtime.NumCPU()`, so set the pool size on purpose. The orders service
  uses 8 for both. `GET /books` draws on the same pool.
- **Retries need budgets and idempotency.** A retry adds load at the moment
  the server is most loaded. Retry only under a budget (chapter
  [02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)). A
  retried `POST /orders` makes a second order unless the request is idempotent
  ([chapter 20.02][ch2002]).
- **Readiness and shared dependencies.** This service's `/readyz` pings the
  database, with a 1 s limit. When a shared database blips, every replica turns
  unready at once and the Service has no endpoints. Decide whether you want
  that before you copy it (chapter
  [01.02](../01-core-workloads/02-health-and-lifecycle.md)).
- **Rate limit at the public edge.** This chapter's limiter protects one Pod.
  The edge should also rate limit per client.
- **Lab knobs.** Never set `BROKEN` or `DB_WORK` outside a lab.

## Quick Reference

| Control | Secure form |
|---|---|
| ServiceAccount | own `orders`, `automountServiceAccountToken: false` |
| Grace period | `terminationGracePeriodSeconds`, covering drain and shutdown |
| Stop | drain delay, then `http.Server.Shutdown(ctx)` |
| Readiness | `/readyz`, `periodSeconds: 2`, false once shutdown starts |
| Resources | requests `cpu: 50m`, `memory: 32Mi`; limit `memory: 256Mi` |
| Body | `SetReadDeadline` on `http.ResponseController`, `MaxBytesReader` |
| Stream | `SetWriteDeadline` before each write |
| Database | a deadline per statement, a bounded `Acquire` |
| Overload | in-flight limit, short queue, 503 with `Retry-After` |
| Broker | one connection, a channel in confirm mode |
| Network | default-deny, then one egress and one ingress rule per edge |
| Duplicate calls | `singleflight.Group.DoChan` on a detached, bounded context |
| OTLP | `https://` endpoint and a CA file |
| Public edge trace | new root span, caller's context as a link |

## Test your understanding

1. Run 3 of the naive shutdown answered 398 requests with 503. What refused
   them, and what does the log not tell you?

    <details><summary>Show answer</summary>

    The in-flight limiter (`error_class` is `overloaded`). The log does
    not say why its slots and queue were full.

    </details>

2. Why does the repaired shutdown wait 5 seconds before it calls `Shutdown`?

    <details><summary>Show answer</summary>

    The terminating Pod's endpoints are marked not ready, and the delay
    lets that reach clients first.

    </details>

3. `Shutdown` is still waiting on a request when the grace period ends. What
   ends the process?

    <details><summary>Show answer</summary>

    The kubelet sends SIGKILL. `Shutdown` only waits; it does not stop
    the work.

    </details>

4. Security: the public edge starts a new trace and keeps the caller's ID as a
   link. Why not continue the caller's trace?

    <details><summary>Show answer</summary>

    Continuing a public request risks overhead attacks and forged
    trace-id collisions. Keeping the caller's context as a link stops a caller
    from choosing the trace.

    </details>

5. Security: why does `orders` have no mounted token, and what does
   default-deny add?

    <details><summary>Show answer</summary>

    With no mounted token, a compromised process has no credential for
    the Kubernetes API. Default-deny stops any Pod without an allow rule from
    reaching orders.

    </details>

## Rebuild it

Build the core again from an empty directory: an HTTP service that stores an
order in PostgreSQL and publishes one event. It passes when:

- 500 senders of one body byte a second are all answered 408, and the goroutine
  count falls back afterwards;
- with the database paused, every order is refused quickly and the goroutine
  count stays bounded;
- at twice the capacity, goodput stays near capacity and the excess gets 503
  with `Retry-After`;
- 200 callers for one missing item cause one query, and the first caller
  leaving does not fail the others;
- a rollout under load answers every request, and a request stuck at SIGTERM
  still gets a status;
- no password appears in any log, and the Pod runs in a `restricted` namespace
  with default-deny;
- the tests pass under the race detector with no leaked goroutines.

## Further reading

- Site Reliability Engineering, chapter 21, Handling Overload:
  https://sre.google/sre-book/handling-overload/
- Site Reliability Engineering, chapter 22, Addressing Cascading Failures:
  https://sre.google/sre-book/addressing-cascading-failures/
- The `net/http` package, `Server.Shutdown`:
  https://pkg.go.dev/net/http#Server.Shutdown
- Kubernetes, Pod termination:
  https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/

[setwrite]: https://pkg.go.dev/net/http#ResponseController.SetWriteDeadline
[public-endpoint]: https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp#WithPublicEndpointFn
[msg-spans]: https://opentelemetry.io/docs/specs/semconv/messaging/messaging-spans/
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51440027729
[c1502]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[c1102]: ../11-advanced-production-patterns/02-operator-development.md
[rfc408]: https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.9
[rcread]: https://pkg.go.dev/net/http#ResponseController.SetReadDeadline
[ch-1306]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[ch-0102]: ../01-core-workloads/02-health-and-lifecycle.md
[ch-0605]: ../06-production-readiness/05-reliability-and-disruptions.md
[amqp-channel]: https://github.com/rabbitmq/amqp091-go/blob/v1.17.0/channel.go
[rmq-confirms]: https://www.rabbitmq.com/docs/confirms
[singleflight]: https://pkg.go.dev/golang.org/x/sync/singleflight
[rfc9110-503]: https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.4
[pod-termination]: https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/
[forgepoint-settle]: https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/services/pipeline-orchestrator/internal/domain/pipeline_service_impl.go#L401-L425
[goqueue-commit]: https://github.com/abd-ulbasit/goqueue/commit/2f9b93f5b22d0519c5af1f8dbdc009fd2301f11f
[r1]: ../11-advanced-production-patterns/02-operator-development.md
[r2]: ../01-core-workloads/02-health-and-lifecycle.md
[r3]: ../examples/bookstore/app/orders/main.go
[r4]: ../01-core-workloads/02-health-and-lifecycle.md
[r5]: ../06-production-readiness/05-reliability-and-disruptions.md
[r6]: ../06-production-readiness/03-tracing.md
[r7]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[r8]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[r9]: https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.9
[r11]: https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.4
[r12]: https://pkg.go.dev/golang.org/x/sync/singleflight
[r13]: ../06-production-readiness/02-logging.md
[r14]: https://www.w3.org/TR/trace-context/
[r16]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[r17]: https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/
[ch2002]: 02-writes-that-stay-correct.md
[c1226]: ../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md
