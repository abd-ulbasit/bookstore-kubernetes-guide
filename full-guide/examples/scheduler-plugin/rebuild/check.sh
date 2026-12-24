#!/usr/bin/env bash
# "Rebuild it": the acceptance checks, then every other test, against the module
# in the current directory (or in the directory given).
cd "${1:-$(dirname "$0")/..}" || exit 2
go test -tags rebuild -run 'Reservation' ./internal/gpuwhole/ && go test ./internal/... && echo "rebuild: PASS"
