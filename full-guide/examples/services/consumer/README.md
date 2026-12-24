# Order consumer: code

Chapter 20.07. The lab script `../../security-lab/labs/20-07.sh` runs all of it.

- `consume.go`, `batch.go`: the poll loop, a fixed number of workers
  (records of one key share one), which offsets may be committed, pause on an outage, shutdown.
- `errors.go`, `retry.go`, `deadletter.go`: temporary, bad or down; bounded
  attempts; what a dead letter carries.
- `lag.go`, `replay.go`, `alerts.yaml`: lag in messages and seconds, measured
  from outside; a rate-limited replay with a dry run
  that writes only to the topics named in `-sources` or `REPLAY_SOURCES`; three alerts.
- `event.go`, `schema/`, `testdata/`: the schema of each release and the
  compatibility tests.
- `rebuild/`: delayed retry, the exercise. Run the lab with `LAB_KEEP=1`, edit a
  copy of `delayed.go`, run `rebuild/check.sh DIR`. `answer/` holds a sealed
  answer, base64 encoded so you do not read it by accident.

The tests need no broker container and no database: `go test -race ./...`.
