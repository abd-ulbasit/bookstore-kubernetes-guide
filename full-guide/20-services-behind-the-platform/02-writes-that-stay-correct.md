# Writes that stay correct: API contracts, idempotency keys, isolation and lost updates

> A write that times out may already be committed. This chapter makes a
> retried POST store one order, and makes two buyers who race for the last
> copy leave the stock right. It does both with a contract a caller can rely
> on, and with isolation that the database enforces.

**Estimated time:** the recorded lab run took 356 seconds, plus reading

**Tier:** A (containers only, no cluster). Run it only against machines and
databases you own.

**Prerequisites:**

- [Part 02 ch.08][ch0208]: why callers retry
- [Part 05 ch.02](../05-security/02-pod-security.md): the hardening fields that
  the lab's containers set as flags
- [Part 20 ch.01][ch2001], the Go service this chapter starts from
- a local Docker engine, `curl` and `openssl`

**You'll know after this:**

- explain why a timed-out write can be committed, and how a key lets the
  caller ask again without a second write
- scope a key to one tenant and one logical request, and refuse a reused key
  that carries different content
- map each status code to what the caller does next, including when to retry
  with the same key
- choose the isolation level, lock or version check that stops a lost update,
  an oversell or a write skew, and say what each one costs
- write an error body with no internal text, and check a cursor that a caller
  sends back, so that it cannot reach another tenant's rows
- say which JSON changes are compatible, and why a strict client can still
  fail on an added field

<!-- tags: api, idempotency, postgresql, isolation, concurrency, rfc-9457, pagination, api-design, security -->

## Why this exists

A timeout answer can hide a committed insert, so a retried POST can store two
orders. The service in [chapter 20.01][ch2001] answers 503
when an insert times out, and that insert may still have committed. The same
happens to any client that sends `POST /orders`. The server inserts the order
and commits, and then the answer never arrives: a proxy gives up, the
connection resets, or the process dies after the commit. The client cannot
tell whether the write happened, so it asks again. Without a key, the second
POST writes a second order.

Retrying is the caller's choice, and [Part 02 ch.08][ch0208] covers why callers
retry. This chapter takes the retry as given. The service must make it
harmless, with a key, a stored answer to replay, and a stock count that stays
right under concurrency.

Stock is the second half. Two buyers read one copy on the shelf, each
subtracts one, and each writes. Both succeed, and the store has sold a copy it
does not have. That is a lost update. No request fails and no error is logged.

Writes are also where tenancy is enforced. A list query without its tenant
filter shows one tenant's orders to another, and an error that prints SQL
tells an attacker the schema. [Part 18 ch.07][ch1807] covers API attacks in
general. This chapter covers the controls on the write and read path of one
service.

This chapter owns the server side of a write: what the API promises, what the
database allows, and how to prove that a count is exact. The service is a
small Go program over PostgreSQL 16. Each claim is shown in captured output or
cited to a named source.

## Mental model

Four ideas carry the chapter.

**An unknown outcome is a state.** A timeout, or a 5xx with no reliable body,
does not say the write failed. The caller retries with the same key. The
contract below says which codes mean this.

**A key names one logical request.** The service stores the key with a
fingerprint of the request and the answer to the first committed success. The
same key with the same request gets that answer back. The same key with
different content gets a 422. Keys are scoped to a tenant. The caller's side
is in [Part 11 ch.17][ch1117].

**The key and the order commit together.** One transaction inserts both. A
crash before the commit leaves neither. A crash after the commit leaves both,
and the retry gets the replay.

**Correctness under concurrency is the database's job.** A check in
application code followed by a write is a race. Under Read Committed, one
`UPDATE` whose `WHERE` clause holds the check is safe, because PostgreSQL
re-evaluates the `WHERE` on the row after a concurrent writer commits. Other
shapes need a row lock taken in a fixed order, a version column the write must
match, or SERIALIZABLE with a retry on 40001. Write skew, where two
transactions each read a rule over rows the other changes, is allowed by
Repeatable Read and refused only by SERIALIZABLE ([PostgreSQL transaction
isolation][iso]). [Part 15 ch.07][ch1507] covers locks and schema change in
production, and [Part 20 ch.03][ch2003] covers the plans and indexes that keep
these checks cheap.

**The contract is part of the security surface.** Status codes, error bodies,
cursors and field names are promises. [AIP-180](https://google.aip.dev/180)
sets out which changes break them, and a table in the lab applies it.

## Threats and controls

Each row is a way a write or a read in this service stops being correct, and
the control that the lab shows against it.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A retried POST stores two orders | An `Idempotency-Key` per request, stored with a fingerprint and committed with the order | [Part 02 ch.08][ch0208], [Part 11 ch.17][ch1117], [Part 13 ch.06][ch1306] |
| Oversell from a lost update | One `UPDATE` whose `WHERE` checks the stock, or a row lock taken before the read | [Part 15 ch.07][ch1507] |
| Write skew | SERIALIZABLE, with a retry of the whole transaction on 40001 | [Part 11 ch.16][ch1116] |
| Cross-tenant read | A tenant set with `set_config` for one transaction, a row policy, and an application role that is neither superuser nor `BYPASSRLS` | [Part 18 ch.07][ch1807] |
| Forged or wrong-audience token | The signature checked against a fixed algorithm, with issuer, audience and expiry all required | [Part 18 ch.07][ch1807] |
| Internal text in errors | RFC 9457 problem bodies with fixed titles and details, and no SQL or stack text | [Part 18 ch.07][ch1807] |
| Malformed or forged cursor | A cursor checked for length, strict encoding, range and canonical form, fuzzed, and never carrying the tenant | [Part 20 ch.03][ch2003] |
| Stale cache | A version check on store, so a reader that loaded earlier cannot store an old value | [Part 11 ch.16][ch1116] |

Row level security has a known gap. Unique and foreign-key checks run without
the policy, so a caller who can trigger a constraint violation may learn that
a value exists in another tenant's rows ([PostgreSQL row security][rls]). The
lab does not run that case.

## Diagrams

A lost answer, and the retry that gets the replay:

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Service
    participant P as PostgreSQL
    C->>S: POST /orders, key k1
    S->>P: BEGIN, claim k1, insert order, take stock
    S->>P: store the response with k1, COMMIT
    S--xC: 201 is lost on the way
    C->>S: POST /orders, key k1 again
    S->>P: claim k1: the row exists
    P-->>S: body hash and stored response
    S-->>C: 201, Idempotent-Replayed: true
    %% icon: S box
```

## Hands-on: a service that must count right

**Run it with its script.** The blocks below show what
[labs/20-02.sh](../examples/security-lab/labs/20-02.sh) runs, so do not paste
them as they stand.

The lab is a small Go service over PostgreSQL 16. It takes orders from
tenants, subtracts stock, and stores one key per committed order. Its tests
run under the race detector. The lab also lets you break one repair on purpose
and watch the proof fail.

### Lab header

- **Tier.** A. No Kubernetes cluster is used. The
  [transcript][transcript]'s header mentions a kind cluster of 0 nodes, and
  none was used for these steps.
- **Database.** PostgreSQL 16.16, from `postgres:16.16-alpine`, pinned by
  digest
  `sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93`.
  16.16 is the current 16 minor, and 16 is supported until 2028-11-09
  ([PostgreSQL versioning
  policy][ver]).
- **Service.** Go 1.27.5, pgx 5.13.0, golang-jwt 5.4.0 and staticcheck 0.8.2.
  The runtime image is distroless cc, pinned by digest. The recording used
  `gcr.io/distroless/cc-debian12:nonroot`, the Dockerfile now uses
  `cc-debian13:nonroot`, and the lab was [run again on it][rerun].
- **Host.** A GitHub-hosted runner with 4 vCPU, about 16 GiB of memory and
  Docker 29.4.2. The run took 356 s: [run
  51443492910][run].
- **Needs.** docker, curl, and openssl with Ed25519 support, and about 4 GB of
  disk. The lab uses ports 18080 and 18081, on localhost only.
- **Containers.** The database, service, proxy, test, load and demo
  containers drop all capabilities (`--cap-drop ALL`), cannot gain privileges
  (`no-new-privileges`) and have a read-only root (`--read-only`). These are
  the flags for the fields that [Part 05
  ch.02](../05-security/02-pod-security.md) explains. The database runs as UID
  70 and the service as UID 65532. The short build-image commands set less.
- **Not safe for data.** The server runs with `synchronous_commit=off` because
  the lab throws the data away.
- **Cost.** None on a cloud. Footprint figures are below.

Run [the script][script] from the repository root:

```bash
LAB_KEEP=1 bash full-guide/examples/security-lab/labs/20-02.sh
```

`LAB_KEEP=1` keeps the database and the images for the exercise at the end.
The commands in the steps (`sql`, `post`, `c`, `counts`, `service`, `tests`,
`load`, `demo`) are shell functions that the script defines. Read the steps
beside the script, which prints each command and then its output.

**What did not work the first time.** An earlier run was cancelled, so its
log is not in the committed transcript. The rebuild check hung on repeated
deadlock detections, each after the default `deadlock_timeout` of 1 s. The
deadlock demo assumed which transaction PostgreSQL would end, and PostgreSQL
ended the other one. Under SERIALIZABLE, the load client stopped after ten
tries and left a stored order that it never heard of: that run counted 222 5xx
answers and `violations=2`. The client now tries 30 times. A client that gives
up on an unknown outcome does not know whether it has an order.

The footprint, from the last step of the run:

```bash
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' p20-02-db p20-02-stock p20-02-proxy
docker exec p20-02-db sh -c 'echo "peak of the database container, page cache included: $(($(cat /sys/fs/cgroup/memory.peak)/1048576)) MiB"'
docker image ls --format '{{.Repository}} {{.Size}}' | grep -E '^(postgres|p20-02)'
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
p20-02-db memory 102.6MiB / 1GiB
p20-02-stock memory 1.91MiB / 512MiB
p20-02-proxy memory 1.426MiB / 256MiB
peak of the database container, page cache included: 379 MiB
p20-02-stock 168MB
p20-02-build 2.27GB
postgres 435MB
some avg10=0.00 avg60=0.00 avg300=0.00 total=282
full avg10=0.00 avg60=0.00 avg300=0.00 total=9
```

The service and proxy had just restarted and the database was idle, so the first
three lines are not a load measure. The database's peak covers the whole run.

### The program

The module is [`examples/services/stock`][stock]. It has 1,073 lines of
service code, 547 lines of tools under `cmd/` and 565 lines of tests.

| File | The one idea in it |
|---|---|
| `idempotency.go` | a key stored in the same transaction as the order |
| `stock.go` | four ways to take stock, one wrong one, and the lock order |
| `retry.go` | running a whole transaction again, with a limit and jitter |
| `store.go` | one transaction for one tenant |
| `orders.go` | the write and the list, in the order the steps must happen |
| `cursor.go` | an opaque page position, checked on the way in |
| `problem.go`, `server.go` | what each status tells a caller |
| `auth.go` | the tenant comes from a verified token |
| `cache.go` | the stale value a slow reader would store |
| `schema.sql`, `rls.sql`, `roles.sql` | constraints, row policies, two roles |
| `cmd/` | a proxy that loses answers, a load client with an audit, demos |
| `rebuild/` | the exercise at the end of the chapter |

Three ideas come from [chapter 20.01][ch2001] in short form,
and that chapter gives the reasons: a deadline for each request (5 s) and each
statement (3 s), a pool of at most 16 connections, and error text that does
not leak.

`BREAK=name` removes one repair from the service, and `CRASH=point` ends the
process at a chosen point. Both exist only for the lab, so that the same load
or test runs before and after. Each step that is broken on purpose says
**Deliberate**. Write down your prediction before each measured step.

The toolchain check comes first. The image reports the Go version it was built
with:

```bash
docker run --rm --network none p20-02-build go version
tests -- -test.count=1 -test.v | brief
```

<!-- gate: output -->
```
go version go1.27.5 linux/amd64
```

The build fails on gofmt, go vet or staticcheck findings, and the tests are
built with the race detector. The lab prints the tests in this shape. Lines
that the page leaves out are marked with `# ...`:

<!-- gate: output -->
```
--- PASS: TestOnlyAGoodTokenIsAccepted (0.01s)
    cache_test.go:51: wrong answers: 0 of 120, one read each second
--- PASS: TestSlowReaderDoesNotStoreAnOldValue (0.00s)
--- PASS: TestCursorRoundTripAndRefusals (0.00s)
--- PASS: TestRetryAfterALostAnswerStoresOneOrder (0.11s)
--- PASS: TestKeyReusedForAnotherRequestIsRefused (0.08s)
--- PASS: TestKeyReusedByAnotherCustomerIsRefused (0.09s)
# ...
--- PASS: TestTwoBuyersOneCopy (0.41s)
# ...
--- PASS: TestPolicyStopsAnUnfilteredQuery (0.08s)
# ...
PASS
```

**Predict first:** can the application's role skip a row policy? Step 1
checks the database itself: the version, the default isolation level,
and which roles can bypass row policies:

```bash
sql postgres "SHOW server_version" "SHOW default_transaction_isolation" "SELECT rolname, rolsuper, rolbypassrls FROM pg_roles WHERE rolname IN ('postgres','stock_owner','stock_app') ORDER BY 1"
```

<!-- gate: output -->
```
 server_version 
----------------
 16.16
(1 row)

 default_transaction_isolation 
-------------------------------
 read committed
(1 row)

   rolname   | rolsuper | rolbypassrls 
-------------+----------+--------------
 postgres    | t        | t
 stock_app   | f        | f
 stock_owner | f        | f
(3 rows)
```

The default is Read Committed, under which a read followed by a write can lose
an update. The `postgres` role is a superuser with `BYPASSRLS`,
so row policies do not apply to it. Neither application role has either
attribute.

Step 3 fuzzes the cursor decoder for twenty seconds. The last four lines of
that run:

```bash
docker run --rm --network none --cap-drop ALL --security-opt no-new-privileges p20-02-build go test -run '^$' -fuzz FuzzDecodeCursor -fuzztime 20s . 2>&1 | tail -4
```

<!-- gate: output -->
```
fuzz: elapsed: 18s, execs: 414993 (22731/sec), new interesting: 38 (total: 41)
fuzz: elapsed: 20s, execs: 461653 (22189/sec), new interesting: 38 (total: 41)
PASS
ok      github.com/bookstore-platform/stock 20.125s
```

### The contract: what each status tells a caller

The API under test is `POST /orders`, which needs an `Idempotency-Key`, and
`GET /orders`, which pages with a cursor. The key's value is 1 to 128 visible
characters, bare or quoted. `POST /orders` answers in this way:

| Status | When | What the caller does |
|---|---|---|
| 201 | The first committed success, or a replay of it | Keep `order_id`. A replay carries `Idempotent-Replayed: true`. |
| 400 | The key is missing, or the body is not the documented shape | Retryable is false. Fix the request. |
| 401 | No valid token | Retryable is false. Get a valid token. |
| 409 | Not enough copies | Do not resend at once. Nothing was stored, so the key is still free. |
| 422 | The key was used for a different request | Retryable is false. Use a new key for a new request. |
| 500, 503 | The outcome is unknown | Retry with the same key. |

**Predict first:** which of the seven requests below store an order? Step 4
sends them in this order. The helper `post` takes a URL, a key
and a body. `c` is curl that prints the status, the headers and the body. The
commands use `$S` for the service URL and `$NORTH` for a token of tenant
north and `$OLD` for an expired one. The fourth request has no key, the sixth
carries the expired token, and the last puts a `tenant` field in the body:

```bash
ONE='{"lines":[{"book_id":1,"qty":1}]}' TWO='{"lines":[{"book_id":2,"qty":1}]}' MANY='{"lines":[{"book_id":1,"qty":100}]}'
post $S order-1 "$ONE"
post $S order-1 "$ONE"
post $S order-1 "$TWO"
c -X POST $S/orders -H "Authorization: Bearer $NORTH" -d "$ONE"
post $S order-2 "$MANY"
post $S order-3 "$ONE" "$OLD"
c -X POST $S/orders -H "Authorization: Bearer $NORTH" -H "Idempotency-Key: order-4" -d '{"lines":[{"book_id":1,"qty":1}],"tenant":"south"}'
```

The seven answers, in the same order:

<!-- gate: output -->
```
HTTP/1.1 201 Created
Content-Type: application/json
{"order_id":1}
HTTP/1.1 201 Created
Content-Type: application/json
Idempotent-Replayed: true
{"order_id":1}
HTTP/1.1 422 Unprocessable Entity
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/key-reused","title":"The key was used for a different request","status":422,"detail":"Use a new key for a new request.","retryable":false}
HTTP/1.1 400 Bad Request
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/key-required","title":"Idempotency-Key is required","status":400,"detail":"Send 1 to 128 visible characters, new for each new order.","retryable":false}
HTTP/1.1 409 Conflict
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/out-of-stock","title":"Not enough copies","status":409,"detail":"Nothing was ordered.","retryable":false}
HTTP/1.1 401 Unauthorized
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/unauthorized","title":"A valid token is required","status":401,"retryable":false}
HTTP/1.1 400 Bad Request
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/bad-request","title":"The request is not valid","status":400,"detail":"Send one JSON object with the documented fields.","retryable":false}
```

The first two answers show the replay: the same key and the same body return
`order_id` 1 again, and the second send stores nothing new. The third answer
is the same key with a different body, which is the 422. The 409 stores no
key, because only committed successes are stored. The fourth, sixth and
seventh are refused before any write.

Errors use `application/problem+json` as RFC 9457 defines it
([RFC 9457][rfc9457]). The members are `type`, `title`, `status` and `detail`.
The service adds one extension, `retryable`. RFC 9457 says that clients must
ignore unknown extensions, and it warns against exposing implementation
details such as a stack dump. None of the bodies above carries SQL, a stack or
a path. A 500 or 503 carries `retryable: true` and says that the outcome is,
or may be, unknown.

The IETF draft [draft-ietf-httpapi-idempotency-key-header-09][draft], dated
2026-11-21, is an active Internet-Draft. It is **not an RFC**, and it may
change. Its [-09 text][draft09] says that the value is a structured-field
String, and that a server SHOULD answer 400 for a missing key, 422 for a key
reused with another payload, and 409 for a request that arrives while the
first is still processing. This service follows the first two statuses. It
differs on the third: the second request waits and then gets the stored
answer. It also accepts a bare key, which a structured-field String is not.

Stripe's v1 API keeps a different record. It stores the status and body of the
first request, 500 errors included, compares the parameters, and may remove a
key once it is 24 hours old, after which a reused key counts as new ([Stripe
idempotent requests][stripe]). This service stores only committed successes. A
400 or a 409 stores nothing, and a 500 is retried with the same key: if the
order had committed, the retry gets the replay.

### A cursor, and a change that breaks a strict client

A list returns a page and a `next_cursor`. The cursor is base64url of
`microseconds.id`, taken over the pair `(created_at, id)`. The decoder checks
the length, the encoding, the range and the canonical form. The cursor carries
no tenant, because the tenant comes from the token on every request, and the
list query filters by it. The two values are parsed to integers and passed as
query parameters, so SQL in a cursor cannot run. The check is there so that a
malformed or out-of-range position gets a 400, and not a database error or a
page from the wrong place. The decoder accepts only what `encode` would have
produced. The cursor is not signed, so a caller can build a valid one,
and it only moves them within their own rows.

**Predict first:** what does the service do with a cursor that has SQL on the
end? Step 5 requests two pages, decodes the cursor for display, and sends a
forged cursor. The forged one is a valid prefix with SQL appended, and the
service refuses it with a 400:

```bash
c "$S/orders?limit=2" -H "Authorization: Bearer $NORTH"
NEXT=$(curl -s "$S/orders?limit=2" -H "Authorization: Bearer $NORTH" | sed -n 's/.*"next_cursor":"\([^"]*\)".*/\1/p'); echo "$NEXT" | base64 -d 2>/dev/null; echo
c "$S/orders?limit=2&cursor=$NEXT" -H "Authorization: Bearer $NORTH"
c "$S/orders?cursor=MS4x%27%20OR%201=1" -H "Authorization: Bearer $NORTH"
curl -s "$S/orders?limit=1" -H "Authorization: Bearer $NORTH" | demo strict
```

<!-- gate: output -->
```
HTTP/1.1 200 OK
Content-Type: application/json
{"orders":[{"id":5,"customer":"ana","created_at":"2026-12-23T21:37:50.793707Z"},{"id":4,"customer":"ana","created_at":"2026-12-23T21:37:50.782466Z"}],"next_cursor":"MTc5ODA2MTg3MDc4MjQ2Ni40"}
1798061870782466.4
HTTP/1.1 200 OK
Content-Type: application/json
{"orders":[{"id":3,"customer":"ana","created_at":"2026-12-23T21:37:50.7717Z"},{"id":1,"customer":"ana","created_at":"2026-12-23T21:37:50.695532Z"}]}
HTTP/1.1 400 Bad Request
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/bad-cursor","title":"The cursor is not valid","status":400,"detail":"Send next_cursor exactly as it was received.","retryable":false}
strict client: ok, orders: 1
```

The decoded line `1798061870782466.4` is the microseconds and the id that the
cursor holds. The second page starts after it. `demo strict` is the lab's
strict client, and it accepts today's response.

**Deliberate change** (`BREAK=extra-field`). The server adds a `currency`
field to each order. Before you run the next command, predict what the strict
client does with the new field:

```bash
curl -s "$S/orders?limit=1" -H "Authorization: Bearer $NORTH" | tee /dev/stderr | demo strict
```

<!-- gate: output -->
```
{"orders":[{"id":5,"customer":"ana","created_at":"2026-12-23T21:37:50.793707Z","currency":"EUR"}],"next_cursor":"MTc5ODA2MTg3MDc5MzcwNy41"}
strict client: json: unknown field "currency"
```

The client fails on a field that the change added. Adding a field is generally
compatible, and it breaks a client that refuses fields it does not know. The
rules below come from [AIP-180](https://google.aip.dev/180), which Google
publishes for its APIs:

| Change to a JSON API | Compatible? | Note |
|---|---|---|
| Add a field to a response | Generally | A lenient client ignores it. A strict client refuses it, as shown above. |
| Remove or rename a field | No | Breaking under AIP-180. |
| Change a field's type | No | Breaking under AIP-180. |
| Change a field's default | No | Breaking under AIP-180. |
| Add pagination to a list that returned everything | No | An old client takes the first page for the whole list. |

Check a change that looks compatible against the clients that call the API
today, because a strict client may be one of them. Publish the rule that
clients must ignore unknown fields, and do not assume that every client
follows it.

One caveat about the cursor. PostgreSQL's `now()` returns the start time of
the current transaction ([PostgreSQL date and time
functions][datetime]). A
transaction that starts first and commits late stamps its rows with the
earlier time. A reader that has already passed that time on the list may never
see the row, because the row lands behind a page the client has read. The
cursor checks do not cover this race, and this chapter does not fix it. A
reader that cannot miss late rows needs a different design.

### Sent twice

A client that gets no answer to a POST cannot tell whether the server took the
order. The safe move is to send it again. Without anything on the server side,
the second send is a second order, and a second copy leaves the shelf. An
idempotency key is the client's way of saying "this is the same purchase", so
the server can answer the second send with the first answer.

**Predict first.** A proxy in front of the service drops the first answer. The
client sees an empty reply and sends again. Predict two counts for a book with
10 copies. With the key ignored, how many orders exist after the two sends and
how many copies are left? With the key honoured, what does the second send
get?

**Deliberate** (`BREAK=no-key`): the service ignores the key. The helper sends
the same order twice through the proxy, `$P`:

```bash
post $P order-1 "$ONE"
post $P order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
curl: (52) Empty reply from server
(curl exit 52)
HTTP/1.1 201 Created
Content-Type: application/json
{"order_id":2}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      2 |    0 |               8
(1 row)
```

The first answer never arrives, so curl exits with status 52. The second send
creates order 2. The table shows two orders, no keys and 8 copies left: the
double sale the key is meant to prevent.

With the key honoured, the same two sends:

```bash
post $P order-1 "$ONE"
post $P order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
curl: (52) Empty reply from server
(curl exit 52)
HTTP/1.1 201 Created
Content-Type: application/json
Idempotent-Replayed: true
{"order_id":1}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      1 |    1 |               9
(1 row)
```

The second send gets the stored answer back. The response carries
`Idempotent-Replayed: true`, and its order_id is 1, the order the first send
created. The table shows one order, one key and 9 copies left.

**Where the key comes from.** The client picks it, one for each purchase, and
reuses it on every retry of that purchase. The caller's side is in [Part 11
ch.17][ch1117].

**What the server does with the key.** The key is claimed inside the order's
own transaction, and that placement is the whole design. `claim()` in
`idempotency.go` makes the claim, and `place()` places the order. In order:

- Begin one transaction for the whole request.
- The first write is the key claim, an `INSERT ... ON CONFLICT DO NOTHING`
  into the key table. The row holds the tenant, the key, a SHA-256 of the
  customer and the decoded request and, once the order is placed, the stored
  response. `ON CONFLICT DO NOTHING` skips the row when the key already
  exists, as the [INSERT reference][insert] describes.
- Place the order and take the stock, in the same transaction.
- Write the response into the key row.
- Commit. The key and the order commit together, or neither does.

**A duplicate in flight.** A second request with the same key runs its own
INSERT. If the first request has not committed yet, the INSERT waits inside
the database until the first transaction ends, as the [unique index
checks][uniq] page describes. Then one of two things happens:

- The first request commits. The INSERT skips the row, the duplicate reads the
  stored response and replays it.
- The first request rolls back. The row never existed, the duplicate's INSERT
  succeeds, and the duplicate becomes the first request. It gets the key and
  does the work itself.

This is the READ COMMITTED case. Under SERIALIZABLE the waiting INSERT gets a
40001 instead, because the row is newer than its snapshot. The retry of the
whole transaction then finds the key and replays.

Commit means replay. Rollback means the key is free. A duplicate whose SHA-256
differs from the stored one is not replayed. It gets 422.

**The cases.**

**Replay.** Same key, same body: the stored response comes back
with `Idempotent-Replayed: true`. This is the case shown above.

**Other body.** Same key, different body: 422. The draft says a server SHOULD
answer that way for a reused key with another payload.

**Same moment.** Two requests with one key arrive together. The draft suggests
409 while the first request is still processing. This service waits inside the
INSERT and replays instead, so the client gets one order and one answer. The
test for this case passes under both the atomic and the serializable repair:

<!-- gate: output -->
```text
--- PASS: TestSameKeyAtTheSameMomentStoresOneOrder (0.21s)
    --- PASS: TestSameKeyAtTheSameMomentStoresOneOrder/atomic (0.10s)
    --- PASS: TestSameKeyAtTheSameMomentStoresOneOrder/serializable (0.10s)
```

**Crashes.** The lab kills the service at two points. Predict each count
before you read it.

**Deliberate** (`CRASH=before-commit`): the process dies with the order and
the key written inside the open transaction. `service` with no argument then
starts a healthy one.

```bash
post $S order-1 "$ONE"
docker inspect -f 'service exit code {{.State.ExitCode}}' p20-02-stock
counts
service
post $S order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
curl: (52) Empty reply from server
(curl exit 52)
service exit code 3
 orders | keys | stock_of_book_1 
--------+------+-----------------
      0 |    0 |              10
(1 row)
```

The crash rolled back the whole transaction: no order, no key, 10 copies. The
retry is an ordinary new request:

<!-- gate: output -->
```text
HTTP/1.1 201 Created
Content-Type: application/json
{"order_id":2}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      1 |    1 |               9
(1 row)
```

The second crash is the case that matters. **Deliberate**
(`BREAK=key-outside-tx CRASH=after-commit`): the key is written in its own
transaction after the order, and the process dies between the two commits. The
order is durable, the key is not, and the answer never leaves the server.

```bash
post $S order-1 "$ONE"
counts
service BREAK=key-outside-tx
post $S order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
curl: (52) Empty reply from server
(curl exit 52)
 orders | keys | stock_of_book_1 
--------+------+-----------------
      1 |    0 |               9
(1 row)
```

<!-- gate: output -->
```text
HTTP/1.1 201 Created
Content-Type: application/json
{"order_id":2}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      2 |    1 |               8
(1 row)
```

The order exists, the key does not, and stock is 9. The client retries with
the same key, finds no key, and places a second order. Two orders and two
copies gone for one purchase. This is the failing case. Two separate commits
cannot make the order and the key one unit of work.

Keeping the key with the order closes the gap. The commit makes both durable
together.

**Deliberate** (`CRASH=after-commit` alone): the same crash point, with the
key inside the order's transaction.

```bash
post $S order-1 "$ONE"
counts
service
post $S order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
curl: (52) Empty reply from server
(curl exit 52)
 orders | keys | stock_of_book_1 
--------+------+-----------------
      1 |    1 |               9
(1 row)
```

<!-- gate: output -->
```text
HTTP/1.1 201 Created
Content-Type: application/json
Idempotent-Replayed: true
{"order_id":1}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      1 |    1 |               9
(1 row)
```

The order and the key exist after the crash, and the retry gets the replay.

**Retention.** Keys cannot be kept forever. The service has no cleanup job.
**Predict first:** what does a retry get after its key is deleted?
**Deliberate:** to stand in for a day passing, the lab makes the key 25 hours
old and runs the `DELETE` that a cleanup job would run:

```bash
sql postgres "UPDATE idempotency_keys SET created_at = now() - interval '25 hours'" "DELETE FROM idempotency_keys WHERE created_at < now() - interval '24 hours'"
post $S order-1 "$ONE"
counts
```

<!-- gate: output -->
```text
HTTP/1.1 201 Created
Content-Type: application/json
{"order_id":2}
 orders | keys | stock_of_book_1 
--------+------+-----------------
      2 |    1 |               8
(1 row)
```

Once the key is gone, a late retry is a new request. It creates a second
order, and stock drops to 8. Choose a window longer than the longest retry
your clients make, and write that window into the API documentation, as the
draft says servers SHOULD do.

**A separate cache.** Some services keep answers in a cache beside the
database. The same two-write gap applies. If the order commits and the process
dies before the cache write, the retry finds no cached answer and places a
second order. This is argued from the order of the writes. It was not run in
the lab.

**Keys are per tenant.** The primary key of the key table is `(tenant, key)`.
The same string sent by two tenants is two requests, so one tenant's retry
never replays another's answer (`TestEachTenantHasItsOwnKeys`). Inside one
tenant, the fingerprint covers the customer, so a second customer who reuses a
key is refused with 422 and is never handed the first one's order
(`TestKeyReusedByAnotherCustomerIsRefused`).

**Retries from below your code.** A retry can also come from the client's
transport. Go's [`Transport`][gohttp] retries an idempotent request on a network
error, but only on a reused connection, and it counts a request with an
`Idempotency-Key` or `X-Idempotency-Key` header as idempotent. A dropped
reused connection can therefore send the order a second time without any retry
in your code. This is why the lab's proxy and load client turn keep-alive off.

### Two buyers, one copy

Two buyers each read that one copy is on the shelf. Each checks the number in
Go, decides yes, and writes the stock minus one. Both orders commit, and the
store has sold two copies of one book.

The fault needs the read-then-write form: a read whose value decides a write,
and a gap in which another transaction can change the row. A single statement
that checks and changes in one go has no such gap. This is the lab's:

```sql
UPDATE books SET stock = stock - $3, version = version + 1
 WHERE tenant = $1 AND id = $2 AND stock >= $3
RETURNING version;
```

Under READ COMMITTED, the default, a second `UPDATE` that waits on the row
checks its `WHERE` clause again on the row as the first transaction left it
([transaction isolation][iso]). If the first took the last copy, the second
matches no row, and the service answers out of stock. So the single
conditional `UPDATE` is safe, and the read-then-write version is not.

**Predict first.** Two buyers, one copy. The lab runs the two requests in a
fixed order: one transaction stops after its read, and the other runs. Predict
how many of the two get the book.

**Deliberate** (`BREAK=read-then-write`): the subtest reads the stock,
subtracts in Go and writes the result.

```bash
tests STOCK_BREAK=read-then-write -- -test.run 'TwoBuyers/atomic' -test.v | brief
```

<!-- gate: output -->
```text
    db_test.go:279: sold 2 copies of a book with 1 in stock; answers 201 and 201
--- FAIL: TestTwoBuyersOneCopy (0.12s)
    --- FAIL: TestTwoBuyersOneCopy/atomic (0.12s)
FAIL
```

Both get it. The answers are 201 and 201, and the test reports the broken
state in its own words: sold 2 copies of a book with 1 in stock.

The interleaving is driven by `beside()`. It holds the first request at a hook
right after its read, or after the single `UPDATE` in the `atomic` repair. It then runs the second request until that request
either finishes or `pg_stat_activity` shows it waiting on a lock. The test
polls the database's own state instead of guessing a delay, so a slow machine
does not change the order of the steps. Every interleaving in the tests is
forced this way or with channels.

With the four repairs in place, the same interleaving passes for each of them:

```bash
tests -- -test.run 'TwoBuyers' -test.v | brief
```

<!-- gate: output -->
```text
--- PASS: TestTwoBuyersOneCopy (0.46s)
    --- PASS: TestTwoBuyersOneCopy/atomic (0.11s)
    --- PASS: TestTwoBuyersOneCopy/forupdate (0.11s)
    --- PASS: TestTwoBuyersOneCopy/version (0.11s)
    --- PASS: TestTwoBuyersOneCopy/serializable (0.13s)
PASS
```

The four repairs are in `stock.go`, one subtest each.

- `atomic` is the single conditional UPDATE described above. The second buyer
  waits, re-checks the WHERE clause, and updates no rows.
- `forupdate` takes a row lock on the read with `SELECT ... FOR UPDATE`. The
  second buyer's read waits until the first transaction ends, and then it sees
  the stock at zero.
- `version` adds a version column. The write matches only the version the read
  saw, so the second buyer's write changes no row when the first buyer has
  already written. `retry` then reads again, and finds no copy left.
- `serializable` runs the transaction at the SERIALIZABLE level. The loser
  gets a 40001 serialization failure and must retry the whole transaction,
  including its read. The [serialization failure handling][retry] page covers
  that retry.

A `CHECK` constraint that keeps stock at or above zero is the last guard,
covered under constraints below.

### Two orders, two books: a deadlock

Two orders each touch two books. Buyer one takes the hardback and then the
paperback. Buyer two takes the paperback and then the hardback. Each holds one
lock and waits for the other.

**Predict first:** which of the two transactions fails, and with what code?
**Deliberate:** `demo deadlock` locks two rows of a demo table in opposite
order.

```bash
demo deadlock
```

<!-- gate: output -->
```text
T1 updates hardback: ok
T2 updates paperback: ok
T1 updates paperback: waiting for T2
T2 updates hardback: ok
T1 updates paperback: ERROR 40P01: deadlock detected
DETAIL: Process 328 waits for ShareLock on transaction 960; blocked by process 329.
Process 329 waits for ShareLock on transaction 959; blocked by process 328.
T1 rolled back; a caller runs it again from the start
T2 commit: ok
```

Each transaction waits on a lock the other holds, so there is a cycle.
PostgreSQL checks for a deadlock once a lock has waited for
`deadlock_timeout`, which defaults to 1s, and it aborts one of the two
transactions with error 40P01, `deadlock_detected`. The DETAIL lines name the
processes and the transactions each one waits for. The [explicit
locking][explicit] page describes the detection, and the [runtime locks
settings][locks] page lists `deadlock_timeout`.

Which transaction is aborted is not something to rely on. In the recorded run
it was T1. The [explicit locking][explicit] page says the choice is hard to
predict, so the fix belongs in the order of the locks. The aborted
transaction must still be run again from the start, and the [serialization
failure handling][retry] page advises that retry for 40P01 as well as 40001.

The fix is the order. `lockOrder()` puts the books in id order before it locks
them. Both buyers then take the lower id first, so one waits for the other,
and no cycle can form.

**Deliberate** (`BREAK=lock-order`): the service takes the books in the order
the caller listed them. The second command runs the same test with the repair.

```bash
tests STOCK_BREAK=lock-order -- -test.run OppositeOrders -test.v | brief
tests -- -test.run OppositeOrders -test.v | brief
```

<!-- gate: output -->
```text
    db_test.go:295: deadlocks 1, answers 201 and 201; want none, 201, 201
--- FAIL: TestOppositeOrdersDoNotDeadlock (1.12s)
FAIL
--- PASS: TestOppositeOrdersDoNotDeadlock (0.11s)
PASS
```

The run has one deadlock. Both orders still succeed, because the retry runs
the transaction again and the second attempt finishes. The answers are
correct, and the test still fails: `deadlocks 1, answers 201 and 201; want
none, 201, 201`. That is why the test counts the deadlocks and does not only
check the answers. Every deadlock is a rollback that something has to absorb,
and a count of zero is the property the lock order is there to keep.

### What each isolation level allows

The default isolation level in PostgreSQL is Read Committed. Each statement
in a transaction sees the rows committed before that statement started, so
two transactions can read different values of the same row, and two writes
that are each correct on their own can break a rule when they run together.
The [transaction isolation chapter][iso] of the PostgreSQL 16 manual defines
the three levels this section compares.

**Deliberate:** this section runs three small experiments that lose an update
and break a rule. Each one is a pair of concurrent
transactions, and each runs at three levels. That gives nine outcomes.
Predict all nine before you run the command.

```bash
demo isolation
```

<!-- gate: output -->
```
== 1. one transaction reads the same row twice
read committed   T1 reads 10, T2 commits 9, T1 reads 9
repeatable read  T1 reads 10, T2 commits 9, T1 reads 10
serializable     T1 reads 10, T2 commits 9, T1 reads 10
== 2. two transactions read 10, each takes one and writes the result
read committed   T1 ok; T2 ok; sales committed 2, stock is 9
repeatable read  T1 ok; T2 ERROR 40001: could not serialize access due to concurrent update; sales committed 1, stock is 9
serializable     T1 ok; T2 ERROR 40001: could not serialize access due to concurrent update; sales committed 1, stock is 9
== 3. rule: one edition stays on sale. Each sees two on sale and withdraws the other one's row
read committed   T1 saw 2, commit ok; T2 saw 2, commit ok; on sale now 0
repeatable read  T1 saw 2, commit ok; T2 saw 2, commit ok; on sale now 0
serializable     T1 saw 2, commit ok; T2 saw 2, commit ERROR 40001: could not serialize access due to read/write dependencies among transactions; on sale now 1
```

Read the first experiment. At Read Committed, T1 reads 10, T2 commits 9,
and T1 reads 9 again inside its own transaction. The value changed under
it. Repeatable Read and Serializable both keep the snapshot from T1's first
read, so T1 still sees 10.

The second experiment is a lost update. Two transactions each read a stock
of 10, each takes one copy, and each writes the result back. At Read
Committed both commit. Two sales are recorded and the stock is 9, so one
decrement is gone. At Repeatable Read and Serializable the second writer
gets `40001`, `could not serialize access due to concurrent update`, and
only one sale is committed. The stock is 9 in those runs too, and that is
correct, because the failed transaction did not decrement anything.

The third experiment is write skew. The rule is that one edition of a book
stays on sale. Each transaction reads two editions on sale, sees that the
rule still holds, and withdraws the other one's row. The two writes touch
different rows, so no row lock is contested and no value is lost. Read
Committed and Repeatable Read both commit, and the rule is broken: no
edition is on sale. Only Serializable stops it. The second commit fails
with `40001`, and the message names the cause, read/write dependencies. One
edition stays on sale.

So the answer depends on the shape of the race. A lost update is stopped by
Repeatable Read as well as by Serializable. Write skew is stopped only by
Serializable. Read Committed stops neither. If your rule spans rows that
two transactions read and then write separately, the default is not enough,
and a higher level or a lock is the fix. Check which level your connection
pool sets before you assume one.

### Retrying the whole transaction

At Serializable, and in some cases at Repeatable Read, PostgreSQL can end a
transaction with `40001` at any statement, including the commit. The
[manual on serialization failure handling][retry] says the application must
retry the complete transaction, including the logic that decided what to
write. PostgreSQL does not retry for you. It advises retrying `40P01`
(deadlock detected) and says `23505` (unique violation) is only sometimes
worth retrying.

`retry.go` in the lab retries the whole transaction
when PostgreSQL returns `40001` or `40P01`, and also when the version check
finds that the row changed after it was read. It makes at most 8 attempts and
waits a random time between them, up to a bound that doubles from 2 ms to
100 ms:

```go
for i := 1; ; i++ {
    err := fn() // the whole transaction: begin, read, decide, write, commit
    if err == nil || !retryable(err) || i >= attempts {
        return err
    }
    onRetry(err)
    select {
    case <-ctx.Done():
        return ctx.Err()
    case <-time.After(rand.N(wait)): // jitter
    }
    wait = min(2*wait, 100*time.Millisecond)
}
```

That rule has a cost for anything the transaction does outside the
database. The function you retry runs again on every attempt, so a side
effect inside it runs again too. The next run makes that visible.

**Predict first:** how many confirmations go out for each committed order?
**Deliberate** (`BREAK=notify-in-tx`): the confirmation is sent from inside
the function that the retry loop runs. A counter stands in for the email.

```bash
load STRATEGY=serializable BREAK=notify-in-tx | tail -1
```

<!-- gate: output -->
```
{"committed":2268,"notified":9884,"retried_deadlock":0,"retried_serialization":5323,"retried_version":0}
```

The run committed 2268 orders and sent 9884 notifications. The 5323 retries
explain at most 5323 of the 7616 extra ones. At least 2293 went out for
attempts that were not run again, most of them orders then refused as out of
stock: the confirmation left before the stock was checked, and the rollback
could not unsend it. Send side effects after the commit, or write them to an
outbox row in the same transaction and send that row later, as [Part 13
ch.06][ch1306] does.

**Predict first:** which of the four repairs retries, and how often? The lab
sends 4000 orders, 32 at a time, through each one. The load drops every 7th
answer and sends every 10th request twice. `$s` is the repair's name. The
atomic run needed no retry:

```bash
load STRATEGY=$s
```

<!-- gate: output -->
```
sent 5133 requests for 4000 orders in 5 s; answers lost on the way: 733; 5xx answers: 0; orders never answered: 0
orders stored 2259, orders the clients hold 2259, refused as out of stock 1741
units: stock taken 3000, in order lines 3000, in answers held 3000
violations: sold beyond the stock 0, lines without stock taken 0, lines no client knows of 0, requests with two answers 0
AUDIT violations=0
{"committed":2259,"notified":2259,"retried_deadlock":0,"retried_serialization":0,"retried_version":0}
```

The serializable run is the one to compare. It is the same load with a
different repair:

```bash
load STRATEGY=$s
```

<!-- gate: output -->
```
sent 5396 requests for 4000 orders in 9 s; answers lost on the way: 770; 5xx answers: 226; orders never answered: 0
orders stored 2266, orders the clients hold 2266, refused as out of stock 1734
units: stock taken 3000, in order lines 3000, in answers held 3000
violations: sold beyond the stock 0, lines without stock taken 0, lines no client knows of 0, requests with two answers 0
AUDIT violations=0
{"committed":2266,"notified":2266,"retried_deadlock":0,"retried_serialization":5383,"retried_version":0}
```

The four runs, from the same script:

| Repair | Time (one run) | Retries | 5xx answers | Audit |
|---|---|---|---|---|
| atomic | about 5 s | 0 | 0 | 0 |
| forupdate | about 5 s | 0 | 0 | 0 |
| version | about 7 s | 2977 | 50 | 0 |
| serializable | about 9 s | 5383 | 226 | 0 |

Every repair kept the audit at zero. Every run sold exactly 3000 units and
never sold beyond the stock. So the difference is cost and visibility, not
correctness. The atomic and forupdate repairs needed no retries at all. The
version repair retried 2977 times to commit 2260 orders, and it returned 50
server errors to clients. The serializable repair retried 5383 times to
commit 2266 orders, and it returned 226 server errors. A client that sees
a 5xx must be able to retry the request safely, which needs an idempotency
key, or the retry can create a second order.

These times come from one run on one machine. Treat them as the shape of the
cost, not as a benchmark.

### Constraints as the last guard

A retry loop handles the conflicts you expected. A constraint runs in the
database for every write, whatever the application code does. The lab shows
two. **Predict first:** what does a second open cart get back?

The first is a partial unique index. A customer may have one open cart per
tenant. The index covers only the rows with `status = 'open'`, so closed
carts do not count. The [partial index section][partial] of the manual
explains that a partial unique index enforces uniqueness only among the rows
that match its predicate.

```bash
c -X POST $S/carts -H "Authorization: Bearer $NORTH"
c -X POST $S/carts -H "Authorization: Bearer $NORTH"
sql postgres "SELECT indexdef FROM pg_indexes WHERE indexname = 'one_open_cart'"
```

<!-- gate: output -->
```
HTTP/1.1 201 Created
Content-Type: application/json
{"cart_id":1}
HTTP/1.1 409 Conflict
Content-Type: application/problem+json
{"type":"https://bookstore.example/problems/already-exists","title":"It already exists","status":409,"retryable":false}
```

The first POST creates cart 1 and gets `201 Created`. The second gets
`409 Conflict`, with the problem document that the index caused. The `409`
body is `application/problem+json`, the type that RFC 9457 defines for error
responses. The lab's `retryable` member is `false`, so a client knows that
retrying the same request will not help.

The index definition, as PostgreSQL stores it:

<!-- gate: output -->
```
                                                    indexdef                                                    
----------------------------------------------------------------------------------------------------------------
 CREATE UNIQUE INDEX one_open_cart ON public.carts USING btree (tenant, customer) WHERE (status = 'open'::text)
(1 row)
```

The second constraint is a `CHECK` on stock. **Deliberate:** this statement,
run directly as the superuser with no service in the way, would take stock
below zero:

```bash
sql postgres "UPDATE books SET stock = stock - 11 WHERE tenant = 'north' AND id = 1"
```

<!-- gate: output -->
```
ERROR:  23514: new row for relation "books" violates check constraint "stock_not_negative"
DETAIL:  Failing row contains (north, 1, book 1, -1, 0).
SCHEMA NAME:  public
TABLE NAME:  books
CONSTRAINT NAME:  stock_not_negative
LOCATION:  ExecConstraints, execMain.c:2125
```

The database refuses the row with SQLSTATE `23514`, `check_violation`. The
message names the constraint, `stock_not_negative`, and the failing row. The
Go code does not have to remember the rule. `toProblem` in `server.go` maps
`23505` to the 409 "already exists" and `23514` to the 409 "not enough
copies", since stock is the only check a request can trip. The [error codes
appendix][codes] lists the codes.

A `CHECK` on stock is not a lost-update guard. It refuses a value below zero,
and it does nothing about two transactions that each read 10 and each write 9.
The broken read-then-write code only writes after it saw enough stock, so its
result is never negative and the `CHECK` stays quiet. In the proof below, that
build sells thousands of units beyond the stock with the `CHECK` in place.

Public code shows both tools. In the ForgePoint repository, the prompt store
[computes `MAX+1` and inserts in one transaction][store-go], and turns `23505`
into a write conflict. The store does not retry. The
[service above it does][service-go], with a limit of [5 attempts][limit]. Its
registry allows one production version of a model through a [partial unique
index][migration].

### Tenants in the data layer

The tenant filter belongs in the query. Every `SELECT` that reads tenant
data names its tenant in the `WHERE` clause, and a reviewer can read that
without running anything. The row policy is a second layer behind it. This
section shows what the second layer does when the first one is missing.

The policy is in `rls.sql`, applied to each of the five tables:

```sql
ALTER TABLE orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE orders FORCE ROW LEVEL SECURITY;
CREATE POLICY by_tenant ON orders
    USING (tenant = current_setting('app.tenant', true))
    WITH CHECK (tenant = current_setting('app.tenant', true));
```

**Predict first:** with the filter and the policy both missing, what does north
see? **Deliberate** (`BREAK=no-tenant-filter`, and the script disables the
policy on `orders`): the request carries the `north` token.

```bash
c "$S/orders" -H "Authorization: Bearer $NORTH"
```

<!-- gate: output -->
```
HTTP/1.1 200 OK
Content-Type: application/json
{"orders":[{"id":2,"customer":"bea","created_at":"2026-12-23T21:38:49.854461Z"},{"id":1,"customer":"ana","created_at":"2026-12-23T21:38:49.836748Z"}]}
```

The response contains order 2, placed by bea, as well as order 1, placed by
ana. Order 2 is not one this tenant should see. Now the lab turns the policy
on and sends the same query without a filter:

```bash
sql stock_owner "ALTER TABLE orders ENABLE ROW LEVEL SECURITY"
c "$S/orders" -H "Authorization: Bearer $NORTH"
```

<!-- gate: output -->
```
HTTP/1.1 200 OK
Content-Type: application/json
{"orders":[{"id":1,"customer":"ana","created_at":"2026-12-23T21:38:49.836748Z"}]}
```

Only order 1 comes back. The policy filters the rows, and the query did not
change. The policy compares each row's tenant with the `app.tenant` setting.
`inTx` in `store.go` opens each transaction and sets the tenant with
`set_config`. The third argument decides
how long the setting lasts. The
[`set_config` entry in the admin functions][funcs] of the manual gives the
rule: a value with `is_local` true lasts for the current transaction.

**Predict first:** which of the two "next request" counts is 0? One `psql`
session stands in for one pooled connection. The first command sets
`app.tenant` with `SET`, a session setting. The second uses `set_config` with
`true`, inside a transaction:

```bash
sql stock_app "SELECT count(*) AS no_tenant_set FROM orders" "SET app.tenant = 'north'" "SELECT count(*) AS first_request_north FROM orders" "SELECT count(*) AS next_request_set_nothing FROM orders"
sql stock_app "BEGIN" "SELECT set_config('app.tenant', 'north', true)" "SELECT count(*) AS first_request_north FROM orders" "COMMIT" "SELECT count(*) AS next_request_set_nothing FROM orders"
```

<!-- gate: output -->
```text
 no_tenant_set 
---------------
             0
(1 row)

 first_request_north 
---------------------
                   1
(1 row)

 next_request_set_nothing 
--------------------------
                        1
(1 row)

 set_config 
------------
 north
(1 row)

 first_request_north 
---------------------
                   1
(1 row)

 next_request_set_nothing 
--------------------------
                        0
(1 row)
```

With no tenant set, the count is 0. After the `SET`, the first request sees
1 row, and the next request, which set nothing, still sees 1. The session
setting carried over to the next request. In the second run the `set_config`
call is local to the transaction, so after `COMMIT` the next request sees 0
rows.

That is the reason a pool needs the local form. A pool hands one connection
to many requests, so a session setting can carry one tenant's value into the
next tenant's request. A transaction-local setting cannot, and the helper
must set it inside every transaction it opens.

Owners and superusers are the other gap. **Predict first:** who sees rows when
no tenant is set? The next run toggles `FORCE`, counts as the table owner, and
then counts as the superuser:

```bash
sql stock_owner "ALTER TABLE orders NO FORCE ROW LEVEL SECURITY" "SELECT count(*) AS owner_without_force FROM orders" "ALTER TABLE orders FORCE ROW LEVEL SECURITY" "SELECT count(*) AS owner_with_force FROM orders"
sql postgres "SELECT count(*) AS superuser_with_force FROM orders"
```

<!-- gate: output -->
```text
 owner_without_force 
---------------------
                   2
(1 row)

 owner_with_force 
------------------
                0
(1 row)

 superuser_with_force 
----------------------
                    2
(1 row)
```

Without `FORCE`, the table owner sees 2 rows, so the policy does not apply
to the owner. With `FORCE`, the owner sees 0, because the policy applies to
it too and no tenant is set. The superuser sees 2 rows either way. The manual's
[row security section][rls] states the rules: superusers and roles with
`BYPASSRLS` always skip row security, and owners skip it unless the table
has `FORCE`.

So the application should connect as a role that is neither a superuser nor
has `BYPASSRLS`, and it should not be the owner unless the table uses `FORCE`.
Keep the `WHERE` clause anyway. The policy is defence in depth. The filter in
the query is what a reader checks, what a test asserts, and what keeps working
when someone turns the policy off for a migration.

The tenant itself must come from a verified token, and from nowhere else. A
header, a query string or a body field can all be set by the caller. The lab
generates an Ed25519 key when it starts, and `auth.go` builds its parser this
way:

```go
jwt.NewParser(
    jwt.WithValidMethods([]string{"EdDSA"}), // not the token's choice
    jwt.WithIssuer(issuer),
    jwt.WithAudience(audience),
    jwt.WithExpirationRequired(), // without it, no exp passes
)
```

[RFC 8725][rfc8725] says the verifier, not the token, decides which algorithms
it accepts, and [golang-jwt][jwt] needs the last option to refuse a token with
no `exp`. Step 4 showed an expired token getting 401.
`TestOnlyAGoodTokenIsAccepted` also refuses a wrong issuer, a wrong audience,
no expiry, no tenant, HS256 signed with the public key, and no signature. The
last two are refused even without `WithValidMethods`, because the key function
returns an Ed25519 key that those methods cannot use. No test here fails if
that line is removed. It stays as the explicit rule RFC 8725 asks for, so that
a later change to the key function cannot widen what is accepted. The
attacks these checks stop are in [chapter 18.07][ch1807].

### A stale value written back

The stock read keeps a book's count in a cache for 30 s. A reader loads the
count from the database and stores it in the cache. A writer commits an order
that takes the last copy, then deletes the cache entry. The race needs a slow
reader. It loads the count before the commit and stores it after the delete.
From then on the cache says a sold copy is still on the shelf, and it keeps
saying so until the entry expires.

Only `GET /books/{id}` reads this cache. Orders read the database, so a stale
entry cannot oversell, but it can tell a buyer that a sold copy is there.

No single request shows the bug. The reader gets an answer, the writer gets
an answer, and the database is right. Only the reads after the commit are
wrong. The lab forces the order with channels, so the test does not depend on
timing. A fake clock spaces 120 reads one second apart, and the reader is
paused between its load and its store while the writer commits and
invalidates.

**Predict first:** of 120 reads, one each second, how many are wrong?
**Deliberate** (`BREAK=stale-cache`): the version check is left out.

```bash
tests STOCK_BREAK=stale-cache -- -test.run SlowReader -test.v | brief
```

<!-- gate: output -->
```
    cache_test.go:51: wrong answers: 30 of 120, one read each second
    cache_test.go:53: the cache answered with a sold copy for 30 seconds after the commit
--- FAIL: TestSlowReaderDoesNotStoreAnOldValue (0.00s)
FAIL
```

With the version check in place, the same test reports:

<!-- gate: output -->
```
    cache_test.go:51: wrong answers: 0 of 120, one read each second
--- PASS: TestSlowReaderDoesNotStoreAnOldValue (0.00s)
PASS
```

The version check is the repair. The reader keeps the version it loaded, and
the cache skips the store when the writer has already committed a newer
version. A reader that is behind does not put its old value back.

The repair does not make the cache correct everywhere. Two gaps remain.

- **Other replicas.** Each process has its own cache. The invalidation reaches
  only the process that committed the order. Every other replica keeps its
  old entry until the 30 s TTL runs out.
- **The window between commit and invalidate.** Between the commit and the
  delete, a reader gets the old value from the cache while the database holds
  the new one. The window is short, but it is not zero.

The usual alternative is to delete after the commit and keep the TTL short.
That removes the version check, but it does not remove the race. A slow
reader that loaded before the commit can still store its value after the
delete. The stale value then lives for one TTL. The bound is a time, not
zero.

The lab's `orders.go` invalidates after the commit, not inside the
transaction. With a delete alone, if it ran first, a reader could load the old
row after the delete and store it before the commit lands. Nothing would
invalidate it again, and the old value would stay in the cache for the full
TTL.

### The proof

The proof is a load run. It sends 4000 orders, 32 at a time, to the stock
service. The load drops every 7th answer on the way back, and it sends every
10th request twice at once. A client that loses an answer retries, and a
client that sends twice gets two answers. Both happen on a real network with
retrying clients. The audit then compares three numbers for every book: the
stock taken, the sum of the order lines, and the answers the clients hold. In
a correct run all three are equal. The load starts with 10 books of 300 copies
each, 3,000 units.

**Predict first:** how many errors will the broken build report?
**Deliberate** (`BREAK=read-then-write,no-key`): the first build reads the
stock and then writes, and it ignores the `Idempotency-Key` header. The second
is the repaired one.

```bash
load BREAK=read-then-write,no-key
load
```

The broken build, run 1:

<!-- gate: output -->
```
sent 5133 requests for 4000 orders in 6 s; answers lost on the way: 733; 5xx answers: 0; orders never answered: 0
orders stored 4126, orders the clients hold 3544, refused as out of stock 780
units: stock taken 2837, in order lines 5407, in answers held 4639
violations: sold beyond the stock 2407, lines without stock taken 2570, lines no client knows of 768, requests with two answers 324
AUDIT violations=6069
{"committed":4126,"notified":4126,"retried_deadlock":0,"retried_serialization":0,"retried_version":0}
```

The repaired build, run 1:

<!-- gate: output -->
```
sent 5133 requests for 4000 orders in 5 s; answers lost on the way: 733; 5xx answers: 0; orders never answered: 0
orders stored 2259, orders the clients hold 2259, refused as out of stock 1741
units: stock taken 3000, in order lines 3000, in answers held 3000
violations: sold beyond the stock 0, lines without stock taken 0, lines no client knows of 0, requests with two answers 0
AUDIT violations=0
{"committed":2259,"notified":2259,"retried_deadlock":0,"retried_serialization":0,"retried_version":0}
```

The 5133 requests add up: 4000 orders, 400 sent twice, and 733 retries after
lost answers. Every order got an answer in both builds, and the broken build
sent no 5xx.

The three broken runs report an AUDIT count of 6069, 6061 and 5944. The three
repaired runs report 0, 0 and 0. Each AUDIT count is the sum of the four
violation kinds printed above it. In run 1 that is 2407 + 2570 + 768 + 324,
which is 6069. The exact broken figure moves between runs because the races
move. The stored order count went from 4126 to 4127 to 4095. The zero is the
only number that matters.

The four kinds mean this:

- **Sold beyond the stock.** Units in order lines above the 300 copies a book
  had.
- **Lines without stock taken.** The order lines and the stock table disagree.
- **Lines no client knows of.** The order lines and the answers the clients
  hold disagree, as when a retry without a key stores a second order.
- **Requests with two answers.** One purchase for which the client was told two
  different order ids.

The repaired build takes exactly 3000 units and fills exactly 3000 order
lines. It refuses the rest as out of stock, and every answer it sends matches
a stored order.

The broken build sent no 5xx, its counters show no retries, and each answer on
its own looked like a valid order. The `CHECK` could not fire, as explained
above. "No error was returned" proves nothing here. The violations appear only
when the database is compared with the answers the clients hold.

### Remove each repair once

**Predict first:** which test fails for each removed repair? Nine repairs have
a switch (`no-rls` exists only in the tests, and leaves out `rls.sql`).
**Deliberate:** remove one at a time, run
the tests three times, and count how often each test fails. The count is the
test's failure count over the three runs. The shell variable `f` takes each
value below in turn.

```bash
echo "without: $f"; tests STOCK_BREAK=$f -- -test.count=3 -test.v | grep -E '^--- FAIL' | sed 's/ (.*//' | sort | uniq -c
```

<!-- gate: output -->
```
without: no-key
      3 --- FAIL: TestKeyReusedByAnotherCustomerIsRefused
      3 --- FAIL: TestKeyReusedForAnotherRequestIsRefused
      3 --- FAIL: TestRetryAfterALostAnswerStoresOneOrder
      3 --- FAIL: TestSameKeyAtTheSameMomentStoresOneOrder
# ...
without: key-outside-tx
      3 --- FAIL: TestSameKeyAtTheSameMomentStoresOneOrder
# ...
without: read-then-write
      3 --- FAIL: TestTwoBuyersOneCopy
# ...
without: lock-order
      3 --- FAIL: TestOppositeOrdersDoNotDeadlock
# ...
without: notify-in-tx
      3 --- FAIL: TestSideEffectHappensOncePerOrder
# ...
without: no-tenant-filter
      3 --- FAIL: TestListQueryFiltersByTenant
# ...
without: session-tenant
      3 --- FAIL: TestTenantDoesNotOutliveTheTransaction
# ...
without: stale-cache
      3 --- FAIL: TestSlowReaderDoesNotStoreAnOldValue
# ...
without: no-rls
      3 --- FAIL: TestPolicyStopsAnUnfilteredQuery
```

Each of the nine values breaks a named test, and that test fails in all three
runs. With every repair in place, the suite passes:

```bash
tests -- -test.count=3 | tail -1
```

<!-- gate: output -->
```
PASS
```

The `extra-field` switch is not in the list: it adds a fault rather than
removing a repair, and step 5 showed it with the strict client. The `CHECK` and
the partial unique index have no switch.

## How it works under the hood

A second writer that touches a row the first has changed waits. In Read
Committed, the second `UPDATE` waits for the first transaction to commit or
roll back. If the first commits, the second applies its change to the new
version of the row and re-checks its `WHERE` clause against it. If the first
deleted the row, the second ignores it ([transaction isolation][iso]). An
`INSERT` that collides with an uncommitted row waits for that transaction to
end before it decides ([unique index checks][uniq]). `SELECT ... FOR UPDATE`
makes other writers wait the same way ([explicit locking][explicit]).

Snapshots differ by isolation level. In Read Committed, each statement sees
the database as of the instant that statement begins. A second statement in
the same transaction can see a different world. In Repeatable Read, the
snapshot is fixed at the start of the first statement that is not transaction
control, so every statement in the transaction sees the same rows
([transaction isolation][iso]).

Serializable adds tracking of what each transaction read. It takes predicate
locks that record those reads (`SIReadLock` in `pg_locks`), so that a later
write that would have changed them is noticed. These locks do not block anyone
and cannot cause a deadlock. When a pattern of reads and writes could not have
happened in any serial order, PostgreSQL aborts one transaction with `40001`
([transaction isolation][iso]). Deadlocks are a separate check: a lock that
has waited `deadlock_timeout` starts it ([lock settings][locks]).

## Production notes

- **Keep `synchronous_commit` on** for data that must survive a crash. With it
  off, a crash can lose commits that clients already saw succeed
  ([asynchronous commit][async]).
- **Publish the retention period** for keys, and make it longer than the
  longest retry your clients make ([draft -09][draft09]).
- **Keep `/stats` private.** The lab's endpoint shows internal counters.
- **Use a real identity provider and rotate signing keys.** The lab signs with
  a key it made itself ([RFC 8725][rfc8725]).
- **Plan the cache for replicas.** An invalidation reaches one process. The
  others can answer with a stale count until the TTL runs out.
- **Run the application as neither owner nor superuser**, without `BYPASSRLS`,
  and keep `FORCE` on the tables ([row security][rls]).

## Cited, not run

None of these ran in the lab.

- **The draft's 409** for a request still in progress. This service makes the
  second request wait and then replays ([draft -09][draft09]).
- **A key kept in a separate cache** such as Redis. Only the
  separate-transaction form (`BREAK=key-outside-tx`) ran. That a cache has the
  same gap is argued from the order of the writes, with no outside source.
- **Session settings behind PgBouncer in transaction pooling mode.** Only one
  `psql` session and the pgx pool ran. PgBouncer lists `SET`/`RESET` as never
  supported there ([features][pgb]).
- **Cache invalidation across replicas.** The cache and its version check are
  per process (`cache.go`).
- **A scheduled cleanup job for old keys.** Only the `DELETE` statement ran,
  in step 9 of the script. The draft asks for a published expiry policy
  ([draft -09][draft09]).
- **A row policy's covert channel** through unique and foreign-key checks
  ([row security][rls]).
- **A late commit behind a cursor page** ([`now()`][datetime]).
- **The Go transport's own retry** of a request with a key
  ([Transport][gohttp]).
- **Memory under load and during the Go build.** Not measured. Only the
  database container's peak and an after-restart `docker stats` were recorded.

## Quick Reference

Secure forms only. Fill in the names from your schema.

```sql
-- one statement that checks and changes
UPDATE <table> SET stock = stock - $1
 WHERE tenant = $2 AND id = $3 AND stock >= $1;

-- when the decision needs a read first: lock, always in one order
SELECT ... FROM <table> WHERE tenant = $1 AND id = $2 FOR UPDATE;

-- claim an idempotency key, first write of the order's transaction
INSERT INTO <keys> (tenant, key, body_hash) VALUES ($1, $2, $3)
ON CONFLICT (tenant, key) DO NOTHING;

-- tenant for this transaction only
SELECT set_config('app.tenant', $1, true);

ALTER TABLE <table> ENABLE ROW LEVEL SECURITY;
ALTER TABLE <table> FORCE ROW LEVEL SECURITY;
CREATE POLICY by_tenant ON <table>
    USING (tenant = current_setting('app.tenant', true))
    WITH CHECK (tenant = current_setting('app.tenant', true));
```

Checklist:

- [ ] A read that decides a write holds a lock, checks a version or runs under
      SERIALIZABLE.
- [ ] The key commits with the write, and a reused key with another payload is
      refused.
- [ ] Locks are taken in one fixed order, on every path.
- [ ] A retry re-runs the whole transaction, with a limit and jitter, and has
      no side effect inside it.
- [ ] A cache is invalidated after the commit, and its staleness is bounded.
- [ ] The application role owns no table and cannot bypass row security.
- [ ] An audit compares the database with the answers the clients hold.

## Test your understanding

1. The stale-cache test passes with the version check and fails without it.
   Why does a passing test not prove that other replicas are correct?

    <details><summary>Show answer</summary>

    The version check runs inside one process. Other replicas keep
    their own entries until the TTL runs out.

    </details>

2. A pooled connection ran `set_config('<setting>', 'tenant-a', false)` in one
   request. The next request on that connection sets no tenant and reads rows.
   What does it see, and which test breaks for this?

    <details><summary>Show answer</summary>

    It sees tenant-a's rows, because a session-scoped setting
    outlives the transaction. The `session-tenant` break fails
    `TestTenantDoesNotOutliveTheTransaction`.

    </details>

3. The app role owns the table, and no `FORCE` is set. Does row security apply
   to its queries?

    <details><summary>Show answer</summary>

    No. The owner skips row security unless the table has `FORCE ROW
    LEVEL SECURITY`.

    </details>

4. Why does the audit count a request with two answers as a violation, when
   each answer on its own looks valid?

    <details><summary>Show answer</summary>

    The client wanted one order and was told two different ids, so
    the purchase was made twice.

    </details>

5. A key is stored, but in a second transaction after the order. Which crash
   breaks it?

    <details><summary>Show answer</summary>

    One between the two commits. The order is durable, the
    key is not, and the retry orders again.

    </details>

## Further reading

- Martin Kleppmann, *Designing Data-Intensive Applications* (O'Reilly, first
  edition, 2017), chapter 7, "Transactions" ([book site][ddia])
- [PostgreSQL 16: transaction isolation][iso]
- [PostgreSQL 16: explicit locking][explicit]
- [PostgreSQL 16: serialization failure handling][retry]
- [PostgreSQL 16: row security policies][rls]
- [RFC 9457: Problem Details for HTTP APIs][rfc9457]
- [The IETF Idempotency-Key draft][draft]

## Rebuild it

Write a transfer of copies between two warehouses as one SQL function,
`rebuild.transfer(request_id, book, src, dst, qty)`. It returns `done`,
`repeat` (this request id was done before, nothing moves) or `insufficient`
(nothing moves). The starter is [`rebuild/transfer.sql`][transfer], and it
fails the check. Acceptance checks, all made by [`check.sh`][check]:

- called one at a time, it answers `done`, `repeat` and `insufficient`, and
  the first call moves the copy
- all 1,600 calls, from 16 sessions, succeed within 5 tries each, so no
  deadlock or serialization failure is left unhandled
- no request is applied twice, so a transfer is safe to repeat
- every stock row matches the recorded transfers

The check needs the database that `LAB_KEEP=1` kept. It writes only the schema
`rebuild`, and sets `deadlock_timeout` to 20 ms so that a bad answer fails in
seconds.

```bash
bash full-guide/examples/services/stock/rebuild/check.sh
```

When you are done, remove what `LAB_KEEP=1` kept:

```bash
docker rm -f p20-02-db; docker volume rm p20-02-data
docker network rm p20-02-net; docker rmi p20-02-stock p20-02-build
```

In the recorded run the starter failed and the sealed answer passed. The
answer is base64 encoded under `rebuild/answer/`, so that you do not read it by
accident. In the script, `$SRC` is `full-guide/examples/services/stock` and
`$work/answer` holds the decoded answer.

```bash
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
```

<!-- gate: output -->
```text
number of transactions actually processed: 1324/1600
number of failed transactions: 276 (17.250%)
number of serialization failures: 0 (0.000%)
number of deadlock failures: 276 (17.250%)
number of transactions retried: 399 (24.938%)
calls that ran: 1324 of 1600; calls that failed: 276; requests applied twice: 2; stock rows that do not match the transfers: 6
FAIL
exit=1
number of transactions actually processed: 1600/1600
number of failed transactions: 0 (0.000%)
number of serialization failures: 0 (0.000%)
number of deadlock failures: 0 (0.000%)
number of transactions retried: 0 (0.000%)
calls that ran: 1600 of 1600; calls that failed: 0; requests applied twice: 0; stock rows that do not match the transfers: 0
PASS
exit=0
```

[ch0208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[ch1116]: ../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md
[ch1117]: ../11-advanced-production-patterns/17-controllers-for-external-systems.md
[ch1306]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[ch1507]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[ch1807]: ../18-devsecops-practice/07-api-security-and-dast.md
[ch2003]: 03-postgresql-for-the-person-who-writes-the-queries.md
[stock]: ../examples/services/stock/README.md
[script]: ../examples/security-lab/labs/20-02.sh
[transcript]: ../examples/security-lab/evidence/20-02.txt
[transfer]: ../examples/services/stock/rebuild/transfer.sql
[check]: ../examples/services/stock/rebuild/check.sh
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51443492910
[rerun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51493837501
[ver]: https://www.postgresql.org/support/versioning/
[iso]: https://www.postgresql.org/docs/16/transaction-iso.html
[explicit]: https://www.postgresql.org/docs/16/explicit-locking.html
[retry]: https://www.postgresql.org/docs/16/mvcc-serialization-failure-handling.html
[locks]: https://www.postgresql.org/docs/16/runtime-config-locks.html
[rls]: https://www.postgresql.org/docs/16/ddl-rowsecurity.html
[uniq]: https://www.postgresql.org/docs/16/index-unique-checks.html
[insert]: https://www.postgresql.org/docs/16/sql-insert.html
[partial]: https://www.postgresql.org/docs/16/indexes-partial.html
[codes]: https://www.postgresql.org/docs/16/errcodes-appendix.html
[funcs]: https://www.postgresql.org/docs/16/functions-admin.html
[datetime]: https://www.postgresql.org/docs/16/functions-datetime.html
[async]: https://www.postgresql.org/docs/16/wal-async-commit.html
[pgb]: https://www.pgbouncer.org/features.html
[rfc9457]: https://www.rfc-editor.org/rfc/rfc9457.html
[rfc8725]: https://www.rfc-editor.org/rfc/rfc8725.html
[draft]: https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/
[draft09]: https://www.ietf.org/archive/id/draft-ietf-httpapi-idempotency-key-header-09.html
[stripe]: https://docs.stripe.com/api/idempotent_requests
[gohttp]: https://pkg.go.dev/net/http#Transport
[jwt]: https://pkg.go.dev/github.com/golang-jwt/jwt/v5
[ddia]: https://dataintensive.net/
[store-go]: https://github.com/abd-ulbasit/forgepoint/blob/15826b6fa0eb4f1c3b77d1b2e57598a1b77d79ef/services/ai-gateway/internal/repository/postgres/prompt_store.go#L138-L170
[service-go]: https://github.com/abd-ulbasit/forgepoint/blob/15826b6fa0eb4f1c3b77d1b2e57598a1b77d79ef/services/ai-gateway/internal/prompt/service.go#L181-L208
[limit]: https://github.com/abd-ulbasit/forgepoint/blob/15826b6fa0eb4f1c3b77d1b2e57598a1b77d79ef/services/ai-gateway/internal/prompt/service.go#L103-L108
[migration]: https://github.com/abd-ulbasit/forgepoint/blob/15826b6fa0eb4f1c3b77d1b2e57598a1b77d79ef/services/registry/migrations/001_init.up.sql#L148-L157
[ch2001]: 01-a-go-service-that-survives-production.md
