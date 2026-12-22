# Appendix G gauntlet, recording pack delivery-a: four scenarios of the delivery
# pack, written the way a pack engineer writes them. Sourced by g-gauntlet.sh.
#
#   33  helm-failed-upgrade-rollback   15 min  A Helm release stuck after an upgrade
#   34  runner-pod-imagepullbackoff    10 min  A CI runner Pod that does not start
#   35  kustomize-patch-target-miss    15 min  A Deployment that ignores its overlay's replica count
#   36  terraform-drift-hand-edit      20 min  A Terraform plan that reports a change nobody wrote
#
# Chapters they rest on: 07.01 (helm history, helm rollback, --atomic) for 33,
# 08.03 section 4 (the Events of a Pod that cannot pull) for 34, 07.02 step 9f
# case 3a (a patch whose target matches nothing) for 35, and 10.07 step 9b with
# 10.02 and 14.07 (a plan with exit code 2, then an apply) for 36.
#
# What this file creates.
#   Namespaces. g-s33, g-s34 and g-s35 (made by prep with g_ns: restricted, the
#   ServiceAccount "app", the default-deny NetworkPolicy with the DNS and
#   same-namespace allows). g-s36-managed is made by Terraform in prep, with the
#   three Pod Security labels at restricted, the enforce version pinned to
#   latest and the two harness labels; it runs no Pod, so it has no
#   ServiceAccount and no NetworkPolicy.
#   Scenario 33 installs the Helm release ci-app (a chart this file writes under
#   the state directory: one Deployment of two pause containers) in g-s33.
#   Scenario 34 applies the Deployment ci-runner (one pause container) in g-s34.
#   Scenario 35 writes a Kustomize base and overlay under the state directory at
#   inject time and applies the overlay (the Deployment catalog-api) in g-s35.
#   Scenario 36 writes a Terraform root under the state directory, with a local
#   state file beside it, and applies it in prep.
#   Tools, downloaded at a pinned release and checked against the SHA-256 the
#   project publishes before they are used (a mismatch fails the prep, so setup
#   stops): Helm v3.22.2 (g_helm, in lib.sh) and Terraform 1.14.8 (the pin of
#   10.02). The Terraform kubernetes provider 3.6.0 (the pin of 10.07) is pinned
#   by the SHA-256 of its release archive in a lock file this file writes, and
#   the pin is compared with the SHA256SUMS file HashiCorp publishes, so
#   terraform init stops on any other archive. The scenarios need internet
#   access for those downloads and for the pause image.
#   Images. registry.k8s.io/pause 3.10.1, pinned by the digest of its manifest
#   list (the pin the guide's labs use). Both nodes pull it in prep.
#   No node files, no cluster-scoped objects, no containers outside the
#   cluster, no add-ons. Terraform's state and the Helm, Kustomize and Terraform
#   files live in the state directory ($G_HOME/work), and teardown removes them.
#
# Baseline. Every Pod carries the section 1 baseline of
# docs/security-first-authoring.md (non-root, read-only root, no capabilities,
# RuntimeDefault seccomp, no token, resources, /tmp emptyDir, the ServiceAccount
# "app"). No scenario here injects by weakening it. There are no privileged and
# no network-open namespaces. The fault of scenario 36 is a baseline setting
# (the namespace's Pod Security enforce-version label, changed by hand from
# latest to v1.25, an old policy version); the file says so here and the
# symptom does not. The fault is the version and not the enforce level, because
# the registry gate reads every label above restricted in this tree and in the
# transcript, and a plan that prints one cannot be tied to a namespace.
#
# Labels. The chart of scenario 33 and the manifests of 34 and 35 put the scenario
# label on the Deployment itself (and the prep label where prep makes it), not on
# the Pod template. Scenario 35's Deployment is made at inject time, so reset
# deletes it. Helm's own release Secrets carry Helm's labels only.
#
# Naming: a helper of this file starts with the scenario's prefix (s33_) or with
# the file's stem (delivery_a_); a variable starts with DELIVERY_A_.

readonly DELIVERY_A_PAUSE=registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
readonly DELIVERY_A_MISSING=registry.k8s.io/pause:9.99-missing
readonly DELIVERY_A_TF_V=1.14.8 DELIVERY_A_KP_V=3.6.0
# The SHA-256 of terraform_1.14.8_<os>_<arch>.zip and of
# terraform-provider-kubernetes_3.6.0_<os>_<arch>.zip, copied from the
# SHA256SUMS file each release publishes (HashiCorp, releases.hashicorp.com).
case "$g_os-$g_arch" in
  linux-amd64)  readonly DELIVERY_A_TF_SHA=56a5d12f47cbc1c6bedb8f5426ae7d5df984d1929572c24b56f4c82e9f9bf709 DELIVERY_A_KP_SHA=b5a11ac3f0f5654b3e2388588f9ded2b3d589ac4ecfb2b9ae23904fd67d43b4f ;;
  linux-arm64)  readonly DELIVERY_A_TF_SHA=c953171cde6b25ca0448c3b29a90d2f46c0310121e18742ec8f89631768e770c DELIVERY_A_KP_SHA=0ddd8c9c8c7bdea18f88b2cfa5226f6e07745d68221091c5db4286455b7662db ;;
  darwin-arm64) readonly DELIVERY_A_TF_SHA=5593670a2d42323847bfb216db17c73a44df201a62f7587928bae16adeabba23 DELIVERY_A_KP_SHA=6649ae174736904651f22c5e6a953ff0a6cdb873e265cefe59e1bf53bdb4a805 ;;
  darwin-amd64) readonly DELIVERY_A_TF_SHA=26dd7593d22e9d99ec09380f0869718f649be7b7f954d888611335e6a84961f8 DELIVERY_A_KP_SHA=0b4bd8819243925ba473d917345ab0c4cbf0b6e008e80ecbe2523c712a6c4d5d ;;
  *)            readonly DELIVERY_A_TF_SHA= DELIVERY_A_KP_SHA= ;;
esac

g_register 33 delivery helm-failed-upgrade-rollback 15 "A Helm release stuck after an upgrade"
g_register 34 delivery runner-pod-imagepullbackoff 10 "A CI runner Pod that does not start"
g_register 35 delivery kustomize-patch-target-miss 15 "A Deployment that ignores its overlay's replica count"
g_register 36 delivery terraform-drift-hand-edit 20 "A Terraform plan that reports a change nobody wrote"

# --- helpers shared by the four scenarios -------------------------------------------

# delivery_a_helm_env: Helm's config, cache and data under the state directory
# (the same three directories g_helm uses), so nothing is written outside it.
delivery_a_helm_env() {
  export HELM_CONFIG_HOME="$G_HOME/work/helm/config" HELM_CACHE_HOME="$G_HOME/work/helm/cache" HELM_DATA_HOME="$G_HOME/work/helm/data"
}

# delivery_a_tf_env: no update check and no prompt, nothing outside the state directory.
delivery_a_tf_env() {
  export CHECKPOINT_DISABLE=1 TF_INPUT=0
}

# delivery_a_note TEXT: append a line to the file of tool checks the recording script prints.
delivery_a_note() { mkdir -p "$G_HOME/work" && printf '%s\n' "$1" >> "$G_HOME/work/delivery-a-tools.txt"; }

# delivery_a_pull_nodes: both nodes pull the pause image, so an inject waits for no pull.
delivery_a_pull_nodes() {
  local n
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" crictl pull "$DELIVERY_A_PAUSE" >/dev/null 2>&1 || { echo "delivery-a: $n could not pull $DELIVERY_A_PAUSE" >&2; return 1; }
  done
}

# delivery_a_tools_helm: Helm at the framework's pin, downloaded and checked by g_helm.
delivery_a_tools_helm() {
  local out
  [ -x "$G_HOME/bin/helm" ] && return 0
  out=$(g_helm version --short 2>&1) || { echo "$out" >&2; return 1; }
  [ -x "$G_HOME/bin/helm" ] || return 1
  delivery_a_note "$(printf '%s\n' "$out" | head -n 1)"
}

# delivery_a_tools_terraform: Terraform 1.14.8, downloaded, compared with the pin and with
# the published SHA256SUMS file, and only then unpacked. Returns 1 on any mismatch.
delivery_a_tools_terraform() {
  local base zip out
  [ -x "$G_HOME/bin/terraform" ] && return 0
  [ -n "$DELIVERY_A_TF_SHA" ] || { echo "delivery-a: unsupported platform $g_os-$g_arch" >&2; return 1; }
  base=https://releases.hashicorp.com/terraform/$DELIVERY_A_TF_V
  zip=terraform_${DELIVERY_A_TF_V}_${g_os}_${g_arch}.zip
  mkdir -p "$G_HOME/bin" "$G_HOME/work" || return 1
  out=$(g_get_tool "terraform $DELIVERY_A_TF_V" "$base/$zip" "$DELIVERY_A_TF_SHA" "$base/terraform_${DELIVERY_A_TF_V}_SHA256SUMS" "$G_HOME/work/terraform.zip" "$zip") || { echo "$out" >&2; return 1; }
  rm -f "$G_HOME/bin/terraform"
  if command -v unzip >/dev/null 2>&1; then
    unzip -o -q "$G_HOME/work/terraform.zip" terraform -d "$G_HOME/bin" || return 1
  else
    python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("terraform", sys.argv[2])' "$G_HOME/work/terraform.zip" "$G_HOME/bin" || return 1
  fi
  chmod +x "$G_HOME/bin/terraform" && rm -f "$G_HOME/work/terraform.zip" || return 1
  delivery_a_note "$out"
}

# delivery_a_write_lock FILE: the provider lock file. It holds the SHA-256 of the
# release archive of each platform (the zh: entries), so terraform init refuses any
# other archive. The pin of the running platform is compared with the published
# SHA256SUMS file first.
delivery_a_write_lock() {
  local pub
  [ -n "$DELIVERY_A_KP_SHA" ] || { echo "delivery-a: unsupported platform $g_os-$g_arch" >&2; return 1; }
  pub=$(curl -fsSL --retry 3 "https://releases.hashicorp.com/terraform-provider-kubernetes/$DELIVERY_A_KP_V/terraform-provider-kubernetes_${DELIVERY_A_KP_V}_SHA256SUMS" 2>/dev/null | grep -F -- "_${g_os}_${g_arch}.zip" | head -n 1 | awk '{print $1}')
  [ -n "$pub" ] && [ "$pub" = "$DELIVERY_A_KP_SHA" ] || { echo "delivery-a: the kubernetes provider pin does not match the published SHA256SUMS" >&2; return 1; }
  cat > "$1" <<'HCL'
provider "registry.terraform.io/hashicorp/kubernetes" {
  version     = "3.6.0"
  constraints = "3.6.0"
  hashes = [
    "zh:0b4bd8819243925ba473d917345ab0c4cbf0b6e008e80ecbe2523c712a6c4d5d",
    "zh:0ddd8c9c8c7bdea18f88b2cfa5226f6e07745d68221091c5db4286455b7662db",
    "zh:6649ae174736904651f22c5e6a953ff0a6cdb873e265cefe59e1bf53bdb4a805",
    "zh:b5a11ac3f0f5654b3e2388588f9ded2b3d589ac4ecfb2b9ae23904fd67d43b4f",
  ]
}
HCL
}

# --- scenario 33: a Helm upgrade recorded as failed -----------------------------------

s33_chart() { printf '%s\n' "$G_HOME/work/33/ci-app"; }

# s33_write_chart: the chart, one Deployment. The image is repository:tag, and the
# default tag carries the digest, so a --set of the tag replaces the whole pin.
s33_write_chart() {
  local d; d=$(s33_chart)
  rm -rf "$d"; mkdir -p "$d/templates" || return 1
  cat > "$d/Chart.yaml" <<'YAML'
apiVersion: v2
name: ci-app
description: A small CI helper, one Deployment
version: 0.1.0
appVersion: "1.0"
YAML
  cat > "$d/values.yaml" <<YAML
replicaCount: 2
image:
  repository: registry.k8s.io/pause
  tag: "${DELIVERY_A_PAUSE#registry.k8s.io/pause:}"
YAML
  cat > "$d/templates/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ci-app
  labels:
    app.kubernetes.io/name: ci-app
    gauntlet.example/scenario: "33"
    gauntlet.example/prep: "true"
spec:
  replicas: {{ .Values.replicaCount }}
  strategy:
    type: RollingUpdate
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  selector:
    matchLabels: {app.kubernetes.io/name: ci-app}
  template:
    metadata:
      labels: {app.kubernetes.io/name: ci-app}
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
          image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
}

s33_install() { helm install ci-app "$(s33_chart)" -n g-s33 --wait --timeout 150s; }
s33_failed_revision() { helm history ci-app -n g-s33 --max 1 -o json | grep -q '"status":"failed"'; }
s33_deployed_revision() { helm history ci-app -n g-s33 --max 1 -o json | grep -q '"status":"deployed"'; }
# The rollout check fails at once while the newest revision is not deployed, so a
# check before the fix does not wait for the stalled rollout.
s33_rollout_ok() { s33_deployed_revision && kubectl -n g-s33 rollout status deploy/ci-app --timeout=60s; }
s33_image_good() { [ "$(kubectl -n g-s33 get deploy ci-app -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$DELIVERY_A_PAUSE" ]; }

s33_prep() {
  g_ns 33 >/dev/null || return 1
  delivery_a_tools_helm || return 1
  delivery_a_helm_env
  delivery_a_pull_nodes || return 1
  s33_write_chart || return 1
  s33_install
}

s33_inject() {
  delivery_a_helm_env
  # The upgrade is expected to fail: the tag does not exist and --wait gives up after 40 seconds.
  if helm upgrade ci-app "$(s33_chart)" -n g-s33 --set image.tag=does-not-exist --wait --timeout 40s; then return 1; fi
  g_wait 30 s33_failed_revision
}

s33_symptom() {
  delivery_a_helm_env
  g_say "The new Pods of the release ci-app in g-s33 never become ready."
  g_each <<'CMD'
helm history ci-app -n g-s33
kubectl -n g-s33 get pods
CMD
}

s33_check() {
  delivery_a_helm_env
  g_check 'the newest revision of ci-app is deployed' s33_deployed_revision
  g_check 'the Deployment ci-app finishes its rollout' s33_rollout_ok
  g_check 'the Deployment runs the good image reference' s33_image_good
  g_check_result
}

s33_reset() {
  delivery_a_helm_env
  helm uninstall ci-app -n g-s33 --wait --timeout 120s
  kubectl -n g-s33 wait --for=delete pod -l app.kubernetes.io/name=ci-app --timeout=90s
  s33_write_chart || return 1
  s33_install
}

# --- scenario 34: a Pod whose image cannot be pulled -----------------------------------

s34_yaml() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ci-runner
  namespace: g-s34
  labels: {app: ci-runner, gauntlet.example/scenario: "34", gauntlet.example/prep: "true"}
spec:
  replicas: 1
  strategy:
    type: RollingUpdate
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  selector:
    matchLabels: {app: ci-runner}
  template:
    metadata:
      labels: {app: ci-runner}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: runner
          image: $DELIVERY_A_PAUSE
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
}

s34_image() { kubectl -n g-s34 get deploy ci-runner -o jsonpath='{.spec.template.spec.containers[0].image}'; }
s34_not_missing() { [ "$(s34_image)" != "$DELIVERY_A_MISSING" ]; }
# The waiting reasons of the runner's containers, except the two a healthy start passes through.
s34_stuck_reasons() { kubectl -n g-s34 get pods -l app=ci-runner -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}{end}' | grep -v -E '^(ContainerCreating|PodInitializing)?$'; }
s34_stuck() { [ -n "$(s34_stuck_reasons)" ]; }
s34_pull_failing() { s34_stuck_reasons | grep -q -E '^(ErrImagePull|ImagePullBackOff)$'; }
s34_not_stuck() { ! s34_stuck; }
# Fails at once while the Deployment still names the missing image.
s34_rollout_ok() { s34_not_missing && kubectl -n g-s34 rollout status deploy/ci-runner --timeout=90s; }
s34_settled() { s34_not_missing && g_wait 60 s34_not_stuck; }

s34_prep() {
  g_ns 34 >/dev/null || return 1
  delivery_a_pull_nodes || return 1
  s34_yaml | kubectl apply -f - >/dev/null || return 1
  kubectl -n g-s34 rollout status deploy/ci-runner --timeout=120s
}

s34_inject() {
  kubectl -n g-s34 set image deploy/ci-runner "runner=$DELIVERY_A_MISSING" || return 1
  g_wait 120 s34_pull_failing
}

s34_symptom() {
  g_say "A new CI runner Pod in g-s34 does not start, and the rollout has stalled."
  g_each <<'CMD' | g_hide_public_ips
kubectl -n g-s34 get pods
kubectl -n g-s34 rollout status deploy/ci-runner --timeout=15s; echo "exit code: $?"
kubectl -n g-s34 describe $(kubectl -n g-s34 get pods --field-selector status.phase=Pending -o name) | sed -n '/^Events:/,$p'
CMD
}

s34_check() {
  g_check 'the Deployment no longer names the missing image' s34_not_missing
  g_check 'the rollout of ci-runner completes' s34_rollout_ok
  g_check 'no ci-runner container is waiting on a pull or a start' s34_settled
  g_check_result
}

s34_reset() {
  s34_yaml | kubectl apply -f - || return 1
  kubectl -n g-s34 rollout status deploy/ci-runner --timeout=120s || return 1
  g_wait 60 s34_not_stuck
}

# --- scenario 35: a patch whose target matches nothing ---------------------------------

s35_dir() { printf '%s\n' "$G_HOME/work/35"; }

# s35_write_files TARGET: the base (Deployment catalog-api, one replica) and the
# overlay (namespace g-s35 and a JSON 6902 patch that sets three replicas on the
# Deployment named TARGET).
s35_write_files() {
  local d; d=$(s35_dir)
  rm -rf "$d"; mkdir -p "$d/base" "$d/overlay" || return 1
  cat > "$d/base/kustomization.yaml" <<'YAML'
resources:
  - deployment.yaml
YAML
  cat > "$d/base/deployment.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog-api
  labels: {app: catalog-api, gauntlet.example/scenario: "35"}
spec:
  replicas: 1
  selector:
    matchLabels: {app: catalog-api}
  template:
    metadata:
      labels: {app: catalog-api}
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
          image: $DELIVERY_A_PAUSE
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 16Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  cat > "$d/overlay/kustomization.yaml" <<YAML
resources:
  - ../base
namespace: g-s35
patches:
  - target: {kind: Deployment, name: $1}
    patch: |-
      - op: replace
        path: /spec/replicas
        value: 3
YAML
}

s35_render_replicas() { kubectl kustomize "$(s35_dir)/overlay" | grep -c 'replicas: 3'; }
s35_render_ok() { [ "$(s35_render_replicas)" = 1 ]; }
s35_live_ok() { [ "$(kubectl -n g-s35 get deploy catalog-api -o jsonpath='{.spec.replicas}')" = 3 ]; }
s35_render_one() { kubectl kustomize "$(s35_dir)/overlay" | grep -q 'replicas: 1'; }

s35_prep() {
  g_ns 35 >/dev/null || return 1
  delivery_a_pull_nodes
}

s35_inject() {
  s35_write_files catalog || return 1
  kubectl apply -k "$(s35_dir)/overlay" || return 1
  kubectl -n g-s35 rollout status deploy/catalog-api --timeout=120s || return 1
  s35_render_one
}

s35_symptom() {
  g_say "After kubectl apply -k on the overlay, the Deployment in g-s35 stays at one replica. The files are in work/35 in the directory that holds the kubeconfig."
  g_each <<'CMD'
kubectl -n g-s35 get deploy
(cd "$(dirname "$KUBECONFIG")/work/35" && kubectl kustomize overlay | grep replicas); echo "exit code: ${PIPESTATUS[0]}"
CMD
}

s35_check() {
  g_check 'the overlay renders replicas: 3 once' s35_render_ok
  g_check 'the Deployment catalog-api in g-s35 has 3 replicas' s35_live_ok
  g_check_result
}

s35_reset() {
  kubectl -n g-s35 delete deployment catalog-api catalog --ignore-not-found --timeout=90s
  kubectl -n g-s35 delete deployment -l 'gauntlet.example/scenario=35,!gauntlet.example/prep' --ignore-not-found --timeout=90s
  kubectl -n g-s35 wait --for=delete pod -l app=catalog-api --timeout=90s
  rm -rf "$(s35_dir)"
  return 0
}

# --- scenario 36: a namespace edited by hand under Terraform ----------------------------

s36_dir() { printf '%s\n' "$G_HOME/work/36/tf"; }
s36_tf() { terraform -chdir="$(s36_dir)" "$@"; }

# s36_write_code DIR: the Terraform root, as the code says it should be. The Pod
# Security labels are the three of 02.05, with the enforce version pinned to
# latest; the two gauntlet labels keep the known-good check able to tell prep's
# namespace from an inject's. The path of the kubeconfig goes to
# terraform.tfvars, which Terraform reads by itself.
s36_write_code() {
  mkdir -p "$1" || return 1
  cat > "$1/main.tf" <<'HCL'
terraform {
  required_version = ">= 1.11"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }
}

variable "kube_config" {
  type = string
}

provider "kubernetes" {
  config_path    = var.kube_config
  config_context = "kind-pg-gauntlet"
}

resource "kubernetes_namespace_v1" "managed" {
  wait_for_default_service_account = false
  metadata {
    name = "g-s36-managed"
    labels = {
      "pod-security.kubernetes.io/enforce"         = "restricted"
      "pod-security.kubernetes.io/enforce-version" = "latest"
      "pod-security.kubernetes.io/audit"           = "restricted"
      "pod-security.kubernetes.io/warn"            = "restricted"
      "gauntlet.example/scenario"                  = "36"
      "gauntlet.example/prep"                      = "true"
    }
  }
}
HCL
  printf 'kube_config = "%s"\n' "$G_HOME/kubeconfig" > "$1/terraform.tfvars"
}

# s36_ensure_init DIR: the lock file with the pinned archive hashes, and the provider
# installed from it. terraform init adds the hash of the unpacked provider to the lock
# file, so a lock file that exists is left alone.
s36_ensure_init() {
  [ -f "$1/.terraform.lock.hcl" ] && [ -d "$1/.terraform/providers" ] && return 0
  delivery_a_write_lock "$1/.terraform.lock.hcl" || return 1
  s36_tf init -input=false -no-color
}

s36_plan_clean() { s36_tf plan -detailed-exitcode -lock=false -input=false -no-color; }
s36_plan_drift() { s36_tf plan -detailed-exitcode -lock=false -input=false -no-color; [ $? -eq 2 ]; }
s36_live_label() { kubectl get ns g-s36-managed -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce-version}'; }
s36_code_label() { sed -n 's|^ *"pod-security.kubernetes.io/enforce-version" *= *"\([a-z0-9.]*\)".*|\1|p' "$(s36_dir)/main.tf"; }
# The label in the cluster is the label the code names.
s36_label_agrees() {
  local live code
  live=$(s36_live_label)
  code=$(s36_code_label)
  [ -n "$live" ] && [ "$live" = "$code" ]
}

s36_prep() {
  delivery_a_tools_terraform || return 1
  delivery_a_tf_env
  s36_write_code "$(s36_dir)" || return 1
  s36_ensure_init "$(s36_dir)" || return 1
  s36_tf apply -auto-approve -input=false -no-color || return 1
  s36_plan_clean >/dev/null
}

s36_inject() {
  delivery_a_tf_env
  kubectl label ns g-s36-managed pod-security.kubernetes.io/enforce-version=v1.25 --overwrite || return 1
  g_wait 60 s36_plan_drift
}

s36_symptom() {
  delivery_a_tf_env
  g_say "A scheduled Terraform plan reports a change that nobody wrote. The root is work/36/tf in the directory that holds the kubeconfig."
  g_each <<'CMD'
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" plan -detailed-exitcode -input=false -no-color; echo "exit code: $?"
CMD
}

# The namespace still enforces the latest policy version, in the cluster and in the
# code. Silencing the drift by editing the code to v1.25 must not count as a fix.
s36_still_latest() {
  local live code
  live=$(s36_live_label)
  code=$(s36_code_label)
  [ "$live" = latest ] && [ "$code" = latest ]
}

s36_check() {
  delivery_a_tf_env
  g_check 'terraform plan finds no change' s36_plan_clean
  g_check 'the label in the cluster is the label the code names' s36_label_agrees
  g_check 'the namespace still enforces the latest policy version, in the code and in the cluster' s36_still_latest
  g_check_result
}

s36_reset() {
  local d; d=$(s36_dir)
  delivery_a_tf_env
  # The code as prep wrote it, whatever the reader edited; the cluster's label put back.
  rm -f "$d"/*.tf "$d"/*.tfplan "$d"/*.tfvars
  s36_write_code "$d" || return 1
  s36_ensure_init "$d" || return 1
  kubectl label ns g-s36-managed pod-security.kubernetes.io/enforce-version=latest --overwrite
  if ! s36_tf apply -auto-approve -input=false -no-color; then
    # The state no longer matches the cluster (a destroy, a state edit): start it again.
    rm -f "$d"/terraform.tfstate "$d"/terraform.tfstate.backup
    kubectl get ns g-s36-managed >/dev/null 2>&1 && { s36_tf import -input=false -no-color kubernetes_namespace_v1.managed g-s36-managed || return 1; }
    s36_tf apply -auto-approve -input=false -no-color || return 1
  fi
  s36_plan_clean
}
