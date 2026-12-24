# Appendix G gauntlet, what the two recording scripts of shift mode share: the
# scratch directories, the pager in the background, what a script waits for,
# set-up and the last lines. Sourced by g-gauntlet-shift.sh and
# g-gauntlet-shift-pairs.sh after they have set "here". It gives answers away.

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

. "$here/g-gauntlet/lib.sh"
. "$here/g-gauntlet/shift.sh"
H="$here/g-gauntlet.sh"
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
W=$(mktemp -d "$HOME/.g-gauntlet-fix.XXXXXX") || exit 2
PLOG="$W/pager.log"
PAGER_PID=
trap '[ -n "$PAGER_PID" ] && kill "$PAGER_PID" 2>/dev/null; bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME" "$W"' EXIT
g_env
FAILS=0

# The readings and the fixes are those of the pack's recording scripts, taken
# from them so that there is one copy of each.
eval "$(awk '/^(logs_of_orders|diag_4[1-6]|fix_4[1-6])\(\)/,/^}/' "$here/g-gauntlet-app-a.sh")"
eval "$(awk '/^(diag_4[4-6]|fix_4[4-6])\(\)/,/^}/' "$here/g-gauntlet-app-b.sh")"

# The command as it has to be typed: an argument with a space in it is quoted.
typed() { local a; for a in "$@"; do case "$a" in *' '*) printf ' "%s"' "$a" ;; *) printf ' %s' "$a" ;; esac; done; }
h() { printf '$ g-gauntlet.sh%s\n' "$(typed "$@")"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }
expect() { local want=$1; shift; h "$@"; [ $? -eq "$want" ] || fail "expected exit $want from: $*"; }
fail() { echo "FAILED: $*"; FAILS=$((FAILS+1)); }

# --- the pager in the background, and what a script waits for -------------------

pager_start() {
  printf '$ g-gauntlet.sh shift start   (terminal one: it stays in the foreground there)\n'
  G_SEED=${1:-} G_SHIFT_MINUTE=$MINUTE bash "$H" shift start >>"$PLOG" 2>&1 &
  PAGER_PID=$!
}
# TERM, because a background command of a script ignores INT.
pager_stop() { kill "$PAGER_PID" 2>/dev/null; wait "$PAGER_PID" 2>/dev/null; PAGER_PID=; }
paged() { [ -n "$(shift_page_after "$(shift_first "inject$1")")" ]; }
real_firing() { shift_active | grep -vx "$SHIFT_FALSE" | grep -q .; }
false_firing() { shift_active | grep -qx "$SHIFT_FALSE"; }
second_in() { shift_has inject2; }
pager_shows() { echo "--- the pager so far"; cat "$PLOG"; echo "---"; echo; }

# seed_for A B D1_MAX D2_MAX TF_MIN TF_MAX: a seed whose schedule draws the
# pair, with the first fault, the second one and the false alarm in those
# ranges, all in minutes of the shift. One process searches, with the draws of
# shift_schedule, because a process for each seed takes minutes; the seed it
# finds is then asked of shift_schedule itself.
seed_for() {
  local s a b d1 d2 tf
  s=$(python3 -I -c '
import random, sys
a, b, d1max, d2max, tfmin, tfmax = sys.argv[1:7]
pairs = sys.argv[7].split()
for seed in range(1, 1000000):
    r = random.Random(str(seed))
    pair = r.choice(pairs)
    d1, d2, tf = r.randint(2, 10), r.randint(10, 30), r.randint(3, 45)
    if pair == a + ":" + b and d1 <= int(d1max) and d2 <= int(d2max) and int(tfmin) <= tf <= int(tfmax):
        print(seed)
        break
' "$1" "$2" "$3" "$4" "$5" "$6" "$SHIFT_PAIRS")
  [ -n "$s" ] || return 1
  read -r a b d1 d2 tf <<<"$(shift_schedule "$s" 1)"
  [ "$a:$b" = "$1:$2" ] && [ "$d1" -le "$3" ] && [ "$d2" -le "$4" ] && [ "$tf" -ge "$5" ] && [ "$tf" -le "$6" ] || return 1
  echo "$s"
}

setup() {
  echo "## set up the app pack"
  g_timer_start
  printf '$ g-gauntlet.sh setup app\n'
  bash "$H" setup app
  rc=$?
  echo "(exit $rc)"; echo
  [ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
  g_timer_lap "setup"
}

finish() {
  echo "checks failed: $FAILS"
  echo "the lab ran for $((SECONDS/60)) minutes"
  echo
  printf '$ g-gauntlet.sh teardown\n'
  bash "$H" teardown
  echo
  leftover=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')
  g_check 'no pg-gauntlet container is left' test "$leftover" = 0
  g_check 'the state directory is gone' test ! -e "$G_HOME"
  [ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
  exit $((FAILS > 0))
}
