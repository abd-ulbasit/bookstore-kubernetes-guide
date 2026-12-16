#!/usr/bin/env bash
# Appendix A, kubectl ergonomics, steps 11a to 11i: what kubectl 1.37 added for
# the person who types it all day. `explain --recursive --max-depth`, the
# KYAML output format (`-o kyaml`, Stable in 1.37), kuberc aliases and
# defaults (Beta in 1.37), the kuberc credential-plugin policy, custom columns
# and JSONPath, and kubectl plugins found on PATH. Tier A (a kind cluster).
#
# Run this ONLY against a kind cluster you own. The script refuses any kubectl
# context that is not a kind cluster. It creates the namespace pa-kubectl
# (Pod Security restricted), one ServiceAccount, one small busybox Deployment
# and one ConfigMap. The kuberc files and the plugins it writes live in a
# temporary directory and are reached through the KUBERC variable and PATH,
# so your own PATH is never touched, and KUBERC=off keeps your own
# ~/.kube/kuberc from being read. Everything it made is deleted at the end.
# Nothing reaches a cloud account, and nothing is downloaded: krew is not
# installed (the appendix cites it instead).
#
# Its output is appended to the chapter's transcript as steps 11a to 11i. The image is busybox, pinned by
# digest. It needs kubectl 1.37 or newer, jq and a kind cluster on a local
# Docker engine (the footprint step reads docker stats).
set +e

NS=pa-kubectl
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # busybox:1.36
export NS BUSYBOX

# Read a command from stdin, print it exactly as written, then run it. Each
# block runs in a subshell, so an export in one step (KUBERC, PATH,
# KUBECONFIG) does not reach the next.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; ( eval "$cmd" ) 2>&1; echo; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }
command -v docker >/dev/null 2>&1 || { echo "docker is not installed" >&2; exit 2; }
minor=$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.minor' | tr -dc 0-9)
[ "${minor:-0}" -ge 37 ] || { echo "this lab needs kubectl 1.37 or newer" >&2; exit 2; }
kubectl kuberc view --help >/dev/null 2>&1 || { echo "this lab needs kubectl 1.37 or newer (kubectl kuberc)" >&2; exit 2; }
kubectl get namespace "$NS" >/dev/null 2>&1 && { echo "refusing to run: namespace $NS exists; delete the old lab first" >&2; exit 2; }

work=$(mktemp -d) || exit 1
export work
cleanup() { kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
# Nothing in this lab may read or write the real kuberc file. Unset, kubectl
# 1.37 reads $HOME/.kube/kuberc on every command, so turn the file off. The
# steps that need a kuberc file set KUBERC to their own.
export KUBERC=off

echo '## step 11a: the client, and a namespace with one small Deployment'
run <<'CMD'
kubectl version --client -o json | jq -r '.clientVersion.gitVersion'
kubectl config current-context | sed 's/^kind-.*/kind-<lab cluster>/'
CMD
run <<'CMD'
kubectl create namespace "$NS"
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create serviceaccount web-sa -n "$NS"
kubectl patch serviceaccount web-sa -n "$NS" -p '{"automountServiceAccountToken": false}'
CMD
cat > "$work/web.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  labels: {app: web}
spec:
  replicas: 2
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      serviceAccountName: web-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: web
          image: $BUSYBOX
          command: ["/bin/sh", "-c", "sleep 3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl create -n "$NS" -f "$work/web.yaml"
kubectl rollout status deploy/web -n "$NS" --timeout=180s
kubectl create configmap demo -n "$NS" --from-literal=country=NO --from-literal=answer=yes --from-literal=version=1.10 --from-literal=mode=0755
kubectl get pods -n "$NS" -l app=web --no-headers | wc -l
CMD

echo '## step 11b: explain --recursive, and --max-depth to cap it'
run <<'CMD'
for d in 1 2 3; do printf 'max-depth=%s: %s lines\n' "$d" "$(kubectl explain deploy.spec --recursive --max-depth=$d | wc -l)"; done
printf 'no cap: %s lines\n' "$(kubectl explain deploy.spec --recursive | wc -l)"
CMD
run <<'CMD'
kubectl explain pod.spec.securityContext -R --max-depth=1
CMD
run <<'CMD'
# deliberate: --max-depth is refused without --recursive
kubectl explain deploy.spec --max-depth=2; echo "exit $?"
CMD

echo '## step 11c: KYAML, every string quoted and no indentation to get wrong'
run <<'CMD'
kubectl get configmap demo -n "$NS" -o yaml | sed -n '/^data:/,/^kind:/p'
kubectl get configmap demo -n "$NS" -o kyaml
CMD
run <<'CMD'
for o in yaml json kyaml; do printf '%-5s %s lines\n' "$o" "$(kubectl get deploy web -n "$NS" -o $o | wc -l)"; done
kubectl get deploy web -n "$NS" -o kyaml | sed -n '1,16p'
CMD
run <<'CMD'
# KYAML is valid YAML: the API server accepts it back unchanged
kubectl get configmap demo -n "$NS" -o kyaml | kubectl replace --dry-run=server -f -
kubectl get configmap demo -n "$NS" -o kyaml | head -n 1
CMD
run <<'CMD'
# the KUBECTL_KYAML gate of 1.34 to 1.36 is gone in 1.37
KUBECTL_KYAML=false kubectl get configmap demo -n "$NS" -o kyaml | head -n 3
CMD

echo '## step 11d: custom columns and JSONPath'
cat > "$work/pods.cols" <<'COLS'
NAME                 PHASE         QOS               RUNASUSER                        READONLY
.metadata.name       .status.phase .status.qosClass  .spec.securityContext.runAsUser  .spec.containers[0].securityContext.readOnlyRootFilesystem
COLS
run <<'CMD'
kubectl get pods -n "$NS" -l app=web -o custom-columns-file="$work/pods.cols" | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/'
kubectl get pods -n "$NS" -l app=web -o custom-columns='QOS:.status.qosClass,READY:.status.conditions[?(@.type=="Ready")].status' --no-headers | sort | uniq -c
CMD
run <<'CMD'
kubectl get pod -n "$NS" -l app=web -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\t"}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c
kubectl get nodes -o jsonpath='{.items[0].metadata.labels.kubernetes\.io/hostname}{"\n"}'
kubectl get deploy web -n "$NS" -o jsonpath-as-json='{.spec.template.spec.containers[*].securityContext.capabilities}'
CMD
run <<'CMD'
kubectl get deploy web -n "$NS" -o jsonpath='{.spec.template.spec.nodeSelector.disktype}'; echo "exit $?"
# deliberate: the same missing key is an error once missing keys are not allowed
kubectl get deploy web -n "$NS" -o jsonpath='{.spec.template.spec.nodeSelector.disktype}' --allow-missing-template-keys=false 2>&1 | head -n 1
CMD
run <<'CMD'
# deliberate: JSONPath has no regular expressions
kubectl get pods -n "$NS" -o jsonpath='{.items[?(@.metadata.name=~/web/)].metadata.name}'; echo "exit $?"
kubectl get pods -n "$NS" -o json | jq -r '.items[] | select(.metadata.name | test("^web-")) | .metadata.name' | wc -l
CMD

echo '## step 11e: kuberc, aliases and defaults in a file of its own'
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\n' > "$work/kuberc"
run <<'CMD'
export KUBERC="$work/kuberc"
kubectl kuberc set --section aliases --name podsx --command get --prependarg pods --option output=wide --option namespace="$NS" | sed "s#$work#<tmp>#"
kubectl kuberc set --section defaults --command delete --option interactive=true | sed "s#$work#<tmp>#"
kubectl kuberc view
CMD
run <<'CMD'
export KUBERC="$work/kuberc"
kubectl podsx | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/' | awk '{print $1, $2, $3, $7}'
kubectl podsx -o name | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/'
CMD
run <<'CMD'
export KUBERC="$work/kuberc"
echo n | kubectl delete configmap demo -n "$NS"
kubectl get configmap demo -n "$NS" -o name
CMD
run <<'CMD'
KUBERC=off kubectl podsx; echo "exit $?"
CMD
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\naliases:\n- name: get\n  command: describe\n' > "$work/kuberc-shadow"
run <<'CMD'
# an alias named like a built-in command ("get" runs "describe") is ignored
KUBERC="$work/kuberc-shadow" kubectl get namespace "$NS" -o name; echo "exit $?"
CMD

echo '## step 11f: kuberc, the credential-plugin policy'
cat > "$work/exec-kubeconfig" <<'KC'
apiVersion: v1
kind: Config
clusters:
  - name: unreachable
    cluster: {server: "https://cluster.invalid:6443"}
users:
  - name: helper
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: "false"
        interactiveMode: Never
contexts:
  - name: helper
    context: {cluster: unreachable, user: helper}
current-context: helper
KC
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\n' > "$work/kuberc-deny"
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\n' > "$work/kuberc-allow"
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\n' > "$work/kuberc-allow-false"
run <<'CMD'
KUBERC="$work/kuberc-deny" kubectl kuberc set --section credentialplugin --policy DenyAll | sed "s#$work#<tmp>#"
KUBERC="$work/kuberc-allow" kubectl kuberc set --section credentialplugin --policy Allowlist --allowlist-entry command=cloud-credential-helper | sed "s#$work#<tmp>#"
KUBERC="$work/kuberc-allow-false" kubectl kuberc set --section credentialplugin --policy Allowlist --allowlist-entry command=false | sed "s#$work#<tmp>#"
KUBERC="$work/kuberc-allow" kubectl kuberc view
CMD
run <<'CMD'
# the kubeconfig names an exec plugin, "false"; the server address does not resolve
export KUBECONFIG="$work/exec-kubeconfig"
echo "no kuberc:       $(kubectl version 2>&1 | tail -n 1)"
echo "DenyAll:         $(KUBERC="$work/kuberc-deny" kubectl version 2>&1 | tail -n 1)"
echo "Allowlist, no:   $(KUBERC="$work/kuberc-allow" kubectl version 2>&1 | tail -n 1)"
echo "Allowlist, yes:  $(KUBERC="$work/kuberc-allow-false" kubectl version 2>&1 | tail -n 1)"
CMD

echo '## step 11g: plugins are executables on PATH, and they run as you'
mkdir "$work/bin"
cat > "$work/bin/kubectl-whoami_ns" <<'PLUGIN'
#!/bin/sh
# prints what a plugin inherits from the kubectl that started it
echo "context:    $(kubectl config current-context | sed 's/^kind-.*/kind-<lab cluster>/')"
echo "KUBECONFIG: $([ -n "$KUBECONFIG" ] && echo inherited || echo unset)"
echo "pods in $1: $(kubectl get pods -n "$1" --no-headers | wc -l)"
PLUGIN
chmod +x "$work/bin/kubectl-whoami_ns"
printf '#!/bin/sh\necho "never runs"\n' > "$work/bin/kubectl-version"; chmod +x "$work/bin/kubectl-version"
printf '#!/bin/sh\necho "not executable"\n' > "$work/bin/kubectl-noexec"
# PATH is cut down to the lab's directory, so the list holds only these plugins
# (a real PATH lists every kubectl-* executable on it).
ln -s "$(command -v kubectl)" "$work/bin/kubectl"
run <<'CMD'
export PATH="$work/bin:/usr/bin:/bin"
kubectl plugin list 2>&1 | sed "s#$work#<tmp>#"; echo "exit ${PIPESTATUS[0]}"
CMD
run <<'CMD'
export PATH="$work/bin:/usr/bin:/bin"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"  # a plugin inherits the environment
kubectl whoami-ns "$NS"
kubectl version --client | head -n 1
CMD

echo '## step 11h: the footprint of this lab'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${ctx#kind-}-control-plane"
cat /proc/pressure/memory
CMD

echo '## step 11i: tear down what the lab created'
run <<'CMD'
kubectl delete namespace "$NS" --wait=true --timeout=120s
kubectl get namespace "$NS" 2>&1
CMD
echo '## done'
