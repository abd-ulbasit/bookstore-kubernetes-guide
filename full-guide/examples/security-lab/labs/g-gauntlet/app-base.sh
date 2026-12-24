# Appendix G gauntlet, the app pack: the service every scenario of the pack
# breaks. Sourced by g-gauntlet.sh; it registers no scenario. app-a.sh and
# app-b.sh hold the scenarios.
#
# What it builds, once, at setup (base_app). Two namespaces, both restricted,
# each with the ServiceAccount "app" and the default-deny NetworkPolicy of
# g_ns_make, plus the two allows that let Prometheus scrape:
#   g-app  db      PostgreSQL 16 (image pinned by digest), one Pod, emptyDir,
#                  with fsync off so that a slow disk does not look like a
#                  fault; never set that on data you need. Its orders table
#                  starts with 2,000,000 rows of history
#          orders  the chapter 20.01 orders service. The image is built here
#                  from a copy of examples/services/orders with app/*.go added
#                  and one line in main.go; the chapter's program is unchanged.
#                  It reserves stock over TLS before it stores an order.
#          stock   the stock service (app/depot), TLS on 8443, metrics on 9000
#          load    steady traffic: 60 orders and 30 book reads a second
#   g-mon  prometheus     a plain Prometheus with app/rules.yml, no operator
#          alertmanager   one Alertmanager, with no receiver
# No scenario has a namespace of its own, so an alert does not say which
# scenario is injected. Read on only if you want the faults: the settings and
# the restore steps below give answers away. A throwaway CA and certificates are made under
# $G_HOME/work/app at setup and go away with teardown; the database password
# is random and is never printed.
#
# For a scenario the file gives: app_cfg, app_restart, app_stock,
# app_stock_work, app_q, app_alert_wait, app_alert_page, app_check and
# app_reset. app_check leaves its measured line in
# $G_HOME/work/app/last-check.log. app_sql runs a statement in the database and
# app_reset also puts the orders table back (app_db_restore).

readonly APP_IMAGE=gauntlet/app-orders:1
readonly APP_PG=postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 # 16.16-alpine
readonly APP_PROM=quay.io/prometheus/prometheus@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438 # v3.17.0
readonly APP_AM=quay.io/prometheus/alertmanager@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09 # v0.35.1

app_dir() { echo "$G_HOME/work/app"; }

# The index the orders service's lookup of a book's recent orders relies on,
# and the rows of order history, older than a day, that the table starts with.
readonly APP_INDEX='CREATE INDEX IF NOT EXISTS orders_book_created_idx ON orders (book_id, created_at)'
readonly APP_HISTORY=2000000

# --- the image ----------------------------------------------------------------

app_build() {
  local d src=$here/../../services/orders ctx
  d=$(app_dir); ctx=$d/ctx
  rm -rf "$ctx"; mkdir -p "$ctx/cmd/depot" "$d/certs" || return 1
  cp -R "$src"/. "$ctx"/ && cp "$here"/g-gauntlet/app/*.go "$ctx"/ && cp "$here/g-gauntlet/app/depot/main.go" "$ctx/cmd/depot/" && cp "$here/g-gauntlet/app/orders-app.dockerfile" "$ctx/Dockerfile" || return 1
  awk '{print} /^\ts := newServer\(cfg, log, db\)$/ {print "\tappInstall(s, db, log)"; n++} END {exit n != 1}' "$src/main.go" > "$ctx/main.go" ||
    { echo "g-gauntlet: examples/services/orders/main.go no longer has the line the pack adds to" >&2; return 1; }
  docker build -q -t "$APP_IMAGE" "$ctx" >/dev/null || return 1
  docker run --rm --user "$(id -u):$(id -g)" -v "$d/certs:/out" --entrypoint /depot "$APP_IMAGE" certs /out || return 1
  kind load docker-image "$APP_IMAGE" --name "$G_CLUSTER" >/dev/null 2>&1
}

# --- manifests ----------------------------------------------------------------

# app_pod NAME IMAGE UID REPLICAS EXTRA-CONTAINER-YAML VOLUME-YAML: a Deployment
# with the section 1 baseline. The two YAML arguments are flow sequences or
# mappings written by the callers below.
app_deploy() {
  local ns=$1 name=$2 image=$3 uid=$4 container=$5 mounts=$6 volumes=$7
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: $ns, labels: {app: $name, gauntlet.example/part: app}}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: $name}}
  template:
    metadata: {labels: {app: $name}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext: {runAsNonRoot: true, runAsUser: $uid, runAsGroup: $uid, fsGroup: $uid, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: $name
          image: $image
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
$container
          volumeMounts: [{name: tmp, mountPath: /tmp}$mounts]
      volumes: [{name: tmp, emptyDir: {}}$volumes]
YAML
}

app_svc() { # NS NAME APP PORTS [EXTRA]
  printf -- '---\napiVersion: v1\nkind: Service\nmetadata: {name: %s, namespace: %s, labels: {gauntlet.example/part: app}}\nspec: {selector: {app: %s}, ports: [%s]%s}\n' "$2" "$1" "$3" "$4" "${5:-}"
}

app_db_yaml() {
  app_deploy g-app db "$APP_PG" 70 \
'          args: ["-c", "shared_preload_libraries=pg_stat_statements", "-c", "log_min_duration_statement=200ms", "-c", "fsync=off", "-c", "synchronous_commit=off", "-c", "full_page_writes=off", "-c", "max_wal_size=256MB"]
          env:
            - {name: POSTGRES_USER, value: orders}
            - {name: POSTGRES_PASSWORD, valueFrom: {secretKeyRef: {name: db, key: password}}}
            - {name: PGDATA, value: /var/lib/postgresql/data/pg}
          ports: [{containerPort: 5432}]
          readinessProbe: {exec: {command: [pg_isready, -h, 127.0.0.1, -U, orders]}, periodSeconds: 3}
          resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 1Gi}}' \
    ', {name: data, mountPath: /var/lib/postgresql/data}, {name: run, mountPath: /var/run/postgresql}, {name: init, mountPath: /docker-entrypoint-initdb.d, readOnly: true}' \
    ', {name: data, emptyDir: {sizeLimit: 4Gi}}, {name: run, emptyDir: {}}, {name: init, configMap: {name: db-init}}'
  app_svc g-app db db '{port: 5432}'
}

# The orders service's settings, as they are when nothing is wrong.
app_config_yaml() {
  cat <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: orders-config, namespace: g-app, labels: {gauntlet.example/part: app}}
data:
  POOL_SIZE: "8"
  MAX_IN_FLIGHT: "64"
  MAX_QUEUE: "64"
  CACHE_TTL: "1s"
  DB_WORK: "5ms"
  TX_SCOPE: "insert"
  STOCK_URL: "https://stock.g-app.svc:8443/reserve"
  STOCK_CA: "/ca/ca.crt"
  STOCK_ATTEMPTS: "2"
  STOCK_TRY_TIMEOUT: "800ms"
  STOCK_RETRY_BUDGET: "0.1"
  STOCK_HEDGE_AFTER: "off"
  STOCK_MAX_CALLS: "64"
  DEBUG_ADDR: ":6060"
YAML
}

app_services_yaml() {
  app_config_yaml
  echo ---
  app_deploy g-app orders "$APP_IMAGE" 65532 \
'          imagePullPolicy: Never
          envFrom: [{configMapRef: {name: orders-config}}]
          env: [{name: DB_DSN, valueFrom: {secretKeyRef: {name: db, key: dsn}}}]
          ports: [{containerPort: 8080}, {containerPort: 6060}]
          readinessProbe: {httpGet: {path: /readyz, port: 8080}, periodSeconds: 3, timeoutSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 32Mi}, limits: {memory: 256Mi}}' \
    ', {name: ca, mountPath: /ca, readOnly: true}' ', {name: ca, configMap: {name: stock-ca}}'
  app_svc g-app orders orders '{port: 8080}'
  # Metrics stay reachable while the Pod is not Ready.
  app_svc g-app orders-metrics orders '{port: 8080}' ', clusterIP: None, publishNotReadyAddresses: true'
  echo ---
  app_deploy g-app stock "$APP_IMAGE" 65532 \
'          imagePullPolicy: Never
          command: ["/depot", "stock"]
          env: [{name: WORK, value: 20ms}]
          ports: [{containerPort: 8443}, {containerPort: 9000}]
          readinessProbe: {httpGet: {path: /healthz, port: 9000}, periodSeconds: 3}
          resources: {requests: {cpu: 100m, memory: 24Mi}, limits: {memory: 128Mi}}' \
    ', {name: tls, mountPath: /tls, readOnly: true}' ', {name: tls, secret: {secretName: stock-tls}}'
  app_svc g-app stock stock '{name: https, port: 8443}, {name: control, port: 9000}'
  echo ---
  app_deploy g-app load "$APP_IMAGE" 65532 \
'          imagePullPolicy: Never
          command: ["/depot", "load"]
          env: [{name: TARGET, value: "http://orders:8080"}, {name: ORDER_RATE, value: "60"}, {name: BOOK_RATE, value: "30"}]
          ports: [{containerPort: 9000}]
          readinessProbe: {httpGet: {path: /metrics, port: 9000}, periodSeconds: 3}
          resources: {requests: {cpu: 100m, memory: 24Mi}, limits: {memory: 128Mi}}' '' ''
  app_svc g-app load load '{port: 9000}'
}

app_mon_yaml() {
  app_deploy g-mon prometheus "$APP_PROM" 65534 \
'          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=6h"]
          ports: [{containerPort: 9090}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9090}, periodSeconds: 3}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}' \
    ', {name: config, mountPath: /etc/prometheus, readOnly: true}, {name: data, mountPath: /prometheus}' \
    ', {name: config, configMap: {name: prometheus}}, {name: data, emptyDir: {sizeLimit: 1Gi}}'
  app_svc g-mon prometheus prometheus '{port: 9090}'
  echo ---
  app_deploy g-mon alertmanager "$APP_AM" 65534 \
'          args: ["--config.file=/etc/alertmanager/alertmanager.yml", "--storage.path=/alertmanager", "--cluster.listen-address="]
          ports: [{containerPort: 9093}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9093}, periodSeconds: 3}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}' \
    ', {name: config, mountPath: /etc/alertmanager, readOnly: true}, {name: data, mountPath: /alertmanager}' \
    ', {name: config, configMap: {name: alertmanager}}, {name: data, emptyDir: {}}'
  app_svc g-mon alertmanager alertmanager '{port: 9093}'
}

app_prom_config() {
  cat <<'YAML'
global: {scrape_interval: 5s, scrape_timeout: 4s, evaluation_interval: 5s}
rule_files: [/etc/prometheus/rules.yml]
alerting:
  alertmanagers:
    - static_configs: [{targets: ["alertmanager:9093"]}]
scrape_configs:
  - job_name: orders
    static_configs: [{targets: ["orders-metrics.g-app.svc:8080"], labels: {namespace: g-app}}]
  - job_name: stock
    static_configs: [{targets: ["stock.g-app.svc:9000"], labels: {namespace: g-app}}]
  - job_name: load
    static_configs: [{targets: ["load.g-app.svc:9000"], labels: {namespace: g-app}}]
YAML
}

# app_certs_apply NAME: the CA, its key, and the server certificate NAME (tls
# or old) as Secrets and a ConfigMap.
app_certs_apply() {
  local c; c=$(app_dir)/certs
  kubectl -n g-app create secret generic stock-issuer --from-file=ca.crt="$c/ca.crt" --from-file=ca.key="$c/ca.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null &&
    kubectl -n g-app create configmap stock-ca --from-file=ca.crt="$c/ca.crt" --dry-run=client -o yaml | kubectl apply -f - >/dev/null &&
    kubectl -n g-app create secret tls stock-tls --cert="$c/$1.crt" --key="$c/$1.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

app_netpol_yaml() {
  cat <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-scrape, namespace: g-app, labels: {gauntlet.example/part: app}}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: g-mon}}}]
      ports: [{protocol: TCP, port: 8080}, {protocol: TCP, port: 9000}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-scrape, namespace: g-mon, labels: {gauntlet.example/part: app}}
spec:
  podSelector: {matchLabels: {app: prometheus}}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: g-app}}}]
      ports: [{protocol: TCP, port: 8080}, {protocol: TCP, port: 9000}]
YAML
}

app_rollouts() { # NS DEPLOYMENT...
  local ns=$1 d; shift
  for d in "$@"; do kubectl -n "$ns" rollout status "deployment/$d" --timeout=240s >/dev/null || return 1; done
}

base_app() {
  local pw
  base_all || return 1
  echo "g-gauntlet: building the service image and loading it into the cluster"
  app_build || return 1
  echo "g-gauntlet: starting the database, the services and monitoring"
  g_ns_make g-app "" yes && g_ns_make g-mon "" yes && app_netpol_yaml | kubectl apply -f - >/dev/null || return 1
  pw=$(openssl rand -hex 16) || return 1
  kubectl -n g-app create secret generic db --from-literal=password="$pw" --from-literal=dsn="postgres://orders:$pw@db:5432/orders?sslmode=disable" >/dev/null || return 1
  { cat "$here/../../services/orders/schema.sql"; echo "$APP_INDEX;"; echo 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements;'; } > "$(app_dir)/schema.sql"
  kubectl -n g-app create configmap db-init --from-file="$(app_dir)/schema.sql" >/dev/null || return 1
  app_certs_apply tls || return 1
  app_db_yaml | kubectl apply -f - >/dev/null && app_rollouts g-app db || return 1
  echo "g-gauntlet: filling the orders table with its history"
  app_db_restore || return 1
  app_services_yaml | kubectl apply -f - >/dev/null && app_rollouts g-app stock orders load || return 1
  app_prom_config > "$(app_dir)/prometheus.yml"
  printf 'route: {receiver: none, group_by: [alertname], group_wait: 5s, group_interval: 10s, repeat_interval: 1h}\nreceivers: [{name: none}]\n' > "$(app_dir)/alertmanager.yml"
  kubectl -n g-mon create configmap prometheus --from-file="$(app_dir)/prometheus.yml" --from-file="$here/g-gauntlet/app/rules.yml" >/dev/null || return 1
  kubectl -n g-mon create configmap alertmanager --from-file="$(app_dir)/alertmanager.yml" >/dev/null || return 1
  app_mon_yaml | kubectl apply -f - >/dev/null && app_rollouts g-mon prometheus alertmanager
}

# --- reading the cluster --------------------------------------------------------

# app_q PROMQL: the value of the first series of an instant query, or nothing.
app_q() {
  kubectl -n g-mon exec deploy/prometheus -- promtool query instant -o json http://127.0.0.1:9090 "$1" 2>/dev/null |
    python3 -I -c 'import json,sys
r = json.load(sys.stdin)
print(r[0]["value"][1] if r else "")' 2>/dev/null
}

# app_num A OP B: compare two numbers; false if A is missing or not a number.
app_num() { python3 -I -c 'import math,operator,sys
a, op, b = float(sys.argv[1]), sys.argv[2], float(sys.argv[3])
sys.exit(0 if not math.isnan(a) and {"<=": operator.le, ">=": operator.ge, "<": operator.lt}[op](a, b) else 1)' "$1" "$2" "$3" 2>/dev/null; }

app_alerts_json() { kubectl -n g-mon exec deploy/alertmanager -- wget -q -O - 'http://127.0.0.1:9093/api/v2/alerts?active=true&silenced=true&inhibited=true' 2>/dev/null; }
app_alert_firing() { app_alerts_json | grep -q "\"alertname\":\"$1\""; }
app_no_alerts() { [ "$(app_alerts_json | tr -d '[:space:]')" = '[]' ] && [ -z "$(app_q 'count(ALERTS)')" ]; }
# app_alert_wait NAME: wait until NAME fires, then give the others time to.
app_alert_wait() { g_wait 300 app_alert_firing "$1" && sleep 25; }

# The alerts as the person on call gets them, read from the Alertmanager.
app_alert_page() {
  g_say "You are on call for the orders service, and this arrived:"
  echo
  app_alerts_json | python3 -I -c '
import json, sys
for a in sorted(json.load(sys.stdin), key=lambda a: (a["startsAt"], a["labels"]["alertname"])):
    labels = dict(a["labels"])
    print("ALERT    " + labels.pop("alertname"))
    print("labels   " + " ".join(f"{k}={v}" for k, v in sorted(labels.items())))
    print("summary  " + a["annotations"].get("summary", ""))
    print("started  " + a["startsAt"][:19] + "Z")
    print("runbook  " + a["annotations"].get("runbook_url", ""))
    print()
'
  g_say "The service runs in the namespace g-app; Prometheus and Alertmanager run in g-mon."
}

# --- acting on the cluster ------------------------------------------------------

# app_cfg KEY VALUE...: set keys of the orders service's ConfigMap.
app_cfg() {
  local json="" sep=""
  while [ $# -ge 2 ]; do json="$json$sep\"$1\":\"$2\""; sep=,; shift 2; done
  kubectl -n g-app patch configmap orders-config --type merge -p "{\"data\":{$json}}" >/dev/null
}
app_restart() { local d; for d in "$@"; do kubectl -n g-app rollout restart "deployment/$d" >/dev/null || return 1; done; app_rollouts g-app "$@"; }
app_get() { kubectl -n g-app exec deploy/load -- /depot get "$1" 2>/dev/null; }
# app_stock_work TIME: how long the stock service takes over a reservation. It
# is part of the Deployment, so a restart of stock does not undo it.
app_stock_work() { kubectl -n g-app set env deployment/stock "WORK=$1" >/dev/null && app_rollouts g-app stock; }
# app_stock QUERY: the stock service's test control (/delay), over plain HTTP,
# on every stock Pod: a request to the Service reaches only one of them.
app_stock() {
  local ip ips
  ips=$(kubectl -n g-app get pods -l app=stock -o jsonpath='{.items[*].status.podIP}')
  [ -n "$ips" ] || return 1
  for ip in $ips; do app_get "http://$ip:9000/delay?$1" >/dev/null || return 1; done
}

# --- check and reset --------------------------------------------------------------

# The target, as the caller of the service sees it over the last 45 seconds:
# the whole traffic arrives, 99% of orders and of book reads succeed, and 95%
# of orders are answered within half a second.
app_target_met() {
  local rate orders books p95
  rate=$(app_q 'sum(increase(load_requests_total{route="orders"}[45s])) / 45')
  orders=$(app_q 'sum(increase(load_requests_total{route="orders",code="201"}[45s])) / sum(increase(load_requests_total{route="orders"}[45s]))')
  books=$(app_q 'sum(increase(load_requests_total{route="books",code="200"}[45s])) / sum(increase(load_requests_total{route="books"}[45s]))')
  p95=$(app_q 'histogram_quantile(0.95, sum by (le) (rate(load_request_duration_seconds_bucket{route="orders"}[45s])))')
  printf 'measured over 45s: %.0f orders/s offered, %.3f of orders and %.3f of book reads ok, p95 of orders %.2fs\n' \
    "${rate:-0}" "${orders:-0}" "${books:-0}" "${p95:-0}" | tee "$(app_dir)/last-check.log" >&3
  app_num "$rate" '>=' 50 && app_num "$orders" '>=' 0.99 && app_num "$books" '>=' 0.99 && app_num "$p95" '<' 0.5
}

# app_check CAUSE_FUNCTION: the three conditions every scenario of the pack
# has, with the same words, so that a check names nothing. CAUSE_FUNCTION may
# act on the cluster to test it, and leaves it as it found it.
app_check() {
  exec 3>&1
  # Longer than the 45s measured, so that the seconds in which a rollout that
  # has just ended settles are not counted.
  sleep 55
  g_check 'the service meets its target under load for 45 seconds' app_target_met
  g_check 'no alert is firing' app_no_alerts
  g_check 'the cause is gone (the harness tests it)' "$1"
  exec 3>&-
  g_check_result
}

# app_sql SQL: run it in the database, print the rows alone.
app_sql() { kubectl -n g-app exec deploy/db -- psql -U orders -d orders -v ON_ERROR_STOP=1 -qtAc "$1"; }
app_history_rows() { app_sql "SELECT count(*) FROM orders WHERE created_at < now() - interval '1 day'"; }

# Put the database into its starting shape: no other session, no setting and no
# trigger added since set-up, the columns and the one index of set-up, and the
# history of the orders table. The rows the load wrote stay.
app_db_restore() {
  local n q
  for q in 'ALTER SYSTEM RESET ALL' 'ALTER DATABASE orders RESET ALL' 'ALTER ROLE orders RESET ALL' 'SELECT pg_reload_conf()'; do
    app_sql "$q" >/dev/null || return 1
  done
  app_sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = 'orders' AND backend_type = 'client backend' AND pid <> pg_backend_pid()" >/dev/null &&
    app_sql "DO \$\$ DECLARE t name; BEGIN FOR t IN SELECT tgname FROM pg_trigger WHERE tgrelid = 'orders'::regclass AND NOT tgisinternal LOOP EXECUTE format('DROP TRIGGER %I ON orders', t); END LOOP; END \$\$" >/dev/null &&
    app_sql 'ALTER TABLE orders DROP COLUMN IF EXISTS shelf' >/dev/null &&
    app_sql "DO \$\$ DECLARE i text; BEGIN FOR i IN SELECT indexrelid::regclass::text FROM pg_index WHERE indrelid = 'orders'::regclass AND NOT indisprimary LOOP EXECUTE 'DROP INDEX ' || i; END LOOP; END \$\$" >/dev/null || return 1
  n=$(app_history_rows) || return 1
  if [ "$n" -lt $((APP_HISTORY - 100000)) ]; then
    app_sql "INSERT INTO orders (book_id, qty, created_at, status) SELECT 1 + n % 100, 1, now() - interval '25 hours' - n * interval '3 seconds', 'published' FROM generate_series(1, $APP_HISTORY) AS n" >/dev/null || return 1
  fi
  # No parallel workers for VACUUM: on a large table they need more /dev/shm
  # than a Pod has.
  app_sql "$APP_INDEX" >/dev/null && app_sql 'VACUUM (ANALYZE, PARALLEL 0) orders' >/dev/null &&
    app_sql 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements' >/dev/null && app_sql 'SELECT pg_stat_statements_reset()' >/dev/null
}

# Put the pack's services, their settings, the certificates and the database
# back, and delete every Job of the namespace.
app_reset() {
  kubectl -n g-app delete jobs --all --cascade=foreground --timeout=90s >/dev/null || return 1
  kubectl -n g-app delete deployment orders stock load --ignore-not-found --timeout=90s >/dev/null || return 1
  app_db_yaml | kubectl apply -f - >/dev/null && app_rollouts g-app db || return 1
  app_db_restore || return 1
  app_certs_apply tls || return 1
  kubectl -n g-app delete configmap orders-config --ignore-not-found >/dev/null
  app_services_yaml | kubectl apply -f - >/dev/null && app_rollouts g-app stock orders load
}

# --- known good -----------------------------------------------------------------

app_up() { app_num "$(app_q 'sum(up)')" '>=' 3; }
app_serving() { app_num "$(app_q 'sum(rate(load_requests_total{code="201"}[15s]))')" '>=' 50; }
known_good_app() {
  g_kg 'Prometheus scrapes the three services' 120 app_up
  g_kg 'orders are placed at the offered rate' 180 app_serving
  g_kg 'no alert is firing' 240 app_no_alerts
}
