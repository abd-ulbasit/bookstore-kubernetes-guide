#!/usr/bin/env bash
# Appendix G gauntlet, recording pack shift: shift mode of the app pack. Tier A
# (kind). It plays two faults and applies their fixes: do not read on if you
# want to play.
#
# What it shows. The tests of shift mode that need no cluster and the unit
# tests of the alert rules. Then one whole shift with a short minute: the pager
# runs in the background of this script, which plays the person on call. Both
# faults land, the person reads and notes, repairs one and is told "not fixed",
# repairs the other, reads the alert that needs no action and closes it, checks,
# ends the shift, and fills in the report until the review passes. Then a second
# shift: its pager is stopped and started again, which resumes it, and it is
# given up with reset. g-gauntlet-shift-pairs.sh plays every pair.
#
# What it creates. Its own kind cluster, pg-gauntlet, in a state directory of
# its own under the home directory, as the other recording scripts of the pack
# do. One image, gauntlet/app-orders:1, stays in the Docker image store after
# the run. The cluster is deleted at the end and again on exit. Nothing here
# reaches a cloud account. No password or key is printed. It refuses a remote
# Docker engine.
set +e

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet-shift-rec.sh"
# The same digest as APP_PROM in g-gauntlet/app-base.sh.
PROM=quay.io/prometheus/prometheus@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438
MINUTE=20
A=46 B=41

# What a caller has felt over the last 45 seconds, as one condition: the answer
# is empty unless the whole traffic arrived and met the target.
in_target() {
  kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 '(sum(rate(load_requests_total{route="orders"}[45s])) >= 50) and on() (sum(increase(load_requests_total{route="orders",code="201"}[45s])) / sum(increase(load_requests_total{route="orders"}[45s])) >= 0.99) and on() (sum(increase(load_requests_total{route="books",code="200"}[45s])) / sum(increase(load_requests_total{route="books"}[45s])) >= 0.99) and on() (histogram_quantile(0.95, sum by (le) (rate(load_request_duration_seconds_bucket{route="orders"}[45s]))) < 0.5)' 2>/dev/null | grep -q '=>'
}
not_false_firing() { ! false_firing; }

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
bash --version | head -1
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: the tests that need no cluster, and the unit tests of the alert rules'
g_each <<'CMD'
bash "$here/g-gauntlet-shift-test.sh" || echo 'FAILED: shift tests'
docker run --rm --network none -v "$here/g-gauntlet/app:/w:ro" -w /w --entrypoint promtool "$PROM" test rules rules_test.yml || echo 'FAILED: rule tests'
CMD
bash "$here/g-gauntlet-shift-test.sh" >/dev/null 2>&1 || FAILS=$((FAILS+1))
docker run --rm --network none -v "$here/g-gauntlet/app:/w:ro" -w /w --entrypoint promtool "$PROM" test rules rules_test.yml >/dev/null 2>&1 || FAILS=$((FAILS+1))

setup

echo '## step 3: the shift starts (a minute of the shift is 20 seconds in this recording)'
SEED=$(seed_for "$A" "$B" 5 13 44 45) || { fail "no seed"; finish; }
pager_start "$SEED"
g_wait 60 shift_exists || fail "the shift did not start"
echo '## the other commands refuse while a shift runs (expected: exit 2 each)'
expect 2 inject 41
expect 2 blind
expect 2 check
g_wait 180 shift_has inject1 || fail "the first fault was not made"
g_wait 300 paged 1 || fail "the first fault did not page"
sleep 15
pager_shows
: > "$PLOG"
h shift note 'paged; looking at the callers, then at the logs of orders' || fail "note"
"diag_$A"

# Nothing to print here: the second fault comes while alerts are firing, and
# whether it pages anew is the harness's business, not this script's.
echo '## the shift goes on while the first problem is still open'
g_wait 400 second_in || fail "the second fault was not made"
sleep 60
if [ -s "$PLOG" ]; then pager_shows; else echo "(the pager has printed nothing new)"; echo; fi
: > "$PLOG"

echo '## the first repair'
"fix_$A"
h shift note 'first repair applied; watching the alerts' || fail "note"
sleep 100
g_wait 120 real_firing || fail "no alert is left for the second fault"
pager_shows
: > "$PLOG"
echo '## check (expected: not fixed)'
h shift check; [ $? -eq 1 ] || fail "check passed with one fault left"

echo '## the second problem'
h shift note 'still not fixed after the first repair; reading again' || fail "note"
"diag_$B"
echo '## the second repair'
"fix_$B"
h shift note 'second repair applied' || fail "note"

echo '## the alert that needs no action'
g_wait 600 false_firing || fail "the false alarm did not fire"
# Long enough for the 45 seconds that are measured to hold only the surge.
sleep 30
false_firing || fail "the false alarm resolved before it was read"
pager_shows
: > "$PLOG"
g_each <<'CMD'
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'sum by (route, code) (rate(load_requests_total[45s]))'
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'histogram_quantile(0.95, sum by (le, route) (rate(load_request_duration_seconds_bucket[45s])))'
CMD
if in_target; then echo "check: callers are inside the target while the alert fires: ok"; else fail "callers were not inside the target during the false alarm"; fi
echo
[ "$(shift_active)" = "$SHIFT_FALSE" ] || fail "another alert was firing with the false alarm: $(shift_active | tr '\n' ' ')"
h shift close BookReadRateHigh 'more reads of books; every one is answered, and as fast as before' || fail "close"
g_wait 400 not_false_firing || fail "the false alarm did not resolve by itself"
pager_shows
: > "$PLOG"

echo '## check, then end'
h shift check || fail "check did not say fixed"
h shift end || fail "end did not say fixed"
wait "$PAGER_PID" 2>/dev/null; PAGER_PID=
pager_shows
: > "$PLOG"

echo '## the report: reviewed blank, then filled in'
REPORT=$(cat "$G_HOME/shift/report-path")
printf '$ cat REPORT\n'; cat "$REPORT"; echo
printf '$ g-gauntlet.sh shift review REPORT\n'; bash "$H" shift review "$REPORT"; rc=$?; echo "(exit $rc)"; echo
[ "$rc" -eq 1 ] || fail "a blank report passed the review"
# The recording fills every placeholder with stand-in words and a number.
python3 -I -c 'import re,sys; p=sys.argv[1]; s=open(p).read(); open(p,"w").write(re.sub(r"<fill[^>]*>", "stand-in words of the recording, 12 orders", s))' "$REPORT"
printf '$ g-gauntlet.sh shift review REPORT\n'; bash "$H" shift review "$REPORT"; rc=$?; echo "(exit $rc)"; echo
[ "$rc" -eq 0 ] || fail "a filled report did not pass the review"

echo '## reset'
h reset || fail "reset did not reach known-good"

echo '## step 4: another shift, interrupted, resumed and given up'
SEED=$(seed_for 43 44 5 30 30 45) || { fail "no seed"; finish; }
pager_start "$SEED"
g_wait 180 shift_has inject1 || fail "given up: the first fault was not made"
g_wait 300 paged 1 || fail "given up: the first fault did not page"
sleep 15
h shift note 'paged; taking over from here after a break' || fail "note"
schedule=$(cat "$G_HOME/shift/schedule")
printf '(Ctrl-C in terminal one)\n'
pager_stop
pager_shows
: > "$PLOG"
sleep 30
pager_start
sleep 20
pager_shows
: > "$PLOG"
[ "$(cat "$G_HOME/shift/schedule")" = "$schedule" ] || fail "resuming changed the schedule"
[ "$(awk -F'\t' '$2=="inject1"' "$G_HOME/shift/timeline" | wc -l | tr -d ' ')" = 1 ] || fail "resuming made the first fault again"
[ "$(awk -F'\t' '$2=="start"' "$G_HOME/shift/timeline" | wc -l | tr -d ' ')" = 1 ] || fail "resuming started a new shift"
echo '## given up: reset, with the fault still in place'
h reset || fail "reset did not give the shift up and reach known-good"
wait "$PAGER_PID" 2>/dev/null; PAGER_PID=
pager_shows
expect 2 shift note 'nothing to add this to'
[ ! -e "$G_HOME/shift" ] || fail "reset left the state of the shift"
finish
