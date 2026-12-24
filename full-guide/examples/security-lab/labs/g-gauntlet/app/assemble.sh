#!/usr/bin/env bash
# Put together the program the app pack builds: a copy of the orders service
# with the pack's files added and one line in main.go. app-base.sh runs this
# for the image, and CI runs it to compile the same program.
#
#   assemble.sh ORDERS_DIR OUT_DIR     OUT_DIR is replaced
set -eu
src=$1 out=$2
app=$(cd "$(dirname "$0")" && pwd)

rm -rf "$out"
mkdir -p "$out/cmd/depot"
cp -R "$src"/. "$out"/
cp "$app"/*.go "$out"/
cp "$app/depot/main.go" "$out/cmd/depot/"
# The image build cannot start from the pack's directory, so the file does not
# carry this name there.
cp "$app/orders-app.dockerfile" "$out/Dockerfile"
# The one line. Fail if the place for it is gone or is no longer unique.
awk '{print} /^\ts := newServer\(cfg, log, db\)$/ {print "\tappInstall(s, db, log)"; n++} END {exit n != 1}' "$src/main.go" > "$out/main.go" || {
  echo "g-gauntlet: examples/services/orders/main.go no longer has the line the pack adds to" >&2
  exit 1
}
