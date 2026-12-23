# Unfamiliar programs

Code for chapter 20.06, "Changing and reviewing code you did not write". Treat
all of it as untrusted until you have read it, and run it with `box.sh`.

| Path | What |
|---|---|
| `quota/`, `batchworker/` | programs 1 and 2, worked through in the chapter |
| `routes/`, `readiness/`, `billing/`, `export/` | programs 3 to 6, exercises |
| `retention/`, `patches/` | a program and four proposed changes to review |
| `gate/` | a check for changes that weaken tests or touch protected paths |
| `history.sh`, `quota/history/` | the history of program 1 |
| `check.sh`, `sealed/` | hidden tests and answers; do not decode before trying |
| `tools/` | the toolbox image, with pinned and verified tools |

Each program has a `SYMPTOM.md`: what a user reported. Every program's own tests
are green. Work on a copy:

    cp -R . ~/unfamiliar-work
    ./box.sh build
    ./box.sh go ~/unfamiliar-work go test -race ./...
    ./check.sh 3 ~/unfamiliar-work

## Write a seventh program

Write a small program with a fault of your own, then give it to someone else.
Its directory holds `go.mod`, `SYMPTOM.md` (what a user would say, not the
cause), a package `program/` with tests that pass, `sealed.b64` (a base64 test
that fails because of the fault) and `wrong.patch` (a change that passes the
visible tests and does not fix it). `./check.sh own DIR` checks all four
properties.
