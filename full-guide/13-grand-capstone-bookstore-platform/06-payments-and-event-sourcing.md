# 13.06: Payments and event sourcing

> Stripe sandbox + the outbox pattern + Kafka over TLS with one identity per
> workload + an idempotent payments-worker + signed webhook verification.

**Estimated time:** ~90 min read · half-day hands-on

**Prerequisites:** [Part 09 ch.01](../09-end-to-end-bookstore/01-bookstore-end-to-end.md): v1 Bookstore (incl. its payment flow) this chapter rebuilds · [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md): stateful patterns for Kafka topics · [Part 11 ch.05](../11-advanced-production-patterns/05-secrets-at-scale.md): Vault-issued Stripe API keys

**You'll know after this:**

- author the transactional outbox pattern in Postgres, publishing to Kafka
- give each payments workload its own Kafka identity and topic ACLs
- build an idempotent payments-worker that survives a crash mid-charge and a
  replay
- say what `acks=1`, `acks=all` and `min.insync.replicas` each promise, and what
  a replayed consumer group does
- verify Stripe webhook signatures before the body is parsed
- name what must never reach a log or an event

<!-- tags: bookstore-v2, stateful, kafka, debezium, security -->

## Why this exists

The v1 `payments-worker` ([`bookstore/app/payments-worker/main.go`](../examples/bookstore/app/payments-worker/main.go))
reads messages off a RabbitMQ queue and "processes" a payment for each
one. It is the right shape for the v1 lesson (KEDA-scaled worker; one
queue; one consumer). It is the **wrong shape for real money** in four
specific ways:

1. **RabbitMQ is dequeue-once.** A delivered message is removed from the
   queue; if the worker crashes mid-processing, the message is gone.
   Real payments need a **durable event log** the system can replay.
2. **No idempotency.** v1's worker increments a Prometheus counter and
   acks the message. Re-delivering the same message charges the
   customer twice. Real payments need **idempotent processing**
   (the second attempt is a no-op).
3. **No compensation.** If the order succeeded but the payment failed,
   v1 has no path to roll back the order. Real payments need **saga
   compensation**: explicit reverse-direction actions for the failure
   case.
4. **No webhook closure.** Real payment processors (Stripe, Adyen,
   Braintree) close the loop **asynchronously**. They POST a webhook
   when the charge actually completes (some charges take seconds, some
   take days for ACH). v1 has no path to receive that callback.

v2 fixes all four. The wiring is **the outbox pattern + Kafka + Stripe +
signed webhooks + a saga state machine**. Each piece is a known pattern
(Debezium calls outbox "the outbox pattern"; Stripe calls signed
webhooks "the standard"; sagas are textbook microservices); the chapter
walks each, applied to the Bookstore.

> **In production:** Payments code is the place a platform team gets
> woken up at 3am if it breaks. The pages that follow are the *minimum*
> discipline. Every shortcut you take here (skipping idempotency keys,
> accepting unverified webhooks, dual-writing to Kafka + Postgres) is
> paid back by an on-call incident at a time the team cannot afford one.

## Mental model

**Payments = (the API call to Stripe) + (the durable record of "we
attempted X") + (the asynchronous reconciliation when Stripe finalizes).
Each of the three pieces is durable, idempotent, and traceable.**

- **The outbox pattern: atomic writes via Postgres, async fan-out via
  Kafka.** The orders-service writes a new order. It needs to publish
  an `OrderPlaced` event to Kafka. It cannot do both in one transaction
  (Postgres and Kafka are different systems, and 2PC is real, slow and
  fragile). The outbox pattern solves this with **one transaction**
  that writes the order row AND a row into an `outbox` table. A
  **separate publisher process** reads the outbox, publishes to Kafka,
  and marks the row published. The Postgres transaction guarantees the
  outbox row is durable if and only if the order row is. The publisher
  then guarantees at-least-once delivery to Kafka. The result is a
  durable event log of every order, replayable.
- **Idempotency keys: Stripe's, plus a table of your own.** The gateway
  passes the order's `event_id` as Stripe's `Idempotency-Key` header.
  Stripe keeps the first response for that key for at least 24 hours
  and returns the **same** response to any repeat call, so a repeat
  inside that window creates no second charge. The worker keeps a
  record of its own: after the gateway answers, it writes `event_id`
  and the payment intent into the `payments` table, and only then
  publishes and commits the Kafka offset. A redelivered message finds
  the row and makes no call at all. The table does not expire, so it
  also covers a replay that comes weeks after the first charge.
- **Signed webhooks: verify before processing.** Stripe POSTs a webhook
  with a `Stripe-Signature` header: an HMAC-SHA256 of the raw body and a
  timestamp, signed with the **webhook secret** Stripe shares with us.
  The receiver MUST verify the signature **before** parsing the body.
  An unverified webhook is a remote-code-execution-grade vulnerability:
  an attacker can POST a fake `payment_intent.succeeded` and trick the
  system into marking an order paid. The signature check is the trust
  boundary.
- **Saga compensation: explicit reverse paths.** If the payment fails
  (a declined card, a 4xx from the gateway), the order must roll back:
  cancel it, release the inventory, notify the customer. The worker
  publishes the failure to `payments.failed`. The consumer that runs
  the compensation is production work; the example stops at the topic.
  [20.08](../20-services-behind-the-platform/08-a-process-that-takes-days.md)
  runs a saga with its undo steps, on a workflow engine.
  The compensation is an event too, so it is traceable.
- **Two-phase commit is the path NOT taken.** 2PC across Kafka and
  Postgres would in theory give atomic dual-write. In practice it
  requires both systems to join a transaction manager, both to be up at
  commit time, and both to support XA. Kafka does not. The outbox is the
  engineering-tractable alternative, and the walkthrough under "How it
  works" shows the rejected path so the trade stays explicit.

The trap to keep in view: **at-least-once plus an idempotent consumer is
the shape; exactly-once is a marketing term.** Kafka offers
"exactly-once semantics" (EOS): a producer-side transaction that ties
publish and offset commit into one atomic Kafka operation. EOS is real,
but it does not extend across Stripe, Postgres and Kafka. v2 chooses the
simpler at-least-once pattern with dedupe, because the end-to-end
contract still gives "Stripe charged exactly once": Stripe's own
idempotency key, backed by the worker's table.

The lab in step 8 below measures the trap in the paragraph above. It runs a
producer with acks=1 and one with acks=all, stops and kills brokers, and
counts what a replayed consumer group writes.

One correction to that paragraph. Kafka's design page limits its exactly-once
claim to Kafka itself. Exactly-once holds between Kafka topics: a Kafka
Streams job, or a transactional producer whose consumers read with
read_committed. For any other destination, such as Stripe or Postgres, the
destination has to cooperate. The producer-side transaction the paragraph
describes is right for Kafka to Kafka. It does not reach the payment flow.

The conclusion does not change. Use at-least-once delivery and an idempotent
consumer. The consumer's own table is the cooperation this chapter relies on.

## Threats and controls

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A forged webhook marks an order paid | The `Stripe-Signature` check runs before the body is parsed. The webhook secret comes from Vault through ESO | [13.04](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) for workload identity, [11.05](../11-advanced-production-patterns/05-secrets-at-scale.md) for secret delivery |
| A captured webhook is replayed | The only control here is the signed timestamp's five-minute tolerance. A replay inside that window passes the signature check and publishes again. This chapter does not dedupe on `event.id` (see Production notes) | [Stripe's webhook guide](https://docs.stripe.com/webhooks) |
| A retry or a replay charges the customer twice | Stripe's `Idempotency-Key` from `event_id` for at least 24 hours, then the `payments` table, which has no expiry | [How it works](#how-it-works-under-the-hood) |
| Card data, keys or customer details reach a log or an event | Events carry ids and amounts only. The gateway holds the Stripe key and logs ids and status, never a body | [13.09](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md) for telemetry |
| A workload writes a topic it does not own | One `KafkaUser` per workload, a TLS client certificate and simple ACLs | [13.05](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md) for the listener |
| A workload reads rows its role should not | One DSN per database role, and grants in `outbox-ddl.sql` | [03.05](../03-config-and-storage/05-stateful-data-patterns.md) |
| Any Pod in the namespace can call `/charge` | `payments/networkpolicy.yaml` admits only `payments-worker` to the gateway, and default-deny covers the rest of the namespace. A lab probe on stand-in pods showed the worker admitted and another pod refused (step 4). The lab's webhook probe is admitted for the walk-through only | [02.06](../02-networking/06-network-policies.md) |

## Diagrams

### Diagram A: the outbox, Kafka, Stripe and webhook loop (Mermaid)

```mermaid
flowchart TB
    sf["storefront<br/>POST /orders"]
    os["orders-service"]
    pg[("Postgres CNPG<br/>orders + outbox<br/>(one transaction)")]
    op["outbox-publisher<br/>claims a batch,<br/>publishes to Kafka"]
    k1[["Kafka<br/>orders.placed"]]
    pw["payments-worker<br/>charge once, record"]
    pgw["payments-gateway<br/>POST /charge<br/>Stripe SDK + Idempotency-Key"]
    stripe["Stripe API"]
    wh["payments-webhook-receiver<br/>POST /stripe/webhook<br/>Stripe-Signature verify"]
    k2[["Kafka<br/>payments.completed"]]
    os2["orders-service<br/>consumer: production,<br/>not in the example"]

    sf --> os
    os -->|"INSERT order<br/>INSERT outbox<br/>(one TX)"| pg
    pg --> op
    op -->|"key=event_id<br/>value=payload"| k1
    k1 --> pw --> pgw --> stripe
    stripe -.->|"async<br/>webhook"| wh
    wh -->|"key=event_id"| k2
    k2 --> os2
    os2 -->|"UPDATE orders<br/>SET status=paid"| pg

    fail["Failure path: a 4xx from the gateway<br/>-> payments.failed<br/>(compensation: production work)"]
    pgw -.-> fail
```

### Diagram B: outbox vs alternatives (ASCII)

```text
PATTERN                       DURABILITY    ATOMICITY        OPERATIONAL COST    WHEN IT WINS
────────────────────────      ───────────   ──────────────   ────────────────    ────────────────────────
Application dual-write        weak          NONE (two sys)   low                 NEVER
2PC (XA)                      strong        full             very high           legacy J2EE; not on K8s
Application-emits-event       medium        broken on crash  medium              when you control all consumers
Outbox pattern                strong        Postgres-atomic  low-medium          THIS (the chapter)
CDC-as-outbox (Debezium)      strong        Postgres-atomic  medium              when the schema is the contract
Event sourcing (full)         strongest     event log = SoT  high                when audit + replay are first-class
```

## Hands-on with the Bookstore Platform

Assumes ch.13.05 ran: Strimzi, the Kafka cluster with its TLS listener and
simple authorization, and the topics are live. CNPG from ch.13.03 is the
Postgres backend. Every workload in this chapter carries the
[security baseline](../01-core-workloads/01-pods.md#baseline). Ch.13.05 pins
Strimzi 1.4.0 and applies the Kafka files through `sed`. Step 8 installs its
own operator, so run it on a cluster with no Strimzi CRDs, not on the one
that 13.05 built.

Two kinds of step need more than a single kind cluster. The order walk-through
in step 5 needs Strimzi, CNPG and ESO, so its output is illustrative. Steps 6
and 7 need only the gateway, the webhook receiver, stripe-mock and a probe Pod,
so the lab run captured them. The captured output came from a lab cluster
named differently from this chapter's example. The lab used the namespace
`p13-06-payments` in place of `bookstore-platform-payments`, and the
transcript header records both substitutions. The lab built only the gateway
image; the events image was checked with `go vet`.

The example's orders-service is v1 and writes no outbox row, and the example
has no consumer for `payments.completed`. Step 5 sets those rows by hand.

Step 8 is a lab of its own, and it is heavy. It is tier A: one kind cluster,
no cloud account, and about 3 GiB of memory for the kind node while it runs,
so run it alone. The script is
[`labs/13-06-kafka.sh`](../examples/security-lab/labs/13-06-kafka.sh), and its
Go client is in
[`labs/13-06-kafka/`](../examples/security-lab/labs/13-06-kafka/). Its output
is a separate recording, appended to the end of the chapter's transcript. The
recording is one run of the committed script on a GitHub-hosted runner (4
vCPU, about 15 GiB), and the script exited 0. The lab runs Strimzi 1.4.0 and
Kafka 4.3.2, not the 0.40.0 and 3.7.0 the example first pinned, because
0.40.0 does not start on Kubernetes 1.37.0 and Strimzi 1.x serves only the v1
API. Steps 8c and 8d show both refusals. In step 8l the seven containers used
2068 MiB, above the 1.8 GiB the lab aimed for. The script deletes its
namespace, the Strimzi CRDs (which are cluster-wide) and its client image.

### 1. Apply the outbox schema

Set `DB_DSN` yourself before this step. It is the connection string of your
database, at an address your machine can reach, for a role that may create
tables. The SQL file ends with `GRANT` lines for the roles `outbox` and
`payments_worker`, so both must exist first. No manifest here creates them. If
your database lacks them, a role that has `CREATEROLE` can:

```sh
psql "$DB_DSN" -c 'CREATE ROLE outbox'
psql "$DB_DSN" -c 'CREATE ROLE payments_worker'
```

The `outbox-publisher-db` Secret of step 4 is for the publisher, which may only
read and mark outbox rows.

```sh
kubectl config use-context kind-bookstore-platform-us-east

# The DDL creates the outbox and payments tables and grants each role its own
# rows.
psql "$DB_DSN" -f examples/bookstore-platform/payments/outbox-ddl.sql
```

Verify the outbox table:

```sh
psql "$DB_DSN" -c '\d bookstore_platform.outbox'
```

Illustrative output, not captured:

```text
#                                  Table "bookstore_platform.outbox"
#     Column     |           Type           | ...
# ---------------+--------------------------+----
#  event_id      | uuid                     | not null
#  aggregate     | text                     | not null
#  aggregate_id  | text                     | not null
#  event_type    | text                     | not null
#  payload       | jsonb                    | not null
#  tenant_id     | text                     | not null
#  created_at    | timestamptz              | not null default now()
#  published_at  | timestamptz              |
```

### 2. Build the events and payments-gateway images

```sh
# events (outbox publisher + payments-worker + drift-relay; ch.13.06 + 13.08)
cd examples/bookstore-platform/app/events
docker build -t bookstore-platform/events:dev .
kind load docker-image bookstore-platform/events:dev --name bookstore-platform-us-east

# payments-gateway (Stripe SDK + webhook receiver)
cd ../payments-gateway
docker build -t bookstore-platform/payments-gateway:dev .
kind load docker-image bookstore-platform/payments-gateway:dev --name bookstore-platform-us-east
cd ../../../..
```

### 3. Stripe key handling: sandbox or mock

Either way, keep the credential out of the command line. A value passed with
`--from-literal` sits in your shell history and in the process list.

**(a) Real Stripe sandbox.** Sign up at <https://dashboard.stripe.com/>, create
a sandbox account, and copy the `sk_test_...` key and the `whsec_...` webhook
secret. In production, ESO fills these Secrets from Vault
(`payments/stripe-eso-externalsecret.yaml`). On a cluster without Vault, type
each value at the prompt:

The Secrets go into `bookstore-platform-payments`, which the first object of
`outbox-publisher.yaml` creates. Apply that object alone now:

```sh
awk '/^---/{n++} n==1' examples/bookstore-platform/payments/outbox-publisher.yaml \
  | kubectl apply -f -
```

```sh
read -rs STRIPE_KEY
printf '%s' "$STRIPE_KEY" | kubectl -n bookstore-platform-payments \
  create secret generic stripe-api-key --from-file=api-key=/dev/stdin
unset STRIPE_KEY

read -rs WEBHOOK_SECRET
printf '%s' "$WEBHOOK_SECRET" | kubectl -n bookstore-platform-payments \
  create secret generic stripe-webhook-secret --from-file=webhook-secret=/dev/stdin
unset WEBHOOK_SECRET
```

Delete these two Secrets before ESO starts managing the same names.

**(b) Mock Stripe.** `stripe-mock` answers the Stripe API without an account.
Its image is pinned by digest (tag `v0.206.0`). It refused our first key,
`sk_test_lab_only_not_a_key`, with a 401, and accepted `sk_test_labonly123`.
Keep the part after `sk_test_` to letters and digits. Apply it, and create
`stripe-api-key` with a test-shaped value through the same `read -rs` form as
(a):

```sh
kubectl apply -f examples/bookstore-platform/payments/stripe-mock.yaml
```

`stripe-mock` returns its own status for a charge and does not model card
outcomes. Never set `STRIPE_API_BASE` in production.

### 4. Apply the payments stack

```sh
kubectl apply -f examples/bookstore-platform/payments/stripe-eso-externalsecret.yaml
kubectl apply -f examples/bookstore-platform/payments/kafka-users.yaml
kubectl apply -f examples/bookstore-platform/payments/outbox-publisher.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-worker.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-webhook-receiver.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-webhook-authz.yaml
kubectl apply -f examples/bookstore-platform/app/payments-gateway/deployment.yaml
kubectl apply -f examples/bookstore-platform/app/payments-gateway/service.yaml
kubectl apply -f examples/bookstore-platform/payments/networkpolicy.yaml

kubectl -n bookstore-platform-payments rollout status deployment/outbox-publisher
kubectl -n bookstore-platform-payments rollout status deployment/payments-worker
kubectl -n bookstore-platform-payments rollout status deployment/payments-webhook-receiver
kubectl -n bookstore-platform-payments rollout status deployment/payments-gateway
```

On the mock path of step 3(b), point the gateway at `stripe-mock` now that its
Deployment exists:

```sh
kubectl -n bookstore-platform-payments set env deployment/payments-gateway \
  STRIPE_API_BASE="http://stripe-mock:12111"
```

A Pod that mounts a Secret waits in `ContainerCreating` until ESO or Strimzi
writes it. Each Kafka client's Secret is named after its KafkaUser, and the
ESO SecretStore reads those three Secrets from `kafka-system` through the Role
in `kafka-users.yaml`. Skip `payments-webhook-authz.yaml` on a cluster without
Istio. Its CRD does not exist there.

The default deny in `networkpolicy.yaml` covers egress as well as ingress, so a
call from the worker to the gateway needs two allows: the gateway admits the
worker, and the worker may reach the gateway. An earlier version of the file
had only the first, and the lab probe below showed the worker blocked. The
captured probe applied the file to stand-in pods on kind, in a throwaway
namespace named `p13-finish-pay`. The CNI there, kindnet, enforced the
policies. A gateway pod served port 8080, and one `payments-worker` pod and one
unrelated pod each made a request to it:

```sh
GW_IP=$(kubectl -n bookstore-platform-payments get pod -l app=payments-gateway \
  -o jsonpath='{.items[0].status.podIP}')
kubectl -n bookstore-platform-payments exec deploy/payments-worker -- \
  wget -q -T 4 -O /dev/null "http://${GW_IP}:8080/"
```

<!-- gate: output -->
```text
reached
# ...
wget: download timed out
blocked
```

The first line is the worker, which the policies admit. The last two lines are
the unrelated pod, which they refuse. The lab used `busybox` stand-ins rather
than the chapter's workloads, which need Strimzi, CNPG and ESO, so this shows
the two policies work on the pod labels and port they select. It does not
exercise the Kafka, Postgres or webhook allows in the same file, which were
checked by reading, not by traffic.

### 5. Walk an order through the full loop

Illustrative output, not captured. These steps need Strimzi, CNPG, ESO and
the consumers, which the lab did not install.

```sh
# 1. Insert an order and its outbox row in ONE transaction. customer_id is a
#    Stripe customer ID (cus_...) on real Stripe. stripe-mock accepts any value.
psql "$DB_DSN" <<'SQL'
BEGIN;
INSERT INTO orders (id, tenant_id, total_cents, currency, status)
VALUES ('order-001', 'acme-books', 4999, 'usd', 'pending');

INSERT INTO bookstore_platform.outbox
  (event_id, aggregate, aggregate_id, event_type, payload, tenant_id)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'orders', 'order-001',
   'OrderPlaced',
   '{"event_id":"11111111-1111-1111-1111-111111111111","order_id":"order-001","amount_cents":4999,"currency":"usd","customer_id":"cus_demo"}'::jsonb,
   'acme-books');
COMMIT;
SQL

# 2. Wait for the outbox publisher to publish it to Kafka
sleep 5

# 3. Confirm the outbox row was marked published
psql "$DB_DSN" -c "SELECT event_id, published_at FROM bookstore_platform.outbox WHERE event_id = '11111111-1111-1111-1111-111111111111';"
```

```text
#               event_id                |          published_at
# --------------------------------------+-------------------------------
#  11111111-1111-1111-1111-111111111111 | 2026-05-20 14:23:01.234+00
```

```sh
# 4. Tail the payments-worker log for the charge
kubectl -n bookstore-platform-payments logs -l app=payments-worker --tail=20
```

```text
{"level":"INFO","msg":"processed payment","event_id":"11111111-...","status":"succeeded"}
```

```sh
# 5. Send a signed payment_intent.succeeded (Stripe CLI, sandbox), then set the
#    order paid by hand: the consumer of payments.completed is production work.
psql "$DB_DSN" -c "UPDATE orders SET status = 'paid' WHERE id = 'order-001';"
psql "$DB_DSN" -c "SELECT id, status FROM orders WHERE id = 'order-001';"
```

```text
    id     | status
-----------+--------
 order-001 | paid
```

### 6. Refuse a forged webhook and charge through the gateway

The lab captured this step and the next. Each output block below is copied
from the lab transcript. The probe Pod runs inside the namespace, so the tests
reach the receiver's Service the way Stripe's traffic reaches it, with no
port-forward.

```sh
kubectl apply -f examples/bookstore-platform/payments/webhook-probe.yaml
kubectl -n bookstore-platform-payments wait --for=condition=Ready pod/webhook-probe --timeout=180s
```

**An unsigned POST.** The receiver refuses a request without the header before
it reads the body as an event.

```sh
kubectl -n bookstore-platform-payments exec webhook-probe -- \
  curl -s -w ' status=%{http_code}\n' -X POST -H 'Content-Type: application/json' \
  -d '{"id":"evt_fake","type":"payment_intent.succeeded","data":{"object":{"id":"pi_fake"}}}' \
  http://payments-webhook-receiver:8080/stripe/webhook
```

<!-- gate: output -->

```text
{"error":"missing stripe-signature header"}
 status=400
```

**A forged signature.** The HMAC does not match the body, so the receiver
refuses it. Every verification failure answers `invalid signature`. The log
says why, as step 6 shows below.

```sh
kubectl -n bookstore-platform-payments exec webhook-probe -- \
  curl -s -w ' status=%{http_code}\n' -X POST -H 'Content-Type: application/json' \
  -H "Stripe-Signature: t=$(date +%s),v1=deadbeef" \
  -d '{"id":"evt_fake","type":"payment_intent.succeeded","data":{"object":{"id":"pi_fake"}}}' \
  http://payments-webhook-receiver:8080/stripe/webhook
```

<!-- gate: output -->

```text
{"error":"invalid signature"}
 status=401
```

**A correctly signed event.** The signature is an HMAC over the timestamp and
the body, keyed by the webhook secret from step 3. The body carries
`api_version`, which the SDK checks (see the note after the logs).

```sh
read -rs WEBHOOK_SECRET
BODY='{"id":"evt_lab_1","object":"event","api_version":"2023-10-16","type":"payment_intent.succeeded","data":{"object":{"id":"pi_lab_1","metadata":{"order_id":"order-001"}}}}'
TS=$(date +%s)
# The secret reaches Python on stdin, so it never appears in the process list.
SIG=$(printf '%s\n%s.%s' "$WEBHOOK_SECRET" "$TS" "$BODY" | python3 -c '
import hashlib, hmac, sys
key, msg = sys.stdin.read().split("\n", 1)
print(hmac.new(key.encode(), msg.encode(), hashlib.sha256).hexdigest())')
unset WEBHOOK_SECRET
kubectl -n bookstore-platform-payments exec webhook-probe -- \
  curl -s -w ' status=%{http_code}\n' -X POST -H 'Content-Type: application/json' \
  -H "Stripe-Signature: t=$TS,v1=$SIG" -d "$BODY" \
  http://payments-webhook-receiver:8080/stripe/webhook
```

<!-- gate: output -->

```text
{"error":"kafka publish failed"}
 status=500
```

The signature verified, so the event reached the publish step. The lab has no
Kafka broker, so the publish failed and the receiver answered 500, which tells
Stripe to retry. On a cluster with Kafka, the event lands on
`payments.completed`.

**The logs.** The receiver logs the event id and the type. It never logs the
body.

```sh
kubectl -n bookstore-platform-payments logs -l app=payments-webhook-receiver \
  -c payments-gateway --tail=3 --prefix
```

<!-- gate: output -->

```text
[pod/payments-webhook-receiver-584bcdfc46-ntdxv/payments-gateway] {"time":"2026-10-31T03:47:15.549465425Z","level":"INFO","msg":"payments-gateway listening","addr":":8080","mode":"webhook-receiver"}
[pod/payments-webhook-receiver-584bcdfc46-ntdxv/payments-gateway] {"time":"2026-10-31T03:49:13.850806248Z","level":"WARN","msg":"webhook signature verification failed","err":"webhook had no valid signature"}
[pod/payments-webhook-receiver-584bcdfc46-ntdxv/payments-gateway] {"time":"2026-10-31T03:50:21.93393479Z","level":"ERROR","msg":"kafka publish failed","err":"dial tcp: lookup bookstore-platform-kafka-kafka-bootstrap.kafka-system.svc.cluster.local on 10.96.0.10:53: no such host","event_id":"evt_lab_1","type":"payment_intent.succeeded"}
```

The SDK refuses an event whose `api_version` differs from the version it pins.
Here it pins `2023-10-16`, and the first try without `api_version` failed for
that reason, as this log line from the same run shows:

<!-- gate: output -->

```text
{"time":"2026-10-31T03:49:14.305605847Z","level":"WARN","msg":"webhook signature verification failed","err":"Received event with API version , but stripe-go 76.25.0 expects API version 2023-10-16. We recommend that you create a WebhookEndpoint with this API version. Otherwise, you can disable this error by using `ConstructEventWithOptions(..., ConstructEventOptions{..., ignoreAPIVersionMismatch: true})`  but be wary that objects may be incorrectly deserialized."}
```

Set the webhook endpoint's API version to the SDK's version. The SDK's own
warning says that ignoring the mismatch can deserialize objects incorrectly.

**A charge through the gateway.** The gateway reads the outbox payload's
snake_case keys. Go's JSON decoder does not match `event_id` to a field named
`EventID`, so the struct carries JSON tags.

```sh
kubectl -n bookstore-platform-payments exec webhook-probe -- \
  curl -s -w ' status=%{http_code}\n' -X POST -H 'Content-Type: application/json' \
  -d '{"event_id":"11111111-1111-1111-1111-111111111111","order_id":"order-001","amount_cents":4999,"currency":"usd","customer_id":"cus_demo"}' \
  http://payments-gateway:8080/charge
```

<!-- gate: output -->

```text
{"payment_intent_id":"pi_Rcm0BCFQUxtqMF2","status":"requires_payment_method"}
 status=200
```

### 7. Check the workloads under the restricted profile

The awk in the first command drops the Namespace document at the top of
`outbox-publisher.yaml`, so the dry run does not touch the namespace's labels.
`payments-worker.yaml` has no Namespace, so the second command dry-runs the
whole file. The API server applies the restricted profile to each Pod in the
dry run.

```sh
awk '/^---/{n++} n>=2' examples/bookstore-platform/payments/outbox-publisher.yaml \
  | kubectl apply --dry-run=server -f -
kubectl apply --dry-run=server -f examples/bookstore-platform/payments/payments-worker.yaml
```

<!-- gate: output -->

```text
serviceaccount/outbox-publisher created (server dry run)
deployment.apps/outbox-publisher created (server dry run)
```

<!-- gate: output -->

```text
serviceaccount/payments-worker created (server dry run)
deployment.apps/payments-worker created (server dry run)
```

The lab created each Deployment in the restricted namespace for real in
step 6 (the gateway, the receiver, stripe-mock and the probe), so those Pods
ran under the profile. The Kafka users, the ExternalSecrets and the
AuthorizationPolicy have CRDs this lab does not install, so they were not
dry-run here.

Delete the probe when you are done:

```sh
kubectl -n bookstore-platform-payments delete pod webhook-probe
```

### 8. Run the delivery semantics on three brokers

This step runs the lab script's delivery checks on a three-broker Kafka
cluster. It is the run that the "What each acknowledgement promises" and "The
consumer side" sections below quote. The script runs the steps in order: it
checks the tools, creates the namespace, installs the operators, makes the
Kafka cluster, the topics and Postgres, and then runs the checks. The commands
below are the script's. `$K` is the script's kubectl variable, `$NS` is the
lab namespace, and `$PSQL` runs `psql` against the lab's Postgres. Steps 8c,
8d, 8h and 8j are deliberate failures or stops.

**Run it with its script.** The blocks below show what
[labs/13-06-kafka.sh](../examples/security-lab/labs/13-06-kafka.sh) runs, so
do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/13-06-kafka.sh`.

**8a. Tools.** The lab starts from a cluster with no Strimzi CRDs, and the
count of them is 0.

```sh
kubectl config current-context
kubectl get crd | grep -c strimzi
```

**8b. The namespace and the client image.** The script moves the example's
`kafka-system` namespace to `p13-06-kafka` in every manifest it applies. It
labels the namespace `restricted` for enforce, audit and warn, then builds the
Go client and loads it into the kind node.

```sh
kubectl create namespace $NS
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl get namespace $NS --show-labels
docker build -q -t $IMG $LABD
kind load docker-image $IMG --name $KIND_CLUSTER
```

<!-- gate: output -->

```text
NAME           STATUS   AGE   LABELS
p13-06-kafka   Active   0s    kubernetes.io/metadata.name=p13-06-kafka,pod-security.kubernetes.io/audit=restricted,pod-security.kubernetes.io/enforce=restricted,pod-security.kubernetes.io/warn=restricted
```

**8c. The example's pinned operator (deliberate).** The example pins Strimzi
0.40.0. The script downloads that chart, checks its SHA-256 digest against the
chart index and against the script's own pin, and installs it. On this cluster,
Kubernetes 1.37.0, the operator never becomes ready. Its Kubernetes client
reads the server version from `/version`. The server now sends a field,
`emulationMajor`, that this client does not know, so the operator stops at
start-up. The full stack trace, which the cut lines below do not show, names
fabric8 client 6.10.0. The parser is fixed in fabric8 7.2.0, in
[issue 7037](https://github.com/fabric8io/kubernetes-client/issues/7037). The
lab does not patch around the failure. It moves to a release that starts.

```sh
fetch_chart $OLD $OLD_SHA "$work/strimzi-$OLD.tgz"
helm install strimzi-old "$work/strimzi-$OLD.tgz" --namespace $NS -f $KDIR/strimzi-values.yaml --post-renderer "$work/pin-old.sh" | head -3
sleep 75
$K get pods
$K logs deploy/strimzi-cluster-operator | grep -E 'Detection of Kubernetes version failed|Unrecognized field|Unable to start operator' | cut -c1-210
helm -n $NS uninstall strimzi-old
kubectl delete crd -l app=strimzi --timeout=120s | wc -l
```

<!-- gate: output -->

```text
published by the index: a005735c8b397f92ef6c599023a7ee1f2354eabbd8f0282b192f331f02592cc1
pinned in this script:  a005735c8b397f92ef6c599023a7ee1f2354eabbd8f0282b192f331f02592cc1
downloaded file:        a005735c8b397f92ef6c599023a7ee1f2354eabbd8f0282b192f331f02592cc1
chart 0.40.0: the three digests agree
```

<!-- gate: output -->

```text
NAME: strimzi-old
LAST DEPLOYED: Tue Dec 22 12:00:16 2026
NAMESPACE: p13-06-kafka
```

<!-- gate: output -->

```text
NAME                                        READY   STATUS   RESTARTS      AGE
strimzi-cluster-operator-545db59c4c-plj9d   0/1     Error    2 (36s ago)   76s
```

<!-- gate: output -->

```text
2026-12-22 12:01:14 ERROR PlatformFeaturesAvailability:138 - Detection of Kubernetes version failed.
Caused by: com.fasterxml.jackson.databind.exc.UnrecognizedPropertyException: Unrecognized field "emulationMajor" (class io.fabric8.kubernetes.client.VersionInfo), not marked as ignorable (9 known properties: "g
Caused by: com.fasterxml.jackson.databind.exc.UnrecognizedPropertyException: Unrecognized field "emulationMajor" (class io.fabric8.kubernetes.client.VersionInfo), not marked as ignorable (9 known properties: "g
2026-12-22 12:01:14 ERROR Main:104 - Unable to start operator for 1 or more namespace
Caused by: com.fasterxml.jackson.databind.exc.UnrecognizedPropertyException: Unrecognized field "emulationMajor" (class io.fabric8.kubernetes.client.VersionInfo), not marked as ignorable (9 known properties: "g
```

<!-- gate: output -->

```text
release "strimzi-old" uninstalled
```

<!-- gate: output -->

```text
11
```

The last number is how many Strimzi CRDs the script deleted. They are
cluster-wide, so the script removes them itself before the next release.

**8d. The release the lab runs (deliberate).** Strimzi 1.4.0 was published on
2026-12-14. The script checks its digests the same way, and a post-renderer
pins the operator image by digest. The operator starts. Its CRDs serve only
`v1`, so the example's manifests, which say `kafka.strimzi.io/v1beta2`, are
refused. The lab changes only the apiVersion string, and the same file then
passes a server dry run. Strimzi 1.0.0 removed `v1beta2` from the CRDs, as its
[CHANGELOG](https://raw.githubusercontent.com/strimzi/strimzi-kafka-operator/1.4.0/CHANGELOG.md)
records.

```sh
fetch_chart $NEW $NEW_SHA "$work/strimzi-$NEW.tgz"
helm install strimzi-operator "$work/strimzi-$NEW.tgz" --namespace $NS -f $KDIR/strimzi-values.yaml -f "$work/lab-values.yaml" --post-renderer "$work/pin-new.sh" --wait --timeout 5m | head -3
$K get deploy strimzi-cluster-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
$K get deploy strimzi-cluster-operator -o jsonpath='{range .spec.template.spec.containers[0].env[?(@.name=="STRIMZI_POD_SECURITY_PROVIDER_CLASS")]}{.name}={.value}{"\n"}{end}'
$K get pods
kubectl get crd kafkas.kafka.strimzi.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
sed "s/kafka-system/$NS/g" $KDIR/cluster.yaml | kubectl apply --dry-run=server -f -
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/cluster.yaml | kubectl apply --dry-run=server -f -
```

<!-- gate: output -->

```text
published by the index: 945a43e45448aa345fdc9046630df6a320204923df756d1bee4af7502f073c25
pinned in this script:  945a43e45448aa345fdc9046630df6a320204923df756d1bee4af7502f073c25
downloaded file:        945a43e45448aa345fdc9046630df6a320204923df756d1bee4af7502f073c25
chart 1.4.0: the three digests agree
```

<!-- gate: output -->

```text
NAME: strimzi-operator
LAST DEPLOYED: Tue Dec 22 12:01:34 2026
NAMESPACE: p13-06-kafka
```

<!-- gate: output -->

```text
quay.io/strimzi/operator:1.4.0@sha256:e06a6319f408b919d357e3dda90c1d675171b984afae485c9c6688295c05e0d9
```

<!-- gate: output -->

```text
STRIMZI_POD_SECURITY_PROVIDER_CLASS=restricted
```

<!-- gate: output -->

```text
NAME                                        READY   STATUS    RESTARTS   AGE
strimzi-cluster-operator-58d774d47d-zj9qj   1/1     Running   0          36s
```

<!-- gate: output -->

```text
v1 served=true storage=true
```

The example's own apiVersion is refused by the server:

<!-- gate: output -->

```text
error: resource mapping not found for name: "bookstore-platform-kafka" namespace: "p13-06-kafka" from "STDIN": no matches for kind "Kafka" in version "kafka.strimzi.io/v1beta2"
ensure CRDs are installed first
```

With only the apiVersion changed, the same file passes:

<!-- gate: output -->

```text
kafka.kafka.strimzi.io/bookstore-platform-kafka created (server dry run)
```

**8e. The Kafka cluster and the node pool (lab override).** The example's
cluster asks for Kafka 3.7.0. The lab sets the version to 4.3.2 with `jq` on
the way in. It also lowers the memory and JVM heap of the node pool and the
entity operators, so that three brokers and the operators fit on the one kind
node (step 8l). The override does not edit the example files. The read-backs
show the settings the brokers run with. The node pool runs its nodes as both
broker and controller, the combined shape the example uses.

```sh
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/cluster.yaml | \
  kubectl create --dry-run=client -o json -f - | \
  jq --arg v $KAFKA_VERSION '.spec.kafka.version = $v | .spec.entityOperator.topicOperator = {resources: {requests: {cpu: "50m", memory: "192Mi"}, limits: {memory: "256Mi"}}, jvmOptions: {"-Xms": "96m", "-Xmx": "128m"}} | .spec.entityOperator.userOperator = .spec.entityOperator.topicOperator' | \
  kubectl apply -f -
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/nodepool.yaml | \
  kubectl create --dry-run=client -o json -f - | \
  jq '.spec.resources = {requests: {cpu: "100m", memory: "512Mi"}, limits: {memory: "768Mi"}} | .spec.jvmOptions = {"-Xms": "256m", "-Xmx": "256m"} | .spec.storage.volumes[0].size = "1Gi" | .spec.storage.volumes[0].deleteClaim = true' | \
  kubectl apply -f -
$K wait kafka/$CL --for=condition=Ready --timeout=900s
$K get kafkanodepool,pods
$K get kafka $CL -o jsonpath='{"kafka "}{.status.kafkaVersion}{" listeners="}{.status.listeners[*].name}{"\n"}'
$K get kafkanodepool bookstore-platform-kafka-pool -o jsonpath='{.spec.roles}{" replicas="}{.spec.replicas}{" "}{.spec.resources}{" "}{.spec.jvmOptions}{"\n"}'
$K get pod $BR-0 -o jsonpath='{.spec.containers[0].image}{"\n"}'
$K exec $BR-0 -- sh -c 'grep -hE "^(min.insync.replicas|default.replication.factor|auto.create.topics.enable|process.roles)=" /tmp/strimzi.properties'
```

<!-- gate: output -->

```text
kafka.kafka.strimzi.io/bookstore-platform-kafka created
```

<!-- gate: output -->

```text
kafkanodepool.kafka.strimzi.io/bookstore-platform-kafka-pool created
```

<!-- gate: output -->

```text
kafka.kafka.strimzi.io/bookstore-platform-kafka condition met
```

<!-- gate: output -->

```text
NAME                                                           DESIRED REPLICAS   ROLES                     NODEIDS
kafkanodepool.kafka.strimzi.io/bookstore-platform-kafka-pool   3                  ["controller","broker"]   [0,1,2]

NAME                                                            READY   STATUS    RESTARTS   AGE
# ...
```

<!-- gate: output -->

```text
kafka 4.3.2 listeners=tls
```

<!-- gate: output -->

```text
["broker","controller"] replicas=3 {"limits":{"memory":"768Mi"},"requests":{"cpu":"100m","memory":"512Mi"}} {"-Xms":"256m","-Xmx":"256m"}
```

<!-- gate: output -->

```text
quay.io/strimzi/kafka:1.4.0-kafka-4.3.2@sha256:a6510260e8b84b20c240a6bf5c3f0c16649b1234623aa7b7b7d14a1e0b3f97c3
```

<!-- gate: output -->

```text
process.roles=broker,controller
min.insync.replicas=2
auto.create.topics.enable=false
default.replication.factor=3
```

**8f. Topics, a user and Postgres.** The example's topics file creates six
topics. The script then adds three topics of its own, `lab.acks`, `lab.strict`
and `lab.orders`, and waits for the lab user `lab-client`. The Postgres tables
are `acked` (the records each run acknowledged), `deliveries` (step 8k) and the
two ledgers. The Postgres readiness probe is a TCP check on the loopback
address. The Postgres image starts a temporary server on the Unix socket only
while it initializes. A probe over the socket passes too early, and
`CREATE TABLE` fails. An earlier run of this lab failed that way.

`lab.strict` asks for three in-sync replicas (`min.insync.replicas: "3"`), and
`lab.acks` and `lab.orders` ask for two. The lab's one Kafka user may use only
the topics and groups with the lab's prefixes, and the cluster-level
`IdempotentWrite` the idempotent producer needs:

```yaml
apiVersion: kafka.strimzi.io/v1
kind: KafkaUser
metadata:
  name: lab-client
  namespace: p13-06-kafka
  labels: {strimzi.io/cluster: bookstore-platform-kafka}
spec:
  authentication: {type: tls}
  authorization:
    type: simple
    acls:
      - {resource: {type: topic, name: lab., patternType: prefix}, operations: [Read, Write, Describe, DescribeConfigs]}
      - {resource: {type: group, name: lab-, patternType: prefix}, operations: [Read, Describe]}
      - {resource: {type: cluster}, operations: [Describe, IdempotentWrite]}
```


```sh
sed -e "s/kafka-system/$NS/g" -e 's#kafka.strimzi.io/v1beta2#kafka.strimzi.io/v1#' $KDIR/topics.yaml | kubectl apply -f -
$K wait kafkatopic --all --for=condition=Ready --timeout=300s | wc -l
$K wait kafkauser/lab-client --for=condition=Ready --timeout=300s
$K get kafkatopic lab.acks lab.strict lab.orders
$K rollout status deploy/pg --timeout=300s
$PSQL -c "CREATE TABLE acked (run text, id int, part int, off bigint, PRIMARY KEY (run, id)); CREATE TABLE deliveries (grp text, id text, consumer text); CREATE TABLE ledger_plain (id text, consumer text); CREATE TABLE ledger_dedup (id text PRIMARY KEY, consumer text);"
$K get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,RESTARTS:.status.containerStatuses[0].restartCount
```

<!-- gate: output -->

```text
kafkatopic.kafka.strimzi.io/books.cdc created
kafkatopic.kafka.strimzi.io/orders.placed created
kafkatopic.kafka.strimzi.io/payments.completed created
kafkatopic.kafka.strimzi.io/payments.failed created
kafkatopic.kafka.strimzi.io/ml.predictions created
kafkatopic.kafka.strimzi.io/ml.drift created
```

<!-- gate: output -->

```text
9
```

<!-- gate: output -->

```text
kafkauser.kafka.strimzi.io/lab-client condition met
```

<!-- gate: output -->

```text
NAME         CLUSTER                    PARTITIONS   REPLICATION FACTOR   READY
lab.acks     bookstore-platform-kafka   1            3                    True
lab.strict   bookstore-platform-kafka   1            3                    True
lab.orders   bookstore-platform-kafka   3            3                    True
```

<!-- gate: output -->

```text
Waiting for deployment "pg" rollout to finish: 0 of 1 updated replicas are available...
deployment "pg" successfully rolled out
```

<!-- gate: output -->

```text
CREATE TABLE
CREATE TABLE
CREATE TABLE
CREATE TABLE
```

<!-- gate: output -->

```text
NAME                                                        READY       RESTARTS
bookstore-platform-kafka-bookstore-platform-kafka-pool-0    true        0
bookstore-platform-kafka-bookstore-platform-kafka-pool-1    true        0
bookstore-platform-kafka-bookstore-platform-kafka-pool-2    true        0
bookstore-platform-kafka-entity-operator-7cf4985d98-5fc6b   true,true   0
pg-5ccdf88749-fqphk                                         true        0
strimzi-cluster-operator-58d774d47d-zj9qj                   true        0
```

**8g. A healthy cluster.** Before any fault, the baseline: 1000 records at
acks=all, read back by the verifier, and the in-sync set of the lab topic. None
should be lost, and all three replicas should be in the ISR.

```sh
kpod p-base produce -topic lab.acks -run base -acks all -n 1000 -rate 500
kwait p-base 180
$K logs p-base
kpod v-base verify -topic lab.acks -run base
kwait v-base 120
$K logs v-base
kpod i-base isr -topic lab.acks -isr 3
kwait i-base 120
$K logs i-base
```

<!-- gate: output -->

```text
12:03:22.393 producing run=base topic=lab.acks acks=all n=1000 rate=500/s
12:03:24.393 all 1000 records handed to the client in 2.0s, waiting for the answers
12:03:24.400 run=base acks=all sent=1000 acked=1000 failed=0 elapsed=2.0s
```

<!-- gate: output -->

```text
run=base topic=lab.acks log_records=1000 distinct_ids=1000 acked=1000 lost_acked=0 duplicates_in_log=0
out_of_order inside_one_partition=0 across_the_topic=0
```

<!-- gate: output -->

```text
lab.acks partition 0 leader=0 replicas=[0 1 2] isr=[0 1 2]
```

<!-- gate: output -->

```text
check: healthy cluster, acks=all: no acknowledged record lost: ok
```

**8h. acks=1 with the followers stopped and the leader killed (deliberate).**
Two designs failed before this one. A replication throttle on the followers'
fetches, at 100000 and then at 10000 bytes per second, did not hold back the
in-sync followers. Kafka applies a follower throttle only to replicas that are
out of the ISR. Over three tries the loss was 0 to 128 records, and it was not
steady. A SIGSTOP sent with `kubectl exec` gave no loss in two runs. Those
runs also did not wait for the killed leader's container to stop (the
`wait_gone` line below), so the followers thawed while it still ran. The lab
uses the cgroup freezer, which stops every process of a container, and freezes
the followers' container cgroups from the kind node. The operator is scaled
to zero first, so the killed leader stays down until the followers have thawed
and the producer has finished. A leader restarted at once keeps its whole log,
so the loss needs a follower to take over first. In an earlier run a
restarted leader lost nothing.

The stop is a pause: the two followers keep their logs and stop fetching. The
leader is then killed with no grace period.

```sh
$K scale deploy/strimzi-cluster-operator --replicas=0
LEAD=$(leader_of lab.acks); F1=$(( (LEAD+1)%3 )); F2=$(( (LEAD+2)%3 )); echo "lab.acks is led by broker $LEAD, followers are brokers $F1 and $F2"
kpod p-acks1 produce -topic lab.acks -run acks1 -acks 1 -n 2000 -rate 500 -timeout 180s
klogwait p-acks1 producing 60; sleep 1
jfreeze $BR-$F1 1
jfreeze $BR-$F2 1
sleep 2
$K delete pod $BR-$LEAD --grace-period=0 --force --wait=false
wait_gone $BR-$LEAD
jfreeze $BR-$F1 0
jfreeze $BR-$F2 0
kwait p-acks1 600
$K logs p-acks1
kpod i-acks1a isr -topic lab.acks -isr 2 -wait 120s; kwait i-acks1a 150; $K logs i-acks1a
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-acks1b isr -topic lab.acks -isr 3 -wait 300s; kwait i-acks1b 330; $K logs i-acks1b
kpod v-acks1 verify -topic lab.acks -run acks1
kwait v-acks1 120
$K logs v-acks1
```

<!-- gate: output -->

```text
lab.acks is led by broker 0, followers are brokers 1 and 2
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-1: frozen 1
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-2: frozen 1
```

<!-- gate: output -->

```text
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "bookstore-platform-kafka-bookstore-platform-kafka-pool-0" force deleted from p13-06-kafka namespace
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-0: the broker container has stopped
```

<!-- gate: output -->

```text
12:03:39.598 producing run=acks1 topic=lab.acks acks=1 n=2000 rate=500/s
12:03:43.598 all 2000 records handed to the client in 4.0s, waiting for the answers
12:03:43.604 run=acks1 acks=1 sent=2000 acked=2000 failed=0 elapsed=4.0s
```

<!-- gate: output -->

```text
pod/i-acks1a created
pod/i-acks1a Succeeded
lab.acks partition 0 leader=1 replicas=[0 1 2] isr=[1 2]
```

<!-- gate: output -->

```text
run=acks1 topic=lab.acks log_records=855 distinct_ids=855 acked=2000 lost_acked=1145 duplicates_in_log=0
lost ids: first=856 last=2000 (1145 of the 2000 acknowledged records are not in the log)
out_of_order inside_one_partition=0 across_the_topic=0
```

<!-- gate: output -->

```text
check: acks=1: acknowledged records are gone after the leader is killed: ok
```

The producer saw 2000 acknowledgements. The log kept 855 records, and the
ids 856 to 2000 are the ones written while the followers were stopped.

The size of the loss is not a constant (see "Cited, not run" for the other
runs). What does not change is that acks=1 allows the loss, as the producer
docs say.

**8i. acks=all with the same stop and the same kill.** The same freeze, kill
and restart, with acks=all. The producer waits for the in-sync replicas, so it
could not be acknowledged while the followers were stopped. The run took 23.5 s
to answer 2000 records, against 4.0 s for acks=1 in step 8h. The verifier finds
nothing lost.

```sh
$K scale deploy/strimzi-cluster-operator --replicas=0
LEAD=$(leader_of lab.acks); F1=$(( (LEAD+1)%3 )); F2=$(( (LEAD+2)%3 )); echo "lab.acks is led by broker $LEAD, followers are brokers $F1 and $F2"
kpod p-all produce -topic lab.acks -run acksall -acks all -n 2000 -rate 500 -timeout 180s
klogwait p-all producing 60; sleep 1
jfreeze $BR-$F1 1
jfreeze $BR-$F2 1
sleep 2
$K delete pod $BR-$LEAD --grace-period=0 --force --wait=false
wait_gone $BR-$LEAD
jfreeze $BR-$F1 0
jfreeze $BR-$F2 0
kwait p-all 600
$K logs p-all
kpod i-alla isr -topic lab.acks -isr 2 -wait 120s; kwait i-alla 150; $K logs i-alla
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-allb isr -topic lab.acks -isr 3 -wait 300s; kwait i-allb 330; $K logs i-allb
kpod v-all verify -topic lab.acks -run acksall
kwait v-all 120
$K logs v-all
```

<!-- gate: output -->

```text
lab.acks is led by broker 1, followers are brokers 2 and 0
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-2: frozen 1
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-0: frozen 1
```

<!-- gate: output -->

```text
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "bookstore-platform-kafka-bookstore-platform-kafka-pool-1" force deleted from p13-06-kafka namespace
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-1: the broker container has stopped
```

<!-- gate: output -->

```text
12:04:43.325 producing run=acksall topic=lab.acks acks=all n=2000 rate=500/s
12:04:47.326 all 2000 records handed to the client in 4.0s, waiting for the answers
12:05:06.833 run=acksall acks=all sent=2000 acked=2000 failed=0 elapsed=23.5s
```

<!-- gate: output -->

```text
pod/i-alla created
pod/i-alla Succeeded
lab.acks partition 0 leader=0 replicas=[0 1 2] isr=[0 2]
```

<!-- gate: output -->

```text
run=acksall topic=lab.acks log_records=2000 distinct_ids=2000 acked=2000 lost_acked=0 duplicates_in_log=0
out_of_order inside_one_partition=0 across_the_topic=0
```

<!-- gate: output -->

```text
check: acks=all, min.insync.replicas 2: no acknowledged record lost: ok
```

**8j. Writes refused (deliberate).** The operator stays down. First broker 2
is deleted with the default grace period, so it shuts down cleanly and leaves
the ISR at once. The ISR of `lab.strict` is then `[0 1]`. Its writes need three
in-sync replicas, so the 20 acks=all writes fail with NOT_ENOUGH_REPLICAS. The
topic `lab.acks` needs two, and two are in sync, so its writes are
acknowledged. Then broker 1 is deleted too. Broker 0 is alone in the ISR of
`lab.acks`, and the writes to it are refused. Broker 0 also logs transitions to
UnattachedState and ProspectiveState, so it has lost the controller quorum.
Both stops were graceful. Brokers killed with no grace period were not tried,
so this step does not show the killed case that step 8h does.

```sh
$K scale deploy/strimzi-cluster-operator --replicas=0
$K delete pod $BR-2 --wait=true
kpod i-one isr -topic lab.strict -isr 2 -wait 90s; kwait i-one 120; $K logs i-one
kpod p-strict produce -topic lab.strict -run strict -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-strict 90
$K logs p-strict
kpod p-two produce -topic lab.acks -run two -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-two 90
$K logs p-two
# A second broker, in a pool whose nodes are also the controllers.
$K delete pod $BR-1 --wait=true
kpod p-three produce -topic lab.acks -run three -acks all -n 20 -rate 20 -retries 0 -timeout 20s
kwait p-three 90
$K logs p-three
kpod i-three isr -topic lab.acks -isr 1 -wait 30s; kwait i-three 60; $K logs i-three
$K logs $BR-0 --tail=300 | grep -E 'Completed transition to (Unattached|Prospective)State' | tail -2 | cut -c1-175
$K scale deploy/strimzi-cluster-operator --replicas=1
wait_brokers 600
kpod i-back isr -topic lab.acks -isr 3 -wait 300s; kwait i-back 330; $K logs i-back
kpod i-back2 isr -topic lab.strict -isr 3 -wait 300s; kwait i-back2 330; $K logs i-back2
```

<!-- gate: output -->

```text
pod "bookstore-platform-kafka-bookstore-platform-kafka-pool-2" deleted from p13-06-kafka namespace
```

<!-- gate: output -->

```text
pod/i-one created
pod/i-one Succeeded
lab.strict partition 0 leader=0 replicas=[0 1 2] isr=[0 1]
```

<!-- gate: output -->

```text
12:05:48.769 producing run=strict topic=lab.strict acks=all n=20 rate=20/s
12:05:48.969 all 20 records handed to the client in 0.2s, waiting for the answers
12:05:49.697 run=strict acks=all sent=20 acked=0 failed=20 elapsed=0.9s
  failed 20 x NOT_ENOUGH_REPLICAS: Messages are rejected since there are fewer in-sync replicas than required.
```

<!-- gate: output -->

```text
12:05:53.003 producing run=two topic=lab.acks acks=all n=20 rate=20/s
12:05:53.203 all 20 records handed to the client in 0.2s, waiting for the answers
12:05:53.207 run=two acks=all sent=20 acked=20 failed=0 elapsed=0.2s
```

<!-- gate: output -->

```text
check: min.insync.replicas 3 with two in sync: the write is refused with NOT_ENOUGH_REPLICAS: ok
check: min.insync.replicas 2 with two in sync: the writes are acknowledged: ok
```

<!-- gate: output -->

```text
pod "bookstore-platform-kafka-bookstore-platform-kafka-pool-1" deleted from p13-06-kafka namespace
```

<!-- gate: output -->

```text
12:06:00.609 producing run=three topic=lab.acks acks=all n=20 rate=20/s
12:06:00.809 all 20 records handed to the client in 0.2s, waiting for the answers
12:06:00.811 run=three acks=all sent=20 acked=0 failed=20 elapsed=0.2s
  failed 20 x NOT_ENOUGH_REPLICAS: Messages are rejected since there are fewer in-sync replicas than required.
```

<!-- gate: output -->

```text
pod/i-three created
pod/i-three Succeeded
lab.acks partition 0 leader=0 replicas=[0 1 2] isr=[0]
```

<!-- gate: output -->

```text
2026-12-22 12:06:03 INFO  [kafka-0-raft-io-thread] QuorumState:742 - [RaftManager id=0] Completed transition to UnattachedState(epoch=4, leaderId=OptionalInt.empty, votedKey=O
2026-12-22 12:06:03 INFO  [kafka-0-raft-io-thread] QuorumState:742 - [RaftManager id=0] Completed transition to ProspectiveState(epoch=4, leaderId=OptionalInt.empty, votedKey=
```

<!-- gate: output -->

```text
three brokers Ready
```

<!-- gate: output -->

```text
pod/i-back created
pod/i-back Succeeded
lab.acks partition 0 leader=0 replicas=[0 1 2] isr=[0 1 2]
```

**8k. A consumer group, one consumer killed.** Two groups read the same 2000
orders: `lab-plain`, which charges every delivery, and `lab-dedup`, which
inserts the event id into a primary key in the same transaction as its
ledger row. Each group has two consumers. The lab kills one consumer in each
group partway through, so its partitions move to the other consumer, and the
batch it had not committed is delivered again. The `assigned` lines below
show the survivors gaining partitions: `plain-b` gains partitions 1 and 2,
and `dedup-b` gains partition 0.

```sh
kpod p-orders produce -topic lab.orders -run orders -acks all -n 2000 -rate 1000
kwait p-orders 180
$K logs p-orders | tail -2
kpod v-orders verify -topic lab.orders -run orders
kwait v-orders 120
$K logs v-orders
kpod plain-a consume -group lab-plain -topic lab.orders -name plain-a -delay 5ms
kpod plain-b consume -group lab-plain -topic lab.orders -name plain-b -delay 5ms
kpod dedup-a consume -group lab-dedup -topic lab.orders -name dedup-a -delay 5ms -dedupe=true
kpod dedup-b consume -group lab-dedup -topic lab.orders -name dedup-b -delay 5ms -dedupe=true
$K wait --for=condition=Ready pod/plain-a pod/plain-b pod/dedup-a pod/dedup-b --timeout=120s
wait_ge "SELECT count(*) FROM deliveries WHERE grp = 'lab-plain'" 500 120
$K delete pod plain-a dedup-a --grace-period=0 --force --wait=false
wait_ge "SELECT count(DISTINCT id) FROM deliveries WHERE grp = 'lab-plain'" 2000 240
wait_ge "SELECT count(DISTINCT id) FROM deliveries WHERE grp = 'lab-dedup'" 2000 240
$K logs plain-b | grep -E 'assigned|revoked|lost' | cut -c1-120
$K logs dedup-b | grep -E 'assigned|revoked|lost' | cut -c1-120
$PSQL -c "SELECT grp, count(*) AS deliveries, count(DISTINCT id) AS events, count(*) - count(DISTINCT id) AS delivered_again FROM deliveries GROUP BY grp ORDER BY grp"
$PSQL -c "SELECT 'ledger_plain' AS ledger, count(*) AS rows, count(DISTINCT id) AS events FROM ledger_plain UNION ALL SELECT 'ledger_dedup', count(*), count(DISTINCT id) FROM ledger_dedup"
```

<!-- gate: output -->

```text
12:06:39.239 all 2000 records handed to the client in 2.0s, waiting for the answers
12:06:39.249 run=orders acks=all sent=2000 acked=2000 failed=0 elapsed=2.0s
```

<!-- gate: output -->

```text
run=orders topic=lab.orders log_records=2000 distinct_ids=2000 acked=2000 lost_acked=0 duplicates_in_log=0
out_of_order inside_one_partition=0 across_the_topic=2
```

<!-- gate: output -->

```text
12:06:54.994 plain-b assigned map[lab.orders:[0]]
12:07:01.504 plain-b revoked map[]
12:07:01.513 plain-b assigned map[lab.orders:[1 2]]
```

<!-- gate: output -->

```text
12:06:54.832 dedup-b assigned map[lab.orders:[1 2]]
12:07:03.340 dedup-b revoked map[]
12:07:03.346 dedup-b assigned map[lab.orders:[0]]
```

The first query counts what each group was handed, and the second counts what
each group's ledger holds. The topic's own order check was in the earlier
block: zero inversions inside a partition, and two across the topic.

<!-- gate: output -->

```text
    grp    | deliveries | events | delivered_again 
-----------+------------+--------+-----------------
 lab-dedup |       2011 |   2000 |              11
 lab-plain |       2380 |   2000 |             380
(2 rows)
```

<!-- gate: output -->

```text
    ledger    | rows | events 
--------------+------+--------
 ledger_plain | 2380 |   2000
 ledger_dedup | 2000 |   2000
(2 rows)
```

<!-- gate: output -->

```text
check: without the key, a killed consumer's batch is charged twice: ok
check: with the primary key, every event is charged exactly once: ok
```

[The consumer side](#the-consumer-side-commit-last-dedupe-by-key)
explains why the two ledgers differ.

**8l. Footprint and clean-up.** The footprint is each container's
`memory.current` from its cgroup, for the brokers, the operators and Postgres.
In this run they used 2068 MiB in total, and the kind node used 2.95 GiB of
the 15.33 GiB the runner has. A run on a laptop measured 1992 MiB for the same
seven containers and 3.28 GiB for the node, inside a 5.77 GiB limit. Both are
above the lab's aim of 1.8 GiB for the Pods. The JVM heaps were not trimmed
further, to avoid an out-of-memory kill. Clean-up deletes the lab's objects,
then the cluster-wide CRDs.

```sh
for p in $($K get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -E "^($BR-[0-9]|strimzi-cluster-operator|$CL-entity-operator|pg-)"); do \
  for c in $($K get pod $p -o jsonpath='{.spec.containers[*].name}'); do \
    echo "$p/$c $($K exec $p -c $c -- cat /sys/fs/cgroup/memory.current | awk '{printf "%.0f", $1/1048576}') MiB"; \
  done; \
done | awk '{print; s += $2} END {print "total, these containers: " s " MiB"}'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $KIND_CLUSTER-control-plane
$K delete pod -l app.kubernetes.io/name=kclient --wait=false | wc -l
$K delete kafkatopic,kafkauser --all --timeout=240s | wc -l
$K delete kafka,kafkanodepool --all --timeout=240s
helm -n $NS uninstall strimzi-operator
kubectl delete namespace $NS --timeout=240s
kubectl delete crd -l app=strimzi --timeout=120s | wc -l
docker rmi $IMG
```

<!-- gate: output -->

```text
bookstore-platform-kafka-bookstore-platform-kafka-pool-0/kafka 485 MiB
bookstore-platform-kafka-bookstore-platform-kafka-pool-1/kafka 443 MiB
bookstore-platform-kafka-bookstore-platform-kafka-pool-2/kafka 467 MiB
bookstore-platform-kafka-entity-operator-7cf4985d98-5fc6b/topic-operator 173 MiB
bookstore-platform-kafka-entity-operator-7cf4985d98-5fc6b/user-operator 179 MiB
pg-5ccdf88749-fqphk/pg 82 MiB
strimzi-cluster-operator-58d774d47d-tvhr7/strimzi-cluster-operator 239 MiB
total, these containers: 2068 MiB
```

<!-- gate: output -->

```text
NAME                      MEM USAGE / LIMIT     CPU %
bookstore-control-plane   2.945GiB / 15.33GiB   20.91%
```

<!-- gate: output -->

```text
22
```

<!-- gate: output -->

```text
kafka.kafka.strimzi.io "bookstore-platform-kafka" deleted from p13-06-kafka namespace
kafkanodepool.kafka.strimzi.io "bookstore-platform-kafka-pool" deleted from p13-06-kafka namespace
```

<!-- gate: output -->

```text
release "strimzi-operator" uninstalled
```

<!-- gate: output -->

```text
namespace "p13-06-kafka" deleted
```

<!-- gate: output -->

```text
10
```

<!-- gate: output -->

```text
Untagged: p13-06-kclient:lab
Deleted: sha256:07e7c347e4e125533906c99b7a8353f84663648b5a817b53b9de561eaef26e22
```

### Cited, not run

Step 8 ran on one kind cluster on a runner. These items rest on a source, or
on a run that is not in the transcript:

- **More than one recording.** The transcript's step 8 is one run on a
  GitHub-hosted runner, so the 1145 lost records are from one run. A laptop
  run of the same script lost 995, and runs of earlier versions on a runner
  lost between 0 and 10, and three tries with a replication throttle lost
  between 0 and 128, so the size of the loss is not a constant. The basis
  for the loss is the `acks=1` text in the producer docs (ProducerConfig.java
  at 4.3.2) and `replica.lag.time.max.ms` in ReplicationConfigs.java.
- **Two killed brokers in the combined pool.** Step 8j stops two brokers
  gracefully, so the in-sync list shrinks before the controller quorum goes.
  Kafka's KRaft page says a majority of the controllers must stay alive to
  keep the metadata quorum, and the Eligible Leader Replicas page describes
  what happens to leadership. A crash was not tried.
- **Transactions and `read_committed`.** Not run. The basis is the "Message
  Delivery Semantics" section of Kafka's design page: exactly-once between
  Kafka topics, and cooperation from the destination for anything else.
- **A saga with a failure injected.** Not run. The example has no
  compensation consumer, as the mental model and "The compensation path" in
  this chapter say, so there is nothing to inject a failure into. The
  Microsoft saga page in the sources describes the pattern. No other source
  was used. A saga with a declined card, a cancellation and a failing refund
  is run in
  [20.08](../20-services-behind-the-platform/08-a-process-that-takes-days.md),
  with its own program.
- **A smaller footprint.** The aim was under 1.8 GiB of Pods. The lab measured
  2068 MiB on the runner, and 1992 MiB on a laptop.



## How it works under the hood

**The outbox publisher loop.** Every two seconds the publisher runs one
transaction. It selects up to 100 unpublished rows, ordered by
`created_at`, with `FOR UPDATE SKIP LOCKED`. Each row is published with
`Key = event_id`, its `published_at` is set, and the transaction commits.
Replicas that poll together claim disjoint batches: a row another replica
holds is skipped, not waited on, so no row is claimed twice. If a replica
crashes before it commits, its rows are still unpublished and go out
again, and consumers dedupe on `event_id`. The partial index on
`WHERE published_at IS NULL` keeps the scan fast after years of history.

**The payments-worker loop.** A Kafka consumer in group `payments-worker`
reads `orders.placed`. For each message the worker does the following,
and commits the offset only at the end.

1. Looks up `event_id` in `payments`. A row means an earlier attempt
   already charged. The worker reuses the stored payment intent and
   skips Stripe.
2. Otherwise it POSTs the message to `payments-gateway:8080/charge`.
3. On a 2xx answer, it inserts `(event_id, payment_intent_id, status)`
   into `payments` with `ON CONFLICT DO NOTHING`, publishes the outcome
   to `payments.completed`, and commits.
4. On a 4xx answer, the outcome is final. A declined card returns 402.
   The worker publishes to `payments.failed` and commits. Retrying a
   declined card would only repeat the decline.
5. On a 5xx, a transport error, or a failed database write or publish,
   nothing is committed. The same message is retried with a pause that
   doubles from one second up to 30 seconds. The partition waits. A
   charge is never skipped, and a stuck gateway stops the partition, which
   is the failure you want for money.

**Stripe's idempotency contract.** Every charge the gateway makes passes
`IdempotencyKey = event_id`. The key comes from the outbox row, which was
committed to Postgres before the message existed. The consumer reads it
from the message. It is never generated in the process: a key minted on
each attempt would give every retry its own charge. Stripe keeps the
first response for at least 24 hours, so a retry inside that window
creates no second charge. After that window, the `payments` table answers.

**Webhook signature verification.** The `Stripe-Signature` header has the
form `t=<TIMESTAMP>,v1=<SIGNATURE>`. The signature is HMAC-SHA256 of
`<TIMESTAMP>.<RAW_BODY>`, keyed by the webhook secret. The verifier checks
the timestamp against a tolerance window, recomputes the HMAC, and compares
in constant time. The `stripe-go/v76` SDK's `webhook.ConstructEvent` does
all three. The gateway calls it on the raw body before it parses anything,
and a body that fails returns 401 without being decoded.

**Kafka identity and ACLs.** Each client connects to the TLS listener on
port 9093 with the certificate in its own KafkaUser secret. The listener
checks that certificate against the cluster CA. The simple authorizer then
checks each produce and each fetch against that user's ACLs. The outbox
publisher may write `orders.placed`. The worker may read it and write the
two payment topics. The webhook receiver may write the two payment topics.
The orders-service that consumes `payments.completed` in production gets
its own KafkaUser. It is not in the example.

**The compensation path.** On a 4xx the worker publishes to
`payments.failed`. The compensating consumer is an event like any other.
Production runs it as a separate step, in the orders-service, in one local
transaction:

```text
on payments.failed(event_id, order_id, reason):
  begin TX
    UPDATE orders SET status = 'cancelled', cancel_reason = $reason WHERE id = $order_id
    UPDATE inventory SET reserved = reserved - 1 WHERE order_id = $order_id
    INSERT INTO outbox (...) VALUES ('OrderCancelled', ...)   -- another event
  commit
  -- The OrderCancelled event triggers email-notification + refund-Stripe
```

The compensation is itself an event in the outbox, so it is fully traceable.

**Two-phase commit (the rejected path).** XA and 2PC need a transaction
manager that both Postgres and Kafka talk to. Postgres supports XA through
`PREPARE TRANSACTION`. Kafka has no XA broker. Projects such as Apache
Aries and Atomikos synthesize XA with non-XA participants, but they are
operationally heavy and add a single point of failure. The outbox pattern
is simpler: one durable system (Postgres), and a publisher that is a
stateless reconciler. Pick the outbox.

**Cross-region: Stripe is global; the outbox is regional.** Stripe runs
once, globally. There is no regional Stripe. The outbox and Kafka are
regional: writes go to the writer region's CNPG primary, and the publisher
in that region fans out to that region's Kafka. On a writer-region failover
(ch.13.03), the old region's outbox stays in its CNPG as a reader, and the
new writer's outbox continues. Stripe webhooks point at the platform's edge
DNS, which the ch.13.03 DR drill flips to the new writer.

### What each acknowledgement promises

The producer setting `acks` decides how many replicas must hold a record
before the broker answers. The producer config documentation for Kafka 4.3.2
gives these two values in its own words (ProducerConfig.java, ACKS_DOC). For
`acks=1`:

> the leader will write the record to its local log but will respond
> without awaiting full acknowledgement from all followers. In this case
> should the leader fail immediately after acknowledging the record but before
> the followers have replicated it then the record will be lost.

For `acks=all`:

> the leader will wait for the full set of in-sync replicas to
> acknowledge the record. This guarantees that the record will not be lost as
> long as at least one in-sync replica remains alive.

`acks=0` does not wait for the broker at all. The producer default is
`acks=all`. `enable.idempotence` defaults to true since Kafka 3.0, and it
needs `acks=all`. If the settings conflict and idempotence is not set
explicitly, Kafka turns idempotence off. Idempotence stops a retried send from
writing a duplicate. Transactions are a Kafka-to-Kafka feature: the
transactional producer and read_committed consumers give exactly-once between
topics, and they do not cover Stripe or Postgres.

Kafka's design page ("Message Delivery Semantics", at 4.3.2) names three
guarantees and says the question splits in two: how a record is published,
and when the consumer saves its position. The settings above map onto them
like this:

- At most once: a record may be lost and is never delivered twice. On the
  producer side that is `acks=0`, or sends with retries off (the producer
  docs for `acks` and `retries`). On the consumer side the design page gives
  the case of saving the position before processing. Step 8h shows a
  producer-side loss, though `acks=1` with retries is not at most once: it is
  acknowledged loss, a record the producer was told was safe and that is
  gone. With `acks=1`, 1145 acknowledged records are gone.
- At least once: a record is not lost and may arrive twice. On the producer
  side that is `acks=all` with retries and idempotence off, where a resend can
  write a record again. With idempotence on, the default, a retried send
  writes the record once per partition (design page, ProducerConfig). Step 8i
  ran idempotent, so it shows nothing lost, not a duplicate. On the consumer
  side it is processing first and saving the position after, so a crash
  replays the batch (the design page gives both). Step 8k shows the consumer
  half: a killed consumer's batch is delivered twice.
- Effectively once: at least once, plus an effect that is safe to repeat.
  Kafka does not give it between a topic and Postgres. The ledger with a
  primary key in the consumer section below does, and step 8k charges each
  event once.

Each partition has an in-sync replica set (ISR). With acks=all the leader
waits only for the ISR. Four settings decide what the ISR does to a write:

- `min.insync.replicas` (default 1; the example's cluster sets 2). With
  acks=all, a write fails with NOT_ENOUGH_REPLICAS when the ISR is smaller
  than this. Step 8j shows it.
- `replica.lag.time.max.ms` (default 30000). The leader removes a follower
  from the ISR when the follower has not fetched, or has not caught up, for
  this long. A broker that stops gracefully leaves the ISR at once. A broker
  that is killed stays in it until this time passes or the controller fences
  it.
- `unclean.leader.election.enable` (default false). With it false, the
  controller does not pick a replica outside the ISR as leader, except an
  eligible leader replica (below). That stops a stale replica from taking
  over. It does not stop acks=1 from losing records, because the new leader
  can be an ISR member that never received the acknowledged tail.
- Eligible leader replicas (ELR). Kafka documents ELR as on by default for
  new clusters from 4.1. The lab did not check whether this cluster has it.
  The Kafka docs call an ELR safe to become leader even though it is outside
  the ISR. Read that page before you rely on failover behaviour.

Kafka keeps order only within a partition. The outbox publisher in "The
outbox publisher loop" keys each record by `event_id`, so two events of one
order can land in different partitions, and a consumer can see them out of
order. Key by the order's `aggregate_id` when the order of events matters.
Step 8k's verifier reports the two counts separately, for a topic with three
partitions:

<!-- gate: output -->

```text
out_of_order inside_one_partition=0 across_the_topic=2
```

Zero inside a partition is the guarantee Kafka makes. The count across the
topic is not a guarantee, and here it is not zero.

The outbox pattern stays as it is. Its publisher writes the same records. A
Debezium connector with the outbox event router can replace the Go publisher
and read the write-ahead log instead of polling. The Quick Reference has the
connector fragment, and
[13.05](../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md)
is where the Kafka cluster and its listener come from.

The router was run on its own, without Strimzi, by
[13-05-debezium.sh](../examples/security-lab/labs/13-05-debezium.sh)
([run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51766792769),
[transcript](../examples/security-lab/evidence/13-06.txt)).
The router expects columns named `id` and `aggregateid`. With only
`route.by.field` set, the task failed on this chapter's table:

<!-- gate: output -->

```text
asis connector=RUNNING task=FAILED
Caused by: org.apache.kafka.connect.errors.DataException: id is not a valid field name
```

With the two column names set, and the payload expanded as JSON, as in the
Quick Reference fragment, the row arrived in `outbox.event.orders`. The line
shows headers (the `id` header carries `event_id`), key and value:

<!-- gate: output -->

```text
__debezium.context.connectorLogicalName:named,__debezium.context.taskId:0,__debezium.context.connectorName:postgresql,__debezium.context.runId:01a2aca6-4964-7660-8d59-1ce9694a3bd1,id:6f1c1d2e-0000-4000-8000-000000000001 "order-17"  {"total_cents":4999,"schema_version":1}
```

Step 8h and step 8i run the same kill with two settings. Their verifier lines
are these:

<!-- gate: output -->

```text
run=acks1 topic=lab.acks log_records=855 distinct_ids=855 acked=2000 lost_acked=1145 duplicates_in_log=0
```

<!-- gate: output -->

```text
run=acksall topic=lab.acks log_records=2000 distinct_ids=2000 acked=2000 lost_acked=0 duplicates_in_log=0
```

Step 8h stops the two followers with the cgroup freezer. From Kafka's side
they are paused: they stop fetching and keep their logs. Chapter
[11.16](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md)
shows a paused etcd leader acting after its lease, the same kind of pause.
The 1145 lost records are one run; "Cited, not run" says what other runs gave.

The refusal in step 8j looks like this on the producer, with
`min.insync.replicas` unmet:

<!-- gate: output -->

```text
  failed 20 x NOT_ENOUGH_REPLICAS: Messages are rejected since there are fewer in-sync replicas than required.
```

### The consumer side: commit last, dedupe by key

A consumer group does not give exactly-once on its own. It gives you the
choice of when the offset is committed. The worker in the loop above commits
last, after the charge, the `payments` row and the publish. A crash before
that commit replays the message. For money that is the safe side, so the
replay has to be harmless, and the worker's table is what makes it harmless.

The worker's `payments` row, inserted with `ON CONFLICT DO NOTHING` (step 3
of the worker loop), is its dedup key. Postgres's INSERT page says `ON CONFLICT
DO NOTHING` "simply avoids inserting a row as its alternative action". The
effect and the key must commit in one transaction. In the lab the effect
is a ledger row, and the key goes into the same transaction, so the row exists
exactly when the key does. The offset commit is another system, the group
coordinator in Kafka, and it cannot join the Postgres transaction. Take the
two orders of failure:

- The effect commits, then the process crashes before a separate key write.
  The replay finds no key and repeats the effect. This is the gap the single
  transaction closes.
- The offset commits before the effect. A crash then loses the message
  altogether, because nothing replays it.

Stripe is outside any Postgres transaction, so for the charge itself the
`Idempotency-Key` does the job of the key, and the `payments` row records the
outcome.

The table never expires. A replay weeks later still finds the row.
[Production notes](#production-notes) explains why Stripe's 24-hour key window
is not enough on its own.

Step 8k ran two groups over the same 2000 orders and killed one consumer in
each. Both groups saw the replay: 380 deliveries of an order already seen in
the plain group, 11 in the dedup group. The plain ledger wrote a row for every
delivery and holds 2380 rows for 2000 events. The dedup ledger holds 2000
rows, because each replayed insert hit the primary key and did nothing. The
count of repeated deliveries changes from run to run, since it depends on what
the killed consumer had not yet committed. The 2000 does not change.

What the owner of a consumer does about lag, poison messages, dead letters and
replay is in
[20.07](../20-services-behind-the-platform/07-running-a-message-pipeline-from-the-consumer-side.md).

The lab settings decide the duplicate count. The client commits once per
fetched batch, after it has processed every record in it, at 5 ms per record.
A force-deleted consumer's uncommitted batch is redelivered once its 6 s
session expires, and a larger batch means more duplicates.

## Production notes

> **In production:** **Replay is the catastrophic-recovery path, and it
> goes through the table.** Suppose a worker bug charged the wrong amounts
> for an hour and you must replay `orders.placed` from an earlier offset.
> Every message then passes through the check in step 1 above. Rows
> already in `payments` are skipped. Without that table, a replay weeks
> later would reach Stripe after its key window closed and charge again.
> Kafka keeps `orders.placed` for 7 days (`kafka/topics.yaml`). An older
> replay starts from the outbox table, so drill that path in staging before
> you need it.

> **In production:** **Run dedicated controllers.** The example's
> `nodepool.yaml` used to call three combined nodes the smallest production
> shape, and a reader may carry that view over.
> [Strimzi's deployment guide](https://strimzi.io/docs/operators/1.4.0/deploying.html)
> says otherwise. In a typical production environment, use dedicated broker
> and controller nodes, and keep the dual-role configuration for development
> or testing. Step 8j shows the cost of the combined shape. With two of three
> nodes stopped, the survivor lost the controller quorum as well as its
> in-sync peers.
> Give the controllers their own nodes, three of them, and scale the brokers
> apart from them. The example stays as a lab shape.

> **In production:** **Strimzi 1.x serves only the v1 API.** Strimzi 1.0.0
> removed `v1beta2` from its CRDs, so the example's manifests need the
> apiVersion changed first (step 8d). Before an upgrade from a Strimzi older
> than 1.0.0, convert the custom resources to v1, as the deployment guide's
> upgrade section describes. Strimzi 1.3.0 and later support Kubernetes 1.32
> and newer. Strimzi 0.40.0 does not start on Kubernetes 1.37.0 (step 8c),
> and fabric8 issue 7037 reports the same parse failure on 1.33. The failure
> comes at start-up, after the Helm install has succeeded.

> **In production:** **Dedupe the webhook receiver too.** Stripe redelivers
> a webhook when the receiver is down or slow. This chapter's receiver does
> not dedupe on `event.id`. Production adds a table keyed on `event.id`
> and answers a duplicate with 200. Stripe stops retrying on any 2xx, so 200
> is the right reply to an event already seen.

> **In production:** **Do NOT 2PC across Postgres and Kafka.** The outbox
> gives the same durability guarantee at a fraction of the operational cost.
> The walkthrough above records the rejected path, so an engineer who is
> tempted to "fix" the outbox with 2PC has the documented answer.

> **In production:** **Shadow the gateway before the cutover.** Before you
> move production traffic from v1 to v2 (the ch.13.01 migration table), run
> the gateway in shadow mode. It calls Stripe, logs the outcome, and compares
> it with v1's, and it never answers the customer. Shadow for a week, and cut
> over only at 100 % parity. This chapter does not ship the switch. Production
> adds it with the parity dashboard in ch.13.09.

## Quick Reference

```sh
# Schema: the outbox, the payments table and the per-role grants
psql "$DB_DSN" -f examples/bookstore-platform/payments/outbox-ddl.sql

# Build images
cd examples/bookstore-platform/app/events && docker build -t bookstore-platform/events:dev .
cd examples/bookstore-platform/app/payments-gateway && docker build -t bookstore-platform/payments-gateway:dev .
kind load docker-image bookstore-platform/events:dev --name bookstore-platform-us-east
kind load docker-image bookstore-platform/payments-gateway:dev --name bookstore-platform-us-east

# Sandbox keys: typed at the prompt, never on the command line
read -rs STRIPE_KEY
printf '%s' "$STRIPE_KEY" | kubectl -n bookstore-platform-payments \
  create secret generic stripe-api-key --from-file=api-key=/dev/stdin
unset STRIPE_KEY
read -rs WEBHOOK_SECRET
printf '%s' "$WEBHOOK_SECRET" | kubectl -n bookstore-platform-payments \
  create secret generic stripe-webhook-secret --from-file=webhook-secret=/dev/stdin
unset WEBHOOK_SECRET

# Production: ESO fills every credential from Vault, and Strimzi the Kafka users
kubectl apply -f examples/bookstore-platform/payments/stripe-eso-externalsecret.yaml
kubectl apply -f examples/bookstore-platform/payments/kafka-users.yaml

# Apply the stack (the authorization policy needs Istio)
kubectl apply -f examples/bookstore-platform/payments/outbox-publisher.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-worker.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-webhook-receiver.yaml
kubectl apply -f examples/bookstore-platform/payments/payments-webhook-authz.yaml
kubectl apply -f examples/bookstore-platform/app/payments-gateway/deployment.yaml
kubectl apply -f examples/bookstore-platform/app/payments-gateway/service.yaml
```

Minimal skeletons:

```yaml
# Config fragment for a Strimzi KafkaConnector running the Debezium outbox
# EventRouter. It is an alternative to the Go publisher. The connector's
# database user, its password and its KafkaUser are set in their own
# secrets and are not shown here.
spec:
  class: io.debezium.connector.postgresql.PostgresConnector
  tasksMax: 1
  config:
    database.hostname: <CNPG-RW>
    database.dbname: <DB>
    table.include.list: bookstore_platform.outbox
    transforms: outbox
    transforms.outbox.type: io.debezium.transforms.outbox.EventRouter
    transforms.outbox.route.by.field: aggregate
    # This table's columns are not the router's defaults (id, aggregateid).
    transforms.outbox.table.field.event.id: event_id
    transforms.outbox.table.field.event.key: aggregate_id
    # Send the payload as a JSON object, not as an escaped string.
    transforms.outbox.table.expand.json.payload: "true"
    value.converter: org.apache.kafka.connect.json.JsonConverter
    value.converter.schemas.enable: "false"
    # pgoutput is built into PostgreSQL; the default plug-in is not.
    plugin.name: pgoutput
```

```go
// Stripe call with idempotency-key (extract; full source at
// examples/bookstore-platform/app/payments-gateway/main.go)
params := &stripe.PaymentIntentParams{
    Amount:   stripe.Int64(amountCents),
    Currency: stripe.String("usd"),
    Confirm:  stripe.Bool(true),
}
params.IdempotencyKey = stripe.String(eventID)  // <-- the critical line
pi, err := paymentintent.New(params)
```

Checklist (payments wired correctly when all seven are yes):

- [ ] The `outbox` and `payments` tables exist. The outbox has the partial
      index on `WHERE published_at IS NULL`, and each role holds only the
      grants in `outbox-ddl.sql`.
- [ ] `outbox-publisher` runs 3 replicas, and its logs show batches from
      more than one Pod.
- [ ] Stripe `Idempotency-Key` is set from the outbox `event_id` on every
      call (grep `payments-gateway` source for it).
- [ ] The webhook receiver refuses a missing and a forged `Stripe-Signature`
      header (§6, steps 1 and 2).
- [ ] Each KafkaUser holds only the ACLs in `kafka-users.yaml`, and the Kafka
      CR runs the simple authorizer.
- [ ] A declined card (402) is published to `payments.failed` and committed,
      and is not retried.
- [ ] Replay: a new consumer group reading `orders.placed` from the earliest
      offset charges no order twice. Drill it in staging. The Stripe key
      alone does not cover it after 24 hours.

Run the Kafka lab (step 8; heavy, run it alone) from the `full-guide/`
directory:

```sh
bash examples/security-lab/labs/13-06-kafka.sh
```

| Producer setting | Default | Use it | Why |
|---|---|---|---|
| `acks` | `all` | `all` | `acks=1` acknowledges before the followers copy the record (step 8h) |
| `enable.idempotence` | `true` since 3.0 | leave it on | a retried send cannot write a duplicate; it needs `acks=all` |

| Broker or topic setting | Default | This chapter | Effect |
|---|---|---|---|
| `min.insync.replicas` | 1 | 2 in the cluster, 3 on `lab.strict` (step 8j) | acks=all fails with NOT_ENOUGH_REPLICAS below it |
| `replica.lag.time.max.ms` | 30000 | default | removes a silent follower from the ISR after this time |
| `unclean.leader.election.enable` | false | false | a replica outside the ISR cannot lead, unless it is an ELR |

Node pool override (a fragment, not a complete manifest; the example's
`nodepool.yaml` supplies the rest, and step 8e shows the `jq` that also sets
the volume size and `deleteClaim`):

```yaml
spec:
  resources:
    requests:
      cpu: 100m
      memory: 512Mi
    limits:
      memory: 768Mi
  jvmOptions:
    "-Xms": 256m
    "-Xmx": 256m
```

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **What does the transactional outbox pattern solve that "write to DB then
   publish to Kafka" does not?**
    <details><summary>Show answer</summary>

    The dual-write problem: if the app commits the DB write and then crashes
    before publishing to Kafka, the event is lost, and DB and Kafka are out of
    sync. With the outbox, the app commits *both* the business state and the
    outbox row in one Postgres transaction. A separate process (Debezium
    reading the WAL, or a poller that uses `SELECT ... FOR UPDATE SKIP LOCKED`)
    reads the outbox table and publishes to Kafka. Even if the publisher
    crashes, the row stays in the outbox and gets published on restart. The
    atomicity is on the Postgres side; Kafka is downstream and at-least-once.
    Idempotent consumers handle the duplicates.

    </details>

2. **Your payments-worker processes order X, calls Stripe, charges the
   customer, then crashes before writing "paid" to the DB. On restart, it
   processes order X again. What stops the customer being charged twice?**
    <details><summary>Show answer</summary>

    Two things, one for each window. Within 24 hours, the Stripe
    `Idempotency-Key` (the outbox `event_id`) makes Stripe return the original
    response. The retry gets the same charge, and no second one is created.
    Beyond that window, the `payments` table answers: a row for the event means
    the worker reuses the stored payment intent and makes no call. The
    discipline is the same in both cases: every external side effect carries a
    key derived from the originating event, and the key is stable across
    retries. Without it, every retry is a new charge.

    </details>

3. **A teammate proposes verifying Stripe webhooks by checking the source IP.
   Why is this insufficient?**
    <details><summary>Show answer</summary>

    IPs can be spoofed in some attack models, IPs change without notice (Stripe
    doesn't commit to a fixed IP range), and a NAT or proxy in your network may
    rewrite the source IP. The right verification is the `Stripe-Signature`
    header: HMAC-SHA256 of the request body with the webhook signing secret.
    The receiver recomputes the HMAC and constant-time-compares. This proves
    the message came from Stripe and wasn't tampered with in flight. The
    signing secret comes from Vault through ESO and rotates independently. IP
    allowlists are defense in depth at the network layer (an Istio
    AuthorizationPolicy), not a substitute for signature verification.

    </details>

4. **The saga: order placed, then payment declined, then compensation. Walk
   through the events.**
    <details><summary>Show answer</summary>

    (1) The outbox row for `OrderPlaced` commits with the order, and the
    publisher sends it to `orders.placed`. (2) `payments-worker` consumes it
    and asks the gateway to charge with the order's `event_id` as the key. (3)
    Stripe declines the card, and the gateway answers 402. (4) The worker
    treats 402 as final and publishes the outcome to `payments.failed`, then
    commits. (5) In production, the orders-service consumes `payments.failed`
    and cancels the order in one local transaction, writing an `OrderCancelled`
    outbox row. (6) The inventory service consumes `OrderCancelled` and
    releases the held stock. Each step is local state plus a local event. The
    saga is the sequence, not a distributed transaction. Compensation means
    "did partial work, now undo it with another event", because there is no
    distributed transaction to roll back.

    </details>

5. **Hands-on: stop the `payments-worker` Pod mid-charge, after Stripe has
   charged but before the `payments` row is written. Restart the Pod. What
   happens?**
    <details><summary>Expected behaviour, from the code in
    payments.go</summary>

    This chapter's lab does not run the worker, so this is the expected
    behaviour, read from `payments.go`. The consumer group redelivers the
    in-flight message, because it was never committed. `chargeOnce` finds no
    `payments` row, since the crash came before the insert, and calls the
    gateway with the same `event_id`. Inside the 24-hour window, Stripe returns
    the first charge, so no second charge is made. The worker inserts the row,
    publishes the outcome, and commits. The customer is charged once. If the
    crash came after the insert, the row exists, and the worker makes no call
    at all. Either way the outcome is one charge and one completion event.

    </details>

6. **A producer runs with `acks=1`. Every send returns success, and after the
   leader is killed the topic is missing some of those records. What
   happened, and what do you change?**
    <details><summary>Show answer</summary>

    The leader acknowledged each record after its own write, before any
    follower had copied it. When the leader died, the new leader came from a
    replica that never held the tail. Step 8h shows 1145 of the 2000
    acknowledged records gone in the recorded run. Change the producer to
    `acks=all`, keep idempotence on, and keep `min.insync.replicas` at 2 or
    more. Step 8i shows the same kill with nothing lost. The cost is latency:
    the producer waits for the followers. In step 8i the 2000 records took
    23.5 s, against 4.0 s.

    </details>

7. **Three combined nodes, and two of them stop. What refuses writes, and what
   else is lost?**
    <details><summary>Show answer</summary>

    With `min.insync.replicas` at 2 or 3, the one broker left in the ISR refuses
    `acks=all` writes with NOT_ENOUGH_REPLICAS (step 8j). The stop also costs
    the controller quorum. The survivor logs transitions to UnattachedState and
    ProspectiveState, so no metadata change, such as a leader election, can
    commit until a second node returns. The two stops in step 8j were graceful.
    A crash with no grace period would leave the dead brokers in the ISR until
    `replica.lag.time.max.ms` passes or the controller fences them.

    </details>

8. **Why does the `ON CONFLICT DO NOTHING` insert belong in the same
   transaction as the effect, and not in a separate step after it?**
    <details><summary>Show answer</summary>

    The offset commit is a separate system, so it cannot make the key and the
    effect atomic with each other. Put them in one transaction, and the row
    exists exactly when the effect does. A replay then sees the key and writes
    nothing. Step 8k shows the cost of having no key: the plain ledger holds
    2380 rows for 2000 events and the keyed ledger holds 2000. The lab did not
    run the separate-step order. The argument that a crash between the effect
    and a later key write replays and charges again is reasoning, not a
    recorded result.

    </details>

## Further reading

- **Stripe: Webhooks docs (signature verification + best practices)**
  <https://docs.stripe.com/webhooks>.
- **Stripe: Idempotent requests (the key window)**
  <https://docs.stripe.com/api/idempotent_requests>.
- **Debezium: Outbox Event Router**
  <https://debezium.io/documentation/reference/stable/transformations/outbox-event-router.html>;
  the canonical "outbox pattern via CDC" reference.
- **Strimzi KafkaConnect** (Connect cluster + connectors)
  <https://strimzi.io/docs/operators/latest/configuring.html>.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Event Sourcing* (ch.7)**:
  the durable-event-log pattern this chapter applies to payments.
- **Microsoft Docs: Saga design pattern**
  <https://learn.microsoft.com/en-us/azure/architecture/reference-architectures/saga/saga>.

- **Apache Kafka: design, message delivery semantics (4.3.2)**
  <https://raw.githubusercontent.com/apache/kafka/4.3.2/docs/design/design.md>.
- **Apache Kafka: producer configs (ProducerConfig.java, 4.3.2)**
  <https://raw.githubusercontent.com/apache/kafka/4.3.2/clients/src/main/java/org/apache/kafka/clients/producer/ProducerConfig.java>.
- **Apache Kafka: Eligible Leader Replicas**
  <https://raw.githubusercontent.com/apache/kafka/4.3.2/docs/operations/eligible-leader-replicas.md>.
- **Strimzi CHANGELOG (v1 API, from 1.0.0)**
  <https://raw.githubusercontent.com/strimzi/strimzi-kafka-operator/1.4.0/CHANGELOG.md>.
- **fabric8 issue 7037: Kubernetes version detection**
  <https://github.com/fabric8io/kubernetes-client/issues/7037>.
- **PostgreSQL: INSERT, and ON CONFLICT**
  <https://www.postgresql.org/docs/17/sql-insert.html>.
- **microservices.io: the transactional outbox**
  <https://microservices.io/patterns/data/transactional-outbox.html>.
- **Apache Kafka: KRaft (controllers and the metadata quorum)**
  <https://raw.githubusercontent.com/apache/kafka/4.3.2/docs/operations/kraft.md>.
- **Strimzi deployment guide (node roles, upgrading to 1.x)**
  <https://strimzi.io/docs/operators/1.4.0/deploying.html>.
