#!/usr/bin/env bash
# Appendix G gauntlet, the pairs of shift mode, each one played. Tier A (kind).
# It names pairs of faults and applies their fixes: do not read on if you want
# to play.
#
#   bash g-gauntlet-shift-pairs.sh [FIRST:SECOND ...]
#
# With no argument it takes SHIFT_PLAY, and with that unset every pair of
# shift.sh, which is too many for one runner job of 60 minutes: a pair takes
# about 20 minutes, so give each job two.
#
# What it shows. Each pair is played twice in a shift with a short minute, the
# first fix first and then the second fix first: first fault, page, second
# fault, one fix, and the shift must still be "not fixed" with an alert firing;
# the other fix, and it must be "fixed"; reset must reach known-good. So each
# fault alone is seen to hold the shift open. The false alarm comes early in
# every play, and must fire only for its own traffic and resolve.
#
# What it creates: the cluster and the image of g-gauntlet-shift.sh, both under
# the same rules.
set +e

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet-shift-rec.sh"
PAIRS=${*:-${SHIFT_PLAY:-$SHIFT_PAIRS}}
MINUTE=10

# The alerts alone, without the changes behind them.
alerts_of_shift() { awk -F'\t' '$2 ~ /^(inject|page|clear|surge)/ {print $1 - t0, $2, $3} $2=="start" {t0=$1}' "$G_HOME/shift/timeline"; }

# play A B FIRSTFIX SECONDFIX
play() {
  local a=$1 b=$2 x=$3 y=$4 seed
  echo "## pair $a:$b, fixing $x first"
  if [ "$SECONDS" -gt 2700 ]; then fail "pair $a:$b, $x first: skipped (time budget)"; return; fi
  seed=$(seed_for "$a" "$b" 5 13 3 8) || { fail "no seed for $a:$b"; return; }
  : > "$PLOG"
  g_timer_start
  pager_start "$seed"
  g_wait 120 shift_has inject1 || fail "pair $a:$b: the first fault was not made"
  g_wait 300 paged 1 || fail "pair $a:$b: the first fault did not page"
  g_timer_lap "first page"
  g_wait 300 second_in || fail "pair $a:$b: the second fault was not made"
  sleep 60
  g_timer_lap "second fault and a minute more"
  echo "## the fix of $x"
  "fix_$x"
  sleep 100
  if g_wait 120 real_firing; then echo "noticed: an alert fires with only the fault of $y left"; else fail "pair $a:$b: after the fix of $x no alert fires for $y"; fi
  alerts_of_shift
  echo "## check with one fault left (expected: not fixed)"
  h shift check; [ $? -eq 1 ] || fail "pair $a:$b: check passed with the fault of $y left"
  g_timer_lap "one fault left, checked"
  echo "## the fix of $y"
  "fix_$y"
  echo "## check (expected: fixed)"
  if ! h shift check; then
    echo "not yet; once more in two minutes"; sleep 120
    h shift check || { fail "pair $a:$b, $x first: not fixed after both fixes"; alerts_of_shift; kubectl -n g-app get pods; }
  fi
  g_timer_lap "both fixed"
  alerts_of_shift
  # The false alarm rule fires only while the surge runs, never from a fault.
  awk -F'\t' '$2=="surge" {s=$1} $2=="page" && $3=="BookReadRateHigh" && (!s || $1<s) {bad=1} END {exit bad}' "$G_HOME/shift/timeline" ||
    fail "pair $a:$b: the rule on the read rate fired without the surge"
  # With the faults in place it still has to fire for its traffic, and resolve.
  { grep -q "	page	$SHIFT_FALSE" "$G_HOME/shift/timeline" && grep -q "	clear	$SHIFT_FALSE" "$G_HOME/shift/timeline"; } ||
    fail "pair $a:$b: the false alarm did not both fire and resolve"
  h reset || fail "pair $a:$b: reset did not reach known-good"
  wait "$PAGER_PID" 2>/dev/null; PAGER_PID=
  pager_shows
  g_timer_lap "play $a:$b, $x first"
}

setup
for pair in $PAIRS; do
  case " $pair " in *[0-9]:[0-9]*) ;; *) fail "not a pair: $pair"; continue ;; esac
  a=${pair%:*} b=${pair#*:}
  play "$a" "$b" "$a" "$b"
  play "$a" "$b" "$b" "$a"
done
finish
