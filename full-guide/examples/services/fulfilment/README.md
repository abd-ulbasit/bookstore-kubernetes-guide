# fulfilment

The example program of chapter 20.08: one order process as a plain service
(`naive.go`) and as a Temporal workflow (`order.go`), its activities, a fake
payment and shipping provider that counts every call, and the driver the lab
measures them with.

```sh
go test ./...                              # workflow tests and a replay test
REPLAY_RELEASE=v2-unpatched go test -run Replay   # fails on purpose
```

`returns.go` is the exercise, unwritten; `rebuild/check.sh` checks a copy of it
and `rebuild/answer/` holds one solution, base64 encoded.

`broken/` holds workflow code that is wrong on purpose.
`testdata/` holds histories exported from a development server, with the
worker identities replaced. The lab is
`../../security-lab/labs/20-08.sh`.
