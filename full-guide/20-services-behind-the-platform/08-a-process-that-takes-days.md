# A process that takes days: durable workflows with Temporal

> An order reserves stock, charges a card, books a parcel and then waits for a
> warehouse, for hours or days. The process running it will be killed in that
> time. This chapter kills it, first as a function in a service and then as a
> durable workflow, and counts what happened to the money and the stock.

**Estimated time:** ~45 min read, ~25 min hands-on (the lab is scripted; the
recorded run took about 24 minutes)

**Tier:** A (one kind cluster). Run it only against a cluster you own.

**Prerequisites:**

- [Part 13 ch.06][c1306]: the outbox, idempotent consumers, and where a saga
  is needed
- [Chapter 20.02](02-writes-that-stay-correct.md): idempotency keys
- [Chapter 20.07][c2007]: consumers, dead letters and replay of messages
- [Chapter 20.01](01-a-go-service-that-survives-production.md): timeouts and
  shutdown
- [Part 02 ch.06][c0206]: NetworkPolicy
- Go at reading level, a local Docker engine, `kubectl`, `kind`, `jq` and
  `openssl`

**You'll know after this:**

- count what a killed process leaves behind, and why a retry alone is not
  enough
- write a process as workflow code and activities, and say which code may do
  what
- choose the timeout that ends a dead or hung step, and undo the earlier ones
- change workflow code while runs are open, with a replay test before deploy
- say what a server outage, a restored backup and an open port each cost
- keep customer data out of the engine's database with a payload codec

<!-- tags: temporal, durable-execution, workflows, saga, idempotency, go, replay, worker-versioning, reliability, devsecops -->

## Why this exists

Most requests end while somebody waits for them. An order does not. It is
accepted in a second and finished when a parcel leaves, and between the two
the process that carries it is rolled out, evicted, or killed for using too
much memory. Whatever it held only in memory is gone: which step it had
reached, what it was waiting for, and what it still owes.

[Chapter 13.06][c1306] makes one step of this safe. The order row and the
event are written in one transaction, and a consumer acts on the event once.
It stops at the next problem: a payment that fails after an order succeeded
needs the earlier steps undone, and it names that a **saga** and does not run
one. A saga is a sequence of local steps where each has a step that undoes
its effect. It is not a transaction. Between a step and its undo, other
people can see the effect.

This chapter is about the whole long process: it survives crashes, waits for
days, undoes what it did, and gets new code while old orders are still open.
The problem and the method are the subject. Temporal is the engine
used to show them: a server that records each step of a run, and an SDK that
rebuilds a run from that record. Where something is true only of Temporal, the
text says so.

It does not replace what other chapters own. Consumers and dead letters are
in [20.07][c2007]. A controller that drives an outside system from a custom
resource is in [11.17][c1117] and [11.19][c1119]. A batch pipeline of
containers is in [12.07][c1207].

## Mental model

Think of the process as two kinds of code.

A **workflow** decides. It says "reserve, then charge, then book, then wait".
It touches nothing outside: no network call, no file, no clock of its own. An
**activity** does. It calls the payment company or the warehouse, and it may
fail, hang or run twice.

Between them is the **event history**, a list that the server appends to and
never edits. It records that an activity was scheduled, that it completed and
with what result, that a timer started, that a signal arrived. A **worker** is
your process. It asks the server for the next task, runs your code and reports
back. The server runs none of your code.

When a worker dies, another one takes the run over. It runs the workflow
function again **from the first line**. Where the code asks for an activity
that the history already shows as completed, the SDK hands back the recorded
result and does not call it. Where the history ends, the code carries on for
real ([workflows][wf]). This is **replay**, and two rules follow from it.

1. The workflow code must make the same decisions when given the same
   history. Anything that can differ between two executions has to come from
   the history.
2. An activity is recorded only when it returns. A worker that dies after the
   payment company said yes, and before the server heard it, leaves no record
   of the charge. The activity runs again ([activities][actdef]). So an
   activity runs **at least once**, and the system it calls has to recognise
   the repeat.

The engine does not make the outside world transactional. It makes sure that
your decisions are not lost. Charging once still needs a key that the payment
company checks, and undoing still needs code that you write.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A crash leaves a customer charged and an order unfinished | Keep the progress in a history, not in memory | [13.06][c1306] |
| A retry charges a card twice | An idempotency key that is the same on every attempt | [20.02][c2002] |
| Any Pod that reaches the server can signal or terminate any order | Default-deny NetworkPolicy; mTLS and an authorizer cited | [02.06][c0206] |
| Names and error texts sit readable in the engine's database and UI | A payload codec in the clients and workers | [05.04][c0504] |
| A code change strands the orders that are open | Replay test in CI, patching or Worker Versioning | [15.07][c1507] |
| A restored backup repeats payments already made | Reconcile with the provider before workers start | [08.07][c0807] |
| A saved history is committed with host names in it | Remove worker identities and sticky queue names | step 7 |

## Diagrams

The parts of the lab. The workers open the connection to the server. The
server never calls them.

```mermaid
flowchart LR
    client["shop client<br/>starts orders, sends signals"]
    worker["workers<br/>workflow and activity code"]
    server["Temporal server<br/>histories and timers"]
    db["PostgreSQL<br/>state of the server"]
    provider["fake provider<br/>stock, payment, parcel"]
    client --> server
    worker --> server
    server --> db
    worker --> provider
```

The same charge when a worker dies at the worst moment. The key is what keeps
the second request from taking effect.

```mermaid
sequenceDiagram
    participant S as Server
    participant A as Worker A
    participant B as Worker B
    participant P as Provider
    S->>A: run ChargeCard
    A->>P: charge, key order/charge
    P-->>A: charged
    Note over A: killed before it reports
    Note over S: Start-To-Close runs out
    S->>B: run ChargeCard again
    B->>P: charge, key order/charge
    P-->>B: already done
    B->>S: completed
```

The order process and its two ends.

```mermaid
stateDiagram-v2
    [*] --> Reserving
    Reserving --> Charging
    Charging --> Booking
    Booking --> Waiting
    Waiting --> Finished: shipped signal
    Charging --> Undoing: card declined
    Booking --> Undoing: cancelled
    Waiting --> Undoing: 72 hours passed
    Undoing --> [*]
    Finished --> [*]
```

## Hands-on: one order process, killed in every way

**Run it with its script.** The blocks below show what
[labs/20-08.sh][script] runs, so do not paste them as they stand.

The program is a Go module in [`examples/services/fulfilment/`][src]. It
holds the workflow, its activities, the same process written without an
engine, a fake provider that stands for the warehouse, the payment company and
the carrier, and a driver that plays the shop. The provider counts every call
for every order, as `effects/requests`. The numbers in this chapter come from
it, from the Temporal server and from PostgreSQL, not from the program under
test.

Create the cluster of [Part 00 ch.07][c0007] from the `full-guide/` directory,
then run the script from the repository root:

```bash
cd full-guide
kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml
cd ..
bash full-guide/examples/security-lab/labs/20-08.sh
```

The script refuses a kubectl context that does not start with `kind-` and a
remote Docker engine. It creates the namespaces `p20-08-temporal`,
`p20-08-shop` and `p20-08-other`, all labelled `restricted`, and deletes them
when it exits. The two images it builds, `p20-08/fulfilment:1` and
`p20-08/tools:1`, stay in your Docker engine; remove them with
`docker image rm`. `LAB_ONLY="4 5"` runs the set-up and only those steps.

The command blocks are what the script prints as it runs them. `tp`, `shop`,
`summary`, `calls`, `wait_done`, `crash`, `kill_loop`, `history_lines`,
`attempts`, `kill_booking`, `cancel_case`, `status`, `replay`, `current`,
`name_rows` and `ui_history` are shell functions in the script:

- `tp` runs the `temporal` CLI in an operator Pod
- `shop` runs the program in a client Pod
- `summary PREFIX` and `calls ID` read the provider's counters
- `crash` sends SIGKILL to every process of a role on the node, then deletes
  the Pods, so no shutdown handler runs

Between parts the script redeploys the workers with a flag that picks a
behaviour. The output blocks come from the [recorded transcript][transcript]
of one [run][run] on a GitHub-hosted runner with 4 vCPU and about 16 GiB of
memory. A line `# ...` marks lines left out.

### Lab header

- **Kubernetes 1.37.0** on kind 0.33.0, one node.
- **[Temporal server 1.33.0][rel]**, its `admin-tools` image for the CLI and
  the schema tool, and **Temporal UI 2.61.0**.
- **PostgreSQL 18.6** for the server's state and for visibility, the
  searchable list of runs.
- **[Go SDK 1.53.0][sdk]** and **[workflowcheck 0.7.0][wfc]**, built with
  Go 1.26.12.

Every image is pinned by digest in the script and the [Dockerfile][dockerfile].
Temporal's `auto-setup` image is deprecated
([docker-builds][dockerbuilds]), and `temporal server start-dev` is a
development server, not intended for production ([CLI][startdev]). The lab
uses neither.

The footprint at the end of the recorded run:

<!-- gate: output -->
```text
bookstore-control-plane 1022MiB / 15.61GiB
node cgroup memory peak: 2611 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=240
```

The first line is the whole kind node, with everything in it. The peak counts
page cache too.

**What did not work the first time.** These come from working on the lab and
are not in the recording. The static check also reported
`encoding/json.Unmarshal` in workflow code as non-deterministic, through the
Go runtime, so expect findings you have to read. And the refund that the
"Rebuild it" check makes fail stops at 8 failures, because the SDK's
[test environment][testsuite] caps a retry policy with no `MaximumAttempts` at
10 attempts. The server does not, so a unit test cannot show that a step is
retried for ever.

### The server and the manifests

The server has four roles (frontend, history, matching and an internal
worker). The lab runs all four in one process with one replica: the smallest
setup that keeps its state in a real database. It is not highly available.

The namespace and the server are below, as the script applies them. The Secret
`db` is created by the script from a random password. PostgreSQL, the schema
Job, the operator Pod, the UI, the Services, the program's own Deployments, the
shop's NetworkPolicies and the stranger Pod of step 10 are in the
[script][script], not here. Each Pod carries the same security fields.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p20-08-temporal
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```yaml
apiVersion: v1
kind: ConfigMap
metadata: {name: dynamic, namespace: p20-08-temporal}
data:
  docker.yaml: "{}"
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: temporal, namespace: p20-08-temporal}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: temporal}
  template:
    metadata:
      labels: {app: temporal}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: server
          image: temporalio/server:1.33.0@sha256:186e82429c2c22489a82cd1ef38f22b101d3b9e06a4e1d88b662061587182518
          env:
            - {name: DB, value: postgres12}
            - {name: POSTGRES_SEEDS, value: postgres}
            - {name: POSTGRES_USER, value: temporal}
            - name: POSTGRES_PWD
              valueFrom: {secretKeyRef: {name: db, key: password}}
            - {name: NUM_HISTORY_SHARDS, value: "4"}
            - name: BIND_ON_IP
              valueFrom: {fieldRef: {fieldPath: status.podIP}}
            - {name: DYNAMIC_CONFIG_FILE_PATH, value: /etc/temporal/dynamic/docker.yaml}
            - {name: LOG_LEVEL, value: warn}
          ports: [{containerPort: 7233}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 200m, memory: 256Mi}
            limits: {memory: 1Gi}
          readinessProbe:
            tcpSocket: {port: 7233}
            periodSeconds: 2
          volumeMounts:
            - {name: dynamic, mountPath: /etc/temporal/dynamic, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: dynamic, configMap: {name: dynamic}}
        - {name: tmp, emptyDir: {}}
```

The security fields are the baseline of [01.01][c0101]: no ServiceAccount
token, a non-root numeric user, the runtime's seccomp profile, no privilege
escalation, no capabilities and a read-only root filesystem, with an
`emptyDir` for `/tmp`. The server needs no Kubernetes API access at all.
`NUM_HISTORY_SHARDS` is the one value you cannot change later (step 8f).
PostgreSQL here uses an `emptyDir` and loses everything with its Pod.

The schema is a separate step. A Job runs `temporal-sql-tool` to create the
two databases and bring each to the newest schema. Upgrading a server means
upgrading the schema first: 1.33 needs the visibility schema at version 1.15
([release notes][rel]).

```bash
kubectl -n $TNS get deploy,job
tp operator cluster health
```

<!-- gate: output -->
```text
NAME                       READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/admin      1/1     1            1           19s
deployment.apps/postgres   1/1     1            1           36s
deployment.apps/temporal   1/1     1            1           19s

NAME               STATUS     COMPLETIONS   DURATION   AGE
job.batch/schema   Complete   1/1           9s         29s
SERVING
```

A Temporal **namespace** (`bookstore` here, not a Kubernetes one) holds runs,
and sets how long finished runs are kept. The script creates it with a
retention of 72 hours.

### Step 1: without an engine

First the process is what many services start with: one function that
reserves, charges, books and then waits on a Go channel for the "shipped"
report.

```go
// naive is the same process as one function in a service, with no engine. What
// it has done and what it is waiting for live only in its memory.
type naive struct {
    a       *Activities
    mu      sync.Mutex
    waiting map[string]chan struct{}
}

func (n *naive) process(ctx context.Context, in Input, shipped <-chan struct{}) {
    for _, step := range []func(context.Context, Input) error{n.a.ReserveStock, n.a.ChargeCard, n.a.BookShipment} {
        if err := step(ctx, in); err != nil {
            slog.Error("order failed", "order", in.ID, "error", err)
            return
        }
    }
    select {
    case <-shipped:
    case <-time.After(defaultShip):
        return
    }
    if err := n.a.Finish(ctx, in); err != nil {
        slog.Error("finish failed", "order", in.ID, "error", err)
    }
}
```

**Predict:** 50 orders arrive over half a minute and the service is killed
four times meanwhile. How many customers have paid for an order that will
never finish?

```bash
(shop drive -mode naive -prefix naive -n 50 -every 600ms -ship-after 5s -book-seconds 2 >drive.out) & d=$!
kill_loop naive
wait $d; cat drive.out
sleep 10
summary naive-
```

<!-- gate: output -->
```text
kill 1 of app=naive (SIGKILL)
kill 2 of app=naive (SIGKILL)
kill 3 of app=naive (SIGKILL)
kill 4 of app=naive (SIGKILL)
placed=50 shipped_accepted=16 shipped_unknown=34 errors=0
orders=50 reserved=50 charges=48 charge_requests=48 finished=16 refunds=0 released=0
charged_not_finished=32 stock_held=34 charged_twice=0 alerts=0
first stuck: naive-005 naive-006 naive-007
```

Of 50 orders, 48 were charged and 16 finished. 32 customers paid and have no
order that will ever move, and 34 reservations still hold stock. For 34 of the
orders, the report that the parcel shipped was answered "never heard of this
order": the new process has an empty map.

Nothing here is a bug in one line. The state of the process lives in the
process. A state column in a database would keep it, and then you would have
to write the part that finds stuck rows, resumes each from the right step,
times out the ones that wait too long and undoes the failed ones. That part is
what an engine is.

### Step 2: the same process as a workflow

This is the core of the program. Each call to the outside world is an
activity, and the function only decides the order.

```go
// An undo step is registered before the step it undoes: a call that failed
// may still have happened. The provider ignores an undo of nothing.
run := func() error {
    undo = append(undo, a.ReleaseStock)
    if err := call(ctx, a.ReserveStock); err != nil {
        return err
    }
    switch f.Release {
    case V2Unpatched:
        if err := call(ctx, a.FraudCheck); err != nil {
            return err
        }
    case V2Patched:
        // A run that passed this line before the change replays as
        // DefaultVersion and skips the step.
        if workflow.GetVersion(ctx, patchFraudName, workflow.DefaultVersion, 1) == 1 {
            if err := call(ctx, a.FraudCheck); err != nil {
                return err
            }
        }
    }
    undo = append(undo, a.RefundCard)
    if err := call(ctx, a.ChargeCard); err != nil {
        return err
    }
    undo = append(undo, a.CancelShipment)
    if err := call(bookingContext(ctx, in), a.BookShipment); err != nil {
        return err
    }
    if err := waitShipped(ctx, in.ShipWithin); err != nil {
        return err
    }
    return call(ctx, a.Finish)
}
```

`switch f.Release` picks between versions of the code for step 7; release `v1`
takes neither case. `waitShipped` is the code of step 6. `bookingContext` gives
booking its own limits from step 4's table: 2 minutes Start-To-Close, and a 5 s
heartbeat timeout unless the order turns heartbeats off, as 4d does.
The options that every activity gets are at the top of the function:

```go
ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
    // One attempt may take this long. A worker that dies is noticed only
    // when it runs out, unless the activity heartbeats.
    StartToCloseTimeout: 10 * time.Second,
    // Do not start undoing while a step may still be running.
    WaitForCancellation: true,
    // No MaximumAttempts: an outage is waited out. An error that will
    // never succeed says so itself and is not retried.
    RetryPolicy: &temporal.RetryPolicy{
        InitialInterval:    time.Second,
        BackoffCoefficient: 2,
        MaximumInterval:    10 * time.Second,
    },
})
```

The driver starts each run with the order ID as the **workflow ID**:

```go
// place uses the order ID as the workflow ID, so a second request for one order
// finds the run that exists and starts no second one.
func (s temporalShop) place(ctx context.Context, in Input) error {
    _, err := s.c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: in.ID, TaskQueue: s.queue}, workflowType, in)
    return err
}
```

While a run with that ID is open, the server does not start a second one. The
guarantee ends when the run closes: by default a closed run's ID may be used
again ([workflow ID][wfid]). A reuse policy can refuse it, but only while the
closed run is retained (72 hours here). A shop that must never place one order
twice checks that in its own database.

#### 2a: kill the workers

**Predict:** the same 50 orders, the same four kills, now of both workers.

```bash
(shop drive -prefix wf -n 50 -every 600ms -ship-after 5s -book-seconds 2 >drive.out) & d=$!
kill_loop worker
wait $d; cat drive.out
rolled worker
wait_done wf- 240
summary wf-
```

<!-- gate: output -->
```text
kill 1 of app=worker (SIGKILL)
kill 2 of app=worker (SIGKILL)
kill 3 of app=worker (SIGKILL)
kill 4 of app=worker (SIGKILL)
placed=50 shipped_accepted=50 shipped_unknown=0 errors=0
no run with prefix wf- is open (waited 10 s)
orders=50 reserved=50 charges=50 charge_requests=50 finished=50 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
```

All 50 shipped reports were accepted, 50 orders were charged once and 50
finished. The program has no recovery code for a killed worker.

#### 2b: a lost reply, with a key

The card `lost-reply` makes the provider take the money and answer with an
error, as a dropped connection would. The activity fails and is retried.

```bash
shop drive -prefix keyed -n 10 -card lost-reply -ship-after 2s
wait_done keyed- 90
summary keyed-
calls keyed-001
```

<!-- gate: output -->
```text
placed=10 shipped_accepted=10 shipped_unknown=0 errors=0
no run with prefix keyed- is open (waited 4 s)
orders=10 reserved=10 charges=10 charge_requests=20 finished=10 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
keyed-001: reserve=1/1 charge=1/2 ship=1/1 finish=1/1
```

Twenty charge requests, ten charges. `charge=1/2` reads as one effect from two
requests. The key is what made the difference. It is built from the order and
the operation, so it is the same on every attempt of that step:

```go
if !(op == opCharge && a.NoChargeKey) {
    req.Header.Set("Idempotency-Key", in.ID+"/"+op)
}
```

Do not build the key from the attempt number or the time. A key from the order
also survives a new run of the same order. Payment companies do not keep keys
for ever: Stripe can remove one once it is 24 hours old, and a reused key is
then a new request ([Stripe][stripe]). A retry policy with no end can outlast
the key.

#### 2c (deliberate): the key removed

The script redeploys the workers with `NO_CHARGE_KEY=true`. Nothing else
changes.

```bash
shop drive -prefix nokey -n 10 -card lost-reply -ship-after 2s
wait_done nokey- 90
summary nokey-
calls nokey-001
```

<!-- gate: output -->
```text
placed=10 shipped_accepted=10 shipped_unknown=0 errors=0
no run with prefix nokey- is open (waited 3 s)
orders=10 reserved=10 charges=20 charge_requests=20 finished=10 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=10 alerts=0
nokey-001: reserve=1/1 charge=2/2 ship=1/1 finish=1/1
```

Ten customers paid twice, and no run was left open. From the engine's side
each charge failed once and then succeeded. **Durable
execution is not exactly-once execution.** It is at-least-once with a record,
and the record cannot know what the other side did.

For a system that accepts no key, the choices are to ask it first whether the
effect happened, or to give the activity a single attempt and send a failure
to a person. Neither is as good as a key.

### Step 3: one history, and what may be in the code

```bash
shop drive -prefix hist -n 1 -ship-after 3s
wait_done hist- 60
history_lines hist-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=1 shipped_unknown=0 errors=0
no run with prefix hist- is open (waited 3 s)
1   WORKFLOW_EXECUTION_STARTED  
2   WORKFLOW_TASK_SCHEDULED 
3   WORKFLOW_TASK_STARTED   
4   WORKFLOW_TASK_COMPLETED 
5   ACTIVITY_TASK_SCHEDULED ReserveStock
6   ACTIVITY_TASK_STARTED   
7   ACTIVITY_TASK_COMPLETED 
8   WORKFLOW_TASK_SCHEDULED 
9   WORKFLOW_TASK_STARTED   
10  WORKFLOW_TASK_COMPLETED 
11  ACTIVITY_TASK_SCHEDULED ChargeCard
12  ACTIVITY_TASK_STARTED   
13  ACTIVITY_TASK_COMPLETED 
14  WORKFLOW_TASK_SCHEDULED 
15  WORKFLOW_TASK_STARTED   
16  WORKFLOW_TASK_COMPLETED 
17  ACTIVITY_TASK_SCHEDULED BookShipment
18  ACTIVITY_TASK_STARTED   
19  ACTIVITY_TASK_COMPLETED 
20  WORKFLOW_TASK_SCHEDULED 
21  WORKFLOW_TASK_STARTED   
22  WORKFLOW_TASK_COMPLETED 
23  TIMER_STARTED   
24  WORKFLOW_EXECUTION_SIGNALED shipped
25  WORKFLOW_TASK_SCHEDULED 
26  WORKFLOW_TASK_STARTED   
27  WORKFLOW_TASK_COMPLETED 
28  TIMER_CANCELED  
29  ACTIVITY_TASK_SCHEDULED Finish
30  ACTIVITY_TASK_STARTED   
31  ACTIVITY_TASK_COMPLETED 
32  WORKFLOW_TASK_SCHEDULED 
33  WORKFLOW_TASK_STARTED   
34  WORKFLOW_TASK_COMPLETED 
35  WORKFLOW_EXECUTION_COMPLETED    
```

Read it as a replay would. A **workflow task** (events 2 to 4) is one turn of
your workflow code: the server schedules it, a worker takes it, and the worker
completes it with what the code wants next. Event 5 is the first such wish,
`ReserveStock`. Events 6 and 7 are the activity running. Then another workflow
task wakes the code, which now asks for `ChargeCard`.

Event 23 is the timer for "ship within 72 hours". Event 24 is the signal from
the warehouse. The code stopped waiting, so event 28 cancels the timer.

A worker that has lost the run from its memory feeds these events to the same
function. At `ExecuteActivity(ReserveStock)` the SDK finds event 5, then the
result at event 7, and returns it without calling anything. If the code asks
for something that the history does not have at that place, replay cannot
continue.

#### 3b (deliberate): the code reads the clock

This variant checks an order for fraud only while it is fresh:

```go
// Clock checks a fresh order for fraud. "Fresh" is read from the machine's
// clock, so a replay later decides differently from the first run.
func Clock(ctx workflow.Context, in Order) error {
    ctx = start(ctx)
    if err := call(ctx, "ReserveStock", in); err != nil {
        return err
    }
    if time.Since(in.Placed) < 15*time.Second {
        if err := call(ctx, "FraudCheck", in); err != nil {
            return err
        }
    }
```

**Predict:** the order waits for the warehouse, the workers are restarted, and
then the warehouse reports. What happens to the run?

```bash
shop drive -prefix clock -n 1 -ship-after -1s
sleep 20
kubectl -n $SHOP rollout restart deploy/worker
rolled worker
shop drive -prefix clock -n 1 -ship-only -ship-after 0s
sleep 15
status clock-001
tp workflow show -w clock-001 -o json | jq -r '[.events[] | select(.eventType=="EVENT_TYPE_WORKFLOW_TASK_FAILED")][0].workflowTaskFailedEventAttributes | .cause, .failure.message'
calls clock-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
deployment.apps/worker restarted
placed=0 shipped_accepted=1 shipped_unknown=0 errors=0
  Status   WorkflowId  Type     StartTime   
  Running  clock-001   Order  37 seconds ago
WORKFLOW_TASK_FAILED_CAUSE_NON_DETERMINISTIC_ERROR
[TMPRL1100] lookup failed for scheduledEventID to activityID: scheduleEventID: 17, activityID: 17
clock-001: reserve=1/1 fraud=1/1 charge=1/1
```

The first execution ran within 15 seconds, so the history holds a
`FraudCheck`. The replay ran later, took the other branch and asked for
something else. The run is **Running**, not failed: the workflow task fails
with `NON_DETERMINISTIC_ERROR` and is retried until code that matches the
history is deployed. The customer has been charged and nothing moves. Alert on
failing workflow tasks, because nothing else will tell you.

Before the restart the fault did not show. A worker keeps a run in memory and
continues it there ([sticky execution][sticky]). Replay happens when that
memory is gone: after a rollout or a crash, when the cache is full (10,000 runs
by default), or when the worker is too busy to take the task within five
seconds. That can be long after the change was tested by hand.

The script ends this run by hand:

```bash
tp workflow terminate -w clock-001 --reason "lab: broken release"
```

<!-- gate: output -->
```text
Workflow terminated
```

Termination stops the run where it is. No undo step runs, and the charge stays
with the provider. Use **cancel** to ask a run to end and clean up, and
**terminate** only when its code can no longer run.

The rules, and what to use instead in the Go SDK:

| Do not use in workflow code | Use |
|---|---|
| `time.Now`, `time.Since` | `workflow.Now` |
| `time.Sleep`, `time.After` | `workflow.Sleep`, `workflow.NewTimer` |
| `go`, channels, `select` | `workflow.Go`, workflow channels, selectors |
| `math/rand` | `workflow.SideEffect`, which records the value |
| `range` over a map that leads to commands | `workflow.DeterministicKeys` |
| network, file or database calls | an activity |
| settings that can change while a worker runs | put the value in the input |

#### 3c: the static check

`workflowcheck` reads workflow functions and reports calls that can differ
between executions. The script builds it into a tools image and runs it on the
real code and on the [package of broken examples][broken].

```bash
docker run --rm p20-08/tools:1 sh -c 'workflowcheck . && echo "workflowcheck .: no finding"'
docker run --rm p20-08/tools:1 sh -c 'workflowcheck ./broken; echo "exit=$?"' | grep -E '^/|^exit' | sed 's|^/src/||'
```

<!-- gate: output -->
```text
workflowcheck .: no finding
/src/broken/broken.go:30:6: github.com/bookstore-platform/fulfilment/broken.Clock is non-deterministic, reason: calls non-deterministic function time.Since
  time.Since is non-deterministic, reason: calls non-deterministic function time.Now
    time.Now is non-deterministic, reason: declared non-deterministic
/src/broken/broken.go:48:6: github.com/bookstore-platform/fulfilment/broken.Random is non-deterministic, reason: calls non-deterministic function math/rand.Intn
  math/rand.Intn is non-deterministic, reason: calls non-deterministic function math/rand.globalRand
    math/rand.globalRand is non-deterministic, reason: declared non-deterministic
/src/broken/broken.go:66:6: github.com/bookstore-platform/fulfilment/broken.MapOrder is non-deterministic, reason: iterates over map
exit=3
```

The clock, the random number and the map are found, each with the chain of
calls that led there. The package has a fourth mistake that is not in this
output:

```go
// RandomV2 is the same mistake with the newer package. workflowcheck v0.7.0
// does not report it, so a clean run of the check proves less than it seems.
func RandomV2(ctx workflow.Context, in Order) error {
    if randv2.IntN(10) == 0 {
        return call(start(ctx), "FraudCheck", in)
    }
    return nil
}
```

Version 0.7.0 does not list `math/rand/v2` ([its list][wfcrefs]), and its
documentation says it does not catch everything, for example a change to a
global variable. Run it in CI, and keep the replay test of step 7 as the check
that does not depend on a list.

### Step 4: timeouts and retries

An activity has more than one timeout, and each ends something different
([detecting activity failures][failures]).

| Timeout | What it limits | In the lab |
|---|---|---|
| Start-To-Close | one attempt; a retry follows | 10 s, booking 2 min |
| Heartbeat | the silence between two heartbeats of an attempt | booking 5 s |
| Schedule-To-Start | the wait in the queue for a worker | not set |
| Schedule-To-Close | all attempts together | not set |

Always set Start-To-Close. It has no default of its own, and the server does
not otherwise notice that a worker died while it held the activity.

The retry policy has no maximum number of attempts, so an outage of the
payment company is waited out. An error that will never succeed has to say so
itself:

```go
case res.StatusCode == http.StatusPaymentRequired:
    // The bank said no. Asking again gets the same answer.
    return temporal.NewNonRetryableApplicationError("card declined for "+in.Customer, errDeclined, nil)
```

#### 4a: retried and not retried

```bash
shop drive -prefix t4decl -n 1 -card declined -ship-after -1s
shop drive -prefix t4flaky -n 1 -card flaky -ship-after 8s
sleep 20
attempts t4decl-001
calls t4decl-001
attempts t4flaky-001
calls t4flaky-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
placed=1 shipped_accepted=1 shipped_unknown=0 errors=0
ReserveStock attempt=1 after=-
ChargeCard attempt=1 after=-
RefundCard attempt=1 after=-
ReleaseStock attempt=1 after=-
t4decl-001: reserve=1/1 charge=0/1 refund=0/1 release=1/1
ReserveStock attempt=1 after=-
ChargeCard attempt=3 after=charge: 503 Service Unavailable: Service Unavailable
BookShipment attempt=1 after=-
Finish attempt=1 after=-
t4flaky-001: reserve=1/1 charge=1/3 ship=1/1 finish=1/1
```

The declined card was tried once: `charge=0/1`, and the undo steps ran. The
unavailable provider was asked three times and then answered. The history does
not hold one event per retry; it shows the last attempt's number and the
failure before it. While an activity is retrying, `tp workflow describe` shows
its attempt count (step 5d).

#### 4b: no answer at all

The card `hang` makes the provider hold the first request for 30 seconds.

```bash
shop drive -prefix t4hang -n 1 -card hang -ship-after 18s
wait_done t4hang- 90
attempts t4hang-001 | grep Charge
calls t4hang-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=1 shipped_unknown=0 errors=0
no run with prefix t4hang- is open (waited 4 s)
ChargeCard attempt=2 after=activity StartToClose timeout
t4hang-001: reserve=1/1 charge=1/2 ship=1/1 finish=1/1
```

The first attempt ended at 10 seconds with `activity StartToClose timeout`, and
the second charged. The timeout gave up on the request; it could not know
whether the money had moved. Here the key would have covered it either way.

#### 4c: a long step with a heartbeat

Booking a parcel takes 20 seconds in this part. The activity reports every
second that it is alive:

```go
// BookShipment takes BookSeconds, and says every second that it is still at it.
func (a *Activities) BookShipment(ctx context.Context, in Input) error {
    for range in.BookSeconds {
        select {
        case <-ctx.Done():
            return ctx.Err()
        case <-time.After(time.Second):
        }
        if !in.NoHeartbeat && activity.IsActivity(ctx) {
            activity.RecordHeartbeat(ctx)
        }
    }
    return a.post(ctx, opShip, in)
}
```

**Predict:** both workers are killed 5 seconds into the booking. How long
until the parcel is booked?

```bash
kill_booking t4beat-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
workers killed 5 s into a 20 s booking
  Type                BookShipment
  State               Started
  Attempt             2
  LastStartedTime     6 seconds ago
parcel booked 22 s after the kill
```

The server missed the heartbeats, gave the work to a new worker as attempt 2,
and the booking finished 22 seconds after the kill. The 20 seconds of booking
are part of that.

#### 4d (deliberate): the same with no heartbeat

```bash
kill_booking t4nobeat-001 -no-heartbeat
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
workers killed 5 s into a 20 s booking
  Type                BookShipment
  State               Started
  Attempt             1
  LastStartedTime     13 seconds ago
parcel booked 136 s after the kill
```

Still attempt 1, long after its worker was gone. Only the 2 minute
Start-To-Close could end it, and the parcel was booked after 136 seconds. A
short Start-To-Close would fix this and would also cut off a slow booking that
is still working. A heartbeat separates the two: the long timeout bounds a
slow attempt, and the short one finds a dead worker.

Heartbeats are also how a cancellation reaches a running activity. An activity
that never heartbeats cannot be told to stop ([failures][failures]). The
script then reports both orders shipped:

```bash
shop drive -prefix t4beat -n 1 -ship-only -ship-after 0s
shop drive -prefix t4nobeat -n 1 -ship-only -ship-after 0s
wait_done t4 90
```

### Step 5: undo

Each undo is registered before the step that it undoes, and they run newest
first. The order of registration matters: a charge that returned an error may
still have happened. So the provider has to accept a refund for a charge that
never took place, and do nothing.

```go
// A cancelled context starts nothing new. The undo steps need one that the
// cancellation does not reach.
undoCtx := ctx
if f.Release != NoDisconnect {
    undoCtx, _ = workflow.NewDisconnectedContext(ctx)
}
for i := len(undo) - 1; i >= 0; i-- {
    if err := call(undoCtx, undo[i]); err != nil {
        return "", errors.Join(cause, err)
    }
}
return "", cause
```

#### 5a: a declined payment

```bash
shop drive -prefix u5decl -n 5 -card declined -ship-after -1s
wait_done u5decl- 60
summary u5decl-
```

<!-- gate: output -->
```text
placed=5 shipped_accepted=0 shipped_unknown=0 errors=0
no run with prefix u5decl- is open (waited 4 s)
orders=5 reserved=5 charges=0 charge_requests=5 finished=0 refunds=0 released=5
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
```

Five cards declined: no charges, and all five reservations released.

#### 5b (deliberate): cancel, with the cancelled context

A customer cancels while the parcel is being booked. The script deploys the
`no-disconnect` release, which runs the undo steps with the same context as
the rest.

```bash
cancel_case u5bad-001
```

**Predict:** the run ends as Canceled. What did the provider receive?

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
Canceled workflow
   Status   WorkflowId  Type     StartTime   
  Canceled  u5bad-001   Order  24 seconds ago
u5bad-001: reserve=1/1 charge=1/1
```

`Canceled`, and the customer is still charged with the stock still reserved. A
cancelled context starts nothing new, so the first undo activity returned at
once with a cancellation error, and the function returned without trying the
other two. This is the easiest mistake in the chapter to make,
because the run's status looks exactly like the correct one.

#### 5c: a disconnected context

```bash
cancel_case u5good-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
Canceled workflow
   Status   WorkflowId  Type     StartTime   
  Canceled  u5good-001  Order  24 seconds ago
u5good-001: reserve=1/1 charge=1/1 unship=0/1 refund=1/1 release=1/1
```

`workflow.NewDisconnectedContext` gives a context that the cancellation does
not reach. Refund and release ran. `unship=0/1` is the provider ignoring the
undo of a booking that never happened. The options that every activity gets
set `WaitForCancellation`, so the workflow does not start undoing while a step
may still be running: a step in flight finishes or stops first, and its undo
comes after it. Without that line, a cancel during the charge can send the
refund before the money has moved, and the refund finds nothing to undo. A
cancel that arrives during `Finish` is too late, and the order completes.

Test for this. The module has a test that cancels a waiting order and checks
which activities ran, and one that proves the broken form undoes nothing
([order_test.go][ordertest]). The SDK's test environment ignores
`WaitForCancellation`, so a history saved from a run that was cancelled during
the charge guards it in the replay test ([testdata/][testdata]).

#### 5d: an undo that keeps failing

An undo step cannot be given up: somebody's money is on the other side. The
refund keeps being tried, and from attempt 5 it tells a person. The alert goes
to the same provider that is failing, so every later attempt sends it again.
Its key does not change, so it takes effect once.

```go
func (a *Activities) RefundCard(ctx context.Context, in Input) error {
    err := a.post(ctx, opRefund, in)
    if err != nil && activity.IsActivity(ctx) && activity.GetInfo(ctx).Attempt >= alertAfter {
        activity.GetLogger(ctx).Error("refund keeps failing, telling a person", "order", in.ID, "error", err)
        if aerr := a.post(ctx, opAlert, in); aerr != nil {
            activity.GetLogger(ctx).Error("alert failed", "error", aerr)
        }
    }
    return err
}
```

The card `refund-fails` refuses every refund until the provider is repaired.
Nothing reports the order shipped within 5 seconds, so the undo starts.

```bash
shop drive -prefix u5ref -n 1 -card refund-fails -ship-after -1s -ship-within 5s
sleep 45
tp workflow describe -w u5ref-001 | sed -n '/Pending Activities/,$p' | grep -E 'Type|State|Attempt|LastFailure|message' | head -8
calls u5ref-001
kubectl -n $SHOP logs -l app=worker --tail=-1 | grep -m1 'telling a person' | cut -c1-200
shop get -method POST /repair
wait_done u5ref- 90
calls u5ref-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
  Type                RefundCard
  State               Scheduled
  Attempt             8
  MaximumAttempts     0
  LastFailure         {"message":"refund: 503 Service Unavailable: Service Unavailable","source":"GoSDK","applicationFailureInfo":{}}
u5ref-001: reserve=1/1 charge=1/1 ship=1/1 unship=1/1 refund=0/7 alert=1/3
time=2027-01-01T21:33:01.538Z level=ERROR msg="refund keeps failing, telling a person" Namespace=bookstore TaskQueue=fulfilment WorkerID=1@worker-86454c976c-n74rc@ ActivityID=34 ActivityType=RefundCar
no run with prefix u5ref- is open (waited 13 s)
u5ref-001: reserve=1/1 charge=1/1 ship=1/1 unship=1/1 refund=1/8 release=1/1 alert=1/3
```

At 45 seconds the refund was on attempt 8 with no maximum, the provider had
received 7 refund requests and 3 alert requests, of which one took effect, and
the log had the line for a person.
After `/repair` the next attempt succeeded, and only then was the stock
released. A later undo waits behind the one that fails. If the order of two
undo steps does not matter, run them side by side.

### Step 6: waiting

The wait for "shipped" is a signal, a timer and a possible cancellation,
whichever comes first:

```go
timerCtx, stop := workflow.WithCancel(ctx)
defer stop()
var err error
sel := workflow.NewSelector(ctx)
sel.AddReceive(workflow.GetSignalChannel(ctx, signalShipped), func(c workflow.ReceiveChannel, _ bool) {
    c.Receive(ctx, nil)
})
sel.AddFuture(workflow.NewTimer(timerCtx, within), func(f workflow.Future) {
    // A cancelled order ends the timer with the cancellation error.
    if err = f.Get(ctx, nil); err == nil {
        err = temporal.NewApplicationError("the parcel never left", errNeverSent)
    }
})
sel.Select(ctx)
return err
```

A **signal** is a message to a run. The server records it in the history even
if no worker is running or the code has not yet reached the line that waits.
A **timer** is stored by the server. While an order waits, no goroutine of
yours has to stay alive for it.

#### 6a: nothing arrives

The limit is 15 seconds instead of 72 hours.

```bash
shop drive -prefix wait -n 1 -ship-after -1s -ship-within 15s
sleep 8
history_lines wait-001 | tail -3
wait_done wait- 60
history_lines wait-001 | grep -E 'TIMER|FAILED'
calls wait-001
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
21  WORKFLOW_TASK_STARTED   
22  WORKFLOW_TASK_COMPLETED 
23  TIMER_STARTED   
no run with prefix wait- is open (waited 10 s)
23  TIMER_STARTED   
24  TIMER_FIRED 
46  WORKFLOW_EXECUTION_FAILED   
wait-001: reserve=1/1 charge=1/1 ship=1/1 unship=1/1 refund=1/1 release=1/1
```

The timer fired, the three undo steps ran, and the run ended as failed with
`NotShipped`. A run that fails after a clean undo is a normal business
outcome. Count it apart from a run whose workflow task is failing.

#### 6b: three days in a test

The SDK's test environment has its own clock and jumps over timers when no
work is left ([testing][testing]).

```go
// Three days of waiting, in a few milliseconds.
func TestShippedAfterThreeDays(t *testing.T) {
    w := newWorld(t, nil)
    w.shipAfter(72*time.Hour - time.Minute)
    if err := w.run(V1); err != nil {
        t.Fatal(err)
    }
    check(t, w.ran, "ReserveStock", "ChargeCard", "BookShipment", "Finish")
}
```

```bash
docker run --rm p20-08/tools:1 sh -c 'go test -count=1 -run "ThreeDays|NeverShipped" -v . 2>&1 | grep -E "^(---|ok|FAIL)"'
```

<!-- gate: output -->
```text
--- PASS: TestShippedAfterThreeDays (0.00s)
--- PASS: TestNeverShippedIsUndoneNewestFirst (0.00s)
ok      github.com/bookstore-platform/fulfilment    0.012s
```

Two tests that wait 72 hours of workflow time took 12 ms of yours.

### Step 7: change the code while orders are open

The business wants a fraud check between reserving and charging. Thirty orders
are past that point and waiting for the warehouse.

```bash
shop drive -prefix chg -n 30 -every 100ms -ship-after -1s
sleep 10
echo "open: $(running chg-)"
mkdir -p histories
for i in 001 002 003; do tp workflow show -w chg-$i -o json >histories/chg-$i.json; done
```

<!-- gate: output -->
```text
placed=30 shipped_accepted=0 shipped_unknown=0 errors=0
open: 30
```

The last line saves three histories from the running server. A history is the
test input for the new code.

#### 7b: the replay test, before anything is deployed

The test feeds saved histories to the workflow function and calls no activity:

```go
r := worker.NewWorkflowReplayer()
r.RegisterWorkflowWithOptions(Flow{release}.Order, workflow.RegisterOptions{Name: workflowType})
for _, f := range files {
    t.Run(filepath.Base(f), func(t *testing.T) {
        if err := r.ReplayWorkflowHistoryFromJSONFile(nil, f); err != nil {
            t.Errorf("release %s cannot continue this run: %v", release, err)
        }
    })
}
```

`release` is what lets one binary stand for "the code being merged". In your
service, register your one workflow function. `replay` in the script copies
the module, puts the fresh histories in it and runs this test in a build.

```bash
replay histories v2-unpatched
replay histories v2-patched
```

<!-- gate: output -->
```text
replay with release v2-unpatched: FAIL
release v2-unpatched cannot continue this run: [TMPRL1100] During replay, a matching Timer command was expected in history event position 23.
replay of 3 saved histories with release v2-patched: pass
```

The plain change fails and names event 23, the first place where the SDK
notices. The change itself is earlier, at event 11: the history has
`ChargeCard` there and the new code asks for `FraudCheck`. The SDK matched the
two by position and carried on, until an activity met a timer. So search
backwards from the event in the message. The patched code passes, and all of
this ran before any worker was touched.

Keep such histories in CI. Export them from a test system, choose runs that
reach different branches, and refresh them when the code moves on. The test can
only judge the paths your histories took. **Read a history before you commit
it.** It holds the inputs, the worker identities and the sticky task queue
names, and the last two contain host names. The committed files in
[testdata/][testdata] have these replaced.

#### 7c (deliberate): deploy it as it is

```bash
shop drive -prefix chg -n 30 -every 100ms -ship-only -ship-after 0s
sleep 20
echo "open: $(running chg-)"
status chg-001
tp workflow show -w chg-001 -o json | jq -r '[.events[] | select(.eventType=="EVENT_TYPE_WORKFLOW_TASK_FAILED")][0].workflowTaskFailedEventAttributes | .cause, .failure.message'
summary chg-
```

<!-- gate: output -->
```text
placed=0 shipped_accepted=30 shipped_unknown=0 errors=0
open: 30
  Status   WorkflowId  Type    StartTime  
  Running  chg-001     Order  1 minute ago
WORKFLOW_TASK_FAILED_CAUSE_NON_DETERMINISTIC_ERROR
[TMPRL1100] During replay, a matching Timer command was expected in history event position 23. However, the replayed code did not produce that. Possible causes are nondeterministic workflow definition code, or an incompatible change in the workflow definition.
orders=30 reserved=30 charges=30 charge_requests=30 finished=0 refunds=0 released=0
charged_not_finished=30 stock_held=30 charged_twice=0 alerts=0
first stuck: chg-001 chg-002 chg-003
```

Thirty signals were accepted, and thirty orders are still open, charged and
holding stock. No run failed; none can move. The error names event position
23. That is where the shifted steps run into the timer of the waiting step, not
where the code changed. Rolling back is the other way out, and was not run
here. Runs that had started on the new code would then be the broken ones.

#### 7d: the same step behind GetVersion

```go
case V2Patched:
    // A run that passed this line before the change replays as
    // DefaultVersion and skips the step.
    if workflow.GetVersion(ctx, patchFraudName, workflow.DefaultVersion, 1) == 1 {
        if err := call(ctx, a.FraudCheck); err != nil {
            return err
        }
    }
}
```

[`workflow.GetVersion`][goversioning] writes a marker into the history of a run
that passes this line with the new code. A run that passed it before the change
has no marker, so on replay it gets `DefaultVersion` and skips the step.

```bash
wait_done chg- 180
summary chg-
shop drive -prefix after -n 1 -ship-after 2s
wait_done after- 60
calls chg-001
calls after-001
```

<!-- gate: output -->
```text
no run with prefix chg- is open (waited 16 s)
orders=30 reserved=30 charges=30 charge_requests=30 finished=30 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
placed=1 shipped_accepted=1 shipped_unknown=0 errors=0
no run with prefix after- is open (waited 3 s)
chg-001: reserve=1/1 charge=1/1 ship=1/1 finish=1/1
after-001: reserve=1/1 fraud=1/1 charge=1/1 ship=1/1 finish=1/1
```

The 30 stuck orders finished without a fraud check, which is what they were
promised, and the new order `after-001` had one. Nothing was charged twice.

A patch stays in the code until no open run, and no closed run you still need
to replay, is older than it. Then raise the minimum version to 1 and delete
the old branch, but keep the `GetVersion` call. Several patches in
one function get hard to read, which is the reason for the next part.

#### 7e: Worker Versioning

With [Worker Versioning][versioning], the server knows which build of your
worker each run belongs to. A **pinned** run finishes on the build that started
it. Old and new workers run side by side, and new runs go to the build you make
current. No patch is needed for a pinned run. The project recommends Worker
Versioning as the default way to ship workflow changes, with patching as the
fallback where you cannot run two versions at once. It is generally available
since March 2026 ([announcement][vga]) and needs server 1.29.1 and Go SDK
1.35.0 or newer.

```go
if buildID != "" {
    // Pinned: a run finishes on the build it started on, so old and new
    // workers run side by side until the old runs are done.
    opts.DeploymentOptions = worker.DeploymentOptions{
        UseVersioning:             true,
        Version:                   worker.WorkerDeploymentVersion{DeploymentName: "fulfilment", BuildID: buildID},
        DefaultVersioningBehavior: workflow.VersioningBehaviorPinned,
    }
}
```

The script runs one worker of build `v1`, makes it current, and places 10
orders. It then starts build `v2`, which runs the **unpatched** new code.

```bash
shop drive -task-queue versioned -prefix pin -n 10 -every 100ms -ship-after -1s
```

<!-- gate: output -->
```text
placed=10 shipped_accepted=0 shipped_unknown=0 errors=0
```

```bash
current v2
sleep 5
shop drive -task-queue versioned -prefix newv -n 10 -every 100ms -ship-after 2s
shop drive -task-queue versioned -prefix pin -n 10 -every 100ms -ship-only -ship-after 0s
wait_done pin- 90
wait_done newv- 90
calls pin-001
calls newv-001
tp worker deployment describe --name fulfilment | sed -n '/Version Summaries/,$p'
```

<!-- gate: output -->
```text
Successfully set the current worker deployment version
placed=10 shipped_accepted=10 shipped_unknown=0 errors=0
placed=0 shipped_accepted=10 shipped_unknown=0 errors=0
no run with prefix pin- is open (waited 3 s)
no run with prefix newv- is open (waited 0 s)
pin-001: reserve=1/1 charge=1/1 ship=1/1 finish=1/1
newv-001: reserve=1/1 fraud=1/1 charge=1/1 ship=1/1 finish=1/1
Version Summaries:
  DeploymentName  BuildID  DrainageStatus    CreateTime  
  fulfilment      v2       unspecified     14 seconds ago
  fulfilment      v1       draining        16 seconds ago
```

`pin-001`, started on `v1`, finished without a fraud check. `newv-001` had
one. The same code that stranded 30 orders in 7c was safe here, because no run
of `v1` ever replayed on it. `v1` shows `draining`: keep its workers until it
has drained, then delete them. Pinning needs one worker Deployment per release
until that release has drained, so with orders that wait up to 72 hours, three
releases within three days mean up to four Deployments.

Pinning is not the only behaviour. For runs that span several releases and do
not use continue-as-new, which an order open for days may well do, the
project's decision guide recommends **Auto-Upgrade**: runs move to the new
build, and changes still need patches. It also says not to pin with blue-green
deployments ([Worker Versioning][versioning]). The older Build ID versioning
APIs are planned for removal in server 1.34 ([release notes][rel]); do not
start with them.

### Step 8: running it

#### 8a: rollouts under load

```bash
(shop drive -prefix roll -n 60 -every 500ms -ship-after 3s -book-seconds 2 >drive.out) & d=$!
for i in 1 2; do sleep 8; kubectl -n $SHOP rollout restart deploy/worker; rolled worker; done
wait $d; cat drive.out
wait_done roll- 180
summary roll-
```

<!-- gate: output -->
```text
deployment.apps/worker restarted
deployment.apps/worker restarted
placed=60 shipped_accepted=60 shipped_unknown=0 errors=0
no run with prefix roll- is open (waited 3 s)
orders=60 reserved=60 charges=60 charge_requests=60 finished=60 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
```

Two rollouts during 60 orders: 60 charge requests for 60 charges, so no
charge was even sent twice. On SIGTERM the worker stops taking tasks and waits
up to 15 seconds for the ones in hand, inside a grace period of 30 seconds. An
activity longer than that is cut off and retried, which is the case of 4c.

#### 8b: the server is gone for a minute

The script starts 10 orders that wait, one with a 20 second limit, and 5 that
are in flight, then removes the server.

```bash
shop drive -prefix down -n 10 -every 100ms -ship-after -1s
shop drive -prefix downtimer -n 1 -ship-after -1s -ship-within 20s
(shop drive -prefix during -n 5 -every 200ms -ship-after 2s -book-seconds 1 >drive.out) & d=$!
sleep 1
kubectl -n $TNS scale deploy/temporal --replicas=0
kubectl -n $TNS wait --for=delete pod -l app=temporal --timeout=90s
sleep 60
echo "-- one start while there is no server:"
tp workflow start --type Order --task-queue fulfilment -w nobody-001 --command-timeout 10s 2>&1 | grep -o 'Nothing is listening at [a-z0-9:.-]*'
calls downtimer-001
kubectl -n $TNS scale deploy/temporal --replicas=1
rolled temporal $TNS
t=$SECONDS; wait_for 90 tp operator cluster health; echo "healthy $((SECONDS - t)) s after the Pod was ready"
wait $d; cat drive.out
shop drive -prefix down -n 10 -every 100ms -ship-only -ship-after 0s
wait_done down 180
wait_done during- 180
summary down-
calls downtimer-001
summary during-
```

<!-- gate: output -->
```text
deployment.apps/temporal scaled
pod/temporal-6479cbdcd-h2wf6 condition met
-- one start while there is no server:
Nothing is listening at temporal:7233
downtimer-001: reserve=1/1 charge=1/1 ship=1/1
```

While the server was away, nothing new could start. The caller got "nothing is
listening", so the shop must keep the order and try again. Then:

<!-- gate: output -->
```text
healthy 1 s after the Pod was ready
placed=5 shipped_accepted=5 shipped_unknown=0 errors=0
placed=0 shipped_accepted=10 shipped_unknown=0 errors=0
no run with prefix down is open (waited 25 s)
no run with prefix during- is open (waited 0 s)
orders=10 reserved=10 charges=10 charge_requests=10 finished=10 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
downtimer-001: reserve=1/1 charge=1/1 ship=1/2 unship=1/1 refund=1/1 release=1/1
orders=5 reserved=5 charges=5 charge_requests=7 finished=5 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
```

Everything that had been accepted was still there. The 10 waiting orders
finished. For the 5 in flight, there were 7 charge requests for 5 charges: two
charge requests were repeats, and the key absorbed them. `downtimer-001` was
never reported shipped, so its timer ran out and it was undone; `ship=1/2`
shows its booking was also asked for twice.

A healthy server is not the end of the outage. The waiting orders needed
another 25 seconds here, and the first order after the restarts of 8f, the one
in step 9a, took 60 seconds (53 to 60 in five runs of the lab). The lab did not
find out why.

An engine is one more thing that stops new work when it is down. Your order
endpoint needs an answer for that: refuse, or store and start later, for
example through the outbox of [13.06][c1306].

#### 8c: the backlog

With no worker, orders are accepted and wait in the task queue.

```bash
kubectl -n $SHOP scale deploy/worker --replicas=0
kubectl -n $SHOP wait --for=delete pod -l app=worker --timeout=90s
shop drive -prefix back -n 30 -every 100ms -ship-after -1s
sleep 30
tp task-queue describe -t fulfilment
```

<!-- gate: output -->
```text
placed=30 shipped_accepted=0 shipped_unknown=0 errors=0
Task Queue Statistics:
    BuildID    TaskQueueType  ApproximateBacklogCount  ApproximateBacklogAge  BacklogIncreaseRate  TasksAddRate  TasksDispatchRate
  UNVERSIONED  workflow                            30  33.140722436s                   0.45191917    0.45191917                  0
  UNVERSIONED  activity                             0  0s                                       0             0                  0
```

`ApproximateBacklogCount` is 30 and the oldest task is about 33 seconds old.
Only the workflow queue has a backlog, because no code has run to schedule an
activity yet. After two workers came back:

```bash
tp task-queue describe -t fulfilment | grep -A3 'Task Queue Statistics'
```

<!-- gate: output -->
```text
Task Queue Statistics:
    BuildID    TaskQueueType  ApproximateBacklogCount  ApproximateBacklogAge  BacklogIncreaseRate  TasksAddRate  TasksDispatchRate
  UNVERSIONED  activity                             0  0s                                       0             0                  0
  UNVERSIONED  workflow                             0  0s                             -0.95068467             0         0.95068467
```

Both queues are back to 0.

The age is the better alert, since a busy queue can be long and quick. The
server exports `approximate_backlog_count` and `approximate_backlog_age_seconds`
as metrics ([source][metricdefs]). Scaling workers on them is cited, not run.

#### 8d: retention and history size

```bash
tp operator namespace describe -n bookstore | grep -i retention
```

<!-- gate: output -->
```text
  Config.WorkflowExecutionRetentionTtl  72h0m0s
```

After 72 hours a closed run and its history are deleted ([server][server]).
It is not your record of the order. Write what the business must keep into the
business's own database, from an activity.

A history also has a hard limit: 51,200 events or 50 MB, with a warning from
10,240 events or 10 MB ([limits][limits]). One order in this lab reaches a few
dozen events. A workflow that loops for ever, such as one per customer, must
end itself and start again with fresh history, which is called
[continue-as-new][can].

#### 8e (deliberate): restore an old backup

Two orders are started with no worker running, so nothing has been reserved or
charged, and both databases are dumped. Then the orders run to the end. The
provider then drops the keys of `rest-002`, as a real one does after some
hours, and the dumps are restored.

```bash
kubectl -n $SHOP scale deploy/worker --replicas=0
kubectl -n $SHOP wait --for=delete pod -l app=worker --timeout=90s
shop drive -prefix rest -n 2 -ship-after -1s
for db in temporal temporal_visibility; do kubectl -n $TNS exec deploy/postgres -- pg_dump -U temporal -Fc -f /tmp/$db.dump $db; done
echo "backup taken: both orders started, nothing reserved or charged"
kubectl -n $SHOP scale deploy/worker --replicas=2; rolled worker
shop drive -prefix rest -n 2 -ship-only -ship-after 3s
wait_done rest- 90
summary rest-
```

<!-- gate: output -->
```text
placed=2 shipped_accepted=0 shipped_unknown=0 errors=0
backup taken: both orders started, nothing reserved or charged
deployment.apps/worker scaled
placed=0 shipped_accepted=2 shipped_unknown=0 errors=0
no run with prefix rest- is open (waited 3 s)
orders=2 reserved=2 charges=2 charge_requests=2 finished=2 refunds=0 released=0
charged_not_finished=0 stock_held=0 charged_twice=0 alerts=0
```

```bash
shop get -method POST /forget/rest-002
kubectl -n $TNS scale deploy/temporal --replicas=0
kubectl -n $TNS wait --for=delete pod -l app=temporal --timeout=90s
for db in temporal temporal_visibility; do
  kubectl -n $TNS exec deploy/postgres -- sh -c "dropdb -U temporal --force $db && createdb -U temporal $db && pg_restore -U temporal -d $db /tmp/$db.dump"
done
kubectl -n $TNS scale deploy/temporal --replicas=1; rolled temporal $TNS
wait_for 90 tp operator cluster health; sleep 30
echo "the server believes these are open: $(running rest-)"
shop drive -prefix rest -n 2 -ship-only -ship-after 0s
wait_done rest- 120
calls rest-001
calls rest-002
```

<!-- gate: output -->
```text
the server believes these are open: 2
placed=0 shipped_accepted=2 shipped_unknown=0 errors=0
no run with prefix rest- is open (waited 29 s)
rest-001: reserve=1/2 charge=1/2 ship=1/2 finish=1/2
rest-002: reserve=2/2 charge=2/2 ship=2/2 finish=2/2
```

The server went back in time and believes both orders are open, so it ran them
again. `rest-001` was asked twice and charged once: the key held. `rest-002`
was reserved, charged, shipped and finished twice.

A restore of the engine's database is a replay of everything after the backup
against a world that did not go back. Use point-in-time recovery to lose as
little as possible ([08.07][c0807]), keep the restored server's workers
stopped, and compare the open runs with the provider's records before you
start them.

#### 8f (deliberate): the shard count

A **history shard** is one part of the server's work; each run belongs to one.

```bash
kubectl -n $TNS set env deploy/temporal NUM_HISTORY_SHARDS=8
rolled temporal $TNS
wait_for 90 tp operator cluster health
kubectl -n $TNS logs deploy/temporal | grep -m1 numHistoryShards | jq -c 'del(.ts, .component, ."logging-call-at")'
sql 'select count(*) as shards, min(shard_id), max(shard_id) from shards'
```

<!-- gate: output -->
```text
deployment.apps/temporal env updated
{"level":"warn","msg":"Supplied configuration key/value mismatches persisted cluster metadata. Continuing with the persisted value as this value cannot be changed once initialized.","key":"persistence.numHistoryShards","ignored-value":8,"value":4}
4|1|4
```

The server warned, ignored the new value and kept 4. The number is fixed for
the life of the cluster ([server][server]). Four is the image's default and is
right for a lab only; decide it before the first production run, and plan
capacity tests around it.

### Step 9: what the history holds

Every input, result and failure is stored, so that a run can be replayed. The
order in this lab carries a customer's name, and the declined-card error quotes
it. The card is declined here to make that error appear.

```bash
shop drive -prefix pii -n 1 -customer "Grace Hopper" -card declined -ship-after -1s
wait_done pii- 180
echo "history rows holding the name: $(name_rows 'Grace Hopper')"
ui_history pii-001 | grep -o 'card declined for [A-Za-z ]*' | head -1
ui_history pii-001 | jq -r "$INPUT"
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
no run with prefix pii- is open (waited 60 s)
history rows holding the name: 7
card declined for Grace Hopper
{"ID":"pii-001","Customer":"Grace Hopper","Card":"declined","BookSeconds":1,"NoHeartbeat":false,"ShipWithin":0,"Placed":"2027-01-01T21:41:53.74559518Z"}
```

The name is in 7 rows of the server's history table, and the UI's API returns
the error text and the whole input to a plain `wget` from the operator Pod, with
no credential. Anybody with the database, a backup of it, or the UI reads it.

The fix is a **payload codec**: code in your clients and workers that encodes
every payload before it leaves the process ([payload codec][codecdoc]). The
server stores bytes. The lab's codec is AES-256-GCM, with the key from a Secret
mounted read-only into the client and the workers only.

```go
// withCodec turns encryption on when a key file is mounted. Failure messages and
// stack traces are not payloads, so the failure converter has to be told too.
func withCodec(o client.Options, keyFile string) (client.Options, error) {
    if keyFile == "" {
        return o, nil
    }
    key, err := os.ReadFile(keyFile)
    if err != nil {
        return o, err
    }
    c, err := newCodec(key)
    if err != nil {
        return o, err
    }
    o.DataConverter = converter.NewCodecDataConverter(converter.GetDefaultDataConverter(), c)
    o.FailureConverter = temporal.NewDefaultFailureConverter(temporal.DefaultFailureConverterOptions{
        DataConverter:          o.DataConverter,
        EncodeCommonAttributes: true,
    })
    return o, nil
}
```

`EncodeCommonAttributes` is the part that is easy to miss. Failure messages and
stack traces are not payloads, and are not encoded without it
([failure converter][failconv]).

```bash
shop drive -prefix enc -n 1 -customer "Katherine Johnson" -card declined -ship-after -1s
wait_done enc- 60
echo "history rows holding the name: $(name_rows 'Katherine Johnson')"
ui_history enc-001 | jq -r "$INPUT" | grep -a -c 'Katherine'
ui_history enc-001 | jq -c '.history.events[0].workflowExecutionStartedEventAttributes.input.payloads[0]' | cut -c1-120
echo "-- still readable:"
tp workflow describe -w enc-001 | grep -E 'WorkflowId|Type|TaskQueue|Status|Failure|Message' | head -8
history_lines enc-001 | grep ACTIVITY_TASK_SCHEDULED
```

<!-- gate: output -->
```text
placed=1 shipped_accepted=0 shipped_unknown=0 errors=0
no run with prefix enc- is open (waited 3 s)
history rows holding the name: 0
0
{"metadata":{"encoding":"YmluYXJ5L2VuY3J5cHRlZA=="},"data":"K5EPrXK2J1If04EsmoaMmslpcHJ0XFuSdLdv6vsz84XWraSqu0Xxo9kiMjMp
-- still readable:
  WorkflowId            enc-001
  Type                  Order
  TaskQueue             fulfilment
  RootWorkflowId        enc-001
  Status   FAILED
  Failure  
    Message: Encoded failure
        Message: Encoded failure
5   ACTIVITY_TASK_SCHEDULED ReserveStock
11  ACTIVITY_TASK_SCHEDULED ChargeCard
17  ACTIVITY_TASK_SCHEDULED RefundCard
23  ACTIVITY_TASK_SCHEDULED ReleaseStock
```

The name is in no history row, the UI shows ciphertext, and the failure reads
`Encoded failure`. The operator has lost something real: the inputs, results
and error messages. Still readable are the workflow ID, type, task queue,
status, and the names of the activities. So put no personal data in a workflow
ID, and treat search attributes the same way, since the codec does not cover
them ([data converters][converters]).

The codec does not reach your own logs. The SDK logs a failed activity with its
error text, so the declined-card message still puts the name into the worker
Pod's log. Keep personal data out of error messages.

To give operators the clear text again, a [codec server][dataenc] decodes for
the UI and CLI on request. It can read everything, so it needs authentication
and authorisation of its own. It was not run here. The codec in this program
also has one key and no key ID, so the key cannot be rotated: a real one
records which key sealed each payload, and keeps old keys as long as any
history needs them. Payloads without the codec's marker pass through, so runs
started before the codec was turned on still replay.

### Step 10: who can reach the server

A self-hosted server lets everybody in by default. The default authorizer
allows every call ([source][noop]), and 1.33.0 warns if you start it without
saying that you accept that ([source][mainsrc]).

#### 10a (deliberate): a stranger

A Pod in another namespace holds only the CLI and the server's address.

```bash
shop drive -prefix sec -n 2 -ship-after -1s
sleep 5
stranger() { kubectl -n $OTHER exec deploy/stranger -- temporal "$@"; }
stranger workflow list --query "WorkflowId STARTS_WITH 'sec-'"
stranger workflow signal -w sec-001 --name shipped
stranger workflow terminate -w sec-002 --reason "not mine"
sleep 5
calls sec-001
status sec-002
calls sec-002
```

<!-- gate: output -->
```text
placed=2 shipped_accepted=0 shipped_unknown=0 errors=0
  Status   WorkflowId  Type     StartTime  
  Running  sec-002     Order  5 seconds ago
  Running  sec-001     Order  6 seconds ago
Signal workflow succeeded
Workflow terminated
sec-001: reserve=1/1 charge=1/1 ship=1/1 finish=1/1
    Status    WorkflowId  Type     StartTime   
  Terminated  sec-002     Order  11 seconds ago
sec-002: reserve=1/1 charge=1/1 ship=1/1
```

It listed the orders. It sent `shipped` to `sec-001`, so the order finished
although no warehouse had sent anything. And it
terminated `sec-002`, which left the stock reserved and the card charged. No
credential was asked for.

#### 10b: the NetworkPolicy

The server's namespace gets a default deny in both directions and then only
what is used: DNS; the program's client and worker Pods and the operator Pods
to port 7233; the server and the schema Job to the database. A connection needs
a rule at both ends, so the database has a rule for what may come in and the
server and the Job each have one for what may go out.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p20-08-temporal}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: dns, namespace: p20-08-temporal}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: server, namespace: p20-08-temporal}
spec:
  podSelector:
    matchLabels: {app: temporal}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p20-08-shop}
          podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [worker, client]}
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [admin, ui]}
      ports: [{port: 7233}]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: postgres}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: database, namespace: p20-08-temporal}
spec:
  podSelector:
    matchLabels: {app: postgres}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchExpressions:
              - {key: app, operator: In, values: [temporal, schema]}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: schema, namespace: p20-08-temporal}
spec:
  podSelector:
    matchLabels: {app: schema}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: postgres}
      ports: [{port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: operators, namespace: p20-08-temporal}
spec:
  podSelector:
    matchExpressions:
      - {key: app, operator: In, values: [admin, ui]}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: temporal}
      ports: [{port: 7233}]
```

A Deployment per release, as in 7e, has its own `app` value (`worker-v1`,
`worker-v2`), so this rule does not admit it. Give the workers of every release
one label that no other Pod has, for example `role: worker`, and add a `from`
entry that selects it, with the same `namespaceSelector`. The lab's
`part-of: fulfilment` will not do, because the provider carries it too.

```bash
kubectl apply -f policy.yaml
sleep 5
stranger workflow list --command-timeout 10s 2>&1 | tail -3
kubectl -n $SHOP exec deploy/client -- fulfilment drive -prefix closed -n 1 -ship-after 2s
wait_done closed- 90
calls closed-001
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/dns created
networkpolicy.networking.k8s.io/server created
networkpolicy.networking.k8s.io/database created
networkpolicy.networking.k8s.io/schema created
networkpolicy.networking.k8s.io/operators created
    ✓ DNS resolved (1 address)
    ? TCP check inconclusive: diagnosis deadline reached
command terminated with exit code 1
placed=1 shipped_accepted=1 shipped_unknown=0 errors=0
no run with prefix closed- is open (waited 4 s)
closed-001: reserve=1/1 charge=1/1 ship=1/1 finish=1/1
```

The stranger's call now fails: the name resolves, and the connection gets no
answer. The shop's own order still finishes.

Know what this control is. It decides by namespace and Pod label, not by who is
asking. Anyone who can create a Pod labelled `app: worker` in `p20-08-shop`
gets full access again and can mount the codec key, and every allowed Pod may do
everything: start, signal, cancel, terminate, read every history. Anyone who may
`exec` into the operator Pod has the same. The shop's namespace has had its own default deny since the
set-up, with allows for DNS, the server, the provider and step 1's service, as
in [02.06][c0206]. Those policies are in the [script][script]. They do not help
here: the stranger is stopped at the server's end.

#### 10c: the upgrade path under the policy

The schema Job of the set-up ran before any policy existed. `upgrade.yaml` is
the same Job with only its `update-schema` command, which is what a server
upgrade runs first.

```bash
kubectl apply -f upgrade.yaml
kubectl -n $TNS wait --for=condition=complete job/schema-upgrade --timeout=120s
```

<!-- gate: output -->
```text
job.batch/schema-upgrade created
job.batch/schema-upgrade condition met
```

The Job reached PostgreSQL and finished with the policies in place.

For identity, the server supports mTLS between clients and itself, and a
`ClaimMapper` with an `Authorizer` that decides per call and per Temporal
namespace ([security][secdoc]). Neither was run here. Do not expose a
self-hosted server without them.

The worker's own rights are small already. It opens one connection to the
server and calls the provider, listens on no port, has no ServiceAccount token
and is not given the database password.

### Step 11: the checks of "Rebuild it"

The exercise at the end of the chapter comes with acceptance checks. The lab
runs them on the shipped stub and on the answer.

```bash
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
```

<!-- gate: output -->
```text
FAIL: TestReturnParcelOnDay29IsRefundedOnce
FAIL: TestReturnNoParcelClosesAfter30Days
FAIL: TestReturnParcelOnDay31IsTooLate
FAIL: TestReturnRefundThatFails8TimesIsStillMade
# ...
FAIL
exit=1
PASS: TestReturnParcelOnDay29IsRefundedOnce
PASS: TestReturnNoParcelClosesAfter30Days
PASS: TestReturnParcelOnDay31IsTooLate
PASS: TestReturnRefundThatFails8TimesIsStillMade
PASS
exit=0
```

### Cited, not run

- mTLS, a `ClaimMapper` and an `Authorizer` ([security][secdoc]).
- A codec server for the UI and CLI ([data encryption][dataenc]).
- History limits and continue-as-new ([limits][limits], [continue-as-new][can]).
- The deletion of a run when retention ends; only the 72 h setting was read
  back ([server][server]).
- Schedule-To-Start and Schedule-To-Close timeouts ([failures][failures]).
- Alerting on the server's Prometheus metrics, and autoscaling workers on the
  backlog ([worker performance][workerperf]). The lab read the backlog from the
  CLI.
- A server split into its roles with several replicas, or the Helm chart
  ([server][server]).
- [Restate][restate] records each step in a durable runtime and resumes from
  the record. [DBOS][dbos] is a library that checkpoints workflows and steps to
  PostgreSQL.

## How it works under the hood

**Commands and events.** One turn of workflow code ends with a list of
commands: schedule this activity, start that timer, complete the run. The
server turns each into events in the same history. Replay is a comparison: the
commands the code produces now must match the ones the history says it produced
then. That is why a new log line is harmless and a new activity is not.

**Task queues.** A queue has no address. A worker long-polls it over its own
outbound connection, so workers need no Service and can be anywhere that
reaches the server. Workflow tasks and activity tasks are counted separately,
as step 8c showed. Every worker on a queue must be able to run what is on it,
or be kept apart by versioning.

**The cache.** A worker keeps recent runs in memory and receives only new
events for them, through a queue of its own, the sticky queue
([sticky execution][sticky]). When that worker is gone, another one gets the
whole history and replays. A long history therefore costs time exactly when
you are recovering.

**Where the state is.** The server's processes keep no state that matters. The
histories, the queues and the timers are in PostgreSQL. Step 8b restarted the
server and lost nothing it had accepted; step 8e changed the database and
changed the past.

## Choose: four ways to run the same order

| | State column and queue ([20.07][c2007]) | Outbox and events ([13.06][c1306]) | Controller ([11.17][c1117]) | Workflow engine |
|---|---|---|---|---|
| You run | database, broker, consumers | database, broker, change capture, consumers | the API server, your controller | an engine and its database, workers |
| The next step lives in | your transition code | whichever service reacts | desired against actual state | one function |
| Waiting days | a sweeper for due rows | a scheduler you add | requeue and a stored deadline | a timer |
| Undo | written into each transition | compensating events | a finalizer, for deletion | written once, in the function |
| Changing it | migrate the rows in flight | event versions | converge old objects | patches or pinned builds |
| Hard part | finding what is stuck | seeing the whole process | ordered one-time steps | determinism, and one more system |

Use an engine when a process has several steps with side effects, waits for
people or other companies, must undo, and somebody has to answer "where is
order 4711". Internal platform work fits well, such as provisioning that takes
an hour and must clean up after itself; the Thoughtworks Technology Radar puts
Temporal in Trial and calls it compelling for developer platforms and control
planes ([radar][radar]).

Do not use one when:

- one database transaction covers the work
- one event leads to one idempotent effect; a consumer is enough
- the goal is "make the world match this object", repeated for ever; that is a
  controller
- nobody will run the engine, its database, its upgrades and its backups
- the path is hot and every millisecond counts; each step is recorded before
  the next one starts

## Production notes

> **In production:** Alert on workflow tasks that fail, on the age of the
> backlog and on activities with a high attempt count. A stuck run does not
> fail by itself.

> **In production:** Run the replay test on every change to workflow code, and
> deploy workers with versioning or with patches. Never with neither.

> **In production:** Give every activity that moves money or goods a key that
> is stable across attempts and runs, and reconcile with the provider daily.
> Keys expire.

> **In production:** Back up both databases with point-in-time recovery, and
> write the restore steps down, including who stops the workers and who
> compares the records ([08.07][c0807]).

> **In production:** Turn on mTLS and an authorizer, encrypt payloads before
> the first real customer, and choose the shard count before the first run.
> Read the release notes before each upgrade and move the schema first.

## Quick Reference

Placeholders, not captured output. A real server needs TLS and an authorizer,
so every command carries the client's certificate.

```bash
# add to every command below
#   --address <frontend:7233> --namespace <namespace>
#   --tls-ca-path <ca.crt> --tls-cert-path <client.crt>
#   --tls-key-path <client.key>
temporal workflow list --query "ExecutionStatus='Running'"
temporal workflow describe -w <workflow-id>   # pending activities, attempts
temporal workflow show -w <workflow-id>       # the history
temporal workflow signal -w <workflow-id> --name <signal>
temporal workflow cancel -w <workflow-id>     # ends with clean-up
temporal workflow terminate -w <workflow-id> --reason "<why>"   # no clean-up
temporal task-queue describe -t <task-queue>  # pollers and backlog
temporal worker deployment set-current-version \
  --deployment-name <name> --build-id <build>
```

Checklist:

- [ ] Workflow code has no clock, randomness, goroutine, map order or I/O.
- [ ] Each activity has a Start-To-Close timeout; long ones heartbeat.
- [ ] Errors that cannot succeed are marked non-retryable.
- [ ] Each side effect has a stable idempotency key.
- [ ] Undo steps use a disconnected context and accept "nothing to undo".
- [ ] A replay test runs in CI on histories with identities removed.
- [ ] The server is reachable only with mTLS and an authorizer, behind a
      default-deny NetworkPolicy.
- [ ] Payloads and failure messages are encrypted.

## Test your understanding

1. A worker is killed right after the payment company accepted a charge. What
   does the engine do, and what makes the result correct?

    <details><summary>Show answer</summary>

    It has no record of completion, so after the timeout it runs the activity
    again. The payment company recognises the idempotency key and does not
    charge twice.

    </details>

2. A change adds one activity in the middle of a workflow. Unit tests pass.
   What happens to open runs, and what would have caught it?

    <details><summary>Show answer</summary>

    A run already past that point fails its workflow task on replay and stays
    open. A replay test with a history of such a run fails before the deploy.

    </details>

3. An order is cancelled, shows `Canceled`, and the customer was not refunded.
   Where is the bug?

    <details><summary>Show answer</summary>

    The undo activities were started with the cancelled context, so none
    started. Use a disconnected context.

    </details>

4. An activity takes between 1 second and 10 minutes. How do you find a dead
   worker in seconds without cutting off a slow attempt?

    <details><summary>Show answer</summary>

    A Start-To-Close timeout above 10 minutes, a short heartbeat timeout, and
    an activity that heartbeats.

    </details>

5. The server has a NetworkPolicy and a payload codec. Name two things an
   attacker with a Pod that carries the worker's labels can still do.

    <details><summary>Show answer</summary>

    Terminate, cancel or signal any run, and read workflow IDs, types, activity
    names and timings. The codec hides payloads; it gives no authorisation.
    Whoever can create that Pod in `p20-08-shop` can also mount the `codec-key`
    Secret and read the payloads. The codec protects against someone who has
    only the database, a backup or the UI.

    </details>

## Further reading

- [Workflows][wf] and [activities][actdef]: replay and at-least-once execution.
- [Detecting activity failures][failures]: the four timeouts and heartbeats.
- [Worker Versioning][versioning] and [patching in Go][goversioning].
- [Self-hosted security][secdoc] and [data encryption][dataenc].

## Rebuild it

A customer has 30 days to send a parcel back. Write `Return` in a copy of
[`returns.go`][returns], which ships as a stub. Acceptance checks:

- the signal `returned` on day 29 refunds once and answers `refunded`
- with no parcel in 30 days it answers `closed` and refunds nothing
- a parcel on day 31 is too late
- a refund that fails 8 times is still made

The checks need Docker and no cluster: the test environment skips the 30 days.
From the repository root:

```bash
mkdir -p ~/rebuild-20-08
cp full-guide/examples/services/fulfilment/returns.go ~/rebuild-20-08/
bash full-guide/examples/services/fulfilment/rebuild/check.sh ~/rebuild-20-08
```

In the recorded run the stub failed and the answer passed (step 11). The answer
is base64 encoded under `rebuild/answer/`, so that you do not read it by
accident.

[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0101]: ../01-core-workloads/01-pods.md
[c0206]: ../02-networking/06-network-policies.md
[c0504]: ../05-security/04-secrets-and-cluster-hardening.md
[c0807]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md
[c1117]: ../11-advanced-production-patterns/17-controllers-for-external-systems.md
[c1119]: ../11-advanced-production-patterns/19-a-node-repair-controller.md
[c1207]: ../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md
[c1306]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[c1507]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[c2002]: 02-writes-that-stay-correct.md
[c2007]: 07-running-a-message-pipeline-from-the-consumer-side.md
[testsuite]: https://github.com/temporalio/sdk-go/blob/v1.53.0/internal/internal_workflow_testsuite.go
[script]: ../examples/security-lab/labs/20-08.sh
[transcript]: ../examples/security-lab/evidence/20-08.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/53201414419
[src]: ../examples/services/fulfilment/
[dockerfile]: ../examples/services/fulfilment/Dockerfile
[broken]: ../examples/services/fulfilment/broken/broken.go
[ordertest]: ../examples/services/fulfilment/order_test.go
[testdata]: ../examples/services/fulfilment/testdata/
[returns]: ../examples/services/fulfilment/returns.go
[rel]: https://github.com/temporalio/temporal/releases/tag/v1.33.0
[sdk]: https://github.com/temporalio/sdk-go/releases/tag/v1.53.0
[wfc]: https://github.com/temporalio/sdk-go/tree/v1.53.0/contrib/tools/workflowcheck
[wfcrefs]: https://github.com/temporalio/sdk-go/blob/v1.53.0/contrib/tools/workflowcheck/determinism/ident_refs.go
[dockerbuilds]: https://github.com/temporalio/docker-builds/blob/main/README.md
[startdev]: https://docs.temporal.io/cli/server
[wf]: https://docs.temporal.io/workflows
[actdef]: https://docs.temporal.io/activity-definition
[wfid]: https://docs.temporal.io/workflow-execution/workflowid-runid
[sticky]: https://docs.temporal.io/sticky-execution
[failures]: https://docs.temporal.io/encyclopedia/detecting-activity-failures
[testing]: https://docs.temporal.io/develop/go/best-practices/testing-suite
[goversioning]: https://docs.temporal.io/develop/go/workflows/versioning
[versioning]: https://docs.temporal.io/production-deployment/worker-deployments/worker-versioning
[metricdefs]: https://github.com/temporalio/temporal/blob/v1.33.0/common/metrics/metric_defs.go
[workerperf]: https://docs.temporal.io/develop/worker-performance
[server]: https://docs.temporal.io/temporal-service/temporal-server
[limits]: https://docs.temporal.io/workflow-execution/limits
[can]: https://docs.temporal.io/workflow-execution/continue-as-new
[codecdoc]: https://docs.temporal.io/payload-codec
[failconv]: https://docs.temporal.io/failure-converter
[converters]: https://docs.temporal.io/default-custom-data-converters
[vga]: https://temporal.io/blog/ga-worker-versioning-public-preview-upgrade-on-continue-as-new
[dataenc]: https://docs.temporal.io/production-deployment/data-encryption
[noop]: https://github.com/temporalio/temporal/blob/v1.33.0/common/authorization/noop_authorizer.go
[mainsrc]: https://github.com/temporalio/temporal/blob/v1.33.0/cmd/server/main.go
[secdoc]: https://docs.temporal.io/self-hosted-guide/security
[stripe]: https://docs.stripe.com/api/idempotent_requests
[radar]: https://www.thoughtworks.com/radar/platforms/temporal
[restate]: https://docs.restate.dev/
[dbos]: https://docs.dbos.dev/architecture
