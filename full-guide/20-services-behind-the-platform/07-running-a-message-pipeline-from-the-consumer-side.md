# Running a message pipeline from the consumer side

> A consumer reads a topic, changes a database and commits an offset. It can
> fall behind, repeat work or stop on one record while its process stays up.
> This chapter makes one consumer do each of those against one broker and one
> database, and then controls it.

**Estimated time:** ~30 min read, ~25 min hands-on (the lab is scripted)

**Tier:** A (containers only, no cluster). Run it only against machines and
brokers you own.

**Prerequisites:**

- [Part 13 ch.06][c1306]: acknowledgements, the outbox, committing after the
  work, deduplication by key
- [Part 06 ch.04][c0604]: autoscaling
- [Part 02 ch.08][c0208]: retry budgets
- [Chapter 20.01](01-a-go-service-that-survives-production.md) and
  [chapter 20.02](02-writes-that-stay-correct.md) (shutdown and idempotent
  writes)
- a local Docker engine and `openssl`

**You'll know after this:**

- read lag per partition, in messages and in seconds
- say why one hot key or one slow batch holds a partition back
- end a rebalance loop by bounding the work of a poll
- tell a bad message from a dependency that is down, and replay dead letters
- refuse a changed event instead of reading a zero
- stop a consumer so that the next one repeats little or nothing

<!-- tags: kafka, consumers, consumer-lag, dead-letter-queue, idempotency, rebalancing, schema-evolution, franz-go, reliability, devsecops -->

## Why this exists

The consumer is the part of an event pipeline that turns an event into a
change: it writes a row, moves money or calls another service. When it is slow,
cannot read a record or retries without a limit, nothing has to crash. Its
partition waits behind one record, and the lag grows until someone looks.

This chapter is for the team that owns that consumer: it writes the handler,
sets the retry rules, runs the dead letter topic and watches the lag. Running
the brokers is out of scope. [Chapter 13.06][c1306] covers acknowledgements,
in-sync replicas, the outbox, committing after the work and deduplication by
key, and [13.05][c1305] covers change capture. This chapter links to them
instead of repeating them. A process of several steps that must wait for days
or be undone is in [20.08](08-a-process-that-takes-days.md).

## Mental model

For each partition, a consumer group keeps one number on the broker: the
**committed offset**, which is where the next owner of the partition starts.
The Java client's documentation says it should be the offset of the next
message the application will read ([KafkaConsumer][kjava]). The client also
has a **position**, the next record it hands to your code. The records between
the two are taken but not confirmed. If the consumer stops there, they come
again, so the handler must give the same result when it sees a record twice.

A partition is read by one consumer of a group at a time
([Kafka design][kdesign]). More members share the partitions out. They do not
make one partition faster, and a member beyond the partition count gets none.

The group also has to decide whether a member is alive. There are two tests,
and they fail differently.

- **Heartbeats.** A member that sends none for the session timeout is removed.
  This catches a dead process.
- **Progress.** A member whose batch takes too long is removed although its
  heartbeats continue. The Java client's limit is `max.poll.interval.ms`, the
  longest delay allowed between two `poll()` calls ([consumer
  configs][kcfg]). The Go client used here, franz-go, has no such setting.
  With `BlockRebalanceOnPoll` it holds a rebalance while a batch is being
  processed, and the **rebalance timeout** (60 s by default) removes a member
  that holds it too long. Kafka uses the largest rebalance timeout of all
  members ([kgo][fkgo]).

  The clock starts only when a rebalance does. If nothing joins or leaves the
  group, a member with a hung handler keeps sending heartbeats and keeps its
  partitions for as long as it hangs. The delay alert and the per-attempt
  deadline are what catch it.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A message that always fails blocks its partition | Bounded attempts, then a dead letter topic and an alert | [02.08][c0208] |
| An outage sends good messages to the dead letter topic | Pause when the dependency is down | [02.08][c0208] |
| A dead letter leaks a token, or is readable by too many | Copy no other header and no error text; give the topic the source's access rules | [13.06][c1306] |
| A forged header makes a replay write to another topic | Ignore such headers on the source topic; replay only to listed topics | [13.06][c1306] |
| A replay repeats side effects | Dry run first, replay after the fix, deduplicate by event ID | [13.06][c1306] |
| A renamed field is read as zero, with no error | A schema per release and a compatibility test in CI | [15.07][c1507] |
| A slow batch makes the group repeat the same work for ever | Bound the work of a poll; fit it inside the rebalance timeout | [rebalance protocol][kreb] |

## Diagrams

The pipeline. The offset is committed last, after the effect or after the
message is safely somewhere else.

```text
  orders topic
  +------+------+------+
  |  p0  |  p1  |  pn  |   each partition has one owner in the group
  +--+---+--+---+--+---+
     |      |      |
     v      v      v
  +--------------------------+
  | consumer                 |
  |  1. fetch                |
  |  2. write the effect     |-----> PostgreSQL
  |  3. commit the offset    |
  +------------+-------------+
               |  bad message, or attempts used up
               v
          orders.dlq ---> replay: by hand, after the fix,
                          rate-limited, deduplicated by event ID
```

The slow-batch loop. No step in it crashes a process.

```text
  poll() returns a batch
          |
          v
  the handler works through it   <-------------------+
          |                                          |
          v                                          |
  another member needs a rebalance, and the batch    |
  takes longer than the group waits                  |
          |                                          |
          v                                          |
  the slow member is removed; its commit is refused  |
          |                                          |
          v                                          |
  the uncommitted records are delivered again -------+
```

## Hands-on: one consumer, the ways it falls behind and fails

**Run it with its script.** The blocks below show what
[labs/20-07.sh](../examples/security-lab/labs/20-07.sh) runs, so do not paste
them as they stand.

The consumer is a Go module in [`examples/services/consumer/`][src]. The lab is
one script, [`20-07.sh`][script]. From the repository root:

```bash
bash full-guide/examples/security-lab/labs/20-07.sh
```

It creates its own containers, volume, network and two images, all named
`p20-07-*`, and removes them when it exits. It refuses to run against a remote
Docker engine. The network is internal and no port is published. The broker,
the database and the consumer run as non-root users, and every container has a
read-only root filesystem, no capabilities and `no-new-privileges`. One broker
with no TLS and no authentication is for this lab only:
[13.06][c1306] shows three brokers with TLS, client certificates and
ACLs.

The command blocks below are what the script prints as it runs them. Names
such as `client`, `consume`, `val`, `sql`, `kt`, `logs`, `drain` and
`takeover` are shell functions defined in the script, so read them there.
`client lag` and
`client replay` are subcommands of the program. The output blocks come from the
[recorded transcript][transcript] of one [run][run] on a GitHub-hosted runner
with 4 vCPU and about 16 GiB of memory. A line `# ...` marks lines left out.
Compare timings only within that run.

### Lab header

- **Kafka 4.4.0** ([announced 2026-10-22][kann]), `apache/kafka`, KRaft mode.
- **PostgreSQL 16.16** and **Prometheus 3.17.0**.
- **Go 1.26.12**, with the runtime base distroless `static-debian12:nonroot`.
- **[franz-go][fgo] 1.22.5** and its `kadm` package: a maintained client in
  pure Go, so the binary is static, with cooperative and KIP-848 groups.

Every image is pinned by digest in the script and the Dockerfile.

The footprint of the recorded run, at its end:

<!-- gate: output -->
```text
p20-07-cF memory 18.62MiB / 128MiB
p20-07-kafka memory 484.1MiB / 1.5GiB
p20-07-db memory 31.59MiB / 512MiB
peak of p20-07-kafka, page cache included: 642 MiB
peak of p20-07-db, page cache included: 40 MiB
```

Prometheus used 36 MiB and the lag exporter 8 MiB at the step where they run.
The `apache/kafka` image is 705 MB, PostgreSQL 435 MB, Prometheus 401 MB and
the consumer 38.4 MB. The lab needs about 4 GB of disk.

**What did not work the first time.** The rebuild check failed even with its
answer in place: 2 of the 20 events it counted as good belonged to customers
it had itself put on hold. And one program plays every release here, so the
"release 1" consumer could read the new field name until the code was made to
drop it, which hid the silent zero of step 9.

### Step 1: one broker, a database and the program

The script builds the image first, and the build fails if `gofmt`, `go vet` or
`go test -race` fails. The tests need no broker container and no database:
they cover order per key, which offsets may be committed, the error classes,
with [`testing/synctest`][go125] the backoff without real sleeps, and, against
franz-go's in-process `kfake` broker, the header rules, a refused replay and
the pause. Then it starts the database and the broker and checks them:

```bash
kt kafka-topics --version
val "SELECT version()"
docker image ls --format '{{.Repository}} {{.Size}}' "$IMG"
val "SELECT rolname || ' superuser=' || rolsuper FROM pg_roles WHERE rolname = 'app'"
```

<!-- gate: output -->
```text
4.4.0
PostgreSQL 16.16 on x86_64-pc-linux-musl, compiled by gcc (Alpine 15.2.0) 15.2.0, 64-bit
p20-07-consumer 38.4MB
app superuser=false
```

The last line matters. The program connects as `app`, which may read two
tables and may read and insert into two others. A superuser would bypass those
limits, so a bug in the handler could reach every table.

### Step 2: lag, per partition and in seconds

Four partitions, five consumers in the group `payments`, 20 ms of work per
event, and 6000 events at 200 a second, half of them for one customer.
**Predict:** after 30 seconds, what does the total lag say, what does each
partition say, and what does the fifth consumer do?

```bash
kt kafka-consumer-groups --describe --group payments --members | awk '$1=="payments" {print "member " ++n, "partitions=" $(NF)}'
```

<!-- gate: output -->
```text
member 1 partitions=1
member 2 partitions=1
member 3 partitions=0
member 4 partitions=1
member 5 partitions=1
```

One of the five members holds nothing. It takes over if another member
leaves, and adds no throughput while the topic has four partitions.

```bash
client lag -group payments -topic orders
```

<!-- gate: output -->
```text
partition  committed        end lag_messages  delay_seconds
0                743        743            0            0.0
1                668        668            0            0.0
2               1245       3504         2259           17.9
3                697        697            0            0.0
total lag_messages: 2259
```

- `committed` is where the group would restart. `end` is the offset the next
  new record will get. `lag_messages` is the difference.
- `delay_seconds` is the age of the oldest record not yet committed, from the
  record's timestamp. That is the time the producer created it, unless the
  topic sets [`message.timestamp.type`][ktopic] otherwise.

The table shows only the committed side. A consumer's position runs ahead of it
during a batch, and those records still count as lag.

**Alert on the seconds.** The same 2259 messages are a long wait on a quiet
topic and a short one on a busy topic. The delay says how long the oldest event
has been waiting, which is what a customer notices, at any traffic rate.

**Read it per partition.** A total of 2259 could be four partitions each a
little behind. Here it is one partition with the whole backlog and three at
zero.

The command runs outside the consumers ([`lag.go`][lag]), because a consumer
that is stuck or gone cannot report that it is. The same program serves these
two numbers to Prometheus as an exporter.

This reader assumes every offset holds a record. On a topic written with
transactions, or a compacted one, it times out; use a lag exporter that handles
both.

When the producer has finished:

```bash
client lag -group payments -topic orders
kt kafka-consumer-groups --describe --group payments | awk '$2=="orders" {print "partition=" $3, "committed=" $4, "end=" $5, "lag=" $6}'
```

<!-- gate: output -->
```text
partition  committed        end lag_messages  delay_seconds
0                793        793            0            0.0
1                715        715            0            0.0
2               1345       3748         2403           19.2
3                744        744            0            0.0
total lag_messages: 2403
partition=0 committed=793 end=793 lag=0
partition=1 committed=715 end=715 lag=0
partition=3 committed=744 end=744 lag=0
partition=2 committed=1445 end=3748 lag=2303
```

Partition 2 holds 3748 of the 6000 events. Its committed offset moves, so the
consumer works; it gets more than it can do. Kafka's own tool, run a moment
later, shows the same partition with 100 more done. It shows messages and no
seconds.

### Step 3: one hot key, and workers per key

The record key picks the partition, and order holds inside a partition. So the
events of one customer stay in order, and one busy customer stays on one
partition. More consumers cannot split it. There are two choices.

| Choice | What you give up |
|---|---|
| A finer key, such as the order ID | Order between the events of one customer. Only for events that do not depend on each other |
| Workers inside the consumer, one queue per key hash | Order between keys, and a simple commit. One key still has one worker |

The lab takes the second ([`batch.go`][batch]). The difficulty is the commit: an
offset says that everything before it is done, but a worker can finish record 7
before record 6. So the consumer commits only up to the first unfinished
record, in each partition:

```go
n := 0
for n < len(records) && b.done[records[n]] {
    n++
}
if n > 0 {
    commit = append(commit, records[n-1])
}
```

A record finished after a gap is not committed and may be delivered again,
which the handler must absorb.

**Predict** three times: 1000 waiting events of 20 ms each in one partition,
with one worker, with 16 workers over 200 customers, and with 16 workers when
every event is for one customer.

```bash
drain bulkserial 1 -keys 200
drain bulkpool 16 -keys 200
drain bulkhot 16 -hot 1
```

<!-- gate: output -->
```text
bulkserial, workers=1: 21.3 s from the first attempt to the last effect
customers with an event applied out of order: 0
bulkpool, workers=16: 1.6 s from the first attempt to the last effect
customers with an event applied out of order: 0
bulkhot, workers=16: 21.3 s from the first attempt to the last effect
customers with an event applied out of order: 0
```

One worker needs about 1000 x 20 ms = 20 s. An even split over 16 would take
1.25 s; the run took 1.6 s, and keys do not split evenly. With one key, 15
workers have nothing to do. No customer had an event applied out of order in
any run.

### Step 4: a slow batch and the rebalance loop

40 events, one second of work each, up to 40 records per poll and a rebalance
timeout of 10 seconds. Member B joins 5 seconds after member A.
**Predict:** how many attempts are there for 40 events after 105 seconds?

This step is deliberate.

```bash
slow_loop slow40 -max-records 40
```

<!-- gate: output -->
```text
after 25 s: attempts=37 distinct_events=26 applied=25
after 45 s: attempts=71 distinct_events=40 applied=40
after 65 s: attempts=96 distinct_events=40 applied=40
after 85 s: attempts=136 distinct_events=40 applied=40
after 105 s: attempts=165 distinct_events=40 applied=40
01:30:57 [A] partitions assigned: [0 1 2 3]
01:31:03 [A] a rebalance is waiting for this batch to finish
01:31:12 [B] partitions assigned: [0 1 2 3]
01:31:37 [A] commit of 40 records refused: UNKNOWN_MEMBER_ID: The coordinator is not aware of this member.
01:31:37 [A] fetch partition 0: unable to join group session: UNKNOWN_MEMBER_ID: The coordinator is not aware of this member.
01:31:37 [A] partitions lost: [0 1 2 3]
01:31:39 [B] a rebalance is waiting for this batch to finish
01:31:47 [A] partitions assigned: [0 1 2 3]
01:31:52 [B] commit of 40 records refused: UNKNOWN_MEMBER_ID: The coordinator is not aware of this member.
# ...
total lag_messages: 40
```

A starts a 40-second batch. B asks to join, A does not answer within 10 s, and
the group goes on without it. When A finishes, its commit is refused. A joins
again, and now B is the one holding a batch too long. All 40 events had their
effect by 45 s, and the database deduplicated the rest, but no commit ever
succeeded: 165 attempts and a lag of 40. Each member's log shows a consumer
that is busy.

**The fix** is a poll that can finish inside the timeout. Here 5 records of
1 s take 5 s.

```bash
slow_loop slow5 -max-records 5
```

<!-- gate: output -->
```text
after 25 s: attempts=31 distinct_events=31 applied=30
after 45 s: attempts=40 distinct_events=40 applied=40
after 65 s: attempts=40 distinct_events=40 applied=40
after 85 s: attempts=40 distinct_events=40 applied=40
after 105 s: attempts=40 distinct_events=40 applied=40
01:32:48 [A] partitions assigned: [0 1 2 3]
01:32:53 [A] batch of 5 took 5s
01:32:55 [A] a rebalance is waiting for this batch to finish
01:32:58 [A] a rebalance is waiting for this batch to finish
01:32:58 [A] batch of 5 took 5s
01:33:03 [A] batch of 5 took 5s
01:33:03 [A] partitions revoked: [3 2]
01:33:05 [A] a rebalance is waiting for this batch to finish
01:33:05 [B] partitions assigned: [2 3]
# ...
total lag_messages: 0
```

40 attempts for 40 events, and the partitions moved between batches.

Size it for the worst case, not the usual one. Each message has a deadline per
attempt (`-timeout`, 5 s by default) and a few attempts with a backoff between
them ([`retry.go`][retry]). Records times that worst case is what must fit
inside the rebalance timeout. A longer timeout is the other lever. Its price is
that, once a rebalance starts, the group waits longer for a member that is
stuck.

The program's defaults do not meet this rule: 100 records, three attempts of
5 s and one worker can take about 26 minutes, against a 60 s timeout. Set
`-max-records`, `-attempts` and `-timeout` for your handler before you use it.

**What newer protocols change.** With cooperative rebalancing, the franz-go
default, only the partitions that move are revoked, as `[3 2]` were above. The
KIP-848 `consumer` protocol has been generally available since Kafka 4.0 and is
enabled on brokers by default; the Java client still defaults to `classic`
([rebalance protocol][kreb], [configs][kcfg]). With it, the session timeout and
heartbeat interval become broker settings. franz-go opts in with
`ServerSideBalancer()`, and its [changelog][fchg] advises Kafka 4.3 or later.
**Predict:** with 40 records again, does it end the loop?

```bash
slow_loop slow848 -max-records 40 -next-gen
```

<!-- gate: output -->
```text
after 25 s: attempts=31 distinct_events=26 applied=25
after 45 s: attempts=66 distinct_events=40 applied=40
after 65 s: attempts=91 distinct_events=40 applied=40
after 85 s: attempts=122 distinct_events=40 applied=40
after 105 s: attempts=151 distinct_events=40 applied=40
01:34:37 [A] partitions assigned: [0 1 2 3]
01:34:47 [A] a rebalance is waiting for this batch to finish
01:34:57 [B] partitions assigned: [0 1 2 3]
01:35:17 [A] commit of 40 records refused: UNKNOWN_MEMBER_ID: The coordinator is not aware of this member.
01:35:17 [A] partitions lost: [0 1]
01:35:17 [A] partitions revoked: [3 2]
# ...
total lag_messages: 40
```

It does not. A batch that takes four times the timeout is too long under
either protocol.

### Step 5: a message that always fails

One partition holds 5 good events, one for a customer that does not exist, and
20 good ones behind it. The consumer runs with `-attempts 0`, which retries for
ever. **Predict:** how many events are applied after a minute?

This step is deliberate. The first reading is 15 seconds in:

```bash
val "SELECT 'applied=' || count(*) FROM applied"
val "SELECT 'attempts on the bad event=' || count(*) FROM work_log WHERE event_id = 'unknown-0'"
client lag -group poison -topic poison
```

<!-- gate: output -->
```text
applied=5
attempts on the bad event=13
partition  committed        end lag_messages  delay_seconds
0                  0         26           26           16.0
total lag_messages: 26
```

A minute later:

```bash
val "SELECT 'attempts on the bad event=' || count(*) FROM work_log WHERE event_id = 'unknown-0'"
client lag -group poison -topic poison
alerts
```

<!-- gate: output -->
```text
attempts on the bad event=52
partition  committed        end lag_messages  delay_seconds
0                  0         26           26           76.3
total lag_messages: 26
ALERTS{alertname="ConsumerDelayHigh", alertstate="firing", partition="0"} => 1
```

The process is up and busy. The 20 events behind the bad one wait, and nothing
is committed. A restart reads the same record again.

### Step 6: bounded attempts, a dead letter topic and an alert

The consumer now sorts each failure into one of three kinds
([`errors.go`][errors]):

| Kind | Examples | What happens |
|---|---|---|
| Bad | malformed, schema refusal, SQLSTATE class 22 or 23 | One attempt, then dead letter |
| Temporary | a timeout, a provider answering 503 | Three attempts with backoff and jitter, then dead letter |
| Down | the database cannot be reached | No dead letter. The consumer pauses (step 8) |

After the 26 records of step 5, the lab adds a truncated payload, an event whose
payment provider answers 503 (`held-0`) and, after it, a good event of the same
customer (`later-0`).

```bash
val "SELECT 'applied=' || count(*) FROM applied"
logs c1 | grep 'sent to'
letters poison.dlq 3
prom_get p20-07-c1:9100/metrics | grep -v ' 0$'
client lag -group poison -topic poison
```

<!-- gate: output -->
```text
applied=26
[c1] 2026/12/24 01:37:54 partition 0 offset 5: constraint after 1 attempts, sent to poison.dlq
[c1] 2026/12/24 01:37:55 partition 0 offset 26: malformed after 1 attempts, sent to poison.dlq
[c1] 2026/12/24 01:37:56 partition 0 offset 27: temporary after 3 attempts, sent to poison.dlq
origin.topic:poison,origin.partition:0,origin.offset:5,error.class:constraint,attempts:1    cust-unknown    {"schema_version":1,"event_id":"unknown-0","customer":"cust-unknown","amount_cents":100}
origin.topic:poison,origin.partition:0,origin.offset:26,error.class:malformed,attempts:1    null    {"schema_version":1,
origin.topic:poison,origin.partition:0,origin.offset:27,error.class:temporary,attempts:3    cust-7  {"schema_version":1,"event_id":"held-0","customer":"cust-7","amount_cents":100}
# TYPE consumer_dead_letters_total counter
consumer_dead_letters_total{class="constraint"} 1
consumer_dead_letters_total{class="malformed"} 1
consumer_dead_letters_total{class="temporary"} 1
partition  committed        end lag_messages  delay_seconds
0                 29         29            0            0.0
total lag_messages: 0
```

26 applied and 3 set aside make the 29 records, and the lag is 0.

A dead letter ([`deadletter.go`][dl]) keeps the key and the payload byte for
byte. It adds where the message came from, the error class and the number of
attempts. It copies **no other header and no error text**, because either can
carry a token, a password or part of the payload. The payload itself is still
there, so give the dead letter topic the same access rules as its source and
set its retention on purpose.

A header is input from whoever may write to the topic. So the consumer drops
`origin.*` headers on anything it did not read from its own retry topic, and
builds them from the record. Otherwise a producer could forge an origin and
choose where a replay writes. Limit who may write each topic with Kafka ACLs
([13.06][c1306]).

The lab shows the forged header at the end of step 7, while a consumer of
`poison` is still running. It is deliberate: a truncated payload that claims to
come from `payouts`.

```bash
printf 'origin.topic:payouts\t{"schema_version":1,\n' | kt kafka-console-producer --topic poison --reader-property parse.headers=true
sleep 5; letters poison.dlq "$(end poison.dlq)" | tail -1
```

<!-- gate: output -->
```text
origin.topic:poison,origin.partition:0,origin.offset:36,error.class:malformed,attempts:1    null    {"schema_version":1,
```

The dead letter names `poison`, the topic the record was read from.

The consumer publishes the dead letter first and commits second. A crash
between the two publishes it twice; the other order could lose it. If the
publish fails, the offset is not committed and the record is read again. What
you give up is order: the key's later events now run before the failed one.

Public code with the same idea, on NATS JetStream, chose differently. In
forgepoint, [`routeToDLQ`][dlq] publishes only the payload, and if that publish
fails it drops the message. Its test [`TestDLQ_AfterMaxRetries`][dlqt] covers
the path after the last retry. Whichever you choose, choose it on purpose.

**The alert** fires on the first dead letter of a class, not on a rate, since
each one is an event that did not take effect. [`increase()`][inc] cannot see a
rise in a series that first appears with the value 1. So every class starts at
0 when the process starts. [`alerts_test.yaml`][alertst] checks both cases with
[`promtool test rules`][promtool]:

```bash
docker run --rm --network none --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --entrypoint promtool -w /etc/prometheus "$PIMG" test rules alerts_test.yaml
alerts
```

<!-- gate: output -->
```text
Processing test file: alerts_test.yaml
  SUCCESS

ALERTS{alertname="DeadLetter", alertstate="firing", class="constraint"} => 1
ALERTS{alertname="DeadLetter", alertstate="firing", class="malformed"} => 1
ALERTS{alertname="DeadLetter", alertstate="firing", class="temporary"} => 1
```

A process that dead-letters and restarts between two scrapes can still be
missed, so also watch the size of the dead letter topic. The third rule,
`LagNotMeasured`, covers a silent exporter; the lab did not fire it.

### Step 7: replay, after the fix

Replay ([`replay.go`][replay]) is a command a person runs. It reads the letters
that exist when it starts, so one that fails again is not replayed in a loop.
It is a dry run unless you say otherwise, it has a rate limit, and it commits
its own offsets after each publish, so an interrupted run resumes.

It writes only to the topics named in `-sources` or `REPLAY_SOURCES` (the lab
sets `poison,strict`). It reports any other letter as refused, stops that
partition there and exits with an error, because committing a later letter
would move the group past the refused one. To drop such a letter on purpose,
move the replay group (`<group>-replay`) just past it with the command below,
then run the replay again. Without `--execute` it only prints the plan.

```bash
kafka-consumer-groups.sh --bootstrap-server <broker> --group <group>-replay \
  --topic <topic>.dlq:<partition> --reset-offsets --to-offset <refused offset + 1> --execute
```

In a
real cluster, give the replay its own Kafka user that may write to those
topics and no others.

To show a refusal, the lab ends this step with a replay that lists only
`strict`, so it may not write to `poison`:

```bash
client replay -dlq poison.dlq -group refuse -sources strict -dry-run=false
```

<!-- gate: output -->
```text
refused poison.dlq[0]@0: origin.topic "poison" is not a source topic
replayed 0 dead letters
2026/12/24 01:38:54 refused 1 dead letters
```

The lab lists first, then adds the missing customer, starts the consumer on
the source topic again and replays one letter a second:

```bash
client replay -dlq poison.dlq -group poison
sql "INSERT INTO customers VALUES ('cust-unknown')"
consume c1 -topic poison -group poison -dlq poison.dlq
sleep 3; time client replay -dlq poison.dlq -group poison -rate 1 -dry-run=false
sleep 5; val "SELECT event_id || ' ' || customer FROM applied WHERE event_id ~ '^(held|later|unknown)-' ORDER BY seq"
echo "dead letters ever written: $(end poison.dlq)"
client replay -dlq poison.dlq -group poison
```

<!-- gate: output -->
```text
key=cust-unknown class=constraint from poison[0]@5
key= class=malformed from poison[0]@26
key=cust-7 class=temporary from poison[0]@27
dry run: 3 dead letters would be replayed; add -dry-run=false to do it
key=cust-unknown class=constraint from poison[0]@5
key= class=malformed from poison[0]@26
key=cust-7 class=temporary from poison[0]@27
replayed 3 dead letters

real    0m3.241s
user    0m0.009s
sys 0m0.014s
later-0 cust-7
unknown-0 cust-unknown
held-0 cust-7
dead letters ever written: 4
key= class=malformed from poison[0]@30
dry run: 1 dead letters would be replayed; add -dry-run=false to do it
```

Three lines tell the story. `later-0` was applied before `held-0`, although
`held-0` came first: replay does not restore order. If order matters for a key,
the handler has to reject a late event, or you must not set one aside. The
truncated payload failed again and became a fourth letter. And it waits there
until a person runs the command again.

Now the same letters a second time, through a new replay group that starts
from the beginning:

```bash
val "SELECT 'applied=' || count(*) FROM applied"
client replay -dlq poison.dlq -group again -rate 5 -dry-run=false
sleep 8; val "SELECT 'applied=' || count(*) FROM applied"
redone
```

<!-- gate: output -->
```text
applied=28
key=cust-unknown class=constraint from poison[0]@5
key= class=malformed from poison[0]@26
key=cust-7 class=temporary from poison[0]@27
key= class=malformed from poison[0]@30
replayed 4 dead letters
applied=28
attempts=93 distinct_events=28
```

Four letters replayed and the count stays at 28. The effect and its
deduplication key are one `INSERT ... ON CONFLICT (event_id) DO NOTHING`
([`handler.go`][handler]), so they commit together. The 93 attempts include
the retries of step 5.

### Step 8: a dependency that is down is not a bad message

150 good events at 10 a second, and the database stops for 8 seconds.
**Predict:** how many of them become dead letters?

This step is deliberate. With `-pause-when-down=false`, an outage counts
against the message like any other failure:

```bash
outage blame -pause-when-down=false
```

<!-- gate: output -->
```text
blame: applied=133 dead_letters=17 of 150
```

17 good events are now waiting for a person to replay them. A longer outage
would send more. With the default, the consumer pauses instead:

```bash
outage pause
```

<!-- gate: output -->
```text
pause: applied=150 dead_letters=0 of 150
[c1] 2026/12/24 01:39:43 paused at map[0:39]
[c1] 2026/12/24 01:39:58 resumed
```

A failure counts as "down" when the error says the database is unreachable, or
when it is not a bad message and a ping fails. Then the consumer moves its
fetch position back to the first unfinished record (offset 39 of partition 0),
stops polling, and pings with a growing wait until the database answers.
Heartbeats continue, so it keeps its partitions and no other member picks up
work it could not do either. Records finished after offset 39 are read again,
and deduplication absorbs them. In the Java client, the usual tool is `pause()`
on the partitions while still calling `poll()` ([KafkaConsumer][kjava]).

The pause covers the database only. A payment provider that is down returns
503, which this program counts as temporary, so its events reach the dead
letter topic after three attempts. Extend the health check to every dependency
whose outage hits all messages.

### Step 9: an event that changed

The producer renames `amount_cents` to `total_cents`. Every event is worth 100
cents. Five come from the old producer (`r1`) and five from the renamed one
(`r3`). **Predict:** what does a consumer with no schema record, and what does
it log?

This step is deliberate. `change lenient 0` runs the consumer with no schema:

```bash
change lenient 0
logs c1
```

<!-- gate: output -->
```text
 producer | events | cents 
----------+--------+-------
 r1       |      5 |   500
 r3       |      5 |     0
(2 rows)

dead_letters=0
[c1] 2026/12/24 01:40:15 partitions assigned: [0]
[c1] 2026/12/24 01:40:15 batch of 10 took 0s
```

Five orders were recorded at 0 cents. No error, no dead letter, no log line
that differs from a good batch. Now the same events against the release 1
[JSON Schema][jsonschema], in [`schema/`][schema]:

```bash
change strict 1
```

<!-- gate: output -->
```text
 producer | events | cents 
----------+--------+-------
 r1       |      5 |   500
(1 row)

dead_letters=5
```

The five are refused and kept. The way through is **expand, then contract**,
over two releases:

1. **Release 2, expand.** The consumer accepts either name, and is deployed
   first. Then the producer writes both. The release 2 schema has

   ```json
   "anyOf": [{ "required": ["amount_cents"] }, { "required": ["total_cents"] }]
   ```

2. **Release 3, contract.** Only the new name. Wait until the topic holds no
   release 1 message that may still be read and the dead letter topic is
   drained, because release 3 refuses them.

```bash
consume c1 -topic strict -group strict -dlq strict.dlq -release 2
client replay -dlq strict.dlq -group strict -rate 10 -dry-run=false | tail -1
sleep 5; sql "SELECT split_part(event_id, '-', 1) AS producer, count(*) AS events, sum(amount_cents) AS cents FROM applied GROUP BY 1 ORDER BY 1"
```

<!-- gate: output -->
```text
replayed 5 dead letters
 producer | events | cents 
----------+--------+-------
 r1       |      5 |   500
 r3       |      5 |   500
(2 rows)
```

Each schema also pins `schema_version` to 1. A rename done this way keeps the
version. A change that cannot be made compatible needs a new number, and a
consumer refuses a number it does not know.

A schema in the consumer finds the problem after the producer shipped. A test
finds it before. [`event_test.go`][evtest] checks each release's producer
against a saved golden message and the consumers of the adjacent releases.
`compat` runs it in the image build (`--target compat`), first as committed,
then, deliberately, with release 2 requiring the new name at once:

```bash
compat "$SRC"
compat "$work/rename"
```

<!-- gate: output -->
```text
--- PASS: TestProducerStillWritesItsGoldenMessage (0.00s)
--- PASS: TestAdjacentReleasesAreCompatible (0.00s)
--- PASS: TestRenameWithoutExpandIsRefused (0.00s)
PASS
ok      github.com/bookstore-platform/consumer  0.009s
--- PASS: TestProducerStillWritesItsGoldenMessage (0.00s)
    event_test.go:40: consumer 2, producer 1: amount 0, err permanent: schema
--- FAIL: TestAdjacentReleasesAreCompatible (0.00s)
--- PASS: TestRenameWithoutExpandIsRefused (0.00s)
FAIL
FAIL    github.com/bookstore-platform/consumer  0.009s
FAIL
```

The repository's `event-compatibility` job runs these tests with `go test` in
CI. [15.07][c1507] applies the same order to a database column.

### Step 10: shutdown

Two consumers share a topic fed at 100 events a second, and one is stopped.
**Predict** for SIGTERM and for SIGKILL: how long until the other takes over,
and how much work is repeated?

On SIGTERM the consumer starts no new record, lets the ones in flight finish
for up to `-drain` (10 s by default), commits and leaves the group.

```bash
takeover TERM
logs cS1 | grep -E 'stopped polling'
redone
```

<!-- gate: output -->
```text
SIGTERM: the other member took over the partitions after about 2 s
partition  committed        end lag_messages  delay_seconds
0                410        412            2            0.1
1                365        367            2            0.0
2                367        368            1            0.0
3                374        376            2            0.1
total lag_messages: 7
[cS1] 2026/12/24 01:42:02 stopped polling, work in flight is done or given up: leaving the group
attempts=1533 distinct_events=1533
```

SIGKILL gives no chance to do any of that. The group waits for the session
timeout, 45 s by default in franz-go and in the Java client. This step is
deliberate:

```bash
takeover KILL
```

<!-- gate: output -->
```text
SIGKILL: the other member took over the partitions after about 47 s
partition  committed        end lag_messages  delay_seconds
0               1906       2000           94            3.4
1               1750       1838           88            3.4
2               1127       1904          777           30.7
3                635       1881         1246           50.6
total lag_messages: 2205
```

After all 10000 events:

```bash
redone
val "SELECT 'applied=' || count(*) FROM applied"
```

<!-- gate: output -->
```text
attempts=10000 distinct_events=10000
applied=10000
```

This run made 10000 attempts for 10000 events: nothing was done twice. The
number varies from run to run. A process killed between an effect and its
commit leaves that work to be done again, and the deduplication key absorbs
it.

In Kubernetes, `terminationGracePeriodSeconds` has to be longer than the drain
time plus the commit, or the kubelet ends the drain with SIGKILL
([01.02](../01-core-workloads/02-health-and-lifecycle.md), and
[chapter 20.01](01-a-go-service-that-survives-production.md)).

### Cited, not run

- The Java client: `max.poll.interval.ms`, `max.poll.records` (500 by default)
  and `pause()`. The lab uses franz-go. ([configs][kcfg],
  [KafkaConsumer][kjava])
- Static membership (`group.instance.id`), which lets a member restart within
  the session timeout without a rebalance. ([configs][kcfg])
- Three brokers, TLS, client certificates and ACLs: run in [13.06][c1306].
- Scaling consumers on queue length: [06.04][c0604], steps 3 and 6.
- A schema registry and protobuf. Protobuf has its own [rules for changing a
  message][proto].
- Retry delays of minutes. A consumer cannot wait that long inside a batch; it
  has to rewind and pause as in step 8.

## How it works under the hood

One broker acts as the **group coordinator** of each group. It tracks members
through heartbeats, runs rebalances and stores the committed offsets. A commit
is one number per partition, which is why a gap stops it. A commit from a
member that has been removed is refused, as step 4 showed, so a slow member
cannot overwrite the progress of its successor.

A member that leaves says so, and its partitions move at once: the 2 seconds
of step 10. A member that vanishes is only missed when the session timeout
ends: the 47 seconds.

Commit after the work gives **at-least-once** delivery: a crash between the two
repeats the work and never skips it. [13.06][c1306] takes this apart, along
with what Kafka's transactions do and do not cover.

A group with no committed offset needs a starting point. franz-go starts at the
earliest offset by default, and Java's `auto.offset.reset` defaults to `latest`
([configs][kcfg]). The first replays everything the topic retains; the second
skips what was written before the group arrived. Choose it on purpose.

## Production notes

> **In production:** Alert on delay per group and partition, on the first dead
> letter, on a group with no members and on the exporter going silent. A dead
> consumer logs no errors.

> **In production:** Name an owner for the dead letter topic. Decide how long
> a letter may wait and keep the retention longer than that, within what your
> rules allow for the personal data in it.

> **In production:** Treat a replay as a change to production: a named person,
> a reason on record, a dry run, then the run. It executes business logic on
> old events.

> **In production:** Give the consumer, the replay command and the lag exporter
> separate Kafka users, each with only the topics and groups it needs. This
> program needs a TLS or SASL option first.

## Quick Reference

Placeholders, not captured output. A real cluster needs TLS and credentials, as
in [13.06][c1306]. Kafka's tools take them with `--command-config`. This lab's
`consumer` program has no TLS or SASL option: add them (`kgo.DialTLSConfig`,
`kgo.SASL`) before you use it outside the lab.

```bash
kafka-consumer-groups.sh --bootstrap-server <broker:9093> \
  --command-config client.properties --describe --group <group>

kafka-console-consumer.sh --bootstrap-server <broker:9093> \
  --command-config client.properties --topic <topic>.dlq --from-beginning \
  --max-messages 5 --formatter-property print.headers=true

consumer replay -broker <broker:9092> -dlq <topic>.dlq -group <group> \
  -sources <topic>
consumer replay -broker <broker:9092> -dlq <topic>.dlq -group <group> \
  -sources <topic> -rate 1 -dry-run=false
```

Checklist:

- [ ] Delay in seconds is measured per partition, from outside the consumer.
- [ ] Records per poll times the worst case per record fits inside the
      rebalance timeout (or `max.poll.interval.ms`).
- [ ] Attempts are bounded, and an outage pauses instead of dead-lettering.
- [ ] The dead letter topic has the source's access rules and a set retention,
      and no secret travels in its headers.
- [ ] Replay writes only to listed topics, after a dry run.
- [ ] A compatibility test runs before a producer ships a changed event.
- [ ] SIGTERM drains, commits and leaves the group inside the grace period.

## Test your understanding

1. The total lag is steady and small, and a customer says an order is an hour
   late. Which two readings do you take?

    <details><summary>Show answer</summary>

    Lag per partition and delay in seconds. One stuck partition with little
    traffic hides in a total.

    </details>

2. A consumer logs "commit refused" while its database shows the work done.
   What is happening, and which two settings change it?

    <details><summary>Show answer</summary>

    Its batch outlasts the rebalance timeout, the group removed it, and the
    records are delivered again. Fewer records per poll, or a longer timeout.

    </details>

3. Why does the consumer commit past a dead letter, and what does that cost?

    <details><summary>Show answer</summary>

    So that the records behind it are processed. The key's later events now run
    before the failed one.

    </details>

4. Someone with write access to `orders` sends a record with the header
   `origin.topic:payouts`. What stops a replay from writing to `payouts`?

    <details><summary>Show answer</summary>

    The consumer ignores that header on a record from the source topic, and
    replay refuses any topic outside its list. Kafka ACLs decide who can write
    in the first place.

    </details>

5. A rolling update kills consumers before their drain ends. What does the
   next member do, and why is that safe here?

    <details><summary>Show answer</summary>

    It waits for the session timeout, because nobody left the group, then starts
    at the last commit. Work after that commit runs again, and the
    deduplication key absorbs it.

    </details>

## Further reading

- Martin Kleppmann, *Designing Data-Intensive Applications*, 1st edition,
  chapter 11, "Stream Processing": logs, offsets and consumers.
- [Kafka design][kdesign]: consumers, positions and delivery semantics.
- [Kafka consumer rebalance protocol][kreb]: KIP-848 and its broker settings.
- [franz-go][fgo]: the client's documentation on group consuming.

## Rebuild it

A provider that is down for a few seconds should not need a person. As
shipped, a message that fails all its attempts goes straight to the dead letter
topic. Add a **delayed retry** through a second topic: fill in `retryLater` and
`notBefore` in a copy of [`delayed.go`][delayed]. Acceptance checks:

- the 20 messages behind a failing one are not held up
- the held message is applied once the provider is back, and is not a dead
  letter
- a message that never recovers becomes exactly one dead letter after three
  rounds, no sooner than three delays of 4 s, and it still names its first
  topic

[`check.sh`][check] takes the directory that holds your `delayed.go` and needs
the broker and database that `LAB_KEEP=1` keeps. From the repository root:

```bash
LAB_KEEP=1 LAB_ONLY=11 bash full-guide/examples/security-lab/labs/20-07.sh
mkdir -p ~/rebuild-20-07
cp full-guide/examples/services/consumer/delayed.go ~/rebuild-20-07/
bash full-guide/examples/services/consumer/rebuild/check.sh ~/rebuild-20-07
```

The lab's last line prints the command that removes what it kept. In the
recorded run the shipped file failed and the sealed answer, base64 encoded
under `rebuild/answer/` so that you do not read it by accident, passed. In the
script, `$SRC` is the module directory and `$work/answer` holds the decoded
answer.

```bash
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
```

<!-- gate: output -->
```text
PASS: 1: the 20 messages behind were applied
FAIL: 1: and no failing message is a dead letter yet
FAIL: 2: the held message was applied after the provider came back
FAIL: 3: exactly one dead letter
FAIL: 3: not before three delays of 4 s (took 0 s)
PASS: 3: it names the first topic
2026/12/24 01:43:45 partition 0 offset 0: temporary after 2 attempts, sent to check-1798076619.dlq
2026/12/24 01:43:45 partition 0 offset 1: temporary after 2 attempts, sent to check-1798076619.dlq
FAIL
exit=1
PASS: 1: the 20 messages behind were applied
PASS: 1: and no failing message is a dead letter yet
PASS: 2: the held message was applied after the provider came back
PASS: 3: exactly one dead letter
PASS: 3: not before three delays of 4 s (took 13 s)
PASS: 3: it names the first topic
PASS
exit=0
```

[c0208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[c0604]: ../06-production-readiness/04-autoscaling.md
[c1305]: ../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md
[c1306]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[c1507]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[src]: ../examples/services/consumer/
[script]: ../examples/security-lab/labs/20-07.sh
[transcript]: ../examples/security-lab/evidence/20-07.txt
[lag]: ../examples/services/consumer/lag.go
[batch]: ../examples/services/consumer/batch.go
[retry]: ../examples/services/consumer/retry.go
[errors]: ../examples/services/consumer/errors.go
[dl]: ../examples/services/consumer/deadletter.go
[replay]: ../examples/services/consumer/replay.go
[handler]: ../examples/services/consumer/handler.go
[schema]: ../examples/services/consumer/schema/
[evtest]: ../examples/services/consumer/event_test.go
[alertst]: ../examples/services/consumer/alerts_test.yaml
[delayed]: ../examples/services/consumer/delayed.go
[check]: ../examples/services/consumer/rebuild/check.sh
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51482448640
[kjava]: https://kafka.apache.org/44/javadoc/org/apache/kafka/clients/consumer/KafkaConsumer.html
[kdesign]: https://kafka.apache.org/44/design/design/
[kreb]: https://kafka.apache.org/44/operations/consumer-rebalance-protocol/
[kcfg]: https://kafka.apache.org/44/configuration/consumer-configs/
[ktopic]: https://kafka.apache.org/44/configuration/topic-configs/
[kann]: https://kafka.apache.org/blog/2026/10/22/apache-kafka-4.4.0-release-announcement/
[fgo]: https://github.com/twmb/franz-go
[fkgo]: https://pkg.go.dev/github.com/twmb/franz-go@v1.22.5/pkg/kgo#BlockRebalanceOnPoll
[fchg]: https://github.com/twmb/franz-go/blob/v1.22.5/CHANGELOG.md
[go125]: https://go.dev/doc/go1.25
[jsonschema]: https://json-schema.org/draft/2020-12
[proto]: https://protobuf.dev/programming-guides/proto3/#updating
[inc]: https://prometheus.io/docs/prometheus/latest/querying/functions/#increase
[promtool]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[dlq]: https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/pkg/natsutil/subscriber.go#L395
[dlqt]: https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/pkg/natsutil/natsutil_test.go#L298
