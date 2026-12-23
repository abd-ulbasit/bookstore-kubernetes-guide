# Make it faster: code

Chapter 20.05. The lab script `../../security-lab/labs/20-05.sh` runs all of it.

- `orders.go`, `summary_maps.go`, `summary_structs.go`: the report endpoint
  before and after. `summary_append.go` is the half-way step, so the two
  changes can be measured apart. `summary_test.go` holds the output equal.
- `ledger.go`: reservations with a journal, with the lock held three ways.
- `server.go`, `cmd/server`: the service. Profiles are on loopback only.
  `-commit-delay` makes each journal sync slower on purpose.
- `load.go`, `cmd/load`: closed-loop and open-loop load.
- `vacuous_test.go`: two benchmarks that measure nothing, and their repairs.
- `regress_test.go`: the regression gate. Exact limits for allocations, a wide
  limit for time (`PERF_TIME=1`).
- `py/`: the scoring service, standard library only.
- `bpf/fsync.bt`: times the fsync calls of one process.
- `rebuild/`: the exercise. Run the lab with `LAB_KEEP=1`, edit `export.go`,
  run `check.sh`. `answer/` holds a sealed answer, base64 encoded so you do not
  read it by accident.

The `-impl` test flag picks the implementation, so one test binary can run
before and after in turn: `go test -run '^$' -bench 'Summary$' -args -impl=maps`.
