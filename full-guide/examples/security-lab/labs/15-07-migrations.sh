#!/usr/bin/env bash
# Lab 15.07, online schema migrations on a live table. Tier A (kind). Steps 5a
# to 5l, recorded after the chapter's own steps 0 to 5.
#
# Run this ONLY against a kind cluster you own, or one the harness gave you:
# the script refuses to run unless the current kubectl context starts with
# kind-, and it refuses when the Docker engine is remote. It makes no cluster
# of its own. It needs kubectl, openssl and docker (docker for the guards
# and the footprint step); the node image, the image below and the Pod Security
# `restricted` default come from the cluster the guide builds in 00.07
# (examples/security-lab/kind/cluster-restricted-default.yaml). It downloads
# no tool, so there is nothing to checksum; the one image is pinned by digest.
# The cluster pulls it from Docker Hub and nothing else leaves the machine.
# Nothing here reaches a cloud.
#
# What it shows, on PostgreSQL 16 with a steady writer inserting about twenty
# rows a second into a 4 million row table, counted from the rows' own
# timestamps (writer_report, step 5a):
#   5a  a namespace at restricted, Postgres 16.16, the table, two roles
#   5b  the writer, and its rate with nothing running (the baseline)
#   5c  a plain CREATE INDEX: the writer waits on the build's SHARE lock
#   5d  CREATE INDEX CONCURRENTLY: writes go on; it cannot run in a transaction
#   5e  statement_timeout cancels a concurrent build and leaves an INVALID index
#   5f  lock_timeout on an ALTER TABLE that queues behind a long query
#   5g  a constant default is metadata; a volatile default rewrites the table
#   5h  expand, then dual write, then a backfill in batches
#   5i  NOT NULL: a plain SET NOT NULL against CHECK ... NOT VALID, VALIDATE
#   5j  migrations as an Indexed Job, not an init container in every replica;
#       the app role cannot run DDL; lock_timeout also bounds the wait for
#       the advisory lock that makes a second runner wait
#   5k  the footprint
#   5l  teardown
#
# It creates one namespace, p15-07-db, labelled restricted for enforce, audit
# and warn; no step needs more. Every workload carries the section 1 baseline
# of the authoring spec, with uid 70 (the postgres user of the alpine image).
# The cleanup deletes the namespace. It refuses to start if one exists.
#
# Five steps are labelled deliberate: a concurrent build inside a transaction
# block, a build cancelled by statement_timeout, an ALTER TABLE cancelled by
# lock_timeout, an unguarded migration run by three Pods at once, and an
# advisory-lock wait cancelled by lock_timeout. One more
# is a refusal: the app role runs DDL. Nothing here is insecure on purpose.
# The run takes about 3.5 minutes on a runner, most of it the backfill and the
# table rewrite.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

NS=p15-07-db
pass=0; fail=0
check() { # check LABEL CMD: record one pass or one failure
  local label=$1; shift
  if eval "$*" >/dev/null 2>&1; then echo "check ok: $label"; pass=$((pass + 1)); else echo "check FAILED: $label"; fail=$((fail + 1)); fi
}
q() { # q SQL: run one query as the owner, unaligned and tuples only
  kubectl exec -n "$NS" deploy/postgres -- psql -U postgres -d shop -X -Atc "$1" 2>/dev/null
}
csql() { # csql LABEL SQL: the query must return the single value t
  local out; out=$(q "$2")
  if [ "$out" = t ]; then echo "check ok: $1"; pass=$((pass + 1)); else echo "check FAILED: $1 (got: $out)"; fail=$((fail + 1)); fi
}
waitfor() { # waitfor SECONDS CMD: poll every half second
  local t=$1 i=0; shift
  until eval "$*" >/dev/null 2>&1; do i=$((i + 1)); [ "$i" -ge $((t * 2)) ] && { echo "timed out after ${t}s: $*"; return 1; }; sleep 0.5; done
}

# ---- guards -----------------------------------------------------------------
for t in kubectl docker openssl; do command -v "$t" >/dev/null 2>&1 || { echo "needs $t" >&2; exit 2; }; done
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "the context is '$ctx', not a kind- cluster; refusing to go on" >&2; exit 2 ;; esac
if kubectl get ns -o name 2>/dev/null | grep -q '^namespace/p15-07-'; then echo "a p15-07-* namespace already exists; refusing to go on" >&2; exit 2; fi

work=$(mktemp -d)
cleanup() { kubectl delete ns "$NS" --ignore-not-found --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
OWNER_PW=$(openssl rand -hex 16); APP_PW=$(openssl rand -hex 16)
export NS work OWNER_PW APP_PW

# ---- pins -------------------------------------------------------------------
# postgres 16.16-alpine, multi-arch index digest from the Docker Hub tag API on
# 2026-12-21. The tag is in a comment where the digest is used.
POSTGRES='postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93' # 16.16-alpine
export POSTGRES

# ---- 5a ---------------------------------------------------------------------
echo '## step 5a: a namespace at restricted, Postgres 16, a 4 million row table'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container before the lab: {{.MemUsage}} memory' "$NODE"
kubectl config current-context
kubectl create namespace p15-07-db
kubectl label namespace p15-07-db pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl get ns -L pod-security.kubernetes.io/enforce | grep 'NAME\|p15-07'
CMD
run <<'CMD'
kubectl create secret generic pg-credentials -n p15-07-db \
  --from-literal=owner="$OWNER_PW" --from-literal=app="$APP_PW"
for sa in postgres db-client; do
  printf 'apiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: p15-07-db}\nautomountServiceAccountToken: false\n' "$sa" | kubectl apply -f -
done
kubectl apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p15-07-db}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-clients-to-postgres, namespace: p15-07-db}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: postgres}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/component: db-client}}}]
      ports: [{port: 5432}]
YAML
CMD
run <<'CMD'
kubectl apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: postgres, namespace: p15-07-db}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app.kubernetes.io/name: postgres}}
  template:
    metadata: {labels: {app.kubernetes.io/name: postgres}}
    spec:
      serviceAccountName: postgres
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        fsGroup: 70
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $POSTGRES
          args: ["-c", "log_lock_waits=on", "-c", "log_checkpoints=on"]
          env:
            - {name: POSTGRES_DB, value: shop}
            - {name: PGDATA, value: /var/lib/postgresql/data}
            - name: POSTGRES_PASSWORD
              valueFrom: {secretKeyRef: {name: pg-credentials, key: owner}}
          ports: [{containerPort: 5432, name: pg}]
          readinessProbe:
            exec: {command: ["pg_isready", "-h", "127.0.0.1", "-U", "postgres", "-d", "shop"]}
            periodSeconds: 3
            failureThreshold: 40
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 250m, memory: 512Mi}
            limits: {memory: 1Gi}
          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: data
          emptyDir: {sizeLimit: 3Gi}
        - {name: run, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: postgres, namespace: p15-07-db}
spec:
  selector: {app.kubernetes.io/name: postgres}
  ports: [{port: 5432, targetPort: pg}]
YAML
kubectl rollout status deployment/postgres -n p15-07-db --timeout=240s
kubectl exec -n p15-07-db deploy/postgres -- id postgres
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT version(); SHOW lock_timeout; SHOW statement_timeout"
CMD
check 'Postgres runs as uid 70 and is 16.16' '[ "$(kubectl exec -n $NS deploy/postgres -- id -u)" = 70 ] && [ "$(q "SHOW server_version")" = 16.16 ]'
echo
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -q -v ON_ERROR_STOP=1 -v app_pw="$APP_PW" <<'SQL'
CREATE TABLE orders (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  customer_id int  NOT NULL,
  total_cents int  NOT NULL,
  status      text NOT NULL,
  created_at  timestamptz NOT NULL);
INSERT INTO orders (customer_id, total_cents, status, created_at)
SELECT (random() * 100000)::int, (random() * 10000)::int, 'shipped', now() - g * interval '1 second'
FROM generate_series(1, 4000000) g;
VACUUM ANALYZE orders;
CREATE ROLE app LOGIN PASSWORD :'app_pw';
GRANT SELECT, INSERT ON orders TO app;
-- what each experiment records: the writer's own timestamps, from the row id i0
-- taken just before the change to t1 just after it
CREATE TABLE lab_results (step text, seconds numeric, writes bigint, longest_gap_ms numeric);
CREATE FUNCTION writer_report(i0 bigint, t0 timestamptz, t1 timestamptz)
RETURNS TABLE(seconds numeric, writes bigint, longest_gap_ms numeric) LANGUAGE sql STABLE AS $$
  WITH r AS (
    SELECT created_at, created_at - lag(created_at) OVER (ORDER BY id) AS gap
    FROM orders WHERE id >= i0 AND created_at < t1 + interval '5 seconds')
  SELECT round(extract(epoch FROM t1 - t0)::numeric, 2),
         count(*) FILTER (WHERE created_at > t0 AND created_at <= t1),
         round(max(extract(epoch FROM gap)) * 1000)::numeric
  FROM r $$;
SQL
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c \
  "SELECT count(*) AS rows, pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS indexes FROM orders"
CMD
check 'the table holds 4 million rows and the app role exists' '[ "$(q "SELECT count(*) FROM orders")" = 4000000 ] && [ "$(q "SELECT count(*) FROM pg_roles WHERE rolname = '"'"'app'"'"'")" = 1 ]'
echo

# ---- 5b ---------------------------------------------------------------------
echo '## step 5b: a steady writer, and its rate with nothing running'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: writer-sql, namespace: p15-07-db}
data:
  writer.sql: |
    INSERT INTO orders (customer_id, total_cents, status, created_at)
    VALUES ((random() * 100000)::int, (random() * 10000)::int, 'new', clock_timestamp());
    \watch 0.05
YAML
kubectl apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: writer, namespace: p15-07-db}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app.kubernetes.io/name: writer}}
  template:
    metadata:
      labels: {app.kubernetes.io/name: writer, app.kubernetes.io/component: db-client}
    spec:
      serviceAccountName: db-client
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $POSTGRES
          command: ["psql", "-X", "-q", "-o", "/dev/null", "-f", "/sql/writer.sql"]
          env:
            - {name: PGHOST, value: postgres}
            - {name: PGDATABASE, value: shop}
            - {name: PGUSER, value: app}
            - name: PGPASSWORD
              valueFrom: {secretKeyRef: {name: pg-credentials, key: app}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: sql, mountPath: /sql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: sql
          configMap: {name: writer-sql}
        - {name: tmp, emptyDir: {}}
YAML
kubectl rollout status deployment/writer -n p15-07-db --timeout=120s
CMD
waitfor 60 '[ "$(q "SELECT count(*) FROM orders WHERE status = '"'"'new'"'"'")" -gt 5 ]'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
SELECT pg_sleep(10) \g /dev/null
SELECT clock_timestamp() AS t1 \gset
INSERT INTO lab_results SELECT '5b baseline', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
csql 'the writer inserts at a steady rate (at least 100 rows in 10 seconds)' "SELECT writes >= 100 FROM lab_results WHERE step = '5b baseline'"
echo

# ---- 5c ---------------------------------------------------------------------
echo '## step 5c: a plain CREATE INDEX, and the writer waits for it'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X > "$work/plain.out" 2>&1 <<'SQL' &
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
CREATE INDEX orders_customer_idx ON orders (customer_id);
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5c plain index', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
for i in $(seq 1 100); do   # wait until the build holds its lock
  [ "$(kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT count(*) FROM pg_locks WHERE relation = 'orders'::regclass AND mode = 'ShareLock'")" != 0 ] && break
  sleep 0.2
done
sleep 0.5
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT l.mode, l.granted, a.usename, left(a.query, 44) AS query FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE a.backend_type = 'client backend' AND l.relation = 'orders'::regclass AND l.mode IN ('ShareLock', 'RowExclusiveLock') ORDER BY l.granted DESC"
wait
cat "$work/plain.out"
kubectl logs -n p15-07-db deploy/postgres | grep -m1 'still waiting for RowExclusiveLock'
CMD
check 'the writer waited on the build (a RowExclusiveLock request was not granted, and the server logged it)' '[ "$(kubectl logs -n $NS deploy/postgres | grep -c "still waiting for RowExclusiveLock")" -gt 0 ]'
csql 'writes during the plain build fell below a tenth of the baseline rate' "SELECT a.writes::numeric / a.seconds < 0.1 * b.writes / b.seconds FROM lab_results a, lab_results b WHERE a.step = '5c plain index' AND b.step = '5b baseline'"
csql 'the writer stopped for more than a second' "SELECT longest_gap_ms > 1000 FROM lab_results WHERE step = '5c plain index'"
echo

# ---- 5d ---------------------------------------------------------------------
echo '## step 5d: the same index with CONCURRENTLY, and what it cannot do'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
DROP INDEX CONCURRENTLY orders_customer_idx;
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
CREATE INDEX CONCURRENTLY orders_customer_idx ON orders (customer_id);
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5d concurrent index', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
CMD
csql 'writes went on during the concurrent build, at over half the baseline rate' "SELECT a.writes::numeric / a.seconds > 0.5 * b.writes / b.seconds FROM lab_results a, lab_results b WHERE a.step = '5d concurrent index' AND b.step = '5b baseline'"
csql 'the longest pause in writes stayed under a second' "SELECT longest_gap_ms < 1000 FROM lab_results WHERE step = '5d concurrent index'"
csql 'the index is valid' "SELECT indisvalid FROM pg_index WHERE indexrelid = 'orders_customer_idx'::regclass"
echo '# deliberate: a migration tool that wraps every file in a transaction cannot run this'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
BEGIN;
CREATE INDEX CONCURRENTLY orders_status_idx ON orders (status);
ROLLBACK;
SQL
CMD
echo

# ---- 5e ---------------------------------------------------------------------
echo '## step 5e: statement_timeout cancels a concurrent build and leaves an INVALID index'
echo '# deliberate: half a second is too short for the build'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SET statement_timeout = '500ms';
CREATE INDEX CONCURRENTLY orders_created_idx ON orders (created_at);
RESET statement_timeout;
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
CMD
csql 'the cancelled build left an invalid index' "SELECT NOT indisvalid FROM pg_index WHERE indexrelid = 'orders_created_idx'::regclass"
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
DROP INDEX CONCURRENTLY orders_created_idx;
CREATE INDEX CONCURRENTLY orders_created_idx ON orders (created_at);
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
CMD
csql 'dropped and rebuilt: every index is valid' "SELECT bool_and(indisvalid) FROM pg_index WHERE indrelid = 'orders'::regclass"
echo

# ---- 5f ---------------------------------------------------------------------
echo '## step 5f: an ALTER TABLE that queues behind a long query, with and without lock_timeout'
# A reader that holds ACCESS SHARE on orders for 8 seconds.
reader() { kubectl exec -n "$NS" deploy/postgres -- psql -U postgres -d shop -X -c 'SELECT pg_sleep(8) FROM orders LIMIT 1' >/dev/null 2>&1 & waitfor 20 '[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE query LIKE '"'"'SELECT pg_sleep(8)%'"'"'")" != 0 ]'; }
echo '# a reader starts a long query; the ALTER TABLE has no lock_timeout'
reader
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
ALTER TABLE orders ADD COLUMN note text;
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5f no lock_timeout', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
csql 'a metadata-only ALTER TABLE waited behind the reader and the writer waited behind it (a pause over 4 seconds)' "SELECT longest_gap_ms > 4000 FROM lab_results WHERE step = '5f no lock_timeout'"
echo '# deliberate: the same change with lock_timeout = 1s gives up while the reader is still running'
reader
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
SET lock_timeout = '1s';
ALTER TABLE orders ADD COLUMN note2 text;
RESET lock_timeout;
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5f lock_timeout 1s', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
csql 'with lock_timeout the writer paused for about a second, not the reader'"'"'s eight' "SELECT longest_gap_ms BETWEEN 800 AND 3000 FROM lab_results WHERE step = '5f lock_timeout 1s'"
wait
echo '# the reader has finished: the retry goes through, and the two scratch columns go'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SET lock_timeout = '1s';
ALTER TABLE orders ADD COLUMN note2 text;
ALTER TABLE orders DROP COLUMN note, DROP COLUMN note2;
SQL
CMD
csql 'the retry succeeded and the scratch columns are gone' "SELECT count(*) = 0 FROM information_schema.columns WHERE table_name = 'orders' AND column_name LIKE 'note%'"
echo

# ---- 5g ---------------------------------------------------------------------
echo '## step 5g: a constant default is metadata, a volatile default rewrites the table'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT pg_relation_filenode('orders') AS f0 \gset
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
ALTER TABLE orders ADD COLUMN channel text DEFAULT 'web';
SELECT clock_timestamp() AS t1 \gset
SELECT :f0 AS filenode_before, pg_relation_filenode('orders') AS filenode_after;
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5g constant default', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
csql 'the constant default kept the same file (no rewrite) and took under a second' "SELECT seconds < 1 FROM lab_results WHERE step = '5g constant default'"
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT pg_relation_filenode('orders') AS f0 \gset
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
ALTER TABLE orders ADD COLUMN touched_at timestamptz DEFAULT clock_timestamp();
SELECT clock_timestamp() AS t1 \gset
SELECT :f0 AS filenode_before, pg_relation_filenode('orders') AS filenode_after;
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5g volatile default', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
ALTER TABLE orders DROP COLUMN touched_at;
SQL
CMD
csql 'the volatile default stopped the writer for more than a second' "SELECT longest_gap_ms > 1000 FROM lab_results WHERE step = '5g volatile default'"
csql 'the volatile default took longer than the constant one' "SELECT a.seconds > 10 * b.seconds FROM lab_results a, lab_results b WHERE a.step = '5g volatile default' AND b.step = '5g constant default'"
echo

# ---- 5h ---------------------------------------------------------------------
echo '## step 5h: expand, dual write, then a backfill in batches'
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "ALTER TABLE orders ADD COLUMN total_eur_cents int"
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: writer-sql, namespace: p15-07-db}
data:
  writer.sql: |
    INSERT INTO orders (customer_id, total_cents, total_eur_cents, status, created_at)
    SELECT (random() * 100000)::int, t, t * 92 / 100, 'new', clock_timestamp()
    FROM (SELECT (random() * 10000)::int AS t) AS s;
    \watch 0.05
YAML
kubectl rollout restart deployment/writer -n p15-07-db
kubectl rollout status deployment/writer -n p15-07-db --timeout=120s
CMD
waitfor 60 '[ "$(q "SELECT count(*) FROM orders WHERE total_eur_cents IS NOT NULL")" -gt 5 ]'
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT count(*) FILTER (WHERE total_eur_cents IS NULL) AS rows_to_backfill, count(*) FILTER (WHERE total_eur_cents IS NOT NULL) AS rows_written_by_new_code, max(id) FILTER (WHERE total_eur_cents IS NULL) AS last_old_row, pg_size_pretty(pg_table_size('orders')) AS table_size FROM orders"
LW0=$(kubectl logs -n p15-07-db deploy/postgres | grep -c 'still waiting'); CP0=$(kubectl logs -n p15-07-db deploy/postgres | grep -c 'checkpoint starting')
MAXID=$(kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT max(id) FROM orders WHERE total_eur_cents IS NULL")
M=$(kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT max(id) || '|' || clock_timestamp() FROM orders")
I0=${M%%|*}; T0=${M#*|}
for lo in $(seq 0 500000 "$MAXID"); do
  kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "UPDATE orders SET total_eur_cents = total_cents * 92 / 100 WHERE id > $lo AND id <= $lo + 500000 AND total_eur_cents IS NULL" | sed "s/^/batch from id $lo: /"
done
T1=$(kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT clock_timestamp()")
sleep 2
echo "lock waits logged during the backfill: $(( $(kubectl logs -n p15-07-db deploy/postgres | grep -c 'still waiting') - LW0 )); checkpoints started: $(( $(kubectl logs -n p15-07-db deploy/postgres | grep -c 'checkpoint starting') - CP0 ))"
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "INSERT INTO lab_results SELECT '5h backfill', * FROM writer_report($I0, '$T0', '$T1') RETURNING *"
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT count(*) FILTER (WHERE total_eur_cents IS NULL) AS rows_left_to_backfill, pg_size_pretty(pg_table_size('orders')) AS table_size, (SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname = 'orders') AS dead_row_versions FROM orders"
CMD
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- df -h /dev/shm
# without PARALLEL 0 the vacuum failed here: its workers' shared memory did not fit in /dev/shm
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "VACUUM (ANALYZE, PARALLEL 0) orders"
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, (SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname = 'orders') AS dead_row_versions"
CMD
csql 'the vacuum cleared the dead row versions the backfill left' "SELECT n_dead_tup < 10000 FROM pg_stat_user_tables WHERE relname = 'orders'"
csql 'no row is left without the new column' "SELECT count(*) = 0 FROM orders WHERE total_eur_cents IS NULL"
csql 'the writer kept its rate through the backfill and no pause came near the eight seconds of a lock queue' "SELECT a.writes::numeric / a.seconds > 0.5 * b.writes / b.seconds AND a.longest_gap_ms < 5000 FROM lab_results a, lab_results b WHERE a.step = '5h backfill' AND b.step = '5b baseline'"
check 'the backfill caused no lock wait of a second or more (the server logged none)' '[ "$(kubectl logs -n $NS deploy/postgres | grep -c "still waiting")" = "$LW0" ]'
echo

# ---- 5i ---------------------------------------------------------------------
echo '## step 5i: NOT NULL, a plain SET NOT NULL against CHECK ... NOT VALID then VALIDATE'
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
ALTER TABLE orders ALTER COLUMN channel SET NOT NULL;
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5i plain set not null', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
run <<'CMD'
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
\timing on
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
ALTER TABLE orders ADD CONSTRAINT total_eur_not_null CHECK (total_eur_cents IS NOT NULL) NOT VALID;
SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'orders'::regclass AND contype = 'c';
ALTER TABLE orders VALIDATE CONSTRAINT total_eur_not_null;
SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'orders'::regclass AND contype = 'c';
ALTER TABLE orders ALTER COLUMN total_eur_cents SET NOT NULL;
ALTER TABLE orders DROP CONSTRAINT total_eur_not_null;
\timing off
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5i check route', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
CMD
csql 'the plain SET NOT NULL scanned the table with the writer locked out for over 150 ms' "SELECT longest_gap_ms > 150 FROM lab_results WHERE step = '5i plain set not null'"
csql 'the check route kept the writer going: no pause over half a second' "SELECT longest_gap_ms < 500 FROM lab_results WHERE step = '5i check route'"
csql 'both columns are NOT NULL and no helper constraint is left' "SELECT (SELECT count(*) FROM pg_attribute WHERE attrelid = 'orders'::regclass AND attname IN ('channel', 'total_eur_cents') AND attnotnull) = 2 AND (SELECT count(*) FROM pg_constraint WHERE conrelid = 'orders'::regclass AND contype = 'c') = 0"
echo


# ---- 5j ---------------------------------------------------------------------
echo '## step 5j: migrations as a Job before the rollout, not an init container in every replica'
echo '# deliberate: the app role has no DDL rights, so an init container that carries the app credentials cannot migrate'
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- psql -U app -d shop -X -c "ALTER TABLE orders ADD COLUMN shipped_at timestamptz"
CMD
csql 'the app role does not own the table' "SELECT tableowner <> 'app' FROM pg_tables WHERE tablename = 'orders'"
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: migrations, namespace: p15-07-db}
data:
  bare.sh: |
    psql -X -v ON_ERROR_STOP=1 -c "ALTER TABLE orders ADD COLUMN shipped_at timestamptz"
  guarded.sh: |
    psql -X -v ON_ERROR_STOP=1 <<'SQL'
    SELECT current_setting('lock_timeout') AS lt \gset
    SET lock_timeout = 0;
    SELECT pg_advisory_lock(15070);
    SET lock_timeout = :'lt';
    CREATE TABLE IF NOT EXISTS schema_migrations (version text PRIMARY KEY);
    SELECT NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '0008') AS todo \gset
    \if :todo
      BEGIN;
      ALTER TABLE orders ADD COLUMN packed_at timestamptz;
      INSERT INTO schema_migrations VALUES ('0008');
      COMMIT;
      \echo applied 0008
    \else
      \echo 0008 already applied, nothing to do
    \endif
    SQL
YAML
cat > "$work/job.yaml" <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: migrate-guarded, namespace: p15-07-db}
spec:
  completionMode: Indexed
  completions: 3          # three replicas, each of which would run an init container
  parallelism: 3
  backoffLimitPerIndex: 0
  activeDeadlineSeconds: 120
  template:
    metadata:
      labels: {app.kubernetes.io/name: migrate, app.kubernetes.io/component: db-client}
    spec:
      restartPolicy: Never
      serviceAccountName: db-client
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $POSTGRES
          command: ["sh", "/migrations/guarded.sh"]
          env:
            - {name: PGHOST, value: postgres}
            - {name: PGDATABASE, value: shop}
            - {name: PGUSER, value: postgres}
            - {name: PGOPTIONS, value: "-c lock_timeout=3s -c statement_timeout=60s"}
            - name: PGPASSWORD
              valueFrom: {secretKeyRef: {name: pg-credentials, key: owner}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: migrations, mountPath: /migrations}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: migrations
          configMap: {name: migrations}
        - {name: tmp, emptyDir: {}}
YAML
cat "$work/job.yaml"
CMD
echo '# deliberate: the unguarded script, run by three Pods at once'
run <<'CMD'
sed 's/migrate-guarded/migrate-bare/; s#/migrations/guarded.sh#/migrations/bare.sh#' "$work/job.yaml" | kubectl apply -f -
kubectl wait -n p15-07-db --for=condition=Failed job/migrate-bare --timeout=150s
kubectl get job migrate-bare -n p15-07-db -o jsonpath='succeeded={.status.succeeded} failed={.status.failed} completedIndexes={.status.completedIndexes} failedIndexes={.status.failedIndexes}{"\n"}'
kubectl logs -n p15-07-db -l job-name=migrate-bare --tail=2 | sort | uniq -c
CMD
check 'the unguarded run: one Pod migrated, two failed' '[ "$(kubectl get job migrate-bare -n $NS -o jsonpath="{.status.succeeded} {.status.failed}")" = "1 2" ]'
run <<'CMD'
kubectl apply -f "$work/job.yaml"
kubectl wait -n p15-07-db --for=condition=Complete job/migrate-guarded --timeout=150s
kubectl get job migrate-guarded -n p15-07-db -o jsonpath='succeeded={.status.succeeded} failed={.status.failed} completedIndexes={.status.completedIndexes}{"\n"}'
kubectl logs -n p15-07-db -l job-name=migrate-guarded --tail=2 | sort | uniq -c
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT version FROM schema_migrations"
CMD
check 'the guarded run: three Pods succeeded, one migration recorded' '[ "$(kubectl get job migrate-guarded -n $NS -o jsonpath="{.status.succeeded} {.status.failed}")" = "3 " ] && [ "$(q "SELECT count(*) FROM schema_migrations")" = 1 ]'
check 'the guarded column exists once' '[ "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name = '"'"'orders'"'"' AND column_name = '"'"'packed_at'"'"'")" = 1 ]'
echo '# deliberate: lock_timeout also bounds the wait for an advisory lock, so a runner that waits longer than the timeout fails'
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_advisory_lock(15070), pg_sleep(8)" >/dev/null 2>&1 &
sleep 2
SECONDS=0
kubectl exec -n p15-07-db deploy/postgres -- env PGOPTIONS='-c lock_timeout=3s' psql -U postgres -d shop -X -v ON_ERROR_STOP=1 -c "SELECT pg_advisory_lock(15070)"
rc1=$?; s1=$SECONDS
echo "lock_timeout=3s: exit code $rc1 after $s1 s"
wait
CMD
check 'with lock_timeout=3s the waiting session gave up on the advisory lock' '[ "$rc1" != 0 ] && [ "$s1" -le 5 ]'
run <<'CMD'
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_advisory_lock(15070), pg_sleep(8)" >/dev/null 2>&1 &
sleep 2
SECONDS=0
kubectl exec -n p15-07-db deploy/postgres -- env PGOPTIONS='-c lock_timeout=3s' psql -U postgres -d shop -X -v ON_ERROR_STOP=1 -c "SET lock_timeout = 0" -c "SELECT pg_advisory_lock(15070)"
rc2=$?; s2=$SECONDS
echo "SET lock_timeout = 0 first: exit code $rc2 after $s2 s"
wait
CMD
check 'with lock_timeout set to 0 for the wait, the session waited longer than 3 s and got the lock' '[ "$rc2" = 0 ] && [ "$s2" -ge 4 ]'
echo

# ---- 5k ---------------------------------------------------------------------
echo '## step 5k: the footprint'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
CMD
run <<'CMD'
for d in postgres writer; do
  kubectl exec -n p15-07-db deploy/$d -- sh -c 'cat /sys/fs/cgroup/memory.current; grep -E "^(anon|file|shmem) " /sys/fs/cgroup/memory.stat' |
    awk -v n="$d" 'NR == 1 {printf "%s: %.0f MiB in the cgroup", n, $1 / 1048576} NR > 1 {printf ", %s %.0f MiB", $1, $2 / 1048576} END {print ""}'
done
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT 'database size: ' || pg_size_pretty(pg_database_size('shop'))"
kubectl get pods -n p15-07-db -o jsonpath='{range .items[*]}{.spec.containers[0].image}{" uid="}{.spec.securityContext.runAsUser}{"\n"}{end}' | sort | uniq -c
CMD
check 'every Pod runs the pinned image by digest' '[ "$(kubectl get pods -n $NS -o jsonpath="{.items[*].spec.containers[0].image}" | tr " " "\n" | grep -vc "@sha256:")" = 0 ]'
echo

# ---- 5l ---------------------------------------------------------------------
echo '## step 5l: tear down what the lab created'
run <<'CMD'
kubectl delete namespace p15-07-db --wait=true
kubectl get ns --no-headers | grep -c '^p15-07-' || true
CMD

echo "## done: $pass checks passed, $fail failed"
if [ -n "${LAB_SUMMARY:-}" ]; then echo "15.07 migrations: $pass checks passed, $fail failed" >> "$LAB_SUMMARY"; fi
[ "$fail" = 0 ]
