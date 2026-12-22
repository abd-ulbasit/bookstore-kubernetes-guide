# Appendix G gauntlet: the helpers every other file uses. Sourced, never run.
#
# This file is frozen with the framework. A pack file or a recording script
# reads it and never edits it. It runs nothing at source time except to set
# variables and define functions, and it makes no docker call.
#
# It is written for bash 3.2 and later (the macOS default): no associative
# arrays, no mapfile, no case-changing expansions.
#
# The environment it reads: G_HOME (where the state lives), G_VARIANT, G_SEED
# and G_SMOKE (read by the harness). Nothing else.

[ -n "${G_LIB_LOADED:-}" ] && return 0
G_LIB_LOADED=1

# --- the cluster and its pins -------------------------------------------------
# The cluster name is fixed. Every node, context and container name below is
# derived from it, so no other cluster can be touched by mistake.
readonly G_CLUSTER=pg-gauntlet
readonly G_CTX=kind-pg-gauntlet
readonly G_NODE_CP=pg-gauntlet-control-plane
readonly G_NODE_WK=pg-gauntlet-worker
readonly G_KIND_V=v0.33.0 G_KUBECTL_V=v1.37.2 G_HELM_V=v3.22.2
readonly G_NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
readonly G_BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
readonly G_CURL=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # 8.10.1
readonly G_ETCD_QUOTA=33554432 # 32 MiB, the core pack only

G_HOME=${G_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/g-gauntlet}
G_FAILS=0
G_REGISTRY=
G_REG_ERR=
G_PHASE=
G_SCEN=
G_CUR_FILE=

# The SHA-256 of each download, copied from the file each project publishes
# beside its release. g_get_tool compares the download with the pin and the pin
# with the published file, so a changed pin and a changed release both stop.
g_os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) g_arch=amd64 ;; aarch64|arm64) g_arch=arm64 ;; *) g_arch=unsupported ;; esac
case "$g_os-$g_arch" in
  linux-amd64)  G_KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d G_KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 G_HELM_SHA=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd ;;
  linux-arm64)  G_KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 G_KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 G_HELM_SHA=1206981b10ab2ec836a94c9b9041712baf465d58bf89841d57366d4e04c80e7d ;;
  darwin-arm64) G_KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f G_KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 G_HELM_SHA=b27f240a5dd58a5a13173b90427fcd6a231f99dc8f3a5ae0246bac3766d0f189 ;;
  darwin-amd64) G_KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 G_KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 G_HELM_SHA=207f2af3587941c4556e78ed8ef00ec6cefd0c4bb9e467aed7e468c2038b7896 ;;
  *) G_KIND_SHA= G_KUBECTL_SHA= G_HELM_SHA= ;;
esac

# --- printing and checking -----------------------------------------------------

# Read one command from stdin, print it as "$ CMD", run it with stderr merged
# into stdout, print a blank line. The printed text is the text as written, so
# a variable shows as the variable and no path of this machine reaches a
# transcript.
g_run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

# Read commands from stdin, one per line, and do g_run for each.
g_each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }

# Print TEXT as one plain line.
g_say() { printf '%s\n' "$*"; }

# g_check DESC CMD...: run CMD quietly; print "check: DESC: ok" or
# "check: DESC: FAILED" and count failures in G_FAILS.
g_check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; G_FAILS=$((G_FAILS+1)); fi; }

# The last line of a scenario's check function: succeed only if every g_check
# since the harness reset G_FAILS passed.
g_check_result() { [ "$G_FAILS" -eq 0 ]; }

# g_wait SECONDS CMD...: poll CMD every 2 seconds until it succeeds; return 1
# when SECONDS have passed. CMD may be a function.
g_wait() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

# g_timer_start, g_timer_lap LABEL: "time: LABEL after Ns" lines for a recording.
g_timer_start() { G_T0=$SECONDS; }
g_timer_lap() { printf 'time: %s after %ss\n' "$1" "$((SECONDS-${G_T0:-$SECONDS}))"; }

# A filter: replace every public IPv4 and IPv6 address (and the shared address
# space 100.64.0.0/10) with <public address>. Private, loopback and link-local
# addresses pass unchanged. A recording script pipes a command that can print
# one through it and says so in its header.
g_hide_public_ips() {
  python3 -I -c '
import ipaddress, re, sys
v4 = re.compile(r"(?<![\w.])((?:\d{1,3}\.){3}\d{1,3})(?!\w|\.\d)")
v6 = re.compile(r"(?<![\w:.])[0-9A-Fa-f:]{3,}(?![\w:])")
cg = ipaddress.ip_network("100.64.0.0/10")
def pub(ip):
    return ip.is_global or ip in cg
def f4(m):
    try:
        ip = ipaddress.IPv4Address(m.group(1))
    except ValueError:
        return m.group(0)
    return "<public address>" if pub(ip) else m.group(0)
def f6(m):
    if m.group(0).count(":") < 2:
        return m.group(0)
    try:
        ip = ipaddress.IPv6Address(m.group(0))
    except ValueError:
        return m.group(0)
    return "<public address>" if pub(ip) else m.group(0)
for line in sys.stdin:
    sys.stdout.write(v6.sub(f6, v4.sub(f4, line)))
'
}

# --- state, nodes and host tools -----------------------------------------------

g_state_get() { cat "$G_HOME/$1" 2>/dev/null; }
g_state_set() { mkdir -p "$G_HOME" && printf '%s\n' "$2" > "$G_HOME/$1"; }

# g_node cp|worker: the node container's name. Any other word passes through.
g_node() { case "$1" in cp|control-plane) echo "$G_NODE_CP" ;; worker) echo "$G_NODE_WK" ;; *) echo "$1" ;; esac; }

# g_nexec NODE CMD...: docker exec into a node container (NODE as for g_node).
g_nexec() { local n; n=$(g_node "$1"); shift; docker exec "$n" "$@"; }

# g_etcdctl ARGS...: etcdctl inside the etcd container, with the endpoint and
# the three certificate flags of lab 19.05.
g_etcdctl() {
  local id
  id=$(docker exec "$G_NODE_CP" crictl ps --name '^etcd$' -q | head -n 1)
  docker exec "$G_NODE_CP" crictl exec "$id" etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key --command-timeout=60s "$@"
}

# g_save_node NN NODE PATH: copy a node file to /root/g-saved/NN/ inside the
# node, once (a second call never overwrites the first copy).
g_save_node() {
  local nn=$1 node p=$3 key
  node=$(g_node "$2"); key=$(printf '%s' "$p" | tr / _)
  docker exec "$node" sh -c "mkdir -p /root/g-saved/$nn && { [ -e /root/g-saved/$nn/$key ] || cp -a '$p' /root/g-saved/$nn/$key; }"
}
# g_restore_node NN NODE PATH: put the saved copy back if the file differs.
g_restore_node() {
  local nn=$1 node p=$3 key
  node=$(g_node "$2"); key=$(printf '%s' "$p" | tr / _)
  docker exec "$node" sh -c "[ -e /root/g-saved/$nn/$key ] && { cmp -s /root/g-saved/$nn/$key '$p' || cp -a /root/g-saved/$nn/$key '$p'; }"
}

# g_pad N: N as two digits, or nothing if N is not a number from 1 to 99.
g_pad() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 2 ] && [ "$((10#$1))" -ge 1 ] || return 1
  printf '%02d' "$((10#$1))"
}

# g_variant NN V1 V2 ...: the variant of scenario NN. G_VARIANT pins it (it
# must be one of the names); otherwise one is picked at random. The choice is
# recorded, so check and reset read it back with g_state_get variant.
g_variant() {
  local nn=$1 v n i; shift
  if [ -n "${G_VARIANT:-}" ]; then
    for v in "$@"; do [ "$v" = "$G_VARIANT" ] && { g_state_set variant "$v"; echo "$v"; return 0; }; done
    echo "g-gauntlet: G_VARIANT=$G_VARIANT is not a variant of scenario $nn" >&2; return 1
  fi
  n=$#; i=$((RANDOM % n)); shift "$i"
  g_state_set variant "$1"; echo "$1"
}

# --- tools: downloaded at a pinned release, checked, then used ------------------

g_sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# g_get_tool LABEL URL SHA256 PUBLISHED_URL DEST [MATCH]: download to DEST.part,
# compare the file with the pin and the pin with the checksum the project
# publishes (the first field of the line that contains MATCH, or of the first
# line), and only then move it to DEST. A mismatch, a failed download or an
# empty published file removes the download and returns 1: nothing unchecked
# is ever left under the name that is used.
g_get_tool() {
  local label=$1 url=$2 pin=$3 pubu=$4 dest=$5 match=${6:-} part got pub
  part="$dest.part"; rm -f "$part"
  curl -fsSL --retry 3 -o "$part" "$url" || { echo "$label: download failed"; rm -f "$part"; return 1; }
  got=$(g_sha256 "$part")
  pub=$(curl -fsSL --retry 3 "$pubu" 2>/dev/null | grep -F -- "$match" | head -n 1 | awk '{print $1}')
  if [ -n "$pin" ] && [ "$got" = "$pin" ] && [ "$pub" = "$pin" ]; then
    mv "$part" "$dest" && echo "$label: sha256 ${pin:0:16}... matches the pin and the published file"
  else
    echo "$label: CHECKSUM MISMATCH"; rm -f "$part"; return 1
  fi
}

# g_tool_ok kind|kubectl|helm: the installed binary exists and still has the
# pinned SHA-256 (helm is checked as the tarball's binary, so it has no pin of
# its own: it is skipped here).
g_tool_ok() {
  local want
  case "$1" in kind) want=$G_KIND_SHA ;; kubectl) want=$G_KUBECTL_SHA ;; *) return 1 ;; esac
  [ -x "$G_HOME/bin/$1" ] && [ -n "$want" ] && [ "$(g_sha256 "$G_HOME/bin/$1")" = "$want" ]
}

# g_tools_ensure: kind and kubectl at the pinned release in $G_HOME/bin. Returns
# 1 if either failed its check; the caller stops.
g_tools_ensure() {
  [ "$g_arch" != unsupported ] && [ -n "$G_KIND_SHA" ] || { echo "g-gauntlet: unsupported platform $g_os-$g_arch" >&2; return 1; }
  mkdir -p "$G_HOME/bin"
  local k=https://github.com/kubernetes-sigs/kind/releases/download/$G_KIND_V
  if ! g_tool_ok kind; then
    g_get_tool "kind $G_KIND_V" "$k/kind-$g_os-$g_arch" "$G_KIND_SHA" "$k/kind-$g_os-$g_arch.sha256sum" "$G_HOME/bin/kind" || return 1
    chmod +x "$G_HOME/bin/kind"
  fi
  if ! g_tool_ok kubectl; then
    g_get_tool "kubectl $G_KUBECTL_V" "https://dl.k8s.io/release/$G_KUBECTL_V/bin/$g_os/$g_arch/kubectl" "$G_KUBECTL_SHA" "https://dl.k8s.io/release/$G_KUBECTL_V/bin/$g_os/$g_arch/kubectl.sha256" "$G_HOME/bin/kubectl" || return 1
    chmod +x "$G_HOME/bin/kubectl"
  fi
  g_tool_ok kind && g_tool_ok kubectl
}

# g_helm ARGS...: Helm v3.22.x, the runner's line, downloaded and checked on
# first use into $G_HOME/bin. Its config, cache and data live under $G_HOME/work.
g_helm() {
  local h=https://get.helm.sh/helm-$G_HELM_V-$g_os-$g_arch.tar.gz
  export HELM_CONFIG_HOME="$G_HOME/work/helm/config" HELM_CACHE_HOME="$G_HOME/work/helm/cache" HELM_DATA_HOME="$G_HOME/work/helm/data"
  if [ ! -x "$G_HOME/bin/helm" ]; then
    mkdir -p "$G_HOME/bin" "$G_HOME/work"
    g_get_tool "helm $G_HELM_V" "$h" "$G_HELM_SHA" "$h.sha256sum" "$G_HOME/work/helm.tgz" || return 1
    tar -xzf "$G_HOME/work/helm.tgz" --strip-components=1 -C "$G_HOME/bin" "$g_os-$g_arch/helm" || return 1
    chmod +x "$G_HOME/bin/helm"
  fi
  "$G_HOME/bin/helm" "$@"
}

# g_env: the harness's own tools first on PATH, and its own kubeconfig. Called
# by the harness and by a recording script.
g_env() {
  export PATH="$G_HOME/bin:$PATH" KUBECONFIG="$G_HOME/kubeconfig"
}

# g_home_ok: refuse a G_HOME that the cleanup could damage. The directory name
# must start with g-gauntlet or .g-gauntlet.
g_home_ok() {
  case "$(basename "$G_HOME")" in g-gauntlet*|.g-gauntlet*) ;; *) echo "g-gauntlet: refusing G_HOME=$G_HOME: its name must start with g-gauntlet or .g-gauntlet" >&2; return 1 ;; esac
  case "$G_HOME" in /*) ;; *) echo "g-gauntlet: G_HOME must be an absolute path" >&2; return 1 ;; esac
}

# g_ctx_check: succeed only if kubectl, with the harness's kubeconfig, has
# exactly one context and it is kind-pg-gauntlet. The harness runs it before
# every command that touches the cluster; a recording script may too.
g_ctx_check() {
  local cur all
  [ -f "$G_HOME/kubeconfig" ] || { echo "g-gauntlet: no cluster here; run setup first" >&2; return 1; }
  [ "${KUBECONFIG:-}" = "$G_HOME/kubeconfig" ] || { echo "g-gauntlet: refusing: KUBECONFIG is not the harness's own file" >&2; return 1; }
  [ "$(command -v kubectl)" = "$G_HOME/bin/kubectl" ] || { echo "g-gauntlet: refusing: kubectl is not the pinned one in the harness's bin directory" >&2; return 1; }
  cur=$(kubectl config current-context 2>/dev/null); all=$(kubectl config get-contexts -o name 2>/dev/null)
  [ "$cur" = "$G_CTX" ] && [ "$all" = "$G_CTX" ] || { echo "g-gauntlet: refusing: the kubeconfig must hold exactly one context, $G_CTX (the current one is '$cur')" >&2; return 1; }
}

# --- namespaces and objects -----------------------------------------------------

# The labels every harness object carries. In the prep phase an object also
# carries gauntlet.example/prep: "true", so that the known-good check can tell
# what prep made (kept) from what an inject made (must be gone after reset).
g_labels_flow() {  # NN: the scenario labels as the inside of a YAML flow mapping
  printf 'gauntlet.example/scenario: "%s"' "$1"
  [ "$G_PHASE" = prep ] && printf ', gauntlet.example/prep: "true"'
  return 0
}

# g_ns_make NAME NN NETPOL [ANNOTATION]: the namespace, its Pod Security
# labels (all three restricted, written out here), the ServiceAccount "app" (no
# token mounted) and, if NETPOL is yes, a default-deny NetworkPolicy with two
# allows: DNS to kube-dns, and all traffic inside the namespace. NN may be
# empty (the g-base namespace).
g_ns_make() {
  local name=$1 nn=$2 netpol=$3 note=${4:-} lbl="" ann=""
  [ -n "$nn" ] && lbl=", $(g_labels_flow "$nn")"
  [ -n "$note" ] && ann="annotations: {$note}"
  {
    cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $name
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/audit-version: latest, pod-security.kubernetes.io/warn: restricted, pod-security.kubernetes.io/warn-version: latest$lbl}
  $ann
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: app, namespace: $name, labels: {gauntlet.example/part: harness${lbl}}}
automountServiceAccountToken: false
YAML
    if [ "$netpol" = yes ]; then
      cat <<YAML
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $name, labels: {gauntlet.example/part: harness${lbl}}}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $name, labels: {gauntlet.example/part: harness${lbl}}}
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
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-same-namespace, namespace: $name, labels: {gauntlet.example/part: harness${lbl}}}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector: {}
  egress:
    - to:
        - podSelector: {}
YAML
    fi
  } | kubectl apply -f - >/dev/null
}

# g_ns NN [WORD]: create g-sNN (or g-sNN-WORD) at Pod Security restricted, with
# the scenario label, the ServiceAccount "app" and the default-deny policy with
# its two allows. Prints the namespace name.
g_ns() {
  local nn name
  nn=$(g_pad "$1") || { echo "g_ns: bad scenario number '$1'" >&2; return 1; }
  name=g-s$nn${2:+-$2}
  g_ns_make "$name" "$nn" yes && printf '%s\n' "$name"
}

# g_ns_open NN WORD REASON: as g_ns, but with no NetworkPolicy, for a scenario
# whose fault or whose tooling needs open traffic. REASON is stored in an
# annotation and is printed in the pack file's header comment.
g_ns_open() {
  local nn name
  nn=$(g_pad "$1") || { echo "g_ns_open: bad scenario number '$1'" >&2; return 1; }
  name=g-s$nn-$2
  g_ns_make "$name" "$nn" no "gauntlet.example/no-network-policy: \"$3\"" && printf '%s\n' "$name"
}

# g_ns_hostpath NAME CHAPTER: a namespace for a workload that needs a host path
# or root, made at restricted like every other. The caller then labels it
# privileged with a literal `kubectl label` of its own and registers the name
# in security/namespace-exceptions.yaml, so that the registry gate can see the
# label. CHAPTER names the chapter that makes the same choice. The scenario
# number is G_SCEN, which the harness sets while it runs a scenario function.
# No NetworkPolicy.
g_ns_hostpath() {
  local nn
  nn=$(g_pad "$G_SCEN") || { echo "g_ns_hostpath: only a scenario function may call it" >&2; return 1; }
  g_ns_make "$1" "$nn" no "gauntlet.example/privileged-because: \"same choice as chapter $2\"" && printf '%s\n' "$1"
}

# g_apply NN [KUBECTL APPLY ARGS...]: read YAML or JSON on stdin, add the
# scenario label (and, in the prep phase, the prep label) to every object's
# metadata and apply it. Labels on a Pod template are not added; the owner's
# deletion removes the Pods.
g_apply() {
  local nn extra="" ; nn=$(g_pad "$1") || { echo "g_apply: bad scenario number" >&2; return 1; }; shift
  [ "$G_PHASE" = prep ] && extra="gauntlet.example/prep=true"
  kubectl label --local -f - -o json --overwrite "gauntlet.example/scenario=$nn" $extra | kubectl apply -f - "$@"
}

# g_json_array ARG...: the arguments as a JSON array of strings (no newline or
# control character in an argument).
g_json_array() {
  local sep="" a; printf '['
  for a in "$@"; do printf '%s"%s"' "$sep" "$(printf '%s' "$a" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"; sep=,; done
  printf ']'
}

# g_probe NS NAME IMAGE CMD...: run CMD in a one-shot hardened Pod (non-root,
# read-only root filesystem, no capabilities, RuntimeDefault seccomp, no token),
# wait for it to end (90 seconds at most), print its log, delete it. Succeeds
# if the Pod succeeded. NS must have been made by g_ns, for the ServiceAccount.
g_probe() {
  local ns=$1 name=$2 image=$3 phase="" i; shift 3
  kubectl -n "$ns" delete pod "$name" --ignore-not-found --now >/dev/null 2>&1
  cat <<JSON | kubectl apply -f - >/dev/null || return 1
{"apiVersion":"v1","kind":"Pod","metadata":{"name":"$name","namespace":"$ns","labels":{"gauntlet.example/probe":"true"}},
 "spec":{"restartPolicy":"Never","serviceAccountName":"app","automountServiceAccountToken":false,
  "securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},
  "containers":[{"name":"probe","image":"$image","command":$(g_json_array "$@"),
   "securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},
   "resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"64Mi"}},
   "volumeMounts":[{"name":"tmp","mountPath":"/tmp"}]}],
  "volumes":[{"name":"tmp","emptyDir":{}}]}}
JSON
  for i in $(seq 1 45); do
    phase=$(kubectl -n "$ns" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null)
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 2
  done
  kubectl -n "$ns" logs "$name" 2>&1
  kubectl -n "$ns" delete pod "$name" --now >/dev/null 2>&1
  [ "$phase" = Succeeded ]
}

# --- the registry ------------------------------------------------------------------

# g_register N PACK ID MINUTES "TITLE": one line per scenario, called by a
# scenario file at source time and by nothing else. ID is lowercase words with
# dashes, MINUTES the time box, TITLE a symptom-free title without "|".
g_register() {
  local n nn pack=$2 id=$3 mins=$4 title=$5
  nn=$(g_pad "$1") || { G_REG_ERR="$G_REG_ERR
$G_CUR_FILE: bad scenario number '$1'"; return 1; }
  case "$id" in ''|*[!a-z0-9-]*) G_REG_ERR="$G_REG_ERR
$G_CUR_FILE: scenario $nn: the id '$id' must be lowercase words with dashes"; return 1 ;; esac
  case "$mins" in ''|*[!0-9]*) G_REG_ERR="$G_REG_ERR
$G_CUR_FILE: scenario $nn: the time box '$mins' must be a number of minutes"; return 1 ;; esac
  case "$title" in ''|*'|'*) G_REG_ERR="$G_REG_ERR
$G_CUR_FILE: scenario $nn: the title is empty or contains |"; return 1 ;; esac
  if printf '%s' "$G_REGISTRY" | grep -q "^$nn|"; then
    G_REG_ERR="$G_REG_ERR
$G_CUR_FILE: scenario $nn is registered twice (first in $(g_reg_get "$nn" 6))"; return 1
  fi
  G_REGISTRY="$G_REGISTRY$nn|$pack|$id|$mins|$title|$G_CUR_FILE
"
}
# g_reg_get NN FIELD: field 2 pack, 3 id, 4 minutes, 5 title, 6 file.
g_reg_get() { printf '%s' "$G_REGISTRY" | grep "^$1|" | head -n 1 | cut -d'|' -f"$2"; }
g_reg_has() { printf '%s' "$G_REGISTRY" | grep -q "^$1|"; }
# g_reg_pack_numbers PACK: the numbers of that pack, in order.
g_reg_pack_numbers() { printf '%s' "$G_REGISTRY" | awk -F'|' -v p="$1" '$2==p {print $1}' | sort; }

# --- the footprint ----------------------------------------------------------------

# g_footprint: docker stats of the two node containers, and the memory pressure
# file where the host has one.
g_footprint() {
  g_each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' pg-gauntlet-control-plane pg-gauntlet-worker
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
CMD
}
