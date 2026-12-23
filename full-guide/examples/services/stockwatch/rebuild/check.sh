#!/usr/bin/env bash
# Does a watcher miss a change when the server is killed and started again?
# Usage: check.sh DIR, where DIR holds the main package of the watcher. The
# watcher takes -addr and -certs, reconnects by itself and prints one line
# "BOOK REVISION" for each change it receives.
#
# It builds the server and the watcher, makes throwaway certificates, starts the
# server with a change log, starts the watcher, kills the server with SIGKILL,
# starts it again on the same log and waits for the feed to stop. It passes when
# the watcher printed every revision of every book, from the first one it saw to
# the last one in the log. A revision printed twice is allowed.
set -euo pipefail

[ $# = 1 ] && [ -f "$1/main.go" ] || { echo "usage: check.sh DIR (with main.go)" >&2; exit 2; }
client=$(cd "$1" && pwd)
module=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
# The watcher is built inside the module, so that its imports resolve.
build=$(mktemp -d "$module/.check-XXXXXX")
server='' watcher=''
cleanup() {
  [ -z "$watcher" ] || kill -9 "$watcher" 2>/dev/null || true
  [ -z "$server" ] || kill -9 "$server" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$work" "$build"
}
trap cleanup EXIT

cp "$client"/*.go "$build/"
(cd "$module" && go build -o "$work/" ./cmd/stockwatch ./cmd/stockctl ./cmd/labca && go build -o "$work/watcher" "$build") ||
  { echo "FAIL: it does not build"; exit 1; }
"$work/labca" "$work/certs"

addr=127.0.0.1:${CHECK_PORT:-7543}
last=1500 # the change number at which the feed stops
serve() {
  "$work/stockwatch" -certs "$work/certs" -policy "$module/policy.json" -listen "$addr" \
    -health 127.0.0.1:0 -log "$work/changes" -slow end -feed 100 -feed-max "$last" 2>>"$work/server.log" &
  server=$!
  for _ in $(seq 1 50); do
    "$work/stockctl" -certs "$work/certs" -addr "$addr" get book-001 >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  echo "FAIL: the server did not start"; tail -5 "$work/server.log"; exit 1
}

serve
"$work/watcher" -addr "$addr" -certs "$work/certs" >"$work/seen" 2>"$work/watcher.log" &
watcher=$!
sleep 4
kill -9 "$server"; wait "$server" 2>/dev/null || true
before=$(wc -l <"$work/seen" | tr -d ' ')
echo "the watcher had printed $before lines when the server was killed"
sleep 1
serve
for _ in $(seq 1 120); do
  grep -q "\"seq\":$last," "$work/changes" && break
  sleep 0.5
done
sleep 3 # for the watcher to catch up
kill "$watcher" 2>/dev/null || true; wait "$watcher" 2>/dev/null || true; watcher=''

# The log is the truth. Its lines look like {"seq":7,"book":"book-002",...,"rev":3,...}
sed -n 's/.*"book":"\([^"]*\)".*"rev":\([0-9]*\).*/\1 \2/p' "$work/changes" >"$work/log"
awk -v before="$before" '
  FILENAME == ARGV[1] { newest[$1] = $2; next }
  NF == 2 {
    seen[$1 " " $2] = 1
    if (!($1 in first) || $2 + 0 < first[$1]) first[$1] = $2 + 0
    if (FNR <= before) early[$1] = 1
  }
  END {
    for (book in newest) {
      if (!(book in early)) { printf "%s: not watched before the restart\n", book; missed++; continue }
      for (r = first[book]; r <= newest[book]; r++) if (!((book " " r) in seen)) missed++
      books++
    }
    printf "books watched across the restart: %d, changes missed: %d\n", books, missed
    exit (missed > 0 || books == 0)
  }' "$work/log" "$work/seen" && echo PASS || { echo FAIL; exit 1; }
