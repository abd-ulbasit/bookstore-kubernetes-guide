#!/usr/bin/env bash
# Appendix G gauntlet, tests of shift mode that need no cluster: the schedule
# from a seed, the state and the refusals, resume after an interrupt, the
# timeline, the order of the verdict, the end numbers and the review of a
# report. The functions that touch a cluster are replaced. It runs with bash
# 3.2 and later and needs python3. Like shift.sh, it gives answers away.
#
#   bash g-gauntlet-shift-test.sh      exit 0 if every test passes
set +e

here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/g-shift-test.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
export G_HOME="$T/g-gauntlet-test"
. "$here/g-gauntlet/lib.sh"
. "$here/g-gauntlet/shift.sh"

FAILS=0 COUNT=0
ok() { # DESCRIPTION COMMAND...
  local d=$1; shift
  COUNT=$((COUNT + 1))
  if "$@"; then return 0; fi
  FAILS=$((FAILS + 1)); echo "FAILED: $d"
}
has() { case "$1" in *"$2"*) return 0 ;; esac; echo "  wanted: $2"; echo "  got: $1"; return 1; }
hasnot() { case "$1" in *"$2"*) echo "  not wanted: $2"; return 1 ;; esac; }
eq() { [ "$1" = "$2" ] || { echo "  got '$1', wanted '$2'"; return 1; }; }

# --- what stands in for the cluster --------------------------------------------

NOW=1000000
CHANGES="$T/changes"
FIRING="$T/firing"   # lines: NAME
FAULT_RC=0 TARGET_RC=0 CAUSE_A=0 LOADID="1 a"
shift_now() { echo "$NOW"; }
shift_sleep() { :; }
need_cluster() { G_PACK=app; }
refuse() { echo "g-gauntlet: $*" >&2; exit 2; }
in_prepped() { return 0; }
g_reg_get() { echo "title of $1"; }
app_dir() { echo "$G_HOME/work/app"; }
app_serving() { return 0; }
app_no_alerts() { return 0; }
for n in 41 42 43 44 45 46; do
  eval "shift_fault_$n() { echo \"fault $n \$1\" >> \"$CHANGES\"; return \$FAULT_RC; }"
  eval "s${n}_cause_gone() { echo \"cause $n\" >> \"$CHANGES\"; return \$CAUSE_A; }"
done
s45_reset() { echo "reset" >> "$CHANGES"; }
shift_surge() { echo "surge $1" >> "$CHANGES"; }
shift_load_id() { echo "$LOADID"; }
shift_alerts() { local n; while read -r n; do [ -n "$n" ] && printf '%s\t%s\tsummary of %s\n' "$n" "$NOW" "$n"; done < "$FIRING"; return 0; }
shift_prom_alerts() { cat "$FIRING"; }
shift_failed_share() { echo 0.025; }
app_target_met() { echo "measured line" > "$(app_dir)/last-check.log"; return $TARGET_RC; }

fire() { printf '%s\n' "$@" > "$FIRING"; [ $# -gt 0 ] || : > "$FIRING"; }
fresh() {
  rm -rf "$G_HOME"; mkdir -p "$G_HOME/shift" "$G_HOME/work/app"
  NOW=1000000 FAULT_RC=0 TARGET_RC=0 CAUSE_A=0 LOADID="1 a"
  : > "$CHANGES"; : > "$G_HOME/shift/timeline"; fire
}
# A running shift with a known schedule: pair 41:43, first fault after 120 s,
# second 600 s after the first page, false alarm after 300 s, minute 60.
begin() { fresh; echo "41 43 120 600 300 60" > "$G_HOME/shift/schedule"; shift_ev start; shift_set_state running; shift_load; }
at() { NOW=$((1000000 + $1)); }
kinds() { awk -F'\t' '{printf "%s ", $2}' "$G_HOME/shift/timeline"; }

# --- the schedule --------------------------------------------------------------

ok "a seed gives the same shift twice" eq "$(shift_schedule 7 60)" "$(shift_schedule 7 60)"
bad=0 seen=""
for seed in $(seq 1 80); do
  read -r a b d1 d2 tf <<<"$(shift_schedule "$seed" 60)"
  case " $SHIFT_PAIRS " in *" $a:$b "*) ;; *) bad=1 ;; esac
  [ "$d1" -ge 120 ] && [ "$d1" -le 600 ] && [ "$d2" -ge 600 ] && [ "$d2" -le 1800 ] && [ "$tf" -ge 180 ] && [ "$tf" -le 2700 ] || bad=1
  case " $seen " in *" $a:$b "*) ;; *) seen="$seen $a:$b" ;; esac
done
ok "80 seeds stay inside the pairs and the times" eq "$bad" 0
ok "80 seeds draw every pair" eq "$(echo $seen | wc -w | tr -d ' ')" "$(echo $SHIFT_PAIRS | wc -w | tr -d ' ')"
read -r a b d1 d2 tf <<<"$(shift_schedule 7 60)"
read -r a2 b2 e1 e2 ef <<<"$(shift_schedule 7 6)"
ok "a shorter minute shortens every wait and keeps the pair" eq "$a2 $b2 $((e1 * 10)) $((e2 * 10)) $((ef * 10))" "$a $b $d1 $d2 $tf"
for pair in $SHIFT_PAIRS; do
  a=${pair%:*} b=${pair#*:}
  case "$a $b" in "41 42"|"42 41"|"41 44"|"44 41"|"42 44"|"44 42"|"45 46") ok "the pair $pair collides" false ;; esac
done
S_MIN=60; ok "the surge lasts six minutes" eq "$(shift_surge_len)" 360
S_MIN=6; ok "the surge is never shorter than the rule needs" eq "$(shift_surge_len)" 150

# --- the schedule being carried out, alerts and the timeline ---------------------

begin
at 119; shift_tick >/dev/null
ok "nothing is changed before its time" eq "$(cat "$CHANGES")" ""
at 120; out=$(shift_tick)
ok "the first fault is made" eq "$(cat "$CHANGES")" "fault 41 1"
ok "the pager says nothing about it" eq "$out" ""
at 200; fire OrdersErrorRatioHigh; out=$(shift_tick)
ok "a firing alert is printed" has "$out" "FIRING    OrdersErrorRatioHigh"
at 210; out=$(shift_tick)
ok "and printed only once" eq "$out" ""
at 260; fire; out=$(shift_tick)
ok "a resolved alert is printed" has "$out" "RESOLVED  OrdersErrorRatioHigh"
at 300; shift_tick >/dev/null
ok "the false alarm comes at its own time" has "$(cat "$CHANGES")" "surge 360"
at 799; shift_tick >/dev/null
ok "the second fault waits for its time after the first page" hasnot "$(cat "$CHANGES")" "fault 43"
at 800; shift_tick >/dev/null
ok "the second fault is made" has "$(cat "$CHANGES")" "fault 43 2"
at 900; shift_tick >/dev/null
ok "each is made once" eq "$(grep -c . "$CHANGES")" 3

begin
at 120; shift_tick >/dev/null
at $((120 + 300 + 599)); shift_tick >/dev/null
ok "with no page, five minutes count as the page" hasnot "$(cat "$CHANGES")" "fault 43"
at $((120 + 300 + 600)); shift_tick >/dev/null
ok "and the second fault follows" has "$(cat "$CHANGES")" "fault 43 2"

begin
at 130; fire BookReadRateHigh; shift_tick >/dev/null; shift_tick >/dev/null
ok "the false alarm is not the first page" eq "$(shift_page_after 1000000)" ""

# --- a change that fails or is interrupted ----------------------------------------

begin
FAULT_RC=1; at 120; shift_tick >/dev/null 2>&1
ok "a failed change is not recorded" hasnot "$(kinds)" inject1
FAULT_RC=0; at 130; shift_tick >/dev/null
ok "and is made again" has "$(kinds)" inject1
ok "no marker is left" test ! -e "$G_HOME/shift/injecting"

# --- resume ------------------------------------------------------------------------

begin
at 120; shift_tick >/dev/null
at 180; fire OrdersErrorRatioHigh; shift_tick >/dev/null
( shift_stop_pager >/dev/null ); rc=$?
ok "an interrupt ends the pager with 130" eq "$rc" 130
ok "the shift stays running" eq "$(shift_state)" running
# Stopped past the second fault's time, and the alert resolved meanwhile.
at 1000; fire
unset S_A S_B S_D1 S_D2 S_TF S_MIN S_T0
shift_pager() { shift_load; shift_tick; }
out=$(shift_start)
ok "start resumes" has "$out" "resuming the shift"
ok "what had happened is shown again" has "$out" "OrdersErrorRatioHigh"
ok "what resolved meanwhile is reported" has "$out" "RESOLVED  OrdersErrorRatioHigh"
ok "what was due is done" has "$(cat "$CHANGES")" "fault 43 2"
ok "what was done is not repeated" eq "$(grep -c 'fault 41' "$CHANGES")" 1
. "$here/g-gauntlet/shift.sh"
shift_now() { echo "$NOW"; }
shift_sleep() { :; }
shift_surge() { echo "surge $1" >> "$CHANGES"; }
shift_load_id() { echo "$LOADID"; }
shift_alerts() { local n; while read -r n; do [ -n "$n" ] && printf '%s\t%s\tsummary of %s\n' "$n" "$NOW" "$n"; done < "$FIRING"; return 0; }
shift_prom_alerts() { cat "$FIRING"; }
shift_failed_share() { echo 0.025; }
for n in 41 42 43 44 45 46; do eval "shift_fault_$n() { echo \"fault $n \$1\" >> \"$CHANGES\"; return \$FAULT_RC; }"; done

# --- state and refusals ------------------------------------------------------------

fresh; rm -rf "$G_HOME/shift"
for c in "shift_note x" "shift_close A x" "shift_check" "shift_end"; do
  out=$( ($c) 2>&1 ); rc=$?
  ok "$c is refused with no shift" eq "$rc" 2
done
ok "inject is not refused with no shift" shift_guard
begin
out=$( (shift_guard) 2>&1 ); ok "inject is refused while a shift runs" has "$out" "a shift is running"
out=$( (shift_close NoSuchAlert why) 2>&1 ); ok "an alert that never fired cannot be closed" has "$out" "no alert named"
out=$( (shift_close OrdersErrorRatioHigh) 2>&1 ); ok "closing needs a reason" has "$out" "usage"
echo $$ > "$G_HOME/shift/pager.pid"
out=$( (shift_start) 2>&1 ); ok "a second pager is refused" has "$out" "already running"
printf 'first line\nsecond\tline' > "$T/note"
shift_note "$(cat "$T/note")" >/dev/null
ok "a note stays one line" eq "$(grep -c note "$G_HOME/shift/timeline")" 1

# --- the order of the verdict ------------------------------------------------------

begin
: > "$CHANGES"; out=$(shift_verdict)
ok "no fault made yet counts as held" has "$out" "fixed: 4 of 4"
ok "and no cause test acts one out" hasnot "$(cat "$CHANGES")" cause

begin; shift_ev inject1 41; shift_ev try2 43
TARGET_RC=1; out=$(shift_verdict); rc=$?
ok "a missed target is not fixed" eq "$rc" 1
ok "and says so" has "$out" "does not meet its target"
ok "and runs no cause test" hasnot "$(cat "$CHANGES")" cause
TARGET_RC=0; fire OrdersLatencyHigh; out=$(shift_verdict)
ok "a firing alert is not fixed" has "$out" "still firing"
ok "and runs no cause test" hasnot "$(cat "$CHANGES")" cause
shift_ev page OrdersLatencyHigh; shift_close OrdersLatencyHigh "a reason" >/dev/null
out=$(shift_verdict)
ok "an alert the reader closed does not block the causes" has "$out" "fixed: 4 of 4"
fire; : > "$CHANGES"; s43_cause_gone() { echo "cause 43" >> "$CHANGES"; return 1; }
out=$(shift_verdict)
ok "one cause left is counted" has "$out" "not fixed: 3 of 4"
ok "and not named" hasnot "$out" 43
ok "both cause tests run, lower number first" eq "$(echo $(cat "$CHANGES"))" "cause 41 cause 43"
s43_cause_gone() { echo "cause 43" >> "$CHANGES"; return 0; }

# --- the false alarm and the verdict -------------------------------------------------

begin; shift_prom_alerts() { echo BookReadRateHigh; }
out=$(shift_verdict)
ok "a false alarm the pager has not shown does not block" has "$out" "fixed: 4 of 4"
shift_ev page BookReadRateHigh
out=$(shift_verdict)
ok "a shown one does" has "$out" "still firing"
shift_set_state ending; out=$(shift_verdict)
ok "but not at the end" has "$out" "fixed: 4 of 4"

begin; shift_prom_alerts() { return 1; }
out=$(shift_verdict); rc=$?
ok "alerts that cannot be read give no verdict" eq "$rc" 2
out=$(shift_end); rc=$?
ok "end then stops with 2" eq "$rc" 2
ok "and can be run again" eq "$(shift_state)" ending
shift_prom_alerts() { cat "$FIRING"; }
out=$(shift_end)
ok "and then ends" has "$out" "the shift has ended: fixed"
begin; TARGET_RC=1; out=$(shift_end); rc=$?
ok "end exits 1 when not fixed" eq "$rc" 1
out=$(shift_end); rc=$?
ok "and again when repeated" eq "$rc" 1
ok "with the verdict" has "$out" "the shift has ended: not fixed"

# --- the time of a change, and an interrupt during it -----------------------------

begin
shift_fault_41() { echo "fault 41 $1" >> "$CHANGES"; NOW=$((NOW + 70)); echo "$NOW" > "$T/now"; }
at 120; shift_tick >/dev/null 2>&1
ok "a change is recorded with the time it began" eq "$(shift_first inject1)" 1000120

begin
shift_fault_41() { kill -INT "$(cat "$T/pid")"; echo "fault 41 $1" >> "$CHANGES"; }
at 120
( sh -c 'echo $PPID' > "$T/pid"; shift_inject 1 ) >"$T/interrupt" 2>&1; rc=$?
ok "an interrupt during a change ends the pager with 130" eq "$rc" 130
ok "after the change is recorded" has "$(kinds)" "inject1 stopped"
ok "and says so" has "$(cat "$T/interrupt")" "pager stopped"
shift_fault_41() { echo "fault 41 $1" >> "$CHANGES"; return $FAULT_RC; }
trap - INT TERM HUP

# --- a false alarm and what was done about it ----------------------------------------

numbers() { shift_py numbers "$G_HOME/shift/timeline" "$SHIFT_FALSE"; }
alarm() { begin; at 300; shift_tick >/dev/null; at 360; fire BookReadRateHigh; shift_tick >/dev/null; }
alarm; ok "left alone" has "$(numbers)" "you neither closed it nor changed"
alarm; shift_close BookReadRateHigh "reads are answered" >/dev/null
ok "closed" has "$(numbers)" "you closed it as no action needed"
alarm; LOADID="2 b"; at 400; shift_tick >/dev/null
ok "repaired" has "$(numbers)" "counts as repaired"
alarm; at 700; LOADID="2 b"; shift_tick >/dev/null
ok "a change after the surge is no repair" hasnot "$(numbers)" "counts as repaired"
begin; at 300; shift_tick >/dev/null; at 310; shift_ev ending; fire BookReadRateHigh; shift_poll >/dev/null
ok "one that had not been shown is not held against the reader" has "$(numbers)" "it had not fired"

# --- the numbers -------------------------------------------------------------------

# first fault at 120, page 200, note 230, quiet 500; second at 800, page 860,
# note 920, quiet 1400; end 1500.
history() {
  fresh
  local t=1000000 line
  while read -r offset kind text; do printf '%s\t%s\t%s\n' $((t + offset)) "$kind" "$text" >> "$G_HOME/shift/timeline"; done <<'EOF'
0 start
120 inject1 41
200 page OrdersErrorRatioHigh
230 note the pool is full
500 clear OrdersErrorRatioHigh
800 inject2 43
860 page OrdersErrorRatioHigh
920 note a certificate
1400 clear OrdersErrorRatioHigh
1500 failed 0.025
1500 end fixed
EOF
}
history; out=$(numbers)
ok "first page" has "$out" "first fault: injected to page 1m 20s"
ok "first note" has "$out" "page to your first note: 0m 30s"
ok "first quiet" has "$out" "page to no alert firing: 5m 00s"
ok "second page" has "$out" "second fault: injected to page 1m 00s"
ok "second quiet" has "$out" "page to no alert firing: 9m 00s"
ok "share of failed orders" has "$out" "2.50% (a 99% target allows 1%; this is 2.5 times that)"
sed -i.bak '/	clear	/d;/860	page/d' "$G_HOME/shift/timeline"
grep -v "^1000860	" "$G_HOME/shift/timeline" > "$T/t" && cp "$T/t" "$G_HOME/shift/timeline"
out=$(numbers)
ok "overlapping faults: the first did not recover by itself" has "$out" "not before the second fault"
ok "overlapping faults: no second page" has "$out" "second fault: no new page, an alert was already firing"
ok "overlapping faults: still firing at the end" has "$out" "not by the end"
fresh; shift_ev start; shift_ev end "not fixed"
ok "ended before anything" has "$(numbers)" "second fault: not injected"

# --- the end and the report --------------------------------------------------------

begin; at 120; shift_tick >/dev/null; at 200; fire OrdersErrorRatioHigh; shift_tick >/dev/null
at 400; fire; TARGET_RC=0; : > "$CHANGES"
shift_failed_share() { echo share >> "$CHANGES"; echo 0.025; }
out=$(shift_end); rc=$?
ok "end exits 0 when fixed" eq "$rc" 0
ok "the failed share is read before the cause tests" eq "$(echo $(cat "$CHANGES"))" "share cause 41"
shift_failed_share() { echo 0.025; }
ok "end names the fault that was made" has "$out" 'the first fault was scenario 41, "title of 41"'
ok "and not the one that was not" hasnot "$out" "scenario 43"
ok "end records the state" eq "$(shift_state)" ended
report=$(cat "$G_HOME/shift/report-path")
ok "a report is written" test -s "$report"
ok "the report does not name the scenario" hasnot "$(cat "$report")" "title of"
ok "the timeline is filled in" has "$(cat "$report")" "alert fired: OrdersErrorRatioHigh"
ok "end can be repeated" has "$( (shift_end) )" "report to fill in"
out=$( (shift_note x) 2>&1 ); ok "no note after the end" has "$out" "ended"
out=$( (shift_start) 2>&1 ); ok "no new shift before reset" has "$out" "reset"

history; shift_set_state ended
out=$(shift_py report "$G_HOME/shift/timeline" "$SHIFT_FALSE"); printf '%s\n' "$out" > "$T/blank.md"
out=$(shift_review "$T/blank.md"); rc=$?
ok "a blank report is not complete" eq "$rc" 1
for want in "placeholder" "root cause, first fault" "root cause, second fault" "impact, first fault" "action items" "hand-over"; do
  ok "a blank report misses: $want" has "$out" "$want"
done
fill() { # FILE: every placeholder replaced by words with a number
  /usr/bin/env python3 -I -c 'import re,sys; p=sys.argv[1]; s=open(p).read(); s=re.sub(r"<fill[^>]*>", "words with 12 numbers", s); open(p,"w").write(s)' "$1"
}
cp "$T/blank.md" "$T/full.md"; fill "$T/full.md"
out=$(shift_review "$T/full.md"); rc=$?
ok "a filled report is complete" eq "$rc" 0
ok "review says what it cannot judge" has "$out" "nothing here judges"
edit() { sed "$1" "$T/full.md" > "$T/edit.md"; shift_review "$T/edit.md"; }
ok "an impact without a number" has "$(edit 's/^- \*\*Impact:\*\*.*/- **Impact:** many orders failed/')" "with a number"
ok "an empty cause" has "$(edit 's/^- \*\*Cause:\*\*.*/- **Cause:**/')" "no cause"
ok "an action with no test" has "$(edit 's/^| A1 .*/| A1 | do it | someone |  | soon |/')" "action items"
ok "an empty hand-over line" has "$(edit 's/^2\. Open risks:.*/2. Open risks:/')" "Open risks"
ok "an empty summary" has "$(edit '/^## Summary/,/^## Impact/{/^words/d;}')" 'under "## Summary"'
ok "no severity" has "$(edit 's/^- \*\*Severity:\*\*.*/- **Severity:**/')" '"Severity" is empty'
/usr/bin/env python3 -I - "$T/full.md" "$T/wrapped.md" <<'EOF'
import re, sys
s = open(sys.argv[1]).read()
s = re.sub(r"(- \*\*Cause:\*\*) ", "```\n# a comment in a code block\n```\n\\1\n  ", s)
s = re.sub(r"(- \*\*Impact:\*\*) .*", "\\1 many orders\n  failed, 12 of them", s)
s = re.sub(r"(2\. Open risks:) ", "\\1\n   ", s)
open(sys.argv[2], "w").write(s)
EOF
out=$(shift_review "$T/wrapped.md"); rc=$?
ok "wrapped lines and a code block are accepted" eq "$rc:$out" "0:$(shift_review "$T/full.md")"
ok "a missing heading" has "$(edit '/^## Hand-over/d')" "Hand-over"
shift_review "$T/no-such-file" 2>/dev/null; ok "no file" eq "$?" 2

# --- giving up ---------------------------------------------------------------------

begin; : > "$CHANGES"
shift_giveup >/dev/null
ok "giving up keeps the state for reset to remove" eq "$(shift_state)" abandoned
: > "$CHANGES"; shift_giveup >/dev/null
ok "a second reset puts the pack back again" has "$(cat "$CHANGES")" reset
ok "and puts the pack back" has "$(cat "$CHANGES")" reset
ok "with no shift it does nothing" shift_giveup

echo "bash $BASH_VERSION: $((COUNT - FAILS)) of $COUNT tests passed"
exit $((FAILS > 0))
