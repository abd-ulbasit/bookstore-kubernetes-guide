#!/usr/bin/env bash
# Appendix G gauntlet, recording pack app, second half: scenarios 44 to 46.
# Tier A (kind).
#
# What it shows. It sets up the app pack and runs the loop on each scenario:
# inject, the alert as it arrives, the readings that lead to the cause, a check
# that must say "not fixed", a restart
# of every service followed by a check that must still say "not fixed", a change
# that hides the symptom or half undoes the fault and leaves the cause (still
# "not fixed"), the fix as a reader types it, a check that must say "fixed", and a
# reset that must end in "known-good: ok". It also runs the unit tests of the pack's alert
# rules with promtool, plays one blind round, and measures the memory of the
# two node containers every ten seconds. The fixes in this file are the answers
# an appendix prints: do not read on if you want to play the scenarios.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists. In the
# cluster: the namespaces g-base, g-app and g-mon (app-base.sh says what is in
# them). One image, gauntlet/app-orders:1, is built where the script runs and stays
# in the Docker image store after the run; remove it with docker image rm. The
# cluster is deleted at the end and again on exit. Nothing here reaches a cloud
# account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable
# and a runner's disk is slow, so the fsync is skipped. Never set it on a
# cluster whose data you need.
#
# Tools. kind v0.33.0 and kubectl v1.37.2 are downloaded at a pinned release
# and checked against the SHA-256 their projects publish before they are used.
# Third-party images are pinned by digest. Docker, curl, openssl and python3
# are taken from the machine. No command here prints a public address, so
# nothing is filtered; a password or a key is never printed.
#
# It refuses a remote Docker engine. The steps that fail on purpose are
# labelled "expected". APP_SCEN narrows the run to some scenarios.
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
SCEN=${APP_SCEN:-44 45 46}
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
W=$(mktemp -d "$HOME/.g-gauntlet-fix.XXXXXX") || exit 2
MEM="$W/memory.log"
SAMPLER=
trap '[ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null; bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME" "$W"' EXIT
g_env
FAILS=0
# The same digest as APP_PROM in g-gauntlet/app-base.sh.
PROM=quay.io/prometheus/prometheus@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438

h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }
# must_pass ARGS...: a check that has to say "fixed". If it does not, print what
# it measured, which a blind check hides.
must_pass() {
  h "$@" && return 0
  FAILS=$((FAILS+1))
  echo "FAILED: the check did not pass after the fix; it last measured:"
  cat "$G_HOME/work/app/last-check.log"
  kubectl -n g-app logs deploy/orders --since=2m | grep -o '"error_class":"[a-z_]*"' | sort | uniq -c
  kubectl -n g-app logs deploy/db --since=2m | grep -E 'duration|checkpoint' | cut -c1-120 | tail -n 5
  kubectl -n g-app get pods
  kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 ALERTS
}

# Memory of the two node containers together, in MiB, one line each ten seconds.
sample_memory() {
  while :; do
    docker stats --no-stream --format '{{.MemUsage}}' pg-gauntlet-control-plane pg-gauntlet-worker 2>/dev/null |
      awk '{v = $1; u = v; sub(/[0-9.]+/, "", u); sub(/[A-Za-z]+/, "", v); if (u == "GiB") v *= 1024; s += v; n++} END {if (n == 2) printf "%.0f\n", s}' >> "$MEM"
    sleep 10
  done
}

logs_of_orders() {
  g_each <<'CMD'
kubectl -n g-app get pods
kubectl -n g-app logs deploy/orders --since=1m | grep -o '"msg":"[^"]*","[a-z_]*":[^,}]*' | cut -c1-70 | sort | uniq -c | sort -rn | sed -n 1,5p
CMD
}

diag_44() {
  logs_of_orders
  g_each <<'CMD'
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'go_goroutines{job="orders"}'
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'sum(rate(stock_calls_total[1m]))'
kubectl -n g-app exec deploy/load -- /depot get "http://$(kubectl -n g-app get pods -l app=orders -o jsonpath='{.items[0].status.podIP}'):6060/debug/pprof/goroutine?debug=1" | grep -A8 -m2 '^[0-9][0-9]* @' | grep -E '^[0-9]+ @|main\.' | cut -c1-110
kubectl -n g-app get configmap orders-config -o jsonpath='hedge after {.data.STOCK_HEDGE_AFTER}, {.data.STOCK_MAX_CALLS} calls at most{"\n"}'
CMD
}
fix_44() {
  g_run <<'CMD'
kubectl -n g-app patch configmap orders-config --type merge -p '{"data":{"STOCK_HEDGE_AFTER":"off"}}' && kubectl -n g-app rollout restart deployment/orders && kubectl -n g-app rollout status deployment/orders --timeout=180s
CMD
}

diag_45() {
  logs_of_orders
  g_each <<'CMD'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SELECT pid, application_name, state, wait_event_type, wait_event, now() - xact_start AS xact_age, pg_blocking_pids(pid) AS blocked_by, left(query, 40) AS query FROM pg_stat_activity WHERE datname = 'orders' AND pid <> pg_backend_pid() ORDER BY xact_start LIMIT 5"
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SELECT a.application_name, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND l.mode = 'AccessExclusiveLock'"
kubectl -n g-app get jobs
kubectl -n g-app get configmap orders-migration -o jsonpath='{.data.0007_add_shelf\.sql}'
CMD
}
fix_45() {
  g_run <<'CMD'
kubectl -n g-app delete job orders-migrate && kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'orders-migrate'"
CMD
  echo "# the same change in steps that hold no lock for long: the column, then the old rows in batches, each committed"
  g_each <<'CMD'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SET lock_timeout = '2s'" -c 'ALTER TABLE orders ADD COLUMN IF NOT EXISTS shelf int'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c 'DO $$ DECLARE low bigint := 0; top bigint; BEGIN SELECT max(id) INTO top FROM orders; WHILE low < top LOOP UPDATE orders SET shelf = book_id % 10 WHERE id > low AND id <= low + 20000 AND shelf IS NULL; COMMIT; low := low + 20000; PERFORM pg_sleep(0.1); END LOOP; END $$'
CMD
}

diag_46() {
  logs_of_orders
  g_each <<'CMD'
kubectl -n g-app logs deploy/db --since=1m | grep -o 'duration: [0-9.]* ms  statement: .\{0,60\}\|duration: [0-9.]* ms  execute [^:]*: .\{0,60\}' | tail -n 3
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SELECT calls, round(mean_exec_time::numeric, 1) AS mean_ms, left(query, 70) AS query FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 3"
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "EXPLAIN (ANALYZE, BUFFERS) SELECT coalesce(sum(qty), 0) FROM orders WHERE book_id = 7 AND created_at > now() - interval '1 minute'"
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c '\d orders'
CMD
}
fix_46() {
  g_run <<'CMD'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c 'CREATE INDEX CONCURRENTLY orders_book_created_idx ON orders (book_id, created_at)'
CMD
}

# Changes that move the symptom and leave the cause, as a reader might try
# them. The check must still say "not fixed".
wrong_44() {
  g_run <<'CMD'
kubectl -n g-app patch configmap orders-config --type merge -p '{"data":{"STOCK_MAX_CALLS":"100000"}}' && kubectl -n g-app rollout restart deployment/orders && kubectl -n g-app rollout status deployment/orders --timeout=180s
CMD
}
wrong_45() {
  g_run <<'CMD'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'orders-migrate'"
CMD
}
wrong_46() {
  g_run <<'CMD'
kubectl -n g-app exec deploy/db -- psql -U orders -d orders -c 'CREATE INDEX CONCURRENTLY orders_book_idx ON orders (book_id)'
CMD
}

restart_alone() {
  g_run <<'CMD'
kubectl -n g-app rollout restart deployment/orders deployment/stock deployment/load && for d in stock orders load; do kubectl -n g-app rollout status deployment/$d --timeout=180s; done
CMD
}

scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2900 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and alert"
  echo "## scenario $n: what there is to read, with the fault as injected"
  "diag_$n"
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: a restart of every service, and no fix (expected: not fixed)"
  restart_alone
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed after a restart alone"; FAILS=$((FAILS+1)); }
  if type "wrong_$n" >/dev/null 2>&1; then
    echo "## scenario $n: a change that hides the symptom and leaves the cause (expected: not fixed)"
    "wrong_$n"
    h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed with the cause still there"; FAILS=$((FAILS+1)); }
  fi
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$n"
  echo "## scenario $n: check"
  must_pass check "$n"
  g_timer_lap "scenario $n fixed"
  echo "## scenario $n: reset"
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: the unit tests of the alert rules'
g_each <<'CMD'
docker run --rm --network none -v "$here/g-gauntlet/app:/w:ro" -w /w --entrypoint promtool "$PROM" test rules rules_test.yml || echo 'FAILED: rule tests'
CMD
docker run --rm --network none -v "$here/g-gauntlet/app:/w:ro" -w /w --entrypoint promtool "$PROM" test rules rules_test.yml >/dev/null 2>&1 || FAILS=$((FAILS+1))

echo "## step 3: set up the app pack with scenarios $SCEN"
sample_memory & SAMPLER=$!
g_timer_start
printf '$ g-gauntlet.sh setup app %s\n' "$SCEN"
# shellcheck disable=SC2086
bash "$H" setup app $SCEN
rc=$?
echo "(exit $rc)"; echo
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 4: what runs when nothing is wrong'
g_each <<'CMD'
kubectl config get-contexts -o name
kubectl get nodes
kubectl get pods -n g-app
kubectl get pods -n g-mon
docker exec pg-gauntlet-worker crictl stats -o table 2>/dev/null | awk 'NR==1 || /db|orders|stock|load|prometheus|alertmanager/' | cut -c1-120
kubectl -n g-mon exec deploy/prometheus -- promtool query instant http://127.0.0.1:9090 'sum by (route, code) (rate(load_requests_total[1m]))'
CMD
h list

for n in $SCEN; do scenario "$n"; done

if [ "$SECONDS" -gt 2700 ]; then
  echo "skipped: the blind round (time budget)"
else
  echo '## a blind round: the harness shows only the alert'
  g_timer_start
  G_SEED=3 h blind || FAILS=$((FAILS+1))
  BLIND_N=$(g_state_get injected); BLIND_N=$((10#${BLIND_N:-0}))
  g_timer_lap "blind fault and alert"
  echo "(the recording script reads the number from the harness's state directory; the harness does not print it, and in this pack the alert does not carry it)"
  h check "$BLIND_N"; [ $? -eq 2 ] || { echo "FAILED: check with a number was not refused while a blind scenario was injected"; FAILS=$((FAILS+1)); }
  echo "## blind: check before the fix (expected: not fixed, and no description of a condition)"
  h check; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## blind: the fix"
  "fix_$BLIND_N"
  echo "## blind: check"
  must_pass check
  h reset || FAILS=$((FAILS+1))
fi

echo '## the footprint, then cleanup'
g_footprint
kill "$SAMPLER" 2>/dev/null; SAMPLER=
g_each <<'CMD'
sort -n "$MEM" | tail -1 | awk '{print "peak of the two node containers together: " $1 " MiB"}'
wc -l < "$MEM" | awk '{print $1 " samples, one each ten seconds or so"}'
CMD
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
