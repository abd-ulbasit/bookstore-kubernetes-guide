# Appendix G gauntlet, recording pack gpu-a: the GPU platform. Sourced by
# g-gauntlet.sh; it defines functions and registrations only and runs nothing at
# source time. The GPU pack is a stand-in and says so: no scenario needs a GPU.
# The devices are the fake device plugin of lab 12.11, the dra-example-driver
# and a fake kernel log read by node-problem-detector.
#
#   25  kueue-not-admitted-quota               15 min  A queued JobSet creates no Pods
#   26  dra-claim-cel-mismatch                 20 min  A Pod waiting on a device claim
#   27  device-plugin-gone-unexpected-admission 20 min  A GPU Pod ends Failed on the GPU node
#   28  fake-xid-cordons-node                  25 min  GPU trainer Pods stay Pending
#
# Chapters they rest on: 12.03 (Kueue and JobSet: the Workload's QuotaReserved
# condition, the ClusterQueue's nominalQuota; 12.16 words the same message for
# GPUs), 12.02 and 12.11 (DRA: the order of checks for a pending claim, CEL
# selectors, the example driver at numDevices=2), 12.11 (the device plugin API,
# the fake plugin, UnexpectedAdmissionError) and 12.12 (node-problem-detector
# with an Xid log monitor, the remediation stand-in, the way back).
#
# What this file creates. It installs add-ons in prep, so the gpu pack never
# shares a cluster with another pack:
#   Namespaces: g-s25 (restricted, with the label app.kubernetes.io/part-of=
#   bookstore-ml that the Kueue values select on), g-s25-jobset and g-s25-kueue
#   (restricted, NO NetworkPolicy: the controllers answer the API server's
#   webhook calls and the 12.03 lab runs them without one), g-s26 (restricted),
#   g-s26-driver (PRIVILEGED, same choice as 12.11: the driver's kubelet plugin
#   mounts kubelet directories from the host), g-s27 (restricted), g-s27-plugin
#   (PRIVILEGED, same choice as 12.11: the fake plugin runs as root and mounts
#   the kubelet's device-plugins directory), g-s28 (restricted) and g-s28-npd
#   (PRIVILEGED, same choice as 12.12: node-problem-detector mounts one host
#   directory, which baseline forbids). The privileged namespaces enforce
#   privileged and keep audit and warn at restricted.
#   Helm releases (charts pulled by OCI digest, controller images by digest):
#   JobSet 0.11.1 and Kueue 0.17.0 (12.03's pins; 12.16 uses Kueue 0.21.1, one
#   pin is enough here) and dra-example-driver 0.5.0 with numDevices=2 (12.11).
#   Cluster-scoped: the Kueue ResourceFlavor, ClusterQueue and the CRDs, webhooks
#   and cluster roles of the charts; the driver's DeviceClass gpu.example.com;
#   the ClusterRoles and bindings of node-problem-detector and of the
#   remediation stand-in. Each made by prep, so each carries the prep label or
#   belongs to a chart.
#   Outside the cluster: a Docker image g-gauntlet/fakegpu:lab built from
#   examples/security-lab/fake-device-plugin (pinned golang and distroless
#   digests) and loaded into both nodes; removed by teardown. Node files: the
#   fake kernel log /var/log/gpu-fake/kern.log on the worker. A status patch
#   makes the worker advertise two nvidia.com/gpu (as 12.12 step 7 does) and a
#   label nvidia.com/gpu.present=true. Host-side files under $G_HOME/work/27
#   (the plugin's manifest, kept so the reader can re-apply it) and
#   $G_HOME/work/28 (the remediation stand-in script).
# Every Pod carries the section 1 baseline of docs/security-first-authoring.md
# except where the Pod must differ: the fake device plugin runs as root with a
# hostPath (g-s27-plugin), node-problem-detector mounts a ConfigMap and a hostPath
# and keeps its ServiceAccount token (it calls the API), the DRA driver's kubelet
# plugin is the chart's own (privileged=false, caps dropped, hostPath volumes).
# No Pod sets a setting that is a scenario's fault: scenario 25's fault is a
# ClusterQueue quota, 26's is a CEL selector, 27's is a missing DaemonSet and a
# Pod bound with nodeName (it skips the scheduler on purpose), 28's is a node
# condition, a taint and a cordon.
#
# Naming: helpers start with the scenario's prefix (s25_) or with gpu_a_; variables
# start with GPU_A_.

readonly GPU_A_EX="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly GPU_A_PLUGIN_SRC="$GPU_A_EX/security-lab/fake-device-plugin"
readonly GPU_A_KUEUE_VALUES="$GPU_A_EX/bookstore/ml/batch/kueue-values.yaml"
# Charts by OCI digest, read from the registry on 2026-12-22 (the version is the
# comment). The controller images are pinned by digest in the values.
readonly GPU_A_KUEUE_CHART=oci://registry.k8s.io/kueue/charts/kueue@sha256:cd05c0fba2e11fa3dd3bee508207d5cab18deb1c9d8ec47b05491afd17b245a9 # 0.17.0
readonly GPU_A_JOBSET_CHART=oci://registry.k8s.io/jobset/charts/jobset@sha256:34ab84eb4046562d5e7764eef4947bcf938f8a74f19654dd7a4097482f710aef # 0.11.1
readonly GPU_A_JOBSET_TAG='v0.11.1@sha256:88154814bfd507042c5e7d3ea551c0a214a6d9b319e1fb2c7110532055c0b5c5'
readonly GPU_A_DRA_CHART=oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver@sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417 # 0.5.0
readonly GPU_A_DRA_TAG='v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f'
readonly GPU_A_PLUGIN_IMAGE=g-gauntlet/fakegpu:lab
readonly GPU_A_NPD_IMAGE=registry.k8s.io/node-problem-detector/node-problem-detector@sha256:a222c1bc31efe64a5698e8ba4ac7acf7f09f065eb2fbfb5c436488439decd69a # v1.37.0

g_register 25 gpu kueue-not-admitted-quota 15 "A queued JobSet creates no Pods"
g_register 26 gpu dra-claim-cel-mismatch 20 "A Pod waiting on a device claim"
g_register 27 gpu device-plugin-gone-unexpected-admission 20 "A GPU Pod ends Failed on the GPU node"
g_register 28 gpu fake-xid-cordons-node 25 "GPU trainer Pods stay Pending"

# gpu_a_pod NS NAME: a Pod with the section 1 baseline. Environment (set for one
# call): GPU_A_NODE (spec.nodeName), GPU_A_LIM (one extra limit, "name: n"),
# GPU_A_CLAIM (a ResourceClaimTemplate the Pod's one claim "gpu" comes from).
gpu_a_pod() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {app: $2}}
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
${GPU_A_NODE:+  nodeName: $GPU_A_NODE}
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $G_BUSYBOX
      command: ["sh", "-c", "env | grep -E '^(FAKE_GPU|GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits:
          memory: 32Mi
${GPU_A_LIM:+          $GPU_A_LIM}
${GPU_A_CLAIM:+        claims:
          - name: gpu}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
${GPU_A_CLAIM:+  resourceClaims:
    - name: gpu
      resourceClaimTemplateName: $GPU_A_CLAIM}
YAML
}

# gpu_a_worker_alloc RESOURCE: the worker's allocatable count of RESOURCE ("0" if unset); a dot
# in the name is written \. as in a jsonpath.
gpu_a_worker_alloc() { local v; v=$(kubectl get node "$G_NODE_WK" -o jsonpath="{.status.allocatable.$1}" 2>/dev/null); echo "${v:-0}"; }

# --- scenario 25: a queued JobSet whose gang does not fit the quota ---------------------

# s25_jobset_yaml NAME: a two-worker CPU JobSet queued on g-s25-lq (12.03's gang).
s25_jobset_yaml() {
  cat <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: $1
  namespace: g-s25
  labels: {kueue.x-k8s.io/queue-name: g-s25-lq}
spec:
  successPolicy: {operator: All}
  replicatedJobs:
    - name: worker
      replicas: 1
      template:
        spec:
          parallelism: 2
          completions: 2
          backoffLimit: 2
          activeDeadlineSeconds: 600
          template:
            metadata:
              labels: {app: train, gauntlet.example/scenario: "25"}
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
                - name: train
                  image: $G_BUSYBOX
                  command: ["sh", "-c", "echo gang member \$JOB_COMPLETION_INDEX of 2 started; sleep 20; echo done"]
                  securityContext:
                    allowPrivilegeEscalation: false
                    readOnlyRootFilesystem: true
                    capabilities: {drop: ["ALL"]}
                  resources:
                    requests: {cpu: 250m, memory: 64Mi}
                    limits: {cpu: 500m, memory: 128Mi}
                  volumeMounts:
                    - {name: tmp, mountPath: /tmp}
              volumes:
                - {name: tmp, emptyDir: {sizeLimit: 64Mi}}
YAML
}

s25_queue_active() { [ "$(kubectl get clusterqueue g-s25-cq -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null)" = True ]; }
# True once the webhooks of Kueue and JobSet answer: a server-side dry run of the queued JobSet is accepted.
s25_dryrun_ok() { s25_jobset_yaml dry | kubectl apply --dry-run=server -f -; }
s25_set_quota() { kubectl patch clusterqueue g-s25-cq --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/resourceGroups/0/flavors/0/resources/0/nominalQuota\",\"value\":\"$1\"}]"; }
s25_reserved_false() { [ "$(kubectl -n g-s25 get workloads.kueue.x-k8s.io -o jsonpath='{.items[0].status.conditions[?(@.type=="QuotaReserved")].status}' 2>/dev/null)" = False ]; }
# True when the ClusterQueue's cpu quota is at least 500m, the gang's request.
s25_quota_ok() {
  local q v
  q=$(kubectl get clusterqueue g-s25-cq -o jsonpath='{.spec.resourceGroups[0].flavors[0].resources[?(@.name=="cpu")].nominalQuota}' 2>/dev/null)
  case "$q" in *m) v=${q%m} ;; ''|*[!0-9]*) return 1 ;; *) v=$((q * 1000)) ;; esac
  [ "$v" -ge 500 ]
}
s25_wl_admitted() { kubectl -n g-s25 get workloads.kueue.x-k8s.io -o jsonpath='{.items[*].status.conditions[?(@.type=="Admitted")].status}' | grep -q True; }
s25_js_completed() { kubectl -n g-s25 get jobset -o jsonpath='{.items[*].status.conditions[?(@.type=="Completed")].status}' | grep -q True; }
s25_admitted() { s25_quota_ok && g_wait 120 s25_wl_admitted; }
s25_completed() { s25_quota_ok && g_wait 240 s25_js_completed; }

s25_prep() {
  g_ns 25 >/dev/null || return 1
  kubectl label namespace g-s25 app.kubernetes.io/part-of=bookstore-ml --overwrite || return 1
  g_ns_open 25 jobset "the JobSet controller answers the API server's webhook calls; lab 12.03 runs it with no policy" >/dev/null || return 1
  g_ns_open 25 kueue "the Kueue controller answers the API server's webhook calls; lab 12.03 runs it with no policy" >/dev/null || return 1
  g_helm upgrade --install jobset "$GPU_A_JOBSET_CHART" -n g-s25-jobset --set image.tag="$GPU_A_JOBSET_TAG" --wait --timeout 5m || return 1
  g_helm upgrade --install kueue "$GPU_A_KUEUE_CHART" -n g-s25-kueue -f "$GPU_A_KUEUE_VALUES" --wait --timeout 5m || return 1
  # The chart is Ready before its webhook server listens on a slow runner: retry the apply for two minutes.
  g_wait 120 s25_apply_queue || return 1
  g_wait 120 s25_queue_active || return 1
  g_wait 240 s25_dryrun_ok || return 1
}

s25_apply_queue() {
  g_apply 25 <<'YAML'
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: g-s25-flavor}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: g-s25-cq}
spec:
  namespaceSelector:
    matchLabels: {kubernetes.io/metadata.name: g-s25}
  resourceGroups:
    - coveredResources: ["cpu", "memory"]
      flavors:
        - name: g-s25-flavor
          resources:
            - {name: cpu, nominalQuota: "4"}
            - {name: memory, nominalQuota: 8Gi}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: g-s25-lq, namespace: g-s25}
spec:
  clusterQueue: g-s25-cq
YAML
}

s25_inject() {
  s25_set_quota 0 || return 1
  s25_jobset_yaml train | g_apply 25 || return 1
  g_wait 90 s25_reserved_false || return 1
  sleep 5
  [ -z "$(kubectl -n g-s25 get pods -o name)" ]
}

s25_symptom() {
  g_say "A JobSet submitted to the queue in g-s25 does not start, and the nodes have room."
  g_each <<'CMD'
kubectl get jobset -n g-s25
kubectl get pods -n g-s25
kubectl get workloads.kueue.x-k8s.io -n g-s25
CMD
}

s25_check() {
  g_check 'the ClusterQueue has cpu quota for the whole gang' s25_quota_ok
  g_check 'the Workload was admitted' s25_admitted
  g_check 'the JobSet completed' s25_completed
  g_check_result
}

s25_reset() {
  s25_set_quota 4
  kubectl -n g-s25 delete jobset --all --ignore-not-found --wait=true --timeout=120s
  kubectl -n g-s25 delete workloads.kueue.x-k8s.io --all --ignore-not-found --timeout=60s
  kubectl -n g-s25 delete jobs,pods --all --ignore-not-found --now --timeout=60s
  g_wait 120 s25_queue_active
}

# --- scenario 26: a claim whose CEL selector matches no device ---------------------------

s26_template_yaml() {  # NAME EXPRESSION
  cat <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: $1, namespace: g-s26}
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.example.com
            selectors:
              - cel:
                  expression: $2
YAML
}
s26_slices() { [ "$(kubectl get resourceslices -o jsonpath='{range .items[*].spec.devices[*]}{.name}{"\n"}{end}' 2>/dev/null | grep -c .)" -ge 2 ]; }
s26_unschedulable() { [ "$(kubectl -n g-s26 get pod dra-pod -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}' 2>/dev/null)" = Unschedulable ]; }
s26_event() { [ -n "$(kubectl -n g-s26 get events --field-selector reason=FailedScheduling -o name 2>/dev/null)" ]; }
s26_scheduled() { [ -n "$(kubectl -n g-s26 get pods -o jsonpath='{.items[*].spec.nodeName}' 2>/dev/null)" ]; }
s26_ready_now() { kubectl -n g-s26 get pods -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -q True; }
s26_pod_ready() { s26_scheduled && g_wait 90 s26_ready_now; }
s26_claim_now() { kubectl -n g-s26 get resourceclaim -o jsonpath='{range .items[*]}{.status.allocation.devices.results[0].device}{"|"}{.status.reservedFor[0].name}{"\n"}{end}' | grep -q '^[^|][^|]*|[^|]'; }
s26_claim_ok() { s26_scheduled && g_wait 30 s26_claim_now; }

s26_prep() {
  g_ns 26 >/dev/null || return 1
  g_ns_hostpath g-s26-driver 12.11 >/dev/null || return 1
  kubectl label ns g-s26-driver pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null || return 1
  g_helm upgrade --install dra-example-driver "$GPU_A_DRA_CHART" -n g-s26-driver \
    --set image.tag="$GPU_A_DRA_TAG" --set kubeletPlugin.numDevices=2 \
    --set kubeletPlugin.containers.plugin.securityContext.privileged=false \
    --set kubeletPlugin.containers.plugin.securityContext.allowPrivilegeEscalation=false \
    --set 'kubeletPlugin.containers.plugin.securityContext.capabilities.drop={ALL}' \
    --set kubeletPlugin.podSecurityContext.seccompProfile.type=RuntimeDefault \
    --wait --timeout 300s || return 1
  kubectl -n g-s26-driver rollout status ds/dra-example-driver-kubeletplugin --timeout=300s || return 1
  g_wait 120 s26_slices || return 1
}

s26_inject() {
  kubectl -n g-s26 delete events --all >/dev/null 2>&1
  s26_template_yaml big-gpu "\"device.capacity['gpu.example.com'].memory.compareTo(quantity('100Gi')) >= 0\"" | g_apply 26 || return 1
  GPU_A_CLAIM=big-gpu gpu_a_pod g-s26 dra-pod | g_apply 26 || return 1
  g_wait 90 s26_unschedulable || return 1
  g_wait 60 s26_event || return 1
  sleep 3
}

s26_symptom() {
  g_say "A Pod in g-s26 stays Pending."
  g_each <<'CMD'
kubectl get pods -n g-s26
kubectl get events -n g-s26 --field-selector reason=FailedScheduling -o custom-columns=REASON:.reason,MESSAGE:.message
kubectl get resourceclaim -n g-s26
CMD
}

s26_check() {
  g_check 'a Pod in g-s26 is scheduled' g_wait 20 s26_scheduled
  g_check 'the Pod is Ready' s26_pod_ready
  g_check 'its claim is allocated and reserved' s26_claim_ok
  g_check_result
}

s26_reset() {
  kubectl -n g-s26 delete pod --all --ignore-not-found --now --timeout=90s
  kubectl -n g-s26 delete resourceclaimtemplate --all --ignore-not-found --timeout=60s
  kubectl -n g-s26 delete resourceclaim --all --ignore-not-found --timeout=60s
  kubectl -n g-s26 delete events --all >/dev/null 2>&1
  g_wait 60 s26_slices
}

# --- scenario 27: the device plugin is gone and a Pod is bound to the node ----------------

readonly GPU_A_PLUGIN_COUNT=4

# s27_plugin_yaml: the fake plugin's DaemonSet, as 12.11 step 4 applies it.
s27_plugin_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: fake-gpu, namespace: g-s27-plugin}
spec:
  selector:
    matchLabels: {app: fake-gpu}
  template:
    metadata:
      labels: {app: fake-gpu}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsUser: 0
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: plugin
          image: $GPU_A_PLUGIN_IMAGE
          imagePullPolicy: Never
          args: [plugin, -resource=example.com/gpu, -count=$GPU_A_PLUGIN_COUNT]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: device-plugins, mountPath: /var/lib/kubelet/device-plugins}
      volumes:
        - name: device-plugins
          hostPath: {path: /var/lib/kubelet/device-plugins, type: Directory}
YAML
}
s27_alloc_is() { [ "$(gpu_a_worker_alloc 'example\.com/gpu')" = "$1" ]; }
s27_ds_ready() { [ "$(kubectl -n g-s27-plugin get ds fake-gpu -o jsonpath='{.status.numberReady}' 2>/dev/null)" -ge 1 ] 2>/dev/null; }
s27_pod_failed() { [ "$(kubectl -n g-s27 get pod gpu-pod -o jsonpath='{.status.phase}' 2>/dev/null)" = Failed ]; }
s27_gpu_pod_running() { kubectl -n g-s27 get pods -o jsonpath='{range .items[*]}{.status.phase}{" "}{.spec.containers[0].resources.limits.example\.com/gpu}{"\n"}{end}' | grep -q '^Running [1-9]'; }
s27_none_failed() { [ -z "$(kubectl -n g-s27 get pods --field-selector status.phase=Failed -o name 2>/dev/null)" ]; }
s27_allocatable() { s27_ds_ready && g_wait 90 s27_alloc_is "$GPU_A_PLUGIN_COUNT"; }
s27_running() { s27_ds_ready && g_wait 60 s27_gpu_pod_running; }

s27_prep() {
  g_ns 27 >/dev/null || return 1
  g_ns_hostpath g-s27-plugin 12.11 >/dev/null || return 1
  kubectl label ns g-s27-plugin pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null || return 1
  docker build -q -t "$GPU_A_PLUGIN_IMAGE" "$GPU_A_PLUGIN_SRC" >/dev/null || return 1
  kind load docker-image "$GPU_A_PLUGIN_IMAGE" --name "$G_CLUSTER" || return 1
  mkdir -p "$G_HOME/work/27" || return 1
  # The manifest is kept, with its labels, so that the reader can apply it again.
  s27_plugin_yaml | kubectl label --local -f - -o yaml --overwrite gauntlet.example/scenario=27 gauntlet.example/prep=true > "$G_HOME/work/27/fake-gpu.yaml" || return 1
  kubectl apply -f "$G_HOME/work/27/fake-gpu.yaml" || return 1
  kubectl -n g-s27-plugin rollout status ds/fake-gpu --timeout=180s || return 1
  g_wait 120 s27_alloc_is "$GPU_A_PLUGIN_COUNT" || return 1
}

s27_teardown() { docker rmi "$GPU_A_PLUGIN_IMAGE" >/dev/null 2>&1; return 0; }
# Also run when setup stopped inside the prep of 27, which leaves the image behind but no "prepped" line.
teardown_gpu() { s27_teardown; }

s27_inject() {
  kubectl -n g-s27-plugin delete daemonset fake-gpu --wait=true --timeout=90s || return 1
  g_wait 120 s27_alloc_is 0 || return 1
  GPU_A_NODE="$G_NODE_WK" GPU_A_LIM='example.com/gpu: 1' gpu_a_pod g-s27 gpu-pod | g_apply 27 || return 1
  g_wait 90 s27_pod_failed
}

s27_symptom() {
  g_say "A GPU Pod pinned to the worker in g-s27 ends in an error."
  g_each <<'CMD'
kubectl get pods -n g-s27
kubectl get pod gpu-pod -n g-s27 -o jsonpath='{.status.phase}{" "}{.status.reason}{"\n"}{.status.message}{"\n"}'
kubectl get node pg-gauntlet-worker -o jsonpath='example.com/gpu capacity {.status.capacity.example\.com/gpu}, allocatable {.status.allocatable.example\.com/gpu}{"\n"}'
CMD
}

s27_check() {
  g_check "the worker's allocatable example.com/gpu is back to the plugin's device count" s27_allocatable
  g_check 'a GPU Pod is Running in g-s27' s27_running
  g_check 'no Failed Pod is left in g-s27' s27_none_failed
  g_check_result
}

s27_reset() {
  kubectl apply -f "$G_HOME/work/27/fake-gpu.yaml" || return 1
  kubectl -n g-s27 delete pod --all --ignore-not-found --now --timeout=90s
  kubectl -n g-s27-plugin rollout status ds/fake-gpu --timeout=180s || return 1
  g_wait 120 s27_alloc_is "$GPU_A_PLUGIN_COUNT"
}

# --- scenario 28: a fatal Xid in the fake kernel log cordons the GPU node --------------------

readonly GPU_A_XID_LOG=/var/log/gpu-fake/kern.log

# s28_npd_yaml: the node-problem-detector of 12.12 step 12, with the Xid log monitor.
s28_npd_yaml() {
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: node-problem-detector, namespace: g-s28-npd}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: g-s28-npd}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: system:node-problem-detector}
subjects:
  - {kind: ServiceAccount, name: node-problem-detector, namespace: g-s28-npd}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: gpu-xid-monitor, namespace: g-s28-npd}
data:
  gpu-xid-monitor.json: |
    {
      "plugin": "filelog",
      "pluginConfig": {
        "timestamp": "^.{15}",
        "message": "kernel: \\\\[.*\\\\] (.*)",
        "timestampFormat": "Jan _2 15:04:05"
      },
      "logPath": "$GPU_A_XID_LOG",
      "lookback": "5m",
      "bufferSize": 10,
      "source": "gpu-xid-monitor",
      "conditions": [
        {"type": "GPUFatalXid", "reason": "NoFatalXid", "message": "no fatal Xid in the kernel log"}
      ],
      "rules": [
        {"type": "temporary", "reason": "GPUApplicationXid", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (13|31|43),.*"},
        {"type": "temporary", "reason": "GPUContainedMemoryXid", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 94,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGPUOffBus", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 79,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidMemoryError", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (48|95),.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidRowRemapFailure", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): 64,.*"},
        {"type": "permanent", "condition": "GPUFatalXid", "reason": "XidGSPError", "pattern": "NVRM: Xid \\\\((PCI:)?[0-9a-fA-F:.]+\\\\): (119|120),.*"}
      ]
    }
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: node-problem-detector, namespace: g-s28-npd}
spec:
  selector:
    matchLabels: {app: node-problem-detector}
  template:
    metadata:
      labels: {app: node-problem-detector}
    spec:
      serviceAccountName: node-problem-detector
      automountServiceAccountToken: true
      nodeSelector: {nvidia.com/gpu.present: "true"}
      tolerations:
        - {key: gpu.example.com/unhealthy, operator: Exists, effect: NoSchedule}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: node-problem-detector
          image: $GPU_A_NPD_IMAGE
          args: ["--logtostderr", "--config.system-log-monitor=/custom/gpu-xid-monitor.json"]
          env:
            - name: NODE_NAME
              valueFrom: {fieldRef: {fieldPath: spec.nodeName}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 96Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: monitor, mountPath: /custom, readOnly: true}
            - {name: gpulog, mountPath: /var/log/gpu-fake, readOnly: true}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: monitor
          configMap: {name: gpu-xid-monitor}
        - name: gpulog
          hostPath: {path: /var/log/gpu-fake, type: Directory}
YAML
}

# s28_remediator_yaml: the permissions of the remediation stand-in (12.12 step 17).
s28_remediator_yaml() {
  cat <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: remediator, namespace: g-s28}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: g-s28-remediator}
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, patch]}
  - {apiGroups: [""], resources: [pods], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [apps], resources: [daemonsets], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: g-s28-remediator}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: g-s28-remediator}
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: g-s28}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: remediator-tickets, namespace: g-s28}
rules:
  - {apiGroups: [""], resources: [configmaps], verbs: [create, get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: remediator-tickets, namespace: g-s28}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: remediator-tickets}
subjects:
  - {kind: ServiceAccount, name: remediator, namespace: g-s28}
YAML
}

# s28_trainer_yaml: two Pods that each ask for one of the worker's two fake GPUs.
s28_trainer_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: trainer, namespace: g-s28}
spec:
  replicas: 2
  selector: {matchLabels: {app: trainer}}
  template:
    metadata:
      labels: {app: trainer}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi, nvidia.com/gpu: 1}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
}

s28_cond_status() { kubectl get node "$G_NODE_WK" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].status}' 2>/dev/null; }
s28_cond_is() { [ "$(s28_cond_status)" = "$1" ]; }
s28_npd_ready() { [ "$(kubectl -n g-s28-npd get ds node-problem-detector -o jsonpath='{.status.numberReady}' 2>/dev/null)" = 1 ]; }
s28_trainers_running() { [ "$(kubectl -n g-s28 get pods -l app=trainer --no-headers 2>/dev/null | grep -c ' Running ')" = 2 ]; }
s28_trainers_pending() { [ "$(kubectl -n g-s28 get pods -l app=trainer --no-headers 2>/dev/null | grep -c ' Pending ')" = 2 ]; }
s28_event() { [ -n "$(kubectl -n g-s28 get events --field-selector reason=FailedScheduling -o name 2>/dev/null)" ]; }
s28_tainted() { kubectl get node "$G_NODE_WK" -o jsonpath='{.spec.taints[*].key}' | grep -q 'gpu.example.com/unhealthy'; }
s28_cordoned() { [ "$(kubectl get node "$G_NODE_WK" -o jsonpath='{.spec.unschedulable}')" = true ]; }
s28_not_tainted() { ! s28_tainted; }
s28_schedulable() { ! s28_cordoned; }
s28_log_empty() { [ "$(docker exec "$G_NODE_WK" sh -c "wc -c < $GPU_A_XID_LOG" 2>/dev/null | tr -d ' ')" = 0 ]; }
# The condition lives in the NPD process: it reads False only after NPD has looked at an emptied log again.
s28_condition_clear() { s28_log_empty && g_wait 90 s28_cond_is False; }
s28_open_trainers() { s28_not_tainted && s28_schedulable && g_wait 90 s28_trainers_running; }
s28_xid() { printf '%s gpu-worker kernel: [ 4242.123456] %s\n' "$(date -u '+%b %e %H:%M:%S')" "$1" | docker exec -i "$G_NODE_WK" sh -c "cat >> $GPU_A_XID_LOG"; }

s28_prep() {
  g_ns 28 >/dev/null || return 1
  g_ns_hostpath g-s28-npd 12.12 >/dev/null || return 1
  kubectl label ns g-s28-npd pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null || return 1
  docker exec "$G_NODE_WK" sh -c "mkdir -p /var/log/gpu-fake && : > $GPU_A_XID_LOG && chmod 755 /var/log/gpu-fake && chmod 644 $GPU_A_XID_LOG" || return 1
  # The worker advertises two GPUs it does not have (a status patch, as 12.12 step 7 does).
  kubectl patch node "$G_NODE_WK" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' >/dev/null || return 1
  kubectl label node "$G_NODE_WK" nvidia.com/gpu.present=true --overwrite >/dev/null || return 1
  g_wait 90 s28_alloc_two || return 1
  s28_npd_yaml | g_apply 28 >/dev/null || return 1
  s28_remediator_yaml | g_apply 28 >/dev/null || return 1
  s28_trainer_yaml | g_apply 28 >/dev/null || return 1
  mkdir -p "$G_HOME/work/28" || return 1
  cat > "$G_HOME/work/28/remediate.sh" <<'SH'
#!/usr/bin/env bash
# STAND-IN for a remediation controller (Node Health Check, a Cluster API
# MachineHealthCheck or your own operator): one pass of the loop for one node.
# The environment names the identity it runs as (AS) and the ticket namespace (GPU).
NODE=$1; K="kubectl --as=$AS"
state=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].status}')
[ "$state" = True ] || { echo "$NODE: GPUFatalXid is $state; nothing to do"; exit 0; }
reason=$($K get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="GPUFatalXid")].reason}')
echo "$NODE: GPUFatalXid is True ($reason)"
$K taint node "$NODE" "gpu.example.com/unhealthy=$reason:NoSchedule" --overwrite
$K drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=120s
case "$reason" in
  XidGPUOffBus)       action="GPU fell off the bus: replace or reset, then uncordon" ;;
  XidMemoryError)     action="GPU memory error: follow the Xid catalog (usually a GPU reset), then uncordon" ;;
  XidRowRemapFailure) action="row remap failed: reset the GPU and contact support, then uncordon" ;;
  XidGSPError)        action="GSP error: reset the GPU as the Xid catalog says, then uncordon" ;;
  *)                  action="read the Xid catalog entry for this reason, repair or reset, then uncordon" ;;
esac
$K -n "$GPU" create configmap "ticket-$NODE" --from-literal=node="$NODE" --from-literal=reason="$reason" --from-literal=action="$action"
SH
  kubectl -n g-s28-npd rollout status ds/node-problem-detector --timeout=420s || return 1
  kubectl -n g-s28 rollout status deployment/trainer --timeout=180s || return 1
  g_wait 120 s28_cond_is False || return 1
}
s28_alloc_two() { [ "$(gpu_a_worker_alloc 'nvidia\.com/gpu')" = 2 ]; }

s28_inject() {
  s28_xid "NVRM: Xid (PCI:0000:86:00): 79, pid='<unknown>', name=<unknown>, GPU has fallen off the bus." || return 1
  g_wait 90 s28_cond_is True || return 1
  AS="system:serviceaccount:g-s28:remediator" GPU=g-s28 bash "$G_HOME/work/28/remediate.sh" "$G_NODE_WK" || return 1
  g_wait 120 s28_trainers_pending || return 1
  g_wait 60 s28_event || return 1
  sleep 3
}

s28_symptom() {
  g_say "The GPU trainer Pods in g-s28 are Pending, and the GPU node reads Ready."
  g_each <<'CMD'
kubectl get pods -n g-s28
kubectl get events -n g-s28 --field-selector reason=FailedScheduling -o custom-columns=MESSAGE:.message --no-headers | sort -u | head -n 1 | cut -c1-230
kubectl get nodes
CMD
}

s28_check() {
  g_check 'the GPUFatalXid condition is False' s28_condition_clear
  g_check 'the worker has no gpu.example.com/unhealthy taint' s28_not_tainted
  g_check 'the worker is schedulable' s28_schedulable
  g_check 'both trainer Pods are Running' s28_open_trainers
  g_check_result
}

s28_reset() {
  docker exec "$G_NODE_WK" sh -c ": > $GPU_A_XID_LOG"
  # Only a condition that still reads True needs the NPD restart that rebuilds it from the emptied log.
  if ! s28_cond_is False; then
    kubectl -n g-s28-npd delete pod -l app=node-problem-detector --wait=true --timeout=90s
    kubectl -n g-s28-npd rollout status ds/node-problem-detector --timeout=180s
  fi
  g_wait 120 s28_cond_is False
  kubectl taint node "$G_NODE_WK" gpu.example.com/unhealthy- >/dev/null 2>&1
  kubectl uncordon "$G_NODE_WK"
  kubectl -n g-s28 delete configmap "ticket-$G_NODE_WK" --ignore-not-found
  kubectl -n g-s28 rollout status deployment/trainer --timeout=180s
}
