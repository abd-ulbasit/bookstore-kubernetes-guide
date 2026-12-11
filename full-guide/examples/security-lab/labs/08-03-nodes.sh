#!/usr/bin/env bash
# Lab 08.03, node health steps 11a to 11m. Tier A (kind).
#
# What it shows. Two things about a node that the chapter's node-level step
# does not cover. First, node-problem-detector (NPD) run as a DaemonSet: a
# kernel log line is injected on a kind node, and the node event and node
# condition that NPD raises from it are read back. The namespace NPD runs in is
# labelled for exactly what NPD needs and no more. Second, a NotReady runbook
# on a three-node cluster: the kubelet of one worker is stopped, the Ready
# condition goes Unknown, the node.kubernetes.io/unreachable taint appears,
# Pods are evicted once their (shortened) toleration runs out, and the kubelet
# is started again to show the recovery.
#
# What it creates. Its own kind cluster, p08-03-nodes (one control-plane node
# and two workers), in its own kubeconfig file, so no cluster of yours is
# touched. It refuses to run if a cluster of that name exists, and it checks
# that the kubectl context starts with kind-. In that cluster it creates two
# namespaces: p08-03-nodes, labelled restricted, for the test Deployments, and
# p08-03-npd, for NPD, which is labelled privileged for enforce and restricted
# for audit and warn (the reasons are in steps 11e and 11f). It deletes the
# cluster at the end. A kind node is a container on the machine that runs
# kind, so stopping a kubelet means `docker exec` into that container. Nothing
# here reaches a cloud account.
#
# The planned cluster input for the runner workflow is kind, which gives one
# node. This script builds its own three-node cluster from the same node image
# and the same Pod Security default as examples/security-lab/kind/, and the
# workflow's own cluster stays idle.
#
# Two kind caveats that the transcript shows. All kind nodes share the kernel of
# the machine that runs them, so a line written to /dev/kmsg on one node is in
# the kernel log of every node, and NPD on each of them reports it. And a
# three-node cluster can exhaust the host's inotify instance limit (a kind
# known issue), which breaks a kubelet restart. Step 11b raises the limit, for
# the whole host until it reboots, only when it is below kind's recommended
# value, through a short privileged busybox container.
#
# Tools. kind and kubectl are downloaded here at a pinned release and checked
# against the SHA-256 published beside it. Third-party images are pinned by
# digest.
#
# The steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
CLUSTER=p08-03-nodes
NS=p08-03-nodes
NPDNS=p08-03-npd
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
NPD_IMAGE=registry.k8s.io/node-problem-detector/node-problem-detector@sha256:a222c1bc31efe64a5698e8ba4ac7acf7f09f065eb2fbfb5c436488439decd69a # v1.37.0
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin policies
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac

# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac

# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file
# with the pin and the pin with the published checksum file.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub
  got=$(sha256_of "$5")
  pub=$(curl -fsSL "$4" | cut -d' ' -f1)
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; return 1; }
}

echo '## step 11a: the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
run <<'CMD'
kind version; kubectl version --client | head -1
CMD

echo '## step 11b: the inotify limits of the host, which a three-node cluster can exhaust (a kind known issue)'
run <<'CMD'
for k in max_user_instances max_user_watches; do echo "fs.inotify.$k = $(docker run --rm "$BUSYBOX" cat /proc/sys/fs/inotify/$k)"; done
CMD
for pair in max_user_instances=512 max_user_watches=524288; do
  k=${pair%=*}; want=${pair#*=}
  [ "$(docker run --rm "$BUSYBOX" cat /proc/sys/fs/inotify/$k)" -ge "$want" ] || { printf '$ docker run --rm --privileged busybox sysctl -w fs.inotify.%s=%s\n' "$k" "$want"; docker run --rm --privileged "$BUSYBOX" sysctl -w "fs.inotify.$k=$want" 2>&1; echo; }
done

echo '## step 11c: a three-node kind cluster of its own, Pod Security restricted by default'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $work/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
  - role: worker
    image: $NODE_IMAGE
  - role: worker
    image: $NODE_IMAGE
YAML
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
have_cluster=1
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl get nodes
CMD
CP=$CLUSTER-control-plane

echo '## step 11d: the two namespaces, and why the one for NPD is not restricted'
cat >namespaces.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p08-03-nodes
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-03-npd
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
YAML
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns "$NS" "$NPDNS" -L pod-security.kubernetes.io/enforce -L pod-security.kubernetes.io/warn
CMD

# The NPD manifests. NPD reads the kernel log through the device file /dev/kmsg
# on the node, which is a hostPath volume, and talks to the API server with its
# own ServiceAccount to write the node's conditions and events. The image
# carries its monitor configuration in /config, and its default entry point
# starts the kernel monitor and the read-only filesystem monitor.
cat >npd-rbac.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: node-problem-detector
  namespace: $NPDNS
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p08-03-npd
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:node-problem-detector
subjects:
  - kind: ServiceAccount
    name: node-problem-detector
    namespace: $NPDNS
YAML
cat >npd.yaml <<YAML
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-problem-detector
  namespace: $NPDNS
  labels:
    app: node-problem-detector
spec:
  selector:
    matchLabels:
      app: node-problem-detector
  template:
    metadata:
      labels:
        app: node-problem-detector
    spec:
      serviceAccountName: node-problem-detector
      automountServiceAccountToken: true
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: node-problem-detector
          # registry.k8s.io node-problem-detector v1.37.0, pinned by digest
          image: $NPD_IMAGE
          args: ["--logtostderr"]
          env:
            - name: NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
          securityContext:
            privileged: true
            readOnlyRootFilesystem: true
          resources:
            requests:
              cpu: 20m
              memory: 64Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: kmsg
              mountPath: /dev/kmsg
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: kmsg
          hostPath:
            path: /dev/kmsg
            type: CharDevice
YAML

echo '## step 11e: deliberate: the NPD DaemonSet checked against a restricted namespace, to see what it needs'
run <<'CMD'
sed "s/namespace: $NPDNS/namespace: $NS/" npd.yaml | kubectl apply --dry-run=server -f - 2>&1 | head -n 5
CMD

# Three probe Pods, the same image and the same volume, that differ only in the
# container's securityContext. Each runs only the read-only filesystem monitor.
probe() { # probe NAME SECURITYCONTEXT-YAML(indented)
  cat >"probe-$1.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: probe-$1
  namespace: $NPDNS
spec:
  serviceAccountName: node-problem-detector
  nodeName: $CLUSTER-worker
  restartPolicy: Never
  containers:
    - name: npd
      image: $NPD_IMAGE
      args: ["--logtostderr", "--config.system-log-monitor=/config/readonly-monitor.json"]
      env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: spec.nodeName
      securityContext:
$2
      volumeMounts:
        - name: kmsg
          mountPath: /dev/kmsg
          readOnly: true
  volumes:
    - name: kmsg
      hostPath:
        path: /dev/kmsg
        type: CharDevice
YAML
}
probe a '        privileged: false
        allowPrivilegeEscalation: false
        runAsUser: 0
        capabilities:
          drop: ["ALL"]
          add: ["SYSLOG"]'
probe b '        privileged: true
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534'
probe c '        privileged: true'

echo '## step 11f: deliberate: what the node allows a Pod to read of its kernel log'
run <<'CMD'
W1=$CLUSTER-worker
echo "dmesg_restrict on the node: $(docker exec "$W1" cat /proc/sys/kernel/dmesg_restrict)"
docker exec "$W1" stat -c '%n %A %U:%G' /dev/kmsg
CMD
run <<'CMD'
kubectl apply -f npd-rbac.yaml
for p in a b c; do kubectl apply -f probe-$p.yaml 2>&1 | grep -v '^Warning'; done
CMD
for _ in $(seq 1 30); do
  [ "$(kubectl get pods -n "$NPDNS" -l '!app' --no-headers 2>/dev/null | grep -cE 'Running|Error')" -ge 3 ] && break; sleep 2
done
sleep 5
run <<'CMD'
for p in a b c; do
  echo "probe-$p: $(kubectl get pod probe-$p -n "$NPDNS" -o jsonpath='{.spec.containers[0].securityContext}')"
  echo "  phase: $(kubectl get pod probe-$p -n "$NPDNS" -o jsonpath='{.status.phase}')"
  echo "  log: $(kubectl logs probe-$p -n "$NPDNS" | grep -m1 -oE 'failed to create kmsg parser: .*|Problem detector started')"
done
CMD
kubectl delete pod probe-a probe-b probe-c -n "$NPDNS" --wait=true >/dev/null 2>&1

echo '## step 11g: install NPD'
run <<'CMD'
kubectl apply -f npd.yaml
kubectl rollout status daemonset/node-problem-detector -n "$NPDNS" --timeout=180s
kubectl get pods -n "$NPDNS" -o wide
CMD
for _ in $(seq 1 30); do [ "$(kubectl get nodes -o jsonpath='{.items[*].status.conditions[?(@.type=="ReadonlyFilesystem")].status}' 2>/dev/null)" = "False False False" ] && break; sleep 2; done
run <<'CMD'
kubectl logs daemonset/node-problem-detector -n "$NPDNS" 2>/dev/null | grep -E 'Start log monitor|Problem detector started' | sed -E 's/^[IEWF][0-9]+ [0-9:.]+ +[0-9]+ //'
CMD
run <<'CMD'
kubectl get nodes -o custom-columns='NODE:.metadata.name,READONLY:.status.conditions[?(@.type=="ReadonlyFilesystem")].status,DEADLOCK:.status.conditions[?(@.type=="KernelDeadlock")].status'
CMD
run <<'CMD'
kubectl exec daemonset/node-problem-detector -n "$NPDNS" -- sed -n '/"rules"/,$p' /config/readonly-monitor.json 2>/dev/null
CMD

echo '## step 11h: write a kernel log line on one node and read the event NPD raises'
run <<'CMD'
W1=$CLUSTER-worker
docker exec "$W1" sh -c "echo 'kernel: BUG: unable to handle kernel NULL pointer dereference at TESTING' > /dev/kmsg"
CMD
for _ in $(seq 1 30); do [ "$(kubectl get events -A --field-selector reason=KernelOops --no-headers 2>/dev/null | wc -l)" -ge 3 ] && break; sleep 2; done
run <<'CMD'
kubectl get events -A --field-selector reason=KernelOops
CMD

echo '## step 11i: a line NPD turns into a node condition'
run <<'CMD'
docker exec "$W1" sh -c "echo 'kernel: EXT4-fs (sda1): Remounting filesystem read-only' > /dev/kmsg"
CMD
for _ in $(seq 1 30); do [ "$(kubectl get nodes -o jsonpath='{.items[*].status.conditions[?(@.type=="ReadonlyFilesystem")].status}' 2>/dev/null)" = "True True True" ] && break; sleep 3; done
run <<'CMD'
kubectl get node "$W1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}{"\n"}{end}'
CMD
run <<'CMD'
kubectl get nodes -o custom-columns='NODE:.metadata.name,READONLY:.status.conditions[?(@.type=="ReadonlyFilesystem")].status'
CMD
run <<'CMD'
kubectl get events -A --field-selector reason=FilesystemIsReadOnly
CMD
run <<'CMD'
docker exec "$W1" sh -c 'touch /tmp/rw-probe && echo "the filesystem is still writable" && rm /tmp/rw-probe'
kubectl get node "$W1" -o jsonpath='unschedulable={.spec.unschedulable} taints={.spec.taints}{"\n"}'
CMD
check "NPD raised the ReadonlyFilesystem condition on the node" test "$(kubectl get node "$W1" -o jsonpath='{.status.conditions[?(@.type=="ReadonlyFilesystem")].status}')" = True

echo '## step 11j: NotReady runbook, before: two Deployments, one with a short toleration'
cat >apps.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe-app
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: probe-app
  namespace: $NS
spec:
  replicas: 2
  selector:
    matchLabels:
      app: probe-app
  template:
    metadata:
      labels:
        app: probe-app
    spec:
      serviceAccountName: probe-app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      tolerations:
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              app: probe-app
      containers:
        - name: app
          # busybox:1.36, pinned by digest
          image: $BUSYBOX
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: plain-app
  namespace: $NS
spec:
  replicas: 2
  selector:
    matchLabels:
      app: plain-app
  template:
    metadata:
      labels:
        app: plain-app
    spec:
      serviceAccountName: probe-app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              app: plain-app
      containers:
        - name: app
          # busybox:1.36, pinned by digest
          image: $BUSYBOX
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
YAML
run <<'CMD'
kubectl apply -f apps.yaml
kubectl rollout status deployment/probe-app deployment/plain-app -n "$NS" --timeout=180s
CMD
run <<'CMD'
kubectl get pods -n "$NS" -o wide
CMD
run <<'CMD'
kubectl get pod -n "$NS" -l app=plain-app -o jsonpath='{range .items[0].spec.tolerations[*]}{.key} {.effect} tolerationSeconds={.tolerationSeconds}{"\n"}{end}'
kubectl get pod -n "$NS" -l app=probe-app -o jsonpath='{range .items[0].spec.tolerations[*]}{.key} {.effect} tolerationSeconds={.tolerationSeconds}{"\n"}{end}'
CMD
run <<'CMD'
T=$(kubectl get pods -n "$NS" -l app=probe-app -o jsonpath='{.items[0].spec.nodeName}')
echo "target node: $T"
kubectl get lease "$T" -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
echo "now                $(date -u +%Y-%m-%dT%H:%M:%SZ)"
CMD

node_state() {
  local r t
  r=$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>&1)
  t=$(kubectl get node "$1" -o jsonpath='{range .spec.taints[*]}{.key}:{.effect},{end}' 2>&1)
  echo "Ready=$r taints=[${t%,}]"
}
# follow_node NODE WANT MAXSECS: print the state when it changes, until it holds WANT
follow_node() {
  local start=$SECONDS last="" cur
  while [ $((SECONDS - start)) -le "$3" ]; do
    cur=$(node_state "$1")
    if [ "$cur" != "$last" ]; then printf 't+%03ds %s\n' $((SECONDS - T0)) "$cur"; last=$cur; fi
    case "$cur" in *"$2"*) return 0 ;; esac
    sleep 3
  done
  echo "timed out after $3 s waiting for: $2"; return 1
}

echo '## step 11k: NotReady runbook, deliberate: stop the kubelet on the target node'
run <<'CMD'
docker exec "$T" systemctl stop kubelet
docker exec "$T" systemctl is-active kubelet
CMD
T0=$SECONDS
echo '# kubectl get node "$T" -w, sampled here every 3 s; a line is printed when the Ready status or the taints change'
follow_node "$T" 'unreachable' 240
check "the node went Unknown and was tainted unreachable" test "$(kubectl get node "$T" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = Unknown
run <<'CMD'
kubectl get node "$T" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}{"\n"}'
kubectl get node "$T" -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{" added "}{.timeAdded}{"\n"}{end}'
kubectl get lease "$T" -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
kubectl get nodes
CMD
echo '# kubectl get pods -n "$NS" -o wide, sampled every 3 s until the Pod of probe-app on the target node is gone from its Deployment'
last=""
for _ in $(seq 1 60); do
  cur=$(kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,NODE:.spec.nodeName,STATUS:.status.phase,DELETING:.metadata.deletionTimestamp' --no-headers | sort)
  if [ "$cur" != "$last" ]; then printf 't+%03ds\n%s\n' $((SECONDS - T0)) "$cur"; last=$cur; fi
  [ "$(kubectl get pods -n "$NS" -l app=probe-app --field-selector spec.nodeName="$T" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{end}')" != "" ] && [ "$(kubectl get pods -n "$NS" -l app=probe-app -o jsonpath='{range .items[*]}{.status.phase}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' | grep -c '^Running $')" = 2 ] && break
  sleep 3
done
echo
OLD=$(kubectl get pods -n "$NS" -l app=probe-app --field-selector spec.nodeName="$T" -o jsonpath='{.items[0].metadata.name}')
run <<'CMD'
kubectl get pods -n "$NS" -o wide
CMD
run <<'CMD'
kubectl get events -n "$NS" --field-selector reason=TaintManagerEviction
kubectl get events -A --field-selector involvedObject.name="$T",reason=NodeNotReady
CMD
run <<'CMD'
docker exec "$T" crictl ps --name app
CMD

echo '## step 11l: NotReady runbook, recovery: start the kubelet again'
run <<'CMD'
docker exec "$T" systemctl start kubelet
docker exec "$T" systemctl is-active kubelet
CMD
T0=$SECONDS
follow_node "$T" 'Ready=True taints=[]' 150
echo
run <<'CMD'
kubectl wait --for=delete pod/"$OLD" -n "$NS" --timeout=90s
CMD
run <<'CMD'
kubectl get nodes
kubectl get pods -n "$NS" -o wide
CMD
check "the node is Ready again with no taints" test "$(node_state "$T")" = 'Ready=True taints=[]'

echo '## step 11m: tear down what the lab created'
run <<'CMD'
kubectl delete -f apps.yaml --wait=true
kubectl delete -f npd.yaml --wait=true
kubectl delete -f npd-rbac.yaml
kubectl delete -f namespaces.yaml --wait=true
CMD
run <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0
echo '## done'
[ "$FAILS" = 0 ] || { echo "$FAILS check(s) failed" >&2; exit 1; }
