#!/usr/bin/env bash
# Chapter 10.05, managed databases from Kubernetes, the client side. Tier A (kind).
#
# A managed database (RDS, Cloud SQL, Azure Database) is a PostgreSQL server
# that you reach over the network with a password or a token, through a
# connection limit, over TLS. The provider's server cannot run here, and the
# script does not pretend to be one: it uses PostgreSQL 16 run by CloudNativePG
# 1.31.0 on a one-node kind cluster as the server, and shows what the client side
# of 10.05 claims, which does not depend on who runs the server: pool
# arithmetic against max_connections (Pods times pool size, then a PgBouncer
# Pooler), a rotated Secret with and without a reconnect, and sslmode=verify-full
# with the wrong CA, the right CA and the wrong host name. Nothing here shows
# provider behaviour; the chapter cites that from the provider's documentation.
#
# The script makes and deletes one one-node kind cluster, p10-05-db, uses a
# private KUBECONFIG that holds only that cluster, checks the context after
# creation, and reaches no cloud. It needs Linux x86_64, a local Docker engine,
# and kubectl, jq, openssl, curl, sha256sum and tar on PATH. It downloads kind
# v0.33.0 and the CloudNativePG 1.31.0 install manifest and checks each against
# a pinned SHA-256 before use. Lab clusters are disposable, so the kubeadm patch
# sets etcd's unsafe-no-fsync: do not copy that flag to a cluster you care
# about. The cluster keeps the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml.
#
# It creates the namespaces cnpg-system (the operator's own name; restricted)
# and p10-05-db (restricted), the kind cluster and temporary directories, and
# deletes them on exit. Every image is pinned by digest. Lab steps 6a to 6p
# match Hands-on sections 7 to 11 of the chapter; they are labels in this
# script and its transcript, not the chapter's numbered steps.
# kubectl, jq, openssl and curl are runner tools and are not pinned here; the
# transcript header records the kubectl version of the recording.
set +e

CLUSTER=p10-05-db NODE=p10-05-db-control-plane NS=p10-05-db
# kindest/node 1.37.0 as kind v0.33.0 publishes it (index digest).
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
KIND=v0.33.0 KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
CNPG=1.31.0 CNPG_SHA=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520
# Image index digests, the same pins as 08-07.sh, checked against the registries on 2026-12-21.
OP_DIGEST=sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e      # cloudnative-pg:1.31.0
PG16=ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
BOUNCER=ghcr.io/cloudnative-pg/pgbouncer:1.26.1@sha256:9f648625e11f67f5171f1edd31648c7d02a1a4a5e1b8adf7d4a9db30dce8c22b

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
cl() { kubectl -n "$NS" get cluster "${2:-db}" -o jsonpath="$1"; }
primary() { cl '{.status.currentPrimary}'; }
# must: the Cluster is healthy with one ready instance, or print what is stuck and stop the lab.
must() {
  wait_for "[ \"\$(cl '{.status.readyInstances}')\" = 1 ] && [ \"\$(cl '{.status.phase}')\" = 'Cluster in healthy state' ]" 120 && return 0
  echo "## diagnostics: the Cluster did not become healthy"
  kubectl -n "$NS" get cluster,pods 2>&1 | cut -c1-160
  kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -n 12 | cut -c1-240
  exit 3
}
# sql SQL: run SQL as the postgres superuser in the primary Pod, over the local socket, database app.
sql() { kubectl -n "$NS" exec "$(primary)" -c postgres -- psql -d app -tAqc "$1" 2>&1; }
ns() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}\n' "$1" | kubectl apply -f - >/dev/null
}
# rpod NAME MODE: a restricted client Pod that opens one connection every 2 seconds (MODE env or file), or holds one open (MODE held).
# env: the password is read from the Secret once, when the container starts. file: the script reads the mounted file at each connection.
rpod() {
  local pw='' script=loop.sh
  [ "$2" != file ] && pw='        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}'
  [ "$2" = held ] && script=held.sh
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {role: reader}}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 3
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $PG16
      command: ["bash", "/scripts/$script"]
      env:
        - {name: HOME, value: /tmp}
        - {name: MODE, value: $2}
        - {name: PGHOST, value: db-rw}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "5"}
$pw
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: scripts, mountPath: /scripts}, {name: creds, mountPath: /secrets, readOnly: true}]
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: scripts, configMap: {name: client-scripts}}
    - {name: creds, secret: {secretName: db-app-credentials, items: [{key: password, path: password}]}}
YAML
}
# view POD START: what a reader Pod saw from START (epoch seconds, the mark: a rotation or a kill) on.
view() {
  kubectl -n "$NS" logs "$1" 2>/dev/null | awk -v a="$2" -v p="$1" '
    $1 ~ /^[0-9]+$/ && $1>=a { n++; st = ($2=="FAIL") ? "FAIL" : "ok"
      if (st=="FAIL") { f++; if (!ff) ff=$1; lf=$1; m=substr($0,index($0,$3)); gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/,"<ip>",m); e[substr(m,1,150)]++ } last=st }
    END { printf "%s: %d attempts since the mark, %d failed", p, n, f
          if (f) printf "; first failure %d s and last failure %d s after the mark", ff-a, lf-a
          printf "; last attempt: %s\n", last; for (m in e) printf "  %d x %s\n", e[m], m }'
}

for t in docker kubectl jq openssl curl sha256sum tar; do
  command -v "$t" >/dev/null 2>&1 || { echo "refusing to run: $t is not on PATH" >&2; exit 2; }
done
[ "$(uname -sm)" = "Linux x86_64" ] || { echo "refusing to run: needs Linux x86_64" >&2; exit 2; }
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
# Refuse before anything is made and before the cleanup trap exists, so a refusal never deletes what it found.
if docker ps -a --format '{{.Names}}' | grep -qx "$NODE"; then
  echo "refusing to run: $NODE already exists" >&2; exit 2
fi
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
work=$(mktemp -d) && cd "$work" || exit 1
BIN=$work/bin DL=$work/dl
mkdir -p "$BIN" "$DL" op
export KUBECONFIG=$work/kubeconfig PATH="$BIN:$PATH"
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  kill "$SAMPLER" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT
# Sample the memory of the node container every 10 seconds, to report the peak.
( while :; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' 2>/dev/null | grep '^p10-05-' >>"$work/mem.log"; sleep 10; done ) >/dev/null 2>&1 &
SAMPLER=$!
T_START=$SECONDS

echo '## step 6a: pinned tools and manifests, checked against SHA-256'
# Fail closed: each file is checked silently right after its download, outside the
# displayed commands, and a mismatch removes it and stops the lab before it is used.
curl -fsSL --retry 3 -o "$DL/kind" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND/kind-linux-amd64"
echo "$KIND_SHA  $DL/kind" | sha256sum -c - >/dev/null 2>&1 || { rm -f "$DL/kind"; echo "refusing to continue: kind failed its SHA-256 check" >&2; exit 2; }
curl -fsSL --retry 3 -o "$DL/cnpg.yaml" "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG.yaml"
echo "$CNPG_SHA  $DL/cnpg.yaml" | sha256sum -c - >/dev/null 2>&1 || { rm -f "$DL/cnpg.yaml"; echo "refusing to continue: cnpg.yaml failed its SHA-256 check" >&2; exit 2; }
install -m 0755 "$DL/kind" "$BIN/kind"
export KIND_SHA CNPG_SHA
run <<'CMD'
(cd "$DL" && echo "$KIND_SHA  kind" | sha256sum -c -)
(cd "$DL" && echo "$CNPG_SHA  cnpg.yaml" | sha256sum -c -)
kubectl version --client | head -1
kind version
CMD

echo '## step 6b: a one-node kind cluster'
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts: [{hostPath: $PSA, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}]
    kubeadmConfigPatches:
      - |
        kind: ClusterConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        # Lab clusters are disposable: etcd skips fsync. Do not copy this to a cluster you care about.
        etcd: {local: {extraArgs: [{name: unsafe-no-fsync, value: "true"}]}}
        apiServer:
          extraArgs: [{name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}]
          extraVolumes: [{name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}]
YAML
kind create cluster --name "$CLUSTER" --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
ctx=$(kubectl config current-context 2>/dev/null)
[ "$ctx" = "kind-$CLUSTER" ] || { echo "refusing to run: kubectl context '$ctx' is not kind-$CLUSTER" >&2; exit 2; }
echo "kubectl context: $ctx"
API=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')

echo '## step 6c: the operator, from the pinned release manifest, into a restricted namespace'
ns cnpg-system
sed "s|ghcr.io/cloudnative-pg/cloudnative-pg:$CNPG|ghcr.io/cloudnative-pg/cloudnative-pg:$CNPG@$OP_DIGEST|" "$DL/cnpg.yaml" >op/cnpg.yaml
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
CMD

echo '## step 6d: a database with 30 connection slots, in a namespace with a default-deny policy'
ns "$NS"
cat >lab-client.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: $NS}
automountServiceAccountToken: false
YAML
kubectl apply -f lab-client.yaml >/dev/null
kubectl -n "$NS" create secret generic db-app-credentials --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$(openssl rand -hex 16)" >/dev/null
# With this label the operator applies a changed password at once (CloudNativePG, declarative role management).
kubectl -n "$NS" label secret db-app-credentials cnpg.io/reload=true >/dev/null
cat >netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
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
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: $API/32}}]
      ports: [{port: 6443, protocol: TCP}]
    - to: [{podSelector: {}}]
YAML
cat >cluster.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db, namespace: $NS}
spec:
  instances: 1
  imageName: $PG16
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: db-app-credentials}}
  managed:
    roles:
      - {name: app, ensure: present, login: true, passwordSecret: {name: db-app-credentials}}
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "30"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
cat cluster.yaml
CMD
T0=$(now)
run <<'CMD'
kubectl apply -f cluster.yaml
CMD
must
echo "the Cluster was healthy $(since "$T0") seconds after the apply"
run <<'CMD'
kubectl -n "$NS" get cluster db
kubectl -n "$NS" get pod db-1 -o jsonpath='automount={.spec.automountServiceAccountToken} nonroot={.spec.securityContext.runAsNonRoot} readonly={.spec.containers[0].securityContext.readOnlyRootFilesystem} seccomp={.spec.securityContext.seccompProfile.type} drop={.spec.containers[0].securityContext.capabilities.drop[0]}{"\n"}'
kubectl -n "$NS" get svc -o name
CMD
run <<'CMD'
sql "select name || ' = ' || setting from pg_settings where name in ('max_connections', 'superuser_reserved_connections', 'reserved_connections') order by 1"
CMD

# The client scripts: hold.sh opens POOL connections and keeps them (an application's pool);
# loop.sh opens one new connection every 2 seconds; held.sh keeps one connection and runs a query on it every 2 seconds.
mkdir -p scripts
cat >scripts/hold.sh <<'SH'
#!/bin/bash
pids=()
for i in $(seq 1 "$POOL"); do
  ( echo 'select 1;'; exec sleep 3600 ) | psql -X -qtA >/dev/null 2>"/tmp/e$i" &
  pids+=($!)
done
sleep 12
ok=0; for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && ok=$((ok+1)); done
echo "$(hostname): $ok of $POOL connections open"
cat /tmp/e* 2>/dev/null | sed -E 's/\([0-9.]+\)/(<ip>)/' | cut -c1-200 | sort | uniq -c | head -n 2
sleep 3600
SH
cat >scripts/loop.sh <<'SH'
#!/bin/bash
while :; do
  [ "$MODE" = file ] && export PGPASSWORD=$(cat /secrets/password)
  if out=$(psql -X -qtAc 'select 1' 2>&1); then echo "$(date +%s) ok"; else echo "$(date +%s) FAIL $(echo "$out" | head -n 1)"; fi
  sleep 2
done
SH
cat >scripts/held.sh <<'SH'
#!/bin/bash
echo 'select extract(epoch from now())::bigint as t \watch 2' | psql -X -qtA 2>&1
echo "$(date +%s) FAIL psql exited"
sleep 3600
SH
kubectl -n "$NS" create configmap client-scripts --from-file=scripts >/dev/null

echo '## step 6e: Pods times pool size against max_connections (4 Pods, 8 connections each)'
cat >app.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: app, namespace: $NS}
spec:
  replicas: 4
  strategy: {type: Recreate}
  selector: {matchLabels: {app: app}}
  template:
    metadata: {labels: {app: app}}
    spec:
      terminationGracePeriodSeconds: 3
      serviceAccountName: lab-client
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $PG16
          command: ["bash", "/scripts/hold.sh"]
          env:
            - {name: HOME, value: /tmp}
            - {name: POOL, value: "8"}
            - {name: PGHOST, value: db-rw}
            - {name: PGUSER, value: app}
            - {name: PGDATABASE, value: app}
            - {name: PGCONNECT_TIMEOUT, value: "5"}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: scripts, mountPath: /scripts}]
      volumes: [{name: tmp, emptyDir: {}}, {name: scripts, configMap: {name: client-scripts}}]
YAML
export WANT=$((4*8)) SLOTS=$((30-3))
run <<'CMD'
echo "wanted: 4 Pods x 8 connections = $WANT; open to a role without SUPERUSER: 30 - 3 reserved = $SLOTS"
kubectl apply -f app.yaml
kubectl -n "$NS" rollout status deploy/app --timeout=180s
CMD
sleep 25
run <<'CMD'
for p in $(kubectl -n "$NS" get pod -l app=app -o name | sort); do kubectl -n "$NS" logs "$p"; done
sql "select usename, count(*) from pg_stat_activity where backend_type = 'client backend' group by 1 order by 1"
CMD

echo '## step 6f: the same 32 client connections through a PgBouncer Pooler in transaction mode'
cat >pooler.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Pooler
metadata: {name: db-pooler-rw, namespace: $NS}
spec:
  cluster: {name: db}
  instances: 1
  type: rw
  pgbouncer:
    image: $BOUNCER
    poolMode: transaction
    parameters: {max_client_conn: "200", default_pool_size: "10", query_wait_timeout: "300"}
  template:
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 998, runAsGroup: 996, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: pgbouncer
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 96Mi}}
YAML
run <<'CMD'
cat pooler.yaml
kubectl apply -f pooler.yaml
CMD
wait_for 'kubectl -n "$NS" get deploy db-pooler-rw' 24 2
run <<'CMD'
kubectl -n "$NS" rollout status deploy/db-pooler-rw --timeout=240s
kubectl -n "$NS" get pooler,svc -o name
kubectl -n "$NS" set env deploy/app PGHOST=db-pooler-rw
kubectl -n "$NS" rollout status deploy/app --timeout=180s
CMD
sleep 25
run <<'CMD'
for p in $(kubectl -n "$NS" get pod -l app=app -o name | sort); do kubectl -n "$NS" logs "$p"; done
sql "select usename, count(*) from pg_stat_activity where backend_type = 'client backend' group by 1 order by 1"
CMD
kubectl -n "$NS" delete deploy app --wait=true >/dev/null 2>&1

echo '## step 6g: rotate the Secret: one client reads it once, one rereads the mounted file, one holds a connection'
rpod reader-env env; rpod reader-file file; rpod reader-held held
kubectl -n "$NS" wait --for=condition=Ready pod -l role=reader --timeout=120s >/dev/null 2>&1
sleep 8
NEWPW=$(openssl rand -hex 16); export NEWPW
R0=$(date +%s); export R0
run <<'CMD'
kubectl -n "$NS" patch secret db-app-credentials --type merge -p "{\"stringData\":{\"password\":\"$NEWPW\"}}"
CMD
wait_for 'kubectl -n "$NS" logs reader-env | grep -q FAIL' 24 5
echo "the first failed login of the client that read the Secret once came $(( $(date +%s) - R0 )) seconds after the Secret changed"
wait_for 'kubectl -n "$NS" logs reader-file | grep -q FAIL && [ "$(kubectl -n "$NS" logs reader-file --tail=1 | cut -d" " -f2)" = ok ]' 48 5
echo "the client that rereads the mounted file logged ok again $(( $(date +%s) - R0 )) seconds after the Secret changed"
sleep 10
run <<'CMD'
view reader-env "$R0"
view reader-file "$R0"
view reader-held "$R0"
CMD
# The client that read the Secret once needs a restart: a new Pod reads the new value.
kubectl -n "$NS" delete pod reader-env --wait=true >/dev/null 2>&1
rpod reader-env env
kubectl -n "$NS" wait --for=condition=Ready pod/reader-env --timeout=120s >/dev/null 2>&1
R1=$(date +%s); export R1
sleep 12
run <<'CMD'
view reader-env "$R1"
CMD

echo '## step 6h: the primary Pod is killed (one instance: an outage, not a failover): what each client sees'
R2=$(date +%s); export R2
run <<'CMD'
kubectl -n "$NS" delete pod "$(primary)" --force --grace-period=0
CMD
# Wait until a reader has failed, so the status read by must is not the one from before the kill.
wait_for "kubectl -n $NS logs reader-env | awk -v a=$R2 '\$1 >= a && \$2 == \"FAIL\" {f=1} END {exit !f}'" 20 2
must
sleep 15
run <<'CMD'
view reader-env "$R2"
view reader-file "$R2"
view reader-held "$R2"
kubectl -n "$NS" get pod -l role=reader -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount --no-headers
CMD
kubectl -n "$NS" delete pod -l role=reader --wait=true >/dev/null 2>&1

echo '## step 6i: the CA certificate for clients, and the names in the server certificate'
# The CA certificate is public. The Secret db-ca also holds the CA's private key (ca.key), which a client must never mount,
# so the certificate alone goes into a ConfigMap.
kubectl -n "$NS" get secret db-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >db-ca.crt
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=lab-wrong-ca" -keyout wrong-ca.key -out wrong-ca.crt >/dev/null 2>&1
kubectl -n "$NS" create configmap db-ca-bundle --from-file=ca.crt=db-ca.crt >/dev/null
kubectl -n "$NS" create configmap wrong-ca-bundle --from-file=ca.crt=wrong-ca.crt >/dev/null
rm -f wrong-ca.key
cat >tls-client.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: tls-client, namespace: $NS}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 3
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $PG16
      command: ["bash", "-c", "sleep 3600"]
      env:
        - {name: HOME, value: /tmp}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "5"}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: right, mountPath: /ca/right, readOnly: true}, {name: wrong, mountPath: /ca/wrong, readOnly: true}]
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: right, configMap: {name: db-ca-bundle}}
    - {name: wrong, configMap: {name: wrong-ca-bundle}}
YAML
kubectl apply -f tls-client.yaml >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/tls-client --timeout=120s >/dev/null 2>&1
export RWIP=$(kubectl -n "$NS" get svc db-rw -o jsonpath='{.spec.clusterIP}')
Q="select 'ssl=' || ssl || coalesce(' ' || version, '') from pg_stat_ssl where pid = pg_backend_pid()"; export Q
run <<'CMD'
kubectl -n "$NS" get secret db-ca -o jsonpath='{.data}' | jq -r 'keys | join(" ")'
openssl x509 -in db-ca.crt -noout -subject -enddate
kubectl -n "$NS" get secret db-server -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -ext subjectAltName | tr -d ' ' | tr ',' '\n' | head -n 6
CMD
echo '## step 6j: sslmode=prefer and sslmode=require with the wrong CA file: what the client does (deliberate: measured, not assumed)'
run <<'CMD'
kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=prefer" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=prefer sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=require sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
CMD
echo '## step 6k: verify-full with the wrong CA fails (deliberate)'
run <<'CMD'
kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=verify-full sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
CMD
echo '## step 6l: verify-full with the right CA and the Service name passes'
run <<'CMD'
kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
CMD
echo '## step 6m: the right CA and a name that is not in the certificate: verify-ca passes, verify-full fails (deliberate)'
run <<'CMD'
kubectl -n "$NS" exec tls-client -- psql "host=db.example.invalid hostaddr=$RWIP sslmode=verify-ca sslrootcert=/ca/right/ca.crt" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db.example.invalid hostaddr=$RWIP sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
CMD
echo '## step 6n: the pooled path, measured: what a client sees through the Pooler'
export PLIP=$(kubectl -n "$NS" get svc db-pooler-rw -o jsonpath='{.spec.clusterIP}')
run <<'CMD'
kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=require" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=verify-ca sslrootcert=/ca/right/ca.crt" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
kubectl -n "$NS" exec tls-client -- psql "host=db-rw hostaddr=$PLIP sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
CMD

echo '## step 6o: a native sidecar next to the application, at restricted, in a Job (a stand-in container, not the Cloud SQL Auth Proxy)'
cat >sidecar-job.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: with-sidecar, namespace: $NS}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      terminationGracePeriodSeconds: 3
      serviceAccountName: lab-client
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
      initContainers:
        - name: proxy-standin
          image: $PG16
          restartPolicy: Always
          command: ["bash", "-c", "echo sidecar up; exec sleep 3600"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      containers:
        - name: app
          image: $PG16
          command: ["bash", "-c", "echo app up; sleep 3; echo app done"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
YAML
run <<'CMD'
cat sidecar-job.yaml
kubectl apply -f sidecar-job.yaml
kubectl -n "$NS" wait --for=condition=complete job/with-sidecar --timeout=120s
kubectl -n "$NS" get pod -l job-name=with-sidecar -o json | jq -r '.items[0] | "phase=\(.status.phase)", "sidecar started \((.status.initContainerStatuses[0].state | (.running // .terminated).startedAt))", "app started \(.status.containerStatuses[0].state.terminated.startedAt) exitCode=\(.status.containerStatuses[0].state.terminated.exitCode)"'
CMD

echo '## step 6p: footprint, then teardown'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory
kubectl get pods -A --no-headers | grep -vE 'kube-system|local-path' | awk '{print $1}' | sort | uniq -c
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready --no-headers
CMD
echo "peak of the node container over the run: $(grep "^$NODE " "$work/mem.log" | awk '{v=$2; if (v ~ /GiB/) {sub(/GiB/,"",v); v=v*1024} else {sub(/MiB/,"",v); v=v+0} if (v>m) m=v} END {printf "%d MiB", m}')"
echo "run time: $((SECONDS - T_START)) seconds"
run <<'CMD'
kind delete cluster --name "$CLUSTER"
kind get clusters 2>&1
CMD
echo '## done'
