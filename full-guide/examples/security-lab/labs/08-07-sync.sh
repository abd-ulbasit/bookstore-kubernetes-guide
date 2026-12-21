#!/usr/bin/env bash
# Chapter 08.07, synchronous against asynchronous replication, measured.
# Tier A (kind). Recorded as steps 13b to 13k of the chapter's transcript.
#
# The script runs against the kind cluster it is given (the current kubectl
# context must start with kind-). It makes no cluster of its own, and nothing
# in it reaches a cloud. It needs Linux x86_64, a local Docker engine, and
# kubectl, jq, openssl, curl, sha256sum and awk on PATH. Lab clusters are
# disposable: the local harness's kind config sets etcd's unsafe-no-fsync (the
# runner's config does not), which you must not copy to a cluster you care
# about. kubectl, kind and helm come pinned from lab-on-runner.yml (kubectl
# v1.37.2, kind v0.33.0, helm v3.22.1); jq and curl come from the runner image,
# and step 13b prints their versions.
#
# It installs CloudNativePG v1.31.0 from its release manifest (checked against
# a published SHA-256, image pinned by digest), then makes one three-instance
# PostgreSQL 16 Cluster, db, and runs the same measurements three times, by
# changing only the Cluster's spec.postgresql.synchronous stanza:
#   1. commit latency: three runs of 400 single-row inserts timed by psql in
#      the primary, on the first primary and again on the second one;
#   2. the standbys gone and the primary left alone (the replicas are fenced),
#      to see whether writes stall or go on;
#   3. the primary deleted while both standbys are cut off from it (a
#      NetworkPolicy blocks replication, a deliberate fault), to count the
#      inserts the client was told succeeded and the new primary does not have.
# The settings are asynchronous (the default), quorum-based synchronous with
# dataDurability required, and the same with preferred.
#
# It creates the namespaces cnpg-system (the project's own name) and
# p08-07-sync, both labelled restricted, and deletes them, the operator and
# its CRDs, and its temporary directory on exit.
set +e

NS=p08-07-sync
# Pinned: the release manifest and its GitHub-recorded digest; the operator
# image index digest (cloudnative-pg:1.31.0) and the PostgreSQL 16.16 image
# index digest, both as 08-07.sh pins them.
CNPG=1.31.0 CNPG_SHA=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520
OP_DIGEST=sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e
PG16=ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364

# Read commands from stdin. A command ends at the first line where the text so
# far is complete shell. Each is printed as "$ command", run in this shell, and
# followed by its output, with IPv4 addresses masked (127.0.0.1, 0.0.0.0 stay).
run() {
  local line acc="" out="$work/.out"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$acc" ] && [ -z "$line" ] && continue
    acc=${acc:+$acc$'\n'}$line
    case $line in *\\) continue ;; esac
    bash -n <<<"$acc" 2>/dev/null || continue
    printf '$ %s\n' "$acc"
    eval "$acc" </dev/null >"$out" 2>&1
    sed -E 's/\b(127\.0\.0\.1|0\.0\.0\.0)\b/@@\1/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<ip>/g; s/@@//g' "$out"
    acc=""
  done
  echo
}
# wait_for 'command' N [SECONDS]: poll the command every SECONDS (default 5), N times.
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep "${3:-5}"; done; return 1; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
fail() { echo "refusing to continue: $1" >&2; exit 2; }
cl() { kubectl -n "$NS" get cluster db -o jsonpath="$1"; }
primary() { cl '{.status.currentPrimary}'; }
replicas() { kubectl -n "$NS" get pods -l cnpg.io/cluster=db,cnpg.io/instanceRole=replica -o jsonpath='{.items[*].metadata.name}'; }
# must N: wait until the Cluster has N ready instances and says it is healthy, or print what is stuck and stop.
must() {
  wait_for "[ \"\$(cl '{.status.readyInstances}')\" = $1 ] && [ \"\$(cl '{.status.phase}')\" = 'Cluster in healthy state' ]" 120 && return 0
  echo "## diagnostics: the Cluster did not become healthy"
  kubectl -n "$NS" get cluster,pods 2>&1 | cut -c1-160
  kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -n 12 | cut -c1-240
  exit 3
}
# sql SQL: run SQL as the postgres superuser in the primary, database app.
sql() { kubectl -n "$NS" exec "$(primary)" -c postgres -- psql -d app -tAqc "$1" 2>&1; }
ns() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}\n' "$1" | kubectl apply -f - >/dev/null
}
# writer NAME: a restricted client Pod that inserts one keyed row every 0.2 s through db-rw and logs each attempt.
writer() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: lab-client}}
spec:
  restartPolicy: Never
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $PG16
      command: ["bash", "/scripts/writer.sh"]
      env:
        - {name: HOME, value: /tmp}
        - {name: PGHOST, value: db-rw}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "10"}
        - {name: SRC, value: $1}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: scripts, mountPath: /scripts}]
  volumes: [{name: tmp, emptyDir: {}}, {name: scripts, configMap: {name: client-scripts}}]
YAML
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout=180s >/dev/null 2>&1
}
# wsum POD START END: what the writer saw in a window of epoch seconds. A log line is "start ok key end" or "start fail message"; an acknowledged insert counts at its end time, a failed one at its start time, so an insert that was stuck and then finished is counted when it finished.
wsum() {
  kubectl -n "$NS" logs "$1" 2>/dev/null | awk -v a="$2" -v b="$3" -v p="$1" '
    $2=="ok" { t=$4; g=(pa ? t-pa : 0); pa=t }
    $2!="ok" { t=$1; g=0 }
    t>=a && t<=b { n++
      if ($2=="ok") { k++; d=$4-$1; if (d>mx) mx=d; if (g>gap) gap=g }
      else { f++; if (!msg) { msg=substr($0,index($0,$3)); gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/,"<ip>",msg) } } }
    END { printf "%s: %d attempts finished, %d acknowledged, %d failed; longest single insert %.1f s; longest gap between acknowledgements %.1f s\n", p, n, k, f, mx, gap
          if (f) printf "  first failure: %s\n", substr(msg,1,110) }'
}
# acked POD / present SRC: the keys the writer was told succeeded, and the keys the primary holds now.
acked() { kubectl -n "$NS" logs "$1" 2>/dev/null | awk '$2=="ok"{print $3}' | LC_ALL=C sort; }
present() { sql "SELECT k FROM ticks WHERE k LIKE '$1-%'" | LC_ALL=C sort; }
# lost LABEL POD: acknowledged keys the new primary does not have.
lost() {
  acked "$2" >"$work/acked.$1"; present "$2" >"$work/present.$1"
  local a p m u
  a=$(wc -l <"$work/acked.$1"); p=$(wc -l <"$work/present.$1")
  m=$(LC_ALL=C comm -23 "$work/acked.$1" "$work/present.$1" | wc -l)
  u=$(LC_ALL=C comm -13 "$work/acked.$1" "$work/present.$1" | wc -l)
  echo "acknowledged inserts: $a; rows the new primary holds: $p; acknowledged but missing: $m; present but never acknowledged: $u"
  echo "$1: $a acknowledged, $m acknowledged but missing" >>"$work/summary.loss"
}
# lat LABEL: on the current primary, a warm-up of 100 single-row inserts in autocommit (discarded), then three runs of 400, each timed by psql inside the primary.
lat() {
  local batch k=0
  : >"$work/lat.$1"
  echo "on $(primary):" | tee -a "$work/lat.$1"
  for batch in 100 400 400 400; do
    { echo '\timing on'; for i in $(seq 1 "$batch"); do echo "insert into lat (v) values ($i);"; done; } |
      kubectl -n "$NS" exec -i "$(primary)" -c postgres -- psql -d app -qtA 2>&1 | awk '/^Time:/{print $2}' | sort -n >"$work/lat.raw"
    [ "$batch" = 400 ] || continue
    k=$((k+1))
    awk -v k="$k" '{a[NR]=$1} END{printf "  run %d, %d inserts: median %.2f ms, p95 %.2f ms, max %.2f ms\n", k, NR, a[int(NR*0.5)+1], a[int(NR*0.95)], a[NR]}' "$work/lat.raw" | tee -a "$work/lat.$1"
  done
}
# fence N...: stop PostgreSQL in the named instances (Pods stay), unfence: lift it.
fence() { local j; j=$(printf '"%s",' "$@"); kubectl -n "$NS" annotate cluster db "cnpg.io/fencedInstances=[${j%,}]" --overwrite >/dev/null 2>&1; }
unfence() { kubectl -n "$NS" annotate cluster db cnpg.io/fencedInstances- >/dev/null 2>&1; }
# cut_repl / heal: replace the allow-database-traffic policy by one that refuses new connections to port 5432 from the database Pods (replication), or put the first back.
cut_repl() {
  kubectl apply -f cut.yaml >/dev/null
  local i
  for i in $(seq 1 40); do
    sql "SELECT pg_terminate_backend(pid) FROM pg_stat_replication" >/dev/null
    sleep 1
    [ "$(sql 'SELECT count(*) FROM pg_stat_replication')" = 0 ] && [ "$(sql 'SELECT count(*) FROM pg_stat_replication')" = 0 ] && return 0
  done
  return 1
}
heal() { kubectl apply -f netpol.yaml >/dev/null; }
# standbys_gone LABEL SECONDS N: with the writer g-LABEL running, fence N replicas for SECONDS (polling the primary once a second), lift the fence, and say what the writer saw.
standbys_gone() {
  local L=$1 D=$2 N=$3 R F0 F1 F2 B A W w CH n i S
  writer "g-$L-$N"; sleep 5
  R=$(replicas | tr ' ' '\n' | awk -v n="$N" 'NR<=n' | tr '\n' ' ')
  [ -n "$R" ] || { echo "## diagnostics: no replica listed"; kubectl -n "$NS" get pods -L cnpg.io/instanceRole 2>&1 | cut -c1-120; exit 3; }
  B=$(sql 'show synchronous_standby_names')
  # shellcheck disable=SC2086
  fence $R
  wait_for "[ \"\$(sql 'SELECT count(*) FROM pg_stat_replication')\" = $((2 - N)) ]" 60 1
  F0=$(now); W=0; CH=
  for i in $(seq 1 "$D"); do
    n=$(sql 'show synchronous_standby_names'); w=$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")
    [ -z "$CH" ] && [ "$n" != "$B" ] && CH=$(since "$F0")
    case $w in ''|*[!0-9]*) ;; *) [ "$w" -gt "$W" ] && W=$w ;; esac
    sleep 1
  done
  A=$(sql 'show synchronous_standby_names')
  echo "fenced: ${R% }"
  echo "synchronous_standby_names before: '$B'; after $D s: '$A'; changed after: ${CH:-never} s"
  echo "most backends waiting on SyncRep at once: $W"
  F1=$(now); unfence
  wait_for '[ "$(sql "SELECT count(*) FROM pg_stat_replication")" = 2 ]' 90 1
  echo "both standbys were streaming again $(since "$F1") s after the fence was lifted"
  sleep 3
  F2=$(now)
  S=$(wsum "g-$L-$N" "$F0" "$F2")
  echo "$S"
  must 3
  echo "$L, $N standby(ies) fenced for $D s: $(echo "$S" | head -n 1 | sed 's/^[^:]*: //')" >>"$work/summary.gone"
  kubectl -n "$NS" delete pod "g-$L-$N" --grace-period=1 --wait=false >/dev/null
}
# failover_cut LABEL: the standbys are cut off from the primary, the writer c-LABEL runs for 8 s, then the primary Pod is deleted.
failover_cut() {
  local L=$1 OLD C0 N0 T0 r rl
  writer "c-$L"; sleep 5
  C0=$(now)
  cut_repl || { echo "the standbys were still streaming after the cut"; exit 3; }
  sleep 8
  OLD=$(primary)
  echo "backends waiting on SyncRep: $(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")"
  echo "primary $OLD is at $(sql 'select pg_current_wal_lsn()'), timeline $(cl '{.status.timelineID}')"
  for r in $(replicas); do
    rl=$(kubectl -n "$NS" exec "$r" -c postgres -- psql -d app -tAqc 'select pg_last_wal_receive_lsn()' 2>&1)
    echo "$r has received WAL up to $rl, $(sql "select pg_wal_lsn_diff(pg_current_wal_lsn(), '$rl')") bytes behind the primary"
  done
  T0=$(now)
  kubectl -n "$NS" delete pod "$OLD" --grace-period=1 --wait=false >/dev/null
  wait_for '[ "$(primary)" != "'"$OLD"'" ]' 120 1
  N0=$(now)
  echo "a new primary ($(primary)) was named $(since "$T0") s after the delete; timeline $(cl '{.status.timelineID}')"
  heal
  must 3
  echo "the Cluster was healthy with three instances $(since "$T0") s after the delete"
  sleep 5
  echo "from the cut to the new primary's name:"
  wsum "c-$L" "$C0" "$N0"
  lost "$L" "c-$L"
  kubectl -n "$NS" delete pod "c-$L" --grace-period=1 --wait=false >/dev/null
}

for t in docker kubectl jq openssl curl sha256sum awk; do
  command -v "$t" >/dev/null 2>&1 || { echo "refusing to run: $t is not on PATH" >&2; exit 2; }
done
[ "$(uname -sm)" = "Linux x86_64" ] || { echo "refusing to run: needs Linux x86_64" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
# Refuse before anything is made and before the cleanup trap exists, so a refusal never deletes what it found.
# Each name is tested on its own (one of them existing is enough to refuse), and so is an installed
# CloudNativePG: its CRDs would be deleted by the cleanup. An unreachable API refuses too.
kubectl get ns kube-system >/dev/null 2>&1 || { echo "refusing to run: the API server of $ctx does not answer" >&2; exit 2; }
for n in cnpg-system "$NS"; do
  kubectl get ns "$n" >/dev/null 2>&1 && { echo "refusing to run: namespace $n already exists in $ctx" >&2; exit 2; }
done
kubectl get crd clusters.postgresql.cnpg.io >/dev/null 2>&1 && { echo "refusing to run: CloudNativePG CRDs already exist in $ctx" >&2; exit 2; }
NODE=${ctx#kind-}-control-plane
work=$(mktemp -d) && cd "$work" || exit 1
# From here on every kubectl call uses a kubeconfig that holds only the checked context, so the current context cannot change after the check.
( umask 077; kubectl config view --minify --flatten --context "$ctx" >"$work/kubeconfig" ) && [ -s "$work/kubeconfig" ] || { echo "refusing to run: could not pin the context $ctx" >&2; exit 2; }
export KUBECONFIG=$work/kubeconfig
BIN=$work/bin DL=$work/dl
mkdir -p "$BIN" "$DL" op
cleanup() {
  kill "$SAMPLER" 2>/dev/null
  kubectl delete ns "$NS" --wait=true --timeout=180s >/dev/null 2>&1
  kubectl kustomize "$work/op" 2>/dev/null | kubectl delete -f - --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete ns cnpg-system --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
# Sample the memory of the node container every 10 seconds, to report the peak.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); print v}' >>"$work/mem.log"; sleep 10; done ) >/dev/null 2>&1 &
SAMPLER=$!

echo '## step 13b: the operator manifest, checked against SHA-256, and installed with its image pinned by digest'
run <<'CMD'
kubectl version --client | head -1
jq --version
curl --version | head -1 | cut -d' ' -f1-2
curl -fsSL --retry 3 -o "$DL/cnpg.yaml" "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG.yaml" && echo "downloaded cnpg-$CNPG.yaml"
echo "$CNPG_SHA  $DL/cnpg.yaml" | sha256sum -c - | sed "s|$DL/||"
curl -fsSL "https://api.github.com/repos/cloudnative-pg/cloudnative-pg/releases/tags/v$CNPG" | jq -r '.assets[] | select(.name == "cnpg-'"$CNPG"'.yaml") | "GitHub records " + .digest'
CMD
# The checks above print, and this shell (set +e) would carry on: stop here
# unless the pin matches the file, and unless GitHub, when it answers, records
# the same digest.
echo "$CNPG_SHA  $DL/cnpg.yaml" | sha256sum -c - >/dev/null 2>&1 || { rm -f "$DL/cnpg.yaml"; fail "the operator manifest does not match its pinned SHA-256"; }
GOT=$(curl -fsSL "https://api.github.com/repos/cloudnative-pg/cloudnative-pg/releases/tags/v$CNPG" 2>/dev/null | jq -r '.assets[] | select(.name == "cnpg-'"$CNPG"'.yaml") | .digest' 2>/dev/null)
if [ -n "$GOT" ] && [ "$GOT" != "sha256:$CNPG_SHA" ]; then rm -f "$DL/cnpg.yaml"; fail "GitHub records $GOT for the operator manifest, not the pin"; fi
export CNPG CNPG_SHA DL
ns cnpg-system
sed "s|ghcr.io/cloudnative-pg/cloudnative-pg:$CNPG|ghcr.io/cloudnative-pg/cloudnative-pg:$CNPG@$OP_DIGEST|" "$DL/cnpg.yaml" >op/cnpg.yaml
# The manifest carries its own Namespace object, which would reset the labels set above: drop it.
cat >op/kustomization.yaml <<YAML
resources: [cnpg.yaml]
patches:
  - target: {kind: Namespace, name: cnpg-system}
    patch: |-
      \$patch: delete
      apiVersion: v1
      kind: Namespace
      metadata: {name: cnpg-system}
YAML
run <<'CMD'
kubectl kustomize op | kubectl apply --server-side -f - | grep -E 'deployment|webhook'
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
kubectl -n cnpg-system get pod -l app.kubernetes.io/name=cloudnative-pg -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}' | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
kubectl get ns cnpg-system -L pod-security.kubernetes.io/enforce
CMD

echo '## step 13c: a three-instance Cluster, asynchronous because nothing else was asked, and its commit latency'
ns "$NS"
API=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
# Client Pods use a ServiceAccount of their own that mounts no token, never the namespace's "default".
cat >lab-client.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: $NS}
automountServiceAccountToken: false
YAML
kubectl apply -f lab-client.yaml >/dev/null
kubectl -n "$NS" create secret generic db-app-credentials --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$(openssl rand -hex 16)" >/dev/null
# Default deny, then what the database needs. allow-database-traffic is the policy that cut.yaml replaces to cut replication.
cat >netpol-base.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
YAML
EGRESS="  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: $API/32}}]
      ports: [{port: 6443, protocol: TCP}]
    - to: [{podSelector: {}}]"
{
  cat netpol-base.yaml
  cat <<YAML
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-database-traffic, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: cnpg-system}}}]
      ports: [{port: 8000, protocol: TCP}, {port: 5432, protocol: TCP}]
    - from: [{podSelector: {}}]
$EGRESS
YAML
} >netpol.yaml
# The cut: from the database Pods, only port 8000 (the instance manager's status) is allowed; replication on 5432 is not. Clients and the operator keep 5432.
{
  cat netpol-base.yaml
  cat <<YAML
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-database-traffic, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: cnpg-system}}}]
      ports: [{port: 8000, protocol: TCP}, {port: 5432, protocol: TCP}]
    - from: [{podSelector: {matchLabels: {cnpg.io/cluster: db}}}]
      ports: [{port: 8000, protocol: TCP}]
    - from: [{podSelector: {matchLabels: {app: lab-client}}}]
      ports: [{port: 5432, protocol: TCP}]
$EGRESS
YAML
} >cut.yaml
kubectl apply -f netpol.yaml >/dev/null
cat >writer.sh <<'EOF'
n=0
while :; do
  n=$((n+1)); t=$EPOCHREALTIME
  if out=$(psql -qtA -c "insert into ticks (k) values ('$SRC-$n') returning k" 2>&1); then echo "$t ok $out $EPOCHREALTIME"; else echo "$t fail $(printf %s "$out" | head -n 1 | cut -c1-200)"; fi
  sleep 0.2
done
EOF
kubectl -n "$NS" create configmap client-scripts --from-file=writer.sh >/dev/null 2>&1
cat >cluster.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db, namespace: $NS}
spec:
  instances: 3
  imageName: $PG16
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: db-app-credentials}}
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "50"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
YAML
run <<'CMD'
cat cluster.yaml
kubectl apply -f cluster.yaml
CMD
T0=$(now)
must 3
echo "the Cluster was healthy with three instances $(since "$T0") s after the apply"
sql "SET ROLE app; CREATE TABLE ticks (k text PRIMARY KEY, ts timestamptz DEFAULT clock_timestamp()); CREATE TABLE lat (id bigserial PRIMARY KEY, v int);" >/dev/null
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,ROLE:.metadata.labels.cnpg\\.io/instanceRole
kubectl -n "$NS" get pod "$(primary)" -o jsonpath='nonroot={.spec.securityContext.runAsNonRoot} readonly={.spec.containers[0].securityContext.readOnlyRootFilesystem} escalate={.spec.containers[0].securityContext.allowPrivilegeEscalation} automount={.spec.automountServiceAccountToken}{"\n"}'
cl '{.spec.postgresql.synchronous}{"\n"}'
sql "show synchronous_commit"
sql "show synchronous_standby_names" | sed "s/^$/(empty)/"
sql "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1"
CMD
echo "asynchronous, commit latency:"
run <<'CMD'
lat async
CMD

echo '## step 13d: asynchronous, both standbys gone and the primary left alone: the writer does not notice'
run <<'CMD'
standbys_gone async 8 2
CMD

echo '## step 13e: asynchronous, a fault (deliberate): replication cut for 8 s, then the primary deleted'
run <<'CMD'
cat cut.yaml | sed -n '/^  ingress:/,/^  egress:/p' | head -n 9
failover_cut async
CMD

echo '## step 13f: the same latency on the new primary, asynchronous and then quorum-based synchronous with dataDurability required (the default)'
run <<'CMD'
echo "after the failover of step 13e the primary is $(primary), not the pod of step 13c; asynchronous, commit latency again:"
lat async-after
kubectl -n "$NS" patch cluster db --type merge -p '{"spec":{"postgresql":{"synchronous":{"method":"any","number":1,"dataDurability":"required"}}}}'
CMD
wait_for '[ -n "$(sql "show synchronous_standby_names")" ]' 24
sleep 3
run <<'CMD'
cl '{.spec.postgresql.synchronous}{"\n"}'
sql "show synchronous_standby_names"
sql "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1"
lat required
CMD

echo '## step 13g: required, one standby gone, then both: the writer'"'"'s inserts stall while no standby is there'
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,ROLE:.metadata.labels.cnpg\\.io/instanceRole
standbys_gone required 8 1
standbys_gone required 8 2
CMD

echo '## step 13h: required, a fault (deliberate): replication cut for 8 s, then the primary deleted'
run <<'CMD'
failover_cut required
CMD

echo '## step 13i: dataDurability preferred, both standbys gone and the primary left alone'
run <<'CMD'
kubectl -n "$NS" patch cluster db --type merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"preferred"}}}}'
CMD
sleep 5
run <<'CMD'
cl '{.spec.postgresql.synchronous}{"\n"}'
sql "show synchronous_standby_names"
standbys_gone preferred 20 2
CMD

echo '## step 13j: the three settings side by side, and the footprint'
{
  echo "commit latency, three runs of 400 autocommit inserts each, three instances, one node:"
  for l in async async-after required; do echo " $l"; sed 's/^/  /' "$work/lat.$l"; done
  echo "standbys fenced (writer inserts every 0.2 s):"
  sed 's/^/  /' "$work/summary.gone"
  echo "primary deleted while the standbys were cut off:"
  sed 's/^/  /' "$work/summary.loss"
}
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
echo "peak of the node container over the run: $(sort -n "$work/mem.log" 2>/dev/null | tail -n 1 | awk '{printf "%.0f MiB", $1}')"
kubectl -n "$NS" get pods -l cnpg.io/cluster=db -o name | while read -r p; do echo "$p $(kubectl -n "$NS" exec "${p#pod/}" -c postgres -- cat /sys/fs/cgroup/memory.current 2>/dev/null | awk '{printf "%.0f MiB", $1/1048576}')"; done
kubectl -n cnpg-system get pods -o name
cat /proc/pressure/memory
CMD

echo '## step 13k: tear down what the lab created'
run <<'CMD'
kubectl delete ns "$NS" --wait=true
kubectl kustomize op | kubectl delete -f - --ignore-not-found --wait=true 2>&1 | grep -E 'deployment|namespace|^customresourcedefinition' | sed -E 's/ "?cnpg-.*//' | sort | uniq -c | head -n 5
CMD
