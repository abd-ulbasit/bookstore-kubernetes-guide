# 07: Jobs and CronJobs

> Run-to-**completion** workloads: `Job` (completions, parallelism,
> backoffLimit, activeDeadlineSeconds, indexed Jobs, TTL cleanup, and the
> failure rules `podFailurePolicy`, `backoffLimitPerIndex` and
> `successPolicy`) and
> `CronJob` (schedule, concurrencyPolicy, startingDeadlineSeconds, history
> limits, time zone). Applied with the Bookstore's DB-migration Job and a
> nightly cleanup CronJob. Both run under a dedicated ServiceAccount with no
> API token and the full baseline.

**Estimated time:** ~20 min read · ~35 min hands-on, including a ten-minute wait

**Prerequisites:** [01.01](01-pods.md): the Pod a Job creates, and the baseline · [01.03](03-resources-and-qos.md): bounding a batch workload's resources · [01.05](05-statefulsets.md): the Postgres the migration writes to

**You'll know after this:**

- configure `completions`, `parallelism`, and `backoffLimit` for a Job
- give a batch Job a ServiceAccount with no rights and no token
- set `activeDeadlineSeconds` and `ttlSecondsAfterFinished` so runs are bounded
  and cleaned up
- write a CronJob with the right `concurrencyPolicy` and time zone
- choose failure rules so that a drain or a fatal exit code does not spend the
  retry budget
- apply a migration Job and a nightly cleanup CronJob with the baseline

<!-- tags: core-objects, jobs, cronjobs, batch, run-to-completion, security -->

## Why this exists

Every controller so far assumes a Pod that should run **forever**: a crash or
clean exit is a problem to be reconciled away. But a lot of real work is
**finite and must run exactly to completion, then stop**: apply a database
schema migration before the app starts; back up a volume; re-index a search
corpus; send a nightly digest; prune old rows. Modeling that as a Deployment
is wrong at both ends. A Deployment would *restart* a process that finished
successfully, and it has no notion of "this is done, stop, and tell me if it
failed".

The Bookstore needs this **right now**. The Postgres StatefulSet from
[01.05](05-statefulsets.md) is an empty database: the `books` and `orders`
tables do not exist until something runs the schema once. "Run once to
completion, and succeed before the app uses the database" is a **Job**.
"Prune old order rows every night" is a **CronJob**. These are the
[Batch Job](#further-reading) and [Periodic Job](#further-reading) patterns.

A batch Pod also holds credentials: a database login, and whatever its
ServiceAccount allows. A finished Job that nothing deletes keeps its Pods and
logs in the namespace. So this chapter is as much about bounding batch runs
as it is about running them.

## Mental model

A **Job** runs Pods until a target number **succeed** (exit 0), then it is
*Complete* and stops. Failure is first-class: a failed Pod is retried up to
`backoffLimit`, after which the Job is *Failed* and says so. It does not loop
forever. Failure rules can change what counts as a failure (steps 4a to 4i).
You tune **how many** must succeed (`completions`) and **how many at once**
(`parallelism`), which gives three shapes: one-shot, fixed-count batch, and
work queue.

A **CronJob** is a small controller that, on a cron `schedule`, **creates a
Job** from a template. It is "cron that produces Jobs". The run-to-completion
semantics all come from the Job it spawns. The CronJob adds *when* to run, and
*what to do* about overlapping runs and missed ticks.

The contrast with long-running controllers is `restartPolicy`. A Job's Pods
use **`OnFailure` or `Never`**, never `Always`, because `Always` means "this
should run forever", which contradicts "run to completion". For a Job,
"healthy" means it completed. For a CronJob, "healthy" means its Jobs keep
completing on schedule.

## Threats and controls

A batch Job is a short-lived Pod with a database login. Its threats are about
what that Pod can reach, how long its leftovers last, and how often it runs.
The [baseline](01-pods.md#baseline) covers the Pod itself. The table lists
what belongs to the batch workload.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| The batch Pod reads a ServiceAccount token and calls the API server | `automountServiceAccountToken: false` and a ServiceAccount with no RoleBinding, [as in 01.01](01-pods.md#baseline-service-account) | [05.01](../05-security/01-authn-authz-rbac.md) |
| A finished Job keeps its Pods, logs and status in the namespace | `ttlSecondsAfterFinished`, and history limits on a CronJob | |
| A stuck or retried Job holds CPU, memory and a database connection | `activeDeadlineSeconds`, `backoffLimit`, requests and a memory limit | [01.03](03-resources-and-qos.md) |
| A Job that cannot succeed keeps retrying, or an eviction uses up its retries | `podFailurePolicy`: `FailJob` on exit codes a retry cannot fix, `Ignore` on `DisruptionTarget`, and `backoffLimitPerIndex` | [06.05](../06-production-readiness/05-reliability-and-disruptions.md) |
| Two runs of a cleanup overlap and contend for the same rows | `concurrencyPolicy: Forbid` and `startingDeadlineSeconds` | |
| Someone who can create a CronJob runs code in the namespace every night | RBAC on every workload kind that makes Pods: CronJobs, Jobs, Deployments and bare Pods. The `restricted` namespace limits what such a Pod may do, not who creates it | [05.01](../05-security/01-authn-authz-rbac.md), [05.02](../05-security/02-pod-security.md) |
| The database password is copied into the manifest | `secretKeyRef` to the `db-credentials` Secret | [03.02](../03-config-and-storage/02-secrets.md) |

One threat this chapter does not close is the database login. `POSTGRES_USER`
is the superuser that the official `postgres` image creates on its first start,
as the [image documentation](https://hub.docker.com/_/postgres) states. The
migration and cleanup Jobs can therefore do anything the database allows,
whatever their ServiceAccount cannot. RBAC limits what a Pod may ask
the API server to do. It says nothing about what a database role may change.
Narrowing that role is a database task, and this part does not cover it.

## Diagrams

### Job parallelism modes (Mermaid)

```mermaid
flowchart TB
    subgraph A["Non-parallel (default)<br/>completions=1, parallelism=1"]
        a1["Pod #1 → exit 0"] --> aC["Job Complete"]
    end
    subgraph B["Fixed completion count<br/>completions=5, parallelism=2"]
        b1["2 Pods run<br/>at a time"] --> b2["…until 5 successes total"] --> bC["Job Complete"]
    end
    subgraph C["Indexed (completions=5,<br/>completionMode: Indexed)"]
        c1["Pod idx 0"] --- c2["1"] --- c3["2"] --- c4["3"] --- c5["4"]
        c5 --> cC["each index must succeed once<br/>(JOB_COMPLETION_INDEX)"]
    end
    subgraph D["Work queue<br/>parallelism=N, completions unset"]
        d1["N Pods pull from a queue<br/>any Pod exiting 0 ⇒ done"] --> dC["Complete when work drained"]
    end
    %% icon: c2 pod
    %% icon: c3 pod
    %% icon: c4 pod
    %% icon: c5 pod
```

### CronJob trigger timeline (Mermaid)

```mermaid
flowchart TD
    T["CronJob cleanup: schedule 0 3 * * *, Etc/UTC<br/>concurrencyPolicy Forbid"]
    D1["<b>Day 1, 03:00</b><br/>controller creates Job cleanup-1<br/>the Job runs its DELETE and exits 0"]
    D1b["<b>Day 1, 03:00 plus 30 s</b><br/>cleanup-1 is Complete<br/>the TTL deletes it 10 min later, overriding the history limit"]
    D2["<b>Day 2, 03:00</b><br/>controller creates cleanup-2<br/>if cleanup-1 is still running, Forbid skips this run; the tick starts a Job only if cleanup-1 ends within 300 s of the tick"]
    D3["<b>Day 3, 03:00 to 03:06</b><br/>controller offline<br/>at 03:06 the 03:00 tick is 6 min late, past startingDeadlineSeconds 300, so it is skipped"]
    D4["<b>Day 4, 03:00</b><br/>controller creates cleanup-4<br/>steady state"]
    T --> D1 --> D1b --> D2 --> D3 --> D4
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** All paths
are relative to it. This chapter needs what 01.01 to 01.05 left running: the
`bookstore` namespace with its restricted labels and quota
([01.03](03-resources-and-qos.md)); the ServiceAccounts and RBAC from
`05-serviceaccounts-rbac.yaml`, the `db-credentials` Secret from
`16-db-credentials.yaml`, and the PriorityClasses from
`35-priorityclasses.yaml`, all applied in
[01.04](04-replicasets-and-deployments.md); and the Postgres StatefulSet from
[01.05](05-statefulsets.md).

**Start here directly.** From the repository root, `make lab-start CH=01.07`
brings a local kind cluster to step 1
([how it works](../examples/labs/README.md)). It first deletes the
`bookstore` namespace, with everything in it, the database included.

Steps 1 to 4 need that setup. The failure-rule steps, 4a to 4k, do not. They
are scripted in `examples/security-lab/labs/01-07-failure.sh`, and they need
only a one-node kind cluster such as the one
[Part 00 ch.07](../00-foundations/07-local-cluster-setup.md) builds. They do
not need the Bookstore or Postgres. Run the script from `full-guide/` with
`bash examples/security-lab/labs/01-07-failure.sh`. It needs `kubectl`, `jq`
and a local Docker engine. It refuses any context that is not a kind cluster,
a cluster of more than one node, any remote engine, and a namespace
`p01-07-failure` that already exists. It works in that namespace and deletes
it at the end.

The recorded run is a second recording, appended to this chapter's
transcript, `examples/security-lab/evidence/01-07.txt`, from the line that
starts "Step 4a to 4k". It ran on a GitHub Actions runner with 16 GiB of
memory, on a kind cluster with Kubernetes v1.37.0 and kubectl v1.37.2. The
run URL is in the transcript header:
<https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48944607784>.
The script ran to the end. It has no assertions, so its exit status says
nothing about the results, and the transcript is the evidence. The cluster was
3 minutes 20 seconds old when the script ended, so the script took less than
that. The longest waits are the 35 second sampling loop in step 4h, the 20
second termination grace periods and the retry back-off. The drain in step 4d cordons
the node while the evicted Pods stop, and the script uncordons it. Step 4j
measured the node container on the runner at 612.8 MiB, with memory pressure
(PSI) at 0.00. Those are runner figures, not figures for a small host.

Check that Postgres is up before you apply a Job that needs it:

```sh
kubectl rollout status statefulset/postgres -n bookstore
```

<!-- gate: output -->
```text
# ...
partitioned roll out complete: 1 new pods have been updated...
```

On the lab cluster the first start took a few minutes while Postgres
initialized an empty data directory. The rollout command waits for it. Do not
apply the Job until it has finished.

### 1. The batch identity has no token and no rights

Check the identity before the Job runs. `migrate-sa` is the ServiceAccount
both batch workloads in this chapter use. It was applied in
[01.04](04-replicasets-and-deployments.md) with
`automountServiceAccountToken: false`, and no Role or RoleBinding names it. Its
Pods get no token, and a token that leaked would still allow nothing.

```sh
kubectl get serviceaccount migrate-sa -n bookstore -o jsonpath='{.automountServiceAccountToken}'; echo
```

<!-- gate: output -->
```text
false
```

```sh
kubectl auth can-i list secrets -n bookstore --as=system:serviceaccount:bookstore:migrate-sa
```

<!-- gate: output -->
```text
no
```

```sh
kubectl auth can-i create jobs -n bookstore --as=system:serviceaccount:bookstore:migrate-sa
```

<!-- gate: output -->
```text
no
```

`kubectl auth can-i` prints `no` and exits 1 for a no. The exit status is the
answer, not a fault. The second check matters for the threat table: a Pod
that could create Jobs could schedule a run of its own.

The migration and the cleanup need the same nothing, so they share
`migrate-sa`. Sharing is safe only because neither gets rights. What the
baseline forbids is the `default` ServiceAccount, not sharing.
[01.01](01-pods.md#baseline-service-account) explains why.

### 2. Run the schema migration once

The migration is a Job, not an init container. An init container runs on every
start of every replica, so N replicas would race the same schema change. A Job
runs once, its Pod must succeed, and the pipeline can hold the app back until
it has. [Part 07](../07-delivery/03-cicd-pipeline.md) moves this step into the
release pipeline.

The Job reads the Postgres headless Service from [01.05](05-statefulsets.md)
and takes its three values from the `db-credentials` Secret, so the password
never sits in the manifest. The file in `examples/` has a longer header
comment. The fields are the same.

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: db-migrate
  namespace: bookstore
  labels:
    app: db-migrate
    app.kubernetes.io/part-of: bookstore
spec:
  backoffLimit: 4                  # failed attempts before the Job is Failed
  activeDeadlineSeconds: 120       # cap on the whole Job, counted from its start
  ttlSecondsAfterFinished: 600     # delete the Job and its Pods 10 minutes on
  template:
    metadata:
      labels:
        app: db-migrate
    spec:
      restartPolicy: Never         # a failed Pod stays Failed; the Job makes a new one
      priorityClassName: bookstore-batch   # lowest Bookstore tier, see 04.03
      serviceAccountName: migrate-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999             # the postgres user of the image
        runAsGroup: 999
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: migrate
          # postgres:16, pinned by digest. The image ships psql and pg_isready.
          image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          env:
            - name: PGHOST                 # the headless Service from 01.05
              value: postgres.bookstore.svc.cluster.local
            - name: PGUSER
              valueFrom:
                secretKeyRef: { name: db-credentials, key: POSTGRES_USER }
            - name: PGPASSWORD
              valueFrom:
                secretKeyRef: { name: db-credentials, key: POSTGRES_PASSWORD }
            - name: PGDATABASE
              valueFrom:
                secretKeyRef: { name: db-credentials, key: POSTGRES_DB }
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -e
              echo "waiting for postgres..."
              until pg_isready -q; do sleep 2; done
              echo "applying schema (idempotent)..."
              psql -v ON_ERROR_STOP=1 <<'SQL'
              CREATE TABLE IF NOT EXISTS books  (id SERIAL PRIMARY KEY, title TEXT, author TEXT, price NUMERIC);
              CREATE TABLE IF NOT EXISTS orders (id SERIAL PRIMARY KEY, book_id INT, qty INT, created_at TIMESTAMPTZ);
              SQL
              echo "migration complete"
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 200m
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 32Mi
```

The `securityContext` blocks at both levels are the baseline, and
[01.01](01-pods.md#baseline) explains each field. The image is pinned by
digest, the way [01.05](05-statefulsets.md) pins it, with the tag in a comment.
UID and GID 999 are the `postgres` user the image creates. The fields that
belong to batch work are these:

- `restartPolicy: Never` keeps each failed attempt as its own Pod with its own
  logs. `OnFailure` restarts the container in place instead.
- `backoffLimit: 4` allows four retries, so up to five Pods can fail before the
  Job is Failed (step 4b shows the same with a limit of 1). The default is 6.
  This migration sets a smaller number on purpose.
- `activeDeadlineSeconds: 120` caps the whole Job, counted from its start.
  When the cap passes, the Job's Pods are stopped and the Job is Failed, so a
  hung migration cannot run on indefinitely. The loop that waits for Postgres
  counts against the cap, so the database should be up before the Job starts.
- `ttlSecondsAfterFinished: 600` deletes the Job and its Pods ten minutes after
  they finish. Their logs go with them, so copy the logs out first if you need
  them later.
- `priorityClassName: bookstore-batch` puts the batch at the lowest Bookstore
  tier. [04.03](../04-scheduling/03-priority-and-preemption.md) explains
  preemption. Here it means the batch yields to the database and the apps.
- The `secretKeyRef` entries take each value from the Secret. The Secret's keys
  are the ones the official image reads: `POSTGRES_USER`, `POSTGRES_PASSWORD`
  and `POSTGRES_DB`. libpq reads `PGUSER`, `PGPASSWORD` and `PGDATABASE`, so
  each variable maps one key. The Pod spec names the key and does not hold the
  value. `kubectl get job -o yaml` shows a reference, not the password.
- The SQL uses `CREATE TABLE IF NOT EXISTS`. A Pod that fails after it has
  changed the schema, but before Kubernetes records success, runs the SQL
  again. Write every batch step so that a second run is harmless.

```sh
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl get job db-migrate -n bookstore
kubectl logs -n bookstore job/db-migrate
```

<!-- gate: output -->
```text
job.batch/db-migrate created
```

<!-- gate: output -->
```text
job.batch/db-migrate condition met
```

<!-- gate: output -->
```text
NAME         STATUS     COMPLETIONS   DURATION   AGE
db-migrate   Complete   1/1           31s        38s
```

<!-- gate: output -->
```text
waiting for postgres...
applying schema (idempotent)...
CREATE TABLE
CREATE TABLE
migration complete
```

Read the Pod's identity while the TTL still keeps it. This must happen within
ten minutes of the Job finishing:

```sh
kubectl get pod -n bookstore -l app=db-migrate -o jsonpath='{.items[0].spec.serviceAccountName} {.items[0].spec.automountServiceAccountToken} {.items[0].spec.securityContext.runAsUser} {.items[0].status.phase}'; echo
```

<!-- gate: output -->
```text
migrate-sa false 999 Succeeded
```

Check the schema:

```sh
kubectl exec -n bookstore postgres-0 -- psql -U bookstore -d bookstore -c '\dt'
```

<!-- gate: output -->
```text
          List of relations
 Schema |  Name  | Type  |   Owner   
--------+--------+-------+-----------
 public | books  | table | bookstore
 public | orders | table | bookstore
(2 rows)
```

### A refusal shown in 01.04: a Job without the restricted fields

Pod Security admission checks the Pods a Job creates, not the Job object, as
[01.04](04-replicasets-and-deployments.md#5-a-deployment-that-breaks-restricted-deliberate-action)
shows for a Deployment. A bare Job is therefore accepted and its Pod refused.
The Jobs in this chapter carry the fields the level requires, so no refusal is
shown here.

### Deliberate failure: the token is not mounted

The same field, on a running Pod: Postgres from [01.05](05-statefulsets.md)
also sets `automountServiceAccountToken: false`. Looking for the token
directory fails, which is the control working. This step is a deliberate
action.

```sh
kubectl exec -n bookstore postgres-0 -- ls /var/run/secrets/kubernetes.io/serviceaccount
```

<!-- gate: output -->
```text
ls: cannot access '/var/run/secrets/kubernetes.io/serviceaccount': No such file or directory
command terminated with exit code 2
```

### 3. The nightly cleanup CronJob

A CronJob creates a Job from its `jobTemplate` on every tick, so the rules from
step 2 apply to every run. What differs is when it runs and what happens when
runs overlap or are missed.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: cleanup
  namespace: bookstore
  labels:
    app: cleanup
    app.kubernetes.io/part-of: bookstore
spec:
  schedule: "0 3 * * *"              # 03:00 every day
  timeZone: "Etc/UTC"                # read the schedule in this zone
  concurrencyPolicy: Forbid          # skip a run while the last one is still going
  startingDeadlineSeconds: 300       # skip a run that would start more than 5 minutes late
  successfulJobsHistoryLimit: 3      # unless the TTL below removes them first
  failedJobsHistoryLimit: 1          # unless the TTL below removes it first
  jobTemplate:
    spec:
      backoffLimit: 2
      activeDeadlineSeconds: 300
      ttlSecondsAfterFinished: 600
      template:
        metadata:
          labels:
            app: cleanup
        spec:
          restartPolicy: Never
          priorityClassName: bookstore-batch
          serviceAccountName: migrate-sa
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 999
            runAsGroup: 999
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: cleanup
              image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              env:
                - name: PGHOST
                  value: postgres.bookstore.svc.cluster.local
                - name: PGUSER
                  valueFrom:
                    secretKeyRef: { name: db-credentials, key: POSTGRES_USER }
                - name: PGPASSWORD
                  valueFrom:
                    secretKeyRef: { name: db-credentials, key: POSTGRES_PASSWORD }
                - name: PGDATABASE
                  valueFrom:
                    secretKeyRef: { name: db-credentials, key: POSTGRES_DB }
              command: ["/bin/sh", "-c"]
              args:
                - |
                  set -e
                  echo "pruning orders older than 90 days..."
                  psql -v ON_ERROR_STOP=1 -c \
                    "DELETE FROM orders WHERE created_at < now() - interval '90 days';"
                  echo "cleanup complete"
              resources:
                requests:
                  cpu: 25m
                  memory: 32Mi
                limits:
                  cpu: 100m
                  memory: 64Mi
              volumeMounts:
                - name: tmp
                  mountPath: /tmp
          volumes:
            - name: tmp
              emptyDir:
                sizeLimit: 32Mi
```

The fields that control time and overlap are these:

- `timeZone: "Etc/UTC"` reads the schedule in a named zone. Without it the
  controller's own zone applies, and a change of zone or a daylight-saving rule
  moves the run to another hour. Time zone support is stable since v1.27.
- `concurrencyPolicy: Forbid` is a resource control. A run that would start while
  the previous one is still going is skipped. The tick is not dropped: when the
  running Job ends, the controller starts a Job for that tick, as long as the
  tick is still inside `startingDeadlineSeconds`. `Allow` is the default and
  lets runs overlap. `Replace` stops the running Job and starts a new one. The policy
  governs only Jobs of the same CronJob, as the
  [CronJob docs](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/)
  state.
- `startingDeadlineSeconds: 300` skips the run for a tick that the controller
  cannot start within 300 seconds of it. Without the field, a run for a tick
  missed by hours still starts when the controller recovers, late. The field
  decides only whether that late run happens. After an outage the controller
  starts at most one Job, for the most recent missed tick, whatever the field
  says.
- `ttlSecondsAfterFinished: 600` deletes each finished Job, Complete or Failed,
  with its Pods and logs, 10 minutes after it ends. The TTL overrides the
  history limits: with one run a day, the limits keep nothing the TTL has not
  already deleted. A failed run's logs are gone about 10 minutes after the run
  ends, so ship them off the node within that time, or raise the TTL, to keep
  failure evidence.

The lab does not wait for a tick, so `Forbid` is cited here, not run. To test a
CronJob without waiting for 03:00, run its template now with `kubectl create
job --from`:

```sh
kubectl apply -f examples/bookstore/raw-manifests/22-cleanup-cronjob.yaml
kubectl get cronjob cleanup -n bookstore
kubectl get cronjob cleanup -n bookstore -o jsonpath='{.spec.concurrencyPolicy} {.spec.timeZone} {.spec.jobTemplate.spec.ttlSecondsAfterFinished}'; echo
kubectl create job -n bookstore cleanup-manual --from=cronjob/cleanup
kubectl wait --for=condition=complete job/cleanup-manual -n bookstore --timeout=120s
kubectl logs -n bookstore job/cleanup-manual
```

<!-- gate: output -->
```text
cronjob.batch/cleanup created
```

<!-- gate: output -->
```text
NAME      SCHEDULE    TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
cleanup   0 3 * * *   Etc/UTC    False     0        <none>          3s
```

<!-- gate: output -->
```text
Forbid Etc/UTC 600
```

<!-- gate: output -->
```text
job.batch/cleanup-manual created
```

<!-- gate: output -->
```text
job.batch/cleanup-manual condition met
```

<!-- gate: output -->
```text
pruning orders older than 90 days...
DELETE 0
cleanup complete
```

**Check your work.** From the repository root, `make lab-check CH=01.07` tells
you which points of this lab are done and which are not yet. Run it within
10 minutes of step 2, before the TTL removes the Jobs. It does not cover
steps 4a to 4k.

### 4. The TTL removes the finished Job

Read the TTL on the migration Job:

```sh
kubectl get job db-migrate -n bookstore -o jsonpath='{.spec.ttlSecondsAfterFinished}'; echo
```

<!-- gate: output -->
```text
600
```

Wait about ten minutes after step 2 finished the Job. The TTL controller then
deletes the Job, and its Pods go with it:

```sh
kubectl get job db-migrate -n bookstore
kubectl get pods -n bookstore -l app=db-migrate -o name
```

<!-- gate: output -->
```text
Error from server (NotFound): jobs.batch "db-migrate" not found
```

The second command prints nothing. No Pod remains.

### 4a. One template, one rule at a time

**Run it with its script.** The blocks in steps 4a to 4k show what
[labs/01-07-failure.sh](../examples/security-lab/labs/01-07-failure.sh) runs,
so do not paste them as they stand.

A Job's failure rules decide three things: whether a failed Pod uses up the
retry budget, whether a replacement Pod starts, and when the Job ends. Batch
work on spot or drained nodes needs an eviction to stay free. Work that fails
with the same error every time needs the Job to stop at once, not after the
retries. Steps 4a to 4i test each rule on a real cluster, one rule per Job,
and read the result from the Job's `status`.

The fences below show what the script ran and what it printed, in order. The
namespace `p01-07-failure` carries the `restricted` labels, and its
ServiceAccount does not mount a token.

```bash
kubectl create namespace "$NS"
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create serviceaccount batch-sa -n "$NS"
kubectl patch serviceaccount batch-sa -n "$NS" -p '{"automountServiceAccountToken":false}'
```

<!-- gate: output -->
```text
namespace/p01-07-failure created
namespace/p01-07-failure labeled
serviceaccount/batch-sa created
serviceaccount/batch-sa patched
```

Every Job below uses the same Pod template. It is shown here once, in full,
with the baseline from [01.01](01-pods.md#baseline). The script's helper
`mkjob NAME 'COMMAND'` prints a Job's header (name, and
`ttlSecondsAfterFinished: 600` so the lab cleans up after itself), then the
`spec` lines it reads from its standard input, then this template. The later
fences show only the `spec` lines that change, which is why they start with
`backoffLimit` or similar and have no `kind:`. The template applies to all of
them.

```bash
sed 's/@GRACE@/2/' "$work/template.yaml"
```

The script fills three slots: `@CMD@` takes the container command, `@GRACE@`
takes the grace period and `@LAB@` takes a label. This display sets the grace
period to 2 seconds. Steps 4d and 4h use 20 seconds, so their Pods take longer
to stop. The `restartPolicy: Never` line is required by any
`podFailurePolicy`, as step 4i shows.

<!-- gate: output -->
```text
  template:
    metadata:
      labels: {lab: "@LAB@"}
    spec:
      restartPolicy: Never             # a podFailurePolicy needs Never
      serviceAccountName: batch-sa
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: main
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["/bin/sh", "-c", "@CMD@"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

The image is busybox 1.36, pinned by digest as the baseline asks, and the Pod
runs as the fixed non-root UID and GID 65534. The script also defines `st`, a
shell function that prints one Job's status as a line of JSON and leaves out
the fields that are not set. Its definition:

```bash
declare -f st
```

<!-- gate: output -->
```text
st () 
{ 
    kubectl get job "$1" -n "$NS" -o json | jq -c --arg j "$1" '{job: $j} + (.status |
    {active, succeeded, failed, terminating, completedIndexes, failedIndexes,
     conditions: [.conditions[]? | .type + "/" + .reason]} | with_entries(select(.value != null)))'
}
```

### 4b. Without a policy, exit 42 uses the budget

This is a deliberate failure. The Job has `backoffLimit: 1` and no policy, so
the controller treats exit 42 like any other failure. It retries once. Both
Pods fail, and the Job ends with `BackoffLimitExceeded`. Between the two
attempts the controller waits. The Job docs give the back-off as 10 seconds,
then 20, then 40, up to a cap of ten minutes.

```bash
mkjob exit42-count 'echo bug found; exit 42' <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 1
SPEC
kubectl wait --for=condition=Failed job/exit42-count -n "$NS" --timeout=150s
st exit42-count
```

<!-- gate: output -->
```text
job.batch/exit42-count created
job.batch/exit42-count condition met
{"job":"exit42-count","failed":2,"terminating":0,"conditions":["FailureTarget/BackoffLimitExceeded","Failed/BackoffLimitExceeded"]}
```

### 4c. An exit code that fails the Job at once

Another deliberate failure. A `podFailurePolicy` rule with the `FailJob`
action stops the Job on the first matching failure. Here the rule matches exit
code 42 in the container `main`. `backoffLimit: 6` is set but never used: the
Job stopped after one failed Pod. The Job docs say that rules are checked in
order, that the first match wins, and that the default handling applies when
none matches. The lab has one rule per Job, so it does not show the order.

```bash
mkjob exit42-failjob 'echo bug found; exit 42' <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 6
  podFailurePolicy:
    rules:
      - action: FailJob
        onExitCodes: {containerName: main, operator: In, values: [42]}
SPEC
kubectl wait --for=condition=Failed job/exit42-failjob -n "$NS" --timeout=150s
st exit42-failjob
kubectl get job exit42-failjob -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="FailureTarget")].message}{"\n"}'
```

<!-- gate: output -->
```text
job.batch/exit42-failjob created
job.batch/exit42-failjob condition met
{"job":"exit42-failjob","failed":1,"terminating":0,"conditions":["FailureTarget/PodFailurePolicy","Failed/PodFailurePolicy"]}
Container main for pod p01-07-failure/exit42-failjob-jwpc5 failed with exit code 42 matching FailJob rule at index 0
```

The conditions list shows `FailureTarget` first and `Failed` second. Since
v1.31 the Job gets `FailureTarget` as soon as the failure is decided, and the
terminal `Failed` condition only after every Pod of the Job has ended. Here
the Job had one Pod, so the two appear together, and the lab does not show the
gap. Read `FailureTarget` as "the Job is failing", and `Failed` as "the Job is
over".

### 4d. A drain does not use up the budget

Two Jobs run one Pod each, and both set `backoffLimit: 0`, so one counted
failure ends a Job. The first Job adds an `Ignore` rule on the
`DisruptionTarget` condition. The second has no rule, and it is meant to fail.
Each Pod sleeps 25 seconds. As soon as both are Ready, the script drains the
node while they run.

```bash
mkjob drain-ignore 'sleep 25' 20 drain <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 0
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
mkjob drain-count 'sleep 25' 20 drain <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 0
SPEC
kubectl wait --for=condition=Ready pod -l lab=drain -n "$NS" --timeout=90s
```

<!-- gate: output -->
```text
job.batch/drain-ignore created
job.batch/drain-count created
pod/drain-count-ggzlf condition met
pod/drain-ignore-dmq7h condition met
```

The drain runs in the background, so the script can look at the Pods while the
drain waits for them to stop.

```bash
kubectl drain "$NODE" --pod-selector=lab=drain --delete-emptydir-data --timeout=120s >"$work/drain.txt" 2>&1 &
sleep 4
kubectl get pods -n "$NS" -l lab=drain -o json | jq -r '.items[] | .metadata.labels["job-name"] + " " + .status.phase + " deleting=" + (.metadata.deletionTimestamp != null | tostring) + " " + ([.status.conditions[] | select(.type == "DisruptionTarget") | .type + "/" + .reason + "/" + .status] | join(","))'
wait
cat "$work/drain.txt"
```

<!-- gate: output -->
```text
drain-count Running deleting=true DisruptionTarget/EvictionByEvictionAPI/True
drain-ignore Running deleting=true DisruptionTarget/EvictionByEvictionAPI/True
node/bookstore-control-plane cordoned
evicting pod p01-07-failure/drain-ignore-dmq7h
evicting pod p01-07-failure/drain-count-ggzlf
pod/drain-count-ggzlf evicted
pod/drain-ignore-dmq7h evicted
node/bookstore-control-plane drained
```

```bash
kubectl uncordon "$NODE"
kubectl wait --for=condition=Complete job/drain-ignore -n "$NS" --timeout=150s
kubectl wait --for=condition=Failed job/drain-count -n "$NS" --timeout=60s
st drain-ignore
st drain-count
```

<!-- gate: output -->
```text
node/bookstore-control-plane uncordoned
job.batch/drain-ignore condition met
job.batch/drain-count condition met
{"job":"drain-ignore","succeeded":1,"terminating":0,"conditions":["SuccessCriteriaMet/CompletionsReached","Complete/CompletionsReached"]}
{"job":"drain-count","failed":1,"terminating":0,"conditions":["FailureTarget/BackoffLimitExceeded","Failed/BackoffLimitExceeded"]}
```

Both Pods were evicted, and both show a `DisruptionTarget` condition with
reason `EvictionByEvictionAPI` while they stop. `kubectl drain` marks the node
unschedulable and evicts its Pods through the Eviction API. The
`--pod-selector` flag limits it to the lab's Pods. `--delete-emptydir-data`
is there because the baseline gives each Pod an `emptyDir` at `/tmp`, and
drain does not evict a Pod that uses an `emptyDir` without the flag (see
[Cited, not run](#cited-not-run)).

The `Ignore` Job completed with `succeeded: 1`, and its status has no
`failed` field. The eviction did not count, so the Job started a replacement
Pod, and that Pod finished. The Job without the rule used up its budget of
zero and failed. An eviction sets the `DisruptionTarget` condition. The Pod
disruption docs, at
<https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions>,
give its reason as one of five values:

- `PreemptionByScheduler`
- `DeletionByTaintManager`
- `EvictionByEvictionAPI`
- `DeletionByPodGC`
- `TerminationByKubelet`

The rule in this lab names only the condition type, so it matches any of the
five reasons. The reason tells you what caused the eviction. The kubelet's own
evictions use `TerminationByKubelet`, and
[19.01](../19-running-kubernetes-yourself/01-kubelet-configuration-and-eviction.md)
covers them. Drains and PodDisruptionBudgets are in
[06.05](../06-production-readiness/05-reliability-and-disruptions.md).

The disruptions docs give no `DisruptionTarget` condition to a Pod that fails
because of its own limits, and a kernel OOM kill is a container failure, not a
disruption. By that reading an OOM kill still counts against `backoffLimit`,
even with the `Ignore` rule. This lab does not run it.

An ignored eviction is not counted, so `backoffLimit` does not bound it. A
Job whose Pods keep being preempted or evicted can retry without end, and only
`activeDeadlineSeconds` stops it. Keep `activeDeadlineSeconds` on any Job with
an `Ignore` rule.

### 4e. A budget per index, and FailIndex

An Indexed Job gives each index its own retry budget with
`backoffLimitPerIndex`. This Job has six indexes, and each index may retry
once. Index 1 exits 1 on every run. Index 3 exits 42, and a `FailIndex` rule
stops its retries at once. Both failures are deliberate.

```bash
mkjob per-index 'case $JOB_COMPLETION_INDEX in 1) exit 1;; 3) exit 42;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 6
  parallelism: 6
  completionMode: Indexed
  backoffLimitPerIndex: 1          # one retry for each index
  maxFailedIndexes: 3
  podFailurePolicy:
    rules:
      - action: FailIndex          # no retry for this index
        onExitCodes: {containerName: main, operator: In, values: [42]}
SPEC
kubectl wait --for=condition=Failed job/per-index -n "$NS" --timeout=150s
st per-index
kubectl get job per-index -n "$NS" -o jsonpath='backoffLimit={.spec.backoffLimit}{"\n"}'
```

<!-- gate: output -->
```text
job.batch/per-index created
job.batch/per-index condition met
{"job":"per-index","succeeded":4,"failed":3,"terminating":0,"completedIndexes":"0,2,4,5","failedIndexes":"1,3","conditions":["FailureTarget/FailedIndexes","Failed/FailedIndexes"]}
backoffLimit=2147483647
```

Indexes 0, 2, 4 and 5 succeeded, so they are in `completedIndexes`. The
`failed: 3` adds up as two failures for index 1, the first run and its one
retry, and one for index 3, which `FailIndex` stopped. Two failed indexes do
not exceed `maxFailedIndexes: 3`, so the Job ends `Failed` with the reason
`FailedIndexes`, once every index has finished. A failed index does not stop
the others. `backoffLimit` reads 2147483647 because the Job docs set that
default whenever `backoffLimitPerIndex` is set. The per-index budget is the
limit that matters.

### 4f. maxFailedIndexes stops the Job early

Here the per-index budget is zero, so an index that fails is never retried.
The Job allows one failed index. Indexes 0 and 1 fail, which is deliberate.
Indexes 2 to 5 sleep for 300 seconds.

```bash
mkjob max-failed 'case $JOB_COMPLETION_INDEX in 0|1) exit 1;; *) sleep 300;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 6
  parallelism: 6
  completionMode: Indexed
  backoffLimitPerIndex: 0
  maxFailedIndexes: 1
SPEC
kubectl wait --for=condition=Failed job/max-failed -n "$NS" --timeout=150s
st max-failed
kubectl get pods -n "$NS" -l lab=max-failed --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
```

<!-- gate: output -->
```text
job.batch/max-failed created
job.batch/max-failed condition met
{"job":"max-failed","failed":6,"terminating":0,"failedIndexes":"0,1","conditions":["FailureTarget/MaxFailedIndexesExceeded","Failed/MaxFailedIndexesExceeded"]}
max-failed-0-mhdr2   Failed
max-failed-1-lqvmn   Failed
```

Two failed indexes are more than the limit of one. The Job docs say the
controller then stops the Pods that are still running, and the Job ends with
`MaxFailedIndexesExceeded`. The `failed` count reads 6, not 2, so the four
Pods that were stopped are counted as failed too. The Pod list shows only the
two Pods that failed on their own.

### 4g. A success policy ends the Job early

A `successPolicy` ends the Job as soon as its rule is met. This Job has five
indexes. Indexes 0 and 1 exit 0, and the others sleep. The rule asks for two
successes, so the Job does not wait for the other three.

```bash
mkjob early-success 'case $JOB_COMPLETION_INDEX in 0|1) exit 0;; *) sleep 300;; esac' <<'SPEC' | kubectl apply -n "$NS" -f -
  completions: 5
  parallelism: 5
  completionMode: Indexed
  successPolicy:
    rules:
      - succeededCount: 2
SPEC
kubectl wait --for=condition=Complete job/early-success -n "$NS" --timeout=150s
st early-success
kubectl get job early-success -n "$NS" -o json | jq -c '.status.conditions[] | {type, reason, message}'
kubectl get pods -n "$NS" -l lab=early-success --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
```

<!-- gate: output -->
```text
job.batch/early-success created
job.batch/early-success condition met
{"job":"early-success","succeeded":2,"terminating":0,"completedIndexes":"0,1","conditions":["SuccessCriteriaMet/SuccessPolicy","Complete/SuccessPolicy"]}
{"type":"SuccessCriteriaMet","reason":"SuccessPolicy","message":"Matched rules at index 0"}
{"type":"Complete","reason":"SuccessPolicy","message":"Matched rules at index 0"}
early-success-0-nvlmv   Succeeded
early-success-1-sk2tp   Succeeded
```

The Job first gets `SuccessCriteriaMet`, and then `Complete`. Both carry the
reason `SuccessPolicy`. Compare step 4d, where the `Complete` condition has
the reason `CompletionsReached`, because every completion succeeded. The
reason says which rule ended the Job. The Pods for indexes 2 to 4 are no
longer listed. The Job docs say that a `backoffLimit` or `podFailurePolicy`
that ends the Job first wins over the success policy. The lab does not run
that case. JobSet has a `successPolicy` of its own, on its own object. See
[12.03](../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md).

### 4h. podReplacementPolicy: Failed waits for the old Pod

Two Jobs each run one Pod with a 20 second grace period. The script deletes
each Pod and samples the Jobs about seven seconds apart. One Job uses the
default replacement policy. The other sets `podReplacementPolicy: Failed`.

```bash
mkjob repl-default 'sleep 300' 20 <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 10
SPEC
mkjob repl-failed 'sleep 300' 20 <<'SPEC' | kubectl apply -n "$NS" -f -
  backoffLimit: 10
  podReplacementPolicy: Failed
SPEC
kubectl wait --for=condition=Ready pod -l 'lab in (repl-default,repl-failed)' -n "$NS" --timeout=90s
kubectl delete pod -n "$NS" -l 'lab in (repl-default,repl-failed)' --wait=false
for t in 7 14 21 28 35; do
  sleep 7
  echo "about $t s after the delete: Pods that exist (any phase): default=$(kubectl get pods -n "$NS" -l lab=repl-default --no-headers | wc -l) Failed-policy=$(kubectl get pods -n "$NS" -l lab=repl-failed --no-headers | wc -l)"
  st repl-default
  st repl-failed
done
kubectl delete job repl-default repl-failed -n "$NS" --wait=false
```

<!-- gate: output -->
```text
job.batch/repl-default created
job.batch/repl-failed created
# ...
about 7 s after the delete: Pods that exist (any phase): default=1 Failed-policy=1
{"job":"repl-default","failed":1,"terminating":1,"conditions":[]}
{"job":"repl-failed","terminating":1,"conditions":[]}
about 14 s after the delete: Pods that exist (any phase): default=2 Failed-policy=1
{"job":"repl-default","active":1,"failed":1,"terminating":1,"conditions":[]}
{"job":"repl-failed","terminating":1,"conditions":[]}
No resources found in p01-07-failure namespace.
about 21 s after the delete: Pods that exist (any phase): default=1 Failed-policy=0
{"job":"repl-default","active":1,"failed":1,"terminating":0,"conditions":[]}
{"job":"repl-failed","failed":1,"terminating":0,"conditions":[]}
No resources found in p01-07-failure namespace.
about 28 s after the delete: Pods that exist (any phase): default=1 Failed-policy=0
{"job":"repl-default","active":1,"failed":1,"terminating":0,"conditions":[]}
{"job":"repl-failed","failed":1,"terminating":0,"conditions":[]}
about 35 s after the delete: Pods that exist (any phase): default=1 Failed-policy=1
{"job":"repl-default","active":1,"failed":1,"terminating":0,"conditions":[]}
{"job":"repl-failed","active":1,"failed":1,"terminating":0,"conditions":[]}
# ...
```

The default policy counts the terminating Pod as failed at once. At about 14
seconds the replacement already exists while the old Pod still terminates:
`active: 1` and `terminating: 1`, two Pods in all, which is above the Job's
`parallelism` of 1. With `podReplacementPolicy: Failed`, the old Pod stays
`terminating` with no replacement until it is `Failed`. At the 7 and 14 second
samples the `Failed` Job showed `terminating: 1` and one Pod. The message "No
resources found" comes from `kubectl get pods` for the `Failed` Job at the 21
and 28 second samples, when the old Pod was gone and the replacement did not
exist yet. The replacement appears between the 28 and 35 second samples.

These timings are approximate. The retry back-off also holds the first
replacement in both Jobs, and the first retry waits 10 seconds (see step 4b).
So the gap between the two Jobs is not the policy alone. Neither Job had a
`podFailurePolicy`. The API makes `Failed` the policy of a Job that has one,
and accepts no other value, as step 4i shows.

### 4i. What the API refuses

These three are deliberate refusals. Each Job is sent with `--dry-run=server`,
so the API validates it and stores nothing. The first Job has its Pod's
`restartPolicy` changed to `OnFailure` on the way to the API.

```bash
mkjob bad-restart 'exit 0' <<'SPEC' | sed 's/restartPolicy: Never/restartPolicy: OnFailure/' | kubectl apply --dry-run=server -n "$NS" -f -
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
mkjob bad-success 'exit 0' <<'SPEC' | kubectl apply --dry-run=server -n "$NS" -f -
  completions: 3
  successPolicy:
    rules:
      - succeededCount: 1
SPEC
mkjob bad-replacement 'exit 0' <<'SPEC' | kubectl apply --dry-run=server -n "$NS" -f -
  podReplacementPolicy: TerminatingOrFailed
  podFailurePolicy:
    rules:
      - action: Ignore
        onPodConditions: [{type: DisruptionTarget}]
SPEC
```

<!-- gate: output -->
```text
The Job "bad-restart" is invalid: spec.template.spec.restartPolicy: Invalid value: "OnFailure": only "Never" is supported when podFailurePolicy is specified
The Job "bad-success" is invalid: spec.successPolicy: Invalid value: {"Rules":[{"SucceededIndexes":null,"SucceededCount":1}]}: requires indexed completion mode
The Job "bad-replacement" is invalid: spec.podReplacementPolicy: Unsupported value: "TerminatingOrFailed": supported values: "Failed"
```

Each refusal names the rule that was broken. A `podFailurePolicy` needs
`restartPolicy: Never`. A `successPolicy` needs an Indexed Job. A
`podFailurePolicy` accepts only `podReplacementPolicy: Failed`.

The script ends with step 4j, the footprint figures in the Lab header above,
and step 4k, which deletes the namespace.

### Cited, not run

The lab did not run these. Each rests on the source named, and the stable
versions in the fields table come from the Kubernetes feature-gate pages, not
from a run.

- **`spec.managedBy`** is stable in v1.35. It hands the management of a Job
  to an external controller. See the
  [Job docs](https://kubernetes.io/docs/concepts/workloads/controllers/job/#delegation-of-managing-a-job-object-to-external-controller)
  and the
  [v1.35 release post](https://kubernetes.io/blog/2025/12/17/kubernetes-v1-35-release/).
- **Editing the resources of a suspended Job** (the feature gate
  `MutablePodResourcesForSuspendedJobs`) is beta in v1.36 and on by default.
  See the
  [Job docs](https://kubernetes.io/docs/concepts/workloads/controllers/job/#mutable-pod-resources-for-suspended-jobs).
- **`activeDeadlineSeconds` takes precedence over `backoffLimit`**, and the
  Job fails with the reason `DeadlineExceeded`. See
  [Job termination and cleanup](https://kubernetes.io/docs/concepts/workloads/controllers/job/#job-termination-and-cleanup).
- **Rules and actions that no step ran.** The `Count` action, the order of
  several rules, and a terminating policy winning over a success policy come
  from the
  [Job docs](https://kubernetes.io/docs/concepts/workloads/controllers/job/).
  The lab ran `FailJob`, `Ignore` and `FailIndex` once each.
- **The `emptyDir` check in `kubectl drain`.** The
  [`kubectl drain` reference](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_drain/)
  describes `--delete-emptydir-data`. An earlier run of the script without
  the flag stopped at that error. That run is not in the transcript.
- **The OOM kill case** in step 4d. The Pod disruption docs linked there say
  only that a Pod evicted for exceeding its container limits gets no
  `DisruptionTarget` condition. They do not name a kernel OOM kill, and the
  lab did not run one. Treat the outcome as the expected one, not a measured
  one.
- **Stable versions.** See the fields table. The v1.34 release post was not
  fetched, and the lab ran on v1.37, so it shows only that the fields work
  there.

## Job and CronJob fields that matter

**Job:**

| Field | Effect |
|---|---|
| `completions` | how many Pods must **succeed** for the Job to be Complete (default 1) |
| `parallelism` | max Pods running **at once** (default 1) |
| `completionMode` | `NonIndexed` (default) or **`Indexed`**, stable since v1.24. Each Pod gets `JOB_COMPLETION_INDEX` (0..completions-1) for partitioned, parallel work |
| `backoffLimit` | retries of failed Pods before the Job is **Failed**. Default 6, but 2147483647 when `backoffLimitPerIndex` is set. Exponential backoff between retries. An evicted or preempted Pod counts against it unless a `podFailurePolicy` `Ignore` rule matches ([step 4d](#4d-a-drain-does-not-use-up-the-budget)) |
| `activeDeadlineSeconds` | hard wall-clock cap for the *whole* Job. Exceeded: the Job's Pods are terminated and the Job is Failed. It takes precedence over `backoffLimit` (cited, not run) |
| `ttlSecondsAfterFinished` | delete the Job and its Pods this many seconds after it finishes. Stable since v1.23, and the standard cleanup mechanism |
| `podFailurePolicy` | act on a Pod failure by exit code or Pod condition, for example fail fast on a non-retriable error or ignore an infrastructure eviction. The actions are `FailJob`, `Ignore`, `Count` and `FailIndex`, and the first matching rule wins. The Pod needs `restartPolicy: Never`. Stable since v1.31. Steps [4b](#4b-without-a-policy-exit-42-uses-the-budget) to [4d](#4d-a-drain-does-not-use-up-the-budget) |
| `backoffLimitPerIndex` | a per-index retry budget for **Indexed** Jobs, so one bad index does not fail the whole Job. `maxFailedIndexes` caps how many indexes may fail, and the `FailIndex` action stops one index at once. Stable since v1.33; first available in v1.28. Steps [4e](#4e-a-budget-per-index-and-failindex) and [4f](#4f-maxfailedindexes-stops-the-job-early) |
| `successPolicy` | end an **Indexed** Job early when `succeededCount` or `succeededIndexes` is met. Stable since v1.33. [Step 4g](#4g-a-success-policy-ends-the-job-early) |
| `podReplacementPolicy` | `TerminatingOrFailed` (default) starts a replacement as soon as a Pod is terminating. `Failed` waits until it has failed. A Job with a `podFailurePolicy` accepts only `Failed`. Stable since v1.34. [Step 4h](#4h-podreplacementpolicy-failed-waits-for-the-old-pod) |
| `managedBy` | hand the Job to an external controller. Stable since v1.35. Cited, not run |
| `restartPolicy` | `OnFailure` (restart the container in place) or `Never` (a failed Pod stays Failed and the Job makes a new one). **Never `Always`**. A `podFailurePolicy` needs `Never`, and the API rejects `OnFailure` ([step 4i](#4i-what-the-api-refuses)) |

The three shapes are **one-shot** (`completions=1`, `parallelism=1`, the
migration), **fixed batch** (`completions=N` with some `parallelism`), and
**work queue** (`parallelism=N` with `completions` unset, where Pods pull from
an external queue and the Job is done when the queue is drained). **Indexed**
Jobs add a stable per-Pod index for static work partitioning.

**CronJob:**

| Field | Effect |
|---|---|
| `schedule` | standard cron (`m h dom mon dow`), or a macro such as `@hourly` |
| `timeZone` | IANA zone the schedule is read in. Stable since v1.27. Default: the controller's zone |
| `concurrencyPolicy` | `Allow` (default, runs may overlap), **`Forbid`** (skip a run while the previous one is still going; its tick can still start a Job when that one ends, inside `startingDeadlineSeconds`), or `Replace` (stop the running Job and start a new one) |
| `startingDeadlineSeconds` | if a scheduled time was missed, start only within this many seconds. Otherwise count the tick as missed |
| `successfulJobsHistoryLimit` / `failedJobsHistoryLimit` | finished Jobs kept. Defaults 3 and 1 |
| `suspend` | `true` pauses scheduling without deleting the CronJob |

## How it works under the hood

- **The Job controller tracks success and failure, not "running".** It creates
  Pods up to `parallelism`, counts succeeded Pods toward `completions`, and
  counts failed Pods toward `backoffLimit`, unless a `podFailurePolicy` rule
  says `Ignore`, with exponential backoff between retries. It sets
  `FailureTarget` or `SuccessCriteriaMet` first. It sets the terminal
  `Failed` or `Complete` condition only after every Pod has ended (since
  v1.31), and that terminal condition is the result to alert on. Unlike a
  Deployment, a Pod that exits successfully is the goal, not a fault to
  undo.
- **`ttlSecondsAfterFinished` is garbage collection by a dedicated controller.**
  Finished Jobs and their Pods stay by default, so you can read logs and exit
  codes. The TTL controller deletes them once the timer runs out. Without a TTL,
  or history limits on a CronJob, finished Jobs and Pods accumulate, and the
  namespace fills with objects nobody reads.
- **Indexed completion.** With `completionMode: Indexed`, each Pod gets a
  `JOB_COMPLETION_INDEX`. The Job is Complete only when every index from 0 to
  N-1 has had a successful Pod. This shards batch work across Pods without an
  external queue.
- **A CronJob only creates Jobs.** On each tick the CronJob controller
  instantiates a Job from `jobTemplate`. All run-to-completion behavior comes
  from that Job. `concurrencyPolicy` decides what happens when the previous Job
  is still running at the next tick. `startingDeadlineSeconds` decides whether
  a missed run still starts when the controller recovers, or is skipped as late.
- **Migrations belong in a Job ordered before the rollout.** An init container
  runs on every Pod start, so N replicas race the same migration. A Job runs
  once, and the pipeline holds the Deployment back until it succeeds. A
  backward-compatible (expand, then contract) change lets the rolling update
  run while both schema versions exist.
  [Part 07](../07-delivery/03-cicd-pipeline.md) builds that pipeline.
- **It is not a precise scheduler.** The CronJob controller polls, so a Job is
  created shortly after the scheduled instant, not on it. A controller outage
  longer than `startingDeadlineSeconds` means the ticks are missed. CronJobs
  are for "roughly at 03:00 daily", not for real-time timing.

## Quick Reference

```sh
kubectl get job,cronjob -n <NS>
kubectl get job <J> -n <NS> -o jsonpath='{.status.conditions}'   # FailureTarget or SuccessCriteriaMet, then Failed or Complete
kubectl logs -n <NS> job/<J>                                     # Job Pod logs
kubectl create job <NAME> -n <NS> --from=cronjob/<CJ>            # run a CronJob now
kubectl get cronjob <CJ> -n <NS> -o wide                         # schedule, last run
kubectl patch cronjob <CJ> -n <NS> -p '{"spec":{"suspend":true}}'  # pause
kubectl delete job <J> -n <NS>                                   # or let the TTL do it
kubectl auth can-i create jobs -n <NS> --as=system:serviceaccount:<NS>:<SA>
kubectl drain <NODE> --pod-selector=<SEL> --delete-emptydir-data  # evict only the matching Pods
kubectl uncordon <NODE>                                          # undo the cordon
```

For a new batch workload, copy the Job in step 2 or the CronJob in step 3.
Change the name, the image, the command and the schedule. Keep the
ServiceAccount, the `automountServiceAccountToken: false` line and both
`securityContext` blocks.

A complete Job that carries the pattern in the checklist below is shown next.
It has an `Ignore` rule on `DisruptionTarget`, a `FailJob` rule on an exit
code, a retry budget, a deadline and a TTL. **The lab did not run this
manifest.** The lab ran one rule per Job, so it never showed two rules in one
Job, or an `Ignore` rule next to a deadline. The rules are checked in order
and the first match wins, per the
[Job docs](https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-failure-policy).

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: nightly-export
  namespace: bookstore
  labels:
    app: nightly-export
spec:
  backoffLimit: 3                    # three retries, so up to four failed Pods
  activeDeadlineSeconds: 900         # stops the Job even while Ignore keeps the count at zero
  ttlSecondsAfterFinished: 600
  podFailurePolicy:
    rules:
      - action: Ignore               # a drain or preemption is not the Job's fault
        onPodConditions:
          - type: DisruptionTarget
      - action: FailJob              # exit 42 means bad input, and a retry cannot fix it
        onExitCodes:
          containerName: main
          operator: In
          values: [42]
  template:
    metadata:
      labels:
        app: nightly-export
    spec:
      restartPolicy: Never           # a podFailurePolicy needs Never
      serviceAccountName: batch-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: main
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
          command: ["/bin/sh", "-c", "echo exporting; sleep 5"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
```

The ServiceAccount `batch-sa` is the one step 4a creates in its own namespace.
Create it in `bookstore` first, with the token mount off.

Checklist:

- [ ] `restartPolicy` is `Never` or `OnFailure`, never `Always`
- [ ] A ServiceAccount of its own, with `automountServiceAccountToken: false`
  and no RoleBinding unless the Job calls the API
- [ ] The full baseline on the Pod and on the container
- [ ] `backoffLimit` and `activeDeadlineSeconds` bound retries and runtime
- [ ] A `podFailurePolicy` with `Ignore` on `DisruptionTarget` for Jobs on
  spot or drained nodes, and `FailJob` for exit codes that retrying cannot fix.
  An ignored failure is not counted, so keep `activeDeadlineSeconds`
- [ ] `ttlSecondsAfterFinished` on Jobs, and history limits on CronJobs
- [ ] `concurrencyPolicy`, `startingDeadlineSeconds` and `timeZone` on CronJobs
- [ ] Steps are idempotent, and migrations run as a Job before the rollout
- [ ] Credentials come from a Secret, by `secretKeyRef`

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is `restartPolicy: Always` invalid for a Job, and what is the practical difference between `OnFailure` and `Never`?**
    <details><summary>Show answer</summary>

    `Always` means "this should run forever", which contradicts the Job's run-to-completion semantics. With `OnFailure`, the kubelet restarts the same container in place on failure, which keeps the Pod identity. With `Never`, a failed Pod stays Failed and the Job controller creates a new Pod, so each attempt keeps its own logs. Both honor `backoffLimit`. The choice is between in-place restart and a fresh Pod (see the Mental model and the Job fields table).

    </details>

2. **A teammate puts the schema migration in an `initContainer` on the catalog Deployment, so it runs before the app starts. What is wrong with that, and what is the right pattern?**
    <details><summary>Show answer</summary>

    The init container runs on every Pod start, on every replica, and on every restart. N replicas race the same migration, and every rollout runs it again. The right pattern is a Job that runs once and is ordered before the rollout, or a Helm pre-install or pre-upgrade hook. The pipeline holds the Deployment until the Job succeeds. A rolling update between two schema versions also needs an expand-then-contract change to be safe (see How it works under the hood).

    </details>

3. **A CronJob has `schedule: "*/5 * * * *"` and `concurrencyPolicy: Forbid`. A run starts at 12:00 and takes 8 minutes. What happens at 12:05 and 12:10?**
    <details><summary>Show answer</summary>

    At 12:05 the previous Job is still running, so `Forbid` skips that run and
    creates no Job. The tick is not recorded as scheduled, though. At 12:08 the
    12:00 Job completes, and with no deadline set the controller starts a Job for
    the 12:05 tick then. If that Job is still running at 12:10, the 12:10 tick is
    skipped too. Use `Allow` if you want overlap, and `Replace` if the new run
    should stop the old one. A tight schedule with a long job needs this choice
    made on purpose (see the CronJob fields table).

    </details>

4. **The cleanup controller is down from 02:00 to 04:00. The schedule is `0 3 * * *` and `startingDeadlineSeconds: 300`. What happens when the controller recovers, and why is that the right design?**
    <details><summary>Show answer</summary>

    At 04:00 the controller checks whether the 03:00 tick is still within 300
    seconds of its scheduled time. It is 60 minutes late, so that run is skipped
    and no Job starts for it. The next run is the following 03:00. Without
    `startingDeadlineSeconds`, the controller would start one Job for the 03:00
    tick at 04:00, an hour late. The deadline exists to skip that run (see
    How it works under the hood).

    </details>

5. **Hands-on extension: apply the `db-migrate` Job again while it still exists, and again after the TTL has deleted it. What happens each time, and what does that teach about re-runs?**
    <details><summary>What you should see</summary>

    While the Job exists, the apply reports no change. The Job's Pod template cannot change in place, so Kubernetes keeps the finished Job and does not run it again. After the TTL has deleted it, the same apply creates a new Job with the same name, and the migration runs again. That is safe only because of `CREATE TABLE IF NOT EXISTS`. A pipeline that migrates on every release should give each run a unique name, as Helm hooks do, instead of relying on the TTL timing (see step 2 and step 4).

    </details>

6. **A teammate says: "`migrate-sa` has no RoleBinding, so the cleanup CronJob cannot delete any rows." What is wrong with that?**
    <details><summary>Show answer</summary>

    RBAC decides which API calls the ServiceAccount may make. The cleanup deletes rows through the database login in `db-credentials`, and that login is the superuser the official image creates from `POSTGRES_USER`. Postgres does not ask Kubernetes RBAC what it may do. The row deletion is allowed by the database, not by the ServiceAccount. Narrowing it takes a database role with only the grants the cleanup needs, such as `DELETE` on `orders`. This chapter does not build that role.

    </details>

7. **A Job has `backoffLimit: 0` and an `Ignore` rule on `DisruptionTarget`. A node drain evicts its Pod. What does the Job status show? What changes if the Pod is OOM-killed instead?**
    <details><summary>Show answer</summary>

    The eviction sets a `DisruptionTarget` condition with the reason `EvictionByEvictionAPI`. The `Ignore` rule keeps that Pod out of the `backoffLimit` count, so the Job creates a replacement and completes. In step 4d the status showed `succeeded: 1`, no `failed` field, and `Complete/CompletionsReached`. An OOM kill is a container failure, not a disruption, so it should set no `DisruptionTarget` condition and the rule should not match. The failure would then count, and with `backoffLimit: 0` the Job would fail at once. Step 4d did not run an OOM case, so this half rests on the Pod disruption docs, not on the lab.

    </details>

8. **An Indexed Job has `completions: 6`, `backoffLimitPerIndex: 1` and `maxFailedIndexes: 3`. Indexes 1 and 3 always exit 1, and no rule matches. How many failed Pods are there, which indexes are listed, and what is the reason?**
    <details><summary>Show answer</summary>

    Each failing index gets one retry, so each produces two failed Pods, four in all. In step 4e index 1 produced two. `failedIndexes` lists `1,3`. Two failed indexes do not exceed `maxFailedIndexes: 3`, so the Job ends `Failed` with the reason `FailedIndexes` once the other indexes finish. A fourth failed index would exceed the limit and end the Job with `MaxFailedIndexesExceeded` (see step 4f).

    </details>

9. **Why does a Job with a `podFailurePolicy` accept only `podReplacementPolicy: Failed`? What does the Job do while the old Pod sits in its grace period?**
    <details><summary>Show answer</summary>

    The API defaults `podReplacementPolicy` to `Failed` for such a Job and accepts no other value. It refused `TerminatingOrFailed` in step 4i with `supported values: "Failed"`. With `Failed`, the Job creates a replacement only once the old Pod has failed. While the old Pod sits in its grace period, the Job reports it under `terminating` and creates no replacement. The `repl-failed` Job in step 4h set `podReplacementPolicy: Failed` explicitly and had no `podFailurePolicy`, so its timings show the `Failed` policy, not a `podFailurePolicy` Job. It showed `terminating: 1` and no `active` Pod at the 7 and 14 second samples, and it never had more than one Pod.

    </details>

10. **Hands-on extension: in the step 4g script, change the `case` so that indexes 0, 1 and 4 exit 0 (`0|1|4) exit 0;;`), and replace `succeededCount: 2` with `succeededIndexes: "4"`. Before you apply it, predict which Pods survive.**
    <details><summary>What you should see</summary>

    This run is not in the transcript. Only index 4 satisfies the rule, however many other indexes succeed. Index 4 exits at once, so the rule is met at once and the Job ends with `SuccessCriteriaMet/SuccessPolicy`. The Pods for indexes 2 and 3 are stopped. The Pods for indexes 0, 1 and 4 all exit 0 at once, so they should be listed as `Succeeded`. Compare your prediction with the Pod list. The point is the difference between `succeededCount`, which counts successes, and `succeededIndexes`, which names the indexes that matter.

    </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.17, "Running finite workloads with
  Jobs and CronJobs"**: completions and parallelism, backoff, indexed Jobs,
  CronJob scheduling and concurrency.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Batch Job* (ch.7) and
  *Periodic Job* (ch.8)**: when run-to-completion and scheduled work are the
  right model, and how to make them reliable.
- Official:
  <https://kubernetes.io/docs/concepts/workloads/controllers/job/> and
  <https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/>.
- [Configure a Security Context for a Pod or Container](https://kubernetes.io/docs/tasks/configure-pod-container/security-context/)
  and [Pod Security admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/),
  for the fields this chapter reuses.
- **Failure rules in the Job docs**: the sections Pod failure policy, Backoff
  limit per index, Success policy, Pod replacement policy and Terminal Job
  conditions at
  <https://kubernetes.io/docs/concepts/workloads/controllers/job/>.
- **The task page that steps 4c and 4d follow**:
  <https://kubernetes.io/docs/tasks/job/pod-failure-policy/>.
- **Pod disruption conditions**, the `DisruptionTarget` reasons:
  <https://kubernetes.io/docs/concepts/workloads/pods/disruptions/#pod-disruption-conditions>.
- **`kubectl drain`**:
  <https://kubernetes.io/docs/reference/kubectl/generated/kubectl_drain/>.
- **Graduations**: `backoffLimitPerIndex` and `successPolicy` became stable in
  v1.33 (<https://kubernetes.io/blog/2025/04/23/kubernetes-v1-33-release/>).
  `podReplacementPolicy` became stable in v1.34, which the feature-gates page
  lists at
  <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/>.
  `spec.managedBy` became stable in v1.35
  (<https://kubernetes.io/blog/2025/12/17/kubernetes-v1-35-release/>). The lab
  did not run `managedBy`.
