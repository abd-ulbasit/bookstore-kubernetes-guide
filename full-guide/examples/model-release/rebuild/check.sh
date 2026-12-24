#!/usr/bin/env bash
# "Rebuild it": the acceptance checks for pause and resume, then every other
# test, against the module in the directory given (default: this one's parent).
cd "${1:-$(dirname "$0")/..}" || exit 2
cp rebuild/pause_test.go internal/release/zz_pause_test.go || exit 2
trap 'rm -f internal/release/zz_pause_test.go' EXIT
go test -count=1 -tags rebuild -run 'Pause' ./internal/release/ && go test ./internal/... && echo "rebuild: PASS"
