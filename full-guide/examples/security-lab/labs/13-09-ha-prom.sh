#!/usr/bin/env bash
# Lab 13.09, HA step: two plain Prometheus replicas (a StatefulSet of 2, no
# operator) that both remote_write to one VictoriaMetrics single-node
# instance started with -dedup.minScrapeInterval. It shows the trap (replicas
# with different external labels are not deduplicated), the fix (drop the
# replica label on remote write), a Prometheus Pod deleted with no gap in the
# receiver, the queue_config settings and the remote write metrics, and a
# receiver outage that the WAL covers. A Pod that no allow rule names is
# shown failing to reach the receiver.
#
# Run this ONLY against a kind cluster you own, from the repository root or
# from full-guide/. It needs only kubectl, jq and network access to quay.io;
# promtool and the VictoriaMetrics binary come from the pinned images, so
# nothing is downloaded to the client. It creates one namespace, p13-09-ha,
# labelled restricted, with a default-deny NetworkPolicy and explicit allows.
# Every workload carries the section 1 baseline and both images are pinned by
# digest. The namespace is deleted at the end (and on exit).
#
# The lab queries the receiver from inside the cluster, by exec into a
# Prometheus Pod (its image carries a busybox wget), so no port is opened.
set +e

NS=p13-09-ha
K=kubectl

ctx=$("$K" config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
work=$(mktemp -d)
cleanup() { "$K" delete ns "$NS" --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
cd "$work" || exit 2

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

echo '## step 8a: a clean start, and a namespace labelled restricted'
run <<'CMD'
kubectl get ns p13-09-ha 2>&1 | tail -1
CMD
cat > namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p13-09-ha
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
CMD

echo '## step 8b: default-deny, the explicit allows, and the receiver'
cat > netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p13-09-ha
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: p13-09-ha
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: prometheus
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 9090}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 9090}
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: victoriametrics
      ports:
        - {protocol: TCP, port: 8428}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: victoriametrics
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 8428}
YAML
cat > victoriametrics.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: victoriametrics
  namespace: p13-09-ha
automountServiceAccountToken: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: victoriametrics-data
  namespace: p13-09-ha
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: victoriametrics
  template:
    metadata:
      labels:
        app.kubernetes.io/name: victoriametrics
    spec:
      serviceAccountName: victoriametrics
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: victoriametrics
          # v1.158.0
          image: quay.io/victoriametrics/victoria-metrics@sha256:ba4d76cc1259e3cd11333778b303a9ba3e0929c7d6331888596abb056b31e4af
          args:
            - -storageDataPath=/data
            - -retentionPeriod=1d
            - -dedup.minScrapeInterval=15s
            - -httpListenAddr=:8428
          ports:
            - name: http
              containerPort: 8428
          readinessProbe:
            httpGet: {path: /health, port: http}
          livenessProbe:
            httpGet: {path: /health, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 384Mi}
          volumeMounts:
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: victoriametrics-data
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  selector:
    app.kubernetes.io/name: victoriametrics
  ports:
    - {name: http, port: 8428, targetPort: http}
YAML
run <<'CMD'
kubectl apply -f netpol.yaml -f victoriametrics.yaml
CMD
run <<'CMD'
kubectl rollout status deploy/victoriametrics -n p13-09-ha --timeout=180s
CMD
run <<'CMD'
kubectl exec -n p13-09-ha deploy/victoriametrics -- /victoria-metrics-prod -version
CMD
run <<'CMD'
kubectl get deploy victoriametrics -n p13-09-ha -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'
CMD
# A denied request: a Pod that no allow rule names tries the receiver. It
# uses the Prometheus image for its busybox wget and carries the baseline.
cat > intruder.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: intruder
  namespace: p13-09-ha
  labels:
    app.kubernetes.io/name: intruder
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: intruder
      image: quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
      command: ["/bin/wget", "-T", "5", "-qO-", "http://victoriametrics:8428/health"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
YAML
run <<'CMD'
kubectl apply -f intruder.yaml
kubectl wait pod/intruder -n p13-09-ha --for=jsonpath='{.status.phase}'=Failed --timeout=90s
kubectl logs intruder -n p13-09-ha
kubectl delete pod intruder -n p13-09-ha --wait=true
CMD

echo '## step 8c: two plain Prometheus replicas, no operator'
cat > prometheus.yml <<'YAML'
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  external_labels:
    cluster: bookstore-lab
    replica: ${REPLICA}
rule_files:
  - /etc/prometheus-rules/remote-write.yml
scrape_configs:
  - job_name: victoriametrics
    static_configs:
      - targets: ["victoriametrics:8428"]
  - job_name: prometheus
    static_configs:
      - targets: ["prometheus-0.prometheus:9090", "prometheus-1.prometheus:9090"]
remote_write:
  - url: http://victoriametrics:8428/api/v1/write
    name: victoriametrics
    queue_config:
      capacity: 2500
      max_samples_per_send: 500
      max_shards: 4
      min_shards: 1
      batch_send_deadline: 5s
      min_backoff: 30ms
      max_backoff: 5s
YAML
cat > remote-write.yml <<'YAML'
groups:
  - name: prometheus-remote-write
    rules:
      - alert: PrometheusRemoteStorageFailures
        expr: |
          (
            rate(prometheus_remote_storage_samples_failed_total[5m])
          /
            (
              rate(prometheus_remote_storage_samples_failed_total[5m])
            +
              rate(prometheus_remote_storage_samples_total[5m])
            )
          )
          * 100
          > 1
        for: 15m
        labels:
          severity: critical
        annotations:
          summary: Prometheus fails to send samples to remote storage.
      - alert: PrometheusRemoteWriteBehind
        expr: |
          (
            max_over_time(prometheus_remote_storage_highest_timestamp_in_seconds[5m])
          - ignoring(remote_name, url) group_right
            max_over_time(prometheus_remote_storage_queue_highest_sent_timestamp_seconds[5m])
          )
          > 120
        for: 15m
        labels:
          severity: critical
        annotations:
          summary: Prometheus remote write is behind.
      - alert: PrometheusRemoteWriteDesiredShards
        expr: |
          (
            max_over_time(prometheus_remote_storage_shards_desired[5m])
          >
            max_over_time(prometheus_remote_storage_shards_max[5m])
          )
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: Remote write wants more shards than max_shards allows.
YAML
cat > prometheus.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: prometheus
  namespace: p13-09-ha
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  clusterIP: None
  selector:
    app.kubernetes.io/name: prometheus
  ports:
    - {name: http, port: 9090, targetPort: http}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  serviceName: prometheus
  replicas: 2
  podManagementPolicy: Parallel
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
  template:
    metadata:
      labels:
        app.kubernetes.io/name: prometheus
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      containers:
        - name: prometheus
          # v2.54.1
          image: quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
          args:
            - --config.file=/etc/prometheus/prometheus.yml
            - --storage.tsdb.path=/prometheus
            - --storage.tsdb.retention.time=2h
            - --enable-feature=expand-external-labels
          env:
            - name: REPLICA
              valueFrom:
                fieldRef:
                  fieldPath: metadata.labels['apps.kubernetes.io/pod-index']
          ports:
            - name: http
              containerPort: 9090
          readinessProbe:
            httpGet: {path: /-/ready, port: http}
          livenessProbe:
            httpGet: {path: /-/healthy, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: rules, mountPath: /etc/prometheus-rules, readOnly: true}
            - {name: data, mountPath: /prometheus}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap: {name: prometheus-config}
        - name: rules
          configMap: {name: prometheus-rules}
        - name: data
          emptyDir: {sizeLimit: 512Mi}
        - name: tmp
          emptyDir: {}
YAML
run <<'CMD'
kubectl create configmap prometheus-config -n p13-09-ha --from-file=prometheus.yml
kubectl create configmap prometheus-rules -n p13-09-ha --from-file=remote-write.yml
CMD
run <<'CMD'
kubectl apply -f prometheus.yaml
CMD
run <<'CMD'
kubectl rollout status statefulset/prometheus -n p13-09-ha --timeout=240s
CMD
run <<'CMD'
kubectl get pods -n p13-09-ha --no-headers | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
kubectl get statefulset prometheus -n p13-09-ha -o json | jq -c '.spec.template.spec | {automountServiceAccountToken, pod: .securityContext, container: .containers[0].securityContext, resources: .containers[0].resources}'
CMD
run <<'CMD'
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- /bin/prometheus --version 2>&1 | head -1
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- id
CMD
run <<'CMD'
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- /bin/promtool check config /etc/prometheus/prometheus.yml
CMD
# Two shell functions the next steps use, defined through run so they are shown.
run <<'CMD'
vm() { kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- "http://victoriametrics:8428$1"; }
pq() { kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- "http://localhost:9090$1"; }
CMD
# Both replicas need a few scrapes, and a remote write, before the receiver has data.
sleep 120

echo '## step 8d: the trap, two replicas with different external labels give two series'
run <<'CMD'
vm '/api/v1/series?match[]=up{job="victoriametrics"}' | jq -c '.data[]'
CMD
run <<'CMD'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
CMD
run <<'CMD'
vm '/api/v1/query?query=count_over_time(up{job="victoriametrics"}[1m])' | jq -c '.data.result[] | {replica: .metric.replica, samples_in_1m: .value[1]}'
CMD

echo '## step 8e: drop the replica label on remote write, and the pair counts once'
cp prometheus.yml prometheus-a.yml
cat > prometheus.yml <<'YAML'
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  external_labels:
    cluster: bookstore-lab
    replica: ${REPLICA}
rule_files:
  - /etc/prometheus-rules/remote-write.yml
scrape_configs:
  - job_name: victoriametrics
    static_configs:
      - targets: ["victoriametrics:8428"]
  - job_name: prometheus
    static_configs:
      - targets: ["prometheus-0.prometheus:9090", "prometheus-1.prometheus:9090"]
remote_write:
  - url: http://victoriametrics:8428/api/v1/write
    name: victoriametrics
    write_relabel_configs:
      - action: labeldrop
        regex: replica
    queue_config:
      capacity: 2500
      max_samples_per_send: 500
      max_shards: 4
      min_shards: 1
      batch_send_deadline: 5s
      min_backoff: 30ms
      max_backoff: 5s
YAML
run <<'CMD'
diff prometheus-a.yml prometheus.yml
CMD
run <<'CMD'
kubectl create configmap prometheus-config -n p13-09-ha --from-file=prometheus.yml --dry-run=client -o yaml | kubectl replace -f -
kubectl rollout restart statefulset/prometheus -n p13-09-ha
CMD
run <<'CMD'
kubectl rollout status statefulset/prometheus -n p13-09-ha --timeout=240s
CMD
# Series written with the replica label stay in the receiver until deleted.
run <<'CMD'
kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- --post-data='' 'http://victoriametrics:8428/api/v1/admin/tsdb/delete_series?match[]={replica!=""}'; echo "exit: $?"
CMD
sleep 120
run <<'CMD'
vm '/api/v1/series?match[]=up{job="victoriametrics"}' | jq -c '.data[]'
CMD
run <<'CMD'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
CMD
run <<'CMD'
vm '/api/v1/query?query=count_over_time(up{job="victoriametrics"}[1m])' | jq -c '.data.result[] | {samples_in_1m: .value[1]}'
CMD

echo '## step 8f: delete one Prometheus Pod, and the receiver keeps answering'
run <<'CMD'
kubectl delete pod prometheus-0 -n p13-09-ha --wait=false
CMD
sleep 2
run <<'CMD'
kubectl get pods -n p13-09-ha -l app.kubernetes.io/name=prometheus --no-headers | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
CMD
kubectl wait --for=condition=Ready pod/prometheus-0 -n "$NS" --timeout=180s >/dev/null 2>&1
sleep 60
run <<'CMD'
kubectl get pods -n p13-09-ha -l app.kubernetes.io/name=prometheus --no-headers | awk '{print $1, $2, $3}'
CMD
# The restarted Pod keeps its data in an emptyDir, so it holds only the samples since its restart.
run <<'CMD'
for p in prometheus-0 prometheus-1; do
  echo "$p holds $(kubectl exec -n p13-09-ha $p -c prometheus -- wget -qO- 'http://localhost:9090/api/v1/query?query=count_over_time(up{job="victoriametrics"}[2m])' | jq -r '.data.result[0].value[1]') samples of its own in the last 2 minutes"
done
CMD
run <<'CMD'
vm '/api/v1/query?query=up{job="victoriametrics"}[2m]' | jq -c '.data.result as $r | ($r[0].values | map(.[0] / 15 | floor) | unique) as $b | {series: ($r | length), samples: ($r[0].values | length), missing_15s_intervals: (($b[-1] - $b[0] + 1) - ($b | length))}'
CMD

echo '## step 8g: the queue settings in force, the metrics to alert on, the rules'
run <<'CMD'
pq /api/v1/status/config | jq -r .data.yaml | sed -n '/^remote_write:/,/^  metadata_config:/p'
CMD
run <<'CMD'
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_total|samples_failed_total|samples_retried_total|samples_dropped_total|enqueue_retries_total|shards|shards_min|shards_max|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
CMD
run <<'CMD'
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
CMD
run <<'CMD'
kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- /bin/promtool check rules /etc/prometheus-rules/remote-write.yml
CMD
run <<'CMD'
pq /api/v1/rules | jq -r '.data.groups[].rules[] | "\(.name) \(.state) \(.health)"'
CMD

echo '## step 8h: the receiver goes away for about 90 seconds, and the WAL covers it'
run <<'CMD'
kubectl scale deployment/victoriametrics -n p13-09-ha --replicas=0
CMD
sleep 90
run <<'CMD'
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_failed_total|samples_retried_total|enqueue_retries_total|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
CMD
run <<'CMD'
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
CMD
run <<'CMD'
kubectl scale deployment/victoriametrics -n p13-09-ha --replicas=1
CMD
kubectl rollout status deploy/victoriametrics -n "$NS" --timeout=180s >/dev/null 2>&1
sleep 90
run <<'CMD'
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_failed_total|samples_retried_total|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
CMD
run <<'CMD'
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
CMD
run <<'CMD'
vm '/api/v1/query?query=up{job="prometheus",instance="prometheus-1.prometheus:9090"}[4m]' | jq -c '.data.result as $r | ($r[0].values | map(.[0] / 15 | floor) | unique) as $b | {series: ($r | length), samples: ($r[0].values | length), missing_15s_intervals: (($b[-1] - $b[0] + 1) - ($b | length))}'
CMD
run <<'CMD'
vm '/api/v1/query?query=min_over_time(up{job="victoriametrics"}[4m])' | jq -c '.data.result[] | {lowest_up_in_4m: .value[1]}'
CMD
run <<'CMD'
vm /metrics | grep -E '^(vm_deduplicated_samples_total\{type="merge"\}|vm_rows_inserted_total\{type="promremotewrite"\})'
CMD

echo '## step 8i: tear down what the lab created'
run <<'CMD'
kubectl delete ns p13-09-ha --wait=true
CMD
run <<'CMD'
kubectl get ns p13-09-ha 2>&1 | tail -1
CMD
echo '## done'
