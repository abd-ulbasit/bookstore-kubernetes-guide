#!/usr/bin/env bash
# Fails when gen/ is not what the .proto files produce. Run it from anywhere.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
buf generate -o "$tmp"
if ! diff -ru gen "$tmp/gen"; then
  echo "gen/ is out of date: run 'buf generate' and commit the result" >&2
  exit 1
fi
echo "gen/ matches the .proto files"
