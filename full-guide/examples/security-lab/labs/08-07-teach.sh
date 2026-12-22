#!/usr/bin/env bash
# Chapter 08.07, steps 16c to 16i: the Barman Cloud plugin with a wrong Secret.
# Tier A (kind).
#
# It replaces the object store secret key with a wrong one on purpose, reads
# what the Cluster, the plugin sidecar, a Backup and the store say, puts the key
# back, and measures whether a backup and WAL archiving work again with no
# restart.
#
# The script makes and deletes one one-node kind cluster, p08-07-teach, and one
# object store container, p08-07-teach-garage, on the kind network. It uses a
# private KUBECONFIG that holds only that cluster, checks the context after
# creation, and reaches no cloud. It needs Linux x86_64, a local Docker engine,
# and kind, kubectl, jq, openssl, curl and sha256sum on PATH. The kubeadm patch
# sets etcd's unsafe-no-fsync because lab clusters are disposable: do not copy
# it to a cluster you care about. The cluster keeps the PodSecurity admission
# config of examples/security-lab/kind/cluster-restricted-default.yaml.
#
# The pins, manifests and specs are those of 08-07.sh, with one instance
# instead of two and a 384Mi limit on the plugin sidecar instead of 192Mi. It creates cert-manager, cnpg-system and p08-07-teach, all
# labelled restricted, and deletes everything on exit.
set +e

CLUSTER=p08-07-teach NODE=p08-07-teach-control-plane GARAGE=p08-07-teach-garage
NS=p08-07-teach BUCKET=backups
# kindest/node 1.37.0 as kind v0.33.0 publishes it, and dxflrs/garage v2.6.0 (index digests).
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
CM=v1.21.3 CM_SHA=c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74
CNPG=1.31.0 CNPG_SHA=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520
BARMAN=v0.16.0 BARMAN_SHA=aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155
# Image index digests, taken from the registries on 2026-12-12.
CM_IMG=quay.io/jetstack   # all three at v1.21.3:
CM_CONTROLLER=sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
CM_CAINJECTOR=sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
CM_WEBHOOK=sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
OP_DIGEST=sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e      # cloudnative-pg:1.31.0
BARMAN_DIGEST=sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882  # plugin-barman-cloud:v0.16.0
SIDECAR=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0@sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0
PG16=ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364

# Read commands from stdin and print each as "$ command" before its output, with
# IPv4 addresses and the generated access key ID masked.
run() {
  local line acc="" out="$work/.out"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$acc" ] && [ -z "$line" ] && continue
    acc=${acc:+$acc$'\n'}$line
    case $line in *\\) continue ;; esac
    bash -n <<<"$acc" 2>/dev/null || continue
    printf '$ %s\n' "$acc"
    eval "$acc" </dev/null >"$out" 2>&1
    sed -E 's/\b(127\.0\.0\.1|0\.0\.0\.0)\b/@@\1/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<ip>/g; s/@@//g; s/GK[0-9a-f]{32}/GK<key-id>/g' "$out"
    acc=""
  done
  echo
}
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep "${3:-5}"; done; return 1; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
cl() { kubectl -n "$NS" get cluster db -o jsonpath="$1"; }
primary() { cl '{.status.currentPrimary}'; }
healthy() { wait_for "[ \"\$(cl '{.status.readyInstances}')\" = 1 ] && [ \"\$(cl '{.status.phase}')\" = 'Cluster in healthy state' ]" 120; }
fail() { echo "stopping: $*" >&2; exit 3; }
sql() { kubectl -n "$NS" exec "$(primary "${2:-db}")" -c postgres -- psql -d app -tAqc "$1" 2>&1; }
ns() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}\n' "$1" | kubectl apply -f - >/dev/null
}
archiving() { cl '{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.status}{end}'; }
# sidecar_log SINCE: the error lines of the plugin sidecar since that time.
sidecar_log() {
  kubectl -n "$NS" logs db-1 -c plugin-barman-cloud --since-time="$1" |
    jq -rR 'fromjson? | select(((.msg // "") + " " + (.error // "")) | test("403|Forbidden|ERROR|rror")) | [.level, (.logger // "-"), .msg, (.error // "")] | join(" | ")'
}
# pods: the identity and restart counts of the instance Pod and the plugin Pod.
pods() {
  kubectl -n "$NS" get pod db-1 -o jsonpath='db-1 uid={.metadata.uid} restarts={.status.containerStatuses[0].restartCount} sidecar_restarts={.status.initContainerStatuses[?(@.name=="plugin-barman-cloud")].restartCount}{"\n"}'
  kubectl -n cnpg-system get pod -l app=barman-cloud -o jsonpath='{range .items[*]}plugin uid={.metadata.uid} restarts={.status.containerStatuses[0].restartCount}{"\n"}{end}'
}
backup_yaml() { printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata: {name: %s, namespace: %s}\nspec:\n  cluster: {name: db}\n  method: plugin\n  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}\n' "$1" "$NS"; }
backup_done() { wait_for "kubectl -n $NS get backup $1 -o jsonpath='{.status.phase}' | grep -qE '^(completed|failed)$'" 60 3; }

for t in docker kind kubectl jq openssl curl sha256sum; do
  command -v "$t" >/dev/null 2>&1 || { echo "refusing to run: $t is not on PATH" >&2; exit 2; }
done
[ "$(uname -sm)" = "Linux x86_64" ] || { echo "refusing to run: needs Linux x86_64" >&2; exit 2; }
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
# Refuse before anything is made and before the cleanup trap exists, so a refusal never deletes what it found.
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || docker ps -a --format '{{.Names}}' | grep -qx "$GARAGE"; then
  echo "refusing to run: $CLUSTER or $GARAGE already exists" >&2; exit 2
fi
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
work=$(mktemp -d) && cd "$work" || exit 1
DL=$work/dl
mkdir -p "$DL" cm op bc
export KUBECONFIG=$work/kubeconfig
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  docker rm -f "$GARAGE" >/dev/null 2>&1
  rm -rf "${work:?}"
}
trap cleanup EXIT
T_START=$SECONDS

echo '## step 16c: a one-instance lab for the wrong-Secret fault, built from the pins of steps 1 to 7'
# get URL FILE SHA: download, verify, and remove the file and stop on a mismatch.
get() {
  curl -fsSL --retry 3 -o "${DL:?}/${2:?}" "$1" || fail "download of $2 failed"
  echo "$3  $DL/$2" | sha256sum -c - >/dev/null 2>&1 || { rm -f "${DL:?}/${2:?}"; fail "checksum mismatch for $2"; }
  echo "$2: sha256 $3 verified"
}
GH=https://github.com
get "$GH/cert-manager/cert-manager/releases/download/$CM/cert-manager.yaml" cert-manager.yaml "$CM_SHA"
get "$GH/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG.yaml" cnpg.yaml "$CNPG_SHA"
get "$GH/cloudnative-pg/plugin-barman-cloud/releases/download/$BARMAN/manifest.yaml" barman.yaml "$BARMAN_SHA"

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
        kind: InitConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        timeouts: {controlPlaneComponentHealthCheck: 15m0s, kubeletHealthCheck: 15m0s, kubernetesAPICall: 5m0s, tlsBootstrap: 15m0s, discovery: 15m0s}
      - |
        kind: ClusterConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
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

GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
cat >garage.toml <<TOML
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"
[s3_api]
s3_region = "us-east-1"
api_bind_addr = "0.0.0.0:3900"
TOML
chmod 0644 garage.toml
export GARAGE_DEFAULT_ACCESS_KEY=$GKEY GARAGE_DEFAULT_SECRET_KEY=$GSECRET GARAGE_DEFAULT_BUCKET=$BUCKET
docker run -d --name "$GARAGE" --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  "$GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null && echo started
docker ps --format '{{.Names}}' | grep -qx "$GARAGE" || fail "the object store did not start"
GIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$GARAGE")
wait_for 'docker exec "$GARAGE" /garage bucket info "$BUCKET"' 12 2 || fail "no bucket"

ns cert-manager; ns cnpg-system; ns "$NS"
cp "$DL/cert-manager.yaml" cm/cert-manager.yaml
cat >cm/kustomization.yaml <<YAML
resources: [cert-manager.yaml]
images:
  - {name: $CM_IMG/cert-manager-controller, digest: $CM_CONTROLLER}
  - {name: $CM_IMG/cert-manager-cainjector, digest: $CM_CAINJECTOR}
  - {name: $CM_IMG/cert-manager-webhook, digest: $CM_WEBHOOK}
patches:
  - target: {kind: Namespace, name: cert-manager}
    patch: |-
      \$patch: delete
      apiVersion: v1
      kind: Namespace
      metadata: {name: cert-manager}
  - target: {kind: Deployment}
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 64Mi}, limits: {memory: 256Mi}}
YAML
kubectl kustomize cm | kubectl apply --server-side -f - >/dev/null || fail "cert-manager apply"
kubectl -n cert-manager rollout status deploy/cert-manager deploy/cert-manager-cainjector deploy/cert-manager-webhook --timeout=300s >/dev/null || fail "cert-manager rollout"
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
kubectl kustomize op | kubectl apply --server-side -f - >/dev/null || fail "operator apply"
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s >/dev/null || fail "operator rollout"
cp "$DL/barman.yaml" bc/manifest.yaml
cat >bc/kustomization.yaml <<YAML
resources: [manifest.yaml]
images:
  - {name: ghcr.io/cloudnative-pg/plugin-barman-cloud, digest: $BARMAN_DIGEST}
patches:
  - target: {kind: Deployment, name: barman-cloud}
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
      - op: replace
        path: /spec/template/spec/containers/0/env/0
        value: {name: SIDECAR_IMAGE, value: $SIDECAR}
YAML
# cert-manager's webhook can take a few seconds after its rollout.
wait_for 'kubectl kustomize bc | kubectl apply --server-side -f -' 24 5 || fail "plugin apply"
kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=300s >/dev/null || fail "plugin rollout"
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
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-object-store, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: $GIP/32}}]
      ports: [{port: 3900, protocol: TCP}]
YAML
# The sidecar limit is 384Mi, not the 192Mi of step 7: see step 16i for its peak.
cat >objectstore.yaml <<YAML
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: store, namespace: $NS}
spec:
  retentionPolicy: "7d"
  configuration:
    destinationPath: s3://$BUCKET/
    endpointURL: http://$GARAGE:3900
    s3Credentials:
      accessKeyId: {name: garage-credentials, key: ACCESS_KEY_ID}
      secretAccessKey: {name: garage-credentials, key: ACCESS_SECRET_KEY}
    wal: {compression: gzip}
  instanceSidecarConfiguration:
    resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 384Mi}}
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
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "50"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters: {barmanObjectName: store}
YAML
kubectl -n "$NS" create secret generic garage-credentials --from-literal=ACCESS_KEY_ID="$GKEY" --from-literal=ACCESS_SECRET_KEY="$GSECRET" >/dev/null
kubectl -n "$NS" create secret generic db-app-credentials --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$(openssl rand -hex 16)" >/dev/null
kubectl apply -f netpol.yaml -f objectstore.yaml >/dev/null || fail "policy or ObjectStore apply"
wait_for 'kubectl apply -f cluster.yaml' 24 5 || fail "Cluster apply"
healthy || fail "the Cluster did not become healthy"
backup_yaml base-1 >base-1.yaml; kubectl apply -f base-1.yaml >/dev/null
backup_done base-1
# Do not go on from a broken start: say why the sidecar or the backup failed, then stop.
if [ "$(kubectl -n "$NS" get backup base-1 -o jsonpath='{.status.phase}')" != completed ]; then
  kubectl -n "$NS" get backup base-1 -o jsonpath='{.status.error}{"\n"}'
  sleep 20
  docker exec "$NODE" dmesg 2>/dev/null | grep -i 'out of memory' | tail -n 3 | cut -c1-200
  kubectl -n "$NS" get pod db-1 -o jsonpath='{range .status.initContainerStatuses[*]}{.name} restarts={.restartCount} {.lastState}{"\n"}{end}'
  fail "the first base backup did not complete"
fi
run <<'CMD'
kubectl -n "$NS" get backup base-1 -o jsonpath='{.metadata.name} {.status.phase}{"\n"}'
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
CMD
wait_for '[ "$(sql "SELECT archived_count > 0 FROM pg_stat_archiver")" = t ] && [ "$(archiving)" = True ]' 24 || fail "WAL archiving never started"
run <<'CMD'
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
sql "SELECT archived_count > 0 AS wal_archived, failed_count FROM pg_stat_archiver"
kubectl -n "$NS" get secret garage-credentials -o jsonpath='labels={.metadata.labels}{"\n"}'
pods
CMD
pods >pods.before

echo '## step 16d: the secret access key replaced with a wrong one (deliberate)'
SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
FAILED0=$(sql "SELECT failed_count FROM pg_stat_archiver")
run <<'CMD'
kubectl -n "$NS" patch secret garage-credentials -p '{"stringData":{"ACCESS_SECRET_KEY":"wrong-on-purpose"}}'
CMD
echo "waiting 15 s before the next WAL segment, longer than the sidecar's 10 s Secret cache"
sleep 15
run <<'CMD'
sql "CREATE TABLE after_change (id int)"
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
CMD
wait_for '[ "$(sql "SELECT failed_count FROM pg_stat_archiver")" -gt "$FAILED0" ] && [ "$(archiving)" = False ]' 60 3 || fail "archiving did not fail"
run <<'CMD'
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{.message}{"\n"}{end}'
sql "SELECT failed_count > $FAILED0 AS failing, last_failed_wal FROM pg_stat_archiver"
kubectl -n "$NS" exec db-1 -c postgres -- bash -c 'ls "$PGDATA"/pg_wal/archive_status | grep -c ready$; true'
kubectl -n "$NS" get pods
CMD

echo "## step 16e: the plugin sidecar log, and the object store's own log"
run <<'CMD'
sidecar_log "$SINCE" | tail -n 4 | cut -c1-400
docker logs --since "$SINCE" "$GARAGE" 2>&1 | grep -iE '403|forbidden|signature' | tail -n 3 | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-300
CMD

echo '## step 16f: a base backup requested while the key is wrong (deliberate)'
SINCE_B=$(date -u +%Y-%m-%dT%H:%M:%SZ)
run <<'CMD'
backup_yaml wrong-key | kubectl apply -f -
CMD
backup_done wrong-key
run <<'CMD'
kubectl -n "$NS" get backup wrong-key -o jsonpath='phase={.status.phase}{"\n"}error={.status.error}{"\n"}' | cut -c1-400
sidecar_log "$SINCE_B" | grep -i 'barman-cloud-backup' | grep -E 'ERROR|AccessDenied|403' | tail -n 3 | cut -c1-400
CMD

echo '## step 16g: the right key put back; WAL archiving, with no restart and no forced WAL switch'
T0=$(now)
run <<'CMD'
kubectl -n "$NS" patch secret garage-credentials -p "{\"stringData\":{\"ACCESS_SECRET_KEY\":\"$GSECRET\"}}"
CMD
wait_for '[ "$(sql "SELECT last_archived_time > last_failed_time FROM pg_stat_archiver")" = t ] && [ "$(archiving)" = True ]' 90 2 || fail "archiving did not resume"
echo "archiving had resumed by itself $(since "$T0") seconds after the Secret was corrected"
run <<'CMD'
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
sql "SELECT last_archived_time > last_failed_time AS archiving_again, last_archived_wal FROM pg_stat_archiver"
kubectl -n "$NS" exec db-1 -c postgres -- bash -c 'ls "$PGDATA"/pg_wal/archive_status | grep -c ready$; true'
CMD

echo '## step 16h: a new base backup, and the same Pods as before'
run <<'CMD'
backup_yaml fixed-1 | kubectl apply -f -
CMD
backup_done fixed-1
run <<'CMD'
kubectl -n "$NS" get backup -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
pods
CMD
[ "$(kubectl -n "$NS" get backup fixed-1 -o jsonpath='{.status.phase}')" = completed ] || fail "the backup after the fix did not complete"
pods >pods.after
cmp -s pods.before pods.after && echo "Pod UIDs and restart counts are unchanged" || echo "Pod UIDs or restart counts CHANGED"

echo '## step 16i: footprint'
run <<'CMD'
CID=$(kubectl -n "$NS" get pod db-1 -o jsonpath='{.status.initContainerStatuses[?(@.name=="plugin-barman-cloud")].containerID}' | sed 's|.*//||')
docker exec "$NODE" sh -c 'cd "$(find /sys/fs/cgroup -type d -name "*$1*" | head -n 1)" && echo "sidecar memory.peak $(cat memory.peak) memory.max $(cat memory.max)" && grep oom_kill memory.events' sh "$CID"
kubectl -n "$NS" get pod db-1 -o jsonpath='{range .status.initContainerStatuses[?(@.name=="plugin-barman-cloud")]}{.name} restarts={.restartCount} lastState={.lastState}{"\n"}{end}'
CMD
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
cat /proc/pressure/memory
CMD
echo "the script took $((SECONDS - T_START)) seconds"
