# Make it faster and prove it

> A slow path is a claim until it is measured. This chapter sets a target
> for one percentile, measures it the same way twice, finds the cause,
> changes one thing, and shows with enough runs that the change helped.

**Estimated time:** the recorded lab run took 879 seconds, plus reading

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
| `CAP_SYS_PTRACE` lets a process trace other processes and read and write their memory | No container gets it by default. Step 16b shows the refusal without it, with Yama `ptrace_scope` at 1 or higher | [capabilities(7)][caps] |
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

**Run it with its script.** The blocks below show what
[labs/20-05.sh](../examples/security-lab/labs/20-05.sh) runs, so do not paste
them as they stand.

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
  The Python service uses the standard library only. The recording built the
  Go image on `golang:1.27.5-bookworm`, the Dockerfile now uses
  `golang:1.27.5-trixie` (and the Python Dockerfile removes pip), and the
  lab was [run again on them][rerun]; an [earlier rerun][earlier-rerun] on
  another runner met the reservation target under `narrow` in only one of
  three rounds and under `sharded` in none, and its step 11b missed it too
  (p99 59.2 ms).
- **Memory:** peak use was 381 MiB for the Go server, in the run with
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
offline 'go version; faster.test -test.v -test.run "Unchanged|Oversells|Stall|DueTime|FailedSync|ASync" 2>&1 | grep -E "^(=== RUN|--- |PASS|FAIL|ok)" | grep -v "=== RUN"'
```

The image build also runs `gofmt`, `go vet` and `go test -race`.

<!-- gate: output -->

```text
built p20-05-faster
built p20-05-py
go version go1.27.5 linux/amd64
--- PASS: TestReserveNeverOversells (0.00s)
--- PASS: TestReserveStopsAfterAFailedSync (0.00s)
--- PASS: TestFailedSyncReachesEveryBuyer (0.15s)
--- PASS: TestOthersWriteDuringASync (0.00s)
--- PASS: TestOpenLoopSeesTheStall (1.20s)
--- PASS: TestOpenLoopCountsFromTheDueTime (0.19s)
--- PASS: TestSummaryUnchanged (0.00s)
PASS
```

The target has four parts, and the lab fixes each one.

- **Percentile.** p99: 99 requests in 100 finish within it. It says nothing
  about how slow the last one is, so the runs also print p99.9 and max.
- **For whom.** A client that calls `GET /summary` on the server.
- **At what offered load.** 300 requests per second, sent on a fixed
  schedule whatever the server does. Offered load is the rate the client
  tries to send, not the rate it manages to get answered.
- **With a budget.** This chapter uses 50 ms at p99. That number is a
  choice made for the lab. It is not a measurement, and the runs below do not
  prove it is right for any real service. Set your own for yours.

Written as one line: `GET /summary` has a p99 under 50 ms at 300 requests a
second. The reservation and scoring sections below state their own targets,
and each section closes against its own.

Why not the mean? A mean is one number for a mixed group. In step 2 the open
client's mean is 41 to 45 ms, its median about 1 ms and its p99 about 471 ms.
The mean suggests everything is a little slow. In fact most requests are
fast. About one in six arrives during a stall and waits up to half a
second.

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
closed c=8     ok=53760 errors=0 rps=5375 ms: mean=1.5 p50=1.0 p99=5.0 p99.9=8.1 max=503.9
open rate=400  ok=4000 errors=0 rps=400 ms: mean=40.9 p50=1.3 p99=471.0 p99.9=499.4 max=502.7
closed c=8     ok=54691 errors=0 rps=5427 ms: mean=1.5 p50=1.0 p99=4.9 p99.9=10.6 max=508.9
open rate=400  ok=4000 errors=0 rps=400 ms: mean=41.1 p50=1.2 p99=471.2 p99.9=498.2 max=501.5
closed c=8     ok=57499 errors=0 rps=5749 ms: mean=1.4 p50=1.0 p99=4.9 p99.9=7.7 max=503.6
open rate=400  ok=4000 errors=0 rps=400 ms: mean=45.1 p50=1.2 p99=470.0 p99.9=497.0 max=501.1
```

Read the closed rows first. Their p99 stays between 4.9 and 5.0 ms in all
three rounds. The open rows show a p99 between 470.0 and 471.2 ms against a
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
BenchmarkBucketEmpty-2      1000000000           0.3316 ns/op
BenchmarkBucket-2           251943212            1.427 ns/op
BenchmarkHandlerErrorPath/orders=10-2             370485           970.0 ns/op      1520 B/op         15 allocs/op
BenchmarkHandlerErrorPath/orders=1000-2           369384          1002 ns/op        1520 B/op         15 allocs/op
BenchmarkHandler/orders=10-2                       37603          9306 ns/op        6484 B/op         17 allocs/op
BenchmarkHandler/orders=1000-2                       462        779298 ns/op      654600 B/op         22 allocs/op
```

The first pair is `BenchmarkBucketEmpty` at 0.3316 ns/op and `BenchmarkBucket`
at 1.427 ns/op. A figure near one clock cycle cannot be a real call that does
work. The empty benchmark measured the loop and nothing else.

The second pair is the error path. Its cost is flat: about 970 ns for 10
orders and 1002 ns for 1000 orders, with the same 1520 B and 15 allocations.
The real handler goes from 9306 ns at 10 orders to 779298 ns at 1000 orders.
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
`bytes.Reader` has a `WriteTo` method, so `io.CopyBuffer` called that and
never used its buffer. `io.Discard` has a `ReadFrom` method, which would have
skipped the buffer too. The benchmark timed the shortcut, not the buffer. The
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
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.0 p50=2.0 p99=4.4 p99.9=5.4 max=6.0
```

Every request succeeded. The p99 of 4.4 ms is the baseline here.

`$a` and `$b` are two readings of the server's runtime counters (`stats`),
taken before and after the load. `gc_report` prints the difference. The second
command reads the allocation profile (`alloc_space`, bytes allocated since the
start).

```bash
gc_report "$a" "$b"
inside pprof -sample_index=alloc_space -top -nodecount=10 /out/server http://127.0.0.1:6060/debug/pprof/allocs 2>/dev/null | grep -A14 "^Showing"
```

<!-- gate: output -->
```
gc_cycles=43 gc_cpu=0.66s go_code_cpu=4.39s gc_share=13% allocated=1.3GiB runtime_memory=80MiB
# ...
    0.89GB 65.55% 65.55%     1.31GB 96.57%  github.com/bookstore-platform/faster.SummaryMaps
    0.30GB 22.36% 87.91%     0.30GB 22.36%  reflect.unsafe_New
    0.12GB  8.59% 96.50%     0.12GB  8.59%  bytes.Clone (inline)
    0.03GB  1.95% 98.45%     0.04GB  2.71%  github.com/bookstore-platform/faster.NewStore
    0.01GB  0.76% 99.21%     0.01GB  0.76%  fmt.Sprintf
# ...
         0     0% 99.21%     0.42GB 31.02%  encoding/json.Marshal (inline)
         0     0% 99.21%     0.42GB 31.02%  encoding/json/v2.Marshal
```

In the first line, `allocated=1.3GiB` is the total allocated during the run,
and `gc_share=13%` is the collector's share of the CPU time spent in the
collector and Go code. In the profile,
flat counts bytes allocated inside a function and cum adds the calls it makes.
`SummaryMaps` holds 65.55% flat and 96.57% cumulative. Most of the allocation
happens in the function this section changes.

The `encoding/json/v2` frames are expected. In Go 1.27, `encoding/json` is
backed by the v2 implementation ([release notes][go127]), so the profile shows
the v2 names.

The p99 of 4.4 ms is inside the 50 ms budget, so latency gives no reason to
change this code. The reason is cost: 1.3 GiB allocated and 13% of the CPU
time in the collector for 3,000 responses. The target for the rest of this
section is allocations per response.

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

#### First the noise, then the change (steps 5 and 5b)

A comparison is only as good as the noise under it. Run one version against
itself first. If that A/A test differs by more than the change you expect,
the comparison cannot show it.

The lab's `bench` helper runs the test binary `faster.test` ten times per
implementation, interleaved, and passes both sets to
[benchstat][benchstat]. benchstat wants at least ten runs on an idle machine.
These runs came from a shared runner, which is not idle, so read the spread,
the p-value and the allocation counts. Claim the shape, not an exact speed.

The `-impl` flag picks the implementation inside one binary (`maps`, `append`
or `structs`), so the two sides differ only by that flag.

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

`summary_structs.go` is the new code. It makes two changes: typed structs in
place of maps, and slices sized once. To see which one helps, the lab also has
`summary_append.go`, which uses the same types and still grows its slices with
`append`. The benchmarks call it `append` and the new code `sized`.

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

// SummaryStructs makes two changes to SummaryMaps: typed values in place of
// maps, and slices sized once, with one backing array for all the lines of a
// response.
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

All three functions must return the same bytes, and `TestSummaryUnchanged`
checks it for several customers, one of which has no orders.

Predict first, before the A/A run: what does benchstat report when a version
is compared with itself?

```bash
bench structs structs first again
```

<!-- gate: output -->
```
file a: ns/op from 143096 to 145147 over 10 runs
file b: ns/op from 143237 to 145030 over 10 runs
# ...
          │    first    │             again             │
          │   sec/op    │   sec/op     vs base          │
Summary-2   144.3µ ± 1%   144.2µ ± 1%  ~ (p=0.912 n=10)

          │    first     │             again              │
          │     B/op     │     B/op      vs base          │
Summary-2   68.74Ki ± 0%   68.74Ki ± 0%  ~ (p=0.481 n=10)

          │   first    │             again              │
          │ allocs/op  │ allocs/op   vs base            │
Summary-2   5.000 ± 0%   5.000 ± 0%  ~ (p=1.000 n=10) ¹
¹ all samples are equal
```

The `~` means no statistically significant difference. The ± is the 95%
confidence interval of the median, not the spread: the ten runs of file a
range over 1.4% (143096 to 145147 ns). A difference of that size between
single runs here means nothing.

Now the two changes, one at a time. Predict first: which of them removes more
allocations?

```bash
bench maps append maps append
bench append structs append sized
```

Typed values in place of maps:

<!-- gate: output -->
```
file a: ns/op from 966267 to 986804 over 10 runs
file b: ns/op from 165857 to 169070 over 10 runs
# ...
          │    maps     │               append                │
          │   sec/op    │   sec/op     vs base                │
Summary-2   976.3µ ± 1%   167.4µ ± 1%  -82.85% (p=0.000 n=10)

          │     maps     │                append                │
          │     B/op     │     B/op      vs base                │
Summary-2   454.2Ki ± 0%   109.5Ki ± 0%  -75.89% (p=0.000 n=10)

          │     maps     │               append               │
          │  allocs/op   │ allocs/op   vs base                │
Summary-2   12028.0 ± 0%   612.0 ± 0%  -94.91% (p=0.000 n=10)
```

Then sized slices, against the typed version:

<!-- gate: output -->
```
file a: ns/op from 165562 to 169576 over 10 runs
file b: ns/op from 143305 to 145773 over 10 runs
# ...
          │   append    │                sized                │
          │   sec/op    │   sec/op     vs base                │
Summary-2   166.2µ ± 0%   145.2µ ± 1%  -12.66% (p=0.000 n=10)

          │    append     │                sized                 │
          │     B/op      │     B/op      vs base                │
Summary-2   109.39Ki ± 0%   68.83Ki ± 0%  -37.07% (p=0.000 n=10)

          │    append    │               sized                │
          │  allocs/op   │ allocs/op   vs base                │
Summary-2   612.000 ± 0%   5.000 ± 0%  -99.18% (p=0.000 n=10)
```

Typed values do most of the work. Time per operation drops from 976.3 µs to
167.4 µs (-82.85%), bytes drop by 75.89%, and allocations go from 12028 to 612.
Sizing the slices once then takes 612 allocations to 5, bytes down another
37.07% and time down 12.66%, to 145.2 µs. Each difference has p=0.000 over ten
runs, and the two ranges of each pair do not come near each other (966267 to
986804 against 165857 to 169070, then 165562 to 169576 against 143305 to
145773). Claim the shape: the same response, built with a fraction of the
allocations. The exact speed-up belongs to this runner.

#### The same change under load (step 6)

A benchmark runs one call at a time. The lab runs the old code (`maps`) and the
new (`structs`, both changes) under the same 300 requests a second, three runs
each, alternating.

Predict first: will the p99 move as much as the mean?

```bash
load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
gc_report "$a" "$b"
```

<!-- gate: output -->
```
run 1, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.0 p50=2.0 p99=4.6 p99.9=5.7 max=6.8
# ...
gc_cycles=43 gc_cpu=0.67s go_code_cpu=4.44s gc_share=13% allocated=1.3GiB runtime_memory=80MiB

run 1, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=2.7 max=2.8
# ...
gc_cycles=8 gc_cpu=0.13s go_code_cpu=1.35s gc_share=9% allocated=0.2GiB runtime_memory=77MiB

run 2, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.0 p50=2.0 p99=4.7 p99.9=5.8 max=6.9
# ...
gc_cycles=42 gc_cpu=0.65s go_code_cpu=4.39s gc_share=13% allocated=1.3GiB runtime_memory=80MiB

run 2, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=2.6 max=4.6
# ...
gc_cycles=8 gc_cpu=0.12s go_code_cpu=1.33s gc_share=8% allocated=0.2GiB runtime_memory=77MiB

run 3, -summary maps
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=2.0 p50=2.0 p99=4.7 p99.9=6.2 max=7.4
# ...
gc_cycles=42 gc_cpu=0.66s go_code_cpu=4.47s gc_share=13% allocated=1.3GiB runtime_memory=81MiB

run 3, -summary structs
# ...
open rate=300  ok=3001 errors=0 rps=300 ms: mean=1.0 p50=1.0 p99=1.5 p99.9=2.8 max=3.1
# ...
gc_cycles=8 gc_cpu=0.14s go_code_cpu=1.31s gc_share=9% allocated=0.2GiB runtime_memory=77MiB
```

In every pair the p99 is 4.6 to 4.7 ms for maps and 1.5 to 1.6 ms for structs.
Both are inside the 50 ms budget. The collector's share falls from 13% to 8 or
9%. Three runs do not pin an exact p99, so read the gap, not the decimal.

The p99 moved more than the mean: the mean halved, from 2.0 to 1.0 ms, and
the p99 fell to about a third.

#### GOGC and GOMEMLIMIT are a trade (step 7)

The collector's knobs look like a fix for the tail. They trade memory for
collector CPU and leave the allocations alone.

`GOGC` sets how far the heap may grow past the live data before the next
collection. The [GC guide][gcguide] gives the target heap as
live + (live + GC roots) * GOGC/100, so doubling GOGC doubles the heap
overhead and roughly halves the collector's CPU. `GOMEMLIMIT` is a soft limit
on the memory the runtime uses.

Predict first: what does each setting cost in memory and in collector CPU,
and which one hurts p99?

The lab restarts the old maps code under each setting and offers the same 300
requests a second. Each row is one 10 second run, read from the transcript.

| Server setting | Runtime memory | GC share | p99 |
|---|---|---|---|
| `GOGC=50` | 62 MiB | 24% | 5.4 ms |
| `GOGC=100` (the default) | 80 MiB | 13% | 4.1 ms |
| `GOGC=400` | 196 MiB | 3% | 3.1 ms |
| `GOGC=off`, `GOMEMLIMIT=400MiB` | 380 MiB | 1% | 2.8 ms |
| `GOGC=off`, `GOMEMLIMIT=64MiB` | 61 MiB | 28% | 5.4 ms |
| `GOGC=off`, `GOMEMLIMIT=40MiB` | 46 MiB | 48% | 15.5 ms |

These are single runs. The default setting gave 4.1 to 4.7 ms across this
recording (steps 4, 6 and 7), so do not rank `GOGC=400` against the 400 MiB
limit (3.1 and 2.8 ms). The GC share and the memory figures show the trade.
The 15.5 ms at 40 MiB is far outside that spread.

This is a trade, not a fix. A larger GOGC uses more memory and gives a shorter
tail. A tight limit keeps memory low and pays in collector CPU and in p99. At
40 MiB the p99 is 15.5 ms, against 4.1 ms at the default, and the collector
ran 644 cycles and took 48% of the CPU time spent in the collector and Go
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
long the lock is held and who waits for the disk. The checks at the top of
each function are left out, including the `broken` check that `take` repeats
under the lock.

```go
// Reserve takes qty copies of sku and returns how many are left.
func (l *Ledger) Reserve(sku string, qty int) (int, error) {
	...
	mu := l.lock(sku)
	mu.Lock()
	left, line, err := l.take(stock, sku, qty)
	if l.mode == Global {
		defer mu.Unlock()
	} else {
		mu.Unlock()
	}
	if err != nil {
		return 0, err
	}
	if err := l.commit(line); err != nil {
		return 0, err
	}
	return left, nil
}

// take runs under the lock of sku. It returns the stock left and the number of
// the journal line it wrote.
func (l *Ledger) take(stock *int, sku string, qty int) (left int, line uint64, err error) {
	...
	if _, err := fmt.Fprintf(l.journal, "%s %d %d\n", sku, qty, *stock-qty); err != nil {
		l.broken.Store(true)
		return 0, 0, fmt.Errorf("write journal: %w", err)
	}
	*stock -= qty
	return *stock, l.written.Add(1), nil
}

// commit returns once the given line is on disk. One Sync runs at a time and
// covers every line written before it started. Its error must reach all of
// their buyers: Linux reports a failed writeback once per open file, and the
// next fsync returns success.
func (l *Ledger) commit(line uint64) error {
	l.commitMu.Lock()
	defer l.commitMu.Unlock()
	if l.broken.Load() {
		return errBroken
	}
	if l.synced >= line {
		return nil
	}
	upTo := l.written.Load()
	if err := l.journal.Sync(); err != nil {
		l.broken.Store(true)
		return fmt.Errorf("sync journal: %w", err)
	}
	l.synced = upTo
	return nil
}
```

In `global` mode, the default, `defer mu.Unlock()` runs after `Sync`. The
lock covers the write, the fsync and the wait for the disk, so every buyer
waits.

In `narrow` mode the lock is released after the write and before the wait.
The write happened under the lock, so the journal's order matches the order of
the stock. Each line gets a number, and `commit` returns once that line is on
disk. One `Sync` runs at a time and covers every line written before it
started. A buyer who arrives while it runs waits for the next one, and that one
`Sync` then serves everyone who queued. The reply is still sent only after a
`Sync` that covers your line.

If a `Sync` fails, `broken` is set, and every buyer whose line it covered gets
an error instead of a confirmation. The sharing matters. Linux reports a failed
write-back [once per open file][vfs-err], so a second `fsync` on the same file
can return success although the data was lost. If each buyer called `Sync`
alone, one would get the error and another would be told that a lost line is
durable. For the same reason a retry proves nothing, so the ledger stops
selling. `take` checks `broken` again under the lock, for a buyer who was
already queued when the failure happened.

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
network volume or a replica that must confirm the write. Without it a fast disk
can keep up with the offered rate, and then no queue forms: one rehearsal at
600 a second showed no tail. Step 14 runs without the wait, at full load, and
the lock shows there too. It is not a production setting.

The target for this section: `POST /reserve` has a p99 under 50 ms at 800
reservations a second, with no errors.

#### Slow, and the CPU is idle (step 8)

Predict first: the server has 2 CPUs and is offered 800 reservations a
second. If requests take seconds, how busy is the CPU?

Step 8 starts from the symptom: the reserve endpoint is slow while the
server is not busy. The lab samples the CPU and takes an 8 second profile
during an 800 a second load for 14 seconds. The server runs with
`-ledger global -commit-delay 2ms`, and `$RESERVE` is its reserve URL. The load
runs in the background, and the script prints its line at the end.

```bash
load -url "$RESERVE" -method POST -rate 800 -d 14s &
sleep 3
docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}' p20-05-srv
inside pprof -top -nodecount=8 /out/server 'http://127.0.0.1:6060/debug/pprof/profile?seconds=8' 2>/dev/null | grep -E -A10 "^Duration|^Showing"
wait
```

<!-- gate: output -->

```
p20-05-srv cpu=24.94% mem=84.79MiB / 512MiB
Duration: 8s, Total samples = 1.33s (16.62%)
Showing nodes accounting for 0.89s, 66.92% of 1.33s total
Showing top 8 nodes out of 225
      flat  flat%   sum%        cum   cum%
     0.64s 48.12% 48.12%      0.64s 48.12%  internal/runtime/syscall/linux.Syscall6
# ...
open rate=800  ok=5918 errors=5282 rps=247 ms: mean=5162.2 p50=5164.6 p99=9922.0 p99.9=9994.0 max=10000.8
```

The CPU is not the limit. `docker stats` shows 24.94%, where 100% is one CPU
and the container may use two. The profile holds 1.33 s of samples from 8 s,
and 48.12% of them are in the system call wrapper `Syscall6`. The requests
wait for something other than the CPU.

The load line needs care. The client counts an error for a request that
passes its 10 second timeout, or that falls due while 5,000 are already in
flight (`maxInFlight` in `load.go`). The output does not say which happened.
`rps` counts only successful requests and includes the drain after the 14
seconds, so it reads lower than the rate offered.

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
open rate=800  ok=6399 errors=1 rps=365 ms: mean=5103.9 p50=5345.7 p99=9427.7 p99.9=9501.0 max=9508.8
Showing nodes accounting for 7.84hrs, 100% of 7.84hrs total
Dropped 131 nodes (cum <= 0.04hrs)
Showing top 6 nodes out of 8
      flat  flat%   sum%        cum   cum%
   7.84hrs   100%   100%    7.84hrs   100%  sync.(*Mutex).Unlock
         0     0%   100%    7.84hrs   100%  github.com/bookstore-platform/faster.(*Ledger).Reserve
# ...
Showing nodes accounting for 9.07hrs, 100% of 9.07hrs total
Dropped 30 nodes (cum <= 0.05hrs)
Showing top 6 nodes out of 8
      flat  flat%   sum%        cum   cum%
   9.07hrs   100%   100%    9.07hrs   100%  sync.(*Mutex).Lock (inline)
         0     0%   100%    9.07hrs   100%  github.com/bookstore-platform/faster.(*Ledger).Reserve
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
open rate=800  ok=6400 errors=0 rps=356 ms: mean=5205.5 p50=5348.3 p99=9899.7 p99.9=9975.8 max=9984.3
2026/12/23 22:17:18 a request took 50ms: trace written to /data/flight.trace
# ...
70K /data/flight.trace
Showing nodes accounting for 18.47ms, 99.44% of 18.58ms total
Dropped 44 nodes (cum <= 0.09ms)
Showing top 8 nodes out of 84
      flat  flat%   sum%        cum   cum%
   13.83ms 74.43% 74.43%    13.83ms 74.43%  syscall.Fsync
# ...
Showing nodes accounting for 1519.75ms, 100% of 1519.84ms total
Dropped 11 nodes (cum <= 7.60ms)
Showing top 8 nodes out of 11
      flat  flat%   sum%        cum   cum%
  802.44ms 52.80% 52.80%   802.44ms 52.80%  runtime.chanrecv1
  717.31ms 47.20%   100%   717.31ms 47.20%  sync.(*Mutex).Lock
# ...
```

The syscall view puts 74.43% of the window's system call time in
`syscall.Fsync`. The sync view shows 717.31 ms of blocking in
`sync.(*Mutex).Lock` under `Ledger.Reserve`, and 802.44 ms in
`runtime.chanrecv1`, whose callers this output does not name. The trace covers
every goroutine in the window, so these totals are sums and not the time of one
request. A trace file also holds stacks from the whole program, so treat it
like a profile.

The larger part of each commit is missing from both views. The added 2 ms is a
sleep, and a sleeping goroutine is neither in a system call nor blocked on a
lock. Step 11 measures 390 commits a second with one lock, about 2.6 ms each,
so about three quarters of the time the lock is held is the deliberate wait.
Open the trace in `go tool trace` to see it.

#### Hold it for less, then split it (steps 11 and 11b)

Predict first: which of the two changes below gives the larger gain at 800
requests a second?

Step 11 tests two changes. `narrow` releases the lock before the wait.
`sharded` is `narrow` with the lock split into 16, one per group of titles.
Each is a value of `-ledger`, and the lab restarts the server for each. The
capacity runs use a closed loop of 64 clients, one run per mode. The rounds use
the open loop at 800 a second for 10 seconds.

Closed-loop capacity, in requests per second, was 390 for `global`, 10358 for
`narrow` and 10347 for `sharded`. At 800 offered, p99 in each of three rounds:

| Mode | Round 1 | Round 2 | Round 3 | Errors per round |
|---|---|---|---|---|
| `global` | about 9.9 s | about 9.9 s | about 9.9 s | 1,369 to 1,403 |
| `narrow` | 12.9 ms | 12.6 ms | 13.0 ms | none |
| `sharded` | 13.1 ms | 12.0 ms | 119.1 ms | none |

Against the target, `global` misses in every round, `narrow` meets it in three
of three and `sharded` in two of three. Round 3 of `sharded` is the exception:

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 10s
```

<!-- gate: output -->

```
open rate=800  ok=8000 errors=0 rps=800 ms: mean=12.8 p50=5.8 p99=119.1 p99.9=158.2 max=168.2
```

The median under `narrow` is 5.3 ms, about two commits: most buyers wait for
the `Sync` that is already running and then for their own. The lab did not
establish why that one `sharded` round had a p99 of 119.1 ms, and this chapter
does not guess. The split shows no gain here. Capacity is equal, and every
shard still waits for the same `commit` on the same file. Keep `narrow`: it
meets the target with less code.

Step 11b restarts the server with `-ledger narrow` and runs step 9's load
again:

```bash
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
contention mutex
```

<!-- gate: output -->

```
contention mutex
open rate=800  ok=6400 errors=0 rps=800 ms: mean=5.7 p50=5.3 p99=14.1 p99.9=28.6 max=37.3
Showing nodes accounting for 27.24s, 100% of 27.24s total
Dropped 68 nodes (cum <= 0.14s)
Showing top 6 nodes out of 9
      flat  flat%   sum%        cum   cum%
    27.24s   100%   100%     27.24s   100%  sync.(*Mutex).Unlock
         0     0%   100%     27.24s   100%  github.com/bookstore-platform/faster.(*Ledger).Reserve
         0     0%   100%     27.24s   100%  github.com/bookstore-platform/faster.(*Ledger).commit
```

Step 9's mutex profile totalled `7.84hrs`, and this one totals `27.24s`. The
waiting that is left is under `commit`: buyers queued for the shared `Sync`,
which is the wait for the disk itself. The same load now ends with no errors
and a p99 of 14.1 ms, inside the target.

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
 22:20:58 up 11 min,  0 users,  load average: 0.78, 0.92, 0.73
procs -----------memory---------- ---swap-- -----io---- -system-- -------cpu-------
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st gu
11  0      0 10596476 143320 4667640    0    0  1407 11803 14510   61 17  6 75  2  0  0
 0  0      0 10579424 143320 4668332    0    0     0  5416 28188 56139 19 13 68  1  0  0
 0  0      0 10553468 143320 4669108    0    0     0  5420 28734 56719 19 12 68  1  0  0
 8  0      0 10513148 143320 4669980    0    0     0  5540 27906 54073 19 13 68  1  0  0
               total        used        free      shared  buff/cache   available
Mem:           15982        1409       10266          49        4700       14572
Swap:           3071           0        3071
/proc/pressure/cpu:some avg10=7.49 avg60=4.33 avg300=4.72 total=50466370
/proc/pressure/cpu:full avg10=0.00 avg60=0.00 avg300=0.00 total=0
/proc/pressure/io:some avg10=2.58 avg60=2.42 avg300=1.87 total=22350550
/proc/pressure/io:full avg10=1.47 avg60=1.67 avg300=1.28 total=18203871
/proc/pressure/memory:some avg10=0.00 avg60=0.00 avg300=0.00 total=6
/proc/pressure/memory:full avg10=0.00 avg60=0.00 avg300=0.00 total=6
```

Memory was not short: 14572 MiB available and no swap in use. The first
`vmstat` row is an average since boot, except for the process and memory
columns, so skip its CPU figures. The next three rows show 68 percent idle. The
run queue column reads 11 at the first sample, then 0, 0 and 8. Both `some` and
`full` for I/O are above zero, so tasks waited on I/O. CPU `some` averages 7.49
over ten seconds. Read these before a profiler, because they show whether the
host is the limit. [Chapter 19.02][c1902] explains the files.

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
            973.18 msec task-clock
```

The runner has no hardware counters, so `cycles` and `instructions` are not
supported, and the profile below samples the software event `cpu-clock`. The
[perf security notes][perf-sec] describe what `perf_event_paranoid`
controls. Level 4 is Ubuntu's own and refuses all unprivileged use. The
upstream levels stop at 2.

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
     9.07%  [.] runtime.tryDeferToSpanScan
# ...
     2.77%  [.] reflect.Value.Elem
# ...
```

The two `perf record` status lines are skipped. The flat view spreads the
time over many small functions, so the children view is the one to read:

```bash
sudo perf report -i "$work/perf.data" --children -g none --sort sym 2>/dev/null | grep -E "faster\.|json\.Marshal$|gcBgMarkWorker$" | head -8
```

<!-- gate: output -->

```
    75.57%     0.00%  [.] github.com/bookstore-platform/faster.SummaryHandler.func1
    71.54%     0.50%  [.] github.com/bookstore-platform/faster.SummaryMaps
    11.59%     0.00%  [.] runtime.gcBgMarkWorker
```

`SummaryMaps` accounts for 72% of the samples once its callees are counted,
and the garbage collector's mark worker for 12%. The symbols resolve for the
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
@calls: 23001
@fsync_us:
# ...
[256, 512)         22889 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
# ...
@waited_us: 7416695
# ...
closed c=64    ok=41625 errors=0 rps=2598 ms: mean=24.6 p50=22.2 p99=116.1 p99.9=153.6 max=169.3
```

With `global`, 23,001 `fsync` calls took 7.42 seconds of an 8 second window.
One lock means the calls cannot overlap, so for most of the window the server
was waiting on the disk with the lock held.

The same command, run with `-ledger narrow` set on the server, gives:

<!-- gate: output -->

```
Attached 4 probes
# ...
@calls: 13303
@fsync_us:
# ...
[256, 512)         10390 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
# ...
@waited_us: 5515331
# ...
closed c=64    ok=431805 errors=0 rps=26986 ms: mean=2.4 p50=2.2 p99=5.1 p99.9=8.0 max=17.5
```

With `narrow` there are fewer calls, 13,303, and they took 5.52 seconds. They
still cannot overlap, because `commit` runs one `Sync` at a time, but each one
now covers many buyers: at 26986 requests a second, that is about 16
reservations for each `fsync`. Throughput is the figure that matters: 26,986
requests per second against 2,598, from the same host and the same load. This
is one run of each.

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
dropping every capability. The capability is not the only control: see the
note on Yama in [Production notes](#production-notes).

On macOS, steps 12 to 14 skip, because they need a Linux host. In a separate
trial that is not in the transcript, a privileged `debian:trixie-slim`
container in a Colima VM on the author's Mac attached bpftrace 0.23.2 to a
tracepoint and a kprobe, and recorded `cpu-clock` with perf 6.12. That shows
the tools attach there. It is not a profile of the server, and a privileged
container is not a form to use on a shared node.

### A Python handler that blocks its event loop (steps 15 to 17)

The scoring service is an asyncio server. Two endpoints share one event
loop: `score`, which scores a batch of rows against reference data, and
`healthz`, which does no scoring at all. A health check should answer in a
few milliseconds whatever the scoring endpoint is doing. Step 15 measures
whether it does.

The target for this section: `healthz` has a p99 under 10 ms at 50 requests a
second while `score` receives 15 a second.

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
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=52.0 p50=51.7 p99=60.2 p99.9=71.6 max=71.6
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=21.2 p50=18.1 p99=50.0 p99.9=57.9 max=57.9
```

The p50 of `score` is about 52 ms (51.7 ms in this run). The p99 of
`healthz` is 50.0 ms, five times the target. The health check does no scoring,
yet it waits about as long as a scoring request does. The cause is the event
loop. asyncio runs every coroutine on one thread. A handler that does CPU-bound
work holds that thread, so no other callback runs until the work returns. The
asyncio development guide says that blocking or CPU-bound code must not run on
the event loop: [asyncio development][asyncio-dev].

Do not expect debug mode to find this one. In debug mode asyncio logs
callbacks that run longer than `loop.slow_callback_duration`, 100 ms by
default, and the stall here is about 52 ms. The lab did not run debug mode.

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
         4009305 function calls (4001695 primitive calls) in 2.414 seconds

   Ordered by: internal time

   ncalls  tottime  percall  cumtime  percall filename:lineno(function)
     3003    0.851    0.000    2.060    0.001 statistics.py:1512(_ss)
  1501500    0.407    0.000    0.407    0.000 {method 'as_integer_ratio' of 'float' objects}
  1501500    0.357    0.000    0.764    0.000 statistics.py:1598(_exact_ratio)
       71    0.228    0.003    0.228    0.003 {built-in method builtins.compile}
   210210    0.079    0.000    0.079    0.000 {built-in method math.integer.gcd}
    78078    0.074    0.000    0.116    0.000 fractions.py:206(__new__)
    60060    0.073    0.000    0.150    0.000 fractions.py:794(_add)
```

The top rows name the cost. `statistics._ss` has 2.060 s of cumulative time
out of a 2.414 s run. `statistics._exact_ratio` is called 1501500 times, and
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
Error rate: 14.91
Profile Stats:
       nsamples   sample%   tottime (s)    cumul%   cumtime (s)  filename:lineno(function)
      1840/2158      35.8         1.840      42.0         2.158  statistics.py:1533(_ss)
      1277/1283      24.8         1.277      24.9         1.283  statistics.py:1536(_ss)
        917/923      17.8         0.917      17.9         0.923  statistics.py:1535(_ss)
        318/318       6.2         0.318       6.2         0.318  statistics.py:1608(_exact_ratio)
        165/233       3.2         0.165       4.5         0.233  statistics.py:1548(_ss)
        143/143       2.8         0.143       2.8         0.143  statistics.py:1534(_ss)
       100/5101       1.9         0.100      99.2         5.101  statistics.py:642(pstdev)
         92/185       1.8         0.092       3.6         0.185  statistics.py:1549(_ss)
         68/144       1.3         0.068       2.8         0.144  fractions.py:699(Fraction._operator_fallbacks.<locals>.forward)
          17/18       0.3         0.017       0.3         0.018  fractions.py:805(Fraction._add)
        16/5117       0.3         0.016      99.5         5.117  app.py:30(score_before)
          16/48       0.3         0.016       0.9         0.048  statistics.py:1552(_ss)
          15/23       0.3         0.015       0.4         0.023  <unknown file>:0(<unknown function>)
          14/14       0.3         0.014       0.3         0.014  fractions.py:803(Fraction._add)
          14/14       0.3         0.014       0.3         0.014  fractions.py:802(Fraction._add)
```

The attach works now. The tool also reports an error rate of 14.91, so read
the shares as approximate. Most of the samples sit in `statistics._ss` and
`statistics._exact_ratio`, and the cumulative time of
`app.py:30(score_before)` is 5.117 s of the 8 s sampled.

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

Step 17 makes one change. The scorer used to compute the mean and deviation of
the reference data for every feature of every row, 150 times for a 50-row
request. Now it computes them once, at start. A test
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
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=52.2 p50=51.7 p99=61.6 p99.9=74.4 max=74.4
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=22.3 p50=20.5 p99=51.9 p99.9=60.0 max=60.0

run 1, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=0.9 p50=1.0 p99=1.4 p99.9=3.1 max=3.1
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=0.8 p50=0.8 p99=1.4 p99.9=1.6 max=1.6

run 2, SCORER=before
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=52.2 p50=51.9 p99=55.5 p99.9=76.5 max=76.5
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=21.1 p50=19.0 p99=52.3 p99.9=52.7 max=52.7

run 2, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=1.0 p50=1.0 p99=1.6 p99.9=3.0 max=3.0
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=0.8 p50=0.8 p99=1.4 p99.9=1.6 max=1.6

run 3, SCORER=before
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=52.4 p50=51.8 p99=62.1 p99.9=78.1 max=78.1
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=22.2 p50=19.0 p99=52.5 p99.9=56.8 max=56.8

run 3, SCORER=after
$ py_load
score    open rate=15   ok=151 errors=0 rps=15 ms: mean=0.9 p50=0.9 p99=1.4 p99.9=2.7 max=2.7
healthz  open rate=50   ok=500 errors=0 rps=50 ms: mean=0.8 p50=0.8 p99=1.3 p99.9=2.6 max=2.6
```

The p99 of `score` falls from between 55.5 and 62.1 ms across the three runs
to between 1.4 and 1.6 ms. The p99 of `healthz` falls from between 51.9 and
52.5 ms to between 1.3 and 1.4 ms. The target of 10 ms was missed before and is
met after. The health check recovers because the loop no longer waits behind
the scoring work.

`run_in_executor` is the other option. The asyncio guide describes it as a way
to move blocking work off the loop: [asyncio development][asyncio-dev]. It
was not run here, so this chapter reports no numbers for it.

### Keep the gain (step 18)

A gain that nothing checks is lost at the next change. Step 18 locks it in
with [`regress_test.go`][regress], and sets the two kinds of limit
differently. A count limit sits at the measured value, because load does not
move it. A time limit is wide. The budget is 5 allocations per response, which
is what the new code makes with the Go version in the Dockerfile. A new Go
version can change the count, so update both together. The time limit is 2 ms,
on the best of 20 calls.

Predict first: run the same gate on the old code. Which of the two tests
fails?

```bash
offline 'PERF_TIME=1 faster.test -test.v -test.run "Budget|Limit" -impl=structs'
```

<!-- gate: output -->
```
=== RUN   TestSummaryAllocationBudget
    regress_test.go:26: 5 allocations per response, budget 5
--- PASS: TestSummaryAllocationBudget (0.01s)
=== RUN   TestSummaryTimeLimit
    regress_test.go:48: best of 20 took 131.069µs, limit 2ms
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
    regress_test.go:24: 12027 allocations per response, budget 5
--- FAIL: TestSummaryAllocationBudget (0.07s)
=== RUN   TestSummaryTimeLimit
    regress_test.go:48: best of 20 took 900.086µs, limit 2ms
--- PASS: TestSummaryTimeLimit (0.02s)
FAIL
exit=1
```

The allocation budget catches the old code at once: 12027 allocations against
a budget of 5. The time limit does not. The old code's best run took
900.086 µs, under the 2 ms limit. A wide time limit catches only large
regressions, and a tight one would fail for reasons that have nothing to do
with the code. A count does not move with the load on the machine, so counts
do the real work. A count of work done serves the same way: the exercise at
the end limits the number of writes.

The lock, the scorer and the load client's clock are held by work-count tests
that run when the images are built: a second buyer must be able to write while
a `Sync` waits, the new scorer must not call `pstdev`, and a client that is
made late must report the delay.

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
on kernels before 5.8 it can miss I/O errors. With `syncfs` in place the same
script gave a p50 of 1.90 s at 1 GiB and 1.89 s at 5 GiB, again 5 runs each:
the time no longer grows with the data.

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
p20-05-py cpu=0.00% mem=18.95MiB / 256MiB
p20-05-srv cpu=50.54% mem=79.55MiB / 512MiB
p20-05-srv memory peak over the run: 381 MiB
p20-05-py memory peak over the run: 35 MiB
```

<!-- gate: output -->
```
p20-05-py 183MB
p20-05-faster 1.77GB
some avg10=0.00 avg60=0.00 avg300=0.00 total=75
full avg10=0.00 avg60=0.00 avg300=0.00 total=60

finished after 879 s
```

The Go server peaked at 381 MiB and the scoring service at 35 MiB. The line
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
  with a workload, and delete any debug container when its run ends. Check
  `/proc/sys/kernel/yama/ptrace_scope` on your nodes, because the step 16b
  refusal depends on it. At 0, a container that runs as the same user and
  shares the process namespace needs no capability to read the service's
  memory. So also avoid `shareProcessNamespace`, and give each workload its own
  UID.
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
| Gate a gain in CI | Close count budget, wide time limit |

## Test your understanding

1. The `healthz` endpoint does no scoring, but its p99 was 50.0 ms. What
   causes that, and where in the code would you look first?

    <details><summary>Show answer</summary>

    A CPU-bound handler holds the one event loop thread, so the health check
    waits behind it. Look for work that runs without an `await`.

    </details>

2. Debug mode is on in staging and logs nothing for the scoring handler. Why,
   and what should the alert watch instead?

    <details><summary>Show answer</summary>

    The stall is about 52 ms, under the 100 ms debug threshold. Alert on the
    handler's p99 instead.

    </details>

3. A debug container runs as root with CAP_SYS_PTRACE and shares the process
   namespace with the service. What can an attacker who controls that
   container do to the service, and which capability allows it?

    <details><summary>Show answer</summary>

    It can read the service's memory, which may hold request data and loaded
    credentials, and it can write that memory to change what the service does.
    `CAP_SYS_PTRACE` allows both: [capabilities(7)][caps].

    </details>

4. Why must the cProfile run be separate from the timed run?

    <details><summary>Show answer</summary>

    The tracing profiler adds overhead to every call, so its timings do not
    match the timed run.

    </details>

5. The old code passed the 2 ms time limit. What does that say about what a
   time limit can catch?

    <details><summary>Show answer</summary>

    A wide time limit catches only large regressions. A count limit does not
    move with load, so it can be set close enough to catch small ones.

    </details>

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
    export_test.go:77: 10000 rows: 40000 writes to the destination, 24.8ms into a file
    export_test.go:79: target: at most 100 writes to the destination, got 40000
    export_test.go:82: target: at most 10ms, took 24.763558ms
--- FAIL: TestTarget (0.03s)
FAIL
FAIL    rebuild 0.035s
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
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51449849211
[rerun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51496301354
[earlier-rerun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51493890617
[b-loop]: https://pkg.go.dev/testing#B.Loop
[go126]: https://go.dev/doc/go1.26
[go127]: https://go.dev/doc/go1.27
[gcguide]: https://go.dev/doc/gc-guide
[benchstat]: https://pkg.go.dev/golang.org/x/perf/cmd/benchstat
[vfs-err]: https://www.kernel.org/doc/html/latest/filesystems/vfs.html#handling-errors-during-writeback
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
