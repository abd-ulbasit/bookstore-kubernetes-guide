# Appendix G gauntlet, shift mode of the app pack. Sourced by g-gauntlet.sh;
# it registers no scenario. This file gives answers away: it lists what a shift
# can draw. Do not read on if you want to play one.
#
# A shift breaks the pack's service twice on a hidden schedule and raises one
# alert that needs no action. "shift start" is the pager: it stays in the
# foreground, makes the changes when they are due, prints alerts and writes the
# timeline. Nothing runs in the background, so a stopped pager stops the clock
# of nothing: the schedule is in files, and what is due is done when the pager
# starts again.
#
# State, in $G_HOME/shift:
#   state     running, ending, ended or abandoned
#   schedule  A B D1 D2 TF MINUTE (see shift_schedule), the times in seconds
#   timeline  one "epoch TAB kind TAB text" line for everything that happened.
#             What has been done is read from it, so it is the only thing a
#             restarted pager needs.
#   pager.pid the pager that is running
#   injecting present while the cluster is being changed
# Reports are written to $G_HOME itself, so that a reset keeps them.
#
# Written for bash 3.2 and later.

# The pairs a shift can draw, "first:second". Each one was played on a runner
# with both orders of the two repairs (g-gauntlet-shift-pairs.sh):
# after either repair alone an alert was still firing or fired again, and the
# shift was not fixed, after both it was, and reset reached known-good. Left out:
#   two of 41, 42 and 44: all three set how long stock takes, and the second
#   would change the first;
#   45 then 46: the index cannot be dropped while the migration holds its lock;
#   45 with 42, either way round, and 46 then 42: the retry storm does not come
#   back once the other fault is repaired, so nothing would tell the reader.
SHIFT_PAIRS="41:43 41:45 43:42 43:44 44:46 45:44 46:41 46:43"
SHIFT_FALSE=BookReadRateHigh

shift_dir() { echo "$G_HOME/shift"; }
shift_state() { cat "$G_HOME/shift/state" 2>/dev/null; }
shift_set_state() { printf '%s\n' "$1" > "$G_HOME/shift/state"; }
shift_exists() { [ -f "$G_HOME/shift/state" ]; }

# The clock and the waits are functions so that the tests can replace them.
shift_now() { date +%s; }
shift_sleep() { sleep "$1"; }

shift_hms() { python3 -I -c 'import sys, time; print(time.strftime("%H:%M:%SZ", time.gmtime(int(sys.argv[1]))))' "$1"; }

# --- the timeline ----------------------------------------------------------------

# shift_ev KIND [TEXT [EPOCH]]: tabs and line ends in TEXT become spaces, so
# that one event is always one line.
shift_ev() {
  local text
  text=$(printf '%s' "${2:-}" | tr '\t\r\n' '   ')
  printf '%s\t%s\t%s\n' "${3:-$(shift_now)}" "$1" "$text" >> "$G_HOME/shift/timeline"
}
# shift_first KIND: the time of the first event of that kind, or nothing.
shift_first() { awk -F'\t' -v k="$1" '$2==k {print $1; exit}' "$G_HOME/shift/timeline"; }
shift_has() { [ -n "$(shift_first "$1")" ]; }
# The alerts that are firing as far as the timeline knows.
shift_active() {
  awk -F'\t' '$2=="page" {on[$3]=1} $2=="clear" {delete on[$3]} END {for (a in on) print a}' "$G_HOME/shift/timeline" | sort
}
# The time of the first page of a real alert at or after the given time.
shift_page_after() {
  awk -F'\t' -v t="$1" -v f="$SHIFT_FALSE" '$2=="page" && $3!=f && $1>=t && (!m || $1<m) {m=$1} END {if (m) print m}' "$G_HOME/shift/timeline"
}
# The alerts the reader closed, one a line.
shift_closed() { awk -F'\t' '$2=="close" {split($3, w, ":"); print w[1]}' "$G_HOME/shift/timeline" | sort -u; }

# --- the schedule ------------------------------------------------------------------

# shift_schedule SEED MINUTE: "A B D1 D2 TF". D1 is from the start to the
# first fault, D2 from the first page to the second fault, TF from the start to
# the false alarm. Python, because RANDOM differs between versions of bash and
# a seed has to mean the same shift everywhere.
shift_schedule() {
  python3 -I -c '
import random, sys
r = random.Random(sys.argv[1])
minute = int(sys.argv[2])
a, b = r.choice(sys.argv[3].split()).split(":")
print(a, b, r.randint(2, 10) * minute, r.randint(10, 30) * minute, r.randint(3, 45) * minute)
' "$1" "$2" "$SHIFT_PAIRS"
}
# Read the schedule into S_A S_B S_D1 S_D2 S_TF S_MIN and the start into S_T0.
shift_load() {
  read -r S_A S_B S_D1 S_D2 S_TF S_MIN < "$G_HOME/shift/schedule" || return 1
  S_T0=$(shift_first start)
}
# How long the false alarm's traffic lasts: six minutes of the shift, and long
# enough for the rule to fire even when the minutes are short.
shift_surge_len() { local n=$((6 * S_MIN)); [ "$n" -ge 150 ] || n=150; echo "$n"; }

# --- the cluster: the changes ----------------------------------------------------------

# Restart and wait a short while. The result of the wait is ignored: with the
# other fault in place the new Pods may not become ready, and that is not a
# failure of this change.
shift_restart() {
  kubectl -n g-app rollout restart "deployment/$1" >/dev/null || return 1
  kubectl -n g-app rollout status "deployment/$1" --timeout=60s >/dev/null 2>&1
  return 0
}
shift_work() { kubectl -n g-app set env deployment/stock "WORK=$1" >/dev/null && kubectl -n g-app rollout status deployment/stock --timeout=60s >/dev/null; }

# One function per scenario: its fault alone, with no wait for an alert. Each
# touches only its own settings, so it undoes no repair of the other fault, and
# each can be run twice.
shift_fault_41() { shift_work 200ms && app_cfg TX_SCOPE order && shift_restart orders; }
shift_fault_42() {
  shift_work 200ms && app_cfg STOCK_ATTEMPTS 6 STOCK_TRY_TIMEOUT 300ms STOCK_RETRY_BUDGET off && shift_restart orders || return 1
  shift_sleep 10
  app_stock 'test=1s&for=10s'
  return 0
}
# Only the server certificate. The CA and its key stay as the reader has them.
shift_fault_43() {
  local c; c=$(app_dir)/certs
  kubectl -n g-app create secret tls stock-tls --cert="$c/old.crt" --key="$c/old.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null &&
    shift_restart stock
}
shift_fault_44() { shift_work 150ms && app_cfg STOCK_HEDGE_AFTER 100ms && shift_restart orders; }
shift_fault_45() {
  s45_migration > "$(app_dir)/0007_add_shelf.sql"
  kubectl -n g-app create configmap orders-migration --from-file="$(app_dir)/0007_add_shelf.sql" --dry-run=client -o yaml | kubectl apply -f - >/dev/null &&
    s45_job_yaml | kubectl apply -f - >/dev/null
}
# The statistics are emptied only for a first fault: later the reader may be
# reading them. The lock timeout keeps a drop from queueing behind the reader's
# own schema work and stopping every query behind it.
shift_fault_46() {
  app_sql "SET lock_timeout = '3s'; DROP INDEX IF EXISTS orders_book_created_idx" >/dev/null || return 1
  [ "$1" != 1 ] || app_sql 'SELECT pg_stat_statements_reset()' >/dev/null
}

# The false alarm: more reads of a few books, which the service answers from
# its cache, so the database hardly sees them. The load Pod stops them by
# itself.
shift_surge() { app_get "http://127.0.0.1:9000/surge?books=90&for=${1}s" >/dev/null; }
# What the traffic comes from. A change of it while the surge runs is a repair.
shift_load_id() {
  local g u
  g=$(kubectl -n g-app get deployment load -o jsonpath='{.metadata.generation}') || return 1
  u=$(kubectl -n g-app get pods -l app=load -o jsonpath='{.items[*].metadata.uid}') || return 1
  echo "$g $u"
}

# --- the cluster: the readings --------------------------------------------------------

# "NAME TAB epoch of its start TAB summary" for each firing alert. Fails if the
# Alertmanager cannot be read, so that silence is not taken for "resolved".
shift_alerts() {
  local json
  json=$(app_alerts_json) || return 1
  printf '%s' "$json" | python3 -I -c '
import calendar, json, sys, time
for a in json.load(sys.stdin):
    t = calendar.timegm(time.strptime(a["startsAt"][:19], "%Y-%m-%dT%H:%M:%S"))
    print(a["labels"]["alertname"], t, a["annotations"].get("summary", ""), sep="\t")
'
}
# Alerts that are pending or firing, by name.
shift_prom_alerts() {
  kubectl -n g-mon exec deploy/prometheus -- promtool query instant -o json http://127.0.0.1:9090 ALERTS 2>/dev/null |
    python3 -I -c 'import json, sys
for r in json.load(sys.stdin):
    print(r["metric"]["alertname"])'
}
# A reading can fail for a moment, so it is tried three times.
shift_read() {
  local i out
  for i in 1 2 3; do
    if out=$("$@"); then printf '%s\n' "$out"; return 0; fi
    shift_sleep 5
  done
  return 1
}
# The pager has printed this alert.
shift_shown() { awk -F'\t' -v a="$1" '$2=="page" && $3==a {n=1} END {exit !n}' "$G_HOME/shift/timeline"; }
# No alert is firing or about to, apart from those the reader closed: 0 yes,
# 1 no, 2 the alerts cannot be read. The false alarm counts only while the
# reader can still close it: once the pager has shown it, and not at the end.
shift_quiet() {
  local am prom names closed
  am=$(shift_read shift_alerts) || return 2
  prom=$(shift_read shift_prom_alerts) || return 2
  names=$( { printf '%s\n' "$am" | cut -f1; printf '%s\n' "$prom"; } | grep . | sort -u)
  if [ "$(shift_state)" = ending ] || ! shift_shown "$SHIFT_FALSE"; then
    names=$(printf '%s\n' "$names" | grep -vxF "$SHIFT_FALSE")
  fi
  [ -n "$names" ] || return 0
  closed=$(shift_closed)
  [ -n "$closed" ] || return 1
  ! printf '%s\n' "$names" | grep -qvxF "$closed"
}
# The share of orders that failed in the last N seconds, from 0 to 1. increase()
# counts across a restart of a Pod.
shift_failed_share() {
  app_q "(sum(increase(load_requests_total{route=\"orders\",code!=\"201\"}[${1}s])) or vector(0)) / sum(increase(load_requests_total{route=\"orders\"}[${1}s]))"
}

# --- the pager --------------------------------------------------------------------------

shift_pager_alive() {
  local pid
  pid=$(cat "$G_HOME/shift/pager.pid" 2>/dev/null) || return 1
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# Compare what is firing with what the timeline has, print and record the
# difference.
shift_poll() {
  local now all name at summary active
  now=$(shift_now)
  all=$(shift_alerts) || return 0
  active=$(shift_active)
  while IFS=$'\t' read -r name at summary; do
    [ -n "$name" ] || continue
    printf '%s\n' "$active" | grep -qxF "$name" && continue
    # An alert that started before the shift, or again with an old start, is
    # recorded at the time it was seen.
    [ "$at" -ge "$S_T0" ] && [ "$at" -le "$now" ] || at=$now
    shift_ev page "$name" "$at"
    printf '%s  FIRING    %s  %s\n' "$(shift_hms "$at")" "$name" "$summary"
  done <<EOF
$all
EOF
  for name in $active; do
    printf '%s\n' "$all" | cut -f1 | grep -qxF "$name" && continue
    shift_ev clear "$name" "$now"
    printf '%s  RESOLVED  %s\n' "$(shift_hms "$now")" "$name"
  done
}

# shift_inject N: make fault N (1 or 2). It is recorded only once it has
# worked, so a change that failed is made again, and with the time it began,
# because it waits for rollouts after the change. An interrupt is held until
# the change is complete and recorded, so that none is left half made.
shift_inject() {
  local which=$1 nn at
  nn=$S_A; [ "$which" = 1 ] || nn=$S_B
  S_STOP=
  trap 'S_STOP=yes' INT TERM HUP
  : > "$G_HOME/shift/injecting"
  # "end" and "reset" set the state first and then wait for the marker.
  if [ "$(shift_state)" = running ]; then
    at=$(shift_now)
    # A change that fails half way is tested by the verdict all the same.
    shift_ev "try$which" "$nn" "$at"
    if ( trap '' INT TERM HUP; "shift_fault_$nn" "$which" ) >>"$G_HOME/work/shift-inject.log" 2>&1; then
      shift_ev "inject$which" "$nn" "$at"
    else
      echo "g-gauntlet: a step of the shift did not work and will be tried again (log: \$G_HOME/work/shift-inject.log; it gives the fault away)" >&2
    fi
  fi
  rm -f "$G_HOME/shift/injecting"
  trap shift_stop_pager INT TERM HUP
  [ -z "$S_STOP" ] || shift_stop_pager
}

shift_false_alarm() {
  local len id
  [ "$(shift_state)" = running ] || return 0
  len=$(shift_surge_len)
  id=$(shift_load_id) || return 0
  shift_surge "$len" >>"$G_HOME/work/shift-inject.log" 2>&1 || return 0
  shift_ev loadid "$id"
  shift_ev surge "$len"
}
# While the surge runs, note once if its source was changed.
shift_watch_load() {
  local at len was id
  at=$(shift_first surge)
  [ -n "$at" ] && ! shift_has loadchanged || return 0
  len=$(shift_surge_len)
  [ "$(shift_now)" -lt $((at + len)) ] || return 0
  was=$(awk -F'\t' '$2=="loadid" {print $3; exit}' "$G_HOME/shift/timeline")
  id=$(shift_load_id) || return 0
  [ "$id" = "$was" ] || shift_ev loadchanged
}

# shift_due: make whatever change is due by now.
shift_due() {
  local now first page
  now=$(shift_now)
  if ! shift_has inject1; then
    [ "$now" -lt $((S_T0 + S_D1)) ] || shift_inject 1
  elif ! shift_has inject2; then
    first=$(shift_first inject1)
    page=$(shift_page_after "$first")
    # A fault that has not paged after five minutes is taken as paged then.
    [ -n "$page" ] || page=$((first + 5 * S_MIN))
    [ "$now" -lt $((page + S_D2)) ] || shift_inject 2
  fi
  if ! shift_has surge && [ "$now" -ge $((S_T0 + S_TF)) ]; then shift_false_alarm; fi
}

shift_tick() {
  shift_watch_load
  shift_poll
  shift_due
}

shift_stop_pager() {
  [ "$(shift_state)" = running ] && shift_ev stopped
  rm -f "$G_HOME/shift/pager.pid" "$G_HOME/shift/injecting"
  echo
  echo "pager stopped. The shift is not over: \"g-gauntlet.sh shift start\" resumes it."
  exit 130
}

shift_pager() {
  local told=no
  shift_load || refuse "the state of the shift cannot be read; run reset"
  echo $$ > "$G_HOME/shift/pager.pid"
  trap shift_stop_pager INT TERM HUP
  while [ "$(shift_state)" = running ]; do
    shift_tick
    if [ "$told" = no ] && [ "$(shift_now)" -ge $((S_T0 + 90 * S_MIN)) ]; then
      echo "$(shift_hms "$(shift_now)")  the 90 minutes of the shift are up. In the other terminal: shift end"
      told=yes
    fi
    shift_sleep 10
  done
  trap - INT TERM HUP
  rm -f "$G_HOME/shift/pager.pid"
  echo "the shift is over; the pager stops"
}

# --- start ----------------------------------------------------------------------------

shift_usage() {
  cat <<'TXT'
usage: g-gauntlet.sh shift COMMAND

  start             the pager: starts a shift, or resumes it, and stays in the
                    foreground (terminal one)
  note TEXT         add a line of your own to the timeline
  close ALERT TEXT  close an alert as "no action needed", with your reason
  check             how many of the conditions of "fixed" hold (over 2 minutes)
  end               ends the shift, fixed or not, after a final check: then the
                    numbers, the two scenarios and a report (check only tests)
  review FILE       test that the report is complete; it does not grade prose

"reset" gives a shift up and returns the cluster to known-good.
TXT
}

shift_header() {
  echo "Terminal two, where you work:"
  echo "  export KUBECONFIG=$G_HOME/kubeconfig"
  echo "  export PATH=$G_HOME/bin:\$PATH"
  echo "  g-gauntlet.sh shift help    (note, close, check, end, review)"
  echo "You are on call for the orders service (namespace g-app; Prometheus and"
  echo "Alertmanager in g-mon). Alerts appear below. Ctrl-C stops the pager only."
  echo "Until shift end, do not open $G_HOME/shift or $G_HOME/work."
  echo
}

shift_start() {
  local state seed minute line nn t kind text
  need_cluster
  [ "$G_PACK" = app ] || refuse "a shift runs on the app pack; this cluster holds the $G_PACK pack"
  state=$(shift_state)
  case "$state" in
    running)
      shift_pager_alive && refuse "the pager of this shift is already running"
      shift_load || refuse "the state of the shift cannot be read; run reset"
      shift_ev resumed
      echo "g-gauntlet: resuming the shift that started at $(shift_hms "$S_T0")"
      shift_header
      awk -F'\t' 'BEGIN {w["page"]="FIRING"; w["clear"]="RESOLVED"; w["note"]="note"; w["close"]="closed"} $2 in w {print $1 "\t" w[$2] "\t" $3}' "$G_HOME/shift/timeline" | sort -s -n -k1,1 |
        while IFS=$'\t' read -r t kind text; do printf '%s  %-8s  %s\n' "$(shift_hms "$t")" "$kind" "$text"; done
      shift_pager
      return ;;
    ending) refuse "the shift is being ended; run: shift end" ;;
    ended) refuse "the shift has ended; run reset before the next one" ;;
    abandoned) refuse "the last shift was given up half way; run reset" ;;
  esac
  [ -z "$(g_state_get injected)" ] || refuse "a scenario is injected; run reset first"
  for nn in 41 42 43 44 45 46; do
    in_prepped "$nn" || refuse "a shift needs the whole app pack: teardown, then setup app with no numbers"
  done
  { app_serving && app_no_alerts; } || refuse "the service is not healthy and quiet; run reset first"
  minute=${G_SHIFT_MINUTE:-60}
  case "$minute" in ''|*[!0-9]*) refuse "G_SHIFT_MINUTE must be a number of seconds" ;; esac
  [ "$minute" -ge 1 ] || refuse "G_SHIFT_MINUTE must be at least 1"
  seed=${G_SEED:-$RANDOM$RANDOM$RANDOM}
  line=$(shift_schedule "$seed" "$minute") || refuse "the schedule could not be made"
  mkdir -p "$G_HOME/shift" "$G_HOME/work"
  printf '%s %s\n' "$line" "$minute" > "$G_HOME/shift/schedule"
  : > "$G_HOME/shift/timeline"
  : > "$G_HOME/work/shift-inject.log"
  shift_ev start
  shift_set_state running
  echo "g-gauntlet: the shift has started. It runs for up to 90 minutes."
  shift_header
  shift_pager
}

# --- note, close, check ------------------------------------------------------------

shift_need_running() {
  case "$(shift_state)" in
    running) ;;
    ended|ending) refuse "the shift has ended" ;;
    *) refuse "no shift is running" ;;
  esac
}

shift_note() {
  shift_need_running
  [ -n "$*" ] || refuse "usage: shift note TEXT"
  shift_ev note "$*"
  echo "noted"
}

# The same answer for every alert: closing says what the reader decided, and
# the harness does not say whether it agrees.
shift_close() {
  local name=${1:-}
  shift_need_running
  [ -n "$name" ] && [ $# -ge 2 ] || refuse "usage: shift close ALERT TEXT (the reason)"
  shift
  awk -F'\t' -v a="$name" '$2=="page" && $3==a {n=1} END {exit !n}' "$G_HOME/shift/timeline" ||
    refuse "no alert named $name has fired in this shift"
  shift_ev close "$name: $*"
  echo "closed $name as \"no action needed\""
}

# The change of this scenario was made or begun.
shift_tried() { awk -F'\t' -v n="$1" '$2 ~ /^(try|inject)/ && $3==n {f=1} END {exit !f}' "$G_HOME/shift/timeline"; }

# shift_verdict: the final test, in this order, because one fault can make the
# test of the other pass for the wrong reason: the target, then the alerts,
# then both cause tests. Only the number of conditions that hold is printed.
# 0 fixed, 1 not fixed, 2 it could not be told.
shift_verdict() {
  local nn met rc held=2
  shift_load || return 2
  echo "watching the service for about two minutes ..."
  shift_sleep 55
  # app_target_met writes what it measured to a file, and to descriptor 3.
  exec 3>/dev/null
  app_target_met >/dev/null 2>&1; met=$?
  exec 3>&-
  cat "$(app_dir)/last-check.log" 2>/dev/null
  if [ "$met" -ne 0 ]; then
    echo "not fixed: the service does not meet its target. The causes are not tested until it does."
    return 1
  fi
  shift_quiet; rc=$?
  if [ "$rc" = 2 ]; then
    echo "the alerts could not be read; run the command again"
    return 2
  fi
  if [ "$rc" != 0 ]; then
    echo "not fixed: the target is met, but an alert is still firing. The causes are not tested until none is."
    return 1
  fi
  # Lower number first, so that the order says nothing about the shift. The
  # pause keeps the errors of one test and the next from adding up to a page.
  for nn in $(printf '%s\n%s\n' "$S_A" "$S_B" | sort); do
    # A fault not made yet is not tested: its test would act it out in front
    # of the reader. The wait stands in for the test.
    if ! shift_tried "$nn"; then held=$((held + 1)); shift_sleep 10
    elif "s${nn}_cause_gone" >/dev/null 2>&1; then held=$((held + 1)); fi
    shift_sleep 30
  done
  if [ "$held" = 4 ]; then echo "fixed: 4 of 4 conditions hold"; return 0; fi
  echo "not fixed: $held of 4 conditions hold"
  return 1
}

shift_check() {
  local rc
  need_cluster
  shift_need_running
  shift_verdict; rc=$?
  if [ "$rc" = 0 ]; then
    shift_ev check fixed
    echo "a shift can still bring more; it is over when you run: shift end"
  elif [ "$rc" = 1 ]; then
    shift_ev check "not fixed"
  fi
  return $rc
}

# --- end: the numbers and the report ------------------------------------------------

# Wait for a change that is under way, so that nothing lands after this.
shift_settle() {
  local i
  for i in $(seq 1 100); do
    [ -f "$G_HOME/shift/injecting" ] && shift_pager_alive || return 0
    shift_sleep 2
  done
  return 1
}

# shift_py MODE ...: the work on the timeline that is easier in Python.
#   numbers TIMELINE FALSE           the end numbers, as lines of text
#   report TIMELINE FALSE TEMPLATE   the report, Markdown
shift_py() {
  python3 -I - "$@" <<'PY'
import sys, time

mode, path, false = sys.argv[1:4]
events, shown, ending = [], False, False
with open(path, encoding="utf-8", errors="replace") as handle:
    for line in handle:
        parts = line.rstrip("\n").split("\t")
        if len(parts) == 3 and parts[0].isdigit():
            events.append((int(parts[0]), parts[1], parts[2]))
            # In the order written: the pager printed it before the end began.
            ending = ending or parts[1] == "ending"
            shown = shown or (parts[1] == "page" and parts[2] == false and not ending)
# Alerts are recorded with the time they started, which can be before the line
# written just above them.
events.sort(key=lambda e: e[0])

def first(kind, after=0, test=lambda text: True):
    return next((t for t, k, x in events if k == kind and t >= after and test(x)), None)

def span(a, b):
    s = max(0, b - a)
    return "%dm %02ds" % (s // 60, s % 60)

start = first("start") or (events[0][0] if events else 0)
end = first("end") or (events[-1][0] if events else 0)
injected = [first("inject1"), first("inject2")]
real = lambda name: name != false

def active_at(when):
    on = set()
    for t, k, x in events:
        if t <= when and k == "page" and real(x):
            on.add(x)
        if t <= when and k == "clear":
            on.discard(x)
    return on

def last_clear(after, before):
    found = [t for t, k, x in events if k == "clear" and real(x) and after <= t <= before]
    return found[-1] if found else None

def numbers():
    out = ["shift length: " + span(start, end)]
    for i, label in enumerate(("first", "second")):
        at = injected[i]
        if at is None:
            out.append("%s fault: not injected, the shift ended before its time" % label)
            continue
        limit = injected[1] if i == 0 and injected[1] else end
        page = first("page", at, real)
        if page is not None and page > limit:
            page = None
        standing = bool(active_at(at))
        if page is None:
            why = "no new page, an alert was already firing" if standing else "no page before the %s" % (
                "next fault" if i == 0 and injected[1] else "end")
            out.append("%s fault: %s" % (label, why))
        else:
            out.append("%s fault: injected to page %s" % (label, span(at, page)))
        since = page if page is not None else at
        note = min((t for t, k, x in events if k in ("note", "close") and t >= since
                    and not (k == "close" and x.startswith(false + ":"))), default=None)
        out.append("  %s to your first note: %s" % ("page" if page is not None else "injection",
                   span(since, note) if note is not None else "you wrote none"))
        quiet = last_clear(since, limit)
        if active_at(limit):
            gone = ("not before the second fault" if i == 0 and injected[1]
                    else "not by the end, an alert was still firing")
        elif quiet is None:
            gone = "no alert to resolve"
        else:
            gone = span(since, quiet)
        out.append("  %s to no alert firing: %s" % ("page" if page is not None else "injection", gone))
    share = next((x for t, k, x in events if k == "failed"), "")
    try:
        value = float(share)
        if value != value:
            raise ValueError
        out.append("orders that failed over the shift: %.2f%% (a 99%% target allows 1%%; this is %.1f times that)"
                   % (value * 100, value * 100))
    except ValueError:
        out.append("orders that failed over the shift: not measured")
    closed = [x.split(":", 1)[0] for t, k, x in events if k == "close"]
    if first("surge") is None:
        out.append("the false alarm: its time had not come when the shift ended")
    elif first("loadchanged") is not None:
        out.append("the false alarm (%s): you changed the source of its traffic, so it counts as repaired" % false)
    elif not shown:
        out.append("the false alarm: it had not fired when the shift ended")
    elif false in closed:
        out.append("the false alarm (%s): you closed it as no action needed" % false)
    else:
        out.append("the false alarm (%s): you neither closed it nor changed the source of its traffic" % false)
    wrong = sorted({name for name in closed if name != false})
    if wrong:
        out.append("closed as no action needed, with a fault behind it: " + ", ".join(wrong))
    return out

def row(t, what):
    return "| %s | %s |" % (time.strftime("%H:%M:%S", time.gmtime(t)), what.replace("|", "\\|"))

def report():
    faults = [i for i, at in enumerate(injected) if at is not None]
    words = {"start": "shift started", "page": "alert fired: {}", "clear": "alert resolved: {}",
             "note": "note: {}", "close": "closed as no action needed: {}", "check": "shift check: {}",
             "stopped": "pager stopped", "resumed": "pager started again", "inject1": "first fault introduced",
             "inject2": "second fault introduced", "surge": "extra traffic behind the false alarm started",
             "end": "shift ended: {}"}
    day = time.strftime("%Y-%m-%d", time.gmtime(start))
    fired = sorted({x for t, k, x in events if k == "page"})
    out = ["<!-- shift-report faults=%d -->" % len(faults), "# Postmortem: <fill: a title>", "",
           "> Blameless. It names systems, not people.", "", "## Metadata", "",
           "- **Date (UTC):** " + day,
           "- **Duration:** " + span(start, end),
           "- **Severity:** <fill: P0, P1 or P2>",
           "- **On call:** <fill: name>",
           "- **Alerts that fired:** " + (", ".join(fired) or "none"), "",
           "## Summary", "", "<fill: two to four sentences: what happened, who felt it, why, what was done>", "",
           "## Impact", ""]
    share = [line for line in numbers() if line.startswith("orders that failed")]
    out += [share[0][0].upper() + share[0][1:] + ".", ""]
    names = ("First fault", "Second fault")
    for i in faults:
        out += ["### " + names[i], "", "- **Impact:** <fill: what callers saw, with a number>", ""]
    out += ["## Timeline (UTC)", "", "| Time | Event |", "|---|---|"]
    out += [row(t, words[k].format(x)) for t, k, x in events if k in words]
    out += ["", "## Root cause", ""]
    for i in faults:
        out += ["### " + names[i], "", "- **Cause:** <fill: the mechanism, and the reading that showed it>",
                "- **Why it was not caught earlier:** <fill: the gap>", ""]
    out += ["## What went right", "", "- <fill: something that worked>", "",
            "## What went wrong", "", "- <fill: a gap in the system, not in a person>", "",
            "## Action items", "",
            "| ID | Action | Owner | Test that shows it works | Due |",
            "|---|---|---|---|---|",
            "| A1 | <fill: action> | <fill: person> | <fill: test> | <fill: date> |", "",
            "## Lessons", "", "- <fill: what was learned>", "",
            "## Hand-over", "",
            "1. State of the service now: <fill: one line>",
            "2. Open risks: <fill: one line>",
            "3. Changed by hand: <fill: one line>",
            "4. What to watch: <fill: one line>",
            "5. Next step and who takes it: <fill: one line>"]
    return out

print("\n".join(numbers() if mode == "numbers" else report()))
PY
}

# The two scenarios, named only here: the shift is over.
shift_name_faults() {
  local i nn
  for i in 1 2; do
    nn=$(awk -F'\t' -v k="inject$i" '$2==k {print $3; exit}' "$G_HOME/shift/timeline")
    [ -n "$nn" ] || continue
    if [ "$i" = 1 ]; then printf 'the first fault was'; else printf 'the second fault was'; fi
    printf ' scenario %s, "%s"\n' "$((10#$nn))" "$(g_reg_get "$nn" 5)"
  done
}

shift_summary() {
  echo
  shift_py numbers "$G_HOME/shift/timeline" "$SHIFT_FALSE"
  echo
  shift_name_faults
  echo "their answers are at the end of appendix G; a program cannot judge how you reasoned"
  echo
  echo "report to fill in: $(cat "$G_HOME/shift/report-path")"
  echo "(teardown deletes it with the rest of $G_HOME: copy it first if you keep it)"
  echo "when it is filled in: g-gauntlet.sh shift review FILE"
  echo "to put the cluster back: g-gauntlet.sh reset"
}

shift_end() {
  local verdict at report rc
  need_cluster
  case "$(shift_state)" in
    ended)
      verdict=$(awk -F'\t' '$2=="end" {v=$3} END {print v}' "$G_HOME/shift/timeline")
      echo "g-gauntlet: the shift has ended: $verdict"
      shift_summary
      [ "$verdict" = fixed ]; return $? ;;
    running)
      shift_load || refuse "the state of the shift cannot be read; run reset"
      shift_ev ending
      shift_poll >/dev/null
      shift_set_state ending ;;
    ending) ;;
    *) refuse "no shift is running" ;;
  esac
  shift_settle || refuse "the pager is still changing the cluster; run shift end again in a minute"
  shift_load || refuse "the state of the shift cannot be read; run reset"
  # Read before the final check, whose cause tests make orders fail.
  at=$(shift_now)
  shift_ev failed "$(shift_failed_share "$((at - S_T0 > 60 ? at - S_T0 : 60))")" "$at"
  shift_verdict; rc=$?
  [ "$rc" != 2 ] || return 2
  if [ "$rc" = 0 ]; then verdict=fixed; else verdict="not fixed"; fi
  shift_poll >/dev/null
  at=$(shift_now)
  shift_ev end "$verdict" "$at"
  report=$G_HOME/shift-report-$(date -u +%Y%m%d-%H%M%S).md
  shift_py report "$G_HOME/shift/timeline" "$SHIFT_FALSE" > "$report" || refuse "the report could not be written"
  printf '%s\n' "$report" > "$G_HOME/shift/report-path"
  shift_set_state ended
  echo "g-gauntlet: the shift has ended: $verdict"
  shift_summary
  [ "$verdict" = fixed ]
}

# --- review ----------------------------------------------------------------------------

# Only what a program can test. 0 complete, 1 something is missing, 2 no file.
shift_review() {
  [ $# -eq 1 ] && [ -f "$1" ] || { echo "g-gauntlet: usage: shift review FILE" >&2; return 2; }
  python3 -I - "$1" <<'PY'
import re, sys

with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
    text = handle.read()
missing = []
head = re.search(r"<!-- shift-report faults=(\d) -->", text)
if not head:
    missing.append("the first line of the report (<!-- shift-report faults=N -->) is gone")
names = ("First fault", "Second fault")[: int(head.group(1)) if head else 2]
# A "#" line inside a code block is not a heading.
inside, lines = False, []
for line in text.split("\n"):
    fence = line.lstrip().startswith("```")
    lines.append("    " + line if inside and not fence else line)
    inside = inside != fence
marked = "\n".join(lines)
for number, line in enumerate(text.split("\n"), 1):
    if "<fill" in line:
        missing.append("line %d still has a placeholder" % number)

def section(title, body, level):
    """The lines under a heading, up to the next one of its level or higher."""
    found = re.search(r"^%s %s[^\n]*\n(.*?)(?=^#{1,%d} |\Z)" % ("#" * level, re.escape(title), level),
                      body, re.M | re.S)
    return found.group(1) if found else None

def value(body, label):
    """What follows "label:", on its line and on those that continue it, unless
    it is a placeholder. The next item, heading or table ends it."""
    found = re.search(r"%s:\**[ \t]*(.*(?:\n(?![-*+] |\d+\. |#|\|).*)*)" % re.escape(label), body or "")
    got = " ".join(found.group(1).split()) if found else ""
    return "" if got in ("-", "...") or "<fill" in got else got

for heading in ("Metadata", "Summary", "Impact", "Timeline", "Root cause", "What went right", "What went wrong",
                "Action items", "Lessons", "Hand-over"):
    if section(heading, marked, 2) is None:
        missing.append("the heading \"## %s\" is gone" % heading)
for label in ("Severity", "On call"):
    if not value(section("Metadata", marked, 2), label):
        missing.append("metadata: \"%s\" is empty" % label)
for heading in ("Summary", "What went right", "What went wrong", "Lessons"):
    body = section(heading, marked, 2)
    if body is not None and not re.sub(r"<fill[^>]*>|[-*+.\s]", "", body):
        missing.append("nothing is written under \"## %s\"" % heading)
for name in names:
    cause = value(section(name, section("Root cause", marked, 2) or "", 3), "Cause")
    if not cause:
        missing.append("root cause, %s: no cause" % name.lower())
    impact = value(section(name, section("Impact", marked, 2) or "", 3), "Impact")
    if not re.search(r"\d", impact):
        missing.append("impact, %s: no impact with a number" % name.lower())

def action_is_complete(line):
    cells = [c.strip() for c in re.split(r"(?<!\\)\|", line.strip().strip("|"))]
    return (len(cells) >= 4 and cells[0] != "ID" and not set(cells[0]) <= set("-: ")
            and all(c and c not in ("-", "...") and "<fill" not in c for c in cells[1:4]))

if not any(action_is_complete(l) for l in (section("Action items", marked, 2) or "").split("\n") if l.startswith("|")):
    missing.append("action items: none has an action, a person and a test that would show it works")
hand = section("Hand-over", marked, 2) or ""
for label in ("State of the service now", "Open risks", "Changed by hand", "What to watch",
              "Next step and who takes it"):
    if not value(hand, label):
        missing.append("hand-over: \"%s\" is empty" % label)

if missing:
    print("the report is not complete:")
    print("\n".join("- " + m for m in missing))
    sys.exit(1)
print("the report is complete")
print("nothing here judges whether the diagnosis is right or the actions are the right ones")
PY
}

# --- what the other commands do while there is a shift ---------------------------------

# inject, blind and check refuse from the start of a shift until reset.
shift_guard() {
  shift_exists || return 0
  case "$(shift_state)" in
    running) refuse "a shift is running; use \"shift check\", or reset to give it up" ;;
    *) refuse "there is a shift on this cluster; run reset first" ;;
  esac
}

# Part of reset. The pager is not killed: it sees the state and stops, after
# any change it is making.
shift_giveup() {
  local i
  shift_exists || return 0
  case "$(shift_state)" in ended) echo "g-gauntlet: putting the pack back after the shift" ;; *) echo "g-gauntlet: giving up the shift" ;; esac
  shift_set_state abandoned
  for i in $(seq 1 100); do
    shift_pager_alive || break
    shift_sleep 2
  done
  if shift_pager_alive; then echo "g-gauntlet: the pager is still running; stop it with Ctrl-C and reset again" >&2; return 1; fi
  # The scenario reset that also removes the migration covers all six.
  # The state stays "abandoned" until reset has reached known-good, so that a
  # reset that fails there puts the pack back again when it is repeated.
  s45_reset >"$G_HOME/work/shift-reset.log" 2>&1 || { tail -n 20 "$G_HOME/work/shift-reset.log" >&2; return 1; }
}

cmd_shift() {
  local sub=${1:-}
  [ $# -gt 0 ] && shift
  case "$sub" in
    start) shift_start ;;
    note) need_cluster; shift_note "$@" ;;
    close) need_cluster; shift_close "$@" ;;
    check) shift_check ;;
    end) shift_end ;;
    review) shift_review "$@" ;;
    ''|help) shift_usage ;;
    *) shift_usage >&2; return 2 ;;
  esac
}
