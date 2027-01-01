# flags: feature flags and dark launches (chapter 15.08)

A very small book search service with an old and a new engine, both in one
binary. The [OpenFeature](https://openfeature.dev/) Go SDK reads the flags in
`flags.json` through the flagd provider. `flags probe` is the client the lab
measures with, and `flaglint` is the check a build runs on the flag file.

```sh
go test ./...
go run ./cmd/flaglint -flags flags.json .
```

The whole lab, on a kind cluster:
`bash full-guide/examples/security-lab/labs/15-08.sh`.
