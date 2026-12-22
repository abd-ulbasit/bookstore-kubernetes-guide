# Appendix G gauntlet, recording pack core-b: node resources, DNS and Services.
# Eight scenarios of the core pack. Sourced by g-gauntlet.sh; it defines
# functions and registrations only and runs nothing at source time.
#
#   8   diskpressure-eviction        25 min  Pods evicted from the worker, over and over
#   9   cpu-throttling-latency       25 min  A small HTTP service is slow under load
#   10  oomkilled-vs-evicted         15 min  A Pod ended Failed: which death was it?
#   11  coredns-forward-loop         20 min  In-cluster name lookups fail and CoreDNS keeps restarting
#   12  ndots-amplification          15 min  An app's lookup of an external name makes several queries
#   13  svc-selector-mismatch        10 min  Requests to a Service fail while its Pods look healthy
#   14  readiness-no-ready-endpoints 10 min  A new Deployment whose Pods never become Ready
#   15  netpol-blocks-dns-egress     15 min  Name lookups time out in one namespace
#
# Chapters they rest on: 19.01 (the kubelet drop-in directory, eviction on
# ephemeral storage, the three ways a container dies: scenarios 8 and 10);
# 19.02 with 01.03 (cgroup CPU quota and throttling: scenario 9); 02.03 (the
# CoreDNS loop plugin and the ndots pitfall: scenarios 11 and 12); 08.03 with
# 02.02 (Service selectors, readiness and EndpointSlices: scenarios 13 and
# 14); 02.06 (the DNS allow of a default-deny policy: scenario 15).
#
# What this file creates. The namespaces g-s08 to g-s15 (made by prep,
# restricted, each with the ServiceAccount "app" and the default-deny
# NetworkPolicy plus the allows of g_ns). Scenario 8 adds the flag
# --config-dir=/etc/kubernetes/kubelet.conf.d to /etc/default/kubelet on the
# worker at set-up (as 19.01 step 4 does) and restarts that kubelet once; its
# inject writes the drop-in 40-disk.conf there and applies the Deployment
# scratch-writer. Scenario 9 makes a ConfigMap cgi (the CGI script of 19.02
# step 5), a NetworkPolicy that admits TCP 8080 from any source (the load comes
# from the worker node, outside the Pod network) and, at inject, the Deployment
# web. Scenario 10 applies one bare Pod, report-job. Scenario 11 changes the
# Deployment coredns in kube-system (dnsPolicy and dnsConfig) and scales it.
# Scenario 12 removes the host's search line from each node's resolver file if
# one is left (so that the search walk is the cluster's three domains and no
# domain of the machine that runs kind reaches a Pod or a transcript) and
# applies the Deployment ndots-app at inject. Scenarios 13 and 14 apply the
# Deployment web and the Service web at inject. Scenario 15 makes the Deployment
# client, the Deployment web and the Service web at set-up, and its inject
# deletes the NetworkPolicy allow-dns of g-s15. Every Pod carries the section 1
# baseline of docs/security-first-authoring.md. There are no privileged
# namespaces and no add-ons. Third-party images are pinned by digest: busybox
# and curl are the framework's pins; netshoot (scenario 12) and the python
# image (scenario 10, variant a) are pinned here and are pulled at inject.
#
# Settings that are the fault, where the fault is a baseline setting: scenario
# 9 (the CPU limit of 200m), scenario 10 (a 64Mi memory limit under a 200 MiB
# allocation, or a 30Mi emptyDir sizeLimit under a 60 MiB write), scenario 14
# (the readiness probe path) and scenario 15 (the DNS allow of the namespace's
# default-deny policy is missing). Scenario 11 sets dnsPolicy None on CoreDNS
# in kube-system, which is exempt from Pod Security.
#
# Node files and the kubelet. Scenario 8 changes only files under
# /etc/kubernetes/kubelet.conf.d on the worker and /etc/default/kubelet at
# set-up; /var/lib/kubelet/config.yaml, which known-good checksums, is never
# touched. Scenario 8's inject removes unused images from the worker first, so
# that image reclaim does not undo the pressure the write causes.
#
# Naming: a helper of this file starts with the scenario's prefix (s08_ ...
# s15_) or with core_b_; a variable starts with CORE_B_.

readonly CORE_B_DROPIN=/etc/kubernetes/kubelet.conf.d
readonly CORE_B_NETSHOOT=nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70 # v0.16
readonly CORE_B_PYTHON=python@sha256:4f5e968fa5626f4e8cd05b669f930d985d25643c98017d71e4a013f42c5debe0 # 3.14.11-slim-trixie

g_register 8 core diskpressure-eviction 25 "Pods evicted from the worker, over and over"
g_register 9 core cpu-throttling-latency 25 "A small HTTP service is slow under load"
g_register 10 core oomkilled-vs-evicted 15 "A Pod ended Failed: which death was it?"
g_register 11 core coredns-forward-loop 20 "In-cluster name lookups fail and CoreDNS keeps restarting"
g_register 12 core ndots-amplification 15 "An app's lookup of an external name makes several queries"
g_register 13 core svc-selector-mismatch 10 "Requests to a Service fail while its Pods look healthy"
g_register 14 core readiness-no-ready-endpoints 10 "A new Deployment whose Pods never become Ready"
g_register 15 core netpol-blocks-dns-egress 15 "Name lookups time out in one namespace"

# --- helpers shared inside this file -----------------------------------------------

# core_b_age TIMESTAMP: seconds since an RFC 3339 UTC timestamp (as the API prints it).
core_b_age() {
  python3 -I -c 'import sys, datetime as d; t = d.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=d.timezone.utc); print(int((d.datetime.now(d.timezone.utc) - t).total_seconds()))' "$1"
}

# core_b_steady NS POD SECONDS: the Pod is Running, has never restarted, and its
# container has been running for at least SECONDS.
core_b_steady() {
  local ns=$1 pod=$2 want=$3 ts age
  [ "$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}{.status.containerStatuses[0].restartCount}' 2>/dev/null)" = Running0 ] || return 1
  ts=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.containerStatuses[0].state.running.startedAt}' 2>/dev/null)
  [ -n "$ts" ] || return 1
  age=$(core_b_age "$ts") || return 1
  [ "$age" -ge "$want" ]
}

# core_b_running_for NS POD SECONDS: the Pod is Running and its container has
# been running for at least SECONDS (restarts are allowed).
core_b_running_for() {
  local ns=$1 pod=$2 want=$3 ts age
  [ "$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] || return 1
  ts=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.containerStatuses[0].state.running.startedAt}' 2>/dev/null)
  [ -n "$ts" ] || return 1
  age=$(core_b_age "$ts") || return 1
  [ "$age" -ge "$want" ]
}

# core_b_configz: the worker kubelet's merged configuration, through the API server.
core_b_configz() { kubectl get --raw "/api/v1/nodes/$G_NODE_WK/proxy/configz"; }
core_b_configz_ok() { core_b_configz | python3 -I -c 'import json, sys; json.load(sys.stdin)["kubeletconfig"]'; }

# core_b_restart_kubelet: restart the worker's kubelet and wait until configz
# answers and the node is Ready again (19.01's restart_kubelet).
core_b_restart_kubelet() {
  docker exec "$G_NODE_WK" systemctl restart kubelet || return 1
  sleep 5
  g_wait 120 core_b_configz_ok || return 1
  sleep 10
  kubectl wait --for=condition=Ready "node/$G_NODE_WK" --timeout=90s >/dev/null
}

# --- scenario 8: the eviction threshold sits just under the free space ---------------

s08_thr() { cat "$G_HOME/work/08/threshold" 2>/dev/null; }
s08_configz_value() { core_b_configz | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["kubeletconfig"].get("evictionHard", {}).get("nodefs.available", ""))'; }
# The injected threshold is still written in a drop-in file.
s08_in_dropin() { docker exec "$G_NODE_WK" sh -c "grep -rqs 'nodefs.available: \"$(s08_thr)\"' $CORE_B_DROPIN"; }
s08_configz_new() { local v; v=$(s08_configz_value) && [ "$v" != "$(s08_thr)" ]; }
# Fails at once while the threshold is still in a drop-in file; otherwise waits
# for the restarted kubelet to report something else.
s08_threshold_gone() { ! s08_in_dropin && g_wait 90 s08_configz_new; }
s08_pressure_false() {
  [ "$(kubectl get node "$G_NODE_WK" -o jsonpath='{.status.conditions[?(@.type=="DiskPressure")].status}' 2>/dev/null)" = False ] &&
    ! kubectl get node "$G_NODE_WK" -o jsonpath='{.spec.taints[*].key}' 2>/dev/null | grep -q disk-pressure
}
s08_pressure_clear() { s08_threshold_gone && g_wait 120 s08_pressure_false; }
s08_writer_steady() { s08_threshold_gone && g_wait 180 s08_writer_steady_now; }
s08_evicted() { kubectl -n g-s08 get pods -o jsonpath='{range .items[*]}{.status.reason}{"\n"}{end}' 2>/dev/null | grep -qx Evicted; }
s08_writer() { kubectl -n g-s08 get pods -l app=scratch-writer --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
s08_writer_steady_now() {
  local p; p=$(s08_writer)
  [ -n "$p" ] && core_b_running_for g-s08 "$p" 60 && kubectl -n g-s08 exec "$p" -- sh -c 'test -f /tmp/done && test "$(wc -c < /tmp/blob)" -ge 524288000'
}

s08_prep() {
  g_ns 08 >/dev/null || return 1
  docker exec "$G_NODE_WK" mkdir -p "$CORE_B_DROPIN" || return 1
  if ! docker exec "$G_NODE_WK" grep -q -- "--config-dir=$CORE_B_DROPIN" /etc/default/kubelet; then
    docker exec "$G_NODE_WK" sh -c "printf ' --config-dir=$CORE_B_DROPIN' >> /etc/default/kubelet" || return 1
    core_b_restart_kubelet || return 1
  fi
  docker exec "$G_NODE_WK" sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -q -- "--config-dir=$CORE_B_DROPIN"
}

s08_inject() {
  local free thr
  # Image reclaim runs before an eviction and would free unused images instead.
  docker exec "$G_NODE_WK" crictl rmi --prune >/dev/null 2>&1
  sleep 5
  # The free space is read from the file system itself, not from the kubelet's summary: the
  # summary is cached, and with the images that other scenarios pulled ahead of time (the whole
  # pack) the prune frees more than the cached figure shows, so the threshold would sit too low.
  free=$(docker exec "$G_NODE_WK" df -P -B1M /var/lib/kubelet | awk 'NR == 2 {print $4}') && [ -n "$free" ] || return 1
  thr=$((free - 300))
  [ "$thr" -gt 1000 ] || return 1
  mkdir -p "$G_HOME/work/08" && printf '%sMi\n' "$thr" > "$G_HOME/work/08/threshold" || return 1
  printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nevictionHard:\n  nodefs.available: "%sMi"\nevictionPressureTransitionPeriod: 30s\n' "$thr" |
    docker exec -i "$G_NODE_WK" sh -c "cat > $CORE_B_DROPIN/40-disk.conf" || return 1
  core_b_restart_kubelet || return 1
  g_apply 08 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: scratch-writer, namespace: g-s08}
spec:
  replicas: 1
  selector: {matchLabels: {app: scratch-writer}}
  template:
    metadata: {labels: {app: scratch-writer}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sh", "-c", "dd if=/dev/zero of=/tmp/blob bs=1M count=500 2>/dev/null; echo done > /tmp/done; exec sleep 3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi, ephemeral-storage: 10Mi}
            limits: {memory: 1Gi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  g_wait 200 s08_evicted
}

s08_symptom() {
  g_say "Pods of the scratch-writer Deployment in g-s08 keep ending Failed, and the worker node reports a condition."
  g_each <<'CMD'
kubectl -n g-s08 get pods
kubectl -n g-s08 get pods --field-selector=status.phase=Failed -o jsonpath='{range .items[*]}{.status.reason}: {.status.message}{"\n"}{end}'
kubectl describe node pg-gauntlet-worker | grep -E '^Taints:|DiskPressure'
CMD
}

s08_check() {
  g_check 'the injected eviction threshold is no longer in the kubelet configuration' s08_threshold_gone
  g_check 'the worker has no DiskPressure and no disk-pressure taint' s08_pressure_clear
  g_check 'the writer Pod has been Running for 60 seconds with its data written' s08_writer_steady
  g_check_result
}

s08_reset() {
  kubectl -n g-s08 delete deployment scratch-writer --ignore-not-found --timeout=60s
  kubectl -n g-s08 delete pods --all --now --ignore-not-found --timeout=60s
  # Other Pods of the worker may have been evicted while the threshold was wrong.
  kubectl delete pods -A --field-selector=status.phase=Failed --now --ignore-not-found --timeout=60s
  docker exec "$G_NODE_WK" rm -f "$CORE_B_DROPIN/40-disk.conf"
  core_b_restart_kubelet || return 1
  rm -rf "$G_HOME/work/08"
  g_wait 120 s08_pressure_false || return 1
  kubectl delete pods -A --field-selector=status.phase=Failed --now --ignore-not-found --timeout=60s
}

# --- scenario 9: a CPU limit under the burst of each request ---------------------------

s09_cgdir() {  # POD: the container's cgroup directory on the worker (19.02's cgdir)
  local cid
  cid=$(kubectl -n g-s09 get pod "$1" -o jsonpath='{.status.containerStatuses[0].containerID}' | sed 's#.*://##')
  [ -n "$cid" ] && docker exec "$G_NODE_WK" find /sys/fs/cgroup -type d -name "cri-containerd-$cid.scope" | head -n 1
}
# s09_bench POD N COUNT: COUNT requests from the worker, 0.3 s apart. Prints
# "median_ms periods throttled": the median of the answered requests and the
# change in nr_periods and nr_throttled of the container's cpu.stat.
s09_bench() {
  local pod=$1 n=$2 count=$3 ip d a b med p0 p1 t0 t1
  ip=$(kubectl -n g-s09 get pod "$pod" -o jsonpath='{.status.podIP}') && [ -n "$ip" ] || return 1
  d=$(s09_cgdir "$pod"); [ -n "$d" ] || return 1
  a=$(docker exec "$G_NODE_WK" cat "$d/cpu.stat") || return 1
  med=$(docker exec "$G_NODE_WK" sh -c "for i in \$(seq 1 $count); do curl -s -o /dev/null -w '%{http_code} %{time_total}\n' 'http://$ip:8080/cgi-bin/work?n=$n'; sleep 0.3; done" |
    awk '$1 == 200 {print $2}' | sort -n | awk -v c="$count" '{v[NR] = $1} END {if (NR < 0.8 * c) exit 1; printf "%d\n", v[int((NR + 1) / 2)] * 1000}') || return 1
  b=$(docker exec "$G_NODE_WK" cat "$d/cpu.stat") || return 1
  p0=$(printf '%s\n' "$a" | awk '$1 == "nr_periods" {print $2}'); p1=$(printf '%s\n' "$b" | awk '$1 == "nr_periods" {print $2}')
  t0=$(printf '%s\n' "$a" | awk '$1 == "nr_throttled" {print $2}'); t1=$(printf '%s\n' "$b" | awk '$1 == "nr_throttled" {print $2}')
  echo "$med $((p1 - p0)) $((t1 - t0))"
}
# The Running web Pod that is not terminating.
s09_pod() { kubectl -n g-s09 get pods -l app=web --no-headers -o custom-columns=NAME:.metadata.name,DEL:.metadata.deletionTimestamp,PH:.status.phase 2>/dev/null | awk '$2 == "<none>" && $3 == "Running" {print $1; exit}'; }
s09_answers() { local p ip; p=$(s09_pod); [ -n "$p" ] || return 1; ip=$(kubectl -n g-s09 get pod "$p" -o jsonpath='{.status.podIP}'); [ "$(docker exec "$G_NODE_WK" curl -s -o /dev/null -w '%{http_code}' "http://$ip:8080/cgi-bin/work?n=1000")" = 200 ]; }
# s09_measure: the 25-request run against the web Pod, as "median_ms periods throttled".
s09_measure() {
  kubectl -n g-s09 rollout status deploy/web --timeout=120s >/dev/null 2>&1 || return 1
  s09_bench "$(s09_pod)" "$(cat "$G_HOME/work/09/n")" 25
}
# What the symptom shows: the run in words, and only the slow median. The baseline and
# the cgroup counters are diagnosis, and the recorded fix reads them.
s09_load() {
  local m med per thr
  m=$(s09_measure) || { echo "the service did not answer"; return 1; }
  read -r med per thr <<<"$m"
  echo "25 requests from the worker node: median $med ms"
}
s09_ratio_ok() { [ -n "$1" ] && [ "$(( $1 * 2 ))" -le "$(( $2 * 3 ))" ]; }  # median <= 1.5 x baseline
s09_throttle_ok() { [ -n "$1" ] && [ "$1" -gt 0 ] && [ "$(( $2 * 10 ))" -lt "$1" ]; }  # throttled < 10 percent of periods

s09_prep() {
  local ip ms n i med
  g_ns 09 >/dev/null || return 1
  g_apply 09 >/dev/null <<'YAML' || return 1
apiVersion: v1
kind: ConfigMap
metadata: {name: cgi, namespace: g-s09}
data:
  work: |
    #!/bin/sh
    echo "Content-Type: text/plain"
    echo
    /bin/awk -v n="${QUERY_STRING#n=}" 'BEGIN { for (i = 0; i < n; i++) s += i; printf "%.0f\n", s }'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-http-8080-from-anywhere, namespace: g-s09}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - ports:
        - {protocol: TCP, port: 8080}
YAML
  # The same server with no CPU limit: calibrate the work of one request to about
  # 40 ms of CPU, then measure the median of 25 requests as the baseline.
  s09_pod_yaml baseline '{requests: {cpu: 100m, memory: 16Mi}, limits: {memory: 32Mi}}' | g_apply 09 >/dev/null || return 1
  kubectl -n g-s09 wait --for=condition=Ready pod/baseline --timeout=120s >/dev/null || return 1
  ip=$(kubectl -n g-s09 get pod baseline -o jsonpath='{.status.podIP}')
  ms=0
  for i in 1 2 3; do
    ms=$(docker exec "$G_NODE_WK" curl -s -o /dev/null -w '%{time_total}' "http://$ip:8080/cgi-bin/work?n=2000000" | awk '{printf "%d", $1 * 1000}')
  done
  n=$((2000000 * 40 / (ms > 0 ? ms : 1)))
  mkdir -p "$G_HOME/work/09" && printf '%s\n' "$n" > "$G_HOME/work/09/n" || return 1
  med=$(s09_bench baseline "$n" 25 | cut -d' ' -f1)
  [ -n "$med" ] && [ "$med" -gt 0 ] || return 1
  printf '%s\n' "$med" > "$G_HOME/work/09/baseline"
  kubectl -n g-s09 delete pod baseline --now --wait >/dev/null
}

# s09_pod_yaml NAME RESOURCES: a bare Pod of the busybox httpd server, with the baseline.
s09_pod_yaml() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: g-s09, labels: {app: $1}}
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $G_BUSYBOX
      command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
      readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources: $2
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: cgi, mountPath: /www/cgi-bin}
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: cgi, configMap: {name: cgi, defaultMode: 365}}
YAML
}

s09_inject() {
  g_apply 09 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s09}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
          readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 100m, memory: 16Mi}
            limits: {cpu: 200m, memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: cgi, mountPath: /www/cgi-bin}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: cgi, configMap: {name: cgi, defaultMode: 365}}
YAML
  kubectl -n g-s09 rollout status deploy/web --timeout=120s >/dev/null || return 1
  g_wait 60 s09_answers
}

s09_symptom() {
  g_say "A small HTTP service in g-s09 is slow under load. The CGI script of each request burns about 40 ms of CPU."
  g_each <<'CMD'
kubectl -n g-s09 get pods -l app=web
CMD
  g_say "A load of 25 requests, 0.3 s apart, sent from the worker node to the Pod:"
  s09_load
}

s09_check() {
  local m med="" per="" thr=""
  m=$(s09_measure) && read -r med per thr <<<"$m"
  g_check 'the median of 25 requests is within 1.5 times the median measured with no CPU limit' s09_ratio_ok "$med" "$(cat "$G_HOME/work/09/baseline")"
  g_check 'less than 10 percent of the CPU periods of the run were throttled' s09_throttle_ok "$per" "$thr"
  g_check_result
}

s09_reset() {
  kubectl -n g-s09 delete deployment web --ignore-not-found --timeout=60s
  kubectl -n g-s09 delete pods --all --now --ignore-not-found --timeout=60s
}

# --- scenario 10: two deaths of a bare Pod, OOMKilled or Evicted ------------------------

s10_failed() { [ "$(kubectl -n g-s10 get pod report-job -o jsonpath='{.status.phase}' 2>/dev/null)" = Failed ]; }
# Fails at once while the Pod is Failed or missing; a replaced Pod may still be starting, so wait for it.
s10_alive() { case "$(kubectl -n g-s10 get pod report-job -o jsonpath='{.status.phase}' 2>/dev/null)" in Pending|Running) return 0 ;; *) return 1 ;; esac; }
s10_steady() { s10_alive && g_wait 130 core_b_steady g-s10 report-job 60; }
s10_no_death() {
  local r
  r=$(kubectl -n g-s10 get pod report-job -o jsonpath='{.status.reason}{" "}{.status.containerStatuses[0].lastState.terminated.reason}{" "}{.status.containerStatuses[0].state.terminated.reason}' 2>/dev/null) || return 1
  case "$r" in *OOMKilled*|*Evicted*) return 1 ;; esac
  kubectl -n g-s10 get pod report-job >/dev/null 2>&1
}

s10_prep() { g_ns 10 >/dev/null; }

s10_inject() {
  local v
  v=$(g_variant 10 a b) || return 1
  case "$v" in
    a)
      g_apply 10 >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: report-job, namespace: g-s10}
spec:
  restartPolicy: Never
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $CORE_B_PYTHON
      command: ["python", "-c", "import time;time.sleep(2);b=bytes([1])*(200<<20);time.sleep(3600)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
      ;;
    b)
      g_apply 10 >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: report-job, namespace: g-s10}
spec:
  restartPolicy: Never
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $G_BUSYBOX
      command: ["sh", "-c", "dd if=/dev/zero of=/tmp/report bs=1M count=60 2>/dev/null; sleep 3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 8Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {sizeLimit: 30Mi}}
YAML
      ;;
  esac
  g_wait 240 s10_failed
}

s10_symptom() {
  g_say "A Pod in the namespace g-s10 has ended Failed."
  g_each <<'CMD'
kubectl -n g-s10 get pod
CMD
}

s10_check() {
  g_check 'the Pod report-job was replaced and has been Running for 60 seconds with no restart' s10_steady
  g_check 'the Pod did not end OOMKilled or Evicted' s10_no_death
  g_check_result
}

s10_reset() {
  kubectl -n g-s10 delete pod --all --now --ignore-not-found --timeout=60s
  kubectl -n g-s10 wait --for=delete pod --all --timeout=60s
  return 0
}

# --- scenario 11: CoreDNS forwards to a resolv.conf that names a loopback address -------

s11_looping() {  # every CoreDNS Pod has logged the loop plugin's fatal line
  local want n=0 total=0 p
  want=$(cat "$G_HOME/work/11/replicas")
  for p in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o name 2>/dev/null); do
    total=$((total + 1))
    kubectl -n kube-system logs "$p" --tail=50 2>/dev/null | grep -q 'plugin/loop' && n=$((n + 1))
  done
  [ "$total" = "$want" ] && [ "$n" = "$total" ]
}
# True once the Deployment no longer sets dnsPolicy None, or the Corefile no
# longer forwards to resolv.conf; false at once otherwise, so a check before
# the fix does not wait.
s11_fix_in_place() {
  [ "$(kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.dnsPolicy}' 2>/dev/null)" != None ] ||
    ! kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>/dev/null | grep -q 'resolv.conf'
}
s11_resolves() { g_probe g-s11 dns-check "$G_BUSYBOX" nslookup kubernetes.default.svc.cluster.local | grep -q '^Name:'; }
s11_ready_30s() {
  local p ts
  for p in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o name 2>/dev/null); do
    ts=$(kubectl -n kube-system get "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')
    [ -n "$ts" ] && [ "$(core_b_age "$ts")" -ge 30 ] || return 1
  done
  [ -n "$p" ]
}
s11_no_loop_line() { ! kubectl -n kube-system logs -l k8s-app=kube-dns --tail=50 2>/dev/null | grep -q 'plugin/loop'; }
s11_rolled() { kubectl -n kube-system rollout status deploy/coredns --timeout=120s; }
s11_quiet() { g_wait 120 s11_ready_30s && s11_no_loop_line; }
s11_c_rolled() { s11_fix_in_place && s11_rolled; }
s11_c_resolves() { s11_fix_in_place && g_wait 60 s11_resolves; }
s11_c_quiet() { s11_fix_in_place && s11_quiet; }
s11_no_dns_pods() { [ -z "$(kubectl -n kube-system get pods -l k8s-app=kube-dns --no-headers 2>/dev/null)" ]; }

s11_prep() {
  g_ns 11 >/dev/null || return 1
  mkdir -p "$G_HOME/work/11" || return 1
  kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}' > "$G_HOME/work/11/replicas" || return 1
  kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' > "$G_HOME/work/11/Corefile"
}

s11_inject() {
  local n; n=$(cat "$G_HOME/work/11/replicas")
  # Scale to 0 first: with maxUnavailable 1, a rolling patch would leave one old Pod serving.
  kubectl -n kube-system scale deploy coredns --replicas=0 || return 1
  g_wait 90 s11_no_dns_pods || return 1
  kubectl -n kube-system patch deploy coredns --type=merge -p '{"spec":{"template":{"spec":{"dnsPolicy":"None","dnsConfig":{"nameservers":["127.0.0.1"]}}}}}' || return 1
  kubectl -n kube-system scale deploy coredns --replicas="$n" || return 1
  g_wait 240 s11_looping
}

s11_symptom() {
  g_say "Every in-cluster name lookup fails."
  g_each <<'CMD'
kubectl -n kube-system get pods -l k8s-app=kube-dns
g_probe g-s11 probe "$G_BUSYBOX" nslookup kubernetes.default
CMD
}

s11_check() {
  g_check 'the coredns Deployment has rolled out with every Pod Ready' s11_c_rolled
  g_check 'a probe Pod resolves kubernetes.default.svc.cluster.local' s11_c_resolves
  g_check 'the kube-dns Pods have no plugin/loop line in their last 50 log lines, 30 seconds after Ready' s11_c_quiet
  g_check_result
}

s11_reset() {
  local n f; n=$(cat "$G_HOME/work/11/replicas" 2>/dev/null); n=${n:-2}
  f="$G_HOME/work/11/Corefile"
  kubectl -n kube-system scale deploy coredns --replicas=0 || return 1
  g_wait 90 s11_no_dns_pods
  kubectl -n kube-system patch deploy coredns --type=merge -p '{"spec":{"template":{"spec":{"dnsPolicy":"Default","dnsConfig":null}}}}' || return 1
  if [ -s "$f" ] && [ "$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')" != "$(cat "$f")" ]; then
    kubectl -n kube-system patch cm coredns --type=merge -p "$(python3 -I -c 'import json, sys; print(json.dumps({"data": {"Corefile": open(sys.argv[1]).read()}}))' "$f")" || return 1
  fi
  kubectl -n kube-system scale deploy coredns --replicas="$n" || return 1
  kubectl -n kube-system rollout status deploy/coredns --timeout=180s
}

# --- scenario 12: ndots:5 and a name with two dots ---------------------------------------

s12_target() { kubectl -n g-s12 get deploy ndots-app -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="TARGET")].value}' 2>/dev/null; }
s12_spec_fixed() {
  local nd t
  nd=$(kubectl -n g-s12 get deploy ndots-app -o jsonpath='{.spec.template.spec.dnsConfig.options[?(@.name=="ndots")].value}' 2>/dev/null)
  t=$(s12_target)
  if [ -n "$nd" ] && [ "$nd" -le 1 ] 2>/dev/null; then return 0; fi
  case "$t" in *.) return 0 ;; esac
  return 1
}
s12_lookup_clean() {
  local t out
  t=$(s12_target); [ -n "$t" ] || return 1
  kubectl -n g-s12 rollout status deploy/ndots-app --timeout=120s >/dev/null 2>&1 || return 1
  out=$(kubectl -n g-s12 exec deploy/ndots-app -- dig +search +showsearch +noall +comments "$t" 2>&1) || return 1
  ! printf '%s\n' "$out" | grep -q NXDOMAIN && printf '%s\n' "$out" | grep -q 'status: NOERROR'
}
s12_clean() { s12_spec_fixed && s12_lookup_clean; }

s12_prep() {
  local n
  g_ns 12 >/dev/null || return 1
  # The host's own search domain must not reach a Pod: drop a search line the
  # node resolver files still hold (base set-up drops it only if a musl image
  # could not resolve cluster names).
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" sh -c 'grep -q "^search" /etc/resolv.conf && { grep -v "^search" /etc/resolv.conf > /tmp/resolv.new && cat /tmp/resolv.new > /etc/resolv.conf; rm -f /tmp/resolv.new; }; true' || return 1
  done
}

s12_inject() {
  sed "s|@IMAGE@|$CORE_B_NETSHOOT|" <<'YAML' | g_apply 12 >/dev/null || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: ndots-app, namespace: g-s12}
spec:
  replicas: 1
  selector: {matchLabels: {app: ndots-app}}
  template:
    metadata: {labels: {app: ndots-app}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: @IMAGE@
          command: ["sh", "-c", "while :; do dig +search +noall +answer \"$TARGET\" > /dev/null; sleep 5; done"]
          env:
            - {name: TARGET, value: api.github.com}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl -n g-s12 rollout status deploy/ndots-app --timeout=240s >/dev/null || return 1
  g_wait 60 kubectl -n g-s12 exec deploy/ndots-app -- true
}

s12_symptom() {
  g_say "An app in g-s12 that calls an external host name makes several DNS queries for each lookup."
  g_each <<'CMD'
kubectl -n g-s12 exec deploy/ndots-app -- cat /etc/resolv.conf
kubectl -n g-s12 exec deploy/ndots-app -- dig +search +showsearch +noall +comments +question api.github.com
CMD
}

s12_check() {
  g_check 'the Deployment sets ndots to 1, or the target name ends with a dot' s12_spec_fixed
  g_check 'a lookup of the target from the app Pod has no failed attempt and ends NOERROR' s12_clean
  g_check_result
}

s12_reset() {
  kubectl -n g-s12 delete deployment ndots-app --ignore-not-found --timeout=60s
  kubectl -n g-s12 delete pods --all --now --ignore-not-found --timeout=60s
  return 0
}

# --- scenario 13: a Service selector that matches no Pod ---------------------------------

s13_ready_endpoints() { [ "$(kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c true)" -ge 2 ]; }
s13_no_endpoints() { [ -z "$(kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{.items[*].endpoints[*].addresses}')" ]; }
s13_probe_ok() { g_probe g-s13 check-probe "$G_BUSYBOX" wget -q -T 5 -O - http://web.g-s13.svc | grep -q web-ok; }

s13_prep() { g_ns 13 >/dev/null; }

s13_inject() {
  g_apply 13 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s13}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sh", "-c", "mkdir -p /tmp/www && echo web-ok > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 2}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: g-s13}
spec:
  selector: {app: Web}
  ports: [{port: 80, targetPort: 8080}]
YAML
  kubectl -n g-s13 rollout status deployment/web --timeout=120s >/dev/null || return 1
  g_wait 30 s13_no_endpoints
}

s13_symptom() {
  g_say "A probe Pod's request to the Service web in g-s13 fails, while the Pods look healthy."
  g_each <<'CMD'
kubectl -n g-s13 get pods
g_probe g-s13 probe "$G_BUSYBOX" wget -q -T 5 -O - http://web.g-s13.svc
kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web
CMD
}

s13_check() {
  g_check 'the Service has at least 2 ready endpoints' g_wait 10 s13_ready_endpoints
  g_check 'a probe Pod gets the page from the Service' s13_probe_ok
  g_check_result
}

s13_reset() {
  kubectl -n g-s13 delete deployment,service -l 'gauntlet.example/scenario=13,!gauntlet.example/prep' --ignore-not-found --timeout=60s
  kubectl -n g-s13 wait --for=delete pod -l app=web --timeout=60s
  return 0
}

# --- scenario 14: a readiness probe on a path the app does not serve ----------------------

s14_wrong_path() { [ "$(kubectl -n g-s14 get deploy web -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null)" = /ready ]; }
s14_not_ready_404() { kubectl -n g-s14 get events --field-selector reason=Unhealthy -o jsonpath='{.items[*].message}' 2>/dev/null | grep -q 'statuscode: 404'; }
s14_ready_endpoints() { [ "$(kubectl -n g-s14 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' 2>/dev/null | grep -c true)" -ge 1 ]; }
s14_probe_200() { g_probe g-s14 check-probe "$G_CURL" curl -s -m 5 -o /dev/null -w '%{http_code}' http://web.g-s14.svc | grep -qx 200; }
s14_c_endpoints() { ! s14_wrong_path && g_wait 90 s14_ready_endpoints; }
s14_c_rolled() { ! s14_wrong_path && s14_rolled; }
s14_c_probe() { ! s14_wrong_path && g_wait 30 s14_probe_200; }
s14_rolled() { kubectl -n g-s14 rollout status deploy/web --timeout=90s; }

s14_prep() { g_ns 14 >/dev/null; }

s14_inject() {
  kubectl -n g-s14 delete events --all >/dev/null 2>&1
  g_apply 14 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s14}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sh", "-c", "mkdir -p /tmp/www && echo web-ok > /tmp/www/index.html && echo ok > /tmp/www/readyz && exec httpd -f -p 8080 -h /tmp/www"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /ready, port: 8080}, periodSeconds: 3}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: g-s14}
spec:
  selector: {app: web}
  ports: [{port: 80, targetPort: 8080}]
YAML
  g_wait 120 s14_not_ready_404
}

s14_symptom() {
  g_say "Pods in g-s14 stay at 0/1 READY, and the Service web has nothing to send traffic to."
  g_each <<'CMD'
kubectl -n g-s14 get pods
kubectl -n g-s14 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" ready="}{.conditions.ready}{"\n"}{end}'
kubectl -n g-s14 describe $(kubectl -n g-s14 get pods -l app=web -o name | head -n 1) | sed -n '/^Events:/,$p'
kubectl -n g-s14 get events --field-selector reason=Unhealthy
CMD
}

s14_check() {
  g_check 'the Service has at least 1 ready endpoint' s14_c_endpoints
  g_check 'the rollout of the Deployment web completes' s14_c_rolled
  g_check 'a probe Pod gets HTTP 200 from the Service' s14_c_probe
  g_check_result
}

s14_reset() {
  kubectl -n g-s14 delete deployment,service -l 'gauntlet.example/scenario=14,!gauntlet.example/prep' --ignore-not-found --timeout=60s
  kubectl -n g-s14 delete pods --all --now --ignore-not-found --timeout=60s
  kubectl -n g-s14 delete events --all >/dev/null 2>&1
  return 0
}

# --- scenario 15: a default-deny policy with no DNS allow ---------------------------------

s15_resolves() { kubectl -n g-s15 exec deploy/client -- timeout 12 nslookup web.g-s15.svc.cluster.local 2>&1 | grep -q '^Name:'; }
s15_dns_allow_present() { kubectl -n g-s15 get networkpolicy -o jsonpath='{range .items[*]}{.spec.egress[*].ports[*].port}{"\n"}{end}' 2>/dev/null | grep -qw 53; }
s15_c_resolves() { s15_resolves || { s15_dns_allow_present && g_wait 40 s15_resolves; }; }
s15_blocked() { ! s15_resolves; }

# s15_allow_dns_yaml: the DNS allow g_ns makes, with the labels of the harness
# and of prep (it is part of the namespace's healthy state).
s15_allow_dns_yaml() {
  cat <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: g-s15, labels: {gauntlet.example/part: harness, gauntlet.example/prep: "true"}}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML
}

# s15_workloads_yaml: the client and web Deployments and the Service, made at
# set-up and kept; they carry the prep label, which g_apply adds in the prep
# phase and this text adds for a reset.
s15_workloads_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: client, namespace: g-s15, labels: {gauntlet.example/prep: "true"}}
spec:
  replicas: 1
  selector: {matchLabels: {app: client}}
  template:
    metadata: {labels: {app: client}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_CURL
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s15, labels: {gauntlet.example/prep: "true"}}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sh", "-c", "mkdir -p /tmp/www && echo web-ok > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 2}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: g-s15, labels: {gauntlet.example/prep: "true"}}
spec:
  selector: {app: web}
  ports: [{port: 80, targetPort: 8080}]
YAML
}

s15_prep() {
  g_ns 15 >/dev/null || return 1
  s15_workloads_yaml | g_apply 15 >/dev/null || return 1
  kubectl -n g-s15 rollout status deploy/client --timeout=120s >/dev/null || return 1
  kubectl -n g-s15 rollout status deploy/web --timeout=120s >/dev/null || return 1
  g_wait 60 s15_resolves
}

s15_inject() {
  kubectl -n g-s15 delete networkpolicy allow-dns || return 1
  sleep 5
  g_wait 90 s15_blocked
}

s15_symptom() {
  g_say "From the client Pod of g-s15, name lookups time out, while the web Pods are Ready."
  g_each <<'CMD'
kubectl -n g-s15 get pods
kubectl -n g-s15 get endpointslice -l kubernetes.io/service-name=web
kubectl -n g-s15 exec deploy/client -- curl -sS -m 5 http://web.g-s15.svc.cluster.local
kubectl -n g-s15 exec deploy/client -- timeout 12 nslookup web.g-s15.svc.cluster.local
CMD
}

s15_check() {
  g_check 'the client Pod resolves web.g-s15.svc.cluster.local' s15_c_resolves
  g_check_result
}

s15_reset() {
  # What the reader added goes; the DNS allow of the namespace comes back.
  kubectl -n g-s15 delete networkpolicy -l 'gauntlet.example/part!=harness' --ignore-not-found || return 1
  s15_allow_dns_yaml | g_apply 15 >/dev/null || return 1
  s15_workloads_yaml | g_apply 15 >/dev/null || return 1
  kubectl -n g-s15 rollout status deploy/client --timeout=120s >/dev/null || return 1
  kubectl -n g-s15 rollout status deploy/web --timeout=120s >/dev/null || return 1
  g_wait 60 s15_resolves
}
