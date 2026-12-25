# A streaming service with gRPC and client certificates

> A stock service that streams every change to its readers over gRPC. Each
> reader proves who it is with a client certificate, the server refuses a
> caller it cannot name, and a contract change that reuses a field number is
> caught before it ships.

**Estimated time:** the recorded lab run took 547 seconds, plus reading

**Tier:** A. Steps 1 to 15 need no cluster; step 16 uses kind. Run it only
against machines and clusters you own.

**Prerequisites:**

- [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md):
  gRPC streams, balancing and GOAWAY
- [Part 11
  ch.12](../11-advanced-production-patterns/12-pki-and-workload-identity.md):
  certificates and workload identity
- [Part 01 ch.01](../01-core-workloads/01-pods.md): the hardening fields
- [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md): probes and
  shutdown
- `curl`, `openssl` and `tar`; a local Docker engine for step 16

**You'll know after this:**

- explain why the TLS handshake, not each message, decides who the caller is
- read a `.proto` contract for the numbers that must never change
- predict what an old client does when a field number is reused, then check it
- run `buf breaking` by category and say which one misses a reuse
- say which settings bound a stream's age, its pings and its shutdown
- say when gRPC is the wrong tool for the job

<!-- tags: grpc, mtls, client-certificates, spiffe, protobuf, buf, compatibility, streaming, shutdown, security -->

## Why this exists

Most services answer one request and close. A streaming service keeps the
connection open and sends a message each time a value moves. A reader that
follows stock levels may hold its stream for hours, and that changes three
things. The caller is checked once, in the TLS handshake, and never again for
each message. A certificate can expire while the stream is open. And one slow
reader can hold memory that every other reader needs.

gRPC adds a trap of its own. The contract is a `.proto` file, and the field
number is what travels on the wire. Reuse a number for a new meaning and old
clients keep running, reading the wrong data without an error.

This chapter owns the contract, the client certificate check and the server
side of a stream. Balancing, GOAWAY and streams at a gateway are
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md);
issuing certificates is
[11.12](../11-advanced-production-patterns/12-pki-and-workload-identity.md).

## Mental model

Three questions decide whether a stream is safe, and they are answered at
different times.

1. **Is the caller's certificate good?** The TLS handshake answers, once per
   connection. With `RequireAndVerifyClientCert` the server asks for a client
   certificate and verifies it against its CA before it reads any RPC.
2. **May this caller do this?** Your code answers, when a call or a stream
   opens. The server reads the one URI SAN that a SPIFFE X.509-SVID carries
   ([X.509-SVID][svid]), looks up what that identity may do, and denies the
   rest.
3. **Is it still allowed an hour later?** Nothing answers unless you make it.
   An open stream is not checked again, so it needs a maximum age.

On the wire, binary protobuf carries field numbers, not names. Names matter to
ProtoJSON and to generated source. A proto3 `optional` field has explicit
presence, so an unset field and a zero can be told apart. An implicit scalar
cannot tell them apart ([proto3 guide][proto3]).

## Threats and controls

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| An unknown caller opens a stream | Client certificate required in the handshake; no identity match, no stream | [Part 11 ch.12](../11-advanced-production-patterns/12-pki-and-workload-identity.md) for SPIFFE; [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md) for mesh mTLS |
| A valid caller asks for more than it may | Identity read from the one URI SAN, mapped to allowed RPCs, denied by default | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) for least-privilege RBAC |
| A certificate expires while its stream is open | A maximum stream age, cut short at the certificate's end | [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) for connection age and GOAWAY |
| A schema change corrupts data for old readers | Field numbers never reused; `reserved` blocks them; `buf breaking` runs first | [proto3 guide][proto3]; [buf breaking](https://buf.build/docs/breaking/) |
| One slow reader holds memory for every reader | A bounded queue per live subscriber, measured with a reader that stops; a resume backlog is bounded only by `-history` | [Part 19 ch.02](../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md) for memory limits |
| A shutdown hangs on an open watch | A deadline on the graceful stop, and a client that resumes with its token | [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md) for lifecycle |
| A client pings too often | Server keepalive enforcement with a minimum ping interval | [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) |
| Reflection exposes the schema to any dialer | Reflection off unless a flag turns it on | [server reflection](https://github.com/grpc/grpc/blob/master/doc/server-reflection.md) |

Service limits and telemetry belong to
[chapter 20.01](01-a-go-service-that-survives-production.md).

## Diagrams

The handshake. The identity is read only after it succeeds.

```mermaid
sequenceDiagram
    participant C as Client (stockctl)
    participant S as Server (stockwatch)
    C->>S: ClientHello (ALPN h2)
    S->>C: server certificate and a request for the client's
    C->>C: verify the server's certificate and name
    C->>S: client certificate and proof of its key
    S->>S: verify against the client CA
    C->>S: RPC
    S->>S: read the one URI SAN, look up its grant
    S-->>C: response or stream for this identity
```

The interceptors. A call passes the check before its handler sees it.

```mermaid
flowchart LR
    R[call or stream opens] --> A{method allowed?}
    A -->|no| D[reject with a status]
    A -->|yes| B{books allowed?}
    B -->|no| D
    B -->|yes| H[handler runs]
```

The hub. A change enters once, gets the next sequence number, and is offered
to one queue per reader, so every reader sees the same order.

```mermaid
flowchart TB
    W[a change arrives] --> H[hub: next sequence number]
    H --> Q1[queue: reader A]
    H --> Q2[queue: reader B]
    H --> Q3[queue: reader C]
```

One subscriber's queue. What happens when the reader falls behind is a policy
you choose, and step 11 runs four of them.

```mermaid
flowchart LR
    C[change] --> P{policy}
    P -->|unbounded| U[append, no limit]
    P -->|latest| L[drop the waiting one for this book, append]
    P -->|end| E{under the limit?}
    E -->|yes| A[append]
    E -->|no| X[drop the queue, end the stream]
    P -->|lockstep| K[no queue: send under the lock]
```

## Hands-on: a stock watch that knows who is asking

**Run it with its script.** The blocks below show what
[labs/20-04.sh](../examples/security-lab/labs/20-04.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/20-04.sh`.

`stockwatch` is the server. It streams stock changes, checks each client
certificate, and can keep a change log for resume. `stockctl` is the client.
The code is in
[`examples/services/stockwatch`](../examples/services/stockwatch/README.md),
the lab script is [`labs/20-04.sh`](../examples/security-lab/labs/20-04.sh)
and the recorded run is [the transcript][transcript].

### Lab header

- **Tier:** A. Steps 1 to 15 need no cluster. Step 16 runs on kind.
- **Versions:** Go 1.27.5, grpc-go 1.86.0, protobuf-go 1.36.12,
  protoc-gen-go-grpc 1.6.2, buf 1.76.0, grpcurl 1.9.4, staticcheck 0.8.2, kind
  0.33.0, a Kubernetes 1.37.0 node, kubectl 1.37.2. Kubernetes 1.38.0 came out
  on 2026-12-16 ([release][k138]); this lab stays on 1.37.
- **Recorded on:** a GitHub-hosted runner, 4 vCPU and about 16 GiB
  ([run][run]). The transcript's header says "kind cluster of 0 nodes"; that
  is the recorder's wording, and only step 16 makes a cluster.
- **Footprint in that run:** the server's Go heap stayed under 8 MiB in step
  11, and the kind node used 572 MiB.
- **Run it:** from the repository root, run
  `full-guide/examples/security-lab/labs/20-04.sh`. To run some steps, set
  `LAB_ONLY`, for example `LAB_ONLY="3 4"`. It was recorded on linux/amd64.

The script makes its own throwaway certificate authorities in a temporary
directory and removes it on exit. The kind cluster it makes runs etcd without
fsync because it is thrown away. Do not copy that setting.

**What did not work the first time.**

1. The watcher Pod restarted once. It was applied together with the server,
   and a watch without a reconnect loop exits when its first dial fails. Apply
   the server first, or give the watcher a reconnect loop.
2. The name-mismatch step first dialled `localhost`. It resolved to `::1`,
   where nothing listened, so the client printed "connection refused" instead
   of a certificate error. The step now keeps the address and sets
   `-server-name`.
3. A refused client may see only `broken pipe`. The reason is in the server's
   log. Read that before you change the client.

The setup checks each tool archive against its pinned SHA-256 and prints the
versions.

<!-- gate: output -->
```text
go 1.27.5: sha256 174b28eaedab04ef... matches the pin and the published file
buf 1.76.0: sha256 a5207dc47826c273... matches the pin and the published file
grpcurl 1.9.4: sha256 97e13d58d2733a0e... matches the pin and the published file
```

```bash
go version; buf --version; grpcurl -version
```

<!-- gate: output -->
```text
go version go1.27.5 linux/amd64
1.76.0
grpcurl v1.9.4
```

The commands below use these names from the script. `$C` is the directory of
certificates, `ctl` is `stockctl -certs "$C"`, which dials `127.0.0.1:7443`
and presents the `storefront` certificate unless `-as` names another, and
`$work` is the scratch directory. `put FILE DEST` replaces a file in
one step, `served_serial` prints the serial of the certificate the server
presents, `$PROTO` is the contract file, `$SRC` is the working copy of the module
and `$LOG` is the server's log. The script restarts the server between
steps with the flags each step names.

### The contract

The contract is `proto/bookstore/stockwatch/v1/stockwatch.proto`. The excerpt
below shows the lines this chapter relies on. `// ...` marks what is left out.

```proto
syntax = "proto3";

package bookstore.stockwatch.v1;

// ...

service StockWatch {
  // ...
  rpc GetStock(GetStockRequest) returns (GetStockResponse);
  // ...
  rpc WatchStock(WatchStockRequest) returns (stream WatchStockResponse);
}

// ...
enum Availability {
  AVAILABILITY_UNSPECIFIED = 0;
  // ...
}

message Stock {
  // ...
  optional int32 quantity = 2;
  // ...
  reserved 4;
  reserved "price_cents";
  // ...
  uint64 revision = 5;
  // ...
}

// ...

message WatchStockRequest {
  // ...
  string resume_token = 2;
}

message WatchStockResponse {
  // ...
  string resume_token = 2;
}
```

- **Numbers are the contract.** A used number is never used again for a
  different field. `reserved` blocks a number and a name.
- **`optional` means presence.** Step 4 shows it: against the old
  server the client prints `quantity=not-counted` for a book with no count.
- **Zero is a name for unset.** `AVAILABILITY_UNSPECIFIED` is the first value
  of the availability enum, so a book with no availability reads as
  `UNSPECIFIED`.
- **Revision is the version of a book's stock.** Each message carries one. The
  JSON in step 3 writes it as a quoted string.
- **Resume token on the last snapshot message only.** The snapshot that opens
  a watch ends with one message that carries the token. Step 14 resumes with
  it.

The lab uses proto3. Editions replace the proto2 and proto3 labels for new
files ([editions](https://protobuf.dev/editions/overview/)); this lab does not
use them.

Run `buf generate` to produce the Go code. The plugins are pinned by `tool`
directives in `go.mod`, so every machine runs the same generators.
`check-generated.sh` fails when `gen/` is out of date with the `.proto` files.

#### Step 1: the Go checks

The tests use a real TLS listener for the certificate cases,
`testing/synctest` for the ones about time, a leak check on the whole package
and a fuzz target on the resume token.

```bash
gofmt -l . ; go vet ./... && echo "vet ok"
go tool staticcheck ./... && echo "staticcheck ok"
go test -race -count=1 ./... 2>&1 | tail -8
go test -count=1 -run '^$' -fuzz FuzzParseToken -fuzztime 10s . 2>&1 | tail -3
```

<!-- gate: output -->
```text
go: downloading go.uber.org/goleak v1.3.0
vet ok
# ...
staticcheck ok
ok      github.com/bookstore/services/stockwatch    11.428s
# ...
fuzz: elapsed: 10s, execs: 147993 (13941/sec), new interesting: 16 (total: 21)
PASS
ok      github.com/bookstore/services/stockwatch    10.111s
```

#### Step 2: lint, and generated code that is current

Step 2 lints the contract and checks that `gen/` matches it.

```bash
buf lint && echo "lint ok"
./check-generated.sh
```

<!-- gate: output -->
```text
lint ok
go: downloading google.golang.org/grpc/cmd/protoc-gen-go-grpc v1.6.2
gen/ matches the .proto files
```

Step 2 then edits the `.proto` on purpose and does not regenerate. The check
must fail.

```bash
./check-generated.sh 2>&1 | grep -E '^\+.*(Aisle|aisle)|out of date|matches' | head -4; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
+   Aisle  string                 `protobuf:"bytes,8,opt,name=aisle,proto3" json:"aisle,omitempty"`
+func (x *Stock) GetAisle() string {
+       return x.Aisle
+   Aisle         string                 `protobuf:"bytes,8,opt,name=aisle,proto3" json:"aisle,omitempty"`
exit=1
```

Step 2 uses a reserved number on purpose. `buf build` refuses it.

```bash
buf build 2>&1 | head -3
```

<!-- gate: output -->
```text
proto/bookstore/stockwatch/v1/stockwatch.proto:41:22:use of reserved field number `4`
```

### Steps 3 and 4: a safe change, then a reused number

The first change is safe. The new server fills a new field, `warehouse`, and
the old client keeps working. Step 3 runs the old client against it.

```bash
ctl get book-001
grpcurl -cacert "$C/ca.crt" -cert "$C/storefront.crt" -key "$C/storefront.key" -import-path "$work/safe/proto" -proto bookstore/stockwatch/v1/stockwatch.proto -d '{"book_id":"book-001"}' 127.0.0.1:7443 bookstore.stockwatch.v1.StockWatch/GetStock
```

<!-- gate: output -->
```text
book-001 quantity=21 IN_STOCK revision=1
{
  "stock": {
    "bookId": "book-001",
    "quantity": 21,
    "availability": "AVAILABILITY_IN_STOCK",
    "revision": "1",
    "changedAt": "2026-12-23T21:58:56.125608437Z",
    "warehouse": "north"
  }
}
```

The old client prints the fields it knows and ignores `warehouse`. grpcurl has
the new `.proto`, so it can name the field; the bytes from the server are the
same kind for both. Adding a field is safe to ship on the server first,
because old binary clients skip numbers they do not know. A ProtoJSON client
may reject the unknown field instead (see [Cited, not run](#cited-not-run)).

The second change is the dangerous one. Step 4 is deliberate: `quantity` moves
to number 7, and number 2 becomes `reorder_level`. Before you run it, write
down an answer.

> **Predict before step 4.** What does the old client print for a book with 21
> copies? Does it print an error, and what is the exit code?

The diff comes first.

```bash
diff <(grep -E 'quantity =|reorder_level =' "$PROTO") <(grep -E 'quantity =|reorder_level =' "$work/reuse/$PROTO")
```

<!-- gate: output -->
```text
1c1,2
<   optional int32 quantity = 2;
---
>   optional int32 reorder_level = 2;
>   optional int32 quantity = 7;
```

Against the old server, the old client prints the counts.

```bash
ctl get book-001; ctl get book-002; ctl get book-005
```

<!-- gate: output -->
```text
book-001 quantity=21 IN_STOCK revision=1
book-002 quantity=22 IN_STOCK revision=1
book-005 quantity=not-counted UNSPECIFIED revision=1
```

Against the changed server, the same old client binary runs again.

```bash
ctl get book-001; echo "exit=$?"; ctl get book-002; ctl get book-005
```

<!-- gate: output -->
```text
book-001 quantity=10 IN_STOCK revision=1
exit=0
book-002 quantity=10 IN_STOCK revision=1
book-005 quantity=10 UNSPECIFIED revision=1
```

The answer is `quantity=10`, exit `0`, no error. Number 2 now holds
`reorder_level`, which the changed server sets to 10 for every book, so the
old client prints a reorder level as a quantity. The client did not fail,
and it could not tell anything was wrong. A client built from the new contract
reads number 7 and prints 21.

```bash
"$work/bin-reuse/stockctl" -certs "$C" get book-001
```

<!-- gate: output -->
```text
book-001 quantity=21 IN_STOCK revision=1
```

A reused number is worse than a missing field. A missing `optional` field can
be detected: the client prints `not-counted`. A reused number arrives as a
plausible value, and nothing can detect it.

### Step 5: a check that refuses the change

Step 5 runs `buf breaking`, which compares the `.proto` files with the
contract as released (kept as `released.binpb` in the lab). The module's
`buf.yaml` uses `FILE`, the default category. Predict which category misses
the reuse.

```bash
(cd "$work/br-safe" && buf breaking --against "$work/released.binpb"); echo "new field: exit=$?"
(cd "$work/br-reuse" && buf breaking --against "$work/released.binpb"); echo "reused number: exit=$?"
```

<!-- gate: output -->
```text
new field: exit=0
proto/bookstore/stockwatch/v1/stockwatch.proto:32:3:Field "2" with name "reorder_level" on message "Stock" changed option "json_name" from "quantity" to "reorderLevel".
proto/bookstore/stockwatch/v1/stockwatch.proto:32:18:Field "2" on message "Stock" changed name from "quantity" to "reorder_level".
reused number: exit=100
```

`FILE` refuses the reused number with exit code 100, and the message names the
field number and both names. Step 5 then runs each category against both
changes, through the lab's `breaking` helper.

```bash
for category in WIRE WIRE_JSON; do breaking reuse $category; echo "reused number, $category: exit=$?"; done
for category in WIRE WIRE_JSON FILE; do breaking move $category; echo "enum moved to another file, $category: exit=$?"; done
```

<!-- gate: output -->
```text
reused number, WIRE: exit=0
stockwatch.proto:32:3:Field "2" with name "reorder_level" on message "Stock" changed option "json_name" from "quantity" to "reorderLevel".
stockwatch.proto:32:18:Field "2" on message "Stock" changed name from "quantity" to "reorder_level".
reused number, WIRE_JSON: exit=100
enum moved to another file, WIRE: exit=0
enum moved to another file, WIRE_JSON: exit=0
stockwatch.proto:1:1:Previously present enum "Availability" was deleted from file.
enum moved to another file, FILE: exit=100
```

The second change, `move`, puts `enum Availability` into a second `.proto`
file of the same package and imports it. No number, name or type changes.

| Category | Reused number | Enum moved to another file |
|---|---|---|
| `WIRE` | passes (exit 0) | passes (exit 0) |
| `WIRE_JSON` | refused (exit 100) | passes (exit 0) |
| `FILE` (default) | refused (exit 100) | refused (exit 100) |

Each category answers a different question. `WIRE` asks whether binary
messages and calls still work: field numbers, wire-compatible types and RPC
signatures. The reuse passes because number 2 is still an `int32`.
`WIRE_JSON` adds the names that ProtoJSON uses, so it refuses the reuse. `FILE`
also checks generated source, file by file, so it alone refuses the move,
which can break code in languages that import generated code by file. Keep
`FILE` unless a clear reason says otherwise. The [buf breaking
guide](https://buf.build/docs/breaking/) lists the categories.

### When gRPC is the wrong choice

gRPC fits services that talk to services you control, over streams, with a
contract both sides generate code from. It is the wrong choice in three cases.

- **Browsers without a proxy.** A browser cannot speak gRPC directly. The
  [gRPC-Web basics](https://grpc.io/docs/platforms/web/basics/) describe the
  proxy that translates. Without one, use plain HTTP and JSON.
- **Public APIs read with plain HTTP tools.** Readers who try the API with
  curl or a browser need JSON over HTTP. Most outside readers do not have
  grpcurl.
- **Work that must survive a disconnected consumer.** A stream keeps nothing
  for a reader that is gone. A change that must reach an offline consumer
  belongs on a queue with a durable log, as in
  [Part 13 ch.06](../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md).

### Steps 6 and 7: from server TLS to client certificates

Step 6 is a deliberate mistake. The server has TLS, so the connection is
encrypted and the client checks the server's certificate against the lab's CA.
But the server, started with `-client-auth none`, never asks the client for a
certificate. Nothing in the handshake says who the caller is, so with
server-only TLS anyone who reaches the port reads stock. `ctl` presents
the `storefront` certificate unless `-as` says otherwise. With `-as ""` it
presents none, and the server accepts the call:

```bash
ctl -as "" get book-001
```

<!-- gate: output -->
```text
book-001 quantity=21 IN_STOCK revision=1
```

The same server-only TLS answers a direct gRPC call, with the CA as the only
thing the caller needs:

```bash
grpcurl -cacert "$C/ca.crt" -import-path proto -proto bookstore/stockwatch/v1/stockwatch.proto -d '{"book_id":"book-002"}' 127.0.0.1:7443 bookstore.stockwatch.v1.StockWatch/GetStock
```

<!-- gate: output -->
```text
{
  "stock": {
    "bookId": "book-002",
    "quantity": 22,
    "availability": "AVAILABILITY_IN_STOCK",
    "revision": "1",
    "changedAt": "2026-12-23T21:58:58.239891760Z"
  }
}
```

Encryption is not authentication. Server-only TLS answers "is this the server
I meant?", not "who is calling?". The fix is `RequireAndVerifyClientCert` with
a client CA. The handshake then fails for any client without a certificate
that chains to that CA, before an RPC is read.

Two details of Go's side are easy to get wrong
([crypto/tls Config](https://pkg.go.dev/crypto/tls#Config)).

- When a client sets `GetClientCertificate`, its certificate is sent even if it
  does not match the CAs the server names. The lab wants that, so that a wrong
  certificate is refused with a reason instead of being left out. The server's
  verification is the check that counts.
- gRPC runs over HTTP/2, and grpc-go since 1.67 requires ALPN to negotiate
  `h2`. `credentials.NewTLS` adds `h2` to your config and, in 1.86.0, to every
  config that `GetConfigForClient` returns
  ([credentials/tls.go](https://github.com/grpc/grpc-go/blob/v1.86.0/credentials/tls.go)).
  A plain `crypto/tls` server does not do this for you.

The server builds that config in `tls.go`, and swaps it as a whole:

```go
	cfg := &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{cert},
		// Explicit here; grpc-go 1.86 also adds h2 to configs returned by
		// GetConfigForClient.
		NextProtos: []string{"h2"},
	}
	if c.requireClient {
		pool, err := certPool(c.caFile)
		if err != nil {
			return err
		}
		cfg.ClientAuth = tls.RequireAndVerifyClientCert
		cfg.ClientCAs = pool
	}
	c.current.Store(cfg)
```

#### Identity from the URI, permissions from a policy

A verified certificate proves that the caller holds a key the CA signed. It
does not say which workload the caller is or what it may do. The lab reads the
identity from the certificate's URI SAN and looks up its permissions in a
policy file.

The identity rule follows the SPIFFE standard: an X.509-SVID carries exactly
one URI SAN ([X.509-SVID][svid]). The server takes the identity from that one
URI on the verified chain, and never from the common name, which is free text
that two services can share. This is the check, from `authz.go`:

```go
	info, ok := p.AuthInfo.(credentials.TLSInfo)
	if !ok || len(info.State.VerifiedChains) == 0 {
		return Identity{}, false
	}
	leaf := info.State.VerifiedChains[0][0]
	if len(leaf.URIs) != 1 {
		return Identity{}, false
	}
	return Identity{URI: leaf.URIs[0].String(), NotAfter: leaf.NotAfter}, true
```

The lab's three certificates for this step all have the common name
`storefront`. Only the URI SAN tells them apart:

```bash
for name in storefront reports common-name-only; do echo "$name:"; cert_of $name; done
cat policy.json
ctl -as storefront get book-005
ctl -as reports get book-001
```

<!-- gate: output -->
```text
storefront:
  Subject: CN=storefront
  URI:spiffe://bookstore.example/ns/shop/sa/storefront
reports:
  Subject: CN=storefront
  URI:spiffe://bookstore.example/ns/shop/sa/reports
common-name-only:
  Subject: CN=storefront
```

The policy file maps each identity to the methods it may call and the books
it may see:

<!-- gate: output -->
```text
{
  "spiffe://bookstore.example/ns/shop/sa/storefront": {
    "methods": [
      "/bookstore.stockwatch.v1.StockWatch/GetStock",
      "/bookstore.stockwatch.v1.StockWatch/WatchStock"
    ],
    "books": ["*"]
  },
  "spiffe://bookstore.example/ns/shop/sa/reports": {
    "methods": ["/bookstore.stockwatch.v1.StockWatch/GetStock"],
    "books": ["book-001", "book-002"]
  }
}
```

The two allowed calls at the end of the command answer:

<!-- gate: output -->
```text
book-005 quantity=not-counted UNSPECIFIED revision=1
book-001 quantity=21 IN_STOCK revision=1
```

The policy denies by default. An identity with no entry gets no method and no
book. A method missing from an entry is denied, and so is a book missing from
its list. Nothing is allowed until an entry says so.

The file is read with unknown keys rejected, so a misspelled key is an error
at load time and not a quiet empty grant. A file that holds only `null` is
refused too: without that check it would load as no policy at all. The server
also refuses to start when it requires client certificates and has no
policy.

The checks run in two interceptors, one for unary calls and one for streams.
Both check the method when the call opens. A stream's book list is in its
first message, which the interceptor has not read yet, so it wraps `RecvMsg`
and checks the books there. A request type the server has no rule for is
denied. Unary and stream checks have to agree, or one of them is the way
round the other.

[forgepoint](https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/pkg/grpcutil/interceptors.go#L518),
a public project of this guide's author, is a second example of the stream
side. It wraps the
[stream](https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/pkg/grpcutil/interceptors.go#L452)
to carry the caller's claims, authenticates every method that is not on a
[skip list](https://github.com/abd-ulbasit/forgepoint/blob/377660343392a7e500716dc4c6b80336e016fa2d/pkg/grpcutil/interceptors.go#L594),
and checks a bearer token once, when the stream opens.

A method-level check says whether a caller may call `GetStock` at all. It does
not say whether the caller may read `book-005`. That is object-level
authorization, and it needs the check to look at the request, which the
`books` list does. For testing that case, see
[18.07](../18-devsecops-practice/07-api-security-and-dast.md).

#### Five refusals

A control that never refuses anything proves nothing. Each of these five is a
deliberate failure. The client's text varies, so the server's log is the
record to read; `last_refusal` prints its latest line with the client port
masked.

**Refusal 1: no certificate.** The client presents nothing.

```bash
ctl -as "" get book-001
last_refusal
```

<!-- gate: output -->
```text
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = write tcp 127.0.0.1:47038->127.0.0.1:7443: write: broken pipe
21:58:58.740678 refused a handshake: tls: client didn't provide a certificate
```

**Refusal 2: the right names, signed by another CA.** The client presents a
certificate with the right identity, but another CA issued it. The handshake
fails on the chain, not on the name.

```bash
ctl -as other-ca-client get book-001
last_refusal
```

<!-- gate: output -->
```text
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "error reading server preface: remote error: tls: unknown certificate authority"
21:58:59.008522 refused a handshake: tls: failed to verify certificate: x509: certificate signed by unknown authority
```

**Refusal 3: an expired certificate.** The name and the CA are right. The
validity period is not.

```bash
ctl -as expired get book-001
last_refusal
```

<!-- gate: output -->
```text
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "error reading server preface: remote error: tls: expired certificate"
21:58:59.300676 refused a handshake: tls: failed to verify certificate: x509: certificate has expired or is not yet valid: current time 2026-12-23T21:58:59Z is after 2026-12-23T21:56:25Z
```

**Refusal 4: a valid certificate without the permission.** The handshake
passes, and the policy denies the call. The lab runs three calls: a book the
`reports` identity may not see, a method it may not call, and a certificate
that has only a common name.

```bash
ctl -as reports get book-005
ctl -as reports -for 2s watch book-001
ctl -as common-name-only get book-001
```

<!-- gate: output -->
```text
error: PermissionDenied: not allowed to see "book-005"
error: PermissionDenied: spiffe://bookstore.example/ns/shop/sa/reports may not call /bookstore.stockwatch.v1.StockWatch/WatchStock
error: Unauthenticated: the client certificate needs exactly one URI SAN
```

The first two are the policy at work. `PermissionDenied` means the handshake
passed and the identity is known, but the book or the method is not in its
entry. The third is different. A certificate with only a common name has no
URI SAN, so there is no identity to look up, and the server answers
`Unauthenticated` rather than `PermissionDenied`. In short, `Unauthenticated`
means the certificate does not give an identity, and `PermissionDenied` means
the identity has no right to the request.

**Refusal 5: the server presents a certificate for another name.** This one
checks the server, from the client's side. The server's certificate is valid
and signed by the right CA, but it names `payments`, and the client asked for
`stockwatch`.

```bash
cert_of server-wrong-name
ctl -server-name stockwatch get book-001
```

<!-- gate: output -->
```text
  Subject: CN=payments
  DNS:payments
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "transport: authentication handshake failed: tls: failed to verify certificate: x509: certificate is valid for payments, not stockwatch"
```

Checking the server's name is the client's job. It is the check that stops a
valid certificate for one service from standing in for another. Leave it on.

### Step 8: reflection and health checks

gRPC server reflection lets a client ask the server for its services and
methods, and `grpcurl` uses it to list them. That is useful while you build
the service. In production it hands an attacker the list of methods to probe,
so the lab's server turns reflection off unless the `-reflection` flag is set.
The lab asks for the list with `grpcurl`:

```bash
TLSFLAGS="-cacert $C/ca.crt -cert $C/storefront.crt -key $C/storefront.key"
grpcurl $TLSFLAGS 127.0.0.1:7443 list
```

<!-- gate: output -->
```text
Failed to list services: server does not support the reflection API
```

With `-reflection` on, the answer changes, but the policy still applies. The
`storefront` entry does not list the reflection method, so the call is denied:

<!-- gate: output -->
```text
Failed to list services: rpc error: code = PermissionDenied desc = spiffe://bookstore.example/ns/shop/sa/storefront may not call /grpc.reflection.v1.ServerReflection/ServerReflectionInfo
```

So reflection is off by default, and turning it on does not open it. The gRPC
project documents the reflection service in its own guide. ([server
reflection](https://github.com/grpc/grpc/blob/master/doc/server-reflection.md))

Health checks are a separate problem. Kubernetes can probe a gRPC server
directly, but the kubelet sends no client certificate. A probe against the TLS
port, which requires a client certificate, would fail every time. Making the
client certificate optional so that the probe gets through would weaken that
port for every caller. The lab's answer
is a second port that carries only the standard health service, in plain text
and with no client certificate. Nothing else is registered on it, so it gives
away serving status and no stock data, and the probes point there. ([gRPC
health
checking](https://github.com/grpc/grpc/blob/master/doc/health-checking.md),
[Kubernetes gRPC
probes](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/#define-a-grpc-liveness-probe))

Kubernetes also has a TLS mode for gRPC probes behind a feature gate ([TLS
probes](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/#grpc-probe-tls)).
It does not give the kubelet a client certificate, so it does not change this
design.

### Step 9: renew certificates without a restart

A certificate needs replacing before it expires, and a server that must restart
to load a new one has a scheduled outage. The lab's server reloads its
certificate, key and CA files every 2 s and uses the newest for each
handshake, through `GetConfigForClient`.

Step 9 renews the server's certificate first. It records the serial and the
process ID, swaps the files, waits, and checks both again:

```bash
served_serial; echo "server pid $SERVER"
put "$C/server-next.key" "$C/server.key"; put "$C/server-next.crt" "$C/server.crt"; sleep 3
served_serial; kill -0 $SERVER && echo "server pid $SERVER, not restarted"
ctl get book-001
```

<!-- gate: output -->
```text
serial=337D22003491D48C
server pid 18595
serial=638C24AB20D744CF
server pid 18595, not restarted
book-001 quantity=21 IN_STOCK revision=1
```

The serial changed and the process ID did not. The clients that connect after
the swap see the new certificate.

Replacing the CA is harder, because each client has to move before the server
stops trusting the old CA. The safe order is: the server trusts both the old
and the new CA, the clients move to certificates from the new CA, and then the
old CA is dropped. The lab does the first step by writing a bundle of both CAs
into the server's trust file:

```bash
ctl -as storefront-next get book-001
cat "$C/ca.crt" "$work/next/ca.crt" > "$work/both.crt"; put "$C/ca.crt" "$C/old-ca.crt"; put "$work/both.crt" "$C/ca.crt"; sleep 3
ctl -as storefront-next get book-001
ctl -as storefront get book-001
```

A new CA for the clients. The first call is deliberate. A certificate from the
new CA is refused until the server trusts it:

<!-- gate: output -->
```text
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "error reading server preface: remote error: tls: unknown certificate authority"
book-001 quantity=21 IN_STOCK revision=1
book-001 quantity=21 IN_STOCK revision=1
```

The three outputs follow the order of the commands. The first is the refusal
before the bundle. The other two pass once the server trusts both CAs.

Last, the lab makes the server trust only the new CA for clients. `-ca old-ca`
tells the client which CA to expect on the server's certificate, which the old
CA still signs:

```bash
put "$work/next/ca.crt" "$C/ca.crt"; sleep 3
ctl -as storefront -ca old-ca get book-001
ctl -as storefront-next -ca old-ca get book-001
```

<!-- gate: output -->
```text
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "error reading server preface: remote error: tls: unknown certificate authority"
book-001 quantity=21 IN_STOCK revision=1
```

The old client certificate is now refused and the new one passes. A CA change
is three moves: trust both, move the clients, then drop the old one. Dropping
the old CA first cuts off every client that has not moved.

This replaces only the CA that signs client certificates. The server's
certificate here is still signed by the old CA. Before retiring that CA, give
every client a trust bundle with both CAs, then move the server to a certificate
from the new one, and only then remove the old CA from the clients.

A reload that fails keeps the previous pair, so a half-written file or a key
that does not match does not take the server down. The module test
`TestCertificateRotationWithoutRestart` covers that; the lab does not print it.

### Step 10: a stream that outlives its certificate

A server-streaming call such as `WatchStock` runs for as long as the client
keeps it open. The client certificate is checked when the connection is set
up, not for every message. So a stream opened with a valid certificate can keep
running after that certificate has expired.

The lab issues a certificate that lives 15 seconds, and the client watches for
25 seconds with `-max-stream-age 0`, no limit. Predict first: the certificate
lives 15 s and the client watches for 25 s. When does the stream end?

The answer is the whole 25 seconds, ten seconds past the certificate's
`notAfter`. A new connection made after that is refused:

```bash
openssl x509 -in "$C/shortlived.crt" -noout -enddate; date -u '+now       %b %e %H:%M:%S %Y GMT'
ctl -as shortlived -for 25s -summary watch
date -u '+now       %b %e %H:%M:%S %Y GMT'
ctl -as shortlived get book-001
```

<!-- gate: output -->
```text
notAfter=Dec 23 21:59:25 2026 GMT
now       Dec 23 21:59:10 2026 GMT
received=30 skipped_revisions=0 longest_silence=1.0s
stream ended after 25s; last token Aa99WySXrB1dAAAAAAAAAB4
now       Dec 23 21:59:35 2026 GMT
error: Unavailable: max retries exhausted: failed after 3 attempts: rpc error: code = Unavailable desc = connection error: desc = "error reading server preface: remote error: tls: expired certificate"
```

A certificate is checked when a connection starts, and an open stream is not a
new connection. A maximum stream age closes that gap.

With `-max-stream-age` set, a stream's deadline is the earlier of the age and
the certificate's `notAfter`. With one minute and a fresh 15 s certificate, the
certificate's end comes first, and the stream stops at 15 seconds:

```bash
ctl -as shortlived -for 40s -summary watch
```

<!-- gate: output -->
```text
received=19 skipped_revisions=0 longest_silence=1.0s
stream ended after 15s; last token AcVkaSMbgshqAAAAAAAAABM
error: Unavailable: maximum stream age reached: reconnect and resume
```

For a certificate that stays valid, the age alone sets the deadline. With
`-max-stream-age 5s`, a valid client's stream ends at five seconds:

```bash
ctl -as storefront -for 40s -summary watch
```

<!-- gate: output -->
```text
received=10 skipped_revisions=0 longest_silence=1.0s
stream ended after 5s; last token AZT7oHT3F4zGAAAAAAAAAAo
error: Unavailable: maximum stream age reached: reconnect and resume
```

The message says what to do: reconnect and resume. The summary line prints the
last token, which is the position the client resumes from on the new stream.

Ending the stream is not enough on its own. A new call on the same connection
reuses that connection's handshake. So the server, when `-max-stream-age` is
set (the default is one minute), also sets `MaxConnectionAge` and its grace
period to the same value, which closes the connection and forces a new
handshake. gRPC's own default for both is infinite ([gRPC
A9](https://github.com/grpc/proposal/blob/master/A9-server-side-conn-mgt.md)).

Two limits, stated plainly:

Between the expiry and the connection's end, a unary call on the open
connection still succeeds. The module test
`TestAnOpenConnectionOutlivesItsCertificate` shows it with no maximum age. With
`-max-stream-age` set, a new watch on that connection ends before it sends
anything (`TestNoNewWatchAfterTheCertificateExpired`).

A `Send` that is blocked because the reader has stopped is not interrupted by
the stream's deadline. The connection's age plus grace closes it, which may be
later than the certificate's end.

No revocation list is checked in this lab. A certificate revoked before it
expires is still accepted until it expires. A stolen certificate keeps working
until it expires, however often the server makes its holder reconnect. Only a
short lifetime limits it. The lab's server reads the policy once at start, so
removing an identity's grant needs a restart. The connection age only makes a
changed CA bundle take effect on old connections. A production design needs a
revocation path, and this section does not provide one.

### Step 11: one reader stops reading

Make a prediction before you run anything. The lab publishes 5000 changes a
second across 100 books, in ticks of 10 ms: about 50 changes back to back.
A healthy reader watches for 12 s. Two seconds later a second reader connects, reads one message, stops for 16 s, then reads again.
The server runs in one of four modes, chosen with `-slow`: `lockstep`,
`unbounded`, `latest` (the default) or `end`.

```bash
# the server, once per mode
stockwatch -certs "$C" -policy "$SRC/policy.json" -slow "$mode" -books 100 -feed 5000 -queue 2000 -history 1000 -max-stream-age 0 -stats 2s
# the healthy reader, then the one that stops
ctl -for 12s -summary watch
ctl -for 24s -stall 16s -summary watch
```

The stalled client also fixes its flow control windows at 65,535 octets, for a
reason explained below the four results.

Predict three things for each mode. Does the healthy reader lose changes?
Does the publisher slow down? Does the server's memory grow while the second
reader is stuck? Then compare your answers with the table.

The numbers come from one run. The queue and heap columns are the highest
queue and the lowest and highest heap on the stats lines shown below, which
the server prints every 2 s. Together the last two columns are the memory
with one stopped reader, before the change of policy and after it.

| `-slow` | Healthy reader | Stalled reader | Queued (max) | Heap, KiB |
|---|---|---|---|---|
| `lockstep` | 12140 received, 0 skipped, 9.6 s longest silence | 120100 received, ended after 24 s | 0 | 991 to 1286 |
| `unbounded` | 60050 received, 0 skipped, 0.0 s longest silence | 120099 received, ended after 24 s | 76901 | 1017 to 7866 |
| `latest` | 47685 received, 12364 skipped, 0.0 s longest silence | 33792 received, 86309 skipped, ended after 24 s | 99 | 972 to 1331 |
| `end` | 60048 received, 0 skipped, 0.0 s longest silence | 2199 received, ended after 16 s with ResourceExhausted | 0 | 1034 to 1315 |

#### lockstep

In `lockstep` the publisher sends each change to every subscriber while it
holds one lock. A stalled subscriber blocks the send, and the publisher blocks
with it. Here is the first check, a read on the same server while the stall
lasts:

```bash
ctl -timeout 2s get book-001
```

<!-- gate: output -->
```text
error: DeadlineExceeded: context deadline exceeded
```

The read timed out: the handler was waiting for the lock. In the other three
modes the same call answers. The healthy reader lost no changes, but it
waited. Its longest silence was 9.6 s. The server's stats show the change
count stuck at 13193 on eight lines, with two subscribers connected:

<!-- gate: output -->
```text
the healthy reader, which watched for 12 s:
received=12140 skipped_revisions=0 longest_silence=9.6s
stream ended after 12s
the reader that stopped for 16 s:
not reading for 16s
received=120100 skipped_revisions=0 longest_silence=16.0s
stream ended after 24s; last token ...
the server, every 2 s:
stats changes=10104 subscribers=1 queued=0 heap_kib=991 goroutines=13
stats changes=13193 subscribers=2 queued=0 heap_kib=1269 goroutines=17
stats changes=13193 subscribers=2 queued=0 heap_kib=1130 goroutines=17
stats changes=13193 subscribers=2 queued=0 heap_kib=1286 goroutines=21
stats changes=13193 subscribers=2 queued=0 heap_kib=1225 goroutines=18
stats changes=13193 subscribers=2 queued=0 heap_kib=1190 goroutines=18
stats changes=13193 subscribers=2 queued=0 heap_kib=1229 goroutines=15
stats changes=13193 subscribers=2 queued=0 heap_kib=1195 goroutines=15
stats changes=13193 subscribers=2 queued=0 heap_kib=1195 goroutines=15
stats changes=100100 subscribers=1 queued=0 heap_kib=1016 goroutines=13
stats changes=110101 subscribers=1 queued=0 heap_kib=1007 goroutines=13
```

The count stayed at 13193 until the stalled reader started reading again. The
healthy reader had cancelled by then, but leaving also needs the lock, so the
stats still showed two subscribers. Then the count rose to 100100 with one
subscriber, the stalled one, left. Lockstep gives every reader the pace
of the slowest one. A reader that stops reading stops the publisher, and with
it every other reader on the server.

#### unbounded

In `unbounded` each subscriber gets a queue with no limit. Nothing waits on
the publisher, so the healthy reader is never held up. The stalled reader's
queue grows by about 10000 changes on each stats line:

<!-- gate: output -->
```text
the healthy reader, which watched for 12 s:
received=60050 skipped_revisions=0 longest_silence=0.0s
stream ended after 12s
the reader that stopped for 16 s:
not reading for 16s
received=120099 skipped_revisions=0 longest_silence=16.0s
stream ended after 24s; last token ...
the server, every 2 s:
stats changes=10102 subscribers=1 queued=0 heap_kib=1017 goroutines=13
stats changes=20102 subscribers=2 queued=6898 heap_kib=1904 goroutines=17
stats changes=30100 subscribers=2 queued=16896 heap_kib=2607 goroutines=17
stats changes=40100 subscribers=2 queued=26896 heap_kib=3417 goroutines=17
stats changes=50100 subscribers=2 queued=36896 heap_kib=4698 goroutines=17
stats changes=60102 subscribers=2 queued=46898 heap_kib=5567 goroutines=17
stats changes=70101 subscribers=1 queued=56897 heap_kib=6425 goroutines=13
stats changes=80105 subscribers=1 queued=66901 heap_kib=6582 goroutines=13
stats changes=90105 subscribers=1 queued=76901 heap_kib=7866 goroutines=13
stats changes=100104 subscribers=1 queued=0 heap_kib=1045 goroutines=13
stats changes=110101 subscribers=1 queued=0 heap_kib=1037 goroutines=13
```

The queue reached 76901 changes, and the heap rose from 1017 KiB to 7866 KiB.
The one subscriber left from the line at 70101 is the stalled reader (the
healthy one has finished), and the queue is its queue. It returned to 0 on the
line at 100104, after the reader started reading again. Memory is the cost
of this mode. It grows with how long a reader stays stuck and how fast the
publisher writes, and nothing bounds it.

#### latest

In `latest` the server keeps at most one waiting change for each book. A newer
change for a book replaces the older one that is still waiting. The queue
stays small, one entry for each of at most 100 books, and the heap stays flat:

<!-- gate: output -->
```text
the healthy reader, which watched for 12 s:
received=47685 skipped_revisions=12364 longest_silence=0.0s
stream ended after 12s
the reader that stopped for 16 s:
not reading for 16s
received=33792 skipped_revisions=86309 longest_silence=16.0s
stream ended after 24s; last token ...
the server, every 2 s:
stats changes=10103 subscribers=1 queued=0 heap_kib=972 goroutines=13
stats changes=20104 subscribers=2 queued=99 heap_kib=1307 goroutines=17
stats changes=30102 subscribers=2 queued=99 heap_kib=1313 goroutines=17
stats changes=40104 subscribers=2 queued=99 heap_kib=1272 goroutines=17
stats changes=50104 subscribers=2 queued=99 heap_kib=1331 goroutines=17
stats changes=60103 subscribers=2 queued=99 heap_kib=1329 goroutines=17
stats changes=70105 subscribers=1 queued=99 heap_kib=1095 goroutines=13
stats changes=80102 subscribers=1 queued=99 heap_kib=1095 goroutines=13
stats changes=90104 subscribers=1 queued=99 heap_kib=1094 goroutines=13
stats changes=100100 subscribers=1 queued=0 heap_kib=1031 goroutines=13
stats changes=110101 subscribers=1 queued=0 heap_kib=1029 goroutines=13
```

The price is on the healthy reader. It skipped 12364 revisions, out of about
60000 changes it could have seen. The stalled reader skipped 86309. A reader
that falls behind a burst gets the newest revision of a book and never sees
the ones in between. Use `latest` only where the newest value is enough, for
example a dashboard that shows stock levels. Do not use it where every
revision counts.

Much of this comes from the shape of the feed: two changes to one book inside a
burst can be merged before a reader takes the first. A steadier feed would make
a healthy reader skip fewer; the lab does not measure that.

#### end

In `end` each queue is limited to 2000 waiting changes (`-queue`). When a
subscriber goes past that limit, the server drops its queue and ends its
stream with an error:

<!-- gate: output -->
```text
the healthy reader, which watched for 12 s:
received=60048 skipped_revisions=0 longest_silence=0.0s
stream ended after 12s
the reader that stopped for 16 s:
not reading for 16s
received=2199 skipped_revisions=0 longest_silence=16.0s
stream ended after 16s; last token ...
error: ResourceExhausted: subscriber too slow: resume to catch up
  reason=SLOW_CONSUMER map[resume_token:...]
the server, every 2 s:
stats changes=10102 subscribers=1 queued=0 heap_kib=1034 goroutines=13
stats changes=20102 subscribers=2 queued=0 heap_kib=1301 goroutines=17
stats changes=30105 subscribers=2 queued=0 heap_kib=1312 goroutines=17
stats changes=40105 subscribers=2 queued=0 heap_kib=1301 goroutines=17
stats changes=50100 subscribers=2 queued=0 heap_kib=1272 goroutines=17
stats changes=60103 subscribers=2 queued=0 heap_kib=1315 goroutines=17
stats changes=70101 subscribers=1 queued=0 heap_kib=1081 goroutines=13
stats changes=80104 subscribers=1 queued=0 heap_kib=1081 goroutines=13
stats changes=90100 subscribers=1 queued=0 heap_kib=1081 goroutines=13
```

The stalled reader got 2199 changes, then a `ResourceExhausted` error. The
error's reason is `SLOW_CONSUMER` and it carries a resume token. The healthy
reader lost nothing, `queued` stayed at 0 on every stats line and the heap
stayed near 1 MiB.

Read two things with care. First, the one subscriber left from the line at
70101 is the stalled reader: its queue is gone, but its handler is still
blocked in `Send`, and it can only return the error once the client reads
again. A blocked stream is bounded here by `MaxConnectionAge`, which this step
turned off. Second, the token helps only while the server still holds the
changes after it. This step ran with `-history 1000` at 5000 changes a second,
so do not expect this token to be honoured. The lab does not try it.

`end` is the only mode that tells the slow reader what happened. `latest`
drops revisions, which the reader can see only as gaps in the numbers.

#### Why the publisher waits at all

The stall reaches the server through HTTP/2 flow control. A sender may send
only as many data octets as the receiver's window allows. Each stream has a
window, and the connection has one more that all its streams share. Both start
at 65,535 octets, and the receiver returns credit with `WINDOW_UPDATE` frames
as it consumes data ([RFC 9113, section
5.2](https://www.rfc-editor.org/rfc/rfc9113.html#section-5.2)).

A change can therefore wait in three places.

- **In your queue**, until the handler sends it. gRPC does not bound this one.
  You do.
- **In gRPC's write quota**, a soft per-stream limit on data waiting for the
  transport writer
  ([flowcontrol.go](https://github.com/grpc/grpc-go/blob/v1.86.0/internal/transport/flowcontrol.go)).
  When it is used up, `Send` blocks.
- **Behind the windows.** A client that stops reading stops returning credit,
  and the data stays on the server.

grpc-go grows its windows from a bandwidth-delay estimate, up to 16 MiB, so a
stopped reader can absorb far more before the server notices. The lab's
stalled client uses the [static window
options](https://pkg.go.dev/google.golang.org/grpc#WithStaticStreamWindowSize),
which turn the growth off and make the effect show quickly.

#### Why latest deletes and appends

A `latest` queue holds one waiting change for each book. When a newer change
for a book arrives, the older entry is removed and the new one is appended to
the end of the queue. Replacing the entry in place looks simpler, and it is
wrong.

A resume token is a position in the change log. Suppose change A for book 1
is waiting, then change B for book 2, then change C for book 1. If C replaces
A in place, the queue holds C ahead of B. A reader that receives C and then
loses its connection has a token past B. A resume from that token skips B,
and the reader never learns it missed a change.

Deleting A and appending C keeps the queue in log order: B, then C. A token
then always means the same place, and no change waits behind a newer one.

The code, from `store.go`:

```go
		if i := slices.IndexFunc(sub.queue, func(q Change) bool { return q.Book == c.Book }); i >= 0 {
			sub.queue = slices.Delete(sub.queue, i, i+1)
			s.queued.Add(-1)
		}
```

The same lock is the second part of the rule. A subscriber joins and takes
its backlog under the mutex that the publisher uses to add changes. The
subscribe and the backlog are one step, so a change cannot land between them
and be missed.

### Step 12: shutting down with streams that never end

Predict how long the server takes to exit after SIGTERM when a watch is open.
The watch in both runs is `ctl -for 15s -summary watch`, started 2 s before
the signal.

The first run is a server with `-drain=false -stop-timeout 0`, so it calls
`GracefulStop` alone and waits with no limit:

```bash
kill -TERM $SERVER; sleep 5
kill -0 $SERVER && echo "still running 5 s after SIGTERM"
```

<!-- gate: output -->
```text
still running 5 s after SIGTERM
```

<!-- gate: output -->
```text
received=9 skipped_revisions=0 longest_silence=13.2s
stream ended after 15s
```

The log shows when it actually stopped:

```bash
grep -E 'shutting down|stopped' "$LOG"
```

<!-- gate: output -->
```text
22:01:35.364858 shutting down
22:01:48.364986 stopped
```

It stopped 13 s after it began shutting down, which is when the client's 15 s
watch ran out. `GracefulStop` stops the listener and waits for every RPC to
finish
([GracefulStop](https://pkg.go.dev/google.golang.org/grpc#Server.GracefulStop)).
A watch does not finish on its own, so the client decided when the server
exited.

The second run uses the default, drain:

```bash
kill -TERM $SERVER; wait $SERVER; echo "exit=$?"
grep -E 'shutting down|stopped' "$LOG"
```

<!-- gate: output -->
```text
exit=0
22:01:50.588010 shutting down
22:01:50.588458 stopped
```

The two log lines are 0.4 ms apart. The client's watch ended with an error it
can act on:

<!-- gate: output -->
```text
received=9 skipped_revisions=0 longest_silence=0.5s
stream ended after 2s
error: Unavailable: server is shutting down: reconnect and resume
```

With drain, the server marks its health check `NOT_SERVING`, ends each open
watch with `Unavailable` and a message to reconnect and resume, and calls
`GracefulStop`. If that takes longer than `-stop-timeout` (10 s by default), it
calls `Stop`, which closes what is left.

Every goroutine the server starts is joined before the process returns. The
module's tests check for leaks with
[goleak](https://pkg.go.dev/go.uber.org/goleak), and its drain test runs under
`testing/synctest`, generally available since
[Go 1.25](https://go.dev/doc/go1.25), so that time in it is fake.

The missing join is a mistake of its own. In goqueue, a public project of this
guide's author, `Stop` returned while goroutines still ran, so a caller could
exit with work in flight. The fix joins the goroutines through a task group.
Compare the code before the fix and after it:

- [before](https://github.com/abd-ulbasit/goqueue/blob/38b73a8f92e85b413772eb837e6d39704ab14d57/internal/cluster/controller_elector.go#L428)
- [after](https://github.com/abd-ulbasit/goqueue/blob/df7efbd213fc79802099a5841ac594e879701e4d/internal/cluster/taskgroup.go#L52-L86)

Deadlines and cancellation are the client's side of ending well. `ctl` sets a
deadline on `GetStock` (`-timeout`), and a watch ends when its context does.
A deadline frees the caller. It frees the server only where the server checks
the context: in the lockstep run of step 11, a handler waiting for a lock
could not be interrupted.

### Step 13: keepalive and its enforcement

A keepalive ping tells the other side that a connection is still alive. It
also costs the server a little, so the server limits how often a client may
ping. Predict what happens to a watch on a quiet stream when a client pings
every 10 s. Does the stream survive 60 s?

The client runs `ctl -for 60s -ping 10s -summary watch` against two servers
with no feed, one on port 7443 and one on port 7453.

The answer depends on the server's enforcement policy. The client's minimum
ping interval is 10 s: grpc-go clamps a smaller keepalive time up to 10 s
([grpc.WithKeepaliveParams](https://pkg.go.dev/google.golang.org/grpc#WithKeepaliveParams)).
A 10 s ping is therefore allowed by the client. The server is the one that
decides whether it is too frequent. Its default `MinTime` is 5 minutes, and it
does not permit pings without an active stream by default ([gRPC keepalive
guide](https://github.com/grpc/grpc/blob/master/doc/keepalive.md)).

The first server keeps the default, `-ping-min-time 5m`. The second has
`-ping-min-time 5s`:

<!-- gate: output -->
```text
-ping-min-time 5m:
2026/12/23 22:02:21 ERROR: [transport] Client received GoAway with error code ENHANCE_YOUR_CALM and debug data equal to ASCII "too_many_pings".
received=5 skipped_revisions=0 longest_silence=31.0s
stream ended after 31s
error: Unavailable: closing transport due to: connection error: desc = "error reading from server: EOF", received prior goaway: code: ENHANCE_YOUR_CALM, debug data: "too_many_pings"
-ping-min-time 5s:
received=5 skipped_revisions=0 longest_silence=60.0s
stream ended after 60s
```

The server sent GOAWAY with ENHANCE_YOUR_CALM and the debug text
`too_many_pings`. grpc-go copies the GOAWAY into the client's error: read past
`error reading from server: EOF` to `received prior goaway`. The stream lasted
about 31 s because the server tolerates two pings that come too soon and closes
the connection on the third, and the client pings every 10 s.

The second server allows a ping every 5 s, and the stream survives the full
60 s. The silence on the watch was 60.0 s with no change to report, and the
connection stayed up.

Set both sides on purpose. The client's ping interval must be at least 10 s,
and the server's minimum must be no longer than the interval the client uses.
A server that keeps the default 5 minutes will close connections for clients
that do their job.

### Step 14: errors are part of the contract, and resume

Every error the service returns is part of its interface. A client decides
what to do from the status code, and the reason in the error details tells it
which case it is in
([status codes](https://grpc.io/docs/guides/status-codes/)).

| Code | Used for | Shown in |
|---|---|---|
| `InvalidArgument` | A resume token that is not well formed | step 14 |
| `NotFound` | A book the server does not hold | not run |
| `PermissionDenied` | An identity the policy refuses | steps 7, 8 |
| `Unauthenticated` | No single URI SAN to take an identity from | step 7 |
| `ResourceExhausted` | A queue over its limit, reason `SLOW_CONSUMER` | step 11 |
| `OutOfRange` | A token the log cannot serve, reason `TOKEN_EXPIRED` | step 14 |
| `Unavailable` | Maximum stream age, and drain on shutdown | steps 10, 12 |

Two details are worth reading closely. The ErrorInfo reason is what a client
branches on. SLOW_CONSUMER carries a resume token, so a reader can ask for the
changes it missed. TOKEN_EXPIRED carries no extra metadata. The client has to
watch again without a token.

Retries are narrow on purpose. Only `GetStock` is retried, and the retry
policy is set in the client's service config ([gRPC client
retries](https://github.com/grpc/proposal/blob/master/A6-client-retries.md)).
A watch is not retried as a call. It is resumed, and the client passes the
last token it processed. That is the only token a client should send, because
a token for a change the client never handled would skip that change.

The server here keeps a change log (`-log`). The client watches three books,
and the first watch prints each token:

```bash
ctl -for 2s -tokens watch book-001 book-002 book-003 | tee "$work/first.out"
TOKEN=$(sed -n 's/.*last token //p' "$work/first.out")
```

<!-- gate: output -->
```text
book-001 quantity=21 IN_STOCK revision=1 token=
book-002 quantity=22 IN_STOCK revision=1 token=
book-003 quantity=23 IN_STOCK revision=1 token=AVZNz1ukWjfmAAAAAAAAAAU
book-003 quantity=8 LOW_STOCK revision=2 token=AVZNz1ukWjfmAAAAAAAAAAY
book-002 quantity=32 IN_STOCK revision=2 token=AVZNz1ukWjfmAAAAAAAAAAc
book-002 quantity=23 IN_STOCK revision=3 token=AVZNz1ukWjfmAAAAAAAAAAk
stream ended after 2s; last token AVZNz1ukWjfmAAAAAAAAAAk
```

The lab then restarts the server on the same log, waits 3 s, and resumes. The
server replays the changes after the token and then carries on live:

```bash
ctl -resume "$TOKEN" -for 1s watch book-001 book-002 book-003
```

<!-- gate: output -->
```text
book-001 quantity=42 IN_STOCK revision=2
book-003 quantity=31 IN_STOCK revision=3
book-002 quantity=25 IN_STOCK revision=4
book-001 quantity=38 IN_STOCK revision=3
book-003 quantity=25 IN_STOCK revision=4
book-001 quantity=11 IN_STOCK revision=4
book-001 quantity=10 LOW_STOCK revision=5
stream ended after 1s; last token AVZNz1ukWjfmAAAAAAAAABE
```

Each book continues at its next revision, with no gap across the restart.

A token is the log's epoch and a sequence number. It is not a secret, and it
does not grant anything. The server checks the caller's identity and policy
again on every resume, so a token alone opens nothing. Two bad tokens show the
two refusals. The first comes from the old log, sent to a server that started
with a new one. That server's feed runs for 2 s first, so the new log is
already past the token's position and only the epoch tells the two logs apart.
The second is not a token at all:

```bash
grep '^stats' "$LOG" | tail -1
ctl -resume "$TOKEN" -for 1s watch book-001
ctl -resume garbage -for 1s watch book-001
```

<!-- gate: output -->
```text
stats changes=105 subscribers=0 queued=0 heap_kib=618 goroutines=9
error: OutOfRange: the server no longer has the changes after this token: watch again without a token
  reason=TOKEN_EXPIRED map[]
error: InvalidArgument: malformed resume token
```

After `TOKEN_EXPIRED` the client watches again without a token and takes the
current state. A malformed token is a bug in the client, not a condition to
retry.

History is bounded on purpose in memory, so an old token in the end points at
changes the server has dropped. `-history` is 10,000 by default, and the server
holds at most twice that. A resume copies its whole backlog into memory for
that one stream, outside `-queue`, so the history is also the bound on a
resume. The `-log` file is not trimmed here; a real service must compact or
rotate it. The log is also written without fsync. Treat it as a cache
of the recent past: a client that needs full history must keep its own.

### Step 16: on Kubernetes, certificates from a Secret

The last step runs the service on kind, from the module's `Dockerfile`, in a
namespace at the `restricted` level. The hardening fields are those of
[the baseline](../01-core-workloads/01-pods.md#baseline). Neither workload
calls the Kubernetes API, so neither mounts a token. A
[default-deny NetworkPolicy](../02-networking/06-network-policies.md) blocks
everything but the watcher's path to the server and to DNS. The step does not
test that a blocked connection fails.

This is `app.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p20-04-stock
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: stockwatch, namespace: p20-04-stock}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: storefront, namespace: p20-04-stock}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p20-04-stock}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: storefront-to-stockwatch, namespace: p20-04-stock}
spec:
  podSelector: {matchLabels: {app: stockwatch}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: storefront}}}]
      ports: [{port: 7443}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: storefront-egress, namespace: p20-04-stock}
spec:
  podSelector: {matchLabels: {app: storefront}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: stockwatch}}}]
      ports: [{port: 7443}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
apiVersion: v1
kind: Service
metadata: {name: stockwatch, namespace: p20-04-stock}
spec:
  selector: {app: stockwatch}
  ports: [{name: grpc, port: 7443}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: stockwatch, namespace: p20-04-stock}
spec:
  replicas: 1
  selector: {matchLabels: {app: stockwatch}}
  template:
    metadata: {labels: {app: stockwatch}}
    spec:
      serviceAccountName: stockwatch
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: stockwatch
          image: p20-04-stockwatch:lab
          imagePullPolicy: Never
          args: [-listen=0.0.0.0:7443, -health=0.0.0.0:7444, -certs=/certs, -policy=/etc/stockwatch/policy.json, -max-stream-age=10m]
          ports: [{containerPort: 7443}, {containerPort: 7444}]
          readinessProbe: {grpc: {port: 7444}}
          livenessProbe: {grpc: {port: 7444}, periodSeconds: 20}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: certs, mountPath: /certs, readOnly: true}
            - {name: policy, mountPath: /etc/stockwatch, readOnly: true}
      volumes:
        - name: certs
          secret: {secretName: stockwatch-tls, defaultMode: 0440}
        - name: policy
          configMap: {name: stockwatch-policy}
```

This is `watcher.yaml`, applied after the server is ready:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: storefront, namespace: p20-04-stock}
spec:
  replicas: 1
  selector: {matchLabels: {app: storefront}}
  template:
    metadata: {labels: {app: storefront}}
    spec:
      serviceAccountName: storefront
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: watcher
          image: p20-04-stockwatch:lab
          imagePullPolicy: Never
          command: [/usr/local/bin/stockctl]
          args: [-addr=stockwatch:7443, -certs=/certs, -for=1h, watch]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: certs, mountPath: /certs, readOnly: true}
      volumes:
        - name: certs
          secret: {secretName: storefront-tls, defaultMode: 0440}
```

Both Secrets are mounted as whole directories, read-only, with mode 0440, and
`fsGroup` lets the non-root process read them. The `secret` helper in the
script builds each one from files in `$C`:

```bash
secret() { # secret NAME FILE...
  local name=$1; shift
  local args=() f
  for f in "$@"; do args+=("--from-file=${f%%=*}=$C/${f#*=}"); done
  kubectl -n "$NS" create secret generic "$name" "${args[@]}" --dry-run=client -o yaml | kubectl apply -f -
}
```

The script creates the namespace first, then the rest. `$NS` is
`p20-04-stock`.

```bash
secret stockwatch-tls server.crt=server.crt server.key=server.key ca.crt=ca.crt
secret storefront-tls storefront.crt=storefront.crt storefront.key=storefront.key ca.crt=ca.crt
kubectl -n $NS create configmap stockwatch-policy --from-file=policy.json
kubectl apply -f "$work/app.yaml"
kubectl -n $NS rollout status deploy/stockwatch --timeout=120s
kubectl apply -f "$work/watcher.yaml"
kubectl -n $NS rollout status deploy/storefront --timeout=120s
sleep 8; kubectl -n $NS logs deploy/storefront --tail=3
```

<!-- gate: output -->
```text
secret/stockwatch-tls created
secret/storefront-tls created
configmap/stockwatch-policy created
namespace/p20-04-stock unchanged
serviceaccount/stockwatch created
serviceaccount/storefront created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/storefront-to-stockwatch created
networkpolicy.networking.k8s.io/storefront-egress created
service/stockwatch created
deployment.apps/stockwatch created
Waiting for deployment "stockwatch" rollout to finish: 0 of 1 updated replicas are available...
deployment "stockwatch" successfully rolled out
deployment.apps/storefront created
Waiting for deployment "storefront" rollout to finish: 0 of 1 updated replicas are available...
deployment "storefront" successfully rolled out
book-002 quantity=26 IN_STOCK revision=6
book-001 quantity=42 IN_STOCK revision=7
book-004 quantity=17 IN_STOCK revision=6
```

Now the hard part. The certificate in the Secret is about to change. Predict
how long it takes for the server to present the new one, and whether the
server's Pods restart when it does.

The lab reads the served certificate through a port-forward on port 17443,
with `served_serial`, which connects with `openssl s_client` and prints the
serial number. It then replaces the Secret and polls:

```bash
OLD=$(served_serial 17443); echo "$OLD"
secret stockwatch-tls server.crt=server-next.crt server.key=server-next.key ca.crt=ca.crt
T=$SECONDS; while [ "$(served_serial 17443)" = "$OLD" ] && [ $((SECONDS-T)) -lt 240 ]; do sleep 3; done
served_serial 17443; echo "served after $((SECONDS-T)) s"
kubectl -n $NS get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount
kubectl -n $NS logs deploy/storefront --since=5s | tail -2
```

<!-- gate: output -->
```text
serial=337D22003491D48C
secret/stockwatch-tls configured
serial=638C24AB20D744CF
served after 61 s
```

The new serial was served after 61 s. Neither Pod restarted:

<!-- gate: output -->
```text
NAME                          READY   RESTARTS
stockwatch-6f5bb998cf-lnjvk   true    0
storefront-59cbfbddd6-66927   true    0
```

The watcher has no reconnect loop and did not restart, and its log kept moving
after the change:

<!-- gate: output -->
```text
book-003 quantity=22 IN_STOCK revision=37
book-004 quantity=14 IN_STOCK revision=45
```

The watcher will restart in time: the server ends the stream after
`-max-stream-age=10m`, and this client exits when its stream ends. A real
watcher reconnects with its token, which is the exercise at the end. The lab's
certificates also expire after one hour.

The 61 s fits the delay that the Kubernetes Secret documentation describes: the
kubelet's sync period plus propagation through its cache. A mounted Secret
updates eventually, not at once
([Secrets](https://kubernetes.io/docs/concepts/configuration/secret/)). Plan
renewals with that delay in mind, and renew well before the old certificate
expires.

The same page warns about `subPath`. A file mounted with `subPath` gets no
updates at all. Both manifests above mount whole directories for that reason.
Do not add a `subPath` to pick out one file, because the server would keep
serving the old certificate until its Pod is replaced.

Writing certificates into a Secret by hand is for a lab.
[11.12](../11-advanced-production-patterns/12-pki-and-workload-identity.md)
covers issuing and renewing them with cert-manager, and
[11.11](../11-advanced-production-patterns/11-secret-delivery-patterns.md)
covers how secrets reach workloads.

## How it works under the hood

### Tags, wire types, and why a reused number decodes silently

A protobuf message on the wire is a list of fields. Each field starts with a
tag. The tag is `(field_number << 3) | wire_type`, and the wire type says how
the bytes that follow are laid out. The encoding guide lists six wire types.
The ones you meet most are 0 for varints, which covers `int32`, `int64`,
`uint32`, `uint64`, `bool` and `enum`, and 2 for length-delimited values such
as strings and nested messages. The field's name is not on the wire at all.

Source: [Protocol Buffers
encoding](https://protobuf.dev/programming-guides/encoding/)

That has a direct consequence. A decoder does not know that a field was called
`quantity` yesterday and `reorder_level` today. It reads the number and the
wire type, and it hands the bytes to whatever field carries that number now.
If the new field has the same wire type, the decoder accepts the bytes
without an error. The value is simply read into a field with a different
meaning. Nothing fails, nothing logs, and the data is wrong.

This is why the proto3 guide says a used field number must not be reused. A
field you remove should have its number and its name listed in `reserved`.
([Protocol Buffers proto3](https://protobuf.dev/programming-guides/proto3/))

The contract check reflects the same split. The `WIRE` category of
`buf breaking` checks field numbers, wire-compatible types and RPC signatures.
It does not ask what a number means. `WIRE` is not enough even when every
client is binary: it passed the change that gave the binary client a wrong
value. Use `WIRE_JSON` at least.
([buf breaking rules](https://buf.build/docs/breaking/))

### TLS 1.3 reports a bad client certificate on the first read

In TLS 1.3 the client sends its own certificate and its Finished message. As
soon as it has sent Finished, the client treats the handshake as complete.
The server checks the client certificate when it reads that message. If the
check fails, the server sends an alert and closes the connection. The client
has already moved on, so the failure shows up on the client's first read,
not when the connection is dialed. The flow is described in
[RFC 8446](https://www.rfc-editor.org/rfc/rfc8446).

So a client that reports a failure on its first read has often been refused
by the server's certificate check, not by a network fault. Look at the TLS
alert before you change the network.

## Production notes

**A real CA, and renewal that runs by itself.** The CA in this lab is for the
lab. In production the certificates come from a CA your platform runs or buys,
and renewal happens before expiry, with no restart. The PKI chapter covers
both in
[11.12](../11-advanced-production-patterns/12-pki-and-workload-identity.md).

**A mesh is the other way to do this.** A service mesh can run mutual TLS in a
proxy next to each Pod. The program then speaks plaintext to its proxy and
does not see the certificate. That is simpler to run, but your program then
depends on what the proxy tells it about the caller. If your code must verify
the caller itself, keep the certificate check in your program. The mesh
chapter is [11.04](../11-advanced-production-patterns/04-service-mesh.md).

**gRPC balances per connection, not per request.** A gRPC client keeps its
connection open and sends many RPCs over it. A Kubernetes Service that
balances per connection therefore sends all the streams of one client to one
Pod. Use a client-side balancer, or a proxy that understands HTTP/2 streams,
to spread them across Pods. The networking chapter is
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md).

**No revocation here, so keep lifetimes short.** This setup has no way to
revoke a certificate. A certificate stays valid until its end date, whatever
happens to the client. Keep the lifetime short and rely on renewal. Also end
long streams on purpose. The lab's server takes `-max-stream-age`: a watch ends
at that age or when the certificate ends, and the connection is closed about that
long after it opened, so the client has to make a new handshake. Until then a
unary call on the open connection still succeeds after expiry.

**Make the change history durable.** The server's change log has to survive a
crash. Without that, after a power loss the server gives old sequence numbers to
new changes, and a resume skips them with no error. Write each change
with fsync before you acknowledge it, or keep the history in a real database.
A database that you query and index is covered in
[20.03](03-postgresql-for-the-person-who-writes-the-queries.md).

**Limit streams per client.** One client can open many streams, and each one
holds memory on the server. `MaxConcurrentStreams` caps the streams on one
connection, not for one identity, because a client can open more connections.
The lab sets neither limit.

## Cited, not run

The lab did not run these. Do not read them as measured results.

- **Probes over TLS** (`GRPCContainerProbeTLS`, probe field `mode: TLS`) are
  alpha and off in 1.37, beta and on in 1.38 ([feature
  gates](https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/),
  [TLS
  probes](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/#grpc-probe-tls)).
- **Server keepalive pings** that detect a dead peer
  ([keepalive](https://github.com/grpc/grpc/blob/master/doc/keepalive.md)).
  Only client pings against the enforcement policy were run.
- **A JSON client built from the old schema** rejecting an unknown field
  ([ProtoJSON](https://protobuf.dev/programming-guides/json/)).
- **A retry that succeeds.** The refusals show "failed after 3 attempts", but
  no step shows the `GetStock` retry policy recovering ([client
  retries](https://github.com/grpc/proposal/blob/master/A6-client-retries.md)).
- **Protobuf editions** ([overview](https://protobuf.dev/editions/overview/)).
  The lab uses proto3.
- **A unary call on an open connection after its certificate expired** is
  covered by a module test that step 1 ran, not shown as lab output.
- **The lab on macOS or arm64.** The pins are in the script, but only
  linux/amd64 was run end to end.

## Quick Reference

The names below are the ones this chapter uses. Only the forms shown are the
secure ones. Do not use a looser form to make a check pass.

| Name | What it is for |
|---|---|
| `buf generate` | Generates the Go code from the protobuf contract. |
| `buf lint` | Checks the contract against the buf lint rules. |
| `buf breaking --against` | Compares the contract with the released one. |
| `check-generated.sh` | Checks that `gen/` is what the contract produces. |
| `-max-stream-age` | Longest life of a stream; a connection gets this long again as grace. |
| `-drain`, `-stop-timeout` | End open streams, then stop, within a limit. |
| `labca` | The lab's certificate authority, for lab certificates only. |
| `stockwatch` | The streaming server. It requires a client certificate. |
| `stockctl` | The watch client. It presents a client certificate. |

The breaking check from the lab, against the released contract, where `$work`
holds the lab's copy of it:

```bash
(cd "$work/br-safe" && buf breaking --against "$work/released.binpb"); echo "new field: exit=$?"
```

Checklist before a release:

- [ ] No field number is reused. A removed number and name go in `reserved`.
- [ ] `buf breaking --against` runs with `WIRE_JSON` or `FILE`, not `WIRE`
      alone, before the release.
- [ ] `check-generated.sh` passes, so `gen/` matches the contract.
- [ ] The server requires and verifies a client certificate with
      `RequireAndVerifyClientCert`. Never `NoClientCert`.
- [ ] Identity comes from the URI SAN, and the policy denies by default.
- [ ] Server certificates and client certificates are short-lived and renewed
      before they expire.
- [ ] Reflection stays off unless `-reflection` is set.
- [ ] The change history is fsynced, or kept in a real database.
- [ ] The server shuts down with drain, not with a bare `GracefulStop`.

## Test your understanding

1. **The client certificate has `CN=storefront` and one URI SAN. Which one
   decides who the caller is?**

    <details><summary>Show answer</summary>

    The URI SAN decides identity. The Common Name is a display name in the
    certificate, and this chapter's policy does not read it for identity. An
    X.509-SVID carries exactly one URI SAN, and validators reject a certificate
    with more. Identity answers "who is this?". Authorization is the separate
    step that answers "what may they do?", and the policy denies anything that is
    not allowed.

    </details>

2. **A client's certificate expires while its watch is open. Does the stream
   end at the expiry time?**

    <details><summary>Show answer</summary>

    Not unless the server ends it. The certificate is checked at the handshake, so
    with no maximum age an open stream stays open after the certificate's end
    date. The stream ends when the client stops it or the server does. The next
    reconnect is the first point where the expired certificate is refused. With a
    maximum age set, this server ends the stream at the earlier of the age and the
    certificate's end.

    </details>

3. **`buf breaking` with the `WIRE` category passed the reused number. Why?**

    <details><summary>Show answer</summary>

    `WIRE` asks whether the old bytes still parse. Number 2 is still an `int32`, so
    they do. It does not ask whether number 2 still means the same thing. That is
    why the old binary client in step 4 printed the reorder level as the quantity.
    `WIRE_JSON` and `FILE` also compare the field's name, and the changed name
    gives the reuse away.

    </details>

4. **Why does the `latest` queue delete and append instead of replacing in
   place?**

    <details><summary>Show answer</summary>

    A resume token is a position in the log. Replacing in place puts a later change
    ahead of an earlier one, so a client cut off after it holds a token past a
    change it never received.

    </details>

5. **What does `GracefulStop` do, and why does a watch hold it up?**

    <details><summary>Show answer</summary>

    `GracefulStop` stops the server accepting new RPCs and then waits for every
    pending RPC to finish. A watch is an RPC that finishes only when the client
    stops it, so a bare `GracefulStop` can wait for as long as the client stays
    connected. Draining first tells open streams to end, with a status that tells
    the client to reconnect and resume. The server then stops.

    </details>

6. **The server answers a resume with `TOKEN_EXPIRED`. What does the client
   do?**

    <details><summary>Show answer</summary>

    The client watches again without a token. That gives it the current state, not
    the changes it missed. It is a signal to resync, not to retry the same token.

    </details>

7. **Why does an expired client certificate show up as an error on the first
   read, and not when the client dials?**

    <details><summary>Show answer</summary>

    In TLS 1.3 the client finishes its half of the handshake before the server has
    checked the client certificate. The server's refusal arrives afterwards, as an
    alert, and the client sees it on its first read.

    </details>

8. **What is the security difference between `RequireAndVerifyClientCert` and
   `NoClientCert`?**

    <details><summary>Show answer</summary>

    `RequireAndVerifyClientCert` refuses the connection unless the client presents
    a certificate that verifies against the CA. `NoClientCert` lets the connection
    through with no client identity at all, so every caller is anonymous, as in
    step 6. Only the first form is secure for this service.

    </details>

## Further reading

- Kasun Indrasiri and Danesh Kuruppu, *gRPC: Up and Running* (O'Reilly, 2020),
  chapter 6, "Secured gRPC":
  https://www.oreilly.com/library/view/grpc-up-and/9781492058328/ch06.html
- gRPC guides, including authentication and deadlines:
  https://grpc.io/docs/guides/
- Protocol Buffers, the proto3 language guide:
  https://protobuf.dev/programming-guides/proto3/
- Protocol Buffers, the encoding guide, for tags and wire types:
  https://protobuf.dev/programming-guides/encoding/
- RFC 9113, HTTP/2, for streams and flow control:
  https://www.rfc-editor.org/rfc/rfc9113.html
- RFC 8446, TLS 1.3, for the handshake and the order of the Finished message:
  https://www.rfc-editor.org/rfc/rfc8446

## Rebuild it

This is step 15 of the lab.

You get a one-page brief and the acceptance checks, and nothing else. There
is no walk-through. Write the watcher yourself, then run the check.

**The brief.** Write a watcher of your own. It takes two flags, `-addr` and
`-certs`. It watches the books the server publishes, and it reconnects by
itself when its stream breaks. It presents `storefront.crt` and
`storefront.key` from the `-certs` directory and trusts `ca.crt`. For each
change it prints one line to standard output with the book id and the revision
number, for example `book-001 7`, and nothing else. While the watcher runs, the
server is killed with SIGKILL and started again.

**The acceptance checks.**

- The check passes when no revision is missing across a SIGKILL and restart
  of the server.
- A revision printed twice is allowed. Duplicates are not a failure. A
  missing revision is.
- Do not change the server or the check. Change only your watcher.

**The starting point.** `rebuild/starter` is a watcher that compiles and runs.
It reconnects, but without the token it last received. The restarted server
publishes at once, so the changes made between the restart and the moment the
watcher is back are lost to it. Run the check on it from
the module directory:

```bash
rebuild/check.sh rebuild/starter 2>&1 | sed -E 's/had printed [0-9]+ lines/had printed N lines/'; echo "exit=${PIPESTATUS[0]}"
```

The starter fails. In this run it missed 194 changes:

<!-- gate: output -->
```text
the watcher had printed N lines when the server was killed
books watched across the restart: 5, changes missed: 194
FAIL
exit=1
```

The reference solution is in `rebuild/answer`. It is sealed, and this section
does not show it. The same check run against the reference passes in this
run:

<!-- gate: output -->
```text
the watcher had printed N lines when the server was killed
books watched across the restart: 5, changes missed: 0
PASS
exit=0
```

Run the same check on your own watcher, with `DIR` set to the directory that
holds your `main.go`:

```bash
rebuild/check.sh DIR
```

A pass prints `PASS` and exits 0. A miss prints `FAIL` and exits 1. Read the
line that says how many changes were missed before you change anything. Most
misses come from the resume logic, not from the TLS setup.

[svid]: https://github.com/spiffe/spiffe/blob/main/standards/X509-SVID.md
[proto3]: https://protobuf.dev/programming-guides/proto3/
[k138]: https://github.com/kubernetes/kubernetes/releases/tag/v1.38.0
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51447519478
[transcript]: ../examples/security-lab/evidence/20-04.txt
