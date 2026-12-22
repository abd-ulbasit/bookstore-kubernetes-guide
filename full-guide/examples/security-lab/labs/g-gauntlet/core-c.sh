# Appendix G gauntlet, recording pack core-c: API objects, admission,
# autoscaling and metrics. Six scenarios of the core pack. Sourced by
# g-gauntlet.sh; it defines functions and registrations only.
#
#   16  pvc-pending-wrong-class        15 min  A claim and its Pod stay Pending
#   17  ns-terminating-apiservice      15 min  A namespace delete never finishes
#   18  cr-finalizer-no-controller     15 min  A second namespace delete never finishes
#   19  webhook-fail-down              15 min  Every new Pod in a namespace is refused
#   20  hpa-scalingactive-false        30 min  An autoscaler that does not scale
#   21  sample-limit-scrape-dropped    25 min  A scrape target that goes down after a release
#
# Chapters they rest on: 03.06 (Pending claims) and 03.04 (StorageClass) for 16;
# 08.05 section 12 (an unavailable APIService holds namespace deletion) for 17;
# 08.05 section 11 and 11.02 (a finalizer whose controller is gone) for 18; 11.01
# and 05.07 (a webhook with failurePolicy Fail whose backend is down) for 19;
# 06.04 step 0 and 06.01 step 1 (metrics-server on kind, and the kubelet's
# serving certificates) for 20; 06.08 steps 5, 10 and 11 (sample_limit) for 21.
#
# What this file creates.
#  Namespaces made by prep (they stay): g-s16, g-s17, g-s20, g-s20-metrics and
#  g-s21, restricted, each with the ServiceAccount "app" and, except
#  g-s20-metrics, the default-deny NetworkPolicy plus the allows of g_ns.
#  g-s20-metrics is the one network-open namespace: it has no NetworkPolicy,
#  because metrics-server must reach every kubelet and the API server must
#  reach it, and 06.01 step 1 installs it into a namespace of its own with no
#  policy. It still enforces restricted.
#  There is no privileged namespace.
#  Made by prep, kept: a Deployment (web) in g-s20; in g-s21 a stand-in catalog
#  Deployment and Service, a Prometheus v3.16.0 StatefulSet and Service with
#  two ConfigMaps (a trimmed copy of 06.08 step 5, no operator); the chart of
#  metrics-server 3.14.0 under $G_HOME/work/20, checked against its pin and the
#  digest the chart repository's index publishes (a mismatch fails the prep);
#  copies of the kubelet config on both nodes under /root/g-saved/20/.
#  Made by an inject and removed by its reset: 16 a claim and a Pod, and the
#  StorageClass a reader may add; 17 an APIService (ghost.example.com, a name
#  from 08.05) and a namespace g-s17-victim; 18 a CustomResourceDefinition
#  (widgets.gauntlet.example), a Widget and a namespace g-s18; 19 a
#  ValidatingWebhookConfiguration and a Deployment in g-s19 (g-s19 itself is
#  made at inject, because the scenario's fault is its content); 20 a Helm
#  release of metrics-server in g-s20-metrics, an HPA, and the kubelet
#  configuration and serving certificate requests the fix changes; 21 an
#  environment variable on the catalog, and the Prometheus ConfigMap if a
#  reader changes it.
#
# Baseline (docs/security-first-authoring.md section 1). Every Pod this file
# applies is non-root, has a read-only root, drops every capability, uses the
# RuntimeDefault seccomp profile, mounts no token, sets requests and a memory
# limit, has an emptyDir on /tmp and runs as the ServiceAccount app, with two
# exceptions that are not the scenario's fault: the metrics-server Pod is the
# chart's own, which sets those fields itself, mounts its token because it calls
# the API server (06.01 step 1), and gets a memory limit from the values file;
# Prometheus mounts no token and has no API access (its target is static).
# The settings that are each scenario's fault: 16 a claim naming a class that
# does not exist; 17 an APIService with insecureSkipTLSVerify (lab only, as
# 08.05 says) and no backend; 18 a finalizer key with no controller; 19 a
# webhook with failurePolicy Fail and no backend; 20 kubelet serving
# certificates with no IP address (kind's default; the fix is the CSR flow, and
# no insecure flag is ever set); 21 an unbounded label with sample_limit 500.
# Third-party images are pinned by digest; the metrics-server chart by SHA-256.
# Scenario 21 needs jq on the host.

readonly CORE_C_MS_CHART=3.14.0
readonly CORE_C_MS_CHART_SHA256=c2ca1185c01e6e7f53dd1b7d131f0c9b3fa50e003ed068b784563a1b5a3422a1
readonly CORE_C_MS_CHART_URL=https://github.com/kubernetes-sigs/metrics-server/releases/download/metrics-server-helm-chart-3.14.0/metrics-server-3.14.0.tgz
readonly CORE_C_MS_INDEX_URL=https://kubernetes-sigs.github.io/metrics-server/index.yaml
# registry.k8s.io/metrics-server/metrics-server:v0.9.0, as 06.04's lab pins it
readonly CORE_C_MS_TAG='v0.9.0@sha256:d9862115e7c7881280d3d75ca26bda8ffc0fc213315979575bf23ce9826205c0'
readonly CORE_C_MS_IMAGE="registry.k8s.io/metrics-server/metrics-server:$CORE_C_MS_TAG"
# quay.io/prometheus/prometheus:v3.16.0 and python:3.14-alpine, as 06.08 pins them
readonly CORE_C_PROM_IMAGE=quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
readonly CORE_C_PY_IMAGE=python@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86
readonly CORE_C_KUBELET_CFG=/var/lib/kubelet/config.yaml

g_register 16 core pvc-pending-wrong-class 15 "A claim and its Pod stay Pending"
g_register 17 core ns-terminating-apiservice 15 "A namespace delete never finishes"
g_register 18 core cr-finalizer-no-controller 15 "A second namespace delete never finishes"
g_register 19 core webhook-fail-down 15 "Every new Pod in a namespace is refused"
g_register 20 core hpa-scalingactive-false 30 "An autoscaler that does not scale"
g_register 21 core sample-limit-scrape-dropped 25 "A scrape target that goes down after a release"

# core_c_pod_security INDENT: the Pod-level baseline lines, indented by INDENT spaces
# (2 for a Pod's spec, 6 for a Deployment's pod template).
core_c_pod_security() {
  sed "s/^/$(printf '%*s' "$1" '')/" <<'YAML'
serviceAccountName: app
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: 65534
  runAsGroup: 65534
  seccompProfile: {type: RuntimeDefault}
YAML
}

# core_c_container_security: the container-level baseline, at the indent of a container field.
core_c_container_security() {
  cat <<'YAML'
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
YAML
}

# =============================================================================
# 16: a claim that names a StorageClass that does not exist
# =============================================================================

s16_class_there() {
  local sc
  sc=$(kubectl -n g-s16 get pvc data -o jsonpath='{.spec.storageClassName}' 2>/dev/null) && [ -n "$sc" ] && kubectl get storageclass "$sc"
}
s16_bound_now() { [ "$(kubectl -n g-s16 get pvc data -o jsonpath='{.status.phase}' 2>/dev/null)" = Bound ]; }
s16_ready_now() { [ "$(kubectl -n g-s16 get pod app -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
# Wait only when the class the claim names exists; fail at once while it does not.
s16_bound() { s16_class_there && g_wait 90 s16_bound_now; }
s16_ready() { s16_class_there && g_wait 90 s16_ready_now; }
s16_provision_failed() { kubectl -n g-s16 get events --field-selector reason=ProvisioningFailed -o jsonpath='{.items[*].message}' | grep -q 'fast-ssd'; }
s16_no_volume() { ! kubectl get pv -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}{"\n"}{end}' | grep -qx g-s16; }

s16_prep() { g_ns 16 >/dev/null; }

s16_inject() {
  kubectl -n g-s16 delete events --all >/dev/null 2>&1
  {
    cat <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data, namespace: g-s16}
spec:
  storageClassName: fast-ssd
  accessModes: ["ReadWriteOnce"]
  resources:
    requests: {storage: 64Mi}
---
apiVersion: v1
kind: Pod
metadata: {name: app, namespace: g-s16, labels: {app: app}}
spec:
YAML
    core_c_pod_security 2
    cat <<YAML
  containers:
    - name: app
      image: $G_BUSYBOX
      command: ["sleep", "3600"]
YAML
    cat <<'YAML'
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 8Mi}
        limits: {memory: 16Mi}
      volumeMounts:
        - {name: data, mountPath: /data}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: data, persistentVolumeClaim: {claimName: data}}
    - {name: tmp, emptyDir: {}}
YAML
  } | g_apply 16 >/dev/null || return 1
  g_wait 90 s16_provision_failed
}

s16_symptom() {
  g_say "A Pod in the namespace g-s16 is Pending, and so is the claim it mounts."
  g_each <<'CMD'
kubectl get pod app -n g-s16
kubectl get pvc data -n g-s16
kubectl describe pvc data -n g-s16 | sed -n '/^Events:/,$p'
CMD
}

s16_check() {
  g_check 'the claim data is Bound' s16_bound
  g_check 'the Pod app is Ready' s16_ready
  g_check_result
}

s16_reset() {
  kubectl -n g-s16 delete pod app --ignore-not-found --now --timeout=90s
  kubectl -n g-s16 delete pvc data --ignore-not-found --timeout=90s
  # The volume goes with the claim; a volume left behind is removed here.
  g_wait 90 s16_no_volume || kubectl get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="g-s16")]}{.metadata.name}{"\n"}{end}' | while read -r pv; do kubectl delete pv "$pv" --wait=false; done
  # A reader's fix may have added the class; it is not labelled, so it is removed by name.
  kubectl delete storageclass fast-ssd --ignore-not-found
  kubectl -n g-s16 delete events --all >/dev/null 2>&1
  return 0
}

# =============================================================================
# 17: a namespace held Terminating by an unavailable APIService
# =============================================================================

s17_apiservice_gone() { ! kubectl get apiservice v1alpha1.ghost.example.com >/dev/null 2>&1; }
s17_apiservice_down() { [ "$(kubectl get apiservice v1alpha1.ghost.example.com -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" = False ]; }
s17_victim_gone() { ! kubectl get namespace g-s17-victim >/dev/null 2>&1; }
s17_discovery_failure() {
  [ "$(kubectl get namespace g-s17-victim -o jsonpath='{.status.phase}' 2>/dev/null)" = Terminating ] \
    && [ "$(kubectl get namespace g-s17-victim -o jsonpath='{.status.conditions[?(@.type=="NamespaceDeletionDiscoveryFailure")].status}' 2>/dev/null)" = True ]
}
# The namespace is gone, waiting for it only when the registration is gone; at once otherwise.
s17_ns_gone() { s17_apiservice_gone && g_wait 120 s17_victim_gone; }

s17_prep() { g_ns 17 >/dev/null; }

s17_inject() {
  g_apply 17 >/dev/null <<'YAML' || return 1
apiVersion: v1
kind: Namespace
metadata:
  name: g-s17-victim
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: plain, namespace: g-s17-victim}
data: {note: "no finalizer"}
YAML
  # A group whose backing Service is not there. insecureSkipTLSVerify is for the lab only.
  g_apply 17 >/dev/null <<'YAML' || return 1
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata: {name: v1alpha1.ghost.example.com}
spec:
  group: ghost.example.com
  version: v1alpha1
  groupPriorityMinimum: 1000
  versionPriority: 15
  insecureSkipTLSVerify: true
  service: {namespace: g-s17, name: ghost-api, port: 443}
YAML
  g_wait 60 s17_apiservice_down || return 1
  kubectl delete namespace g-s17-victim --wait=false || return 1
  g_wait 120 s17_discovery_failure
}

s17_symptom() {
  g_say "kubectl delete namespace g-s17-victim was run. The namespace is still there."
  g_each <<'CMD'
kubectl get namespace g-s17-victim
kubectl get namespace g-s17-victim -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {.reason}: {.message}{"\n"}{end}' | cut -c1-230
kubectl get apiservice | grep -E 'NAME|False'
CMD
}

s17_check() {
  g_check 'the APIService of the missing backend is gone' s17_apiservice_gone
  g_check 'the namespace g-s17-victim is gone' s17_ns_gone
  g_check_result
}

s17_reset() {
  # The registration first: while it exists, discovery fails for the whole cluster.
  kubectl delete apiservice v1alpha1.ghost.example.com --ignore-not-found
  kubectl delete namespace g-s17-victim --ignore-not-found --wait=false
  g_wait 150 s17_victim_gone
}

# =============================================================================
# 18: a custom resource whose finalizer has no controller
# =============================================================================

s18_ns_exists() { kubectl get namespace g-s18 >/dev/null 2>&1; }
s18_ns_gone_now() { ! s18_ns_exists; }
s18_finalizer_left() { [ -n "$(kubectl -n g-s18 get widgets.gauntlet.example w1 -o jsonpath='{.metadata.finalizers}' 2>/dev/null)" ]; }
s18_terminating() { [ "$(kubectl get namespace g-s18 -o jsonpath='{.status.phase}' 2>/dev/null)" = Terminating ] && [ "$(kubectl get namespace g-s18 -o jsonpath='{.status.conditions[?(@.type=="NamespaceFinalizersRemaining")].status}' 2>/dev/null)" = True ]; }
# The namespace is gone, waiting for it only once the Widget's finalizer is cleared; at once otherwise.
s18_ns_gone() { if s18_ns_exists && s18_finalizer_left; then return 1; fi; g_wait 120 s18_ns_gone_now; }
s18_no_widgets() { local out; out=$(kubectl get widgets.gauntlet.example -A -o name 2>/dev/null) && [ -z "$out" ]; }

s18_widget_yaml() {
  cat <<'YAML'
apiVersion: gauntlet.example/v1
kind: Widget
metadata: {name: w1, namespace: g-s18, finalizers: ["gauntlet.example/cleanup"]}
spec: {size: 1}
YAML
}
s18_make_widget() { s18_widget_yaml | g_apply 18; }

s18_prep() { :; }

s18_inject() {
  g_apply 18 >/dev/null <<'YAML' || return 1
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.gauntlet.example}
spec:
  group: gauntlet.example
  names: {kind: Widget, plural: widgets, singular: widget}
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}
YAML
  kubectl wait --for=condition=Established crd/widgets.gauntlet.example --timeout=60s || return 1
  g_apply 18 >/dev/null <<'YAML' || return 1
apiVersion: v1
kind: Namespace
metadata:
  name: g-s18
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
YAML
  # The first apply of a Widget can race the CRD's registration in discovery, so it is retried.
  g_wait 60 s18_make_widget || return 1
  kubectl delete namespace g-s18 --wait=false || return 1
  g_wait 120 s18_terminating
}

s18_symptom() {
  g_say "kubectl delete ns g-s18 was run. The namespace is still there."
  g_each <<'CMD'
kubectl get namespace g-s18
kubectl get namespace g-s18 -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {.reason}: {.message}{"\n"}{end}'
kubectl get widget w1 -n g-s18 -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}{"\n"}'
CMD
}

s18_check() {
  g_check 'the namespace g-s18 is gone' s18_ns_gone
  g_check 'no Widget is left in any namespace' s18_no_widgets
  g_check_result
}

s18_reset() {
  # Clear the finalizer on every Widget this scenario made, then remove the namespace and the CRD.
  kubectl get widgets.gauntlet.example -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null | while read -r ns name; do
    [ -n "$name" ] && kubectl -n "$ns" patch widgets.gauntlet.example "$name" --type=merge -p '{"metadata":{"finalizers":null}}'
  done
  kubectl delete namespace g-s18 --ignore-not-found --wait=false
  g_wait 120 s18_ns_gone_now
  kubectl delete crd widgets.gauntlet.example --ignore-not-found --timeout=120s
  return 0
}

# =============================================================================
# 19: a webhook with failurePolicy Fail and no backend
# =============================================================================

s19_events_show_refusal() { kubectl -n g-s19 get events --field-selector reason=FailedCreate -o jsonpath='{.items[*].message}' | grep -q 'failed calling webhook'; }
s19_pod_created() { g_probe g-s19 check-probe "$G_BUSYBOX" true; }
s19_policy_not_fail() {
  local p
  p=$(kubectl get validatingwebhookconfiguration g-s19-webhook -o jsonpath='{.webhooks[*].failurePolicy}' 2>&1)
  case "$p" in *NotFound*) return 0 ;; *Fail*) return 1 ;; *) return 0 ;; esac
}

s19_prep() { g_ns 19 >/dev/null; }

s19_inject() {
  kubectl -n g-s19 delete events --all >/dev/null 2>&1
  # Scoped to g-s19 by its namespaceSelector, as 11.01 teaches, so kube-system and the harness are never matched.
  g_apply 19 >/dev/null <<'YAML' || return 1
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: g-s19-webhook}
webhooks:
  - name: vpod.gauntlet.example
    admissionReviewVersions: ["v1"]
    sideEffects: None
    failurePolicy: Fail
    timeoutSeconds: 5
    matchPolicy: Equivalent
    namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: g-s19}}
    rules:
      - {apiGroups: [""], apiVersions: ["v1"], operations: ["CREATE"], resources: ["pods"], scope: "Namespaced"}
    clientConfig:
      service: {namespace: g-s19, name: g-s19-webhook, path: /validate-pod, port: 443}
YAML
  {
    cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s19}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
YAML
    core_c_pod_security 6
    cat <<YAML
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sleep", "3600"]
YAML
    core_c_container_security
    cat <<'YAML'
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  } | g_apply 19 >/dev/null || return 1
  g_wait 90 s19_events_show_refusal
}

s19_symptom() {
  g_say "A new Deployment in the namespace g-s19 has no Pods."
  g_each <<'CMD'
kubectl get deployment web -n g-s19
kubectl get pods -n g-s19
kubectl get events -n g-s19 --field-selector reason=FailedCreate
CMD
}

s19_check() {
  g_check 'a probe Pod can be created in g-s19' s19_pod_created
  g_check 'the webhook configuration no longer has failurePolicy Fail' s19_policy_not_fail
  g_check_result
}

s19_reset() {
  # The configuration first, so that nothing in g-s19 is refused while the rest is removed.
  kubectl delete validatingwebhookconfiguration g-s19-webhook --ignore-not-found
  kubectl -n g-s19 delete deployment web --ignore-not-found --timeout=90s
  kubectl -n g-s19 wait --for=delete pod -l app=web --timeout=90s
  kubectl -n g-s19 delete events --all >/dev/null 2>&1
  return 0
}

# =============================================================================
# 20: an HPA with ScalingActive False; metrics-server never becomes Ready
# =============================================================================

# core_c_chart: the metrics-server chart, downloaded once into $G_HOME/work/20 and kept only if its
# SHA-256 equals the pin and the digest the chart repository's index publishes. Returns 1 otherwise.
core_c_chart() {
  local dir="$G_HOME/work/20" f pub
  f="$dir/metrics-server-$CORE_C_MS_CHART.tgz"
  mkdir -p "$dir" || return 1
  if [ -f "$f" ] && [ "$(g_sha256 "$f")" = "$CORE_C_MS_CHART_SHA256" ]; then return 0; fi
  rm -f "$f" "$f.part"
  curl -fsSL --retry 3 -o "$f.part" "$CORE_C_MS_CHART_URL" || { rm -f "$f.part"; echo "metrics-server chart: download failed"; return 1; }
  pub=$(curl -fsSL --retry 3 "$CORE_C_MS_INDEX_URL" | awk '/^  - /{blk=""} {blk=blk"\n"$0} /^    version: '"$CORE_C_MS_CHART"'$/{print blk}' | grep -m1 '^    digest: ' | awk '{print $2}')
  if [ "$(g_sha256 "$f.part")" = "$CORE_C_MS_CHART_SHA256" ] && [ "$pub" = "$CORE_C_MS_CHART_SHA256" ]; then
    mv "$f.part" "$f" && echo "metrics-server chart $CORE_C_MS_CHART: sha256 ${CORE_C_MS_CHART_SHA256:0:16}... matches the pin and the repository index"
  else
    rm -f "$f.part"; echo "metrics-server chart: CHECKSUM MISMATCH"; return 1
  fi
}

core_c_ms_values() {
  cat <<YAML
image:
  tag: "$CORE_C_MS_TAG"
commonLabels:
  gauntlet.example/scenario: "20"
resources:
  requests: {cpu: 50m, memory: 100Mi}
  limits: {memory: 200Mi}
YAML
}

s20_apiservice_up() { [ "$(kubectl get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" = True ]; }
s20_apiservice_down() { [ "$(kubectl get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" = False ]; }
s20_hpa_reason() { kubectl -n g-s20 get hpa web -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].reason}' 2>/dev/null; }
s20_scrape_logged() { kubectl -n g-s20-metrics logs deploy/metrics-server --tail=200 2>/dev/null | grep -q 'Failed to scrape'; }
s20_hpa_failed() { [ "$(s20_hpa_reason)" = FailedGetResourceMetric ]; }
s20_hpa_active() { [ "$(kubectl -n g-s20 get hpa web -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}' 2>/dev/null)" = True ]; }
s20_top_rows() { [ "$(kubectl top nodes --no-headers 2>/dev/null | grep -c .)" -ge 2 ]; }
s20_no_insecure_flag() {
  local args
  args=$(kubectl -n g-s20-metrics get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null) && [ -n "$args" ] && ! printf '%s' "$args" | grep -q insecure
}
s20_kubelet_bootstrap_on() {
  local n
  for n in cp worker; do g_nexec "$n" grep -q '^serverTLSBootstrap: true' "$CORE_C_KUBELET_CFG" || return 1; done
}
# Wait only when both kubelets are set to ask the cluster for serving certificates; at once otherwise.
s20_when_fix_in_place() { if s20_kubelet_bootstrap_on; then g_wait "$1" "${@:2}"; else "${@:2}"; fi; }
s20_apiservice_ready() { s20_when_fix_in_place 240 s20_apiservice_up; }
s20_top() { s20_when_fix_in_place 120 s20_top_rows; }
s20_hpa_ok() { s20_when_fix_in_place 150 s20_hpa_active; }

s20_prep() {
  local n
  g_ns 20 >/dev/null || return 1
  g_ns_open 20 metrics "metrics-server must reach every kubelet and be reached by the API server; 06.01 step 1 installs it into a namespace of its own with no NetworkPolicy" >/dev/null || return 1
  g_save_node 20 cp "$CORE_C_KUBELET_CFG" && g_save_node 20 worker "$CORE_C_KUBELET_CFG" || return 1
  g_helm version --short >/dev/null || return 1
  core_c_chart || return 1
  core_c_ms_values > "$G_HOME/work/20/values.yaml" || return 1
  for n in cp worker; do g_nexec "$n" crictl pull "$CORE_C_MS_IMAGE" >/dev/null 2>&1; done
  {
    cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s20}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
YAML
    core_c_pod_security 6
    cat <<YAML
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sleep", "3600"]
YAML
    core_c_container_security
    cat <<'YAML'
          resources:
            requests: {cpu: 50m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  } | g_apply 20 >/dev/null || return 1
  kubectl -n g-s20 rollout status deployment/web --timeout=120s >/dev/null
}

s20_inject() {
  # As 06.04 pins it: chart 3.14.0, the chart's own defaults, in a restricted namespace.
  g_helm install metrics-server "$G_HOME/work/20/metrics-server-$CORE_C_MS_CHART.tgz" --namespace g-s20-metrics -f "$G_HOME/work/20/values.yaml" || return 1
  g_apply 20 >/dev/null <<'YAML' || return 1
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web, namespace: g-s20}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 1
  maxReplicas: 3
  metrics:
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 50}}
YAML
  g_wait 240 s20_apiservice_down || return 1
  g_wait 240 s20_hpa_failed || return 1
  g_wait 240 s20_scrape_logged
}

s20_symptom() {
  g_say "The HorizontalPodAutoscaler web in the namespace g-s20 does not scale."
  g_each <<'CMD'
kubectl get hpa web -n g-s20
kubectl describe hpa web -n g-s20 | sed -n '/^Conditions:/,$p'
kubectl top nodes
kubectl get apiservice v1beta1.metrics.k8s.io
CMD
}

s20_check() {
  g_check 'the metrics API is available' s20_apiservice_ready
  g_check 'kubectl top nodes prints rows' s20_top
  g_check 'the HPA web reports ScalingActive True' s20_hpa_ok
  g_check 'metrics-server has no insecure flag' s20_no_insecure_flag
  g_check_result
}

core_c_kubelet_restore() {  # NODE: put the saved kubelet config back and restart the kubelet, if it was changed
  if g_nexec "$1" grep -q '^serverTLSBootstrap' "$CORE_C_KUBELET_CFG"; then
    g_restore_node 20 "$1" "$CORE_C_KUBELET_CFG"
    g_nexec "$1" rm -f "$CORE_C_KUBELET_CFG.orig"
    g_nexec "$1" systemctl restart kubelet
  fi
  g_nexec "$1" rm -f "$CORE_C_KUBELET_CFG.orig"
  return 0
}

s20_reset() {
  kubectl -n g-s20 delete hpa web --ignore-not-found
  if g_helm status metrics-server -n g-s20-metrics >/dev/null 2>&1; then g_helm uninstall metrics-server -n g-s20-metrics --wait; fi
  kubectl delete clusterrole,clusterrolebinding,apiservice -l 'gauntlet.example/scenario=20' --ignore-not-found
  kubectl -n kube-system delete rolebinding -l 'gauntlet.example/scenario=20' --ignore-not-found
  core_c_kubelet_restore cp
  core_c_kubelet_restore worker
  # Serving-certificate requests the fix created are removed, approved or not.
  kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name 2>/dev/null | while read -r c; do kubectl delete "$c" --ignore-not-found; done
  return 0
}

# =============================================================================
# 21: a scrape target dropped by sample_limit
# =============================================================================

core_c_catalog_py() {
  cat <<'PY'
import json, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
USERS = int(os.environ.get("USERS", "0")); T0 = time.time()
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/metrics":
            n = int(time.time() - T0)
            rows = ["# TYPE bookstore_http_requests_total counter", "# TYPE bookstore_orders_total counter"]
            for s in ("paid", "failed", "pending"): rows.append(f'bookstore_orders_total{{status="{s}"}} {n}')
            for r in ("/books", "/books/{id}", "/cart", "/orders"):
                for c in ("200", "500"):
                    if USERS: rows += [f'bookstore_http_requests_total{{route="{r}",code="{c}",user_id="u{u}"}} {n+u}' for u in range(USERS)]
                    else: rows.append(f'bookstore_http_requests_total{{route="{r}",code="{c}"}} {n}')
            body, ctype = "\n".join(rows) + "\n", "text/plain; version=0.0.4"
        elif self.path == "/healthz": body, ctype = "ok\n", "text/plain"
        else: body, ctype = json.dumps([{"id": 1, "title": "Dune"}]), "application/json"
        self.send_response(200); self.send_header("Content-Type", ctype); self.end_headers(); self.wfile.write(body.encode())
ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
}

# The job has sample_limit 500, which the catalog's 11 samples stay far below.
core_c_prom_yml() {
  cat <<'YAML'
global:
  scrape_interval: 15s
  evaluation_interval: 15s
scrape_configs:
  - job_name: prometheus
    static_configs: [{targets: ['localhost:9090']}]
  - job_name: bookstore
    scrape_interval: 15s
    sample_limit: 500
    static_configs: [{targets: ['catalog.g-s21.svc.cluster.local:8080']}]
YAML
}

s21_exec() { kubectl -n g-s21 exec prometheus-0 -- "$@"; }
# s21_q METRIC: the first value of METRIC for the job bookstore, empty if there is none.
s21_q() {
  s21_exec wget -qO- "http://localhost:9090/api/v1/query?query=$1" 2>/dev/null | jq -r '.data.result[]? | select(.metric.job=="bookstore") | .value[1]' | head -n 1
}
s21_target() { s21_exec wget -qO- http://localhost:9090/api/v1/targets 2>/dev/null | jq -r '.data.activeTargets[]? | select(.labels.job=="bookstore") | "\(.health)|\(.lastError)"' | head -n 1; }
s21_counter_positive() {
  local v
  v=$(s21_exec wget -qO- 'http://localhost:9090/api/v1/query?query=prometheus_target_scrapes_exceeded_sample_limit_total' 2>/dev/null | jq -r '.data.result[0].value[1] // empty')
  [ -n "$v" ] && [ "${v%%.*}" -gt 0 ]
}
s21_target_dropped() { case "$(s21_target)" in *'sample limit exceeded'*) return 0 ;; *) return 1 ;; esac; }
s21_users_set() { [ -n "$(kubectl -n g-s21 get deploy catalog -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="USERS")].value}' 2>/dev/null)" ] && [ "$(kubectl -n g-s21 get deploy catalog -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="USERS")].value}')" != 0 ]; }
s21_relabel_in_config() { kubectl -n g-s21 get configmap prom-config -o jsonpath='{.data.prometheus\.yml}' 2>/dev/null | grep -q metric_relabel_configs; }
# The release is rolled back or the series are dropped in the configuration.
s21_fix_in_place() { ! s21_users_set || s21_relabel_in_config; }
s21_up_now() { [ "$(s21_q up)" = 1 ]; }
s21_small_now() { local v; v=$(s21_q scrape_samples_post_metric_relabeling); [ -n "$v" ] && [ "${v%%.*}" -le 500 ]; }
s21_no_error_now() { [ "$(s21_target)" = 'up|' ]; }
# Wait only when a fix is in place; otherwise one reading, which fails at once.
s21_settle() { if s21_fix_in_place; then g_wait 150 "$@"; else "$@"; fi; }
s21_up() { s21_settle s21_up_now; }
s21_small() { s21_settle s21_small_now; }
s21_no_error() { s21_settle s21_no_error_now; }

s21_prep() {
  local d="$G_HOME/work/21"
  command -v jq >/dev/null 2>&1 || { echo "scenario 21 needs jq on the host"; return 1; }
  g_ns 21 >/dev/null || return 1
  mkdir -p "$d" || return 1
  core_c_catalog_py > "$d/catalog.py"
  core_c_prom_yml > "$d/prometheus.yml"
  kubectl -n g-s21 create configmap catalog-script --from-file=catalog.py="$d/catalog.py" --dry-run=client -o yaml | g_apply 21 >/dev/null || return 1
  kubectl -n g-s21 create configmap prom-config --from-file=prometheus.yml="$d/prometheus.yml" --dry-run=client -o yaml | g_apply 21 >/dev/null || return 1
  {
    cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog, namespace: g-s21}
spec:
  replicas: 1
  selector: {matchLabels: {app: catalog}}
  template:
    metadata: {labels: {app: catalog}}
    spec:
YAML
    core_c_pod_security 6
    cat <<YAML
      containers:
        - name: catalog
          image: $CORE_C_PY_IMAGE
          args: ["python", "-u", "-B", "/app/catalog.py"]
          ports: [{containerPort: 8080}]
YAML
    core_c_container_security
    cat <<'YAML'
          resources:
            requests: {cpu: 10m, memory: 24Mi}
            limits: {memory: 96Mi}
          volumeMounts:
            - {name: app, mountPath: /app}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: app, configMap: {name: catalog-script}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: g-s21}
spec: {selector: {app: catalog}, ports: [{port: 8080}]}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: prometheus, namespace: g-s21}
spec:
  serviceName: prometheus
  replicas: 1
  selector: {matchLabels: {app: prometheus}}
  template:
    metadata: {labels: {app: prometheus}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
YAML
    cat <<YAML
      containers:
        - name: prometheus
          image: $CORE_C_PROM_IMAGE
          # No --web.enable-lifecycle: a configuration change needs a restart, as in 06.08 step 10.
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=2h"]
          ports: [{containerPort: 9090}]
          readinessProbe: {httpGet: {path: /-/ready, port: 9090}, periodSeconds: 5}
YAML
    core_c_container_security
    cat <<'YAML'
          resources:
            requests: {cpu: 100m, memory: 200Mi}
            limits: {memory: 600Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus}
            - {name: data, mountPath: /prometheus}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: config, configMap: {name: prom-config}}
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: prometheus, namespace: g-s21}
spec: {selector: {app: prometheus}, ports: [{port: 9090}]}
YAML
  } | g_apply 21 >/dev/null || return 1
  kubectl -n g-s21 rollout status deployment/catalog --timeout=180s >/dev/null || return 1
  kubectl -n g-s21 rollout status statefulset/prometheus --timeout=240s >/dev/null || return 1
  g_wait 120 s21_no_error_now
}

s21_inject() {
  kubectl -n g-s21 set env deploy/catalog USERS=500 || return 1
  kubectl -n g-s21 rollout status deployment/catalog --timeout=120s || return 1
  g_wait 180 s21_target_dropped || return 1
  # The counter is itself scraped every 15 seconds, so it follows the target by up to one interval.
  g_wait 120 s21_counter_positive
}

s21_symptom() {
  g_say "The app's target in the Prometheus of the namespace g-s21 is down, and the app's series have stopped."
  g_each <<'CMD'
kubectl -n g-s21 exec prometheus-0 -- wget -qO- 'http://localhost:9090/api/v1/targets' | jq -r '.data.activeTargets[] | select(.labels.job=="bookstore") | "job=\(.labels.job) health=\(.health) lastError=\(.lastError)"'
kubectl -n g-s21 exec prometheus-0 -- wget -qO- 'http://localhost:9090/api/v1/query?query=up' | jq -r '.data.result[] | select(.metric.job=="bookstore") | "up{job=bookstore} = \(.value[1])"'
kubectl -n g-s21 exec prometheus-0 -- wget -qO- 'http://localhost:9090/api/v1/query?query=prometheus_target_scrapes_exceeded_sample_limit_total' | jq -r '.data.result[0].value[1] | "prometheus_target_scrapes_exceeded_sample_limit_total = \(.)"'
CMD
}

s21_check() {
  g_check 'up for the job bookstore is 1' s21_up
  g_check 'a scrape keeps at most 500 samples after relabelling' s21_small
  g_check 'the target has no last error' s21_no_error
  g_check_result
}

s21_reset() {
  local d="$G_HOME/work/21" changed=no
  if s21_users_set; then kubectl -n g-s21 set env deploy/catalog USERS-; fi
  # A reader may have edited the Prometheus configuration; put the saved one back.
  if [ "$(kubectl -n g-s21 get configmap prom-config -o jsonpath='{.data.prometheus\.yml}')" != "$(cat "$d/prometheus.yml")" ]; then
    kubectl -n g-s21 create configmap prom-config --from-file=prometheus.yml="$d/prometheus.yml" --dry-run=client -o yaml | g_apply 21
    changed=yes
  fi
  [ "$changed" = yes ] && kubectl -n g-s21 rollout restart statefulset/prometheus
  kubectl -n g-s21 rollout status deployment/catalog --timeout=120s
  kubectl -n g-s21 rollout status statefulset/prometheus --timeout=180s
  g_wait 150 s21_no_error_now
}
