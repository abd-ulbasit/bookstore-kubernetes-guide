# Appendix G gauntlet, recording pack training-a: the training pack. Sourced
# by g-gauntlet.sh; it defines functions and registrations only and runs
# nothing at source time. Both scenarios are CPU stand-ins and say so: two or
# three ranks train a small model over gloo, with no GPU, no NCCL and no real
# storage, so the NCCL watchdog and real step times are not shown here (12.21
# and 12.24 say the same of their own labs).
#
#   39  hung-rank-gloo-standin  25 min  A training job stops advancing
#   40  straggler-gloo-standin  20 min  A training job gets slower
#
# Chapters they rest on: 12.21 (a hung rank, the process-group timeout, the
# JobSet restart budget and the child Job's activeDeadlineSeconds in drill 5;
# the image recipe and the JobSet pin) and 12.24 (the trainer that exports
# per-rank metrics, the alert rules TrainNoProgress, TrainRankScrapeFailing
# and TrainStraggler, the one Prometheus without the operator, the in-place
# CPU resize of step 10). Both scenarios use the trainer and the rules of
# 12.24 unchanged (examples/bookstore/ml/observed-train/); 39 runs them under
# a JobSet, as 12.21's group shape does. That trainer writes a checkpoint but
# does not load one, so after a group restart it starts again at step 0.
# 12.21's resume belongs to its own trainer (examples/bookstore/ml/dcp-train/)
# and is not shown here.
#
# What this file creates. The pack is chosen once per cluster by setup and
# each pack installs its own add-ons in prep, so this pack never shares a
# cluster with the gpu pack. The parts both scenarios use (the image,
# Prometheus) carry the number 39 even when only 40 is set up.
#   Namespaces: g-s39 (restricted: the JobSet's ranks), g-s40 (restricted: the
#   three ranks), g-s39-obs (restricted: Prometheus, under a default-deny
#   policy with one egress allow to the ranks' metrics port) and g-s39-jobset
#   (restricted, NO NetworkPolicy: the controller answers the API server's
#   webhook calls, and 12.21 runs it with none). No namespace is privileged.
#   Each rank namespace has the harness's default-deny and two allows, plus
#   one ingress allow for the metrics port from Prometheus alone.
#   Helm release: JobSet 0.13.1 in g-s39-jobset (12.21's chart and image
#   pins). The chart is checked against a pinned SHA-256 before Helm sees it.
#   Deployment: Prometheus v3.16.0 (12.24's image, by digest) with 12.24's
#   training-alerts.rules.yml and no operator. The harness reads it with
#   kubectl exec and the wget of its image; nothing is port-forwarded.
#   Cluster-scoped: the chart's CRDs, webhooks and cluster roles.
#   Outside the cluster: a Docker image, g-gauntlet/train:lab, built from
#   12.21's recipe (python:3.12-slim by digest, torch 2.15.0+cpu and numpy
#   from hash-pinned wheels, 12.24's train.py) and loaded into the worker;
#   teardown removes it. Host-side files under $G_HOME/work/39 (the JobSet's
#   manifest, kept so the reader can edit it and apply it again) and
#   $G_HOME/work/training-img.
# Every Pod carries the section 1 baseline of docs/security-first-authoring.md:
# non-root, read-only root filesystem, no capabilities, RuntimeDefault
# seccomp, no service account token. No Pod sets a setting that is a
# scenario's fault: 39's fault is a process stopped inside a container and a
# job with no bound on a stalled collective; 40's is a CPU limit cut in place.
#
# Naming: helpers start with the scenario's prefix (s39_) or with training_a_;
# variables start with TRAINING_A_.

readonly TRAINING_A_EX="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly TRAINING_A_LABS="$TRAINING_A_EX/security-lab/labs"
readonly TRAINING_A_TRAIN_PY="$TRAINING_A_EX/bookstore/ml/observed-train/train.py"
readonly TRAINING_A_RULES="$TRAINING_A_EX/bookstore/ml/observed-train/training-alerts.rules.yml"
readonly TRAINING_A_IMAGE=g-gauntlet/train:lab
readonly TRAINING_A_PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim (12.21, 12.24)
readonly TRAINING_A_PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd # v3.16.0 (12.24)
readonly TRAINING_A_JOBSET_V=0.13.1
readonly TRAINING_A_JOBSET_URL="https://github.com/kubernetes-sigs/jobset/releases/download/v$TRAINING_A_JOBSET_V/jobset-$TRAINING_A_JOBSET_V.tgz"
readonly TRAINING_A_JOBSET_SHA=976eeb2963e32f99597078cb5ff3385cbc9aea8650a0f6e8044924460de8c207 # 12.21's pin of the release asset
readonly TRAINING_A_JOBSET_TAG='v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa' # index digest (12.21)
readonly TRAINING_A_OBS=g-s39-obs
readonly TRAINING_A_RANK_LIMIT_MILLI=1000 # the CPU limit a rank starts with

g_register 39 training hung-rank-gloo-standin 25 "A training job stops advancing (CPU stand-in)"
g_register 40 training straggler-gloo-standin 20 "A training job gets slower (CPU stand-in)"

# --- shared: the image, Prometheus ------------------------------------------

# training_a_pq QUERY: one instant query, as JSON on stdout. The query goes in
# a POST body, so it must not contain + % or &.
training_a_pq() {
  kubectl -n "$TRAINING_A_OBS" exec deploy/prometheus-server -- wget -qO- -T 10 --post-data "query=$1" http://127.0.0.1:9090/api/v1/query
}
# training_a_iwait LIMIT CMD...: g_wait, but never past 300 seconds after
# TRAINING_A_T0, the start of the inject (the harness's limit for one inject).
training_a_iwait() {
  local l=$1 left=$((300 - (SECONDS - ${TRAINING_A_T0:-$SECONDS})))
  shift
  [ "$left" -lt "$l" ] && l=$left
  [ "$l" -gt 0 ] || return 1
  g_wait "$l" "$@"
}
# training_a_val QUERY: the first sample's value, or nothing.
training_a_val() { training_a_pq "$1" | jq -r '.data.result[0].value[1] // empty'; }
training_a_prom_up() { [ "$(training_a_pq up | jq -r .status)" = success ]; }
# training_a_alert NAME: the alert is firing.
training_a_alert() {
  local q n  # the query is built first: bash 3.2 mis-parses an escaped quote inside $( ) inside quotes
  q="ALERTS{alertname=\"$1\",alertstate=\"firing\"}"
  n=$(training_a_pq "$q" | jq '.data.result | length')
  [ "${n:-0}" -gt 0 ] 2>/dev/null
}
training_a_alert_clear() { training_a_prom_up && ! training_a_alert "$1"; }
# training_a_prom_restart: a fresh Prometheus, so that the series and the
# alerts of the last scenario (TrainJobGone stays up for ten minutes after a
# job is deleted) do not carry over.
training_a_prom_restart() {
  kubectl -n "$TRAINING_A_OBS" rollout restart deployment/prometheus-server >/dev/null || return 1
  kubectl -n "$TRAINING_A_OBS" rollout status deployment/prometheus-server --timeout=180s >/dev/null || return 1
  g_wait 60 training_a_prom_up
}

# training_a_image: build the training image from 12.21's recipe and load it
# into the worker. It prints the time of each stage (the transcript's
# measurements).
training_a_image() {
  local d="$G_HOME/work/training-img" t0
  mkdir -p "$d" || return 1
  cat "$TRAINING_A_LABS/12-12-requirements.txt" "$TRAINING_A_LABS/12-21-requirements.txt" > "$d/requirements.txt" || return 1
  cp "$TRAINING_A_TRAIN_PY" "$d/train.py" || return 1
  cat > "$d/Dockerfile" <<DOCKER
FROM $TRAINING_A_PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, numpy, torch.distributed as d; print('torch', torch.__version__, 'numpy', numpy.__version__, 'gloo', d.is_gloo_available())"
COPY train.py /app/train.py
USER 65532:65532
DOCKER
  t0=$SECONDS
  docker pull -q "$TRAINING_A_PYBASE" >/dev/null || return 1
  echo "training image: the Python base image was pulled in $((SECONDS-t0)) s"
  t0=$SECONDS
  docker build --progress=plain -t "$TRAINING_A_IMAGE" "$d" > "$d/build.log" 2>&1 || { tail -n 15 "$d/build.log"; return 1; }
  grep -E 'torch 2\.' "$d/build.log" | sed 's/^#[0-9]* [0-9.]* //'
  echo "training image: built in $((SECONDS-t0)) s (the wheels are downloaded and checked against their hashes inside the build)"
  echo "training image: $(docker image inspect "$TRAINING_A_IMAGE" --format '{{.Size}}') bytes"
  t0=$SECONDS
  kind load docker-image "$TRAINING_A_IMAGE" --name "$G_CLUSTER" --nodes "$G_NODE_WK" >/dev/null 2>&1 || return 1
  echo "training image: loaded into the worker in $((SECONDS-t0)) s"
}

training_a_prom_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus-server, namespace: $TRAINING_A_OBS}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  template:
    metadata:
      labels: {app.kubernetes.io/name: prometheus}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: prometheus
          image: $TRAINING_A_PROM_IMAGE
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=2h", "--web.listen-address=:9090"]
          ports: [{name: web, containerPort: 9090}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 384Mi}}
          volumeMounts: [{name: config, mountPath: /etc/prometheus}, {name: rules, mountPath: /etc/prometheus/rules}, {name: data, mountPath: /prometheus}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: config, configMap: {name: prometheus-config}}, {name: rules, configMap: {name: prometheus-rules}}, {name: data, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-scrape, namespace: $TRAINING_A_OBS}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchExpressions: [{key: kubernetes.io/metadata.name, operator: In, values: [g-s39, g-s40]}]}
          podSelector: {matchLabels: {app: train}}
      ports: [{protocol: TCP, port: 9100}]
YAML
}

# training_a_common: what both scenarios need, once: the image, Prometheus and
# its rules. A flag file makes a second call (the prep of the other scenario)
# a no-op.
training_a_common() {
  [ -f "$G_HOME/work/training-a-common" ] && return 0
  local d="$G_HOME/work/training-prom"
  mkdir -p "$d" || return 1
  training_a_image || return 1
  g_ns 39 obs >/dev/null || return 1
  # The scrape names are the DNS names of the ranks: the JobSet's Pods of
  # scenario 39 and the Pods of scenario 40. The first label of the name
  # becomes the pod label, so up says which rank. A name that does not resolve
  # (the scenario is not injected) makes no target.
  cat > "$d/prometheus.yml" <<YAML
global: {scrape_interval: 5s, evaluation_interval: 5s}
rule_files: [/etc/prometheus/rules/*.yml]
scrape_configs:
  - job_name: train
    dns_sd_configs:
      - names: ['train-rank-0-0.train.g-s39.svc.cluster.local', 'train-rank-1-0.train.g-s39.svc.cluster.local', 'rank-0.train.g-s40.svc.cluster.local', 'rank-1.train.g-s40.svc.cluster.local', 'rank-2.train.g-s40.svc.cluster.local']
        type: A
        port: 9100
        refresh_interval: 5s
    relabel_configs:
      - {source_labels: [__meta_dns_name], regex: '([^.]+)\..*', target_label: pod}
YAML
  kubectl -n "$TRAINING_A_OBS" create configmap prometheus-config --from-file="$d/prometheus.yml" --dry-run=client -o yaml | g_apply 39 -n "$TRAINING_A_OBS" || return 1
  kubectl -n "$TRAINING_A_OBS" create configmap prometheus-rules --from-file="$TRAINING_A_RULES" --dry-run=client -o yaml | g_apply 39 -n "$TRAINING_A_OBS" || return 1
  training_a_prom_yaml | g_apply 39 || return 1
  kubectl -n "$TRAINING_A_OBS" rollout status deployment/prometheus-server --timeout=300s || return 1
  g_wait 90 training_a_prom_up || return 1
  : > "$G_HOME/work/training-a-common"
}

# training_a_rank_netpol NS: Prometheus may open each rank's metrics port, and
# nothing else may.
training_a_rank_netpol() {
  g_apply 39 <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-metrics-from-prometheus, namespace: $1}
spec:
  podSelector: {matchLabels: {app: train}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $TRAINING_A_OBS}}
          podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
      ports: [{protocol: TCP, port: 9100}]
YAML
}

# training_a_step NS POD: the training step the rank reports on its own
# metrics port (fails if it does not answer in 5 s).
training_a_step() {
  kubectl -n "$1" exec "$2" -c trainer -- python -B -c 'import re, urllib.request as u; t = u.urlopen("http://127.0.0.1:9100/metrics", timeout=5).read().decode(); print(re.search(r"^train_step\{[^}]*\} (\d+)", t, re.M).group(1))'
}

# The container each rank runs: the section 1 baseline. $1 is the rank's
# environment (YAML flow items), at 18 spaces.
training_a_container() {
  cat <<YAML
                - name: trainer
                  image: $TRAINING_A_IMAGE
                  imagePullPolicy: Never
                  command: ["sh", "-c", "$1"]
                  env:
$2
                  ports: [{name: metrics, containerPort: 9100}]
                  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
                  resources: {requests: {cpu: 500m, memory: 512Mi}, limits: {cpu: "1", memory: 768Mi}}
                  volumeMounts: [{name: tmp, mountPath: /tmp}, {name: ckpt, mountPath: /ckpt}]
YAML
}

# --- scenario 39: a hung rank under a JobSet --------------------------------

# The rank's environment, at 20 spaces. RANK comes from the child Job's index,
# as 12.21's ranks do.
s39_env() {
  cat <<'ENV'
                    - {name: HOME, value: /tmp}
                    - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
                    - {name: OMP_NUM_THREADS, value: "1"}
                    - {name: RANK, valueFrom: {fieldRef: {fieldPath: "metadata.annotations['jobset.sigs.k8s.io/job-index']"}}}
                    - {name: WORLD_SIZE, value: "2"}
                    - {name: MASTER_ADDR, value: train-rank-0-0.train}
                    - {name: MASTER_PORT, value: "29500"}
ENV
}

# s39_yaml: the JobSet as 12.21's group shape builds it: one child Job of one
# Pod per rank, backoffLimit 0, one headless Service from the JobSet's name. A
# shell stays PID 1 and python is its child, as in 12.24. The process-group
# timeout is gloo's own default of 30 minutes (12.21), the restart budget is 0
# and the child Jobs have no deadline.
s39_yaml() {
  cat <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: train
  namespace: g-s39
  labels: {gauntlet.example/scenario: "39"}
spec:
  failurePolicy:
    maxRestarts: 0
  replicatedJobs:
    - name: rank
      replicas: 2
      template:
        spec:
          parallelism: 1
          completions: 1
          backoffLimit: 0
          template:
            metadata:
              labels: {app: train, gauntlet.example/scenario: "39"}
            spec:
              restartPolicy: Never
              serviceAccountName: app
              automountServiceAccountToken: false
              terminationGracePeriodSeconds: 5
              securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
              containers:
$(training_a_container 'python /app/train.py --pg-timeout 1800' "$(s39_env)")
              volumes:
                - {name: tmp, emptyDir: {}}
                - {name: ckpt, emptyDir: {sizeLimit: 256Mi}}
YAML
}

s39_manifest() { echo "$G_HOME/work/39/jobset.yaml"; }
# s39_pod INDEX: the live Pod of the rank, newest first.
s39_pod() {
  kubectl -n g-s39 get pods -l "jobset.sigs.k8s.io/jobset-name=train,jobset.sigs.k8s.io/job-index=$1" -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'
}
s39_two_scraped() { local q='count(up{job="train"} == 1)'; [ "$(training_a_val "$q")" = 2 ]; }
s39_dryrun_ok() { s39_yaml | kubectl apply --dry-run=server -f -; }
# s39_steps_over N: both ranks report a step of at least N.
s39_steps_over() {
  local i s
  for i in 0 1; do
    s=$(training_a_step g-s39 "$(s39_pod "$i")") || return 1
    [ "$s" -ge "$1" ] 2>/dev/null || return 1
  done
}
# s39_progressing: both ranks answer, and their step counters move in 3 seconds.
s39_progressing() {
  local i p a b
  for i in 0 1; do
    p=$(s39_pod "$i"); [ -n "$p" ] || return 1
    a=$(training_a_step g-s39 "$p") || return 1
    sleep 3
    b=$(training_a_step g-s39 "$p") || return 1
    [ "$b" -gt "$a" ] 2>/dev/null || return 1
  done
}
# The live JobSet's settings.
s39_timeout() { kubectl -n g-s39 get jobset train -o jsonpath='{.spec.replicatedJobs[0].template.spec.template.spec.containers[0].command[2]}' 2>/dev/null | sed -n 's/.*--pg-timeout \([0-9][0-9]*\).*/\1/p'; }
s39_timeout_short() { local t; t=$(s39_timeout); [ -n "$t" ] && [ "$t" -le 120 ]; }
s39_restarts_allowed() { local n; n=$(kubectl -n g-s39 get jobset train -o jsonpath='{.spec.failurePolicy.maxRestarts}' 2>/dev/null); [ -n "$n" ] && [ "$n" -ge 1 ]; }
s39_deadline_set() { local n; n=$(kubectl -n g-s39 get jobset train -o jsonpath='{.spec.replicatedJobs[0].template.spec.activeDeadlineSeconds}' 2>/dev/null); [ -n "$n" ] && [ "$n" -ge 1 ]; }
s39_running() { g_wait 60 s39_progressing; }
s39_noprogress_clear() { s39_progressing && g_wait 150 training_a_alert_clear TrainNoProgress; }

s39_prep() {
  g_ns 39 >/dev/null || return 1
  g_ns_open 39 jobset "the JobSet controller answers the API server's webhook calls; lab 12.21 runs it with no policy" >/dev/null || return 1
  training_a_common || return 1
  training_a_rank_netpol g-s39 || return 1
  local f="$G_HOME/work/jobset-$TRAINING_A_JOBSET_V.tgz" got
  curl -fsSL --retry 3 -o "$f.part" "$TRAINING_A_JOBSET_URL" || { rm -f "$f.part"; echo "JobSet chart: download failed"; return 1; }
  got=$(g_sha256 "$f.part")
  [ "$got" = "$TRAINING_A_JOBSET_SHA" ] || { rm -f "$f.part"; echo "JobSet chart: CHECKSUM MISMATCH"; return 1; }
  mv "$f.part" "$f" && echo "JobSet chart $TRAINING_A_JOBSET_V: sha256 ${got:0:16}... matches the pin"
  g_helm upgrade --install jobset "$f" -n g-s39-jobset --set image.tag="$TRAINING_A_JOBSET_TAG" --wait --timeout 5m || return 1
  # The chart is Ready before its webhook server listens on a slow runner:
  # retry a dry run for four minutes.
  g_wait 240 s39_dryrun_ok || return 1
}

s39_inject() {
  TRAINING_A_T0=$SECONDS
  mkdir -p "$G_HOME/work/39" || return 1
  s39_yaml > "$(s39_manifest)" || return 1
  kubectl apply -f "$(s39_manifest)" || return 1
  training_a_iwait 240 s39_steps_over 100 || return 1
  training_a_iwait 90 s39_two_scraped || return 1
  kubectl -n g-s39 exec "$(s39_pod 1)" -c trainer -- sh -c 'kill -STOP $(cat /tmp/worker.pid)' || return 1
  training_a_iwait 240 training_a_alert TrainNoProgress
}

s39_symptom() {
  g_say "A training job in g-s39 has stopped learning. Its Pods are Running."
  g_each <<'CMD'
kubectl get jobset,pods -n g-s39
kubectl logs -n g-s39 -l jobset.sigs.k8s.io/jobset-name=train --tail=1 --prefix
date +%s
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- http://127.0.0.1:9090/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | .labels.alertname + " " + (.labels.pod // "")'
CMD
}

s39_check() {
  g_check 'the process-group timeout is 120 seconds or less' s39_timeout_short
  g_check 'the JobSet may restart the group after a failure' s39_restarts_allowed
  g_check 'the child Jobs have a deadline' s39_deadline_set
  g_check 'both ranks answer and their step counters move' s39_running
  g_check 'no alert says the job has stopped advancing' s39_noprogress_clear
  g_check_result
}

s39_reset() {
  kubectl -n g-s39 delete jobset --all --ignore-not-found --wait=true --timeout=120s
  kubectl -n g-s39 delete jobs,pods --all --ignore-not-found --now --timeout=90s
  rm -f "$(s39_manifest)" "$(s39_manifest).bak" "$(s39_manifest).orig"
  g_wait 90 eval '[ -z "$(kubectl -n g-s39 get pods -o name)" ]'
  training_a_prom_restart
}

# --- scenario 40: a slow rank -----------------------------------------------

s40_env() {  # RANK
  cat <<ENV
                    - {name: HOME, value: /tmp}
                    - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
                    - {name: OMP_NUM_THREADS, value: "1"}
                    - {name: RANK, value: "$1"}
                    - {name: WORLD_SIZE, value: "3"}
                    - {name: MASTER_ADDR, value: rank-0.train}
                    - {name: MASTER_PORT, value: "29500"}
ENV
}

# s40_pod_yaml N: the Pod of rank N of three, as 12.24's lab builds it (three,
# so that there is a median).
s40_pod_yaml() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: rank-$1
  namespace: g-s40
  labels: {app: train, gauntlet.example/scenario: "40"}
spec:
  hostname: rank-$1
  subdomain: train
  restartPolicy: Never
  serviceAccountName: app
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 5
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
$(training_a_container 'python /app/train.py --pg-timeout 150' "$(s40_env "$1")" | sed 's/^            //')
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: ckpt, emptyDir: {sizeLimit: 256Mi}}
YAML
}

s40_service_yaml() {
  cat <<'YAML'
apiVersion: v1
kind: Service
metadata: {name: train, namespace: g-s40}
spec: {clusterIP: None, selector: {app: train}, ports: [{name: metrics, port: 9100}]}
YAML
}

# s40_ranks_yaml: the three Pods and nothing else.
s40_ranks_yaml() { local r; for r in 0 1 2; do s40_pod_yaml "$r"; echo '---'; done; }
s40_ready_count() { kubectl -n g-s40 get pods -l app=train -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c '^True$'; }
s40_all_ready() { [ "$(s40_ready_count)" = 3 ]; }
# The compute seconds per step of each rank have a value for all three ranks.
s40_ranks_measured() { [ "$(training_a_pq 'job_rank:train_compute_seconds_per_step:ratio' | jq '.data.result | length')" = 3 ]; }
# max over median of the ranks' compute time per step. The straggler rule
# fires above 1.5; the check asks for 1.3, so that a ratio that has just
# dropped under the rule's line does not pass and then flap back over it.
s40_skew() { training_a_val 'max(job_rank:train_compute_seconds_per_step:ratio) / quantile(0.5, job_rank:train_compute_seconds_per_step:ratio)'; }
# The value must be a plain number: jq prints a 0/0 ratio as NaN, and some awks
# (macOS) compare NaN as less than 1.3.
s40_skew_ok() {
  local v; v=$(s40_skew)
  case $v in ''|*[!0-9.]*) return 1 ;; esac
  awk -v v="$v" 'BEGIN{exit !(v+0 <= 1.3)}'
}
# s40_progressing: all three ranks are Ready, all three have a compute time per
# step, and every rank's step counter moves in 3 seconds. A rank that was
# deleted, or ranks stalled waiting for one, do not pass.
s40_progressing() {
  local a0 a1 a2 b0 b1 b2
  s40_all_ready && s40_ranks_measured || return 1
  a0=$(training_a_step g-s40 rank-0) || return 1
  a1=$(training_a_step g-s40 rank-1) || return 1
  a2=$(training_a_step g-s40 rank-2) || return 1
  sleep 3
  b0=$(training_a_step g-s40 rank-0) || return 1
  b1=$(training_a_step g-s40 rank-1) || return 1
  b2=$(training_a_step g-s40 rank-2) || return 1
  [ "$b0" -gt "$a0" ] 2>/dev/null && [ "$b1" -gt "$a1" ] 2>/dev/null && [ "$b2" -gt "$a2" ] 2>/dev/null
}
s40_running() { g_wait 60 s40_progressing; }
# The lowest CPU limit among the ranks, in millicores; a rank with no limit
# counts as unlimited.
s40_min_limit() {
  kubectl -n g-s40 get pods -l app=train -o json 2>/dev/null | jq -r '[.items[] | .spec.containers[0].resources.limits.cpu // "1000"] | map(if endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end) | min // empty'
}
s40_limits_restored() { local m; m=$(s40_min_limit); [ -n "$m" ] && [ "$m" -ge "$TRAINING_A_RANK_LIMIT_MILLI" ]; }
s40_balanced() { s40_limits_restored && s40_all_ready && g_wait 180 s40_skew_ok; }
s40_straggler_clear() { s40_limits_restored && g_wait 150 training_a_alert_clear TrainStraggler; }

s40_prep() {
  g_ns 40 >/dev/null || return 1
  training_a_common || return 1
  training_a_rank_netpol g-s40 || return 1
  s40_service_yaml | g_apply 40 || return 1
}

s40_inject() {
  TRAINING_A_T0=$SECONDS
  s40_ranks_yaml | g_apply 40 || return 1
  training_a_iwait 240 s40_all_ready || return 1
  training_a_iwait 150 s40_ranks_measured || return 1
  sleep 30
  kubectl -n g-s40 patch pod rank-1 --subresource resize --patch '{"spec":{"containers":[{"name":"trainer","resources":{"requests":{"cpu":"125m"},"limits":{"cpu":"250m"}}}]}}' || return 1
  training_a_iwait 240 training_a_alert TrainStraggler
}

s40_symptom() {
  g_say "A training job in g-s40 is slower than when it started. Its three Pods are Running and none restarted."
  g_each <<'CMD'
kubectl get pods -n g-s40
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- 'http://127.0.0.1:9090/api/v1/alerts' | jq -r '.data.alerts[] | select(.state == "firing") | .labels.alertname'
kubectl -n g-s39-obs exec deploy/prometheus-server -- wget -qO- --post-data 'query=sum by (rank) (rate(train_steps_total[30s]))' http://127.0.0.1:9090/api/v1/query | jq -r '.data.result | sort_by(.metric.rank)[] | "rank " + .metric.rank + ": " + (.value[1] | tonumber * 100 | round / 100 | tostring) + " steps per second"'
CMD
}

s40_check() {
  g_check 'no rank has a CPU limit below its starting value' s40_limits_restored
  g_check 'all three ranks are Ready and report a step that moves' s40_running
  g_check 'the slowest rank computes within 1.3 times the median rank per step' s40_balanced
  g_check 'no alert says one rank is slower than the rest' s40_straggler_clear
  g_check_result
}

s40_reset() {
  kubectl -n g-s40 delete pods --all --ignore-not-found --now --timeout=90s
  g_wait 90 eval '[ -z "$(kubectl -n g-s40 get pods -o name)" ]'
  training_a_prom_restart
}

# --- teardown ---------------------------------------------------------------

# Run by teardown for the pack, also when setup stopped inside a prep: the
# image is on the host's Docker.
teardown_training() { docker rmi "$TRAINING_A_IMAGE" >/dev/null 2>&1; return 0; }
