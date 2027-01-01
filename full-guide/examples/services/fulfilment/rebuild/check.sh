#!/usr/bin/env bash
# Acceptance checks for the return. Usage: check.sh [DIR], where DIR holds
# returns.go; without DIR the shipped one is checked. It needs docker and no
# cluster: the SDK's test environment skips the 30 days.
set -euo pipefail
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
here=$(cd "$(dirname "$0")" && pwd)
module=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp -R "$module/." "$work/"
cp "$here/returns_check_test.go" "$work/"
[ $# -eq 0 ] || cp "$1/returns.go" "$work/returns.go"
if docker build --progress=plain --no-cache-filter rebuild --target rebuild "$work" >"$work/log" 2>&1; then
  result=PASS code=0
else
  result=FAIL code=1
fi
grep -oE -- '--- (PASS|FAIL): TestReturn[A-Za-z0-9]+' "$work/log" | sed 's/^--- //' ||
  { tail -20 "$work/log"; echo "FAIL: it did not build"; exit 1; }
echo "$result"
exit $code
