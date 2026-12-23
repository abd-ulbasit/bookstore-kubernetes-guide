#!/usr/bin/env bash
# Checks the exercise in a container built by the lab (keep it with LAB_KEEP=1).
#   check.sh            checks rebuild/export.go as it is
#   check.sh DIR        checks DIR/export.go in its place
# It passes when the target is met, the output is unchanged and errors are
# still returned. The source goes in on standard input: nothing is mounted.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=${1:-$here}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/export_test.go" "$src/export.go" "$tmp/"
tar -C "$tmp" -cf - export.go export_test.go | docker run -i --rm --network none \
  --user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --read-only \
  --tmpfs /tmp:exec,size=1g --memory 1536m -e REBUILD_TARGET=1 p20-05-faster sh -c '
    mkdir /tmp/w && cd /tmp/w && tar -xf - && go mod init rebuild 2>/dev/null &&
    { go test -count=1 -v . >out 2>&1; rc=$?; grep -v "^=== " out; exit $rc; }'
