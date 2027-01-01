#!/usr/bin/env bash
# "Rebuild it": the acceptance check, then every other preflight test, against
# the module in the current directory (or in the directory given).
cd "${1:-$(dirname "$0")/..}" || exit 2
go test -tags rebuild -run EveryRenderedImage ./internal/preflight/ && go test ./internal/preflight/ && echo "rebuild: PASS"
