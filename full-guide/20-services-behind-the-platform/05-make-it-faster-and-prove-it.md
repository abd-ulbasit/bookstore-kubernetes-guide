# Make it faster and prove it

> A slow path is a claim until it is measured. This chapter sets a target
> for one percentile, measures it the same way twice, finds the cause,
> changes one thing, and shows with enough runs that the change helped.

**Estimated time:** the recorded lab run took 868 seconds, plus reading

**Tier:** A (containers only, no cluster). Run it only against machines you
own.

**Prerequisites:**

- [Part 06 ch.03][c0603]: CPU and heap profiles, and how to read them
- [Part 06 ch.06][c0606]: load tests and coordinated omission
- [Part 19 ch.02][c1902]: throttling, pressure and cgroup counters
- [Part 05 ch.02][c0502]: the hardening fields and the `restricted` level
- a local Docker engine and `jq`; Linux with `sudo` for steps 12 to 14

**You'll know after this:**

- state a latency target as a percentile, an offered load and a budget
- explain why a closed-loop client hides a stall and an open-loop client
  does not
- tell a benchmark that measures the loop from one that measures the work
- find a cause with a profile or a trace before changing any code
- show a change helped with interleaved runs and their spread
- say which privileges observing a process from outside needs

<!-- tags: performance, profiling, benchmarks, load-testing, latency, perf, bpftrace, go, python, devsecops -->

## Why this exists

Performance work is where engineers most often fool themselves. A number on
a screen looks like evidence. A change that "made it faster" may have moved
the cost somewhere the benchmark cannot see, or the benchmark may have
measured nothing at all. The lab below shows that second trap on purpose.

Speed is also a security question. A handler that does unbounded work for
each request gives any caller a cheap denial of service. The lab's scoring
endpoint refuses a request for more than 1000 rows, and that limit is part of
its design.

The method is the same in every case: state a target, measure it, find the
cause, change one thing, and show with enough runs that the change helped.
This chapter owns that method. The tools are taught elsewhere, and this
chapter links to them. Collecting and reading profiles is in
[06.03][c0603], with the [pprof reading guide][c0603-pprof]. The load model
and coordinated omission are in [06.06][c0606]. Throttling and pressure are
in [19.02][c1902]. `strace`, `ss` and `tcpdump` are in [19.03][c1903]. Slow
SQL is in [20.03][c2003].

## Mental model

Five steps, in order. Each one leaves a number or a record you can check:

1. **Target.** One percentile, for one client, at one offered load, with a
   budget.
2. **Measure.** The same load on the same machine, repeated enough times to
   see the spread.
3. **Find the cause.** A profile, a trace or a count points at one place. A
   guess is not a cause.
4. **Change one thing.** A second change in the same comparison hides which
   one helped.
5. **Prove it.** Run the before and after code interleaved, and compare the
   spread of the runs, not one pair of numbers.

The most common error is skipping step 1. Without a target, any number is
acceptable, so no change is ever wrong and none is ever finished.

## Threats and controls

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Profiles and traces expose code paths and memory contents | pprof listens on `127.0.0.1` only, so only a process in the same network namespace can connect | [06.03, profiling exposure][c0603-exp] |
| `perf` and `bpftrace` see other processes on the host | Run them on a host you control, aimed at one target, and keep the output private | [perf security notes][perf-sec] |
| `CAP_SYS_PTRACE` lets a process trace other processes and read and write their memory | No container gets it by default. Step 16b shows the refusal without it | [capabilities(7)][caps] |
| Unbounded request work as a denial of service | The scoring endpoint caps a request at 1000 rows | [06.06][c0606] |

The profiler exposure is the one most often missed. A profile holds function
names, file paths and, for the heap, what the program allocates. That is
useful to an operator and to anyone else who reaches the port. The Linux perf
documentation says the same of performance data in general: it can expose
sensitive process data, so access to it is restricted by
[perf_event_paranoid][perf-sec].

## Diagrams

The loop has one direction and one check at the end. Step 5 sends you back
to step 1 when the target is still missed:

```text
  target ---> measure ---> find the cause ---> change one thing
    ^                                                  |
    |                                                  v
    +------- missed? <----- prove it, interleaved <----+
```

Step 2 below shows why the way you measure matters as much as the change.

## Hands-on: state a target, then measure

The lab is [`labs/20-05.sh`][lab]. Its code is in
[`examples/services/faster/`][code]. Run it from the repository root:

```bash
LAB_KEEP=1 bash full-guide/examples/security-lab/labs/20-05.sh
```

`LAB_KEEP=1` keeps the two images for [Rebuild it](#rebuild-it). The figures
below are from the [recorded run][run] on a GitHub Actions runner, and its
[transcript][transcript]. Your numbers will differ, and the method is the
part to keep. Each measured step starts with a question. Write your answer
down before you read the output.

### Lab header

- **Where:** a GitHub-hosted runner, Ubuntu 26.04.1 LTS, kernel
  7.0.0-1024-azure, 4 vCPU, about 16 GiB of memory, Docker 29.4.2. The
  transcript header speaks of a kind cluster of 0 nodes: no cluster was used.
- **What ran:** Go 1.27.5 and Python 3.15.3, from images pinned by digest.
  The Python service uses the standard library only.
- **Memory:** peak use was 382 MiB for the Go server, in the run with
  `GOMEMLIMIT=400MiB`, and 35 MiB for the scoring service. One snapshot of a
  load generator showed about 7 MiB. Build memory was not measured.
- **Disk:** the two images are 1.77 GB and 183 MB. The script asks for about
  4 GB.
- **Local engine only.** The script refuses a remote Docker engine.
- **Network.** The containers sit on an internal Docker network with no route
  out and no published port.

What did not work the first time, in rehearsals:

- **fsync speed varied.** In one rehearsal the one-lock capacity probe gave
  355 requests a second and later 4,524. The lock steps now add a fixed 2 ms
  commit wait, so the fault shows on every run.
- **A rate under capacity showed no symptom.** At 600 requests a second on a
  fast disk, the one-lock server had no queue and no tail. The lab now offers
  800 against the slowed commit.
- **Runner machines differ.** One rehearsal's runner reported a hardware cycle
  count, and the recording's runner reported none. Absolute times differ too,
  so compare runs within one recording.

### The helpers

The steps call a few functions defined in the script. Every container they
start runs with a numeric non-root user, no capabilities, no new privileges
and a read-only root file system, the container form of the
[baseline][baseline]:

```bash
HARD=(--user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp)
load() { docker run --rm --network "$NET" "${HARD[@]}" --cpus 1.5 --memory 512m "$IMG" load "$@"; }
inside() { docker run --rm --network container:p20-05-srv "${HARD[@]}" -v "$VOL":/data:ro "$IMG" "$@"; }
offline() { docker run --rm --network none "${HARD[@]}" --cpus 2 "$IMG" sh -c "$1"; }
```

`load` is the load client. `inside` joins the server's network namespace,
which is the only place its profiling listener can be reached from. `offline`
runs a shell with no network. Another helper, `serve`, restarts the Go server
with new flags, with 2 CPUs and 512 MiB, and keeps its journal on a volume.

### A target and a budget (step 1)

Step 1 proves the programs are sound before anything is timed. It runs the
tests and builds the two images. A number from broken code means nothing.

```bash
docker build -q -t p20-05-faster "$SRC" >/dev/null && echo "built p20-05-faster"
docker build -q -t p20-05-py "$SRC/py" >/dev/null && echo "built p20-05-py"
offline 'go version; faster.test -test.v -test.run "Unchanged|Oversells|Stall" 2>&1 | grep -E "^(=== RUN|--- |PASS|FAIL|ok)" | grep -v "=== RUN"'
```

The image build also runs `gofmt`, `go vet` and `go test -race`.

<!-- gate: output -->

```text
built p20-05-faster
built p20-05-py
go version go1.27.5 linux/amd64
--- PASS: TestReserveNeverOversells (0.00s)
--- PASS: TestOpenLoopSeesTheStall (1.20s)
--- PASS: TestSummaryUnchanged (0.00s)
PASS
```

The target has four parts, and the lab fixes each one.

- **Percentile.** p99: the latency that 99 requests in 100 beat. A p99 budget
  protects the slowest one in a hundred, which is the one a user remembers.
- **For whom.** A client that calls `GET /summary` on the server.
- **At what offered load.** 400 requests per second, sent on a fixed
  schedule whatever the server does. Offered load is the rate the client
  tries to send, not the rate it manages to get answered.
- **With a budget.** This chapter uses 50 ms at p99. That number is a
  choice made for the lab. It is not a measurement, and the runs below do not
  prove it is right for any real service. Set your own for yours.

Why not the mean? A mean is one number for a mixed group. In step 2 the open
client's mean is about 42 ms, its median about 1 ms and its p99 about 473 ms.
The mean suggests everything is a little slow. In fact most requests are
fast, and a small tail waits for half a second.

### Two clients, two different answers (step 2)

This stall is deliberate. The server stops for 500 ms every 3 s, so both
clients meet the same known fault. The lab runs two clients against
`GET /summary`. The closed client has 8 workers. The open client sends at
400 requests per second.

Predict first: what p99 will each client report?

```bash
for i in 1 2 3; do
  load -url "$SUMMARY" -c 8 -d 10s
  load -url "$SUMMARY" -rate 400 -d 10s
done
```

`SUMMARY` is the summary endpoint URL, and `load` is the load client built by
the lab. The output of the three rounds follows.

<!-- gate: output -->

```text
closed c=8     ok=52212 errors=0 rps=5220 ms: mean=1.5 p50=1.0 p99=5.3 p99.9=9.3 max=507.0
open rate=400  ok=4000 errors=0 rps=400 ms: mean=42.3 p50=1.2 p99=473.6 p99.9=499.2 max=501.3
closed c=8     ok=53356 errors=0 rps=5315 ms: mean=1.5 p50=1.0 p99=4.9 p99.9=7.7 max=505.5
open rate=400  ok=4000 errors=0 rps=400 ms: mean=41.5 p50=1.3 p99=472.0 p99.9=499.2 max=501.5
closed c=8     ok=56699 errors=0 rps=5423 ms: mean=1.5 p50=1.0 p99=5.0 p99.9=8.3 max=504.8
open rate=400  ok=4000 errors=0 rps=400 ms: mean=41.4 p50=1.1 p99=472.7 p99.9=498.7 max=504.2
```

Read the closed rows first. Their p99 stays between 4.9 and 5.3 ms in all
three rounds. The open rows show a p99 between 472.0 and 473.6 ms against a
500 ms stall. Both clients ran against the same server, so the difference
comes from the clients, not the server.

The closed client hides the stall. Each of its 8 workers waits for an answer
before it sends again. While the server is stopped, those 8 requests wait,
and no others are sent. The requests the client would have sent during the
500 ms were never sent, so they never enter the histogram. The client stops
measuring at exactly the moment the server is in trouble. This is
[coordinated omission][c0606]:
the client waits along with the server, and the requests it leaves out are
the ones that would have waited longest.

The open client does not wait. Requests are due on a fixed schedule, and the
latency clock starts at the due time, not at the send. A request that sits
behind the stall records the whole wait. The lab's `load.go` shows the two
clocks side by side. The closed loop starts its clock when it sends:

```go
		for w := range cfg.Workers {
			wg.Go(func() {
				for n := w; time.Since(start) < cfg.Duration && ctx.Err() == nil; n += cfg.Workers {
					one(n, time.Now())
				}
			})
		}
```

The open loop starts its clock at the due time, and it says why in a comment:

```go
		for n := 0; time.Duration(n)*interval < cfg.Duration && ctx.Err() == nil; n++ {
			// The latency clock starts when the request was due, not when it
			// was sent. A client that falls behind must not hide the delay.
			due := start.Add(time.Duration(n) * interval)
			time.Sleep(time.Until(due))
			select {
			case slots <- struct{}{}:
				wg.Go(func() {
					defer func() { <-slots }()
					one(n, due)
				})
			default:
				mu.Lock()
				res.Errors++
				mu.Unlock()
			}
		}
```

The open client caps requests in flight at `maxInFlight`, which is 5000. A
request that finds every slot busy is counted as an error, not dropped.

For your own tests, check whether a load tool starts its clock at the send or
at the due time. A closed-loop tool hides a stall for the reason above.

### Two benchmarks that measure nothing (step 3)

Each broken benchmark runs beside its repair, from
[`vacuous_test.go`][vacuous]. `BenchmarkBucketEmpty` calls a small function
and drops the result. `BenchmarkHandlerErrorPath` sends `?id=1` where the
handler wants `?customer=1`, and never reads the status.

Predict first: which of the four names will report a cost that does not
change with its input?

```bash
offline 'faster.test -test.run "^$" -test.bench "Bucket" -test.benchtime 300ms 2>&1 | grep ^Benchmark'
offline 'faster.test -test.run "^$" -test.bench "Handler" -test.benchtime 300ms 2>&1 | grep ^Benchmark'
```

<!-- gate: output -->

```text
BenchmarkBucketEmpty-2      1000000000           0.3389 ns/op
BenchmarkBucket-2           244392898            1.488 ns/op
BenchmarkHandlerErrorPath/orders=10-2             347389          1013 ns/op        1520 B/op         15 allocs/op
BenchmarkHandlerErrorPath/orders=1000-2           373826           956.3 ns/op      1520 B/op         15 allocs/op
BenchmarkHandler/orders=10-2                       36542          9803 ns/op        6483 B/op         17 allocs/op
BenchmarkHandler/orders=1000-2                       445        800093 ns/op      648206 B/op         22 allocs/op
```

The first pair is `BenchmarkBucketEmpty` at 0.3389 ns/op and `BenchmarkBucket`
at 1.488 ns/op. A figure near one clock cycle cannot be a real call that does
work. The empty benchmark measured the loop and nothing else.

The second pair is the error path. Its cost is flat: about 1013 ns for 10
orders and 956.3 ns for 1000 orders, with the same 1520 B and 15 allocations.
The real handler goes from 9803 ns at 10 orders to 800093 ns at 1000 orders.
A benchmark whose cost does not grow with its input is not measuring the
input. The error path rejects early, so the benchmark timed the rejection.

Three checks catch this kind of benchmark before anyone reads it as a result:

- **A figure near one clock cycle.** Anything below a few nanoseconds per
  operation deserves a second look.
- **No change as the input grows.** Run the benchmark at two sizes. If the
  cost is the same, the input is not reaching the code under test.
- **An unchecked status.** If the benchmark never reads the status or error
  it gets back, a fast failure looks the same as a fast success.

Go's `testing.B.Loop`, added in Go 1.24, is a better loop form than the old
`for i := 0; i < b.N; i++`. The condition must be written `b.Loop()`. The
first call resets the timer, and the arguments, results and assigned
variables in the body stay alive, so the compiler cannot delete the work.
Go 1.26 changed inlining here: `B.Loop` no longer stops the loop body from
being inlined. The
[testing package][b-loop] and the
[Go 1.26 release notes][go126] have the details. A
benchmark that uses `B.Loop` is not immune to the checks above. Read its
number anyway.

A public case shows the trap at full size. The author's proxy, sluice, had a
benchmark that reported 448,052 MB/s for a copy. That was the wrong figure.
`bytes.Reader` has a `WriteTo` method, and `io.Discard` has a `ReadFrom`
method. So `io.CopyBuffer` took the shortcut through those two methods and
never used its buffer. The benchmark timed the shortcut, not the buffer. The
fix is in
[commit 1704bfc][sluice-commit].
That commit adds a guard test,
[TestCopyBufferBenchmarkUsesTheBuffer][sluice-test],
named for the check it makes.

The fixed benchmark also reports allocations. It shows 32,840 B per copy with
no pool and 72 B per copy with a pool. Those two numbers compare no pool
against a pool inside the same fixed benchmark. They are not before and
after the change. Do not read them as a speedup. The 448,052 MB/s figure
is the one to forget.

### Cause one: allocations

The summary endpoint builds one JSON response per request from a customer's
orders. Measure what a request allocates and how much CPU the collector takes,
then make one change and show that the bytes did not change.

#### Where the allocations come from (steps 4 and 4b)

The lab sends 300 requests a second to the summary endpoint for ten seconds.

Predict first: which function will hold most of the bytes allocated, and what
share of CPU will go to the garbage collector? Write down both guesses.

```bash
load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
```

<!-- gate: output -->
```
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.1 p50=2.0 p99=5.0 p99.9=6.1 max=7.2
```

Every request succeeded. The p99 of 5.0 ms is the baseline here.

Next, `gc_report` reads the allocation profile (pprof's `alloc_space` sample,
bytes allocated since start) and the collector's counters.

```bash
gc_report "$a" "$b"
```

<!-- gate: output -->
```
gc_cycles=42 gc_cpu=0.68s go_code_cpu=4.62s gc_share=13% allocated=1.3GiB runtime_memory=81MiB
# ...
  892.21MB 63.92% 63.92%  1345.36MB 96.38%  github.com/bookstore-platform/faster.SummaryMaps
  329.51MB 23.60% 87.52%   329.51MB 23.60%  reflect.unsafe_New
  119.55MB  8.56% 96.08%   119.55MB  8.56%  bytes.Clone (inline)
   32.02MB  2.29% 98.38%    41.52MB  2.97%  github.com/bookstore-platform/faster.NewStore
    9.50MB  0.68% 99.06%     9.50MB  0.68%  fmt.Sprintf
# ...
         0     0% 99.06%   453.15MB 32.46%  encoding/json.Marshal (inline)
         0     0% 99.06%   453.15MB 32.46%  encoding/json/v2.Marshal
```

In the first line, `allocated=1.3GiB` is the total allocated during the run,
and `gc_share=13%` is the collector's share of the CPU time spent in the
collector and Go code. In the profile,
flat counts bytes allocated inside a function and cum adds the calls it makes.
`SummaryMaps` holds 63.92% flat and 96.38% cumulative. Most of the allocation
happens in the function this section changes.

The `encoding/json/v2` frames are expected. In Go 1.27, `encoding/json` is
backed by the v2 implementation ([release notes][go127]), so the profile shows
the v2 names.

The compiler can also say which values move to the heap. The image build runs
`go build -gcflags=-m` and saves the output. The lab counts the escape lines
for each file.

```bash
offline 'grep -E "summary_maps.go.*(escapes|moved)" /out/escapes.txt | head -8'
offline 'echo "heap lines: maps=$(grep -cE "summary_maps.go.*(escapes|moved)" /out/escapes.txt) structs=$(grep -cE "summary_structs.go.*(escapes|moved)" /out/escapes.txt)"'
```

<!-- gate: output -->
```
./summary_maps.go:9:25: []map[string]any{} escapes to heap
./summary_maps.go:12:28: []map[string]any{} escapes to heap
./summary_maps.go:15:40: map[string]any{...} escapes to heap
# ...
./summary_maps.go:19:35: map[string]any{...} escapes to heap
heap lines: maps=16 structs=5
```

The map version has 16 report lines that move a value to the heap, the struct
version 5. A line count is not an allocation count. The benchmark below is.

#### First the noise, then one change (steps 5 and 5b)

A comparison is only as good as the noise under it. Run one version against
itself first. If that A/A test differs by more than the change you expect,
the comparison cannot show it.

The lab's `bench` helper runs the test binary `faster.test` ten times per
implementation, interleaved, and passes both sets to
[benchstat][benchstat]. benchstat wants at least ten runs on an idle machine.
These runs came from a shared runner, which is not idle, so read the spread,
the p-value and the allocation counts. Claim the shape, not an exact speed.

The `-impl` flag picks the implementation inside one binary, so the two sides
differ only by that flag.

`summary_maps.go` is the old code. It builds each order and each line as a
`map[string]any`, then encodes the maps.

```go
package faster

import "encoding/json"

// SummaryMaps builds the response from maps. It is correct and easy to write.
// Every order and every line costs a map, and every number stored in a map[string]any
// is boxed: all of it is garbage as soon as the response is written.
func SummaryMaps(customer int, orders []Order) ([]byte, error) {
	out := []map[string]any{}
	grand := 0
	for _, o := range orders {
		lines := []map[string]any{}
		total := 0
		for _, l := range o.Lines {
			lines = append(lines, map[string]any{"sku": l.SKU, "qty": l.Qty, "cents": l.Cents})
			total += l.Qty * l.Cents
		}
		grand += total
		out = append(out, map[string]any{"id": o.ID, "lines": lines, "total_cents": total})
	}
	return json.Marshal(map[string]any{"customer": customer, "orders": out, "total_cents": grand})
}
```

`summary_structs.go` is the one change. It uses typed structs in place of maps,
and it sizes the slices once.

```go
package faster

import "encoding/json"

// The fields are in alphabetical order of their JSON names, which is the order
// encoding/json writes map keys in. That keeps the bytes identical to
// SummaryMaps, and TestSummaryUnchanged holds it there.
type lineJSON struct {
	Cents int    `json:"cents"`
	Qty   int    `json:"qty"`
	SKU   string `json:"sku"`
}

type orderJSON struct {
	ID         int        `json:"id"`
	Lines      []lineJSON `json:"lines"`
	TotalCents int        `json:"total_cents"`
}

type summaryJSON struct {
	Customer   int         `json:"customer"`
	Orders     []orderJSON `json:"orders"`
	TotalCents int         `json:"total_cents"`
}

// SummaryStructs is the one change: typed values in place of maps. The slices
// are sized once, and all the lines of a response share one backing array.
func SummaryStructs(customer int, orders []Order) ([]byte, error) {
	n := 0
	for _, o := range orders {
		n += len(o.Lines)
	}
	all := make([]lineJSON, 0, n)
	res := summaryJSON{Customer: customer, Orders: make([]orderJSON, 0, len(orders))}
	for _, o := range orders {
		start, total := len(all), 0
		for _, l := range o.Lines {
			all = append(all, lineJSON{Cents: l.Cents, Qty: l.Qty, SKU: l.SKU})
			total += l.Qty * l.Cents
		}
		res.TotalCents += total
		res.Orders = append(res.Orders, orderJSON{ID: o.ID, Lines: all[start:len(all):len(all)], TotalCents: total})
	}
	return json.Marshal(res)
}
```

The two functions must return the same bytes, and `TestSummaryUnchanged`
checks it for several customers, one of which has no orders.

Predict first, before the A/A run: what does benchstat report when a version
is compared with itself?

```bash
bench structs structs first again
```

<!-- gate: output -->
```
file a: ns/op from 148871 to 159393 over 10 runs
file b: ns/op from 148664 to 151097 over 10 runs
# ...
          │    first    │             again             │
          │   sec/op    │   sec/op     vs base          │
Summary-2   149.7µ ± 1%   149.9µ ± 0%  ~ (p=0.971 n=10)

          │    first     │             again              │
          │     B/op     │     B/op      vs base          │
Summary-2   68.88Ki ± 0%   68.80Ki ± 0%  ~ (p=0.393 n=10)

          │   first    │             again              │
          │ allocs/op  │ allocs/op   vs base            │
Summary-2   5.000 ± 0%   5.000 ± 0%  ~ (p=1.000 n=10) ¹
¹ all samples are equal
```

The `~` means no statistically significant difference. The spread is 1% or
less, so that is the noise floor on this runner.

Now the change. Predict first: will time, bytes and allocations all differ?

```bash
bench maps structs maps structs
```

<!-- gate: output -->
```
file a: ns/op from 1020324 to 1043600 over 10 runs
file b: ns/op from 147649 to 151583 over 10 runs
# ...
          │     maps     │               structs               │
          │    sec/op    │   sec/op     vs base                │
Summary-2   1026.3µ ± 1%   149.7µ ± 1%  -85.41% (p=0.000 n=10)

          │     maps      │               structs                │
          │     B/op      │     B/op      vs base                │
Summary-2   456.82Ki ± 0%   68.79Ki ± 0%  -84.94% (p=0.000 n=10)

          │      maps      │              structs               │
          │   allocs/op    │ allocs/op   vs base                │
Summary-2   12029.000 ± 0%   5.000 ± 0%  -99.96% (p=0.000 n=10)
```

Time per operation drops from 1026.3 µs to 149.7 µs (-85.41%, p=0.000, ten
runs). Bytes drop by 84.94%, and allocations from 12029 to 5. Every spread is
1% or less, far below the difference. Claim the shape: the same response, built
with a fraction of the allocations. The exact speed-up belongs to this runner.

#### The same change under load (step 6)

A benchmark runs one call at a time. The lab runs both builds under the same
300 requests a second, three runs each, alternating.

Predict first: will the p99 move as much as the mean?

```bash
load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
gc_report "$a" "$b"
```

<!-- gate: output -->
```
run 1, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.1 p50=2.0 p99=5.2 p99.9=6.7 max=9.4
# ...
gc_cycles=43 gc_cpu=0.71s go_code_cpu=4.75s gc_share=13% allocated=1.3GiB runtime_memory=82MiB

run 1, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=2.9 max=3.5
# ...
gc_cycles=8 gc_cpu=0.13s go_code_cpu=1.41s gc_share=8% allocated=0.2GiB runtime_memory=78MiB

run 2, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.1 p50=2.0 p99=4.8 p99.9=6.3 max=6.6
# ...
gc_cycles=43 gc_cpu=0.68s go_code_cpu=4.68s gc_share=13% allocated=1.3GiB runtime_memory=81MiB

run 2, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=2.8 max=3.4
# ...
gc_cycles=7 gc_cpu=0.12s go_code_cpu=1.25s gc_share=9% allocated=0.2GiB runtime_memory=77MiB

run 3, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.1 p50=2.0 p99=4.7 p99.9=5.9 max=6.4
# ...
gc_cycles=42 gc_cpu=0.66s go_code_cpu=4.61s gc_share=13% allocated=1.3GiB runtime_memory=81MiB

run 3, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.1 p50=1.1 p99=1.6 p99.9=2.6 max=3.1
# ...
gc_cycles=7 gc_cpu=0.11s go_code_cpu=1.25s gc_share=8% allocated=0.2GiB runtime_memory=77MiB
```

In every pair the p99 is 4.7 to 5.2 ms for maps and 1.6 ms for structs. The
collector's share falls from 13% to 8 or 9%. Three runs do not pin an exact
p99, so read the gap, not the decimal.

#### GOGC and GOMEMLIMIT are a trade (step 7)

The collector's knobs look like a fix for the tail. They trade memory for
collector CPU and leave the allocations alone.

`GOGC` sets how far the heap may grow past the live data before the next
collection. The [GC guide][gcguide] gives the target heap as
live + (live + GC roots) * GOGC/100, so doubling GOGC doubles the heap
overhead and roughly halves the collector's CPU. `GOMEMLIMIT` is a soft limit
on the memory the runtime uses.

Predict first: which setting gives the lowest p99, and what does it cost?

The lab restarts the old maps code under each setting and offers the same 300
requests a second. Each row is one 10 second run, read from the transcript.

| Server setting | Runtime memory | GC share | p99 |
|---|---|---|---|
| `GOGC=50` | 61 MiB | 23% | 5.4 ms |
| `GOGC=100` (the default) | 82 MiB | 13% | 5.0 ms |
| `GOGC=400` | 198 MiB | 3% | 3.3 ms |
| `GOGC=off`, `GOMEMLIMIT=400MiB` | 380 MiB | 1% | 2.8 ms |
| `GOGC=off`, `GOMEMLIMIT=64MiB` | 61 MiB | 27% | 5.7 ms |
| `GOGC=off`, `GOMEMLIMIT=40MiB` | 45 MiB | 47% | 15.2 ms |

This is a trade, not a fix. A larger GOGC uses more memory and gives a shorter
tail. A tight limit keeps memory low and pays in collector CPU and in p99. At
40 MiB the p99 is 15.2 ms, against 5.0 ms at the default, and the collector
ran 593 cycles and took 47% of the CPU time spent in the collector and Go
code. The allocated total is 1.3 GiB in every
row, because each request still builds the same maps.

Two cautions from the [GC guide][gcguide]. `GOMEMLIMIT` is soft: the runtime
caps GC CPU at roughly 50% to limit thrashing, so memory can pass the limit.
And it advises against `GOGC=off` with a memory limit when the program shares
its limited memory with other programs.

The container bounds memory too. Limits and the pressure they create are in
[19.02][c1902], and Pod requests and limits are in [01.03][c0103]. Set
`GOMEMLIMIT` with the container's limit in view.

Keep the struct version. It cuts the allocations, and that cuts the collector's
work at every GOGC setting. Tune the collector after the allocations are fixed.

### Cause two: a lock held across the disk

The first cause was allocation. The second is a lock and what it covers.
These are the parts of `examples/services/faster/ledger.go` that set how
long the lock is held. The stock check is left out.

```go
// Reserve takes qty copies of sku and returns how many are left.
func (l *Ledger) Reserve(sku string, qty int) (int, error) {
	...
	mu := l.lock(sku)
	mu.Lock()
	left, err := l.take(stock, sku, qty)
	if l.mode == Global {
		defer mu.Unlock()
	} else {
		mu.Unlock()
	}
	if err != nil {
		return 0, err
	}
	if err := l.journal.Sync(); err != nil {
		l.broken.Store(true)
		return 0, fmt.Errorf("sync journal: %w", err)
	}
	return left, nil
}

// take runs under the lock of sku.
func (l *Ledger) take(stock *int, sku string, qty int) (int, error) {
	...
	if _, err := fmt.Fprintf(l.journal, "%s %d %d\n", sku, qty, *stock-qty); err != nil {
		l.broken.Store(true)
		return 0, fmt.Errorf("write journal: %w", err)
	}
	*stock -= qty
	return *stock, nil
}
```

In `global` mode, the default, `defer mu.Unlock()` runs after `Sync`. The
lock covers the write, the fsync and the wait for the disk, so every buyer
waits.

In `narrow` mode the lock is released after the write and before `Sync`.
That is safe for two reasons. The write happened under the lock, so the
journal's order matches the order of the stock. And `Sync` flushes the whole
file, so when it returns, your line and every earlier line are on disk. The
reply still waits for your own `Sync`. If a `Sync` fails, `broken` is set,
`Reserve` returns `errBroken`, and no sale is confirmed. After a failed
fsync a retry proves nothing, because the kernel may have dropped the data.

The commit wait is added in `cmd/server/main.go`:

```go
// slowCommit is a journal whose commits take at least delay longer. A local
// disk can answer in a fraction of a millisecond or in several, so the lab
// adds a fixed wait to get the same shape on every machine.
type slowCommit struct {
	*os.File
	delay time.Duration
}

func (s slowCommit) Sync() error {
	err := s.File.Sync()
	time.Sleep(s.delay)
	return err
}
```

The `-commit-delay` flag sets `delay`. Its help text says it is "deliberate:
add this to every journal sync, as a slower disk or a synchronous replica
would". The lab passes `-commit-delay 2ms`. The 2 ms is deliberate. It
stands in for a commit that goes further than a local disk, such as a
network volume or a replica that must confirm the write. Without it the lock
would not show in the numbers. It is not a production setting.

#### Slow, and the CPU is idle (step 8)

Predict first: the server has 2 CPUs and is offered 800 reservations a
second. If requests take seconds, how busy is the CPU?

Step 8 starts from the symptom: the reserve endpoint is slow while the
server is not busy. The lab samples the CPU and takes an 8 second profile
during an 800 a second load for 14 seconds. The server runs with
`-ledger global -commit-delay 2ms`, and `$RESERVE` is its reserve URL.

```bash
docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}' p20-05-srv
inside pprof -top -nodecount=8 /out/server 'http://127.0.0.1:6060/debug/pprof/profile?seconds=8' 2>/dev/null | grep -E -A10 "^Duration|^Showing"
load -url "$RESERVE" -method POST -rate 800 -d 14s
```

<!-- gate: output -->

```
p20-05-srv cpu=23.53% mem=84.39MiB / 512MiB
Duration: 8s, Total samples = 1440ms (18.00%)
Showing nodes accounting for 910ms, 63.19% of 1440ms total
Showing top 8 nodes out of 254
      flat  flat%   sum%        cum   cum%
     670ms 46.53% 46.53%      670ms 46.53%  internal/runtime/syscall/linux.Syscall6
# ...
open rate=800  ok=5543 errors=5657 rps=231 ms: mean=5109.5 p50=5068.1 p99=9920.9 p99.9=9992.1 max=9999.4
```

The CPU is not the limit. `docker stats` shows 23.53%, where 100% is one CPU
and the container may use two. The profile holds 1.44 s of samples from 8 s,
and 46.53% of them are in the system call wrapper `Syscall6`. The requests
wait for something other than the CPU.

The load line needs care. The client counts an error for a request that
passes its 10 second timeout, or that falls due while 5,000 are already in
flight (`maxInFlight` in `load.go`). The output does not say which happened.
The `rps` figure includes the drain after the 14 seconds, so it reads lower
than the rate offered.

#### Where the goroutines wait (steps 9 and 10)

Predict first: which line of `Reserve` will each profile name?

A CPU profile counts running code, and a goroutine blocked on a mutex uses
no CPU. The mutex and block profiles count the waiting instead. The profiles
in [chapter 06.03][c0603] did not turn on either. The lab's server sets the
mutex fraction to 1 and the block rate to one sample per 10 microseconds. A
fraction of 1 records every contended lock, which is a lab setting. A
service with real traffic should sample at a lower rate. The [runtime
documentation][rt-mutex] explains the rate.

Step 9 runs the 800 per second load for 8 seconds and prints the top of each
profile:

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
contention mutex
contention block
```

`contention NAME` is a script helper. It runs `pprof -top` through `inside`
on `/debug/pprof/NAME`.

<!-- gate: output -->

```
contention mutex
contention block
open rate=800  ok=6398 errors=2 rps=360 ms: mean=5264.5 p50=5527.4 p99=9715.8 p99.9=9791.1 max=9817.6
Showing nodes accounting for 8.11hrs, 100% of 8.11hrs total
Dropped 102 nodes (cum <= 0.04hrs)
Showing top 6 nodes out of 8
      flat  flat%   sum%        cum   cum%
   8.11hrs   100%   100%    8.11hrs   100%  sync.(*Mutex).Unlock
         0     0%   100%    8.11hrs   100%  github.com/bookstore-platform/faster.(*Ledger).Reserve
# ...
Showing nodes accounting for 9.36hrs, 100% of 9.36hrs total
Dropped 19 nodes (cum <= 0.05hrs)
Showing top 6 nodes out of 8
      flat  flat%   sum%        cum   cum%
   9.36hrs   100%   100%    9.36hrs   100%  sync.(*Mutex).Lock (inline)
         0     0%   100%    9.36hrs   100%  github.com/bookstore-platform/faster.(*Ledger).Reserve
# ...
```

Both profiles point at `Ledger.Reserve`. The first is the mutex profile,
which records the holder at `Unlock`. The second is the block profile, which
records the waiters at `Lock`. The hours are not one request's wait. They add
up the waiting of every goroutine since the server started, so thousands
waiting in parallel produce a large number.

The flight recorder shows what happened around one slow request. Step 10
starts the server with `-flight 50ms`. The program keeps the last moments of
its execution trace in memory, and writes them out once, after the first
reservation that takes longer than 50 ms. The
[`runtime/trace` documentation][rt-trace] says it needs Go 1.25 or later and
that only one can be active at a time.

Predict first: in the system calls of that window, which one takes most time?

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
docker logs p20-05-srv 2>&1 | grep -E "trace written|flight"
inside sh -c 'ls -lh /data/flight.trace | awk "{print \$5, \$NF}"; trace -pprof=syscall /data/flight.trace >/tmp/syscall.pprof && pprof -top -nodecount=8 /tmp/syscall.pprof 2>/dev/null | grep -A12 "^Showing"; trace -pprof=sync /data/flight.trace >/tmp/sync.pprof && pprof -top -nodecount=8 /tmp/sync.pprof 2>/dev/null | grep -A12 "^Showing"'
```

<!-- gate: output -->

```
open rate=800  ok=6397 errors=3 rps=358 ms: mean=5273.7 p50=5521.3 p99=9775.7 p99.9=9852.0 max=9860.0
2026/12/23 21:28:26 a request took 50ms: trace written to /data/flight.trace
# ...
70K /data/flight.trace
Showing nodes accounting for 18684.42us, 99.43% of 18792us total
Dropped 51 nodes (cum <= 93.96us)
Showing top 8 nodes out of 76
      flat  flat%   sum%        cum   cum%
13824.70us 73.57% 73.57% 13824.70us 73.57%  syscall.Fsync
 2126.02us 11.31% 84.88%  2126.02us 11.31%  syscall.write
# ...
Showing nodes accounting for 1384.53ms, 100% of 1384.63ms total
Dropped 10 nodes (cum <= 6.92ms)
Showing top 8 nodes out of 11
      flat  flat%   sum%        cum   cum%
     802ms 57.92% 57.92%      802ms 57.92%  runtime.chanrecv1
  582.53ms 42.07%   100%   582.53ms 42.07%  sync.(*Mutex).Lock
# ...
```

The syscall view puts 73.57% of the window's system call time in
`syscall.Fsync`. The sync view shows 582.53 ms of blocking in
`sync.(*Mutex).Lock` under `Ledger.Reserve`, and 802 ms in `runtime.chanrecv1`,
whose callers this output does not name. The trace covers every goroutine in
the window, so these totals are sums and not the time of one request. A trace
file also holds stacks from the whole program, so treat it like a profile.

#### Hold it for less, then split it (steps 11 and 11b)

Predict first: which of the two changes below gives the larger gain at 800
requests a second?

Step 11 tests two changes. `narrow` releases the lock before the wait.
`sharded` splits the lock into 16, one per group of titles. Each is a value
of `-ledger`, and the lab restarts the server for each. The capacity runs
use a closed loop of 64 clients. The rounds use the open loop at 800 a
second for 10 seconds.

Closed-loop capacity, in requests per second, was 378 for `global`, 11234
for `narrow` and 5946 for `sharded`. At 800 offered, p99 in each of three
rounds:

| Mode | Round 1 | Round 2 | Round 3 | Errors per round |
|---|---|---|---|---|
| `global` | about 9.9 s | about 9.9 s | about 9.9 s | 1,654 to 1,742 |
| `narrow` | 4.1 ms | 4.2 ms | 69.0 ms | none |
| `sharded` | 4.1 ms | 4.1 ms | 4.2 ms | none |

Round 3 of `narrow` is the exception:

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 10s
```

<!-- gate: output -->

```
open rate=800  ok=8000 errors=0 rps=800 ms: mean=4.7 p50=3.3 p99=69.0 p99.9=124.3 max=130.9
```

The lab did not establish why that round's p99 was 69.0 ms, and this chapter
does not guess. Splitting the lock gained nothing at this load, and sharded
had the lower capacity, for a reason the lab did not establish. Keep
`narrow`, and do not keep the sharding, because it adds code with no
measured gain.

Step 11b restarts the server with `-ledger narrow` and runs step 9's load
again:

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
contention mutex
```

<!-- gate: output -->

```
contention mutex
open rate=800  ok=6400 errors=0 rps=800 ms: mean=3.3 p50=3.3 p99=4.1 p99.9=4.9 max=6.5
Showing nodes accounting for 911.04us, 100% of 911.04us total
Dropped 18 nodes (cum <= 4.55us)
Showing top 6 nodes out of 89
      flat  flat%   sum%        cum   cum%
  504.43us 55.37% 55.37%   504.43us 55.37%  runtime.unlock (inline)
  406.61us 44.63%   100%   406.61us 44.63%  sync.(*Mutex).Unlock (inline)
```

Step 9's mutex profile totalled `8.11hrs`, and this one totals `911.04us`.
The lock is no longer a large cause of waiting. The same load now ends with
no errors and a p99 of 4.1 ms.

#### The host first (step 12)

Steps 12 to 14 look at the host from outside the container. Before any
profiler, ask whether the machine itself is short of something.

Predict first: under the one-lock load, which of CPU, memory and disk shows
pressure?

Step 12 reads the run queue, memory and pressure on the Linux host that runs
the container:

```bash
nproc; uptime
vmstat 1 4
free -m
grep . /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory
```

<!-- gate: output -->

```
4
 21:32:07 up 16 min,  0 users,  load average: 1.13, 1.35, 0.93
procs -----------memory---------- ---swap-- -----io---- -system-- -------cpu-------
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st gu
 9  1      0 10596760 144820 4667416    0    0   985  9475 11578   50 12  5 81  2  0  0
# ...
Mem:           15982        1433       10242          50        4702       14548
Swap:           3071           0        3071
/proc/pressure/cpu:some avg10=7.08 avg60=4.64 avg300=4.87 total=54256312
/proc/pressure/cpu:full avg10=0.00 avg60=0.00 avg300=0.00 total=0
/proc/pressure/io:some avg10=3.75 avg60=4.45 avg300=4.26 total=42760519
/proc/pressure/io:full avg10=3.04 avg60=3.71 avg300=3.41 total=37363929
/proc/pressure/memory:some avg10=0.00 avg60=0.00 avg300=0.00 total=3
/proc/pressure/memory:full avg10=0.00 avg60=0.00 avg300=0.00 total=3
```

Memory was not short: 10242 MiB free and no swap in use. The run queue reached
9 at the first sample. Both `some` and `full` for I/O are above zero, so tasks
waited on I/O. CPU `some` averages 7.08 over ten seconds, and CPU was 60 to 81
percent idle in the `vmstat` rows. Read these before a profiler, because they
show whether the host is the limit. [Chapter 19.02][c1902] explains the files.

#### One CPU profile with perf (steps 13 to 13c)

Predict first: in a CPU profile of the summary endpoint, will the handler's
own function be at the top of the flat list?

Step 13 changes target: it profiles the summary endpoint, with `-summary
maps`, because the reservation path gives a CPU profiler little to see. It
checks the tool and the kernel's `perf_event_paranoid` setting, then
counts cycles, instructions and task clock for two seconds:

```bash
perf --version; cat /proc/sys/kernel/perf_event_paranoid
ls /sys/bus/event_source/devices/ | tr '\n' ' '; echo
sudo perf stat -e cycles,instructions,task-clock -p "$(hostpid)" -- sleep 2 2>&1 | grep -E "cycles|instructions|task-clock"
```

<!-- gate: output -->

```
perf version 7.0.14
4
breakpoint kprobe msr power software tracepoint uprobe 
   <not supported>      cycles                                                                
   <not supported>      instructions                                                          
           1062.96 msec task-clock                                                            
```

The runner has no hardware counters, so `cycles` and `instructions` are not
supported, and the profile below samples the software event `cpu-clock`. The
[perf security notes][perf-sec] describe what `perf_event_paranoid`
controls.

Without privilege the kernel refuses. Step 13b shows that on purpose. The
first two lines of the warning concern build IDs, so they are skipped.

```bash
perf record -e cpu-clock -p "$(hostpid)" -o "$work/refused.data" -- sleep 1 2>&1 | head -8
```

<!-- gate: output -->

```
# ...
Error:
Failure to open event 'cpu-clock:u' on PMU 'software' which will be removed.
# ...
without CAP_PERFMON, CAP_SYS_PTRACE or CAP_SYS_ADMIN Linux capability.
```

The next profile uses `sudo` on the host:

```bash
sudo perf record -e cpu-clock -F 99 -g -p "$(hostpid)" -o "$work/perf.data" -- sleep 8 2>&1 | tail -2
sudo perf report -i "$work/perf.data" --no-children -g none --sort sym 2>/dev/null | grep -v "^#" | grep . | head -12
```

<!-- gate: output -->

```
# ...
    10.10%  [.] runtime.tryDeferToSpanScan
# ...
     2.22%  [.] reflect.Value.assignTo
# ...
```

The two `perf record` status lines are skipped. The flat view spreads the
time over many small functions, so the children view is the one to read:

```bash
sudo perf report -i "$work/perf.data" --children -g none --sort sym 2>/dev/null | grep -E "faster\.|json\.Marshal$|gcBgMarkWorker$" | head -8
```

<!-- gate: output -->

```
    72.91%     0.00%  [.] github.com/bookstore-platform/faster.SummaryHandler.func1
    70.44%     0.25%  [.] github.com/bookstore-platform/faster.SummaryMaps
    14.04%     0.00%  [.] runtime.gcBgMarkWorker
```

`SummaryMaps` accounts for 70% of the samples once its callees are counted,
and the garbage collector's mark worker for 14%. The symbols resolve for the
containerised Go binary. This is a second finding, about the summary
endpoint, not the reservation path.

#### Time a CPU profile cannot see: bpftrace (step 14)

A CPU profile counts running code, and the reservation path was waiting for
the disk. Step 14 times each `fsync` with [`bpf/fsync.bt`][fsync-bt]. The
script reads two tracepoints and changes nothing:

<!-- gate: output -->

```text
tracepoint:syscalls:sys_enter_fsync /pid == $1/ { @start[tid] = nsecs; }

tracepoint:syscalls:sys_exit_fsync /@start[tid]/ {
    @fsync_us = hist((nsecs - @start[tid]) / 1000);
    @waited_us = sum((nsecs - @start[tid]) / 1000);
    @calls = count();
    delete(@start[tid]);
}

interval:s:$2 { exit(); }
END { clear(@start); }
```

This step runs without the added commit wait, so its rates are not comparable
with step 11's. The load is 64 closed-loop clients.

Predict first: with one lock, how much of an 8 second window is spent inside
`fsync`?

```bash
sudo bpftrace --no-warnings "$SRC/bpf/fsync.bt" "$(hostpid)" 8
```

<!-- gate: output -->

```
Attached 4 probes
# ...
@calls: 21017
@fsync_us:
# ...
[256, 512)         20824 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
# ...
@waited_us: 7468203
# ...
closed c=64    ok=33081 errors=0 rps=2065 ms: mean=31.0 p50=24.0 p99=214.0 p99.9=401.7 max=453.1
```

With `global`, 21,017 `fsync` calls took 7.47 seconds of an 8 second window.
One lock means the calls cannot overlap, so for most of the window the server
was waiting on the disk with the lock held.

The same command, run with `-ledger narrow` set on the server, gives:

<!-- gate: output -->

```
Attached 4 probes
# ...
@calls: 69765
@fsync_us:
# ...
[256, 512)         34342 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
# ...
@waited_us: 22540054
# ...
closed c=64    ok=118667 errors=0 rps=7411 ms: mean=8.6 p50=6.7 p99=25.9 p99.9=35.4 max=89.6
```

With `narrow`, 69,765 calls waited a summed 22.5 seconds. That is more than
the 8 second window, because the calls overlap once the lock is released.
Throughput is the figure that matters: 7,411 requests per second against
2,065, from the same host and the same load. This is one run of each.

#### What observing from outside costs

The lab ran `perf` and `bpftrace` with `sudo` on the host.
`perf_event_paranoid` is 4 on this runner, and step 13b shows the refusal
without privilege. Linux splits root's powers into capabilities. `CAP_PERFMON`
and `CAP_BPF`, both since Linux 5.8, cover performance events and eBPF
programs. `CAP_SYS_PTRACE` allows tracing a process and reading and writing
its memory. The [capabilities manual][caps] lists them. The output is
sensitive too: performance data can expose sensitive process data, as the
[perf security notes][perf-sec] say.

These are access decisions. The node's operators should hold them, for a
limited time, while they investigate that node. Application teams and
workload Pods should not. A Pod with `CAP_SYS_PTRACE` could read the memory
of the processes it can reach. The [baseline][baseline] prevents that by
dropping every capability.

On macOS, steps 12 to 14 skip, because they need a Linux host. In a separate
trial that is not in the transcript, a privileged `debian:trixie-slim`
container in a Colima VM on the author's Mac attached bpftrace 0.23.2 to a
tracepoint and a kprobe, and recorded `cpu-clock` with perf 6.12. That shows
the tools attach there. It is not a profile of the server, and a privileged
container is not a form to use on a shared node.

### A Python handler that blocks its event loop (steps 15 to 17)

The scoring service is an asyncio server. Two endpoints share one event
loop: `score`, which computes a reference score for each request, and
`healthz`, which does no scoring at all. A health check should answer in a
few milliseconds whatever the scoring endpoint is doing. Step 15 measures
whether it does.

Predict first: what p99 will `healthz` show while `score` is being served?

The load generator holds an open rate: 15 requests a second to `score` and 50
a second to `healthz`. The lab's `py_load` helper runs both at once and prints
both lines. The service is [`py/app.py`][app].

```bash
py_load
```

<!-- gate: output -->
```
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=53.7 p50=53.5 p99=57.2 p99.9=76.8 max=76.8
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=23.2 p50=20.5 p99=52.6 p99.9=53.1 max=53.1
```

The p50 of `score` is about 53 ms (53.5 ms in this run). The p99 of
`healthz` is 52.6 ms. The health check does no scoring, yet it waits about as
long as a scoring request does. The cause is the event loop. asyncio runs
every coroutine on one thread. A handler that does CPU-bound work holds that
thread, so no other callback runs until the work returns. The asyncio
development guide says that blocking or CPU-bound code must not run on the
event loop: [asyncio development][asyncio-dev].

Do not expect debug mode to find this one. In debug mode asyncio logs
callbacks that run longer than `loop.slow_callback_duration`, 100 ms by
default, and the stall here is about 53 ms. The lab did not run debug mode.

#### Profile one batch with cProfile (step 16)

Predict first: will the top of the profile be the scoring code or something
it calls?

Step 16 profiles the handler with cProfile, the standard tracing profiler.
It runs as a separate run on one batch, never inside the timed run. A
tracing profiler hooks every function call, which slows the code it
measures, so its timings belong to a run of their own.

```bash
docker run --rm --network none "${HARD[@]}" "$PYIMG" python -m cProfile -s tottime app.py --once 2>/dev/null | grep -B5 -A9 "Ordered by"
```

The lab script sets `HARD` and `PYIMG`. The output:

<!-- gate: output -->
```
-841.873672
         4009305 function calls (4001695 primitive calls) in 2.464 seconds

   Ordered by: internal time

   ncalls  tottime  percall  cumtime  percall filename:lineno(function)
     3003    0.856    0.000    2.087    0.001 statistics.py:1512(_ss)
  1501500    0.415    0.000    0.415    0.000 {method 'as_integer_ratio' of 'float' objects}
  1501500    0.364    0.000    0.779    0.000 statistics.py:1598(_exact_ratio)
       71    0.244    0.003    0.244    0.003 {built-in method builtins.compile}
   210210    0.081    0.000    0.081    0.000 {built-in method math.integer.gcd}
    78078    0.075    0.000    0.117    0.000 fractions.py:206(__new__)
    60060    0.074    0.000    0.152    0.000 fractions.py:794(_add)
```

The top rows name the cost. `statistics._ss` has 2.087 s of cumulative time
out of a 2.464 s run. `statistics._exact_ratio` is called 1501500 times, and
the float-to-ratio conversion behind it takes a similar count. Most of the
handler's time goes to exact rational arithmetic in the statistics module.

#### Attach a sampling profiler to the running service (steps 16b and 16c)

Python 3.15 adds `profiling.sampling`, the sampler known as Tachyon, under
PEP 799. It attaches to a running process by PID, needs no change to the
code, and records the call stacks at a set rate. The default rate is 1 kHz,
1000 samples a second. The profiler and the target must run the same minor
Python version: [profiling.sampling][prof-sampling].

Step 16b shows the first attempt, which is refused on purpose. The command
runs as UID 65532 with no capability. `PY_PROFILER` puts the profiler in its
own container, which shares only the service's process namespace:

```bash
PY_PROFILER=(--pid container:p20-05-py --network none --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp)
```

Predict first: the profiler and the service run as the same user. Will the
attach work?

```bash
docker run --rm "${PY_PROFILER[@]}" --user 65532:65532 "$PYIMG" python -m profiling.sampling attach -d 2 1 2>&1 | head -8
```

<!-- gate: output -->
```
🔒 Tachyon was unable to access process memory. This could be because tachyon
has insufficient privileges (the required capability is CAP_SYS_PTRACE).
Unprivileged processes cannot trace processes that they cannot send signals
to or those running set-user-ID/set-group-ID programs, for security reasons.

If your uid matches the uid of the target process you want to analyze, you
can do one of the following to get 'ptrace' scope permissions:
```

Keep this refusal. Running as the same user was not enough. The message goes
on to offer ptrace scope settings, and the
[profiling.sampling][prof-sampling] page says an attach on Linux needs root,
`CAP_SYS_PTRACE` or Yama `ptrace_scope` 0. That rule is the control that
stops one process from reading another's memory.

Step 16c shows the same attach with the capability granted. The command runs
as root with CAP_SYS_PTRACE, in a container that shares only the process
namespace with the service, and it attaches to PID 1:

```bash
docker run --rm "${PY_PROFILER[@]}" --user 0:0 --cap-add SYS_PTRACE "$PYIMG" python -m profiling.sampling attach --mode cpu -d 8 1 2>&1 | head -20
```

<!-- gate: output -->
```
Captured 8000 samples in 8.00 seconds
Sample rate: 1000.00 samples/sec
Error rate: 16.25
Profile Stats:
       nsamples   sample%   tottime (s)    cumul%   cumtime (s)  filename:lineno(function)
      1565/1844      31.1         1.565      36.6         1.844  statistics.py:1533(_ss)
      1458/1463      29.0         1.458      29.1         1.463  statistics.py:1536(_ss)
        843/846      16.7         0.843      16.8         0.846  statistics.py:1535(_ss)
        274/274       5.4         0.274       5.4         0.274  statistics.py:1608(_exact_ratio)
        172/264       3.4         0.172       5.2         0.264  statistics.py:1548(_ss)
        172/172       3.4         0.172       3.4         0.172  statistics.py:1534(_ss)
       101/4966       2.0         0.101      98.6         4.966  statistics.py:642(pstdev)
         86/211       1.7         0.086       4.2         0.211  fractions.py:699(Fraction._operator_fallbacks.<locals>.forward)
         76/196       1.5         0.076       3.9         0.196  statistics.py:1549(_ss)
          42/42       0.8         0.042       0.8         0.042  fractions.py:803(Fraction._add)
        24/4993       0.5         0.024      99.1         4.993  app.py:30(score_before)
          19/19       0.4         0.019       0.4         0.019  fractions.py:798(Fraction._add)
          18/21       0.4         0.018       0.4         0.021  fractions.py:805(Fraction._add)
          13/13       0.3         0.013       0.3         0.013  fractions.py:802(Fraction._add)
          13/22       0.3         0.013       0.4         0.022  <unknown file>:0(<unknown function>)
```

The attach works now. The tool also reports an error rate of 16.25, so read
the shares as approximate. Most of the samples sit in `statistics._ss` and
`statistics._exact_ratio`, and the cumulative time of
`app.py:30(score_before)` is 4.993 s of the 8 s sampled.

This is the dangerous form, and the reason matters. `CAP_SYS_PTRACE` lets a
process trace other processes and read and write their memory
([capabilities(7)][caps]). Root in this container, sharing the process
namespace with the service, can read the scoring service's memory. That
memory holds the request data, the configuration and any credential the
service has loaded. The same capability can also write that memory and change
what the service does. A compromised debug container therefore becomes a
compromised service. The lab accepts this for one measured run. Outside a
lab, do not grant the capability to a container that shares a process
namespace with a workload, and remove the container when the run ends.

#### Compute the reference statistics once (step 17)

Predict first: the scoring endpoint gets faster. What happens to `healthz`,
which did not change?

Step 17 makes one change. The scorer used to compute the reference statistics
on every request. Now it computes them once and reuses the result. A test
holds the scores equal, so the new scorer returns the same numbers as the old
one. The change is measured in three interleaved runs: the old scorer, then
the new one, three times over.

```bash
py_load
```

<!-- gate: output -->
```
run 1, SCORER=before
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=53.5 p50=53.4 p99=56.8 p99.9=75.1 max=75.1
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=21.4 p50=17.8 p99=50.4 p99.9=50.8 max=50.8

run 1, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=1.0 p50=0.9 p99=1.7 p99.9=2.2 max=2.2
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=0.9 p50=0.9 p99=1.5 p99.9=5.7 max=5.7

run 2, SCORER=before
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=53.7 p50=53.5 p99=55.7 p99.9=77.4 max=77.4
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=20.6 p50=16.3 p99=49.3 p99.9=49.6 max=49.6

run 2, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=2.3 max=2.3
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=1.0 p50=0.9 p99=1.5 p99.9=5.1 max=5.1

run 3, SCORER=before
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=53.8 p50=53.6 p99=56.2 p99.9=84.5 max=84.5
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=22.5 p50=19.8 p99=51.6 p99.9=52.2 max=52.2

run 3, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=1.0 p50=1.1 p99=1.8 p99.9=2.5 max=2.5
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=0.9 p50=1.0 p99=1.5 p99.9=2.2 max=2.2
```

The p99 of `score` falls from about 56 ms to about 1.7 ms. Across the three
runs it was 55.7 to 56.8 ms before and 1.6 to 1.8 ms after. The p99 of
`healthz` falls from about 50 ms to 1.5 ms. The health check recovers because
the loop no longer waits behind the scoring work.

`run_in_executor` is the other option. The asyncio guide describes it as a way
to move blocking work off the loop: [asyncio development][asyncio-dev]. It
was not run here, so this chapter reports no numbers for it.

### Keep the gain (step 18)

A gain that nothing checks is lost at the next change. Step 18 locks it in
with [`regress_test.go`][regress], and sets the two kinds of limit
differently. A count limit is exact. A time limit is wide. The budget is 20
allocations per response, and the new code makes 5. The time limit is 2 ms,
on the best of 20 calls.

Predict first: run the same gate on the old code. Which of the two tests
fails?

```bash
offline 'PERF_TIME=1 faster.test -test.v -test.run "Budget|Limit" -impl=structs'
```

<!-- gate: output -->
```
=== RUN   TestSummaryAllocationBudget
    regress_test.go:24: 5 allocations per response, budget 20
--- PASS: TestSummaryAllocationBudget (0.01s)
=== RUN   TestSummaryTimeLimit
    regress_test.go:46: best of 20 took 133.625µs, limit 2ms
--- PASS: TestSummaryTimeLimit (0.00s)
PASS
```

Step 18b runs the old code through the same gate, on purpose:

```bash
offline 'PERF_TIME=1 faster.test -test.v -test.run "Budget|Limit" -impl=maps'; echo "exit=$?"
```

<!-- gate: output -->
```
=== RUN   TestSummaryAllocationBudget
    regress_test.go:22: 12027 allocations per response, budget 20
--- FAIL: TestSummaryAllocationBudget (0.07s)
=== RUN   TestSummaryTimeLimit
    regress_test.go:46: best of 20 took 937.386µs, limit 2ms
--- PASS: TestSummaryTimeLimit (0.02s)
FAIL
exit=1
```

The allocation budget catches the old code at once: 12027 allocations against
a budget of 20. The time limit does not. The old code's best run took
937.386 µs, under the 2 ms limit. A wide time limit catches only large
regressions, and a tight one would fail for reasons that have nothing to do
with the code. A count does not move with the load on the machine, so counts
do the real work. A count of work done serves the same way: the exercise at
the end limits the number of writes.

The lab runs this gate in a container. It did not set up a CI workflow, so
these are the parts of one, not a tested pipeline. The gate needs no cluster:

- build the test binary for the commit under review;
- set `PERF_TIME=1` in the job's environment;
- run the binary with `-test.run "Budget|Limit"`;
- let a nonzero exit fail the job.

### A case from public code: a wait that grew with the data

The author's tool [pgoverlay][pgoverlay] makes copy-on-write branches of a
PostgreSQL database. Before its fix, creating a branch took a p50 of 7.66 s
at 1 GiB and 61.85 s at 5 GiB, with 5 runs each. The data grew five times and
the time about eight. The record also notes that the 1 GiB set fitted in the
page cache and the 5 GiB set did not.

The cause was `recovery_init_sync_method=fsync`, the default. Before crash
recovery, PostgreSQL opens and syncs every file in the data directory
([PostgreSQL docs][pg-sync]). On OverlayFS, opening a lower-layer file
read-write copies the whole file up. So the writable layer came to about the
size of the database. A control run with `syncfs` finished with a 16 KiB
writable layer. `syncfs` is Linux only and needs PostgreSQL 14 or later, and
on kernels before 5.8 it can miss I/O errors.

A CPU profile would not have been the place to look. The time went into file
operations. Two measurements pinned the cause: the size of the writable layer
and a control run that changed one setting.

### Footprint and clean up (step 20)

Step 20 records what the run cost:

```bash
docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}'
docker images --format '{{.Repository}} {{.Size}}' | grep ^p20-05
cat /proc/pressure/memory 2>/dev/null
```

<!-- gate: output -->
```
# ...
p20-05-py cpu=0.00% mem=18.93MiB / 256MiB
p20-05-srv cpu=54.28% mem=79.12MiB / 512MiB
p20-05-srv memory peak over the run: 382 MiB
p20-05-py memory peak over the run: 35 MiB
```

<!-- gate: output -->
```
p20-05-py 183MB
p20-05-faster 1.77GB
some avg10=0.00 avg60=0.00 avg300=0.00 total=3737
full avg10=0.00 avg60=0.00 avg300=0.00 total=3643

finished after 868 s
```

The Go server peaked at 382 MiB and the scoring service at 35 MiB. The line
left out is a load generator that was still running. Memory pressure stayed
near zero: every `avg10`, `avg60` and `avg300` figure was 0.00.

The script removes its containers, volume and network on exit. Without
`LAB_KEEP=1` it removes its two images too. It leaves the base images and the
build cache. After [Rebuild it](#rebuild-it), remove what you kept:

```bash
docker rmi p20-05-faster p20-05-py
```

## Cited, not run

The lab did not run these. Each is cited, and no claim is made about how it
behaves here.

- **py-spy.** A sampling profiler for a running Python process, for versions
  without `profiling.sampling`. Latest release v0.4.4, 19 Nov 2026
  ([py-spy][pyspy]).
- **Hardware counters.** The recording's runner reports `<not supported>` for
  cycles and instructions, so nothing here rests on them
  ([perf security notes][perf-sec] cover access to them).
- **perf and bpftrace from a privileged debug Pod on a node.** The lab ran
  both on a Linux host with `sudo`, not from a Pod. The capabilities they
  would use are in [capabilities(7)][caps].
- **`run_in_executor`.** It moves blocking work off the event loop to a thread
  or process pool ([asyncio development][asyncio-dev]). No figures for it.
- **The goroutine leak profile.** Generally available in Go 1.27
  ([release notes][go127]).
- **Off-CPU profiling and `perf c2c`.** Time spent blocked, and contention
  for cache lines ([off-CPU analysis][offcpu], [perf-c2c(1)][c2c]).

## How it works under the hood

The Go runtime records a contended mutex in the mutex profile when the holder
unlocks it, so the stack shows the `Unlock` and the value adds up how long
others waited. The block profile records the blocked goroutine, so it shows
the `Lock` ([runtime/pprof][rt-pprof]). `SetMutexProfileFraction` and
`SetBlockProfileRate` set how often each samples
([runtime][rt-mutex]).

asyncio runs one thread. A coroutine gives up that thread only at an `await`.
A handler that does CPU work without an `await` keeps the thread until the
work ends, and every other callback waits. That is the stall in step 15.

cProfile hooks every call and return. Its call counts are exact, such as
1501500 calls to `_exact_ratio`, but the hooks slow the code they measure, so
its timings find the hot path and do not measure its speed.

The sampler reads the target's call stacks at a fixed rate, 1 kHz by default,
so its cost falls on the samples and not on each call. Its modes are `wall`
(the default), `cpu`, `gil` and `exception`. Attaching needs root,
CAP_SYS_PTRACE, or the Yama ptrace scope set to 0:
[profiling.sampling][prof-sampling].

benchstat compares runs. It wants at least 10 runs and prefers 20, interleaved
on an idle machine. It reports a median with a confidence interval, and a `~`
where the difference is not statistically significant:
[benchstat][benchstat]. `testing.B.Loop` keeps results alive so the compiler
cannot discard the work being timed: [testing.B.Loop][b-loop].

## Production notes

- **Keep the refusal.** The profiler refused the same-user attach in step 16b.
  Do not grant `CAP_SYS_PTRACE` to a container that shares a process namespace
  with a workload, and delete any debug container when its run ends.
- **Bind debug listeners to loopback.** A listener your own service opens is
  yours to bind. The lab's server puts pprof on `127.0.0.1`. It serves its
  GC counters at `/debug/runtime` on the service port, which is a lab
  shortcut: put such a path on the private listener.
- **Sample the lock profiles.** The lab records every contended lock. A busy
  service should use a lower rate ([runtime][rt-mutex]).
- **Pin the images and tools.** Pin images by digest, with the tag in a
  comment ([baseline][baseline-digest]). The lab's benchstat is
  `golang.org/x/perf v0.0.0-20261209194708-331cfee220ce`, checked by `go.sum`.
- **Use the new profiler names.** Python 3.15 moves the tracing profiler to
  `profiling.tracing` and keeps `cProfile` as an alias. `profile` is
  deprecated and due for removal in 3.17 ([What's new in 3.15][whatsnew]).
- **Guard the budgets.** A loosened budget erases a gain without failing any
  test, so a change to a budget needs a reviewer.

## Quick Reference

Secure forms only.

| Task | Secure form |
|---|---|
| State a target | One percentile, one client, one offered load, one budget |
| Load test for tail latency | Open loop, clock starts at the due time |
| Compare two versions | benchstat: 10 or more runs each, interleaved, spread and p-value |
| Find allocations | `pprof -sample_index=alloc_space`, `go build -gcflags=-m` |
| Find lock waits | Mutex and block profiles, on a loopback listener |
| Profile one Python batch | `python -m cProfile` in a `--network none` container |
| Sample a running Python service | `profiling.sampling`; needs ptrace rights, so keep it short |
| Host CPU profile | `sudo perf record -e cpu-clock -F 99 -g -p PID`, by the node's operators |
| Time a system call | A read-only `bpftrace` script on one PID |
| Gate a gain in CI | Exact count budget, wide time limit |

## Test your understanding

1. The `healthz` endpoint does no scoring, but its p99 was 52.6 ms. What
   causes that, and where in the code would you look first?
2. Debug mode is on in staging and logs nothing for the scoring handler. Why,
   and what should the alert watch instead?
3. A debug container runs as root with CAP_SYS_PTRACE and shares the process
   namespace with the service. What can an attacker who controls that
   container do to the service, and which capability allows it?
4. Why must the cProfile run be separate from the timed run?
5. The old code passed the 2 ms time limit. What does that say about what a
   time limit can catch?

Answers:

1. A CPU-bound handler holds the one event loop thread, so the health check
   waits behind it. Look for work that runs without an `await`.
2. The stall is about 53 ms, under the 100 ms debug threshold. Alert on the
   handler's p99 instead.
3. It can read the service's memory, which may hold request data and loaded
   credentials, and it can write that memory to change what the service does.
   `CAP_SYS_PTRACE` allows both: [capabilities(7)][caps].
4. The tracing profiler adds overhead to every call, so its timings do not
   match the timed run.
5. A wide time limit catches only large regressions. A count limit is exact
   and catches small ones.

## Further reading

- Gregg, Brendan. *Systems Performance: Enterprise and the Cloud*, 2nd
  edition. Addison-Wesley, 2020. The general method of performance analysis
  ([author's page][gregg-book]).
- [asyncio development][asyncio-dev]: the event loop rules behind step 15.
- [profiling.sampling][prof-sampling]: attach rules, modes and the
  same-version requirement.
- [What's new in Python 3.15][whatsnew]: PEP 799 and the `profile`
  deprecation.
- [The Go GC guide][gcguide]: how `GOGC` and `GOMEMLIMIT` behave.
- [testing.B.Loop][b-loop] and [benchstat][benchstat].

## Rebuild it

A nightly stock export is too slow. The package in
[`rebuild/export.go`][export] writes one CSV line for each item. Find out why
it is slow, change one thing and prove it. You can also start from an empty
directory and write your own `export.go` with the same `Export` function.

Run the lab with `LAB_KEEP=1` first, because the check runs in its image. Then,
from the repository root:

```bash
bash full-guide/examples/services/faster/rebuild/check.sh
```

Give it a directory as an argument to check the `export.go` in that directory.
Acceptance checks, for 10,000 rows:

- at most 100 writes to the destination
- at most 10 ms into a file
- the output is unchanged
- errors are returned to the caller

As shipped, the check fails. This is that half of step 19 in the recorded run,
where `$SRC` is `full-guide/examples/services/faster`:

```bash
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
```

<!-- gate: output -->
```
--- PASS: TestOutputUnchanged (0.00s)
--- PASS: TestErrorsAreReturned (0.00s)
    export_test.go:77: 10000 rows: 40000 writes to the destination, 25.6ms into a file
    export_test.go:79: target: at most 100 writes to the destination, got 40000
    export_test.go:82: target: at most 10ms, took 25.587627ms
--- FAIL: TestTarget (0.03s)
FAIL
FAIL    rebuild 0.036s
FAIL
exit=1
```

The sealed answer passed in the recorded run. It is base64 encoded under
`rebuild/answer/`, so that you do not read it by accident.

[c0103]: ../01-core-workloads/03-resources-and-qos.md
[baseline]: ../01-core-workloads/01-pods.md#baseline
[baseline-digest]: ../01-core-workloads/01-pods.md#baseline-image-digest
[c0502]: ../05-security/02-pod-security.md
[c0603]: ../06-production-readiness/03-tracing.md
[c0603-pprof]: ../06-production-readiness/03-tracing.md#profiling-pprof
[c0603-exp]: ../06-production-readiness/03-tracing.md#profiling-exposure
[c0606]: ../06-production-readiness/06-capacity-and-cost.md#coordinated-omission
[c1902]: ../19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md
[c1903]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md
[c2003]: 03-postgresql-for-the-person-who-writes-the-queries.md
[lab]: ../examples/security-lab/labs/20-05.sh
[code]: ../examples/services/faster/README.md
[transcript]: ../examples/security-lab/evidence/20-05.txt
[vacuous]: ../examples/services/faster/vacuous_test.go
[fsync-bt]: ../examples/services/faster/bpf/fsync.bt
[app]: ../examples/services/faster/py/app.py
[regress]: ../examples/services/faster/regress_test.go
[export]: ../examples/services/faster/rebuild/export.go
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51440867704
[b-loop]: https://pkg.go.dev/testing#B.Loop
[go126]: https://go.dev/doc/go1.26
[go127]: https://go.dev/doc/go1.27
[gcguide]: https://go.dev/doc/gc-guide
[benchstat]: https://pkg.go.dev/golang.org/x/perf/cmd/benchstat
[rt-mutex]: https://pkg.go.dev/runtime#SetMutexProfileFraction
[rt-pprof]: https://pkg.go.dev/runtime/pprof
[rt-trace]: https://pkg.go.dev/runtime/trace#FlightRecorder
[sluice-commit]: https://github.com/abd-ulbasit/sluice/commit/1704bfc821bfea8793b7ec3b6cb92badfa78444b
[sluice-test]: https://github.com/abd-ulbasit/sluice/blob/1704bfc821bfea8793b7ec3b6cb92badfa78444b/internal/proxy/tcp_test.go#L1036
[pgoverlay]: https://github.com/abd-ulbasit/pgoverlay/blob/37abab3b1e75faf41f65d993fe3a57b954c2b378/docs/benchmarks.md#before-the-fix-branch-creation-scaled-with-data-size
[pg-sync]: https://www.postgresql.org/docs/current/runtime-config-error-handling.html#GUC-RECOVERY-INIT-SYNC-METHOD
[perf-sec]: https://www.kernel.org/doc/html/latest/admin-guide/perf-security.html
[caps]: https://man7.org/linux/man-pages/man7/capabilities.7.html
[asyncio-dev]: https://docs.python.org/3.15/library/asyncio-dev.html
[prof-sampling]: https://docs.python.org/3.15/library/profiling.sampling.html
[whatsnew]: https://docs.python.org/3.15/whatsnew/3.15.html
[pyspy]: https://github.com/benfred/py-spy
[offcpu]: https://brendangregg.com/offcpuanalysis.html
[c2c]: https://man7.org/linux/man-pages/man1/perf-c2c.1.html
[gregg-book]: https://brendangregg.com/systems-performance-2nd-edition-book.html
