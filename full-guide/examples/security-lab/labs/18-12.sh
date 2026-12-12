#!/usr/bin/env bash
# Lab 18.12: detection engineering and response drills. Tier A (kind).
#
# Run this ONLY against kind clusters you own. It needs docker, kind, kubectl,
# helm, jq and curl, and a Linux kernel with BTF, because Falco and Tetragon
# load eBPF programs. Every node of a kind cluster shares the host's kernel, so
# the two programs see every container on the host. Run it on a machine that
# has no other work on it, such as a CI runner. Nothing here reaches a cloud.
#
# What it shows, in order:
#   part 1  Falco rules written from scratch (lists, macros, ATT&CK tags),
#           validated with falco -V, then unit-tested by replaying hand-written
#           Kubernetes audit events. A tuning change is tested the same way.
#   part 2  A throwaway kind cluster, p18-12-audit, whose API server writes an
#           audit log. Hand-written atomic actions and two Stratus Red Team
#           techniques run against it. The real log is replayed through the
#           rules: exec, secret reads and RBAC changes.
#   part 3  On the kind cluster you pass in: Falco with Falcosidekick, Falco
#           Talon and Tetragon, each in its own namespace.
#   part 4  Atomic actions inside Pods, one per ATT&CK technique, negative
#           tests, a non-blocking connect, and the detection coverage matrix
#           they produce.
#   part 5  Tetragon's Sigkill policy against Falco, on the same action.
#   part 6  Falco Talon isolating a Pod, and the false-positive drill.
#   part 7  The security alert map: what pages, what is logged, what is dropped.
#   part 8  The quarantine policy on its own, then a game day: an attack, the
#           responder's runbook, evidence capture, a timeline with MTTD and MTTR.
#
# It creates p18-12-* namespaces on the cluster, all labelled restricted except
# p18-12-falco and p18-12-tetragon, which hold node agents and carry a
# privileged label and a registry entry. It creates one more kind cluster,
# p18-12-audit. It refuses to start if a p18-12-* namespace or the Tetragon
# CRD tracingpolicies.cilium.io is already on the cluster, because the cleanup
# deletes both. It deletes everything it created. The third-party tools are
# pinned: Stratus Red Team by release and SHA-256, container images by digest,
# Helm charts by the digest in the repository index.
#
# One step is labelled deliberate: a privileged Pod that Pod Security refuses.
#
# INSECURE ON PURPOSE: part 2 asks the throwaway cluster for a privileged Pod
# and part 8 runs a process named like a miner. The Pod is refused and the
# "miner" is a copy of busybox. No payload runs anywhere.
#
# What the recording covers: steps 22a and 22b run negative tests for the
# syscall rules, an allowlisted token reader and a non-blocking connect against
# the pool rule before and after its EINPROGRESS fix. Step 28a tests the
# quarantine policy alone, with no other policy on the Pod. The evidence capture
# in step 29 tries the attached `kubectl debug` once and records its output
# size, then reads the debug container's log, and checks the file is not empty.
# The summary line counts every check.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/security-lab/audit/audit-policy.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
AUDIT_POLICY_SRC="$REPO/full-guide/examples/security-lab/audit/audit-policy.yaml"

# ---- pins -------------------------------------------------------------------
FALCO_TAG="0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e"
FALCOCTL_TAG="0.14.3@sha256:2230fb4802aafe09455b58d38f8f1faedd8f09f042e9a18fffd397e63488c023"
SIDEKICK_TAG="2.35.1@sha256:a9bb60d2c7742febd912315ca1155839abc0199bf322c58d3adbb8b0849fadb9"
TALON_TAG="0.3.0@sha256:333224a111a0722ff3f418ffe6bc5d8a3be0941f37c67520bc845e62f1234ad3"
TETRAGON_TAG="v1.8.0@sha256:5ed9088a1582131d71b06c98e0d549a37a71ae63ab13aabefc7a47553c822a9d"
TETRAGON_OP_TAG="v1.8.0@sha256:af2b6f0a8609d66190f1d5bbdea38a160d5460f2ea416beea42a615aadd8b35a"
EXPORT_TAG="v1.1.1@sha256:cf701f96d1c8de30231792e35733e1ab07451e11751ef4f676f482836759da06"
BUSYBOX="docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662"
# curl connects with a non-blocking socket, which BusyBox nc and wget do not.
CURL_IMAGE="docker.io/curlimages/curl:8.18.0@sha256:d94d07ba9e7d6de898b6d96c1a072f6f8266c687af78a74f380087a0addf5d17"
NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
FALCO_IMG="docker.io/falcosecurity/falco:$FALCO_TAG"
FALCOCTL_IMG="docker.io/falcosecurity/falcoctl:$FALCOCTL_TAG"
K8SAUDIT_REF="ghcr.io/falcosecurity/plugins/plugin/k8saudit:0.18.0"
K8SAUDIT_DIGEST="sha256:ca794b24fee51095579b63b4e8a57030de6e3a8489bcd11d1960aa26a021308f"
JSON_REF="ghcr.io/falcosecurity/plugins/plugin/json:0.7.4"
JSON_DIGEST="sha256:b867a72796552499e3212f5b7af51cbeb5587348041f72d6f2131c575f6fb312"
FALCO_CHART=9.2.2;    FALCO_CHART_URL=https://falcosecurity.github.io/charts
TALON_CHART=0.5.1;    TALON_CHART_URL=https://falcosecurity.github.io/charts
TETRAGON_CHART=1.8.0; TETRAGON_CHART_URL=https://helm.cilium.io
FALCO_RULES_REF="falco-rules:5.2.0"
STRATUS_VERSION=v2.38.2
STRATUS_SHA_AMD64=2e2448f42dc5ab44aaef602ed2a8d9b7220a82f987d2a06620cf341a192873b4
STRATUS_SHA_ARM64=20cd30efdbe1e1e6335bbb31dd0e17ba8395e9951693eb91b1fa4d2a8430c252

WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/p1812.XXXXXX")
BIN="$WORK/bin"; mkdir -p "$BIN" "$WORK/charts" "$WORK/dl"
export PATH="$BIN:$PATH"
AUDIT_KC="$WORK/audit.kubeconfig"
AUDIT_CLUSTER=p18-12-audit
FA="$WORK/falco-audit"; mkdir -p "$FA/plugins"
LAB_NS="p18-12-falco p18-12-tetragon p18-12-response p18-12-app p18-12-guarded p18-12-naive"
pass=0; fail=0
have_audit=0; have_cluster=0; have_falco=0; have_talon=0; have_tetragon=0

check() { # check LABEL CMD...: record one pass or one failure
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then echo "check ok: $label"; pass=$((pass + 1)); else echo "check FAILED: $label"; fail=$((fail + 1)); fi
}

cleanup() {
  if [ "$have_audit" = 1 ]; then
    kind delete cluster --name "$AUDIT_CLUSTER" >/dev/null 2>&1
  fi
  if [ "$have_cluster" = 1 ]; then
    [ "$have_falco" = 1 ] && helm uninstall falco -n p18-12-falco --wait --timeout 3m >/dev/null 2>&1
    [ "$have_talon" = 1 ] && helm uninstall falco-talon -n p18-12-response --wait --timeout 3m >/dev/null 2>&1
    [ "$have_tetragon" = 1 ] && helm uninstall tetragon -n p18-12-tetragon --wait --timeout 3m >/dev/null 2>&1
    kubectl delete namespace $LAB_NS --ignore-not-found --wait=false >/dev/null 2>&1
    if [ "$have_tetragon" = 1 ]; then
      kubectl delete crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io podinfo.cilium.io --ignore-not-found >/dev/null 2>&1
    fi
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# Seconds since the epoch with a fraction (GNU date).
now() { date -u +%s.%N; }
# The elapsed seconds between two now() values.
delta() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'; }

# The digest a registry holds for ghcr.io/<repo>:<tag>.
ghcr_digest() {
  local tok
  tok=$(curl -fsSL "https://ghcr.io/token?scope=repository:$1:pull" | jq -r .token)
  curl -fsSI -H "Authorization: Bearer $tok" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json' \
    "https://ghcr.io/v2/$1/manifests/$2" | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }'
}

# The sha256 a Helm repository index publishes for one chart version.
chart_digest() { # chart version index-url
  curl -fsSL "$3/index.yaml" | awk -v c="$1" -v v="$2" '
    /^  - /       { d = ""; n = "" }
    /^    digest: / { d = $2 }
    /^    name: /   { n = $2 }
    /^    version: / { if (n == c && $2 == v) { print d; exit } }'
}

# Pull a chart and compare its sha256 with the repository index. Sets the
# global CHART_OK to 1 on a match.
pull_chart() { # chart version repo-url
  local want have
  CHART_OK=0
  want=$(chart_digest "$1" "$2" "$3")
  helm pull "$1" --repo "$3" --version "$2" --destination "$WORK/charts" >/dev/null 2>&1
  have=$(sha256sum "$WORK/charts/$1-$2.tgz" 2>/dev/null | awk '{print $1}')
  echo "chart $1 $2: index sha256 $want"
  echo "chart $1 $2: file  sha256 $have"
  if [ -n "$want" ] && [ "$want" = "$have" ]; then echo "chart $1 $2: match"; CHART_OK=1; else echo "chart $1 $2: MISMATCH"; fi
}

# One audit event as a JSON line. Arguments: id stage verb user resource
# subresource namespace name apigroup code uri request-object-or-null.
mkev() {
  jq -cn --arg id "$1" --arg stage "$2" --arg verb "$3" --arg user "$4" --arg res "$5" \
    --arg sub "$6" --arg ns "$7" --arg name "$8" --arg grp "$9" --argjson code "${10}" \
    --arg uri "${11}" --argjson req "${12:-null}" '
    { kind: "Event", apiVersion: "audit.k8s.io/v1", level: "Request", auditID: $id, stage: $stage,
      requestURI: $uri, verb: $verb,
      user: { username: $user, groups: ["system:authenticated"] },
      sourceIPs: ["10.244.0.1"], userAgent: "unit-test",
      objectRef: ({ resource: $res, apiVersion: "v1" }
        + (if $ns != "" then { namespace: $ns } else {} end)
        + (if $name != "" then { name: $name } else {} end)
        + (if $sub != "" then { subresource: $sub } else {} end)
        + (if $grp != "" then { apiGroup: $grp } else {} end)),
      responseStatus: { metadata: {}, code: $code },
      requestReceivedTimestamp: "2026-12-11T10:00:00.000000Z",
      stageTimestamp: "2026-12-11T10:00:00.100000Z" }
    + (if $req != null then { requestObject: $req } else {} end)'
}

# ---------------------------------------------------------------------------
echo '## part 1: Falco rules written from scratch, validated and unit-tested'

echo '## step 1: the tools, and the context this run is allowed to touch'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) have_cluster=1 ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kind get clusters 2>/dev/null | grep -qx "$AUDIT_CLUSTER"; then
  echo "refusing to run: a kind cluster named $AUDIT_CLUSTER already exists" >&2; have_cluster=0; exit 2
fi
left=$(kubectl get namespace $LAB_NS --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
if [ "$left" != 0 ]; then
  echo "refusing to run: $left p18-12-* namespaces from an earlier run are still there" >&2; have_cluster=0; exit 2
fi
# The cleanup deletes the Tetragon CRDs, which are cluster-wide. Refuse if they
# are already there, because then they belong to someone else's Tetragon.
if kubectl get crd tracingpolicies.cilium.io >/dev/null 2>&1; then
  echo "refusing to run: the Tetragon CRD tracingpolicies.cilium.io already exists, and the cleanup would delete it" >&2; have_cluster=0; exit 2
fi
run <<'CMD'
kubectl version --client | head -1; helm version --short; kind version; jq --version; docker version --format 'docker {{.Server.Version}}'
CMD
run <<'CMD'
uname -r; kubectl config current-context; kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
CMD

echo '## step 2: Stratus Red Team, downloaded at a pinned release and checked against its SHA-256'
case "$(uname -m)" in
  x86_64) st_arch=x86_64; st_sha=$STRATUS_SHA_AMD64 ;;
  aarch64|arm64) st_arch=arm64; st_sha=$STRATUS_SHA_ARM64 ;;
esac
st_file="stratus-red-team_Linux_${st_arch}.tar.gz"
st_url="https://github.com/DataDog/stratus-red-team/releases/download/$STRATUS_VERSION"
run <<CMD
curl -fsSL -o "$WORK/dl/checksums.txt" "$st_url/checksums.txt" && curl -fsSL -o "$WORK/dl/$st_file" "$st_url/$st_file"
grep " $st_file\$" "$WORK/dl/checksums.txt"
echo "pinned in this script: $st_sha  $st_file"
echo "downloaded file:       \$(sha256sum "$WORK/dl/$st_file" | awk '{print \$1}')  $st_file"
CMD
have_st=0
if [ "$(sha256sum "$WORK/dl/$st_file" 2>/dev/null | awk '{print $1}')" = "$st_sha" ] \
   && grep -q "^$st_sha  $st_file\$" "$WORK/dl/checksums.txt"; then
  (cd "$WORK/dl" && tar xzf "$st_file" stratus && mv stratus "$BIN/stratus") && have_st=1
fi
check "Stratus Red Team matches the pinned and the published SHA-256" test "$have_st" = 1
run <<'CMD'
stratus version; stratus list --platform kubernetes 2>&1 | head -20
CMD

echo '## step 3: Falco, the k8saudit plugin and the json plugin, by digest'
for p in "$K8SAUDIT_REF $K8SAUDIT_DIGEST" "$JSON_REF $JSON_DIGEST"; do
  set -- $p
  repo=${1#ghcr.io/}; repo=${repo%%:*}; tag=${1##*:}
  got=$(ghcr_digest "$repo" "$tag")
  echo "$1 published digest $got"
  [ "$got" = "$2" ] && echo "  matches the digest pinned here" || echo "  DOES NOT MATCH the pin $2"
  check "$1 is the pinned artifact" test "$got" = "$2"
done
run <<CMD
docker pull -q "$FALCO_IMG" && docker pull -q "$FALCOCTL_IMG"
CMD
run <<CMD
docker run --rm --entrypoint falco "$FALCO_IMG" --version | head -3
CMD
run <<CMD
docker run --rm --user 0:0 -v "$FA/plugins:/plugins" "$FALCOCTL_IMG" artifact install "$K8SAUDIT_REF@$K8SAUDIT_DIGEST" "$JSON_REF@$JSON_DIGEST" --plugins-dir /plugins --rulesfiles-dir /plugins/rules 2>&1 | tail -8
ls "$FA/plugins"
CMD
if [ ! -f "$FA/plugins/libk8saudit.so" ]; then
  echo 'the digest form was not accepted; retrying with the tags, which the check above pinned'
  run <<CMD
docker run --rm --user 0:0 -v "$FA/plugins:/plugins" "$FALCOCTL_IMG" artifact install "$K8SAUDIT_REF" "$JSON_REF" --plugins-dir /plugins --rulesfiles-dir /plugins/rules 2>&1 | tail -8
ls "$FA/plugins"
CMD
fi

echo '## step 4: the audit rules, written from scratch'
cat > "$FA/rules-v1.yaml" <<'YAML'
# Detection rules for Kubernetes audit events. Written for chapter 18.12.
# Every rule carries its ATT&CK technique ID as a tag.
- required_engine_version: 15

# Identities that may read Secrets. A real list is owned by the team that owns
# the workload, and a change to it goes through review.
- list: p1812_secret_readers
  items:
    - "system:serviceaccount:p18-12-aud:app-config"

# Cluster components that list Secrets across all namespaces as part of normal work.
- list: p1812_cluster_listers
  items:
    - "system:apiserver"
    - "system:kube-controller-manager"
    - "system:kube-scheduler"

# The identity that creates the cluster's own RBAC when it is built.
- list: p1812_bootstrap_users
  items:
    - "system:apiserver"
    - "kubernetes-super-admin"
    - "system:kube-controller-manager"

- macro: p1812_complete
  condition: ka.stage=ResponseComplete

- macro: p1812_started
  condition: ka.stage=ResponseStarted

- macro: p1812_workload_identity
  condition: ka.user.name startswith "system:serviceaccount:"

- macro: p1812_exec_request
  condition: (ka.target.resource=pods and ka.target.subresource in (exec, attach))

- macro: p1812_privileged_request
  condition: >
    (ka.req.pod.containers.privileged intersects (true) or
     ka.req.pod.initContainers.privileged intersects (true) or
     ka.req.pod.ephemeralContainers.privileged intersects (true))

- macro: p1812_rbac_escalation
  condition: >
    ((ka.target.resource in (clusterrolebindings, rolebindings) and ka.req.binding.role=cluster-admin) or
     (ka.target.resource in (clusterroles, roles) and
      (ka.req.role.rules.verbs intersects ("*") or ka.req.role.rules.resources intersects ("*"))))

- rule: P1812 Exec into pod by a workload identity
  desc: A ServiceAccount opened a shell or ran a command in a Pod. People exec; workloads should not.
  condition: p1812_started and p1812_exec_request and p1812_workload_identity
  output: >-
    P1812 Exec into pod by a workload identity (user=%ka.user.name pod=%ka.target.name
    ns=%ka.target.namespace command=%ka.uri.param[command] auditid=%ka.auditid)
  priority: WARNING
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1609]

- rule: P1812 Exec into pod by a person
  desc: A person or a tool without a workload identity opened a shell or ran a command in a Pod.
  condition: p1812_started and p1812_exec_request and not p1812_workload_identity
  output: >-
    P1812 Exec into pod by a person (user=%ka.user.name pod=%ka.target.name
    ns=%ka.target.namespace command=%ka.uri.param[command] auditid=%ka.auditid)
  priority: NOTICE
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1609]

- rule: P1812 Secret read by an unlisted workload identity
  desc: A ServiceAccount that is not on the reader list read a Secret.
  condition: >
    p1812_complete and ka.target.resource=secrets and ka.verb in (get, list)
    and p1812_workload_identity and not ka.user.name in (p1812_secret_readers)
  output: >-
    P1812 Secret read by an unlisted workload identity (user=%ka.user.name secret=%ka.target.name
    ns=%ka.target.namespace verb=%ka.verb resp=%ka.response.code auditid=%ka.auditid)
  priority: WARNING
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_credential_access, T1552.007]

- rule: P1812 Secrets listed across all namespaces
  desc: One request listed every Secret in the cluster. Few components do that.
  condition: >
    p1812_complete and ka.target.resource=secrets and ka.verb=list
    and not ka.target.namespace exists and not ka.user.name in (p1812_cluster_listers)
  output: >-
    P1812 Secrets listed across all namespaces (user=%ka.user.name resp=%ka.response.code
    agent=%ka.useragent auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_credential_access, T1552.007]

- rule: P1812 RBAC grants cluster-admin or a wildcard
  desc: A binding to cluster-admin, or a role with a wildcard verb or resource, was written.
  condition: >
    p1812_complete and ka.verb in (create, update, patch) and p1812_rbac_escalation
    and not ka.user.name in (p1812_bootstrap_users)
  output: >-
    P1812 RBAC grants cluster-admin or a wildcard (user=%ka.user.name object=%ka.target.name
    kind=%ka.target.resource subjects=%ka.req.binding.subjects resp=%ka.response.code auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_persistence, T1098.006]

- rule: P1812 Privileged pod requested
  desc: A request for a Pod with a privileged container, whether or not admission accepted it.
  condition: >
    p1812_complete and ka.verb=create and ka.target.resource=pods and not ka.target.subresource exists
    and p1812_privileged_request and not ka.target.namespace=kube-system
  output: >-
    P1812 Privileged pod requested (user=%ka.user.name pod=%ka.target.name ns=%ka.target.namespace
    images=%ka.req.pod.containers.image resp=%ka.response.code auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1610, T1611]
YAML
run <<CMD
cat "$FA/rules-v1.yaml"
CMD

fa_config() { # fa_config EVENTS-FILE: the Falco configuration for an audit replay
  cat > "$FA/falco.yaml" <<YAML
engine:
  kind: nodriver
load_plugins: [k8saudit, json]
plugins:
  - name: k8saudit
    library_path: /w/plugins/libk8saudit.so
    init_config: ""
    open_params: "$1"
  - name: json
    library_path: /w/plugins/libjson.so
    init_config: ""
rules_files:
  - /w/rules.yaml
json_output: true
json_include_output_property: true
json_include_tags_property: true
stdout_output:
  enabled: true
log_stderr: true
log_level: info
priority: debug
rule_matching: all
YAML
}
# Replay a file of audit events through a rules file. Alerts, one JSON object
# per line, go to stdout.
# Falco with the k8saudit plugin still starts its syscall machinery, which reads
# /host/proc, so the replay mounts the runner's /proc there and turns the syscall
# source off. Docker options and Falco options are two lists, tried in pairs;
# the first pair that starts is kept.
FA_DOCKER_OPTS=("-v /proc:/host/proc:ro" "-e HOST_ROOT=/" "-v /proc:/host/proc:ro")
FA_FALCO_OPTS=("--disable-source syscall" "--disable-source syscall" "")
FA_PAIR=""
fa_replay() { # fa_replay RULES-FILE EVENTS-FILE: alerts as JSON lines on stdout
  cp "$1" "$FA/rules.yaml"; cp "$2" "$FA/events.jsonl"; fa_config /w/events.jsonl
  local i first=0 last=$((${#FA_DOCKER_OPTS[@]} - 1))
  if [ -n "$FA_PAIR" ]; then first=$FA_PAIR; last=$FA_PAIR; fi
  for i in $(seq "$first" "$last"); do
    # shellcheck disable=SC2086
    timeout 45 docker run --rm --entrypoint falco ${FA_DOCKER_OPTS[$i]} -v "$FA:/w:ro" "$FALCO_IMG" -c /w/falco.yaml ${FA_FALCO_OPTS[$i]} >"$FA/replay-out.txt" 2>"$FA/stderr.txt"
    if ! grep -qiE 'runtime error|^Error:|error occurred in an event source|unknown flag' "$FA/stderr.txt"; then FA_PAIR=$i; break; fi
  done
  grep '^{' "$FA/replay-out.txt"
}

echo '## step 5: falco -V checks the rules file against the plugin it will run with'
cp "$FA/rules-v1.yaml" "$FA/rules.yaml"; fa_config /w/events.jsonl
run <<CMD
docker run --rm --entrypoint falco -v "$FA:/w:ro" "$FALCO_IMG" -c /w/falco.yaml -V /w/rules.yaml 2>&1 | sed -E "s/@([0-9])/ \1/g"
CMD

echo '## step 6: the unit test, eleven audit events each replayed through the rules'
admin=kubernetes-admin
bld="system:serviceaccount:p18-12-aud:builder"
rdr="system:serviceaccount:p18-12-aud:app-config"
pod_priv='{"kind":"Pod","apiVersion":"v1","spec":{"containers":[{"name":"c","image":"busybox","securityContext":{"privileged":true}}]}}'
pod_ok='{"kind":"Pod","apiVersion":"v1","spec":{"containers":[{"name":"c","image":"busybox","securityContext":{"privileged":false}}]}}'
crb_admin='{"kind":"ClusterRoleBinding","apiVersion":"rbac.authorization.k8s.io/v1","subjects":[{"kind":"ServiceAccount","name":"web","namespace":"p18-12-aud"}],"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"cluster-admin"}}'
crb_view='{"kind":"ClusterRoleBinding","apiVersion":"rbac.authorization.k8s.io/v1","subjects":[{"kind":"ServiceAccount","name":"web","namespace":"p18-12-aud"}],"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"view"}}'
cr_star='{"kind":"ClusterRole","apiVersion":"rbac.authorization.k8s.io/v1","rules":[{"apiGroups":["*"],"resources":["*"],"verbs":["*"]}]}'
{
  mkev t01 ResponseStarted create "$bld" pods exec p18-12-aud web "" 101 "/api/v1/namespaces/p18-12-aud/pods/web/exec?command=id&container=app&stdout=true"
  mkev t02 ResponseStarted create "$admin" pods exec p18-12-aud web "" 101 "/api/v1/namespaces/p18-12-aud/pods/web/exec?command=id&container=app&stdout=true"
  mkev t03 ResponseComplete get "$bld" secrets "" p18-12-aud db "" 200 "/api/v1/namespaces/p18-12-aud/secrets/db"
  mkev t04 ResponseComplete get "$rdr" secrets "" p18-12-aud db "" 200 "/api/v1/namespaces/p18-12-aud/secrets/db"
  mkev t05 ResponseComplete list "$admin" secrets "" "" "" "" 200 "/api/v1/secrets?limit=500"
  mkev t06 ResponseComplete list "system:kube-controller-manager" secrets "" "" "" "" 200 "/api/v1/secrets?limit=500"
  mkev t07 ResponseComplete create "$admin" clusterrolebindings "" "" p1812-admin rbac.authorization.k8s.io 201 "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings" "$crb_admin"
  mkev t08 ResponseComplete create "$admin" clusterrolebindings "" "" p1812-view rbac.authorization.k8s.io 201 "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings" "$crb_view"
  mkev t09 ResponseComplete create "$admin" clusterroles "" "" p1812-star rbac.authorization.k8s.io 201 "/apis/rbac.authorization.k8s.io/v1/clusterroles" "$cr_star"
  mkev t10 ResponseComplete create "$admin" pods "" p18-12-aud evil "" 403 "/api/v1/namespaces/p18-12-aud/pods" "$pod_priv"
  mkev t11 ResponseComplete create "$admin" pods "" p18-12-aud fine "" 201 "/api/v1/namespaces/p18-12-aud/pods" "$pod_ok"
} > "$FA/unit-events.jsonl"
fa_replay "$FA/rules-v1.yaml" "$FA/unit-events.jsonl" > "$FA/unit-alerts.jsonl"
echo "events replayed: $(wc -l < "$FA/unit-events.jsonl" | tr -d ' '), alerts: $(wc -l < "$FA/unit-alerts.jsonl" | tr -d ' ')"
unit_table() { # unit_table EXPECT-FILE ALERTS-FILE: print id, expected, got, verdict
  local id want got
  printf '%-4s %-52s %-52s %s\n' id expected got verdict
  while IFS='|' read -r id want; do
    got=$(jq -r --arg id "$id" 'select(.output_fields["ka.auditid"] == $id) | .rule' "$2" | sort | paste -sd, -)
    [ -z "$got" ] && got="-"
    if [ "$got" = "$want" ]; then v=PASS; else v=FAIL; fi
    printf '%-4s %-52s %-52s %s\n' "$id" "$want" "$got" "$v"
  done < "$1"
}
cat > "$FA/unit-expect-v1.txt" <<'TXT'
t01|P1812 Exec into pod by a workload identity
t02|P1812 Exec into pod by a person
t03|P1812 Secret read by an unlisted workload identity
t04|-
t05|P1812 Secrets listed across all namespaces
t06|-
t07|P1812 RBAC grants cluster-admin or a wildcard
t08|-
t09|P1812 RBAC grants cluster-admin or a wildcard
t10|P1812 Privileged pod requested
t11|-
TXT
unit_table "$FA/unit-expect-v1.txt" "$FA/unit-alerts.jsonl" | tee "$FA/unit-v1.txt"
echo
n_fail=$(grep -c ' FAIL$' "$FA/unit-v1.txt"); n_pass=$(grep -c ' PASS$' "$FA/unit-v1.txt")
echo "unit test, rules v1: $n_pass passed, $n_fail failed"
check "every audit-rule unit case passes" test "$n_fail" = 0 -a "$n_pass" = 11
[ "$n_fail" != 0 ] && tail -5 "$FA/stderr.txt" | cut -c1-240 | sed -E "s/@([0-9])/ \1/g"

echo '## step 7: tuning a rule, and proving the tuned rule still fires'
# A legitimate job, builder-sync, reads Secrets in its own namespace. The change
# is an exception on one rule. The same unit test then runs again with one new
# case for the job and the original ten.
sed -e '/^- rule: P1812 Secret read by an unlisted workload identity/,/^  tags:/ s/^  priority: WARNING/  exceptions:\n    - name: sync_job\n      fields: [ka.user.name, ka.target.namespace]\n      comps: [=, =]\n      values:\n        - ["system:serviceaccount:p18-12-aud:builder-sync", "p18-12-aud"]\n  priority: WARNING/' \
  "$FA/rules-v1.yaml" > "$FA/rules-v2.yaml"
run <<CMD
diff "$FA/rules-v1.yaml" "$FA/rules-v2.yaml"
CMD
{
  cat "$FA/unit-events.jsonl"
  mkev t12 ResponseComplete get "system:serviceaccount:p18-12-aud:builder-sync" secrets "" p18-12-aud db "" 200 "/api/v1/namespaces/p18-12-aud/secrets/db"
  mkev t13 ResponseComplete get "system:serviceaccount:p18-12-other:builder-sync" secrets "" p18-12-other db "" 200 "/api/v1/namespaces/p18-12-other/secrets/db"
} > "$FA/unit-events-v2.jsonl"
cp "$FA/rules-v2.yaml" "$FA/rules.yaml"; fa_config /w/events.jsonl
run <<CMD
docker run --rm --entrypoint falco -v "$FA:/w:ro" "$FALCO_IMG" -c /w/falco.yaml -V /w/rules.yaml 2>&1 | sed -E "s/@([0-9])/ \1/g"
CMD
fa_replay "$FA/rules-v2.yaml" "$FA/unit-events-v2.jsonl" > "$FA/unit-alerts-v2.jsonl"
{ cat "$FA/unit-expect-v1.txt"; echo 't12|-'; echo 't13|P1812 Secret read by an unlisted workload identity'; } > "$FA/unit-expect-v2.txt"
unit_table "$FA/unit-expect-v2.txt" "$FA/unit-alerts-v2.jsonl" | tee "$FA/unit-v2.txt"
echo
n_fail=$(grep -c ' FAIL$' "$FA/unit-v2.txt"); n_pass=$(grep -c ' PASS$' "$FA/unit-v2.txt")
echo "unit test, rules v2: $n_pass passed, $n_fail failed"
check "the tuned rules pass all thirteen cases" test "$n_fail" = 0 -a "$n_pass" = 13
[ "$n_fail" != 0 ] && tail -5 "$FA/stderr.txt" | cut -c1-240 | sed -E "s/@([0-9])/ \1/g"

# ---------------------------------------------------------------------------
echo
echo '## part 2: the audit rules on a real API server, with atomic actions and Stratus Red Team'

echo '## step 8: a throwaway cluster whose API server writes an audit log'
mkdir -p "$WORK/audit-cluster"
cp "$AUDIT_POLICY_SRC" "$WORK/audit-cluster/audit-policy.yaml"
cat > "$WORK/audit-cluster/cluster.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $AUDIT_CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $WORK/audit-cluster/audit-policy.yaml
        containerPath: /etc/kubernetes/policies/audit-policy.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: InitConfiguration
        timeouts:
          controlPlaneComponentHealthCheck: 10m
          kubernetesAPICall: 10m
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: audit-policy-file
              value: /etc/kubernetes/policies/audit-policy.yaml
            - name: audit-log-path
              value: /var/log/kubernetes/kube-apiserver-audit.log
          extraVolumes:
            - name: audit-policies
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
            - name: audit-logs
              hostPath: /var/log/kubernetes
              mountPath: /var/log/kubernetes
              readOnly: false
              pathType: DirectoryOrCreate
YAML
have_audit=1
run <<CMD
kind create cluster --config "$WORK/audit-cluster/cluster.yaml" --kubeconfig "$AUDIT_KC" --wait 300s 2>&1 | tail -4
CMD
audit_ctx=$(kubectl --kubeconfig "$AUDIT_KC" config current-context 2>/dev/null)
case "$audit_ctx" in
  kind-$AUDIT_CLUSTER) echo "audit cluster context: $audit_ctx" ;;
  *) echo "the audit cluster context is '$audit_ctx', not kind-$AUDIT_CLUSTER; skipping part 2"; audit_ctx="" ;;
esac
run <<CMD
docker exec $AUDIT_CLUSTER-control-plane grep -n 'audit-' /etc/kubernetes/manifests/kube-apiserver.yaml | head -4
CMD

if [ -n "$audit_ctx" ]; then
echo '## step 9: a victim namespace, two identities and a Secret'
cat > "$WORK/audit-lab.yaml" <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-aud
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: builder
  namespace: p18-12-aud
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p18-12-aud
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: builder
  namespace: p18-12-aud
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create", "get"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: builder
  namespace: p18-12-aud
subjects:
  - kind: ServiceAccount
    name: builder
    namespace: p18-12-aud
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: builder
---
apiVersion: v1
kind: Secret
metadata:
  name: db
  namespace: p18-12-aud
type: Opaque
stringData:
  password: not-a-real-password
---
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: p18-12-aud
  labels:
    app: web
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: BUSYBOX_IMAGE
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
sed -i "s#BUSYBOX_IMAGE#$BUSYBOX#" "$WORK/audit-lab.yaml"
run <<CMD
kubectl --kubeconfig "$AUDIT_KC" apply -f "$WORK/audit-lab.yaml"
kubectl --kubeconfig "$AUDIT_KC" wait --for=condition=Ready pod/web -n p18-12-aud --timeout=180s
CMD

echo '## step 10: atomic actions, one per technique, each tagged with its ATT&CK ID'
BTOK=$(kubectl --kubeconfig "$AUDIT_KC" create token builder -n p18-12-aud --duration=1h 2>/dev/null)
# The builder identity talks to the API server with its token alone, so the
# audit log names it and not the admin certificate.
AUDIT_SERVER=$(kubectl --kubeconfig "$AUDIT_KC" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl --kubeconfig "$AUDIT_KC" config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$WORK/audit-ca.crt"
AS_BUILDER="kubectl --kubeconfig /dev/null --server $AUDIT_SERVER --certificate-authority $WORK/audit-ca.crt --token=\$BTOK"
echo '# T1609 Container Administration Command: the builder identity runs a command in the Pod'
run <<CMD
$AS_BUILDER exec -n p18-12-aud web -- id
CMD
echo '# T1552.007 Unsecured Credentials: Container API: the builder identity reads a Secret'
run <<CMD
$AS_BUILDER get secret db -n p18-12-aud -o name
CMD
echo '# T1098.006 Additional Container Cluster Roles: a binding gives a ServiceAccount cluster-admin'
run <<CMD
kubectl --kubeconfig "$AUDIT_KC" create clusterrolebinding p18-12-web-admin --clusterrole=cluster-admin --serviceaccount=p18-12-aud:web
CMD
echo '# T1610 Deploy Container, deliberate: a privileged Pod, which Pod Security refuses. The request is still audited.'
cat > "$WORK/privileged.yaml" <<'YAML'
# INSECURE ON PURPOSE: a privileged Pod that the restricted namespace refuses. Lab cluster only.
apiVersion: v1
kind: Pod
metadata:
  name: p18-12-evil
  namespace: p18-12-aud
spec:
  containers:
    - name: c
      image: BUSYBOX_IMAGE
      command: ["sleep", "60"]
      securityContext:
        privileged: true
YAML
sed -i "s#BUSYBOX_IMAGE#$BUSYBOX#" "$WORK/privileged.yaml"
run <<CMD
kubectl --kubeconfig "$AUDIT_KC" apply -f "$WORK/privileged.yaml"
CMD

echo '## step 11: two Stratus Red Team techniques against the same cluster'
export STRATUS_HOME_DIR="$WORK/stratus-home"
mkdir -p "$WORK/stratus-home"
run <<CMD
KUBECONFIG="$AUDIT_KC" HOME="$WORK/stratus-home" stratus detonate k8s.credential-access.dump-secrets 2>&1 | tail -8
CMD
run <<CMD
KUBECONFIG="$AUDIT_KC" HOME="$WORK/stratus-home" timeout 25 stratus detonate k8s.persistence.create-admin-clusterrole 2>&1 | tail -8
CMD

echo '## step 12: the real audit log, replayed through the rules'
docker cp "$AUDIT_CLUSTER-control-plane:/var/log/kubernetes/kube-apiserver-audit.log" "$FA/audit.log" >/dev/null 2>&1
echo "events in the audit log: $(wc -l < "$FA/audit.log" | tr -d ' ')"
fa_replay "$FA/rules-v2.yaml" "$FA/audit.log" > "$FA/audit-alerts.jsonl"
echo "alerts: $(wc -l < "$FA/audit-alerts.jsonl" | tr -d ' ')"
[ ! -s "$FA/audit-alerts.jsonl" ] && tail -5 "$FA/stderr.txt" | cut -c1-240 | sed -E "s/@([0-9])/ \1/g"
run <<CMD
jq -r '[.priority, .rule, .output_fields["ka.user.name"], (.output_fields["ka.target.name"] // .output_fields["ka.target.namespace"] // "-")] | @tsv' "$FA/audit-alerts.jsonl" | sort | uniq -c | sort -k2,2 -k1,1nr
CMD
echo '# what else fired: any user that is not kubernetes-admin or one of the lab identities'
run <<CMD
jq -r 'select(.output_fields["ka.user.name"] != "kubernetes-admin" and (.output_fields["ka.user.name"] | test("p18-12-aud") | not)) | [.rule, .output_fields["ka.user.name"]] | @tsv' "$FA/audit-alerts.jsonl" | sort | uniq -c
CMD

has_alert() { # has_alert RULE USER-REGEX [FIELD REGEX]: did the replay raise it
  jq -e --arg r "$1" --arg u "$2" 'select(.rule == $r and (.output_fields["ka.user.name"] | test($u)))' "$FA/audit-alerts.jsonl" >/dev/null 2>&1
}
AUD_T1609=MISSED;    has_alert "P1812 Exec into pod by a workload identity" 'builder$' && AUD_T1609=DETECTED
AUD_T1552=MISSED;    has_alert "P1812 Secret read by an unlisted workload identity" 'builder$' && AUD_T1552=DETECTED
AUD_T1098=MISSED;    has_alert "P1812 RBAC grants cluster-admin or a wildcard" 'kubernetes-admin' && AUD_T1098=DETECTED
AUD_T1610=MISSED;    has_alert "P1812 Privileged pod requested" 'kubernetes-admin' && AUD_T1610=DETECTED
AUD_DUMP=MISSED;     has_alert "P1812 Secrets listed across all namespaces" 'kubernetes-admin' && AUD_DUMP=DETECTED
AUD_STRATUS_RBAC=MISSED
jq -e 'select(.rule == "P1812 RBAC grants cluster-admin or a wildcard" and (.output_fields["ka.target.name"] | test("stratus")))' "$FA/audit-alerts.jsonl" >/dev/null 2>&1 && AUD_STRATUS_RBAC=DETECTED
check "exec by the builder identity is detected" test "$AUD_T1609" = DETECTED
check "the Secret read by the builder identity is detected" test "$AUD_T1552" = DETECTED
check "the cluster-admin binding is detected" test "$AUD_T1098" = DETECTED
check "the refused privileged Pod request is detected" test "$AUD_T1610" = DETECTED
check "Stratus dump-secrets is detected" test "$AUD_DUMP" = DETECTED
check "Stratus create-admin-clusterrole is detected" test "$AUD_STRATUS_RBAC" = DETECTED
fi

echo '## step 13: the throwaway cluster is deleted before the runtime tools start'
run <<CMD
kind delete cluster --name $AUDIT_CLUSTER
CMD
have_audit=0

# ---------------------------------------------------------------------------
echo
echo '## part 3: runtime detection and response on the cluster you passed in'
echo "## step 14: the lab's namespaces, workloads and network policies"
cat > "$WORK/lab.yaml" <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-falco
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
  annotations:
    security.example/exception-reason: "The Falco DaemonSet mounts host paths; the container runs without privilege."
    security.example/exception-expires: "2027-06-30"
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-tetragon
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
  annotations:
    security.example/exception-reason: "The Tetragon agent runs on the host network and mounts host paths."
    security.example/exception-expires: "2027-06-30"
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-response
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-guarded
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-naive
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: canary
  namespace: p18-12-app
data:
  canary-credentials: "canary_key = not-a-real-credential-0000\n"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: canary
  namespace: p18-12-guarded
data:
  canary-credentials: "canary_key = not-a-real-credential-0000\n"
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p18-12-app
automountServiceAccountToken: true # a dedicated identity; the atomic action reads its token
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: nbclient
  namespace: p18-12-app
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: victim
  namespace: p18-12-guarded
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: legit
  namespace: p18-12-naive
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: p18-12-app
  labels:
    app: web
spec:
  serviceAccountName: web
  automountServiceAccountToken: true
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: BUSYBOX_IMAGE
      command: ["sleep", "7200"]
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: canary
          mountPath: /opt/canary
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: canary
      configMap:
        name: canary
---
apiVersion: v1
kind: Pod
metadata:
  name: nbclient
  namespace: p18-12-app
  labels:
    app: nbclient
spec:
  serviceAccountName: nbclient
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 101
    runAsGroup: 102
    fsGroup: 102
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: curl
      image: CURL_IMAGE
      command: ["sleep", "7200"]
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Pod
metadata:
  name: victim
  namespace: p18-12-guarded
  labels:
    app: victim
spec:
  serviceAccountName: victim
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: BUSYBOX_IMAGE
      command: ["sleep", "7200"]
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: canary
          mountPath: /opt/canary
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: canary
      configMap:
        name: canary
---
apiVersion: v1
kind: Pod
metadata:
  name: legit
  namespace: p18-12-naive
  labels:
    app: legit
spec:
  serviceAccountName: legit
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: BUSYBOX_IMAGE
      command: ["sleep", "7200"]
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pager
  namespace: p18-12-response
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pool
  namespace: p18-12-response
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pager-www
  namespace: p18-12-response
data:
  index.html: "pager stand-in\n"
  page: |
    #!/bin/sh
    PATH=/bin:/usr/bin:/sbin:/usr/sbin; export PATH
    body=$(head -c "${CONTENT_LENGTH:-0}")
    printf '%s %s\n' "$(date +%s)" "$body" | tr -d '\r' >> /tmp/pages.log
    printf 'Content-Type: text/plain\r\n\r\nok\r\n'
---
apiVersion: v1
kind: Pod
metadata:
  name: pager
  namespace: p18-12-response
  labels:
    app: pager
spec:
  serviceAccountName: pager
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: httpd
      image: BUSYBOX_IMAGE
      command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
      ports:
        - containerPort: 8080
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: www
          mountPath: /www
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: www
      configMap:
        name: pager-www
        defaultMode: 292 # 0444
        items:
          - key: index.html
            path: index.html
          - key: page
            path: cgi-bin/page
            mode: 365 # 0555
---
apiVersion: v1
kind: Pod
metadata:
  name: pool
  namespace: p18-12-response
  labels:
    app: pool
spec:
  serviceAccountName: pool
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: nc
      image: BUSYBOX_IMAGE
      command: ["sh", "-c", "while true; do nc -l -p 3333 > /dev/null; done"]
      ports:
        - containerPort: 3333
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pager
  namespace: p18-12-response
spec:
  selector:
    app: pager
  ports:
    - port: 8080
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: pool
  namespace: p18-12-response
spec:
  selector:
    app: pool
  ports:
    - port: 3333
      targetPort: 3333
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-12-response
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-pager
  namespace: p18-12-response
spec:
  podSelector:
    matchLabels:
      app: pager
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-12-falco
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-12-app
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-12-naive
      ports:
        - port: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-pool
  namespace: p18-12-response
spec:
  podSelector:
    matchLabels:
      app: pool
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-12-app
      ports:
        - port: 3333
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-talon
  namespace: p18-12-response
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: falco-talon
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-12-falco
      ports:
        - port: 2803
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-12-app
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-12-guarded
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-12-naive
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
YAML
sed -i -e "s#BUSYBOX_IMAGE#$BUSYBOX#" -e "s#CURL_IMAGE#$CURL_IMAGE#" "$WORK/lab.yaml"
run <<CMD
kubectl apply -f "$WORK/lab.yaml" 2>&1 | grep -c created
kubectl get namespaces -l 'pod-security.kubernetes.io/enforce' --no-headers -o 'custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\.kubernetes\.io/enforce' | grep p18-12 | sort
CMD
run <<CMD
kubectl wait --for=condition=Ready pod/web pod/nbclient -n p18-12-app --timeout=240s; kubectl wait --for=condition=Ready pod/victim -n p18-12-guarded --timeout=240s; kubectl wait --for=condition=Ready pod/legit -n p18-12-naive --timeout=240s; kubectl wait --for=condition=Ready pod/pager pod/pool -n p18-12-response --timeout=240s
CMD

echo '## step 15: the runtime rules, written from scratch'
cat > "$WORK/syscall-rules.yaml" <<'YAML'
# Detection rules for system calls inside containers. Written for chapter 18.12.
# They use no macro or list from the default ruleset, so they load on their own.
- list: p1812_app_namespaces
  items: [p18-12-app, p18-12-guarded, p18-12-naive]

- list: p1812_shells
  items: [sh, ash, bash, dash]

- list: p1812_miner_names
  items: [xmrig, minerd, cpuminer, cgminer, ethminer]

- list: p1812_pool_ports
  items: [3333, 4444, 5555, 7777, 14444]

# Programs that may read the ServiceAccount token. The list is the allowlist a
# team writes for its own workload; here it names one program that never runs.
- list: p1812_token_readers
  items: [app-client]

- macro: p1812_exec
  condition: (evt.type in (execve, execveat))

- macro: p1812_open_read
  condition: (evt.type in (open, openat, openat2) and evt.is_open_read=true and fd.typechar='f' and fd.num>=0)

# The first version of this macro tested evt.rawres>=0 only, which a blocking
# connect satisfies and a non-blocking one does not: its connect returns
# EINPROGRESS (a negative result) while the handshake finishes. Falco's default
# outbound macro accepts both, and so does this one now.
- macro: p1812_outbound_blocking_only
  condition: (evt.type=connect and (fd.typechar=4 or fd.typechar=6) and evt.rawres>=0)

- macro: p1812_outbound
  condition: (evt.type=connect and (fd.typechar=4 or fd.typechar=6) and (evt.rawres>=0 or evt.res=EINPROGRESS))

- macro: p1812_in_app
  condition: (container.id != host and k8s.ns.name in (p1812_app_namespaces))

- rule: P1812 Shell spawned in app container
  desc: A shell started inside a container of an application namespace. Someone ran exec, or a process did.
  condition: p1812_exec and p1812_in_app and proc.name in (p1812_shells)
  output: >-
    P1812 Shell spawned in app container (cmd=%proc.cmdline user=%user.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name container=%container.name)
  priority: WARNING
  tags: [p18-12, container, mitre_execution, T1059.004]

- rule: P1812 Service account token read
  desc: A program that is not on the allowlist read the Pod's ServiceAccount token.
  condition: >
    p1812_open_read and p1812_in_app and fd.name contains "secrets/kubernetes.io/serviceaccount"
    and not proc.name in (p1812_token_readers)
  output: >-
    P1812 Service account token read (cmd=%proc.cmdline file=%fd.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: WARNING
  tags: [p18-12, container, mitre_credential_access, T1552.007]

- rule: P1812 Canary credentials read
  desc: Nothing legitimate reads the decoy credentials file, so any read is an intruder.
  condition: p1812_open_read and p1812_in_app and fd.name endswith "canary-credentials"
  output: >-
    P1812 Canary credentials read (cmd=%proc.cmdline file=%fd.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_credential_access, T1552.001]

- rule: P1812 Cryptominer process started
  desc: A process with a miner's name, or a command line that names a mining pool, started in a container.
  condition: >
    p1812_exec and p1812_in_app
    and (proc.name in (p1812_miner_names) or proc.cmdline contains "stratum+tcp://")
  output: >-
    P1812 Cryptominer process started (cmd=%proc.cmdline user=%user.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_impact, T1496.001]

- rule: P1812 Mining pool connection
  desc: A container connected to a port that mining pools use.
  condition: p1812_outbound and p1812_in_app and fd.sport in (p1812_pool_ports)
  output: >-
    P1812 Mining pool connection (cmd=%proc.cmdline dest=%fd.sip:%fd.sport
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_impact, T1496.001]

# A control, kept so the lab can show what the first version of the macro missed.
# It is not a detection to keep: delete it once the fix is verified.
- rule: P1812 Mining pool connection, blocking connect only
  desc: The pool rule as first written, with a macro that misses a non-blocking connect.
  condition: p1812_outbound_blocking_only and p1812_in_app and fd.sport in (p1812_pool_ports)
  output: >-
    P1812 Mining pool connection, blocking connect only (cmd=%proc.cmdline dest=%fd.sip:%fd.sport
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: NOTICE
  tags: [p18-12, container, mitre_impact, T1496.001, control]

- rule: P1812 Process started in app container
  desc: Every process start in an application namespace. Useful for a hunt, far too noisy to keep.
  condition: p1812_exec and p1812_in_app
  output: >-
    P1812 Process started in app container (cmd=%proc.cmdline
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: INFORMATIONAL
  tags: [p18-12, container, hunt]
YAML
run <<CMD
cat "$WORK/syscall-rules.yaml"
CMD
cp "$WORK/syscall-rules.yaml" "$FA/rules.yaml"
cat > "$FA/falco-default.yaml" <<'YAML'
engine:
  kind: nodriver
load_plugins: []
rules_files:
  - /w/rules.yaml
json_output: true
log_stderr: true
YAML
run <<CMD
docker run --rm --entrypoint falco -v "$FA:/w:ro" "$FALCO_IMG" -V /w/rules.yaml 2>&1 | head -12 | sed -E "s/@([0-9])/ \1/g"
CMD

echo '## step 16: the charts, checked against the digests their repositories publish'
pull_chart falco "$FALCO_CHART" "$FALCO_CHART_URL"; falco_chart_ok=$CHART_OK
pull_chart falco-talon "$TALON_CHART" "$TALON_CHART_URL"; talon_chart_ok=$CHART_OK
pull_chart tetragon "$TETRAGON_CHART" "$TETRAGON_CHART_URL"; tetragon_chart_ok=$CHART_OK
check "the Falco chart matches its published digest" test "$falco_chart_ok" = 1
check "the Falco Talon chart matches its published digest" test "$talon_chart_ok" = 1
check "the Tetragon chart matches its published digest" test "$tetragon_chart_ok" = 1

echo '## step 17: Falco Talon, with the rules that decide when it acts'
cat > "$WORK/talon-values.yaml" <<'YAML'
replicaCount: 1
image:
  registry: docker.io
  repository: falcosecurity/falco-talon
  pullPolicy: IfNotPresent
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1234
  runAsGroup: 1234
  fsGroup: 1234
  seccompProfile:
    type: RuntimeDefault
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
resources:
  requests:
    cpu: 50m
    memory: 64Mi
  limits:
    memory: 256Mi
extraEnv:
  - name: LOG_LEVEL
    value: info
extraVolumes:
  - name: tmp
    emptyDir: {}
extraVolumeMounts:
  - name: tmp
    mountPath: /tmp
# The chart's default grants delete on namespaces, secrets and roles. This
# install needs to read Pods, write NetworkPolicies and Events, and hold a lease.
rbac:
  namespaces: null
  pods: ["get", "list"]
  podsEphemeralcontainers: null
  nodes: null
  podsLog: null
  podsExec: null
  podsEviction: null
  events: ["get", "update", "patch", "create"]
  daemonsets: ["get"]
  deployments: ["get"]
  replicasets: ["get"]
  statefulsets: ["get"]
  networkpolicies: ["get", "update", "patch", "create"]
  caliconetworkpolicies: null
  ciliumnetworkpolicies: null
  roles: null
  clusterroles: null
  configmaps: null
  secrets: null
  leases: ["get", "update", "patch", "watch", "create"]
config:
  rulesOverride: |
    - action: Cut egress
      description: Replace the Pod's egress with one rule that allows only loopback.
      actionner: kubernetes:networkpolicy
      parameters:
        allow_cidr:
          - "127.0.0.1/32"

    - rule: Isolate on a miner
      description: A miner process or a mining pool connection in the app namespace.
      match:
        rules:
          - P1812 Cryptominer process started
          - P1812 Mining pool connection
        output_fields:
          - k8s.ns.name=p18-12-app
      actions:
        - action: Cut egress

    - rule: Would isolate on a shell
      description: The same action on a noisy rule, in dry run, to see what it would have done.
      dry_run: "true"
      match:
        rules:
          - P1812 Shell spawned in app container
        output_fields:
          - k8s.ns.name=p18-12-app
      actions:
        - action: Cut egress

    - rule: Naive isolate on any shell
      description: Isolate on any shell. Only the false-positive drill uses it.
      match:
        rules:
          - P1812 Shell spawned in app container
        output_fields:
          - k8s.ns.name=p18-12-naive
      actions:
        - action: Cut egress
YAML
# The chart copies the image tag into a label, and a label cannot hold a digest,
# so the chart installs the tag and a post-renderer adds the digest to the image.
# The post-renderer also turns off leader election: the chart renders
# `default true false`, which is always true, and a lone replica has no use for it.
cat > "$BIN/talon-pin" <<SH
#!/bin/sh
exec sed -e 's#falcosecurity/falco-talon:0.3.0#falcosecurity/falco-talon:$TALON_TAG#' -e 's#leader_election: true#leader_election: false#'
SH
chmod +x "$BIN/talon-pin"
run <<CMD
cat "$WORK/talon-values.yaml"
CMD
if [ "$talon_chart_ok" = 1 ]; then
have_talon=1
run <<CMD
helm install falco-talon "$WORK/charts/falco-talon-$TALON_CHART.tgz" --namespace p18-12-response -f "$WORK/talon-values.yaml" --post-renderer "$BIN/talon-pin" 2>&1 | head -12
kubectl rollout status deployment/falco-talon -n p18-12-response --timeout=240s
kubectl get deployment falco-talon -n p18-12-response -o jsonpath='{.spec.template.spec.containers[0].image}'; echo
CMD
fi

echo '## step 18: Falco, with Falcosidekick routing to a pager stand-in and to Talon'
{
cat <<YAML
tty: true
driver:
  kind: modern_ebpf
  modernEbpf:
    leastPrivileged: true
image:
  tag: "$FALCO_TAG"
falcoctl:
  image:
    tag: "$FALCOCTL_TAG"
  artifact:
    follow:
      enabled: false
  config:
    artifact:
      install:
        refs: [$FALCO_RULES_REF]
falco:
  json_output: true
  priority: notice
  rule_matching: all
falcosidekick:
  enabled: true
  replicaCount: 1
  image:
    tag: "$SIDEKICK_TAG"
  config:
    debug: true
    slack:
      webhookurl: "http://pager.p18-12-response.svc.cluster.local:8080/cgi-bin/page"
      minimumpriority: "critical"
    talon:
      address: "http://falco-talon.p18-12-response.svc.cluster.local:2803"
customRules:
  p18-12-syscall.yaml: |-
YAML
sed 's/^/    /' "$WORK/syscall-rules.yaml"
} > "$WORK/falco-values.yaml"
run <<CMD
sed -n '1,/^customRules:/p' "$WORK/falco-values.yaml"
CMD
if [ "$falco_chart_ok" = 1 ]; then
have_falco=1
run <<CMD
helm install falco "$WORK/charts/falco-$FALCO_CHART.tgz" --namespace p18-12-falco -f "$WORK/falco-values.yaml" 2>&1 | head -12
CMD
fi
falco_ready() { # falco_ready TRIES: wait for the DaemonSet and Falcosidekick
  local i want have sk
  for i in $(seq 1 "$1"); do
    want=$(kubectl -n p18-12-falco get daemonset falco -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)
    have=$(kubectl -n p18-12-falco get daemonset falco -o jsonpath='{.status.numberReady}' 2>/dev/null)
    sk=$(kubectl -n p18-12-falco get deployment falco-falcosidekick -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
    if [ -n "$want" ] && [ "$want" = "$have" ] && [ "${sk:-0}" -ge 1 ] 2>/dev/null; then
      echo "falco ready on $have of $want nodes; falcosidekick available: $sk (after $((i * 5)) seconds)"; return 0
    fi
    sleep 5
  done
  return 1
}
falco_ok=0
if [ "$have_falco" = 1 ] && falco_ready 72; then falco_ok=1; fi
check "Falco and Falcosidekick are ready" test "$falco_ok" = 1
run <<CMD
kubectl get pods -n p18-12-falco -o wide --no-headers | awk '{print \$1, \$2, \$3}'
CMD
if [ "$falco_ok" != 1 ]; then
  kubectl get pods -n p18-12-falco 2>&1 | tail -5
  kubectl logs -n p18-12-falco ds/falco -c falco --tail=15 2>&1 | cut -c1-200
  kubectl logs -n p18-12-falco ds/falco -c falcoctl-artifact-install --tail=10 2>&1 | cut -c1-200
fi
run <<CMD
kubectl logs -n p18-12-falco ds/falco -c falco 2>/dev/null | grep -iE 'Falco version|Loading rules|Loaded|engine|priority' | head -6 | cut -c1-180 | sed -E 's/@([0-9])/ \1/g'
CMD

echo '## step 19: Tetragon, from its own chart and its own namespace'
cat > "$WORK/tetragon-values.yaml" <<YAML
tetragon:
  image:
    tag: "$TETRAGON_TAG"
tetragonOperator:
  image:
    tag: "$TETRAGON_OP_TAG"
export:
  stdout:
    image:
      tag: "$EXPORT_TAG"
YAML
tetragon_ds_ready() { # tetragon_ds_ready TRIES: wait for the agent DaemonSet
  local i want have
  for i in $(seq 1 "$1"); do
    want=$(kubectl -n p18-12-tetragon get daemonset tetragon -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)
    have=$(kubectl -n p18-12-tetragon get daemonset tetragon -o jsonpath='{.status.numberReady}' 2>/dev/null)
    if [ -n "$want" ] && [ "$want" = "$have" ] && [ "$want" != 0 ]; then echo "tetragon ready on $have of $want nodes (after $((i * 5)) seconds)"; return 0; fi
    sleep 5
  done
  return 1
}
tetragon_diag() {
  kubectl get pods -n p18-12-tetragon --no-headers | awk '{print $1, $2, $3}'
  kubectl get events -n p18-12-tetragon --field-selector type=Warning --no-headers 2>&1 | tail -4 | cut -c1-300
  kubectl logs -n p18-12-tetragon ds/tetragon -c mount-bpf-fs --tail=5 2>&1 | cut -c1-200
}
tetragon_ok=0
if [ "$tetragon_chart_ok" = 1 ]; then
have_tetragon=1
echo '# attempt 1: the chart defaults, which keep the agent unprivileged and mount bpffs from an init container'
run <<CMD
helm install tetragon "$WORK/charts/tetragon-$TETRAGON_CHART.tgz" --namespace p18-12-tetragon -f "$WORK/tetragon-values.yaml" 2>&1 | head -12
CMD
if tetragon_ds_ready 24; then
  tetragon_ok=1
else
  echo 'the agent DaemonSet is not ready after 120 seconds'
  run <<'CMD'
tetragon_diag
CMD
  run <<CMD
docker exec ${ctx#kind-}-control-plane findmnt -o TARGET,PROPAGATION /sys /sys/fs/bpf
CMD
  echo '# attempt 2: the agent container privileged, so that it mounts bpffs itself'
  run <<CMD
helm upgrade tetragon "$WORK/charts/tetragon-$TETRAGON_CHART.tgz" --namespace p18-12-tetragon -f "$WORK/tetragon-values.yaml" --set tetragon.securityContext.privileged=true 2>&1 | head -6
CMD
  if tetragon_ds_ready 36; then tetragon_ok=1; else
    echo 'the agent DaemonSet is still not ready after 180 seconds'
    run <<'CMD'
tetragon_diag
CMD
  fi
fi
run <<'CMD'
kubectl rollout status deployment/tetragon-operator -n p18-12-tetragon --timeout=120s
CMD
fi
kubectl wait --for=condition=Established crd/tracingpoliciesnamespaced.cilium.io --timeout=120s >/dev/null 2>&1 || tetragon_ok=0
check "Tetragon is running and its policy CRDs exist" test "$tetragon_ok" = 1
run <<CMD
kubectl get pods -n p18-12-tetragon --no-headers | awk '{print \$1, \$2, \$3}'
kubectl get crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io --no-headers | awk '{print \$1}'
CMD
run <<CMD
kubectl get pods -n p18-12-response --no-headers | awk '{print \$1, \$2, \$3}'
kubectl logs -n p18-12-response deploy/falco-talon --tail=8 2>&1 | cut -c1-200
CMD

# ---------------------------------------------------------------------------
echo
echo '## part 4: atomic actions inside Pods, and the detection coverage matrix'

# Falco's alerts as one JSON object per line, in a file.
falco_pull() { kubectl logs -n p18-12-falco -l app.kubernetes.io/name=falco -c falco --tail=-1 2>/dev/null | jq -R -c 'fromjson? | select(.rule != null)' > "$WORK/falco-all.jsonl"; }
# The first time, as seconds since the epoch, that RULE fired for POD after T0.
falco_first() { # falco_first RULE POD T0
  jq -r --arg r "$1" --arg p "$2" --argjson t0 "$3" '
    select(.rule == $r and .output_fields["k8s.pod.name"] == $p)
    | ((.time | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) + ((.time | capture("\\.(?<f>[0-9]+)Z$").f | "0." + . | tonumber)))
    | select(. >= $t0 - 1)' "$WORK/falco-all.jsonl" | sort -n | head -1
}
# Wait up to 40 seconds for RULE on POD after T0. Prints the epoch of the
# alert, or nothing.
wait_alert() { # wait_alert RULE POD T0
  local i t
  for i in $(seq 1 40); do
    falco_pull; t=$(falco_first "$1" "$2" "$3")
    [ -n "$t" ] && { echo "$t"; return 0; }
    sleep 1
  done
  return 1
}
# The first line of a pager log that carries RULE, as its epoch second.
pager_first() { kubectl exec -n p18-12-response pager -- cat /tmp/pages.log 2>/dev/null | awk -v r="$1" 'index($0, r) { print $1; exit }'; }
declare -A RES LAT PAGED
# Run one atomic action, then look for its alert. Arguments: label, technique
# ID, rule, pod, then the command on stdin.
atomic() {
  local label=$1 tech=$2 rule=$3 pod=$4 cmd t0 t1 a
  cmd=$(cat)
  echo "# $tech: $label"
  printf '$ %s\n' "$cmd"
  t0=$(now)
  eval "$cmd" 2>&1
  echo
  t1=$(wait_alert "$rule" "$pod" "$t0")
  if [ -n "$t1" ]; then
    RES["$tech|$rule|$pod"]=DETECTED; LAT["$tech|$rule|$pod"]=$(delta "$t0" "$t1")
    echo "-> $rule fired for $pod, $(delta "$t0" "$t1") s after the command started"
  else
    RES["$tech|$rule|$pod"]=MISSED; LAT["$tech|$rule|$pod"]=-
    echo "-> $rule did NOT fire for $pod within 40 s"
  fi
  echo
}

# How many alerts RULE raised for POD at or after T0 (epoch seconds, no slack).
# An optional fourth argument is a regex the alert's command line must match,
# and an optional fifth is an upper bound on the time.
count_alerts() { # count_alerts RULE POD T0 [CMD-REGEX [T1]]
  jq -r --arg r "$1" --arg p "$2" --argjson t0 "$3" --arg c "${4:-}" --argjson t1 "${5:-9999999999}" '
    select(.rule == $r and .output_fields["k8s.pod.name"] == $p
           and ($c == "" or ((.output_fields["proc.cmdline"] // "") | test($c))))
    | ((.time | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) + ((.time | capture("\\.(?<f>[0-9]+)Z$").f | "0." + . | tonumber)))
    | select(. >= $t0 and . < $t1)' "$WORK/falco-all.jsonl" | wc -l | tr -d ' '
}
# One line per negative test: the count must be 0.
declare -A NEG
neg_report() { # neg_report KEY LABEL COUNT
  NEG[$1]=$3
  if [ "$3" = 0 ]; then echo "silent: $2 (0 alerts)"; else echo "FIRED:  $2 ($3 alerts)"; fi
}

if [ "$falco_ok" = 1 ]; then
echo '## step 20: a quiet period, then the noise the default rules make on their own'
sleep 30
falco_pull
run <<CMD
jq -r '[.priority, .rule] | @tsv' "$WORK/falco-all.jsonl" | sort | uniq -c | sort -nr | head -8
CMD
NOISE_BEFORE=$(wc -l < "$WORK/falco-all.jsonl" | tr -d ' ')
echo "alerts before any action in an application namespace: $NOISE_BEFORE"

echo '## step 21: one atomic action per technique'
st21=$(now)
W="kubectl exec -n p18-12-app web --"
atomic "a shell in the container" T1059.004 "P1812 Shell spawned in app container" web <<CMD
$W sh -c 'id -u'
CMD
sleep 5
check "no automatic isolation after the shell alone (the Talon rule is in dry run)" test -z "$(kubectl get networkpolicy web -n p18-12-app --no-headers 2>/dev/null)"
atomic "read the ServiceAccount token (the length is printed, not the token)" T1552.007 "P1812 Service account token read" web <<CMD
$W cat /var/run/secrets/kubernetes.io/serviceaccount/token | wc -c
CMD
atomic "read the decoy credentials file" T1552.001 "P1812 Canary credentials read" web <<CMD
$W cat /opt/canary/canary-credentials
CMD
atomic "connect to a mining pool port" T1496.001 "P1812 Mining pool connection" web <<CMD
$W sh -c 'echo hello | nc -w 2 pool.p18-12-response.svc.cluster.local 3333'; echo exit=\$?
CMD

echo '## step 22: Falco Talon cut the Pod'"'"'s egress, and the pool is unreachable now'
np_wait() { # np_wait NS NAME TRIES: wait for a NetworkPolicy; prints seconds
  local i
  for i in $(seq 1 "$3"); do
    kubectl get networkpolicy "$2" -n "$1" >/dev/null 2>&1 && { echo "$i"; return 0; }
    sleep 1
  done
  return 1
}
secs=$(np_wait p18-12-app web 40)
check "Falco Talon created a NetworkPolicy for the Pod after the pool connection" test -n "$secs"
run <<'CMD'
kubectl get networkpolicy web -n p18-12-app -o json | jq '{name: .metadata.name, managedBy: .metadata.labels["app.kubernetes.io/managed-by"], podSelector: .spec.podSelector, policyTypes: .spec.policyTypes, egress: .spec.egress}'
CMD
run <<'CMD'
kubectl exec -n p18-12-app web -- sh -c 'echo hello | nc -w 2 pool.p18-12-response.svc.cluster.local 3333'; echo exit=$?
CMD
run <<'CMD'
kubectl logs -n p18-12-response deploy/falco-talon --tail=40 | grep -iE 'networkpolicy|Isolate|Would|dry' | tail -6 | cut -c1-260
CMD
echo '# the policy is the only change, so deleting it restores the Pod'
run <<'CMD'
kubectl delete networkpolicy web -n p18-12-app
CMD
atomic "run a process named like a miner (a copy of busybox called xmrig)" T1496.001 "P1812 Cryptominer process started" web <<CMD
$W sh -c 'cp /bin/busybox /tmp/xmrig && /tmp/xmrig --url stratum+tcp://pool.example.invalid:3333'; echo exit=\$?
CMD
secs=$(np_wait p18-12-app web 40)
check "Falco Talon cut the Pod's egress again after the miner process" test -n "$secs"
run <<'CMD'
kubectl delete networkpolicy web -n p18-12-app --ignore-not-found
CMD

echo '## step 22a: negative tests, each aimed at one rule, and the allowlisted token reader'
echo '# Nothing below may fire the rule it is aimed at. A control read runs last: Falco judges events in order, so once the control alerts, everything before it has been judged.'
kubectl delete networkpolicy web -n p18-12-app --ignore-not-found >/dev/null 2>&1
echo '# the allowlist: app-client is on p1812_token_readers, app-other is not, and both read the token the same way'
tn0=$(now)
run <<'CMD'
kubectl exec -n p18-12-app web -- sh -c 'printf "#!/bin/sh\nread -r t < /var/run/secrets/kubernetes.io/serviceaccount/token\necho \"read \${#t} characters\"\n" > /tmp/app-client; cp /tmp/app-client /tmp/app-other; chmod 755 /tmp/app-client /tmp/app-other; /tmp/app-client; /tmp/app-other'
CMD
echo '# a command that is not a shell, an ordinary file read and a directory listing, all in web'
echo '# the window starts 3 s after the script-writing shell, so its own alerts fall outside it'
sleep 3
tn1=$(now)
run <<'CMD'
kubectl exec -n p18-12-app web -- id -u
kubectl exec -n p18-12-app web -- cat /etc/hostname > /dev/null; echo exit=$?
kubectl exec -n p18-12-app web -- ls /opt/canary
CMD
echo '# a shell in a namespace that is not an application namespace'
run <<'CMD'
kubectl exec -n p18-12-response pager -- sh -c 'echo outside the application namespaces'
CMD
echo '# a connection to a port that is not a pool port (the pager listens on 8080)'
run <<'CMD'
kubectl exec -n p18-12-app web -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/; echo exit=$?
CMD
echo '# a command line that mentions a miner and starts none'
run <<'CMD'
kubectl exec -n p18-12-app nbclient -- sh -c 'echo xmrig-docs stratum'
CMD
echo '# the controls, last: a real read of the decoy file in web, then the same in nbclient'
tc0=$(now)
run <<'CMD'
kubectl exec -n p18-12-app web -- cat /opt/canary/canary-credentials
CMD
t_ctl=$(wait_alert "P1812 Canary credentials read" web "$tc0")
if [ -n "$t_ctl" ]; then echo "control: the canary rule fired $(delta "$tc0" "$t_ctl") s after the read in web"; else echo "control: the canary rule did NOT fire for web"; fi
tc1=$(now)
run <<'CMD'
kubectl exec -n p18-12-app nbclient -- sh -c 'echo decoy > /tmp/canary-credentials; cat /tmp/canary-credentials'
CMD
t_ctl2=$(wait_alert "P1812 Canary credentials read" nbclient "$tc1")
if [ -n "$t_ctl2" ]; then echo "control: the canary rule fired $(delta "$tc1" "$t_ctl2") s after the read in nbclient"; else echo "control: the canary rule did NOT fire for nbclient"; fi
echo '# the pager is in a namespace no rule watches, so no control can run there; the controls above, which come after its negative, bound it by order'
sleep 3; falco_pull
neg_report TOKEN_ALLOWED "the token read by app-client, which is on the allowlist" "$(count_alerts 'P1812 Service account token read' web "$tn0" 'app-client' "$tc0")"
n_other=$(count_alerts 'P1812 Service account token read' web "$tn0" 'app-other' "$tc0")
echo "fired:  the token read by app-other, which is not on the allowlist ($n_other alerts, expected)"
neg_report SHELL_WEB "the shell rule, for commands in web that are not a shell" "$(count_alerts 'P1812 Shell spawned in app container' web "$tn1" '' "$tc0")"
neg_report SHELL_PAGER "the shell rule, for a shell in p18-12-response" "$(count_alerts 'P1812 Shell spawned in app container' pager "$tn1" '' "$tc1")"
neg_report CANARY "the canary rule, for an ordinary file read and a directory listing" "$(count_alerts 'P1812 Canary credentials read' web "$tn1" '' "$tc0")"
neg_report POOL "the pool rule, for a connection to port 8080" "$(count_alerts 'P1812 Mining pool connection' web "$tn1" '' "$tc0")"
neg_report MINER "the miner rule, for a command line that only mentions one" "$(count_alerts 'P1812 Cryptominer process started' nbclient "$tn1" '' "$tc1")"
check "the control reads were detected, so the silent results are not a late alert" test -n "$t_ctl" -a -n "$t_ctl2"
check "the allowlisted reader app-client does not fire the token rule" test "${NEG[TOKEN_ALLOWED]}" = 0
check "a reader off the allowlist, app-other, fires the token rule" test "${n_other:-0}" -ge 1
check "a command that is not a shell does not fire the shell rule" test "${NEG[SHELL_WEB]}" = 0
check "a shell outside the application namespaces does not fire the shell rule" test "${NEG[SHELL_PAGER]}" = 0
check "an ordinary file read does not fire the canary rule" test "${NEG[CANARY]}" = 0
check "a connection to a non-pool port does not fire the pool rule" test "${NEG[POOL]}" = 0
check "a command line that only mentions a miner does not fire the miner rule" test "${NEG[MINER]}" = 0

echo '## step 22b: a non-blocking connect, against the pool rule as fixed and as first written'
echo '# BusyBox nc and wget connect with a blocking socket. curl uses a non-blocking one, so its connect returns EINPROGRESS.'
nb0=$(now)
atomic "a non-blocking connect to a mining pool port (curl)" T1496.001 "P1812 Mining pool connection" nbclient <<'CMD'
kubectl exec -n p18-12-app nbclient -- sh -c 'curl -s -m 3 telnet://pool.p18-12-response.svc.cluster.local:3333 </dev/null; echo exit=$?'
CMD
sleep 2; falco_pull
CTRL_RULE="P1812 Mining pool connection, blocking connect only"
NB_OLD=MISSED;          [ -n "$(falco_first "$CTRL_RULE" nbclient "$nb0")" ] && NB_OLD=DETECTED
NB_OLD_BLOCKING=MISSED; [ -n "$(falco_first "$CTRL_RULE" web "$st21")" ] && NB_OLD_BLOCKING=DETECTED
echo "the pool rule as fixed, curl (non-blocking): ${RES[T1496.001|P1812 Mining pool connection|nbclient]:-NOT RUN}"
echo "the pool rule as first written, curl (non-blocking): $NB_OLD"
echo "the pool rule as first written, nc (blocking): $NB_OLD_BLOCKING"
secs=$(np_wait p18-12-app nbclient 40)
check "Falco Talon cut the egress of the Pod that made the non-blocking connect" test -n "$secs"
run <<'CMD'
kubectl delete networkpolicy nbclient -n p18-12-app --ignore-not-found
CMD

echo '## step 23: the detection coverage matrix'
falco_pull
printf '%-10s %-9s %-42s %-9s %s\n' technique source rule result seconds
mrow() { printf '%-10s %-9s %-42s %-9s %s\n' "$1" "$2" "$3" "$4" "$5"; }
mrow T1609      k8s_audit "P1812 Exec into pod by a workload identity"   "$AUD_T1609" "-"
mrow T1552.007  k8s_audit "P1812 Secret read by an unlisted workload identity" "$AUD_T1552" "-"
mrow T1552.007  k8s_audit "P1812 Secrets listed across all namespaces (Stratus)" "$AUD_DUMP" "-"
mrow T1098.006  k8s_audit "P1812 RBAC grants cluster-admin (kubectl)"       "$AUD_T1098" "-"
mrow T1098.006  k8s_audit "P1812 RBAC grants a wildcard (Stratus)"          "$AUD_STRATUS_RBAC" "-"
mrow T1610      k8s_audit "P1812 Privileged pod requested (refused)"        "$AUD_T1610" "-"
for key in "T1059.004|P1812 Shell spawned in app container|web" "T1552.007|P1812 Service account token read|web" \
           "T1552.001|P1812 Canary credentials read|web" "T1496.001|P1812 Mining pool connection|web" \
           "T1496.001|P1812 Cryptominer process started|web"; do
  rule=${key#*|}; rule=${rule%|*}
  mrow "${key%%|*}" syscall "$rule" "${RES[$key]:-NOT RUN}" "${LAT[$key]:--}"
  check "$rule detects its atomic action" test "${RES[$key]}" = DETECTED
done
echo '# a non-blocking connect (curl), against the rule as fixed and as first written'
mrow T1496.001  syscall "P1812 Mining pool connection (curl)"   "${RES[T1496.001|P1812 Mining pool connection|nbclient]:-NOT RUN}" "${LAT[T1496.001|P1812 Mining pool connection|nbclient]:--}"
mrow T1496.001  syscall "P1812 Mining pool connection, blocking connect only (curl)" "${NB_OLD:-NOT RUN}" "-"
check "the fixed pool rule detects a non-blocking connect" test "${RES[T1496.001|P1812 Mining pool connection|nbclient]}" = DETECTED
check "the pool rule as first written misses the non-blocking connect" test "$NB_OLD" = MISSED
check "the pool rule as first written still sees the blocking connect" test "$NB_OLD_BLOCKING" = DETECTED

echo '## step 24: the host kernel, which decides what Tetragon can enforce here'
run <<'CMD'
uname -r
grep -E '^CONFIG_(BPF_KPROBE_OVERRIDE|BPF_LSM|DEBUG_INFO_BTF)=' "/boot/config-$(uname -r)" 2>&1 | head -5
cat /sys/kernel/security/lsm 2>&1; echo
CMD

echo '## part 5: Tetragon Sigkill against Falco, on the same action'
cat > "$WORK/tracing-policy.yaml" <<'YAML'
apiVersion: cilium.io/v1alpha1
kind: TracingPolicyNamespaced
metadata:
  name: p18-12-canary-kill
  namespace: p18-12-guarded
spec:
  kprobes:
    - call: "security_file_permission"
      syscall: false
      return: true
      args:
        - index: 0
          type: "file"
        - index: 1
          type: "int"
      returnArg:
        index: 0
        type: "int"
      selectors:
        - matchArgs:
            - index: 0
              operator: "Postfix"
              values:
                - "canary-credentials"
            - index: 1
              operator: "Equal"
              values:
                - "4" # MAY_READ
          matchActions:
            - action: Sigkill
YAML
echo '## step 25: the policy, applied to one namespace'
if [ "$tetragon_ok" = 1 ]; then
run <<CMD
cat "$WORK/tracing-policy.yaml"
kubectl apply -f "$WORK/tracing-policy.yaml"
CMD
tp_loaded=0
for i in $(seq 1 30); do
  if kubectl exec -n p18-12-tetragon ds/tetragon -c tetragon -- tetra tracingpolicy list 2>/dev/null | grep -q 'p18-12-canary-kill'; then tp_loaded=1; break; fi
  sleep 2
done
run <<'CMD'
kubectl exec -n p18-12-tetragon ds/tetragon -c tetragon -- tetra tracingpolicy list 2>&1 | cut -c1-160
CMD
check "Tetragon loaded the namespaced policy" test "$tp_loaded" = 1
sleep 5

echo '## step 26: the same read in a watched namespace and in the guarded one'
tg0=$(now)
run <<'CMD'
kubectl exec -n p18-12-app web -- cat /opt/canary/canary-credentials; echo exit=$?
CMD
run <<'CMD'
kubectl exec -n p18-12-guarded victim -- cat /opt/canary/canary-credentials; echo exit=$?
CMD
echo '# a read the policy does not match, in the guarded namespace'
run <<'CMD'
kubectl exec -n p18-12-guarded victim -- cat /etc/hostname >/dev/null; echo exit=$?
CMD
g_exit=$(kubectl exec -n p18-12-guarded victim -- cat /opt/canary/canary-credentials >/dev/null 2>&1; echo $?)
w_exit=$(kubectl exec -n p18-12-app web -- cat /opt/canary/canary-credentials >/dev/null 2>&1; echo $?)
check "the guarded read is killed (exit 137)" test "$g_exit" = 137
check "the watched read completes (exit 0)" test "$w_exit" = 0
echo '# Tetragon recorded the kill; Falco recorded the read in both namespaces'
for i in 1 2 3 4 5 6; do
  kubectl logs -n p18-12-tetragon ds/tetragon -c export-stdout --tail=5000 2>/dev/null > "$WORK/tetragon-events.jsonl"
  grep -q 'p18-12-canary-kill' "$WORK/tetragon-events.jsonl" && break
  sleep 5
done
run <<'CMD'
kubectl logs -n p18-12-tetragon ds/tetragon -c export-stdout --tail=3000 | jq -c 'select(.process_kprobe != null) | .process_kprobe | {policy: .policy_name, action, function: .function_name, ns: .process.pod.namespace, pod: .process.pod.name, binary: .process.binary}' | sort | uniq -c
CMD
tg_events=$(jq -c 'select(.process_kprobe != null and .process_kprobe.policy_name == "p18-12-canary-kill")' "$WORK/tetragon-events.jsonl" 2>/dev/null | wc -l | tr -d ' ')
if [ "${tg_events:-0}" -lt 1 ]; then
  echo "# what the export log holds instead"
  jq -r 'keys[0]' "$WORK/tetragon-events.jsonl" 2>/dev/null | sort | uniq -c | head -6
  jq -c 'select(.process_kprobe != null) | .process_kprobe | {policy: .policy_name, fn: .function_name, action}' "$WORK/tetragon-events.jsonl" 2>/dev/null | sort | uniq -c | head -4
  kubectl exec -n p18-12-tetragon ds/tetragon -c tetragon -- tetra tracingpolicy list 2>&1 | cut -c1-200
fi
check "Tetragon recorded the Sigkill" test "${tg_events:-0}" -ge 1
wait_alert "P1812 Canary credentials read" victim "$tg0" >/dev/null
falco_pull
run <<CMD
jq -r 'select(.rule == "P1812 Canary credentials read") | [.output_fields["k8s.ns.name"], .output_fields["k8s.pod.name"], .priority] | @tsv' "$WORK/falco-all.jsonl" | sort | uniq -c
CMD
check "Falco alerted on the guarded read as well" test "$(jq -r 'select(.rule == "P1812 Canary credentials read" and .output_fields["k8s.pod.name"] == "victim")' "$WORK/falco-all.jsonl" | wc -l | tr -d ' ')" -ge 1
fi

echo '## part 6: automatic isolation, and what it costs when the alert is wrong'
echo '## step 27: a legitimate Pod, in a namespace whose Talon rule isolates on any shell'
wget_check() { kubectl exec -n p18-12-naive legit -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/ >/dev/null 2>&1; echo $?; }
run <<'CMD'
kubectl exec -n p18-12-naive legit -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/; echo exit=$?
CMD
echo '# a person runs one maintenance command through a shell: a true shell alert, and no attack'
tf0=$(now)
run <<'CMD'
kubectl exec -n p18-12-naive legit -- sh -c 'echo maintenance'
CMD
t_fp_alert=$(wait_alert "P1812 Shell spawned in app container" legit "$tf0")
secs=$(np_wait p18-12-naive legit 40)
check "Talon isolated the legitimate Pod on a harmless shell (the false positive)" test -n "$secs"
fp_exit=0
for i in $(seq 1 15); do fp_exit=$(wget_check); [ "$fp_exit" != 0 ] && break; sleep 1; done
run <<'CMD'
kubectl exec -n p18-12-naive legit -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/; echo exit=$?
CMD
check "the legitimate Pod lost its egress" test "$fp_exit" != 0
if [ -n "$t_fp_alert" ] && [ -n "$secs" ]; then echo "from the command to the outage: about $(delta "$tf0" "$(now)") s including the checks"; fi
run <<'CMD'
kubectl get networkpolicy legit -n p18-12-naive -o json | jq '{name: .metadata.name, podSelector: .spec.podSelector, egress: .spec.egress}'
CMD
echo '# the same shell in the app namespace only produced a dry-run line, so the Pod there still has its egress'
run <<'CMD'
kubectl logs -n p18-12-response deploy/falco-talon --tail=80 | grep -iE 'dry|would' | tail -3 | cut -c1-260
CMD
run <<'CMD'
kubectl delete networkpolicy legit -n p18-12-naive
CMD
fp_exit2=1
for i in $(seq 1 15); do fp_exit2=$(wget_check); [ "$fp_exit2" = 0 ] && break; sleep 1; done
check "deleting the policy restores the legitimate Pod" test "$fp_exit2" = 0

echo '## part 7: the security alert map'
echo '## step 28: what paged, what was logged, what was dropped, from this run'
falco_pull
kubectl exec -n p18-12-response pager -- cat /tmp/pages.log > "$WORK/pages.log" 2>/dev/null
echo "pages received by the pager stand-in: $(wc -l < "$WORK/pages.log" | tr -d ' ')"
printf '%-11s %-40s %-10s %-8s %s\n' priority rule "in Falco" "paged" route
amap() { # amap PRIORITY RULE
  local nlog npage route
  nlog=$(jq -r --arg r "$2" 'select(.rule == $r) | .rule' "$WORK/falco-all.jsonl" | wc -l | tr -d ' ')
  # the name must not continue with a comma: the control rule "P1812 Mining pool connection, blocking connect only" starts with the pool rule's name
  npage=$(grep -cE -- "$2([^,]|\$)" "$WORK/pages.log" 2>/dev/null)
  if [ "${npage:-0}" -gt 0 ]; then route="page"; elif [ "$nlog" -gt 0 ]; then route="log"; else route="dropped"; fi
  printf '%-11s %-40s %-10s %-8s %s\n' "$1" "$2" "$nlog" "${npage:-0}" "$route"
  AMAP_ROUTE[$2]=$route
}
declare -A AMAP_ROUTE
amap CRITICAL "P1812 Cryptominer process started"
amap CRITICAL "P1812 Mining pool connection"
amap CRITICAL "P1812 Canary credentials read"
amap WARNING  "P1812 Shell spawned in app container"
amap WARNING  "P1812 Service account token read"
amap INFO     "P1812 Process started in app container"
echo
echo 'alerts from the default ruleset, which nothing here pages on:'
run <<CMD
jq -r 'select(.rule | startswith("P1812") | not) | [.priority, .rule] | @tsv' "$WORK/falco-all.jsonl" | sort | uniq -c | sort -nr | head -6
CMD
check "a Critical rule paged" test "${AMAP_ROUTE[P1812 Canary credentials read]}" = page
check "a Warning rule was logged and did not page" test "${AMAP_ROUTE[P1812 Shell spawned in app container]}" = log
check "the Informational rule was dropped before any alert" test "${AMAP_ROUTE[P1812 Process started in app container]}" = dropped
echo "alerts at the start, before any action: $NOISE_BEFORE; total now: $(wc -l < "$WORK/falco-all.jsonl" | tr -d ' ')"

echo '## part 8: the game day'
echo '## step 28a: the quarantine policy on its own, with no other policy on the Pod'
echo '# The drill below runs after Falco Talon has cut the same Pod'"'"'s egress, so its check cannot tell the two policies apart. Here Talon'"'"'s policy is gone first, and the egress probe goes to a port that no Talon rule matches (the pager, 8080), so a pool port is never touched and Talon cannot cut the Pod again.'
cat > "$WORK/quarantine.yaml" <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: p18-12-quarantine
  namespace: p18-12-app
spec:
  podSelector:
    matchLabels:
      quarantine: "true"
  policyTypes: ["Ingress", "Egress"]
YAML
PAGERIP=$(kubectl get svc pager -n p18-12-response -o jsonpath='{.spec.clusterIP}')
q_probe() { kubectl exec -n p18-12-app web -- nc -w 2 "$PAGERIP" 8080 </dev/null >/dev/null 2>&1; echo $?; }
# A listener in web on PORT, then a connection to it from legit, in another namespace.
q_in_probe() { # q_in_probe PORT: prints the exit status of the connecting side
  local lp rc
  kubectl exec -n p18-12-app web -- timeout 8 nc -l -p "$1" >/dev/null 2>&1 &
  lp=$!
  sleep 2
  kubectl exec -n p18-12-naive legit -- nc -w 2 "$WEBIP" "$1" </dev/null >/dev/null 2>&1; rc=$?
  kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
  echo "$rc"
}
WEBIP=$(kubectl get pod web -n p18-12-app -o jsonpath='{.status.podIP}')
run <<'CMD'
kubectl delete networkpolicy --all -n p18-12-app; kubectl get networkpolicy -n p18-12-app
CMD
q_pols0=$(kubectl get networkpolicy -n p18-12-app --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
q_e0=$(q_probe); q_i0=$(q_in_probe 9101)
echo "no policy: egress to the pager exit=$q_e0; a connection into web from another namespace exit=$q_i0"
run <<CMD
kubectl apply -f "$WORK/quarantine.yaml"
CMD
q_e1=$(q_probe)
echo "policy applied, Pod not labelled: egress exit=$q_e1"
run <<'CMD'
kubectl label pod web -n p18-12-app quarantine=true
CMD
q_e2=0
for i in $(seq 1 15); do q_e2=$(q_probe); [ "$q_e2" != 0 ] && break; sleep 1; done
q_i2=$(q_in_probe 9102)
echo "Pod labelled: egress exit=$q_e2; a connection into web from another namespace exit=$q_i2"
echo '# the only policy in the namespace is the quarantine policy'
q_pols=$(kubectl get networkpolicy -n p18-12-app --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
run <<'CMD'
kubectl get networkpolicy -n p18-12-app --no-headers | awk '{print $1}'
CMD
run <<'CMD'
kubectl label pod web -n p18-12-app quarantine-
CMD
q_e3=1
for i in $(seq 1 15); do q_e3=$(q_probe); [ "$q_e3" = 0 ] && break; sleep 1; done
q_i3=$(q_in_probe 9103)
echo "label removed: egress exit=$q_e3; a connection into web from another namespace exit=$q_i3"
check "no policy is left in the namespace before the first probe" test -z "$q_pols0"
check "with no policy on it, web reaches the pager and accepts a connection" test "$q_e0" = 0 -a "$q_i0" = 0
check "the quarantine policy changes nothing until the Pod carries the label" test "$q_e1" = 0
check "the label alone cuts web's egress, with no other policy on the Pod" test "$q_e2" != 0
check "the label alone cuts web's ingress, with no other policy on the Pod" test "$q_i2" != 0
check "Talon did not add a policy of its own: the quarantine policy is the only one" test "$q_pols" = "p18-12-quarantine "
check "removing the label restores both directions" test "$q_e3" = 0 -a "$q_i3" = 0

echo '## step 29: the drill, with the responder following the 05.08 runbook'
declare -A MARK
mark() { MARK[$1]=$(now); }
EV="$WORK/evidence"; mkdir -p "$EV"
kubectl delete networkpolicy --all -n p18-12-app >/dev/null 2>&1
pager_since() { # pager_since RULE T0: the first page for RULE at or after T0 (whole seconds)
  kubectl exec -n p18-12-response pager -- cat /tmp/pages.log 2>/dev/null | awk -v r="$1" -v t="${2%.*}" 'index($0, r) && $1 >= t { print $1; exit }'
}
echo '# the attacker has a foothold in web: discovery, the token, then a miner'
mark attack
run <<CMD
$W sh -c 'id -u; ls /opt/canary > /dev/null'
CMD
run <<CMD
$W cat /var/run/secrets/kubernetes.io/serviceaccount/token | wc -c
CMD
run <<CMD
$W sh -c 'cp /bin/busybox /tmp/xmrig && /tmp/xmrig --url stratum+tcp://pool.example.invalid:3333'; echo exit=\$?
CMD
t_alert=$(wait_alert "P1812 Cryptominer process started" web "${MARK[attack]}")
[ -n "$t_alert" ] && MARK[alert]=$t_alert
pg=
for i in $(seq 1 30); do pg=$(pager_since "P1812 Cryptominer process started" "${MARK[attack]}"); [ -n "$pg" ] && break; sleep 1; done
[ -n "$pg" ] && { MARK[page]=$(now); echo "the pager stand-in received the page (its clock: $pg)"; }
np_wait p18-12-app web 40 >/dev/null && mark talon
echo '# the responder acknowledges and works the runbook: isolate'
mark ack
run <<'CMD'
kubectl get networkpolicy -n p18-12-app --no-headers | awk '{print $1}'
CMD
run <<CMD
kubectl apply -f "$WORK/quarantine.yaml"
CMD
run <<CMD
kubectl label pod web -n p18-12-app quarantine=true
CMD
q_exit=0
for i in $(seq 1 15); do
  kubectl exec -n p18-12-app web -- nc -w 2 pool.p18-12-response.svc.cluster.local 3333 </dev/null >/dev/null 2>&1; q_exit=$?
  [ "$q_exit" != 0 ] && break; sleep 1
done
mark contained
echo "the pool is unreachable from web: nc exit=$q_exit"
check "the quarantined Pod cannot reach the pool" test "$q_exit" != 0
echo '# capture before deleting: the Pod object, its log, its events, and what the debug container sees'
cat > "$WORK/debug-custom.json" <<'JSON'
{ "securityContext": { "runAsUser": 10001, "runAsGroup": 10001 } }
JSON
run <<CMD
kubectl get pod web -n p18-12-app -o yaml > "$EV/pod.yaml"; kubectl logs web -n p18-12-app > "$EV/container.log" 2>&1; kubectl get events -n p18-12-app --sort-by=.lastTimestamp > "$EV/events.txt" 2>&1
CMD
# Attempt 1 is the command as the Quick Reference first gave it: attached with -i, standard output to a file.
run <<CMD
timeout 90 kubectl debug web -n p18-12-app -i -q -c forensics-attach --image="$BUSYBOX" --target=app --profile=restricted --custom="$WORK/debug-custom.json" -- sh -c 'ps; echo ---; netstat -tn; echo ---; ls -l /proc/1/root/tmp' > "$EV/debug-attached.txt" 2> "$EV/debug-attached.err"; echo "exit=\$? stdout=\$(wc -c < "$EV/debug-attached.txt" | tr -d ' ') bytes stderr=\$(wc -c < "$EV/debug-attached.err" | tr -d ' ') bytes"
CMD
# Attempt 2 does not attach. The container runs to the end and its log is read afterwards.
run <<CMD
kubectl debug web -n p18-12-app -q -c forensics --image="$BUSYBOX" --target=app --profile=restricted --custom="$WORK/debug-custom.json" -- sh -c 'ps; echo ---; netstat -tn; echo ---; ls -l /proc/1/root/tmp'
CMD
d_state=
d_t0=$(now)
for i in $(seq 1 30); do
  d_state=$(kubectl get pod web -n p18-12-app -o jsonpath='{.status.ephemeralContainerStatuses[?(@.name=="forensics")].state.terminated.reason}' 2>/dev/null)
  [ -n "$d_state" ] && break; sleep 2
done
echo "debug container state: ${d_state:-not terminated} (after $(delta "$d_t0" "$(now)") s)"
run <<CMD
kubectl logs web -n p18-12-app -c forensics > "$EV/debug.txt" 2>&1; wc -c < "$EV/debug.txt" | awk '{print \$1, "bytes"}'
CMD
check "the debug capture is not empty" test -s "$EV/debug.txt"
run <<CMD
cut -c1-120 "$EV/debug.txt" | head -24
CMD
run <<CMD
kubectl cp -n p18-12-app -c app web:/tmp/xmrig "$EV/xmrig" 2>&1 | tail -2; ls -l "$EV/xmrig" | awk '{print \$5, "bytes"}'
CMD
echo '# hash everything at capture time, then verify the hashes'
run <<CMD
(cd "$EV" && sha256sum pod.yaml container.log events.txt debug.txt xmrig > SHA256SUMS && cat SHA256SUMS | awk '{print substr(\$1,1,16) "...", \$2}' && sha256sum -c SHA256SUMS)
CMD
mark evidence
echo '# triage by hash: the dropped file against the image'"'"'s own busybox'
run <<CMD
echo "dropped file: \$(sha256sum "$EV/xmrig" | awk '{print substr(\$1,1,16)}')..."
echo "image busybox: \$(kubectl exec -n p18-12-naive legit -- sha256sum /bin/busybox | awk '{print substr(\$1,1,16)}')..."
CMD
check "the evidence hashes verify" sh -c "cd '$EV' && sha256sum -c SHA256SUMS"
echo '# the cordon step is not run: a node of this cluster is the only node'
echo '# recover: delete the Pod, remove both policies, start a clean Pod from the same manifest'
run <<CMD
kubectl delete pod web -n p18-12-app --wait=true --timeout=90s
CMD
run <<CMD
kubectl delete networkpolicy p18-12-quarantine web -n p18-12-app --ignore-not-found
CMD
run <<CMD
kubectl apply -f "$WORK/lab.yaml" 2>&1 | grep 'pod/web'
CMD
run <<CMD
kubectl wait --for=condition=Ready pod/web -n p18-12-app --timeout=180s
CMD
r_exit=1
for i in $(seq 1 20); do
  kubectl exec -n p18-12-app web -- sh -c 'echo ok | nc -w 2 pool.p18-12-response.svc.cluster.local 3333' >/dev/null 2>&1; r_exit=$?
  [ "$r_exit" = 0 ] && break; sleep 1
done
mark recovered
check "the replacement Pod reaches the pool again" test "$r_exit" = 0

echo '## step 30: the timeline'
off() { delta "${MARK[attack]}" "${MARK[$1]}"; }
printf '%-26s %-9s %s\n' event "t+ (s)" "NIST CSF 2.0 function"
printf '%-26s %-9s %s\n' "attack starts"              0.0              "-"
[ -n "${MARK[alert]}" ]   && printf '%-26s %-9s %s\n' "Falco alert (Critical)"      "$(off alert)"     "Detect"
[ -n "${MARK[page]}" ]    && printf '%-26s %-9s %s\n' "pager stand-in paged"        "$(off page)"      "Detect"
[ -n "${MARK[talon]}" ]   && printf '%-26s %-9s %s\n' "Talon cut the egress"        "$(off talon)"     "Respond (automated)"
printf '%-26s %-9s %s\n' "responder acknowledges"     "$(off ack)"      "Respond"
printf '%-26s %-9s %s\n' "quarantine verified"        "$(off contained)" "Respond (contain)"
printf '%-26s %-9s %s\n' "evidence hashed"            "$(off evidence)" "Respond (collect)"
printf '%-26s %-9s %s\n' "replacement Pod serving"    "$(off recovered)" "Recover"
echo
if [ -n "${MARK[alert]}" ]; then
  echo "MTTD  (attack start to alert):               $(off alert) s"
  echo "MTTR  (alert to contained, this drill):      $(delta "${MARK[alert]}" "${MARK[contained]}") s"
  echo "alert to recovered:                          $(delta "${MARK[alert]}" "${MARK[recovered]}") s"
fi
echo 'one sample from a scripted responder; a person adds time to read the page and decide'
check "the drill measured a detection time" test -n "${MARK[alert]}"

echo '## step 31: clean up'
run <<'CMD'
helm uninstall falco -n p18-12-falco --wait --timeout 3m
CMD
run <<'CMD'
helm uninstall falco-talon -n p18-12-response --wait --timeout 3m
CMD
run <<'CMD'
helm uninstall tetragon -n p18-12-tetragon --wait --timeout 3m
CMD
run <<'CMD'
kubectl delete crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io podinfo.cilium.io --ignore-not-found
CMD
run <<'CMD'
kubectl delete namespace p18-12-falco p18-12-tetragon p18-12-response p18-12-app p18-12-guarded p18-12-naive --wait=false
CMD
have_falco=0; have_talon=0; have_tetragon=0
for i in $(seq 1 36); do
  left=$(kubectl get namespace $LAB_NS --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$left" = 0 ] && break; sleep 5
done
echo "lab namespaces left after $((i * 5)) seconds: $left"
run <<'CMD'
kind get clusters
kubectl get clusterrole,clusterrolebinding -o name | grep -ciE 'falco|tetragon'
CMD
fi

echo
echo "## summary: $pass checks passed, $fail failed"
[ "$fail" = 0 ]
exit $?
