#!/usr/bin/env bash
# Chapter 08.07: database recovery with CloudNativePG. Tier A (kind).
#
# The script makes and deletes one one-node kind cluster, p08-07-lab, and one
# object store container, p08-07-garage, on the kind network. It uses a private
# KUBECONFIG that holds only that cluster, checks the context after creation,
# and reaches no cloud. It needs Linux x86_64, a local Docker engine, and
# kind, kubectl, jq, openssl, curl, sha256sum and tar on PATH. Lab
# clusters are disposable and the lab host's disk is slow, so the kubeadm patch
# sets etcd's unsafe-no-fsync: do not copy that flag to a cluster you care
# about. The cluster keeps the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml.
#
# It shows, in order: cert-manager v1.21.3, CloudNativePG v1.31.0 and the
# Barman Cloud plugin v0.16.0, each checked against a published SHA-256 with
# images pinned by digest; a two-instance PostgreSQL 16 Cluster archiving WAL
# to Garage; a base backup and a ScheduledBackup; a bad DELETE and a
# point-in-time restore into a new Cluster; a default-deny NetworkPolicy (one
# request refused on purpose); a switchover and a failover, with what a writer
# saw; a Pooler (PgBouncer) paused around a rolling restart, then a switchover
# through it, then the documented use of a pause (pause, switchover, resume);
# backup alerts proved with promtool, and archiving broken on purpose; an offline in-place major upgrade from PostgreSQL 16 to 18.
#
# It creates the namespaces cert-manager and cnpg-system (the projects' own
# names; restricted), p08-07-db and p08-07-other (restricted), the kind
# cluster, the Garage container and temporary directories, and deletes all of
# them on exit. Tools are pinned: kubectl-cnpg, cmctl and promtool against the
# checksum file of their release, the three install manifests against the
# digest GitHub records for the release asset.
set +e

CLUSTER=p08-07-lab NODE=p08-07-lab-control-plane GARAGE=p08-07-garage
NS=p08-07-db OTHER=p08-07-other BUCKET=backups
# kindest/node 1.37.0 as kind v0.33.0 publishes it, and dxflrs/garage v2.6.0 (index digests).
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
CM=v1.21.3 CM_SHA=c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74
CNPG=1.31.0 CNPG_SHA=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520
CNPG_PLUGIN_SHA=b2da505c3d06dc0bf6149fa69bc20aca96ec4ad2c6a8c53bbc7c0ba110ce3fe3
BARMAN=v0.16.0 BARMAN_SHA=aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155
CMCTL=v2.6.2 CMCTL_SHA=8f7f92e28cfc506cd90a97976cb443f2e0f54136cbd4e7bbcf890b6b5ee53511
PROM=3.16.0 PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
# Image index digests, taken from the registries on 2026-12-12.
CM_IMG=quay.io/jetstack   # all three at v1.21.3:
CM_CONTROLLER=sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
CM_CAINJECTOR=sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
CM_WEBHOOK=sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
OP_DIGEST=sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e      # cloudnative-pg:1.31.0
BARMAN_DIGEST=sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882  # plugin-barman-cloud:v0.16.0
SIDECAR=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0@sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0
PG16=ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
PG18=ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:549fb90bb0f5ec531b2e26fb3181f94f616e57d3e9661437522f0532860672c9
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
primary() { cl '{.status.currentPrimary}' "${1:-db}"; }
phase() { cl '{.status.phase}' "${1:-db}"; }
# healthy N [CLUSTER]: wait until the Cluster has N ready instances and says it is healthy.
healthy() { wait_for "[ \"\$(cl '{.status.readyInstances}' $2)\" = $1 ] && [ \"\$(phase $2)\" = 'Cluster in healthy state' ]" 120; }
# must N [CLUSTER]: healthy, or print what is stuck and stop the lab.
must() {
  healthy "$@" && return 0
  echo "## diagnostics: the Cluster did not become healthy"
  kubectl -n "$NS" get cluster,pods 2>&1 | cut -c1-160
  kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -n 12 | cut -c1-240
  exit 3
}
# pooler_log: what PgBouncer and the database logged about logins, newest few lines.
pooler_log() {
  echo "pooler log:"; kubectl -n "$NS" logs -l cnpg.io/poolerName=db-pooler-rw --tail=400 2>/dev/null | jq -rR 'fromjson? | select(.record) | .record | "\(.level) \(.msg)"' | grep -iE 'login|auth' | tail -n 3 | cut -c1-260
  echo "database log:"; kubectl -n "$NS" logs "$(primary)" -c postgres --tail=1000 2>/dev/null | jq -rR 'fromjson? | .record? | select((.message // "") | test("authentication failed")) | [.message, (.detail // "")] | join(" | ")' | tail -n 2 | cut -c1-400
}
# sql SQL [CLUSTER]: run SQL as the postgres superuser in the primary, database app.
sql() { kubectl -n "$NS" exec "$(primary "${2:-db}")" -c postgres -- psql -d app -tAqc "$1" 2>&1; }
metrics() { kubectl -n "$NS" exec "$(primary)" -c postgres -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/9187; printf "GET /metrics HTTP/1.0\r\n\r\n" >&3; cat <&3' 2>&1; }
# app_view POD START END: what a writer Pod saw in a window of epoch seconds.
app_view() {
  kubectl -n "$NS" logs "$1" 2>/dev/null | awk -v a="$2" -v b="$3" -v p="$1" '
    $1>=a && $1<=b { n++; if ($2!="ok") { f++; if (!ff) ff=$1; lf=$1; m=substr($0,index($0,$3)); gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/,"<ip>",m); e[substr(m,1,100)]++ } }
    END { printf "%s: %d attempts, %d failed", p, n, f
          if (f) printf "; first failure %.1f s and last failure %.1f s into the window", ff-a, lf-a
          printf "\n"; for (m in e) printf "  %d x %s\n", e[m], m }' | head -n 6
}
ns() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}\n' "$1" | kubectl apply -f - >/dev/null
}
# client NAME HOST SCRIPT SRC: a restricted client Pod that runs a script from the ConfigMap.
client() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS}
spec:
  restartPolicy: Never
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $PG16
      command: ["bash", "/scripts/$3"]
      env:
        - {name: HOME, value: /tmp}
        - {name: PGHOST, value: $2}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "10"}
        - {name: SRC, value: $4}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: scripts, mountPath: /scripts}]
  volumes: [{name: tmp, emptyDir: {}}, {name: scripts, configMap: {name: client-scripts}}]
YAML
}
# probe NS NAME: a short-lived restricted Pod that opens a TCP connection to the database Service.
probe() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1}
spec:
  restartPolicy: Never
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $PG16
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      command: ["bash", "-c", 'timeout 5 bash -c "exec 3<>/dev/tcp/db-rw.$NS.svc/5432" 2>/dev/null; case \$? in 0) echo "5432: connected" ;; 124) echo "5432: timed out" ;; *) echo "5432: refused" ;; esac']
YAML
  wait_for "[ \"\$(kubectl -n $1 get pod $2 -o jsonpath='{.status.phase}')\" = Succeeded ]" 12 2
  kubectl -n "$1" logs "$2"
}

for t in docker kind kubectl jq openssl curl sha256sum tar; do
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
BIN=$work/bin DL=$work/dl
mkdir -p "$BIN" "$DL" cm op bc
export KUBECONFIG=$work/kubeconfig PATH="$BIN:$PATH"
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  kill "$SAMPLER" 2>/dev/null
  docker rm -f "$GARAGE" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
# Sample the memory of the node container and the store every 10 seconds, to report the peak.
( while :; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' 2>/dev/null | grep '^p08-07-' >>"$work/mem.log"; sleep 10; done ) >/dev/null 2>&1 &
SAMPLER=$!
T_START=$SECONDS

echo '## step 1: pinned tools and manifests, checked against SHA-256'
cat >fetch.sh <<'SH'
set -e
GH=https://github.com
# get URL FILE SHA [SUMS_URL]: download, require the pin to be in the published checksum file if there is one, then verify.
get() {
  curl -fsSL --retry 3 -o "$2" "$1"
  if [ -n "$4" ]; then curl -fsSL --retry 3 -o "$2.sums" "$4"; grep -q "^$3  " "$2.sums" && echo "$2: the pin is in the release's checksum file"; fi
  echo "$3  $2" | sha256sum -c - >/dev/null && echo "$2: sha256 $3 verified"
}
# asset REPO TAG ASSET SHA: the digest GitHub records for a release asset should equal the pin. The API is rate
# limited for anonymous callers, so a refusal is reported and the pinned SHA-256 above remains the check.
asset() {
  local got; got=$(curl -fsSL "https://api.github.com/repos/$1/releases/tags/$2" 2>/dev/null | jq -r --arg n "$3" '.assets[]|select(.name==$n)|.digest' 2>/dev/null)
  if [ -z "$got" ]; then echo "$3: the GitHub API did not answer (rate limit); cross-check skipped"
  elif [ "$got" = "sha256:$4" ]; then echo "$3: the pin is the digest GitHub records for the $1 $2 asset"
  else echo "$3: GitHub records $got, not the pin"; return 1; fi
}
get "$GH/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/kubectl-cnpg_${CNPG}_linux_x86_64.tar.gz" kubectl-cnpg.tgz "$CNPG_PLUGIN_SHA" "$GH/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG-checksums.txt"
get "$GH/cert-manager/cmctl/releases/download/$CMCTL/cmctl_linux_amd64.tar.gz" cmctl.tgz "$CMCTL_SHA" "$GH/cert-manager/cmctl/releases/download/$CMCTL/checksums.txt"
get "$GH/prometheus/prometheus/releases/download/v$PROM/prometheus-$PROM.linux-amd64.tar.gz" prom.tgz "$PROM_SHA" "$GH/prometheus/prometheus/releases/download/v$PROM/sha256sums.txt"
get "$GH/cert-manager/cert-manager/releases/download/$CM/cert-manager.yaml" cert-manager.yaml "$CM_SHA"
asset cert-manager/cert-manager "$CM" cert-manager.yaml "$CM_SHA"
get "$GH/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG.yaml" cnpg.yaml "$CNPG_SHA"
asset cloudnative-pg/cloudnative-pg "v$CNPG" cnpg-$CNPG.yaml "$CNPG_SHA"
get "$GH/cloudnative-pg/plugin-barman-cloud/releases/download/$BARMAN/manifest.yaml" barman.yaml "$BARMAN_SHA"
asset cloudnative-pg/plugin-barman-cloud "$BARMAN" manifest.yaml "$BARMAN_SHA"
touch fetched.ok
SH
export CM CM_SHA CNPG CNPG_SHA CNPG_PLUGIN_SHA BARMAN BARMAN_SHA CMCTL CMCTL_SHA PROM PROM_SHA
run <<'CMD'
(cd "$DL" && bash "$work/fetch.sh") 2>&1 | grep -v '^$'
CMD
# fetch.sh stops at the first failed check, but the pipe above hides its status
# and this script (set +e) would go on and unpack the file that failed: stop
# here unless every download passed.
[ -f "$DL/fetched.ok" ] || { echo 'refusing to continue: a pinned download failed its checksum' >&2; exit 2; }
tar -xzf "$DL/kubectl-cnpg.tgz" -C "$BIN" kubectl-cnpg 2>/dev/null
tar -xzf "$DL/cmctl.tgz" -C "$BIN" cmctl 2>/dev/null
tar -xzf "$DL/prom.tgz" -C "$BIN" --strip-components=1 "prometheus-$PROM.linux-amd64/promtool" 2>/dev/null
for b in kubectl-cnpg cmctl promtool; do [ -x "$BIN/$b" ] || { echo "$b was not installed"; exit 3; }; done
for f in cert-manager.yaml cnpg.yaml barman.yaml; do [ -s "$DL/$f" ] || { echo "$f was not downloaded and verified"; exit 3; }; done
run <<'CMD'
kubectl version --client | head -1
kind version
cmctl version --client 2>&1 | head -1 | cut -c1-60
kubectl cnpg version 2>&1 | head -1
promtool --version | head -1 | cut -d' ' -f1-3
CMD

echo '## step 2: a one-node kind cluster'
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

echo '## step 3: an object store outside the cluster, on the kind network'
GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
# Garage answers only for its own region name; boto3, which Barman Cloud uses, signs for us-east-1 unless told otherwise.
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
run <<'CMD'
docker run -d --name "$GARAGE" --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  "$GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null && echo started
CMD
docker ps --format '{{.Names}}' | grep -qx "$GARAGE" || { echo "the object store did not start" >&2; exit 1; }
GIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$GARAGE")
wait_for 'docker exec "$GARAGE" /garage bucket info "$BUCKET"' 12 2

echo '## step 4: cert-manager first, because the Barman Cloud plugin needs it'
ns cert-manager; ns cnpg-system
cp "$DL/cert-manager.yaml" cm/cert-manager.yaml
# The manifests carry their own Namespace objects, which would reset the labels set above: drop them.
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
run <<'CMD'
kubectl kustomize cm | kubectl apply --server-side -f - | grep -E 'deployment'
kubectl -n cert-manager rollout status deploy/cert-manager deploy/cert-manager-cainjector deploy/cert-manager-webhook --timeout=300s 2>&1 | tail -n 3
kubectl get ns cert-manager cnpg-system -L pod-security.kubernetes.io/enforce
kubectl -n cert-manager get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
cmctl check api --wait 2m
CMD

echo '## step 5: the operator, from the pinned release manifest, into a restricted namespace'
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
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep cnpg
kubectl get crd -o name | grep -c 'cnpg.io'
CMD

echo '## step 6: the Barman Cloud plugin, in the operator namespace, after cert-manager'
cp "$DL/barman.yaml" bc/manifest.yaml
# The sidecar image is a Secret value in the manifest: pin it by digest through the plugin's documented SIDECAR_IMAGE variable.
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
run <<'CMD'
kubectl kustomize bc | kubectl apply --server-side -f - | grep -E 'deployment|objectstores'
kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=300s
kubectl -n cnpg-system get certificate
kubectl -n cnpg-system get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount
CMD
echo '## step 6b: the operator webhook answers (deliberate: an invalid Cluster, in a server-side dry run)'
cat >bad.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: bad, namespace: default}
spec:
  instances: 1
  storage: {size: 1Gi}
  bootstrap: {initdb: {database: app, owner: app}, recovery: {source: nowhere}}
YAML
run <<'CMD'
kubectl apply --dry-run=server -f bad.yaml 2>&1 | cut -c1-200
CMD

echo '## step 7: the database namespace, credentials, object store and a default-deny NetworkPolicy'
ns "$NS"; ns "$OTHER"
# Client Pods use a ServiceAccount of their own that mounts no token, never the namespace's "default".
cat >lab-client.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: $OTHER}
automountServiceAccountToken: false
YAML
kubectl apply -f lab-client.yaml >/dev/null
kubectl -n "$NS" create secret generic garage-credentials --from-literal=ACCESS_KEY_ID="$GKEY" --from-literal=ACCESS_SECRET_KEY="$GSECRET" >/dev/null
kubectl -n "$NS" create secret generic db-app-credentials --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$(openssl rand -hex 16)" >/dev/null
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
    resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 192Mi}}
YAML
cat >cluster.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db, namespace: $NS}
spec:
  instances: 2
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
run <<'CMD'
kubectl apply -f netpol.yaml
cat objectstore.yaml
cat cluster.yaml
kubectl apply -f objectstore.yaml
CMD
T0=$(now)
run <<'CMD'
kubectl apply -f cluster.yaml
CMD
must 2
echo "the Cluster was healthy $(since "$T0") seconds after the apply"
run <<'CMD'
kubectl -n "$NS" get cluster db
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,CONTAINERS:.spec.containers[*].name
kubectl -n "$NS" get pod db-1 -o jsonpath='automount={.spec.automountServiceAccountToken} nonroot={.spec.securityContext.runAsNonRoot} readonly={.spec.containers[0].securityContext.readOnlyRootFilesystem} escalate={.spec.containers[0].securityContext.allowPrivilegeEscalation}{"\n"}'
kubectl -n "$NS" get pod db-1 -o jsonpath='seccomp={.spec.securityContext.seccompProfile.type} drop={.spec.containers[0].securityContext.capabilities.drop[0]} initContainers={.spec.initContainers[*].name}{"\n"}'
kubectl -n "$NS" get cluster db -o jsonpath='smartShutdownTimeout={.spec.smartShutdownTimeout} timeline={.status.timelineID}{"\n"}'
kubectl cnpg status db -n "$NS" | sed -n '/^Cluster Summary/,/^Continuous Backup/p' | grep -E '^(Primary instance|Status|Instances|Ready instances|Current Write LSN|Continuous)' | cut -c1-100
CMD
echo '## step 7b: the policy at work (deliberate: a Pod in another namespace is refused, a Pod in the namespace is not)'
run <<'CMD'
probe "$OTHER" probe-other
probe "$NS" probe-same
CMD

echo '## step 8: data, a base backup through the plugin, and the WAL archive'
cat >backup.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base-1, namespace: $NS}
spec:
  cluster: {name: db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
YAML
run <<'CMD'
sql "SET ROLE app; CREATE TABLE orders (id serial PRIMARY KEY, item text NOT NULL, status text NOT NULL, created_at timestamptz DEFAULT now()); CREATE TABLE ticks (id bigserial PRIMARY KEY, src text, ts timestamptz DEFAULT clock_timestamp());"
sql "SET ROLE app; INSERT INTO orders (item, status) SELECT 'book-' || g, CASE WHEN g % 4 = 0 THEN 'shipped' ELSE 'pending' END FROM generate_series(1, 2000) g;"
sql "SELECT status, count(*) FROM orders GROUP BY status ORDER BY status"
cat backup.yaml
kubectl apply -f backup.yaml
CMD
T0=$(now)
wait_for '[ "$(kubectl -n "$NS" get backup base-1 -o jsonpath="{.status.phase}")" = completed ]' 60
echo "the base backup completed $(since "$T0") seconds after it was requested"
run <<'CMD'
kubectl -n "$NS" get backup base-1
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
CMD
wait_for '[ "$(sql "SELECT archived_count > 0 FROM pg_stat_archiver")" = t ]' 24
run <<'CMD'
sql "SELECT archived_count > 0 AS wal_archived, failed_count FROM pg_stat_archiver"
docker exec "$GARAGE" /garage bucket info "$BUCKET" 2>/dev/null | grep -E '^(Size|Objects)'
CMD

echo '## step 9: a ScheduledBackup (immediate, then nightly at 02:00)'
cat >scheduled.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata: {name: nightly, namespace: $NS}
spec:
  schedule: "0 0 2 * * *"   # six fields, seconds first
  immediate: true
  method: plugin
  backupOwnerReference: self
  cluster: {name: db}
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
YAML
run <<'CMD'
cat scheduled.yaml
kubectl apply -f scheduled.yaml
CMD
wait_for '[ "$(kubectl -n "$NS" get backup --no-headers 2>/dev/null | grep -c completed)" -ge 2 ]' 48
run <<'CMD'
kubectl -n "$NS" get scheduledbackup nightly -o custom-columns=NAME:.metadata.name,LAST:.status.lastScheduleTime,NEXT:.status.nextScheduleTime
kubectl -n "$NS" get backup -o custom-columns=NAME:.metadata.name,METHOD:.spec.method,PHASE:.status.phase
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
kubectl -n "$NS" get cluster db -o jsonpath='firstRecoverabilityPoint={.status.firstRecoverabilityPoint} lastSuccessfulBackup={.status.lastSuccessfulBackup}{"\n"}'
CMD

echo '## step 10: a bad DELETE, and the point in time just before it'
run <<'CMD'
sql "SELECT count(*) AS orders_before FROM orders"
CMD
sleep 3
TARGET=$(sql "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
echo "recovery target: $TARGET"
sleep 3
run <<'CMD'
sql "SET ROLE app; DELETE FROM orders WHERE status = 'pending'"
sql "SELECT count(*) AS orders_after FROM orders"
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
CMD
LASTWAL=$(sql "SELECT last_archived_wal FROM pg_stat_archiver")
wait_for '[ "$(sql "SELECT last_archived_wal FROM pg_stat_archiver")" != "$LASTWAL" ]' 24
echo "the WAL holding the DELETE is archived: $([ "$(sql "SELECT last_archived_wal FROM pg_stat_archiver")" != "$LASTWAL" ] && echo yes || echo no)"

echo '## step 11: a point-in-time restore into a new Cluster, db-pitr, from the archive and the base backup'
cat >restore.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db-pitr, namespace: $NS}
spec:
  instances: 1
  imageName: $PG16
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "50"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
  bootstrap:
    recovery:
      source: origin
      recoveryTarget: {targetTime: "$TARGET"}
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: store, serverName: db}
YAML
run <<'CMD'
cat restore.yaml
kubectl apply -f restore.yaml
CMD
T0=$(now)
must 1 db-pitr
echo "db-pitr was healthy $(since "$T0") seconds after the apply"
run <<'CMD'
sql "SELECT status, count(*) FROM orders GROUP BY status ORDER BY status" db-pitr
sql "SELECT count(*) AS orders_in_db_pitr FROM orders" db-pitr
sql "SELECT count(*) AS orders_in_db FROM orders"
sql "SELECT timeline_id FROM pg_control_checkpoint()" db-pitr
CMD
kubectl -n "$NS" delete cluster db-pitr --wait=true >/dev/null 2>&1

echo '## step 12: a writer through the read-write Service, then a switchover'
cat >writer.sh <<'EOF'
while :; do
  t=$(date +%s.%N)
  if out=$(psql -qtA -c "insert into ticks (src) values ('$SRC') returning id" 2>&1); then echo "$t ok $out"; else echo "$t fail $(printf %s "$out" | head -n 1 | cut -c1-200)"; fi
  sleep 0.2
done
EOF
cat >session.sh <<'EOF'
psql -qtA <<SQL
select 'session ' || pg_backend_pid();
insert into ticks (src) values ('$SRC') returning id \watch 0.5
SQL
echo "psql exited with status $? at $(date +%s)"
EOF
kubectl -n "$NS" create configmap client-scripts --from-file=writer.sh --from-file=session.sh >/dev/null 2>&1
client w-direct db-rw writer.sh direct
kubectl -n "$NS" wait --for=condition=Ready pod/w-direct --timeout=120s >/dev/null 2>&1
sleep 5
OLD=$(primary); NEW=$(kubectl -n "$NS" get pods -l cnpg.io/cluster=db,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
W0=$(now); T0=$(now); TL0=$(cl '{.status.timelineID}')
run <<'CMD'
echo "primary $OLD, replica $NEW, timeline $TL0"
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1
CMD
wait_for '[ "$(primary)" = "$NEW" ]' 120 1
echo "the new primary was named $(since "$T0") seconds after the request"
must 2
echo "the Cluster was healthy again $(since "$T0") seconds after the request"
sleep 3
run <<'CMD'
echo "primary $(primary), timeline $(cl '{.status.timelineID}')"
app_view w-direct "$W0" "$(now)"
kubectl cnpg status db -n "$NS" | sed -n '/^Instances status/,/^$/p' | cut -c1-100
CMD

echo '## step 13: a failover, with the primary Pod deleted'
OLD=$(primary); W0=$(now); T0=$(now)
run <<'CMD'
echo "deleting the primary: $OLD"
kubectl -n "$NS" delete pod "$OLD" --grace-period=1 --wait=false
CMD
wait_for '[ "$(primary)" != "$OLD" ]' 120 1
echo "a new primary ($(primary)) was named $(since "$T0") seconds after the delete"
must 2
echo "the Cluster was healthy with two instances $(since "$T0") seconds after the delete"
sleep 3
run <<'CMD'
echo "primary $(primary), timeline $(cl '{.status.timelineID}')"
app_view w-direct "$W0" "$(now)"
kubectl -n "$NS" logs w-direct | awk '$2=="ok"{print $3}' | LC_ALL=C sort >acked.txt
sql "SELECT id FROM ticks WHERE src = 'direct'" | LC_ALL=C sort >present.txt
echo "acknowledged inserts: $(wc -l <acked.txt), missing afterwards: $(LC_ALL=C comm -23 acked.txt present.txt | wc -l)"
kubectl -n "$NS" get events --field-selector involvedObject.name=db --sort-by=.lastTimestamp -o custom-columns=REASON:.reason,MESSAGE:.message | tail -n 2 | cut -c1-110
CMD

echo '## step 14: a Pooler (PgBouncer, transaction mode) in front of the read-write Service'
cat >pooler.yaml <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Pooler
metadata: {name: db-pooler-rw, namespace: $NS}
spec:
  cluster: {name: db}
  instances: 2
  type: rw
  pgbouncer:
    image: $BOUNCER
    poolMode: transaction
    parameters: {max_client_conn: "200", default_pool_size: "5", query_wait_timeout: "300"}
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
kubectl -n "$NS" get pod -l cnpg.io/poolerName=db-pooler-rw -o jsonpath='{.items[0].spec.securityContext.runAsNonRoot} {.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem} {.items[0].spec.automountServiceAccountToken} {.items[0].spec.securityContext.seccompProfile.type} {.items[0].spec.containers[0].securityContext.capabilities.drop[0]}{"\n"}'
CMD
client w-pool db-pooler-rw writer.sh pooled
client s-direct db-rw session.sh sess-direct
client s-pooled db-pooler-rw session.sh sess-pooled
kubectl -n "$NS" wait --for=condition=Ready pod/w-pool pod/s-direct pod/s-pooled --timeout=120s >/dev/null 2>&1
sleep 5
run <<'CMD'
kubectl -n "$NS" logs s-direct | head -n 1
kubectl -n "$NS" logs s-pooled | head -n 1
CMD

echo '## step 15: pause the pooler around a rolling restart, then resume'
W0=$(now); T0=$(now)
run <<'CMD'
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":true}}}'
CMD
sleep 8
run <<'CMD'
kubectl cnpg restart db -n "$NS" | tail -n 1 | cut -c1-60
CMD
wait_for '[ "$(phase)" != "Cluster in healthy state" ]' 30 1
must 2
run <<'CMD'
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":false}}}'
CMD
echo "the pooler was paused for $(since "$T0") seconds in total"
sleep 8
run <<'CMD'
echo "the direct session:"; kubectl -n "$NS" logs s-direct | tail -n 2 | cut -c1-100
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled | tail -n 2 | cut -c1-100
app_view w-direct "$W0" "$(now)"
app_view w-pool "$W0" "$(now)"
CMD

echo '## step 15b: a switchover through the pooler, not paused (PgBouncer could not log in to the new primary on the first recording)'
OLD=$(primary); NEW=$(kubectl -n "$NS" get pods -l cnpg.io/cluster=db,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
W0=$(now)
run <<'CMD'
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1 | cut -c1-60
CMD
wait_for '[ "$(primary)" = "$NEW" ]' 120 1
must 2
sleep 20
run <<'CMD'
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled | tail -n 2 | cut -c1-100
app_view w-direct "$W0" "$(now)"
app_view w-pool "$W0" "$(now)"
pooler_log
for p in db-1 db-2; do echo "$p $(kubectl -n "$NS" exec "$p" -c postgres -- psql -d postgres -tAc "select md5(rolpassword) from pg_authid where rolname = 'app'" 2>&1)"; done
CMD
W1=$(now)
run <<'CMD'
kubectl -n "$NS" rollout restart deploy/db-pooler-rw
kubectl -n "$NS" rollout status deploy/db-pooler-rw --timeout=240s | tail -n 1
CMD
sleep 10
run <<'CMD'
app_view w-pool "$W1" "$(now)"
sql "SELECT src, count(*) AS rows, round(max(extract(epoch FROM ts - prev))::numeric, 1) AS longest_gap_s FROM (SELECT src, ts, lag(ts) OVER (PARTITION BY src ORDER BY ts) AS prev FROM ticks WHERE ts > now() - interval '6 minutes') s GROUP BY src ORDER BY src"
CMD

echo '## step 15c: the documented use of a pause: pause the pooler, switch over, resume'
client s-pooled2 db-pooler-rw session.sh sess-pooled2
kubectl -n "$NS" wait --for=condition=Ready pod/s-pooled2 --timeout=120s >/dev/null 2>&1
sleep 5
OLD=$(primary); NEW=$(kubectl -n "$NS" get pods -l cnpg.io/cluster=db,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
run <<'CMD'
kubectl -n "$NS" logs s-pooled2 | head -n 1
CMD
W0=$(now); T0=$(now)
run <<'CMD'
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":true}}}'
CMD
sleep 8
run <<'CMD'
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1 | cut -c1-60
CMD
wait_for '[ "$(primary)" = "$NEW" ]' 120 1
must 2
run <<'CMD'
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":false}}}'
CMD
echo "the pooler was paused for $(since "$T0") seconds in total"
sleep 15
run <<'CMD'
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled2 | tail -n 2 | cut -c1-100
app_view w-pool "$W0" "$(now)"
app_view w-direct "$W0" "$(now)"
CMD
kubectl -n "$NS" delete pod w-direct w-pool s-direct s-pooled s-pooled2 --wait=false >/dev/null 2>&1

echo '## step 16: backup alerts: the metrics, the rules, and promtool'
cat >backup.rules.yaml <<'YAML'
groups:
  - name: cnpg-backup
    rules:
      # Upstream's own archiving alert (docs/src/samples/monitoring/prometheusrule.yaml).
      - alert: CNPGWALArchiveFailing
        expr: (cnpg_pg_stat_archiver_last_failed_time - cnpg_pg_stat_archiver_last_archived_time) > 1 and on (namespace, pod) cnpg_pg_replication_in_recovery == 0
        for: 1m
        labels: {severity: page}
      - alert: CNPGWALArchiveStale
        expr: cnpg_pg_stat_archiver_seconds_since_last_archival > 1800 and on (namespace, pod) cnpg_pg_replication_in_recovery == 0
        for: 5m
        labels: {severity: ticket}
      - alert: CNPGBaseBackupTooOld
        expr: time() - max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp) > 90000
        for: 5m
        labels: {severity: ticket}
      - alert: CNPGBaseBackupFailed
        expr: max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp) > max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp)
        for: 1m
        labels: {severity: page}
YAML
cat >backup.test.yaml <<'YAML'
rule_files: [backup.rules.yaml]
evaluation_interval: 1m
tests:
  - name: archiving fails from minute 10; the archive age passes 1800 seconds at minute 30; no base backup has failed
    interval: 1m
    input_series:
      - {series: 'cnpg_pg_replication_in_recovery{namespace="db",pod="db-1"}', values: '0x200'}
      - {series: 'cnpg_pg_stat_archiver_last_archived_time{namespace="db",pod="db-1"}', values: '1000000000x200'}
      - {series: 'cnpg_pg_stat_archiver_last_failed_time{namespace="db",pod="db-1"}', values: '-1x9 1000000600x190'}
      - {series: 'cnpg_pg_stat_archiver_seconds_since_last_archival{namespace="db",pod="db-1"}', values: '0+60x200'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="db",pod="db-1"}', values: '1000000000x200'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp{namespace="db",pod="db-1"}', values: '0x200'}
    alert_rule_test:
      - {eval_time: 5m, alertname: CNPGWALArchiveFailing, exp_alerts: []}
      - {eval_time: 12m, alertname: CNPGWALArchiveFailing, exp_alerts: [{exp_labels: {severity: page, namespace: db, pod: db-1}}]}
      - {eval_time: 25m, alertname: CNPGWALArchiveStale, exp_alerts: []}
      - {eval_time: 40m, alertname: CNPGWALArchiveStale, exp_alerts: [{exp_labels: {severity: ticket, namespace: db, pod: db-1}}]}
      - {eval_time: 10m, alertname: CNPGBaseBackupFailed, exp_alerts: []}
  - name: last good base backup is 26 hours old; a failure is newer than the last good backup
    interval: 1m
    input_series:
      - {series: 'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="db",pod="db-1"}', values: '0x1700'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp{namespace="db",pod="db-1"}', values: '0x100 90000x1600'}
    alert_rule_test:
      - {eval_time: 20h, alertname: CNPGBaseBackupTooOld, exp_alerts: []}
      - {eval_time: 26h, alertname: CNPGBaseBackupTooOld, exp_alerts: [{exp_labels: {severity: ticket, namespace: db, pod: db-1}}]}
      - {eval_time: 1h, alertname: CNPGBaseBackupFailed, exp_alerts: []}
      - {eval_time: 3h, alertname: CNPGBaseBackupFailed, exp_alerts: [{exp_labels: {severity: page, namespace: db, pod: db-1}}]}
YAML
run <<'CMD'
metrics | grep -E '^(cnpg_pg_stat_archiver_(seconds_since_last_archival|last_archived_time|last_failed_time|archived_count|failed_count)|barman_cloud_cloudnative_pg_io_(last_available_backup_timestamp|last_failed_backup_timestamp|first_recoverability_point)|cnpg_pg_replication_in_recovery)[{ ]' | cut -c1-120
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
promtool check rules backup.rules.yaml
promtool test rules backup.test.yaml
CMD
echo '## step 16b: archiving broken for real (deliberate): the object store container leaves the kind network, then returns'
FAILED0=$(sql "SELECT failed_count FROM pg_stat_archiver")
run <<'CMD'
docker network disconnect kind "$GARAGE" && echo "the object store is off the network"
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
CMD
wait_for '[ "$(sql "SELECT failed_count FROM pg_stat_archiver")" -gt "$FAILED0" ]' 36
run <<'CMD'
sql "SELECT failed_count > $FAILED0 AS archive_failed, last_failed_time > last_archived_time AS failed_after_last_archive FROM pg_stat_archiver"
metrics | grep -E '^cnpg_pg_stat_archiver_(failed_count|last_failed_time|last_archived_time)[{ ]'
docker network connect --ip "$GIP" kind "$GARAGE" && echo "the object store is back"
CMD
wait_for '[ "$(sql "SELECT last_archived_time > last_failed_time FROM pg_stat_archiver")" = t ]' 36
run <<'CMD'
sql "SELECT last_archived_time > last_failed_time AS archiving_again FROM pg_stat_archiver"
CMD

echo '## step 17: a major upgrade from PostgreSQL 16 to 18, offline and in place, with a new archive path'
run <<'CMD'
sql "SELECT version()" | cut -c1-30
sql "SELECT count(*) AS orders FROM orders"
CMD
T0=$(now)
run <<'CMD'
kubectl -n "$NS" patch cluster db --type merge -p "{\"spec\":{\"imageName\":\"$PG18\",\"plugins\":[{\"name\":\"barman-cloud.cloudnative-pg.io\",\"isWALArchiver\":true,\"parameters\":{\"barmanObjectName\":\"store\",\"serverName\":\"db-pg18\"}}]}}" | cut -c1-60
CMD
wait_for 'kubectl -n "$NS" get jobs -o name | grep -q major-upgrade' 60 2
echo "the upgrade job started $(since "$T0") seconds after the patch"
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase | grep -E 'NAME|db-[12]'
CMD
wait_for '[ "$(phase)" != "Cluster in healthy state" ]' 30 1
must 2
echo "the Cluster was healthy on PostgreSQL 18 $(since "$T0") seconds after the patch"
run <<'CMD'
sql "SELECT version()" | cut -c1-30
sql "SELECT count(*) AS orders FROM orders"
sql "SELECT timeline_id FROM pg_control_checkpoint()"
kubectl -n "$NS" get cluster db -o jsonpath='major={.status.pgDataImageInfo.majorVersion} timeline={.status.timelineID}{"\n"}'
sql "ANALYZE" && echo analyzed
CMD
echo '## step 17b: a new base backup under the new archive path, because PITR does not cross the major-version boundary'
run <<'CMD'
sed 's/name: base-1/name: base-pg18/' backup.yaml | kubectl apply -f -
CMD
wait_for '[ "$(kubectl -n "$NS" get backup base-pg18 -o jsonpath="{.status.phase}")" = completed ]' 60
run <<'CMD'
kubectl -n "$NS" get backup base-pg18
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
CMD

echo '## step 18: footprint'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
cat /proc/pressure/memory
kubectl get pods -A --no-headers | grep -vE 'kube-system|local-path' | awk '{print $1}' | sort | uniq -c
CMD
echo "peak of the node container over the run: $(grep "^$NODE " "$work/mem.log" | awk '{v=$2; if (v ~ /GiB/) {sub(/GiB/,"",v); v=v*1024} else {sub(/MiB/,"",v); v=v+0} if (v>m) m=v} END {printf "%d MiB", m}')"
echo "run time: $((SECONDS - T_START)) seconds"
