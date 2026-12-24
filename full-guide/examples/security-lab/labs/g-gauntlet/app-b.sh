# Appendix G gauntlet, the app pack, second file: scenarios 44 to 46. Sourced by
# g-gauntlet.sh. app-base.sh builds the service they break.
#
#   44  app-orders-stopped  25 min  Orders stop going through
#   45  app-orders-hanging  25 min  Orders hang and then fail
#   46  app-orders-crawling 25 min  Orders take too long
#
# Chapters they rest on: 20.01 to 20.05, 02.08, 15.07 and 06.01 to 06.03.
#
# Everything is changed in the namespace g-app and put back by app_reset (45
# also removes what it added there first). Each inject waits until Alertmanager
# holds the alert, so what inject prints is what a person on call would be sent.
# Read on only if you want the faults.

g_register 44 app app-orders-stopped 25 "Orders stop going through"
g_register 45 app app-orders-hanging 25 "Orders hang and then fail"
g_register 46 app app-orders-crawling 25 "Orders take too long"

# --- 44: a goroutine that is never released ----------------------------------------

# The goroutines of the orders Pods that are blocked sending on a channel, in
# the service's own code. Fails if a Pod's goroutine dump cannot be read.
s44_blocked() {
  local ip ips dump total=0 n
  ips=$(kubectl -n g-app get pods -l app=orders -o jsonpath='{.items[*].status.podIP}')
  [ -n "$ips" ] || return 1
  for ip in $ips; do
    dump=$(app_get "http://$ip:6060/debug/pprof/goroutine?debug=2") || return 1
    case "$dump" in *'goroutine '*) ;; *) return 1 ;; esac
    n=$(printf '%s\n' "$dump" | awk 'BEGIN {RS = ""} /^goroutine [0-9]+ [^\n]*\[chan send/ && /main\./ {n++} END {print n + 0}')
    total=$((total + n))
  done
  echo "$total"
}
# True if, after the stock service has been slow for eight seconds, no
# goroutine of orders is left waiting for a receiver that will not come.
s44_cause_gone() {
  local n
  app_stock 'test=700ms&for=8s' || return 1
  sleep 12
  n=$(s44_blocked) || return 1
  [ "$n" = 0 ]
}
s44_prep() { :; }
s44_inject() {
  app_stock_work 150ms && app_cfg STOCK_HEDGE_AFTER 100ms && app_restart orders && app_alert_wait OrdersErrorRatioHigh
}
s44_symptom() { app_alert_page; }
s44_check() { app_check s44_cause_gone; }
s44_reset() { app_reset; }

# --- 45: a schema change that blocks writers ---------------------------------------

# A migration in one transaction: the ALTER TABLE holds its lock on orders
# until the slow backfill after it commits. A failed run is started again.
s45_job_yaml() {
  cat <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: orders-migrate, namespace: g-app, labels: {gauntlet.example/part: app}}
spec:
  backoffLimit: 1000
  template:
    metadata: {labels: {app: orders-migrate}}
    spec:
      restartPolicy: OnFailure
      serviceAccountName: app
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: migrate
          image: $APP_PG
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          env:
            - {name: PGAPPNAME, value: orders-migrate}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db, key: password}}}
          command: ["psql", "-h", "db", "-U", "orders", "-d", "orders", "-v", "ON_ERROR_STOP=1", "-f", "/migration/0007_add_shelf.sql"]
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
          volumeMounts: [{name: migration, mountPath: /migration, readOnly: true}]
      volumes: [{name: migration, configMap: {name: orders-migration}}]
YAML
}
s45_migration() {
  cat <<'SQL'
-- Orders get the shelf they are picked from.
BEGIN;
ALTER TABLE orders ADD COLUMN IF NOT EXISTS shelf int;
-- One row at a time with a pause, to go easy on the database.
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT id FROM orders WHERE shelf IS NULL ORDER BY id LOOP
    UPDATE orders SET shelf = book_id % 10 WHERE id = r.id;
    PERFORM pg_sleep(0.5);
  END LOOP;
END $$;
COMMIT;
SQL
}
# True if no session holds or waits for a lock on orders that stops writers, no
# Job of the namespace is still to finish, and the table still has its history.
# A Job that has ended, as Complete or as Failed, has finished.
s45_cause_gone() {
  local n jobs rows
  n=$(app_sql "SELECT count(*) FROM pg_locks WHERE relation = 'orders'::regclass AND mode IN ('ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock')") || return 1
  jobs=$(kubectl -n g-app get jobs -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Complete")].status}{.status.conditions[?(@.type=="Failed")].status}{"."}{"\n"}{end}') || return 1
  [ "$n" = 0 ] && ! printf '%s\n' "$jobs" | grep -qx '\.' || return 1
  # Counted last: while the table is locked, counting it would wait for the lock.
  rows=$(app_history_rows) || return 1
  [ "$rows" -ge $((APP_HISTORY - 100000)) ]
}
s45_prep() { :; }
s45_inject() {
  s45_migration > "$(app_dir)/0007_add_shelf.sql"
  kubectl -n g-app create configmap orders-migration --from-file="$(app_dir)/0007_add_shelf.sql" --dry-run=client -o yaml | kubectl apply -f - >/dev/null &&
    s45_job_yaml | kubectl apply -f - >/dev/null && app_alert_wait OrdersErrorRatioHigh
}
s45_symptom() { app_alert_page; }
s45_check() { app_check s45_cause_gone; }
s45_reset() {
  kubectl -n g-app delete job orders-migrate --ignore-not-found --cascade=foreground --timeout=90s >/dev/null || return 1
  kubectl -n g-app delete configmap orders-migration --ignore-not-found >/dev/null
  app_reset
}

# --- 46: an index that is gone -----------------------------------------------------

# True if the service's lookup of a book's recent orders reads under a thousand
# pages, and the table still has its history.
s46_cause_gone() {
  local plan rows
  plan=$(app_sql "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT coalesce(sum(qty), 0) FROM orders WHERE book_id = 7 AND created_at > now() - interval '1 minute'") || return 1
  rows=$(app_history_rows) || return 1
  [ "$rows" -ge $((APP_HISTORY - 100000)) ] || return 1
  printf '%s' "$plan" | python3 -I -c 'import json, sys
p = json.load(sys.stdin)[0]["Plan"]
sys.exit(0 if p["Shared Hit Blocks"] + p["Shared Read Blocks"] < 1000 else 1)'
}
s46_prep() { :; }
s46_inject() {
  app_sql 'DROP INDEX orders_book_created_idx' >/dev/null && app_sql 'SELECT pg_stat_statements_reset()' >/dev/null &&
    app_alert_wait OrdersErrorRatioHigh
}
s46_symptom() { app_alert_page; }
s46_check() { app_check s46_cause_gone; }
s46_reset() { app_reset; }
