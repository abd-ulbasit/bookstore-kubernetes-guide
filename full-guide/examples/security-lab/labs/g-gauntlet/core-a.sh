# Appendix G gauntlet, recording pack core-a: the control plane and the node.
# Sourced by g-gauntlet.sh. It defines functions and registrations only; nothing
# runs at source time. Pack: core.
#
#   1  apiserver-manifest-typo  15 min  The API server does not answer
#   2  scheduler-down           10 min  New Pods stay Pending with no events
#   3  etcd-nospace             20 min  Writes are refused while reads work
#   4  kubelet-stopped          15 min  A node stops reporting
#   5  cni-stray-config         15 min  A new Pod on the worker never starts
#   6  exec-format-error        15 min  A Pod that crash-loops right after it starts
#   7  client-cert-expired      20 min  A teammate's kubeconfig is refused
#
# Chapters they rest on: 19.05 (scenarios 1, 2, 3 and 7: the API server manifest,
# the scheduler's manifest, the etcd quota, a client certificate that expires),
# 08.03 (scenario 4: the kubelet stopped), 19.03 (scenarios 5 and 6: a stray CNI
# file, an image of the other architecture), 02.01 and 00.02 (background for 5
# and 6) and 15.09 (the CertificateSigningRequest of scenario 7). The fixes are
# not in this file: they are in g-gauntlet-core-a.sh.
#
# What this file creates.
#   Namespaces (made by prep, restricted, each with the ServiceAccount "app" and
#   the default-deny NetworkPolicy with its two allows, from g_ns): g-s02, g-s03,
#   g-s05, g-s06 and g-s07. Scenario 1 and 4 need no namespace.
#   Objects made by an inject (all removed by the scenario's reset): one Pod in
#   g-s02, a ConfigMap in g-s03, a Pod in g-s05, a Pod in g-s06.
#   Objects made by prep and kept: a Role and a RoleBinding for the user alice
#   in g-s07 (both carry the prep label).
#   Node files: scenario 1 edits and 2 moves a control-plane manifest, 5 adds a
#   file under /etc/cni/net.d of the worker. The originals are saved with
#   g_save_node in prep and restored by reset. Scenario 4 stops the kubelet of
#   the worker, which reset starts again.
#   Host files: scenario 7 writes a key, a certificate and a kubeconfig under
#   $G_HOME/work/07/. It reads the cluster CA key from the control-plane node for
#   a moment to sign a certificate that has already expired. The key is copied
#   into that directory with mode 600, is never printed, and is deleted at once.
#   No add-ons, no cluster-scoped objects (a CertificateSigningRequest made by
#   the reader's fix is removed by reset), no container outside the cluster.
#
# Baseline and exceptions. Every Pod an inject applies carries the section 1
# baseline of docs/security-first-authoring.md: non-root, read-only root, no
# capabilities, RuntimeDefault seccomp, no token, requests and a memory limit, a
# /tmp emptyDir, the ServiceAccount app. There is no privileged namespace and no
# namespace without a NetworkPolicy. The faults are not baseline settings except
# one: scenario 6's fault is the image reference (an arm64-only digest on an
# amd64 node, or the reverse), which is a field of the Pod, not a security
# setting. Scenario 3's etcd quota (32 MiB) is the core pack's, set at cluster
# creation by the framework, and the cluster's etcd runs with unsafe-no-fsync
# because the lab cluster is disposable.
#
# Pins. busybox is pinned by digest: G_BUSYBOX (the multi-arch index) for the
# healthy Pods, and one single-architecture manifest per CPU architecture for
# scenario 6 (CORE_A_BB_ARM64, CORE_A_BB_AMD64, the digests lab 19.03 uses).
#
# Scenario 6 needs a node that cannot run the other architecture. inject checks
# the node's uname -m and the binfmt_misc entries of the node kernel, and fails
# (inject failed) if the host can run the foreign binary (qemu or Rosetta).
#
# Naming: a helper of this file starts with the scenario's prefix (s03_) or with
# core_a_; a variable starts with CORE_A_ and is readonly.

readonly CORE_A_BB_ARM64=busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05 # 1.36, linux/arm64 only
readonly CORE_A_BB_AMD64=busybox@sha256:b7f3d86d6e84fc17718c48bcde1450807faa2d56704205c697b4bd5df7b9e29f # 1.36, linux/amd64 only
readonly CORE_A_MANIFESTS=/etc/kubernetes/manifests
readonly CORE_A_APISERVER=/etc/kubernetes/manifests/kube-apiserver.yaml
readonly CORE_A_SCHED=/etc/kubernetes/manifests/kube-scheduler.yaml

g_register 1 core apiserver-manifest-typo 15 "The API server does not answer"
g_register 2 core scheduler-down 10 "New Pods stay Pending with no events"
g_register 3 core etcd-nospace 20 "Writes are refused while reads work"
g_register 4 core kubelet-stopped 15 "A node stops reporting"
g_register 5 core cni-stray-config 15 "A new Pod on the worker never starts"
g_register 6 core exec-format-error 15 "A Pod that crash-loops right after it starts"
g_register 7 core client-cert-expired 20 "A teammate's kubeconfig is refused"

# core_a_pod_yaml NS NAME IMAGE COMMAND_JSON [pin]: a Pod with the section 1
# baseline. With a fifth argument it is pinned to the worker node.
core_a_pod_yaml() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {app: $2}}
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
YAML
  [ -z "${5:-}" ] || printf '  nodeSelector: {kubernetes.io/hostname: %s}\n' "$G_NODE_WK"
  cat <<YAML
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $3
      command: $4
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

# core_a_ready NS POD: the Pod's Ready condition is True right now.
core_a_ready() { [ "$(kubectl -n "$1" get pod "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
# core_a_node_ready NODE: the node is Ready and carries no unreachable or not-ready taint.
core_a_node_ready() {
  [ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] &&
  ! kubectl get node "$1" -o jsonpath='{range .spec.taints[*]}{.key}{"\n"}{end}' 2>/dev/null | grep -q '^node.kubernetes.io/'
}

# --- scenario 1: a misspelt flag in the API server's static Pod manifest ------------

s01_api_down() { ! kubectl get --raw /livez --request-timeout=3s >/dev/null 2>&1; }
s01_api_ready() { [ "$(kubectl get --raw /readyz --request-timeout=5s 2>/dev/null)" = ok ] && [ "$(kubectl get nodes --request-timeout=5s --no-headers 2>/dev/null | grep -c ' Ready')" = 2 ]; }
# True while the manifest no longer holds the misspelt flag, so the API server is
# on its way back; false at once while the typo is in place, so a check before
# the fix does not wait.
s01_fix_in_place() { ! docker exec "$G_NODE_CP" grep -q -- '--allow-priviliged' "$CORE_A_APISERVER"; }
s01_back() { s01_fix_in_place && g_wait 90 s01_api_ready; }
s01_manifest_ok() { docker exec "$G_NODE_CP" grep -q -- '--allow-privileged=true' "$CORE_A_APISERVER"; }

s01_prep() { g_save_node 01 cp "$CORE_A_APISERVER"; }

# The newest kube-apiserver container is a restart (ATTEMPT 1 or more) and has exited.
s01_new_exited() { docker exec "$G_NODE_CP" crictl ps -a --name kube-apiserver | awk 'NR==2 && /Exited/ && $(NF-3)+0 >= 1 {ok=1} END {exit !ok}'; }

s01_inject() {
  g_nexec cp sed -i 's/--allow-privileged=true/--allow-priviliged=true/' "$CORE_A_APISERVER" || return 1
  # The old container takes its grace period to stop, so the API goes away first;
  # wait until the kubelet has also tried the new manifest and the container exited.
  g_wait 180 s01_api_down && g_wait 180 s01_new_exited
}

s01_symptom() {
  g_say "kubectl stops answering. The control-plane node is the container pg-gauntlet-control-plane; docker exec is the way into it."
  g_each <<'CMD'
kubectl get nodes --request-timeout=5s
docker exec pg-gauntlet-control-plane crictl ps -a --name kube-apiserver
CMD
}

s01_check() {
  g_check 'the API server answers /readyz with ok' s01_back
  g_check 'both nodes are Ready' s01_api_ready
  g_check 'the manifest holds the real flag' s01_manifest_ok
  g_check_result
}

s01_reset() {
  g_restore_node 01 cp "$CORE_A_APISERVER"
  g_wait 240 s01_api_ready
}

# --- scenario 2: the scheduler's manifest is gone -----------------------------------

s02_scheduler_running() { [ -n "$(docker exec "$G_NODE_CP" crictl ps --name kube-scheduler -q)" ]; }
s02_scheduler_gone() { ! s02_scheduler_running; }
# True while the manifest is in place and the kubelet is starting the scheduler;
# false at once while the manifest is missing.
s02_scheduler_soon() { docker exec "$G_NODE_CP" test -f "$CORE_A_SCHED" && g_wait 90 s02_scheduler_running; }
s02_pod_unscheduled() { [ "$(kubectl -n g-s02 get pod demo -o jsonpath='{.status.phase}{.spec.nodeName}')" = Pending ]; }
s02_no_events() { [ -z "$(kubectl -n g-s02 get events -o name)" ]; }
s02_lease_moves() {
  local a b
  a=$(kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.renewTime}'); sleep 3
  b=$(kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.renewTime}')
  [ -n "$b" ] && [ "$a" != "$b" ]
}
s02_pod_ready() { s02_scheduler_soon && g_wait 90 core_a_ready g-s02 demo; }
s02_scheduled_by_default() { s02_scheduler_soon && g_wait 30 sh -c "kubectl -n g-s02 get events --field-selector reason=Scheduled -o jsonpath='{.items[*].reportingComponent}{.items[*].source.component}' | grep -q default-scheduler"; }
s02_lease() { s02_scheduler_soon && g_wait 60 s02_lease_moves; }

s02_prep() { g_ns 02 >/dev/null && g_save_node 02 cp "$CORE_A_SCHED"; }

s02_inject() {
  g_nexec cp mv "$CORE_A_SCHED" /root/kube-scheduler.yaml || return 1
  g_wait 120 s02_scheduler_gone || return 1
  # Events of an earlier round stay for an hour; the symptom needs an empty list.
  kubectl -n g-s02 delete events --all >/dev/null 2>&1
  core_a_pod_yaml g-s02 demo "$G_BUSYBOX" '["sleep","3600"]' | g_apply 02 >/dev/null || return 1
  g_wait 60 s02_pod_unscheduled || return 1
  sleep 10
  s02_no_events
}

s02_symptom() {
  g_say "A new Pod in the namespace g-s02 stays Pending."
  g_each <<'CMD'
kubectl -n g-s02 get pod demo -o wide
kubectl -n g-s02 describe pod demo | sed -n '/^Events:/,$p'
kubectl -n kube-system get pods -l component=kube-scheduler
CMD
}

s02_check() {
  g_check 'the test Pod is Ready' s02_pod_ready
  g_check 'the default scheduler scheduled it' s02_scheduled_by_default
  g_check 'the scheduler Lease is renewed' s02_lease
  g_check_result
}

s02_reset() {
  g_restore_node 02 cp "$CORE_A_SCHED"
  g_nexec cp rm -f /root/kube-scheduler.yaml
  kubectl -n g-s02 delete pod -l 'gauntlet.example/scenario=02,!gauntlet.example/prep' --now --ignore-not-found
  kubectl -n g-s02 delete events --all >/dev/null 2>&1
  g_wait 120 s02_scheduler_running && g_wait 90 s02_lease_moves
}

# --- scenario 3: etcd raises the NOSPACE alarm --------------------------------------

s03_alarm() { g_etcdctl alarm list 2>/dev/null | grep -q NOSPACE; }
s03_no_alarm() { [ -z "$(g_etcdctl alarm list 2>/dev/null)" ]; }
# A write that must succeed once the alarm is gone: make a ConfigMap and remove it.
s03_write_ok() {
  local name=probe-$RANDOM
  kubectl create configmap "$name" -n g-s03 --from-literal=a=b --dry-run=client -o yaml | g_apply 03 >/dev/null || return 1
  kubectl -n g-s03 delete configmap "$name" --ignore-not-found >/dev/null
}
# The alarm is still clear after that write: a database left over the quota raises it again.
s03_stays_clear() { s03_write_ok && sleep 3 && s03_no_alarm; }

s03_prep() { g_ns 03 >/dev/null; }

s03_inject() {
  local d="$G_HOME/work/03" i out
  mkdir -p "$d"
  kubectl -n g-s03 create configmap bloat --from-literal=blob=start --dry-run=client -o yaml | g_apply 03 >/dev/null || return 1
  # Each update keeps the old value as history, so the database grows while the live data stays small.
  for i in $(seq 1 150); do
    printf '{"data":{"blob":"%s"}}' "$(head -c 650000 /dev/urandom | base64 | tr -d '\n')" > "$d/bloat.json"
    out=$(kubectl -n g-s03 patch configmap bloat --type merge --patch-file "$d/bloat.json" 2>&1) && continue
    case "$out" in *'database space exceeded'*) break ;; *) echo "unexpected error: $out"; return 1 ;; esac
  done
  rm -f "$d/bloat.json"
  g_wait 60 s03_alarm
}

s03_symptom() {
  g_say "Writes to the cluster fail while reads work."
  g_each <<'CMD'
kubectl -n g-s03 create configmap x --from-literal=a=b
kubectl get nodes
kubectl get --raw /readyz; echo
kubectl -n kube-system exec etcd-pg-gauntlet-control-plane -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key alarm list
CMD
}

s03_check() {
  g_check 'etcd has no alarm' s03_no_alarm
  g_check 'a write to the API server succeeds' s03_write_ok
  g_check 'the alarm stays clear after that write' s03_stays_clear
  g_check_result
}

s03_reset() {
  local rev name
  rev=$(g_etcdctl endpoint status -w json 2>/dev/null | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2)
  [ -n "$rev" ] && g_etcdctl compact "$rev"
  g_etcdctl defrag
  g_etcdctl alarm disarm
  for name in $(kubectl -n g-s03 get configmap -o name 2>/dev/null | grep -v 'kube-root-ca.crt'); do
    kubectl -n g-s03 delete "$name" --ignore-not-found
  done
  rm -rf "$G_HOME/work/03"
  g_wait 60 s03_no_alarm
}

# --- scenario 4: the kubelet of the worker is stopped -------------------------------

s04_unknown() { [ "$(kubectl get node "$G_NODE_WK" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = Unknown ]; }
s04_tainted() { kubectl get node "$G_NODE_WK" -o jsonpath='{range .spec.taints[*]}{.key}{"\n"}{end}' | grep -q '^node.kubernetes.io/unreachable$'; }
s04_kubelet_active() { [ "$(docker exec "$G_NODE_WK" systemctl is-active kubelet)" = active ]; }
s04_node_ready() { core_a_node_ready "$G_NODE_WK"; }
# Waits for the node only when the kubelet is already running again; fails at once if not.
s04_back() { s04_kubelet_active && g_wait 90 s04_node_ready; }

s04_prep() { :; }

s04_inject() {
  docker exec "$G_NODE_WK" systemctl stop kubelet || return 1
  g_wait 150 s04_unknown && g_wait 60 s04_tainted
}

s04_symptom() {
  g_say "The worker node has stopped reporting."
  g_each <<'CMD'
kubectl get nodes
kubectl get node pg-gauntlet-worker -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}{"\n"}'
kubectl get node pg-gauntlet-worker -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{"\n"}{end}'
CMD
}

s04_check() {
  g_check 'the kubelet on the worker is active' s04_kubelet_active
  g_check 'the worker is Ready and has no unreachable taint' s04_back
  g_check_result
}

s04_reset() {
  docker exec "$G_NODE_WK" systemctl start kubelet
  g_wait 150 s04_node_ready
}

# --- scenario 5: a stray CNI config on the worker -----------------------------------

readonly CORE_A_BROKEN_CNI=/etc/cni/net.d/05-g-broken.conflist
s05_dir_clean() { [ "$(docker exec "$G_NODE_WK" ls /etc/cni/net.d)" = 10-kindnet.conflist ]; }
s05_sandbox_failing() { kubectl -n g-s05 get events --field-selector reason=FailedCreatePodSandBox -o name 2>/dev/null | grep -q .; }
s05_pod_ready() { s05_dir_clean && g_wait 150 core_a_ready g-s05 demo; }

s05_prep() { g_ns 05 >/dev/null; }

s05_inject() {
  docker exec -i "$G_NODE_WK" sh -c "cat > $CORE_A_BROKEN_CNI" <<'JSON' || return 1
{"cniVersion": "1.0.0", "name": "g-broken", "plugins": [{"type": "g-missing"}]}
JSON
  core_a_pod_yaml g-s05 demo "$G_BUSYBOX" '["sleep","3600"]' pin | g_apply 05 >/dev/null || return 1
  g_wait 150 s05_sandbox_failing
}

s05_symptom() {
  g_say "A new Pod on the worker node stays ContainerCreating. The node is Ready."
  g_each <<'CMD'
kubectl get nodes
kubectl -n g-s05 get pod demo -o wide
kubectl -n g-s05 describe pod demo | sed -n '/^Events:/,$p'
CMD
}

s05_check() {
  g_check 'the test Pod is Ready' s05_pod_ready
  g_check '/etc/cni/net.d on the worker holds only 10-kindnet.conflist' s05_dir_clean
  g_check_result
}

s05_reset() {
  docker exec "$G_NODE_WK" rm -f "$CORE_A_BROKEN_CNI"
  kubectl -n g-s05 delete pod -l 'gauntlet.example/scenario=05,!gauntlet.example/prep' --now --ignore-not-found
  kubectl -n g-s05 delete events --all >/dev/null 2>&1
  return 0
}

# --- scenario 6: an image for the other CPU architecture ----------------------------

# core_a_foreign: the digest of the manifest for the architecture the node does not run.
core_a_foreign() {
  case "$(docker exec "$G_NODE_WK" uname -m)" in
    x86_64) printf '%s\n' "$CORE_A_BB_ARM64" ;;
    aarch64) printf '%s\n' "$CORE_A_BB_AMD64" ;;
    *) return 1 ;;
  esac
}
# core_a_foreign_runs: succeed if the node kernel has a binfmt_misc handler for the other architecture.
core_a_foreign_runs() {
  case "$(docker exec "$G_NODE_WK" uname -m)" in
    x86_64) docker exec "$G_NODE_WK" sh -c 'ls /proc/sys/fs/binfmt_misc 2>/dev/null' | grep -Eiq 'aarch64|arm' ;;
    aarch64) docker exec "$G_NODE_WK" sh -c 'ls /proc/sys/fs/binfmt_misc 2>/dev/null' | grep -Eiq 'x86|amd64|rosetta' ;;
  esac
}
s06_crashing() { kubectl -n g-s06 get pod demo -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}{.status.containerStatuses[0].lastState.terminated.exitCode}' 2>/dev/null | grep -q 255; }
s06_backoff() { kubectl -n g-s06 get events --field-selector reason=BackOff -o name 2>/dev/null | grep -q .; }
# True once the Pod no longer names the foreign image; false at once while it does.
s06_image_changed() { [ "$(kubectl -n g-s06 get pod demo -o jsonpath='{.spec.containers[0].image}' 2>/dev/null)" != "$(core_a_foreign)" ]; }
s06_ready() { s06_image_changed && g_wait 120 core_a_ready g-s06 demo; }
s06_stable() {
  local a b
  a=$(kubectl -n g-s06 get pod demo -o jsonpath='{.status.containerStatuses[0].restartCount}'); sleep 20
  b=$(kubectl -n g-s06 get pod demo -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ -n "$a" ] && [ "$a" = "$b" ]
}

s06_prep() {
  g_ns 06 >/dev/null || return 1
  # Pull the foreign image now, so the inject does not wait for the registry.
  docker exec "$G_NODE_WK" crictl pull "$(core_a_foreign)" >/dev/null 2>&1
  return 0
}

s06_inject() {
  local foreign
  foreign=$(core_a_foreign) || { echo "unsupported node architecture"; return 1; }
  if core_a_foreign_runs; then echo "this host can run the other architecture (binfmt_misc): scenario 6 is unavailable here"; return 1; fi
  core_a_pod_yaml g-s06 demo "$foreign" '["/bin/sleep","3600"]' pin | g_apply 06 >/dev/null || return 1
  g_wait 240 s06_crashing || return 1
  g_wait 120 s06_backoff
}

s06_symptom() {
  g_say "A Pod in the namespace g-s06 keeps failing."
  g_each <<'CMD'
kubectl -n g-s06 get pod demo
kubectl -n g-s06 describe pod demo | sed -n '/^Events:/,$p'
kubectl -n g-s06 logs demo
CMD
}

s06_check() {
  g_check 'the test Pod is Ready' s06_ready
  g_check 'its restart count does not grow for 20 seconds' s06_stable
  g_check_result
}

s06_reset() {
  kubectl -n g-s06 delete pod -l 'gauntlet.example/scenario=06,!gauntlet.example/prep' --now --ignore-not-found
  kubectl -n g-s06 delete events --all >/dev/null 2>&1
  return 0
}

# --- scenario 7: a client certificate that has expired -------------------------------

s07_dir() { printf '%s\n' "$G_HOME/work/07"; }
s07_refused() { kubectl --kubeconfig "$(s07_dir)/alice.kubeconfig" get pods -n g-s07 --request-timeout=10s 2>&1 | grep -q Unauthorized; }
s07_lists() { kubectl --kubeconfig "$(s07_dir)/alice.kubeconfig" get pods -n g-s07 -o name --request-timeout=10s; }
s07_cert_valid() {
  kubectl --kubeconfig "$(s07_dir)/alice.kubeconfig" config view --raw -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d | openssl x509 -noout -checkend 60
}

s07_prep() {
  g_ns 07 >/dev/null || return 1
  g_apply 07 >/dev/null <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: pod-reader, namespace: g-s07}
rules:
  - {apiGroups: [""], resources: [pods], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: alice-pod-reader, namespace: g-s07}
subjects:
  - {kind: User, name: alice, apiGroup: rbac.authorization.k8s.io}
roleRef: {kind: Role, name: pod-reader, apiGroup: rbac.authorization.k8s.io}
YAML
}

s07_inject() {
  local d b e server rc
  d=$(s07_dir)
  rm -rf "$d"; mkdir -p "$d" && chmod 700 "$d" || return 1
  command -v openssl >/dev/null 2>&1 || { echo "openssl is not installed"; return 1; }
  # alice's key and request.
  openssl req -new -newkey rsa:2048 -nodes -keyout "$d/alice.key" -out "$d/alice.csr" -subj "/CN=alice" >/dev/null 2>&1 || return 1
  chmod 600 "$d/alice.key"
  # The cluster CA: the certificate is public; the key is read for a moment, never printed, then deleted.
  docker exec "$G_NODE_CP" cat /etc/kubernetes/pki/ca.crt > "$d/ca.crt" || return 1
  (umask 077; docker exec "$G_NODE_CP" cat /etc/kubernetes/pki/ca.key > "$d/ca.key") || { rm -f "$d/ca.key"; return 1; }
  cat > "$d/ca.cnf" <<'CNF'
[ca]
default_ca = CA_default
[CA_default]
dir = .
database = ./index.txt
new_certs_dir = .
serial = ./serial
default_md = sha256
policy = policy_any
unique_subject = no
copy_extensions = none
x509_extensions = v3_client
[policy_any]
commonName = supplied
[v3_client]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
CNF
  : > "$d/index.txt"; echo 01 > "$d/serial"
  b=$(/usr/bin/env python3 -I -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(days=3)).strftime("%Y%m%d%H%M%SZ"))')
  e=$(/usr/bin/env python3 -I -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(days=1)).strftime("%Y%m%d%H%M%SZ"))')
  (cd "$d" && openssl ca -batch -config ca.cnf -cert ca.crt -keyfile ca.key -in alice.csr -out alice.crt -notext -startdate "$b" -enddate "$e" >openssl.log 2>&1)
  rc=$?
  rm -f "$d/ca.key"
  [ "$rc" -eq 0 ] || { echo "openssl ca failed"; tail -n 5 "$d/openssl.log"; return 1; }
  rm -f "$d/index.txt"* "$d/serial"* "$d/ca.cnf" "$d"/0*.pem "$d/openssl.log"
  server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  kubectl config --kubeconfig "$d/alice.kubeconfig" set-cluster "$G_CLUSTER" --server="$server" --certificate-authority="$d/ca.crt" --embed-certs=true >/dev/null || return 1
  kubectl config --kubeconfig "$d/alice.kubeconfig" set-credentials alice --client-certificate="$d/alice.crt" --client-key="$d/alice.key" --embed-certs=true >/dev/null || return 1
  kubectl config --kubeconfig "$d/alice.kubeconfig" set-context alice --cluster="$G_CLUSTER" --user=alice --namespace=g-s07 >/dev/null || return 1
  kubectl config --kubeconfig "$d/alice.kubeconfig" use-context alice >/dev/null || return 1
  chmod 600 "$d/alice.kubeconfig"
  g_wait 30 s07_refused
}

s07_symptom() {
  g_say 'A teammate'"'"'s kubeconfig is $(dirname "$KUBECONFIG")/work/07/alice.kubeconfig. It no longer works for her.'
  g_each <<'CMD'
kubectl --kubeconfig "$(dirname "$KUBECONFIG")/work/07/alice.kubeconfig" get pods -n g-s07
kubectl get pods -n g-s07
CMD
}

s07_check() {
  g_check 'the teammate'"'"'s kubeconfig lists the Pods of g-s07' s07_lists
  g_check 'the certificate in that kubeconfig has not expired' s07_cert_valid
  g_check_result
}

s07_reset() {
  local name user
  rm -rf "$(s07_dir)"
  # CertificateSigningRequests the reader's fix made (a request from the admin
  # credential for the client signer), approved or not.
  for name in $(kubectl get csr -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.signerName}{" "}{.spec.username}{"\n"}{end}' 2>/dev/null | awk '$2=="kubernetes.io/kube-apiserver-client" && $3=="kubernetes-admin" {print $1}'); do
    kubectl delete csr "$name" --ignore-not-found
  done
  return 0
}
