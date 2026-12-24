# Appendix G gauntlet, the app pack, first file: scenarios 41 to 43. Sourced by
# g-gauntlet.sh. app-base.sh builds the service they break.
#
#   41  app-orders-and-books  25 min  Orders and book lookups are failing
#   42  app-orders-slow       25 min  Orders are slow and failing
#   43  app-orders-failing    20 min  Orders are failing
#
# Chapters they rest on: 20.01, 20.02, 20.03, 02.08, 11.12 and 06.01 to 06.03.
#
# Everything is changed in the namespace g-app and put back by app_reset. Each
# inject waits until Alertmanager holds the alert, so what inject prints is
# what a person on call would be sent. Read on only if you want the faults.

g_register 41 app app-orders-and-books 25 "Orders and book lookups are failing"
g_register 42 app app-orders-slow 25 "Orders are slow and failing"
g_register 43 app app-orders-failing 20 "Orders are failing"

# --- 41: a database connection held across a call to another service ---------------

# True if no session of the database ever sat in an open transaction for more
# than 50 ms, sampled while the stock service takes half a second.
s41_cause_gone() {
  local i n worst=0
  app_stock 'test=500ms&for=12s' || return 1
  for i in 1 2 3 4 5 6 7 8; do
    sleep 1
    n=$(kubectl -n g-app exec deploy/db -- psql -U orders -d orders -tAc "SELECT count(*) FROM pg_stat_activity WHERE state = 'idle in transaction' AND now() - state_change > interval '50 milliseconds'") || return 1
    [ "$n" -gt "$worst" ] && worst=$n
  done
  [ "$worst" = 0 ]
}
s41_prep() { :; }
s41_inject() {
  app_stock_work 200ms && app_cfg TX_SCOPE order && app_restart orders && app_alert_wait OrdersErrorRatioHigh
}
s41_symptom() { app_alert_page; }
s41_check() { app_check s41_cause_gone; }
s41_reset() { app_reset; }

# --- 42: a retry policy that multiplies the load -----------------------------------

# The retries so far and the reservations so far, summed over the orders Pods.
s42_counts() {
  local ip
  for ip in $(kubectl -n g-app get pods -l app=orders -o jsonpath='{.items[*].status.podIP}'); do
    app_get "http://$ip:8080/metrics"
  done | awk '/^stock_calls_total/ {c += $2} /^stock_reservations_total/ {r += $2} END {printf "%.0f %.0f\n", c, r}'
}
# True if, while every call to the stock service fails for ten seconds, it is
# called no more than twice for each reservation.
s42_cause_gone() {
  local c0 r0 c1 r1
  read -r c0 r0 <<<"$(s42_counts)"
  app_stock 'fail=1&for=10s' || return 1
  sleep 13
  read -r c1 r1 <<<"$(s42_counts)"
  [ "$((r1 - r0))" -ge 100 ] && [ "$((c1 - c0))" -le "$(((r1 - r0) * 205 / 100))" ]
}
# The storm sustains itself once started. The restart of orders can start it;
# the short slow spell at the end makes sure that it has started.
s42_prep() { :; }
s42_inject() {
  app_stock_work 200ms && app_cfg STOCK_ATTEMPTS 6 STOCK_TRY_TIMEOUT 300ms STOCK_RETRY_BUDGET off &&
    app_restart orders && sleep 10 && app_stock 'test=1s&for=10s' && app_alert_wait OrdersErrorRatioHigh
}
s42_symptom() { app_alert_page; }
s42_check() { app_check s42_cause_gone; }
s42_reset() { app_reset; }

# --- 43: a server certificate that has expired -------------------------------------

# True if, with the CA bundle that orders mounts, the stock service's
# certificate verifies under the name orders calls and has a day or more left.
s43_cause_gone() {
  local url
  url=$(kubectl -n g-app get configmap orders-config -o jsonpath='{.data.STOCK_URL}')
  case "$url" in https://*) ;; *) return 1 ;; esac
  kubectl -n g-app exec deploy/orders -- /depot verify "${url%/reserve}/healthz" /ca/ca.crt
}
s43_prep() { :; }
s43_inject() { app_certs_apply old && app_restart stock && app_alert_wait OrdersErrorRatioHigh; }
s43_symptom() { app_alert_page; }
s43_check() { app_check s43_cause_gone; }
s43_reset() { app_reset; }
