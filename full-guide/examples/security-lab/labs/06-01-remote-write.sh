#!/usr/bin/env bash
# Lab 06.01, remote write step: a plain Prometheus sends its samples to a
# stand-in for a managed metric backend, and the lab measures what that costs.
# Tier A (kind). Its output is appended to the chapter's transcript as steps
# 17a to 17j.
#
# What it shows. VictoriaMetrics single-node stands in for the backend: it
# serves HTTPS with a self-signed certificate and demands HTTP Basic auth, as
# a managed endpoint does. Prometheus remote_write reaches it with a password
# read from a file and a pinned CA. The lab measures active series, samples
# per second, bytes sent and the WAL size, then adds a user_id label to one
# counter ("a release") and measures again. The same numbers go through the
# billing units of Amazon Managed Service for Prometheus, Google Cloud Managed
# Service for Prometheus, Grafana Cloud and Datadog, from list prices read on
# 2026-12-21 (the prices are in the script's price() function and in the
# chapter's source list; they change, and this is not a quote). A
# write_relabel_configs rule then stops sending the new series while the
# local copy keeps them. The deliberate step rotates the receiver's password
# and leaves Prometheus holding the old one: every send fails with 401, is not
# retried, and the receiver ends with a gap that the WAL does not fill.
#
# What it creates. Nothing outside the cluster you give it. It runs only
# against a kind cluster (the kubectl context must start with kind-), from the
# repository root or from full-guide/, and needs kubectl, jq, openssl, awk and
# docker (docker only for the footprint step, on the local engine). One
# namespace, p06-01-rw, labelled restricted, with a default-deny
# NetworkPolicy and explicit allows. Four workloads (a stand-in catalog that
# exposes metrics, Prometheus, VictoriaMetrics, a curl client), each with the
# section 1 baseline and its own ServiceAccount; images pinned by digest. The
# certificate and the passwords are made at run time and live only in Secrets
# of that namespace. The namespace is deleted at the end and on exit. Nothing
# reaches a cloud account, and no vendor endpoint is called.
#
# Basic auth over HTTPS is the shape of a managed endpoint, but this is a
# stand-in: it is one VictoriaMetrics process, not a managed service, so its
# limits, retention and error codes are its own.
#
# Deliberate steps are labelled "deliberate".
set +e

NS=p06-01-rw
K=kubectl
# Pins. Tags in comments, digests from the registries' manifest APIs on
# 2026-12-21.
# quay.io/prometheus/prometheus:v3.16.0
PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
# quay.io/victoriametrics/victoria-metrics:v1.158.0
VM_IMAGE=quay.io/victoriametrics/victoria-metrics@sha256:ba4d76cc1259e3cd11333778b303a9ba3e0929c7d6331888596abb056b31e4af
# python:3.14-alpine, as pinned by 06-08; the tag has moved since
PY_IMAGE=python@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86
# curlimages/curl:8.10.1
CURL_IMAGE=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b

ctx=$("$K" config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
# Pin the checked context: every kubectl below, and the EXIT trap, goes to this
# cluster even if the kubeconfig's current context changes during the run.
kubectl() { command kubectl --context "$ctx" "$@"; }
for t in jq openssl awk; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
work=$(mktemp -d)
cleanup() { "$K" delete ns "$NS" --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
cd "$work" || exit 2

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# wait_for SECONDS 'COMMAND': poll every 3 seconds until COMMAND succeeds.
wait_for() { local limit=$1 t0=$SECONDS; until eval "$2" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 3; done; }
# Fail closed: a lab step that cannot build what the next step needs stops here.
need() { eval "$1" >/dev/null 2>&1 || { echo "stopping: $1 failed" >&2; exit 3; }; }

echo '## step 17a: a clean start; a namespace labelled restricted, default deny, and the credentials'
run <<'CMD'
kubectl get ns p06-01-rw 2>&1 | tail -1
CMD
cat > namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p06-01-rw
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
YAML
cat > netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p06-01-rw}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p06-01-rw}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: prometheus, namespace: p06-01-rw}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: catalog}}}]
      ports: [{protocol: TCP, port: 8080}]
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: victoriametrics}}}]
      ports: [{protocol: TCP, port: 8428}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: catalog, namespace: p06-01-rw}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: catalog}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: victoriametrics, namespace: p06-01-rw}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: victoriametrics}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
        - podSelector: {matchLabels: {app.kubernetes.io/name: client}}
      ports: [{protocol: TCP, port: 8428}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: client, namespace: p06-01-rw}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app.kubernetes.io/name: victoriametrics}}}]
      ports: [{protocol: TCP, port: 8428}]
YAML
run <<'CMD'
kubectl apply -f namespace.yaml -f netpol.yaml
kubectl get ns p06-01-rw --show-labels | awk 'NR>1 {print $1, $3}'
CMD
need 'kubectl get ns p06-01-rw'
# The receiver's certificate: self-signed, valid one day, with the Service name
# as its subject alternative name. The CA file Prometheus trusts is the
# certificate itself. The password is random and never printed.
run <<'CMD'
openssl version | awk '{print $1, $2}'
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj "/CN=victoriametrics" -addext "subjectAltName=DNS:victoriametrics,DNS:victoriametrics.p06-01-rw.svc" \
  -keyout tls.key -out tls.crt 2>/dev/null
openssl x509 -in tls.crt -noout -subject -ext subjectAltName | sed 's/^ *//'
PW=$(openssl rand -hex 16)
echo "password length: ${#PW} characters, generated at run time, not printed"
CMD
need '[ -s tls.crt ] && [ -s tls.key ] && [ -n "$PW" ]'
run <<'CMD'
kubectl -n p06-01-rw create secret tls receiver-tls --cert=tls.crt --key=tls.key
kubectl -n p06-01-rw create secret generic receiver-credentials --from-literal=password="$PW"
kubectl -n p06-01-rw create secret generic rw-credentials --from-literal=password="$PW" --from-file=ca.crt=tls.crt
kubectl -n p06-01-rw get secrets --no-headers | awk '{print $1, $2, $3}'
CMD

echo '## step 17b: the receiver: HTTPS and Basic auth, then what each kind of request gets'
cat > receiver.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: victoriametrics, namespace: p06-01-rw}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: victoriametrics, namespace: p06-01-rw}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app.kubernetes.io/name: victoriametrics}
  template:
    metadata:
      labels: {app.kubernetes.io/name: victoriametrics}
    spec:
      serviceAccountName: victoriametrics
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: victoriametrics
          # v1.158.0
          image: $VM_IMAGE
          args:
            - -storageDataPath=/data
            - -retentionPeriod=1d
            - -httpListenAddr=:8428
            - -tls
            - -tlsCertFile=/tls/tls.crt
            - -tlsKeyFile=/tls/tls.key
            - -httpAuth.username=lab
            - -httpAuth.password=file:///auth/password
          ports:
            - {name: https, containerPort: 8428}
          readinessProbe:
            httpGet: {path: /health, port: https, scheme: HTTPS}
          livenessProbe:
            httpGet: {path: /health, port: https, scheme: HTTPS}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 512Mi}
          volumeMounts:
            - {name: data, mountPath: /data}
            - {name: tls, mountPath: /tls, readOnly: true}
            - {name: auth, mountPath: /auth, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: data
          emptyDir: {sizeLimit: 1Gi}
        - name: tls
          secret: {secretName: receiver-tls, defaultMode: 0440}
        - name: auth
          secret: {secretName: receiver-credentials, defaultMode: 0440}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: victoriametrics, namespace: p06-01-rw}
spec:
  selector: {app.kubernetes.io/name: victoriametrics}
  ports:
    - {name: https, port: 8428, targetPort: https}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: client, namespace: p06-01-rw}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p06-01-rw
  labels: {app.kubernetes.io/name: client}
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    fsGroup: 101
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: client
      # curlimages/curl 8.10.1
      image: $CURL_IMAGE
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: creds, mountPath: /creds, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: creds
      secret: {secretName: rw-credentials, defaultMode: 0440}
    - name: tmp
      emptyDir: {}
YAML
run <<'CMD'
kubectl apply -f receiver.yaml
kubectl rollout status deploy/victoriametrics -n p06-01-rw --timeout=180s
kubectl wait pod/client -n p06-01-rw --for=condition=Ready --timeout=120s
CMD
need 'kubectl rollout status deploy/victoriametrics -n p06-01-rw --timeout=60s'
run <<'CMD'
kubectl exec -n p06-01-rw deploy/victoriametrics -- /victoria-metrics-prod -version
kubectl get deploy victoriametrics -n p06-01-rw -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}'
kubectl exec -n p06-01-rw deploy/victoriametrics -- /victoria-metrics-prod -help 2>&1 | grep -A2 -- '-httpAuth.password '
CMD
# vq PATH [QUERY]: call the receiver over HTTPS from the client Pod, with the
# password read from the mounted Secret (it is never in a command line here).
run <<'CMD'
vq() { kubectl exec -n p06-01-rw client -- sh -c 'curl -sSG --cacert /creds/ca.crt -u "lab:$(cat /creds/password)" "https://victoriametrics:8428$0" --data-urlencode "query=$1" ${2:+--data-urlencode "time=$2"}' "$1" "$2" "$3"; }
for t in "no credentials:" "wrong password:-u lab:wrong" "right password:-u lab:\$(cat /creds/password)"; do
  label=${t%%:*}; opt=${t#*:}
  code=$(kubectl exec -n p06-01-rw client -- sh -c "curl -s -o /dev/null -w '%{http_code}' --cacert /creds/ca.crt $opt https://victoriametrics:8428/api/v1/query?query=1")
  echo "/api/v1/query, $label HTTP $code"
done
kubectl exec -n p06-01-rw client -- curl -s -o /dev/null -w '/health, no credentials: HTTP %{http_code}\n' --cacert /creds/ca.crt https://victoriametrics:8428/health
kubectl exec -n p06-01-rw client -- curl -s -o /dev/null -w '/api/v1/write, no credentials: HTTP %{http_code}\n' --cacert /creds/ca.crt -X POST https://victoriametrics:8428/api/v1/write
CMD
# The same function is needed by every later step, and eval in run() ran in this
# shell, so it is still defined.
need 'declare -F vq'

echo '## step 17c: Prometheus with remote_write over HTTPS and Basic auth, and a stand-in catalog'
cat > catalog.py <<'PY'
import os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
# USERS=0 is the old release; USERS=100 is a release that adds a user_id label
# to the request counter. 20 routes, 3 status codes, a 10-bucket histogram.
USERS = int(os.environ.get("USERS", "0")); ROUTES = 20; T0 = time.time()
CODES = ("200", "404", "500")
LES = ("0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "+Inf")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path != "/metrics":
            self.send_response(200); self.end_headers(); self.wfile.write(b"ok\n"); return
        n = int(time.time() - T0)
        rows = ["# TYPE stand_in_requests_total counter", "# TYPE stand_in_request_seconds histogram"]
        for r in range(ROUTES):
            for c in CODES:
                if USERS:
                    rows += [f'stand_in_requests_total{{route="/r{r}",code="{c}",user_id="u{u}"}} {n+u}' for u in range(USERS)]
                else:
                    rows.append(f'stand_in_requests_total{{route="/r{r}",code="{c}"}} {n}')
            for i, le in enumerate(LES):
                rows.append(f'stand_in_request_seconds_bucket{{route="/r{r}",le="{le}"}} {n*(i+1)}')
            rows.append(f'stand_in_request_seconds_sum{{route="/r{r}"}} {n/4}')
            rows.append(f'stand_in_request_seconds_count{{route="/r{r}"}} {n*10}')
        body = ("\n".join(rows) + "\n").encode()
        self.send_response(200); self.send_header("Content-Type", "text/plain; version=0.0.4"); self.end_headers(); self.wfile.write(body)
ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
cat > prometheus.yml <<'YAML'
global:
  scrape_interval: 15s
  external_labels:
    cluster: p06-01-lab
scrape_configs:
  - job_name: catalog
    static_configs:
      - targets: ["catalog:8080"]
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]
remote_write:
  - url: https://victoriametrics:8428/api/v1/write
    name: standin
    basic_auth:
      username: lab
      password_file: /creds/password
    tls_config:
      ca_file: /creds/ca.crt
    queue_config:
      capacity: 5000
      max_samples_per_send: 1000
      max_shards: 10
      min_shards: 1
      batch_send_deadline: 5s
YAML
cat > workloads.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: catalog, namespace: p06-01-rw}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog, namespace: p06-01-rw}
spec:
  replicas: 1
  selector:
    matchLabels: {app.kubernetes.io/name: catalog}
  template:
    metadata:
      labels: {app.kubernetes.io/name: catalog}
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: catalog
          # python:3.14-alpine, as pinned by 06-08; the tag has moved since
          image: $PY_IMAGE
          args: ["python", "-u", "-B", "/app/catalog.py"]
          ports:
            - {name: http, containerPort: 8080}
          readinessProbe:
            httpGet: {path: /ready, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: app, mountPath: /app, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: app
          configMap: {name: catalog-script}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: p06-01-rw}
spec:
  selector: {app.kubernetes.io/name: catalog}
  ports:
    - {name: http, port: 8080, targetPort: http}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus, namespace: p06-01-rw}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus, namespace: p06-01-rw}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app.kubernetes.io/name: prometheus}
  template:
    metadata:
      labels: {app.kubernetes.io/name: prometheus}
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: prometheus
          # v3.16.0
          image: $PROM_IMAGE
          args:
            - --config.file=/etc/prometheus/prometheus.yml
            - --storage.tsdb.path=/prometheus
            - --storage.tsdb.retention.time=2h
          ports:
            - {name: http, containerPort: 9090}
          readinessProbe:
            httpGet: {path: /-/ready, port: http}
          livenessProbe:
            httpGet: {path: /-/healthy, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 100m, memory: 192Mi}
            limits: {memory: 768Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: creds, mountPath: /creds, readOnly: true}
            - {name: data, mountPath: /prometheus}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap: {name: prometheus-config}
        - name: creds
          secret: {secretName: rw-credentials, defaultMode: 0440}
        - name: data
          emptyDir: {sizeLimit: 1Gi}
        - name: tmp
          emptyDir: {}
YAML
run <<'CMD'
kubectl -n p06-01-rw create configmap catalog-script --from-file=catalog.py
kubectl -n p06-01-rw create configmap prometheus-config --from-file=prometheus.yml
kubectl apply -f workloads.yaml
kubectl rollout status deploy/catalog -n p06-01-rw --timeout=180s
kubectl rollout status deploy/prometheus -n p06-01-rw --timeout=180s
CMD
need 'kubectl rollout status deploy/prometheus -n p06-01-rw --timeout=60s'
run <<'CMD'
kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- /bin/prometheus --version 2>&1 | head -1
kubectl get deploy -n p06-01-rw -o json | jq -c '.items[] | .spec.template.spec | {sa: .serviceAccountName, automount: .automountServiceAccountToken, user: .securityContext.runAsUser, ro: .containers[0].securityContext.readOnlyRootFilesystem, image: (.containers[0].image | split("@")[1][:19])}'
CMD
# pq EXPR: one value from Prometheus, queried from inside its own Pod (no port
# is opened). pqn rounds it; the second argument is a printf format.
run <<'CMD'
pq() { kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- wget -qO- "http://localhost:9090/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')${2:+&time=$2}" | jq -r '.data.result[0].value[1] // "0"'; }
pqn() { pq "$1" | awk -v f="${2:-%.1f}" '{printf f, $1}'; }
wait_for 180 'vq /api/v1/query "up{job=\"catalog\"}" | jq -e ".data.result | length > 0"' && echo "the receiver answers an authenticated query for up{job=\"catalog\"}"
vq /api/v1/query 'up{job="catalog"}' | jq -c '.data.result[] | {job: .metric.job, cluster: .metric.cluster, up: .value[1]}'
CMD
need 'declare -F pq'

# snap prints the numbers the chapter reads: what Prometheus holds, what it
# sends, what it costs on disk, and what the receiver holds.
echo '## step 17d: the baseline: active series, samples per second, bytes sent and the WAL'
run <<'CMD'
snap() {
  printf 'series in the Prometheus head          %s\n' "$(pqn prometheus_tsdb_head_series '%.0f')"
  printf 'series of the catalog job              %s\n' "$(pqn 'count({job="catalog"})' '%.0f')"
  printf 'samples appended per second            %s\n' "$(pqn 'rate(prometheus_tsdb_head_samples_appended_total[1m])')"
  printf 'samples sent per second (attempts)     %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))')"
  printf 'samples failed per second              %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))')"
  printf 'bytes sent per second (compressed)     %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_bytes_total[1m]))' '%.0f')"
  printf 'bytes per sample sent                  %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_bytes_total[1m]))/sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.2f')"
  printf 'requests per second                    %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_count[1m]))' '%.2f')"
  printf 'average request duration, ms           %s\n' "$(pqn '1000*sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_sum[1m]))/sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_count[1m]))')"
  printf 'shards in use (max 10)                 %s\n' "$(pqn 'sum(prometheus_remote_storage_shards)' '%.0f')"
  printf 'seconds behind the WAL                 %s\n' "$(pqn 'max(prometheus_remote_storage_highest_timestamp_in_seconds)-max(prometheus_remote_storage_queue_highest_sent_timestamp_seconds)' '%.0f')"
  printf 'WAL size on disk, bytes                %s\n' "$(pqn prometheus_tsdb_wal_storage_size_bytes '%.0f')"
  printf 'WAL growth, bytes per second           %s\n' "$(pqn 'deriv(prometheus_tsdb_wal_storage_size_bytes[1m])' '%.0f')"
  printf 'series in the receiver                 %s\n' "$(vq /api/v1/series/count | jq -r '.data[0]')"
}
sleep 100
snap
kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- du -sk /prometheus/wal
CMD
# Keep the numbers the arithmetic uses.
PER1=$(pq 'count({job="catalog"})' | awk '{printf "%.0f", $1}')
SENT1=$(pq 'sum(rate(prometheus_remote_storage_samples_total[1m]))' | awk '{printf "%.1f", $1}')
APP1=$(pq 'rate(prometheus_tsdb_head_samples_appended_total[1m])' | awk '{printf "%.1f", $1}')
HEAD1=$(pq prometheus_tsdb_head_series | awk '{printf "%.0f", $1}')
WAL1=$(pq 'deriv(prometheus_tsdb_wal_storage_size_bytes[1m])' | awk '{printf "%.0f", $1}')
BPS1=$(pq 'sum(rate(prometheus_remote_storage_bytes_total[1m]))' | awk '{printf "%.0f", $1}')
BPS1_PER=$(pq 'sum(rate(prometheus_remote_storage_bytes_total[1m]))/sum(rate(prometheus_remote_storage_samples_total[1m]))' | awk '{printf "%.2f", $1}')
need '[ "${PER1:-0}" -gt 100 ]'
run <<'CMD'
awk -v s="$HEAD1" -v a="$APP1" -v sent="$SENT1" 'BEGIN {printf "%d series / 15 s scrape interval = %.1f samples per second expected; appended %.1f, sent %.1f\n", s, s/15, a, sent}'
CMD

echo '## step 17e: a release adds a user_id label (100 users) to the request counter'
run <<'CMD'
kubectl set env deploy/catalog -n p06-01-rw USERS=100
kubectl rollout status deploy/catalog -n p06-01-rw --timeout=180s
sleep 100
snap
CMD
PER2=$(pq 'count({job="catalog"})' | awk '{printf "%.0f", $1}')
SENT2=$(pq 'sum(rate(prometheus_remote_storage_samples_total[1m]))' | awk '{printf "%.1f", $1}')
APP2=$(pq 'rate(prometheus_tsdb_head_samples_appended_total[1m])' | awk '{printf "%.1f", $1}')
HEAD2=$(pq prometheus_tsdb_head_series | awk '{printf "%.0f", $1}')
WAL2=$(pq 'deriv(prometheus_tsdb_wal_storage_size_bytes[1m])' | awk '{printf "%.0f", $1}')
BPS2=$(pq 'sum(rate(prometheus_remote_storage_bytes_total[1m]))' | awk '{printf "%.0f", $1}')
BPS2_PER=$(pq 'sum(rate(prometheus_remote_storage_bytes_total[1m]))/sum(rate(prometheus_remote_storage_samples_total[1m]))' | awk '{printf "%.2f", $1}')
need '[ "${PER2:-0}" -gt "${PER1:-0}" ]'
run <<'CMD'
awk -v a="$HEAD1" -v b="$HEAD2" -v c="$APP1" -v d="$APP2" -v e="$WAL1" -v f="$WAL2" -v g="$BPS1" -v h="$BPS2" 'BEGIN {
  printf "series in the head           %6d -> %6d  x%.1f\n", a, b, b/a
  printf "samples appended per second  %6.1f -> %6.1f  x%.1f\n", c, d, d/c
  printf "bytes sent per second        %6d -> %6d  x%.1f\n", g, h, h/g
  printf "WAL growth, bytes per second  %6d -> %6d  x%.1f\n", e, f, f/e }'
CMD

echo '## step 17f: the same numbers in four billing units (list prices read 2026-12-21; not a quote)'
# price SERIES_PER_REPLICA REPLICAS SCRAPE_SECONDS. The unit differs by vendor:
#   AMP and GCP bill samples ingested; Grafana Cloud bills active series (and
#   data points per minute above its included 1 DPM); Datadog bills custom
#   metrics, one per name and tag-value combination, averaged by hour.
# AMP, US East (N. Virginia), AWS price list published 2026-10-14: first 40M
#   samples $0, to 2B $0.90 per 10M, next 250B $0.35 per 10M, above $0.16.
# GCP Managed Service for Prometheus, cloud.google.com/stackdriver/pricing:
#   $0.06 per million samples to 50B, $0.048 to 250B, $0.036 to 500B, $0.024.
# Grafana Cloud Pro, grafana.com/pricing and the metrics invoice docs: from
#   $6.50 per 1k series, 1 DPM included, billable = max(series, DPM / 1).
#   The $19 platform fee and the 10k series it includes are left out. The
#   pricing page also lists automatic volume discounts at higher usage, which
#   the flat $6.50 does not model, so the Grafana figures are upper bounds.
# Datadog list price, datadoghq.com/pricing/list: $5 per 100 custom metrics a
#   month. One Prometheus series is counted as one custom metric here, which is
#   an assumption: how the Agent maps series to custom metrics is not read.
#   The separate list price of $0.10 per 100 ingested custom metrics is not
#   added either.
# Storage, queries, collectors and data transfer are not included anywhere.
run <<'CMD'
price() {
  awk -v s="$1" -v n="$2" -v i="$3" -v label="$4" -v bps="$5" 'function tier(x, lo, hi, p) { return (x > lo ? ((x > hi ? hi : x) - lo) * p : 0) }
  BEGIN {
    series = s * n; sps = series / i; m = sps * 2592000
    amp = tier(m, 40e6, 2e9, 0.90/1e7) + tier(m, 2e9, 252e9, 0.35/1e7) + tier(m, 252e9, 1e15, 0.16/1e7)
    gcp = tier(m, 0, 50e9, 0.06/1e6) + tier(m, 50e9, 250e9, 0.048/1e6) + tier(m, 250e9, 500e9, 0.036/1e6) + tier(m, 500e9, 1e15, 0.024/1e6)
    dpm = series * (60 / i); bill = (dpm > series ? dpm : series)
    graf = bill / 1000 * 6.50
    dd = series / 100 * 5
    printf "%s: %d series, %.0f samples/s, %.2f billion samples per 30 days\n", label, series, sps, m/1e9
    printf "  %-40s $%9.0f\n", "Amazon Managed Prometheus, ingestion", amp
    printf "  %-40s $%9.0f\n", "Google Cloud Managed Prometheus", gcp
    printf "  %-40s $%9.0f\n", "Grafana Cloud Pro (" bill " billable series)", graf
    printf "  %-40s $%9.0f\n", "Datadog custom metrics", dd
    printf "  %-40s %10.0f GB\n", "sent over the network, compressed", m * bps / 1e9
  }'
}
price "$PER1" 100 15 "before the release, 100 replicas, 15 s scrape" "$BPS1_PER"
price "$PER2" 100 15 "after the release, 100 replicas, 15 s scrape" "$BPS2_PER"
price "$PER1" 100 60 "before the release, 100 replicas, 60 s scrape" "$BPS1_PER"
CMD

echo '## step 17g: stop sending the user_id series with write_relabel_configs; the local copy keeps them'
cat > prometheus.yml <<'YAML'
global:
  scrape_interval: 15s
  external_labels:
    cluster: p06-01-lab
scrape_configs:
  - job_name: catalog
    static_configs:
      - targets: ["catalog:8080"]
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]
remote_write:
  - url: https://victoriametrics:8428/api/v1/write
    name: standin
    basic_auth:
      username: lab
      password_file: /creds/password
    tls_config:
      ca_file: /creds/ca.crt
    queue_config:
      capacity: 5000
      max_samples_per_send: 1000
      max_shards: 10
      min_shards: 1
      batch_send_deadline: 5s
    write_relabel_configs:
      - source_labels: [user_id]
        regex: .+
        action: drop
YAML
run <<'CMD'
kubectl -n p06-01-rw create configmap prometheus-config --from-file=prometheus.yml --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 'kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- grep -q user_id /etc/prometheus/prometheus.yml' && echo "the new file reached the Pod"
kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- kill -HUP 1
sleep 5
echo "config reload succeeded: $(pqn prometheus_config_last_reload_successful '%.0f')"
sleep 100
snap
CMD
SENT3=$(pq 'sum(rate(prometheus_remote_storage_samples_total[1m]))' | awk '{printf "%.1f", $1}')
APP3=$(pq 'rate(prometheus_tsdb_head_samples_appended_total[1m])' | awk '{printf "%.1f", $1}')
run <<'CMD'
awk -v app="$APP3" -v sent="$SENT3" 'BEGIN {printf "appended %.1f samples/s locally, sent %.1f samples/s to the receiver\n", app, sent}'
CMD

echo '## step 17h: deliberate: the receiver rotates its password and Prometheus still holds the old one'
NEW=$(openssl rand -hex 16)
need '[ -n "$NEW" ]'
BREAK_START=$(date +%s)
run <<'CMD'
T0=$SECONDS
echo "samples failed so far: $(pqn 'sum(prometheus_remote_storage_samples_failed_total)' '%.0f'), retried: $(pqn 'sum(prometheus_remote_storage_samples_retried_total)' '%.0f')"
kubectl -n p06-01-rw create secret generic receiver-credentials --from-literal=password="$NEW" --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 '[ "$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f")" -gt 0 ]' && echo "sends started failing after $((SECONDS-T0)) s"
sleep 60
echo "samples failed: $(pqn 'sum(prometheus_remote_storage_samples_failed_total)' '%.0f'), retried: $(pqn 'sum(prometheus_remote_storage_samples_retried_total)' '%.0f')"
echo "samples sent per second: $(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.1f'), of which failed: $(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))' '%.1f')"
echo "samples appended locally in the last minute: $(pqn 'rate(prometheus_tsdb_head_samples_appended_total[1m])' '%.1f') per second"
kubectl logs -n p06-01-rw deploy/prometheus -c prometheus | grep 'non-recoverable error' | tail -1 | sed -E 's/^time=[^ ]+ //; s/url=[^ ]+ //'
CMD
run <<'CMD'
kubectl -n p06-01-rw create secret generic rw-credentials --from-literal=password="$NEW" --from-file=ca.crt=tls.crt --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 'a=$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f"); sleep 20; b=$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f"); [ "$a" = "$b" ]' && echo "the failed counter stopped rising, after the Secret reached the Pod"
sleep 45
echo "samples sent per second: $(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.1f'), of which failed: $(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))' '%.1f')"
CMD
# The receiver's copy against Prometheus's copy of the same series over the same
# window, which starts a minute before the rotation and ends 30 s before now so
# that nothing is still in the queue.
END=$(( $(date +%s) - 30 ))
WIN=$(( END - BREAK_START + 60 ))
export END WIN
run <<'CMD'
Q="count_over_time(up{job=\"catalog\"}[${WIN}s])"
P=$(pq "$Q" "$END" | awk '{printf "%.0f", $1}')
V=$(vq /api/v1/query "$Q" "$END" | jq -r '.data.result[0].value[1]')
echo "up{job=\"catalog\"} samples over the last $WIN s: Prometheus holds $P, the receiver holds $V"
echo "missing from the receiver: $((P - V)) samples, about $(( (P - V) * 15 )) s of data at a 15 s scrape interval"
CMD

echo '## step 17i: what the whole thing weighs'
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$(kubectl get nodes -o name | head -1 | cut -d/ -f2)/proxy/stats/summary" | jq -r '.pods[] | select(.podRef.namespace=="p06-01-rw") | "\(.podRef.name | split("-")[0]) \((.memory.workingSetBytes / 1048576) | floor) MiB"' | sort
kubectl get --raw "/api/v1/nodes/$(kubectl get nodes -o name | head -1 | cut -d/ -f2)/proxy/stats/summary" | jq -r '[.pods[] | select(.podRef.namespace=="p06-01-rw") | .memory.workingSetBytes] | add / 1048576 | floor | "the four Pods together: \(.) MiB"'
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' $(kubectl get nodes -o name | head -1 | cut -d/ -f2)
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure/memory on this host"
CMD

echo '## step 17j: tear down what the lab created'
run <<'CMD'
kubectl delete ns p06-01-rw --wait=true --timeout=180s
kubectl get ns p06-01-rw 2>&1 | tail -1
CMD
echo '## done'
