# Appendix G gauntlet, the data pack: one scenario. Sourced by g-gauntlet.sh.
#
#   32  wal-archiving-store-unreachable  30 min  WAL archiving fails
#
# Chapter it rests on: 08.07 (database recovery with CloudNativePG), step 16b
# "archiving broken on purpose" and the ContinuousArchiving condition of step 8.
#
# What this file creates.
#   Namespaces. g-s32 (restricted, the ServiceAccount "app", the default-deny
#   NetworkPolicy with its DNS and same-namespace allows, plus the two allows
#   below), and, as 08.07 step 4 and step 5 make them, cert-manager and
#   cnpg-system (restricted, labelled before anything runs in them). Those two
#   have no NetworkPolicy, the same choice as 08.07, which installs the
#   operators into restricted namespaces and applies its NetworkPolicy only to
#   the database namespace.
#   Add-ons, installed by prep from release manifests whose SHA-256 is pinned
#   (and compared with the digest GitHub records for the release asset when its
#   API answers): cert-manager v1.21.3, CloudNativePG 1.31.0 and the Barman
#   Cloud plugin v0.16.0, with every image pinned by digest, as in 08.07. Every
#   object they make carries the scenario and prep labels (a kustomize labels
#   transformer that does not touch selectors).
#   In g-s32: an ObjectStore "store", a one-instance Cluster "db" (08.07 uses
#   two instances; one is enough here and saves a minute and 300 MiB), the
#   Secret garage-credentials (random keys made at prep, never printed), and
#   two NetworkPolicies the way 08.07 step 7 makes them: allow-database-traffic
#   (ingress from cnpg-system on 8000 and 5432, egress to the API server on
#   6443) and allow-object-store (egress to the object store's address on 3900).
#   A container outside the cluster. The object store, Garage v2.6.0 (image
#   pinned by digest), runs as the container pg-gauntlet-garage on the kind
#   network at a fixed address (the pack picks a free address near the top of
#   the network's /24 or /16). It runs as UID 65532, with a read-only root
#   filesystem, a size-limited /tmp in memory, no capabilities, no-new-privileges,
#   and memory and PID limits (08.07 step 3). Its keys are random, in the
#   container's environment and in the Secret. sNN_teardown and teardown_data
#   remove it. teardown_data is defined here because base.sh has no hook for the
#   data pack yet; a setup that fails before the scenario is recorded as
#   prepared would otherwise leave the container behind.
#   Files on the host: $G_HOME/work/32/ (the downloads, the object store's
#   config, the manifests prep applied, the store's address).
#   There is no privileged namespace. The fault is the object store being off the
#   kind network; no baseline setting is the fault. The fault and the fix are
#   docker commands on the pack's own container, not on a node.
#
# What the harness does not show. The symptom prints the Cluster's condition and
# PostgreSQL's archiver counters. It does not say where the object store runs.

readonly DATA_GARAGE=pg-gauntlet-garage
readonly DATA_BUCKET=backups
# dxflrs/garage v2.6.0 (index digest), as 08.07.
readonly DATA_GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
readonly DATA_CM=v1.21.3 DATA_CM_SHA=c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74
readonly DATA_CNPG=1.31.0 DATA_CNPG_SHA=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520
readonly DATA_BARMAN=v0.16.0 DATA_BARMAN_SHA=aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155
readonly DATA_CM_IMG=quay.io/jetstack
readonly DATA_CM_CONTROLLER=sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
readonly DATA_CM_CAINJECTOR=sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
readonly DATA_CM_WEBHOOK=sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
readonly DATA_OP_DIGEST=sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e # cloudnative-pg:1.31.0
readonly DATA_BARMAN_DIGEST=sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882 # plugin-barman-cloud:v0.16.0
readonly DATA_SIDECAR=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0@sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0
readonly DATA_PG16=ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364

g_register 32 data wal-archiving-store-unreachable 30 "WAL archiving fails"

# --- helpers shared inside this file -----------------------------------------------

data_work() { echo "$G_HOME/work/32"; }

# data_sql SQL: run SQL as the postgres user in the primary of the Cluster, in the database app.
data_sql() { kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "$1" 2>&1; }

# data_cond: the ContinuousArchiving condition as TYPE=STATUS.
data_cond() { kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.status}{end}' 2>/dev/null; }

# data_fetch URL FILE SHA OWNER_REPO TAG ASSET: download, compare with the pin, and
# compare the pin with the digest GitHub records for the release asset when the API
# answers (an unauthenticated runner is sometimes rate limited, so a refusal is
# reported and the pin remains the check). A mismatch removes the download and
# returns 1; the caller stops.
data_fetch() {
  local url=$1 file=$2 pin=$3 repo=$4 tag=$5 asset=$6 got gh
  rm -f "$file.part"
  curl -fsSL --retry 3 -o "$file.part" "$url" || { echo "$asset: download failed"; rm -f "$file.part"; return 1; }
  got=$(g_sha256 "$file.part")
  if [ "$got" != "$pin" ]; then echo "$asset: CHECKSUM MISMATCH"; rm -f "$file.part"; return 1; fi
  gh=$(curl -fsSL "https://api.github.com/repos/$repo/releases/tags/$tag" 2>/dev/null | python3 -I -c 'import json,sys
n=sys.argv[1]
try:
    d=json.load(sys.stdin)
    print(next((a.get("digest") or "" for a in d["assets"] if a["name"]==n), ""))
except Exception:
    print("")' "$asset")
  if [ -z "$gh" ]; then echo "$asset: sha256 $pin verified; the GitHub API did not answer, cross-check skipped"
  elif [ "$gh" = "sha256:$pin" ]; then echo "$asset: sha256 $pin verified; the pin is the digest GitHub records for the $repo $tag asset"
  else echo "$asset: GitHub records $gh, not the pin"; rm -f "$file.part"; return 1; fi
  mv "$file.part" "$file"
}

# data_store_ip: the address the object store has on the kind network, empty if it is not on it.
data_store_ip() { docker inspect -f '{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' "$DATA_GARAGE" 2>/dev/null; }
data_store_on_net() { [ -n "$(data_store_ip)" ]; }
data_store_at_home() { [ "$(data_store_ip)" = "$(cat "$(data_work)/garage.ip" 2>/dev/null)" ]; }

# data_archived_ok: the last archive is newer than the last failure (or there was no failure).
data_archived_ok() { [ "$(data_sql "SELECT COALESCE(last_archived_time > last_failed_time, last_archived_time IS NOT NULL) FROM pg_stat_archiver")" = t ]; }
# data_failing N: the failure count is above N and the last failure is newer than the last archive.
data_failing() { [ "$(data_sql "SELECT failed_count > $1 AND COALESCE(last_failed_time > last_archived_time, last_failed_time IS NOT NULL) FROM pg_stat_archiver")" = t ]; }
data_archiving_true() { [ "$(data_cond)" = True ]; }
# data_write_wal: write a row and close the current WAL segment, so the archiver has a file to send now.
data_write_wal() { data_sql "INSERT INTO ticks (src) VALUES ('g-s32'); SELECT pg_switch_wal() IS NOT NULL" >/dev/null; }
data_cluster_healthy() { [ "$(kubectl -n g-s32 get cluster db -o jsonpath='{.status.readyInstances}/{.status.phase}' 2>/dev/null)" = '1/Cluster in healthy state' ]; }

# data_apply_retry FILE: server-side apply, retrying while the CRDs and webhooks settle.
data_apply_retry() { local f=$1; g_wait 150 kubectl apply --server-side --force-conflicts -f "$f"; }

# --- the pack's address for the object store ----------------------------------------

# data_pick_ip: a free address near the top of the kind network's IPv4 subnet.
data_pick_ip() {
  local subnet
  subnet=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' | head -n 1)
  [ -n "$subnet" ] || return 1
  python3 -I -c 'import ipaddress,sys
n=ipaddress.ip_network(sys.argv[1])
if n.num_addresses < 300:
    sys.exit(1)
print(n.network_address + 250)' "$subnet"
}

# --- scenario 32: prep ---------------------------------------------------------------

s32_prep() {
  local w dl gk gs gip api f nsname k s
  w=$(data_work); dl=$w/dl
  mkdir -p "$dl" "$w/cm" "$w/op" "$w/bc"
  echo "data: tools and manifests, each checked against its pinned SHA-256"
  data_fetch "https://github.com/cert-manager/cert-manager/releases/download/$DATA_CM/cert-manager.yaml" "$dl/cert-manager.yaml" "$DATA_CM_SHA" cert-manager/cert-manager "$DATA_CM" cert-manager.yaml || return 1
  data_fetch "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$DATA_CNPG/cnpg-$DATA_CNPG.yaml" "$dl/cnpg.yaml" "$DATA_CNPG_SHA" cloudnative-pg/cloudnative-pg "v$DATA_CNPG" "cnpg-$DATA_CNPG.yaml" || return 1
  data_fetch "https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/$DATA_BARMAN/manifest.yaml" "$dl/barman.yaml" "$DATA_BARMAN_SHA" cloudnative-pg/plugin-barman-cloud "$DATA_BARMAN" manifest.yaml || return 1
  for f in cert-manager.yaml cnpg.yaml barman.yaml; do [ -s "$dl/$f" ] || { echo "$f was not downloaded and verified"; return 1; }; done

  echo "data: namespaces cert-manager and cnpg-system, restricted, before anything runs in them"
  for nsname in cert-manager cnpg-system; do
    g_apply 32 >/dev/null <<YAML || return 1
apiVersion: v1
kind: Namespace
metadata:
  name: $nsname
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
YAML
  done

  echo "data: cert-manager $DATA_CM"
  cp "$dl/cert-manager.yaml" "$w/cm/cert-manager.yaml"
  cat >"$w/cm/kustomization.yaml" <<YAML
resources: [cert-manager.yaml]
labels:
  - pairs: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}
images:
  - {name: $DATA_CM_IMG/cert-manager-controller, digest: $DATA_CM_CONTROLLER}
  - {name: $DATA_CM_IMG/cert-manager-cainjector, digest: $DATA_CM_CAINJECTOR}
  - {name: $DATA_CM_IMG/cert-manager-webhook, digest: $DATA_CM_WEBHOOK}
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
  kubectl kustomize "$w/cm" >"$w/cm.out.yaml" || return 1
  kubectl apply --server-side -f "$w/cm.out.yaml" >/dev/null || return 1
  kubectl -n cert-manager rollout status deploy/cert-manager deploy/cert-manager-cainjector deploy/cert-manager-webhook --timeout=300s >/dev/null || return 1

  echo "data: CloudNativePG $DATA_CNPG"
  sed "s|ghcr.io/cloudnative-pg/cloudnative-pg:$DATA_CNPG|ghcr.io/cloudnative-pg/cloudnative-pg:$DATA_CNPG@$DATA_OP_DIGEST|" "$dl/cnpg.yaml" >"$w/op/cnpg.yaml"
  cat >"$w/op/kustomization.yaml" <<YAML
resources: [cnpg.yaml]
labels:
  - pairs: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}
patches:
  - target: {kind: Namespace, name: cnpg-system}
    patch: |-
      \$patch: delete
      apiVersion: v1
      kind: Namespace
      metadata: {name: cnpg-system}
YAML
  kubectl kustomize "$w/op" >"$w/op.out.yaml" || return 1
  kubectl apply --server-side -f "$w/op.out.yaml" >/dev/null || return 1
  kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s >/dev/null || return 1

  echo "data: Barman Cloud plugin $DATA_BARMAN"
  cp "$dl/barman.yaml" "$w/bc/manifest.yaml"
  cat >"$w/bc/kustomization.yaml" <<YAML
resources: [manifest.yaml]
labels:
  - pairs: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}
images:
  - {name: ghcr.io/cloudnative-pg/plugin-barman-cloud, digest: $DATA_BARMAN_DIGEST}
patches:
  - target: {kind: Deployment, name: barman-cloud}
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
      - op: replace
        path: /spec/template/spec/containers/0/env/0
        value: {name: SIDECAR_IMAGE, value: $DATA_SIDECAR}
YAML
  kubectl kustomize "$w/bc" >"$w/bc.out.yaml" || return 1
  data_apply_retry "$w/bc.out.yaml" >/dev/null || return 1
  kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=300s >/dev/null || return 1
  kubectl -n cnpg-system wait certificate --all --for=condition=Ready --timeout=120s >/dev/null || return 1

  echo "data: the object store, Garage, a container on the kind network"
  gk=GK$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); gs=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  cat >"$w/garage.toml" <<TOML
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
[s3_api]
s3_region = "us-east-1"
api_bind_addr = "0.0.0.0:3900"
TOML
  chmod 0644 "$w/garage.toml"
  gip=$(data_pick_ip) || { echo "no usable IPv4 subnet on the kind network"; return 1; }
  printf '%s\n' "$gip" >"$w/garage.ip"
  docker rm -f "$DATA_GARAGE" >/dev/null 2>&1
  docker pull -q "$DATA_GARAGE_IMAGE" >/dev/null || return 1
  GARAGE_DEFAULT_ACCESS_KEY=$gk GARAGE_DEFAULT_SECRET_KEY=$gs GARAGE_DEFAULT_BUCKET=$DATA_BUCKET \
    docker run -d --name "$DATA_GARAGE" --label gauntlet.example/scenario=32 --network kind --ip "$gip" \
      --user 65532:65532 --read-only --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL \
      --security-opt no-new-privileges --memory 256m --pids-limit 128 -v "$w/garage.toml:/etc/garage.toml:ro" \
      -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
      "$DATA_GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null || return 1
  g_wait 60 data_store_at_home || { echo "the object store is not at its address"; return 1; }

  echo "data: the namespace g-s32, the credentials, the policies, the ObjectStore and the Cluster"
  g_ns 32 >/dev/null || return 1
  api=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  [ -n "$api" ] || return 1
  # The keys go into the Secret and are never printed.
  kubectl -n g-s32 create secret generic garage-credentials --from-literal=ACCESS_KEY_ID="$gk" --from-literal=ACCESS_SECRET_KEY="$gs" --dry-run=client -o yaml | g_apply 32 >/dev/null || return 1
  unset gk gs
  cat >"$w/policies.yaml" <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-database-traffic, namespace: g-s32, labels: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: cnpg-system}}}]
      ports: [{port: 8000, protocol: TCP}, {port: 5432, protocol: TCP}]
  egress:
    - to: [{ipBlock: {cidr: $api/32}}]
      ports: [{port: 6443, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-object-store, namespace: g-s32, labels: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: $gip/32}}]
      ports: [{port: 3900, protocol: TCP}]
YAML
  cat >"$w/objectstore.yaml" <<YAML
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: store, namespace: g-s32, labels: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}}
spec:
  retentionPolicy: "7d"
  configuration:
    destinationPath: s3://$DATA_BUCKET/
    endpointURL: http://$DATA_GARAGE:3900
    s3Credentials:
      accessKeyId: {name: garage-credentials, key: ACCESS_KEY_ID}
      secretAccessKey: {name: garage-credentials, key: ACCESS_SECRET_KEY}
    wal: {compression: gzip}
  instanceSidecarConfiguration:
    resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 192Mi}}
YAML
  cat >"$w/cluster.yaml" <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db, namespace: g-s32, labels: {gauntlet.example/scenario: "32", gauntlet.example/prep: "true"}}
spec:
  instances: 1
  imageName: $DATA_PG16
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  bootstrap:
    initdb: {database: app, owner: app}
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
  kubectl apply -f "$w/policies.yaml" >/dev/null || return 1
  g_wait 150 sh -c "kubectl get crd objectstores.barmancloud.cnpg.io clusters.postgresql.cnpg.io >/dev/null" || return 1
  data_apply_cr "$w/objectstore.yaml" || return 1
  data_apply_cr "$w/cluster.yaml" || return 1
  echo "data: waiting for the Cluster to be healthy"
  g_wait 600 data_cluster_healthy || { echo "the Cluster did not become healthy"; kubectl -n g-s32 get cluster,pods 2>&1 | cut -c1-160; return 1; }
  data_sql "SET ROLE app; CREATE TABLE IF NOT EXISTS orders (id serial PRIMARY KEY, item text NOT NULL, status text NOT NULL, created_at timestamptz DEFAULT now()); CREATE TABLE IF NOT EXISTS ticks (id bigserial PRIMARY KEY, src text, ts timestamptz DEFAULT clock_timestamp()); INSERT INTO orders (item, status) SELECT 'book-' || g, 'pending' FROM generate_series(1, 200) g;" >/dev/null || return 1
  echo "data: waiting for the first WAL segment to reach the object store"
  data_write_wal
  g_wait 240 data_archived_ok || { echo "WAL was not archived"; return 1; }
  data_write_wal
  g_wait 240 data_archiving_true || { echo "ContinuousArchiving did not become True"; kubectl -n g-s32 get cluster db -o jsonpath='{.status.conditions}' | cut -c1-600; return 1; }
  echo "data: ContinuousArchiving is True and the archive works"
}

# data_apply_cr FILE: apply a custom resource of the pack (labelled as prep), retrying while the webhooks settle.
data_apply_cr() { local f=$1; g_wait 150 sh -c "kubectl apply --dry-run=server -f '$f' >/dev/null 2>&1" && kubectl apply -f "$f" >/dev/null; }

# --- scenario 32: inject, symptom, check, reset ---------------------------------------

s32_inject() {
  local before
  before=$(data_sql "SELECT failed_count FROM pg_stat_archiver")
  case "$before" in ''|*[!0-9]*) echo "cannot read failed_count: $before"; return 1 ;; esac
  printf '%s\n' "$before" >"$(data_work)/failed0"
  docker network disconnect kind "$DATA_GARAGE" || return 1
  data_write_wal
  g_wait 150 data_failing "$before" || { echo "the archiver did not fail"; return 1; }
}

s32_symptom() {
  g_say "The CloudNativePG Cluster in g-s32 archives no WAL: the archiver keeps failing."
  g_each <<'CMD'
kubectl -n g-s32 get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl -n g-s32 exec db-1 -c postgres -- psql -d app -tAqc "SELECT failed_count, last_failed_time > last_archived_time FROM pg_stat_archiver"
CMD
}

# The checks wait only when the fix is plainly in place (the object store is on the
# kind network again); with the store off the network they fail at once.
s32_store_back_then_archived() { data_store_on_net && g_wait 120 data_archived_ok; }
s32_store_back_then_true() { data_store_on_net && g_wait 60 data_archiving_true; }

s32_check() {
  g_check 'the object store is on the kind network' data_store_on_net
  g_check 'the last archive is newer than the last failure' s32_store_back_then_archived
  g_check 'the Cluster reports ContinuousArchiving True' s32_store_back_then_true
  g_check_result
}

s32_reset() {
  local ip want
  want=$(cat "$(data_work)/garage.ip")
  ip=$(data_store_ip)
  if [ -n "$ip" ] && [ "$ip" != "$want" ]; then docker network disconnect kind "$DATA_GARAGE"; ip=; fi
  [ -n "$ip" ] || docker network connect --ip "$want" kind "$DATA_GARAGE" || return 1
  g_wait 60 data_store_at_home || return 1
  # Whatever the reader changed in the pack's own objects goes back to what prep applied.
  kubectl apply -f "$(data_work)/policies.yaml" >/dev/null || return 1
  kubectl apply -f "$(data_work)/objectstore.yaml" >/dev/null || return 1
  data_write_wal
  g_wait 240 data_archived_ok || return 1
  g_wait 180 data_archiving_true || return 1
  # A clean slate for the next round: the counters start again from zero.
  data_sql "SELECT pg_stat_reset_shared('archiver') IS NOT NULL" >/dev/null || return 1
  data_write_wal
  g_wait 240 data_archived_ok
}

s32_teardown() { docker rm -f "$DATA_GARAGE" >/dev/null 2>&1; docker rmi "$DATA_GARAGE_IMAGE" >/dev/null 2>&1; return 0; }
teardown_data() { s32_teardown; }
